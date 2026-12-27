# Review of `src/packages.odin`

Reviewed at `9a928d60`. Focused Windows probes exercised import spelling and speculative dependency discovery through `lokec.exe -emit-ll`. An Odin probe built against the workspace compiler source exercised unsaved dependencies through `check_session`.

## Confirmed correctness gaps

### P2. Implied dependencies skip packages present only in overlays — fixed

Explicit imports use the overlay-aware directory predicate in `load_package_dir`. `bind_implied_edge` first uses `os.is_dir`, so it never attempts to load an unsaved-only `core:slice` or `core:thread`. Use the same overlay-aware predicate for both paths and preserve the deferred diagnostic for an unavailable implied package. [Implied dependency](../../src/packages.odin#L415), [explicit loader](../../src/packages.odin#L176), [directory predicate](../../src/overlays.odin#L67), [sorting members](../standard-library.md#sorting-slices), [session overlays](../compiler-architecture.md#snapshots-and-queries).

Initialize a compilation session with `base=<repository>/base` and `core=<probe>/fake-core`. Set an overlay for `<probe>/fake-core/slice/slice.loke`, leaving that directory absent on disk:

```loke
package slice;
@(public) sort :: proc(values: []mut $T) {}
```

Set an overlay for `<probe>/main.loke` and call `check_session(&s, root, documentation = true)`:

```loke
package main;
main :: proc() { a: [2]int = {2, 1}; a[mut :].sort(); }
```

The probe returned false and emitted `L0329` stating that no collection provides `core:slice`. Adding `import "core:slice";` succeeded with the same overlay and no disk directory. The thread path shares the disk-only guard and was inspected in source.

### P3. A speculative sort dependency can reject an unrelated method — fixed

The parser records any `.sort` or `.reverse_sort` selection as a possible use of `core:slice`. If the registered collection has a `slice` directory with no `.loke` files, discovery raises a package loading error before resolving the member. The absent directory already defers the error to the actual sorting call. Give speculative discovery an unavailable-package result for an empty directory as well, while explicit imports still report `L0327`. Confirmed only for an empty directory. Deciding when to report parse errors or cycles from a speculative edge calls for recognizing the member during checking. [Parser marker](../../src/parser.odin#L2463), [implied binding](../../src/packages.odin#L415), [empty-package diagnostic](../../src/packages.odin#L185), [actual sorting check](../../src/container.odin#L483).

```loke
package main;
R :: struct {}
impl R { sort :: proc(self: ^) {} }
main :: proc() { r := R{}; r.sort(); }
```

Compile with `-emit-ll -collection core=<probe>/custom-core`. With an empty `<probe>/custom-core/slice`, the compiler reports `L0327`. With that directory removed, it emits IR.

### P3. Windows backslash imports lose the default alias — fixed

Resolution normalizes the decoded Windows separators, but `path_tail` only splits `/`. An import can resolve and still bind a name containing a backslash, which is invalid as a source identifier. Derive the default name using the same accepted path separators as resolution, including for conditional-import name collection and API output. If import paths are to use `/` exclusively, enforce that at resolution and document the rule. [Path resolution](../../src/packages.odin#L457), [default binding](../../src/packages.odin#L430), [stored paths](../../src/paths.odin#L82), [import aliases](../design.md#import-statement).

Put `package dep; @(public) value :: proc() -> int { return 7; }` in `sub/dep/dep.loke` beside this root file:

```loke
package main;
import "sub\\dep";
main :: proc() { _ = dep.value(); }
```

`lokec.exe main.loke -emit-ll` reports `L0315` for `dep`. Both `import dep "sub\\dep";` and `import "sub/dep";` emit IR.

## Simplification

- [L309](../../src/packages.odin#L309): **delete:** `discover_imports` does not use its `Checker` argument. Drop it from the declaration and its batch and incremental calls. [Incremental caller](../../src/incremental.odin#L285).
- [L489](../../src/packages.odin#L489): **shrink:** `package_key` sorts every collection name before selecting one. Scan the map once and compare matching candidates by root length, bundled priority, and lexicographic name in that order. This removes the sorted name slice, keeps the stored-case lookup for the winner, and makes selection O(C) for C collections.
- [L566](../../src/packages.odin#L566): **native:** on case-sensitive hosts `stored_case` walks each parent directory for a spelling identical to the supplied one. Return `rest` directly where `PATHS_FOLD_CASE` is false. [Host policy](../../src/paths.odin#L89).
- [L337](../../src/packages.odin#L337): **shrink:** import binding decodes a literal before resolving it, then decodes it again through `import_binding_name`. Pass the already decoded path when binding the resolved edge, while conditional-name collection and documentation use the helper that accepts the written import. [Alias construction](../../src/packages.odin#L378), [conditional names](../../src/select.odin#L135), [documentation caller](../../src/doc.odin#L353).

net: roughly -7 lines possible in `package_key` alone. The other changes primarily remove unused data and repeated work.

## Data structures and boundaries

- The directory-key map and source-ordered adjacency lists fit canonical lookup and deterministic dependency order. Cycle validation and dependency ordering each walk the graph in O(P + E), for P packages and E edges. Both are needed, but cycle validation can append the post-order when a node finishes. Use that result for the following checker round and preserve the checked graph's source-order cycle diagnostics. Keep the existing order query for independent consumers until there is a measured reason to cache it. [Cycle traversal](../../src/packages.odin#L591), [order traversal](../../src/packages.odin#L639), [emitter caller](../../src/emit_llvm.odin#L111).
- Keep the static graph path and the conditional discovery loop. The static path supplies incremental checkpoints at dependency boundaries. The conditional loop must prepare declarations before evaluating file-scope `when` and delay checking bodies until imports settle. If the file needs to be split, keep source loading and identity together and move preparation, selection, and graph ordering as a unit. [Static path](../../src/packages.odin#L31), [checkpoint creation](../../src/packages.odin#L113), [architecture](../compiler-architecture.md#package-preparation-and-source-selection).
- Directory enumeration should stay with package source discovery. Path identity helpers such as `path_under` and `stored_case` can sit alongside `canonical_dir` if they gain another caller. The ordered source list and transient normalized-path set serve distinct ordering and deduplication needs. The cost of scanning all overlays across packages is covered in the overlay review. [Package sources](../../src/packages.odin#L251), [path comparison](../../src/packages.odin#L514), [overlay review](overlays.md#simplification-and-boundaries).
