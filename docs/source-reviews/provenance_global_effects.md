# Review of `src/provenance_global_effects.odin`

## A static member named main inherits the executable entry point's printing effects

The compiler rejects this program with L0512 at the return in `Factory.main`. The diagnostic attributes a write of `value` to printing the failure. The executable's entry point discards the result of the member call and returns nothing. Renaming just the member and its call to `another` makes the compiler emit LLVM IR. [Program entry and exit](../design.md#program-entry-and-exit), [global write effects](../design.md#global-write-effects).

```loke
package main;
import "core:fmt";
value: int = 1;
Error :: struct { borrowed: ^int }
impl Error {
    format :: proc(self, w: fmt.Writer, o: fmt.Options) {
        value = 2;
        fmt.format_to(w, self.borrowed^);
    }
}
Factory :: struct {}
impl Factory {
    main :: proc() -> Result(Unit, Error) { return .err(Error{&value}); }
}
main :: proc() { _ = Factory.main(); }
```

The executable branch of `prov_entry_report_effects` checks the procedure name, package name and absence of a receiver. A static member passes all three tests. Resolve the root package's `main` in its package scope and compare that symbol ID with the current procedure. Share that lookup with executable validation, since the final entry symbol is assigned later. Keep the existing test-build branch. Cover this example alongside the existing rejection for a real entry point, including propagation via `or_return`. [Printing effects](../../src/provenance_global_effects.odin#L492), [entry lookup](../../src/check.odin#L483), [existing fixture](../../tests/err/main_failure_report_effects.loke).

## Structure and cost

- **Callback stores.** Recording S distinct stores scans the growing list for duplicates, making up to S(S−1)/2 comparisons. Resolving a callback through V distinct variables scans all S stores for each variable. The visited set terminates cycles, but each argument resolution starts a new traversal. For bodies with many callbacks, measure an index from variable ID to its stores built once after collection. Retain insertion order within each list, the unknown-value fallback for undeclared bindings and binding positions for forwarded arguments. [Store collection](../../src/provenance_global_effects.odin#L292), [variable traversal](../../src/provenance_global_effects.odin#L338), [argument substitution](../../src/provenance_global_effects.odin#L374), [summary consumer](../../src/global_effects.odin#L717).
- **Read and write effects.** Ordinary calls and pooled joins both scan the write list for each read to avoid duplicate conflicts. Each path takes up to R × W comparisons for R reads and W writes. Keep the simple slices for small summaries. If measurements justify an index, share the membership test while retaining each path's visibility rules. A pooled join considers thread-local accesses, and ordinary calls must account for managed storage released by a synchronized write. [Ordinary effects](../../src/provenance_global_effects.odin#L749), [pooled joins](../../src/provenance_global_effects.odin#L846).
- **Boundaries.** Callback value resolution and implicit language calls form distinct groups that could move out of the global access recorder. Keep the shared traversal for structural equality and hashing. It already handles nested parts and skips zero-length arrays for both operations. Preserve the separation between recording a body's direct effects and applying settled summaries at call sites. [Implicit calls](../../src/provenance_global_effects.odin#L393), [shared traversal](../../src/provenance_global_effects.odin#L476), [array handling](../../src/operators.odin#L1266).

Reviewed the complete file and traced the linked consumers. The workspace compiler reproduced the static member diagnostic with `-emit-ll` and accepted the renamed control. The cost estimates come from the loops in source.
