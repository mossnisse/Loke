# Known gaps

Divergences between the specification documents and the shipped implementation,
with a minimal reproduction for each. A gap leaves this file when the
implementation matches the specified behavior — not when the spec is reworded
to match a bug, unless the rewording is the intended fix.

## Gaps

### A switch over a map element copies its payload

A `switch` over a place borrows it and binds the payload where the subject
stores it, and a map element is such a place. `switch (m[k])` binds a copy
instead, at run time and in compile-time evaluation alike: the checker types a
map index as a place only where it is written to, so the subject is a value.
The example prints `false`. The same program over a `[dynamic]Value` prints
`true`. [Switch ownership](design.md#switch-ownership), [places and
overlap](design.md#places-and-overlap), [source
review](source-reviews/eval_stmt.md#confirmed-specification-gaps).

```loke
package main;
import "core:fmt";

Value :: union { num: int, empty }
probe :: proc() -> bool {
    slots := map[int]Value{0 = .num(1)};
    switch (slots[0]) {
    case .num(first):
        switch (slots[0]) {
        case .num(second): return &first == &second;
        case .empty: return false;
        }
    case .empty: return false;
    }
}
main :: proc() { fmt.println(probe()); }
```

### Compile-time evaluation refuses some iterators

A compile-time call may use ordinary control flow on its executed path, and
evaluation runs a `foreach` over a user iterator. It still stops with `L0341` on
an iterator whose `next` lends only part of its element (the record yield mode)
and on a synthesized adapter such as `xs[:].copied()`, though both are
deterministic. `COPIED` and `LENT` in
[eval_iterator.loke](../tests/err/eval_iterator.loke) reproduce both.
[Compile-time procedure
evaluation](design.md#compile-time-procedure-evaluation), [yield
modes](design.md#yield-modes).
