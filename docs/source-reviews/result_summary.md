# Review of `src/result_summary.odin`

## Joining callbacks loses the allocator bound on each result field

The checker accepts `f = swap` below. Both alternatives allocate `a` from `x` and `b` from `y`. The replacement reverses those dependencies. The whole result still uses the same two allocators, but each field violates the [inferred contract](../design.md#procedure-result-contracts). Changing the initializer to `f := one;` gives L0645 at the assignment. The conditional must preserve that diagnostic.

```loke
package main;
Pair :: struct { a, b: [dynamic]int }
one :: proc(x, y: Allocator) -> Pair { return {make([dynamic]int, 1, x), make([dynamic]int, 1, y)}; }
two :: proc(x, y: Allocator) -> Pair { return {make([dynamic]int, 2, x), make([dynamic]int, 2, y)}; }
swap :: proc(x, y: Allocator) -> Pair { return {make([dynamic]int, 1, y), make([dynamic]int, 1, x)}; }
bind :: proc(flag: bool) {
    f := one if flag else two;
    f = swap;
}
main :: proc() { bind(false); }
```

Each [body summary](../../src/borrow_program.odin#L276) records the two fields in `region_content`. The arrays contain integers, so the [borrow path walk](../../src/carrier_shape.odin#L424) finds no carriers and `content` is empty. [Joining the callbacks](../../src/result_summary.odin#L424) uses the length of `content` alone to decide whether to [construct both sets of paths](../../src/result_summary.odin#L167). The join drops every field region, leaving the [contract check](../../src/proc_contracts.odin#L286) with no field bounds to compare.

Build the joined shape from the shared result type with `with_content = true`. Keep the existing fallback to a member's whole result for a member lacking field facts. Add a rejection case for both branch orders and a passing case assigning `two` to `f`. The [existing join tests](../../tests/run/proc_contract_joins.loke#L36) exercise fields containing slices and a single allocator result. This case needs a record of owners without borrows.

## Structure and cost

- [Shifting dependencies](../../src/result_summary.odin#L383) allocates the same four parameter arrays as [new_result_dependencies](../../src/result_summary.odin#L157). Share their allocation in one helper that initializes just those arrays on an existing value. Preserve the copied global roots, precision and other flags. The shift needs new outer arrays because the view adds a receiver. The nested rows can remain shared while the result is read-only.
- In [merge_result_dependencies](../../src/result_summary.odin#L500), walk a copy of the depth mask with [next_load_depth](../../src/region.odin#L345), as [contract comparison](../../src/proc_contracts.odin#L249) already does. Preserve the original mask for the final union and check freshness against the destination before updating it. The [four-depth limit](../../src/carrier_shape.odin#L51) makes this mainly a simplification.
- Keep the [first and last load paths](../../src/result_summary.odin#L37) paired. Independent unions would invent combinations of fields no branch reads. Allocating rows only for parameters with loads suits sparse summaries. Keep the [cached region shape](../../src/result_summary.odin#L203) separate from the solver's [per-body region facts](../../src/borrow_summaries.odin#L525). The depth and width limits bound recursive shapes, and cloning the entries lets each summary fill in its own regions.

## Verification

Reviewed the complete file at `d4668d7d` and traced the construction, join and comparison of contracts. A Windows build of the working tree accepted the example with `-doc`, rejected the single-declaration control with L0645 and accepted assigning `two` to the joined type. The probes checked diagnostics only. Cost observations follow from source inspection.
