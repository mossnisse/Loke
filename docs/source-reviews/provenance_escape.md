# Review of `src/provenance_escape.odin`

## An indirect unsafe.write keeps the destination's old loan

The checker reports L0512 on `a = 2` below. The program takes the old pointer out, discards it, and writes a pointer to static storage into the now-empty place. The final assertion reads through the replacement. Both `dst^ = &stable` and `exchange(inout dst^, &stable)` in place of the take/write pair pass the same check. [Capacity operations](../design.md#uninitialized-capacity), [weakening and reborrows](../design.md#weakening-and-reborrows).

```loke
package main;
import "core:unsafe";
stable: int;
main :: proc() {
    a := 1;
    p := &a;
    dst := &mut p;
    _ = unsafe.take(dst^);
    unsafe.write(dst^, &stable);
    a = 2;
    assert(p^ == stable);
}
```

`unsafe.write` calls the common store helper, which records the region, then asks `prov_store_loans` to update the destination's loans. That procedure returns as soon as the target lacks a named root. Ordinary assignment and exchange also handle a place reached through a carrier. Share their indirect store publication and retention logic with `unsafe.write`, preserving its initialization semantics and evaluating its destination once. Cover this case with an acceptance test and check that a subsequent read still depends on the replacement. [Builtin write](../../src/provenance_builtins.odin#L176), [early return](../../src/provenance_escape.odin#L207), [indirect assignment](../../src/provenance_assign.odin#L595), [exchange](../../src/provenance_assign.odin#L321).

## Simplification and boundaries

- The named store resolves its root and path, then retention resolves the same place again. Likewise, the named region-store path resolves its root, then the escape check repeats that lookup. Let the helpers use the known root while preserving the view-binding case and the managed-type guard. [Loan store](../../src/provenance_escape.odin#L207), [retention](../../src/provenance_escape.odin#L14), [region store](../../src/provenance_escape.odin#L299), [escape check](../../src/provenance_escape.odin#L96).
- A store through multiple carriers filters all content rows separately for each alias. For a copied field sourced through a different carrier, each matching row can scan the targets again. With A aliases and C rows, the nested loops allow up to O(A² × C) target comparisons before path costs. Keep ordered slices for the usual small summaries. Measure alias fan-out and row counts before indexing them. The visited set for recursive writes serves a distinct purpose: its bounded path and writable flag terminate cycles while admitting a later writable visit. [Projection](../../src/provenance_escape.odin#L370), [source lookup](../../src/provenance_escape.odin#L393), [alias loop](../../src/provenance_escape.odin#L412), [visit key](../../src/provenance_aliases.odin#L542).
- Keep handle facts and owner facts separate. Both determine a value's region dependencies, while owner facts decide whether a store outlives the backing region. Store resolution and publication are the natural boundary for reuse with assignment. Escape policy and diagnostic wording can stay together. [Store facts](../../src/provenance_escape.odin#L227), [escaping owner](../../src/provenance_escape.odin#L165).

Reviewed the complete file at `02a8180b`. A fresh Odin build of that revision reproduced the diagnostic and accepted both controls with `-doc`. The cost estimate follows from the source loops and has no timing measurement.
