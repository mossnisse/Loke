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
- **Simplifications found in review (2026-12-25), not made.** `emit_foreign_signature`
  classifies a signature twice; the `.Memory` case of `foreign_value_operand` repeats
  `foreign_spill_operand`; `emit_address_at` spells out what `element_address` and
  `gep_at` do for a field and a fixed array's element; and `prov_declare` and
  `prov_declare_region` build one field path twice.
- **`@(require_results)` on an operator.** The attribute is accepted on an `operator`
  member and does nothing: `u := a + a;` with `u` never read is not reported, and neither is
  an operator whose result type is marked, while a method or a `hook(convert)` is.
  [`@(require_results)`](design.md#require_results) speaks of a call's results and of a
  procedure declaration. Decide whether an operator's use is such a call, or reject the
  attribute there.
- **An attribute before a receiver that shares its type.** In
  `proc(@(escape=none) self, x: ^int)` the leading `self` is split off as the
  [receiver](design.md#receiver-forms), and the attribute is checked against its type, so this is
  L0648. `@(allocator_reset) self, al: Allocator` is accepted, so the two attributes do not
  agree on whether it belongs to `self`, to the parameters after it, or to both.
- **What a debugger shows under `-g`.** `Box(T)` and `Simd(T, N)` are opaque blocks, so a
  list linked by boxes cannot be followed. cdb cannot read an `f16` ("Type information
  missing"), which may be its own limit. The `static` locals of sibling blocks all belong to the
  procedure's scope, so two named `n` cannot be told apart. A closure's captured `n` is
  reachable only as `self$capture.capture$n`. `Box` could be a pointer to a record with the
  value at `box_payload_offset`, and `Simd` an array.
- **`-g` changes the emitted code slightly.** A location marker between a load and the store
  that follows it hides the load from `loaded_is_newest`, so `lib_json` has 1543 aggregate
  loads with `-g` and 1536 without. Both marker procedures should keep that state.
- **Natvis rules for a generic interface grow quadratically.** The witnesses are compared by
  `interface_symbol` alone, so each instance lists those of every other: 250 instances make a
  12.5 MB `.natvis`. Comparing the generic arguments as well would end it.
- **Rename's refusal is vague.** "has no binding the compiler recorded, as in ..." lists
  causes that may not apply to the name under the cursor.
- **Further simplifications found in review (2026-12-25), not made.**
  `prov_call_moved_owner` looks redundant with `prov_call_written_regions`, apart from its
  `.Static` event; `prov_link_retained` runs two identical loops through an inner procedure,
  where one over both lists would do; `validate_instance_member_position` could go if a generic
  member's position were decided once, from `decl_proc_group`; six queries copy a whole
  `Query_Symbol` where `valid_symbol` would answer; and `debug_type` copies and restores
  `chain` where an append and a pop would do.
- **`spawn` of a union argument expansion.** `spawn show(..u);` is L0728, whose message says
  "a built-in or a conversion cannot be spawned yet", though `show` is an ordinary procedure.
  [Spawn statements](design.md#spawn-statements) does not mention an
  [expansion](design.md#union-argument-expansion). Decide whether the task runs the chosen
  call, or state that it may not and say so in the message.
- **`move` of a parameter in a later one's default.** `b: [dynamic]int = move(a)`, with `a` a
  `move` parameter, is rightly refused, and the message says to "move the owner out of the
  aggregate first", as the default's copy names `a` through a pointer.
- **A large constant that is mostly zero is stored whole at `-opt=none`.** Each call that passes
  `U.number(1)`, with `U` also holding a `[65536]u8`, adds 64 KB to the executable: 40 of them make
  it 2.8 MB, against 0.2 for one. A `memset` and a store of the prefix that is not zero would
  avoid it.
- **Many managed locals in one procedure are slow to check.** n blocks
  `{ defer t += 1; s := string("a"); t += s.len(); }` take 0.9 seconds at 2000 and 2.8 at 4000 with
  `-doc`. Each block makes a slot and four blocks of the flow graph, and the provenance solver
  copies its tables of all slots in and out of every one. A table that knows which of its pages
  still hold what a block keeps would copy only the rest.
- **`llvm_const` hides an unexpected kind of value.** It ends in `return "0"`, and writes
  `null` for a pointer-like type whatever the value, where `llvm_type` calls `backend_fail`. No
  program is known to reach either.
- **More simplifications found in review (2026-12-25), not made.** In `expand.odin`,
  `fold_static_slice` and `static_slice_endpoint` could go, as the compile-time evaluator folds
  the same slices and words the bounds error better, and `static_name_is_free` and
  `bind_static` repeat a test `check_new_local` makes. In `emit_llvm_const.odin`,
  `write_byte_array_value` could use `llvm_escape`, one `const_is_zero` test in `llvm_const`
  could serve arrays, vectors, and records, `slice_literal_storage` builds one definition in
  several places, and `const_operand` names every large constant `@.image.`. The `pointing`
  loop in `prov_load_places` looks redundant.
- **Indexing overloads split by key type between forms.** Position selects a form before ranking
  ([Indexing and slicing](design.md#indexing-and-slicing)). With a value `operator([])` taking an
  `int` and an `inout` one taking a `string_view`, `t["ab"]` read as a value is L0392, though
  `t["ab"] = 9` works. Likewise an `inout` `operator([])` for `int` hides an `operator([]=)` for
  `string_view`. Decide whether a form with no overload for the indices gives way to the other,
  or have the message name the other form's overload.
- **A rune as a slice bound.** `xs['\x01']` is accepted, as [Fixed
  arrays](design.md#fixed-arrays) says, and `xs[r:]` with `r` a `rune` is L0477, on which
  [Slices](design.md#slices) is silent. Decide which it is, and state it.
- **What messages about indexing say.** `d[0, 1]` on a dynamic array, a map, or a vector is
  "`[dynamic]int` cannot be indexed", where an array is said to take one index. `p[1]` on a
  `^Box([2]int)` says no more than that it cannot be indexed, though `p^[1]` can. `q[:]` on a
  `^[2]int` asks for an `operator([:])`, and not for `q^[:]`.
- **Two types with one printed name.** "cannot pass `T` with `T`" is reported for a local `T` and
  the package's, and for one name in two packages. A note could say where each is declared.
- **What messages about imports say.** An import that fails is L0327, and each use of its name
  then L0315 or L0306, which adds nothing. `my_ext.A` after `import "my-ext";` is L0315, with no
  hint that the import gave no name and needs an alias. A directory with no `.loke` files is named
  by its absolute path, and a missing one as written.
- **A package none of whose files can be read.** `load_package_dir` remembers no failure, so each
  import reports it again, and does not call `note_missing_package`, so the language server may
  keep the result after the files can be read.
- **A package directory whose path is over 260 characters.** On Windows it is L0327, "cannot find
  package". An extended-length path (`\\?\`) would reach it.
- **A junction to a package directory is a second package.** Importing `real` and a junction
  `link` to it gives two types `T` that do not convert. [Import
  statement](design.md#import-statement) says that two names for one package refer to the same
  declarations, and does not say whether a link is such a name.
- **Many managed locals with an exit after each make large IR.** Each exit writes the drop of every
  local before it: n pairs of `r := R{i}; if (c()) { return; }` with a `hook(drop)` make 4 MB of IR
  at 250, 15 at 500, and 61 at 1000. Exits could share a chain of cleanup blocks.
- **The frame a `spawn` frees on an early exit has no regression test.** A program cannot see the
  default provider's live memory, and `tests/ll` cannot count a shape. Two spellings of one
  directory by an 8.3 name have none either, as a volume may make no such names.
- **Simplifications found in the latest review (2026-12-25), not made.** In
  `emit_llvm_cleanup.odin`, `drain_temporaries` and `register_array_cleanup` could be shorter, and
  one procedure could emit a cleanup entry for both a scope's end and the unwind. In
  `packages.odin`, `visit_for_cycle` and `visit_for_order` walk the same graph and could be one,
  and the import resolution messages could share a helper. `check_unary` could call
  `reject_packed_place` in place of its own copy. `type_resolving` and `record_finished` read one
  state in nearly opposite senses, in two files. `typed_operand` in `select.odin` tests
  `type_is_rune` beside `type_is_numeric`, which includes it.
- **An element of a container inserted into it.** `xs.append(xs[0])` and `m[3] = m[1]` copy a
  managed element, and `xs.insert(0, xs[1])` and `m.try_insert(2, m[1])` are L0512, as any call that
  borrows an argument from what it changes. [Container
  insertion](design.md#container-insertion) says that all of them copy a borrowed place. Decide
  whether the others copy it before they move anything too.
- **A receiver found by a call is not reserved.** `r.xs.append(r.xs.len())` is accepted, since `r.xs`
  is only read until the call starts. `same(inout r).xs.append(same(inout r).xs.len())` is L0511, and
  the same through a call that names a global is L0512. The second call may change what the first
  found, so it is no error to refuse it; a call that is shown to write nothing could be let by.
- **What a container calls its parameters.** Only the `key` of a map operation can be named:
  `m.try_insert(key = "a", elem = 1)` and `xs.insert(index = 0, value = 1)` are L0392. Give each a
  name, and state them with the operations.
- **What messages about `spawn` say.** `spawn _ = f();` is L0314, "`_` cannot be read", and could say
  to leave the result out. A `move` parameter as a task's result gets two L0728, that it already holds
  a value and that it is no local. An unknown name as a block's executor gets the note that an
  executor is a `^thread.Pool`.
- **Simplifications found in the review of `provenance_call_walk`, `container`, `hooks`, and
  `parallel` (2026-12-25), not made.** One helper could borrow the place an expression names, for
  `prov_borrow_evaluated`, `prov_lend_copied_place`, `prov_handle_call`, `prov_hold_found`, and
  `prov_borrowed_argument`. The `case !removes` of `prov_inout_receiver` is reached by no test, since
  `prov_argument_kind` answers `.Inout_Result` first. `collect_hooks` and `copy_hook_state` look
  through the same members. `Spawn_Task.pack` says what the operand's spread and the element's type
  already do. `container_element` is `sequence_element` without slices, and `.Append` lacks
  `.Inserts_Element`, which its readers then test for apart.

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
file-scope record written by hand. An answer for closures also settles how a
callable keeps mutable state inside itself or gives a capture away when called,
an `inout` or `move` `call` with a `dyn mut proc` view beside it, which matter
only to one that outlives its scope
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
