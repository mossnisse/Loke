# Review of `core/strconv`

## Findings

### P2. `round_decimal` counts leading zeros by hand, and the package imports `core:unsafe` for one bit cast

[`round_decimal`](../../core/strconv/strconv.loke#L244) normalizes the mantissa with a six-step loop that tests and shifts by 32, 16, 8, 4, 2, and 1. `core:math` has this as the intrinsic `leading_zeros`, which is one instruction and folds for a constant argument:

```loke
zeros := math.leading_zeros(mantissa);
w := mantissa << zeros;
```

The mantissa is nonzero here, so the shift is below 64. The same import replaces the package's only use of `core:unsafe`, the [`unsafe.transmute(f64, bits)`](../../core/strconv/strconv.loke#L193) that ends `parse_f64`, with `math.from_bits(bits)`, which is that transmute under its public name. The package then contains no unchecked code, eight lines become two, and every `parse_f64` call loses a branchy loop.

A copy of the package with both changes was compared with the bundled one: 200,000 random finite `f64` bit patterns spelled by `fmt.try_spell_f64` parsed to the same bits in both, as did 24 edge spellings (subnormals, halfway points, overflow, a 309-digit integer), and `PLANCK :: strconv.parse_f64("6.62607015e-34") or_else 0.0;` still evaluated at compile time. `core:math` imports neither this package nor anything that does, and `core:encoding/json`, the main client, already imports it.

### P3. Twenty `@(private)` marks in a file that could simply not be public

[`strconv.loke`](../../core/strconv/strconv.loke#L13) is `@(public)` file-wide, so everything from the [private rule](../../core/strconv/strconv.loke#L196) down, which is 300 of its 490 lines, carries an `@(private)` on each constant, type, procedure, and method. [`powers_of_five.loke`](../../core/strconv/powers_of_five.loke#L22) shows the other way: a file of the same package without the file attribute, whose names are private with no marks, as `core/math/repro` does throughout. Move the private half (the constants, `round_decimal`, `Big`, `above_halfway`, and the lexical helpers) to such a file, for example `decimal.loke`. The public file is then the 195 lines a reader of the API wants, and a helper added later cannot become public by a forgotten attribute.

## Structure and cost

- The shape is right: `split_number` makes every syntactic judgement once, `accumulate` is the only loop that knows a limit, and the signed parser differs from the unsigned one only in the limit it passes. `parse_int` and `parse_uint` are one-line conversions, which is all they should be. The division-free overflow test in `accumulate` is the standard one and should stay.
- `parse_f64` is one pass that keeps 19 digits, Eisel-Lemire on those, and an exact big-integer comparison only when more digits were written and the two candidates differ. The fallback's two 328-byte `Big` values are zeroed on that rare path only. The comments carry the proofs the constants depend on (`KEPT_DIGITS`, `EXPONENT_LIMIT`, `BIG_LIMBS`); they are long but each says something the code cannot.
- `powers_of_five.loke` is used through one indexed pair in `round_decimal` and the two bounds; nothing else reads it. A flat `[?]u64` with the pair at `2 * (exponent - MIN_POWER_OF_FIVE)` is the simplest form that works.
- The mantissa loop and the exponent loop of `parse_f64` both track "an underscore may follow a digit of its own run". Sharing that would need a helper with three results; the duplication is six lines and clearer inline.
- `digit_value` answers `-1` for a non-digit and `accumulate` tests `digit < 0 || digit >= radix`; answering 36 would make that one comparison. Too small to list as a finding.
- `Split.digits` is a `string_view` that `accumulate` immediately turns back into bytes; a `[]u8` field would skip a boundary-checked slice. Equally small.
- Cross-package: `core/time/text.loke` has its own `trim` and `is_space` with the same six ASCII characters as [`trim_ascii_space`](../../core/strconv/strconv.loke#L412), and its comment names this package as the model. `core/encoding/json/parse.loke` has its own `is_digit` and a hex-digit decoder that repeats [`digit_value`](../../core/strconv/strconv.loke#L487). Each copy is a few lines, and no package is the obvious public home for ASCII classification until `core:unicode` exists, so this is an observation, not a recommendation to export these now.
- `parse_bool` answering `Option` while the others answer `Result` is deliberate and documented; switching on the trimmed view is the shortest correct form.
