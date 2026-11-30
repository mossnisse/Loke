// standard-library.md "Filesystem operations": what each operation does with a
// file link, which only a machine allowed to create one can observe.
package tests

import "core:fmt"
import "core:os"
import "core:testing"

@(test)
file_links_act_on_their_names :: proc(t: ^testing.T) {
	if !has_backend(t, "core:fs") {
		return
	}
	os.make_directory(TMP)
	allowed, ok := probe_file_link(t)
	if !ok {
		return
	}
	if !allowed {
		skipped_capability(t, "this account may not create a file link")
		return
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
		os.Process_Desc{command = []string{launch_path(exe)}},
		context.allocator,
	)
	testing.expectf(t, run_err == nil, "cannot run %s", exe)
	testing.expectf(t, run_state.exit_code == 0, "exited with %d:\n%s", run_state.exit_code, string(run_stderr))
	testing.expectf(
		t,
		normalise(string(stdout)) == normalise(string(expected)),
		"expected %q, got %q",
		normalise(string(expected)),
		normalise(string(stdout)),
	)
}
