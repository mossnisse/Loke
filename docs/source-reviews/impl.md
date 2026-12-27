# Review of `src/impl.odin`

## Confirmed specification gaps

### P2. Alias tracking can hoist a lifecycle hook onto the wrong record — fixed

The hoister carries one mutable list of aliases into every later statement. It appends aliases inside a nested block and leaves them in the list after that block ends. A sibling block may validly reuse the same name for a different record, so a hook found there can be attached to the first record. Restore the alias list on exit from each lexical scope, including each switch case, and let selected `when` branches keep the surrounding scope's aliases. [Alias traversal](../../src/impl.odin#L626), [nested statement walk](../../src/impl.odin#L660), [hook declaration](../../src/impl.odin#L406), [lifecycle hooks](../design.md#lifecycle-hooks-and-resource-types).

```loke
package main;
main :: proc() {
    H :: struct { n: int }
    @(move_only) G :: struct { n: int }
    { Alias :: H; }
    {
        Alias :: G;
        impl Alias { close :: hook(drop) proc(self: inout G) {} }
    }
    h := H{1};
    g := G{2};
    assert(h.n + g.n == 3);
}
```

`lokec.exe -emit-ll` reports `L0747`, claiming `H` declares `hook(drop)`. Renaming only the first `Alias` makes the program compile. Only `G` owns the hook.

### P2. A type-qualified call does not consider a visible extension overload — fixed

The receiver-call path uses `member_candidates` to collect both inherent and local extension methods. Type-qualified lookup returns the first visible inherent member and never reaches the extension of the same name. The specification makes `v.m(x)` equivalent to `T.m(v, x)` and says both forms name the local extension. Share candidate collection for the two call forms while preserving single-member lookup for associated constants and ordinary selectors. [Candidate collection](../../src/impl.odin#L794), [type-qualified lookup](../../src/impl.odin#L907), [method call checker](../../src/check_calls.odin#L396), [methods and implementation blocks](../design.md#methods-and-implementation-blocks).

`vendor/vendor.loke`

```loke
package vendor;
@(public) Item :: struct {}
impl Item {
    @(public) tag :: proc(self, n: int) -> int { return n; }
}
```

`main.loke`

```loke
package main;
import "./vendor";
impl vendor.Item {
    tag :: proc(self, flag: bool) -> int { return 7; }
}
main :: proc() {
    item := vendor.Item{};
    assert(vendor.Item.tag(item, true) == 7);
}
```

`lokec.exe -emit-ll` reports `L0310` because `true` is checked against the inherent `int` parameter. Both `item.tag(true)` and `vendor.Item.tag(item, 7)` compile.

## Simplification and structure

- **P3. Allocate the publication list in scratch storage.** `declare_impl_members` allocates its temporary member list in the semantic arena. Both inherent and extension installation copy the IDs into a new owned slice, and nobody keeps the intermediate buffer. Use the temporary allocator for that list while keeping each declaration's symbol array in the semantic arena. [Staging list](../../src/impl.odin#L342), [declaration symbols](../../src/impl.odin#L458), [installation](../../src/impl.odin#L570), [inherent append](../../src/semantic.odin#L1051).
- **Measure queue rescans on large generated packages.** Triggered lookups scan all queued blocks and recheck unsettled subject syntax. Many member queries during a declaration pass can multiply that work. The queue is active only during declaration, and its order and conservative subject check ensure that a bound can find later blocks. If measurements show a cost, index the directly named subjects and retain the existing fallback for unresolved or compound syntax. [Queue use](../../src/impl.odin#L92), [on-demand scan](../../src/impl.odin#L112), [subject matching](../../src/check_types.odin#L368).
- **Keep declaration placement and visibility together.** The type's ordered member slice and each package's extension table enforce definition-site lookup and keep extensions from changing unrelated packages. The ordered slices also feed overload and diagnostic paths. Generic instantiation can reuse those tables through the existing helper calls without teaching ordinary lookup about generic candidate installation. The duplication between the receiver and type-qualified call paths is covered above. [Member tables](../../src/impl.odin#L556), [visibility predicate](../../src/impl.odin#L826), [generic installation](../../src/generic_impl.odin#L201), [compiler architecture](../compiler-architecture.md#checking-and-overload-resolution).

Verification used focused `lokec.exe -emit-ll` probes and accepted controls for both gaps, plus source inspection for the allocation and queue findings.
