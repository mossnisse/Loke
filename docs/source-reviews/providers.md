# Review of `src/providers.odin`

## Provider paths bypass the import separator check

On Windows the checker accepts this file. The decoded package path ends in a backslash. [Selecting a provider](../design.md#selecting-a-provider) resolves the package path like an import, and [Import statement](../design.md#import-statement) forbids a backslash on every host.

```loke
@(default_allocator = ".\\:factory")
package main;
@(public) factory :: proc() -> Allocator { return {}; }
main :: proc() {}
```

[Ordinary imports](../../src/packages.odin#L354) reject the decoded path before calling [the shared resolver](../../src/packages.odin#L484). [Provider loading](../../src/providers.odin#L137) calls it directly. Put the separator check in the resolver with a distinct failure case, preserving L0329 for imports and pointing the provider error at the selection. Check the package portion after splitting at the last colon so collection names still work. Add a rejection case with an existing directory and valid factory, and keep the forward-slash spelling as a control.

## Selecting a deprecated factory skips its warning

This selection schedules a [startup call](../../src/emit_llvm_entry.odin#L216) but produces no warning. Adding `_ = factory();` inside `main` produces L0611 only at that call. The [deprecation rule](../design.md#deprecatedstring) calls for the message at each use.

```loke
@(default_allocator = ".:factory")
package main;
@(public, deprecated = "use replacement")
factory :: proc() -> Allocator { return {}; }
main :: proc() {}
```

[Factory lookup](../../src/providers.odin#L171) goes straight from the package scope to the signature check, bypassing ordinary expression diagnostics. Call [`warn_deprecated_choice`](../../src/check_expr.odin#L1206) with the factory ID and selection span when [recording the factory](../../src/providers.odin#L191). Test for one warning at the attribute alone and two distinct locations with the direct call added.

## Simplification and boundaries

- Keep the [two enum-indexed slots](../../src/providers.odin#L6) and [per-file flags](../../src/providers.odin#L45). One pass over package attributes distinguishes duplicates within a list from selections in separate files. The [general validator](../../src/attributes.odin#L191) owns the former diagnostic. A map would add allocation for two fixed keys. Keep [early dependency loading](../../src/packages.odin#L23) separate from [late factory resolution](../../src/packages.odin#L141) so conditional declarations have settled.
- The [selection record](../../src/providers.odin#L11) stores both `selected` and `from_file`. The [only installation](../../src/providers.odin#L120) always sets both. Use `from_file != nil` as the presence check and update the [session assertion](../../src/session_test.odin#L1089). A package or factory ID cannot stand in for selection because resolution can fail. The [slot name wrapper](../../src/providers.odin#L23) can also go if callers index the table directly.
- Both the [factory](../../src/providers.odin#L181) and [logger destination](../../src/providers.odin#L228) resolve a signature and fetch its symbol again. Use the existing [`member_with_signature`](../../src/check.odin#L656) for both pairs, retaining the early public-name check. Move [root-only validation](../../src/providers.odin#L86) beside its [only caller](../../src/attributes.odin#L249) so subsystem policy stays out of provider resolution. The three attributes already share the same position and value shape in the [attribute table](../../src/attributes.odin#L57).

## Verification

Reviewed the complete file at `d4668d7d`. A fresh build accepted both single-file examples with `-doc` on Windows. With a separate package `p`, the workspace compiler accepted provider selections using both `".\\p:factory"` and `"./p:factory"`, while `import ".\\p";` reported L0329. The deprecated factory also reproduced across packages. These probes checked diagnostics only. The zero handle is unsuitable for running the examples.
