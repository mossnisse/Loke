// compiler-architecture.md "Standard-library verification":
// `core:compress`'s compressors against Odin's decompressor.
package tests

import "core:bytes"
import "core:compress/zlib"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:testing"

// Every stream tests/compress/streams.loke writes decompresses to its source
// with a decoder that shares nothing with Loke's, checksum included.
@(test)
compressed_streams_decompress_elsewhere :: proc(t: ^testing.T) {
	root := fmt.tprintf("%s/compress", TMP)
	os.make_directory(TMP)
	os.make_directory(root)
	sources := make([dynamic]string, context.temp_allocator)
	append(&sources, "docs/standard-library.md", "docs/grammar.md")
	for source in compress_sources() {
		path := fmt.tprintf("%s/%s", root, source.name)
		if !testing.expectf(t, os.write_entire_file(path, source.data) == nil, "cannot write %s", path) {
			return
		}
		append(&sources, path)
	}

	exe := fmt.tprintf("%s/streams.exe", root)
	written := fmt.tprintf("%s/streams.bin", root)
	build := make([dynamic]string, context.temp_allocator)
	append(&build, compiler_path(), "tests/compress/streams.loke", "-o", exe)
	append(&build, ..env_flags())
	run := make([dynamic]string, context.temp_allocator)
	append(&run, launch_path(exe), written)
	append(&run, ..sources[:])
	for command in ([][]string{build[:], run[:]}) {
		state, _, stderr, err := exec(os.Process_Desc{command = command}, context.temp_allocator)
		if !testing.expectf(t, err == nil && state.exit_code == 0, "%s failed:\n%s", command[0], string(stderr)) {
			return
		}
	}

	streams, read_err := os.read_entire_file(written, context.temp_allocator)
	if !testing.expectf(t, read_err == nil, "cannot read %s", written) {
		return
	}
	for path in sources {
		want, _ := os.read_entire_file(path, context.temp_allocator)
		for level in ([]string{"Default", "Fast", "Stored"}) {
			length, _ := endian.get_u32(streams, .Little)
			stream := streams[4:][:length]
			streams = streams[4 + length:]
			got: bytes.Buffer
			defer bytes.buffer_destroy(&got)
			err := zlib.inflate(stream, &got, expected_output_size = len(want))
			testing.expectf(t, err == nil, "%s at %s: %v", path, level, err)
			testing.expectf(t, bytes.equal(got.buf[:], want), "%s at %s decompressed to something else", path, level)
		}
	}
	testing.expect(t, len(streams) == 0, "streams.loke wrote more than was asked for")
}

@(private = "file")
Compress_Source :: struct {
	name: string,
	data: []byte,
}

// Inputs that reach each kind of block and code: nothing, one byte, a run, noise,
// few values, and codes of 15 bits.
@(private = "file")
compress_sources :: proc() -> []Compress_Source {
	context.allocator = context.temp_allocator
	run := make([]byte, 200000)
	noise := make([]byte, 100000)
	few := make([]byte, 100000)
	state := u32(1)
	for i in 0 ..< len(noise) {
		state = state * 1664525 + 1013904223
		noise[i] = byte(state >> 24)
		few[i] = 'a' + byte((state >> 16) % 3)
	}
	// No four bytes come twice, so nothing matches, and ten of the symbols are as
	// frequent as the Fibonacci numbers, for which a code would be deeper still.
	deep := make([]byte, 4 * 4096)
	rare, left, next := byte(32), 1, 2
	last := 1
	for i in 0 ..< len(deep) {
		j := uint(i % 4)
		deep[i] = byte(8 * int(j) + (i / 4 >> (3 * j)) & 7)
		if deep[i] == 0 && rare < 42 {
			deep[i] = rare
			left -= 1
			if left == 0 {
				rare += 1
				left = next
				last, next = next, last + next
			}
		}
	}
	mixed := bytes.concatenate([][]byte{few[:30001], noise, run, few})
	sources := make([dynamic]Compress_Source)
	append(&sources, ..[]Compress_Source{
		{"empty", nil}, {"one", noise[:1]}, {"run", run}, {"noise", noise},
		{"few", few}, {"deep", deep}, {"mixed", mixed},
	})
	return sources[:]
}
