# Review of `core/math/repro`

Scope: the 13 source files of the package, against
[`core:math/repro`](../standard-library.md#coremathrepro). No proposal below
changes a returned bit. Each says why: either every value is computed by the
same expressions, or the change is confined to integer bookkeeping.

The timings are from a scratch copy of the package built with `-opt=speed` at
the default CPU level on one Windows machine, best of seven passes over 10^6
seeded arguments, with other work running beside it; differences under about
3% are noise. Each changed copy gave the same hash of all result bits as the
unchanged one, on the ordinary arguments and with every `f64` call forced
through its slow path.

## Findings

### P2. `fixed_field` reads one bit per iteration, on the fast path of every large trigonometric argument

[`fixed_field`](../../core/math/repro/fixed.loke#L201) builds its result with a
loop over `count` bits, each with a division and a remainder by 64, a bounds
test, and a shift. [`fixed_top_bit`](../../core/math/repro/fixed.loke#L211)
finds the top bit of a limb by shifting down from 63 one place at a time. Both
look like slow-path helpers, but [`reduce`](../../core/math/repro/trig.loke#L145)
calls them on the fast path for every |x| at or above `CODY_WAITE_LIMIT`: one
top-bit search and two 53-bit fields, 106 loop iterations, to turn Payne and
Hanek's fraction into an `f64` pair. Every slow path also pays it in
`fixed_round` (54 iterations) and `fixed_near_half`.

Read the field as one or two limbs and take the top bit from the intrinsic
`math.leading_zeros`:

```loke
fixed_field :: proc(a: Fixed, position: int, count: int) -> u64 {
	result: u64 = 0;
	if (position >= 384) {
		return 0;
	} else if (position >= 0) {
		word := position / 64;
		offset := position % 64;
		result = a[word] >> offset;
		if (offset != 0 && word < 5) { result |= a[word + 1] << (64 - offset); }
	} else if (position > -64) {
		result = a[0] << (0 - position);
	}
	if (count < 64) { result &= (u64(1) << count) - 1; }
	return result;
}
```

and in `fixed_top_bit`, `return 64*i + 63 - math.leading_zeros(a[i]);`. These
are integer functions with the same value for every input, so nothing
downstream changes. Measured: `sin` over [2·10^6, 10^12] went from 138 ns to
59 ns a call; the other functions did not move.
[`product_field`](../../core/math/repro/trig.loke#L123) is the same two-limb
read for an eight-limb integer and shows the shape already exists in the
package. [`odd_split`](../../core/math/repro/pow.loke#L193) strips trailing
zeros one at a time in the same way; `math.trailing_zeros` replaces its loop.

### P2. `tan` computes the table index, t, both series, and four table loads twice

[`tan_kernel`](../../core/math/repro/tan.loke#L53) calls `sin_kernel` and then
`cos_kernel` with the same argument. Each starts with the same lines:
`table_index`, `th`, `t2`, the polynomial `s1` or `c1`, and the loads of one
row of `SIN_COS_TABLE` ([sin](../../core/math/repro/trig.loke#L163),
[cos](../../core/math/repro/trig.loke#L183)). The optimizer does not merge
them: writing the two bodies once, behind one prefix, took `tan` from 49 to
46 ns over [-10, 10] and from 38.8 to 31.5 ns inside [-pi/4, pi/4].

Split the kernels at the point where they diverge, so that no line is added:

```loke
// j, t = ah - j/256, sin t - t, and cos t - 1 with t^2's cross term.
trig_terms :: proc(ah: f64, al: f64) -> (j: int, th: f64, s1: f64, c1: f64)
sin_kernel :: proc(j: int, th: f64, al: f64, s1: f64, c1: f64) -> (high: f64, low: f64)
cos_kernel :: proc(j: int, th: f64, al: f64, s1: f64, c1: f64) -> (high: f64, low: f64)
```

`trig_kernel` calls `trig_terms` and one of the two; `tan_kernel` calls it
once and both. Every `f64` is produced by the expression that produces it
today, in the same order of operations, so the pairs are bit-identical. The
only extra work is the unused polynomial when j = 0, where today each kernel
skips one of the two.

### P2. `pow` classifies y as an integer on every call and reads the answer only for a negative base

[`pow`](../../core/math/repro/repro.loke#L150) computes
`kind := integer_kind(y)` before its special cases, and
[`pow_f32`](../../core/math/repro/repro.loke#L180) does the same. Both later
uses are guarded by `xb >> 63 != 0`
([odd sign](../../core/math/repro/repro.loke#L152),
[NaN for a non-integer](../../core/math/repro/repro.loke#L166)), so for a
positive base the five tests of
[`integer_kind`](../../core/math/repro/pow.loke#L259) decide nothing, and
they branch on y's exponent and low bits, which a mix of integer and
fractional exponents makes unpredictable.

```loke
kind := 2;
odd_sign := u64(0);
if (xb >> 63 != 0) {
	kind = integer_kind(y);
	if (kind == 1) { odd_sign = 0x8000000000000000; }
}
```

`kind` is read nowhere else, so the results are the same by inspection.
Measured for a positive base: 54 to 50 ns with a fractional y throughout, and
59 to 50.5 ns with y drawn from the multiples of 1/2 in [-8, 8].

### P2. `hypot_slow` and `norm_slow` repeat a midpoint test that `pow_slow` already has as a helper

Three slow paths can meet an exact midpoint, and each walks the same steps:
`fixed_round_place`, the kept bits, "is the value near the midpoint", an exact
test, and `fixed_round_finish`. [`pow_slow`](../../core/math/repro/pow.loke#L163)
asks the question with [`fixed_near_half`](../../core/math/repro/pow.loke#L176),
which looks at the bits. [`hypot_slow`](../../core/math/repro/hypot.loke#L90)
and [`norm_slow`](../../core/math/repro/norm.loke#L122) instead build the
midpoint as a `Fixed`, compare, subtract one way or the other, and compare the
distance with `Fixed{0x100000, 0, 0, 0, 0, 0}`: twelve lines, the same in both
files, with 2^-300 written as an unnamed limb.

Move `fixed_near_half` to `fixed.loke` and use `fixed_near_half(w, drop, 20)`
in both. `norm_slow` then needs no `midpoint` at all, and `hypot_slow` keeps
only the one it squares. With M the midpoint, the helper is true for
w - M in [-2^20, 2^20) and the subtraction for (-2^20, 2^20), in units of
2^-320, so they differ only when w is exactly 2^-300 below M. There w is
within 2^-314 of the root, so the root is not M: `hypot_slow`'s
`midpoint*midpoint == s` is false and it falls through to `fixed_round(w)`
as now, and `norm_side` returns -1, which keeps `kept`, the value
`fixed_round(w)` gives when the bit below `drop` is clear. The three paths
also spell rounding a tie to even two ways, `kept + (kept & 1)` and
`if (kept & 1 == 1) { kept += 1; }`; one is enough.

### P3. Five spellings of a float's decomposition, and the shared one is named for `log`

[`log_split`](../../core/math/repro/log.loke#L54) is the package's
subnormal-aware `frexp`. `atan.loke`, `arc.loke`, `hypot.loke`, `norm.loke`,
and `pow.loke` all call it, and ten call sites then rebuild the significand
with `from_bits(fraction | 0x3ff0000000000000)`. Beside it,
[`norm_dyadic`](../../core/math/repro/norm.loke#L173) returns the integer
significand and its exponent, [`fixed_of`](../../core/math/repro/fixed.loke#L33)
computes the same two values inline, and `odd_split`, `integer_kind`,
`payne_hanek`, and `f32_decided` each mask the fields again.

Put two helpers in `arith.loke`: the normalizing split, returning the exponent
and the significand as an `f64` in [1, 2) with the fraction bits for the two
callers that index a table, and `norm_dyadic` under a general name, used by
`fixed_of` and `odd_split`. The `log` prologue, `log_split`, `log_bucket`,
and the rebuilt y, appears four times
([`log_kernel`](../../core/math/repro/log.loke#L66),
[`log_quick`](../../core/math/repro/log.loke#L118),
[`log_fixed`](../../core/math/repro/log.loke#L145),
[`pow_log`](../../core/math/repro/pow.loke#L73)) and becomes one
`log_reduce(x) -> (i, big_e, y)`. All of this is integer field extraction and
one exact scaling, moved rather than changed.

### P3. `reduce` negates a remainder that both callers make positive again

[`reduce`](../../core/math/repro/trig.loke#L151) returns a signed pair: the
Payne and Hanek branch has the sign apart and negates h and l to fold it in.
[`trig_kernel`](../../core/math/repro/trig.loke#L214) and
[`tan_kernel`](../../core/math/repro/tan.loke#L48) then both open with the
same five lines that test `rh < 0.0` and negate the pair back.
`reduce_fixed` and `payne_hanek` already return the magnitude and a
`negative` flag. Give `reduce` that signature: the Payne and Hanek branch
returns its flag untouched, Cody and Waite's negates once, and the two
kernels lose their prologues. Negation is exact, so the pair the kernels see
is the one they see now.

### P3. `exp` and `pow` end with the same scaling, written four times

[`exp_f64_of`](../../core/math/repro/exp.loke#L78) and
[`pow_f64_of`](../../core/math/repro/pow.loke#L117) share six lines after
`exp_kernel`: `m := k >> 7`, `f64_decided`, the `m >= -1021` guard against a
subnormal result, and the two-step scaling past 2^1023. The `f32` procedures
share three ([exp](../../core/math/repro/exp.loke#L101),
[pow](../../core/math/repro/pow.loke#L147)). One
`exp_scaled(k, h, l) -> (decided: bool, value: f64)` and its `f32`
counterpart keep the subnormal guard and its comment in one place; the
callers differ only in which slow path they fall to.

### P3. Four slow paths set the sign bit by hand

[`log_slow`](../../core/math/repro/log.loke#L138),
[`log_base_slow`](../../core/math/repro/log_base.loke#L75),
[`trig_slow`](../../core/math/repro/trig.loke#L319), and
[`tan_slow`](../../core/math/repro/tan.loke#L135) each round a magnitude and
then OR in `u64(1) << (layout.width - 1)`. A
`fixed_round_signed(a, exponent, negative, layout)` in `fixed.loke` removes
the four blocks, and `log_slow` and `log_base_slow` become one line each.
`Float_Layout.width` is then read only by
[`atan2_tiny`](../../core/math/repro/atan.loke#L106), to choose between the
two quarter-turn tables.

### P3. The `f64` trigonometric results branch on a sign the `f32` ones were written not to branch on

[`signed_f32`](../../core/math/repro/trig.loke#L276) exists because the
result's sign "is as good as random" once arguments span quadrants.
[`trig_f64`](../../core/math/repro/trig.loke#L239) and
[`tan_f64`](../../core/math/repro/tan.loke#L81) return through
`if (negative != flip) { return 0.0 - y; }`. An `f64` twin that ORs the sign
bit took `sin` and `cos` from about 38.0 to 36.6 ns and `tan` from 48.6 to
47.2 over [-10, 10]: small, but it is one helper and two shorter returns. y is
never zero on the fast path, so `0.0 - y` and y with its sign bit set are the
same bits. The second `f32` step
([`trig_f32`](../../core/math/repro/trig.loke#L303),
[`tan_f32_of`](../../core/math/repro/tan.loke#L107)) can call `signed_f32`
too, instead of branching to `f32(0.0 - y)`.

### P3. Two spellings of one bit cast, and unnamed patterns

`arith.loke` defines [`from_bits`](../../core/math/repro/arith.loke#L52), and
it is used 63 times. The package also writes `unsafe.transmute(f64, ...)` 66
times, 29 of them as `unsafe.transmute(f64, u64(CONSTANT))`, the case the
helper is for. The split follows files, not meaning: `LN2_HI` is
`unsafe.transmute(f64, u64(LN2_HI))` in
[`log.loke`](../../core/math/repro/log.loke#L84) and `from_bits(LN2_HI)` in
[`pow.loke`](../../core/math/repro/pow.loke#L97). The `f32` side has no
helper, so `unsafe.transmute(f32, u32(x_slow(..., F32_LAYOUT)))` is the last
line of ten procedures. Use `from_bits` throughout, add its `u32` twin, and name the
patterns `repro.loke` repeats as literals: the magnitude mask (33 lines in
the package) and +Inf in each width, which also serves as the NaN threshold.
`arc.loke`'s window of 524288 ulps and the bare 4, 8, and 16 of the other
`f32` first approximations could take names as `QUICK_POW_ULPS` and
`QUICK_TRIG_ULPS` have.

### P3. `arc_f64_of` and `arc_f32_of` repeat the choice of operand order

Both procedures hold the same nine lines: `arc_root`, two zeroed locals, and
an `if (a_small)` that passes (a, w) or (w, a) to `atan2_pair_kernel`
([f64](../../core/math/repro/arc.loke#L129),
[f32](../../core/math/repro/arc.loke#L157)). One
`arc_kernel(a, a_small, part) -> (high, low, w_near)` serves both and hands
`arc_slow` its `w_near`.

### P3. Comments that no longer match the code beside them

- [`trig_kernel`](../../core/math/repro/trig.loke#L209) says it returns "a
  quadrant of -1 for the slow path". It returns `decidable = false`; the
  quadrant of -1 is `reduce`'s.
- [`HYPOT_MARGIN`](../../core/math/repro/hypot.loke#L36) cites a bound of
  2^-100, and the file's head derives 2^-101 for the same path.
  [`arc_root`](../../core/math/repro/arc.loke#L73) promises 2^-101 where the
  head derives 2^-102.4. Each constant is safe; the two numbers for one bound
  make a reader re-derive it.
- [`atan2_kernel`](../../core/math/repro/atan.loke#L133) takes n from
  2^-102, and `atan2_operands` three lines above says n is at least 2^-101.
- The head of [`arc.loke`](../../core/math/repro/arc.loke#L34) records what
  an earlier version's Newton steps "once left". That is history, which
  belongs in the commit or `comments.md`.
- [`MARGIN`](../../core/math/repro/arith.loke#L46) is "twice the relative
  error the fast paths are bounded by". The heads give 2^-67.8, 2^-67.9,
  2^-68, and 2^-68.2, so the factor is 3.5 to 4.6; say "at least twice".

## Structure and cost

- The layering is sound and should stay: special cases in `repro.loke`, one
  file a function family with its error analysis at the head, a double-`f64`
  kernel returning a pair, `f64_decided` or `f32_decided` on it, and a
  `@(cold)` fixed-point path that returns a bit pattern for either layout.
  The generated blocks are checked against the oracle, and no table repeats
  another: `pow` reuses `LOG_TABLE` and adds only the fine table, `tan`
  reuses the sine and cosine table, and `asin` and `acos` reuse `atan2`'s
  two tables and its slow path. The only overlap is that three entries of
  `QUARTER_TURNS` are `PIO2_HI` scaled by a power of two.
- How often the slow path runs, measured on 4·10^6 seeded arguments each:
  once in about 5,700 calls for `exp`, `log`, `log2`, `sin`, `cos`, `asin`,
  `acos`, `atan`, `atan2`, and `pow`, once in 2,800 for `tan` with its
  doubled margin, and not once for `hypot`. That is what a window of 2^-66
  predicts, 2·2^-66 over an ulp's 2^-52 to 2^-53. A slow call takes 3.8 µs
  for `exp`, `sin`, and `cos`, 4.1 for `atan`, 4.5 for `asin`, 6.1 for `log`,
  7.9 for `tan`, and 9.5 for `pow`, so it is 2% to 5.5% of the mean time of a
  call and a spike of 100 to 250 times the usual latency. Sizing each
  margin to its own bound instead of the shared 2^-66 would halve the rate at
  most, a gain under 3% of throughput. Deciding at twice the bound is the
  design
  [Standard-library API choices](../comments.md#standard-library-api-choices)
  records, and as a guard on hand-derived bounds it is a fair price. The numbers are here for item 1 of
  [Future plans](../future-plans.md#standard-library-maturity), which asks
  for the slow paths' latency.
- The slow path's time is `fixed_times`, 36 double-width products a call,
  not the divisions: `fixed_divided_small` rewritten with two 64-bit
  divisions a limb in place of the 128-bit pair changed the slow calls by 3%
  to 8%, inside the noise, so it is not proposed. A product that kept only
  the high half would be faster, but `hypot_slow` and `arc_slow` rely on
  exact products.
- One driver taking a fast and an accurate evaluator is not worth having.
  The scaffold the functions share is three lines; their arguments, scalings,
  and sign handling differ, and a procedure-valued parameter would put an
  indirect call on each fast path. The pieces that are truly the same are the
  subjects of the findings above.
- Merging `sin_kernel` and `cos_kernel` into one kernel with selected
  coefficients was measured and rejected on 2026-10-30, as
  [Standard-library API choices](../comments.md#standard-library-api-choices)
  records; the split proposed for `tan` shares only the common prefix and
  leaves both bodies as they are.
- [`atan2_kernel`](../../core/math/repro/atan.loke#L136) is
  [`atan2_pair_kernel`](../../core/math/repro/arc.loke#L102) with both low
  parts zero, 22 lines each. Calling the pair kernel from `atan2` would give
  the same results, since the extra terms are exact zeros added to nonzero
  values, but it would put three products and four sums on `atan`'s and
  `atan2`'s fast path that the optimizer may not remove, as x·0 and x + 0 are
  not identities for signed zeros. Not recommended.
- The `_f32` public procedures repeat the `f64` special-case ladders with
  32-bit patterns, `pow_f32` most of all. Widening first and sharing a
  classifier would work for zeros, infinities, and ±1, which narrow exactly,
  but not for NaN, whose conversion
  [design.md leaves unspecified](../design.md#floating-point-operators); each
  wrapper would keep its NaN tests, and the saving is about ten lines for
  `pow` against a three-result helper. Not recommended.
- [`core/math/geometry/expansion.loke`](../../core/math/geometry/expansion.loke#L14)
  has its own `two_sum`, `fast_two_sum`, and Dekker product. That is a
  recorded decision in `comments.md`, and the products differ: this package's
  takes FMA under `@(cpu_dispatch)`, and the predicates split one operand
  once for many products.
- [`hypot_f32_of`](../../core/math/repro/hypot.loke#L78) cannot reach its
  `!near` return: when b is below 2^-61 a, both `sqrt(a*a + b*b)` and the
  pair's root are exactly a, whose low 29 bits are zero, so one of the two
  `f32_decided` tests has already returned. It is harmless as a guard for
  `hypot_slow`'s operands.
- `bench/math_compare` times 4,096 fixed arguments a function. At one slow
  call in 5,700, whether that set holds a slow argument moves a function's
  figure by about a nanosecond, which is worth knowing when comparing two
  runs with different seeds or ranges.
