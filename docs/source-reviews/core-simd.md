# Review of `core/simd`

Covers `simd.loke` at `a5426098`. The code is nine one-line procedures over two intrinsics and a transmute, and none of it needs to change. The findings are about its comments, which are the public interface.

## Findings

### P2. The reductions' documentation says "signed" where every integer panics

The [doc comment](../../core/simd/simd.loke#L84) on `reduce_add` says "a signed integer sum and product fold left to right too, through the checked scalar operator, so they panic where that loop over the lanes would". Unsigned lanes panic as well: `simd.reduce_add(simd.from_array([4]u8{200, 2, 3, 100}))` stops with "unsigned integer overflow". The spec's [`core:simd`](../standard-library.md#coresimd) says "an integer sum and product", and [comments.md](../comments.md#simd-lanes-follow-the-scalar-rule) records that there is no exemption for unsigned lanes. A reader of `api.loki` or of hover is told the opposite about byte-lane sums. Drop the word.

The note under it, `// Quoted from design.md "SIMD vectors"`, names the wrong document. That section of design.md has no rule for reductions; the text is standard-library.md's.

### P3. Five of the nine procedures are undocumented

A doc comment documents the one item below it ([Doc comments](../design.md#doc-comments)), and this file writes one block for each group. So [`to_array`](../../core/simd/simd.loke#L52), [`all`](../../core/simd/simd.loke#L80), and [`reduce_mul`, `reduce_min` and `reduce_max`](../../core/simd/simd.loke#L102) are bare in `api.loki` and in hover, and `reduce_add` carries the rules for NaN in a minimum. Give each its own line in the "As `x`" style the other packages use, and split the reduction paragraph: the ordered fold and the starting values on `reduce_add` and `reduce_mul`, the NaN and equal-lane rules on `reduce_min` and `reduce_max`.

### P3. Three maintainer comments quote the spec, and the quotes have drifted

Above [`from_array`](../../core/simd/simd.loke#L45), [`select`](../../core/simd/simd.loke#L63) and [`any`](../../core/simd/simd.loke#L73) a `//` comment repeats a sentence of standard-library.md in quotation marks, directly under a doc comment that already says the same. The spec has since been reworded ("which is what a lane mask is for" against the quoted "— what a lane mask is for"), so they are no longer quotations, and `check-citations.ps1` does not see them because they name no heading. Delete the three and cite `standard-library.md "`core:simd`"` once in the header comment, beside design.md "SIMD vectors". The one sentence worth keeping is the reason under `any`: a comparison yields a mask so that the reduction is written, not assumed.

## Structure and cost

- One private `Fold` enum and one `simd_reduce` intrinsic for six folds, with each public procedure naming its member, is the smallest shape that keeps the fold a constant. The header comment explains why no `$` parameter is needed. Keep it.
- `from_array` and `to_array` as `unsafe.transmute` is a recorded decision ([comments.md](../comments.md#simd-lanes-follow-the-scalar-rule)); the import of `core:unsafe` exists for those two lines.
- No procedure here is worth merging or removing: each is the only spelling of what it does.
