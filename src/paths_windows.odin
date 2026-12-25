package lokec

import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"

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
// a name always holds a `~`. What does not exist, as an unsaved file's directory, keeps
// its spelling below the part that does.
expand_short_names :: proc(path: string) -> string {
	if !strings.contains_rune(path, '~') {
		return path
	}
	wide := win.utf8_to_wstring(path)
	if size := win.GetLongPathNameW(wide, nil, 0); size > 0 {
		buffer := make([]u16, size, context.temp_allocator)
		if win.GetLongPathNameW(wide, cstring16(raw_data(buffer)), size) > 0 {
			if long, err := win.wstring_to_utf8(cstring16(raw_data(buffer)), -1, context.temp_allocator); err == nil {
				return forward_slashes(long)
			}
		}
	}
	parent := filepath.dir(path)
	if len(parent) >= len(path) || parent == "" || parent == "." {
		return path
	}
	return strings.concatenate({strings.trim_right(expand_short_names(forward_slashes(parent)), "/"), "/", filepath.base(path)}, context.temp_allocator)
}
