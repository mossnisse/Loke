# Review of `src/provenance_containers.odin`

## Converting text to runes loses the default allocator region

`to_runes()` builds a new dynamic array using the default allocator. The provenance predicate for text copies recognizes `copy()` and three named constructors but omits `.To_Runes`. The region query falls through to ordinary call inference and can record an unknown region. Sending the resulting array to another thread then produces L0726, advising the caller to use the very allocator the emitter already selected. Include `.To_Runes` among the default-backed copies and cover it in the existing cross-thread text-copy fixture. [Copy classification](../../src/provenance_containers.odin#L188), [region inference](../../src/provenance_regions.odin#L1356), [LLVM allocator selection](../../src/emit_llvm_text.odin#L107), [text conversions](../design.md#string-type-conversions), [existing fixture](../../tests/run/copied_string_regions.loke).

```loke
package main;
import "core:thread";
f :: proc(out: ^thread.Sender([dynamic]rune), t: string) {
    _ = out.send(t.to_runes());
}
main :: proc() {
    c := thread.Channel([dynamic]rune).init(2);
    s, r := c.split();
    f(&s, "hey");
}
```

The workspace compiler reported L0726 at `t.to_runes()` with `-doc`. Replacing the sent expression with `[dynamic]rune{}` passed. A separate probe returning the result of `to_runes()` from a procedure also passed. The cross-thread check exposes the missing fact.

## Structure and cost

- Combine the two passes over the variadic append pack. For each operand, dispatch to the spread-region update for a managed spread or the element-region update for an ordinary operand. Preserve the separate lone-forwarded-spread case and check the receiver's normalized value once in the append path. Keep the existing order between updates if the effect replay requires it. This change primarily saves repeated traversal and lookup. [Append processing](../../src/provenance_containers.odin#L33), [spread-region update](../../src/provenance_escape.odin#L468).
- Keep the fixed two-entry buffer for stored parts. An array operation records one element, and a map operation can record its key and value separately. The structure keeps their types and projection steps together and bounds the joins to two contributions. The effect table already states which operations store keys. Reusing its `.Stores_Key` flag would remove a repeated list of map operations. [Part construction](../../src/provenance_containers.odin#L70), [operation effects](../../src/container.odin#L198).
- Keep the distinction between updates to a known root and publication through an indirect receiver. The first can target a keyed field; the second must tell the solver that loans crossed a store. The text helpers have a separate concern shared with region inference. Grouping them with other text-provenance rules would be a natural file boundary if this module is split. [Store paths](../../src/provenance_containers.odin#L99), [text handling](../../src/provenance_containers.odin#L145).

Verification covered the complete module at `02a8180b`, the region query, operation descriptors, LLVM lowering, and the focused compiler probes above. The traversal costs follow from source inspection.
