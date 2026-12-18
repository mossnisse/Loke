# Review of `src/typeid.odin`

## Anonymous labels retain temporary keys

[The standalone key builder](../../src/typeid.odin#L290) allocates its memo in scratch storage but puts every recursively built string in the semantic arena. Its only production caller, [`anon_label`](../../src/semantic.odin#L1680), copies each key into a temporary builder and retains only the final concatenated label. A record with 100 fields of the same nested type builds and retains 100 copies of that type's key tree. [Bounding a key](../../src/typeid.odin#L323) limits the returned string's length but leaves the original builder storage in the arena.

Use temporary storage for the standalone walk, document the returned string's lifetime, and scope the temporary allocations to label construction. Keep the final concatenation in the semantic arena. With [freezing](../../src/typeid.odin#L112) already using temporary storage, both walks could then use the same allocator without carrying it in `Sort_Keys`. Keep separate memos until checking finishes because an unfinished type can leave a [cycle sentinel](../../src/typeid.odin#L313) in a parent key.

Measure semantic arena growth for many repeated nested fields before and after the change. Verify the label survives a scratch reset and rerun the [nested key tests](../../src/front_end_test.odin#L441).

## Simplify metadata traversal

- [Lines 130–133](../../src/typeid.odin#L130) can drop the reassignment through `underlying_info`. The branch excludes exactly the one kind [`type_underlying`](../../src/types.odin#L36) can unwrap.
- [Lines 155–163](../../src/typeid.odin#L155) walk the underlying chain even for metadata alone or a distinct type whose components the branch skips. A chain of N distinct wrappers can incur a quadratic number of unwrap steps here. For formatting, use [`type_components`](../../src/types.odin#L400) directly on the original type and return. It includes the [immediate wrapped type, map key and value](../../src/types.odin#L357), plus enum backing types. This also avoids processing map edges twice. Keep `type_info_relations` for metadata alone so iterator internals stay private. Check distinct chains, enums, maps and recursive records with and without formatting.

One ordering detail matters here. Maps currently request the value before the key. `type_components` visits the key first. The [stable sort](../../src/typeid.odin#L119) preserves request order for tied keys, so check that changing this order preserves IDs before removing the separate map visit.

## What to keep

The [appendable worklist](../../src/typeid.odin#L103) and membership lookup terminate cycles without recursive traversal. Preserve the [freeze pass](../../src/typeid.odin#L115) and its shared memo. Sorting by structural keys keeps allocation order out of observable IDs. The [constant comparison](../../src/typeid.odin#L45) correctly delays comparisons between symbolic IDs and nonzero bit patterns under [the language rules](../design.md#type-and-typeid).

This was a static review. I found no confirmed language behavior defect. The allocation and traversal costs above follow from the code and have not been benchmarked.
