# Review of `src/view_start.odin`

## Collect reaching definitions in linear time

[Collecting a row](../../src/view_start.odin#L420) scans each possible definition index once in ascending order, including the final bit for an unrecorded definition. For each set bit, `slice.contains` then searches the growing output. The [element access caller](../../src/view_start.odin#L375) always passes an empty list. With k set bits, even this case compares k(k − 1)/2 integers, all guaranteed misses. A branch join with many possible assignments followed by several accesses repeats the cost for every access.

Search only the original `into` slice. Each new index is unique within this scan, and the [reslice caller](../../src/view_start.odin#L383) still gets the union with its prior definitions. This makes the empty-input path linear in the number of bits for the slot. For large prior lists, consider merging two ordered inputs only after measuring how often that case occurs. Preserve the final bit because [joining an unrecorded definition](../../src/view_start.odin#L266) must prevent narrowing.

## Reuse work across solver rounds

The [start pass](../../src/view_start.odin#L145) rescans a reslice's source definitions for the longest length in every round, including when the source is unreadable. The [length pass](../../src/view_start.odin#L168) has already converged. For cyclic queries, compute the maximum once per readable reslice before the start iteration. For unreadable sources the result is unknown regardless of length. [The maximum helper](../../src/view_start.odin#L196) can also drop its unused `graph` parameter, and [the join helper](../../src/view_start.odin#L263) can take its read-only map by value like the maximum helper.

Keep the two passes. In the [mutually dependent views test](../../tests/run/view_element_places.loke#L223), a longer source arrives around a loop. Checking the constant upper bound against an early short length could make a view permanently unknown under the [agreement rule](../../src/view_start.odin#L284).

## Boundaries and verification

Keep [recording a reslice](../../src/provenance_views.odin#L551) with the typed expression walker and [solving it](../../src/view_start.odin#L325) on the flow graph. The compact bit rows suit the shared forward solver. The [explicit stack](../../src/view_start.odin#L218) handles deep chains and detects cycles without consuming the call stack. The [answer cache](../../src/view_start.odin#L127) uses array identity, so equal sets at different accesses can miss. Measure that reuse before introducing content hashing.

The [legal cases](../../tests/run/view_element_places.loke) matched their expected output. The compiler rejected the [conflicting stores](../../tests/err/store_through_local_view.loke) with the six expected error codes and messages in order. No confirmed correctness defect surfaced. A wide branch join with repeated element accesses remains to be timed.
