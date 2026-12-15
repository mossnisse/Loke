package lokec

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "subprocess"

// Held by each subprocess test for its whole run: one counts the process's
// handles, and another's pipe must reach only the children it starts itself.
subprocess_launching: sync.Mutex

@(private = "file")
shell :: proc(script: string) -> os.Process_Desc {
	command := make([]string, 3, context.temp_allocator)
	command[0], command[1], command[2] = SUBPROCESS_SHELL, SUBPROCESS_SHELL_FLAG, script
	return {command = command}
}

// `subprocess.run` releases the process handle it waited on, and the thread
// and job handles it opened, so a compiler that launches clang and NASM, or a
// harness that launches thousands of children, does not accumulate them per
// child. Once each call kept two, and then one, the thread handle Odin's
// `core:os` start leaks.
@(test)
subprocess_run_releases_the_process_handle :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	RUNS :: 32
	child := shell("exit 0")
	// The first launch may open handles that stay for the process's life.
	_, _, _, warm_err := subprocess.run(child, context.temp_allocator)
	if !testing.expectf(t, warm_err == nil, "cannot launch the shell: %v", warm_err) {
		return
	}
	before := open_handle_count()
	for _ in 0 ..< RUNS {
		_, _, _, _ = subprocess.run(child, context.temp_allocator)
	}
	growth := open_handle_count() - before
	testing.expectf(t, growth <= RUNS / 4, "%d launches kept %d handles open", RUNS, growth)
}

// A child still running at its deadline is ended with every process it
// started, so a stalled test fails promptly instead of hanging its harness, and
// what it wrote before then is kept. Here the child waits on a grandchild,
// and both hold, as their stdin, the writing end of a pipe of the test's own:
// only when the grandchild is gone too does its reader see an end.
@(test)
subprocess_run_ends_the_tree_at_its_deadline :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	witness_r, witness_w, pipe_err := os.pipe()
	if !testing.expectf(t, pipe_err == nil, "cannot make a pipe: %v", pipe_err) {
		return
	}
	defer os.close(witness_r)
	child := shell(SUBPROCESS_WAITS_ON_A_CHILD)
	child.stdin = witness_w
	started := time.tick_now()
	state, stdout, err := run_until_it_writes(child, "begun")
	os.close(witness_w)
	testing.expectf(t, err == os.General_Error.Timeout, "a stalled child was reported as %v (exit %d)", err, state.exit_code)
	testing.expectf(t, strings.has_prefix(string(stdout), "begun"), "the output before the deadline was %q", string(stdout))
	testing.expect(t, sees_its_end(witness_r, 10 * time.Second), "the grandchild outlived the deadline")
	testing.expectf(t, time.tick_since(started) < 30 * time.Second, "the deadline was enforced only after %v", time.tick_since(started))
}

// A child inherits its stdio and no other handle, so one started while another
// thread's child has its pipes open cannot keep that child's reads waiting.
// Here the child lives for two seconds, and a pipe of the test's, which it
// was not given, reaches its end while the child runs.
@(test)
subprocess_run_passes_a_child_only_its_stdio :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	witness_r, witness_w, pipe_err := os.pipe()
	if !testing.expectf(t, pipe_err == nil, "cannot make a pipe: %v", pipe_err) {
		return
	}
	defer os.close(witness_r)
	Check :: struct {
		witness_r, witness_w: ^os.File,
		ended:                bool,
	}
	check := Check{witness_r, witness_w, false}
	checker := thread.create_and_start_with_poly_data(&check, proc(check: ^Check) {
		time.sleep(500 * time.Millisecond)
		os.close(check.witness_w)
		check.ended = sees_its_end(check.witness_r, time.Second)
	})
	_, _, _, err := subprocess.run(shell(SUBPROCESS_LIVES_TWO_SECONDS), context.temp_allocator)
	thread.join(checker)
	thread.destroy(checker)
	testing.expectf(t, err == nil, "cannot run the child: %v", err)
	testing.expect(t, check.ended, "the child inherited a handle it was not given")
}

// Runs `child` to a deadline, longer each time until it has written `first`: a
// short one keeps these tests quick, but the deadline counts the child's start,
// which on a loaded machine can take the shell longer than that.
@(private = "file")
run_until_it_writes :: proc(child: os.Process_Desc, first: string) -> (state: os.Process_State, stdout: []byte, err: os.Error) {
	deadlines := [?]time.Duration{500 * time.Millisecond, 2 * time.Second, 8 * time.Second}
	for deadline in deadlines {
		state, stdout, _, err = subprocess.run(child, context.temp_allocator, deadline)
		if strings.has_prefix(string(stdout), first) {
			break
		}
	}
	return
}

// Whether `pipe`'s writers are all gone within `limit`: ending a process
// closes its handles soon after, not at once.
@(private = "file")
sees_its_end :: proc(pipe: ^os.File, limit: time.Duration) -> bool {
	started := time.tick_now()
	for {
		if _, err := os.pipe_has_data(pipe); err != nil {
			return true
		}
		if time.tick_since(started) > limit {
			return false
		}
		time.sleep(50 * time.Millisecond)
	}
}

// A wait that fails leaves the state zero, which reads as a clean exit, so
// `run` must report the failure rather than let a child that may have failed
// pass as one that succeeded.
@(test)
subprocess_run_reports_a_failed_wait :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	subprocess.wait_override = proc(process: os.Process, _: time.Duration) -> (os.Process_State, os.Error) {
		_, _ = os.process_wait(process)
		return {}, os.General_Error.Invalid_Command
	}
	defer subprocess.wait_override = nil
	child := shell("exit 3")
	_, _, _, err := subprocess.run(child, context.temp_allocator)
	testing.expectf(t, err == os.General_Error.Invalid_Command, "a failed wait was reported as %v", err)
}

// Output the allocator has no room for is an error, where a caller would
// otherwise take what is left of it for the whole, and what did fit is kept.
@(test)
subprocess_run_reports_output_it_cannot_keep :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	child := shell(strings.concatenate({"echo ", strings.repeat("x", 6000, context.temp_allocator)}, context.temp_allocator))
	_, none, _, none_err := subprocess.run(child, runtime.nil_allocator())
	testing.expect_value(t, none_err, os.Error(runtime.Allocator_Error.Out_Of_Memory))
	testing.expect_value(t, len(none), 0)

	buffer: [5000]byte
	arena: mem.Arena
	mem.arena_init(&arena, buffer[:])
	_, some, _, some_err := subprocess.run(child, mem.arena_allocator(&arena))
	testing.expect_value(t, some_err, os.Error(runtime.Allocator_Error.Out_Of_Memory))
	testing.expect(t, strings.has_prefix(string(some), "xxx"), "the output that fitted was lost")
}

// What a child wrote before its deadline is kept even where `run` had not read
// it yet. Here the first read's allocation outlasts the deadline, with the
// rest of the line still in the pipe.
@(test)
subprocess_run_keeps_what_is_queued_at_its_deadline :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	LINE :: 6000
	line := strings.repeat("x", LINE, context.temp_allocator)
	child := shell(strings.concatenate({"echo ", line, SUBPROCESS_THEN_WAITS}, context.temp_allocator))
	slow :: proc(
		data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location,
	) -> ([]byte, mem.Allocator_Error) {
		time.sleep((^time.Duration)(data)^)
		temp := context.temp_allocator
		return temp.procedure(temp.data, mode, size, alignment, old, old_size, loc)
	}
	// As in `run_until_it_writes`, the first deadline may pass before the shell writes.
	deadlines := [?]time.Duration{500 * time.Millisecond, 2 * time.Second, 8 * time.Second}
	for &deadline in deadlines {
		_, stdout, _, err := subprocess.run(child, mem.Allocator{slow, &deadline}, deadline)
		testing.expectf(t, err == os.General_Error.Timeout, "a stalled child was reported as %v", err)
		if len(stdout) > 0 {
			testing.expect_value(t, len(strings.trim_space(string(stdout))), LINE)
			return
		}
	}
	testing.expect(t, false, "the child wrote nothing within its deadlines")
}

// Each host ends a text at its first NUL, so a child would run with less than it
// was given, or with another variable.
@(test)
subprocess_run_rejects_a_nul :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	plain := shell("exit 0")
	with_command, with_env, with_dir := shell("exit 0\x00 & exit 1"), plain, plain
	with_env.env = {"LOKE_A=one\x00LOKE_B=two"}
	with_dir.working_dir = "tests\x00/absent"
	for child in ([]os.Process_Desc{with_command, with_env, with_dir}) {
		_, _, _, err := subprocess.run(child, context.temp_allocator)
		testing.expect_value(t, err, os.Error(os.General_Error.Invalid_Command))
	}
}

// The deadline holds for a child that keeps writing, whose pipes may never be
// found empty.
@(test)
subprocess_run_keeps_its_deadline_while_the_child_writes :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	child := shell(SUBPROCESS_KEEPS_WRITING)
	started := time.tick_now()
	state, stdout, err := run_until_it_writes(child, "output")
	testing.expectf(t, err == os.General_Error.Timeout, "a writing child was reported as %v (exit %d)", err, state.exit_code)
	testing.expect(t, strings.has_prefix(string(stdout), "output"), "the output before the deadline was lost")
	testing.expectf(t, time.tick_since(started) < 30 * time.Second, "the deadline was enforced only after %v", time.tick_since(started))
}
