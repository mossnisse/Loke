# Known gaps

Divergences between the specification documents and the shipped implementation,
with a minimal reproduction for each. A gap leaves this file when the
implementation matches the specified behavior — not when the spec is reworded
to match a bug, unless the rewording is the intended fix.

## Gaps

### Two compile-time cursors over one named array constant lend different storage

The program below prints `false true`. Both cursors borrow the same named
constant, so their first elements should have the same address during both
calls. [Materialization](design.md#materialization).

```loke
package main;
import "core:fmt";

XS :: [2]int{1, 2};
same :: proc() -> bool {
    a := XS.iter();
    b := XS.iter();
    switch (a.next()) {
    case .some(x):
        switch (b.next()) {
        case .some(y): return x == y;
        case .none: return false;
        }
    case .none: return false;
    }
}
FOLDED :: same();
main :: proc() { fmt.println(FOLDED, same()); }
```

### A compile-time method call cannot borrow an element of a returned map

`make_map()[1].read()` reports `L0341` while initializing `N`. The returned
map owns the element for the duration of the call. The same expression at
runtime returns 7. [Maps](design.md#maps), [temporaries and procedure
boundaries](design.md#temporaries-and-procedure-boundaries).

```loke
package main;
Value :: struct { n: int }
impl Value { read :: proc(self: ^) -> int { return self.n; } }
make_map :: proc() -> map[int]Value { return map[int]Value{1 = Value{7}}; }
get :: proc() -> int { return make_map()[1].read(); }
N :: get();
main :: proc() { assert(N == 7); }
```

### Compile-time map iterators fail while constructing the cursor or view

The initializer below reports `L0593` even though the procedure discards the
cursor before asking for an entry. Order can first affect the result at
`next()`. Conversely, a traversal using
`foreach (k in m.keys().copied()) { total += k; }` with an integer `total`
reports `L0341` while constructing the keys view. A direct loop over
`m.keys()` reports the map traversal diagnostic `L0593`.
[Maps](design.md#maps), [iteration adapters](design.md#iteration-adapters).

```loke
package main;
get :: proc() -> int {
    m := map[int]int{1 = 2};
    _ = m.iter();
    return m.len();
}
N :: get();
main :: proc() { assert(N == 1); }
```
