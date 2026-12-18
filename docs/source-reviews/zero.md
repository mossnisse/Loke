# Review of `src/zero.odin`

## Bound the work of counting constants

The [size check](../../src/zero.odin#L155) compares against the evaluator budget only after [counting every field recursively](../../src/zero.odin#L118). Consider an empty record `R0` and a succession of records `Rn` with two fields of type `R(n-1)`. Counting `R20` visits 2,097,151 records for 21 distinct types. Saturating the sum prevents overflow but still evaluates the next recursive call. An outer [zero-length array](../../src/zero.odin#L125) even counts its element before returning 1, though [construction](../../src/zero.odin#L214) skips it.

Return 1 immediately for an empty array. Both [literal folding](../../src/check_composite.odin#L547) and the size check only ask whether the count exceeds `MAX_CONST_ELEMENTS`. Stop adding fields as soon as it does. For shared subtrees, cache counts by underlying type within the query if measurement warrants it. A [visited set](../../src/types.odin#L329) alone would undercount repeated fields. Reuse the count once per occurrence. Test the budget boundary, repeated subrecords and a zero-length array of an expensive element.

## Separate language rules from representation

The [comment on zero_const](../../src/zero.odin#L151) says the non-building mode checks existence. A [reference](../../src/zero.odin#L186) or a union without a designated zero can return a successful `.Nil` even though it [has no language zero](../design.md#types-with-no-zero-value). Document that the flag controls construction of the representation. Keep [type_has_zero](../../src/zero.odin#L7) as the language check, as [zero_is_nil](../../src/const_ops.odin#L1023) already does.

The [LLVM caller](../../src/emit_llvm_const.odin#L98) only needs a marker for aggregates. The [non-building record walk](../../src/zero.odin#L243) repeats the same shared-subtree work as the counter. Before returning a marker directly, check which callers depend on failure for an unsupported field or a cyclic type. Preserve those failures or memoize the query locally.

Keep the two [zero](../../src/zero.odin#L15) and [required-result](../../src/zero.odin#L77) predicates separate. Their visited sets suit a yes-or-no question, and their edges differ. A zero needs only the designated union payload, while a required result can occur in any variant. The [non-null check](../../src/zero.odin#L20) also unwraps the entire distinct chain at every step. Handling `.Distinct` first would avoid that repeated work.

The [zero-fill](../../tests/run/struct_literal_zero_fill_beside_no_zero.loke) and [uninitialized capacity](../../tests/run/uninitialized_capacity.loke) examples matched their expected output. The visit count follows from the recurrence. No timing measurements or new language defect are claimed.
