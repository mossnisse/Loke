# Review of `src/incremental.odin`

## Findings

### P3. Rebuild the active source view once per edited package

`reparse_edited_files` already detects each edited package once when clearing its import bindings. After replacing the files, it calls `rebuild_active_items` once per replacement. Editing `k` files of a package therefore walks all its source items `k` times. Each pass also recreates the pending `when` maps in the semantic arena if the package has an unsettled branch. Collect the edited packages during the first walk and rebuild each once after all replacements have been published. Keep the per-file sort by source index because it preserves batch diagnostic order across packages. [Replacement collection](../../src/incremental.odin#L215), [repeated rebuild](../../src/incremental.odin#L243), [active items and pending branches](../../src/select.odin#L17), [pending map allocation](../../src/select.odin#L103), [multi-file test](../../src/incremental_test.odin#L333).

### P3. Use the existing checkpoint order to avoid rescanning prior boundaries

`cache_package_checkpoint` searches every retained entry before saving one. Checkpoints are appended in increasing index order, and restoration truncates the table immediately after the restored checkpoint. When rechecking the restored package, its boundary can therefore only be the last entry. Use that entry for the duplicate check. The replay lookup can also scan from the end and stop at the first qualifying index, which handles the ordinary edit near the root without walking every older boundary. Keep ordered oldest-first eviction under the payload cap. [Checkpoint capture](../../src/incremental.odin#L55), [truncation](../../src/incremental.odin#L194), [replay lookup](../../src/incremental.odin#L269), [increasing package walk](../../src/packages.odin#L113).

### P3. Avoid indexing unchanged source text in the discovery probe

Most files visited by `compare_sources` are unchanged. `load_source` still registers each file and `make_source` counts and collects its line offsets before byte equality is known. The shortcut can compare raw loaded bytes first, then register only changed files for validation and parsing. Keep overlay resolution and source encoding checks in the source manager, and reuse its byte-reading path so batch and probe resolve the same input. A successful equality check already implies the same validated UTF-8 bytes as the preceding check. Measure this on a large prefix before changing the loader interface. [Comparison](../../src/incremental.odin#L167), [source reading](../../src/source.odin#L68), [line indexing](../../src/source.odin#L134), [invalidation contract](../compiler-architecture.md#invalidation-rules).

## Structure and verification

The probe and replay boundary is needed because input discovery must succeed before restoration invalidates the previous semantic state. Snapshotting arena bytes preserves stable pointers and cross-package mutations, including generic instances and open registries. The byte cap bounds the retained image payload, and a fresh analysis arena avoids reusing disposable results. Existing keyed directory and AST identity lookups and ordered package and source slices match the discovery and diagnostic requirements. Keep discovery and arena replay in this file, package parsing and selection in their existing phases, and final diagnostics and snapshot publication with the session. [Preflight and replay](../../src/incremental.odin#L257), [session publication](../../src/session.odin#L104), [incremental checking](../compiler-architecture.md#incremental-checking).

Static review traced restoration, discovery, and the existing fresh-session equivalence tests. No specification gap was established. [Equivalence tests](../../src/incremental_test.odin#L232).
