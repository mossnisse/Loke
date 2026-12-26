# Known gaps

Divergences between the specification documents and the shipped implementation,
with a minimal reproduction for each. A gap leaves this file when the
implementation matches the specified behavior — not when the spec is reworded
to match a bug, unless the rewording is the intended fix.

## Gaps

### A compound assignment cannot move a temporary index into `operator([]=)`

design.md "Indexing and slicing" makes `t[name()] += 3` a read and a write with one
index. The held index is no temporary to the write, so this is `L0392`, though
`t[name()] = 3` is accepted:

```loke
T :: struct { n: int }
impl T {
	at :: operator([]) proc(self: T, k: string) -> int { return self.n; }
	set :: operator([]=) proc(self: inout T, k: move string, v: int) { self.n = v; }
}
name :: proc() -> string { return "a" + "b"; }
main :: proc() { t := T{1}; t[name()] += 3; }
```

### `delegate` refuses a comparison of a distinct type, an enum, or a record

design.md "Delegating operators" makes only a symbol the underlying type does
not define an error. This is `L0420` for both, though `A` has both:

```loke
A :: distinct f64;
B :: distinct A;
impl B { delegate(==, <); }
```

### A constant zero divisor of a delegated `/` or `%` is accepted

design.md "Integer operators" makes it an error. This panics when it runs:

```loke
D :: distinct int;
impl D { delegate(/); }
main :: proc() { d := D(4); _ = d / 0; }
```

### A requirement's result type accepts a constant it cannot hold

design.md "Interface bodies" asks for a member whose value converts to the
result. `Limited(Item)` holds, and a body that uses `T.LIMIT` as a `u8` is
`L0352`:

```loke
Limited :: interface($T: type) { T.LIMIT -> u8; }
Item :: struct {}
impl Item { LIMIT :: 300; }
```

### Whether a deep composition of interfaces holds depends on what was checked

With `I0 :: interface($T: type) { (a: T) a + a -> T; }`, `I1` composing
`I0(T)`, and so on, `I35(int)` is false and its bound "composes itself", unless
`I30(int)` was checked first.

### Two forms the grammar refuses are parsed

grammar.md "Declarations" ends an expression constant with `;`, and "Types"
gives an application at least one argument. `F :: (proc() { })` without a `;` is
accepted, and `a: Foo();` parses and is then an unknown type `Foo`.

### A procedure value or a borrow of a constant is no evaluated result

design.md "Materialization" lets a borrow of a materialized constant be stored in
a global, and names nothing that keeps a procedure out of a constant. Each of
these is `L0341`, since a folded constant has no form for either:

```loke
Op :: proc(value: int) -> int;
add :: proc(value: int) -> int { return value + 1; }
operation: Op = add;
C :: 4;
AT :: &C;
```

Assigning the global when the program starts works for both.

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

### Compile-time evaluation runs no `make`

design.md "Compile-time procedure evaluation" allows temporary containers but no
runtime allocator, and does not say which `make` with the default allocator is.
`xs := make([dynamic]int, 3);` is `L0341` on an evaluated path, and
`xs := [dynamic]int{}; xs.resize(3);` works there.

### Some generated members do not run at compile time

`x.try_clone()`, and a container's operation called through a procedure value, are `L0341`, "has no
body to evaluate", on an evaluated path, where `x.clone()` and a direct call run:

```loke
f :: proc() -> int { xs := [dynamic]int{1}; put := ([dynamic]int).insert; put(inout xs, 0, 5); return xs[0]; }
N :: f();   // error[L0341]; `xs.insert(0, 5)` is accepted
```

### A spawned call's default cannot borrow an argument the task holds

design.md "Spawn statements" gives a task its temporary arguments, and a copy of a plain value, so a
default that borrows one is good for as long as the task runs. It is refused, as if the storage
ended in the parent, and for a plain value the message names the callee's parameter:

```loke
P :: struct { x: int }
at :: proc(p: P, q: ^P = &p) -> int { return p.x + q.x; }
main :: proc() {
	s: int;
	parallel { spawn s = at(P{3}); }   // error[L0513]: ... after `p`, the local it borrows, has ended
}
```

`at(P{3})` outside a `spawn` is accepted. Holding the argument in a local declared before the block
and writing the default out, as `spawn s = at(p, &p)`, avoids it. A managed argument needs only the
local.

### A `when` condition does not wait for a conversion to a generic parameter

design.md "when statement" has a condition wait for a branch that may declare
what it reads. A conversion to a `$` parameter in a body the condition calls does
not wait, and this is `L0373`:

```loke
A :: struct { n: int }
B :: struct { n: int }
to :: proc($T: type, a: A) -> int { return T(a).n; }
when (to(B, A{1}) == 1) { PICKED :: 1; }
when (true) { impl B { from :: hook(convert) proc(a: A) -> B { return B{a.n}; } } }
```

It compiles with the `impl` outside the `when`, or with `B(a)` in place of `T(a)`.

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

Binding each inner call to a local first makes it linear.

### A default in an operator declaration cannot select from `self`

design.md "Default values" lets a default reference `self`. This is `L0363`, "`^S` has no
field or member `n`", and is accepted when `at` is an ordinary method:

```loke
S :: struct { n: int }
impl S {
	at :: operator([]) proc(self: ^, i: int, step: int = self.n) -> int { return i + step; }
}
```

### Rotating many pointers in one assignment takes superlinear time to check

`p0, p1, ... = p1, p2, ...` over n mutable pointers takes 0.1 seconds at 60, 0.7 at 120, and 5 at
240. Which storage a pointer may reach is one fact for the whole body, and each pass over the
statement brings what one pointer reaches to the next one only, so n passes go over n sets of n
places. Splitting the statement does not help. With the pointers in an array, `p[0], p[1], ... =
p[1], p[2], ...`, 120 take 6 seconds.

### An attribute error in a generic is found only where it is instantiated

design.md "Attributes" and its sections restrict where an attribute may appear and what it
may say. In a generic procedure's signature, and on a member of a generic `impl`, several of
these are checked on the instance only, so a package that never makes one is told nothing.
Both of these are accepted until `scale` is called and `G(int).limit` is read:

```loke
scale :: proc(x: $T, @(allocator_reset) y: int) {}
G :: struct($T: type) { value: T }
impl G($T) { @(public, private) limit :: 1; }
```

An unknown attribute on such a parameter has the opposite fault: it is reported at the
declaration, and again for the instance.

### A misplaced attribute on an `impl` member is described wrongly

A type declared in an `impl` block is reported as "a constant declaration", and in a generic
one some members get two errors that name different kinds. `@(require_results)` is also
refused on `D`, which design.md "`@(require_results)`" allows on a distinct type and which
is accepted at file scope:

```loke
S :: struct { x: int }
impl S { @(require_results) D :: distinct int; }
```

### A capture literal is accepted in a parameter's default

design.md "Capture literals" allows one only in a procedure body. This compiles, and works:

```loke
f :: proc(k: int, g: int = (proc() -> int capture(n = 5) { return n; })()) -> int {
	return k + g;
}
```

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
