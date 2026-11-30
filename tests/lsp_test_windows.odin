// What tests/lsp_test.odin needs from Windows to hold a server's pipes and
// watch its lifetime.
package tests

import "core:os"
import win32 "core:sys/windows"
import "core:time"

// Prints `ready`, then neither reads its input nor exits.
@(private)
STALLED_CHILD :: []string{"cmd.exe", "/d", "/c", "echo ready& for /l %i in (0,0,1) do @rem"}

// Pipes are created inheritable. A server holding a copy of its own stdin's
// write end would never see the input end.
@(private)
keep_from_child :: proc(end: ^os.File) {
	win32.SetHandleInformation(win32.HANDLE(os.fd(end)), win32.HANDLE_FLAG_INHERIT, 0)
}

// A write to a server that has exited already fails with an error.
@(private)
survive_broken_pipes :: proc() {}

// Whether `process` exits within `limit`, without collecting its status.
@(private)
exits_within :: proc(process: os.Process, limit: time.Duration) -> bool {
	return win32.WaitForSingleObject(win32.HANDLE(process.handle), u32(limit / time.Millisecond)) == win32.WAIT_OBJECT_0
}
