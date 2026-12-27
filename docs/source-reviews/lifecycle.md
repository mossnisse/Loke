# Review of `src/lifecycle.odin`

Reviewed at `a88166a4`. Verification used focused `lokec.exe -emit-ll` probes and source inspection.

## Confirmed specification gap

### P2. An unsafe initializer can suppress a read-after-drop error — fixed

`report_events` skips the liveness check on every use of a local declared with `---`. This also bypasses the check after a full assignment followed by an explicit `drop` or `move`. The unsafe marker permits use of storage whose initialization the compiler cannot see. An explicit lifecycle action still ends the value's lifetime. Preserve that distinction in the transfer state for marked locals. At a join, retain a possible explicit kill until a full assignment revives the local. [Use and kill checks](../../src/lifecycle.odin#L136), [liveness transfer](../../src/lifecycle.odin#L113), [built-in values](../design.md#built-in-values), [owners and `drop`](../design.md#owners-and-drop).

```loke
package main;
import "core:unsafe";

main :: proc() {
    x: int = ---;
    x = 7;
    drop(x);
    assert(x == 7);
}
```

The workspace compiler emits LLVM IR. Replacing the first two statements with `x := 7;` reports `L0500`. Replacing `drop(x)` with `_ = move(x)` gives the same difference. The marked case also accepts a read after a move on only one branch. The probes only compiled the examples.

## Diagnostic and simplification findings

- **P3 — A sibling write can produce the wrong explanation for a dead local.** The reporting walk sets `ever_written` on a shared local record while visiting blocks in graph order. In `x: int; if (flag) { x = 7; } else { assert(x == 7); }`, `L0500` claims that `x` has already been moved, dropped, or released. Nothing initializes or kills `x` on the path into the `else`. Use path-specific information for the distinction, or describe the missing live value without naming a cause when the solver has not tracked one. Keep the error and unwind note. [Reporting walk](../../src/lifecycle.odin#L96), [write bookkeeping](../../src/lifecycle.odin#L202), [diagnostic](../../src/lifecycle.odin#L258), [variable declarations](../design.md#variable-declarations).
- **P3 — Reuse the managed-slot list for reset snapshots and flag assignment.** The solver already classifies managed local slots once for panic points. Region-ending reset points still resolve every tracked symbol and recheck its type, and cleanup slot assignment repeats the classification. Pass the ordered managed slots to both consumers. At each reset, filter by the solved state and store only the resulting symbol IDs in the semantic arena. Keep the per-expansion key and the separate query for the one reset target's liveness. [Managed slots](../../src/lifecycle.odin#L89), [reset snapshot](../../src/lifecycle.odin#L236), [cleanup flags](../../src/lifecycle.odin#L285), [reset key](../../src/cfg.odin#L69).

## Structure and algorithms

The forward worklist, dense rows keyed by tracked local slot, and reporting walk serve separate needs. Joining reachable predecessors handles loops without scanning unrelated blocks each round. The reporting walk waits for stable entry states before issuing diagnostics or publishing cleanup facts. Dense rows keep transfers and joins simple. Measure bodies with many locals and blocks before considering sparse row storage. The duplicate handling of assignments in the transfer and reporting steps is useful because lowering needs the destination's incoming liveness, while the solver uses its outgoing liveness. Lifecycle checking owns those facts and cleanup flags. Provenance consumes reset snapshots, and LLVM consumes the assigned flags in cleanup order. [Fixed point](../../src/lifecycle.odin#L41), [assignment-state join](../../src/lifecycle.odin#L168), [provenance reset read](../../src/provenance_resets.odin#L196), [LLVM cleanup flags](../../src/emit_llvm_cleanup.odin#L636), [compiler architecture](../compiler-architecture.md#ownership-lifecycle-and-provenance).
