# Follow-up review of `src/optional.odin`

Reviewed the complete file at `9a928d60`, including fallible shape lookup, ownership checks, failure mapping, implicit success construction and fallback exits.

## P3. The repair suggested for `return nil` can itself fail — fixed

`report_returned_nil` prints a bare failure selector for every fallible result. For a failure variant carrying an integer, that selector needs an argument. Running the following file through `lokec.exe probe.loke -emit-ll` produced L0310 recommending `.err` in the first procedure and L0425 requiring `.err(value)` in the second. Both inputs should still be rejected. Choose the suggested spelling using the failure variant’s payload, retaining the bare form for payloadless and Unit cases. The existing negative tests exercise `Option`, where the bare suggestion is correct. [Diagnostic](../../src/optional.odin#L482), [variant construction](../design.md#constructing-a-variant), [existing coverage](../../tests/err/success_returns.loke#L27).

```loke
package main;
first :: proc() -> Result(rawptr, int) { return nil; }
second :: proc() -> Result(rawptr, int) { return .err; }
main :: proc() { _ = first(); _ = second(); }
```

## Previously reported issues

Source inspection confirmed all four earlier findings still apply. The shared target check omits the result mode. Bare propagation accepts conversions that its LLVM and evaluation paths implement only in part. The replacement probe tests type-only assignability for a checked expression. A mapper goes through ordinary call checking, which admits a borrowed argument while the specification describes a move parameter. The earlier report contains a separate reproduction for each finding. [Prior findings](optional.md#confirmed-specification-gaps), [failure operand specification](../design.md#the-failure-operand).

## Simplification, algorithms and boundaries

- Resolve the destination shape once before dispatching bare and explicit propagation. That gives the missing result-mode check one home. Ordinary return conversion already handles the scalar-to-vector case. Sharing that conversion would eliminate the backend-specific gap while preserving failure-path ownership and cleanup. [Dispatch](../../src/optional.odin#L134), [LLVM conversion](../../src/emit_llvm_expr.odin#L804).
- Defer expression-form classification until a return can wrap its payload. Currently every ordinary return runs `return_target`, which recursively visits conditional branches, even though its answer cannot change an ordinary result’s handling. Preserve classification for fallible returns that need variant-specific diagnostics. Move the success-label lookup into the mismatch branch that actually formats it. [Classification and checking](../../src/optional.odin#L389).
- Keep the fixed-size `Fallible` record. Designation fixes the number of variants at two and both payloads are available with indexed reads. Likewise, appending an ordinary synthetic return only when control can fall through keeps later passes on a single return representation. [Designation](../../src/union.odin#L192), [shape lookup](../../src/optional.odin#L20), [fallthrough caller](../../src/check.odin#L2035).
