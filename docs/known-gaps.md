# Known gaps

Divergences between the specification documents and the shipped implementation,
with a minimal reproduction for each. A gap leaves this file when the
implementation matches the specified behavior — not when the spec is reworded
to match a bug, unless the rewording is the intended fix.

## Gaps

### A borrowed method and its pointer signature have different identities

[Receiver forms](design.md#receiver-forms) gives the stored method the same
pointer signature as `read_free`. The assignment fails with L0310, with
`proc(^Cell) -> int` on both sides. Reversing the assignment works. Both
[type identity checks](source-reviews/semantic.md#a-borrowed-method-and-its-pointer-signature-get-different-types),
`type_of(Cell.read) == type_of(read_free)` and the same of their `typeid_of`,
also disagree.

```loke
package main;
Cell :: struct { n: int }
impl Cell { read :: proc(self: ^) -> int { return self.n; } }
read_free :: proc(p: ^Cell) -> int { return p.n; }
main :: proc() { f := Cell.read; f = read_free; }
```

The method's type records a borrowed `Cell` where `read_free`'s records a
`^Cell`, and the first converts to the second only. That difference is also
what lets a call through the stored method take the value or its address, as
the same section requires and `tests/run/proc_borrow_contracts.loke` pins, for
a copy of it, an array of it and a generic parameter bound to it alike. One
identity therefore needs a decision first, recorded under
[Borrowed method values](open-questions.md#borrowed-method-values).
