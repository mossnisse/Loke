# Review of `src/layout.odin`

Reviewed at `a88166a4`. Verification used focused `lokec.exe -emit-ll` probes and source inspection.

## Findings

### P2. Unused unions can bypass the maximum layout size check

The canonical layout pass rejects a union whose aligned payload and tag exceed `MAX_LAYOUT_SIZE`. The declaration pass measures individual struct fields and procedure signatures, but it does not measure a declared union. LLVM lowering calls `union_layout` directly, which can build the shape without the size check in `compute_layout`. The result is a declared LLVM type larger than the compiler supports. Validate the complete layout of a successfully resolved type declaration after checking finite size, preserving field-specific diagnostics. Make emission consume the validated shape. The same declaration change would catch unused aliases and distinct types over oversized arrays. [Size limit](../../src/layout.odin#L122), [declaration checks](../../src/check_types.odin#L10), [shape calculator](../../src/union.odin#L237), [LLVM union definition](../../src/emit_llvm_union.odin#L29), [union layout contract](../compiler-architecture.md#union-layout).

```loke
package main;
Big :: union { a: [9223372036854775807]u8, b }
main :: proc() {}
```

The compiler emits `%union.Big.73 = type { i8, [9223372036854775806 x i8], i8 }`, totaling `9223372036854775808` bytes. Adding `SIZE :: size_of(Big);` reports `L0364`. As controls, a struct exceeding the same limit is rejected, and a struct whose fields total exactly `9223372036854775807` bytes is accepted. `Big :: [9223372036854775807]u16;` and `Big :: distinct [9223372036854775807]u16;` also pass without a layout query. These are inconsistencies in enforcement of the compiler's size limit.

### P3. Reuse the layout entry when a caller needs both size and alignment

`type_size` and `type_align` each call `compute_layout` and then look up the same `Type_Info` again. Arrays, distinct types, unpacked fields, and union payloads commonly call both. Return the entry from the layout computation and let those paired callers read both fields from it, keeping the existing zero-size and one-byte-alignment recovery defaults. Scalar layout can read `info.bits` directly in the branch that already excludes distinct types. This removes repeated type-store lookups and cache-state checks without changing the table. [Layout queries](../../src/layout.odin#L6), [scalar and aggregate cases](../../src/layout.odin#L96), [union payload walk](../../src/union.odin#L251).

### P3. Failed layout probes can strand permanent offset rows

`compute_layout` allocates field offsets in the semantic arena before it knows the layout fits. Overflow discards the row, and a speculative diagnostic resets the cache state so later probes can allocate it again. A parent record can also publish offsets computed after a child reported an error, then reset its state. Keep offsets in scratch until a result can be cached or reuse a row on retry, preserving the existing diagnostic rollback. Measure generated records and repeated failed probes before trading extra copying on the successful path for lower retained memory. [Speculative cache reset](../../src/layout.odin#L72), [offset construction and publication](../../src/layout.odin#L127), [semantic arena](../../src/semantic.odin#L856).

## Structure and data choices

The per-type layout cache gives constant-time size, alignment, and indexed offset queries after computing each layout. A flat offset slice matches the declaration-ordered field list and supports both reflection and emission without a second index. Checked arithmetic is needed for arrays, field sums, and last-field padding. The layout pass should retain those checks and the early incomplete-record guard. The separate finite-size walk owns by-value cycle diagnostics, and union representation and foreign ABI classification have their own rules. The needed boundary change is to route complete type layouts through the same validated cache before emission. [Offset accessor](../../src/layout.odin#L18), [checked arithmetic](../../src/layout.odin#L28), [finite-size walk](../../src/check_types.odin#L43), [compiler source map](../compiler-architecture.md#checking-and-language-features), [record layout attributes](../design.md#record-layout-attributes).
