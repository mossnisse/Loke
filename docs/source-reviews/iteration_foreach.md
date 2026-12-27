# Review of `src/iteration_foreach.odin`

Reviewed at `a88166a4`.

## Confirmed specification gap

### P2. A moved mutable view can be traversed with `&mut` — fixed

The runtime checker sends mutable patterns to place or protocol checking without checking whether the iterable is a `move(...)` expression. The slice path checks only the type's `mut` capability, so a moved mutable slice passes. The specification explicitly forbids combining `&mut` and `move(...)` in a `foreach` header. Validate the resolved source before choosing built-in or protocol traversal, preserving direct traversal of a mutable view and read traversal of a moved source. Recognize adapters through their resolved symbols so user methods retain ordinary call semantics. [Header dispatch](../../src/iteration_foreach.odin#L18), [mutable slice check](../../src/iteration_foreach.odin#L133), [adapter peeling](../../src/iteration_adapters.odin#L8), [Traversal modes](../design.md#traversal-modes).

```loke
package main;
main :: proc() {
    a := [1]int{7};
    view := a[mut :];
    foreach (&mut n in move(view)) { n += 1; }
    assert(a[0] == 8);
}
```

The workspace compiler emits LLVM IR. Replacing `move(view)` with `view` also emits IR, as does a read loop `foreach (n in move(view)) { assert(n == 7); }`. A mutable loop over a moved dynamic array reports `L0359` because its source must be assignable. That control shows why checking assignability alone misses mutable views.

## Simplifications and data choices

- **P3 — Remove the per-leaf mutable-pattern scan.** `bind_pattern_leaf` asks `foreach_is_place_loop` to search the entire header whenever the leaf binds a lent part. A wide borrowed record can therefore make header traversal quadratic. Each leaf already receives its own `Yield_Desc`. Owned leaves have `.Owned`, including adapter counters, and a projected record is owned as a step value. The final `!foreach_is_place_loop(s) && !s.borrows` clause adds no case to those two rules for a checked value loop. Use the leaf and projection facts directly, keeping whole-pattern detection for traversal selection. [Current ownership test](../../src/iteration_foreach.odin#L413), [built-in yields](../../src/iteration_foreach.odin#L277), [owned yield definition](../../src/iteration_yield.odin#L147), [Element bindings](../design.md#element-bindings).
- **P3 — Resolve `next` once in `protocol_next`.** Yield inference resolves the member, the record item path resolves it again for the actual payload type, and signature verification repeats the lookup. Pass the selected symbol or its payload type to the inference helpers. Preserve the existing fallback descriptor for a malformed signature and the diagnostic note for an excluded member. This keeps overload filtering and diagnostic selection on one member identity. [Protocol validation](../../src/iteration_foreach.odin#L244), [yield inference](../../src/iteration_yield.odin#L33), [item type](../../src/iteration_yield.odin#L124), [member lookup](../../src/iterate.odin#L469).
- **Keep the direct traversal and shared recursive binder.** The direct built-in path selects a lowered loop without constructing an iterator. The protocol path records the checked calls for arbitrary user traversal. Both use the ordered binding and field slices to enforce declaration order and handle nested projections in one walk. Yield descriptors retain per-field ownership for map entries and indexed records. A separate name index would add storage without changing these positional checks. The checker validates visibility and packed-field rules, while LLVM consumes the same projection helpers to materialize or address the bound field. [Built-in selection](../../src/iteration_foreach.odin#L41), [pattern binding](../../src/iteration_foreach.odin#L304), [LLVM projection](../../src/emit_llvm_iteration.odin#L164), [direct-lowering regression](../../tests/ll/foreach_indexed.loke#L3), [compiler architecture](../compiler-architecture.md#checking-and-overload-resolution).

Verification used focused `lokec.exe -emit-ll` probes and source inspection.
