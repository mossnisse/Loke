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
// few values, and symbols as frequent as the Fibonacci numbers, for codes of 15 bits.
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
	skewed := make([dynamic]byte)
	count, next := 1, 1
	for symbol in 0 ..< 20 {
		for _ in 0 ..< count {
			append(&skewed, byte(symbol))
		}
		count, next = next, count + next
	}
	// Every one apart from its like, by a step that visits each place once.
	scattered := make([]byte, len(skewed))
	for value, i in skewed {
		scattered[i * 7919 % len(skewed)] = value
	}
	mixed := bytes.concatenate([][]byte{few[:30001], noise, run, few})
	sources := make([dynamic]Compress_Source)
	append(&sources, ..[]Compress_Source{
		{"empty", nil}, {"one", noise[:1]}, {"run", run}, {"noise", noise},
		{"few", few}, {"skewed", scattered}, {"mixed", mixed},
	})
	return sources[:]
}
