// compiler-guide.md "Inputs and output paths" and design.md "Import statement" on what
// only Windows does to a path: it stops one at `MAX_PATH`, gives it a second, short
// name, and refuses to open a file another process holds.
package tests

import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:testing"

@(private = "file")
write_source :: proc(t: ^testing.T, dir, name, text: string) -> string {
	path := fmt.tprintf("%s\\%s", dir, name)
	testing.expectf(t, os.write_entire_file(path, transmute([]u8)text) == nil, "cannot write %s", path)
	return path
}

// The path of an empty directory in `parent`, with the prefix that lets this process,
// which has not asked for long paths, name anything below it.
@(private = "file")
fresh_directory :: proc(name: string, parent := TMP) -> string {
	path, _ := strings.replace_all(absolute(fmt.tprintf("%s/%s", parent, name)), "/", "\\", context.temp_allocator)
	path = strings.concatenate({`\\?\`, path}, context.temp_allocator)
	remove_tree(path)
	os.make_directory_all(path)
	return path
}

// `lokec` runs on `path`, written without the prefix.
@(private = "file")
expect_compiles :: proc(t: ^testing.T, path: string, flags: []string, holds: ..string) {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, compiler_path(), strings.trim_prefix(path, `\\?\`))
	append(&command, ..flags)
	state, stdout, stderr, err := exec(os.Process_Desc{command = command[:]}, context.allocator)
	testing.expectf(t, err == nil && state.exit_code == 0, "%d-character %s:\n%s", len(command[1]), path, string(stderr))
	for text in holds {
		testing.expectf(t, strings.contains(string(stdout), text), "%d-character %s: no `%s` in\n%s", len(command[1]), path, text, string(stdout))
	}
}

// Every length at which some path of the package, or the directory's own, reaches
// `MAX_PATH`: the shorter file's name is then readable where the longer one's is not.
@(test)
a_deep_package_keeps_every_source_file :: proc(t: ^testing.T) {
	root := fresh_directory("deep")
	defer remove_tree(root)
	for length in ([]int{228, 245, 255, 262, 400}) {
		parent := root
		for len(parent) - len(`\\?\`) + 5 < length {
			left := length - (len(parent) - len(`\\?\`)) - len(`\`) - len(`\dep`)
			// No part so long that a name does not fit, nor so short that none is left.
			part := left if left <= 100 else min(100, left - 10)
			parent = fmt.tprintf("%s\\%s", parent, strings.repeat("d", part, context.temp_allocator))
		}
		dep, app := fmt.tprintf("%s\\dep", parent), fmt.tprintf("%s\\app", parent)
		testing.expect_value(t, len(dep) - len(`\\?\`), length)
		os.make_directory_all(dep)
		os.make_directory_all(app)
		write_source(t, dep, "d.loke", "package dep;\n@(public) answer :: 42;\n")
		write_source(t, dep, "longer_source_name.loke", "package dep;\n@(public) extra :: 7;\n")
		write_source(t, app, "app.loke", "package main;\nimport \"../dep\";\nmain :: proc() { static_assert(dep.answer + dep.extra == 49); }\n")
		expect_compiles(t, dep, {"-doc"}, "answer :: 42", "extra :: 7")
		expect_compiles(t, app, {"-doc"})
	}
}

// Windows does not say what a file it may not open is. It is one of the package's
// sources all the same.
@(test)
a_source_file_in_use_is_reported :: proc(t: ^testing.T) {
	dir := fresh_directory("in_use")
	defer remove_tree(dir)
	write_source(t, dir, "a.loke", "package dep;\n@(public) answer :: 42;\n")
	held := write_source(t, dir, "b.loke", "package dep;\n@(public) extra :: 7;\n")
	file := win.CreateFileW(win.utf8_to_wstring(held, context.temp_allocator), win.GENERIC_READ, 0, nil, win.OPEN_EXISTING, 0, nil)
	if !testing.expect(t, file != win.INVALID_HANDLE_VALUE, "cannot hold the source file") {
		return
	}
	defer win.CloseHandle(file)
	expect_diagnostic(t, {compiler_path(), strings.trim_prefix(dir, `\\?\`), "-doc"}, 1, "L0001", "b.loke")
}

// The second name that Windows gave the directory at `path`, or none.
@(private = "file")
short_name :: proc(t: ^testing.T, path: string) -> string {
	entry: win.WIN32_FIND_DATAW
	search := win.FindFirstFileW(win.utf8_to_wstring(path, context.temp_allocator), &entry)
	if !testing.expectf(t, search != win.INVALID_HANDLE_VALUE, "cannot find %s", path) {
		return ""
	}
	win.FindClose(search)
	short, _ := win.wstring_to_utf8(cstring16(raw_data(entry.cAlternateFileName[:])), -1, context.temp_allocator)
	return short
}

// The long and the short name of one directory, where the parent cannot be listed to
// look either up in, name one package.
@(test)
a_short_name_is_the_same_package :: proc(t: ^testing.T) {
	// Often only the system's volume assigns short names, and the repository is on another,
	// as on GitHub's runners. The temporary directory is then on the first.
	temporary, _ := os.temp_directory(context.temp_allocator)
	root, long, short: string
	for parent in ([]string{TMP, temporary}) {
		root = fresh_directory(fmt.tprintf("loke_short_names_%d", os.get_pid()), parent)
		long = fmt.tprintf("%s\\package_with_a_long_directory_name", root)
		os.make_directory(long)
		short = short_name(t, long)
		if short != "" { break }
		remove_tree(root)
	}
	if short == "" {
		skipped_capability(t, "neither this volume nor the temporary directory's assigns short names")
		return
	}
	defer remove_tree(root)
	app := fmt.tprintf("%s\\app", root)
	os.make_directory(app)
	write_source(t, long, "counter.loke", "package counter;\n@(public) Count :: struct { @(public) n: int }\n")
	write_source(t, app, "app.loke", fmt.tprintf(
		"package main;\nimport a \"../package_with_a_long_directory_name\";\nimport b \"../%s\";\nmain :: proc() {{ x: a.Count = b.Count{{n = 1}}; _ = x; }}\n", short,
	))
	// Everyone may not list `root`, whose entries stay readable.
	icacls :: proc(t: ^testing.T, arguments: ..string) {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, "icacls.exe")
		append(&command, ..arguments)
		state, stdout, _, err := exec(os.Process_Desc{command = command[:]}, context.allocator)
		testing.expectf(t, err == nil && state.exit_code == 0, "icacls: %s", string(stdout))
	}
	plain := strings.trim_prefix(root, `\\?\`)
	expect_compiles(t, app, {"-doc"})
	icacls(t, plain, "/deny", "*S-1-1-0:(RD)")
	defer icacls(t, plain, "/remove:d", "*S-1-1-0")
	expect_compiles(t, app, {"-doc"})
}
