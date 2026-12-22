# Known gaps

Divergences between the specification documents and the shipped implementation,
with a minimal reproduction for each. A gap leaves this file when the
implementation matches the specified behavior — not when the spec is reworded
to match a bug, unless the rewording is the intended fix.

## Gaps

### An `inout` result in a `..dyn I` pack does not keep its borrow

[`inout` results](design.md#inout-results) loans the caller's root exclusively for
as long as the result is in use. An `inout` result, or a part of one, given to a
[`..dyn I` parameter](design.md#variadic-parameters), as each argument of
`fmt.println` is, is viewed where it lies, but checked as if a temporary held it. An
explicit `(dyn I)(&pick(inout d))` is checked as it should be. The program compiles,
and the first argument prints what `empty` left in the storage `pick` named.

```loke
package main;
import "core:fmt";
pick :: proc(d: inout [dynamic]string) -> inout string { return inout d[0]; }
empty :: proc(d: inout [dynamic]string) -> int { d.clear(); d.shrink(); return d.len(); }
main :: proc() {
	d := [dynamic]string{"one".copy(), "two".copy()};
	fmt.println(pick(inout d), empty(inout d));   // accepted; should be L0511
}
```

Keeping the borrow would also reject `fmt.println(grid[0], grid[1])` where
`operator([])` has an `inout` result, as `fmt.println(p(&mut d)^, p(&mut d)^)` is
rejected for a `p` returning `^mut T`. Viewing a copy of the value, where its type
can be copied without a hook or an allocation, would keep the common case.
