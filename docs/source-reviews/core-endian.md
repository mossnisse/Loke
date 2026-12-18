# Review of `core/endian`

The package is 186 lines, of which about 60 are code. I found nothing to simplify in the code and one comment to tighten. The cross-package notes at the end are the more useful part of this report.

## Findings

### P3. Two comments tell the code's history or repeat the doc comment above them

The comment on [`host_to`](../../core/endian/endian.loke#L93) spends six of its nine lines on a version that no longer exists ("As a runtime parameter this was a call and a branch on every `store` and `load`, removable only by an optimizer that the default `-opt=none` build does not run"). What a reader of the current code needs is the first sentence of that paragraph: `wanted` is a generic value parameter, so the comparison folds during checking and a target needing no swap emits none. The reason for preferring that over a run-time parameter belongs in [comments.md](../comments.md) if it is to be kept. The comment on [`load`](../../core/endian/endian.loke#L52) says the same thing a second time.

The line under [`format`](../../core/endian/endian.loke#L71)'s doc comment (`` `format_to_with` does that; printing the swapped bytes would be a puzzle. ``) restates the doc comment and the one-line body and can go.

## Structure and cost

- `core:encoding/binary` does not duplicate anything here. Its `get` and `put` call [`load`](../../core/endian/endian.loke#L163) and [`store`](../../core/endian/endian.loke#L179) once each and reuse `is_fixed_width` in their `where` clauses.
- Other `core` packages assemble fixed-order words by hand where `endian.load` says it in one call. [`secure_u64`](../../core/random/secure.loke#L39) is `endian.load(u64, bytes[:], .Little)`; [`entropy_words`](../../core/random/secure.loke#L51) is four such loads; [`core/process`](../../core/process/process.loke#L1059) reads a little-endian `u16` from two indexed bytes. `core:endian` imports `core:fmt`, `core:math`, and `core:unsafe`, so the question for each is whether that package wants the dependency; those belong to their own reviews. [`read_unsigned`](../../core/time/tzif.loke#L134) in `core/time` reads a width chosen at run time and is not a candidate.
- [`store`](../../core/endian/endian.loke#L47) and [`from_host`](../../core/endian/endian.loke#L63) have the same one-line body. Both are in the specification, one as the named constructor and one as the explicit conversion hook, and making either call the other would not shorten anything.
- Assembling a little-endian [`Word(T)`](../../core/endian/endian.loke#L145) and swapping once for a big-endian field gives integers and floats one codec and keeps `load` and `store` at five lines each. The static `foreach` leaves straight-line code at `-opt=none`. A big-endian field costs the assembly and then a second pass of shifts in `byte_swap` in an unoptimized build; I did not measure it and would not trade the single code path for it.
- [`byte_swap`](../../core/endian/endian.loke#L118) is shifts and masks because the language has no byte-swap operation; `core:math` has `reverse_bits` and the rotates but nothing for bytes. If the compiler gains one, `byte_swap` becomes a single call and the `size_of(T) == 1` special case disappears with it. That is a compiler change, not a finding against this file.
- `Order` being this package's own enum, with `host_order` translating `LOKE_ENDIAN` once, is explained in place and should stay.
