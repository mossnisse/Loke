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
| 1 | [`checksum.Adler32`](#1-checksumadler32) | | Done |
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

Done. The API is in [`core:checksum`](standard-library.md#corechecksum), and
`tests/run/lib_checksum_adler32.loke` tests it.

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
	limit: int, max_distance: int = 32768) -> Result(int, Error);
```

`zlib` offers both calls and omits `max_distance`. Its codes add `Unsupported`
for a preset dictionary and `Bad_Checksum` for an Adler-32 mismatch.

In both packages, `decompress_into` consumes one stream and leaves any suffix
for the caller. Count the last partial byte of DEFLATE, excluding whole bytes
held in the bit reader. The zlib count includes its header and four-byte
trailer. `decompress` requires exactly one stream and reports `Trailing_Data`
at the first unused byte.

Start from DerpMiner's `src/png/decode.loke`, which has a 64-bit bit reader, a
10-bit lookup table, and all three block kinds. Loke and DerpMiner have the same
licence and copyright holder. Change these points:

- A match distance must fit both `max_distance` and the bytes written by this
  call, including earlier blocks. A caller-supplied bound outside 1 to 32768
  panics. Validate the zlib header, including `CINFO <= 7`, before passing
  `1 << (CINFO + 8)` to `deflate.decompress_into`. At the returned offset in
  the payload, check the trailer against the bytes just appended. Restore
  the original output length on any error, including a short or bad trailer.
- Build all 32 five-bit fixed distance codes. Reject distance symbols 30 and
  31 before indexing the distance tables, and literal/length symbols 286 and
  287 before looking up a length.
- Reject oversubscribed trees at construction. Require a complete code-length
  tree and a literal/length tree containing end-of-block (256). The only
  incomplete trees allowed are a single one-bit end-of-block code, a single
  one-bit distance code, or an empty distance tree. Reject any match with an
  empty distance tree and any use of an unassigned code.
- Copy a match in slices where it does not overlap itself, not a byte at a time.
- Replace `.none` with a code and an offset at each failure.

**Tests:**

- Streams written by hand and pinned as bytes, one for each block kind and each
  refusal, so that our reader and writer cannot share a mistake.
- Empty raw streams with fixed codes (`03 00`) and a dynamic end-of-block
  code alone (`05 c0 81 08 00 00 00 00 20 7f eb 03`). Reject `03 3e` and
  `03 7e` for reserved distance symbols.
- After 257 literals, a distance of 257 fails with a 256-byte zlib window
  and succeeds with a 512-byte window. A distance of 256 works in both.
- Append a sentinel byte to each kind of stream. Check the consumed count
  and the `Trailing_Data` offset. With a nonempty output prefix, check that
  a truncated trailer and a wrong checksum both leave the prefix alone.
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

1. A bit writer and `Level.Stored`. Split input into blocks of at most 65,535
   bytes. Empty input still needs one final block.
2. Matching. Hash chains over the 32 KiB window; compare eight bytes at a time and
   find the first difference with `math.trailing_zeros`. `Fast` looks at one
   candidate. `Default` follows a bounded chain and defers a match by one byte
   when the next is longer.
3. Coding. Collect a fixed number of tokens and track how many input bytes
   they cover. Build codes limited to 15 bits (7 for the code of code lengths).
   Compare the exact sizes of fixed and dynamic coding with the cost of
   storing the same bytes using step 1. Count each stored block's three header
   bits, padding to the next byte boundary and four length bytes. Start at the
   current bit position and set the final flag only on the last block of the
   stream. Write the smallest representation.

Both levels share the coder and differ only in search bounds.

**Tests:**

- Round trips through our own reader at every level: empty input, one byte,
  lengths around 258, 32768, and 65535, long runs, random bytes, text, and
  symbol counts skewed enough to reach the 15-bit limit.
- Check stored sizes and final flags at 65,535 and 65,536 bytes, including
  after a block ending mid-byte. Compare predicted and actual stored sizes
  for a batch of matches covering more than 65,535 bytes.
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
Header :: struct { width: int, height: int }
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
- **`read_header` returns dimensions only.** Check the signature and first
  chunk (`IHDR`), including its fields and CRC, then stop. A caller can refuse
  a size before decoding. A later `tRNS` chunk can still change the format.
- **`decode` reads every valid still PNG** within the size limits, including
  Adam7 interlacing. Return the smallest `Format` that preserves the samples
  and explicit alpha. Expand palettes to `Rgb8` and scale 1-, 2- and 4-bit grey
  to `Gray8`. With `tRNS`, add alpha to indexed, grey or RGB pixels. Compare
  grey and RGB keys at the original sample depth before scaling. Palette
  entries beyond the alpha table are opaque.
- **Check sizes separately.** Reject a pixel count above `max_pixels` (zero
  selects a default). Check that the count times the decoded bytes per pixel
  fits before allocating pixels. Check all size arithmetic for overflow and
  return a limit error before an operation could panic.
- **Bound inflation by the exact filtered size.** For each nonempty pass,
  count `pass_height * (1 + ceil(pass_width * bits_per_pixel / 8))` bytes
  using the file's packed bits per pixel. The extra byte is the row filter.
  Use one pass for a noninterlaced image. Check the total against the
  [expansion bound](#decisions-for-every-package-here) for the combined
  `IDAT` payloads. Pass that exact total as the limit to `zlib.decompress_into`.
  Check that the output grew by exactly that many bytes before allocating
  pixels. The return value counts compressed bytes consumed. Allow unused bytes
  only in the [last IDAT](https://www.w3.org/TR/png-3/#11IDAT) and check
  every chunk's CRC, including those unused bytes.
- **`Error` is a code and an offset.** The codes tell apart not a PNG, a file cut
  short, a bad checksum, a bad header, a bad or misplaced chunk, bad image data,
  a limit, and allocation failure.

**Tests:**

- [PngSuite](http://www.schaik.com/pngsuite/): decode every valid file and compare
  its pixels with Odin's `core:image/png`; refuse every corrupt one. Confirm
  that its licence allows a copy in `tests/` before adding it.
- One small file for each filter, cut at every length and with each bit flipped.
- Pairs with identical `IHDR` and different `tRNS` presence for indexed, grey
  and RGB images. Check equal headers, decoded formats and alpha values.
- An 8192 × 32 noninterlaced one-bit grey image of zeros with filter zero uses
  32,800 filtered bytes and 262,144 decoded bytes. Compress it enough that
  the decoded size exceeds 1032 times the compressed size and check that
  decoding succeeds. Include a tiny Adam7 image with empty passes and
  streams one filtered byte short and one too long.
- Split a zlib trailer across two `IDAT` chunks. Check unused bytes in the
  last chunk with a good CRC and a bad one.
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

- `src/app/capture.loke`, `src/headless/map.loke` and the RGB fixture in
  `src/world/content_test.loke` pass `Rgb8` views to `png.encode`.
- `src/gfx/resources.loke`, `src/world/tables.loke` and `bench/content.loke`
  share a texture reader. It checks the wanted size with `read_header`,
  translates `png.Error` into the game's content errors and returns RGBA8.
  Keep an `Rgba8` image without copying. Use `widened(.Rgba8)` for `Gray8`,
  `Gray_Alpha8` and `Rgb8`. Continue to reject 16-bit textures.
- Test that the RGB fixture reaches colour averaging and texture upload with
  four bytes per pixel and alpha 255. Check that the reader preserves existing
  alpha and reports a content error for a 16-bit texture.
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
