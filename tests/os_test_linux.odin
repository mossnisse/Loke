// What tests/os_test.odin needs from Linux: a symbolic link, which any
// account may make.
package tests

import "core:os"
import "core:testing"

// Makes `link` lead to `target`, a path relative to the link's directory.
@(private)
make_link :: proc(t: ^testing.T, link, target: string, directory: bool) -> (allowed: bool, ok: bool) {
	err := os.symlink(target, link)
	testing.expectf(t, err == nil, "creating a link %s failed: %v", link, err)
	return err == nil, err == nil
}
