# Review of `core/encoding/json`

Every rewrite below marked "tested" was applied to a scratch copy of `core/` and run against `tests/run/lib_json.loke` with unchanged output. With all of them applied, the first finding's fix included, the four files go from 1,431 to 1,410 lines before the `Spelling` type is deleted. Timings are from `-opt=speed` builds on a machine other work was sharing; they are given to show orders of magnitude and nothing finer.

## Findings

### P1. Reading a string that had an escape costs a pass over all the escaped text in the document — fixed

[`string_of`](../../core/encoding/json/document.loke#L448) returns a decoded string as `document.decoded.view()[start:end]`. [`String_Builder.view`](../../core/strings/builder.loke#L129) validates its whole buffer as UTF-8 on every call, so one access costs time proportional to all the decoded text the document holds, not to the string asked for. `string_of` is behind [`Value.string`](../../core/encoding/json/document.loke#L206), behind every key that [`Member_Iterator.next`](../../core/encoding/json/document.loke#L331) yields and therefore behind `find` and `require`, and behind every key and string [`Writer.value`](../../core/encoding/json/write.loke#L193) writes. Reading the escaped strings of a document is quadratic in their number. [Documents and values](../standard-library.md#documents-and-values) lists the quadratic uses a caller must avoid (`at` in a loop, a lookup per field) and says a `foreach` is the complete traversal; this one happens inside the `foreach`.

Measured with an array of strings `"item\n number"`, summing `item.string()` lengths in one `foreach`:

| Strings | With the escape | Without it |
| --- | --- | --- |
| 25,000 | 347 ms | |
| 50,000 | 1,345 ms | |
| 100,000 | 5,669 ms | 0 ms |

`json.stringify` of a 24 MB document of 200,000 objects, each with one escaped string, took 24 to 31 seconds; the parse that built it took 55 ms.

The library cannot make `view` constant time today; that is the open finding in [core-strings.md](core-strings.md). This package can avoid the problem by itself, by validating only the bytes it returns. Keep the decoded text as bytes (tested; the three timings above become 0 ms and the `stringify` 133 ms):

```loke
// Document
@(private) decoded: [dynamic]u8,

// string_of
if ((node.info & DECODED_FLAG) != 0) {
	return string_view.from_utf8(document.decoded[start:end]) or_else panic("decoded JSON text is not UTF-8");
}
```

In [`scan_string`](../../core/encoding/json/parse.loke#L234) the two `try_append_text(text[run:at])` calls become `decoded.try_append(..text[run:at].bytes())`, and `try_append_rune` needs a replacement, because `core:strings` keeps its `encode_rune` private. Either that procedure becomes public, or this file encodes the scalar an escape has already validated:

```loke
@(private)
append_scalar :: proc(decoded: inout [dynamic]u8, value: int) -> Status(Allocator_Error) {
	tail :: proc(bits: int) -> u8 { return u8(0x80 | (bits & 0x3F)); };
	if (value < 0x80) { return decoded.try_append(u8(value)); }
	if (value < 0x800) { return decoded.try_append(u8(0xC0 | (value >> 6)), tail(value)); }
	if (value < 0x10000) { return decoded.try_append(u8(0xE0 | (value >> 12)), tail(value >> 6), tail(value)); }
	return decoded.try_append(u8(0xF0 | (value >> 18)), tail(value >> 12), tail(value >> 6), tail(value));
}
```

`Document.init` makes the array with `make([dynamic]u8, 0, 0, allocator)`, `clear` is unchanged, and `parse.loke` no longer imports `core:strings`. A decoded string then costs one validation of its own bytes per access; an unescaped one costs nothing, as now. Add a `perf.ps1` case or a test with a few thousand escaped strings so the cost cannot return unnoticed.

`String_Builder.view` now takes constant time, so the decoded text is a builder again, and reading a string from it validates nothing. `bench/json.loke` times the whole.

### P2. `Writer` leaves its constraint off the struct and repeats it on 24 members — fixed

[`Writer`](../../core/encoding/json/write.loke#L28) is `struct($W: type)` with no bound, and every procedure in [`impl Writer($W)`](../../core/encoding/json/write.loke#L88) that touches the output, private ones included, ends in `where io.Writer(W)`: 24 clauses. `binary.Writer` in the sibling package declares `struct($W: type) where io.Writer(W)` once and its members carry nothing. Doing the same here removes all 24 (tested). The only visible difference is that `json.Writer(X)` for a type that is not a writer is rejected where it is named, where today it can be named and never constructed.

### P2. Six switches only replace a failure, which the failure operand does in one line — fixed

A [failure operand](../design.md#the-failure-operand) is evaluated only when the operand fails, so a `switch` whose success arm returns the payload and whose failure arm returns a fixed error is `return x or_return error;`. All six are tested:

| Where | Becomes |
| --- | --- |
| [`Number.to_i64`](../../core/encoding/json/document.loke#L358) | `return strconv.parse_i64(self.spelling, 10) or_return self.not_an_integer();` |
| [`Number.to_u64`](../../core/encoding/json/document.loke#L366) | the same with `parse_u64`, after the `-0` line |
| [`Number.to_f64`](../../core/encoding/json/document.loke#L379) | `return strconv.parse_f64(self.spelling) or_return access_error(.Out_Of_Range, self.offset);` |
| [`Object.require`](../../core/encoding/json/document.loke#L309) | `found := self.find(key) or_return;` then `return found or_return access_error(.Missing_Key, self.offset());` |
| [`push`](../../core/encoding/json/parse.loke#L149) | `nodes.try_append(node) or_return Parse_Error{.Out_Of_Memory, int(node.start)};` |
| [`stringify`](../../core/encoding/json/write.loke#L82) | `return strings.try_copy(text, allocator) or_return Write_Error{code = .Out_Of_Memory};` |

`not_an_integer` still runs only on failure. This is about twenty lines, and it is the form `scan_string` already uses for `or_return oom`.

### P3. The scanner counts an object's members in one state and an array's elements in another — fixed

[`.Key`](../../core/encoding/json/parse.loke#L70) increments the open object's `count`, and [`.Value`](../../core/encoding/json/parse.loke#L81) increments the parent's only after decoding its kind and finding an array. Every member has exactly one value and every value passes through `.Value`, so one unconditional increment there counts both (tested):

```loke
if (depth > 0) { nodes[int(open[depth - 1])].count += 1; }
```

The line in `.Key` goes, and so does a `kind_of` call, with its checked enum conversion, for every value in the document.

### P3. The latched failure is an `Option` tested by two identical switches — fixed

[`finish`](../../core/encoding/json/write.loke#L215) and [`check`](../../core/encoding/json/write.loke#L228) both open with a four-line `switch (self.failure)` that returns the error if there is one. [`io.Latch`](../../core/io/io.loke#L509) keeps the same thing as a `Status`, `.ok` until the first failure. With `failure: Status(Write_Error)` each switch is `self.failure or_return;`, and [`latch`](../../core/encoding/json/write.loke#L241) is `self.failure = .err(error); return self.failure;` (tested). A `Result` has no zero value, so [`writer`](../../core/encoding/json/write.loke#L53) names `failure = .ok` in its literal.

### P3. `true`, `false`, and `null` are three copies of four lines — fixed

Each [literal branch](../../core/encoding/json/parse.loke#L100) calls `scan_literal`, pushes a node, and assigns `at`. `scan_string` pushes its own node and returns the offset past the token; if [`scan_literal`](../../core/encoding/json/parse.loke#L175) does the same, each branch is one line (tested):

```loke
at = scan_literal(inout nodes, bytes, at, "true", u32(Kind.Boolean) | TRUE_FLAG) or_return;
```

`scan_number` cannot follow, because the public `number` calls it without a document.

### P3. `open` is told the bracket that `close` works out for itself — fixed

[`open`](../../core/encoding/json/write.loke#L280) takes the frame kind and the bracket text; [`close`](../../core/encoding/json/write.loke#L296) takes the kind and derives `"}" if kind == OBJECT else "]"`. The second parameter of `open` carries no information, and [`value`](../../core/encoding/json/write.loke#L202) has to compute both from one test. With `self.emit("{" if kind == OBJECT else "[")` inside `open`, the callers pass `OBJECT` or `0` and the two lines in `value` become `self.open(OBJECT if kind_of(node) == .Object else 0) or_return;` (tested).

### P3. `i64` and `u64` are the same body, over a private type that `io.Slice_Writer` already is — fixed

[`i64` and `u64`](../../core/encoding/json/write.loke#L137) differ only in the parameter type. A private generic member `integer :: proc(self: inout, value: $T)` holds the body once and the two public procedures forward to it. The [`Spelling`](../../core/encoding/json/write.loke#L395) type it formats into is a fixed buffer with a `write` that drops what does not fit, written with the literal `24` beside an array declared `[24]u8`. `io.Slice_Writer` with `io.write_formatted` is that sink, and the 15 lines of `Spelling` can be deleted (tested):

```loke
@(private)
integer :: proc(self: inout, value: $T) -> Status(Write_Error) {
	digits: [24]u8 = {};
	spelled := io.Slice_Writer.init(digits[mut :]);
	_ = io.write_formatted(inout spelled, value);
	return self.scalar(spelled.bytes());
}
```

`write_formatted` adds a second dynamic dispatch per integer; I did not measure it. If that matters, keep `Spelling` and take only the shared body.

### P3. Bytes are compared as `u8('x')` 69 times, and dispatched on with `if` chains — fixed

A character literal is accepted where a `u8` is expected, as `core/term` and `core/fmt` write it (`bytes[1] == '['`). All 69 `u8('…')` conversions in the package can be bare literals; the one place that then needs a type is [`closer`](../../core/encoding/json/parse.loke#L96), which becomes `closer: u8 = '}' if object else ']';` (tested).

With that, the byte dispatches read better as [`switch`](../design.md#switch-statement) statements, which take several values and ranges in a case. Tested for [`hex4`](../../core/encoding/json/parse.loke#L315) and the [escape letters](../../core/encoding/json/parse.loke#L276):

```loke
switch (byte) {
case '0'..='9': digit = int(byte - '0');
case 'a'..='f': digit = int(byte - 'a') + 10;
case 'A'..='F': digit = int(byte - 'A') + 10;
default: return .err(Parse_Error{.Invalid_Escape, escape});
}
```

The value dispatch in [`scan`](../../core/encoding/json/parse.loke#L87) (`case '{', '[':`, `case '-', '0'..='9':`) and the escapes in [`quoted`](../../core/encoding/json/write.loke#L322) are the same shape. `core/strconv`, `core/path`, and `core/fs` also write `u8('x')`, so this is a house-style question as much as a finding against this package.

### P3. Small cleanups — fixed

- [`f64`](../../core/encoding/json/write.loke#L158) declares `used`, assigns it in the success arm, and uses it after the switch. `case .ok(count): return self.scalar(spelled[:count]);` needs no variable (tested).
- [`quoted`](../../core/encoding/json/write.loke#L330) copies `HEX` into a typed local to call `.bytes()`; `HEX.bytes()` works directly. [`newline`](../../core/encoding/json/write.loke#L304) does the same with `SPACES` because an untyped string constant cannot be sliced; declaring `SPACES: string_view : "…";` removes the local, and the clamp beside it is `math.min(indent, SPACES.len())` (all tested).
- [`reserve_node`](../../core/encoding/json/parse.loke#L144) reserves nothing; it checks the node limit, and takes the whole `Limits` to read one field. `check_node_limit(count, limit, at)` says what it does. [`close`](../../core/encoding/json/parse.loke#L157) is one assignment with one caller and hides less than its name suggests; write the assignment in `.After_Value`. [`wrong_kind`](../../core/encoding/json/json.loke#L214) also has one caller.
- In [`writer`](../../core/encoding/json/write.loke#L51), the `bool` named `limits` is true when the limits are invalid. `resolve_limits` names the same test `negative`; `invalid` would do here.
- The doc comment on [`Value.to_i64`](../../core/encoding/json/document.loke#L216) is written for all three conversions but documents only the first, so `to_u64` and `to_f64` are bare in `api.loki`.
- [`find`](../../core/encoding/json/document.loke#L303) rebuilds `Value{self.document, value.index}` from a `value` that looks identical. It is required: returning `value` itself is `L0526`, because the iterator's element borrows the iterator. One comment line would stop the next reader from simplifying it.

### P3. `position` returns a column below one for a negative offset — fixed

[`position`](../../core/encoding/json/json.loke#L184) clamps an offset past the end but not one below zero: `end` is the negative offset, the loop does not run, and the column is `offset + 1`. The doc comment covers only the high side. Clamp at zero as well, or say that a negative offset panics and make it so. I read this from the code and did not run it.

## Structure and cost

- The flat node array with a container's `payload` pointing past its subtree is what makes iteration, `next_sibling`, and `Writer.value` simple and allocation-free. The iterative scanner with an inline stack, and the writer's one-byte frames, are the right size. Nothing here needs restructuring.
- `Array` and `Object` have the same two fields as `Value` and identical `len`, `offset`, and `iter` bodies, and `Array_Iterator` and `Member_Iterator` are the same struct with `next` procedures that differ in two lines. I tried the obvious merges on paper (wrapping a `Value`, one iterator inside the other) and none was shorter or clearer than six one-line twins. The repeated `self.document.nodes[int(self.index)]` could go through a private `node_at(document, index)`, which would save characters and no lines. Not recommended.
- `parse`, `parse_text`, `parse_owned` and the three `reparse` forms repeat three or four lines each. The differences (validation, ownership, which input is stored) are the whole content of each, and `resolve_limits` has to run before UTF-8 validation, so `reparse` cannot simply call `reparse_text` without checking the options twice. Leave them.
- `reserve_node` must stay ahead of the token scan. Folding it into `push` would be shorter but would report a syntax error inside a token in preference to the node limit, and would scan a long string before refusing it, both against [Parsing](../standard-library.md#parsing).
- The two loops of `scan_string` are kept apart for a measured reason given in the comment. I did not re-measure and see no reason to doubt it.
- `stringify` makes three passes over its output: into the `Buffer_Writer`, a UTF-8 validation of the whole, and the copy into the string. The copy is in the specification and the validation cannot be avoided in library code, for the reason in the first finding. Nothing to change here until `core:strings` can.
- With every rewrite above applied, parsing the 24 MB document took 55 ms against 54 to 63 ms before. The simplifications are for the reader; they neither cost nor buy parse time that I could see.
- `binary.Error` and `io.Error` have a `format` member; `Parse_Error`, `Access_Error`, and `Write_Error` do not, so `fmt.eprintln("error:", error)` prints them as plain structs. If errors in `core` are meant to print as a sentence, these three are missing one. Fixed: each has one.
