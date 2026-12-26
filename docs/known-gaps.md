# Known gaps

Divergences between the specification documents and the shipped implementation,
with a minimal reproduction for each. A gap leaves this file when the
implementation matches the specified behavior — not when the spec is reworded
to match a bug, unless the rewording is the intended fix.

## Gaps

### Only the last error in a static foreach body gets the element notes

[Static expansion](design.md#static-foreach-expansion) requires each
diagnostic to identify the element and its source descriptor or index.
Run `lokec main.loke -doc` on this file.

```loke
package main;
main :: proc() {
	foreach ($i in 1 ..= 2) {
		_ = first_missing;
		_ = second_missing;
	}
}
```

Both names get L0315. Only `second_missing` gets the notes for index 0
(value 1) and index 1 (value 2). Swapping the statements changes which
name gets the notes.

[`expand_one_element`](../src/expand.odin) remembers the diagnostic count
before checking the body, but [`add_notef`](../src/source.odin) appends
only to the latest report. Attach the element to each diagnostic since
that mark. For a nested test, put the first error under `when (i == j)`
in a second static loop over the same range. Only the second error
should occur for all four pairs. Keep the
[expansion contexts](comments.md#which-static-expansions-failed) together.

### A Windows package can silently lose a source file

A [directory input](compiler-guide.md#inputs-and-output-paths) includes
every `.loke` file directly inside it. On Windows, create these two files
in a directory named `dep` whose absolute path is 245 ASCII characters
long, excluding the trailing separator.

```loke
// d.loke
package dep;
@(public) answer :: 42;
```

```loke
// longer_source_name.loke
package dep;
@(public) extra :: 7;
```

From the parent directory, `lokec dep -doc` succeeds and lists only `answer`.
The full paths have lengths 252 and 269. Passing the longer file directly
gives L0001. A sibling package using `import "../dep";` gets L0335 on `dep.extra`.
Shortening the directory to 228 characters restores both declarations.
With a 255-character directory `lokec dep -doc` reports no source files
(L0327). At 262 it treats `dep` as an unreadable file (L0001). Importing
that directory from a shorter path reports a missing package (L0327).

Check both directory input and imports with a mix of path lengths.
[Source discovery](../src/packages.odin) must either include both files or
report the read failure. A successful build of part of a package can also
omit initialization code.

### An 8.3 name can load a Windows package twice

[Import statement](design.md#import-statement) gives two names for one
package the same declarations and state. This fails when both spellings
are readable but Windows denies `GetLongPathNameW` access to expand the
short path. On a volume that assigns short names, substitute the directory's
actual short name for `PACKAG~1` below and build `app`.

```loke
// package_with_a_long_directory_name/counter.loke
package counter;
count: int;
@(public) next :: proc() -> int { count += 1; return count; }
```

```loke
// app/main.loke
package main;
import a "../package_with_a_long_directory_name";
import b "../PACKAG~1";
main :: proc() {
	assert(a.next() == 1);
	assert(b.next() == 2);
}
```

Both paths opened the same directory (matching Windows file IDs), yet
the second call returned 1. When expansion succeeded, the same test
passed. A public struct declared there also splits into two types in the
failing case (L0310 on assignment).

[`expand_short_names`](../src/paths_windows.odin) preserves the last component
on failure, as needed for an unsaved file. Test failed expansion of a readable
directory separately from a missing file and a
[junction](comments.md#relative-imports-through-a-junction).

### Fallible insertion copies an owned element

[Container insertion](design.md#container-insertion) transfers a temporary
or `move(x)` in both forms. Here the array has spare capacity. The first
insertion succeeds, but the second tries to copy `x` and returns `.err`,
so the program panics.

```loke
package main;

Item :: struct { n: int }
impl Item {
	copy_item :: hook(copy) proc(self, allocator: Allocator) -> Result(Item, Allocator_Error) {
		return .err({});
	}
}

main :: proc() {
	xs := [dynamic]Item{};
	xs.reserve(2);
	xs.insert(0, Item{1});
	x := Item{2};
	xs.try_insert(0, move(x)) or_else panic("unexpected copy");
	assert(xs.len() == 2);
}
```

The same hook makes `xs.try_append(Item{3})` fail. On an empty
`map[int]Item`, both `m.try_insert(1, Item{4})` and
`m.try_find_or_insert(2, Item{5})` fail too.
[`consumed_element_slot`](../src/emit_llvm_calls.odin) treats copyable
elements specially for fallible calls. The [ownership test](../tests/run/container_insert_ownership.loke)
currently [expects a copy](../tests/run/container_insert_ownership.expected)
for a temporary passed to the map's `try_insert`. Test with a refusing
hook as well, since here the extra copy changes the result of the call.

### A container keeps the source region of an element it cloned

[Region tracking](design.md#region-tracking) checks what the copy keeps.
The inner array below holds only integers. Its copy gets new backing
storage from the outer array's allocator, yet `L0592` says the result depends on
`arena`.

```loke
package main;
import "core:mem";

rows :: proc() -> [dynamic][dynamic]int {
	arena := mem.Arena.init();
	xs := [dynamic][dynamic]int{};
	row := make([dynamic]int, 1, arena.allocator());
	xs.append(row);
	return xs;
}

main :: proc() { assert(rows()[0].len() == 1); }
```

`xs.append(row.clone(xs.allocator()))` works. Transferring `move(row)`
would keep the original backing storage and should still fail.

The same happens with a [map key](design.md#maps) whose only field is a
[box](design.md#owned-values). The map copies the box into a new allocation.
Using the same imports, the following also gets `L0592`.

```loke
Key :: struct { id: Box(int) }
impl Key {
	hash :: proc(self, seed: uint) -> uint { return self.id^.hash(seed); }
	equal :: operator(==) proc(a, b: Key) -> bool { return a.id^ == b.id^; }
}

table :: proc() -> map[Key]int {
	arena := mem.Arena.init();
	m := map[Key]int{};
	k := Key{box(1, arena.allocator())};
	m[k] = 7;
	return m;
}

main :: proc() { assert(table()[Key{box(1)}] == 7); }
```

Indexing, a map literal, `try_insert` and `find_or_insert` all retain the
source region in this example. `m[k.clone(m.allocator())] = 7;` works but
copies twice. Preserve the [string key check](../tests/err/region_payload_transfers.loke)
when fixing this, since copying a string shares the original allocation.

### Returning a cloned field keeps the temporary's region

[Region tracking](design.md#region-tracking) replaces a dynamic array's
backing allocation on a generated copy. Here the elements are integers, so
nothing in the copy depends on the arena. `L0507` reports the clone, yet
`L0592` rejects the return as if the array had moved.

```loke
package main;
import "core:mem";

parts :: proc(a: Allocator) -> (items: [dynamic]int, count: int) {
	return {make([dynamic]int, 1, a), 1};
}

read :: proc() -> [dynamic]int {
	arena := mem.Arena.init();
	return parts(arena.allocator()).items;
}

main :: proc() { assert(read().len() == 1); }
```

Writing `.items.clone()` works. Writing `items, _ := parts(arena.allocator());`
followed by `return items;` transfers the array, so `L0592` is correct there.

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

### A written copy hook may write through a mutable borrow while a view of it is in use

design.md "Weakening and reborrows" has a call use the mutable carriers it reaches. A copy that runs a
written `hook(copy)` is such a call, but the checker does not use what the copied value holds:

```loke
Items :: [dynamic]int;
Row :: struct { items: ^mut Items }
impl Row {
	copied :: hook(copy) proc(self, allocator: Allocator) -> Result(Row, Allocator_Error) {
		self.items^.clear();
		return .ok(Row{self.items});
	}
}
f :: proc(row: inout Row) {
	view := row.items^[:];
	other := row.clone();
	print(view[0]);                              // reads freed memory
}
```

A `clone()` of an array of such values does the same. An implicit copy, `other := row`, is refused,
since `other` then holds a reborrow of the pointer. `prov_hook_writes` does this for `drop` hooks.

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

### A failure is held to borrow what only the success does

design.md "Values that contain borrows" gives a union's alternatives carrier paths of their own. A
call's `Result` is held to borrow, in both alternatives, what either one does, so an error that can hold
a borrow cannot leave a procedure once the success borrows a local, though the error here is a literal:

```loke
View :: struct { bytes: []u8 }
open :: proc(bytes: []u8) -> Result(View, string_view) {
	if (bytes.len() == 0) { return .err("empty"); }
	return .ok(View{bytes});
}
size :: proc() -> Result(int, string_view) {
	local: [dynamic]u8 = {};
	view := open(local[:]) or_return;         // error[L0526]: ... `local` ends when this procedure returns
	return .ok(view.bytes.len());
}
```

`return .err(error)` from a `case .err(error)` is refused in the same way. An error that owns its text,
or a failure operand that borrows nothing, as in `or_return "empty"`, avoids it. A parser that hands
out views and errors with a `string_view` in them meets this at every caller that owns the input.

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

### A type that an expression computes has only some members

design.md "`type` and `typeid`" lets a constant expression of type `type` be the operand of a member
selection. An enum's `from_int` and `values`, a procedure group, and a generic procedure are not found
through one:

```loke
Kind :: enum { A, B }
S :: struct {}
impl S {
	one :: proc(a: int) {}
	two :: proc(a: string) {}
	make :: proc{one, two};
	size :: proc(a: $T) -> int { return size_of(T); }
}
_ = (Kind if WIDE else Kind).from_int(1);     // error[L0408]
(S if WIDE else S).make(1);                   // error[L0396]
_ = (S if WIDE else S).size(1);               // error[L0431]
foreach ($field in fields_of(Record)) {
	_ = field.type.from_int(1);               // error[L0408]
}
```

A constant avoids it: `Value :: field.type;`, then `Value.from_int(1)`. `receiver_denoted_type` in
`src/check_calls.odin` asks only whether the receiver is written as a type.

### A large frame may step over the guard page on Linux

[Running out of stack](design.md#stack_sizen) ends the program, by a fault in the page the system
keeps unmapped below each stack. On Windows LLVM touches every page of a frame larger than one. On
Linux it does so only for a function marked `"probe-stack"="inline-asm"`, which Loke's are not, so
near the end of the stack a procedure with a large local may reach past the guard page, 4 KiB below a
`core:thread` thread's stack, into memory that belongs to something else:

```loke
f :: proc(i: int) -> u8 { large: [262144]u8 = {}; large[i] = 1; return large[i / 2]; }
```

Clang's own `-fstack-clash-protection` sets that attribute. `HEADER_END` in `src/emit_llvm.odin`,
which ends the header of every function, is where the Linux target would add it. This was read from
the code LLVM generates for the target, and not run there.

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
