# Review of `src/hooks.odin`

## Findings

### P3. A zero-length array inherits move-only status from an element it never holds

`has_move_only_part_walk` visits the element type of `[0]T` through `lifecycle_owned_parts`. The same file deliberately skips that element when enumerating reachable hooks and finalizing copy and drop operations. The array rules describe a fixed array as one field per element with element-wise lifecycle, which implies that an empty array has no move-only part. Make the lifecycle walk skip empty arrays consistently. Keep type formation and alignment checks independent, since they still need the element type. [Ownership walk](../../src/hooks.odin#L219), [copyability check](../../src/hooks.odin#L328), [empty-array hook guard](../../src/hooks.odin#L299), [fixed arrays](../design.md#fixed-arrays), [element-wise lifecycle](../design.md#lifecycle-hooks-and-resource-types).

```loke
package main;
@(move_only) Handle :: struct { fd: int }
static_assert(is_copyable([0]Handle));
main :: proc() {}
```

The workspace compiler reports `L0387` for the assertion. The rule about what `[0]T` can copy follows from the element-wise description. The specification could also state the zero-length case explicitly, as it does for zero values. [Zero values](../design.md#types-with-no-zero-value).

### P3. Lifecycle traversal builds scratch arrays when the type already has a suitable representation

`lifecycle_parts` reserves a dynamic slice before it knows the type has parts. Finalization calls it for every underlying type, including scalars. For a non-empty fixed array, `type_parts` can return the existing element field as a one-item slice. For records, it builds the exact-size field slice and avoids resolving the same `Type_Info` again through `clone_part` for every field. Keep the existing cycle, `Uninit`, and empty-array guards and the exclusion of payloadless variants. [Scratch traversal](../../src/hooks.odin#L99), [indexed field lookup](../../src/hooks.odin#L566), [existing type parts](../../src/types.odin#L350), [finalization loop](../../src/hooks.odin#L54).

### P3. Hook queries resolve the lifecycle twice before checking their cache

`type_hooks` and `type_hooks_walk` each call `type_is_managed` and then call `lifecycle_of` again on the same type. A settled type pays for an extra map lookup. An open lifecycle may rerun the field walk and allocate a second entry in the semantic arena because the first result was deliberately removed from the cache. Read one entry per query and test its `managed` field directly, keeping the invalid-type guard. Apply the same pattern to the managed-part predicate before its callback. [Lazy lifecycle](../../src/hooks.odin#L125), [open result](../../src/hooks.odin#L169), [hook queries](../../src/hooks.odin#L261), [part predicate](../../src/hooks.odin#L635).

## Structure and data choices

The lazy checker cache, generated member enrollment, and finalized backend snapshot each have live callers. Keep the stable lifecycle entry while a recursive owning type is being checked, and preserve the separate enrollment flag so hypothetical lookup can create members without publishing them to emission. The backend snapshot keeps lowering independent of lazy member discovery. The walks over potentially recursive containers need to remember visited types, whereas finalized field-wise dependencies can stop at an intrinsic container and use the facts established by checking. Share part selection where those rules agree. A generated copy with a custom hook still stops its copy-hook walk at that hook, while drop continues through owned parts. [Lifecycle cache](../../src/hooks.odin#L125), [member enrollment](../../src/hooks.odin#L468), [hook behavior](../../src/hooks.odin#L282), [finalized lookup](../../src/hooks.odin#L120), [compiler architecture](../compiler-architecture.md#ownership-lifecycle-and-provenance).

Verification used the existing `lokec.exe -emit-ll` for the empty-array probe and static inspection of the callers and specification.
