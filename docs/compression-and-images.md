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
| 2 | [Decompression: `deflate` and `zlib`](#2-decompression) | 1 | Done |
| 3 | [Compression: `deflate` and `zlib`](#3-compression) | 2 | Done |
| 4 | [`core:image` and the PNG reader](#4-coreimage-and-the-png-reader) | 2 | Done |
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

Done. The API is in [`core:compress/deflate`](standard-library.md#corecompressdeflate)
and [`core:compress/zlib`](standard-library.md#corecompresszlib), and its tests in
[Standard-library verification](compiler-architecture.md#standard-library-verification).

Measured on 2026-12-23 at `-opt=speed`: 240 to 340 MB/s of output on DerpMiner's
image data and an executable, about half of zlib-ng's 430 to 630, into reserved room.
An output that has to grow costs about a tenth more. Tune it from
`bench/compress.loke`.

## 3. Compression

Done. The API is in [`core:compress/deflate`](standard-library.md#corecompressdeflate)
and [`core:compress/zlib`](standard-library.md#corecompresszlib), its tests in
[Standard-library verification](compiler-architecture.md#standard-library-verification),
and `bench/compress.loke` prints the speed of both directions.

Measured on 2026-12-23 at `-opt=speed`, on the data of
[Measurements](#measurements-behind-the-design), beside zlib-ng's levels 6 and 1:

| Data | `Default` | Level 6 | `Fast` | Level 1 |
| --- | --- | --- | --- | --- |
| Captures, adaptive | 44.2%, 37 MB/s | 44.2%, 44 MB/s | 46.5%, 85 MB/s | 65.4%, 161 MB/s |
| Captures, none | 54.4%, 46 MB/s | 54.5%, 59 MB/s | 56.9%, 72 MB/s | 69.7%, 135 MB/s |
| Maps, adaptive | 29.7%, 58 MB/s | 29.6%, 66 MB/s | 31.9%, 110 MB/s | 42.3%, 251 MB/s |
| Maps, none | 35.7%, 69 MB/s | 35.5%, 82 MB/s | 38.5%, 104 MB/s | 45.9%, 226 MB/s |

A capture of 1280 x 720 then takes about 75 ms at `Default` and 33 ms at `Fast`.

## 4. `core:image` and the PNG reader

Done. The APIs are in [`core:image`](standard-library.md#coreimage) and
[`core:image/png`](standard-library.md#coreimagepng), and their tests in
[Standard-library verification](compiler-architecture.md#standard-library-verification).

Measured on 2026-12-23 at `-opt=speed`, a compressed 1280 x 720 capture of DerpMiner's
decodes in 20 to 23 ms, about a third less than its own reader takes, and its content
textures in 3.6 ms, against 5.3.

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

To be settled in the milestone that meets it:

- Whether capturing should move to another thread, if encoding takes longer than
  a frame (milestone 6). That is DerpMiner's choice; the library starts no
  threads.
