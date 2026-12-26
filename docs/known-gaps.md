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

### A call through a `dyn proc` view loses an allocator the callable captured

design.md "Allocator regions and region provenance" backs the result by every
handle the `dyn` value holds. `return k();` is `L0592`, and this is accepted and
returns an array whose arena has ended:

```loke
f :: proc() -> [dynamic]int {
	arena := mem.Arena.init();
	a := arena.allocator();
	k := proc() -> [dynamic]int capture(a) { return make([dynamic]int, 4, a); };
	v: dyn proc() -> [dynamic]int = k;
	return v();
}
```

### A record passed by value may leave one of its borrows in what it owns

design.md "Retaining a borrow" has a call that moves a borrow within one argument checked
at the call. A record passed by value counts only as read from, though the box it owns is
shared with the caller. This prints a freed `int`; passing `&w` is `L0512`:

```loke
Cell :: struct { slot: sync.Atomic(Option(^int)) }
Held :: struct { owned: Box(Cell), p: ^int }
keep :: proc(w: Held) { w.owned^.slot.store(.some(w.p)); }

main :: proc() {
	first := box(1);
	second := box(2);
	w := Held{box(Cell{}), &first^};
	keep(w);
	w.p = &second^;
	drop(first);
	switch (w.owned^.slot.load()) { case .some(p): fmt.println(p^); case .none: }
}
```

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

### A block does not see that a parameter names a global its tasks use

design.md "Globals while tasks run" keeps the parent from writing a global a running
task reserves. A procedure that spawns the task and writes through a parameter is
checked without its callers. Once `table_view = table[:]` has run, `f(&mut table[0])` is
accepted, though the two race:

```loke
table: [2]int;
table_view: []int;
work :: proc() -> int { return table_view[0]; }
f :: proc(p: ^mut int) -> int {
	r: int;
	parallel { spawn r = work(); p^ += 1; }
	return r;
}
```

So is a call that passes a `[]mut int` stored in a global to such a procedure, whose task
reads what the view is of by name.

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

### A borrow conflict in a default is reported at the declaration

With an argument that a default conflicts with, the call is what to change. The error is at
the default in the signature, and only its notes name the call:

```loke
counter: [dynamic]int;
grow :: proc() -> int { counter.append(1); return 1; }
use :: proc(xs: []int, n: int = grow()) -> int { return xs.len() + n; }
main :: proc() { _ = use(counter[:]); }
```

### Many mutable borrows in one statement take superlinear time to check

A call lending n mutable borrows, `reset(&mut x0, &mut x1, ...)`, takes 0.25 seconds at 500,
1.7 at 1000, and about 17 at 2000. Each one copies the list of those before it, and emits
a use of them all. Rotating n mutable pointers in one assignment, `p0, p1, ... = p1, p2, ...`,
takes 0.1 seconds at 60, 0.7 at 120, and 6.5 at 240; its cause is not known. Splitting the
statement avoids both.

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

### A helper cannot swap two borrow variables

design.md "Retaining a borrow" lets a `stored` argument's borrows reach any compatible
mutable destination. A `[]int` can hold the elements the other one views, and not a borrow of
the other variable, but the call is taken to leave that too, so reading either afterwards is
L0511. `a, b = b, a;` is accepted in place of the call:

```loke
swap :: proc(@(escape=stored) a: inout []int, @(escape=stored) b: inout []int) {
	t := a;
	a = b;
	b = t;
}
main :: proc() {
	x := [2]int{1, 2};
	y := [2]int{3, 4};
	a := x[:];
	b := y[:];
	swap(inout a, inout b);
	_ = a[0];
}
```

### A borrow of a `foreach` element taken by reference is held to be of a local

`x` below is the element in `p`, but a borrow of its field stored in the element is refused,
L0513 and L0647, as if `x` were a local that ends with the loop body. The same store written
`p[i].view = p[i].items[:];` in a counted loop is accepted:

```loke
Item :: struct { items: [4]int, view: []int }
link :: proc(@(escape=stored) p: inout [dynamic]Item) {
	foreach (&mut x in p) { x.view = x.items[:]; }
}
```

### An index may write through the carrier whose element is borrowed or read by field

design.md "Weakening and reborrows" makes an element read through a mutable carrier reborrow
it, from before the index is evaluated. `whole` is L0641, and the other two are accepted. No
memory error follows, as the program reads the element's address after the index:

```loke
@(move_only) Job :: struct { d: int }
one :: proc(j: Job) -> int { return j.d; }
at :: proc(j: ^Job) -> int { return j^.d; }
grab :: proc(values: []mut Job) -> int { values[1].d = 0; return 0; }
whole :: proc(values: []mut Job) -> int { return one(values[grab(values)]); }
address :: proc(values: []mut Job) -> int { return at(&values[grab(values)]); }
field :: proc(values: []mut Job) -> int { return values[grab(values)].d; }
```

### A view a procedure returns out of a pointer's target keeps the target borrowed

design.md "Weakening and reborrows" ends a reborrow with its last use, and a view copied out of what
it names is not one. A procedure given the record by pointer or `inout` that returns such a view keeps
the record borrowed for as long as the view is used; a method called on the record does not:

```loke
It :: struct { v: []int, at: int }
rest :: proc(it: inout It) -> []int { it.at += 1; return it.v; }
impl It { left :: proc(self: inout) -> []int { self.at += 1; return self.v; } }
Holder :: struct { it: It }
method :: proc(h: ^mut Holder) -> int { p := h^.it.left(); h^.it.at = 0; return p.len(); }
free :: proc(h: ^mut Holder) -> int { p := rest(inout h^.it); h^.it.at = 0; return p.len(); }   // error[L0641]
```

So does a method called on a part of a call's `inout` result, as `same(inout h).it.left()`. Writing the
record before the call, or a method, avoids it.

### A pointer may be swapped with a reborrow written `&mut p^`

design.md "Evaluation order" borrows what each value of an assignment does until it is
written, so `p` may not be read while the value of `q` is held. With `q = p` in place of
`q := &mut p^` this is L0641, as it is when either is written with a temporary. Using both
pointers in one call afterwards is still rejected:

```loke
S :: struct { n: int }
swap :: proc(r: ^mut S) {
	p := &mut r^;
	q := &mut p^;
	p, q = q, p;
}
```

### A capture literal is accepted in a parameter's default

design.md "Capture literals" allows one only in a procedure body. This compiles, and works:

```loke
f :: proc(k: int, g: int = (proc() -> int capture(n = 5) { return n; })()) -> int {
	return k + g;
}
```

### A borrow conflict over a union argument expansion names `dispatch$payload`

Rejecting `use` is right, but the one conflict is three L0641 errors, and one of them says
"`dispatch$payload` cannot be used here", a name the program does not have:

```loke
U :: union { a: []mut int, b: int }
view :: proc { of_a, of_b }
of_a :: proc(a: []mut int) -> []mut int { return a; }
of_b :: proc(b: int) -> []mut int { return {}; }
use :: proc(m: U) {
	x := view(..m);
	y := view(..m);
	y[0] = 1;
	x[0] = 2;
}
```

### Many reborrows kept lent in one loop take superlinear time to check

Repeating the loop's line n times takes 1.5 seconds at 50 and 7.5 at 100, as each `u` may point
at all the places those before it do:

```loke
N :: struct { n: int, kids: [dynamic]N }
f :: proc(root: ^mut N, c: bool) {
	cur := &mut root^;
	for (c) {
		{ u := &mut cur^.kids[0]; if (c) { cur = u; } cur^.n += 1; }
	}
}
```

With `p` a pointer lent throughout, 2000 blocks `{ u := &mut p^.x; u^ = 1; }` in a loop take 22
seconds. Pointers that may each name two storages are slow too: 2000 of
`p := &h^.a; if (c) { p = &g^.a; }` take 13.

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
