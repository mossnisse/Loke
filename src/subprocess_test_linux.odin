package lokec

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

import "subprocess"

// The shell the subprocess tests give their scripts to, and the scripts.
SUBPROCESS_SHELL :: "/bin/sh"
SUBPROCESS_SHELL_FLAG :: "-c"
// Writes `begun`, then waits on a process of its own for a minute.
SUBPROCESS_WAITS_ON_A_CHILD :: "echo begun; sleep 60; exit 0"
SUBPROCESS_LIVES_TWO_SECONDS :: "sleep 2"
// Writes `output` without end.
SUBPROCESS_KEEPS_WRITING :: "while :; do echo output; done"

// The descriptors this process has open, the one that lists them aside.
open_handle_count :: proc() -> int {
	entries, _ := os.read_all_directory_by_path("/proc/self/fd", context.temp_allocator)
	return len(entries) - 1
}

// The last entry for a key is the one the child sees, and keys differ by case.
@(test)
subprocess_run_replaces_an_earlier_entry :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	child := os.Process_Desc {
		command = {"/bin/sh", "-c", "echo $LOKE_CASE $LOKE_case"},
		env     = {"LOKE_CASE=first", "LOKE_case=other", "LOKE_CASE=second"},
	}
	_, stdout, _, err := subprocess.run(child, context.temp_allocator)
	testing.expectf(t, err == nil, "cannot run the child: %v", err)
	testing.expectf(t, strings.trim_space(string(stdout)) == "second other", "the child saw %q", string(stdout))
}

// A command that is not there fails to start, where a child that ran and
// failed would look the same to a caller that reads only the exit code.
@(test)
subprocess_run_reports_a_command_it_cannot_find :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	_, _, _, name_err := subprocess.run(os.Process_Desc{command = {"loke-no-such-tool"}}, context.temp_allocator)
	testing.expectf(t, name_err != nil, "a name not on PATH was reported as %v", name_err)
	_, _, _, path_err := subprocess.run(os.Process_Desc{command = {"/loke-no-such-dir/tool"}}, context.temp_allocator)
	testing.expectf(t, path_err != nil, "a path that is not there was reported as %v", path_err)
}
