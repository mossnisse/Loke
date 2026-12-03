# Review of `src/eval.odin`

## Findings

### P2. Compile-time map lookup reads the header before the key runs

[`eval_index`, lines 677–704](../../src/eval.odin#L677) takes a value snapshot of the map and passes its address to `eval_map_entry` after evaluating the key. An insertion by the key expression updates the original map's slice, so the lookup uses the old length and possibly the old backing storage. The existing dynamic-array branch and the runtime map emitter both retain the operand's place through index evaluation. Use the existing `eval_place` lookup for addressable maps as well as dynamic arrays, while preserving the map lookup path for temporaries. [Evaluation order](../design.md#evaluation-order) · [Runtime map lookup](../../src/emit_llvm_containers.odin#L849)

```loke
package main;
insert :: proc(m: inout map[int]int) -> int { m[1] = 9; return 1; }
probe :: proc() -> int { m := map[int]int{}; return m[insert(inout m)]; }
RESULT :: probe();
main :: proc() {}
```

The workspace `lokec.exe` reported `L0343` (`this key is not in the map`). `RESULT` should be `9`.

### P3. SIMD conversion retains temporary constant tables

[`eval_conversion`, lines 1891–1909](../../src/eval.odin#L1891) freezes vector operands into temporary constant tables. `convert_const` allocates another table for the converted lanes, and `value_from_const` copies the lane records into evaluator storage. Both table shells stay charged until evaluation ends, even in a loop where neither table is used again. The transmute path already frees comparable scratch tables after thawing. Release the SIMD table shells once their lanes have been read. Keep scalar payloads alive where the final value shares them, and handle table aliasing before extending cleanup to other aggregate types. [Conversion folding](../../src/const_ops.odin#L919) · [Transmute cleanup](../../src/eval.odin#L2005)

### P3. Frame cleanup lives after fallible call setup

[`eval_invoke`, lines 1708–1721](../../src/eval.odin#L1708) defers removing a pushed frame, but releases it only after the body runs. An early return from argument binding or result setup leaves the frame table, defer list, and frame record charged until the whole evaluator is destroyed. Put `pop` and `eval_release_frame` in one deferred block immediately after the successful push. The synthetic frame in union dispatch already uses that pattern. [Union dispatch cleanup](../../src/eval_stmt.odin#L736)

### P3. Equality comparison repeats procedure preparation

[`eval_compare`, lines 1020–1029](../../src/eval.odin#L1020) calls `ensure_proc_typed_for_eval` before invoking the selected equality overload. `eval_invoke` calls the same preparation helper and checks the result before execution. Let `eval_invoke` own the check, preserving the comparison's diagnostic context if needed. This removes a repeated lookup and the second commit and diagnostic-preservation scope. [Callee preparation](../../src/eval.odin#L137) · [Invocation](../../src/eval.odin#L1680)

## Structure and data choices

- The mutable evaluator value and frozen constant represent different lifetimes. Frame maps use resolved symbol IDs with stable slots, and the folded-table fast path avoids rebuilding a whole aggregate for a single field or element read. These structures serve their current callers. [Evaluator value and frame](../../src/eval.odin#L30) · [Folded-table access](../../src/eval.odin#L705)
- The tree walker already delegates scalar operation semantics to `const_ops.odin` and container mechanics to `eval_containers.odin`. Remove the repeated container-representation comment stranded above `eval_void`; the owning file documents that representation at its top. [Misplaced comment](../../src/eval.odin#L1135) · [Container file](../../src/eval_containers.odin#L1)

## Verification

Reviewed source, callers, and specification. Ran the focused map reproduction with the workspace compiler.
