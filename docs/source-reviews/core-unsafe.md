# Review of `core/unsafe`

Covers `unsafe.loke` at `a5426098`. Every declaration is `@(intrinsic)`: the file is eleven signatures and their documentation, and the compiler types each call itself. There is nothing to simplify or speed up, and one small gap in the documentation.

## Findings

### P3. The allocator default is written `{}` and never explained

[`free`](../../core/unsafe/unsafe.loke#L77), [`new`](../../core/unsafe/unsafe.loke#L86) and [`try_new`](../../core/unsafe/unsafe.loke#L93) declare `allocator: Allocator = {}`. That the zero `Allocator` selects the default provider is stated only in `core:mem`'s documentation of the type. A reader of this package's `api.loki` sees an empty literal, while [design.md](../design.md#the-unsafe-package) writes the same default as `mem.default_allocator()`, and `core:mem` and `core:container` spell it that way in their own signatures. The three doc comments do not mention the parameter beyond `free`'s "the allocator is the one that created it".

Add the clause `core:mem` uses, "the default provider unless written", to `new` and `free`. Changing the written default to `mem.default_allocator()` would match the other packages but needs an import here and a check of what the compiler compares the declaration against, so the sentence is the cheaper fix.

## Structure and cost

- The documentation agrees with design.md's ["The `unsafe` package"](../design.md#the-unsafe-package), ["`unsafe.transmute`"](../design.md#unsafetransmute), ["Uninitialized capacity"](../design.md#uninitialized-capacity) and ["unsafe.raw_data procedure"](../design.md#unsaferaw_data-procedure) on every point compared: the operations that are syntax, the null panics, the operand forms of `raw_data`, the places `take` and `write` accept, and what `transmute` checks. A probe confirmed `raw_data` on a `string`, a `string_view`, a `cstring_view` and a pointer to a fixed array, and `free` on a `^mut T`.
- The header's note that a written signature shows "the common case, for readers" is the right way to present built-ins whose real typing is wider (`raw_data`, `free`, `take` and `write` on an `Uninit(T)`), and each doc comment lists the other forms.
- design.md's conversion table gives `unsafe.raw_data(src.bytes())` for a `string`, while this package documents, and the compiler accepts, `raw_data(string)` directly. The longer spelling is not wrong; the table could use the shorter one. This is a remark on design.md, not on this package.
- All three citations in the header resolve (`check-citations.ps1` passes).
