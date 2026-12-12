# Review of `src/region.odin`

## Argument 65 can hide an escaping local region

The checker accepts the program below. The box that `escape` returns depends on the arena that ends on return. Removing one `_` parameter and one zero argument moves `alloc` to position 64 and restores L0592. Both versions must be rejected under [allocator regions](../design.md#allocator-regions-and-region-provenance). The [precision rules](../design.md#minimum-provenance-precision) require lifetime checks to survive a loss of precision.

```loke
package main;
import "core:mem";
make_box :: proc(
    _,_,_,_,_,_,_,_,_,_,_,_,_,_,_,_,
    _,_,_,_,_,_,_,_,_,_,_,_,_,_,_,_,
    _,_,_,_,_,_,_,_,_,_,_,_,_,_,_,_,
    _,_,_,_,_,_,_,_,_,_,_,_,_,_,_,_: int, alloc: Allocator
) -> Box(int) {
    return box(1, alloc);
}
escape :: proc() -> Box(int) {
    arena := mem.Arena.init();
    return make_box(
        0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
        0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
        0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
        0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0, arena.allocator());
}
main :: proc() {}
```

[`region_add_param`](../../src/region.odin#L252) marks positions beyond the mask as `unknown` and `crowded_params`. [Call substitution](../../src/provenance_regions.odin#L1566) visits only set bits, then propagates `unknown`. It never visits the argument that supplies this arena. [The return check](../../src/borrow_report.odin#L213) looks for a local region, which [the unknown flag alone cannot establish](../../src/region.odin#L355).

Keep the fast mask for the first 64 positions. When `crowded_params` is set, conservatively include the remaining arguments in substitution, including regions reachable through carriers and packed arguments. Preserve the reason for the merge for diagnostics. A sparse list of overflow positions would retain more precision at the cost of extra merge and comparison logic. Add the paired 64 and 65 cases and a control passing the default allocator.

## A reset reports a possible dependency as certain

Keep the same parameters, replace the result and body of `make_box` with the body below and remove `escape`. The checker issues L0537 at both reset and cleanup, saying each **would** end the region backing `owner`. Moving `alloc` to position 64 removes both diagnostics. The incoming allocator cannot name this newly created arena.

```loke
{
    owner := box(1, alloc);
    arena := mem.Arena.init();
    free_all(arena.allocator());
    _ = owner^;
}
```

The [overlap test](../../src/region.odin#L366) treats an unknown region as possibly overlapping every local. The [blocker search](../../src/provenance_resets.odin#L77) finds the owner, but the [diagnostic](../../src/borrow_report.odin#L600) sees the reset region's flags and misses the owner's parameter limit. Distinguish an untracked incoming parameter from a wholly unknown source. Where a conservative rejection remains necessary, carry the blocker's precision loss into the diagnostic, use “may” and emit the [existing parameter limit note](../../src/precision.odin#L51).

## Structure and cost

- [Indirect substitution](../../src/region.odin#L437) merges every argument once for each selected parameter. In that branch every parameter selects the same set of arguments. Test for an empty parameter mask first, handle missing argument information once, and merge all arguments once for an indirect call. This reduces up to 64 identical passes to one. Keep the bit walk for a direct call, where the argument index matters.
- Keep separate masks for [named and loaded regions](../../src/region.odin#L189). A handle beside an owner and a handle read through a pointer carry different facts. The [read tests](../../src/carrier_test.odin#L453) exercise that distinction. The smaller [allocator-use merge](../../src/region.odin#L423) deliberately drops detail that the full [region merge](../../src/region.odin#L401) needs. Combining them would obscure that difference.
- [Provider declaration construction](../../src/region.odin#L45) builds library types and procedures. The region operations below it combine facts without a checker. Keep those responsibilities separate. [Container operation lookup](../../src/region.odin#L176) belongs beside the [container operation table](../../src/container.odin#L179), where other consumers can find it. The [provider reachability cache](../../src/region.odin#L77) saves repeated walks of the same type. A visited set still serves a separate purpose on the first walk through a recursive type.

## Verification

Reviewed the complete file in the working tree based on `d4668d7d`. A fresh Windows build checked both pairs with `-doc`, with named and discarded integer parameters. Only diagnostics were tested. The cost comparison follows from the loop bounds.
