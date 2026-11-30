// What tests/lsp_test.odin needs from Linux to hold a server's pipes and watch
// its lifetime.
package tests

import "core:os"
import "core:sys/linux"
import "core:time"

// Prints `ready`, then neither reads its input nor exits.
@(private)
STALLED_CHILD :: []string{"sh", "-c", "echo ready; while :; do :; done"}

// `os.pipe` already creates both ends close-on-exec.
@(private)
keep_from_child :: proc(_: ^os.File) {}

// A write to a server that has exited fails with `EPIPE` rather than ending
// the test runner with `SIGPIPE`. A handler, not `SIG_IGN`: `execve` resets
// it, so the programs the harness starts keep the default.
@(private)
survive_broken_pipes :: proc() {
	action := linux.Sig_Action{handler = proc "c" (_: linux.Signal) {}}
	linux.rt_sigaction(.SIGPIPE, &action, nil)
}

// Whether `process` exits within `limit`, without collecting its status: its
// handle is a pidfd, readable once the process has exited.
@(private)
exits_within :: proc(process: os.Process, limit: time.Duration) -> bool {
	fds := []linux.Poll_Fd{{fd = linux.Fd(process.handle), events = {.IN}}}
	started := time.tick_now()
	for {
		remaining := limit - time.tick_since(started)
		if remaining <= 0 { return false }
		timeout := linux.Time_Spec{time_sec = uint(remaining / time.Second), time_nsec = uint(remaining % time.Second)}
		ready, errno := linux.ppoll(fds, &timeout, nil)
		if errno == .EINTR { continue }
		return errno == .NONE && ready > 0
	}
}
