// design.md "@(stack_size=N)" and compiler-guide.md "Stack size": what the
// executable's header reserves.
package tests

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:testing"

// `SizeOfStackReserve`.
@(private = "file")
pe_stack_reserve :: proc(path: string) -> (size: u64, ok: bool) {
	return endian.get_u64((pe_optional_header(path) or_return)[72:], .Little)
}

// The attribute sets the reservation of an executable and of a test build, and
// a program without it has the linker's.
@(test)
stack_size_is_the_reservation_in_the_header :: proc(t: ^testing.T) {
	if _, _, has_clang := host_toolchain(); !has_clang {
		skipped_capability(t, "no usable clang, so nothing is linked")
		return
	}
	os.make_directory(TMP)
	sized := fmt.tprintf("%s/stack-header.exe", TMP)
	tested := fmt.tprintf("%s/stack-header.test.exe", TMP)
	plain := fmt.tprintf("%s/stack-header-plain.exe", TMP)
	if !build_windowed(t, "tests/stack/stack.loke", sized) ||
	   !build_windowed(t, "tests/stack/stack.loke", tested, "-build-mode=test") ||
	   !build_windowed(t, "examples/hello.loke", plain) {
		return
	}
	for expected in ([]struct{path: string, size: u64}{{sized, 8 << 20}, {tested, 8 << 20}, {plain, 1 << 20}}) {
		size, read := pe_stack_reserve(expected.path)
		testing.expectf(t, read && size == expected.size, "%s reserves %d bytes of stack, not %d", expected.path, size, expected.size)
	}
}
