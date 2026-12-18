# Review of `src/union.odin`

## Separate constant folding from storage layout

The [payload check](../../src/union.odin#L573) recursively decides whether a
constant has a target byte image. Its account of the emitter is incomplete.
It handles arrays but skips SIMD vectors, and its comment rules out text
because text needs a relocation. The [byte writer](../../src/emit_llvm_const.odin#L355)
handles SIMD lanes and the [image selection pass](../../src/emit_llvm_const.odin#L420)
already handles text inside a union.

I ran the checkout's `lokec.exe` with `-emit-ll` on these two file-scope
initializers in separate programs. Both emitted IR successfully. This is a
discrepancy in the early folding criteria, with no demonstrated rejection.

```loke
U :: union { lanes: Simd(i32, 4), values: [4]i32 }
b: U = .lanes({1,2,3,4});
```

```loke
U :: union { text: string_view, empty }
b: U = .text("hello");
```

Before removing the predicate, test the [construction fast path](../../src/union.odin#L563)
with local constants, nested variants, and a pointer requiring relocation.
Identify which semantic constants really must wait for evaluation. Keep that
condition in the checker and leave byte layout to the emitter.

## Structure and cost

- [Inspection](../../src/union.odin#L685) repeats the conversion of a missing
  payload to `Unit`. Use [`payload_value_type`](../../src/union.odin#L346)
  as [construction](../../src/union.odin#L507) does. Keep `TYPE_VOID` in the
  stored declaration so callers can distinguish the two spellings.
- [Widening](../../src/union.odin#L395) and its [diagnostic](../../src/union.odin#L446)
  both walk the source and search destination labels, then compare payloads.
  Return the first incompatible source index and destination index (missing
  or mismatched) from one walk. Keep [single-tag remapping](../../src/union.odin#L406)
  available to the [evaluator](../../src/eval.odin#L581) and
  [emitter](../../src/emit_llvm_union.odin#L132). A full comparison costs
  O(source count × destination count). Measure wide, reordered unions before
  adding a permanent lookup table to every type.
- Keep the [ordered variant slices](../../src/union.odin#L48) and
  [constructor cache](../../src/union.odin#L619). A tag indexes the slices
  directly, and two labels carrying the same type still need distinct
  constructors. The [deferred zero check](../../src/union.odin#L145) also
  earns its place. It compacts pending work in place while incomplete records
  acquire their fields.
