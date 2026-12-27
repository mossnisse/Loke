# Review of `src/optional.odin`

Reviewed at `9a928d60`. The focused probes used `lokec -version` output `0.10.0 (v0.10.0-191-g2450a260e)`. The two revisions have identical `src` trees. Each probe was saved as `probe.loke` and compiled with `lokec.exe probe.loke -emit-ll -o probe.exe`. Verification covered checker diagnostics and emitted IR.

## Confirmed specification gaps

### P1. Bare `or_return` can return a value through an `inout` result — fixed

`or_return_target` validates the result's underlying union but omits `k.result_inout`. The explicit failure-operand path passes its synthesized `return` through the usual result-mode check. The bare path bypasses that check and writes a union value into the result slot reserved for an address. Reject `inout` in the shared target check and test bare propagation from a procedure returning an `inout` union. [Target check](../../src/optional.odin#L275), [ordinary return check](../../src/check_stmt.odin#L1493), [LLVM failure return](../../src/emit_llvm_expr.odin#L935), [inout results](../design.md#inout-results).

```loke
package main;
failed :: proc(o: Option(int), dst: inout Option(int)) -> inout Option(int) {
    _ = o or_return;
    return inout dst;
}
main :: proc() { dst: Option(int) = .some(7); _ = failed(.none, inout dst); }
```

The probe exits zero. The result slot is `alloca ptr`, but the failure block copies a 16-byte `Option(int)` into it before loading the slot as a pointer. The checker should diagnose the value return.

### P2. Bare `or_return` emits ill-typed IR for an assignable SIMD failure payload — fixed

The checker uses `assignable`, which allows a scalar to fill a SIMD vector. Bare propagation has a private conversion path in LLVM and a separate one in compile-time evaluation. The IR path passes the scalar directly to the vector store. The compile-time path changes the payload's type and leaves its scalar representation intact. Reuse typed return conversion in both backends and cover scalar splatting during propagation. [Assignability check](../../src/optional.odin#L298), [LLVM conversion](../../src/emit_llvm_expr.odin#L804), [compile-time propagation](../../src/eval.odin#L1439), [SIMD vectors](../design.md#simd-vectors), [or_return operator](../design.md#or_return-operator).

```loke
package main;
fail :: proc() -> Result(int, i32) { return .err(5); }
widen :: proc() -> Result(int, Simd(i32, 4)) {
    n := fail() or_return;
    return .ok(n);
}
main :: proc() { _ = widen(); }
```

The probe exits zero and defines `%t12` with `load i32` before emitting `store <4 x i32> %t12`. A control returning `.err(n)` with a typed `i32` emits `insertelement` and `shufflevector` before the store. The compile-time path was inspected in source.

### P2. A named procedure assignable to a distinct failure type is misclassified as a mapper — fixed

The replacement probe uses type-only `assignable`. Named procedures can convert to a compatible distinct procedure type through the expression-aware predicate, as an explicit `.err(answer)` does. Use `expr_assignable` on the checked clone and preserve the existing mapper fallback for ordinary procedure values that require an explicit conversion. [Replacement probe](../../src/optional.odin#L256), [expression-aware conversion](../../src/conversions.odin#L96), [implicit conversions](../design.md#implicit-type-conversions), [failure operand](../design.md#the-failure-operand).

```loke
package main;
Answer :: distinct proc() -> int;
answer :: proc() -> int { return 7; }
discard :: proc() -> Result(int, int) { return .err(5); }
fail :: proc() -> Result(int, Answer) {
    n := discard() or_return answer;
    return .ok(n);
}
main :: proc() { _ = fail(); }
```

The probe reports `L0322`, `this procedure takes 0 arguments, found 1`. An explicit `return .err(answer);` in the same result type compiles.

### P3. A borrowing mapper is accepted by the ordinary call checker

The specification requires the mapper's `Callable` signature to take `move E`. The implementation synthesizes an ordinary one-argument call and accepts a mapper taking immutable `E`. The drop test explicitly covers that borrowing case, so settle the language rule before tightening the checker or changing the documented signature. [Synthesized mapper](../../src/optional.odin#L198), [failure operand](../design.md#the-failure-operand), [borrowing mapper test](../../tests/run/or_return_failure_operand_drops.loke#L22).

```loke
package main;
fail :: proc() -> Result(int, string) { return .err("failed"); }
map_borrowed :: proc(error: string) -> int { return error.len(); }
mapped :: proc() -> Result(int, int) {
    value := fail() or_return map_borrowed;
    return .ok(value);
}
main :: proc() { _ = mapped(); }
```

The probe exits zero and emits the call to `map_borrowed` on the failure path.

## Simplification and boundaries

- **shrink** Reuse `failure_assignment_borrows` inside the LLVM failure conversion where it repeats the same source and destination kind test. Keep the predicate shared with provenance so borrow analysis and lowering classify the same conversion. [Shared predicate](../../src/optional.odin#L16), [duplicate test](../../src/emit_llvm_expr.odin#L808), [provenance caller](../../src/cfg_provenance.odin#L1508).
- **shrink** Resolve the target in `check_or_return` before splitting into bare and explicit paths, then pass the resolved `Fallible` to either helper. Both paths currently start with the same `or_return_target` call and early failure. [Dispatch](../../src/optional.odin#L134), [explicit helper](../../src/optional.odin#L170), [bare helper](../../src/optional.odin#L294).
- **shrink** After fixing the conversion gap, have bare propagation use the same return-conversion machinery as a written failure return. The current backend-specific paths duplicate wrapping, result conversion, and early-return behavior already used for explicit failures. Preserve the address of a borrowed source when propagation forms a view, and preserve copy and cleanup order for places and temporaries. [Explicit failure return](../../src/optional.odin#L206), [bare LLVM path](../../src/emit_llvm_expr.odin#L924), [bare compile-time path](../../src/eval.odin#L1434), [return-escape analysis](../../src/cfg_provenance.odin#L1495).
- **shrink** Use the computed `expected` when checking the direct-result branch and compute the success label inside the mismatch branch that prints it. `check_returned_value` currently repeats the same choice condition and performs a variant-label lookup for every implicit success. [Result selection](../../src/optional.odin#L421), [label lookup](../../src/optional.odin#L452).
- **Data structures and boundary.** The two-variant protocol makes `Fallible` a small fixed record with constant-time tag and payload lookup. It is shared by the checker, evaluator, and emitter and earns its place. The speculative deep clone is needed while replacement-versus-mapping depends on expression checking, and the copied statement slice for an implicit final success gives all later passes an ordinary return. Keep both until an equivalent approach preserves that behavior. If splitting the file, move the success-return policy alongside statement return checking and leave the shared protocol with the fallibility operators. [Protocol](../../src/optional.odin#L8), [probe](../../src/optional.odin#L265), [implicit return](../../src/optional.odin#L322), [return checking](../../src/check_stmt.odin#L1456).

The small checker simplifications can remove roughly four lines. The larger conversion change needs an implementation before estimating the net reduction.
