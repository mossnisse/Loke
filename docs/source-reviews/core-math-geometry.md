# Review of `core/math/geometry`

Timings below are from this machine at `-opt=speed`: `bench/geometry.loke -times` for the predicates, and a throwaway probe for the polygon procedures (a 1000-vertex star-shaped polygon, 1000 query points). Each proposed rewrite marked "tried" was applied to a copy of the package outside the repository; the six `tests/run/lib_geometry_*` programs gave their expected output against the copy and `bench/geometry.loke` printed the hashes of `bench/geometry.expected`.

## Findings

### P2. `winding_number` runs `orient2d` on every edge, and takes a remainder to find each edge's end

[`winding_number`](../../core/math/geometry/polygon.loke#L76) computes `orient2d(a, b, p)` before it looks at the edge's heights, because the boundary test needs the side. Sunday's test exists to skip that: an edge can hold `p` or cross its height only when `p.y` is between `a.y` and `b.y`, ends included, and for a typical polygon that is two edges of many. The loop also indexes `polygon[(i + 1) % n]`, an integer division per edge that costs about as much as the filter it sits beside.

Walk the edges with the previous vertex in hand and test the heights first. Tried; the probe went from 7.2 to 1.9 ns an edge with the same winding numbers:

```loke
if (n == 0) { return .some(0); }
a := polygon[n - 1];
foreach (b in polygon) {
	upward := at_most(a.y, p.y) && at_most(p.y, b.y);
	downward := at_most(b.y, p.y) && at_most(p.y, a.y);
	if (upward || downward) {
		side := orient2d(a, b, p);
		if (side == .Zero && Aabb2(T).from_corners(a, b).contains(p)) { return .none; }
		if (upward) {
			if (p.y < b.y && side == .Positive) { winding += 1; }
		} else if (p.y < a.y && side == .Negative) {
			winding -= 1;
		}
	}
	a = b;
}
```

Every decision is still a comparison of input coordinates or an exact `orient2d`, so the result is the same for every finite input. The edges are visited from the closing one, which changes nothing a sum or a first boundary hit can show. The same `% n` is in [`is_convex`](../../core/math/geometry/polygon.loke#L141) and in the inner loop of [`is_simple`](../../core/math/geometry/polygon.loke#L186), where the previous-vertex walk removes it too.

### P2. The segment-segment test has no bounds reject and computes all four orientations before it tests any

[`intersects_segment2_segment2`](../../core/math/geometry/intersects.loke#L166) runs four `orient2d` calls and then decides. The two segment-box tests beside it start with `intersects_box2_box2(segment.bounds(), box)`; this one does not, though disjoint bounds are an exact proof of no intersection and cost only comparisons. With the bounds tested first, the collinear special case disappears as well: four zero orientations with overlapping bounds is an intersection, so the tail is one expression. Tried:

```loke
if (!intersects_box2_box2(a.bounds(), b.bounds())) { return false; }
o1 := orient2d(a.a, a.b, b.a);
o2 := orient2d(a.a, a.b, b.b);
if (same_side(o1, o2)) { return false; }
return !same_side(orient2d(b.a, b.b, a.a), orient2d(b.a, b.b, a.b));
```

It is shorter than the present body, and `is_simple`, its quadratic caller, went from 24.4 to 8.6 ns a pair in the probe. A pair that does intersect pays for the bounds on top of the four orientations; I did not time that case. [`line_separates`](../../core/math/geometry/intersects.loke#L182) has the same shape and the same fix: take the first corner's side, return false when it is `.Zero`, and require each later corner to equal it with `&&`, so the first corner on the other side ends the test.

### P2. The exact paths zero-fill their expansion buffers, which is more than half of the exact `insphere`

Every buffer in [expansion.loke](../../core/math/geometry/expansion.loke) is declared `= {}`. [`insphere_exact`](../../core/math/geometry/expansion.loke#L326) clears the whole `Insphere_Storage`, 15,072 `f64`s, before it computes anything, and [`incircle_exact`](../../core/math/geometry/expansion.loke#L284) clears `minor`, `lifted`, `term`, `scratch`, and `partial` again on each of its four turns. No component is read before an operation has written it, since every read goes through a count an operation returned.

Declaring the buffers `= ---` (which needs `import "core:unsafe"` in this file) and nothing else changed `Insphere_Exact` from 4016 to 1808 ns, `Incircle_Exact` from 832 to 703 ns, and `Orient3d_Exact` from 326 to 303 ns, with every hash unchanged. If an unchecked declaration is not wanted in this package, hoisting `incircle_exact`'s buffers out of its loop and tightening the bounds gets part of it without one:

- `multiply`'s third buffer receives `scale(e, f[k])`, at most `2*e.len()` components, so `partial` needs 24 in `incircle_exact` and 192 in `Insphere_Storage`, not 96 and 1152. The comment on [`multiply`](../../core/math/geometry/expansion.loke#L135), "two scratch buffers as long as h", is what the callers followed.
- `other` holds the total before the last term is added: 288 and 4608, not 384 and 5760.

The comment on [`Insphere_Storage`](../../core/math/geometry/expansion.loke#L310) says "about 100 KB"; the record is 120,576 bytes, which is what the doc comment and the specification say. With the two bounds above it would be about 102 KB.

### P2. `cast_ball_wide` repeats `ball_gap`'s scaling and `cast_ball`'s quadratic

[`cast_ball_wide`](../../core/math/geometry/ray.loke#L268) opens with about fifteen lines that are [`ball_gap`](../../core/math/geometry/sphere.loke#L103) written out again: the offset in `f64`, halves when it overflows, the largest magnitude, `scale_steps`, and the scaling. They become

```loke
gap := ball_gap(widen(center), widen(origin), f64(radius), 0.0);
f, r, position_steps, halved := gap.offset, gap.reach, gap.steps, gap.halved;
```

Tried, with the tests passing. For finite operands the operations are the same in the same order. The one difference is an infinite radius, where `ball_gap` also halves the offset; the roots are then NaN either way and the cast is `.none` as before. `scaled_vector3` then has `ball_gap` as a natural second user, which today writes the three `scaled_by` calls inline.

The rest of the procedure, [lines 291 to 323](../../core/math/geometry/ray.loke#L291), is [`cast_ball`'s solve](../../core/math/geometry/ray.loke#L221) transliterated to `f64` with the roots scaled back, and the comment promises the two stay bit for bit alike. One generic procedure over the vector and scalar type can serve both: it returns the two roots, a miss, or "out of range", with the four range checks under a `checked` flag that the fast path passes as true and the wide path as false, and one shared tail clamps the roots to `[t_min, t_max]`. That removes about thirty lines and the need to keep two copies in step. I did not build this part; the fast path's timing would need `perf.ps1` before and after, since it adds a flag and a third result to an inlined procedure. `f.dot(f)` is written three times in `cast_ball` and twice in the wide form; a named local reads better whichever way this goes.

[`cast_sheared_wide`](../../core/math/geometry/ray.loke#L419) repeats the tail of [`cast_ray3_triangle3`](../../core/math/geometry/ray.loke#L481) in the same way (edge functions, signs, determinant, `t`), about twelve lines, and the same shape of sharing applies. It is the smaller case and `comments.md` records how sensitive that cast's inlining is, so it is worth doing only if the ball cast's version measures clean.

### P3. `Point`, `point`, and `point2` duplicate `linalg.Vector3(f64)` and `widen`

[`Point`](../../core/math/geometry/expansion.loke#L193) is three `f64`s named `x`, `y`, `z`. [`point` and `point2`](../../core/math/geometry/predicates.loke#L97) convert a vector to one, the 2D form with `z = 0`. [`widen`](../../core/math/geometry/sphere.loke#L78) already does exactly that into `linalg.Vector3(f64)` for the ball queries. Use `linalg.Vector3(f64)` in the exact determinants and `widen` in the four predicates, and the record and both converters go. `orient2d_f64` and `orient2d_exact` take six scalars where the other three predicates take points; with `widen` they can take three points like the rest.

### P3. Private helpers that restate `core:math` and `core:math/linalg`

- [`clamp_to`](../../core/math/geometry/box.loke#L33) is `math.clamp` without its assertion. Its callers are the boxes' `closest_point`, which has already asserted the box is not empty, and `closest_parameters`, which clamps to `[zero, one]`; the assertion holds in both, and the returned value is the same bits.
- [`magnitude`](../../core/math/geometry/predicates.loke#L30) is `math.abs` except that it leaves `-0.0` negative, which no sum of permanent terms or comparison with a bound can show.
- [`xy`](../../core/math/geometry/intersects.loke#L209) is `Vector3.xy()`. `yz` and `zx` have no `linalg` counterpart and stay.
- [`widen3`](../../core/math/geometry/sphere.loke#L83), [`narrow3`](../../core/math/geometry/sphere.loke#L90), and the three `W.from_components(f64(a2.x), f64(a2.y))` lines of [`cast_sheared_wide`](../../core/math/geometry/ray.loke#L407) are the vectors' conversion hook: `linalg.Vector3(f64)(v)`, `linalg.Vector3(T)(v)`, `W(a2)`. The 2D forms of `widen` and `narrow` change dimension and stay.
- `math.sqrt(self.offset.length_squared())` in [`Ball_Gap.gap` and `toward`](../../core/math/geometry/sphere.loke#L127) is `self.offset.length()`, and `(p - x).dot(p - x)` in [`closest_on_triangle`](../../core/math/geometry/simplex.loke#L75) is `p.distance_squared(x)`, which also names the value the second comparison recomputes.
- [`plus` and `minus`](../../core/math/geometry/frustum.loke#L66) add and subtract `[4]T` rows by hand. `linalg.Vector4(T).from_array(clip.row(r))` gives rows that add and subtract with operators, and `plane_of_row` can take the vector and read `row.xyz()` and `row.w`.
- [`convex_hull_allocated`](../../core/math/geometry/polygon.loke#L252) fills two arrays by appending each point; `slice.clone(points, allocator)` twice says it in two lines, and the file imports `core:slice` already.

### P3. `orient2d_f64`'s filter can have the shape of the other three

[`orient2d_f64`](../../core/math/geometry/predicates.loke#L54) follows Shewchuk's code: twelve lines that branch on the signs of the two products to return early or to form their sum without an absolute value. `orient3d_f64`, `incircle_f64`, and `insphere_f64` instead form the permanent with `magnitude` and compare once. The same form here is

```loke
det := left - right;
bound := ORIENT2D_BOUND*(magnitude(left) + magnitude(right));
if (det >= bound || -det >= bound) { return sign_of(det); }
return orient2d_exact(ax, ay, bx, by, cx, cy);
```

For finite products it returns what the branches return: when the products differ in sign or one is zero, `|det|` is the rounded sum of their magnitudes and the bound is `3.3e-16` of it, so the comparison passes and the sign is `det`'s; when they agree in sign it is the present computation. Tried: every predicate hash is unchanged and `Orient2d` measured 2.66 ns against 2.76. The one change is a NaN product, which now reaches `orient2d_exact` instead of returning `.Zero` at once; the documentation promises only a sign that is the same everywhere, so check what the exact path gives for a NaN before adopting this.

### P3. `incircle_exact` and `insphere_exact` are one loop written twice

[`incircle_exact`](../../core/math/geometry/expansion.loke#L277) and [`insphere_exact`](../../core/math/geometry/expansion.loke#L323) do the same thing for four and five points: for each point, the minor of the others, negated by parity, times the point's lift, added to a running total. They differ in the minor procedure, the parity, the `three` flag of `lift`, and the buffer sizes. They also pick "the other points" differently, a four-way `switch` in one and a `rest` loop in the other. One procedure taking the points and the buffers as slices covers both: `rest` as `insphere_exact` builds it, `xyz_minor` or `xy_minor` by `points.len()`, and negation when `i + points.len()` is odd, which is the parity both use.

Two smaller things in the shared body. The first turn is special-cased to copy `term` into `total`; starting `total` as the one-component expansion `{0.0}` makes every turn the same `sum`. And `multiply`'s parameters are `h, scratch, term` while both callers pass buffers named `term, scratch, partial`, so the caller's `term` is the callee's `h` and the callee's `term` is the caller's `partial`; one set of names would do.

### P3. `is_convex` walks the polygon twice to count what one pass counts

After its turn test, [`is_convex`](../../core/math/geometry/polygon.loke#L154) makes one pass to find the last nonzero `x` direction and a second to count changes from it. One pass that remembers the first and the last nonzero direction, counts changes between consecutive ones, and adds one when the last differs from the first gives the same cyclic count. Tried: the tests pass and a convex 1000-gon went from 13.1 to 11.7 ns a vertex; the saving is mostly the lines and the two `% n`.

### P3. `plane_of_row` and `transform_plane` normalize a plane with the same four lines

[`plane_of_row`](../../core/math/geometry/frustum.loke#L77) and the end of [`transform_plane`](../../core/math/geometry/transform.loke#L70) both take a normal and an offset, return `.none` unless the squared length `is_normal`, and divide both by the length. A private `unit_plane(normal, offset) -> Option(Plane(T))` states it once; `Plane.from_point_normal` and `from_points` keep `normalize`, since their offset is computed from the unit normal.

### P3. The `f32` box cast's body is written in both `cast_ray3_box3` procedures

[`cast_ray3_box3_inverse`](../../core/math/geometry/ray.loke#L171) and [`cast_ray3_box3`](../../core/math/geometry/ray.loke#L187) each test for an empty box, set `near` and `far`, call `slab_lanes`, and return `slab_hit`, differing only in the lanes of the inverse. `slab_lanes` has no other caller, so it can take `t_min` and `t_max`, do the empty test, and return `slab_hit(near, far)` itself; each `f32` branch is then one call and the `inout` pair goes.

## Structure and cost

- The package's main choices are sound and recorded in `comments.md`: named `Aabb2` and `Aabb3` rather than one type over a dimension, `at_most` because `Ordered` has no `<=`, the package's own error-free transforms rather than `core:math/repro`'s private ones, and recomputation in scaled `f64` only where `T` arithmetic left its range. I did not find a reason to reopen any of them.
- The 2D and 3D sharing is already where it pays: `closest_on_segment`, `closest_on_triangle`, `barycentric_of`, `closest_parameters`, `ball_reaches`, `ball_closest_point`, `ball_distance`, and `cast_ball` are each written once over the vector type. The two `impl` blocks in [box.loke](../../core/math/geometry/box.loke) are near copies, but each member is one to five lines over vector operators, so a shared helper would add a forwarding line for every line it saved. An `all_at_most(a, b)` overloaded on the two vectors would shorten `is_empty`, both `contains`, and the two box-box tests by about ten lines in total; I leave it out as too small.
- Nine of `intersects`'s twenty-three members only swap their arguments. The specification promises either order and the language has no symmetric overload, so four lines each is the price; nothing to change.
- The `zero: $T` parameter of the simplex helpers exists only to name the element type of `$V`. If `linalg`'s vectors declared their element type as a member, as `Scalar` requires `T.Real`, those parameters and the `like` parameter of `narrow` would go. That is a `linalg` change, noted here for its review.
- An exactly degenerate input with nonzero products, such as three collinear points on a diagonal, always takes the exact path: 76 ns for `orient2d` against 2.7, 324 against 5.8 for `orient3d`, and after the buffer fix about 700 and 1800 for `incircle` and `insphere`. Points on an axis-aligned line are decided by the filter, since a zero product is exact. `comments.md` records the choice to skip Shewchuk's intermediate stages. If grid data makes this matter, the cheapest addition that stays exact is his stage B for `orient2d` alone: when the four coordinate differences have zero rounding error, the determinant is two `two_product`s and one four-component sum of those differences. I did not build or measure it.
- `transform.loke`'s `smaller` and `larger` are not `math.min` and `math.max`: they differ on a tie of signed zeros and on a NaN product (an infinite matrix element times a zero bound), so replacing them would change bits. Keep them.
- `Aabb.from_points` re-tests emptiness for every point through `union`. A plain running `min` and `max` would be cheaper for a point cloud but treats a NaN coordinate differently (per axis rather than as an empty box), so it needs a decision about NaN points first, not a silent rewrite.
- `expansion.loke`'s per-step copies (`multiply` copies `h` to `scratch` before each sum, and the accumulation copies `total` to `other`) could alternate two buffers instead. A copy is a small fraction of the `two_sum`s it feeds and the path is cold, so this is worth doing only as part of merging the two lifted determinants.
- Not verified: the proposed shared solver for the ball and triangle casts was not built or timed; the `slab_lanes`, `unit_plane`, `Point`, and `linalg`-member substitutions were checked against the sources they would call but not compiled. The timings are single runs on one machine, best of several repetitions inside each program.
