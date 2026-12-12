# Review of `src/provider_end.odin`

## Replacing a boxed provider misses the region check

The checker accepts this assignment. It drops the old arena while `xs` still needs its region. Replacing the entire box with `a = box(mem.Arena.init());` or calling `drop(a);` reports L0537. Replacing just the payload must also be rejected. [Owned values](../design.md#owned-values), [assignment](../design.md#assignment-statements), [region lifetime](../design.md#allocator-regions-and-region-provenance).

```loke
package main;
import "core:mem";
main :: proc() {
    a := box(mem.Arena.init());
    xs := box(1, a^.allocator());
    a^ = mem.Arena.init();
    _ = xs^;
}
```

[`place_is_direct`](../../src/provider_end.odin#L120) follows a boxed postfix to its owner. [`place_root_symbol`](../../src/ownership_forms.odin#L333) stops at every postfix. Consequently [`provider_place_end`](../../src/provider_end.odin#L147) finds no root, then repeats the directness walk and skips the indirect check too. Combine the two walks here into one returning a symbol and a directness flag. Follow boxed payloads, preserve the distinction between direct static storage and indirect access, and leave the general ownership helper's other callers alone. Cover both this assignment and replacement of a provider field inside a box.

## Failed insertion drops a provider treated as stored

The checker accepts this program too. The [zero arena](../../core/mem/api.loki#L66) cannot supply space for the first element. [Container insertion](../design.md#container-insertion) drops the moved argument on failure, ending the arena backing `xs` before the next statement. The same issue applies to `all.try_insert(0, move(a))` on this array or on a `map[int]mem.Arena` made with the same allocator.

```loke
package main;
import "core:mem";
main :: proc() {
    empty: mem.Arena = {};
    all := make([dynamic]mem.Arena, 0, empty.allocator());
    a := mem.Arena.init();
    xs := box(1, a.allocator());
    _ = all.try_append(move(a));
    _ = xs^;
}
```

[`provider_container_moves`](../../src/provider_end.odin#L205) marks the move as transferred before the arguments run. That [suppresses the end check](../../src/provider_end.odin#L66) even on failure. The [operation table](../../src/container.odin#L181) describes possible storage. Also consult [`container_member_is_fallible`](../../src/container.odin#L217) before suppressing the end check. Conservatively check the possible drop for fallible calls and retain the successful transfer in [`provider_container_end`](../../src/provider_end.odin#L222). Add rejection cases for each spelling and keep infallible append with a surviving owner valid when the container outlives that owner.

## Structure and cost

- Keep the [two phases](../../src/cfg.odin#L2189). The checker needs the move decision before walking arguments and must check replacement of the old entry before merging new tokens. Share the selection of non-nil bound arguments after the receiver and non-spread pack operands across [marking](../../src/provider_end.odin#L209) and [merging](../../src/provider_end.odin#L237). A small visitor can traverse the existing slices without constructing an argument list.
- Keep the [linear scan of live owners](../../src/provider_end.odin#L174) for indirect ends. It already uses [cached provider membership](../../src/region.odin#L77). The [reset consumer](../../src/provenance_resets.odin#L14) needs the candidates in a later pass when mutable lending is known. Filtering earlier could miss a loop-carried loan. A second index would add maintenance to both walks.

## Verification

Reviewed the complete file and rebuilt the compiler at `d4668d7d`. On Windows, `-doc` accepted both examples and both insertion variants. Replacing or dropping the whole box and assigning over a plain local arena produced L0537. These were diagnostic checks only. The cost assessment follows from source inspection.
