# Review of `src/provenance_builtins.odin`

## Exchange invalidates its destination before the replacement finishes

The workspace compiler reports L0512 for the exchange below. The read-only pointer's last use is in the replacement expression. By the time the exchange installs the integer, the read is complete. An `inout` place permits such reads while its mutable loan is reserved. Moving `p^ + 1` into a local immediately before the exchange makes the same program pass. [Exchange](../design.md#exchange), [reservation semantics](../design.md#weakening-and-reborrows).

```loke
package main;
main :: proc() {
    x := 1;
    p := &x;
    old := exchange(inout x, p^ + 1);
    assert(old == 1);
}
```

The provenance handler reads the old loans and emits an invalidation before walking the replacement. LLVM instead computes the destination address, evaluates the replacement, then loads and stores through that address. Model the reservation at destination evaluation and activate it after the replacement. Preserve one evaluation of address operands, and keep rejecting a read-only loan used after the exchange. This also addresses a second source of duplicated work: after the read-out helper walks the place, invalidation revisits its subscripts or walks the place again. The same helper serves `unsafe.take`. [Exchange handler](../../src/provenance_builtins.odin#L155), [read-out helper](../../src/provenance_builtins.odin#L28), [invalidation](../../src/cfg_provenance.odin#L1709), [LLVM ordering](../../src/emit_llvm_calls.odin#L11).

## Structure and cost

- The report-argument loop for `assert` and `panic` repeatedly concatenates two growing slot lists. With N arguments each contributing one slot, either list can copy O(N²) slots into the graph arena. Grow the two buffers by appending, then pass their completed slices to the final read and liveness events. Keep evaluation, formatter effects, final liveness and cleanup in their existing order. The estimate concerns list assembly and has no timing measurement. [Report arguments](../../src/provenance_builtins.odin#L88), [slot concatenation](../../src/cfg_provenance.odin#L54), [printed loans](../../src/provenance_views.odin#L350).
- Keep the shared projection helper for boxed payloads. Its path suffix expresses where each field's loans belong in the result. Shared construction, box allocation and the optional observed value of compare-exchange reuse that operation. Box allocation also holds a copied place across allocator evaluation, so merging entire constructor handlers would require preserving their distinct loan behavior. [Projection](../../src/provenance_builtins.odin#L8), [constructors](../../src/provenance_builtins.odin#L75).
- Keep the checker responsible for constructing the atomic place and synthetic assignment. Provenance can reuse ordinary assignment handling while accounting for both outcomes of compare-exchange. The `handled` flag earns its place because a builtin returning no loans still needs to bypass ordinary call processing. [Atomic construction](../../src/atomics.odin#L174), [atomic provenance](../../src/provenance_builtins.odin#L40), [caller dispatch](../../src/provenance_call_walk.odin#L429).

Verification covered the complete module and the linked consumers. Both versions of the exchange example were checked with the workspace compiler's `-doc` entry point. The inline expression produced L0512 and the precomputed replacement exited successfully. The repeated-place walk and list costs were traced in source.
