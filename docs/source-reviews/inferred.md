# Review of `src/inferred.odin`

## Findings

### P3. A singleton carrier path is rendered as the whole parameter

The summary producer records a row even for a record with one carrier path. The renderer requires `len(shape) > 1` before reading the matching row, which discards the field detail. Render every matching, nonempty row. Keep the whole-parameter fallback for a missing or mismatched row because the analysis uses that to represent a widened dependency. [Path rendering](../../src/inferred.odin#L66), [summary producer](../../src/borrow_summaries.odin#L618), [inferred-line field paths](../compiler-guide.md#inferred-lines).

```loke
package inferred_probe;

@(public) Pair :: struct { @(public) left: string_view, @(public) count: int }
@(public) left_of :: proc(pair: Pair) -> string_view { return pair.left; }
```

The workspace compiler's `-api` output says ``result borrows `pair` ``. The existing two-view fixture prints `pair.left` for the same field access. [Two-view control](../../tests/api/inferred/api.loki#L22).

### P3. A late parameter's allocator dependency can disappear from the interface

The region analysis puts dependencies beyond its 64 parameter bits in `crowded_params`. The renderer only consults the bits and prints no fact for the wider dependency. Recognize the summary's conservative fallback and report an unqualified parameter-backed dependency. Naming one allocator would require more precise summary data. Use `region_has_param` for the existing per-index query so the renderer does not copy the region encoding. [Region rendering](../../src/inferred.odin#L26), [overflow summary](../../src/region.odin#L248), [parameter predicate](../../src/region.odin#L295), [inferred-line allocator facts](../compiler-guide.md#inferred-lines).

To reproduce, add `import "core:mem";` and this declaration to a package, then run `lokec <package-dir> -api`. Replace `p0` with `p0, p1, ..., p63`, listing all 64 names before the shared `: int`.

```loke
@(public) allocate :: proc(p0: int, allocator: Allocator) -> [dynamic]int {
    out: [dynamic]int via allocator = {};
    out.append(1);
    return out;
}
```

With 63 integer parameters the API reports ``result is backed by `allocator` ``. With 64 it omits the line. This is a documentation limit of the current analysis representation. The generated interface remains valid.

### P3. Formatting scratch can outlive the returned facts

`inferred_facts` passes the caller's allocator to `borrowed_paths` and `state_owners`. They allocate intermediate slices and strings that are copied into final phrases. Only the final slice and phrases are returned, so a caller using a reclaimable allocator has no way to release the intermediate allocations. Use the existing temporary allocator for helper results. The actual interface and hover callers already have pass- or request-scoped allocation, so this chiefly clarifies ownership at `query_inferred`. [Intermediate values](../../src/inferred.odin#L37), [query ownership](../../src/queries.odin#L179), [hover caller](../../lsp/requests.odin#L233).

### P3. Deduplicate package IDs before searching their import reachability

`state_owners` only remembers accepted packages. Every global from the same excluded package can repeat a traversal and allocate another visited map and worklist. Track whether a package has been seen independently of whether it is reported. If workloads with many distinct packages still make the walks significant, collect reachable packages once for the call. Keep the ordered result slice for first-encounter order. [Owner collection](../../src/inferred.odin#L119), [import traversal](../../src/inferred.odin#L153).

## Structure and verification

Keep the shared presentation boundary. Interface generation and hover both need the same phrasing and package filter, while result and effect analysis should continue to publish semantic data without formatting it. The ordered parameter scan and path deduplication are suitable for the currently bounded carrier shape. The package graph walk needs a visited set because an import can be reachable along multiple paths. [Interface caller](../../src/doc.odin#L565), [hover caller](../../lsp/requests.odin#L233), [carrier shape bound](../../src/carrier_shape.odin#L52), [stable interface rationale](../comments.md#inferred-facts-are-shown-not-promised).

Verified both output cases using the workspace compiler's `-api` mode and reviewed the allocation and traversal paths statically. The probes concern inferred documentation. They establish no language specification divergence.
