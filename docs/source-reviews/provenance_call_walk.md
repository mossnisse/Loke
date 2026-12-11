# Review of `src/provenance_call_walk.odin`

## Provider constructors walk named arguments in parameter order

The special case for `Arena.init`, `Arena.from_buffer` and the other provider constructors traverses `v.bound` directly. This slice is in parameter order. A call such as `mem.Arena.from_buffer(policy = policy_expr, buffer = buffer_expr)` must evaluate the policy first, but the provenance walk evaluates the buffer first. Effects such as moving an owner or initializing a variable in one operand can therefore reach the other operand in the wrong order. Iterate over evaluation steps with `call_slot_at`, as the ordinary call path does. Preserve the special handling of the storage source and the resulting provider. A regression should put observable effects in the named operands and check both written orders. [Constructor branch](../../src/provenance_call_walk.odin#L447), [parameter declarations](../../src/region.odin#L148), [ordinary walk](../../src/provenance_call_walk.odin#L386), [evaluation order](../design.md#evaluation-order).

The workspace compiler reports L0511 for this program with `-doc`. The policy call writes the buffer before the slice is borrowed. Putting the buffer argument first produces the expected L0511, and replacing the policy call with `.Panic` succeeds.

```loke
package main;
import "core:mem";
set_policy :: proc(buf: inout [256]u8) -> mem.Failure_Policy {
    buf[0] = 0;
    return .Panic;
}
main :: proc() {
    buf: [256]u8 = {};
    arena := mem.Arena.from_buffer(policy = set_policy(inout buf), buffer = buf[mut :]);
    _ = arena.allocator();
}
```

## Simplification and cost

- **Copy synthetic operator operands once.** Binary operators clone their two operands before calling `prov_synthetic_call`, which immediately clones them into the call node. Unary operators also allocate a single-slot slice that is immediately copied. Two compound-assignment paths do the same extra clone at the call site. Pass a short-lived operand slice to the constructor and keep the owning copy there. This also avoids allocating temporary operand storage on an inner cache hit. [Operator normalization](../../src/provenance_call_walk.odin#L14), [owning copy](../../src/provenance_call_walk.odin#L61), [compound assignment callers](../../src/cfg.odin#L1276).
- **Build escaping argument lists in one growing buffer.** For N nonempty contributions of bounded size, repeatedly concatenating the accumulated slots copies O(N²) slots into the graph arena. A growable slice can append each contribution in order and expose its final contents once. Compare allocation counts on a wide call before changing the implementation. Preserve the individual `prov_argument_kept` calls because they can emit load events. [Accumulation](../../src/provenance_call_walk.odin#L156), [join](../../src/cfg_provenance.odin#L54), [result consumer](../../src/provenance_results.odin#L240).
- **Keep evaluation order separate from parameter indexing.** Each evaluated argument writes into its bound slot, which lets result summaries address parameters consistently. The reservation list keeps the order needed to activate mutable loans after evaluation. Both representations have consumers. Likewise, the synthetic call node gives place and result queries a stable identity across visits. Reuse those boundaries when fixing the provider branch. [Bound argument walk](../../src/provenance_call_walk.odin#L379), [operator lookup](../../src/provenance_call_walk.odin#L14), [reservation processing](../../src/provenance_reserve.odin#L68).

Verification covered the entire call walk, the synthesized parameter list, call binding, result consumers and the graph allocation helper. The named-argument result was reproduced with the two controls above. The copying costs follow from source inspection. No timing benchmark was run.
