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

### An implicit call that runs a block is not checked for what its operand holds

design.md "Globals while tasks run" refuses a call that reaches through what a global stores while tasks
it started run. A written call, a `drop` or `copy` hook, and an operator are checked, but not what the
language calls without either: a type's own `==`, `hash`, or `<` where it compares parts, hashes a key, or
sorts, and an iterator's `next`. Such a procedure would have to open a `parallel` block itself:

```loke
S :: struct { v: []mut int }               // `values: []mut int` is a global
impl S { equal :: operator(==) proc(a, b: S) -> bool { parallel { spawn work(); a.v[0] += 1; } return true; } }
f :: proc() -> bool { one := [1]S{S{values}}; return one == one; }
```

### Two arguments may lead to one mutable carrier through read-only pointers

design.md "Weakening and reborrows" has a call use every mutable carrier it reaches through its
arguments, and the callee is checked as if no two arguments led to one. A caller that gives it one twice
behind read-only pointers or views, where nothing copies the carrier, is accepted:

```loke
Items :: [dynamic]int;
both :: proc(a: ^ ^mut Items, b: ^ ^mut Items) {
	view := a^^[:];
	b^^.clear();
	print(view[0]);                              // reads freed memory
}
f :: proc() { items := Items{1}; p := &mut items; both(&p, &p); }
```

`p[:]` twice, `&r` twice for a record holding the pointer, and one record `Pair{&p, &p}` do the same, and
so does a callee that writes nothing and returns `Both{a^^[:], b^}`. What is refused already: `both` with
`^mut Items` parameters, at the call; the elements of one view or pack, in the callee; and a task given
such a pointer. A refusal by what each argument reaches would also refuse `compare(&r, &r)`, which writes
nothing, and calls with two nodes of one linked structure, whose carriers the checker does not tell apart.
[Compositional loan construction](open-questions.md#compositional-loan-construction) compares the rules
that would close it.

### A view of a global kept in another global is not followed between procedures

design.md "What is not checked" lists what is left to the programmer, and this is not on the list. A
body checks what it leaves in a global itself, and what a call may leave there of an argument, but not
what a call leaves there of another global, nor what an earlier call left there before this body ran:

```loke
table: [dynamic]int = {};
shared: []int = {};
publish :: proc() { shared = table[:]; }
wipe :: proc() { table.clear(); table.shrink(); }
f :: proc() { publish(); wipe(); print(shared[0]); }   // reads freed memory
```

With `shared = table[:];` written in `f`, or `publish(&table)` with an `@(escape=static)` parameter,
`wipe()` is `L0512`. Closing this takes a summary of which globals each body leaves in which others, and
a rule for a body that starts with one global borrowing another.

### A borrow from a `self: ^` slot of a `dyn` parameter cannot be returned

design.md "Borrowed dynamic interface values" gives a slot the viewed value, which outlives a procedure
that received the view. What a `self: ^` slot returns is taken to borrow the parameter holding the view
instead:

```loke
Source :: interface($Self: type) { slot view: proc(self: ^) -> []int; }
of :: proc(source: dyn Source) -> []int { return source.view(); }   // error[L0526]
```

With the slot written `proc(self)` it is accepted.

### A carrier stored back through a pointer is suspended for a later call

design.md "Weakening and reborrows" says that storing a carrier into itself suspends nothing. It does
where the place is reached through a pointer and the next use is a call given that place:

```loke
Node :: struct { value: int }
List :: struct { head: ^mut Node }
bump :: proc(list: ^mut List) { list^.head^.value += 1; }
f :: proc(list: ^mut List) { list^.head = list^.head; bump(list); }   // error[L0641]
```

With `list: inout List`, or with `list^.head^.value += 1` written in place of the call, it is accepted.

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

### Rotating many pointers in one assignment takes superlinear time to check

`p0, p1, ... = p1, p2, ...` over n mutable pointers takes 0.2 seconds at 120 and 1.4 at
240. Which storage a pointer may reach is one fact for the whole body, and each pass over the
statement brings what one pointer reaches to the next one only, so n passes go over n sets of n
places. Splitting the statement does not help. With the pointers in an array, `p[0], p[1], ... =
p[1], p[2], ...`, 120 take 0.7 seconds.

### Many reborrows kept lent in one loop take superlinear time to check

Repeating the loop's line n times takes 0.8 seconds at 50 and 4 at 100, as each `u` may point
at all the places those before it do, each two steps longer than the last:

```loke
N :: struct { n: int, kids: [dynamic]N }
f :: proc(root: ^mut N, c: bool) {
	cur := &mut root^;
	for (c) {
		{ u := &mut cur^.kids[0]; if (c) { cur = u; } cur^.n += 1; }
	}
}
```

With `p` a pointer lent throughout, 1000 blocks `{ u := &mut p^.x; u^ = 1; }` in a loop take 3.5
seconds. Pointers that may each name two storages are slow too: 1000 of
`{ p := &mut h^.a; if (c) { p = &mut g^.a; } p^ = 1; }` take 10.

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
- `Ordered_Map` gets about 60 errors. Its nodes are deeper than the checker tells places apart, so
  moving one entry is held to touch the others.

Leaving the copying members out for such an element, as `where is_copyable(T)` leaves them out of a
move-only one, would take a predicate that tells whether a type holds a mutable borrow.

An element that is a `dyn` view is refused in a `Deque`: `Deque(dyn I)` is `L0646` in `adopt`.
