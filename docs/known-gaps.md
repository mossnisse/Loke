# Known gaps

Divergences between the specification documents and the shipped implementation,
with a minimal reproduction for each. A gap leaves this file when the
implementation matches the specified behavior — not when the spec is reworded
to match a bug, unless the rewording is the intended fix.

## Gaps

### A borrow of a constant is no evaluated result

design.md "Materialization" lets a borrow of a materialized constant be stored in
a global. Written as the global's own initializer it is `L0341`, since a folded
constant has no form for an address:

```loke
C :: 4;
at: ^int = &C;   // error[L0341]
```

Assigning the global when the program starts works.

### A block does not see that a parameter is a view stored in a global

design.md "Globals while tasks run" lets neither a task nor its parent reach through a `[]mut T` stored
in a global while a task runs. A procedure that opens the block and writes through a parameter is
checked without its callers, and only a borrow of a global itself is checked at the call. Once
`values = table[mut :]` has run in another procedure, `f(values)` is accepted, though the two race:

```loke
table: [2]int;
values: []mut int;
work :: proc() -> int { return table[0]; }
f :: proc(p: []mut int) -> int {
	r: int;
	parallel { spawn r = work(); p[0] += 1; }
	return r;
}
```

Refusing every such call would refuse one that uses the view only before the block, so it needs a
summary of which parameters a procedure reaches through while its tasks run.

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

`p0, p1, ... = p1, p2, ...` over n mutable pointers takes 0.1 seconds at 60, 0.7 at 120, and 5 at
240. Which storage a pointer may reach is one fact for the whole body, and each pass over the
statement brings what one pointer reaches to the next one only, so n passes go over n sets of n
places. Splitting the statement does not help. With the pointers in an array, `p[0], p[1], ... =
p[1], p[2], ...`, 120 take 6 seconds.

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

### What an element borrows is lost through an iterator that lends it

design.md "Values that contain borrows" lets a view that was stored in a container outlive it, and a
`foreach` over a dynamic array or a slice does so. Over an iterator whose `next` returns a pointer,
`Deque`'s and `Set`'s included, the element is held to borrow the container too:

```loke
lent :: proc(xs: [dynamic]string_view) -> string_view {
	foreach (x in xs) { return x; }
	return "";
}
walked :: proc(xs: container.Deque(string_view)) -> string_view {
	foreach (x in xs) { return x; }          // error[L0526]
	return "";
}
```

`map.keys()` does the same. Destructuring the map's entries, or indexing the deque, avoids it.

### A record copied out of a slice in a loop is held to borrow what lent the slice

The same section lets a field's borrow outlive the record it was read from. Here the copy of `item` is
held to borrow `self` as well. A `foreach` over `self.items[0:self.count]`, an indexed loop, or an `R`
of one field is accepted:

```loke
R :: struct { k: int, v: []int }
S :: struct { items: [2]R, count: int }
impl S {
	view :: proc(self: ^) -> []R { return self.items[0:self.count]; }
	put :: proc(self: inout, @(escape=stored) value: R) { self.items[self.count] = value; }
	copied :: proc(self) -> S {
		out: S = {};
		foreach (item in self.view()) { out.put(item); }
		return out;                                   // error[L0526]
	}
}
```

### `exchange` refuses a place reached through a pointer a call returned

`exchange(place, value)` is refused where any other call with the same `inout` argument, or an
assignment, is accepted:

```loke
S :: struct { xs: [dynamic]int }
impl S { at :: proc(self: inout, i: int) -> ^mut int { return &mut self.xs[i]; } }
put :: proc(p: inout int) {}
f :: proc(s: inout S) -> int {
	put(inout s.at(0)^);
	return exchange(inout s.at(0)^, 3);          // error[L0512]
}
```

Binding the pointer first avoids it.

### A method that changes its receiver is refused on an element an index operator gives

Where a type has both forms of `operator([])`, the element is a place in an assignment and as a
written `inout` argument, but not as the receiver of a `self: inout` method, whose `inout` is
implicit ([Receiver forms](design.md#receiver-forms)):

```loke
Item :: struct { n: int }
impl Item { bump :: proc(self: inout) { self.n += 1; } }
f :: proc(q: inout container.Deque(Item)) {
	q[0].n += 1;
	Item.bump(inout q[0]);
	q[0].bump();                                 // error[L0359]
}
```

The receiver is checked as a value, which selects the overload that returns one, before the
method is known to need a place. `(&mut q[0]).bump()` works. The same call on an element of a
dynamic array is accepted.

### A copy of a mutable pointer is held to borrow the place its allocator was read from

`clone` with a given allocator answers a value that is held to borrow what lent the allocator,
where the value is or holds a mutable pointer or view:

```loke
put :: proc(items: inout [dynamic]^mut int, @(escape=stored) value: ^mut int) { items.append(value); }
push :: proc(items: inout [dynamic]^mut int, @(escape=stored) value: ^mut int) {
	put(inout items, value.clone(items.allocator()));     // error[L0641]
}
```

The copy keeps only what `value` borrows, so the call is safe, and with `^int` it is accepted. The
containers of `core:container` copy in this way, so `Deque`, `Small_Array`, `Slot_Map`, and the
ordered ones report errors in the library's own source for an element that holds a mutable pointer or
view. They have other refusals of the same kind, which are not reduced: in `Deque.append_moved`, a
call of `self.grow` is held to leave a borrow of `self` for the next call. A dynamic array and a map
take such elements.

### A `core:container` type takes no element that is a mutable borrow or a `dyn` view

`[dynamic]^mut T` holds mutable pointers, and a container written in Loke should too. The borrow
checker refuses the generic bodies of `Deque`, `Small_Array`, and `Enum_Array` for such an element
instead, with up to 46 errors inside the package:

```loke
import "core:container";
E :: struct { n: int }
f :: proc() { x := E{}; q := container.Deque(^mut E){}; q.append(&mut x); }   // error[L0641], in deque.loke
```

`Deque(dyn I)` and `Deque(dyn proc() -> int)` are `L0646` in `adopt`, and `clone` of a `Small_Array`
whose element is a record with a pointer in it is `L0526`. A copy of a mutable borrow suspends what it
was read from, which these bodies do in every move of an element, and the slots a `Deque` works on come
from a procedure value, whose result the checker takes to borrow all its argument holds.

### A `foreach` binding borrows a program's iterable though its iterator copies the element

An iterator whose `next` returns `Option(^S)` out of a `[]^S` hands back a copy, and calling `next`
says so. In a `foreach` the binding is held to borrow the iterable and the iterator too, so what it
points at may not outlive them:

```loke
S :: struct { k: int }
Walk :: struct { items: []^S, at: int }
impl Walk {
	next :: proc(self: inout) -> Option(^S) {
		if (self.at >= self.items.len()) { return .none; }
		self.at += 1;
		return .some(self.items[self.at - 1]);
	}
}
W :: struct { items: []^S }
impl W { Element :: ^S; Iterator :: Walk; iter :: proc(self: ^) -> Walk { return {items = self.items}; } }
last :: proc() -> int {
	x := S{};
	v := &x;
	{ list := [1]^S{&x}; w := W{items = list[:]}; foreach (s in w) { v = s; } }   // error[L0513]
	return v^.k;
}
```
