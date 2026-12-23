# Compression and PNG plan (2026-12-23)

The order of work that gives the standard library DEFLATE, its zlib wrapper, and
PNG, with the decisions each step needs. It is non-normative: an API that ships
moves to [standard-library.md](standard-library.md), its rationale to
[comments.md](comments.md), and its test requirements to
[Standard-library verification](compiler-architecture.md#standard-library-verification).

Update the [status table](#status) as milestones ship, and delete this file when
the last one has.

## Goal

A Loke program can compress and decompress bytes, and write and read PNG files,
with bundled packages only and no C library.

The caller that sets the contract is DerpMiner. Its own `src/png` package writes
its screenshots and maps as valid but uncompressed PNGs, and reads its textures
with an inflate of its own. Its backlog item F58 waits for a core encoder.

## Status

| # | Milestone | Needs | Status |
| --- | --- | --- | --- |
| 1 | [`checksum.Adler32`](#1-checksumadler32) | | Not started |
| 2 | [Decompression: `deflate` and `zlib`](#2-decompression) | 1 | Not started |
| 3 | [Compression: `deflate` and `zlib`](#3-compression) | 2 | Not started |
| 4 | [`core:image` and the PNG reader](#4-coreimage-and-the-png-reader) | 2 | Not started |
| 5 | [The PNG writer](#5-the-png-writer) | 3, 4 | Not started |
| 6 | [DerpMiner uses them](#6-derpminer-uses-them) | 5 | Not started |

Each milestone lands on its own with its specification, tests, `api.loki`, and
changelog line. Milestones 3 and 4 are independent of each other.

## Scope

| Package | Contents |
| --- | --- |
| `core:checksum` | Gains `Adler32`. `Crc32`, which PNG needs, is there. |
| `core:compress/deflate` | Raw DEFLATE, [RFC 1951](https://www.rfc-editor.org/rfc/rfc1951). |
| `core:compress/zlib` | The header and Adler-32 around it, [RFC 1950](https://www.rfc-editor.org/rfc/rfc1950). |
| `core:image` | The pixel types that image formats share. No file format, no processing. |
| `core:image/png` | PNG, [third edition](https://www.w3.org/TR/png-3/). |

Left out:

- **Later, on top of this without changing it:** gzip; a streaming compressor and
  decompressor, as types of their own beside the whole-buffer calls; QOI, TGA,
  and BMP; writing palettes, gamma, and text chunks.
- **Separate decisions:** zstd or LZ4, which suit save files better than DEFLATE.
- **Not planned for `core:`:** JPEG, WebP, and other large codecs; animated PNG;
  resizing, drawing, and colour management.

## Measurements behind the design

Taken on 2026-12-23 with Python's zlib module (zlib-ng 1.3.1) from DerpMiner's
own files: six captures, 20.6 MB of RGB, and the 24 map layers of one 384 x 384
site, 10.6 MB. Each figure is the compressed size as a share of the raw pixels
with their filter bytes. "Adaptive" picks each row's filter by the least sum of
absolute differences, the PNG specification's suggested heuristic.

| Filter | Level | Captures | Maps |
| --- | --- | --- | --- |
| None | 1 | 69.7% | 45.9% |
| None | 6 | 54.5% | 35.5% |
| Paeth on every row | 6 | 45.1% | 29.7% |
| Adaptive | 1 | 65.4% | 42.3% |
| Adaptive | 6, fixed codes only | 56.0% | 35.1% |
| **Adaptive** | **6** | **44.2%** | **29.6%** |
| Adaptive | 9 | 44.2% | 27.8% |

What follows from them:

- **Dynamic Huffman codes are needed from the start.** With fixed codes alone a
  capture is about a quarter larger.
- **The writer filters adaptively.** It takes about ten points off a capture. A
  few flat map layers are smallest unfiltered, too few to need an option.
- **There is no "best" level.** Level 9 gains nothing on captures and under two
  points on maps.

## Decisions for every package here

- **Whole buffers.** Input is a `[]u8` and output a `[dynamic]u8`. An `_into`
  form appends to an array the caller owns, so a container format adds its
  header and trailer without a copy. When it fails, the array holds what it held
  before.
- **Decompression takes a required `limit`.** DEFLATE expands up to 1032 times,
  so a small hostile file could otherwise use up memory. The limit bounds the
  bytes the call adds, and exactly `limit` bytes is allowed. It is not reserved
  up front: the output grows as bytes are decoded.
- **Malformed input is an error, never a panic.** An error is a code and a byte
  offset in the input, as in `core:encoding/json`. A caller's mistake, such as a
  negative limit or an image without pixels, panics.
- **Compressing fails only by allocating**, so `compress` follows the allocation
  policy and `try_compress` reports it. Both cover the working tables as well as
  the output.
- **The same input gives the same bytes** on every target and optimization
  level. A release may change them; the changelog says so. Only what they
  decompress to is a permanent promise.

## 1. `checksum.Adler32`

```loke
Adler32 :: struct { /* private */ }

impl Adler32 {
	of     :: proc(bytes: []u8) -> u32;
	update :: proc(self: inout, bytes: []u8);
	sum    :: proc(self) -> u32;
	write  :: proc(self: inout, source: []u8) -> Result(int, io.Error);
}
```

It has `Crc`'s shape and rules. Adler-32 of no bytes is 1, not 0, so the first
sum is stored less one; the zero value is then the checksum of no bytes, as it is
for `Crc`.

**Tests:** `"Wikipedia"` is `0x11E60398`; every split of a string; and long runs
of `0xFF` around the 5552-byte block after which the sums must be reduced.

## 2. Decompression

```loke
// core:compress/deflate
Code :: enum {
	Unexpected_End, // the stream ends before its last block does
	Invalid_Data,   // a bad block type, stored length, code set, or distance
	Limit_Exceeded, // more output than `limit`
	Trailing_Data,  // bytes after the stream
	Out_Of_Memory,
}
Error :: struct { code: Code, offset: int }

decompress :: proc(source: []u8, limit: int,
	allocator: Allocator = mem.default_allocator()) -> Result([dynamic]u8, Error);

// Appends to `out`, and answers how many bytes of `source` the stream used.
decompress_into :: proc(source: []u8, out: inout [dynamic]u8,
	limit: int) -> Result(int, Error);
```

`zlib` has the same two procedures. Its codes add `Unsupported`, for a preset
dictionary, and `Bad_Checksum`.

Start from DerpMiner's `src/png/decode.loke`, which has a 64-bit bit reader, a
10-bit lookup table, and all three block kinds. Loke and DerpMiner have the same
licence and copyright holder. Change these points:

- A distance may reach back only to where this call began to write, not into
  bytes the caller's array already held.
- Refuse an incomplete code set when it is read, as zlib does, not when a missing
  code is met. The exceptions are a distance code of one symbol and none at all.
- In `zlib`, refuse a distance beyond the window the header declares.
- Copy a match in slices where it does not overlap itself, not a byte at a time.
- Replace `.none` with a code and an offset at each failure.

**Tests:**

- Streams written by hand and pinned as bytes, one for each block kind and each
  refusal, so that our reader and writer cannot share a mistake.
- Streams from Python's zlib at several levels and strategies, pinned with the
  script that made them.
- One valid stream cut at every length and with each bit flipped: an error or a
  bounded result, never a panic.
- Output one byte under, at, and over the limit; an `_into` call that fails after
  output has begun; and allocation failure from a small `mem.Arena`.

## 3. Compression

```loke
// core:compress/deflate, and the same in core:compress/zlib
Level :: enum {
	Default, // lazy matching over the whole window
	Fast,    // the first match found
	Stored,  // no compression
}

compress :: proc(source: []u8, allocator: Allocator = mem.default_allocator(),
	level: Level = .Default) -> [dynamic]u8;
try_compress :: proc(source: []u8, allocator: Allocator = mem.default_allocator(),
	level: Level = .Default) -> Result([dynamic]u8, Allocator_Error);
compress_into :: proc(source: []u8, out: inout [dynamic]u8, level: Level = .Default);
try_compress_into :: proc(source: []u8, out: inout [dynamic]u8,
	level: Level = .Default) -> Status(Allocator_Error);
```

In this order, each step a working compressor:

1. A bit writer and stored blocks: `Level.Stored`.
2. Matching. Hash chains over the 32 KiB window; compare eight bytes at a time and
   find the first difference with `math.trailing_zeros`. `Fast` looks at one
   candidate. `Default` follows a bounded chain and defers a match by one byte
   when the next is longer.
3. Coding. Collect a fixed number of symbols, build codes limited to 15 bits (7
   for the code of code lengths), work out the exact size of the block as stored,
   fixed, and dynamic, and write the smallest. Incompressible input then costs
   only the stored blocks' headers.

Both levels share the coder and differ only in search bounds.

**Tests:**

- Round trips through our own reader at every level: empty input, one byte,
  lengths around 258, 32768, and 65535, long runs, random bytes, text, and
  symbol counts skewed enough to reach the 15-bit limit.
- The same output through Odin's `core:compress/zlib`, from a test in the
  harness. It is an independent decoder, and the harness already has it.
- Pinned output for one small input at each level, which shows a change of bytes
  and any difference between targets.

**Done when** `Default` is within 5% of the zlib level 6 sizes in
[Measurements](#measurements-behind-the-design), and a new `bench/compress.loke`
records throughput in both directions. Speed is recorded first and tuned from
that baseline; this plan promises none.

## 4. `core:image` and the PNG reader

```loke
// core:image
Format :: enum {
	Gray8, Gray_Alpha8, Rgb8, Rgba8,
	Gray16, Gray_Alpha16, Rgb16, Rgba16,
}

// Pixels it owns: rows top to bottom with nothing between them.
Image :: struct { width: int, height: int, format: Format, pixels: [dynamic]u8 }

// Pixels it borrows. `stride` is the bytes from one row to the next; 0 means no gap.
View :: struct { width: int, height: int, format: Format, stride: int, pixels: []u8 }

impl Image {
	view    :: proc(self: ^) -> View;
	widened :: proc(self: ^, format: Format,
		allocator: Allocator = mem.default_allocator()) -> Option(Image);
}
```

```loke
// core:image/png
Header :: struct { width: int, height: int, format: image.Format }
Options :: struct { max_pixels: int }

read_header :: proc(bytes: []u8) -> Result(Header, Error);
decode :: proc(bytes: []u8, allocator: Allocator = mem.default_allocator(),
	options: Options = {}) -> Result(image.Image, Error);
```

- **`core:image` exists from the start.** Moving `Image` out of `png` when a
  second format arrives would break every caller.
- **16-bit samples are in the host's byte order**, so they can be read as `u16`
  or uploaded. `png` swaps them.
- **Alpha is not premultiplied**, and samples are the file's. Gamma and colour
  profile chunks are skipped.
- **`widened` only adds**: grey to RGB, opaque alpha, or 8 bits to 16. Any other
  conversion is `.none`, since dropping colour, alpha, or precision needs a
  choice the caller should make.
- **`decode` reads every valid still PNG**: all colour types, 1 to 16 bits,
  interlaced or not. It answers the smallest `Format` that holds the file's: a
  palette becomes `Rgb8`, or `Rgba8` with transparency, and 1 to 4-bit grey is
  scaled to `Gray8`.
- **Size is checked before pixels are allocated**, against `max_pixels` (zero
  selects a default) and against what the compressed bytes could expand to.
  `read_header` lets a caller that wants one size refuse a file without
  decoding it.
- **`Error` is a code and an offset.** The codes tell apart not a PNG, a file cut
  short, a bad checksum, a bad header, a bad or misplaced chunk, bad image data,
  a limit, and allocation failure.

**Tests:**

- [PngSuite](http://www.schaik.com/pngsuite/): decode every valid file and compare
  its pixels with Odin's `core:image/png`; refuse every corrupt one. Confirm
  that its licence allows a copy in `tests/` before adding it.
- One small file for each filter, cut at every length and with each bit flipped.
- Headers claiming huge sizes, which must fail without a large allocation.

## 5. The PNG writer

```loke
// core:image/png
encode :: proc(source: image.View, allocator: Allocator = mem.default_allocator(),
	level: deflate.Level = .Default) -> [dynamic]u8;
try_encode :: proc(source: image.View, allocator: Allocator = mem.default_allocator(),
	level: deflate.Level = .Default) -> Result([dynamic]u8, Allocator_Error);
```

- It writes the view's format as it is, not interlaced, with no optional chunks.
- Rows are filtered adaptively, and not at all at `Level.Stored`, where filtering
  gains nothing.
- Compressed data is cut into more than one `IDAT` only where a chunk's length
  field, 2^31 - 1 bytes, requires it.
- Writing the file stays with `core:fs`: `fs.write_bytes(path, png.encode(view)[:])`.

**Tests:** round trips of every format, one-pixel sides, and strides with a gap;
the same files through Odin's reader; and pinned bytes for one small image. Add
`examples/png_image.loke`, which draws an image, writes it, and reads it back.

**Done when** a capture and the map layers come within 5% of the adaptive level 6
row of the measurements, and the time to encode a 1280 x 720 capture is recorded.

## 6. DerpMiner uses them

A change in DerpMiner's repository, under its own `AGENTS.md`, against a Loke
build that has milestone 5:

- `src/app/capture.loke`, `src/headless/map.loke`, `src/gfx/resources.loke`,
  `src/world/tables.loke`, and `bench/content.loke` call `core:image/png`.
- A small helper turns `png.Error` into the phrases its content errors use, and
  checks the wanted size with `read_header`.
- `src/png` is removed, and its tests kept only where they check DerpMiner's own
  files.
- F58 asks for export time beside file size, and startup must stay within its
  recorded texture decoding times.

**Done when** F58 is closed. Anything the port shows to be awkward is fixed here
before the API is in a release.

## Open points

Each is settled in the milestone that meets it:

- The default `max_pixels` (milestone 4). DerpMiner's own reader refuses a side
  over 16384.
- Whether capturing should move to another thread, if encoding takes longer than
  a frame (milestone 6). That is DerpMiner's choice; the library starts no
  threads.
