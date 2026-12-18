# Review of `src/thread_summaries.odin`

## A test-only owner can reject an ordinary build

Save this as `case.loke` and run `lokec case.loke -emit-ll`.

```loke
package main;
total: int;
@(move_only) Cache :: struct { n: int }
impl Cache {
    release :: hook(drop) proc(self: inout) { if (self.n != 0) { total += 1; } }
}
@(test) t :: proc() { cache: thread_local Cache = {n = 1}; }
work :: proc() {}
main :: proc() { parallel { spawn work(); } }
```

L0731 reports that each task drops `cache` and writes `total`. Removing the test allows the build. With the test present and the spawn removed, only the test build emits the drop.

The [test procedure rules](../design.md#test-procedures) require checking every test in every build. A test's static-duration locals are emitted only when its package is the root of a test build. The [task rules](../design.md#globals-while-tasks-run) assign each task the effects of the drops its thread runs. The [hook search](../../src/thread_summaries.odin#L456) scans every variable symbol, including a test's omitted locals. [LLVM teardown](../../src/emit_llvm_runtime.odin#L336) filters them out. This also affects [parent writes](../../src/borrow_tasks.odin#L561) and [allocator reservations](../../src/borrow_tasks.odin#L463).

Keep checking the test body. Share the emitted-owner eligibility rule with the checker, including [omission through generic arguments](../../src/test_procedures.odin#L102). Use the same owner list to [select hook bodies](../../src/global_effects.odin#L789) and [collect drop effects](../../src/thread_summaries.odin#L436), saving a second symbol scan. Leave initialization order and LLVM names in the emitter. Check ordinary builds, imported tests, root test builds and an ordinary local owner. Only the last two should contribute the drop in this example.

## Thread exit drops lose the precision limit

```loke
package main;
shared: []mut int;
work :: proc(s: []int) {}
@(move_only) Cache :: struct { n: int }
impl Cache {
    release :: hook(drop) proc(self: inout) {
        if (self.n == 0) { return; }
        values: [9][]int = {};
        values[8] = shared;
        work(values[0]);
    }
}
cache: thread_local Cache = {n = 1};
main :: proc() { parallel { spawn work({}); } }
```

With `-emit-ll`, L0731 says the hook “reaches through” `shared`. It gives no precision note. Only element 8 holds `shared` and the call takes element 0. Changing the length to 8 and the assignment index to 7 passes. Running the nine-element operation directly in a spawned procedure gives “may reach through” with the eight-element limit. [Minimum provenance precision](../design.md#minimum-provenance-precision) permits conservative rejection here and requires the latter explanation.

[Call propagation](../../src/thread_summaries.odin#L340) preserves `effect.source.precision`. The [drop copy](../../src/thread_summaries.odin#L440) builds a fresh source with only the hook and span, so the [diagnostic](../../src/borrow_tasks.odin#L785) reads an empty precision set. Copy the original effect and overwrite only `via` and `span`. Alternatively, the production consumer reads only the global and precision, and the drop already names its hook and owner. Sharing the settled reach slice as for reads and writes would remove the per-owner copy. That change would require revisiting the [unit assertion on the hook route](../../src/thread_summaries_test.odin#L308). Extend the [merged reach fixture](../../tests/err/parallel_merged_reach.loke#L19) with the drop case and retain the exact-route control.

## Structure and cost

- Keep the [worklist](../../src/thread_summaries.odin#L331), [callback substitution](../../src/thread_summaries.odin#L345) and distinct own and whole summaries for procedures receiving callbacks. The [callback tests](../../src/thread_summaries_test.odin#L150) distinguish a quiet argument from one that touches a global. For bodies without callbacks the two summaries always agree. Use the own list and region set for both reads there, skipping [duplicate insertion](../../src/thread_summaries.odin#L353) and the second map. Keep the ordered slice and symbol index for large summaries and [exact-route preference](../../src/thread_summaries.odin#L491) for diagnostics.
- [Loan traversal](../../src/thread_summaries.odin#L257) tests every loan for each source slot. Use [the existing set-bit iterator](../../src/borrow_tables.odin#L274) to skip empty bytes and retain ascending loan order. Iterate the same reach row, preserving the current treatment of ended loans. Share [the global predicate](../../src/thread_summaries.odin#L243) with [reach collection](../../src/thread_summaries.odin#L275), keeping the additional carrier check specific to reach.
- [Call collection](../../src/thread_summaries.odin#L185) clones each result of [call_parts](../../src/global_effects.odin#L287), which already allocates its output in the temporary allocator. Keep that slice across the analysis-arena reset. Retain the region copies since those inputs belong to the graph. [Settlement](../../src/thread_summaries.odin#L313) then copies every part again to build reverse edges. A single flat list per body with start and end offsets per call would serve both passes. Measure before adopting the more involved layout.
- [Forwarded callback matching](../../src/thread_summaries.odin#L392) searches the caller's called parameters for every callee callback and argument pair. Check argument kind and binding first. That avoids the linear search for unrelated pairs without adding an index for short signatures.

## Verification

Reviewed all 500 lines in the working tree based on `12503f56`. A fresh Windows compiler reproduced both diagnostic paths and the eight-element and direct-spawn controls. The ordinary and test build comparison used emitted LLVM. No native execution, Linux checks or performance measurements were used for this review.
