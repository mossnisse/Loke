# Review of `src/reflect.odin`

## Reflection reads synchronized storage through a shared pointer

The checker accepts both reads below. Directly reading `r.value` or taking `&r.value` reports L0722. Outside the declaring package a plain access to a [synchronized field](../design.md#synchronized) requires exclusive access to the record. A plain read of [`Atomic.value`](../../core/sync/api.loki#L40) can race with a concurrent atomic write.

```loke
package main;
import "core:sync";
peek :: proc(r: ^sync.Atomic(int)) {
    foreach ($f in fields_of(sync.Atomic(int))) {
        _ = f.get(r);
        _ = f.pointer(r)^;
    }
}
main :: proc() {}
```

[Ordinary selection](../../src/check_expr.odin#L810) checks the capability used to reach the record. [Descriptor operations](../../src/reflect.odin#L387) check packing and then bind the field. Share the [exclusive access check](../../src/check_expr.odin#L857) and apply it to the input pointer before `get` makes its result read-only. Check both operations above for L0722 and keep `^mut sync.Atomic(int)` as the passing control. Preserve the declaring package's exemption.

## Passing a descriptor across packages allows private field access

The declaring package can [reflect its private fields](../design.md#compile-time-reflection). The importer still needs [permission to read or write them](../design.md#exported-names). The checker accepts both operations below. Replacing them with `_ = r.hidden;` and `r.hidden = 2;` gives L0471 at both uses.

```loke
// model/model.loke
package model;
import "base:meta";
@(public) Record :: struct { hidden: int }
@(public) all :: proc() -> [1]meta.Field { return fields_of(Record); }
```

```loke
// main.loke
package main;
import "./model";
main :: proc() {
    r: model.Record = {};
    foreach ($f in model.all()) {
        _ = f.get(&r);
        f.pointer(&mut r)^ = 2;
    }
}
```

[Descriptor creation](../../src/reflect.odin#L137) checks visibility in the producer's package. [Consumption](../../src/reflect.odin#L370) checks owner identity and slot bounds alone. Apply [`require_visible_field`](../../src/impl.odin#L874) in the consumer after resolving the field and before checking packing or synchronization. Add a two-package rejection test alongside the [existing visibility case](../../tests/pkg/reflect_visibility/main.loke#L19), which reflects directly in the importer.

## Structure and cost

- Iterate `info.fields` once in [`fields_descriptor_array`](../../src/reflect.odin#L134), skipping [padding](../../src/types.odin#L197) and invisible fields together. [`named_fields`](../../src/types.odin#L249) counts non-padding fields and, for padded records, allocates a filtered slice in the semantic arena. The descriptor builder already owns a compact output array. Keep the physical `sym.index` and the owner's type ID so filtering cannot retarget access.
- The [two classification predicates](../../src/reflect.odin#L54) repeat the same traversal through distinct types and fixed arrays. Peel those layers in one helper and keep the two terminal tests. An [iteration adapter](../../src/iteration_adapters.odin#L110) can carry the descriptor flag without being a foldable reflection value. Keep the [visited set](../../src/reflect.odin#L84) for the separate walk through arbitrary record and procedure components.
- Keep the [shared enum traversal](../../src/reflect.odin#L163) and ordered descriptor arrays. Both enum queries need declaration order and differ only in payload. Union construction already delegates to the [ordinary constructor](../../src/reflect.odin#L430), keeping payload conversions in one place.

## Verification

Reviewed the complete file in the working tree based on `d4668d7d`. Windows `lokec -doc` accepted both examples and the mutable pointer control. The direct accesses produced the diagnostics above. These checks exercised diagnostics only. No concurrent program was run or performance change measured.
