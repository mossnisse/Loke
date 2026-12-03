# Review of `src/eval_memory.odin`

## Findings

### P3. A shrink can exhaust the evaluator's scratch budget

A resize into a smaller size class allocates a replacement before releasing the old block. If the temporary combined charge exceeds the budget, the allocator permanently marks the evaluation exhausted. This matters for `bi_settle`, which requests a shrink to recover spare integer digits and can keep the existing allocation if the shrink fails. A scratch Odin probe allocated 512 bytes, simulated 128 bytes of budget remaining, and requested a shrink to 256 bytes. The request returned `Out_Of_Memory` and set `exhausted`, even though the old block already had room for the result. For a shrink that cannot afford the copy, return a shorter view of the existing block when its alignment suffices and keep its existing charge. [Allocation charge](../../src/eval_memory.odin#L144), [resize path](../../src/eval_memory.odin#L210), [integer settling](../../src/bigint.odin#L42), [evaluation diagnostic](../../src/eval.odin#L237).

### P3. A direct resize to zero can leave a block charged

The resize callback treats a zero-size request as a resize to the smallest class. A scratch probe allocated 16 bytes, called `.Resize` directly with size zero, and received an empty slice while `bytes` stayed at 32. Odin's normal resize wrapper issues `.Free` for a zero-size resize, so no production caller was identified. Handling that case in the callback would make its behavior consistent with the allocator contract it already implements for nil pointers. A zero-byte `.Alloc` should still retain its existing distinct behavior. [Allocator dispatch](../../src/eval_memory.odin#L73), [minimum size class](../../src/eval_memory.odin#L99), [direct callback test](../../src/eval_memory_test.odin#L8).

### P3. Derive the number of free lists from the size cutoff

`EVAL_SMALL_LIMIT` and the seven doubling intervals in `EVAL_CLASSES` encode the same boundary separately. Raising only the cutoff to 64 KiB would let the first size over 32 KiB compute class 44, past the 44 allocated size classes. Use the same exponent to define the cutoff and class count so adjusting the cutoff cannot leave the table undersized. The existing constant-time indexing can stay. [Class constants](../../src/eval_memory.odin#L15), [class calculation](../../src/eval_memory.odin#L112), [free list lookup](../../src/eval_memory.odin#L154).

## Structure and algorithms

The allocator has active callers for frames, assignment scratch, and temporary integer storage. Per-size and per-alignment free lists give constant-time reuse without a lookup table or separate list-node allocation. The intrusive doubly linked list gives constant-time removal and lets teardown free the large allocations still in use. The arena can retain released small blocks until teardown when later requests use different classes. That differs from the live-block charge by design and would need workload measurements before changing the pooling policy. [Evaluator storage rationale](../comments.md#the-evaluators-memory-limit-counts-what-it-holds), [block release](../../src/eval_memory.odin#L186), [teardown](../../src/eval_memory.odin#L57), [reclamation integration case](../../tests/run/eval_reclaimed_storage.loke#L1).

The allocator owns headers, allocation modes, and accounting, while the evaluator owns diagnostics and value lifetimes. `is_eval_storage` is the compiler's existing way to distinguish reclaimable integer scratch from semantic-arena storage. Both allocation backends already share block initialization, budgeting, and zeroing. The two list paths use different layouts because small blocks return to a cache and large blocks are returned to the heap. [Allocator boundary](../compiler-architecture.md#compile-time-execution-and-generics), [allocation paths](../../src/eval_memory.odin#L144), [integer storage policy](../../src/bigint.odin#L42).

## Verification

Reviewed allocator call paths and the resource-limit contract. The two scratch probes exercised the allocator directly. No Loke specification gap was established. [Compile-time procedure evaluation](../design.md#compile-time-procedure-evaluation).
