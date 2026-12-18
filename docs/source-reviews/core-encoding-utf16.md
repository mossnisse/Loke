# Review of `core/encoding/utf16`

Timings are from one run each on a shared machine, built with `-opt=speed`.

## Findings

### P3. `decode` lets its builder grow although the input gives a lower bound

[`decode`](../../core/encoding/utf16/utf16.loke#L81) starts an empty `String_Builder` and [`decode_into`](../../core/encoding/utf16/utf16.loke#L94) appends one rune at a time, so the buffer is reallocated and copied at each growth step. Every unit yields at least one byte, and for the ASCII names Windows mostly returns the count is exact, so reserve it first, as [`encode`](../../core/encoding/utf16/utf16.loke#L53) sizes its buffer from the input:

```loke
builder := strings.init(allocator);
builder.try_reserve(units.len()) or_return .Out_Of_Memory;
decode_into(units, inout builder) or_return;
```

Decoding a 78-unit path went from about 750 ns to 410 ns in a copy of the package with this line. Put it in `decode` only: `decode_into` serves callers that reuse one builder, and `reserve` gives a growing builder exactly the capacity asked for, which would replace its geometric growth with one reallocation per longer name.

### P3. `encode` looks for U+0000 inside the conversion loop, after allocating

[`encode`](../../core/encoding/utf16/utf16.loke#L59) allocates `text.len() + 1` units and then tests every code point for zero, so text with an interior zero allocates and frees a buffer to report `Contains_Zero`. In valid UTF-8 a zero byte occurs only as U+0000, so the test is one `memchr` before the allocation, which is how [`cstrings.from_string`](../../core/cstrings/cstrings.loke#L38) does it and with the package this file already imports:

```loke
if (strings.index_byte(text, 0) != .none) { return .err(.Contains_Zero); }
```

The loop loses a branch and a nested block, and the two zero-rejecting constructors read alike. In a copy of the package, encoding 372 KB of ASCII went from about 535 µs to 503 µs and an 80-byte path was unchanged, so this is a tidiness change with a small gain, not a performance fix.

## Structure and cost

- Four procedures, each doing one thing, with one error type; the size is right. `decode` is `decode_into` plus `try_finish`, so there is one decoder. `length_of` is one call to `slice.index_of`.
- The comment in `encode` records that a `switch` on `try_make` measured 4% faster than `or_return`. That is unusual enough to keep the comment, and worth re-measuring when the compiler's `or_return` lowering changes, since the `or_return .Out_Of_Memory` form used in `decode_into` is shorter.
- `encode` reserves one unit per UTF-8 byte, which is exact for ASCII and up to three times too many otherwise. A counting pass to size it exactly would cost more than the spare capacity for path-sized text.
- `decode_into` validates surrogates and then `try_append` validates the scalar value again in `strings`' `encode_rune`, and `decode`'s `try_finish` validates the whole text a third time; the last is the costly one and is covered in the [`core:strings` review](core-strings.md).
- `decode_into` declares `at` before the `for` although nothing reads it afterwards; `for (at := 0; ...)` would scope it to the loop.
- Cross-package: the pair arithmetic `0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)` and its range tests appear here, in `core/encoding/json/parse.loke` for `\u` escapes, and in `core/term/term.loke` for console input that splits a pair across reads. Neither can call `decode_into`, since they hold one pair and not a slice. A public `utf16.pair(high, low: u16) -> Option(rune)` would let both share the test and the arithmetic; worth adding only if those packages' reviews want it.
- Cross-package: callers convert `utf16.Error` to an `io.Error` in five separate wrappers (`wide_path` and `from_utf16_error` in `core/fs/fs.loke`, `wide` and `from_wide` in `core/os/process.loke`, `wide` in `core/process/process.loke`), each the same `switch` with a different operation or a different code for `Contains_Zero`. The `core:cstrings` callers repeat the pattern. See the note in the [`core:cstrings` review](core-cstrings.md).
- The `Error` members are ordered `Invalid_Data, Out_Of_Memory, Contains_Zero` here and `Contains_Zero, Out_Of_Memory` in `core:cstrings`. Callers match by name, so it does not matter.
