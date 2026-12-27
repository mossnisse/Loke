# Review of `src/overlays.odin`

Reviewed at `9a928d60`. A focused Windows Odin probe exercised the session APIs against the workspace compiler source. The full compiler and language-server suites were outside the probe.

## Confirmed API gaps

### P2. A path containing NUL can overwrite a different file's overlay — fixed

The extension check sees the entire input string and passes `disk.loke\x00.loke`. On Windows, absolute-path normalization sees only `disk.loke`, so the setter stores the text under the valid path's key and reports success. A subsequent source load for `disk.loke` uses that text. Reject embedded NUL before normalizing for either insertion or removal, and preserve the current snapshot when rejecting the input. [Setter validation](../../src/overlays.odin#L25), [removal normalization](../../src/overlays.odin#L49), [canonicalization](../../src/paths.odin#L82), [source lookup](../../src/source.odin#L68), [session API](../compiler-architecture.md#snapshots-and-queries).

In an initialized Windows session, write `disk.loke` to disk and call `set_session_overlay(&s, path + "\x00.loke", text)`, where `path` is the absolute path of that file. The probe returned `true` and found the new overlay using `path_key(path)`.

### P2. An overlay child can turn a source file into a directory — fixed

If a path exists as a regular file, the directory predicate's disk check returns false and its prefix scan can still treat the file as a directory. This makes the root loader compile the overlay child of a file supplied as the input. The same conflict is possible with two unsaved overlays when one overlay's path is the other's parent. Give an existing file or exact overlay precedence over descendant-only directory inference, and reject overlay hierarchies that cannot be represented on disk. Check for disk conflicts during discovery as well, since files can change after overlays are registered. [Directory inference](../../src/overlays.odin#L67), [root selection](../../src/packages.odin#L155), [direct-child enumeration](../../src/packages.odin#L251), [package model](../design.md#packages).

With a regular `disk.loke` on disk, the probe registered `disk.loke/child.loke` with a valid `package main` body, then successfully checked `disk.loke` in documentation mode. The snapshot contained `child.loke` and omitted the input file. A separate pair of overlays for `virtual.loke` and `virtual.loke/child.loke` also changed directory classification at the parent.

## Simplification and boundaries

- **L16 and L36 — shrink:** have `delete_overlay` release the value's three strings and call it on replacement, removal, and teardown. Only the two callers removing map entries release the key. Keep the existing copy-before-delete order because arguments may borrow the old overlay or snapshot. [Cleanup](../../src/overlays.odin#L15), [replacement](../../src/overlays.odin#L30), [removal](../../src/overlays.odin#L48), [teardown](../../src/session.odin#L186).
- The normalized-path map supports direct text lookup, and the same source loader validates bytes from disk and overlays. Keep that boundary and the compiler's short-lived use of the session-owned map. Both virtual directory checks and directory enumeration scan all overlays, including files outside the package. Across `P` packages and `O` open documents, enumeration can make `O(P × O)` overlay comparisons. Profile a many-package workspace with many open files before adding an index. If the scans matter, put direct-child lookup and ancestor membership behind the overlay API so package discovery and input classification share the same directory semantics. [Map access](../../src/overlays.odin#L59), [directory scan](../../src/overlays.odin#L67), [package merge](../../src/packages.odin#L263), [session population](../../lsp/roots.odin#L211).
- The map key follows host path identity. Change the field comment to describe host normalization because Linux preserves case. [Overlay key comment](../../src/overlays.odin#L8), [host policy](../../src/paths.odin#L89).

Estimated reduction from sharing value cleanup is one line.
