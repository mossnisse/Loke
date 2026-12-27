# Review of `src/erased.odin`

Reviewed dynamic interface and callable views, witness construction, variadic erasure, and dynamic slot calls. [Compiler source](../../src/erased.odin)

## Findings

1. **P2 — Dynamic slot calls accept an existing place for a `move` parameter without an explicit transfer — fixed.** `check_dyn_slot_call` binds arguments and records dispatch without calling `require_argument_ownership`. The shared `bind_written_argument` checks materialization and `inout` markers. Ordinary method calls separately check ownership before accepting an existing place. The missing check matters for managed values because a `move` callee takes ownership. Reuse `require_argument_ownership` after binding the slot's forwarding member. Preserve acceptance of an owned temporary and `move(place)`. [Slot checker](../../src/erased.odin#L898), [shared argument checks](../../src/check_calls.odin#L621), [ownership check](../../src/ownership_forms.odin#L295), [parameter semantics](../design.md#parameter-semantics-and-abi-lowering), [dynamic slot signature rules](../design.md#borrowed-dynamic-interface-values).
2. **P3 — Explicit erasure silently discards argument names and passing markers — fixed.** `check_dyn_conversion` checks only argument count, then reads the value. `(dyn View)(ptr = p)`, `(dyn View)(..p)`, and `(dyn View)(inout p)` all compile when `p` points to a qualifying value. They are treated identically to `(dyn View)(p)`. Use the shared `has_one_plain_argument` predicate at the conversion entry point. This also covers explicit callable conversion, which uses the same entry point. [Erasure checker](../../src/erased.odin#L792), [ordinary conversion checker](../../src/check_calls.odin#L1008), [argument predicate](../../src/check_builtin.odin#L240), [conversion specification](../design.md#type-conversion), [explicit erasure specification](../design.md#borrowed-dynamic-interface-values).
3. **P3 — Dynamic slot binding duplicates ordinary named-argument ordering and retains extra metadata.** `bind_dyn_slot_arguments` builds an order vector and saves a semantic-arena copy whenever any argument is named. Ordinary binding copies it only when written order differs from slot order. Use the same `keep_evaluation_order` rule and share the named-argument lookup and validation. Retain the slot-specific arity diagnostic and receiver handling. [Slot binder](../../src/erased.odin#L925), [ordinary binder](../../src/check_calls.odin#L821), [evaluation order](../design.md#evaluation-order).

## Structure and data

- Witness creation and interning are needed to reuse the coherent implementation for each interface, concrete type, and normalized application. Keep the ordered witness slot slices because the same indices drive selection and LLVM dispatch. The current linear slot-name scan is straightforward for short interface lists. [Witness creation](../../src/erased.odin#L609), [slot lookup](../../src/erased.odin#L716), [witness emission](../../src/emit_llvm_erased.odin#L84).
- Keep interface compatibility, witness construction, and forwarding-member synthesis together. They share flattened slot order and capability rules. The general call checker is the better home for shared argument-order and ownership rules, which the slot checker can invoke after resolving its receiver and member. Callable forwarding and the procedure adapter need separate signatures because the adapter's receiver is the raw data word and the source-level member carries call effects. [Forwarding members and adapters](../../src/erased.odin#L260).

## Verification

The local `lokec.exe -emit-ll` accepted the dynamic slot case below. Replacing `view.take(x)` with `item.take(x)` produced L0392 with a note requiring `move(...)`. The compiler also accepted the dynamic call with `move(x)`.

```loke
package main;

Take :: interface($Self: type) {
    slot take: proc(self, x: move int);
}

Item :: struct {}
impl Item {
    take :: proc(self, x: move int) {}
}

main :: proc() {
    item := Item{};
    x := 1;
    view := (dyn Take)(&item);
    view.take(x);
}
```

With `View :: interface($Self: type) {}` and `p := &item`, all three marked erasure arguments in finding 2 emitted LLVM IR. The equivalent `(^Item)(...)` conversions failed with L0410. These were targeted compiler checks using the existing local executable.
