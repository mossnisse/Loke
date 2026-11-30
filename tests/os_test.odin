// standard-library.md "Filesystem operations": what each operation does with a
// link, which only a machine allowed to create one can observe.
package tests

import "core:fmt"
import "core:os"
import "core:testing"

// The links are made here rather than by the program, so the case needs only
// `core:fs`; tests/os/file_links.loke lists what it is given.
@(test)
file_links_act_on_their_names :: proc(t: ^testing.T) {
	if !has_backend(t, "core:fs") {
		return
	}
	os.make_directory(TMP)
	root := absolute(fmt.tprintf("%s/os-file-links", TMP))
	remove_tree(root)
	os.make_directory(root)
	defer remove_tree(root)
	os.make_directory(fmt.tprintf("%s/directory", root))
	if !testing.expect(t, os.write_entire_file(fmt.tprintf("%s/target.txt", root), "original") == nil, "cannot write target.txt") {
		return
	}
	Link :: struct {
		name, target: string,
		directory:    bool,
	}
	links := []Link {
		{"read.txt", "target.txt", false},
		{"rename.txt", "target.txt", false},
		{"replace.txt", "target.txt", false},
		{"dangling.txt", "missing.txt", false},
		{"directory-link", "directory", true},
	}
	for link in links {
		allowed, ok := make_link(t, fmt.tprintf("%s/%s", root, link.name), link.target, link.directory)
		if !ok {
			return
		}
		if !allowed {
			skipped_capability(t, "this account may not create a link")
			return
		}
	}

	exe := fmt.tprintf("%s/os-file-links.exe", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/os/file_links.loke", "-o", exe}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "cannot run %s", compiler_path()) {
		return
	}
	if !testing.expectf(t, state.exit_code == 0, "compile failed:\n%s", string(stderr)) {
		return
	}
	expected, expected_err := os.read_entire_file("tests/os/file_links.expected", context.allocator)
	if !testing.expect(t, expected_err == nil, "missing tests/os/file_links.expected") {
		return
	}
	run_state, stdout, run_stderr, run_err := exec(
		os.Process_Desc{command = []string{launch_path(exe), root}},
		context.allocator,
	)
	testing.expectf(t, run_err == nil, "cannot run %s", exe)
	testing.expectf(t, run_state.exit_code == 0, "exited with %d:\n%s", run_state.exit_code, string(run_stderr))
	testing.expectf(
		t,
		normalise(string(stdout)) == normalise(string(expected)),
		"expected %q, got %q\n%s",
		normalise(string(expected)),
		normalise(string(stdout)),
		string(run_stderr),
	)
}
