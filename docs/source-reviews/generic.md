# Review of `src/generic.odin`

## Confirmed specification gaps

### P2. An unrelated compile-time parameter can freeze an inferred type too early — fixed

Before binding any explicit `$` parameter, `infer_parameter_argument` commits all held unfixed constants. In the example, `$flag: bool` commits `T = int` even though its type does not depend on `T`. The later `f64` argument then fails to match the repeated `$T`. The typed argument should determine `T` in either order. Commit held defaults when a dependent compile-time type or default actually needs them, preserving the documented left-to-right dependency rule. [Held constants](../../src/generic.odin#L1676), [explicit parameter binding](../../src/generic.odin#L1809), [inferred generic parameters](../design.md#procedures-with-inferred-generic-parameters).

```loke
package main;

sample :: proc(a: $T, $flag: bool, b: $T) -> T { return a; }
main :: proc() {
    x: f64 = 2.5;
    assert(sample(0, true, x) == 0.0);
}
```

`lokec.exe -emit-ll` reports `L0392` with a note that `f64` fails to match parameter 3. Swapping the typed and unfixed arguments compiles.

### P2. A `nil` argument blocks inference even when another argument supplies its type — fixed

`hold_unfixed_constant` excludes `nil`, so a bare `$T` parameter enters `match_type_pattern` and immediately fails when `default_type` returns no type. A `nil` argument should bind nothing and still convert when another argument binds `T` to a type that accepts `nil`. Keep the targeted diagnostic when no other argument supplies `T`. [Constant holding](../../src/generic.odin#L1676), [type pattern match](../../src/generic.odin#L1302), [inferred generic parameters](../design.md#procedures-with-inferred-generic-parameters).

```loke
package main;

sample :: proc(a, b: $T) -> bool { return a == b; }
main :: proc() {
    p: rawptr = nil;
    assert(sample(p, nil));
}
```

Both argument orders report `L0392`. The control with `proc(a: $T, b: T)` compiles as written, and a concrete `proc(a, b: rawptr)` also accepts the call. The single-argument rejection remains covered by the existing error test. [Untyped `nil` error test](../../tests/err/generic_nil_argument.loke#L6).

### P3. A compile-time parameter silently consumes a spread — fixed

`claim_argument` can claim a spread for a fixed parameter of a nonvariadic procedure. The compile-time binder reads its constant and removes the argument before the normal call binder sees the spread. `..` needs a variadic parameter. Reject it before removing a compile-time argument, keeping the existing rule that a spread starts the pack in a variadic signature. [Argument selection](../../src/generic.odin#L2008), [constant argument binding](../../src/generic.odin#L2089), [variadic parameters](../design.md#variadic-parameters).

```loke
package main;

count :: proc($n: int) -> int { return n; }
main :: proc() { assert(count(..7) == 7); }
```

The workspace compiler emits IR. Removing `$` from the parameter declaration reports `L0371`, as expected for a nonvariadic call.

## Simplification and structure

- **P3. Reuse the written generic binding order across inference.** `names_poly_parameter_in` rebuilds `signature_poly_names` for each contextual argument, and successful inference walks the same signature again for canonical ordering. Collect the written names once per template if profiling confirms this cost. The same ordered list can serve waiting-argument diagnostics and binding order, preserving first occurrences for repeated names. Keep the existing linear search over the typically small binding vectors until data justifies a second index. [Signature traversal](../../src/generic.odin#L682), [context detection](../../src/generic.odin#L1623), [binding order](../../src/generic.odin#L1982).
- **P3. Reuse a built cache key on a miss.** `instantiate_generic` encodes bindings in `cached_instance`, then builds the same key again for insertion on a miss. Build the key in scratch for lookup and clone the resulting string only when reserving an instance. This avoids repeating formatting and recursive aggregate serialization while keeping hits free of persistent allocations. Preserve the reusable lookup for callers that only query existing instances. [Key construction](../../src/generic.odin#L1027), [lookup and reservation](../../src/generic.odin#L2142), [query-only caller](../../src/container.odin#L500).
- The template/instance split and cache are required by generic argument identity and deferred body checking. Keeping provisional entries and caching failed signatures prevent recursive or repeated probes from building the same instance. Early inference uses slices for written-order binding, while the cache uses indexed lookup across all instances. The alias and `impl` files retain expansion and member-selection policy. `const_key_text` and the stable type identity writer share scalar encodings but require different encodings for nested type values, so their separate aggregate walks preserve a meaningful boundary. [Generic argument identity](../design.md#generic-argument-identity), [instance reservation](../../src/generic.odin#L2176), [body promotion](../../src/generic.odin#L2752), [stable type identity](../../src/typeid.odin#L184), [compiler architecture](../compiler-architecture.md#compile-time-execution-and-generics).

Verification used focused `lokec.exe -emit-ll` probes and source inspection. The work produced this report only.
