# Review of `src/switch.odin`

## Different types match at runtime

Save this as `case.loke`, build with `lokec case.loke -runtime=runtime` from the repository root and run the executable.

```loke
package main;
f :: proc() -> int {
    switch (type_of(1)) {
    case type_of(true): return 1;
    default: return 0;
    }
}
X :: f();
main :: proc() -> i32 { return i32(10 * X + f()); }
```

The Windows executable returned **1**. The tens digit records the compile-time result of 0 and the units digit records the runtime result of 1. The types differ, so both calls should yield 0 if the switch is accepted. Replacing `type_of(true)` with `type_of(2)` gave 11 as expected. A bare type name in the case gave L0426.

The [subject check](../../src/switch.odin#L34) accepts [compile-time type equality](../../src/operators.odin#L1198). A [case written as a call](../../src/switch.odin#L126) bypasses the type syntax diagnostic. The [evaluator](../../src/eval_stmt.odin#L946) can [compare type identities](../../src/const_ops.odin#L533), but the [emitted test](../../src/emit_llvm_stmt.odin#L955) becomes `icmp eq i64 0, 0` in the output of `lokec case.loke -emit-ll`.

Enforce the [compile-time restriction on `type`](../design.md#type-and-typeid) using the resolved subject type. Diagnose a switch that would pass `type` operands to runtime equality. If the language supports these constant tests in runtime procedures, fold them by type identity before emission. Test both examples above and the bare-name spelling. Keep runtime `typeid` comparisons available.

## Enum coverage can lead to unreachable code

```loke
package main;
E :: enum { A, B }
impl E { eq :: operator(==) proc(a, b: E) -> bool { return false; } }

f :: proc(x: E) -> int {
    switch (x) {
    case .A: return 1;
    case .B: return 2;
    }
}
main :: proc() { _ = f(.A); }
```

`lokec case.loke -emit-ll` accepted this program. The [checker marks members by backing value](../../src/switch.odin#L147) and [treats the switch as exhaustive](../../src/switch.odin#L77). Both emitted tests [invoke the enum's equality operator](../../src/emit_llvm_equality.odin#L123). Both return false, even for the valid input `.A`. The [fallback for exhaustive switches](../../src/emit_llvm_stmt.odin#L706) leads to [LLVM `unreachable`](../../src/emit_llvm_stmt.odin#L734), giving undefined behavior.

[Exhaustive switch](../design.md#exhaustive-switch) promises that a case runs. The [comparison rules](../design.md#comparison-operators) give no guarantee that a user operator returns true for identical members. Resolve this before using coverage to prove termination. If enum switches use ordinary equality, require a default when an enum supplies its own equality. If they match by member identity, implement that comparison in both evaluation and emission. Add this case and a version with an explicit default alongside the [enum equality test](../../tests/run/enum_own_equality.loke#L8).

## An untyped nil reaches emission

```loke
package main;
main :: proc() { switch (nil) { case nil: default: } }
```

`lokec case.loke -doc` succeeded. `lokec case.loke -emit-ll` failed with L0405 because `untyped nil` has no backend representation. Using `rawptr(nil)` as the subject succeeded. Removing `case nil:` also let the untyped subject through emission.

A bare [`nil`](../design.md#zero-values) has no [default type](../../src/types.odin#L176). The [switch checker](../../src/switch.odin#L46) ignores the [failed conversion](../../src/check_expr.odin#L1910) and continues with the original untyped subject. Use [`inferred_type`](../../src/check_expr.odin#L1898) for the existing L0310 diagnostic and return `Flow_Info{}` on conversion failure. Check both case lists, retain the typed control and preserve the [suppression of a secondary missing-return error](../../tests/err/switch_subject_cascade.loke#L3).

## Default cases need a specification decision

The [switch examples](../design.md#switch-statement) show integer and range cases without defaults. The written exhaustiveness rule singles out enums and unions. The [checker](../../src/switch.odin#L172) requires a default for every other subject, as the [integer fixture](../../tests/err/switch_cases.expected#L7) explicitly expects. Both `switch (1) { case 1: }` and `switch (true) { case true: case false: }` produced L0366. Resolve whether ordinary switches may finish without selecting a case. If allowed, model that path as falling through and update the fixture. If the default is required, document that choice and complete the examples.

## Structure and cost

- Keep [shared variant checking](../../src/switch.odin#L265) for ordinary switches and [generated dispatch](../../src/expand.odin#L620). The [place-binding predicate](../../src/switch.odin#L256) already gives the [evaluator](../../src/eval_stmt.odin#L749) and [emitter](../../src/emit_llvm_stmt.odin#L788) a common rule. Keep the distinction between dense variant indices and enum symbol IDs when tracking coverage.
- [Enum coverage](../../src/switch.odin#L176) and [union coverage](../../src/switch.odin#L485) collect every missing name, including formatting every union label. The [diagnostic](../../src/switch.odin#L98) prints at most three. Share a small collector with three slots and a flag for a fourth miss. Stop there and format only the displayed names. Preserve declaration order and test three and four omissions.
- The [integer set](../../src/switch.odin#L155) avoids a scan for generated integer switches. For `n` distinct string constants the remaining loop performs `n(n-1)/2` comparisons. Allocate [the other constants buffer](../../src/switch.odin#L63) on first use. If large generated string switches are common, measure a separate map keyed by string contents. Keep the comparison fallback for values whose language equality differs from a simple key comparison.
- [Pattern conversion](../../src/switch.odin#L216) allocates a field slice even for a single binding. The [caller](../../src/switch.odin#L201) copies just the name and reference flag and discards that slice. Extract the argument check, store the single binding directly and allocate fields only for multiple bindings. Preserve the existing diagnostic and recovery for a bare `&`.

## Verification

Reviewed all 493 lines at `12503f56` against the linked rules, callers and fixtures. Built a fresh Windows compiler with Odin. Ran the two type comparison executables and checked emitted LLVM for the differing types and the custom enum equality case. The latter was inspected only, since executing its reachable `unreachable` would give no reliable result. Checked the nil and default cases with the compiler. No performance measurements, full test suite or Linux runs were part of this file review.
