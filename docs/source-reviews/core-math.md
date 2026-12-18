# Review of `core/math`

Scope: `math.loke` and `complex.loke`, read against
[`core:math`](../standard-library.md#coremath). Probes were compiled with the
checked-in `lokec.exe`; none of the sources were changed.

## Findings

### P2. The `f32` blocks of `Complex` and `Quaternion` repeat the `f64` bodies line for line

[`impl Complex(f64)`](../../core/math/complex.loke#L208) and
[`impl Complex(f32)`](../../core/math/complex.loke#L285) each hold a 36-line
Smith division that differs only in the spelling of four constants
(`F64_MAX/2.0`, `F64_SCALE_UP`, `F64_SCALE_DOWN`, and the literals `0.5`, `1.0`,
`2.0`) and in `abs` against `abs_f32`. The two
[`Quaternion` `inverse`](../../core/math/complex.loke#L356) bodies are the same
ten lines twice. The long comment that explains the scaling sits on the `f64`
copy only, so the `f32` copy is an unexplained body that has to be kept in step
by hand.

A generic body is checked when it is instantiated, so one private helper can
hold each algorithm and take the format's constants as arguments. A probe with
this shape compiled and gave the library's quotients at both widths:

```loke
@(private)
smith_divide :: proc(left, right: Complex($T), half_max, scale_up, scale_down: T) -> Complex(T) {
	a, b := left.real, left.imaginary;
	c, d := right.real, right.imaginary;
	result_scale := T(1);
	denominator_largest := max(magnitude(c), magnitude(d));
	...                       // the present body, with T(0.5) and T(2)
}

// `abs` at the width of `T`.
@(private)
magnitude :: proc(x: $T) -> T {
	when (T == f32) { return abs_f32(x); } else { return abs(x); }
}
```

Each `divide` becomes one call, `return smith_divide(left, right, F64_MAX/2.0,
F64_SCALE_UP, F64_SCALE_DOWN);`, and each quaternion `inverse` one call to a
generic `scaled_inverse(self)` built on the same `magnitude`. The operations and
their order are unchanged, so the results keep their bits. About 35 lines go,
and the explanation is attached to the only copy. The exact-specialization
blocks stay as the comment at
[line 194](../../core/math/complex.loke#L194) wants them; only their bodies
move.

### P2. `equal` on `Complex` and `Quaternion` restates structural equality and costs the types their hash

[`Complex.equal`](../../core/math/complex.loke#L66) and
[`Quaternion.equal`](../../core/math/complex.loke#L149) compare the fields in
declaration order with each field's `==` and stop at the first unequal one.
That is exactly the structural `==` every struct already has
([Comparison operators](../design.md#comparison-operators)): a NaN component is
unequal, `-0.0` equals `0.0`, and a user `T`'s inherent `==` is the one used. A
probe record with no declared `==` gave the same answers in each of those
cases.

Declaring the operator is not free. A struct gets a generated `hash` only when
it declares neither `==` nor `hash` ([Maps](../design.md#maps)), so:

```loke
seen: map[math.Complex(int)]bool = {};
```

is rejected with `L0586`, "it has an inherent `==` but no inherent `hash`".
Gaussian and Hurwitz integers are reasonable keys. Delete both operators (9
lines): `==` and `!=` keep their meaning, `linalg.Scalar`'s `a == b`
requirement is still met, and the integer instantiations become hashable while
the float ones stay unhashable, as floats are. The spec's list of members
still holds, since `==` is still there. The same finding, with more at stake,
is in [core-math-linalg.md](core-math-linalg.md).

### P3. `is_normal` is missing from the classification procedures, and three packages write it

The package has `is_nan`, `is_infinite`, and `is_finite` as bit tests but no
`is_normal`. [`linalg`](../../core/math/linalg/linalg.loke#L100) writes it
twice, as `is_finite(x) && abs(x) >= MIN_NORMAL`, and
[`geometry`](../../core/math/geometry/sphere.loke#L70) a third time. Add
`is_normal` and `is_normal_f32` beside
[`is_finite`](../../core/math/math.loke#L132), as one test of the exponent
field (`e := bits & F64_EXPONENT; return e != 0 && e != F64_EXPONENT;`), and
let the three callers use them. That is one mask and two integer compares in place of a finite test and a
floating compare of the magnitude.

### P3. The package does not use its own `to_bits` and `from_bits`

The spec says of them that "they replace `unsafe.transmute` wherever the
question is only what the bits are". The package itself still spells that
question as `unsafe.transmute` about forty times: the sixteen limits and scale
constants ([lines 77 to 106](../../core/math/math.loke#L77)), the
classification and sign procedures
([lines 114 to 178](../../core/math/math.loke#L114)), and
[`fma`](../../core/math/math.loke#L680). With the two groups,
`is_nan` reads `return (to_bits(x) & F64_MAGNITUDE) > F64_EXPONENT;` and
`F32_INFINITY :: from_bits(u32(0x7f800000));`; a probe confirmed that a
`from_bits` call is accepted as a constant's value and equals the present one.
`core:unsafe` is then named only in the six one-line bodies at
[line 267](../../core/math/math.loke#L267), which is what the comment at
line 75 already claims in spirit.

### P3. The wrapping and checked procedures reach the interface file without documentation, and with twelve extra names

The explanation of `wrapping_add`, `wrapping_sub`, `wrapping_mul`, and the
`checked_` forms is the `//` section comment at
[line 275](../../core/math/math.loke#L275), which is not a doc comment. In
`api.loki`, the file a user is told to read, the three `wrapping_` groups and
[`checked_sub`](../../core/math/math.loke#L331) have no text at all. Give each
group a one-line `///` ("`a + b`, keeping the low bits, as `+%` does; two
vectors of integer lanes wrap lane by lane") and `checked_sub` the twin of
`checked_add`'s line.

The groups' members are public too: `wrapping_add_integer`,
`wrapping_add_lanes`, and their `sub` and `mul` twins, and `to_bits_f16` to
`from_bits_u64`. The spec names none of the twelve, and none has a doc comment.
`linalg` marks the members of `approx_equal`, `determinant`, and `rotation`
`@(private)`, which a public group permits. Either mark these the same way or
list them in the spec; as they are, they are public API by accident.

### P3. `fused_operand` builds its result twice

[`fused_operand`](../../core/math/math.loke#L823) has two returns that repeat
the sign test and differ only in the hidden bit and in using 1 for a zero
exponent field, and it computes `u64(2*max_exponent + 1)` three times. One
return states the rule directly:

```loke
mask := u64(2*max_exponent + 1);
biased := int(field & mask);
fraction := u128(bits & ((u64(1) << fraction_bits) - 1));
// A subnormal has the exponent of the smallest normal and no hidden bit.
if (biased == 0) { biased = 1; } else { fraction |= u128(1) << fraction_bits; }
return {negative = field > mask, significand = fraction,
	exponent = biased - max_exponent - fraction_bits};
```

`1 - max_exponent - (precision - 1)` is the `2 - max_exponent - precision` the
subnormal branch writes now.

### P3. `join` tests the sign of a float three ways

[`join`](../../core/math/complex.loke#L177) has one `when` branch per float
width, the `f16` one converting to `f32` first. Widening to `f64` is exact and
keeps the sign bit and whether the value is a NaN, so one branch serves all
three:

```loke
when (T == f64 || T == f32 || T == f16) {
	negative = sign_bit(f64(component)) && !is_nan(f64(component));
} else when (Ordered(T)) {
	negative = component < T(0);
}
```

A probe of this form answered as the present code does for `-0.0`, both NaN
signs, an `f16`, and signed and unsigned integers.

### P3. Comments that still describe a Windows-only package

The comment over the foreign block,
["The Windows x64 toolchain links the CRT"](../../core/math/math.loke#L498),
predates the Linux port, where the same declarations bind `libm` through `-lm`
([linux-support.md](../linux-support.md)). The package doc comment says
"CRT-backed procedures" ([line 14](../../core/math/math.loke#L14)) and the mask
comment "no CRT call" (line 91) where the spec, and the rest of this file, say
"C library". Reword the three to the platform-neutral term.

## Structure and cost

- The two-names-per-width surface (`sqrt`, `sqrt_f32`) is a recorded decision
  ([Standard-library API choices](../comments.md#standard-library-api-choices))
  and the one-line twins are its price. They are not worth a generic layer: the
  bodies are a single call each, and the intrinsics behind `floor`, `sqrt`,
  `mod`, and `fma` are already generic over the two widths.
- The 26 public transcendentals wrap 26 private foreign declarations. Making
  the foreign declarations themselves public would delete the wrappers, but
  would give `math.sin` the `"c"` calling convention as its type, which shows
  in every procedure value and generic callback. Keep the wrappers.
- `checked_mul` detects overflow by dividing the product by `a`, and the
  `wrapping_` forms compute in `u128`. Neither costs anything in an optimized
  build: at `-opt=speed` the `i64` and `u64` instantiations of `checked_mul`
  compile to one multiply and its overflow flag, with no division, and
  `checked_add` to an add and a compare. Only `-opt=none` pays for the written
  form. No change recommended.
- `fused_multiply_add` serves both widths from one body parameterized by
  precision and exponent range, which is the right shape; the `f32` and `f64`
  `fma` shells around it differ only in the transmutes.
- `Quaternion.inverse` spends twelve divisions where four and a reciprocal
  would do. Its comment gives the reason, a subnormal scale overflowing the
  shared factor, and a reciprocal would also change the rounding. Keep it.
- In `Complex.divide`, the magnitudes of `c` and `d` are taken once for the
  scaling decision and again for the branch choice. They are bit masks, and the
  rescaling between the two uses is by a power of two, so nothing is gained by
  sharing them.
- Not verified: whether any caller depends on the twelve group-member names of
  the wrapping and bit-conversion groups. Nothing in `core`, `tests/run`, or
  the documents names them.
