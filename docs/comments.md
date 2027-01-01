# Differences from Odin and design motivations

This non-normative document explains Loke's design decisions and tradeoffs,
for the language, its standard library, and the compiler's internals.
[design.md](design.md) defines the language, [grammar.md](grammar.md) its syntax,
and [open-questions.md](open-questions.md) the unresolved choices. API contracts
belong in [standard-library.md](standard-library.md); release history is in
[CHANGELOG.md](../CHANGELOG.md).

| Topic | Start here |
| --- | --- |
| Ownership and cleanup | [Borrow checking](#local-borrow-checking), [assignment](#value-semantic-assignment), [panics](#panics-run-lexical-cleanup) |
| Types and errors | [Zeros](#zeros-that-are-values), [records](#structs-declare-parentheses-describe), [fallibility](#typed-fallibility) |
| Procedures and callbacks | [Methods](#methods-interfaces-and-operator-overloading), [captures](#capture-literals), [callable views](#borrowed-callable-views) |
| Concurrency | [Threads](#threads-the-language-can-start), [`parallel` blocks](#tasks-that-borrow-joined-by-their-block), [pools](#pools-that-help-at-joins), [channels](#channels-end-by-ownership) |
| Compilation and configuration | [Compile time](#one-language-at-compile-time), [providers](#build-selected-services-and-explicit-runtime-state) |
| Simpler language surface | [Removed or narrowed features](#removed-or-narrowed-features) |
| Values and operations | [Overflow](#integer-overflow-panics), [slicing](#mutable-slicing-is-written-amut-lohi), [text](#slicing-text-keeps-its-panic) |
| Syntax and layout | [Syntax choices](#changed-syntax), [formatter](#formatting) |
| Library and compiler decisions | [Library APIs](#standard-library-api-choices) (files, random numbers, time, JSON), [compiler design](#compiler-design-choices) |

## Added features compared to Odin

### Local borrow checking

The procedure-local checker catches invalidated views and escaping local
borrows without lifetime annotations. Inferred [result contracts](design.md#procedure-result-contracts)
track which arguments or allocator regions a result depends on, including the
field carrying a borrow. That gives ordinary code useful precision without a
whole-program lifetime type system.

Inferred callback types preserve those contracts. A written `proc(...) -> T`
type erases them and uses conservative dependencies instead; converting back
cannot recover precision. Raw pointers, foreign calls, stored borrows, and
cross-thread lifetimes still require programmer discipline.

Lifecycle and formatting hooks contribute to [global write effects](design.md#global-write-effects):
cleanup may legitimately restore global state, but must not invalidate a live
borrow. Copy hooks cannot write globals because copies can be inserted or
elided in many contexts and their count is unspecified.

The read effect beside it exists because a callee naming a global it was also
given `^mut` to breaks the one rule as surely as a write does: the caller's
exclusive borrow is not exclusive during the call, and `noalias` on a `^mut T`
parameter would be a false promise. It conflicts only with a mutable borrow, since
reads coexist with read-only ones, which leaves the common shape of a global
table viewed by a caller and consulted by a callee untouched. It shares the write
effect's per-global granularity rather than tracking fields, so `&mut g.a` beside a
callee reading `g.b` is rejected: an effect with paths would have to follow them
through every call, for a pattern that splits into two globals. A copy hook, which
may not write, may still read, so unlike writes its effect has to count at copy
sites; since a copy's count is unspecified, a site counts even where last-use
transfer may remove the copy, rather than letting an optimization decide whether
a program compiles.

A result's [region provenance](design.md#allocator-regions-and-region-provenance)
follows the callee's body, not its signature: an allocator a constructor takes
but never uses backs nothing, so resetting it while the result is live is
accepted. The signature reading would let a constructor start using its
allocator without its callers changing, but it rejects programs that are
safe, and the checker already infers the rest of the result contract from the
body. A call it cannot follow keeps the signature reading.

The [chosen-places minimum](design.md#minimum-provenance-precision) counts
places per storage. A pointer chosen among fields of two records, as
`cur := &mut left.count if flag else &mut right.total`, should not lose
precision in one record because of choices made in the other; counted
together, whether a write to `left` is accepted would depend on how many
places of `right` the pointer may also point at. The limit exists to keep the
loans and accesses a borrow through the pointer makes few, so a total of 64
still bounds them when a pointer is chosen among many storages.

The guarantee does not keep the storages apart: a pointer that may point into
`s` or `t` is taken to point at each of its places in both, so after
`q := &mut s.a if flag else &mut t.e`, a write to `t.a` may be rejected.
Which storage a carrier names is known only once the borrow analysis solves
the body, while its places are recorded as the body is walked. Keeping them
apart would make every loan in that solve carry the places it is at, a cost
for every body, for a case that choosing within one storage, or borrowing each
storage separately, avoids. As with the other budgets, the rejection names the
limit and says the borrow *may* cover the place.

For the same reason a range sliced through a pointer, as `p^[mut 0:2]`, is not
one of the [fresh borrows of a range](design.md#weakening-and-reborrows) whose
constant elements are apart: it reborrows the pointer, a loan whose storage only
the solve knows, so the view records no start. Indexing through the pointer,
`&mut p^[0]` beside `p^[1]`, already keeps the elements apart, since each is a
place of its own. A slice literal does count as fresh: its hidden array is
reached by nothing but the slice, as a named array is reached only by its name.

### Splitting a mutable slice is compiler-known

Two runtime slice ranges conservatively overlap, so after
`left := xs[mut :mid]` the source is suspended and `xs[mut mid:]` is
rejected. Most algorithms never need both halves at once: a recursive merge
sort ends each half's reborrow before the next, and its merge reads both
halves through read-only views. Handing each half to its own task does need
both.

[Splitting a mutable slice](standard-library.md#splitting-a-mutable-slice) is built into
the compiler, as `swap` is, because a library cannot write it. Written with
`unsafe.raw_data`, its halves carry no provenance, so appending to the owner or
writing through `xs` while they are live is accepted: a use after reallocation
the checker cannot see. Written with checked slicing, its body needs the two
simultaneous reborrows it is meant to provide. The compiler's form is one bounds
check, two slice headers, and a result whose two fields are one mutable
reborrow of `xs`, so the halves themselves need no disjointness relation: that
reborrow keeps `xs` suspended until both halves are finished, and writes through
the halves do not conflict, since suspension constrains uses of the source and not
of its reborrows. [Chunks of a mutable slice](standard-library.md#chunks-of-a-mutable-slice)
extends this to the data-parallel case.

A borrow of a place inside a half or a chunk, such as `&mut left[0]`, does need
one. It is checked by place, against every carrier that views the same storage,
and both halves and every chunk view it. The checker first told such a borrow
apart only from a later chunk bound to the same loop name, which left a copy of
a chunk, a chunk of a chunk, and the other half of a split conflicting with it.
It now records which part a value is in on the value: a half or a chunk is
marked where it is made, and its copies, the views taken inside it, and the
borrows of places in it carry the mark. Two values in different parts of one
split or one traversal are apart whatever names reach them, and nothing is
known, or assumed, about two splits or two traversals of the same storage,
which the suspended source rules out.

Two mutable views whose elements interleave, such as the top and bottom rows of
a column-major [`core:math/dense`](standard-library.md#coremathdense) matrix,
have no such split, since neither's elements all come before the other's.
Checking them apart would be a new kind of borrow, over strided index sets,
in every rule that compares places, for one shape of one library's problem.
It was declined. A blocked algorithm that updates two row blocks indexes both
through the one view that holds them, as the package's own factorizations do,
or copies the smaller into a panel; the left and right columns split.

### An atomic retains what it stores

An `Atomic(^T)` is the one place checked code writes a pointer through a
read-only borrow, and [retention](design.md#retaining-a-borrow) once looked
only where a write could land: an `inout` parameter or a mutable carrier. So an
atomic operation recorded nothing of the pointer it stored, a `static` atomic
kept the address of a local, and `load` returned a pointer that borrowed
nothing. Requiring whatever an atomic stores to outlive the process would have
closed that, but an atomic that lives in a frame and publishes pointers to
that frame's data to the tasks of one `parallel` block is ordinary code.
Instead the compiler follows a storing operation as the assignment it is and a
load as a read, and an atomic that can hold a borrow is a destination through
`^T` as a plain record is through `^mut T`. The operations still conflict with
no other access: only what they keep is tracked.

A `thread.Mutex(T)` is not covered. Its guard reaches the value through a
`rawptr`, so a store through the guard is checked against the guard and not
against the mutex it names ([Known gaps](known-gaps.md#gaps)).

### One temporary-lifetime rule

How long a temporary lives once depended on what viewed it: a slice literal's
backing array lived until its scope ended, a temporary erased into a local
`any_view`, a view type since removed, did so only when its lifecycle was
trivial, and a capture literal
stored straight into a `dyn proc` local ended with its statement and made the
next call an error. The [one rule](design.md#temporaries-and-procedure-boundaries)
is C++'s and Rust's for a reference a declaration binds: a temporary that a
local's value borrows along a syntactic path lives until the block ends, and
is dropped there with the locals.

The path is syntactic so that when a drop hook runs never depends on what the
borrow checker infers; a reader sees the extension in the statement itself.
Calls end the path because a call's result says what it borrows only through
an inferred contract, and keeping every argument alive in case the result
borrows it would delay drops that nothing needs. A literal's fields do not
extend either, though Rust's do: they can be added later without breaking a
program.

Loke goes one step past C++ and Rust and extends through an assignment to a
whole local too. The temporary still ends with the block holding the
assignment, and a statement runs once per entry to its block, so the storage
stays bounded; a `for` update and a deferred statement, which rerun in one
scope, are the exceptions. That keeps assigning a fresh slice literal to an
existing local working as it did. The cost is that a managed
temporary bound this way drops at the end of the block rather than of its
statement, the drop a named local would have had.

A `dyn` conversion of a pointer is on the path though it is written as a call.
`(dyn Show)(&Item{7})` adds a witness to the pointer and borrows nothing of
its own, so ending the path there would make the erased spelling of
`p := &Item{7}` the one that fails on its next line, and the reader sees the
`&` in the statement either way. The specification once answered both ways:
[Borrowed dynamic interface values](design.md#borrowed-dynamic-interface-values)
gave a view of a temporary its expression only, while the list of extending
paths named the conversion. The compiler followed the first, for `dyn I` and
for a `dyn proc` made from a pointer.

### Threads the language can start

`core:thread` moves an argument into a new thread and checks its borrows with
`@(escape=static)`. Static text can travel; a slice of a local cannot. Several
arguments travel as one record, avoiding untyped callback state.

`Mutex(T)` owns its protected value, and its guard lends an `inout` result.
Keeping lock and data together makes the borrow follow the lock's lifetime.
The guard is `@(thread_affine)` because the system lock must be released by
the thread that took it; a guard handed to another thread would unlock there.
Dropping an unjoined thread joins it, so the thread cannot outlive its handle.

The global-write warning catches spawned entries that write shared globals.
It is a warning because it cannot establish whether the writes happen only
before spawning or after joining. The [memory model](design.md#concurrency-and-the-memory-model)
defines the synchronization guarantees.

The warning and the checks on what a thread receives key on
[`@(cross_thread)`](design.md#cross_thread), not on the name `thread.spawn`,
so a wrapper or executor a program writes is checked by declaring the same
parameters. The attribute is part of the procedure type, as an escape level
is: a fact kept only on the declaration would let a call through a procedure
value skip the checks it promised. A trampoline entry that calls a procedure
value it received, itself or through helpers it hands the value to, is not
warned about for that call, since the procedure is the one its caller passed,
and that crossing call is reported. Following the value takes a second
whole-program summary of which parameters each body calls; the write effect
itself keeps the plain union, which borrow checking needs. Within a body the
value is followed through its parameters and locals by what each is assigned,
without regard to order: a variable assigned a named procedure anywhere may
run it, and one written any other way may run anything, so reassigning the
received value, even through `inout`, cannot hide a writer. A first version
instead skipped every `spawn` in a body with a `@(cross_thread)` parameter,
which also hid an entry the wrapper named itself.

`Atomic` and `Mutex` keep `value` public so that a caller owning one outright,
before spawning or after joining, pays for no synchronization.
[`@(synchronized)`](design.md#synchronized) keeps that access from reaching a
borrowed one, where an atomic operation through another read-only loan may be
writing it. It is an attribute, not a list of types, so `Monitor` and
`Channel` needed no compiler change.

On a variable the attribute also takes it out of what a call counts as writing
or reading ([Global write effects](design.md#global-write-effects)). The package
already vouches that another thread may hold a view of the variable while this
one takes its own, so a callee taking one on the same thread adds no access the
vouching does not cover, and holding the two apart rejected programs for nothing.
The case that showed it was a logging sink passing each record on to the
standard logger: `Sink.write` is a `dyn` slot, so the call through the logger
may reach the sink itself, which takes a second `&mut` of the standard logger's
storage while the first is in use. That storage has no fields, and the only way
around the check was an address stripped of provenance through `rawptr`, which
states less than the attribute does. What one body does to the variable by name
is still checked: there the package is reading its own code, and the ordinary
rule costs nothing. A copy hook still may not write one, since that rule is about
how many copies run, not about borrows.

The exemption stops at storage the variable owns. A package's lock orders the
accesses of different threads; it cannot keep a slice of a synchronized dynamic
array valid across a call, on the same thread and under the same lock, that
shrinks or grows the array. Before, such a call was accepted and the slice read
released memory. So a call that may write the variable still ends a borrow of a
managed part of it or of anything inside one. The test is the borrowed place's
type and not the variable's: a pointer to the whole of a record that holds a
buffer reaches the buffer, so it is ended, while one to a counter beside the
buffer is not. That keeps what the exemption was added for, since the standard
logger has no fields and the published provider is a view. A sink that keeps a
buffer in a synchronized variable and is reached again through its own handle
is rejected, and should be: the second handle may reallocate the buffer the
first is writing. Storage a pointer or view in the variable names is not the
variable's to release, and stays vouched for. Refusing the exemption to every
variable of a managed type would be simpler and would reject the counter too.

### Foreign threads attach as they enter

A thread Loke did not start, such as an audio library's device thread, calls
Loke only through a procedure with a foreign calling convention, and each of
those already has an entry guard that sets the floating-point environment. The
guard also attaches the thread, so code on such a thread needs no setup call,
and an object build's host needs none either.

A public `thread.attach()` for Loke code was the alternative, and it had two
problems. Attaching cleared the thread's chain of unwind frames, so attaching
inside a procedure that had already registered a cleanup lost that cleanup,
as did attaching again in a callback on an attached thread. Detaching drops
every managed `thread_local`, so a Loke procedure that called it while a borrow
of one was live would end the value under the borrow, which the borrow checker
cannot see. Attaching is instead idempotent and automatic. Detaching stays a
runtime entry for foreign code, which runs outside every Loke call. While
detach runs the drops, the thread is marked as detaching, so a drop that calls
back into Loke through C neither attaches it again nor drops twice.

A thread that is never detached keeps its `thread_local` values until the
process ends, as one ended by `os.exit` does. Detaching automatically at
thread exit would need a fiber-local storage callback, and Windows runs those
during thread teardown, where a drop that waits on another thread can
deadlock.

A thread's first attach also finishes its `thread_local` storage. A `[]mut`
literal in a `thread_local` initializer has an array per thread, and a view
of it needs that thread's own array's address, which no TLS template can hold:
the loader copies the template unchanged, and no relocation names "this
thread's copy". The template holds null, and the program's
`loke_rt_v1_program_tls_init` stores the addresses. Attaching runs it once per
thread, not again after a detach, since the program may have reassigned the
view by then. A TLS callback would run it without the attach, but not on a
thread that existed before an object build's host loaded the DLL holding it,
and lazy setup at each access would test a flag on every use of such a
variable.

### Waiting on a condition, not a signal

A condition variable asks for three things at every use: a loop around the
wait that checks the condition again, an unlock and sleep that happen as one
step, and a notification after every change the condition depends on.
Forgetting the loop acts on a spurious wakeup, and forgetting a notification
leaves a waiter asleep, often only under load.
[`Monitor(T)`](standard-library.md#monitors) packages all three: `lock_when`
takes the condition and owns the loop and the sleep, and dropping a guard on
which `get` was called notifies. There is no notification to forget, only the
condition's own obligations, which stay the caller's: read-only access does
not prove that the condition is repeatable or that every input to it changes
under the lock, and a purity effect to prove it is not justified without
evidence.

`get` marks the guard changed whether or not the caller writes, because the
`inout` result it lends can be written anywhere. Waking every waiter on each
change is the initial cost: each checks its condition and most sleep again.
Targeted wakeups are a [later extension](design-review-2026-10-31.md#later-concurrency-extensions)
that must still wake every waiter whose condition may have become true.

A guard's drop releases the lock, but it does not say that no one will change
the state again, so a monitor needs an explicit termination transition or
`close`. That keeps the monitor apart from channels, where dropping the last
endpoint on a side does say a peer has gone. `close` ends only waits whose
condition is false: a waiter whose condition still holds gets its guard, so a
closed monitor can be drained, and a loop that must stop also reads a state
such as `stopping`.

### Tasks that borrow, joined by their block

A [`parallel` block](design.md#structured-concurrency) answers one problem:
letting threads work on the caller's data, such as two halves of a slice,
without copying it to the heap or proving a lifetime by hand. A task joined
before its block ends is a call that lasts longer, so the borrow checker
already knows what it may touch. Odin leaves this to `thread.create` and the
programmer; Rust's scoped threads solve it with a closure, `Send` and `Sync`,
and lifetimes on the scope.

**Lexical joins, not handles.** The join belongs to the block, which cannot be
named, stored, or forgotten. A join a handle's drop performed would be skipped
by `unsafe.forget` or by storing the handle, and every borrow a task holds
would then outlive its storage. A helper cannot receive the scope either: that
would need a contract for what the helper may lend to its caller's tasks. A
helper opens its own block, and a long-lived server puts its block in `main`.
The cost is that results come back through locals declared before the block,
rather than as values a handle returns.

**Inferred checks, not `Send` and `Sync`.** The facts a task needs are about
values, not types: two owners of one type may use different allocators, and a
record is safe to share when what it reaches is read-only, not because its
type says so. The checks are inferred, as the borrow checks and the write
effect are, so ordinary types need no annotation. The few declarations that
remain say what inference cannot see: `@(thread_affine)` for a handle that
must stay on its thread, `@(synchronized)` for state a package protects
itself, `@(cross_thread)` for a library procedure that starts a thread, and
`@(concurrent_regions)` for one that shares storage it was given.
The price is whole-program effects, so a change in one procedure's body can
reject a block elsewhere, and the diagnostics name the procedure that
contributed the effect.

**Errors where `thread.spawn` warns.** A thread `core:thread` starts may run
until any later point, so a write to a global there is only a likely race. A
task runs between its spawn and the join, which the compiler sees, so the same
write while a task may be running is an error.

**The parent writes what no task reserves.** The window first forbade the
parent every write of a global, which was simple to state and held up the rule
that lets a task read through a read-only carrier a global stores. It also made
every plain global unwritable from the main thread of a program whose block
lives in `main` around its loop, the shape "Lexical joins, not handles"
recommends for a server. The way round was to declare main-thread state
`thread_local`, which is weaker than the check it avoids: a worker that later
touches that state gets a zeroed instance of its own and no diagnostic.
[Globals while tasks run](design.md#globals-while-tasks-run) therefore has a
task reserve what it may read or write, as it reserves the allocator regions
it may use, and a worker that comes to read the parent's state is an error
naming that worker. The read effect names a global only where it is read by
name, so the rule needs a second half: a global whose borrow leaves the
statement taking it, anywhere in the program, is reserved by every task. That
half is coarse on purpose. Following where each such borrow goes would need
the tracking of stores that "An erased view by its conversions" declines, and
a returned borrow counts although its caller usually holds it as a loan,
because a call through a procedure value answers with a borrow that names no
global. A task's own write of a global stays an error; see [Concurrency
refinements](open-questions.md#concurrency-refinements). Nothing the first rule
accepted is rejected, and the price is the one "Inferred checks" already
names: a read added in a procedure a worker calls can reject a write in `main`.

**A task holds what its arguments' storage holds.** A spawn first held only the
loans of its arguments, so a record lent by `&h` left the parent free to write
what `h.view` borrowed while the task read it. A call uses what its arguments
reach for as long as it runs, and a task's call runs until the join, so the
borrows found through a lent or given value, at any depth, are held with the
arguments' own ([Task borrows and the join](design.md#task-borrows-and-the-join)).

**A copy from a temporary, a lend of a widened place.** A task cannot be lent a
field of a temporary, which ends with its statement, and the whole temporary
cannot go into the frame either: an element's index is evaluated on the parent
and the task would have to project it again on the worker. So the task gets a
copy of the part, as `x := make().part` would. A widened place is still lent as
any argument is ([Widening by label](#widening-by-label)), since its payload
lasts: only the widened form is new, and it goes in the task's frame rather than
one temporary shared by every spawn of a loop.

**An erased view by its conversions.** A `dyn` view stored in a global hides
what it views, yet a registry of handlers is a common reason to store one.
[Globals while tasks run](design.md#globals-while-tasks-run) takes every type
the program converts to the view's interface application, wherever that
happens, instead of following what is stored in that global. That answer is
coarser, since one conversion of a mutable record anywhere rejects every
registry of the interface. In exchange it needs no tracking of stores, which
any procedure may make, and it reads the witnesses calls through the view
already dispatch to. Printing is the exception: it converts every printed type
to `dyn fmt.Formattable` after the effects are computed, so that view stays
unknown. A view a task receives already erased is judged the same way, so a
library can spawn the callbacks it is handed. A read-only view's targets stay
shared however the view is passed: moving the view does not move what it
views.

**Lazy setup that owns its value.** A `Once` guards storage declared
elsewhere, so the action writes a global and a task calling it is rejected,
though the write happens once and is published before any reader sees it.
`sync.Lazy(T)` keeps the value inside the guard instead, in a field
`@(synchronized)` already exempts, so the compiler checks lazy setup with the
rules it has rather than a special case for `Once`. What `init` writes and
what the value stores are still checked, since they are the parts the library
cannot vouch for. It is a separate type, not `Once(T)`, because `Once` is
already a type without parameters. Its `init` is any callable answering `T`,
so a setup step can capture what it needs, and `get` answers a `^T` that
borrows the `Lazy` through its payload binding, so a local one cannot hand out
its value past its end. The value itself is published through an unchecked
address, as a channel's queue is, so it takes a channel item's contract:
process-lifetime borrows, and the checks for crossing threads, since any
thread may read what one thread made. That is stricter than a local `Lazy`
needs, but a `Lazy` that one thread uses has little reason to exist, and a
contract tied to the receiver's own lifetime would need a write through a
read-only receiver that the borrow rules can follow.

**A waiting `Once` blocks.** A thread that finds a `Once` action or a `Lazy`
`init` running spins for a hundred reloads and then sleeps on a condition
variable until `settle` has stored done or poisoned. An unbounded spin cost
each waiter a processor for as long as arbitrary user code ran, and on a
machine with more threads than processors the waiters took time from the
thread they were waiting for. A contention benchmark,
[bench/once_contention.loke](../bench/once_contention.loke), runs 24 threads on
6 logical processors through 16 `Once` and 16 `Lazy` setups of about 6 ms
each. On an idle machine, with the spin it took a median 1.28 s of CPU time
and 221 ms elapsed; with the wait it takes 0.17 s and 183 ms, about what one
thread running the 32 setups alone takes (0.19 s and 179 ms). The short spin
keeps an action that ends within a few loads from paying for a sleep and a
wake. A thread about to sleep marks the state parked, and settling wakes only
a state so marked, so a `Once` nothing waited on settles with one exchange.

Every `Once` in the process shares one kernel32 SRWLOCK and condition
variable, so settling one that has a parked waiter wakes the waiters of every
other, which recheck and sleep again. Without the mark every settle took the
lock and woke them all: with seven threads parked on one `Once`, a first call
on each of 100,000 others took about 64 ms, and takes 2.2 ms with it. Waiting
at all is rare, since it takes a second thread arriving during a slow action,
and a wait of its own would cost more: a lock and a
condition variable in each `Once` would grow it from 4 bytes to 24, and an
address wait on the state word (`WaitOnAddress`) lives in
`synchronization.lib`, which every C host of an object build importing
`core:sync`, even through `core:log`, would have to add to its link. Nor
would the address wait be faster now that a waiter marks the state: a
prototype measured within 0.2 ms of the shared lock on 100,000 first calls,
with and without threads parked on another `Once`. It would save about 30
lines, and is worth taking only if an object build comes to name its system
libraries to the host's linker. Windows' `INIT_ONCE` needs a stable address,
and a Loke `Once` can move after it fires.

**A thread per task, with no serial fallback.** Running the tasks one after
another would be cheaper, but it is a different program: `thread_local`
storage starts fresh on each task's thread, and blocking tasks that wait for
each other would deadlock in sequence. The first executor starts a thread per
spawn and makes a failure to start one panic, so a spawn has no result to
handle. A [pool](#pools-that-help-at-joins), named in the block's header, is
the cheaper executor, under the same checks.

**Results only to dead outer locals.** A task's result is written on the
worker, so the destination cannot be read, replaced, or dropped until the
join. A dead local of exactly the result type needs no zero value, no
conversion on the worker, and no rule for dropping a value it replaces, and the
existing definite-initialization analysis says where it holds a value after
the join. Fields, indices, and conversions can be added if a program needs
them.

### Pools that help at joins

A loop that wakes the same workers for every round of work and waits for them
to finish, as a mixer does once per buffer, could keep its workers alive and
signal them each round. It would then lose what a `parallel` block gives: the
round's tasks borrow that round's inputs and outputs, and after the join the
parent has every one of them back, which no wait between rounds proves. What
made a block per round too slow was a thread started per spawn, and a pool
removes only that.

**Helping, and only within the subtree.** A worker that waits at a join while
its block's tasks sit in the queue would hold up the pool, and with one worker
a nested block would never finish. So a joining worker runs queued tasks of
the block it joins, and of the blocks those tasks open on the same pool. It
runs nothing else: a sibling of its own task might wait for that task, and an
unrelated block's task might block for longer than the join it was meant to
speed up. A thread that is not a worker of that pool waits instead, so a
`main` thread never runs a task, and a worker of one pool never runs
another's.

**The join's thread-local effect.** Helping runs a task on the joining
thread, where the parent may hold a borrow of `thread_local` storage: a view of
a thread-local buffer that a helped child grows would be left dangling. A
task's own `thread_local` writes are its thread's, which is why a bare block
needs no rule here, but a pooled block's join may be that thread. Treating the
join as a call that writes what its tasks may write puts the case under the
existing write-effect check instead of a new rule. The tasks a join may run
are only known at run time, so the effect counts every pooled descendant, and
no task of a bare block, which never runs on its parent's thread. A spawn has
no such effect: a pooled task runs on the parent's thread only at the join.

**Lexical selection, persistent storage.** A block names its executor, so a
library procedure's bare `parallel` keeps starting threads of its own wherever
it is called from, and its `thread_local` storage starts fresh as its author
expected. Passing a pool explicitly makes the choice visible where it matters.
Workers keep their `thread_local` storage between tasks, as any thread that
runs several calls does; resetting it would make a pool a different program
from the same calls made in sequence.

**No compensation for blocking.** Helping only covers joins. A task that
waits on a queued sibling, or on a lock a child needs, can exhaust a fixed
pool. Starting extra threads when workers block, as some schedulers do, needs
to know which waits are blocking, including foreign ones; that and a separate
executor for blocking work remain a
[later extension](design-review-2026-10-31.md#later-concurrency-extensions). A pool is for
independent compute work.

### Channels end by ownership

An earlier design passed a stop token to every blocking call, so each failure
path had to request a stop explicitly, and a forgotten request was a hang at
the join. A [channel](standard-library.md#channels) endpoint's drop says
instead that a participant has gone: a task's arguments drop when its call
returns, on every path, and the parent's block cleanup runs before the join,
so a pipeline needs no stop code of its own. Ownership does not infer that a
monitor's condition has become impossible, interrupt a foreign wait, or cancel
a group of tasks using several objects; those need explicit protocols, and
selective or group cancellation tokens remain a
[later extension](design-review-2026-10-31.md#later-concurrency-extensions).

**Paired setup and explicit duplication.** Separate factories for each side
let a receiver start before any sender existed, leaving no sender to drop when
setup failed early. One `split` makes both sides together. A setup endpoint
keeps its side open while the workers start, and the parent drops it before
blocking work. Move-only endpoints make each transfer visible, and `fork` adds
a participant explicitly rather than changing what a generated `clone` means.
A spare endpoint can still hide a peer's loss, so the documented setup shape
and the join check are both needed.

**A send takes its item by `move` only.** [Container
insertion](#container-insertion-takes-its-element-like-an-initialization)
pairs a copying member with a consuming one, so that `values.append(count)`
needs no marker. A send has only the consuming one, and `send.send(count)` is
an error even for an `int`. The item crosses to another thread, and
[`@(cross_thread)`](design.md#cross_thread) checks an argument only on a `move`
parameter: a borrowed parameter cannot carry the value to a thread that
outlives the call, so a copying member would copy inside the library, where
the caller's argument is no longer there to check. Letting an unmarked
copyable place bind a `move` parameter instead would make the type decide
whether a call ends its argument, against [argument modes written at the call
site](design.md#parameter-semantics-and-abi-lowering). A sender that still
needs the place writes its copy, `send.send(count.clone())`: the copy is a
temporary, which needs no marker, and the diagnostic for the unmarked place
names both spellings.

**A join check over marked types.** A value the parent keeps past a join can
hold up a task the join waits for: a guard on the lock a task needs, or a
sender keeping a draining task's channel open. The check rejects such a value
when its borrowed storage may overlap a task's, using the borrow checker's
root provenance; it cannot know which waits a task makes, so it is
conservative rather than a termination proof. Which types matter is an
attribute, [`@(wakes_on_drop)`](design.md#wakes_on_drop), not a list in the
compiler, so a library's own waiting types get the same check, as with
`@(synchronized)`. A guard kept over a block whose tasks borrow its mutex
compiled before the check and is rejected now; it was a deadlock whenever a
task took that lock.

Two parameters are told apart by type rather than assumed to alias. An audio
loop taking its command receiver and a borrowed `[]mut Voice` was rejected
because the caller could, in principle, have made the two the same storage,
though no `Voice` holds or reaches a channel. Typed storage overlaps only by
nesting, so comparing the object types each root reaches decides it without
tracking the caller. Primitive fields make the test coarse (a `[]mut int`
may view a channel's counters, so it still conflicts with a sender), and a raw
pointer or erased view keeps the old answer. Moving the voices in, which the
check already accepted, stays the stronger shape when the loop owns them.

### A parameter promises its regions

Three rejections had one cause and no spelling: a helper lent a queue could not
send what it held, a procedure given an allocator could not use it from two
tasks, and tasks could not each fill one slot of a slice their procedure was
given. In each, the body cannot know that a received region accepts concurrent
use, though its caller does. A library could therefore offer no parallel helper
over storage it was handed, and sending code had to live in the procedure that
owned the queue.
[`@(concurrent_regions)`](design.md#concurrent_regions) states that one fact on
the parameter. Raised on 2026-11-12 by a worker library whose bursts each
wanted a queue in a record that helpers are lent.

**Named for the regions, not the crossing.** `@(cross_thread)` on an `inout` or
borrowed parameter was the first candidate. The attribute would then mean two
things, an argument that goes to another thread and one whose contents may, and
each call would repeat the type checks `send` already makes where the item
crosses. It would not cover the allocator or the slice of slots, where nothing
is handed to another thread by the marked procedure itself.

**Lend just the queue.** A caller that builds `State` with a queue on the
default provider and scratch space in an arena can pass
`drain(inout state.queue)` to a helper that marks its queue parameter
[`@(concurrent_regions)`](design.md#concurrent_regions). Marking the whole
`State` would also promise the scratch space and fails with `L0758`.

A permanent promise on the queue field would have to hold on every write,
even through a mutable pointer to the queue. It would also forbid using
the same record with a local queue in a program that never sends anything.
Keep the promise at the call. A helper that itself receives the whole record
has [a narrower problem](open-questions.md#lent-storage-whose-owners-cross-threads).

**Not taken on trust.** `send` could have accepted an item out of a lent queue
unchecked. An owner backed by a caller's arena would then be freed on another
thread while the caller allocates from it.

**A region the checker cannot name is rejected.** The body relies on the
promise with no later check, so an allocator read from a global, or held in
one, does not meet it, as it does not meet `@(allocator_reset)`. The check at a
`@(cross_thread)` parameter first ruled out only a region the caller received,
leaving one it could not name to trust. Its callee trusts that parameter's
regions as a promised one's, and may pass them to a `@(concurrent_regions)`
parameter, so an unnamed region is rejected there too, `thread.spawn`
included. A program that crossed with a global allocator passes the default
one instead.

**Not where no call checks it.** A lifecycle hook runs where the language
drops or copies a value, and a `dyn proc` view's signature has no place for its
receiver, so neither has a call that could check a marked parameter. Each
rejects the mark rather than trust it.

**Not implied for a task or a thread's entry.** A worker moved its state in
and could not reply with part of it, since the state arrived through a
parameter. Taking every task parameter as promised would be unsound: a `spawn`
statement does not check its arguments' regions but reserves them, so a task
may be given an owner in an arena, and sending it on would free it on another
thread while the task allocates there. The mark on the task's parameter states
the difference, and the spawn checks it. `thread.spawn` does check its
argument, so the promise is true of every entry, but taking it for granted
would make a procedure's body mean one thing as an entry and another when
called; its entry type marks the parameter instead, and an entry opts in with
the same attribute. Raised on 2026-11-25 by a checkpoint writer that copied its
index changes into every reply.

**One level in the procedure type.** A `@(cross_thread)` parameter's regions
are checked already, so the two attributes are one ordered level, nothing, the
regions, the crossing, and a procedure converts to a type that checks no less.
Writing both is an error rather than a synonym.

**Any parameter type.** A generic signature serves types with and without
regions, so a parameter whose type holds none is not an error: it promises
nothing.

### A channel keeps its own queue and wakes one waiter

Two changes to [`thread.Channel`](../core/thread/channel.loke) were measured
on an Intel i5-9600K with an optimized compiler: a simplification on
2026-11-22, not made, and its wakeups on 2026-11-22 and again on 2026-12-04,
when they changed.

- **The queue stays a ring of its own.** A `container.Deque` reserved once
  could hold the items. The checker was not what stood in the way: with an
  append that hands the element back when no slot is free, and so never
  reaches the allocator, senders in several tasks compiled with no `L0732`.
  But `core:thread` would then import `core:container`, and every program that
  imports `core:thread` would check that package too. The front end of a
  program importing `core:fmt` and `core:thread` went from about 100 ms to
  145 ms, and its whole build from about 285 ms to 340 ms, to remove some 15
  lines of ring arithmetic. The append was not added either, since nothing
  else asks for it.
- **An item wakes one receiver, and room one sender.** The channel was first
  written over a [`Monitor`](standard-library.md#monitors), whose changed
  guard wakes every waiter. Making fewer of those wake calls, only when the
  queue stops being empty or full or a side closes, was measured first: a
  probe sent 200,000 to 800,000 items through capacities 1, 8, and 64, with
  four senders and four receivers, eight and one, one and eight, and one and
  one, so that threads were parked on both sides, and the best of five runs
  differed by no more than repeated runs of one version did. A wake with no
  sleeper costs little: a Windows condition variable finds none without
  entering the system, and on Linux the condition's word counts its sleepers
  so that the wake reads the count and makes no futex call.

  What that probe left out is workers that sleep between jobs, where the cost
  is not the call but the threads it wakes: each job woke every idle worker,
  and each worker's receive woke the rest again. 4,000 bursts of 32 small
  jobs, their results collected between bursts, took 0.08 s with one worker
  and 0.24 to 0.33 s with fifteen. The channel now keeps a `Mutex` and a
  condition for each side, so a push notifies one receiver, a pop one sender,
  and only a side closing notifies them all. One is the least a notification
  reaches, not the most: on Linux a waiter that has released the lock and not
  yet reached the futex sees the condition's count change and asks again,
  beside the one the futex wakes. Fifteen workers take 0.12 s, and
  the steady flow of the first probe is 10% to 35% faster at capacities 8 and
  64 and no slower from capacity 2.

  Capacity 1 with several threads on a side pays for it: 400,000 items
  through four senders and four receivers went from 0.36 s to 2.2 s, and
  through eight and one, or one and eight, from 0.5 s to 0.7 s. Every item
  then passes from a thread that goes to sleep to one that has just been
  woken, where waking them all had kept some running. That is the cost of
  handing over items that carry no work; a job worth a thread costs more than
  its wake, and a capacity of two removes the difference. Retaking the lock
  a bounded number of times before sleeping made every case slower and was
  not kept.

  [`Pool`](standard-library.md#pools) had the same shape, with one condition
  for idle workers and for joins, and now has one for each: a spawn wakes one
  idle worker, the workers asleep at a join when there are any, since which
  of them may run the task is theirs to decide, and a block's last task the
  joins alone. 4,000 blocks of 32 small tasks on fifteen workers went from
  0.19 to 0.33 s to 0.13 s.

### A channel has an urgent band

Workers that take urgent jobs before ordinary ones needed two channels and a
wake protocol of their own between them, since a blocked `receive` waits on
one channel only. [`send_urgent`](standard-library.md#channels) keeps both
bands in the one queue, under its lock, where one wait serves both.

- **Two bands, each in order, not a send to the front.** A send that goes
  ahead of everything queued, as Java's `BlockingDeque.putFirst` does, is the
  smaller change, but two urgent items then arrive newest first: a stop sent
  after a flush overtakes it. The urgent items keep their order instead.
  Making a place for one moves whichever kind is fewer by a slot: the urgent
  items already queued towards a new head, or the ordinary ones back. A few
  urgent items among many others cost their number, usually none, and a
  queue of urgent items alone moves nothing: always moving the urgent items
  made filling 8,192 slots with urgent sends take half a second, against
  0.2 ms.
- **One capacity.** A band with a bound of its own needs a second capacity at
  `init` and a second condition for its senders. What that buys, an urgent
  send that never waits behind ordinary items, a program has by leaving
  headroom, or by `try_send_urgent` and a fallback. An urgent item that
  displaced a queued ordinary one was declined: a committed item would be
  dropped, or handed back to a sender that has already returned, against the
  rule that no failure loses an item.
- **No precedence among waiting sends.** Senders sleep on one condition in no
  order, as before. The band orders what is queued, not who takes the next
  free slot, and neither kind had a fairness guarantee to keep.
- **Closure drains in queue order,** urgent items first, since receivers see
  one queue whether or not a side has closed.

Waiting on several channels at once would answer the same need and others. It
is a construct with no design here, and the band needs none.

### A spare slot in the ring

The [ring](standard-library.md#rings) is a cached-index SPSC ring with one
spare slot, a shape also used by
[Rigtorp's SPSCQueue](https://github.com/rigtorp/SPSCQueue#implementation).
One producer and one consumer need only index loads and stores; the ring
keeps that structure and its release/acquire publication and reclamation.
[The ring algorithm](standard-library.md#the-ring-algorithm) gives the
algorithm and why it is correct.

The spare slot makes empty `head == tail` and full `next(tail) == head`.
Indices stay inside the allocation and reset explicitly at its end. This
avoids machine-word overflow arithmetic and allocates exactly `capacity + 1`
slots, excluding padding, for arbitrary requested capacities. The earlier
proposal rounded storage to a power of two, used a mask for indexing, and
needed explicit wrapping operators for its position counters: ordinary
unsigned addition and subtraction in Loke can panic. At power-of-two
capacities that scheme saves one slot; the revised scheme adds an end-of-array
comparison on each operation. The choice favors simpler arithmetic, not speed:
measured, a mask saves at most 0.35 ns of the 4 ns a send and its receive take
alone, within what code layout moves between builds
([The ring algorithm](standard-library.md#the-ring-algorithm)).

A latest-value handoff is a different contract. A triple buffer can suit
settings snapshots when a newer value supersedes intermediate updates;
[Boost's SPSC value](https://www.boost.org/doc/libs/1_92_0/doc/html/lockfree.html)
is such a structure. The mixer's command queue must preserve every accepted
command in order, so the ring is a FIFO. Batching remains a possible later
optimization if measurements justify its publication-latency tradeoff.

**Endpoints that wake nothing, marked anyway.** No ring operation blocks, so
dropping an endpoint wakes no thread. But a task that polls `try_receive`
until `.closed` waits for the sender's drop as surely as a blocked `receive`
does, and a parent holding the sender across that task's join would spin
forever. Marking both endpoints `@(wakes_on_drop)` brings the
[join check](design.md#releasing-before-the-join) to polling loops. Its cost is
rejecting a parent that holds an endpoint across a join whose tasks never poll
for closure, which moving the endpoint into a task, or dropping it first,
answers.

### Child processes

A child process needs explicit choices about argument quoting, handle
inheritance, environment, and waiting. `core:process` searches a bare program
name on `PATH`, quotes arguments, and restricts inherited handles to the
requested standard streams. Those choices prevent ambient process state from
silently changing which program runs or which resources it receives.

Dropping a `Child` closes handles without waiting or killing. A separate process
may be intended to outlive its parent; silently blocking or destroying its work
would be surprising. See the [process contract](standard-library.md#coreprocess).

On Windows the quotes around a `PATH` entry are removed, since an entry written
in quotes turns up in real environments and would otherwise name no directory.
The entries are split at `;` before the quotes are looked at. Keeping a quoted
`;` would need a scanner that tracks quotes across the list, for a directory
whose name holds the list's own separator.

On Linux a child starts with `fork` and `exec`, not `posix_spawn`. glibc 2.28,
the floor `core:fs` already sets, has no spawn action that changes directory
(`posix_spawn_file_actions_addchdir_np` came in 2.29) or that closes the
descriptors a spawn would pass on (`addclosefrom_np`, 2.34). Between the two
calls the child makes only async-signal-safe calls on strings the parent built,
since another of the parent's threads may have held the allocator's lock at the
fork. The child closes every descriptor above the standard three, with
`close_range` or, before Linux 5.9, each one `/proc/self/fd` lists, read with
`getdents64` since `readdir` allocates. Close-on-exec covers what the library
opens but not what C code in the same process opens, and the contract promises
what Windows' explicit handle list gives. The descriptor limit is no bound for
that list: a descriptor opened before the limit was lowered lies above it. Only
without `/proc` does the child close each one below the limit. The
`build_config` constant `CORE_PROCESS_NO_CLOSE_RANGE` skips `close_range`, so
`tests/run/lib_child_process_descriptors.loke` reaches that path on a newer
kernel. An inherited standard stream has its close-on-exec flag cleared in
the child, so a parent's flag does not take away a stream it has. It resets `SIGPIPE`, which
the runtime ignores, since an ignored signal stays ignored across `exec`. A
failure after the fork comes back through a close-on-exec pipe, so `spawn`
reports a missing directory or a file it cannot run as an error, as on Windows,
not as the status 127 a shell would give. A child given the parent's
environment is forked under the runtime's environment lock, so its copy of the
environment is whole. Linux forgets a child once it has been waited for and
may give its id to another process, so `Child` keeps the status: waiting again
answers it, and `kill` signals nothing.

### Raw mode on a terminal

A Windows console hands over key records; a Linux terminal hands over the bytes
a terminal emulator chose to send. `core:term` keeps one `Key_Event` for both
([Raw mode and key events](standard-library.md#raw-mode-and-key-events)) and
accepts what the bytes cannot say. Tab and Ctrl+I are one byte, so is Shift+a
and `A`, and the named key wins as it does on Windows.

Raw mode keeps the signal characters but disables quit and suspend, so Ctrl+C
alone signals, as on Windows, where Ctrl+\\ and Ctrl+Z are keys. A program asking
for keys wants Ctrl+Z as one, as an editor does for undo, and a process stopped
while raw would leave the shell a raw terminal. `interrupt_as_key` then has the
same meaning on both systems.

The terminal is restored on a signal by a handler that puts the settings back
and raises the signal again at its default, so the process ends as it would
have, with the same status and core dump. It is installed only over a default
disposition: an ignored signal ends nothing, and one the program handles is the
program's to handle. It is installed for the scope, not left behind as the
Windows control handler is, because a Linux handler changes what a child
inherits and what `sigaction` reports. Closing the scope resets only what still
holds its handler: a disposition the program set meanwhile was the program's
decision. The handler blocks `SIGTTOU`: a job the shell has put in the
background would otherwise stop at the restore's `tcsetattr`, which is the
signal's default for a background write to the terminal's settings, and stay
stopped with the terminal raw.

Raw mode sets the interrupt character to Ctrl+C and turns signals on rather
than keeping what `stty` left, so `interrupt_as_key` means the same on every
terminal: a program that asked for Ctrl+C to interrupt gets that even where
the user's settings moved it.

Escape is one byte and also the first byte of every sequence, so a lone Escape
is decided by waiting. 50 milliseconds is far longer than a terminal takes to
write a sequence, locally or over a network, and short enough that Escape does
not feel slow; Neovim uses the same wait, Vim 100 milliseconds.

Alt applies once. A terminal sends Alt+Escape as two Escapes, and Alt with a
named key as Escape before its sequence; nothing sends Alt twice. Reading a
second Escape as Alt with Escape, unless a sequence follows, decides every
run of Escapes two at a time, so a long run never fills the decoder and the
key after it is its own.

### Managed lexical storage

Owning values release storage at scope exit. `unsafe.forget(move(value))`
explicitly suppresses cleanup for one value; `static` and `thread_local` select
storage duration without creating another type.

File-scope and static owners have no automatic shutdown order: their cleanup
could depend on other globals or running threads. Use a lexical owner for
observable cleanup, or `exchange` to extract a static value while leaving a
live replacement. Thread-local owners do have an endpoint and drop on normal
thread return, in reverse initialization order.

### An owner for one value

[`Box(T)`](design.md#owned-values) gives one allocated value the same ownership
rules that a dynamic array gives many: cleanup, region tracking, copying, and
read-only borrowing. It is copyable when its payload is; last-use transfer
avoids unnecessary clones and copy-cost diagnostics expose the rest.

A library record over `rawptr` cannot express the same contract. It would admit
a null zero, hide borrows carried by its payload, and need the checker to
recognize payload projection separately. A built-in box makes those properties
part of the type. It occupies one address, as does an optional box.

Raw allocation remains available as `unsafe.new` and `unsafe.free`. Checked
ownership uses `Box(T)`, so the result's type says who releases it.

The type is `Box(T)` and its constructor `box(value)`, as `Shared(T)` and
`Weak(T)` are types and `shared(value)` a constructor. Every predeclared generic
type is capitalised and nothing else is, so a reader can tell a type from a
call. When one lower-case name was both, `box(x)` was a type or an allocation
depending on whether `x` named a type, and the compiler needed a rule for each
handle to decide which.

`b: Box(u8) = box(1)` holds a `u8` because the declaration states the payload,
and a literal the declaration has already typed should not need repeating as
`box(u8(1))`. `Box` is one allocation around what `x: u8 = 1` writes. The
expectation applies to untyped constants and untyped literals only: a typed
value keeps its type, so `Box(string_view) = box(s)` over a `string` stays an
error rather than a hidden borrow.

### Zeros that are values

`{}` means a usable zero: an empty view, invalid type id, default allocator,
or empty weak handle. `nil` means an absent raw address. A non-null type has no
valid zero, so `^T`, procedure values, `dyn` views, `cstring_view`, `Box(T)`,
and `Shared(T)` cannot be null. Absence is represented by `Option`.
The non-null types split into references, which are borrows and checked as
such, and owning handles, which are owners. Calling them all references would
make an owning handle look like a borrow; the shared name is what the zero rule
and the `Option` niche need.

This moves the null check to the conversion from an unchecked address rather
than every dereference. It also avoids a nullable reference inside an optional
reference having two representations of absence. The freed null representation
lets `Option(^T)` and `Option(Box(T))` occupy one word.

The cost is explicit construction: records containing references have no `{}`,
and globals cannot initialize a reference from a runtime address. A second
non-null pointer type would instead make every API choose between two pointer
families for a distinction `Option` already expresses.

### Required fields

A representable zero need not be meaningful for a particular field.
`@(required)` prevents a literal from omitting that field and prevents implicit
construction of the record's zero.

Requiring every field in every literal would discard useful zero filling.
A record-wide prohibition on `{}` would still allow a literal to omit the
specific invalid field. A field-level requirement covers both problems while
remaining opt-in. A file handle needs no such mark: its zero is a valid closed
state.

### Conditional patterns

`if (case ...)` and `for (case ...)` abbreviate a switch over one variant.
For a fallible stream, `for (case .some(entry) = next() or_return)` combines
error propagation and end detection without an extra switch body.

The parser lowers these headers to the switch they describe, preserving its
ownership, scope, and control-flow rules. Nested patterns, multiple cases, and
header initialization are omitted to keep the abbreviation small.

### Updating a payload in place

`case .some(&mut node):` exposes the payload as a writable place. Without it,
an update would require exchanging the union for an empty value, consuming it,
and assigning the result back. The spelling matches mutable `foreach` bindings
and `&mut` expressions.

The binding retains the subject's borrow and tracks its fields separately.
This permits checked cursor walks without overlooking invalidation of another
borrowed field. A second mutable path into an owning chain still requires a
different representation, such as indices into a slot array.

Generated box lifecycle operations recurse. Long linked chains may need an
iterative drop hook to avoid exhausting the stack.

### Field bindings in a case

A payload is often a record, and binding it whole leaves selection or
destructuring as the next step. Destructuring a borrowed payload clones it, so
`case .add(pair): left, right := pair;` over a place copied both boxes and
everything under them. `case .add(left, right):` binds the fields as a
`foreach` header binds an element's: borrowed over a place, `&mut` leaves
included, and transferred over a temporary, as consuming destructuring does.
A recursive union, such as a syntax tree a compiler written in Loke walks, is
where this pays most.

It stays one level, a variant and its record's fields, so patterns still do
not nest. One binding still names the whole payload, as one `foreach` binding
names the whole element, so the arity of a pattern decides which it means.

### Storage modifiers instead of storage attributes

`static` and `thread_local` are declaration modifiers because they determine
lifetime and cleanup. Removing one can reset state on every call or invalidate
a returned borrow. Attributes such as `@(link_name)` describe other properties;
they do not choose storage duration. Cleanup suppression belongs to the
per-value `unsafe.forget` operation.

### No `stack` modifier, and no heap-promoted locals

Lexical locals stay in their stack frame. Automatically moving a large local
to the heap would hide an allocation and a failure path behind an ordinary
declaration. A `stack` modifier would then exist only to undo that policy.
Programs needing a large heap allocation can use an owning value. Oversized
stack frames can still overflow.

A variadic pack mixing a spread with other operands stays on the stack for the
same reason. Its length is a runtime value, though, so no frame size warns of it,
and one large slice would overflow where nothing in the source suggests a large
frame, losing buffered output with the fault. It panics past a fixed limit instead
([Variadic parameters](design.md#variadic-parameters)). The limit is well inside
the one-megabyte stack Windows gives a thread by default, and a lone spread, which
passes its own slice, has none.

### A drop hook states its copy

Every record receives a generated field-wise copy, which is right until a drop
hook arrives, and then usually wrong. A drop hook tends to exist for one of two
reasons. If it releases something the fields only name, such as a handle stored
as an `int`, the copy duplicates the name and the resource is released twice. If
it does structural work the generated operations do not, the copy keeps the
problem the hook removed: a million-node `Box` list whose hook unlinks it
iteratively drops normally, and overflows the stack in `clone()`. The field-wise
copy is right only where every field owns its data and the hook adds a step each
value needs once, such as wiping a key.

Rust's rule, that a type with a destructor is not `Copy`, does not carry over as
it stands: its `Copy` is an implicit bitwise copy, and a type with a destructor
may still derive a field-wise `Clone`, which is what Loke's generated copy is.

So a [record with a drop hook says how it is copied](design.md#lifecycle-hooks-and-resource-types).
Making such a record move-only implicitly would be shorter, but adding a hook to a
public type would then turn copies in other packages into errors at their call
sites, and the author of the declaration, who knows what the hook releases, is the
one who should decide. A hand-written `hook(copy)` is no answer for the field-wise
case, since a field added later is silently skipped by one, so
[`@(fieldwise_copy)`](design.md#fieldwise_copy) names that decision.

The decision is written even where a field already makes the record move-only.
Reading the declaration then tells the reader, without chasing field types, and
a generic record has one answer rather than one per instance, which would surface
as an error in whichever package first instantiated it. `@(fieldwise_copy)` on a
record with no hook is an error for the same reason the rule exists: written ahead
of time, it would decide for a hook nobody has written yet.

A generic record's `hook(copy)` decides only where it applies to every instance a
drop hook does: in that hook's own block, or in one whose arguments are distinct
`$` names. Otherwise `impl Cell(int)` with a copy hook would decide for
`Cell(string)`, which gets the generated copy beside the drop hook with nothing
written about it. Asking whether one specialized pattern covers another would
catch more cases, but needs a rule about pattern specificity that blocks do not
otherwise have; moving a copy hook into the drop hook's block, or into a general
one bounded with `where`, is an edit the author can always make.

### An empty array has no lifecycle

A fixed array copies and drops element by element, so a `[0]T` copies and drops
nothing, and [is copyable whatever `T` is](design.md#lifecycle-hooks-and-resource-types).
Inheriting `T`'s move-only status would reject copies of a value that holds no
`T`, such as a generic record's `[N]T` buffer instantiated with `N == 0`, to
protect nothing. The rule matches the
[zero value](design.md#types-with-no-zero-value), which an empty array keeps even
when `T` has none.

### A drop hook returns

A `hook(drop)` declared `-> !` was accepted on a concrete record and rejected
on a generic one, since [divergence belongs to the
declaration](design.md#diverging-procedures) and the two checks read the
resolved type and the written signature. It is rejected on both. The fields
are dropped after the hook returns, so one that never returns drops none of
them, and no value of the type could be dropped without ending the program or
panicking, which [during unwinding](design.md#panic-during-unwinding) aborts.
A type that must be consumed by a named operation is served by a hook that
checks a flag and panics only for a value that was not consumed, which is an
ordinary hook that can return.

### A body-local record's hooks come before their block

A [hook belongs to its record wherever its block is
written](design.md#lifecycle-hooks-and-resource-types), but a body is checked in
order, and a value made before a body-local block needs an answer about its record
straight away: whether a copy clones is decided at the copy. Keeping the answer open
until the block is reached would not repair the decisions already made, so the hooks
join the record where it is declared.

Only the two lifecycle hooks do. Their roles are written in the syntax and their
signatures are fixed, so nothing needs to resolve them early, and a block's names
may be declared after the record. Hoisting a whole block would make methods visible
above the statement that declares them, with signatures that cannot resolve there.

Two kinds of hook cannot join in time, and [are
errors](design.md#lifecycle-hooks-and-resource-types) once an earlier statement relied on
how the record is copied or dropped. One is under a `when` that can only be selected
later. The other is in the body of a static `foreach` or a per-variant case, which is
checked once per expansion, each a copy of its own made after the record; a hook there
serves its record only when at most one expansion holds it, so finding it early would mean
expanding the statement ahead of its turn. Running either hook from its block on would release values copied earlier
without it a second time. Only that reliance matters: what asks for the record's size
alone has decided nothing a hook changes.

A member the compiler already generated for an earlier use, as `format` or `hash`, [is
also an error](design.md#methods-and-implementation-blocks) to write later. That member
is chosen once per type: a written one from the block on would leave the earlier
`println` printing the generated form with the written one in scope, and a map's entries
hashed two ways. An `==` or `hash` written after values were compared or used as keys is
the same mistake without a generated member to clash with.

Accepting any of these would need a rule for which hook or member such a program means,
and moving the block, the constant, or the uses already says it.

### Value-semantic assignment

Copying a dynamic array or map produces an independent value; pointers and
`Shared(T)` make sharing explicit. Strings share immutable storage. Implicit
copying keeps generic assignment uniform and lets records gain owning fields
without breaking every caller.

The cost is possible allocation. [Last-use transfer](design.md#last-use-transfer)
avoids a clone when an eligible local is finished, and copy-cost diagnostics
report allocating copies and large inline copies that remain. Borrow-related
exclusions keep this optimization conservative.

A copy hook must preserve the source's value, since an eligible copy may become
a move. Otherwise adding a later read could change an earlier assignment's
meaning. A duplicate that intentionally differs belongs in a named operation,
not a copy hook. Analysis order and generated moves are documented under
[Ownership, lifecycle, and provenance](compiler-architecture.md#ownership-lifecycle-and-provenance).

A destructuring assignment admits a union widening but no view of a field, since
it clones or transfers each field: a consumed record's `string` would have no
owner left for a `string_view` destination to borrow. Writing the field by name
keeps the borrow on a place the rules can see.

A multiple assignment prepares every destination before its first write, so
that swaps are well-defined. A later destination in storage an earlier one
owns, as `d[1]` in `d, d[1] = other, 9;`, would then be written after that
storage is dropped. Delaying each drop to the end of the statement would make
it safe but would quietly lose the write. Preparing a destination after the
earlier writes would break the swap rule. Rejecting the statement matches
`p := &mut d[1]; d = other; p^ = 9;`, which is `L0512` too. The check is by the
written places, as `rows[i]` and `rows[1][0]` may be one row unless both
indices are constants; `p.items` reads `p^` as `p^.items` does. An alias
through a carrier, or through the place an `inout` result names, as `p^, d[1] = other, 9;`
with `p` pointing at `d`, is left to the borrow rules: a place in storage its
owner may drop is accessed when it is prepared, and the carrier is used again
by its write, so the two conflict as they would in separate statements. A
place inline in its owner is not accessed early, so a mutable slice of a fixed
array and the array itself may both be destinations.

### Panics run lexical cleanup

Managed resources need a defined answer when execution fails. Under `unwind`,
a panic runs the faulting thread's live owners and `defer`s. A file's `drop`,
for example, closes its handle. It does not run package shutdown hooks or unwind
other threads.

`abort` exists for builds that cannot afford unwind machinery; it runs no
cleanup. Neither strategy permits catching a panic. The choice changes cleanup
on termination, not program validity. See [Panics and unwinding](design.md#panics-and-unwinding).

### Methods, interfaces, and operator overloading

Methods attach behavior to types without putting procedure declarations in
their data representation. An explicit `self` parameter distinguishes instance
methods from type-level procedures and exposes the receiver's parameter mode.

Structural interfaces serve generic constraints; named `slot` requirements also
provide runtime dispatch through `dyn` views. Expression requirements remain
static-only. Operators, indexing, iteration, and lifecycle hooks use the same
lookup and overload rules as other calls.

Extensions affect implicit lookup only inside their declaring package. Generic
bodies use definition-site lookup, and map key equality and hashing must be
inherent to the key type. Those limits prevent an import or caller-local
extension from changing existing code or corrupting a shared map's policy.

A comparison or `operator(in)` produces `bool` itself because its result is
the language's truth value: a condition, an operand of `&&` and `!`, and the
negated result of a `!=`, `<=`, or `>=` fallback. A distinct boolean would give
`a == b` and its fallback `a != b` different types, and `x in c` a type other
than the comparison it stands beside.

The tested value of a declared `in` may be an implicit selector or a typeless
literal, `.North in walls`, and then waits for the operator's parameter as [an
argument does](#arguments-typed-after-inference). The container already gives
the tested value its type when it is a map or a range, so a declared set would
otherwise be the one container that did not. The container alone then selects
the operator, for the reason a waiting argument does not take part. Other
operators do not do this: a comparison's operand [takes the other
one's](#comparing-with-one-variant), and an arithmetic operand's the destination's, and a third source would
make `x: A = .Member + b` ambiguous between the destination and the overloads
of `+` that take `b`.

A procedure group's generic member is an ordinary procedure too, so its
instances are checked against the group's operator only where an operator use
selects one: `Value(int) + Value(int)` must take that shape, while a direct
call of the member with some other instance need not.

### A `when` in a static expansion that is never instantiated

[`break` and `continue` cannot target a static
expansion](design.md#static-foreach-expansion), and each copy of the body
reports the ones it holds. Over an empty iterable there is no copy, and the
written body is walked instead, so that a stray branch is reported before the
iterable gains its first element. That walk skips every `when`. It once decided
each from the header's scope, which reported `when (true) { break; }`, but
decided nothing for a condition that read a binding, and read the outer
declaration for a name the body declared again before the `when`: an
approximation of a copy that could report a branch no copy would select.
Reporting nothing at all would have matched "an empty iterable instantiates no
body" more literally, but a branch outside every `when` is wrong in every copy
there could be, as the header's names and its destructuring pattern are, which
are checked over an empty iterable too. A branch in a `when` is wrong only in
the copies that select it, and with no copies that is none.

### One language at compile time

Ordinary procedures execute when a constant context requires their result.
They keep ordinary types, loops, mutation, and reflection rather than introducing
an untyped macro language. `$` names specialization inputs, `::` binds constants,
`when` selects source, and static `foreach` expands typed code; no single marker
silently moves arbitrary runtime work into compilation.

File and environment access belong in explicit build inputs. Ambient compiler
I/O would make evaluation depend on the machine instead of the source and build
configuration. A runtime call with constant arguments remains a runtime call.

Generating declarations, by injecting names, by handling tokens or syntax trees,
or by expanding a static loop at file scope, was declined. A name no source
writes cannot be found by a reader, `-api`, or the language server without
running the program that makes it, and every file of a package would wait on
that run before its names resolve. Serialization, printing, and command-line
parsing are written with [reflection](design.md#compile-time-reflection) and
static `foreach` inside one generic procedure, which needs no new names.
Bindings to a foreign library do need new names, and a separate program that
writes a `.loke` file gives them as source that is checked and read like any
other.

User lifecycle hooks are excluded from evaluated paths. Running them correctly
would require reproducing runtime copies, moves, cleanup, and their order;
getting that wrong could make compile-time and runtime results disagree. See
[Compile-time phases](design.md#compile-time-phases).

### A `when` condition waits on what it reaches

File-scope selection is a fixed point, and the [when
statement](design.md#when-statement) promises selected contents behave as if
written in place, so an answer must not depend on the round that gave it. A
condition therefore waits on its reach, not only on its own text. A declaration
holds the name it reads, and evaluating a condition reads a called procedure's
body, so the walk follows both.

A predeclared name always resolves, so a condition could read one that a branch
is about to shadow. Waiting on every predeclared name while anything is pending
deadlocks, as nearly every condition reads a build constant. Answering first and
reporting a later shadow would reject a program a better order answers. What a
branch may declare is syntax, so a condition waits only on the names a pending
branch actually writes. A program that shadows nothing it reads never waits, and
one that can never be answered is an error rather than an arbitrary choice.

Past the condition's own text, a name resolving nowhere does not wait unless a
branch may declare it. A typo there keeps its diagnostic at its declaration, not
as an unanswerable condition. It also means that binding forms the walk fails to
recognize cost only a wait on a branch declaring that very name, never a false
error on a name no branch mentions.

`is_copyable` waits while any pending branch, in its package or one it
imports, holds a lifecycle hook, whatever type the hook's block extends; a
member whose receiver the walk cannot type waits on any pending block that
declares that name. Narrowing either was considered and declined. Which types
a block's hooks can change depends on what its subject denotes, and the subject
is a type expression that may itself wait on a pending branch, alias another
type, or be generic, so a narrower wait needs a second walk resolving subjects,
with its own rule for when they wait. What it would accept is small. A wait on
a branch that is later selected, such as one on `LOKE_OS`, costs one round. A
wait on another package's branch becomes an error only when that branch
stalls, which is already an error of its own, so the narrower rule would remove
a second diagnostic, not accept a program. What remains is a cycle through the
branch holding the hook: the condition's own branch, as in `when
(is_copyable(int)) { impl H { d :: hook(drop) ... } }`, or a branch whose
condition reads what the first one selects. Each is reported as waiting on a
hook (L0389), and is written without the cycle by selecting on what decides the
type, a build constant or configuration key, rather than on its copyability,
or, for a generic, by a `where` bound on the hook.

### Build-selected services and explicit runtime state

The final build selects one default allocator and one logging provider.
Per-import configuration would require separately instantiated packages, with
rules for duplicated globals, initialization, symbols, and public type identity.
That is too much machinery for selecting services.

Request-specific allocators, log fields, clocks, cancellation, and other state
remain ordinary values. An ambient context pointer on every call would change
every ABI and require installation, derivation, and thread-propagation rules.
It would also pass the caller's current environment, not a callback's captured
environment.

Generic callback APIs instead accept a procedure or a record with `call`, checked
by `Callable`. Captures remain typed and can borrow without allocation.
For one non-generic callback type, use a borrowed callable view.

### The subsystem is chosen in source

Whether an executable is [windowed](design.md#subsystemstring) belongs to
the program: a game is a windowed program in every build of it. A compiler
option, Odin's `-subsystem:windows`, would leave every build script, editor task
and contributor's command line to remember it, and forgetting it brings back
the console window with no diagnostic. A root package clause attribute,
like Rust's `#![windows_subsystem]`, is written once beside the program, and it
follows the [provider selections](#build-selected-services-and-explicit-runtime-state):
only the root package may write it, so no library makes a program windowed by
being imported.

The linker's entry stays the C runtime's `wmainCRTStartup`, so the generated
`wmain` and everything it initializes are the same for both subsystems. A
`WinMain` entry would change startup for no gain: `os.args` already comes from
the C runtime, and a windowed program that wants its window's show state asks
Windows for it.

Where a windowed program's diagnostics go was the real choice. With no standard
error they would be lost, and a game that panics on a player's machine would
just vanish. A message box would block an unattended process and change how
the panic ends. Sending standard error to the debugger costs nothing when none
is attached, and is where a developer already looks. Standard output is
the program's own and is not sent anywhere.

### The stack size is chosen in source

How much stack a program needs follows from its procedures, their frames and how
deep they call, so [`@(stack_size=N)`](design.md#stack_sizen) stands beside the
[subsystem](#the-subsystem-is-chosen-in-source), for the same reason: with an
option, a build that forgot it would run until it reached the deep call. Until
the attribute, a program set the linker's own `LINK` environment variable to
`/STACK`, which every build script then had to repeat.

- **One size for every thread.** A Windows executable's header holds one
  reservation, which `CreateThread` also uses for a thread given no size.
  `core:thread` gives none. A size for the main thread alone would need
  `core:thread` to pass another, and a program that moves work to a task would
  find less stack there.
- **Test builds have it.** A test runs the program's code, and needs the stack
  that code does. The subsystem differs, since it is about the terminal.
- **Only the root package writes it.** An import that could would change what
  every thread of the program reserves. The cost is that a package which others
  import cannot ask for more in its own test build. Taking the largest size any
  package of the program asks for would serve that. It can be added without
  breaking a program, and could not be taken back.
- **Linux ignores it.** The kernel sizes the main stack by `RLIMIT_STACK` and
  not by the executable. A program could raise the limit and start itself again,
  or run `main` on a thread of its own, but either changes the process that a
  parent or a foreign library sees, for a default that is 8 MiB already.
- **A range, not any integer.** 64 KiB is the unit Windows reserves in, and a
  size over 1 GiB is more likely a slip than a need.

### A stack overflow is reported, not handled

A stack overflow used to end a Windows program with nothing but the status
`0xC00000FD`, and a failing test with no message at all. The runtime of an
executable or a test build now writes [one
line](compiler-guide.md#stack-size) from a vectored exception handler
([stack.c](../runtime/stack.c)) and lets the exception go on, so the status, a
debugger, a crash dump, and a foreign handler are as before.

- **Not a panic.** An unwind runs drop hooks and `defer`s on the stack that has
  just run out, and the overflow may have struck inside the allocator or a C
  stream, with a lock held and records half written. In a trial that caught the
  exception, the same process then hung or found its heap corrupt. For the same
  reason the report takes no memory and does not use C's `stderr`, only its
  handle.
- **A vectored handler** runs before the system walks the stack, and needs
  neither the stack that walk takes nor an unwind table in each foreign frame.
  The process's last-chance filter, the alternative, is a single slot that a
  crash reporter also wants. The price is that an overflow which a foreign
  library catches itself is reported too.
- **16 KiB kept back** on each thread that enters Loke code, with
  `SetThreadStackGuarantee`, for the report to run on. The call added about 3%
  to starting and joining a thread.
- **No stack trace.** DbgHelp needs far more stack than is left. A second thread
  could walk the first, but would wait on whatever locks the overflow struck
  under.
- **Not in an object build**, whose process is the host's.
- **Not on Linux.** A handler there needs an alternate signal stack allocated
  and registered on every thread, those of foreign code included, and has to
  tell an overflow from any other fault by its address. A shell already names
  the signal.

### Capture literals

A [capture literal](design.md#capture-literals) abbreviates an ordinary record,
its fields, and its `call` method. Captures are initialized when the literal is
created. Keeping them in a clause after the signature makes ownership and escape
visible without reading the body.

Unmarked captures follow bindings: a place copies, while a temporary or explicit
move transfers. Borrowing is written. A borrowing default would silently share
state and constrain the source's later use; captures do not have the call-scoped
lifetime that makes ordinary parameter borrowing convenient. Copying a captured
owner can allocate, just as copying that owner into a local can.

The main rejected alternatives were:

- **Capture statements inside the body:** they appear to run on every call,
  hide the callable's layout and lifetime, and need rules for conditional or
  unreachable captures.
- **Inferred receiver modes:** a body edit could change which callback APIs
  accept the literal. The plain `self` matches the library's callable
  constraint, reads the captures, and writes through `&mut` ones. State kept
  inside the callable, or a capture given away by the call, matters only to a
  callable that outlives its scope, so a mutable or consuming `call`, and a
  `dyn mut proc` view to reach one, wait for an [owning erased
  value](open-questions.md#owning-runtime-polymorphism).
- **An opaque result type:** `-> some Callable(...)`, as Rust's `-> impl Fn`,
  would let a procedure return its literal, whose type no signature can name.
  The caller would then depend on the body for the result's size and borrows,
  which a signature is meant to settle, and only one literal could be returned.
  A callable that leaves its frame is a named record, or later that owning
  value.
- **A structural environment plus code pointer:** it would expose captures in
  type identity and make calls indirect. An ordinary generated record keeps
  generic calls direct and optimizable.
- **New generic parameter syntax:** `Callable` and its associated
  result type reuse existing constraints rather than giving `proc(...)` a
  different meaning when a `$` appears inside it.

`capture` is contextual after a procedure literal's signature, preserving its
use as an ordinary identifier elsewhere.

`capture(limit)` writes one name that defines the capture and uses the local.
The compiler's [queries](compiler-architecture.md#snapshots-and-queries) answer
no symbol there, and the language server refuses to rename either binding,
saying so. A rename could rewrite the clause as `capture(new = limit)` or
`capture(limit = new)`, and `capture(move(limit))` as `capture(limit =
move(new))`, but it would then edit text that is not the name, in a request
that promises to change one binding. Writing the clause in its `name = value`
form first separates the two, and either then renames.

[Compile-time evaluation](design.md#compile-time-procedure-evaluation) runs a
capture literal as the record it abbreviates, so a constant can be computed
through a callback API. The record stays out of the constant itself. A literal
is declared with `:=` because it is a runtime value; admitting one through a
generic identity, while `::` rejects it written directly, would make the rule
depend on spelling. A named record with a `call` method is a constant like any
other record.

### Borrowed callable views

A [`dyn proc` view](design.md#borrowed-callable-views) gives heterogeneous
callbacks one non-generic type. It holds data and code pointers and borrows its
target. Generic `Callable` parameters permit direct, inlinable calls; a view
trades that specialization for one signature and indirect dispatch.

There is only one call slot, so a separate witness table would add a load
without adding capability. A procedure value occupies the data word itself,
with a shared adapter, so converting a procedure does not borrow the local
variable that happened to hold it.

Conversion from a procedure or capture literal is implicit because the
destination fixes the complete call signature and capability. Converting a
named record stays explicit: it can expose roles other than calling. Temporary
targets follow the [one temporary-lifetime rule](#one-temporary-lifetime-rule),
so a literal stored straight into a `dyn proc` local lives until the block
ends.

Making every procedure value carry an environment was rejected. It would widen
thin procedure pointers, disrupt C callbacks, and require either owned
environments with allocation and lifecycle rules or borrowed environments with
lifetime tracking on every procedure value. Capture records can still allocate
when they copy owning fields; the decision avoids requiring a heap environment
merely to represent a callable.

### Typed fallibility

`Option(T)` represents absence and `Result(T, E)` represents failure. Each is
one ordinary union value that can be stored, passed, or returned. Named variants
remain unambiguous even when success and failure have the same payload type.

[Typed fallibility](design.md#typed-fallibility) recognizes declared union shape,
not privileged type names. This replaces special trailing-status rules while
letting library unions use `or_else` and `or_return`.

### Leaving from `or_else`

`or_else continue`, `or_else break`, and `or_else return value` cover the
common case of an absent value that ends a step, without a nested switch or
`if (case ...)`. They are the statements themselves in the fallback position,
not new expressions, so they keep the statements' rules and cleanups. A loop's
header cannot use `break` or `continue` this way: it is evaluated outside the
body, so whether it leaves the loop or an enclosing one would be a new rule.

### Which expressions are statements

A [statement](design.md#statements) that only computes a value is an error,
since the value is dropped. A call and an `or_return` were the two that do
more, and `queue.try_append(job) or_else panic("full");` was refused with
them, though its call runs and its fallback leaves. An `or_else` whose
fallback leaves, with `break`, `continue`, or `return`, or is a call that
never returns, is now a statement too, whatever its operand: `found or_else
return;` on a local is a guard, as `found or_return;` already was. A fallback
that only yields a value stays an error. `step() or_else recover();` would
make `or_else` a second spelling of `if`, and its fallback's value is dropped
with the payload.

### The failure operand of `or_return`

Before the failure operand, changing an error's domain was a method call to the
left of the operator that consumed it, `f().map_error(App_Error.io) or_return`,
which read as "convert, then maybe return" although conversion matters only on
the path that returns. `map_error` rebuilt the result on success, `ok_or` built
its error on every call, and an enum argument to `ok_or` needed its type
because `ok_or` infers it. Writing the error to the right of `or_return` puts
it on the failure path only, and lets `.name` resolve against the procedure's
error type, which has already chosen the union.

Wrapping stays explicit: each site names its variant. Alternatives that removed
the name were rejected:

- **Declared wrapping**, `@(wraps)` on a variant, makes the conversion implicit
  at the site and visible only at the union.
- **Inferring the variant from a unique payload type** breaks every distant
  `or_return` that relied on it when a second variant of that type is added.
- **Matching variant names to error types**, `io` to `io.Error`, gives names a
  meaning they have nowhere else; a rename or an import alias would change
  behavior.
- **A conversion interface like Rust's `From`** is implicit and needs coherence
  rules for who may declare a conversion.

The operand is a postfix expression after a postfix operator, so binary
operators still apply to the payload: `f() or_return + 1` keeps its meaning. The
cost is that a member of a bare `or_return`'s payload needs parentheses,
`(f() or_return).len()`. A member call on a propagated value is short enough
to bind first or parenthesise, and the diagnostic suggests the parentheses.

A replacement drops the error it replaces: `f() or_return .Bad` discards what
`f` returned. No lint asks for a mapper there. The replacement is written at
the site, as the switch it stands for was, and a warning against a construct
the programmer chose has no spelling that silences it other than the longer
form it was added to replace. A caller that wants the payload kept writes the
variant that carries it.

A mapper is whatever can be called with the error. The rule first asked for a
`Callable(C, proc(error: move E) -> F)`, which the checker never enforced: it
writes the call `failure(error)` and checks that. The call is the better rule.
The error is an owned value, and what a call does with one is already
defined: a `move` parameter takes it, and any other reads it and leaves it to
be dropped. Holding the mapper to the `move` signature would reject a
procedure that only reads the error, to count or to format it, one whose
parameter is a `$T`, and one with defaulted parameters after the error. Each
is called by hand without a wrapper, and a wrapper is all the stricter rule
would add. `Result.map_error` keeps the exact signature, since it is an
ordinary generic procedure and its bound has to name one. A mapper that asks
for a place or for a pointer is still rejected, by the call.

A place's error is copied for a mapper that only reads it, too. Lending the
place's own would save that copy on the failure path and let a move-only
error be mapped where it lies, but the copy would then depend on the mapper's
parameter mode, where [Operator ownership](design.md#operator-ownership) decides
it from the operand alone. `move(x) or_return f` maps without a copy.

`Option.ok_or` stays after the failure operand took over propagation. A
failure operand adapts an absence only where it returns. An `Option` that
becomes a `Result` value has no such site: it is stored, passed to a
procedure that takes a `Result`, or switched on. Without `ok_or` each of those
is a switch of its own, and `map_error` keeps the same job for a `Result`. Its
cost is the eager argument, which is built on every call, so it suits a cheap
error such as an enum value. An expensive error belongs after `or_return` or in
a switch. A lazy `ok_or_else` taking a callable was not added, since a switch
already writes that case plainly.

### Lending what an `Option` holds

`or_else` on a place copies the payload, and a pointer to it took a `switch` in a
procedure of its own. `Option.find` and `find_mut` do that switch, under the names
a map uses for the same question. Reading only a field of `h.big or_else
panic("none")` could have been made free instead, but whether a copy is made
would then depend on what surrounds the operator. An `&` that reaches through
`or_else` would have needed a rule for the fallback, which is no part of the
`Option`. `Result` has no `find`: a stored `Result` is rare, and a lookup that
answers `.none` would drop the error unseen. The copy-cost warning names a `switch`
for one, which binds the payload in place and has the error at hand.

The signature `-> Option(^T)` inside `impl Option($T)` was rejected before, since
the methods of each instance were resolved with it and so asked for the next
instance, without end. Such a method now [waits for a
call](design.md#generics), which any generic type may use.

### `Status(E)`

A procedure that only fails returned `Result(Unit, E)`, so the empty type
appeared in every such signature and every body ended in `return .ok;`.
`Status(E)` was first a fallible union of its own shape, since a type alias
took no parameters, and a generic procedure over `Result($T, $E)` did not accept
one. It is now the [parametric alias](#parametric-aliases)
`Status :: Result(Unit, $E)`, so there is one type, one `map_error`, and one
set of generic code; only the shorter name remains. A second name for `Unit`,
which [A `()` unit type](#a--unit-type) rejected, would not have helped: the
signature still names the empty type. `Outcome` was the alternative name;
`Status` was kept although it can be misread as a process exit status.

A body whose success carries nothing may reach its end, which returns that
success. Every failure in such a procedure is written explicitly, so the end
has one meaning, as in a procedure with no result. A success that carries
`Unit` has one value too, so `Result(Unit, E)` and `Option(Unit)` are covered
and print `.ok` and `.some` as a payloadless variant does: `Unit` is the
payload reflection already reports for a payloadless variant, and treating the
two alike in returns, printing, and layout keeps `Status(E)` and
`Result(Unit, E)` from differing in anything but their names. The rule reads
the result as written rather than the instance, so a body generic over
`Result(T, E)` does not gain it where `T` is `Unit`: a body whose meaning
changed with its instance would be valid in some and an error in others.

### Success returns

`return .ok(x);` and `return .some(x);` named the one variant a success could
be, so [Success returns](design.md#success-returns) let `return x;` build it.
The form of the expression decides before its type does, so a constant or a
literal is never compared with the result, and a variant construction keeps its
meaning. A value that is already the whole result is returned unchanged; the
alternative, always wrapping, would make `return other_result;` a type error.

Only the success is implicit. A failure built from a value's type would choose
a variant by type, which [the failure operand](#the-failure-operand-of-or_return)
rejected for `or_return`, and it would make `Result(int, int)` ambiguous.
Swift and Zig also make the success path the plain one. Zig coerces an error
value by its type as well, which works there because error sets are a kind of
type of their own; a Loke failure payload is an ordinary type that a success
payload may share.

`nil` is excluded because several languages spell an optional pointer's absence
with it (Zig's `?*T`, Swift, Kotlin), while in Loke `nil` is the null unchecked
address, not a failure. A checked reference cannot hold it, so in an
`Option(^T)` `return nil;` is an error either way, but in an `Option(rawptr)`
wrapping would silently turn it from absence into `.some(nil)`.

A wrapped return takes its value as the plain statement does, so an owned
local transfers. Making a return copy where the same statement without a
wrapper would move would be a difference nobody could see in the source. The
written `return .ok(x);` once did copy, as a construction anywhere else does,
until [returned constructions](#returned-constructions) removed that
difference too.

Generic bodies are monomorphized, so the choice between success and error
could otherwise depend on the instance: in a body over `Result(T, E)`,
`return error;` is an error for most instances and a success where `T` and `E`
are the same type. Excluding results that name a generic argument keeps the
meaning of the body the same in every instance. A result whose failure carries
nothing, such as `Option(T)`, has only one payload to build, so it keeps the
shorthand.

### Returned constructions

`return list;` moved a local, and `return .ok(list);`, `return .err(list);`, and
`return Pair{list, 1};` cloned it, because a construction copies a place
operand wherever it is written. A procedure that fills several locals and
returns them in a record is an ordinary procedure, and it either allocated on
its way out or wrote `move(...)` around every operand. For a move-only value
the construction was an error until the `move` was written.
[Returned constructions](design.md#returned-constructions) transfers such an
operand.

`return` is where this is safe to do without asking. Nothing follows it but
scope-exit actions, so the local has no later reader that the transfer could
surprise, apart from a deferred statement, which is reported. The rule is the
`move` the programmer would have written, and so inherits `move`'s checks
instead of adding its own.

That choice makes two programs that compiled into errors: a deferred statement
that reads the local, and a local in a region that ends with the procedure.
Both compiled only because the construction cloned, and both already drew the
copy-cost warning. Keeping the clone for those two cases would break nothing,
but `return .ok(list);` and `return list;` would then still differ, in the
cases hardest to see. The plain statement rejects both, so the construction
does.

A local the returned value names twice is copied as before. Transferring the
last use and copying the earlier ones would need an evaluation-order rule
inside one expression, and making it an error would reject
`Pair{list, list.len()}`, which is clear as written. Counting names needs no
flow analysis and is easy to predict. The cost is that
`return .ok(list) if list.len() > 0 else .err(.Empty);` still clones.

The rule stops at `return`. `p := Pair{list, 1};` is a binding, where
[last-use transfer](design.md#last-use-transfer) decides by liveness whether
`list` is copied
([Last-use transfer of construction operands](#last-use-transfer-of-construction-operands)).
A call's argument is not an operand either: the callee decides how it takes
its parameter, and `return wrap(list);` means what `wrap(list)` means anywhere.

### Last-use transfer of construction operands

`third := second;` moved a local at its last use, and `p := Pair{list, 1};`
cloned `list` when nothing read it again, because
[last-use transfer](design.md#last-use-transfer) covered only the bound value
itself. A procedure that fills several locals and assembles them into a record
or a result it goes on using allocated once per operand, or wrote `move(...)`
around each. The rule now covers the operands of a bound or assigned
construction.

The operands are those of a
[returned construction](design.md#returned-constructions), so one definition
says what a construction can take from a local, and a local named twice is
copied for the same reason as there. The liveness analysis sees the reads of
one statement in evaluation order and could move the `list` of
`Pair{list.len(), list}` while copying that of `Pair{list, list.len()}`.
Counting names gives both the answer the returned rule gives, and predicting a
copy needs no evaluation-order rule.

The rule stops at a binding or an assignment because the exclusions are judged
on a destination. A `via` is written on the destination's declaration, and a
stored borrow is one the destination keeps. A construction that is a call's
argument has a temporary for a destination, and how the callee keeps it is the
call's business, so its operands are copied as before. A
[container insertion](design.md#container-insertion), `box`, and `shared` are
left out too ([An insertion clones at a last use](#an-insertion-clones-at-a-last-use)).

It stays a second rule beside the returned one. Nothing follows a `return` but
deferred statements, so that rule moves without asking about liveness and
reports a deferred read. Last-use transfer replaces a copy that is valid as
written, so a later read, deferred or not, keeps the copy. Merging them would
either let `return .ok(list);` clone silently under a `defer`, which the
returned rule exists to prevent, or reject a bound construction whose operand
is read afterwards, which is ordinary code. For the same reason a move-only
operand still needs its `move` here and not in a `return`: whether a program
compiles should not depend on what a later statement reads.

The transfer is the `move` the programmer could have written and inherits its
checks, as the transfer of a whole local does. Two programs that compiled
through the clone are errors: a borrow of the local that a callee stored
through a pointer and that is still in use, and a destination that outlives the
region backing the local, since the moved value keeps its allocator where the
clone took the destination's. Both were already errors for `copy := list;`.
A borrow the procedure itself stores keeps the copy instead, by the exclusion.

### Taking one field from a temporary

Each big-integer division operator needed only one half of a result. Writing
`return divide(a, b).quotient;` clones the field. Use
[destructuring](design.md#destructuring) to transfer it.

```loke
quotient, _ := divide(a, b);
return quotient;
```

A record of a dozen fields is awkward to take apart by position. Bind it, and
take the field out by name with [`exchange`](design.md#exchange), which leaves a
zero value for the record to drop:

```loke
shown := preview(game);
charm := exchange(inout shown.charm, .none);
```

Where the field is only read, neither is needed: a borrow of it, such as
[`Option.find`](design.md#operator-ownership) takes, copies nothing.
The copy-cost warning names both forms.

Making the selection itself a transfer was considered and rejected on
2026-12-27. Whether an expression copies or transfers follows from whether it is
a place, and a field is one, whatever holds it. A field that is a place to
borrow from and a value to take would need its own answer at every
site that copies, in the checker, the borrow and region analyses, compile-time
evaluation, and the backend, to save one line.

Keep the choice explicit. [Last-use transfer](design.md#last-use-transfer)
hands over a whole local. Taking a record apart also decides who drops the
other fields. Destructuring drops the remainder once and requires a record whose
field order the caller may use and whose lifecycle belongs to its fields.
Selection by name works even on a record with a custom copy or drop hook.

The difference matters even for a pair of plain dynamic arrays. A clone can
return an array built in a local arena by copying its elements into the
result allocator. Transferring that field would let the array outlive its
[region](design.md#allocator-regions-and-region-provenance) and must be
rejected.

### A range's slots copy what was written

`[3]Tag{0..<3 = tag}` copies `tag` into each slot
([Fixed arrays](design.md#fixed-arrays)). Until 2026-11-27 the compiler copied
it into the first and cloned the other slots from that copy, which the
specification did not decide either way. A copy hook that returns its source's
value cannot tell the two apart, but one that does not, by counting its
generations say, gave `1 2 2` where the literal reads as three copies of one
value. `Enum_Array.filled` built its slots in a `Small_Array` to get `1 1 1`,
and is now one literal.

A temporary still goes to the first slot as it is. Copying it into every slot
and then dropping it would be the uniform rule, at the price of a copy and a
drop that nothing needs, and [how many implicit copies
run](design.md#lifecycle-hooks-and-resource-types) is already unspecified. A
written `tag.clone()` is such a temporary.

The [copy-cost warning](compiler-guide.md#copy-cost-diagnostics) is not given
for a range of several slots. Its advice is to write `clone()` where the copy
is intended, and a range cannot be written without intending its copies: the
same literal with `tag.clone()` makes as many.

### An insertion clones at a last use

`out.append(list);`, `out.append(Pair{list, 1});`, and `node := box(list);`
clone `list` even when nothing reads it again, and `move(list)` is how a
program hands it over. Extending
[last-use transfer](design.md#last-use-transfer) to an insertion, `box`, and
`shared` was considered and declined on 2026-11-22, for two reasons.

A clone into a container allocates from the container's provider, and a `box`
or `shared` from the allocator it is given, so the element is backed by the
region that holds it. A move keeps the local's own allocator. A binding keeps
its clone when the destination has a `via`, which is written at the
declaration. A container's provider belongs to its value, so the same test
would need the lifecycle analysis to know both regions and to keep the copy
wherever it could not prove them one. Whether a statement allocates would then
depend on what the checker can prove about two allocators, which a reader of
the statement cannot see.

An insertion is also a call, and an argument given to a `move` parameter needs
a written `move`, so that a call shows what it gives away. A transfer here
would be the one argument that moves unwritten.

### `errdefer`

`defer if (failed)` left the flag to the programmer, who had to set it on every
failure path. `errdefer` runs when the procedure returns its failure variant,
decided by the returned value's tag, so `return .err(e)` and returning a saved
outcome behave alike. Its spelling follows Zig: one reserved word, found by
search, shaped like `defer`. Unlike Zig's, it also runs during panic unwinding:
it exists to undo incomplete work, a panic leaves work as incomplete as a
failure return does, and `defer` already runs there. Binding the error, Zig's
`errdefer |err|`, [waits for a program](future-plans.md#binding-the-error-in-errdefer)
whose cleanup depends on which error it is.

Once a success return has walked past an `errdefer`, it is retired: a panic in
an older cleanup does not bring it back. Scope exit is one LIFO traversal, and
an action it passed is behind it, as with the ordinary scope exit that already
discards an `errdefer`. Running it then would undo work after the newer
cleanups that depended on that work had already run.

### A fallible `main`

`or_return` needs a fallible result, so a `main` returning nothing or an `i32`
ended every program that could fail in a switch, and examples that printed the
error forgot the status. A `main` returning `Status(E)` reports the
failure the way a formatted panic reports its arguments, after cleanup, and
exits 1. The success arm carries nothing because there is nowhere for a value
to go.

### One result

A procedure returns at most one value. Several results form an anonymous record
and use the same destructuring as other records. That removes separate rules
for result lists and implicitly initialized named-result locals.

Labeled result names participate in type identity: `(width: int, height: int)`
is not `(height: int, width: int)`. Keeping the same identity when a record is
stored or returned prevents field-name changes from silently reinterpreting it.

### Records without field names

Unlabeled records serve results whose names callers would immediately discard
through destructuring. They are structural records with positions instead of
names, not a separate tuple model.

Only destructuring and positional construction access their fields; there is
no `.0` selector. `(T)` remains grouping, so an unlabeled record needs at least
two fields. A labeled record can implicitly lose its names, but the reverse
conversion and conversion between different labels are absent. All fields must
be labeled or all unlabeled. See [Anonymous records](design.md#anonymous-records).

### Structs declare, parentheses describe

A struct is nominal and belongs to a package. That ownership supports private
fields, hooks, `@(move_only)`, and changes to field order without changing outside
callers. An anonymous record describes a structural value without those rights.

Combining the two would either weaken encapsulation or make every returned pair
a declaration. Instead, `struct` declares a type and parentheses describe one.
Inline anonymous `struct { ... }` types and `distinct` over anonymous records
would add nominal identities without useful ownership, so they are rejected.

### Ordered anonymous records

Sorting by `(priority, id)` would otherwise need a comparator. An anonymous
record has no encapsulation to protect, and its field order is its identity, so
lexicographic order is the only one it can mean. A struct may reorder its
fields, so it keeps writing its own `<`.

The first unequal field decides, rather than the first field where either
operand is less. A record of one float then orders exactly as the float does,
NaN included, and the four operators need only each field's `==` and `<`, as
`Ordered` provides. A field whose type declares its own comparison
makes the record unordered. Comparing that field by the built-in operator would
contradict its type, and calling the type's operators would make record order
run user code; that can come later if programs need it. See
[Comparison operators](design.md#comparison-operators).

### A borrowed method's value is an ordinary procedure

`Type.method` for a `self: ^` method has the type of a free procedure taking a
`^Type`, and a call through it writes `method(&value)`
([Receiver forms](design.md#receiver-forms)). It used to take the value too,
which took a type of its own: it printed as the pointer signature, converted to
it and not back, and had another `typeid`. The alternative of marking the
variable instead would have needed rules for a copy, an array element and a
generic parameter. With one type, a procedure type means one thing, and the
borrow shows at a call that does not name the method.

### Methods on structural types

An anonymous record or union belongs to no package, so an `impl` on one is an
[extension](design.md#methods-and-implementation-blocks), as one on `int` is.
Rejecting it would make a structural type the one type that cannot be
extended, though extending it grants nothing that "Structs declare, parentheses
describe" protects: an extension adds no hook, sees no private field, and stays
in its own package. Inside that package it reaches every spelling of the shape,
which is what an extension of `[2]int` does too.

For the same reason a structural type counts as built-in for
[operator lookup](design.md#operator-lookup-and-overload-resolution): an
extension `==` or `<` cannot change how it compares. Its equality and order
come from its parts, as an array's do, and part comparison already ignores
extensions. Letting a top-level extension win would make `a == b` and
`[1]T{a} == [1]T{b}` disagree, and make one shape compare differently in each
package that extends it.

### Anonymous unions

A procedure whose result has several outcomes needed a declared union even when
no other code named it, and a set of errors from different packages needed one
for each combination. [Anonymous unions](design.md#anonymous-unions) are to
named unions what anonymous records are to structs: parentheses describe one,
`union` declares one.

The alternatives keep their labels. An unordered set of payload types, `(A |
B)`, would need type-based matching and set normalization, and could not keep
two alternatives with one payload type apart, which `(read: io.Error |
log_write: io.Error)` does. The colon is required so that `(a | b)` stays an
expression.

A type-based form beside the labelled one, `(int | string)` chosen by payload
type as [Odin's unions](https://odin-lang.org/docs/overview/#unions) are, was
first deferred and then declined on 2026-11-27. Labels with
[widening](#widening-by-label) already compose error sets, so the second form
would add no program, only a second set of rules: identity as an unordered set,
with nested sums flattened and duplicates collapsed; injection by exact type
identity, with an explicit choice for a literal several alternatives admit, such
as `1` for `(i32 | i64)`; a type-based `case` that stays exhaustive; and
constraints for generic inference, which cannot guess a unique `$A, $B`
decomposition of a set. A program that selects by type writes the label the
type would have been, and one that needs the same payload type twice can.

Identity is ordered for the reason a record's is: the order is the one
reflection reports, and making two orders one type would need a canonical order
that the source no longer shows. Converting between orders and between sets of labels is
[widening](#widening-by-label).

An anonymous union carries no attributes, so it is never fallible. A failure
policy is the job of `Result`, `Option`, and a named union with `@(failure=)`;
an attribute on a structural type would become part of its identity, and two
otherwise equal types would differ only by it. An anonymous union is therefore
used as data, or as the error payload of a `Result`, where the
[failure operand](#the-failure-operand-of-or_return) already wraps into it.

Nor do anonymous unions replace `Result`, `Option`, and `Status`. The labels
would differ per API, so `map_error`, `ok_or`, and any code generic over a
result would need a protocol to find the success and the failure, which the
nominal generics give for nothing. The failure, zero, and acknowledgment
properties would join the structural identity, callers would lose the uniform
`.ok` and `.err`, and `Result(File, io.Error)` would grow into an attributed
inline union. A flat union with marked failures, `(T | Error(E))`, is worse:
flattening merges a nested result into one layer, so one `or_return` would
take both an outer and an inner failure, and an `Error(X)` returned as a
generic success would read as a failure.

### Widening by label

Without a conversion, every helper over a smaller error set needed its own
`or_return .name` at each caller, or one application-wide union that every
helper over-reported. [Widening by label](design.md#widening-by-label) lets a
bare `or_return` propagate a helper's set into any set that contains it, so a
helper reports exactly what it can fail with.

It is not the variant inference that
[the failure operand](#the-failure-operand-of-or_return) rejected. The label and
the payload type are written on both sides, so adding an alternative to the
destination changes no existing conversion, and adding one to the source,
renaming a label, or changing a payload type is a diagnostic at each site whose
destination lacks it, naming the alternative.

The rule matches exact payload types, not assignable ones. A payload that
converted on the way, such as a `string` into a `string_view` alternative,
would need a conversion per alternative and a borrow the source never had, and
would make a nested anonymous union widen through its parent, which the record
rule does not do either. Named unions stay out because their variant names
belong to their declaration: two packages' `io:` variants need not mean the
same thing, while an anonymous union's labels are its whole identity.

A comparison widens as well: the comparison rule already asks only that one
operand be assignable to the other, and two values with the same label compare
as the same alternative.

A place is copied at its own type rather than at the destination's, so a
source that is copyable widens into a destination with a move-only alternative
it does not have. An argument to a value parameter is lent, as any argument
is, so it is widened without a copy. The conversion does not reach through
containers, since a `[dynamic]` of the wider union has a different element
size; that rebuilds the container, which is a loop the program writes.

### Combining error sets

Keep the caller's choice of error labels explicit. In
[`orders.loke`](../examples/orders.loke), `place` repeats five labels from
two helpers. The proposed `(..Line_Error | ..Stock_Error | limit: Limit_Error)`
would save those repetitions, but would also let a helper change the
caller's result type by reordering its labels. Order is part of an
[anonymous union's identity](design.md#anonymous-unions) and is visible
to reflection. Widening already tolerates that edit inside the helper.

Merging duplicate labels would lose information. If both helpers add
`missing: string`, one might name a missing field and the other a missing
stock item. A shared spelling and payload type cannot decide whether to
report them together. Rejecting duplicates would force the decision only
when the second label arrived, possibly several callers away.

When callers want the helper's entire set to follow its changes, give the
set an alias and [wrap it](design.md#the-failure-operand).

```loke
Order_Error :: (line: Line_Error | stock: Stock_Error | limit: Limit_Error);

order := parse_order(line) or_return .line;
cost := quote(stock, order) or_return .stock;
```

This keeps the source of each failure and costs a nested switch to
inspect it. A flat API can keep its own list and choose which changes to
pass on. Neither form needs a new `error_of` query or a way to bind the
remaining alternatives of a generic union.

### Structural patterns

Without bindings, a helper over "a value or nothing" took a named union such as
`Option(T)` or one concrete shape, so an anonymous union could not reach generic
code by its own spelling. A `$` inside a [structural
pattern](design.md#specialization) makes the shape the constraint, as `[]$E`
already does for a slice.

The matching follows each type's own conversions, so a pattern accepts what a
concrete parameter of the produced type would. A record's identity is its
ordered fields and it converts only by dropping labels, so a record pattern
needs the same labels in the same order, and an unlabeled one takes any record
by position. A union converts by widening, so a union pattern takes any
argument whose alternatives it has, in any order, and binds each payload by its
label. Binding by label rather than position also means a reordered union
binds the same names, which positional binding would silently swap. Named types
stay out for the reason they stay out of widening: their fields and variants
belong to a declaration, which `Option($T)` already matches.

### Arguments typed after inference

An implicit selector or a typeless literal has no type of its own; it takes its
parameter's. A generic parameter written `Option(T)` has none until `T` is
inferred, so before [Arguments typed after
inference](design.md#arguments-typed-after-inference) such an argument could
fill only a parameter whose type named no `$` parameter, and
`value_or(x, .some(y))` against `proc(value: $T, fallback: Option(T))` was
rejected though `x` alone settles `T`. `linalg.quaternion_between` became a
procedure group with a plain `Vector3(T)` parameter for that reason, where one
procedure with an `Option(Vector3(T))` default would say what it means.

Letting the argument wait costs nothing in meaning, because it contributes
nothing to inference: it has no type to match a pattern against, so typing it
before or after the other arguments cannot change what they bind, and the
result is the same whichever argument is written first. Only typing waits;
arguments still run in written order, so the rule never shows at run time.

The case where the waiting argument is the only one that could bind a `$` name
stays an error. Binding `U` from `.none` against `Option($U)` would have to
guess `U`, and from `.some(5)` it would have to type `5` with no destination
and then read `U` back out of the result: a second, inside-out inference for
one argument shape. Requiring the type to be written, as
`Option(int).none`, keeps inference reading only arguments that have types.

In a group the waiting argument does not take part in choosing the member, as
a destination type does not: selection reads the arguments that have types,
and the chosen member's parameter then checks the one that waited. The
alternative, typing it speculatively against each member and dropping those it
does not fit, would let an implicit selector choose between overloads, which
is exactly what a destination type is denied, and would check one expression
once per member. The cost is that `show(1, .none)` picks the non-parametric
`show_color` from `1` and then rejects `.none`, though a generic member would
have taken it; the error says that the other arguments chose the member.

### An unfixed constant leaves `$T` to the typed arguments

A constant filling `a: $T` used to bind `T` to its default type like any other
argument, so `math.max(x, 0)` with `x: f64` bound `T` to both `f64` and `int`
and was rejected, though `x + 0`, `x < 0`, and `y: f64 = 0` all take the
literal. A literal has a default type only for want of a destination, and here
the other argument supplies one, so [the rule](design.md#procedures-with-inferred-generic-parameters)
is the binary-operand rule applied to a call: the constant converts to the
typed operand's type. Order cannot matter, as it does not for `0 + x`.

Unlike an [argument typed after inference](#arguments-typed-after-inference),
the constant has a type to fall back on, so constants alone still bind `T`, and
it still takes part in ranking, at the rank its conversion has. Among constants
a floating one decides, as `1 + 2.5` is an unfixed float; binding the first
one's default instead would accept `pick(2.5, 1)` and reject `pick(1, 2.5)`.

A `$` parameter such as `$n: T` selects the instance and is read during the
walk, so it cannot wait for a later argument to bind `T`. Constants written
before it bind then, which keeps `pinned(1, 2)` for `proc(x: $T, $n: T)`
meaning what it did.

### Per-variant switch cases

Interpreters walking a tree, protocol handlers, and error reporters often do
the same thing for every alternative: call `area()`, print the payload, or
report the label. Without help that is one case per variant whose bodies differ
only in the payload type, or a `default:` that cannot touch the payload and
silently absorbs a variant added later. [An expanded
case](design.md#per-variant-switch-cases) writes the body once and keeps the
check: each copy is checked against its own payload, so a new variant whose
payload lacks what the body uses is a diagnostic naming it.

It stays inside `switch` rather than adding a construct. A case already binds
a payload under switch ownership, and a static `foreach` already checks one
body per element; the expanded case is those two rules together, so it
inherits their ownership, diagnostics, and control flow instead of defining
its own. Zig's `inline else` does the same for its switch prongs; here the `$`
marks a compile-time binding as it does in a static `foreach` header.

It comes last and covers the rest, because a case that matched some variants
before the explicit ones would make the explicit cases' coverage depend on
order. Field bindings are rejected because the payloads differ in shape. A
payloadless variant binds `Unit{}` so that one body can name `payload` for
every variant, the value `.as(.name)` already gives such a variant.

`variant` is a compile-time descriptor rather than a name the body can use as a
label, since static expansion never synthesizes identifiers. `when` over
`variant.name` or `variant.type` covers the cases that differ. `variants_of(T)`
is the same descriptor as an array, for generic code that walks a union's
shape the way `fields_of` walks a record's.

The descriptor also builds its variant,
[`variant.make(payload)`](design.md#compile-time-reflection). Without it a body
could read every alternative of a union and construct none, so mapping one
union onto another by label, a wire type onto a domain type or one layer's
errors onto the next's, stayed a case per label written by hand. It is an
operation on the descriptor, as `field.get` is, for the same reason `variant`
is a descriptor: no expansion writes the label that `.name(payload)` needs. It
takes one argument for every variant, a `Unit` for a payloadless one, to match
the `payload` an expanded case binds, so `target.make(payload)` is one line
for every alternative. A `make()` with no argument would need a `when` that
`variant.type` cannot decide, since a variant declared with a `Unit` payload
reports the same type. An enum member's descriptor builds nothing: an enum has
no construction to stand for, and `E.from_int` of the member's
`enum_values_of` value already names it as a constant.

Each copy is a case of the same switch, so the copies are basic blocks of one
procedure rather than procedures of their own, and the compiler does nothing to
merge them: that is left to clang, which already does it. Measured on
2026-10-28 with clang 22, at `-opt=size` identical copies are sunk into one
block before code generation, and at `-opt=speed` and `-opt=aggressive` the
machine-level tail merging folds them, so a body that ignores the payload costs
one copy and a body with a `when` costs one copy per distinct branch;
`-opt=none` and `-opt=minimal` keep every copy, as they keep any duplicate.
LLVM's function-merging pass merges whole procedures and measured no effect, so
it is not enabled.

A generic subject can require a union with the bound `where is_union(E)`, so a
wrong argument is reported at the call rather than inside the instance.
Whether a type is a union is a fact about its kind, not something it can do, so
it is a built-in predicate like `is_copyable` instead of an interface. An
interface for it would have no slots, and the compiler would have to supply
its satisfaction. A kind annotation such as `$E: union` was declined too: it
would add parameter syntax for one kind, while the existing `where` clause
already carries the bound and its diagnostics.

### Union argument expansion

A handler set dispatched from several places, such as an event loop's
handlers or a message protocol's, otherwise repeats the same switch at every
site. [`handle(..event)`](design.md#union-argument-expansion) dispatches it in
one expression, exhaustively and by label, to an ordinary procedure group.

It is defined as an expanded case calling the callee with the label as the
argument name, so it adds a spelling, not a mechanism. Ownership, exhaustive
checking, a payloadless variant's `Unit{}`, and the diagnostic naming a
variant without a handler all follow from that definition. The one rule the
switch does not supply is the call's value: every expansion has one result
type, since a call has one type.

Labels become parameter names. That is the coupling a visitor's method names
have with the cases it visits, but checked: renaming a label or a parameter is
a compile error at the expansion. It is also why `(left: int | right: int)`
reaches two members although both payloads are `int`; dispatch by payload type
could not tell them apart. One hazard remains: a new label that matches a
parameter of another member, with a payload type that member accepts,
dispatches to it. The explicit `..` keeps such a group deliberate.

The expansion is the last argument, and what is written before it goes to
every variant's call: `update(inout model, ..event)`, a reducer's shape, and a
handler given a context or an output besides its payload. A receiver could
already carry one such value, but only for handlers written as methods of its
type. A label competes with those arguments as a named argument does, which
needed no rule of its own: a member whose parameter of that name is already
filled does not accept the variant. The operand is still evaluated first,
though it is written last, because the payload must be in hand to select the
call that the other arguments belong to; the switch written out has the same
order. Each argument is checked once per variant, as part of that variant's
call, so it converts to whatever the selected member's parameter wants.
Handlers are procedures, so `return` and
`or_return` in one leave the handler, not the caller; a switch or an expanded
case is the form for the caller's control flow. A member returning a place is
rejected, because each expansion would name a different place.

`..` was chosen over a method such as `answer.dispatch(show)`, which would need
procedure groups as values. A union is never a sequence, so the operand's type
decides between spreading and expanding. A visitor written as
`visit(answer, left = ..., right = ...)` was declined: deriving its parameters
needs compiler support beyond this expansion, every callback and its captures
are evaluated though one body runs, so two `&mut` captures of one place
conflict, and a capture literal per variant is longer than a case.

The library ships no visitor bridge, a `visit(u, visitor)` whose expanded case
calls `visitor.visit(variant, payload)`. Such a procedure is three lines that
any program can write, and it would fix one calling convention where the
language already checks two. An expansion selects a handler by label, with the
visitor as its receiver or as an argument before it. An expanded case selects
by payload type, or by `when` over `variant.name`. Slots named after the labels
would need generated identifiers, which static expansion does not make, and a
handler's parameter name already ties it to its label.

### A lending pack keeps nothing it lends

A [`..^T` pack](design.md#variadic-parameters) exists so that a call can copy
each value itself, where a failure can be returned, instead of the caller copying
it into the pack first. A fallible container append is the reason: it must return
an element copy's allocation failure, and a copy the caller makes before the call
can only panic.

Such a callee keeps copies and what they borrow, so it needs `@(escape=stored)`.
If that level also bounded the pack's own pointers, every call would leave its
arguments borrowed for as long as the container lives, which is the opposite of
what the caller asked for. The pack therefore lends its values only for the call
at any level, and the level bounds what the values hold, as it does for a
`value: T` parameter that receives a copy. A caller of either form keeps its
arguments borrowed only for the call, and what a kept copy borrows for as long as
the copy lives.

A callee that wants to keep a value itself takes a `..T` pack, which copies it in.

### A view of an `inout` result

An `inout` result is a mutable borrow, so while a
[`..dyn I` pack](design.md#variadic-parameters) views one in place, nothing else
may borrow what the call was given. Applied to every type, that would reject
`fmt.println(grid[0], grid[1])` where `operator([])` has only an `inout` form,
though each argument is a number that the caller means to read. A `value: T`
parameter already accepts `f(grid[0], grid[1])` for such a type, because it reads
the number and is done with the borrow, and the pack follows it.

A `string` or a container stays borrowed, in the pack as for a `value: T`
parameter. A `string` could be copied too, since that only retains its storage, but
the two would then differ, and a print would pay two atomic operations for each
such argument.

### A pack never outlives its call

Any [pack](design.md#variadic-parameters) is a temporary built for one call, so
no escape level can let it outlive the call, and a pack's level bounds only what
its elements hold. `@(escape=static)` on a `..int` pack is therefore an error, as
on any parameter whose type reaches no borrow, and the error for keeping such a
pack names the pack's lifetime rather than suggesting a level.

A result that may borrow the pack is an error at the parameter, as it is for a
`..^T` pack's lent values, rather than at each call. The caller wrote only the
operands, not the pack, so an error there would point at code that cannot fix
it; the fix is in the callee, which takes a slice when it means to hand one back.

### Distinct types

A `distinct` type inherits comparisons but no other operators by default.
Comparisons cannot produce a value with the wrong dimension; arithmetic can.
`delegate` exposes a chosen set of underlying operators so a unit type can
permit addition without also permitting meaningless multiplication. This costs
some explicit declarations while keeping representation and meaning separate.

Inheriting a comparison never replaces a declared one that is out of sight. A
`Reverse :: distinct int` with a private reversing `<` used to order by `int`'s
operators in an importing package, with no diagnostic, while its own package
and every sort used the declared `<`: two orders for one type, chosen by where
the comparison is written. A hidden `==` was already refused for the same
reason, so the type has one equality wherever it is compared, and a hidden `<`
now is too. The cost is a conversion, `int(a) < int(b)`, where an importer
really wants the underlying order, which says so.

An [unfixed constant](design.md#unfixed-constants) converts to a distinct type
without a written conversion, and a typed value does not. What `distinct`
guards against is a value of one meaning used as another, an `f64` of seconds
passed as `Meters`. A literal has no type and so no meaning to confuse; its
destination gives it one, as an `int` or an `f32` destination does. Requiring
`Meters(0)` and `id < Id(10)` at every literal would add a conversion that
protects nothing, and would make a distinct type worse to use than the type it
wraps for the one thing they have in common. Go's defined types and Odin's
distinct types take constants the same way.

A named procedure or a procedure literal converts to a distinct procedure type
for the same reason: it is written where it is used and has no role yet. For a
while every procedure value converted, in both directions. That let a `Less`
reach an `Equal` parameter through any plain `proc(a, b: int) -> bool` between
them, which the direct conversion rejected, so `distinct` named a role and
guarded nothing. A procedure value that already has a type now converts as
written, like every other typed value.

What that costs is the unwrapping direction. `f64(m)` names its target, while
the type a distinct procedure type wraps has no name unless the program declares
an alias for it, so the conversion spells the signature. It is rare: a value of
a distinct procedure type is called directly and converts to a `dyn proc` view,
and the conversion is left for storing it where a plain procedure type is
declared, which is where its role is dropped. Keeping only that direction
implicit was the alternative. It closes the same hole, and leaves procedures as
the one distinct type that forgets what it is without saying so.

### One pattern grammar, flat declarations

Binding forms use subsets of one pattern grammar: names and `_`, writable
`&mut` leaves, static `$` leaves, and groups that descend into record fields.
`foreach` supports nested groups because adapters may wrap the yielded value.
A switch case takes one flat list over its payload's fields.
Declarations stay flat: a nested value the program constructed can be unpacked
in another statement, without adding recursive declaration and cleanup rules.

## Removed or narrowed features

### Generics are not ABI surface

Generic declarations have no runtime representation and cannot themselves be
exported or passed as procedure values. Only concrete instantiations reach ABI
lowering. A foreign wrapper exposes a concrete signature, keeping generic
specialization separate from the binary interface.

### Parametric aliases

A plain alias cannot fix one argument of a generic, so a package whose
operations all fail with one error type wrote `Result(T, Error)` in every
signature, and `Status(E)` had to be a union of its own rather than a name for
`Result(Unit, E)`. A [parametric alias](design.md#parametric-aliases) is a
function from arguments to an existing type, not a new type: giving it an
identity would make `Io_Result(int)` and `Result(int, Io_Error)` two types that
convert to each other, which is a `distinct` type, and would bring back the
split that made generic code over `Result` reject a `Status`.

The parameters are the `$` names in order of first appearance rather than a
written list, because the body already says where each one goes and what it
is bound by, as a procedure's `$` parameters do; a list would repeat both and
need a syntax of its own. A name an argument cannot bind, one inside an inline
definition or an array-length expression, would make an application impossible
to match against the type it denotes, so it is rejected where the alias is
declared rather than at the first use.

An application's names resolve where the alias is declared, as a generic
record's fields do, so an alias over a package's private type is as good in an
importer as in its own package. An `impl` over an alias's applications,
`impl Io_Result($T)`, follows the same rule, which was what kept it out at
first: a generic `impl` matched its written arguments one by one in the
`impl`'s scope, and an alias's pattern needs the alias's scope for its body and
the `impl`'s for its arguments. A parameter written through an alias already
matched that way, so the block now matches each instance as a parameter would,
and then asks that its subject denote that very instance, since a pattern
leaves `Io_Error` unread and `Result(int, Other_Error)` must not get the
members. The block is how a package gives its own outcome type methods without
a wrapper type: an importer of `wrap.Wrap($T)` can extend every
`Result(T, wrap.Local)` although it cannot name `Local`. One application,
`impl Io_Result(int)`, is the same kind of block and not a block on a type
resolved by itself, so that it specializes `impl Io_Result($T)` as
`impl Result(int, Io_Error)` would, whichever is written first. Only an
application whose expansion applies a generic `struct` or `union` is such a
block. One over `[$N]u8` would be a block on a shape, which no `impl` is.

An `impl` over a shape, `impl (a: $T, b: $T)` or `impl [$N]u8`, was declined.
A parameter's type may be such a pattern because the call names the procedure.
A method is found from its receiver's type, and a shape belongs to no
declaration, so every lookup on every record, array, or union in the package
would have to try each pattern, and two that both match would need a rule to
order them. A family of shapes has two spellings already: a free procedure
with the pattern as its parameter, and a generic record or union that names
the family and holds its methods.

Diagnostics and `typeid` names spell the expansion, and that is settled, not
left for later. A type is interned once, whatever spelling reached it, so
keeping the alias's name would mean carrying the written syntax beside the type
through every check that may end in a message: initialization, arguments,
overloads, returns, inference. A message would then name one type two ways
depending on the route that reached it, while `typeid`, reflection, and
printing name it one way. The expansion costs little. It is the alias's body
with the arguments written in, so it is no longer than the body, and it shows
what the alias hides, which is often what a mismatch is about: `cannot
initialise string with Result(int, Io_Error)` names the error type a caller
must handle. Clang keeps both spellings, `'X' (aka 'Y')`, for C++ typedefs
whose expansions can run to pages of template arguments; an alias here cannot
grow that way.

The bundled packages do not declare one. `core:io` and eleven others spell
`Result(T, Error)` in full, 51 times in their interface files, 17 of them in
`core:encoding/json`. A `Result($T)` in each would shorten those signatures
and hide the error type one lookup away, in the place a caller reads to learn
what a call can fail with; every diagnostic would still print the expansion;
and `io.Result(int)` beside `json.Result(int)` would be two meanings of a name
that already has one. An application with one error type is where an alias
earns its place, as `Io_Result` does in the examples.

### Colon annotations on inferred generic bindings

`x: $T: Shape` had no specified constraint semantics. Parameter patterns such
as `[]$Element` already describe shape, and `where` clauses filter candidates.
Rejecting the extra colon avoids accepting an annotation that checks nothing;
explicit generic parameters such as `$T: type` keep their ordinary annotation.

### Floating generic arguments use representation identity

A floating generic argument is identified by its converted IEEE-754 encoding.
Positive and negative zero can behave differently, and code can inspect NaN
payloads. Numeric equality would merge observable distinctions and cannot even
identify a NaN with itself. [Generic argument identity](design.md#generic-argument-identity)
uses representation recursively through aggregates; ordinary numeric comparisons
keep their usual meaning.

### Constraint entailment in overload resolution

Constraints decide whether a candidate is viable; structural specialization
decides which viable candidate wins. A tie remains an ambiguity.

Ordering candidates by logical constraint strength would require normalization,
interface expansion, and entailment rules just to select a refinement
automatically. Explicitly naming the refinement keeps overload resolution
predictable without that second ordering system.

### Statement labels and multi-level breaks

`break` and `continue` target the innermost loop. A switch selects and is not a
break target. Multi-level exits use a helper return or an explicit loop condition,
keeping control flow structured without labels.

### `package main` shows its fields

Nothing imports an executable's root, so package-private fields there protect
nothing, yet they hid every field from printing: a first program's
`fmt.println(Point{1, 2})` printed `Point{}`. Making `main` unimportable and its
fields public by default fixes that without a second printed form per type.
Declarations keep the package default, because a public extension exports a
name into its package's scope.

### File-private visibility

The package is the encapsulation boundary. `@(private)` means package-private;
`@(private="file")` would add another visibility level and rules for interacting
with public defaults. Code needing an independent boundary belongs in another
package.

### No public variables

Odin exports a variable as it exports anything else. Loke rejects
`@(public)` on a variable, and a public-default file or foreign block leaves
its variables package-private. [Global write effects](design.md#global-write-effects)
are inferred over the whole program and are not part of a procedure's type,
so with public variables a library that added a write to one of its globals
could break a caller in another package that held a borrow of it, with no
signature changed. A caller can now borrow another package's storage only
through a procedure whose result contract shows that it lends static storage,
and incremental checking has one inferred dependency fewer that signatures
miss. The cost to `core` was `os.args`, a zero-sized view that became a
constant. Read-only public globals were not added to soften the rule: a
constant already covers a value fixed at compile time, and a value computed
at run time is a procedure, which can still change how it is computed. This
was proposed by the language design review of 2026-10-11.

### A public type's private methods meet no slot

A slot was met by an inherent method whatever its visibility, so any importer
could call any private method of a library's public type: it declared an
interface with a slot of that name and called it from a bound generic
procedure or a `dyn` view. Private then meant only that the name was not
written at the call, and a library could not rename or remove a private
method without risking an importer's build.

The rule could instead have asked who supplies the type, so that a library
passing its own value to generic code still reached its private methods. But
a generic instance is checked once and shared, as is a `dyn` witness table,
so the bound would hold or fail by whichever package asked first, and a type
with a private `format` would print one way inside its package and another
outside. [Interface bodies](design.md#interface-bodies) instead decides by the
type: a public type meets a slot only with public methods, everywhere, and a
type no importer can name, a private one or any in a `package main`, keeps
its private methods as candidates, since every value of it comes from its own
package. The cost falls on a library whose own generic code relied on a
private method of its public type: it makes the method public, which shows
the conformance in its interface file, or wraps the value in a private type.
Go reaches a similar place by qualifying an unexported method's name with its
package, so no other package's interface can require it; Loke's slots match
by name, so the type's visibility decides instead.

A public type's private `format` was first allowed and printed by the generated
default, so the type had two printed forms: the written method by name, in its own
package, and the default through `print`. That left open whether an importer's
lookup should reach the default, whether an unused private `format` should warn,
and what a bound generic's direct call in the defining package should reach.
[Printed forms](standard-library.md#printed-forms) refuses it instead: printing is
the one thing a method named `format` is for, so the author makes it public or
renames it, and the questions do not arise.

### A warning for private names in public declarations

A public procedure that returns a private type compiles, and an importer can
call it, but cannot declare a variable of the result's type, store it in a
field, or pass it through a procedure of its own. A public `where` clause
written in private terms, as `core:time`'s `styled` had with
`is_styled(T)`, states a bound the importer can neither read nor name. Both
are almost always accidents: following the references the interface files
make found `fmt.Padded`'s public `fill: Fill`, since made private, and that
`where` clause, since written out. Rust warns on a private type in a public signature; Go
allows an unexported result type, which its documentation then cannot
describe.

[Private names in public declarations](design.md#private-names-in-public-declarations)
makes it a warning, `L0740`, rather than an error, since the code is sound
and occasionally deliberate: a constructor may hand out a value of a type
whose name is withheld so that only its methods are API. An error would also
have no way out short of exporting the name. The interface file still shows
such a declaration, marked private, so an importer can read what it calls.

The warning reads names, not types: a public `Alias :: Inner` is reported
for its private target, but it gives importers a name, so a signature that
writes `Alias` is not. Values are left out because an
importer can write them without the name: a private constant as a default, an
array length, or an attribute's value. A procedure group's members are left
out by name, because a group exports one name over several signatures, as
`thread.spawn` and `runtime.shared` do, but the signatures it exports are
read. `package main` is left out entirely: nothing imports it, and its fields
are public by default, so a warning there would fire on every program that
stores a private enum in a struct.

A generic `impl`'s constant with no written type is the one place the warning
reads a type rather than a name, and its template has no type to read. The
syntax cannot stand in for one: `Corner{}` writes its type, but
`size_of(Corner)` names a type and is an `int`. So the value is checked as a
`$` default is ([Default values](design.md#default-values)): one that names
none of the block's `$` names means the same in every instance and is read at
the declaration, which is where a library's author builds it, usually with no
instance in sight. One that names a `$` name is read per instance, and a type
an instance binds is passed over, since a `$` name names no type. This misses
a private type the value also writes when every instance binds that same type,
as `Twin(T, Corner){}` in a package that only uses `Holder(Corner)`; telling
the two apart would need the value checked against a type no instance binds.
A block no instance uses gives such a value no type, as its members get no
other diagnostic, and is not read; one instance anywhere in the build is
enough, and the warning names the declaration, once, however many instances
show it.

A selection of a member only an instance makes a type, as `Box(T).Hidden` for
`Hidden :: type_of(T{})`, is read the same way wherever it is written, so whether
a generic record's field warns can depend on what the build instantiates: a
library's own build may see nothing that an importer's does. Its template cannot
answer, since `Hidden: T : V` is a value in `Box(int, 0)` and a type in
`Box(type, Point)`, and calling every such selection a private type would warn
about members no instance makes one. A procedure is read in the instances calls
select, not those overload resolution tried, since a candidate passed over is no
part of the program.

### Standard free aliases

`f(x)` uses lexical lookup; `x.f()` uses receiver lookup. Special aliases such
as rewriting `len(x)` to `x.len()` would duplicate spellings and need exceptions
to stop mutating receiver borrows from hiding in free-call syntax.

Built-in types keep ordinary contributed members such as `len`, `cap`, and
`hash`. Even a fixed array's `x.len()` evaluates its receiver; unevaluated
operands belong to operations such as `size_of`.

### `mem.` spellings of the allocation built-ins

Allocation built-ins have one spelling in the universe. A duplicate `mem.make`
or `mem.drop` would add no capability; fallible allocation is already available
through the corresponding `try_` operation.

### `fallthrough`

A switch case stops automatically. Multi-value cases cover shared choices;
shared procedures cover shared work. `fallthrough` would add control-flow and
cleanup exceptions to reintroduce an accidental behavior the switch avoids.

### Promoted struct fields

Odin's `using` on a struct field brings the inner struct's fields into the
outer one's lookup and lets the outer struct stand where the inner one is
expected. Loke kept only the lookup: methods were not promoted and nothing
converted, so a `using` field differed from a plain one by a selector,
`entity.x` for `entity.position.x`. For that it cost a contextual keyword, a
rule for which name wins and when a selector is ambiguous, and an exception in
destructuring and `foreach` bindings, which did not flatten it. A reader of
`entity.x` also could not tell which struct declares `x`.

What went with it is moving a field into a nested struct without editing the
code that reads it. That is paid once per regrouping; the rules were paid by
every program. Composition is written with the field named.

### Named-result initializers

Results are values supplied by `return`, not implicit locals initialized on
procedure entry. A result initializer resembling a parameter default would
attach similar syntax to a different trigger and complicate initialization.

### Reflection beyond fields and enum values

`fields_of`, `enum_values_of`, and `variants_of` cover data shape used by
serialization, bindings, and expanded switch cases. Reflecting procedures,
parameters, requirements, and attributes would need more descriptors and lookup
rules without a demonstrated consumer.
Additional reflection can be introduced when an actual tool needs it.

### Testing for an enum

A binary reader needs to know at compile time whether to decode a field
with `F.from_int(n)`. It can ask whether
[`enum_values_of`](design.md#compile-time-reflection) accepts the field type
with a [validity requirement](design.md#interface-bodies).

```loke
Is_Enum :: interface($T: type) {
	enum_values_of(T) -> _;
}
```

Inside `foreach ($field in fields_of(T))`, bind `F :: field.type;` and
branch on `when (Is_Enum(F))`. The requirement holds even for an empty enum
and for a `distinct` type over an enum. It fails for a payloadless union.
Testing `variants_of(T)` would accept that union too.

This answers the reader's question without a new `is_enum` built-in. A
reader that also admits application-defined decoders can instead require
`(n: u8) T.from_int(n) -> Option(T);` for a byte input.

### Runtime reflection describes shape

`runtime.Type_Info` once carried a `members` table of `Member_Info` records: a
struct's public fields, an enum's values, a union's variants, and a procedure
type's parameters and result. It also carried `bits` and `signed`.
[`type` and `typeid`](design.md#type-and-typeid) now keeps only what printing a
`typeid` and sizing erased storage need.

No value carries a `typeid`, since `any_view` is gone, so every `typeid` is
written as `typeid_of(T)` where `T` is known. There `fields_of`,
`enum_values_of`, and `variants_of` give the same members with their types
usable, which a `typeid` in a table never was. A table reached from an id alone
serves only code that kept the id and discarded the type, such as a registry,
and a registry is filled by a call that has the type: it can store what it
needs, built from `fields_of` in a static `foreach`. Printing never read the
table; a printed value goes through its type's `format`. Meanwhile every
program that called `type_info_of` paid for the tables of every type its
entries named, with their field names, whether or not it read them.

`bits` and `signed` repeated what `kind` and `size` say of an integer, and an
enum's entry now names its backing type in `element`, as a `distinct` type's
names the type it is declared over. `type_info_of` itself stays, because
printing a `typeid` by its name needs a table by id.

What is lost is the only reflection of a procedure type's parameter and result
types, which nothing used.

### Associated interface members use expressions

`T.NAME -> Type;` is an expression requirement. Associated types use the same
form, `T.Element -> type;`, whose result is necessarily compile-time known.
A separate associated-constant declaration grammar adds little to that model.

### What stops an interface composing itself

An interface can name itself, and such an application is false, so something has
to end the check. A depth limit alone does not: `Bad(T) || Bad(T)` under a limit
of 32 asks 2^32 questions. Nor does failing on re-entry to an application already
in progress, since `Bad([]T) || Bad([^]T)` never repeats one. So one outermost
application may enter a fixed number of applications, however they are reached.
The standard library's deepest tree enters 33, so the limit of 16384 is far from
anything real, and a program that reaches it spends a fraction of a second.

A cache on the interface, its arguments, and the lookup package would also bound
the work, and most checks do repeat one. It would not pay: across the test corpus
application checking is under 1% of front-end time, and at most about 6% of one
program, and an answer is not a pure function of that key, since a record still
resolving its fields or a signature on the stack can change it.

### A bound grants what met it

A bare bound already granted its declaration the slots that satisfied it, so a
package could meet an interface for a built-in type with private extensions
and every importer's generic code could call them. An associated constant met
the same way was not granted, and was not even found by the requirement
outside the interface's package, since an expression requirement is checked
with the visibility of the package applying it. `core:math/linalg` meets
`Scalar` for `f32`, `f64`, and `math.Complex` with a private `Real :: f64`, a
private extension because a public one would be exported as `linalg.Real`, the
interface's own name. So `Scalar(f64)` was false in any package that did not
declare its own `Real` for `f64`, and `core:math/dense` declared one for each
of the three types, as every package with generic code over `Scalar` would
have had to.
An associated constant is now found as a slot is when the applying package
sees none, and a bound grants it as it grants a slot
([Interface bodies](design.md#interface-bodies)). The requirement already
makes the member a compile-time constant, usually a type, so the grant hides
nothing at run time; it makes `T.Real` mean in every package what it meant
where the requirement was checked.

`Scalar` also composes `Real(T.Real)`, and an application standing alone in an
interface body contributes its slots. A body bounded by `Scalar(T)` could call
`Real`'s slots on a `T.Real` only when `T.Real` was `T` itself, because the
grant was matched against the bound's own subject. Matching each slot against
the subject of the application that writes it reads "contributing its slots" as
the composition's own wording says: the slots on the type they were checked on.
`core:math/dense` had reached them through helpers bounded by `linalg.Real(R)`,
which a `T.Real` argument satisfies; those helpers are gone.

The grant stays narrow: the members that met a requirement, on the types they
were required of, in the declaration the bound constrains, and only where
ordinary lookup finds nothing. A slot grants the one method that met it, not
every member of its name the slot could have chosen from: a private overload
group once lent the constrained body each private overload, which no slot
ever selected. Operators and other expression requirements keep the applying package's
visibility, widened as a slot's is: a type no importer can name meets them with
its private operators too
([Interface bodies](design.md#interface-bodies)).

### Slot names clash by application

A declaration's slot names do not depend on its arguments, so two slot
declarations of one name are reported where the interface is declared. One
declaration composed twice, as `A(Self, int)` and `A(Self, bool)`, is another
matter: in `Twice($Self, $T) { A(Self, T); A(Self, int); }` the two are one
slot when `T` is `int`, a diamond, and two slots of one name otherwise. Only
the bound arguments tell, so the clash is decided where the interface is
applied, and such an application does not hold
([Interface bodies](design.md#interface-bodies)). Accepting it had let a `dyn`
view carry both slots while a call through it always selected the first.

### A record's bounds reach its `impl` members

`dense.Lu(T)` is declared `where linalg.Scalar(T)`, so no instance exists for
an element type without `T.Real`. A method in `impl Lu($T)` still could not
name `T.Real`, or call `x.abs()` on one, until it restated the bound, because
the record's grant reached only its fields. A restated bound that can never
fail says nothing: it excludes no method, and the interface file already shows
the bound on the record. So a generic record's bare bounds now grant the
members of its `impl` blocks what they grant its fields
([Interface bodies](design.md#interface-bodies)), and `core:math/dense`'s
methods dropped the ten clauses that repeated their record's.

Against it was that a method's bounds were all in its own signature. They
still are, for every bound that can exclude the method
([where clauses](design.md#where-clauses)): `linalg.Vector3($T)` is bounded by
`Numeric(T)`, and its `length` keeps `where Real(T)`. The grant is read where
the record wrote its bounds, in the instance's own scope, so an `impl` in
another package, or one that names the parameter differently, gets the same
members. A procedure that only takes the record has no grant: it is no member
of the type, and a bound in its own signature is what its callers read.

### Requirements reach what slots reach

A slot was met by a private method of a type no importer can name, but an
expression requirement saw only what the applying package could, so a `package
main` type met `Real`'s `sqrt` slot but not `Numeric`'s `+`, and not `Ordered`'s
`<`, until its operators were marked `@(public)`. Every value of such a type comes
from its own package, which is the slot rule's reason for trusting its private
members, and it applies to an operator as much as to a method. The requirement,
and the generic instance it admits, now reach those operators as a slot reaches
methods, while ordinary code in another package still cannot use them. Named
methods stay with slots and the bound's grant, which stays narrow: an operator is
the type's one answer to its syntax, as a sort and a map key already used it
whatever its visibility, while a private method is one of many the type keeps to
itself. The other direction,
narrowing slots to the applying package's visibility, would have made every
`package main` type mark its methods public before generic code could use them.
What settled it was lowering `values.sort()` to `slice.sort`: the member had
always sorted by a private `<`, and `slice.sort`'s `Ordered` bound had to agree.

### A slot states its parameters' attributes

A slot kept its parameters' types and modes and dropped their attributes. A
method that marked a parameter `@(cross_thread)` therefore met a slot that
marked nothing, and a call through the `dyn` view checked nothing, marked or
not: an owner in an arena reached another thread, a reset ended a live region,
and a kept borrow outlived its storage. [`@(cross_thread)`](design.md#cross_thread)
is part of the procedure type so that a call through a procedure value cannot
skip the check, and a slot is the same boundary: the caller sees a signature
and not the body behind it. So [a slot states the attributes](design.md#interface-bodies)
and a call through the view is checked against them.

A method may ask less than its slot and never more, the direction a procedure
converts to a procedure type. Three choices follow the callable view's `call`,
so that a method is held to one rule whichever view reaches it:

- A reset effect is stated exactly, as between procedure types. Letting a
  method that resets nothing meet a slot that says it may would be sound, but
  a slot should not accept what the same signature refuses as a procedure
  type.
- An unwritten level does not meet a slot's `@(escape=none)`, though a
  procedure's inferred contract may meet a written `none` in a procedure type.
  That exception is checked once inference settles, and whether a type meets
  an interface is a compile-time fact overload resolution and `static_assert`
  read before then.
- An attribute a parameter's type does not admit is a requirement that does not
  hold, reported with the application that needed it. The type is bound only
  there, as a generic signature's is, and an application is allowed to be
  false. An unknown attribute needs no type and is an error where it is
  written.

Honoring `@(escape=stored)` needed a destination. A method keeps the argument
in its receiver, which a view hides, so [a view whose slot keeps an argument is
a destination](design.md#retaining-a-borrow) for every call that receives it,
whatever its capability: the subject may hold an atomic that a `self: ^` method
stores through. A view with no such slot stays out, so the views that existed
before lose no precision. The alternative was to make an interface with such a
slot static-only, which would have taken `dyn` away from every sink that keeps
what it is given. A callable view's signature is read the same way, which
closed the same hole there: a capture literal that stored its argument through
a `&mut` capture was called through a `dyn proc` with nothing recorded.

### Headless switch

An `if`/`else if` chain already selects among unrelated conditions. Requiring
a switch subject avoids a second construct with the same purpose.

### `default:` switch arm

`default:` names the fallback arm clearly; `case:` remains accepted. Reserving
`default` avoids ambiguity with a declaration at the end of an arm, where
`default: int = 0;` would otherwise also be valid syntax.

### A default on every open switch

A switch over an integer, a string, or any other type but an enum or a union
must write `default:`. Its cases cannot be shown to cover the subject, so a
value none of them names would otherwise pass through unremarked, and a
forgotten case would look like an intended one. `default:` on a line of its own
says that the rest are ignored. The rule asks nothing about which values are
listed, so `switch (flag) { case true: case false: }` needs the default too: an
`if` already covers a `bool`, and an integer's ranges would need a coverage
analysis for little gain.

### Compiler-defined domain types

Complex numbers, quaternions, and matrices belong in libraries because records
and overloads can express them. SIMD remains built in because its semantics
include target vector operations that a record cannot promise.

### Owning type erasure

[`Box(T)`](design.md#owned-values) already has a meaning for
[`dyn Job`](design.md#borrowed-dynamic-interface-values). It owns the view.
For a local `job` that implements `Job`, the following allocates a box and
copies the view into a second box. Both views borrow the same `job`.

```loke
saved: Box(dyn Job) = box((dyn Job)(&job));
copy := saved.clone();
```

Returning either box would let the borrow escape (`L0526`). Giving
`Box(dyn Job)` ownership of the job itself would change what existing code
copies and drops. It would also lose the uniform rule that a box carries
the borrows of its payload.

An [owner for an erased job](open-questions.md#owning-runtime-polymorphism)
would need a separate construction that takes the concrete value while
its type is known. The compiler can generate the operations that use that
type just as it generates slot calls. The earlier `witness_of` proposal
also specified a layout, slot order, a zero value and a panic on an invalid
witness. Keep those details private until a library needs to handle a
witness independently.

### A `..dyn I` pack views its arguments

A `dyn` view is otherwise written `(dyn I)(&value)`, so that a borrow of a
value is visible where it is made. A call that takes several values of
different types through one interface would then spell that conversion at every
argument of `fmt.println`. Converting the elements of
a `..dyn I` pack keeps that call short without making the conversion general.
The borrow ends with the call expression, as the pack itself does, so nothing
the call site does not show can outlive it. A local or an ordinary parameter
still converts explicitly, because a view held there outlives the expression
that made it. A `..dyn mut I` pack does not convert: a mutable borrow is written
`&mut` at the call, as every other one is.

### User-defined implicit conversions

User-defined conversions are written at the call site. Otherwise an import or
an overload could silently select runtime conversion work, requiring ranking
and chaining rules to contain the effect. Even a special case limited to
unfixed literals adds those interactions for little saved text.

Built-in implicit conversions remain, including owner-to-view borrowing. Their
meaning depends on the source and destination types, not imported conversion
code.

### A read-only-data attribute

Constants materialize as shared read-only storage when runtime indexing,
slicing, or an address requires it. They already provide immutability and
process lifetime, so a separate `@(rodata)` attribute would duplicate them.
The cost is an explicit [materialization](design.md#materialization) rule:
constants are not exclusively compile-time objects, and all uses share one
backing object.

### No octal escapes

Octal escapes added an ambiguous byte-versus-character spelling. Loke's former
`"\377"` encoded the Unicode character `ÿ`, rather than one byte `0xFF`.
`\x` already spells bytes and `\u` characters, so octal escapes are rejected
and the diagnostic points to those alternatives.

### No exponent operator

Odin has no `**`, and Loke does not add one. Its precedence has a trap:
`-2 ** 2` is -4 in Python and an error in JavaScript, and either answer
surprises someone. It would be the one right-associative binary operator. An
integer `**` needs its own overflow rule and an answer for a negative
exponent, and a floating one is `pow`, whose special cases (`pow(NaN, 0)`
is 1) are a library contract rather than an operator's. `^` is taken by
pointers, as in Odin. `math.pow` and `math.pow_f32` name the operation.

### Sized boolean types

Loke has one byte-sized `bool`. Foreign boolean typedefs bind as their actual
integer representation and convert in a wrapper. That handles conventions such
as true being `-1` without pretending every foreign boolean is a wider Loke bool.

### Unchecked union extractions

A union is inspected by exhaustive switch or checked `value.as(.variant)`,
which returns an optional copy. Move-only payloads need a switch. Reading an
inactive payload as an owner could manufacture a container header and later
free an invalid address, so no unchecked extraction is part of ordinary syntax.

Raw representation work remains in `core:unsafe`.

### No runtime type inspection

Nothing in Loke asks a value for its concrete type at run time: there is no
`.(T)` extraction, no `.as(T)` on an erased view, and no switch over types.
Those forms served an open set of types behind `any_view`, and each use has a
better fit. A closed set of alternatives is a union, whose switch is checked
for coverage. A type known where the call is written is a `$T` parameter, which
keeps its static type. A behavior a caller needs from an unknown type is an
interface slot, reached through `dyn`. Inspection on top of these would let a
procedure behave differently for types its signature does not mention, and a
type switch over an open set can never be exhaustive. Printing, the remaining
use, needs only the `format` behavior every printable type has.

### A record's attributes are on its declaration

An attribute used to sit in one of two places, `@(public) Name :: struct @(packed)
{ }`, on the theory that the second position described the type and the first its
name. The theory did not hold: `@(require_results)` describes the type and was
written on the declaration, so one type's attributes could be split across both.
And it bought nothing, since a `struct` is only ever a constant's value and an
inline nominal `union` or `enum` has no use a declared one lacks: every type
attribute was already on a declaration, one token to the right. The merged list does
mix what is about the name (`public`) with what is about the layout (`packed`), and
needs the one rule that a type attribute on an alias is an error.

`move_only` went with it. It was a keyword for a property of the same kind as
`thread_affine`, which made a reserved word and a grammar production out of what an
attribute says, and it could not reach a union, which `@(move_only)` does. The name
stays because "move-only" is the term the specification and the diagnostics use.

The value of `@(align=N)` now sits left of the `$N` that binds it. That reads
backwards, but it is the one such case, and a value on the far side of the name is
what any declaration attribute already is. Earlier spellings are rejected with
`L0750` rather than deprecated with a warning: a language with two spellings for a
release is the problem this removes, and [`-migrate`](compiler-guide.md#common-options)
makes the change mechanical, apart from an inline `union` or `enum`, which needs a
name only its author can give.

### Nominal conformance declarations

Structural interfaces need no `implements` registry. A declaration with no
semantic force would only repeat `static_assert(Interface(Type))` while implying
nominal membership. Giving it force would require a different design for
coherence, generic conformance, and witness construction.

### Choosing between `where` constraints and specialization

Two mechanisms determine whether a generic declaration is applicable:

- **[`where` clauses](design.md#where-clauses)** filter an otherwise matched declaration
  with compile-time Boolean expressions. `N > 2` and `Additive(T)` are the same
  kind of bound. An interface declaration does not add a third constraint
  mechanism; it defines a named, reusable Boolean predicate whose failure can
  identify an individual structural requirement.
- **[Specialization](design.md#specialization)** matches and destructures structural
  shape in a parameter type, as in `values: []$E` or
  `table: ^Table($Key, $Value)`. Because it binds parts and participates in
  overload specificity, it is not merely another predicate.

Use an interface when a capability is reused, when constrained code needs its
members or slots, when a value relation is part of that reusable capability, or
when a per-requirement diagnostic is valuable. Use a direct `where` expression
for a relation local to one declaration, such as `N > 2`.

### A `()` unit type

`Unit :: struct {}` already represents the empty result payload in
`Result(Unit, E)`. A second spelling for a zero-sized type is unnecessary;
`()` is not a type.

### Reviving a variable without a write

A full assignment revives a dead variable; `unsafe.forget` consumes a live
value without cleanup. A separate unsafe operation that marks dead storage live
would mainly let callers bypass conditional drop tracking. It has no demonstrated
use that justifies pretending unwritten storage contains a value.

### Recoverable panics

A panic ends the program: there is no `recover`, `try`, or catch, and none
bounded to a task or a request either. The case for one is a server that would
fail a request and keep running. It was declined for what it would cost
everything else:

- The [panic strategy](design.md#panic-strategy) changes cleanup, not what a
  program computes. A catch would end that. Under `abort`, the default on
  freestanding targets, nothing unwinds to the boundary, so a library that
  recovers would be right in one build and stop the process in the other.
- A panic reports a fault in the program, an index out of range or a failed
  `assert`, not a condition of its input. Unwinding drops the frames between
  the fault and the boundary, but not what the faulting code was writing
  outside them: an `inout` argument, or whatever a `^mut` reaches, is left
  half-written, and nothing would keep the survivor from reading it. The checker
  takes every borrow to end normally. Rust carries `UnwindSafe` and lock
  poisoning for this, and still advises against `catch_unwind` as a general
  `try`.
- The unwind is [not a whole cleanup](design.md#what-the-unwind-runs-and-what-it-does-not).
  It drops no file-scope, `static`, or `thread_local` value, unwinds no other
  thread, and a panic in a `drop` hook or a `defer` during it aborts. Those
  rules are enough for a process that is about to stop, and would each need an
  answer for one that goes on.
- Every `drop` hook and `defer` would have to be right on a path that today
  only ends the process, and a catch invites use as error handling in place of
  [`or_return`](design.md#or_return-operator).

A failure a server expects is an error value. A fault it must survive is
isolated by a [child process](#child-processes), which is also how
[`lokec -test`](#test-procedures) reports more than one failing test.

### Pinning and self-referential types

Graphs, arenas, and records that view their own storage need tools other than
disjoint access. A graph or arena uses stable integer or generational handles
in place of pervasive pointers. A record that owns a buffer and holds views
into it would need address stability and an internal-borrow contract; non-null
pointers do not give either. Offsets and handles need no language feature, as
`json.Document` shows by storing node offsets and computing its views in
accessors, so they come before general pinning or self-referential types, which
wait for a program that offsets and handles cannot serve.

### Hand-written package header files

A public-signature file maintained beside the implementation would duplicate
every public declaration, and the two copies would drift, as C's headers and
their definitions do. The [interface file](compiler-guide.md#interface-files)
gives readers the same view without a second copy: `lokec -api` generates
`api.loki` from the source, `-api-check` fails when it is stale, and no
compilation reads it, so the `.loke` files stay the only authority.

It is checked in rather than generated on demand because people and agents
read what is in the directory, and a command they must first learn about loses
to that; a checked-in file also turns a change to a package's public API into
a diff in the commit that makes it, as Kotlin's API dumps and Android's
`api/current.txt` do. It is Loke rather than Markdown because a reader already
knows the syntax, the editor highlights it, and the signatures are the source's
own, with no headings or fences repeating the names. The `.loki` extension
keeps it out of the package, whose files are its `.loke` files.

### No inline assembly

Odin has inline assembly; Loke does not. An instruction the language cannot
spell is reached two other ways. A routine is written in an assembly file that
a [foreign import](design.md#foreign-system) names, which a link
assembles, and is called like any foreign procedure. A single instruction is a
target intrinsic, a procedure the compiler lowers to the instruction, which the
optimizer can then schedule, fold, and move as it does `Simd(T, N)` arithmetic;
none is declared yet, and the first [waits for a
caller](future-plans.md#target-intrinsics).

Inline assembly sits between the two and costs more than either. Its operands
are bound by a constraint language that is LLVM's, not Loke's, in one of two
syntaxes. The optimizer cannot see into it, so it blocks the folding an
intrinsic allows. The borrow checker cannot see into it either, so every body
holding one would contain unchecked code whose reads and writes the checker
must take on trust, where a foreign call keeps that trust at the call. And a
build's [CPU level](compiler-guide.md#cpu-levels), and each
[`@(cpu_dispatch)`](design.md#cpu_dispatchstring) copy, would need checking
against instructions written as text. What it saves is a call around a short
sequence that no intrinsic covers.

## Changed features

### Reading a carrier under a read-only reborrow

A read-only reborrow prevents writes through another path, but need not prevent
another read. Permitting recognized read-only uses allows `slice.equal(xs, xs)`
without weakening exclusivity. A mutable reborrow still excludes other reads,
which could observe a partially updated value.

### A call's mutable loan is reserved until the call starts

A mutable loan used to start where its argument was evaluated, so
`c.add(c.get())`, `xs.append(xs.len())`, and `put(inout c, c.n + 1)` were
rejected, while `later(c.n, inout c)` was accepted because there the loan came
last. The rejection came from when the loan started, not from an alias the
callee could see: the callee runs after every argument is a finished value. A
method call evaluates its receiver first, so it could never read its own `inout`
receiver in its arguments, and the workaround was a local for each such read.
[Reserving the loan](design.md#weakening-and-reborrows) moves its start to where
the callee's exclusive access starts. Rust's two-phase borrows do the same for a
method's receiver.

- **Reads only.** While the loan is reserved the place may not be written, moved,
  mutably borrowed, or invalidated. The argument already computed its place: a
  later `xs.clear()` or a reassigned pointer would leave the call writing through
  a place that is gone. A write that left the place valid, as `bump(&mut c)` in
  `c.add(bump(&mut c))`, is rejected too, so that what the reserved state allows
  is one rule, a read-only borrow's, and not a list of harmless writes.
- **A borrow handed to the call still conflicts.** `c.rename(c.name)` and
  `xs.append(..xs[:])` pass the callee a view of the place it writes, which is
  the alias the one rule exists to prevent. The conflict is reported at the
  call, as the receiver's modification with the view in use, since the argument
  itself was a legal read.
- **A lent carrier is reserved too.** `poke(p, p^.n)` forms no loan, but lending
  `p` suspends it exactly as `&mut c` borrows `c`, and through a pointer
  `p^.add(p^.n)` is the same call as `c.add(c.n)`. Reserving only loans formed in
  the argument would make a call's legality depend on whether its place is a
  local or reached through a parameter. A carrier in a record passed by value,
  or one operand of a variadic pack, is lent the same way, so it is reserved the
  same way.
- **A computed carrier is not.** In `poke(pick(p), p^.n)` the reborrow of `p`
  belongs to the result of `pick`, which exists from that call on, whatever the
  outer call does with it. Deferring it would need the result of a call that has
  already run to be read-only for a while, which no signature says.
  The same applies to a receiver reached through an
  [`inout` result](design.md#inout-results). In
  `same(inout r).xs.append(same(inout r).xs.len())` the second call asks
  for another mutable borrow of `r` while the first is live. Even an
  accessor that writes nothing returns exclusive access. To use the same
  array twice, find it once with `p := &mut same(inout r).xs;` and write
  `p^.append(p^.len());`. The latter reserves the receiver in the ordinary way.
- **A transfer is not deferred.** `move(c).consume(c.n)` stays a use after the
  move. A move is written where it happens and ends the place for every later
  read. Deferring it would make `move(c)` mean "moved at the end of this call's
  arguments" in one position only, and would let an argument read a value the
  same expression gives away.

### An indexed operand in owned storage is reserved while its index is evaluated

`self.items[self.add()] += 1`, where `add` appends to `items`, used to check
the index against the length `items` had before `add` ran, and to write through
the allocation it had then, which `add` may have freed. The array's storage and
length were read where the operand was written, before the index. They are now
read once the index is a finished value, as a call starts after its arguments
([Evaluation order](design.md#evaluation-order)), so the statement writes the
element `add` appended.

That leaves an operand found inside such storage, as `rows[0].cells` in
`rows[0].cells[add(inout rows)]`: its address is computed before the index, and
growing `rows` frees what it points into. A compound assignment's destination
is found before its right operand in the same way, as `xs[0]` in
`xs[0] += add(inout xs)`, and is reserved by the same rule.

- **The operand is reserved, not found again.** Evaluating every index of a
  place first and finding the place afterwards would accept the statement. It
  would also move each step's bounds check after the indices that follow it,
  where [chained indexing](design.md#multidimensional-arrays) has every step
  check as it is evaluated, and it would make a place mean a path to walk later where a
  [multiple assignment](design.md#evaluation-order) and a
  [reserved argument](design.md#weakening-and-reborrows) both keep the place
  they computed. So the operand is held as a reserved argument is: readable
  until the index is evaluated, and not written.
- **Only owned storage.** A field or a fixed array's element is part of its
  variable and stays where it is whatever is written, and a pointer or a slice
  names storage its own borrow keeps alive. Reserving every indexed operand
  would reject `self.source[self.advance()]`, which nothing can make unsafe.
- **Any write is rejected.** The index may not write the operand or what owns
  its storage, even where that write would free nothing, for the reason a
  reserved loan allows no harmless writes: one rule, a read-only borrow's.
- **A prepared destination is reserved against code, not against the other
  writes.** A multiple assignment prepares every destination before the first
  write, so `xs[0]` in `xs[0], ys[add(inout xs)] = 4, 5;` is found before the
  index that grows `xs`, and a destination in a global array is found before an
  earlier write's `drop` hook or `operator([]=)` appends to that array. Both
  are held as an indexed operand is. The writes themselves are not held
  against: `xs[i], xs[j] = xs[j], xs[i];` writes two places of one array, which
  is what the statement is for, and a write that replaces the storage a later
  destination is in was already an error of its own.

### An index that calls may write the carrier it indexes

A place found through carriers has its indices evaluated after the carriers
were read. Where an index may run a program's code, a call or a hook, the
compiler takes it to write the carrier being indexed, and holds the carrier
as it was read (`prov_capture`): mutably for a place written or mutably
borrowed, read-only for a place only read. It does not ask the
[global write effects](design.md#global-write-effects) what the call writes,
which a 2026-11-01 review of the checker proposed. Those effects name the
globals a call writes, not what it writes through an argument, so they cannot
say that `xs[next(inout n)]` leaves `xs` alone; a summary of what a body
writes through each parameter could, and that is the
[open question about calls](open-questions.md#compositional-loan-construction),
not one of its own. Nor is a program known that the answer would accept.
Probes of 2026-11-28 that store to, compound-assign, mutably borrow, and pass
`&mut h^.cells[f()]` beside a live `p := &mut h^.count`, where `f` takes no
argument, are all accepted as written. With the index `look(h)`, for
`look :: proc(h: ^Holder) -> int`, each is `L0641`, and so is `i := look(h);`
as a statement of its own beside `p`: passing `h` uses all of what it points
to ([Weakening and reborrows](design.md#weakening-and-reborrows)), whatever
field the callee reads, so the error is the call's, which the same
per-parameter summary would narrow, and not the index's.

### A dynamic array's length conflicts with a mutable pointer to its element

`n := d^.len();` beside a live `y := &mut d^[0]` is rejected, though the call reads only the header
and `s.len()` beside `&mut s[0]` is accepted. [Places and overlap](design.md#places-and-overlap) has
an operation on a container header overlap every descendant, and a dynamic array's header is the
storage an element borrow was reached through, where a view's is a value of its own that the element
borrow does not go through. An exception for `len` would leave `cap`, a copy of the header, and every
other reader to be argued one by one, for a program that costs one line to write the other way: take
the length before the borrow.

### A view's constant elements are places only where its start is known

`xs[0]` and `xs[1]` name different storage only relative to where `xs`
starts. Two views sharing one borrow may start at different elements: the
reslice `xs[1:]` names `xs[1]` as its `[0]`. So the rule that
separates constant elements (design.md "Weakening and reborrows") covers only
views whose start is fixed: a parameter, whose binding cannot be reassigned,
and a local view whose reaching definitions all derive from one fresh borrow
of a range by constant reslices. That is the information the compiler already
works out to let a store replace what one element holds, so the rule costs no
new analysis, and through any other view an element stays a possible alias of
every other, as before. Tracking a start for every copy would accept more,
but would make legality depend on how far a value's history is followed.

A constant range of a view is not a place of its own: `v[mut 0:2]` reborrows
all of `v`, so `v[mut 2:4]` beside it is `L0641`, where the same two ranges of
an array are disjoint, named or reached through a pointer
([Places and overlap](design.md#places-and-overlap)). Making them places was
considered on 2026-11-28 and declined. An element has no other spelling, which
is why the rule above exists; a range has
[`split_at_mut`](standard-library.md#splitting-a-mutable-slice), which divides
a view at any index, constant or not, wherever the view starts, and checks the
length once. A rule for ranges would cover less than that, only constant
bounds on a view whose start is known, and would need more than the element
rule has: the view a reslice makes starts inside another view, so each of its
elements would have to be placed against the ranges and elements of the one it
came from, through every reslice between them.

### Each required result is asked about

`@(require_results)` checks each result stored in a local, not merely whether
the variable is ever read. Overwriting an unexamined error must not become valid
because an earlier value was examined. The check reports results no path reads;
values explicitly constructed by the caller do not represent an ignored call
result.

### Unchecked operations need the import

`core:unsafe` is the visible review boundary for operations that discard
lifetime or initialization guarantees. The file using unchecked pointer
conversions, C-pointer access, or `---` must import it.
Converting to raw storage alone does not grant checked access back into it.

A file-level gate makes these operations searchable without adding an unsafe
expression language. `base:` packages are exempt because they implement runtime
facilities and cannot import `core:`.

`([^]u64)(p)` for a `p: ^u8` is gated too, though using its result already
was. `([^]u8)(p)` only forgets where `p` points, while another element type
claims storage `p` never named, and a foreign procedure can be handed that
claim by a file that never indexes the pointer itself. `(^u64)(p)` was gated
for the same reason.

### A copy between partly overlapping places is undefined

A struct, array, or union is copied with `llvm.memcpy`, as clang copies one
for C. Two places of one type either are one place or share no byte, unless
`core:unsafe` converted a pointer into the middle of other storage. So
`llvm.memmove` would define the result only for code that already answers for
its own aliasing, and would take from every checked copy the fact that its two
places are apart, which the optimizer uses to forward and remove copies. C
makes the same choice for struct assignment.

### The interface catalogue is predeclared

A bound used to reach its interface through the package:
`where interfaces.Ordered(T)`, and `dyn interfaces.Iterator(u8)` in a type. The
qualifier said only that the name is an interface, which `where`, `dyn`, and an
interface body already say by position. A qualifier that stays says more:
`meta.Field` and `runtime.Type_Info` tell the two reflection tiers apart.

The catalogue is not a library in the sense of ["Small packages and explicit
imports"](standard-library.md#small-packages-and-explicit-imports) either. Each
interface names what built-in types do through members the compiler contributes.
`foreach` runs over `Iterable`, a `dyn proc` is a `dyn Callable`, a map key is
`Hashable`, and a copy is `Cloneable`'s slot; `Numeric`, `Integral`, `Ordered`,
and the sequence interfaces are the built-in operators, comparisons, and
indexing under a name. That is why the package is in `base:`, and why
[Predeclared names](design.md#predeclared-names) lists its interfaces beside
`Option` and `Result`.

All fourteen are predeclared, not only those a language rule names, because a
reader would otherwise have to remember which of them need the import. Each
stays an ordinary declaration of `base:interfaces`, bound as `Option` is bound
from `base:runtime`. So a program's own `Sequence` shadows the predeclared one,
adding an interface to the catalogue breaks no program, and the qualified name
reaches the catalogue's interface from a package that shadows it. An import
form that brings a package's names in unqualified would have shortened the
bound as well, but it is a mechanism any package could then use to hide where a
name comes from.

The rest of `base:` stays qualified. `runtime.Type_Info` and
`runtime.Source_Code_Location` arrive from built-ins and are seldom written,
and `meta.Field`, `meta.Variant`, and `meta.Enum_Value` are nouns a program
wants for its own types.

### `Uninit(T)` instead of a counted field

[Uninitialized capacity](design.md#uninitialized-capacity) was once an
attribute: `@(initialized = count)` on a fixed array field named a sibling `int`,
and the generated copy, drop, `==`, and `format` visited that many leading
elements, each after checking the count against the array's length. It met the
need in one shape. `Small_Array` was the only record that counted a prefix. A
ring slot, a thread's start block, and the `Shared(T)` control block each wrote
`@(initialized = live) item: [1]T, live: int`, a one-element array and a word
that repeated what a strong count or a pair of indices already said. `Deque`
could not use it at all, because its live elements wrap.

The need under all of them is storage for a `T` that holds no value, which is
what `Uninit(T)` says, like Rust's `MaybeUninit`. Three rules make it sound,
and each is the smallest that does. It has no copy where `T` has a lifecycle,
because copying the bits of a `string` and releasing both would release it
twice. Its drop does nothing, because only the record around it knows what is
there. It carries what `T` borrows, because a container of views must still
end with what they view; that is why a `[^]T` could not stand in for it.

A record holding such storage may write a `hook(copy)`, where a record with a
move-only field may not. A move-only part is a value that promises it is the
only one, and no hook of the holder's can copy it honestly. Storage promises
nothing, and the holder is the one party that knows what it holds.

`unsafe.storage` takes a pointer and gives one, so the mutability of the
result is the operand's and its borrow is the ordinary borrow of a field: the
compiler lowers it to `&pointer^.value` for the one field no source can name.
A form that retyped a `[]Uninit(T)` as a `[]T` would have needed a rule of its
own in the borrow analysis, so a container holds `Uninit([N]T)` and slices the
array it is lent. The operation is named for what it gives and not
`initialized`, since a container asks for the storage as often to write a slot
as to read one.

What it costs is the generated operations. `Small_Array` writes `hook(copy)`,
`hook(drop)`, `==`, and `format` by hand, and a hand-written `hook(drop)` may
read what an element borrows, so an array of views must be declared after what
they view, where the generated drop of a counted prefix was known not to read
them. `Deque` has always had that rule. That is one type's convenience against
an attribute every reader of a record had to know, a count check in every
generated traversal, and a fifth unchecked syntax form.

An invalid representation is undefined behavior rather than a bounded outcome
because a bound would be paid for everywhere and used nowhere. A `bool` is
branched on, an enum switch is closed, and a `^T` is dereferenced without a
test precisely because every value is assumed to be one; promising that an
out-of-range enum runs no arm would need a range check at each switch, and a
stable "some value" for unwritten `---` storage would need every such read
pinned, in checked code that never produces either. The obligation sits where
the bits enter, the `transmute`, the foreign declaration, or the `---`
declaration, which is also the only place a review can see it, and the same
place the import gate already marks. `rune` is deliberately on the other side
of the line: it is a 32-bit integer type, `rune(x)` and rune arithmetic check
only that width, so a surrogate or an out-of-range code point is a value that
text operations reject or replace, not a representation the compiler may
assume away.

`typeid` is on the same side. Its zero must be a value for `typeid{}` to be a
safe zero, and its one consumer, the `type_info_of` lookup, already checks the
range: the reflection table is indexed by an id that comes from data, not from
a branch the compiler controls, so the check costs one compare and a select
and spares every reflection caller an obligation. A forged id therefore reads
as the `Invalid` entry rather than past the table, compares unequal to every
real id, and prints as its number.

### Formatting and logging sinks are `dyn` views

`fmt.Writer` and `log.Logger` are borrowed `dyn mut` views. Records implement
their write slot and keep ordinary type and borrow checks, avoiding raw state
pointers in user-facing adapters.

A formatter uses the sink during its call. A logger provider lends static
storage for process lifetime. Neither requires an owned closure, and neither
view has a null state.

A view costs a call for each formatted piece, even where the sink's type is
known. At `-opt=speed`, `fmt.format_to(w, ", ")` ends in a direct call to the
sink's witness thunk, which LLVM does not inline, though it inlines
`w.write(", ".bytes())`. The `Formattable` call becomes direct first and the
`Sink` call inside it only later, after the last inliner run over that
procedure; `-max-devirt-iterations`, `-O3`, and `alwaysinline` on the thunk
leave the call. Timed on 2026-11-28 with a sink that copies into a fixed
buffer, 200 million writes of `", "` take 530 ms through `fmt.format_to` and
80 ms through `w.write`: about 2 ns a formatted piece. The call would have to
be direct before optimization, which means formatting specialized by sink,
every `format` method once for each sink type it is used with, or an inliner
of the compiler's own for the `core:fmt` entry points. Neither is taken for 2
ns a piece: a sink that grows a buffer or writes a file spends more than that
on the piece, and a loop that writes fixed text to a sink it knows can call
`w.write`.

### A writer sink, not a file sink

[`log.Writer_Sink`](standard-library.md#writer-sink) takes any `io.Writer`
rather than a path. A file is one writer among pipes, buffers, and captured test
output, and `core:log` then needs `core:io` but not `core:fs`. Opening the file,
choosing its path, and rotating it stay with the program, whose factory knows
its own configuration.

A record the writer refuses is dropped and counted. `Sink.write` has nothing to
return it through. Panicking would end the process over a log line, possibly one
written while handling a failure. Falling back to the error stream would mix
those lines with the standard logger's and hide that the file stopped taking
them. A count is cheap, and a program that cares asks `dropped`.

Each line is built in memory before the writer sees it, because `fs.File` keeps
no buffer: writing the pieces would cost a system call each, and a second
process appending to the same file could split a line between them.

A record refused part way, by a disk that fills, leaves bytes the sink cannot
take back. The next record starts with a newline, so the fragment stands on a
line of its own and the next record is not read as part of it. The sink tracks
whether any byte went out rather than starting a new line after every refusal,
which would leave an empty line wherever the writer refused a record whole.
That needs the count `io.write_all`'s `Status` does not carry, so the sink
keeps its own copy of that loop.

### `assert` and `panic` print without `core:fmt`

The printers take `..dyn fmt.Formattable`, but `assert` and `panic` are
built-ins, which a program calls without importing anything. Giving them that
parameter type would make the language core name `core:fmt`, or move
`Formattable`, `Writer`, and `Options` into a `base:` package that `core:fmt`
re-exports, which needs an alias of an interface to name it. A built-in rule
says the same thing with neither: each argument is a value with a printed form,
borrowed for the report and printed through its type's generated thunk, which a
failing `main`'s error already used.

### A checked pointer prints its referent

Every other checked view prints what it views, and a box prints its payload. A
`^T` printing its address made a map loop with one binding print addresses.
A checked pointer is never null, so it prints the value; an unchecked address,
which may be null or dangling, still prints as an address.

### Generated printed forms say what they print

Generated formatting distinguishes values that would otherwise look identical:

- Finite floats include a fraction or exponent, so a printed integer and float
  do not share the same spelling.
- Strings and runes inside aggregates are quoted and escaped, preserving
  element boundaries. A string printed alone remains plain text.
- An anonymous record prints its fields without repeating its type.

Struct formatting includes only public fields because one generated form serves
all packages. A type wanting a different representation declares `format`.
See [Printed forms](standard-library.md#printed-forms).

### Explicit overload groups

Named groups make the overload set visible while each implementation keeps an
ordinary callable name. Ambiguity is diagnosed rather than settled by declaration
order. Methods and operators follow the same resolution rules.

### `+` concatenates strings at runtime

Runtime `+` keeps short text expressions convenient, allocating through the
default allocator. Each concatenation copies its operands, so repeated growth
can be quadratic. Use `String_Builder` for loops or allocator selection.
Copy-cost diagnostics do not measure concatenation's allocation cost.

### No enum arithmetic or bitwise operators

Enum values can have gaps, so arithmetic or bitwise operations can produce a
non-member. Enums remain comparable and ordered; `Bit_Set(Enum)` represents
flag sets, and explicit integer conversion supports representation-level work.

### Closed enums and payloadless unions

Enums are closed sets, allowing exhaustive control flow to guarantee a matching
arm. `Enum.from_int` validates membership and returns an `Option`; foreign or
wire values remain integers until validated. An enum without a zero member has
no zero value.

A member written `_` [reserves a representation](design.md#enumerations). The
compiler already numbered past one and kept its number from being repeated,
while `values()` and `from_int` left it out; what was undecided was whether
that was a rule or an accident of `_` binding no name. It is the rule `_` has
everywhere else: it stands [wherever a name is bound](grammar.md#identifiers),
and in a record it is a padding field, storage kept under no name. Rejecting it
would make an enum body the one binding position that refuses the discard. It
also says something an explicit value on the next member does not. `Write = 2`
leaves a hole, and a later edit may fill the hole with a new member, whose
number an old peer still reads as the retired one; `_` between the two keeps
the number taken, as a `reserved` field number does in a Protocol Buffers
message. The closed set is unchanged, since a reservation is no variant.

Payloadless union variants use bare names. A type name cannot accidentally become
a payloadless variant, so Odin-style `union { int, string }` is diagnosed instead
of silently changing meaning. The older `name:` spelling remains accepted.

### Union layout is the compiler's

design.md once specified a union's bytes: the payload region, then a tag of the
narrowest width holding the declaration index. releasing.md said at the same
time that layout outside the C ABI may change in any release, so a program
asserting `size_of(Option(bool)) == 2` was protected by one document and not by
the other. [Representation](design.md#representation) now leaves the storage to
the compiler.

Checked code loses little, because it never saw the layout. Nothing reads a
tag, a union crosses the foreign boundary only as the null-niche `Option`, and
`unsafe.transmute` already gave a union no compile-time meaning. What a program
could observe was the size, and that stays a constant, though not the same one
in every release.

The other way to make the documents agree was to keep the layout specified and
exempt it from what may change. Further niches could then still be added, each
specified as the null niche is, and each a breaking release. The break would be
silent for the programs it reaches, which are the ones reading bytes through
`unsafe`. Promising less first costs nothing later: a stable layout can be
added for the program that needs one, where a promised layout cannot be
withdrawn quietly. Rust does the same for an enum with no `repr` written.

Three guarantees stay because the language itself depends on them. The size is
one constant for a release and target, so `size_of` means something. A
designated zero is all-zero bytes, as every other zero is, so zero filling
needs no knowledge of the type. And the null niche holds, because foreign
bindings declare a nullable C pointer as an `Option`.

Nothing in the compiler changed with the rule.
[compiler-architecture.md](compiler-architecture.md#union-layout) describes the
layout it chooses. Whether to choose other niches, for `Option(bool)`, an
`Option` of an enum, or a nested `Result`, is an optimization to measure:
padding often takes back the byte a niche saves.

### Integer overflow panics

Integer `+`, `-`, and `*` panic when the mathematical result cannot fit, signed
and unsigned alike. This catches bad sizes and bounds while keeping behavior
independent of optimization level. The cost is an overflow check where the
compiler cannot prove the range; for unsigned arithmetic it is one branch on the
carry flag.

Unsigned arithmetic was once modular, as in C, Go, and Odin. Lengths are `int`,
so unsigned values appear mostly in byte, `u32`, and `u64` code: parsers,
codecs, and bindings. There an unnoticed wrap does harm: `u32(3) - u32(5)` is
4294967294, which converts to `int` without complaint and then sizes an
allocation or bounds a loop. A length that goes below zero is the same bug as a
signed sum that goes past its maximum, and the choice of a type should not decide
whether it is caught. Swift checks both, and so does Zig in its safe modes;
Rust checks both in debug builds only, which makes behavior depend on the build.

Arithmetic that is modular by design — hashing, checksums, random number
generators, multi-word carries — asks for it with `+%`, `-%`, and `*%`, Zig's
spelling. Operators rather than only `math.wrapping_*` calls, because such code
is chains of wrapping steps and must stay readable beside the reference it
implements: `x *% PRIME +% c`, not nested calls. `math.wrapping_*` remains for
generic code and procedure values, and `checked_*` returns an `Option`. The
wrapping operators are integer-only: a rune that wraps is not a character, and a
float has no low bits to keep.

A wrapping operator also replaces the idioms that relied on unsigned wrap.
`c - '0' < 10`, a digit test in one comparison, panics for a byte below `'0'`;
it is written `c >= '0' && c <= '9'`, or `c -% '0' < 10` where the trick is
wanted. Generic code over `Integral` cannot write the constant
`T(0) - T(1)` for an unsigned `T`, even in a branch that never runs for one,
because the fold is checked; `math.wrapping_add(a, T(1)) == T(0)` tests for -1
instead. `Integral` does not require `+%`, so a distinct integer can satisfy it
without one, and generic code wraps through `math.wrapping_*`, which work on
the integer representation.

Shifts remain bit operations and atomic arithmetic keeps its hardware
read-modify-write semantics. See [Integer overflow](design.md#integer-overflow).

### Integer conversions keep the value

Integer conversion preserves the value or fails, whether the operand is a
literal or a runtime variable. Keeping only low bits for runtime values would
make a refactor from constant to variable change behavior silently.

`math.wrap` names truncation and `math.to` offers a checked optional conversion.
Those explicit operations also make wrapping arithmetic possible without
relying on lossy ordinary casts.

### Fused multiply-add is written

A floating-point expression is evaluated as written: `a*b + c` rounds the
product and then the sum, and the compiler never fuses them. A fused result is
usually more accurate but not always wanted. `a*b - a*b` stops being zero when
one product is fused and the other rounded, and the sign of a discriminant
`b*b - 4.0*a*c` can flip. If the compiler chose, the result would change
with the optimization level and the target. C and Go let the implementation
fuse; Rust and Java never do and offer the fused operation by name.

`math.fma(a, b, c)` is that name. It rounds once on every target, so code that
relies on the extra precision, such as an error-free product or a polynomial in
Horner form, says so. It is a procedure rather than an operator because it is
rare outside such kernels and takes three operands. See
[Floating-point operators](design.md#floating-point-operators).

It is computed in integer arithmetic, with the exact product in a `u128`,
instead of calling the C library. Microsoft documents its `fma` as allowed to
round incorrectly, and older versions did on processors without the
instruction; the CRT is linked statically from whichever SDK a build finds.
The baseline x86-64 target has no FMA instruction, so the software path serves
it; it is slower than the instruction, and correct. At `-cpu=x86-64-v3`,
`math.fma` is the instruction, with the same results.

### A dispatched procedure is copied with its callees

A program for distribution is built for `x86-64`, and most processors running
it have `x86-64-v3`, on which `core:math/repro`'s `f64` functions take a fifth
less time with the FMA instruction. [`@(cpu_dispatch)`](design.md#cpu_dispatchstring)
lets one build have both: the marked procedure is emitted once for the build's
level and once for the higher one, and a cached check picks one per call.

The copy takes its callees with it, made the same way, rather than calling
them at the build's level. An exact product is two instructions inside a
kernel's inner loop, so it pays only when the whole kernel is compiled with
FMA and the optimizer can inline it there; and LLVM never inlines a function
into one whose features lack the callee's, so code for the higher level stays
behind the check without any further rule. The alternatives each had a cost
this avoids. Writing the kernels generic over a `fused` constant would thread
a parameter through most of `core:math/repro`'s procedures, and would still
need a way to give one instance other target features. A per-procedure
target attribute, the shape GCC and Rust have, leaves the user to mark every
callee and to keep the marked code from being reached without a check. A
whole second program, a fat binary, multiplies the code and the link for one
package's benefit.

Only a direct call reaches a copy. A call through a procedure value or `dyn`
value reaches the procedure as written, which is correct at any level and
only slower; following values would make a copy of every procedure of a type.
It is correct because a vector wider than 16 bytes then travels by address: LLVM
would pass it in the registers of whichever level each side was compiled for.

`math.fma_is_instruction()` stopped being a constant for this, since a copy
must answer differently from the procedure it copies, which a `when` decided
once could not. In an `if` the optimizer still keeps only the branch taken. In
code without the instruction `fma_instruction` traps rather than becoming
LLVM's call to the C library's `fma`, which is not correctly rounded in every
version a toolchain may link; the `if` keeps any call from reaching it.

The `_f32` functions are not marked: their first approximation in one `f64`
decides almost every argument with no exact product, and their copies measured
no faster. `sqrt` is one instruction at every level.

### The floating-point environment is fixed

Loke code always runs with rounding to nearest, subnormals kept, and
exceptions non-stop ([Floating-point operators](design.md#floating-point-operators)),
and offers no way to change that. Every result the language pins depends on
it: constant folding, compile-time evaluation, and the optimizer all assume
the default environment, as LLVM does for code without `strictfp`. Under
another rounding mode, a sum of two `f64` constants folded at compile time and
the same sum computed at run time would differ, and with an exception unmasked an operation the optimizer
hoisted out of a branch could trap on a path the source never took. A
directed-rounding or interval facility belongs in a library whose operations
name their rounding, not in a mode that changes the meaning of `+`.

Foreign code can still change the state, so the contract is a rule for it:
restore before Loke runs again. Windows starts every process and thread in
this environment. Linux starts a process in it at `exec` and gives a new
thread a copy of its creator's, which is this one wherever Loke code runs, so
no target needs setup at startup. `tests/run/float_environment.loke` checks
it on the main thread and on a started one, on each target.

A C host is the exception the rule cannot reasonably cover: a library is
called by code it did not write, which may run with flush-to-zero for its own
graphics or an exception unmasked for its own debugging. So each procedure
Loke defines with a foreign calling convention guards its own entry, rather
than leaving a scoped enter-and-leave call to every host. Such a call was
the first proposal; a guard cannot be forgotten, and it covers what the call would
miss: a callback reached from a C library that changed the state, and a
thread the host created. When the caller's control bits already match, which
is every call from Loke and from a well-behaved host, the guard costs one
read of MXCSR and a branch; it writes MXCSR only when they differ. The body is
a function no caller may inline, because LLVM assumes the default
environment everywhere in a function without `strictfp` and may move
arithmetic above the switch, where it would run in the caller's environment,
and with an exception unmasked could trap. The flags the call raised are left
raised, as they would be had the host computed the same thing, but nothing
promises them.

The other direction, a call from Loke into foreign code, keeps the rule, since
checking every call would cost every program. A `-debug` build checks it:
after each call to a foreign procedure it reads MXCSR and panics, naming the
procedure, when the control bits changed. That turns a silent wrong result
far from its cause into a report at the call that caused it.

### Which NaN an operation gives is unspecified

[Floating-point operators](design.md#floating-point-operators) pins every
result's bits but a NaN's. IEEE 754 does not say which NaN `a + b` gives when
both operands are NaNs, and LLVM, without which Loke has no optimizer, treats
`+` and `*` as commutative and the result's NaN sign and payload as free.
x86 keeps the first operand's NaN, so a swap the register allocator makes
changes them: at `-opt=speed`, `core:math/linalg`'s `Simd` `m * v` and the
scalar formula it replaced computed the same sums but disagreed in the sign of
a NaN where a positive `math.F32_NAN` met the negative NaN that `inf * 0`
makes, and moving any statement in the test moved the swap. Pinning the NaN
would need a canonicalizing step after every operation that may make one, a
cost on every floating-point expression, for bits no operation but a bit test
reads. A library that wants one NaN, as
[`core:math/repro`](standard-library.md#coremathrepro) does, canonicalizes its
own results.

### SIMD lanes follow the scalar rule

Replacing a scalar kernel with SIMD should not change overflow behavior.
Integer vector arithmetic therefore checks lanes and panics if any overflows;
`+%`, `-%`, and `*%` wrap lane by lane. Byte-lane image and codec kernels that
rely on wrap say so with them rather than through an exemption for unsigned
lanes. Reductions fold through the scalar checked operation so they agree with
the loop they replace. This costs checks but preserves the numerical contract
across optimization strategies.

`simd.from_array` and `simd.to_array` are `unsafe.transmute`: a vector and its
array have the same bytes in the same order, so a conversion between them is a
reinterpretation, and a dedicated intrinsic would be a second one in the
checker, the evaluator, and the backend. Two paths keep the transmute as cheap
as the intrinsic was. The evaluator retypes a vector and its array without
going through their bytes, and the backend reads an aggregate place in place,
at the alignment it has there, instead of copying it into a slot first; the
second helps every aggregate `transmute` of a place.

### A lane-wise count stays in its lane

`math.count_ones` of an integer is an `int`, as a length is. Of a
`Simd(T, N)` it is a `Simd(T, N)`
([Lane-wise bit operations](standard-library.md#lane-wise-bit-operations)).
The other candidate, `Simd(int, N)`, does not exist for most operands: a vector
is at most 64 bytes, so `Simd(int, N)` stops at eight lanes, and the counts of
a `Simd(u8, 64)` have no such type. Keeping the lane type is also what every
lane-wise operator does, and what LLVM's `ctpop`, `ctlz`, and `cttz` return,
so the count needs no conversion before it is shifted by, compared, or summed.
Every count fits: a lane of `W` bits holds `W`.

A rotation's count is a vector of the value's type for the same reason a
shift's is: one count a lane, and a scalar splats. It differs from a shift in
what a negative lane does. A rotation by any count is defined, so it never
panics, where a shift by a negative count is an error.

The power-of-two operations stay scalar. `next_power_of_two` panics where the
power does not fit, and a lane-wise form would need the any-lane rule of the
checked operators for one caller nobody has named.

### Signed shifts stay bit operations

Shifts build masks and pack representations. Bits shifted out are discarded,
including the sign bit, and every non-negative count has a defined result.
Treating a shift as checked multiplication would reject useful expressions such
as `i64(1) << 63`.

A negative signed count panics. Reading it as unsigned made `1 << k` for
`k := -1` quietly zero, which is never what a negative count meant; Go panics
there too. A constant negative count was already an error, so the run-time rule
only makes a variable agree with a constant.

Signed `x << n` equals multiplication by a power of two only when that product
fits. Explicitly separating bit operations from checked arithmetic keeps both
uses predictable.

### Generated `hash` follows generated `==`

A record already compares field by field without a written `==`, so requiring a
written `hash` before it could be a map key cost a hand-written pair for every
key type. The inherent-pair rule exists so one policy holds across packages; a
generated member is inherent, and a structural hash is coherent with structural
equality by construction. A part with its own `==` must bring its own `hash`,
which the generated one calls, so the pair stays coherent at every depth.

A `distinct` type that declares neither half keeps its underlying type's pair,
whether written or generated. A distinct value already compares by that `==`, so
the same `hash` is coherent with it by construction, and rejecting only the
written pair would stop a wrapped type keying a map exactly when its type had
chosen a policy. Declaring one half breaks the pairing, so it requires the other at every depth;
the alternative, taking the missing half from the underlying type, is how a coarser
`==` came to sit beside a `hash` that told equal values apart.

### Structural comparison stops at the first unequal part

A part's own `==` is ordinary code: it can panic, allocate, or write state. If
which parts ran were left open, the compile-time evaluator, which stops at the
first difference, and generated code, which compared every part, gave one
expression two behaviors. Stopping matches `&&` between the parts, which is how
the comparison reads, and how C++'s defaulted `operator==` and Rust's derived
`PartialEq` behave. Running every part would make a cheap leading field unable
to spare a costly later `==`. Only a part whose comparison can run user code
needs a branch; scalar parts still fold into one branch-free `and`, since
skipping them is unobservable.

### Testing a union tag

Keep [equality](design.md#comparison-operators) a property of the operand
types. If `queue.pop()` returns `Option([dynamic]int)`, permitting
`queue.pop() == .none` just because the right operand visibly carries no
payload would make extracting it into `empty := Option([dynamic]int).none;`
break the comparison. A user-defined equality can also give two different
tags the same meaning.

For a tag test, [match the variant](design.md#conditional-patterns). This
pops once and needs no comparison or copy of the array.

```loke
if (case .some = queue.pop()) { panic("expected an empty queue"); }
```

Where a Boolean is needed, `queue.pop().as(.none) != .none` compares an
[`Option(Unit)`](design.md#inspecting-a-union).

### Comparing with one variant

`found == .some(3)` takes the union from `found`
([Comparison operators](design.md#comparison-operators)), as `found == .none` and
`LOKE_OS == .Windows` do. Asking for `Option(int).some(3)` there only repeated a
type that the other side had already given.

The type is all that crosses over. The payload is checked against the variant as
in the qualified form, so `.some(256)` is an error beside an `Option(u8)`. The
comparison is the ordinary one too: two `Option([dynamic]int)` stay incomparable,
and a declared `==` is called. Checking the right operand first, to type the left,
does not make it run first.

Two operands that both wait have nothing to take a type from. Searching the
program for a union with a `some` and a `none` would let a new declaration
change what a comparison means, so one side is written in full. The rule stops at
an operand that is itself a variant or a selector. One nested in a conditional,
`found == (.some(3) if c else .none)`, would need the rule of
[arguments](#arguments-typed-after-inference), and has a plainer spelling in two
comparisons.

### `in` is a comparison, not an additive operator

`in` produces a Boolean, so it shares comparison precedence. Giving it additive
precedence would regroup `x in values + extra` as `(x in values) + extra`, making
the apparent collection expression mean something else. Ranges bind between the
two, as Swift's do, so `c in 'a' ..= 'z'` tests a range while `0 ..< n + 1`
still ends at `n + 1`; no grouping the move changed had a meaning before,
because each put a `bool` at a range's end.

### `<` gives the other orderings

A type that declared only `<` used to keep whatever else applied to `>`, `<=`,
and `>=`: nothing on a struct, and on `Reverse :: distinct int` the built-in
operators of `int`, so `a < b` and `a > b` were both false for one pair of
values with no diagnostic, and a sort disagreed with a written comparison. The
three now [fall back](design.md#operator-declarations) to `<`, as `!=` does to
`==`, which is Swift's `Comparable`: one declaration, and four operators that
cannot disagree.

`<=` is `!(right < left)`, not `left < right || left == right`. The second
needs an `==` that agrees with `<` and runs two user procedures; the first
needs what a sort already assumes of `<`. It is wrong for a partial order,
where two values may be unordered, so such a type declares `<=` and `>=`, and
the built-in `<` of a float derives nothing: a `delegate(<)` on a distinct
`f64` leaves the IEEE operators, under which a NaN fails all four.

The fallback is chosen where the operator is written, as the `!=` one is,
rather than declared on the type as three generated methods. That reaches a
file-scope or extension `<` and mixed operands, such as `2 > version`, and
adds no names to a type's interface. The operands are still evaluated left to
right: `f() > g()` calls `f` first though it passes `g()`'s value first.

Only `<` is a basis. Deriving in every direction, `<` from a lone `>`, would
need a rule for a type that declares two of them inconsistently, and a sort
reads `<` alone.

### Comparisons do not chain

`a == b == false` looks like a chain but a left-associative reading means
`(a == b) == false`. Requiring parentheses or an explicit `&&` avoids that
ambiguity for both equality and ordering comparisons.

### Field order stays inside the declaring package

Positional construction or destructuring of an imported struct would make
field reordering silently swap values at outside call sites. Requiring names
outside the owning package preserves encapsulation. Anonymous records remain
positional because their field order participates in structural identity.

[`@(positional)`](design.md#positional) lets a declaration give that protection
up. For a vector the order of `x`, `y`, `z` is the type's meaning and is already
promised to foreign code as its layout, so naming every field at every literal
bought nothing, and `from_components` only moved the positional list into a
call. The promise is the declaring package's to make, so the opt-in is on the
declaration, not at the use; a use-site escape would let an importer rely on an
order nobody promised. It is not inferred from a struct's fields all being
public, since most such records, a configuration or a parsed header, are told
apart by their names and do get reordered.

### Diverging procedures belong to the declaration

`-> !` lets calls such as `panic` satisfy any expected result position and lets
the checker recognize paths that cannot return. Divergence belongs to the
declaration rather than the procedure-value type: propagating it through values
would require a subtyping rule without an established use.

`-> !` means only that the procedure never returns normally: `panic`, process
exit, an endless loop. It does not mean that the procedure returns an error,
may panic, or succeeds with no payload. `@(noreturn)` would state the same
fact, but an attribute reads as advice about a declaration, and this one
changes typing: the call fits any expected result position and ends the path
it is on. The result position is where a reader looks for what a call gives
back, so that is where it says nothing comes back. `-> never` would be right
only beside a real uninhabited type, with its rules for procedure types and
conversions, which nothing else needs.

### The allocation built-ins follow the `try_` convention

`make`, `box`, and other policy-following forms apply the allocator's failure
policy. Their `try_` counterparts return a failure value. Keeping that convention
across built-ins and libraries makes error handling visible in the name without
forcing every allocation into a separate panic wrapper.

### One type owns a local region

`core:mem` had two region owners until 2026-12-22: `Arena`, and a `Scratch` that
was an `Arena` without `from_buffer`. Both were one pointer to the same control
block. The second name said that a region was temporary, which a variable's name
says as well, and that it was never laid over a caller's buffer, which no caller
needs to know: whoever constructs an arena picks its storage, and the borrow
checker holds the buffer for as long as the arena lives. Against that it cost a
second type, constructor, and fallible twin, "`Arena` or `Scratch`" in every
rule about regions, and a choice between two types that behave alike. A
procedure taking one could not be given the other. A program that wants the name
declares `Scratch :: mem.Arena;`.

### A container keeps its `op`/`try_op` pair

`append`/`try_append`, `reserve`/`try_reserve`, and the rest double a
container's API over a choice of failure policy. Typed fallibility made the
fallible half cheap, a `try_` operation returning a `Result` over an ordinary
library union, and that raised the question of keeping only it, with the policy
chosen where the operation is called:

```text
values.append(item) or_return;    // propagate
must(values.append(item));        // panic, reporting the returned error
_ = values.append(item);          // deliberately accept a failed insertion
```

The pair was kept on 2026-11-27, for three reasons.

- **The allocator's policy is not the caller's to restate.** `append` follows
  its allocator's [`.Panic` or `.Trap` policy](design.md#allocation-failure). A
  generic `must` would panic where a `.Trap` allocator traps, and an
  `Allocator_Error` records the requested size but not the allocator or its
  policy, so no helper could apply the right one.
- **The language keeps the pair everywhere else.** The generated
  [`clone`/`try_clone`](#clone-and-try_clone-stay-a-pair) and the allocation
  built-ins [`box`/`try_box`, `make`/`try_make`, and
  `unsafe.new`/`unsafe.try_new`](#the-allocation-built-ins-follow-the-try_-convention)
  each have both. A container with one spelling would be the one place where
  the name does not say how a failure is handled.
- **The ordinary call would carry the ceremony.** Most insertions follow the
  allocator's policy, and each would be written `must(...)`. The bare statement
  could not stand for it: a statement that panics where the same call in a value
  context returns its error would change policy under a refactoring, and under
  a call through a procedure value.

What it costs is what it always did: two entries for each operation in a
container's API.

### A library hands its allocation failures to the allocator

A package with the same pair of operations needs one of them written over the other,
or every body is written twice. `mem.allocation_failed(error, allocator)` ([The
package](standard-library.md#coremem)) is that step, and was private to the bundled
packages until 2026-12-27. A plain `panic` in its place lost the size of the refused
request and turned a `.Trap` allocator's abort into an unwind. Writing the compressors'
operations and a third-party encoder over it took nothing else, and removed a second
copy of the zlib stream's framing.

- **It takes the allocator, always.** An `Allocator_Error` holds the size and nothing
  of who refused it, so an argument left out could only mean the default allocator,
  and an operation given another would silently report the wrong one.
- **It does not catch the wrong allocator.** Putting the allocator in the error would,
  but every `try_` operation returns the error, now one word, and a caller that
  handles the failure has no use for it. The documentation says what an operation with
  two allocators does.
- **The zero error diverges too.** It means no failure, so there is nothing to report,
  and returning would let a procedure fall out of the switch that has no value to
  return. It reads as an error with no size, which a `try_clone` hook may also give.

### `clone` and `try_clone` stay a pair

The compiler-generated
[`clone`/`try_clone`](design.md#lifecycle-hooks-and-resource-types) has the
shape of a container's `op`/`try_op` pair, which is
[kept as well](#a-container-keeps-its-optry_op-pair). Two further reasons for
keeping the generated pair do not apply to a container.

The pair costs a type author nothing. Both names are generated from the single
`hook(copy)` role, so a record supplies one implementation and receives both
spellings; a container supplies two implementations, two doc entries, and two
test paths per operation. Duplication in the generated pair is two names, not
two bodies.

And the policy-following half is load-bearing rather than convenient. Copy
assignment of a copyable type is *defined* as `try_clone` plus the [allocation
failure policy](design.md#allocation-failure), and
[`Cloneable`](standard-library.md#standard-interface-catalogue) names the
fallible slot, so both halves already have language-level jobs. Deleting
`clone` would not remove the policy call, only move it to every call site that
copies. A container `try_op` carries no equivalent obligation.

### `main` may return an `i32` status

Returning a status from `main` allows normal scope cleanup before the process
exits. `os.exit` terminates immediately and skips cleanup. An `i32` status matches
the process interface and avoids silently narrowing a wider integer.

### `assert` and `panic` print values after the message

A compile-time message plus value arguments can report the failing state
without first allocating a formatted string. Formatting writes directly to the
error stream. `assert` evaluates those arguments only on failure, keeping an
expensive diagnostic expression off the successful path.

### An iterator's yield mode follows from `next`

`next` already determines the item type and whether iteration owns or borrows
it. Reading that information from the signature avoids a redundant `Yield`
descriptor that could disagree. An owned pointer element remains an owned
element; yielding a borrow of it requires another reference level.

### A map's mutable lookup is the marked one

`find` returns a read-only optional reference and `find_mut` a mutable one.
This follows the same convention as `^mut`, `[]mut`, and `iter_mut`: the spelling
that can write is visibly marked.

### Mutable slicing is written `a[mut lo:hi]`

`a[lo:hi]` is read-only; `a[mut lo:hi]` is mutable. The destination type does
not select the capability or change which slicing overload runs, which makes
mutation visible at the call site.

Consequently, `fmt.println(primes[1:4], total(primes[:]))` can use both read-only
slices in one call. It needs no intermediate binding to change a slice's type.

The `mut` sits where the type `[]mut T` puts it. The form was `&mut a[lo:hi]`,
after `&mut x`, but only half of that pair existed: a slice expression is a
value, so `&a[lo:hi]` was an error, and the `&mut` was a slicing mode in the
address operator's spelling beside `&mut xs[i]`, which is the operator and
yields a `^mut T`. As a prefix it also took every suffix after the slice, so a
member needed parentheses, `(&mut a[:]).indexed()`, where `a[mut :].indexed()`
chains as any suffix does. A method, `a.slice_mut(lo, hi)`, would have been a
second way to write the endpoints. The cost is the leading marker: a mutable
borrow passed to a call began with `&mut` or `inout`, and a slice now carries
its `mut` inside the brackets.

### Reversing and numbering a traversal

Swapping the calls in `items.indexed().reversed()` would guess what the
index means. In `[3]int{10, 20, 30}`, the original position of 30 is 2, but
`items.reversed().indexed()` pairs it with 0. For an array, recover the
original position as `items.len() - 1 - i` inside that loop. A general
iterable may have no length and a map cannot reverse at all.

An [indexed view](design.md#iteration-adapters) is forward-only. A
diagnostic can offer the other order when the source reverses and the
caller wants traversal indices. An automatic rewrite could silently
change which element the caller updates.

### A mutable `reversed()` view needs a non-`inout` `iter_mut_reverse`

A mutable view's `iter_mut` takes `self` or `self: ^` because what it lends is in
what it views, not in the variable. A `reversed()` over it is a value too, stored
and passed like its source, and it holds no exclusive place to hand an
`iter_mut_reverse` taking `self: inout`. Upgrading the view's own receiver to
`inout` would make the adapter a container in disguise, so such a source reverses
mutably only in a loop header over a mutable place, where the loop checks the
receiver of the direction it walks.

### A string literal receiver is a static `string_view`

A literal's storage is static and needs no owner. Member lookup treats it as
a `string_view`, so `"hello".bytes()` can lend static bytes without creating
a temporary owning string. Extensions declared only on `string` do not change
that receiver type.

### Copying a new map key

Keep the [key copy](design.md#maps) even for a temporary or `move(k)`.
Moving `k` ends the local's lifetime. Inserting a new entry copies the
key into the map using the map's allocator. These are separate decisions.
Transferring the key would keep its original allocator and skip its copy
hook. The difference is observable even when the map has room.

In the [map failure test](../tests/run/m6b_map_failure_atomic.loke),
`m.try_insert(Key{99}, Value{80})` fails because the temporary key's
copy hook refuses the copy. Transferring that key would make the insertion
succeed. An existing entry keeps its key, so a hit needs no new stored
key. The cost worth measuring is the extra allocation on a miss with a
key that owns storage. A [`string` copy](design.md#allocation-failure)
already shares its bytes.

### Map element mutation

Whole-element assignment `m[key] = value` may insert because it supplies the
complete value. Reading or modifying a field requires an existing entry and
panics if it is missing. Automatically inserting a zero for partial mutation
would make behavior depend on whether the element type has a meaningful zero.
`find`, `find_mut`, and `find_or_insert` provide explicit alternatives.

### Container insertion takes its element like an initialization

Insertion follows initialization: a temporary or `move(x)` transfers; a borrowed
place copies. Always borrowing would exclude move-only elements, while a `move`
parameter would require explicit moves even for simple values.

Fallible insertion uses the same rule. On failure it drops an argument it took;
an explicitly moved source is already dead. Returning the element inside the
error would disrupt the shared allocator-error type. A caller needing to retain
the value on allocation failure can reserve capacity before moving it.
`Ring.try_send` hands its item back instead, because a full ring is routine
where an out-of-memory container is not; a bounded queue, if one is added,
meets the ring's case and should reconsider the rule for itself.

`xs.insert(0, xs[1])` was an error for elements that own storage, though
`xs.append(xs[0])` and the same call over `int` elements were not: the element was
borrowed while the receiver needed exclusive access. A copy that the operation makes
first needs no such borrow, and every one of these operations makes it first anyway,
so that a failed copy leaves the container as it was. The borrow therefore ends when
the call starts. It does last until then. `append` once ended it where the element
was evaluated, and `xs.append(ys[0], replace(inout ys))` copied storage that
`replace` had freed.

`find_or_insert` keeps the borrow for the whole operation. It copies the element only
when the key is absent, so that a hit allocates nothing and cannot fail, and by then
it has called the key type's own `hash` and `==`, which may write the global that the
element is in. A map's key is used by those calls too.

### `reserve` takes its capacity exactly

`x.reserve(n)` on an array that must grow gives it a capacity of `n`, as Odin's
`reserve` and C++'s `vector::reserve` do in practice. Rust's `Vec::reserve` and
Zig's `ensureTotalCapacity` round the request up to the growth step instead and
offer a second, exact operation.

Loke first shared `append`'s growth step with `reserve`, so that
`reserve(98304)` on an array holding 65536 elements allocated 131072. A caller
who names a capacity has usually counted what it will store, and the surplus
could not be avoided: the exact capacity was reachable only by a `shrink`
afterwards, at the cost of a second move and a peak of the larger size. The
reverse costs nothing. Code that wants geometric steps from `reserve`, such as
a loop that [reserves before each moved insertion](#container-insertion-takes-its-element-like-an-initialization),
asks for them: `x.reserve(x.cap() * 2 + 8)` when the array is full. Exact is
therefore the primitive, and one operation is enough.

`resize` grows as `append` does, since it adds elements and is called in loops
that lengthen an array by one. `Deque` and `Priority_Queue` follow the array.

### `string` borrows as `string_view`

Implicit conversion lets a read-only text API accept owners, substrings, and
literals through one signature. It is a validated, allocation-free borrow.
The reverse conversion must acquire ownership and is explicit through `.copy()`.

### Slicing text keeps its panic

A text slice must preserve UTF-8: a bound inside a code point panics. Rounding
silently would return different text, while an opaque index type would burden
every ordinary byte offset with a conversion.

Text and rune searches, and `rune_offsets()`, locate code-point boundaries.
Raw byte searches can locate continuation bytes: `strings.index_byte("é", 0xA9)`
returns `.some(1)`, but `strings.try_slice("é", 0, 1)` returns `.none`.
Use `try_slice`, `floor_boundary`, or `ceil_boundary` for untrusted byte offsets;
`prefix_runes` expresses a limit in scalar values. See [Boundaries](standard-library.md#boundaries).

### The valid prefix is a view, not an offset

`string_view.from_utf8(bytes)` answers only whether the bytes are text. A caller
that reports where they stop being text, replaces a bad sequence, or decodes
input that arrives in pieces needs how far validation got. Without it the caller
writes a second decoder, which must agree with the runtime's on every overlong
and surrogate encoding; `core:encoding/json` carried one for its error offset.

`string_view.from_utf8_prefix(bytes)` returns the validated bytes themselves.
An integer offset would leave the caller to validate `bytes[0:offset]` a second
time to read them, and an error payload on `from_utf8` would be discarded by
every caller that wants only the text.

### String ownership and concurrency

Immutable strings can share storage, so reference counting is atomic. The cost is measured under [Thread-affine strings](future-plans.md#thread-affine-strings). The
allocator must separately support the thread performing the final drop; that
transfer obligation remains with the programmer. A `string_view` borrows text
without sharing ownership.

### Allocation failure

Copies, container growth, and string concatenation can allocate implicitly.
Because those expressions have no error-result slot, the allocator selects a
failure policy. Recoverable allocation uses `try_` operations.

A hidden sticky error flag would not identify which implicit operation failed.
An explicit result or termination is preferable to continuing with a silently
truncated value. The policies are defined under [Allocation failure](design.md#allocation-failure).

### Test procedures

A unit test has to reach package-private code, which only code in the package
can, so tests are declarations in the package and not a separate program. Odin
marks them `@(test)` too, but they take a `^testing.T` that a library runner
passes in. Loke's take nothing. A failed `assert` or a panic is the failure,
and a fallible result is one too, so `or_return` works in a test as it does in
`main`. An attribute needs no new syntax, where Zig's `test "name" { ... }`
blocks would, and a test's name is its procedure's, which the runner passes to
the executable to run it alone.

A test is checked in every build, unlike Go's `_test.go` files, Rust's
`#[cfg(test)]`, or Zig's tests, which only test builds analyze. A test that
only a test build sees goes stale without anyone noticing, and the editor would
need a second configuration to report its errors. The cost is that whatever a
test names exists in every build. A helper behind
`when (LOKE_BUILD_MODE == .Test)` is not visible to a test in other builds, so
helpers are ordinary procedures, which optimized builds drop when nothing calls
them. Because no code may name a test, checking it everywhere does not mean
emitting it everywhere. Only a test build includes a test's body.

A panic cannot be caught ([Recoverable panics](#recoverable-panics)),
so one process cannot report several failing tests. The executable runs one
test when it is given that test's name, and `lokec -test` starts it once per
test. This isolates the tests' globals as well as their panics, and keeps the
runner out of the language runtime. With no name, the executable runs every
test until the first failure, one after another in declaration order, which is
still useful under a debugger.

**Tests run at once.** A process per test already keeps tests apart in everything
but the machine: its files, ports, and time. So the runner starts one for each
logical processor and prints the results in source order, which keeps the report
deterministic. Building and running the 166 tests of a world generator went
from 166 seconds to 48 on six processors, 26 of them the build.

A default of one would have broken nothing, and was the main alternative. But
the packages it leaves slow are those whose authors have not read about the
option, and what the new default breaks was fragile already: tests of one
package that write the same file fail each other when two runs overlap, and pass
by the order they stand in. DerpMiner's 149 save tests, written for a runner of
one, make a directory each, and two of them had picked the same name. The whole
suite passed at once by luck, since the two stand far apart in their file: started
together, one of them failed 20 times out of 20. Cargo and Odin run tests at once by
default. Go, whose tests share one process and so their globals, asks each test
to opt in.

**`@(test=alone)`** is for the pair that must share. The fact belongs to the test,
so it is written there, where an option would have to be repeated by every script
that runs the package and would slow all of its tests. Named groups, of which
one test runs at a time, would keep more processors busy, but a name that is spelled
two ways excludes nothing, and a test that measures time needs the machine rather
than a group. Tests that run alone go first, since each one standing in its place
would have the processors idle until the tests before it end.

The limit counts processes, not memory. The largest test of that game takes
175 MB, less than the compiler that built it, and a run held back by the memory
that happens to be free would be slow without saying why.

A tree's packages stay in turn, so one limit covers a whole run. Building
them at once is another matter, since a compile takes over a gigabyte for a
large package.

Only the root package's tests run. A package's test build is a statement about
that package. Running the tests of everything it imports, `core` included,
would repeat the same tests in every package's report.

Whether a project's packages all pass is a different question, about a tree
rather than a package, and a [tree input](compiler-guide.md#testing-a-tree)
asks it: `core/...` names the packages in `core` and below it, as Go's
`./...` does. Each package is the root of a compilation of its own, so the
tests of a package that others import still run once, under its own path. The
tree is an input rather than a flag because it says which packages are
compiled, which is what the input says otherwise, and a plain directory keeps
meaning one package: a project's tree holds packages that are not meant to
pass alone, such as the deliberately broken cases under `tests/pkg_err`.

Every package of a tree is checked, though only one that declares a test is
built: a package nothing tests must still compile, which is the other half of
what a run over a project is for, and checking costs a fraction of building and
linking. A directory named with a leading `.` holds a tool's state, as `.git`
does, not packages, so the walk skips it. One named with a leading `_` is set
aside by its project, as Go's tools set it aside: packages meant not to compile,
such as diagnostic cases, can live there without keeping the project from
running its whole tree. A name is enough for that; an attribute on the package
clause would have to be parsed before the walk could skip the directory, and a
list in `loke.project` would serve only a tree that has one. Packages run one after another, so
the report is deterministic.

`-fmt`, `-migrate`, and `-api` take a tree as `-test` does: whether a project
is formatted, and whether its interface files are current, are questions about
a tree too. With `-api`, each package answers for its own interface file and
not, as a single directory does, for those of the project packages it imports.
The tree already names the packages, and following imports would list one
shared package's stale file once for every package that imports it. So a
project needs no list of the packages `-api-check` covers. This repository's
`tests/pkg_err` cases stay where they are: `tests/` holds corpora, most of them
one program per file, as `tests/run` and `tests/err` do, which a tree would
read as one package per directory, so moving one corpus under a `_` directory
would not make `tests/...` a tree worth running.

## Changed syntax

### Statement termination

Semicolons terminate statements unless their outermost form ends in a block.
This keeps termination independent of line breaks without requiring a redundant
semicolon after a procedure body.

Calling a procedure literal immediately requires parentheses:
`VALUE :: (proc() -> int { return 7; })();`. Otherwise a following statement
beginning with `(` could be mistaken for a call on the preceding declaration.

### A carriage return only ends a line with a newline

Odin's lexer skips a carriage return as whitespace wherever it stands. Loke
accepts one only before a newline and rejects any other as `L0115`, inside
comments and literals too. Every line table in the toolchain (diagnostics,
the formatter, the language server) ends lines at `\n` alone, while the
[LSP text-document rules](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocuments)
also end one at a lone `\r`. A file with one therefore had two line
numberings: in `"abc\rdef"` an editor's line 1 was the compiler's line 0, and
a line comment before the `\r` hid everything after it. Accepting lone `\r`
as a line ending everywhere would fix that only at the cost of a third line
ending no current editor writes by default. Normalizing it on load would make
a raw string's value differ from its bytes.

### Doc comments start with `///`

Odin's documentation tools show the comments directly above a declaration. In
Loke's bundled packages about 40% of that text was for maintainers: spec
citations, how an operation is implemented, and work still to do. A marker lets
the author say once, where the comment is written, who it is for, so a note for
maintainers can stand beside the documentation without being shown. An
attribute such as `@(doc="…")` would need escaping and long strings, and a
prefix inside an ordinary comment, such as `// doc:`, would be dropped silently
by a typo. `///` is also Rust's and C#'s marker. A `///` that documents nothing
is a warning, so a doc comment cannot be lost by a blank line or by standing
above something that is not documented. See
[Package documentation](future-plans.md#package-documentation).

### Inferred facts are shown, not promised

A signature does not say what a result borrows, which allocator backs it, or
whether a call writes package state. The compiler infers all three, so a reader
had to open the body to learn what the checker would hold a caller to. The
[`// inferred:` lines](compiler-guide.md#inferred-lines) of an interface file
and a hover print them. They are comments, not syntax: a written contract is a
separate question
([Public borrow contracts should stand on their own](design-review-2026-10-31.md#public-borrow-contracts-should-stand-on-their-own)),
and lines that only report add no rule to the language and cost a package
author nothing.

One line per parameter keeps the file readable. Without that rule
`json.parse` read "borrows `allocator`" and "is backed by `allocator`", and
every method of a view read "borrows `self`" and "is backed by the allocator
of `self`": two true statements with one consequence for the caller, that the
argument outlives the result.

A written effect must not depend on who compiles the package. A procedure that
calls through a `dyn` view or a procedure value may run any body of the
program, so its whole effect grows with the program it is checked in, and the
interface file of a dependency would differ between a tree, where each package
is its own root, and a project that imports it. The lines therefore take a
procedure's own part and name only its package and the packages it imports,
which a body from elsewhere cannot add to. A generic procedure has no line
because it has no one contract.

Nor may it depend on the target. A check sees only the branch of a `when` its
own target takes, so it cannot tell a fact both branches share from one of
them, and `-api-check` of one committed file would fail on the other platform.
The interface file therefore settles the contracts and effects again without
the selected code, which gives up a true line where the branches happen to
agree. Dropping every line of a procedure that calls such code would have been
simpler and given up more: what the procedure does itself holds on every target.

A type declared in a procedure body has no documented fields, since the type
itself is not documented there: `-doc` and an interface file never show a
local, and a field's comment with no type above it to belong to would be shown
by hover alone.

### Long doc comments are `/** */` blocks

A paragraph written as `///` lines repeats its marker on every line, which is
noise to read and stops an editor from reflowing it as prose. A block suits a
package overview or a procedure's contract; a line suits a one-line summary, so
Loke has both. `/**` is the marker Java, Kotlin, JavaScript, Swift, and Rust
use, and it was already the start of a block comment, so the lexer is
unchanged and no code changes meaning but the comments written `/**`, of which
there were none. A new opener such as `/#` would have been a third comment
syntax to learn. The text drops the indentation its lines share instead of
following Javadoc's ` * ` on every line, which would bring the repeated marker
back. `/***` and `/**/` stay ordinary, as `////` does, so a banner of stars is
never documentation.

The bundled packages write a doc comment of one line with `///` and a longer
one as a block, with its text indented one tab past `/**` and the `*/` on a line
of its own. The [interface file](compiler-guide.md#interface-files) follows the
same rule from the text alone, so it reads like the source. `-fmt` changes only
whitespace, so it does not choose between the forms.

### `transmute` is a procedure in `core:unsafe`, not an operator

Bit reinterpretation uses `unsafe.transmute(T, value)`. Types are already call
arguments, so a separate operator would add a keyword and precedence rule.
The import also exposes a trust boundary: a bit pattern valid for the source
need not represent a valid destination value.

### A constant `type` expression names its type

`Picked :: i32 if WIDE else i64;` made `Picked` a type, while the same
conditional written where `Picked` was used did not: `(i32 if WIDE else i64)(7)`
called a value of type `type`. Nothing a reader knows about constants predicts
that a name is needed, so every constant `type` expression names its type, a
field descriptor's `type` included, which is how a body converts to a
reflected field's type. A `typeid_of` constant folds to the same kind of
constant but has the type `typeid`, and stays a value.

A declaration's type and a literal's type still take type syntax only. There
`(` opens an anonymous record, so a parenthesized expression cannot also be
read, and an unparenthesized `x: A if c else B = v` would make the reader find
the `=` before knowing where the type ends.

### A `typeid_of` constant has no compile-time number

[`type` and `typeid`](design.md#type-and-typeid) leaves a `typeid_of(T)`
constant without a number during compilation, so bit casting it, or comparing
it with a forged id, waits for the program to run. Emission numbers the
program's types densely, by each one's place in the sorted set of every type
the program requests, so that `type_info_of` and formatting index their
tables with one range check
([Unchecked operations need the import](#unchecked-operations-need-the-import)).
One type's number therefore depends on which others are requested, and that
set depends on constants: a `when` on such a number, or an instance whose
argument is one, could add a type that sorts earlier and move the number it
was computed from. Numbering in order of request would let checking order,
which an incremental session does not keep, change an observable value.

Two other routes would fold the number. Numbering a type by a hash of its
identity makes its number known as soon as the type is, but turns each table
lookup into a search, needs a compile-time error for two types that hash
alike, and makes the value depend on package keys and, for a type declared in
a procedure, its source position. Leaving the number to emission while the
expression stays a constant would give a constant with no value where one is
needed, as an array length, a `case`, or a generic argument. Comparing two
`typeid_of` constants needs no number, only the types, so it folds.

### Parenthesized control-flow headers

Parentheses separate a control-flow header from its body. A uniform boundary
avoids special parsing rules for composite literals in conditions.

### Slice literals state their capability

`[]T{...}` produces a read-only slice and `[]mut T{...}` a mutable one.
Inferring mutability from surrounding context would make the written type fail
to describe the value.

Two read-only literals with equal elements may share an array, as two equal
string literals may in C. Their contents cannot differ, so only an address
comparison tells them apart, and a guarantee of distinct addresses would stop
the compiler from merging constant tables to serve it.

### No uniform call syntax

Free calls use lexical lookup and receiver calls use methods or contributed
built-in operations. An unrelated free procedure never acquires a method spelling
through an import. See [Standard free aliases](#standard-free-aliases).

### `foreach`

`foreach` marks traversal; `for` handles ordinary repetition. A bare
`for (key in counts)` is rejected because it resembles a mistyped traversal.
The explicit membership loop is `for ((key in counts))`.

Switch has no competing traversal or header-binding form, so
`switch (key in counts)` needs no extra parentheses. Payload bindings belong
in its cases.

### Which static expansions failed

One unknown name in nested static loops produced 28 context notes in
one of the [example programs](open-questions.md#what-ordinary-programs-asked-for-2026-12-26).
Showing only the first element and a count would lose information
[required for a static `foreach`](design.md#static-foreach-expansion).
With two loops over `0 ..< 2`, a bad name under `when (i == j)` fails
for (0, 0) and (1, 1). Under `when (i != j)` it fails for (0, 1) and
(1, 0). Even listing every value of each binding separately gives the
same two sets in both cases.

The [diagnostic renderer](../src/source.odin) prints a repeated error at one
location once, followed by each path through the loops and generic calls that
reached it, innermost first. Consecutive paths share their outer part, which
is printed after the last of them. Two loops that fail for every pair read as
the inner elements of the first outer one, that outer element, and so on. The
pairs (0, 0) and (1, 1) read as four notes that cannot be taken for the other
two pairs.

### Keywords as member names, and contextual keywords

Loke is meant for general programs, whose data models and C bindings bring
their own names: a JSON field `type` or `default`, a network type's
`interface`, a set's `union`, a parser's `operator`. A reserved word costs
most where it blocks such a name. A member is reached only through a value or
a type, after `.` or as a keyed-literal field. In those positions a keyword
means nothing else, so freeing them confuses no reader. The grammar already
did this for `type`; it now does it for every reserved word.

Of the words that begin a construct, `dynamic`, `hook`, `operator`, `via` and
`where` each have one fixed position, decided by the tokens around it, much
as `delegate` and `capture` are. Those five became contextual and are
otherwise ordinary names. Two of them need a rule that takes a meaning away
from a name:
- `[dynamic]` is always the dynamic array, so a length named `dynamic` is
  parenthesised.
- `hook(...)` begins a hook only when `proc` follows, since `hook(drop)` is
  also a call.

The rest stay reserved because both meanings fit the same position. That
covers:
- control flow;
- `map`, since `map[k]` could index a variable;
- `move`, since `move(x)` reads as a call;
- `in`, an operator;
- `default`, a case label;
- the words that begin a type in an expression;
- `static` and `thread_local`, since after a declaration's `:` both a modifier
  and a type fit.

`static` and `thread_local` used to be contextual. Telling the modifier from a
type of that name took four cases, and `static (int, bool)`
still read as a type named `static` applied to two arguments, so a static
unlabeled record needed an alias. No program needs a type named `static`, and
C, C++, Rust, and Java reserve the word too.

A reserved word also never names a local, a parameter, a generic parameter, or
a file-scope declaration, so code always reads a keyword in statement and
expression position as the keyword.

Each contextual word adds a disambiguation rule, and every tool that colours
or formats Loke has to follow it. That cost is why a word is contextual only
when the tokens around it alone decide its meaning; `parallel` and `spawn`,
added later, met the same test. The [keyword table](grammar.md#keywords) lists
every contextual word and its position. Raw identifiers, Rust's `r#type`,
would free every word but make the freed names ugly at every use.

Odin's `#directive` tokens, `#load` or `#partial`, are a second lexical form
that no declaration can shadow. Loke has none: `size_of`, `static_assert`, and
every other built-in procedure is a predeclared identifier, shadowed like any
other, and element counts are receiver members. One lexical form means one
lookup rule, and a shadowed built-in reads as what it is.

### The syntax is not shaped for a language model's tokens

Whether the syntax could be made cheaper in tokens for a language model,
without becoming worse for people, was an open question until 2026-11-29. It
is not pursued, and nothing was measured for it:

- A model writes best what the code it was trained on looks like. Loke's
  syntax stays close to Odin's and the C family's, and each difference above
  has a reason a person can check. A denser notation would be new to every
  model as it would be to every reader, and the tokens saved would be paid
  back in mistakes.
- A token count belongs to one tokenizer. Tokenizers differ between models and
  change with them, so a syntax tuned to one is tuned to nothing that lasts,
  while the syntax itself is under the [version
  policy](releasing.md#version-policy).
- What a model, like a person, should not have to do is read a whole program
  to change a part of it, and that is not decided by syntax. A package's
  [interface file](compiler-guide.md#interface-files) states its public API
  without its source, [every file names its
  package](#every-file-names-its-package), and a diagnostic carries a code and
  a position.

## Features kept close to Odin

### Standard output is binary

Writing `\n` produces that byte, without Windows text-mode translation to
`\r\n`. Formatting and direct stream writes therefore agree even when output
is redirected. The runtime configures process streams at startup; an object
build leaves stream configuration to its host.

### `defer`

Managed owners handle resource lifetimes, but not every cleanup is an owner's
destruction. `defer` can restore state, roll back a partial operation, or publish
completion on every exit without introducing a resource type for one statement.

The library uses it: `Once` publishes completion or poisoning, shared ownership
releases its allocation even if a payload drop panics, and process spawning
cleans up native handles. It follows the same panic-strategy limits as other
lexical cleanup.

### Foreign declarations

Foreign bindings keep external symbol names and ABI types, then expose ordinary
Loke wrappers where useful. Staying close to Odin's declaration model makes
bindings easier to port, while explicit foreign-string and nullable-pointer
types keep ownership and representation promises visible.

A call to a [C-variadic](design.md#c_vararg) procedure names no argument.
Positional arguments come first, so a name could appear only on a call that
passes nothing past the fixed parameters, and a C prototype's parameter names
are not part of its interface. One rule for every such call is simpler than a
name that works until the first variadic argument is added.

### A packed C record with an over-aligned field

The [binding author](design.md#foreign-abi-safe-types) can compare both
declarations. The compiler sees only the Loke one. Rejecting every such
record on Win64 would reject working bindings, and checking only by-value
parameters would miss a C function that reads the fields through a pointer.

```loke
@(align=16) A :: struct { x: i32 }
@(packed) P :: struct { t: u8, a: A }
```

In C, give the inner struct 16-byte alignment and put the outer one under
`#pragma pack(push, 1)`. The same declarations produced these layouts
with Clang 22.1.8. All measurements are in bytes.

| Declaration | Size | Alignment | Offset of `a` |
| --- | ---: | ---: | ---: |
| Loke `P` on Windows x64 | 17 | 1 | 1 |
| C on `x86_64-pc-windows-msvc` | 32 | 16 | 16 |
| C on `x86_64-pc-linux-gnu` | 17 | 1 | 1 |
| C with `unsigned char a[16]` on either target | 17 | 1 | 1 |

The last row is useful for a C wrapper that reads bytes. A Win64 call
passing `P{4, A{38}}` by value to that wrapper returned 42 for
`t + a[0]`. This reads the tag and the low byte of `x` without touching
the padding in `A`.

### `stdcall` is an error where it means nothing

[Calling conventions](design.md#calling-conventions) gives `stdcall` a meaning
only on a target that has it, and Windows x64 does, as a second name for `c`.
On Linux x86-64 it is `L0618` rather than `c` again: a binding written
`stdcall` names a Windows library, and a silent `c` would carry it into a link
that then fails on a missing symbol, far from the declaration. Bundled
packages keep such bindings inside `when (LOKE_OS == .Windows)`, where they
belong anyway.

### A foreign global has no storage modifier

A [foreign global](design.md#foreign-system) is storage the foreign side
defines, so the declaration only names it. A `static` modifier would say
nothing a foreign global does not already have. A `thread_local` one would
need both sides to agree on the thread-local model, and a Windows DLL cannot
export thread-local data at all; C libraries reach per-thread state through
functions, as `errno` does. Rejecting both modifiers keeps a binding from
promising storage the compiler would not lower; a binding that needs
thread-local foreign data can call an accessor.

### A two-register record is one LLVM value

On System V x86-64 a record of up to 16 bytes travels in one or two
registers, each eightbyte classified INTEGER or SSE. Clang lowers such a
parameter to two scalar parameters; the emitter passes one first-class
`{A, B}` struct instead, which LLVM's x86-64 lowering spreads over the same
two registers. The two differ only when the registers run out after the
first half, and the classification counts registers before it decides, so a
record that would not fit whole goes to memory as a `byval` copy, as the ABI
says and as Clang does. One value per parameter keeps the signature's shape
the same as on Win64, where a parameter is always one value, and the
conformance fixture `tests/obj/abi_host.c` checks it against Clang-compiled C
across register exhaustion.

### Linux links Clang's default support library

The runtime calls the compiler support library for `f16` conversions and CPU
detection. Windows asks for compiler-rt because the MSVC runtime has neither;
on Linux, libgcc, which Clang links by default, has both, as linking the C
hosts showed, so the link adds nothing for it. Naming `-rtlib=compiler-rt`
there would require a package many distributions install apart from Clang.

### Every file names its package

Every file starts with a `package` clause, though the files of one directory
must all name the same package. The clause is where a file says what is its
own: `@(public)` on it makes that file's declarations public by default, the
root package's clause selects the providers and the subsystem, and its doc
comment is part of the package's overview. A file given alone as the input, as
`lokec hello.loke`, says what package it is with no directory to say it. A file
saved into the wrong directory is `L0328`, where an inferred name would make it
part of that package without a word. One line per file is a small price for
those.

### Cold procedures stay out of line

[`@(cold)`](design.md#cold) has Odin's spelling and placement, local
procedures included, which Odin's runtime uses for its assertion failure path.
Odin documents its attribute as a hint that the procedure is rarely called;
Loke's also promises that the procedure is never inlined, because that is what
the gain depends on. LLVM's `cold` alone lowers the inlining threshold, but
the bonus for an internal function's last call can still bring one in whole,
and `core:math/repro`'s fixed-point slow paths are such functions: inlined, each
made every call of its public function pay its frame, 968 bytes for `exp`, and
the saves and restores of the callee-saved registers it uses. Marked, `hypot`
went from 17.9 to 13.4 ns a call and `pow` from 58.4 to 55.2, with every result
unchanged, measured with the repository's `bench/math_compare`.
`core:math/geometry`'s predicates had the same shape: LLVM inlined each exact
path into its filter, its one caller, and the `f64` `orient2d` filter then
cost 1265 against the inliner's threshold of 225, so no caller inlined it.
With the exact paths marked, on `bench/geometry.loke` at `-opt=speed`,
`orient2d` went from 6.9 to 2.7 ns, `orient3d` from 10.5 to 5.9, `incircle`
from 7.2 to 6.3, and `insphere` from 17.9 to 16.7; each filter was 6 to 62 %
faster at both CPU levels and at `-opt=aggressive` and `-opt=size`, while the
exact paths themselves cost a few percent more. A smaller callee can push its
caller over the threshold instead: the triangle cast's `edge_sign`, with
`orient2d`'s filter inlined, stopped being inlined into the cast and made the
`f64` cast 42 % slower, so its zero case is a cold procedure of its own. The
casts then run as before, but for the `f32` cast at `-opt=aggressive`, 4 %
slower at `x86-64` and 12 % at `x86-64-v3`, whose code inside the benchmark
loop is the same; the box casts, which call no predicate, moved by up to a
quarter between the same two builds.

The attribute marks a procedure rather than a branch. A branch-likelihood hint
would order a caller's blocks but leave the rare code's frame in the caller,
which is the larger cost here, and the grammar's statement attributes stay
undefined until a use needs one. A dispatched procedure's dispatch is cold
with it, so a call to it is as unlikely through the dispatch as without one.

## Formatting

`lokec -fmt` ([src/formatter.odin](../src/formatter.odin)) settles the layout
`core/` already used, and changes whitespace only. The rules:

- **Line breaks are the author's.** It never joins or splits a line, and a run
  of blank lines becomes one. Wrapping at a width was rejected: it is most of a
  formatter's code, and a renamed identifier would re-flow its neighbours in a
  diff.
- **Tabs, one per enclosing bracket** opened on an earlier line, however many
  opened together. A closing bracket sits at its opener's level and a `case` at
  its `switch`'s. A line that continues an unfinished statement outside any `(`
  or `[` goes one deeper; a `{` that starts a line does not continue the one
  above. A comma leaves a line unfinished in a `where` clause and in a
  statement, as `x, y :=` over `1,` and `2;` is, but not between a list's items
  or a `case`'s labels: a `{` with a `;` directly inside holds statements, and
  a struct, enum, or literal holds none (grammar.md "Records"). A block after a
  header that spans lines, `if (a &&` over `b) {`, indents from the line its
  statement began on, as a `where` clause's `{` does, so its `}` lines up with
  the `if`; a statement begun inside a block opened on the same line, as in
  `if (a) { if (b &&`, began at that block's depth. A literal's `{` on a
  continued line indents from that line, as a `(` does. A file-scope `when` body, or its `else` body, stays at column zero when
  written there, as `core/`'s long platform blocks are.
- **Spacing between tokens** is one space after a comma, around `::`, `:=`,
  assignment, comparison, logical, range, and arrow operators, and none inside
  brackets, before `,`, `;`, `)`, and `]`, or after a prefix operator. An
  arithmetic or bitwise operator written with no space on either side stays
  tight, because `core/` writes `a*b + c*d` by precedence; one written with a
  space on either side gets one on both, as does the `|` of `(none: | some: T)`,
  which has one from the `:`.
- **Extra spaces inside a line are kept.** `core/` aligns field types and
  trailing comments with them. Only the leading indentation is recomputed. The
  gap after an inline comment is left as written, and a comment gets a space
  before it unless it follows `(`, `[`, or a tight operator. Aligning those
  columns itself, as `gofmt` does, was rejected on 2026-11-27 for the reason
  wrapping was: renaming one field to a longer name would move every line of
  its block in a diff, and a review would have to find the one real change
  among them. A misaligned neighbour is visible and fixed by hand once.

It works on the real lexer's tokens rather than printing the syntax tree:
keeping the author's breaks leaves nothing for a tree printer to decide, and a
token stream cannot lose or reorder syntax. The parser still runs, so a file
that does not parse is refused, and each result is lexed again and must hold
the input's tokens exactly, and parse, or the formatter reports an internal
error instead of writing. Whitespace alone can decide a parse: a `parallel`
block's `}` directly before `(` reads as a composite literal's call
([Resolved ambiguities](grammar.md#resolved-ambiguities)), so the gap there is
kept as written. [tests/corpus_test.odin](../tests/corpus_test.odin) keeps `core/` and
`base/` formatted and formats every program corpus to a layout that formats to
itself.

`-migrate` ([src/migrate.odin](../src/migrate.odin)) is the one tool that changes
tokens, and a separate flag for that reason: a formatter that only moves whitespace
is safe to run on save, which an editor does through the same code. It rewrites
what an earlier release accepted and leaves every other byte alone, so it does not
lay a file out; a file that was formatted stays formatted. It has no such token
check to lean on, so it compares trees instead: a spelling it moves parses to the
same tree in both places, the result must hold nothing left to rewrite, and its
`-dump-ast` text must equal the input's, or it reports an internal error instead of
writing.

A line that continues an expression inside a `(` or `[` stays at the bracket's
level; `gofmt` indents one more when the line it continues began inside the
bracket too. That was declined on 2026-11-28. The line that opens a bracket
usually ends unfinished itself, as `if (bytes.len() >= 7 && ... &&` does in
`core/path`, and the rule cannot move the first line after it without moving
the bracket's ordinary items, so that condition's second line would stay at the
bracket's level and the three after it go one deeper. The bracket's level
already sets the lines apart from the statement's.

### An operator over a runtime choice of constants runs at the destination's type

`y: u8 = (1 if c else 2) + 1` could have been given the default type, `int`, and
been rejected, or computed at `int` and converted. Passing the type down to the
constants keeps the rule a conditional already follows: a constant has no type
until context gives it one, so `(1 if c else 2) + 1` should not be less welcome
than `1 + 1`. The price is that `(1 if c else 3) / 2` in an `f64` is `0.5` or
`1.5`, where the constant `3 / 2` folds as integers to `1`. That difference is what
"runs at that type" says: the constant is exact arithmetic finished before any
type exists, and the runtime one has to happen at some type. An integer-only
operator at a float destination is an error rather than a silent `int` computation,
so the two can never disagree in the other direction.

### Unfixed float arithmetic is exact

An unfixed integer is exact, and an unfixed float is too, so one rule covers
both: the constant expression is evaluated mathematically and rounded once, when
a type is given. Rounding each step to `f64` made
`9007199254740993.0 - 9007199254740992.0` zero, and rounding an integer to `f64`
first made `(1 << 53) + 1 == 9007199254740992.0` true while an integer past
every float already compared exactly, so the answer depended on the integer's
size. The price is that a constant and the same runtime expression can differ:
`0.1 + 0.2` is the `f64` nearest `0.3`, while adding two `f64` variables holding
`0.1` and `0.2` gives `0.30000000000000004`. A program that wants the rounded
steps names the type, `f64(0.1) + 0.2`.

The value is a fraction, which `/` needs, kept in lowest terms. `lokec` holds a
numerator and a denominator of up to 2^20 bits each, the size an unfixed `<<`
may reach, and rejects a larger one as `L0390`. A literal such as
`1e-99999999999` is past that limit but below half the smallest subnormal of
every float type, where it rounds to zero at any width, so it is held as that
zero rather than rejected; such literals compiled before the arithmetic was
exact. An infinity or NaN has no fraction, and follows IEEE-754 as a runtime
operation does.

## Standard-library API choices

### Deterministic math functions

[`core:math`](standard-library.md#coremath)'s transcendental functions bind
the C library and are not deterministic. The statically linked UCRT chooses
between an FMA3 and a legacy implementation at run time, and the two disagreed
on up to one seeded argument in 40 (`tan`, 2026-10-27); LLVM also folds a call
with constant arguments using the compiling machine's library. Neither path is
more than an ulp from correct rounding, but `exp` misses it on about one
argument in 200 and `sin` and `cos` on one in 40 (2026-10-29, against
[the oracle](../tests/math_oracle.odin)), and `sinf` and `cosf` of an infinity
return a negative NaN.

The answer is a separate correctly rounded package,
[`core:math/repro`](standard-library.md#coremathrepro), with platform math
kept for the programs that want its speed. Whether `core:math` itself later
takes those kernels is a release's decision once coverage and measurements
justify it ([Standard-library
maturity](future-plans.md#standard-library-maturity)).

### Choices by package

Public contracts live in [standard-library.md](standard-library.md). The package
boundaries and API shapes follow a few common choices:

- **Binary byte order lives in the cursor.** A format's order is one fact about
  the format, and repeating `.Big` on every field invites the one line that says
  `.Little`. A run-time value is required anyway, since TIFF and ELF announce their
  order in the file. A mixed format calls `set_order`, or gives a subrecord its own,
  as an embedded TIFF does in a JPEG.
- **The endian wrappers are one record under two aliases.** `Little_Endian(T)`
  and `Big_Endian(T)` were two records with the same four members, written
  twice. `Endian(T, order)` holds them once, and the two names stay the
  spelling a field is written in. The price is that the record is public, and
  that a diagnostic or reflected name spells the expansion,
  `Endian(u32, Order.Big)`, since an alias has no identity of its own.
- **An endian wrapper's order is a generic value, not a run-time one.** The
  comparison against the host order then folds during checking, and a target
  that needs no swap emits none. A run-time parameter would be a call and a
  branch on every `store` and `load`, removable only by an optimizer the default
  `-opt=none` build does not run, in a type whose purpose is to make the swap
  free where it is not needed.
- **`get` and `put`, with a type, rather than `get_u32_be`.** Thirteen types in two
  orders in two directions would be 52 members, for no gain over one checked generic.
  The names `read` and `write` are the `io` protocol's slots and are taken: taking
  them is what makes a `Reader` and a `Writer` streams.
- **Binary writer errors are `io.Error`, without an offset.** A read fails because of
  the data, and the offset is the diagnosis. A write fails because of the sink or a
  length or offset limit, and `w.offset()` answers the question whenever a caller has
  one. Wrapping would make every save routine convert errors at each file operation.
- **A binary writer over `io.Writer`, not over a slice.** A slice-only writer cannot
  grow, which is what a serializer of unknown size needs, and a second growing type
  would double the surface. A sink parameter gets memory, files, and checksums from
  one type, and a future buffered stream works with no change.
- **`core:encoding/binary`, not `core:bytes`.** This is an encoding, beside
  `encoding/json` and `encoding/utf16`. `core:bytes` stays available for what the name
  suggests: searching and comparing byte slices, as `core:strings` does for text.
- **`core:checksum`, not `core:hash`.** The language's `hash` member is a table hash
  with no stability promise, and a name shared with it would suggest the wrong
  guarantee. The package's name states what it is for.
- **The whole Rocksoft model rather than CRC-32.** A general-purpose language reads
  formats it did not define. The other widths and reflections are compile-time
  branches, so a parameter set pays only for the cases it uses, and every catalogue
  row goes through one implementation. Slice-by-8 applies to a reflected register of
  32 or 64 bits, the shape of the CRCs in common use, where it was about four times
  the speed of one table at `-opt=speed` for its 8 KiB of tables. Carry-less
  multiplication and the SSE4.2 CRC-32C instruction can come later behind the same
  API.
- **A checksum's tests stand outside its package.** A test procedure is checked in
  every build, so generic tests there would instantiate their parameter sets for every
  importer. `tests/run/lib_checksum_reference.loke` reaches each table entry from the
  public API instead: a byte at each place in an eight-byte block, against a bitwise
  computation.
- **`Adler32` stores its first sum less one.** Adler-32 of no bytes is 1, and a zero
  value that meant 0 would be a forgotten initialization. Its loop adds a byte at a
  time with `+%`: at `-opt=speed` that ran at 3.0 GB/s, against 2.2 with checked
  additions and 2.5 for a weighted sum written to be vectorized.
- **Decompression requires a limit.** A default would be wrong for someone and forgotten
  by everyone else, and with none a small file can use up memory. Formats nearly always
  know the size or the most they accept.
- **`decompress_into` answers what it consumed, not what it wrote.** The array's length
  says the second. The first is all a container format has to find what follows the
  stream, since DEFLATE does not announce its length.
- **No compression level above `Default`.** On DerpMiner's captures and maps, searching
  eight times as many places made the output one to two percent smaller at half the
  speed. A caller who needs the last percent needs another format.
- **A compressor's tables come from the output's allocator**, not the default one: a
  program that chose an allocator, or has no default to spare, gets no surprise, and
  one allocator's failure policy covers the whole call. The cost is that an arena holds
  the tables until it is reset.
- **An image's types are apart from its formats.** With `Image` in `core:image/png`, a
  second format would have to import PNG or have a type of its own, and moving it later
  would break every caller.
- **A PNG decodes to the format its file calls for**, rather than always RGBA of 8 bits: a
  grey height map keeps its 16 bits and takes no more memory than it needs. `widened` is
  the one call that makes every texture alike, and it cannot lose anything.
- **The PNG reader is strict.** It refuses what the specification calls an error, even
  where other readers carry on: a caller can loosen its own rule about a refused file,
  but cannot find out that a lenient reader guessed.
- **`png.encode` has no filter option.** Picking each row's filter by the least sum of
  differences took ten points off DerpMiner's captures and six off its maps, for 5 ms of
  the 67 to 84 a capture of 1280 x 720 takes. The few images that are smallest unfiltered
  are not worth a choice every caller has to read about.
- **`png.encode` takes a `View` and not an `Image`**, so that a frame read back from a GPU,
  with its padded rows, or a part of a larger image is written without a copy.
- **Files and process state are separate.** `core:fs` owns files; `core:os` owns
  process state. There is one spelling for opening a file.
- **I/O errors own scalar data.** An operation enum and native code avoid
  allocating or borrowing diagnostic text. Public constructors let callers
  implement streams without exposing the error's fields.
- **Formatting avoids a builder dependency.**
  `builder.append(fmt.concat(allocator, ...))` provides formatted append
  without making every `fmt` importer also depend on `core:strings`.
- **Directory iteration streams borrowed names.** Walkers avoid allocating a
  name at every step; callers retaining entries copy them. An explicit loop
  distinguishes failure from end of input.
- **Directory order is the filesystem's, and the walk is live.** Sorting in
  the reader would buffer every name and pay the copy the streaming design
  avoids, and a snapshot would be stale by the time a caller acted on it.
  Windows promises neither an order nor isolation from concurrent changes:
  NTFS usually enumerates by name and FAT in on-disk order, and a contract
  that promised more would be a per-filesystem implementation inside `fs`.
  The contract states the weak native behavior, and a caller that needs
  stability collects and sorts, which pays only when wanted.
- **A reparse point reads by its directory bit.** `Kind.Other` would be the
  explicit answer for a link before links are supported, but a Windows
  profile holds compatibility junctions (`Application Data`, `My Documents`),
  and `create_directories` settles a failed creation by asking whether a
  directory is there; `Other` would make it fail through every one. Every
  other operation already goes through the link, so reporting the link's own
  directory bit is consistent with them, costs nothing, and leaves `Other`
  free for link support to give a meaning to. A Linux link has no directory
  bit, so it reads as what it leads to, which is the bit a Windows directory
  link carries in practice; a dangling one is a `File`, as a Windows file
  link is whatever its target. For the same reason `remove_directory` unlinks
  a Linux link to a directory, which `rmdir` refuses, so a program that
  removes a Windows directory link removes a Linux one the same way.
- **Positional I/O leaves the position unspecified.** On a handle not
  opened for overlapped I/O, Windows moves the file pointer to just past the
  bytes a positional `ReadFile` or `WriteFile` moved, while POSIX `pread` and
  `pwrite` leave it alone. Promising either would cost the other platform an
  extra seek on every call, and a caller mixing positional and stream I/O
  already has `seek` to say where the stream goes next. Opening every Windows
  handle for overlapped I/O would leave the pointer alone, but such a handle
  keeps no file pointer at all, so `read` and `write` would have to track the
  position themselves.
- **File locks are advisory.** A Windows byte-range lock is mandatory: the
  bytes it covers refuse reads and writes through other handles, the locking
  program's own other handles included. A POSIX `flock` lock is advisory and covers the whole
  file. A mandatory whole-file lock would make every other handle fail, even
  `fs.read_bytes` in the program holding it, and could not be had on POSIX at
  all. `core:fs` therefore locks the one byte at offset `2^63 - 1`, which no
  file holds and no `fs` call can reach, so the Windows lock is seen only by
  other locks, as `flock`'s is. SQLite keeps its lock bytes apart from the
  bytes it reads and writes for the same reason. Each handle holds one lock and a second is refused, because
  the platforms disagree about the second: Windows stacks it and needs two
  unlocks, and `flock` converts the first without promising atomicity. Linux
  locks with `flock` rather than `fcntl`: an `fcntl` lock belongs to the
  process, so two handles in one program would share it and closing either
  would release it, while a `flock` lock belongs to the open file, as the
  contract's handle does.
- **A failed release is a build-time fault.** Nothing a program does makes
  `UnlockFileEx` fail on a handle that holds its lock, yet what a failed
  `unlock` leaves behind is a promise: the lock stays held and a retry
  releases it. `core:fs` therefore reads one
  [`build_config`](design.md#build_configidentifier-default),
  `CORE_FS_FAIL_FIRST_UNLOCK`, which makes the first native release fail
  without releasing; `tests/run/lib_fs_unlock_failure.loke` is built with it.
  A public hook would put a test's needs into every caller's API, and
  interposing on the system call would depend on how the program is linked.
  A constant that defaults to false compiles to nothing in every other build.
- **Paths keep the system's own normalization.** `core:fs` hands a path to
  the system unchanged, so it names what it names to a shell or any other
  program there. On Windows that normalizes it lexically, and on Linux, which
  does no normalization, the kernel looks up every element, so `..` after a
  link leaves the link's target, as it does for `ls`. A lexical cleaner of
  `fs`'s own on either system would make it disagree with the native tools.
  On Windows, following each link before a later `..`, as Linux does, would
  mean resolving the path one element at a time, a system call per element.
  A caller that wants no normalization there already has the
  extended-length `\\?\` form, which Windows passes on as written.
  `create_directories`, the one operation that walks the prefixes of its
  path, takes them from what `GetFullPathNameW` returns rather than from a
  lexical cleaner of its own, so they are the elements Windows looks up by
  construction.
- **A Windows rename goes through a handle on the source.** `MoveFileExW`
  renames by name and cannot ask for POSIX semantics, so it refuses a target
  that another program holds open with delete sharing, as a virus scanner or
  a search indexer briefly does to a file just written.
  `SetFileInformationByHandle` with `FileRenameInfoEx` can ask, and where the
  volume or the Windows version refuses that, the classic `FileRenameInfo`
  through the same handle does what `MoveFileExW` did. For `replace_atomic`
  the handle is the temporary file's own, so nothing can take its place
  between the last write and the switch, and flushing it commits the rename:
  `MoveFileExW`'s write-through flag documents that promise only for a move
  done as a copy. A directory keeps the classic rename, because POSIX
  semantics would let it replace an empty directory.
- **Joining takes a slice.** A variadic would absorb trailing allocator
  arguments or prevent a preceding default allocator from being omitted.
- **Case conversion is ASCII-only.** Full Unicode mapping requires tables and
  a defined contract. The owning result already permits text length to change;
  locale rules must not depend silently on process state.
- **Float widths have separate names.** `sqrt` takes `f64` and `sqrt_f32` takes
  `f32`. Overloading both would make an unfixed literal ambiguous; converting
  through a wider result can round twice.
- **Random generators are explicit values.** Every `core:random` procedure
  takes a generator `inout`, as `core:io` takes a stream. A package-owned
  default would double the API with generator-free overloads and give the
  library hidden state. A program that wants a global declares
  `rng: thread_local random.Xoshiro256;` and seeds it on each thread.
- **A generator is move-only.** Copying one copies its future: both copies
  draw the same values. The classic case is a generator handed to a thread and
  then used again by its spawner. `split` and `from_state(rng.state())` make the
  second stream explicit.
- **An unseeded generator panics.** Drawing from a zero value is a missing
  seed, not a request for entropy. Seeding it from the operating system, as the
  zero value once did, kept the path to the system generator alive in every
  draw, so a program that only ever seeded still linked `BCryptGenRandom`, and
  a simulation that forgot to seed lost its replay without a sign. A zero value
  that acts as seed 0 gives every `thread_local` generator the same stream, and
  no zero value at all would take the zero value away from every record that
  holds a generator. Entropy is read only where a program asks for it, with
  `from_entropy`. The cost is one predictable branch per draw: an all-zero
  xoshiro state is otherwise unreachable.
- **xoshiro256++ is the generator.** It is fast, passes BigCrush and
  PractRand, needs only 64-bit operations, and has jumps for disjoint parallel
  blocks; Julia and Rust's `SmallRng` use it. MT19937 has 2.5 KB of state,
  fails linearity tests, and seeds poorly from small seeds. xorshift128+ has
  weak low bits. Linear congruential generators fail statistical tests outright.
- **PCG64 is numpy's DXSM variant.** The second generator exists for
  `advance`, which moves a stream any distance in 128 steps, and for matching
  another tool's output. numpy's `PCG64DXSM` mixes the state before stepping,
  with the 64-bit multiplier, and is the published reference users can
  check against; Go's `math/rand/v2` PCG uses a full 128-bit multiplier and
  mixes after stepping, so the two disagree. The older XSL-RR output is not
  offered: O'Neill replaced it with DXSM after it was shown to correlate
  across closely related streams.
- **Counting distributions follow numpy.** `unit` is numpy's `next_double`
  bit for bit, so porting `random_poisson` and `random_binomial` step for step
  gives algorithms with decades of use and a reference to compare against, and
  a fixed draw accounting to specify. BTPE is long, but inversion alone costs
  draws in proportion to the mean, and the beta-recursion alternative takes
  about `2 log2(trials)` gamma draws per value. One step departs: numpy's PTRS
  test computes the Poisson log mass as `-mean + k*log(mean) - log(k!)`, whose
  terms cancel catastrophically at large means, so `poisson` uses Loader's
  saddle-point form there and everywhere, for one algorithm at every mean.
  BTPE's final test has the same shape, but its squeeze band narrows faster
  than its error grows, and its measured spread is right up to 2^64 - 1
  trials, so it is kept as numpy has it.
- **`geometric` counts failures, not trials.** Its support then starts at 0,
  as `poisson` and `binomial` do, and as C++'s `geometric_distribution` and
  Rust's `rand_distr` count. numpy counts trials, which is this value plus one.
- **Counts are `u64`.** A count is never negative, so the type carries what a
  panic would otherwise check, and a mean or trial count above 2^63 still has a
  result type.
- **`gamma` below shape 1 uses Marsaglia and Tsang's boost.** The same paper's
  method for a shape of at least 1, with one extra `open_unit` power, keeps one
  algorithm for every shape; numpy instead uses a separate rejection sampler
  there.
- **`sample` rearranges in place.** Partial Fisher–Yates needs no allocation,
  works on any element type, and leaves the unchosen elements behind the
  sample. Floyd's algorithm, which picks indices from a range without
  materializing it, needs a set and waits for a caller.
- **`Weighted` is an alias table.** Vose's construction is linear and draws in
  constant time, against a cumulative table's logarithmic binary search. The
  construction order is specified, so a table's picks replay from a seed. A
  draw reads a column's chance and usually its alias, so the two are one array
  of pairs: from a million weights, where the table is out of cache, four
  million picks took about a quarter less time than from two parallel arrays,
  and at a thousand weights the same.
- **Derived values need no generator.** Procedural content wants a value fixed
  by a place, such as a chunk's coordinates, whatever order places are
  visited in. `split` cannot give that, since a child depends on every draw
  its parent made first, and a program that writes its own coordinate hash
  usually reaches for ordinary `*`, which panics, or a map's `hash`, whose
  seed changes every run. `mix64` and `Seed_Path` are the library's answer,
  and SplitMix64's finalizer was already the package's, behind `from_seed`
  and `split`.
- **A path is a value built word by word.** A variadic `derive(seed, ..u64)`
  would take a negative coordinate only through `math.wrap`, since `u64(-1)`
  panics, and a `..i64` would do the same to a `u64` ID. A generic `with`
  takes either, and a word as its value modulo 2^64 makes `i32` and `i64`
  coordinates agree, so widening one keeps a world. A copyable value lets a
  prefix, a world's terrain domain, be computed once, which is most of the
  cost of a lookup. Byte strings were left out: a word field and a byte field
  at one position could encode alike unless every field paid for a tag, and
  a domain is a constant the program names.
- **Each word is mixed before it meets the state.** A cheaper step,
  `mix64(state ~ w)`, is a bijection of each word too, but two states differ
  by an exclusive-or then, so path `(a, x)` equals `(b, x ~ d)` for one `d`
  along the whole axis: one world's terrain is another's, shifted. Among a
  million worlds or entities, some pairs' `d` falls within the coordinates in
  use, about 2^-32 per pair. Mixing the word first scatters that relation, at
  two `mix64` per word instead of one. The count is the last word, so a
  value is not the state every child continues from, as it would be were
  `value()` the state: `(a, x)` would then be one step from `(a)`'s value for
  every `x`. One child still is, the one whose next word is the parent's
  length: `(a)` encodes as `a, 1`, and `(a, 1)` continues from that state.
  Nothing outside the package reads a state, and every step is invertible,
  so no keyless finish could hide such a relation; the count keeps it to one
  child and gives the empty path a nonzero value.
- **Derived values are frozen, not versioned.** A seeded generator's values
  replay, and a replay can refuse another `SEQUENCE_VERSION`. A derived value
  is more often an identity, saved in a file or agreed with a peer, and an ID
  that changes with a release is a broken save. So `mix64` and `Seed_Path`
  never change and a successor would be a new name, as the generators are
  named for their algorithms.
- **`with` requires its result.** It returns a longer path and leaves its
  receiver alone, as a value should, but its name reads like a mutation, and
  `path.with(x);` alone would silently derive from the shorter path.
- **Seeding never reads the clock.** Processes started together share a clock
  reading and often a process-ID range. The documented idiom is to draw a seed
  with `secure_u64`, record it, and seed with `from_seed`.
- **OS entropy panics instead of returning an error.** The system generator does
  not fail on a supported system, as Go 1.24's `crypto/rand` also concludes.
  Continuing with predictable bytes would be worse than stopping. A `Status`
  would put an `or_return` on every seed for an error no caller can handle, and
  a new `io.Operation` would break exhaustive switches over it.
- **Draw mappings are specified.** A seeded program's output is behavior a
  reader can depend on, so how each procedure maps draws to values is part of
  its contract, not an implementation detail. The ziggurat tables are constants
  rather than computed at startup, so most normal and exponential values call
  no `exp` or `log` at all.
- **Distributions use `core:math/repro`.** A seed that replays only on the
  machine that recorded it is not much of a contract: a replay, a lockstep
  peer, or content generated from a shared seed needs the same values
  everywhere, and a count that differs shifts every later draw. Correctly
  rounded functions give that, and let a distribution run at compile time.
  Numpy, C++'s `<random>`, and Rust's `rand_distr` call the platform's
  library instead and are faster for it, by up to 16 times for `beta` by
  Jöhnk's method, though not at all for `normal` and `exponential`. A second,
  fast set beside the reproducible one would list every distribution twice,
  and the slow paths are better won back in `core:math/repro` itself, for
  every caller. Switching in place changed few values: of 2 million seeded
  draws of each distribution, only `log_normal` and `gamma` below shape 1
  changed any bits, and two of the 1,028 ziggurat entries had been the
  UCRT's and an ulp off. Measured on 2026-10-29 at `-opt=speed` against the
  UCRT's functions, `normal` and `exponential` stayed at about 7 and 4 ns,
  `gamma` of shape 0.5 went from 40 to 112 ns, `poisson` at a mean of 4 from
  24 to 53, `geometric` from 13 to 69, and `beta` by Jöhnk's method from 13
  to 205.
- **Reproducible math is a package, not a switch.** `core:math/repro` and
  `core:math` coexist, so a game's simulation can be reproducible and its
  renderer use platform math in one executable, and a library states which it
  depends on in its imports. A global switch that silently redirected every
  dependency's math would let a build flag change a library's results, and
  the optimization level and CPU level decide effort and instructions, never
  a contract. `core:math` keeps the C library until a release decides
  otherwise (see [Future plans](future-plans.md#standard-library-maturity)).
- **Reproducible means correctly rounded.** A fixed approximation, fdlibm's
  or musl's, would be deterministic too, but it freezes one algorithm's bits,
  so every bug fix is a breaking change, and it matches no other
  implementation. A correctly rounded result is defined by the arithmetic
  alone, so it is the same on every machine and at compile time, and the most
  accurate the width holds; determinism and accuracy are separate properties,
  and correct rounding gives both for ordinary results, which leaves only the
  special cases and NaNs to specify. The functions are written in Loke rather
  than bound from C, so compile-time evaluation runs the same code, and a
  missing function is missing rather than a fallback to `libm`. Each has a
  double-`f64` fast path within about 2^-67 relative, deciding at twice its
  bound, and a slow path in 320-bit fixed point for the rest; most `_f32`
  functions first try a single `f64`. `sqrt` is the instruction, which IEEE
  754 requires to be correctly rounded: a software root agreed with it and
  took 42 ns to its 1.5. A slow path is a proof only with a bound on how
  near a result comes to a midpoint, which for one argument the published
  exhaustive searches for hard-to-round cases give; `exp`, `log`, `sin`,
  `cos`, and `tan` rest on them, so they are as sound as those searches,
  and tests on a finite corpus are regression evidence.
- **What is not proved of `core:math/repro`.** `sin`, `cos`, and `tan` are
  [proved correctly rounded](standard-library.md#coremathrepro). `pow`'s slow
  path is within 2^-240 of x^y, and a value within 2^-230 of a midpoint is
  tested for being exactly that midpoint, so it decides every argument unless
  an x^y that is not a midpoint comes within 2^-230 of one. The slow paths of
  `atan2`, `asin`, and `acos`, within 2^-305, and of `log2` and `log10`,
  within 2^-248, never meet a midpoint, but could meet a result that close to
  one. For one-argument functions exhaustive searches bound that distance, but
  none for binary64 `asin`, `acos`, `log2`, or `log10` is relied on here, and
  no search covers two `f64` arguments. This is a limit of what is known, not
  work left to choose: a published search would close a function's case, and
  the results are the same everywhere either way.
- **The composite magnitudes are `core:math/repro`'s.** The only callers of
  a nondeterministic function outside `core:math`'s own procedures were the
  magnitudes of `Complex` and `Quaternion`. `core:math` cannot call
  `core:math/repro`, which imports it, and `repro.hypot` took 30 ns to the
  UCRT's 4.4, so `abs` keeps the C library and `core:math/repro` adds
  `complex_abs` and `quaternion_abs`, the second rounded once where `q.abs()`
  nests `hypot` and rounds three times. `hypot`'s proof of correct rounding
  does not carry over to four components, whose smallest square can be finer
  than any fixed point holds and still decide a near tie, so a root within
  2^-300 of a midpoint is settled exactly in integers over the whole span,
  about 4,200 bits.
- **Reproducible results carry a version.** `repro.RESULTS_VERSION` and
  `random.SEQUENCE_VERSION` change with any result of their package. Correct
  rounding is a fixed target, but a bug fix still changes a shipped result,
  so a replay or lockstep peer records the versions and refuses another,
  rather than relying on the contract being unchanged. No build-configuration
  field is needed, since no CPU or optimization level changes a value. The
  rest of a lockstep recipe is the program's: a fixed timestep and input
  order, no clock, entropy, address, map order, or scheduling in a step, a
  canonical serialization with explicit byte order, an explicit rule for
  signed zeros, which `==` equates but later arithmetic does not, and a
  specified tie rule for SIMD extrema of equal signed-zero lanes, as
  [examples/lockstep.loke](../examples/lockstep.loke) shows. NaN results of
  `core:math/repro` are canonical, but other arithmetic NaNs are not; a
  program that inspects or serializes NaNs canonicalizes them first.
- **Two `f64` experiments did not pay.** On 2026-10-30, specializing `log2`
  and `log10` to their constant, so that its split folds, saved 1.3 of their
  13 ns over `log`; and one trigonometric kernel with its coefficients chosen
  by the quadrant, as the `f32` first approximation does, took 43.2 ns
  against 42.8 for the branch it removed. The remaining `f64` gap is the
  double-`f64` kernels' arithmetic, which a latency count of each chain, as
  shortened `exp`'s and `log`'s, would locate.
- **Four tidier shapes cost time, and stayed out.** On 2026-12-20, with the
  package before and after linked into one program: one helper for the
  decision, the subnormal guard, and the scaling that end `exp` and `pow`
  took `exp` from 16.2 to 16.6 ns and `pow` a nanosecond longer, so each
  keeps its six lines; a float's split with one return, its subnormal case
  written as assignments, put the scaling product on every call's dependency
  chain, 18.2 to 19.5 ns for `log`; taking `log`'s table index from y rather
  than from the fraction bits y is built from cost 0.25 ns, a round trip
  between the float and integer registers; and `payne_hanek` reading its
  significand through `dyadic`, which allows a subnormal argument, took
  `sin` of a large argument from 57.3 to 60.1 ns. The same day, setting a
  trigonometric `f64` result's sign bit in place of branching on the sign,
  which the `f32` results already did, took 1.4 ns off the 40 of `sin` and
  `cos` over [-10, 10] and 1.9 off the 46 of `tan`.
- **`Time` is an `i64` of nanoseconds.** It is what `fs.Metadata` already
  held and what Odin uses: arithmetic is one integer operation, and 1677 to
  2262 covers every clock reading and every file time. Seconds and
  nanoseconds in 16 bytes, as Go and jiff hold them, would make
  `Offset_Date_Time.to_time` total, at twice the size and with a carry in
  every operation. Dates outside the range stay in the calendar types.
- **Dates count days.** A `Date` holds days since 1970 rather than a year,
  month, and day, so its zero value is a date, 1970-01-01, rather than month
  0, and comparing and stepping are integer operations. The fields come back
  through Hinnant's `civil_from_days`, which is exact over the whole range
  without tables. It answers all three at once, so `Date.components` hands
  them over together: a caller laying out a date of its own would otherwise
  convert the same count three times, through `year`, `month`, and `day`.
  The private conversion keeps the month a number, and `components` makes it
  a `Month`. Converting inside it put the check's panic in `year` and `day`
  too, and at `-opt=speed` the three accessors on one date, which the
  optimizer had folded into about one conversion, then took three times as
  long (2026-12-20).
- **Years are 0000 to 9999.** They are the years ISO 8601 writes in four
  digits without prior agreement and the ones RFC 3339 allows, and widening
  the range later breaks nothing.
- **A duration prints in a short form.** ISO 8601 spells 153 milliseconds
  `PT0.153S`, which reads poorly in a log line. The short form is close to
  Go's, but drops zero components, `1h30m` where Go prints `1h30m0s`, since
  every number carries its unit. ISO 8601 remains a style away and both forms
  parse.
- **There is no `DAY` and no `Duration / Duration`.** With daylight saving a
  calendar day is not always 24 hours, so steps of days belong to `Date`.
  `Duration / Duration` beside `Duration / i64` would make `d / 2` ambiguous,
  because the constant converts to either; the count of a unit is a method.
- **A leap second reads as second 59.** Rejecting `23:59:60` would fail
  valid RFC 3339 timestamps from a log written during one, and reading it as
  the next day's 00:00:00 changes the date, so a `Date` or `Time_Of_Day` read
  from the text would disagree with it. Second 59 keeps the date, hour, and
  minute as written, loses only what Unix time cannot hold anyway, and is
  what the Rust library jiff does. Values inside a leap second keep their
  order among themselves but can sort before the end of the second 59 they
  follow. Leap seconds are rare, the last at the end of 2016, and are to stop
  by 2035. The check is on the UTC minute, not the local one, because RFC 3339
  shifts the leap second by the offset: it is `05:29:60` at `+05:30`. Text
  without an offset could belong to any offset, so no minute can be ruled out.
- **A fixed precision truncates.** Rounding could print a second, or a day,
  that has not arrived yet. A fixed width also makes timestamps sort as text;
  the shortest form does not, because `.` sorts before `Z`.
- **`Offset_Date_Time` is not ordered.** Its fields would order 14:00+02:00
  after 13:00Z, although it is the earlier instant. Ordering by instant
  instead would make two unequal values neither less nor greater. `to_time()`
  makes the comparison explicit.
- **There are no named time zones.** Their data changes several times a year,
  and a stale copy gives wrong local times with no error. When a caller needs
  them, the data is the system's own, kept current by its updates: ICU on
  Windows and the TZif files elsewhere. The compiler never ships tzdata.
- **The local zone is Windows' own rules, read on each use.** The clock a
  user sees is the system's, so a zone from `TZ`, which only the C runtime
  reads, or from a copy of tzdata could disagree with it. Reading the setting
  at every use costs a registry lookup, about 9 µs, and lets a long-running
  program follow a change without a cache to invalidate or a value read at
  import. A failure panics for the reason `random.fill_secure` does: Windows
  does not fail here on a supported system, and a guessed offset would give
  wrong times silently.
- **On Linux the local zone is the one glibc would use.** A Linux system keeps
  its zone in `/etc/localtime` and lets `TZ` override it, and every C program
  on it, `date` included, reads both the way glibc does. Following the same
  steps, file then TZ string then UTC, makes a Loke program show the clock its
  neighbours show. Falling back to UTC rather than panicking is glibc's
  choice too, and a container without `/etc/localtime` is an ordinary system,
  not a broken one. Reading the file on each use costs about 10 µs, as
  Windows' registry lookup does, so it is read on each use for the same
  reason. A set-user-ID program reads only the system's zone files, as
  glibc's does, since `TZ` comes from whoever runs it and the program opens
  the file with its own rights. The secure-execution flag comes from
  `getauxval(AT_SECURE)`, which is glibc's own source for it.
- **A TZif file is a history and a yearly rule.** Windows gives one rule per
  year; a TZif file gives every change at its instant, and a TZ string for the
  years after its last one. The history is a list the package searches, and
  the TZ string becomes a year rule like Windows', so the evaluation of rules,
  the new year and `resolve` stay one piece of code, and the package's tests
  give it a history as they give it rules. A history cannot be folded into
  year rules: a year can hold three offsets, as Britain's did with double
  summer time in the Second World War, or change
  only its standard offset. The reader is RFC 9636's, written here rather than
  vendored, as [Named time zones](future-plans.md#named-time-zones) weighs.
  Comparing it with glibc's `localtime_r` over 1850 to 2100, to the second at
  every change, found no difference in any zone tried; glibc's only
  difference is with a TZ string before 1970, where it applies 1970's dates.
- **Offsets with seconds round to the nearest minute.** `Offset` is whole
  minutes because RFC 3339 writes no more. Local mean time and Monrovia's
  `-00:44:30` until 1972 are the only offsets with seconds, and rounding moves
  their local times by at most 30 seconds where truncating, as `strftime`'s
  `%z` does, would move them by up to 59.
- **The package evaluates the yearly rules itself.** Calling
  `SystemTimeToTzSpecificLocalTimeEx` for every instant would be simpler for
  `offset_at`, but `resolve` needs the reverse, and
  `TzSpecificLocalTimeToSystemTimeEx` picks one side of a gap or overlap
  without saying so. Its `SYSTEMTIME` also stops at 1601 and holds only
  milliseconds. Evaluating `GetTimeZoneInformationForYear`'s rules in Loke
  reaches the whole calendar, and taking a rule as data lets the package's
  tests give it the European Union's or Samoa's.
- **The new year is read as Windows reads it.** Windows' per-year rules say
  nothing about when one year's rule gives way to the next, so the reading
  was found by comparing with `SystemTimeToTzSpecificLocalTimeEx` over all
  141 zones of a Windows 10 installation. Taking the rule of the UTC year, as
  Wine does, disagreed in 14 zones wherever the rule changes at the new year.
  Taking over when the old rule's clock shows the new year disagreed in 41,
  for an hour each, until a midnight transition in January's first week was
  read as the state the year starts in: that is how Windows writes "this year
  starts in daylight saving", as in Perth in 2009, and it is also why Windows
  ends Central Brazilian Standard Time's daylight saving on January 1st in
  the years before its first record, 2004, rather than on the first Thursday
  that record names. With both, the two agree at every instant compared:
  hourly from 1990 to 2030 on both sides of each hour, and every 15 minutes
  around each new year and every 37 hours from 1678 to 2261.
- **A zone's own fixed rule stands when Windows' records do not apply.**
  `DynamicDaylightTimeDisabled` turns off the per-year records, not daylight
  saving: Windows then uses the fixed annual transitions the zone supplies,
  and only a zone whose transition dates are cleared, as turning off "Adjust
  for daylight saving time automatically" leaves it, shows standard time all
  year. A zone set with `SetTimeZoneInformation` can have no registry key, so
  `GetTimeZoneInformationForYear` has nothing to look up, though Windows still
  applies the zone's own rule. In both cases the package reads that rule, as
  `SystemTimeToTzSpecificLocalTime` does. `SystemTimeToTzSpecificLocalTimeEx`
  ignores the flag and still applies the records, but the zone is the one the
  clock shows, as .NET's `TimeZoneInfo.Local` also takes it.
- **`resolve` tries offsets rather than inverting the rule.** Each offset the
  zone uses within a day of the time is converted back, and those that show
  the time again are kept. That handles any rule, including a change of rule
  at the new year such as Samoa's skipped day, with at most four conversions
  for a Windows rule and no case analysis of its own. `Compatible` is the
  default of RFC 5545, Temporal, and Python's `fold=0`, and what a calendar
  entry at 02:30 on the spring change most plausibly means.
- **The sketch's `Resolution` needed no change.** A payload written
  `(before: Offset, after: Offset)` is an anonymous record, so a caller binds
  `.gap(before, after)` in any package: only a nominal record's fields are
  limited to the package that declares them. `Zone` is a struct around a
  private union, so a named variant can be added later without changing its
  type, and its zero value is the first variant's, UTC.
- **A zone prints what it holds, not what it shows now.** A fixed zone is its
  offset, so it prints as the `Offset` does, with `Z` at zero, as Java prints
  a `ZoneOffset`; `+00:00` would print the zero `Zone` unlike the `UTC` it
  holds. RFC 9557's bracketed suffix writes an offset zone `[+02:00]` and
  never `[Z]`, but that suffix belongs to a timestamp the package does not
  print. The system zone prints `local`, after `local_zone` and as Go's
  `time.Local` prints `Local`; no IANA identifier is `local`, so the text
  cannot be taken for one. Its current offset depends on the instant, so it
  would describe one reading rather than the value, and printing it would
  read the registry, panic where reading can, and leave log lines and test
  output to the machine's setting. The value follows the setting, so it keeps
  printing `local` once the system zone has a name: the name, like the
  offset, is the setting's at one moment, for an accessor to answer.
- **The rule evaluation is tested from inside the package.** Known rules have
  to reach private declarations, so they are `@(test)` procedures in
  `core/time/zone_test.loke`, which the integration harness runs for every
  bundled package that declares tests. A program under `tests/run` compares
  the public procedures with `SystemTimeToTzSpecificLocalTimeEx` in the
  machine's own zone. The package's foreign declarations take `rawptr`, as the
  clock's do, because a foreign symbol has one type: that program declares
  the same functions with its own structures.
- **A duration prints `µs`.** The `µ` is U+00B5, two bytes of UTF-8, as Go
  prints it. A console whose code page is not UTF-8 shows it wrongly, but
  that console misprints every non-ASCII string, and the parser accepts `us`
  and the Greek `μ` alike, so an ASCII-only writer loses nothing.
- **A JSON document keeps every repeated key.** Rejecting or collapsing them
  would build a hash table during every parse. Instead a lookup that matches
  twice is an error rather than a silent choice of the first or last, and a
  protocol that needs globally unique keys checks for them explicitly.
- **A JSON document stores offsets, not views.** A record holding a buffer and
  views into it would need address stability and an internal-borrow rule
  ([Pinning and self-referential types](#pinning-and-self-referential-types)).
  Node offsets into the source or the decoded text, with views computed by
  accessors wherever the document now is, need no language feature, and the
  document's input is a union of a borrowed view and an owned string.
- **JSON numbers keep their spelling.** Converting eagerly would round 64-bit
  identifiers through `f64`, lose negative zero and huge exponents on a
  rewrite, and spend time on numbers nobody reads. A conversion is asked for,
  and can fail even though the number is valid JSON.
- **JSON nodes are 16 bytes.** Four `u32` fields hold a kind and flags, a token
  offset, a payload, and a count; only a container needs its subtree's end, so
  iteration skips a subtree in one step. Four million nodes take 64 MB rather
  than the 96 MB of the 24-byte layout first considered. Smaller storage is
  not itself a throughput measurement, and no comparison has been made yet.
- **Root access is optional.** An empty, cleared, or failed document needs an
  ordinary representation, and a second owner type only to remove one unwrap
  would double the parser's surface.
- **JSON recognition is not `strconv`'s.** `strconv` accepts whitespace, a
  leading `+`, prefixes, and underscores, none of which JSON allows, so the
  scanner checks the spelling and `strconv` only converts it.
- **Floats are printed in Loke.** The runtime tried `snprintf` precisions until
  `strtod` read the value back, in the C library's "C" numeric locale, whose
  creation can fail. So printing a float could panic, `fmt.try_spell_f64` had a
  `Backend_Error` for writers that must report every failure, JSON's error codes
  carried it, and no constant could hold a float's text. Raffaello Giulietti's
  Schubfach needs one multiplication by a power of five for the value and one for
  each end of the interval that reads back, and removes all of that; Ryu gives
  the same text by dividing out digits, with more cases. `fmt.fixed` moved too,
  over a big integer, since it needed the same locale. The text did not change:
  on 2026-12-23 both printed the same for every `f16`, for each power of two and
  of ten with its neighbours, and for 27 million random `f64`, `f32`, and `fixed`
  values. Nothing of a float is spelled in C any more. Integers, runes, and
  quoting still are: they cannot fail, and one C copy serves every integer type.
- **The powers of five are computed from 105 words.** Parsing had a table of 1302
  words, which printing could have shared: it needs five to the -292 up to the
  324, 16 entries more than the table had, and rounds up where the table rounds
  down, which adding one corrects. But almost every program imports `core:fmt`,
  and would have parsed the table: 3.4 ms in the front end of a program that took
  17.4. Every 27th power to 192 bits and the powers up to 5^26 give the same 128
  bits for one more multiplication by each of three words. That costs parsing
  about 6 ns a number, 25 ns against 20 for a few digits and 56 against 51 for 17
  (`-opt=speed`; 139 against 101 and 306 against 254 without optimization).
- **`core:strconv/decimal` is a package of its own.** `core:strconv` imports
  `core:math`, which imports `core:fmt`, so `core:fmt` cannot import
  `core:strconv`. Declaring the shared parts in `core:fmt` would put a big integer
  and powers of five in its public interface, and a program whose only printing is
  a formatted panic would load all of `core:fmt`. Loading the package and checking
  its bodies costs a program that imports `core:fmt` about 7 ms in the front end,
  and a program that prints floats another 70 ms, or 120 with `fixed`, in clang at
  `-opt=speed`, which optimizes Loke code where it linked the C library's. Its
  executable is 50 KB smaller.
- **`strconv.parse_f64` is written in Loke.** It rounded through the C
  library's `strtod`. That made it foreign code, which
  [compile-time evaluation](design.md#compile-time-procedure-evaluation) keeps
  out of constants; it needed the "C" numeric locale, whose creation can fail,
  so the package carried a `try_parse_f64` and a `Backend_Error` for a failure
  no text causes, and `core:encoding/json` two access codes for them; and the
  UCRT reads only 768 significant digits, so the text was respelled into a
  fixed buffer first. The parser is now the Eisel-Lemire algorithm: up to 19
  significant digits are one multiplication by a power of five,
  which rounds every such input correctly. A longer spelling is rounded at its
  first 19 digits and at one more than them; if the two differ, every digit is
  compared with the point halfway between, as big integers. The two removed
  names and the two access codes are the breaking part.

  It cost about 100 lines more than the `strtod` version had, and a table of
  1302 words, since replaced (see "The powers of five are computed from 105
  words" above). With the table, a million numbers of a
  few digits parsed in 36 ms where `strtod` took 152, and a million of 17
  digits in 62 ms where it took 264 (`-opt=speed`; 220 and 350 ms against 309
  and 520 without optimization). A constant that only decoded the table from a
  string, less work than computing it, took over 200 ms to evaluate. Clinger's exact path for
  short mantissas, one floating-point multiplication or division, was 23%
  faster on numbers of a few digits and was left out: a third path to keep
  right, for a fifth of the time of the shortest inputs.
- **`strconv.parse_f64` keeps 768 digits and a sticky one.** No `f64` has more
  than 767 significant decimal digits, but the point halfway between two can
  have 768: the one between the largest subnormal and the smallest normal
  does. Past that many digits, only whether any is nonzero can matter. The
  parser kept 767 before, with the sticky digit as the 768th, and so read an
  exact 768-digit tie as just below it.
- **Small vectors and matrices are records, not `Simd`.** `Vector3(f32)` has
  the layout of `[3]f32` and `Matrix(f32, 4, 4)` that of `[16]f32`, so arrays
  of them have no padding the program did not ask for and go to a GPU upload
  or a C library as they are; `Simd(f32, 4)` is 16-byte aligned and takes
  only constant lane indices, the wrong contract for stored data. Vectors of
  2 to 4 components are named records, since `p.x` reads as the mathematics
  does and a fixed array has no `.x` and the language no swizzles. Matrices
  are one generic `Matrix(T, R, C)`, so a 6 x 6 spatial inertia or a 3 x 4
  fit needs nothing new, and a method bound restricts each operation to the
  shapes it means; a failed bound removes the method from that instantiation
  and leaves the type usable. A generic `Vector(T, N)` beside the named ones
  would give `N = 3` two vector types with a conversion between them, the
  interoperability problem the package exists to remove, so a vector of
  another length is a column matrix. No short names are exported: an alias
  is the same type, so a program's own `Vec3 :: linalg.Vector3(f32);` costs
  nothing, and the package avoids a grid of `Vector3f`, `Vector3d`, and
  `Vector3i`. Large or run-time sizes belong in `core:math/dense`.
- **The math records declare no `==`.** The vectors, `Matrix`,
  `math.Complex`, and `math.Quaternion` each had an `equal` operator that
  compared the components in order with the element's `==`, which is what
  [structural equality](design.md#comparison-operators) does for a record
  that declares nothing. Declaring it cost the types their
  [generated `hash`](design.md#maps), so a grid keyed by `Vector2(int)` was
  rejected, and so was a map keyed by any record that held one, such as
  `geometry.Aabb2(int)`. Writing a `hash` beside each `==` would have kept
  two hand-written halves coherent for no gain. A float vector is still not
  a key, for the reason a float is not.
- **`linalg` is generic over `Real`, not specialized for the floats.** The
  members that need a square root, trigonometry, or a degenerate-input test
  are bounded by `linalg.Real(T)`, whose slots `linalg` implements for `f32`
  and `f64` and a user type with inherent methods, so a dual number
  differentiates through a transform and fixed point and intervals work with
  nothing from the package. Blocks for `f32` and `f64` alone would have left
  those types with arithmetic only. Methods need no `_f32` suffix, since the
  receiver's type selects the member, and constructors that take only scalars
  are members of the instantiated type, `Matrix(f32, 4, 4).perspective(...)`,
  so an unfixed literal never chooses a width. `Real` requires unary `-`,
  since `T(0) - x` loses the sign of zero, and its bodies compare with `<` and
  `==` alone, since `Ordered` has no `<=` and `!(a < b)` holds for a NaN.
  `Matrix.splat` exists because a zero-initialized record holds `T`'s zero
  value, which for a user rational `{0, 0}` is not `T(0)`. `dot` is the
  bilinear product for every `T`; the Hermitian products need a conjugate
  and came with `linalg.Scalar` for the dense package.
- **Vectors are columns, stored column-major, and `a * b` applies `b`
  first.** It is the order OpenGL takes with `transpose = GL_FALSE`, Direct3D
  and Vulkan shaders read as `column_major`, and LAPACK expects; a row-major
  consumer transposes once at the boundary. `from_rows` lets a constant be
  written as a textbook prints it.
- **Conventions that differ between domains are names or arguments.** The
  clip depth is a required `Depth_Range`, since a silent default is the
  classic source of depth-buffer bugs; Vulkan's downward framebuffer `y` is a
  viewport choice, not a fourth range. Euler angles take a required sequence,
  since aerospace, robotics, and graphics each use a different one. The
  camera constructors are right-handed, as mathematics, OpenGL, glTF, and
  robotics are, with `_lh` forms for Direct3D's convention: a required
  handedness argument would be noise for the right-handed majority, and a
  right-handed library alone leaves the caller a `Z` flip that goes after the
  view matrix and before the projection, which is easy to place wrongly. The
  `_lh` projections are their twins times `diag(1, 1, -1, 1)`, bit for bit.
  Invalid projection parameters panic, as `math.clamp` does for reversed
  bounds, rather than returning an `Option` that no caller could handle
  usefully. Rotations are `math.Quaternion(T)`: a separate unit-rotation type
  could not keep its invariant through rounding, and since an extension
  `impl` is visible only in its own package, the rotation operations are free
  procedures.
- **`approx_equal` takes both tolerances.** The absolute one governs near
  zero, where a relative one means nothing, and no default suits both metres
  and nanometres. An ulp-distance model breaks down at zero, which is where
  geometric residuals land. An infinity equals only itself, since
  `relative * max(|a|, |b|)` is infinite for an infinite operand and would
  call `+Inf` close to `-Inf`.
- **The rotation formulas avoid cancellation.** `quaternion_between` takes an
  angle, `atan2(|u x v|, u . v)`, and an axis, `u x v` without its part along
  `u`, rather than a halfway vector: `normalize(u + v)` and `1 + dot(u, v)`
  cancel for nearly opposite vectors, and at `(1, 0, 0)` and
  `(-1, 1e-9, 0)` the halfway vector was off by `1e-9` radians. `to_euler`
  follows Bernardes and Viollet (PLOS ONE, 2022), one formula for every
  sequence, and takes the middle angle from `4*(w*q_j - sign*q_i*q_k)`, which
  does not cancel near 0, rather than from `2*atan2(n, p) - pi/2`; gimbal
  lock is a pair within two ulps of each other, since at `f64(pi/2)` the pair
  left by rounding is about one ulp. `slerp` takes its angle as
  `2*atan2(|a - b|, |a + b|)`, accurate for close rotations where
  `acos(dot)` is not, so neither it nor `nlerp` has a degenerate case to
  return an `Option` for. `quaternion_from_matrix` returns a non-negative real
  part, so a round trip gives the same quaternion and not its negation.
- **Only three `f32` transforms use lanes.** `transform_point`,
  `transform_direction`, and a 3 x 3 `m * v` at `f32` compute in a
  `Simd(f32, 4)`, since LLVM compiled their scalar forms to two lanes and a
  separate third: `transform_point` went from 2.48 to 1.84 ns. A 4 x 4 product
  and `m * v` of a `Vector4` already vectorize to what lanes give. `f64` lanes
  are two registers at `x86-64`, where `transform_point` ran 2.55 against
  2.42 ns, faster only at `x86-64-v3`, and a program cannot choose by CPU
  level in source. `rotate`'s cross products need lane shuffles, 23 % slower
  at `f64`, and repacking a 3 x 3 product's columns gained 2 to 9 %, too
  little for a second form. A hand-written loop over slices is slower than
  the package, a product by three times, because it bounds-checks each index
  where the records index fixed arrays by constants.
- **Geometry shapes are plain records with named dimensions.** Public fields
  with no padding beyond their vectors' let an array of boxes or triangles go
  to a foreign API as it is. `Aabb2` and `Aabb3` follow `linalg`'s named
  vectors: a generic `Aabb(T, N)` would need a vector type chosen by `N`,
  which `linalg` rejected for the vectors themselves, and the two dimensions
  share private generic helpers instead. `Aabb` is the name graphics,
  physics, and Ericson's *Real-Time Collision Detection* use; `Box` would read
  as the owning [`Box(T)`](design.md#owned-values). A box is its corners,
  which the slab and overlap tests read, rather than a center and extents,
  which cannot represent every box of float corners exactly. A plane is
  `dot(normal, p) == offset` rather than `dot(n, p) + d == 0`, so `offset`
  reads as the distance from the origin along the normal with no sign to
  remember. The package is `core:math/geometry`, beside `linalg` and `dense`,
  where its dependencies and its siblings are, rather than a top-level
  `core:geometry`.
- **Every geometric solid is closed.** Touching shapes intersect and
  `contains` holds on the boundary: that is the collision literature's
  convention, and the only one under which an overlap test between closed
  sets has an exact answer. An integer `Aabb2` is closed too; a pixel or UI
  rectangle with an exclusive maximum belongs with the image and UI code that
  needs it, whose conventions, a width and height or a corner, differ again.
  An empty box has no nearest point, so `closest_point` and the distances
  panic for one rather than answer with a point outside it, and a negative or
  NaN radius panics rather than meaning empty, which would make `contains`
  with `r*r` silently true.
- **Geometric conventions are arguments.** A ray query's `t_min` and `t_max`
  are required, since a default of `[0, inf]` would hide the self-intersection
  bug every ray tracer meets first; the frustum's clip depth and the polygon
  fill rule are required because the domains disagree on them. `cast` takes
  the reciprocal direction as an argument rather than through a second ray
  type. The slab test (Williams et al., 2005) is conservative because bounding
  volumes are where a false miss loses a hit and a false hit costs one more
  test. Its widening is `2*gamma(4)` of the larger end's magnitude, from Ize's
  (2013) `gamma(3)` bound on each distance, rather than `far*(1 + 2*gamma(3))`,
  which narrows a line's range where it is negative. The triangle test is the
  watertight one of Woop, Benthin, and Wald (2013), since Möller and
  Trumbore's leaks at shared edges; it leaves out their axis swap for a
  negative direction, which keeps the winding only for backface culling,
  which `cast` does not do.
- **The predicates are exact, in two stages.** Kettner et al. (2008) show the
  floating-point formulas judging points collinear one way and not another,
  building hulls with a dent, and flipping Delaunay edges forever. Shewchuk's
  (1997) adaptive method needs exactly what
  [Floating-point operators](design.md#floating-point-operators) guarantees,
  and the package keeps its own copy of the error-free sum and product rather
  than adding them to `core:math/repro`'s API. Shewchuk adds two intermediate
  stages between the filter and the exact determinant; here the exact path
  goes straight to the determinant of the raw coordinates, expanded into
  pairwise minors so that no coordinate difference has to be exact. The sign
  is the same and is reached only near a degenerate input. `f64` exactness is
  a documented range for each predicate rather than every finite input:
  scaling by a power of two outside it would cost a branch on every call, and
  can be added without changing a result inside it. The predicates need only
  `Numeric` and `Ordered`, so integers and user ordered types get them, and
  one `Sign` serves all four, since "positive" means something different for
  each anyway. `insphere`'s exact path keeps its 100 KB of expansions in its
  own frame, so the common path's stays small.
- **Polygons are slices, and a ring does not repeat its first vertex.**
  Polygons come from files, tessellators, and other libraries as arrays of
  points, which a slice borrows without a copy. A ring closed by repeating its
  first vertex, as GeoJSON writes one, has an edge of no length, which
  `is_convex` and `is_simple` reject; the caller drops the last vertex.
  `is_convex` counts the sign changes of `b.x - a.x` around the polygon, which
  tells a convex pentagon from a pentagram with comparisons alone. Andrew's
  (1979) monotone chain takes into its upper chain only the points above the
  line from the first sorted point to the last, so `out` needs room for `n`
  points rather than `2n`.
- **Only the `f32` box cast uses lanes.** Its three slabs are a
  `Simd(f32, 4)`, since LLVM compiles the scalar choice of each slab's near
  face to a branch on the direction's sign, which a random ray mispredicts
  half the time, and a lane-wise select is never a branch. `f64` lanes are two
  registers at `x86-64`; they were 20 to 25 % faster at `-opt=speed` but
  13 % slower at `-opt=aggressive` and 64 % slower at `-opt=size`. The
  predicates' filters in lanes were faster only at `x86-64`, and a slab test
  without branches was 35 % slower. Timings moved with code placement, a
  hand-written loop whose code did not change running 18 % faster after an
  unrelated change, so each decision needed an effect at both CPU levels and
  was checked at `-opt=aggressive` and `-opt=size`. What separates the casts
  from a hand-written loop is mostly not their robustness: LLVM vectorizes the
  hand-written box loop four rays at a time, which the cast's branches
  prevent. The predicates' exact paths are `@(cold)`
  ([Cold procedures stay out of line](#cold-procedures-stay-out-of-line)).
- **Geometry recomputes out-of-range values instead of always widening.** A
  ball query, a ball cast, or a triangle cast whose squares, edge functions,
  or determinant are normal numbers keeps its `T` arithmetic and its bits;
  only one whose values overflowed or underflowed is computed again in
  `f64`. A ball cast scales its direction apart from its positions, since
  `t` is a ratio of the two and a unit direction is common with any size of
  ball. `f32` widens
  to `f64` because every product of two `f32`s is exact there and no `f32`
  square leaves its range. `f64` has nothing wider, so it scales by powers of
  two, which are exact and change no rounding, in steps of `2^64` so that the
  scale factor itself never overflows; a triangle whose largest sheared
  coordinate is within `[2^-64, 2^64)` is not scaled at all, since scaling a
  unit-sized triangle down would round away the bits of a subnormal corner.
  Loops of multiplications by constants find and apply the scale with no
  bit manipulation, and keep the triangle cast and the overlap tests
  evaluable at compile time.
- **Dense decompositions rescale by powers of two.** `symmetric_eigen` and
  `svd` scale a matrix outside a safe range first, as LAPACK's `syev` and
  `gesvd` do, rather than making each deflation test, shift, and rotation
  overflow-safe on its own: a half-scale form of the convergence test alone
  still leaves the shift's `d1 - d0` and the bidiagonal's products to
  overflow. LAPACK's `lascl` multiplies by a ratio that rounds each element;
  a power of two rounds nothing that is not subnormal, so a scaled matrix
  gives the unscaled method's bits wherever that one worked, and the
  same-bits promise and every earlier result stand. The limit is the
  largest power of two whose square is finite, rather than LAPACK's
  `sqrt(1/smlnum)`, because it is found with `is_finite` alone, so a user
  real type such as a dual number gets the same limit and keeps `f64`'s
  bits. The Householder builder halves its operands only when
  `alpha - beta` overflows, since halving always would round a subnormal
  operand, and rescales a subnormal column as `larfg` does, so `Q` stays
  orthonormal. `reciprocal_condition` multiplies its right-hand sides by a
  power of two near `|A|_1` instead of tracking a scale through each
  triangular solve, as LAPACK's `latrs` does: Hager's estimator is
  homogeneous, so one factor keeps a well-conditioned matrix's solutions
  near 1 at any scale, and the plain solves are kept.
- **A dense matrix is one owner and two strided views.** `Matrix(T)` owns
  column-major storage, the order LAPACK, Fortran, and `linalg.Matrix` use,
  and `View(T)` and `View_Mut(T)` borrow elements anywhere through a row and a
  column stride, so a block, a transpose, a row, and a foreign buffer in
  either order are one type without a copy, and a vector is a view with one
  column. The strides are private and every constructor checks the extent
  once, so the kernels index through `unsafe.raw_data` with wrapping
  arithmetic and stay memory-safe. Before the package was written, a spike
  measured a 256 x 256 product through a view's checked `[r, c]` at five to
  eight times the final kernel's time, and checked index arithmetic alone
  kept the loop from vectorizing
  ([Overflow checks in index arithmetic](#overflow-checks-in-index-arithmetic)).
  The one rule, not a run-time check, keeps `multiply_into(out, a, b)` from
  writing what it reads. Strides are not negative; a reversed view waits for
  a caller.
- **A dense matrix copies, and has no operators.** `@(move_only)` would stop an
  accidental copy, but a matrix is a value in every numerical language, an
  algorithm sometimes wants the copy, and the copy-cost diagnostic already
  names it. `*` and `+` allocating from the default allocator, as NumPy and
  Eigen read, would hide an allocation and a temporary per operator, the cost
  a numerical program most wants to see, so each operation is a named
  procedure with an `_into` form that never allocates. One `dense.Error` for
  every numerical failure keeps `or_return` working through "factor, solve,
  refine"; a type per factorization would say more in each signature and
  break that chain. The package is `core:math/dense` rather than
  `core:math/matrix`, which reads as the home of the fixed-size matrices too,
  or `core:math/linalg/dense`, a longer import for the same relation.
- **Dense results keep one order, so there is no BLAS and no blocked QR.** A
  foreign BLAS is faster, and its bits differ by machine, library, and thread
  count; it belongs in a package that binds one and states that contract, not
  behind a flag. Cache blocking, `Simd` lanes across outputs, and a pool that
  splits the output keep each element's order, so `lu` and `cholesky` are
  blocked. Splitting one sum into several accumulators does not, and neither
  does the compact WY form of blocked Householder QR, LAPACK's choice, so QR
  applies its reflectors a panel of columns at a time instead, and a faster
  QR with other bits waits for a caller. Cholesky without a pool is
  left-looking, 18.6 against 14.4 operations a nanosecond at `n = 1024`,
  since it reads each earlier column once a panel and writes only the panel;
  with a pool, the right-looking update is the one that splits into tasks.
  Recording a sweep's rotations and applying them to the vectors in blocks
  kept the bits and was 45 % slower, since applied at once, each rotation's
  update overlaps the serial computation of the next, so the eigensolver and
  the SVD apply them one at a time. Which loop is outside is free where each
  element keeps its own sequence, so a sum along a row of the storage is kept
  for every row at once and the walk goes down the columns: the row
  reflectors of a 1024 x 512 bidiagonalization took 140 ms that way against
  360 ms four rows at a time, and `norm_infinity` of a 4096 x 4096 matrix 19
  ms against 180.
- **The dense iterations pool their limit.** `symmetric_eigen` and `svd` allow
  `30 n` sweeps for the whole matrix rather than 30 for each value, as
  `dsvdc` and `imtql2` have it. In a 200 x 200 column-graded matrix the shift,
  computed from the small trailing block, is lost in rounding against the
  large top of the bidiagonal, so the sweeps converge only linearly: the first
  singular value took 62 sweeps and the other 199 took 212 between them.
  LAPACK's `bdsqr` pools its limit too. Neither decomposition has an in-place
  form: each needs scratch vectors beyond the matrix, which would take a
  workspace argument, and the allocator argument already places everything.
- **Complex elements share one generic implementation.** `linalg.Scalar(T)`
  adds `T.Real`, `conjugate`, `real_part`, and `imaginary_part` to what a
  number needs, and generic code recognises a real `T` as `T == T.Real` and
  keeps the real form of each step there, so no real result changed when
  complex elements arrived, and `math.Complex` needs no second implementation
  of each algorithm. The conjugate transpose is a view, `View.adjoint()`;
  `View_Mut` has none, since a write through it would have to conjugate on
  the way in. `dot` conjugates nothing, as `Numeric` defines it.
  `symmetric_eigen` keeps its name for a Hermitian matrix, since a complex
  symmetric one, `A = A^T`, is not what it computes. A pivot's magnitude is
  LAPACK's `cabs1`, `|re| + |im|`, which needs no square root and is `|x|`
  for a real element.
- **The integer bit operations are compiler-known, and zero is the width.**
  A population count or a zero count written in Loke is a loop or a SWAR
  fold, and the default `-opt=none` build runs it as written; set-bit
  iteration in an engine's inner loop needs the one instruction. The library
  had grown three private copies (a SWAR `popcount` in `core:container`, a
  binary-search `leading_zeros_u128` in `core:math`, and a `rotate_left` in
  `core:random`), which the public operations replace. A zero operand
  counts as the width, LLVM's defined form of `ctlz` and `cttz`, rather than
  poison or a panic: `W - leading_zeros(x)` is then the bit width of every
  `x`, and a zero word ends an iteration rather than needing a guard. The
  counts return `int`, as `len` does, whatever the operand's width, and read
  a signed operand's two's-complement pattern rather than refusing it, as
  the bitwise operators do. Odin spells them `count_ones`,
  `count_leading_zeros`, and `count_trailing_zeros` in `base:intrinsics`
  and returns the operand's type; Rust's `count_ones`, `leading_zeros`, and
  `trailing_zeros` are the names kept here.
- **A rotation count is an `int`, taken modulo the width and floored.**
  Every count is then defined without a panic, and a negative count rotates
  the other way, as Go's `bits.RotateLeft` does, so one procedure serves a
  rotation whose direction is computed. A shift's count panics when
  negative because a negative shift has no single meaning; a negative
  rotation does. The rotations are compiler-known for the same type rule as
  the counts: written in Loke over `Integral(T)`, a record that
  merely has the operators would be rotated at a width it does not have.
- **The power-of-two operations read the value, and the round-up is checked
  arithmetic.** A power of two is a number, so `is_power_of_two` answers for
  the value: a signed minimum has one set bit but is negative, and calling
  it a power of two would make `is_power_of_two(x)` true where `x > 0` is
  false. `next_power_of_two` is the least power of two at least its operand,
  which is 1 for every operand up to 1, so zero and a negative operand need
  no panic or special case of their own; Rust and C++20 offer it only for
  unsigned types, which Loke's `int` lengths would make every caller
  convert. A result past the type's largest power is a mathematical result
  that does not fit, and design.md "Integer overflow" already says what that
  does: it panics, and is a compile-time error where it is folded. The
  arithmetic policies are panic, wrap, and checked; the checked form,
  `checked_next_power_of_two`, is kept, while a wrapping one is not, since
  the low bits of the power that does not fit are zero, never a power of
  two. The checked form is compiler-known like the rest, not written over
  `Integral(T)` as `checked_add` is, because a `distinct`
  integer has no arithmetic until it is given some and would fail that
  constraint where the other bit operations accept it. `bit_width` is C++20's
  name for `W - leading_zeros(x)`, Go's `bits.Len`, and reads the pattern as
  the counts do, so a negative value needs the full width; `reverse_bits`,
  `is_power_of_two`, and `next_power_of_two` are Rust's names.
- **An index set is a set, as `Bit_Set` is.** Its members are the indices
  present, so `len` counts them, `cap` is the capacity, and iteration yields
  the present indices, with the verbs `Bit_Set` already uses. A packed
  `[N]bool` with `len == N` is the other reading, but every engine use named
  for it (dug cells, dirty cells, visited cells) asks set questions:
  whether an index is present, how many, and which. The name says what a
  member is, which `Bit_Set(Enum)` says by its parameter; Odin's
  `core:container/bit_array.Bit_Array` is the dynamic, `get`/`set` reading.
- **One contract over three storages, written once.** A fixed set lives in
  a chunk record, a run-time capacity needs an allocator, and an arena or a
  record field the caller already owns needs neither, so the gap asked for
  one of the first and the last. Rather than three APIs, every operation is
  a private procedure over a word slice and a capacity, the owners lend a
  view, and a procedure that takes `Index_View` takes them all, as
  `core:math/dense` lends `View` from `Matrix`.
- **A view ignores and preserves the bits past its capacity.** A caller's
  words are not ours to clean, and a view that required clear tail bits
  would make every `over` a scan or a trust. Masking the final word on each
  read and writing only below the capacity costs one `and` per operation,
  and lets a caller pack other data into the spare bits. An owner keeps them
  clear as well, so `Index_Set(N)`'s generated `==` compares words.
- **The byte form is fixed, and the words are not it.** Words in host order
  would make a save written on one machine unreadable on another of the
  other byte order, and exposing them as bytes would invite exactly that.
  So the words are reachable only as `u64` values through a view, and the
  file form is its own operation, least significant bit first in each byte
  and bytes in index order, which is also what a little-endian host's words
  look like, so a reader in another language can take it as either. Padding
  in the final byte must be zero: a reader then rejects a save of a larger
  capacity instead of quietly dropping its high indices.
- **`i in set` panics where `contains` does.** A range's `in` answers
  `false` for a value outside it, so the operator could have read an index
  outside `0 ..< cap` as absent. But every other index set operation treats
  such an index as a programmer error, as an array index is, and an `in`
  that quietly answered would hide the miscomputed index that a `contains`
  in the same place reports. The operator is `contains` respelled, so the
  two can be swapped without changing what a program does.
- **An index set's checks are `panic`, not `assert`.** An array's bounds
  check is in every build, and the index sets promise what an array index
  does, while [`-no-assert`](design.md#built-in-procedures) may remove a
  runtime assertion. With the check removed, `set(i)` for an `i` in the final
  word's padding would set a bit no member has, and an owner's word-wise
  `==` rests on those bits being clear.

- **[Selection](standard-library.md#partitioning-and-selection) and
  [`sort_by`](standard-library.md#sorting-slices) are plain Loke, not runtime
  routines.** Generic Loke gets the comparator inlined into each instance and
  needs no compiler bridge, and the bounds checks it keeps proved cheap. The two
  share the pivot sample, Hoare partition, and insertion sort, and `sort_by`
  falls back to `make_heap` and `pop_heap`. A measurement on 2026-11-06, at
  `-opt=speed`, best of several runs on random keys, put `select_nth_by` at the
  middle index against `sort_by` followed by the same read: 3.6 µs and 80 µs at
  10³ `int`s, 0.63 ms and 13.3 ms at 10⁵, and 6.7 ms and 162 ms at 10⁶; for a
  32-byte record, 4.0 µs and 88 µs, 0.77 ms and 14.9 ms, and 9.7 ms and 184 ms.
  `sort_by` was then the runtime's C introsort, reached through a call-scoped
  thunk per comparison. Written in Loke, on 2026-11-21 at `-opt=speed`, 65 sorts
  of 32,768 scattered keys took 144 ms rather than 254 for `int` and 119 ms
  rather than 290 for a 32-byte record, and 8 sorts of 2,048 records of 4,112
  bytes took 20 ms rather than 77; at `-opt=none` they took 365, 480, and 62 ms
  rather than 640, 860, and 137. A plain procedure is one comparator type per
  signature, so every `sort_by` and selection given one shares an instance, and
  LLVM may stop inlining the procedure into a shared helper: in that benchmark a
  middle selection rose from 15 to 20 ms once `sort_by` used the same type, and
  stayed at 15 ms with a record comparator. The contributed `values.sort()` and
  `values.reverse_sort()`, which also sort a `[dynamic]T`, then reached the runtime
  introsort, an indirect call per comparison: 65 sorts of 32,768 scattered `int`s
  took 207 ms with `slice.sort` and 106 ms with `slice.sort_by(values,
  slice.Ascending(int){})`, and 212 and 120 ms for a 32-byte record. Since
  2026-11-21 the members call `slice.sort` and `slice.reverse_sort`, which are
  `sort_by` with `Ascending` and `Descending`, so the runtime has no sort and the
  compile-time evaluator no merge sort of its own, which sorted stably where the
  emitted program did not. Filling and sorting 32,768 scattered keys 65 times then
  took 113 ms rather than 230 for `int`, and 129 ms rather than 224 for a 32-byte
  record with its own `<`. The members load `core:slice` as a `parallel` block
  loads `core:thread`. That required `slice.sort`'s `Ordered` bound to accept a
  `package main` type's private `<`, as a slot would
  ([Interface bodies](design.md#interface-bodies)), which the member had always
  accepted.
- **The first and last ranks are a minimum and a maximum.** Selecting either
  scans once, as `min` and `max` do, and swaps the winner into place: `n - 1`
  comparisons and one swap, where introselect partitions the whole range at
  least once. Rust's `select_nth_unstable` does the same.
- **Selection falls back to the median of medians, not to heapsort.** libstdc++'s
  `nth_element` falls back to heapsort past a depth limit, which bounds the worst
  case at O(n log n). Introselect with a median-of-medians fallback, as Rust's
  `select_nth_unstable` uses, promises O(n) at the cost of a rarely run path: a
  round that keeps more than ⅞ of its range is bad, and after four bad rounds every
  pivot is a median of medians. Such a round costs its range plus a selection on a
  fifth of it, so it must keep less than 4/5 of the range for the total to stay
  linear. At most ¾ of the range is strictly smaller than such a pivot, reached
  at 24 elements and nearer 7/10 for long ranges, and no more is strictly
  larger. But Hoare's partition can put every tie on the kept side, which then
  holds up to about 0.85: its scans pass only strictly smaller or larger
  elements, and each swap adds one element to both sides. So every fallback
  round also gathers the elements equivalent to the pivot beside it, and keeps
  only what is strictly smaller or larger, in one three-way pass that compares
  each element with the first of the block of ties. Doing this only
  in a round that kept more than ¾ would save comparisons in a rare round, but
  then no test input reached the pass with a valid comparator, not even
  McIlroy's adversary. `core/slice/select_test.loke` forces the fallback from
  the first round on duplicate-heavy inputs.
- **`n` is an index, and selection returns nothing.** An `n` out of range is a
  miscomputed index, as `values[n]` would be, so it panics rather than clamping; an
  empty slice has no element to select. The two sides around `n` would be two
  mutable views at once, which only the compiler-known `split_at_mut` can return, so
  the caller asks for them.
- **`partition` calls its predicate exactly once per element.** A predicate may be
  expensive, such as a centroid computed from a mesh, or keep state, such as a
  count. Testing each element once costs nothing a two-ended scan needed, and the
  promise lets a caller reason about both.
- **Neither partitioning nor selection is stable.** A stable partition needs an
  allocation or O(n log n) work by rotation, and a stable selection is a sort. As
  with sorting and queues, a caller who needs a deterministic tie break puts it in
  the comparator.

- **A priority queue stores its comparator in its type.** A heap's order means
  something only under one comparator, so tying the two together rules out pushing
  with one and popping with another. It also calls the comparator directly, makes a
  stateless one zero-sized, and lets the borrow checker keep what the comparator
  reads stable: changing a key while it is queued would silently corrupt a heap, and
  is a compile error here for as long as the queue is live. A comparator passed to
  each call, as C++'s heap algorithms and Go's `container/heap` take, gives up all
  three, and the `core:slice` algorithms offer exactly that for a caller who wants
  it. Ordering only through `Ordered(T)`, as Rust's `BinaryHeap` with `Reverse`, is
  tidy until the order depends on state such as a cost table, and then every ordering
  needs a wrapper type; `Min_Queue` gives the same convenience for the simple case.
  Stored procedure pointers only, as Odin has, make each comparison an indirect call
  and put captured state outside the borrow checker; a `dyn proc` comparator offers
  that where type erasure is what is wanted.
- **A queue drains smallest first, where C++ and Rust default to largest first.**
  Loke's own sort is the precedent, and one comparator then means one direction
  across `sort_by`, the heap algorithms, and the queue.
- **Equal elements are unordered, and the tie breaker is the caller's.** A stable
  queue would spend a sequence number on every element for every caller, and most
  have none to break. Anonymous records compare lexicographically, so a caller who
  wants arrival order writes one more field and no comparator logic.
- **A priority queue sifts by swapping.** A hole-based sift takes the element out,
  shifts its ancestors or children, and writes it back, so a panic from the comparator
  would need a guard to refill the hole. A measurement on 2026-11-05, on a queue of
  random keys filled and then drained, at `-opt=speed`, best of three, found it not
  worth that: swap against hole was 297 ms and 295 ms at 8 bytes (2M elements), 317 and
  299 at 64 bytes (1M), 176 and 156 at 256 bytes (300k), and 244 and 176 at 1024
  bytes (100k). An element large enough to gain is better queued by index or
  pointer. `bench/containers.loke` keeps the shape of these costs in view.
- **A pop sinks to a leaf and climbs back.** `pop_heap` puts the last element
  first, and an element from the bottom nearly always returns there. Stopping on
  the way down costs two comparisons a level, one to choose a child and one to
  test the element against it. Following the preferred child to a leaf costs
  one, and the climb back, which is `push_heap`'s, usually ends within a level
  or two. libstdc++, libc++, and Rust's `BinaryHeap` pop the same way. Measured
  on 2026-11-27 at `-opt=speed`, draining a heap of a million random keys, the
  median of five drains in each of three runs: 34.9 million comparisons became
  18.6 million; `string` keys took 906 to 945 ms before and 674 to 701 ms after,
  and 1053 to 1091 against 835 to 879 where the keys share a 30-byte prefix;
  `int` keys 104 to 111 ms against 107 to 112; and a 64-byte record with a `u64`
  key 301 to 333 against 327 to 345. `bench/containers.loke` ran in 683 ms
  before and 669 ms after. A comparator's cost is the caller's and unbounded,
  and a swap's is the element's size, so the comparisons are the ones to save.
  An earlier prototype had measured `int` keys at 226 ms against 287, which did
  not reproduce. `sift_heap_top` still stops on the way down: a first element
  that was changed may belong anywhere.
- **Linked heaps are left out, and duplicates beat decrease-key by default.** Pairing
  and Fibonacci heaps win on paper for decrease-key, and in practice lose to an array
  heap on cache behaviour. Published measurements of Dijkstra's algorithm (Chen et
  al., "Priority Queues and Dijkstra's Algorithm", 2007) find a plain heap with
  duplicate entries competitive with decrease-key as well, and it needs no position
  table, so pushing again and skipping stale entries is the recipe a general queue
  supports.
- **A deque is a ring in the capacity of a length-zero dynamic array.** The array's
  cleanup then releases the allocation and touches no element, and hooks own the
  elements. A `[^]T` field would need no such trick and would lose the provenance a
  stored borrow and an allocator reset depend on. The alternatives each lose something
  a general queue needs. A dynamic array with a head cursor is as fast for plain data,
  but its dead prefix is inside the array's length, so its drop and copy would visit
  elements already taken; every slot would need an `Option(T)` or a flag, it never
  reuses the front without a compaction, which is a latency spike, and `prepend` has
  no place to go. A flag per slot, as `thread.Ring` has, doubles a deque of `int`,
  which a small fixed ring can afford and a general queue cannot. Two stacks need no
  unchecked code, but a single `pop_front` may then reverse half the other stack, so
  it becomes O(n) and may allocate. A list of blocks, as C++'s `std::deque`, keeps
  elements from moving when it grows, and in Loke the borrow checker already forbids
  holding a pointer across a growth, so the indirection buys nothing.
- **A deque's unchecked access stays in two helpers, and is lent through a plain
  procedure type.** A pointer or element rebuilt from raw storage has unknown
  provenance, and a first prototype that returned one compiled a use after `pop_front`
  without complaint. A plain procedure type's result
  [derives from every borrowed argument](design.md#procedure-result-contracts), which
  is the technique `Monitor_Guard.read` also uses. It was measured at about 1 ns per
  `at`, optimized away. Growth fills the new ring through such a view and only then
  installs it, so a failed allocation has changed nothing. `make_contiguous` slides the
  back run from its last element down, because that run may overlap its destination.
- **A deque's cleanup survives a panicking drop with a deferred drain.** Its backing
  array's length is always zero, so generated cleanup cannot find live elements, and a
  drop hook that panics is not invoked a second time. Updating `count` first prevents a
  double drop but does not release the rest, so `clear`, which the drop hook calls,
  defers a second drain that finishes the job under `unwind`.
- **`Deque` names extend a dynamic array's rather than introducing `push_back`.** Code
  written against `Growable_Sequence` accepts either, and a profile's advice to replace
  `remove(0)` then changes one type and one call. The queue is not a `Sequence`, because
  an index into a heap means nothing a caller could use, and has no `==`, because two
  equal queues can have different layouts.
- **A `Set` is a map with nothing in it, and changes in place.** A map whose values
  take no space already has the storage, the seeds, the clone and drop, and the
  failure behavior a set needs, so the set adds names. It has the verbs of the index
  sets and not their `|` and `&`: an operator would allocate from an allocator the
  expression does not name, and a union written as a clone and `insert_all` shows both.
  `insert` answers whether the value was absent, which is the question a search asks
  of its visited set, in one probe. `retain` removes as it walks, which a program
  cannot write over a map without collecting the keys first: a removal leaves its slot
  in place. The type asks for no `Hashable(T)`, since that bound is an expression
  requirement and does not see the private `hash` of a type in `package main`, while a
  map's key policy does.
- **An `Ordered_Map` is a B-tree in one dynamic array.** Its nodes hold up to eleven
  entries and name each other by index, so the array's clone, drop, allocator, and
  growth are the map's, and the tree needs no unchecked code. A node that a removal
  frees gives its place to the last one, so there is no list of unused nodes, and
  `shrink` is the array's. A node knows its parent, which costs a write to each child
  that moves and lets an iterator be two positions rather than two paths. Within a node
  the keys are scanned and not bisected: among 1000 `int`s a lookup took 38 ns rather
  than 64 (`-opt=speed`, 2026-12-26), as long as bisecting one sorted array.
- **The nearest entries are named by what they are next to.** `at_or_after`, `after`,
  `at_or_before`, and `before` say which of the four a call wants, where `ceiling`,
  `higher`, `floor`, and `lower`, or a lower and an upper bound, have to be learned.
- **`m[key] = v` does not add an entry to an ordered map.** An index a program declares
  gives a place that exists, and only the built-in map's form creates one
  ([Indexing and slicing](design.md#indexing-and-slicing)). `insert` adds, and `m[key]`
  can then be read, written, and changed in place.
- **A `Slot_Map` keeps its values side by side, and its slots apart.** With the values in
  the slots, finding one would take one step instead of two, and iterating would pass
  over the holes that removals leave, for the rest of the map's life. A table of entities
  is walked every frame. The values are then an ordinary dynamic array, so its hooks and
  a slice of it are free, and no unchecked code is needed. A slot records which slot each
  position belongs to as well, so the vacant ones are simply those past the values: there
  is no free list whose end needs a mark, and one array fewer to grow.
- **A stale handle never names a later value, whatever the count.** A slot counts its
  values in 32 bits, which a program that spawns and removes a million a second in one
  slot uses up within an hour. Wrapping would let an old handle match again, silently. The
  slot is given up instead, at a cost of twelve bytes. For the same reason `shrink` and
  `clear` keep the slots.
- **A `Handle(T)` carries the type it finds and not the map.** The type costs nothing and
  refuses a handle to another table. Telling two maps of one type apart would take a
  number for each map, in every handle, and a copy of a map answers to the handles of the
  original, which is what a snapshot wants.
- **None of these is a language built-in.** Nothing here needs the compiler, and the
  [package rule](standard-library.md#small-packages-and-explicit-imports) keeps what
  needs no compiler out of `base:`.

### A flat view is a library procedure

[`slice.flatten`](standard-library.md#flat-views-of-nested-arrays) answers a
need that built-in slicing cannot: `[4][4]f32` slices to its rows, and
`core:math/dense` copied a fixed matrix to view its 16 elements. It is a
`core:slice` procedure, not a contributed member like
[`split_at_mut`](#splitting-a-mutable-slice-is-compiler-known) and not new
slicing syntax, because a library can write it. `split_at_mut` returns two
views of one sequence, which no procedure result can lend together. A flat
view is one view of its argument, which a result lends as any reslice does.

The procedure takes the slice of rows, not the array, so one signature serves
a fixed array, which converts, a part of one, and a `[dynamic][N]T`, and a
deeper nest is two calls. The body builds the view through a C pointer, whose
lifetime is unchecked. It is reached through a procedure value so that the
call is one the checker does not follow: the result then borrows the argument
under the signature's own contract
([Procedure result contracts](design.md#procedure-result-contracts)), as
`container.Deque` lends its slots.

## Compiler design choices

### Compiler-supplied names are declared in source

Some names in the bundled packages cannot be ordinary Loke: `mem.Arena` is a
type the region checker recognizes, `mem.Allocator` must be the predeclared
`Allocator` and not a second nominal type, and `unsafe.transmute` takes a type
and a value of any shape. The compiler supplies them (`src/stdlib.odin`), and
before [`@(intrinsic)`](design.md#intrinsic) their signatures lived in
comments nothing checked, while `-doc` and the interface file left them out.

Declaring each one in its package's source, as Rust declares its intrinsics,
writes the signature once, where readers already look, and puts its doc comment
on a declaration like any other. The compiler checks what it can: that the name
is one it supplies, that a procedure's parameter types, modes, names, and
defaults and its result are its own, and that an enum's members and a
descriptor's fields match. Requiring a declaration for every public name keeps
a new contribution from going undocumented.

A generated description was the alternative: the compiler could render its own
symbols into `-doc` and `api.loki`. That keeps no doc comment beside the
package's other declarations, and an operation the compiler types itself would
still need a signature kept as text in the compiler. Declaring the name in
source has the same limit for those operations, `raw_data`'s five operand forms
among them: their written signature is for readers, checked only for its name,
and the specification defines their typing. Such an operation is still
documented where its package is, which a generated table would not do.

Checking more of such a signature was declined. A signature form that could
state `raw_data`'s operand forms, or that `transmute`'s two types have one
size, would be overloading inside one declaration or a language of constraints,
added for declarations that only the compiler's own packages may write. A rule
for which written forms an operation's typing must accept would be a second
statement of that typing, to keep in step with the one in
[design.md](design.md) that the tests are written against. What can go stale is
the list of forms in the doc comment, which is checked as any documented use
is, by an [example that is a test](future-plans.md#steps).

The declaration adds no symbol. It never reaches the selected view the checker
walks, so no other pass treats a `---` body as a foreign procedure or a missing
definition, and the name keeps the one identity the compiler gave it.

### A build does not write interface files

`lokec <dir> -api` writes `api.loki`, and nothing else does
([Interface files](compiler-guide.md#interface-files)). A build or a check
writes its output and no source directory: a checkout that was only compiled
would otherwise show changes, two builds of one package would race on the
file, and a dependency's interface would be rewritten by the project importing
it. A project that wants the files current runs `-api-check` in its build, as
the test suite does for the bundled packages, and the failure names the stale
ones.

### An import path is spelled one way

`/` separates the elements of an import path, and a `\` in one is an error
([Import statement](design.md#import-statement)). Windows reads both as
separators and Linux reads `\` as part of a name, so `import "sub\\dep";`
would name `sub/dep` on one host and a directory called `sub\dep` on the other,
and the default import name, the path's last element, would differ with it.
Rejecting the second spelling keeps a program that compiles on one host
compiling on the other.

### Relative imports through a junction

Suppose `alias/types` is a Windows junction to `real/types`. The same source
file imports `"../peer"` in both places. From `alias/types` it finds
`alias/peer`, and from `real/types` it finds `real/peer`. Those can be
different packages. If the compiler cached the first copy by file ID,
import order would decide which `peer` both use. Resolving every junction
to its target first would silently redirect `alias/types` to `real/peer`.

Keep the two directories distinct, including their types and state. To
share one instance, point both [collections](compiler-guide.md#import-collections)
at the same directory or use two [import names](design.md#import-statement).
An 8.3 short name for a directory preserves its parent, so the same argument
does not apply to short names, and each is read as the name it stands for.

### Projects name dependencies, not versions

In `import "json:parse";`, the [project](compiler-guide.md#projects) supplies
the location of `json`. A project can move or vendor a direct dependency by
changing its manifest, leaving the source alone. A version in the import
path would make an upgrade edit every importing file.

Today's local manifests give a prefix one meaning throughout a build.
That makes a single `-collection` override enough to patch every use and
lets a program import a transitive dependency directly. It also makes two
unrelated libraries that both require `json` from different directories
conflict (L0399). An import alias binds a name only after lookup, and an
override redirects both libraries. Neither can keep both choices.

Conversely, two prefixes can point at two checkouts of the same dependency.
The global prefix rule alone cannot select one version or preserve shared
types. [Package and import versioning](open-questions.md#package-and-import-versioning)
considers how to identify a dependency across manifests.
Why each file still names its package is under
[Every file names its package](#every-file-names-its-package).

### An implied package is bound from syntax

A `parallel` block and a `sort` or `reverse_sort` member make their file
depend on `core:thread` or `core:slice` without an import, as a formatted panic
does on [`core:strconv/decimal`](compiler-architecture.md#printing-a-float), and
discovery [binds that edge](compiler-architecture.md#lowering-parallel-blocks) from
the parser's record of the keyword or the name, before any name is
resolved. So it is bound for a `sort` member that turns out to be the
program's own. A package that is missing or empty is no error then, since only
a use that needs it reports `L0329`. One that is there is loaded as an import
would load it, with two consequences. A syntax error in it is reported to a
program that never sorts a slice. And a package that `core:slice` or
`core:thread` imports, as `core:mem`, `core:unsafe`, and `core:sync` are,
closes an import cycle by selecting a member named `sort`, whatever the member
is.

Binding the edge once checking has resolved the member was proposed by the
source review of `packages.odin` (2026-12-03) and declined. Packages are
checked in dependency order, each after all it imports, and the incremental
cache takes its checkpoints along that order. An edge found while a body is
checked would load, order, and check a package in the middle of another's, for
those two cases. The first report is true of the collection, and the first
program to sort a slice would get it. The second restricts the few library
packages below `core:slice` and `core:thread`, which can name the member
something else; the cycle is reported at the member or keyword that asked for
the edge, as "`mem` may call `slice` here", where it had no location.

### A CPU level changes instructions, not results

The instructions a build may use, the numerical contract of its math, and its
optimization effort are three separate choices: `-cpu`, the package a program
imports, and `-opt`. A faster level must not relax a result, so a level with
FMA accelerates an explicit `math.fma` and never turns `a*b + c` into one. The
levels are the standard cumulative x86-64 ones, as GCC and Clang define them,
rather than a hand-picked approximation such as "v3 means AVX2", and baseline
stays the default. Moving it to v2 would gain little, since SSE4.2 and POPCNT
speed few programs, and would make every program refuse to start on an older
processor whose author never asked for that; a program that wants v2 says so
with `-cpu`. `x86-64-v4` [waits](future-plans.md#x86-64-v4) for AVX-512
hardware to test on. There is no `native`: it names one machine's feature set,
not a level, so the program is valid only where it was built, its startup
check would test a set no other build shares, and no test run anywhere else
covers what it compiles to. A program for the build machine names the level
that machine has. There is no public
`-target` while Windows x64 is the only target, since an option accepting one
value would fix triple spelling before a second target forces it
([More platforms](future-plans.md#more-platforms)).

IR flags are not the only control on fusion: Clang's `-ffp-contract` also sets
the backend's mode for `.ll` input, and the runtime's C sources would get
Clang's default, which fuses within an expression. Harmless at baseline, which
has no FMA, that stops being so at `x86-64-v3`, so every Clang command passes
`-ffp-contract=off` rather than relying on a default.

A build above baseline must check the processor before any code of its level
runs. `wmain` carries an explicit baseline `"target-features"` list and calls
the check first, which is compiled as baseline code under a
`target("arch=x86-64")` pragma; a `"target-cpu"` attribute alone was not
enough, since the command line's features still applied and a v3 callee was
inlined into it. An object build enforces its level with a baseline static
constructor that runs the same check before the host's `main`, rather than
metadata every host would have to read; a host that chooses between builds
can still ask `loke_rt_v1_cpu_supports` first.

### The processor check asks compiler-rt

A build above baseline checks the processor at startup
([CPU levels](compiler-guide.md#cpu-levels)), and `runtime/cpu.c` asks
Clang's `__builtin_cpu_supports("x86-64-v2")` or `("x86-64-v3")` after
`__builtin_cpu_init()` rather than reading CPUID and XGETBV itself. Every link
already takes compiler-rt, which supplies the detection, built for every x64
processor, and keeps it current with Clang; the hand-written version was CPUID
and XGETBV assembly with two compilers' spellings and a mask for each level's
feature bits, all of it to review again for each new level.

The level names arrived in Clang 18 (`27da15381cbe`, "[X86]
`__builtin_cpu_supports`: support x86-64{,-v2,-v3,-v4}", August 2023); Clang
17's compiler-rt has no level bits, and its Clang rejects the strings. So
Clang 18 is the stated minimum ([readme.md](../readme.md#getting-started)). The
alternative, keeping the manual version as a fallback for older Clang, would
keep all of it for toolchains nothing tests, and a toolchain older than the
minimum fails while compiling the runtime instead of misjudging a processor.

The detection is libgcc's definition of the levels. Its `x86-64-v3` needs
AVX2, which it counts only when CPUID reports OSXSAVE and AVX and XCR0 shows
that the operating system saves the SSE and AVX registers, the check the
manual version made. Its `x86-64-v2` tests SSE4.2, POPCNT, CMPXCHG16B, and
LAHF/SAHF but not SSE3, SSSE3, and SSE4.1, which every processor with SSE4.2
has; only a hypervisor hiding those three could tell the two apart.

A test cannot choose the processor it runs on, so
`tests/obj/cpu_missing_host.c` defines compiler-rt's detection symbols itself,
which keeps the linker from taking the library's, and reports no level; the
runtime's real check then reports a missing `x86-64-v2` on any machine.

### Executables link the static C runtime

The static runtime is clang's default for the MSVC target, and it gives a
program that runs from its own directory on any Windows 10 or later machine,
with no Visual C++ redistributable to install: what a game or command-line
tool handed to someone else needs. The dynamic runtime saves a few hundred
kilobytes per executable, and lets a static library built only with `/MD` link
cleanly. A [C runtime](compiler-guide.md#c-runtime) option would serve that
case, but it doubles the runtime cache and the configurations to test, and
for now each common library ships a build that matches.

The mismatch gets a check because nothing else reports it. Linking an object
built with `/MD` into a `/MT` program succeeds under link.exe and lld-link
alike, and the program quietly gains `VCRUNTIME140.dll` and a second heap.
`L0755` is a warning, not an error: a library whose runtime use stays inside
it, never handing memory or a `FILE *` across, still works, and an error would
leave no way to link one that has no `/MT` build. The runtime is read from each
object's `/DEFAULTLIB` directives, which is what the linker itself acts on,
rather than from the executable's imports after the link, so the warning
can point at the import responsible. The price is a static library's unused
objects: only the link decides which of them it takes, so a library's warning
says the second runtime comes if the linker takes those objects, rather than
running the link to find out.

### Container fast paths stay in the C runtime

Rust and Go specialize `append` and a map lookup for the element and key
type; Loke's were calls into `runtime/container.c` through a table of function
pointers, with the key's `hash` and `==` called indirectly on every probe. The
2026-10-31 compiler review proposed emitting the fast paths as LLVM IR per element type, the way a generic
procedure is instantiated.

That would put a second probe sequence in the emitter, to agree for ever with
the one the runtime's growth and rehash use; a disagreement corrupts a map
silently. The runtime boundary was drawn to avoid exactly that: textual LLVM
does not duplicate the hash table. And the emitted copy is unnecessary. The
operation table is a constant of the module, and an optimized build already
links the runtime as bitcode, so a runtime function inlined into a program has
a constant element size and direct calls to the thunks. What stopped it was
size: `dyn_append` carried growth and rollback, and the probe is a loop with
two calls, over the inliner's threshold.

So the runtime splits each hot operation into a small inlined path and an
out-of-line remainder ([Container fast paths](compiler-architecture.md#container-fast-paths)).
Measured on 2026-11-15 at `-opt=speed`, medians of nine interleaved runs: 40
million appends of an `int` 17% faster, 20 million `map[int]int` lookups and
updates 19%, the same over `map[string]int` 5%, and `bench/collections.loke` 9%
(15% in `perf.ps1`, whose other benchmarks drifted up to 5% the same way).
Executables grew by at most 3 KB, 1%.

The probe is `always_inline` because the cost model declines it; the append
path is small enough to be taken without the attribute and carries it only so
that a later LLVM does not decide otherwise. The price is the probe loop at
each `in`, `m[k]`, and `find` in the program. If that grows a program with many
such sites, the emitter can route them through one function per map type and
let the cost model choose again; nothing measured asks for it yet.

Emitted IR would also reach the builds bitcode does not: `-opt=none`, which
inlines nothing anyway, and an optimized build with `-runtime=<dir>` or without
`lld-link`, which keeps the calls it had.

### A panic trace reads DWARF itself on Linux

A `-g` program's panic prints the Loke call stack on both targets
([Common options](compiler-guide.md#common-options)). On Windows,
DbgHelp ships with the system and reads the PDB. Linux has no system
symbolizer: glibc's `backtrace_symbols` names only exported symbols, and a
Loke procedure is not one, so [trace.c](../runtime/trace.c) reads the DWARF
the executable carries: the units, the procedures and inlined calls that
cover an address, and the line table. That takes under 900 lines of C for
the DWARF 4 and 5 LLVM writes for x86-64.

A vendored libbacktrace was the alternative. Its ELF and DWARF readers alone
are over ten thousand lines, with a configure step to generate its header,
and most of that serves what a Loke build never produces: compressed debug
sections, separate debug files found by build ID or debug link, and
MiniDebugInfo. On a stripped executable the two print the same: stripping
removes the DWARF and the symbol table, and a position-independent
executable exports no Loke procedure, so neither names a frame, and the
report line stands alone, as without `-g`.

The frames come from glibc's `backtrace`, which walks the `.eh_frame` tables
every Loke function has. Its first call loads the unwinder, which allocates,
so a `-g` program makes that call at startup rather than when a panic may be
out of memory.

### Keeping the debug type of `f16`

Keep the 16-bit floating-point type in the [debug information](../src/emit_llvm_debug.odin).
On Windows x64, CDB 10.0.29617.1000 reported missing type information for
`half: f16 = 1.5` and showed `full: f32 = 1.5` correctly. Clang 22.1.8
compiling the same pair in C as `_Float16` and `float` gave the same
result. In both PDBs, `llvm-pdbutil dump -symbols` showed
`0x0046 (__half)` and `0x0040 (float)`. Describing the first as an
integer would lose its meaning for readers that understand the type.

### lldb's formatters are one script for every build

On Windows the linker puts a `-g` build's natvis rules in its PDB, so a
debugger finds them with the program, and the compiler writes them per program
because natvis matches a map or a `dyn` by its exact type name. lldb's Python
formatters match by pattern and run code, so they need nothing per program:
the names `-g` already gives (`map$<n>` with its `$key` and `$value`
typedefs, `dyn$<n>` with the `witness$<k>` globals and their `$type`
typedefs, a union's `$payload` and `$variant`) tell
[loke.py](../editors/lldb/loke.py) everything it reads. One file, which the
release ships beside the compiler, serves every build, and is loaded once in
`~/.lldbinit` or an editor's launch configuration rather than found in each
executable. A union's variants became an enumeration, the tag's type, for the
same reason: a debugger names the active variant, and a niche union, which
has no tag, still lists them.

### Maps stop at three quarters full

A map probes linearly, and a lookup that misses visits about
½(1 + 1/(1−α)²) slots at load α: about 32 at seven eighths, the limit until
2026-11-27, and about 8 at three quarters. A table's load runs from half its
limit just after a growth up to the limit, so a program meets the worst case
whenever its map is nearly due to grow. Measured at `-opt=speed`, the fastest
of 20 rounds, a miss in a `map[int]int` of 57,000 entries in 65,536 slots took
29 ns and one of 917,000 in 2^20 slots 64 ns; at three quarters the same maps
have twice the slots and miss in 12 and 18 ns, and a hit takes 8 and 18 ns
rather than 14 and 25. A `map[string]int` of 57,000 keys missed in 77 ns and
hit in 65; it now misses in 37 and hits in 42. `bench/collections.loke` ran 4%
faster. The price is at the sizes that now grow once more: a map whose length
falls between three quarters and seven eighths of a power of two takes twice
the slots, so over sizes spread evenly on a log scale about one map in five is
twice as large, and building one key at a time pays the extra growth: 57,000
integers into a fresh map took 68 ns a key, from 48, and 917,000 took 92, from
76. At other sizes building was no slower.

These figures are for maps grown by insertion. A removal leaves a tombstone,
which counts toward the limit until a rebuild clears it, and a rebuild doubles
the slots whenever the live entries fill half of them. So a map that holds a
steady size while keys come and go can settle at twice the slots of one built
to that size, at a load between a quarter and three eighths: with six entries
in eight slots, removing two and inserting one rebuilds into sixteen slots,
where at seven eighths the tombstones still fit under the limit. The doubling
bounds how often such a map rebuilds, since a rebuild at the same size leaves
at least a quarter of the slots to fill before the next. Neither limit was
measured under that churn.

The other remedy proposed was a fingerprint: a few bits of the hash in each
occupied control byte, so a probe skips the key load and `==` of a slot whose
bits differ. It leaves the probe as long, so it helps where `==` is dear, as
for strings, and not where the walk is the cost, as for integers, and it takes
the control byte's spare bits, which the debugger's occupied-slot test would
have to learn. With the lower limit, a missing string key costs less than a
present one, so the fingerprint was not tried. A program whose profile shows
key equality in long probes would be its case.

### Two compiler cleanups that were not made

A cleanup of 2026-11-08 left two proposals for a decision, and both were
declined on 2026-11-21 after reading the code they would change.

- **Semantic stores on one allocator.** `init_semantic_stores` points 91
  containers of `Compiler` at the semantic arena one `make` at a time. Gathered
  into one embedded record, the walk `new_bound` makes of a record it allocates
  would set them all.
  But the fields sit with the others of their topic, generics, reflection,
  provenance summaries, each group under the comment that explains it, and in
  seven of those groups beside fields that are no container or are allocated
  elsewhere. One record would sort the declaration by allocator rather than by
  meaning, to save lines that also serve as the list of what the arena owns.
- **One walk over public declarations.** `doc.odin`'s `api_refs` and
  `private_names.odin`'s `walk` share the binding of parameters and `$` names,
  through `bind_signature` and `bind_generic_params`, and little else. The
  interface file follows every name, a parameter's default and an array's
  length included, while the exposure check reads values only in a `where`
  clause, asks what a generic application's parameters take, and tracks which
  field or member it is in. A walker parameterized over all of that would be a
  callback at nearly every case, longer than either walk.

### Compiler review proposals not taken (2026-11-27)

The compiler review of 2026-11-27, of `a07b8f4d`, found no bug with a failing
case and proposed simplifications and optimizations. These were declined that
day or the next, but for the parts of the last that were made.

- **LLVM text without `fmt`.** Under Odin's instrumentation hooks,
  `fmt.sbprintf` took 6.5–11.5% of an `-emit-ll` run, and nearly every format
  the emitter writes holds only `%s`, `%d`, and `%%`. A path that wrote those
  with `strings.write_string`, taken by every `fmt.sbprintf` into the
  emitter's builder, wrote the same IR and no faster beyond run-to-run noise:
  fastest of seven `-emit-ll` runs, twice each, `bench/dense.loke` took 369
  and 376 ms before and 377 and 376 after, `examples/corpus_runner.loke` 245
  and 246 against 244 and 251, and `bench/geometry.loke` 297 and 297 against
  294 and 307. The share was the hooks', which charge their own cost to small
  procedures called often.
- **Type facts as bits on `Type_Info`.** About eight memo maps are keyed by
  `Type_Id`, each behind a wrapper of its own. Bits would need a second set
  for "decided" and a rule for which facts survive an incremental checkpoint, so
  the saving is the lookups rather than the wrappers.
- **Reusing the chosen candidate's slot assignments.** `build_candidate` has
  mapped the runtime arguments, receiver and pack included, and
  `bind_chosen_call` maps the fixed slots again from `Arg_Info`. Binding them
  with `cand.slots` saves only that conversion: the pack binder still reads
  each operand's span, mode, and checked state, and the chosen path would need
  its own receiver-mode check, default filling, and evaluation order beside
  `bind_candidate_slots`. It belongs to a merge of the two binders, which
  would keep the receiver first, forward a sole spread, and evaluate omitted
  defaults after the pack's written operands.
- **`nounwind` functions and `cold` unwind thunks.** A panic never unwinds the
  native stack, so every Loke function could be `nounwind`, its `uwtable`
  keeping the tables the panic trace walks, and the unwind thunks, which only a
  panic calls, `cold`. Built so, the eight `bench/` programs at `-opt=speed`
  ran no faster, the fastest of five runs each, and three came out 512 to
  1536 bytes larger: no call in generated code is an `invoke`, so LLVM had
  nothing to remove.
- **A query index built only when a request needs it.** The language server
  builds the whole query snapshot after each check, though publishing
  diagnostics reads only sources and diagnostics. The index, extents and
  parents and scopes for every symbol, took 9 ms after a 66 ms incremental
  check of `bench/workspace`, 10 ms after 146 ms of
  `examples/corpus_runner.loke`, and 21 ms after 227 ms of `bench/dense.loke`
  (fastest of seven, unit-test build at `-o:speed`). But `documentSymbol`
  reads those extents and parents, and VS Code asks for it after each edit
  while its breadcrumbs, on by default, or its outline is shown, so there a
  lazy index would be built for the same edit. A client that asks for symbols
  only on a hover or a jump would see diagnostics 6 to 12% sooner. That alone
  does not pay for the cost: building on demand would give a snapshot a
  second state that a query could change, where now every query only reads
  and several threads may share it
  ([Snapshots and queries](compiler-architecture.md#snapshots-and-queries)).
- **The proposals under about 1% each**: a memo for the compile-time-only walk
  of a call's result type, a negative cache in `generic_template_for`, instance
  and witness keys built without `fmt`, no scope and symbol per `$` name when
  a generic instance is cached, an indexed store and `op=` that clone their
  operands only once a view is known to be involved, a method call that
  resolves its member list once, and overload descriptions formatted only for
  an error. `fmt` itself, at 6.5–11.5% under the same hooks, saved nothing
  measurable, so a share under 1% is below what a run shows, and the shares
  read from the code are no firmer. Some cost about what their cache would:
  `generic_template_for`'s miss is one symbol lookup and a switch on the
  declaration's kind. Any of them can come back with a profile that shows it.
- **Constants spelled into the caller's builder.** Timed with a clock rather
  than the hooks, `const_operand` took 11 ms of an `-emit-ll` run of
  `bench/dense.loke` and 8.5 ms of `bench/geometry.loke`, nearly all of it in
  a few zero values of large arrays and records (`Insphere_Storage{}` is 14,000
  `f64`) spelled one element at a time and then discarded for
  `zeroinitializer`. A test for zero before spelling took that to 0.9 and
  1.2 ms. What is left, a string per element and a table spelled again at
  each use before its text is looked up, is 900 to 1,600 calls a program
  and about 0.3% of the run, so the constant spelling keeps returning strings.
- **The borrow report finding a root's loans through `root_loans`.** For each
  `Access` and `Root_End` it scans every live slot's loans, and all of those
  checks took 0.6–0.8 ms of a run of the same three programs, about 0.2%. The
  scan also fixes which conflict is reported first, by slot, which a walk of
  the root's loans would have to keep.
- **Reusing small temporaries' stack slots.** A temporary of 128 bytes or less
  takes a slot of its own, where a large one is shared between full
  expressions. At `-O2`, LLVM promotes most of them to registers: of 2,433
  slots `bench/geometry.loke` writes, 326 remain, and of 1,790 in
  `examples/corpus_runner.loke`, 586. What remains still sizes the frame,
  since the emitter marks no lifetimes: 69 32-byte container slots in
  geometry's `run`, most of them temporaries, are much of its 3,288-byte
  frame, the largest of the program. But no frame of `geometry`, `dense`, or
  `corpus_runner` exceeds 3.9 KB, each program's frames total under 20 KB,
  and a slot costs no time. Sharing them would need lifetime markers or the
  large slots' bookkeeping for every slot. That is worth it for a recursive
  procedure whose depth its frame limits, which no program here is.
- **Iterating a block's events by reference.** A `Prov_Event` is one record of
  about 550 bytes for every kind, and ten loops of the borrow solver read
  them with `for event in block.prov`. Reading them with `for &event` changed
  the solver's time on `bench/dense.loke` and `examples/corpus_runner.loke`
  by less than its run-to-run spread, about 1 ms of 9 to 12.
- **Smaller syntax.** Counted on 2026-11-28 with an allocator wrapped around
  the syntax arena, for `-emit-ll` runs of `bench/dense.loke`,
  `bench/geometry.loke`, `examples/corpus_runner.loke`, and `bench/workspace`,
  whose peaks are 37 to 101 MB. The buffers a parsed list outgrows are 0.48 MB
  of the 41.8 MB the parser allocates for all of `core/`, `base/`, and the two
  `bench/` programs, 1.2%, and an incremental checkpoint copies that share
  too. The `Const_Value` each `Expr_Base` embeds is 112 bytes, 2.5 to 6.0 MB a
  program, about a quarter of its syntax and 6% of its peak. Moving it out of
  the node would change its 190 uses to save that, which no program needs yet.
  The integer constants the semantic arena holds were the cheap part: each took
  core:math/big's default of 32 digits, 0.9 to 4.4 MB a program, and now starts
  at the 3 it allows (`bi_new`).
- **A body's construction kept across the passes.** The review counted four
  or five builds of a body's flow graph: for lifecycle, global effects, result
  summaries, thread summaries, and diagnosis. Keeping one construction for
  them is what [Provenance replay and precise
  publication](#provenance-replay-and-precise-publication) already declines:
  each pass's walk reads something the one before it had not settled. What the
  global-effects pass could drop was everything after its walk, since it reads
  only lists the walk fills, and it now stops there. Timed with a clock in a
  build at `-o:speed`, five `-emit-ll` runs each, the pass went from 37 to 33
  ms for the 1074 bodies of `bench/dense.loke`, 38 to 34 for
  `bench/geometry.loke`, 24.5 to 20 for `examples/corpus_runner.loke`, and
  18.7 to 15.3 for `bench/workspace`, 1 to 2% of each run, and every program's
  IR is the same. A lighter walk for that pass would be a second walk to keep
  in step with the first.

  The thread-fact pass built every body's graph, 44 ms of a 370 ms run of
  `bench/dense.loke`, though a `parallel` block's checks read the summaries of
  few. Since 2026-11-29 it builds [only
  those](compiler-architecture.md#ownership-lifecycle-and-provenance), which
  the write effects list before any is built: 58 of the 1074 bodies of
  `bench/dense.loke` and 82 of the 644 of `examples/corpus_runner.loke`.
  Fastest of seven `-emit-ll` runs, twice each, in a build at `-o:speed`,
  `dense` went from 385 and 383 ms to 328 and 323 and `corpus_runner` from 277
  and 287 to 246 and 245, with the same IR; `bench/geometry.loke`, which has
  no `parallel` statement in it or in a package it imports, took 304 and 313
  before and 308 and 294 after. A body left out wrongly would be a data race
  accepted, so reading the summary of one stops the compiler, and a compiler
  built with `-define:LOKE_RECHECK_PROVENANCE=true` compares the chosen
  bodies' summaries with those of every body built: over the test, example,
  tutorial, bench, and package inputs, 1690 of them, it found no difference,
  and the diagnostics and IR are those of the parent commit's compiler.

### Borrow solver changes not made (2026-11-28)

The compiler source audit of 2026-11-18 listed changes to the root and region
solver that it could not justify without a workload. The solve was then
timed with a clock in a build at `-o:speed`, three runs of `-emit-ll` each: it
takes 17 ms of a 430 ms run of `bench/dense.loke`, 17 of 340 for
`examples/corpus_runner.loke`, 9 of 370 for `bench/geometry.loke`, and 8 of 220
for `bench/workspace`: 2 to 5%. Its forward pass, `solve_reaching`, is 9 to 11
ms of that on `dense` and `corpus_runner`, and 3 on the others; preparing the
state, the links, loan liveness, and the report are each 0.4 to 2.8 ms.

The one hypothesis aimed at the forward pass, marking a reaching row as
written only when a join adds a bit to it, so the row is not hashed again,
changed nothing beyond the spread. Collecting an event's released loans once
for `mark_released` and `ended` was made with the 2026-11-27 review
(`event_loans`). The rest each touch a fraction of a phase that is at most
2.8 ms: skipping the loaded-below rows of a body with no cursor anchor,
caching `at_once_reaches` per source, a visited row in `with_held_content`,
one backing allocation per block table, enumerating set bits in
`merge_escape_event`, and per-body scratch in `stored_global_borrows`. None is
made. A profile of a program whose solve is a larger share can bring one
back.

Long generated bodies did so on 2026-12-28. With many calls on one local, most of
the time went to marking released loans in every slot, which nothing read any
more, so it is gone with `event_loans`. Block tables that know which pages changed
replaced the ones that compared all of them, and blocks are visited along the flow.
An index of the slots that hold each loan was built for the marking and went with
it: conflicts ask the live slots. Moving the region and publication fields of
`Prov_Event` behind a pointer was not tried, as a profile put what it could save
at about 1% of the time, though it would save memory.

### Compiler source audit proposals not taken (2026-11-28)

The per-file source reviews of 2026-11-19 left performance hypotheses to
measure first. Timed with a clock in a build at `-o:speed`, in `-emit-ll` runs of
`bench/dense.loke`, `bench/geometry.loke`, `examples/corpus_runner.loke`, and
`bench/workspace`, which take 130 to 340 ms, none is worth its change:

- **Batching later-read queries per block** (`settle_last_uses` in `cfg.odin`).
  Every required result and possible last use takes its block's exit row and
  walks the rest of the block again, which a straight-line block with one per
  statement makes quadratic. All of it takes 0.01 to 0.03 ms a program.
- **Ranges per binding for callback arguments** (`passed_values`). Only a
  callback whose summary reads or writes a `thread_local` asks, and it was not
  called once in these programs.
- **Stopping carrier-shape walks once a shape overflows.** A shape is built once
  per type, and building them all takes 0.12 to 0.17 ms a program.
- **A worklist for the private declarations an interface file shows**
  (`api_package` in `doc.odin`). Every package of `core/` and `base/` settles in
  at most two passes over its items, the second finding nothing new, so a
  worklist would save one walk.
- **Provenance statistics behind an option.** Each flow graph build reads the
  clock about six times for the [profiling
  probe](compiler-architecture.md#normalized-provenance-input), some 32,000 reads
  in a run of `dense.loke`, under 1 ms.
- **Grouping the disposable state a checkpoint drops.** `restore_checkpoint`
  keeps the live semantic arena, zeroes the emission arena, and recreates the
  analysis arenas through `destroy_analysis_arenas` and
  `init_analysis_arenas`, where a new scratch arena is added. One field holding
  them would change the 40 uses of those five fields to save two statements.

The audit's last point, a constant range of an array reached through a pointer,
was a precision change rather than a cost, and is made: such a slice borrows
its range ([Places and overlap](design.md#places-and-overlap)). A reslice of a
view still borrows the whole view, and
[stays so](#a-views-constant-elements-are-places-only-where-its-start-is-known).

### Source review costs measured and not taken (2026-12-05)

The per-file source reviews of 2026-12-03 left cost hypotheses to measure
first. Each was timed on a generated program made to
show it, the fastest of three to five `-emit-ll` runs of a compiler built at
`-o:speed`, against the same program without the shape. None of those listed
is worth its change:

- **Queue rescans of `impl` blocks** (`declare_impl_blocks_on`). A block on a
  named type, on a generic application, or on an alias of one is declared
  without resolving its subject and is never queued, so the queue holds only
  blocks on structural subjects. 2,000 blocks on `[]Box((at: S, weight: int))`
  before the 2,000 on the anonymous records their bounds ask about take 0.45 s;
  the same package over named records, which queues nothing, takes 0.42 s.
- **The duplicate scan for conversion hooks** (`report_duplicate_hook`). One
  record with 2,000 conversion hooks, each from its own source type, takes
  0.15 s, and with 2,000 ordinary procedures in their place 0.12 s; at 8,000
  it is 0.62 s against 0.39 s.
- **Alias declaration checks** (`report_unbindable_alias_names`,
  `settle_alias_parameter_kinds`). An alias of 1,600 `$` names is checked in
  under 0.1 s, as one of 100 is.
- **A signature's `$` names per contextual argument**
  (`names_poly_parameter_in`). 2,000 calls of a procedure with 24 `$`
  parameters and a contextual enum argument take 0.37 s, and 0.32 s when the
  parameters are `int`, which also saves the instance.
- **Indexing unchanged sources in the discovery probe** (`compare_sources`).
  Counting and collecting the line starts of every file of `core` and `base`,
  1.3 MB and 34,000 lines, takes 0.95 ms, and validating their UTF-8 0.45 ms. A
  session loads a fraction of them, and reads each from disk first.
- **Offset rows stranded by failed layout probes** (`compute_layout`). A row
  is left behind only when a layout reports an error, eight bytes a field,
  in a program that will not finish compiling; a language-server edit rewinds
  the arena that holds it.
- **`operator_token` through the lexer's first-byte buckets.** Its four
  callers are an operator overload's shadow check, a `distinct` type's
  delegation, and the emission and evaluation of a delegated operator, none
  in a loop over source. The buckets would add a guard for an empty or
  non-ASCII spelling to save a scan of the table there. The lexer's own
  lookup did lose its ASCII guard, which `next_token` makes redundant.
- **One scoped probe for rewritten source.** `-fmt` and `-migrate` keep the
  rewritten copy and its line index for each changed file until the command
  ends, at most the size of the directory's sources again. The language
  server formats in a scratch compiler it frees with each request. A probe
  that released its source would need a rule for the diagnostics that point
  into it.
- **The delimiter scan of a `parallel` block** (`parse_parallel`). The block
  is scanned to its closing brace before it is parsed, to report
  `parallel{...}.run()` as the composite literal it was meant to be, so a
  nested block is scanned once for each block around it. 200,000 statements
  inside 60 nested blocks parse in 0.34 s, and in 0.24 s inside 60 plain
  blocks: each enclosing `parallel` adds 0.7% to the parse of what it holds.
  Reading the token after the parsed block instead would report a literal's
  elements as statements first, or parse the body twice.
- **Overlay scans in package discovery** (`package_sources`,
  `is_source_directory`). Listing a package compares its directory with that
  of every open document, after reading the directory from disk. With 200
  documents open the comparisons take 2 µs a package and with 2,000 they take
  38 µs, against 400 µs for the read of a directory of six files. Inferring an
  unsaved directory scans the documents only after a failed `os.is_dir`, 48 µs,
  and stops at the first one below the path. Timed in a loop of its own, at
  `-o:speed`.
- **One post-order for cycle validation and dependency ordering**. Each was one
  walk of the import graph, a few edges a package. They are one walk now
  (`package_order`), which is shorter, not faster.

Two costs the measurements did find. The first was a hypothesis. A file's
uses of `core:slice` and `core:thread` are recorded by offset, and discovery
asked of each selected item whether any offset lay in it, by scanning them all:
a product, when the uses are in a `when` branch no item selects. 20,000
procedures beside 20,000 `sort` calls in an unselected branch took 0.83 s,
and 0.26 s without the calls. The offsets are now sorted and searched, and the
same file takes 0.26 s.

The other was no hypothesis. Every instance of a generic type is matched
against every `impl` block registered on that type. A block written on the
type, `impl Pair($T, E)`, costs about 0.5 µs an instance, and one written
through a parametric alias, `impl Failing($T)` for `Failing :: Pair($T, E)`,
about 5.6 µs: 1.2 for reading the alias heads, in a
copy of the subject and of each body, 2.0 for the pattern match, and 2.4 for
looking up the instance the subject denotes, which is what decides. So 20
alias blocks over 2,000 instances of one type add 0.2 s to a front end of
0.3 s, and five add 0.06 s. The copy the review proposed to defer is part of
the first figure, a fifth of the whole at most. A filter on the subject's
concrete arguments, ahead of all three steps, would remove most of it; it is
not made while no program has that many blocks on one type.

### Source review follow-ups not taken (2026-12-05)

The same reviews proposed these changes of structure, which are declined:

- **One recognizer for an operator's spelling** (`starts_operator`,
  `parse_operator_symbol`). The lookahead takes `=` after `[:]` as well as
  after `[]`, and the consuming parser only after `[]`. The lookahead decides
  one thing, that `operator(` opens an operator declaration and not a call,
  and it is the looser on purpose: `operator([:]=)` is then parsed as the
  declaration it was meant to be and reported at its `=`, "expected `)` after
  the operator symbol". A recognizer that took exactly the three spellings
  would hand it to the expression parser as a call of `operator`. One shared
  by both would return the loose answer to one caller and the exact one to
  the other, and `delegate(...)`, which reads its symbols with the consuming
  parser, has no lookahead to share.
- **Unwind classification by operation** (`expr_may_panic_itself`). For a
  unary or binary expression it asks whether the whole expression may panic,
  operands included, so `xs[i] +% move(rec).n` answers for its `+%` with the
  index's panic. Only `link_unwind_after_moves` asks, to link the statement's
  unwind path again where a local has been moved since the last link, and the
  operand's own link was made where it ran. The extra link is an edge that no
  panic takes, from a state in which the local is moved: the unwind path then
  allows for a local that may be gone, where it could know it is held. It
  takes an operand that may panic before one that moves and cannot, under an
  operation on panic-free scalars; an operation on anything else is taken to
  panic itself. A rule by operation is exact only where every operand is
  walked as an expression, and the provenance modes read a place such as
  `&a[i]` without that walk, so `&` would keep answering for its operand: two
  rules in place of one, to remove that edge.
- **One placement of arguments for ranking and binding** (`build_candidate`,
  `bind_arguments`, `bind_variadic_arguments`). Each decides which parameter
  a written argument reaches, and a variadic call bound through a group has
  its arguments placed twice. They share the rules and not what follows a
  misplaced argument: ranking stops at the first, with a reason for the
  candidate list, and a binder reports each at its own span and binds the
  rest, for the passes and the editor that read a call with an error in it.
  A shared placement would return a slot or the kind of misplacement for each
  argument and leave both reports to its callers, and the pack binder would
  still read each operand's span, mode, and checked state, as when
  [reusing the chosen candidate's slots](#compiler-review-proposals-not-taken-2026-11-27)
  was declined. The same review noted that `argument_needs_context` and
  `argument_can_wait` each traverse a conditional argument: the walk is as
  deep as the conditional is written.

### Source review costs measured and not taken (2026-12-22)

Two more hypotheses of the source reviews, timed the same way:

- **One pending list and reused name maps per selection round** (`select.odin`).
  Each round of file-scope selection walks a file's items three times and
  allocates its maps anew, so a chain in which each `when` branch declares the
  constant the next condition reads is quadratic. 200 such links take 61 ms
  against 59 for 200 independent branches, 400 take 81 against 56, and 1,600
  take 485 against 61. Each link is a round, and no program is known with more
  than a few.
- **One set of effects for a procedure without callbacks**
  (`settle_thread_facts`). Such a body's own and whole summaries are the same,
  and both are kept. Settling every summary takes 0.06 ms of a run of
  `bench/dense.loke` and 0.07 of `examples/corpus_runner.loke`, 1.5% of what
  collecting them does, so a second representation would save nothing seen.

### `-opt=speed` unswitches loops

A checked index such as `out[i + j*n]`, in a loop over `i`, leaves the
overflow test of `j*n`, which does not vary in the loop, behind the bounds
comparison, which does. LLVM hoists the multiplication and removes the branch
only by unswitching the loop, which Clang does at `-O3` alone. So the plain
way to write a matrix loop ran three times slower at `-opt=speed` than at
`-opt=aggressive`: eight products of 256 by 256 matrices by `hand_multiply`
of `bench/dense.loke`, with a size the optimizer cannot see, took 94 ms and
32 ms. `-opt=speed` therefore passes `-mllvm -enable-nontrivial-unswitch`, and
the same products take 32 ms.

Measured on 2026-11-22 with Clang 22.1.8 through `perf.ps1`, the fastest of
five runs: most examples and benchmarks build 1% to 3% slower, which is near
the spread of the measurement; `bench/geometry` builds 7% slower,
`examples/game_of_life` 11%, and `bench/dense` 14%. Executables are the same
size, except `game_of_life` at 13% more and `dense` and `geometry` at 4%. No
other benchmark's run time moved beyond its spread. The slow loop comes from
Loke's own checks, which C at `-O2` does not have, so removing it is what
`speed` is for; a program that wants `-O2` exactly has no spelling for it.

The option is LLVM's, not Clang's, so a Clang that drops it would fail every
`-opt=speed` build. The optimization corpus of the full gate builds at that
level.

### Overflow checks in index arithmetic

The checked operators panic on overflow
([Integer overflow](design.md#integer-overflow)), and a branch per element
keeps the optimizer from vectorizing a loop, even where the induction
variable and the bound make an overflow impossible. A signed sum or
difference written as an index has no branch of its own: its overflow is
tested behind the bounds comparison
([Runtime and library boundary](compiler-architecture.md#runtime-and-library-boundary)),
and LLVM vectorizes past that, so `xs[i + offset]` and `xs[i - offset]` in a
loop cost what the wrapping forms do. A check that does not vary in the loop,
behind one that does, is removed by [unswitching the
loop](#-optspeed-unswitches-loops): the checked `k*n` of
`out[i + j*n] = out[i + j*n] + a[i + k*n]*factor`, or a `b[round]` after
`a[r*n + c]`. Two shapes still pay, measured on 2026-11-16 after `c2645cd2`
with Clang 22.1.8, and stay so:

- **An operation below the last one.** In `xs[base + i + 1]` the inner
  `base + i` keeps its branch. The bounds comparison cannot stand in for it,
  since a valid index may pass through a negative result, as `xs[i - 10 + 20]`
  does, and a sum that wrapped looks the same. `xs[i + (base + 1)]` is the
  fast form.
- **A product**, which can wrap to any index. Computed before the loop, or
  written `*%` where its operands are known to be in range, it costs nothing.

Proving the common shapes overflow-free (an index affine in loop variables
whose ranges are known before the loop) was declined because it does not reach
the loops that need it, such as `hand_multiply`'s of `bench/dense.loke`, where
nothing bounds `n` before the loops. Versioning the loop would, at the cost of
a second copy of every such loop, for a cost the program can already write
away. A descending index, `xs[last - i]`, is not vectorized with `-%` either,
so its checks are not what holds it.

### A temporary lent to a call keeps its slot

A part of a literal is stored as soon as it is evaluated: an element of a
`[dynamic]T` or map literal is handed to the container, and one of a fixed
array, a slice, or a record is written into the value being built. The slots
of its large temporaries then serve the next part, unless the part handed an
address to a call (`note_lent_arguments`). A temporary [lives until its full expression
ends](design.md#temporaries-and-procedure-boundaries), and a callee may keep
the address by unchecked means for a later element's call to read. Every
`self: ^` method call on a temporary counts. So a `[dynamic]u8` literal of 40
elements `large(i).first()`, with a 5000-byte `Large`, keeps 40 `Large` slots
in the frame, where one of `first_of(large(i))` by value keeps 1. It kept 80
until 2026-11-22: a borrow of a call's large result copied it into a second
slot before lending it.

A procedure summary saying whether a call may keep an argument's address past
its return would give the other calls their reuse back. It was considered on
2026-11-22 and not built. It has to be true of every body that reaches an
unchecked operation through any callee: a conversion to `rawptr`, `[^]T`, or
an integer, a use of `core:unsafe`, a foreign call, and a call through a
procedure value or a `dyn` view. The callee that keeps the address also need
not be the one that reads it: one may store it as an integer in a global, and
another, handed nothing, may read through it. A summary that misses a route
reuses a slot the program can still read, which is a miscompilation no checked
program shows. What it would save is frame size, in a literal of many calls
that each lend a temporary over `LARGE_VALUE_BYTES` (128 bytes). Revisit it if a program exhausts
its stack that way.

### Drops are shared, and exits are not

A drop was written out where it happened, and the review of 2026-11-27 left it
so: drops were 0.4 to 7.5% of the IR of the programs measured then. In a program
of 130,000 lines they were most of it. Every exit owes the drops of all the
procedure holds, the unwind owes them again, and a record's drop repeats those
of every record in it. The tests of that program's `save` package were 112 MB of
IR, 51% of it the code that only a panic runs.

Since 2026-12-27 a type whose drop has several steps has one procedure for it,
and the unwind reads its plain drops from a table
([How the emitter does it](compiler-architecture.md#runtime-and-library-boundary)).
Measured with Clang 22.1.8 at `-opt=speed`, compile and link, the fastest of two
runs of each step on a busy machine:

| Program | IR | Clang's processor time | Clang's elapsed time | Executable |
| --- | --- | --- | --- | --- |
| `save`'s tests, before | 112 MB, 2.11 million lines | 94 s | 148 s | 9.4 MB |
| after | 29 MB, 0.57 million lines | 32 s | 42 s | 2.5 MB |
| The whole program, before | 96 MB, 1.90 million lines | 119 s | 159 s | 8.9 MB |
| after | 68 MB, 1.37 million lines | 99 s | 107 s | 6.6 MB |

Clang's time at `-opt=none` fell from 12.3 to 4.5 s and from 13.2 to 10.2 s. The
processor time is that of a link in one part. The elapsed time after is that of
one in [eight parts](compiler-architecture.md#runtime-and-library-boundary),
which took the whole program's link from 90 to 63 s in the same run for 5 s more
processor time. No pass of Clang stands out in what is left: instruction
selection takes 16% and `InstCombine` 10%, and no other over 7%.

What did not pay:

- **One panic block per message in a procedure.** Each check has its own block
  that calls the runtime with its message. Sharing them removed 18,000 of the
  whole program's blocks and 2% of its IR; Clang took as long, and the
  executable grew by 0.7%, since the exits of several loops then meet in one
  block. A panic's trace needs a line for each as well.
- **A drop that is one call.** A `string`'s or a `[dynamic]int`'s is written where
  it happens. A call of a shared one would be as long.

An exit still writes the cleanup it owes in place, up to eight registrations.

### A partly zero union constant is spelled in full

A union constant whose active payload reaches past the storage's head, such as
`.small({1, 2, 3})` beside a `[65536]u8` variant, spells its padding member
byte by byte: its LLVM type is one `[N x i8]`, which has no compact spelling
for a value only partly zero. A global could be given a value type of its own
instead, as a relocation image is; a constant used as an operand could not.
Measured on 2026-11-22, one such global beside a 64 KiB variant adds about
390 KB to the IR, 17 ms to emitting it, and 25 ms to the build, and the cost
falls with the variant's size: 6 characters a byte. The executable holds the
same bytes either way. That is too little to carry a second spelling of
union globals, until a program has many of them.

Such a constant is also stored whole, 64 KiB in the executable for each value
that differs. 40 of them came to 2.8 MB at `-opt=none` and 0.2 at `-opt=speed`,
where LLVM drops those a call does not read (2026-12-25). Clearing a slot and
storing only the part that is not zero would save the bytes, but a use now
costs an address and no copy, and would then clear 64 KiB each time it runs.

### A long anonymous type is named by a digest

The IR names a type at every mention, and an anonymous record or union is named
by its members: each label with its type's sort key. A union of 4,000
alternatives was named in 96 KB, and widening it into another, which is one arm
for each alternative, wrote that name in every arm. Measured on 2026-11-27 with
a compiler built at `-o:minimal`, the widening made 382 MB of IR in 6.7 s, where
the same declarations unused took 0.14 s. A label longer than a sort key may be,
`SORT_KEY_LIMIT`, is now replaced by the digest a long sort key gets, and the
same program is 1.2 MB of IR in 0.25 s. The name is only a spelling: the type's
number follows it, so two types whose digests met would still be two.

The review that asked for a bound had named two scans instead. Duplicate labels
are found by scanning the labels before each one, and widening scans the
destination's labels for each of the source's. Both compare interned
identifiers. An index of a union's labels in sorted order, for unions of sixteen
alternatives or more, was written and measured against the scans: no difference
for a program of 1,000 alternatives, 255 ms against 313 at 4,000, and 1.2 s
against 2.1 at 16,000, where the same declarations as records took 0.4 s. That
is too little to carry a second lookup and a field on every union type, so the
scans stay.

### The evaluator's memory limit counts what it holds

[Compile-time evaluation](design.md#compile-time-procedure-evaluation) has a
memory limit so that a runaway evaluation ends with a diagnostic. Counting
storage that evaluation had already released did not help with that. It
rejected ordinary constants instead: `core:math/repro`'s fixed-point slow path
does thousands of integer operations, and `core:math/big` gives every result
room for 32 digits whatever it needs, so one call left 4.7 to 24 MB charged
and eight of the larger ones together passed the limit. The evaluator's
allocator now honors a release (`src/eval_memory.odin`). A small block goes back
to a free list of its size class, and the next request of that class reuses it.
A block over 32 KB goes back to the system heap, so released large storage
does not wait for a request of its own size. An integer built during
evaluation is shrunk to the digits it uses, and its temporaries are released
once dead; a returned frame releases its table and record, and an assignment its
scratch arrays. The same calls now take 1.2 to 5.6 MB.

The accounting depends only on the sizes and order of requests, never on
addresses, so whether a constant fits is the same on every run. Each block's
header records whether it is live, which turns a double or stray release in the
compiler into an assertion rather than a corrupted free list. Evaluated code
never addresses storage that is reused: its slots, elements, and strings are
never released, so reuse cannot make a pointer in evaluated code read another
value.

A value the evaluated program drops is not reclaimed. Copies of a value share
its integers' digits and its elements, as `copy_value` shares a slice's, so the
evaluator cannot tell when the last copy goes. A tracing collector would need
every temporary held on the host stack by the recursive interpreter as a root.
Reference counts would need every copy of an `Eval_Value` to be explicit, and
copies are ordinary Odin assignments throughout the interpreter. design.md
lets such storage stay counted, so the limit holds either way. The remaining
cost is temporaries the program creates and drops. An `append` in evaluated code
copies the whole array into new storage, so building a long array by appending
keeps every earlier copy charged.

### `make` runs at compile time

design.md allowed evaluation temporary containers but no runtime allocator, which left
`make` with the default allocator undecided. The other two ways to ask the default
allocator for storage, `box(value)` and a container that grows, already ran there, on the
evaluator's own storage, and so did a container's `allocator()`, as the zero handle. Refusing
`make` alone meant that an ordinary procedure could not be evaluated for how it wrote an
empty container. An allocator that evaluation can name is therefore always the default one,
since every other needs a provider in runtime storage.

### A constant may hold a procedure

A procedure's address is known when the program is linked, like that of a string's bytes, so
nothing in the rules for [materialization](design.md#materialization) kept a table of
procedures from being a constant, and a file-scope variable of a procedure type, which has no
zero value, could not be declared at all. As a value argument, a procedure is identified by
its declaration rather than by its address, so an instance does not depend on what the
linker folds together. The [global write effects](design.md#global-write-effects) count a
procedure in a constant as used as a value wherever the constant is.

### Smaller decisions from the December 2026 reviews

- **An attribute before a `self` that shares its type.** In `@(escape) self, other: ^T` the
  receiver's own type is written by the first name alone, so an attribute there could only be
  meant for the names after it, and [Receiver forms](design.md#receiver-forms) says so.
- **A type application with no arguments.** `x: pick();` parses, since a
  [call that computes a type](design.md#type-and-typeid) may take none. A type that is not
  generic is refused by the checker, which can name it.
- **A rune as a slice bound.** An index may be a rune, so that a table can be indexed by a
  character, and a constant rune was already accepted as a bound. A bound counts the same
  positions as an index, so it takes the same types.
- **Indexing overloads that take different types.** Where the form that position selects has no
  overload for the indices, the other form is not tried, and the message names its overload.
  Otherwise whether `t[key]` reads a value or finds a location would depend on the type of
  `key` as well as on where it is written, and adding an overload could change which it is.
- **The names of a container operation's parameters.** Only `key` could be named, though
  design.md already wrote `try_insert(key, elem)`. Each now has the name its description uses,
  so that `xs.insert(index = 0, elem = v)` can say which of two `int`s is which.
- **`@(require_results)` on an operator.** An operator overload is a procedure with a name, and
  `a.plus(b)` already required its result. That `a + b` did not made the attribute depend on
  the spelling of the call.

### Compiler architecture audit (2026-09-28)

The audit of `b2cc712` and its follow-up favored enforcing existing phase
boundaries over introducing another IR or splitting the compiler into packages.
The current contracts are in [compiler-architecture.md](compiler-architecture.md).
Two labels remain useful to the regression cases citing this review:

- **A1:** compile-time construction obeys an element budget; large runtime
  literals do not require eager constant construction.
- **A5:** speculative checks use `committing(c)`, and assertions detect changes
  to registries that must remain unchanged during a probe.

The other lasting choices are shared lifecycle/provenance reset identities,
one walk building their related graphs, and exhaustive specialized query walkers
instead of a universal child traversal. Each avoids duplicating facts or visiting
positions that a particular analysis should ignore. Implementation details belong
with the [semantic architecture](compiler-architecture.md#semantic-architecture);
historical fix lists and test counts are available in Git history.

### A dynamic array's elements as carrier paths

The specification's constant-index element rule for a local view asks that
`s[0].head` and `s[1].head` be different places, and a single wildcard element
cannot say so of what they hold. Giving a dynamic array element paths as a fixed
array has means a store at an index replaces what the slot held, which is true
only until something moves the elements, so it waited on
[calls that rearrange what an argument holds](#calls-that-rearrange-what-an-argument-holds):
an earlier attempt without that summary made a copy between elements unsound.

Slots beside the wildcard, created on demand, as a view parameter's constant
element gets (`prov_view_element`), were considered. Those work because a
parameter's caller slots are only written through known events and hold what the
caller gave them at entry; a local dynamic array is written all through the body,
so each such slot would need joining into by every other write, which is what
path overlap already does for a fixed array.

Budget: the first 8 elements match the fixed-array minimum, and a shared last
path gives a constant index past them somewhere to land without a wildcard's
overlap with the first 8. A type where this would pass 64 paths falls back rather
than collapses, since a shape that fit before this should not lose its other
paths for it. A map's keyed width is measured with one path per dynamic array,
since the map's keys predate this and are worth more than its elements.

Disjoint element loans follow from the same place path: `&mut d[0]` beside
`d[1] = 2` is accepted. Writing one element reallocates nothing and moves no
other, and every operation that does uses the whole root.

Region facts keep a wildcard: they merge flow-insensitively, so one recorded at
index 1 would still say index 1 after a `remove`. A fixed array keeps its constant
indices, so a swap or sort records a move of any element to any element instead
(`prov_store_permuted_region`).

### Calls that rearrange what an argument holds

A body that stores into its argument's own storage retains nothing, so nothing
in a signature or a retention summary shows it. The call could treat every
writable argument as if it rearranged its carriers, which needs no summary, but
that gives up what makes a view useful: `touch(xs); touch(xs);` with one element
kept between the calls would be rejected, for a body that stored no carrier at
all. Hence `Carrier_Move`, whose cost is one more per-symbol summary in the
worklist.

A move and a copy need different treatment. After a move, each carrier may hold
what any held, and joining says so: two `exchange` calls in a row join again and
nothing conflicts. A copy leaves two live mutable carriers, which the reborrow
rule forbids using together, and the two places must therefore be linked. Linking
every element to every other for every call that writes would make those same
two `exchange` calls conflict, so the summary says separately whether a body may
copy. The linking is flow-sensitive in the callee as well as in the caller: a
body reading `links[0].to` before its own call to `duplicate` holds a carrier
nothing has copied yet.

What moves is not always of the type it came from: `s^.p = &s^.xs[0]` leaves in a pointer what a
slice held. A summary of the types stored alone gave `s.p` what other pointers held and nothing of
`s.xs`, so a pointer into ended storage was accepted. Letting every carrier be a source is sound and
rejects a `swap` of two pointers beside a slice that has ended, so the summary pairs the types. The
type a value came from is taken from the carriers that held its loan when the call began, or, past
the depth loans tell apart, from the value being a plain copy of one loaded. The
pair also says which side a link goes from, so the pointer may be used first and the slice after.

A chain is the case that keeps a copy from being any store of a held carrier:
`list^.head = list^.head^.next` reads a carrier below the place it lands, and
what it replaces is the only path to that carrier, so the body is `Rearrange`
without the links. Marking it as a copy would reject every traversal that pops.
A call keeps borrowed what the storage it is handed holds, not any use of a view.
Extending every use rejected valid programs: reading one field through a pointer
would have held what the record's other field borrowed. A load already reads the
slots it names, so only a call, which may read anything it reaches, needs the
extension. It does reject `drop(values); view.len()`, since a call's signature does
not say it reads nothing, and `holders.len()` was already rejected that way. Telling
a built-in that reads no element from other calls could relax both; nothing here
depends on either. A length only keeps what the receiver holds, as a value it holds on
to rather than one it uses, so it goes beside a read-only reborrow of the receiver and a
copy out of an element, which a use would conflict with.

A report holds what it prints as a read-only reborrow does, and that is all it promises.
`assert(false, "m", p, read(p))`, where `read` takes `^Node` and writes through the
`^mut int` stored there, compiles and prints the changed `int`, as
`y: ^Node = p; n := read(p); z := y^.value^;` does: neither holds a copy of the stored
carrier, so nothing is live across the write, and what the report reads afterwards is
valid. A rule that a later argument changes nothing an earlier one reaches would need
every call with a read-only signature to count as a write of everything behind it.

A copy's hook is handed the source as a call's argument is, so `u := t` with `t` holding
`&mut counter` conflicts with a hook reading `counter` though neither is used again, as
`bump(&mut counter)` does with a body reading it. Holding the source only where a later
use would already hold it would let the hook read a global through a name while it has
a mutable pointer to the same one.

A reordering assignment is also not a copy, recognized by the values naming the
targets' own places. A reordering written with a temporary is not one either: a
copy counts only if a slot still holds another's carrier at an end of the body,
and the later store over the source ends the copy the temporary made.

The same copy used through a later call is rejected. After `duplicate(v);`,
another `touch(v)` uses what both elements hold while a copy taken before it may
still be live, as `links[0] = links[1]; touch(view);` written out in the caller
always was. A summary could say that a body uses only one element, but that is a
per-path effect summary that nothing else needs yet.

### Provenance replay and precise publication

Provenance analysis reads a
[normalized body](compiler-architecture.md#normalized-provenance-input) rather
than interpreting the checked AST in each fact visitor. Before that, every
spelling of a transfer needed its own handling in each visitor: borrowed switch
payloads in anonymous storage, `unbox`, checked `as`, and owner-to-view
conversions each lost facts that another spelling kept, until it was fixed
separately. Describing storage, places, and transfers once makes those rules
shared. A durable general-purpose MIR would unify more consumers, but LLVM
lowering still reads the checked AST, and no other consumer needs one yet.

The normalized operations are kept apart from the growing target and
allocator-region facts. Fact-changing operations are replayed until the facts
settle. Borrowed payload publication can resolve more destinations on a later
fact round; freezing its first loan-event expansion would preserve an
incomplete set or the wrong replacement precision.

The analysis keeps the construction graph instead of walking the body again. Its
loans, roots, slots, and event sequence do not depend on the carried facts, so
only what does is recorded and materialized again from the settled facts. The
materialization replays the fact operations once more, interleaved with the
recorded events, so a region escape through a borrowed payload sees the
binding's aliases as they were at its site. Rebuilding the events from the
recorded inputs alone, rather than splicing them into the construction graph,
would mean recording every loan and slot the walk creates, which no fact
changes.

The frozen input is shared within one concrete body build, not retained across
the whole-program visits. A construction graph depends on more than its body: a
call's result loans come from the callee's current result summary
(`prov_call_result`), and the walk records a call's effects or its accesses
according to whether global writes have settled, and reports diagnostics only
in their own pass. Each later visit differs in one of those, so a retained
graph could not stand for the next build without also recording everything it
read; retaining every graph until its diagnostic pass would also have held
tens of megabytes. The settling instead skips a visit when no summary
the body reads has grown since its last one.

One pair of visits does read the same things: a body's last summary round and
its diagnosing build, since a body is visited again whenever a summary
it read grew. That round therefore runs the diagnostic checks as well, on the
solve its summaries were read off, and each round's report replaces the one
before. The bodies visited more than once are solved for diagnostics more than
once, and every body reported this way saves a build and a solve. It holds only
where the two modes build one graph and where the round read no summary that was
still to be made;
[Disposable control-flow graphs](compiler-architecture.md#disposable-control-flow-graphs)
lists the bodies still built for their diagnostics. That leaves about two
builds per body: one collecting global writes, and one discovering summaries
and reporting diagnostics. Counting the making of a summary as growth, so that
its callers were visited again and none was left out, was tried first. It
added a visit for each caller then visited before its callee.

Visits go callees first. In the order the bodies were checked, procedures that
each run a game's whole frame were visited before the frame, and about thirteen
times each as the frame's summary grew. The order needs only the direct calls,
which the write effects have collected by then: what is read through a value is settled
last, over every body.

A recursion is settled before what calls into it, by visiting its bodies in turn for as
long as one read a summary that grew. A queue of the callers of each grown summary, over the whole
program, visited a caller outside for each growth inside, and a body inside before all it
calls had been visited again: seven times at most in the `check` package of the compiler in Loke,
where 80 of 320 procedures call each other, and three times now. To take the first
body in the order that has something to read, or the last, was tried as well. The first
costs a little more than taking them in turn, and the last up to 18 visits. Within one visit, the regions a call's
arguments give are found once for all the paths the callee's summary keeps
(`Prov_Argument_Regions`), since a summary of a whole program's state names the
same few parameters at thousands of paths. The profiling records in the
repository's `bench/baselines/README.md`, under "Provenance normalization",
distinguish normalization, fact replay, and event materialization cost.

### A store's links come from where it lands

A store through carriers used to link each carrier it copied, while the walk
built the graph, to every slot of its type, as only the solve knows which storage the
target names. The overlap check then kept the links whose slots held the source's
loan. That made a program's verdict depend on which other locals had that type: a
swap written with a temporary was rejected because the copy was linked to the
temporary itself, and a real conflict after the swap was rejected only by the same
accident. A record stored through a view parameter joined into the parameter and
linked nothing, so a copy and what it was copied from could both be used.

The solve now links each carrier to the slots the store lands in, once reach has
settled (`link_landed_stores`), a record's carriers to the slots of their paths, and a
link holds from its store on (`Prov_Reborrow.from_store`). A store to one place also
ends what was taken from what it replaced, unless it stores what it read from there.
Severing became its own pass then, as it came to depend on every link.
A temporary is never the first step of a conflict through such a link: only its own
expression reads it, so a later use is of a new value, and the chain from what it was
copied from still finds the copy.

This is a first step toward [one rule for
exclusivity](open-questions.md#provenance-architecture). Links from landing alone
accepted real conflicts that the old rule rejected by accident. One showed in a
fixture; another, a conflict after a swap, only in a reproduction in known-gaps.md,
which no input of a 1,388-input comparison with the old compiler covered. So the
comparison is not enough here, and a later change should first extend the verdicts
worked out by hand in
[carrier_store_matrix_test.odin](../tests/carrier_store_matrix_test.odin).

What a call leaves of a `stored` argument was the next to move, linked the same way
(`prov_link_retained`) and for the same reason. The callee's body says nothing to the
caller about where it stores, so it lands wherever a destination may stand for. An
argument that is its own destination needs its own event: the walk's old link ran
after every destination and so covered it. Without that event `keep_self(n); h :=
n^.next; n^.v = 1; h^.v = 2;` is accepted, and neither a fixture nor the comparison
with the old compiler notices, while
[carrier_store_matrix_test.odin](../tests/carrier_store_matrix_test.odin) does. Landing
stops a loaded argument conflicting with itself. An over-rejection of the old rule is
left, as it comes from what a call's landing joins rather than from the links
(known-gaps.md, "A carrier a call may have left stays after its place is replaced").

Moving these links to the solve first lost rejections: a read-only carrier read back by
name, as `q := ro.to;` after `keep_ro(&mut ro, c);`, got a link only when the walk could
already see one into it, and it could no longer. No fixture, comparison, or table caught
that, as the tables read such a copy through a pointer, where it is loaded and pending
already, and it took a table of call copies, written for the next step, to show it. So a
copy of such a slot is now pending as a loaded one is, and the solve activates it from
the links it finds (`prov_settle_pending_reborrows`). When moving links, check who reads
them during the walk, as well as what the solve does with them.

The links of a call that copies moved next, and changed no verdict and no diagnostic.
They had been built by type during the walk and switched on by the slots a `Rearrange`
reached, which needed severing to replay reach. Linking those slots once reach has
settled does the same with no replay, no flag of their own, and no second copy of each
link for an element slot made later, as a landing includes those.

### Loans cannot replace the links

[Provenance architecture](open-questions.md#provenance-architecture) proposed one rule for
exclusivity: a `Def` whose sources hold a mutable loan another live slot holds, outside the
chain the new slot derives from, is the conflict. It does not work, for two reasons. Most uses
are no `Def`: in `y := x; x^ = 1; y^ = 2;`, `x` is in `y`'s chain and the write defines nothing,
and finding the conflict there takes the graph the rule was to replace. And applying it at every
use rejects valid programs, as a shared loan is not a shared carrier: all of a view parameter's
slots hold one loan, so `first := links[0].to; second := links[1].to;` would conflict. A link says
what is a copy of what, and the overlap check in `live_reborrow_of` only filters the links. Loans
could say so only if each carrier had its own, which is the redesign of caller slots.

Looking at this found a real hole instead. `prov_reborrow` decided whether to link a read-only
copy from the links the walk had met, so one a later definition reaches round a loop was left
pending, and only a load or a store's link ever activated it. Of 58 programs judged by hand,
11 of them straight-line forms to show each conflicts at all, 18 were wrongly accepted:
`y := r; x^ = 1; z := y^; r = x;` in a loop reads `x` through `y` across the write. The same
order dependence was in a literal's capture, a spawn's hold, what a call retains, and a read-only
load, which asked in event order whether its source reborrowed a mutable carrier. So every
candidate is now made pending, and one pass settles them once every link exists
(`prov_settle_pending_reborrows`). `prov_slot_reborrows_mutable` and `prov_activate_copies` went
with that, and over the corpus and the 6,930 generated programs only one note changed.

The next step looked like removing `pending` altogether, since a read-only link has `passes_on`
and a walk reaches it only through a chain from a mutable carrier, and removing it from a load's
links changed nothing. It is not so for the rest. With every link active, 24 inputs of the corpus
differ, as `foreach (element in split_elements(rest))` in `core:path` conflicts with its own
temporary, which is read-only and has no `passes_on`. So `pending` stays, as the filter.

### What a slot holds of its links

A link says what is a copy of what, and not when. A walk over the links could not tell which
definition of a slot had reached a use, so a list of rules stood in for that. Redefining a
fresh slot or a temporary severed what was taken from it, and so did a stored temporary, a load
defined its slot afresh, and a store ended what was taken from a place it replaced unless it
stored what it read there. Severing had to hold on every path, so at the join after a swap with
a temporary, and round a loop, the swap's links stayed live, and valid programs were rejected.

Now each slot holds a row with a bit per link, solved forward once the links have settled
(`solve_links_held`). A copy takes what its source held and the link it was copied by, and a new
value in a slot ends what was taken from the old unless it came from there (`end_links_of_value`).
A use conflicts with a live slot holding one of its reborrows. That one rule replaced the walk,
the severing pass, and the exceptions above. `passes_on` and `moved` stay, as they say
what a link means, not when it holds, and `prov_slots_overlap` still filters, as a row
says a value came through a link and a loan says whether it can still name the same storage.

Checking for a value that came from the old one is by slot, not by bit. Clearing only the bits the
new value lacks loses `a[0], a[1] = a[1], a[1];`, where `a[1]` keeps its old value and `a[0]` a copy
of it, by a link the new `a[1]` does not hold.

A first version kept a dense table per block, and 3,000 copies each after a branch took 31 s and
12.5 GB against the walk's 2.2 s and 2.4 GB, though no real body's table was over 2.3 KB. Keeping
each distinct row once, with a handle per slot, took that to 1.6 s and 2.1 GB, less than the walk
as the severing pass is gone too. A use then spent its time on slots that were not live, which
checking those first removed, as 1,000 loads through one view had gone from 0.5 s to 3.5 s. On
bodies built to stress it the walk does far worse: 300 swaps in branches took 67 s and 3 GB, against
0.5 s and 153 MB, and 1,000 redefinitions took 52 s against 3.4 s. On
`examples/corpus_runner.loke` and `bench/workspace` it adds 2% and 1% to the front end.

It is not smaller, adding about 25 lines more than it removes.
It was taken for the rule: which definition reaches is now in one place rather than in the
exceptions of each. Its verdicts, diagnostics, and IR were the walk's on 1,413 inputs, and its
verdicts on 6,930 generated programs, so nothing here depends on the comparison alone: it accepts
29 matrix cases and programs judged by hand that the walk wrongly rejected, and those are the
only changes in verdict found.

Removing each guard in turn, against those tables, the matrices, the fixtures, and the generated
programs, showed which were left over from the walk. `walked` changed no verdict, and neither did
a store sparing its own links, a copy of a replaced slot's old row, or the conditions on a slot
holding its own link, the last three of which no input reached, so all are gone. A link's `via`,
the carriers it was loaded through, was checked in two places, either of which was enough, so only
a strip on storing back stayed: a definition dropped from its row each link loaded through the slot
it defined. A guard that no fixture told apart then got one that does. That strip was a hole the
walk had as well, and [What a cursor's load is below](#what-a-cursors-load-is-below) replaced it.

### What a cursor's load is below

One slot stands for the `next` of every node below the first, so after `cur = cur^.next` the
cursor holds a copy out of that slot, and `cur^.next^.next` reads the same slot again. Keeping the
copy as any other rejects `cur^.next = cur^.next^.next; cur = cur^.next;` in a loop, which is valid.
Two shortcuts accepted it by forgetting the copy: a definition dropped the links loaded through the
slot it defined (`via`), and a store whose value was read below the place it replaces linked
nothing. Both forgot it also where the cursor's old value was a copy of a carrier still held, so
`cur := head; cur = cur^.next; other := head^.next;` gave two live copies of `head^.next`, as did
the same step through `p := &mut cur` or in a record's field.

Only the value matters, not the slot. A copy of the cursor's `next` loaded through a carrier that
was loaded through the cursor reads below the cursor's value. In a structure no mutable path reaches
twice, that is never the place the cursor was copied from. Asking which carriers a load went through
by slot was tried first, and it accepted `t := cur^.next; cur = t^.next; other := t^.next;`: `t` was
loaded through `cur`, but through its old value, and `other` is a second copy of what `cur` now
holds. So the fact is of values (`Loaded_Below`): which carriers a slot's value was loaded at or
below, as of their current values. A new value in a carrier ends it, and a store of a carrier
ends all of it, since such a store may relink what any of them reach. A store relinks only by
replacing a carrier some load reads, so one whose carriers could land in none of the types the
body's loads read, as a `^int` stored beside a list of `^mut Node`, keeps the fact
(`store_may_relink`); the type is the only test, so a `^mut Node` stored into an unrelated record
still ends it. It is a must-fact, joined by
intersection, so a load is exempt only where it is below the cursor on every path. Only a slot
holding one value can be an anchor: what is below one `next` may be where another was copied from.

The store's shortcut stays where it is sound. Once the place a value was read below has been
replaced, nothing reaches what it was read from, unless the place's old value was a copy of a
carrier held elsewhere. A store read below its own target is linked as any other when the old
value holds a reborrow, and not otherwise (`Prov_Event.replaces_read`).

### A task holds what it is lent until the join

A spawn suspended a carrier only through a mutable reborrow it could see during the walk.
A read-only one was skipped, on the reasoning that a read-only loan lasts until the join
anyway. That is so for a local, whose root the loan names. A mutable carrier a procedure
received is reached through its own loan, which its owner may always use, so nothing
stopped the parent writing through it while a task read. And a carrier loaded out of a
field has no link at all until the solve, so even two writers went unnoticed.

So a spawn now holds every reborrow it lends, under its own capability, and gives a loaded
argument a reborrow of its own with the capability of the parameter it is lent to. A read-only
hold makes one thing visible that nothing had needed: a use of the carrier that is
really a read must say so. `(dyn Shape)(box)` handed its operand on as a call does, which
holding a read-only view of `box` then rejected, so a read-only conversion of a plain
view now reads as an implicit one does. It was found by trying that form, as neither the
corpus nor the first version of a table of 69 task programs contained two such
conversions. The two extra errors in `parallel_indirect_calls` are on a line `L0729`
already rejects: a shared callable with a mutable capture is not a plain view.

### A store lands wherever its carriers may name

A review of what the matrices lacked ran the store cases at a slice literal, dynamic arrays,
and views reached other ways, with verdicts worked out by hand. Of 526 programs, 43 were wrongly accepted, for two reasons.

A store through a carrier joined into that carrier's own parameter unless the walk could say
it was the view parameter's own element, so `t := s; t[0].to = other; x := s[0].to;` left `x`
holding `other`'s loan with no link between them, and the solver takes a shared loan without a
link for no conflict. Landing it in what the loan's slots stand for, joining into all and
replacing none, is what `s[i]` already did, so that case (`Prov_Store_Any_Element`) is gone
along with the walk's test of which it was.

A container operation on a receiver behind a carrier published nothing, so what `d^.append(x)`
stored was not there to read back. It is now a store through carriers. What a removal hands
back needed more: as a plain copy it would conflict with the next removal, which is why a local
rejected two of them. It is a `Prov_Reborrow.moved` link, as a reordering's is, which leaves the
container free and still lets a copy's source reach the value.

Narrowing a store to the place its pointer points at had a hole of its own, found while
looking at this: the walk asks what the definitions it has met say, and one that comes over a
loop's back edge is not among them. Nor does it know where a pointer read back out of a record
points. An access through such a pointer conflicts all the same, by the place loan bits its value
carries, but where a store lands and what a load reads depended on the walk alone, so a borrow
stored through `hp^.q` was lost. Both now add the places those bits name
(`gather_carried_places`), rather than the walk meeting every definition first. A definition over
the back edge may also be a direct borrow, as `c = &mut other.a` after `c := &mut r^.b`, which
carries no bit, and neither does what a call returns: a slot whose places were read in a loop
before a definition there added one is marked, and may point at each of its places. Judging by the
loans instead, one that no place loan was taken through being direct, rejected every call result
that points inside its argument. A value read through a place carries that place's bit too, though it points elsewhere, so
a place counts only where the storage has a slot the walk's own places miss.

### A read-only carrier does not stop a call writing what it reaches

`p: ^Pair` with `Pair :: struct { a: ^mut int }` can write `p^.a^`: a mutable carrier in a
read-only wrapper keeps its capability. So a call given `p` may write what a read-only copy of
`a` goes on reading. A method taking `self: ^` was rejected for this and a procedure taking `^T`
was not, because `prov_use_reached` took the capability of the carrier passed, not of what it
reaches.

That disagreement was first recorded the other way round, as an over-rejection of the method, by
reading only "a read-only copy does not suspend a read". Checking whether the callee could write
settled it. Two tables written from the same wrong reading were corrected with it, and the
rule now says so in the specification. A copy that runs nothing still only reads what it reaches.

### A read-only pointer given twice is checked in the callee

`both(&p, &p)` is legal, as `slice.equal(xs, xs)` is, and what `p` points at keeps its
capability. So a callee with `a, b: ^ ^mut Items` may hold a view through `a^^` while it clears
`b^^`, and both are one array. Three rules would close that:

- *In the callee*, which is the one chosen. Mutable pointers read through two read-only
  parameters may be one, as those read through two elements of one view already may. The body
  refused is one like `both`, or one that keeps a view of what one record leads to over a call
  given another, since a call may write what it reaches.
- *At the call*, by what the callee writes through each parameter. It would leave `both` legal
  until someone calls it with one pointer, and a change to a body could then refuse its callers.
  It would also need to count a returned pointer as a write, and says nothing of two fields of one
  argument.
- *In the type*, with everything read through a read-only pointer read-only, as Rust's `& &mut T`
  is. It is the simplest, and refuses every read-only record holding a mutable pointer to write
  through, which is how a context is passed.

The compiler does not join the two pointers as "may be either". That was tried first, and refused
255 of the controls in `lent_twice_matrix`, whose borrow is done with, because what is known of
where a pointer points is lost in the join. Checking the body again as the caller that gives one
pointer runs it needs no rule of its own: the second parameter is a copy of the first, and copies
are known. Its price is one more solve for each way two pointers may be one, in the bodies that
have two.

A global is treated as one more pointer the body was given. `show(&kept)` is as legal as `both(&p, &p)`,
and the body that names `kept` beside its parameter is where the two meet. The call cannot be what is
refused, as the write goes through a pointer stored in `kept`, which no [write
effect](design.md#global-write-effects) counts. The same body may borrow through what a call hands
back of `kept`, so what a call returns or stores is what the global leads to, and not only
something some global does.

What is left is a write in a *called* procedure, through a pointer it reads from a global itself:
`view := kept[0].items^[:]; wipe(); print(view[0]);`. Counting it needs an effect that says which
globals a procedure writes *through*, beside those it writes, and any program that keeps its state
behind a pointer in a global would have it on nearly every procedure. That is a rule of its own, so
design.md lists it under [What is not checked](design.md#what-is-not-checked).

### A call the language makes is checked as one that is written

`a == b` compares two arrays by calling the element's own `==`, and `foreach` calls `next`. Each may
write through what it is given, and may run a `parallel` block, so a check that sees only written
calls accepts `view := row.items^[:]; rows == others; print(view[0]);` where that `==` clears
`items^`. The alternative was a rule against the bodies: an `==` or a `hash` that writes
through its operands, or runs a block, would be an error where it is declared. It suits those two, which
nobody means to write so, but not `next`, `iter`, or `drop`, whose purpose is often to change what the
value leads to, so the check at the call is needed whatever the bodies may do, and
one rule for them all is less to know.

Such a call is judged by its parameter's type, as a written one is, and not by what its body does.
A type whose operators and hooks are given no mutable pointer or view loses nothing by it.

### A borrow kept in a global protects only its storage

`shared = table[:];` in one procedure and `table.clear();` in another are each legal, and
together free what `shared` views. Three rules would close that:

- *Say what the storage must do*, which is the one chosen. A borrow that another
  procedure left in a global forbids releasing the storage while it may still be used, and
  nothing else ([Borrows between globals](design.md#borrows-between-globals)).
- *Apply the one rule to it*, as to a borrow taken in the same body. A program that sets up a
  view of a table once would then have that table read-only everywhere the view is used after,
  and a `^mut` to a record in a global would stop every read of the record, in
  procedures that name no borrow. Such a write is well defined: the view sees the new
  element. Only a release leaves it dangling.
- *Forbid the store.* It is the simplest, and refuses an index over a table and a pointer to
  the current one of several, which hold as long as the table is not resized.

What a body begins with is what any body may leave, in no order: `set_up` counts for a
procedure that only runs before it. An order between procedures would need the
program's whole call sequence. The program's `main` is the one body where the answer is
known, and it begins with the globals as declared. A callback that a foreign library calls
runs between two statements the program shows nothing of, so it may not return with a borrow of
what it released.

The errors are at the release, since that is the statement to move, and the note names the
global. The usual rewrite assigns the holder on the same path, or keeps an index.

### A pointer into an element stays in that element

`p := &mut s[0]` names one element, and what the solve knows of it is that it holds the place
loan of `s[0]`. Which element is not in the path, as a view's elements collapse there, so a
first version put it on the walk's offsets: two definitions naming different elements then
merge into one offset, and one over a loop's back edge is not met in time. The place loan bits
have neither fault, so `carriers_element` asks them. They do not show a definition that makes no
borrow, as `p = pick(s)`, whose value holds only the loan `p` already had. `if (flip()) { p =
pick(s); }` would leave the bit of `s[0]` alone in `p`, so the walk has each slot remember
whether a definition pointed it elsewhere. Past a back edge the walk has not met that yet, and
needs not: such a call uses all of `s`, and so conflicts with whatever was left there.

A check that the place was all of the element was tried and removed. A pointer to a field is in
that element too, and a table of what is read back through one found nothing it let through.

Each check here was removed in turn against the cases in `store_landing_matrix`, and each but
one then lost a rejection or an acceptance. That one is the rule that a carrier holding no such
bit names no element, which no program written so far reaches, and which is what the reasoning
above relies on, so it stays.

### A record by value hands over what it reaches

Passing a carrier has long used what it points to (`prov_use_reached`), so a copy read out
of there is suspended across the call. That check asked whether the parameter was a carrier,
so a record holding one passed it by: of 76 programs judged by hand, 27 were wrongly
accepted, with a nested record, an array, a union, a method, or an indirect call.

The first version loaded through each carrier of the record, and through what its place
named. That wrongly rejected `core:slice`, `core:math/dense`, and a run test, in two ways
worth keeping in mind. A load through one slot reads as a conflict with a sibling it was
not told about, so a record's carriers are one load, as a call's are. And for `p^.a` what the
place names includes `p`, which reaches `p^.b`, so only a record named directly hands over
what its place holds. Exclusions tried first hid that second mistake and were removed once
it was found; the one for moved records also accepted a real conflict. A spawn's own call
still skips this, not for its verdicts but to report a conflict once, as the task already
holds what it is given until the join.

### Nothing resets the default provider

A received allocator may be any region, so a reset of one was taken to end
whatever the default provider backs too. But a reset reaches only a region the
body created or an [`@(allocator_reset)`](design.md#allocator_reset)
parameter, and no call may hand such a parameter the default provider, an
allocator read from a global, or one of unknown origin (`L0538`). By induction
over callers, a parameter that may be reset is never the default provider's
region. `reset_may_end` uses that: an owner the default provider backs is no
obstacle to a reset, and may be kept across one or returned past a deferred
one. This accepts more programs and rejects none; two received allocators may
still be one region. Every other use of a parameter's region, by a task or an
escape, still takes it for possibly the default's, since only a reset has the
rule that keeps the default out. The [region
matrix](../tests/region_matrix_test.odin) states the rule in its model.

### Provenance slots and regions stay apart

A review of the provenance checker on 2026-11-01 proposed two generalizations. One
was that every root own one slot vector by carrier path, so that a load, store, or
link addresses the slots of the loan's root that its path overlaps. The other was
a region set per slot in the loan bits' per-block dataflow, which would shrink
`Prov_Facts` to the summaries and remove the replay rounds. Each was measured
before it was taken, and neither was taken whole.

The half of the slot vector that could be checked quickly was built: `Prov_Slot.kind`
says what a slot belongs to, and `root_own_slots` and `loan_own_slots` replace a map
and several hand-written walks. Diagnostics and emitted IR were identical on 3,009
inputs, with 56 lines added and 74 removed, and no measurable change in checking
time. Caller slots stay keyed by loan, since each stands for a load depth or pointee
that summaries read, and a `Param` root still stands for several storages. Moving
them has no measured benefit, and it would close no gap: holding a named array's
content through a view, the gap this seemed to need it for, was closed on the slots
as they are, by extending only a value handed to a call. Extending every use of the
view newly rejected two valid programs.

Per-block region sets had no prototype, so a shadow measured a lower bound on their
cost: each block visit also joined, transferred, compared, and copied one region
set per slot, read by nothing. It added 0.1 to 6.5 ms to checks of 8.2 to 295.7 ms,
the same order as the replay it could remove (0.6 to 17.8 ms), and the construction
walk stays either way. The cost does not rule it out; the benefit does. The one gap
that seemed to need facts by program point, a reset after a write on every path to a
received allocator, needed only which parameter places every path assigned before
each read. That is control flow alone, so the construction walk answers it where each
value is interned (`prov_overwritten_at`), and the flow-insensitive facts stay
(design.md "@(allocator_reset)"). Per-block sets would instead have moved 70
procedures in the construction walk and 28 places that set an event's region. The
other gap first blamed on the lattice, a swap of owners not being seen, was fixed on
today's facts. Reconsider if a soundness gap turns up that does need region facts by
program point.

### What a panic may drop is decided apart from what an exit drops

A local that every normal exit moves out still has to drop if a statement before
those moves panics, so a statement that may panic marks what is live there
(`Flow_Event_Kind.Panic_Point`), which sets `Symbol.drop_on_unwind`. It could have
voted as a cleanup point instead, as an early return leaving the local live does.
That would give the local a runtime flag and a test at each normal exit that always
finds it dead, and `prov_scope_drop_effects`, which reads `drop_at_exit`, would
report a hook's writes at a scope exit that never runs it. A panic's effects are
modeled where a `defer` can observe them, by the unwind path.

It is a mark rather than a path because a path per statement multiplies the blocks
of every body holding a managed local, to learn one bit about each. It covers every
managed owner, not only those with a `drop` hook, since a drop can also reach a
user's allocator.

### Unwind thunks scan their replay's text for reads

`emit_unwind_thunk` finds which bindings a cleanup replay reads by scanning the
LLVM text it emitted, which ties it to the compiler's own spelling of an
instruction. Marking uses through a shared accessor was not taken. The scan cannot
miss a read: whatever the replay's text names is loaded, whichever emitter path
wrote it. Tracking would have about eight sites that read `e.names` mark each use,
where a site that forgets leaves an undefined name in a thunk only a panic path
exercises. Worth revisiting if the emitter stops producing text.

### Callers in the call hierarchy

The language server lists as a procedure's callers every declaration that uses
it, not only those that write a call. A procedure passed as a value is called by
whoever receives it, and the declaration that passed it is the only written
trace of that; leaving it out would say nobody calls a callback. Each entry
gives the places, so a reader sees which are calls. A use in a nested procedure
belongs to the outer one, which is the declaration a reader can look up.

### Implementations are the types a program uses

Satisfaction is structural, so any type with the right members implements an
interface, whether or not anyone meant it to. Go to implementation lists the
types some check needed to satisfy it: for a `where` bound, an assertion, or a
`dyn` conversion. Testing every type instead would list accidental matches, and
could not choose an interface's other arguments.

### Borrow errors are held until the analysis ends

An edit publishes what the check found before the whole-program analysis, which
in a large program takes many seconds longer. A borrow error the last analysis
found is not known to be gone or still there until then. Dropping it made it
blink at every keystroke, and repeating it at a guessed place would tell a
client that an edit did not fix it. So the server sends nothing for a file whose
list lacks only such errors, and an editor keeps its marks, moved along with the
text, until the analysis answers.
