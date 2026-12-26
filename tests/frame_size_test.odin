package tests

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

// A `Big` of tests/frames/large_values.loke, and what a frame may hold beside them.
@(private = "file")
BIG_BYTES :: 2048 * 8 + 32
@(private = "file")
OTHER_BYTES :: 1024

// compiler-architecture.md "LLVM and toolchain": what clang puts in each frame of an
// optimized build. Large locals and temporaries that never live at once share their
// storage, and a boxed literal, an initial value, and a clone take no copies.
@(test)
frames_hold_what_lives_at_once :: proc(t: ^testing.T) {
	clang, flags, ready, _ := toolchain_report()
	if !ready {
		skipped_capability(t, "no clang or C toolset, so no frame is laid out")
		return
	}
	dir := fmt.tprintf("%s/frames", TMP)
	os.make_directory(TMP)
	os.make_directory(dir)
	module := fmt.tprintf("%s/large_values.ll", dir)
	command := []string{compiler_path(), "tests/frames/large_values.loke", "-emit-ll", "-o", fmt.tprintf("%s/large_values.exe", dir)}
	compiled, _, report, compile_err := exec(os.Process_Desc{command = command}, context.temp_allocator)
	if !testing.expectf(t, compile_err == nil && compiled.exit_code == 0, "the case does not compile\n%s", string(report)) {
		return
	}
	build := make([dynamic]string, context.temp_allocator)
	append(&build, clang, "-O2", "-S", "-fstack-usage", "-Wno-override-module", module, "-o", fmt.tprintf("%s/large_values.s", dir))
	append(&build, ..flags)
	built, _, reject, build_err := exec(os.Process_Desc{command = build[:]}, context.temp_allocator)
	if !testing.expectf(t, build_err == nil && built.exit_code == 0, "clang does not lay the frames out\n%s", string(reject)) {
		return
	}

	// `<file>:<function>\t<bytes>\tstatic`
	usage, _ := os.read_entire_file(fmt.tprintf("%s/large_values.su", dir), context.temp_allocator)
	frames := make(map[string]int, context.temp_allocator)
	for line in strings.split_lines(string(usage), context.temp_allocator) {
		columns := strings.split(line, "\t", context.temp_allocator)
		if len(columns) >= 2 {
			bytes, _ := strconv.parse_int(columns[1], 10)
			frames[columns[0][strings.last_index_byte(columns[0], ':') + 1:]] = bytes
		}
	}
	Limit :: struct { function: string, bigs: int }
	limits := []Limit {
		{"loke.p.boxed_literal", 0},
		{"loke.p.boxed_wide", 0},
		{"loke.p.boxed_owner", 1},
		{"loke.p.one_local", 1},
		{"loke.p.siblings", 1},
		{"loke.p.replaced", 1},
	}
	for limit in limits {
		bytes, found := frames[limit.function]
		if testing.expectf(t, found, "no frame of `%s` in %v", limit.function, frames) {
			testing.expectf(
				t, bytes <= limit.bigs * BIG_BYTES + OTHER_BYTES,
				"`%s` takes %d bytes of stack, where it may hold %d large values", limit.function, bytes, limit.bigs,
			)
		}
	}
	// The clone members' names hold a type's number, and either may be inlined.
	for function, bytes in frames {
		if strings.contains(function, "clone") {
			testing.expectf(t, bytes <= BIG_BYTES + OTHER_BYTES, "`%s` takes %d bytes of stack", function, bytes)
		}
	}
}
