# Review of `src/eval_stmt.odin`

## Confirmed specification gaps

### P2. Switch bindings over dynamic-array and map elements lose payload identity — fixed

`eval_frame_place` rejects every index whose operand is not a fixed array. A read-only pattern switch over such an index then takes the value path, and `eval_bind_case_payload` copies the payload into fresh storage. Switch bindings over places must name the stored payload during compile-time evaluation. Extend the evaluator's place selection to recognize addressable dynamic-array and map elements, handling their storage through the existing `eval_place` lookup. The place test also serves borrowed `foreach` and union argument expansion, so check both when changing it. [Switch selection](../../src/eval_stmt.odin#L633), [payload binding](../../src/eval_stmt.odin#L705), [place test](../../src/eval_stmt.odin#L754), [index lookup](../../src/eval.odin#L1178), [Switch ownership](../design.md#switch-ownership).

```loke
package main;

Value :: union { num: int, empty }
probe :: proc() -> bool {
    slots := [dynamic]Value{.num(1)};
    switch (slots[0]) {
    case .num(first):
        switch (slots[0]) {
        case .num(second): return &first == &second;
        case .empty: return false;
        }
    case .empty: return false;
    }
}
RESULT :: probe();
main :: proc() { static_assert(RESULT); }
```

The static assertion should pass. It fails with `L0387` for the dynamic array and for `map[int]Value{0 = .num(1)}`. The fixed-array control `[1]Value{.num(1)}` passes.

### P2. Deterministic user iterators are rejected during compile-time execution — fixed

The `.Protocol` branch rejects the loop without running its checked `iter` or `next`. The same procedure emits runtime IR when `RESULT` is removed. Compile-time procedures allow ordinary control flow and calls on their executed path. This iterator uses only evaluator-owned locals and integer arithmetic. Reuse the checked protocol selection and the evaluator's ordinary call machinery, charging each iteration to the existing step budget. Preserve the rejection of map iteration, whose order is unspecified. [Compile-time dispatch](../../src/eval_stmt.odin#L426), [runtime protocol loop](../../src/emit_llvm_iteration.odin#L549), [Iteration protocol](../design.md#iteration-protocol), [Compile-time procedure evaluation](../design.md#compile-time-procedure-evaluation).

```loke
package main;

Cursor :: struct { left: int }
impl Cursor {
    next :: proc(self: inout Cursor) -> Option(int) {
        if (self.left == 0) { return .none; }
        self.left -= 1;
        return .some(self.left);
    }
}
Counter :: struct { count: int }
impl Counter {
    Element :: int;
    Iterator :: Cursor;
    iter :: proc(self: ^) -> Cursor { return Cursor{self.count}; }
}
probe :: proc() -> int {
    total := 0;
    foreach (n in Counter{3}) { total += n; }
    return total;
}
RESULT :: probe();
main :: proc() { assert(probe() == 3); }
```

`RESULT` should equal `3`. The compiler reports `L0341` at the loop during evaluation.

## Simplification and structure

- **P3. Release the destructuring buffer after binding locals.** `eval_destructure` allocates a scratch slice of `Eval_Value` records. The assignment caller deletes that slice after use, while the declaration caller leaves it charged until the evaluation ends. Once each bound value is copied into its own slot, the slice of records can be freed without touching their payloads. Add the same deferred delete in `eval_local_decl`, so repeated destructuring declarations stop accumulating this scratch storage. [Declaration caller](../../src/eval_stmt.odin#L159), [buffer allocation](../../src/eval_stmt.odin#L215), [assignment caller](../../src/eval_stmt.odin#L243).
- **P3. Use one pair of comparisons for evaluator range tests.** A switch range case and the `in` expression both use the lower bound and choose `<` or `<=` from the upper bound's inclusion. Share a small predicate over the already evaluated values if both paths can keep their diagnostic context. Each caller can continue evaluating its operands in its existing order, and a switch case can still avoid allocating a `Range` record. [Switch range case](../../src/eval_stmt.odin#L823), [membership predicate](../../src/eval_containers.odin#L408), [Ranges](../design.md#ranges).
- Keep the prepared-destination array and write phases. They preserve right-hand evaluation order and allow a map insertion to wait until the write, whereas a single-pass assignment would interleave preparation with mutation. The LIFO defer list and its scope marks fit nested statement evaluation, including `when` bodies that register defers in their enclosing scope. Built-in `foreach` traversals already share per-step binding and flow handling. The range loop's arbitrary-precision offsets avoid overflowing an endpoint such as `u8(255)`, and text decoding advances only when a loop reaches the next rune. [Assignment staging](../../src/eval_stmt.odin#L271), [defer stack](../../src/eval_stmt.odin#L12), [range traversal](../../src/eval_stmt.odin#L472), [text traversal and shared step](../../src/eval_stmt.odin#L539), [Evaluation order](../design.md#evaluation-order).

## Verification

The workspace `lokec.exe -emit-ll` reproduced both gaps and accepted their controls. The `eval_dispatch` cleanup was edited in the workspace during review. The reported findings cover the other paths and the compiler probes used the existing executable.
