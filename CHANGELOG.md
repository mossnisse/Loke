# Changelog

User-visible changes to the language, the compiler, and the standard library.
Each release's section is its GitHub release notes, or, when it is too long
for GitHub, a link to it and its breaking changes. A change lands under
**Unreleased**, and a break also gets an upgrade note under **Breaking
changes**. [releasing.md](docs/releasing.md) has the version policy and the release
checklist.

## [Unreleased]

### Breaking changes

- `lokec -test` runs several tests of a package at once, one for each logical processor
  ([Running tests at once](docs/compiler-guide.md#running-tests-at-once)). Results are still reported
  whole and in source order. Tests that write the same file or directory, or use the same port,
  may now fail each other. Upgrade by giving each a name of its own for what it writes, by marking those
  that must share `@(test=alone)`, or by passing `-test-jobs=1`, which runs them as before. A script
  that starts several `lokec -test` at once should give each its share of the processors with
  `-test-jobs=N`.
- A procedure given two read-only pointers or views may not use what it borrows through one of them after
  it writes or passes on what it reaches through the other, where both may lead to one mutable pointer
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). With `row.items` a
  `^mut [dynamic]int`, `view := a.items^[:]; b.items^.clear(); print(view[0]);` was accepted for `a: ^Row,
  b: ^Row`, and read freed memory after the legal call `f(&row, &row)`. So it was for two fields of one
  record, two slices, two `dyn` views, two pointers a closure captured, and a procedure that returns or
  stores both `a.items^[:]` and `b.items`. A call given `b` ends the use of `view` as well, as it may write
  what it reaches. The error is in the procedure; giving one pointer twice stays legal. It is `L0641`.
  Upgrade by ending the use of the view first, by copying what is read later, or by taking one of the two
  as `^mut`, which no caller can give twice.
- A global that holds or leads to a mutable pointer counts there as one more read-only pointer that the
  procedure was given ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). With `kept` a
  `[dynamic]Row`, `view := row.items^[:]; kept[0].items^.clear(); print(view[0]);` was accepted for `row:
  ^Row`, and read freed memory after the legal call `show(&kept[0])`. So it was for two globals that lead
  to one value, and with one global, where `view` came from a call: `view := view_of(refs[0]);
  refs[0].items^.clear();`, or `view := first_items();` where `first_items` returns `kept[0].items^[:]`.
  A call that is given a mutable pointer read from a global while another from there is in use is refused as well, so
  `current().items.append(hp(current()))`, where `current` returns the pointer in a global, is refused as it
  is where `current` returns `&mut world`. It is `L0641`. Upgrade by ending the use of the view first, by
  copying what is read later, or by reading the argument into a local before the call: `seen :=
  hp(current()); current().items.append(seen);`.
- What a call leaves of a global in an argument borrows that global, as does what a call through a
  procedure value or a `dyn` view returns of one ([Global write
  effects](docs/design.md#global-write-effects)). With `rows_into(&mut rows)` storing `table[:]` in the
  local `rows`, `table.clear(); print(rows[0]);` was accepted, and read freed memory. It is `L0511` or
  `L0512`. Upgrade by ending the use of `rows` before the write. To fill it again after, write
  `rows = {};` first, as a call given `&mut rows` may read what it still holds.
- A pointer or view of what one global owns, kept in another global, may not be used after a procedure may
  have released that storage ([Borrows between globals](docs/design.md#borrows-between-globals)). With
  `publish` storing `table[:]` in `shared`, `publish(); wipe(); print(shared[0]);` was accepted where `wipe`
  clears `table`, and read freed memory; so was `wipe(); show();` where `show` reads `shared`. It is
  `L0512`. Writing elements of the table, sorting it, and reading both stay legal. Upgrade by assigning
  the view (`shared = {};`, or a new one) after the release and before it is read, or by
  keeping an index in place of the view.
- A call that the language makes itself uses what the value it is given holds, as a written call does
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)): a type's own `==` or `hash`
  where a record, an array, or a map's key it is part of is compared or hashed, its `<` in a sort, and an iterator's
  `iter` and `next`. With `view := row.key.items^[:]`, `rows == others` and `foreach (x in row)` were accepted
  where the `==` or `next` clears `items^`, and `view` then read freed memory. It is `L0641`. One that
  runs a `parallel` block and is given what a global stores is `L0731`, and one given a mutable
  borrow of a global its tasks may read is `L0511`. Upgrade by ending the use of `view` before
  the comparison, the lookup, or the loop. A mutable pointer that a loop copies out of an element may not
  be used after the next step, as it already could not with `next` called by name.
- A map index reached through a pointer or a view, `rows^[key]` or `tables[0].rows[key]`, or made of a
  map a call returned, counts what the key's own `hash` and `==` do, as `rows[key]` did ([Global write
  effects](docs/design.md#global-write-effects)). With a `hash` that clears the global `log`, `view := log[:];
  rows^[key]; print(view[0]);` was accepted, and read freed memory. It is `L0512`, and in a task,
  a write of a global there is `L0731`. Upgrade by indexing before the view is taken or after its last use.
- A pointer or view that a call takes from two or more loads below its argument is of the place it was
  read from, whichever way the caller then writes that place ([Weakening and
  reborrows](docs/design.md#weakening-and-reborrows)). With `view_of` returning `n.row.items^[:]`,
  `view := view_of(n); n.row.items^.clear();` was accepted where `n` is a `^mut Node`, a `^Node`, a
  `Node`, or a receiver, and `view` then read freed memory. So was `items := n.rows[i].items;
  n.rows[0].items^.clear();`, and a write two loads below a `^Node` while a pointer read from there is
  in use, with no call. So was `view := source.view(); source.wipe();` through a `dyn Source` parameter,
  where the program converts to `dyn Source` a type that holds a mutable pointer. The write may be a
  call too, or a `drop` hook: `view := view_of(n); empty(inout n);` and `view := n.view(); n.empty();`
  were accepted where `empty` is given `n` as `inout`, a receiver, or a `dyn` view. A call is taken to
  write all it can reach, so `n.size()` ends the use of `view` as well, as it already did with one load
  below `n` instead of two. It is `L0641`. Upgrade by ending the use of `view` before the write or the
  call, by taking it again after, by passing the call only the part it needs, or by returning a copy.
- What a call leaves of an `@(escape=static)` argument in a global it writes is in use where the caller
  later uses that global ([Retaining a borrow](docs/design.md#retaining-a-borrow)). With
  `publish(items)` storing `items^[:]` in the global `shared`, `publish(items); items^.clear();
  print(shared[0]);` was accepted and read freed memory. It is `L0511`, `L0512`, or `L0641`. A body that
  publishes, writes the items, and publishes again before it reads `shared` is refused as well, since a
  call may leave the global alone. Upgrade by reading the global before the write, or by assigning it
  (`shared = {};`) after the write and before it is published again.
- A type that no other expression begins like, such as `[]int` or `^T`, is the whole of a constant's
  value, a parenthesized group, or a conditional pattern, and no operand in one ([Primary
  expressions](docs/grammar.md#primary-expressions)). `SAME :: []int == T;` was accepted, though the
  same comparison was an error as an argument, and with its sides exchanged. It is `L0220`. Upgrade by
  putting the type in parentheses: `SAME :: ([]int) == T;`.
- A copy that runs a written `hook(copy)` uses the mutable pointers and views in the value it copies
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). After `view := row.items^[:];`,
  `row.clone()`, a copy of `row` given to a container, to `box`, or to an `or_else`, and
  `rows.lookup_value(k)` were accepted where the hook clears `row.items^`, and `view` then read freed
  memory. It is `L0641`. Upgrade by copying before the view is taken or after its last use.
- What a container literal allocates is in the region of its destination's `via`, and an element a
  container copies in is in the container's own ([Region tracking](docs/design.md#region-tracking)).
  After `xs: [dynamic]int via arena.allocator() = {1};`, `return xs` was accepted, and so was
  `return exchange(inout rows[0], {})` after `rows.append(row)` with `rows` made in an arena; both
  returned freed memory. It is `L0592`, `L0536`, or `L0537`. Upgrade by returning a copy, or by
  building the value with an allocator that lives as long.
- A call uses the mutable pointers and views in a value it is given `inout`, as a receiver, by a
  read-only pointer, as a `dyn` view, or in what a closure captured, and those any number of loads
  below an argument ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). With
  `row.items` a `^mut [dynamic]int`, `view := row.items^[:]; empty(inout row);` left `view` in use,
  though `empty` could free what it reads, and `row.items^[0] += empty(inout row)` wrote to what it
  freed. It is `L0641`. Upgrade by ending the use of `view` before the call or taking it again after,
  and by storing the result of the call before it is added.
- Dropping a value whose `drop` hook runs uses the mutable pointers and views the value holds
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). `return batch.items^[:]` was
  accepted where the hook of `batch` clears those items. It is `L0641`. Upgrade by dropping the value
  before the view is taken, or by returning a copy.
- A deferred statement may not end what a returned `Option`, `Result`, or record borrows ([defer
  statement](docs/design.md#defer-statement)). After `defer items^.clear();`, `return view_of(items)`
  was accepted where `view_of` returns an `Option([]int)`, though not where it returns a `[]int`. It is
  `L0641`. Upgrade by returning a copy, or by leaving the write to the caller.
- `move(x)` uses the mutable pointers and views that `x` holds, as a copy of `x` does ([Weakening and
  reborrows](docs/design.md#weakening-and-reborrows)). After `kept := x.items`, a closure given
  `move(x)` could clear the array while a view taken through `kept` was read. It is `L0641`. Upgrade by
  ending the use of `kept` before the move.
- A value that borrows the place it is moved out of, or the place it is stored in, holds that borrow
  when the place's storage goes ([Values that contain
  borrows](docs/design.md#values-that-contain-borrows)). With `row` holding an array and a view,
  `row = Row{Items{}, row.items[:]}` was accepted, and `row.view` then read freed memory; so was
  `other := move(row)` with `row.view` a view of `row.items`, and `a, b = b, a` with `a` holding a view
  of `b`. It is `L0511`, `L0512`, or `L0641`. Upgrade by moving the storage into a local of its own
  first, or by taking the view again from the new place.
- What a call hands back a pointer to is found at every place of its type in the argument, also in a
  type that leads back to one the argument holds beside it ([Procedure result
  contracts](docs/design.md#procedure-result-contracts)). With `Pair` holding a `Tree` and a `Forest`,
  which are made of each other, a view read through a returned pointer into the forest outlived what
  it borrowed. It is `L0511` or `L0513`. Upgrade by keeping the storage longer, or by copying what is
  read.
- What a call through a `dyn` view returns is backed by the allocator handles that the view's value
  holds or leads to, also where a capture literal captured the handle, the view was a procedure's
  parameter, or the handle is behind a second pointer ([Allocator regions and region
  provenance](docs/design.md#allocator-regions-and-region-provenance)). With `k` a literal that
  captured `arena.allocator()`, a procedure could return `run(k)`, an array whose arena had ended. It
  is `L0592`, or `L0537` at a reset. Upgrade by keeping the arena longer, or by copying the result
  into the default allocator.
- What an `Atomic` or a `Mutex` is given through a read-only element or handle is kept there
  ([Retaining a borrow](docs/design.md#retaining-a-borrow)): one in the element a `foreach` lends, one
  in the payload of a `Shared` parameter, and one in what a record passed by value owns, given another
  borrow of the same record. After `foreach (c in cells) { c.slot.store(.some(&x^)); }`, `drop(x)` was
  accepted with the pointer still in `cells`. It is `L0512`, `L0513`, `L0641`, `L0646`, or `L0647`.
  Upgrade by ending the use first, by borrowing what lives longer, or by writing `@(escape=stored)` on
  the parameter.
- A borrow of a container of records holding views that a method with `self: inout` returns keeps the
  receiver borrowed ([Procedure result contracts](docs/design.md#procedure-result-contracts)). After
  `p := table.first()`, where `first` returns `&self.entries[0]` and an entry holds a `[]int`,
  `table.entries.clear()` was accepted, and `p` read freed memory. It is `L0511`, `L0512`, or `L0641`.
  Upgrade by ending the use of `p` first, or by copying the entry.
- A result holding what an element of a variadic pack does borrows what that element was given, also
  where records holding views are stored there ([Variadic
  parameters](docs/design.md#variadic-parameters)). With `last(lists: ..[]Item)` returning
  `lists[0]` and an `Item` holding a `[]int`, a procedure could return `last(items[:])` with `items` a
  local. It is `L0526`, or `L0511`, `L0512`, or `L0641` at a write. Upgrade by keeping the storage
  longer, or by copying the records.
- Assigning through a map index ends every borrow of the map's entries, also where the keys are
  constants that differ and the elements hold borrows ([Maps](docs/design.md#maps)). After
  `p := &m[1]`, `m[2] = Item{view = xs}` was accepted, and `p` read freed memory where the insertion
  moved the entries. It is `L0511`, `L0512`, or `L0641`. Upgrade by ending the use of `p` first, or by
  copying the entry.
- A dynamic array that a spread was appended to borrows what the spread's elements do
  ([Values that contain borrows](docs/design.md#values-that-contain-borrows)). With `b` a `[1]^T`
  holding `&x`, `a.append(..b[:])` left `x` free, so `a[0]` could read a value that had been dropped.
  It is `L0511`, `L0512`, `L0513`, `L0526`, or `L0641`. Upgrade by keeping `x` as it is while `a` is
  used. `b` itself is free again after the append, and may end.
- An element that an iterator hands back a copy of holds the borrows in that copy, in a `foreach` as in
  a call of `next` ([Values that contain borrows](docs/design.md#values-that-contain-borrows)). Over
  `view.copied()` of a `[]^T`, or a type whose `next` returns `self.items[i]`, `v = e` in the loop left
  what `v` points at free, so it could be dropped while `v` was used. It is `L0511`, `L0512`, `L0513`,
  `L0526`, or `L0641`. Upgrade by ending the use first, or by keeping the storage longer.
- What is read through a pointer that `find`, `find_mut`, or `try_find_or_insert` returned holds what
  the map's value does ([Procedure result contracts](docs/design.md#procedure-result-contracts)).
  With `m` a `map[int][2]^T`, `p := (m.find(1) or_else panic(""))^[1]` could leave `x` free where
  `p` is `&x`, so `p` was used after `x` had been dropped. It is `L0511`, `L0512`, `L0513`, `L0526`, or
  `L0641`. Upgrade by ending the use first, or by keeping `x` longer.
- A `&mut x` given to a `@(escape=stored)` parameter is a mutable borrow, also where `x` holds
  read-only views ([Escape levels](docs/design.md#escape-levels)). The call counted as a read of `x`
  and what kept the pointer as a read-only borrow, so after `first := &x.list[0]`, a callee, or
  `p^.list.clear()` through the `p` it was kept in, could free what `first` reads. It is `L0511`,
  `L0512`, or `L0641`. Upgrade by ending the other use first, or by leaving `@(escape=stored)` off a
  parameter that nothing keeps.
- A mutable borrow stays one in a value where either a mutable or a read-only part may hold it
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). With `U` a union of a `^T` and a
  `^mut T`, `v := U.write(&mut x)` borrowed `x` read-only, and so did a call whose result is a record
  of both, so `first := &x.list[0]` was accepted while `v` cleared the list. It is `L0511` or `L0512`.
  Upgrade by ending the use of `v` first.
- A mutable pointer or view that a call reads from below a `@(escape=stored)` argument and keeps is a
  reborrow of the one it read ([Weakening and
  reborrows](docs/design.md#weakening-and-reborrows)). With `keep(out, &p)` appending `from^` to
  `out`, `p` stayed free, so `keep` could be called twice and `out[1]^.clear()` could free what
  `out[0]` was used for. It is `L0641`. Upgrade by ending the use of what was kept before using the
  carrier it was read from.
- A `foreach` over a type with its own iterator, as `container.Deque`, borrows what it loops over
  also where that is reached through a pointer, a view, or a box ([Borrowing
  iteration](docs/design.md#borrowing-iteration)). `foreach (list in shelf^.lists)` left
  `shelf^.lists` free, so `shelf^.lists.clear()` in the loop, or after it with a borrow of an
  element in use, was accepted, and the program read freed memory. It is `L0641`, `L0511`, `L0512`,
  or `L0526`. Upgrade by changing the container after the loop, or by looping over a copy.
- What a value of a multiple declaration or assignment borrows is borrowed until that value is
  written: through the values after it, the destinations, and earlier writes
  ([Evaluation order](docs/design.md#evaluation-order)). `x, p = [dynamic]int{5}, x[:]` left `p`
  viewing freed memory, and `p, q := &mut x, &mut x` gave two mutable pointers to one place. It is
  `L0511`, `L0512`, or `L0641`, also where the borrow is never used again, and so is a mutable pointer
  or view among the values after a live reborrow of it, as in `p, q = q, p` after `q := &mut p^`.
  Upgrade by writing separate statements, or by borrowing after the write.
- Overwriting a field, an element, a pointee, or a map entry uses what the old value's `hook(drop)`
  may read, as overwriting a whole local does ([Lifecycle hooks and resource
  types](docs/design.md#lifecycle-hooks-and-resource-types)). The hook could read a value already
  dropped. It is `L0512` or `L0511`. Upgrade by overwriting the value before what it borrows ends.
- A default that reads a parameter to its left borrows from the argument, as a written one does
  ([Evaluation order](docs/design.md#evaluation-order)). With `b: ^mut T = a`, a call gave the callee
  two mutable pointers to one place, and a returned default could outlive the argument or its arena. It
  is `L0511`, `L0512`, `L0526`, `L0592`, or `L0641`. Upgrade by making the parameter an `Option`, and
  using the other one where it is `.none`.
- A receiver is held for its call as any other argument is
  ([Parameter semantics and ABI lowering](docs/design.md#parameter-semantics-and-abi-lowering)): a plain
  `self` of a managed type, or one that is or holds a mutable view; `x.clone(allocator)`; a map behind
  a pointer whose `keys()`, `values()`, or `entries()` are kept; and one of `split_at_mut`,
  `chunks_mut`, or an indexing operator while the arguments after it run. `b^.value(eat(move(b)))`
  read freed memory. It is `L0511`, `L0512`, or `L0641`. Upgrade by evaluating the later argument, or
  ending the view, first.
- A call may not take a place holding a mutable pointer or view together with a reborrow of it, in
  either order ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)): `f(&c, c.p)` was
  accepted and `f(b = c.p, a = &c)` was not. So a method taking `self: inout` cannot be given a slice of
  a `[]mut T` field of the same value. It is `L0641`. Upgrade by passing the parts the callee needs.
- What a call may move or store is followed through more of what it is given
  ([Values that contain borrows](docs/design.md#values-that-contain-borrows)): the carriers of a
  record passed by value and a capture's own; an `Atomic` or a `Mutex` behind a read-only pointer; and
  the subject of a `dyn` view, a read-only one too. After `f(Into{&mut p, &xs[0]})` stored the
  pointer in `p`, `drop(xs)` was accepted with `p` in use. It is `L0512`, `L0641`, `L0647`, `L0537`, or
  `L0730`. Upgrade by ending the use first, or by borrowing what lives longer.
- An owner built with an allocator a procedure received, and stored through what a call returned, as
  `d.get()^.xs = make([dynamic]int, 4, a)` or a `Mutex`'s guard does, is in the caller's argument
  ([Allocator regions and region
  provenance](docs/design.md#allocator-regions-and-region-provenance)). It could be used after its
  arena had ended. It is `L0537`, or `L0536` where the argument or static storage outlives the arena.
  Upgrade by keeping the arena longer, or by using the default allocator.
- A managed place written as a map literal's key may not be changed or moved by its value
  ([Evaluation order](docs/design.md#evaluation-order)): `map[string]int{s = replace(inout s)}` read
  freed memory. It is `L0511`, `L0512`, or `L0641`. Upgrade by writing `s.clone()` as the key.
- A mutable pointer or view taken from a `foreach` or `case` binding suspends the stored one it names
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). Two loops over one array of
  `^mut int` could each `spawn` a task writing through them. It is `L0641`; one loop is accepted.
  Upgrade by spawning from one loop in each `parallel` block.
- The drop of a `move` parameter at its procedure's end uses what the parameter borrows
  ([Parameter semantics and ABI
  lowering](docs/design.md#parameter-semantics-and-abi-lowering)). A hook could read a local that had
  ended, and a guard given by `move` could hold up a task the procedure waits for. It is `L0513` or
  `L0733`. Upgrade by dropping the parameter first.
- More races on globals are `L0731`
  ([Globals while tasks run](docs/design.md#globals-while-tasks-run)): a write through a mutable borrow
  taken before the first `spawn`, of a global that a kept view or a thread's exit reads; one through a
  `[]mut T` that a helper returned, or left in an argument, out of a global; one through a mutable
  borrow of a global, which a kept view or a thread's exit reads, given to a call that runs a block;
  and a read of `mutex.value`. Upgrade by ending the borrow before the block, or by locking.
- More joins that could wait forever are `L0733`
  ([Releasing before the join](docs/design.md#releasing-before-the-join)): with a guard and its mutex
  in one parameter or capture, and with a task that locks a global mutex by name. Upgrade by dropping
  the guard before the block ends.
- An unknown name in a generic procedure's signature is `L0306` where it is declared
  ([Operator lookup and overload
  resolution](docs/design.md#operator-lookup-and-overload-resolution)). A group passed over the member
  and ran another. Upgrade by correcting the name, or by removing the procedure.
- An argument typed after inference no longer makes a group prefer a member that takes it by `move`,
  and the more specialized member is found by comparing what each argument fills rather than parameters
  by position ([Operator lookup and overload
  resolution](docs/design.md#operator-lookup-and-overload-resolution)). A few calls run another member,
  or are `L0391`. Upgrade by calling the member by name, or by writing the argument's type.
- The types in a slot's signature mean the same in every package that views the interface: what they
  mean in the interface's own ([Runtime polymorphism](docs/design.md#runtime-polymorphism)). With an
  `int.Elem` in two packages, a call through the view passed one type to a method that took the other.
  Upgrade by passing what the interface's package says, or by declaring the constant there alone.
- A `dyn` type is `L0463` when a slot is generic, or when a slot's signature does not resolve for the
  view's arguments ([Dyn compatibility](docs/design.md#dyn-compatibility)). The slot was missing from
  the view. Upgrade by correcting the slot, or by moving it to an interface that no view names.
- An `@(export)` of `memcmp` with another type is `L0600`, and one whose name starts with `llvm.` is
  `L0635` ([C runtime](docs/compiler-guide.md#c-runtime)). The first made every text comparison wrong,
  and the second failed in clang. Upgrade by renaming the export with `@(link_name)`.
- Two generic `impl` blocks of equal rank cannot both give an instance a `hook(copy)`, `hook(drop)`,
  `==`, or `hash` of one name, nor an operator and a method of one name
  ([Generic types](docs/design.md#generic-types)). Neither hook ran, so a resource was never released,
  or was released twice, and `==` compared the fields. It is `L0409`. Upgrade by giving the instance a
  block of its own, or by bounding one of the two.
- A private member is not found from another package because a block of equal rank gives a public one
  the same name ([Generic types](docs/design.md#generic-types)). It is `L0392`. Upgrade by marking it
  `@(public)`.
- A body-local `impl` block cannot declare an `==` or `hash` after values of the type were compared,
  hashed, or used as map keys
  ([Methods and implementation blocks](docs/design.md#methods-and-implementation-blocks)). Some of the
  earlier uses ran it and some did not. It is `L0409`. Upgrade by moving the block before them.
- A temporary's `hook(drop)` counts as a call where the temporary ends
  ([Global write effects](docs/design.md#global-write-effects)). With a hook that clears `cache`,
  `n := make_guard().get();` left a live `view := cache[:]` over freed memory. It is `L0512`, or
  `L0731` or `L0732` in a `parallel` block. So are the drops of a `switch` payload or `foreach` element
  nothing binds, of the failure `or_else` replaces, and of what `try_append`, `try_insert`, `try_box`,
  and `try_clone` hold when they run out of memory. Upgrade by ending the borrow first, or taking it
  again after the statement.
- What a delegated or inherited operator writes and reads counts at its use
  ([Global write effects](docs/design.md#global-write-effects)). `a == b` on a `D :: distinct K` ran
  `K`'s `==` unseen. It is `L0512`, or `L0731` in a `parallel` block. Upgrade as for a call of `K`'s
  operator.
- `exchange(inout f, g)` on a procedure variable gives it `g`
  ([Global write effects](docs/design.md#global-write-effects)). A later `f()` was taken to run only
  what `f` held before. Upgrade by ending the borrow that `g` invalidates, or by not sharing what it
  writes.
- A `hook(copy)` counts among what a task or its parent runs
  ([Globals while tasks run](docs/design.md#globals-while-tasks-run)). A hook writing through a view
  stored in a global, or allocating from an allocator stored in one, ran in two tasks at once. It is
  `L0731` or `L0732`. Upgrade by copying before the block, or by using an `Atomic`.
- A slice literal in a `for` condition or update, a `case` value, or a `defer` of a single statement
  ends with it ([Slice literals](docs/design.md#slice-literals)). A view of one kept for the next pass
  saw the next pass's elements. It is `L0513`. Upgrade by declaring the slice before the loop.
- A file-scope `when` condition waits for a branch that may declare an operator, a `hook(convert)`, or
  the `iter` or `next` it may use ([when statement](docs/design.md#when-statement)). One that only its
  own branch could answer was answered without it, and is `L0389`. Upgrade by moving the declaration
  out of the branch.
- A constant of a `distinct` type is a generic argument only where its type is wanted
  ([Generic argument identity](docs/design.md#generic-argument-identity)). With `M : Meters : 2.0;`,
  `C(M)` was accepted for a `C :: struct($V: Feet)`, and for a `$V: f64`. It is `L0432`, or `L0443`
  for an interface. Upgrade by converting the constant, as in `C(Feet(M))`.
- A `$` parameter given by position and again by name is an error, as for a plain parameter
  ([Named arguments](docs/design.md#named-arguments)). `two(1, N = 2)` for a
  `two :: proc($N: int, $M: int)` gave the 1 to `M`. It is `L0392`. Upgrade by naming the parameter
  that is meant.
- An unknown name in a `where` bound is an error
  ([where clauses](docs/design.md#where-clauses)). A misspelled `Sortabel(T)` silently took the
  procedure out of its group. It is `L0315`. Upgrade by correcting the name.
- Exceeding the generic instantiation limit is `L0436` wherever it happens
  ([Specialization](docs/design.md#specialization)). While a group's member was tried, the member was
  dropped instead, and the call went to another. Upgrade by instantiating less deeply.
- A constant cannot hold a `[]mut T` that has elements
  ([Materialization](docs/design.md#materialization)). `X :: []mut int{1, 2, 3};` was accepted, and
  a write through a copy of `X` changed it for the next use. It is `L0705`. Upgrade by writing
  `[]int`, or a variable.
- Compile-time evaluation refuses to use storage through a pointer to another type
  ([Compile-time procedure evaluation](docs/design.md#compile-time-procedure-evaluation)).
  `(^u32)(rawptr(&x))^` of an `f32` answered 0, not its bits. It is `L0341`. Upgrade with
  `unsafe.transmute`.
- A pack that a `..` spread joins, of more than 262,144 elements of no size with a copy or drop hook,
  panics ([Variadic parameters](docs/design.md#variadic-parameters)). It overflowed the stack at
  about a million. Upgrade by passing the slice as a lone spread.
- A call that stores a borrow its argument holds through another carrier the argument holds retains it
  ([Retaining a borrow](docs/design.md#retaining-a-borrow)). With
  `f :: proc(p: ^mut Pack) { p^.dest^.view = p^.src; }`, `pack := Pack{&mut global, local[:]};
  f(&mut pack);` left `global` with a slice of freed memory. It is `L0647`, or `L0646` where the
  borrow is a parameter's. Upgrade by packing a borrow that lasts as long as the destination, or by
  writing the parameter `@(escape=stored)`.
- A by-value or `move` parameter's own storage may not be borrowed into what a carrier in the same
  parameter leads to ([Retaining a borrow](docs/design.md#retaining-a-borrow)).
  `p.dest^.view = p.items[:]` with `p: move Owner` left the destination with a slice of freed memory,
  and is `L0647`. Upgrade by storing a copy, or a borrow of something that lasts longer.
- A call that never returns, written among what an `assert` prints, does not end a procedure
  ([Built-in procedures](docs/design.md#built-in-procedures)). `assert(ok, "x", g(die()));` was taken
  to diverge, so a procedure could end without a result, or return although declared `-> !`. It is
  `L0365` or `L0710`. Upgrade by writing the missing `return` or `panic`.
- A type's own definition cannot ask for its members or whether it is copyable
  ([Built-in procedures](docs/design.md#built-in-procedures)). An array length from `fields_of(S).len()`
  in `S` was 0, and `is_copyable(S)` there false, whatever the finished type answers. Each is `L0364`,
  as `size_of(S)` is, and so is a bound that asks, as `where is_copyable(T)` on the `Held(S)` of a
  field of `S`. Upgrade by writing the length out, or by dropping the bound.
- A `defer` that uses a borrow of a local a plain `return` hands over is an error
  ([Returned constructions](docs/design.md#returned-constructions)). `p := &a; defer log(p^.len());
  return a;` read the local after it was moved, and is `L0512`, as `return move(a)` is. Upgrade by
  returning `a.clone()`, or by logging before the `return`.
- An enum constant that a `$N` parameter holds is no array length and no `Simd` lane count
  ([Fixed arrays](docs/design.md#fixed-arrays)): `[$N]int` with `$N: Color` was accepted where `[N]int`
  was not. It is `L0384` or `L0683`. Upgrade by writing `[int(N)]int`.
- `size_of`, `align_of`, and `is_copyable` reject `type` and a type that holds one
  ([Built-in procedures](docs/design.md#built-in-procedures)), which exist only during compilation.
  Each answered a number, and is `L0378` or `L0453`. Upgrade by removing the question.
- What a pending `defer` reads must be live, and not outlived, wherever a panic may start
  ([`defer` statement](docs/design.md#defer-statement)). Missed were a panic in a deferred statement
  written without a block, as `defer x = make();` over an older `defer` that reads `x`; in a loop's
  condition or update as it runs again; in what follows a conditional expression one arm of which
  moves; and in a `drop` hook at the end of a scope. The `defer` read uninitialized, dropped, or
  ended storage. Each is `L0500` or `L0513`. Upgrade by giving the variable its value before the
  statement that may panic, or by registering the `defer` after it.
- An index, a slice bound, or a later destination's index may not move the variable the element is
  in ([Evaluation order](docs/design.md#evaluation-order)), and neither may the replacement of an
  `exchange` ([Exchange](docs/design.md#exchange)). `xs[take(move(xs))]` panicked or read a moved
  value, and `exchange(inout x, move(x))` returned one. Each is `L0500`. Upgrade by evaluating the
  index or the replacement into a local first.
- Ordering a distinct type is an error where a `<` it inherits or delegates to is not `@(public)`
  ([Distinct types](docs/design.md#distinct-types)). It was ordered by the built-in `<` instead.
  Upgrade by exporting the operator.
- A distinct type that declares `>`, `<=`, or `>=` but no `<` inherits its underlying type's `<`
  ([Distinct types](docs/design.md#distinct-types)), and one that declares `!=` but no `==` its
  `==`. It was compared by the built-in operator, so `a < b` and `a > b` could both hold, and `sort`
  used that order. Upgrade by declaring the `<` or `==` that is wanted.
- Two bounds that require an associated constant or type of one name must agree on it
  ([Interface bodies](docs/design.md#interface-bodies)). The bound written first decided what
  `T.SCALE` was; it is `L0408`. Upgrade by dropping one bound, or by making the members agree.
- A composite literal's type is not written in parentheses, as [grammar.md](docs/grammar.md) says:
  `(Foo){x = 1}` was accepted. Upgrade by removing the parentheses.
- A call through a procedure value takes in what the value runs in three cases that were missed
  ([Global write effects](docs/design.md#global-write-effects)): a value that differs between the
  passes of an unrolled `foreach`; a parameter read by another parameter's default, as in
  `two :: proc(f: proc(), n: int = run(f))`; and a member the compiler supplies, as
  `f := ([dynamic]Guard).clear`, which runs its elements' `drop` hooks or operators. A borrow of a
  global the call writes was used after it, and tasks could race. Each is `L0512`, `L0511`, or
  `L0731`. Upgrade by ending the borrow before the call, or by not sharing the global.
- A call that stores a borrow it took through one field of its argument into a field of another type
  leaves that borrow there
  ([Values that contain borrows](docs/design.md#values-that-contain-borrows)). After
  `link :: proc(s: ^mut S) { s^.p = &s^.xs[0]; }`, `s.p` could outlive what `s.xs` borrowed, and a
  mutable one was used beside `s.xs`. Each is `L0513`, `L0512`, or `L0641`. Upgrade by keeping what
  the slice borrows for as long as the pointer, or by using one of them at a time.
- A load or a store through a pointer reaches every place it may point at
  ([Places and overlap](docs/design.md#places-and-overlap)). Missed were a place the pointer is given
  later in a loop, a field reached through another pointer where it may also name a whole variable,
  and a pointer read back out of a record, as `h^.q^.v`. A borrow stored there could be used after
  its storage ended. Each is `L0513` or `L0512`. Upgrade by ending the use before the storage.
- An `inout` result, or a part of one, that a `..dyn I` pack views stays borrowed until the call
  returns when its type is a `string`, a container, or anything else with a copy or drop to run
  ([Variadic parameters](docs/design.md#variadic-parameters)). With
  `pick :: proc(d: inout [dynamic]string) -> inout string`, `fmt.println(pick(inout d), empty(inout d))`
  printed what `empty` had left in the freed element, and is `L0511`. So is
  `fmt.println(pick(inout d), pick(inout d))`, a formatted `assert` or `panic` given the same, and a
  `dyn proc` view of a capture literal in an `inout` result while what holds it is written. Any other
  type is copied where it is written, so `fmt.println(n_of(inout o), bump(inout o))` prints the `n`
  from before `bump`. Upgrade by borrowing once, as `r := &rec_of(inout o);` for
  `fmt.println(r.name, r.n)`, by adding a value `operator([])` beside an `inout` one, or by making the
  calls in separate statements.
- Spelling a float cannot fail ([`core:fmt`](docs/standard-library.md#corefmt)).
  `fmt.try_spell_f64` and `fmt.Backend_Error` are removed, and `json.Write_Code` loses
  `Backend_Failure`. Upgrade by calling `fmt.spell_f64`, which answers the count itself, without the
  `or_return` or `switch` around it, and by removing the `Backend_Failure` case of a `switch` over a
  JSON write error.
- A receiver written `self, u: $U` counts as the type it is when members are ranked, not as a `$U`
  ([Operator lookup and overload
  resolution](docs/design.md#operator-lookup-and-overload-resolution)). In a group of
  `first :: proc(self, u: $U)` and `second :: proc(self: Plain, u: $V)`, `second` was chosen, though
  neither is more specialized, and the call is `L0391`. A group of `proc(self, u: []$U)` and
  `proc(self: Plain, u: $V)` was `L0391` for a slice, and chooses the first. Upgrade by calling the
  member by its own name, or by removing one from the group.
- A part of an `impl` subject's pattern that could match no instance is an error however deep it is
  ([Generic types](docs/design.md#generic-types)). `impl Holder(Vec(Nope, $N))`,
  `impl Holder([]Vec($T))` with too few arguments, and `impl Vec($T, "x")` for an `int` parameter
  were accepted, and the block was on no type. Each is reported as the application itself would be,
  `L0306`, `L0431`, or `L0432`. Upgrade by correcting the subject, or by removing the block.
- Compile-time evaluation rejects a borrow of a constant whose type has a `hook(drop)` or
  `hook(copy)`, as it does any other use of one
  ([Compile-time procedure evaluation](docs/design.md#compile-time-procedure-evaluation)). With
  `H :: Hooked{1};`, `p := &H; q := p^;` copied `H` without running its hook, so a constant could
  differ from what the same call gives at run time. It is `L0341`, and so are a slice of such a
  constant array and a `foreach` over one. Upgrade by reading the fields that are needed, `H.n`, or
  by making the call at run time.
- Comparing or hashing an array or record at compile time counts a step for each part, toward the
  limit of 1,000,000 ([Compile-time procedure
  evaluation](docs/design.md#compile-time-procedure-evaluation)). Comparing two arrays of 20,000
  elements 20,000 times took 40 seconds, and is `L0342`. Upgrade by comparing less in one constant.
- A call's `inout` result, and each part of one, is borrowed as the place it is
  ([`inout` results](docs/design.md#inout-results)). With
  `rec_of :: proc(o: inout Outer) -> inout Rec`, `v: []int = rec_of(inout o).xs; o.rec.xs.clear();`
  with `v` in use was accepted, the result being taken for a temporary. So was a slice, `&` or
  `&mut` of a part, a `foreach`, a `switch` payload, a map view, and
  `two(inout rec_of(inout o).n, inout o.rec.n)`. Each is `L0511` or `L0512`. Upgrade by ending the
  use of the borrow before the variable the call was given is used again. A borrow of a part may now
  also be returned or kept past its statement, which was `L0526` or `L0513`.
- `&binding` of a `switch` payload or `foreach` binding that views a place borrows the binding too
  ([Switch ownership](docs/design.md#switch-ownership)). In `case .owned(&mut text):`,
  `view := &text; text = "new"; view^` read a string the assignment had freed, and is `L0512`, as it
  is for `view := text[:]`. Upgrade by ending the use of the borrow before the binding is written.
- `bytes()`, `runes()`, and `rune_offsets()` borrow an owning `string` reached through a pointer or
  a slice ([string type conversions](docs/design.md#string-type-conversions)). With `p := &rec`,
  `b := p^.name.bytes(); rec.name = "other"; b[0]` read freed text, and a procedure could return such
  a view of its own local. Each is `L0511` or `L0526`, as it is for `rec.name.bytes()`. Upgrade by
  ending the use of the view first, or by keeping a `copy()`.
- A place reached through a pointer chosen among more than eight places is checked against all of them
  ([Minimum provenance precision](docs/design.md#minimum-provenance-precision)). With `p` one of nine
  `&mut r^.p0` to `&mut r^.p8`, `v := &p^.x; p^.x = 1; v^` was accepted, and is `L0641`, as it is for
  eight. A write of another field, as `p^.y`, is rejected too while `v` is in use, and the message names
  the limit. Upgrade by ending the use of the borrow first, or by choosing among fewer places.
- A borrow stored or read through what a call hands back is one in the part of the argument it points
  at ([Values that contain borrows](docs/design.md#values-that-contain-borrows)). With
  `holder_of :: proc(o: ^mut Outer) -> ^mut Holder { return &mut o^.h; }`,
  `{ w := 3; holder_of(&mut o)^.b = &w; } o.h.b^` read `w` after it had ended, and is `L0513`, as it is
  after `o.h.b = &w`. So is the same through a slice, a method's result, a record or `Option` holding
  the pointer, and a call through a procedure value. An `inout` result of a method, or of a procedure
  given a `^mut T`, also borrows what it was given, so `v := &o.place().q; o.h.q = 1; v^` is `L0511`.
  Upgrade by storing a borrow that lasts as long as the argument, or by ending the use of the result
  first.
- `shared` and `try_shared` are checked as the calls they are
  ([Shared ownership](docs/design.md#shared-ownership)). `shared(d, pick(&mut d))` cloned `d` after
  `pick` had freed what it held, and is `L0511`, as `box(d, pick(&mut d))` is. The globals the copy
  hook of what they clone reads count as read by the call, so a mutable borrow of one in use across it
  is `L0511`. Upgrade by evaluating the allocator into a local first, and by ending the borrow before
  the call.
- The type written for a definition is checked
  ([Constant declarations](docs/design.md#constant-declarations)). `Point : int : struct { x: int }`,
  `answer : string : proc() -> int { ... }`, and the same with an enum, a union, a distinct type, an
  interface, or a procedure group compiled, the written type ignored. Each is `L0310`. Upgrade by
  declaring it with `::`.
- An enum constant is no array length ([Fixed arrays](docs/design.md#fixed-arrays)) and no `Simd`
  lane count, as it is no index. `[Color.Blue]int` was an array as long as the variant's backing
  integer, and is `L0384`. Upgrade by converting it: `[int(Color.Blue)]int`.
- A `self: ^` method taken as a value has the type of a free procedure taking a pointer
  ([Receiver forms](docs/design.md#receiver-forms)). With `read :: proc(self: ^) -> int` in
  `impl Cell` and `read_free :: proc(p: ^Cell) -> int`, `f := Cell.read; f = read_free;` was
  `L0310`, naming one type twice, and `type_of(Cell.read) == type_of(read_free)` was false. A call
  through the value now passes the address: `f(cell)` is `L0310`. Upgrade by writing `f(&cell)`;
  `cell.read()` and `Cell.read(cell)` are as before.
- A built-in operation borrows its operands until it runs
  ([Evaluation order](docs/design.md#evaluation-order)). With
  `replace :: proc(s: inout string) -> string`, `s + replace(inout s)` read `s` after `replace`
  had freed its text. So did a chain such as `s + "-" + replace(inout s)`, a comparison, `in` on
  a map, a `switch` whose case value replaces its subject, and each of them on a `string_view`
  of `s`. Each is `L0511`, `L0512` where the string is file-scope or moved, or `L0641` through a
  pointer, as the same operands passed to a procedure are. Upgrade by evaluating the later
  operand into a local first.
- A carrier a procedure copies out of storage an argument reaches is a reborrow of the carrier
  stored there, as the same copy written at the call is
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). With
  `held :: proc(h: ^Holder) -> ^mut Node { return h^.n; }` and `c := Holder{r}`,
  `h := held(&c); r^.value = 1; h^.value = 2;` was accepted, `h` and `r` being two mutable
  pointers to one node in use at once. So was the same copy made through a mutable pointer, out
  of a slice, two loads down, or into a record, and one made through a procedure value or a
  `dyn` slot, whose result may be a copy of any carrier its arguments reach. Each is `L0641`, as
  it is after `h := c.n;`, and a result the callee weakened to a read-only carrier suspends
  writes through the stored one. A procedure's result does not say which element or field it
  copied, so `x := first_of(nodes[:]); y := second_of(nodes[:]);` with both in use is `L0641`
  too. Upgrade by ending the use of the copy before the stored carrier, or the one it was copied
  from, is used again, or by writing the copy at the call, as `x := nodes[0]; y := nodes[1];`,
  where different fields and constant indices are different places.
- A mutable carrier more than four projection steps inside a value is a reborrow of the carrier
  it was copied from, and a copy out of there a reborrow in turn
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
  [Minimum provenance precision](docs/design.md#minimum-provenance-precision) lets the carriers
  that deep share a path, and the shared path was taken to hold no mutable carrier at all. With
  `n: ^mut Node` five fields down, `c.b.c.d.e.n = r; h := c.b.c.d.e.n; r^.value = 1;
  h^.value = 2;` was accepted, and so were the same two views of one node made by a literal, a
  whole copy, a store through a pointer, a `stored` argument, and a call handed the value. Each
  is `L0641`, as it is one field down. Upgrade by ending the use of the copy before the carrier
  it was copied from is used again.
- What a call returns out of a value whose paths its result contract merged is a reborrow of
  the carrier it copies, as it is where the paths are told apart: with `c` holding nine
  `^mut Node` in an array, the first of them `r`, `h := first(c); r^.value = 1; h^.value = 2;`
  was accepted, and is `L0641`. Upgrade as for the entry above.

- A borrow stored through a `foreach` loop's `&mut` binding is kept where it borrows the storage the
  loop goes through a pointer or a view to reach
  ([Values that contain borrows](docs/design.md#values-that-contain-borrows)). With
  `p := &mut h`, `foreach (&mut item in p^.items) { item = &p^.count; }` left `h.items` borrowing
  nothing, so `return h;` handed back a dangling pointer, and `h` could be written, or what it owns
  freed, while an item was in use. Each is `L0511`, as after `p^.items[0] = &p^.count;`. Upgrade by
  ending the use of what was stored before its storage is used again, or by storing a borrow of
  storage that outlives the source.

- A place four or more pointers below a parameter stays borrowed after a store of a carrier of
  another type down there ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). With
  `node` that far down, `total := &mut node^.kids[i]^.total;
  node^.side^.view = &node^.kids[1]^.count; node^.kids[0]^.total = 2; total^ = 1;` was accepted,
  though `kids[i]` may be `kids[0]`. It is `L0641`, as it is nearer the parameter. Upgrade by ending
  the use of the borrow before the other place is used.

- A file-scope `when` condition waits for three declarations it took for settled
  ([when statement](docs/design.md#when-statement)), each of which silently selected the other
  branch. With `when (true) { byte :: i64; }` in the package, `when (width() == 8)` selected its
  `else` where `width` returns `size_of(byte)` after a block `{ byte := 1; }` of its own, where
  `width` is called by a procedure with a parameter named `byte`, and where `width` is reached
  through a procedure group: a local hid the package's name after its block, a caller's
  parameter hid it in the callee, and a group's members were not read. Each selects the first
  branch now, as a direct call of a `width` without the local does. A condition reads every
  member of a group it calls, so one whose unselected member names what only the condition's
  own branch declares is `L0389`. Upgrade by checking which branch such a condition was meant
  to select, and by calling the member itself where a group's other member closes a cycle.

- `exchange(inout destination, replacement)` holds its destination while the replacement is
  evaluated and stores the replacement as an assignment does
  ([Exchange](docs/design.md#exchange)). Three unsound programs were accepted. A replacement
  that frees the storage the destination is in, as `exchange(inout xs[0].n, grow(inout xs))`,
  read and wrote freed storage, and is `L0511`, or `L0641` through a pointer. So did one that
  writes what the destination's `inout` operator borrowed, as
  `exchange(inout grid[0], grid.grow())`: the place that operator names stays borrowed until
  the replacement is installed, so that is `L0512`, and a read there such as `grid.count()` is
  `L0511`. And `exchange(inout h^.view, local[:])` through a pointer `h` left a slice of `local`
  in storage that outlives it, which is `L0647` or `L0513` as `h^.view = local[:]` is. Upgrade
  by evaluating the replacement into a local before the `exchange`.
- A map whose key compares by an inherent `==` no longer has its constant keys told apart
  ([Minimum provenance precision](docs/design.md#minimum-provenance-precision)): that `==` may
  find two constants equal, so a store through one may replace the entry of the other. One
  unsound program was accepted. With a key type `Folded` whose `==` and `hash` take 2 and 3 for
  one key, `values[Folded(3)] = incoming; values[Folded(2)] = &local; return values[Folded(3)];`
  returned a pointer to `local`, and is `L0526` as the same return through `Folded(2)` was. A
  key that really is another entry, as `Folded(4)` there, is rejected with it. Keys that
  compare by the built-in `==`, a `distinct` type that declares no `==` among them, are told
  apart as before. Upgrade by keeping borrows of different lifetimes in separate maps, or by
  keying the map by a type that compares by the built-in `==`.
- `unsafe.write(place, value)` holds its place while the value is evaluated and stores the value
  as an assignment does, as `exchange` does
  ([Uninitialized capacity](docs/design.md#uninitialized-capacity)). Two unsound programs were
  accepted. A value that frees the storage the place is in, as
  `unsafe.write(xs[0].n, grow(inout xs))`, wrote freed storage, and is `L0511`, or `L0641`
  through a pointer. And `unsafe.write(h^.view, local[:])` through a pointer `h` left a slice of
  `local` in storage that outlives it, which is `L0647` or `L0513` as `h^.view = local[:]` is;
  a value that borrows from a parameter is `L0646` there unless the parameter is written
  `@(escape=stored)`. Upgrade by evaluating the value into a local before the write, and by
  marking the parameter whose borrows the written value carries `@(escape=stored)`.
- A compound assignment makes the call that names its destination once, before its right
  operand, and one that falls back to its binary operator assigns the operator's result
  ([Evaluation order](docs/design.md#evaluation-order)). Three unsound programs were accepted.
  With `grid[0]` a user `operator([])` returning `inout`, `grid[0] += grid.grow()` wrote storage
  the operand had freed: the place stays borrowed until it is written, so that is `L0512`, and
  an operand that reads `grid`, `grid[0] += grid[1]` included, is `L0511` or `L0512`. With a
  user `+` whose result keeps its right operand, `h += local[:]` left a slice of `local` in an
  `h` that outlives it, which is `L0513` or `L0647` as `h = h + local[:]` is. And `pool += 2`
  on a record holding a `mem.Arena` ended the arena while what it backs was in use, which is
  `L0537`. Upgrade by evaluating the operand into a local before the assignment.
- A destructuring declaration that discards a field of a temporary runs that field's `drop`
  hook, and the hook's writes are checked ([Destructuring](docs/design.md#destructuring),
  [Global write effects](docs/design.md#global-write-effects)). `n, _ := Pair{1, Noisy{}};`
  was accepted while a mutable pointer to a global the hook of `Noisy` writes was in use, where
  `n, _ = Pair{1, Noisy{}};` was `L0512`; both are. Upgrade by ending the use of the borrow
  before the destructuring.
- A `try_` insertion that is handed a provider ends the provider's region, since it drops the
  provider where it fails ([Container insertion](docs/design.md#container-insertion)). With
  `xs := box(1, a.allocator());` live, `_ = all.try_append(move(a));` was accepted, and so were
  `try_insert` into a dynamic array or a map, though a failed call drops the arena under `xs`.
  Each is `L0537`, as `drop(a)` is there. Upgrade by ending what the provider backs first, by
  moving the provider before anything is built from it, as `all.try_append(move(a))` followed
  by `all[0].allocator()`, or by storing it with a form that cannot fail, `append`, `insert`, or
  `m[key] = elem`.
- Replacing a provider in a box's payload ends its region, as replacing the box does
  ([Owned values](docs/design.md#owned-values)). With `a := box(mem.Arena.init());` and
  `xs := box(1, a^.allocator());` live, `a^ = mem.Arena.init();` was accepted and dropped the
  arena under `xs`; so were a store to a provider field of a boxed record and an `exchange` of
  either. Each is `L0537`. Upgrade by ending what the provider backs before replacing it.
- A provider selection whose package path holds a `\` is `L0658`, as the same path in an
  `import` is `L0329` ([Selecting a provider](docs/design.md#selecting-a-provider)). On Windows
  `@(default_allocator = ".\\providers:factory")` was accepted. Upgrade by writing `/`.
- `field.get` and `field.pointer` check the field where they are written, as a selection of it
  is checked ([Compile-time reflection](docs/design.md#compile-time-reflection)). A
  `meta.Field` made in the package that declares a private field and handed to another package
  read and wrote the field there, and is `L0471`, as `r.hidden` is. Through a read-only `^T`,
  both reached a [synchronized](docs/design.md#synchronized) field outside its package, as
  `value` of a `^sync.Atomic(int)`, and are `L0722`. Upgrade by exporting the field or reaching
  it through its package's procedures, and by passing a `^mut T` for a synchronized field.
- A call's result may be backed by any argument past the 64th parameter of the procedure
  called, where its summary names such a parameter
  ([Minimum provenance precision](docs/design.md#minimum-provenance-precision)). With
  `alloc: Allocator` the 65th parameter of `make_box`, which returns `box(1, alloc)`,
  `return make_box(..., arena.allocator());` of a local arena was accepted, where it is `L0592`
  with `alloc` the 64th. It is `L0592` there too, and says the limit may be the cause, as it is
  where another argument past it is the local one. Upgrade by passing the allocator among the
  procedure's first 64 parameters.
- Two constant keys of a map whose keys compare by an inherent `==` may name one entry in a
  multiple assignment ([Evaluation order](docs/design.md#evaluation-order)). With a key type
  `Folded` whose `==` and `hash` take 2 and 3 for one key,
  `m[Folded(2)].data, m[Folded(3)].data[0] = [dynamic]int{}, 7;` was accepted and wrote into
  the array the first write had dropped. It is `L0512`, as it is with `Folded(2)` twice, and so
  is the same statement with keys that are two entries. Upgrade by writing the two
  destinations in two statements.
- A procedure value initialized from either of two procedures keeps each result field's
  allocator bound ([Procedure result contracts](docs/design.md#procedure-result-contracts)).
  With `one` and `two` both returning a pair of dynamic arrays built with `x` and with `y`,
  and `swap` building them the other way round, `f := one if flag else two; f = swap;` was
  accepted, and is `L0645` as it is after `f := one;`. The fields were lost where the result
  holds owners and no borrow. Upgrade by giving `f` a procedure that backs each field as the
  first two do.
- A constant negative shift count lane and a constant zero divisor lane are errors beside a
  lane only known at run time ([Lane-wise operators](docs/design.md#lane-wise-operators)).
  With `x` a parameter, `v << Simd(i32, 2){x, -1}` and `v / Simd(i32, 2){x, 0}` were accepted,
  and so were `v >>= {x, -1}` and `v %= Simd(i32, 2){x}`, whose second lane is left out and so
  zero: the lanes were read only where the whole vector was a constant. They are `L0356` and
  `L0319`, as they are with a constant in place of `x`, and each would have panicked whenever
  it ran. Upgrade by writing a count or divisor that does not panic in that lane.
- A `switch` over an enum that declares its own `==`, or over a distinct type that compares by it,
  needs a default case ([Exhaustive switch](docs/design.md#exhaustive-switch)). The cases are
  compared by that operator, which may match none of them, and a switch naming every member then
  ran into undefined behavior. It is `L0366`. Upgrade by adding `default:`.
- A map view, a map iterator, or an iteration adapter passed to a task is checked through what
  it is over ([Sharing with tasks](docs/design.md#sharing-with-tasks),
  [`@(thread_affine)`](docs/design.md#thread_affine)). `spawn read(m.values())` took a
  `@(thread_affine)` value of the map to another thread, as `a.reversed()` and `a.indexed()` did
  an array's, and a task given `m.values()` over a `map[int]^mut int` wrote through the pointers
  while the parent still reached them. A record holding a map's `iter_mut()` was shared as if it
  were read-only. The first is `L0724` and the others `L0729`, as they are when the map or array
  itself is passed. A read-only view only borrows what it is over, so moving the view does not
  help. Upgrade by moving the container into the task, or by passing the mutable borrow itself.
- `core:time`'s `Time`, `Date`, `Time_Of_Day`, and `Date_Time` declare `<` alone
  ([The calendar](docs/standard-library.md#the-calendar)). `<=`, `>`, and `>=` on them are the
  [fallback](docs/design.md#operator-declarations) to `<` and answer as before, but the
  procedures `less_equal`, `greater`, and `greater_equal` are gone from the four types, so
  `time.Date.less_equal(a, b)` is `L0408`. Upgrade by writing the operator, `a <= b`, or
  `!time.Date.less(b, a)` where a procedure value is needed.
- `linalg.Vector2`, `Vector3`, `Vector4`, and `Matrix`, and `math.Complex` and `math.Quaternion`,
  no longer declare an `equal` operator ([`core:math/linalg`](docs/standard-library.md#coremathlinalg)).
  `a == b` and `a != b` are unchanged: they are the
  [structural equality](docs/design.md#comparison-operators) every record has, the same components
  in the same order by the element's `==`, a NaN component unequal to itself. The operator called
  by name, `linalg.Vector3(f32).equal(a, b)`, is `L0408`. Upgrade by writing `a == b`.
- `Small_Array`, `Deque`, and `Enum_Array` print a string or rune element quoted, as an array
  does ([Printed forms](docs/standard-library.md#printed-forms)): `["ada", "grace"]`, from
  `[ada, grace]`, so `["a, b"]` and `["a", "b"]` print apart. Every `core:container` type hands
  its `fmt.Options` on to its elements, where they were dropped: a hexadecimal option now prints
  an index set as `{A, FF}`. Upgrade by updating output that was compared as text.
- The members of `core:math`'s procedure groups are private: `wrapping_add_integer`,
  `wrapping_sub_integer`, `wrapping_mul_integer`, `wrapping_add_lanes`, `wrapping_sub_lanes`,
  `wrapping_mul_lanes`, `to_bits_f16`, `to_bits_f32`, `to_bits_f64`, `from_bits_u16`,
  `from_bits_u32`, and `from_bits_u64` ([`core:math`](docs/standard-library.md#coremath)). The
  specification never named them; they were public because nothing marked them otherwise, and
  naming one from another package is now an error. Upgrade by calling the group:
  `math.wrapping_add(a, b)`, `math.to_bits(x)`, `math.from_bits(bits)`. Where a procedure value
  of one member was wanted, wrap the group call in a procedure of the wanted type.
- In `core:container`, `Enum_Array.len`, `cap`, and `format`, `Deque.format`,
  `Priority_Queue.format`, and `Bit_Set.contains`, `len`, `cap`, `is_empty`, `is_subset_of`, and
  `format` take `self: ^`, as `Small_Array`'s and the index sets' readers do, so none copies the
  container to read it. Calls are unchanged. An interface slot written with a plain `self`, such
  as `slot len: proc(self) -> int`, is no longer met by these methods (`L0444`), and a procedure
  variable typed `proc(set: Bit_Set(E), member: E) -> bool` no longer takes
  `Bit_Set(E).contains` (`L0310`). Upgrade by writing the slot `self: ^`, which a method of
  either form meets, and the variable `proc(set: ^Bit_Set(E), member: E) -> bool`.
- `Small_Array.append` and `try_append` and `Deque.append` lend the borrowed values they copy:
  `append_copied`, and `Small_Array.try_append_copied`, take `..^T` where they took `..T`, as
  `Deque.try_append_copied` did ([Variadic parameters](docs/design.md#variadic-parameters)).
  `x.append(a, b)` makes one copy of each value where it made two, and no longer puts `L0507` in
  its caller's build. A call that appends two or more places of the container itself, such as
  `x.append(x.view()[0], x.view()[1])`, is now `L0512`, as it already was with one such place
  or a spread: the values stay borrowed while the container is written. Upgrade by copying them
  out first, `x.append(x[0], x[1])` or a `clone()` into a local.
- `mem.Scratch` and `mem.try_scratch` are gone. A `Scratch` was a
  [`mem.Arena`](docs/standard-library.md#coremem) without `from_buffer`: the same region, with
  the same members otherwise ([why](docs/comments.md#one-type-owns-a-local-region)). Each is
  `L0335` now. Upgrade by renaming: `mem.Scratch.init(..)` is `mem.Arena.init(..)`,
  `mem.try_scratch(..)` is `mem.try_arena(..)`, and the type `mem.Scratch` is `mem.Arena`. The
  arguments and behavior are the same. A program that wants the old name can declare
  `Scratch :: mem.Arena;`.
- What an expression evaluated keeps borrowing what it did when a later part of the statement, or
  the body of a `foreach` over it, writes the variable it came from
  ([Evaluation order](docs/design.md#evaluation-order)). Missed were a slice whose bounds write the
  slice it is taken of, as `s[exchange(inout s, t).len() - 3:]`; a value of `a, b := s, exchange(..)`
  or `rows[exchange(..)] = s`; and `foreach (v in s[:])`, `foreach (v in move(s))`, and a `foreach`
  over a conditional whose body assigns `s`. The storage viewed could then be freed while the view
  was in use. Each is `L0512`, `L0513`, or `L0641`. Upgrade by ending the use of the view first.
- Reading a plain element of a slice, as `xs[i]`, or traversing the slice by value, is a use of the
  element ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). With
  `first := &mut xs[0];`, `y := xs[i]; first^ = 1;` was accepted, and is `L0641`, as it is for a field
  of an element. Upgrade by ending the use of `first` before the read.
- An allocator handle and a view keep their region inside a record
  ([Allocator regions and region
  provenance](docs/design.md#allocator-regions-and-region-provenance)). Missed were a `foreach`
  element that is a record or union holding either; a record a procedure value returns or a
  container's `remove`, `pop`, or `lookup_value` hands back; a record, `Option`, or pointer given to a
  procedure value or a `dyn` slot; a handle the `dyn` value's own subject holds; and a view appended
  to or inserted in a container. What they back could be returned, or used after a reset, once its
  arena had ended. Each is `L0592` or `L0537`. Upgrade by allocating what outlives the arena
  elsewhere.


- A container of a move-only element cannot be copied into a variadic pack or a container
  ([Container insertion](docs/design.md#container-insertion)): `pack(xs)` for a `..[dynamic]D`
  parameter and `outer.append(xs)` copied its storage, which was then used after it was freed. Each is
  `L0503`. Upgrade by writing `move(xs)`.
- A parameter's default cannot hold `or_return` or `or_else return`
  ([Default values](docs/design.md#default-values)). It left the caller, without a result or with one
  of the wrong type. Each is `L0429` or `L0718`. Upgrade by handling the failure in the default or in
  the body.
- A number constant that its type cannot hold is never a conversion hook's argument
  ([Type conversion](docs/design.md#type-conversion)): with a hook from a distinct `f64`,
  `Small(300.5)` ran it where a variable of that value panicked. It is `L0712`, as is `u8(300.0)`,
  which was `L0373`. Upgrade by converting to the hook's parameter type first.
- A variable's type may not hold a `type`, as `[dynamic]type`, `Option(type)`, or a field a
  destructuring binds does ([`type` and `typeid`](docs/design.md#type-and-typeid)). It is `L0378`.
  Upgrade by using a `typeid`.
- The key and the receiver's pointer in `box[key] op= value` through an `operator([]=)`, or in one
  destination of several, may not be changed through a pointer before the write
  ([Evaluation order](docs/design.md#evaluation-order)). The write used the changed key. It is `L0511`,
  as for a map. Upgrade by copying the key into a local first.
- `_ :: proc() {...}` and `_ :: proc{...}` are checked
  ([Constant declarations](docs/design.md#constant-declarations)). Upgrade by correcting or removing
  the definition.
- A `stored` argument may land in itself however the call names it
  ([Retaining a borrow](docs/design.md#retaining-a-borrow)): as `&mut p^`, `inout p` with `p` the
  caller's own parameter, or a receiver behind a pointer or a `dyn` view. A returned record could view
  the ended frame. It is `L0646`, `L0511`, `L0526`, or `L0641`. Upgrade by marking the caller's
  parameter `@(escape=stored)`, or by not returning the value.
- An `Atomic` or a `Mutex` in a box, dynamic array, or map keeps what is stored in it, also where the
  callee takes the owner by value
  ([Retaining a borrow](docs/design.md#retaining-a-borrow)); and a capture literal stored directly in a
  `dyn proc` variable moves what its captures do, as one named first does. A borrow stored there could
  outlive what it borrows. It is `L0512`, `L0537`, `L0646`, or `L0647`. Upgrade by ending the use
  first, or by marking the parameter `@(escape=stored)`.
- An owner that a call through a procedure value or a view leaves in an argument is in the arena it was
  built with ([Allocator regions and region
  provenance](docs/design.md#allocator-regions-and-region-provenance)), also where the call was handed
  the allocator in a record, a pack, or a capture. It could be used after its arena had ended. It is
  `L0537`. Upgrade by keeping the arena longer.
- `@(by_ptr)` and `@(c_vararg)` on a parameter of a procedure type or an interface slot are `L0626` and
  `L0627` ([`@(by_ptr)`](docs/design.md#by_ptr)), and any attribute on a compile-time parameter, or
  another beside `@(c_vararg)`, is `L0607`. Each was ignored. Upgrade by removing it; a callback whose C
  type takes a pointer writes `^T`.
- What is borrowed through a pointer keeps the place it was taken in, wherever the pointer points later
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)): a pointer moved on one branch,
  in a loop, by `pp^ = &x` or a call given `&mut p`, or by a swap with its own reborrow. After
  `v := q^.items[:]; if (c) { q = p; }`, `q^.items.append(1)` could free what `v` views. It is `L0641`,
  `L0511`, or `L0512`. Upgrade by ending the borrow before the pointer is used again, or by
  using a second pointer.
- A `distinct` type over a pointer or a record declared after it is checked as what it wraps
  ([Distinct types](docs/design.md#distinct-types)), also where a signature in that record names it.
  Its borrows were not followed, so `D(&local)` could be returned, and `@(zero=)` accepted a payload
  with no zero value. It is `L0526`, `L0512`, `L0511`, or `L0423`. Upgrade as for the wrapped type.
- A lane of a vector in a packed struct may not be borrowed or passed `inout`
  ([`@(packed)`](docs/design.md#packed)), as an element of an array there may not. The reference was
  misaligned. It is `L0614`. Upgrade by copying the lane or the vector to a local.
- A slice literal in the header of an `if`, `switch`, or `foreach` with no initial statement, or in an
  `else if`, lives until the end of the block ([Slice literals](docs/design.md#slice-literals)), and
  its elements are dropped there. They were dropped at the end of the statement, though a view of them
  could be used later. Upgrade by giving the header an initial statement, or a block around it, where
  the earlier drop matters.
- What an indexed or sliced value was found in stays borrowed until its indices are evaluated
  ([Evaluation order](docs/design.md#evaluation-order)), also when it is a call's result, a literal, or
  a view: `row(inout g, 0).cells[clear(inout g)]` and `xs[:][replace(inout xs)]` read freed memory. So
  does the place an `inout` result names while a map literal's value or `box`'s allocator is. It is
  `L0511`, `L0512`, `L0537`, or `L0641`. Upgrade by evaluating the index first.
- The place a call's `inout` result names is borrowed from what the call was lent through a pointer an
  argument holds, and from a global the callee names ([`inout`
  results](docs/design.md#inout-results)). A borrow of a local could be stored there, and
  `shared().xs.append(shared().xs.len())` names the global twice. It is `L0511`, `L0512`, `L0513`, or
  `L0647`. Upgrade by storing what lives longer, or by evaluating the argument first.
- An allocator taken from a provider a call names, as `place(inout pool).allocator()` or
  `pool.lent()^.allocator()`, or from one inside an `inout` parameter, is that provider's
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
  What it allocated could be returned past the end of the arena. It is `L0592` or `L0537`. Upgrade by
  taking the arena from the caller.
- Two calls a constant `foreach` makes to one operator, or two uses of one default, each borrow their
  own arguments. The first call's were taken for the second's, so freed memory could be read. It is
  `L0511` or `L0512`. Upgrade by ending the borrow first.
- A container's insertion taken as a procedure value or met as a slot is `L0491` for move-only
  elements, and so is an `append` of elements that hold borrows; another keeps what its element
  borrows ([Container insertion](docs/design.md#container-insertion)). `([dynamic]Token).insert` freed
  an element twice, and a borrow could outlive its local. A kept borrow is `L0513` or `L0592`. Upgrade
  by wrapping the operation in a procedure.
- A file-scope `when` condition that calls a procedure whose body uses a record or a distinct type waits
  for the branches that may declare its lifecycle hooks, and so does one asking for `Cloneable`
  ([when statement](docs/design.md#when-statement)). The body kept the copies and drops of a type
  without the hook, in the program too. Where such a branch depends on the condition, it is `L0389`.
  Upgrade by moving the `impl` block out of the `when`.
- A `spawn` of a procedure that never returns is a task as any other
  ([Diverging procedures](docs/design.md#diverging-procedures)): what follows it in the block is
  checked, and what it was lent stays borrowed until the join. A local could be changed or moved while
  the task read it. It is `L0500`, `L0511`, or `L0512`. Upgrade by ending the uses before the `spawn`.
- A constant whose value is a parenthesized procedure or type ends with a `;`, as `F :: (proc() { });`, as
  every expression constant does ([Declarations](docs/grammar.md#declarations)). Leaving it out was
  accepted, and is `L0209`. Upgrade by adding the `;`.
- An interface requirement `T.LIMIT -> u8` does not hold where the constant does not fit the type
  ([Interface bodies](docs/design.md#interface-bodies)). A body that used `T.LIMIT` as a `u8` was
  `L0352`. Upgrade by requiring a type that holds the constant.
- A capture literal in a parameter's default is `L0716`, as anywhere outside a procedure body
  ([Capture literals](docs/design.md#capture-literals)). It was accepted. Upgrade by moving it into a
  procedure the default calls.
- [`@(require_results)`](docs/design.md#require_results) on an operator overload, or on the type of its
  result, holds where the operator is used: `sum := a + a;` with `sum` never read is L0698, as
  `sum := a.plus(a);` was. To upgrade, use the result or write `_ = a + a;`.
- `strings.join` is generic over what its slice holds, so it is no longer a procedure value: `f: Joiner =
  strings.join;` is `L0431`. Calls are as before. Upgrade by writing the call in a literal,
  `proc(parts: []string_view, separator: string_view) -> string { return strings.join(parts, separator); }`.
- A call may not be given a mutable or erased carrier that a global stores where the call reaches through
  it while tasks it started run, and a call or a task inside a `parallel` block may not be given storage
  that leads to one, at any depth ([Globals while tasks
  run](docs/design.md#globals-while-tasks-run)). With `values` a global `[]mut int` over `table`,
  `add(values)` was accepted where `add` writes `p[0]` beside a task that reads `table`, and so was
  `spawn add(&mut state)` with `state.view = values`. It is `L0731`. Upgrade by passing a borrow of the
  storage itself, by taking what the block needs before the first `spawn`, or by using the parameter
  after the join.
- The inferred contract of a callback that reads two or more loads below a record it is given by value or
  `inout` says which fields those loads go along ([Procedure result
  contracts](docs/design.md#procedure-result-contracts)). With `F :: type_of(first)`, where `first`
  returns `p.lexer.a`, `f: F = second;` was accepted where `second` returns `p.lexer.b`. It is `L0645`.
  Upgrade by writing the procedure type out, or by taking `type_of` a procedure that may return either.
- An element given to `append` or `try_append` as a place stays borrowed until the call starts
  ([Container insertion](docs/design.md#container-insertion)). `xs.append(ys[0], replace(inout ys))`,
  where `replace` empties `ys`, was accepted and copied freed storage. It is `L0511`, or `L0512` where the
  later argument moves or drops `ys`. Upgrade by copying the element first, as `ys[0].clone()`.
- The type of an interface's `$` parameter is checked at the declaration where it names no earlier
  parameter, as a generic type's is ([Interface bodies](docs/design.md#interface-bodies)). `Q ::
  interface($Self: type, $P: Nowhere)` was accepted as long as nothing applied `Q`; it is `L0306`.
  Upgrade by declaring the type or by removing the interface, which no program could apply.
- An argument lent mutably for a call stays so until the call ends, also where the call's result only
  reads and is kept ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). With `first ::
  proc(xs: []mut int, ys: []int) -> []int`, `v := first(a[mut :], a[:]);` was accepted, though
  `_ = first(a[mut :], a[:]);` was not. So was `v := mark(inout name);` where `mark` reads the global
  `name`. It is `L0511`. Upgrade by giving the call a copy of what it reads, as `b := a;` and
  `first(a[mut :], b[:])`, or by passing the procedure what it read from the global.
- An `-o` whose build would write over the input is refused, with exit status 2 ([Inputs and output
  paths](docs/compiler-guide.md#inputs-and-output-paths)). `lokec src.ll -o src.exe` wrote its module to
  `src.ll`, the source, and then removed it. Upgrade by passing an `-o` of another name or directory.
- An operator whose procedure has a [capture clause](docs/design.md#capture-literals) is refused, as the clause
  makes a value at run time. `add :: operator(+) proc(a, b: V) -> V capture(n) { ... }` was accepted and declared
  no operator. It is `L0716`. Upgrade by removing the clause.
- An [import path](docs/design.md#import-statement) has to be valid UTF-8 without a zero byte, and any other is
  `L0329`; so has the path of a provider, `L0658`, and that of a dependency in `loke.project`, `L0399`. The host took a
  zero byte for the end: `import "dep\x00ignored";` loaded `dep`. Upgrade by writing the name of the directory,
  and by renaming one whose name is not UTF-8.
- An attribute's string has to be valid UTF-8, as any `string`: `@(link_name="\xFF")` is `L0608`. Upgrade by giving
  the symbol another name.

### Added

- [`fs.canonicalize(path)`](docs/standard-library.md#filesystem-operations) gives the one absolute path of a
  file or directory, whatever the spelling: links gone through, or kept with `.Keep`, and on Windows each
  name in its stored case and long form.
- `process.Command.kills_tree` makes [`Child.kill`](docs/standard-library.md#coreprocess) end every process the
  child started as well.
- [`thread.stack_remaining()`](docs/standard-library.md#corethread) is how many bytes of its stack the calling
  thread has left, for a procedure that recurses as deep as its input asks.
- `lokec -dump-checked` prints what checking settled of every declaration and body in a program, for
  comparing two compilers ([Inspecting a compilation](docs/compiler-guide.md#inspecting-a-compilation)).
- The language server knows a union's variants: hover, go to definition, find references, and rename work on one
  where it is declared, constructed, matched, or compared, and document symbols list them. Document
  highlight marks the uses of the binding under the cursor, not each equal word
  ([Language server](docs/compiler-guide.md#language-server)). A field of an anonymous record has a hover
  where its type is written.
- `lokec -check` reports the errors and warnings of a program or a library and stops, with nothing
  built and no Clang needed ([Common options](docs/compiler-guide.md#common-options)). Building a package
  that is not named `main` names it, and no longer adds that `main` has no `main` procedure.
- `-test-jobs=N` sets how many tests `lokec -test` runs at once, and `@(test=alone)` marks a test that
  no other test of its package may run beside ([Running tests at
  once](docs/compiler-guide.md#running-tests-at-once)). Building and running the 166 tests of
  DerpMiner's generator took 166 seconds, and takes 48 on six processors.
- An error in a method of a generic type's `impl`, in its signature or its body, names the use that
  asked for the instance: `container.Set(f64)` reports `L0586` in the library, with `while
  instantiating` notes that lead back to the program's own line.
- Ending `lokec` on Windows, as from Task Manager or a build script, ends the tests it was running and
  what they started, as it did on Linux.
- A constant and a file-scope initializer may hold a pointer to a named constant, or to a field or
  element of one ([Materialization](docs/design.md#materialization)): `at: ^int = &LIMIT;`, or a table
  whose rows point to other tables. It was `L0341`, and had to be assigned when the program started.
- [`mem.allocation_failed(error, allocator)`](docs/standard-library.md#coremem) applies an allocator's
  failure policy to the `Allocator_Error` a `try_` operation returned, and never returns. A package
  outside `core:` can write its other operation over the `try_` one and still report the refused size,
  unwind under `.Panic`, and abort under `.Trap`.
- [`examples/parser`](examples/README.md) is the compiler's parser written in Loke, a program of
  several files. It accepts what `lokec` does and prints the tree `lokec -dump-ast` prints. The lexer
  it shares with `examples/lexer.loke` is now a package, `examples/lexer`.
- `Option.find()` and `find_mut()` lend what an `Option` holds as an `Option(^T)` or an
  `Option(^mut T)` ([Operator ownership](docs/design.md#operator-ownership)). With `h.big` an
  `Option` of a large record, `(h.big.find() or_else panic("none")).items[0]` copies nothing, where
  `h.big or_else panic("none")` copies the record, and a pointer to it took a `switch`.
- A method of a generic `impl` may name a larger instance of the block's type, as `-> Option(^T)` in
  `impl Option($T)` ([Generics](docs/design.md#generics)). It was `L0436`, whether or not anything
  called it.
- The copy-cost warning `L0507` names the form that makes no copy: `find()` for an `Option` that
  `or_else` or `or_return` copies out of, and `exchange(inout local.field, {})` for a field selected
  from a temporary, at any depth. For a `Result` or another union it names a `switch`.
- [`@(stack_size = N)`](docs/design.md#stack_sizen) on the root package clause sets the bytes of stack
  that a Windows executable's threads get, the main one and those of `core:thread`, instead of the
  linker's 1 MiB. `N` is a constant integer from 64 KiB to 1 GiB (`L0759`), written once across the
  root package (`L0753`) and never on an imported one (`L0613`). A test build has it too. Linux takes
  a program's stack from its limits and ignores the attribute. It replaces a `/STACK` in the `LINK`
  environment variable.
- A stack overflow in a Windows executable is named on standard error, `loke: stack overflow: the
  thread used its whole stack of 1024 KiB`, and so in the report of a test that has one ([Stack
  size](docs/compiler-guide.md#stack-size)). It used to end the program with the status `0xC00000FD`
  alone, which it still has.
- A report about a value that an `Option` or a `Result` would hold, or about one of those where what
  it holds is wanted, says how to write it, `.some(value)` or `or_else`. A member another language
  gives a container, such as `push`, `size`, `put`, or `contains`, is reported with Loke's own.
- More errors say what to write instead: `x := 6;` for a declared `x`, `total = 1;` for one that is
  not, a condition that is a number or a pointer, a conversion between numbers or from or to text,
  an assignment to a value parameter, `'ab'`, `0..10`, `[1, 2, 3]`, `{"a": 1}`, `Red` for
  `Color.Red`, `name` for `self.name`, `text.to_upper()` for `strings.to_upper(text)`, `fmt.printf`,
  and a member of an `Option` that it has not.
- A local that has no value yet is reported at its first use and not at every one, and a `switch`
  with a case that names nothing is not also said to leave a value out.
- A name that means nothing is reported with a guess at what was meant: the declared name, field,
  member, variant, or parameter spelled nearly alike (``did you mean `count`?``); the bundled
  package that is not imported (`import "core:encoding/json";`), that declares the name
  (`core:slice` for `sort`), or that a missing import path nearly names; or what Loke writes for
  another language's word, such as `let`, `null`, `float`, or `len(x)`. A statement or declaration
  of another language, such as `while (x) { }`, `var x = 1;`, `x++;`, `a ? b : c`, or `fn f() { }`,
  is one error that says what Loke writes rather than several about its parts.
- The parameters of a container's operations have names, so `xs.insert(index = 0, elem = v)` and
  `m.try_insert(key = "a", elem = 1)` compile ([Dynamic array container
  operations](docs/design.md#dynamic-array-container-operations), [Map container
  operations](docs/design.md#map-container-operations)). Compile-time evaluation runs them in
  written order, as it did not for a named `key`.
- A constant may hold a procedure, so `TABLE : [2]Op : {add, twice};` and a file-scope
  `operation: Op = add;` compile, and a procedure's name is a generic value argument, as in
  `call(add, 1)` for `$F: Op` ([Materialization](docs/design.md#materialization), [Generic argument
  identity](docs/design.md#generic-argument-identity)).
- `make`, `try_make`, `try_clone`, `mem.default_allocator()`, and a container's operation called
  through a procedure value run during [compile-time
  evaluation](docs/design.md#compile-time-procedure-evaluation).
- `core:image/png` reads every still PNG into the image types of `core:image`, and writes
  them as compressed PNG files ([`core:image/png`](docs/standard-library.md#coreimagepng),
  [`core:image`](docs/standard-library.md#coreimage)).
- `core:compress/zlib` and `core:compress/deflate` compress a buffer at one of three levels and
  decompress one under a required limit, into a new array or onto the end of one
  ([`core:compress/deflate`](docs/standard-library.md#corecompressdeflate),
  [`core:compress/zlib`](docs/standard-library.md#corecompresszlib)).
- `checksum.Adler32`, the checksum of a zlib stream, used as `checksum.Crc32` is
  ([`core:checksum`](docs/standard-library.md#corechecksum)).
- `fmt.spell_f64`, `spell_f32`, and `spell_f16` write a float's shortest text into a fixed buffer.
  They are Loke code, so a constant can hold the text
  ([`core:fmt`](docs/standard-library.md#corefmt)).
- The tested value of a declared `in` takes its type from the operator's parameter
  ([Operator declarations](docs/design.md#operator-declarations)), as a map's key and a range's
  element already did: with `walls` a `container.Bit_Set(Direction)`, `.North in walls` was
  `L0385` and needed `Direction.North`. The container alone selects the operator.
- `io.read_to_end_into(reader, inout collected, limit)` appends the rest of a stream to a caller's
  array, reading straight into the capacity it has
  ([Shared I/O contract](docs/standard-library.md#shared-io-contract)). `limit` bounds the bytes
  added, and a failure leaves the array as it was.
- `path.is_separator(value: u8)` answers whether a byte separates path components: `\` and `/`
  on Windows, `/` on Linux ([`core:path`](docs/standard-library.md#corepath)).
- `fmt.element_to(w, options, &value)` prints one value as an array prints an element, a string
  or rune quoted, for a `format` method that writes its elements itself
  ([Printed forms](docs/standard-library.md#printed-forms)).
- `Index_Set(N)` declares `|=`, `&=`, `&~=`, and `~=`, which write the left set in place
  ([index sets](docs/standard-library.md#corecontainer-index-sets)): `a |= b` on 65,536 bits
  takes 0.32 us at `-opt=speed`, from 0.98 us for `a = a | b`.
- `path.is_extended(path)` answers whether a path is a Windows extended-length one, which starts
  with `\\?\` exactly and which `clean` returns unchanged; it is always false on Linux
  ([`core:path`](docs/standard-library.md#corepath)).
- `Date.components()` gives a date's year, month, and day from one conversion, the inverse of
  `Date.from_components` ([The calendar](docs/standard-library.md#the-calendar)).
- `math.is_normal` and `math.is_normal_f32` answer whether a float is finite, not zero, and not
  subnormal ([`core:math`](docs/standard-library.md#coremath)).
- `Bit_Set` has `member in set`, as the index sets do, and `Small_Array` has
  `iter_mut_reverse()`, as `Deque` does
  ([`core:container`](docs/standard-library.md#corecontainer)). The left operand of `in` names
  its type, `Direction.North in walls`, or is a variable: `.North in walls` is `L0385`.
- The language server offers quick fixes ([Language server](docs/compiler-guide.md#language-server)): the
  edit that an error's message describes, such as an import, the name a misspelled one is near to, a
  conversion, `inout`, a switch's missing cases, or `@(public)` on a declaration in another package.
- The language server describes what no Loke source declares: a hover over `assert`, `box`, or `make` and
  over `text.copy()` or `value.as(.some)` shows how it is called, and signature help follows the arguments of a
  built-in. A built-in named through its package, as `unsafe.raw_data` and `math.wrap`, has a hover, a
  definition, and references, and so has `xs.indexed()` in the header of a `foreach`.
- The language server takes `roots` in its `initializationOptions`, inputs it keeps checked whether or
  not a file of theirs is open ([Language server](docs/compiler-guide.md#language-server)), so that
  references into a library find the uses in every program of a project. It also answers
  `workspace/symbol`.
- The language server answers the call hierarchy requests, listing who calls a procedure and what it
  calls, and go to implementation, listing the types programs use as an interface
  ([Language server](docs/compiler-guide.md#language-server)).
- The language server takes `notesInMessages`, which puts a diagnostic's notes in its message for a
  client that drops them otherwise, as Claude Code does
  ([Language server](docs/compiler-guide.md#language-server)).
- `s += t` joins a `string` with text in place of `s = s + t`
  ([Compound binary operator and assign](docs/design.md#compound-binary-operator-and-assign)), with
  its destination evaluated once, and `v += t` does for a whole local `string_view`. Both were `L0318`.
- Under `-g`, a debugger shows a `Box(T)` as a pointer to its allocation, whose `value` is the
  payload, so a list linked by boxes can be followed, and a `Simd(T, N)` as the array of its lanes.
  Both were blocks of bytes.
- `core:container` has `Set(T)`, a hash set of anything a map takes as a key: `insert` and `remove`
  say whether they changed it, `in` tests, and `insert_all`, `retain_all`, `remove_all`, and
  `toggle_all` are the set algebra, in place ([Sets](docs/standard-library.md#sets)).
- `core:container` has `Ordered_Map(K, V)` and `Ordered_Set(T)`, which keep their keys in order:
  `first`, `last`, `at_or_after` and its three relatives, `range`, `pop_first`, and iteration from
  either end, beside the operations of a `map` and a `Set`. `Ordered_Map_By` and `Ordered_Set_By`
  take a comparator ([Ordered maps and sets](docs/standard-library.md#ordered-maps-and-sets)).
- `core:container` has `Slot_Map(T)`, whose `insert` returns a `Handle(T)` that names the value
  until it is removed and then nothing, for graphs and tables of entities whose parts refer to
  each other ([Slot maps](docs/standard-library.md#slot-maps)). `examples/entities.loke` uses it.
- `examples/interpreter.loke` and `examples/zip_archive.loke`: a small language with closures, and a ZIP
  archive whose headers are read and written by reflection.
- `fmt.concat(allocator, ..)` gives its arguments as one string with nothing between them, as
  `fmt.concat_to` writes them: `fmt.concat(allocator, "track", 7, ".wav")` is `track7.wav`, where
  `fmt.to_string` separates them by a space.
- `strings.cut_prefix` and `strings.cut_suffix` give what follows a prefix or comes before a suffix, or
  `.none`.
- `strings.join` also takes a slice of `string`, so a `[dynamic]string` that a program collected can be
  joined as it is. It took only `[]string_view`.
- `slice.copy(destination, source)` assigns a copy of each element of one slice to another of the same
  length.
- A variant with a payload takes its union from the other side of a comparison, as a bare `.name` did:
  `found == .some(3)` and `.some(3) != found` ([Comparison
  operators](docs/design.md#comparison-operators)). It was `L0385`, and asked for
  `Option(int).some(3)`.

### Changed

- Two builds of one program give the same executable, byte for byte, on Windows as on Linux ([Reproducible
  builds](docs/compiler-guide.md#reproducible-builds)). The linker wrote the time into it.
- The numbers in the LLVM type names of `-emit-ll` count from zero in the order the module uses the types, so
  they say nothing of the compiler, and a module defines only the types it uses.
- Checking a program with a large recursive type takes about a tenth less time.
- Error messages say more about the most common mistakes, many with a quick fix:
  - A missing `;` or `,` is reported at the end of the line that lacks it, not at the start of the next,
    and an unclosed `{`, `(`, or `[` at the end of a file is pointed out, by indentation where that tells which.
  - Characters, numbers, escapes, strings, and comments written as in other languages, or pasted from a
    page, are one error each that says what Loke writes: `# text`, curly quotes, `0XFF`, `10u8`, `1'000`,
    `.5`, `"\033"`, `"""`. So are signatures, types, loops, `switch` arms, imports, and attributes, and a
    misspelled attribute suggests the nearest one.
  - Mixed number types, a procedure named but not called, a value where a `dyn` view, a `Box`, or a
    `string` is wanted, and a slice given to a variadic parameter show the form to write.
  - Selecting a type's member from a value, a field from a type, a free procedure as a method, or a
    private method of another package says so, instead of that there is no such member.
  - A method whose signature is not the one an interface asks for is shown beside it, and an operator a
    type lacks shows how to declare it.
  - A loop over a number or a pointer, a `switch` without `case:`, an assignment to a constant, a wrong
    `main`, and an import that names a source file say what was probably meant. A failed `static_assert`
    shows what its sides are.
  - Using a moved, dropped, or never-assigned variable says where its value went, or where it was declared
    without one, and is reported once per move. Moving, dropping, or copying what the procedure does not
    own as a whole variable names the form that works there: `move(x)`, `exchange(inout x.field, {})`,
    `xs.remove(i)`, or a `move` parameter.
  - A borrow error says when a `foreach` is still running over the value, when the borrow was taken on an
    earlier step of a loop, and how to declare a parameter whose view is returned.
  - `lokec` suggests the option an unknown one was meant as, and explains a command such as `build` or
    `run`, a missing input, and a missing output directory.
- An option `lokec` does not know, or one given a value it does not take, is one error and a line that
  names `-help`. The whole list of options followed it, and put the error out of sight.
- The language server answers sooner after an edit to a large program. On 130,000 lines, a hover after an
  edit to the program's last package takes 1.2 seconds instead of 4.4, and one in a program of 30 packages
  0.5 instead of 0.9. A program that imports `core:time` reuses the packages before an edit again,
  which an import inside the library's `when (LOKE_OS == ...)` prevented; a large one reuses them at all, for up
  to 1 GiB of memory; and an edit that arrives during a check starts the next one at once.
- More of what other languages write is one error that says what Loke writes, and is read as what it
  means, so that no errors follow from it: `let mut x = 1;`, `for x in xs`, `for (k, v in map)`, an `if`
  without its parentheses or a body without its braces, `impl Shape for Circle`, `struct<T>`,
  `proc<T>(...)`, `pub f :: proc()`, `T{x: 1}`, a field's default value, a method in a `struct`, `x ^ 2`,
  `new T(...)`, `T?`, `assert!(...)`, `++x`, `break` in a `switch`, and `or_else { ... }` with statements.
- An error about a pointer given for a value, or a value for a pointer, says which sign to write or
  drop, and one about a member no package or type has names those that share a word with it, another
  bundled package that has it, and the `api.loki` that lists them. An import of a package beside the
  program's names its path.
- `value, err := f();` where `f` returns an `Option` or a `Result` says how such a value is taken apart, and
  `dyn Missing` names a type that is unknown. An unknown name in a statement or in `a, b := f();` no longer
  adds that the statement has no effect or that two names have one initializer.
- "`f` does not apply" counts a method's arguments as the call writes them, without the receiver.
- The errors of [`core:encoding/json`](docs/standard-library.md#documents-and-values) print as a line
  to show: `Unexpected_End at offset 5`, and `Wrong_Kind at offset 0 (expected Array, found Object)`,
  where they printed as their fields.
- Comparing a union that is not comparable with a variant that carries nothing, as `items == .none`
  with an `Option([dynamic]int)`, names the two ways to ask which variant it holds: `if (case .none =
  items)`, and `items.as(.none) != .none` where a `bool` is needed. A case that binds a payload to
  `type`, as `.some(type)`, is told that this is a keyword, and not that a case cannot test its payload.
- Large locals and temporaries, those over 128 bytes, share their place in the frame at
  `-opt=minimal` and above where their blocks or statements never run at once. With the changes
  below, a game's largest frame went from 654 KB to 317.
- `x := f();` with a large result, and `x := T{...}`, copy nothing and take the stack of one `T`
  rather than two. `or_return`, `or_else`, an assignment, and a `switch` over a temporary each make
  a copy fewer of a large value.
- The clone members of a large type hold at most one copy of it on the stack, where they held three.
- `box(T{})` of a large `T` takes no stack for the literal, also where `T` owns something, such as a
  `[dynamic]int`, nor does one whose elements only read and compute.
- Each test runs in a frame of its own, where a test build could hold the locals of every test on the
  stack while each ran.
- A declaration whose type did not parse still declares its names, and a record or union with a field
  or variant that did not parse is not said to lack one, so neither adds an error at each use.
- The index of an element read through a mutable pointer or view may write through it also where the
  element is not copyable and is passed to a call
  ([Evaluation order](docs/design.md#evaluation-order)): `one(values[bump(values)])` was `L0641`,
  while `&values[bump(values)]` and a field of the element were accepted.
- A borrow of a `foreach (&mut x in xs)` element that outlasts its step is reported as one of a loop
  element, which ends with the step ([By-reference
  iteration](docs/design.md#by-reference-iteration)), where the message called `x` a local.
- A read-only view copied out of a place, through a pointer to the place or as what a call given the
  place returns, no longer keeps the place borrowed ([Weakening and
  reborrows](docs/design.md#weakening-and-reborrows)). `p := rest(inout h^.it); h^.it.at = 0;` with
  `p` used later was `L0641` where `rest` returns `it.v`, while a method doing the same was accepted.
- A helper may swap two borrow variables ([Retaining a borrow](docs/design.md#retaining-a-borrow)).
  After `swap(inout a, inout b)` with two `@(escape=stored)` `inout []int` parameters, the call was
  held to leave a borrow of `b` in `a`, which a `[]int` cannot hold, and reading either was `L0511`.
- An `inout` argument reached through a pointer or slice lends its own place, as `&mut p^.a` does
  ([Places and overlap](docs/design.md#places-and-overlap)). `swap(inout p^.a, inout p^.b)` was
  `L0641`, because each argument lent all that `p` points at.
- A borrow conflict over a [union argument expansion](docs/design.md#union-argument-expansion) is one
  error that names the union, not up to three with one naming `dispatch$payload`.
- A borrow conflict with what a parameter's default does is reported at each call that leaves the
  argument out, with a note at the default. It was reported at the default, once for all the calls
  of a procedure.
- Checking borrows is faster in a procedure with many of them: `bench/json.loke` checks in 0.3
  seconds rather than 0.7, and a call lending 2000 mutable borrows in 0.9 rather than 11.
- Checking a program whose procedures pass its whole state on, as a game's tests that each run its
  frame do, is faster: one such package checks in 9 seconds rather than 33, and the game itself, with
  its LLVM IR written, takes 12 rather than 23. The errors and the generated code are the same.
- Checking a program uses several processors. A game of 130,000 lines, with its LLVM IR written,
  takes 6.9 seconds rather than 9.8, for 8% more processor time, and `examples/corpus_runner.loke`
  0.20 rather than 0.23. The errors do not depend on the number of processors. The language server
  reports on a change to the game in 6.6 seconds rather than 9.7.
- Building a large program takes a fifth less memory: 1.8 GB rather than 2.4 for that game.
- Checking procedures that call each other and build a recursive type, as a parser's do, is faster: a
  parser of 2300 lines checks in 0.7 seconds rather than 1.3. So is a procedure that leaves owners at
  thousands of places in one parameter: 6000 take 0.4 seconds rather than 2.
- Checking procedures that call each other and share one large record, as a compiler's do, is faster,
  and so is calling one of a type's thousands of methods: a package of 45,000 lines with 2,800 methods
  of one record checks in 2.1 seconds rather than 3.2. The errors and the generated code are the same.
- Checking a long procedure is faster, most of all a generated one. 6000 calls that change one local
  take 0.5 seconds rather than 147, 60 exits with a `defer fmt.println` pending before each 0.7
  rather than 12, 1000 managed locals with a `break` after each 0.7 rather than 14, and 4000 borrows
  in a loop of what a pointer lends 0.5 rather than 9. The errors and the generated code are the
  same.
- `int count = 1;`, `proc(int count)`, and `struct { int count; }` are one error, "a name comes
  before its type: `count: int`", and declare what they mean, so that uses of the name add none.
  Where a `;` is missing and more follows on the line, the rest of the line is read as nothing.
- A statement before the first `case` of a `switch` is one error, and the arms after it are still
  read. A `switch` with an arm that did not parse is no longer also said to leave a value out.
- A name that only an import could bind is reported at its first use in a file, not at every one.
- A compile-time evaluation that fails deep in a recursion names its innermost calls and the
  outermost, and counts the rest, rather than listing up to 256.
- A name used as a type that is declared as something else is reported as what it is, "`SIZE` is a
  constant, not a type", rather than as unknown, and a type whose own declaration was rejected is no
  longer reported as unknown by each use of its name.
- A default that moves or drops a parameter to its left is reported where it is declared, called or
  not, and a call no longer says to move the owner "out of the aggregate" ([Default
  values](docs/design.md#default-values)).
- An error that names two types which print alike says where each is declared.
- An import that fails is reported once, without an error for each use of its name, and an unknown name
  that is the name of a package imported as `import "my-ext";` is told to write an alias
  ([Import statement](docs/design.md#import-statement)).
- The messages about `spawn` say what to write instead: `spawn _ = f();`, a required result, a
  union argument expansion, which [Spawn statements](docs/design.md#spawn-statements) now names as not
  spawned, and a parameter as a result's destination, which was reported twice.
- A slice bound may be a rune, as an index may: `table[r:]` with `r` a `rune` compiles
  ([Slices](docs/design.md#slices)).
- The messages about indexing say more: a dynamic array, a map, and a vector take one index, a sequence
  behind a pointer is reached with `p^[...]`, and an overload of `operator([])` that takes the index but
  is for the other position is named.
- A program may hold 65536 generic instances, not 4096, before `L0436`. The total counts the whole
  program, where each element type of an array, slice, or map costs several. Instantiation nested
  more than 64 deep is refused as before.
- Printing a float runs no C library code and cannot panic, and prints the same text as before.
  400,000 floats print in 30 ms instead of 2063 (`bench/floats.loke`), and an executable is 5 KB
  smaller, or 50 KB if it prints floats. A program that imports `core:fmt` takes about 7 ms more to
  check, and one that prints floats about 70 ms more to build with `-opt=speed`.
  `strconv.parse_f64` takes about 6 ns more a number.
- `String_Builder.view` takes constant time
  ([`String_Builder`](docs/standard-library.md#string_builder)). It read the whole text again to
  validate it, on every call, and so did `finish`, `copy_string`, and their `try_` forms, and with
  them `strings.join`, `repeat`, `replace`, `to_upper`, and `to_lower`.
- `make([dynamic]T, 0, -1)` panics with "a container's capacity cannot be negative", as do
  `Deque.init(-1)` and `Priority_Queue.init(-1)`, where it said that the length exceeded the
  capacity.
- A `move` parameter over 128 bytes is bound to the storage its caller hands over, as a value
  parameter of that size already was, rather than copied into the callee's frame, which is a
  copy smaller for it. Moving a 4,824-byte record down 20 levels of recursion 100,000 times
  takes 0.35 s at `-opt=speed`, from 0.79 s.
- A `bool` in a record, an array, or a variable is held as a byte the optimizer can follow, where
  it was a one-bit value LLVM would not carry through a copy of the record around it. With
  `Flags :: struct { count: int, on: bool, off: bool }`, a call that builds one with `off` false
  and a callee that branches on `off` now fold to the branch taken at `-opt=speed`, as they did
  for an integer field. Nothing changes in size, layout, or what foreign code sees.
- [`io.write_formatted` and `io.write_formatted_line`](docs/standard-library.md#formatting-bridge)
  gather their text and write it when formatting is done, where each piece `fmt` produced, one
  for every argument and separator, was a write on the stream of its own. A line of up to 512
  bytes is one write, the newline included: 20,000 lines of four values to an `fs.File` take
  86 ms, from 660 ms. A call that fails has written a leading part of its text, possibly none of
  it: one that does not fit an `io.Slice_Writer` leaves that sink as it was.
- Reading a [`core:encoding/json`](docs/standard-library.md#documents-and-values) string that
  had an escape, or a key that had one, takes constant time, where it validated all the decoded
  text of the document. A `foreach` over a document's strings and `json.stringify`
  were quadratic in the number of escaped strings: 20,000 objects with three each take 0.07 s
  to parse, read, and write, from 9 s.
- A [`core:math/dense`](docs/standard-library.md#coremathdense) product of `f32` or `f64`
  matrices no longer clears 80 KB of working storage before it starts, which took 1.4 us
  whatever the size: a 2 x 2 `multiply_into` takes 14 ns, from 1,418 ns, and a 16 x 16 one
  687 ns, from 2,061 ns. Results are bit for bit the same. Cholesky factorization sheds the
  same cost for an 8 KB block.

- [`fs.read_bytes` and `read_text`](docs/standard-library.md#whole-file-convenience) size their
  result from the file, where they read 4 KiB at a time and copied every byte twice: 128 MiB
  takes 46 to 61 ms, from 166 to 190 ms, and a file over the limit is refused unread. A file under
  4 KiB costs one more system call. `io.read_to_end` reads a large input in growing windows: a
  64 MiB file takes 55 ms, from 105 ms. `fs.read_directory` on Windows no longer asks for 8.3
  names: 19,120 entries take 19 ms, from 38 ms.
- The standard logger of [`core:log`](docs/standard-library.md#corelog) hands a line of up to 512
  bytes, the newline included, to the error stream in one write, where the level, the message,
  and the newline were three: another writer to the stream no longer lands inside such a line,
  and 50,000 records of 43 bytes take 0.17 s at `-opt=speed`, from 0.47 s. A longer line is
  still three writes.
- `strings.trim` reads only the ends it trims, where it searched the cutset for every rune of the
  text: trimming a 1.3 MB text twenty times takes under a microsecond at `-opt=speed`, from over
  100 ms. `strings.index`, and `count`, `replace`, `cut`, `split`, and `contains` through it,
  compare the needle only where its first byte occurs: twenty counts of `", "` in 1.24 MB take
  3.5 ms, from 20 ms.
- `strconv.parse_f64` takes 173 ns at the default optimization level, from about 260 ns;
  `-opt=speed` is unchanged. `core:strconv` imports `core:math` in place of `core:unsafe`.
- `random.fill` stores a draw for each eight bytes, where it stored a byte for each step: filling
  16 MiB from a `Xoshiro256` takes 2.8 ms at `-opt=speed`, from 7.1 ms, with the same bytes
  ([Reproducibility](docs/standard-library.md#reproducibility)).
- `random.choose`, `slice.min`, and `slice.max` no longer put the copy-cost warning `L0507` in
  the build of a caller whose element type has a copy hook; the one copy they return is
  unchanged.
- [`core:math/geometry`](docs/standard-library.md#coremathgeometry) polygon tests take an exact
  side only where one is needed: `winding_number` takes 1.9 ns an edge, from 7.2, `is_convex`
  5.1 ns a vertex, from 12.9, and `is_simple` 2.5 ns a pair of edges, from 24.3. `intersects` of
  two segments rejects on their bounds first: 3.3 to 5.8 ns for random pairs, from 11.4 to 16.8,
  and 9.3 from 7.2 for a pair that crosses. Results for finite coordinates are the same. A NaN or
  an infinite coordinate, whose sides mean nothing, may answer differently, and two segments of
  integers whose bounds are apart no longer panic for a determinant that would overflow.
- The exact paths of the geometry predicates no longer clear their working storage: a degenerate
  `insphere` takes 1.8 us, from 3.9, and `incircle` 0.67, from 0.80. `insphere`'s exact path
  uses about 100 KB of stack, from 120 KB. A sphere or circle `cast` takes 16.8 ns for `f32`,
  from 18.3.
- A `linalg` vector or matrix of integers, and a `math.Complex` or `math.Quaternion` of them, keys
  a map: `map[linalg.Vector2(int)]int` was `L0586`, as was a map keyed by a record holding one,
  such as `geometry.Aabb2(int)`. One of floats is still not a key, as a float is not.
- `Matrix.solve`, `inverse`, and `determinant` above 4 x 4 divide for each elimination factor
  once, where `solve` did twice. At `-opt=speed` a 4 x 4 `f64` `inverse` takes 76 ns, from 92 ns,
  and a 5 x 5 `determinant` 26 ns, from 57 ns. Results are bit for bit the same.
- `thread.Channel` wraps its slot index with a comparison, not a division: an uncontended send
  plus receive takes 38 ns at `-opt=speed`, from 46 ns. On Linux, a wake of a channel, monitor,
  or pool condition that no thread sleeps on makes no system call, where each send, receive,
  pool submit, and changed monitor guard made one.
- `json.Writer` carries its `io.Writer(W)` bound on the struct
  ([Writing](docs/standard-library.md#writing)), so `json.Writer(X)` over a type that is not a
  writer is `L0444` where it is named, where it could be named and never used.
- The interface files of `core:os` and `core:fs` declare the process-state procedures and
  `fs.Directory_Reader` once, with one doc comment each, where each had a copy for either
  platform inside a `when`. `thread.spawn` has a doc comment, and
  `simd.reduce_add`'s says that a sum or product of any integer lanes panics on overflow, not of
  signed ones alone.
- Formatting a `Deque` asks `fmt` for each element as an array would, so one of 1,000 integers
  takes 60 us at `-opt=speed`, from 48 us.
- A [`core:math/dense`](docs/standard-library.md#coremathdense) product of `f32` or `f64` into
  fewer than 4 columns, a matrix times a vector among them, goes down the matrix's columns:
  `A x` at 2048 takes 3.0 ms, from 10.8 ms. `fill`, `copy_from`, `scale_by`, `add_scaled`, `add`,
  `subtract`, and `scale` follow row-major storage: on a 4096 x 4096 row-major view `fill` takes
  13 ms, from 189 ms, and `add_into` 29 ms, from 498 ms.
- A `core:math/dense` triangular solve against a large transposed or adjoint triangle reads along
  its rows: one right-hand side at 4096 takes 10.5 ms, from 84 ms, and `Cholesky.solve_into` at
  2048 3.4 ms, from 9.9 ms. `Lu.solve_into` of four or more right-hand sides, and `inverse`, are
  blocked for `f32` and `f64` above 128 columns: `inverse` at 1024 takes 241 ms, from 488 ms.
  `symmetric_eigen` at 768 takes 425 ms, from 515 ms. Results are bit for bit the same.
- [`core:math/repro`](docs/standard-library.md#coremathrepro)'s `sin`, `cos`, and `tan` of an
  argument at or above 2^20 pi/2 take 59, 59, and 69 ns, from 135, 135, and 148, and `sin_f32`
  and `tan_f32` 79 and 92, from 182 and 204: the reduction read its fixed-point fraction one bit
  at a time. `tan` takes 44 ns, from 49, and 30, from 38.5, inside [-pi/4, pi/4]; `pow` with a
  positive base 47, from 51, and `pow_f32` 35.5, from 38.5. Every result is the same.
- [`core:math/repro`](docs/standard-library.md#coremathrepro)'s `sin`, `cos`, and `tan` over
  [-10, 10] take 37.0, 37.5, and 42.2 ns, from 38.9, 39.4, and 45.0; `hypot` takes 13.5 ns, from
  14.5, and `hypot_f32` 10.3, from 12.7. No result changes.
- `path.join` and `path.clean` reserve their scratch at its final size instead of growing it: a
  seven-part join takes about 40% of the time it did, and cleaning a 113-byte path about 45%.
  `strings.join` reserves its result too: joining 24 parts takes about half the time.
  `utf16.decode` reserves from the unit count, which about halves the time to decode a short
  path, and `utf16.encode` finds an interior U+0000 before it allocates.
- `strings.String_Builder` is one `Allocator` smaller: `finish` takes the allocator from its
  buffer. `strings.prefix_runes` given a negative limit panics with
  `prefix_runes limit is negative`, where it was an assertion with another message
  ([Boundaries](docs/standard-library.md#boundaries)).
- `random.Weighted` keeps its table as one array of columns: `pick` is about a quarter faster on
  a million weights or more at `-opt=speed`, and no value a seeded generator gives changes
  ([Reproducibility](docs/standard-library.md#reproducibility)).
- An index set's range, capacity, and buffer-length checks are panics rather than assertions, so
  no build removes them ([index sets](docs/standard-library.md#corecontainer-index-sets)). Their
  messages changed: `Index set index is out of range`, from
  `container: index set index out of range`. `len`, `is_empty`, `is_subset_of`, `intersects`,
  `insert_all` and its relatives, and `Index_View`'s `==` mask only a partial final word: the
  four in-place combinations over a 4,194,304-bit set take about a third of the time at
  `-opt=speed`.
- `Small_Array.try_append(x)` of one borrowed value copies it once, not twice, and no longer puts
  `L0507` in its caller's build. An out-of-range `Small_Array` slice panics with
  `slice bounds out of range`, and `Deque.init` given a negative capacity with `make`'s message.
  `Priority_Queue.retain` drops the elements it rejects in another order, which was and is
  unspecified.
- The first stage of the [`core:math/geometry`](docs/standard-library.md#coremathgeometry)
  predicates and `is_convex` are faster, with the same results: `orient2d` takes 2.5 ns, from
  2.8, `orient3d` 5.6, from 6.0, `incircle` 5.9, from 6.3, `insphere` 16.7, from 17.2, and
  `is_convex` 3.3 ns a vertex, from 5.1.
- In [`core:math/dense`](docs/standard-library.md#coremathdense), `norm_infinity`, and
  `norm_one` of a row-major view, no longer walk across the storage: 13 ms at 4096 x 4096, from
  182 ms. `dot`, `equal`, `approx_equal`, and `norm_frobenius` read without a check for each
  element: `dot` at 4096 x 4096 takes 18 ms, from 107 ms. `svd` applies its row reflectors down
  the storage's columns: 948 ms at 1024 x 512, from 1,083 ms. `Lu.inverse` at 1024 takes 327 ms,
  from 427 ms, and `zeros` at 4096 x 4096 20 ms, from 45 ms. No result changes a bit. A shape
  mismatch in `scale_into` panics naming `dense.scale_into`.
- `thread.Ring(T).init` given the largest `int` reports the integer overflow of its spare slot,
  not "capacity is too large".
- More of the standard library's contracts are doc comments, which the interface files and
  hover show: `process.spawn` and `run`; the atomic operations of `core:sync`, with the orderings
  each accepts; the reductions of `core:simd`; `math.wrapping_add`, `wrapping_sub`,
  `wrapping_mul`, and `checked_sub`; eight procedures of `core:slice`; the searches, the trims,
  and the builder's append family of `core:strings`; the printers of `core:fmt`; `Crc32`,
  `Crc32c`, `Crc64`, and the catalogue constants of `core:checksum`; `cstrings.C_String` and
  `from_string`; `binary.Code`; `json.Value.to_u64` and `to_f64`; and the default allocator of
  `unsafe.new` and `free`. The interface files of `core:time` and `core:strings` open with the
  package's overview.
- The [program rule](docs/standard-library.md#coreprocess) of `core:process` says what the code
  does with quotes on Windows: every `"` at either end of a `PATH` entry is removed, after the
  list is split at `;`.
- The language server answers requests and reports type errors before the whole-program analysis, which
  it runs afterwards and whose borrow errors follow. An edit to a program of 130,000 lines is answered
  in 3 to 5 seconds instead of 13. A hover shows the `// inferred:` lines once that analysis has ended.
  Opening or closing a file whose text the server has already checked checks nothing again. A borrow
  error stays shown through an edit until the analysis has looked again.
- The language server answers other requests while it makes the interface file `loke.documentation`
  asks for, and for a program no longer checks it a second time first. It answered nothing for 14
  seconds in a program of 130,000 lines. It also stops analyzing a program once its last document
  is closed.
- `-dump-ast` writes a `switch` as `(switch ...)`, without the word `value`, which every one had.
- Exits from one procedure or loop share the code that cleans up what they all owe, so a procedure
  with many managed locals and an exit after each compiles far faster: with 500 of them, 7 seconds
  rather than 426 at `-opt=speed`, and an executable a fourteenth of the size.
- Programs whose records and unions own several things build faster, at every `-opt` level, and are
  smaller. A type's drop is written once rather than at every exit and again for a panic. The tests
  of one package of a large game, which were half cleanup, take Clang a third of the processor time
  and are a quarter of the size, and the game itself is a quarter smaller. Dropping a container of
  strings, or of anything without a `drop` hook, registers nothing for a panic.
- An optimized build that links the runtime as bitcode writes its machine code in eight parts at once,
  which shortens the link of a large program by a third or more.
- Errors say what the likely intent is written as:
  - `or_return` between a failure that carries an error and one that carries nothing (`L0429`) names
    both, and how the error is discarded or supplied. It spoke of a payload `()`.
  - `key not in m` is one `L0256`, which gives `!(key in m)`.
  - A case that tests a payload, as `case .some(.Put):`, is told to bind it and test the name
    (`L0426`).
  - An operator between a constant and a value of another kind names both types, as it does
    between two values: `n + 1` with an `Option(int)`, `"count: " + k`. It then says how the
    held value is taken out, or that `fmt.concat` joins text and values. It spoke of a
    constant that was not representable.
  - `'a'` for a `string`, `"a"` for a `rune`, `Point(1, 2)` for a struct, `if (n)` on an
    `Option`, `p->x`, `p.^`, and a procedure type with no `proc` are each told the spelling.
  - A variable whose initial value was refused is not also reported as unused (`L0698`).
  - `(op = 1, power = 2)` where a value is expected is told to use braces (`L0254`).
  - `x: field.type` names the type to declare first (`L0306`), and a member of an `impl` written
    bare names the type it is reached through (`L0306`, `L0315`).
  - `text.as_bytes()`, `items.indexed().reversed()`, and `%` on `f64` or `f32` point to `bytes()`,
    `reversed().indexed()`, and `core:math`.
- A type mismatch names the value and then where it goes: "cannot pass `f64` as `f32`", "cannot assign
  `string_view` to `string`" (`L0310`).
- An `if` or `for` on a `^T` no longer says to compare it with `nil`, which is no value of it: the note
  says that a `^T` always points at something.
- A refused rename in the language server gives the place that the compiler could not resolve by line
  and column, and the longer form to write where it is a capture's short form ([Language
  server](docs/compiler-guide.md#language-server)).
- `L0726` names the parameter that brought the allocator region an owner sent to another thread is in,
  and says that [`@(concurrent_regions)`](docs/design.md#concurrent_regions) on it answers the error.
  Where the owner holds strings it says to `copy()` them, since a copied string shares its source's
  allocation: `send.send(names_of(files))` was told to build a list with the default allocator that
  was built with it already. `L0758` names the parameter to mark too.
- `L0507` suggests `return box(move(list));` where `return box(list);` clones an owned local that
  nothing uses afterwards ([Copy-cost diagnostics](docs/compiler-guide.md#copy-cost-diagnostics)). It
  does not where a deferred statement reads the local, something may still borrow it, or an allocator of
  the procedure's own may back it, as the `move` is an error there.

### Fixed

- A positional element of a record literal after a key that is no name, as `7` in `Pair{1 = 6, 7}`, is the `L0372`
  that it follows a keyed one. It said that `Pair` has 0 fields (`L0376`).
- The body of a procedure is checked whether or not a type that its signature names has an error of its own. It
  was left out where that signature was the first to ask for the type, so that fixing the type brought up more.
- What is wrong with the type of a parameter that has a default is said once, as the `L0324` of
  `f :: proc(items: [f]int = {1})`. It was said again as another error, an `L0344` or an `L0432`.
- `offset_of([]int, len)` is an `L0363`, that the type has no such field, as it is for a name that means nothing.
  For what a slice, a container, or a `dyn` view is made of it was an `L0472`, that the field is not public.
- `{}` is the zero value of a union whose `@(zero)` variant is larger than a constant may be, as `[1000000]u8`. It
  was an `L0376`, that the union is not made by a literal in braces.
- `type_of(nil)` is an `L0386`, as `size_of(nil)` is, since `nil` has no type of its own. It was accepted, and
  gave a type that is none.
- An argument of another type than its parameter's, which is an `L0310`, no longer has an `L0507` as well that it
  copies the bytes of a value of the parameter's type.
- `_ = move(held);` no longer counts as a statement that may panic once `held` is moved. Where a deferred
  statement around it uses `held`, and nothing else there could panic, it was an `L0500`.
- A declaration of several names with `---`, as `first, second: int = ---;`, is the `L0308` that it has too few
  initialisers. It made the compiler, and the language server, crash.
- What is wrong with a by-reference `foreach` whose binding has no name, as in `foreach (&mut , i in
  values[:].indexed())`, is reported where the name would be. It was at the first line of `base:runtime`.
- A static `foreach` with a binding whose name is missing, as `foreach (, $a in values)`, reports only that
  syntax error. It also reported an `L0454` about a binding without a name, at a place in `base:runtime`.
- A `switch` with a constant as a case whose declaration has an error, as `SHADE: Shade : 1;`, no longer has
  an `L0366` as well that a member is not covered.
- A selector from a package that a syntax error leaves without a name, as `mem. @(public) Layout`, reports
  only that. It was also an `L0335` that the package has no declaration with an empty name.
- `-copy-cost=N` and `-test-jobs=N` refuse a count too large for the compiler to hold. It wrapped, so that
  `-copy-cost=18446744073709551616` warned of every copy. They take decimal digits alone, and no longer `0x200`,
  `+5`, or `_`, which no document mentioned.
- A constant that was refused is not reported again (`L0341`) wherever its value is read, where the condition
  of a `when` at file scope asked for it, where it is named through its package or its type, as `sizes.COUNT`, or
  where a `foreach` that runs at compile time goes over it.
- A program whose file-scope `when`s ask twice for a body that compares a `string` with a `string_view`, both global,
  builds. Its LLVM IR had one where the other belongs.
- A type whose definition asks for a member of its own, as `Buffer :: struct { data: [Buffer.SIZE]u8 }`, may be what the
  condition of a `when` asks for, and its member may read what a branch declares. Either was reported as a name
  that is not declared (`L0315`, `L0408`). A condition also waits for a constant of the package that has the name of the
  member that reads it, as in `impl Buffer { SIZE :: SIZE; }`.
- The condition of a `when` at file scope may run a body where a `case` binds a name that a branch declares, or that
  switches over a union while a branch may declare an `==`. Either was `L0389`.
- A `static_assert` in a procedure that runs at compile time is what it is in any other. It was an `L0341` that it has no
  compile-time meaning.
- A value that a procedure makes at compile time nests at most 2048 deep, as a source does, and one that nests deeper
  is an `L0342`. It made the compiler crash. One whose slices share their elements many times over, as a tree with the
  same branch twice at each of 60 levels, is soon the `L0342` of too much memory, and no longer hangs.
- A constant may name a procedure whose body asks for that constant, as [Constant declarations](docs/design.md#constant-declarations)
  says that they may be in any order. With `later :: down;`, a `down` that calls `later` was `L0344` where it came first, and
  `L0324` where `later` did.
- A foreign file that is named both by a relative and by an absolute path is linked once, as
  [Foreign system](docs/design.md#foreign-system) says. An assembly source named so was assembled twice, and the
  link failed with its names defined twice.
- On Windows, `-runtime=`, `LOKE_CLANG`, and an entry of `PATH` may be a path from the root of the drive, as
  `\tools\clang.exe`. Its first separator was lost.
- On Windows, a build of `C:.` or `C:..` is named after that directory, as one of `.` is, and no longer `..exe`.
- A hook whose procedure has a capture clause, as `hook(drop) proc(self: inout T) capture(n) { }`, is an
  `L0716` at the clause, and no longer the syntax error `a hook needs a procedure body`.
- [`-fmt`](docs/compiler-guide.md#common-options) and `-migrate` leave a source as it was when it cannot be
  written in full, as on a full disk. They had emptied the file by then.
- On Windows, `C:` names the directory that drive is at, as `lokec -fmt C:`, and `\` alone its root. The first
  was read as the root of the drive, and the second refused.
- On Linux, an error in a directory whose name differs only by case from the working directory's is shown with
  its whole path, not as if it were in the working directory.
- A source that is there and cannot be opened, as below a directory that one may not search, is no longer said
  not to exist.
- A negative constant of some 40 digits or more is no longer written with a zero before its digits in an error,
  as `-0999`.
- The error on `key not in table` carries its correction where the key is a variable named `key` too.
- A correction no longer joins what it writes to the word beside it. `return x??0;` became `return xor_else0;`,
  and `return.5;` became `return0.5;`. It writes `return x or_else 0;` and `return 0.5;`.
- A [doc comment](docs/design.md#doc-comments) on a field of a record type that is written in an attribute's value,
  in a `via` expression, or in the signature of a procedure with a capture clause documents that field. It was
  reported as documenting nothing, `L0260`.
- `-fmt` and `-migrate` of a tree without packages report a wrong `-define` or `-collection`, as they do of any
  other input.
- [`-fmt`](docs/compiler-guide.md#common-options) writes `(none: | other: int)` for `(none:|other: int)`. It
  wrote `(none: |other: int)`, which formatting again changed, so that `-fmt-check` refused what `-fmt` had
  written.
- The error on an unknown escape of a character outside ASCII, as in `"\é"`, quotes and underlines the whole
  character, not its first byte.
- A declaration whose value ends its line with a `.`, as in the half-typed `x := r.`, no longer hides the
  statement on the next line, whose names were then unknown.
- Parentheses that reach the limit of 2,048 levels at a type no longer let the next statement be a bare type,
  as `[]int;`, without an error.
- Constant keys of a map are told apart whatever other types the program has ([Minimum provenance
  precision](docs/design.md#minimum-provenance-precision)). A record such as
  `R :: struct { nested: map[int]R, other: map[int]string_view }`, used in an earlier procedure, made a write
  to what `m[1]` borrows an `L0512` where only `m[2]` is read later, for any `m` of type
  `map[int]string_view`.
- The error on a file-scope variable that is given a view of a temporary says that the temporary ends with its
  statement ([Temporaries and procedure boundaries](docs/design.md#temporaries-and-procedure-boundaries)),
  and a later use of the variable is an `L0513` as well. The temporary was said to last until the end of the block.
- A `switch` on a part of a call's result, as `switch (make().form)`, may take a payload apart, as in
  `case .unary(op, operand):`. The compiler wrote LLVM IR that Clang refused.
- A move followed in the same statement by a record literal, `box, mark = move(box), Mark{2, false};`, is
  accepted where a deferred statement reads `box` ([Panics and unwinding](docs/design.md#panics-and-unwinding)).
  The literal was taken for something that may panic, which gave `L0500`.
- An operator on a constant whose own value failed, as in `B :: A + 1;` after `A :: f(0);` divided by zero, adds
  no `L0341` to the error of `A`, also where a procedure run at compile time does it.
- Where several `return`s transfer one local that a deferred statement reads, the `L0500` has the note on each
  ([Returned constructions](docs/design.md#returned-constructions)). All but the last were called a plain move.
- The `:` after a constant's type begins its value where the type ends in a `$` name, as in `x: $T: 1;`
  ([Declarations](docs/grammar.md#declarations)). It was read as an annotation of `$T`; the error is now that
  nothing binds `$T`. `-parse-only` refuses `x :: $T(a);`, as a check already did: only a `case` calls a
  `$` name.
- An attribute on an enum member, `Colour :: enum { Red, @(name="green") Green }`, is one `L0241`. The compiler
  never finished reading it.
- Completion after a `.` that ends its line lists the members where the next line begins a statement: after
  `if (r.` with a `foreach`, an `if`, a `return x;`, or an `all := true;` below it, there were
  none, as that word was read as the member and the statement was lost. `lokec` gives one error there, and reads
  what follows. `mut x := 1;` at the start of a statement is told how a local is declared.
- Rename no longer refuses because the old name is also written where it cannot be meant: a field of an
  anonymous record such as `-> (size: int)`, a union's variant, an interface's slot, a parameter of a procedure
  type, or, for a local or a parameter, anywhere out of its scope.
- The language server shows an error in a body that is checked several times, as a static `foreach` over
  the fields of a record is, once with a note for each time, as `lokec` prints it, and not once for each.
- An alias of a generic record, declared after an `impl` block on another generic's application to it,
  names its type ([Generic types](docs/design.md#generic-types)): with `Row :: Pair(int);` below
  `Row_Slot :: Slot(Row); impl Row_Slot { ... }`, an earlier use of `Slot` made each use of `Row` an
  unknown type, `L0306`, or an internal error, `L0405`.
- An allocator region moved into a call and handed back is no longer taken to back itself
  ([Allocator regions](docs/design.md#allocator-regions-and-region-provenance)): after
  `arena := configured(mem.Arena.init());`, with `configured` taking its arena by `move` and returning
  it, `free_all(arena.allocator())` was `L0537`.
- A method that borrows its receiver can be called on `move(value)`, as it can on any temporary
  ([Receiver forms](docs/design.md#receiver-forms)): `move(list).len()` leaves `list` dead. It
  was `L0392`. A text operation, as in `move(text).bytes()`, reported its own receiver as already moved,
  `L0500`.
- An assignment to several places reached through one pointer or view of a record or a `&mut` capture is
  accepted, as `self.cells[i], self.cells[j] = self.cells[j], self.cells[i];`
  ([Evaluation order](docs/design.md#evaluation-order)), and so is an [`exchange`](docs/design.md#exchange)
  whose replacement reads such a destination, as `exchange(inout count, count + 1)` in a literal that
  captured `&mut count`. Each was `L0641`.
- `exchange` takes, and a mutable loop walks, what a pointer held in a record or a `&mut` capture points at
  ([Exchange](docs/design.md#exchange), [By-reference iteration](docs/design.md#by-reference-iteration)):
  `exchange(inout self.slot^, .none)`, `exchange(inout count, 0)` in the body of a literal that captured
  `&mut count`, and `foreach (&mut n in self.cells^[mut :])`. Each read the pointer a second time, which
  its own borrow forbade, `L0641`.
- A `move` parameter can be assigned what it, or another `move` parameter, held, as in `a = P{a.n,
  a.name};` or `a = move(b);` ([Parameters](docs/design.md#parameters)). It was `L0536`, as for storage
  the caller owns.
- `box(same(math.wrap(u8, n)))`, `size_of(...)` of such a call, and a `foreach` over one compile, where
  `same` is generic and the argument calls a built-in of another package. It was `L0316`, or called a
  procedure of this package that has the built-in's name.
- A program that makes, drops, or moves a container without ever copying one or putting an element in it
  builds ([Lifecycle hooks and resource types](docs/design.md#lifecycle-hooks-and-resource-types)). With
  `Row` holding a `[dynamic]int`, `rows: Option([dynamic]Row) = .none;`, a union with a `map[string]Row`
  payload, or a `Status(E)` whose error holds one was `L0405`, an internal error.
- Storing a mutable pointer or view into itself suspends nothing where its place is reached through a
  pointer or a view ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
  `list^.head = list^.head; bump(list);` was `L0641`, though not with `list` an `inout` parameter.
- What a `self: ^` or `self: inout` slot returns borrows what the `dyn` view it is called on views, and
  not the variable or parameter holding the view ([Borrowed dynamic interface
  values](docs/design.md#borrowed-dynamic-interface-values)). `return source.view();` with a `dyn Source`
  parameter was `L0526`, though not where the slot takes `self`. So was reading through one such
  result while another is in use, as in `a := items.view(); n := items.count(); print(a[0]);` with a `dyn
  mut` view, `L0641`, and so was `a := f(items); b := f(items); print(a[0]);` where `f` is a
  procedure value that returns a read-only view.
- A loop over what a pointer points at, as `foreach (&mut row in rows^)`, lets its body pass the element
  to a call where the element holds a mutable pointer or view ([Weakening and
  reborrows](docs/design.md#weakening-and-reborrows)). `fill(&mut row);` was `L0641` there, though not
  in a loop over a slice or a local.
- On Linux a procedure whose frame is larger than a page touches each page of it as it starts, as it
  did on Windows. Near the end of the stack one with a large local could reach past the page the system
  keeps unmapped below, into memory that belongs to something else, instead of [ending the
  program](docs/design.md#stack_sizen).
- A call that keeps one `@(escape=stored)` pointer in the record another points at no longer
  counts as handing on what the other holds, where the record has two pointer fields ([Weakening
  and reborrows](docs/design.md#weakening-and-reborrows)). Linking `b` to `c` and then `a` to `b` in
  a procedure made each call of it `L0641`.
- An alternative of a union borrows only what was put in it, not what another alternative holds
  ([Values that contain borrows](docs/design.md#values-that-contain-borrows)). An error that is a
  literal, or any that borrows nothing of a local, now leaves a procedure through `or_return` or
  `case .err(error)` also where the success borrows a local. It was `L0526`.
- What a `return` copies out of a field, a parameter, or a payload has storage from the default
  allocator, and so has what a conditional, an `or_else`, or an `or_return` copies out of a place
  ([Region tracking](docs/design.md#region-tracking)). `return page.items`, with `page` built in a
  local arena, was `L0592`, and so was returning the result of a method that returned a field.
- An element, a spread's elements, or a key that a container copies in no longer keeps the allocator
  region its source was in, and neither does a copy stored through a pointer ([Region
  tracking](docs/design.md#region-tracking)). With `row` made in a local arena, `rows.append(row);
  return rows;` was `L0592`. What the copy shares with its source, as a `string`, is still checked.
- `try_append`, `try_insert`, and `try_find_or_insert` take over a temporary or a `move(x)` as the forms
  that panic do, instead of copying it and dropping the original ([Container
  insertion](docs/design.md#container-insertion)). A copy hook that refuses made them fail with room to
  spare.
- A call given a record or a closure that holds a read-only borrow beside a mutable one only reads
  through the read-only one ([Weakening and
  reborrows](docs/design.md#weakening-and-reborrows)). `each(&list^.items, f)`, with `f` a closure
  that captured `&items = list^.items` and `&mut best`, was `L0641`.
- Every procedure of a Windows executable has the unwind table that x64 Windows expects. An
  optimized build left out those of procedures it found could not fail, so a crash dump, a profiler,
  or a foreign exception handler lost the stack at such a frame. Executables grow by under 1%.
- `container.Slot_Map` and `container.Enum_Array` take elements that are, or hold, mutable pointers and
  views ([Slot maps](docs/standard-library.md#slot-maps)). Their own code was refused with `L0641`.
- What a call returns no longer suspends the mutable borrows held beside it where it points at none
  ([Procedure result contracts](docs/design.md#procedure-result-contracts)). With `all` a
  `[]mut ^mut T` out of a call given `&mut d`, both halves of `all.split_at_mut(1)` can be used, and
  `all[0] = value` is a store in `d` and not in what `d`'s elements point at. These were `L0641` and
  `L0646`.
- A record holding mutable pointers may be kept from every step of a loop over a slice, and so may a
  pointer out of it, as a bare pointer could ([Borrowing
  iteration](docs/design.md#borrowing-iteration)). `foreach (h in holders) { out.append(h); }` was
  `L0641`.
- What a `foreach` copies out of an element that an iterator lends or copies holds the element's own
  borrows only, as over a dynamic array ([Values that contain
  borrows](docs/design.md#values-that-contain-borrows)). Over a `container.Deque(string_view)`, a
  `container.Set`, `map.keys()`, or a program's iterator, `return x` or a use of `x` after the
  container had changed was `L0511`, `L0512`, `L0513`, or `L0526`.
- A record of several fields that a `foreach` copies out of a slice a method returned, as
  `foreach (item in self.view()) { out.put(item); }`, no longer borrows `self` ([Values that contain
  borrows](docs/design.md#values-that-contain-borrows)). Returning `out` was `L0526`.
- `value.clone(allocator)` holds what `value` borrows and nothing of the allocator, and writes nothing
  where `value` points, also where `value` is or holds a mutable pointer or view ([Standard
  customization procedures](docs/design.md#standard-customization-procedures)). With `items` a
  `[dynamic]^mut T`, `put(inout items, p.clone(items.allocator()))` was `L0641`, and a clone in a local
  arena `L0536`.
- `exchange` takes a place reached through a pointer that a call returned, as
  `exchange(inout s.at(0)^, 3)`, and evaluates the call once
  ([Exchange](docs/design.md#exchange)). The mutable pointer or view that `exchange` answers, or
  `unsafe.take` reads out, no longer suspends the place it left. These were `L0512` and `L0641`.
- A default that borrows a parameter to its left borrows the task's own copy of that argument in a
  `spawn`, so `spawn s = at(P{3})` with `at :: proc(p: P, q: ^P = &p)` is accepted, in a loop too
  ([Spawn statements](docs/design.md#spawn-statements)). It was `L0513`.
- What a default borrows of a large argument passed by value stays as the call left it. The next such
  call wrote over it, though the borrow was accepted.
- A literal converted to `string`, as in `name := string("none")`, is in no allocator's region
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
  An arena that ended while such a variable was alive was `L0537`, with nothing of the variable's in it.
- What a loop over `copied()` binds borrows nothing of a slice, an array, or a dynamic array it was
  copied out of ([Iteration adapters](docs/design.md#iteration-adapters)), so a copied pointer may
  outlive the array it was in.
- A method that changes its receiver can be called on what an index operator gives, or on a part of
  it: `queue[0].bump()` and `queue[0].items.append(1)` were L0359 where the type also has an
  `operator([])` that returns a value ([Indexing and slicing](docs/design.md#indexing-and-slicing)).
- A container that `make` or `try_make` returns holds no borrow, so one of pointers or views may be
  stored behind a parameter, and so may what is read out of it ([Values that contain
  borrows](docs/design.md#values-that-contain-borrows)). It was `L0647` for "unknown storage".
- A field that a `foreach` over a view takes out of its elements, as `a` in `foreach ((a, _) in
  pairs[:])`, borrows what that field does and not what the fields beside it do
  ([Element bindings](docs/design.md#element-bindings)).
- A type with a part that does not resolve, such as `[]Missing`, adds no errors about `<invalid>`
  where a value, an overload's argument, or a `delegate` meets it. Nor does `.Red` or `{ ... }`
  where a parameter, or what it is compared with, has no type.
- A generic parameter whose type names itself or, in a record, a later parameter
  (`struct($T: T)`) is an error, where an instance made the backend fail ([Generic data
  types](docs/design.md#generic-data-types)).
- A type that contains itself by value no longer crashes the compiler when a constant, a static, or
  compile-time code needs a value of it. The error is reported at the type that is on the cycle, not
  at one that led to it, and says how to hold such a value: `Option(Box(T))`.
- A procedure literal with attributes and no body, `f :: proc() @(cold);`, no longer crashes the
  compiler, and a body with a syntax error is no longer also said to end without returning a value.
- Two `where` bounds that ask for each other crashed the compiler at the second call that needed
  them. Every such call is the cycle error the first was.
- A `}` too many is one error up to the next declaration, rather than one for each statement it
  leaves outside its procedure.
- A syntax error is reported once at a place. A second error at the same character, such as
  "expected a declaration" where "expected `;`" already stands, only described how parsing went on.
  What stands between a header's expression and its missing `)` is skipped, so `if (x <> 1) { }` no
  longer reports the `)` and the body too, and the body of `for (x in xs)` finds `x`.
- Entries of a `struct`, `union`, or `enum` body separated by `;`, or by nothing but a line's end, are
  one error each and are all kept. The body ended at the first, so its `}` and every use of a later
  field were reported too. A member an `enum` declares twice is no longer also missing from each
  `switch`.
- A local or a union variant whose type is rejected is reported once, at its declaration. Each use of
  the local was also "has no value yet", and each use of the variant "has no variant". The variant's
  own report names the unknown type rather than "this union variant payload is not a type".
- A procedure whose body holds a syntax error is no longer run at compile time without the statement
  that did not parse, which reported a second error about what the rest of the body computed.
- A `when` condition waits for a `hook(convert)` that another branch declares where a generic body it
  runs converts to its type parameter, as `T(a)` ([when statement](docs/design.md#when-statement)). It
  was `L0373`.
- What is wrong with an attribute in a generic declaration is reported once, where it is written, whether
  or not anything instantiates it ([Attributes](docs/design.md#attributes)): both visibilities, an
  unknown `@(escape=...)` level, and what one asks of a parameter whose type names no `$` parameter.
- `@(require_results)` applies to a distinct type declared in an `impl` block
  ([`@(require_results)`](docs/design.md#require_results)). It was `L0607`, "a constant declaration". On
  a name for another type it is `L0607` in a generic block too, where it had no effect.
- The attributes in `proc(@(escape=none) self, x: ^int)` are those of `x`, whose type they stand before
  ([Receiver forms](docs/design.md#receiver-forms)). `@(escape)` was asked of `self` too, as `L0648`.
- A default in an operator declaration may select from a `self` written without its type, as in
  `step: int = self.n` ([Default values](docs/design.md#default-values)). It was `L0363`.
- `t[name()] += 3` compiles where `operator([]=)` takes the index as a `move` parameter, as
  `t[name()] = 3` does ([Indexing and slicing](docs/design.md#indexing-and-slicing)). It was `L0392`.
- Whether an interface holds no longer depends on how many others it is composed of, or on which was
  checked first ([Interface bodies](docs/design.md#interface-bodies)). One composing more than 32 levels
  was false. The limit is 64, past which it is `L0436`.
- Applying a type that is not generic, as in `x: Foo();`, says so. It named an unknown type.
- `delegate` takes a comparison its underlying type has by default, as a distinct type, an enum, or a
  record does ([Delegating operators](docs/design.md#delegating-operators)). It was `L0420`.
- A constant zero divisor or a constant negative shift count of a delegated `/`, `%`, `<<`, or `>>` is
  an error, as it is for the underlying type ([Integer operators](docs/design.md#integer-operators)).
  It panicked when it ran.
- A default that borrows a parameter, as `view: []int = r.cells[:]`, borrows this call's argument in a
  loop and in a `spawn` ([Evaluation order](docs/design.md#evaluation-order)). Every turn's borrowed one
  copy of it, which the last turn had written.
- A container's `sort`, `resize`, and other operations work through a slot or a procedure value that is
  their only use, and a container meets a slot whether or not the program looked its operation up first
  ([Interface bodies](docs/design.md#interface-bodies)). A slot was reported missing, or the program
  did not link.
- `sort` and a map's keys in a body that runs for an early `when` find an `operator(<)`, `==`, or `hash`
  declared in a later one ([when statement](docs/design.md#when-statement)).
- A container of move-only elements may have a `via` allocator
  ([Allocators](docs/design.md#allocators)).
- Of several `hook(copy)`s with bounds on a generic record, the one whose bound holds makes the copies
  ([Lifecycle hooks and resource types](docs/design.md#lifecycle-hooks-and-resource-types)). The
  record was move-only where the first one's did not.
- A type that contains itself through many fixed arrays is checked in time that does not double with
  each.
- A warning in a spawned call, or in its procedure, is reported once, and an unknown type in that
  procedure's signature is no longer an internal error.
- What `pop` or `remove` takes from a container in a call's `inout` result, and what a method returns
  out of a record behind a pointer, borrows nothing of the container or record
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). Of two `inout` arguments, only
  the one an `inout` result is in stays borrowed.
- An index or an `in` element that a built-in type does not take finds a user `operator([])`,
  `operator([]=)`, or `operator(in)`, as `a[Dir.north]` or `s[1]` on a `string` ([Operator lookup and
  overload resolution](docs/design.md#operator-lookup-and-overload-resolution)).
- A user indexing operator is found through a pointer, as `p[1, 1]`, and one with a `$` parameter in an
  ordinary `impl` can be called as a method. An index such as `.none` may wait for the others' types
  ([Indexing and slicing](docs/design.md#indexing-and-slicing)). A generic operator is no longer listed
  for a receiver it cannot take.
- `m[key()] = value()` can fill `move` parameters of an `operator([]=)`, with a move-only value too. It
  was `L0392` where the value or the index had to be held.
- A result is dropped when a `defer` or a `hook(drop)` panics as the procedure returns
  ([What the unwind runs](docs/design.md#what-the-unwind-runs-and-what-it-does-not)). It leaked.
- `spawn f(try() or_return)` frees the task's memory when it returns early. It leaked for each one.
- `v := []int{i} if c else []int{i, 2};` in a loop is accepted. It was `L0513`.
- `[]int{1, 2}.len()`, and other methods of a slice literal, compile. The backend failed.
- A slice literal in one arm of a union argument expansion lives as long as the block. A view of it
  could be used after it had ended.
- Several files may import packages as `_`, in one file too, and a package whose directory name is no
  identifier or is a keyword imports without an alias ([Import
  statement](docs/design.md#import-statement)). Two of either were `L0331`.
- A directory reached by its long name and by its 8.3 short name is one package.
- `-copy-cost` counts copies of unions.
- A message writes a variadic procedure type as `proc(..int)`, not `proc([]int)`, and an import cycle
  through a call the compiler adds says so.
- Checking many imports, and deeply nested types, is much faster: 400 packages in one directory took
  14 seconds and take 0.4.
- An `operator(==)` or `hash` declared `proc "c"` compares and hashes array elements, record fields,
  and map keys correctly ([Calling conventions](docs/design.md#calling-conventions)). Equal arrays
  compared unequal, a map held one key twice, or the program crashed.
- A drop hook runs for a literal that a constant expression reads through a conversion, a conditional,
  `.len()`, or another literal, as in `u8(O{4}.id)` ([Temporaries and procedure
  boundaries](docs/design.md#temporaries-and-procedure-boundaries)).
- Statements using large map keys or entries, or printing large values, share their storage. A
  procedure with many of them overflowed the stack.
- In a recursive call, a default reads the new call's parameters. A borrow of the caller's own
  parameter was reported there as `L0641`.
- A record of mutable pointers can be swapped whole through a pointer, as `p^ = P{p^.b, p^.a}`, and
  both used afterwards ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). It was
  `L0641`.
- A `dyn` view converts to a view of an interface its own composes, written or not, as design.md
  said ([Implicit type conversions](docs/design.md#implicit-type-conversions)). It was `L0310` or
  `L0464`. `(dyn I)(view)` of a `dyn mut I` is accepted too.
- An interface with a slot that takes or returns a `dyn mut` view of itself can be viewed. Its two
  views disagreed about the type, as in "cannot pass `dyn mut I` with `dyn mut I`".
- An interface whose slot names a view of a further application of it, as `dyn Grow(N + 1)` in
  `Grow(N)`, is `L0436`. The compiler overflowed its stack.
- `dyn Callable(Op)` with a distinct procedure type `Op` holds an `Op`, and is the same type as the
  `dyn proc` it wraps ([Borrowed callable views](docs/design.md#borrowed-callable-views)).
- A value that is or holds a vector wider than 16 bytes reaches and leaves an
  [`@(cpu_dispatch="x86-64-v3")`](docs/design.md#cpu_dispatchstring) procedure and what it calls whole.
  Lanes were lost, or the program crashed.
- In a call of a method, a group or a generic procedure
  ([Operator lookup and overload
  resolution](docs/design.md#operator-lookup-and-overload-resolution)): `&{1, 2}` and `{1, 2} + p` take
  their types from the parameter; `300 if b else 1` does not choose a `u8`; `C.method(c)` prefers a
  plain `self` to a `self: ^` as `c.method()` does; and a member that cannot take the call's arguments
  no longer leaves `.X` without a type.
- A diagnostic on a line longer than 240 bytes shows the part of it around the error. Generated code on
  one line printed the whole line for each error: 97 MB for 8,000 of them.
- A literal whose parts are all constants is dropped as any temporary is where a `foreach` walks it, a
  `switch` tests it, or `==` compares it ([Temporaries and procedure
  boundaries](docs/design.md#temporaries-and-procedure-boundaries)). Its `hook(drop)` never ran.
- `copied()` drops every part its iterator handed over owned when copying another part panics. One
  after the copied part leaked.
- A pointer to what a `switch` case binds in an element or field of a constant points at the constant
  ([Materialization](docs/design.md#materialization)). It pointed at a copy that ended with the
  procedure.
- A body-local record's hooks run although a `when` before their block asks about a type holding the
  record, as `is_copyable([2]C)`
  ([Lifecycle hooks and resource types](docs/design.md#lifecycle-hooks-and-resource-types)). Arrays of
  the record were copied bitwise and never dropped. A `when` that clones such a record, a hook in a
  branch that a local constant leaves unselected, and one in a `case $v(p):` body no longer stop the
  compiler.
- Whether a `where` bound on a generic `impl` member holds no longer depends on which instance the
  program names first, or on the order of the members ([where clauses](docs/design.md#where-clauses)).
  A more general method could run in place of the specialized one.
- In generic `impl` blocks ([Generic types](docs/design.md#generic-types)): a general member that a
  specialized one replaces is not read for that instance, where a group was a compiler defect
  (`L0350`) and a constant could divide by zero; a general constant or generic method stands in for a
  specialized one whose bound fails; `impl Pair($T, T)` is accepted; a block may name an alias another
  package declares; a procedure group may name what two blocks of equal rank supply; and an instance a
  third block decides reports no conflict between the other two.
- Matching a generic `impl` block against an instance makes no further instances. `impl
  Pair($T, Vec(T))` checked the body of a `Vec` the program never named.
- A package that cannot see a private specialized member of a generic type finds the public general
  one ([Generic types](docs/design.md#generic-types)). It was `L0363`.
- Compile-time evaluation agrees with the program for `v += x` on a `Simd` vector through an `operator(+)`
  that gives a scalar, which filled no lane, and for a pointer to what a `foreach` or `switch` binds in
  an `inout` result or a user `operator([])`, which pointed at a copy. It also runs a procedure that
  declares a generic procedure or a procedure group in its body.
- Compile time no longer grows with the square of the body-local records and `when` statements in one
  body.
- An exit drops a header's temporary after the locals and `defer`s of the body it leaves
  ([Temporaries and procedure boundaries](docs/design.md#temporaries-and-procedure-boundaries)). A
  `return` or `break` from a `switch`, `foreach`, `if`, or `for` over a view of a temporary dropped it
  first, and a `defer` in the body read freed memory.
- A slice literal in a later `case` value, an `assert` report, a `for` condition or update, or a
  `defer` of a single statement is dropped once for each time it is made
  ([Slice literals](docs/design.md#slice-literals)). It was dropped unmade, or leaked.
- `_ := f();` calls `f`. Nothing was evaluated, so `_ := f() or_return;` did not return either.
- A value being assigned is dropped when preparing its destination panics or leaves the procedure, as
  in `xs[i] = make_value();` out of range or `p^[f() or_return] = make_value();`. It leaked.
- `or_return` on a `Result` reached through a pointer or an index may return a view of its error, as
  one on a variable may ([or_return operator](docs/design.md#or_return-operator)). `h.text or_return`
  with `h: ^Holder` was `L0526`.
- A file-scope `when` condition sees declared operators
  ([when statement](docs/design.md#when-statement)). `when (V{1} == V{2})` compared the fields although
  `V` declares `==`, and one met later in the program could stay that way.
- A file-scope `when` condition waits for the names in a local `impl` block's bodies, in the `where`
  of a lifecycle hook, and in a `hook(convert)`, and for an `impl` block whose subject a branch
  declares. A local, parameter, or requirement binding hides a name only where it is in scope. Each
  could select the wrong branch.
- Compile time no longer grows with the square of the assignments to a procedure variable. A
  procedure with a thousand took 8 seconds.
- A generic candidate refused while something its bound asks about is still being resolved is asked
  again later. The refusal was kept, so a later valid call was a compiler defect (`L0405`), or went
  to another member of its group depending on which call came first.
- A pattern `proc(xs: ..$T)` binds `T` to the pack's element rather than its slice, and a name in a
  pack's pattern may be bound by an element after the first
  ([Specialization](docs/design.md#specialization)).
- Compile-time evaluation agrees with the program in more cases
  ([Compile-time procedure evaluation](docs/design.md#compile-time-procedure-evaluation)): an element,
  field, or lane written after a compound assignment or a `swap` replaced the array, struct, or vector
  it is in; a record and its first field compared as `rawptr`; a distinct pointer with its own `==`
  inside a compared value; and an `or_return` operand that calls the same procedure again.
- Compile-time evaluation runs calls that pack variadic arguments, and `exchange`, and does not
  report a hook of a type whose value is never made, as another variant of a union.
- The step limit of compile-time evaluation counts the text and elements one operation walks, and the
  memory limit counts the result. A short loop over a long string kept the compiler busy for minutes,
  and 2,000 uses of one took 2 GB.
- `&xs[i]` in a `[dynamic]T` of a `T` of no size is not null, so `Option(^T).some(&xs[i])` is no
  longer `.none`.
- `L0740` also warns about a private member selected through an alias or on an imported type, a
  private method called on a value in a `where` clause, the private members of an operator's group, a
  private type in a procedure type or a `dyn` view that a constant's type holds, and one that a
  parameter takes from its default
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- `make` of a map with a negative capacity says capacity, not length.
- `Box`, `Range`, `Simd`, `math.wrap`, and `unsafe.transmute` take any constant `type` expression, as
  `Option` and `size_of` do ([`type` and `typeid`](docs/design.md#type-and-typeid)):
  `Box(u8 if SMALL else u32)` and `math.wrap(fields_of(S)[0].type, n)` were errors. `Box(3)` is
  `L0432` instead of a compiler defect.
- `source_location(n)` takes a captured name in a capture literal's body, and locates its entry in
  the clause; it was `L0573`.
- An interface written inside another type, as `[]Addable`, is reported by name with the `dyn` form to
  write; it was reported as a compiler defect.
- A type that reaches a record through many paths while that record's fields are being resolved, and a
  chain of constants each reading the one before twice, no longer take time exponential in their
  depth. 24 levels of the first took 3 seconds, and 26 constants 10 seconds with `-api`.
- A typed constant that overflows a narrower float is an infinity, as it is at run time
  ([Number literals](docs/design.md#number-literals)): `f32(f64(1e300))` was `L0373`. An unfixed one,
  as `f32(1e39)`, is still an error.
- A constant slice converts to a distinct slice type, and a constant `Allocator_Error` that is a
  refused size converts to its own type and compares with success.
- A large unmanaged local put in a returned literal beside a key of its name, as `item` in
  `Held{item, width({item = 2})}`, gets its copy warning
  ([Copy-cost diagnostics](docs/compiler-guide.md#copy-cost-diagnostics)).
- A `foreach` over a container keeps the fields of its element apart, as `values[i]` does
  ([Minimum provenance precision](docs/design.md#minimum-provenance-precision)). Using `v.a` and `v.b`
  together was `L0641` when both are mutable views, and a copy of one was said to borrow what the
  other does, or a map's value what its key does.
- An element copied out of a `foreach` over a container is not in the region of the container's own
  allocation ([Region tracking](docs/design.md#region-tracking)): `foreach (s in xs) { return s; }`
  was `L0592` where `return xs[0];` was accepted. A `foreach (&mut s in xs)` that stores nothing no
  longer puts the elements in that region either.
- A copy that a `defer` reads because a later operand panicked stays a copy
  ([Last-use transfer](docs/design.md#last-use-transfer)). In `y, x = x, make();`, `x` was moved, and
  a `defer` that read it as `make` panicked found it empty.
- An overloaded `==` or `<` no longer takes the default comparison from types it does not apply to
  ([Operator lookup and overload
  resolution](docs/design.md#operator-lookup-and-overload-resolution)). A generic `==` anywhere in a
  package made comparing two values of any enum or record there `L0392`, and `Point == int` did so
  for `Point == Point`.
- A bound grants a slot whose signature names an associated type that is not `@(public)`
  ([Interface bodies](docs/design.md#interface-bodies)); calling it was `L0363`.
- A bare bound in an interface's own `where` clause grants its requirements what satisfied it
  ([`where` clauses](docs/design.md#where-clauses)), as one written in its body does.
- A `_` padding field of an anonymous record takes no element, binds nothing, and is not printed, as
  in a struct ([Anonymous records](docs/design.md#anonymous-records)).
- An interface file shows the private types every `when` branch of a declaration names, not only
  those of the branch this build takes, drops the parentheses around a definition, and ends a
  foreign signature written `--- ;` as one written `---;`
  ([Interface files](docs/compiler-guide.md#interface-files)). Some such files did not parse.
- Code nested past the parser's limit in procedure literal arguments is reported at once. Each
  argument around it doubled the time, so 16 of them took over ten seconds.
- A missing `;` before `if (name) {` is one error, not four.
- An `impl` block applies to every instance its subject matches
  ([Generic types](docs/design.md#generic-types)). With `impl Holder(Option($V)) { ... }`, only the
  first `Holder(Option(T))` a program named got the members, and the next was `L0363`. So it was for
  a nested application, `[$N]$U`, an anonymous record, and a procedure type. An argument may also
  name what a later one binds, as in `impl Pair(Vec(T, $N), $T)`.
- An extension procedure that a more specialized block replaces is no longer called by the package's
  name for it ([Methods and implementation
  blocks](docs/design.md#methods-and-implementation-blocks)). With `Ints :: []int`, extensions on
  `Holder([]$T)` and `Holder(Ints)` made `adapter.rank(h)` an `L0408` in the first block.
- A pattern written through a parametric alias binds through the conversions its expansion does
  ([Specialization](docs/design.md#specialization)). With `View :: []$T`, a parameter `View($T)`
  refused a `[3]int`; with `Ref :: ^$T`, `Ref($T)` refused a `Box(int)`; and with `Same :: $T`,
  `proc(a, b: Same($T))` refused `(x, 0)`.
- An `impl` subject through an alias may write a constant whose type an earlier argument decides
  ([Parametric aliases](docs/design.md#parametric-aliases)). With `Value :: struct($T: type, $V: T)`
  and `Al :: Value($T, $V)`, `impl Al($T, 3)` was `L0350`, a compiler defect.
- A pack of `..[]$T` takes a fixed or dynamic array first, as it did after a slice
  ([Specialization](docs/design.md#specialization)).
- A `$T: type` argument that is not a type says so. Where a local variable had the name of a type
  the generic procedure could see, the procedure's bound was reported to fail for that type.
- A constant argument of a generic type whose parameter's own type is rejected is no longer also
  reported as `L0432`, "needs a type argument".
- Compile-time evaluation keeps a value apart from the variable it was read from
  ([Evaluation order](docs/design.md#evaluation-order)). After `x, y := s if c else t;`, a write of
  `x[0]` changed `s` too, as it did for `or_else`, `or_return`, and a conversion. An operand
  changed when a later one wrote its variable: `v + set(inout v)` on a vector, `==` and `in` on an
  array or record, the subject of a `switch`, and `(a if c else b)[set(inout a)]` each read what
  `set` wrote. So did a `foreach` over such a value. Run time was right.
- `switch (p.u)` through a pointer binds the payload where it lies in compile-time evaluation, as
  `switch (p^.u)` does ([Switch ownership](docs/design.md#switch-ownership)). `&payload` was the
  address of a copy.
- An overflow, a division by zero, and any other arithmetic error in a procedure evaluated at
  compile time names the constant that needed the call and each call in between, as a panic there
  does.
- Reading one field through what a call hands back no longer takes the borrows another field holds
  ([Values that contain borrows](docs/design.md#values-that-contain-borrows)). `r = holder_of(&mut o)^.a`
  kept a borrow stored in `o.h.b`, so using `r` after it had ended was `L0513`.
- An owner read as a view through a pointer borrows only the place it is in
  ([Places and overlap](docs/design.md#places-and-overlap)). With `p: ^mut Rec`, `xs: []int = p^.xs`
  borrowed all of `p^`, so `p^.n += 1` with `xs` in use was `L0641`, where `p^.xs[:]` allowed it.
- An assignment through a lone `operator([]=)` evaluates its value first
  ([Evaluation order](docs/design.md#evaluation-order)). `grid[n] = next(inout n)` stored at the
  index `n` had before the call, where the same assignment to an array stores at the one after it,
  `p.grid[0] = swing(inout p)` stored through the pointer `p` had held, and `grid[f(inout v)] = v`
  stored `v` as `f` left it. A compound assignment had the reverse fault: with a file-scope `key`
  that is a string or a record, `table[key] += next()` read and stored at the key `next` left.
- A compound or multiple assignment through `operator([]=)` gives its indices and its right operand
  the types a simple one does. With a `u8` index and element, `bytes[N + 1] += 1`,
  `bytes[N + 1], x = 1, 2`, and `bytes[0] += 1 if c else 2` were `L0392` and `L0354`, an `int` being
  found, and `pair[.Left if c else .Right] += 1` was `L0385`.
- `boxed[i] = v` calls the `operator([]=)` of the payload of a `Box`, as `boxed[i]` calls its
  `operator([])`. It was `L0419`.
- An unfixed string constant is sliced, iterated, and passed to `unsafe.raw_data` as the
  `string_view` of its storage: `TEXT[1:]` was `L0362`, `foreach (r in "text")` `L0456`, and
  `unsafe.raw_data("text")` `L0569`.
- A call that never returns in the condition of an `if` or a `for`, in a header's init statement, in
  a `switch` subject, or in what a `foreach` iterates ends the reachable code, so a procedure ending
  with one is no longer `L0365`.
- An unknown associated type of a local or file-scope type, `x: Point.Missing`, says that `Point`
  has none, not that `Point` is not an imported package.
- Fields reached through a carrier are told apart however many pointers below a parameter it was
  read, and however often a loop stepped it
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). Four pointers down, or after
  `cursor = cursor^.next;` in a loop, `count := &mut cursor^.count; next := cursor^.next;` with both
  in use was `L0641`, as was `first := cursor^.kids[0]; second := cursor^.kids[1];`. Where a store or
  a call may have moved a carrier in between, and only the limit on loads leaves two places
  together, the diagnostic says the borrow "may cover this place" and names the
  [provenance precision limit](docs/design.md#minimum-provenance-precision).
- `L0526` for a borrow found below the pointer a procedure returns says the pointer "may depend on"
  the local, and names the limit, where a
  [provenance precision limit](docs/design.md#minimum-provenance-precision) merged it. It said the
  pointer "cannot be returned", as if the dependency were certain.
- A map's `reserve` and `try_reserve` make room beside the slots of removed entries, so the
  insertions they reserved for do not allocate ([Container
  insertion](docs/design.md#container-insertion)). After filling a map to its capacity and removing
  every entry, `try_reserve` of that capacity did nothing, and a `try_insert` after it could fail.
- An `f32` prints the shortest decimal that reads back as it ([Printed
  forms](docs/standard-library.md#printed-forms)). The check read the decimal as an `f64` first, and
  rounding twice let the neighbour of `f32(7.038531e-26)` print as `7.038531e-26` too.
- `shrink` on a map leaves the map alone for any minimum above its capacity. One of about
  3.5e18 or more panicked, or made `try_shrink` fail, as an allocation failure.
- The language server notices files changed on disk when its client cannot watch files, as Claude Code
  cannot ([Language server](docs/compiler-guide.md#language-server)). It answered from the old text
  until the next edit, and reported errors in correct programs after an open file was changed or
  moved by another program.
- The language server reports a `roots` entry that is not there on every open document. It said
  nothing, and references left out that program's uses.
- The copy-cost warning `L0507` covers the operands of a declared operator, which are copied as
  arguments are ([Copy-cost diagnostics](docs/compiler-guide.md#copy-cost-diagnostics)). With a
  large record `big`, `3 in big`, `big + other`, `big[3]` through a plain `self`, and `grid += big`
  each copied it and said nothing.
- An interface file's `// inferred:` lines no longer depend on the target it was written on, so
  `-api-check` of a committed file no longer fails on the other one
  ([Inferred lines](docs/compiler-guide.md#inferred-lines)). The lines leave out what a procedure
  takes from code a `when` selects for the target. `os.get_environment`,
  `os.working_directory`, `os.executable_path`, `term.read_line`, and `term.prompt` lose
  ``result is backed by `allocator` `` that way; what they return has not changed.
- A copy hook that panics part-way through cloning a dynamic array or a map no longer leaks the
  copies already made ([What the unwind runs, and what it does
  not](docs/design.md#what-the-unwind-runs-and-what-it-does-not)): the unwind drops them, with a
  map entry whose key was copied and whose value was not, and one a `copied()` iterator was
  about to hand over.
- A managed temporary passed `@(by_ptr)` to a foreign procedure compiles, and is dropped after the
  call. It was `L0405`, an internal contract violation.
- A `Box(T)` lent to a `..^Box(T)` pack is lent as itself. The pack held the address of the box's
  payload instead, so the callee read the payload as a box and crashed.
- `-g` compiles a `distinct` pointer that reaches itself, such as `P :: distinct ^P`, which crashed
  Clang, and a source line longer than 65,535 bytes, whose columns LLVM rejected.
- A procedure's `@(cpu_dispatch)` copy runs the higher level's copy of a procedure marked for one
  ([`@(cpu_dispatch=<string>)`](docs/design.md#cpu_dispatchstring)). An `x86-64-v2` copy ran an
  `x86-64-v2` copy of an `x86-64-v3` procedure, whatever the processor.
- `-check-layout` links its probe without the program's foreign libraries and subsystem, so it
  works on a windowed program and on one whose foreign object calls back into it.
- A designated range of a fixed array literal, as `[20000]u8{0 ..< 20000 = x}`, no longer takes time
  that grows with the square of its length to compile: 0.6 s where it was 42 s at `-opt=speed`.
- File-scope and `static` variables are private to the module, so an unused one is left out and
  one that is never written folds to its value.
- `LOKE_CLANG=clang`, with no directory, finds the `lld-link` beside that Clang, so an optimized
  build inlines the runtime as it does with a full path.
- An owned map key is dropped when what is evaluated after it exits, as in
  `map[Key]int{make_key() = value() or_return}`, `make_key() in maps[index() or_return]`, and a
  multiple assignment to `m[make_key()]`. It was leaked.
- A [packed](docs/design.md#packed) struct's field whose type is 16-aligned, as one holding a
  `Simd(f32, 4)` is, no longer faults where a `switch` binds its fields, an `==` its type declares
  compares it, a `drop` hook runs for it, on the way out or in a panic's unwind, or it is viewed
  as a `dyn proc`.
- `s[lo:hi]` reads the string `s` once its bounds are evaluated, as it reads a dynamic array
  ([Evaluation order](docs/design.md#evaluation-order)). A bound that replaced `s` left the slice
  over the text it freed.
- A `break` or `continue` out of an expression that had built a pack with a spread, as
  `total(1, ..values) + (found or_else continue)`, gives the pack's stack back. A loop that left
  so on each iteration ran out of stack.
- A callee may keep a copy of a value a `..^T` pack lent from a temporary when the value borrows
  nothing that ends ([Variadic parameters](docs/design.md#variadic-parameters)): with
  `@(escape=stored) names: ..^string_view` storing `name^`, `shelve(inout shelf, "b")` made the
  next use of `shelf` `L0513`, as if the copy borrowed the temporary that held the view, and so
  did `names.try_append("ada", "grace")` on a `Deque(string_view)`. The same held for any
  pointer to a temporary whose value held no tracked borrow, such as one a call returned from
  static text. A copy that borrows an owner ending with the statement is still `L0513`.
- A slice or `string_view` made at the call and lent to a `..^T` pack compiles
  ([Variadic parameters](docs/design.md#variadic-parameters)): `count(local[:])` with
  `count :: proc(runs: ..^[]int)`, or a call's result or a `text[1:]` in its place, ended the
  compiler with a stack overflow and no diagnostic. A named slice was unaffected.
- On Linux, `fs.exists` answers `.ok(false)` for a path that goes through a file, such as
  `file.txt/child`, as it does on Windows
  ([Filesystem operations](docs/standard-library.md#filesystem-operations)). It returned the
  `Invalid_Path` error the lookup's `ENOTDIR` maps to.
- `json.position` places a negative offset at the start of the text, line 1 and column 1, as it
  places one past the end at the end ([Parsing](docs/standard-library.md#parsing)). It returned
  a column below one.
- `Matrix.determinant` above 4 x 4 is a NaN for a matrix with a NaN element, as the cofactor
  form up to 4 x 4 is; it answered 0
  ([`core:math/linalg`](docs/standard-library.md#coremathlinalg)). A zero pivot in a column the
  NaN has not reached still gives 0.
- On Linux, a `process.spawn` that fails because the parent's working directory cannot be read
  keeps the system's error number, which was zero.
- [`core:path`](docs/standard-library.md#corepath) said `join` keeps the separators that end the
  last part. It keeps them only in an extended-length path; in any other, `clean` drops them, as
  the procedure's documentation and tests already said.
- On Linux, `lokec <directory>/... -test -o <directory>` builds every package's tests
  ([Testing a tree](docs/compiler-guide.md#testing-a-tree)). Only the first was built: the
  directory the executables go in existed by the second, which was reported as
  ``cannot create `...`: Exist`` and the package as not built.
- A chain of record types, each holding the one before it in two fields, no longer doubles the
  compile time with every record ([Zero values](docs/design.md#zero-values)). The constants a
  zero value or a literal of such a type takes were counted in full, one record at a time,
  before the count was held against the compile-time budget: with `x: R24 = {};` a build took
  most of a second, and four times as long for every two records more. The count stops at the
  budget, and a record type is asked once whether its zero can be written.
- A `switch` over a union whose payload is a 16-byte [`Simd`](docs/design.md#simd-vectors) vector
  no longer ends the program with an access violation when its subject is a call's result, a
  constant, or a field of one ([Unions](docs/design.md#unions)). The emitted LLVM module named
  no data layout, so the subject's copy was aligned to less than the vector read from it. The
  module names its target's, which also gives each `i64` and `i128` on the stack its full
  alignment.
- A procedure type that carries an inferred
  [result contract](docs/design.md#procedure-result-contracts) prints no more than any other long
  type name, and ends in `...` when it is cut
  ([Printed forms](docs/standard-library.md#printed-forms)). The contract's name was written
  whole after the rest, so the type of a procedure with a 5,000-letter name printed all of it.
- Three valid file-scope `when` conditions are answered
  ([when statement](docs/design.md#when-statement)). A procedure the condition calls may loop
  with `foreach (items in items)` over a package's `items` a branch declares, which was `L0315`:
  the element was bound before its own iterable was read. It may hold a procedure-scope `when`
  whose unselected branch names what only the condition's own branch declares, which was
  `L0389`: both branches were read. And with `Flags :: [3]bool;`, `Flags{SLOT = true}` and
  `YES : Flags : {SLOT = true}` wait for the branch declaring `SLOT`, which was `L0315`: the key
  of a literal whose array type is named, or comes from its declaration or the array holding
  it, was taken for a field name.
- `session_check_stats` lists as rechecked only the packages a check prepared: after a missing
  root file or an import cycle, which stop before any is, it listed every package discovery had
  loaded.
- A reset an owner blocks only because an allocator parameter past the 64th backs it is
  reported as possible, with the limit named
  ([Minimum provenance precision](docs/design.md#minimum-provenance-precision)): `L0537` said
  the reset *would* end the region backing the owner, and nothing of the limit.
- Selecting a deprecated factory as a provider warns `L0611` at the selection
  ([`@(deprecated=<string>)`](docs/design.md#deprecatedstring)); only a call the program wrote
  did.
- The language server's answers follow five more checked facts. A `foreach` binding is offered
  and resolved in the loop's body alone, so in `foreach (numbers in numbers)` the iterable is
  completed and renamed as the outer `numbers` it is. Signature help for a generic procedure
  highlights its parameters, whose names were missing. A captured name in a capture literal's
  body resolves to its capture, and a field named in a record literal passed to a `..dyn`
  parameter to its field, so go-to-definition, references, and rename reach both.
- A static member named `main` in package `main` is not the entry point, and a failure it
  returns is not printed ([Program entry and exit](docs/design.md#program-entry-and-exit)).
  With `impl Factory { main :: proc() -> Result(Unit, Error) { ... } }`, a `return` in
  `Factory.main` was `L0512` wherever the `format` of `Error` writes a global the result
  borrows, as it is in the entry point itself; renaming the member made it compile.
- The replacement of an `exchange` may use a borrow of the destination for the last time
  ([Exchange](docs/design.md#exchange)). With `p := &x`, `exchange(inout x, p^ + 1)` was
  `L0512`, the destination counted as written before the replacement was evaluated, though
  `v := p^ + 1; exchange(inout x, v)` was accepted.
- So may the value of an `unsafe.write`
  ([Uninitialized capacity](docs/design.md#uninitialized-capacity)): with `p := &row.n`,
  `unsafe.write(row.n, p^ + 1)` was `L0512`. And a place filled through a pointer holds what the
  new value borrows, and nothing of what it held: after `dst := &mut p; _ = unsafe.take(dst^);
  unsafe.write(dst^, &other);`, a write to what `p` pointed to before was `L0512` once `p` was
  read again, though `dst^ = &other;` was accepted.
- `text.to_runes()` copies into the default allocator, and its result is in that region and in
  none of the text it read
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
  `out.send(t.to_runes())` to another thread, with `t` a string the procedure was lent, was
  `L0726`, where `out.send(t.copy())` was accepted.
- A destructuring assignment from a place that discards a field with a `drop` hook no longer
  reports the hook's writes: `n, _ = pair;` was `L0512` while a borrow of what the hook writes
  was in use, though `pair` keeps the field and nothing is dropped
  ([Destructuring](docs/design.md#destructuring)).
- The named arguments of `mem.Arena.init`, `mem.Arena.from_buffer`, and the other provider
  constructors are checked in the order they are written
  ([Evaluation order](docs/design.md#evaluation-order)).
  `mem.Arena.from_buffer(policy = set_policy(inout buf), buffer = buf[mut :])` was `L0511`, the
  slice taken to be borrowed before the policy's call wrote `buf`.
- A `call` method behind a callable view may return what a callback leaves in an argument where
  the view's signature does ([Procedure result contracts](docs/design.md#procedure-result-contracts)).
  The conversion to `dyn interfaces.Callable(type_of(apply))` was `L0645` for a method with the
  body of `apply` itself: the check looked for the signature's callback one parameter early, past
  the view the member takes first.
- A public constant with no written type is `L0740` when its value's type is an anonymous record
  or union that holds a private type, as the same type written on the constant already was
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)):
  `PAIR :: pair();` where `pair` returns `(corner: Corner, count: int)` and `Corner` is private.
- The note on a rejection that follows from a parameter past a procedure's first 64 no longer
  calls it an allocator parameter: a record that holds an allocator, or a value one backs, loses
  its region there too, and the count is of every parameter. The note on map entries a result
  contract merges says what is lost, a constant key's identity, and that the paths below an entry
  are kept.
- On Linux a `\` in a file's name is a character of the name. The compiler and the language
  server read it as a separator, so the unsaved file `a\b.loke` replaced `b.loke` in the
  directory `a`, a diagnostic showed the one as the other, and the server published it under the
  other's URI.
- On Linux the compiler passes over a `clang` on `PATH` that nobody may execute, as a shell
  does, and finds the one a later directory holds.
- On Windows two spellings of a directory are compared the way its package key is made. `σ` and
  `ς` compared alike and keyed apart, so a path spelled with one could take the stored name of
  the other and still be a second package.
- A directory named `loke.project` is no manifest ([Projects](docs/compiler-guide.md#projects)).
  One beside the input hid the manifest above it, and one in a dependency was read as that
  dependency's own: either was `L0001`, the directory being no file to read.
- Two mutable borrows of `xs[9223372036854775807]` conflict, as two of any other element do
  ([Places and overlap](docs/design.md#places-and-overlap)). The largest index a signed 64-bit
  integer holds was kept as a range that overlapped nothing, itself included, so
  `swap(&mut xs[i], &mut xs[i])` with that index was accepted. It is now one of the elements a
  dynamic array merges, and the rejection names that limit.
- A record that holds a stepped cursor can be handed to a call
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). After
  `cur = cur^.next;`, `held := Holder{cur}; bump(&mut held);` was `L0641`: what the call reaches
  through `held.node` was taken for a use of the `next` the cursor was copied from. What is read
  only through a copy lies below the place it was copied from, for all that a call may reach as
  for a written `cur^.next`.
- On Windows a directory's identity folds case as the system does: one UTF-16 unit at a time,
  by its uppercase table, which an NTFS volume compares names by. Lowercasing folded 45
  characters with one the volume keeps apart, `İ` with `i` and `ẞ` with `ß` among them, so two
  such directories were one package.
- An error in one procedure no longer makes an unrelated one unusable at compile time. With
  `X :: f();` where `f` names something unknown, a later `g` that calls a generic procedure, and
  `Y :: g();`, the compiler reported `L0344` at `Y`, "`g` cannot be called at compile time: its
  body has errors", beside the errors of `f`. What the body of `f` reported was counted against
  whichever body was being checked when it rejoined the list. Only `f` and `X` are reported.
- A diagnostic's caret line is under what it marks. The `|` of the lines above and below the
  source line stood one column right of the source line's own, and the carets with it.
- An underline is no longer cut to one caret by a `//` that is no comment where it stands: one
  inside a block comment earlier on the line, as in `/* // */ a := missing;`, or inside a raw
  string that began on an earlier line. Only a `//` comment that starts inside a span running on
  to later lines ends its underline.
- A file whose name begins with two dots, as `..input.loke`, is named relative to the working
  directory in a diagnostic like any other file under it, where it was shown by its whole path.
- A replaced `core:simd` ([Import collections](docs/compiler-guide.md#import-collections)) that
  calls the package's intrinsics with a shape the bundled one rules out is `L0687`: `Any` or
  `All` over numeric lanes, a reduction of what is no vector, a select whose mask is no lane
  mask or has another lane count, or whose two vectors differ, and a wrong number of arguments.
  The first wrote LLVM IR that read one value as two vector types, and the last read past the
  argument list.
- A collection that names a directory inside `base` or `core`
  ([Import collections](docs/compiler-guide.md#import-collections)) no longer breaks the package
  there. `-collection extra=base/runtime` made every program `L0734`, and `extra=core/mem` every
  one that imports `core:mem`, whether or not anything imported `extra:`: the package went by
  the new name, under which the compiler supplies it nothing. A package under the `base` or
  `core` root goes by that name, whatever other collection holds it.
- Deeply nested source is `L0222` rather than a crash where the compiler has less than its 64 MiB
  of stack, as on Linux under a low hard limit. The nesting limit is lower there, and the
  diagnostic says so. Compile-time evaluation that recurses deeply on Linux is stopped with
  `L0342` also where the C library cannot say how large the stack is, as without `/proc`.
- A foreign import whose path holds a NUL character, as `"system:kernel32\x00x"`, is `L0756`
  ([Foreign system](docs/design.md#foreign-system)). The character ended the linker's command
  line there, and the build failed over what was cut off.
- `L0754` shows an unknown `@(subsystem)` value escaped, so a newline in it no longer splits the
  diagnostic.
- On Linux, `clang` found through a relative entry of `PATH` is also run where the compiler
  builds its runtime cache, from a directory the entry does not hold in.
- On Linux, ending the process group `lokec` runs in, as a build harness or an interrupt at the
  terminal does, also ends the tests `lokec -test` started and what they started in turn. Each
  led a group of its own.
- A `switch` over a `type` value or a reflection descriptor selects the same case when the program
  runs as during compilation ([`type` and `typeid`](docs/design.md#type-and-typeid)).
  `switch (type_of(1)) { case type_of(true): ... }` took that case at run time. A case may also
  name its type, as `case i32:`, which was `L0426`.
- `switch (nil)` is `L0310`, as `x := nil;` is, where it was an internal backend error. A constant
  subject its default type cannot hold no longer has its cases checked as well.
- An ordinary build leaves out a generic instance that only a test reaches through a view or an
  iterator of a map over a type declared in the test
  ([Test procedures](docs/design.md#test-procedures)). Its `thread_local` values were dropped when
  the program ended, though nothing had called it.
- A generic instance on a chain of `dyn` types that each name the one before it twice compiles in
  linear time, where each link doubled it.
- `lokec ..suite/... -test -o out` puts the executables below `out`
  ([Testing a tree](docs/compiler-guide.md#testing-a-tree)). A directory whose name begins with two
  dots was called a root directory. An output directory that cannot be created is named with the
  reason, before its package is built.
- `string.from_utf8("abc")` takes a string literal or constant as its `cstring_view` source
  ([`string` type conversions](docs/design.md#string-type-conversions)), where it was `L0561`. It
  reads up to the first zero byte and validates what it read, as it does a `cstring_view` variable.
- A `thread_local` owner declared in a test no longer counts among what each task drops in a
  build that leaves the test out ([Test procedures](docs/design.md#test-procedures)). Its drop
  hook's write of a global rejected every `parallel` block of an ordinary build with `L0731`, and
  an imported package's test did the same to its importers.
- `L0731` for a drop hook a thread's exit runs says the hook "may reach" through a global, and
  names the limit, where the reach is past a
  [provenance precision limit](docs/design.md#minimum-provenance-precision). It said "reaches".
- The unfixed left operand of a shift with a runtime count takes the other operand's type
  ([Arithmetic operators](docs/design.md#arithmetic-operators)): `x & (1 << n)` with a `u64` `x` was
  `L0354`, as the `1` was an `int` unless a destination gave its type.
- `c[i].x = v` and `c[i]^ = v` need no `operator([])` returning `inout` where the value one gives a
  pointer, nor `c[i][j] = v` where it gives a slice
  ([Indexing and slicing](docs/design.md#indexing-and-slicing)). Each was `L0419`.
- `g[i] = f(p)` through an `operator([]=)` compiles where `f` may write `i` through `p`: the value is
  evaluated first ([Evaluation order](docs/design.md#evaluation-order)). It was `L0511`. A destination
  index that diverges, as `g[panic("x")], y = f(), 2`, ends the path, where it was `L0365`.
- A `break` leaves a loop inside a static `foreach` inside a deferred statement
  ([`defer` statement](docs/design.md#defer-statement)), where it was `L0369` if the `defer` was in a loop.
- A member's default may call its own procedure group wherever the group is declared
  ([Import cycles](docs/design.md#import-cycles)). Declared first, the group had "no overloads".
- An enum's `hook(convert)` from another enum is called
  ([Resolving `T(...)`](docs/design.md#resolving-t)), where the conversion was `L0410`.
- A procedure whose signature or default depends on itself is `L0324`
  ([Default values](docs/design.md#default-values)). `f :: proc(x: int = f())` ended the compiler
  without a message.
- A generic `main` is `L0303`, and an unfixed `nil` with a runtime part, as `(nil if c else nil) == nil`,
  is `L0310`. Each was an internal error. So was an `interface` declared in an `impl` block, now `L0717`.
- What a method called through a pointer to a temporary uses ends with the call
  ([Temporaries and procedure boundaries](docs/design.md#temporaries-and-procedure-boundaries)). After
  `d := &Pack{&mut h, xs}; d.act();`, a read of `h` was `L0511`.
- Types that all name each other through mutable pointers compile quickly beside a `stored` parameter.
  The time grew tenfold with each type, to 4 seconds for eight.
- The language server's rename no longer changes what a name means in the body of `if (case ...)` or in
  an `impl Box($T)`, `struct`, or `interface` with a compile-time parameter; it refuses. It works on a
  generic procedure's parameters, from a use of a generic, and on names in `Pair(int)` and `dyn Shape`,
  as do hover, go-to-definition, and references; and a name used thousands of times is renamed in under
  a second.
- With `-g`, a debugger shows a `foreach` or `case` binding that names a place after its last use too
  ([Common options](docs/compiler-guide.md#common-options)). It was unavailable or missing.
- On Windows, `lokec` reads a path with characters outside the system's code page.
- A default whose map literal has a parameter's bare name as a key, as `m: map[int]int = {a = 1}`,
  compiles for every type of key, and in a recursive call reads the new call's parameter
  ([Evaluation order](docs/design.md#evaluation-order)). It read the caller's.
- A generic parameter, a variant that `@(zero=)` or `@(failure=)` names, or a name an interface's
  requirement binds may be the name of a capture of the body it is declared in
  ([Capture literals](docs/design.md#capture-literals)), or of a local around an interface. Each was
  reported as an unknown name or an enclosing procedure's local.
- Static and thread storage of an enum with no zero value may be `---`
  ([Built-in values](docs/design.md#built-in-values)). It was an internal error.
- `break` and `continue` in a static `foreach` inside another that makes no copies are reported, as
  elsewhere.
- A pointer moved to another place no longer borrows the one it left, and `f(inout t^.list, t^.key)`
  takes two fields behind one pointer ([Places and overlap](docs/design.md#places-and-overlap)).
- `lokec` no longer hangs on some loops that swap pointers and read through them, and a large slice
  constant used in many places compiles in time that does not grow with each use.
- A record holding an array of many elements of no size, as `[4000000000][0]u8`, crosses a C
  boundary for Linux. Classifying it did not end.
- A [`@(link_name)`](docs/design.md#link_namestring) that starts with the byte 1 keeps it in the
  symbol. LLVM dropped it, so `"\x01dup"` was exported as `dup`, past the checks for duplicate and
  reserved names.
- Under `-g` on Windows, a program that declares a type named `loke_rt_map_table_v1` no longer hides
  the entries of every map in the debugger.
- The natvis file of a build on Windows no longer grows with the square of how many instances of one
  generic interface the program views. Each instance listed the types of every other.
- The language server's go to definition finds a package's name in its import, and a generic
  record's parameters, `T` in `Holder :: struct($T: type) { value: T }`, in its declaration.
  References and rename follow both, as an import's alias. The document outline no longer lists the
  parameters of a generic `impl` block.
- `Deque`, `Small_Array`, and what is built on them take a record of two or more fields that carries
  a borrow, as `Deque((id: int, text: string_view))`. Naming the type was `L0526` inside the
  library.
- A shift of a scalar that is splatted to a vector gives the same constant as it does at run time
  ([SIMD vectors](docs/design.md#simd-vectors)). With `x: u8 = 134` and `k := 1`, `y: Simd(u8, 4) =
  x << k` gave 134 in each lane at compile time and 12 at run time. An overflow in such an
  expression at compile time is reported; it was not.
- Editor completion after `value.` lists what the compiler supplies: a text's operations, a
  container's members, `indexed`, `reversed`, and `copied`, a union's `as`, a box's `unbox`, an
  enum's `from_int` and `values`, and procedure groups, which it left out. It answers after a package
  in an unfinished type too, as in `log: strings.`, and after a bare `.`, as in `case .`, where it
  offers the enum members or variants of the type expected there.
- `lokec -fmt` puts a space after a comma that a `.Name` or a `{` follows, and after an operator that a
  `{` follows: `f(a,.B)` and `f(a,{1, 2})` stayed as they were.
- On Windows, a package in a directory whose path nears 260 characters keeps every source file
  ([Inputs and output paths](docs/compiler-guide.md#inputs-and-output-paths)). A file whose own path
  was longer was left out of the build without a word, and a longer directory was reported as empty
  or unreadable. `lokec` and `loke-lsp` now read and write such paths.
- A source file that cannot be opened to see what it is, as one another process holds on Windows, is
  `L0001`, where the build left it out. A directory that cannot be listed is `L0001` too, where it was
  reported to hold no `.loke` files, and passed `-fmt-check`.
- A directory's 8.3 short name and its long name are one package also below a directory that cannot
  be listed.
- Every diagnostic in the body of a static `foreach`, of an expanded case, and of a generic procedure
  names the element, the variant, or the instantiation it was checked for ([Static `foreach`
  expansion](docs/design.md#static-foreach-expansion)). Only the last one of the body did.
- A type that an expression computes has all of its members ([`type` and
  `typeid`](docs/design.md#type-and-typeid)): `field.type.from_int(1)`, `field.type.values()`, and a
  procedure group or generic procedure of `(A if WIDE else B)` were `L0408`, `L0396`, and `L0431`.
- What a procedure reads two or more loads below a record it is given by value or `inout` no longer
  counts as borrowing what is stored beside it ([Procedure result
  contracts](docs/design.md#procedure-result-contracts)). With `Parser` holding a `^mut Lexer`, and the
  lexer its text and a mutable error list, `a := word(parser); b := word(parser);` was `L0641` where
  `word` returns `parser.lexer.source`, though not where it takes a pointer.
- A pointer or view of a payload that a pattern bound, returned by a procedure, borrows what the pattern
  was matched against ([Procedure result
  contracts](docs/design.md#procedure-result-contracts)). Storing `leaf(p)` with `p` marked
  `@(escape=stored)` was `L0647`, "borrows unknown storage", where `leaf` finds its result with
  `if (case .some(at) = p.held)`, as a walk along a list linked by boxes does.
- `insert`, `try_insert` on an array, and `try_insert` on a map take a copy of an element of the container
  itself ([Container insertion](docs/design.md#container-insertion)). `xs.insert(0, xs[1])` and
  `m.try_insert(2, m[1])` were `L0512` where the element owns storage, though `xs.append(xs[0])` was not.
- A `self: ^` receiver and a `..^T` pack ([Variadic parameters](docs/design.md#variadic-parameters))
  borrow a union's bare variant and a procedure's name, as `U.none.size()` and `call_all(first,
  second)`. The compiler crashed on the variant. A procedure's name was invalid LLVM IR, or a
  program that crashed where the procedure was used elsewhere too.
- A loop whose body ends in branches that all leave it or go on to its next pass, as `for (...) { if
  (found) { break; } else { at += 1; continue; } }`, compiles where the procedure wrote a parameter
  before the loop ([Branch statements](docs/design.md#branch-statements)). The compiler stopped on
  an internal assertion, since 0.10.0.
- An array literal given as a slice has the same value at compile time as at run time ([Compile-time
  procedure evaluation](docs/design.md#compile-time-procedure-evaluation)). `[5]int{one(), 3 = two()}`
  given to a `[]int` parameter had two elements where a constant was made from the call.
- A constant can be made by a call that gives a `..^T` pack its elements ([Compile-time procedure
  evaluation](docs/design.md#compile-time-procedure-evaluation)). `SUM :: sum(1, 2);` was `L0343`,
  "this dereferences a nil pointer".
- Compile-time evaluation copies text and makes it from bytes and runes ([string type
  conversions](docs/design.md#string-type-conversions)): `copy`, `to_runes`, `to_c_view`,
  `string.from_utf8`, `string.from_runes`, `string_view.from_utf8`, `string_view.from_utf8_prefix`,
  `cstring_view.from_bytes`, and with them `strings.copy`, `strings.to_upper`, and
  `strings.to_lower`. Each was `L0341`.
- A generic procedure whose `$` parameter's type, or that parameter's default, calls the procedure, as
  `f :: proc($A: [f(2)]int)`, is an error, and so is a generic type whose parameter's type applies it
  ([Generics](docs/design.md#generics)). The compiler overflowed its stack, or did not finish. One
  that needs itself through another instance is `L0436`, where it could be `L0350`, "a compiler
  defect".
- Each application of an interface reads its slots' types, and its own parameters' types, with its own
  constants ([Interface bodies](docs/design.md#interface-bodies)). With `slot slide: proc(self: ^, by:
  [N]int);`, a program that used `Window(3)` and `Window(5)` had a `[3]int` for both, and refused what
  met the second.
- `_ = T;` with `T` a type, and a call that computes a type written as a statement, compile and leave
  nothing to run ([Statements](docs/design.md#statements)). `Option(int);`, which calls nothing, is
  `L0313`. Each was the internal error `L0405`.
- A field descriptor's name has its length, as `field.name.len()` in a static `foreach`, and can be
  given to a `self: ^` receiver or a `..^T` pack ([Compile-time
  reflection](docs/design.md#compile-time-reflection)). So has an array or slice of types, as
  `WIDTHS.len()`. Each was the internal error `L0405`.
- The language server finds, renames, and describes what a generic signature names wherever it is
  written ([Language server](docs/compiler-guide.md#language-server)): the types and defaults of `$`
  parameters, an interface's `where` clause and requirements, and the body of a parametric alias.
  References left these uses out, hover and go-to-definition had nothing for them, and a rename of
  what they name was refused.
- A procedure group whose name is already declared is reported as that alone. `a :: 1; a :: proc{main};`
  also reported the compiler defect `L0350`.
- `-dump-checked` gives the layout of an instance of a generic type that only the type of a variable or
  the signature of a procedure names. It was left out.
- `-dump-checked` lists the generic members of generic instances in the package they are declared in. They
  were below the first `_ ::` of any package.
- A `when` condition that has `true`, `false`, or `nil` no longer waits for a branch that declares that
  name, which is an error of its own, `L0700`. `when (true) { true :: 1; }` was `L0389`.
- A generic `impl` block whose associated type names a larger instance of its own type, as
  `impl Wrap($T) { Next :: Wrap(^T); }`, is `L0436`. It made the compiler hang.
- The correction that makes a declaration public replaces an `@(private)` rather than stand beside it.
- A name of another package that is no type is said to be that where a type belongs: `x: fmt.println;` was
  "`fmt` is not an imported package".
- An enum with something else where a member is to be named is no longer told that this member repeats
  or exceeds a representation, at the first line of `base:runtime`.
- A `.` whose name is missing no longer stops the compiler, or the language server while it is typed,
  where a constant is asked for: `x: int = .;` at file scope, `[.]int`, or `when (.)`.
- A `distinct` array of itself, as `H :: distinct [2]H;`, is reported as the type without a size that it is,
  `L0364`. A field, a key, a literal, or a comparison of it made the compiler hang or overflow its stack.
- An error about the type in `value q = 1;`, which is read as `q: value = 1;`, underlines the type alone,
  not the name after it too.
- A record that is a variant's payload, as in `union { a: (x: u8, y: N) }` for a constant `N`, is no longer
  reported as a defect of the compiler, `L0350`, beside the error of its field. Nor is a record type of one
  that has an error in its own declaration, as `(Q, int)` with `Q :: 1 / 0;`.
- What is reported of a use of a constant with an error no longer depends on whether the use or the constant is
  checked first. With `Q :: R; R :: v;` for a variable `v`, `[]Q` is no type and `text: string = Q;` is of another
  type, as they are with the two the other way round.
- A constant whose value reads something with an error in its own declaration, in a procedure it calls too, is no
  longer reported as not being a compile-time constant, `L0311`: that error is the reason.
- A constant whose value is not of its written type, as `K: int : "x";`, no longer gives an error to each use of
  it, as `K + 1`, which was said not to apply to `int`, `L0355`.
- Which of the procedures that call each other is declared first no longer decides whether a program is
  accepted where one of them is the `next` of a loop or a copy hook, or returns a view that a string is
  read through. The element, the copy, or the string could be held to borrow all that was passed.

## [0.11.0] - 2026-12-06

### Breaking changes

- An import path separates its elements with `/` on every host, and one that holds a `\` is
  `L0329` ([Import statement](docs/design.md#import-statement)). On Windows `import "sub\\dep";`
  resolved and bound the unusable name `sub\dep`; on Linux it named another directory. Upgrade:
  write `import "sub/dep";`.
- A written generic parameter list holds a parameter, as [Records](docs/grammar.md#records) and
  [Interfaces](docs/grammar.md#interfaces) say: `struct() {}` and `union() { ... }` compiled, and
  are now `L0240`. Upgrade: leave out the `()`.

- `proc "stdcall"` is `L0618` on a target without the convention, Linux x86-64 among them
  ([Calling conventions](docs/design.md#calling-conventions)); on Windows x64 it is unchanged,
  the same convention as `c`. Upgrade: write `c`, or keep a Windows binding inside
  `when (LOKE_OS == .Windows)`.

- A `@(cross_thread)` argument, one for `thread.spawn` included, may not be in an allocator
  region the checker cannot name, such as an `Allocator` read from a global
  ([Concurrency and the memory model](docs/design.md#concurrency-and-the-memory-model)). Only a
  region the calling procedure received was rejected, though the callee trusts the argument's
  regions and may pass them to a `@(concurrent_regions)` parameter. Such an argument is now
  `L0726`. A lifecycle hook's parameters take no `@(allocator_reset)`, `@(cross_thread)`, or
  `@(concurrent_regions)`, since the language calls a hook where nothing checks them
  ([Lifecycle hooks and resource types](docs/design.md#lifecycle-hooks-and-resource-types));
  one so marked is `L0488`. Upgrade by building what crosses with the default allocator, or
  with one received through a `@(concurrent_regions)` parameter, and by unmarking the hook:

  ```
  handle := global_allocator;
  thread.spawn(entry, move(handle));                     // before: L0726
  thread.spawn(entry, mem.default_allocator());          // after
  ```
- An interface slot states its parameters' attributes, and a method meets it only when it asks
  no more of a call ([Interface bodies](docs/design.md#interface-bodies)). A slot kept only its
  parameters' types and modes, so a method that marked a parameter `@(cross_thread)`,
  `@(concurrent_regions)`, `@(allocator_reset)`, or `@(escape=stored)` met a slot that marked
  nothing, and a call through the `dyn` view checked none of them, whether or not the slot was
  marked: an owner in an arena reached another thread, a reset ended a live region, and a borrow
  outlived what it was stored in, each with no diagnostic. Such a method now fails the interface
  (`L0444`), and a call through a view is checked as the slot states (`L0726`, `L0537`, `L0538`,
  `L0758`, `L0646`). A view whose slot marks a parameter `@(escape=stored)` is a destination the
  argument may land in, and so is a `dyn proc` view whose signature does, through which a kept
  borrow was unchecked too ([Retaining a borrow](docs/design.md#retaining-a-borrow)). A slot's
  `@(escape=none)` keeps that argument out of the call's result, where it was ignored, and a
  method meets it only by writing `@(escape=none)` itself. An attribute a slot parameter's type
  does not admit fails the requirement, and an unknown one is `L0606`; both were accepted.
  Upgrade by marking the slot as its methods are marked:

  ```
  Keeper :: interface($Self: type) {
      slot keep: proc(self: inout Self, values: []int);                    // before
      slot keep: proc(self: inout Self, @(escape=stored) values: []int);   // after
  }
  ```
- An atomic retains a borrow it stores, and a value read back borrows what the atomic held
  ([Retaining a borrow](docs/design.md#retaining-a-borrow)). `cell.store(.some(&local))` on a
  `static` `sync.Atomic(Option(^int))` compiled, as did storing a pointer to a local in an
  atomic that outlives it and returning `atomic.load()` of a pointer to a local: the operations
  recorded nothing of what they stored, and a loaded pointer borrowed nothing. Each is now
  `L0647`, `L0513`, or `L0526`, as for the same assignment to a plain variable. `store`,
  `exchange`, and `compare_exchange` take the value they write `@(escape=stored)`, so a wrapper
  that passes its own parameter on needs that too, or it is `L0646`. Upgrade by keeping what an
  atomic pointer names alive for as long as the atomic, and by marking a forwarding parameter:

  ```
  publish :: proc(cell: ^sync.Atomic(^int), value: ^int) { cell.store(value); }                    // before
  publish :: proc(cell: ^sync.Atomic(^int), @(escape=stored) value: ^int) { cell.store(value); }   // after
  ```
- Only an `Option` is a nullable C pointer at a foreign boundary
  ([Foreign-ABI-safe types](docs/design.md#foreign-abi-safe-types)). A union declared with the
  same shape, `Nullable :: union { none, some: ^int }`, was accepted in a foreign signature,
  and with `@(align=16)` it was passed as a 16-byte aggregate, by address and through an `sret`
  result, where the C side passes one pointer. It is now `L0619`, as every other tagged union
  is. Upgrade by writing the `Option`:

  ```
  Nullable :: union { none, some: ^int }
  accept :: proc "c" (value: Nullable) ---;       // before
  accept :: proc "c" (value: Option(^int)) ---;   // after
  ```
- A typed scalar no longer splats into a `distinct` vector type ([Implicit type
  conversions](docs/design.md#implicit-type-conversions)). With `Vector :: distinct Simd(i32, 4)`
  and `lane: i32`, `value: Vector = lane;` and `Vector(lane)` compiled, though a value that
  already has a type converts to a distinct type only as written, and only from the type it
  wraps. They are now `L0310` and `L0373`. An unfixed constant still splats, as in
  `value: Vector = 2;`. Upgrade by splatting into the plain vector first:
  `Vector(Simd(i32, 4)(lane))`.
- A conversion hook called by its declaration name is `L0412` also when it is generic, or when
  crossed generic blocks give an instance hooks of one name ([Conversion
  hooks](docs/design.md#conversion-hooks)). `linalg.Vector3(f32).from_vector(v)` compiled, though
  only the conversion `linalg.Vector3(f32)(v)` may reach the hook, as for a hook that is not
  generic. Upgrade by writing the conversion:

  ```
  narrow := linalg.Vector3(f32).from_vector(v);  // before
  narrow := linalg.Vector3(f32)(v);              // after
  ```
- A fixed array reached through a `@(packed)` struct no longer converts implicitly to a slice,
  and a packed field is not lent to a `..^T` pack ([`@(packed)`](docs/design.md#packed)). With
  `@(packed) H :: struct { tag: u8, data: [1]int }`, `h.data[:]` was already `L0614`, but
  `s: []int = h.data;`, passing `h.data` to a `[]int` parameter, and passing a packed field to a
  `..^int` pack compiled and handed over a misaligned address that was then read at the
  element's alignment, as the methods of a `[1]sync.Atomic(u64)` field's slice were. Each is now
  `L0614`. Upgrade by copying the array or field into a local and viewing that.
- A distinct type over a map or a `Box` has neither built-in `in` nor built-in `[]`
  ([Distinct types](docs/design.md#distinct-types)). `key in m` for `M :: distinct map[int]int`
  ran the map's membership test, even when `M` declared its own `operator(in)`, and indexing a
  distinct `Box([1]int)` reached the payload ahead of its own `operator([])`. Each now calls the
  type's overload, and without one is `L0587` or `L0362`, as other operations a distinct type
  does not bring over are. Upgrade by declaring the operator, or by converting to the underlying
  type where the operation is used.
- Six forms the compiler accepted are rejected, as the specification already said. Upgrade by
  rewriting each as its message says:
  - `_ :: seed;` with `seed` a variable is `L0341`: a constant declaration's initializer is
    evaluated at compile time even when `_` binds it to no name
    ([Constant declarations](docs/design.md#constant-declarations)).
  - `import true "core:fmt";` is `L0700`: an import name is a declaration a lookup reaches, so
    it cannot be `true`, `false`, or `nil` ([Predeclared names](docs/design.md#predeclared-names)).
  - `read :: proc(self: ^R = &value)` in an `impl R` is `L0408`: a receiver taken by address
    borrows the caller's value and has no default ([Default values](docs/design.md#default-values)).
    An ordinary `p: ^R = &value` parameter keeps its default.
  - `unsafe.transmute(proc(), bits)` is `L0688`: a procedure value is a code pointer, and a
    pointer destination is `rawptr` or a C pointer ([`unsafe.transmute`](docs/design.md#unsafetransmute)).
  - `offset_of(E, Member)` with `E` an enum is `L0363`: an enum member is no field and has no
    offset; it read as `0`.
  - `-define:if=1` is `L0388`: `build_config(if, 0)` cannot be written, so a reserved keyword
    names no configuration value ([Build configuration](docs/compiler-guide.md#build-configuration)).
    A contextual keyword such as `where` still does.
- `>`, `<=`, and `>=` fall back to a declared `<`: `right < left`, `!(right < left)`, and
  `!(left < right)`, as `!=` falls back to `==`
  ([Operator declarations](docs/design.md#operator-declarations)). A struct that declares `<`
  now has the other three, which were `L0355`. A `distinct` type that declares `<` now orders
  by it under all four, where the other three silently used its underlying type's built-in
  operators: with a reversing `<` on `Reverse :: distinct int`, `Reverse(1) > Reverse(2)` was
  false and is true. The operands are evaluated as written, left before right. An overload of
  the operator itself is still used first, and a `delegate(<)` that reaches the built-in `<`
  changes nothing. Upgrade a distinct type that relied on the built-in operators beside its own
  `<` by declaring them:

  ```
  impl Reverse { less :: operator(<) proc(a, b: Reverse) -> bool { return int(b) < int(a); } }   // before: `>` was `int`'s
  impl Reverse {                                                                                 // after, to keep that
      less :: operator(<) proc(a, b: Reverse) -> bool { return int(b) < int(a); }
      greater :: operator(>) proc(a, b: Reverse) -> bool { return int(a) > int(b); }
  }
  ```
- A distinct type whose inherent `<` is not `@(public)` cannot be ordered in a package that does
  not see that `<`: `<`, `<=`, `>`, and `>=` there are `L0355`
  ([Distinct types](docs/design.md#distinct-types)). They compiled and ordered by the underlying
  type's built-in operators, while the type's own package and every sort used the declared `<`,
  as a hidden `==` is already refused rather than replaced. Upgrade by marking the `<`
  `@(public)`, or by converting to the underlying type where its order is meant:
  `int(a) < int(b)`.
- [`endian.Little_Endian(T)` and `endian.Big_Endian(T)`](docs/standard-library.md#coreendian)
  are aliases of a new public record, `endian.Endian(T, order)`, with `Order.Little` and
  `Order.Big`. The two names still work as written and their members are unchanged, but they
  name one type with its order as an argument: a diagnostic, `typeid`, or reflected name prints
  `Endian(u32, Order.Big)`, not `Big_Endian(u32)`, and an `impl Big_Endian($T)` outside the package is `L0746`. Upgrade
  such an `impl` to `impl endian.Endian($T, endian.Order.Big)`, and anything that matched the
  printed name to the new spelling.
- A public type's `format` must be `@(public)`: a private one is `L0572`
  ([Printed forms](docs/standard-library.md#printed-forms)). It compiled, but met no slot, so
  `print` used the generated form while a call by name in its package used the written method.
  Upgrade by marking the method `@(public)`, or by renaming it if it was never meant for
  printing:

  ```
  impl Card { format :: proc(self, w: fmt.Writer, o: fmt.Options) { ... } }               // before
  impl Card { @(public) format :: proc(self, w: fmt.Writer, o: fmt.Options) { ... } }     // after
  ```
- `values.sort()` and `values.reverse_sort()` are calls of `slice.sort` and `slice.reverse_sort`
  ([Sorting slices](docs/standard-library.md#sorting-slices)), so they need `core:slice` from a
  collection, as a `parallel` block needs `core:thread`; without one they are `L0329`. A
  compile-time sort no longer keeps equal elements in their input order: it orders them as the
  same sort does at run time. Upgrade a constant that relied on the stable order by sorting
  with a comparator that breaks ties, through `slice.sort_by`.
- Converting a `^T` or `^mut T` to a C pointer to another element type is an unchecked
  operation ([C pointers](docs/design.md#c-pointers)). `([^]u64)(p)` for a `p: ^u8` compiled in
  a file that does not import `core:unsafe`, though it reads the pointee as a type it was not
  declared with, as `(^u64)(p)` does; it is now `L0706` there. `([^]u8)(p)` still needs no
  import. Upgrade by importing `core:unsafe` in the file that converts.
- `strconv.try_parse_f64` and `strconv.Backend_Error` are removed, and `json.Access_Code` loses
  `Out_Of_Memory` and `Backend_Failure` ([`core:strconv`](docs/standard-library.md#corestrconv),
  [Numbers](docs/standard-library.md#numbers)). They reported a failure to create the C
  library's "C" numeric locale, which `strconv.parse_f64` no longer uses, so none of them can
  occur. Upgrade by calling `parse_f64`, whose `Parse_Error` is the whole failure, and by
  deleting the `switch` cases that name the two access codes:

  ```
  value := strconv.try_parse_f64(text) or_else 0.0;   // before
  value := strconv.parse_f64(text) or_else 0.0;       // after
  ```
- A store through carriers retains its borrow in what the innermost carrier names
  ([Retaining a borrow](docs/design.md#retaining-a-borrow)). `p^.b^.value = .some(&local)`,
  where `b` points at `static` storage, compiled: the store was checked against what `p` names,
  not `b`. So did a store through a call's result, as `box_of(&mut holder).value = ...`, into
  an `inout` result or a field, element, or map entry of one, as `guard.get().value = ...`, and
  an `append`, map key, or `@(escape=stored)` argument's `inout p^.b^` destination reached any
  of these ways. Through a lock's guard, `guard.get().value = .some(&local)` on a `static`
  `thread.Mutex` or `thread.Monitor` left a pointer to a local in the lock. Each is now
  `L0647`, or `L0646` for a parameter not written `@(escape=stored)`, as for the same store
  into the named place. Upgrade by keeping what such a store names alive for as long as its
  destination:

  ```
  guard.get() = .some(&local);   // before: `local` ends while `cell` holds it
  guard.get() = .some(&kept);    // after: `kept` is `static`
  ```
- A `random.Xoshiro256` or `random.Pcg64` zero value no longer seeds itself from the operating
  system ([Seeding](docs/standard-library.md#seeding)). Drawing from one, or jumping, advancing,
  or splitting it, now panics. Every draw kept the path to the system generator alive, so a
  program that only ever called `from_seed` still linked `BCryptGenRandom` and imported
  `bcrypt.dll`, and a simulation that forgot to seed lost its replay silently. Now only
  `from_entropy`, `fill_secure`, and `secure_u64` read the system generator. Upgrade by seeding
  a generator before its first draw:

  ```
  rng: random.Xoshiro256;                    // before: its first draw seeded it
  rng := random.Xoshiro256.from_entropy();   // after
  ```
- Arithmetic on unfixed floating constants is exact, and only the conversion to a type rounds
  ([Number literals](docs/design.md#number-literals)). Each step was rounded to `f64`, so
  `9007199254740993.0 - 9007199254740992.0` was `0.0` and `static_assert(0.1 + 0.2 == 0.3)`
  failed; now they are `1.0` and true, and `x := 0.1 + 0.2;` is `0.3`, not
  `0.30000000000000004`. A finite result too large for its type, such as `a: f64 = 1e300 * 1e300;`,
  was an infinity and is now `L0353`, and `(1 << 2000) + 1.5` stays exact until it converts.
  A literal past the range of `f64`, such as `1e400`, is a valid unfixed constant rather than
  `L0351`. A literal or result too large to hold exactly, past 2^20 bits, is `L0390`. Upgrade by
  naming the type where the rounded steps are wanted:

  ```
  x := 0.1 + 0.2;        // before: 0.30000000000000004; now 0.3
  x := f64(0.1) + 0.2;   // after: 0.30000000000000004
  ```
- A multiple assignment may not write a destination in storage that an earlier destination
  owns apart from its own place ([Evaluation order](docs/design.md#evaluation-order)).
  `d, d[1] = [dynamic]int{5, 6}, 9;` compiled and stored `9` into the buffer the first write had
  just dropped; it is now `L0512`, as are a field of a box's payload, a map entry reached by a
  lookup, and a user `operator([])`'s place after an earlier write of what holds them. Written
  through a pointer to the owner, `p^, d[1] = [dynamic]int{5, 6}, 9;` is `L0511`. Also `L0512`
  are `p^, p.items[0] = Pair{}, 8;`, `m[2], m[1].n = Cell{}, 8;` (the insertion may move every
  entry), `r[0], r[1][0] = ...` through a user `operator([])`, which may return one place for
  both, and `d, pick(inout d[0]) = ...` with an `inout` result. A field or a fixed array's
  element, as in `a, a[i] = b, 9;`, is part of its owner and stays allowed.
  Upgrade by writing the element in a statement of its own, after the owner:

  ```
  d, d[1] = [dynamic]int{5, 6}, 9;     // before
  d = [dynamic]int{5, 6}; d[1] = 9;    // after
  ```

- `Enum_Array`'s indexing read, `get`, takes a `self: ^` receiver, as `Small_Array.get` does
  ([Receiver forms](docs/design.md#receiver-forms)), so a read no longer copies every slot.
  Indexing and method calls are unchanged; a call through the type now passes an address.
  Upgrade by writing `Enum_Array(E, T).get(&array, member)` for
  `Enum_Array(E, T).get(array, member)`.
- An indexed or sliced operand that lies in storage a dynamic array, a map, or a box owns is
  reserved while its index or bounds are evaluated, and so is such a destination of a compound
  assignment while its right operand is
  ([Evaluation order](docs/design.md#evaluation-order)): they may read it, not write it or what
  owns its storage. `rows[0].cells[add(inout rows)] = 9` and `rows[0].n += add(inout rows)`,
  where `add` appends to `rows`, compiled and wrote through the address the place had before
  `rows` grew, into freed memory. Each is now `L0511`, or `L0512` or `L0641` as the write is
  reached, whether the place is read, written, borrowed, or sliced, and so is an index or operand
  that only might write, as a method call on the owner is. A field or a fixed array's element of
  a variable, and an element of a slice, are not in such storage and stay allowed. Upgrade by
  binding the index or operand to a local first:

  ```
  rows[0].cells[add(inout rows)] = 9;             // before
  at := add(inout rows); rows[0].cells[at] = 9;   // after
  ```
- Such a destination of a multiple assignment is reserved from when it is prepared until it is
  written, against the indices of the destinations after it and against an earlier write's
  `operator([]=)` or `drop` hook ([Evaluation order](docs/design.md#evaluation-order)).
  `xs[0], ys[add(inout xs)] = 4, 5;` compiled and wrote `4` into the storage `xs` had before it
  grew, and so did `n, log[0] = Noisy{8}, 9;` where dropping the old `n` appends to the global
  `log`. Both are now `L0511`, `L0512`, or `L0641`. Two places of one array, as in
  `xs[i], xs[j] = xs[j], xs[i];`, stay allowed. Upgrade by writing the later destination, or the
  one whose write runs the hook, in a statement of its own.
- A compound assignment's right operand may not read what its destination's index moved, nor
  move what the destination is in ([Evaluation order](docs/design.md#evaluation-order)). The
  check for a use after a move read the right operand first, so `xs[take(move(t))] += t.n`
  compiled and read `t` after it was moved. It is now `L0500`, as `t.n += weigh(move(t))` is.
  Upgrade by reading the value into a local before the statement.
- A call that may write a `@(synchronized)` variable ends a borrow of storage the variable owns
  ([Global write effects](docs/design.md#global-write-effects)). Such a call conflicted with no
  borrow of the variable, so a slice of a synchronized dynamic array stayed in use across a call
  that shrank or grew the array, and read released memory. A borrow of a managed part of the
  variable, or of anything inside one, that is live across the call is now `L0512`; a borrow of
  its other bytes, or of what a pointer or view stored in it names, is still allowed, as is any
  borrow across a call that only reads the variable. Upgrade by taking the borrow after the
  call, or by copying what is needed out before it:

  ```
  @(synchronized) lines: [dynamic]string;
  last := &lines[0]; trim(); fmt.println(last^);    // before: `trim` writes `lines`
  trim(); last := &lines[0]; fmt.println(last^);    // after
  ```

- A `dyn` call checks its arguments as any call does
  ([Borrowed dynamic interface values](docs/design.md#borrowed-dynamic-interface-values)).
  `view.take(x)` passed the variable `x` to a `move` parameter of the slot without `move(x)`,
  and `(dyn View)(ptr = p)`, `(dyn View)(..p)`, and `(dyn View)(inout p)` converted as
  `(dyn View)(p)` does. These are now `L0501` and `L0464`. Upgrade by writing `move(x)`, or
  `x.clone()` for a copy, and by passing the pointer plainly.

- `proc ""` is `L0618` ([Calling conventions](docs/design.md#calling-conventions)). An empty
  calling convention was taken as none: a foreign block's member silently got the block's
  default, and elsewhere Loke's. Upgrade by deleting the string for Loke's convention, or by
  writing `"c"`, which a foreign member inherited.
- A [foreign global](docs/design.md#foreign-system) declared `static` or `thread_local` is
  `L0625`. The modifier was ignored: a `thread_local` binding read an ordinary `external global`.
  Upgrade by deleting the modifier, and by reaching thread-local foreign data through an accessor
  procedure the foreign library provides.
- An inherent `format` whose shape cannot serve printing, such as one with a result, without
  the writer and options parameters, or with a `move` or `inout` receiver, is `L0572` in every
  program, not only one that includes `core:fmt`
  ([Printed forms](docs/standard-library.md#printed-forms)). Upgrade by giving it the signature
  `proc(self, w: fmt.Writer, o: fmt.Options)`, or by renaming a method not meant for printing.
- A `$` parameter takes no spread ([Variadic parameters](docs/design.md#variadic-parameters)).
  With `count :: proc($n: int)`, `count(..7)` bound `n` to 7; it is now `L0392`, as a spread
  into another parameter of a generic procedure is. Upgrade by dropping the `..`.
- A static `foreach` header fits its destructuring to the element type even when the iterable
  is empty ([Destructuring](docs/design.md#destructuring)). `foreach ($a, $b in [0]int{}) {}`
  compiled, though the same header over `[1]int{7}` is `L0454`; it is now `L0454` too. Upgrade
  by writing a header the element type fits, or by removing the loop.
- An associated procedure without a `self` receiver no longer fulfills `iter`, `iter_reverse`,
  `iter_mut`, or `next`, and `Item`, `Iterator`, and `Mut_Iterator` are derived only from a
  method the protocol can call ([Iteration protocol](docs/design.md#iteration-protocol)): a
  `next(self)` without `inout` gave `T.Item`. Both are now `L0306`. Upgrade by declaring
  `iter :: proc(self) -> I` and `next :: proc(self: inout) -> Option(T)`, or by writing the
  associated type.
- `foreach (&mut x in move(source))` is `L0457` ([Traversal modes](docs/design.md#traversal-modes)),
  over a `[]mut T` view too, which was traversed mutably. Upgrade by iterating the source or the
  view itself, without `move`.
- `foreach (&mut x in source.reversed())` checks the receiver of `iter_mut_reverse`, the method
  it calls ([By-reference iteration](docs/design.md#by-reference-iteration)): an `inout` one
  needs `source` to be a mutable place (`L0358`), and a stored `reversed()` view no longer
  iterates by reference through it (`L0460`). Upgrade by writing `.reversed()` in the loop header
  over a mutable variable, or by giving `iter_mut_reverse` a `self` or `self: ^` receiver.
- The iterator of `indexed()` or `copied()` over a move-only cursor has no `iter()`
  ([Iteration adapters](docs/design.md#iteration-adapters)); calling it aborted, and is now
  `L0363`. Upgrade by stepping the iterator with `next()`.
- A `hook(copy)` takes its allocator by value; `inout` or `move` is `L0488`. A generic
  `hook(drop)` or `hook(copy)` at file scope is `L0488` as outside an inherent `impl` block, and
  so is a lifecycle hook with `$` parameters of its own in a generic record's block, whether or
  not the record is instantiated ([Lifecycle hooks and resource
  types](docs/design.md#lifecycle-hooks-and-resource-types)). Upgrade by writing
  `allocator: Allocator`, moving the hook into the record's `impl` block, and removing its own
  `$` parameters.
- A local declared `x: T = ---` that a `move` or `drop` ended on any path is `L0500` where it is
  read, until an assignment ([Owners and `drop`](docs/design.md#owners-and-drop)); the unsafe
  initializer hid the error. Upgrade by assigning the local before reading it again.
- A comparison operator (`==`, `!=`, `<`, `<=`, `>`, `>=`) or `operator(in)` returns exactly
  `bool` ([Operator declarations](docs/design.md#operator-declarations)); a distinct boolean is
  `L0416`. Upgrade by returning `bool` and converting at the use, as `Flag(x in set)`.
- A bare `where I(T)` bound grants only the method that met each slot, not every overload of
  that name in the interface's package ([Interface bodies](docs/design.md#interface-bodies)).
  Upgrade by calling another overload through a name ordinary lookup sees, or by making it
  public.
- An interface that composes one interface twice with different arguments, such as
  `A(Self, int); A(Self, bool)`, has two slots of one name, so its applications do not hold
  ([Interface bodies](docs/design.md#interface-bodies)); a `dyn` view of it dispatched to the
  first. Upgrade by naming the slots differently or composing one application.
- A map key's `hash` takes its seed by value; `seed: inout uint` is `L0586`
  ([Maps](docs/design.md#maps)). Upgrade by taking `seed: uint`.
- `-emit-ll` beside another inspection action, such as `-parse-only` or `-check-layout`, is a
  usage error, exit 2 ([Inspecting a compilation](docs/compiler-guide.md#inspecting-a-compilation));
  it was ignored. Upgrade by dropping one of the two; `-emit-ll -test` still writes the test
  module.
- `m[key]` names the element where a map stores it in every position, as a dynamic array's index
  does ([Maps](docs/design.md#maps)). Only an assignment target and `&m[key]` were places; any
  other use read the stored element as a temporary. `v := m[key]` copied a managed element
  bitwise, without its `hook(copy)`, and both the copy and the map dropped it;
  `m[key].method()` and an argument `f(m[key])` dropped the stored element when the statement
  ended; and `switch (m[key])` consumed a payload the map still held. A read now copies as any
  place's does, so it warns `L0507` for an element that may allocate and is `L0503` for a
  move-only one, and a switch borrows the element
  ([Switch ownership](docs/design.md#switch-ownership)): a payload binding names the stored
  payload, at run time and in compile-time evaluation, `&mut` binds it writable, and moving out
  of it is `L0690`. Upgrade by writing `.clone()` where the copy is meant, and by taking a
  move-only element out with `remove` or reaching it in place through `find`:

  ```
  handle := handles[id];                          // before: dropped twice
  switch (handles.remove(id)) {                   // after: the map gives it up
  case .some(handle): use(move(handle));
  case .none:
  }
  ```
- A `hook(drop)` declared `-> !` is `L0488` on any record
  ([Lifecycle hooks and resource types](docs/design.md#lifecycle-hooks-and-resource-types)). A
  concrete record accepted one, while a generic record with an inferred receiver already
  reported it; the fields are dropped after the hook returns, so one that never returns drops
  none. Upgrade by removing `-> !`, and where the hook guards a value that must be consumed,
  panic only for one that was not:

  ```
  release :: hook(drop) proc(self: inout Job) -> ! { panic("unfinished"); }                 // before
  release :: hook(drop) proc(self: inout Job) { if (!self.done) { panic("unfinished"); } }  // after
  ```

- `exchange(inout item.field, value)` on a field reached through a `@(packed)` struct is
  `L0614`, as any other `inout` use of one is ([Exchange](docs/design.md#exchange),
  [`@(packed)`](docs/design.md#packed)); the destination was checked only for being writable.
  An `or_return` in a procedure whose result is `inout` is `L0429`
  ([or_return operator](docs/design.md#or_return-operator)): the bare form was accepted and
  stored a union value in the slot that holds the result's address. Upgrade: copy the packed
  field to a local, exchange that, and assign it back; and write the failure's `switch` where
  an `inout` result has to leave early.

### Added

- Linux x86-64 is a target: `lokec` built on Linux makes executables, test builds and ELF
  objects for a C host, with the System V C ABI at the foreign boundary, a `main` entry, DWARF
  for `-g`, and a runtime built for glibc. A directory's or an extensionless file's executable
  defaults to `<input>.out`, an executable ignores `SIGPIPE`, and `core:thread` runs on
  pthreads, binding them with glibc's own types, so a program may bind them too.
  `io.from_native_code` maps `errno` values; `core:os` reads and changes the environment
  through glibc, under a runtime lock its own calls and the CPU dispatch check share, and the
  working directory, and reads the executable's path from `/proc/self/exe`; `core:path` follows Linux's rules, with `/` the only
  separator and no volumes; and a thread waiting on a `sync.Once` sleeps on a futex.
  `core:fs` works on Linux: it passes paths to the kernel unnormalized, so `..` after a link
  leaves the link's target, locks with `flock`, flushes the directory after a rename, reads
  a link as a `Directory` when it leads to one (and reports a target it cannot examine as an
  error), and never lets a directory replace another
  ([`core:fs`](docs/standard-library.md#corefs)).
  `core:process` works on Linux: it searches `PATH` split at `:` for an executable regular file,
  passes arguments unquoted, keeps environment names' case, gives the child no descriptor but
  its three standard ones and `SIGPIPE` at its default, reports a child that cannot start as a
  `spawn` error, and gives an exit code or a negated signal number as the status
  ([`core:process`](docs/standard-library.md#coreprocess)).
  `-target=windows-amd64|linux-amd64` names the target; only the host's own is supported, and
  another is refused before any file is written ([Targets](docs/compiler-guide.md#targets)).
  `core:term`'s raw mode works on Linux: it sets termios, keeps only Ctrl+C's signal, restores
  the terminal on `SIGHUP`, `SIGINT`, `SIGQUIT` and `SIGTERM` before the signal ends the
  process, and decodes keys from UTF-8, control characters and escape sequences, with xterm's
  modifiers ([Raw mode and key events](docs/standard-library.md#raw-mode-and-key-events)).
  `core:time`'s system zone works on Linux: it is the zone `TZ` names, as a TZif file or a
  POSIX TZ string, or without `TZ` the one in `/etc/localtime`, read as glibc reads them, and
  UTC when they name none; an offset with seconds rounds to the nearest minute. A set-user-ID
  or set-group-ID program reads only the system's zone files, as glibc allows
  ([Time zones](docs/standard-library.md#time-zones)).
  A `-g` program's panic prints the Loke call stack on Linux, inlined calls included, as on
  Windows: the runtime reads the DWARF in the executable itself, so a stripped executable
  prints the report line alone.
  `core:math/repro` is certified on Linux x86-64: its results are the same bits as on Windows
  x64, checked in CI against the oracle, at every optimization and CPU level, and by the
  lockstep example's hashes ([`core:math/repro`](docs/standard-library.md#coremathrepro)).
- lldb formatters for `-g` builds on Linux, `editors/lldb/loke.py`, which the release ships:
  loaded with `command script import`, they show a string's text, a slice's and a dynamic
  array's elements, a map's entries, the value a `dyn` points at, and a union's active variant
  ([Targets](docs/compiler-guide.md#targets)).
- A release includes a Linux x86-64 bundle, `loke-vX.Y.Z-linux-amd64.tar.gz`, beside the
  Windows zip. It is built on Ubuntu 22.04 and needs glibc 2.35 or later and Clang 18 or later,
  with lld to link an optimized build's runtime as bitcode
  ([Supported platforms](docs/releasing.md#supported-platforms)). The readme, the compiler
  guide and the getting-started tutorial cover Linux, and the tutorial on calling C imports
  the C library on either platform. `test-all.ps1`, `bundle.ps1`, `check-citations.ps1` and
  `perf.ps1` run under `pwsh` on Linux, and CI runs the full gate there.
- `-print-toolchain` prints Clang's `--target` among its `flag=` lines, and the libraries a link
  adds as `link=` lines, so a C host links with what the compiler reports.
- `@(concurrent_regions)` on a parameter promises that the argument's allocator regions accept
  concurrent use, so a procedure may share storage it was given
  ([`@(concurrent_regions)`](docs/design.md#concurrent_regions)). A helper lent a queue could
  not send what the queue held (`L0726`), and a procedure given an allocator or a slice of slots
  could not use it from two tasks (`L0732`), since a received region may be an arena. Each call
  checks the promise: an argument in a local provider's region, the one an arena lent `inout`
  provides included, in one the caller received unmarked, or in one the checker cannot name, as
  an allocator held in a global record or container is, is `L0758`. The attribute is part of the
  procedure type, and misplaced it is `L0757`. A `call` method whose `self` carries it does not
  meet a `dyn proc` view, which states nothing of its receiver (`L0444`). A task no longer
  reserves the regions of a `@(cross_thread)` parameter either, which every call checked
  already. A `spawn` statement checks a marked parameter of its call, and `thread.spawn`'s
  entry type is now `proc(@(concurrent_regions) value: move T)`, which its checked argument
  meets, so a worker that marks the parameter its state arrived through may reply with what the
  state holds instead of a copy. An unmarked entry is passed as before.

  ```
  send_all :: proc(send: ^thread.Sender(Job), @(concurrent_regions) queue: inout [dynamic]Job) {
      for (case .some(job) = queue.pop()) { _ = send.send(move(job)); }
  }
  ```
- `math.count_ones`, `leading_zeros`, `trailing_zeros`, `bit_width`, `reverse_bits`,
  `rotate_left`, and `rotate_right` take a `Simd(T, N)` of integer lanes and answer lane by lane,
  in a vector of the same type
  ([Lane-wise bit operations](docs/standard-library.md#lane-wise-bit-operations)). A vector was
  `L0738`. A rotation's count is a vector too, which a scalar of the lane type splats to, and
  constant operands give a constant vector:

  ```
  bytes := simd.from_array(block);                     // `block: [16]u8`
  set := simd.reduce_add(math.count_ones(bytes));      // at most 128, which a `u8` lane holds
  mixed := math.rotate_left(state, 13) ~ state;        // `state: Simd(u32, 8)`
  ```
- `slice.flatten(rows)` and `slice.flatten_mut(rows)` view the elements of nested fixed arrays as
  one slice over the same storage ([Flat views of nested
  arrays](docs/standard-library.md#flat-views-of-nested-arrays)). `[4][4]f32` slices to its rows,
  so its 16 elements had no checked `[]f32`, and `core:math/dense` could view a fixed matrix only
  through a copy. The view borrows what the rows borrow:

  ```
  grid := [2][3]int{{1, 2, 3}, {4, 5, 6}};
  flat := slice.flatten(grid);                                                  // [1, 2, 3, 4, 5, 6]
  view := dense.View(f32).from_column_major(slice.flatten(matrix.columns), 4, 4);
  ```
- An interface file and a hover say what the compiler inferred of a public procedure and its
  signature does not show, in `// inferred:` lines above it
  ([Inferred lines](docs/compiler-guide.md#inferred-lines)): what its result borrows, which
  allocator backs it, and whose package state a call writes.

  ```
  // inferred: result borrows `path`
  base :: proc(path: string_view) -> string_view ---;

  // inferred: result is backed by `allocator`
  clean :: proc(path: string_view, allocator: Allocator = mem.default_allocator()) -> string ---;
  ```

  A generic procedure and one inside a `when` get none. The lines report the current body and
  are not a compatibility promise. The bundled packages' `api.loki` files carry them, and a
  project's own are stale until `lokec <dir> -api` rewrites them.
- `string_view.from_utf8_prefix(bytes)` borrows the longest prefix of a byte slice that is valid
  UTF-8 ([string type conversions](docs/design.md#string-type-conversions)). It cannot fail, and
  its length is the offset of the first invalid sequence, so a caller can report where bytes stop
  being text, or keep a sequence cut off by the end of one piece of input for the next, without
  a decoder of its own:

  ```
  text := string_view.from_utf8_prefix(bytes);
  if (text.len() != bytes.len()) { return .err(Error{.Invalid_Utf8, text.len()}); }
  ```

- `x.allocator()` on a `[dynamic]T` or a map returns the allocator it allocates from, or the
  default one an unbound container would bind ([Dynamic arrays](docs/design.md#dynamic-arrays)).
  The handle borrows the provider's control block, as the provider's own `allocator()` does,
  and is in `x`'s region, so a container that replaces its storage can build the new one from
  it. `container.Deque` no longer keeps its own copy.

- A [union argument expansion](docs/design.md#union-argument-expansion) takes arguments before
  it: `update(inout model, ..event)` passes them in every variant's call, with the payload
  under its label after them. It was `L0371`, "a union argument expansion is the call's only
  argument"; the expansion is now the call's last argument. The operand is still evaluated
  first, then the selected call's arguments.

  ```
  update :: proc{on_key, on_click, on_quit};
  on_key :: proc(model: inout Model, key: rune) -> bool { ... }

  running := update(inout model, ..event);
  ```

- An `impl` may apply a [parametric alias](docs/design.md#parametric-aliases) to `$` names where
  the alias stands for a generic `struct` or `union`: `impl Io_Result($T)` for
  `Io_Result :: Result($T, Io_Error)` gives its members to every `Result(T, Io_Error)` and to
  no other `Result`, as `impl Result($T, Io_Error)` written where the alias is declared would.
  It was `L0746`, which now reports only an alias over another shape, such as `[$N]u8`. One
  application, `impl Io_Result(int)`, is a block of the same kind, so it specializes a wider
  block on `Result` whichever is written first.

- `json.Value`, `json.Array`, and `json.Object` have `offset`, the byte offset of the value's
  first byte in the input ([Documents and values](docs/standard-library.md#documents-and-values)).
  Only an `Access_Error` carried one, so a reader that found a value well formed but wrong, such
  as a name another entry already has, had no place to report; `json.position` turns it into a
  line and column.
- `thread.Sender` has `send_urgent` and `try_send_urgent`: an urgent item is received before
  every ordinary one, and urgent items in the order sent
  ([Channels](docs/standard-library.md#channels)). Both kinds fill the channel's one capacity,
  so an urgent send waits for room as `send` does. Workers that take urgent jobs first needed
  two channels and a wake protocol between them.
- `variant.make(payload)` builds the variant a `meta.Variant` describes, in the union it was
  reflected from ([Compile-time reflection](docs/design.md#compile-time-reflection)), so generic
  code maps one union onto another by label: in an expanded case over the source, a static
  `foreach` over `variants_of(To)` returns `target.make(payload)` where the labels match. A
  payloadless variant takes a `Unit`.
- An enum member written `_` reserves a representation and declares no variant
  ([Enumerations](docs/design.md#enumerations)): it takes a number as a variant would, no
  variant may repeat it, and `values()`, `from_int`, a `switch`, and reflection leave it out,
  so `enum u8 { Read, _, Write }` retires 1. The compiler already treated one so; it is now
  specified and tested.

### Changed

- A mapper after `or_return` is specified as the call it is: `failure(error)`, with the error
  as an owned argument ([The failure operand](docs/design.md#the-failure-operand)). The rule
  asked for a `Callable(C, proc(error: move E) -> F)`, which the compiler never required, so a
  mapper that only reads the error, a generic one, and one with defaulted parameters after the
  error were accepted against the specification. They are now what it says; the compiler is
  unchanged ([reasons](docs/comments.md#the-failure-operand-of-or_return)).
- An import cycle closed by a `sort` member or a `parallel` block, which depend on `core:slice`
  and `core:thread` without an import, is reported at that member or keyword. `L0330` had no
  location there, and its note read "`mem` imports `slice` here" for a package with no such
  import ([An implied package is bound from syntax](docs/comments.md#an-implied-package-is-bound-from-syntax)).
- A file with many `sort` members or `parallel` blocks in a file-scope `when` branch that is
  not selected no longer takes time in proportion to their number times the file's
  declarations: 20,000 of each took 0.83 s and take 0.26 s.
- A constant `Enum.from_int`, the evaluator's, and a `switch` over an enum find a member by
  its representation in one index built with the enum; the first two scanned the members and
  each switch built an index of its own. An enum of 16,000 members with a constant lookup of
  each compiles in 0.4 s, from 7 s.
- A `break` or `continue` in a `when` branch of a static `foreach` over an empty iterable is no
  longer reported ([Static `foreach` expansion](docs/design.md#static-foreach-expansion)): an
  expansion that selects the branch reports it, and there is none. The condition was decided
  from the header's scope, which read an outer declaration for a name the body declares
  again. One outside every `when` is still `L0455` whatever the iterable holds.
- A `thread.Channel` notifies one waiting receiver for an item sent and one waiting sender for
  an item taken, and a `thread.Pool` one idle worker for a task spawned
  ([Channels](docs/standard-library.md#channels), [Pools](docs/standard-library.md#pools)).
  Each notified every waiting thread, so a job sent to fifteen idle workers woke all fifteen: 4,000
  bursts of 32 small jobs now take 0.12 s there, from about 0.28 s. A channel of capacity one
  with several tasks on a side is slower, since every item now passes through a thread just
  woken; give such a channel a capacity of two or more
  ([A channel keeps its own queue and wakes one waiter](docs/comments.md#a-channel-keeps-its-own-queue-and-wakes-one-waiter)).
- `-g` names a union's variants: its tag is the enumeration `<name>$variant`, so a debugger
  shows the active variant by name where it showed a number, and its payload is the union
  `<name>$payload`.
- A slice of an array reached through a pointer borrows only its range when the bounds are
  constants, as a slice of a named array does
  ([Places and overlap](docs/design.md#places-and-overlap)), so `p^[mut 0:2]` and `p^[mut 2:4]`
  may be live at once, and a write to `p^[3]` is allowed beside the first. Each borrowed the
  whole array, and the second was `L0641`.
- `lokec -fmt` indents the later values of a statement wrapped after a comma, as in `x, y :=`
  over `1,` and `2;`, one level deeper, where the last went back to the statement's level. A
  block after a header or signature that spans lines, `if (a &&` over `b) {`, indents from the
  line its statement began on, so its `}` lines up with the `if`; its contents went one level
  deeper than the header's last line, and its `}` sat there too. That holds for a header that
  begins inside a block opened on its line, `if (a) { if (b &&`, and across a result list that
  opens on the line closing the parameters. A literal's `{` on a continued line indents its
  items from that line, as a `(` does; they sat at the statement's level, and its `}` above it
  ([Formatting](docs/comments.md#formatting)).
- Compile-time integers start with room for 3 digits rather than 32, which lowers an `-emit-ll`
  run's peak memory by about 2 MB: 91 MB for `bench/dense.loke`, from 93.
- The default allocator takes `malloc`, `realloc`, and `free` for an alignment up to 16, which
  `malloc` already gives on x64 Windows, and `_aligned_malloc` only above it, as a
  `Simd(f32, 8)` needs. A dynamic array grown to 100 elements 200,000 times takes 107 ms at
  `-opt=speed`, from 213 ms, and 4 million live boxes 344 ms, from 407 ms.
- Generated formatting writes text through a procedure in the program's own module rather than
  the runtime's, so LLVM inlines it and a formatter whose writer is known calls the sink's
  `write` directly: formatting a 256-member `container.Enum_Array` is about 12% faster. LLVM
  does not inline that call as it inlines `writer.write(", ".bytes())`, so with a sink whose
  `write` is a few instructions, `fmt.format_to(writer, ", ")` still costs one call more.
- The lexer compares a word only with the keywords that share its first letter, and an
  operator only with those that share its first byte, and checks source text for UTF-8 with no
  decoding for ASCII. Parsing a 3 MB file takes 98 ms, from 111 ms, and checking
  `examples/corpus_runner.loke` 2–5% less.
- A provider-backed [`mem.Arena`](docs/standard-library.md#coremem) or `mem.Scratch` asks its
  parent for blocks that double in size, up to 1 MiB, as the runtime's own comment said it did.
  Each block after the first stayed at 4 KiB, so an arena that grew to a megabyte asked its
  parent about 250 times. A request the parent refuses halves while it still fits. In a 32 KiB
  fixed parent, a child arena now serves 26 one-KiB allocations rather than 21.
- Text `==` and `!=` compare the lengths before the bytes, and the bytes with `memcmp`, which
  LLVM folds against a literal; a `map[string]V` probe compares its keys the same way. At
  `-opt=speed`, 200 million comparisons of a word with `"loke"` take 0.3 to 0.7 s, from 1.2 to
  1.9 s. The orderings `<`, `<=`, `>`, and `>=` are unchanged.
- Text runs faster at `-opt=speed`. `for r in text` decodes an ASCII byte in place and calls the
  runtime only for a longer code point: 100 passes over a mostly ASCII megabyte take 85 ms, from
  223 ms. `rune_count()` counts eight bytes at a time, 4 times faster. A string's `hash` takes
  eight bytes a step, so a `map[string]V` lookup with 24-byte keys is 30% faster and with
  64-byte keys about twice as fast; hash values of text differ from earlier builds, as nothing
  promised them. A chain such as `a + b + c + d` allocates once, with no string for each `+`:
  2 million such joins take 123 ms, from 360 ms. The runtime's `loke_rt_v1_string_concat` takes
  an array of operands
  ([Version policy](docs/releasing.md#version-policy): runtime symbols may change).
- A value over 128 bytes, rather than over 4096, is passed and returned by address and kept in
  storage shared between full expressions, as larger ones were. LLVM no longer copies a
  mid-sized record through registers: `bench/geometry.loke` runs 6% faster and is 5% smaller;
  no other benchmark changed.
- An integer literal that fits 64 bits is read without the big-integer library, so a table of
  10,000 hexadecimal `u64` literals checks in 9 ms rather than 12.5.
- Formatting a record writes the text before each field to the sink in one call, `Point{x = `
  and then `, y = `, and a union variant its name and `(` in one: 2 million records and unions
  formatted to a sink of the program's own take 0.38 s at `-opt=speed`, from 0.45 s.
- A constant that is all zero bits is written as one LLVM `zeroinitializer`, also when it holds
  a `@(packed, align=N)` record or a union at a payloadless variant such as `.none`, and the zero
  value of a large record or array is no longer spelled element by element first. At
  `-opt=none`, `s: Storage = {}` of a 46 KB record holding a packed one is set with memset rather
  than copied from a 46 KB constant in the executable. An interface applied to the same types
  again is answered from the first check that held. Together the front end takes 9% less time
  on `bench/geometry.loke`, 7% on `bench/dense.loke`, and 4% on `examples/corpus_runner.loke`.
- A program with a `parallel` statement, its own or one in a package it imports such as
  `core:process` or `core:math/dense`, checks faster: the summaries a block's checks read are
  built only for the procedures those checks reach, 58 of the 1074 in `bench/dense.loke`, rather
  than for every one. An `-emit-ll` run of `bench/dense.loke` takes 325 ms, from 384, and one of
  `examples/corpus_runner.loke` 245 ms, from 280.
- A switch over a union of more than 128 bytes in a place, through a packed record or not, reads
  its tag where the place stores it, rather than copying the whole union first. At `-opt=none`,
  2 million switches over a `union { data: [8192]u8, code: int }` take 24 ms, from 322 ms;
  `-opt=speed` already removed the copy.
- A map grows once it is three quarters full rather than seven eighths, so a lookup of a missing
  key visits about 8 slots rather than about 32: at `-opt=speed`, a miss in a nearly full map of
  917,000 integers takes 18 ns, from 64 ns, and one in a map of 57,000 strings 37 ns, from 77 ns.
  A map whose length falls between three quarters and seven eighths of a power of two takes
  twice the slots it did, and building it pays one more growth; its `cap()` is three quarters
  of its slots.
- The runtime no longer exports `loke_rt_v1_alloc_zeroed`, `loke_rt_v1_dyn_bind`, or
  `loke_rt_v1_map_bind`, which generated code never called and `loke_rt.h` no longer declares
  ([Version policy](docs/releasing.md#version-policy): runtime symbols may change).
- An index range in an array literal copies its value into every slot
  ([Fixed arrays](docs/design.md#fixed-arrays)). `[3]Tag{0..<3 = tag}` copied `tag` into the
  first slot and cloned the others from that copy, which a copy hook that does not return its
  source's value could tell. A temporary still goes to the first slot as it is. A range of
  several slots is written to copy, so it no longer gets the copy-cost warning `L0507`
  ([Copy-cost diagnostics](docs/compiler-guide.md#copy-cost-diagnostics)).
- [`slice.pop_heap`](docs/standard-library.md#heaps) follows the preferred child to a leaf and
  climbs back, which is about half the comparisons of stopping on the way down, and
  `Priority_Queue.pop` and the heap sort `sort_by` falls back to gain with it. Draining a heap
  of a million `string` keys took 906 ms and takes 674 ms at `-opt=speed`; `int` keys take what
  they did.
- The IR names an anonymous record or union with many members by a digest of them, not by
  every label. Widening one anonymous union of 4,000 alternatives into another wrote 382 MB of
  IR and took 6.7 s; it now writes 1.2 MB in 0.25 s.
- A procedure returning a struct over 4096 bytes builds a returned literal in its caller's
  storage, and a literal copies a large field straight from the place it names. Returning
  `Big{tag, payload^}` for `Big :: struct { tag: int, payload: [8192]u8 }` zero-filled 8,200
  bytes and copied the payload twice, even at `-opt=speed`; it now stores the tag and copies
  the payload once. A literal that supplies every field is no longer zero-filled first.
  Destructuring a large place reads only the fields it keeps: `tag, _ := p^` copied the whole
  record to read one field.
- A value parameter over 4096 bytes reads the copy its caller passes, rather than copying it
  again into storage of its own
  ([Parameter semantics and ABI lowering](docs/design.md#parameter-semantics-and-abi-lowering)).
  Passing a 5008-byte record to a procedure whose `defer` takes its address copied it twice,
  even at `-opt=speed`; it is now copied once. A pack built from spreads keeps its write
  position in registers, and a call that writes every argument no longer gathers bindings
  for defaults it does not run.
- A `[dynamic]T` whose elements copy as bytes grows through its allocator's resize, so it can
  extend its block in place. In a 256-byte `mem.Arena.from_buffer`, an array of 64 `u8` at
  capacity 64 refused `try_append(9)`, since growth asked for a second block while the first
  was still held; it now grows to capacity 128. At `-opt=speed`, appending 100,000 `int`s one
  at a time, 200 times, takes 118 ms on the default heap, from 195. `insert` shifts the tail
  once instead of rotating it into place.
- A union's tag is read where the union is stored, and only the active payload is copied.
  Printing a union over 4096 bytes, such as `union { data: [8192]u8, code: int }`, copied all of
  it twice before testing the tag, and comparing, hashing, widening, `or_else`, `or_return`, and a
  type switch each copied it once more. Widening also copied a large payload through a
  temporary. A generated `try_clone` builds a `Result` whose outcome it knows without a branch.
- A `foreach` over a [range](docs/design.md#ranges) tests once whether it is empty, then
  compares each value with the last before stepping, counting down under `reversed()`. A step
  compared the value with both ends, which `-opt=speed` kept: a wrapping sum over a run-time
  `lo ..= hi` of `i64` was a vectorized loop with a two-test scalar tail, and is now a
  closed-form expression.
- A reset through an `@(allocator_reset)` parameter no longer counts an owner the default
  provider backs as live in the region being reset ([Allocator regions and region
  provenance](docs/design.md#allocator-regions-and-region-provenance)). No call may hand such a
  parameter the default provider, so nothing resets its region, but `free_all(scratch)` was
  `L0537` while a `[dynamic]int` built with `mem.default_allocator()`, or left unbound, was
  live, and so was returning one past a deferred reset. An owner built with another received
  allocator still blocks the reset, since two parameters may name one region.
- A generic record's bare `where` bounds grant the members of its `impl` blocks what they grant
  its fields ([where clauses](docs/design.md#where-clauses)). A method of `impl Lu($T)`, where
  `Lu :: struct($T: type) where linalg.Scalar(T)`, names `T.Real` and calls its slots without
  restating the bound, in its signature, its own bounds, and its body
  ([reasons](docs/comments.md#a-records-bounds-reach-its-impl-members)). `core:math/dense`'s
  methods drop the ten bounds that repeated their record's.
- An `or_else` whose fallback leaves or never returns is a statement
  ([Statements](docs/design.md#statements)): `queue.try_append(job) or_else panic("full");` and
  `found or_else return;` were `L0313`, "this expression statement has no effect".
- A fixed-array, slice, or record literal's parts reuse the frame slots of large temporaries,
  as a `[dynamic]T` or map literal's do. `[40]u8{first_of(large(0)), ...}` over a 5000-byte
  argument kept 40 such slots, and a literal of 300 overflowed the stack; it keeps one.
- A member of a record or enum with 32 or more is found by name through an index: a `switch`
  naming each of an enum's 40,000 members takes 1.6 s in the front end, from 10.
- `-opt=speed` also unswitches loops, as `-opt=aggressive` already did
  ([reasons](docs/comments.md#-optspeed-unswitches-loops)). A checked index such as
  `out[i + j*n]` in a loop over `i` left a branch on the overflow of `j*n` in the loop, which
  kept it from vectorizing: eight products of 256 by 256 matrices written over plain slices
  take 32 ms, from 94. Loop-heavy programs build up to 14% slower and may grow, by 13% for
  `examples/game_of_life`; most build within 3% of before, at the same size.
- `sync.Lazy.get` on a value already made sets up no `defer`: 8,000,000 calls take 5.5 ms at
  `-opt=speed`, from 25.
- [`time.tick_now`](docs/standard-library.md#coretime) scales a counter that ticks every 100
  nanoseconds, as Windows 10's and 11's does, without dividing: 10,000,000 readings take
  165 ms at `-opt=speed`, from 360.
- A borrow of a call's large result, such as the receiver in `large(i).first()`, uses the slot
  the call wrote it into. The result was copied into a second temporary first, so each such
  call of a 5000-byte record copied 5000 bytes and kept two slots in the frame.
- [`unsafe.transmute`](docs/design.md#unsafetransmute) of a place larger than 4096 bytes copies
  it once into a new local and twice into an assigned place, from three times, and
  `unsafe.forget(move(x))` no longer copies `x` before clearing it. A cast between two register
  types is one instruction whatever their kinds, so `unsafe.transmute(typeid, x)` of an `f64`
  no longer goes through the stack.
- Generated code with thousands of integers checks faster. A `switch` over 40,000 constants at
  or above 2^63, as half of all 64-bit hashes are, takes 0.6 s in the front end, from 8.2: a
  repeated case past `i64` was found by comparing with every earlier one. An enum of 40,000
  such members with a `switch` naming each takes 2.4 s, from 60, and declaring any enum of
  40,000 members 0.9 s, from 2.0.
- Calls of a procedure group whose candidates are generic use less compiler memory: which of
  two is the more specialized is decided once, not at every call. A body of 20,000 such calls
  peaks at 493 MB, from 719.
- `values.sort()`, `values.reverse_sort()`, `slice.sort`, and `slice.reverse_sort` are up to
  twice as fast: each is `slice.sort_by` with the element's `<` called directly, where they
  reached the runtime's C introsort through an indirect call per comparison. At `-opt=speed`,
  filling and sorting 32,768 scattered `int`s 65 times takes 113 ms, from 230, and the same for
  a 32-byte record with its own `<` 129 ms, from 224. The runtime no longer has a sort.
- An expression requirement, such as `Ordered`'s `<` or `Numeric`'s `+`, is met by a private
  operator of a type no importer can name, a private type or any in a `package main`, and the
  generic instance it admits calls that operator ([Interface bodies](docs/design.md#interface-bodies)),
  as a slot is already met by such a type's private method. `slice.sort` on a `package main`
  type with an unmarked `<` was `L0444`.
- `-g` describes file-scope variables, so a debugger shows each with its type. One is named as
  its package's procedures are, `core:log.selected`, and a root package's by its own name
  ([Common options](docs/compiler-guide.md#common-options)).
- `unsafe.transmute` of an aggregate place, such as an array to a `Simd` vector, reads the place
  where it is rather than copying it to the stack first.
  [`simd.from_array` and `simd.to_array`](docs/standard-library.md#coresimd) are now such
  transmutes, and as fast as the compiler intrinsic they replace.
- A generic type applied to an enum constant is named by the member in diagnostics, `typeid`, and
  reflected names: `Endian(u32, Order.Big)`, where it was `Endian(u32, 1)`.
- UTF-8 validation reads a run of ASCII eight bytes at a time, in `string.from_utf8`,
  `string_view.from_utf8`, `unsafe.string_view`, and everything built on them. At `-opt=speed`,
  128 MiB of ASCII validates in 8 ms, from 64, and text with one two-byte character in 64 bytes
  in 18 ms, from 65. Text that is all multi-byte sequences takes what it did, and words of
  two-byte characters between spaces 3% longer.
- [`json.parse`](docs/standard-library.md#coreencodingjson) finds the offset of invalid UTF-8 in
  the pass that validates the input, where a failed validation decoded the input again, and
  `Number.to_i64` and `Number.to_u64` no longer read a number's spelling for a point or an
  exponent before converting it. At `-opt=speed`, parsing a 1.9 MB array of integers takes
  5.7 ms, from 6.4, and converting its 200,000 numbers 7.0 ms, from 8.7.
- A `spawn` in a [`parallel (&pool)`](docs/standard-library.md#pools) block queues its task
  frame itself rather than a node allocated for it, and a worker takes and finishes a task
  under one lock hold. At `-opt=speed`, 1,000 blocks of 128 tiny tasks take 31 ms, from 50,
  with one worker, and 89 ms, from 115, with four.
- [`slice.sort_by`](docs/standard-library.md#sorting-slices) is an introsort written in Loke,
  sharing selection's pivot and partition and falling back to the heap procedures, rather than
  a runtime routine reached through a compiler bridge. The comparator is called directly, so
  at `-opt=speed` 65 sorts of 32,768 scattered `int`s take 144 ms, from 254, and of 32-byte
  records 119 ms, from 290. `sort_by` now also runs during
  [compile-time evaluation](docs/design.md#compile-time-procedure-evaluation), where it was
  `L0341`.
- [`slice.select_nth_by`](docs/standard-library.md#partitioning-and-selection) and
  `select_nth` find the first or last rank in one scan of `n - 1` comparisons and one swap, as
  `min` and `max` do. At `-opt=speed`, 65 selections of either end of 32,768 `int`s take 1.5 ms,
  from 12.5.
- [`simd.reduce_add`](docs/standard-library.md#coresimd) over `u8` or `u16` lanes adds them at
  twice their width and checks for overflow once, on the total, rather than lane by lane; it
  panics for the same vectors as before. `simd.any` and `simd.all` fold the mask's lanes as bits.
  At `-opt=speed`, 12 million rounds of a 32-lane `u8` sum and a 16-lane `any` and `all` take
  85 ms, from 139.
- A fixed-buffer [`mem.Arena`](docs/standard-library.md#coremem) needs 96 bytes rather than
  128, and keeps 32 more of them for allocations. After a reset, a provider-backed arena sizes
  its next block for the request at hand rather than for the largest block it held before the
  reset, so a child arena in a 48 KiB fixed parent that allocated 20,000 bytes, reset, and then
  allocated 5,000 asks the parent for 8 KiB rather than 32, leaving it room for 16,000 more.
- [`io.copy`](docs/standard-library.md#shared-io-contract) given a `buffer` no longer reserves
  and zeroes its own 4 KiB fallback buffer as well.
- [`Directory_Reader.next`](docs/standard-library.md#filesystem-operations) decodes each name
  into one reused buffer, through the new
  [`utf16.decode_into`](docs/standard-library.md#coreencodingutf16), rather than into a new
  `string` per entry, and skips `.` and `..` before decoding them. At `-opt=speed`, 200 walks of
  a 5,000-entry directory take 1.9 s, from 2.4.
- Printing an integer writes its digits straight into place and divides in 64 bits once the
  value fits, and [padding](docs/standard-library.md#corefmt) writes its fill in runs of up to
  32 bytes rather than a byte at a time, so a custom sink receives fewer, longer writes of the
  same bytes. At `-opt=speed`, formatting six million 64-bit integers takes 0.72 s, from 1.71,
  and padding 120,000 values to widths of 30 to 260 makes 0.76 million sink calls, from 16.4.
- [`endian.load` and `endian.store`](docs/standard-library.md#fields-of-a-byte-slice) assemble
  a field in one unsigned word, swap it once for a big-endian field, and bit-cast it to or from
  the integer or float, and [`endian.byte_swap`](docs/standard-library.md#coreendian) unrolls
  at compile time, so a default build has no loop or shift-count checks left in either. At
  `-opt=speed`, `bench/binary.loke` runs about 3% faster, with the same output.
- [`core:strconv`](docs/standard-library.md#corestrconv)'s integer parsers check each digit
  against a cutoff computed once per call rather than dividing for it. Results and errors are
  unchanged. At `-opt=speed`, three million parses take 65 ms, from 112, for short integers and
  162 ms, from 578, for ones of 16 to 34 digits.
- [`strconv.parse_f64`](docs/standard-library.md#corestrconv) is written in Loke and no longer
  calls the C library's `strtod` (rationale under
  [Standard-library API choices](docs/comments.md#standard-library-api-choices)). It consults no
  locale, nothing but its text can fail, and a constant may be initialized with it:
  `PLANCK :: strconv.parse_f64("6.62607015e-34") or_else 0.0;` was `L0341`. Up to 19
  significant digits take one multiplication by a tabulated power of five, the Eisel-Lemire
  algorithm; a longer spelling that it cannot settle is compared with a halfway point digit for
  digit. Results are the same correctly rounded values, but for the tie under **Fixed**. At
  `-opt=speed` a million numbers of a few digits parse in 36 ms, from 152, a million of 17
  digits in 62 ms, from 264, and 20,000 of 4,095 digits in 139 ms, from 353; a default build
  takes 220 ms, from 309, for the first. A program that parses a float carries a 10 KB table of
  those powers, and the front end takes about 11 ms longer for one that imports the package.
- [`core:strings`](docs/standard-library.md#corestrings) searches a one-byte needle or an ASCII
  rune with `memchr`, converts ASCII case in place in one copy of the text, builds `repeat` by
  doubling the written prefix, and trims trailing whitespace from the end instead of scanning the
  whole text. Results are unchanged. At `-opt=speed`, 1,000 byte and rune searches through
  240 kB take 7 ms, from 750; 100 `to_upper` calls on 240 kB of mixed UTF-8 take 25 ms, from
  132; ten 5 MB repeats of one byte take 36 ms, from 99. `strings.Lines_Iterator` is 16 bytes,
  from 24.
- [`strings.index_byte`](docs/standard-library.md#corestrings) searches with the C runtime's
  `memchr`, and [`cstrings.from_string`](docs/standard-library.md#corecstrings) uses it to look
  for a zero byte. At `-opt=speed`, converting 1,800 strings of 384 KiB takes 330 ms, from 540,
  and rejecting them for a zero at the end takes 21 ms, from 230. Short strings take as long as
  before.
- [`core:container`](docs/standard-library.md#corecontainer) is faster with no API change.
  `Small_Array` insertion moves each later element once rather than swapping the new one down,
  so filling 64 slots from the front takes a fifteenth of the time at `-opt=speed`. `Bit_Set`
  stores its members in an `Index_Set` and iterates a word at a time: walking a two-member set
  of a 1,024-member enum is over 100 times faster, and a full one 17% faster. `Bit_Set` and
  `Enum_Array` find a member's slot from its value when the enum counts up from zero, rather
  than searching the members: `contains` on a 1,024-member enum is about twice as fast at
  `-opt=speed` and five times as fast at `-opt=none`. Growing a wrapped `Deque` moves its
  elements about 25% faster. `Deque` insertion and removal move each element on the shorter
  side once rather than swapping, so pairs of them near the middle of a 736-element deque take
  two-fifths of the time at `-opt=speed`. A `Deque.try_append` of several copies that must grow
  makes them in the new ring before moving the elements in, so a failed copy no longer moves
  every element there and back.
  Reading an `Enum_Array` slot borrows the array rather than copying it, so a million reads of
  a 256-slot `Enum_Array(E, int)` take 81 ms, from 115, at `-opt=speed`, and about half the
  time at `-opt=none`. On an enum whose values do not count up from zero, `Bit_Set` and
  `Enum_Array` find a member's slot in half the time at `-opt=speed`.
  Index sets store and load their byte form a word at a time, so either takes about a fiftieth
  of the time on a 262,147-member set at `-opt=speed`, and an owner's `clear` zeroes its words
  directly, about ten times as fast there.
  A `Priority_Queue.retain` that keeps every element leaves the heap as it is rather than
  rebuilding it, so 32 such passes over a million integers take 77 ms, from 246, at
  `-opt=speed`.
  `Small_Array.append` writes behind the last element directly rather than through insertion,
  and formatting a `Small_Array` borrows it rather than copying all `N` slots.
- A [`core:checksum`](docs/standard-library.md#corechecksum) update no longer reverses the start
  value bit by bit each time it runs, so a default build checksums four million nine-byte
  pieces with `Crc32` in about a quarter of the time. The eight-byte path drops a branch per
  byte, and an optimized CRC-32, CRC-32C, or CRC-64/XZ of 1 GiB is 4-9% faster.
- A build compiles only what the program reaches. The compiler wrote every procedure of every
  package a program imports into its LLVM module, and clang compiled them all for the linker to
  drop; it now leaves out each one that nothing reaches from the entry point, an export, or a
  test. A default build of `examples/lexer.loke` takes 710 ms, from 1176, and its executable
  807 KB, from 1682; `bench/workspace`, several packages that call little of what they import,
  takes 330 ms, from 1166. A build at `-opt=speed` is 1-31% faster, and its executable the same
  size, since LLVM already dropped that code once it had read it. Unreached code is checked as
  before, so no diagnostic changes. `-emit-ll` writes the smaller module, and under `-g` a
  procedure nothing calls has no debug records, so a debugger cannot break in it or call it
  ([Common options](docs/compiler-guide.md#common-options)).
- A union value is copied a word at a time. The compiler described a union's storage to LLVM
  in bytes, so each copy of a `Result` or an `Option` moved its payload a byte at a time, and
  clang spent most of a build on those copies. The storage is now described in units of the
  union's alignment. `examples/lexer.loke` builds in 438 ms, from 747, and at `-opt=speed` in
  1315 ms, from 3310, to an executable of 216 KB, from 292; `examples/corpus_runner.loke` in
  627 ms, from 1099, and 2406 ms, from 4538. A program of numeric code, which copies few
  unions, builds 1-11% faster. No size, alignment, or layout changes
  ([Union layout](docs/compiler-architecture.md#union-layout)). The bytes after a union's tag
  are padding, which holds no value as a struct's holds none
  ([`unsafe.transmute`](docs/design.md#unsafetransmute)): unsafe code that read them through a
  pointer found zeros, and now finds whatever the storage held.
- A struct, array, or union copied from one place to another, or set to zero, is written to
  LLVM as a copy or a fill of its bytes, as clang writes one for C, where it was a value read
  whole and then written whole. `examples/lexer.loke` builds at `-opt=speed` in 916 ms, from
  1369, `examples/corpus_runner.loke` in 1478 ms, from 2477, and `examples/streaming.loke` in
  486 ms, from 1367; default builds of the first two take 398 ms, from 439, and 562 ms, from
  622, to executables 17% and 20% smaller. A program of numeric code builds as fast as before.
  A program built at `-opt=speed` runs as fast as before. One built without optimization can
  run slower where it copies many small values: `bench/geometry.loke` by 10%,
  `bench/containers.loke` by 5%. Unsafe code that copies between two places of one type
  sharing only some of their bytes, which a converted pointer can name, now has no defined
  result ([What is not checked](docs/design.md#what-is-not-checked)).
- The compiler writes a procedure into its LLVM module only once something reaches it, where
  it wrote every procedure and then dropped the unreached. The front end is up to 23% faster,
  9% at the median of the examples and benchmarks, and the compiler's peak memory 3-34%
  lower: a default build of `bench/linalg.loke` takes 472 ms, from 520, and
  `bench/workspace` 315 ms, from 342. The module defines what it did, with other numbers in
  the names of its temporaries. A foreign binding whose type differs from the compiler's own
  declaration of the same name is reported (`L0600`) only where the program reaches code
  that uses that declaration ([C runtime](docs/compiler-guide.md#c-runtime)).
- Checking is 6-12% faster, and `lokec -emit-ll` 4-9%: a procedure's borrow and region
  diagnostics come from the analysis that settles its result summary, where the compiler
  analyzed the procedure once more for them. The language server opens `bench/workspace` in
  336 ms, from 393. A program with a `parallel` statement is checked as before, and no
  diagnostic changes.
- The [standard logger](docs/standard-library.md#corelog) writes each record as three pieces,
  its `[Level] ` prefix, the message, and the newline, straight to the error stream rather
  than five through the formatter. At `-opt=speed`, 30,000 records to a redirected error
  stream take 0.25 s, from 0.41, with the same bytes.
- A call is neither a write nor a read of a [`@(synchronized)`](docs/design.md#synchronized)
  variable ([Global write effects](docs/design.md#global-write-effects)), whose package vouches
  for every access to it. A borrow of one live across a call that writes, reads, or borrows it
  again was `L0512`, so a logging sink could not pass a record on to `log.standard_logger()`,
  and two handles to the standard logger could not be in use together. What one body does to
  such a variable by name is checked as before, and a copy hook still may not write one.
- [`os.get_environment`](docs/standard-library.md#coreos-additions), `os.working_directory`,
  and `os.executable_path` read into a stack buffer first, so a short value needs no size query
  and no temporary heap buffer, and the runtime caches each [argument's](docs/standard-library.md#osargs)
  byte length at startup. At `-opt=speed`, 200,000 reads of a short environment variable take
  867 ms, from 1,641, and iterating a six-argument vector 700,000 times takes 320 ms, from 391.
- [`sync.Once`](docs/standard-library.md#atomic-operations-and-once) is faster with no API
  change. Finishing a `Once` or a `Lazy(T)` that no thread waited on no longer takes the
  process-wide lock or wakes the threads waiting on every other one: at `-opt=speed`, a first
  `do` on each of 100,000 takes 2.1 ms, from 2.8, and 2.2 ms, from 64, while seven threads wait
  on another. A `do` on a completed `Once` sets up no `defer`, so 800,000 take 1.5 ms, from
  3.2. It still needs no new link library.
- [`process.spawn`](docs/standard-library.md#coreprocess) and the calls built on it make fewer
  scratch allocations: the program path, the command line, and each environment entry are
  encoded to UTF-16 without an intermediate UTF-8 copy, a `PATH` search reuses one candidate
  buffer and hands the match it found straight to the system, and a `.Null` stream allocates
  nothing. `process.output` collects stderr without a shared, locked result.
- The specification now states six things the compiler already did:
  - a generic pattern binds through an implicit conversion, so `[]$E` binds from a
    `[dynamic]int` or a `[3]int`, and never gains a capability
    ([Specialization](docs/design.md#specialization));
  - `panic()` reports `explicit panic`, and `assert(condition)` reports `assertion failed`
    ([Built-in procedures](docs/design.md#built-in-procedures));
  - `unsafe.raw_data` takes a `string_view` or a `cstring_view`
    ([unsafe.raw_data procedure](docs/design.md#unsaferaw_data-procedure));
  - read-only slice literals with equal elements may share one array, so comparing their
    elements' addresses is unspecified ([Slice literals](docs/design.md#slice-literals));
  - a doc comment on a field of a type declared in a procedure body is `L0260`
    ([Doc comments](docs/design.md#doc-comments));
  - a copy between two places that share only some of their bytes is undefined
    ([What is not checked](docs/design.md#what-is-not-checked)).

### Fixed

- A deferred read is checked where a panic can start
  ([defer statement](docs/design.md#defer-statement)). A statement holding others was treated as
  panicking where it starts if anything inside it could, so `if (ok) { x = 1; log(x); } else
  { x = 2; }` after `defer use(x);` was `L0500` though `x` has a value before any call. The same
  held for a block, a `when`, a `switch` over a scalar, a second `defer`, and a signed division
  or remainder by a constant that cannot fault, such as `value / 2`. Two operations that can
  panic were missed, so a deferred read of a local with no value, or of a moved one, compiled: a
  negation through the `operator(-)` of a distinct floating-point type, and the copies a
  designated range of a fixed array makes of a managed element.
- A `.sort()` member or a `parallel` block finds `core:slice` or `core:thread` in unsaved files,
  as an import does; the language server reported `L0329` for a package that existed only in the
  editor. A `core:slice` directory with no source files no longer fails a program whose `sort`
  is its own method (`L0327`).
- On Windows a package below a collection root keeps its collection identity when the two paths
  spell a character whose case folding changes its length, such as `I` with a dot above.
- A replaced `core:thread` whose `Task_Scope.start` does not take the scope, the task's `run`,
  and its frame is `L0727` at the `spawn`; the compiler called it with those three whatever it
  declared.
- A compound assignment to a list of destinations and a hook written as a procedure type or a
  procedure group are syntax errors (`L0246`, `L0243`), as [grammar.md](docs/grammar.md#statements)
  has them; `-parse-only` accepted both, and checking reported them as `L0360` and `L0488`.
- A bare `or_return` returns the operand's failure payload through every implicit conversion
  that makes it the result's ([or_return operator](docs/design.md#or_return-operator)). Only
  a `string` read as a `string_view` and a widened union were converted: a scalar propagated
  into a `Simd(T, N)` payload, an array or dynamic array into a `[]T`, a `Box(T)` into a `^T`,
  and a procedure into a `dyn proc` each stored the unconverted bits, which read garbage or
  crashed. The views borrow their source as a written `return` does, so one of a temporary or
  a local is `L0526`. Compile-time evaluation now fills every lane where a scalar becomes a
  vector, there and in any assignment; indexing such a vector was `L0361`.
- A failure operand that names a procedure the result's distinct procedure type takes is a
  replacement ([The failure operand](docs/design.md#the-failure-operand)):
  `f() or_return answer` with `F` a `distinct proc() -> int` called `answer` as a mapper
  (`L0322`).
- A receiver the call may not write leaves a `self: inout` member out of a group's candidates
  ([Receiver forms](docs/design.md#receiver-forms)): `c.selected()` on a value parameter, with
  `selected :: proc{read, bump}` and `bump` taking `self: inout`, was ambiguous (`L0391`)
  although only `read` can be called.
- A C-variadic member of a group is no candidate for a call it cannot bind
  ([`@(c_vararg)`](docs/design.md#c_vararg)): an unfixed constant its default type cannot
  hold, or a named argument, made the call ambiguous (`L0391`) with a member that takes it.
- `exchange`, `unsafe.take`, and `unsafe.write` give an indexed destination the `inout`
  `operator([])` when the type also has a reading one
  ([Indexing and slicing](docs/design.md#indexing-and-slicing)); the read overload was chosen
  and then rejected as no place (`L0359`).
- A rejected argument of a generic call is numbered as the call writes it: `f(int, true)`
  against `proc($T: type, x: int)` named "argument 1". `return nil;` suggests `.err(value)`
  where the failure carries a payload, and `exchange` no longer suggests `.clone()` for a
  move-only replacement.
- An unsaved file is never loaded in place of, or under, something else at its path: an
  editor buffer under a file's path no longer turns that file into a directory, one at a
  directory's path is no source of the enclosing package, and a path holding a NUL is refused
  instead of replacing the text of the file its prefix names.
- A local whose value is a `dyn` conversion of a pointer to a temporary keeps the temporary
  until its block ends, as `&` alone does
  ([Temporaries and procedure boundaries](docs/design.md#temporaries-and-procedure-boundaries)):
  `view := (dyn Show)(&Item{7});` and a `dyn proc` made from `&Item{7}` were `L0513` at the
  next use. [Borrowed dynamic interface values](docs/design.md#borrowed-dynamic-interface-values)
  said such a view lasted only its expression, and now defers to the one rule.
- A more specialized `impl` block declared after an instance exists, as an extension's blocks
  are for the instances another package made, no longer removes the general member when its
  own `where` bound fails for that instance ([`where` clauses](docs/design.md#where-clauses)).
  `impl vendor.Cell($T, int) { read :: proc(self) -> int where size_of(T) == 0 ... }` left
  `Cell(int, int)` with no `read` (`L0363`), though `impl vendor.Cell($T, $U)` declares one.
  Nor is such a member `L0409`, "declared after the type was first used", where its bound
  fails: the name keeps the meaning the use found.
- A `move` parameter written after a bare `self`, as in `proc(self, error: move E)`, no longer
  changes how the receiver is taken ([Receiver forms](docs/design.md#receiver-forms)). The
  method dropped its by-value receiver as though it had been moved in, while the caller still
  owned it: a temporary receiver with a managed field, such as the mapper of
  `fails() or_return mapping(text)` ([The failure operand](docs/design.md#the-failure-operand)),
  was released twice and corrupted the heap. A generic member so written,
  `proc(self, extra: move $U)`, could be called only as `move(x).member(...)` (`L0501`).
- Compile-time evaluation gives a named constant the one backing object its uses share at run
  time ([Materialization](docs/design.md#materialization)): `&C`, `&C[i]`, `&C.field`, and a
  borrowing `foreach` over `C` were `L0341`, and two slices of `C`, two `self: ^` receivers, or
  two `C.iter()` cursors named different storage, so pointers that compare equal in the running
  program compared unequal.
- Compile-time evaluation reaches into a produced value, as `make_map()[key].read()` or
  `make_list()[0].read()` with a `self: ^` method does
  ([Temporaries and procedure boundaries](docs/design.md#temporaries-and-procedure-boundaries));
  it was `L0341`.
- A map's `keys()`, `values()`, or `entries()` view and its `iter()` cursor can be made and held
  during compile-time evaluation ([Maps](docs/design.md#maps)); only a step of one asks for the
  unspecified order and is `L0593`. Making the view was `L0341`, which a `foreach` over
  `m.keys().copied()` reported instead of `L0593`.
- Compile-time evaluation runs the iteration members the compiler writes
  ([Compile-time procedure evaluation](docs/design.md#compile-time-procedure-evaluation),
  [Iteration adapters](docs/design.md#iteration-adapters)): a `foreach` over `copied()`, over a
  stored `indexed()` or `reversed()` view, or over `text.rune_offsets()`, and `iter` and `next`
  called by name on an array, slice, dynamic array, range, or text. It also runs a `foreach`
  over an iterator whose `next` lends only part of its element
  ([Yield modes](docs/design.md#yield-modes)). Each was `L0341`. A traversal of a map, through
  an adapter too, stays `L0593`.
- A `foreach` written directly over `source.indexed().indexed()`, or any longer chain of
  `indexed()`, takes every one apart: it no longer copies or clones the source or warns `L0507`
  ([Iteration adapters](docs/design.md#iteration-adapters)).
- A more specialized generic `impl` method whose `where` bound fails leaves the less specialized
  block's method of that name in place ([Where clauses](docs/design.md#where-clauses)); the name
  disappeared, `L0363`.
- A public name that generic extensions of several generic types declare is reachable as
  `pkg.name(value)` for instances of all of them, not only the first type's, and
  `Type.method(value, args)` considers a visible extension overload as `value.method(args)` does
  ([Methods and implementation blocks](docs/design.md#methods-and-implementation-blocks)). Both
  were `L0392` or `L0310`.
- A body-local `impl` block written through an alias no longer attaches its lifecycle hook to
  another record that a sibling block or switch case aliased by the same name (`L0747`).
- A call through a `dyn I(X)` slot no longer counts the global effects of witnesses of `I` with
  other arguments ([Inferred effects](docs/design.md#inferred-effects)), which made false
  `L0512` borrow conflicts.
- A range whose endpoints are untyped constants of different kinds merges them as binary operands
  do ([Range literals](docs/design.md#range-literals)): `65 ..= 'Z'` is a `Range(rune)`, as
  `'A' ..= 90` is, and `'a' ..= 1.5` is `L0458`.
- Instantiating a generic `impl` block reports a written `Item`, `Iterator`, or `Mut_Iterator`
  that disagrees with its methods, `L0694`, as an ordinary block does.
- A `foreach` written directly over `source.reversed().reversed()` no longer copies or clones the
  source or warns `L0507` ([Iteration adapters](docs/design.md#iteration-adapters)).
- `[0]T` is copyable and has no drop whatever `T` is
  ([Lifecycle hooks and resource types](docs/design.md#lifecycle-hooks-and-resource-types)), and a
  constant of `[0]sync.Atomic(int)` can be borrowed; they were `L0387` and `L0705`.
- `L0500` explains a dead local from the paths that reach the use: "no value yet" when none
  wrote it, both causes when some never wrote it and others ended it. It said the local had been
  moved or dropped when only a sibling branch wrote it.
- A union, a distinct type, or an alias of an array or anonymous record past the maximum layout
  size is `L0364` at its declaration even when nothing uses it; LLVM got the oversized type.
- An `@(export)` whose link name matches a materialized constant's internal name no longer
  replaces the constant's storage ([Materialization](docs/design.md#materialization)).
- An operator group can have a generic member with inferred parameters, and each instance an
  operator use selects is checked against the operator
  ([Operator declarations](docs/design.md#operator-declarations)); the group was `L0416`.
  `delegate(op)` beside a generic `operator(op)` in the same block is `L0420`.
- `lokec` picks no default output that would overwrite the input through a file it writes beside
  the output, so a source named `hello.ll`, `.natvis`, or `.pdb` needs `-o`; on Windows the
  comparison ignores case ([Inputs and output paths](docs/compiler-guide.md#inputs-and-output-paths)).
- Inferred lines in interface files and hovers name the field of a record with a single view, as
  `labeled.label`, and never a private field: a borrow through one reads as a borrow of the record
  (`core:strings` iterators now say ``result borrows `self` ``). An allocator backing a result
  through a parameter after the 64th is reported as "the allocator of a parameter"
  ([Inferred lines](docs/compiler-guide.md#inferred-lines)); it was omitted.
- A malformed character literal such as `'ab\''` is one `L0107`, without a following `L0106` and
  missing brace. A source file longer than 4 GiB is refused with `L0004`.
- `-migrate` leaves no trailing space after `mut` when a mutable slice's bound starts on the next
  line.
- An `@(intrinsic)` description is `L0736` when a type in it does not resolve, its `-> !`
  disagrees with the supplied procedure, or it writes a parameter as compile-time.
- Compile-time evaluation runs a `foreach` over a user iterator
  ([Iteration protocol](docs/design.md#iteration-protocol)): `iter`, then `next` each step, for
  owned, borrowed, and `^mut` elements, with `reversed()` and `indexed()`. It stopped with
  `L0341`. A traversal of a map's `keys()` or `values()` is refused as the map's own is, `L0593`.
- A compile-time `switch`, borrowed `foreach`, or union argument expansion over an element of a
  dynamic array or a slice binds the payload where it is stored, as at run time
  ([Switch ownership](docs/design.md#switch-ownership)); it bound a copy.
- A static `foreach` expands a range given by name, such as `R :: 2 ..< 4`, as it does a
  written one ([Static `foreach` expansion](docs/design.md#static-foreach-expansion)); it was
  `L0454`. A `break` or `continue` in a `when` branch of its body is `L0455` only where an
  expansion selects that branch, so `when (false) { break; }` there compiles.
- A local that borrows an element or field through a borrow of a temporary keeps the temporary
  until its block ends, as a direct borrow does
  ([Temporaries and procedure boundaries](docs/design.md#temporaries-and-procedure-boundaries)).
  `p := &([dynamic]int{7}[:])[0]`, `&(([]int)([dynamic]int{7}))[0]`, and `&(&Pair{..}).a` were
  `L0513` where `p` was used.
- A [foreign global](docs/design.md#foreign-system) whose type has no zero value, such as
  `foreign lib { p: ^i32; }`, can be read; reading it was `L0424`.
- `lokec -api` writes the calling convention a foreign block gives its members as checked, so a
  block written ``@(default_calling_convention = `c`)`` no longer fails with `L0405`.
- Printing a `dyn` view whose interface has a `format` slot not of `fmt.Formattable`'s shape
  prints the type's name, as [Printed forms](docs/standard-library.md#printed-forms) says; it
  was `L0444`.
- `-fmt` no longer joins a `parallel` block's `}` to a following `(`, which made
  `parallel {} (f)();` unparsable, and it refuses, with `L0405`, any result that does not parse.
  It keeps a file-scope `when`'s `else` body flat when the `else` starts its own line, and indents
  the fields of a struct declared after a procedure's `}` on the same line.
- An unfixed constant filling a `$T` parameter no longer fixes `T` at a later `$` parameter
  whose type does not name `T`
  ([Procedures with inferred generic parameters](docs/design.md#procedures-with-inferred-generic-parameters)):
  with `sample :: proc(a: $T, $flag: bool, b: $T)` and `x: f64`, `sample(0, true, x)` compiles.
  `nil` filling `$T` binds nothing and converts to what another argument binds, so with
  `same :: proc(a, b: $T)` and `p: rawptr`, `same(p, nil)` and `same(nil, p)` compile.
- Compile-time evaluation matches the run for three map and range operations
  ([Compile-time procedure evaluation](docs/design.md#compile-time-procedure-evaluation)).
  `m[key]` reads the map after `key` runs, so a key expression that inserts into `m` finds the
  entry instead of stopping with `L0343`. A map operation on a key runs the key's own `hash`,
  so an assertion there fails the build as it panics at run time. `x in low ..< high` compares
  with `<=` and `<` only, as the run does, never calling a `distinct` endpoint's own `==`.
- The diagnostic for a map's `keys`, `values`, or `entries` at compile time no longer suggests
  iterating the map, which is rejected too; it says the order is unspecified.
- The default output is never the input itself: a source named like its artifact, such as
  `hello.exe`, needs `-o` rather than being replaced by the link
  ([Inputs and output paths](docs/compiler-guide.md#inputs-and-output-paths)).
- A record over 4096 bytes that has a `hook(copy)` can be copied
  ([Lifecycle hooks and resource types](docs/design.md#lifecycle-hooks-and-resource-types)).
  Any copy of one, `other := wide;` or `wide.clone()`, stopped the build with `L0403`: the
  generated `try_clone` handed the hook the record itself, where a value that large travels as
  its address.
- A `spawn` of a call with a `@(cross_thread)` parameter is checked where the parent evaluates
  the argument ([Spawn statements](docs/design.md#spawn-statements)).
  `spawn sender.send(move(item))` was `L0726` whatever backed `item`, naming a `spawn$owned`
  temporary: the check ran again in the task's own call, where every argument counts as
  received.
- The compiler no longer stops with `Index 0 is out of range` on a `spawn` whose argument has a
  type error, in a procedure that received the allocator the argument was built with. It
  reports the error.
- A dynamic array is indexed once its index is evaluated
  ([Evaluation order](docs/design.md#evaluation-order)). In `xs[add(inout xs)] += 1`, where `add`
  appends to `xs` and returns the new element's index, the index was checked against the length
  `xs` had before `add` ran, so it panicked with `index out of range`, and where the old length
  covered the index the write went to the allocation `xs` had then, which growing it may have
  freed. The array's storage and length are now read after the index, and after a slice's bounds,
  so the statement writes the element `add` appended.
- Destructuring a small `@(packed, align=N)` record emitted IR clang rejected, since its
  fields were taken out as the byte arrays that spell them for LLVM
  ([Destructuring](docs/design.md#destructuring)). They are now read at their declared types,
  as equality already did.
- The compiler no longer hangs on a procedure that writes a parameter with a value made from part
  of it and also moves the parameter's elements around, as a `Deque(string)`'s `insert` grows
  with `self.adopt({storage = make(.., self.storage.allocator())})` and then slides elements one
  slot along. The region analysis read each copy from the parameter one step deeper every round,
  and kept every such path up to its depth limit, a number exponential in it. A copy of all at a
  path now covers a copy from below it.
- A compile-time `foreach` over a string decodes each code point as it steps
  ([String iteration](docs/design.md#string-iteration)), so `break` and `return` stop the
  decoding. It decoded the whole string first: a constant folding a procedure that returns the
  first code point of a 1 MiB literal ran out of the evaluator's scratch memory, `L0342`.
- Removing a map key and inserting it again no longer grows a full map
  ([Maps](docs/design.md#maps)). A map whose `len()` and `cap()` were 7 grew to capacity 14
  after `m.remove(k); m[k] = v`; the insertion now reuses the removed entry's slot, so the
  capacity stays 7.
- A result a callee allocates from an arena lent `inout` is in the arena's region
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
  It was given the region backing the arena, so `list = make_list(inout arena)` in a block
  outlived the arena with no diagnostic; it is now `L0537`, as allocating in place is.
- A parameter with attributes may follow a receiver written as a plain `self`
  ([Procedures](docs/grammar.md#procedures)). `proc(self, @(escape=none) scratch: []int)` was
  `L0237`, "expected a parameter name": the comma was read as continuing the names of `self`'s
  group, so the receiver had to be written `self: T`. The attributes now open the next
  parameter, in a declaration, a procedure type, and a slot.
- A `stored` argument is checked only against storage the callee can write
  ([Retaining a borrow](docs/design.md#retaining-a-borrow)). `keep(&mut holder, &local)`, with
  `holder.view: ^int` pointing at a `static`, was `L0647`, as if `keep` could store `&local`
  in that static through the read-only `view`. Likewise `p.store(&local)`, with `p` pointing at
  a local `sync.Atomic(^int)` that held a pointer to a `static`, was `L0647` against that static,
  though the store only replaces the pointer. What a mutable carrier reaches, and an atomic or
  a lock behind a read-only pointer, are still destinations, since an atomic operation or the
  lock's guard writes there. So `send.send(sent[:])` on a channel keeps the slice in the
  channel, and writing `sent` while it may still be received is `L0511`, as writing it after
  storing the slice through a lock's guard already was.
- A map lookup on the way to a store leaves its key in no map
  ([Maps](docs/design.md#maps)). `tallies[&local].n = 3`, with `tallies` a `static`
  `map[^int]Counter`, was `L0647`, as if it inserted `&local`, though only `m[key] = elem`
  creates an entry.
- An error in a generic instance names every instantiation back to the caller's call. A
  provenance error, such as `L0647`, `L0724`, or `L0726`, in an instance that another generic
  procedure had called named only that instance, at the library's line, with the caller's call
  nowhere in the diagnostic. And where more than four instantiations are open, as in a
  recursion that reaches the instantiation limit, the notes end with the call that began them,
  after the count of those left out.
- A constant expression of type `type` names its type wherever an expression may be written
  ([`type` and `typeid`](docs/design.md#type-and-typeid)). `(i32 if WIDE else i64)(7)` was
  `L0320`, `(Small if WIDE else Large).make()` and a field descriptor's
  `fields_of(Pair)[0].type` before a call or a selector were `L0320` and `L0363`, and
  `Holder(u8 if WIDE else u32)` was `L0432`, though each compiled once the expression was bound
  to a name. `size_of(i32 if WIDE else i64)` was 0, the size of the expression's own type,
  `type`; it is now 4.
- [`strconv.parse_f64`](docs/standard-library.md#corestrconv) rounds a tie spelled with 768
  significant digits to the even neighbour. A point halfway between two `f64`s can have that
  many, and only 767 were kept exactly, so such a tie read as below itself: the one between the
  largest subnormal and the smallest normal, written out in full, parsed to the subnormal,
  `2.225073858507201e-308`. It is now `2.2250738585072014e-308`.
- [`term.read_line`](docs/standard-library.md#standard-byte-streams-and-line-input) reads a
  console line of up to 8,190 characters on Windows 10. Its console dropped what passed the
  first read's buffer, so a typed or pasted line longer than 510 characters lost its end without
  an error. It now also makes no scratch allocation for a line that fits that read.
- `path.stem` removes the extension of a last element that begins like a drive
  ([`core:path`](docs/standard-library.md#corepath)). `stem("dir\\C:.foo")` was `C:.foo`, though
  `extension` of the same path was `.foo`; it is now `C:`.
- A file-scope `when` waits for the names a capture literal's entries read in a procedure its
  condition calls ([`when` statement](docs/design.md#when-statement)). With
  `get := proc() -> int capture(n = LATER) { return n; };` in the called body and `LATER`
  declared by a later `when`, the condition was checked early and reported `L0315` and `L0344`.
- `@(link_name)` rejects a name holding a NUL character with `L0608`. `link_name="n\x00m"`
  reached LLVM as `@"n\00m"`, which clang refuses.
- A replacement `base:runtime` whose `Type_Info` or `Source_Code_Location` carries `@(align=N)`
  or `@(packed)` is `L0704`. Its fields matched, so it was accepted, and the metadata constants
  the compiler wrote had fewer members than the padded record's LLVM type.
- `L0644` on a generic procedure's `@(escape=none)` parameter names the call that instantiated
  it, as other errors in an instance do.
- `L0537` says a drop or reset "may" end an allocator control block when the live handle was
  read out of merged storage, such as an array of more than eight elements, as its
  precision notes already said.
- A copy hook or drop hook that panics during a dynamic array's `insert` or `append` drops every
  element once ([What the unwind runs, and what it does not](docs/design.md#what-the-unwind-runs-and-what-it-does-not)).
  Inserting a borrowed element whose copy panicked dropped one element twice and skipped another,
  an append whose copy of a later element panicked skipped the copies already made and the
  temporaries of its pack not yet reached, and a drop that panicked while a failed append
  disposed of its pack skipped the elements after it. A refused pack is now dropped last element
  first.
- A `when` condition that waits on two names of a conditional expression reports the one
  written first, the value before `if`.
- A borrow a call returns or leaves in an argument keeps every `thread_local` global its callee
  may borrow ([Borrows and lifetimes](docs/design.md#borrows-and-lifetimes)), also through a
  callback the call passes. Only the first one found was kept, so with `get` returning `a[:]`
  or `b[:]`, `seen := call_get(get, true); a.append(1);` compiled while `seen` was in use, as
  did `b.append(1)` after a direct call that stored `a[:]` or `b[:]` through an `out` pointer.
  Each is now `L0512`.
- A `drop` hook that panics while an assignment drops its destination's old value, or a value
  written to `_`, runs a pending `defer` or `errdefer` with what the statement moved before
  ([defer statement](docs/design.md#defer-statement)). `defer fmt.println(items.len());` before
  `g, items = Guard{2, move(items)}, {};` compiled, and the deferred statement read the moved
  `items` when `g`'s old value panicked; it is now `L0500`.
- A returned construction copies a local that a call's literal argument also names as a bare
  map key ([Returned constructions](docs/design.md#returned-constructions)).
  `return Pair{s, count({s = 1})};` moved `s` into the result and then reported `L0500` at the
  key, since the names were counted before the literal's type was known.
- A returned construction transfers a local that a call's literal argument writes only as a
  field's name ([Returned constructions](docs/design.md#returned-constructions)).
  `return Pair{s, width({s = 2})};`, with `width` taking a struct with a field `s`, copied `s`,
  running its `hook(copy)`, since the key might have named it as a map key. The names are now
  counted again once the literal's type is known.
- A panic after a move in the same statement runs a pending `defer` or `errdefer` with the
  local moved ([defer statement](docs/design.md#defer-statement)).
  `errdefer fmt.println(item.value); eat(move(item), risky());` compiled, though `risky` runs
  after `item` is moved; it is now `L0500`, as when the move is a statement of its own.
- A map literal whose entries hold borrows records what its key's `hash` and `==` do at each
  insertion ([Global write effects](docs/design.md#global-write-effects)).
  `map[Key]^int{Key{1} = &local}` with a `hash` reading `counter` compiled while a
  `&mut counter` was in use; it is `L0511`, as `map[Key]int{Key{1} = local}` was.
- A `stored` argument is checked against an atomic reached through a read-only pointer below
  four nested records ([Retaining a borrow](docs/design.md#retaining-a-borrow)), as it was
  above them, so storing a pointer to a local there is `L0647`.
- Whether a map's constant keys get entries of their own no longer depends on which of two
  map types reaching each other the compiler measured first: each map on such a cycle keeps
  one entry for every key ([Minimum provenance precision](docs/design.md#minimum-provenance-precision)).
- Two null C pointers or `rawptr`s order as equal addresses at compile time ([Comparison
  operators](docs/design.md#comparison-operators)): `P <= P` and `P >= P` folded false for a
  constant `P: [^]u8 : nil`, and any ordering of null locals in an evaluated procedure was
  `L0341`.
- `unsafe.transmute` folds to and from `mem.Allocator_Error` at compile time
  ([`unsafe.transmute`](docs/design.md#unsafetransmute)): a constant or evaluated cast in either
  direction was `L0688`, though the runtime cast compiled.
- A distinct type over another distinct type converts as written to and from the type it wraps
  ([Distinct types](docs/design.md#distinct-types)): with `Outer :: distinct Inner`, both
  `Outer(inner)` and `Inner(outer)` were `L0373`. Two distinct types that only share a
  representation still meet only through `hook(convert)`.
- A float constant converts to `rune` as a runtime float does ([Type
  conversion](docs/design.md#type-conversion)), checked against the signed 32-bit range and
  truncated toward zero: `rune(f64(65.5))` was `L0373` as a constant or in an evaluated
  procedure. An implicit float-to-rune conversion is reported as the one to an integer is.
- A compile-time vector conversion, union widening, or bit cast that runs out of the
  evaluator's scratch memory reports `L0342` instead of crashing the compiler, and a bit cast's
  byte images count against that memory.
- A redeclared `interface`, `struct`, `enum`, or `distinct` type is reported once, as `L0304`.
  An interface also reported the compiler defect `L0350`, and a struct or enum `L0717`.
- A constant condition that is not `bool`, as in `if (0) {}`, is reported once, as in a
  conditional expression, not also as `L0355`.
- A call through a group or of a generic procedure places a spread as a direct call does
  ([Variadic parameters](docs/design.md#variadic-parameters)): the first spread fills the pack, and
  a fixed parameter left before it takes its default. With `sum :: proc(start := 10, values: ..int)`
  and `group :: proc{sum};`, `group(..values)` was `L0392` and the generic form `L0437`. A direct
  call that leaves a required parameter before a spread names the parameter it is missing.
- A typeless element of a `..^T` pack is a `T`, which the pack lends, when the call goes through a
  group or a generic procedure, as in a direct call ([Variadic
  parameters](docs/design.md#variadic-parameters)). `group({3})` and `count(Box, {3})` were
  `L0376` for a `..^Box` pack.
- A range in an array literal of a move-only element, `[2]Ticket{0..<2 = Ticket{n}}`, is `L0503`
  ([Fixed arrays](docs/design.md#fixed-arrays)). It reached the backend as internal error `L0405`,
  and a constant value was duplicated.
- A designated element no longer keeps the positional elements of its array literal from
  transferring a local ([Returned constructions](docs/design.md#returned-constructions)).
  `return [2]Ticket{a, 1 = Ticket{n}};` asked for `move(a)` with `L0503`.
- Only an array's length limits a designated index, for `[?]T` as for `[N]T` ([Fixed
  arrays](docs/design.md#fixed-arrays)). `[?]u8{2000000 = u8(n)}` was `L0361`, and so was an
  exclusive range ending at the length of an array of `max(int)` elements.
- A rejected array literal has no value for a constant or a `when` condition to read, as a rejected
  struct literal has none. `when ([1]int{0 = 1, 0 = 2}[0] == 2)` also selected its branch.
- In a capture literal's body, a capture's bare name as an array index is read as the capture,
  which an index must not be (`L0372`), and as `offset_of`'s field or `build_config`'s name it is
  the name written ([Capture literals](docs/design.md#capture-literals)). They were `L0716`,
  `L0386`, and `L0388`.
- A compound assignment that falls back to a binary operator converts the operator's result to
  the destination as the assignment does ([Operator declarations](docs/design.md#operator-declarations)):
  a narrower union takes the destination's tags ([Widening by label](docs/design.md#widening-by-label)),
  and a scalar fills every lane of a SIMD destination. Both emitted IR that clang rejected. A result
  the destination would only view, a `string` stored in a `string_view` or a `[N]T` in a `[]T`, or a
  procedure stored in a `dyn proc`, lives until the end of the block when the destination is a whole
  local variable, as for the written `x = x + y`
  ([Temporaries and procedure boundaries](docs/design.md#temporaries-and-procedure-boundaries)).
  It ends with the statement in a `for` update or a deferred statement, which extend nothing, and
  is `L0417` rather than invalid IR for a field or a parameter, which keeps no temporary. The right
  operand is borrowed, dropped, and kept alive as in the written assignment.
- A compound assignment that falls back to a binary operator, a user one or one a `distinct` type
  delegates, reads its destination after the right operand
  ([Evaluation order](docs/design.md#evaluation-order)). With `v += bump(inout v);`, compiled code
  read `v` before `bump` wrote it, though compile-time evaluation read it after, and a delegated
  `string` concatenation's destination passed to `inout` on the right was `L0511`.
- Assignment through `operator([]=)` follows [Evaluation order](docs/design.md#evaluation-order).
  `g[index()] = value();` called `index()` first; a multiple assignment such as
  `key, names[key] = "new", 8;` passed the key the earlier write had replaced, and
  `names[key] += rename(inout key);` the one the right operand had; and `p, p^, g[0] = &mut b, 8, 9;`
  wrote through the new pointer. Each value of such an assignment also takes its destination's type,
  so `g[0], r = 7, {1};` no longer reports `L0376`.
- A multiple assignment through `operator([]=)` prepares every destination before any write
  ([Evaluation order](docs/design.md#evaluation-order)). In `s, g[0], s[1] = other, 7, 9;`, with
  `s` a slice, `s[1]` wrote into `other`, the slice the same statement had just stored in `s`,
  and in `g[0], a[i] = 7, 8;` the setter ran before `a[i]`'s bounds check panicked. Likewise
  `a[i], g[key()] = 7, 8;` called `key()` before `a[i]`'s bounds check panicked, and
  `h[1], g[key()] = 7, 8;`, with `h` indexed by an `operator([])` returning `inout`, called
  `key()` before that operator. A borrow error
  at a setter's call now points at its destination rather than at the `=`.
- During [compile-time evaluation](docs/design.md#compile-time-procedure-evaluation), a multiple
  assignment that writes a fixed array or struct whole keeps a later destination inside it
  ([Evaluation order](docs/design.md#evaluation-order)). `a, a[1] = [2]int{3, 4}, 9;` and
  `p, p.x = Point{}, 5;` lost the later write, as did the same statement with a setter destination.
- An index takes its parameter's type as context when an `operator([])` with defaulted trailing
  parameters is a candidate ([Implicit selector expression](docs/design.md#implicit-selector-expression)):
  `t[.North]` was `L0385` for `operator([]) proc(t: Table, d: Direction, j: int = 7) -> int`.
- A union value built in place, such as `x: Status = .bad(1);`, is no longer reported unread as a
  required result (`L0698`): only a call produces one ([`@(require_results)`](docs/design.md#require_results)).
- A statement that always evaluates a diverging call ends its path wherever the call is in it
  ([Diverging procedures](docs/design.md#diverging-procedures)), so a body ending in `a = fail();`,
  `b: int = fail();`, or `f(fail());` no longer reports `L0365`. The right of `&&` and `||`, an
  `or_else` fallback, and a conditional's arms may not run, so they do not count.
- A foreign binding to an LLVM intrinsic that a built-in also calls, with a type that lowers to
  another signature, is `L0600` at the binding ([C runtime](docs/compiler-guide.md#c-runtime)).
  `@(link_name="llvm.ctpop.i64") population :: proc "c" (x: i32) -> i32 ---;` beside
  `math.count_ones` on an `i64` replaced the built-in's declaration, and clang rejected the module.
  A binding of the same type still shares the declaration. Like every source diagnostic, it
  exits with status 1.
- A record too large for a register passed by value to a foreign procedure, or as a C variadic
  argument, crosses as the address of a copy aligned to 16 bytes, as Windows x64 requires. The
  copy was aligned to the record, so a C callee could find `[17]u8` at an address 8 past a
  16-byte boundary.
- A large result of a foreign-convention call, and a call's pack of large variadic arguments,
  takes stack storage that later statements reuse, as an ordinary call's large result does.
  Each call kept its own, so 24 statements each calling `make_r :: proc "c" () -> R` or
  `accept :: proc(rest: ..R)` with a 64 KiB `R` overflowed the stack.
- A `Box` in a `@(packed)` record is dropped and cloned at its field's byte alignment
  ([`@(packed)`](docs/design.md#packed)); its drop and clone read and wrote the handle as if it
  were pointer-aligned.
- A box made or cloned with the zero `Allocator`, `box(value, {})` or `b.clone({})`, records the
  provider that `{}` selected ([Allocators](docs/design.md#allocators)). It recorded null, which
  the runtime resolved again when the box was released, so a box made by the allocator factory
  and kept after its provider was published was returned to that provider.
- Inside an `impl` block, a later package procedure or group checked on demand, and a procedure
  declared in a method's body, took `self` as the block's receiver, so `F :: proc(self, x: int)`
  had a first parameter of the block's type there ([Receiver forms](docs/design.md#receiver-forms)).
- A `break` after a `panic` or another call that diverges no longer counts as leaving its loop,
  so `-> !` procedures with `for (;;) { panic("stop"); break; }` no longer report `L0710`. A
  `return`, `break`, or `continue` that leaves a `defer` is reported at the statement itself
  (`L0369`), where it was reported at the `defer`.
- `caller_location()` inside a larger default, as in `line := caller_location().line`, names
  each call that omits the argument, as a bare `caller_location()` default does; it named the
  declaration ([`caller_location()`](docs/design.md#caller_location)). So does a default that is
  not a constant, such as `line := base + caller_location().line` reading an earlier parameter,
  at run time and at compile time, and one on a delegated operator or a `$` parameter. A
  diagnostic the call's location gives, such as `L0319` for a divisor that is zero on that line,
  is reported at the default with a note at the call.
- `source_location(dependency.greet)` names an imported package's public procedure; it was
  `L0573`.
- An associated procedure that computes a type, a procedure group, and `type_of` can be written
  directly as a type, as in `wide: Record.Selected(true);` or `n: type_of(3);`; each was `L0306`
  ([`type` and `typeid`](docs/design.md#type-and-typeid)).
- A generic record bound to a negative `$N` count, `Bad(-1)` for `[$N]int` or `Simd(f32, $N)`,
  reports the negative count (`L0384`, `L0683`) rather than an unbound `$N` (`L0437`).
- A generic record that contains itself by value, reached first by an interface requirement
  that then failed, is no longer cached as a good instance: a later `^Bad(int)` reports
  `L0364`, where it emitted a self-containing LLVM type.
- A distinct type inherits the ordering of every layer it wraps ([Distinct
  types](docs/design.md#distinct-types)). With `Reverse :: distinct int` declaring
  its own `<` and `Twice :: distinct Reverse`, sorting a `[dynamic]Twice` and
  `Twice(1) < Twice(2)` used `int`'s order, and a distinct type over a struct
  with its own `<` could not be sorted (`L0651`) or compared (`L0355`). Both now
  order by the nearest declared `<`, `<=`, `>`, or `>=`, at run time and in
  compile-time evaluation.
- A distinct type over a distinct type compares and hashes by the nearest `==`
  and `hash` in its chain ([Maps](docs/design.md#maps)). `Wrapped :: distinct
  Key`, over a `Key :: distinct int` with its own pair, compared and keyed maps
  as `int` did.
- `values.resize(0)` and `values.try_resize(0)` no longer require the element
  type to have a zero value, as `make` with a constant `0` length does not
  ([Zero values](docs/design.md#zero-values)); truncating fills nothing. A
  count that may grow the array, and the operation taken as a procedure value,
  still do.
- `.len()` on a fixed array or vector evaluates its receiver when the
  receiver has effects, also inside an expression that folds and during
  compile-time evaluation. `make_array(inout count).len() + 1` left `count`
  unchanged.
- A returned map literal whose type is an alias or comes from where it stands
  counts its bare key as a use of the local it names ([Returned
  constructions](docs/design.md#returned-constructions)). `return Names{key =
  key};` with a deferred read of `key` reported `L0500`, where the spelled-out
  `map[string]string{key = key}` compiled.
- `return source;` in a procedure returning `Option(Wide)` takes a narrower
  `source` widened to `Wide` as the written `.some(source)` does ([Success
  returns](docs/design.md#success-returns)): it copies it, instead of
  transferring it (`L0500` with a later read) or rejecting a borrowed one whose
  wider union holds a move-only alternative (`L0502`).
- The copy-cost warning reports returning a large aggregate from a place, as
  `return p.big;`, and each large or managed field a destructuring copies out
  of a place, naming the field as `t.tags` rather than the whole of `t`, and the
  site as a binding or an assignment ([Copy-cost
  diagnostics](docs/compiler-guide.md#copy-cost-diagnostics)). A binding or
  assignment that views, splats, or erases its source copies nothing, and no
  longer reports one.
- An interface file no longer depends on the target: a `when` branch the build skips reads its
  `impl` subject, and a private alias of a public type there, in its own branch, so `-api -debug`
  keeps the members of a public `Box` declared in an `else` whose `when` branch declares a private
  one, and the default `-api` keeps a block written through such an alias. A reference in one
  branch no longer shows a private declaration of the same name in another. A member of a foreign
  block there takes the `default_calling_convention` the block writes, where `-api` failed with
  `L0405`, as on Linux for a Windows `stdcall` block
  ([Interface files](docs/compiler-guide.md#interface-files)).
- An interface file writes an import whose path is escaped, as `import "./d\u0065p";`, which it
  dropped although a declaration qualified a name with it. A `when` condition's report of a name only
  its own branch imports reads such a path too.
- An interface file gives a foreign block's member its block's calling convention, `"c"` unless the
  block says otherwise, where it left a block without the attribute's members with Loke's. A
  comment spelling `proc` before a member's `proc` no longer receives the convention, and one before
  the member's own convention no longer makes `-api` fail with `L0405`.
- An interface file writes a raw string holding a CR as an escaped string, which kept the CR the
  literal's value holds where the file's LF line ends dropped it
  ([String and character literals](docs/design.md#string-and-character-literals)).
- `-api` and `-doc` show a private member of a generic `impl` that a public signature selects, as
  `Box(T).Hidden`, and a specialization's private member selected as `Box(string).Inner`. A group
  in an `impl` no longer shows a private package procedure spelled like its member, and an interface
  requirement's binding is no longer taken for a private declaration of the same name
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- `-doc` no longer lists a private declaration that only a `when` branch the target skips names.
- `L0260` no longer warns about a doc comment on a field of a type written in an enum member's value,
  a file-scope `static_assert`, a `where` clause, or an interface requirement's expression, and
  hover no longer shows a doc comment `L0260` reports, as one above a local
  ([Doc comments](docs/design.md#doc-comments)).
- `L0755` reads a `/DEFAULTLIB` directive quoted as a whole, as
  `#pragma comment(linker, "\"/DEFAULTLIB:msvcrt.lib\"")` writes it. An object asking for the
  dynamic C runtime that way linked it without the warning
  ([C runtime](docs/compiler-guide.md#c-runtime)).
- `L0755` on a static library says the second C runtime arrives if the linker takes the objects
  that ask for it. It said the program would hold two runtimes, though the linker may take only
  objects compiled for the static one.
- A test build selects its test before it initializes the providers
  ([Test procedures](docs/design.md#test-procedures)). A `default_allocator` or `default_logger`
  factory saw the test's name in `os.args`, and with a name no test has it ran before the
  process ended with status 2.
- `u.as(.label)` builds its `Option` in storage that later full expressions reuse
  ([Inspecting a union](docs/design.md#inspecting-a-union)). With a 64 KiB payload, 24
  `_ = value^.as(.blob);` statements in one procedure took a whole option slot each and
  overflowed the stack.
- A union constant writes its active payload, and storage that is all zero is one
  `zeroinitializer`. A global `.tiny(7)` of a union with a `[65536]u8` variant took 196,674
  characters of LLVM IR, and a constant holding a pointer spelled every zero of its padding.
- A `[]mut` literal in a `thread_local` initializer has an array for each thread, also inside a
  record, a union, a fixed array, or another slice literal
  ([Slice literals](docs/design.md#slice-literals)). Every thread's view pointed at one shared
  array, so with `xs: thread_local []mut int = []mut int{0};` a second thread saw the first
  one's `xs[0] += 1`, and two threads could write the same element at once. A thread's view is
  installed when it first attaches to the runtime, which now calls the program's
  `loke_rt_v1_program_tls_init`.
- Under `-g`, a debugger shows a `static` or `thread_local` local with its procedure's locals, as
  it shows a C function-scope static; neither had a debug record. The built-in `string_view` is
  named `string_view$` in the PDB, as `string` is `string$`, so a local type called `string_view`
  no longer takes the view's natvis rule and leaves the view's text unshown
  ([Common options](docs/compiler-guide.md#common-options)).
- Structural `==` and `!=` compare parts in order and stop at the first unequal one, at run time
  as at compile time ([Comparison operators](docs/design.md#comparison-operators)). Comparing
  records whose first fields differ ran a later field's own `==` in the executable, which a
  constant of the same comparison skipped, so a panicking `==` there failed only at run time.
- Hashing an `i128`, a `u128`, or an enum over one, as a map key or a part of one or through
  `hash`, folds both 64-bit words, at run time and at compile time alike
  ([Maps](docs/design.md#maps)). It read only the low word, so
  keys that differed only in the high word hashed alike, and inserting `n` of them into a map
  probed quadratically: 80000 keys `u128(i) << 64` took 5.7 s, and now take 0.06 s.
- A field or element of a named constant that is over the by-value limit is copied out of it,
  as `d := P.inner;` or `Wrap{inner = P.inner}` do
  ([Materialization](docs/design.md#materialization)). The compiler stopped with `L0405`,
  "a resolved place has no storage", and no source location: for a field over 4096 bytes in
  0.10.0, and over 128 bytes since that limit was lowered.

## [0.10.0] - 2026-11-16

### Breaking changes

- A record keeps the regions of its fields through a conversion to or from a `distinct` type
  of it ([Region tracking](docs/design.md#region-tracking)). With `Wrapped :: distinct Maker`,
  `wrapped := Wrapped(Maker{arena.allocator()}); held := build(wrapped);
  free_all(arena.allocator());` compiled, and so did returning `held` or storing it in a
  global, though `build` allocates `held` in `arena`: a call given the converted record whole
  forgot the region of the handle in it. Each is now `L0537`, `L0592`, `L0536`, or `L0732`, as
  for the record before its conversion. Upgrade by ending the use of the owner before its
  region is reset or ends.
- A carrier that a `foreach` binding copies out mutably on one path of its body and only reads
  on another stays suspended, for a read too, while the copy is live ([Weakening and
  reborrows](docs/design.md#weakening-and-reborrows)).
  `foreach (&mut two in twos) { if (c) { kept = two.b; break; } else { total += two.b^.value; } }
  seen: ^Node = twos[0].b; kept^.value = 2;` compiled, with `seen` a live read-only pointer to
  the node `kept` writes: the binding's copy took the capability of whichever use the body
  wrote last. It is now `L0641`. Upgrade by ending the use of the copy before reading through
  the element.
- `static` and `thread_local` are reserved words ([Keywords](docs/grammar.md#keywords), rationale
  under ["Keywords as member names, and contextual keywords"](docs/comments.md#keywords-as-member-names-and-contextual-keywords)).
  They were contextual: a storage modifier after a declaration's `:` only when a type or `=`
  followed, and otherwise a name, so `static(int)` applied a type named `static` and a static
  unlabeled record needed an alias. `n: static (int, bool);` now declares one directly. Like every
  reserved word they still name a field, an enum member, or another member, and an attribute value
  may be a reserved word, so `@(escape=static)` is unchanged. A local, parameter, or file-scope
  declaration named either word is now `L0206`, `L0220`, or `L0237`. Upgrade by renaming it:

  ```
  static :: struct($T: type) { v: T }           // before
  Static :: struct($T: type) { v: T }           // after
  ```
- Mutable slicing is written `a[mut lo:hi]` ([Slices](docs/design.md#slices), rationale under
  ["Mutable slicing is written `a[mut lo:hi]`"](docs/comments.md#mutable-slicing-is-written-amut-lohi)).
  `&mut a[lo:hi]` was a slicing form in the address operator's spelling: a slice is a value, so
  `&a[lo:hi]` was an error, and the prefix took every suffix after the slice, so a member of the
  result needed parentheses. `(&mut values[:]).indexed()` is now `values[mut :].indexed()`. The
  earlier spelling is `L0750`, and `mut` in an index, `a[mut i]`, is `L0263`; `&mut a[i]` is still
  the address of an element. Upgrade by running `lokec <file or directory> -migrate`, which moves
  each `mut` and leaves the parentheses, which can then go:

  ```
  fill(&mut buffer[:]);                          // before
  fill(buffer[mut :]);                           // after
  ```
- An allocator that a parameter received inside a record or an `Option`, by value or `inout`, names
  its argument's region, as one passed alone or behind a pointer does
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
  It was a region of unknown provenance, which the escape checks accept: with
  `Maker :: struct { allocator: Allocator }`, a `build(maker: inout Maker)` returning an owner made
  `via maker.allocator` let its caller return storage of a local arena, and send an owner built with
  a received allocator to another thread. These are now `L0592` and `L0726`, as they are when the
  record is passed as `^Maker`. Upgrade by building the owner with an allocator that outlives it, or
  by using it before the arena ends.
- An owned element of a `foreach` over a user iterator is also in what the loop's iterable leads to
  when its `next` hands back what the iterator reaches: an owner taken out of a queue the iterable
  points at, or built with an allocator it holds. Only the regions of the iterated value itself
  counted, so `foreach (job in Drain{&mut queue}) { return job; }` returned an owner backed by a
  local arena, which is now `L0592`, and sending such an element to another thread is `L0726`, as
  both were with `next()` called by hand. Upgrade by cloning the element with an allocator that
  outlives the loop's storage.
- A call through a `dyn proc` view gives the callable the regions of the handles and owners it
  captured ([Allocators and tasks](docs/design.md#allocators-and-tasks)): a view made by a conversion
  views what it was converted from. The view was in no region, so two tasks calling through
  `(dyn proc(n: i32) -> int)(build)`, with `build` capturing a record that holds an arena's
  allocator, both allocated from that arena unchecked. This is now `L0732`, and where a captured
  `Allocator` alone was already rejected the report names the arena. A callable that captured the
  default allocator is no longer rejected. Upgrade by giving each task an arena of its own.
- A task holds, until the join, the borrows found through the storage it is lent or given, at any
  depth ([Task borrows and the join](docs/design.md#task-borrows-and-the-join), rationale under
  ["Tasks that borrow, joined by their block"](docs/comments.md#tasks-that-borrow-joined-by-their-block)). A spawn held only its arguments'
  own loans, so with `h := Holder{view = data[:]}` the parent could write `data` after
  `spawn read(&h)` while the task read it through `h.view`, a data race the compiler accepted; the
  same held for an element of a lent container and a field of a moved record. Such a write is now
  `L0511` or `L0512`, as it is when the view itself is the argument. Upgrade by writing before the
  spawn or after the block, or by giving the task a copy of what it reads.
- A returned construction transfers the owned locals it is built from
  ([Returned constructions](docs/design.md#returned-constructions), rationale under
  ["Returned constructions"](docs/comments.md#returned-constructions)). `return list;` moved a managed
  local or `move` parameter, while `return .ok(list);`, `return .err(list);`,
  `return Pair{list, 1};`, and `return a if flag else b;` cloned it with warning `L0507`, and were
  `L0503` for a move-only value. The payload of a variant construction, an element of a composite
  literal, and an arm of a conditional expression now transfer when the returned value names the
  local once, nested to any depth, so `return .ok(move(list));` can drop its `move`. Two programs
  that compiled through the clone are errors, as they are for a plain `return list;`. A deferred
  statement that reads the local, an `errdefer` on a failure included, is `L0500`, with a note at
  the `return`; a local whose storage ends with the procedure, such as one built `via` a local
  arena, is `L0592`. Upgrade by writing `.clone()` on the operand where the copy was meant. A local
  named twice in the returned value, a field of a local, a borrowed parameter, and an argument of a
  call are copied as before.
- Last-use transfer covers the operands of a construction that a binding or an assignment takes as
  its value ([Last-use transfer](docs/design.md#last-use-transfer), rationale under
  ["Last-use transfer of construction operands"](docs/comments.md#last-use-transfer-of-construction-operands)).
  `copy := list;` moved `list` when nothing read it again, while `p := Pair{list, 1};`,
  `r = .ok(list);`, and `pick := a if flag else b;` cloned it with warning `L0507`. The payload of a
  variant construction, an element of a composite literal, and an arm of a conditional expression
  now transfer at the local's last use, nested to any depth, when the statement names the local
  once; a written `move(list)` there can be dropped. The transfer is checked as a written `move`
  is, as it already was for `copy := list;`, so two programs that compiled through the clone are
  errors. A borrow of the local that a callee stored through a pointer and that is still in use is
  `L0512` at the operand; a local built `via` an arena that ends before the destination does is
  `L0537`. Upgrade by writing `.clone()` on the operand where the copy was meant. A local the
  statement names twice or that is read afterwards, a destination with a `via`, a move-only local,
  and an operand of a construction passed as an argument, to `box`, or to an insertion are handled
  as before.
- A union's storage is the compiler's choice ([Representation](docs/design.md#representation),
  rationale under ["Union layout is the compiler's"](docs/comments.md#union-layout-is-the-compilers)).
  design.md specified the payload region, the tag's width and position, and its values, while
  [releasing.md](docs/releasing.md#version-policy) said such layout may change in any release. The
  specification now promises three things: a size and alignment that are constants of a release
  and target, an all-zero designated zero, and the null niche that makes `Option(^T)` one address.
  The compiler's layout is unchanged and is described under
  [Union layout](docs/compiler-architecture.md#union-layout). Upgrade by removing what depends on the
  rest: a `static_assert` on the size of a union other than a null-niche one, and unchecked code
  that reads a tag or builds a union from bytes. Read a variant with `switch`, and build one with
  its constructor.
- A procedure value that already has a type converts to or from a
  [distinct procedure type](docs/design.md#distinct-types) only where the conversion is written
  (rationale under ["Distinct types"](docs/comments.md#distinct-types)). With
  `Handler :: distinct proc(n: int) -> int`, a variable `f: proc(n: int) -> int`, and `h: Handler`,
  each of `h = f`, `f = h`, and passing either where the other type is expected compiled; they are
  now `L0310`, with a note naming the conversion. A named procedure or a procedure literal still
  converts unwritten, as in `h: Handler = twice`, and a `Handler` is still called directly and still
  converts to a `dyn proc` view. Upgrade by writing `Handler(f)` where the compiler reports a
  procedure value, and the wrapped type where it reports a `Handler`, as
  `(proc(n: int) -> int)(h)` or through an alias for that type; `lokec -migrate` does not rewrite
  these.
- A struct field no longer promotes its own fields: `using` before a field's name is removed
  ([Structs](docs/design.md#structs), rationale under
  ["Promoted struct fields"](docs/comments.md#promoted-struct-fields)). With `using position: Vec3`,
  `entity.x` selected `entity.position.x`. The field is now `L0241`, and once `using` is deleted a
  selector that relied on it is `L0363`. Upgrade by deleting `using` and writing the field's name in
  each selector the compiler reports, as `entity.position.x`; `lokec -migrate` does not rewrite
  these. `using` is an ordinary identifier, so a field may still be named `using`.
- No [variadic pack](docs/design.md#variadic-parameters) outlives its call, as a `..^T` pack's lent
  values already did not. `give :: proc(values: ..int) -> []int { return values; }` compiled and
  left the caller a view of the ended pack; it is now `L0644` at the parameter, and keeping the
  pack, or a borrow of an element in it, in storage that outlives the call is `L0646` at any escape
  level. That `L0646` said the pack was not written `@(escape=static)`, which `L0648` then rejects
  on a `..int`; it now says the pack lives only for the call. What the elements hold is still
  bounded by the escape level. Upgrade by taking a slice, `values: []int`, where the result or the
  kept storage is meant to view the caller's values.
- A slice read out of a place, as `halves.left` or `p^.rest`, is suspended while what
  [`split_at_mut`](docs/standard-library.md#splitting-a-mutable-slice) or
  [`chunks_mut`](docs/standard-library.md#chunks-of-a-mutable-slice) made of it is in use, as a named
  slice is. `inner := halves.left.split_at_mut(1); halves.left[0] = 5; inner.left[0] = 1;`
  compiled, and so did keeping a chunk of `halves.left.chunks_mut(n)` past a write through
  `halves.left`, which left two mutable views of the same elements. These are now `L0641`. Upgrade
  by finishing with the halves or chunks before using the slice they were taken from.
- An `Allocator` read from a global is a region of unknown provenance wherever it is used
  ([Allocators and tasks](docs/design.md#allocators-and-tasks)). An owner built `via` one counted as
  the default provider's, so two tasks of a `parallel` block that each built or grew such an owner
  compiled, and could use one arena at once. They are now `L0732`. Upgrade by passing each task an
  allocator of its own, or by building with the default provider.
- A [tree input](docs/compiler-guide.md#trees) skips a directory whose name begins with `_`,
  as it skips one beginning with `.`, so a project can keep packages meant not to compile there and
  still test its whole tree. A package under such a directory was tested and is now passed over.
  Upgrade by renaming the directory, or by naming it as an input of its own.
- An unfixed integer constant compared with an unfixed floating constant is compared exactly
  ([Comparison operators](docs/design.md#comparison-operators)). One within the float range was rounded
  to `f64` first, so `(1 << 53) + 1 == 9007199254740992.0` was `true`; it is now `false`, as a
  comparison of an integer past the float range already was exact. Upgrade by writing the float, or
  converting the integer with `f64(...)`, where the rounded comparison was meant.
- A generic record's `hook(copy)` decides how it is copied only in the block of its `hook(drop)`
  or in one over every instance, such as `impl Cell($T)`
  ([Lifecycle hooks and resource types](docs/design.md#lifecycle-hooks-and-resource-types)). A copy hook
  written only in `impl Cell(int)` beside a drop hook in `impl Cell($T)` compiled, and gave
  `Cell(string)` the generated copy with no attribute saying so. It is now `L0747`. Upgrade by
  adding a `hook(copy)` to the drop hook's block or a general one, bounded with `where` if some
  instances cannot copy; the specialized hook still overrides it for `Cell(int)`. Where no
  instance needs its own copy, remove the specialized hook and write `@(move_only)` or
  `@(fieldwise_copy)` instead, since either beside a `hook(copy)` is an error.
- [`@(require_results)`](docs/design.md#require_results) and
  [`@(deprecated)`](docs/design.md#deprecatedstring) bind a generic procedure's declaration, so they hold
  for every instance: a bare call of a generic `@(require_results)` procedure, free or a method, is
  now `L0612`, and a result bound and never read is `L0698`, as for any other procedure. Both
  compiled. A deprecated generic procedure or operator, a deprecated method, a deprecated member
  chosen from a group, and a deprecated conversion hook reached as `T(value)` now warn with `L0611`
  at each use; only a plain named call and a non-generic operator did. Upgrade by using the result
  or discarding it with `_ = ...`.
- A cursor stepped through itself, as `cur := head; cur = cur^.next;`, is a copy of the `next` it
  came from ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)), however it was given its
  new value: by name, through `p := &mut cur` as `p^ = p^^.next`, or in a record's field. A second
  copy of that `next`, as `other := head^.next`, while the cursor was live compiled and left two
  mutable paths to one node. These are now `L0641`. Reading below the cursor, as
  `cur^.next = cur^.next^.next`, is still no use of it. Upgrade by finishing with one copy before
  making the other.
- A borrow one element of a literal takes lasts until the literal is built, so a later element reading
  what it lends is `L0511`, as it is written as statements or as a call's arguments. `Views{&mut d, &d}`
  compiled, and growing `d` through the first left the second reading freed storage. Upgrade by
  reading what you need first, as `count := d.len(); Measured{&mut d, count}`.
- A parameter's [allocator region](docs/design.md#allocator-regions-and-region-provenance) at a call covers
  what the carriers its argument holds lead to, however many loads below. A `make` from
  `handles^.second^.allocator` with `handles: ^Handles`, or an `inout` record whose carriers a call
  copied a handle between, had no region the caller could see, so a reset while the result was live
  compiled and read freed memory. These are now `L0537`. Upgrade by passing the `Allocator` as a
  parameter of its own, or by ending the result's use before the reset.
- An adapter stored over a mutable view reports the copy it makes of its source as `L0507`, as other
  copies do: a clone that may allocate whatever its size, and any other past the copy-cost threshold.
  Upgrade by writing the `foreach` directly over the adapter call, which copies nothing.
- A foreign import whose path names nothing, `""`, `"system:"`, or `"system:.lib"`, is now `L0756`
  in every build mode ([Foreign system](docs/design.md#foreign-system)). It compiled and linked nothing.
  Upgrade by deleting the import: a foreign block needs none when another input of the link already
  defines what it declares.
- An allocator read through a carrier that a record parameter holds is one the analysis cannot name,
  as one read from the record itself already was. `make(.., holder.target^.allocator)` with `holder`
  a record, and a call copying one of its carriers' handles to another, had no region at all, so a
  reset while the result was live compiled and read freed memory. These are now `L0537`. Upgrade by
  passing the `Allocator` as a parameter of its own.
- A value read through a carrier a call returned is in what that carrier views, which the callee's
  result dependencies say it takes of each argument
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
  Where the argument was a parameter, as `same(holder)^.text` or `get(reader)^.text`, or the call was
  through a procedure value, the read was in no region, so a caller's reset while a copy lived on
  compiled and read freed memory. So did a read through a record built around a read-only pointer
  parameter, as `reader := Reader{holder}; reader.holder^.text`, whether in the body or in a callee
  it is passed to. These are now `L0537`. Upgrade by ending the copy's use before the reset.
- A value [`unsafe.take`](docs/design.md#uninitialized-capacity) reads out keeps the
  [allocator regions](docs/design.md#allocator-regions-and-region-provenance) it was in, as one `exchange`
  reads out does. It had none the analysis could name, so returning such a value from an arena of the
  frame, or storing it in the caller's storage or a global, compiled and read freed memory. These are
  now `L0592` and `L0536`. Upgrade by keeping the arena alive for as long as the value. In the other
  direction, `Small_Array.pop` and `remove` of an owning element, and any such `unsafe.take`, no longer
  report `L0537` against an unrelated arena that ends first.
- A procedure with a `$` parameter before a runtime one keeps its [result
  contract](docs/design.md#procedure-result-contracts). `pick($T: type, view: []int) -> []int` lost the
  borrow on its result, so dropping or writing the owner while the result was live compiled and read
  freed storage. The same mistake hid what such a body stores in or returns from its arguments, and
  which allocator region its result is in. These are now `L0511`, `L0512`, `L0513`, `L0537`, `L0536`,
  or `L0646`, as they are with the `$` parameter written last. Upgrade by ending the result's use
  first, or by writing `@(escape=stored)` on a parameter the body keeps.
- A `foreach` over the iteration protocol counts as the calls it makes: `iter`, `next` at each step,
  and the iterator's drop ([Global write effects](docs/design.md#global-write-effects)). So a `next` that
  writes or reads a global under a live mutable pointer of it is now `L0512` or `L0511`, and a procedure
  with such a loop has those effects. It compiled and aliased the global. Upgrade by ending the
  pointer's use before the loop, or by not touching the global from the iterator.
- A load through a pointer to a field reads that field ([Places and overlap](docs/design.md#places-and-overlap)).
  After `h := &mut r^.b`, `x := h^.to` holds what `r^.b.to` holds, so a program that stored a carrier
  there and went on using it beside `x` is now `L0641`. It compiled, as the load read the first field
  instead, and held two mutable paths to one place. Upgrade by finishing with one before using the other.
- What a callee draws from a provider reached through a viewed record's carrier is in that provider's
  region ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)),
  whether or not the record also owns one. So `build(holders[:])` over a `Holder` with a `^mut mem.Arena`
  field is now `L0537` if that arena ends while the result lives. It compiled and read freed memory.
  Upgrade by keeping the arena alive for as long as the result.
- A result drawn from a provider received in a variadic pack, or through a slice of pointers to
  providers, is in the region of the arenas it was given
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)),
  and a task using one reserves it ([Allocators and tasks](docs/design.md#allocators-and-tasks)). So
  `build(&mut arena)` over `build :: proc(arenas: ..^mut mem.Arena)` is now `L0537` if `arena` ends
  while the result lives, and the task is `L0732` beside a use of that arena's allocator. Both
  compiled and read freed memory. Upgrade by keeping the arena alive for as long as the result, and
  by giving the task an arena of its own.
- A pointer a call returned reaches what the call's result dependencies say, as
  [Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)
  requires, where it named nothing. Two unsound programs are now rejected. An owner stored through
  such a pointer, or a user `operator([])`'s, is held against a reset of its region (`L0537`), and an
  owner built by a provider reached through one, whether `held.get()` stored in a local or
  `pick(&mut arena)`, ends with that provider (`L0592`). Both compiled and read freed memory. Upgrade
  by keeping the region alive for as long as the owner is used.
- `delegate` sees what it forwards wherever that is written
  ([Delegating operators](docs/design.md#delegating-operators)), so an overload of the distinct type
  declared after the block is now the redeclaration `L0420`, as one written ahead of it already was.
  Upgrade by removing the `delegate` of that operator or the overload.
- What is wrong with a declaration is reported wherever the first question about it came from. A
  declaration first reached from a speculative check, such as a generic parameter's type, kept its
  answer and lost its report, so it compiled, or stopped with the internal `L0405`. A `$` parameter's
  own type is also checked where it is declared rather than at the first instance
  ([Generics](docs/design.md#generics)), so a generic nothing instantiates may now report `L0306`. Upgrade
  by fixing the reported declaration.
- A distinct slice or pointer with a `format` of its own is lent while it is printed, as that `format`
  may write through it ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). So
  `fmt.println(d, d)` over such a type is now `L0641`, where it compiled. Upgrade by printing it in two
  statements.
- A task using a provider through a pointer it received reserves that provider
  ([Allocators and tasks](docs/design.md#allocators-and-tasks)), so using its allocator in the parent or
  another task before the join is now `L0732`. Upgrade by giving the task an arena of its own.
- A generic union whose `@(zero=)` payload has no zero is `L0423` when a record names the instance in
  its own fields, as it is elsewhere
  ([Zero values and `@(zero=)`](docs/design.md#zero-values-and-zero)). Upgrade by designating a payload
  with a zero.
- A generic block's member takes only the attributes its kind allows, so `@(require_results)` on one
  naming a constant is `L0607`, as it is in any other block
  ([Attributes](docs/design.md#attributes)). Upgrade by removing the attribute.
- `or_else break` and `or_else continue` in a static `foreach` body are `L0455`, as any `break` or
  `continue` that would target the expansion is
  ([Static `foreach` expansion](docs/design.md#static-foreach-expansion)). Over a value with no elements the
  body compiled; with elements the exit was `L0368`, even in a runtime loop. Upgrade by testing the
  value and handling the failure in the body, or by moving the loop into it.
- A foreign block's rules are checked where they were let through
  ([Foreign system](docs/design.md#foreign-system)). A global written `x: T = ---;` is `L0625`, as the
  grammar says a foreign variable has no initializer; `a, b: i32 = ---, 1;` compiled and dropped the
  `1`. `@(link_name="")` is `L0608`; it compiled and emitted a symbol with no name.
  `@(c_vararg) a, b: ..` is `L0627`; it compiled with `b` unbound. A
  `@(default_calling_convention)` that is not `c` or `stdcall`, including `""`, is `L0618` at the
  attribute, where before it passed on a block with no procedure to report it on. Upgrade by
  removing the `= ---`, the empty attribute or the extra name, and by writing a convention the
  compiler accepts.
- Attributes on `impl` members and foreign declarations are checked as the
  [attribute categories](docs/design.md#attribute-categories) say, with `L0607`. On a member of a
  body-local `impl`, `@(public)`, `@(private)`, `@(export)` and `@(link_name)` are rejected as on any
  local; they compiled and did nothing. `@(export)` on a foreign declaration is rejected; it compiled
  and emitted nothing. A member of a generic `impl` now has its attributes checked as any other
  member's, so an unknown or misplaced one, or `@(test)` or `@(cpu_dispatch)`, no longer passes
  silently. `@(cpu_dispatch)` on an `impl` member or a foreign declaration is `L0607` rather than
  `L0739`. Upgrade by removing the attribute.
- A body-local `impl` whose subject names no type, such as `impl x` on a variable or `impl nope`,
  is now `L0406`, as at file scope. It compiled, and its members were never checked. Upgrade by
  removing the block or naming the type.
- A member of a generic `impl` that is not a constant, a procedure, or an associated type, such as
  `impl G($T) { x: int = 0; }`, is now `L0406`, as in any other block. It compiled and the member
  was dropped. Upgrade by removing the member, or moving the field to the record.
- `string.from_runes` now takes one value argument, by position or named `runes`, as `string.from_utf8`
  takes one by position or named `bytes` ([string type conversions](docs/design.md#string-type-conversions)).
  Any other name, a spread and `inout` were accepted and ignored, and are now `L0561`. Upgrade by
  passing the slice by position.
- A static `foreach` binding and the names of an expanded case now take the checks of any local
  ([Variable declarations](docs/design.md#variable-declarations)). `x := 7; foreach ($x in 0..<2)` and
  `variant := 7; ... case $variant(p):` are `L0305`, also over an empty iterable; `foreach ($a, $a
  in R)` and `case $s(s):` over a payloadless variant are `L0304`. They compiled, and the last name
  bound won. Upgrade by renaming the binding.
- A static `foreach` over a record binds as the runtime form does
  ([Destructuring](docs/design.md#destructuring)). Over another package's nominal record, `$a, $b` is now
  `L0708`; it compiled and relied on a field order that package may change. A padding field no
  longer counts, so over `struct { a: int, _: [4]u8, b: int }`, `$a, $b` now compiles, and each name
  takes the field it names. Upgrade by binding the whole value and selecting its fields by name.
- `break` or `continue` in a `defer` inside a static `foreach` body is `L0455` however many elements
  the iterable has ([Static `foreach` expansion](docs/design.md#static-foreach-expansion)). Over an empty
  iterable it compiled, and otherwise it was `L0368`, "only valid inside a loop", even inside one.
  Upgrade by deleting it, since a deferred statement cannot leave its construct.

- A file-scope `when` now waits for a branch that may shadow a predeclared name it reads, directly or
  through a declaration ([when statement](docs/design.md#when-statement)). A condition that read a
  predeclared `string` and took one branch, while another `when` declared `string`, now reads that
  declaration and may take the other. One whose own branch declares the name is now `L0389`, where it
  compiled and read the predeclared name. Upgrade by renaming the declaration in the branch.
- A `distinct` type that declares one half of `==` and `hash` is now `L0586` as a part of a map key,
  as it already was as the key itself ([Maps](docs/design.md#maps)). With `D :: distinct S` declaring a
  coarser `==`, `map[Holder]int` over `struct { d: D }` paired it with `S.hash`, and two keys that
  compared equal could both be stored; a lone `hash` on `D` was silently ignored. Upgrade by declaring
  both on `D`, or neither.
- `typeid_of(T).hash(seed)`, alone or within a record or array, is now `L0341` in compile-time
  evaluation ([`type` and `typeid`](docs/design.md#type-and-typeid)). It folded to the nil `typeid`'s hash,
  which no run of the program computes. Upgrade by hashing at run time.
- A move-only field or element of a temporary, as a `spawn` argument or receiver, is now `L0728`
  ([Spawn statements](docs/design.md#spawn-statements)). It compiled, and the task read storage the
  parent had already dropped. Upgrade by binding the temporary to a local declared before the
  block, and lending that.
- A managed place as the replacement of `exchange` is now `L0501`
  ([Exchange](docs/design.md#exchange)). `exchange(inout a, b)` on a `[dynamic]int` stored `b`'s bits
  unmoved, so both owned one allocation and the program corrupted its heap. Upgrade by writing
  `move(b)`, or `b.clone()` to keep it, as a part such as `h.items` must.
- A map's `find_or_insert`, `try_insert` and `remove`, a `sort` or `reverse_sort`, and a `switch` on
  a value now count the code of the program they run
  ([Inferred effects](docs/design.md#inferred-effects)). With `p := &mut counter` still in use, a
  `hook(drop)` of the map's element or key, an `operator(<)` of the sorted element, or an
  `operator(==)` of the switched type that writes `counter` is now `L0512`; each compiled, and a hook
  clearing a global left a live view dangling. Upgrade by ending the borrow before the operation.
- Every task of a `parallel` block now reserves what a `thread_local` owner's `hook(drop)` uses when
  its thread exits ([Globals while tasks run](docs/design.md#globals-while-tasks-run)). A hook that
  allocates through an `Allocator` read from a global makes a block of two tasks `L0732`, where it
  compiled and both could use that region at once. Upgrade by having the hook use its owner's
  allocator, or by giving each task what it needs rather than a `thread_local` owner.
- An instance of a generic operator is held to the operator's shape
  ([Operator declarations](docs/design.md#operator-declarations)), so `operator(==) proc(a, b: V($T)) -> int`
  is now `L0416` where an instance is made. It compiled, and `a == b` was an `int`. Upgrade by giving
  the operator the result its symbol takes.
- `delegate` of a symbol is now `L0420` when a block of the distinct type declares an overload of it
  with the type in any operand position, not only the first
  ([Delegating operators](docs/design.md#delegating-operators)).
  `impl W { delegate(*); r :: operator(*) proc(s: f64, w: W) -> W { ... } }` compiled. Upgrade by
  writing every overload of that symbol by hand.
- A `slot` whose written `self` type is not the interface's subject is `L0442`
  ([Interface bodies](docs/design.md#interface-bodies)). `slot f: proc(self: int) -> int;` in
  `interface($T: type)` compiled and was never met. Upgrade by writing the subject, or no type.
- A slot written with a calling convention is met only by a method with that convention
  ([Interface bodies](docs/design.md#interface-bodies)). `slot f: proc "c" (self) -> int;` was met by a
  Loke method and not by a `proc "c"` one. Upgrade by removing the convention from the slot, or by
  giving the method the one the slot names.
- `dyn I` over a slot written `proc(self, other: Self)` is now `L0463`
  ([Dyn compatibility](docs/design.md#dyn-compatibility)), as `proc(self: Self, other: Self)` already was.
  It compiled and misread `other` at run time. Upgrade by taking the other value through a `dyn I`
  view or a concrete type, or by keeping the interface static-only. A slot with no parameters no
  longer crashes the compiler when viewed: it is `L0442` and `L0463`.
- The parser now rejects four shapes [grammar.md](docs/grammar.md) never admitted. A capture clause with
  no body, `T :: proc() capture(y);`, is `L0259`: it compiled and dropped the clause, so `y` need not
  have existed; write a procedure type with no clause. `-> !` on a procedure type in result position,
  `f :: proc() -> proc() -> ! { ... }`, is `L0257`, as it is elsewhere: calls through it never
  diverged, so remove the `!`. A parenthesized slice, `&mut (a[1:2])`, is `L0357`, as `&(a[1:2])` is:
  write `a[mut 1:2]` for mutable slicing. Attributes on an empty statement, `@(x) ;` in a body, are
  `L0206`, as at file scope: they applied to nothing, so remove them.
- An extension `operator([]=)` no longer takes a store that built-in indexing answers
  ([Operator lookup and overload resolution](docs/design.md#operator-lookup-and-overload-resolution)):
  with `impl [3]int { set :: operator([]=) ... }`, `a[0] = 1` now writes the element, as a read
  already ignored an extension `operator([])`. Upgrade by calling the procedure by name.
- `@(export)` on a member of a generic `impl` block is now `L0438`
  ([`@(export)`](docs/design.md#export)). It compiled and exported nothing. Upgrade by removing it, or by
  exporting an ordinary procedure that calls the member.
- A slice or field of a user unary, `operator([])` or `operator([:])` result is now `L0513` when
  used after its statement, as one of a binary operator's already was
  ([Temporaries and procedure boundaries](docs/design.md#temporaries-and-procedure-boundaries)).
  `first((-m)[:])` compiled and read the temporary after it was dropped. Upgrade by binding the
  result to a local first.
- A carrier bound by destructuring, as `out, n := holder`, now reaches what the field's carrier
  points at, so an owner stored through it counts against a later reset or a local region, as
  through `out := holder.output` (`L0536`, `L0537`,
  [Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
  It compiled and left the owner dangling. Upgrade by keeping the allocator's region alive as long
  as the destination.
- Comparing records at compile time when a part has no compile-time comparison, such as a
  `typeid_of` against a forged `typeid`, is now `L0341`, as comparing those parts alone is
  ([Compile-time procedure evaluation](docs/design.md#compile-time-procedure-evaluation)). It folded to
  "different". Another part that differs still answers it. Upgrade by comparing at run time.
- A map's `iter_mut` is now a mutable borrow of the map, as a dynamic array's is
  ([By-reference iteration](docs/design.md#by-reference-iteration)), so reading the map while an
  entry is still in use, or taking a second iterator, is now `L0511`. It compiled, though the
  loan was meant to be exclusive. Upgrade by finishing with the entry before using the map
  again.
- A task whose call passes one callback to several arguments, as in
  `both :: proc(f: proc(out: ^mut ^int), a, b: ^mut ^int) { f(a); f(b); }`, is now `L0730` when
  the callback leaves a borrow of `thread_local` storage in either
  ([Borrows crossing between tasks](docs/design.md#borrows-crossing-between-tasks)). Only the first
  argument used to be checked, and a procedure value that may be either of two only as the
  first. Upgrade by not returning that borrow across the task.
- An unfixed integer too large for a float no longer meets an unfixed float
  ([Number literals](docs/design.md#number-literals)): `(1 << 2000) + 1.5` is now `L0352`. It compiled,
  reading the integer as `0`. A comparison, as in `(1 << 2000) > 1.5`, still orders the exact values.
  Upgrade by writing a value a float can hold.
- A distinct type converts only as written in more places
  ([Distinct types](docs/design.md#distinct-types)): `r: rawptr = P(&n)` with `P :: distinct ^int` is now
  `L0310`, and `S("a") + view` and `S("a") == T("b")` with distinct strings are `L0354`. `a && b` on
  a `distinct bool` is `L0318`, as `!a` was `L0317`. `d: D = 1 << n` with `D :: distinct int` is
  `L0310`, as `D(1) << n` was `L0318`. Upgrade by writing the conversion.
- A constant zero divisor lane of an integer vector is now `L0319`
  ([Lane-wise operators](docs/design.md#lane-wise-operators)), in `v / 0`, `v % Z` and `v /= 0`, as a
  scalar's is. They compiled and panicked at run time. Upgrade by removing the division.
- `-C` and `~C` on a constant vector are now constants ([Lane-wise
  operators](docs/design.md#lane-wise-operators)), so `v << -C` with a positive `C` is `L0356` and
  `-C` overflowing a lane is `L0397`. They compiled and panicked at run time. Upgrade by removing
  the negative count.
- `Simd(inout f32, 4)` and `Range(inout int)` in value position, as in `size_of`, are now `L0681` and
  `L0689`. They compiled and ignored the mode. Upgrade by removing it.
- Only a scalar of the lane type splats, constant or not
  ([SIMD vectors](docs/design.md#simd-vectors)): `v: Simd(f32, 4) = N` with `N : i64 : 3`, and
  `f32_vector + i32(1)`, are now `L0310`. They compiled, converting the constant. Upgrade by writing
  the lane type, `f32(N)`.
- An array literal's key must have an integer or rune type, as an index does
  ([Fixed arrays](docs/design.md#fixed-arrays)): `[2]int{C.B = 1}` with an enum `C` is now `L0362`.
  Upgrade by writing `int(C.B)`.
- A constant zero divisor of a rune is `L0319` ([Integer operators](docs/design.md#integer-operators)):
  `r % 0` and `r /= 0` compiled and panicked at run time.
- A map named only inside a `Box`, as in `p: Box(map[f64]int)`, now has its key checked: a key
  that cannot be hashed is `L0586` where the map type is named ([Maps](docs/design.md#maps)). It
  compiled. Upgrade by keying the map by a hashable type.
- A destructuring assignment to a destination that would view or splat its field, such as
  `v, n = record` with a `string` field and a `string_view` `v`, is now `L0310`
  ([Destructuring](docs/design.md#destructuring)). It compiled, and wrote the field's bytes past the
  destination. Upgrade by assigning that field by name.
- A provider received through a `move` parameter is now a region of the procedure, as a local one
  is: returning what it backs is `L0592`, and ending it while something it backs is live is `L0537`
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
  Replacing a provider through a `&mut` loop element or case binding also ends its region, as through
  a pointer, and `return` is `L0537` when a panic in it would end a region under an older owner,
  however its value is evaluated. These compiled, and read freed memory. Upgrade by ending the owner
  first.
- A `defer` or `errdefer` reading a local that is dead where a later statement may panic is now
  `L0500`, as it is at an exit ([defer statement](docs/design.md#defer-statement)). It compiled, and read
  a moved or unset value during the unwind. Upgrade by giving the local its value before the
  `defer`.
- `source_location(<entity>)` takes a variable or a procedure, as
  [its section](docs/design.md#source_location-or-source_locationentity) says; naming a type, a
  constant, a package, or a built-in is now `L0573`. Upgrade by naming a variable or a procedure.
- A `make` length, capacity, or reservation is an `int`, so a distinct integer is now `L0579`.
  Upgrade by converting it: `make([dynamic]int, int(count))`.
- `unsafe.transmute` of a type written where the value goes is now `L0688`, where an empty target
  type accepted it as a zero-sized value. Upgrade by passing a value.
- `-define` of an integer that names no variant of a `build_config`'s enum default is now `L0388`,
  rather than making a value that is no member of the enum. Upgrade by passing a variant's value.
- `f16` at a foreign boundary, directly or as a record's field, is now `L0619`: the Win64 C ABI
  does not classify it ([Foreign-ABI-safe types](docs/design.md#foreign-abi-safe-types)). Upgrade by
  passing an `f32`, or by passing a `^f16`.
- A struct's or union's attributes are now written on its declaration, and `move_only` is
  the attribute `@(move_only)`, no longer a reserved word
  ([Attributes](docs/design.md#attributes)). Attributes in the type, and `move_only struct`, are
  now `L0750`. Upgrade by running `lokec <file or directory> -migrate`:

  ```
  Header :: struct @(packed) { ... }             // before
  @(packed) Header :: struct { ... }             // after

  @(public) Window :: move_only struct @(thread_affine) { ... }
  @(public, move_only, thread_affine) Window :: struct { ... }

  Generic :: struct($N: int) @(align=N) { ... }
  @(align=N) Generic :: struct($N: int) { ... }
  ```

- An owner built from a provider inside a `Shared` payload may not outlive any strong handle holding
  it, which is now `L0537`, and one built from it or through a local pointer to a provider may not be
  returned, which is now `L0592`; `some_map.try_insert` on a map holding providers ends their regions, also
  `L0537` while an owner backed by one is live; and `clone()` of a type holding a `hook(copy)` taking
  `self: ^` borrows its receiver, so its result may not outlive it (`L0526`, `L0512`). Upgrade by
  ending the owner first, or by giving the hook a value `self`.
- A declared `Iterator` or `Mut_Iterator` that disagrees with `iter` or `iter_mut`, or a declared
  `Item` that disagrees with `next`, is now `L0694` whether or not anything looks it up, and in
  whatever order the members are declared ([Iteration protocol](docs/design.md#iteration-protocol)).
  Upgrade by correcting the declaration or removing it.
- A generic procedure ending with `---` is now `L0630`, as a plain one is. It compiled while uncalled.
  Upgrade by giving it a body or removing it.
- `box(d, pick(&mut d))`, whose allocator operand writes the managed place being boxed, is now
  `L0511`, as the same two operands of a call are ([Evaluation order](docs/design.md#evaluation-order)).
  It compiled, and cloned freed memory. Upgrade by evaluating the allocator first.
- `sync.Atomic(T)` of a union that only has `Option`'s shape is now `L0662`
  ([`core:sync`](docs/standard-library.md#coresync)). Upgrade by using `Option(^T)`.
- `@(required)` with `@(initialized)` on one field is now `L0691`, and `@(require_results)` on an
  interface is `L0607`. Neither had any effect. Upgrade by deleting the attribute.
- `lokec` takes at most one of the options that select what a run does, such as `-fmt`, `-doc` and
  `-dump-ast`, and a second is a usage error. Before, the first in an internal order won silently.
- `string` -> `string_view` no longer applies to a distinct type on either side, as the
  [conversion list](docs/design.md#implicit-type-conversions) says and as `distinct [3]int` -> `[]int`
  already did not. `s: string_view = Name("abc")` with `Name :: distinct string` is now `L0310`.
  Upgrade by writing the conversion: `string_view(string(name))`.

- A `union` or `enum` is now written only as the value of a constant declaration, as a
  `struct` already was ([Unions](docs/design.md#unions),
  [Enumerations](docs/design.md#enumerations)). `f :: proc(k: enum { A, B })`, `field: union { a:
  int, none }`, `[size_of(enum { A, B })]u8`, and `distinct enum { A }` are now `L0717`.
  `-migrate` cannot rewrite these, since each needs a name. Upgrade by declaring the type,
  or with an [anonymous union](docs/design.md#anonymous-unions) `(a: int | none:)` for a union
  whose identity need not be nominal. A generic argument no longer reaches the
  [success shorthand](docs/design.md#success-returns) through an inline definition, because
  there is none.
- A read-only copy of a carrier that comes to hold a reborrow of a mutable one later in a loop
  is now a reborrow of it too ([Weakening and
  reborrows](docs/design.md#weakening-and-reborrows)). This compiled, and read `x` through `y` while
  it wrote `x` on the second time round, and is now `L0641`, as are the same with a field, a
  record, a view, a literal, a call's result, a spawned argument, or a load through a pointer:
  `r: ^int = other; for (i := 0; i < 2; i += 1) { y := r; x^ = 1; z := y^; r = x; }`.
  Upgrade by ending the use of the copy before the write.
- An `assert` or `panic` report now holds what each argument prints until it has printed
  the last ([Built-in procedures](docs/design.md#built-in-procedures)), so a later argument
  cannot write it. `assert(false, "m", p, grow(p))` with `p: ^mut Node` compiled when `Node`
  held a borrow, and printed the changed value, and so did the same with a slice of such
  records and with `bump(p^.value)` or `bump(&mut x)` writing what `p` reaches. Each is now
  `L0641` or `L0511`. Upgrade by evaluating the argument into a local first.
- A copy now holds what its source holds across the reads of its `hook(copy)`, and a copy
  last-use transfer makes a move counts as the
  [global effects](docs/design.md#global-write-effects) say.
  `t := Tagged{&mut counter}; u := t;` compiled though the hook read `counter` while handed
  a mutable pointer to it, and a `u := t;` that was `t`'s last use added no read to the
  procedure's effect. Each is now `L0511`. Upgrade by ending the use of the borrow before
  the copy, or with `move(t)`, which runs no hook.
- A call given a read-only carrier now uses the mutable carriers stored behind it, as a
  callee may write through them
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
  `y: ^int = l^.a; write(l); z := y^;` with `write :: proc(p: ^Pair) { p^.a^ = 1; }` compiled
  with a live read-only copy of what the call writes, whatever the call's body did, and so
  did the same with a read-only view, a record holding one, or an indirect call. A method
  taking `self: ^` was already rejected. Each is now `L0641`. Upgrade by reading through the
  copy before the call.
- A store through a pointer redefined later in a loop now lands where that definition
  points too. `p := &mut r^.a; for (...) { p^ = other; y := r^.b; other^ = 1; y^ = 2;
  p = &mut r^.b; }` compiled with `y` and `other` live mutable paths to one place from the
  second iteration on, and is now `L0641`. Upgrade by keeping the pointer on one place in
  the loop, or by ending the use of the copy first.
- A carrier stored through carriers is now a reborrow wherever it is read back from.
  `t := s; t[0].to = other; x := s[0].to; other^ = 1; x^ = 2;` compiled with two live
  mutable paths to `other`, and so did the same stored through a pointer to an element, a
  view in a record, or a view behind a pointer, and `d^.append(Link{other})` followed by a
  read, `remove`, or `pop` through `d`, with `insert`, a spread, or a map's `try_insert`
  or `find_or_insert` alike. Each is now `L0641`. Upgrade by ending the use of the copy
  before using what it copies.
- Passing a record by value now uses what its carriers point to, as passing the carrier
  does ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). `copy :=
  holder.links[0].to; take(holder); copy^ = 1;` compiled with two live mutable paths to
  one place, whatever `take` did with them, and so did the same through a nested record,
  a union, a method taking `self: Holder`, an indirect call, or a moved record. Each is now
  `L0641`. Upgrade by ending the use of the copy before the call.
- A read-only argument to a task now keeps what it borrows through a mutable carrier
  read-only borrowed until the join, and a carrier loaded out of a field is lent as one
  passed by name is ([Task borrows and the join](docs/design.md#task-borrows-and-the-join)).
  `parallel { spawn read(carrier); carrier^ = 1; }` compiled with a data race, as did
  a read-only copy of the carrier, a view, or a record holding one, and
  `parallel { spawn write(link^.to); spawn write(link^.to); }` compiled with two tasks
  writing one place. Each is now `L0641`. Upgrade by writing after the join, or by
  giving the task what it writes alone.
- A record stored through a view parameter, and a carrier stored through a pointer to
  a local that holds one, now copy what they hold as a carrier stored alone does
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). After
  `links[0] = Link{carrier}; held := links[0].to;`, using `carrier` and `held` compiled
  with two live mutable carriers to one place, and so did `links[0] = links[1];` before
  a call given `links`, and `pointer^ = carrier; held := pointer^;`. Each is now
  `L0641`. Upgrade by ending the use of one before the other, or by replacing the
  place that holds the copy.
- A repeated array element's copy hook now counts its reads after the initializer
  is evaluated ([Fixed arrays](docs/design.md#fixed-arrays),
  [Global write effects](docs/design.md#global-write-effects)), with what the initializer
  and earlier elements hold in use. `[2]Tagged{0..=1 = Tagged{&mut counter}}` with
  `Tagged`'s hook reading `counter` compiled. It is now `L0511`. Upgrade by building
  the elements one at a time, or by not borrowing what the hook reads.
- A place destructure now counts the reads of the copy hooks of the fields it clones
  ([Destructuring](docs/design.md#destructuring),
  [Global write effects](docs/design.md#global-write-effects)), not those of the containing
  record's hook, which never runs. `tag, _ := pair` with `tag`'s hook reading `counter`
  compiled while `p := &mut counter` was in use, whatever `pair`'s own hook read. It
  is now `L0511`. Upgrade by destructuring before taking the borrow, or by ending the
  borrow first. A discarded field no longer counts, so `_, text := pair` is accepted
  there, where it was `L0511` when the discarded field's hook read the global.
- A [parametric alias](docs/design.md#parametric-aliases)'s body may not hold a
  `distinct` type at any depth. `Alias :: Option(distinct $T);` compiled and denoted
  an `Option` of a new type that no other spelling names; it is now `L0744`, as
  `Alias :: distinct Option($T);` already was. Upgrade by declaring the distinct type
  by name, or a generic `struct` or `union` for a new type in each application.
- An alias selected from a type declared in a generic body now counts as what it
  names ([One result](docs/design.md#one-result),
  [Success returns](docs/design.md#success-returns)), as a bare one does. With
  `impl Local { Outcome :: Result(T, int); Payload :: T; }`, `-> Local.Outcome`
  with `return;` compiled and is now `L0326`, reaching its end is `L0365`, and
  `-> Result(Local.Payload, int)` with `return x;` is `L0310`. Upgrade by writing
  `return .ok;` or `return .ok(x);`. `Local.Outcome` for `Result(Unit, T)` keeps
  its bare return.
- A question about a record's lifecycle no longer loses a hook written after it
  ([Lifecycle hooks and resource types](docs/design.md#lifecycle-hooks-and-resource-types)).
  A generic record's `where T == int` on a `hook(copy)` after
  `helper :: proc(self) where is_copyable(G(T))` left `G(string)` with a copy and a
  `helper`. It now has neither, so `b := a;` is `L0503` and `a.helper()` is `L0363`.
  Upgrade by writing `move(a)`, or a bound that the instance meets. A body-local
  record's hook now counts from the record's declaration, so a copy made before the
  block runs `hook(copy)`, `L0507` can report it, and a destructure there is `L0508`.
  Upgrade by binding the whole value. A block in a `when` whose condition names a
  constant declared after the record is `L0488` once the record has been used. Upgrade
  by declaring the constant first, or by moving the use after the block.
- An `assert` or `panic` report now holds a mutable pointer to plain data until it has
  printed ([Built-in procedures](docs/design.md#built-in-procedures)). After
  `p := &mut x;`, `assert(ok, "stop", p, write_through(p))` compiled, and printed what
  the later argument left. It is now `L0641`, as `fmt.println(p, write_through(p))`
  already was. Upgrade by calling it first: `done := write_through(p);`.
- An `inout` receiver reached through a pointer or slice is now a borrow of that
  place ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). After
  `p := &mut m; entry := p^.find_or_insert(3, 7);`, `p^.clear()` before a read of
  `entry` compiled and read the cleared map. It is now `L0641`, as is any use of `p`
  that reaches the place while `entry` is in use, and the same goes for a
  user method's `self: inout` result. So is an argument using the receiver:
  `d^[0].find_or_insert(grow(d), 7)` wrote into the storage `grow` had moved, and
  `d^.append(d^.len())` is now rejected as `a.append(a.len())` already was. Upgrade
  by reading the argument into a local first. What `p^.pop()` or `p^.remove(key)`
  hands back now also keeps the loans the element held.
- What is stored through a `&mut` binding of a user's iterator now reaches the
  storage the iterator may lend from
  ([By-reference iteration](docs/design.md#by-reference-iteration)). With a source holding
  `values: []mut Ro`, `foreach (&mut list in source) { list.head = &c; }` left the
  array behind `values` not knowing of the borrow, so `node := lists[0].head;
  c.value = 5; _ = node^.value;` compiled. It is now `L0511`. Upgrade by ending the
  use of what was stored before the write. The borrow no longer lands in `values`
  itself, which was never where it went, so `c.value = 5; again := source.values;`
  compiles, where it was rejected.
- A call can no longer be left both a mutable carrier and a copy of it
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). After
  `links[0] = links[1];` or a call that may copy between elements,
  `poke_both(links[mut :]);` compiled when neither carrier was used afterwards,
  and the callee could write through both. It is now `L0641`, however the
  arguments reach the two: through a view, a pointer, `inout`, a receiver, by value,
  or one through each of two arguments, which depended on their order. A second call
  to a copying procedure counts, as only its signature is known there, so
  `duplicate(links); duplicate(links);` and `duplicate(links); touch(links);` are
  rejected. Reordering leaves each carrier in one place, and the compiler's own
  operations other than sorting use nothing, so `swap` and `len` stay allowed. Upgrade
  by replacing one of the two first, as `links[1] = Link{&mut z};`, or by using each
  through its own call: `first := links[0].to; first^ = 1;`.
- A value printed through a mutable call result is now held until printing ends
  ([Built-in procedures](docs/design.md#built-in-procedures)).
  `fmt.println(m.find_or_insert(3, 7)^, clearing(inout m))` compiled and read the
  value after `clear` emptied the map. It is now `L0511`, and the same goes for a
  `panic` or `assert` report. A read of the source, as `m.len()` there, stays
  allowed. A second call taking the source mutably is rejected whether or not it
  writes, so `fmt.println(a.slice()[0], a.slice()[1])` on an `inout` `slice` is
  `L0512`. Upgrade by binding the view first: `view := a.slice();`.
- An owner moved by a swap or sort now keeps its region
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
  After `items[1] = fmt.to_string(arena.allocator(), 42);`, swapping or sorting a
  view of `items`, or calling `slice.reverse`, `slice.sort`, or a procedure that
  does, then `return items[0]` compiled and returned a value from the dropped arena.
  It is now `L0592`. Upgrade by allocating the result in an allocator that outlives
  the procedure.
- A call now keeps borrowed what the storage it is handed holds
  ([Values that contain borrows](docs/design.md#values-that-contain-borrows)). After
  `holders := [1]Holder{Holder{values[:]}}; view := holders[:];`, `drop(values)`
  before `print_rows(view)` compiled and the call read the dropped array. It is now
  `L0512`, as is the same through `first(holders[:])`, a pointer to a record or to
  a slice, a view held in a record, and a write to what is held. A call that reads
  nothing counts, so `view.len()` there is rejected as `holders.len()` already was.
  Upgrade by ending the call before the drop or write, or by replacing what the
  element holds first. A slice literal now follows the same rule, so
  `drop(values); again := view;` on its view compiles, where it was rejected.
- A mutable carrier held in a [slice literal](docs/design.md#slice-literals)'s hidden
  array is now checked as one in a named array is
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). Taking two
  mutable copies of one element, using a carrier stored in an element while a copy
  of it is in use, and using two elements after a call that may copy between them
  all used to compile, and are now `L0641`. Upgrade by ending one use before the
  next, as for a named array.
- An assignment counts as reordering its targets only when each value names a
  target's own place ([Evaluation order](docs/design.md#evaluation-order)), not when
  their source text matches. `links[next()], links[next()] = links[next()],
  links[next()]` used to count, whichever elements the calls named, so a caller
  could keep one mutable carrier in two places; it now reports `L0641` there.
  Upgrade by evaluating the indices first. `links[0], links[1] = links[ 1 ],
  links[ 0 ]`, once rejected for its spacing, is now accepted.
- A store or call that may leave what a place held no longer ends the borrow held
  there ([Places and overlap](docs/design.md#places-and-overlap)). A second `&mut c`
  stored at an index that is no constant, in a loop, or through a
  `foreach (&mut x in xs)` binding used to compile beside a first one still in use,
  and is now `L0511` or `L0641`. A call given `inout held` while `held` may still
  hold a borrow left by an earlier `@(escape=stored)` argument whose root has ended
  used to compile and hand the callee ended storage, and is now `L0513`
  ([Retaining a borrow](docs/design.md#retaining-a-borrow)). Upgrade by giving each
  element its own borrow, or by declaring what is stored before what holds it, so
  it outlives every use.
- A parametric alias with a `$` name inside a nested call that computes a type,
  `Alias :: Option(Identity($T))`, is now `L0742` at its declaration
  ([Parametric aliases](docs/design.md#parametric-aliases)). It used to be accepted, and
  a pattern written through it could never match (`L0392`). Upgrade by writing the
  type the call computes where the `$` name stands, as `Option($T)`.
- A result written through an alias declared in a generic body now depends on a
  generic argument as the same result written out does
  ([One result](docs/design.md#one-result)). `Outcome :: Result(T, E)` as a result used
  to allow a bare `return;` in the instance where `T` is `Unit` and an implicitly
  wrapped `return value;` beside an error payload, each now `L0326`, `L0365`, or
  `L0310` as for `Result(T, E)`. Upgrade by writing `return .ok;` or
  `return .ok(value);`.
- A call is now `L0511` when its callee may read a global a mutable borrow of it
  is still live across
  ([Global write effects](docs/design.md#global-write-effects)). Passing `&mut counter`
  to a procedure that names `counter`, directly, through a callee, in a
  `hook(drop)`, `hook(convert)`, or `hook(copy)` it runs, or through a procedure
  value or `dyn` call that may reach such a procedure, used to compile, and the
  callee read through a name while the caller's borrow was meant to be exclusive.
  A read-only borrow beside such a call is still accepted, as is a mutable borrow
  whose last use came before it. The effect names whole globals, so `&mut g.a`
  beside a callee reading `g.b` is rejected too. Upgrade by ending the mutable
  borrow before the call, passing the value the callee reads as an argument, or
  having the callee read through its parameter instead of the global's name.
- A write into a parameter no longer hides the allocator it received there
  ([`@(allocator_reset)`](docs/design.md#allocator_reset)). After `if (flag) { maybe =
  .some(allowed); }` on `maybe: inout Option(Allocator)`, `free_all(maybe or_else
  allowed)` used to compile though the payload may still be the caller's; it is now
  `L0538`, as a record's field, a `switch` binding, and `.as` are. A write on every
  path is rejected too, as these facts do not follow control flow. Upgrade by
  resetting the marked allocator itself.
- A borrow stored through a slice literal's slice is now seen
  ([Slice literals](docs/design.md#slice-literals)). After `view := []mut []int{{}};
  view[0] = values[:];`, `drop(values)` used to compile while `view[0][0]` read the
  dropped array, and a hooked element's `hook(drop)` read it at the end of the block;
  both are now `L0512`, and an element holding a local that ends first is `L0513`.
  Upgrade by replacing the element before ending what it borrows, or by ending the
  source after the literal's block.
- An `assert` or `panic` report now borrows what it prints
  ([Built-in procedures](docs/design.md#built-in-procedures)), as `fmt.println` does.
  `panic("stop", values[0], consume(move(values)))` used to print freed memory and
  is `L0512`; `panic("stop", p, change(inout p))` is `L0511`; and a printed value's
  `format` that writes a global the report holds is `L0512`. A value printed through
  a view, as `s[0]`, now keeps what the view names in use for the report and for
  `fmt.println` alike, so `fmt.println(s[0], grow(inout values))` is `L0511`. Upgrade
  by evaluating the later argument into a local first.
- A call that moves or copies carriers within the storage an argument reaches is
  now seen ([Values that contain borrows](docs/design.md#values-that-contain-borrows)).
  After `exchange(links[mut :])` over a fixed array or `share(&mut pair)` between
  fields, each carrier there kept what it held before the call, so a copy
  `held := links[0].to` still allowed writing what it now pointed at; that is now
  `L0512`, `L0511`, or `L0641`, whether the store is in a body, a generic instance,
  another package, a call through a procedure value, or a built-in `swap`, `sort`,
  or `reverse_sort`. After a call that may leave a mutable carrier in two places,
  using both is `L0641`, as is using one after another call passing them, as for
  the same store written out. Upgrade by ending the use of what was rearranged
  before changing its target, or by reading the carriers before the call.
- What is stored through a `foreach` loop's `&mut` binding is now seen in the
  source ([By-reference iteration](docs/design.md#by-reference-iteration)). A carrier
  stored as `list.head = &mut c`, or an owner stored as
  `item = fmt.to_string(arena.allocator(), 42)`, used to stay in the binding, so
  `c` could be written, or `arena` dropped, while a later `lists[1].head` or
  `items[0]` still held it; these are now `L0511`, `L0641`, `L0537`, or `L0536`
  like the same store through `lists[i]`. Upgrade by ending the use of what was
  stored before changing what it points at, or by keeping the source apart from
  it.
- A generic record's hooks are now checked as a non-generic record's are. A wrong
  signature (`L0488`), a duplicate role (`L0488`), a `hook(copy)` on a `move_only`
  record or on an instance a field makes move-only (`L0488`), a written allocator
  default (`L0489`), a `hook(drop)` on a generic union (`L0488`), a member named
  `clone` or `try_clone` (`L0487`), and a malformed `hook(convert)` (`L0411`) used to
  be accepted, and with two drop hooks the second silently won. A hook in an `impl`
  block on another package's generic record used to be accepted and never run, and
  is now `L0486`. Upgrade by giving the hook its fixed signature, removing the
  duplicate, moving the hook to the record's own package, or bounding a copy hook
  with `where is_copyable(T)` so that it is left out of the instances it cannot
  serve.
- A record with `hook(drop)` and no `hook(copy)` must now say how it is copied
  ([Lifecycle hooks and resource types](docs/design.md#lifecycle-hooks-and-resource-types)):
  `L0747` at its declaration. It used to get a generated field-wise copy, which
  released twice what the hook released, or left a long chain's copy recursing
  through the chain. A record that a move-only field already makes move-only
  writes it too, a generic record decides once for all of its instances, and a
  declaration wrapped directly in `defer` is held to the same rule. A record
  declared in a generic procedure answers for each instance, whichever is
  instantiated first. The new `@(fieldwise_copy)` is `L0748` beside `move_only`,
  `hook(copy)`, or a move-only field, and `L0749` on a record with no drop hook.
  Upgrade by writing
  `Handle :: move_only struct { fd: int }` for a record that is never copied or
  whose copy would be wrong, by declaring a `hook(copy)`, or by writing
  `Key :: struct @(fieldwise_copy) { bytes: [dynamic]u8 }` where copying each field
  is right. `thread.Ring(T)` now says `move_only`, as its fields already made it.
- The `any_view` type is gone, with its implicit conversion, the explicit
  `any_view(value)`, and its storage diagnostic `L0462`; `any_view` is now an
  unknown name (`L0306`). `dyn` is the one type-erased view. A `..dyn I`
  parameter still views each argument implicitly
  ([Variadic parameters](docs/design.md#variadic-parameters)), and the printers
  take `..dyn fmt.Formattable`. `base:runtime`'s `Type_Kind` loses `Any_View`,
  so `Dyn` and every later member move down by one. Upgrade an `any_view`
  parameter that prints its value to `..dyn fmt.Formattable` or to a
  `dyn fmt.Formattable` made with `(dyn fmt.Formattable)(&value)`, one that
  stands for a closed set of types to a union, and one whose type is known
  where the call is written to a `$T` parameter; and recompile code that
  stored `Type_Kind` values as numbers.
- Runtime type inspection is gone: the checked extractions `view.(T)` and
  `view.as(T)` on an `any_view`, a switch over an `any_view`'s type, and a
  type such as `case int(n):` or `case f32, f64:` as a case value
  ([switch statement](docs/design.md#switch-statement)). `.(` is now `L0225`, a
  type case in a switch is `L0426`, and a type switch over a `dyn` value is
  still `L0466`. A union is still read with `value.as(.name)` and its switch.
  Upgrade each inspection by what it stood for: hold a closed set of types in
  a union and switch on its variants, take a type known where the call is
  written as a `$T` parameter, or add an interface slot for the behavior and
  call it through a `dyn` view.
- A C variadic parameter is written `@(c_vararg) args: ..`, with no type,
  rather than `..any_view`, which is now `L0627`; a bare `..` without the
  attribute is `L0627` too ([`@(c_vararg)`](docs/design.md#c_vararg)). Upgrade by
  deleting `any_view` from each such parameter. `assert` and `panic` now take
  any printable value after the message by a rule of their own rather than as
  an `any_view`, so a value with no printed form, such as a capture literal, is
  `L0310` ([Built-in procedures](docs/design.md#built-in-procedures)).
- The printers in `core:fmt` (`print`, `println`, `eprint`, `eprintln`,
  `format_to`, `concat_to`, `format_to_with`, `to_string`), `core:log`'s
  `debug`, `info`, `warning`, `error`, and `at`, and `io.write_formatted` and
  `write_formatted_line` take `..dyn fmt.Formattable` rather than
  `..any_view` ([Printed forms](docs/standard-library.md#printed-forms)).
  A call that lists its arguments is unchanged and prints the same. Upgrade a
  procedure that spreads its own `..any_view` arguments into them by declaring
  that parameter `..dyn fmt.Formattable`.
- `Status(E)` is now `Result(Unit, E)`, declared as the parametric alias
  `Status :: Result(Unit, $E);` rather than a union of its own
  ([Typed fallibility](docs/design.md#typed-fallibility)). A procedure generic over
  `Result($T, $E)` now takes a `Status`, and `Status.map_error` is
  `Result.map_error`. A `Status` type's name, in a `typeid`, reflection, or a
  diagnostic, is now `Result(Unit, E)`, and a non-generic `Status` body that
  returns a failure payload directly is reported by `L0310` as one returning
  neither the result nor its `Unit` payload. Upgrade by updating expected
  output that names `Status(...)`; by removing one of two overloads that take
  `Status(E)` and `Result(Unit, E)`, which are now one type; and by writing a
  generic `impl Status($E)` as `impl Result(Unit, $E)`, now an extension of
  `Result`.

- A union variant whose payload is `Unit` now prints as `.name`, as a
  payloadless one does, so a successful `Result(Unit, E)` prints `.ok` rather
  than `.ok(Unit{})` and `Option(Unit)` prints `.some`
  ([Printed forms](docs/standard-library.md#printed-forms)). A two-variant
  union of a `Unit` variant and a non-null reference, such as
  `Result(Unit, ^T)`, now stores no tag, as `Status(^T)` already did, so it is
  one address and a nullable C pointer at a foreign boundary
  ([Representation](docs/design.md#representation)). Upgrade by updating expected
  output that contains `(Unit{})`, and any code or binding that relied on such
  a union's size.

- A public type's private method no longer meets an interface slot, in any
  package, so an importer can no longer call it by declaring an interface
  with a slot of its name and calling that from a bound generic procedure or
  a `dyn` view ([Interface bodies](docs/design.md#interface-bodies)). The same holds
  for a private associated constant that a requirement such as
  `T.Element -> type` would find. Private types and every type in a
  `package main` are unchanged. A bound that relied on such a method now
  fails with `L0444`, whose note names the private method. Upgrade by marking
  the method `@(public)`, if meeting the interface is meant to be part of the
  type's API, or by passing a private wrapper type instead.

- For the same reason, a public type's private `format` no longer decides how
  it prints: the type prints by the generated default in every package, its
  own included, as an explicit `dyn fmt.Formattable` view does
  ([Printed forms](docs/standard-library.md#printed-forms)). Code in its
  package can still call the method directly. Upgrade by marking `format`
  `@(public)` to keep the custom form. Private types and every type in a
  `package main` are unchanged.

- A store through a carrier that the same multiple assignment reassigns, as
  `p^.head` in `p, p^.head = &mut y, p^.tail`, is now checked where the
  carrier pointed before the statement, where the store lands
  ([Evaluation order](docs/design.md#evaluation-order),
  [Values that contain borrows](docs/design.md#values-that-contain-borrows)).
  Before, the checker took it to go through the new value, so writing the
  storage a copy of `x.head` still pointed at compiled; it is now rejected
  with `L0511`, and a reborrow of the old target still in use after the
  statement now conflicts with the store (`L0641`). Upgrade by ending the
  borrow first, or by splitting the statement: `p^.head = v; p = q;` stores
  through the old `p`, `p = q; p^.head = v;` through the new one.

- The same holds when the reassigned carrier is a field or the whole record
  that holds it, as `holder.pointer` in
  `holder.pointer, holder.pointer^.head = &mut y, holder.pointer^.tail` or
  `holder` in `holder, holder.pointer^.head = Outer{&mut y}, ...`, or when it
  is loaded through a pointer an earlier target replaces. A destructuring
  assignment that reads the record it writes, as `r.second, r.first = r`,
  now keeps the values the record held before the statement. Code that
  relied on the old reading is now rejected with `L0511`
  ([Evaluation order](docs/design.md#evaluation-order)). Upgrade as above, by
  splitting the statement in the order you mean.

- A loop that copies `s[k].head` out of a slice parameter, stores
  `s[k].tail` into it at a variable index, and uses the copy after the store
  is now rejected with `L0641`, as it already was through a pointer that may
  name either of two places
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). The next
  iteration's copy of `tail` can alias the copy still in use. Upgrade by
  finishing with the copy before the store.

- `lokec` needs LLVM/Clang 18 or later, now stated in
  [Getting started](readme.md#getting-started). The runtime's processor check
  for [CPU levels](docs/compiler-guide.md#cpu-levels) uses compiler-rt's
  detection, which knows the levels from Clang 18; with an older Clang every
  build fails compiling `runtime/cpu.c` with `invalid cpu feature string for
  builtin`. Upgrade LLVM, for example with `winget upgrade LLVM.LLVM`.

- A call that may store an `@(escape=stored)` argument into a mutable
  destination it was also given, as `relink(p, r)`, now makes a carrier later
  copied out of that destination, as `h := p^.head`, a reborrow of the
  argument, so using `r` while `h` is still in use is rejected with `L0641`,
  as it is after storing `p^.head = r` directly
  ([Retaining a borrow](docs/design.md#retaining-a-borrow),
  [Weakening and reborrows](docs/design.md#weakening-and-reborrows)). Before, it
  compiled, and two mutable paths to one node were used together. Upgrade by
  finishing with the copy before using the argument again, or by taking the
  copy after the argument's last use.

- A read-only copy of a borrow stored through a pointer, as `h := p^.head`
  after `p^.head = r` with `head: ^Node` and `r: ^mut Node`, now keeps `r`
  from being written until `h`'s last use, as a read-only reborrow taken
  directly does; so does a call that stores `r` into such a destination
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). Before,
  writing through `r` while `h` was still used compiled. Upgrade by moving
  the copy's last use before the write, or by taking the copy after it.

- The same holds when what was stored is a named read-only reborrow, or a
  copy of one: after `read: ^Node = r; p^.head = read; h := p^.head;`, or
  `keep(p, read)` with an `@(escape=stored)` parameter, writing through `r`
  while `h` is still used is rejected with `L0641`
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). Before, it
  compiled. Upgrade as above: move `h`'s last use before the write, or take
  the copy after it.

- A carrier copied out of a record stored whole through a pointer, as
  `x := p^.head` after `p^ = q^`, now reborrows the carrier it was copied
  from, so copying `q^.head` again while `x` is still in use is rejected with
  `L0641`, as storing `p^.head = q^.head` already was
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). Before, it
  compiled, and two mutable pointers to one node were used together. Upgrade
  by finishing with the copy before copying the source again, or by copying
  through the destination only.

- A loop that keeps a copy of what an earlier iteration stored into an element
  of a slice parameter, as `s[0].head = s[1].tail; s[1].tail = s[2].tail;`
  repeated, is now rejected with `L0641`, as the same loop over a local array
  already was ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
  Upgrade by restructuring the loop as for the local array.

- The floating-point environment is specified: rounding to nearest, ties to
  even, subnormals kept, and non-stop exceptions, on every thread a program
  starts ([Floating-point operators](docs/design.md#floating-point-operators)).
  The specification used to suggest installing trapping through the target's
  environment; floating-point results computed in any other environment are
  now unspecified. Upgrade foreign code that Loke calls and that changes the
  rounding mode, flush-to-zero, or exception masks by restoring them before
  it returns to Loke, for example by saving the state with `fegetenv` and
  restoring it with `fesetenv`. A C host calling into Loke needs no change.

- A compound assignment through a pointer, as `h^.count += 1`, while a
  borrow of the same place, as `count := &h^.count`, is still in use is now
  rejected with `L0641`, as a plain store already was
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). Before, it
  compiled, and the read-only borrow saw the place change. Upgrade by
  finishing with the borrow first, or by updating through it when it is
  mutable.

- A view of a lent `foreach` element over a source reached through a pointer
  now borrows that source, as
  [Borrowing iteration](docs/design.md#borrowing-iteration) requires. Changing the
  source while such a view is still in use is now rejected; before, it
  compiled, and growing the container could leave the view dangling:

  ```loke
  grow :: proc(items: ^mut [dynamic]string) {
      kept: string_view = "";
      foreach (item in items^) { kept = item; }
      items.append(strings.copy("more"));   // now L0641
      fmt.println(kept);
  }
  ```

  Upgrade by finishing with the view before changing the source, or by
  keeping a copy, such as `kept_copy := strings.copy(item);`.

- A pointer to a lent `foreach` element over a source reached through a
  pointer now borrows that source even when the element holds borrows of its
  own, as a `string_view` does. Returning it past the source's end is now
  rejected with `L0526`; before, it compiled and the pointer dangled:

  ```loke
  first_slot :: proc(items: ^[1]string_view) -> ^string_view {
      foreach (item in items^) { return &item; }
      panic("empty");
  }
  escaped :: proc() -> ^string_view {
      values := [1]string_view{"hello"};
      return first_slot(&values);   // now L0526
  }
  ```

  Upgrade by returning a copy of the element, or by keeping the source alive
  for as long as the pointer is used.

- Changing a container reached through a mutable pointer during its own
  `foreach`, as `items.append(item)` inside `foreach (item in items^)` with
  `items: ^mut [dynamic]int`, is now rejected with `L0641`, as it already was
  for a local container
  ([Borrowing iteration](docs/design.md#borrowing-iteration)). So is changing it
  through a pointer to that pointer, as `p^.append(item)` inside
  `foreach (item in p^^)` with `p: ^mut ^mut [dynamic]int`, or inside
  `foreach (item in p^^[:])`. Before, these compiled, and growing the
  container could leave the loop reading freed memory. Reading the container
  and changing its other fields in the loop still compile. Upgrade by
  collecting the changes in the loop and applying them after it, or by
  iterating over indices.

- A view of, or pointer into, a container reached through a pointer copied
  out of another, as `view: []int = p^^[:]` or `element := &p^^[0]` with
  `p: ^mut ^mut [dynamic]int`, or `holder.items^[:]` with
  `holder: ^mut Holder`, now keeps that outer pointer suspended while it is in
  use, as a view through one pointer already did
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). Changing the
  container through it, as `p^.append(1)`, is now rejected with `L0641`;
  before, it compiled, and the view could be left reading freed memory.
  Reading through the pointer still compiles beside a read-only view. Upgrade
  by finishing with the view before changing the container.

- Indexing through a pointer to a fixed array, as `p[0].a.x` with
  `p: ^[1]Outer`, now tracks the element and fields it reads. Before, the read
  could be matched to a different field of the array's element type, so using
  a view of a local after it ended could compile:

  ```loke
  Inner :: struct { x: string_view, y: string_view }
  Outer :: struct { b: string_view, a: Inner }
  main :: proc() {
      kept: string_view = "";
      {
          source := strings.copy("dangling");
          arr := [1]Outer{{"static", {source, "y"}}};
          p := &arr;
          kept = p[0].a.x;
      }
      fmt.println(kept);   // now L0513
  }
  ```

  Upgrade by keeping the viewed storage alive for as long as the view is
  used, or by keeping a copy.

- A mutable pointer copied out through a pointer parameter now keeps the
  place it was copied from suspended while the copy is in use
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). Using that
  place, or the whole pointer, meanwhile is now rejected with `L0641`; before,
  it compiled, leaving two mutable paths to one value, and growing a container
  through one could leave the other reading freed memory:

  ```loke
  grow :: proc(p: ^mut ^mut [dynamic]int) {
      copy := p^;
      p^.append(1);   // now L0641
      copy.append(2);
  }
  ```

  So is `list^.head^.value = 2` beside `node := list^.head` with
  `list: ^mut List`. The pointer's other fields, as `list^.count`, and
  storing a new pointer into the place, as `list^.head = other`, still
  compile. Upgrade by finishing with the copy before using the place again,
  or by using the place instead of a copy.

- Borrowing a variable that holds a mutable pointer, as `&mut held`, now uses
  that pointer, so it waits for the last use of a mutable reborrow of it.
  `both(held, &mut held)`, which hands a callee a pointer and a pointer to the
  variable holding it, and `other := &mut held` while `copy := held` is still
  in use, are now rejected with `L0641`
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)); before,
  they compiled, leaving two mutable paths to one container. Upgrade by
  passing the pointer once, or by finishing with the copy first.

- A store through a pointer read out of another local pointer, as
  `p^^.a^.value = 3` with `p := &mut held` and `held := &mut pair`, or out of
  an element reached through a pointer, as `p[0].a^.value = 3` with
  `p := &mut pairs`, now reads `p^^.a` or `p[0].a` on the way, so it waits for
  the last use of a copy of it, as `node := p^^.a`, and is rejected with
  `L0641` while that copy is in use
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). Before, it
  compiled, leaving two mutable paths to one value; reading the same place
  was already rejected. Upgrade by finishing with the copy first, or by
  storing through the copy.

- A `switch` payload binding of a mutable pointer over a place now waits for
  the last use of a mutable copy of the pointer stored there, as
  [Switch ownership](docs/design.md#switch-ownership) requires: the binding names
  that pointer. Using `next` after `copy := cur^.next` beside
  `case .some(next):`, while `copy` is still in use, is now rejected with
  `L0641`, and so is the same over a local, as `copy := held` beside
  `switch (held) { case .some(viewed): ... }`. Before, it compiled, leaving
  two mutable pointers to one node in use:

  ```loke
  relink :: proc(cur: ^mut Node) {
      switch (cur^.next) {
      case .some(next):
          copy := cur^.next;
          next^.value = 1;   // now L0641
          switch (copy) { case .some(c): c^.value = 2; case .none: }
      case .none:
      }
  }
  ```

  Upgrade by using the binding instead of a copy, or by finishing with the
  copy before using the binding again.

- A mutable pointer stored behind a read-only parameter, as `head` in
  `Holder :: struct { head: ^mut Node }` read through `h: ^Holder` or
  `p: ^^Holder`, is now reborrowed by a copy of it, as one behind a mutable
  pointer already was
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). A second
  copy while the first is in use, as `b := h^.head` after `a := h^.head`, is
  now rejected with `L0641`; before, it compiled, leaving two mutable
  pointers to one node in use. Upgrade by finishing with one copy before
  taking the next, or by using one copy for both.

- A `switch` over a place reached through a pointer now borrows the place
  while a payload binding is in use, as one over a local already did
  ([Switch ownership](docs/design.md#switch-ownership)). Writing the payload
  through any pointer to it meanwhile is rejected with `L0511`: a store, a
  mutable borrow, an `inout` argument, handing a mutable pointer that reaches
  it to a call, or a mutable copy of such a pointer, as `q := h` or
  `Wrap{h}`, just as `q := &mut l` is beside a binding of `l.first`. Writing
  beside the payload still compiles, as `h^.count += 1` or
  `bump(&mut h^.count)` does, and so does writing through a
  borrow of another field taken before the switch, held in a record, or chosen
  by a condition, as `count^ = 1` for `count := &mut h^.count` or
  `bump_side(Side{&mut h^.count if flag else &mut h^.count})`. Before, the
  rejected writes compiled, and the binding went on reading a payload that
  had been replaced:

  ```loke
  peek :: proc(h: ^mut Holder) -> int {
      switch (h^.first) {
      case .some(node):
          clear(h);   // now L0511: `clear` may write `h^.first`
          return node^.value;
      case .none:
      }
      return 0;
  }
  ```

  Upgrade by finishing with the binding before the write or copy, by copying
  what the case needs out of the payload first, or by copying the pointer
  read-only, as `q: ^Holder = h`, when the copy only reads.

- A `&mut` case binding over a place reached through a pointer now borrows
  its payload exclusively while it is in use, as one over a local already did
  ([Switch ownership](docs/design.md#switch-ownership)). In
  `switch (h^.first) { case .some(&mut m): ... }`, storing into `h^.first`,
  reading it, or handing `h` to a call while `m` is still used is rejected
  with `L0641`; before, nothing was checked, so `h^.first = .none` could
  replace the payload `m` still named. Two `&mut` field bindings of one
  payload stay separate places. Upgrade by finishing with the binding before
  the access, or by making the access through the binding.

- Handing a pointer to a call, or copying it into storage, now uses every
  mutable pointer reachable through it, so `touch(list)`, `q := list`,
  `q: ^List = list`, or `Holder{list}` while `node := list^.head` is still in
  use is rejected with `L0641`
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). A pointer to
  a local, as `list := &mut l`, was exempt from the call rule, and `touch`
  could write through `list^.head` while `node` still pointed at the same
  node; a copy was exempt everywhere, though only a later use of it through
  `list^.head` was rejected. Upgrade by finishing with the copy of
  `list^.head` before the call or copy, or by passing that copy instead.

- A later load through a parameter now sees what the body stored through it,
  as one through a pointer to a local does
  ([Values that contain borrows](docs/design.md#values-that-contain-borrows)).
  Using a carrier while a copy of it the body stored through a parameter is
  still in use is now rejected with `L0641`; before, it compiled, and could
  build a cycle that a write through it then broke under a live payload
  binding:

  ```loke
  Node :: struct { value: int, back: ^mut Holder }
  Holder :: struct { first: Option(^mut Node), count: int }
  make_cycle :: proc(@(escape=stored) h: ^mut Holder, @(escape=stored) n: ^mut Node) -> int {
      n^.back = h;
      h^.first = .some(n);       // now L0641: `n^.back` still holds a copy of `h`
      switch (h^.first) {
      case .some(node):
          node^.back^.first = .none;
          return node^.value;
      case .none:
      }
      return 0;
  }
  ```

  So is a borrow of a place a pointer the body stored through a parameter
  points at, as `right := &p^.right` beside `left := &mut p^.left` after
  `p^.left.next = &mut p^.right`. Upgrade by finishing with the stored copy
  before using its source again, or by storing the carrier itself instead of
  keeping a second one.

- The fields of `fmt.Fixed` and `fmt.Padded` are now private, as
  [`core:fmt`](docs/standard-library.md#corefmt) already documented them. Reading
  `p.value` or `p.width` or writing a `fmt.Fixed{...}` literal is rejected;
  make the wrappers with `fmt.fixed`, `fmt.pad_left`, `fmt.pad_right`, and
  `fmt.zero_pad`, and keep the wrapped value yourself if you need it again.

- `core:random`'s distributions now compute their `exp`, `log`, `pow`, and
  `sqrt` with `core:math/repro`, so a seeded generator gives the same values
  on every machine and CPU level, and the distributions run at compile time
  ([Distributions](docs/standard-library.md#distributions)). The algorithms and
  draw orders are unchanged, but a value whose C library result was not
  correctly rounded changes in its last bit, and with it any decision that
  bit made: on one machine, about one `log_normal` value in 200. A count from `poisson`, `binomial`, or `geometric` that changes
  shifts every later draw. Two ziggurat table entries also moved by an ulp,
  which changes a `normal` or `exponential` value far more rarely. Upgrade
  replays and saved sequences recorded from a distribution by recording them
  again; a program that needs the old values must keep its own copy of the
  old procedure. The distributions that call these functions on every value
  are slower, `beta` by Jöhnk's method most, from 13 to 205 ns; `normal` and
  `exponential` are not.
- A member `as` in an `impl` of a generic union is now `L0409`, as in an `impl` of any other union
  ([Inspecting a union](docs/design.md#inspecting-a-union)). It compiled and no use could reach it, since
  `u.as(.a)` selects the built-in. Upgrade by renaming it.
- A public constant in a generic extension is no longer exported under its package
  ([Methods and implementation blocks](docs/design.md#methods-and-implementation-blocks)): `ext.K` is now
  `L0335`. With `impl lib.Holder($T) { @(public) K :: size_of(T); }` it took its value from whichever
  instance came first. Upgrade by exporting an ordinary constant, or a procedure of the block.
- The fields of a built-in array, slice, dynamic array, range or map iterator are private
  ([Iteration protocol](docs/design.md#iteration-protocol)): `it.index` is now `L0471`. Writing
  `x.iter().index` let safe code read outside the array and segfault. Upgrade by calling `next`.
- What a `foreach` step owns no longer outlives the step
  ([Element bindings](docs/design.md#element-bindings)): a pointer to the `indexed()` counter, or to the
  record one name receives over a map or an `indexed()` loop, is `L0526` when returned and `L0513`
  when kept past the step. `foreach (e in xs.indexed()) { return &e; }` compiled and left a dangling
  pointer. Upgrade by copying what the step binds, or by keeping `e.value`, which the source owns.
- `foreach ((p, q), &mut c in t)` that takes apart an owned part with a custom `hook(copy)` or
  `hook(drop)` is `L0508`, as in a loop with no `&mut` leaf
  ([Destructuring](docs/design.md#destructuring)). It compiled and the hook never ran. Upgrade by binding
  the part whole.
- A group member no longer wins for taking an argument as a `$` parameter
  ([Operator lookup and overload resolution](docs/design.md#operator-lookup-and-overload-resolution)).
  With `plain(x: int)` and `gen($x: int)`, `pick(1)` called `gen`, because the ownership tie-breaker
  counted the literal against `plain`; it now calls `plain`. Upgrade by calling `gen` by name where
  it was the one meant.
- A capture is a binding, so `capture(true = 1)` and `capture(nil = 7)` are now `L0700`, as
  `true := 1` is ([Predeclared names](docs/design.md#predeclared-names)), and `capture(_ = 41)` is
  `L0716`, since `_` binds nothing ([Capture literals](docs/design.md#capture-literals)). They compiled,
  and in the body the name read the capture. Upgrade by renaming the capture.
- A replacement for a bundled package given with `-collection` can no longer write an
  [`@(intrinsic)`](docs/design.md#intrinsic) declaration that states what nothing checks. A written type,
  as in `Arena: int : ---;`, a `where` clause, and `operator(...)` or `hook(...)` around the procedure
  are `L0734`. A receiver with no type but not named `self`, as in `proc(this)` or `proc(self, other)`,
  is `L0736`. An unknown or misplaced attribute on the block's `impl` is reported like any other. All
  compiled, unchecked, and `-doc` showed them. Upgrade by writing the declaration as the bundled
  package's source does.
- A procedure converts to a [result contract](docs/design.md#procedure-result-contracts) only when what
  its result reads through its parameters' carriers fits the contract too. `callback: Own = deep`,
  with `own` returning `input^.text` and `deep` returning `input^.next^.text`, compiled, and a call
  through `callback` lost the allocator `deep`'s result came from, so a reset left it reading freed
  memory. This is now `L0645`. Upgrade by declaring the contract from the deeper procedure, as
  `type_of(deep)`.
- [`copied()`](docs/design.md#iteration-adapters) borrows a mutable-view source, as it does a container,
  rather than holding a copy of it, so it copies nothing however it is used. A `foreach` directly
  over `view.copied()` copied all of `view` and reported it as `L0507`, advising the very form it
  was written in. A stored `copied()` adapter now borrows its source, so moving or reassigning the
  source while the adapter is still used is `L0512`. Upgrade by finishing with the adapter first,
  or by copying the source into a local the adapter can borrow.
- An [adapter](docs/design.md#iteration-adapters) holds a copy of a mutable-view source only when it
  walks that source mutably, and borrows it otherwise; `copied()` borrows another adapter's mutable
  view too. `source.reversed().copied()`, over a mutable view with `iter_reverse` and no
  `iter_mut_reverse`, cloned `source` twice, once for a `reversed()` that could only read it and
  once more for `copied()`. A stored `reversed()` over such a view now borrows it, so moving the
  source while the adapter is still used is `L0512`, and a stored one over a temporary is
  `L0513`. Upgrade as for `copied()` above. A `reversed()` or `indexed()` that does walk mutably
  and is written under `copied()` still copies its source, and its `L0507` now advises writing
  `copied()` first, as `source.copied().reversed()`, rather than a `foreach` over the call.
- A value read through a carrier that a record parameter holds is in what the argument's carrier
  leads to ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
  With `Reader :: struct { holder: ^Holder }`, a `read_text(reader: Reader)` returning
  `reader.holder^.text` was in no region at all, by value, `^mut`, or `inout`, so a reset compiled
  while the caller's copy of arena text lived on, and read freed memory; it is now `L0537`, as are
  container elements read that way, an owner built with a handle read that way, and a body that
  passes such a parameter on whole, as `forward(reader: Reader) { return read_text(reader); }`,
  or reads one through a pointer to it, as `read_text(pointer^)` or `pointer^.holder^.text` with
  `pointer: ^Reader`. Upgrade by
  ending what holds the copy before the reset, or by copying the text into storage the reset does
  not end.
- A procedure type checks a [variadic parameter](docs/design.md#variadic-parameters)'s
  `@(escape=...)` and [`@(cross_thread)`](docs/design.md#cross_thread) against the element type, as a
  declaration with the same parameters does. It checked them against the `[]T` the body receives,
  so `proc(@(escape=none) values: ..int)` compiled as a type but was `L0648` as a declaration, and
  `proc(@(cross_thread) entries: ..proc())` was `L0723` as a type but compiled as a declaration.
  The type form now agrees: the first is `L0648`, and the second compiles. Upgrade by removing
  `@(escape=...)` from a pack whose element type carries no borrow.
- Runtime reflection describes a type's shape, not its members
  ([`type` and `typeid`](docs/design.md#type-and-typeid), rationale under
  ["Runtime reflection describes shape"](docs/comments.md#runtime-reflection-describes-shape)).
  `runtime.Type_Info` loses `members`, `bits`, and `signed`, and `runtime.Member_Info` and
  `runtime.Member_Kind` are deleted: reading such a field is `L0363`, and naming either type
  `L0335`. The specification now says what `element`, `key`, and `count` hold, an enum's backing
  type among them, and the `element` and `key` of a built-in iterator's record are zero. Upgrade
  by reading members where the type is known, with `fields_of`, `enum_values_of`, and
  `variants_of` in a static `foreach`, which can also fill a table of the program's own for code
  that keeps only a `typeid`; a procedure type's parameters and result have no reflection. For
  `bits` and `signed`, read `size` and whether `kind` is `Signed_Int`, on an enum through
  `type_info_of(info.element)`. A replaced `base:runtime` drops the same declarations and
  fields, or is `L0704`.
- `Uninit(T)` replaces the `@(initialized = count)` field attribute
  ([Uninitialized capacity](docs/design.md#uninitialized-capacity), rationale under
  ["`Uninit(T)` instead of a counted field"](docs/comments.md#uninitt-instead-of-a-counted-field)).
  The attribute is now an unknown one, `L0606`. `Uninit(T)` is a predeclared type: storage of
  `T`'s size and alignment that holds no value, with a zero value whatever `T` is, a drop that
  does nothing, no `==` or hash, and a copy only where `T` has a trivial lifecycle. A record
  holding one that has no copy has no generated copy, and may declare a `hook(copy)`.
  `unsafe.write` and `unsafe.take` on an `Uninit(T)` place write and take the `T`, and the new
  `unsafe.storage(pointer)` lends the storage as a `^T` or `^mut T`. Upgrade a counted array by
  declaring `items: Uninit([N]T)` beside the count, reaching slots as
  `unsafe.storage(&mut self.items)[i]` and the live elements as
  `unsafe.storage(&self.items)^[0:self.count]`, and writing the record's `hook(drop)`, its
  `hook(copy)` bounded by `where is_copyable(T)`, and any `==` or `format` it needs, since none is
  generated; a one-slot `@(initialized = live) item: [1]T` becomes `item: Uninit(T)` and loses its
  `live` field. The count is no longer range-checked by generated code.
- `container.Small_Array(T, N)` copies, drops, and compares through hooks of its own, so its `==`
  needs `interfaces.Equatable(T)`, and a `Small_Array` of views is declared after what its elements
  view: its drop hook may read them, so one that outlives the storage they borrow is `L0513`. Its
  `clear()` and drop release elements last to first. `thread.Ring`'s slots are `Uninit(T)`, which
  makes a slot the size of its item.

### Added

- [`@(positional)`](docs/design.md#positional) on a struct's declaration makes its field order part of
  its public interface, so another package may write its literal positionally and destructure it:
  `geom.Point{3, 4}` and `x, y := p`, which stay `L0709` and `L0708` for a struct without it.
  `core:math/linalg` marks `Vector2`, `Vector3`, and `Vector4`, so
  `linalg.Vector3(f32){1, 2, 3}` is a literal in any package.
- `-fmt`, `-fmt-check`, `-migrate`, `-migrate-check`, `-api`, and `-api-check` take a
  [tree](docs/compiler-guide.md#trees), as `-test` does: `lokec ... -fmt-check` lists every unformatted
  file of a project, and `lokec src/... -api-check` every stale interface file. With a tree, each
  package writes or compares its own `api.loki` only, so one that several packages import is listed
  once.
- `core:log` has [`Writer_Sink`](docs/standard-library.md#writer-sink), a sink that writes the standard
  logger's lines to any `io.Writer` it owns, such as an `fs.File`: `log.writer_sink(move(file))`.
  Each record reaches the writer whole, in one sequence of writes under a lock, and a record the
  writer refuses is dropped and counted by `dropped`; one refused part way never has the next record
  continue its line. A logging provider keeps one in `static`
  storage to log to a file.
- A tree input, a directory followed by `/...` or `\...`, makes `-test` [test every
  package](docs/compiler-guide.md#testing-a-tree) in that directory and below it, each as a root of its
  own: `lokec core/... -test`. Every package is checked, those that declare a test are built and
  run, and a last line totals the tree. With a tree, `-o` names a directory.
- An executable links the static C runtime, as `/MT` selects; [C runtime](docs/compiler-guide.md#c-runtime)
  documents this and which builds of a foreign library match it. A foreign import of an object or
  static library compiled for another runtime, as `/MD`, `/MDd`, or `/MTd` select, now warns with
  `L0755` and names the library: the build links both runtimes, and neither linker said so.
- [`@(subsystem = "windows")`](docs/design.md#subsystemstring) on the root package clause links a
  windowed executable, one that gets no console window, for a game or other GUI program. `main`,
  `os.args` and the exit status are unchanged, and a `-test` build stays a console program. A
  process with no standard error, such as a windowed one started from Explorer, sends what
  `core:fmt` and the runtime write there, panic reports included, to an attached debugger a line at
  a time instead of dropping it. The value is `"console"` or `"windows"` (`L0754`), written once
  across the root package (`L0753`) and never on an imported one (`L0613`).
- [`core:slice`](docs/standard-library.md#partitioning-and-selection) has `partition`, which puts the
  elements a predicate accepts first and calls it exactly once per element, `is_partitioned`,
  `partition_point`, a binary search by any key, and `select_nth_by` and `select_nth`, which put at
  index `n` what a sort would without sorting: O(n) comparisons in the worst case, by introselect
  with a median-of-medians fallback. None allocates or copies an element, so move-only elements work.
- [`core:random`](docs/standard-library.md#mixing-and-derived-seeds) has `mix64`, the SplitMix64
  finalizer, and `Seed_Path`, which derives a 64-bit value from a seed and a path of integer words,
  such as a domain tag and a chunk's coordinates, without a generator and whatever order places are
  visited in. A word is its value modulo 2^64, so negative and `i32` or `i64` coordinates need no
  conversion. Both are frozen, with known-answer vectors: their values never change from one release
  to the next.
- A [`..^T` variadic parameter](docs/design.md#variadic-parameters) lends what is written at the call
  instead of copying it: a `T` is borrowed where it is or from a temporary, a named constant in its
  read-only storage, and a spread of `T`s lends each element. A `^T` or a `[]^T` is passed as it is.
  The pack lends its values only for the call: keeping the pack, a pointer in it, or a borrow of a
  value it lends is `L0646`, and a result that may borrow one is `L0644`, at any escape level, which
  bounds what the values hold instead. A pack past 256 KiB is allocated from the default provider,
  so a spread has no limit, and between two variadic overloads the one whose pack copies wins a tie.
  A spread of the wrong type is `L0574`, which names both the `[]^T` and the `[]T` the pack takes.
- [`core:container`](docs/standard-library.md#corecontainer) has
  [`Priority_Queue(T, C)`](docs/standard-library.md#priority-queues) with `Min_Queue(T)` and `Max_Queue(T)`,
  which always hand back the most urgent element under a comparator stored in the queue, and
  [`Deque(T)`](docs/standard-library.md#deques), a growable double-ended queue that extends a dynamic array's
  names with `prepend` and `pop_front`. Both hold move-only elements and have fallible forms.
- [`core:slice`](docs/standard-library.md#heaps) has `make_heap`, `push_heap`, `pop_heap`, `sift_heap_top`,
  and `is_heap` over a slice the caller owns, and the comparators `Ascending(T)` and `Descending(T)`.
- [`core:checksum`](docs/standard-library.md#corechecksum) has `Crc(T, P)`, an incremental CRC of any
  catalogue parameter set checked at compile time, with `Crc32`, `Crc32c`, and `Crc64`. Its zero
  value is the checksum of no bytes, and it is an `io.Writer`.
- [`core:encoding/binary`](docs/standard-library.md#coreencodingbinary) reads and writes binary
  formats: a bounded `Reader` over a borrowed slice, whose failed operations change nothing and
  report an offset, with subrecords and lengths checked before they are used, and a `Writer(W)`
  of typed fields into any `io.Writer`.
- `core:io` has `Slice_Writer`, a [bounded byte sink](docs/standard-library.md#bounded-byte-sink) over a
  caller's slice, and `Buffer_Writer.bytes_mut`, to patch a finished buffer in place.
- `core:endian` has `load` and `store`, a field of a byte slice in a named order, for every
  type `is_fixed_width` accepts, floats included
  ([Fields of a byte slice](docs/standard-library.md#fields-of-a-byte-slice)).
- `core:math` has `to_bits` and `from_bits`, a float's exact IEEE-754 encoding in each width
  without `core:unsafe` ([`core:math`](docs/standard-library.md#coremath)), and
  [Floating-point operators](docs/design.md#floating-point-operators) now promises that moving a
  float keeps its encoding.
- `@(move_only)` applies to a union too, which could be move-only only through a move-only
  payload before ([`@(move_only)`](docs/design.md#move_only)).
- `lokec -migrate` rewrites what an earlier release accepted into what this one does, in a
  file or a directory's `.loke` files, and leaves everything else as written;
  `-migrate-check` lists the files it would change
  ([Common options](docs/compiler-guide.md#common-options)).
- [`@(fieldwise_copy)`](docs/design.md#fieldwise_copy) keeps the generated field-wise
  copy of a record with a `hook(drop)`, for a hook that adds a step each value
  needs once.
- A `..dyn I` parameter takes any value whose type satisfies `I`, viewing
  each argument where it is or in a temporary that lives through the call, so
  `total(square, Circle{1})` needs no `(dyn I)(&...)` per argument
  ([Variadic parameters](docs/design.md#variadic-parameters)). A `dyn I` argument
  is passed as it is, an untyped constant is viewed at its default type, and a
  move-only place stays usable after the call. Only the elements of a read-only
  `..dyn I` pack convert; a `dyn` local, an ordinary `dyn` parameter, and a
  `..dyn mut I` pack still take an explicit conversion.
- `variants_of` takes an enum as well as a union, listing each member as a
  `meta.Variant` with the payload `Unit` and its declaration index, so one
  generic loop names the alternatives of either; a member's value stays with
  `enum_values_of` ([Compile-time reflection](docs/design.md#compile-time-reflection)).
  `variants_of` of any other type is still `L0451`.
- A type alias may bind `$` names, which an application supplies in order of
  first appearance: `Io_Result :: Result($T, Io_Error);` makes
  `Io_Result(int)` the type `Result(int, Io_Error)`, with no identity of its
  own, and `Buf :: [$N]u8;` takes a constant
  ([Parametric aliases](docs/design.md#parametric-aliases)). The body's names
  resolve where the alias is declared. A parameter written through one,
  `r: Io_Result($T)`, infers and ranks as its expansion. A misplaced or
  doubly bound `$` name, a `distinct` or computed body, a self-reference, a
  local alias, and an `impl` over an alias's applications are rejected with
  `L0741` to `L0746`.
- [Minimum provenance precision](docs/design.md#minimum-provenance-precision)
  now guarantees that a pointer chosen among borrows by branches or
  reassignment keeps at least 8 places of each storage apart, and 64 in all,
  so a write to another field beside a borrow through it is portable.
  `lokec` used to keep 8 in all, so four choices from `s` and five from `t`
  rejected a write to another field of `s`; it now compiles. Past the limits,
  the rejection still names them. A pointer that may point into more than one
  storage may be taken to point at each of its places in every one, and a
  rejection this causes now says the borrow *may* cover the place and names
  that limit.

- An implicit selector or typeless literal argument whose generic parameter
  type names the procedure's `$` parameters is typed after the other arguments
  have inferred them, so `value_or(x, .some(y))` against
  `proc(value: $T, fallback: Option(T) = .none)` compiles, as do
  `same(Color.Red, .Green)` and `second(1, {2, 3})`
  ([Arguments typed after inference](docs/design.md#arguments-typed-after-inference)).
  Arguments still run in written order. A waiting argument binds nothing, so
  one that is the only binder of a `$` name is still rejected (`L0385`, now
  naming the unbound parameter), and in a procedure group it takes no part in
  choosing the member, whose parameter then checks it.

- `core:math` has the
  [integer bit operations](docs/standard-library.md#integer-bit-operations)
  `count_ones`, `leading_zeros`, `trailing_zeros`, `rotate_left`, and
  `rotate_right`, for every integer type, signed or unsigned. Zero has as
  many leading and trailing zeros as its type has bits, a rotation takes any
  `int` count modulo the width, a constant argument gives a constant, and
  each is one LLVM intrinsic at every optimization level.

- `core:math` has the
  [integer bit operations](docs/standard-library.md#integer-bit-operations)
  `bit_width`, `reverse_bits` (LLVM's `bitreverse`), `is_power_of_two`,
  `next_power_of_two`, and `checked_next_power_of_two`, for the same types.
  The power-of-two operations read the value, so zero and every negative
  value are no power of two and round up to 1. A `next_power_of_two` that
  does not fit its type panics as checked arithmetic does, or is a
  compile-time error where it is computed at compile time, and the checked
  form returns `.none` there.

- `core:container` has
  [index sets](docs/standard-library.md#corecontainer-index-sets), sets of the
  indices `0 ..< cap` held one bit each: `Index_Set(N)` inline,
  `Dynamic_Index_Set` from an allocator, and `Index_View` and
  `Index_View_Mut` over the caller's words. They set, clear, and test single
  indices and ranges, count, search for the next present or absent index,
  combine in place, iterate present indices, and store to and load from a
  byte form fixed independently of the host's byte order. Membership is
  also `i in set`, and `Dynamic_Index_Set`'s `try_init` and `try_resize`
  return an `Allocator_Error` instead of following the allocator's failure
  policy, leaving the set unchanged when they fail.

- Compile-time evaluation runs a [capture literal](docs/design.md#capture-literals),
  so a constant may be computed by a procedure that makes one and calls it,
  directly or through an `interfaces.Callable` parameter, including writes
  through a `&mut` capture
  ([Compile-time procedure evaluation](docs/design.md#compile-time-procedure-evaluation)).
  The literal stays a runtime value: a constant's value cannot be or hold one,
  and a `dyn proc` view of one is still rejected, both with `L0341`.

- A repeatable math benchmark comparing UCRT and reproducible functions with
  seeded, grid, and dependent inputs; the repository's
  `bench/math_compare/README.md` says how to reproduce it.

- A block comment starting with `/**` is a
  [doc comment](docs/design.md#doc-comments), for documentation longer than a
  line. Its text drops the indentation its lines share, so it needs no `*` on
  each line; `/***` and `/**/` stay ordinary comments:

  ```loke
  /**
  	Files, directories, and file metadata.

  	A native error number reaches a caller only through `io.native_code_of`.
  */
  package fs;
  ```

  A `/**` comment written before this release is now shown by `-doc` and
  hover, and is warned about with `L0260` when it documents nothing. The
  bundled packages write their doc comments longer than a line this way, and
  `api.loki` shows them as `/* */` blocks.

- `fs.File.set_size` truncates or extends an open file, so a log can be cut
  back to its last whole record after a crash, through its append handle
  too; `fs.File.metadata` describes the open file, its size included, without
  moving the position. `io.Operation` gains `Set_Size`
  ([Opening and file I/O](docs/standard-library.md#opening-and-file-io)).

- `fs.File.read_at` and `write_at` read and write at an offset in one call,
  and `read_exact_at` and `write_all_at` loop until the whole buffer has
  moved, for files read and written in place by page
  ([Positional I/O](docs/standard-library.md#positional-io)).

- `fs.File.lock`, `try_lock`, and `unlock` take an advisory shared or
  exclusive lock on a whole file, held by the handle and released by `close`,
  `drop`, or the program ending, so a store can insist on one writer. A
  failed `unlock` keeps the lock, so a retry releases it.
  `io.Operation` gains `Lock` and `Unlock`
  ([File locking](docs/standard-library.md#file-locking)).

- `fs.replace_atomic` and `fs.replace_atomic_text` replace a file so that a
  reader, or the program after a crash or power loss, sees either the whole
  previous file or the whole new one, and on success the new one is durable
  ([Atomic replacement](docs/standard-library.md#atomic-replacement)).

- `math.floor_div` and `math.floor_mod` divide any integer type rounding the
  quotient toward negative infinity, where `/` and `%` truncate toward zero,
  so `math.floor_div(-1, 16)` is `-1` and `math.floor_mod(-1, 16)` is `15`.
  For a power-of-two divisor, `x >> n` and `x & (2^n - 1)` already give the
  same results ([Integer operators](docs/design.md#integer-operators)).
- `core:encoding/json` parses strict RFC 8259 JSON into an immutable document
  of borrowed views, keeping member order, repeated keys, and exact number
  spellings, and writes JSON through a caller's buffer into any `io.Writer`,
  compact or pretty. Every failure is a returned error with a byte offset,
  including malformed, oversized, or deeply nested input and running out of
  memory ([`core:encoding/json`](docs/standard-library.md#coreencodingjson)).
- `io.Buffer_Writer` is an owning, growable byte sink that satisfies
  `io.Writer`, for output assembled in memory before it is published
  ([Byte buffer](docs/standard-library.md#byte-buffer)).
- `strconv.try_parse_f64` and `fmt.try_spell_f64` report a failure to create
  the "C" numeric locale as a `Backend_Error` where `parse_f64` and printing
  panic, and `fmt.try_spell_f64` spells a float into a fixed buffer without a
  sink or an allocation.
- `-cpu=x86-64-v2` and `-cpu=x86-64-v3` build for a higher x86-64
  microarchitecture level, for the program and the runtime alike, and the
  executable checks the processor at startup, exiting with status 3 on one
  without the level. `x86-64` stays the default. At `x86-64-v3`, `math.fma` is
  one instruction, with the same result. An object build makes the same check from a
  static constructor, before its C host's `main`, and the host can check first
  with `loke_rt_v1_cpu_supports`
  ([CPU levels](docs/compiler-guide.md#cpu-levels)).
- `math.fma_is_instruction()` is true where `math.fma` is one instruction,
  so that an `if` can choose an algorithm by it. `core:math/repro` does: at
  `x86-64-v3` its exact products come from the instruction, with the same
  results, and its functions take up to a third less time, `asin` 29%, `pow`
  21%, and `hypot` 31% less ([`core:math`](docs/standard-library.md#coremath)).
- `@(cpu_dispatch="x86-64-v3")` marks a procedure that a build for a lower
  CPU level also emits for the named one, with every procedure it calls
  directly; a call runs that copy on a processor with the level, which the
  runtime checks once per process, and the results are the same either way.
  `core:math/repro`'s `f64` functions but `sqrt` are marked, so a baseline
  executable runs them with the FMA instruction where the processor has it,
  most near a fifth faster there. `LOKE_DISPATCH_CPU=x86-64` keeps a run on
  the build's own code ([`@(cpu_dispatch)`](docs/design.md#cpu_dispatchstring),
  [CPU levels](docs/compiler-guide.md#cpu-levels)).
- `@(cold)` marks a rarely called procedure, which is never inlined into its
  callers, so their frames stay small, and the path to a call to it is laid
  out as unlikely. `core:math/repro`'s fixed-point slow paths are marked:
  `hypot` takes 13.4 ns rather than 17.9, `pow` 55.2 rather than 58.4, and
  `tan` 51.1 rather than 53.1, with the same results
  ([`@(cold)`](docs/design.md#cold)).
- `core:math/repro` holds correctly rounded elementary functions, whose
  results are the same bits on every machine, CPU level, and optimization
  level, and at compile time: `exp`, `log`, `log2`, `log10`, `pow`, `sqrt`,
  `sin`, `cos`, `tan`, `asin`, `acos`, `atan`, `atan2`, and `hypot` in both
  widths, and `complex_abs` and `quaternion_abs`, the magnitudes of
  `math.Complex` and `math.Quaternion`, the second rounded once where
  `q.abs()` rounds three times
  ([`core:math/repro`](docs/standard-library.md#coremathrepro)).
- `repro.RESULTS_VERSION` and `random.SEQUENCE_VERSION` name the versions of
  `core:math/repro`'s results and of the values a seeded `core:random`
  generator gives; each changes with any of them, so a replay or a lockstep
  peer can record them and refuse a recording that would diverge
  ([Version policy](docs/releasing.md#version-policy)).
- `examples/lockstep.loke` is a lockstep simulation: a fixed timestep, an
  input log, `core:math/repro` and `core:random`, and a hash of a canonical
  serialization that is the same on every CPU level and optimization level,
  with a replay from the seed and from a snapshot and the versions a
  recording carries ([Examples](examples/README.md)).
- An export, or any procedure Loke defines with a foreign calling convention,
  runs in Loke's floating-point environment when a C host or library calls
  it with another rounding mode, flush-to-zero, or unmasked exceptions, and
  restores the caller's on return; so do `loke_rt_v1_program_init` and the
  thread-local drops `loke_rt_v1_thread_detach` runs. With `-debug`, a call into foreign code
  that returns with the environment changed panics, naming the procedure
  ([Floating-point operators](docs/design.md#floating-point-operators)).
- `core:math/linalg` has fixed-size vectors and matrices with the same bits
  everywhere: `Vector2(T)` to `Vector4(T)` and `Matrix(T, R, C)` of any
  shape, column-major with column vectors, for any `interfaces.Numeric(T)`;
  `solve`, `inverse`, rotations, `rotate` over `math.Quaternion(T)`, and
  `perspective`, `orthographic`, `look_at`, and `look_to` with their `_lh`
  forms, for a `linalg.Real(T)` such as `f32`, `f64`, or a user type. Every
  projection takes its clip-space `Depth_Range`, degenerate input returns
  `Option`, and `approx_equal` takes both tolerances. The quaternion
  procedures convert to and from matrices (`quaternion_from_matrix`), Euler
  angles in an explicit `Euler_Order`, and rotation vectors, and add
  `quaternion_between`, `nlerp`, and `slerp`. Vectors have `angle_between`,
  `project`, `reject`, and `reflect`, and a 4 x 4 transform has
  `inverse_affine`, `normal_matrix`, and `project_point`. `linalg.Scalar(T)`
  is a real or complex number type, with an associated `T.Real`, which
  `f32`, `f64`, and `math.Complex` of any `Real` meet. At `f32`,
  `transform_point`, `transform_direction`, and a 3 x 3 `m * v` compute in
  `Simd` lanes with the same bits; `bench/linalg.loke` measures the batch
  operations ([`core:math/linalg`](docs/standard-library.md#coremathlinalg)).
- `core:math/dense` has matrices whose size is known at run time, of real or
  complex elements, with the same bits everywhere: an owning column-major
  `Matrix(T)`, `View(T)` and `View_Mut(T)` over a matrix or a foreign buffer
  in either order, with blocks, transposes, conjugate transposes
  (`adjoint()`), and column and row splits that the borrow checker keeps
  apart; products and element-wise operations, each with an `_into` form that
  never allocates; triangular solves, `lu` with `reciprocal_condition`,
  `cholesky`, Householder `qr` with `Q` applied without forming it, `solve`,
  `inverse`, `least_squares`, `symmetric_eigen` for symmetric and Hermitian
  matrices, `svd` with a minimum-norm `solve` and `rank`, and the Frobenius,
  1-, and infinity norms, for any `linalg.Scalar` element. Eigenvectors and
  singular vectors have a fixed sign, so two machines give the same vectors.
  Numerical failures are one `dense.Error`.
  `f32` and `f64` products run a `Simd` kernel and `lu` and `cholesky` are
  blocked around it, and the products, `lu`, and `cholesky` take an optional
  thread pool, with the same bits either way; `bench/dense.loke` measures
  them ([`core:math/dense`](docs/standard-library.md#coremathdense)).
- `core:math/geometry` has the exact predicates `orient2d`, `orient3d`,
  `incircle`, and `insphere`, which return the sign of their determinant
  exactly for `f32` and `f64` coordinates, by Shewchuk's adaptive method, and
  for integers that do not overflow; and closed shapes over `linalg`'s
  vectors, `Aabb2`, `Aabb3`, `Circle`, `Sphere`, `Plane`, `Segment2`,
  `Segment3`, `Triangle2`, and `Triangle3`, with box algebra, `contains`,
  closest points, distances, barycentric coordinates, and `intersects`
  between boxes, circles, spheres, and planes, exact for integers; and
  `Ray2` and `Ray3` with `cast` against boxes (conservative, never missing
  one), circles, spheres, planes, and triangles (watertight), the closest
  points of two segments, exact `intersects` between segments and between a
  segment and a box, triangles against boxes by separating axes, `Frustum`
  extraction for each `linalg.Depth_Range` with conservative culling, and
  `transform_box` and `transform_plane`; and polygons as slices of vertices,
  with `signed_area`, `centroid`, `winding_number`, `contains` under a
  required `Fill_Rule`, `convex_hull`, `is_convex`, and `is_simple`, exact
  for `f32`, `f64`, and integers. An `f32` box cast computes its three slabs
  in `Simd` lanes with the same bits; `bench/geometry.loke` measures the
  casts, frustum culling, and the predicates against hand-written loops
  ([`core:math/geometry`](docs/standard-library.md#coremathgeometry)).
- `core:time` has time zones: `local_zone()`, the zone the system's clock
  shows, with Windows' own rules and history, read on each use; `fixed_zone`;
  and `now_local()`. `Zone.offset_at` and `Zone.to_local` convert an
  instant, `Zone.resolve` says whether a wall-clock time is `unique`, in a
  `gap`, or in an `overlap`, with the offsets on each side, and `Zone.at`
  picks an instant with a `Choice`: `Compatible`, RFC 5545's and Temporal's,
  `Earlier`, `Later`, or `Reject`
  ([Time zones](docs/standard-library.md#time-zones)).
- A `core:time` `Zone` prints what it holds rather than `Zone{}`: a fixed
  zone its offset, `+05:30` or `Z`, and the system zone `local`
  ([Time zones](docs/standard-library.md#time-zones)).

- The warning `L0740` reports a public declaration that names a private one
  of its package where an importer would have to name it too: a private type
  in a public procedure's parameter or result types, a public field, a type
  alias, or a constant's type, as `Fill` in `[]Fill` or `Option(Fill)`, and
  any private declaration in a public `where` clause. A procedure group's
  private members, defaults, array lengths, and a `package main` are not
  reported ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
  `core:math/linalg`'s `Converts`, the bound of the conversion hooks, is now
  public, and `time.styled` writes its bound out instead of naming a private
  procedure.

### Changed

- An index written as a signed sum or difference, `xs[i + offset]` or `xs[i - offset]`, is
  checked for [overflow](docs/design.md#integer-overflow) and for bounds behind one branch
  instead of two, and ends the program with the same panics. A loop over such an index now
  vectorizes as one over `xs[i]` does. Eight column-major products of 256 by 256 matrices
  over slices, written `out[i + j*n]`, take 38 ms at `-opt=aggressive`, from 115, and at
  `-opt=speed` 102 ms, from 134, or 38 ms, from 118, with `j*n` computed before the inner
  loop: the multiplication keeps its own check, and `-opt=speed` leaves that in the loop
  ([Overflow checks in index arithmetic](docs/comments.md#overflow-checks-in-index-arithmetic)).
- The fourteen interfaces of the [standard interface catalogue](docs/standard-library.md#standard-interface-catalogue)
  are [predeclared names](docs/design.md#predeclared-names), rationale under
  ["The interface catalogue is predeclared"](docs/comments.md#the-interface-catalogue-is-predeclared).
  A bound is `where Ordered(T)` and a view `dyn Iterator(u8)`, with no import. `interfaces.Ordered`
  after `import "base:interfaces";` names the same interface, so existing code compiles unchanged,
  and it is how a package that declares its own `Ordered`, which shadows the predeclared one,
  reaches the catalogue's. The bundled packages and their `api.loki` files use the bare names, and
  a diagnostic that said `interfaces.Ordered` says `Ordered`.
- An unfixed constant filling a parameter written `$T`, or an element of a `..$T` pack, binds `T`
  only when no typed argument does, and otherwise converts to the type that argument binds
  ([Procedures with inferred generic parameters](docs/design.md#procedures-with-inferred-generic-parameters)).
  With `x: f64`, `math.max(x, 0)`, `math.max(0, x)`, and `math.min(3, x)` were `L0392`, since the
  literal bound `T` to `int` beside the argument's `f64`, and needed `0.0` or `i64(1)` written out.
  Constants alone still bind their default type, and a floating one now decides it over an integer,
  so `math.max(1, 2.5)` is an `f64`. A constant that does not convert is reported as an argument of
  the bound type: `` `max(u8)` does not apply: argument 2 is `untyped int` where `u8` is wanted ``.
- A mutable loan that a call's receiver or argument takes is reserved until the call starts, so the
  arguments after it and the defaults may read its place
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows), rationale under
  ["A call's mutable loan is reserved until the call starts"](docs/comments.md#a-calls-mutable-loan-is-reserved-until-the-call-starts)).
  `c.add(c.get())`, `xs.append(xs.len())`, `xs.append(xs[0])`, `put(inout c, c.n + 1)`,
  `poke(&mut c, c.n + 1)`, and through a pointer `p^.add(p^.n)` and `poke(p, p^.n)`, were `L0511` or
  `L0641` and needed a local for the value read. The loan is one an `inout` receiver or argument
  takes, `&mut place` written as the argument, or a mutable carrier read from a place, by itself, in
  a record passed by value, or in a variadic pack. While it is reserved the place may be read, not
  written, moved, mutably borrowed, or invalidated, so `c.add(bump(&mut c))` is still `L0511`, whose
  message now says "reserved borrow". A borrow of the place that a later argument hands to the
  call, as in `c.rename(c.name)` and `xs.append(..xs[:])`, still conflicts, and is now reported at
  the call as `L0512` for an `inout` receiver. A `move` is not deferred, and neither is a carrier an
  argument computes, as in `poke(pick(p), p^.n)`. Nothing that compiled is rejected by this change.
  A conflict found where a reserved loan starts has a note pointing at the call, and a call whose
  later argument already conflicts with the reservation, as `both(p, pick(p))`, is reported once.
  The place may be reached through an index that calls a procedure, as in
  `rows[pick()].set(rows[0].flag)`, and the carrier may be read out of a map's element, as in
  `poke(m^[1], m^[1]^.n)`: the index is evaluated once, where the argument is.
- The documentation moved into [docs/](docs/): [design.md](docs/design.md),
  [grammar.md](docs/grammar.md), [compiler-guide.md](docs/compiler-guide.md),
  [standard-library.md](docs/standard-library.md), and the other reference documents. The release
  bundle ships them in its `docs` folder; `readme.md`, `CHANGELOG.md`, and `LICENSE` stay at its
  root.
- The parent of a `parallel` block may write a file-scope or `static` variable that no running
  task reserves ([Globals while tasks run](docs/design.md#globals-while-tasks-run), rationale under
  ["Tasks that borrow, joined by their block"](docs/comments.md#tasks-that-borrow-joined-by-their-block)). Every such write between the
  first `spawn` and the join was `L0731`, so a program whose block lives in `main` around its loop
  could write no plain global from the main thread. A task reserves what its procedure may read or
  write, and what the drops its thread's exit runs may; every task also reserves a variable whose
  borrow is returned, retained, sent, or stored through a carrier anywhere in the program, since a
  task may read it through that borrow. `L0731` on a parent's write now names the task that may
  read the variable, the drop hook, or where the borrow is kept. A task's own write of such
  storage is an error as before, and nothing that compiled is rejected by this change.
- The diagnostic for a place passed unmarked to a `move` parameter names the copy as well as the
  transfer ([Parameter semantics and ABI lowering](docs/design.md#parameter-semantics-and-abi-lowering)).
  `send.try_send(next)` reported only `move(...)`, which ends `next`, so a loop that still needed
  its counter copied it to a second local first. `L0501`, and the `L0392` note for a rejected
  member, now add "or `.clone()` for a copy" when the argument's type has one:
  `send.try_send(next.clone())` sends a temporary and leaves `next` live.
  [Channels](docs/standard-library.md#channels) and `examples/channels.loke` show that spelling, and
  ["Channels end by ownership"](docs/comments.md#channels-end-by-ownership) records why a send has no
  copying member.
- [Implicit type conversions](docs/design.md#implicit-type-conversions) now says that an unfixed
  constant converts to a [distinct type](docs/design.md#distinct-types) as it does to that type's
  underlying type: `limit: Meters = 3;` and `id < 10` need no written conversion, while a typed
  value still does. The compiler already accepted this; the list named built-in types only.
- The specification no longer describes this compiler's own behavior. Copy-cost warnings, the
  executable's entry and runtime symbol names, what a windowed program's standard handles are,
  the assemblers, and the `-debug` foreign-call check moved to
  [compiler-guide.md](docs/compiler-guide.md#copy-cost-diagnostics); its diagnostic codes were
  dropped from design.md, which names what each diagnostic reports; and how `@(cpu_dispatch)` copies
  callees and how `@(intrinsic)` declarations are written to
  [compiler-architecture.md](docs/compiler-architecture.md#cpu-dispatch). Nothing a program means
  changed. [`unsafe.transmute`](docs/design.md#unsafetransmute) no longer calls a union's tag encoding
  unspecified, since [Representation](docs/design.md#representation) specifies it.
- [Weakening and reborrows](docs/design.md#weakening-and-reborrows) now says which views keep their
  constant elements apart as the compiler already did: a slice literal does, as a fresh borrow of
  a range does, and a range sliced through a pointer, as `p^[mut 0:2]`, does not, since it
  reborrows the pointer. Nothing a program means changed.
- A thread the runtime did not start attaches itself the first time it calls a Loke export or a
  callback Loke handed to C
  ([Values that outlive every scope](docs/design.md#values-that-outlive-every-scope)), so code on a
  library's own thread, such as an audio device callback, needs no setup. A C host need not call
  `loke_rt_v1_thread_attach`, which now does nothing on an attached thread. To have the thread's
  `thread_local` values dropped, the host calls `loke_rt_v1_thread_detach`, as before.
- The [printed form](docs/standard-library.md#printed-forms) of a `dyn` view of an interface with a
  `format` slot of `fmt.Formattable`'s shape is documented as the value it views, as the compiler
  already printed it; the table said such a view printed its type's name.
- `container.Priority_Queue_Iterator(T)` and `Small_Array_Iterator(T)` are aliases of
  `container.Slice_Iterator(T)`, the read-only cursor over a slice that both containers return, so
  a diagnostic about a queue's iterator no longer names the small array's.
- Inserting a new key into a [map](docs/design.md#maps) hashes it once rather than twice when the map
  does not grow: the lookup that finds the key absent also finds the slot it takes. Inserting a
  million 48-byte strings fell from 607 ms to 560 ms, and a million integers from 110 ms to 103 ms.
- `lokec -version` and `loke-lsp -version` name the revision a build comes from, so a build of the
  development tree no longer passes for the release before it: `lokec 0.9.0
  (v0.9.0-14-g01989c09-dirty)`. A release still prints `lokec 0.9.0`, and a build with no recorded
  revision adds `(unstamped)`. `build-stamp.ps1` gives the Odin flag that records it; `test-all.ps1`
  passes it ([Inspecting a compilation](docs/compiler-guide.md#inspecting-a-compilation)). A `-g`
  build's debug information names the same producer.
- [Lifecycle hooks and resource types](docs/design.md#lifecycle-hooks-and-resource-types) now states
  which body-local hooks come too late (`L0488`), as the compiler already reported: one under a
  `when` that could not be selected where the record is declared, or in a static `foreach` body,
  once an earlier statement relied on how the record is copied or dropped; asking only its size
  does not. [Methods and implementation blocks](docs/design.md#methods-and-implementation-blocks) now
  states that a body-local block cannot declare a member an earlier use generated, as `format` or
  `hash` (`L0409`). The `L0488` report no longer says whether a block applies could not be told,
  which did not fit a `foreach`.
- `find_or_insert`, `try_find_or_insert` and `try_insert` on a map of unmanaged elements, such as the
  counting idiom on a `map[int]int`, push no unwind frame.
- Slicing a `string` or a `string_view` tests only the bytes at its bounds, in constant time, rather
  than validating the whole range, since the text is already valid UTF-8. `rest = rest[1:]` over
  256 KB took 145 s and now takes under 0.2 s. A bound inside a sequence still panics.
- Comparing a fixed array of more than 8 elements or 64 bytes generates a loop rather than a few
  instructions per element, so `[4096]u8 == [4096]u8` is about 40 lines of IR, down from about 16,400.
- [design.md](docs/design.md) is shorter and no longer specifies the library, with no
  change to what a program means.
  [standard-library.md](docs/standard-library.md) now specifies printing, `core:slice`,
  `core:container`, `core:simd`, `core:sync`, `core:mem`'s regions, and the
  interface catalogue. Provenance tracking rules moved to the
  [Analysis guarantees](docs/design.md#analysis-guarantees) appendix, and
  [Inferred effects](docs/design.md#inferred-effects) states once how the effects are
  computed. The `Type_Kind` listing no longer names the deleted `Any_View`.
- A procedure returning a fallible union whose success carries `Unit`, such
  as `Result(Unit, E)` or `Option(Unit)`, may now reach the end of its body or
  use `return;` to succeed, as one returning `Status(E)` may, when the result
  as written makes the payload `Unit`. A body generic over `Result(T, E)` still
  writes `return .ok;` in an instance where `T` is `Unit`, and its `return;`
  is `L0326` with a note saying why ([One result](docs/design.md#one-result)).
- The specification no longer lists an implicit conversion from a variant's
  payload to its union, which the compiler never had and `L0352` rejects
  ([Implicit type conversions](docs/design.md#implicit-type-conversions)). It now
  says what a procedure type's runtime member table holds: its parameters,
  then its result, as nameless entries ([`type` and
  `typeid`](docs/design.md#type-and-typeid)). The iteration protocol spells
  `iter`'s receiver `self: ^`, as the catalogue's `Iterable` does, and says a
  plain `self` also meets it ([Iteration protocol](docs/design.md#iteration-protocol)).
- Elements of a view at different constant indices are now different places
  wherever it is known where the view starts: in a view parameter, and in a
  local view borrowed from a range or resliced from one by a constant. So
  `&mut xs[0]` leaves `xs[1]` usable, and a switch over `xs[0].first` allows a
  store into `xs[1].first`
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). An index
  that is no constant, or a copy of the view, may still name any element.
- Checking is faster: front-end time fell 3-16% on the examples and
  benchmarks taking over 30 ms (`bench/workspace` 184 to 162 ms,
  `examples/corpus_runner.loke` 249 to 228 ms), compiler peak working set
  2-7%, and language-server operations on `bench/workspace` 6-12%.
  Provenance summaries no longer rebuild a body none of whose callees'
  summaries changed, and the per-body analysis arenas no longer lock on every
  allocation. Diagnostics are unchanged.
- A thread that finds a `sync.Once` action, or a `sync.Lazy(T)`'s `init`,
  still running now blocks after a short spin instead of spinning until it
  finishes, so slow setup no longer costs every waiting thread a processor
  ([Atomic operations and Once](docs/standard-library.md#atomic-operations-and-once)). With
  24 threads on 6 processors waiting on 6 ms setups, CPU time fell from about
  1.3 s to 0.17 s, about what the setups themselves take. It needs no new
  link library.
- A bare `where` bound grants its declaration the associated constants that
  met the interface, as it grants slots, in the signature, the other bounds,
  the body, and a record's fields, and grants the slots of an application the
  interface composes on that application's subject, so a `linalg.Scalar(T)`
  bound reaches `T.Real` and `linalg.Real`'s slots on it in any package
  ([Interface bodies](docs/design.md#interface-bodies)). An associated constant
  requirement such as `T.Real -> type` is now met, when the applying package
  sees no such member, as a slot is: by an inherent member whatever its
  visibility or an extension in the interface's package. An application that
  was false for that reason alone, as `linalg.Scalar(f64)` was outside
  `core:math/linalg`, is now true, in a `when` condition too.
  `core:math/dense` no longer declares its own `Real` for `f32`, `f64`, and
  `math.Complex`, and the methods `Lu.reciprocal_condition`,
  `Symmetric_Eigen.values`, `Svd.singular_values`, `Svd.rank`,
  `Svd.solve_into`, and `Svd.solve` restate `where linalg.Scalar(T)`, which
  their records already require.
- A `typeid_of(T)` constant is specified to have no number during
  compilation: bit casting one with `unsafe.transmute`, or comparing one with
  a `typeid` built from a bit pattern, is a compile-time error where a
  constant is required (`L0688`, `L0341`) and is evaluated when the program
  runs elsewhere. Comparing two `typeid_of` constants still folds. This is
  the compiler's existing behavior
  ([`type` and `typeid`](docs/design.md#type-and-typeid)).
- A NaN result's sign and payload are unspecified, and can differ between
  optimization and CPU levels, at compile time, or when the optimizer swaps
  the operands of `+` or `*`
  ([Floating-point operators](docs/design.md#floating-point-operators)).
  `core:math/linalg`'s same-bits promise now excepts which NaN a NaN result
  is.
- `core:fs` is documented to pass paths to Windows as given: an ordinary path
  is normalized before any link in it is followed, so
  `local/junction/../x` names `local/x`, while an extended-length `\\?\`
  path is not normalized ([`core:fs`](docs/standard-library.md#corefs),
  [Filesystem operations](docs/standard-library.md#filesystem-operations)).
- `core:math/repro`'s `sin`, `cos`, and `tan` are proved correctly rounded for
  every `f64` argument, against the published hard-to-round cases of
  Lefèvre, Ly, and Zimmermann (ARITH 2026) and CORE-MATH, with the same
  results; the probe checks them on the hardest of those cases
  ([`core:math/repro`](docs/standard-library.md#coremathrepro)).
- `core:math/repro`'s `exp` takes 14 ns rather than 19, and `pow` 55 rather
  than 60, with the same results: their shared kernel's dependency chain is
  about a third shorter. `log`, `log2`, and `log10` take 1 to 4 ns less per
  call the same way, and about 5 ns less in a chain of dependent calls, and
  `pow` 4 ns less again for its own logarithm.
- `core:math/repro`'s `f32` functions are faster, with the same results:
  `sin_f32`, `cos_f32`, `tan_f32`, and `pow_f32` try a single-`f64`
  approximation first, as the others already did, and every `f32` rounding
  decision lost a mispredicted branch. `sin_f32` takes 27 ns rather than 61,
  `tan_f32` 30 rather than 88, `pow_f32` 35 rather than 92, and `exp_f32` 14
  rather than 20.
- `core:math/geometry`'s predicates are faster where their floating-point
  filter decides, with the same results: their exact paths are `@(cold)`, so
  the filter is inlined into its callers. `orient2d` takes 2.7 ns rather than
  6.9, `orient3d` 5.9 rather than 10.5, `incircle` 6.3 rather than 7.2, and
  `insphere` 16.7 rather than 17.9.
- `math.sqrt` and `math.sqrt_f32` are the processor's square root instruction
  rather than a call to the C library: as correctly rounded, about as fast,
  and with a compile-time value, so `ROOT :: math.sqrt(2.0)` is a constant
  ([`core:math`](docs/standard-library.md#coremath)).
- `math.floor`, `ceil`, `trunc`, and `round`, in both widths, have
  compile-time values, and are SSE4.1's rounding instruction from
  `x86-64-v2` rather than a call to the C library, with the same exact
  results.
- `math.mod` and `math.mod_f32` have compile-time values, so
  `PHASE :: math.mod(7.5, 2.0)` is a constant; at run time they are still
  the C library's `fmod`, which is exact.
- Every Clang command now passes the CPU level's `-march` and
  `-ffp-contract=off`, the runtime's C sources included, whose default let
  Clang fuse `a*b + c` once a level has FMA. `-print-toolchain` prints both
  flags, for a C host compiling the runtime itself.
- An optimized build links the runtime as LLVM bitcode, optimized together
  with the program, when `lld-link.exe` is installed beside Clang, as the LLVM
  installer puts it; `-print-toolchain` reports this as `lto=yes`. The
  benchmarks run 2 to 9 percent faster and their executables are 5 to 30
  percent smaller, for 6 to 12 percent longer optimized builds (a third
  longer for the smallest). `-opt=none` builds, `-runtime=<dir>` builds, and
  machines without lld-link link machine code as before
  ([Common options](docs/compiler-guide.md#common-options)).
- In such a build, `append` of one element into spare capacity and a map's
  lookup are inlined into the program, specialized for the element and key:
  the key's `hash` and `==` are called directly instead of through a table.
  Appending `int`s runs 17 percent faster, `map[int]int` lookups and updates
  19 percent, `map[string]int` 5 percent, and `bench/collections.loke` 9 to 15
  percent, for executables at most 3 KB larger
  ([Container fast paths](docs/compiler-architecture.md#container-fast-paths)).
- Under `-panic=unwind`, a procedure publishes to its unwind frame only the
  locals its cleanups read, and a procedure that registers no cleanup keeps
  no frame, live flags, or env at all. The other locals' addresses no longer
  reach the runtime, so the optimizer keeps them in registers:
  `bench/dense.loke` runs 14 percent faster, most of the difference
  `-panic=abort` makes.
- The runtime entries that end the program are declared `cold noreturn`, in
  the generated module and in `runtime/loke_rt.h` (`LOKE_RT_FAILURE`), and the
  branch to a checked operation's panic carries weights saying it is not
  taken. This states what LLVM inferred; no benchmark changed measurably.
- A procedure that registers no cleanup no longer calls the runtime to pop an
  unwind frame it never pushed each time it returns. The call survived
  optimization and inlining, so every such procedure paid for it; a small
  floating-point kernel ran about a third faster without it.
- `lokec` checks and emits about a fifth faster, with the same output: the
  front end takes 14 to 33 percent less time on the examples and benchmarks,
  and `loke-lsp` answers an edit about a sixth sooner. Ownership analysis
  keeps its scratch memory between procedures instead of returning it to the
  system, and creates its tables only when it fills them; the borrow solver
  visits only the loans an event releases; the lexer matches an operator by
  its first byte.
- A release's `lokec.exe` and `loke-lsp.exe` are built with Odin's `-o:speed`,
  which makes the compiler two to three times faster still; `test-all.ps1
  -Full`, the gate CI runs, tests that build. The quick gate and
  [Building from source](readme.md#building-from-source) keep the default,
  which builds in about a second rather than a minute.
- The test harness ends a launch still running after five minutes, with every
  process it started, and fails its case, so a stalled program no longer
  hangs `test-all.ps1` until CI's job limit
  ([Testing and verification](docs/compiler-architecture.md#testing-and-verification)).
  The processes `lokec` and the harness start, clang and test executables
  among them, now inherit only their standard handles, so one child no
  longer keeps another's output open.

- A value whose bits are not a representation of its type, a `bool` other
  than 0 or 1, an enum value naming no member, a null `^T`, or a union tag out
  of range, and a read of storage that holds no value, such as an unwritten
  part of `x: T = ---`, are now specified as undefined behavior by every
  unchecked route, and the specification lists which types have such patterns
  and which do not. Every 32-bit pattern is a `rune`, so a compile-time
  `unsafe.transmute(rune, ...)` of a surrogate or out-of-range code point now
  folds instead of being rejected. Every pattern is also a `typeid`: an id no
  type has compares unequal to every real one, prints as its number, and
  answers the `Invalid` entry from `type_info_of`, while an `any_view` whose
  id names no type is invalid
  ([Invalid representations](docs/design.md#invalid-representations)).
- `L0399` for a dependency name that two manifests require as different
  directories now says that a `-collection` for the name chooses one directory
  for the whole program, which is how a shared dependency is vendored
  ([Projects](docs/compiler-guide.md#projects)).
- A borrow of a place reached through a pointer, as `&mut h^.count` or
  `h^.items[:]`, now reborrows the pointer for that place only, so another
  field stays usable while the borrow is in use: `h^.total += 1` beside
  `count := &mut h^.count` now compiles, as it does for a local. So does a
  field reached through a pointer to that pointer, as `p^^.total` beside
  `&p^^.count`, and another field inside a `foreach` over a field reached
  through a pointer, as `h^.count = item` in `foreach (item in h^.items)`.
  Copying the pointer, or passing it to a procedure, still conflicts with the
  borrow ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).

- `fs.read_directory` now documents its contract: entries come in the
  filesystem's own, unspecified order, `.` and `..` are never yielded, and a
  directory changed during the walk is not snapshotted, so an entry added,
  removed, or renamed meanwhile may be yielded, missed, or yielded under both
  names, without failing the walk
  ([Filesystem operations](docs/standard-library.md#filesystem-operations)).
- `core:fs` now documents how a link behaves until symbolic links are
  supported: `metadata` and a directory entry classify a junction or a
  directory link as a `Directory` and a file link as a `File`, and
  `Kind.Other` is reserved. Opening, reading, writing, and enumerating go
  through the link to its target, while `remove`, `remove_directory`,
  `rename`, and `replace_atomic` act on the link itself and leave the target
  as it was
  ([Filesystem operations](docs/standard-library.md#filesystem-operations)).
- `fs.rename` now returns only once the rename is durable, and
  `fs.File.flush` is documented as making written data durable, which it
  already did.

- `core:math` now documents that its transcendental functions (`pow`, `exp`,
  `log`, `log2`, `log10`, `hypot`, the trigonometric functions, and their
  `_f32` twins) are not deterministic: one executable can give different last
  bits on another machine, because the C library picks its algorithm by the
  processor's features, and an optimized build can fold a constant call with
  the compiling machine's library. Avoid them where results must agree bit for
  bit, as in lockstep simulation
  ([`core:math`](docs/standard-library.md#coremath)).
- Compile-time evaluation reuses the storage it releases, which no longer counts
  against its 64 MB limit (`L0342`)
  ([Compile-time procedure evaluation](docs/design.md#compile-time-procedure-evaluation)).
  A `core:math/repro` call that takes its slow path now uses 1.2 to 5.6 MB
  rather than 4.7 to 24 MB, so one constant can fold eight or more such calls,
  and a compile-time `math.fma` uses about a third of what it did.
- The specification now documents a foreign import's path forms: `system:name` for a library on
  the linker's search path, and a relative path resolved from the importing file's directory, as a
  relative package import is, whatever directory the compiler runs in
  ([Foreign system](docs/design.md#foreign-system)).

### Fixed

- A failed link reports what Microsoft's linker said. `link.exe` writes its
  errors to standard output, which `lokec` did not read, so where clang linked
  with it rather than lld-link, as it does for an unoptimized build depending
  on clang's version, the report held clang's closing line alone, and a foreign
  link name no library defines was `L0403` instead of `L0633`.
- The debugger-deadline test no longer fails when its program is slow to start
  on a loaded machine: a run that ended before the program reached its loop is
  repeated with twice the deadline. A failed cdb run reports cdb's exit code
  and output, which is on standard output.
- The debugger test probes each cdb candidate. Every probe ran the last
  candidate's command, the Windows SDK's path, so a machine with only that one
  then launched the first name, `cdb`, and failed, and a machine with only an
  earlier one skipped the test.
- `fs.replace_atomic`, `fs.replace_atomic_text`, and `fs.rename` replace a
  target file that another process holds open with delete sharing, as a virus
  scanner or search indexer briefly does to a file just written
  ([Atomic replacement](docs/standard-library.md#atomic-replacement)). The
  rename failed then with `Permission_Denied`, intermittently. A file is now
  renamed with POSIX semantics, falling back to the classic rename on a volume
  or Windows version without them; a directory keeps the classic rename, so it
  still never replaces a directory.
- The quick and full test gates fail on unit-test leaks and bad frees, and reject a
  missing compiler tool instead of accepting a stale successful exit code.
- Generated borrow and carrier-store matrices check compiler exit status and
  reject unrelated or unmatched diagnostics. The large-integer division test
  checks the remainder's magnitude directly rather than comparing bit lengths.
- Example tests no longer build concurrently to the same output. LSP process
  tests enforce a lifetime deadline even while writing to a stalled server,
  and debugger events no longer extend a windowed test's total deadline.
  Debugger capability probes also handle unavailable Windows app aliases
  without crashing Odin's test runner.
- Borrow checking handles `unsafe.storage` as a field borrow before recording
  call effects, avoiding an internal assertion while compiling programs that
  use uninitialized storage. The editor grammar highlights the predeclared
  `Uninit` type.
- A call handed a named record that holds mutable carriers, whose result is read from one field,
  borrows only that field's roots ([Procedure result
  contracts](docs/design.md#procedure-result-contracts)). With
  `first :: proc(pair: Pair) -> ^mut int { return pair.first; }`, `held := first(pair); right = 3;`
  while `held` was in use was `L0512` for `right`, the root of `pair.second`; the same held for an
  `Option(^mut T)` field, a generic record, and a generic indexing operator, method, or forwarding
  call.
- A [delegated operator](docs/design.md#delegating-operators) has the result contract of the
  overload it forwards to. Its result derived from every argument, so `wrapped[0]` through
  `impl Wrapped { delegate([]); }` kept the roots of the fields the underlying operator never
  reads borrowed (`L0511`, `L0512`).
- A `switch` over a place reached through an index that calls a procedure, as
  `switch (s[at()].first)`, lends only that place while a payload binding is in use, as
  `s[k].first` does ([Places and overlap](docs/design.md#places-and-overlap)).
  `bump(&mut s[at()].cells[1])` in a case was `L0641`, as the case's view of the subject evaluated
  the index a second time and took a mutable reborrow of all of `s`.
- A copy of text made by `text.copy()`, `strings.copy`, `strings.try_copy`, or a
  `String_Builder`'s `copy_string` or `try_copy_string` is in the region of the allocator it was
  copied into, the default provider's when none is named, and in no region of the text it read
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
  It also kept the regions of its source, so a procedure lent a record could not send
  `strings.copy(state.name)`, `state.name.copy()`, or `state.builder.copy_string()` to another
  thread (`L0726`), and a task given such a copy reserved the arena its source was in until the
  join (`L0732`); only a concatenation such as `"" + state.name` was accepted. A copy into an
  allocator the procedure received is rejected as before, and so is `state.name.clone()`, a logical
  copy that shares its source's allocation; its `L0726` note now says so and names `copy()`
  instead of suggesting the default allocator, which a clone already uses.
- The order of a package's `impl` blocks, and of its files, no longer decides whether a generic's
  bound holds ([when statement](docs/design.md#when-statement): file-scope declarations may appear
  in any order). A block on a record was declared by resolving the record's fields, so a field such
  as `queue: container.Priority_Queue(int, By_Value)` asked for `By_Value.call` before a block
  written later, or in a file that sorts later, had supplied it: `impl Holder` ahead of
  `impl By_Value` was `L0444`, and renaming a file made the same package compile. A block on a type
  named outright, or on an alias of one, is now declared without resolving the type, and so is one
  whose subject is a pointer, slice, dynamic array, map, or array of a literal length over such
  names. A block on an alias of a generic application, as `impl Slice_Box` is after
  `Slice_Box :: Box([]int)`, is a block on `Box([]int)`, as if written `impl Box([]int)`: declaring
  it no longer instantiates the type, which asked `Box`'s bound before a later `impl []int` had
  met it. It also ranks as that application does, so its member wins over one of the same name in a
  block on `Box($T)`, where the two were `L0409`. A block whose subject has to be resolved, as a
  procedure type, an anonymous record, a `dyn` view, an array of a named length, or a generic
  application inside one of these, is declared when a bound first asks for the members of its
  type: `impl []Box(proc(p: Point) -> int)` ahead of `impl proc(p: Point) -> int`, which supplies
  what `Box`'s bound needs, was `L0406`.
- An element a composite literal has already built is dropped when a later element leaves with
  `or_return` or an `or_else` exit ([or_else expression](docs/design.md#or_else-expression)), as a
  call's earlier arguments are. `p := Pair{Tracked{1}, fail() or_return};` leaked `Tracked{1}`: its
  drop hook never ran, and neither did the release of what it owned. The same held for an array,
  slice, dynamic-array, and map literal, where the storage a dynamic array or map had reserved
  leaked with the elements, for a literal inside a variant construction or another literal, and
  for an element that was moved or cloned in.
- An extension block's public procedure takes its name in the package whether or not a generic
  extension with a public procedure of that name is written before it. The generic block reserved
  the name first, so `impl vendor.Thing { @(public) describe :: ... }` after
  `impl vendor.Cell($T) { @(public) describe :: ... }` was `L0304`, and compiled in the other
  order.
- An owned element of a `foreach` over a user iterator has the
  [region provenance](docs/design.md#allocator-regions-and-region-provenance) of its `next` call's
  result, as the result of a `next` called by hand has. It took the regions of what the loop
  iterates, so a stage that received a `thread.Receiver` could not send on an item it received:
  `foreach (job in jobs) { out.send(move(job)); }` was `L0726`, and so was sending the result of a
  call through a plain procedure type that the item was moved into, while the same loop written
  with `jobs.receive()` compiled.
- `reserve(n)` and `try_reserve(n)` on a dynamic array that has to grow give it a capacity of
  exactly `n` ([Dynamic array container operations](docs/design.md#dynamic-array-container-operations),
  rationale under ["`reserve` takes its capacity exactly"](docs/comments.md#reserve-takes-its-capacity-exactly)).
  They rounded the request up to `append`'s growth step whenever the array already had storage, so
  `xs.try_reserve(98304)` on an array of capacity 65536 allocated 131072, and to 8 for a smaller
  request. `make([dynamic]T, len, cap)`, a `[dynamic]T{...}` literal, and a clone are sized the
  same way, and `Deque`, `Priority_Queue`, and `String_Builder` follow; a `Deque` also shrinks to
  the capacity asked for where it kept 8. `append`, `insert`, and
  `resize` still grow geometrically. A loop that calls `reserve(x.len() + 1)` before each
  insertion now moves the array every time: reserve ahead instead, as in
  `x.reserve(x.cap() * 2 + 8)` when `x.len() == x.cap()`.
- A [struct literal](docs/design.md#struct-literals) zero-fills the fields it omits when another field's
  type has [no zero value](docs/design.md#types-with-no-zero-value). With a `Box(T)` field, or a field
  of an enum with no member represented by `0` in a literal with any runtime element, the omitted
  fields were left uninitialized: `Thing{big = box(...)}` for `Thing :: struct { a: u64, big: Box([4]u8) }`
  read garbage from `a`. The same held for such a struct nested in another literal or built as a
  fixed array's element.
- A conversion of a [conditional expression](docs/design.md#conditional-expression) of unfixed
  constants with a runtime condition, such as `u8(1 if solid else 2)` or
  `i8(LIMIT if solid else -LIMIT)`, compiles: it emitted invalid IR that clang rejected (`L0403`).
  The operand takes the target type when a constant of its kind would convert to it implicitly, so
  `u8(300 if solid else 2)` is `L0352` as `u8(300)` is, and otherwise its default type, so
  `int(1.5 if solid else 2.5)` truncates at run time. A type that only a `hook(convert)` converts
  to still gives the operand the hook's parameter type.
- A spread into a [variadic pack](docs/design.md#variadic-parameters) whose parameter may keep values,
  as `keep(..lists)` or `keep(first, ..lists)` for `@(escape=static) lists: ..[]int`, keeps only
  what the spread's elements hold, which the pack copies in, not the spread slice's own storage.
  A spread of a local `[][]int` whose slices view process-lifetime storage was `L0647`, and the
  result of such a call through a procedure value was `L0513` once the spread slice ended.
- A named procedure passed in a `@(cross_thread)` `..proc()` pack gets the `L0707` race warning
  for the shared storage it writes, as it does through a single `@(cross_thread)` parameter
  ([`@(cross_thread)`](docs/design.md#cross_thread)); the checks looked at the pack as one argument.
- `L0260` no longer warns about a doc comment on a field of a type written in an array's length,
  a parameter's default, a literal's element, a `when` condition, or any other expression outside
  a procedure body ([Doc comments](docs/design.md#doc-comments)).
- A [foreign binding](docs/design.md#foreign-system) whose `@(link_name)` names an LLVM intrinsic the
  program also reaches through a built-in, such as `llvm.ctpop.i64` beside `math.count_ones` on an
  `i64`, builds: the module declared the intrinsic twice, and clang rejected it.
- `L0443`, a compile-time value an interface parameter's type cannot represent, shows the value as
  written: `1.5`, where it showed the generic cache's encoding `f64:3ff8000000000000`.
- `L0727`, a replaced `core:thread` that lacks what a `parallel` block or a `spawn` needs, points at
  the block's keyword or the spawned call; it had no location.
- `_ = nil` is `L0310`, as `x := nil` is: a discard gives `nil` no type. It passed the checker and
  stopped the backend with the internal error `L0405`.
- `L0731` says a task or procedure certainly reaches through a global where any route to it does.
  With one route past a [provenance precision limit](docs/design.md#minimum-provenance-precision) and
  another exact, it said "may reach" or "reaches" depending on which the compiler met first.
- Compile-time rotations, `next_power_of_two`, wrapping integer operators, `fma`, sorting, and
  `foreach` over a range release their temporaries, so only what an evaluation keeps counts
  against its memory limit.
- A map key that is a fixed array of more than 8 elements or 64 bytes hashes in a loop, as its `==`
  already compared. One of up to 4,096 bytes was unrolled, so a `[4096]u8` key emitted about 16,000
  instructions into its hash.
- A postfix chain, such as `a.b[0]^`, counts one nesting level per postfix toward `L0222`'s limit,
  as a binary operator does. It counted one more, so a binary operator built on it had one level
  less room.
- A replaced `core:simd` that passes `simd_reduce` a runtime fold, or a `Fold` member the compiler
  has no instruction for, is `L0687`; the compiler crashed.
- A task that hands its own zero-valued container to a helper that grows it, through `inout`,
  `^mut`, a method's `inout` receiver, or a move in and out, reserves no allocator region
  ([Allocators and tasks](docs/design.md#allocators-and-tasks)): the container binds the default
  provider when it first needs storage. Two such tasks in one `parallel` block were `L0732`, as
  sharing a region the compiler could not name; they now compile. A container built `via` another
  allocator still reserves that allocator's region through the helper.
- A chunk a `foreach` over [`chunks_mut`](docs/standard-library.md#chunks-of-a-mutable-slice) binds, and
  a view a user's iterator hands out, is in the
  [allocator regions](docs/design.md#allocator-regions-and-region-provenance) of the storage it views.
  It was in a region the compiler could not name, so a batch whose tasks each fill one slot of a
  results array with an owned value, as
  `foreach (slot, i in all.chunks_mut(1).indexed()) { spawn fill(i, slot); }` does, was `L0732`
  ([Allocators and tasks](docs/design.md#allocators-and-tasks)); it now compiles when the default
  provider backs every slot. Slots an arena backs, or ones a parameter names, are still `L0732`,
  which now names the region.
- A borrow of a place in one half of a
  [`split_at_mut`](docs/standard-library.md#splitting-a-mutable-slice) no longer conflicts with a place
  in the other half. `spawn set(&mut halves.left[0]); spawn set(&mut halves.right[0]);` in one
  `parallel` block, and a loop over `halves.left.chunks_mut(n)` beside one over
  `halves.right.chunks_mut(n)`, were `L0641`. A borrow of a place in a chunk of a
  [`chunks_mut`](docs/standard-library.md#chunks-of-a-mutable-slice) traversal is likewise free of later
  chunks when it is taken through a copy of the chunk, as `chunk := rows; spawn set(&mut
  chunk[0]);`, or through a chunk of the chunk, whichever inner loop bound it. Both were `L0641`
  on the next step. A borrow still suspends its own half or chunk, and the slice that was divided.
- A borrow of a place in a chunk, such as `&mut rows[0]` in a `foreach` over
  [`chunks_mut`](docs/standard-library.md#chunks-of-a-mutable-slice), no longer suspends the chunk a
  later step binds, as a copy of the chunk does not. A task given one, as
  `foreach (rows in view.chunks_mut(1)) { spawn set(&mut rows[0]); }` starts, and one kept in a
  container across steps, was `L0641` on the next step. The borrow still suspends its own chunk,
  the view, and the view's source while it is in use. Chunking the source again while it does is
  reported once, where the second traversal uses the source, not again at each place it lends.
- The result of a call through a procedure value is in the
  [allocator regions](docs/design.md#allocator-regions-and-region-provenance) that the procedures of its
  type the program uses as a value return their results in
  ([Procedure result contracts](docs/design.md#procedure-result-contracts)). It was in an unknown
  region unless the call passed an allocator, so two tasks that each kept such a result, as a batch
  taking its per-item work as a `proc` parameter does, were `L0732`
  ([Allocators and tasks](docs/design.md#allocators-and-tasks)); they now compile when every such
  procedure builds its result with the default provider or an allocator it is passed. A
  compiler-provided member used as a value, such as a map's `lookup_value`, counts by where it
  puts its result.
- A [map](docs/design.md#maps) spreads keys whose hashes differ only in their high bits. It took a key's
  slot from the low bits of its `hash` alone, and the built-in integer hash carries bits only upward,
  so the bit patterns of small floats, `math.to_bits(f64(i))`, all started in one probe run and made
  insertion quadratic: 16,000 of them took 210 ms where 16,000 small integers took 1 ms. A `hash` of
  one's own that leaves the low bits alike now spreads too. A key's `hash` returns what it did.
- `lokec -print-toolchain`'s `flag=` lines are enough to compile a C host outside a developer prompt
  ([Building an object for a C host](docs/compiler-guide.md#building-an-object-for-a-c-host)). They name
  the MSVC toolset and Windows SDK with Clang's `-Xmicrosoft-*` options instead of `-isystem` and
  `-L` directories, so `windows.h` is found, Clang's `immintrin.h` comes ahead of MSVC's and an
  `_mm_*` intrinsic no longer fails to link, and headers and libraries come from the same toolset
  even where Clang finds a Visual Studio of its own. A link uses the same flags, and uses `INCLUDE`
  and `LIB` only when both are set.
- A failed link's report starts with the linker's errors. Linking the bundled runtime's cached objects
  passed Clang the runtime's header directory, which it warned was unused ahead of them.
- An owner read through a parameter's carriers is in what the owners there are in, and not in what an
  allocator handle beside them names
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
  `pointer := reader.holder; return pointer^.items;` was `L0537` at a reset of the handle beside
  `items`, which the direct `return reader.holder^.items` was not.
- So is an owner read through a pointer parameter itself, as `holder^.text` with `holder: ^Holder`,
  directly, through a local copy of the pointer, or by a callee the pointer is passed on to. It was
  `L0537` at a reset of the `allocator` beside `text`, though the text was in another arena and the
  same read through a record holding the pointer was accepted.
- A container literal's element that hands one of its temporaries' addresses to a call keeps that
  temporary's storage until the literal is built
  ([Temporaries and procedure boundaries](docs/design.md#temporaries-and-procedure-boundaries)).
  `[dynamic]int{large(1).stash(), large(2).peek()}`, where `stash` kept
  `unsafe.raw_data(&self.bytes)` in a global, printed `1 2`: the second receiver took the first
  one's storage, as it did through an out parameter, though the element type held no address.
- A store through a call's result read through more than four loads lands in what those loads
  reach, as a deeper read written in the caller does
  ([Procedure result contracts](docs/design.md#procedure-result-contracts)). With `f` returning
  `x^.a^.b^.c^.d^.p`, a reset after `target := f(&x); target^ = make(..., allocator)` compiled
  while `a`, which `target` pointed at, was still used, and read freed memory; it is now `L0537`.
  A summary keeps four loads, so such a store may land in anything below the fourth, its sibling
  `b` too: the reset there says it *may* end the region and names that limit, as
  [Minimum provenance precision](docs/design.md#minimum-provenance-precision) asks, and the note for a
  merged path says a result contract keeps 4 loads.
- A provider moved into a record is in the field it was moved into
  ([Allocators](docs/design.md#allocators)). `pair := Pair{move(first), move(second)}` followed by
  ending `pair.first`, by `exchange` or `unsafe.take`, was `L0537` for what `pair.second` backs;
  so was the same after `pair.first = move(first)`. A record holding moved providers that is moved
  on whole, as `other := move(pair); drop(other)`, is now `L0537` for what they back, which
  compiled and freed it.
- A call through a local pointer to a slice, as `pointer := &mut pairs; store(pointer, ...)`,
  leaves what it stores at `pairs^[0].second` in what `second` points at only, as passing
  `&mut pairs` directly does ([Region tracking](docs/design.md#region-tracking)). A reset after it was
  `L0537` for what `first` pointed at. Only a local whose alias names the very carrier goes on
  below it: one standing for a whole record, or one past the 8 steps a written alias keeps, still
  takes all of its target.
- A store of a carrier that could not be one the body's loads read, as `other^.p = spare` with
  `p: ^int` inside a loop stepping `cur = cur^.next`, no longer forgets what was loaded below the
  cursor ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). The load of `t^.next` after
  it was `L0641`.
- A long literal of large calls keeps each element's temporaries until the literal is built when
  the element can hold a C pointer, as `[dynamic][^]u8{large(1).data(), large(2).data()}` with
  `data` returning `unsafe.raw_data(&self.bytes)` does. The second call reused the first one's stack
  slot, so both pointers read `2`
  ([Temporaries and procedure boundaries](docs/design.md#temporaries-and-procedure-boundaries)).
- A result read through a pointer to a temporary borrows what the temporary held, not the
  temporary, as one through a named local's pointer does
  ([Procedure result contracts](docs/design.md#procedure-result-contracts)). `s := name_one(&View{text})`
  with `name_one` returning `x^.name` was `L0513` at the next use of `s`; so was the same read
  through a `..^View` pack lending a temporary.
- A file-scope [`when`](docs/design.md#when-statement) condition reads the `impl` blocks outside any
  `when`, in a package with other pending conditions too. `when (S.size() == 1)` was `L0408`, and
  `is_copyable(G(string))` ignored a later block's bounded `hook(copy)` and took the other branch.
  A condition waits for a branch, in its package or one it imports, holding a block that may
  declare a member it calls on a type or a value, or a hook, for `is_copyable`, including a branch
  an earlier condition just selected. One only its own or another unselected branch could answer
  is `L0389`, naming the member or saying `is_copyable` asked, whichever package is reported first.
- A parameter, a field of one, or an `Option` parameter's payload that the body assigns on every
  path before an [`@(allocator_reset)`](docs/design.md#allocator_reset) reset holds only what the
  assignments stored. `h.allocator = allowed; free_all(h.allocator);` with `h: inout Holder` or a
  managed record, and `other = allowed; free_all(other);` with `other: inout Allocator`, were
  `L0538`, as if the caller's allocator could still be there, and so was a managed record's field
  after another field took a copy of the caller's allocator, as
  `h.items = make([dynamic]int, 0, h.allocator)`. A write on only some paths, in a loop body, or of
  a value read before the assignment, as a saved copy written back, still leaves the caller's
  allocator possible.
- A result read through two loads, as `nest^.two^.q` from `nest: ^Nest`, names only the field its
  last load reads, as one read through one load already named its field. Storing an allocator's
  value through it and then resetting the allocator was `L0537` for the `p` beside it. Loads between
  the first and the last that each read the one carrier their storage holds keep this, as
  `t^.nest^.two^.q` does, and so does each first path of a result read along several:
  `w^.two^.q` or `w^.other^.p` names neither `two^.p` nor `other^.q`.
- A map literal of 100000 entries, as `map[string]string{ "k0" = "v0", ... }`, runs at `-opt=none`,
  where it overflowed the stack: each entry kept its own unwind actions and two stack slots, and now
  `main`'s frame is the same size whatever the literal's length.
- A `[dynamic]` or map literal of large values, such as 300 calls each returning 5000 bytes, no
  longer overflows the stack at `-opt=none`: once the container holds an element that borrows
  nothing and owes no drop, the next element reuses its temporary storage.
- A carrier given a new value after each of thousands of copies compiles in quadratic time, not
  cubic: 4000 of them took an optimized `lokec` 45 s, and take under 4 s.
- A `Deque` of borrowing elements, as `Deque([]int)`, compiles in well under a second. Its
  `make_contiguous` took the region analysis two to three minutes, and every program using such a
  deque paid it.
- A provider taken out of one field, with `unsafe.take` or `exchange`, carries only that field's
  region. Taking `pair.first` carried `pair.second`'s too, so dropping it was `L0537` for an owner
  only the second backed ([Allocators](docs/design.md#allocators)).
- `Deque.try_append` of one borrowed element, or of several, copies them inside the call, so a copy
  that fails is returned rather than panicking; several are lent through a `..^T` pack. `try_append` and `try_prepend` no longer grow the ring before a copy
  succeeds, so a failed copy leaves the capacity, and where the ring starts, as they were
  ([Errors are values](docs/standard-library.md#errors-are-values)).
- An owner read through a carrier whose targets a body cannot name is no longer taken to be in the
  region of an allocator handle beside it in the pointee. `return reader.holder^.items` with `reader`
  a record holding `holder: ^Holder` made the caller's copy look backed by `holder.allocator`, so a
  reset of that allocator was `L0537`. Reading the handle itself, or a copy of the whole pointee,
  still names an allocator the analysis cannot name
  ([@(allocator_reset)](docs/design.md#allocator_reset)).
- A callee that swaps or rotates carriers through a temporary, as `held := links[0]; links[0] =
  links[1]; links[1] = held;`, moves them, as the same swap in one statement does, so using each
  after the call is no longer `L0641` ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- What a body reads of a parameter's own fields, and not through a carrier it holds, is only what the
  argument holds there. `owned.out^ = owned.items` with `owned` a record took `items` to be in every
  region the argument's carriers lead to, and storing it was `L0536` when one of them was local
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
- A store to one place replaces what a call may have left there, through a pointer to a record of one
  carrier, a pointer to a carrier, or at one element of a view parameter, so a later use of what the
  call was given is no longer `L0641`.
- A call that leaves only a read-only copy of a carrier suspends no read of that carrier, as the same
  store written in place does not, so this read is no longer `L0641`.
- A reordering through a `foreach` binding's `&mut` moves the element's carriers. Over a view parameter
  it was rejected outright, and over an array a copy out of one field conflicted with the other, both
  `L0641`.
- The compiler no longer hangs on a store through a carrier held in the storage it reads from, as
  `owned^.out^ = owned^.items`.
- A store through one carrier of a record passed by value, behind a pointer, or `inout` lands only
  where the argument's carrier at that field leads, so a reset of what was stored no longer reports
  `L0537` for the sibling's target
  ([Minimum provenance precision](docs/design.md#minimum-provenance-precision)).
- An index that runs nothing of the program only reads, however it is computed: `less(xs[i - 1], xs[i])`
  over a `[]mut T` of move-only elements, with an arithmetic, converted, indexed, or `len()` index, is
  no longer `L0641`.
- An element read through a mutable carrier reborrows it read-only also where its index calls a
  procedure or a user-defined operator, as in `less(xs[pick(0)], xs[1])` over a `[]mut T` of move-only
  elements, which was `L0641`: the read took a mutable reborrow of the whole carrier. The index may
  read through the carrier, as in `xs[last(xs)]`, and one that writes through it is still `L0641`
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- A body's analysis no longer grows with blocks times slots times loans: a block keeps what changed
  in pages it shares with its neighbors, and each row of loans once. So 2000 branches that each borrow,
  which took a minute and ran out of memory at three times that, take under a second, and a chain of
  4000 reborrows went from 28 s to under a second.
- A protocol `next` that hands back its element runs no copy of it, so a `foreach` over one, or its
  `copied()`, no longer counts the element's `hook(copy)` reads ([Global write effects](docs/design.md#global-write-effects)).
- A load through a pointer to a field leaves the other fields alone
  ([Places and overlap](docs/design.md#places-and-overlap)), so `y := &mut h^.d; y^.clear();` no longer
  conflicts with itself, and a store to `r^.a` no longer conflicts with a read through `&mut r^.b`.
- A generic instance's name stops at the same limit as any other
  ([Printed forms](docs/standard-library.md#printed-forms)), where one deep enough printed tens of KB.
- `L0740` asks a generic parameter's type with the arguments before it bound, so a private type passed
  to `$V: identity_type(T)` where `T` is `type` is reported
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- A conversion uses no allocator, so tasks that each call `receive` on a `core:thread` channel no longer
  report `L0732` ([Allocators and tasks](docs/design.md#allocators-and-tasks)).
- An `impl` subject may compute with an operator a later block declares, which was `L0318` then `L0406`
  ([Operator lookup and overload resolution](docs/design.md#operator-lookup-and-overload-resolution)).
- A pointer a call read out of a parameter reaches only the field the call read, and each field of a
  returned record only what that field was given, where both reached the siblings' targets too. So a
  reset that spares the other field no longer reports `L0537`
  ([Procedure result contracts](docs/design.md#procedure-result-contracts)).
- `delegate` no longer depends on which signature comes first when a signature's constant needs an
  operator, which was `L0420` naming an operator that was declared
  ([Delegating operators](docs/design.md#delegating-operators)). A constant may also call a procedure
  group declared after it, which was the "compiler defect" `L0350`
  ([Explicit procedure overloading](docs/design.md#explicit-procedure-overloading)).
- `L0740` reads a generic type's value argument as a value and a group's members in the group's own
  block, so `Vec(size_of(Priv))` no longer warns and a private type in `Box(int)`'s group member is
  reported whatever another block of `Box` declares
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- A program can export any name outside the reserved prefix, as the names the compiler generates all
  step aside for it ([`@(export)`](docs/design.md#export)), where some of them failed in clang with
  `L0403`.
- A misplaced token is one report: the parser no longer takes an `impl` block for a procedure's body,
  so `impl proc() { }` is the block on a procedure type [the grammar](docs/grammar.md#source-files)
  says it is, and a `return` value it could not read is not reported again.
- A type's name stops at `...` past about 4 KB ([Printed forms](docs/standard-library.md#printed-forms)),
  so a chain of aliases each naming the last twice compiles and prints at any depth, where a value of
  one forty deep never finished.
- A generic union whose `@(zero=)` payload has no zero is `L0423` when an instance's body names it,
  which went unreported ([Zero values and `@(zero=)`](docs/design.md#zero-values-and-zero)). A public type
  with a private `format` prints by the generated form, which only reads, so printing one twice no
  longer reports `L0641`.
- What a procedure draws from a provider it reaches through a parameter is in the argument's region
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)),
  where it was in an unknown one, so another region ending no longer counts against it, and declaring
  an arena beside the result compiles.
- `impl R(int, 0)` over `R :: struct($T: type, $V: T)` compiles, where a constant argument whose type
  an earlier argument decides was the "compiler defect" `L0350`
  ([Generics](docs/design.md#generics)). So does a distinct slice or pointer printed twice, when the
  compiler generates its `format`.
- An array type whose length names a constant that failed reports only that constant, not also
  `L0350`.
- `L0537` names the local whose cleanup ends a region, rather than calling its declaration a reset,
  and says "may" where the region limit is why
  ([Minimum provenance precision](docs/design.md#minimum-provenance-precision)).
- `L0412` asks for `value.clone()` or `value.try_clone()`, which exist, rather than `clone(value)`.
- A `delegate` no longer fails with `L0420` when the operator it forwards is declared later in the
  package, when the underlying type's own `delegate` is, or when a constant a signature needs uses
  the operator ahead of the block ([Delegating operators](docs/design.md#delegating-operators)).
- A local declared in a deferred block is dropped when a panic is the only exit that runs the block
  ([What the unwind runs, and what it does not](docs/design.md#what-the-unwind-runs-and-what-it-does-not));
  with no normal exit it leaked and its `hook(drop)` never ran.
- A `switch` takes one view of its subject rather than one per case. A case binding nothing takes
  none, so an enum `switch` of 6000 `return` cases compiles in under a second where it crashed the
  compiler, and a union `switch` binding a payload in each of 3000 cases takes under a second rather
  than more than a minute.
- A body too large to analyze stops with `error: out of memory` rather than an internal index error.
- A chain of procedure or map aliases that each name the previous one more than once compiles in time
  linear in its depth; every question about what a type holds took time exponential in it, at 5 to 6
  s for 20 aliases and without end for 48.
- A map named as a generic record's argument is checked where it is named, whether or not a field
  holds it ([Maps](docs/design.md#maps)). `Shared(map[f64]int)` reported `L0586` inside
  `base/runtime/shared.loke`, with an `L0308` there as well; now it reports `L0586` at the argument.
- `L0740` reads what a `where` clause holds as values: a literal's index, as `IDX` in
  `[2]int{IDX = 1}`, and a parameter's default in a procedure type
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- `-api` and `-doc` show a private type a generic procedure's result names when a plain parameter has
  the same name, as in `proc(T: int, v: $U) -> T`. A plain parameter's name is in no type's scope, but
  the listing took it for that parameter and left the declaration out.
- A `switch` case binding that spells a literal, as in `case .a(true):`, no longer binds the name after
  its `L0700` ([Predeclared names](docs/design.md#predeclared-names)). `true` in the case body stays the
  literal, where it read the payload and reported a false mismatch.
- A pointer from a user `operator([])` is treated as the call's result it is, and no longer as pointing
  wherever the receiver's carriers do. A store through one, where the operator returned another
  argument, was blamed on the receiver's target, so a reset with that target live was rejected (L0537).
- A bad `-define` no longer hides a bad `-collection`: both are reported in one run.
- A field's name used as a key of a record literal no longer counts as a mention of what that name
  declares. `Vec :: [size_of(Cfg{Vec = 2})]$T` was rejected as defined in terms of itself (L0745), and an
  interface `slot` with such a key named after its subject as not dyn-compatible (L0463).
- A constant `/` or `%` no longer folds to a wrong value when the divisor passes about 10,000 bits
  and the dividend is half as long again, as in `((1 << 40000) + 1) / ((1 << 13000) + 7)`.
- Compile-time evaluation no longer stays charged, against its memory limit, for what a float-to-integer
  conversion or a float literal's rounding built along the way, or for a second copy of a typed
  integer result already in range.
- A foreign global whose type does not resolve, such as `foreign lib { x: Nope; }` or a generic
  `x: G;`, reports it as `L0306` or `L0431` at the type. It stopped the build with an internal `L0405`
  naming `<invalid>` and no location.
- A foreign binding of an exported procedure that returns a record or a pointer no longer gets a false
  `L0600`: `@(link_name="z") f :: proc(a: i32) -> P ---;` and `@(export, link_name="z") g :: proc "c"
  (a: i32) -> P {...}` are one type ([`@(export)`](docs/design.md#export)).
- A bad `@(default_calling_convention)` is reported once, at the attribute, not at each procedure that
  inherits it.
- A foreign member that is neither a `---` procedure nor a variable, such as `X :: 1;` or a record, has
  an `L0625` that says what a foreign block declares, not that a global has no initializer. A broken
  `x := ---;` reports only the parser's `L0235`.
- The language server resolves a name in three more places: an operand of an assignment through
  `operator([]=)`, such as `val` in `box[key] += val`; a member of a group under `operator`, as in
  `operator(<) proc { reversed }`; and an `else when` condition in a procedure. Hover and definition
  found nothing there, references left the use out, and rename refused.
- `box(nil)`, `try_box(nil)`, `unsafe.new(nil)` and `unsafe.try_new(nil)` are `L0310`, as `x := nil` is,
  and `b: Box(^int) = box(nil)` says `nil` is not a value of `^int`. Each crashed the compiler with no
  diagnostic.
- An untyped payload takes the payload type the context expects, as an initialization does
  ([Owned values](docs/design.md#owned-values)): `b: Box(u8) = box(1)`, `Box(f32) = box(1.5)` and
  `Box(string_view) = box("abc")` compile. They were `L0310`.
- `try_box`, `unsafe.new` and `unsafe.try_new` take an expected payload type from an expected
  `Result(Box(T), Allocator_Error)`, `[^]T` or `Result([^]T, Allocator_Error)`, as `box` does from
  `Box(T)`. `r: Result(Box(N), Allocator_Error) = try_box({1, 2})` was `L0376`.
- A diagnostic on `unsafe.new` or `unsafe.try_new` names the call rather than a box: `` `new` takes a
  runtime value `` and "this unsafe allocation cannot copy it".
- [`@(export)`](docs/design.md#export) on a procedure in a file-scope `impl` block now emits the symbol
  under its own name or `@(link_name)`. It was emitted internally, so a C host failed at link.
- `string.from_utf8`, `string_view.from_utf8`, `cstring_view.from_bytes` and `string.from_runes` take
  a fixed or dynamic array of their element type, as a read-only `[]T` parameter does
  ([Implicit type conversions](docs/design.md#implicit-type-conversions)). `string.from_utf8(bytes)` over a
  `[3]u8` was `L0561`.
- `unsafe.string_view(pointer, length)` with a length wider than 64 bits that does not fit panics
  ([string type conversions](docs/design.md#string-type-conversions)). It truncated, so an `i128` of `-2^64`
  gave an empty view.
- `unsafe.string_view(pointer, 1.5)` reports the length once, where it reported `L0353` and `L0569`.
- An operator overload taking a vector is now found where no built-in lane-wise operation exists
  ([Operator lookup and overload resolution](docs/design.md#operator-lookup-and-overload-resolution)):
  `m * v`, `v + m`, `a + b` on two vector types, and `%` on float lanes were `L0686` with a matching
  overload, though `v += m` found it.
- `y: Simd(f32, $M)` where `$M` is not bound is now `L0437` naming `$M`, and an invalid `Simd(...)`
  inside `Box(...)` or a composite literal no longer also says ``unknown type `Simd` ``.
- `v <<= -1` on an unsigned vector reports `L0352` once, as `v << -1` does, and not `L0356` as well.
- A negative `Simd` lane count now says that it is negative, and a zero one that a lane count is a
  power of two from 1.
- A static `foreach` takes any compile-time slice, as
  [Static `foreach` expansion](docs/design.md#static-foreach-expansion) says: `K :: ARR[:]`,
  `K :: []int{1, 2}` and a `[]int{1, 2}` literal were `L0454` unless written `ARR[:]` in the header.
- A note in a static expansion shows every element
  ([Static `foreach` expansion](docs/design.md#static-foreach-expansion)). `fields_of(T).indexed()` and a
  record said `<value>`, an enum member its number, and a rune its code point; they now say `name`,
  `Point{1, "p"}`, `Red` and `'a'`. A string is quoted, and a rune in a generic instance's name
  prints as one.
- `open(..a).handle(..b)` compiles ([Union argument expansion](docs/design.md#union-argument-expansion)):
  a spread in the callee's receiver reported `L0305` for `dispatch$payload`, a name the program
  never wrote.
- A diagnostic in binding an expanded case's copy names its variant, as one in its body does
  ([Per-variant switch cases](docs/design.md#per-variant-switch-cases)).
- A generic type's `format` whose `where` bound fails leaves that instance the generated form
  ([Printed forms](docs/standard-library.md#printed-forms)). `fmt.println(G(int){1})` was `L0444` when
  `format` required `T == string`.
- A report (`assert`, `panic`) counts only a `format` its printed form calls
  ([Global write effects](docs/design.md#global-write-effects)). A `distinct` type's wrapped `format`, a
  private field's, and a `dyn` view with no `format` slot were a false `L0512` when that `format`
  wrote what the report held.
- A `distinct` type that declares neither `==` nor `hash`, over a type that declares both, can be a
  map key, satisfies `interfaces.Hashable`, and has that `hash` as a member
  ([Maps](docs/design.md#maps)). `map[D]int` was `L0586`, though `D` already compared by that `==` and a
  record holding a `D` keyed a map by that pair.
- The same error reported several times from one position, as each instance of a generic procedure
  does, now prints once with each instance as a note, also when another error at that position fell
  between the repeats. Errors at one position now print narrowest first.
- A diagnostic's caret line counts characters, so a mark after or across non-ASCII text in a string
  or comment stands under what it marks.
- A member whose `where` bound fails is out of the instantiation on more paths
  ([where clauses](docs/design.md#where-clauses)). A conversion hook no longer stops the compiler with
  `L0405` or joins an `L0391` ambiguity; a procedure group on a generic extension can name one where
  it was `L0395`; `x.f()` on an extension's explains why with the note an inherent block's has; and
  a method or interface slot supplied by two crossed generic blocks no longer counts it.
- A conversion hook of a name two crossed generic blocks both supply is found
  ([Conversion hooks](docs/design.md#conversion-hooks)). `G(int, int)(3)` was `L0373`.
- A body-local `format` or `hash` after a use that generated one now says so: `L0409` reads "already
  has a generated member", with a note to write the block before that use.
- `L0740` reads more of what a public declaration writes
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)). It now
  warns about a private name that a block's `$` name had hidden from every later declaration; a
  procedure constant's written type; the application of a parametric alias in a generic `impl`; a
  field written after `_`, as in `_, a: Fill`; a private type nested deeper than eight levels in a
  constant's type; and a private group member in a block whose package declares the same name
  publicly. It reports `impl ^Name`'s members under `Name` and no longer warns about them when
  `Name` is a private type, and names any other subject as written, as `[]Point.spread`.
- `L0740` no longer warns about a type named in an array length, as `[size_of(Hidden)]int`, or `_`
  padding as a field, and a selection such as `Box(int).Inner` now reads `impl Box(int)`'s member
  when `impl Box(string)` declares one of the same name.
- `-api` now shows a struct field written after `_`, as in `_, a: int`.
- A `typeid` no longer depends on the order types were declared or requested in when two types differ
  only in a procedure type's `@(escape=...)` or `@(cross_thread)`, in the package a `Range(T)` or
  iterator's `T` comes from, in which procedure or expansion declares a local generic or a local type,
  in where an in-place `distinct` is written, in a `typeid_of` inside a value argument, or in which
  package an iteration adapter was made for.
- `typeid_of(Nope)`, `fields_of(Nope)`, `enum_values_of(Nope)` and `variants_of(Nope)` report an
  unknown name once, not again as `L0451` "needs a type", and `type_of([]Nope)` reports it once.
- A file-scope `when` condition now waits for what it reaches, not only for the names it writes
  ([when statement](docs/design.md#when-statement)). `N :: size_of(Handle); when (N == 8)` with `Handle`
  from another `when` compiles, where it was `L0315`, and a record's field type, a procedure's
  signature or body, and a procedure literal in the condition behave the same.
- `-api` and `-doc` show an `impl` block written through a private alias of a public type, whose
  members importers can call, with the alias marked private
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- `-api` no longer fails with `L0405`, and `-doc` no longer prints a cut head, for a struct whose
  `where` clause holds a brace.
- An interface file writes the import that only an attribute's value qualifies a name with, and no
  import for a member spelled like one, as `Wrapper{}.sub.n`. It shows a private constant that an
  array literal's key names, and a field's attributes without `public` or `private` wherever they
  are written ([Interface files](docs/compiler-guide.md#interface-files)).
- `L0260` no longer warns about a doc comment on a field or variant of a type written under a
  pointer, array, slice, map, procedure signature or type application
  ([Doc comments](docs/design.md#doc-comments)).
- The editor's documentation command shows a package's interface for a file of that directory the
  check did not load, rather than the root package's.
- `-check-layout` no longer overwrites and deletes the `-o` output: its probe is a temporary named
  `<name>.layout.exe`. A bare output name, which every build without `-o` has, no longer fails it
  with `L0405`, and `-g` no longer writes a PDB for the probe.
- `-check-layout` also compares `string`, `string_view`, `cstring_view`, `[^]T`, `typeid`, `Simd` and
  `dyn` values with LLVM's layout, as it says it does for every type.
- `lokec x.loke -g -emit-ll` no longer leaves `x.natvis` behind, and `-g` links an output whose path
  holds a comma, which failed with `L0403`.
- `foreign import k "system:kernel32.LIB"` links `kernel32`: the `.lib` and `.a` suffixes are
  recognized in any case, and `-lkernel32.LIB` failed the link.
- The cached runtime objects now follow the value of `INCLUDE` and the upgrade of a clang found on
  `PATH`, either of which reused the old objects. A link that loses the race to install a set no
  longer waits two seconds, and neither does one that finds a damaged set in place.
- `spawn read(make().items);`, `spawn show(make_list()[0]);` and `spawn make().part.read();` no
  longer give the task storage the parent drops as the statement ends: the task gets its own copy
  of the field or element ([Spawn statements](docs/design.md#spawn-statements)). It could read freed
  memory, an empty string, or a value after its `hook(drop)` ran.
- A widened place as a `spawn` argument, as in `foreach (i in 0..<n) { spawn show(items[i]); }` with
  a smaller union's elements, now reaches its own task. Every task read the one temporary the
  widening shared, so all saw the loop's last element.
- A warning from a `parallel` block's executor expression no longer gets the note about the
  executor's type.
- A `spawn` under a replaced `core:thread` with no `Task_Scope.start`, or that does not load
  `core:unsafe`, is now `L0727` where it was an internal backend error `L0405`.
- A map's `clear`, and a sequence's `clear` and `resize`, no longer count as using an unknown
  allocator region for a `hook(drop)` of what they discard. Two tasks each clearing a map of their
  own were `L0732` ([Allocators and tasks](docs/design.md#allocators-and-tasks)).
- A union aligned past 16 bytes, such as one holding a `Simd(f32, 8)`, now has the layout the
  checker reports. LLVM aligned its storage to 16, so `size_of` and `align_of` disagreed with the
  code, and copying an array of records holding one overran its storage and crashed.
- A constant of an all-payloadless union with a written alignment above its tag's, such as
  `@(align=8) U :: union { a:, b: }`, now compiles; clang rejected the initializer.
- A foreign binding of any name the runtime or the generated module declares or defines, such as
  `loke_rt_v1_frame_pop`, now refers to that one; only a few such names did, and the others
  failed with `L0403`, clang's "invalid redefinition of function".
- An owned `foreach` leaf can be moved beside lent and `&mut` ones, as
  [Element bindings](docs/design.md#element-bindings) says: `move(i)` of an `indexed()` counter and
  `foreach (&mut a, s in t) { take(move(s)); }` with `s` owned by `next` were `L0690`.
- `reversed()` over a map or text runs the `iter_reverse` the program supplies
  ([Iteration adapters](docs/design.md#iteration-adapters)); it was `L0460`.
- An `&mut` leaf after a `_` padding field of a record `Item` takes that field's mode, not the
  padding's; it was `L0457` ([Destructuring](docs/design.md#destructuring)).
- `foreach (a, b in ints)` reports that `int` is not a record, not that it has 0 fields and needs
  "1 or 0 parts" (`L0459`).
- `delegate` now covers what [Delegating operators](docs/design.md#delegating-operators) says it does:
  `+` on a distinct `string` or `string_view`, which failed in clang with `L0403`; `<<` and `>>`, which
  were `L0420`; the operators of a distinct `Simd`, also `L0420`; an overload with the underlying type
  in any operand position, such as `f64 * V` or `operator(in)`; a generic overload; the built-in
  operation beside a user overload that mentions the type; and an overload's parameter defaults.
- A generic `operator([])`, `operator([]=)` or `operator([:])` declared outside an `impl` block is
  found ([Operator lookup and overload resolution](docs/design.md#operator-lookup-and-overload-resolution)),
  where `a[0]` was `L0362`.
- A user unary `-` or `~` no longer shadows the built-in one on a `Simd` type
  ([Operator lookup and overload resolution](docs/design.md#operator-lookup-and-overload-resolution)), as a
  binary overload already did not.
- A `caller_location()` default on an operator reports the expression that used it, not the
  declaration ([`caller_location()`](docs/design.md#caller_location)).
- `@(deprecated)` and `@(require_results)` take effect on an operator declaration, and a deprecated
  operator warns where an expression uses it as well as where it is called by name.
- An operator taking `self: ^` accepts a pointer operand, as its named call does; `p + v` was `L0310`.
- Comparing a type whose inherent `==` is in a group that is not `@(public)` gets the same message as
  one with a single overload (`L0355`).
- An operator with a `$` parameter is `L0416` where it is declared
  ([Operator declarations](docs/design.md#operator-declarations)). Using one crashed the compiler.
- `foreach` over a temporary whose `iter` takes a plain `self` now drops the temporary when the
  statement ends, as `make_source().iter()` already did; it was never dropped
  ([Temporaries and procedure boundaries](docs/design.md#temporaries-and-procedure-boundaries)).
- `foreach` over a string, map, dynamic array or fixed array in a packed struct now reads it
  with `align 1`; it claimed natural alignment, which is undefined behavior in the generated code
  ([`@(packed)`](docs/design.md#packed)).
- A `^mut T` works as a `map[^T]V` key. `p in m`, `m[p]`, `m[p] = v` and `map[^T]V{ p = v }` compiled
  it as a `string_view` and failed in clang with `L0403`.
- A map literal keeps one set of slots for all its entries, so a 300-entry `map[int]L` with a 5 KB `L`,
  or a 30000-entry `map[string]string`, no longer overflows the stack at `-opt=none`.
- A deferred assignment on a panic's unwind now drops the value it replaces where that value is
  live, reads whether it is, and leaves the new value to be dropped
  ([Assignment statements](docs/design.md#assignment-statements)). The old value could leak, a hook
  could run on a value already dropped, and the replacement could leak.
- `-copy-cost` no longer warns of a copy of a move-only type, beside the error that it cannot be
  copied, or by size of a `string` or `Shared(T)`, whose copy only retains
  ([Copy-cost diagnostics](docs/compiler-guide.md#copy-cost-diagnostics)).
- A procedure type's printed form names `..` and `@(by_ptr)`, so assigning a C-variadic or
  by-pointer foreign procedure to a plain type no longer reports two identical types (`L0310`).
- `type_info_of(typeid_of([^]T)).bits` is the pointer width whichever use interned `[^]T`
  first; it was 0 when the type was first written out.
- An application whose composition has arguments that do not resolve is false, as
  [Interface bodies](docs/design.md#interface-bodies) says: `Inner(T, T.N)` in `Outer(T)` made
  `static_assert(!Outer(int))` an `L0408`, and `Callable(C, proc(n: C.Arg) -> int)` an `L0306`.
- An interface that composes itself is false however it does so. Looking up an associated constant
  or a slot through one overflowed the compiler's stack, and `Bad(T) || Bad(T)`, or a composition
  repeated at each level, ran for hours.
- A bare bound grants what its composition requires when the interface names what it composes by a
  name only it can see, when a composed `Callable` has another subject, as in
  `Callable(T.Fn, sig)`, and when that `Callable`'s signature names an associated constant.
- An export whose link name starts with `loke.` stays external, and a procedure or global the
  compiler would give that same name takes another, so `@(export, link_name = "loke.host_api")`
  links and `"loke.p.helper"` beside `helper :: proc()` compiles
  ([`@(export)`](docs/design.md#export)).
- Exporting `wmain` from an executable or a test build is now `L0635` rather than clang's
  redefinition error, and a foreign binding of `wmain` there refers to the entry
  ([`@(export)`](docs/design.md#export)).
- A debugger shows an instance's argument as written, `wrap.[]int` rather than `wrap.$5b$5dint`.
- `if (case 1 = x) y;` and its `for` form report the missing `{` (`L0213`) rather than ending the
  compiler with no diagnostic.
- A variable declaration in a control-flow header takes attributes, as
  [grammar.md](docs/grammar.md#statements) has it: `if (@(tag) y := 1; y > 0) { }` was a cascade of errors.
- One malformed construct is one diagnostic in `for ()`, `return );`, `S :: struct(1) { }`,
  `x := (1 2);`, `move(1 2)` and `if (x := 1) { }`. A header's declaration that fails stops at the
  header's `)`, so `for (x: ) { a(); } b();` keeps its body and what follows it, and deeply nested
  blocks report the depth limit alone rather than hundreds of stray `}`.
- A foreign import's path is decoded as an import's is, so `"sys\x74em:kernel32.lib"` names a system
  library rather than a file with a backslash in its name.
- An array length holding composite-literal arguments, `[g([g([1]int{})]int{})]int{}`, parses once
  per level; each level used to double the time, so 22 of them in 250 bytes took 18 seconds.
- A procedure literal inside a result type's array length or generic arguments has its body:
  `f :: proc() -> [g(proc() -> int { return 2; })]int { ... }` was `L0253`.
- A procedure body or group where only a type is grammatical, as in `x: proc { a };` and
  `struct { a: proc() { } }`, is `L0210`, not `L0350` calling it a compiler defect.
- A record type field's `=`, `inout`, `move` and `..` errors no longer advise declaring a `struct`,
  whose fields have none of them either.
- A store's receiver is a place, so `m["a"][1] = 5` and `o[0][1] = 5` with an `inout` `operator([])`
  compile when the element has an `operator([]=)`, as their `+=` forms did
  ([Indexing and slicing](docs/design.md#indexing-and-slicing)).
- A receiver is checked once per check of its call. A procedure literal or a `dyn proc` argument in
  a receiver no longer fails in clang, in `h[f(proc() -> int {...})][0] = 5` and its `+=` and multiple
  assignment forms, and in `f(proc() -> int {...}).unbox()`, `.copy()` and `mk(g).foo()`. A chain of
  calls to methods named like a text operation no longer doubles its checking time per link.
- `s.byte_len()` finds a file-scope `s` declared after the procedure that calls it, as `s.len()` did.
- A default sees a `self` written in its own group: `proc(self, x: int = self.n)` and
  `proc(self, x := self.n)` ([Default values](docs/design.md#default-values)).
- `b[0] += n` through `operator([]=)` reads a scalar variable `n` before `operator([])` runs
  ([Evaluation order](docs/design.md#evaluation-order)).
- A constant keeps its destination's type in a multiple assignment with a setter however it is
  spelled, so `small[0], x = math.PI, 2` and `Small.N` compile. A setter's value and indices take
  their parameter's type as context, so `paint[0] = .Blue` compiles.
- `g[0], y = record` works when `g` has only an `operator([]=)`
  ([Destructuring](docs/design.md#destructuring)).
- A file-scope `source_location()` reports no procedure, whichever body reaches it first.
- `@(escape=...)` on a procedure type's parameter in a generic record is exempt in a binding with no
  borrow, as it is on a method's: `Foo(int)` for `cb: proc(@(escape=none) x: T)` no longer reports
  `L0648`.
- `defer r := must();` reports a required result it never reads (`L0698`).
- A repeated constant `case` of a struct type is `L0367`.
- These report what is wrong rather than `L0350` "compiler defect" or a backend error: a type
  containing itself declared in a body (`L0364`), `[?]T` outside a composite literal (`L0384`), an
  unbound `[$N]T` (`L0437`), and `x: fmt.Nope(int)` (`L0306`). A failed component of an anonymous
  record reports once.
- One mistake reports once: `@(align=n)` with a variable `n` is `L0341` alone, and `a, b := bad_name`
  is `L0315` alone. A compound assignment whose operator does not apply is `L0318` whatever the right
  side is, where a mismatched one was `L0310`.
- A declared `Simd`, unsuitable as a type, is `L0306` rather than a request for the predeclared
  constructor's arguments, and `$n := 5` says that a `$` parameter writes its type.
- `p^.items[mut :]` passed where a `[]T` is wanted now suspends nothing through the carrier, as
  on a local and as `&mut p^.items` does; it was a false `L0641`
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)). A conflict on such a slice is
  also reported once, naming the carrier.
- An `f16` prints its own shortest spelling, as `f32` and `f64` do: `f16(0.1)` prints `0.1`
  rather than `0.099975586` ([Printed forms](docs/standard-library.md#printed-forms)).
- An enum value no member names, reached through `unsafe.transmute`, prints as its number at the
  enum's own width and signedness: an `enum u64` holding all ones prints `18446744073709551615`
  rather than `-1`, and an `enum i128` no longer prints only its low word
  ([Printed forms](docs/standard-library.md#printed-forms)).
- Compile-time evaluation matches a run in more places
  ([Compile-time procedure evaluation](docs/design.md#compile-time-procedure-evaluation)).
  `xs.append(..view)` added nothing, so a `static_assert` could pass on the wrong length, and
  `xs.append(1, ..view)` was `L0341`. A zero `string_view` compared unequal to `""`. A single name
  over a lent `indexed()` reported a nil pointer at `r.value^`, and a member of a mutable slice expression,
  as in `arr[mut :].indexed()`, and a write through one, as in `arr[mut :][0] = 1`, were
  `L0341`. A local type, or `_: int;`, gave only `L0311`. A non-scalar `assert` argument reported
  `L0341` in place of the assertion, reading a box emptied by `unsafe.take` gave only `L0311`, and
  the seed of `hash` ran after its receiver's `or_return` had left.
- Compile-time evaluation stopped at the memory limit after about 1000 appends, 800 map inserts, or
  800 reads of an 800-element constant table. A growing container no longer copies its contents at
  each insertion, and a read makes only the element it selects, so the step limit now comes first.
- A procedure with many spawn sites keeps a window for each. Past 64 in one body, the last
  site's window never closed, so a write after its join was a false `L0731`
  ([Globals while tasks run](docs/design.md#globals-while-tasks-run)).
- `@(escape=...)` on a parameter whose record names itself now asks whether the record carries
  a borrow once its fields are known, so a record whose carrier field comes after the procedure
  field is no longer a false `L0648` ([`@(escape=<level>)`](docs/design.md#escapelevel)).
- Storing an allocator handle in a field and then storing another over it no longer changes the
  first handle's own region, which was a false `L0538` when the second came from a parameter
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
- `L0731` and `L0641` say "may" and name the limit when an array's merged elements caused them,
  and an allocator parameter past the 64th now names that limit on its `L0538`
  ([Minimum provenance precision](docs/design.md#minimum-provenance-precision)).
- Borrow checking no longer takes minutes on a recursive union with many alternatives, or a
  body with a thousand loans of one place, and a body's memory no longer grows with the square of
  its locals.
- A panic while a record's `hook(drop)` empties an `@(initialized)` field drops what the count still
  names ([Uninitialized capacity](docs/design.md#uninitialized-capacity)). The unwind used the count from
  before the hook, so it dropped the elements the hook had already taken a second time.
- A panic from one element's drop, when an `or_return` leaves a variadic call's operands, leaves the
  other staged elements to the unwind. They used to leak.
- The generated copy of a fixed array of owning elements is one loop. It emitted each element's code
  separately, so copying a `[20000]Value` of owning fields wrote a `.ll` of about 60 MB.
- A union's zero value is its designated variant with a zero payload at compile time too
  ([Zero values and `@(zero=)`](docs/design.md#zero-values-and-zero)). `R{} == R{m = .none}` folded to
  `false`, `Option(int){} == .none` failed with `L0341` in compile-time code, `case .a(p)` on a zero
  `U` bound a `p` with no value, a compile-time `.hash` of one differed from the run-time hash, and a
  zero union whose payload has a `hook(drop)` or `hook(copy)` escaped the `L0341` every other such
  value gets.
- A constant `==` or `!=` on records with an `@(initialized)` count outside `0 ..= N` is `L0343`, as
  [Uninitialized capacity](docs/design.md#uninitialized-capacity) has equality panic, whichever operand
  holds that count. It folded to unequal, and an evaluated comparison looked only at the smaller count.
- A valid map named only inside a `Box`, as in `x: Option(Box(map[u16]int)) = .none;`, compiles. It
  used to fail with internal `L0405`, "a map key operation was not resolved during checking".
- `pointer[0:length]` on a C pointer panics for a negative `length`, as
  [string type conversions](docs/design.md#string-type-conversions) says. The slice used to come out with
  that length, so its later bounds checks passed and an index read out of bounds.
- `unsafe.raw_data` of a temporary `[dynamic]T` drops the array when the full expression ends, as the
  same call on a `string` does, rather than leaking it and never running its elements' `hook(drop)`.
- A global larger than 4096 bytes passed by pointer, as `g.peek()` with `self: ^` or `set(inout g)`,
  compiles. It used to fail in clang with `L0403`.
- A variadic pack with a spread among other operands, as `sum(1, ..big[:])`, panics with
  "variadic argument pack is too large" past 256 KiB
  ([Variadic parameters](docs/design.md#variadic-parameters)). It used to overflow the stack and lose
  buffered output.
- A default argument can select from a parameter to its left, as `x: int = a.n`, whichever way that
  parameter passes. It used to fail in clang with `L0403`, or read the enclosing call's `a` in a
  recursive procedure.
- `math.count_ones(nil)`, the other bit counts and values, `math.rotate_left(nil, 1)`,
  `math.wrap(T, nil)`, and `unsafe.transmute(T, nil)` report `L0310`. They used to crash the compiler
  with no diagnostic.
- `try_make([dynamic]u8, allocator=my_allocator)`, as [Owners and drop](docs/design.md#owners-and-drop)
  writes it, compiles: `make` and `try_make` take their allocator by name, and no other argument.
- `source_location(greet).procedure` is `greet`, and a variable's is the procedure declaring it,
  empty for a global. It used to be the procedure asking, beside the line of another declaration.
- A broken destination type in `unsafe.transmute` or `math.wrap`, and a `make` length that does not
  convert to `int`, report once rather than twice.
- A compile-time `unsafe.transmute` counts what it builds against the evaluator's memory limit, and
  builds one integer per scalar rather than several per byte: a compile-time loop over a 4 KB array
  peaks at 26 MB rather than 109 MB.
- Arithmetic over a runtime choice of constants takes the type its context gives
  ([Conditional expression](docs/design.md#conditional-expression)):
  `y: u8 = (1 if c() else 2) + 1`, with `*`, unary `-` and `~`, or at a `u8` argument, reached clang
  and failed `L0403`. `("a" if c() else "b") + "c"` is a `string`, and comparing such a string works;
  both failed in clang too. A left shift gives its unfixed operand the type expected, even with a
  runtime choice, or a rune: `r: rune = 1 << n` was `L0310`. A runtime choice as a shift count is an
  `int`, where `a << (1 if c() else 2)` was `L0356`.
- A comparison accepts operands either of which is assignable to the other, as
  [Comparison operators](docs/design.md#comparison-operators) says: `p == r` with a `^int` and a `rawptr`,
  and a labelled record against the unlabelled one with its field types, were `L0354`.
- `pp[i]`, with `pp` a pointer to a C pointer, indexes through the C pointer. It reached clang and
  failed `L0403` ([C pointers](docs/design.md#c-pointers)).
- `a[mut lo:hi]` slices any mutable array place ([Slices](docs/design.md#slices)): an element of a C
  pointer, a map element, or an `inout` `operator([])` result was `L0359` or `L0477`.
- A field a box's payload promotes beats the box's own member, as a declared one does:
  `box(Outer{...}).clone` with a `using` field holding `clone` was `L0408`
  ([Owned values](docs/design.md#owned-values)). `b(args)` finds `call` through a box and then a pointer,
  as `b.call(args)` does, where `Box(^T)` was `L0320`
  ([Calling a value](docs/design.md#calling-a-value)).
- An array literal is checked by what it lists, not its length
  ([Fixed arrays](docs/design.md#fixed-arrays)): `x := [1 << 33]u8{1}` crashed the compiler, and
  `a: [2000000]u8 = {1500000 = 1}` was `L0361`, though only a `[?]T` has its length set by its keys.
- `D([dynamic]int{})` and `M(map[int]int{})` convert an empty container literal to a distinct type,
  which was `L0373` ([Distinct types](docs/design.md#distinct-types)).
- A condition that cannot be `bool`, as in `1 if 5 else 2`, is reported once rather than twice.
- A distinct type over a union stores its variants as the union does. Its tag used to overwrite the
  payload, so `D.a(9)` read back as `.a(0)` and a reference payload was corrupted. `==` on such a
  type now compiles rather than failing in clang, and a constant comparison tells two variants with
  equal payloads apart. A `switch` over one takes variant cases and must cover them
  ([Distinct types](docs/design.md#distinct-types)).
- A union variant that is itself rejected no longer adds an `L0423` about the union's `@(zero=)` or
  `@(failure=)`, which were judged against the variants left over.
- The `L0425` for a bare payload variant advises `.name(value)`, with its dot, and the one for a
  call to a payloadless variant no longer offers a bare name.
- `([dynamic]T).sort(inout values)` and a sort taken as a procedure value, `f := ([dynamic]T).sort`,
  now sort. Both compiled to an empty body and left the values alone, and neither got `L0651` for
  an element with no `<`.
- `T(v)` of an implicit view or splat is now that conversion written out. `string_view(s)`,
  `([]int)(list)`, `([]int)(array)`, and `Simd(f32, 4)(x)` failed in clang with `L0403`, and
  `(^T)(owner)` of a box read freed memory; they now borrow as the implicit forms do, including a
  temporary a local borrows ([Type conversion](docs/design.md#type-conversion)).
- `([4]int).len(a)` is now constant, as `a.len()` is.
- A `value: T` parameter of a container operation is now a copy site: `m.find(big)` and a map key in
  `m.try_insert(big, 1)` warn `L0507` as `f(big)` does.
- An argument that already failed no longer also reports `L0501` for a `move` parameter.
- A `@(c_vararg)` procedure in a procedure group now takes its variadic arguments, where a call
  through the group said the procedure took too many
  ([`@(c_vararg)`](docs/design.md#c_vararg)).
- A `switch` case stops testing its values at the first match, as the compile-time evaluator did
  ([switch statement](docs/design.md#switch-statement)): `case f(1), f(2):` no longer calls `f(2)` when
  `f(1)` matched.
- `break` and `continue` no longer drop a temporary or a loop's initial declaration twice.
- `return inout x` no longer zeroes the place it hands back.
- A destructuring assignment widens a field to a wider union destination, instead of storing it with
  the wrong tag.
- A temporary in an `else if` initial statement, a `switch` case value or a union argument expansion
  arm is no longer dropped on the paths that did not make it.
- A `switch` drops a subject or case value it produced, such as a call's result.
- Values above 4096 bytes: destructuring one, `errdefer` over a `Result` holding one, comparing or
  switching on a constant one, a large constant holding a pointer, and an iterator record holding
  one no longer segfault or fail in clang (`L0403`).
- A panic now drops a local that every normal exit moves out, under the `unwind` strategy
  ([What the unwind runs, and what it does not](docs/design.md#what-the-unwind-runs-and-what-it-does-not)).
  It was skipped unless some exit left it live.
- A last-use copy stays a clone when a deferred statement that only a panic runs reads the source
  ([Last-use transfer](docs/design.md#last-use-transfer)). It read the emptied source.
- `L0698` no longer reports a required result in code nothing reaches, as after an `if` whose
  branches both return.
- Under `-g`, a parameter whose size is not 1, 2, 4, or 8 bytes shows its value in a debugger, not
  a wrong pointer to it, and same-named types, from two packages or two procedures, each show their
  own layout. A later such type is named `Name$<n>` in the debugger.
- An unresolved type in a foreign signature no longer adds an `L0619` about `<invalid>`, or about a
  zero-sized record, to its `L0306`.
- Checking a record that holds a foreign procedure type taking that record no longer nearly doubles in
  time with each level of records it shares: 24 levels took 7.5 seconds, and now take under a tenth of one.
- The compiler no longer waits a timer tick of about 15 ms on each child it launches.
- An owner built from a provider inside a `Shared` payload is now checked: one built from
  `held.get().allocator()` that outlives `held` is now `L0537`, and returning it is `L0592`. Both
  compiled and read a dead region ([Shared ownership](docs/design.md#shared-ownership)). The same goes for
  an owner built through a local pointer to a provider (`p := &arena; ... via p.allocator()`).
- A generated `clone` of a type holding a `hook(copy)` that takes `self: ^` now borrows what it clones,
  as that hook's own type does. Its result could keep a dangling pointer to the original.
- `some_map.try_insert(key, elem)` now ends the regions of a provider it may replace, as `m[key] = elem`
  does. An owner backed by the replaced provider read freed memory.
- `indexed()` over a map, iterated by reference, now says to count with a variable rather than suggesting
  a mutable view a map does not have.
- A package file with no `package` clause no longer draws `L0328` against an empty name beside the
  `L0202` it already reports.
- `spawn total = work();` where `total` is a capture of the enclosing capture literal now reports
  `L0728`. It crashed the compiler.
- In a `@(cpu_dispatch)` copy, a `foreach`'s `iter` and `next`, a `hook(drop)` at a scope's end, and a
  part's own `==` now reach copies for the level too. They ran as written, which gave the same
  results more slowly ([@(cpu_dispatch)](docs/design.md#cpu_dispatchstring)).
- A program may bind `loke_rt_v1_cpu_dispatch`, or export a name spelling `loke.cpu_dispatch.v3.state`,
  beside a dispatched procedure. Either was a redefinition that clang rejected.
- Editor completion no longer offers `move_only` as a keyword.
- Editor completion lists the members of another package's enum or union named as `other.Color.`,
  and of an alias of its enum, which came back empty. It no longer offers a name two `using` fields
  promote, since selecting it is `L0703`.
- A record containing itself through two `using` fields no longer hangs selector checking or
  editor completion. The program still fails with `L0364`.
- Rename now refuses an associated type the compiler looks up by name (`Element`, `Iterator`,
  `Mut_Iterator`, `Item`), and a member named by an interface requirement under any expression form
  or in a result, binding, or slot type. Renaming one broke `foreach` or the interface with no warning.
- An adapter stored over a mutable view that owns something now holds a clone of it, and one over a
  mutable view that cannot be copied borrows it read-only. The source and the view each dropped the
  same value, which freed it twice ([Iteration adapters](docs/design.md#iteration-adapters)).
- A static `foreach` over `copied()` now yields the elements. It yielded zeros.
- `foreach (p, i in source.indexed())` over a `next` lending a record now binds the counter. It read
  the record's parts as the pair's, and then garbage.
- A `next` may lend through a named record, as [Yield modes](docs/design.md#yield-modes) allows. It was `L0456`.
- `Iterator`, `Mut_Iterator`, and `Item` now derive in whatever order a type's members are declared,
  and on a `distinct` name from its own members. A member that is not a receiver of the protocol's
  shape no longer derives one, and `Item :: 5` on a type with no `next` is no longer `L0694`.
- `x := move y;` now reports `L0228`. It crashed the compiler.
- A call of a generic procedure ending with `---` is now `L0630` rather than an internal `L0405`.
- `indexed()`, `copied()`, and `reversed()` over a value, iterator, or element larger than 4096
  bytes now compile, and so does `foreach` over one taken by value. Each failed with `L0403`.
- A `-runtime` directory that exists but cannot be listed now says so in `L0551`, rather than
  calling the directory empty.
- Editor completion now shows the type of `LOKE_OS` and the other `LOKE_*` enum constants before
  any code reads them.
- The note that more than 64 local allocator regions merged now ends, as the other precision
  notes do, with how to avoid the limit.
- An enum's own `==` and `<` are now the ones used, as a struct's are ([Operator lookup and
  overload resolution](docs/design.md#operator-lookup-and-overload-resolution)): `x == y` ignored its
  own `==` at the top level while `[2]E` used it. A generated `hash` no longer stands beside an
  enum's own `==` or `hash`, so `Hashable(E)` agrees with `map[E]int`. Editor completion no longer lists the generated `hash`
  on a built-in type, as it never did on a record; `x.hash(seed)` still compiles.
- `E.A.hash(0)`, or `E.A.m()` with `self: ^`, no longer fails with `L0405`: an enum member is a
  constant, and is materialized as one.
- A layout measured in a discarded overload probe is measured again: `size_of(S)` printed 0 and
  `L0364` was lost when a `where` bound measured `S`. `L0364` also reaches a record field or a
  procedure's parameter type past the maximum, with a location and before the backend.
- `@(zero=)` on unions that reach each other no longer depends on which is declared first: the
  payload is judged once every record has its fields ([Zero values and
  `@(zero=)`](docs/design.md#zero-values-and-zero)).
- `lokec <root directory> -fmt`, and any other run that writes no executable, no longer asks for
  `-o`. `lokec .` at a drive root, and `lokec D:`, ask for `-o` or use the resolved name, instead
  of writing `C:\.exe` or `D:.exe`.
- A `@(test)` may use a local type or capture literal with a file-scope generic, a formatter or
  a `dyn` view, and an ordinary build of the package, or of an importer of it, still compiles. It
  failed with `L0405`. An ordinary build also leaves out those instances and their `static` and
  `thread_local` locals ([Test procedures](docs/design.md#test-procedures)).
- `-migrate` refuses a record written inside another's attributes with `L0752` instead of crashing,
  and no longer joins neighbouring words, as in `union@(zero=a) where`, when it takes attributes out.
  An attribute list's trailing comma stays, and a comment between two attributes is refused.
- Selecting a logging provider without `core:log` reports `L0660` at the selection, once, without a
  second `L0659`.
- `-dump-ast` labels a `for` statement's post statement `(post ...)`, so `for (f();;)` and
  `for (;;f())` no longer print alike.
- An untyped constant whose address is taken gets storage for each type it is used at, as
  [Materialization](docs/design.md#materialization) says. With `X :: 300`, the same `double` global
  served every use, so a method on a `distinct int` read its bits as an integer. `&X` is now a `^T`
  of the pointee the context asks for or the constant's default type, not `^untyped int`, so
  `p: ^int = &X` compiles.
- A slice of a constant array reached through a run-time index, `MIX[i][:]`, uses the constant's
  read-only storage, where it was `L0477`. `&nil` is now `L0357` where it reached the backend.
- `E.values()` and `E.from_int(...)` inside `E`'s own member values, directly or through another
  constant, are `L0324`. They saw no members, so `B = E.values().len()` silently gave 0.
- A box or a box clone refused for memory reports the size asked for even when dropping the payload
  allocates, and a panic while undoing a refused box clone still drops what was staged.
- `core:log`'s `Level` is called `log.Level` in diagnostics, where `Log_Level` named nothing a
  program could write.
- An atomic operation on a pointer now stays a pointer in the generated code, where it went
  through an integer that hid it from LLVM's alias analysis.
- A `loke.project` found by walking up from the input is read once. A dependency that required it
  back read it a second time and repeated its diagnostics.
- The provenance note for a merged path names both depth limits, 4 aggregate projection steps and
  8 through a written alias, as
  [Minimum provenance precision](docs/design.md#minimum-provenance-precision) asks.
- A swap with a temporary now leaves each carrier in one place in a branch, in a loop, and through
  a view parameter, as [Weakening and reborrows](docs/design.md#weakening-and-reborrows) says.
  `if (flip()) { held := links^[0]; links^[0] = links^[1]; links^[1] = held; }` was `L0641` at
  each read after it, and a copy out of a place the swap filled conflicted with the temporary
  even when done before the temporary's next use. A carrier redefined or replaced after a copy
  also ends what was taken from its old value when both came out of one view. Checking is far
  faster on bodies with many such stores: 300 swaps in branches took over a minute and now take
  under a second.
- A report's arguments may name one place whatever it holds, as printing only reads
  ([Built-in procedures](docs/design.md#built-in-procedures)): `assert(false, "m", p^, p^)`,
  `assert(false, "m", s[0], s[1])`, and `assert(false, "m", h.p, h.p)` were `L0641` where
  the value held a mutable carrier.
- A call to `len` or `cap` only reads, as
  [Weakening and reborrows](docs/design.md#weakening-and-reborrows) says. `y: []Pair = s;
  n := s.len(); z := y[0].n;` was `L0641` where `Pair` held a borrow, and so was the length
  of a dynamic array beside a copy out of it, read-only or mutable, or a read-only view of
  it. What the receiver holds must still last for the call.
- A pointer into one element of a view parameter leaves the others free, as naming that
  element does ([Places and overlap](docs/design.md#places-and-overlap)). `p := &mut s[0];
  x := p^.to; y := s[1].to; x^ = 1; y^ = 2;` was `L0641`, and so was the same stored through
  `p`, two such pointers, and what `keep(&mut s[0], other)` may leave, read from `s[1]`.
- Two values removed from a local dynamic array or map can be live together:
  `x := d.remove(0); y := d.remove(0); x^ = 1; y^ = 2;` was `L0641`, though the same through
  a pointer compiled and neither leaves the container anything of what it hands out.
- A conversion of a slice or pointer to plain data to a read-only carrier, as
  `(dyn Shape)(box)` or `(^int)(carrier)`, now only reads a mutable carrier, as an
  implicit one does, so two such views may be live together
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- A carrier loaded out of a place and passed as a `stored` argument no longer conflicts
  with itself in that call. `keep(l, m^.to); x := l^.to; x^ = 2; m^.to^ = 1;` was
  `L0641` at the call, though `x` is done by the last statement
  ([Retaining a borrow](docs/design.md#retaining-a-borrow)).
- A swap of carriers written with a temporary through a pointer or view, `held :=
  links[0]; links[0] = links[1]; links[1] = held;`, no longer conflicts with itself,
  and copies out of elements reordered whole through a view parameter no longer
  conflict ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- A failed interface bound no longer calls a private constant, or a private
  procedure without a receiver, a private method. `L0444` now says the type has no
  such method, as neither could meet the slot if it were public
  ([Interface bodies](docs/design.md#interface-bodies)).
- Comparing or hashing a zero-length array no longer counts its element's `==` or
  `hash`, which never run ([Global write effects](docs/design.md#global-write-effects)).
  `a == b` on `[0]Clears` reported `L0512` under a view of what `Clears`'s `==`
  writes, as did a record or union holding one. What the comparison requires of the
  element's `==` is unchanged.
- A public type's private `format` no longer counts as a call printing may make
  ([Interface bodies](docs/design.md#interface-bodies),
  [Global write effects](docs/design.md#global-write-effects)), as printing uses the
  generated default. `panic("stop", data[0], Hidden{1})` and `fmt.println(Hidden{1})`
  under a view of `data` reported `L0512` when that method wrote `data`, as did any
  print or report of another type once such a method existed.
- A constant generic parameter whose type applies its own alias, generic type, or
  interface again, as `$V: Alias(T, 0)` beside `Alias :: Record($T, $V);`, now reports
  the instantiation limit (`L0436`) instead of overflowing the compiler's stack, and
  a limit first reached in a probe no longer uses up the report.
- Completion lists a pointer's or box's members at `r.size` when `size` is a method
  called through it ([Language server](docs/compiler-architecture.md#language-server)),
  where it offered nothing.
- A `hook(drop)` or `hook(copy)` is no longer silently skipped when something asked
  about its record first
  ([Lifecycle hooks and resource types](docs/design.md#lifecycle-hooks-and-resource-types)).
  This covers `is_copyable(H)` or a value made before a body-local `impl H`, a generic
  record's member bound evaluated before a later member, and a file-scope `when`
  asking before the block is declared. A hook whose own bound asks and fails is left
  out, where it failed in the backend with `L0405`.
- Storing a mutable carrier back through its `foreach (&mut x in xs)` binding,
  `list.head = list.head`, or replacing it with one read from below,
  `list.next = list.next^.next`, no longer reports `L0641`, and neither does a later
  copy out of another element after `xs[0].next = xs[0].next^.next` on a view parameter
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- Reordering carrier fields through a view parameter, as
  `links[0].to, links[1].to = links[1].to, links[0].to;`, no longer reports `L0641`,
  and what a reordering left can be copied again afterwards in a view parameter, a
  pointer's fields, or after a `swap` of a named array
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- A call that copies between elements at variable indices of a view of a local
  array, in the scope of the arena an element's owner is in, no longer reports
  `L0536`, as that leaves the array nothing new.
- A generic record's `hook(drop)` bound by a `where` clause that an instance fails
  is left out of that instance, whose parts still drop
  ([where clauses](docs/design.md#where-clauses)). It failed in the backend with `L0405`.
- A generic record may recurse through a [parametric
  alias](docs/design.md#parametric-aliases) of a reference to it however the two are
  reached first: `Link :: ^Node($T)` with a `Link(T)` field in `Node` reported a
  false `L0436` for `Link(int)` unless `Node(int)` had been resolved already. A
  record that contains itself by value through an alias is now `L0364`, as it is
  written out.
- A [parametric alias](docs/design.md#parametric-aliases) can bind a constant whose
  type an earlier argument decides: `Alias :: Value($T, $V)` over
  `Value :: struct($T: type, $V: T)` reported an internal `L0405`, and now
  `Alias(int, 3)` is `Value(int, 3)`. An alias can also bind a constant argument
  of a `dyn` interface, as `dyn Window($N)`, which was bound as a type, and a
  generic parameter type that does not resolve is reported at the alias.
- `free_all` of a field read off a temporary record, as in `(Pair{allowed, other}
  if flag else Pair{allowed, other}).a`, is no longer `L0538` for the region its
  sibling `.b` is in.
- An element of a slice literal replaced through its slice no longer keeps what it
  borrowed before, so `view[0] = Read{{}}; drop(values);` is no longer `L0512` after
  `view := []mut Read{Read{values[:]}};`.
- Dropping a zero-length array, as an empty slice literal's backing, no longer
  counts as running its element type's `hook(drop)`, so `[]Clear{}` beside a borrow
  of a global that hook writes is no longer `L0512`.
- A carrier repointed between choices, as `p` in `p := s; ...; p = t; ...`, now
  counts its places against only the storage it names there however many
  definitions of it, or blocks between them, the procedure has. Past 63
  definitions or 256 blocks, a place of `t` still counted against `s`, so a
  disjoint write was `L0641` although each storage was within its eight places
  ([Minimum provenance precision](docs/design.md#minimum-provenance-precision)).
- A reslice in a loop that never moves a local view's start, as
  `s = s[mut :2]`, now leaves the view's constant elements apart, so `s[1]`
  beside a live `&mut s[0]` is no longer `L0641`. A loop that moves the start,
  as `s = s[mut 1:]`, stays rejected.
- Printing only reads a mutable pointer to plain data, and a mutable slice or pointer
  held in a field, element, or through a pointer, so `fmt.println(held.items,
  len_of(held.items))`, `fmt.println(p, p)`, and `assert(ok, "stop", held.p, held.p)`
  are no longer `L0641`. A read-only parameter reads a field the same way, so what it
  returns no longer keeps a read of the field out
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- Local views reslicing each other in a loop no longer lose where they start when
  one begins short, as `s := base[:1]; t := base[:];` with `s = t[:]` and
  `t = s[:2]` in the loop, so `s[1]` beside a live copy out of `s[0]` is no longer
  `L0641` ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- A dynamic array's first 8 elements are now told apart by a constant index, as a
  fixed array's are ([Minimum provenance precision](docs/design.md#minimum-provenance-precision)).
  `node := lists[0].head; other := lists[1].head;`, directly or through a fresh
  `lists[mut :]`, was `L0641` as each element stood for all of them; and with it
  `&mut d[0]` beside a use of `d[1]`, and a write of `y` while only
  `links[0]`, built from `&mut x`, is in use. `insert`, `remove`,
  `remove_unordered`, `swap`, the sorts, and any call that moves carriers join
  what the elements hold.
- A mutable carrier held by an element is now usable through a `foreach` loop's
  `&mut` binding, as in `foreach (&mut list in lists) { list.head^.value = 3; }`,
  and `&mut list` may be taken there. Any use of it was `L0641`, as the binding
  counted as a copy of the carrier, and using the binding as a use of that
  copy's source. It now names the element
  ([By-reference iteration](docs/design.md#by-reference-iteration)), and a copy out of
  it reborrows the stored carrier, over a view as well, where the copy used to
  keep only the view's borrows.
- `free_all` of an allocator unwrapped by `or_else` from an unmarked
  `Option(Allocator)` parameter, as in `maybe or_else allowed`, is now
  `L0538`, as the same reset through a `switch` was. Only the fallback's
  region was checked for the `@(allocator_reset)` promise, so an allowed
  fallback hid the payload's reset; a field of an `or_else` result, as in
  `(maybe or_else Holder{allowed}).allocator`, was likewise missed
  ([Allocator regions and region provenance](docs/design.md#allocator-regions-and-region-provenance)).
- A slice literal's elements keep what their drop hooks read borrowed until
  the end of the block, where the hidden array drops them, as an extended
  `&T{...}` temporary's do. After `view = {};` overwrote the slice, `drop` of
  a value an element viewed was accepted, and the hook then read it; and a
  hook's write to a global at the block's end went unchecked against a live
  borrow of it ([Slice literals](docs/design.md#slice-literals)).
- A variadic pack built from separate arguments is now in the allocator
  regions of its elements, so a `parallel` block whose task reserves an arena
  reports the parent passing a list from that arena to a variadic callee that
  clones it by naming the arena, not "an allocator region this procedure
  cannot tell apart from it". A pack whose elements reach no allocator is in
  none, rather than in an unknown region when no other argument has one
  ([Allocators and tasks](docs/design.md#allocators-and-tasks)).
- A panic after a destructuring declaration, as `low, high := pair;`, runs the
  `defer` the procedure registered first again. Binding each field that holds
  no cleanup of its own cleared the frame's first registration
  ([What the unwind runs, and what it does not](docs/design.md#what-the-unwind-runs-and-what-it-does-not)).
- Checking a procedure whose analysis needs more than one GiB of scratch
  memory no longer stops the compiler with `a procedure body's analysis
  outgrew its scratch arena reservation`; the analysis arenas grow past their
  first reservation again.
- A place borrowed through a pointer that was repointed between choices, as
  `p` in `p := s; q := &mut p^.left.a; p = t; q = &mut p^.right.a;`, now
  counts only against the storage the pointer names where the place is
  taken, so four places of `s` and five of `t` no longer reject a write to
  another field of `s` naming the eight-place limit (`L0641`)
  ([Minimum provenance precision](docs/design.md#minimum-provenance-precision)).
- `container.words_for_bits` and `container.bytes_for_bits` no longer
  overflow for capacities near the largest `int`, and `Index_Set(N)` can be
  instantiated at that boundary
  ([`core:container` index sets](docs/standard-library.md#corecontainer-index-sets)).
- A store into one element of a local view replaces its contents however many
  constant reslices of the view come before it; nine or more were rejected
  with `L0641`
  ([Values that contain borrows](docs/design.md#values-that-contain-borrows)).
- Storing a carrier through a slice parameter at a variable index, as
  `s[k].head = s[k].tail`, no longer rejects a borrow of another field of the
  same or another element kept beside it in a loop (`L0641`)
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- A local view that a branch only shortens, as
  `if (flag) { s = s[mut :2]; }`, and a fresh view of a whole dynamic array,
  as `s := d[mut :]`, now keep their elements at different constant indices
  apart, so `&mut s[0]` leaves `s[1]` usable; both were rejected with `L0641`
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- A carrier copied out of one element of a local view, as `s[0].head`, no
  longer suspends the carriers stored in its other elements, so copying
  `s[1].head` beside it compiles, as it already did out of the array itself
  and through a view parameter (`L0641`)
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- A public constant with no written type in a generic `impl` now warns
  `L0740` when its value's type is private, as it does in a non-generic
  `impl`: at the declaration when the value names none of the block's `$`
  names, otherwise once from the instances
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- A public type alias in a generic `impl` now warns `L0740` when its target
  names a private type, as it does in a non-generic `impl`, including a
  private alias of a public type and a target such as `Pair(T, Corner)` that
  names the block's `$` names
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- `L0740` now also reads a type alias written with its type, as
  `Inner: type : Corner`, in a generic `impl`, and an alias, anywhere, that
  selects a private type member from an instance, as `Box(T).Hidden` or
  `Box(int).Hidden` does
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- In a generic `impl`, `L0740` now also reads the target of an alias whose
  written type is an alias of `type`, as `Inner: Meta : Corner` for
  `Meta :: type`, or a `$` name that an instance binds to `type`; selects a
  private member alias written as a slice, pointer, array, or map type, as
  `Box(T).Hidden` for `Hidden :: []T`; and follows a chain of member aliases
  however long it is, where it stopped after eight
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- `L0740` now reads parametric aliases as it does other aliases: a public one's
  target, as `Public_Result :: Result($T, Hidden)`, and a private one applied in
  a public declaration, as `consume :: proc(x: Hidden_Result($T))`. It also reads
  the members of a block written through a private alias of a public type, as
  `impl Short` for `Short :: Point`, which it used to take for a private type's
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- `L0740` now reads a selection of a generic `impl`'s private member that is a
  type only in an instance, as `Box(T).Hidden` for `Hidden: T : Point` in
  `Box(type)` or for `Hidden :: type_of(T{})`, in a public alias with or without
  a written type, a constant's written type, a method's signature, or a group's
  member. A selection such as `Box(type).Hidden`, which names no `$` name, is read
  at its declaration
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- `L0740` now reads such a selection in every instance, where it stopped after a
  declaration's first, so `Item(T, Holder(T, V).Hidden)` warns for `Hidden: T : V`
  when `Holder(int, 0)` is instantiated before `Holder(type, Point)`, as it did
  the other way round
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- `L0740` no longer reads a generic method's own `$` names by what its block or
  package means by those names, which warned for `Item(T, Holder(T, V).Hidden)`
  in `make :: proc(self, $T: type, $V: T)` when the package also declared `T` and
  `V`. It now reads a type past a plain parameter of the same name, which hides
  nothing a type names, so `proc(Corner: int) -> Corner` warns for a private
  `Corner`
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- `L0740` now reads a selection such as `Twin(Bag(T).Inferred, int)`, for a member
  that is a type only in an instance, wherever a generic declaration writes it: a
  generic record's public field or variant, a generic procedure's signature, in a
  method's own `$` names too, a parametric alias's target, and a generic interface's
  requirement. Each is read in the instances the build creates, as a generic
  `impl`'s own declarations already were
  ([Private names in public declarations](docs/design.md#private-names-in-public-declarations)).
- Editor completion no longer offers a type's generated `format` where a use
  could not call it, on a public type with a private `format`, and shows a local
  extension's `format` rather than the generated one it hides
  ([Language server](docs/compiler-architecture.md#language-server)).
- `time.local_zone` on Windows no longer panics for a zone set without a
  registry key, as `SetTimeZoneInformation` can leave it, and a zone whose
  dynamic daylight saving is disabled keeps its fixed annual transitions
  instead of showing standard time all year; it reads the zone's own rule,
  as Windows' clock does
  ([Time zones](docs/standard-library.md#time-zones)).

- `fs.create_directories` creates only the directories of the path Windows
  normalizes its argument to, so `a/skipped/../made` no longer creates
  `skipped`, nor fails when `skipped` is a file; an extended-length `\\?\`
  path is still walked as written
  ([Filesystem operations](docs/standard-library.md#filesystem-operations)).
- An implicit selector given to a generic procedure's `$` parameter whose type
  names no `$` parameter, as `.Fast` to `run :: proc($mode: Mode, x: $T)`,
  now takes that type, as an ordinary parameter's argument does
  ([Implicit selector expression](docs/design.md#implicit-selector-expression)).
  Before, it was rejected with `L0385`.

- A store into one element of a local slice view at a constant index, as
  `s[0].head = s[0].tail` with `s := arr[mut :]` or a constant reslice
  `t := s[mut 1:]`, now replaces what that element held, so a loop that
  copies `s[0].head` before the store compiles, as it does through a slice
  parameter ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- Such a store also replaces what the element held when the view was resliced
  from itself before the loop, as `s = s[mut 1:]`; it was rejected with
  `L0641`. Resliced inside the loop or in one branch only, `s[0]` may name
  several elements, and the store is still rejected
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- After `p^ = q^` through a pointer parameter, a copy of one carrier, as
  `p^.head`, no longer holds the loans of the record's other carriers, so
  `q^.tail` stays usable beside it
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- Passing an existing mutable carrier to an `@(escape=stored)` parameter
  beside an `inout` destination, as `keep(inout d, r)`, is no longer
  rejected with `L0641` at the call itself
  ([Retaining a borrow](docs/design.md#retaining-a-borrow)).
- Passing a named read-only reborrow to an `@(escape=stored)` parameter, as
  `keep(p, read)` after `read: ^Node = r`, is no longer rejected with
  `L0641` at the call; what the call stores extends the reborrow, so `r`
  stays unwritable while it is used
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows),
  [Retaining a borrow](docs/design.md#retaining-a-borrow)).
- `core:math/linalg`'s `perspective` and `perspective_lh` compute their depth
  coefficients from `far/(far - near)` and `near/(far - near)`, so a finite
  near and far whose product overflows or underflows, such as 10 and 1e38 at
  `f32`, no longer give an infinite or zero coefficient
  ([`core:math/linalg`](docs/standard-library.md#coremathlinalg)).
- `core:math/linalg`'s `orthographic` and `orthographic_lh` compute a row from
  the halves of its bounds when their sum or difference overflows, so finite
  bounds such as 2e38 and 3e38 at `f32` no longer give an infinite or zero
  coefficient where the value is representable, a subnormal one included
  ([`core:math/linalg`](docs/standard-library.md#coremathlinalg)).
- `core:math/linalg`'s `to_euler` divides a finite non-unit quaternion at an
  extreme scale by its largest component magnitude first, so
  `(1e200, 0, 1e200, 0)` gives the angles of the unit `(1, 0, 1, 0)` instead
  of a NaN ([`core:math/linalg`](docs/standard-library.md#coremathlinalg)).
- `core:math/dense`'s `svd` and `symmetric_eigen` scale a matrix near
  overflow or among the subnormal numbers by a power of two first, so they
  no longer return infinite or NaN factors, discard an off-diagonal element
  near overflow, or hang. An eigenvalue or singular value too large for the
  type is reported as `.No_Convergence`, and matrices in range keep their
  bits ([`core:math/dense`](docs/standard-library.md#coremathdense)).
- `core:math/dense`'s Householder reflector no longer overflows for a column
  near the largest finite value, and keeps `Q` orthonormal for a subnormal
  column ([`core:math/dense`](docs/standard-library.md#coremathdense)).
- `core:math/dense`'s `symmetric_eigen` no longer rejects a NaN or infinite
  imaginary part on a Hermitian matrix's diagonal, which it does not read
  ([`core:math/dense`](docs/standard-library.md#coremathdense)).
- `core:math/dense`'s `Lu.reciprocal_condition` no longer reports a
  well-conditioned matrix of tiny or huge scale as singular; multiplying the
  matrix by a power of two leaves the estimate unchanged
  ([`core:math/dense`](docs/standard-library.md#coremathdense)).
- `core:math/geometry` gives a triangle with two equal corners the closest
  point and distance of the segment its corners span, where it returned NaN;
  `intersection` of a box with a NaN corner is empty in either operand
  order; a ray through an edge two triangles share hits one of them for
  small and large triangles too, whose edge functions are now recomputed in
  `f64` when they underflow or overflow; and `f32` and `f64` circle and
  sphere `contains`, `closest_point`, `distance`, overlap tests, and `cast`
  no longer treat a point as inside, or miss or invent a hit, when their
  squares overflow or underflow
  ([`core:math/geometry`](docs/standard-library.md#coremathgeometry)).
- `unsafe.transmute` to `typeid` works in constants:
  `unsafe.transmute(typeid, u64(999999))` is a constant that keeps its number
  for every bit pattern, and casting it back to an integer folds too
  ([`unsafe.transmute`](docs/design.md#unsafetransmute),
  [Invalid representations](docs/design.md#invalid-representations)). Before, it
  reported `L0688`.
- A store through a pointer parameter whose record has a single carrier
  field, as `p^.head = replacement`, ends the old borrow in that field, as it
  already did for records with several, and reading a plain field beside such
  a carrier is no longer taken as a use of it
  ([Values that contain borrows](docs/design.md#values-that-contain-borrows)).
- A store into one element of a slice parameter at a constant index, as
  `s[0].head = s[0].tail`, replaces what that field held instead of joining
  into the parameter, so a borrow of another field beside it is accepted, also
  in a loop ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).
- Storing a whole record through a pointer to one place replaces the carriers
  it held, so a copy of a field taken before the store no longer conflicts
  with one taken after it
  ([Values that contain borrows](docs/design.md#values-that-contain-borrows)).
- A rejection caused by a pointer that may point at more than eight places of
  one storage, which the analysis then takes to point at a place they share,
  says the reborrow *may* cover the place and names the limit, as
  [Minimum provenance precision](docs/design.md#minimum-provenance-precision)
  requires.
- `core:math/linalg` preserves exact `lerp` and `slerp` endpoints, including
  signed zero; `angle_between` returns zero for a zero vector even when its
  dot product is negative zero; and `to_rotation_vector` chooses the same
  axis for both signs of an exact half-turn quaternion
  ([`core:math/linalg`](docs/standard-library.md#coremathlinalg)).
- A fixed array type around a procedure literal, such as
  `[1]proc(x: int) -> int{one}` written for an array of procedures, reports
  only its parse error, not also `L0350`, the compiler-defect report; name
  the procedure type to write such an array.
- `examples/lexer.loke` lexes the wrapping operators `+%`, `-%`, `*%`, and
  their compound assignments, which it read as two tokens each, so it agrees
  with `lokec -dump-tokens` again on a source that uses them.
- A typed constant scalar splatted into a SIMD vector, as
  `zero: Simd(T, 4) = T(0)` in a generic body or `Simd(f32, 4) = f32(0.5)`,
  folds to the vector constant as an untyped one does. It reached the backend
  as a scalar constant of the vector's type, and Clang rejected the module.
- A `where` bound checked while an earlier file of a package resolved its
  signatures found the slot's member resolved in that file's place, so
  `self` in an `impl f32` block took the type being instantiated: the bound
  failed and the block's body was rejected. Whether a package compiled
  depended on how its files sorted.
- A generic record's value parameters bind in a procedure's parameter pattern
  as its type parameters do, so `rows :: proc(m: M($R, $C)) -> int` compiles;
  before, every call reported `` `$R` is not bound here ``
  ([Specialization](docs/design.md#specialization)).
- A member of a generic `impl` that adds generic parameters of its own works
  as an operator, as `operator(*) proc(left: M(R, C), right: M(C, $K))`, as a
  conversion hook generic over its source, now specified in
  [Conversion hooks](docs/design.md#conversion-hooks), and when called through its
  type, as `M(2, 3).times(a, b)`. File-scope generic operators are found too.
  Before, such operators and hooks were never found, and a malformed one
  went unreported; it now gets the concrete declaration's `L0416` or `L0488`.
- An arithmetic operator that does not apply because the type's inherent one is
  not `@(public)` now says so, as ordering already did, including when an
  interface requirement fails for a type declared in a package that exports
  nothing by default.
- An implicit selector such as `.First` or `.circle(r)` passed to a generic
  procedure takes its type from a parameter whose written type names none of
  the procedure's `$` parameters, as it does for an ordinary procedure;
  before, it reported `L0385`
  ([Implicit selector expression](docs/design.md#implicit-selector-expression)).
- A procedure group declared before its members in a generic `impl` drops a
  member that a failed `where` bound excludes, as one declared after them
  always did; before, every call through it was ambiguous
  ([where clauses](docs/design.md#where-clauses)).
- A member of an instantiated generic block can be called at compile time
  before the checker reaches the block: its `where` clause no longer reports
  `L0433`, and a user operator such as an `inout` subscript, `g[i] = x`, no
  longer runs unchecked and fails with `` `self` is not compile-time storage ``
  ([Compile-time procedure evaluation](docs/design.md#compile-time-procedure-evaluation)).
- `Status` and `try_make` are listed among the [predeclared names](docs/design.md#predeclared-names), which they have always been, and the VS Code grammar now highlights them as such. The specification also records `@(cross_thread)` in [procedure-type compatibility](docs/design.md#procedure-type) and that a pooled task runs on a worker rather than a thread of its own.
- A mutable borrow through a pointer passed to a read-only parameter is
  checked as read-only even when an index on the way calls something that
  writes, so `peek(&mut both[idx(&mut n)]^.count)` beside `&both[0]^.count`
  compiles, as it does with `&`
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).

- Three read-only uses through a pointer beside a borrow reached through it
  are now accepted, as they are for a local
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)): a `switch`
  binding of another field, as `switch (h^.first)` beside `&h^.count`; a
  mutable borrow weakened to a read-only parameter, as `peek(&mut h^.count)`,
  though a call in its index, as `bump(q)` in `peek(&mut h^.cells[bump(q)])`,
  still writes what it writes; and a pointer copied out to a read-only destination, as `look(p^)` or
  `held: ^Holder = p^` beside `&p^^.count`.

- A store through a pointer to a local place, as `list^.head = list^.tail`
  with `list := &mut l`, now replaces what that field held, as `l.head = ...`
  does, so the pointer stored there before is no longer in use. Copying
  `list^.tail` again after storing it into `head` now compiles, through two
  pointers or a constant element too. A store into one field through a
  pointer no longer counts as a store into the others, so the same store
  repeated in a loop through a pointer that may name either of two locals
  compiles as well, though such a store still keeps what each place held
  ([Values that contain borrows](docs/design.md#values-that-contain-borrows)).

- A store through a pointer parameter, or a pointer loaded out of one, as
  `p^^.head = p^^.tail` with `p: ^mut ^mut List`, now lands in the caller
  storage it names and replaces what that field held, instead of counting as
  a store into `p` itself. Repeating it in a loop beside a borrow of another
  field, as `count := &p^^.count`, now compiles, as does copying
  `p^^.head` again after storing over it, and a borrow through `p^^.head`
  no longer conflicts with a write through `p^^.tail`. A store through a
  slice parameter still counts as one into the parameter
  ([known-gaps.md](docs/known-gaps.md)).

- `return nil;` in a procedure returning an `Option(^T)` no longer suggests
  `.some(nil)`, which is an error of its own since `nil` is not a `^T`. The
  diagnostic now says so and suggests `.none`.
- `strconv.parse_f64` now rounds a spelling with more than 768 significant
  digits correctly: the C library ignored every digit past the 768th, so
  `"9007199254740993." + 760 zeros + "1"` read as 2^53 instead of 2^53 + 2.
  It also no longer allocates a copy of the text.
- Returning a view of a switch payload bound over a place, as in
  `case .owned(text): return text;` with a `string_view` result through a
  borrowed receiver, is no longer rejected with `L0526`: the binding names
  the subject's storage ([Switch ownership](docs/design.md#switch-ownership)).
  Returning such a view also no longer clears the payload the subject still
  owns.

- A view of, or a pointer to, a lent `foreach` element can now be returned
  through the borrowed parameter it came from, as in
  `foreach (item in d.items) { return item; }` with `d: ^Doc`, or over a
  `[]string` parameter. Both were rejected with `L0526`
  ([Borrowing iteration](docs/design.md#borrowing-iteration)).

- A copy of a lent `foreach` element of a slice, as
  `foreach (item in values) { return item; }` with `values: []string_view`,
  now keeps only the element's own borrow, as `values[0]` does
  ([Procedure result contracts](docs/design.md#procedure-result-contracts)). Using
  such a copy after the sliced array ended, or after changing the slice, was
  rejected even when the view was of static text.

- A result read through a pointer or slice parameter now depends only on the
  fields it reads, as
  [Procedure result contracts](docs/design.md#procedure-result-contracts)
  requires. With `Pair :: struct { a: string_view, b: string_view }`, the
  result of `return values[0].a;` over `values: []Pair`, or of `return p.a;`
  over `p: ^Pair`, no longer counts as depending on `b`, also when the
  procedure only forwards to another one that reads `a`. Using it after
  storage only `b` viewed had ended was rejected with `L0513`.

- Calling a read-only method through a mutable pointer, as `items.len()` with
  `items: ^mut [dynamic]int`, is no longer rejected with `L0641` while a
  read-only reborrow of the pointer is in use: such a call only reads, which
  [Weakening and reborrows](docs/design.md#weakening-and-reborrows) allows.
  Reading through a pointer to such a pointer, as `p^^[0]` or `p^.len()` with
  `p: ^mut ^mut [dynamic]int`, while a read-only reborrow of `p` is in use is
  no longer rejected either, nor is taking another read-only borrow through
  the pointer, as `first, second := &items^[0], &items^[1];` or a second
  `items^[:]`.

- A field returned by a `self: ^` method, as
  `first :: proc(self: ^) -> string_view { return self.a; }`, now depends
  only on that field of the receiver, as it already did through a `p: ^Pair`
  parameter
  ([Procedure result contracts](docs/design.md#procedure-result-contracts)).
  Using `values[0].first()` after storage only `b` viewed had ended was
  rejected with `L0513`, and so was using `make_pair(...).first()` after the
  statement, even when `a` was static text.

- A field of an element of an array or record literal, as `values[0].a` after
  `values := [2]Pair{{"static", source}, {"x", other}}`, no longer depends on
  what its sibling field borrows when a later element holds a borrow too
  ([Minimum provenance precision](docs/design.md#minimum-provenance-precision)).
  Using it after `source` ended was rejected with `L0513`.

- A field read two loads below a parameter, as `return d.pair.a;` with
  `Deep :: struct { pair: ^Pair, other: string_view }` and `d: ^Deep`, now
  depends only on that field, as one load below already did
  ([Procedure result contracts](docs/design.md#procedure-result-contracts)). Using
  the result after storage only `other` or `pair.b` viewed had ended was
  rejected with `L0513`.

- Walking a list over a `next: Option(^mut Node)` field in a loop, as
  `switch (cur^.next) { case .some(next): cur = next; case .none: return; }`,
  is no longer rejected with an `L0641` that named no variable: loading
  `cur^.next` again leaves nothing reborrowed from the value the last pass
  loaded ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).

- A mutable pointer copied out of a place on each pass of a loop, as
  `node := list^.head;` in a `for` body with `list := &mut l`, and the same
  list walk through a pointer to a local, as `cur := &mut first`, are no
  longer rejected with `L0641`: loading the place again starts afresh, so the
  copy the last pass made no longer counts
  ([Weakening and reborrows](docs/design.md#weakening-and-reborrows)).

- Fields two pointers away from a parameter are now told apart as a local's
  are: `p^^.tail^.value += 5` and `p^^.count += 1` beside
  `node := p^^.head`, with `p: ^mut ^mut List`, compile, and so does copying
  another field, as `other := cur^.other`, beside a binding of
  `case .some(next):` over `cur^.next`. Both were rejected with `L0641`.

- A parametric alias whose body refers more than once to another alias no longer takes exponential
  time to check ([Parametric aliases](docs/design.md#parametric-aliases)):
  `B :: Pair(C($T), C($T)); C :: Pair(B($T), B($T));` hung instead of reporting `L0745`, and a valid
  chain of 24 such aliases took seconds. A cycle longer than 64 aliases now reports `L0745` too.
- A `$` parameter's default can name an earlier parameter in its type across calls
  ([Default values](docs/design.md#default-values)): with `$N: int, $A: [N]int = [N]int{}`, `f(2); f(3);`
  rejected the second call, as the type was read once.
- A `$` name in a type application's constant argument that is unbound, or bound to a type, is now
  `L0437`: `v: Vec($N);` stopped with an internal `L0405` and no span.
- A rejected generic signature now reports its first error, not a deprecation warning that came
  before it.
- `f(nil)` for `f :: proc($v: $I)` now says `nil` has no type to infer `$I` from, and a named argument
  no parameter of a generic procedure takes now says `no parameter named` or `is given twice` rather
  than a count of arguments.

- A `distinct` type may declare `hook(convert)` from a source its underlying type also converts
  from: `R` and `D :: distinct R`, each with one from `bool`, was a false `L0488`
  ([Conversion hooks](docs/design.md#conversion-hooks)). Two hooks from one source on `distinct int` are
  now `L0488` where they are written, instead of `L0391` at the first use.
- A `distinct` fixed array has `clone` as well as `try_clone`
  ([Distinct types](docs/design.md#distinct-types)): `a.clone()` was `L0363`.
- Copying a `[0]T` no longer counts `T`'s `hook(copy)`, so what that hook reads no longer gives a
  false `L0511` ([Global write effects](docs/design.md#global-write-effects)).
- Asking whether a deeply nested record is copyable, and copying one, no longer takes time
  exponential in its nesting.
- A conditional expression whose operands need a destination type, such as `.A if c else .B`, now
  takes one through a procedure group, a generic and a method, as it did in a plain call, and waits
  for inference as they do
  ([Arguments typed after inference](docs/design.md#arguments-typed-after-inference)); each was `L0385`.
- A group member with no parameter for an argument no longer hides another member's parameter type
  because it is generic. `g(1, .A)` was `L0385` with `f(x: int, m: Mode)` and `h(x: $T)` in `g`.
- An `inout` argument no longer makes a member viable through a conversion an `inout` parameter
  refuses, so `g(inout y, 1)` with `y: []mut int` selects the member that takes `[]mut int`; it was
  an `L0391` ambiguity with one that takes `[]int`.
- A rejected group member now names a missing or extra `inout`, where it said "argument 1 is `int`
  where `int` is wanted". It advises `move(...)` only for a place of the right type, where a
  temporary or a wrong type was told to write it too.
- A failed overload's reasons are now worded only when they are reported. A call through a group of
  128 members checks in about half the time.
- `r or_return .Bad` on a place no longer warns that it clones `r` when only the success is copied:
  an `or_return` replacement leaves the error where it is
  ([Operator ownership](docs/design.md#operator-ownership)). `L0507` now names the success's cost.
- `find() or_return undefined_name` on a failure that carries nothing now reports the unknown name.
  The operand is checked as the replacement it must be, and "carries no error to map" is a note on
  a value that does not fit ([The failure operand](docs/design.md#the-failure-operand)).
- A procedure literal assignable to the failure payload type is an `or_return` replacement, as any
  other such value is: with `F :: proc() -> int`, `res() or_return proc() -> int { return 1; }` was
  `L0322` ([The failure operand](docs/design.md#the-failure-operand)).
- A `case` of a union `switch` that repeats a variant or names none no longer reports its body again:
  `case .nope(z): return z + 1;` added `L0352` for `z`, bound at the union type.
- `lokec -fmt` no longer indents these one level too deep: the list items after a wrapped item, the first line after a wrapped
  `case` header or `@(...)` attribute, and a `{` that starts its own line, which now lines up with its `}`. Every later line of
  a wrapped `where` clause now sits at the same level, and a bracket after a multi-line raw string or block comment indents from
  where its line began. `f(/* name */ x)` stays as written instead of becoming `f( /* name */x)`.
- A capture literal written with the same text as one enclosing it, such as `proc() capture(x)` in
  the body of `proc() capture(x)`, compiles; it was `L0305`, naming the literal's header
  ([Capture literals](docs/design.md#capture-literals)).
- `capture(n = nil)` is `L0310`, as `n := nil` is; it was `L0306`, "unknown type `n`".
- A `switch` with no cases over a `union {}` is exhaustive, as one over an `enum {}` is, so no return
  need follow it ([Exhaustive switch](docs/design.md#exhaustive-switch)). It was `L0365` in a procedure
  with a result.

## [0.9.0] - 2026-10-27

### Breaking changes

- A replacement for a bundled package given with `-collection`, such as a
  `core:mem` of a project's own, must now declare each public name the
  compiler supplies to that package with
  [`@(intrinsic)`](docs/design.md#intrinsic); one it leaves out is `L0737`. Upgrade
  by copying those declarations from the bundled package's source, or from its
  `api.loki`.

- A `thread.Mutex` guard kept past a `parallel` block's join, while a task of
  the block borrows the mutex, is now rejected with `L0733`
  ([Releasing before the join](docs/design.md#releasing-before-the-join)): a task
  locking that mutex could never finish, and the join would wait forever. For
  example, `held := total.lock(); parallel { spawn add(&total); }` no longer
  compiles. Upgrade by dropping the guard before the block, or by locking
  inside a scope that ends before it.

- `thread.Receiver(T).iter` now borrows the receiver (`self: ^`), and the
  iterator receives through it. Before, the iterator pointed at the channel
  alone, so its receiver could drop, closing the receiving side, while the
  iterator could still receive: a send then failed, or a receive waited
  forever. Dropping a receiver while its iterator is still in use is now
  rejected with `L0512`. Upgrade by keeping the receiver alive until its
  iterator ends.

- `thread.Guard(T)`, the guard `Mutex.lock` returns, is now
  [`@(thread_affine)`](docs/design.md#thread_affine), since Windows requires the
  thread that took the lock to release it. Moving or lending a guard to a
  thread `thread.spawn` starts, or across a `parallel` block's task boundary,
  reports `L0724`; for example, `thread.spawn(release, move(guard))`. Upgrade
  by locking on the thread that uses the guard and dropping it there.

- `exchange` now returns the previous owner with its allocator region instead
  of an unknown one. Returning an arena-backed owner extracted with `exchange`
  from a procedure that ends the arena reports `L0592`; for example,
  `return exchange(inout items, {});` where `items` came from a local arena.
  Upgrade by allocating the returned owner from an allocator that outlives the
  procedure, or by cloning it into one before returning.

- Owners written through a mutable borrow of array storage, or through a
  stored read-only pointer that reaches a mutable carrier, now retain their
  destination's storage identity and allocator dependencies. Premature resets
  report `L0537`; for example, `fill(a, &mut owners[:]); free_all(a); use(owners);`
  can no longer pass checking. Upgrade by putting `owners` and its uses in an
  inner block and calling `free_all(a)` after that block's cleanup, or by
  explicitly dropping the dependent owners before resetting their region.

- Borrowed switch payloads in anonymous storage now preserve callee writes,
  and payloads extracted with `unbox` or `as` retain their carrier targets.
  Unsafe arena-backed owner escapes report `L0536`. Owners written into slice
  literal backing arrays also retain allocator dependencies, so premature
  resets report `L0537`, including after copying an owner out. Upgrade by
  allocating retained owners from a region that outlives their destination,
  and resetting it after dependent owners have been cleaned up.

- Stored success payloads, owner-to-view conversions, and copies of slice
  literals now preserve carrier storage identity when invalidating targets
  after writable calls. Unsafe arena-backed owners escaping through these
  paths report `L0536`. Upgrade by allocating retained owners from a region
  that outlives their destination.

- Writable-call target invalidation now follows box payloads, map keys and
  values, and literal slice and dynamic-array elements. Unresolved payload
  targets also preserve known destinations' lifetime constraints, so owners
  backed by received allocators cannot escape to globals through those paths.
  Unsafe stores report `L0536`. Upgrade by allocating retained owners from a
  region that outlives their destination.

- Indirect carrier loads now retain unresolved alternatives from every possible
  source. Calls that may overwrite carrier-valued storage also invalidate stale
  target facts, including through nested wrappers and variadic arguments.
  Arena-backed owners escaping through these paths now report `L0536`. Upgrade
  by allocating retained owners from a region that outlives their destination;
  use read-only access to the carrier itself for calls that only inspect it.

- Writes through borrowed payloads now preserve old borrows in every possible
  destination, and reading an unresolved global carrier retains its target
  uncertainty alongside earlier known targets. Dangling uses report `L0513`;
  escaping arena-backed owners report `L0536`. Upgrade by replacing the borrow
  in each destination before its source ends and allocating retained owners
  from a region that outlives their storage.

- Borrowed switch payload writes now check the subject's storage lifetime and
  preserve stored borrows after the case ends. A carrier with both known and
  unresolved targets also keeps the owner-escape restriction. Unsafe stores
  report `L0647`, `L0513`, or `L0536`. Upgrade by storing only borrows and owners
  that outlive the subject, or resolve the destination before storing.

- Allocator resets now account for owners lending temporary views or erased
  arguments, including temporaries extended by a local and deferred cleanup
  order. Borrowed switch payloads reached through known carriers also preserve
  their region dependencies. Unsafe resets report `L0537`; escapes through an
  unresolved carrier remain `L0536`. Upgrade by resetting after dependent
  owners are cleaned up, and evaluate resets before creating dependent views.

- Allocator resets now account for consumed switch payloads, received `move`
  parameters, and owned arguments held during evaluation. Writes through borrowed
  switch payloads also retain their region dependencies in the subject. Unsafe
  resets report `L0537`, and stores through borrowed bindings into longer-lived
  storage report `L0536`. Upgrade by dropping dependent owners before resetting,
  evaluate resets before constructing dependent arguments, and allocate stored
  payloads from an allocator that outlives their destination.

- Union widening, deeply nested indirect logical copies, propagated errors,
  and directly returned map-literal keys now preserve their allocator-region
  dependencies. Unsafe resets report `L0537` and returns from local arenas
  report `L0592`, including through error mappers and widened error domains.
  Upgrade by dropping dependent values before resetting their region, and
  allocate returned payloads and keys from an allocator that outlives them.

- Indirect calls returning logical copies now retain borrowed inputs' allocator
  regions, and map index assignment retains the inserted key's region. Unsafe
  resets and escapes now report `L0537` or `L0536`, as their direct-call and
  map-method equivalents already did. Upgrade by dropping every retained copy
  and map before resetting its region, or by using an allocator that outlives
  the destination.

- Explicit string clones, generated copies retaining shared storage, and
  `Shared`/`Weak` handles now keep their backing allocator regions. Resetting
  those regions while a retained owner is live reports `L0537`, and escaping
  owners report `L0536` or `L0592`. Copies, downgrades, upgrades, and fallible
  constructors preserve these checks. Upgrade by resetting the allocator
  after every dependent handle or logical copy has been dropped, or by using
  an allocator that outlives them. Allocating clones still use the destination
  allocator for their new storage.

- A `parallel` task that may write a borrow of its own `thread_local` storage
  back through a mutable argument, or through a read-only one that reaches a
  mutable carrier, such as a `[]^mut ^int` or a variadic `..^mut ^int`,
  directly or through a callback of any type,
  including a callable view or one with an inferred contract, is now rejected
  with `L0730`, as is a task handed such a borrow that a call on the parent left
  in its variable. So is a task's result that a callback called through a plain
  procedure type or a `dyn proc` view may return such a borrow in. A procedure
  passed by name for a callback is judged by what it writes back itself, and by
  what it leaves for a result read back from it, not by every procedure of its
  type. A procedure whose result may hold a `thread_local` borrow one of its
  callbacks leaves no longer converts to an inferred contract (`type_of`) whose
  result does not (`L0645`). Upgrade by keeping that borrow inside the thread
  that owns the storage, or by writing back a value whose storage remains live
  after the join.

- An owner a call leaves through a read-only carrier that reaches a mutable
  one now keeps its allocator's region, as one left through a `^mut T`
  parameter does: through a variadic `..^mut T`, or a `^Box` whose field is
  `^mut T`, written directly, through a local copy of the carrier such as
  `alias := outs` or `alias := box if flag else box`, or through a value
  built from it such as `b := box^` or a field set by `pair.out = box^.out`,
  a later `free_all` of that region while the owner is live is
  `L0537`. One left through a pointer the caller holds, or through such a
  record, is written through a pointer, so from a local arena it is `L0536` at
  the call, as `p^ = make(...)` already was. Upgrade by passing `&mut owner`
  itself, or by allocating from an allocator that outlives the owner.

- An owner written through a pointer held in a local, such as `p := &mut out`
  or `box := Box{&mut out}`, now keeps its allocator's region in `out`, by
  `p^ = make(...)` or by a call such as `fill(allocator, p)`. A later
  `free_all` of that region while `out` is live is `L0537`, including from an
  `@(allocator_reset)` parameter's allocator, as passing `&mut out` directly
  already was. Upgrade by resetting the region after the owner's last use, or
  by allocating from an allocator that outlives it.

- An owner written through a pointer to file-scope, `static`, or
  `thread_local` storage held in a local, such as `p := &mut held` followed
  by `p^ = make(..., allocator)` or `fill(allocator, p)`, is now `L0536` when
  its region is one the procedure received, as assigning to `held` directly
  already was; for a region it created, the message now names that storage.
  Upgrade by allocating what such storage keeps from an allocator that
  outlives it.

- Each operand of a variadic pack now lends as one argument of its type does,
  so a mutable carrier passed by name is reborrowed for the call, and
  `fill(out, out)` for `fill :: proc(outs: ..^mut int)` is `L0641`, as
  `two(out, out)` with two `^mut int` parameters already was. Upgrade by
  passing the carrier once, or by calling once per carrier.

- `-doc` and hover show only [doc comments](docs/design.md#doc-comments), line
  comments that start with `///`, and no longer the `//` comments above a
  declaration, so a `//` note for maintainers can stand beside one. A `///`
  that documents nothing, such as one in a body, is the warning `L0260`. The
  bundled packages' usage comments are now `///`, and their spec citations and
  implementation notes are no longer shown. Upgrade by writing the comments
  meant for a declaration's users with `///`:

  ```loke
  // before
  // The number of bytes in `text`.
  byte_count :: proc(text: string_view) -> int { return text.len(); }
  // after
  /// The number of bytes in `text`.
  byte_count :: proc(text: string_view) -> int { return text.len(); }
  ```

- A variable cannot be `@(public)`: one at file scope, with `static` or
  `thread_local`, or in a foreign block is `L0338`. A public-default file or
  foreign block leaves its variables package-private, so an importer naming one
  gets `L0336`. `os.args` is now a constant, and every use of it reads as
  before. Upgrade by exporting a procedure in the variable's place:

  ```loke
  // before
  @(public)
  verbose: bool;
  // after
  verbose: bool;
  @(public)
  is_verbose :: proc() -> bool { return verbose; }
  @(public)
  set_verbose :: proc(on: bool) { verbose = on; }
  ```

- A carriage return in a source file must be followed by a newline. A lone one,
  inside a comment or a raw string too, is `L0115`, reported at the first in
  each file; it used to be whitespace, which numbered lines differently from
  an editor. Upgrade by saving the file with LF or CRLF line endings, and by
  writing a carriage return a raw string held as `"\r"`.

- Unsigned `+`, `-`, `*`, and unary `-` panic when the result does not fit, as
  signed arithmetic does: `u32(3) - u32(5)` stops the program with `unsigned
  integer overflow` instead of giving 4294967294. Unsigned SIMD lanes and the
  integer `simd.reduce_add` and `reduce_mul` are checked too, and a constant
  that overflows is `L0397`. Upgrade code that wraps on purpose, such as a hash
  or a random number generator, to the new wrapping operators, and code that
  tested a byte range by subtraction to comparisons:

  ```loke
  // before
  hash = (hash ~ u64(b)) * FNV_PRIME;
  is_digit := c - '0' < 10;
  // after
  hash = (hash ~ u64(b)) *% FNV_PRIME;
  is_digit := c >= '0' && c <= '9';
  ```

  Generic code over `interfaces.Integral` that writes the constant `T(0) - T(1)`
  no longer compiles for an unsigned `T`; test
  `math.wrapping_add(a, T(1)) == T(0)` for -1.

- A negative signed shift count panics with `negative shift count` instead of
  being read as a count beyond the width, so `1 << k` for `k := -1` no longer
  answers 0. A constant negative count of a signed type, or a constant SIMD
  count with a negative lane, is `L0356`, as an unfixed one already was. Upgrade by keeping the count non-negative, or by
  shifting by `math.wrap(uint, count)` where the old reading was meant.

- `fs.Metadata.modified` is an `Option(time.Time)` instead of an `i64` of
  nanoseconds since the Unix epoch, and `.none` where the filesystem keeps no
  such time, which used to read as 0. Code comparing it with a number is
  `L0354`. Upgrade by unwrapping it and comparing times, or by asking for the
  count:

  ```loke
  // before
  if (info.modified > cutoff_nanoseconds) { ... }
  // after
  modified := info.modified or_else time.Time{};
  if (modified.unix_nanoseconds() > cutoff_nanoseconds) { ... }
  ```

- An extension comparison on an anonymous record no longer replaces a built-in
  one: a structural type counts as built-in for operator shadowing, as `[2]int`
  does. An extension `==` or `!=` on a record whose fields are all comparable,
  and an extension `<`, `<=`, `>`, or `>=` on one whose fields are all ordered,
  is now never chosen, with no diagnostic. One the language does not define,
  such as `<` on a record with a union field or `==` on one with a slice field,
  is still chosen. Upgrade by declaring a struct for a record that needs its
  own comparison, or by calling the procedure by name:

  ```loke
  // before: picked the extension
  impl Span { same :: operator(==) proc(a, b: Span) -> bool { ... } }
  if (a == b) { ... }
  // after
  if (Span.same(a, b)) { ... }
  ```

- `LOKE_BUILD_MODE` has a third value, `.Test`, for a test build, so a switch
  over it that names every value without a `case:` is not exhaustive
  (`L0366`). Upgrade by adding `case .Test:`, or `case:` for the builds the
  switch does not care about.

- `sync.Atomic(T)`'s and `thread.Mutex(T)`'s `value` fields are
  [`@(synchronized)`](docs/design.md#synchronized): outside their packages they are
  reached only with exclusive access. A read through a read-only `^Atomic(T)`,
  a value parameter, or a read-only binding is `L0722`, and a read through the
  owner while it is lent read-only is `L0511`, since an atomic operation
  through that loan may be writing it. Upgrade by calling `load()`, or by
  reaching the atomic through `^mut`:

  ```loke
  // before
  peek :: proc(hits: ^sync.Atomic(int)) -> int { return hits.value; }
  // after
  peek :: proc(hits: ^sync.Atomic(int)) -> int { return hits.load(); }
  ```

- `thread.spawn` checks the argument it moves to the new thread
  ([Concurrency and the memory model](docs/design.md#concurrency-and-the-memory-model)).
  One that holds or reaches a `@(thread_affine)` type is `L0724`; one reaching
  a `dyn` or `any_view` the call did not make is `L0725`, since the erased type
  cannot be checked; and an owner backed by an allocator the spawning
  procedure received is `L0726`. A borrow of `thread_local` storage was already
  rejected and now says why. Upgrade by passing the concrete value, converting
  it to the view at the call, or building the owner with the default
  allocator:

  ```loke
  // before
  start :: proc(allocator: mem.Allocator) {
      jobs: [dynamic]Job via allocator = {};
      worker := thread.spawn(run, move(jobs));
  }
  // after
  start :: proc() {
      jobs: [dynamic]Job = {};
      worker := thread.spawn(run, move(jobs));
  }
  ```

- `parallel` and `spawn` are contextual keywords at the start of a statement
  ([Keywords](docs/grammar.md#keywords)). A statement that begins with a composite
  literal of a type named `parallel` followed by a selector or a call, such as
  `parallel{1}.run();`, now parses as a `parallel` block and is `L0261`; so is
  `parallel(T){1}.run();`. Every other use of the name, `parallel(pool);` and
  `x := parallel{1};` among them, means what it did. Upgrade by
  parenthesizing the literal:

  ```loke
  // before
  parallel{1}.run();
  // after
  (parallel{1}).run();
  ```

- Assigning a record that holds an allocator handle but no owner to a field
  now keeps the handle's allocator region, as assigning the handle itself
  does. An owner allocated with it can no longer outlive that region; for
  example, `state.handle = Handle{arena.allocator()};` followed by
  `return make([dynamic]int, 1, state.handle.allocator);` reports `L0592`.
  Upgrade by allocating the returned owner from an allocator that outlives
  the procedure.

- An owner a call leaves through a `^mut` pointer stored in a record now keeps
  its region when the call receives that record through a held `^mut`
  pointer, as it does when the argument is `&mut record`. Resetting the region
  while the owner is live reports `L0537`; for example,
  `pointer := &mut outer; fill(pointer, allocator); free_all(allocator);`
  followed by a use of what `outer.pointer` points at. Upgrade by finishing
  with the owner before the reset.

### Added

- The release zip includes `editors/`, so the VS Code extension that starts
  `loke-lsp` can be built from the bundle.
- [`@(intrinsic)`](docs/design.md#intrinsic) declares a name the compiler supplies
  to a bundled package in that package's source, with a `---` body, so its
  signature and doc comment appear in `-doc` and `api.loki`. `core:mem`,
  `core:unsafe`, `core:sync`, `core:log`, `core:math`, `base:runtime`, and
  `base:meta` now declare every public name the compiler gives them: `mem.Arena`
  and its constructors, `unsafe.transmute`, `math.wrap`, `log.Level`, and the
  rest, which `-doc` and the interface files used to leave out. The compiler
  checks each declaration against what it supplies (`L0734` to `L0737`).
  `Name :: ---;` without the attribute is `L0262`.
- `sync.Lazy(T)` makes a value on the first `get` and shares it with every
  later caller, on any thread. Its value is synchronized storage, so tasks may
  make it on first use where a `Once` action writing a global is rejected;
  what `init` writes is still checked, and the value is checked as a channel
  item is: process-lifetime borrows, no `thread_local` borrow, nothing
  `@(thread_affine)`. See
  [Atomic operations and Once](docs/standard-library.md#atomic-operations-and-once).
- [Structured concurrency](docs/design.md#structured-concurrency): a
  `parallel { ... }` block runs each `spawn`ed call on a thread of its own and
  waits for all of them on every way out of the block, a panic included. A
  task may borrow the caller's locals, which stay lent to it until the join,
  and `spawn result = call;` hands its result back through a local declared
  before the block. A spawned call may take a variadic pack, which belongs to
  the task, as `spawn total = sum(1, 2, 3);` does; an element copied from a
  place the parent keeps is shared with the task (`L0729`). The compiler rejects a task that shares something
  writable (`L0729`), writes or reaches through a global while tasks run
  (`L0731`), hands a `thread_local` borrow across (`L0730`), or uses an
  allocator another task may be using (`L0732`). `examples/parallel.loke`
  sorts and sums with them. A program with a `parallel` block depends on
  `core:thread` without importing it.

- `spawn` may call a procedure value, as in `spawn result = f(x);` where `f`
  is a parameter, a local chosen at runtime, or a field
  ([Spawn statements](docs/design.md#spawn-statements)). The parent evaluates the
  value before the arguments and the task keeps it. The task checks take the
  effects of every procedure of its type the program uses as a value, and a
  rejection names the ones that cause it. A foreign procedure value is still
  not spawned (`L0728`).

- `spawn` may call through a `dyn` view converted at the spawn, as in
  `spawn r = (dyn Shape)(&s).area(2);` or through a callable view's `call`
  ([Spawn statements](docs/design.md#spawn-statements)). The view is checked as
  the call's receiver argument, so what it views is borrowed until the join,
  shared read-only or lent exclusively by a `dyn mut` view, and must be able
  to cross to the task. A view that arrives erased, as a parameter or stored
  local, is rejected (`L0729`). A rejection for a global names each type
  filling the slot that writes or reaches it.

- `thread.Monitor(T)` is a mutex whose holder can wait for the guarded value
  to reach a state ([Monitors](docs/standard-library.md#monitors)).
  `monitor.lock_when(ready)` sleeps until `ready` answers `true` for the
  value and returns the guard still holding the lock; dropping a guard on
  which `get` was called wakes the waiters to ask again, and one used only
  through `read` wakes no one. `close` ends every wait whose condition is
  false, returning `.none`, while a closed monitor can still be drained.
  A `Monitor_Guard` is thread-affine, as a `Guard` is.

- `thread.Ring(T)` is a bounded queue from one sender to one receiver whose
  `try_send` and `try_receive` poll without locking or allocating, for a
  thread that must not wait ([Rings](docs/standard-library.md#rings)). `split` makes
  its only `Ring_Sender` and `Ring_Receiver`; each operation needs its
  endpoint `inout`, so two tasks cannot share one, and both endpoints are
  `@(wakes_on_drop)`. `examples/mixer.loke` takes its commands from a ring.

- `parallel (&pool) { ... }` runs a block's tasks on a `thread.Pool`, a fixed
  set of persistent workers, instead of a thread each
  ([Parallel blocks](docs/design.md#parallel-blocks),
  [Pools](docs/standard-library.md#pools)). A worker joining a block of its pool
  runs the block's queued tasks, and their pooled descendants, meanwhile, so
  nested fork/join work finishes even with one worker. Such a join counts as
  writing the `thread_local` storage those tasks write, so a borrow of it the
  parent holds across the join is rejected with `L0512`.
  `examples/mixer.loke` opens a pooled block per audio buffer.

- `thread.Channel(T)` is a bounded queue between tasks
  ([Channels](docs/standard-library.md#channels)). `channel.split()` makes the
  first `Sender` and `Receiver` together, `fork` adds endpoints, and a side
  closes when its last endpoint drops or at `close`. `send` waits for room and
  `try_send` does not; both hand an item back in `Unsent` when they fail.
  `receive` and `try_receive` take items in FIFO order, and
  `foreach (item in receiver)` receives until the stream ends.
  `examples/channels.loke` builds a worker pipeline.

- [`@(wakes_on_drop)`](docs/design.md#wakes_on_drop) marks a struct or union whose
  drop may wake threads waiting on what it borrows; `thread.Guard`,
  `thread.Monitor_Guard`, and the channel endpoints carry it. A value that is,
  holds, or reaches one and is kept past a `parallel` block's join, while a
  task of the block may borrow the same storage, is rejected with `L0733`:
  for example, a sender declared before the block while a task drains its
  channel ([Releasing before the join](docs/design.md#releasing-before-the-join)).

- Three attributes declare thread facts, so the compiler names no concurrency
  type or procedure. [`@(synchronized)`](docs/design.md#synchronized) marks a field,
  or a file-scope or `static` variable, whose package synchronizes every access
  to it (`L0721` elsewhere). [`@(thread_affine)`](docs/design.md#thread_affine) on a
  struct or union keeps its values, and everything holding or reaching one, on
  the thread that made them. [`@(cross_thread)`](docs/design.md#cross_thread) on a
  `move` parameter that is also `@(escape=static)`, or on one of procedure
  type, makes a user-written thread wrapper checked and warned about as
  `thread.spawn` is (`L0723` on any other parameter). It is part of the
  procedure type.

- `xs.split_at_mut(mid)` on a `[]mut T` returns two mutable halves,
  `(left: []mut T, right: []mut T)`, usable at once and checked as one
  reborrow of `xs`, so `left, right := xs.split_at_mut(xs.len() / 2);`
  works ([Splitting a mutable slice](docs/standard-library.md#splitting-a-mutable-slice)).
  It also runs at compile time.
- `xs.chunks_mut(n)` on a `[]mut T` yields consecutive mutable chunks of `n`
  elements, which stay usable after the loop advances and after it ends while
  `xs` stays suspended ([Chunks of a mutable slice](docs/standard-library.md#chunks-of-a-mutable-slice)).
  A length below one panics.

- `lokec <dir> -api` writes each package's interface file, `api.loki`, in its
  directory: the public API as Loke source, each declaration after its doc
  comment, written `//`, and without a body, with a file-scope `when` kept whole so the file
  is the same on every target. A private declaration that a shown one names,
  such as a private type a public procedure returns or the members of a public
  overload group, is shown after a comment saying it is private. `-api-check`
  writes nothing, lists the files `-api` would change, and exits 1 if there are
  any. No compilation reads an interface file. Every package in `core/` and `base/` has one checked in, and
  the test suite checks that each is current; to use a package, read its
  `api.loki`. See compiler-guide.md "Interface files".
- `math.fma(a, b, c)` and `math.fma_f32` compute `a*b + c` with a single,
  correct rounding, the same with every C library. The compiler never fuses a
  written `a*b + c`, so this is the way to ask for it. See
  standard-library.md "`core:math`".
- The wrapping operators `+%`, `-%`, and `*%`, with `+%=`, `-%=`, and `*%=`,
  keep the low bits of an integer sum, difference, or product, signed or
  unsigned, and never panic. They bind as `+`, `-`, and `*` do, apply lane by
  lane to integer SIMD vectors, and can be declared with `operator(...)` and
  forwarded with `delegate`. `math.wrapping_add`, `wrapping_sub`, and
  `wrapping_mul` remain as their procedure forms. See design.md "Integer
  overflow".
- Test procedures: `@(test)` marks a file-scope procedure that takes no
  parameters and returns nothing or a fallible union such as `Status(E)`, so
  `or_return` works in a test. `lokec <package> -test` builds the root
  package's tests into `<input>.test.exe` and runs each in a process of its
  own, so a panic or failed `assert` ends only its test. It prints `ok` or
  `FAIL` for each, with a failing test's output and location, and exits 1 when
  one fails. The executable also runs one test by name. A test is checked in
  every build but emitted only in a test build, and no code may call it
  (`L0616`); its signature rules are `L0615`. `-build-mode=test` builds the
  executable without running it. See design.md
  [Test procedures](docs/design.md#test-procedures) and compiler-guide.md
  [Running tests](docs/compiler-guide.md#running-tests).

- Success returns: in a procedure returning a fallible union, `return value;`
  builds the success variant when `value` is not the whole result, so
  `return n;` means `return .ok(n);` in a `Result(int, E)` and
  `return .some(n);` in an `Option(int)`. `return;` returns a success that
  carries nothing, as in `Status(E)`. Failures stay written as `.err(e)`, `nil`
  is never wrapped, and a body whose result names a generic argument with a
  failure payload, such as `Result(T, E)`, still writes `.ok(value)`. See
  design.md [Success returns](docs/design.md#success-returns).
- Anonymous unions: `(found: int | missing:)` is a union with no declaration,
  identified by its ordered labels and payload types as an anonymous record is
  by its fields. It is built, switched over, compared, and printed as a named
  union is, and serves as a `Result`'s error type, which `or_return .label`
  wraps into. It carries no attributes, so it has no zero value and is never
  fallible. A trailing `|` is accepted. See design.md
  [Anonymous unions](docs/design.md#anonymous-unions).
- Widening by label: an anonymous union converts implicitly to one that has
  each of its alternatives, with the same label and payload type, in any order.
  A bare `or_return` therefore propagates a helper's smaller error set into a
  larger one, and declarations, assignments, arguments, returns, comparisons,
  and explicit conversions accept it too. A place is copied as any copy into
  its destination is, a last use or a temporary transfers, and the
  diagnostic for a union that does not widen names the alternative it lacks.
  See design.md [Widening by label](docs/design.md#widening-by-label).
- Expanded switch cases: `case $variant(payload):`, the last case of a switch
  over a union, stands for one case per variant no earlier case names. Its body
  is checked once per variant, so a payload lacking what the body uses is a
  diagnostic naming that variant, and `variant` is a compile-time
  `meta.Variant` with the label, the payload type, and the index. A payloadless
  variant binds `Unit{}`. `variants_of(T)` returns a union's descriptors in
  declaration order. See design.md
  [Per-variant switch cases](docs/design.md#per-variant-switch-cases).
- Union argument expansion: `handle(..event)` over a union calls `handle` with
  the active payload as the argument named by its label, so a procedure group
  dispatches by label, `(left: int | right: int)` included. Every variant is
  checked, a place lends its payload and a temporary or `move` gives it up,
  and the call's value is the selected call's. See design.md
  [Union argument expansion](docs/design.md#union-argument-expansion).
- Structural patterns: a generic parameter may bind `$` names inside an
  anonymous record or union, as in `proc(found: (some: $T | none:))` and
  `proc(pair: ($A, $B)) -> (B, A)`. A record pattern needs its labels in
  order, and an unlabelled one takes a labelled record by position. A union
  pattern takes an argument whose alternatives it has, in any order, and binds
  each payload by its label. See design.md
  [Specialization](docs/design.md#specialization).
- `fmt.zero_pad(value, width)` pads an integer with zeros after its sign, so
  `zero_pad(7, 3)` prints `007` and `zero_pad(-7, 3)` prints `-07`; a `+`
  from a type's own `format` is a sign too, and a `rune` is rejected. It returns
  a `Padded(T)` like `pad_left`, honours the call's base, and builds forms such
  as `15.10.2026` from `core:time`'s accessors. See standard-library.md
  [`core:fmt`](docs/standard-library.md#corefmt).
- `is_union(T)`: a compile-time `bool` built-in that is true for a union,
  named or anonymous. A generic procedure with an expanded case or a union
  argument expansion can bound `where is_union(E)`, so a non-union argument is
  reported at the call instead of inside the instance. See design.md
  [Built-in procedures](docs/design.md#built-in-procedures).
- `examples/orders.loke` checks orders against a stock list with anonymous
  unions: an error set per helper, widened by label into the caller's, and a
  labeled layer kept with `or_return .order`.
- `loke-lsp.exe`, a Language Server Protocol server shipped beside `lokec.exe`.
  It publishes the diagnostics `lokec` reports for open documents, including
  unsaved edits and the packages they import. It also answers hover,
  go-to-definition, document symbols, completion, signature help, find
  references, and rename from the checked program. After an edit it rechecks
  only from the first package the edit reached. Formatting a document gives
  the layout `lokec -fmt` writes, and the `loke.documentation` command
  returns the page `lokec -doc` prints, both from unsaved text. See
  [Language server](docs/compiler-guide.md#language-server).
- `editors/vscode`, an extension for VS Code and VSCodium that highlights Loke
  source and starts `loke-lsp`. See [its README](editors/vscode/README.md).
- `core:random`: the xoshiro256++ generator `Xoshiro256`, seeded from a `u64`,
  a saved state, or the operating system, with `split` and `jump` for parallel
  streams. It provides integer ranges, floats, booleans, `bernoulli`, `fill`,
  `shuffle`, `choose`, and ziggurat `normal` and `exponential`. `fill_secure`
  and `secure_u64` read the operating system's secure generator. A seeded
  generator gives the same values in every release. See
  [`core:random`](docs/standard-library.md#corerandom) and `examples/dice.loke`.
- `core:random`: a second generator, `Pcg64` (numpy's PCG64DXSM), with
  `advance` to move a stream any distance. New distributions `log_normal`,
  `gamma`, `beta`, `chi_squared`, `student_t`, `geometric`, `poisson`, and
  `binomial`; `Weighted`, an alias table that picks indices in proportion to
  weights; and `sample`, which draws elements without replacement.
- `core:time`: `now`, a monotonic `Tick`, and `sleep`; `Duration`, printed in
  a short form such as `1h30m` or `153ms`; `Time`, an instant in Unix
  nanoseconds; the calendar types `Date`, `Time_Of_Day`, `Date_Time`, and
  `Offset_Date_Time`, with ISO weeks and month arithmetic; and ISO 8601 and
  RFC 3339 text, printed through `fmt` and read back by `parse_time` and its
  siblings, in the extended or basic format. A leap second reads as second
  59 wherever the UTC minute is 59, and a duration's fraction counts in full
  however long it is. See [`core:time`](docs/standard-library.md#coretime) and
  `examples/timestamps.loke`. Time zones are not included yet.
- `examples/corpus_runner.loke` reports on stderr how long the run took and
  which case was slowest.

### Changed

- A `dyn` view that arrives erased, as a parameter or a stored local, may now
  be passed to a task or go through a spawned call
  ([Sharing with tasks](docs/design.md#sharing-with-tasks)), and so may a value
  holding one passed to `thread.spawn`. It is checked through every type the
  program converts to its interface application: a read-only view is
  rejected with `L0729` if one of them reaches a mutable carrier, however the
  view is passed, and any view with `L0724` if one is thread-affine, and
  both diagnostics name that type. A call through it takes the effects of
  every type filling its slot. An `any_view` or `dyn fmt.Formattable` that
  arrives erased is still rejected.

- A read-only `dyn` view stored in a global no longer rejects every task that
  reads through it ([Globals while tasks run](docs/design.md#globals-while-tasks-run)).
  It reaches what each type the program converts to its interface application
  reaches, so a registry of views of plain records, or a callable view
  holding a procedure, may be read while tasks run. A view that may view a
  mutable carrier, a `dyn mut` view, or a capture literal with a `&mut`
  capture is still rejected with `L0731`, which now names that type, as is a
  `dyn fmt.Formattable`, whose witnesses printing builds later.

- Removed `concurrency-proposal.md`, since structured concurrency is built.
  The ring algorithm and its validation moved to
  [The ring algorithm](docs/standard-library.md#the-ring-algorithm), and the
  undecided extensions to
  [Later concurrency extensions](docs/design-review-2026-10-31.md#later-concurrency-extensions).

- Narrowed concurrency milestone 10
  to start with procedure values using the existing task machinery, followed
  by erased callable data and per-call effect precision. Clarified the spike's
  coverage and the validation required before each step ships.

- `L0729` for a view that arrived erased no longer says to move it into the
  task, which hides its captures just the same (`L0725`): it suggests the
  concrete value or a conversion at the call. For a callable view made at
  the call that reaches a `&mut` capture, it suggests moving the callable
  through a generic `Callable` parameter, since the view only borrows it.

- Global write, reach, and allocator-use effects are now per call
  ([Global write effects](docs/design.md#global-write-effects)). A call passing a
  procedure for a parameter its callee calls, directly or through another
  helper, takes that procedure's effects instead of those of every procedure
  of its type the program uses as a value; so does a call through a local
  that may hold only some procedures, and a `dyn` view converted where it is
  called runs only its concrete type's method or the procedure it holds. So
  `spawn r = apply(step, 1);` is accepted while the program elsewhere calls
  `apply(tally, 1)` with a `tally` writing a global, and so is a borrow of
  that global kept across `apply(step, 1)`. A task rejected for a global now
  names the callback that writes or reaches it and the parameter it was
  passed for, as in "`apply` may call `tally` for `f`", and one through a
  view converted at the spawn names the method or capture literal it runs.
  A `dyn proc` parameter or local is followed the same way: given a view
  converted from a named procedure or a capture literal, a call takes only
  that procedure's or the literal's effects, so `apply(step, 1)` with
  `apply :: proc(f: dyn proc(n: int) -> int, n: int)` is accepted as a task
  beside a serial `apply(tally, 1)`.

- Revised the deferred [ring proposal](docs/standard-library.md#the-ring-algorithm)
  to recommend a spare-slot SPSC queue with bounded indices, separate closure
  flags from hot index cache lines, and require target validation before a
  wait-free claim.

- Revised the unimplemented [concurrency proposal](docs/standard-library.md#corethread):
  paired channel setup and explicit endpoint duplication, monitor shutdown
  contracts, a bounded join-check specification, and a deferred polling-only
  ring. The delivery plan separates compute pools from real-time handoff.

- Compiler provenance now saturates target and allocator-region facts by
  replaying frozen per-body operations. Checked call inputs retain argument
  order and delayed receiver captures; final borrow, reset, cleanup, and task
  events are built once after those facts settle.

- Edited the [language specification](docs/design.md#contents) for clarity and
  concision, separating rules from exceptions and consolidating repeated
  explanations. Language behavior, section headings, and examples are unchanged.

- Revised the structured concurrency proposal
  to check transfers in both directions, global aliases, and allocator cleanup,
  and to handle worker failures explicitly after joining. The proposed syntax
  is now `spawn result = call;`, initially limited to dead outer locals and
  statically known callees. Task-start failure, cancellation-aware shutdown,
  and pool progress have explicit contracts and staged implementation plans.
  This remains a design proposal; accepted language behavior is unchanged.

- Revised the structured concurrency proposal again after a
  follow-up review.
  It closes two race holes (pool helping against thread-local borrows, and
  plain reads of shared atomics), copies plain arguments into tasks, specifies
  `chunks_mut`, lets tasks log and print, and records the open
  thread-contract questions. Still a proposal only.

- Made the structured concurrency proposal
  ready for implementation.
  It declares synchronized state with `@(synchronized)` and thread-crossing
  parameters with `@(cross_thread)` instead of recognizing names, defines the
  new effect summaries and the lowering onto `core:thread`, and plans five
  milestones with their spec, compiler, and test changes. Accepted language
  behavior is unchanged.

- The language server's `loke.documentation` command answers with the
  interface file `-api` writes for the document's package, instead of the
  `-doc` Markdown page for its root. The VS Code extension's **Loke: Show
  Interface**, formerly **Show Documentation**, opens it as a Loke document,
  and the extension treats an `api.loki` as Loke without the server checking
  it.
- `lokec -doc` writes its code blocks as ` ```loke ` rather than ` ```odin `,
  as hover already did, and so does every Markdown file in the repository. The
  VS Code extension highlights a ` ```loke ` block in a Markdown file's source.
- Any reserved word may name a member: a field, an enum member, a union
  variant, a record type's label, an `impl` member, or an interface `slot`,
  so `token.type`, `Kind.default`, `.map`, `a.union(b)`, and the associated
  type `Thing.map` in an annotation are accepted; a keyword still never names
  a local, a parameter, or a file-scope declaration.
  `dynamic`, `hook`, `operator`, `via`, and `where` are contextual keywords,
  ordinary names outside their own positions; `[dynamic]T` is always a dynamic
  array, so a length named `dynamic` is written `[(dynamic)]T`. Rename in the
  language server can now rename a member to or from a reserved word. See
  grammar.md [Keywords](docs/grammar.md#keywords).
- An `impl` on an anonymous record or union, naming the shape or an alias of
  it, is specified as an extension: it reaches every spelling of the shape in
  its package and no other package's method lookup, and cannot add a hook. A
  hook on an anonymous record now says that no package declares it and suggests
  a struct. See design.md
  [Methods and implementation blocks](docs/design.md#methods-and-implementation-blocks).
  Anonymous unions, new in this release, follow the comparison rule of the
  upgrade note under **Breaking changes**: an extension `==` or `!=` on one
  whose payloads are all comparable is never chosen, and its built-in equality
  compares by label and payload.
- A union argument expansion over a place whose selected member takes its
  payload by `move` now says the call is written `..move(...)`, rather than
  numbering an argument the call does not write.
- Removed completed review reports and their documentation references.
- A statement the parser cannot finish, such as `value.` or `call(first, `,
  is still checked so editors can see its names and types; its syntax error
  stays the only diagnostic it produces. A missing name after `.` is no longer
  also reported as a missing member.
- `-fmt` on a line holding many statements, `-doc` and hover documentation
  for files with many documented declarations, and programs declaring many
  procedures of the same shape no longer take time quadratic in their size.
  A compile-time `sort` is a merge sort charged against the evaluation step
  budget, so sorting thousands of constants stays fast.
- Global write effects settle by revisiting only the callers of a procedure
  whose set grew, so a long call chain declared caller first no longer
  compiles in quadratic time.
- An expression built on a parenthesized one counts that operand's depth
  against the nesting limit, so `((x.a.a ... ).a.a ... )` deeper than it is
  `L0222` instead of a stack overflow while checking.
- `slice.min` and `slice.max` copy only the element they return, instead of
  every improving candidate. `Bit_Set` and `Enum_Array` iteration no longer
  rebuilds the member table at every step, `Small_Array` queries no longer
  copy the whole array, and `strings.repeat` of empty text returns at once
  for any count.

### Fixed

- `xs.split_at_mut(mid)` and `xs.chunks_mut(n)` reborrow `xs` as it was
  evaluated before the argument
  ([Splitting a mutable slice](docs/standard-library.md#splitting-a-mutable-slice)). An
  argument that rebinds `xs`, as `replace(inout xs, other)` may, made the
  compiled program split the new slice instead; compile-time evaluation was
  already right.
- A `dyn` slot call through a view that is not a named local, such as
  `(dyn Shape)(&s).area(scale = 2)`, a field, a call's result, or a generic
  receiver, is checked as one through a local is
  ([Borrowed dynamic interface values](docs/design.md#borrowed-dynamic-interface-values)).
  Named arguments bind by the slot's parameter names, as they do in
  `(dyn Shape).area(view, scale = 2)`; they were rejected (`L0392`, `L0371`). A mutating slot may be called on a `dyn mut` view converted in
  place, so a task may call one, as in
  `spawn r = (dyn mut Shape)(&mut s).grow(1);`; it was `L0359`. Naming a
  mutating slot through a read-only view is the capability error `L0643`, and
  a name no slot has is `L0467`, as through a local; both were a missing
  member (`L0363`).
- A borrow or region error found in the body of a generic instance, such as
  a library's, names the call that selected the instance
  (`while instantiating ...`), as the checker's errors there already did.
- A task may make, drop, and upgrade `Shared(T)` and `Weak(T)` handles the
  default provider backs, as it may a `Box(T)`. Dropping a handle was taken to
  free in an unknown region, since the handle frees through the allocator it
  reads back from its control block, so a second such task was rejected
  (`L0732`). A handle now frees in its own region, and one an arena backs
  still reserves that arena, as does what its payload's drop hook allocates.
- A case binding over a subject reached through a pointer, as in
  `switch (p^)` or `switch (holder.slot)` on a `^Holder`, names the subject's
  storage, so `return &value` from such a case is accepted when the subject is
  the caller's, as [Switch ownership](docs/design.md#switch-ownership) specifies.
  It was rejected as a borrow of the binding (`L0526`).
- The join check (`L0733`) tells two parameters, or a parameter and a global,
  apart by type: a kept channel or ring endpoint, or a guard, no longer
  conflicts with a task borrowing a parameter whose storage cannot hold, lie
  within, or reach what it borrows. An audio loop taking
  `commands: move thread.Ring_Receiver(Command)` beside
  `voices: []mut Voice` and rendering `voices` in tasks is accepted
  ([Releasing before the join](docs/design.md#releasing-before-the-join)).

- A spawned call through a `dyn` slot returning the worker's `thread_local`
  storage, as in `spawn answer = (dyn Getter)(&number).get();` where `get`
  returns `&counter`, is now rejected (`L0730`), as through a procedure value.

- A spawned call's temporaries belong to its task, as
  [Spawn statements](docs/design.md#spawn-statements) says: `spawn a =
  count(make_bag());` with a managed parameter, `spawn b = make_bag().size();`
  with a `self: ^` receiver, and a `self: ^` slot of a view converted at the
  spawn are no longer rejected (`L0513`) at the join. A result borrowing such a
  temporary is still rejected.

- A `dyn` slot taking `self: ^` is given the viewed value, so a result
  borrowing it no longer borrows a view converted in place:
  `p := (dyn Pointing)(&h).at(); p^` is accepted.

- A procedure literal called where it is written, as in
  `(proc() { cache.clear(); })()`, now counts its global writes like any
  call through a procedure value: a borrow of the global kept across the
  call is rejected (`L0512`), and so is spawning it while tasks run
  (`L0731`). Its writes were missed, so both were accepted.

- An exit from a `parallel` block that a loop reaches before a `spawn` written
  below it now joins the tasks an earlier iteration started, as the checks
  see it: what those tasks borrow is still lent there, and a pooled block's
  `thread_local` effect applies there. `if (i == 1) { x = 5; return; } spawn
  read(&x);` in a loop is rejected with `L0512`, as it is with the exit below
  the spawn.

- A task's `thread_local` writes are no longer treated as the parent's: a
  borrow of a `thread_local` variable the parent holds across a `spawn`, or
  across the join of a block without a header, whose task writes that
  variable is accepted. The task writes its own thread's copy. A procedure
  whose bare block's task writes `thread_local` storage no longer counts as
  writing it either.

- The join check (`L0733`) counts only what a marked value itself borrows, not
  what a field beside it in an enclosing record borrows, also after the record
  converts to a distinct type: `Pair{first.lock(), &second}` kept past a block
  whose task locks `second` is accepted. A generic record whose type argument
  is marked still counts everything it borrows, since it may hold such a value
  where no field shows it.

- A `parallel` block directly inside another no longer reports `L0305` for
  the hidden scope local both blocks declare, which no source can name.

- Writing an allocator handle through a pointer, as in `pointer^ = arena.allocator();`,
  no longer reports `L0536`: a handle is not an owner, so only owners written
  through a carrier are checked against storage the body cannot name.

- A call that writes one field of a record argument now leaves its allocator
  regions at that field alone, through `inout` and through a mutable pointer.
  Returning another field afterwards no longer reports `L0592`.

- A container a call allocates into a record argument no longer lends its
  allocator region to the elements stored in it. Returning a static string
  from a `[dynamic]string`, map, or `Box` field that the call made from an
  arena no longer reports `L0592`.

- A call that copies one field of a record argument into another, through
  `inout` or a mutable pointer, now gives the copy only that field's
  allocator regions. Returning the copied field no longer reports `L0592`
  when the record also holds an unrelated arena handle.

- An owner extracted with `exchange` keeps its own allocator, so resetting an
  unrelated arena while it is live no longer reports `L0537`.

- Unwrapping a fallible box into a local now preserves its payload's carrier
  field paths, so calls no longer confuse read-only and writable sibling fields
  and spuriously reject later local writes with `L0536`.

- Read-only calls receiving an `or_else` success payload now preserve the
  parameter's weakened capability, avoiding spurious `L0536` errors on later
  writes to local storage. Fallbacks retain the same capability checks.

- Recursive owning containers containing carriers no longer make analysis grow
  unbounded carrier-position paths when repeatedly wrapping a moved value.
  Both target-storage paths and carrier-position paths now converge within the
  existing conservative projection budget.

- Taking a known local address no longer inherits uncertainty from carriers
  stored inside that local. Implicit `or_return` exits now discard abandoned
  argument temporaries before local cleanup, matching explicit returns while
  preserving the propagated error's dependencies.

- Returning a scalar computed from an arena-backed temporary, or continuing
  after a diverging conditional branch, no longer reports a spurious allocator
  lifetime error. Destructured declarations and assignments now use each
  field's copy plan and destination allocator while preserving logical copies
  of borrowed or shared storage.

- A transferred initializer with an unevaluated `via` containing a temporary
  allocator no longer triggers a compiler assertion or gains a dependency on
  that unused policy. A later copy still evaluates the declaration's policy.
- Independent implicit copies into static storage no longer fail owner-escape
  checks against the source allocation replaced by the copy. Retained logical
  copies still keep their source dependencies.

- Implicit union-widening copies in declarations and assignments now use the
  destination allocator for copied storage, allowing the source region to reset
  after its owners end. Logical copies still retain their source dependencies.

- Procedures with matching container or record result contracts can again
  substitute for one another without a spurious `L0645`. Backing allocations
  and payload fields are checked independently; mismatched fields still fail.
- Allocator handles held in managed records or shared payloads no longer
  incorrectly block `free_all` with `L0537`. Their provider must still outlive
  their use. Switch payload and field bindings preserve the same handle/owner
  separation as successful unwrapping, avoiding spurious `L0536` stores.
- Unboxing no longer retains the released box allocation's region. Implicit
  union payload copies and `as` copies use the destination allocator for new
  storage, while strings and other retained payload allocations keep their
  source regions. Independent copies no longer cause spurious `L0537` resets.

- Shared payloads containing allocator handles and `Result` success records
  with owning error types no longer incorrectly report `L0536` for a handle
  backing an owner. Actual payload owners and error allocations retain their
  escape and reset checks, including after unwrapping or cloning.
- Generated clones of nested arrays, maps, and boxes distinguish the source
  container's allocation from retained element storage. A clone containing
  only independent elements no longer incorrectly blocks resetting the source
  allocator with `L0537`.

- Unwrapping a fresh record from `Option` or `Result`, or copying it from a
  temporary record field, no longer treats an `@(escape=static)` allocator
  handle as backing the record itself and incorrectly reports `L0536`.
  Moved records retain their own escape contracts through the same operations.
- Managed records with only unmanaged fields again obey a moved parameter's
  escape contract. Storing one in caller-owned storage without
  `@(escape=stored)`, or in static storage without `@(escape=static)`, reports
  `L0536`, including through locals, nested records, and returned values.
  Use the appropriate annotation when retention is intended. Allocator-handle
  fields remain separate from the record's own dependency.
- A whole-record store no longer treats an allocator handle's region as
  backing the record's owners. A record containing an `@(escape=static)`
  handle and an owner built with `mem.default_allocator()` can enter static
  storage in one assignment, as separate field writes already could. This
  also works through writable arguments, forwarding calls, local records,
  and returned records, including nested fields; owners still keep their
  own regions for escape and reset checks.
- A call that leaves only an allocator handle in a record holding owners, such
  as `set_allocator(allocator, &mut state)` writing `dst^.alloc = allocator`
  into a file-scope `state: State { items: [dynamic]int, alloc: Allocator }`,
  is no longer `L0536` for an owner escaping, directly or through a pointer
  held in a local. Assigning `state.alloc = allocator` was already accepted.
  Nor is one that also leaves an owner from an allocator that outlives the
  storage, as `dst^.items = make([dynamic]int, 2, owner_allocator)` beside the
  handle does, directly or through a procedure forwarding `dst`.
- A write through one field of a local record is no longer taken for a write
  into the caller's storage because another field holds a parameter's
  carrier: with `pair := Pair{box^.out, &mut local}`, an owner written
  through `pair.local^` from the caller's arena is no longer `L0536` at the
  call.
- A borrow written back below a provenance budget's cut, or stored through a
  carrier whose destinations a budget merged, no longer gets a definite
  `L0646`, `L0647`, or `L0730`. The message now says the value *may* be
  stored there or *may* reach the task, and a note names the limit, as
  [Minimum provenance precision](docs/design.md#minimum-provenance-precision)
  requires. A merged stored value likewise *may* borrow the storage named.
  Below a cut or a recursive type, a write-back no longer lands in what a
  read-only pointer names, so replacing a recursive child's `view: ^int`
  with a `thread_local` borrow is no longer `L0647` when the old `view` named
  static storage.
- A `[]mut T` appended or inserted into a container that is used afterwards is
  no longer `L0641`. The operation's own read of its argument counted as a use
  of the carrier it had just stored, so `held.append(b)` followed by any use of
  `held` was rejected, and `chunks_mut`'s chunks could not be collected.
- One composite literal can no longer hold two mutable views of one carrier:
  `Pair{xs, xs}` and `Pair{&mut xs[:1], &mut xs[1:]}` for `xs: []mut int`
  were accepted, though [Weakening and reborrows](docs/design.md#weakening-and-reborrows)
  makes each element a reborrow of `xs`. They are now `L0641`, as two such
  call arguments already were. Use `split_at_mut` for two halves. A record
  holding a mutable carrier is lent as the carrier is, so
  `Outer{Inner{xs}, Inner{xs}}`, `Outer{inner, inner}`, and `take(inner, inner)`
  for `Inner :: struct { a: []mut int }` are `L0641` too. The reborrow lasts
  until the literal is built, so a later element may not use the carrier
  either: `Pair{xs, write(xs)}` and `Wrapped{Inner{xs}, xs[0]}` were accepted
  and are now `L0641`.
- A carrier suspended by a read-only reborrow can be copied into another
  read-only carrier, as [Weakening and reborrows](docs/design.md#weakening-and-reborrows)
  allows: `v1: []int = xs; v2: []int = xs;`, the same through assignment
  (`v1 = xs; v2 = xs;`), and two `Views{xs}` literals while both are live
  were `L0641`.
- A literal element that a later element writes keeps the read-only reborrow
  it held: with `view := View{xs}`,
  `held := Snapshot{view, replace(inout view.a, other)}` let `xs` be written
  while `held.first.a` still viewed it. That write is now `L0641`.
- A stored `any_view(xs)` borrows `xs`, as the implicit conversion does:
  `v = any_view(xs); xs = ys;` was accepted while `v` was live, and `v` then
  saw `ys`. It is now `L0512`.
- Two `any_view`s of one slice field, `v1: any_view = held.items;` and
  `v2: any_view = held.items;`, may be live together, as two of a slice
  local already could; the second was `L0641`.
- A local initialized or assigned from an explicit `any_view(make())` or
  `(dyn proc())(proc() capture(&mut n) { ... })` extends the temporary to the
  end of the block, as the implicit conversion does. Using the local was
  `L0513`.
- An identity conversion around an explicit erasure,
  `any_view(any_view(make()))` or `(dyn proc())((dyn proc())(...))`, extends
  the temporary as the single conversion does; using the local was `L0513`.

- `lokec -doc` no longer shows the members of a type private to the package,
  which no importer can reach, such as the 28 members of `core:time`'s `Text`
  and `Scanner`. A private declaration a shown one names is shown, marked
  private, such as the procedures behind `thread.spawn` and `fmt.Padded`'s
  `Fill`. It no longer shows the body of an operator or hook, such as
  `operator(<) proc(left, right: Date) -> bool { ... }`, the `//` comments
  inside an enum, a union, or a signature, or a field's `@(public)`, and a
  foreign block's members show its calling convention and result
  requirement.
- `lokec -doc` documents generic records and generic `impl` blocks. A generic
  struct's public fields were missing, so `container.Bit_Set` printed as an
  empty struct, and no member of a generic `impl` appeared, such as any of
  `Bit_Set`'s methods.
- `is_copyable(expression)` no longer moves out of its operand.
  `is_copyable(move(value))` emitted no move but left `value` dead, so its
  drop never ran and a later use was `L0500`. Its operand is now unevaluated,
  as `size_of`'s is.
- `process.output` ends the child as soon as reading its stderr fails, instead
  of first reading stdout to its end, which a child holding stdout open never
  lets happen.
- The standard logger holds a lock for each record, so records logged from
  different threads no longer split each other's lines. Spawning a thread that
  logs no longer warns `L0707` about the logger's storage.
- `strconv.parse_f64` and float formatting in `core:fmt` use a fixed "C"
  numeric locale. After foreign code set a decimal-comma locale,
  `parse_f64("1.5")` returned `1.0` and `fmt` printed `1.5` as `1.,5`. If the
  C library cannot create that locale, printing or parsing a float panics.
- `path.join` puts exactly one separator at each boundary, however many
  either part supplies, so joining onto an extended-length `\\?\` path, which
  `clean` leaves verbatim, no longer doubles it into an `Invalid_Path`.
- Complex division scales subnormal operands up first, so a quotient such as
  `s/(2s + s i)` is `0.4-0.2i` instead of `0.5+0.0i`. `Quaternion.inverse` of
  a quaternion with a subnormal largest component keeps its finite and zero
  components instead of turning them into infinities and NaNs.
- `term.begin_raw` saves the console mode after claiming raw mode rather than
  before, so a scope closing concurrently cannot leave the console raw after
  both scopes close.
- standard-library.md "Fixed-capacity arrays" describes `Small_Array`'s consuming
  `try_append` and `try_insert`, which drop the element on a capacity
  failure, instead of saying there are none.
- The operators a `delegate` generates are found from other packages, as
  hand-written ones are (design.md "Delegating operators"): `a + b` on an
  imported `distinct` type with `delegate(+)` was `L0318`. A `delegate` in an
  extension block still applies only in the package that declares it, as the
  block's other members do.
- `delegate(-)`, `delegate(+)`, and `delegate(~)` over a number generate the
  unary form as well as the binary one, so `-a` on a `distinct f64` with
  `delegate(-)` negates instead of being `L0392`.
- `swap`, `sort`, and `reverse_sort` on a `[]mut T` work during compile-time
  evaluation, rearranging the storage the slice views, as they do at run time.
  They were rejected with L0341, though an element assignment through the same
  slice was accepted. `slice.reverse` and `random.shuffle` now run in a constant
  initializer too.
- A compile-time `sort` or `reverse_sort` uses an element's own `<`
  (standard-library.md "Sorting slices"), as the runtime call does, rather than being
  rejected with L0341.
- A compound assignment through `operator([]=)` reads an index naming a
  scalar variable before its right operand, and a multiple assignment before
  any write (design.md "Evaluation order"): `grid[i] += bump(inout i)` wrote
  to the element `bump` moved `i` to. A literal value in a multiple assignment
  through a setter takes its destination's type, so `grid[0], x = 1, 2` with
  `i32` destinations is no longer `L0310`.
- An allocator argument a procedure never uses no longer backs its owning
  result (design.md "Allocator regions and region provenance"): returning
  `ignore(arena.allocator())` from the arena's scope was `L0592`. A call
  through a procedure value or a `dyn` slot still counts every allocator
  argument.
- A bundled package keeps its compiler-contributed members however an import
  reaches it: `import "core:Strings"` on Windows, or another `-collection`
  name for the bundled root, reported unknown library members. A package's
  key now spells its directory as stored, and `base` and `core` win a tie
  between collections sharing a root.
- A compile-time `foreach` binds a borrowed element in place, as at run time,
  so `&x` inside it is the element's address (design.md "Borrowing
  iteration"). It used to be a copy's.
- A `meta.Field` descriptor's `get` and `pointer` run at compile time; a
  constant computed through `field.get(&value)` was `L0344`.
- A defined built-in operation is never replaced by a user overload (design.md
  "Operator lookup and overload resolution"): `2 << n` with a signed `n`, and
  `+` over a `string` and a `string_view`, called a user `operator(<<)` or
  `operator(+)` declared for those operands.
- A local operator declaration shadows the package's for the rest of its
  block and is not seen outside it. It used to join the package's set, so
  both it and the outer one applied, in and after its block, and every use
  was `L0391`.
- An owned scalar `foreach` leaf or consuming case binding is dead after
  `move` or `drop` (`L0500`), as an owned local is; only managed ones were.
- A consuming switch's payload binding can be returned by value: returning a
  move-only `value` from `case .held(value):` was `L0502`.
- A procedure that writes an owner through a local pointer or slice set from
  a writable parameter, as `alias := dst; alias^ = make(..., alloc)` does,
  leaves it in the caller's argument with its allocator's region, so
  resetting that allocator while the argument is live is `L0537`. The write
  used to be invisible to the caller.
- A `meta.Field` descriptor's `get` and `pointer` take one positional value
  argument: `field.get(bogus = inout &value)` was accepted, and is now `L0371`
  or `L0370`.
- A record holding an instance whose `hook(copy)` its `where` clause excludes
  is move-only whichever was asked about first (design.md "where clauses"),
  so copying it is `L0503` rather than a runtime abort.
- A callback assigned in place of one whose result borrows a global must
  borrow no other global (design.md "Procedure result contracts"):
  `f := get_a; f = get_b;` with `get_b` returning `&b` let a later write to `b`
  pass while `f()`'s result still pointed at it. It is now `L0645`.
- A link that builds the bundled runtime's prebuilt objects waits up to two
  seconds for another process, such as a virus scanner, to release the new
  files before installing them. It used to give up at once, so that link and
  the next compiled the runtime sources again.
- `examples/lexer.loke` lexes `errdefer` as a keyword, as `lokec` does; it
  was an identifier.
- `perf.ps1` checks the output of every benchmark run, not only the fastest,
  and that each language-server edit reports an error exactly when it makes
  one. A median of an even number of samples is the mean of the middle two.
  A `-Baseline` that is also the `-Out` file is compared before it is
  replaced. A program or language-server operation that takes longer than
  `-TimeoutSeconds` (300 by default) fails the run instead of stalling it.
  Each record names a hash of the sources it measured, and a figure whose
  sources differ from the baseline's reads `(sources changed)` instead of a
  percentage.
- `perf.ps1` retries removing its work directory while Windows still holds
  an executable that has just run, and warns if it cannot. A failed removal
  used to replace the error that ended the measurement.

## [0.8.0] - 2026-10-13

### Breaking changes

- `or_return` takes an optional failure operand (design.md "The failure
  operand"), so a token that begins an expression after it now begins that
  operand: `f() or_return.len()` reads `.len()` as the operand, where it used
  to select a member of the success payload. Upgrade by parenthesising,
  `(f() or_return).len()`; the diagnostic suggests it. A binary operator after
  `or_return` is unchanged: `f() or_return + 1` is `(f() or_return) + 1`.
- `errdefer` is a keyword (design.md "defer statement"), so a name spelled
  `errdefer` must be renamed.
- The standard library's operations that produce nothing on success return
  `Status(E)` instead of `Result(Unit, E)` (design.md "Typed fallibility"):
  the compiler-defined `try_` container operations (`Status(Allocator_Error)`),
  `Small_Array`'s and `String_Builder`'s `try_` forms, and `fs`, `io`, `os`,
  `process`, and `term` procedures such as `fs.write_text`, `io.write_all`,
  and `File.close`. `or_return`, `or_else`, `switch`, and `== .ok` work on
  both, but code naming the old type, such as a helper taking
  `Result(Unit, io.Error)`, is `L0310`, and the success prints as `.ok`
  rather than `.ok(Unit{})`. Upgrade by writing `Status(E)` for
  `Result(Unit, E)`, and `.ok` for `.ok(Unit{})` or `.ok({})` in a procedure
  returning one.

- A switch case cannot bind `&mut` into storage reached through a packed
  struct (`L0614`, design.md "@(packed)"): `switch (holder.value) { case
  .num(&mut n): ... }` with `holder` packed wrote through a possibly
  misaligned address. An unmarked binding there, or over a field of a packed
  payload record, is a copy, and borrowing it with `&`, an `inout` or borrow
  argument, or a mutating method is `L0614` as `&holder.field` is. Upgrade by
  switching over a local copy and assigning it back:
  `value := holder.value; switch (value) { ... } holder.value = value;`.
- A `foreach` leaf over packed storage follows the same rule (`L0614`,
  design.md "@(packed)"). `foreach (&mut x in holder.arr)` with `holder`
  packed, and `foreach (tag, &mut n in records)` over packed records, wrote
  through possibly misaligned addresses and are now rejected; a read-only leaf
  there is an aligned copy, and `&x` or an `inout` or borrow argument of it is
  rejected as `&holder.field` is. Upgrade by iterating a local copy and
  assigning it back, or by indexing: `holder.arr[i] += 1`.
- A temporary that a local's declaration or whole assignment borrows lives
  until the end of the block holding the statement (design.md "Temporaries and
  procedure boundaries"). `p := &Point{1, 2}`, `items := [dynamic]int{1, 2}[:]`,
  `view: any_view = make_guard()`, and a capture literal stored into a
  `dyn proc` local can now be used on later lines, where they reported
  `L0513`; the borrow may pass through `&`, slicing, a field or element, or an
  implicit view conversion, but not through a call. Two upgrade notes: such a
  temporary is now dropped with the block's locals, so its `hook(drop)` runs
  at the end of the block rather than the statement; and slicing an array
  literal, as in `first([2]int{1, 2}[:])`, no longer outlives its statement
  when a call takes the slice, so keeping that call's result is `L0513`.
  Write a slice literal, `[]int{1, 2}`, which is still extended wherever it
  appears, or name the array.
- The handle types are capitalised like every other predeclared generic type:
  `Box(T)`, `Shared(T)`, and `Weak(T)` (design.md "Owned values", "Shared
  ownership"). Lower-case `box(value)` and `shared(value)` remain the
  constructors and no longer name types, so `x: box(Node)`, `shared(Node)` as
  a type, and any `weak(...)` are `L0713`. Upgrade by capitalising each type
  position: `Option(box(Node))` becomes `Option(Box(Node))` and
  `h: shared(Node) = shared(node)` becomes `h: Shared(Node) = shared(node)`.
  Diagnostics already printed `Shared(T)` and `Weak(T)`, and now print
  `Box(T)` too.
- Printing a `^T` or `^mut T` prints the value it points to, as a `box(T)`
  already did, instead of its address (standard-library.md "Printed forms"), so
  `foreach (entry in m) { fmt.println(entry.key); }` prints the key. Convert to
  `rawptr` to print an address; `rawptr`, `[^]T`, and procedures still print
  addresses.
- A `package main` cannot be imported (`L0719`), and its struct fields are
  public by default (design.md "Exported names"), so a program printing its own
  `Point{1, 2}` sees `Point{x = 1, y = 2}` rather than `Point{}`. Generated
  printing and `fields_of` from another package now show those fields; mark one
  `@(private)` to keep it out. Move code two programs import into a package of
  its own.
- `struct` declares and parentheses describe (design.md "Structs", "Distinct
  types"). A `struct { ... }` type written in place, such as a field's type or
  a generic argument, is now `L0717`: it was a new nominal type at each
  occurrence, equal to nothing, even an identical one beside it. `distinct`
  over an anonymous record, `Tag :: distinct (n: int)`, is `L0717` too.
  Upgrade a nested `position: struct { x, y: int }` to the anonymous record
  `position: (x, y: int)`, which reads and writes the same way
  (`w.position.x`), or declare the struct and name it when it needs private
  fields, hooks, `move_only`, or attributes. Upgrade `distinct (fields)` to a
  `struct` declaration. Inline `enum` and `union` types are unchanged.
- One matching form: the header binding `switch (name in subject)` is
  removed (design.md "Inspecting a union", "any_view type"). A case binds what
  it matches, `case .variant(name):` over a union and `case T(name):` over an
  `any_view` (`case ([]u8)(bytes):` for a composite type; a case that is
  already a type, such as `Option(int)`, names it). A grouped or
  default case reads the subject itself; over a temporary, bind it to a local
  first. `switch (x in set)` is now the membership test, without the second
  pair of parentheses, and the old spelling with an undeclared name is one
  diagnostic (`L0426`) naming the case form. Upgrade by moving the name into
  each single-variant case that uses it.
- A writable binding is spelled `&mut name`, as a mutable address is:
  `foreach (&mut value in items)` and `case .some(&mut node):` (design.md
  "Element bindings", "Switch ownership"). A bare `&name` binding, which read
  as a read-only pointer, is now an error (`L0247` in a `foreach` header,
  `L0367` in a case) naming the new spelling. Upgrade by inserting `mut ` after
  each such `&`; an `&name` in an expression is unchanged.
- A switch's default arm may be written `default:` (design.md "switch
  statement"); `case:` still means the same. `default` is now a reserved
  word: rename a variable, parameter, field, or procedure spelled `default`.
- References are never null and have no zero value: `^T`, `^mut T`,
  procedure values, `dyn I`, `any_view`, `cstring_view`, and `shared(T)`.
  `nil` is now only the null `rawptr` or `[^]T` (`L0310`), a reference is not
  comparable with `nil`, `dyn` views are not comparable at all, and a record
  with a reference field has no `{}` (`L0424`). Write `Option(^T)` with
  `.none` where a reference may be absent, construct records with every
  reference field, and give a global reference the type `Option(^T)`, since
  no address is a compile-time constant. `L0476` and the whole-body nil-use
  diagnostic `L0701` are gone with the null state they reported.
- Dereferences, indirect calls, and `dyn` slot calls no longer test for null.
  Instead, converting a null `rawptr` or `[^]T` to `^T` or `^mut T`, and a
  null `[^]u8` through `unsafe.cstring_view`, panics at the conversion. A
  foreign binding that types a parameter or result `^T` or `cstring_view`
  promises it is never NULL; one whose C side may pass NULL now uses
  `Option(^T)`.
- `core:log`'s published logger is `selected: Option(Logger)`; a logging
  provider is still a factory returning `Logger`.

- `nil` is no longer a value of a slice, `string_view`, `typeid`,
  `Allocator`, `Allocator_Error`, or `weak(T)` (`L0310`), and slices no
  longer compare with `nil`. Each of these types' zero is written `{}`, as for
  every other type, so write `xs: []int = {}` and `buffer: []mut u8 = {}`,
  and test emptiness with `xs.len() == 0`. `{}` at a slice type, formerly
  `L0479`, is the empty view.
- `type_info_of` is total: the zero `typeid` and an unknown id answer the
  entry whose kind is `Invalid` instead of `nil`. Test `info.kind ==
  .Invalid` where code tested `info == nil`.
- Generated printed forms changed, and standard-library.md "Printed forms"
  now specifies them. A float always shows a fraction or an exponent:
  `fmt.println(1.0)` prints `1.0`, not `1`, and exponents are bare, `1e21`
  and `1e-7` rather than `1e+21` and `1e-07`. A string or rune inside an
  aggregate prints quoted and escaped, `["a b", "c"]` rather than `[a b, c]`,
  and an anonymous record prints `(x = 1, y = "s")` rather than
  `(x: int, y: string){x = 1, y = s}`. A string printed on its own is
  unchanged. Update output a program or test compares against; a type that
  needs the old spelling declares its own `format`.

- An owner made from a temporary provider, as
  `make([dynamic]int, 0, 1, mem.Arena.init().allocator())`, cannot outlive
  the statement that made the provider (`L0537`); it used to be accepted and
  then used through a freed control block. Keep the provider in a local.
- A `defer free_all(allocator)` of the region backing the value being
  returned is `L0537`: the caller holds the result before deferred
  statements run. Reset the region elsewhere, or return a value from another
  region.
- `shared(T)` and `weak(T)` carry the borrows their payload holds, so
  `return shared(View{local[:]});` is `L0526` and writing `local` while a
  handle views it is `L0511`, as for the payload itself. Make the payload own
  its data, or keep the handle within the borrow's lifetime.
- A drop hook's writes to globals now also count where a temporary argument
  is dropped, where an expression statement or `_ = value` discards a result,
  and on a panic's unwind path (`L0512`), and a cleanup on that path that ends
  a region an owner still uses is `L0537`. A `defer drop(arena)` registered
  after an owner the arena backs is therefore rejected even when every normal
  exit drops the owner first: a panic in between would unwind the arena
  first. Register such a `defer` before the owners it outlives.
- A pointer to a temporary that holds borrows, as `return &Holder{view};`,
  now borrows the temporary too, so returning or keeping it is `L0526`; it was
  accepted when the temporary held a borrow of caller storage, and the caller
  received a pointer into a dead frame. Store the value in caller-owned
  storage, or return it by value.
- `new`, `new_clone`, `try_new`, `try_new_clone`, and checked `free` are gone,
  and with them `L0514`. A value that needs an allocation of its own is a
  `box(T)`: write `p := box(value)` or `box(value, allocator)` for
  `p := new_clone(value)` and drop the `free`, which the box does at scope
  exit; `try_box` replaces the `try_` forms; a box passes where a `^T` is
  wanted, and `&mut p^` is its `^mut T`. Raw storage that nothing owns is
  `unsafe.new(value, allocator)` or `unsafe.try_new`, which return a `[^]T`,
  released with `unsafe.free`, which now takes that `[^]T` or a `^mut T` and
  reports anything else as `L0493` (design.md "The `unsafe` package").
- An integer conversion `T(v)` keeps the value or panics: a narrowing that
  would lose bits, or a negative value converted to an unsigned type, used to
  keep the low bits silently. A constant that does not fit is `L0712`, typed or
  not, and so is one in compile-time evaluation. `Simd(U, N)(v)` checks each
  lane. Write `math.wrap(T, v)` where the low bits are wanted, `math.to(T, v)`
  to test whether a value fits, and `math.wrapping_add(a, b)` for the old
  signed-wrap idiom `i8(u8(a) + b)`.
- A slice expression `a[lo:hi]` is always a read-only `[]T`. A mutable slice
  is written `&mut a[lo:hi]`, as a mutable pointer is written `&mut x`; the
  destination no longer chooses. Passing `buffer[:]` to a `[]mut T` parameter,
  binding it to a `[]mut T`, or selecting a user `operator([:])` yielding
  `[]mut T` now needs `&mut`, and the error says so: write
  `reader.read(&mut chunk[:])`, `slice.sort(&mut names[:])`,
  `mem.Arena.from_buffer(&mut buffer[:])`. A mutable adapter is
  `(&mut values[:]).indexed()`; `values[:].indexed()` is now read-only. A
  slice erased to `any_view` now holds `[]T`, so `view.([]mut T)` on it fails
  unless it was sliced with `&mut`.
- A required result that a call stores in a local and that no path reads
  before the local is next written or leaves scope is `L0698`, as a binding
  never read was. Before, one read of the name anywhere covered every result
  stored in it. Inspect the result, or discard it with `_ = ...`.
- `x: T = ---` and an `@(initialized = count)` field now need
  `import "core:unsafe"` in the file that writes them (`L0706`), like the
  other unchecked operations: the first leaves reads unchecked, and generated
  copy and drop trust the second's count. Add the import. Generated copy, drop,
  equality, and formatting also panic on a count outside `0 ..= N` instead of
  reading past the array.
- A `hook(copy)` that writes a file-scope, `static`, or `thread_local`
  variable, directly or through a call, is `L0711`: how many copies run is
  unspecified, and such a write could invalidate a live borrow unchecked.
  Keep a count of copies in a `sync.Atomic`, or move the write into a named
  method callers invoke.
- A drop hook's or `format` method's writes to globals now count where the
  hook runs, as an explicit call's do: dropping a value whose `hook(drop)`
  writes a global, or printing a value whose `format` does, while a borrow of
  that global is still in use is `L0512`. Such programs read freed storage.
  End the borrow before the drop or print, or take an owned copy with
  `clone`.
- A procedure type keeps its variadic parameter last, as a declaration does:
  `proc(nums: ..int, tail: int)` is `L0574`. Move the variadic parameter to
  the end.
- A struct field marked both `@(public)` and `@(private)` is `L0332`, as a
  declaration so marked already was; it used to be public. Keep the one you
  mean.
- A foreign binding whose link name an `@(export)` definition also defines
  must declare the same kind and type (`L0600`); a mismatch used to compile
  into a call of the wrong type. Write the binding with the exported
  signature, or drop it and call the definition directly.
- Comparing a struct, array, or union that holds a value of another
  package's type whose inherent `==` is not `@(public)` is `L0355`, in an
  expression or a value `switch`, as comparing that value directly already
  was: field-wise comparison would be a second equality for the type. Ask
  for the operator to be exported, or compare the visible fields by hand.
- A mutable carrier stored through a pointer, as `target.view = source` with
  `target := &mut holder`, is suspended while what holds it is used
  (`L0641`), as one stored directly into `holder.view` already was: appending
  through `source` could leave a pointer taken through `holder.view`
  dangling. Finish using the holder before using the source again.
- A copy of a read-only reborrow, or an element pointer taken through one,
  keeps the mutable source suspended while it is live (`L0641`), as the
  reborrow itself does: `copy := view; source[0] = 9;` was accepted, and an
  append through the source could leave such a pointer dangling. End the
  copy's last use before using the source again.
- A generic argument whose parameter's type names an earlier parameter must
  fit that application's own type: after `Buffer(2, [2]int{1, 2})`, the
  mismatched `Buffer(3, [2]int{3, 4})` is `L0432` (and the same call of a
  procedure finds no overload), where it was accepted. Write an argument of
  the right length.
- A `for` condition that may move or drop a local, as
  `for (ready && consume(move(xs)))` does, leaves it dead in the body and
  after the loop (`L0500`): the condition's effects reached neither. Give the
  local a new value before reading it again.
- A multiple assignment cannot read, in a later destination, a local that an
  earlier destination of the same statement initializes, as in
  `index, xs[index] = 0, 1;` with `index` unset (`L0500`): every destination
  is prepared before any write, so the read saw no value. Initialize the
  local first.
- A `move` parameter of any type is dead after `move` or `drop`, so reading
  a dropped `move` parameter of type `int` is `L0500`, as it is for a local.
  Read the value before consuming it, or assign it a new one first.
- A destructuring `foreach` cannot take apart a record that a protocol
  `next` hands over when that record has a custom `hook(copy)` or
  `hook(drop)`, at any depth of the pattern (`L0508`), as a destructuring
  declaration already could not: the hook was skipped. Bind the whole element
  and read its fields. A record a traversal lends, or copies out of storage,
  can still be destructured.
- An `inout` argument must have exactly the parameter's type (`L0310`). A
  scalar passed to `inout Simd(T, N)` wrote a temporary the caller never saw,
  a `^mut T` passed to `inout ^T` could be overwritten with a read-only
  pointer, and a `[dynamic]T` was accepted by `inout []T`. Declare the
  variable with the parameter's type, or pass a converted copy by value.
- An `inout` argument cannot be a field reached through a packed struct,
  including an element of a packed struct's array, on any call path
  (`L0614`), as a mutating method's receiver already could not: its address
  may be misaligned. Copy the field to a local, pass that, and store it back.
- Converting a typed constant follows the rules for a runtime value of its
  type, so `(^mut int)(EMPTY)` with `EMPTY :: (^int)(nil)` is `L0373`, and an
  unchecked pointer conversion of one needs `core:unsafe`. Only untyped
  constants convert by what their value fits. Declare the constant with the
  type the conversion needs.
- A type nested more than 32 levels deep is checked all the way down, so an
  unsupported component, such as an interface behind 33 pointers, is rejected
  (`L0350`) as it already was at 32.
- A generic `impl` whose subject pattern has concrete parts applies only to
  instances that match them: `impl Box([2]$E)` no longer gives `Box([3]int)`
  its methods, nor `impl Box(Pair(int, $T))` `Box(Pair(bool, int))`. Calls
  that relied on this report `L0363`; write an `impl` whose subject matches.
- A container operation named through its type, as in
  `([dynamic]Choice).resize(inout values, 1)`, or taken as a procedure value,
  meets the same element requirements as the method call: growth needs a zero
  value (`L0424`), and `lookup_value` and the `try_` insertions need a
  copyable element (`L0491`). Use the forms the method call allows.
- A procedure that reaches a `static` or `thread_local` local cannot run in a
  compile-time evaluation (`L0341`): that storage persists between calls, and
  evaluation gave each call a fresh copy. Compute the constant without it.
- A procedure group cannot name a lifecycle or conversion hook (`L0412`), which
  let the group call the hook directly. Use the language operation, such as
  `drop(value)`, instead.
- A `foreach` binding follows the rules for other locals: two bindings with
  the same name are `L0304`, and one that hides an outer local or parameter is
  `L0305`. Rename the binding.
- An empty string slice whose bound falls inside a UTF-8 sequence, such as
  `text[1:1]` of `"é"`, panics, as a nonempty one already did; at compile time
  it is `L0343`.
- Borrow checking takes a value's borrows when it is evaluated, not after later
  parts of the statement run: `a, b = b, a` gives `b` what `a` borrowed, and
  an index or later literal element that changes a pointer no longer hides what
  an earlier read of it borrowed. Programs that returned a local this way are
  rejected (`L0526`).
- A `[]mut T`, `^mut T`, or other mutable carrier passed where a read-only one is
  wanted is reborrowed until the call returns, so a later argument of the same
  call cannot use it (`L0641`): `observe(source, bump(source))` and
  `slice.equal(s, s)` with `s: []mut int` are rejected. Bind a read-only view
  first, as in `view: []int = s`, and pass that.
- An allocator kept in an ordinary record, as in `Holder{arena.allocator()}`,
  keeps its region: an owner allocated `via holder.allocator` cannot outlive
  `arena` (`L0592`). A reset through a selection that may be an unknown or
  default allocator, or one in another parameter's record field, needs that
  allocator's promise too (`L0538`), even when another alternative is an
  `@(allocator_reset)` parameter.
- After a call that may store an `escape=stored` argument into itself, every
  part of the argument may hold what any part borrowed: reading `h.right` after
  `copy(inout h)` stored `h.left`'s borrow of an ended local is `L0513`.
- The result of a call through a procedure value has unknown provenance when no
  escaping argument establishes its root, even if another argument is borrowed
  for the call, so `kept = action(&value)` with an `escape=none` parameter
  cannot store it in `static` storage (`L0647`).
- A map literal whose key borrows a local, as in `map[^int]int{&local = 1}`,
  can no longer escape the local (`L0526`), as an inserted key already could
  not.
- `&p.data[0]` and `p.data[:]` are errors (`L0614`) when `data` is an array
  inside a `@(packed)` struct, as `&p.data` already was: the element may be
  misaligned. Copy the array out first.
- A destination type no longer picks between operator overloads that differ
  in a floating operand: `chosen: f32 = 1.0 + marker` with `f32` and `f64`
  overloads is ambiguous (`L0391`), as the inferred form already was. Write the
  operand's type, as in `f32(1.0) + marker`.
- `return` must match the result's mode (`L0418`): an `inout` result needs
  `return inout place`, and a value result takes no `inout`. An `inout` place
  must also have exactly the result type before any conversion, so returning an
  `inout [N]T` as `inout []T` or an `inout string` as `inout string_view` is
  rejected. These returned a value or the address of a frame temporary.
- A record field of type `type`, or a procedure literal whose signature
  contains `type`, is an error (`L0378`), as a variable or named procedure
  already was. The literal compiled `type` arguments to `0`.
- A `@(require_results)` value bound in an `if`, `for`, or `switch` header and
  never read is an error (`L0698`), as one bound in a block already was. Read
  it, or discard it with `_ = ...`.
- A destructuring declaration with a written type, as in
  `a, b: int = pair`, is an error (`L0308`); the bindings took the fields'
  types and ignored `int`. Write `a, b := pair`. A destructured file-scope or
  static-duration initializer must be a compile-time constant, as a single
  binding's is.
- A run-time scalar splatted into a SIMD vector must be a valid lane, as in a
  scalar assignment: `lanes: Simd(i32, 4) = value` with `value: f32` reports
  `L0310`. It passed the checker and failed in Clang with `L0403`; convert
  the scalar first, as in `i32(value)`.
- An unfixed float no longer converts implicitly to an integer even when it is
  integral, as in `value: int = 1.0` (`L0353`). Write `int(1.0)`, or the
  integer literal `1`.
- `main` with an `inout` result or a foreign calling convention, as in
  `main :: proc "c" ()`, is an error (`L0303`). An `inout i32` result exited
  with an address-derived status; return the status by value from a `loke`
  `main`.
- A parameter other than `self` with no type and no default, as in
  `read :: proc(other) -> int` inside an `impl`, is an error (`L0408`). It
  took the `impl` type; write it, as in `other: Counter`.
- `nil` is not a union value (`L0310`, or `L0373` for `U(nil)`), even for a
  union with `@(zero=name)`. `result == nil` used to compare with the all-zero
  first variant. Name the variant instead: `result == .ok` for a
  `Result(Unit, E)`, `option == .none` for an `Option`.
- A constant zero integer divisor is an error (`L0319`) even when the dividend
  is not constant, as in `value / 0`, `value % 0`, and `value /= 0`. These
  compiled to a run-time panic; remove the division, or divide by a variable.
- An `inout` marker on an argument to a variadic parameter, as in
  `fmt.println("a", inout n)`, is an error (`L0370`). It was accepted and
  ignored; delete the marker, since a variadic pack receives a copy.
- Standard output and standard error are binary on Windows: `fmt.println` and
  panic reports end lines with `\n`, as `term.stdout()` already did, instead of
  `\r\n`. A program whose output must end lines with `\r\n` writes them.
- Allocator lifetime checks reject handles used after their provider ends,
  including handles derived from temporary providers. Bind the provider to a
  local that outlives its handles, allocations, and child providers. `new_clone`
  also rejects escaped or stale borrows hidden in its allocation; keep the
  borrowed source alive or clone an owning value instead.
- Foreign boundaries reject enums without a written backing type, enums backed
  by `i128` or `u128`, and zero-sized records, including nested fields (`L0619`).
  These could use incompatible C layouts or calling conventions. Write the
  backing type matching the foreign declaration, such as `enum i32`; pass
  unsupported types through pointers or an explicit compatible representation.
- Unmatched UTF-16 surrogates in `Raw_Mode.read_key` now return `Invalid_Data`
  for `Read_Key` instead of dropping a high half or producing a non-scalar
  character. Handle this error when processing injected console input. A valid
  following key, its modifiers, and all repeats remain available.
- Generic argument matching now follows cache identity: the converted argument
  type and value. Floating arguments use their exact IEEE-754 encoding,
  including inside aggregates and `dyn` applications. A repeated name requires
  the same converted type and no longer matches `0.0` with `-0.0`; use distinct
  names and a numeric `where` comparison when that equality is intended. NaNs
  with identical encodings now match, and different payloads or signalling bits
  retain distinct instances.
- Colon annotations on inferred generic bindings, such as `x: $T: []int`, are
  rejected (`L0258`); their constraints were silently ignored. Write `x: []int`
  for a fixed element type, `x: []$E` to infer the element, or `x: $T` with a
  `where` bound. Explicit parameters such as `$T: type` are unchanged.
- `get_environment`, `set_environment`, and `unset_environment` reject empty
  names or names containing `=` as `Invalid_Data` before calling the platform.
  An invalid-name lookup previously looked like a missing variable, while
  setters reported `Other`. Validate input names and handle `Invalid_Data`.
- A union's `impl` or `extend` block can no longer declare a member named `as`,
  which is now the compiler-defined `value.as(.name)`. Rename the member.
- An inherent `format` must match `fmt.Formattable`'s concrete slot. Generic
  format methods and methods borrowing or mutating the writer/options arguments
  are now diagnosed. Use `proc(self: ^, writer: fmt.Writer, options: fmt.Options)`;
  plain `self` remains accepted. Previously these could silently use default
  formatting or emit an invalid call.
- Comments inside generic parameter types no longer introduce fictitious `$`
  bindings or hide real ones. Invalid independent defaults that were accepted
  because of comment text are now diagnosed at the declaration. Define the
  referenced name in the declaration's scope or correct the default; a `$name`
  written only in a comment does not declare a parameter.
- Two generic `impl` blocks that both give one instance a member of the same
  name, where neither block is more specialized, make a call of that member
  ambiguous (`L0391`); the first block's member used to win silently. Blocks
  with equal patterns declaring one name twice are an error (`L0409`). Remove
  one member, or make one block strictly more specialized, as
  `impl Pair(int, int)` is than both `impl Pair($A, int)` and
  `impl Pair(int, $B)`.
- A constant or file-scope initializer that builds an array or struct of more
  constant elements than the compile-time evaluator's 64 MB scratch budget
  holds, such as `Table :: [2000000]u8{1};`, is an error (`L0342`); the
  compiler used to fold it one element at a time, taking seconds or running out
  of memory. Leave a zero-initialized global without an initializer
  (`buffer: [2000000]u8;`), or fill a large table at run time.
- Signed SIMD lanes follow the scalar overflow rule (design.md "Lane-wise
  operators"): `+`, `-`, `*`, `/`, and unary `-` panic when any lane
  overflows, and are `L0397` at compile time, where they used to wrap; a
  `MIN / -1` lane panics instead of answering `MIN`. Signed `simd.reduce_add`
  and `simd.reduce_mul` fold left to right through the checked operator and
  panic on an overflowing partial result. Write `math.wrapping_add(a, b)`,
  `wrapping_sub`, or `wrapping_mul` where a kernel means to wrap; they take
  vectors and compile to the plain instruction.
- `slice.Comparator` and the `sort_by_comparator`/`sort_by_procedure` members
  of `slice.sort_by` are removed (standard-library.md "Sorting slices"). `sort_by` is one
  generic procedure taking any `interfaces.Callable(C, proc(left, right: T) ->
  bool)`: a plain procedure, or a record whose `call` method compares, as
  before. Calls are unchanged. Upgrade a `where slice.Comparator(C, T)` bound
  to `where interfaces.Callable(C, proc(left, right: T) -> bool)`.
- A rune constant no longer converts implicitly to a floating-point type
  (`L0353`), and an unfixed rune and an unfixed float no longer meet in an
  operation (`L0354`); `x: f64 = 'a'` used to be `97.0`, and `1.5 + 'a'` folded
  to `1.5`. It still converts to integer types that hold it, as `ch: u8 = 'A'`
  (design.md "Implicit type conversions"). Write `f64('a')`.

### Changed

- Building `lokec` from source needs Odin `dev-2026-10`, up from
  `dev-2025-09` (readme.md "Building from source"); the compiler moved to
  Odin's rewritten `core:os`. What `lokec` compiles is unchanged.
- Compile-time evaluation rejecting a value whose drop or copy runs a
  hand-written `hook(drop)` or `hook(copy)` is now a language rule (design.md
  "Compile-time procedure evaluation") rather than a known gap, and `L0341`
  says so. A folded union constant holding such a record is now rejected too;
  before, evaluating it skipped the hook.
- `:=` and `=` destructuring stays flat by design; only a `foreach` header
  nests (design.md "Destructuring"). A nested group such as `(x, y), b := p`
  is now one diagnostic (`L0207`) saying to destructure in a second step,
  instead of a cascade of expression errors.
- A two-variant union whose other variant has no payload stores a reference
  payload alone, its null address being the payloadless variant (design.md
  "Representation"): `Option(^T)`, and `Option` of a procedure value,
  `cstring_view`, `box(T)`, or `shared(T)`, is one word instead of two, and
  `Option(dyn I)` two instead of three. Code that hard-coded the old
  `size_of` sees the new one.
- Procedure definitions mark reference, pointer-mode, and large-value
  parameters `nonnull` for LLVM.
- A carrier suspended by a read-only reborrow may be read through a field, a
  pointer, or an element, as a slice local could: `held.items[0]` and
  `len_of(held.items)` with `view: []int = held.items` live, `p^` with
  `q: ^int = p` live, and so on. Writes and mutable copies still conflict.
- A mutable slice may still be read while a read-only reborrow of it is live:
  passed to a `[]T` parameter, indexed, measured, resliced read-only,
  traversed by value, or printed. `slice.equal(xs, xs)` with `xs: []mut int`
  no longer fails with `L0641`. Writes and mutable reborrows still conflict.
- The copy-cost warning (`L0507`) reports a copy that may allocate — of a
  container, or of a record with a copy hook — whatever its size, as "this
  binding clones `first`, which may allocate". A copy last-use transfer makes
  a move, a written `.clone()`, and a `string` or `shared(T)` copy are not
  reported. Write `.clone()` to mark an intended copy, or pass
  `-copy-cost=off`.
- A `hook(copy)` must return its source's value, and how many implicit copies
  run is unspecified: last-use transfer skips a copy and the source's later
  drop. A hook that changes the value or counts its calls gets results that
  depend on that choice; make such a type `move_only` with a named method.
  See design.md "Lifecycle hooks and resource types".
- Debug builds preserve outputs ending in `.ll` or `.natvis`, including case
  variants. Deferred locals remain visible at every emitted exit, exported
  names stay literal, and `else if` conditions have their own source locations.
  Debuggers show 128-bit integers and enums as exact `low` and `high` words
  rather than saturating wide enum constants.
- Open questions and unresolved findings now live in
  [open-questions.md](docs/open-questions.md); [comments.md](docs/comments.md) keeps design
  rationale and differences from Odin.
- `Enum.from_int` accepts an argument of any integer type, including a
  `distinct` integer, so `Suit.from_int(code)` works with a `code: int` and a
  `Suit :: enum u8`. A value the backing type can't hold gives `.none`, as any
  other undeclared value does.
- Tutorials assume prior programming experience and focus on Loke's syntax,
  borrowing, and mutation rules. They distinguish runes from displayed
  characters and clarify panic cleanup and generic type inference.
- Assigning or binding a place whose copy allocates, such as a `[dynamic]T` or
  `map[K]V`, copies it again, from the destination's `via` or the default
  allocator; 0.7.1 rejected it (`L0504`). A copy at a local's last use is a
  move instead, so `b := a` costs nothing when `a` is not used afterwards
  (design.md "Last-use transfer"). Every program 0.7.1 accepted means the same.
- Under `-g`, a debugger shows each local only inside the block that declares
  it, so two loops that each declare `i` no longer show two `i`s at once.
- Under `-g`, the PDB carries natvis rules, so Visual Studio and WinDbg show a
  string's text, a map's entries, and an `any_view`'s value. A map's debug type
  is named `map$<n>` so the rules can match it, `string`'s is `string$` because
  WinDbg ignores natvis for a type named `string`, and `-keep-temps` keeps the
  `.natvis` file.
- Under `-g`, a debugger shows the value a `dyn` view points at. Each witness
  table is a `witness$<n>` global in the PDB, and a `dyn` type is named
  `dyn$<n>` so the natvis rules can match it.
- Under `-g`, the cleanup a block runs on exit has the line of its closing
  `}`, and a `for` loop's condition and update, and a `foreach` loop's step,
  have the loop header's line, rather than the last statement's.
- Under `-g`, a deferred statement has its own line when the scope exit runs
  it, rather than the exit's.
- `-doc` opens a package's page with the comments above its `package` clauses,
  shows a public struct field's comments, and adds a page for each package of
  the project the root imports. A declaration or package clause with
  attributes now gets the comment above them; it used to get none.

### Added

- `or_return` takes a failure operand, evaluated only when the operand fails
  (design.md "The failure operand"). A value of the procedure's error type
  replaces the error, `strconv.parse_int(text) or_return .Not_A_Number`; any
  other operand is a mapper called with it, `parse(text) or_return describe`;
  and `.name` resolves against the procedure's error type, so a variant with a
  payload wraps the error, `fs.read_text(path) or_return .io`. It replaces
  `.map_error(...) or_return` and `.ok_or(...) or_return` at propagation sites.
- `Status(E)`, a fallible union whose success carries nothing, in
  `base:runtime` with a `map_error` (design.md "Typed fallibility"). A
  procedure whose result is such a union, including `Status(E)` and a `main`
  returning one, may end without `return .ok;` (design.md "One result").
- `errdefer`, a `defer` that runs only when the procedure returns its failure
  variant, by `or_return` or `return`, and during panic unwinding unless a
  success return has already passed it (design.md "defer statement"). It needs
  a fallible result (`L0720`).
- `or_else` accepts a fallible union whose success carries nothing and yields
  `Unit`, as `or_return` does (design.md "or_else expression").

- A switch case binds a record payload's fields: `case .add(left, right):`
  (design.md "Inspecting a union"). Over a place the fields are borrowed and
  nothing is cloned, `&mut left` binding one field as a writable place apart
  from its siblings; over a temporary they transfer into their bindings, and a
  `_` field drops when the case ends (design.md "Switch ownership"). The
  payload must be a record that the destructuring rules let the case take
  apart, and the form works in `if (case ...)` and `for (case ...)` headers
  too.
- An anonymous record whose fields are all ordered is ordered
  lexicographically (design.md "Comparison operators"), so
  `[dynamic](priority: int, id: int)` sorts without a comparator and such a
  record satisfies `interfaces.Ordered`. The first unequal field decides, by
  its own `<`. A field whose type is not ordered, or declares a comparison
  operator of its own, leaves the record unordered, and the `L0355` or `L0651`
  error names that field.
- `main` may return a fallible union whose success carries nothing, such as
  `Result(Unit, E)`, so it can use `or_return` (design.md "Program entry and
  exit"). A failure is printed to standard error as `error: ` and its payload,
  after `main`'s cleanup and anything already printed, and the exit status is
  1; success exits 0.
- A struct, union, or anonymous record that keeps its generated `==` gets a
  generated `hash`, so `map[Point]int` needs no hand-written pair for
  `Point :: struct { x, y: int }` (design.md "Maps"). It exists when every
  field or payload is hashable, a part with its own `==` counting when it also
  has its own `hash`, which the generated one calls. Such a type satisfies
  `interfaces.Hashable` and has a `hash(seed)` member. A key that is still
  rejected (`L0586`) now names the field or variant that is not hashable.
- An `or_else` fallback may leave: `entry := table.find(name) or_else continue;`,
  `or_else break`, and `or_else return value` run that statement on failure,
  with its cleanups, and the expression yields the success payload (design.md
  "or_else expression"). They follow the statement's rules, so they need a loop
  or may not leave a `defer`, and a loop's own header cannot use the loop forms
  (`L0718`).
- `x in r` tests a value against a `Range(T)` (design.md "Ranges"), at run
  time and in compile-time evaluation, and range operators now bind between the
  comparisons and addition (design.md "Operator precedence"), so
  `c in 'a' ..= 'z'` reads as it is written and `0 ..< n + 1` still ends at
  `n + 1`. A written range takes its endpoint type from a typed element, so
  `ch in 'a' ..= 'z'` tests a `u8`, and two unfixed endpoints take the type of
  an expected `Range(T)`. No program that compiled before changes meaning:
  every grouping the move affects had a `bool` endpoint, which a range rejects.
- Anonymous records may leave their fields unlabeled, `(int, bool)` (design.md
  "Anonymous records", "One result"), so a procedure that hands back several
  values no longer names them: `divmod :: proc(a, b: int) -> (int, int)`,
  `q, r := divmod(17, 5)`. An unlabeled record has at least two fields, is
  taken apart by destructuring and built by positional literals, prints as
  `(3, 2)`, reflects with empty field names, and is a different type from any
  labeled record. A labeled record converts implicitly to the unlabeled record
  of its field types (design.md "Implicit type conversions"), so a library can
  name its results without imposing the names on callers; nothing converts
  back, between two sets of names, or inside a procedure type. A record's
  fields are all labeled or none (`L0254`). The unlabeled-result error `L0238`
  is gone.
- `dyn proc(parameters) -> Result` is a borrowed view of anything callable with
  that signature (design.md "Borrowed callable views"), the short form of
  `dyn interfaces.Callable(...)`, so one non-generic parameter, field, or array
  holds procedures, capture literals, and callable records alike. A procedure or
  a capture literal converts to it implicitly where one is expected; a named
  callable record converts explicitly, `(dyn proc(...))(&record)`. Converting a
  procedure borrows nothing, and a capture literal is borrowed where it is, so a
  temporary one ends with its expression. `f(args)` calls through the view,
  checked as a call of the signature, inferred result contract included, and
  what a view holds meets that contract and the signature's escape levels as a
  conversion to it would (`L0645`). A `$` in the signature binds from a
  procedure or capture literal passed to it. `dyn mut proc` and a non-Loke
  calling convention are `L0463`, and an interface composing `Callable` is not
  dyn-compatible.
- Capture literals (design.md "Capture literals"): a procedure literal lists
  what it captures after its signature, as in `proc(a, b: int) -> bool
  capture(limit, &cfg = self.config, &mut count, move(buffer)) { ... }`. A
  plain name copies, `&` and `&mut` borrow, `move(name)` transfers, and
  `name = value` captures any value or, after `&`, any place. The literal is a
  value of a body-local record whose `call` is its body, so it is called as
  `f(args)`, passes to anything `interfaces.Callable`, and its borrows are
  checked as a record's are. `capture` is a keyword only in that position.
  Naming an enclosing local without capturing it is still `L0374`, now with a
  note offering the three modes; the clause's own rules are `L0259` and
  `L0716`.
- A value whose type has a `call` method is called like a procedure:
  `x(args)` is `x.call(args)` (design.md "Calling a value"), reached through
  a pointer or a box as `x.call` is. A field named `call` does not count, and
  calling such a record is `L0320` with a note saying so.
- `interfaces.Callable(C, Signature)` holds for a procedure that converts to
  the procedure type `Signature`, and for a type whose `call` method takes a
  plain `self` and otherwise matches it, calling convention and reset effects
  included (standard-library.md "Standard interface catalogue"). `C.Result` names what
  the call returns, and is `L0408` when a `call` returns nothing or two
  disagree. A bound, bare or composed by another interface, lets the body
  write `c(args)`, reaching a `call` method its package could not otherwise
  see. `Result.map_error` now takes any such callable, so a record
  can map an error.
- `if` and `for` take one switch case as their header (design.md
  "Conditional patterns"): `if (case .some(entry) = table.find(key)) { ... }
  else { ... }`, and `for (case .some(entry) = reader.next() or_return)`,
  which reads a stream until the first value that does not match. Each means
  the switch it abbreviates, so ownership and `break`/`continue` are the
  switch's.
- `@(required)` on a struct field makes every literal supply it (design.md
  "Required fields"). The struct then has no zero value, so `T{}`, an
  uninitialized global, a `make` length, and `resize` reject it too.
- A payloadless union variant may be written as a bare name:
  `union { none, some: T }` (design.md "Unions"). `name:` still works. A bare
  name that is a type in scope, as in Odin's `union { int, string }`, is
  rejected (`L0422`) rather than read as a payloadless variant.
- `strings.try_slice`, `floor_boundary`, `ceil_boundary`, and `prefix_runes`
  cut text at an offset from outside the program without risking the panic a
  slice through a code point raises.
- `math.wrapping_add`, `wrapping_sub`, and `wrapping_mul` take two vectors of
  one `Simd` type with integer lanes, and wrap each lane.
- `mem.Failure_Policy` and a `policy` argument on `mem.Arena.init`,
  `Arena.from_buffer`, `Scratch.init`, `try_arena`, and `try_scratch` select
  `.Trap` for a region: its allocation failures then abort without unwinding
  (design.md "Allocation failure"). `.Panic` remains the default, and a
  trapping default allocator is a factory returning such a region.
- `fmt.fixed(value, digits)` prints a float with a fixed number of fractional
  digits, and `fmt.pad_left`/`fmt.pad_right(value, width)` pad any printable
  value to a width in runes, so `fmt.println(fmt.pad_left(fmt.fixed(x, 2), 8))`
  prints an aligned column (standard-library.md "`core:fmt`").
- `io.from_native_code(native_code, operation)` turns a platform error number
  into an `io.Error` (standard-library.md "Shared I/O contract"). `core:fs`,
  `core:os`, `core:process`, and `core:term` now share its one table, so a
  Windows error that one of them reported as `Other` now gets the code the
  others give it; `core:term` alone still reads error 6 as `Not_A_Terminal`.
- `case .name(&mut binding):` binds a union payload as a writable place when the
  switch subject is a writable place, which the case borrows exclusively
  (design.md "Switch ownership"). An `Option(box(T))` field is updated in
  place, and a `^mut` cursor walks a chain by storing `&mut node.next` back
  into itself, so a linked list's tail append and in-place removal need no
  `exchange` or unchecked code.
- `Option` of `^T`, `^mut T`, a foreign procedure pointer, or `cstring_view`
  is foreign-ABI-safe, lowered to the nullable C pointer: a binding whose C
  side may pass or return NULL now writes `Option(^T)` rather than `[^]T` or
  `rawptr`. `sync.Atomic(Option(^T))` is an atomic pointer that starts as
  `.none`.
- `box(T)` owns one value in an allocation of its own, as `[dynamic]T` owns a
  run of them (design.md "Owned values"). `box(value, allocator)` and
  `try_box(...)` build one; `b^`, field selection, indexing, and methods reach
  the payload with the box's capability; a box lends `^T` implicitly and
  `&mut b^` explicitly; copying clones the payload; `move(b).unbox()` hands it
  out. A box is one address, has no zero value, and makes recursive types such
  as `Tree :: struct { left, right: Option(box(Tree)) }` ordinary owned values.
  Reflection reports it as the new `runtime.Type_Kind.Box`.

- `check_session_incremental` reuses checked dependency prefixes for stable
  static import graphs and falls back to a full check for discovery, conditional
  selection, or provider changes. `session_check_stats` reports rechecked/reused
  packages and retained semantic/checkpoint bytes; repeated edits reclaim old
  state. See [Incremental checking](docs/compiler-architecture.md#incremental-checking).
- `invalidate_session` lets compiler-service clients expire snapshots and
  emission readiness after external file or project changes. The next batch
  check rebuilds the whole program; an incremental check revalidates every
  input before reusing a checkpoint, under documented
  [invalidation rules](docs/compiler-architecture.md#invalidation-rules).
- Compiler sessions accept in-memory source overlays, including new unsaved
  packages, and expose read-only snapshot queries for symbols, types,
  definitions, references, signatures, and diagnostics. Queries retain partial
  results on erroneous programs and reject stale handles after edits or checks.
  See [compiler-architecture.md "Snapshots and queries"](docs/compiler-architecture.md#snapshots-and-queries).
- Reusable compiler sessions own build configuration and compilation state,
  support repeated whole-program checks and in-memory LLVM emission, and back
  the existing `lokec` command-line pipeline. See
  [compiler-architecture.md "Reusable batch sessions"](docs/compiler-architecture.md#reusable-batch-sessions).
- `core:math` adds `wrap(T, value)`, a compiler-known conversion that keeps an
  integer's low bits, and `wrapping_add`, `wrapping_sub`, `wrapping_mul`,
  `checked_add`, `checked_sub`, and `checked_mul` for signed and unsigned
  integers.
- `try_append`, `try_insert`, and `try_find_or_insert` accept a move-only
  element from a temporary or `move(...)`, as `append` does, instead of
  rejecting it with `L0491`; a failed insertion leaves the container unchanged
  and drops the element. `Small_Array` gains the same consuming `try_append`
  and `try_insert`. A borrowed place is still copied, and kept on failure.
- `lokec <file> -dump-tokens` prints the file's tokens, one `lo hi Kind` line
  each with the byte span, and stops after lexing.
- `examples/lexer.loke` is the compiler's lexer written in Loke. It prints a
  file's tokens as `-dump-tokens` does, and agrees with it token for token, or
  lexes every `.loke` file beneath a directory and prints the totals.
- `core:process` starts child processes: `spawn` takes a `Command` naming the
  program, its arguments, an inherited or replaced environment, a working
  directory, and whether each standard handle is inherited, the null device,
  or a pipe; `Child` has `wait`, `kill`, `id`, and the pipes, and `run` spawns
  and waits. A name is found on `PATH` only, each argument reaches the child as
  given, and the child inherits its three standard handles and nothing else.
  `io.Operation` gains `Spawn`, `Wait`, and `Kill`. `output` runs a command
  and collects its status, stdout, and stderr, reading both pipes at once; it
  closes a piped stdin, and a failed read ends the child and returns the error.
- `examples/corpus_runner.loke` is the compiler's corpus harness written in
  Loke: it compiles each case, a file or a package directory, runs it, and
  compares its output, or under `-diagnostics` and `-syntax` checks what its
  errors say, or under `-ir` checks the shapes its LLVM IR holds and, when
  `lokec -print-toolchain` finds clang, that LLVM assembles it, running a case
  per processor at once.
- `thread.processor_count` answers how many threads can run at once.
- `value.as(.name)` reads one union variant without a `switch`: it yields
  `Option(P)` holding a copy of the payload when `name` is active, and `.none`
  otherwise, so `shape.as(.circle) or_else 0` works.
- `fmt.Formattable` is the structural interface used by printing. Custom and
  compiler-generated `format` methods support generic constraints and borrowed
  `dyn fmt.Formattable` views; mixed variadic arguments keep their existing API.
- Six tutorial lessons cover borrowing and lifetimes, compile-time evaluation,
  allocator use, resource ownership, default allocator providers, and reflection
  with custom formatting. The core route reaches a command-line tool before
  generics; examples remain executable tests, without learning exercises.
- `lokec -g` emits debug information at any `-opt` level: each procedure, its
  parameters and locals with their types, and the line of each statement, so a
  debugger can set a source breakpoint, show a Loke call stack, and inspect
  locals. An executable gets a `.pdb` beside it, and a panic in it prints each
  Loke frame, newest first, with its procedure, file, and line.
- `lokec -fmt` rewrites a file, or a directory's `.loke` files, in one layout:
  tabs by nesting, the author's line breaks, and one space where the rules put
  one (comments.md "Formatting"). It changes whitespace only and refuses a file
  that does not parse. `-fmt-check` lists the files it would change and exits 1,
  for CI.
- `lokec -doc` prints a package's public API as Markdown: each public
  declaration's signature, without procedure bodies or private struct fields,
  and the comments directly above it. It needs no `main`, and documents a
  standard-library directory such as `core\strings` as the package importers see.
- A `loke.project` file at or above the input lists `require <name> <path>`
  lines, and each name becomes a collection, so `import "shapes:area";` builds
  without `-collection` flags. Dependencies' own `loke.project` files are read
  too; one name naming two directories is an error, and `-collection` overrides
  a name (compiler-guide.md "Projects").
- `lokec -debug` sets `LOKE_DEBUG` to `true`; it used to be `false` always.
- A fixed array `[N]T` converts implicitly to a read-only `[]T` of its
  elements, as a `[dynamic]T` already did, so `total(primes)` needs no
  `primes[:]` (design.md "Fixed arrays").
- `Option.ok_or(error)` turns an absent value into a `Result` failure, so
  `settings.lookup_value("port").ok_or(Config_Error.Missing_Port) or_return`
  replaces a `switch` (design.md "Changing error domains").
- `fmt.concat_to(w, ...)` writes its arguments with nothing between them, for a
  `format` method that prints `(3, 4)`.

### Fixed

- A case binding over a place names the payload in the subject's storage, as
  design.md "Switch ownership" says, instead of a copy of it: `&binding` in
  `switch (v) { case .pair(p): ... }` pointed into a compiler-made stack copy,
  so it did not compare equal to a pointer into `v`. Compile-time evaluation
  now aliases the subject the same way.
- `L0690`, for `move` or `drop` of a borrowed case binding, suggested the
  removed header binding `switch (name in move(...))`; it now suggests
  `switch (move(...))`.
- A temporary borrowed by `&`, by slicing, or by a view conversion is dropped
  when its statement ends (design.md "Temporaries and procedure boundaries").
  A literal such as `&Tracked{1}` or `[dynamic]Tracked{...}[:]` passed to a
  call, and a dynamic array a call returned and the statement sliced, were
  never dropped.
- A literal read through a field or element by value is dropped when its
  statement ends, as a call's result already was (design.md "Temporaries and
  procedure boundaries"). `y := Pair{make(3), make(4)}.b` copied `b` and
  never dropped the pair, and a literal of constants such as
  `Pair{Tracked{5}, Tracked{6}}.b` was folded away with its drop hooks.
- A file-scope `when` condition can name the predeclared type constructors
  (design.md "when statement"): `size_of(Simd(f32, 4))`, `size_of(Range(int))`,
  and `size_of(Box(int))` reported `L0389`, saying the name was not declared,
  and left the branch's declarations unresolved.
- A type's own `<` or `==` declared as a procedure group counts as its own
  (design.md "Comparison operators", standard-library.md "Sorting slices"). A sort orders by a
  grouped `<`, and a grouped `==` compares the type wherever it is nested and
  as a map key; both used to fall back to the built-in operators. Another
  package may compare a part by its `==` when the group is `@(public)`, as for
  a single procedure.
- A constant that compares a record or array holding a scalar `distinct` part
  with its own `==` uses that `==`, as the same comparison at run time does.
  `[1]Loose{1} == [1]Loose{2}` used to fold structurally.
- A procedure's result keeps the borrows of globals its body put in it, so
  writing that global, directly or through a call, while the result is in use
  is `L0512` (design.md "Global write effects"). It used to compile.
- A `defer` registered after an owner its allocator backs is rejected only
  where a statement between them can panic (design.md "Panics and
  unwinding"): a statement of plain scalar operations, unsigned arithmetic,
  and a `drop` that runs no `drop` hook no longer counts as an unwind point.
- A `hash` or `==` the language calls implicitly (a map operation on a key,
  a structural `==`, a generated `hash`) now counts toward global write
  effects, so one that writes a global still borrowed is `L0512` (design.md
  "Global write effects").
- A failing `or_return` drops what a call holds and the expression's
  temporaries newest first together, and drops a variadic call's arguments
  staged so far, which used to leak.
- A `distinct` type that declares neither `==` nor `hash`, such as
  `Tag :: distinct int`, was a map key without satisfying
  `interfaces.Hashable` or having a `hash` member (design.md "Maps"). It now
  has its wrapped type's `hash`.
- Compile-time evaluation of `m.find_or_insert(key, elem)` and
  `m.try_insert(key, elem)` evaluated `elem` after `key` failed an
  `or_return`, so an assertion there stopped the build. It now leaves first,
  as the program does at run time.
- An `or_return` that failed after a call's earlier arguments were made leaked
  them: `show(make_tracked(), maybe or_return)` returned without dropping the
  `make_tracked()` temporary. Such an exit now drops what the call already
  holds.
- A variable initialised with a parenthesised type definition, such as
  `E := (enum { a, b });` or `D := (distinct int);`, no longer declares a type
  named by the variable: only a constant declaration names a type (design.md
  "Structs"). It is now `L0378`, a type stored in a variable, and a struct
  written that way is `L0717`. Upgrade by writing `::` for the declaration.
- `-g -o name.natvis` builds again with MSVC 14.51 (Visual Studio 18), whose
  linker failed with LNK1104 when the natvis rules and the executable shared a
  path. The rules now go to `name.natvis.natvis`, where `-keep-temps` keeps
  them.
- A `dyn` slot call whose receiver is not a named local, such as
  `view_of().touch()`, now writes whatever the slot's methods may write
  (design.md "Global write effects"), so a borrow of a global they write is
  `L0512` there too.
- A distinct procedure type converts implicitly to and from the procedure type
  it wraps, as design.md "Implicit type conversions" lists; it used to need a
  written conversion either way (`L0310`).
- A procedure type written as a result, as in
  `make :: proc() -> proc(n: int) -> int { ... }`, ends at its signature
  (grammar.md "Procedures"). The body used to be read as a procedure literal
  in the result, reported as a compiler defect (`L0350`).
- A generic parameter can no longer be named `true`, `false`, or `nil`
  (`L0700`), whether written `$name`, inside a parameter's type, or in a
  generic `impl` subject. Before, `proc($false: int)` made `false` in its body
  mean the argument.
- A file-scope `when` condition whose array literal is keyed by a name, as in
  `[3]bool{SLOT = true}`, waits for a later branch that declares the name
  instead of reporting it unknown.
- A struct literal naming a field its type lacks reports only that error when a
  constant, array size, or `when` condition reads it. Before, compile-time
  evaluation added an internal error (`L0405`) for the same literal.
- The `typeid` of a type declared inside a generic procedure no longer depends
  on the order that procedure's instances were made in.
- When waiting on clang, NASM, or the layout probe fails, `lokec` reports an
  error instead of treating the child as having exited successfully.
- `os.get_environment` no longer misreads a value that another thread empties
  during the call as missing or as a stale error. standard-library.md no longer
  claims that Windows removes a variable set to the empty string: it stays
  present and empty, as the library already reported.
- When a boxed value's drop panics part way, the unwind still drops its
  remaining fields and returns the box's allocation.
- A type name written with thousands of selectors (`T.a.a.a...`) is reported
  as nesting too deeply (`L0222`) instead of overflowing the compiler's stack.
- `fs.read_directory`, and spawning a child through `process.spawn`, `run`,
  or `output`, report a failed scratch allocation as `Out_Of_Memory` instead of
  panicking, as standard-library.md's shared I/O contract promises.
- `thread.spawn` that cannot create a thread still drops the argument it was
  given, and frees its start block, before panicking.
- When the final `shared(T)` handle's payload drop panics, the shared block is
  still returned to its allocator during the unwind.
- `perf.ps1` refuses a `-Repeat` below 1, which PowerShell's inclusive
  ranges turned into extra runs, and removes its temporary directory when a
  build, run, or output check fails.
- The test harness counts `lokec.exe` stale after an edit to `src/subprocess`
  too, not only to `src/*.odin`.
- `lokec -fmt` and `-fmt-check` on a directory list its files instead of
  matching a pattern built from its name, so a directory named like `fmt[one]`
  is no longer reported clean while holding unformatted files.
- `lokec` closes each child process it waits on (clang, NASM), and closes the
  first pipe's write end when making the second fails, so neither leaks a
  handle.
- A panicking element drop hook no longer leaks the rest of a container.
  Dropping a whole dynamic array or map now keeps it registered for the unwind
  and takes each element out before its hook runs, as `clear` already did, so
  the unwind drops every element still owed exactly once. This also covers an
  element's own parts and a container nested in another. A map entry whose key
  hook panics keeps its value for the unwind; before, the unwind dropped that
  key a second time. A dynamic array now drops its elements last first, as
  `clear`, fixed arrays, and `Small_Array` already did.
- `process.run` and `Child.wait` on Windows return a child's exit code
  reinterpreted as `i32`, as documented, instead of panicking when its top bit
  is set: an exit code of `0xffffffff` is `.ok(-1)`.
- `source_location`, `caller_location`, `type_info_of`, `type_of`,
  `typeid_of`, `fields_of`, `enum_values_of`, `unsafe.raw_data`,
  `unsafe.string_view`, and `unsafe.cstring_view` reject a named or `inout`
  argument (`L0371`, `L0370`), as every other built-in does (design.md
  "Parameters").
- `shared(value)`, `slice.clone`, `strings.copy`,
  `String_Builder.copy_string`, `finish`, and `fmt.to_string` apply the
  allocator's failure policy when allocation fails: a `.Trap` allocator now
  aborts without unwinding, and the report names the refused size, as for
  every built-in allocation (design.md "Allocation failure").
- `strconv.parse_i64("-0")` and `parse_int("-0")` return `.ok(0)` instead of
  panicking.
- A call through a `dyn` slot checks each argument's written mode:
  `view.update(value)` for an `inout` parameter is now `L0370`, as in any
  other call, instead of writing the caller's variable; a stray `inout` or
  `..` is rejected too (design.md "Parameters").
- A file-scope `when` condition using `offset_of(T, field)` no longer reports
  the field name as an undeclared dependency (`L0389`) (design.md
  "Conditional compilation").
- A static `foreach` binding may no longer be `$true`, `$false`, or `$nil`
  (`L0700`), as no other declaration may (design.md "Predeclared names").
- Compile-time evaluation no longer skips a record's `hook(drop)` or
  `hook(copy)`: a value whose drop or copy would run one is now an error
  (`L0341`) where evaluation makes it, until the evaluator runs hooks
  (design.md "Compile-time procedure evaluation"). Previously a reached
  `drop` of such a value evaluated as if it had no hook.
- A lone `..` spread of a `[dynamic]T` or `[N]T`, as in `sum(..xs)`, passes
  the `[]T` it views instead of failing in LLVM (`L0403`) (design.md
  "Variadic parameters").
- `return inout m[key]` returns the existing map entry, and `return inout
  g[i]` uses a user `operator([])`'s `inout` overload; both were rejected with
  `L0418` (design.md "`inout` results").
- A decimal literal negated twice, `-(-1.000000059604644775390625000001)`,
  narrows to `f32` or `f16` with the same single rounding as the literal
  itself, and an exponent far outside the range, such as
  `1e-9223372036854775808`, rounds to zero (or overflows) instead of giving
  `1.0` or taking minutes to compile (design.md "Unfixed constants").
- Compile-time evaluation runs user operators, delegated ones included, and
  accepts a local constant such as `N :: 3` in the evaluated procedure; both
  were rejected (`L0341`, `L0311`) (design.md "Compile-time procedure
  evaluation").
- Under `-panic=unwind`, a panicking drop hook no longer runs a cleanup
  twice or skips one (design.md "What the unwind runs, and what it does
  not"):
  - an assignment whose old value's drop hook panicked dropped that value again
    and aborted; the old value is now dropped after the replacement is
    stored, and with several destinations a value still waiting for its write
    is dropped too;
  - `clear()` on a dynamic array or map, and a shrinking `resize`, dropped the
    finished elements again and aborted; each element now leaves the container
    before its hook runs, the last first;
  - a record, fixed-array, or slice literal whose later element panicked never
    dropped the parts already built; each built part is now dropped.
- A multiple assignment with an `operator([]=)` destination,
  `grid[0], grid[1] = 11, 22`, called only the last setter and dropped the
  other writes. Each destination is now written, after every value and then
  every destination's receiver and indices are evaluated (design.md
  "Evaluation order").
- A map literal whose value changed the variable its key read, as in
  `{key = exchange(inout key, next).len()}`, lost the key's borrow, so
  dropping what the key viewed was accepted while the map was still in use.
  It is now `L0512`.
- A packed field read through a `foreach` binding, a field descriptor's
  `get`, or the in-place comparison of a large packed record was loaded as if
  naturally aligned; it is now loaded unaligned, as every other packed field
  access is (design.md "@(packed)").
- An edit to a `runtime/` C source that kept its size and modification time
  linked the stale cached runtime objects; the cache now names each source by
  a hash of its contents. When a link cannot use the cache, the reason is in
  `runtime/prebuilt/last-failure.txt`.
- The release gate rejected a `known-gaps.md` whose `## Gaps` section was
  `None.`, since it looked for a `## Not gaps` heading that no longer exists.
- `any_view(x)` was accepted and then emitted as a scalar cast that clang
  rejected; it is now the implicit conversion written out (design.md
  "any_view type"). Erasing a `type` value into an `any_view`, by either
  spelling, compiled and crashed at run time; it is now `L0378`.
- A procedure literal with a `where` clause was reported as a compiler defect
  (`L0350`); it is now `L0433`, since a literal is never generic (design.md
  "where clauses"). A literal with a `$` parameter reported "unknown type"
  for each use; it is now one `L0431` saying a generic procedure is not a
  value. Named procedures and literals share these checks.
- A procedure can compute a type, as design.md "`type` and `typeid`"
  describes: `Index_Type :: proc($Count: uint) -> type` is accepted, every
  call is evaluated by the compiler, and the result names a type in a
  constant (`Index :: Index_Type(1000);`) or directly where a type is written
  (`small: Index_Type(10)`). Such a procedure is never emitted; using it as a
  procedure value is `L0378`. It used to be rejected at its signature.
- `math.wrap` of a vector folds at compile time, lane by lane, as design.md
  "Type conversion" says; a compile-time path that reached one used to stop
  with `L0341`.
- A static `foreach` body with a `break` or `continue` that targets the
  expansion (`L0455`) is still checked, so its other errors and copy-cost
  warnings are reported; only the `L0455` was.
- A declaration that copies a place into a `via` destination, such as
  `copy: [dynamic]int via arena.allocator() = list`, reports a use of an
  allocator already moved or dropped (`L0500`). It compiled, and the program
  failed at run time allocating from the dead allocator.
- A chained associated type such as `S.Iterator.Item` is accepted in every
  type position, as design.md "Iteration protocol" uses it; it parsed only
  inside generic arguments. A chain that names no associated type is `L0306`.
- A type written `x.Name` where `x` is not an imported package, such as
  `box.Allocator`, is `L0306` naming the qualifier; it was `L0350`, the
  compiler-defect diagnostic. A `box(value, allocator)` whose allocator came
  out of such a signature no longer crashes the compiler.
- A by-value `foreach` over an array or dynamic array of mutable carriers,
  such as `[2]fmt.Writer` or `[dynamic]^mut int`, no longer rejects using the
  element with `L0641` naming an empty source. The element is the stored
  carrier, and a copy of it, kept even past the loop, reborrows the container's
  carrier as a copy of `ptrs[i]` does.
- A temporary argument whose borrow the result keeps, as the arena in
  `make(..., mem.Arena.init().allocator())`, lives through its complete
  expression; it was dropped right after the call, and the program used a
  freed allocator.
- A generic record's `hook(copy)` bound by a `where` clause that an instance
  fails crashed the backend with `L0405`; the instance is now move-only, as
  design.md "where clauses" specifies.
- `move(x)` evaluates at compile time instead of reporting that the expression
  has no compile-time meaning.

- `examples/lexer.loke` checks a source BOM before UTF-8 validation, matching
  `lokec`'s `L0002` diagnostic even when later bytes are invalid, and reports
  `L0003` at the first invalid UTF-8 sequence instead of always at byte 0.
- Comparing or `switch`ing on a record that contains itself by value reports
  `L0364` instead of crashing the compiler with a stack overflow.
- Nested procedure-literal arguments, as `sink(proc() { sink(proc() { ... }); });`,
  are parsed once each; time and memory grew exponentially with the nesting.
- An owned `foreach` leaf is a local of its step: `move` or `drop` on it
  cancels the step's drop, which used to run again on the inert value left
  behind, and a use after the move is `L0500`. A part a record `Item` hands
  over owned stays owned beside lent siblings, so `move(owned)` is no longer
  rejected with `L0690`.
- A struct, array, or union comparison, a value `switch`, and compile-time
  evaluation compare a part whose type declares its own `==` with that
  operator; it was compared field by field. Such a part also makes its
  container comparable, so a struct holding a record whose `==` compares a
  `[dynamic]` field is no longer rejected with `L0355`.
- A constant union whose payload holds a pointer to literal storage, such as
  `label: Label = .text("hi");`, and a combined `@(packed, align=N)` record
  holding one, now compile at file scope, as `static` values, as named
  constants, and in slice literals. They failed with an internal `L0405`.
- A file-scope `thread_local` has one instance per thread, and each thread's
  managed ones drop when it returns, together with its procedure-local
  `thread_local` values, in reverse order of package path, file path, and
  source position. File-scope ones were one global every thread shared, and
  never dropped.
- A generic parameter whose type names an earlier parameter, as `$V: [N]int`
  does, checks each application's or call's argument against that
  application's own `N`. The first application's type was reused, so a later
  valid `Buffer(3, [3]int{...})` was rejected.
- A copy in a `defer` becomes a move of its source only when no exit the
  `defer` runs at reads the source again. One exit that qualified moved the
  source at every exit, so code after the block saw it empty.
- A deferred assignment drops its destination's old value at each exit where
  that value is live. When one exit's path had already moved or dropped the
  destination, the old value was skipped at every exit, and leaked.
- A multiple assignment whose later destination moves an earlier one, as in
  `held, xs[take(move(held))] = Res{2}, 5;`, leaves the earlier one live
  after the statement; it was rejected as moved.
- A branch that ends in `panic` or a call to a `-> !` procedure no longer
  counts as reaching the code after it, so a local initialized on every
  other path is not rejected there with `L0500`.
- A deferred statement can read a scalar local that the procedure returns,
  as in `defer fmt.println(value); return value;`; returning it was taken
  as a move and the read was rejected with `L0500`.
- Using a managed `move` parameter after moving or dropping it reports that it
  was already moved, dropped, or released, rather than that it has no value
  yet.
- Replacing a map entry's value, by `m[key] = value`, `try_insert`, or a
  map literal's repeated key, stores the new value before the old one drops.
  An old value whose drop hook panicked stayed in the map and was dropped a
  second time by the unwind, which aborted it.
- A generated `clone` or `try_clone` whose copy hook panics part-way drops
  the parts it already copied, without running the incomplete result's own
  drop hook; they leaked. A fixed array's copied elements and an
  `@(initialized)` field's copied prefix are dropped the same way.
- A value handed to a container's `insert`, `find_or_insert`, or `try_insert`
  is dropped when the operation panics before the container holds it, as an
  out-of-range `insert` index or a key's `hash` or `==` that panics does; it
  leaked. The copy `try_insert` and `find_or_insert` stage for a borrowed
  value is dropped the same way.
- A drop hook that panics while a record or a fixed array is dropped, the
  record's own or a part's, leaves the parts not yet dropped to the unwind,
  which drops them in the same reverse order without running the panicking
  hook again; they leaked. The same holds for an `@(initialized)` field's
  live elements.
- `new_clone` and `try_new_clone` of an owned temporary, as in
  `new_clone(build())`, drop the temporary at the end of the expression; it
  was neither moved into the clone nor dropped.
- A deferred statement drops the owned temporaries it creates when it
  finishes, on a normal exit and during a panic's unwind; a temporary whose
  part it addressed, as in `defer fmt.println(build().items[0]);`, leaked.
- A drop hook that panics during an explicit `drop(value)` runs once: the
  unwind no longer replays it on the same value, which panicked again and
  skipped the remaining drops.
- A panic while a map literal inserts an entry, in the key's `hash` or
  clone, or in dropping an entry it replaces, drops the value being inserted;
  only the map built so far was dropped.
- A map literal used directly as the map of `key in` or an index read, as in
  `1 in map[int]Res{1 = Res{7}}`, is dropped at the end of its expression; it
  was never dropped.
- A borrowed element of a map literal is cloned through the map's allocator,
  including a declaration's `via` provider, as a dynamic-array literal's is; it
  used the default allocator.
- A variadic call with a `..` spread releases its pack's stack storage at the
  end of its full expression, so calling it in a long loop no longer overflows
  the stack. A managed pack without a spread keeps its cleanup flags in the
  entry block.
- Converting a pointer that is nil at run time to `dyn I` yields the nil view:
  it compares equal to `nil`, and a slot call through it panics. The view kept
  the concrete witness, so the call ran the method on a null receiver.
- A variant constructor of a union larger than 4096 bytes, taken as a
  procedure value as in `construct := Value.big;`, returns through caller
  storage like any large result; it failed with `L0403`.
- Extracting a value larger than 4096 bytes from an `any_view`, with
  `view.(T)` or `view.as(T)`, builds; it loaded the payload as an LLVM
  aggregate and failed with `L0403`.
- Sorting elements larger than 4096 bytes, with `.sort()` or
  `slice.sort_by`, and using such a key in a map, pass each element or key to
  the `<`, comparator, `hash` or `==` procedure as that procedure expects;
  sorting crashed with an access violation, and a large key with its own `hash`
  failed with `L0403`.
- Hashing a fixed array larger than 4096 bytes, as `key.hash(seed)` or as a
  map key, builds; it read the array as an LLVM aggregate and failed with
  `L0403`.
- A generated clone or drop of a `@(packed)` struct loads and stores its
  fields, and the elements of its array fields, with `align 1`; the emitted
  LLVM promised each field type's alignment.
- Default formatting of a `@(packed)` struct passes each byte-aligned field
  to its formatter as an aligned copy, and reads an `@(initialized)` count
  with `align 1`; the emitted LLVM promised the field type's alignment.
- Viewing a `string` or `[dynamic]T` field of a `@(packed)` struct as a
  `string_view` or `[]T` reads its header with `align 1`; the emitted LLVM
  promised the header's natural alignment.
- `==` on a struct that is both `@(packed)` and `@(align=N)` compares only the
  live prefix of an `@(initialized)` array, as on other structs, and builds
  when a field is larger than 4096 bytes; it compared discarded capacity, and
  the large case failed with `L0403`.
- `unsafe.transmute` between two types larger than 4096 bytes, such as
  `[1024]u64` to `[2048]u32`, builds; it stored the source's address as an
  aggregate and failed with `L0403`.
- `unsafe.transmute` between a pointer and a non-integer type of the same
  size, such as `[8]u8` or `f64`, builds; it emitted an invalid `ptrtoint` or
  `inttoptr` and failed with `L0403`.
- A call inside a parameter default, as in `b: int = identity(a)`, reads the
  parameters to the default's left; the build failed with `L0403`. A written
  argument no longer reads the parameter a call has just bound, so
  `return countdown(a + 1, a);` inside `countdown` passes its own `a`, not
  `a + 1`.
- A `foreach` whose only `$` bindings are inside a group, as in
  `foreach (($first, $second) in PAIRS)`, expands at compile time; it ran as
  a runtime loop, so `static_assert(first == 7)` reported `L0341`.
- Named arguments to an overloaded group or a method, as in
  `group(second = f(), first = g())`, are evaluated in written order, then
  the omitted defaults; they ran in parameter order.
- An omitted `$` argument whose parameter type is itself generic, as in
  `identity :: proc($N: $I = 3) -> I` called as `identity()`, binds that type
  from its default; it reported `L0437`.
- A generic method in a generic `impl` whose `where` bound names its own
  parameters, as in `echo :: proc(self, value: $U) -> U where size_of(U) > 0`,
  is checked when a call instantiates it; the block's instantiation reported
  `L0315` for `U`.
- A call returning `inout T`, and a user `operator([])` returning one, are
  places in compile-time evaluation too, so `pick(inout x) = 9;` can be folded;
  it reported `L0341`.
- Indexing a value with a user `operator([])` during compile-time evaluation
  calls the operator, with every index; it read the operand's fields instead.
- A multiple assignment that inserts several keys into one map, as in
  `m[1], m[2] = 10, 20;`, keeps every write when evaluated at compile time; only
  the last survived.
- `@(require_results)` on an associated or method procedure group applies to
  calls through it, such as `Box.group(1)`, as it did for a free group.
- A variadic spread is evaluated before the default of a fixed parameter it
  skips, as in `use(..spread())` for
  `use :: proc(first: int = mark(1), rest: ..int)`.
- A compile-time `foreach` over a range whose high endpoint is far below its
  low one runs no iterations; it ran when the distance did not fit an `i64`.
- A map literal evaluated at compile time evaluates each entry's key before
  its value, as at run time.
- `key in m` evaluates the key before the map.
- A call of a procedure literal inside parentheses, as in
  `(proc() -> int { return 7; }())`, parses; it reported `L0219`.
- A trailing comma after an untyped receiver, as in `proc(self,)`, parses; it
  reported `L0237`.
- A map literal keeps each constant key's value separate for borrow checking,
  so reading `values[1]` of `map[int]^int{1 = incoming, 2 = &local}` no longer
  counts as borrowing `local`.
- `&p.pointer.value` is accepted when `pointer` is a field of a packed struct:
  the address is in the pointer's target, not the packed record. Elements of an
  array in a packed struct are loaded and stored unaligned, and an `any_view`
  of an unaligned packed place views an aligned copy.
- A fixed-array literal accepts designated elements by index and index range,
  as in `[?]string{0 = "Raven", 3..=5 = "Frog"}`, after any positional ones;
  omitted elements are zero. They reported `L0372`.
- An index or slice bound wider than 64 bits into a slice, dynamic array, or
  string is checked at its full width: a `u128` index of 2^64 panics instead of
  reading element 0.
- A floating literal converted to `f32` or `f16` rounds its exact decimal value
  once: `f32(1.0000000596046448)` is the next float above 1.0, not 1.0. An
  unfixed expression such as `16777217.0 - 16777216.0` is computed before an
  `f32` destination rounds it, giving 1.0 rather than 0.
- A compound assignment such as `box[i] += v` on a type with
  `operator([])` and `operator([]=)` but no `inout` index reads through the
  one and writes through the other, evaluating the receiver and indices once.
  It reported `L0419`.
- A required result bound in a selected `when` branch and read after it is
  accepted; it reported `L0698` before the read was checked.
- A destructured file-scope, `static`, or `thread_local` binding starts with
  its field of the constant record and is initialised once: `a, b := Pair{1, 2}`
  at file scope gave both zero, and a local `a, b: static = ...` was rebuilt on
  every call.
- A local `static` or `thread_local` initializer is evaluated at compile time,
  as a file-scope one is, so `n: static int = answer();` works. It reported
  `L0506`; a run-time initializer now says what has no compile-time value.
- A `_` record field is unnamed padding that keeps its storage, as grammar.md
  "Records" says: `struct { first: u8, _: [7]u8, last: u8 }` is 9 bytes with
  `last` at offset 8. The field was dropped from the layout. Positional
  literals, destructuring, and `foreach` patterns skip it.
- A cycle through a qualified associated constant, as in
  `impl Item { Count :: Item.Count; }`, reports `L0324`. It was accepted, and
  using the constant failed in the backend with `L0405`.
- A constant array, struct, or union converts to its own type and between a
  distinct type and its underlying one, as in `Wrapped(BASE)` and
  `Choice(CHOSEN)`. They reported `L0373`.
- An explicit conversion of a typed integer constant keeps its low bits, as at
  run time: `u8(i32(300))` is 44. It reported `L0373`. An unfixed constant
  such as `u8(300)` must still fit.
- `a == b` with `a: ^mut T` and `b: ^T`, and `a if flag else b`, weaken the
  mutable pointer to `^T` (design.md "Comparison operators"). They reported
  `L0354`.
- A user `operator([:])` gives its endpoints their expected type, so
  `box[.Start:.End]` resolves the implicit selectors. It reported `L0385`.
- A built-in index may be a rune, as in `xs[index]` for `index: rune`
  (design.md "Fixed arrays"). It reported `L0362`.
- A field, an index, or a built-in method applied to a parenthesized
  `or_return`, as in `(items() or_return).len()`, reads the payload. It used to
  emit a nil check on the carrier itself, and LLVM rejected the IR.
- `nil` passed where a generic parameter must infer its type, as in `f(nil)`
  for `f :: proc(x: $T)`, says `nil` has no type to infer it from, instead of
  "`$T` is not bound here" in an instance named `f(<invalid>)`.
- A file-scope `when` condition that names a type only through an anonymous
  record's field, as in `size_of((a: Later))`, waits for the branch declaring
  it instead of reporting the name unknown.
- A diagnostic on a line that is not valid UTF-8 shows each run of bad bytes as
  U+FFFD instead of echoing them, so diagnostics are always UTF-8 text.
- A temporary made in an operand that may not run (the right of `&&` or `||`,
  a conditional expression's arm, an `or_else` fallback) is dropped only when
  it was made. `count == 5 && name() == "x"` released a `string` that was never
  written when `count` was not 5, and crashed.
- A program can import both `core:fs` and `core:thread`: the two declared
  `CloseHandle` with different types, which failed with `L0600`.

- Provider lifetime checks follow nested and recursive record/container types
  without dropping dependencies beyond eight levels. Handles remain usable
  after moving a provider or resetting it with `free_all`.
- Allocations preserve the borrows stored in their pointees, including through
  helper procedures and `try_new_clone`, while retaining field precision and
  the allocation-base provenance needed by checked `free`.
- Foreign ABI checks reuse completed type checks within a traversal, avoiding
  exponential work on shared record types while preserving cycle handling and
  deferred signatures.
- Fixed arrays with copy hooks generate linear-size failure cleanup instead of
  quadratic cleanup, avoiding compiler stalls on large arrays.
- Invalid index conversions stop before bounds checking, avoiding cascading
  diagnostics. Generic field errors include every instantiation's context,
  repeated causes print once, value arguments use readable spellings, and long
  instantiation names are abbreviated.
- The terminal contract now specifies control-character values for Ctrl+letter
  keys, with regressions for Ctrl+C, Ctrl+I, and Ctrl+M.
- `path.volume` includes the server and share in extended UNC roots, so
  `base` and `directory` stop at the share and `fs.create_directories` begins
  below it. Extended paths remain unchanged by `clean`.
- Windows path errors 161 and 267 now normalize to `Invalid_Path` consistently
  in process and filesystem operations, retaining their native error numbers.
- A bare payload variant passed to a call that is itself being called, as in
  `pick(.io)(3)`, is rejected (`L0425`) as it is anywhere else; it compiled to
  a wrong value.
- A plain value read out of a container backed by a local arena, such as
  `return ys[0];` for a `[dynamic]int`, can be returned directly; it was
  rejected (`L0592`) as if it were backed by the arena, while the same value
  bound to a local first was accepted.
- The runtime objects `lokec` caches beside itself are rebuilt when the C
  build that made them changes, such as a new `LOKE_CLANG`, a reinstalled
  clang, or different MSVC or Windows SDK headers; they used to be reused
  whenever they were newer than the runtime sources.
- Several builds running at once after the runtime changed no longer fail at
  the link with `could not open .../runtime/prebuilt/.../alloc.o`: each
  runtime build keeps its own cached set, which is never replaced while
  another build may read it. The old `runtime/prebuilt/<mode>` directories are
  no longer used and can be deleted.
- A deferred `drop(arena)` or `free_all(arena.allocator())` is checked at each
  exit with the owners live at that exit. An owner of the region still live at
  one exit was missed when another exit, such as an early `return` after
  `drop(xs)`, had it dead; the reset is now reported (`L0537`).
- A procedure whose allocator-region facts take many passes to settle, such as
  a loop assigning a long chain of allocator handles in reverse order, keeps
  one analysis graph in memory instead of one per pass: a 128-handle chain
  used 100 MB of scratch and now uses under 1 MB.
- Tutorial examples reject negative time components and report overflowing
  expense totals as input errors. The command-line tutorial accepts long
  category names without panicking; its output now uses one space between
  names and amounts. Checked examples cover these cases and integer limits.
- A variable or composite literal whose type's layout is past the maximum
  size, such as `c: [9223372036854775807]int;`, is an error (`L0364`) where it
  is written; it was accepted, or with `= {}` never finished compiling.
- A zero value of a large array is written whole: a global
  `buffer: [16777216]u8;` compiles in a fraction of a second instead of 44, and
  a local `a := [1000000000]int{1};` compiles instead of crashing the compiler.
  A literal too large to fold is built at run time.
- An instance that two crossed generic `impl` blocks both apply to is valid
  while their shared member is not called; it used to be rejected as soon as
  the instance existed.
- A more specialized generic `impl` block supplies its member even when it is
  registered after the instance exists, as a `when` block can be; the
  general block's member is dropped from that instance, body unchecked.
- `lokec` no longer keeps a CPU core busy while it waits for clang, so several
  builds run side by side finish sooner instead of starving each other.
- A diagnostic whose span runs past its first line, such as a `switch` missing
  a case, no longer underlines a trailing `//` comment on that line.
- A generic record instance first reached by a hypothetical check, such as an
  overload member whose signature names it, keeps its field errors: a later use
  reports them, instead of the compiler crashing or failing internally.
- A generic `impl` subject with a nested pattern, as in `impl Box([]$E)` or
  `impl Box(Box($E))`, applies to the instances it matches; it applied to none.
  A name bound twice, as in `impl Pair($T, $T)`, needs both arguments equal.
- A method whose receiver shares a parameter group with a generic parameter,
  as in `proc(self, value: $U)` or `proc(self, values: ..$U)`, is callable; the
  receiver used to be matched against `$U`.

- A local read in the declaration that introduces it, as in `x := x + 1;`, is
  an error (`L0500`) instead of reaching the backend as an internal failure.
- A compile-time call of a procedure whose body has errors reports that the
  body has errors (`L0344`) instead of an internal failure. This includes a
  `where` or interface predicate, which no longer runs such a body even when the
  errors are in a branch it would not take.
- A constant whose initializer reported an error, such as a literal naming a
  field the record lacks, is not evaluated, instead of failing internally.

- A diagnostic names a file relative to the working directory, with `/`, when
  the program is a directory or a note points into `base:` or `core:`; it used
  to print the whole path, mixing `/` and `\`.
- Inserting a `string_view` key into a `map[string]V` says that an inserted
  key must be an owned `string`, and suggests `.copy()`; it used to report a
  failed lookup.
- A case label that fails to parse, such as `case ..< 0:`, is one diagnostic;
  it used to be six, including a missing `return` for the enclosing procedure.

### Documentation

- design.md "Types with no zero value" names the **non-null types**: the
  references, which are borrows, and the owning handles `box(T)` and
  `shared(T)`, which are owners. It no longer calls `shared(T)` a reference,
  and the `Option` niche in "Representation" now cites the list that names
  `box(T)`.
- The `greeting` and `keys` examples declare a fallible `main` and exit with
  status 1 when they report a failure; they used to exit 0. Examples, the
  command-line tutorial, and the standard library name a `case .err(...)`
  binding `error` rather than after the success value it is not.
- [Language specification](docs/design.md) corrects mutable slice/map-pointer syntax,
  recoverable map allocation, capture initialization, unsigned checked arithmetic,
  and the status of grapheme support. Shortens repeated examples and explanations,
  clarifies `for` versus `switch` membership syntax, and completes the fallible
  operator ownership table.
- [Compiler architecture](docs/compiler-architecture.md) is shorter and organized
  around the pipeline, semantic contracts, source map, and contributor workflow,
  followed by the session APIs. Corrects package boundaries and tool-dependent
  test coverage, and adds the missing query/overlay files to the source map.
- [Design rationale](docs/comments.md) is organized around a topic index and shorter
  explanations of current choices. Cuts obsolete migration inventories and
  resolved implementation reports; corrects slicing, UTF-8 boundaries, cleanup,
  allocation, and switch rationale. The spec and container tutorial also clarify
  raw byte offsets and explicit mutable slicing.
- [Contributor instructions](AGENTS.md) scope coordinated updates and regression
  tests to behavior changes, define documentation checks, and clarify compiler
  rebuilds and local full-gate use. Detailed test commands move to
  [Testing and verification](docs/compiler-architecture.md#testing-and-verification).
- [Standard library](docs/standard-library.md) adds a task index and usage examples,
  corrects UTF-8 byte-search boundaries, allocator selection, resource
  lifecycles, package ordering, finite-float round trips, and fallible string
  allocation descriptions. Rationale, compiler support, testing guidance, and
  planned APIs move to their owning documents.
- [Releasing](docs/releasing.md) uses one version-selection table and a shorter
  checklist. Shared compatibility rules explicitly apply to current releases;
  failed workflows distinguish retries from unpublished source fixes, and
  published tags remain immutable.
- Removed separate language-generation labels from the specification, guides,
  roadmap, and source comments. Releases identify the specification at their
  own tag; runtime ABI versioning is unchanged.
- [readme.md](readme.md) now leads with installation and a checked first
  program. Detailed compiler options and C-host linking instructions live in
  [compiler-guide.md](docs/compiler-guide.md). Collection overrides and executable
  location are clarified, and the library overview links to the full API docs.
  Release bundles include the Markdown documentation and tutorials, and the
  release verification checks their local document links.
- The [tutorials](tutorials/README.md) explain non-null references and omitted
  fields that have no zero value, document nullable C pointers and their
  `Option` ABI, and repair the initialization cross-reference. Checked examples
  cover required reference fields, optional fields, and nullable C results.
- [comments.md](docs/comments.md#signed-shifts-stay-bit-operations) records why
  signed `<<` stays modular rather than checked, and
  [design.md](docs/design.md#integer-operators) now says `x<<1` equals `x*2` only
  when the product fits.
- [open-questions.md](docs/design-review-2026-10-31.md#open-items-from-the-2026-10-03-review)
  records a language-design review with prioritized proposals, compiler probes,
  and tradeoffs for ownership, safety, expressiveness, performance, and syntax.
- [design.md](docs/design.md#distinct-types) states that a distinct type keeps its
  underlying type's comparisons (`==`, `!=`, `<`, `<=`, `>`, `>=`) while
  inheriting no other operator, as the compiler already behaved; arithmetic
  still needs `delegate` or a forwarding overload. A procedure constant ends at
  its body's `}`, so calling the literal in place is written
  `VALUE :: (proc() -> int { return 7; })();` ([grammar.md](docs/grammar.md#declarations)).
- [design.md](docs/design.md) qualifies ownership and last-use transfer summaries,
  groups argument modes under parameter semantics, and makes copy-cost warnings
  explicitly optional. It distinguishes parameter storage from carried borrows
  and procedure-type effects from inferred global writes.
- [comments.md](docs/comments.md) separates current rationale from design history and
  compiler notes, explains borrow-checking terms, and corrects stale pointer,
  map, and `Option` descriptions. Callable proposals are in
  [open-questions.md](docs/open-questions.md).
- Stale open questions are removed or corrected against the current compiler
  and tutorials. The completed compiler audit is recorded in
  [comments.md](docs/comments.md#compiler-architecture-audit-2026-09-28), with its
  regression citations updated.
- [tutorials/](tutorials/README.md): nine pages that teach Loke from installing
  it to a program in several packages and a call into C. The test suite builds
  and runs every program on them and checks what the page says it prints.
- A release attaches `perf.json`: compile time, compiler memory, and executable
  size for every example, and the run time of the programs in `bench/`.
  `perf.ps1` produces it and compares it with an earlier one.
- [releasing.md](docs/releasing.md) states what a version promises before and
  after 1.0, where upgrade notes go, and the release checklist.

## [0.7.1] - 2026-09-27

The first published release: the language specified by
[design.md](docs/design.md) and [grammar.md](docs/grammar.md), implemented by `lokec` with
no open entries in [known-gaps.md](docs/known-gaps.md).

### Language

- Value semantics with visible ownership: strings, dynamic arrays, and maps are
  managed values with language-defined copy, move, and cleanup, and a copy that
  may allocate is written, never implied.
- Borrows, lifetimes, and places checked by the compiler, without Rust-style
  complete memory safety; explicit `unsafe` marks the trust boundary.
- Records, enums, unions, and methods; operators and indexing defined by
  records; interfaces used both as generic bounds and as erased `dyn` views.
- Monomorphized generics with `where` bounds, compile-time execution, and
  conditional compilation, in place of a preprocessor or macro system.
- Errors as values with `or_return`, `or_else`, and optional-ok, plus panics
  with unwinding.
- Allocators and regions, threads and atomics with a defined memory model, SIMD
  vectors, and C interoperability through the C ABI and C-compatible types.

### Compiler

- `lokec` checks a program or a package directory and builds an executable or
  object through LLVM IR and Clang, at five optimization levels (`-opt=none` to
  `-opt=aggressive`).
- Package imports, `-collection name=path` roots, foreign imports including
  NASM `.asm` sources, `-emit-ll`, `-check-layout`, and `-print-toolchain`.
- Diagnostics with stable codes (`L0001` onwards) and source spans.

### Standard library

- `base:` `runtime`, `meta`, and `interfaces`.
- `core:` `mem`, `unsafe`, `sync`, `simd`, `thread`, `fmt`, `strconv`,
  `strings`, `cstrings`, `encoding/utf16`, `endian`, `math`, `slice`,
  `container`, `log`, `io`, `path`, `fs`, `term`, and `os`, specified in
  [standard-library.md](docs/standard-library.md).

### Platform and limits

- Windows x64 only. Building programs needs LLVM/Clang and the MSVC build tools
  with the Windows SDK; building `lokec` itself needs Odin `dev-2025-09`.
- The release is a zip of `lokec.exe` with the `base/`, `core/`, `runtime/`,
  and `examples/` trees it finds beside itself; unzip it anywhere.
- Not yet available: a package manager, a language server, debug information,
  and Linux or macOS targets ([future-plans.md](docs/future-plans.md)).
