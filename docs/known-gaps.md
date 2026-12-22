# Known gaps

Divergences between the specification documents and the shipped implementation,
with a minimal reproduction for each. A gap leaves this file when the
implementation matches the specified behavior — not when the spec is reworded
to match a bug, unless the rewording is the intended fix.

## Gaps

### A place four pointers below a parameter conflicts with a sibling field

[Weakening and reborrows](design.md#weakening-and-reborrows) lets a carrier be
used for a place that does not overlap one borrowed through it, such as another
field. `three` below compiles. `four`, the same body one pointer further down, is
`L0641` at `t^.other`, and so is a `foreach (&mut n in t^.kept)` that reads
`t^.other` or stores into `n`.

```loke
package main;
Refs :: struct { kept: [1]^int, other: ^int }
A3 :: struct { below: ^mut Refs }
A2 :: struct { below: ^mut A3 }
A1 :: struct { below: ^mut A2 }
A0 :: struct { below: ^mut A1 }
three :: proc(top: ^mut A1) {
	t := top^.below^.below^.below;
	n := &mut t^.kept[0]; x := t^.other; n^ = x;
}
four :: proc(top: ^mut A0) {
	t := top^.below^.below^.below^.below;
	n := &mut t^.kept[0]; x := t^.other; n^ = x;
}
main :: proc() {}
```

What a parameter reaches that far down is one loan, which stands for every depth
below. [Minimum provenance precision](design.md#minimum-provenance-precision)
allows merging, but asks a diagnostic a limit causes to name that limit and to
call the dependency possible; this one says the reborrow "is still in use".
