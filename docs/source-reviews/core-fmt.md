# Review of `core/fmt`

## Findings

### P2. `Padded.format` tests the fill five times where one `switch` would state each layout

[`Padded.format`](../../core/fmt/fmt.loke#L223) interleaves three layouts in one sequence: `if (.Right)` write the value, `if (.Zero)` write the sign, choose the pad text with another `if (.Zero)`, write the fill, then `if (.Left)` write the value `else if (.Zero)` write it through `Unsigned`. A reader has to run all five tests in their head to learn what one alignment prints. Each layout is three steps in a fixed order, so write them as that:

```loke
impl Padded($T) {
	format :: proc(self, writer: Writer, options: Options) {
		// ponytail: the value is formatted twice, once to count it, rather than
		// buffered; a `format` with side effects runs them twice.
		value := (Format_View)(&self.value);
		counter := Rune_Counter{};
		value.format((Writer)(&mut counter), options);
		fill := self.width - counter.runes;
		switch (self.fill) {
		case .Left:
			write_fill(writer, SPACES, fill);
			value.format(writer, options);
		case .Right:
			value.format(writer, options);
			write_fill(writer, SPACES, fill);
		case .Zero:
			write_bytes(writer, counter.sign);
			write_fill(writer, ZEROS, fill);
			unsigned := Unsigned{writer, counter.sign != ""};
			value.format((Writer)(&mut unsigned), options);
		}
	}
}

// One write per 32 runes of fill rather than one per rune.
@(private)
write_fill :: proc(writer: Writer, pad: string_view, count: int) {
	for (left := count; left > 0; left -= 32) {
		write_bytes(writer, pad if left >= 32 else pad[:left]);
	}
}
```

`SPACES` and `ZEROS` are the two 32-byte literals as private constants. The line count is about the same; the gain is that the three printed forms the specification describes are three arms. This shape was compiled and run outside the package, with `concat_to` in place of the package-private `write_bytes`, and printed the same as `pad_left`, `pad_right`, and `zero_pad`.

### P3. `emit` is `format_to_with` under a private name

[`emit`](../../core/fmt/fmt.loke#L165) and [`format_to_with`](../../core/fmt/fmt.loke#L122) have the same signature, and the second only calls the first. Put the loop in `format_to_with` and have `print`, `println`, `eprint`, `eprintln`, `format_to`, and `to_string` call it with `DEFAULT_OPTIONS`. That removes one procedure and one call level; the programs that use `print` reach the same number of procedures as before, so the generated code for hello world should not grow. That was not measured; the comment on `to_string` shows the package watches that number, so check it with the change.

### P3. In `api.loki`, "The same" above `format_to_with` points at the wrong procedure, and the printers have no doc comment

The doc comment of [`format_to_with`](../../core/fmt/fmt.loke#L110) begins "The same, with the caller choosing how a scalar is spelled". It was written to follow `format_to`, but [`concat_to`](../../core/fmt/fmt.loke#L104) now stands between them, in the source and in the generated [`api.loki`](../../core/fmt/api.loki), so it reads as "back to back, with nothing between" when the procedure separates its arguments with spaces. `to_string`'s "The same formatting" has the same problem one step further on. Name the procedure in both: "As `format_to`, with ...".

`print`, `println`, `eprint`, `eprintln`, and `stderr` have no doc comment, so the interface file shows the package's most used procedures as bare signatures. One line each would carry what the [specification](../standard-library.md#corefmt) says: arguments separated by one space, a newline appended or not, which stream.

## Structure and cost

- The package is small because the compiler supplies the default `format` methods and the two stream sinks; what is left here is the interface pair, the variadic entry points, and the wrappers. That division should stay.
- The comments record two measured constraints on generated-code size, since nearly every program imports this package: `to_string` calls `allocate_string` itself and does not import `core:strings`, and `Unsigned.write` loops where it could ask for `bytes.len()`. Both look odd on first reading and both are explained where they stand. For the same reason `Rune_Counter` keeps its own continuation-byte test, which `core:strings` has as `is_boundary`.
- `to_string` validates the collected bytes before copying them. Unlike `String_Builder`, whose contents are valid by construction, this check is needed: a user's `format` may write any bytes through the `Writer`.
- Padding formats the value twice, once into `Rune_Counter`, and `zero_pad` detects the sign from the first byte of that pass. The `ponytail` comment and the specification both say so. Buffering the first pass would need an allocation or a fixed buffer with a fallback, which is more machinery than the wrapper deserves.
- `print`/`println`/`eprint`/`eprintln` are four three-line bodies. Folding them into one helper with a stream and a newline flag would not be shorter.
- An observation on the public surface, not a finding: a type's `format` receives `options`, and the specification names `concat_to` as what a `format` method writes its pieces with, but `concat_to` always passes `DEFAULT_OPTIONS`. `format_to_with` forwards options for the space-separated form; the back-to-back form has no counterpart, so a `format` that wants `Options{16, true}` to reach its fields must call each field's slot itself. A `concat_to_with` would close that, if forwarding is meant to be easy.
- `Fixed.format` ignores `options`, correctly: base and case do not apply to a decimal fraction.
- `try_spell_f64` maps the runtime's negative answers with one named constant and a catch-all, which matches `loke_rt.h`'s two codes.
