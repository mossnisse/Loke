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

## Borrowed method values

A `self: ^` method used as a value has a procedure type of its own, a borrowed
`Type` where a free procedure's is a `^Type`, though
[Receiver forms](design.md#receiver-forms) gives both the type
`proc(self: ^Type) -> Result`: the [gap](known-gaps.md#a-borrowed-method-and-its-pointer-signature-have-different-identities)
found by the 2026-12-12 [review](source-reviews/semantic.md#a-borrowed-method-and-its-pointer-signature-get-different-types).
The same section lets a call through the stored method take the value or its
address, and only the separate type carries that today, through copies, arrays
and generic parameters. Which gives way?

- **One type, address written.** The method's value has the pointer signature,
  and a call through it is written `method(&value)`, as through any
  `proc(^Type)`. Simplest, and a break: `callback(value)` stops compiling.
- **One type, the form kept by the binding.** `method := Type.method` marks the
  variable, whose calls take either form. A copy, an element or a generic
  parameter does not, unless the mark is given rules for each.
- **Two types, said so.** The specification names the method's type as one that
  converts to the pointer signature, prints differently, and is told apart by
  `type_of`. No program changes; the diagnostic stops printing one type twice.

## Source selection rounds

The 2026-12-12 [review](source-reviews/select.md#structure-and-cost) of file-scope
selection proposes collecting the pending conditions while the selected items
are flattened and reusing that list, and the pending-name maps, within a
round, where each round now walks a file's items three times and allocates the
maps anew. A chain that exposes one declaration a round pays that
quadratically. Nothing was measured; do it with a `perf.ps1` case that shows
the rounds costing something.

## Text, thread analysis and package trees

- **Text constructors.** The [constructor review](source-reviews/text.md#structure-and-cost)
  found three places that recognize the same names. Resolve each operation
  once and share the argument check for runes and bytes. Preserve the
  separate rules for method receivers and implicit argument conversions.
- **Thread summaries.** [Call collection](source-reviews/thread_summaries.md#structure-and-cost)
  clones call parts that already live long enough. Remove that copy first.
  Procedures without callbacks also maintain two matching sets of effects.
  Measure the benefit of sharing them before changing the worklist.
- **Tree memory use.** [Interface generation](source-reviews/tree.md#interface-generation-retains-memory-across-packages)
  retained 15 allocations per small package in a Windows tracking build.
  Scope the interface writer's scratch space to one package, keeping it
  alive through reporting.

## Type identities, records and unions

- **Metadata traversal.** When values are printed, a map's parts are requested
  twice, once as its metadata and once as its components. The
  [typeid review](source-reviews/typeid.md#simplify-metadata-traversal) would
  request the components alone, which asks for the key before the value.
  Check that no `typeid` changes before taking it.
- **Union constants.** Which [payloads](source-reviews/union.md#separate-constant-folding-from-storage-layout)
  must wait for evaluation even when the emitter can represent them? A text
  or SIMD payload is constructed when the program runs, or by the evaluator
  for a constant, where a number's is folded while checking; neither is
  rejected.

## Variadic lending

- **Checked spreads.** Which consumers of a [checked spread](source-reviews/variadic_lend.md#use-the-checked-spread-type-after-argument-checking)
  can read the selected slice type directly? Provenance and the emitter select
  it again, at two assignability checks and a slice lookup for each spread.
  Keep conversion checks during ranking, and where an argument check may have
  failed.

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

## Package and import versioning

Should import paths encode package versions? The current version leaves
dependency versions to the build system or package manager. A future package
design may need reproducible version selection without making source imports
depend on a particular registry.

What is decided, and why, is in
[Projects name dependencies, not versions](comments.md#projects-name-dependencies-not-versions)
and [Every file names its package](comments.md#every-file-names-its-package).

### Before versioned sources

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

## Callable records, procedures, and closures

A record with a `call` method is the callable convention: `x(args)` calls it
([Calling a value](design.md#calling-a-value)),
[`Callable`](standard-library.md#standard-interface-catalogue) lets one generic
signature accept a procedure or such a record, a
[capture literal](design.md#capture-literals) declares the record from a
clause, and a [`dyn proc` view](design.md#borrowed-callable-views) erases
either. Their rationale is in [comments.md](comments.md#capture-literals) and
[comments.md "Borrowed callable views"](comments.md#borrowed-callable-views).
What stays open follows.

A callable that outlives its creation scope is a separate ownership question.
`fmt.Writer` and `log.Logger` do not establish a need for one: a formatter lends
its sink for the call, and a logger lends process-lifetime storage, both through
[`dyn mut` views](comments.md#formatting-and-logging-sinks-are-dyn-views).

### What a capture literal's `call` cannot do

A literal's `call` takes a plain `self`, so it reads its captures and writes
through `&mut` ones. What a plain `self` cannot do is keep mutable state inside
the callable, or hand a capture away when called and so be callable once. Both
matter only for a callable that outlives its scope: a stored generator, a
deferred job, a thread worker. Those wait on [Owning runtime
polymorphism](#owning-runtime-polymorphism) and [Thread transfer needs a visible
contract](design-review-2026-10-31.md#thread-transfer-needs-a-visible-contract). Revisit `inout` and `move`
calls when the first API takes such a callable; the receiver mode is then
written, for example on the clause.

### A capture that takes its local's name

`capture(limit)` and `capture(move(buffer))` write one name that is both the
capture's definition and a use of the local it captures
([Capture literals](design.md#capture-literals)). The
[snapshot](compiler-architecture.md#snapshots-and-queries) records both bindings
at that span, so `query_at` there answers no symbol, as it does where two
instances disagree. The body's uses resolve to the capture, and the clause is a
reference of the local. What should that position answer, and what should a
rename of either binding do: rewrite the clause as `new = limit`, rename both,
or refuse? A capture written `name = value` has no such overlap.

### Returning a capture literal

No signature can name a capture literal's type, so it cannot be returned or held
in a file-scope type. A callable that is returned or kept past its frame is
either a file-scope record written by hand or an owning erased value under
[Owning runtime polymorphism](#owning-runtime-polymorphism). Revisit when the
first returned closure is needed. One answer then is an opaque result type,
`-> some Callable(proc(a, b: int) -> bool)`, as Rust's `-> impl Fn`
is; it makes a caller depend on the body for the result's size, which works
against [Public borrow contracts should stand on their
own](design-review-2026-10-31.md#public-borrow-contracts-should-stand-on-their-own), and it overlaps an
owning `dyn`. A literal that can be returned could also be a constant's value,
which [compile-time evaluation](design.md#compile-time-procedure-evaluation)
keeps out today; decide that with the returned closure.

### A mutable callable view

A [`dyn proc` view](design.md#borrowed-callable-views) is read-only, since a
`call` takes a plain `self`. Revisit `dyn mut proc` with the `inout` call in
[What a capture literal's `call` cannot
do](#what-a-capture-literals-call-cannot-do): a callable that keeps mutable
state inside itself would need a mutable view to be called through one.

## Owning runtime polymorphism

Borrowed `dyn Interface` views are now defined. Should a later version add an
owning erased value, and if so should it be a language type such as `Box(dyn I)`
or a library owner built over an exposed witness primitive?

A closure that is returned or kept past its frame is a concrete use: a
[capture literal](design.md#capture-literals) and its borrowed
[`dyn proc` view](design.md#borrowed-callable-views) cannot leave the body
that wrote it.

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

## Compile-time code generation

The current language evaluates ordinary procedures at compile time, treats
types as typed compile-time values, exposes typed reflection descriptors, and
supports statement-level static `foreach`. It deliberately does not expose
tokens or syntax trees, generate identifiers, inject declarations, or expand a
static loop at file scope.

Experience with serialization, GUI, RPC, and binding libraries should determine
whether typed reflection and expansion are sufficient. If declaration
generation is eventually required, it should preserve lexical name resolution,
hygiene, incremental compilation, and readable diagnostics rather than exposing
an untyped token macro system by default.

## Open questions in `core:math`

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

The answer so far is a separate correctly rounded package,
[`core:math/repro`](standard-library.md#coremathrepro), with platform math
kept and a decision on the default after measurement
([Future plans](future-plans.md#standard-library-maturity)). Open:

- Can `core:math/repro`'s `pow`, `atan2`, `asin`, `acos`, `log2`, and
  `log10` be proved correctly rounded? `pow`'s slow path is within 2^-240
  of x^y, and a value within 2^-230 of a midpoint is tested for being
  exactly that midpoint, so it decides every argument unless an x^y that is
  not a midpoint comes within 2^-230 of one. The others' slow paths, within
  2^-305 for `atan2`, `asin`, and `acos` and 2^-248 for `log2` and `log10`,
  never meet a midpoint, but could meet a result that close to one. For
  one-argument functions, exhaustive searches bound that distance, but none
  for binary64 `asin`, `acos`, `log2`, or `log10` is relied on here; no
  search covers two `f64` arguments, and no proof is known to rule it out.
  Their results are the same everywhere either way.

## Open questions in `core:strings`

### A builder's text is validated on every view

[`String_Builder.view`](standard-library.md#string_builder) makes its result
with `string_view.from_utf8`, which checks every byte, although a builder
accepts only text, runes, and ASCII bytes and so holds valid UTF-8 by
construction. `copy_string`, `try_copy_string`, `finish`, and `try_finish` go
through `view`, so each is a validation pass and then the copy: `join`,
`repeat`, `replace`, `to_upper`, `to_lower`, and `utf16.decode` pay the pass
once per result, and a caller that reads `builder.view()` in a loop pays it
per iteration, which "borrows the text written so far without allocating" does
not suggest. On a 1.24 MB ASCII builder the pass was 49 µs of the 388 µs
`copy_string` took, and on 1.42 MB of Swedish text 471 µs of 844 µs
(`-opt=speed`, 2026-12-18, from [the review of
`core/strings`](source-reviews/core-strings.md#p2-every-view-finish-and-copy_string-validates-the-whole-buffer-again)).

The library cannot avoid the pass: `unsafe.string_view` validates as well. The
package already receives one private compiler primitive, `allocate_string`.
Open is which second one it should get:

- A view of known-valid bytes that checks nothing makes `view` constant time
  and each finisher one copy, but is an unchecked construction the compiler
  must keep private to the packages it trusts.
- An `allocate_string` that takes the builder's bytes makes each finisher one
  copy and leaves `view` as it is.

Until one exists, neither the doc comment of `view` nor the specification says
that it costs a pass over the text.

## Open questions in `core:container`

### An implicit selector as an operand of a declared operator

`Bit_Set(E)` declares `operator(in) proc(member: E, set: Bit_Set(E))`, and
`.North in walls` is `L0385`: [Implicit selector expression](design.md#implicit-selector-expression)
names a call argument as a context that supplies the type, and an operand is
not one, although `Bit_Set(Direction).is_member(.North, walls)` is the same
call. So the spelling the operator was added for needs its type written,
`Direction.North in walls`, or a variable. Open is whether the selected
operator's parameter gives an operand its type as a procedure's gives an
argument, and what that costs overload selection when several operators are
candidates.

### `make` with a negative capacity

`make([dynamic]T, 0, -1)` panics with `a container's length cannot exceed its
capacity`, which is true and does not name the mistake. `Deque.init(-1)` and
`Priority_Queue.init(-1)` in `core:container` pass their capacity to `make` and
show that text. A test of the capacity's sign, with its own message, would cost
one compare where the length is not a constant.

## Open questions in `core:mem`

### `Scratch` beside `Arena`

[`core:mem`](standard-library.md#coremem) publishes two local region owners,
and one is the other with a constructor left out. The package's own
[doc comment](../core/mem/mem.loke) calls `Scratch` "an `Arena` without
`from_buffer`"; [region.odin](../src/region.odin) makes the two types with one
call each to `new_provider_type` and gives both the same members, adding only
`from_buffer` to `Arena`, "two nominal types because design.md publishes two
names"; and [loke_rt.h](../runtime/loke_rt.h) describes "the same control block
under two names", opened by the one `loke_rt_v1_arena_open`
([arena.c](../runtime/arena.c)). `mem.Arena.init()` is already a
provider-backed region, so a caller gets nothing from `Scratch` that an `Arena`
lacks. [design.md](design.md#allocators) offers the two as interchangeable
("an explicit `mem.Scratch` or `mem.Arena` owner") and
[comments.md](comments.md) does not say why there are two. Found by
[the review of `core/mem`](source-reviews/core-mem.md#p3-scratch-is-arena-without-one-constructor).

What the second name does carry is an intent, that the region is temporary, and
one guarantee in a signature: a `mem.Scratch` is never laid over a caller's
buffer. Open is whether that is worth a type:

- **Keep both.** No code changes. comments.md gains the reason the language
  publishes two names, and design.md and standard-library.md say what a reader
  may conclude from `Scratch` that `Arena` does not tell them. The cost stays
  what it is: a second type, `init`, `allocator`, and `try_scratch` in
  `core:mem` and its `api.loki`, a second contributed type in `region.odin`,
  and "`Arena` or `Scratch`" in every rule that names the region owners
  (design.md [Allocators](design.md#allocators), the static-provider rule, the
  thread rule, and the built-in names table; standard-library.md).
- **Drop `Scratch`.** `mem.Scratch.init(..)` becomes `mem.Arena.init(..)`,
  `mem.try_scratch(..)` becomes `mem.try_arena(..)`, and a `mem.Scratch` written
  as a type becomes `mem.Arena`. It is a breaking change with a mechanical
  upgrade note. `core:mem`, `region.odin`, and the rules above each lose the
  second name, and the runtime does not change, since it has one control block
  already. A program that wants the name for its own temporary regions would
  declare it; `type_is_region_provider` follows a `distinct` wrapper, though
  `distinct mem.Arena` as a region owner has not been tried.

The header comment of `mem.loke` on why the region types are compiler-owned
holds either way.

## Open questions in `core:random`

### `poisson`'s exact test reaches `log(n!)` through a general `log_gamma`

`stirling_error` in [discrete.loke](../core/random/discrete.loke) computes
`log(n!)` for an integral `n` from 1 to 15 as `log_gamma(n + 1)`, numpy's
`random_loggam`: Stirling's series after a shift, with ten coefficients and up
to six `repro.log` calls. It is the procedure's one caller. `n!` is an integer
below 2^53 there, so its correctly rounded logarithm is one call:

    factorial := 1.0;
    foreach (i in 2 ..= int(n)) { factorial *= f64(i); }
    return repro.log(factorial) - (n + 0.5)*repro.log(n) + n - 0.5*LOG_TWO_PI;

That removes `log_gamma` and its table, about 25 lines, and is exact where the
present form is up to five ulps off (`n = 2` gives `0.6931471805599458` for
`log(2)`, which is `0.6931471805599453`; measured 2026-12-20, from [the review
of `core/random`](source-reviews/core-random.md)). But the value feeds
`poisson`'s acceptance test from a mean of 10, so a candidate within that
distance of the boundary would be decided the other way: a change of values
under [Reproducibility](standard-library.md#reproducibility). No recorded
stream is known to contain one. It waits for the next change that increments
`random.SEQUENCE_VERSION`, and is made with it.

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
  kernels, after [Overflow checks in index
  arithmetic](#overflow-checks-in-index-arithmetic), whose branches block
  vectorization before aliasing does.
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

## Open questions from the linear algebra spike

A spike tried `linalg`'s `Real` interface and generic matrix shapes against
the compiler ([tests/pkg/real_interface](../tests/pkg/real_interface)) before
[`core:math/linalg`](standard-library.md#coremathlinalg) and then
[`core:math/dense`](standard-library.md#coremathdense) were built on them.
These language questions came out of that work, and the libraries cannot
settle them by themselves.

### Disjoint strided mutable views

[`core:math/dense`](standard-library.md#coremathdense) gives
two disjoint mutable blocks of a matrix by splitting its `[]mut T`, as
[`split_at_mut`](standard-library.md#splitting-a-mutable-slice) does. That works only
when one block's elements all precede the other's: the left and right columns
of a column-major matrix. The top and bottom rows of the same matrix
interleave in memory, so no split of the slice separates them, and two
reborrows cannot be live at once. Blocked algorithms that update a panel and a
trailing block together want exactly that pair. The language could check
disjointness of strided index sets, which is decidable for a fixed stride
pattern but is a new kind of borrow; or the library could build the two views
through `core:unsafe`, which gives up the checker's guarantee for code the
library does not control. The package's factorizations work through one view by
index and need neither; the question is what a user writing their own blocked
algorithm gets.

### Overflow checks in index arithmetic

The checked operators panic on overflow
([Integer overflow](design.md#integer-overflow)), and a branch per element
keeps the optimizer from vectorizing a loop, even where the induction
variable and the bound make an overflow impossible. A signed sum or
difference written as an index no longer has a branch of its own: its
overflow is tested behind the bounds comparison
([Runtime and library boundary](compiler-architecture.md#runtime-and-library-boundary)),
and LLVM vectorizes past that, so `xs[i + offset]` and `xs[i - offset]` in a
loop cost what the wrapping forms do. A check that does not vary in the loop,
behind one that does, is removed by unswitching the loop, which `-opt=speed`
[asks for](comments.md#-optspeed-unswitches-loops) as `-opt=aggressive` always
did: the checked `k*n` of `out[i + j*n] = out[i + j*n] + a[i + k*n]*factor`,
or a `b[round]` after `a[r*n + c]`. Two shapes still pay, measured on
2026-11-16 after `c2645cd2` with Clang 22.1.8:

- **An operation below the last one.** In `xs[base + i + 1]` the inner
  `base + i` keeps its branch. The bounds comparison cannot stand in for it,
  since a valid index may pass through a negative result, as `xs[i - 10 + 20]`
  does, and a sum that wrapped looks the same. `xs[i + (base + 1)]` is the
  fast form.
- **A product**, which can wrap to any index.

Proving the common shapes overflow-free (an index affine in loop variables
whose ranges are known before the loop) does not reach a loop such as
`hand_multiply`'s, where nothing bounds `n` before the loops; versioning the
loop would, at the cost of a second copy of it. A descending index, `xs[last - i]`, is not vectorized
with `-%` either, so its checks are not what holds it.

## Anonymous unions and their follow-ups (2026-10-18)

What the adopted proposal left open; [comments.md](comments.md#anonymous-unions)
records why it was adopted.

### Generic implementations on structural shapes

A parameter's anonymous record or union binds its `$` names by label
([Specialization](design.md#specialization)), but an `impl` subject does not:
`impl (a: $T, b: $T) { ... }` is `L0437`, since a generic `impl` names a
generic record's application, as `impl Pair($T, $T)` does, or a [parametric
alias](design.md#parametric-aliases) that stands for one; an alias over a
shape, `impl Buf($N)` for `Buf :: [$N]u8`, is `L0746`. An `impl` over a
shape would be an [extension](design.md#methods-and-implementation-blocks)
whose subject is a pattern, which method lookup does not match today. Revisit
when a program wants methods on a family of shapes.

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
