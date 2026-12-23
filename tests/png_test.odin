// compiler-architecture.md "Standard-library verification":
// `core:image/png` against Odin's reader over PngSuite.
package tests

import "core:bytes"
import "core:encoding/endian"
import "core:fmt"
import "core:image/png"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

// Every file of PngSuite, which has one for each colour type, depth, interlacing, filter,
// and odd size the format allows, decodes to the pixels Odin's reader makes of it, and
// each broken one is refused for what is wrong with it.
@(test)
pngsuite_decodes_as_elsewhere :: proc(t: ^testing.T) {
	paths, _ := filepath.glob("tests/png/suite/*.png", context.temp_allocator)
	if !testing.expect(t, len(paths) == 176, "tests/png/suite is not whole") {
		return
	}
	root := fmt.tprintf("%s/png", TMP)
	os.make_directory(TMP)
	os.make_directory(root)
	exe := fmt.tprintf("%s/decode.exe", root)
	written := fmt.tprintf("%s/pixels.bin", root)
	build := make([dynamic]string, context.temp_allocator)
	append(&build, compiler_path(), "tests/png/decode.loke", "-o", exe)
	append(&build, ..env_flags())
	run := make([dynamic]string, context.temp_allocator)
	append(&run, launch_path(exe), written)
	append(&run, ..paths)
	for command in ([][]string{build[:], run[:]}) {
		state, _, stderr, err := exec(os.Process_Desc{command = command}, context.temp_allocator)
		if !testing.expectf(t, err == nil && state.exit_code == 0, "%s failed:\n%s", command[0], string(stderr)) {
			return
		}
	}
	output, read_err := os.read_entire_file(written, context.temp_allocator)
	if !testing.expectf(t, read_err == nil, "cannot read %s", written) {
		return
	}

	// One more than each code's place in `png.Code`.
	NOT_PNG, BAD_CHECKSUM, INVALID_HEADER, INVALID_CHUNK :: 1, 3, 4, 5
	rest := output
	for path in paths {
		name := filepath.stem(path)
		if len(rest) == 0 {
			testing.expectf(t, false, "nothing is written for %s", name)
			return
		}
		status := rest[0]
		rest = rest[1:]
		want := byte(0)
		switch {
		case strings.has_prefix(name, "xs"), name == "xcrn0g04", name == "xlfn0g04": want = NOT_PNG
		case name == "xhdn0g08", name == "xcsn0g01":                                 want = BAD_CHECKSUM
		case name == "xdtn0g01":                                                     want = INVALID_CHUNK
		case strings.has_prefix(name, "x"):                                          want = INVALID_HEADER
		}
		testing.expectf(t, status == want, "%s: status %d, not %d", name, status, want)
		if status != 0 {
			continue
		}
		numbers: [4]int
		for &number in numbers {
			value, _ := endian.get_u32(rest, .Little)
			number = int(value)
			rest = rest[4:]
		}
		size := numbers[0] * numbers[1] * numbers[2] * numbers[3]
		pixels := rest[:size]
		rest = rest[size:]

		source, _ := os.read_entire_file(path, context.temp_allocator)
		expected, err := png.load_from_bytes(source, allocator = context.temp_allocator)
		if !testing.expectf(t, err == nil, "Odin refuses %s: %v", name, err) {
			continue
		}
		shape := [4]int{expected.width, expected.height, expected.channels, expected.depth / 8}
		testing.expectf(t, numbers == shape, "%s is %v, not %v", name, numbers, shape)
		testing.expectf(t, bytes.equal(pixels, expected.pixels.buf[:]), "%s has other pixels", name)
	}
	testing.expect(t, len(rest) == 0, "decode.loke wrote more than was asked for")
}
