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
  `conflicting_holder` on `.Access` and `check_place_loans` on `.Through`, two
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
([rationale](comments.md#provenance-replay-and-precise-publication)). Three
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
  The remaining builds per body, mostly two, differ in callee summaries, in whether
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
  hidden pointer, and two passes over it remain at `-opt=speed` (read in the
  IR on 2026-11-22, Clang 22): the result slot is zeroed on entry, and `return
  out;` copies the local into it. LLVM folds the second temporary of `return
  out;`, and leaves `return Large{...}` no copy. It cannot remove the rest: each
  local's address is published for the unwind, so none is provably unaliased. A
  procedure returning a 5000-byte local through 100 levels of recursion took
  210 ns a call, 42 ms for 200,000, when `x := f();` copied the call's temporary
  too, and the same procedure through an `inout` parameter makes none of the
  passes. Building the local in the result's storage needs a rule for which
  local that is: every `return` names it, and no `or_return` or other exit
  publishes into the slot while it is live. The rule is what is open; until it is
  settled a program has the fast form with an `inout` parameter.
  It costs frame too, as the two live at once and lifetime markers cannot join
  them. Once a callee is inlined, both are in its caller's frame: 78 KB each in
  one of DerpMiner's (2026-12-26).
- **Which block owns a static local under `-g`?** Give two sibling blocks
  their own `n: static int`, initialized to 11 and 22. Stop in each as in
  [the debugger test](../tests/debugger/values.loke). On Windows, CDB's
  `dv /t` lists both values at both stops and `dx n` fails. The PDB has
  distinct addresses. [`debug_variable_global`](../src/emit_llvm_debug.odin)
  gives both declarations the procedure's scope. Try retaining the lexical
  block for each. Check that the active `n` alone resolves, neither resolves
  outside the blocks, and a second call sees the same storage. Preserve the
  [existing coverage](../tests/ll/debug_static_locals.loke) for procedure
  scope, generic instances and `thread_local`.
- **A capture under its source name.** Inside `capture(limit)`, CDB reads
  33 from `self$capture.capture$limit` but cannot bind `limit`. Try exposing
  the name at the captured field's location. With `capture(&limit)`, the
  debugger should show the borrowed value. With `capture(cap = limit)`
  it should find `cap`. Check [nested captures](design.md#capture-literals)
  before hiding the generated receiver.
- **Exits past many pending `defer`s are slow to check.** n of
  `if (x == 1) { return; } defer fmt.println(x);` take 0.2 seconds at 40, 0.7 and 520 MB at 60, and
  1.5 and 1.2 GB at 80 with `-emit-ll` (2026-12-28). The flow graph holds every pending statement
  once for each exit, and after each of those once more the rest of them, for a panic in it: about
  n³/6 walks. Exits that shared one unwind path from a deferred statement would leave n². That path
  would then start from what holds at any of them, so an error in it could name another exit, and
  whether each owner is still live there (`cleanup_reset_dead`) would be joined over them.
  Without `defer`, n managed locals with an exit after each still make n²/2 cleanup events, which
  take 0.7 seconds and 530 MB at 1000. A `Prov_Event` is 664 bytes, most of them empty in a cleanup.
- **A large overload group is slow to call.** Each call checks every member of its group again, so n
  members called n times take 4 seconds and 1 GB at 2000 (2026-12-28), in `form_candidates`,
  `build_candidate`, and `declaration_generic_kind`. Candidates kept by member would leave each call
  its own arguments.
- **An `impl` block of a type that does not resolve sets off more errors.** `impl Stack(T) { ... }`, which
  lacks its `$`, is one error with a note and a correction, and then each use of a method the block
  declares is an `L0363` of its own (2026-12-28). A block whose written type names a known generic
  could leave its members' names with it, so that a use of one stays silent.

## Package and import versioning

Keep versions out of [imports](design.md#import-statement). The
[global prefix rule](comments.md#projects-name-dependencies-not-versions)
works for local overrides but cannot tell whether two requirements refer
to the same dependency. For [versioned projects](future-plans.md#packages-and-dependencies),
try resolving each prefix in the importing project's manifest, then
selecting one revision per dependency across the build. Keep today's
[local projects](compiler-guide.md#projects) working as they do now.

**Who assigns the dependency identity?** Compare a name declared by the
publisher with a canonical source location plus explicit mirror mappings.
Either scheme needs a way to reject competing sources claiming one identity.
A local replacement should retain the identity it replaces. Test both
schemes on an application that depends on `left` and `right`.

| Application and dependency requirements | Proposed result |
| --- | --- |
| `left` and `right` use `json:parse` for unrelated dependencies | Each finds its own package. Reject an ambiguous global `-collection json=…`. |
| `json:parse` and `codec:parse` select the same dependency and package | A value of an exported type from one is assignable to the other. Calls through both names share one counter. |
| The application imports `json:parse` but only `left` requires `json` | Require an explicit binding in the application's versioned manifest. |
| `left` requires at least 1.4.0 and `right` at least 1.7.0 of the same library | On fresh resolution select 1.7.0 if the library promises compatibility across 1.x. |

**Which releases can share an instance?** Take the highest minimum only
within a compatible series. As a starting point, reject 1.x with 2.x and
0.4.x with 0.5.x, showing both requirement chains. Silently loading both
would split types and state. Should a versioned manifest require publishers
to follow [Loke's version policy](releasing.md#version-policy) or declare
their own series? Until prerelease compatibility is defined, consider
allowing a prerelease only when all requirements pin that exact release.

**Which name belongs in a published interface?** With `require store ../db`,
a public procedure that changes state in `store:state` gets the
[inferred line](compiler-guide.md#inferred-lines) ``writes state of `store:state` ``.
Adding `-collection alt=../db` from the project directory makes `-api-check`
fail because the compiler now prints `alt:state`. In a versioned project,
adding a consumer's alias should leave the dependency's interface unchanged.
Its own manifest supplies names for direct dependencies. How should it name
a transitive package whose state it changes through a call?

## Package documentation

Should [inferred lines](compiler-guide.md#inferred-lines) tell a caller
whether a procedure may allocate? The [documentation plan](future-plans.md#package-documentation)
leaves this open. Three small procedures show why the existing facts cannot
answer it.

| Body | What `-api` says today | Allocation |
| --- | --- | --- |
| Return a `move` parameter of type `[dynamic]int` unchanged | The result is backed by the argument's allocator | The transfer allocates nothing |
| Make a local `[dynamic]int` of length `n` and return its length | No inferred line | A positive length requests storage |
| Append to an `inout [dynamic]int` | No inferred line | Growth may request storage |

The [allocator-use effect](design.md#allocators-and-tasks) counts freeing and
resetting too. Using it as the answer would label a procedure that only
drops a buffer as allocating.

**Recommendation.** Try `// inferred: makes no allocation requests` where
the compiler can prove it. Count requests through Loke allocators, including
failed attempts and growth within an arena. Include callees, implicit copies
and cleanup. Exclude evaluation of arguments by the caller.

Silence would still mean unknown. The [existing lines](comments.md#inferred-facts-are-shown-not-promised)
can omit the effects of a callback or a target-specific branch. A claim
that a call makes no requests needs proof for every possible callback it
invokes and every target. Compare the results with the documented
[non-allocating string queries](standard-library.md#non-allocating-queries)
and with the three cases above. If useful answers depend on the target or
a particular instantiation, show them in hover for that call and keep them
out of the shared interface file.

## Owning runtime polymorphism

Can a queue keep jobs of unrelated types after the procedure that submitted
them returns? A closed set uses a union. Each new job then needs a variant
and a dispatch arm. The case for erasure is a queue that accepts a new job
from another package without editing the queue.

A [capture literal](design.md#capture-literals) has no type a signature can
name. A [callable view](design.md#borrowed-callable-views) of that literal
borrows it, and [boxing a view](comments.md#owning-type-erasure) keeps the
borrow. A named record works today for a single job type. `fmt.Writer` and
`log.Logger` only [lend their sinks](comments.md#formatting-and-logging-sinks-are-dyn-views).

**Recommendation.** Test a separate move-only owner with a queue on one
thread. Take the concrete job by value before erasure. Keep the witness
private. Require these cases before choosing syntax.

- Enqueue two different jobs, one carrying a move-only resource. Run one
  and cancel the other. Each payload drops exactly once, including on an
  unwinding panic. No erased clone is needed.
- Allocate storage at the concrete type's alignment and keep its allocator
  across moves. Follow [`try_box` and `box`](design.md#owned-values).
  On allocation failure, drop the moved input once in the fallible form.
  The ordinary form follows the allocator's policy.
- A job that owns its captures can leave their defining scope only if its
  [regions](design.md#allocator-regions-and-region-provenance) outlive the
  job. Reject a capture of `&local` that would escape. A view lent by
  the owner must end before a move or drop.

Which jobs need a different receiver mode? A queue can remove a job, call
it through a borrow and drop it. A generator that updates its own state
needs mutable access. A job that gives a capture away needs to consume it.
Compare those cases before extending [callable views](design.md#borrowed-callable-views).
[Thread transfer](design.md#cross_thread) is a separate test. Erasure must
preserve the checks on thread affinity, borrows and allocator regions even
when the concrete type is hidden at the send.

## Concurrency refinements

Keep the [inferred task checks](comments.md#tasks-that-borrow-joined-by-their-block).
`Send` and `Sync` bounds alone could not tell two arrays of the same type
backed by different allocators apart. A resource tied to its creating thread can declare
[`@(thread_affine)`](design.md#thread_affine). The cost of atomic reference
counts is tracked under [Thread-affine strings](future-plans.md#thread-affine-strings).

Of the two proposed changes to [Globals while tasks run](design.md#globals-while-tasks-run),
try narrowing the reservation for returned borrows first.

**A returned borrow that dies before a spawn.** A direct accessor makes
`input` reserved by every task. Even with an empty `idle`, the write gets
`L0731`.

```loke
input: int;
get :: proc() -> ^int { return &input; }
idle :: proc() {}

main :: proc() {
	assert(get()^ == 0);
	parallel {
		spawn idle();
		input = 1;
	}
}
```

Try dropping that reservation only when every use of the accessor is a
direct call and every result is consumed locally before any task can
overlap its use. Keep the ordinary loan checks. A direct call alone proves
too little. With `input: [1]int` and an accessor returning `input[:]`,
`saved = get();` can leave a slice in a global. A worker reading `saved[0]`
never names `input`. A parent write to `input[0]` must still fail, as must one racing a
borrow handed to a task. Keep the reservation for indirect calls, further
returns and any destination the checker loses track of.

**A task writing a global.** Keep the restriction for now. A task producing
a value can return it to the parent, which publishes it after the join.
Allowing the write inside the task would require checking the parent's
reads as well as writes, other tasks, earlier loop iterations and exit
cleanup. First find a use where publication after the join is too late and
[explicit synchronization](design.md#synchronized) is unsuitable.

Revisit additional [atomic orderings](design.md#concurrency-and-the-memory-model)
with an algorithm the existing orders cannot express efficiently. Futures
and procedures rerun when their inputs change each need a workload beyond
[borrowing until a join](design.md#task-borrows-and-the-join).

## Lent storage whose owners cross threads

[`@(concurrent_regions)`](design.md#concurrent_regions) lets a helper send
items from a queue it borrows. Two limits are worth distinguishing.

**A helper that needs the rest of the record.** Suppose `state.queue`
uses the default provider and `state.scratch` uses a local arena.
[Lending just the queue](comments.md#a-parameter-promises-its-regions)
works where the caller built `state`. In a wrapper taking `state: inout State`,
`drain(inout state.queue)` fails with `L0758` because the wrapper has no
promise about the queue. Marking `state` rejects the original caller.

Passing `inout state.queue, inout state.scratch` separately works when
only the queue parameter is marked. If real wrappers need the whole record,
consider a promise on one field **at the call**.
Check the incoming queue and its elements, reject an arena-backed item,
and keep tracking later writes. Replacing the queue inside the helper
must never give its new contents the incoming promise.

**Another concurrent provider.** A process-wide provider can already be
[selected as the default](design.md#selecting-a-provider) and must accept
concurrent use. What program needs two such providers at once? Before
adding a declaration, show how the compiler would recognize a second
provider through copied handles and owners. Keep reset separate. Concurrent
allocation and freeing say nothing about whether [`free_all`](design.md#allocator-regions-and-region-provenance)
can invalidate every outstanding allocation while a worker is running.

## A reporter for panics

Should a program be able to keep a copy of its panic report? The runtime writes
the report to standard error. A [windowed program](compiler-guide.md#windowed-programs)
started from Explorer has none, so the report goes to an attached debugger or
is lost. A `defer` in `main` cannot tell whether a panic is under way or what
it said. It does not run when another thread panics or under `-panic=abort`.

**Recommendation.** Let the root package of an executable select one procedure
to receive a best-effort copy of the panic report. Returning from the reporter
lets the panic continue. It never [resumes the program](comments.md#recoverable-panics).

```loke
@(panic_reporter = "./diagnostics:on_panic")
package main;
```

```loke
package diagnostics;

import "core:fs";

@(public)
on_panic :: proc(report: []u8) {
	_ = fs.append_bytes("crash.log", report);
}
```

As with [providers](design.md#selecting-a-provider), only the root package
may select a reporter, at most once across all its files. Resolve the path
like an import in that file. The named package becomes a dependency, and the
target must be a public, non-generic Loke procedure with the signature above.
[Test and object builds](design.md#build-modes) ignore the selection, leaving
reporting to the [runner](compiler-guide.md#running-tests) or host. A test can
call the procedure directly.

### When the reporter runs

With no reporter selected, nothing changes. Otherwise, even during startup,
the runtime follows these steps.

1. Before formatting any values, each panicking thread makes one atomic
   attempt to claim the report buffer and [stack trace](../runtime/trace.c)
   together. The first thread to succeed keeps both for the life of the process.
2. That thread writes the usual diagnostic and collects a copy as it goes.
   After attempting the write and flush, even if there is no standard error,
   it calls the reporter on the same thread, before any panic cleanup.
3. When the reporter returns, the selected [panic strategy](design.md#panic-strategy)
   continues. Under `unwind` the thread runs its pending cleanup. Under `abort`
   the process terminates without unwinding. A second panic on the same thread
   while formatting, reporting or [unwinding](design.md#panic-during-unwinding)
   aborts immediately. A formatter that panics leaves no complete report to
   deliver.

Other threads that panic still print their own messages and follow the selected
strategy. They never use the buffer, call the reporter or wait for it. If the
reporter joined a worker that panicked, making the worker wait for the reporter
would deadlock. A concurrent exit can therefore cut reporting short, even
before the call. The runtime calls the reporter **at most once** per process.

### What the report contains

The slice borrows the buffer for the call. It contains the `loke: panic: `
prefix, message, formatted arguments, newline and any trace available with
`-g`, in that order. Copy the bytes sent to the panic writer, before any
[debugger conversion](../runtime/fail.c). A [formatter](standard-library.md#printed-forms)
can write a lone `0xff` or an embedded zero. A [`string_view`](design.md#string-views)
would require valid UTF-8. [`fs.append_bytes`](standard-library.md#whole-file-convenience)
can keep either byte unchanged.

A formatter's separate call to `fmt.eprintln`, another thread's output and the
final `loke: panicked` line fall outside the report. The last line is written
after cleanup. Format each value once, since a formatter can have side effects.

Cap the copy at 16 KiB in static storage so capture needs no allocation. Leave
the ordinary diagnostic intact. If the copy overflows, keep the first 1 KiB of
the message and arguments (or all if shorter), then as many whole trace lines
as fit, newest first. Spend any space left on more of the message. Count the
prefix, newlines and a `[truncated]` marker at each cut against the limit.
Keep the original order in the delivered slice. A cut may split a UTF-8 sequence.

### What a reporter may touch

Require empty [read, write and reach effects](design.md#inferred-effects)
on file-scope, `static` and `thread_local` variables, including
[`@(synchronized)`](design.md#synchronized) ones. Check the reporter once,
including indirect calls and implicit hooks. This rules out access through
stored pointers and views too. The reporter can use its argument,
locals and constants, including a path chosen with
[`build_config`](design.md#build-configuration).

A panic can interrupt a write or a mutable borrow. Even a synchronized array
can have a live pointer `p := &items[0]` that a pending `defer` will read.
A reporter that clears and shrinks the array could free the element before
cleanup. An [ordinary call](design.md#global-write-effects) there is rejected.
Checking the reporter avoids adding a possible call at every panic site.

These checks cannot guarantee progress. Keep the reporter independent of
application locks, worker threads, the selected logger and any allocator that
may already be busy. A panic can happen inside any of them, even during
[provider initialization](design.md#provider-initialization). File I/O can
block or fail. The example deliberately ignores a failed append.
[Foreign and unchecked code](design.md#what-is-not-checked) must uphold the
same restrictions.

### What it would not report

- An access violation, stack overflow or allocator
  [`.Trap`](design.md#allocation-failure) bypasses panic reporting.
- A failure returned by `main` is a value the program can log itself.
  A [compile-time panic](design.md#panics-and-unwinding) is a compiler diagnostic.
- Without `-g` there is no trace. Even with it, symbolization can fail, for
  instance when the Windows PDB is missing.

### Alternatives

- **Install a procedure at run time.** An import could replace the program's
  choice, and a panic during startup could precede installation.
- **Name a file in the attribute.** A runtime append would avoid running
  application code during a panic. It would also fix the destination and
  leave no place to add a build identifier or show a dialog.
- **Run a parent process.** A parent using
  [`core:process`](standard-library.md#coreprocess) can pipe standard error
  and observe the exit status even for crashes outside the panic path.

### Still to settle

Would programs need a directory or session identifier chosen at startup?
If so, consider a bounded copy of that information owned by the runtime.
The reporter should never borrow live application state to get it.

Adoption would change [Panics and unwinding](design.md#panics-and-unwinding),
which currently rules out observing a panic, and add the attribute beside
the provider selections. The compiler would [resolve the name](../src/providers.odin),
check effects and send [formatted arguments](../src/emit_llvm_format.odin)
through the [runtime's panic writer](../runtime/panic.c).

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

Copying the scalar into a local and writing it back after the loop is an
option only when no one needs the intermediate stores. For example, start
an `inout` total at zero and sum three elements of a two-element slice
holding 1 and 2. The third access panics. During [unwinding](design.md#panic-strategy)
the caller's `defer` prints 3 with direct updates and 0 with a local.
Use the direct version as a regression test for any optimization.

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
- Keep any experiment opt-in. Two arguments may still lead to the same mutable
  carrier: `compare(&r, &r)` is legal, and only [what the callee does with the
  two](comments.md#a-read-only-pointer-given-twice-is-checked-in-the-callee)
  is checked. For each proposed fact, show which accesses it covers and why that
  case cannot receive a false alias guarantee. Leave accesses without that
  proof unannotated.

## Anonymous unions and their follow-ups (2026-10-18)

The rationale for [anonymous unions](comments.md#anonymous-unions) and
the decision to keep [error sets explicit](comments.md#combining-error-sets)
are in the design notes.

### Evaluating on representative programs

[The orders example](../examples/orders.loke) compares two ways of
propagating errors. `place` widens the errors from `parse_order` and
`quote` into a flat set. `total_or_first_error` wraps that set under
`.order`. Changing a copy of the example gave these results.

| Change | Result |
| --- | --- |
| Add `too_long:` to the parser's result | `L0429` at the first `or_return` in `place` names the missing label |
| Swap `blank:` and `no_quantity:` in that result | The same output. `Order_Error` keeps its own order |
| Remove `blank:` and the branch that returns it | Still compiles. The caller can keep a wider set. The blank line now reports a missing quantity |
| Wrap both helper sets under `.line` and `.stock` | Two wrapping labels replace five repeated alternatives. The reporter needs two inner switches. All nine order messages and the total of 24 stay the same. The printed batch error now includes `.order(.stock(.short(...)))` |

The example has one caller combining the sets. Try the same comparison
with several callers in an application that loads, parses and serves
data. Count the call sites and handlers that change when one helper
gains an error. Check which reports still identify the failing operation.

Two dispatch comparisons remain.

- In an interpreter, compare explicit cases with [expanded cases](design.md#per-variant-switch-cases)
  across evaluation, printing and type checking. Add a node and check
  which walks need new behavior and which accept it silently.
- In an event loop with several dispatch sites, compare a shared `switch`
  with [union argument expansion](design.md#union-argument-expansion).
  Rename a variant and count the handlers and sites that need edits.

Compare declarations, propagation and dispatch sites, lines and diagnostics
before choosing which idioms to teach.

## What ordinary programs asked for (2026-12-26)

Fourteen programs of 150 to 500 lines, written from the documentation alone,
turned up these questions. The binary reader's question about
[testing for an enum](comments.md#testing-for-an-enum) has an answer using
an interface.

### A block as the fallback of `or_else`

A diff tool and a text adventure needed to print a message and leave on
failure at three sites. Both pushed the message down into the operation
that failed. For a return, the caller can already own the diagnostic and
keep the success path flat with [`or_else return`](design.md#or_else-expression).

```loke
cannot_read :: proc(path: string_view) -> int {
	fmt.eprintln("cannot read", path);
	return 2;
}

// In the command that chooses the exit status
old := read(path) or_else return cannot_read(path);
```

A helper cannot `continue` or `break` its caller's loop. Does reporting
before a loop exit recur often enough to justify a block? Compare those
sites with [`if (case ...)`](design.md#conditional-patterns) first. Where the
message needs the failure payload, a `switch` already binds it. A temporary's
error is [dropped before the fallback](design.md#operator-ownership).

**Recommendation.** Keep the single exit for now. Both proposed spellings
already have a meaning. `x or_else {}` supplies a composite literal, and
`x or_else do {}` does too when `do` names a struct. [`do` is a legal
identifier](grammar.md#keywords). Reconsider a block with a loop example
and a spelling that preserves both expressions. Every path through the
block would have to leave the expression, with ordinary scope cleanup.

## A default in a written procedure type

`F :: proc(a: int = "x") -> int;` is accepted. [Defaults are declaration
metadata](design.md#calling-conventions), and a call through a
procedure value supplies every argument, so one written in a type can have no
effect; `lokec` does not even check its value. Refusing it, as a mistake about
what the type says, looks better than checking an expression nobody evaluates,
but the spec says neither. The compiler in Loke marks such a type as not ported
until this is decided.

## LokeScript and the host API

The [LokeScript proposal](LokeScript.md#goal) starts with ordinary Loke
packages and a host that checks each decision. The
[native trial](LokeScript.md#what-the-native-trial-showed) covered one
stateless choice. These questions remain open.

- **Audience.** Can a new author change the ship tactic, keep a history
  and diagnose a rejected order using only the supplied package and
  examples? Compare the same work in Lua. Which difficulties come from
  ownership, which from the API and which from the edit cycle?
- **Interaction.** In the [two-launch example](LokeScript.md#when-a-mod-changes-the-world),
  how often must a mod see the result of one order before issuing the
  next? When would a bounded query be simpler or cheaper than another
  snapshot? What can a failed call leave behind?
- **State.** Can a [state record](LokeScript.md#state-and-reloading)
  cover realistic mods, or do they need a persistent heap? Who migrates a
  saved record when either the host API or the mod changes? What happens
  when several mods choose the same resource in one tick?
- **Lockstep.** If peers run the same mod, how do they agree on input
  order, randomness, numerical results and budget exhaustion?
  [WebAssembly](future-plans.md#more-platforms) leaves some NaN bits to
  the engine. A wall-clock timeout can also give peers different answers.
  Compare replaying validated orders from one authority with running
  every mod independently on every peer.
