# Review of `core/math/dense`

Scope: the nine `.loke` files of the package, read whole, against
[`core:math/dense`](../standard-library.md#coremathdense). Timings are single
runs at `-opt=speed` on one machine, `f64`, through the public API. Rewrites
marked *verified* were made in a scratch copy of the package, which then passed
the seven `tests/run/lib_dense*.loke` tests and printed the bit patterns of
`bench/dense.expected`; nothing in the repository was changed.

## Findings

### P1. Every `f32` or `f64` product zeroes 80 KB of stack before it starts — fixed

[`fast_product`](../../core/math/dense/kernel.loke#L130) declares its two pack
buffers as `[TERMS*2*W]F = {}` and `[TERMS*COLUMNS]F = {}`, 16 KB and 64 KB for
`f64`, and [`fast_path`](../../core/math/dense/kernel.loke#L106) sends every
product with contiguous columns there, whatever its size. The buffers are
written by the packing loops before `tile` reads them, so the zeros are never
read, but they cost about 1.4 µs a call:

| `multiply_into`, `n x n` `f64` | now | buffers `= ---` |
| --- | --- | --- |
| 2 | 1431 ns | 13 ns |
| 4 | 1488 ns | 55 ns |
| 8 | 1505 ns | 129 ns |
| 16 | 2146 ns | 763 ns |
| 32 | 7143 ns | 6131 ns |

Declare both `= ---` ([Zero values](../design.md#zero-values); the file already
imports `core:unsafe`). *Verified*: same bits. It would be the first `= ---` in
`core/`; if that is unwanted, the alternative is a size test in `fast_path`
that sends small products to the scalar kernel, which gives the same bits. The
8 KB `square` blocks of [`left_looking`](../../core/math/dense/factor.loke#L554)
and [`trailing_update`](../../core/math/dense/factor.loke#L620) are zeroed the
same way and then fully written by the copy loop that follows.

### P2. A product with fewer than four columns, or fewer than `2W` rows, takes the fast path's slowest loop — fixed

`fast_product` forms tiles of `2W x 4` outputs and leaves the rest to
[`single`](../../core/math/dense/kernel.loke#L86), one element at a time, each
walking a row of `a` with stride `xc`
([the leftover loop](../../core/math/dense/kernel.loke#L177)). For a matrix
times a vector there are no tiles at all, so the whole product is row walks of
column-major storage, while the scalar kernel of
[`product_into`](../../core/math/dense/operations.loke#L75) is a column `axpy`
that the compiler can vectorize without reordering anything. Measured, `A x`
for a square `A`, fast path against the scalar kernel (reached by giving `out`
a row stride of 2): 0.36 ms against 0.10 ms at 512, 7.7 against 3.7 at 2048,
34 against 11 at 4096, same bits.

Return false from `fast_path` when `out.column_count < 4` or
`out.row_count < 2*W`; one line, and each element keeps its order.

### P2. Three copies of the Householder application — fixed

[`reflect_columns`](../../core/math/dense/qr.loke#L172) (vector and targets in
one raw storage), [`reflect_column`](../../core/math/dense/qr.loke#L219) (its
one-column tail), and [`reflect`](../../core/math/dense/qr.loke#L349) (vector
in a `View`, targets in a `View_Mut`) are the same four-columns-at-a-time
kernel and the same tail, written out three times; `reflect`'s tail repeats
`reflect_column` line for line. One kernel that takes the vector as its own
pointer and stride serves all of them:

```loke
reflect_raw :: proc(v: [^]$T, vs: int, flag: bool, x: [^]T, rs, cs, head, end: int,
	scale: T, first, last: int) where linalg.Scalar(T)

// reflect_columns(p, rs, cs, head, column, end, scale, first, last) is
reflect_raw(p[column*%cs:], rs, false, p, rs, cs, head, end, scale, first, last);
// reflect(f, head, column, scale, b) is
reflect_raw(unsafe.raw_data(f.data)[column*%f.column_stride:], f.row_stride, f.conjugated,
	unsafe.raw_data(b.data), b.row_stride, b.column_stride, head, f.row_count, scale, 0, b.column_count);
```

*Verified*: `qr.loke` goes from 420 to 359 lines, real and complex results keep
their bits, and `Qr 1024` in `bench/dense.loke` is unchanged (58 ms against
60 ms). For a complex `T` the raw callers gain a test of a `false` flag per
element, as `reflect` already has.

### P2. `left_looking`'s panel step is `trailing_update` — fixed

The body of [`left_looking`](../../core/math/dense/factor.loke#L560) under
`if (j0 > 0)`, 17 lines with four `fast_product` calls, is
[`trailing_update`](../../core/math/dense/factor.loke#L612) for one chunk: the
columns `j0 ..< j1` as `right`, the columns before `j0` as `panel`, and
`g0 = j0`. The copy of the diagonal block, the two products, and the write-back
are the same statements with the same arguments.

```loke
if (j0 > 0) {
	left, right := whole.split_columns(j0);
	trailing_update(move(right).block(0, 0, n, j1 - j0), left.as_view(), j0);
}
```

*Verified*: same bits, with `whole := a` as `right_looking` has it.

### P2. The element-wise loops walk columns whatever the view's layout — fixed

[`fill`](../../core/math/dense/view.loke#L294),
[`copy_from`](../../core/math/dense/view.loke#L302),
[`scale_by`](../../core/math/dense/view.loke#L314),
[`add_scaled`](../../core/math/dense/view.loke#L325), and
[`elementwise_into`](../../core/math/dense/operations.loke#L141) loop `c` outside
and `r` inside. For a row-major view, which `from_row_major` and `transpose()`
make and which is how a C buffer arrives, that is a walk across the storage:

| `4096 x 4096` `f64` | column-major | row-major |
| --- | --- | --- |
| `fill` | 15 ms | 182 ms |
| `scale_by` | 17 ms | 205 ms |

Each of these computes an element from the elements at the same place, so the
order is free: when the written view has `column_stride < row_stride`, exchange
the two counts and the two strides of every operand before the loops, which is
the same operation on the transposes. One helper or three lines in each. It
changes no value. `dot` and `norm_frobenius` document their order and must stay
as they are.

### P2. A triangular solve with a transposed factor walks rows of the factor — fixed

[`lower_solve`](../../core/math/dense/operations.loke#L441) and
[`upper_solve`](../../core/math/dense/operations.loke#L462) subtract a multiple
of column `k` of the triangle from the rest of `b`'s column. Through a
transpose or adjoint, column `k` is a row of the storage.
[`Cholesky.solve_into`](../../core/math/dense/factor.loke#L691) does exactly
that for its second solve, `upper_solve(f.adjoint(), b, false)`, and so does
[`Lu.solve_adjoint_into`](../../core/math/dense/factor.loke#L399). Measured,
one right-hand side, `n = 4096`: `solve_lower_into(l, b)` 5.1 ms,
`solve_upper_into(l.transpose(), b)` 77 to 108 ms.

The row form gives each element the same subtractions in the same order, since
`x[r]` receives `u[r, c]*x[c]` for `c = n-1, n-2, ...` either way:

```loke
if (u.column_stride < u.row_stride) {
	// per column of b:
	for (r := n - 1; r >= 0; r -= 1) {
		sum := x[at(r)];
		for (c := n - 1; c > r; c -= 1) { sum = sum - u(r, c)*x[at(c)]; }
		x[at(r)] = sum if unit_diagonal else sum/u(r, r);
	}
}
```

*Verified* for `upper_solve`: same bits, 108 ms to 10.5 ms at 4096 and 1.04 ms
to 0.60 ms at 1024. `lower_solve` takes the mirror image with `c` increasing.

### P2. `tridiagonalize` forms `A v` with a branch per element and a row walk — fixed

[The loop](../../core/math/dense/eigen.loke#L159) computes `work[i]` as a sum
over `j` of [`hermitian_element`](../../core/math/dense/eigen.loke#L190), which
tests `j <= i` for every element and, for `j <= i`, reads along row `i` of
column-major storage. A sweep down each column of the lower triangle gives
every `work[i]` its terms in the same increasing `j`, reading only contiguous
columns: column `j` adds `x[i, j]*v[j]` to each `work[i]` below it, and then
adds the terms `conj(x[i, j])*v[i]`, `i > j`, to `work[j]`.

```loke
foreach (j in k + 1 ..< n) {
	vj := x[offset(j, k, rs, cs)];
	if (j == k + 1) {
		foreach (i in j ..< n) { work[i] = x[offset(i, j, rs, cs)]*vj; }
	} else {
		foreach (i in j ..< n) { work[i] = work[i] + x[offset(i, j, rs, cs)]*vj; }
	}
	sum := work[j];
	foreach (i in j + 1 ..< n) { sum = sum + conj(x[offset(i, j, rs, cs)])*x[offset(i, k, rs, cs)]; }
	work[j] = sum;
}
foreach (i in k + 1 ..< n) { work[i] = scale*work[i]; }
```

*Verified*: eigenvalues and eigenvectors keep every bit, real and complex;
`symmetric_eigen` goes from 939 ms to 836 ms at `n = 768` and from 21 ms to
19 ms at 256, and `hermitian_element` is deleted.

### P2. `inverse` and a solve with many right-hand sides run at scalar speed beside a blocked `lu` — fixed

`lu` is blocked around `fast_product`, but
[`Lu.solve_into`](../../core/math/dense/factor.loke#L260) is two passes of the
scalar substitution kernels over each column of `b`. At `n = 1024`, `lu` takes
83 ms and [`Lu.inverse`](../../core/math/dense/factor.loke#L287) on its result
627 ms, for three times the arithmetic (42 ms against 10 ms at 512): about
3.4 operations a nanosecond where `lu` reaches 8 and the product 10.

The unit lower solve already exists in blocked form:
[`update_columns`](../../core/math/dense/factor.loke#L174) solves a panel's
rows of `U` and subtracts `L21 U12` by `fast_product`, one subtraction per term
in increasing `k`, which is `lower_solve`'s order. Factoring that out for
`f32` and `f64` with contiguous columns makes the forward half of a
multi-column solve run on the kernel with the same bits. The upper solve
subtracts in decreasing `k`, which `fast_product` cannot do today; it would
need its packing loops to take the terms in reverse. I did not write or measure
either; the measurement above is the size of the gap.

### P3. The right reflectors of `bidiagonalize` walk rows — fixed

[`reflect_columns(x, cs, rs, ...)`](../../core/math/dense/svd.loke#L333) applies
a row reflector by exchanging the strides, so its "columns" are rows of the
storage: four sums each stepping by the column stride, then four updates the
same way. Sweeping the storage's columns instead, with one sum per target row
in a work vector (`w[j] = w[j] + conj(v[i])*x[j, i]` for each `i`, then
`x[j, i] = x[j, i] - f[j]*v[i]`), gives each `w[j]` its terms in the same
increasing `i`, reads contiguously, and has no dependence between the elements
of the inner loop. It needs an `m`-element scratch, which `golub_reinsch` can
allocate beside `e`. Not written or measured: the reason is the stride, and the
size of the gain is an expectation.

### P3. Four copies of the pivot row swap, two of them checked and row by row — fixed

[`Lu.solve_into`](../../core/math/dense/factor.loke#L264) and
[`Lu.solve_adjoint_into`](../../core/math/dense/factor.loke#L402) swap rows
through the checked `x[k, j]`, a row at a time across the columns of `b`;
[`blocked_lu`](../../core/math/dense/factor.loke#L133) and
[`update_columns`](../../core/math/dense/factor.loke#L170) do the same swaps
through a raw pointer, a column at a time, with the comment "so that each
column is read once". One private `swap_rows(m, rs, cs, columns, swaps, base,
reversed)` in the column order would serve all four and take the checks and
the row walk out of `inverse`, whose `b` has `n` columns.

### P3. The lane count is passed at twelve call sites in six `when` pairs — fixed

Every call of `fast_product` is written twice, under `when (T == f64)` with
`4` and under `when (T == f32)` with `8`:
[`fast_path`](../../core/math/dense/kernel.loke#L108),
[`update_columns`](../../core/math/dense/factor.loke#L180),
[`left_looking`](../../core/math/dense/factor.loke#L565), and
[`trailing_update`](../../core/math/dense/factor.loke#L631). The count is a
function of the element: drop the `$W` parameter and open `fast_product` with
`W :: 32/size_of(F);`. Each pair becomes one call under
`when (T == f64 || T == f32)`. *Verified*: compiles, same bits for both types.

### P3. The reductions index through the checked operator — fixed

[`dot`](../../core/math/dense/operations.loke#L208),
[`equal`](../../core/math/dense/operations.loke#L236),
[`approx_equal`](../../core/math/dense/operations.loke#L254),
[`norm_frobenius`](../../core/math/dense/operations.loke#L300),
[`view_finite`](../../core/math/dense/scalar.loke#L152),
[`scaled_norm_one`](../../core/math/dense/factor.loke#L233), and the scan at
the head of [`svd`](../../core/math/dense/svd.loke#L76) read `a[r, c]`, which is
`check_index`, two checked operations, and a slice bound for an index the loop
bounds already prove. The other kernels spell the unchecked read as
`conjugate_if(x[offset(r, c, a.row_stride, a.column_stride)], a.conjugated)`,
seven times across `dense.loke`, `view.loke`, and `operations.loke` and twice
in `svd.loke`. A private unchecked accessor would shorten those and give these
loops the same read. `dot` also tests a `first` flag per element; taking the first product
before the loops, as `trace` does, removes it. On `4096 x 4096`, `dot(a, a)`
takes 74 ms where `norm_one`, a raw loop with the same chain of additions,
takes 18 ms; how much of that the checks are I did not separate.

With the accessor, the finite scans at the end of
[`lu_in_place`](../../core/math/dense/factor.loke#L53) and
[`qr_in_place`](../../core/math/dense/qr.loke#L83) can be `view_finite`.

### P3. Two helpers that allocate filled storage, and results written two or three times — fixed

[`zeros_of`](../../core/math/dense/scalar.loke#L172) is
[`storage`](../../core/math/dense/dense.loke#L87) with `T(0)`, without its
`f32`/`f64` path, and [`qr`](../../core/math/dense/qr.loke#L252) writes
`zeros_of`'s two lines out again for `scales`. Keep `storage` and call it.

For `f32` and `f64`, `storage` makes the array zero-filled and then stores
`value` over it, so `zeros` writes its memory twice, and
[`from_view`](../../core/math/dense/dense.loke#L126), `multiply`, `add`,
`subtract`, and `scale` three times: zero, fill, result. Skipping the fill loop
in `storage` when the value's bits are zero, or a private form that leaves the
`make` alone for callers that write every element, removes a pass.
[`scale_into`](../../core/math/dense/operations.loke#L181) is likewise a
`copy_from` and then a `scale_by` where one loop storing `a[r, c]*s` gives the
same values.

### P3. `norm_infinity` walks rows of column-major storage — fixed

[`norm_infinity`](../../core/math/dense/operations.loke#L374) is
`largest_line_sum(a.transpose())`, which is short and right, and for a
`Matrix` 8.6 times slower than `norm_one` (152 ms against 18 ms at
`4096 x 4096`). Row sums accumulated a block of rows at a time in a small
stack array, sweeping columns, keep each sum's order and need no allocator.
Worth doing only if the norm matters to someone; the transpose trick is the
simpler code.

### P3. Shared real-number helpers live in the file of their first caller — fixed

`scalar.loke` is headed as the home of the arithmetic the algorithms share, but
[`hypot`](../../core/math/dense/qr.loke#L235) is in `qr.loke` and used by
`scalar.loke`, `eigen.loke`, and `svd.loke`;
[`larger_of`](../../core/math/dense/svd.loke#L397) is in `svd.loke` and used by
`scalar.loke` and `eigen.loke`; and `real_sign`, `sign_of`, and `from_f64` are
in [`factor.loke`](../../core/math/dense/factor.loke#L418) with callers in
`eigen.loke`. Move them. `larger_of(a, b)` is `math.max(b, a)`, ties and NaN
included ([`max`](../../core/math/math.loke#L196)), at the cost of an import.
[`conjugated_unless_real`](../../core/math/dense/view.loke#L95) guards an
invariant nothing reads: `conjugate_if` already ignores the flag for a real
`T`, so `adjoint` can store `!self.conjugated`.

### P3. The sign normalization is written twice — fixed

The tails of [`symmetric_eigen`](../../core/math/dense/eigen.loke#L116) and
[`svd`](../../core/math/dense/svd.loke#L98) are the same three steps:
`leading_unit`, `apply_unit`, and under `when (T != T.Real)` the store of the
exact modulus. A helper that does all three to one column and returns the unit
leaves `svd` one extra `apply_unit` for `U`, and the `Leading` record becomes
private to it. `golub_reinsch` also fills a view with the identity twice
([here](../../core/math/dense/svd.loke#L207)) and
[`Qr.q`](../../core/math/dense/qr.loke#L289) once more.

### P3. `reciprocal_condition` says one scratch vector and allocates two — fixed

[`inverse_norm_estimate`](../../core/math/dense/factor.loke#L345) allocates `x`
and `signs`; the doc comment of `reciprocal_condition` and the spec say "its
scratch vector". The block that refreshes `signs` and `x` and solves the
adjoint system is written twice, before the loop and at its end
([first](../../core/math/dense/factor.loke#L352),
[second](../../core/math/dense/factor.loke#L373)); a local procedure for it
would say that they are one step.

## Structure and cost

- The contract of one order per element is what makes most of the above safe:
  every rewrite proposed here moves loops and leaves each element's sequence of
  operations alone. Where a faster method would change rounding I have not
  proposed it: `norm_frobenius` and `column_rest` pay a division per element
  for the documented running scale (Blue's three-accumulator form has none and
  gives other bits), and a blocked WY QR or a `symv` with separate partial sums
  would reorder sums.
- Checked constructors and raw-pointer kernels with wrapping index arithmetic
  are the right split, and `offset` documents why. The findings on checked
  loops are the places that have not followed it yet.
- The scalar product kernel is already in the right order for column-major
  storage (`j`, `k`, `i`), and the blocked LU and Cholesky share one SIMD
  kernel through `subtract`. No `f32`/`f64` duplication exists beyond the
  `when` pairs; the algorithms are generic over `linalg.Scalar`, and the `when
  (T == T.Real)` helpers in `scalar.loke` keep the complex cases out of the
  algorithm text.
- The twelve `_whole`/`_borrowed` methods of `View_Mut` are a pair for each
  receiver mode with identical two-line bodies. They already share `sub_view`
  and `split`; I found no language form that takes both a `move` and an
  `inout` receiver, so they stay.
- `hypot` is the package's own because `math.hypot` is documented as not
  deterministic. That is the right call; it only sits in the wrong file.
- `Elementwise` as an enum switched inside the loop is fine: `-opt=speed`
  unswitches it, and two procedures would be longer.
- No bug turned up in the reading. `fast_path` ignores `conjugated`, which is
  correct because it only runs for real element types.
