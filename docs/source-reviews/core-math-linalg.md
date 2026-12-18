# Review of `core/math/linalg`

Scope: `linalg.loke`, `vector.loke`, `matrix.loke`, `rotation.loke`,
`transform.loke`, and `lanes.loke`, read against
[`core:math/linalg`](../standard-library.md#coremathlinalg). Probes were
compiled with the checked-in `lokec.exe`; timings are `-opt=speed` at `f64` on
a machine that was running other work, so read them as ratios. None of the
sources were changed.

## Findings

### P2. The `equal` operators restate structural equality and make an integer vector unusable as a map key

`Vector2`, `Vector3`, `Vector4`
([vector.loke lines 67](../../core/math/linalg/vector.loke#L67),
[212](../../core/math/linalg/vector.loke#L212), and
[366](../../core/math/linalg/vector.loke#L366)) and
[`Matrix`](../../core/math/linalg/matrix.loke#L178) each declare
`operator(==)` that compares components in declaration or storage order with
the element's `==`. Every struct already has that comparison
([Comparison operators](../design.md#comparison-operators)): fields in
declaration order, arrays by index, the first unequal part ending it, a part
with an inherent `==` compared by that operator. A probe record without the
operator gave the same answers for a NaN component, for `-0.0` against `0.0`,
for a nested `[C][R]T`, and for a user rational whose `==` is not field-wise.

Declaring it has a cost the package does not want. A struct gets a generated
`hash` only when it declares neither `==` nor `hash`
([Maps](../design.md#maps)), so the most common use of an integer vector fails:

```loke
visits: map[linalg.Vector2(int)]int = {};
```

`lokec` rejects it with `L0586`, "`Vector2(int)` cannot be a map key: it has an
inherent `==` but no inherent `hash`". `geometry.Aabb2(int)` inherits the
problem through its fields. The same probe record with no declared `==` keyed a
map.

Delete the four operators, about 20 lines. `==` and `!=` keep their meaning in
every package (structural equality across packages was checked on
`geometry.Aabb2`, which declares none), `Vector3(int)` and `Matrix(int, R, C)`
become `Hashable`, and the float instantiations stay unhashable, as floats are.
The spec's "exact `==`" needs no change. Add a `tests/run` case for the map
key. [core-math.md](core-math.md) has the same finding for `Complex` and
`Quaternion`.

### P2. `solve` and `determinant_elimination` each write the forward elimination, and `solve` divides every factor twice

[`determinant_elimination`](../../core/math/linalg/matrix.loke#L261) and
[`solve`](../../core/math/linalg/matrix.loke#L287) both run the same loop:
choose the pivot row, test it, swap, eliminate below. They share three helpers
([`pivot_row`, `swap_rows`, `eliminate_below`](../../core/math/linalg/matrix.loke#L347))
but not the loop, and `solve` cannot use `eliminate_below` for its right-hand
side, so it [computes `a[k][r]/a[k][k]`](../../core/math/linalg/matrix.loke#L302)
for the right-hand side and then calls `eliminate_below`, which divides the
same two elements again. That is `N(N-1)/2` repeated divisions, six for a
4 x 4, and one formula that has to stay identical in two places for the result
to be right. The pivot's magnitude is also taken twice, once in `pivot_row` and
once in the test after it.

One helper can do the whole forward pass on both arrays; the determinant passes
a right-hand side of no columns:

```loke
// Forward elimination with partial pivoting, the pivot the first element of
// largest magnitude in its column, with the same row operations applied to
// `x`. Whether the swaps were odd, or `.none` at a zero or NaN pivot.
@(private)
eliminate :: proc(a: ^mut [$N][N]$T, x: ^mut [$K][N]T) -> Option(bool) where Real(T) {
	odd := false;
	foreach (k in 0 ..< N) {
		p := k;
		best := a^[k][k].abs();
		foreach (r in k + 1 ..< N) {
			magnitude := a^[k][r].abs();
			if (best < magnitude) { p, best = r, magnitude; }
		}
		if (!(T(0) < best)) { return .none; }
		if (p != k) {
			foreach (c in 0 ..< N) { a^[c][p], a^[c][k] = a^[c][k], a^[c][p]; }
			foreach (j in 0 ..< K) { x^[j][p], x^[j][k] = x^[j][k], x^[j][p]; }
			odd = !odd;
		}
		foreach (r in k + 1 ..< N) {
			factor := a^[k][r]/a^[k][k];
			foreach (c in k + 1 ..< N) { a^[c][r] = a^[c][r] - factor*a^[c][k]; }
			foreach (j in 0 ..< K) { x^[j][r] = x^[j][r] - factor*x^[j][k]; }
		}
	}
	return odd;
}
```

`solve` is then `_ = eliminate(&mut a, &mut x) or_return;` followed by its back
substitution, and the determinant declares `none: [0][R]T = {};`, calls
`eliminate(&mut a, &mut none)`, and multiplies the diagonal. `pivot_row`,
`swap_rows`, and `eliminate_below` go, as do the two hand-written three-line
swaps, for about 25 lines less. A probe of exactly this code, zero-column
instantiation included, gave the library's bits for a 5 x 5 determinant, a
5 x 5 inverse, a singular matrix, and a 3 x 3 `f32` solve with one column; the
operations and their order are unchanged. A 4 x 4 inverse took 58 to 70 ns with
it against 72 to 85 ns for the library in the same run.

### P2. A 4 x 4 inverse costs about four times its closed form (a change of results: needs a decision)

[`inverse`](../../core/math/linalg/matrix.loke#L320) is `solve(identity())` at
every size, so the 3 x 3 behind
[`inverse_affine`](../../core/math/linalg/transform.loke#L152) and
[`normal_matrix`](../../core/math/linalg/transform.loke#L169) and the 4 x 4 of
a camera or a skinning palette run the general algorithm: a pivot search and a
conditional row swap per column, loops the optimizer does not fully unroll, a
bounds check that survives optimization, and 22 divisions for a 4 x 4 (28 before the
previous finding). Measured, a 4 x 4 inverse with its result consumed took 107
to 123 ns; a cofactor (adjugate) inverse from the twelve 2 x 2 minors, with one
determinant and sixteen divisions by it, took 22 to 31 ns in the same loop. The
package's own cofactor [`determinant`](../../core/math/linalg/matrix.loke#L227)
is 4 ns.

This is not a drop-in change, and I am reporting it for a decision, not
recommending it outright:

- The results differ in the last bits (the probe agreed to `1e-12` and not bit
  for bit), so the expected output of the `lib_linalg` tests changes.
- The spec says normatively that `solve`, `inverse`, and `determinant` above
  4 x 4 "use Gaussian elimination with partial pivoting", and defines `.none`
  by pivots. A cofactor form would define it by a zero determinant or a
  non-finite element.
- Partial pivoting is the more accurate method for a badly conditioned matrix.
  Other libraries (Eigen, GLM, DirectXMath) accept the cofactor form up to
  4 x 4 for its speed.

If it is taken, restrict it to `R <= 4`, as `determinant` already is, keep
elimination for `solve` and for larger matrices, and say in the spec that
`inverse` up to 4 x 4 is the adjugate over the cofactor determinant, which
also makes `inverse` and `determinant` agree on which small matrices are
singular.

### P3. Five rotation constructors are one body

[`rotation_x`, `rotation_y`, `rotation_z`](../../core/math/linalg/transform.loke#L189),
and [`rotation_2d`](../../core/math/linalg/transform.loke#L254) each take the
sine and cosine, start from the identity, and set the same four elements of one
coordinate plane; `rotation_2d` is `rotation_z` at 3 x 3 character for
character. One private member holds it:

```loke
// The rotation by `angle` that turns axis `from` toward axis `to`.
@(private)
plane_rotation :: proc(angle: T, from, to: int) -> Matrix(T, R, C) where R == C, Real(T) {
	c, s := angle.cos(), angle.sin();
	result := Matrix(T, R, C).identity();
	result.columns[from][from] = c;
	result.columns[from][to] = s;
	result.columns[to][from] = -s;
	result.columns[to][to] = c;
	return result;
}
```

`rotation_x` is `plane_rotation(angle, 1, 2)`, `rotation_y` `(angle, 2, 0)`,
`rotation_z` and `rotation_2d` `(angle, 0, 1)`, and
[`rotation_planar`](../../core/math/linalg/transform.loke#L229) the same at
2 x 2. A probe compared the helper with the four public constructors with `==`,
each at 3 x 3 or 4 x 4; the 2 x 2 case is by inspection. About 15 lines go.

### P3. Five `approx_equal` bodies spell out one loop

[`approx_equal_vector2` to `approx_equal_quaternion`](../../core/math/linalg/linalg.loke#L226)
each call `check_tolerances` and then `close` once per component, written out.
All but the scalar one can pass arrays to one helper, which a probe compiled
for a vector's `[N]T` and a matrix's `[R*C]T`:

```loke
@(private)
close_all :: proc(a, b: [$N]$T, absolute, relative: T) -> bool where Real(T) {
	check_tolerances(absolute, relative);
	foreach (i in 0 ..< N) {
		if (!close(a[i], b[i], absolute, relative)) { return false; }
	}
	return true;
}
```

The vector members become `return close_all(a.to_array(), b.to_array(),
absolute, relative);`, the matrix one the same (`to_array` is column-major, the
order the present loops use), and the quaternion one two `[4]T` literals.
About 10 lines go and the comparison order is unchanged.

### P3. Empty `case:` arms followed by the real default, and switches that are an `if`

Eight switches in the package end in an empty arm and put the default after
the closing brace: the six
[`get` and `get_mut`](../../core/math/linalg/vector.loke#L72) indexers (`case:`
then `panic(...)` after the switch),
[`axis_rotation`](../../core/math/linalg/rotation.loke#L325), and
[`quaternion_part`](../../core/math/linalg/rotation.loke#L339). No other
package in `core` writes a default this way. `case: panic("linalg.Vector2 index
out of range:", index);` as the last arm compiles, in the `inout`-returning
form too, and says where the default is.

Two more are a conditional pattern
([Conditional patterns](../design.md#conditional-patterns)) written as a
two-arm switch with an empty `.none`:
[`quaternion_between_or_half_turn`](../../core/math/linalg/rotation.loke#L117)
is `if (case .some(q) = turn_between(u, v)) { return q; }`, and
[`turn_between`](../../core/math/linalg/rotation.loke#L135) the same over
`c.reject(u).normalize()`.

`quaternion_part` itself, nine lines used on one line of `to_euler`, is an
array index: `parts := [3]T{scaled.i, scaled.j, scaled.k};` then `parts[i]`,
`parts[j]`, `parts[k]*sign`.

### P3. `determinant` above 4 x 4 answers 0 for a matrix with a NaN

[`determinant_elimination`](../../core/math/linalg/matrix.loke#L266) returns
`T(0)` when the pivot fails `T(0) < |pivot|`, which a NaN pivot fails too, and
a NaN anywhere in the working part of the matrix reaches a pivot. So:

```loke
m := linalg.Matrix(f64, 5, 5).identity();
m[2, 2] = math.F64_NAN;
fmt.println(m.determinant());   // 0.0
```

The same matrix at 4 x 4, through the cofactor form, prints `nan`. The package
promises that "degenerate input is never a silent zero or NaN". Return zero
only for a pivot that `== T(0)`, and otherwise the pivot itself, which is the
NaN; if the shared `eliminate` of the finding above is adopted, it has to
report which of the two stopped it, for instance by returning the failed pivot.
A zero pivot with a NaN below it in the same column is still missed, because
the pivot search never selects a NaN; selecting one (`best < magnitude ||
!(magnitude == magnitude)`) closes that too and leaves `solve`'s `.none`
unchanged. Add the reproduction as a test.

### P3. `perspective`'s doc comment leaves out the infinite cases it rejects

The comment on [`perspective`](../../core/math/linalg/transform.loke#L284) says
"a non-positive `aspect` or `near`" panics. The assertions and the spec also
reject an infinite `aspect` and an infinite `near`. Say "a non-positive or
infinite `aspect` or `near`", as the spec does.

## Structure and cost

- The three vector blocks are the same 150 lines at three lengths, and I do not
  recommend folding them. The file's opening comment gives the reason, named
  fields, and the alternatives are worse: bodies written over `to_array` and
  `from_array` are longer than the one-line members they would replace, and a
  generic `Vector(T, N)` was rejected in
  [Standard-library API choices](../comments.md#standard-library-api-choices).
  The `format` members could share a helper, but there is no `fmt` call that
  concatenates with the caller's options, so it would save about ten lines.
- `is_normal` for `f32` and `f64` is written here and again in
  `core/math/geometry`; [core-math.md](core-math.md) proposes `math.is_normal`.
- Repeated subexpressions that look like wasted work are not, in an optimized
  build. The 4 x 4 cofactor determinant calls `determinant3` four times and so
  writes each of the six 2 x 2 minors of the lower rows twice, and
  `from_quaternion` writes each of its nine products twice; both are the same
  expression each time, so the optimizer shares them (the determinant compiles
  to 16 multiply instructions, mostly packed, and runs in 4 ns). Naming the
  minors or the products would only help `-opt=none`. The 4 x 4 product
  vectorizes as [the lanes note](../comments.md#standard-library-api-choices)
  says.
- `quaternion_from_euler` multiplies three quaternions that each have two zero
  components with the full Hamilton product, and the optimizer cannot drop a
  float multiplication by zero: 30 of the 32 multiply instructions remain. A
  sparse form would be about 12, but it can differ in the sign of a zero
  component and needs a parity case per order. Not recommended unless a
  profile shows it.
- Every rotation constructor takes `angle.cos()` and `angle.sin()` separately
  (about ten places), and `Real` has no combined slot, so `core:math/repro` reduces
  each argument twice. A `sin_cos` in `repro` and in `Real` would share the
  reduction; adding a slot breaks user implementations of `Real`. This is an
  expectation, not a measurement, and belongs to a review of `repro`.
- `normalize`, `quaternion_normalize`, and `nlerp` divide each component by the
  length. Multiplying by one reciprocal would be faster and would change the
  rounding of every result; the package documents its operations step by step,
  so leave them.
- The `f32` `Simd` forms in `lanes.loke` are small, measured, and bit-identical
  to the scalar forms they shadow. Nothing to change.
- `rotation.loke` builds every quaternion with
  `math.Quaternion(T).from_components(...)`. That is required, not style: a
  positional literal of another package's record is `L0709`.
- Not verified: the accuracy of a cofactor inverse on badly conditioned
  matrices, and whether any `tests/run` expectation depends on the order of
  operations inside `eliminate_below` beyond what the bit-for-bit probe
  covered.
