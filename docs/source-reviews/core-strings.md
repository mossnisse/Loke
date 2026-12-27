# Review of `core/strings`

Timings below are from one run each on a shared machine, built with
`-opt=speed`; read them as ratios, not as absolute numbers.

## Findings

### P2. `trim` tests every rune of the text against the cutset — fixed

[`trim`](../../core/strings/strings.loke#L203) walks the whole text with `rune_offsets()` and calls `index_rune(cutset, codepoint)` for each rune, remembering the first and the last rune that is not in the cutset. Only the two ends can be trimmed, so everything between them is searched for nothing. Twenty calls of `strings.trim(text, " \n")` on 1.3 MB of ordinary lines took 150 ms; a version that stops at the first kept rune from each side took about 1 µs for the same twenty calls.

Scan from the left until a rune is kept, then from the right as [`trim_right_space`](../../core/strings/strings.loke#L186) already does. Both right-hand scans need "the rune that ends at `end`", so that step becomes one private helper and `trim_right_space` loses its inline copy of it:

```loke
// The rune that ends at `end`, and where it starts: there is no reverse rune
// iteration, so back up to the boundary and decode the one rune.
@(private)
last_rune :: proc(text: string_view, end: int) -> (value: rune, start: int) {
	start := floor_boundary(text, end - 1);
	last: rune = 0;
	foreach (codepoint in text[start:end]) { last = codepoint; }
	return {value = last, start = start};
}

trim :: proc(text: string_view, cutset: string_view) -> string_view {
	start := text.len();
	foreach (codepoint, offset in text.rune_offsets()) {
		if (index_rune(cutset, codepoint) == .none) {
			start = offset;
			break;
		}
	}
	end := text.len();
	for (end > start) {
		last, previous := last_rune(text, end);
		if (index_rune(cutset, last) == .none) { break; }
		end = previous;
	}
	return text[start:end];
}
```

The empty-cutset early return is no longer needed, and [`rune_size`](../../core/strings/strings.loke#L220), whose only caller was the old loop, goes away with its second copy of the UTF-8 width thresholds that [`encode_rune`](../../core/strings/builder.loke#L166) also holds. The sketch gave the same result as the present `trim` on 84 combinations of ASCII and multi-byte texts and cutsets, the empty ones included.

### P2. `index` steps one byte at a time where `memchr` could find the candidates — fixed

[`index`](../../core/strings/strings.loke#L91) calls [`matches_at`](../../core/strings/strings.loke#L78) at every offset. Its comment defers a better search "when a measurement asks for one" and already sends a one-byte needle to `memchr`. The same call serves every other needle: let `memchr` find the next occurrence of the needle's first byte and confirm only there. Twenty passes of `strings.count` over 1.24 MB:

| needle | now | `memchr` candidates |
| --- | --- | --- |
| `", "` (400,000 matches) | 20–40 ms | 4–5 ms |
| `"zzz"` (absent) | 21–35 ms | 3–6 ms |
| `"dog, again"` | 20–38 ms | 6–12 ms |
| `"needle-in"` (first byte common) | 18–30 ms | 9–13 ms |
| `"\n"` (one byte) | 3 ms | 3–5 ms |

At the default optimization level the gap is wider (160–270 ms against 17–99 ms). The change needs the byte search on a `[]u8`, since a view cannot be sliced at an arbitrary offset, so the body of [`index_byte`](../../core/strings/strings.loke#L126) moves into a private `find_byte(bytes: []u8, value: u8) -> Option(int)` that `index_byte` calls with `text.bytes()`:

```loke
index :: proc(text: string_view, needle: string_view) -> Option(int) {
	if (needle.len() == 0) { return 0; }
	haystack, wanted := text.bytes(), needle.bytes();
	// No match starts after `last`; a needle longer than the text leaves it negative.
	last := text.len() - needle.len();
	for (offset := 0; offset <= last; offset += 1) {
		offset += find_byte(haystack[offset:last + 1], wanted[0]) or_else break;
		if (matches_at(haystack, offset, wanted)) { return offset; }
	}
	return .none;
}
```

The one-byte special case can stay as a shortcut or go, since the loop covers it. `count`, `replace`, `cut`, `split`, and `contains` all gain through `index`. Confirming with `memcmp` instead of `matches_at` was no faster for short needles and three times faster for an 81-byte needle whose first 60 bytes matched on every line; that is a second step to take only if long needles matter, because it adds a third foreign binding. The worst case stays quadratic, as the comment says; the comment should lose the sentence about waiting for a measurement.

### P2. Every `view`, `finish`, and `copy_string` validates the whole buffer again — fixed

[`view`](../../core/strings/builder.loke#L129) builds its result with `string_view.from_utf8(self.data[:])`, which checks all of the bytes, although the builder accepts only text, runes, and ASCII bytes and so holds valid UTF-8 by construction, as the comment in `view` says. [`copy_string`](../../core/strings/builder.loke#L136) and [`try_copy_string`](../../core/strings/builder.loke#L140) go through `view`, and [`finish`](../../core/strings/builder.loke#L104) and [`try_finish`](../../core/strings/builder.loke#L114) through them, so each one is a validation pass followed by the copy. On a 1.24 MB ASCII builder `view()` took 49 µs of the 388 µs `copy_string` took; on 1.42 MB of Swedish text it took 471 µs of 844 µs, more than the copy itself. `join`, `repeat`, `replace`, `to_upper`, `to_lower`, `utf16.decode`, and every other builder user pay it once per result, and a caller that reads `builder.view()` inside a loop pays it per iteration, which the specification's "borrows the text written so far without allocating" does not suggest.

The library cannot avoid this today: `unsafe.string_view` validates as well. The package already receives one private compiler primitive, `allocate_string`, for a thing a library cannot express. A second one that views known-valid bytes without checking, or an `allocate_string` that takes the builder's bytes, would make `view` constant time and `finish` one copy. Until then, the doc comment of `view` and [the specification](../standard-library.md#string_builder) should say that it costs a pass over the text.

### P3. `String_Builder` stores an allocator its buffer already records — fixed

The [`allocator` field](../../core/strings/builder.loke#L28) is read only by `finish` and `try_finish`. A dynamic array records its allocator, and `x.allocator()` answers it, or `mem.default_allocator()` while the array is unbound ([Dynamic arrays](../design.md#dynamic-arrays)); `core:container`'s `Deque` relies on exactly that instead of keeping a copy. Drop the field, pass `self.data.allocator()` in the two finishers, and [`init`](../../core/strings/builder.loke#L32) becomes one line:

```loke
init :: proc(allocator: Allocator = mem.default_allocator()) -> String_Builder {
	return String_Builder{make([dynamic]u8, 0, 0, allocator)};
}
```

A probe confirmed that `make` with zero capacity binds the supplied allocator, that `allocator()` then answers it, and that the literal takes the temporary without `move`. The struct shrinks by one `Allocator`, and the buffer and the finished string can no longer be told to come from different places.

### P3. `join` grows its buffer step by step although the total is known — fixed

[`join`](../../core/strings/strings.loke#L307) starts from an empty builder and lets `append` grow it, while [`repeat`](../../core/strings/strings.loke#L320) and [`flip_ascii_case`](../../core/strings/strings.loke#L392) reserve first. The comment above the group promises "one growing buffer becomes one string". Summing the lengths and reserving costs one extra pass over `parts`:

```loke
total := 0;
foreach (part in parts) { total += part.len() + separator.len(); }
builder := init(allocator);
builder.reserve(total);
```

Joining 3 short parts went from about 345 ns to 175 ns, and 24 parts from 790 ns to 470 ns; a join of 12,000 parts was unchanged. With an arena allocator the abandoned growth steps also stay in the arena until it is reset, so the reservation saves space there too.

### P3. `prefix_runes` checks its argument with `assert`, the rest of the package with `panic` — fixed

[`prefix_runes`](../../core/strings/strings.loke#L282) uses `assert(limit >= 0, ...)`, which `-no-assert` removes; a negative limit then returns the whole text. [`repeat`](../../core/strings/strings.loke#L323), [`wanted_capacity`](../../core/strings/builder.loke#L157), `append_byte_ascii`, and `encode_rune` use an unconditional `panic`, and the specification says ["negative counts and other programmer mistakes panic"](../standard-library.md#allocating-transformations). Use the `if (...) { panic(...); }` form here as well, with a message in the same shape as the others ("prefix_runes limit is negative").

### P3. Contracts written as `//` comments never reach `api.loki` — fixed

Several rules a caller needs sit in ordinary comments, which interface generation drops, so [`api.loki`](../../core/strings/api.loki) shows bare signatures for them:

- The empty-needle results of `index`, `last_index`, and `count` are in the [block above `contains`](../../core/strings/strings.loke#L53). `count`'s doc comment does not mention `text.len() + 1`, and `last_index`, `contains`, `starts_with`, `ends_with`, and `index_byte` have no doc comment at all; `index_byte`'s ability to answer an offset inside a code point is the one thing its caller must know.
- The [block above `join`](../../core/strings/strings.loke#L300) says the allocating transforms follow the allocator's failure policy and have no `try_` twin. `join` and `repeat` have no doc comment, so the panic on a negative count and the allocation failure on an oversized result are not in the interface.
- `trim_left_space`, `trim_space`, `cut`, `to_lower`, and the `String_Builder` methods `cap`, `try_reserve`, and the `append` family are undocumented beside documented siblings.

Move each rule into a `///` comment on the procedure it describes. The interface file is what [AGENTS.md](../../AGENTS.md) tells a user of the package to read.

### P3. Comments that cite the wrong document or repeat their neighbour — fixed

- [`is_space`](../../core/strings/strings.loke#L165) says "design.md's rule for this package". `design.md` has no rule for white space; the rule is [standard-library.md "Non-allocating queries"](../standard-library.md#non-allocating-queries). Its doc comment and that section also speak of "the ASCII five", but the test accepts six ASCII characters: U+0009 to U+000D and the space.
- [`String_Builder`'s comment](../../core/strings/builder.loke#L20) attributes the `builder: String_Builder = {};` example to `design.md`; it is in [standard-library.md "`String_Builder`"](../standard-library.md#string_builder). The same comment then repeats the doc comment's sentence about the missing arbitrary byte append.
- [`finish`'s comment](../../core/strings/builder.loke#L101) cites `design.md` for strings pointing past a reference-counted header. That statement is in [compiler-architecture.md "Runtime and library boundary"](../compiler-architecture.md#runtime-and-library-boundary).
- The [package comment](../../core/strings/strings.loke#L22) says `String_Builder.copy_string` calls `allocate_string` directly. It calls `copy`; `try_copy_string` is the one that calls the primitive, and could call `try_copy` so the pair reads alike.

None of these is in the `design.md "Heading"` form, so `check-citations.ps1` does not see them.

## Structure and cost

- The split into queries, borrowing iterators, and a builder matches the specification section by section, and the three files are the right size. The iterators carry only a view and at most one flag, and `Lines_Iterator` needs no flag because an empty remainder is exhaustion; keep that.
- Searching on bytes and slicing only at a confirmed match is the right rule for a string type whose slices panic inside a code point, and the comment above `matches_at` explains it well. `index_rune`'s decode loop for a non-ASCII rune could become a byte search for the rune's encoding once `index` is faster, but that needs an encoder that answers "no match" for a non-scalar value where `encode_rune` panics; not worth it without a caller that needs it.
- Every allocating transform builds in a `[dynamic]u8` and copies into string storage, so each result is two allocations and two passes, and `repeat` adds a zero-fill from `resize` before its `memcpy` passes. That follows from string storage having a header a dynamic array lacks, and only a compiler-side "allocate uninitialized string storage" primitive would remove it. Not recommended as a library change.
- `floor_boundary` and `ceil_boundary` differ in one sign, and `reserve`/`try_reserve`, `append_*`/`try_append_*`, `finish`/`try_finish` are twins by the library's `try_` convention. Each is two or three lines; merging them would cost more than it saves.
- `count`, `replace`, and `Split_Iterator.next` each repeat "find, take the part before, continue after". They read clearly as they are, and `count`'s loop condition is redundant with `index` but harmless. `Lines_Iterator.next` could use `cut` for the split, but must still strip `\r` only from a terminated line, so the rewrite saves four lines at most.
- UTF-8 knowledge in this package is `is_boundary`, `encode_rune`, and `rune_size` (removed by the first finding). `core:fmt`'s `Rune_Counter` repeats the continuation-byte test of `is_boundary`; it cannot share it, because `core:fmt` deliberately does not import this package.
