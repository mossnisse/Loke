# Review of `core/encoding/binary`

Every rewrite below was applied to a scratch copy of `core/` and run against `tests/run/lib_binary_reader.loke`, `tests/run/lib_binary_writer.loke`, the four `tests/err/lib_binary_*.loke` cases, `examples/binary_records.loke`, and `bench/binary.loke`; outputs and diagnostics were unchanged. Together they take the file from 389 to 376 lines. No timing is claimed.

## Findings

### P2. The length rule is written twice, in `available` and in `get_length`

[`available`](../../core/encoding/binary/binary.loke#L264) and [`get_length`](../../core/encoding/binary/binary.loke#L198) both classify an integer of any type the same way: negative is `Invalid_Length`, a value that fits `int` and is within a bound is accepted, and everything else, a value too big for `int` included, is one fixed code. The two copies differ only in the bound (`remaining()` or `limit`) and the code (`Unexpected_End` or `Limit_Exceeded`). This is the package's central validation, and the table in [Reading fields](../standard-library.md#reading-fields) describes it once. One private procedure states it once:

```loke
// `value` as an `int` no larger than `bound`: a negative one is `Invalid_Length`,
// and one above the bound, too big for an `int` included, is `over`.
@(private)
bounded :: proc(value: $N, bound: int, offset: u64, over: Code) -> Result(int, Error)
	where Integral(N), Ordered(N) {
	if (value < N(0)) { return .err(Error{.Invalid_Length, offset, reported_length(value)}); }
	switch (math.to(int, value)) {
	case .some(count):
		if (count <= bound) { return count; }
	case .none:
	}
	return .err(Error{over, offset, reported_length(value)});
}
```

`available` becomes `return bounded(length, self.remaining(), self.offset(), .Unexpected_End);`, and `get_length` keeps its checkpoint and loses its fourteen-line tail:

```loke
probe := self;
value := probe.get(T) or_return;
length := bounded(value, limit, self.offset(), .Limit_Exceeded) or_return;
self.position = probe.position;
return length;
```

### P3. Two switches only replace a failure, which the failure operand does

[`reported_length`](../../core/encoding/binary/binary.loke#L75) ends in a four-line `switch` over `math.to(u64, value)` that is `return math.to(u64, value) or_else ~u64(0);`. [`put_length`](../../core/encoding/binary/binary.loke#L338) switches over `math.to(T, length)` to turn `.none` into an error; with a [failure operand](../design.md#the-failure-operand), which runs only on failure, it is:

```loke
field := math.to(T, length) or_return io.make_error(.Limit_Exceeded, .Write);
return self.put(field);
```

### P3. `expect` repeats `take`'s bounds check and `slice.equal`'s loop

[`expect`](../../core/encoding/binary/binary.loke#L181) checks the remaining bytes, compares in a hand-written loop, and advances. `get_length` already shows the package's idiom for "read, then decide": a checkpoint. With it `expect` is the bytes `take` returns compared by [`slice.equal`](../../core/slice/slice.loke#L214), and the `Unexpected_End` error comes from `take` with the same offset and length:

```loke
probe := self;
next := probe.take(bytes.len()) or_return;
if (!slice.equal(next, bytes)) {
	return .err(Error{.Mismatch, self.offset(), u64(bytes.len())});
}
self.position = probe.position;
return .ok;
```

This adds an import of `core:slice`, which itself imports only `core:mem` and `core:unsafe`.

### P3. `fill` carries two special cases it does not need, and prepares 256 bytes for a three-byte pad

[`fill`](../../core/encoding/binary/binary.loke#L349) returns early for `length == 0`, but the loop below already runs zero times and never reaches the sink, so the early return only skips initializing the chunk. It also guards the chunk fill with `value != 0`. Both go when the chunk is filled for exactly what the first write needs, which also stops a short alignment pad with a nonzero byte from writing all 256:

```loke
chunk: [256]u8 = {};
slice.fill(chunk[mut :math.min(length, chunk.len())], value);
```

The loop's clamp, and the one in [`read`](../../core/encoding/binary/binary.loke#L253), are `math.min(rest, chunk.len())` and `math.min(destination.len(), self.remaining())`; the package already imports `core:math`. The negative-length refusal at the top of `fill` could move into [`check_room`](../../core/encoding/binary/binary.loke#L383) (`count < 0 || u64(count) > ...`), so that one procedure refuses every bad request and `Limit_Exceeded` is built in one place fewer.

### P3. `Writer.write` repeats the struct's own constraint

[`write`](../../core/encoding/binary/binary.loke#L371) is the only member of `impl Writer($W)` with `where io.Writer(W)`. The [struct](../../core/encoding/binary/binary.loke#L293) already requires it, and the package compiles and passes without the clause. It reads as if `write` needed something the other members do not.

### P3. `Code`'s description is an ordinary comment, so the interface file drops it

[`// Why a read failed.`](../../core/encoding/binary/binary.loke#L28) is a `//` comment, where every other public declaration in the file has a doc comment. `api.loki` therefore shows `Code :: enum {` with no description (the variants keep theirs). Make it `///` and regenerate with `lokec core\encoding\binary -api`.

## Structure and cost

- There is no byte-order code here to merge with `core:endian`. [`get`](../../core/encoding/binary/binary.loke#L123) and [`put`](../../core/encoding/binary/binary.loke#L319) each make one call to `endian.load` or `endian.store`, and the `where` clauses reuse `endian.is_fixed_width`. The split is the right one: `endian` does the unchecked field access, this package does the bounds, the cursor, and the errors.
- Routing every output operation through [`write`](../../core/encoding/binary/binary.loke#L371) by way of `io.write_all(inout self, ...)` should stay. It gives one place that checks room and counts partial writes, at the price of a redundant `check_room` on each retry and on each chunk of `fill`, which is one comparison.
- `get` checks `remaining()`, slices `self.bytes[self.position:]`, and `endian.load` slices again to `size_of(T)`. The second and third checks are implied by the first. I did not measure whether `-opt=speed` removes them and do not recommend restructuring: the explicit check is what produces the error, and the others belong to `endian.load`'s own contract.
- `get_count` taking a checkpoint and calling `get_length`, which takes its own, copies a 40-byte `Reader` twice per count field. Restoring `self.position` by hand would save the copies and be no shorter; the checkpoint form is clearer and should stay.
- `Reader.init` is a member and the two writers ([`writer`](../../core/encoding/binary/binary.loke#L300) here, `json.writer`) are free procedures. That is forced by inference of `W` and is consistent across the two packages.
- `Error` has a `format` member; the three error structs of `core:encoding/json` do not. If one of the two shapes is the house style, the other package is the one to change.
