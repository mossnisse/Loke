# Review of `core/container`

Scope: `small_array.loke`, `deque.loke`, `priority_queue.loke`, `index_set.loke`,
`bit_set.loke`, and `enum_array.loke`, read against
[`core:container`](../standard-library.md#corecontainer) and
[index sets](../standard-library.md#corecontainer-index-sets). Every rewrite
marked "checked" was applied to a scratch copy of `core/` and run against the ten
`tests/run` programs that exercise the package (`lib_small_array`, `lib_deque`,
`lib_deque_ownership`, `lib_priority_queue`, `lib_index_sets`,
`lib_index_sets_try_and_in`, `lib_enum_containers`, `lib_move_only_containers`,
`move_only_containers`, `deque_try_append_lent`). Nothing in the repository was
changed.

## Findings

### P2. `Deque` names a temporary for arguments the borrow checker does not need named — fixed

Seventeen call sites compute an argument into a local on one line and pass it on
the next:

```loke
wanted := self.count + 1;
self.grow(wanted);
item := value.clone(self.storage.allocator());
self.put_back(move(item));
```

The checker accepts the direct form, because the argument is evaluated before
the `inout` loan of `self` starts:

```loke
self.grow(self.count + 1);
self.put_back(value.clone(self.storage.allocator()));
```

This applies to `wanted` in ten procedures
([`append_one_copied`](../../core/container/deque.loke#L85) through
[`insert_moved`](../../core/container/deque.loke#L257)), to `item` in
[`append_one_copied`](../../core/container/deque.loke#L85),
[`append_copied`](../../core/container/deque.loke#L92),
[`prepend_copied`](../../core/container/deque.loke#L141),
[`insert_copied`](../../core/container/deque.loke#L252), and
[`duplicate`](../../core/container/deque.loke#L455), and to `capacity` in
[`grow`](../../core/container/deque.loke#L522) and
[`try_grow`](../../core/container/deque.loke#L529), which become
`if (self.must_grow(wanted)) { self.reserve(self.grown_capacity(wanted)); }` and
`return self.try_reserve(self.grown_capacity(wanted));`. Checked: 18 lines go and
the tests pass. The locals that must stay are the `at := self.wrap(...)` before a
`self.slots_mut()[at]`: there the index is evaluated while the mutable view is
live, and the direct form is `L0511`. Removing the unneeded ones makes the needed
ones stand out as the borrow rule they are.

### P2. The hand-written `format` methods do not print as an array does — fixed

[`Small_Array.format`](../../core/container/small_array.loke#L311),
[`Deque.format`](../../core/container/deque.loke#L442), and
[`Enum_Array.format`](../../core/container/enum_array.loke#L87) write each
element with `fmt.format_to(writer, element)`. That differs from the array form
the spec promises ("Prints as an array") in two ways, and from
[`Priority_Queue.format`](../../core/container/priority_queue.loke#L235), which
hands its dynamic array to `fmt`:

- **Quoting.** [Printed forms](../standard-library.md#printed-forms) quotes a
  string or rune element so that element boundaries survive. A probe printed
  `[a, b]` for `Small_Array(string, 4)` and `Deque(string)`, and `["a", "b"]`
  for `Min_Queue(string)`, `[dynamic]string`, and `[]string`. The comment on
  `Small_Array.format` presents the unquoted form as intended; it is the form
  the quoting rule exists to prevent (`["a, b"]` and `["a", "b"]` both print
  `[a, b]`).
- **Options.** Every `format` in the package receives `options` and drops it,
  `Priority_Queue`'s included. With `fmt.Options{base = 16, uppercase = true}` a
  `[]int` prints `[FF, 1000]` and all four element containers print
  `[255, 4096]`. `core:endian`, `core:math`, and `linalg` pass `options` on with
  `fmt.format_to_with`.

`Small_Array.format` becomes one line, which fixes both and deletes six (checked;
`lib_small_array.expected` line 39 changes to `["ada", "grace"] 2`):

```loke
format :: proc(self: ^, writer: fmt.Writer, options: fmt.Options) {
	fmt.format_to_with(writer, options, self.view());
}
```

`Priority_Queue.format` becomes `fmt.format_to_with(writer, options, self.items)`.
`Deque` and `Enum_Array` have no single slice to hand over; using
`format_to_with(writer, options, item)` in their loops fixes the options, but
`core:fmt` has no public way to print one value in its element form, so their
quoting cannot be fixed inside this package. That gap belongs in
`open-questions.md` or as a `core:fmt` addition. The index sets and `Bit_Set`
print indices and enum members, where neither point shows.

### P2. Every `Index_Set(N)` operator copies its whole operands — fixed

The operators take `left, right: Index_Set(N)` by value, and `lokec` passes a
trivially copyable value operand as a copy. In the IR emitted for a probe with
`N = 65536`, `i in set` is an 8,192-byte `memcpy` followed by the call to
[`is_member`](../../core/container/index_set.loke#L186), whether `set` is a
local, a field, or a dereferenced pointer. `a |= b` is three such copies (both
operands, then the result back into `a`), on top of
[`union_with`](../../core/container/index_set.loke#L154) zero-filling `result`
before overwriting every word. `set.contains(i)`, with its `self: ^` receiver,
copies nothing. This is at the default `-opt=none`; I did not check whether
`-opt=speed` removes the copies after inlining.

The comment above the operators says each "builds its result word by word rather
than from a copy of an operand", which the operand passing defeats, and the doc
on `is_member` says "as `contains`", which is true of the answer and not of the
cost. Three things follow:

- Declare the compound operators, which
  [operator declarations](../design.md#operator-declarations) allows with an
  `inout` left operand, as forwards to `combine`:
  `union_assign :: operator(|=) proc(left: inout Index_Set(N), right: Index_Set(N)) { combine(left.words[mut :], N, right.view(), .Insert); }`
  and the same for `&=`, `&~=`, `~=`. `a |= b` then writes in place with one
  operand copy instead of three and no fresh result. Not compiled.
- Correct the comment, and say in the `in` doc and in the spec's member table
  that `contains` is the O(1) spelling for a large inline set.
- Record the copy itself in `known-gaps.md`:
  [parameter semantics](../design.md#parameter-semantics-and-abi-lowering) says
  "the implementation need not copy the argument", and an 8 KiB copy to test one
  bit is the case for not doing so. This is the same cost
  [`Small_Array.len`](../../core/container/small_array.loke#L71) avoids by hand.

The compound operators write in place, and `lokec` warns (`L0507`) at each operand it copies,
which names the member that takes the set by pointer. An operand is still passed as a copy.

### P3. `Small_Array` checks a span twice, and its insertions use three shapes — fixed

- [`span`](../../core/container/small_array.loke#L102) and
  [`span_mut`](../../core/container/small_array.loke#L109) call
  [`check_span`](../../core/container/small_array.loke#L385) and then slice
  `self.view()` or `self.slice()`, whose length is already `count`, so the slice
  expression repeats the same three comparisons. Deleting `check_span` removes
  eight lines and one check per slice (checked). The panic text becomes the
  built-in `slice bounds out of range`; no test reads the old one.
- [`insert_copied`](../../core/container/small_array.loke#L182) goes through
  `try_insert` and a `switch`, `append_one_copied` through `check_room` and
  `put`, and `Deque.insert_copied` through `insert_moved`. The last is the
  shortest and works here too (checked):
  `self.insert_moved(index, value.clone());`. The clone then precedes the
  checks, which only matters on the way to a panic.
- `if (self.count == N) { return .err(Capacity_Error{N + 1, N}); }` is written
  three times
  ([one](../../core/container/small_array.loke#L199),
  [two](../../core/container/small_array.loke#L216),
  [three](../../core/container/small_array.loke#L225)) and a fourth time with
  `wanted` in `try_append_copied`. One private
  `try_room :: proc(self: ^, extra: int) -> Status(Capacity_Error)` used as
  `self.try_room(1) or_return;` states the error once.

### P3. `Priority_Queue.retain` is `slice.partition` written out — fixed

[`retain`](../../core/container/priority_queue.loke#L185) walks the array with
`remove_unordered` and a saved count. `slice.partition` already moves the kept
elements to the front, calls `keep` once per element, and returns how many it
kept (checked, `lib_priority_queue` passes):

```loke
kept := slice.partition(self.items[mut :], keep);
if (kept == self.items.len()) { return; }
for (self.items.len() > kept) { _ = self.items.pop(); }
slice.make_heap(self.items[mut :], self.less);
```

Four lines for nine. The order in which rejected elements drop changes, which
nothing specifies.

### P3. `Deque.init` builds an empty deque and then re-houses it — fixed

[`init`](../../core/container/deque.loke#L60) and
[`try_init`](../../core/container/deque.loke#L67) make a zero-capacity array and
call `reserve`, which allocates the real ring and runs `adopt` and an `exchange`
over nothing. `Priority_Queue.init` passes the capacity to `make`. The same
works here (checked): `return {storage = make([dynamic]T, 0, capacity, allocator)};`
and, for `try_init`, `ring := try_make(...) or_return; return .ok(Deque(T){storage = move(ring)});`.
A negative capacity still panics, with `make`'s text (`a container's length
cannot exceed its capacity`, which is what `Priority_Queue.init(-1)` prints
today and is itself a poor message for a negative capacity) instead of
`Deque capacity is negative`.

### P3. `Small_Array.try_append(x)` clones one borrowed value twice — fixed

`append` and both `Deque` groups have a private one-element copying member so a
single borrowed value is not copied into a `..T` pack and again out of it.
[`try_append`](../../core/container/small_array.loke#L250) has none. Counting
copy-hook calls: `Small_Array.try_append(a)` makes 2 copies, `append(a)` 1,
`Deque.try_append(a)` 1. Adding `try_append_one_copied` (the body of
`try_append_moved` with `value.clone()`) closes it.

The same counts show the general cost of a `..T` pack: `append(a, b)` makes 4
copies on `Small_Array` and on `Deque`, against 2 for `[dynamic]T` and for
`Deque.try_append(a, b)`, whose pack is `..^T`. `L0507` warns at each such call.
I tried `..^T` for `Small_Array.append_copied` and `try_append_copied`: it
halves the copies and lets `append_one_copied` go, but it is not usable, see the
next finding.

### P3. A lent pack rejects temporaries that carry a borrow, so `Deque.try_append` accepts less than `append` — fixed

```loke
names: container.Deque(string_view) = {};
names.append("ada", "grace");            // accepted
_ = names.try_append("ada", "grace");    // L0513 where `names` is next used
```

[`try_append_copied`](../../core/container/deque.loke#L125) takes `..^T`, each
literal is lent from a temporary, and the copy the deque keeps is treated as
borrowing that temporary rather than what the `string_view` views. Named places
are accepted. The signature is right for a `try_` form (a copy's failure must be
returnable); the precision loss is the compiler's and is not in `known-gaps.md`.
It is also why `..^T` cannot replace `..T` in the non-`try_` members:
`lib_small_array` fails on `names.append("ada", "grace")` with it.

### P3. Whole-set loops mask every word, though only the last can need it — fixed

[`count_members`](../../core/container/index_set.loke#L524), `no_members`,
`subset_of`, `overlaps`, [`combine`](../../core/container/index_set.loke#L617),
`Index_View.equal`, and `next_index` call
[`word_of`](../../core/container/index_set.loke#L497) or `member_mask` per word:
a compare against `cap/64` and a select inside the loop, which also stands in the
way of vectorizing it. An owner's padding is always clear and a view's exists
only in its final word. Looping over the `cap/64` full words unmasked and
handling the one partial word after the loop removes it. Measured at
`-opt=speed` on 4,194,304 bits, 2,000 rounds of `insert_all` plus `len`: 281 ms,
against 229 ms for the same two loops over plain `[]u64`. Worth doing only if
the tail handling stays as short as `retain_below` is.

### P3. Receivers by value beside receivers by pointer — fixed

[`Enum_Array.len`, `cap`](../../core/container/enum_array.loke#L44), and
[`format`](../../core/container/enum_array.loke#L87) take plain `self`, while
`get`, `at`, and `iter` in the same block take `self: ^` with the comment "so a
read passes the caller's address, not a copy of every slot". For trivially
copyable slots the first three copy the array to return a constant.
`Small_Array` uses `self: ^` for all of them, for the reason given at
[`len`](../../core/container/small_array.loke#L71). `Deque.format` and
`Priority_Queue.format` take `self` too; they hold a dynamic array, so nothing is
copied, but `self: ^` throughout would be one rule. I confirmed the copy for
value operands (previous P2), not separately for a method receiver.

### P3. Index sets check with `assert` what the spec says panics — fixed

`small_array.loke` and `deque.loke` write `if (...) { panic("Deque index is out of range"); }`.
`index_set.loke` writes
[`assert(..., "container: index set index out of range")`](../../core/container/index_set.loke#L474)
for the index, range, capacity, and buffer-length checks.
[Built-in procedures](../design.md#built-in-procedures) lets `-no-assert` remove
runtime assertions, while the spec says these panic "as an array index does".
`lokec` has no such flag yet, so nothing misbehaves today. With it, `set(i)` for
`cap <= i < 64 * words` would set a padding bit and break the invariant the
owners' word-wise `==` rests on. Use `panic` in the ten checks, or state in
`standard-library.md` that these are assertions. The message style differs
between the files as well.

### P3. Small gaps between sibling types — fixed

- `Deque` has `iter_mut_reverse`, which
  [`reversed()`](../design.md#iteration-adapters) needs for a mutable reverse
  walk. `Small_Array` has only
  [`iter_mut`](../../core/container/small_array.loke#L144). Giving
  [`Small_Array_Mut_Iterator`](../../core/container/small_array.loke#L433) the
  `reverse` field `Slice_Iterator` has supplies it with the same `next`.
- The index sets have `i in set`. `Bit_Set`, where `.North in walls` is the
  natural spelling, has only `contains`.
- [`index_set.loke` line 27](../../core/container/index_set.loke#L27) cites
  ``standard-library "`core:container` index sets"`` without `.md`, unlike every
  other citation in the package.

## Structure and cost

- The index sets write each operation once over `(words, cap)` and forward from
  four `impl` blocks, about 110 one-line forwards. I tried making the
  `Index_View` and `Index_View_Mut` members the implementation and forwarding
  the owners through `view()` and `view_mut()`, which would drop the second set
  of names (`count_members` for `len`, `overlaps` for `intersects`). It does not
  work for writers: `self.view_mut().set(index)` is `L0359`, a temporary cannot
  be a mutating receiver, so each forward would need two statements. The current
  shape should stay.
- `Bit_Set` over `Index_Set`, with `next_index` shared by both iterators, and
  `Priority_Queue` as a thin layer over the `core:slice` heap procedures, are the
  right amount of code. `is_less` looks like a one-use helper but carries the
  bound the header explains.
- `Deque`'s `slots`/`slots_of` pairs and the index loop in `duplicate` are needed.
  An iterator-based `duplicate` is rejected (`L0526`: a clone made through the
  iterator is treated as borrowing it). `equal` and `format` do compile over
  `self.iter()`, but come out no shorter.
- `slide`, `adopt`, `Small_Array.remove`, and `put_at` move one element per step
  with `unsafe.take` and `unsafe.write`. `core:unsafe` has no bulk move of
  capacity, so there is nothing shorter to call. `make_contiguous` would be one
  call if `core:slice` had a rotate; it does not.
- `clear` on both containers pops element by element, also for elements with no
  drop hook. The only compile-time lifecycle predicate is `is_copyable`, so the
  loop cannot be skipped with `when`. Not measured.
- The `try_` and plain pairs (`reserve`, `shrink`, `init`) each repeat a few
  lines around `make` and `try_make`. Folding one into the other through the
  failure policy comes out longer than the two-line bodies it would replace.
- The staged ring in `Deque.try_append_copied` is the price of "all or none,
  capacity included" and is correct as written.
