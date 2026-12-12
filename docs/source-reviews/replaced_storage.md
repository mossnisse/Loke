# Review of `src/replaced_storage.odin`

## Equal map keys can hide a write into released storage

The checker accepts this assignment. The key's equality and hash group 2 and 3 together, so both lookups find the only entry. The compiler prepares the address of element zero before either write. The first write replaces the array and drops its old allocation. The second writes through the address into that allocation. Changing only the second key to `Folded(2)` produces L0512. Both forms must be rejected. [Map semantics](../design.md#maps), [evaluation order](../design.md#evaluation-order), [address preparation](../../src/emit_llvm_stmt.odin#L434), [replacement and drop](../../src/emit_llvm_stmt.odin#L503).

```loke
package main;
Folded :: distinct u64;
impl Folded {
    hash :: proc(self, seed: uint) -> uint { return (u64(self) / 2).hash(seed); }
    same :: operator(==) proc(a, b: Folded) -> bool { return u64(a) / 2 == u64(b) / 2; }
}
Row :: struct { data: [dynamic]int }
main :: proc() {
    m := map[Folded]Row{Folded(2) = Row{[dynamic]int{1}}};
    m[Folded(2)].data, m[Folded(3)].data[0] = [dynamic]int{}, 7;
}
```

[`places_may_overlap`](../../src/replaced_storage.odin#L136) treats a built-in indexing operation as sufficient reason to [compare the constant values](../../src/const_ops.odin#L515). The map lookup itself is built in, but its key comparison can run user code. Before ruling out overlap on a constant mismatch, check the map key type with [`comparison_runs_own_equality`](../../src/operators.odin#L1275), as [`prov_map_entry_step`](../../src/provenance_input.odin#L397) already does. Share the test for the equality policy. Keep the provenance graph's slot budget out of this check. Add the example to the [rejection cases](../../tests/err/assign_replaced_destination.loke#L24) and keep a positive case with two populated entries keyed by ordinary integers.

## Structure and cost

- [The pair loop](../../src/replaced_storage.odin#L8) walks each later destination's owner chain once per earlier destination. For N plain locals it still visits N(N−1)/2 pairs, each ending at the first [owner lookup](../../src/replaced_storage.odin#L38). Find the first separately owned step once per later destination and skip the earlier destinations if there is none. The same helper can implement [`in_owned_storage`](../../src/replaced_storage.odin#L55). Carry the pointer boundary with that first step so a pointer's target can be compared before stopping. Keep earlier destinations in source order for the first diagnostic. This needs no extra index or allocation.
- The [map insertion test](../../src/replaced_storage.odin#L32) repeats the emitter's [`inserting_map_index`](../../src/emit_llvm_stmt.odin#L597). Move the latter to the checked syntax helpers and use it in both places. Both need to know whether the write can move all entries or addresses an existing element.
- Keep the distinction between *possible* overlap here and [proven identity](../../src/provenance_assign.odin#L761) for a swap. Two unknown indices might coincide, yet cannot establish identity. Keep the [provenance checks](../../src/provenance_assign.odin#L544) for writes through a separate carrier. A comparison of the written paths alone cannot tell that `p^` names `d` in the [pointer case](../../tests/err/assign_replaced_destination.loke#L46).

## Verification

Reviewed the complete file in the working tree based on `d4668d7d`. A fresh Windows compiler build accepted the example with `-doc`, diagnosed the same-key control with L0512, and accepted distinct populated `u64` keys. Mixed explicit and implicit box dereferences produced L0512. The probes checked diagnostics only. The write order and cost observations follow from source inspection.
