// What tests/os_test.odin needs from Windows: a symbolic link, made the way
// `mklink` makes one.
package tests

import win "core:sys/windows"
import "core:testing"

// Windows' `ERROR_PRIVILEGE_NOT_HELD`, the answer to creating a symbolic link
// without `SeCreateSymbolicLinkPrivilege` or Developer Mode.
@(private = "file")
PRIVILEGE_NOT_HELD :: 1314

// Makes `link` lead to `target`, a path relative to the link's directory.
// Only a missing privilege is a missing capability; any other failure is the
// harness's own and fails the test.
@(private)
make_link :: proc(t: ^testing.T, link, target: string, directory: bool) -> (allowed: bool, ok: bool) {
	flags := win.SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE
	if directory {
		flags |= win.SYMBOLIC_LINK_FLAG_DIRECTORY
	}
	made := win.CreateSymbolicLinkW(
		win.utf8_to_wstring(link, context.temp_allocator),
		win.utf8_to_wstring(target, context.temp_allocator),
		flags,
	)
	if made {
		return true, true
	}
	error := win.GetLastError()
	if error == PRIVILEGE_NOT_HELD {
		return false, true
	}
	testing.expectf(t, false, "creating a link failed with Windows error %d", error)
	return false, false
}
