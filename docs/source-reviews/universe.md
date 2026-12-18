# Review of `src/universe.odin`

## Predeclared type names have a second copy of their identifier

The [assignment and comment](../../src/universe.odin#L22) say the typeid sort key needs `Type_Info.name`. The [predeclared branch](../../src/typeid.odin#L320) calls `type_name_alloc`, whose [writer](../../src/types.odin#L602) takes the spelling directly from `PREDECLARED_NAMES` and returns before reading `info.name`. The [registration loop](../../src/universe.odin#L16) already interns the spelling through `define_universe`.

Remove the comment and assignment after checking for consumers of the raw field outside the name writer. Verify that `byte` and `u8` still share an ID and print as `u8`, and that `int` and `i64` retain distinct keys even on 64-bit targets. Keep the separate [alias binding](../../src/universe.odin#L25).

## Register each built-in with its existing name

The [built-in loop](../../src/universe.odin#L64) interns each spelling twice, once for the map key and once in [new_builtin_symbol](../../src/universe.odin#L78). The [interner](../../src/semantic.odin#L1007) reuses the string, so the extra cost is one lookup per built-in per compilation. Bind the returned symbol by its stored name.

```odin
id := new_builtin_symbol(c, entry.name, entry.kind)
universe.names[symbol_of(c, id).name] = id
```

Keep symbol construction separate from insertion. The [standard library](../../src/stdlib.odin#L236) registers built-ins in package scopes, and [default_allocator](../../src/universe.odin#L70) must remain outside the universe.

## Scope and lookup

Keep the shared scope and the small linear [callee check](../../src/universe.odin#L92). Its callers test at most three names. The scope lookup preserves [shadowing](../design.md#predeclared-names), including a [user-defined generic Box](../../tests/run/generic_impl_patterns.loke#L6). The [runtime bootstrap](../../src/bootstrap.odin#L33) supplies the shared handles and constructors, so adding them to the built-in table would duplicate declarations.

The [LLVM record name fallback](../../src/emit_llvm_abi.odin#L165) reads the raw field when the backend spelling is empty. Check emitted names for predeclared types using that path before deleting the assignment.

At `55854a75`, the generic `Box` example matched its expected output. No confirmed language defect surfaced. The proposed identity checks remain untested.
