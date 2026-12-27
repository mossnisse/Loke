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

`p[:]` twice, `&r` twice for a record holding the pointer, and a variadic pack `(&p, &p)` do the same;
`both` with `^mut Items` parameters is refused at the call. A refusal by what each argument reaches
would also refuse `compare(&r, &r)`, which writes nothing, and calls with two nodes of one linked
structure, whose carriers the checker does not tell apart.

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

### A value read two loads below a parameter is held to borrow the fields beside it

design.md "Procedure result contracts" has a result keep which path the last load goes along. It is
lost where the pointer it goes through is held in a parameter passed by value, by `^T`, or `inout`: the
result is held to be any borrow stored beside the one read, and where that is a mutable one, the
parameter stays in use as long as the result:

```loke
Lexer :: struct { source: string_view, log: ^mut [dynamic]int }
Parser :: struct { lexer: ^mut Lexer }
word :: proc(parser: Parser) -> string_view { return parser.lexer.source; }
twice :: proc(parser: Parser) {
	a := word(parser);
	b := word(parser);                           // error[L0641]: `parser` cannot be used here
	fmt.println(a, b);
}
```

Without `log` it is accepted, and so it is with `parser: ^mut Parser`, or where `word` takes the lexer
itself. A parser that hands out text of its source through a lexer that also keeps an error list meets
it at its second token.

### A pointer into a box bound by a pattern is unknown storage at a call

A procedure may return a pointer into its parameter, and `@(escape=stored)` lets the caller store it.
Where the callee found it by binding a `Box` in a pattern, the store is refused, as if its origin were
not known. Storing `at` in the procedure that has the pattern is accepted, and so is a callee that
returns `p.box` of a field that is a plain `Box(Leaf)`:

```loke
Leaf :: struct { n: int }
Pair :: struct { own: Leaf, held: Option(Box(Leaf)) }
Tree :: struct { last: Option(^Leaf) }
leaf :: proc(p: ^Pair) -> ^Leaf {
	if (case .some(at) = p.held) { return at; }
	return &p.own;
}
keep :: proc(tree: inout Tree, @(escape=stored) p: ^Pair) {
	tree.last = .some(leaf(p));               // error[L0647]: this pointer borrows unknown storage
}
```

A walk along a list linked by boxes that keeps its last node meets it.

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
