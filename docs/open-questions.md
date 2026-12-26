# Open questions

Decisions that are deliberately not yet made are recorded here rather than left
implicit in normative prose, along with review findings not yet acted on.
[`design.md`](design.md) defines the rules implementations must follow for the
current language version; these questions concern possible later changes. An
entry is removed once it is settled: the reasons go to
[comments.md](comments.md), and a fix to its commit message.

The current behavior inventory is in [Nondeterminism and undefined behavior
audit](nondeterminism-audit.md). The language design reviews of 2026-10-03 and
2026-10-31, and the proposals from them not yet decided, are in
[design-review-2026-10-31.md](design-review-2026-10-31.md).

## Provenance architecture

A review of the root and region provenance checker on 2026-11-01 asked where its
special cases come from, and which generalizations would remove classes of them
rather than instances. One slot vector per root and per-block region sets were
tried and measured, and [not adopted](comments.md#provenance-slots-and-regions-stay-apart).
This remains. It fixes no bug and accepts no new program, and estimates have
been poor: the [borrow matrix](../tests/borrow_matrix_test.odin), whose model
is written apart from the compiler, is the oracle for it.

- **Place loans beside root loans (P3).** A borrow of a named place is a loan
  of its root and path; one through carriers is a `Prov_Place_Loan`, a
  snapshot slot with a bit of its own, because which storage the carriers name
  is known only to the solve. So there are two conflict checks,
  `access_conflicts` on `.Access` and `check_place_loans` on `.Through`, two
  kinds of liveness bit, the marker slots of `prov_through_marker`, and two
  kinds of `Prov_Slot.borrow` that let `prov_reborrow` weaken each separately. The
  [rationale](comments.md#local-borrow-checking) kept them apart to spare every
  loan the places it is at; the offsets machinery (`Prov_Slot.offsets`,
  `prov_reaching_offsets`) now records those places anyway. The solve could
  resolve a place loan to loans of the roots its carriers reach, as
  `resolve_content_reads` already materializes loaded reborrows after the
  forward pass, leaving one check.

### Carrier and region tracking as principles

A review of design.md on 2026-11-09 found that [Carrier
tracking](design.md#carrier-tracking) and [Region
tracking](design.md#region-tracking), about 95 lines, list cases one by one
(nested carriers, box payloads, map keys and values, literal container elements,
`inout` and variadic arguments, `or_else` and `or_return` payloads, widening,
unboxing, shared payloads) where a few general rules might cover them: every
copy, projection, wrap, and unwrap keeps the value's carrier paths and region
dependencies, a write replaces only the storage it is known to reach, and an
unresolved target keeps its uncertainty. Each case was likely added beside a
fix, so a rewrite must show that the general rules imply every listed case, and
reject nothing they now accept, before it replaces them. The two sections are
normative, so this is a careful restatement, not a cut; the
[borrow matrix](../tests/borrow_matrix_test.odin) and the
[store matrix](../tests/carrier_store_matrix_test.odin) are the checks for it.

## Normalized input for provenance analysis

Provenance analysis reads a
[normalized body](compiler-architecture.md#normalized-provenance-input) that it
rebuilds once per analysis invocation, consuming settled lifecycle
annotations. Bodies are not retained across visits; a visit whose summaries
are unchanged is skipped instead
([rationale](comments.md#provenance-replay-and-precise-publication)). Two
decisions remain open:

- **Lifecycle analysis on the same input.** Lifecycle analysis still walks the
  checked AST, and provenance consumes its settled decisions. Moving it onto the
  normalized input needs its own design for unresolved cleanup and last-use
  decisions.
- **The cost of normalization.** Normalization is still the largest provenance
  phase: about 40% of checking time on `bench/workspace` and
  `examples/corpus_runner.loke`, even with skipped visits and lock-free scratch
  arenas ("Skipped summary visits and lock-free scratch arenas" in the
  repository's `bench/baselines/README.md`).
  A sampling profile of the builds left interning as the largest single cost:
  the key is hashed byte by byte on every value and call lookup
  (`prov_intern_value`, `prov_input_call`, about 7% of build time). The keys
  have since shrunk, to `Prov_Value_Key` and, for a call, `Prov_Call_Key`, and
  the share has not been measured again.
  The three remaining builds per body differ in callee summaries, in whether
  global writes have settled, or in reporting diagnostics; sharing one would
  need the walk's output to stop depending on them. Whether either reduction
  pays for its complexity is open.

## Compositional loan construction

Every access to a place reached through carriers goes through one walk of the
normalized place, and a borrow, slice, traversal, or switch of one takes a
**place loan** ([Ownership, lifecycle, and
provenance](compiler-architecture.md#ownership-lifecycle-and-provenance));
[borrow_matrix_test.odin](../tests/borrow_matrix_test.odin) checks the rules
against a model written apart from the compiler. Still open:

- **Calls.** A carrier handed to a call uses every mutable carrier it reaches
  ([Weakening and reborrows](design.md#weakening-and-reborrows)). A
  per-parameter summary of what a body uses through each parameter could
  narrow that, as written-argument regions already do for stores. That is a
  change to the language, not only to the analysis: whether a caller is
  accepted would then depend on what the callee's body touches, so editing a
  body could reject its callers, as [global write
  effects](design.md#global-write-effects) already can. The same summary
  would say what a call in an index writes through its arguments, which is
  [taken as anything](comments.md#an-index-that-calls-may-write-the-carrier-it-indexes)
  today. Decide it together with [written public borrow
  contracts](design-review-2026-10-31.md#public-borrow-contracts-should-stand-on-their-own).
- **Caller storage contents.** A store through a parameter's loan lands in the
  caller slots for the storage it names (`publish_into_caller`), and a later
  load reads them. The remaining imprecision: caller slots of different loans
  are taken to name different storage, so a store through one is not seen
  through another that a cyclic structure makes the same (a mutable cycle
  such as `l.next = .some(&mut l)` keeps `l` suspended, so this cannot be
  exploited); a view's slots stand for all its elements, apart from an element
  at a constant index; a record whose carriers have no one type on each path,
  stored into a view parameter's element, joins into the parameter itself; and
  storage below the second load, or through a view, is one slot.

Language changes should be evaluated separately. The proposed [written public
borrow contracts](design-review-2026-10-31.md#public-borrow-contracts-should-stand-on-their-own) could
simplify call boundaries and library exceptions, but cannot repair local
reborrow construction. Explicit reborrow syntax or move-only mutable carriers
would change ergonomics and compatibility while leaving nested place access and
implicit call reborrows to analyze. Do not adopt those changes solely to work
around the current implementation. Revisit them only with concrete examples and
a demonstrably smaller set of semantic rules.

## LLVM source review follow-ups

- **Returning a large value.** A result over 128 bytes is written through a
  hidden pointer, and three passes over it remain at `-opt=speed` (read in the
  IR on 2026-11-22, Clang 22): the result slot is zeroed on entry, `return out;`
  copies the local into it, and the caller's `x := f();` copies the call's
  temporary into `x`. LLVM folds the second temporary of `return out;`, and
  leaves `return Large{...}` no copy. It cannot remove the rest: each local's
  address is published for the unwind, so none is provably unaliased. A
  procedure returning a 5000-byte local through 100 levels of recursion takes
  210 ns a call, 42 ms for 200,000, and the same procedure through an `inout`
  parameter makes none of the three passes. Building the local in the
  result's storage needs a rule for which local that is: every `return` names
  it, and no `or_return` or other exit publishes into the slot while it is
  live. Passing `x` as the callee's result needs the unwind never to read `x`
  before the call returns. The two rules are what is open; until they are
  settled a program has the fast form with an `inout` parameter.
- **An over-aligned record in a packed one, on Windows.** With `A` marked
  `@(align=16)`, `@(packed) struct { t: u8, a: A }` has size 17 and alignment 1. Clang
  gives the same on Linux, but size 32 and alignment 16 for `windows-msvc`, so passing one
  to C by value there misreads it. [`@(packed)`](design.md#packed) records are safe only
  where the C side packs the same way, so this breaks no rule. Open is whether to say
  so for this case, or to reject the type at a Win64 C boundary.
- **What a debugger shows under `-g`.** cdb cannot read an `f16` ("Type information
  missing"), which may be its own limit. The `static` locals of sibling blocks all belong to the
  procedure's scope, so two named `n` cannot be told apart. A closure's captured `n` is
  reachable only as `self$capture.capture$n`.
- **Rename's refusal is vague.** "has no binding the compiler recorded, as in ..." lists
  causes that may not apply to the name under the cursor.
- **Simplifications found in review (2026-12-25), not made.** `prov_declare` and
  `prov_declare_region` build one field path twice; `prov_call_moved_owner` looks redundant with
  `prov_call_written_regions`, apart from its `.Static` event; `prov_link_retained` runs two
  identical loops through an inner procedure, where one over both lists would do; and the `pointing`
  loop in `prov_load_places` looks redundant.
- **Many managed locals in one procedure are slow to check.** n blocks
  `{ defer t += 1; s := string("a"); t += s.len(); }` take 0.9 seconds at 2000 and 2.8 at 4000 with
  `-doc`. Each block makes a slot and four blocks of the flow graph, and the provenance solver
  copies its tables of all slots in and out of every one. A table that knows which of its pages
  still hold what a block keeps would copy only the rest.
- **A package directory whose path is over 260 characters.** On Windows it is L0327, "cannot find
  package". An extended-length path (`\\?\`) would reach it.
- **A junction to a package directory is a second package.** Importing `real` and a junction
  `link` to it gives two types `T` that do not convert. [Import
  statement](design.md#import-statement) says that two names for one package refer to the same
  declarations, and does not say whether a link is such a name.
- **The frame a `spawn` frees on an early exit has no regression test.** A program cannot see the
  default provider's live memory, and `tests/ll` cannot count a shape. Two spellings of one
  directory by an 8.3 name have none either, as a volume may make no such names.
- **An element of a container inserted into it.** `xs.append(xs[0])` and `m[3] = m[1]` copy a
  managed element, and `xs.insert(0, xs[1])` and `m.try_insert(2, m[1])` are L0512, as any call that
  borrows an argument from what it changes. [Container
  insertion](design.md#container-insertion) says that all of them copy a borrowed place. Decide
  whether the others copy it before they move anything too.
- **A receiver found by a call is not reserved.** `r.xs.append(r.xs.len())` is accepted, since `r.xs`
  is only read until the call starts. `same(inout r).xs.append(same(inout r).xs.len())` is L0511, and
  the same through a call that names a global is L0512. The second call may change what the first
  found, so it is no error to refuse it; a call that is shown to write nothing could be let by.
- **Simplifications found in the review of `provenance_call_walk` (2026-12-25), not made.** One helper could borrow the place an expression names, for
  `prov_borrow_evaluated`, `prov_lend_copied_place`, `prov_handle_call`, `prov_hold_found`, and
  `prov_borrowed_argument`. The `case !removes` of `prov_inout_receiver` is reached by no test, since
  `prov_argument_kind` answers `.Inout_Result` first.
- **A map copies a key it is given.** [Maps](design.md#maps) says that a key is copied on insertion,
  so `m[build()] = 1` and `m.find_or_insert(move(k), 1)` clone the key and drop the original, where
  an element is moved in ([Container insertion](design.md#container-insertion)). For a key that owns
  storage this is an allocation too many. Decide whether a temporary or a `move(k)` transfers.
- **Where a type that is no key is reported.** `b: container.Set(f64) = {};` is L0586 at a line of
  `core/container/set.loke`, with no note that names the use, as the first mention of the map is in
  a member's signature.

## Package and import versioning

Import paths carry no version, and that is decided
([Projects name dependencies, not versions](comments.md#projects-name-dependencies-not-versions)).
The local-directory workflow is implemented; versioned resolution is still a
direction, planned in
[Packages and dependencies](future-plans.md#packages-and-dependencies). Two
choices are needed before extending it:

- **Separate a collection prefix from dependency identity.** Two independent
  libraries can both use `json` for unrelated sources. The flat namespace
  rejects their combination even though those packages share no types; an
  import alias cannot repair it, since it renames the binding after the
  collection prefix has resolved. Conversely, one name naming one directory
  does not prevent the same versioned source being required under two names
  and resolved to two different versions. Choose whether published prefixes
  must be globally canonical, or whether each manifest's aliases map to a
  separate dependency identity used for version selection and deduplication.
  The identity must survive a change of fetch location or a local replacement.
  The current global conflict rule is deliberate, but preserving type identity
  alone does not require unrelated sources to share a global alias namespace.
- **Bound minimum-version selection by compatibility.** If one dependency
  requires `json` 1.4 and another requires 2.0, taking the highest minimum
  chooses 2.0 without establishing that the first dependency can use it.
  [Go's major-version rule](https://go.dev/ref/mod#major-version-suffixes)
  gives incompatible majors distinct module identities; its minimum-only
  requirements assume compatibility within an identity. Decide whether Loke
  rejects mixed incompatible majors or gives them separate identities, and
  define the compatibility boundary for `0.x` and prereleases too. Merely
  staying within one major is insufficient before 1.0: Loke's own
  [Version policy](releasing.md#version-policy) permits breaking minor
  releases. This decision belongs with dependency identity, before the
  versioned manifest syntax is fixed.

## Package documentation

The plan for [what a package tells its users](future-plans.md#package-documentation)
generates it from source, checks it, or runs it. It leaves this open:

- **Allocation.** Whether a call allocates at all is what a caller with an
  arena or a hot loop most wants to know, and the result contract does not
  answer it. It needs its own inferred effect, and then an `inferred:`
  phrasing.

## Owning runtime polymorphism

Borrowed `dyn Interface` views are now defined. Should a later version add an
owning erased value, and if so should it be a language type such as `Box(dyn I)`
or a library owner built over an exposed witness primitive?

A closure that is returned or kept past its frame is a concrete use: a
[capture literal](design.md#capture-literals) and its borrowed
[`dyn proc` view](design.md#borrowed-callable-views) cannot leave the body
that wrote it, so a stored generator, a deferred job, or a thread worker is a
file-scope record written by hand. A scheduler that keeps its jobs in a
queue meets it in its first lines: with one record type for all jobs, each new
kind of job is a variant of a union and an arm of the `switch` that runs it. An
answer for closures also settles how a callable keeps mutable state inside
itself or gives a capture away when called, an `inout` or `move` `call` with a
`dyn mut proc` view beside it, which matter only to one that outlives its scope
([why the literal has neither, and no opaque result type](comments.md#capture-literals)).
Handing one to a thread also waits on [Thread transfer needs a visible
contract](design-review-2026-10-31.md#thread-transfer-needs-a-visible-contract).
`fmt.Writer` and `log.Logger` are not such uses: both lend their sink through
[`dyn mut` views](comments.md#formatting-and-logging-sinks-are-dyn-views).

The proposal must specify allocator identity, alignment, fallible construction,
move, clone, drop, thread-affine destruction, and whether inline small-object
storage changes representation. Borrowed `dyn` intentionally settles none of
those questions and never allocates. The decided
[`Box(T)`](design.md#owned-values) settles them
for a payload whose type is known; `Box(dyn I)` would still need erased clone
and drop, and the payload's size and alignment from the witness.

Note that the witness is currently a mechanism with no user-visible spelling:
the compiler builds one for each `(Interface, Concrete, arguments...)` tuple
reached by a `dyn` conversion, and nothing materializes it as a value. An
earlier draft exposed `witness_of` and a compiler-defined `Witness(...)` type
for exactly this future owner, which meant fixing a layout, a zero value, an
invalid-witness panic rule, and a normative slot-flattening order for a consumer
that did not exist. Whichever way the question above is answered, the primitive
comes back with the owner that needs it.

## Concurrency refinements

The current [memory model](design.md#concurrency-and-the-memory-model) defines
data races, atomics, transfer between threads, and `Shared(T)`. Experience with
a real concurrent runtime should determine whether later versions need
compiler-checked `Send` or `Sync` interfaces, additional atomic orderings, or a
thread-affine owning type for code that wants non-atomic reference counts.

The cost of keeping immutable `string` safe to copy and drop across threads is
treated separately under [Thread-affine strings](future-plans.md#thread-affine-strings).

Two refinements of [Globals while tasks run](design.md#globals-while-tasks-run)
are open, each a relaxation that would reject nothing accepted now:

- **A task's own write of a global.** A task may not write file-scope or
  `static` storage even when no other task and not the parent touches it. The
  parent's side became a reservation; the task's would need the parent's reads
  across the window as well as its writes, each other task's effects, and the
  same spawn's earlier iterations, as an allocator reservation has.
- **Which borrows reserve a global for every task.** A global whose borrow is
  returned, retained, sent, or stored through a carrier is reserved by every
  task, wherever that happens and whether or not a task can find the borrow.
  So a global behind an accessor such as `input :: proc() -> ^Input` stays
  unwritable by the parent in a window. A returned borrow could stop counting
  where every call of the procedure is direct, since its callers then hold a
  loan that names the global; a stored one would need the destinations
  followed.

Higher-level constructs are a separate question: futures or a similar composable
asynchronous result, and language help for reactivity, such as a procedure rerun
when a variable it reads changes. Each needs a use of its own: borrowing across
a join is not one, since [structured
concurrency](design.md#structured-concurrency) already answers it
([reasons](comments.md#tasks-that-borrow-joined-by-their-block)).

## Lent storage whose owners cross threads

A helper lent a queue marks the parameter
[`@(concurrent_regions)`](design.md#concurrent_regions) to send what the queue
holds, and so does one that shares an allocator or a slice of slots among
tasks ([reasons](comments.md#a-parameter-promises-its-regions)). Two questions
about the attribute are open:

- **A provider that declares it accepts concurrent use.** Only the default
  provider does, so the promise is that the default provider backs the
  argument, and a program with a thread-safe provider of its own cannot say so.
  Declaring one would also reopen the rule against `@(allocator_reset)` on the
  same parameter, which costs nothing while no region is both.
- **A large record.** Marking a receiver promises all of its storage, though a
  helper may send from one queue in it. A promise on a field, a record field
  declared to hold only such storage, would narrow that, at the price of
  checking every write to the field. A program whose record holds both a queue
  it sends from and an arena's owners should decide it.

## Following an allocator's failure policy from a library

A procedure that allocates comes in two forms: `try_encode` returns the
`Allocator_Error`, and `encode` follows the allocator's
[failure policy](design.md#allocation-failure). Written over the first, the second
needs a way to hand an error to that policy, and `allocation_failed` is one that
`src/stdlib.odin` gives to five packages by name: `core:fmt`, `core:slice`,
`core:strings`, `core:compress/deflate`, and `core:image/png`. Any other library
writes its allocating steps twice, as `core:compress/zlib` does, and each bundled
package that wants the shorter way is a compiler change.

The question is whether it should be public, in `core:mem` or as a method of
`Allocator`. For it: the language asks every library for the pair, and gives only
its own the means. Against it: a call can apply the policy to an error that this
allocator never gave, and one that is `.Trap` ends the program without unwinding.

## A reporter for panics

Should a program be able to keep a copy of its panic report? The report goes to
standard error alone. A [windowed program](compiler-guide.md#windowed-programs)
started from Explorer has none, so the report of a crash on a user's machine is
lost unless a debugger is attached. A `defer` in `main` cannot stand in: it does
not know that a panic is under way or what it said, and it does not run when
another thread panics or under `-panic=abort`.

**Recommendation:** let the root package name a reporter, as it names its
[providers](design.md#selecting-a-provider):

```loke
@(panic_reporter = "./diagnostics:on_panic")
package main;
```

```loke
package diagnostics;

import "core:fs";
import "core:io";

@(public)
on_panic :: proc(report: string_view) {
	switch (fs.append("crash.log")) {
	case .ok(file):
		out := move(file);
		_ = io.write_all(inout out, report.bytes());
	case .err:
	}
}
```

- **Selection.** The attribute takes a public, non-generic
  `proc(report: string_view)`, at most once, on the root package clause only, so
  an import cannot install one. It is not called a hook, since `hook(...)`
  already declares lifecycle and conversion hooks.
- **When it runs.** On the panicking thread, after the report has reached
  standard error and before anything unwinds, under both
  [strategies](design.md#panic-strategy). A reporter that fails has then lost
  nothing that is written today. After the unwind would be too late: `abort` has
  none, and a cleanup that panics or never returns would take the report with it.
- **What it cannot do.** Resume. When it returns, the panic goes on as it does
  now, so the reasons against [recoverable
  panics](comments.md#recoverable-panics) stand. A panic inside it aborts, as
  one [during unwinding](design.md#panic-during-unwinding) does.
- **What it is given.** The text standard error got: the message, the values
  after it, and the stack trace of a `-g` build. The runtime collects it in a
  static buffer of fixed size, since the panic may be a failed allocation. A long
  message is cut before the trace is, and the cut is marked.
- **Once.** The first thread to panic runs it. Another thread that panics
  meanwhile writes its own report to standard error and waits for the reporter
  to return before it unwinds, or its exit would cut the reporter off. `main`
  returning on another thread still ends the process, as it now ends an unwind.

### What a reporter may touch

A panic may stop a write half-way, and a mutable borrow of a global may be in use
where it strikes. A reporter that read the global would see what the checker
promises no one sees, and counting the reporter's effects at every operation that
can panic would reject ordinary programs. So the reporter gives them up instead:

- neither its [write effect nor its read
  effect](design.md#global-write-effects) may name a file-scope, `static`, or
  `thread_local` variable;
- it may not reach through a carrier stored in one, as a
  [task](design.md#globals-while-tasks-run) may not where the carrier reaches
  mutable state.

The first rule is stricter than a task's, which may read a global that nothing
writes meanwhile. `core:fs` has no variables of its own, so the example passes.
Both effects leave out [`@(synchronized)`](design.md#synchronized) variables,
which is how a reporter gets at a path or a session number chosen at startup.

That exemption also admits `log.error`, whose variables are synchronized, and no
rule here makes it safe. A panic raised inside a sink leaves the sink's lock held
by the panicking thread, and [locking a mutex the thread already
holds](standard-library.md#corethread) never returns: the program would hang
where it now ends. A selected allocator that locks has the same trap. The checker
cannot see which locks are held, so this would be an obligation the reporter's
documentation states: take no lock the program's other code may hold. For the
same reason a panic should not go to the selected logger by itself.

### What it would not report

- **A crash that is no panic**: an access violation in foreign or unchecked code,
  a stack overflow, or an allocator whose policy is
  [`.Trap`](design.md#allocation-failure), which ends the program at once by
  design. A parent that runs the program through
  [`core:process`](standard-library.md#coreprocess) sees the exit status of all of
  these, and standard error if it pipes it.
- **A failure `main` returns.** It is a value, which `main` can log before it
  returns it.
- **Where the panic was, without `-g`.** The report of an index out of range is
  then `loke: panic: index out of range` and nothing else. `-g` adds the trace at
  every `-opt` level, but on Windows the names come from the PDB, which must be
  shipped beside the program. Whether a build without `-g` should name the source
  line is a question of its own, which a reporter would make more pressing.

### Alternatives

- **A procedure installed at run time.** Any import could replace the program's,
  the last one to run would win, and a panic before the call would be missed. The
  [providers](design.md#build-selected-providers) are fixed for the build for the
  same reasons.
- **An attribute naming a file.** `@(panic_log = "crash.log")` would need no
  Loke code to run in a panic, and so none of the rules above. It cannot choose a
  folder the user may write to, add the program's version, or show a dialog. It
  is the fallback if the restriction on globals proves too costly.
- **Nothing.** A parent process already covers more kinds of crash, at the price
  of a second process and of code in every program that wants a report.

### Still to settle

- **Test builds.** Recommended: ignore the attribute, as
  [`@(subsystem)`](design.md#subsystemstring) is ignored. The
  [runner](compiler-guide.md#running-tests) reports a failed test, and a test of the
  reporter can call it.
- **A formatter that panics while the report is written.** It aborts today.
  Recommended: still abort, without calling the reporter, which would otherwise
  run while a value is half printed.
- **The buffer's size.** 16 KiB holds a trace of roughly 300 frames.

Taking it up changes [Panics and unwinding](design.md#panics-and-unwinding),
which says that Loke code cannot observe a panic, and adds the attribute beside
the provider selections. In the compiler it is a third name read by
`src/providers.odin`, an effect check on one procedure, and a copy of the report
kept by [runtime/panic.c](../runtime/panic.c).

## Alias facts for the optimizer

The emitter writes `nonnull` on pointer parameters and nothing else, and a
slice parameter carries no attribute at all. Yet [the one
rule](design.md#capabilities-and-the-one-rule) promises a great deal: while a
borrow is live its root is not written through any other path, and a mutable
borrow excludes every other access. So for the duration of a call:

- a `^mut T`, `inout T`, or `self: ^mut` parameter is the only live path to its
  pointee;
- a `^T` parameter's pointee is written by no one, unless its type reaches a
  [`@(synchronized)`](design.md#synchronized) field, as `Atomic(T)`, `Mutex(T)`,
  and `Monitor(T)` do;
- a `value: T` parameter passed by pointer, which is one over 128 bytes, is
  under the same exclusion unchanged.

The language design review of 2026-10-31 proposed giving the optimizer these
facts, and settled their form. The programs behind each claim are in its
[probes](design-review-2026-10-31.md#probes).

**The form is scoped metadata, not `noalias`.** A `noalias` parameter says that
nothing else reaches the pointee while the procedure runs, the panic call
included. Under the default `unwind` strategy that is false: the runtime runs
every frame's cleanup inside the panic call
([runtime/panic.c](../runtime/panic.c)), so a caller's drop hooks and `defer`s
read its locals while the callee still holds the pointer. LLVM then drops a
store before the panic as dead, and a drop hook prints `0` where
[Panic strategy](design.md#panic-strategy) requires `3`; an `inout` dynamic
array grown before a panic would be freed twice. `!alias.scope` and `!noalias`
metadata on the body's loads and stores say only that those accesses do not
overlap. The panic call carries none, so LLVM still treats it as reading
everything. The metadata also leaves the calling convention alone, so a slice
needs no split into scalar parameters. What it cannot give is what `noalias`
gives across a call: a callee not passed the pointer is still assumed to reach
the pointee. That remainder is all that `-panic=abort` would add, and it is not
worth a second set of optimization semantics.

**No capture attributes.** Escape levels restrict retained borrows, not
observed addresses: a procedure may return whether two pointer arguments are
equal, which LLVM counts as [address
capture](https://llvm.org/docs/LangRef.html#address-capture) though no borrow
survives. Every Loke procedure is `internal`, and LLVM already infers
`readonly` and `captures(none)` where they hold.

**Facts between parameters buy little.** Measured on 2026-11-16 by adding the
metadata by hand and comparing the IR Clang 22 leaves at `-O2`; nothing was
timed, and the `bench/` kernels were not touched:

| Loop | As emitted | With metadata between parameters |
| --- | --- | --- |
| Two slices, `dst[i] = dst[i] +% src[i]` | Vectorized behind the overlap check LLVM inserts | Not run: at most that one check per entry to the loop |
| A record parameter read in the loop | Vectorized: a value up to 4096 bytes was then passed by value | Nothing to gain |
| An `inout` scalar updated beside a slice store | 4 loads and 2 stores per iteration | 2 loads and 2 stores |
| A store through `self.data` beside `self`'s own fields | 5 loads and 2 stores per iteration, not vectorized | No change |

Two things are missing. Hoisting a load above a bounds check needs the pointer
parameter to be `align`ed and `dereferenceable` as well as `nonnull`: with
both, the `inout` scalar is loaded once before the loop, and its store stays in
the loop because the panic must see it. Alone, the two attributes change
nothing. And the last row is the shape most container methods have. Its store
goes through a pointer loaded from `self`, which facts between parameters leave
as one that may alias anything. Only with a further fact, that storage `self`
owns does not overlap `self`, do the loads leave the loop, and then it
vectorizes.

A program already has the fast form with every check kept: copy the scalar
into a local before the loop and write it back after.

Open:

- Is the further fact true, and for which fields? An owning field such as a
  `[dynamic]T`'s storage is a separate allocation. Whether a stored `^mut T`
  or `[]mut T` can point into the record that holds it is for [Values that
  contain borrows](design.md#values-that-contain-borrows) to answer, and
  unchecked code can make either overlap.
- Does it pay? With that fact and the two attributes, measure on the `bench/`
  kernels, on loops whose [overflow
  checks](comments.md#overflow-checks-in-index-arithmetic) do not already keep
  them from vectorizing.
- What unchecked code must then promise. [What is not
  checked](design.md#what-is-not-checked) would have to say that it may not
  make two checked carriers that break the one rule. A cast that only drops
  provenance, as `Channel`'s `queue_of` does, needs no audit, and an access
  through a `rawptr`, a C pointer, or a pointer of unknown provenance gets no
  metadata.
- The metadata turns a borrow the checker wrongly accepts into undefined
  behavior that the optimizer exploits. [known-gaps.md](known-gaps.md#gaps)
  lists none, but three borrow-checker gaps were found and closed on
  2026-12-11, as several were in early November, so it would be emitted behind
  an option until "none known" has held for a while.

## Anonymous unions and their follow-ups (2026-10-18)

What the adopted proposal left open; [comments.md](comments.md#anonymous-unions)
records why it was adopted.

### Combining error sets

A caller that flattens its helpers' errors restates each of their labels and
payload types. In [examples/orders.loke](../examples/orders.loke), `Order_Error`
repeats `parse_order`'s three alternatives and `quote`'s two. Changing a payload
in a helper is a diagnostic at the caller's `or_return`, naming the
alternative, but the fix is a second edit by hand. A spread inside an anonymous
union could splice in another set's alternatives instead:

```text
Line_Error :: (blank: | no_quantity: | quantity: strconv.Parse_Error);
Stock_Error :: (unknown: | short: (wanted: int, have: int));

Order_Error :: (..Line_Error | ..Stock_Error | limit: Limit_Error);
```

The result would be an ordinary anonymous union, spelled out in place, so both
parts widen into it by the existing rule and nothing about widening changes.
Open points:

- **What a spread names.** Only an anonymous union, since a named union's
  variants belong to its declaration, as with widening. Whether a procedure's
  error set can be named without an alias, by something like `error_of(proc)`,
  is a further question.
- **Repeated labels.** Two parts that share a label with the same payload type
  could merge into one alternative, as flattening by hand does. The same label
  with different payload types must be an error.
- **Order.** Spliced alternatives would take their place in the written order,
  which is also the order reflection reports.
- **Generic sets.** `(..$E | limit: Limit_Error)` over a set bound by a
  generic would need a `$` that binds a set of alternatives. A
  [structural pattern](design.md#specialization) binds one payload per label,
  not the rest of a union.
- **Syntax.** `..` in a type is new. It is the variadic spread's punctuation,
  which [union argument expansion](design.md#union-argument-expansion) also
  uses.

The cost is visibility. The caller's full set no longer shows in its signature,
only in hover and documentation, and a helper that adds an alternative grows
every set that spreads it. Each caller's `switch` then fails to compile until it
handles the new label, which is the intended signal. Compare it with restating
the labels in the [representative
programs](#evaluating-on-representative-programs) before deciding.

### Evaluating on representative programs

The code in this repository is mostly the standard library and its tests, so it
cannot show how often a general-purpose program needs these forms. Evaluate each
on programs written for the purpose, with and without each form:

- an application that loads, parses, and serves, with helpers over several
  error domains, for success returns, anonymous unions, and widening;
- an expression interpreter with several tree walks (evaluation, printing, type
  checking) over one node union, for expanded cases;
- an event loop or message handler with one handler set dispatched from
  several sites, for union argument expansion.

Count declarations, propagation and dispatch sites, and lines; check that
error context survives; and compare the diagnostics after adding, renaming,
and removing a variant or a label. Document an idiom in a tutorial only after
it has been compared this way.

## What ordinary programs asked for (2026-12-26)

Fourteen programs of 150 to 500 lines, written from the documentation alone, each met one or more of
these. The entries say which.

### A block as the fallback of `or_else`

[`or_else`](design.md#or_else-expression) takes a value or one exit. A failure that is reported before
it leaves needs both, and the way to write that today inverts the code: the rest of the procedure goes
inside `if (case .some(x) = ...)`, or a `switch` binds the value for the branch after it. A diff tool
(for `cannot read the file`) and a text adventure (for `you see no such thing`) wanted it three times
and moved the message into the helper that failed instead, which is the wrong place for it:

```text
old := read(path) or_else {
	fmt.eprintln("cannot read", path);
	return 2;
};
```

- **For.** The exits are statements in the fallback's position already, so a block that must leave is
  the same rule with more statements in it: it diverges on every path, its cleanups are a block's, and
  it yields no value.
- **Against.** `{` after `or_else` begins a composite literal that takes its type from the payload,
  `count or_else {}`, and that reading must stay. The parser would have to tell the two apart by what
  follows the brace, or the block needs a word before it, as `or_else do { ... }`.
- **Recommendation.** Add it with a word. A brace that means a value or a block depending on its
  contents makes each mistake in one report as the other, which is what the form does now: the block
  above is reported as a literal that cannot be built.

### Comparing with one variant

`found == .none` asks which variant a value holds, and `found == .some(3)` which variant and what is
in it. Neither works everywhere.

- `==` needs [comparable operands](design.md#comparison-operators), so `take() == .none` is `L0355`
  where the payload holds a dynamic array, although no payload would be compared. A test's
  `assert(queue.pop() == .none)` met it. `queue.pop().as(.none) != .none` works and says it badly.
  **Recommendation:** let `==` and `!=` with a bare name of a payloadless variant as one operand need
  no comparable payload. It compares the tags. Nothing accepted now changes, save that a visible
  user-written `==` of the union keeps deciding.
- `found == .some(3)` is `L0385`, since a variant's constructor takes its type from what expects one
  and the operand of `==` is not that, while `.none` there resolves. An interpreter's number test met it.
  **Recommendation:** resolve both by the other operand's type, as an enum member is.

### Asking whether a type is an enum

[`is_union(T)`](design.md#built-in-procedures) says whether a type is a union, and nothing says whether
it is an enum. A reader that fills a record from bytes by reflection wants `when (is_enum(F))` to choose
`F.from_int(n)` for a field. It took whatever was no integer to be an enum instead, so another field is
an error inside the reader and not one that names the field. `type_info_of(F).kind` has the answer, but
only at run time. **Recommendation:** add `is_enum(T)`, true for the types that have
`values` and `from_int` from the compiler.

### A field taken out of a temporary

`return divide(a, b).quotient;` clones the field and then drops the record it came from, and with it the
original. So does a binding or an assignment. `L0507` says so, and offers `.clone()`, which keeps the
cost and silences the warning. What the program wants is a destructuring, `quotient, _ := divide(a, b);`,
which moves. Big integers met it in both of their division operators.

- **For moving it.** Nobody can read the temporary again, a copy hook
  [must preserve the value](comments.md#value-semantic-assignment), and the destructuring already does
  this. It is [last-use transfer](design.md#last-use-transfer) for a place without a name.
- **Against.** A record with a drop hook must stay whole, so it would go on being cloned, and whether
  `f().field` allocates would depend on a declaration elsewhere, as it does for a local now.
- **Recommendation.** Move it, under the exclusions of last-use transfer. Until then the note should
  name the destructuring.

### Messages that name the wrong thing or no way out

None accepts or refuses the wrong program. Each stopped someone who had only the documentation.

| Written | Reported | It should say |
| --- | --- | --- |
| `n := parse(s) or_return;`, a `Result`, in a procedure returning an `Option` | `L0429`: the failure payload cannot be returned as `()` | `or_else return .none` drops the error |
| `found() or_return .none` in the same | `L0429`: takes no failure operand | write `or_return` alone |
| `send.send(names_of(files))`, whose result shares strings of the parameter `files` | `L0726`: backed by a region this procedure received, build it with the default allocator | the parameter's name, and that `@(concurrent_regions)` on it or a copy of the strings answers it; the result is built with the default allocator already |
| `f(x)` with an `f64` for an `f32`; `text = view` | `L0310`: cannot pass `f32` with `f64`; cannot assign `string` with `string_view` | cannot pass an `f64` as `f32`: the sentence reads backwards |
| `a % 2.0` | `L0318`: `%` does not apply | `math.mod` |
| `case .some(.Put):` | `L0426`: a union case names a variant | patterns do not nest; bind the payload and switch on it |
| `x or_else (op = 1, power = 2)` | `L0254`: a record type field has no default value | a record's value is written `{op = 1, power = 2}` |
| `if (key not in m)` | `L0310`, then `L0245` with the right note | only the second |
| `return box(n);` with a local `n` | `L0507`: write `n.clone()` if the copy is intended | also `move(n)`, which is what is nearly always meant |
| `s.as_bytes()`, `items.indexed().reversed()` | `L0363` | `s.bytes()`, `items.reversed().indexed()` |
| `x: field.type = 1;` | `L0306`: `field` is not an imported package | a type position takes a name; bind `F :: field.type;` |
| `x: Place` in `impl Cache($K, $V)`, which declares `Place :: Handle(Link(K, V));` | `L0306`: unknown type `Place` | a type's own members are reached through it; a [parametric alias](design.md#parametric-aliases) beside the `impl`, `Place :: Handle(Link($K, $V));`, is written `Place(K, V)` |
| an unknown name in nested static `foreach` bodies of a generic procedure | one note for each expansion and each instantiation, 28 in one case | the first of each, and how many more |
