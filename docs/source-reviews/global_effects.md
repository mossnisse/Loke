# Review of `src/global_effects.odin`

## Findings

### P2. Dynamic calls include witnesses for incompatible interface applications

An ordinary dynamic slot is keyed by its interface declaration and slot index. `effect_targets` then scans all witnesses for the declaration. It filters callable views by procedure signature, but for ordinary views it includes witnesses instantiated with different generic arguments. A `dyn Fetch(int)` call therefore inherits the write of a `dyn Fetch(bool)` witness even though it can never dispatch to that witness. Carry the normalized interface application through direct and forwarded slot resolution, use it in the cache key, and select witnesses by the same argument equality used by `view_witness_types`. Keep callable signature handling and the intentionally broad printing fallback. [Cache key](../../src/global_effects.odin#L623), [witness selection](../../src/global_effects.odin#L939), [slot resolution](../../src/provenance_global_effects.odin#L79), [application matching](../../src/erased.odin#L428), [inferred effects](../design.md#inferred-effects).

```loke
package main;

counter: int;

Fetch :: interface($Self: type, $T: type) { slot fetch: proc(self) -> T; }
Quiet :: struct {}
impl Quiet { fetch :: proc(self) -> int { return 7; } }
Loud :: struct {}
impl Loud { fetch :: proc(self) -> bool { counter += 1; return true; } }
read_quiet :: proc(view: dyn Fetch(int)) -> int { return view.fetch(); }

main :: proc() {
    quiet := Quiet{};
    loud := Loud{};
    view := (dyn Fetch(int))(&quiet);
    unused := (dyn Fetch(bool))(&loud);
    _ = unused;
    borrow := &mut counter;
    _ = read_quiet(view);
    borrow^ += 1;
}
```

The workspace compiler reports `L0512` on `read_quiet(view)`. Replacing `unused := (dyn Fetch(bool))(&loud);` with `unused := loud;` emits LLVM IR. The unrelated witness conversion should have no effect on the borrow.

### P3. Repeated witness targets expand the fixed-point input

`effect_targets` appends one body index for each applicable witness, then appends all body indices from forwarded slots or callable signatures. Two concrete witnesses can use the same inherited or default method, and a forwarded slot can also reach a body already seen elsewhere. The resulting union can repeat an index. Every repeat creates a call part, a reverse dependency, and another attempt to merge its global sets whenever the fixed point visits this caller. Keep the first occurrence of each body index while building the union and merge forwarded results into it. Preserve distinct callback parts after target selection because they can carry different regions or thread contexts. Measure a global-effects workload with many witnesses before choosing a dense visited row or a small scratch set. [Target assembly](../../src/global_effects.odin#L914), [call parts](../../src/global_effects.odin#L280), [reverse dependencies](../../src/global_effects.odin#L481), [global set merges](../../src/global_effects.odin#L811).

### P3. Task call lookup can reuse already-independent values

`foreign_values` allocates and copies the entire slice each time a task's call looks up arguments in its parent. Only `.Parameter` values change, since their indices name the parent's parameters. Short-circuit the common unmodified case or normalize the task's view once if repeated lookups show up in a profile. Copy the slice before any rewrite because the parent's own call site still needs those parameter identities. [Call-site lookup](../../src/global_effects.odin#L247), [value translation](../../src/global_effects.odin#L262), [fixed-point caller](../../src/global_effects.odin#L383).

## Structure and algorithms

The construction walk gathers local accesses and call edges, the fixed point propagates effects, and provenance materializes them at the caller. The ordered global lists preserve diagnostic order, while dense bit rows provide constant-time membership for every propagated symbol. Their temporary space scales with the product of participating bodies and referenced globals, so a change to sparse membership needs measurements on programs with many globals and few effects per body. Reverse dependencies keep unrelated bodies off the worklist, and the same fixed-point machinery serves thread summary propagation. Own and whole summaries are both needed because only an actual caller can narrow a callee's callbacks. [Construction and publication](../../src/global_effects.odin#L637), [dense rows](../../src/global_effects.odin#L851), [fixed-point helpers](../../src/global_effects.odin#L481), [thread summary consumer](../../src/thread_summaries.odin#L306), [compiler architecture](../compiler-architecture.md#ownership-lifecycle-and-provenance).

Verification used focused `lokec.exe -emit-ll` probes and source inspection. The worklist and allocation simplifications were assessed statically.
