// Child processes for the compiler and its test harness, which both import it:
// `lokec` waits on clang and NASM, and the harness on everything it launches.
package subprocess

import "base:runtime"
import "core:os"
import "core:strings"
import "core:time"

// `os.process_exec`, but idle while the child runs: the core one spins on its
// pipes, starving the children a parallel build waits for.
//
// With a nonzero `deadline`, a child that has not closed its output and exited by then
// is ended with every process it started, and `err` is `.Timeout`; `stdout` and
// `stderr` keep what it wrote. The tree is ended, not just the child, so nothing a
// stalled launch started outlives its deadline. Descendants still running when the
// child finishes in time are left alone, since some tools, like the MSVC linker's PDB server, are
// meant to outlive the process that started them.
//
// With `ends_with_caller`, a child still running when this process ends, however it
// ends, is ended too: on Windows with what it started, and on Linux, which always ends
// the child, what it started is in this process's group unless there is a `deadline`.
//
// Any other `err` from a child that did start, `allocator` running out among
// them, also leaves the output read so far, and the child is ended.
run :: proc(
	desc: os.Process_Desc,
	allocator: runtime.Allocator,
	deadline: time.Duration = 0,
	ends_with_caller := false,
) -> (
	state: os.Process_State,
	stdout, stderr: []byte,
	err: os.Error,
) {
	// The host ends each text at a NUL, so one inside would launch something else.
	if holds_nul(desc.command) || holds_nul(desc.env) || holds_nul({desc.working_dir}) {
		return {}, nil, nil, os.General_Error.Invalid_Command
	}
	started := time.tick_now()
	streams := [2]Capture{{bytes = make([dynamic]byte, allocator)}, {bytes = make([dynamic]byte, allocator)}}
	defer for stream in streams {
		os.close(stream.pipe)
	}
	process: os.Process
	tree: Tree
	{
		// Our copies of the write ends close here, before reading, or the reads
		// never see EOF.
		stdout_w, stderr_w: ^os.File
		streams[0].pipe, stdout_w = os.pipe() or_return
		defer os.close(stdout_w)
		streams[1].pipe, stderr_w = os.pipe() or_return
		defer os.close(stderr_w)
		process, tree = start(desc, stdout_w, stderr_w, ends_tree = deadline > 0, ends_with_caller = ends_with_caller) or_return
	}
	defer release(tree)

	fine_timer(true)
	defer fine_timer(false)
	for err == nil && !(streams[0].done && streams[1].done) {
		advanced: bool
		advanced, err = drain(streams[:])
		if err != nil {
			break
		}
		if remaining(started, deadline) == 0 {
			err = os.General_Error.Timeout
		} else if !advanced {
			time.sleep(time.Millisecond)
		}
	}
	if err != nil {
		end(process, tree)
	}
	if err == os.General_Error.Timeout {
		// What was written before the end may still be queued. A writer that
		// escaped it could go on for ever, so no more than a full pipe is read.
		for _ in 0 ..< PIPE_CAPACITY / CHUNK {
			if advanced, _ := drain(streams[:]); !advanced {
				break
			}
		}
	}
	stdout, stderr = streams[0].bytes[:], streams[1].bytes[:]
	// `os.process_wait` releases the process handle, whether or not it succeeds,
	// except when it times out.
	wait: Wait_Proc = os.process_wait
	if wait_override != nil {
		wait = wait_override
	}
	wait_err: os.Error
	state, wait_err = wait(process, os.TIMEOUT_INFINITE if err != nil else remaining(started, deadline))
	if wait_err == os.General_Error.Timeout {
		end(process, tree)
		state, _ = os.process_wait(process)
	}
	// A failed wait leaves `state` zero, which reads as a clean exit, so it
	// reaches the caller; a read error before it is the first cause and wins.
	if err == nil {
		err = wait_err
	}
	return
}

// Replaces `os.process_wait` for `run` on this thread, so a test can make the
// wait fail; nil means the real one.
@(thread_local)
wait_override: Wait_Proc

Wait_Proc :: proc(process: os.Process, limit: time.Duration) -> (os.Process_State, os.Error)

// What is left of `deadline` since `started`: 0 once it has passed, and
// `os.TIMEOUT_INFINITE` when there is none.
@(private = "file")
remaining :: proc(started: time.Tick, deadline: time.Duration) -> time.Duration {
	if deadline <= 0 {
		return os.TIMEOUT_INFINITE
	}
	return max(deadline - time.tick_since(started), 0)
}

@(private = "file")
Capture :: struct {
	pipe:  ^os.File,
	bytes: [dynamic]byte,
	done:  bool, // the writers are gone
}

// The most one read takes.
@(private = "file")
CHUNK :: 4096

// At least what a pipe of `os.pipe` holds on either host.
@(private = "file")
PIPE_CAPACITY :: 64 * 1024

// One read from each pipe that holds anything, so neither starves the other or
// the deadline; `advanced` when one gave bytes or its end.
@(private = "file")
drain :: proc(streams: []Capture) -> (advanced: bool, err: os.Error) {
	for &stream in streams {
		if stream.done {
			continue
		}
		buf: [CHUNK]byte
		n := 0
		has_data: bool
		has_data, err = os.pipe_has_data(stream.pipe)
		if has_data {
			n, err = os.read(stream.pipe, buf[:])
		}
		if err == .EOF || err == .Broken_Pipe {
			stream.done, err = true, nil
		}
		_, append_err := append(&stream.bytes, ..buf[:n])
		if err == nil {
			err = append_err
		}
		if err != nil {
			return
		}
		advanced ||= n > 0 || stream.done
	}
	return
}

@(private = "file")
holds_nul :: proc(texts: []string) -> bool {
	for text in texts {
		if strings.index_byte(text, 0) >= 0 {
			return true
		}
	}
	return false
}
