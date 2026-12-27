# Review of `src/panic_free.odin`

Reviewed at `9a928d60`. The focused probes used `lokec.exe probe.loke -emit-ll -o probe.exe` with compiler build `2450a260e`, whose `src` tree matches the reviewed revision. Verification covered diagnostics and emitted LLVM IR.

## Confirmed specification gaps

### P1. An overloaded unary operator can skip the unwind check — fixed

`expr_cannot_panic` accepts unary negation on a floating-point scalar without inspecting operator resolution. A distinct floating-point type can resolve `-` to a user procedure that panics. The same predicate supplies both the statement-level and operation-level answers, so the latter also misses this call when it follows a move. Check `.User_Operator` before applying unary built-in rules. Built-in unary expressions and `&` do not require a `.Builtin_Operator` resolution tag. [Unary classification](../../src/panic_free.odin#L178), [operator checking](../../src/check_expr.odin#L1147), [call lowering](../../src/emit_llvm_expr.odin#L408), [defer statement](../design.md#defer-statement).

```loke
package main;
import "core:fmt";

Meters :: distinct f64;
impl Meters {
    negate :: operator(-) proc(value: Meters) -> Meters { panic("negation"); }
}
probe :: proc(value: Meters) {
    dst: Meters;
    defer fmt.println(f64(dst));
    dst = -value;
}
main :: proc() { probe(Meters(1)); }
```

The probe emits LLVM IR with a call to `Meters.negate` before the store to `dst`. Replacing `-value` with the equivalent direct call `Meters.negate(value)` reports `L0500` because `dst` has no value when the defer runs.

### P1. An implicit array-element copy can panic after a move the unwind check misses — fixed

The statement-level classifier retains the unwind path at the start of the return. The operation classifier treats fixed-array construction as unable to panic after its operands. LLVM clones a designated range's repeated elements immediately after evaluating the element, so the unwind can reach a pending `errdefer` with an earlier move already complete. Link the unwind at the implicit copy site in the lifecycle walk, after evaluating the element and before the next one. Use the same element copy condition and type as lowering, including allocating clones. [Composite classification](../../src/panic_free.odin#L146), [composite CFG walk](../../src/cfg.odin#L2003), [range copy lowering](../../src/emit_llvm_expr.odin#L361), [fixed arrays](../design.md#fixed-arrays), [defer statement](../design.md#defer-statement).

```loke
package main;
import "core:fmt";

Problem :: enum { Failed }
Tagged :: struct { items: [dynamic]int }
impl Tagged {
    duplicate :: hook(copy) proc(self, allocator: Allocator) -> Result(Tagged, Allocator_Error) {
        panic("range clone");
    }
}
probe :: proc() -> Result([2]Tagged, Problem) {
    items := [dynamic]int{1};
    errdefer fmt.println(items.len());
    return .ok([2]Tagged{0 ..< 2 = Tagged{move(items)}});
}
main :: proc() { _ = probe(); }
```

The probe emits the call to `Tagged.duplicate` and accepts the deferred read of `items`. Replacing the range with `Tagged{move(items)}, Tagged{}` also compiles and emits no call to the copy hook. In that case the move is followed by a successful return and the `errdefer` is discarded.

### P3. Signed division and remainder with safe constant divisors get unwind edges — fixed

The unsigned check rules out every signed integer divisor, including `2` for division and `-1` for remainder. A signed quotient can overflow with a divisor of `-1`. Integer remainder with a nonzero constant cannot overflow. Accept a nonzero constant for remainder and a nonzero constant other than signed `-1` for division. [Divisor classification](../../src/panic_free.odin#L205), [integer operators](../design.md#integer-operators), [defer statement](../design.md#defer-statement).

```loke
package main;
import "core:fmt";

probe :: proc(value: int) {
    dst: int;
    defer fmt.println(dst);
    dst = value / 2;
}
main :: proc() { probe(7); }
```

Both `value / 2` and `value % -1` report `L0500`. The control `dst = value` compiles. The potentially panicking control `dst = value / -1` reports `L0500`.

## Simplification and boundaries

- [L38](../../src/panic_free.odin#L38) — **shrink.** Scan declaration bindings once. For each present initializer, classify a whole-local move once and let it bypass the scalar and expression requirements. Preserve scalar-only declarations without initializers and the existing conservative answer for mismatched arity.
- [L173](../../src/panic_free.odin#L173) — **shrink.** Route field and dereference expressions through `expr_cannot_panic_operand` after the scalar-value check. That helper already implements both identical cases. Keep the scalar gate for value reads and the separate address-only path for places.
- [L132](../../src/panic_free.odin#L132) and [L159](../../src/panic_free.odin#L159) — **shrink.** Factor unary and binary operator rules into a shared operation-level predicate, then have the whole-expression check recurse into operands. The current operation check re-walks operands and can attribute a child operation's panic to the parent after those operands have finished. Keep the whole-statement proof and the CFG's in-order unwind placement separate. Use the composite walk's existing element order to place edges for implicit copies. [Unwind placement](../../src/cfg.odin#L411), [expression walk](../../src/cfg.odin#L1826).
- **Cache and ownership boundary.** The flow graph's node-pointer map avoids rescanning nested statements for each compound ancestor. Keeping it per graph ties cached answers to one checked body and avoids adding mutable metadata to every AST node. Leaf checks remain cheap and uncached. Keep operator and lifecycle facts in the checked compiler model and keep CFG edge placement in `cfg.odin`. [Cache lookup](../../src/panic_free.odin#L12), [cache lifetime](../../src/cfg.odin#L223), [conditional unwind construction](../../src/cfg.odin#L728).

Net reduction from the declaration and place changes is about five lines. The shared operation predicate needs an implementation before estimating its net reduction.
