# Review of `src/intrinsic.odin`

Reviewed at `a88166a4`. The probes used the workspace `lokec.exe -emit-ll` with a scratch collection.

## Confirmed specification gaps

### P3. A fixed intrinsic signature can skip validation when a type does not resolve

`slot_signature` returns `INVALID_TYPE` with an empty reason when type resolution fails without emitting a diagnostic. `check_intrinsic_signature` returns silently in that case, before comparing any part of the signature. An undefined parameter or result type can therefore hide unrelated mismatches, including a different parameter count. A written `-> !` has a nil result type and takes the same path. Emit `L0736` when a fixed signature fails to resolve without a more specific reason, and compare the written divergence flag with the supplied declaration. Keep the existing documentation-only policy for compiler-typed built-ins. [Signature check](../../src/intrinsic.odin#L364), [signature resolution](../../src/interface.odin#L991), [type lookup](../../src/check_types.odin#L186), [diverging procedures](../design.md#diverging-procedures), [intrinsic declaration rules](../compiler-architecture.md#intrinsic-declarations).

In a scratch `vendor_core/mem/mem.loke`, copy the declarations from the bundled interface, mark its `package mem;` declaration `@(public)`, and replace the `try_arena` declaration while retaining `@(intrinsic)`. Each of the replacements below compiles with `lokec main.loke -collection core=vendor_core -emit-ll`. [Bundled interface](../../core/mem/api.loki).

```loke
try_arena :: proc() -> Missing_Type ---;
try_arena :: proc(parent: Missing_Type) -> int ---;
try_arena :: proc() -> ! ---;
```

Use only one replacement per run and the following `main.loke` in each run.

```loke
package main;
import "core:mem";
main :: proc() { _ = mem.try_arena(); }
```

The corresponding `proc() -> int ---;` control reports `L0736`. The other three signatures also disagree with the fixed declaration and should fail.

### P3. A fixed intrinsic can describe a value parameter as compile-time

The flattened name comparison reads `Param_Name.name.text` and ignores `is_poly`. Prefixing the supplied procedure's ordinary `parent` parameter with `$` therefore passes both the written type comparison and the name check. That changes whether the declaration requires a compile-time argument. Reject explicit generic parameters in fixed intrinsic signatures before comparing the resolved shape. [Parameter AST](../../src/ast.odin#L576), [name comparison](../../src/intrinsic.odin#L394), [explicit generic parameters](../design.md#procedures-with-explicit-generic-parameters), [intrinsic declaration rules](../compiler-architecture.md#intrinsic-declarations).

Use the same scratch package and `main.loke` and replace only the `try_arena` declaration with the following signature.

```loke
try_arena :: proc($parent: Allocator = default_allocator(), policy: Failure_Policy = .Panic) -> Result(Arena, Allocator_Error) ---;
```

The compiler emits LLVM IR. The supplied procedure has an ordinary allocator parameter, so the description should report `L0736`.

## Simplification and boundaries

- **Validate public struct fields without building a second field list.** `check_intrinsic_struct` first copies all public field IDs into a scratch slice, then walks it in order. A cursor through the existing field IDs can skip private fields while matching, including the final remaining-field check. Format a filtered field list only when producing a diagnostic. This keeps the check linear and avoids an allocation on the successful path. [Struct check](../../src/intrinsic.odin#L446), [diagnostic formatting](../../src/intrinsic.odin#L489).
- **Keep the ordered description slice.** `description_of` scans it during duplicate and missing-description checks, which is quadratic in the number of declarations per package. The registry is bounded by the compiler's small contribution lists, and the same slice supports deterministic validation and notes pointing at the first declaration. The current scale gives no reason for a second persistent index. [Description lookup](../../src/intrinsic.odin#L243), [coverage check](../../src/intrinsic.odin#L255), [contribution lists](../../src/stdlib.odin#L65).
- **Keep the early bind and late validation phases.** Binding must run while the package's scope contains only compiler contributions. Comparing written type syntax and reporting descriptions in selected `when` branches needs the later checked package state. Ordinary declaration collection already excludes intrinsic descriptions. The two walks share block descent, but they visit different conditional source and have separate responsibilities. Tighten the fixed-signature comparison while continuing to reuse slot type resolution instead of duplicating parameter flattening and mode normalization. [Early binding](../../src/check.odin#L169), [late validation](../../src/check.odin#L318), [view selection](../../src/select.odin#L45), [conditional reporting](../../src/intrinsic.odin#L308).
