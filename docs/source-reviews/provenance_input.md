# Review of `src/provenance_input.odin`

## Custom map equality can hide an escaping local pointer

The checker accepts the program below. The key type groups 2 and 3 into the same map entry, so the second store overwrites the first. Reading through 3 returns the address of `local` after its lifetime ends. Changing only the final lookup to 2 reports L0526. Both lookups must reject the escape. The existing map fixture uses this exact equality and hashing policy to demonstrate replacement. [Map semantics](../design.md#maps), [folded keys](../../tests/run/m6b_maps.loke#L463), [storage roots](../design.md#storage-roots-and-borrow-carriers).

```loke
package main;
Folded :: distinct u64;
impl Folded {
    hash :: proc(self, seed: uint) -> uint { return (u64(self) / 2).hash(seed); }
    same :: operator(==) proc(a, b: Folded) -> bool { return u64(a) / 2 == u64(b) / 2; }
}
pick :: proc(incoming: ^int) -> ^int {
    local := 42;
    values: map[Folded]^int = {};
    values[Folded(3)] = incoming;
    values[Folded(2)] = &local;
    return values[Folded(3)];
}
main :: proc() { n := 7; _ = pick(&n); }
```

`prov_map_entry_step` assigns slots by constant kind and raw value. This proves distinctness only when different constants must compare unequal under the key's resolved policy. Consult that policy before assigning slots and use an overlapping wildcard where user-defined equality can identify different constants. Keep precise slots for built-in equality, including distinct types that inherit it. Add the example to the rejection fixtures and keep the existing test for four independent integer keys. The shared helper also handles map literals and container methods. [Entry slots](../../src/provenance_input.odin#L407), [policy lookup](../../src/eval_containers.odin#L74), [literal](../../src/cfg_provenance.odin#L201), [methods](../../src/provenance_retention.odin#L614), [independence test](../../src/carrier_test.odin#L414).

## Simplification and boundaries

- The dynamic-array branch extracts the same constant index twice, once through `prov_index_step` and once to annotate the precision limit. Combine the two array cases, extract the index once, and use that result for both the singleton step and the budget check. Preserve the shift marker on dynamic elements, including unknown indices. [Array paths](../../src/provenance_input.odin#L365), [constant lookup](../../src/provenance_places.odin#L612).
- Map indexing allocates a one-step path and then immediately copies it into a two-step path. Allocate both steps together and fill the entry and value positions directly. For a nested path, concatenation still needs to preserve the operand's shared prefix. [Map path](../../src/provenance_input.odin#L378), [path extension](../../src/prov_paths.odin#L55).
- Keep separate keys for values and calls. A conversion changes the value representation while the call arguments remain the same. The expansion distinguishes repeated execution of deferred syntax. Interning before descending and fetching the destination entry again after recursion avoids retaining a pointer into a growing array. The tagged place base keeps direct storage distinct from an evaluated carrier. Keep loan creation and region facts in the consumers so replay can reuse the checked descriptions. [Keys](../../src/provenance_input.odin#L72), [interning](../../src/provenance_input.odin#L235), [place tests](../../src/provenance_normalization_test.odin#L487).

Reviewed the complete module at `02a8180b`. The workspace compiler's `-doc` entry point accepted the lookup through 3 and rejected the lookup through 2. The probe checked diagnostics only. Allocation and traversal costs follow from source inspection.
