# Review of `src/synth.odin`

## A rejected record can return a usable type ID

[`synth_record`](../../src/synth.odin#L139) promises `INVALID_TYPE` after a diagnostic. Its final checks only establish that a declaration has one symbol and that the symbol exists. [Local declaration checking](../../src/check_stmt.odin#L154) creates the nominal type before [field resolution](../../src/check.odin#L875) reports a duplicate and skips that field. The surviving symbol still has a type.

In an Odin probe, initialize the semantic stores of a fresh compiler, set up a checker with a package, an empty file node and a new local scope under the universe, then call this helper from the compiler package.

```odin
id := synth_record(&k, "spawn$type$frame", "spawn$type",
                   {"x", "x"}, {TYPE_INT, TYPE_BOOL}, NO_SPAN)
```

The call produced L0304 and returned type ID 43 with only the `int` field. `INVALID_TYPE` was 0. Controls with distinct names in fresh scopes before and after the failure retained both fields in order without new errors. The exact ID depends on which types exist already.

The [frame builder](../../src/parallel.odin#L412) and [variadic pack builder](../../src/parallel.odin#L578) rely on the returned ID. Both generate unique names, so this is an internal contract mismatch. No Loke program was found that produces the duplicate. Record the diagnostic length before checking and return `INVALID_TYPE` when [`errors_since`](../../src/speculation.odin#L126) finds a new error. Test a valid record after a rejected one so earlier errors cannot suppress it.

## Structure and cost

- Keep the builders that let generated code use the [ordinary annotated AST](../compiler-architecture.md#one-annotated-ast). Keep the distinction between [display text and lookup ID](../../src/synth.odin#L17). A [capture receiver](../../src/capture.odin#L249) reads as `self` while its private ID prevents a user's `self` from resolving to it.
- [Capture declaration](../../src/capture.odin#L140) repeats the record declaration, local check and type lookup in [`synth_record`](../../src/synth.odin#L149). Extract that small sequence into a helper taking a prepared record and a name. Keep the [capture-specific field spans](../../src/capture.odin#L117), method registration and field ownership in the capture lowering. Keep [scope binding](../../src/synth.odin#L124) distinct from the node constructors. The opening comment currently omits that these last helpers also install symbols and run the checker.
- [Spawn frames](../../src/parallel.odin#L437) and [packs](../../src/parallel.odin#L560) stage names and types in parallel arrays. The builder indexes both using only the type count. An ordered slice of field specifications would keep each pair together and preserve the linear construction and fixed field order. The [temporary arrays](../../src/parallel.odin#L458) can use scratch storage because the builder copies each name and binds each type immediately. Keep the name bytes themselves alive since [`synth_name`](../../src/synth.odin#L9) stores the original string alongside its interned ID. The [capture path](../../src/capture.odin#L71) already uses temporary type storage. No allocation savings were measured.
- Preserve the [assignment slice copies](../../src/synth.odin#L113). The [setter lowering](../../src/check_stmt.odin#L866) passes temporary slices. [`synth_block`](../../src/synth.odin#L92) instead retains the caller's statement slice directly. Document this lifetime requirement and keep the [runner's statement storage](../../src/parallel.odin#L460) in the semantic arena. Cloning every block would duplicate an already durable slice.

## Verification

Reviewed all 156 lines at `12503f56` and traced the builders' callers. A Windows Odin probe exercised the record cases, separate spelling and lookup ID, and replacement of caller-owned array elements after assignment and call construction. A fresh compiler built and ran [capture literals](../../tests/run/capture_literals.loke#L3), [setter evaluation order](../../tests/run/setter_assignment_order.loke#L5) and [parallel calls through views](../../tests/run/parallel_dyn_views.loke#L1). Their output matched the expected files after normalizing line endings and trimming outer whitespace. No user-visible correctness failure was established.
