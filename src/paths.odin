// Path utilities: what the compiler does to a path before it means anything.
package lokec

import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:strings"

// `filepath.join` with its allocation error dropped: a path the compiler
// cannot allocate is not one it can go on with either.
join_path :: proc(elems: []string, allocator := context.allocator) -> string {
	return filepath.join(elems, allocator) or_else ""
}

// Deletes `path` and everything below it, entry by entry. `os.remove_all`
// deletes through the Windows shell, which raises and then handles an access
// violation of its own; a test runner's vectored exception handler sees that
// first and stops the test as a segmentation fault.
remove_tree :: proc(path: string) -> os.Error {
	if entries, err := os.read_all_directory_by_path(path, context.temp_allocator); err == nil {
		for entry in entries {
			if entry.type == .Directory {
				remove_tree(entry.fullpath)
			} else {
				os.remove(entry.fullpath)
			}
		}
	}
	return os.remove(path)
}

// The cleaned directory part of `path`, `.` when it has none. `filepath.dir`
// only splits, so `a/../b/x` would keep its `..` and `x` would give "".
path_dir :: proc(path: string, allocator := context.allocator) -> string {
	return filepath.clean(filepath.dir(path), allocator) or_else "."
}

// `path` with its extension, if any, replaced by `ext`.
replace_ext :: proc(path: string, ext: string, allocator := context.allocator) -> string {
	return strings.concatenate({strings.trim_suffix(path, filepath.ext(path)), ext}, allocator)
}

// The extension of a program that runs where the compiler does, which a name
// on PATH may leave out. A program built for the target takes its own
// (`Target_Info.exe_ext`).
HOST_EXE_EXT :: ".exe" when ODIN_OS == .Windows else ""

// The first file PATH holds for a command name, with or without `HOST_EXE_EXT`,
// or "".
find_on_path :: proc(name: string, allocator := context.allocator) -> string {
	search := os.get_env("PATH", context.temp_allocator)
	for dir in strings.split_by_byte_iterator(&search, filepath.LIST_SEPARATOR) {
		for candidate in ([]string{name, strings.concatenate({name, HOST_EXE_EXT}, context.temp_allocator)}) {
			path := join_path({dir, candidate}, context.temp_allocator)
			if os.is_file(path) {
				return strings.clone(path, allocator)
			}
		}
	}
	return ""
}

// `path` against the working directory, cleaned, without asking the file
// system: an unsaved overlay's path names nothing there, and a link is a
// spelling its user chose. `filepath.abs` is that on Windows only; on Linux it
// opens the path and answers where that leads.
absolute_path :: proc(path: string, allocator := context.allocator) -> (absolute: string, err: os.Error) {
	when ODIN_OS == .Windows {
		return filepath.abs(path, allocator)
	} else {
		full := path
		if !filepath.is_abs(path) {
			working := os.get_working_directory(context.temp_allocator) or_return
			full = join_path({working, path}, context.temp_allocator)
		}
		cleaned, clean_err := filepath.clean(full, allocator)
		return cleaned, clean_err
	}
}

// Produces a temporary absolute, cleaned, `/`-separated path.
canonical_dir :: proc(path: string) -> string {
	absolute, abs_err := absolute_path(path, context.temp_allocator)
	cleaned := filepath.clean(abs_err == nil ? absolute : path, context.temp_allocator) or_else path
	slashed, _ := strings.replace_all(cleaned, "\\", "/", context.temp_allocator)
	return slashed
}

// Whether the host reads two spellings of a path that differ only by case as
// one file, as Windows does. Package and file identity must agree with it.
PATHS_FOLD_CASE :: ODIN_OS == .Windows

// `dir`, already canonical, as the host compares it.
dir_key :: proc(dir: string, allocator := context.temp_allocator) -> string {
	when PATHS_FOLD_CASE {
		return strings.to_lower(dir, allocator)
	} else {
		return strings.clone(dir, allocator)
	}
}

// Whether the host reads `a` and `b`, alike but for their case, as one path.
same_spelling :: proc(a, b: string) -> bool {
	return strings.equal_fold(a, b) when PATHS_FOLD_CASE else a == b
}

// The identity the compiler gives a path: absolute, cleaned, `/`-separated,
// compared as the host compares them.
path_key :: proc(path: string, allocator := context.temp_allocator) -> string {
	return dir_key(canonical_dir(path), allocator)
}

// FNV-1a distinguishes otherwise identical visible path names.
path_digest :: proc(path: string) -> u64 {
	return hash.fnv64a(transmute([]byte)dir_key(path))
}
