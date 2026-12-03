# Review of `src/format.odin`

## Confirmed specification gaps

### P2. An unrelated `format` slot suppresses the dynamic view's default

`ensure_format_member` treats a visible `.Dyn_Forward` member named `format` as a replacement for the generated method without checking its signature. `dyn_has_format_slot` repeats the name-only test when deciding whether printing may call user code. The printed-forms rule gives the view a type-name spelling unless its slot matches the shape of `fmt.Formattable`. Test the signature of forwarding members in both places, while keeping diagnostics for malformed inherent methods. [Default selection](../../src/format.odin#L13), [effect classification](../../src/format.odin#L109), [printed forms](../standard-library.md#printed-forms).

```loke
package main;
import "core:fmt";

Label :: interface($Self: type) { slot format: proc(self) -> int; }
print_label :: proc(v: dyn Label) { fmt.println(v); }
main :: proc() {}
```

The workspace compiler reports `L0444` at `fmt.println(v)` because `dyn Label` has no matching `Formattable` method. The call should type-check using the type-name default.

### P3. A malformed inherent `format` is diagnosed only when `core:fmt` is present

`format_misdeclared` requires both entries in `runtime_types` before checking the signature. Shape errors such as a missing writer and options, a result, or a consuming receiver require no runtime type lookup. Check those shape constraints unconditionally and check parameter identities once the library types are available. [Declaration validation](../../src/format.odin#L239), [formatter signature](../../src/format.odin#L255), [printed forms](../standard-library.md#printed-forms), [existing unprinted-method case](../../tests/err/format_signature.loke#L34).

```loke
package main;

Item :: struct {}
impl Item { format :: proc(self) -> int { return 7; } }
main :: proc() {}
```

The workspace compiler accepts this declaration. Adding an unused `import "core:fmt";` produces `L0572`. The signature is invalid in either program.

## Simplification and boundaries

- **P3 — Reuse the formatter found during diagnostic checking.** On an invalid declaration, `check_formatter` retrieves the same symbol a second time after `format_misdeclared` scans its members, and repeats the visibility check to choose the diagnostic. Pass the declaration into validation and let the existing boolean caller in erasure query whether the result is invalid. Keep `Span` deduplication for generic instances. [Diagnostic](../../src/format.odin#L157), [validation](../../src/format.odin#L239), [erasure caller](../../src/erased.odin#L121).
- **Keep the existing witness registry and type walk.** The synthesized member is needed for ordinary slot matching, while the witness registry lets emitted formatting use the same dispatch as an explicit dynamic view. A visited set keyed by type handles recursive aggregate shapes in the effect walk without depending on LLVM. The current short member scans give no evidence for a new index. [Slot matching](../../src/interface.odin#L872), [witness discovery](../../src/format.odin#L202), [witness emission](../../src/emit_llvm_format.odin#L142), [type walk](../../src/format.odin#L63).
- **Keep the printing policy at the semantic boundary.** Aggregate effect analysis needs to follow the same public fields, variants, and referents as generated formatting. The two walks serve different purposes, so the narrow common rule worth sharing is whether a type's own method or dynamic forwarding slot replaces its default. [Semantic walk](../../src/format.odin#L73), [nested lowering](../../src/emit_llvm_format.odin#L190), [default lowering](../../src/emit_llvm_format.odin#L254).

Verification used focused `lokec.exe -emit-ll` probes and inspection of the slot matcher, effect walk, and witness emitter.
