# Review of `src/install.odin`

## Finding

### P3. Default collection registration resolves the same executable directory twice

`register_collections` calls `install_component` once for `base` and once for `core`. Each call asks the operating system for the executable directory and builds a temporary path. Registration also copies both defaults to the semantic arena before processing any explicit replacements. Resolve the directory once per registration and fill only the defaults left unset after processing valid explicit entries. Keep the existing duplicate-option diagnostics and preserve valid defaults when an explicit entry is malformed. The runtime lookup can still resolve its single component on demand. [Component lookup](../../src/install.odin#L9), [collection registration](../../src/project.odin#L126), [runtime selection](../../src/emit_llvm_toolchain.odin#L121), [collection overrides](../compiler-guide.md#import-collections).

## Structure and data choices

- The helper is needed by collection registration and native linking to locate the installed files independently of the working directory. Keeping this rule in one place prevents the defaults from drifting between those two entry points. The existing path join handles host separators, and temporary allocation fits the immediate consumers. Registration copies paths that need to survive the call. [Path join](../../src/paths.odin#L11), [collection registration](../../src/project.odin#L126), [compiler source map](../compiler-architecture.md#driver-source-and-syntax).
- The component lookup needs one directory string and a join. It has no search loop, persistent state, or parallel implementation. Keep explicit override handling and missing-component diagnostics with the callers, which know whether they need an import collection or a runtime directory. [Lookup](../../src/install.odin#L9), [runtime diagnostic](../../src/emit_llvm_toolchain.odin#L123), [runtime option](../compiler-guide.md#common-options).

Verification was static. Reviewed the lookup, its callers, and the documented installation layout. No specification gap was established.
