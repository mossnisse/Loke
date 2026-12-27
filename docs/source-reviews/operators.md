# Review of `src/operators.odin`

Reviewed at `a88166a4`. Verification used focused `lokec.exe -emit-ll` probes and source inspection.

## Confirmed specification gaps

### P2. Operator groups reject valid inferred-generic members — fixed

`resolve_operator_declaration` validates every group member by counting its resolved parameters. An inferred-generic procedure is still a template with no resolved parameters, so the group reports `L0416` with a count of zero. Direct generic operator declarations already check written arity and reject written compile-time parameters before inference. Use that written check for generic group members too. Validate the selected instance's operator signature against the group's symbol, since the member may also serve as an ordinary procedure outside the group. [Group validation](../../src/operators.odin#L43), [template validation](../../src/operators.odin#L76), [resolved arity](../../src/operators.odin#L161), [operator declarations](../design.md#operator-declarations), [overload groups](../design.md#explicit-procedure-overloading).

```loke
package main;
Value :: struct($T: type) { n: T }
plus :: proc(a, b: Value($T)) -> Value(T) { return Value(T){a.n + b.n}; }
add :: operator(+) proc {plus};
main :: proc() {
    a := Value(int){2};
    b := Value(int){3};
    assert((a + b).n == 5);
}
```

The compiler reports `L0416` on the group declaration. Marking `plus` itself `operator(+)` and omitting the group compiles, as does a group whose member has concrete parameter types.

### P2. A generic declaration can bypass the delegation redeclaration check — fixed

`delegate_one` checks whether the distinct type already declares the operator, but `delegation_neighbours` discards every generic candidate first. An operator template owned by the same implementation block is still a written declaration. Check the owning declaration before filtering to concrete overloads for signature comparisons. Use the resulting diagnostic at the delegate site, including when neither overload is called. [Redeclaration check](../../src/operators.odin#L915), [candidate filter](../../src/operators.odin#L943), [delegating operators](../design.md#delegating-operators).

```loke
package main;
W :: distinct int;
impl W {
    add :: operator(+) proc(x: W, y: $T) -> W { return x; }
    delegate(+);
}
main :: proc() {}
```

The compiler emits IR. Replacing `$T` with `W` diagnoses the redeclaration with `L0420`. Adding a call `W(1) + W(2)` to the generic version instead reports an ambiguity between two generated delegates.

### P3. Membership overloads can return a distinct boolean type — fixed

`validate_operator_signature` uses `type_is_boolean`, which accepts any distinct type whose underlying kind is `bool`. The resulting membership expression keeps that distinct type. The specification gives `in` the result type `bool`; validate that exact signature for `operator(in)`. The same check should enforce the comparison operator result shape already stated in the diagnostic. [Result validation](../../src/operators.odin#L178), [boolean classification](../../src/types.odin#L105), [operator precedence](../design.md#operator-precedence).

```loke
package main;
B :: distinct bool;
Set :: struct {}
contains :: operator(in) proc(n: int, set: Set) -> B { return B(true); }
main :: proc() {
    result := 1 in Set{};
    static_assert(type_of(result) == B);
}
```

The compiler emits IR and the static assertion passes.

## Simplification and boundaries

- **Avoid collecting equality types for a yes-or-no query.** `comparison_runs_own_equality` walks all reachable parts and allocates an output slice only to test whether it is empty. Let the traversal stop at the first called custom equality when no output list is requested. Keep the existing complete-list path for visibility and effect analysis, including the distinction between an empty array's comparable element type and the equality calls it actually makes. [Boolean query](../../src/operators.odin#L1258), [shared traversal](../../src/operators.odin#L1266), [emitter caller](../../src/emit_llvm_equality.odin#L178), [effect analysis](../../src/provenance_global_effects.odin#L480).
- **Reuse delegation inputs across overloads.** `delegate_overload` repeats neighbor discovery, promotes the underlying target, and allocates persistent parameter storage before deciding whether a written signature already replaces it. Collect written neighbors once per symbol, substitute into scratch storage, and promote and persist only the forwarded overloads that survive. Preserve the visibility and declaration order rules. [Neighbor discovery](../../src/operators.odin#L943), [forwarding](../../src/operators.odin#L1028).
- **Keep operator lookup separate from ranking and lowering.** Package registries keyed by operator and type-owned member slices keep lexical and inherent visibility rules explicit. Sorting local candidates by symbol ID preserves declaration order despite the scope name map. The advancing cursors let lazy declaration checking continue without rescanning settled work. The existing candidate machinery should continue performing ranking. Repeated operand types could share their inherent and extension scans, but a second persistent index needs measurements on generated overload-heavy inputs. [Candidate assembly](../../src/operators.odin#L220), [local order](../../src/operators.odin#L256), [ranking handoff](../../src/operators.odin#L586), [pending queue](../../src/operators.odin#L689), [compiler architecture](../compiler-architecture.md#checking-and-overload-resolution).
