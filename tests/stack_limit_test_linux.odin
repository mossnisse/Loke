package tests

import "core:fmt"
import "core:os"
import "core:sys/linux"
import "core:testing"

// The compiler raises its own stack limit on Linux (src/stack_linux.odin), and
// a program it starts gets back the limit the compiler found: a test build
// `-test` runs reports the soft limit this harness has, which it passed on.
@(test)
a_started_program_has_the_inherited_stack_limit :: proc(t: ^testing.T) {
	limit: linux.RLimit
	if !testing.expect(t, linux.getrlimit(.STACK, &limit) == .NONE, "cannot read this process's stack limit") {
		return
	}
	os.make_directory(TMP)
	source := fmt.tprintf("%s/stack_limit.loke", TMP)
	text := fmt.tprintf(`package stack_limit;

foreign import libc "system:c";

Limit :: struct {{ soft: u64, hard: u64 }}

foreign libc {{
	getrlimit :: proc "c" (resource: i32, limit: ^mut Limit) -> i32 ---;
}}

RLIMIT_STACK :: i32(3);

@(test)
the_limit_is_the_one_inherited :: proc() {{
	limit: Limit = {{}};
	if (getrlimit(RLIMIT_STACK, &mut limit) != 0) {{ panic("getrlimit failed"); }}
	if (limit.soft != u64(%d)) {{ panic("the compiler's own stack limit reached its test build"); }}
}}
`, limit.cur)
	if !testing.expectf(t, os.write_entire_file(source, transmute([]u8)text) == nil, "cannot write %s", source) {
		return
	}
	state, stdout, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), source, "-test", "-o", fmt.tprintf("%s/stack_limit.test", TMP)}},
		context.allocator,
	)
	testing.expectf(
		t, err == nil && state.exit_code == 0,
		"a test build saw another stack limit than %d:\n%s%s", limit.cur, string(stdout), string(stderr),
	)
}
