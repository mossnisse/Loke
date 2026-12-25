# Known gaps

Divergences between the specification documents and the shipped implementation,
with a minimal reproduction for each. A gap leaves this file when the
implementation matches the specified behavior — not when the spec is reworded
to match a bug, unless the rewording is the intended fix.

## Gaps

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
