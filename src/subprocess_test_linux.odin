package lokec

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:testing"
import "core:time"

import "subprocess"

// The shell the subprocess tests give their scripts to, and the scripts.
SUBPROCESS_SHELL :: "/bin/sh"
SUBPROCESS_SHELL_FLAG :: "-c"
// Writes `begun`, then waits on a process of its own for a minute.
SUBPROCESS_WAITS_ON_A_CHILD :: "echo begun; sleep 60; exit 0"
// After a command that writes, keeps the child running for a minute.
SUBPROCESS_THEN_WAITS :: "; sleep 60"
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

// A name is searched for from this process's directory and run from the
// child's, so one found by a relative entry of PATH is the same program there.
@(test)
subprocess_run_finds_a_command_by_a_relative_path_entry :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	root := fmt.tprintf("tests/tmp/relative-path-%d", os.get_pid())
	defer remove_tree(root)
	probe := fmt.tprintf("%s/loke-path-probe", root)
	runnable := os.Permissions_Read_All + {.Write_User, .Execute_User}
	if !testing.expect(
		t, os.make_directory_all(root) == nil && os.write_entire_file(probe, "#!/bin/sh\necho found\n", runnable) == nil,
		"cannot stage the command",
	) {
		return
	}
	before := os.get_env("PATH", context.temp_allocator)
	// Other tests search PATH meanwhile, so its own entries stay.
	os.set_env("PATH", fmt.tprintf("%s:%s", root, before))
	defer os.set_env("PATH", before)
	_, stdout, _, err := subprocess.run(
		os.Process_Desc{command = {"loke-path-probe"}, working_dir = "/"}, context.temp_allocator,
	)
	testing.expectf(t, err == nil, "cannot run the command: %v", err)
	testing.expect_value(t, strings.trim_space(string(stdout)), "found")
}

// A descriptor this process was itself started with, which lacks the mark that
// closes those `core:os` opens, stays here too.
@(test)
subprocess_run_passes_no_unmarked_descriptor :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	SPARE :: 200
	null, opened := linux.open("/dev/null", {.CLOEXEC})
	if !testing.expect_value(t, opened, linux.Errno.NONE) {
		return
	}
	defer linux.close(null)
	_, duplicated := linux.dup2(null, SPARE) // which leaves the mark off
	if !testing.expect_value(t, duplicated, linux.Errno.NONE) {
		return
	}
	defer linux.close(SPARE)
	script := fmt.tprintf("if [ -e /proc/self/fd/%d ]; then echo open; else echo closed; fi", SPARE)
	_, stdout, _, err := subprocess.run(os.Process_Desc{command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	testing.expectf(t, err == nil, "cannot run the child: %v", err)
	testing.expect_value(t, strings.trim_space(string(stdout)), "closed")
}

// Only a child with a deadline leads a process group. Any other shares this
// process's, so a launch above this one that meets its own deadline ends that
// child, and what it started, as well.
@(test)
subprocess_run_groups_a_child_by_its_deadline :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	// The fields of `stat`: the process, its name, state, parent, and group.
	child := os.Process_Desc {
		command = {"/bin/sh", "-c", "read -r pid name state parent group rest < /proc/$$/stat; echo $pid $group"},
	}
	own, _ := linux.getpgrp()
	for deadline in ([]time.Duration{0, time.Minute}) {
		_, stdout, _, err := subprocess.run(child, context.temp_allocator, deadline)
		testing.expectf(t, err == nil, "cannot run the child: %v", err)
		fields := strings.fields(string(stdout), context.temp_allocator)
		if testing.expectf(t, len(fields) == 2, "the child wrote %q", string(stdout)) {
			testing.expect_value(t, fields[1], deadline > 0 ? fields[0] : fmt.tprint(int(own)))
		}
	}
}
