# Review of `src/interface.odin`

## Confirmed specification gaps

### P2. A bare bound grants private overloads that never satisfied its slot — fixed

`bound_slot_candidates` resolves which flattened slot grants the name, then returns every same-name candidate from that slot's declaring package. The ordinary overload engine can select a private extension whose signature could never meet the slot. The grant should carry the selected method. Resolve the flattened slot's instantiated signature and use the same matcher that satisfaction and witnesses use. Apply the corresponding signature check in the composed `Callable` branch. [Bound grants](../../src/interface.odin#L1387), [slot selection](../../src/interface.odin#L1055), [overload lookup](../../src/impl.odin#L794), [interface bodies](../design.md#interface-bodies).

`widget/widget.loke`

```loke
package widget;
@(public) Item :: struct {}
```

`contract/contract.loke`

```loke
package contract;
import "../widget";
@(public) Readable :: interface($T: type) { slot read: proc(self) -> int; }
impl widget.Item {
    read_zero :: proc(self) -> int { return 7; }
    read_one :: proc(self, n: int) -> int { return n; }
    read :: proc {read_zero, read_one};
}
```

`main.loke`

```loke
package main;
import "./contract";
import "./widget";
read :: proc(x: $T) -> int where contract.Readable(T) { return x.read(41); }
main :: proc() { assert(read(widget.Item{}) == 41); }
```

`lokec.exe -emit-ll` accepts the call to the one-argument private overload. Removing the bound reports `L0363`, confirming that ordinary lookup cannot reach it. The bound grants the zero-argument `read` only.

### P2. Distinct compositions of one interface bypass slot name uniqueness — fixed

Declaration checking remembers visited interface symbols and maps each slot name to its declaring symbol. Two applications of that declaration with different arguments pass this check. Flattening then emits both slots, and dynamic lookup picks the first signature. Detect collisions once the composed arguments are bound, using normalized application identity to deduplicate the same slot along a diamond. Keep the early declaration check for collisions between different slot declarations. [Declaration checks](../../src/interface.odin#L150), [slot flattening](../../src/interface.odin#L1095), [dynamic lookup](../../src/erased.odin#L716), [interface bodies](../design.md#interface-bodies), [diamond control](../../tests/err/interface_slot_checks.loke#L3).

```loke
package main;
A :: interface($Self: type, $T: type) { slot read: proc(self, x: T) -> int; }
Both :: interface($Self: type) { A(Self, int); A(Self, bool); }
Item :: struct {}
impl Item {
    read_int :: proc(self, x: int) -> int { return x; }
    read_bool :: proc(self, x: bool) -> int { return 7; }
    read :: proc {read_int, read_bool};
}
static_assert(Both(Item));
main :: proc() {
    item := Item{};
    v := (dyn Both)(&item);
    assert(v.read(5) == 5);
}
```

`lokec.exe -emit-ll` accepts the composition and conversion. Replacing the last assertion with `assert(v.read(true) == 7);` reports `L0310`, saying `true` is not an `int`. Both slots have the same name and different signatures, so the composition should report a collision.

## Simplification and structure

- **P3 — Allocate slot candidates in scratch memory and reuse them for failure detail.** `slot_candidates` reserves a semantic-arena slice even if no member matches. Matching and associated-constant lookup consume the list immediately, and granted method lookup returns it through `member_candidates`, whose result is temporary by contract. Use the same allocation lifetime. On a failed match, the ordinary and callable diagnostic paths each collect the same candidates again to look for an effects-only mismatch. Reuse the list for that second comparison or retain the first shape match while finding an exact match. Keep the existing order and separate hidden-member diagnostic. [Collector](../../src/interface.odin#L869), [slot diagnostic](../../src/interface.odin#L823), [callable diagnostic](../../src/interface.odin#L1152), [member lookup contract](../../src/impl.odin#L791).
- **Keep the declaration, application, and use-site checks.** Declaration-time checking deals in syntax and cannot settle dependent signatures. Satisfaction checks each application using cloned syntax and the appropriate lookup package. The fixed-size satisfaction key avoids hashing or allocating argument lists for common type-only applications, and keeping only committed positive answers preserves diagnostics and speculative rollback. Slot matching belongs with this checker so dynamic witnesses, compile-time constraints, and generic grants agree. The backend can continue consuming resolved slot IDs. [Argument binding](../../src/interface.odin#L229), [satisfaction cache](../../src/interface.odin#L586), [requirement checking](../../src/interface.odin#L606), [witness construction](../../src/erased.odin#L639), [checking architecture](../compiler-architecture.md#checking-and-overload-resolution).

Verification used focused `lokec.exe -emit-ll` probes and source inspection. Reviewed against `a88166a4`.
