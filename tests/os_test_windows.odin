// What tests/os_test.odin needs from Windows: whether this account may create
// a file link.
package tests

import "core:fmt"
import "core:os"
import win "core:sys/windows"
import "core:testing"

// Windows' `ERROR_PRIVILEGE_NOT_HELD`, the answer to creating a symbolic link
// without `SeCreateSymbolicLinkPrivilege` or Developer Mode.
@(private = "file")
PRIVILEGE_NOT_HELD :: 1314

// Whether this machine may create a file link, asked the way `mklink` asks.
// Only a missing privilege is a missing capability; any other failure is the
// harness's own and fails the test.
@(private)
probe_file_link :: proc(t: ^testing.T) -> (allowed: bool, ok: bool) {
	target := fmt.tprintf("%s/file-link-probe.txt", TMP)
	link := fmt.tprintf("%s/file-link-probe.lnk", TMP)
	os.remove(link)
	if !testing.expectf(t, os.write_entire_file(target, []u8{}) == nil, "cannot write %s", target) {
		return false, false
	}
	defer os.remove(target)
	made := win.CreateSymbolicLinkW(
		win.utf8_to_wstring(link, context.temp_allocator),
		win.utf8_to_wstring(target, context.temp_allocator),
		win.SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE,
	)
	if made {
		os.remove(link)
		return true, true
	}
	error := win.GetLastError()
	if error == PRIVILEGE_NOT_HELD {
		return false, true
	}
	testing.expectf(t, false, "creating a file link failed with Windows error %d", error)
	return false, false
}
