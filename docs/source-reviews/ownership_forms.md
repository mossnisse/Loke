# Review of `src/ownership_forms.odin`

Reviewed at `9a928d60`. Source inspection and focused `lokec.exe -emit-ll` probes covered index overload selection and packed-field validation.

## Confirmed specification gaps

### P2. `exchange` and the capacity builtins select indexed reads for writable places — fixed

Both checkers validate the destination with the default value position. When a type has both indexing overloads, the checker selects the value result and rejects it with `L0359`. Use `.Place` for the first argument so the writable overload is selected. This also preserves lookup-only behavior for a map index, since only `.Insert` permits inserting an entry. [Exchange destination](../../src/ownership_forms.odin#L142), [capacity destination](../../src/ownership_forms.odin#L191), [normal `inout` argument binding](../../src/check_calls.odin#L663), [indexing and slicing](../design.md#indexing-and-slicing), [uninitialized capacity](../design.md#uninitialized-capacity).

```loke
package main;
Grid :: struct { value: int }
impl Grid {
    read :: operator([]) proc(self, i: int) -> int { return self.value; }
    write :: operator([]) proc(self: inout, i: int) -> inout int { return inout self.value; }
}
main :: proc() {
    grid := Grid{2};
    old := exchange(inout grid[0], 3);
    assert(old == 2 && grid[0] == 3);
}
```

`lokec.exe probe.loke -emit-ll` reports `L0359` on `grid[0]`. To reproduce the two capacity diagnostics, change the field and overload result types to `Uninit(int)`, initialize `grid: Grid = {};`, and replace the exchange and assert with `unsafe.write(grid[0], 3);` and `assert(unsafe.take(grid[0]) == 3);`. Import `core:unsafe`. Both calls report `L0359` at `grid[0]`.

### P3. `exchange` accepts a packed field as an `inout` destination — fixed

The destination check tests writability alone. The specification requires an addressable place, and individual packed fields are nonaddressable. A local `@(packed) Packed :: struct { tag: u8, value: int }` initialized with `item := Packed{1, 2}` accepts `old := exchange(inout item.value, 3)`. The probe emitted alignment-1 accesses. Reuse the existing `inout` place validator so an exchange rejects packed projections with the same diagnostic as other `inout` operations. [Exchange validation](../../src/ownership_forms.odin#L142), [`inout` place validator](../../src/check_calls.odin#L605), [exchange](../design.md#exchange), [packed fields](../design.md#packed).

## Simplification and boundaries

- **L185 and L250 — shrink:** reuse `argument_is_plain` and `has_one_plain_argument` for capacity and storage argument shapes. Keep their operation-specific diagnostics. [Capacity validation](../../src/ownership_forms.odin#L185), [storage validation](../../src/ownership_forms.odin#L250), [shared predicates](../../src/check_builtin.odin#L236).
- **L306 — delete:** scan all bound slots and let `param_mode_at` skip non-`Move` parameters. Concrete receiver declaration and signature builder record the same mode, and erased slot forwarding derives the receiver mode from the same signature. The explicit offset duplicates the mode test. [Ownership validation](../../src/ownership_forms.odin#L294), [concrete receiver construction](../../src/check.odin#L1360), [erased receiver construction](../../src/erased.odin#L237).
- **L212 — shrink:** construct `v.bound` with `bound_exprs` after both operands have passed checking. The failed-write path currently leaves a two-element allocation in the semantic arena. The existing one- and two-element bound slices suit these fixed-arity forms and match the downstream phases. [Capacity binding](../../src/ownership_forms.odin#L211), [shared binding helper](../../src/check_builtin.odin#L307).
- **L234 — shrink:** have the bootstrap lookup return the field ID. Resolve the symbol from that ID and use the same ID in the synthesized selector. The current caller looks up `Uninit`'s underlying type a second time and repeats the `fields[0]` convention. [Storage projection](../../src/ownership_forms.odin#L232), [bootstrap lookup](../../src/bootstrap.odin#L129).
- Keep lexical checks in the checker and flow-sensitive ownership in the lifecycle and provenance passes. The storage selector is typed once and represented as an ordinary projection, so those passes and LLVM can reuse their existing field and borrow paths. `place_root_symbol` serves the checker, provenance, and emitter and could live with typed AST queries. Document that it follows selectors and indices to a syntactic root and stops at an explicit dereference. The provider root has additional storage-identity rules and should keep its own predicate. [Storage AST construction](../../src/ownership_forms.odin#L228), [root query](../../src/ownership_forms.odin#L338), [provider root](../../src/provider_end.odin#L98), [compiler architecture](../compiler-architecture.md#package-preparation-and-source-selection).

The first two simplifications could remove about four lines. The other changes reduce repeated queries or avoid allocations on rejected writes.
