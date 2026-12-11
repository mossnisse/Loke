# Review of `src/proc_contracts.odin`

## A callable view rejects a matching callback read

The method and the procedure below have the same body. Both return what the supplied callback leaves in its first argument. The workspace compiler nevertheless reports L0645 at the view conversion, saying that the contract of `apply` excludes this dependency. Compile the program with `lokec probe.loke -emit-ll`. The two calls exercise the callback summaries. A probe that only constructed the view and discarded it emitted IR. [Procedure result contracts](../design.md#procedure-result-contracts), [borrowed callable views](../design.md#borrowed-callable-views).

```loke
package main;
import "base:interfaces";
counter: thread_local int;
publish :: proc(out: ^mut ^int) { out^ = &counter; }
apply :: proc(f: proc(out: ^mut ^int), start: ^int) -> ^int {
    current := start; f(&mut current); return current;
}
Apply :: type_of(apply);
R :: struct {}
impl R {
    call :: proc(self, f: proc(out: ^mut ^int), start: ^int) -> ^int {
        current := start; f(&mut current); return current;
    }
}
main :: proc() {
    r := R{};
    g := (dyn interfaces.Callable(Apply))(&r);
    val := 2;
    _ = g(publish, &val);
    _ = apply(publish, &val);
}
```

Witness construction checks the method against a synthetic receiver contract. The synthetic symbol points back to the original procedure, where its callback reads are recorded. The subset check looks up the synthetic symbol directly and sees an empty set. Compare reads from the underlying declarations in a common parameter numbering, expanding any joined contract and shifting the callback parameter index by one for the synthetic receiver. The callback's own argument index stays the same. Add a negative control whose bound returns `start` without calling `f`. [Receiver construction](../../src/proc_contracts.odin#L96), [witness check](../../src/erased.odin#L662), [subset check](../../src/proc_contracts.odin#L318), [call-side translation](../../src/callback_summary.odin#L235).

## Structure and simplification

- Keep recording conversions during type checking and validating them after inference. This permits later bodies to contribute summaries and keeps comparison and diagnostic policy together. The ordered list also preserves diagnostic order. Deduplication scans the entire list on each insertion, taking quadratic time for many distinct sites. A direct, small simplification is to compare the three-field record as a unit. Measure large workloads before adding an index, which would need to follow probe rollback. [Recording](../../src/proc_contracts.odin#L109), [validation](../../src/proc_contracts.odin#L146).
- Join members are already sorted and unique. Merging their two ordered slices while suppressing equal IDs would replace concatenation and sorting with linear work. The subsequent search of interned joins still compares member sequences. The current representation keeps branch order immaterial and suits small joins. Keep it unless measurements show this path merits the extra merge code. [Join construction](../../src/proc_contracts.odin#L47).
- Resolve the destination's contract members once before iterating source reads. For an ordinary destination each call currently allocates a temporary singleton slice. Stop searching on the first match. A shared read-projection helper could also give the call-side and conversion-side checks the same receiver handling. [Member lookup](../../src/proc_contracts.odin#L84), [comparison](../../src/proc_contracts.odin#L318).

Verification covered the complete file, witness formation, summary recording and the call-side reader. The callback diagnostic was reproduced through the frontend. The complexity observations follow from source inspection.
