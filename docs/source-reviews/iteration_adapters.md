# Review of `src/iteration_adapters.odin`

Reviewed at `a88166a4`. Verification used focused `lokec.exe -emit-ll` probes and source inspection.

## Confirmed specification gaps

### P2. Repeating an adapter in a direct loop can clone its source — fixed

`peel_resolved_adapter` returns before marking any calls when it sees two reversals or two indexings. The loop then builds ordinary adapter values, including the copies that storing those values requires. The specification exempts `foreach` written directly over a copy-holding adapter. Handle reversal parity for chains whose forward and backward walk can both be recovered, while preserving the original traversal and capability checks. Repeated indexing still needs one element wrapper per written index. A fallback for such chains needs to preserve the direct loop's no-copy rule. [Peeling](../../src/iteration_adapters.odin#L8), [copy reporting](../../src/copy_sites.odin#L828), [adapter construction](../../src/emit_llvm_iteration.odin#L889), [Iteration adapters](../design.md#iteration-adapters).

```loke
package main;
import "core:sync";

copies: sync.Atomic(int);
View :: struct { values: []mut int }
Cursor :: struct {}
impl View {
    Element :: int;
    Iterator :: Cursor;
    Mut_Iterator :: Cursor;
    iter :: proc(self: ^) -> Cursor { return Cursor{}; }
    iter_reverse :: proc(self: ^) -> Cursor { return Cursor{}; }
    iter_mut :: proc(self: ^) -> Cursor { return Cursor{}; }
    iter_mut_reverse :: proc(self: ^) -> Cursor { return Cursor{}; }
    copy_view :: hook(copy) proc(self, allocator: Allocator) -> Result(View, Allocator_Error) {
        copies.add(1);
        return .ok(View{self.values});
    }
    finish :: hook(drop) proc(self: inout View) {}
}
impl Cursor {
    next :: proc(self: inout Cursor) -> Option(^mut int) { return .none; }
}
main :: proc() {
    storage := [1]int{7};
    source := View{storage[mut :]};
    foreach (value in source.reversed().reversed()) { _ = value; }
    assert(copies.load() == 0);
}
```

The probe reports two `L0507` warnings and emits the source and adapter clone calls, even though no element is yielded. A single `source.reversed()` compiles without either warning or clone call.

### P2. A wrapper iterator offers a copying `iter` for a move-only cursor — fixed

`new_wrapping_iterator` always adds a borrowed `.Iterator_Copy` member. The wrapper owns the cursor, so a move-only cursor makes the wrapper move-only too. Calling the generated member still type-checks and reaches LLVM's fallback abort for a supposedly unreachable copy. Contribute the self-iteration members only when the wrapper can be copied. Keep `next` available because the outer adapter can traverse the cursor it just acquired without copying it. The same constructor serves `copied()` and `indexed()`. [Wrapper members](../../src/iteration_adapters.odin#L148), [copy lowering](../../src/emit_llvm_iteration.odin#L909), [fallback abort](../../src/emit_llvm_runtime.odin#L465), [lifecycle rules](../design.md#lifecycle-hooks-and-resource-types).

```loke
package main;

drops: int;
Sequence :: struct {}
@(move_only) Cursor :: struct { payload: int }
impl Sequence {
    Element :: int;
    Iterator :: Cursor;
    iter :: proc(self) -> Cursor { return Cursor{7}; }
}
impl Cursor {
    next :: proc(self: inout Cursor) -> Option(int) { return .none; }
    release :: hook(drop) proc(self: inout Cursor) { drops += self.payload; }
}
main :: proc() {
    seq := Sequence{};
    cursor := seq.indexed().iter();
    _ = cursor.iter();
    assert(drops == 0);
}
```

The compiler emits LLVM IR. The synthesized `Indexed_Iterator.Cursor.iter` calls `loke_rt_v1_abort` and returns `undef`. The unsupported copy should be rejected during checking.

## Simplification and boundaries

- **Skip reverse member lookup for `indexed()`.** The synthesis path resolves and validates `iter_reverse` for every adapter, although only `reversed()` and `copied()` use the result. Skip that lookup for `indexed()`, whose type is explicitly forward-only. [Direction selection](../../src/iteration_adapters.odin#L76), [Iteration adapters](../design.md#iteration-adapters).
- **Resolve the source's mutable protocol once during synthesis.** `mutable_adapter_walk` and the subsequent `is_mutable_view` both resolve `Element`, `Mut_Iterator`, and `iter_mut` for `indexed()` and `reversed()`. Carry the already resolved source capability into the walk selection and storage decision. Keep structural mutable-view classification separate from the optional usable `next` and reverse operation because a failed walk must still borrow the view. [Storage decision](../../src/iteration_adapters.odin#L95), [mutable walk selection](../../src/iteration_adapters.odin#L184), [protocol resolution](../../src/iteration_mutable.odin#L94).
- **Keep the package-keyed cache and separate traversal descriptors.** Lookup can see package-specific protocol extensions, so keying by source, adapter kind, and package preserves the selected members and avoids rebuilding records. Reversal reuses the source iterator, while numbering needs a counter and copying needs the wrapper's yield transformation. The two wrapper builders already share the record construction. The checker settles representation and members here, and lowering consumes those decisions. [Cache](../../src/iteration_adapters.odin#L59), [wrapper layout](../../src/iteration_adapters.odin#L133), [mutable wrapper](../../src/iteration_adapters.odin#L199), [lowering](../../src/emit_llvm_iteration.odin#L884).
