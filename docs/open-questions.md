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
- **Region facts are searched one by one.** Storing a region at a path compares
  it with every path its storage already has (`prov_add_region_content`), so the
  work is quadratic in the paths a call leaves. In a game that passes its whole
  state to most calls this is 4% of the check; in a generated program whose calls
  leave 1500 paths in one parameter, it is 80% of 3 seconds (2026-12-26). An
  index by path would fix it, and must keep the entries' order and that an entry
  copied from deeper is covered (`prov_region_content_covers`).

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
- **Which occurrence stopped rename?** The [server](../lsp/rename.odin)
  can resolve the selected declaration yet find the same spelling with
  no binding elsewhere. Keep the refusal. Report the blocking file, line
  and column, for example “Cannot rename `twice`. The compiler could not
  resolve `twice` at `lib.loke:4:48`.” Name a cause only if the compiler
  recorded it. For a confirmed shorthand capture, suggest
  `capture(limit = limit)` so the two names can change independently.
  The [rename tests](../lsp/server_test.odin) accept the phrase “a capture
  named after its local” even when it comes from the generic list. Check
  that an inactive `when` and an unused generic get no capture advice.
  Put two occurrences on one line and check that the location picks the
  unresolved one. A refusal in any root must leave every file untouched.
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
- **Simplifications found in the review of `provenance_call_walk` (2026-12-25), not made.** One helper could borrow the place an expression names, for
  `prov_borrow_evaluated`, `prov_lend_copied_place`, `prov_handle_call`, `prov_hold_found`, and
  `prov_borrowed_argument`. The `case !removes` of `prov_inout_receiver` is reached by no test, since
  `prov_argument_kind` answers `.Inout_Result` first.
- **Where an invalid map key is reported.** `b: container.Set(f64) = {};`
  reports `L0586` in the signature of `Set.try_init`, even when the program
  never calls it. The explanation about NaN is useful. The missing part
  is the location of `Set(f64)` in the caller. Reuse the
  [instantiation notes](../src/generic.odin) when checking member signatures.
  Keep the original error at the map and point back to the first use that
  required that instance. Check a nested generic as well as a direct use.
  [Key checking](../src/hash.odin) reports a bad key type once, so a later
  use cannot supply a missing note. A direct `map[f64]int` needs no extra note.

### Inserting an element back into its container

With `[dynamic]int` elements, these operations all ask for a
[copy](design.md#container-insertion). With `int` elements all are accepted.

| Operation | With a managed array as the element |
| --- | --- |
| `xs.append(xs[0])`, `xs.try_append(xs[0])` | Accepted |
| `xs.insert(0, xs[1])`, `xs.try_insert(0, xs[1])` | `L0512` |
| `m[3] = m[1]` | Accepted |
| `m.try_insert(2, m[1])`, `m.find_or_insert(2, m[1])`, `m.try_find_or_insert(2, m[1])` | `L0512` |

The rejected calls keep a [borrow](design.md#weakening-and-reborrows)
of the source slot while the receiver needs exclusive access. An explicit
copy ends that borrow. Use the container's allocator and keep allocation
failure recoverable in the fallible form.

```loke
xs.insert(0, xs[1].clone(xs.allocator()));

value := m[1].try_clone(m.allocator()) or_return;
m.try_insert(2, move(value)) or_return;
```

The second form can currently [copy the moved value again](known-gaps.md#fallible-insertion-copies-an-owned-element).
Fix that before comparing costs. Also check that an independent copy
[loses the old backing region](known-gaps.md#a-container-keeps-the-source-region-of-an-element-it-cloned).

**Recommendation.** Investigate direct built-in insertions first. The
[array runtime](../runtime/container.c) already fills the last slot
before shifting elements, and [`try_insert`](../src/emit_llvm_containers.odin)
prepares the value before changing the map. Can the checker end just the
source slot's borrow at that copy? Keep checking any borrows *inside* the
copy, and keep rejecting [a spread of the receiver](../tests/err/reserved_call_loans.loke).
Test growth, overwriting the source entry, a failing copy hook and a
failed allocation. Failure must leave the container unchanged.

Treat `find_or_insert` separately. Counting hooks on a borrowed value
showed one clone on a miss and none on a hit. A moved value on a hit
dropped once. Eagerly cloning the borrowed value could make a hit fail
for lack of memory. Preserve that distinction.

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

## Following an allocator's failure policy from a library

A library with [paired operations](standard-library.md#errors-are-values)
can write `try_encode` once if `encode` can hand the error to the allocator's
[failure policy](design.md#allocation-failure). Today [the compiler](../src/stdlib.odin)
gives a private `allocation_failed` to `base:runtime` and five core packages.
A third-party library cannot do the same. A plain `panic` loses both the
requested size in the standard report and the distinction between `.Panic`
and `.Trap`.

**Recommendation.** Expose `mem.allocation_failed(error, allocator)` as a
[diverging](design.md#diverging-procedures) operation in
[`core:mem`](standard-library.md#coremem). Keep the existing argument
order. Require the allocator even when it is the default.

```text
encode :: proc(input: []u8, a: Allocator) -> [dynamic]u8 {
	switch (try_encode(input, a)) {
	case .ok(bytes): return bytes;
	case .err(e):    mem.allocation_failed(e, a);
	}
}
```

The [switch consumes the result](design.md#switch-ownership), so success
transfers the buffer. On failure the error supplies the request size and
`a` supplies the policy. An [`_into` wrapper](../core/compress/zlib/api.loki)
can get the destination's allocator from [`out.allocator()`](design.md#dynamic-arrays).

The unresolved risk is blaming the wrong allocator. An `Allocator_Error`
has no provider identity. A wrapper with separate scratch and output
allocators must keep the failing handle alongside the error or handle it
at the failing step. Once both paths have returned the same error type,
the wrapper cannot recover the handle. A generic `must(result)` has the
[same limitation](comments.md#a-container-keeps-its-optry_op-pair).

Before adoption, try converting the compression wrappers and a package
outside `core`. Check the [reported size and unwind](../tests/trap/strings_copy_panic_policy.loke),
[immediate termination under `.Trap`](../tests/trap/shared_trap_policy.loke)
and [a failure with no request](../tests/trap/allocation_report_unrequested.loke).
Decide explicitly whether a zero error, which ordinarily means no failure,
should follow the [runtime's existing unsized path](../runtime/alloc.c).
The call must diverge in either case.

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
- Keep any experiment opt-in. The checker still accepts
  [two paths to the same mutable carrier](known-gaps.md#two-arguments-may-lead-to-one-mutable-carrier-through-read-only-pointers)
  and [a copy hook that invalidates a live view](known-gaps.md#a-written-copy-hook-may-write-through-a-mutable-borrow-while-a-view-of-it-is-in-use).
  For each proposed fact, show which accesses it covers and why neither
  case can receive a false alias guarantee. Leave accesses without that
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

### Comparing with one variant

An interpreter wanted `found == .some(3)` for a number test. With
`found: Option(int)`, `found == .none` works, but `.some(3)` gets `L0385`
asking for an enum type. Writing `found == Option(int).some(3)` works.
The question is where the [variant construction](design.md#constructing-a-variant)
gets its type. [Testing a tag alone](comments.md#testing-a-union-tag) is a
separate operation.

**Recommendation.** For `==` and `!=`, let a direct `.name(payload)` on
either side take its union type from the independently typed operand, as
a bare `.name` does. Check the payload against the selected variant. Then
apply ordinary [comparison](design.md#comparison-operators) and
[overload](design.md#operator-declarations) rules. Try these cases before
adopting the change.

- `found == .some(3)` and `.some(3) != found` behave like the qualified
  constructions, including left-to-right evaluation when both sides call
  procedures. Inferring from the right must never run it first.
- `.some(3) == .none` has no source for the union type. Ask for a qualified
  variant on one side. For `Option(int)`, a bare `.some` still needs its payload.
- With `found: Option(u8)`, reject `.some(256)` at the argument. With
  `found: Option([dynamic]int)`, constructing the right type still leaves
  the operands incomparable.

### A field taken out of a temporary

Both big-integer division operators drew [`L0507`](compiler-guide.md#copy-cost-diagnostics)
on a return like `return divide(a, b).quotient;`. The note suggests
`.clone()`, which keeps the cost. Keep [field selection and transfer
distinct](comments.md#taking-one-field-from-a-temporary). Can the warning
show the cheaper spelling when it is legal?

**Recommendation.** Start with a direct return of one field of a temporary
record. Show `quotient, _ := divide(a, b);` followed by `return quotient;`
only when [consuming destructuring](design.md#destructuring) is available
and the transferred field can escape. Use the actual field position and
a fresh binding. A single binding takes the whole record, a private sibling
can rule out destructuring, and either a custom copy or a custom drop hook
on the record rules out taking it apart. Keep the clone advice when a move
would return storage from a [local arena](known-gaps.md#returning-a-cloned-field-keeps-the-temporarys-region).

### Messages that name the wrong thing or no way out

#### Propagating a failure

For a bare `or_return`, `L0429` describes a missing payload as a conversion
to or from `()`. With an explicit operand it says the result takes none.
Use the two [failure variants](design.md#the-failure-operand) to suggest
a valid way to return.

| Source and enclosing result | Suggested note |
| --- | --- |
| `parse() or_return` or `parse() or_return .none` from `Result(int, E)` into `Option(int)` | `.none` carries no error. To discard the error, write `parse() or_else return .none`. |
| `found() or_return .none` from one `Option` into another | Both failures carry nothing. Write `found() or_return`. |
| `found() or_return` from `Option(int)` into `Result(int, E)` | `.none` supplies no error. Give `or_return` a replacement of type `E`. |

Use the declared failure name, such as `.missing` in a user union.
`Result(int, Unit)` still carries an error. When both sides carry errors,
keep the existing type and missing-label notes. For a larger expression,
show `(parse() or_else return .none) + 1`. Without the parentheses
[`return` takes the addition](design.md#or_else-expression).

#### Recognizing a likely spelling

These inputs were rejected correctly. Try the hints below alongside the
cases where the same advice would mislead.

| Input | Suggested diagnostic and cases to check |
| --- | --- |
| `if (key not in m)` | At `not`, give `L0245` with `if (!(key in m))`. Suppress the `L0355` from checking an integer `key` alone. Keep `if (not in m)` valid when `not` names a key. |
| `case .some(.Put):` | Have `L0426` explain that [union cases](design.md#inspecting-a-union) cannot nest. For an enum payload, show `case .some(op):` and test `op == .Put` inside. Keep valid record bindings such as `.pair(x, y)`. |
| `x or_else (op = 1, power = 2)` | Give one `L0254` pointing to `{op = 1, power = 2}` in this value position. Keep the existing default-value error in an [anonymous record type](design.md#anonymous-records) such as `(op: int = 1, power: int = 2)`. |
| `x: field.type = 1;` | If `field` is a [`meta.Field`](design.md#compile-time-reflection), suggest `F :: field.type;` then `x: F = 1;` where the initializer fits. Keep the `L0306` import hint for an unresolved package. |
| `s.as_bytes()` | For text, have `L0363` suggest [`s.bytes()`](design.md#string-type) and say it borrows read-only bytes. Include string literals. |
| `items.indexed().reversed()` | Have `L0363` explain why the indexed view is forward-only. Offer [numbering from the other end](comments.md#reversing-and-numbering-a-traversal) only if the underlying source can reverse. |

Test the membership hint with a map containing both Boolean keys.
`!(key in m)` is false for either key, while `!key in m`
[tests the opposite key](design.md#operator-precedence) and is true for both.

For `a % 2.0`, `L0318` can name [`core:math`](standard-library.md#coremath)
when the operand types select a procedure. Use `mod` for `f64` and
`mod_f32` for `f32`, respecting any import alias. Neither signature takes
`f16`. Avoid guessing a precision for two untyped constants. Mixed
`f32` and `f64` already get the more specific `L0354`.

#### Other messages

| Written | Reported | It should say |
| --- | --- | --- |
| `send.send(names_of(files))`, whose result shares strings of the parameter `files` | `L0726`: backed by a region this procedure received, build it with the default allocator | the parameter's name, and that `@(concurrent_regions)` on it or a copy of the strings answers it; the result is built with the default allocator already |
| `f(x)` with an `f64` for an `f32`, or `text = view` | `L0310` names the destination first in “cannot pass `f32` with `f64`” | “cannot pass `f64` as `f32`” and “cannot assign `string_view` to `string`”. Check parallel assignment too. Preserve conversion and overload notes. |
| `return box(n);` with an owned local `n` | `L0507` suggests `n.clone()` | Also suggest `return box(move(n));` when transfer is legal. Check for a deferred read, a live borrow or a region that ends on return |
| `x: Place` in `impl Cache($K, $V)`, which declares `Place :: Handle(Link(K, V));` | `L0306`: unknown type `Place` | a type's own members are reached through it; a [parametric alias](design.md#parametric-aliases) beside the `impl`, `Place :: Handle(Link($K, $V));`, is written `Place(K, V)` |
