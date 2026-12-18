# Review of `src/tree.odin`

## Interface generation retains memory across packages

The [interface loop](../../src/tree.odin#L112) creates a session and a temporary allocator guard per package. The [documentation builder](../../src/doc.odin#L6) assumes it can leave allocations until process exit. The guard covers temporary allocations, while [reading a previous interface](../../src/doc.odin#L63) and building the replacement use the ordinary allocator. Destroying the session leaves this work allocated for every package already visited.

I built the compiler with [allocation tracking](../../src/main.odin#L155) using `odin build src -out:tests/tmp/review-tree-1612/debug.exe -define:LOKE_TRACK_MEMORY=true`. Under `tests/tmp/review-tree-1612`, I created three trees named `c1`, `c4` and `c8`. Each child directory `p1` through `pN` held one `a.loke` with these contents.

```loke
package p;

A :: 42;
```

From the repository root, generate the interfaces once, then run each command with the files already current. Repeat with `c4` and `c8`.

```powershell
$root = 'tests/tmp/review-tree-1612'
& "$root/debug.exe" "$root/c1/..." -api -collection:base=base -collection:core=core
& "$root/debug.exe" "$root/c1/..." -api-check -collection:base=base -collection:core=core
```

Both commands succeeded and left the same allocations per run on Windows. The sizes include path strings and will vary with the checkout path. These counts measure allocations still live at command exit.

| Packages | Allocations | Bytes |
|---|---|---|
| 1 | 15 | 4,482 |
| 4 | 60 | 17,928 |
| 8 | 120 | 35,856 |

Scope the allocator change to the call to `write_interfaces`, following the [language server's temporary page](../../lsp/tools.odin#L149). Keep the temporary storage alive through diagnostic reporting and session teardown. Repeat the measurement and include a failed write to check diagnostic lifetimes. With [`root_only`](../../src/doc.odin#L53), visiting just the root ID would also avoid building the [list of imported project packages](../../src/doc.odin#L23) only to skip them.

## Structure and cost

- Keep [suffix parsing](../../src/tree.odin#L14) separate from [action selection](../../src/main.odin#L441). The [root tests](../../src/front_end_test.odin#L982) cover the drive separator and bare dots. The [shared file predicate](../../src/packages.odin#L252) keeps discovery consistent with package loading.
- The [walk](../../src/tree.odin#L51) sorts every entry and then scans twice. In one pass, record whether a source exists and collect the eligible child directory names. Append the parent once, then sort only the children. In a directory with `n` entries and `d` eligible directories this costs O(n + d log d) comparisons in place of O(n log n). Reuse the [path helper](../../src/paths.odin#L11) for the join. Keep the recursive call on the left of `&&` so a read failure never skips later siblings. The ordered package array preserves the [documented traversal](../compiler-guide.md#trees) and fixes the inputs before an action writes files.
- The [rewrite loop](../../src/tree.odin#L87) keeps one compiler until the whole tree is done. Both the [original](../../src/formatter.odin#L23) and [formatted copy](../../src/formatter.odin#L83) can stay registered until [destruction](../../src/semantic.odin#L1900). For large trees, consider reporting and releasing source storage per package. A temporary guard alone cannot release compiler-owned source bytes. Check diagnostic order and measure peak memory before changing this path.
- The [test driver](../../src/test_runner.odin#L67) and interface loop both initialize independent sessions, check roots, report diagnostics and combine statuses. Share the package setup if the rewrite path adopts that lifetime. Keep test execution, interface writing and rewrite policy separate. [Formatting](../../src/formatter.odin#L12) and [migration](../../src/migrate.odin#L18) already share the per-file loop.

## Verification

Reviewed all 130 lines against the working tree based on `12503f56`, including the [formatting](../../tests/corpus_test.odin#L2040), [interface](../../tests/corpus_test.odin#L2205) and [test tree](../../tests/corpus_test.odin#L1425) fixtures. Fresh Windows builds exercised `-fmt-check`, `-fmt`, `-migrate-check`, `-api-check` and `-api`. A malformed middle package produced L0220 and exit 1. Later nested packages were still listed and rewritten. Dot and underscore descendants were skipped. An empty tree returned 1. I found no incorrect output in these cases. Linux, directory links and unreadable directories were outside the live checks.
