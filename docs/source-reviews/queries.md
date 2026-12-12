# Review of `src/queries.odin`

## A loop binding hides the iterable too early

The checker accepts this program. At the second `numbers` in the header, `query_at` resolves the package constant while `query_visible` lists the loop variable in its place. In the body both queries correctly report the loop variable. Completion can offer an element where the array is in scope. Rename also relies on this answer to check for conflicts. [Completion](../../lsp/editing.odin#L118), [rename](../../lsp/rename.odin#L440).

```loke
package main;
numbers :: [2]int{1, 2};
main :: proc() {
    foreach (numbers in numbers) { _ = numbers; }
}
```

The checker [checks the iterable](../../src/iteration_foreach.odin#L28) before [binding the element](../../src/iteration_foreach.odin#L449). The index records [the whole loop](../../src/query_index.odin#L174) as a region. [Scope assignment](../../src/queries.odin#L639) and [the name-end test](../../src/queries.odin#L263) then admit the binding throughout the iterable. Record the start of the body as the visibility boundary for these bindings during indexing. Keep the existing initializer rule for ordinary locals. Test both positions above by comparing handles, since comparing names alone misses the error.

## Generic signatures lose the parameter names

For `identity :: proc(value: $T) -> T { return value; }`, querying the declaration after a call to `identity(1)` returned `proc(value: $T) -> T` with an empty parameter array. [Signature construction](../../src/queries.odin#L544) takes text from syntax but sizes the names from the resolved symbol. A template can have only the former. [Signature help](../../lsp/editing.odin#L250) uses those slots for named arguments and highlighting. Read the template's written parameter groups in order, preserving a slot per name and one empty slot for an unnamed parameter, as [slot parameter names](../../src/erased.odin#L679) do. Keep semantic names for synthesized signatures. Extend the [generic signature test](../../src/session_test.odin#L539) to check `["value"]` alongside the text.

## Member lookup accepts a stale type

Capture `p` in `p.x` for `Point :: struct { x: int }` and `p := Point{1};`. Recheck the same file and pass `query_members` a position with the new location snapshot and the old type handle. It returned success and `x` stamped with the new snapshot. Changing only the symbol's snapshot ID also succeeded. A current type handle with ID `max(u32)` returned success and an empty list. With different source, the old ID can name an unrelated type. [The snapshot contract](../compiler-architecture.md#snapshots-and-queries) requires rejection in all three cases.

[Member lookup](../../src/queries.odin#L297) checks the location but uses raw symbol and type IDs. Validate each nonzero handle against the current snapshot and table bounds before allocating the result. Reuse the checks in [symbol and type queries](../../src/queries.odin#L127). Allow absent components, including the [type-only position constructed by rename](../../lsp/rename.odin#L503) and a package alias without a type. Add these cases to the [stale handle tests](../../src/session_test.odin#L735).

## Structure and cost

- [Reference lookup](../../src/queries.odin#L145) validates and canonicalizes the handle twice when including its definition. Read the already validated canonical symbol's definition directly. The span set still serves a purpose because clones share written uses. Each call scans every file's occurrences. If repeated reference requests dominate, measure a per-canonical-symbol list built once at capture against its memory and startup cost.
- [Members](../../src/queries.odin#L346) and [variants](../../src/queries.odin#L360) repeat spelling checks, deduplication, handle construction and insertion. Share the final insertion step, keeping visibility and receiver checks on symbols and payload handling on variants. Preserve first-match precedence before sorting.
- Keep the [two nesting sweeps](../../src/queries.odin#L634). One finds lexical regions by name position and the other finds strictly enclosing declarations by extent. Grouped names sharing an extent need the latter's tie rule. The sorted spans and stacks avoid a search of every region for each binding. These passes belong together on the construction side of the snapshot. Readers can continue to use indexed arrays without modifying compiler state.

## Verification

Reviewed the complete file at `d4668d7d`. A Windows Odin probe imported the compiler and checked an in-memory package containing the examples above. It compared binding locations, read the generic template's signature and repeated member lookup after a fresh check. The observations concern snapshot queries. Editor effects and performance were assessed from source.
