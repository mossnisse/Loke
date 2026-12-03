# Review of `src/foreign.odin`

## Findings

### P2. Reading a foreign global can require an impossible zero initializer

`resolve_foreign_global` resolves the external variable's type and leaves its declaration unchecked. Reading the variable then runs ordinary global checking on demand and requires the type to have a zero value. Foreign globals get their storage and initial contents from the foreign definition. Finish the foreign declaration through the same declaration-state machinery used by lazy reads and keep initialization checks with Loke definitions. Preserve the error path for a foreign global whose type is invalid. [Foreign resolution](../../src/foreign.odin#L156), [on-demand check](../../src/check_expr.odin#L455), [zero initialization](../../src/check.odin#L1623), [foreign ABI rules](../design.md#foreign-abi-safe-types).

```loke
package main;
foreign lib { imported: ^i32; }
main :: proc() { _ = imported; }
```

`lokec -emit-ll` reports `L0424`. Removing the read succeeds and emits `@imported = external global ptr`. Changing the type to `Option(^i32)` also makes the read pass because the option has a zero value.

### P2. Interface generation reconstructs a foreign convention from its source spelling

The checker decodes the block's string attribute and installs the resolved convention into the member's signature. Interface generation reads the attribute again and copies its original token into a procedure signature, which only admits a double-quoted convention. Render the checked `literal.signature.convention` as a quoted word when inserting the inherited convention. This removes the second attribute lookup and keeps formatting with the interface writer. [Default resolution](../../src/foreign.odin#L14), [signature update](../../src/foreign.odin#L40), [interface writer](../../src/doc.odin#L609), [calling-convention grammar](../grammar.md#types).

```loke
package probe;
@(public, default_calling_convention = `c`)
foreign lib {
    imported :: proc() -> i32 ---;
}
```

`lokec <package-dir> -api` reports `L0405` because the interface would differ from its source. Replacing the attribute's raw string with `"c"` generates a valid interface.

### P3. An explicit empty calling convention inherits the default

The parser represents both a missing convention and a written `""` as the empty string. The foreign declaration pass interprets both as omission and writes the default convention. Validate explicit spellings where the string token is available so the declaration pass can continue testing for omission. The same parser also accepts the empty spelling outside foreign blocks. [Default inheritance](../../src/foreign.odin#L40), [parser](../../src/parser.odin#L3372), [calling conventions](../design.md#calling-conventions), [calling-convention grammar](../grammar.md#types).

```loke
package main;
foreign lib { get :: proc "" () -> i32 ---; }
main :: proc() { _ = get(); }
```

`lokec -emit-ll` succeeds and emits `declare i32 @get()`. The explicit convention should be rejected.

### P3. A foreign `thread_local` modifier is silently dropped in LLVM

`resolve_foreign_global` accepts a storage modifier. LLVM always writes `external global` for a foreign variable, including one declared `thread_local`. Two bindings to the same external name also pass compatibility checking when only one declares `thread_local`. Decide whether foreign variables support TLS. If supported, preserve the modifier through declaration checking, linking compatibility, and lowering. If unsupported, reject it at the foreign declaration. [Foreign variable check](../../src/foreign.odin#L156), [link compatibility](../../src/foreign.odin#L115), [external declaration](../../src/emit_llvm_abi.odin#L56), [storage modifiers](../design.md#storage-modifiers).

```loke
package main;
foreign lib { counter: thread_local i32; }
main :: proc() { _ = counter; }
```

`lokec -emit-ll` emits `@counter = external global i32`. A Loke definition using the same modifier emits `thread_local global i32`.

## Structure and data choices

- Collecting symbols before resolving foreign signatures supports references across the package. The separate whole-program pass is needed after package checking to compare link names across files, packages, and exported definitions. The two maps give a single lookup per name and keep the first declaration's location for diagnostics. A linear list would require repeated scans. [Declaration pass](../../src/foreign.odin#L29), [whole-program pass](../../src/foreign.odin#L203), [pass caller](../../src/session.odin#L136).
- Foreign and export validation share `link_name_of`, `foreign_links_agree`, and `foreign_abi_safe`. The checker and linker already share `system_library_name`, so accepted `system:` paths have the same suffix handling in both phases. Keep filesystem checks in the linker stage, since `-emit-ll` and object builds do not need those inputs to exist. The remaining duplicate convention handling is covered by the interface finding. [Link name resolution](../../src/foreign.odin#L83), [path normalization](../../src/foreign.odin#L142), [link input collection](../../src/emit_llvm_toolchain.odin#L308), [foreign system](../design.md#foreign-system).
