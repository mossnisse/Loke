# Review of `src/variadic_lend.odin`

## Use the checked spread type after argument checking

[Spread selection](../../src/variadic_lend.odin#L42) needs conversion rules during overload ranking and argument checking. A fixed array, a dynamic array and a slice can all lend elements. Once [checking succeeds](../../src/check_calls.odin#L1442), the operand already has the selected slice type. [Provenance](../../src/variadic_lend.odin#L92) and [LLVM emission](../../src/emit_llvm_calls.odin#L536) still repeat the selection, including two [assignability checks](../../src/conversions.odin#L25) and a [slice interning lookup](../../src/slice.odin#L13) for a lending spread.

For checked operands, compare the slice element with the pack pointer's pointee. The emitter can take the element directly from the checked slice. Keep the full selection for [ranking](../../src/overload.odin#L359) and for any path that handles an unsuccessful check. Verify the checked type survives provenance lowering before changing that caller. Exercise [arrays, slices, pointer spreads and mixed packs](../../tests/run/variadic_lent_pack.loke#L46), including mutable slices.

## Avoid rediscovering the pointee

Both [ranking](../../src/overload.odin#L354) and [passing](../../src/variadic_lend.odin#L66) already know the pointee when they call [variadic_lend_accepts](../../src/variadic_lend.odin#L27). Pass it alongside the element and drop the repeated pointer lookup and `!lends` guard. Preserve the priority of a direct pointer argument and the exclusion of `nil`. The [dispatcher](../../src/erased.odin#L85) also handles ordinary and borrowed pointer elements. Its comment describes only the erased view case.

## What to keep

The [two-field lending description](../../src/variadic_lend.odin#L102) supports both [escape analysis](../../src/provenance_call_walk.odin#L231) and [result checks](../../src/variadic_lend.odin#L146) without another per-parameter table. The depth mask matches the [summary representation](../../src/result_summary.odin#L21). Keep the distinction between the borrowed pointer and what its pointee holds. The latter can survive the call under [Variadic parameters](../design.md#variadic-parameters), as the [temporary result case](../../tests/run/result_through_temporary_pointer.loke#L16) illustrates.

Check the [single spread forwarding decision](../../src/check_calls.odin#L1320) and [spawned calls](../../src/parallel.odin#L585) for the same opportunity. The forwarding path can also run after a failed argument check.

The variadic lending example and its [overload cases](../../tests/run/variadic_lent_pack_overloads.loke) matched their expected output. No confirmed correctness defect surfaced. The savings have not been measured.
