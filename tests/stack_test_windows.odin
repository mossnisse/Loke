// design.md "@(stack_size=N)" and compiler-guide.md "Stack size": what the
// executable's header reserves, and how a stack overflow ends a process.
package tests

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
STACK_OVERFLOW :: 0xC00000FD

@(private = "file")
OVERFLOW_REPORT :: "loke: stack overflow: the thread used its whole stack of 8192 KiB"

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

// The main thread and a `core:thread` one have the stack the attribute asks
// for. Past it, the report names the overflow, and the process ends with the
// system's own status for one: also in the allocator, whose locks and records
// the report must not need, and in optimized frames.
@(test)
stack_overflow_is_reported_and_ends_the_process :: proc(t: ^testing.T) {
	if _, _, has_clang := host_toolchain(); !has_clang {
		skipped_capability(t, "no usable clang, so nothing is linked")
		return
	}
	os.make_directory(TMP)
	for mode in ([]string{"none", "speed"}) {
		exe := fmt.tprintf("%s/stack-%s.exe", TMP, mode)
		if !build_windowed(t, "tests/stack/stack.loke", exe, fmt.tprintf("-opt=%s", mode)) {
			return
		}
		for argument in ([]string{"fits", "thread fits", "overflows", "thread overflows", "allocator overflows"}) {
			state, _, stderr, err := exec(os.Process_Desc{command = []string{launch_path(exe), argument}}, context.temp_allocator)
			if !testing.expectf(t, err == nil, "cannot run %s", exe) {
				return
			}
			overflows := strings.has_suffix(argument, "overflows")
			status := u32(overflows ? STACK_OVERFLOW : 5)
			testing.expectf(t, u32(state.exit_code) == status, "-opt=%s, %s: exited %x, not %x", mode, argument, state.exit_code, status)
			testing.expectf(t, normalise(string(stderr)) == (overflows ? OVERFLOW_REPORT : ""), "-opt=%s, %s: wrote %q", mode, argument, string(stderr))
		}
	}
	// With no standard error, the report goes where a panic's does.
	windowed := absolute(fmt.tprintf("%s/stack-none.exe", TMP))
	exit_code, sent, err := run_debugged(windowed, "overflows")
	testing.expectf(t, err == nil && exit_code == STACK_OVERFLOW, "debugged: exited %x (%v)", exit_code, err)
	testing.expectf(t, sent == OVERFLOW_REPORT + "\n|", "debugged: sent the debugger %q", sent)
}

// A test that overflows fails alone, and says why.
@(test)
stack_overflow_fails_its_test_alone :: proc(t: ^testing.T) {
	if _, _, has_clang := host_toolchain(); !has_clang {
		skipped_capability(t, "no usable clang, so nothing is linked")
		return
	}
	os.make_directory(TMP)
	out := fmt.tprintf("%s/stack-overflow.test.exe", TMP)
	state, stdout, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/stack/stack.loke", "-test", "-o", out}},
		context.temp_allocator,
	)
	report := normalise(string(stdout))
	testing.expectf(t, err == nil && state.exit_code == 1, "exited %d:\n%s\n%s", state.exit_code, report, string(stderr))
	testing.expectf(
		t,
		strings.has_prefix(report, "ok   deep\nFAIL too_deep (") &&
		strings.has_suffix(report, ")\n     " + OVERFLOW_REPORT + "\nok   after\n2 passed, 1 failed"),
		"the report is:\n%s", report,
	)
}
