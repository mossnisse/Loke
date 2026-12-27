# Review of `src/extended_temporaries.odin`

## Findings

### P2. Borrowing an element through a temporary slice loses the owner — fixed

The address expression enters `mark_borrowed_temporary`, which walks from the element to the slice and stops. It never follows the slice into the temporary dynamic array. The specification allows `&`, element projections, and slicing on one extending path, so the owner should live until the block ends. The same issue occurs with `&(([]int)([dynamic]int{7}))[0]`, where the path stops at the explicit view conversion. Use the existing slice and conversion rules when walking a borrow through a projection. Keep those rules separate from the storage relationships that callers of `part_of` need. [Address handling](../../src/extended_temporaries.odin#L65), [projection walk](../../src/extended_temporaries.odin#L106), [lifetime rule](../design.md#temporaries-and-procedure-boundaries).

```loke
package main;

main :: proc() {
    p := &([dynamic]int{7}[:])[0];
    assert(p^ == 7);
}
```

The workspace compiler reports `L0513` when `p` is used. Both `p := &[dynamic]int{7}[0]` and `s := ([dynamic]int{7}[:])[:]` pass with a subsequent read. Those controls cover the existing projection-only and slice-only paths.

### P3. Dynamic interface conversion has competing lifetime rules

`(dyn View)(&Item{7})` fails with `L0513` when a local uses the view in the next statement. `explicit_view_operand` handles `Call_Conversion`, which covers explicit callable conversion, while pointer-based erasure uses `Call_Dyn_Conversion`. The dynamic-interface section limits a temporary's view to the complete expression, while the general temporary section lists a written `dyn` conversion among extending paths. Clarify whether the dynamic-interface case is an exception before changing the walk. [Conversion operand](../../src/extended_temporaries.odin#L84), [dynamic interface conversion](../../src/erased.odin#L847), [interface view lifetimes](../design.md#borrowed-dynamic-interface-values), [extending paths](../design.md#temporaries-and-procedure-boundaries).

### P3. The explicit view helper can walk identity conversions iteratively

The tail call only advances through identity conversions until it reaches the first operand marked by the checker. A loop can bind the operand, return on a view marker, and continue for equal types. This keeps the same linear work and avoids consuming stack per identity wrapper. Preserve its existing result for provenance, which walks the first marked operand itself. [Identity conversion walk](../../src/extended_temporaries.odin#L83), [provenance caller](../../src/provenance_call_walk.odin#L418).

## Structure and algorithms

The declaration and assignment branches need different eligibility checks. Both already delegate to a single value walk, and the recursive path through inline lowering preserves the lifetime of the enclosing statement. Per-node `extended` flags are proportionate to a linear path, since provenance and LLVM may materialize different nodes and need direct access to the decision. `part_of` and `whole_of` also serve independent storage queries, so reusing them as the complete lifetime walk would make those queries follow view borrows. No additional collection or generic traversal is needed. [Statement eligibility](../../src/extended_temporaries.odin#L9), [provenance temporary root](../../src/cfg_provenance.odin#L2067), [LLVM storage](../../src/emit_llvm_place.odin#L322), [parallel storage query](../../src/parallel.odin#L624).

## Verification

Reviewed the source against its callers and lifetime specification. Ran focused `lokec.exe -emit-ll` probes for the reported behaviors and controls.
