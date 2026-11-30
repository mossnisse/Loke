// What tests/os_test.odin needs from Linux: whether this account may create a
// file link, which any account may.
package tests

import "core:testing"

@(private)
probe_file_link :: proc(_: ^testing.T) -> (allowed: bool, ok: bool) {
	return true, true
}
