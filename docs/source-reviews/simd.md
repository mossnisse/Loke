# Review of `src/simd.odin`

## A runtime lane hides other lanes that are invalid constants

The [lane-wise operator rules](../design.md#lane-wise-operators) require a compilation error for a constant negative count lane or a constant zero divisor lane. These four operations pass checking when `x` is a parameter.

```loke
package main;
f :: proc(x: i32) {
    v: Simd(i32, 2) = 2;
    _ = v << Simd(i32, 2){x, -1};
    _ = v / Simd(i32, 2){x, 0};
    v >>= Simd(i32, 2){x, -1};
    v %= Simd(i32, 2){x};
}
main :: proc() { f(1); }
```

Each second lane is known, including the [omitted lane that defaults to zero](../design.md#construction-and-conversion). [Aggregate folding](../../src/check_composite.odin#L540) stops at the first runtime element. Both the [negative count check](../../src/simd.odin#L177) and the [zero divisor check](../../src/check_expr.odin#L1429) require the entire right operand to have folded. Replacing just the occurrences of `x` inside the literals with `1` produces L0356 twice and L0319 twice.

Use one SIMD right-operand check for [binary expressions](../../src/simd.odin#L160) and [compound assignments](../../src/check_stmt.odin#L1137). Read folded aggregates directly, then handle a partially folded positional vector literal by inspecting its checked element expressions and any omitted tail. Skip unknown lanes and preserve the scalar zero check for scalar operands. No per-value tracking is needed beyond the literal. Extend the [constant-lane cases](../../tests/err/simd_constant_lanes.loke) with the example above and a valid control where only the runtime lane could fail.

## A replacement `core:simd` can produce ill-typed LLVM IR

The [bundled interface](../../core/simd/api.loki) restricts `any` and `all` to masks. The compiler also supports [replacing an import collection](../compiler-guide.md#import-collections). With this file in `custom/simd/simd.loke`, the [intrinsic checker](../../src/simd.odin#L384) accepts `Any` on integer lanes.

```loke
@(public)
package simd;
Fold :: enum u8 { Any, All }
f :: proc(v: Simd(i32, 2)) -> bool { return simd_reduce(v, Fold.Any); }
```

Import `"core:simd"` from a main package and call `_ = simd.f(Simd(i32, 2){1,2});` in `main`. With `-collection:core=custom -emit-ll`, the [mask conversion](../../src/emit_llvm_simd.odin#L133) emits a load of `<2 x i32>` followed by a truncation that treats the same value as `<2 x i8>`. The [evaluator](../../src/eval.odin#L984) also assumes boolean lanes. This requires a replacement package. The public bundled wrappers avoid it.

Validate the intrinsic arguments before binding them. Reuse the [positional arity check](../../src/check_builtin.odin#L245) before [indexing the arguments](../../src/simd.odin#L344). Require a vector, require a boolean mask for `Any` and `All`, and check equal vector types and a matching mask width for [select](../../src/simd.odin#L373). Add replacement-package cases alongside the [unknown fold fixture](../../tests/pkg_err/simd_unknown_fold/main.loke).

## Structure and cost

- Keep the distinction between [underlying vector representation and nominal operator eligibility](../../src/simd.odin#L76). Overload lookup needs the latter. The [operator lookup](../../src/operators.odin#L457) and [binary checker](../../src/simd.odin#L136) both choose a vector and its opposite operand. Share that selection while keeping materialization out of overload lookup. The [overload examples](../../tests/run/simd_operator_overloads.loke) cover both operand orders.
- Remove the second assignment of `v.resolution.kind` at [binary entry](../../src/simd.odin#L135) if the [caller](../../src/check_expr.odin#L1322) retains ownership of the default. Inline [`set_simd_const`](../../src/simd.odin#L223) at its two callers. It only forwards the result type to `aggregate_const`.
- Keep the contiguous constant arrays and linear lane scans. The [lane and byte limits](../../src/simd.odin#L56) cap the work at 64 elements, and source order gives a deterministic first failing lane. The [binary fold](../../src/simd.odin#L195) and [unary fold](../../src/simd.odin#L305) already share the scalar arithmetic rules. A general traversal abstraction would have to accommodate comparisons producing masks and arithmetic preserving the lane type.

## Verification

Reviewed all 428 lines at `88658ac4` and traced the checker, evaluator, LLVM emitter, and relevant fixtures. Built a fresh Windows compiler with `odin build src`. Both mixed and constant controls were checked with `-doc`. The replacement package passed `-doc` and `-emit-ll`. Inspected the emitted IR directly. No native program, full suite, or benchmark was run.
