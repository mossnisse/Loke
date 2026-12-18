# Review of `core/checksum`

The package is 206 lines and I found one thing to change. The rest of this report says what I looked at and why it should stay.

## Findings

### P3. The catalogue constants and the three aliases have no doc comments

[`CRC32_ISO_HDLC`, `CRC32_ISCSI`, and `CRC64_XZ`](../../core/checksum/checksum.loke#L186) are described with `//` comments, and [`Crc32`, `Crc32c`, and `Crc64`](../../core/checksum/checksum.loke#L204) with none. `api.loki` keeps only doc comments, so the six names a user is most likely to reach for arrive there bare: nothing in the interface file says that `Crc32` is the zlib, gzip, PNG, and ZIP checksum or that `Crc32c` is Castagnoli. The text exists in the source and in the [specification](../standard-library.md#corechecksum). Make the three comments `///`, give each alias the one-line use the specification lists beside it, and regenerate with `lokec core\checksum -api`.

## Structure and cost

- One bit loop in [`tables_of`](../../core/checksum/checksum.loke#L68) serving both register directions, with the non-reflected table derived as the mirror of the reflected one, is the main simplification available in a table-driven CRC and it is already made. `state` holding the register XORed with its start value is what makes `{}` the checksum of nothing; both are explained where they are used.
- [`step_8`](../../core/checksum/checksum.loke#L175) reads one byte per lookup and shifts a running `u64`. I measured an unrolled form (a static `foreach ($j in 0 ..< 8)` indexing `u64(register) >> uint(8*j)`) on 64 MiB, on a machine other work was sharing. At `-opt=speed` the current code was as fast or faster (about 25 ms for CRC-32 and 36 ms for CRC-64, against 31 to 40 ms). At `-opt=none` the unrolled form was faster (about 230 ms against 400 ms). The optimized build is the one that matters for a checksum, so the loop should stay as it is.
- `Crc(T, P).TABLES`, `Crc(T, P).START`, and `Crc(T, P).step_1` are long, and the qualification is required: a bare `START` inside the `impl` is `L0315`, and `self.START` is `L0363`. If the language gains a shorter spelling for an associated constant of the type being implemented, this file is where it would pay most.
- [`valid_params`](../../core/checksum/checksum.loke#L46) accepts exactly `u8` through `u128`. Its doc comment and the specification say "unsigned", which `uint` and `uintptr` also are, and both are refused. The code is the better rule for a checksum that a file format pins; the two sentences could say "a fixed-width unsigned integer". The list is the unsigned row of [`endian.is_fixed_width`](../../core/endian/endian.loke#L135), but that predicate also admits signed integers and floats, so there is nothing to share.
- [`update`](../../core/checksum/checksum.loke#L123) names `count := bytes.len()` for one use in the loop condition beside it, while the tail loop two lines below calls `bytes.len()` directly. It is not worth a change on its own.
- `write` returning `source.len()` unconditionally and `of` building on `update` and `sum` are as small as they can be.
