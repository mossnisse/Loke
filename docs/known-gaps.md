# Known gaps

Divergences between the specification documents and the shipped implementation,
with a minimal reproduction for each. A gap leaves this file when the
implementation matches the specified behavior — not when the spec is reworded
to match a bug, unless the rewording is the intended fix.

## Gaps

### A slice of a constant in an initializer has storage of its own

design.md "Materialization" has every use of a constant that needs storage share one object. A slice
is written out where it is a global's initializer or a constant's value, so its elements are not those
that `&C[0]` names, and the program holds them twice:

```loke
C :: [3]int{1, 2, 3};
all: []int = C[:];
main :: proc() { fmt.println(&all[0] == &C[0]); }   // false
```

A pointer in the same place is an address in the shared object, and a slice of a constant's elements
could be one with a length. For the same reason a pointer to an element of a constant slice,
`&L[0]` with `L :: []int{1, 2};`, is no constant (`L0341`).

### Names in a generic declaration that nothing instantiates are not all checked

design.md "Predeclared names" reserves `true`, `false`, and `nil` from every parameter, but a
parameter of a generic procedure is only declared in an instance. So these are accepted until a
call makes one, and then give `L0700` and `L0304`:

```loke
f :: proc(true: $T) {}
g :: proc(x: $T, x: int) {}
main :: proc() {}
```

A `$` name itself is checked at the declaration. Two of one name in `struct($T: type, $T: type)`
are not, and the first instance reports `L0432`, that its arguments disagree. The compiler in Loke
does the same, so that the two can be compared.

### Nested union argument expansions take exponential time to compile

An argument written before a `..u` is checked once per variant (design.md "Union
argument expansion"), so an expansion nested there is checked and emitted once per
combination: n levels over a union of v variants are vⁿ calls. The borrow report then
takes time quadratic in the size of that body. Ten levels over two variants take
0.6 seconds, and each further level more than twice as long:

```loke
U :: union { a: int, b: int }
add :: proc(n: int, a: int = 0, b: int = 0) -> int { return n + a - b; }
total :: proc(u: U) -> int { return add(add(add(0, ..u), ..u), ..u); }
```

Binding each inner call to a local first makes it linear. The compiler could do the same,
by evaluating a nested expansion once into a local of its own ahead of the switch, but the
switch has no place for one, and each phase that reads an expansion would need to know of
it. That is more than the problem is worth until a program nests more than a few levels.

### A chain of some tens of thousands of declarations overflows the stack

design.md "Constant declarations" lets one name another that is written later, so a constant is checked while
the one that asks for it is. Of 30,000 such, the compiler stops without a word:

```loke
K0 :: K1 + 1;
K1 :: K2 + 1;
// ... and so on, up to
K30000 :: 0;
main :: proc() {}
```

Written the other way round, or with 20,000 of them, they compile. Evaluation and the parser ask how much of the
stack is left (`stack_remaining`) and report an error, which checking a declaration could do too. The
compiler in Loke does, and says of a chain of more than some 3,000 that it is not ported.

### Comparing records that hold another twice takes exponential time to compile

A `==` between two records compares each field where it is written, and those of a field that is a
record in the same place. So where each of n records holds the one before twice, comparing the last
emits 2ⁿ comparisons. This is as much as the program compares, but ten levels are 0.4 MB of LLVM IR,
twelve are 1.6, and fourteen are 6.4:

```loke
R0 :: struct { a: int }
R1 :: struct { l, r: R0 }
R2 :: struct { l, r: R1 }
main :: proc() {
	a, b: R2 = {}, {};
	assert(a == b);
}
```

One procedure for the comparison of each record would make the IR linear.

### Rotating many pointers in one assignment takes superlinear time to check

`p0, p1, ... = p1, p2, ...` over n mutable pointers takes 0.3 seconds at 120 and 1.8 at
240. Which storage a pointer may reach is one fact for the whole body, and each pass over the
statement brings what one pointer reaches to the next one only, so n passes go over n sets of n
places. Splitting the statement does not help. With the pointers in an array, `p[0], p[1], ... =
p[1], p[2], ...`, 120 take 0.7 seconds and 240 take 10.

### Many reborrows kept lent in one loop take superlinear time to check

Repeating the loop's line n times takes 0.1 seconds at 50, 0.6 at 100, 1.3 at 200, and 4 at
400, as each `u` may point at all the places those before it do, each two steps longer than the
last:

```loke
N :: struct { n: int, kids: [dynamic]N }
f :: proc(root: ^mut N, c: bool) {
	cur := &mut root^;
	for (c) {
		{ u := &mut cur^.kids[0]; if (c) { cur = u; } cur^.n += 1; }
	}
}
```

### Most `core:container` types take no element that holds a mutable borrow

`[dynamic]^mut T`, `Slot_Map(^mut T)`, and `Enum_Array(E, ^mut T)` hold mutable pointers, and a
`Deque`, a `Small_Array`, a `Priority_Queue`, or an `Ordered_Map` should too, of `^mut T`, `[]mut T`,
or a record holding one. The borrow checker refuses the container's own code for such an element,
also where the program uses none of the members that are refused:

```loke
import "core:container";
E :: struct { n: int }
f :: proc() { x := E{}; q := container.Small_Array(^mut E, 2){}; q.append(&mut x); }   // error[L0641], in small_array.loke
```

- `Small_Array` and `Deque` are refused where they append copies of a pack `..^T`. Two pointers of a
  pack may be equal, as in `q.append(p, p)`, and the container would then hold one mutable borrow
  twice. Nothing refuses that at the call.
- `Deque` is also refused where it clones itself with its own iterator. The checker does not know
  that a program's iterator lends each element once.
- `Priority_Queue` gives its order two elements by value, `less(values[at], values[parent])`, and
  nothing tells the checker that `at` and `parent` differ.
- A sort is refused for the same reason: `core:slice` compares `less(values[a], values[b])` for
  such an element, so `xs.sort()` is ten errors there.
- `Ordered_Map` gets about 60 errors. Its nodes are deeper than the checker tells places apart, so
  moving one entry is held to touch the others.

Leaving the copying members out for such an element, as `where is_copyable(T)` leaves them out of a
move-only one, would take a predicate that tells whether a type holds a mutable borrow.

An element that is a `dyn` view is refused in a `Deque`: `Deque(dyn I)` is `L0646` in `adopt`.

### A record handed back by a call mixes the regions of its fields

A record of strings that a procedure takes by `move` and returns is taken to be backed, in each
field, by all that backed the whole of it. Sending a field that took nothing from the caller is then
refused, though it is accepted with `Pair{near = w.names.clone()}` written in place:

```loke
import "core:thread";
same :: proc(x: move Pair) -> Pair { return x; }
Pair :: struct { near: [dynamic]string, far: [dynamic]string }
Writer :: struct { names: [dynamic]string }
serve :: proc(out: move thread.Sender([dynamic]string), w: move Writer) {
	r := same(Pair{near = w.names.clone()});
	switch (out.send(r.far.clone())) {   // error[L0726]: backed by a region received through `w`
	case .ok:
	case .err(_):
	}
}
```

With `[dynamic]int` for the fields it is accepted. Nothing unsafe is accepted.

### A place returned out of a recursion is held to be in every `inout` argument

What a procedure returns `inout` is in the arguments its body takes it from. A call of a procedure
that is still being summarized, as one of itself is, is taken to return a place in any `inout`
argument, and that stays in the summary:

```loke
Pair :: struct { at: int }
pick :: proc(a, b: inout Pair, depth: int) -> inout int {
	if (depth == 0) { return inout a.at; }
	return inout pick(inout a, inout b, depth - 1);
}
use :: proc(a, b: inout Pair) {
	at := &mut pick(inout a, inout b, 3);
	b.at = 1;   // error[L0511]: `b` is still borrowed
	at^ = 2;
}
```

It is meant for a body that reaches the place by unsafe means, as a lock's guard does, whose
summary names nothing. That is only known once the recursion has settled. Nothing unsafe is accepted.
