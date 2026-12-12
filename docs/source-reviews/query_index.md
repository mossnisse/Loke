# Review of `src/query_index.odin`

## A field name disappears when a variadic argument becomes a view

Both literals initialize `Point.x`. The program checks, but `query_references` on the field lists only `x = 1`. At the second `x`, `query_at` returns false. [Snapshot contract](../compiler-architecture.md#snapshots-and-queries), [variadic parameters](../design.md#variadic-parameters).

```loke
package main;
Show :: interface($Self: type) { slot show: proc(self: ^) -> int; }
Point :: struct { x: int }
impl Point { show :: proc(self) -> int { return 1; } }
take :: proc(args: ..dyn Show) {}
main :: proc() {
    plain := Point{x = 1};
    _ = plain;
    take(Point{x = 2});
}
```

The checker records the field slot on the literal. Passing it to the pack then replaces the expression's type with `dyn Show` and saves `Point` in `erased_from`. The index looks for fields on the view, falls back to visiting the key as an expression, and finds no binding there. For field lookup, use the saved concrete type when present. Keep the converted type on the whole expression. Check both keys against the same field handle and require both spans in the reference list. [Slot recording](../../src/check_composite.odin#L186), [pack conversion](../../src/erased.odin#L125), [key indexing](../../src/query_index.odin#L295).

## The body of a capture literal loses its captured binding

```loke
package main;
main :: proc() {
    limit := 2;
    get := proc() -> int capture(bound = limit) { return bound; };
    _ = get();
}
```

`query_symbols` lists `bound` and `query_references` finds the use of `limit` in the clause. Yet `bound` has no references and `query_at` fails on the name in `return bound`. The checker reserves the written binding, then rewrites its read to a receiver and field named `self` and `capture$bound`. Both occupy the span of `bound`. Neither spelling passes the name check, and merging the receiver and field types at one span loses the type too. [Capture semantics](../design.md#capture-literals), [reserved binding](../../src/capture.odin#L128), [rewrite](../../src/capture.odin#L247), [method traversal](../../src/query_index.odin#L304), [name check](../../src/query_index.odin#L60), [merge](../../src/queries.odin#L227).

Preserve the capture binding ID on rewritten reads during lowering. Index the source read once with its resulting type, skipping the generated receiver and field for that read. For a borrow, the value includes the implicit dereference. Keep the spelling filter for unrelated generated nodes. Extend the [lowering tests](../../src/session_test.odin#L1334) with the example and a borrowed capture, checking the body use resolves to the capture and the initializer to the outer local.

## Structure and cost

- An ordinary written identifier adds two occurrences at the same span, one for its type and one for the name and type. Each position and reference scan visits both. Emit one combined occurrence for a written identifier, preserving `type_value` and the empty entry that prevents falling back to an enclosing expression on an unresolved name. Selectors still need separate spans for the full expression and the selected name. [Expression walk](../../src/query_index.odin#L260), [position scan](../../src/queries.odin#L202), [reference scan](../../src/queries.odin#L145).
- Share the field loop for named and anonymous records, including the attribute walk over an empty slice when absent. Both already use `Field`. The identical generic parameter and constraint walks for records and interfaces can likewise share a helper. Keep variant and requirement processing in their respective cases. [Record and interface cases](../../src/query_index.odin#L318), [record shapes](../../src/ast.odin#L717).
- Keep both entry paths and the temporary pointer set. A declaration reachable through several symbols needs one visit, while different instantiations with the same span can resolve differently. Visiting written syntax first preserves the original declaration extent. The index should collect checked facts and let the snapshot code reconcile conflicting instances and sort scopes. [Entry paths](../../src/query_index.odin#L21), [extent](../../src/query_index.odin#L78), [scope construction](../../src/queries.odin#L594).

## Verification

Reviewed the complete file at `d4668d7d`. Windows session probes checked both programs without diagnostics and queried the resulting snapshots. The probes exercised the compiler API directly. Editor behavior and performance were not measured.
