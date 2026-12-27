# Review of `src/iteration_yield.odin`

## Confirmed specification gaps

### P2. A generic instance can hide a conflicting associated type — fixed

Ordinary implementation blocks call `ensure_derived_members` after checking their declarations. Generic installation resolves and installs the members, but comparison with the derived type waits for a member lookup. A concrete instance can therefore have a conflicting `Item` without a diagnostic. Check written associated types once the instance's visible methods and groups have settled, using the implementation package's lookup rules. Keep on-demand synthesis for associated types that were omitted. [Associated-type comparison](../../src/iteration_yield.odin#L208), [ordinary impl validation](../../src/impl.odin#L763), [generic installation](../../src/generic_impl.odin#L230), [iteration protocol](../design.md#iteration-protocol).

```loke
package main;
Cursor :: struct($T: type) {}
impl Cursor($T) {
    Item :: bool;
    next :: proc(self: inout) -> Option(T) { return .none; }
}
main :: proc() { c := Cursor(int){}; _ = c; }
```

The workspace compiler emits IR. Adding `static_assert(Cursor(int).Item == bool);` reports `L0694` on `Item`. Instantiating the block should already report that disagreement.

### P3. A wrong-mode method can synthesize an associated type — fixed

`derive_member` verifies a receiver and an argument count, then reads the result to derive `Item`, `Iterator`, or `Mut_Iterator`. It omits the receiver mode that distinguishes `next` from an ordinary read method and checks neither the convention nor the result mode before publishing the association. Derive only from a method usable by that protocol. Reuse its signature predicate once the result and expected receiver mode are known. [Derivation](../../src/iteration_yield.odin#L191), [signature predicate](../../src/iterate.odin#L445), [iteration protocol](../design.md#iteration-protocol).

```loke
package main;
Cursor :: struct {}
impl Cursor {
    next :: proc(self) -> Option(int) { return .none; }
}
static_assert(Cursor.Item == int);
main :: proc() {}
```

The workspace compiler emits IR even though `next` lacks the required `inout` receiver. A read `iter(self: inout)` similarly synthesizes `Iterator` despite its unsupported receiver mode.

## Simplification and boundaries

- **P3 — Carry the selected `next` and its payload through protocol checking.** `protocol_next` looks up the same method to infer the yield, to recover the actual named item for record mode, and to validate the signature. Resolve it once and pass its payload into the existing yield comparison. For a record yield from a real method, preserve its actual type and validate the shape and lifecycle without interning a projected anonymous type that the caller discards. Synthesized adapters still need to construct projected types. [Yield lookup](../../src/iteration_yield.odin#L33), [item recovery](../../src/iteration_yield.odin#L129), [protocol caller](../../src/iteration_foreach.odin#L244), [adapter item projection](../../src/iterate.odin#L367).
- **P3 — Keep projected member lists in scratch memory.** `yield_item_type` stores its intermediate `Anon_Member` list in the semantic arena. The interner only reads it and stores its own field symbols, leaving that list unreachable even for successful projections. Use temporary storage for this list and preserve the lifetime of the actual yield descriptor that the checked loop or adapter keeps. [Projected members](../../src/iteration_yield.odin#L111), [interner](../../src/semantic.odin#L1608).
- **Keep the ordered yield tree and package-scoped derivation.** Record yields are recursive and the binder follows their fields in declaration order. An ordered slice shares that traversal with copyability checks without a separate index. The `(type, package, member)` key distinguishes extension visibility and prevents recursive member lookup from starting the same work again. The retry for unresolved signatures remains important when member resolution reenters the derivation. [Recursive yield](../../src/iteration_yield.odin#L48), [copyability walk](../../src/iteration_yield.odin#L159), [derivation guard](../../src/iteration_yield.odin#L185), [element bindings](../design.md#element-bindings).

Verification used focused `lokec.exe -emit-ll` probes and source inspection. The workspace revision at review was `a88166a4`.
