# Review of `src/text.odin`

## `string.from_utf8` rejects unfixed strings

Save this as `case.loke` and run `lokec case.loke -doc`.

```loke
package main;
main :: proc() { _ = string.from_utf8("abc"); }
```

The checker reports L0561, naming `[]u8` and `cstring_view` as accepted inputs and `untyped string` as the actual one. The same happens for a named constant `S :: "abc";`. A local `c: cstring_view = "abc";` followed by `string.from_utf8(c)` works. So does passing the literal directly to a procedure taking `cstring_view`.

Of the [constructor's two inputs](../design.md#string-type-conversions), only `cstring_view` can accept an unfixed string by [implicit conversion](../design.md#implicit-type-conversions). The literal has [static lifetime](../design.md#c-string-views). The [ordinary conversion check](../../src/conversions.odin#L54) allows this. The [constructor's argument check](../../src/text.odin#L147) supplies only a slice context and materializes only array views. The [C string branch](../../src/text.odin#L193) then requires an already typed C view.

For `string.from_utf8` alone, materialize an argument of type `TYPE_UNTYPED_STRING` as `TYPE_CSTRING_VIEW` before selecting [the C view conversion](../../src/emit_llvm_text.odin#L227). Keep runtime `string` values and distinct types subject to their existing rules. Test literals and named constants, including `"a\x00b"` which must yield `"a"` and `"\xFF"` which must yield `.none`. These cases catch an accidental conversion through validated UTF-8 text. Keep `string_view.from_utf8` restricted to byte slices.

## Structure and cost

- Keep [structural recognition](../../src/text.odin#L9) for the [emitter's text comparisons](../../src/emit_llvm_equality.odin#L40) and [nominal recognition](../../src/text.odin#L20) for methods. Combining these predicates would risk giving [distinct text types](../../tests/err/distinct_text_operations.loke#L10) built-in methods. Likewise, a [literal receiver](../../src/text.odin#L42) uses the string view rules even though a constructor argument can have a C view destination.
- The [name filter](../../src/text.odin#L32), [type receiver dispatch](../../src/text.odin#L46) and [byte constructor](../../src/text.odin#L180) each describe the constructor names. Resolve the name and receiver to a `Text_Conversion` once. Pass that operation to one constructor checker, deriving the parameter name and element type there. Share the slice and element checks now split between [runes](../../src/text.odin#L164) and [bytes](../../src/text.odin#L187). Keep the C view exception local to the owning UTF-8 constructor. Preserve the [early receiver filter](../../src/check_calls.odin#L169) so unrelated method names fall through without checking their receiver here.
- The [enum-indexed table](../../src/text.odin#L108) has eight operation names. A bounded scan needs no dynamic storage. There is no measured reason to add a hash table. The `.None` entry already maps the empty string to the fallback, so the [extra comparison](../../src/text.odin#L123) against `.None` can go. The [result type switch](../../src/text.odin#L80) can be exhaustive with an explicit `.None` case, catching future missing result types at compile time.
- Keep [binding](../../src/text.odin#L156) separate from [copy and borrow analysis](../../src/provenance_containers.odin#L187) and emission. The shared operation tags let these stages work without repeating source spelling checks. The [array conversion](../../src/text.odin#L149) must still record the view so a [borrow of local storage](../../tests/err/text_constructor_array_borrows.loke#L8) cannot escape.

## Verification

Reviewed all 201 lines in the working tree based on `12503f56`. A fresh Windows compiler reproduced the two rejections. An ordinary procedure taking a C view and forwarding it to the constructor passed runtime assertions for valid, invalid and zero-containing literals. [Literal receivers](../../tests/run/string_literal_receiver.loke#L13), [array arguments](../../tests/run/text_constructor_array_views.loke#L10) and [UTF-8 prefixes](../../tests/run/utf8_prefix.loke#L57) ran with the expected output. Diagnostic codes matched in order for [invalid constructors](../../tests/err/utf8_constructors.loke#L3) and distinct text operations. No Linux runs or performance measurements were made.
