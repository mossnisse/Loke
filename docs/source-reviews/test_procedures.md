# Review of `src/test_procedures.odin`

## An omitted test can make an ordinary program panic

Save this as `case.loke`, build it with `lokec case.loke -o case.exe` on Windows and run the executable.

```loke
package main;
@(move_only) Held :: struct { id: int }
impl Held {
    release :: hook(drop) proc(self: inout Held) {
        if (self.id != 0) { panic("test-only drop"); }
    }
}
remember :: proc($T: type) { x: thread_local Held = {id = 1}; }
@(test) t :: proc() {
    Local :: struct {}
    m: map[int]Local = {};
    remember(type_of(m.values()));
}
main :: proc() {}
```

The empty `main` should finish normally. Instead the program panics with `test-only drop` and exits with status 3. Replacing `m.values()` with `m` gives status 0. The guard keeps the [zero value](../design.md#zero-values) inert. The [test procedure rules](../design.md#test-procedures) confine generic instances on test-local types to the test build.

The [omission walk](../../src/test_procedures.odin#L131) visits a generic argument's [type parts](../../src/types.odin#L349). For a [map view](../../src/iterate.odin#L315) those are just a raw pointer. A [map iterator](../../src/iterate.odin#L286) adds an integer cursor. Neither field reveals `Local`. The source map and yielded type live in `info.key` and `info.element`. Missing them allows both the [thread-local global](../../src/emit_llvm_runtime.odin#L246) and its [cleanup](../../src/emit_llvm_runtime.odin#L335) into the ordinary executable even though nothing calls `remember`.

Use the existing [type_components](../../src/types.odin#L400) traversal for this walk. It includes both metadata fields, so even `m.keys()`, which yields plain integers, reaches the map's test-local value type. Keep the special handling for dynamic interfaces. Extend the [generic omission fixture](../../tests/pkg/test_locals_reach_generics/main.loke#L23) with map views and iterators. Check that the ordinary executable and a dependency's tests in a root test build contribute no such cleanup, while a test build of the defining package retains it.

## Repeated dynamic interface arguments multiply the walk

The [dynamic interface branch](../../src/test_procedures.odin#L139) recursively visits all arguments, but [type_walk_enter](../../src/types.odin#L334) never records `.Dyn`. Consider `Pair :: interface($Self: type, $A: type, $B: type) { slot show: proc(self) -> int; }` and a chain from `V0 :: int;` through `V1 :: dyn Pair(V0, V0);`, `V2 :: dyn Pair(V1, V1);` and so on. In an ordinary generic instance on `V6`, a complete traversal follows 64 paths to `int` through six distinct views. Each further level doubles the path count. The six-level example compiled with `-emit-ll`. The counts follow from the recursion.

Include `.Dyn` among the branching kinds recorded in the existing visited set, or mark just these views locally. Preserve one set across symbols and types. The [generic type regression](../../tests/run/deep_generic_type_names.loke#L8) uses the same repeated argument pattern with records, whose IDs are already tracked. Add a dynamic variant and check visit counts on a short chain.

## Structure and cost

- Replace [the outer validation loop](../../src/test_procedures.odin#L8) with the existing [active declaration iterator](../../src/check.odin#L381) at the [call site](../../src/check.odin#L319). Make `check_test_declaration` package-private for that call. Keep [collection](../../src/test_procedures.odin#L66) separate. Validation covers every package and build, whereas [session finalization](../../src/session.odin#L153) collects only root tests after a successful check. The ordered symbol array matches [entry dispatch](../../src/emit_llvm_entry.odin#L125) and [the runner](../../src/test_runner.odin#L21).
- Keep [attribute-based identification](../../src/test_procedures.odin#L59). The [file-scope condition fixture](../../tests/err/test_procedures.loke#L58) needs it before signatures settle. The common [fallible result rule](../../src/check.odin#L518) already covers both tests and `main`. Parameter checks, foreign conventions and by-reference returns overlap with [entry validation](../../src/check.odin#L489), but the permitted `i32` return, export rule and diagnostics differ. A second entry abstraction would save little.

## Verification

Reviewed all 153 lines at `12503f56` and built a fresh Windows compiler. The panic and direct-map control were run as native executables. A second probe printed `main` followed by the omitted instance's drop message, and only `main` with the direct map. LLVM IR retained the global and drop call with `values()`, `keys()`, `entries()` and `iter()`. Additional test builds checked a test named `main`, an invalid defaulted parameter and a reference via `type_of`. No Linux execution or performance measurement was performed.
