# Review of `core/random`

Every proposal below was applied to a scratch copy of `core/` and run against
`tests/run/lib_random*.loke` through `-collection core=<copy>`; the output
matched the `.expected` files unless a finding says the values change.

## Findings

### P2. Three hand-written little-endian loops where `core:endian` has `load` and `store`; `fill` is 2.5 times faster by words — fixed

[`fill`](../../core/random/random.loke#L120) writes one byte per iteration of an
inner loop with two conditions, a shift, and a bounds-checked store.
[`secure_u64`](../../core/random/secure.loke#L35) and
[`entropy_words`](../../core/random/secure.loke#L46) each assemble words from
bytes with their own shift loops, the second with `i / 8` and `i % 8`.
[`endian.load` and `endian.store`](../../core/endian/api.loki) do exactly this,
with one bounds check per word, and `core/container/index_set.loke` already
imports the package.

```loke
fill :: proc(source: inout $G, destination: []mut u8) where Source(G) {
	rest := destination;
	for (rest.len() >= 8) {
		endian.store(rest, source.next_u64(), .Little);
		rest = rest[mut 8:];
	}
	if (rest.len() > 0) {
		last: [8]u8 = {};
		endian.store(last[mut :], source.next_u64(), .Little);
		foreach (&mut byte, i in rest.indexed()) { byte = last[i]; }
	}
}

// secure_u64
return endian.load(u64, bytes[:], .Little);

// entropy_words
foreach (i in 0 ..< 4) { words[i] = endian.load(u64, bytes[8*i:], .Little); }
```

The bytes are the same, at run time and for the compile-time `NOISE` constant
of `lib_random.loke`. Filling 16 MiB from a `Xoshiro256`, best of five: 91.6 ms
to 42.6 ms at `-opt=none`, and 7.2 ms to 2.9 ms at `-opt=speed`. The cost is
that `core:random` then imports `core:endian`, which imports `core:fmt`.

### P2. `choose` puts a warning in the caller's build when the element type has a copy hook — fixed

[`choose`](../../core/random/random.loke#L153) returns `values[...]` into an
`Option(T)`. For a `T` with a hand-written `hook(copy)`, every program that
calls it gets

```text
warning[L0507]: this variant construction clones part of `values`, which may allocate
   --> C:/code/loke/core/random/random.loke:153:9
  = note: write `.clone()` on it if the copy is intended
```

which the caller cannot act on. The copy is the documented result, so write it
as the note says: `return values[in_range(inout source, 0 ..< values.len())].clone();`.
The warning goes away and the result is unchanged, for plain and hooked element
types alike. `slice.min` and `slice.max` have the same line; see
[core-slice.md](core-slice.md).

### P3. `stirling_error` reaches `log(n!)` through a general `log_gamma` that is four ulps off; the exact factorial is shorter. Changes values. — fixed

[`log_gamma`](../../core/random/continuous.loke#L154) and its ten-term
[`LOG_GAMMA_SERIES`](../../core/random/continuous.loke#L173) have one caller,
[`stirling_error`](../../core/random/discrete.loke#L99), which passes `n + 1`
for an integral `n` from 1 to 15. So the `x == 1.0` case, the non-integer
handling, and the claim "for `x >= 1`" are never used, the helper sits in
`continuous.loke` although nothing continuous calls it, and the comment at
[discrete.loke:97](../../core/random/discrete.loke#L97) says "`log_gamma`
below" of a procedure in another file. For `n = 2` it makes five `repro.log`
calls where one would do.

`n!` is an integer below 2^53 for `n <= 15`, so its correctly rounded logarithm
is available directly:

```loke
if (n <= 15.0) {
	factorial := 1.0;
	foreach (i in 2 ..= int(n)) { factorial *= f64(i); }
	return repro.log(factorial) - (n + 0.5)*repro.log(n) + n - 0.5*LOG_TWO_PI;
}
```

That deletes 25 lines. It is a behavior change under
[Reproducibility](../standard-library.md#reproducibility): the present
`log_gamma` differs from `repro.log(n!)` by up to four ulps (`n = 2` gives
`0.6931471805599458`, and `log(2)` is `0.6931471805599453`; `n = 13` is off by
`7.1e-15`), so `poisson`'s exact test compares against a slightly different
mass and a candidate within that distance of the boundary would be decided the
other way. No recorded stream is likely to contain one, but the contract makes
it a `SEQUENCE_VERSION` change. Do it with the next change that increments the
version; until then, move `log_gamma` beside its caller and correct the comment.

### P3. `Weighted` keeps two arrays that `pick` always reads together — fixed

[`Weighted`](../../core/random/sampling.loke#L22) holds `keep` and `alias` as
separate dynamic arrays, and [`pick`](../../core/random/sampling.loke#L64)
reads `keep[column]` and, on a miss, `alias[column]`: two cache lines for a
table that does not fit in cache. One array of `Column :: struct { keep: f64,
alias: int }` puts both in one line, makes construction two allocations instead
of three, and shortens `from_weights` and `try_from_weights` by a line each.
Four million picks at `-opt=speed`, best of three, two runs: no difference at
1,000 weights; 96–144 ms to 88–99 ms at 1,000,000; 145–174 ms to 110–119 ms at
8,000,000. The picks are identical.

### P3. `build_alias` pops the heavy index and pushes it straight back — fixed

In the [pairing loop](../../core/random/sampling.loke#L109), `large += 1`
removes `heavy` from its list, and the `else` branch then does `large -= 1;
work[large] = heavy;`, storing the same index in the same slot. Pop it only
when it leaves:

```loke
small -= 1;
light := work[small];
heavy := work[large];
alias[light] = heavy;
keep[heavy] = (keep[heavy] + keep[light]) - 1.0;
if (keep[heavy] < 1.0) {
	large += 1;
	work[small] = heavy;
	small += 1;
}
```

Four lines fewer, and the same table.

### P3. `binomial` spells out four cases of one decision — fixed

[`binomial`](../../core/random/discrete.loke#L141) repeats the threshold test
and both sampler calls once for `probability` and once for its complement.
`1 - probability` is at most 0.5 exactly when `probability` is at least 0.5, so:

```loke
p := math.min(probability, 1.0 - probability);
count := binomial_inversion(inout source, trials, p) if f64(trials)*p <= 30.0
	else binomial_btpe(inout source, trials, p);
return count if probability <= 0.5 else trials - count;
```

Same draws and values. In [`binomial_btpe`](../../core/random/discrete.loke#L181),
`r := p` only renames the parameter, and `n*r*q` is computed at line 188 and
again as `nrq` at line 200; name the parameter `r`, or use `p`, and define `nrq`
before `p1`.

### P3. Both `split` methods carry the same four-draw loop — fixed

[`Xoshiro256.split`](../../core/random/xoshiro.loke#L102) and
[`Pcg64.split`](../../core/random/pcg.loke#L112) fill `words` identically. A
private generic beside `splitmix64_words` in `mix.loke` states once what the
spec says of both:

```loke
// Four draws, each through `mix64`: the words a `split` seeds its child from.
@(private)
split_words :: proc(source: inout $G) -> [4]u64 where Source(G) {
	words: [4]u64 = {};
	foreach (i in 0 ..< 4) { words[i] = mix64(source.next_u64()); }
	return words;
}
```

The methods become `return {split_words(inout self)};` and
`return pcg_from_words(split_words(inout self));`. In
[`pcg_from_words`](../../core/random/pcg.loke#L129), the three statements that
build `position` are one expression:
`(increment +% initial) *% u128(PCG_CHEAP_MULTIPLIER) +% increment`.

### P3. Four comments describe code that is elsewhere or give a reason that does not hold — fixed

- [ziggurat.loke:16](../../core/random/ziggurat.loke#L16) says the tables are
  literal "so the common path calls no `exp` or `log`". A constant evaluated
  at compile time calls none at run time either; I replaced the four literals
  with 25 lines that compute them and every test passed, bit for bit. The
  reason that does hold is compile time; see the first bullet under Structure
  and cost. State that one.
- The header of [xoshiro.loke](../../core/random/xoshiro.loke#L1) says the file
  holds "SplitMix64, which seeds it". `splitmix64_words` is in `mix.loke`.
- [`entropy_words`](../../core/random/secure.loke#L43) is described as "a
  seeded xoshiro256 state", but `Pcg64.from_entropy` takes the same words. The
  redraw of an all-zero result matters only to `Xoshiro256`; say so.
- [discrete.loke:97](../../core/random/discrete.loke#L97): "`log_gamma` below",
  as in the finding above.

### P3. Six loops write `for (; condition; )` where the package elsewhere writes `for (condition)` — fixed

[random.loke:90](../../core/random/random.loke#L90) and
[122](../../core/random/random.loke#L122),
[sampling.loke:109](../../core/random/sampling.loke#L109) and
[125](../../core/random/sampling.loke#L125),
[discrete.loke:161](../../core/random/discrete.loke#L161), and
[secure.loke:22](../../core/random/secure.loke#L22) use the three-clause header
with two clauses empty. [secure.loke:101](../../core/random/secure.loke#L101),
in the same file, and all of `core/slice` use the condition-only form that
`grammar.md` gives for this.

## Structure and cost

- **Literal ziggurat tables should stay, for a different reason than the
  comment gives.** Computing `NORMAL_X`, `NORMAL_F`, `EXPONENTIAL_X`, and
  `EXPONENTIAL_F` as constants from R and V removes 270 lines and the need for
  `lib_random_ziggurat.loke` to recompute them, and gives the same bits. But the
  evaluator then runs about 1,800 `core:math/repro` calls in every build that
  imports `core:random`, whether or not it draws a normal: a seven-line program
  went from 462 ms to 677 ms, best of seven. Not recommended.
- The `F` tables could be dropped by calling `repro.exp` for both strip heights
  in the wedge test. That trades 4 KiB of constants for two more correctly
  rounded `exp` calls on the 1% path, which is the slow one already. Not
  recommended.
- `from_weights` and `try_from_weights` repeat a body because `core:random` has
  no `allocation_failed`: writing the first as `slice.clone` is written over
  `try_clone` fails with `L0315`. The `make`/`try_make` pair is what
  `Priority_Queue.init` does too. `build_alias` and `weight_total` already hold
  everything that can be shared.
- `uniform` and `uniform_f32` are the same twelve lines at two widths. One
  generic body would need `math.is_finite` and `unit` chosen by `when`, since
  `core:math` has `is_finite` and `is_finite_f32` rather than one generic; the
  duplication is cheaper than that.
- The generators share what they can: `splitmix64_words` and `entropy_words`
  feed both, and `Pcg64` differs only in `pcg_from_words`. `standard_normal`
  and `standard_exponential` look alike but differ in sign handling, tail, and
  density, and merging them would put a branch in the common path.
- `in_range` is bounded by `Ordered(T)` where `Seed_Path.with` uses
  `Integral(T)`. A float range never reaches it: `0.0 ..< 1.0` is rejected at
  the call with `L0458`, so the bound is sufficient.
- `student_t` computes `repro.sqrt(d/2)*z / repro.sqrt(g)`, while its doc
  comment and the spec's table give `z * sqrt(d / 2 / g)`. The two round
  differently, and the spec makes the mapping part of the contract. The code's
  form overflows later for a tiny `g` and should stay; the documents should
  quote it.
- `api.loki` opens with the nine file headers concatenated in file-name order,
  so the package overview from `random.loke` is the fifth paragraph group.
  `core/container` reads the same way; this is the generator's behavior, not
  this package's.
- The Linux branch of `secure.loke` was read, not compiled: this review ran on
  Windows.
