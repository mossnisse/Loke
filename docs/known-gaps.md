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

### The wrapper of a `@(cold)` procedure with a foreign convention is not cold

design.md "`@(cold)`" keeps a cold procedure out of its callers and takes a call to it to be
unlikely, with any calling convention. The emitted body has `noinline cold`, but the
wrapper around it, which Loke callers call, has neither:

```loke
@(cold) failed :: proc "c" (code: i32) -> i32 { return code * code; }
```

### A container's header in a packed field is loaded as if it were aligned

design.md "`@(packed)`" removes the padding before a field. Indexing or slicing a dynamic
array there, and slicing a `string`, loads its data pointer and length without `align 1`
in the emitted IR, which claims an alignment they do not have. No wrong output has been
seen on x86-64:

```loke
@(packed) P :: struct { tag: u8, xs: [dynamic]int }
at :: proc(p: ^P, i: int) -> int { return p.xs[i]; }
```

### An array of zero-sized arrays passed to C hangs the compiler for Linux

The System V classification visits every element of an array, also where the elements take
no storage, so the 16-byte limit does not end it. This does not finish for `linux-amd64`,
and compiles at once for `windows-amd64`:

```loke
T :: struct { x: i32, y: [4000000000][0]u8 }
@(export) f :: proc "c" (t: T) -> T { return t; }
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

### An export whose name starts with the byte 1 escapes the duplicate check

LLVM drops a leading `\x01` from a symbol's name, so these two export one symbol. design.md
"`@(export)`" makes that a compile-time error naming both declarations, and what is reported
is clang's failure to assemble the output:

```loke
@(export, link_name="dup") a :: proc "c" () -> i32 { return 1; }
@(export, link_name="\x01dup") b :: proc "c" () -> i32 { return 2; }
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

### Go to definition misses import aliases and a generic record's parameters

The language server of compiler-guide.md jumps to where a name is declared. On the alias `m` in
`m.PI`, and on `T` in the field below, it finds nothing:

```loke
import m "core:math";
Holder :: struct($T: type) { value: T }
```

### A type named as the map formatter's own hides map entries in the debugger

Under `-g` on Windows, the natvis rule for maps casts to a helper type,
`loke_rt_map_table_v1`. A program that declares a type of that name replaces it, and no map
shows its entries. A helper name no Loke identifier can spell, such as `map$table`, would
avoid it:

```loke
loke_rt_map_table_v1 :: struct { bogus: int }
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
