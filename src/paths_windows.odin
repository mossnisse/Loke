package lokec

import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"

foreign import ntdll_peb "system:ntdll.lib"

@(default_calling_convention = "system")
foreign ntdll_peb {
	RtlGetCurrentPeb :: proc() -> [^]u8 ---
}

// Lets this process name a path of `MAX_PATH` characters or more, whatever the system's
// `LongPathsEnabled` says. Without it a file in a deep directory opens as if missing,
// and `core:os`, which reads that setting alone, would list and open different paths.
// This is the bit a `longPathAware` manifest sets, where the setting allows it, and Go's
// runtime sets it in the same way; Windows before 10.0.15063 ignores it.
@(init, private = "file")
allow_long_paths :: proc "contextless" () {
	BIT_FIELD :: 3
	IS_LONG_PATH_AWARE_PROCESS :: 0x80
	RtlGetCurrentPeb()[BIT_FIELD] |= IS_LONG_PATH_AWARE_PROCESS
}

// The name `name`, an entry of the directory `dir`, is stored under, or `name` where
// nothing there has it. One entry is looked up: listing the directory would open each.
stored_name :: proc(dir, name: string) -> string {
	entry: win.WIN32_FIND_DATAW
	search := win.FindFirstFileW(win.utf8_to_wstring(strings.concatenate({dir, "/", name}, context.temp_allocator)), &entry)
	if search == win.INVALID_HANDLE_VALUE {
		return name
	}
	win.FindClose(search)
	stored, err := win.wstring_to_utf8(cstring16(raw_data(entry.cFileName[:])), -1, context.temp_allocator)
	return err == nil && same_spelling(stored, name) ? stored : name
}

// `path`, absolute and `/`-separated, with each 8.3 short name in it, as `LONGDI~1`,
// written as the entry it stands for: two names of one directory are one package. Such
// a name always holds a `~`. What does not exist, as an unsaved file, keeps its spelling.
expand_short_names :: proc(path: string) -> string {
	if !strings.contains_rune(path, '~') {
		return path
	}
	parent := filepath.dir(path)
	if len(parent) >= len(path) || parent == "" || parent == "." {
		return path
	}
	name := filepath.base(path)
	if strings.contains_rune(name, '~') {
		name = opened_name(path) or_else name
	}
	return strings.concatenate({strings.trim_right(expand_short_names(forward_slashes(parent)), "/"), "/", name}, context.temp_allocator)
}

// The name the entry at `path` is stored under, asked of the entry itself: its parent
// may be a directory this account cannot list, which `GetLongPathNameW` would do. A
// junction or a link answers with its own name, not with its target's
// (comments.md "Relative imports through a junction").
@(private = "file")
opened_name :: proc(path: string) -> (name: string, ok: bool) {
	entry := win.CreateFileW(
		win.utf8_to_wstring(path), 0, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE, nil,
		win.OPEN_EXISTING, win.FILE_FLAG_BACKUP_SEMANTICS | win.FILE_FLAG_OPEN_REPARSE_POINT, nil,
	)
	if entry == win.INVALID_HANDLE_VALUE {
		return "", false
	}
	defer win.CloseHandle(entry)
	size := win.GetFinalPathNameByHandleW(entry, nil, 0, 0)
	buffer := make([]u16, size + 1, context.temp_allocator)
	if size == 0 || win.GetFinalPathNameByHandleW(entry, cstring16(raw_data(buffer)), size, 0) == 0 {
		return "", false
	}
	full, err := win.wstring_to_utf8(cstring16(raw_data(buffer)), -1, context.temp_allocator)
	return filepath.base(full), err == nil
}
