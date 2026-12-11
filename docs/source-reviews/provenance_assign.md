# Review of `src/provenance_assign.odin`

## Destructuring models the wrong drop effects for discarded fields

The checker accepts the program below. The discarded temporary field runs `T.done` while the mutable borrow of `counter` is live. Conversely, when assigning from an existing record, the checker emits L0512 for discarding its field even though that field stays in the source record. [Destructuring](../design.md#destructuring), [global write effects](../design.md#global-write-effects).

```loke
package main;
counter: int;
@(fieldwise_copy) T :: struct { i: int }
impl T { done :: hook(drop) proc(self: inout) { counter = 2; } }
P :: struct { n: int, t: T }
main :: proc() {
    p := &mut counter;
    n, _ := P{1, T{}};
    p^ = n;
}
```

For the false rejection, use this body instead.

```loke
pair := P{1, T{}};
p := &mut counter;
n := 0;
n, _ = pair;
p^ = n;
```

Declaration handling skips the discarded binding. Assignment handling applies the overwritten-destination drop effect to the typed discard. The emitter has a single policy for both operations. It binds the retained fields, then drops discarded fields of a consumed record in reverse order. Reflect that policy once in the flow walk after publishing the retained bindings. Keep the effects of dropping a real assignment destination separate. The workspace compiler reproduced both outcomes with `-doc`. The control `n := 0; n, _ = P{1,T{}};` under the same live borrow correctly produced L0512. [Declaration walk](../../src/provenance_assign.odin#L8), [assignment effects](../../src/provenance_assign.odin#L292), [field copy effects](../../src/provenance_global_effects.odin#L569), [emitted drops](../../src/emit_llvm_stmt.odin#L330).

## Structure and cost

- Skip allocation in `prov_assign_redefines` for single-target assignments. It currently reserves an array before returning an empty slice. The caller checks only its length. [Single-target check](../../src/provenance_assign.odin#L393), [consumer](../../src/provenance_assign.odin#L224).
- Destination preparation collects every later destination's index expressions separately for each place in owned storage. With N such destinations and one subscript apiece, it stores N(N−1)/2 expression references in the graph arena. Both hold helpers only need the first later expression that may write. Compute that expression per destination with one reverse scan, then retain the current forward evaluation and hold-release order. Preserve the special treatment of setter preparations and the first writer's diagnostic span. This cost follows from the loops and has no timing measurement. [Preparation](../../src/provenance_assign.odin#L473), [suffix construction](../../src/provenance_assign.odin#L529), [hold consumers](../../src/provenance_places.odin#L529).
- Both destructuring paths compute the projected field index before `prov_destructure_field` computes it again. Pass the already selected field path to the content projection, keeping the handling of padding in one place. [Declaration projection](../../src/provenance_assign.odin#L24), [assignment projection](../../src/provenance_assign.odin#L247), [field helper](../../src/provenance_assign.odin#L171).
- Keep separate phases for preparing destinations and publishing their writes. Ordered slices indexed by destination fit the evaluation rule and permit the write loop to reuse captured carrier slots. The permutation check can make quadratically many structural place comparisons, but it handles repeated operands and excludes user operators and map indexing. Its complexity alone does not justify introducing a second place-identity representation. [Preparation and snapshots](../../src/provenance_assign.odin#L219), [permutation check](../../src/provenance_assign.odin#L647), [evaluation order](../design.md#evaluation-order).
