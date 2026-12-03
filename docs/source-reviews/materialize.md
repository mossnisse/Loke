# Review of `src/materialize.odin`

Reviewed at `a88166a4`. Verification used focused `lokec.exe -emit-ll` probes and source inspection.

## Confirmed specification gaps

### P2. An export can displace a materialized constant's backing object

`request_materialization` assigns the final LLVM name in the checker. The backend reserves exported and foreign names before emitting globals, but the materialized constant bypasses `claim_name`. An export matching that spelling can displace the constant definition and make `&C` refer to the exported procedure. Keep the semantic registry keyed by constant identity, and assign each entry an emitter-local name through the normal reservation pass. Use the same claimed name for the definition and all address uses. [Name construction](../../src/materialize.odin#L92), [emission order](../../src/emit_llvm.odin#L102), [global definition](../../src/emit_llvm_runtime.odin#L398), [address use](../../src/emit_llvm_place.odin#L356), [name reservation](../../src/emit_llvm_names.odin#L147), [materialization](../design.md#materialization), [export linkage](../design.md#export).

```loke
package main;
C :: 7;
@(export, link_name = ".const.C.0")
f :: proc "c" () -> i32 { return 11; }
main :: proc() { p := &C; assert(p^ == 7); }
```

The compiler emits `define i32 @.const.C.0()` and `store ptr @.const.C.0, ptr %p.5`, with no private constant definition. Changing the export to `.const.C.1` leaves `@.const.C.0 = private constant i64 7` and gives `&C` its expected object. The probe only emits IR.

### P3. A zero-length array is treated as holding a synchronized field

The synchronized-field walk follows every array's element type, including `[0]T`. A fixed array has one field per element, so an empty array holds no synchronized field. Its named constant can have read-only backing storage. Stop the array branch at count zero. The same walk serves borrow-retention queries, where an empty array also has no synchronized storage that could retain a borrow. Keep alignment and type formation independent of this walk. [Field walk](../../src/materialize.odin#L123), [borrow retention caller](../../src/provenance_retention.odin#L332), [fixed arrays](../design.md#fixed-arrays), [materialization](../design.md#materialization).

```loke
package main;
import "core:sync";
C :: [0]sync.Atomic(int){};
main :: proc() { _ = &C; }
```

The compiler reports `L0705` for the address. Replacing `sync.Atomic(int)` with `int` emits an empty private constant. The existing nonempty atomic case should continue reporting the diagnostic. [Atomic borrowing case](../../tests/err/atomic_constant_borrow.loke).

## Simplification and boundaries

- **Carry the constant-symbol lookup through address emission.** `emit_address_at` calls `materialization_of`, which resolves the expression's constant symbol. On a miss it resolves the same symbol again to decide whether to substitute the folded value. Reuse the resolved symbol in that path and in lookup by materialization key. This preserves the distinction between an ordinary constant use, a registered addressable constant, and a non-constant expression. [Constant symbol resolution](../../src/materialize.odin#L22), [registry lookup](../../src/materialize.odin#L104), [address emission](../../src/emit_llvm_place.odin#L356).
- **Walk a projection chain iteratively.** `constant_root_of` only follows selector and index operands and returns at the first named constant. A loop can advance along that single path and avoid adding one stack frame per projection. Indexes can advance directly because only identifiers and selectors name constants. Keep the direct-name test before descending into a selector, which may name a package constant rather than a field. [Projection traversal](../../src/materialize.odin#L40), [package selectors](../../src/check_expr.odin#L1060).
- **Keep the identity map and ordered emission list.** Direct lookup by resolved symbol and concrete type prevents repeated definitions and lets separate generic instances and differently typed uses receive their own storage. The list preserves deterministic emission without relying on map iteration. The registry only publishes entries during committed checking, and address construction already lives in the emitter. The shared type walk is needed to handle repeated and recursive aggregate shapes, while field annotations require checking symbols before descending into their types. [Key construction](../../src/materialize.odin#L54), [registry update](../../src/materialize.odin#L65), [emission contract](../../src/emission_contract.odin#L211), [type walk](../../src/types.odin#L324), [compiler architecture](../compiler-architecture.md#compile-time-execution-and-generics).
