# Review of `src/expand.odin`

## Confirmed specification gaps

### P2. Static `foreach` rejects a named compile-time range — fixed

`fold_checked_iterable` reaches the range fold only for a written `Expr_Range`. A constant `Range(int)` supplied by name falls through to the array and slice type check and reports `L0454`. Ranges are first-class values and qualify for static expansion when compile-time known. Evaluate checked range values to obtain their bounds and closed flag, then use the same integer expansion and limit for both forms. [Iterable and range folding](../../src/expand.odin#L287), [static `foreach` expansion](../design.md#static-foreach-expansion), [ranges](../design.md#ranges).

```loke
package main;

R :: 2 ..< 4;
main :: proc() {
    foreach ($i in R) { static_assert(i >= 2); }
}
```

The workspace compiler reports `L0454`. Substituting `2 ..< 4` for `R` compiles.

### P2. Static `foreach` reports a branch in discarded `when` source — fixed

The written-body traversal reports `break` and `continue` in both arms of `Stmt_When` before any element is bound or condition selected. This causes a diagnostic in source the `when` rule discards. Check branches in the selected copies and deduplicate by source location across copies. Retain the once-per-source check for direct branches and account for the existing empty-expansion test, which expects a diagnostic under `when (true)`. [Written-body traversal](../../src/expand.odin#L17), [`Stmt_When` handling](../../src/expand.odin#L234), [`when` statement](../design.md#when-statement), [empty iteration test](../../tests/err/static_foreach_when_branch.loke).

```loke
package main;

main :: proc() {
    foreach ($n in [1]int{7}) {
        when (false) { break; }
        static_assert(n == 7);
    }
}
```

The workspace compiler reports `L0455` on the discarded `break`. The same `when (false) { break; }` outside a static expansion compiles.

### P3. An empty static iterable bypasses destructuring validation — fixed

The header precheck validates names and static binding modes. Record shape is validated only when binding an actual element, so a statically typed empty `int` array accepts a two-binding header. `foreach` applies record arity and visibility rules to the element type. Validate the pattern shape against the folded iterable's element type once, then use that shape to project each value. The body still needs no check when the iterable is empty. [Header check](../../src/expand.odin#L89), [element binding](../../src/expand.odin#L128), [destructuring](../design.md#destructuring), [element bindings](../design.md#element-bindings).

```loke
package main;

main :: proc() {
    foreach ($a, $b in [0]int{}) {}
}
```

The workspace compiler accepts the header. Replacing `[0]int{}` with `[1]int{7}` produces `L0454` because `int` is not a record.

## Simplifications

- **P3 — Remove the second argument array for each generated call.** `union_dispatch_switch` allocates the arm's argument slice, then `clone_call_arguments` allocates a second slice in the semantic arena for the leading arguments and copies it into the first. The clone helper has one caller. Have it populate the destination prefix directly while preserving its handling of written captures. The existing per-arm clones still allow each overload to type and bind the same written arguments independently. [Arm argument construction](../../src/expand.odin#L664), [argument clone](../../src/ast_clone.odin#L124).
- **P3 — Track explicit switch labels by identifier.** `expand_variant_cases` does one linear label-to-index search per written selector, then scans the collected indices for every variant. It needs only membership in the set of preceding labels. A scratch set keyed by interned label can answer that directly using the union's identifier slice, skipping both scans and keeping declaration order. The ordinary switch checker still diagnoses invalid and repeated labels. [Coverage scan](../../src/expand.odin#L411), [label search](../../src/union.odin#L320), [ordinary case checking](../../src/switch.odin#L329).

## Structure and data choices

Per-element blocks and per-variant arm copies are needed because the same source can resolve to different types, bindings, and calls. Keeping the generated cases in declaration order supports deterministic checking. Lowering union expansion to ordinary checked switch arms keeps dispatch rules with the switch checker and leaves execution to the existing evaluator and emitter paths. The evaluator gives iterable folding an owned slice so reversal and indexing can reuse it without mutating constants. [Expansion blocks](../../src/expand.odin#L25), [dispatch construction](../../src/expand.odin#L637), [switch checking](../../src/switch.odin#L270), [evaluator dispatch](../../src/eval_stmt.odin#L716), [emitter dispatch](../../src/emit_llvm_stmt.odin#L783), [owned element slice](../../src/eval.odin#L92).

Verification used focused `lokec.exe -emit-ll` probes and inspection of the compiler and specification.
