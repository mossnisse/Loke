// Path utilities: what the compiler does to a path before it means anything.
package lokec

import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:strings"

// `filepath.clean` with its allocation error dropped: a path the compiler
// cannot allocate is not one it can go on with either. That makes `\a`, which Windows
// reads from the root of the drive it is at, the relative `a`, so here it gets a drive meanwhile.
clean_path :: proc(path: string, allocator := context.allocator) -> string {
	when ODIN_OS == .Windows {
		if len(path) > 0 && filepath.is_separator(path[0]) && (len(path) == 1 || !filepath.is_separator(path[1])) {
			on_drive := strings.concatenate({"C:", path}, context.temp_allocator)
			cleaned := filepath.clean(on_drive, context.temp_allocator) or_else on_drive
			return strings.clone(cleaned[len("C:"):], allocator)
		}
	}
	return filepath.clean(path, allocator) or_else ""
}

// The elements that are not empty as one path, cleaned.
join_path :: proc(elems: []string, allocator := context.allocator) -> string {
	for elem, index in elems {
		if elem != "" {
			return clean_path(strings.join(elems[index:], filepath.SEPARATOR_STRING, context.temp_allocator), allocator)
		}
	}
	return ""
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
	return clean_path(filepath.dir(path), allocator)
}

// `path` with its extension, if any, replaced by `ext`.
replace_ext :: proc(path: string, ext: string, allocator := context.allocator) -> string {
	return strings.concatenate({strings.trim_suffix(path, filepath.ext(path)), ext}, allocator)
}

// The extension of a program that runs where the compiler does, which a name
// on PATH may leave out. A program built for the target takes its own
// (`Target_Info.exe_ext`).
HOST_EXE_EXT :: ".exe" when ODIN_OS == .Windows else ""

// The first program PATH holds for a command name, with or without
// `HOST_EXE_EXT`, or "".
find_on_path :: proc(name: string, allocator := context.allocator) -> string {
	return find_program(name, os.get_env("PATH", context.temp_allocator), allocator)
}

// The first program the directories of `search`, written as PATH is, hold for
// a command name, as an absolute path, since a relative entry of PATH holds only
// where the search ran. As the host's own search does, it passes over a file the
// host would not run.
find_program :: proc(name, search: string, allocator := context.allocator) -> string {
	search := search
	candidates := []string{name, strings.concatenate({name, HOST_EXE_EXT}, context.temp_allocator)}
	if HOST_EXE_EXT == "" {
		candidates = candidates[:1]
	}
	for dir in strings.split_by_byte_iterator(&search, filepath.LIST_SEPARATOR) {
		for candidate in candidates {
			path := join_path({dir, candidate}, context.temp_allocator)
			if is_program(path) {
				return absolute_path(path, allocator) or_else ""
			}
		}
	}
	return ""
}

// Whether the host would run the file at `path`. Windows goes by the name a
// file has; Linux asks that someone may execute it, and a link is what it
// leads to.
@(private = "file")
is_program :: proc(path: string) -> bool {
	when ODIN_OS == .Windows {
		return os.is_file(path)
	} else {
		info, err := os.stat(path, context.temp_allocator)
		return err == nil && info.type == .Regular && info.mode & os.Permissions_Execute_All != {}
	}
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
		return clean_path(full, allocator), nil
	}
}

// The entries of the directory `dir`, in temporary storage. `core:os` reads `C:` as the root
// of that drive, where Windows means the directory the drive is at, and refuses `\` alone, so
// those two are listed by their absolute path. No other is, as that drops a name's last dot
// or space.
list_directory :: proc(dir: string) -> ([]os.File_Info, os.Error) {
	listed := dir
	when ODIN_OS == .Windows {
		if strings.has_suffix(dir, ":") || dir == `\` || dir == "/" {
			listed = absolute_path(dir, context.temp_allocator) or_else dir
		}
	}
	return os.read_all_directory_by_path(listed, context.temp_allocator)
}

// `path` with the host's separators written `/`, temporary where that changes
// it. Only Windows separates with `\`; on Linux that is a character of a name,
// and `a\b.loke` is a file beside the directory `a`.
forward_slashes :: proc(path: string) -> string {
	when ODIN_OS == .Windows {
		out, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
		return out
	} else {
		return path
	}
}

// `path` relative to `base`, temporary and `/`-separated, and whether it is `base`
// or below it. Only a `..` component leads outside: `..input.loke` is a name.
path_below :: proc(base, path: string) -> (relative: string, below: bool) {
	found, err := filepath.rel(base, path, context.temp_allocator)
	relative = forward_slashes(found)
	below = err == nil && relative != ".." && !strings.has_prefix(relative, "../")
	when !PATHS_FOLD_CASE {
		// `filepath.rel` takes `/work/Stock` for `/work/stock` on every host.
		cleaned_base := clean_path(base, context.temp_allocator)
		cleaned_path := clean_path(path, context.temp_allocator)
		below &&= strings.has_prefix(cleaned_path, cleaned_base)
	}
	return relative, below
}

// Produces a temporary absolute, cleaned, `/`-separated path, with no short name of the
// host's (`expand_short_names`).
canonical_dir :: proc(path: string) -> string {
	absolute, abs_err := absolute_path(path, context.temp_allocator)
	return expand_short_names(forward_slashes(clean_path(abs_err == nil ? absolute : path, context.temp_allocator)))
}

// Whether the host reads two spellings of a path that differ only by case as
// one file, as Windows does. Package and file identity must agree with it.
PATHS_FOLD_CASE :: ODIN_OS == .Windows

when PATHS_FOLD_CASE {
	foreign import ntdll "system:ntdll.lib"

	foreign ntdll {
		// One UTF-16 unit in the system's uppercase table, which is what an
		// NTFS volume and `CompareStringOrdinal` compare names by.
		RtlUpcaseUnicodeChar :: proc "system" (unit: u16) -> u16 ---
	}
}

// `dir`, already canonical, as the host compares it. This folding is the one
// identity the compiler gives a spelling: `same_spelling` and `path_digest`
// are defined by it, so the three agree on whether two names are one.
//
// Windows compares a name unit by unit in its uppercase table, which no
// Unicode case mapping reproduces: lowercasing folds `İ` with `i` and `ẞ` with
// `ß`, which a volume holds as two files each. So the key is that table's
// answer, with an ASCII letter left lowercase, as the table's own image never
// is, which keeps an ASCII path's key readable. A character past the BMP is two
// surrogates, and the table folds neither.
dir_key :: proc(dir: string, allocator := context.temp_allocator) -> string {
	when PATHS_FOLD_CASE {
		b := strings.builder_make(0, len(dir), allocator)
		for r in dir {
			folded := r
			if r >= 0x80 && r < 0x10000 {
				folded = rune(RtlUpcaseUnicodeChar(u16(r)))
			}
			if 'A' <= folded && folded <= 'Z' {
				folded += 'a' - 'A'
			}
			strings.write_rune(&b, folded)
		}
		return strings.to_string(b)
	} else {
		return strings.clone(dir, allocator)
	}
}

// Whether the host reads `a` and `b`, alike but for their case, as one path.
same_spelling :: proc(a, b: string) -> bool {
	when PATHS_FOLD_CASE {
		return dir_key(a) == dir_key(b)
	} else {
		return a == b
	}
}

// The identity the compiler gives a path: absolute, cleaned, `/`-separated,
// compared as the host compares them.
path_key :: proc(path: string, allocator := context.temp_allocator) -> string {
	return dir_key(canonical_dir(path), allocator)
}

// FNV-1a distinguishes otherwise identical visible path names.
path_digest :: proc(path: string) -> u64 {
	// Where case tells paths apart the key is the path, so there is nothing to copy.
	return hash.fnv64a(transmute([]byte)(dir_key(path) when PATHS_FOLD_CASE else path))
}
