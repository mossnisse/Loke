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

### An operator's operands are copied without a copy-cost warning

[Copy-cost diagnostics](compiler-guide.md#copy-cost-diagnostics) says the
warnings cover every copy the ownership rule makes, argument copies among
them. An operand of a declared operator is copied as an argument is, and
nothing reports it: the program below copies `big` twice, 8192 bytes each, and
warns once.

```loke
package main;
Big :: struct { words: [1024]u64 }
impl Big {
	holds :: operator(in) proc(index: int, big: Big) -> bool { return big.words[index] != 0; }
}
main :: proc() {
	big: Big = {};
	a := 3 in big;          // copies 8192 bytes, and no warning
	b := Big.holds(3, big); // the same copy, and L0507
	_ = a; _ = b;
}
```

The copy is within [parameter semantics](design.md#parameter-semantics-and-abi-lowering),
which lets an implementation pass the argument where it is and requires no
copy, and `lokec` shares only a managed owner. An aggregate that is not one is
copied to a temporary for every call, and `-opt=speed` keeps the copy: with an
`Index_Set(65536)` reached through a pointer, `i in set` takes 62 ns and
`set.contains(i)`, whose receiver is a pointer, 0.6 ns. So an operator on a
large inline value costs its operands' size whatever its body reads, and the
missing warning is what would have said so. `core:container` names the members
to use instead under [index sets](standard-library.md#corecontainer-index-sets).

### An interface file's inferred lines can differ between targets

[Inferred lines](compiler-guide.md#inferred-lines) says a procedure inside a
`when` gets no line, because it is checked for one target and the file is every
target's, so the lines are the same wherever the package is checked. A
procedure outside a `when` gets its lines from what it calls, and when that is
selected by a `when` they are one target's:

```loke
@(public)
package probe;

/// Counts a call.
bump :: proc() { bump_native(); }

when (LOKE_OS == .Windows) {

@(private) bump_native :: proc() {}

} else {

@(private) calls: int = 0;
@(private) bump_native :: proc() { calls += 1; }

}
```

`lokec probe -api` writes `// inferred: writes package state` above `bump` on
Linux and no line on Windows, so `-api-check` of the committed file fails on
one of them. A result contract that reaches the selected procedure has the same
gap.

This is why `core:term` still declares `Raw_Mode`, `begin_raw`, and their
members once in each branch of its `when`, with the doc comments written
twice, against the [review](source-reviews/core-term.md) that asks for one
declaration: its Linux branch keeps the saved settings in package variables,
and its Windows branch in atomics, which are no write. `core:os` and `core:fs`
declare their public procedures once over a private procedure for each target,
and their lines agree only because both branches write the same state.

A fix has to leave out what a procedure takes from a `when`: at the least a
write of, or a borrow of, a variable declared inside one.

### A lent pack ties what the callee keeps to a temporary argument

[Variadic parameters](design.md#variadic-parameters) bounds what a pack's
elements hold by the parameter's escape level, so a `..^T` pack declared
`@(escape=stored)` may keep a copy of a lent value and what the copy borrows;
only the pack, or a borrow of an element in it, may not outlive the call. A
value written at the call is lent from a temporary, and the checker treats what
the callee stored as borrowing that temporary, so the next use of the
destination is `L0513`:

```loke
package main;
Shelf :: struct { names: [dynamic]string_view }
shelve :: proc(shelf: inout Shelf, @(escape=stored) names: ..^string_view) {
	foreach (name in names) { shelf.names.append(name^); }
}
main :: proc() {
	shelf: Shelf = {};
	shelve(inout shelf, "b");
	_ = shelf.names.len(); // L0513: this pointer is used after this temporary has ended
}
```

The copy `shelf` keeps views the literal's static storage, not the temporary
that held the `string_view`. A named place is accepted, and may be reassigned
while `shelf` is live, so only the temporary is over-approximated. In
`core:container` this makes `names.try_append("ada", "grace")` on a
`Deque(string_view)` an error where `names.append("ada", "grace")`, whose pack
is `..T`, is accepted, and it is why the copying `append` of `Small_Array` and
`Deque` cannot take `..^T`, which would halve its copies. Found by
[the review of `core/container`](source-reviews/core-container.md).

### A slice expression lent to a `..^[]T` pack overflows the compiler's stack

`lokec` ends with a stack overflow (exit status `0xC00000FD` on Windows) and
prints nothing for a slice expression passed to a variadic parameter that lends
slices:

```loke
package main;
count :: proc(runs: ..^[]int) -> int { return runs.len(); }
main :: proc() {
	local := [3]int{1, 2, 3};
	_ = count(local[:]);
}
```

Binding the slice first (`view := local[:]; _ = count(view);`) compiles. The
call is one [Variadic parameters](design.md#variadic-parameters) allows: the
argument is lent from a temporary of the call expression.
