# Compiler architecture

`lokec` is a whole-program Windows x64 compiler written in Odin. It checks one
annotated AST, analyzes ownership and provenance through disposable control-flow
graphs, emits textual LLVM IR, and invokes clang with a versioned C runtime.

This guide explains where to make changes and which phase contracts to preserve.
[design.md](design.md) defines the language, [grammar.md](grammar.md) defines
its syntax, and [compiler-guide.md](compiler-guide.md) covers the command line.

- [Pipeline](#pipeline-at-a-glance) and [phase order](#driver-and-phase-order)
- [Representations and ownership](#core-representations-and-ownership)
- [Semantic architecture](#semantic-architecture) and [runtime
  boundary](#runtime-and-library-boundary)
- [Source-code map](#source-code-map)
- [Making changes](#how-to-make-a-compiler-change) and
  [testing](#testing-and-verification)
- [Sessions](#reusable-batch-sessions), [queries](#snapshots-and-queries),
  [invalidation](#invalidation-rules), and [incremental
  checking](#incremental-checking)
- [Language server](#language-server)
- [Deliberate boundaries](#deliberate-boundaries)

## Pipeline at a glance

```text
configuration -> source loading -> lexing -> parsing
    -> package/import/when discovery and declaration preparation
    -> body checking, CTFE, monomorphization, and lifecycle analysis
    -> whole-program borrow/region analysis and provider resolution
    -> entry/export validation and semantic finalization
    -> emission contract -> textual LLVM IR
    -> .ll, .obj, or executable linked with runtime and foreign inputs
```

The checker records symbols, overloads, conversions, lifecycle operations,
witnesses, and runtime dependencies. Compile-time evaluation and LLVM lowering
consume those decisions; neither repeats source lookup nor repairs missing
semantic state. There is no durable MIR or second backend.

## Driver and phase order

`main.odin` parses options and initializes a `Compilation_Session` in
`session.odin`. Configuration is fixed before discovery. `check_session` loads
project collections through `register_project`, then follows this order:

1. `compile_program` loads `base:runtime`, the root package, and providers
   selected by the root's package attributes.
2. Discover imports and reject cycles. Static graphs prepare and check each
   dependency before its dependents. Graphs with file-scope `when` or providers
   repeat discovery, declaration preparation, and selection until stable, then
   check bodies. Only `File.active_items` have semantic effect; inactive
   branches are still parsed.
3. Check concrete bodies and their ownership. Generic instances and pending
   generic `impl` bodies are checked when concrete uses commit them.
4. `finish_program_analysis` runs whole-program provenance analysis, including
   global writes, result summaries, callback contracts, borrows, escapes, and
   allocator regions. It resolves provider factories, releases held diagnostics,
   and records `program_analyzed`.
5. Validate entry and exports. `finalize_semantics` freezes `typeid` values,
   discovers `fmt.Formattable` witnesses, and snapshots lifecycle operations.
   These steps are idempotent.
6. `emit_session` calls `emit_package`, then `emit_llvm_module`. Before
   allocating an emitter, `validate_emission_dependencies` verifies the checked
   state. One module contains every package in deterministic dependency order.
7. Write `.ll`, compile a relocatable `.obj`, or link an executable with the C
   runtime and foreign inputs. Object builds leave those references to the host.

`-parse-only`, `-dump-ast`, and `-dump-tokens` take the single-file parsing
path. `-check-layout` compares finalized compiler layout facts with LLVM.
Documentation checking omits executable-entry validation and finalization.

## Core representations and ownership

### Source and syntax

`Span` is a byte range in a `Source`. Every AST node, including recovery nodes,
has one. Comments are recorded separately on the source in lexical order. The
parser retains explicit error nodes and resumes at synchronization points. A
simple statement it cannot finish keeps what it parsed as `Stmt_Error.partial`.
The checker checks that statement so queries see its names and types, then drops
the diagnostics located inside it, and a missing name after `.` checks only the
operand; flow analysis and emission skip the statement. A file with a syntax
error cannot build, so that check commits like any other, and a report-once
diagnostic first met there can stay unreported until the syntax error is fixed.
Types and expressions share `Expr`, since syntax alone cannot distinguish all
generic applications and calls.

### Corrections

A diagnostic that knows the edit that answers it carries the edit as data, a `Fix`
of a title and `Text_Edit`s ([fixes.odin](../src/fixes.odin)), beside the message that
describes it. The report attaches it where it has the syntax at hand, with `add_fix`
or a helper over it; nothing reads one back from a message. `lokec` prints none, and
the [language server](#language-server) offers them as quick fixes. `-migrate` makes
its rewrites of the same edits.

Attach one only where the edited program no longer gets the diagnostic, and leave out
what the source does not hold: `value` in a message's example, a condition the writer
must choose. In the parser, `fix_marked` attaches one whose last edit is known only
further on, unless something else was wrong on the way there. A type is named only where its name reaches it from there
(`type_spelling_here`). `every_correction_corrects` applies each one offered in the error
corpora, checks the result, and fails where its diagnostic is still there. To read what
each leads to:

```powershell
odin test src -define:ODIN_TEST_NAMES=lokec.every_correction_corrects -define:LOKE_SHOW_CORRECTIONS=true
```

### Stable semantic state

`Compiler` owns compilation-wide state. AST annotations use `Identifier_Id`,
`Symbol_Id`, `Type_Id`, and `Package_Id`. Symbol and type entries are
individually allocated, so pointers from `symbol_of` and `type_of` survive store
growth. Packages live in a dynamic array: retain a `Package_Id`, not a pointer,
across operations that may load packages. These identities last only for the
current checked result; external consumers use [snapshot
handles](#snapshots-and-queries).

### One annotated AST

Checking annotates parsed syntax with types, constants, places, resolved
symbols, arguments, conversions, and lowering operations. `Expr_Call.operation`
is a tagged `Call_Operation`; nil means unchecked. Symbol identity remains in
`Expr_Base.resolution`, while argument binding and evaluation order stay on the
call. LLVM dispatches on the recorded operation.

Struct literals record field indices in source order; entry validation records
the entry symbol; extraction uses the checked union's failure metadata.
Consumers must use these facts rather than reconstructing them.

Generic specialization and static `foreach` clone syntax through
`ast_clone.odin`, clear semantic annotations, then check each clone in its
definition-site scope. An annotated template cannot serve as a fresh
specialization. A part of a signature, such as a `$` parameter's type, an
interface's slot, or an alias's body, is checked from a copy that belongs to no
declaration: `clone_signature_part` makes it and keeps it for the query index.

A parametric alias is a `Generic_Template` of kind `.Alias` that is never
instantiated. `resolve_alias_application` binds the arguments as a record
application does, resolves a clone of the body in an instance scope off the
alias's own, and caches the type by the instance key; `match_alias_pattern`
matches a pattern written through one by its body. The overload tie-breakers
read syntax only, so they compare `alias_view`s, clones in which each
application is its body with the arguments substituted. A view is never
resolved, since its body's names belong to another scope.

An `impl` whose subject applies an alias is registered on the generic record
its expansion applies under its view, which orders it among that record's
blocks. `alias_expansion_head` finds that record application by reading heads
only: each alias's body where the alias is declared, and the argument a body
that is a `$` name took where it is written. An instance is matched against
the subject as written (`alias_subject_matches`): `match_alias_pattern` binds
the block's `$` names, and `existing_expansion_instance` then looks the head
up, binding the arguments of each application on the way as resolving would
but making no instance. A resolve there would instantiate
`Result(T, Io_Error)` for every `Result(T, E)` the program has.

### Disposable control-flow graphs

`cfg.odin` builds `Flow_Graph` blocks referencing typed AST nodes.
`cfg_provenance.odin` and the `provenance_*` files beside it supply carrier
projections, allocator regions, and call effects. Graphs serve analysis; LLVM
still walks the AST directly.

| Mode | Purpose |
| --- | --- |
| `Lifecycle` | Initialization, moves, drops, cleanup, and lifecycle diagnostics. |
| `Prov_Summary` | Provenance events while cross-procedure summaries settle. |
| `Prov_Diagnose` | Provenance events for checking each body's borrows and regions. |
| `Prov_Lent_Twice` | As `Prov_Diagnose`, with two read-only parameters, or one and a global, leading to one mutable carrier. |
| `Prov_Standing` | As `Prov_Diagnose`, with each global holding what any body may leave there of another. |

Each body/mode/summary round gets a fresh graph. Provenance construction
preserves settled lifecycle annotations and makes no lasting compiler mutations;
the only diagnostics it emits are a spawn's transfer checks
(`prov_spawn_transfers`). Allocator-region and target facts are accumulated to a
fixed point, so later writes can reach earlier reads. A construction walk
records ordered fact operations; subsequent rounds replay those operations in
disposable fact state. Only carried facts are copied between rounds. The
construction graph's control flow, loans, roots, and carrier slots do not depend
on the carried facts; the events, diagnostics, and summary outputs that do are
recorded as event operations
([provenance_event.odin](../src/provenance_event.odin)) and materialized again,
interleaved with one more replay, once the facts settle. Superseded diagnostics
are discarded, so each diagnostic appears once. The pass collecting global
effects reads only lists the construction walk fills, the writes, reads,
calls, and stored procedure values of a body, so its build stops after the
walk (`collect_body_effects`).

Provenance construction keeps what a body does apart from the facts that grow
while it is analyzed; [normalized provenance
input](#normalized-provenance-input) describes that boundary.

A summary round's graph is also the body's diagnosing graph wherever the two
modes build alike. `summarize_body` solves it once, reads the summaries off the
solve, and runs the diagnostic checks on it; the driver keeps what a body's
last round reported until every summary has settled (`Body_Report` in
[borrow_program.odin](../src/borrow_program.odin)). Bodies are visited
callees first (`bodies_callees_first`), over the direct calls the pass
collecting global effects found. Those that call each other are settled as one group
before their callers: each is visited in turn, and again whenever a summary it read grew
(`settle_bodies`), so its last round read the summaries its
diagnostics would. A body is built again in `Prov_Diagnose` when:

- it receives a callback, which a summary leaves to its callers to name and a
  diagnosis takes to be any procedure of its type;
- it passes an argument to a `@(cross_thread)` or `@(concurrent_regions)`
  parameter or spawns a task, which only a diagnosing walk checks;
- it has a `parallel` statement, or a call that may run one is lent something
  mutable, whose checks read the thread summaries, and those settle after the
  result summaries;
- a round read a summary that was still to be made, which a caller reads
  otherwise than an empty one, and no growth brought the body back; or
- it has no summary to settle, having neither a result nor a parameter it may
  write through.

A summary walk marks the first three (`Prov_State.summary_only`). The
diagnostics therefore rest on the visits' dependency record as the summaries
do: every read of a settling summary records its callee
(`prov_note_summary_dependency`). A compiler built with
`-define:LOKE_RECHECK_PROVENANCE=true` also builds the diagnosing graph of each
body reported from its summary round, and stops where the two reports differ.

A body given two read-only pointers or views that may lead to one mutable
carrier is then solved again in `Prov_Lent_Twice`
([provenance_lent_twice.odin](../src/provenance_lent_twice.odin)), once for each
way they may do so (`Lent_Pair`), several at once where they do not depend on
each other. The parameters start as a caller leaves them that gives one pointer
for both: `prov_lend_twice` defines one of the two slots as pointing at what the
other lends, and the rest of the walk and the solver know nothing of it, apart
from the positions, which would tell the two apart. The globals that the first check found
a carrier in (`lending_globals`) take part as parameters do. A global's carriers begin with
the loans and caller slots a parameter's do (`prov_bind_lent`), and its own storage is one more
thing to point at (`Lent_Cell.storage`). Only borrow conflicts that
the first check did not report are kept, so a body's summaries, escape levels,
and what its callers see do not depend on this. Few bodies have two such
pointers; the others are found by the types of their parameters and globals (`type_lent_storage`).

Once every body is reported, `check_standing_borrows`
([provenance_standing.odin](../src/provenance_standing.odin)) checks the borrows that one global
holds of what another owns, between bodies (design.md "Borrows between globals"). Each
body's last solve has listed what it leaves in a global (`note_standing_borrows`). Where none of
these is of storage something can release, which is so in most programs, there is nothing
more to do. Otherwise the bodies that name such a global, and those that call one of them, are solved in
`Prov_Standing`, callees first and again when a summary they read grew
(`Standing_Summary`). In that mode a global's slots begin with the borrows, a call is one
event that uses what its callee uses and releases what it releases, and only a
release is a conflict. An access says whether it leaves the storage in place
(`Prov_Event.keeps_storage`), and a container operation's effects say so for it
(`container_op_releases`). The check runs on one thread, as each body reads the others' summaries.

### Passes over the bodies

Three of the whole-program analyses look at each checked body by itself: the one
collecting global effects (`collect_body_effects`), the thread facts
(`collect_thread_facts`), and the diagnosing builds (`diagnose_bodies`).
`run_body_pass` in [body_pass.odin](../src/body_pass.odin) gives their bodies to
several threads, one for each hundred bodies up to the machine's processors and
eight. Settling result summaries is not one of them, since a body reads what the
bodies visited before it left. The rules that make the outcome the same on any
number of threads:

- **The checked program is read only.** Each thread has a `Compiler` of its own, a
  copy that shares the program's tables, so nothing may be added to one: a pass
  interns no type or identifier and settles no declaration. The types a pass would
  otherwise intern on demand are interned ahead (`intern_plain_procedure_types`,
  `intern_value_types`). `assert_program_unchanged` compares every table's extent
  after the pass and stops the compiler, naming the field, when one grew.
- **Answers worked out on demand are cached per thread.** `Type_Caches` holds those
  about types, and `Effect_Caches` those about indirect calls. A thread starts with a
  copy of them. An entry is complete before it is stored and is not written again, so
  what it points to is shared. A new lazily filled cache belongs in one of them; one kept in a
  type, symbol, or syntax node would be written by two threads at once, as
  `Type_Info.size_state` would be were it not settled before the pass begins.
- **Findings are stored by body and taken up in the bodies' order** by the calling
  thread, diagnostics included (`take_diagnostics`). Nothing depends on which thread
  took a body.

The caller's thread takes bodies too, and it alone asks `analysis_poll`. Findings,
cache entries, and diagnostics go to allocators the threads share: the context's two,
the semantic arena's, and the diagnostics'. A pass starts threads only where each is
one it knows to take a lock (`allocators_take_locks`), as a session's arenas, the
process heap, and `mem.Tracking_Allocator` do. The temporary storage
of `analyze` is the thread's own and is released after each body. Small programs run
on one thread. Build with `-define:LOKE_ANALYSIS_THREADS=4` to have every program take
that many, and with `-define:LOKE_RECHECK_PROVENANCE=true` to have the first rule
checked on one thread as well.

### Normalized provenance input

The construction walk (`walk_flow_expr` and the provenance helpers it calls) is
the only provenance code that reads source syntax for its meaning. It consumes
the checked AST and the settled lifecycle annotations, interns the body's
input, records ordered operations, and builds the graph's control flow, loans,
roots, and carrier slots:

```text
checked AST + settled lifecycle annotations
    -> construction walk: input tables, fact operations, event operations
    -> frozen input; fact replay rounds until the fact weight stops growing
    -> one settled round that also materializes the event operations
    -> borrow and region solvers, summaries, diagnostics
```

| File | Input it owns |
| --- | --- |
| [provenance_input.odin](../src/provenance_input.odin) | `Prov_Input`: body-local `Storage_Id` and `Value_Id` tables, zero meaning unresolved storage or no value; canonical places (`Prov_Place`). |
| [provenance_form.odin](../src/provenance_form.odin) | Each value's checked form (`Prov_Form`), with its operands, a call's argument and pack values, and the call a user operator stands for, all as values. |
| [provenance_transfer.odin](../src/provenance_transfer.odin), [provenance_transfer_facts.odin](../src/provenance_transfer_facts.odin) | Typed transfers (constructors, owner views, payload extraction, widening, copies and moves) and how they apply to targets and regions. |
| [provenance_call.odin](../src/provenance_call.odin) | Checked call inputs: parameter modes, a lending call's captured receiver, and the evaluated callee of a call through a procedure value, as `call_through_value` in `check_calls.odin` classifies it. What a compiler-known procedure does with its receiver (`prov_receiver_contract`), and what an argument is to its call (`prov_argument_kind`). |
| [provenance_effect.odin](../src/provenance_effect.odin) | Fact operations, their replay, and freezing. |
| [provenance_event.odin](../src/provenance_event.odin) | Event operations and their materialization. |

A value is keyed by its node, its representation (`Prov_Repr`: type, view,
erasure, widening, and composite backing), and its `Defer_Expansion`. The value
beneath an implicit conversion is a distinct value (`prov_value_beneath`);
construction never rewrites a node's annotations. Storage is keyed by
`Written_Storage`: named storage by its symbol, anonymous storage by its source
identity, type, and expansion. A local is therefore one storage across every
exit, while temporaries evaluated in different defer expansions are distinct. A
place starts at storage, or at a carrier value for an indirect place, and ends
in a typed projection path. Interning a value also records its form. Its
operands are interned at their checked representation in the value's own
expansion, so construction, replay, and materialization read the same values.
The value also records whether its storage ends with its statement, and whether
a read through it may find targets no write named.

Keep these phase rules:

- **Operations hold no facts.** Input and operations store no alias sets,
  region sets, loans, or call summaries. Replay reads current callee and copy
  hook summaries each round, so a summary can grow without changing input or
  identities. Body-local IDs never reach a summary; summaries name parameter and
  result paths and symbols.
- **Replay reads only recorded input.** Freezing describes every value's
  transfer, then fixes the tables. `prov_writable_input` asserts that no fact
  replay or materialization adds a value, storage, call input, or transfer; a
  finished graph's later query may still add one.
  Fact operations (declarations, stores, borrowed bindings, provider transfers,
  call results and writes, and target invalidation) each record their values,
  paths, block, and defer expansion, and a high-level operation owns the nested
  writes it performs.
- **Only `Prov_Facts` crosses rounds.** The carried facts are a body's
  region facts, path-indexed region content, provider parents, lent locals,
  carrier targets, and the parameters a write put their own region back into
  (`Prov_Facts`, embedded in each graph's state).
  `prov_carry_facts` deep-copies them into the carry arena, `prov_seed_regions`
  starts the next round from them, and `prov_fact_weight` counts them for
  convergence. A fact graph takes the body's topology (roots, provider tokens,
  operator calls, and block count) from the construction graph. Everything else it
  holds is built afresh by the round, so a fact added anywhere else would not
  survive to the next round, and one added to `Prov_Facts` must also be copied,
  seeded, and weighed. A flag that only grows, as `Written_Alias.loaded` and
  `Region_Set.loaded` and its `Loaded_Read` bits do, is weighed too, as a round that
  only sets one is growth.
- **Fact-dependent output is an event operation.** A construction site whose
  output depends on the facts, such as a reset, an escape, a region or key
  escape, allocator use, a received region, or a write published through a
  borrowed payload binding, records its fact-independent inputs. It is
  materialized immediately with the construction facts, then again in the
  settled round, interleaved in recorded order with the fact operations at each
  operation's block and expansion. A graph whose facts never grow is returned as
  built. The [rationale](comments.md#provenance-replay-and-precise-publication)
  explains why events are materialized after the facts settle.
- **Below the walk, queries read values.** A region or target query chooses
  its rule from a value's form and follows operands as values. What it may
  still read from the AST is a lookup key, a diagnostic span or name, or
  checked metadata: constness, value category, resolution, how many arguments a
  call binds, and a variadic pack's order. A few lookups are keyed by a node the
  walk evaluated at the same site: an event's call input and argument values,
  a declaration's `via` allocator, and a temporary root's owner. These work
  because replay and materialization restore each site's block and expansion. A
  new spelling of an existing transfer should change interning and its tests,
  not the queries.
- **Materialization allocates in the analysis arena.** The language server
  checks the same bodies on every edit, and nothing reclaims process-heap
  allocations made during a check.

The representation keeps a place apart from its contents, and a borrow, a
carrier copy, an owner clone, and a move apart from each other. It keeps an
allocator handle's dependency apart from an owner's, a known alternative apart
from an unresolved one, and a storage's cleanup apart from its last use. A
lending call (`split_at_mut`, `chunks_mut`) captures its receiver as a value of
its own before later arguments run, and reborrows the source binding only
after them. A copy names its checked lifecycle operation, and custom copy
hooks, including hooks nested in generated copies, substitute their current
result summaries.

[provenance_normalization_test.odin](../src/provenance_normalization_test.odin)
inspects the input by semantic property: shared storage identity, transfer
modes, evaluation order, recorded forms, and replay after a summary grows. It
deliberately avoids IDs, map order, and graph dumps. The `provenance_*` runtime
and rejection cases in `tests/` are the behavioral controls. For a change to
this boundary, also compare diagnostics over the test, example, tutorial,
bench, and package inputs with the parent commit's compiler, each run from its
own checkout, and check them with a compiler built with
`-define:LOKE_RECHECK_PROVENANCE=true`
([Disposable control-flow graphs](#disposable-control-flow-graphs)). The [profiling probe](../bench/provenance_profile/main.odin) reports
body builds, fact replays, normalization, replay, and materialization time, and
the largest sampled build arena:

```powershell
odin run bench/provenance_profile -- bench/provenance.loke bench/workspace examples/corpus_runner.loke
```

The baseline records in the repository's `bench/baselines/README.md`, under
"Provenance normalization", hold its results and the matching `perf.ps1`
records.

### Allocation domains

| Storage | Lifetime and contents |
| --- | --- |
| Batch inputs | Process-owned source buffers and diagnostics; one syntax arena per parsed file. |
| Semantic arena | Stores, interned data, specializations, cloned syntax, and frozen constants. Incremental inputs, syntax, and diagnostics also live here for checkpointing. |
| Analysis arena | Disposable ownership/provenance graphs, reclaimed after analysis. It and the two provenance replay arenas beside it are `Scratch_Arena`s ([scratch_arena.odin](../src/scratch_arena.odin)): each reserves one large range, so the reset after each body keeps its pages instead of returning them to the system, chains further ranges for a body that outgrows it and releases them at the next reset, and takes no lock, since one thread allocates there: each thread of a [pass over the bodies](#passes-over-the-bodies) has its own. |
| CTFE scratch | Bounded frames and mutable values; escaping constants are frozen into semantic storage. |
| Emission arena | LLVM text, temporary maps, layout probes, and toolchain scratch; released with the compilation. |
| Session arenas | Copied configuration, scratch, queries, and statistics; see [sessions](#reusable-batch-sessions). |

Diagnostic strings use their list's original allocator, including diagnostics
raised during emission. Constants built outside CTFE obey the same
`MAX_CONST_ELEMENTS` budget; the backend can emit zero without constructing an
aggregate constant. Emission temporaries never become semantic annotations.

## Semantic architecture

### Package preparation and source selection

Packages are directory identities in a dependency DAG with deterministic
post-order traversal. Conditional imports require discovery, preparation, and
CTFE to cooperate until selection stabilizes.

`bootstrap.odin` binds ordinary `base:runtime` declarations into the predeclared
universe instead of synthesizing duplicate types. These include `Unit`,
`Option`, `Result`, `Shared`, `Weak`, `Uninit`, and the constructor groups
`shared` and `try_shared`. It binds the public interfaces of `base:interfaces`
the same way; `base:runtime` imports that package, so every program loads it. `Uninit(T)` is an ordinary record of one private
field that the compiler knows by name (`type_info_is_uninit`): lifecycle, zero
values, equality, hashing, and constants leave the field out, the borrow
analysis sees it as the field it is, and `check_storage_builtin` and
`check_capacity_builtin` write its selection into the typed AST, since no
source can.

### Checking and overload resolution

`check.odin` handles declarations and signatures, and `check_types.odin` type
syntax and finite size; `check_stmt.odin` handles statements, and `switch.odin`
the `switch` statement. `check_expr.odin` handles contextual typing, implicit
conversion to a destination, places, and folding; `check_index.odin` handles
indexing and slicing; `check_composite.odin` handles composite
literals; `conversions.odin` says which types convert to which;
`check_calls.odin` handles call forms and argument binding. Expected types guide
untyped constants, implicit enum members, `nil`, and typeless literals.

`overload.odin` centralizes viability, conversion ranking, tie-breakers, and
ambiguity for named groups, methods, operators, `init`, and indexing. Feature
modules supply candidates and their special constraints.

**Any check whose diagnostics may be rolled back must run as a probe.**
`begin_probe` raises `speculation_depth` and marks diagnostics; `end_probe`
discards them before lowering the depth. Probes may annotate cloned syntax but
must not enroll final-program artifacts. All such decisions ask `committing(c)`
in `speculation.odin`; `test-all.ps1` forbids reading the depth elsewhere.

Gate registry enrollment, report-once caches, and last-use annotations on that
same decision. Otherwise a rolled-back diagnostic can leave a cache suppressing
the real report. `end_probe` and `begin_commit` fail if the open probes changed a
registry; a sanctioned commit inside them may, so the snapshot they compare with
is taken again where one ends. Synthesized members may remain on a type after
probing; a committed
call, value, loop, or witness must enroll them through `enroll_synth`, including
adapter targets.

The sanctioned nested commit is `ensure_proc_typed_for_eval`: it checks a CTFE
body at depth zero between `begin_commit` and `end_commit`. A file-scope
declaration first reached from a probe is the other (`begin_settling`): it is
settled once and never checked again, so it is settled for the program, whichever
check asked. The diagnostics of both are held outside rollback and `error_count`,
so a probe that led there does not roll them back, and a body checked meanwhile,
which measures its own errors by the list's length (`errors_since`), does not
count them as its own. They are released where no declaration or body is being
checked: between packages, and by `finish_program_analysis`. A check that asks
whether anything at all was reported asks `any_error_reported`, which counts them.

Silent generic instantiation (`report = false`) is also a probe. It caches the
signature or rejection without enrollment; `promote_generic_instance` commits
the body. Bounds checked speculatively are checked again on commitment so their
diagnostics and dependencies are retained.

### Compile-time execution and generics

`const_ops.odin` supplies shared constant semantics. `eval.odin` interprets
already typed AST with bounded frames, mutation, and calls;
`eval_containers.odin` adds containers, `eval_text.odin` text, and `eval_stmt.odin`
statements, loops, and `defer`. A member the compiler writes has no body to interpret, so
`eval_iteration.odin` runs the iteration ones by the shapes the backend emits
them in: adapter views, the iterators `indexed()` and `copied()` wrap, and the
cursors of arrays, slices, ranges, and text. A map's view or cursor can be made,
but no step of one runs, since the order is unspecified. A borrow of a named
constant names one slot per constant for the evaluation, as its uses share one
materialized object at run time, and a produced value that is reached into is a
temporary slot of its own. `eval_expr` hands back an aggregate that may share the
elements of the place it was read from, as `a if c else b` does, so a value held
while other code runs is read with `eval_owned` or `eval_operand`. Aggregate
assignment deep-copies, except that slices share elements and pointers share
targets. `eval_memory.odin` charges each block to the memory
limit until it is released and reuses released blocks by size class. Returned
frames, assignment scratch, and integer temporaries are released; a value is
not, since copies share its digits and elements, so it stays charged until
evaluation ends. A growing container therefore keeps room to spare in its block
(`eval_splice`), and a read of a folded constant makes only the part it selects.

A bound is asked when a record is instantiated, and reads the methods the
`impl` blocks declared so far give its arguments, so a file-scope block must be
declared before anything resolves a field that instantiates, and before a bound
asks for the members of its subject. `prepare_package` therefore declares a
package's blocks in two steps:

1. The blocks `declare_impl_block` can declare without resolving anything, in
   file order. A block on a generic application is registered for the instances
   (`register_generic_impl`), and so is one on an alias declared as an
   application, whose declaration `impl_subject_application` reads as written
   instead of evaluating. Any subject `resolve_type_shell` reads is declared on
   that type: a nominal type's name, or an alias's, under pointers, slices,
   dynamic arrays, maps, and arrays of a literal length. A record named this
   way is its shell, with its fields unresolved, so the L0409 check against the
   fields waits for `resolve_impl_signatures` (`reject_shell_clashes`).
2. The subjects left, which have to be resolved and may instantiate: a member
   of another package, a procedure type, an anonymous record or union, a `dyn`
   view, an array of a named length, or a generic application inside one of
   these. They are queued in file order (`declare_queued_impl_blocks`,
   `Compiler.impl_queue`) and declared in turn.

A failed attempt cannot be retried once more blocks are declared: a rejected
instance stays cached, and a declaration checked on the way is settled for the
program (`begin_settling`). So the order is never found by trying. In the
second step the lookup that would miss a block declares it first: every lookup
of a type's members (`member_candidates`, `find_member`, and `slot_candidates`,
which a bound's slots go through) calls `declare_impl_blocks_on`, which
declares the queued blocks whose subject may be a way to write that type
(`type_syntax_may_denote`, read off the syntax as `resolve_type_shell` reads
it). Only those are declared ahead of their turn: a block on another type may
need the very block whose subject led to the lookup, and trying it then would
reject it for good. A block whose subject is being resolved is skipped
(`Item_Impl.declaring`), and what is declared this way is settled at file scope
(`begin_settling_file_scope`), as an operator declared from a lookup is. The
blocks `resolve_package_operators` still has to declare, those a quiet attempt
left because their subject may need an operator, are that phase's queue.
`generic.odin` owns inference, specialization, `where` checks, caching, and body
commitment, with parametric aliases in `generic_alias.odin` and `impl` blocks in
`generic_impl.odin`. An instance that refers to one still resolving its fields is
queued, and gets its blocks with it; and a lookup in an instance whose blocks are being
installed first evaluates the bounds of the members it may find
(`settle_installing_members`). So no bound's answer depends on what was declared or
instantiated first. Procedures and records are monomorphized with definition-site
lookup; caller-local extensions cannot change a specialization. Human-readable
arguments and bounded diagnostic names are separate from `const_key_text`
cache encodings.

A method whose signature applies the block's type to an argument built around one of
its bare `$` names would make every instance need the next one. When a block is
registered, `mark_growing_methods` sets `Expr_Proc.grows` on each, from the written
syntax, and `proc_signature_is_generic` then makes the method a template with
no parameters to infer, instantiated by the calls that select it.

### Ownership, lifecycle, and provenance

`hooks.odin` classifies managed types and lifecycle operations. Checking selects
clone/move behavior and records copy costs. A [returned
construction](design.md#returned-constructions) is settled there too:
`mark_returned_value` marks the value a `return` returns and the names it
writes once, reading a literal's bare key by the literal's type as checking
will, each construction passes the mark to its operands as it checks them, and
`transfer_sole_returned_name` wraps an eligible operand, or the value a wrapped
success return takes, in an implicit move before the copy site is classified.
Before liveness analysis,
`settle_last_uses` rewrites eligible last-use clones as ordinary moves, outside
probes. Its candidates are the bound value of a binding or an assignment and,
from `note_bound_operands`, the operands of a construction bound there that the
statement names once; both are judged by the same read solve. Allocating-copy
diagnostics wait for that decision. `lifecycle.odin`
then settles initialization, liveness, and cleanup slots. All locals have
initialization state; only managed locals need scope-exit cleanup.

`lifecycle_of` caches its first answer for a type, so every hook must be known
before an answer is kept. A file-scope block is declared in `prepare_package`, and
nothing is kept while that or `activate_when_items` runs. A generic instance
declares the members of all its blocks and evaluates its hooks' bounds before any
other member's, and nothing about it or what holds it is kept until those bounds
are evaluated (`Type_Info.hooks_resolving`). A body-local record takes its hooks from
the statements after its declaration (`hoist_local_lifecycle_hooks`), with their
signatures waiting for the block's own statement.

Normal exits and panic unwind consume the same cleanup facts. Where `defer`
is registered, CFG construction models a possible panic at each statement, a
deferred one included, at each operation after a move or a copy that may become
one, at each repeat of a loop's header, and at each `drop` hook a scope's end
runs, and walks the applicable cleanups. Unwind blocks record liveness for provenance but
do not report lifecycle errors or add normal-path cleanup points.

A `return`, `or_return`, `break`, or `continue` writes the cleanup it owes in place, up to eight
registrations. One that owes more starts a block at each, and a later exit to the same destination
branches into the block of the first registration that owes the same rest (`leave_scopes`,
`Exit_Chain`), so n managed locals with an exit after each cost n drops rather than n * n / 2. A
debugger and a panic's trace show shared cleanup at the end of the procedure or the loop. The
returned value is registered for the unwind by each exit, and handed over to the registration that
the shared block ends (`unwind_hand_over`), which keeps a replay newest first.

`borrow.odin` and the `borrow_*` files beside it track two related facts:

- **Root provenance:** which storage a view, pointer-like result, or aggregate
  carrier borrows; checks exclusivity, invalidation, retention, and escape.
- **Region provenance:** which allocator backs an owner or borrow; checks
  escape and reset. A clone may still retain its source's regions through
  shared strings, even when container storage uses the destination allocator.

Both run over the [disposable graphs](#disposable-control-flow-graphs) built
from the [normalized input](#normalized-provenance-input). The mechanism of
each concept is described at its owner; the table says where to look. The
`provenance_*` cases in `tests/` and `borrow_matrix_test.odin` are the
behavioral controls for all of it.

| Concept | Owner |
| --- | --- |
| Access through carriers: the hops to a place, the caller slots a loan of a parameter, or of what a global leads to, stands for, the reborrow a loaded copy takes, and whether an index may write what it indexes | `prov_read_through_carrier`, `prov_place_hops` in `provenance_places.odin`; `prov_bind_lent`, `prov_caller_slots`, `prov_view_element` in `provenance_parameters.odin`; `prov_enter_global`, `prov_expr_may_write` in `cfg_provenance.odin`; `prov_reborrow_loaded` in `provenance_reborrow.odin` |
| Place loans, taken by a borrow, slice, traversal, switch, or `inout` receiver of a place reached through carriers, and the constant view element one is in | `Prov_Place_Loan`, `place_bit`, `Prov_View_At`, `view_elements_apart` in `borrow.odin`; `check_place_loans` in `borrow_report.odin`; `prov_place_loan`, `prov_view_at` in `provenance_places.odin` |
| Divisions: the chunks of a `chunks_mut` traversal and the halves of a `split_at_mut`, the marks saying which part a value is in, and the place loans that are apart for being in different parts | `Prov_Division`, `division_bit`, `Prov_Kind.Chunk_Step` in `borrow.odin`; `in_another_part` in `borrow_report.odin`; `prov_bind_chunk` in `cfg_provenance.odin`; `prov_divide_halves` in `provenance_results.odin`; `prov_parts_reached_through` in `provenance_places.odin` |
| Access events, the places a slot's definitions may point at, those reaching a borrow, and their merging | `prov_access_through`, `Prov_Slot.offsets`, `prov_note_offset`, `Prov_Reach`, `prov_reaching_offsets`, `prov_union_offsets` |
| Where a value may point once solved, and the place loans it came through | `Row_Bits`, `Prov_Pointing`, `settle_pointing`, `came_through` in `borrow.odin`; `accessed_apart` in `borrow_report.odin`; `prov_add_pointing` in `provenance_offsets.odin` |
| What a block keeps of the solver's tables, in pages shared with its neighbors, and each row of reaching loans or reborrows once | `Flat_Table`, `table_load`, `table_keep`, `reach_row_written`, `reach_settle`, `reach_load`, `Interned_Rows` in `borrow_tables.odin` |
| The order a fixed point visits blocks in: along the flow, or against it, so that a block many paths meet in is visited once for them | `Block_Queue`, `block_order` in `cfg.odin` |
| The loans of a deferred statement, the same ones whichever exit runs it | `loan_of_deferred`, `prov_new_loan` in `cfg_provenance.odin` |
| Where in what a parameter reaches a value was loaded from, past the loads its loans tell apart | `Positions`, `lent_where_accessed`, `copied_where_read` in `borrow_positions.odin`; `lent_to_a_holder`, `shared_depth_precision` in `borrow_report.odin`; `prov_paths_below` in `provenance_parameters.odin` |
| What one global holds of another's storage between bodies | `check_standing_borrows`, `Standing_Borrow`, `Standing_Summary`, `Standing_Event` in `provenance_standing.odin`; `prov_standing_call` in `provenance_global_effects.odin`; `prov_standing_content` |
| Two read-only pointers a caller gave, or a global holds, that lead to one mutable carrier | `prov_lent_cells`, `prov_lent_pairs`, `prov_lend_twice`, `lending_globals`, `check_lent_twice` in `provenance_lent_twice.odin`; `Flow_Graph.lent_twice` |
| What a call hands back or stores of what a global leads to | `Lent_Global`, `prov_lent_borrow` in `provenance_results.odin` |
| What a load reads below the storage its carriers name, where one points below the whole of it | `prov_load_places`, `Prov_Event.load_places`, `load_pointee_content` |
| Publication: a store through carriers, or what a call leaves of a `stored` argument | `publish_into_loan`, `publish_into_caller`, `read_caller_slots`, `resolve_content_reads`, `link_landed_stores` in `borrow.odin`; `prov_link_landed` in `provenance_reborrow.odin`; `prov_link_retained` in `provenance_retention.odin` |
| What a slot holds of a carrier stored into it: its type's capability, or, for a slot standing for every carrier below a path and for the temporary holding a result whose contract merged paths, the most any carrier there may have | `Prov_Held`, `prov_held_as`, `prov_held_below`, `prov_held_in`, `prov_slot_takes` in `provenance_reborrow.odin`; `slot_carrier_type` in `borrow.odin` |
| What a call moves between the carriers an argument holds, and what that does in the caller | `Carrier_Move`, `settle_carrier_moves`, `copies_outlast_body` in `borrow_summaries.odin`; `call_carrier_moves` in `callback_summary.odin`; `rearrange_carriers`, `names_own_carrier`, `carrier_may_land_in`, `link_landed_stores` in `borrow.odin`; `prov_call_carrier_moves`, `prov_link_copied_carriers` in `provenance_retention.odin` |
| Written-argument regions, by parameter and by path, and by which carrier of a record passed by value | `param_writes_caller`, `Compiler.written_summaries`, `Written_Summary`, `Prov_Region_Content`, `prov_parameter_carrier_path`, `prov_contents_held_at`; stored where only the loans say, `prov_region_left_through`, `note_region_left`; in a view's subject, `prov_view_subject_left` |
| Region shapes and queries of a value's fields | `region_field_shape`, `Region_Query`, `prov_result_region_at`, `prov_result_region_fields` |
| Copies and clones | `Prov_Region_Copy`, `prov_copied_region_at`, `prov_clone_region_at`, `prov_define_value_regions` |
| Implicit failure returns | `prov_error_region_fields`, `Expr_Propagated_Error` |
| Temporaries, resets, and the cleanup walk | `Flow_Graph.temp_roots`, `Flow_Graph.held_owners`, `end_temp_roots`, `emit_cleanups` in `cfg.odin` |
| Written aliases: what a local's carriers may reach | `Written_Alias`, `written_aliases`, `prov_written_targets`, `prov_call_written_aliases`, `WRITTEN_ALIAS_DEPTH` |
| Which paths a result's loads through a parameter go along: the first load's, and below each of those the last's where each load between reads one carrier, and the routes a caller loads along | `param_load_shape` in `carrier_shape.odin`; `Load_Paths`, `carrier_below`, `last_load_shape`, `result_load_routes` in `result_summary.odin`; `Prov_Loan.last`, `merge_param_load_paths` |
| What a call leaves in its arguments | `prov_leave_region`, `prov_region_escape_into`, `content_loans`, `prov_mutable_reach`, `prov_load_writable` |
| What a body leaves of a global in an argument or another global, and what a global stores, crossing calls, and callbacks | `Compiler.global_borrow_writes`, `Lent_Global`, `call_borrows_left`, `Result_Dependencies.contents`, `Callback_Write`, `Callback_Read`, `CALLBACK_RESULT`, `prov_callback_result`, `prov_callback_returned` |
| Global write and read effects and the callbacks a call passes | `compute_global_writes`, `Body_Summary`, `Called_Parameter`, `Callback_Summary`, `call_parts`, `indirect_call_targets`, `callable_type_targets` in `global_effects.odin`; `prov_copy_effects`, `prov_effect_call` in `provenance_global_effects.odin`; `Expr_Base.copied_as` |
| What a call the language makes itself may do with the value it is given | `prov_give_implicitly` in `provenance_tasks.odin`; `prov_key_effects`, `prov_equality_effects`, `prov_hash_effects`, `prov_iteration_call_effects` in `provenance_global_effects.odin` |
| What a body reaches of its parameters in a window of its own, and what a call gives it there | `Window_Summary`, `settle_window_summaries`, `window_of_part` in `window_summaries.odin`; `prov_task_arguments`, `prov_give_beside_tasks`, `Prov_Kind.Task_Argument` in `provenance_tasks.odin`; `check_task_argument` in `borrow_tasks.odin` |
| Thread summaries for `parallel` blocks | `compute_thread_summaries`, `body_global_reach` in `thread_summaries.odin`; `thread_fact_bodies` in `global_effects.odin`; `Body_Summary.reach` and `use`, `Effect_Program.thread_bodies`, `Compiler.thread_facts_pending`, `thread_summaries_wanted` |
| Bounded merges and the diagnostics that say *may* | `precision.odin`, `Carrier_Path.cut`, `PROV_OFFSET_LIMIT`, `PROV_OFFSET_TOTAL`, `L0641`, `L0646`, `L0647`, `L0730` |

Keep these contracts:

- **One walk reads every carrier access.** A load, borrow, store, or switch
  subject of a place reached through carriers goes through
  `prov_read_through_carrier`, outermost carrier first, and emits a `.Through`
  event with the carriers, the path below their pointee, and whether it reads
  or writes. Locals and parameters behave alike: a parameter's caller storage
  has no content of its own, so its loan gets caller slots standing for what
  that storage holds. A new place form changes the walk and its tests, not
  the solvers.
- **A place reached through carriers takes a place loan, not a root loan.**
  Which storage the carriers name is known only to the solve, so a borrow,
  slice, traversal, switch, or `inout` receiver of such a place snapshots the carriers and is
  checked against later accesses by path overlap (`check_place_loans`); a
  borrow's conflict is `L0641`, a switch's `L0511`. A view's paths name no
  element, so a place loan or `.Through` event in `s[k]`, with `s` a named
  view and `k` a constant, also records that element (`Prov_View_At`,
  `prov_view_at`). Two such accesses are apart when, for every loan both
  carriers hold, both elements are known and differ (`view_elements_apart`):
  a view parameter's element is its index relative to the parameter's own
  loan, and a local view's is worked out from where the view starts in the
  range a fresh borrow lends, from the definitions `solve_view_defs` finds
  reaching each access, as for a store (`view_element_in`,
  `view_start_of`).
- **Parts of a division are told apart by what a value holds, not by its
  name.** The chunks of one `chunks_mut` traversal never overlap, nor do the
  halves of one `split_at_mut`, but every part holds the same loans, so a
  place loan in one would be held against a carrier viewing another. Each
  division (`Prov_Division`) has two marks, bits of a reach row after the
  place loans'. A half is marked where the call makes it
  (`prov_divide_halves`), and a chunk where its loop binds it
  (`prov_bind_chunk`), after a `Chunk_Step` event has turned every mark of the
  chunk bound until then into the traversal's mark for an earlier chunk. A
  definition copies its sources' rows, so a copy of a part, a view taken
  inside it, and the snapshot of a place loan below it carry the mark on.
  `check_place_loans` passes over a carrier holding one mark of a division
  when the loan's snapshot holds only the other (`in_another_part`); a
  traversal's loan is told apart only from the chunk bound now, as its
  snapshot says where the place last lent is. Marks say nothing of a second
  division of the same storage, whose parts are no parts of the first. That
  is the links' work: a place loan in a part reborrows the part
  (`prov_parts_reached_through`), so the source stays suspended while the
  loan is held, and `in_another_part` asks for that reborrow. A new kind of
  division needs its parts marked where they are made and linked to what
  they divide, not a new check.
- **Paths are below the pointee, and bounded.** Slot offsets, place-loan
  paths, written-alias paths, and region content paths all start below where
  the carriers point, so a write lands only where it names. Each offset
  records the carrier slot whose storage it was reached in (`Prov_Offset`),
  and offsets merge past eight places of one such storage or 64 in all; place
  loans and `.Through` events take their paths in every storage the carriers
  name. A slot's offsets gather every definition's, so a named slot whose
  definitions point into several storages, as `p` for `p := s; ...; p = t`,
  is taken where a borrow goes through it to point where the definitions
  reaching there do (`prov_reaching_offsets`); the solve adds what the walk
  has not met. The definitions reaching are found
  walking back over the blocks linked so far, carrying the set of places they
  point at rather than the definitions themselves, so neither how many there
  are nor how many blocks lie between them is limited. What reaches a finished
  block's end is kept for later walks (`Prov_Reach`), and each borrow walks only
  blocks none kept. A block gaining a predecessor, as a loop's head its back
  edge, or a definition drops only what was kept for it and the blocks after it
  (`prov_reach_invalidate`). Past 127 places of the slot, above the 64 the
  specification asks for, the borrow takes the gathered offsets.
  Alias paths stop at `WRITTEN_ALIAS_DEPTH`; a truncated path carries the
  precision marker, so `L0646`, `L0647`, and `L0730` say the borrow *may* be
  there, and recursive cursors converge. A walk over written aliases also cuts a path at the
  first step that a record, union, map, or array of its storage's type does not
  have, so the path names all of the place before it, and finds a place it
  visited by hashing (`prov_first_alias_visit`): a view known only to point
  into a writable parameter would otherwise lead back into that parameter at
  every path up to the depth. A place loan or `.Through` event made
  from merged offsets (`Prov_Slot.offsets_merged`) carries
  `Precision_Limit.Places`, and one from offsets of several storages that do
  not cover each other `Precision_Limit.Storages`, so its `L0641` or `L0511`
  says the reborrow *may* cover the place and names the limit.
- **A value's row says where it points and what it came through.** Beside its
  loans, a slot's row holds a bit per place its value may point at (`Row_Bits.at`),
  one for the whole of what its loans name, and per place loan whether the value may
  have come through it and whether it may have come some other way, so a value came
  through a loan on every path only with the first bit alone (`came_through`). Each
  place loan, and each call result handed back below its argument, has a
  `Prov_Pointing`: the walk gives the places it knows, and the solve adds those it
  finds the carriers' values pointing at, with what the borrow came through to each
  (`settle_pointing`), and walks the blocks again until none grows
  (`solve_reaching`). More places can mean less read by a load, so a block walked
  many times only adds to what left it (`REACH_VISITS_UNJOINED`). An access
  conflicts with a place loan where some borrow its carrier may hold is at an
  overlapping place and did not come through the loan (`accessed_apart`).
- **A store through carriers is a `Publish` event.** It joins what is stored
  into the slots of each storage the carriers' loans name. Where they name one
  place with one live loan of exact path, the slot of the stored type at that
  place, or of each carrier inside a stored record, is replaced, as a store to
  the place itself replaces it (design.md "Values that contain borrows"). A
  local view's loan names the range it lends, so `s[k]` with a constant `k`
  names one element of it only where every definition of `s` that takes the
  loan and may reach the store agrees on where `s` starts in that range: the
  borrow itself, or a constant reslice of such a view, and nothing borrows
  `s`. Which definitions reach the store, and each reslice, is a
  reaching-definitions pass over the views stores name
  (`solve_view_defs`), so `s = s[mut 1:]` before a loop is known there, but
  not inside it, where the reslice reaches itself and moves the view each
  round, and not in a multiple assignment that also writes `s`
  (`Prov_View_Def`, `prov_local_view_element`, `view_start_of`). Where a
  reslice reaches itself, the starts are the least fixed point over the
  definitions, so `s = s[mut :2]` in a loop keeps the start. The lengths
  settle first, in a fixed point of their own (`view_start_lengths`), as a
  length still short would otherwise look like a reslice past its source. The
  definitions need not agree on its length, as an index past a shorter one
  panics, and a fresh borrow whose end is not constant, as `d[mut :]` of a
  dynamic array, lends from its constant start on (`Prov_View_Def.open`). A
  load out of such an element reads that element's slots alone
  (`Prov_Event.element`, `view_element_loan`). A parameter's loan publishes into its caller slots,
  so the parameter itself holds nothing stored. A view parameter's slots
  stand for every element, so only a store into one element, `s[k]` with a
  constant `k`, lands in slots of that element (`prov_view_element`) and
  replaces what they hold. Any other store through a view parameter's loan, as
  `s[k]` with a variable `k`, or through another carrier that names it, lands
  in the slots standing for every element and in those of each constant element,
  and replaces none (`publish_into_loan`). A pointer into one element counts as
  naming it wherever every borrow its carriers may hold is of that element
  (`carriers_element`). A container operation on a receiver
  behind a carrier stores the same way (`prov_publish_contained`). A record
  whose carriers each have one type on their path lands as they would. Once reach
  has settled, each carrier the store copies is linked as a reborrow to the slots it
  landed in (`link_landed_stores`, `prov_link_landed`), from that store on
  (`Prov_Reborrow.from_store`), and only a store whose every copy is linked there
  skips the parameter itself (`Prov_Event.linked`). The walk says where a load's or a
  store's carriers point (`Prov_Event.load_places`, `Prov_Event.place_path`) from the
  definitions it has met, so the solve adds the places their values may point at there:
  for a carrier read back out of storage, stored through a pointer, or defined over a
  loop's back edge after the walk met the event (`gather_carried_places`). A store with
  such a place lands at each and replaces nothing (`publish_settled`). A store to one place ends what
  was taken from what it replaced, unless it stores what it read there
  (`end_links_of_value`), which for a slot with many reborrows asks each interned row
  about them once (`row_holds_reborrow_of`). Which reborrows each slot's value may have come through is
  solved last, as it depends on every link (`solve_links_held`): a slot holds a row with
  a bit per reborrow, which a copy passes on, and each distinct row is kept once, so a
  block holds only a handle per slot. A use of a carrier conflicts with a live slot
  holding one of its reborrows (`live_reborrow_of`), unless the use loads only through
  that slot or through what was loaded below its current value on every path
  (`Loaded_Below`, solved with the links held), as a stepped cursor's `cur^.next^.next`.
  A parameter's loans tell apart the storage `CARRIER_DEPTH` loads lead to, and the last
  stands for every depth from its own on, with a caller slot for each carrier path there
  (`prov_paths_below`); a cursor stepped in a loop holds the loans of every depth. So before
  a conflict over what one slot or loan stands for is reported, the solve asks where each
  value was loaded from (`Positions`): the loads from a parameter, or from a value nothing
  more is known of. Two values whose loads cannot have been the same point at different
  storage, as no mutable path reaches one place twice when the body begins, and a load that
  may read what an earlier store or call left starts from a value of its own. Two positions
  that differ may still be one place, since a call says less of the loads it made than an
  expression does, and an index less than a constant. It is solved for a body only
  when first asked. Where it cannot say and the shared loans are the last ones, the
  diagnostic names the limit (`shared_depth_precision`).
  A deep load, as a call's use of all an argument reaches, is none either where it finds
  the carrier only through those slots, which it is asked again with them emptied
  (`deep_load_reaches_beside`, `load_reads_without`), and no load is a use of what
  another load of its own expression copied into a temporary. A store through a `foreach` loop's `&mut` binding
  also lands in the element it names, whichever that is, joined into what each
  holds (`Prov_Traversal`, `prov_publish_traversal`): by path into a source that
  is a named place, otherwise as a `Publish` through what the traversal holds. A
  user's iterator says nothing of where it lends, so a store
  through its binding lands by type (`Prov_Traversal.lent`,
  `Prov_Event.lands_by_type`): in any slot of the source that could hold it, and in
  any such slot where the source's mutable carriers lead. What a call leaves of a `stored` argument publishes
  the same way, linked by the solve to the slots it lands in
  (`prov_link_retained`); as for a copy, a named read-only reborrow
  linked there is extended rather than suspended (`Prov_Reborrow.passes_on`). A `static`
  argument is left in the globals the call writes as well (`prov_retain_into_globals`).
  Publishing into a parameter's own storage what it already holds retains
  nothing, so `summarize_body` records it instead: `Compiler.carrier_moves` says
  per parameter which carrier types may move there, each with the type of the carrier
  that held what it holds (`Moved_Carrier`), as `[]int` for the `^int` of
  `s^.p = &s^.xs[0]`, and whether a mutable one may be left in two places. A store copies when what it read stays where it was,
  and the copy counts only if one of the parameter's slots still holds a link from
  another at an end of the body, which the links solve says, or a place loan taken
  through another (`copies_outlast_body`):
  a later store over either place ends it, as a swap through a temporary does. A call emits a `Rearrange` joining what the
  argument's carriers hold (`rearrange_carriers`). For a copy the solve also links
  the carriers it reached as reborrows through a hub, those of a type stored of those
  of a type read, and so of each other where the two are one type, which
  hold from that `Rearrange` on (`Prov_Reborrow.from_store`), so an earlier use
  conflicts with nothing, and only a store replacing one ends them. A copy of a
  read-only carrier that may come to hold a reborrow is linked as pending, and the
  solve keeps those whose source does once every link is made
  (`prov_settle_pending_reborrows`), as the walk cannot see all of them.
- **A reordering moves carriers.** Each value of an assignment that only reorders
  its targets (`prov_assign_permutes`) still reborrows what it read, and the place it
  lands in reborrows that, so what a carrier was copied from goes on to where it went.
  But the reborrow it took from the place it read is `Prov_Reborrow.moved`: a walk
  starting at that place passes over it, as what the place holds afterwards is
  another carrier, and a walk reaching the place follows it. Reads of the statement
  come before its writes, so a later read of a target finds the old value too. A `&mut`
  traversal's binding is the element, so what its read of the elements took
  (`Prov_Reborrow.names_element`) does not go on with a carrier moved through it.
  Over a carrier, or a place reached through one as `values^`, a step loads what the
  element it lends holds (`walk_foreach_binding_provenance`), and the loop keeps no copy
  from an earlier step in use.
- **Storing a carrier back links nothing.** Storing what a place holds into that
  place leaves it as it is, and one read from below it, as `list.next^.next` for
  `list.next` (`prov_reads_below`), replaces the carrier it was read through, so
  neither is linked to where it lands, whether the place is reached through carriers
  or through a traversal's binding.
- **A dynamic array's first elements have carrier paths of their own.**
  `carrier_shape_walk` gives each of the first `CARRIER_ARRAY_ELEMENTS` a step
  and every later one a shared one, unless that would pass `CARRIER_WIDTH`, when
  the whole type falls back to one wildcard element per dynamic array. A store
  at a constant index replaces that element's slot, and so what moves an element
  must say so: `prov_call_carrier_moves` emits a `Rearrange` for `insert`,
  `remove`, `remove_unordered`, `swap`, and the sorts. Region facts are
  flow-insensitive and could not follow that move, so they stay wildcards
  (`Proj_Step.shifts`, `prov_region_path`).
- **A store that may leave a value keeps it live.** A `Def` joining its slot's own
  value, as a store at a path naming many places does, neither ends that slot's
  liveness nor what was taken from it (`run_live_event`, `run_links_held_event`).
- **A slice literal's hidden array is lasting storage.** Its content slots have no
  symbol, but count as a local's wherever a stored carrier is told from a temporary
  (`prov_slot_is_stored`, `Prov_Slot.kind`).
- **A call keeps live what the storage it is handed holds.** `Prov_Event.hands_on`
  marks a call's use of its borrowed arguments. `with_held_content` follows the
  loans they hold to each root's own slots (`loan_own_slots`), and on through any
  carrier there, and keeps those slots live without using them
  (`Prov_Event.keeps_live`, `Slot_Use`). What they borrow lasts, and no reborrow of
  what they came from is suspended by it, so reading one element is no use of
  another. Other uses of a carrier keep nothing held there live: a load reads
  the slots it names, and a copy reads none.
- **A printed slice or pointer to plain data is only read.** Wherever it is held, a
  field, an element, or behind a carrier, printing it takes a read-only reborrow of
  it, as a `[]T` parameter would (`prov_type_is_plain_view`), and a `reads_only` read
  of a mutable carrier out of storage reborrows that carrier read-only
  (`prov_project_content`, `prov_reborrow_loaded`). A distinct pointer may have a
  `format` that writes through it, and one whose pointee holds borrows lets what
  prints it write through those, so both stay lent.
- **A call uses what each argument leads to.** However an argument is passed, one deep
  `Load` of it reads every mutable carrier it leads to (`prov_load_reached`), so a live
  reborrow of any of them is a conflict: for a carrier or a record where the argument is
  evaluated, and for a place, a view, a closure, or what a hook is given where the code
  runs (`prov_write_held`). A new way to hand code a value needs one of the two.
- **A call uses at once what its arguments reach.** After its arguments, a call that
  may run a program's code emits one deep `Load` of all of them
  (`prov_use_reached_at_once`, `Prov_Load_Kind.At_Once`), and one handed a record by
  value uses what the record's carriers reach (`prov_use_reached_in_record`). Being later than each argument,
  it keeps what it reads live for them, whatever their order, and `live_reborrow_of`
  also counts what it reads itself as in use. A source found only through what was
  reborrowed from it does not count (`at_once_reaches`): a copy points where its
  source does, so that only says the copy's loan names storage holding the source.
- **A call's result copies what it was loaded from.** What a result takes from the
  storage an argument reaches is a deep `Load` into a temporary (`prov_load_deep`),
  for each load of its contract or, without one, for all a procedure's arguments
  reach (`prov_escaping_actuals`). Given the result's type (`copied`), the temporary
  is `loaded` and holds what the result does (`prov_slot_takes`), so the solve links
  it to each mutable carrier it read as it links a written load
  (`prov_reborrow_loaded`): read-only where the callee weakened the copy, which
  only a deep load into a `loaded` slot can have. A result of several carriers is
  one such temporary copied to each of its paths, which does not suspend it for the
  next (`Prov_Reborrow.passes_on`). An operation of the compiler's own, as a
  conversion or `make`, hands back its operands and is given no `copied` type.
- **A call's mutable loans start after its arguments.** design.md "Weakening and
  reborrows" reserves the loan an argument takes for its call. Where the argument
  is evaluated the walk takes a read-only hold of its place (`prov_reserve_place`,
  `prov_reserve_through`, `prov_reserve_carriers`) and runs the code that takes
  the mutable loan there too, but lifts the events it emits out of the block
  (`prov_begin_reserve`, `prov_end_reserve`). `prov_start_reserved` ends the holds
  after the last argument and appends each lifted list in evaluation order, so
  the solver sees the loan start at the call. A hold's access carries the access
  the call makes (`Prov_Event.starts`), so a borrow in use where the argument is
  evaluated is reported as it was, and `reserved` on a loan, reborrow, or place
  loan words the diagnostic. The events go back in place, which is the old
  behavior, when a later argument writes the named carrier the place was reached
  through (`Prov_Reserved.watched`), since the place was computed before that
  write, and when the lifted code recorded effect operations that cannot be
  moved (`Prov_Reserved.kept`). A lifted event that runs after other code carries
  the call's span (`Prov_Event.reserved_call`), so its diagnostic gets a note at
  the call, and it reports nothing when a diagnostic was already reported inside
  the call, as a later argument's conflict with the hold is. What the result has of
  such a loan is a second one, read-only where the result only reads
  (`prov_handed_back`), so that weakening it says nothing of the argument.
  `provenance_reserve.odin` owns this. A place reached through carriers is found
  again where the call starts (`prov_place_reservable`): the named carrier is
  read again and the others loaded through it, and no index is evaluated twice
  (`again` in `prov_reach_hop`), so an index that calls a procedure, or looks up
  a map's key, is no obstacle. Where the argument is evaluated such an index
  runs after the carrier was read, so the carrier is captured (`prov_capture`),
  read-only for the hold, and the hold of a captured or loaded carrier is a
  reborrow made once the place is complete (`prov_reserve_carriers`), so that
  the index's own use of the carrier is no conflict with the reservation. Where
  the index or a bound itself wrote a carrier the place is reached through, the
  call uses what was captured instead of finding the place again
  (`prov_begin_evaluation`, `prov_end_evaluation`).
- **What is evaluated is kept as it was.** A walk returns the slots of the
  variable an expression names, which a later write redefines. Where what is
  evaluated next may write it, `prov_capture_before` copies those slots into
  temporaries: a sliced or indexed operand before its bounds or indices, and each
  value of a declaration or assignment before the values and destinations after
  it. A `foreach` captures a source that is no place (`walk_flow_foreach`), while
  a place is read again at each step.
- **A place found in owned storage is held until it is used.** design.md
  "Evaluation order" reserves an indexed or sliced operand while its index or
  bounds are evaluated, and a compound assignment's destination while its right
  operand is, where the place lies in storage a dynamic array, a map, or a box
  owns (`in_owned_storage`) and what is evaluated may run a program's code.
  `prov_hold_place` takes the hold, a read-only loan of a named place or a place
  loan through the carriers reaching it, and `prov_end_hold` uses it once more
  after the index, so anything between that writes the place or its owner
  conflicts. The subscript walks take it for every reading, writing, and
  borrowing path (`prov_walk_subscripts`, `prov_walk_segment`,
  `prov_walk_slice_bounds`), and `walk_flow_assign_provenance` for a compound
  destination, which it walks before the right operand
  (`Flow_Graph.prepared`). A multiple assignment's destinations are walked and
  held the same way while those after them are prepared
  (`prov_assign_destinations`), and again around each earlier write that runs
  a setter or a `drop` hook (`prov_hold_unwritten`), never across the plain
  writes, which a swap needs. `Prov_Reservation` words the diagnostic. The
  lifecycle walk orders a compound assignment the same way, and uses the
  destination's root again after the right operand
  (`walk_flow_assign_lifecycle`).
  The emitter and the evaluator read a dynamic array's storage and length after
  its index (`emit_dynamic_element_address`, `eval_place`), and a sliced string's
  after its bounds, so an operand that is not in owned storage needs no hold.
- **A built-in operation's operand is borrowed until the operation runs.** The
  emitter keeps a string's data pointer and length, not a copy, while it
  evaluates the operands after it. `prov_walk_operand` borrows such an operand's
  place, and captures the loans of the views a comparison or concatenation reads
  (`comparison_reads_view`), when a later operand may run a program's code. It
  follows a chain of text `+` as `emit_text_concat` does, since that evaluates
  every operand before it reads one.
- **A printed view through a mutable call result holds its loan for invalidation
  only.** A slot marked `Prov_Slot.read_only_hold` conflicts with no read of what its
  loans lend, as a read does not move what is viewed, and with any write or further
  mutable borrow (`prov_view_through_carrier`, `place_loan_use`).
- **Owners, handles, and fields stay apart.** Region facts are kept by path,
  and backing dependencies apart from payload dependencies: a record's fields,
  a container's elements and backing, a shared handle's control block and
  payload, and a union's variants each have an entry of their own. A read through
  a carrier whose targets are not all known is in what the carrier views, and names
  an allocator the analysis cannot name only when what it reads holds one
  (`prov_unknown_target_read`), so a handle beside an owner in the pointee backs
  none of it. Written-argument summaries keep the owners' part apart from allocator
  handles (`Written_Summary.owners`) and keep each part at the path the body
  wrote (`Written_Summary.content`); a copy within one argument is a copy
  entry the call resolves in its caller, its source's path stopping at
  `WRITTEN_ALIAS_DEPTH`, as a store may read its own copy. A copy of all at a source
  path covers one from below it (`prov_region_content_covers`), or a parameter written
  with a value made from its own part, as `self.adopt({storage = make(..,
  self.storage.allocator())})`, would gain every path of up to that depth over the steps
  it reads, a number exponential in it. A carrier keeps no region
  where it is held, so a row that went through one of the parameter's carriers has a
  path starting at that carrier (`prov_parameter_carrier_path`), whether the record is
  passed by value, behind a pointer, or `inout`, and a call lands the row only where the
  argument's carrier there leads (`prov_contents_held_at`). A read below what a
  parameter names has no path in it (`Written_Alias.loaded`), so it takes the parameter's
  region marked as read below (`Region_Set.loaded`), as does a read of a carrier out of
  the parameter, a record parameter's included, and a call substitutes that with all its
  argument's carriers reach (`prov_reached_regions`); the parameter's region unmarked is
  only what the argument names (`prov_substitute_region`). The set also says what was
  read of each parameter (`Region_Read`), apart for what the argument names
  (`Region_Set.named`) and what its carriers lead to (`Region_Set.below`): a value
  holding owners alone takes only what the owners there are in, not what the handles
  beside them name, and what a call through a `dyn` slot may build takes the handles alone
  (`prov_argument_handles`). A read of a carrier leaves that open, as does a carrier parameter's
  own region, seeded as what it views (`prov_parameter_read`), a record parameter read
  whole (`prov_region_for_symbol`), and a value holding carriers read through a pointer
  parameter (`prov_merge_read_through`); a read through the carrier, or through a local
  copy of it, decides it (`region_read_through`), and so does a call the value is passed
  to, by what the callee's summary says it read at each level
  (`prov_substitute_region`). A decided read never narrows, so an owner the body built
  with a handle it read still stands for that handle. What a carrier a call returned
  views is what its summary's result dependencies take of each argument, as a view,
  substituted as any region is (`prov_call_viewed_region`). A parameter that is or holds
  a carrier is a target standing for the caller's storage, read-only or not
  (`prov_target_stands_for_caller`), so a copy of its carrier held in a record the body
  builds still leads to what it views; only a writable one is ever stored through. A swap or sort records a copy of any
  element to any element (`prov_store_permuted_region`), and a summary leaves such
  a copy out of its whole-argument union, since it leaves the argument nothing new,
  so it is no store through a carrier to check.
- **Copies keep their source's regions unless they allocate.** Newly
  allocated storage is in the destination; strings, shared handles, and
  borrowed parts keep their source regions, recursively, and custom copy hooks
  substitute their result summaries.
- **Unknown stays unknown.** A set of carrier targets keeps an explicit
  unresolved alternative beside its known targets, and a source with no target
  facts contributes one per possible source, so one known source cannot hide
  another's missing facts. Region reads, writes, and escape checks follow the
  known aliases and keep the conservative fallback.
- **Writes through parameters are summarized per written parameter.** A
  parameter is written when it is `inout`, a mutable carrier, or a read-only
  carrier reaching a mutable one (`param_writes_caller`), and a local set from
  it counts as the parameter (`written_aliases`). The borrow a call leaves
  lands only where the argument's mutable carrier paths lead
  (`prov_mutable_reach`); that walk visits each type once, so a recursive type
  stands for every carrier below it and a long chain hides nothing.
- **Callbacks substitute per call.** What a callback leaves in its arguments
  or returns is summarized against a stand-in root and substituted with what
  each call passes. A call through a value may be any body of its type the
  global-write effects found, whatever contract the type carries, since a
  contract bounds only the result. Effects settle per call, not per procedure
  type ([Global write effects](design.md#global-write-effects)), and each
  summary part keeps the call or hook it came through, so a rejection names
  its origin. A call is told from another by its node (`Call_Site`), as an unrolled
  `foreach`'s passes share their spans.
- **Defaults are checked per call.** A default that reads a parameter to its left, or
  names `caller_location`, is copied and checked for each call that omits it
  (`default_for_call`). The copy reads symbols of its own (`Default_Parameter`), each a
  local holding what the call binds, or a pointer to it, so the borrow analysis, the
  evaluator, and the emitter need no rule for a callee's parameter in a caller's body.
- **A supplied member has a body only as a value.** A direct call of a member the
  compiler supplies, such as `clear`, records the hooks and operators it runs where it
  is walked. One used as a value, or filling a `dyn` slot, gets a body of its own
  among the effects', built from the same rules (`supplied_member_graph`), and it is
  kept apart from `Effect_Program.index_of` so a direct call does not count it twice.
- **Thread facts are opt-in, and built by need.** Once the result summaries
  settle, `compute_thread_summaries` builds a body's graph once more for the
  summaries a `parallel` block's checks read ([Globals while tasks
  run](design.md#globals-while-tasks-run), [Allocators and
  tasks](design.md#allocators-and-tasks)). Those facts are recorded only while
  `thread_facts_pending` is set, and the pass runs only when checking a block
  set `thread_summaries_wanted`. It builds only the bodies some check reads
  the summaries of, which the write effects list before any is built
  (`thread_fact_bodies`): what a body with a block calls, what a task runs,
  each `thread_local` owner's drop hooks, each body naming a global it could
  lend, and everything those call, since a summary settles over its callees'.
  Only those bodies settle (`part_fixpoint_make`'s `settled`), so a body left
  out keeps empty summaries. A reader of `reach` or `use` goes through `thread_body_summary` or
  `thread_part_summary`, which stop the compiler at a body left out: read as
  it is, such a body would reach and use nothing, and a data race would be
  accepted. A compiler built with `-define:LOKE_RECHECK_PROVENANCE=true` also
  builds every body's facts, and stops where a chosen body's summaries differ
  or a global is lent only by a body left out.
- **Temporaries end with their statement.** The statement-end walk runs
  resets against only the owners whose cleanup is still pending, popping
  registrations as they run and restoring them for other exits. Owned
  operands are held while later operands run, and a moved argument leaves
  that set on entry to the callee.

### Printing a float

The generated format of a float calls `spell_f16`, `spell_f32`, or `spell_f64` of
[`core:strconv/decimal`](../core/strconv/decimal/decimal.loke), which writes the
text into a buffer in the caller's frame, and hands that to the writer. The
runtime spells no float. `core:fmt` imports the package. A formatted `panic` or
`assert` and the failure of `main` print without `core:fmt`, so the parser records
them (`Implied_Dependency.Decimal`) and discovery binds the package for their file,
as it binds [`core:thread` for a `parallel` block](#lowering-parallel-blocks).
`resolve_float_spellings` in `format.odin` finds the procedure for each float type
the program may print, once `typeid` values are frozen, and reports `L0329` where no
collection provides it.

### Lowering parallel blocks

A [`parallel` block](design.md#structured-concurrency) needs no runtime entry
point of its own: its tasks run through `core:thread`, whose private
`Task_Scope` the compiler names through a registered lifecycle operation, not
by lookup from user code. A program with a selected block depends on
`core:thread` without importing it, so discovery binds that package for any
file whose selected items hold a `parallel` keyword (`File.implied`), and a
block reports `L0329` where no collection provides it. The edge is bound from
the syntax, before a name is resolved, with
[consequences](comments.md#an-implied-package-is-bound-from-syntax) for the
packages `core:thread` and `core:slice` import.

The `sort` and `reverse_sort` members of `[dynamic]T` and `[]mut T` are the
same kind of dependency: each is a call of `core:slice`'s `sort` or
`reverse_sort` instance for the element type, which a use of the member
requests (`request_sort_instance`), so discovery binds `core:slice` for a file
that selects either name after a `.`. The emitted member calls the instance,
and the evaluator runs it, so a sort orders equal elements alike at run time
and at compile time.

```text
@(move_only) Task_Scope :: struct          // private to core:thread
Task_Scope.pooled(pool: ^Pool) -> Task_Scope
                                        // the scope of `parallel (pool)`, borrowing it
Task_Scope.start(self: inout, run: proc(frame: rawptr), frame: rawptr)
                                        // reserves a slot, then creates the thread,
                                        // or queues the task on the pool
hook(drop) on Task_Scope                // joins every started thread,
                                        // then waits for the pooled tasks
```

The emitter calls `start` with exactly those three arguments, so `lower_spawn`
takes only a `start` of that signature (`task_scope_start`); a replaced
`core:thread` that declares another is `L0727` at the spawn.

- **The block.** `parallel.odin` checks a block as the block a programmer
  would write with a hidden `Task_Scope` local declared first, zero until its
  first spawn, and records that block as `Stmt_Parallel.lowered`. The local's
  drop is the join, so the ordinary cleanup order runs the block's own
  cleanup first. An executor header adds `parallel$pool: ^Pool = executor;`
  before it, so a wrong executor is reported as that initializer, and the
  scope is `Task_Scope.pooled(parallel$pool)`, whose result borrows the pool
  until the join. `Spawn_Task.pooled` marks the spawns of such a block.
- **Each spawn site.** Checking a spawn synthesizes a frame record and a run
  procedure, as `capture.odin` does for capture literals, and records them in
  `Compiler.spawn_tasks`. The frame holds a leading slot for `run`, for a
  pooled spawn the pool's queue link and the block's scope, each bound
  argument (copied, owned, or as an address; a place in a temporary is an owned
  copy, and a widened place is its widened form, copied, with the payload still
  lent), the result local's address, and,
  for a call through a procedure value (`Spawn_Task.through_value`), that value,
  which the parent evaluates before the arguments. The run procedure takes the
  owned arguments out of the frame, makes the call, by name or through the
  frame's value, writes the result through the address with `unsafe.write`,
  since the local is dead, and frees the frame. A call through a `dyn` view
  needs no field of its own: its view is the receiver, bound argument 0, so
  `run` selects the slot on that argument, and a callable view's `call` is the
  view type's forwarding member, called by name. The view gets every argument
  check, including the transfer checks. A variadic pack's field is a record of
  its operands in written order (`Spawn_Task.pack`): the parent fills it as
  `emit_variadic_pack` would copy each element, and `run` packs them again,
  moving owned elements in and passing each spread on as `..s`. A lone spread is
  a copied slice the worker forwards. An element copied from a place the parent
  keeps is shared with the task, as a copy of what that place reaches.
- **Registration.** `emit_llvm_stmt.odin` fills the frame on the parent from
  the default allocator, which accepts concurrent use. The parent registers
  the frame for the unwind until `start` returns, beside the guards that drop
  the owned arguments. `start` grows the scope's thread list before creating
  the thread, so the append afterwards cannot fail, and a creation failure
  panics with the frame still the parent's, which the unwind frees. Either the
  task is owned and joined, or it never runs.
- **Result initialization.** A registered task completes unless the program
  ends, so the parent sets the result local's ordinary dynamic initialization
  flag right after `start` returns, and the enclosing scope drops the result
  through that flag on every exit. No runtime completion tracking is needed.
- **Threads.** Each task runs through the existing `thread_main`, whose
  `stdcall` entry attaches the thread and which runs the thread's
  `thread_local` drops before exit, so waiting for the thread orders its TLS destruction
  before the join returns.
- **Pools.** `core:thread`'s `Pool` keeps a queue of frames, linked through
  their headers (`Pool_Frame`), under one SRWLOCK and condition variable, so
  queuing a task allocates nothing. A worker reads the frame's scope before
  running the task, which frees the frame. A scope counts its unfinished tasks
  under the pool's lock and records the scope whose task its thread was running
  (the thread-local `running_in`), so a joining worker can tell its block's
  descendants. A worker runs a task through `loke_rt_v1_run_task`, a C
  trampoline in `runtime/panic.c`: an indirect call in Loke would make the
  effect analysis follow every procedure of the run procedure's type into the
  join hook, which every block shares.

The checks run on the `Prov_Diagnose` graph:

- **Task loans.** A block's tasks hold what they lend in one slot per block,
  `task_slots`, which the hidden local's drop uses, so every task loan is live
  until the join. Each spawn adds to it, so a spawn in a loop keeps the
  earlier iterations' loans, and the join empties it for a block entered
  again. What the lent storage holds is loaded at every depth and held in a
  slot of its own per block, `task_content`, which the join uses and the join
  check does not read. A temporary the spawned call borrows, and its copy of a
  plain value, are in the frame (`Prov_Root.task_owned`), so these slots may
  hold them past the statement; a result or a place that borrows one may not.
  A spawn site that reborrows a mutable carrier also
  holds a slot of its own, `task_holds`, so the carrier stays suspended until
  the join while a loop's fresh chunk binding is not.
- **The task window.** A spawn emits a `Task_Start` event naming its site in
  `task_sites`, with what its arguments hold and the regions its task
  reserves, and the hidden local's drop emits `Task_Join` for its block. The
  window solver in `borrow_tasks.odin` is a may-analysis over blocks with one
  bit per spawn site, so a branch that has not spawned is outside the window
  and a spawn in a loop holds it open around the back edge. Writes and reaches inside a block are
  `Shared_Effect` events in `provenance_global_effects.odin`, the parent's allocator use
  `Region_Use` events, and the solver reports both against the tasks that may
  be running. A parent's write is checked against what each running site's
  task reserves (`find_parent_write_reserver`), most specific first: its run
  procedure's settled reads and writes, the thread-exit drops', and
  `Compiler.lent_globals`, the globals a borrow of which some body returns,
  retains, or stores through a carrier, which the thread summaries collect
  from each body's `Escape`, `Retain`, and `Publish` events
  (`note_lent_global`). A call that may run a block (`Body_Summary.spawns`,
  settled with the write effects) emits `Task_Call` with what its arguments
  hold, which `check_lent_writers` checks as it does what is live at a
  `Task_Start`. The emission contract validates each recorded spawn.
- **`thread_local` effects depend on the executor.** A spawned call's effects
  are recorded with `task_effects` set, and none of its `thread_local` writes
  become accesses at the spawn (`prov_effect_call`). A bare block's call is
  recorded `elsewhere`, so `compute_global_writes` leaves its `thread_local`
  writes out of the enclosing procedure's. A pooled block's spawns are kept in
  `pool_tasks` by scope, and its join applies their run procedures'
  `thread_local` writes as invalidations (`prov_pool_join_effects`).
  `prov_enter_parallel` registers the block's spawns (`Stmt_Parallel.spawns`)
  as the walk enters it, since a loop may reach an exit written above the
  first spawn; every exit then carries the join's writes, and
  `settle_pool_joins` drops them where the window shows no task of the block
  may have started.
- **The join check** ([Releasing before the
  join](design.md#releasing-before-the-join)) runs at each `Task_Join` in the
  same replay (`check_join_retention`). The values the parent keeps are the
  slots of a symbol live after the join and every borrowed parameter's slots;
  a slot counts when its carrier path reaches an `@(wakes_on_drop)` type
  (`path_waker`, from the `waker` of `transfer_facts` in `transfer_facts.odin`), so a
  wrapper's other fields do not count. Its loans are compared with the
  block's `task_slots` and `task_holds` by root (`loans_may_share_storage`,
  `roots_may_share_storage`); a raw pointer or erased view reaches anything.
  A drop counts as a use of what the value borrows (`prov_drop_reads`), so a
  local dropped in the block's cleanup is not live at the join, and one
  dropped later, on any exit path, is.

### Closed semantic registries

Before emission, the checked program must contain exact map/order policies,
committed generic bodies, materialized constants, erased witnesses, frozen
type IDs, formatter witnesses, and immutable lifecycle operations.
`emission_contract.odin` validates those records and phase-completion flags,
including released diagnostics and completed carrier fields. It never checks
or fills missing state. Local emitter assertions provide a second check;
failure returns no partial module.

## Runtime and library boundary

| Location | Responsibility |
| --- | --- |
| `base/` | Foundational Loke declarations: runtime types, reflection metadata, and structural interfaces. |
| `core/` | Standard library in ordinary Loke; see [standard-library.md](standard-library.md). |
| `runtime/` | Versioned C ABI for allocation, managed storage, atomics, formatting, failure, and panic. `loke_rt.h` is the ABI contract. |

Prefer Loke source when it can express the feature. `stdlib.odin` contributes
compiler-owned primitives such as atomic operations, erased formatting,
allocator-aware string allocation, and provider access. Each public one is
declared in its package's source with
[`@(intrinsic)`](design.md#intrinsic), which `intrinsic.odin` binds to the
contributed symbol and checks; the declaration never reaches the selected view,
so no other pass sees it. A new public contribution needs such a declaration,
or every program importing the package reports `L0737`.

Package-private `allocate_string` bridges `core:strings` and `core:fmt` to the
runtime, returning `Result(string, Allocator_Error)`. `mem.allocation_failed`
applies allocator policy, including non-unwinding `.Trap` failure; `base:runtime`
and `core:fmt`, which do not import `core:mem`, have it under a private name.
`view_of_valid`, private to `core:strings`, is `string_view.from_utf8` without
its check: `String_Builder.view` calls it over bytes that every append already
knew to be valid, so a view takes constant time.
`String_Builder.finish` copies because raw dynamic-array storage cannot become a
string's reference-counted allocation directly.

Platform declarations use `when (LOKE_OS == .Windows)`; filenames such as
`_windows.loke` have no selection effect. The [targets](compiler-guide.md#targets)
are Windows x64 and Linux x86-64, named by `Target_Id`; a build is for the
host's, `HOST_TARGET`, and `unsupported_target` refuses another before any
work. `target_info` (`src/build_config.odin`) describes the chosen one as a
`Target_Info`, and the checker, emitter and driver ask it rather than assume a
platform: the triple, which every Clang command passes as `--target`, LLVM's
data layout for it, which the module names so that an `alloca`, `load` or
`store` written without an alignment is read with the target's, the
`LOKE_OS`, `LOKE_ARCH` and `LOKE_ENDIAN` members, the C ABI `abi_classify`
classifies for (Win64 or System V), the object and debug formats (which pick
NASM's `-f`, the lld that links bitcode, the COFF scan for `L0755`, and
CodeView with its natvis rules or DWARF), the entry symbol, the executable and
object extensions, the libraries a link adds, the layout widths, and the
[CPU level](compiler-guide.md#cpu-levels). The host is a separate matter:
`HOST_EXE_EXT` and the list separator serve a search of `PATH`, and
`runs_on_host` decides whether a test build or the layout probe can be run
where the compiler is.
Every Clang command takes its code-generation flags from
`append_codegen_flags`, so the module and the runtime cannot disagree on the
level or on `-ffp-contract=off`. `runtime/cpu.c` is the one runtime file
compiled as baseline code whatever the level, because the startup check runs
before anything the level permits; the detection it asks for,
compiler-rt's `__builtin_cpu_supports`, comes prebuilt for every x64
processor. Its callers are baseline too: the entry (`wmain`), and
in an object build the `@llvm.global_ctors` entry `emit_object_cpu_check`
adds, both through explicit `"target-features"` lists.

`prebuilt_runtime_objects` caches C objects under
`runtime/prebuilt/<triple>-<cpu>-<mode>-<hash>/`. The key covers the target's triple, the clang path, flags
(including the CPU level's `-march` and the MSVC toolset and Windows SDK they
name), the value of `INCLUDE`, the modification time of the clang the command runs, found on `PATH`
for a bare name, and runtime source/header names and contents. Installed sets are immutable for concurrent links; changed inputs
create a new set. On cache build/install failure, the link compiles sources
directly and records the reason in `runtime/prebuilt/last-failure.txt`.

An optimized build links the runtime as bitcode when `lld-link.exe` sits
beside the clang it uses (`links_runtime_bitcode`). The cached set is then
compiled with `-flto`, and the link passes `-flto -fuse-ld=lld`, so the module
and the runtime are optimized together. The linker writes their machine code in
eight parts at once (`LTO_PARTITIONS`), a fixed number so that one source gives
one executable on every machine. `cpu.c` stays machine code, compiled by
a second command into the same set, so that nothing compiled for the level is
inlined into the startup check. A `-runtime=<dir>` build, a build whose cache
failed, an `-opt=none` build, and a machine without lld-link link machine code
as before. Bitcode is what lets the hot container operations become code for
their element type ([Container fast paths](#container-fast-paths)).

The runtime entries that end the program (`loke_rt_v1_panic`, `panic_end`,
`abort`, `alloc_failed`, `container_fault`) are declared `cold noreturn` in
the module and `LOKE_RT_FAILURE` in `loke_rt.h`, and the branch to a checked
operation's panic carries `!prof` weights (`branch_if_unlikely`).

An index written as a signed `a + b` or `a - b` has one such branch, not two
(`emit_index_sum_below`). The operation wraps, and its
[overflow](design.md#integer-overflow) is tested only in the block the bounds
comparison fails to, where it chooses between the two panic messages. This is
sound because an overflow never yields an index that passes: a result above
the type's range wraps to a negative index, and one below it needs a negative
`a` and, for `+`, a negative `b`, for `-`, a `b` that is not negative, which
the comparison also sends to that block, as an exact result from such
operands is negative and out of bounds anyway. LLVM vectorizes a loop past a
bounds comparison and not past an overflow branch, so `xs[i + offset]` in a
loop costs what `xs[i]` does. An unsigned sum can wrap into bounds, and a
product to any index, so each keeps its own check, as does every operation
below the last one of a longer index expression.

A drop of more than one step, as a record with several owning fields, a union, or
an array has, is a call of the one procedure that drops its type (`drop_thunk`),
which a container's operation table names for its elements too. A drop that is
one call is written where it happens, and so is one of a place below its type's
alignment.

Under `-panic=unwind` a procedure that registers a cleanup pushes a frame whose
thunk replays the registered actions. A run of actions that only drop a value is
one call of `loke_rt_v1_replay_drops` with a constant table, whose rows name a
type's drop and the env slot that holds the value's address
(`emit_replay_drops`); a deferred statement and the few other kinds are code
([why](comments.md#drops-are-shared-and-exits-are-not)). The thunk is emitted before the
procedure's prologue, and only the locals it names are published: `bind_local`
stores every local's address through its slot's name, then
`unwind_finished_body` deletes the stores the thunk does not read, and the
prologue names only the slots that remain. A procedure that registers nothing
keeps no frame, live flags, or env at all. Each action replays newest first by
its index, so a temporary's drop takes an action again only from a point every
action after which is a cleared temporary's: a container literal's element that
owes nothing at its end rewinds there (`unwind_rewind`), and the next element's
drops take the same actions in order (`unwind_reuse`). Any other reservation
ends the reuse.

An exit from inside an expression, `or_return` or an `or_else` exit, owes the
same drops a panic there would, and takes them from `Function_State.held`
(`leave_scopes`): the owned values an operation has finished and still
holds while it evaluates what comes next. A call holds its earlier arguments
(`hold_temporary_value`), and a literal holds the parts it has built, each
registered for the unwind and held by one call (`hold_built_part`,
`hold_record_part`): a struct's fields, the elements of an array or of a slice
literal's hidden array, and the built prefix of a dynamic array or map.
`finish_temporary_drop` ends both when the finished value owns the part. A
synthesized body, which evaluates no expression of the program's, registers
its parts for the unwind alone (`guard_built_element`, `guard_record_part`).

### Container fast paths

Every container operation is a call into `runtime/container.c` with the
container's operation table, a `private constant` holding the element's size
and its clone, drop, `hash`, and `==` thunks (`container_ops_global`). The clone
of an element type that nothing in the program copies is one that aborts. Once a
runtime function is inlined into the module, those loads fold: the copy has a
constant size, and the thunks are direct calls the optimizer can inline in
turn. So the specialization is LLVM's, from the one C implementation, and the
emitter writes none
([Container fast paths stay in the C runtime](comments.md#container-fast-paths-stay-in-the-c-runtime)).

The inliner takes only what is small, so `container.c` splits each hot
operation into a `LOKE_RT_FAST_PATH` (`always_inline`) and a
`LOKE_RT_SLOW_PATH` (`noinline`):

| Entry | Fast path | Slow path |
| --- | --- | --- |
| `loke_rt_v1_dyn_append` | One element whose clone is its bytes, into spare capacity of an array that has its provider. | `loke_rt_v1_dyn_append_owned`: binding, growth, cloning, runs. |
| `loke_rt_v1_map_find` | The whole probe, `map_probe`. | None. |
| `loke_rt_v1_map_entry` | The probe, answering an entry that is there. | `map_insert_missing`, given the vacant slot the probe found: growth, rehash, the key's clone. |

A fast path must answer exactly what its slow path alone would, and there is
one probe, `map_probe`, shared by lookup, insertion, and removal.
`tests/run/container_fast_paths.loke` runs the cases on the boundary between
the two against a model. To add a fast path, keep it free of allocation and of
any loop but the probe, since it is copied into every call site, and measure
with `perf.ps1`: the cost model already inlines a path as small as `append`'s
without the attribute, and does not inline the probe.

This reaches only builds that link the runtime as bitcode. Elsewhere the same
functions are ordinary calls, as they were.

### CPU dispatch

A procedure marked [`@(cpu_dispatch)`](design.md#cpu_dispatchstring), in a
build below the named level, is emitted twice: once for the build's level, and
once for the named level, and that copy's direct calls, including a
`foreach`'s `iter` and `next` and the `hook(drop)` at a scope's end, reach
copies of their callees for the same level, made the same way, except that a
callee marked for a higher level is called through its own dispatch. A call to the
procedure, direct or through a procedure value, asks whether the processor has
the level and runs one copy or the other. The answer is cached lazily in an
internal global for each level a module dispatches to, and threads making the
first call together may each ask before one stores it; the answer they store is
the same. A call a copy makes
through a procedure value or a `dyn` value reaches the procedure as written, and
so does one in code shared between levels, such as a generated copy of a value,
a container's drop of its elements, or a task's start.

Such a call crosses between levels, so every procedure has to pass its values the
same way at each. LLVM passes a vector wider than 16 bytes in one register where
the level has one that wide and in several where it does not. In a module with a
copy for `x86-64-v3` or above, a value that is or holds such a vector therefore
crosses calls by address, as a large value does (`passes_by_address`); a record or
union holding one is a large value throughout (`is_large_value`). Other modules
pass vectors in registers.

A procedure that is also [`@(cold)`](design.md#cold) is cold in both of its
copies, and so is the dispatch between them. A callee that a copy takes with it
is cold only if it is marked itself.

### Intrinsic declarations

A few names in the bundled packages are the compiler's own: a type the region
checker has to recognize, such as `mem.Arena`, one that must be the same type as
a predeclared name, such as `mem.Allocator`, or an operation no signature can
type, such as `unsafe.transmute`. [`@(intrinsic)`](design.md#intrinsic)
declares such a name in its package's source without defining it, so that its
signature and doc comment are written once, beside the package's other
declarations, and appear in [`-doc` and the interface
file](compiler-guide.md#interface-files):

```loke
/// What a region does when one of its own allocations fails.
@(intrinsic)
Failure_Policy :: enum { Panic, Trap }

/// A local bump region, provider-backed or laid over a caller's buffer.
@(intrinsic)
Arena :: ---;

impl Arena {
	@(intrinsic)
	init :: proc(parent: Allocator = default_allocator(), policy: Failure_Policy = .Panic) -> Arena ---;
}
```

The declaration describes what the compiler supplies and adds nothing: importers
and the package's own code see the name exactly as the compiler defines it. A
procedure ends with `---`, as a foreign one does. A type is written `---`, or
spelled out as an `enum` with its members and no values, or as a `struct` with
its public fields. Members the compiler supplies to such a type are declared in
an `impl` block of the type that holds only `@(intrinsic)` members.

What a declaration states is checked against what it describes (`L0736`). Its
visibility must be the supplied name's, since it is what `-doc` shows. A
procedure's calling convention, parameter types, modes, and result, and whether
it diverges, must be the compiler's, and no parameter is compile-time (`$`).
Each written parameter name must be the compiler's name for that parameter,
since a named argument binds by it, and a parameter has a default
exactly when the compiler's does. A default's value is the compiler's, so it is
written for readers. An enum's members must be the compiler's, in order, and a
struct's fields its public fields, in order, with their types, each public;
the struct has no generic parameters or `where` clause. An
operation the compiler types itself, such as `raw_data` with its five operand
forms, has a signature written for readers and checked only for its name; its
section of this specification defines its typing.

The attribute is valid only at file scope or in such an `impl` block, outside
`when`, in a package the compiler supplies names to (`L0734`). A declaration has
no written type, and a procedure no `where` clause and no `operator` or hook
around it (`L0734`); only a member's receiver omits its type, and only as a bare
`self` (`L0736`). Besides
`@(public)` and `@(private)`, on the declaration or a struct field, it takes no
other attribute there or on a parameter or the struct (`L0734`), since the
compiler supplies whatever one would say. It must name one of those names, or a
member the compiler supplies to one of those types, describe it as the kind of
declaration it is, and describe it once (`L0735`). Every public name the
compiler supplies to the package, and every member it supplies to `mem.Arena`,
has an intrinsic declaration (`L0737`), so none is missing
from the package's documentation. A constant written `Name :: ---;` without the
attribute is a syntax error (`L0262`).

### Union layout

[Representation](design.md#representation) leaves a union's storage to the
compiler and promises three things: a size and alignment that are constants of
a release and target, an all-zero zero, and the null niche. `union_layout`
(`src/union.odin`) decides the rest, and every consumer reads its
`Union_Layout`. What it chooses:

- The payload region comes first, sized to the largest variant and rounded up
  to the union's alignment. The tag follows, then padding to the alignment.
- The tag is the narrowest unsigned integer that indexes
  `0 ..< variant_count`: one byte through 256 variants, two from 257. It holds
  the variant's declaration index, so the first variant is 0 and there is no
  nil tag. A union with no variants keeps one tag byte.
- A tag wider than every payload raises the union's alignment, as
  `@(align=N)` does.
- A niche union (`union_niche_variant`) stores no tag and has its payload's
  size. Its tag is computed from the first word where one is read.

`union_layout` answers from the layout cache (`src/layout.odin`), which checks
the shape against the maximum supported size (`L0364`) first; every declared
type is measured, so an unused union past it is reported too.

The emitter builds storage from these facts rather than asking LLVM
(`emit_llvm_union.odin`), and [`-check-layout`](compiler-guide.md#inspecting-a-compilation)
compares the two; `tests/layout/unions.loke` covers the shapes and the tag
widths. Constant byte images, structural equality, and debug information read
the same record.

The storage is spelled in units of the union's alignment: the payload's first
unit, which carries the alignment, an array of the units after it, and the
tag, so `{ i64, [2 x i64], i8 }` for a 24-byte payload aligned to 8. LLVM
copies a first-class value member by member and element by element, so a
payload spelled in bytes costs an instruction per byte at every copy;
`union_copies_move_words` guards the spelling. The bytes after the tag are
LLVM's own padding, spelled nowhere: they hold no value, a copy need not carry
them, and nothing may read them. The payload starts at the union's own
address, which its loads and stores use with no field address. Equality,
hashing, widening, and formatting read the tag and the active payload where
the union is stored, copying no more than that payload, and an atomic union is
one word with no tag.

Another niche changes `union_layout` and the tag reads and writes in
`emit_llvm_union.odin`, and no specification text. Two constraints hold it. A
designated zero stays all-zero bytes, because zero filling writes no tag. And a
layout depends only on the type and the target, never on the optimization
level or on which package asks, since the size is promised to be one constant
for a release and target.

## Source-code map

Files directly in `src/` form the `lokec` package; `src/subprocess/` is a
separate package shared with the test harness. `lsp/` is the [language
server](#language-server), a separate executable that imports `lokec`. Shared
subsystem helpers are package-private; helpers used only within one file should
be file-private. Paths below are relative to `src/`.

### Driver, source, and syntax

| Files | Responsibility |
| --- | --- |
| `main.odin`, `session.odin`, `build_config.odin`, `providers.odin`, `subsystem.odin` | CLI presentation, session orchestration, build configuration including `-define`, provider selection, and how the executable is linked: its Windows subsystem and stack size. |
| `test_runner.odin` | The `-test` driver, which runs a built test executable once per test, several at once on worker threads while the main one reports in order, and the tree driver, which checks, builds and tests each package of a `/...` input. |
| `tree.odin` | The packages a `/...` input names, and `-fmt`, `-migrate`, and `-api` over each. |
| `overlays.odin`, `queries.odin`, `query_index.odin` | Unsaved sources, snapshot APIs, and the read-only query index. |
| `incremental.odin` | Bounded package checkpoints, input validation, dependency-prefix replay, reclamation, and checking statistics. |
| `stack.odin`, `stack_windows.odin`, `stack_linux.odin` | 64 MiB compiler stack: its size, and per host how it is reserved and how much is left. The parser's nesting limit and the evaluator's guard both follow what is left. |
| `install.odin`, `packages.odin`, `paths.odin`, `paths_windows.odin`, `paths_linux.odin`, `project.odin`, `select.odin` | Installation-relative roots, `-collection` entries and `loke.project` dependencies, package loading/import graph, dependency order, path utilities, and `when` selection. |
| `compiler.odin` | The `Compiler` record and the `Compilation_Settings` it shares with a session's configuration; destruction lives in `semantic.odin`. |
| `source.odin` | Sources, spans, and diagnostics. |
| `fixes.odin` | [Corrections](#corrections): the edits a diagnostic carries, the helpers that write common ones, and their application. |
| `lexer.odin` | Tokens, lexical scanning, and decoding a string or rune literal's spelling. |
| `parser.odin`, `ast.odin`, `ast_dump.odin` | Recursive-descent parsing, syntax node definitions and their child walk (`expr_children`), error recovery, and deterministic syntax dumps. |
| `checked_dump.odin` | `-dump-checked`: what checking settled of each declaration and body, by source position and language name, for comparing two compilers. |
| `formatter.odin` | Token-preserving `-fmt` and `-fmt-check` for parseable source. |
| `migrate.odin` | `-migrate` and `-migrate-check`: rewrites earlier spellings, proving each result parses to the same tree. |
| `doc.odin` | `-doc` Markdown and `-api` interface files for the checked root and imported project packages, from one model of each package's API. |
| `hints.odin` | The notes of an unknown name: the declared name spelled nearly alike, the bundled package not imported, or what Loke writes for another language's word. |
| `inferred.odin` | The `// inferred:` phrases of an interface file and a hover, read off a procedure's result contract and write effect. |
| `interface_summaries.odin` | The result contracts and write effects an interface file shows, settled again without what a `when` selected for this target. |
| `doc_comments.odin` | The doc-comment reader and the `L0260` check. |
| `semantic.odin`, `types.odin`, `universe.odin` | Semantic stores and interning, type queries and names, predeclared names, and compiler-contributed members. |

### Checking and language features

| Files | Responsibility |
| --- | --- |
| `check.odin`, `check_types.odin`, `check_stmt.odin`, `switch.odin`, `check_expr.odin`, `check_index.odin`, `check_composite.odin`, `conversions.odin`, `check_calls.odin`, `check_builtin.odin` | Main checker: declarations/signatures, type syntax and finite size, statements, value and union switches, expression dispatch/materialization/folding, indexing and slicing, composite literals, the assignable and convertible relations, call checking/argument binding, and compiler-owned primitive call contracts. |
| `speculation.odin` | Probes, whose diagnostics roll back, the sanctioned commits from inside a probe, a body compile-time evaluation runs and a declaration settled once for the program, and diagnostics held aside meanwhile. |
| `bigint.odin`, `const_ops.odin`, `const_float.odin`, `zero.odin` | Exact integer constants, shared constant operations and conversions, exact float operations and encodings, zero-value rules and constants, and required-result classification. |
| `overload.odin`, `impl.odin`, `operators.odin`, `customization.odin` | Candidate ranking, methods/extensions, operators/delegates and comparability, and the built-in `len`/`cap`/`hash` receiver members. |
| `attributes.odin`, `abi.odin`, `foreign.odin`, `layout.odin` | Attribute validation, foreign ABI safety and Win64 and System V classification, foreign declarations/imports, and canonical layout. |
| `enums.odin`, `union.odin`, `optional.odin`, `erased.odin` | Enums, unions, extraction/failure protocol, erased views, and witnesses. |
| `variadic_lend.odin` | Which arguments and spreads a `..^T` pack lends, how each is checked, ranked, and held, and which loans of the pack a call may not keep. |
| `slice.odin`, `container.odin`, `text.odin`, `simd.odin`, `atomics.odin` | The slice type, its shared ABI type and queries; managed-container, text, SIMD, and atomic semantics, and the member tables of the built-in carriers. |
| `synth.odin` | Builders for the syntax lowerings write and then check: names, selectors, dereferences, addresses, moves, calls, expression statements, assignments, returns, blocks, one-name declarations, and scope-local records. |
| `capture.odin` | Lower capture literals to ordinary records, `call` methods, and record literals. |
| `test_procedures.odin` | `@(test)` declarations, checked in every build and called only by a test build's entry. |
| `private_names.odin` | The warning for a public declaration that names a private one of its package, read from the written signatures once a package is checked; a generic `impl`'s untyped constant is read by its value's type at the declaration or per instance, and one whose value is a type by its target's syntax, as any type alias is. A selection of a generic `impl`'s private member is read in each instance of the generic declaration that writes it, queued in `pending_private_reads` since an instance can appear inside a probe. |
| `parallel.odin` | `parallel` blocks and `spawn` statements: placement, callee and result rules, and each spawn's frame record and run procedure ([Lowering parallel blocks](#lowering-parallel-blocks)). |
| `box.odin` | Checking of `Box` types, `box`, `try_box`, `unsafe.new`, and unboxing, and a box's view as a `^T`. |
| `hash.odin`, `format.odin`, `iterate.odin` | Contributed hashing, coherent formatting, ranges, and the iteration protocol members of built-ins. |
| `iteration_foreach.odin`, `iteration_adapters.odin`, `iteration_mutable.odin`, `iteration_yield.odin` | The runtime `foreach` checker and binder, iterable adapters, mutable lending, ownership/borrow modes of yielded bindings, and the associated types that follow from protocol signatures. |

### Generics, compile-time features, and bootstrap

| Files | Responsibility |
| --- | --- |
| `ast_clone.odin`, `generic.odin` | Syntax cloning, with the rewrites a capture literal or an alias view asks for (`Clone_Rewrite`), generic inference, specialization, monomorphization, instance caches, and whether written syntax depends on a generic argument. |
| `generic_alias.odin` | Parametric aliases: the rules on their declarations, and what an application denotes and how a pattern written through one matches. |
| `generic_impl.odin` | Generic `impl` blocks: installing them on each instance, settling members two blocks supply, and checking their bodies once a package is finished. |
| `interface.odin` | Typed interface arguments, interface-local predicates, structural requirements, slot lookup contexts, composition walks, `Callable`'s built-in rule, and what a bare bound grants. |
| `eval.odin`, `eval_containers.odin`, `eval_text.odin`, `eval_stmt.odin`, `eval_iteration.odin`, `eval_memory.odin` | Bounded typed-AST interpreter for compile-time execution: values, expressions, and calls; container and text operations; statements; the compiler-written iteration members; and the storage its memory limit charges. |
| `expand.odin`, `reflect.odin` | Static `foreach`, expanded switch cases and union argument expansion, reflection descriptors, `type_of`, and `typeid_of`. |
| `typeid.odin` | `typeid` constants, type-ID freezing, and the canonical key types sort by. |
| `materialize.odin` | Read-only storage for address-requiring constants. |
| `bootstrap.odin`, `stdlib.odin` | Binding ordinary bootstrap declarations, checking the runtime records the compiler writes against their declarations, and contributing compiler-owned standard members without duplicating type identity. |
| `intrinsic.odin` | Binding each `@(intrinsic)` declaration to the member it describes, checking what it states, and reporting a public contribution nothing describes. |

### Ownership and memory safety

| Files | Responsibility |
| --- | --- |
| `hooks.odin`, `hook_validation.odin`, `ownership_forms.odin`, `lifecycle.odin` | Managed-type classification, lifecycle hooks and the checks of their declarations, the `move`/`drop`/`forget`/`exchange` special forms and argument ownership, liveness, and cleanup slots. |
| `copy_sites.odin` | Which expressions copy or transfer, and the copy-cost warnings. |
| `extended_temporaries.odin` | Which temporaries a statement extends to its block's end. |
| `transfer_facts.odin` | What a value takes to another thread, and what its storage holds or points to. |
| `cfg.odin`, `cfg_provenance.odin` | Disposable control-flow topology and lifecycle events; provenance event construction: carrier slots and their content, loans and accesses, captures, temporaries, and the statement hooks. |
| `provenance_state.odin`, `provenance_views.odin`, `provenance_parameters.odin`, `provenance_places.odin`, `provenance_assign.odin` | The provenance state, its carried facts, and the event vocabulary; switch payload and case views and erased, printed, or read-only views; parameters, their caller slots, and a view parameter's elements; places reached through carriers and their loans; declarations and assignments. |
| `provenance_reborrow.odin`, `provenance_escape.odin`, `provenance_call_walk.odin` | What a stored carrier takes from what it was read from, weakened or reborrowed; what a store or a call lets escape, and the regions it stores or leaves; how the walk records a call, its arguments, and what it leaves afterwards. |
| `provenance_regions.odin`, `provenance_thread_summaries.odin` | Which allocator regions a value, local, or path is in, and what a body's thread summaries collect of its reach and allocator use. |
| `provenance_providers.odin`, `provenance_resets.odin` | The token of each provider position a local's type fixes, the providers moved into it, and a temporary provider's; the region a handle taken of a provider names; the reset check: what a reset may end that is still in use, handed to the caller, or promised. |
| `provenance_overwrites.odin` | The parameter places assigned on every path to each read, from the walk's control flow, so a read there is not in what the caller supplied unless a write may have put that back. |
| `provenance_arguments.odin`, `provenance_reserve.odin`, `provenance_builtins.odin`, `provenance_containers.odin`, `provenance_retention.odin`, `provenance_results.odin`, `provenance_tasks.odin` | Call effects: what an argument lends, the mutable loans a call reserves until it starts, builtins, container operations and text, what a call may leave behind, its result, and what a task holds until its join. |
| `provenance_offsets.odin`, `provenance_aliases.odin` | Where a carrier may point below its storage, merged past the limits, with the definitions reaching a block; written aliases, what a local's carriers and a value with no transfer may reach. |
| `provenance_lent_twice.odin` | The check of a body whose read-only parameters and globals lead to one mutable carrier. |
| `provenance_standing.odin` | The check of what one global holds of another's storage from one body to the next. |
| `provider_end.odin` | Where a provider's region ends, which both walks ask at the same `Reset_Key`. |
| `panic_free.odin` | Which statements cannot panic where they start, so they need no unwind path. |
| `provenance_input.odin`, `provenance_form.odin`, `provenance_transfer.odin`, `provenance_transfer_facts.odin`, `provenance_call.odin` | Normalized provenance input: storage, values, places, value forms, transfers, and call inputs ([Normalized provenance input](#normalized-provenance-input)). |
| `provenance_effect.odin`, `provenance_event.odin` | Recorded fact operations, their replay, and the facts carried between rounds; recorded event operations and their materialization. |
| `proc_contracts.odin` | Inferred callback result contracts and checked substitution bounds. |
| `precision.odin` | Why a provenance path was merged, for diagnostics; a flagged step also no longer names one place. |
| `prov_paths.odin` | Projection paths, the steps from a root's storage to a place in it, and how two paths compare. |
| `body_pass.odin` | A pass that looks at each checked body by itself, on several threads ([Passes over the bodies](#passes-over-the-bodies)). |
| `fact_index.odin` | Finds the entry of a storage's facts that another merges into, by hash where the list is long. |
| `borrow_program.odin` | The whole program's provenance: result summaries settled callees first, a recursion at a time, declared escape contracts, then each body's diagnostics, from its last summary round or a graph of their own. |
| `borrow.odin` | The provenance solver: roots, loans, and slots; reaching loans, links, publication, and liveness in one body. |
| `borrow_tables.odin` | What the solver keeps at block boundaries, in pages shared between neighbors and interned rows, and the bit-row primitives and joins over them. |
| `borrow_summaries.odin` | What a body leaves for its callers' summaries: the carriers it moves, its `thread_local` writes, the regions it leaves in written arguments, and what may escape. |
| `borrow_loaded_below.odin` | Which carriers each slot's value was loaded at or below on every path, which tells a read below a stepped cursor from a second copy of what it was copied out of. |
| `borrow_positions.odin` | Where in what a parameter reaches each slot's value was loaded from, solved when a conflict is about to be reported, which tells apart places one loan stands for. |
| `borrow_report.odin` | Root and region diagnostics: each block's events replayed against the settled facts, reporting conflicts, outlived storage, escapes, region resets, and retention. |
| `carrier_shape.odin` | Carrier shapes, which need no solver state. |
| `result_summary.odin` | Result summaries: what a procedure's result may depend on, region shapes, and how a call substitutes, shifts, or joins them. |
| `callback_summary.odin` | What a call leaves in its arguments and `thread_local` storage, with its callbacks substituted, and the carriers it moves and regions it leaves there, read from its callee's summaries. |
| `view_start.odin` | Where a local view starts in the range a loan lends, and which of its definitions reach a use. |
| `borrow_tasks.odin` | The task window, shared hazards, join retention, task reservations, task globals, and borrows crossing between tasks. |
| `global_effects.odin` | Whole-program global writes and reads, and the writes' copy-hook and thread-entry diagnostics; each body's settled summaries, and what one call takes in from them. |
| `provenance_global_effects.odin` | What the walk records of global effects: a body's own static accesses, the procedure values it stores and calls, and, once the effects are settled, the accesses each call, hook, drop, and pooled join makes, and what a `parallel` block's parent does with them while its tasks run. |
| `window_summaries.odin` | Which parameters a body may reach through while its own tasks run, written as a result contract is, settled after the thread summaries, and only where a global stores a carrier no window may reach through. |
| `thread_summaries.odin` | The reach and allocator-use effects, from the globals each body reaches, and thread-exit drops, settled over the calls the write effects resolved. |
| `region.odin` | The `Arena` semantic type, and the region lattice: `Region_Set`, what each parameter's region was read as, and how sets merge and substitute. |

### LLVM and toolchain

| File | Responsibility |
| --- | --- |
| `emission_contract.odin` | Read-only validation of the checked-program boundary. |
| `emit_llvm.odin` | Module orchestration, emitter state, procedures, instruction plumbing, and memoised private thunks. |
| `emit_llvm_names.odin` | LLVM symbol names: the naming pass, mangling, escaping, and linkage. |
| `emit_llvm_entry.odin` | Program entry: the target's, `wmain` or `main`, for an executable and a test build, an object's CPU check, and the provider initializer. |
| `emit_llvm_abi.odin` | LLVM type spelling and foreign signatures, arguments, and returns, lowered from `abi_classify`'s result to coerced values, `byval` and `sret`; a foreign entry's guard, which attaches the thread and sets the floating-point environment, and `-debug`'s check after a foreign call. |
| `emit_llvm_union.odin` | Union storage, construction, widening, `u.as(.name)`, and tag and payload reads. |
| `emit_llvm_stmt.odin` | Statements, control flow, local bindings, assignment, and returns. |
| `emit_llvm_place.odin` | Places: loads and stores, temporaries, and the addresses of expressions. |
| `emit_llvm_expr.odin` | Scalar expressions, branching expressions with `or_else` and `or_return`, and unsafe operations. |
| `emit_llvm_const.odin` | Constants: their LLVM spelling, byte images, and the private globals that hold them. |
| `emit_llvm_equality.odin` | Comparison, structural equality and ordering, and the key hashing that stays coherent with `==`. |
| `emit_llvm_text.odin` | Pointer-and-length values, text operations, and the validating text conversions. |
| `emit_llvm_calls.odin` | Resolved calls, argument packing, allocation built-ins, and the Loke calling convention. |
| `emit_llvm_convert.odin` | Conversions and their checks, and union construction written as calls. |
| `emit_llvm_erased.odin` | Erased views: `dyn` values and slot calls, witness tables and their thunks, and the forwarding bodies of `dyn I` and `dyn proc`. |
| `emit_llvm_math.odin` | The `core:math` bit and floating-point instruction built-ins, dispatched from `emit_math_builtin`. |
| `emit_llvm_cleanup.odin` | Cleanup registration: scopes, full-expression frames, and held values. |
| `emit_llvm_lifetime.odin` | Lifetime markers of large locals and temporaries, by which LLVM shares their storage. |
| `emit_llvm_unwind.odin` | Panic replay: a procedure's registration state and its generated thunk. |
| `emit_llvm_lifecycle.odin` | Value clones and drops, and the generated `try_clone` and `clone` members. |
| `emit_llvm_containers.odin` | Container operation tables, construction, synthesized element/key bodies, and map access. |
| `emit_llvm_sequence.odin` | The members a dynamic array and a `[]mut T` share: `sort`, `swap`, `split_at_mut`, `chunks_mut`, and `core:slice`'s typed-comparator sort. |
| `emit_llvm_provider.odin` | The contributed `mem.Arena` bodies. |
| `emit_llvm_iteration.odin` | Built-in iteration, iterable adapters, and synthesized iterator bodies. |
| `emit_llvm_atomics.odin`, `emit_llvm_simd.odin` | Atomic instruction/fallback lowering and LLVM vector lowering. |
| `emit_llvm_box.odin` | Box allocation layout, construction, unboxing, and recursive drop/clone thunks. |
| `emit_llvm_runtime.odin` | Runtime declarations, static-storage globals, runtime failures, and the dispatch of compiler-contributed procedures. |
| `emit_llvm_type_info.odin` | Reflection metadata: the `type_info_of` table and its member tables. |
| `emit_llvm_format.odin` | Printing: format thunks and bodies, the `core:fmt` sink and entry points, and the reports of formatted panics and failed entries. |
| `emit_llvm_debug.odin` | Debug locations, scopes, locals, type metadata for CodeView or DWARF, and Natvis rules. `editors/lldb/loke.py` reads the same type names on Linux. |
| `emit_llvm_demand.odin` | Emission on demand: the procedures, compiler-contributed members, and witness tables that are written once something names them. |
| `emit_llvm_prune.odin` | Reachability: the finished module without the functions and globals nothing reaches, and the order of its tail. |
| `emit_llvm_numbers.odin` | The numbers in the names of LLVM types, per-type thunks, and constants, given in the order the pruned module first names them, and the definitions of the types it uses. |
| `emit_llvm_dispatch.odin` | `@(cpu_dispatch)`: a procedure's copies for a higher CPU level with their callees', the dispatcher between them, and the cached processor check. |
| `emit_llvm_toolchain.odin` | `.ll`/`.obj`/`.exe` artifact policy, clang/NASM discovery and invocation, and foreign inputs. |
| `emit_llvm_runtime_cache.odin` | The prebuilt runtime objects, and whether a link takes them or the sources. |
| `emit_llvm_coff.odin` | The C runtime a foreign object or static library asks for, read from its `.drectve` sections. |
| `emit_llvm_layout_probe.odin` | `-check-layout`: the module that asks LLVM for the checker's layout facts. |
| `subprocess/subprocess.odin` | Child-process execution without busy-waiting; also used by the test harness. `subprocess_windows.odin` and `subprocess_linux.odin` start a child and end its tree. |

No text the compiler writes shows an id of its own, or what it wrote and then dropped.
A name with a type in it is written with a placeholder (`type_tag`), and so is that of a
global with a number of its own, as a text, a constant, a `static` local, or a table of
drops (`value_tag`). `number_names` replaces both once the module is whole and pruned,
each kind counted from 0 in the order the text first names them: a `Type_Id` follows the
order types were interned in, and the constants the order bodies were written in, which
another compiler, or a change to this one that writes the same code, need not share. The
numbers of values and labels count within their function (`Function_State.next`).
`no_output_shows_the_compilers_ids` compiles programs with every id shifted and expects
the same text, and `what_is_written_and_pruned_leaves_no_trace` adds to a program what
nothing reaches.

These numbers are not given so, as they follow the checked program and not the order of
emission, and may leave gaps: the one that keeps two procedures of one spelling apart
(`claim_name`), that of a local procedure or lambda in its package, and a `typeid`'s
value.

`emit_llvm_module` consumes checked state and returns text without filesystem or
process operations. It creates no types, symbols, or registry entries; only the
shared layout cache may change. `semantic_extent` checks this boundary. Backend
names and temporaries belong to `Emitter`, not semantic symbols.

A program calls few of the procedures it imports, so a procedure, a
compiler-contributed member, and a witness table with its thunks are each
written only once something written names it (`Demand`). The module starts
from what a linker can see: the entry point, an export, a hook the runtime
calls. Each body names more as it is written, and `write_demanded` writes
those until none is left, then puts every body in the module in declaration
order, so their order does not follow the order things were named in. What
bodies leave behind, which is thunks, copies for a higher CPU level, constants,
and the declarations of intrinsics, goes in the module's tail (`Emitter.tail`). Two
rules keep it right:

- A procedure's name comes from `symbol_name`, or `callee_name` at a call, and
  a witness table's from `witness_name`. Asking is what has the body written,
  so text that spells a name read straight from `Emitter.names` refers to a
  function the module may not define, which clang rejects.
- A body cannot leave a note for when another body is written, since that one
  may be written already. An insertion member's consuming body was once such a
  note, and is demanded where it is named instead (`consuming_op_name`).

File-scope and `static` variables, materialized constants, and format thunks
are still written whether or not anything names them. `prune_unreachable` then drops,
from the finished text, each function and global that nothing reaches from a
definition a linker can see. It follows the names in the text, so no emitter
code records what it refers to, and it runs before `attach_debug_info`, so a
dropped definition's markers go with it. What it keeps of the tail it puts in the
order the module first names it, so neither the order bodies were written in nor what
a dropped one asked for shows. Two rules keep it right:

- A definition only this module refers to is `internal` or `private`
  (`llvm_linkage`) or in the tail; anything else is a root, which the tail never
  holds.
- A function ends at a `}` that opens a line, and a global is one line.

Unreached code is checked and not lowered, so a fault in how it would be
lowered shows only once something reaches it. A test of how something is
lowered must reach it from `main`, an export, or a test procedure;
`an_uncalled_procedure_is_not_written` guards that nothing else is.

Non-test backend files (`emit_llvm*.odin`, `emission_contract.odin`) must not
name `Checker`. Front-end files other than `main.odin` and `session.odin` must
not call emitter procedures. Shared helpers belong with their semantic owner;
`test-all.ps1` enforces both directions.

Preserve these lowering rules:

- Implicit conversions pass an effective type through `emit_expr_at` and typed
  helpers without changing checked AST annotations.
- Values above `LARGE_VALUE_BYTES` (128) travel by address and return through
  `sret`, avoiding LLVM first-class aggregates, which LLVM copies through
  registers and which crash clang when very large. Route Loke values
  through `load_place`, `store`, `temporary_slot`, `emit_call_result`,
  `emit_ret`, and `sret_param`. Each call passes `sret` a temporary of its
  own that no operand names, so the parameter is `noalias` and a returned
  literal is built in it (`literal_built_in_result`). A large value parameter
  reads the storage its caller passes, and a large `move` parameter is bound to
  storage of the call's own, the handoff's or a copy made for it, which the
  callee writes and drops where it is (`bind_parameters`). Reuse temporary storage between full
  expressions, and between a literal's parts once the container, array, or
  record holds one that names none of its temporaries (`end_operand_temporaries`): its
  types hold no address, and no call it made was handed one
  (`note_lent_arguments`), which the callee may keep by `unsafe` means. A
  map entry's address and value wait in slots its literal's entries share
  (`park_map_entry`), as a value used past the block defining it takes a stack
  slot of its own at `-opt=none`; `long_literal_frames_do_not_grow` guards this.
- A large value is not copied to be owned. One an operation holds, or a `switch`
  consumes, drops from the temporary it is in (`owned_place`), and a local's
  initial value leaves its temporary to the local (`keep_temporary`). A clone reads
  its source in place and builds its copy in the result (`clone_operand`,
  `emit_fieldwise_try_clone_body`).
- A large local or temporary is marked with where its lifetime begins and ends,
  so that LLVM gives those that never live at once one place in the frame
  (`emit_llvm_lifetime.odin`). Storage taken by any other name than
  `declare_local` or `temporary_slot` keeps a place of its own. Nothing may read a
  marked slot outside its lifetime, the panic replay included: clear its action
  before the slot ends. The [AddressSanitizer](#addresssanitizer) run reports a read
  that does.
- A smaller struct, array, or union is a first-class value, but `store` writes
  one that only moves between two places with `llvm.memcpy` and a zero one with
  `llvm.memset`, as clang does for C. Clang's fast instruction selector
  cannot lower a first-class aggregate `load` or `store`, the slow one splits
  each into an instruction per scalar inside, and an optimizing build then
  spends its time recombining those. `store` knows a copy by its value being
  what the newest `load` read with nothing written since (`Loaded_Value`). An
  address computation (`emit_gep`) and zeroing new storage (`zeroed_slot`)
  write nothing the load read and keep that, through `keep_loaded`; a line
  written any other way ends it, which costs the copy and never correctness.
  `write_function` then drops the load if nothing else names its value. The
  two places are one place or do not overlap, which holds for two places of
  one type outside `unsafe` code
  ([What is not checked](design.md#what-is-not-checked)).
  A copy moves words where a first-class one moved each member at its own
  width, and code built at `-opt=none` that copies many small values runs up
  to 10% slower for it. `aggregate_copies_and_zeroes_move_bytes` guards the
  lowering.
- A `bool`, and a flag of the compiler's own, is `i1` as a value and `i8` in
  storage: a record field, an array element, a vector lane, a global, a slot,
  and a member of a constant, as clang holds a C `_Bool`. LLVM gives an `i1`
  a byte of its own, but once a copy of the record around it has become a byte
  load, it does not forward an `i1` store to that load, so a `bool` field
  stayed in a stack slot where an integer field folded. `llvm_type` spells the
  value and `llvm_stored_type` the storage; `load`, `store`, `store_scalar`,
  `insert`, and `extract` with its `member` convert between them
  (`to_stored`, `from_stored`), so write no `i1` into an aggregate type, an
  `alloca`, or a `store` by hand. A load carries `!range`, since a `bool` byte
  is 0 or 1 ([Invalid representations](design.md#invalid-representations)).
  `tests/ll/bool_storage.loke` guards the shapes.
- Fixed-array clone failures drop the built prefix in reverse order with a loop,
  keeping cleanup IR linear. `fixed_array_clone_ir_grows_linearly` guards this.
- Debug locations follow statements, conditions, and switch subjects. Each
  emitted copy of a deferred local needs its own declaration and scope.

## How to make a compiler change

1. Settle behavior in [design.md](design.md). For syntax changes, update
   [grammar.md](grammar.md), lexer/parser, AST, dump, clone rules, and recovery
   fixtures together. Exhaustive walkers and
   `ast_clone_classifies_every_node_field` help catch missing cases; place-path
   walkers deliberately remain partial.
2. Implement the decision in its semantic owner and record the result on the AST
   or in a registry. Comments cite exact headings, such as `design.md "Maps"`.
3. Add compile-time value semantics to `const_ops.odin` or `eval.odin` when
   applicable. Ownership, borrowing, retention, and allocator changes belong in
   CFG events and their solvers.
4. Register runtime dependencies during committed checking and extend the
   emission contract. Lower the recorded operation in its `emit_llvm_*` file;
   keep layout in `layout.odin` and foreign classification in `abi.odin`.
5. Prefer `base/` or `core/` implementations over new compiler/runtime
   primitives when the language can express them. Add a focused regression and
   run the relevant checks below. Follow [AGENTS.md](../AGENTS.md) for accompanying
   documents and changelog entries.

For backend failures, trace the assertion back to the missing annotation or
registry entry. Fix the phase responsible for that fact rather than adding a
backend lookup. Use `rg` for procedure names, diagnostic codes, or `@(test)`.

## Testing and verification

From the repository root:

```powershell
.\test-all.ps1                     # quick gate
.\test-all.ps1 -Full -RequireTools  # CI gate
.\test-all.ps1 -Exhaustive          # quick gate and the exhaustive f32 sweep
```

The quick gate checks heading citations and the documents' links and anchors
(`check-citations.ps1`), that every bundled document's links to
other documents resolve inside the release zip (`bundle.ps1`, which also stages
that zip for release.yml), layering, and the
[phase manifest](self-hosting.md#while-there-are-two-compilers)
(`check-phases.ps1`), runs unit tests, rebuilds
`lokec.exe`, and runs baseline integration tests. `-Full` adds the checker
mutation fuzzer, [compares two runs of `lokec`](#comparing-two-compilers) on the
whole corpus rather than a sample, runs the run and trap corpora under
[AddressSanitizer](#addresssanitizer), reruns optimization-sensitive corpora at
every supported level, and builds `lokec.exe` and `loke-lsp.exe` with Odin's `-o:speed`, as a
release is built, rather than its quicker default. Use it locally for that additional coverage or to investigate CI
failures. `-Exhaustive` adds `core:math/repro`'s exhaustive comparison: every
`f32` bit pattern through each function's single-`f64` first approximation and
through a copy of the package without it, which must agree. It takes about 25
minutes on six cores, so it is a release step rather than part of CI; run it
after changing an `f32` path.

Some checks need external tools: NASM, clang with a C-host toolset, clang's
AddressSanitizer runtime (part of LLVM's Windows installer, and the
`libclang-rt-<version>-dev` package on Debian and Ubuntu), the
`llvm-objdump` beside clang, which disassembles object code to check which CPU
level's instructions it holds, or the debugger, cdb (WinDbg/ Windows SDK,
optionally selected by `LOKE_CDB`) on Windows and lldb on Linux. Missing capabilities
are reported as skips. `-RequireTools`, or `LOKE_TEST_REQUIRE_TOOLS=1`, turns
those skips into failures; CI uses both switches.

CI runs the same `-Full -RequireTools` gate on Linux, under `pwsh`. There the
gate builds `lokec` and `loke-lsp`, without `.exe`, writes the language
server's test binary to `lsp-tests` inside the repository, from where it finds
the bundled libraries, and refuses a checkout under WSL's `/mnt`, whose Windows
file semantics hide failures. A host-specific piece of the harness lives in a
`_windows.odin` or `_linux.odin` file beside the test that uses it.

Unit tests live beside the compiler implementation in `src/*_test.odin`.
`session_test.odin` and `incremental_test.odin` compare diagnostics, semantic
registries, and IR with fresh batch checks, and verify invalidation and memory
reclamation. The integration harness is in `tests/`, and checks each case for
the host's target, `TARGET` in `corpus_test.odin`: a `<case>.<target>.expected`
(or `.expected-err`, `.expected-compile`) beside the shared expectation
replaces it on that target, and a `<case>.targets` file, one target name per
line, restricts the case to those it lists. A test of something only Windows
has asks `targets_windows`, which skips elsewhere, saying so. That is a
platform difference, not a missing tool, so `-RequireTools` leaves it alone.

| Cases | Checks |
| --- | --- |
| `run/`, `trap/` | Stdout against `.expected`, which a trap without one must leave empty; failing processes against `.expected-err`. |
| `err/`, `pkg_err/` | Diagnostic counts, codes, fragments, optional spans, and source warnings. |
| `syntax/`, `syntax_err/` | Valid syntax, AST goldens, and recovery with a surviving trailing sentinel. Valid syntax and parser fuzzing run in-process in `src/syntax_corpus_test.odin`. |
| `ll/`, `layout/` | Required/forbidden LLVM shapes and LLVM acceptance; compiler/LLVM layout agreement. |
| `pkg/`, `obj/`, `os/` | Multi-package programs, C-host linking, process arguments, environment, and file links where the account may create one. A `run/` or `pkg/` case's optional `.expected-compile` pins the compiler's output, so an empty one asserts a build without warnings. |
| `doc/`, `examples/` | Generated documentation and classified real example programs with expected output. |
| `test/` | Test builds: the `-test` runner's report against `.expected`, exiting 1 when it lists a failure. `test_tree/` is a tree input's report. `core/...`, `base/...`, and `compiler/...` are also tested as trees, and must pass. |
| `api/` | Interface files: `-api-check` against each case's checked-in `api.loki`, with and without `-debug`, and `-api` restoring them to a copy. |
| `frames/` | Stack that clang gives procedures with large values in an optimized build, against the number of them each may hold. |
| `asan/` | Broken programs, each of which AddressSanitizer must report as the kind of error in its `.expected`. |
| `debugger/` | Debug information: a debugger runs a `-g` build, stops in it, and shows the caller's locals: cdb through the Natvis rules on Windows, lldb through `editors/lldb/loke.py` on Linux. |
| `tutorial_test.odin` | Programs, auxiliary files, outputs, panics, and diagnostics extracted from tutorial fences. |
| `runtime_test.odin` | Runtime-header ABI agreement and concurrent runtime-cache creation/reuse. |
| `checker_fuzz_test.odin` | Deterministic source mutation; failures reduced and saved under `tests/tmp/fuzz/`. |
| `compare_test.odin`, `compare/` | [The comparison of two compilers](#comparing-two-compilers): two runs of `lokec` agree, on a sample or with `-Full` on every program in the repository and the fuzzer's mutants, a compiler altered in one way for each kind of run is told from it, and the [compiler in Loke](self-hosting.md) agrees with it over what is ported. |
| `phases_test.odin` | `check-phases.ps1` names the ported phases that a changed source reaches. |
| `borrow_matrix_test.odin` | Generated programs crossing place forms with mutable copies, payload bindings, borrows, slices, and traversals, and the uses beside them in straight-line code, branches, and loops, judged against `matrix_expected`, a model of the reborrow rules written apart from the compiler. |
| `carrier_store_matrix_test.odin` | Carriers stored through carriers, copied or reordered, as fields or in records, with a temporary or in a statement, through each place form, against verdicts worked out by hand. |
| `returned_view_matrix_test.odin` | Matrices of borrows that cross a call. Views, pointers, and records and options holding a view, taken one to five loads below an argument by a call and in place, over recursive, indexed, and branching types, each way to pass the argument, and results, `inout` arguments, and globals. Whatever write is refused beside the borrow taken in place is refused beside the call's. And each way a call can take a view, against each way another can write what it is of, by each kind of parameter, receiver, `dyn` view, generic, procedure value, pack, and closure: refused while the view is in use, and accepted once it is not. The same is asked of two read-only parameters, fields, and views that may lead to one value, of a parameter and a global or two globals that may, and of two places below one parameter in linked and branching types. |
| `global_view_matrix_test.odin` | Generated procedures where one global holds a view of what another owns: each owner, holder, and way to set it, against each way to release the storage and to use the view, refused where the use comes last, and accepted where it comes first, the view is taken again, or nothing is released. |
| `dyn_slot_matrix_test.odin` | Generated procedures holding what a slot returned, for each kind of result and each place a `dyn mut` view may be, beside each way to change or read what it views, and returning it. |
| `implicit_call_matrix_test.odin` | Generated procedures around each call the language makes itself, of `==`, `hash`, `<`, `iter`, `next`, a copy hook, and `format`: given a value in each kind of place, whose carrier is one to five loads down, beside a view of what the call may write; and given what a global stores, where the call runs a block or the caller has one open. |
| `region_matrix_test.odin` | Generated programs building an owner in a local, received, or default allocator region through an inline value, generic calls, a generic operator, a method, a delegated operator, conversions, moved or written arguments, and a copy a container makes, then resetting the region, letting the owner leave it, or handing it to a task, judged against `region_expected`, a model of the region rules written apart from the compiler. |
| `overload_matrix_test.odin` | Generated procedure groups of two or three members in either order, crossing conversions, parameter modes, variadic and defaulted parameters, bounds, and specialization, called with each of a list of arguments. `overload_expected`, a model of the ranking rules written apart from the compiler, names the member each call selects, and each member's own result type makes any other selection a compile error. |
| `index_sum_test.odin` | One generated program indexing a fixed array, a slice, and a dynamic array with `a + b` and `a - b` in four index types, run once for each pair of boundary operands, unoptimized and optimized. `index_sum_expected`, exact arithmetic written apart from the compiler, names the element each run prints or the panic that ends it. |

`every_diagnostic_code_is_pinned` requires each diagnostic to have a test or a
reasoned entry in `UNPINNED` in `tests/corpus_test.odin`. Fuzzer failures become
regressions with their fixes; `LOKE_FUZZ_SEED` and `LOKE_FUZZ_MUTANTS` explore
more cases. Harness workers collect results and assertions run on the test
thread; child processes use the shared `subprocess` package without
busy-waiting. Each child inherits only its standard handles and runs in a Job
Object, or on Linux leads a process group, and the harness gives every launch a
deadline, `DEADLINE` in
`tests/corpus_test.odin` (five minutes): a launch still running then is ended
with every process it started, and its case fails with `Timeout` rather than
hanging the gate. What `lokec` starts has no deadline of its own and stays in
`lokec`'s Linux process group, so the harness's deadline reaches it too. The
tests `lokec -test` starts also end with it however it ends: on Windows the
kernel ends their job when `lokec`'s handle to it closes, and on Linux a child is
ended with the thread that started it.

The interactive LSP and Windows debugger harnesses also enforce a deadline for
the whole child process: five minutes for LSP and one minute for the debugger.
An LSP server that stops reading cannot hold a pipe write indefinitely, and
repeated debug events do not extend a debuggee's run.
The generated borrow, store, region, and overload matrices require the expected
compiler exit status as well as the expected diagnostics; unrelated or unmatched
errors fail the matrices. Concurrent example tests use separate build outputs.

For individual suites:

```powershell
odin test src -vet-unused -vet-shadowing -vet-packages:lokec -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
odin build src -out:lokec.exe -vet-unused -vet-shadowing (.\build-stamp.ps1)
odin test lsp -vet-unused -vet-shadowing -vet-packages:lsp -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
odin build lsp -out:loke-lsp.exe -vet-unused -vet-shadowing (.\build-stamp.ps1)
odin test tests -define:ODIN_TEST_TRACK_MEMORY=false -vet-unused -vet-shadowing -vet-packages:tests
```

**Rebuild before direct integration runs after compiler changes.** The harness
uses existing `lokec.exe` (or `LOKEC`) and `loke-lsp.exe` (or `LOKE_LSP`);
`odin test tests` rebuilds neither.
Add `-define:ODIN_TEST_NAMES=<name>` to select an Odin test procedure:
`programs_run` selects the executable corpus, and `tutorials_compile_and_run`
selects tutorial programs, not a single source file.

For direct optimization runs, set `$env:LOKE_TEST_FLAGS = "-opt=speed"`, then
restore/remove it afterward. Run/trap, package, example, and tutorial
compilations honor it; `test-all.ps1` manages it itself.

Unit tests track allocations and fail on leaks and bad frees through
`-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`. Build with
`-define:LOKE_TRACK_MEMORY=true` to report whole-compilation leaks and bad frees.
`-vet-packages` confines test vetting to the repository package.
`test-all.ps1` rejects tool launch failures and judges a launched tool by its
exit code, so it also runs under Windows PowerShell 5.1 with its output
redirected (`*>`, `2>&1`, `Tee-Object`); there the first stderr line of a tool
is shown as a `NativeCommandError` block, which is noise, not a failure. Running
a suite directly in 5.1 with `2>&1` and `$ErrorActionPreference = 'Stop'` stops
at that line; use PowerShell 7 (`pwsh`, as CI does) or check `$LASTEXITCODE`
instead.

Test code deletes directories with `remove_tree` (`lokec.remove_tree` from the
language server's tests, and its copy in `tests/corpus_test.odin`), never
`os.remove_all`. On Windows that call goes through the shell, which raises and
then handles an access violation of its own; Odin's test runner catches every
access violation with a vectored exception handler and stops the running test
as a `Segmentation_Fault`, intermittently and in whichever test was deleting. A
delete the shell cannot do may also raise a message box, which the suite then
waits on forever. `test-all.ps1` rejects the call.

#### Comparing two compilers

[tests/compare](../tests/compare/compare.loke) is a Loke program that runs two
compilers over every program, package, library, and source file in the
repository, with the same flags and relative paths in a clean copy of the tree
for each, and reports the first difference of each kind in exit status, output,
and files written. `-fmt` and `-fmt-check` are given a directory with the source and with
the source in another layout, as the sources here are laid out already. Beside the [self-hosting plan](self-hosting.md), it shows
whether a change to the compiler that should alter nothing did: build the parent
commit's `lokec` and compare.

```powershell
.\lokec.exe tests\compare -opt=speed -o compare.exe
.\compare.exe old-lokec.exe .\lokec.exe tests\tmp\compared -phases=check,emit
```

A second compiler that exits 3 and ends with a line `not ported: ` lacks a part the run needs, as the one in `compiler/` does
for now ([Thin slice](self-hosting.md#1-thin-slice)). Such a run is counted as not ported and
not compared, nor given to the first. One that exits 3 without saying so has panicked, and is
compared. Where `PORTED` in [compare.loke](../tests/compare/compare.loke) lists the run,
lacking anything is a difference.

A checked dump is compared in part. In place of each declaration and body that the second
lacks, it has a mark that ends in the reason, as `unported :name` or `unported body :name`, which
also says where that is,
and `perhaps` in place of `unported` where an undecided `when` holds it
([dump.loke](../compiler/program/dump.loke) writes them, and
[the driver's](../tests/compare/dump.loke) reads them). Every entry without a mark has to be the
first's, in its order, and every entry of the first has to be there or have a mark that
covers it, so that none is missing in silence; the run then exits 3 and ends with
`not ported in part: `. Which generic instances there are only a dump without any mark says. Of such a
program each diagnostic the second gives has to be the first's too, in its order, with all that come of
loading and declaring packages, and where the program's own packages have no mark, it has to give
all. The driver prints how many runs of each kind are not ported, and how many entries of checked
dumps, those of a bundled package once; `the_compiler_in_loke_agrees` holds limits for them.

[tests/syntax_record](../tests/syntax_record/record.odin) is one program in Odin and one in Loke that
write all that lexing and parsing give of a list of sources, with where the comments are, the
corrections, which neither compiler prints, and the text of every doc comment.
`both_record_the_same_of_every_source` compares the two over the sources of this repository and those
its tutorials show, and with `-Full` over the mutants. As each reads all its
sources in one process, they also compare thousands of generated ones in seconds.

The whole corpus takes one to two minutes for each of the phases `syntax`
with `format`, `check` with `api`, and `emit` on six cores, and `settings`, which repeats the
emission under each option that reaches it, about ten; `-sample=N` takes every
Nth case, `-also=<text>` adds to those the ones whose path holds the text, and `-only=<text>`
takes no others. `-mutants=<directory>`
adds programs of another directory, such as `tests/tmp/compare/mutants` after a
`-Full` run.

For documentation-only changes, run `check-citations.ps1` and `bundle.ps1`;
compile affected examples or run the tutorial suite when needed. A full compiler
gate is unnecessary. Preserve cited headings when reorganizing this guide.

For performance changes, build the baseline compiler and run:

```powershell
.\perf.ps1 -Out before.json
# Make the change and rebuild lokec.exe, then:
.\perf.ps1 -Baseline before.json
```

Use the same machine and workloads. The script measures front-end and full-build
time, peak working set, executable size, and benchmark runtime, and times
`loke-lsp.exe` editing `bench/workspace` (see [Language
server](#language-server)). Timings use the fastest of three runs, and every
run's benchmark output must match. A program or server operation slower than
`-TimeoutSeconds` fails the run. Each record carries a hash of the program's own
sources, not the standard library's, and a figure measured on other sources than
its baseline's is shown as `(sources changed)` rather than compared. CI compares
with the latest release's `perf.json`; releases attach their own record. The
tests of `perf.ps1` itself drive it with `tests/perf/fake_compiler.loke` in
place of `lokec`. For structural backend refactors, also compare emitted `.ll`
using identical source paths and options to catch naming or ordering drift.

### AddressSanitizer

`programs_are_clean_under_address_sanitizer` in `tests/sanitizer_test.odin`
builds each `run/` and `trap/` case, and `runtime/*.c`, with Clang's
AddressSanitizer. Each case must behave as its expectations say, and neither it
nor a process it starts may be reported. It finds a read or write outside an
object on the heap, on the stack, or in a global, and a use of memory after it
was freed, of a large local after its block ended, or of a frame after its
procedure returned, whether or not the output shows it. Before the corpora it runs the broken programs in `tests/asan/`, which
must be reported, so that a sanitizer that sees nothing cannot pass. Only
`-Full` runs it: it takes about six minutes on six cores on Windows, much of it
the sanitizer's own start in each process, and two on Linux. To run it alone:

```powershell
$env:LOKE_TEST_FULL = "1"
odin test tests -define:ODIN_TEST_TRACK_MEMORY=false -define:ODIN_TEST_NAMES=tests.programs_are_clean_under_address_sanitizer
Remove-Item Env:LOKE_TEST_FULL
```

A failure quotes the report of a second build of the case with `-g`, which names
Loke's procedures and lines. The programs stay in `tests/tmp/asan/`, as
`<case>.exe`, `trap-<case>.exe`, and, for a second build, `debug-<case>.exe`,
with their IR and reports beside them.

The compiler has no option for this. All the sanitizer needs of it is an
attribute on each function, which the test adds to the output of `-emit-ll`; the
rest is Clang's flags. A `-sanitize` option would also have to choose a runtime
to cache, answer for `-opt`'s bitcode link, and place a DLL beside each
executable, on every target, and would then be a promise to users, whom the
language keeps from these errors outside `core:unsafe` and foreign code. The
test therefore does not cover:

- The compiler's own link, and code above `-opt=none`. The test builds at `-O0`,
  since the optimizer may delete a bad access before it is instrumented.
- C libraries, whose code is not instrumented, beyond the functions the
  sanitizer intercepts, such as `memcpy`.
- Leaks: a program may exit holding memory.
- `thread_spawn_failure_unwind`, which uses up the memory its process may commit
  and leaves the sanitizer none.
- `thread.stack_remaining`, which measures from a local's address. Finding a use
  after return moves an instrumented procedure's locals off the stack, so the
  test leaves this one uninstrumented.

A case that imports a new system library on Windows adds it to
`FOREIGN_LIBRARIES`, since `-emit-ll` leaves linking to the harness.

### Standard-library verification

Use `tests/run/lib_*.loke` and examples. Cover the boundaries relevant to the
API:

- Empty/binary data, valid/invalid UTF-8, and rune offsets.
- Unicode and long paths; missing, inaccessible, read-only, and existing paths.
- Short reads/writes, EOF, interruption, broken pipes, and redirected handles.
- Limits just below/at/above the boundary; `Limit_Exceeded` destroys partial
  owners.
- Allocation failure with unchanged destinations; a small `mem.Arena` makes it
  deterministic. Also check close followed by drop, double close, and unwind.
- For `core:encoding/binary`: hand-written byte vectors in both orders, so that a
  reader and writer sharing a mistake cannot agree; after every failure,
  `error.offset == r.offset()` and nothing moved; lengths and counts just below, at,
  and above each bound, through every integer type, with `i128` and `u128` values
  beyond `u64` saturating in the diagnostic; a scripted sink that counts its calls,
  for short writes, a failure inside a field, and requests refused at the end of the
  offset range without reaching it. `examples/binary_records.loke` truncates a record
  at every length and flips each of its bits.
- For `core:checksum`: the catalogue's check values, every split of the check string,
  and `lib_checksum_reference`, which compares each table entry and each update path
  with a bitwise computation from the Rocksoft model, from outside the package. For
  `Adler32`, zlib's known answers, a first sum of zero, and runs of `FF` around the
  5552-byte reduction from the largest sums, against a reduction after every byte.
- For `core:compress`: `lib_inflate_vectors`, written by
  `tests/model/inflate_vectors.py`, has streams composed a bit field at a time from RFC
  1951, one for each block kind and each refusal, which Python's zlib must agree about
  unless it is stricter than the RFC, and zlib's own at several levels and strategies. A valid stream is also tried behind a
  prefix, before a trailing byte, one byte under its limit, cut at every length, and with
  each bit flipped. `lib_zlib` covers headers, windows, checksums, reserved capacity used
  to its last byte, and arenas that run out before and after output has begun.
  `lib_compress` compresses every shape of input and reads it back, and pins small
  streams; the package's own tests check the predicted size of stored blocks, the
  symbols, and the limited code lengths. `tests/compress_test.odin` reads the streams of
  `tests/compress/streams.loke` with Odin's own decompressor.
- For `core:image/png`: `tests/png_test.odin` compares every file of PngSuite, in
  `tests/png/suite` under its own licence, with Odin's reader, and checks why each broken
  one is refused. It then has Odin's reader read each image as `png.encode` writes it.
  `lib_png` builds files a chunk at a time: every filter, transparent
  colours, sizes and limits, the rules for chunks, and image data split anywhere. Files
  are cut at every length, and have each bit flipped: with the chunks' checksums left
  wrong, with them put right, and in the rows before those are compressed. `lib_png_encode`
  reads back every format at every size to 9 by 9, with and without gaps between rows and
  at each level, pins the bytes of one small image, and runs out of memory at every stage.
  The package's own tests split image data into chunks of every length and check which
  filter a row gets. `lib_image` widens every format to every other.
- For `core:random`: known-answer vectors from each generator's reference
  implementation, draw counts compared through `state()`, a scripted `Source`
  for rejection paths and float ends, and seeded statistical checks with
  generous bounds: moments for continuous distributions, and Pearson's
  chi-square against the exact mass function for counting ones. An
  `.expected` file holds only seeded values and comparisons, never an
  entropy-seeded draw. `lib_random_ziggurat` checks the distribution tables against a
  recomputation, and `lib_random_pcg` pins vectors from numpy's PCG64DXSM.
- For `core:container`'s `Priority_Queue` and `Deque`: random operations checked
  against a sorted array and a plain array, crossing every wrap and growth boundary,
  and `make_contiguous` at every head and length of one capacity. A move-only element
  whose drop hook counts is dropped exactly once on each path, including a panicking
  comparator or drop under `unwind` on wrapped and unwrapped rings (`tests/trap/lib_deque_*`).
  `tests/err/lib_deque_borrows` and `lib_priority_queue_borrows` keep a compiler or
  library change from quietly unhooking a borrow or a region. `Set` is checked against an
  array of flags, with sets of random members as the other operand, and `Ordered_Set`
  against `Set`. `Ordered_Map` is checked against a sorted array, and the package's own
  `ordered_map_test.loke` checks the shape of the tree at every size up to three levels.
  `Slot_Map` is checked against an array of its entries and of every handle that was removed,
  and its own `slot_map_test.loke` runs slots through their last generations.
- For `core:time`: known answers checked against another calendar
  implementation, at both ends of every range and around 1970; a walk over
  every day from 0000-01-01 to 9999-12-31; every parse error; and a
  print-then-parse round trip for every type and style. The package's own
  tests, in `core/time/zone_test.loke`, give the zone rule evaluation known
  rules: the European Union's, the United States', New South Wales',
  Windows' records of zones whose rule changes at a new year, and the fixed
  rules a system zone can supply. `lib_time_zone` compares the system zone
  with `SystemTimeToTzSpecificLocalTimeEx`, or `SystemTimeToTzSpecificLocalTime`
  for a zone with a fixed rule, in the machine's own zone. An
  `.expected` file holds no clock reading or offset of the machine's zone,
  only comparisons with one.
- For `core:math/repro`: `tests/math_oracle.odin` is an independent oracle,
  outward-rounded interval arithmetic on `core:math/big` integers with Ziv's
  doubling of the precision, since the Windows toolchain provides no MPFR, and
  a fixed precision followed by a cast could itself round twice. Host `libm`
  is not an oracle. It implements every special case of the package's
  contract. `tests/repro_test.odin` checks the tables and constants against
  the oracle's derivation, the fast paths against the slow paths over
  hundreds of thousands of seeded arguments, near multiples of pi/2 and of
  every magnitude, the results against the oracle, arguments pinned to reach
  each retry, and compile-time against run-time results, at every
  optimization level and at `x86-64-v3` with and without dispatch.
  `test-all.ps1 -Exhaustive`, about 25 minutes on six cores, runs every `f32`
  bit pattern through the package with and without its first approximations
  (`F32_FIRST_APPROXIMATION`); the release checklist runs it, and CI does not.
  `tests/cpu_test.odin` disassembles an object build to show that at baseline
  only a dispatched procedure's `.v3` copy holds an instruction beyond SSE2,
  and that a written `a*b + c` is not fused at any level. A finite corpus is
  regression evidence, not a proof of correct rounding; a change to
  coefficients, range reduction, or a bound states its derivation in the
  source. Real non-FMA hardware, or an emulator such as Intel SDE, is not
  tested.

Use fake short readers/writers as in `lib_io` and isolated temporary directories
as in `lib_fs`. `lib_term` covers output and redirected handles;
`lib_term_console` drives console input by writing records into the input
buffer of the console the test run is using, because Windows 10 cannot allocate
a hidden one. Do not type into that console while it runs, or the keys are read
along with the records. It also checks that leaving raw mode restores the
console's mode. Restoration during unwinding and the console control handler
remain manual checks with `examples/keys.loke`.

## Reusable batch sessions

`src/session.odin` owns one `Compiler`, copied configuration and overlays,
session arenas, and optional package checkpoints. CLI presentation stays in
`main.odin`; filesystem/toolchain policy stays in `emit_llvm_toolchain.odin` and
`emit_llvm_runtime_cache.odin`.

| Operation | Contract |
| --- | --- |
| `init_session(&s, config)` | Initialize a zeroed session; copy configuration strings/arrays. Defaults to `DEFAULT_COMPILATION_CONFIG`. Invalid configuration returns false with diagnostics; a live session cannot be reinitialized. |
| `check_session(&s, input)` | Replace the compilation, reload inputs, check, validate entry/exports, and finalize. Return false with diagnostics on errors. The input path is copied. |
| `check_session(&s, input, documentation = true)` | Check for `-doc` and `-api`, without executable-entry validation or emission finalization. Cannot emit. |
| `check_session_incremental(&s, input, documentation = false, defer_analysis = false, poll, poll_data)` | Reuse an eligible dependency prefix; otherwise perform a full check. Documentation checks reuse their own checkpoints. See [Incremental checking](#incremental-checking). With `defer_analysis`, stop once every body is checked, leaving the rest to `analyze_session`. `poll` runs between bodies, may query nothing of the session, and abandons the check by returning true: `s.compiler.check_abandoned` is set and there is no snapshot, but the packages it finished are reused by the next check. |
| `analyze_session(&s, poll, poll_data)` | Finish a check that deferred its whole-program analysis: provenance, providers, entry/exports, finalization. The snapshot stays valid and gains the new diagnostics. `poll` runs between bodies and may query the snapshot; returning true abandons the analysis, and the program must be checked again. |
| `settle_interface(&s, poll, poll_data)` | Settle ahead what `interface_of_source` reads of the program on every target, where `interface_owed(&s)` says that is still to do. `poll` is as for `analyze_session`, except that a program it abandons stays checked. |
| `session_check_stats(&s)` | Rechecked/reused package IDs and semantic/checkpoint byte counts. ID slices expire on the next check or destruction. |
| `invalidate_session(&s)` | Expire the result after external changes. Repeated calls are safe; false only for an uninitialized/destroyed session. |
| `emit_session_ir(&s)` | Return module text and a success flag; no files or tools. Requires a successful finalized check. Each module remains allocated until the next check or destruction. |
| `emit_session(&s, options)` | Write artifacts using `Emission_Options` (`output`, `emit_ll`, `keep_temps`, `runtime_dir`). Optimization/build mode come from configuration. An empty output returns 2 without a diagnostic and permits retry; otherwise return toolchain status. |
| `destroy_session(&s)` | Release all owned storage. Safe on zeroed sessions, after failures, and repeatedly. |

Do not copy a live session or `Compiler`: allocator pointers refer into them.
The allocator captured at initialization must outlive the session. One the compiler
does not know to take a lock keeps a check on one thread
([Passes over the bodies](#passes-over-the-bodies)). Configuration
is fixed; create a new session to change it. Operations require exclusive access
except for the concurrent queries described below.

`s.compiler` exposes borrowed sources, syntax, IDs, diagnostics, and emitted
text. Their lifetime ends at invalidation, an overlay edit, the next check (even
if it fails), or destruction. Copy anything needed longer. Batch/documentation
checks discard checkpoints; batch checking remains the reference for incremental
results.

## Snapshots and queries

`overlays.odin` supplies unsaved sources; `queries.odin` exposes recorded
checking results; `query_index.odin` indexes checked syntax, committed
generic/static-loop clones, and the copies signatures were checked from. The query arena and formatted type names are built
lazily on the first snapshot. Queries never resolve names, check bodies,
instantiate generics, or enroll artifacts.

All operations below return a success flag. Query handles carry a process-unique
snapshot ID; entry points reject stale/foreign handles and out-of-range IDs,
including after destroying and reinitializing a session.

| Operation | Result or effect |
| --- | --- |
| `set_session_overlay(&s, path, text)` | Copy a `.loke` path/text, normalized as Windows package loading does. Empty text replaces disk content. New files/directories and imported packages are supported; directory discovery includes direct `.loke` children. No disk writes. Invalid paths/extensions or uninitialized sessions return false. |
| `remove_session_overlay(&s, path)` | Restore disk loading or remove an unsaved-only file. An absent overlay returns false without invalidation. |
| `session_snapshot(&s)` | Capture current views, even after failed initialization/checking. False for zeroed/destroyed sessions or after invalidation until a check runs. |
| `query_file` / `query_source` | Loaded file ID or path, source text, and line-start byte offsets, including loaded manifests. `bundled` marks a file of the `base:` or `core:` library shipped with the compiler. |
| `query_symbols` / `query_symbol` | Written bindings and their names, kinds, types, and definitions, including locals, parameters, fields, enum members, and union variants. The checker has no symbol for a variant, so a snapshot adds one for each declared variant and one for each union type's (`add_query_variants`). Each also has its whole written declaration (`extent`, from its first attribute; the name alone for a binding with no declaration, such as a loop binding) and `parent`, the innermost other written binding whose extent contains its own: a field's record, a member's enum, a parameter's, local's, or loop binding's procedure. A written binding is spelled as an identifier, so generated declarations named after their syntax, such as a capture literal's record, are omitted. `owner` is the type of an `impl` or `extend` member. `scope` is where a local, parameter, or loop binding can be named: the innermost block, statement, switch case, or procedure holding its name, and for a `foreach` binding the loop's body, since the iterable is checked before the loop binds, or for an `if (case ...)` binding the matched block. A generic parameter's is the whole record, interface, or `impl` block; a selected `when` branch is not one, since its braces open no scope. |
| `query_documentation` | A binding's doc comment, as `-doc` reads it, or what `PREDECLARED_BUILTINS` says of a predeclared procedure; caller-owned. False when there are none. |
| `query_at` | Narrowest written node at a half-open byte offset; available symbol/type independently, including selected overloads or generic instances. `type_value` marks a node that denotes its type rather than a value of it, and `label` a name that declares something with no symbol, such as a parameter of a procedure type or an interface's slot, so it is no use of another binding. |
| `query_selector_operand` | The written operand of the selector whose name holds an offset, described as `query_at` describes a node. Parentheses are not part of an operand's span, so `(outer).x` gives `outer`. An implicit dereference is skipped: `p.m()` through a pointer gives `p`, whose own members come first. Instances merge as in `query_at`: an unchecked generic template adds nothing, and only instances that disagree hide a part. |
| `query_visible` | Bindings an unqualified name can reach at an offset, innermost first: locals whose `scope` holds the offset and whose name ends before it, then the file's package scope with its imports, then the predeclared names. Shadowed names are omitted. With `named`, only what that name reaches. Caller-owned. |
| `query_implicit_names` | Member names reached by name where no use spells them: those the compiler looks up itself (`call`, iteration and its associated types, `format`, `hash`, `len`) and the slot names and selected members of every interface the program uses, wherever a requirement spells them. |
| `query_members` | What may follow `operand.` for a `query_at` result: a package alias's public declarations; a type's enum members or union variants and members; a value's fields and methods, through a pointer or box. Members are those recorded and visible from the file's package, so one contributed on demand appears once a lookup created it; checking an unfinished `value.` creates what an editor lists. An operation the compiler checks itself, such as `text.copy()` or `Color.values()`, has no symbol and gives its `signature` instead. The operand may lack a symbol or a type; a handle it has is checked as every other is. Sorted by name; caller-owned. |
| `query_type` | Recorded name, kind, element type, and fields. Zero IDs mean unavailable. |
| `query_definition` | Snapshot-scoped written location; false for builtins/synthetic bindings without definitions. |
| `query_references` | Exact-binding named uses, deduplicated across generic/static-loop clones; excludes implicit operations. A captured name read in its capture literal's body is a use of the capture, not of the record field lowering reads. `include_definition` defaults to false. Caller owns the array and must `delete` it with the query allocator. |
| `query_implementations` | The declared types the program needed to satisfy an interface, each written type once, in no order. Caller owns the array. |
| `query_signatures` | Procedure/group signatures: the written text and parameter names. A generic template's are both its written syntax's, a bundled package's built-in's its `@(intrinsic)` declaration's, and a predeclared one's from `PREDECLARED_BUILTINS`. |
| `query_diagnostics` | Captured severity, code, message, labels, locations, and notes. Snapshot before emission to capture checking diagnostics; later emission cannot alter that view. |

See [queries.odin](../src/queries.odin) for full signatures. Except for reference
arrays, returned strings/slices are borrowed, read-only, and expire on
[invalidation](#invalidation-rules); snapshot tokens do not retain compilations.

After the first `session_snapshot` builds views, later snapshot/query calls may
run concurrently. Allocating queries use the calling thread's `context`. The
first snapshot, invalidation, overlay edits, checks, emission, and destruction
all require exclusive access.

Failed checks expose loaded sources, diagnostics, and whatever semantics were
recorded. Unresolved/inactive nodes have no semantic result; signature queries
omit erroneous signatures. Position queries never substitute a parent for an
unresolved narrowest node. If specializations disagree at one written position,
that symbol/type component is unavailable; shared binding identity can remain
when only types differ. References from failed checks are partial.

## Invalidation rules

Invalidation expires the **whole compilation's public snapshot**, clears
emission readiness, and releases query storage. Configuration, overlays, and
package checkpoints remain. Overlay replacement/removal and each new check
invalidate old views; a failed check replaces the preceding result and cannot
emit. A session whose initialization failed is not configured and starts no
check: `check_session` and `check_session_incremental` return false without
invalidating, so the snapshot holding the configuration's diagnostics stays
valid until an overlay edit or `invalidate_session` expires it, after which the
session has none.

Disk changes do not update snapshots automatically. Call `invalidate_session`
when notified, or check again directly. Notification performs no reads/checking;
events may be batched. Do not filter solely by `query_file`: new or missing
files, imports, package members, and nearer manifests may affect previously
loaded code.

Batch checks rebuild everything. Incremental checks validate the full input set
before reusing a prefix. Reuse depends on root identity/mode, working directory,
exact source bytes and directory membership, overlays, import/selection state,
nearest/transitive manifests (including previously absent ones), collection
roots, and provider selections. Configuration, compiler identity, and target are
fixed by the live session.

Exported signatures alone are insufficient: CTFE bodies, generic bounds and
lookup, inferred global writes/provenance, and formatting/drop hooks can change
dependents without changing a signature. Their derived registries, diagnostics,
queries, and emission must be rebuilt or restored to a valid checking boundary.
Semantic IDs and generic-instance keys are compilation-local cache keys.

Foreign inputs, runtime sources, toolchain identity/environment, output paths,
and artifact options are read during emission. There is no cache of complete
program artifacts; the [runtime-object cache](#runtime-and-library-boundary) is
separate. A future persistent cache must include compiler identity and all
relevant inputs rather than treating version strings or signatures as
sufficient.

## Incremental checking

The CLI uses batch checking and allocates no package cache. The opt-in
incremental API reuses only static graphs without selected providers. A graph is
static when no `import` sits inside a file-scope `when` that is still to be
settled; then each package settles its own `when` selection, which reads only that
package and what it imports, after preparing its declarations and before any
dependent is prepared. A `when` that holds an import and asks only which build this
is, as `LOKE_OS == .Linux`, settles as its file is loaded (`activate_loaded_items`).
Batch checks take the same path, and the bundled library's platform `when`
blocks no longer force a full check. Whole-program provenance/provider analysis,
entry/export validation, and finalization still run; LLVM emission remains
whole-program.

Before preparing each package, a checkpoint saves compiler fields, the semantic
arena watermark, and its used bytes. Incremental sources, syntax, diagnostics,
and registries share that arena, so images capture earlier mutable data as well
as new allocations. Allocator pointers keep naming the same live `Compiler`;
checkpoints cannot move between sessions. Restoration recreates disposable
analysis/emission arenas.

Before reuse, a temporary loader re-resolves manifests and collections,
enumerates packages, and reads source bytes through overlays. It compares
root/mode/current directory, manifests, roots, membership, package clauses, and
ordered imports. Timestamps and hashes do not substitute for byte equality.

Restore the nearest checkpoint at or before the earliest changed package and
recheck the entire suffix, including unrelated later packages. Checkpoints stop
at errors, so edits after an error restart there. Even unchanged inputs recheck
the final package. This rolls back cross-package effects from generics, CTFE,
and registries rather than trusting unchanged signatures.

After restoration, compare every suffix source with current inputs, including
edits made since older checkpoints. Reparse changes at their original source
indices, in that loading order as a batch parses them, and rebind imports to
refresh spans. Keep the checkpoint before those
replacement allocations, discard/rebuild later checkpoints, reclaim query and
emission storage, and issue a new snapshot ID.

Full-check fallbacks are:

- First use; changed input, working directory, or root mode; switching between
  batch, documentation, and executable checking.
- Added/removed files or packages; changed manifests, collection roots, package
  clauses, file attributes, or import paths/aliases.
- An `import` inside a file-scope `when` whose condition names a declaration, or
  selected providers.
- An edit to a file with an `import` inside any file-scope `when`.
- Source read, UTF-8, or BOM failures; unavailable checkpoints.
- Syntax errors in an edited file when the restored boundary holds warnings. A
  batch reports syntax errors while loading, before any checking, so they
  precede every warning; after a boundary they follow its diagnostics.
  Checkpoints hold no errors, so with no warnings the order is the same.

Semantic errors and syntax errors in an edited file may retain an unaffected
prefix and are retried after repair. A full check whose sources have syntax
errors keeps no checkpoints, so the check after the repair is full as well.
Fallbacks rebuild eligible checkpoints. Images have a 64 MiB payload limit;
oldest boundaries are evicted first and oversized images are not cached. The
exception is the boundary before the earliest package the last edit changed, which
may take 1 GiB and is kept over later ones: a program past some 40,000 lines
has no smaller one, as its whole syntax is loaded before the first package is checked.
`session_check_stats` reports package reuse, semantic-arena usage, and image
payload, excluding metadata, other arenas, and OS overhead. These are accounting
counters, not working-set measurements.

On `bench/workspace`, five packages over twelve bundled ones, an edit to the
root package rechecks one package of seventeen. When incremental checking was
introduced (2026-10-14), an optimized build checked in about 52 ms instead of
72 ms. Almost all of what remained was whole-program
provenance analysis, about 43 ms, which runs over every checked body,
including the bundled library's. The checkpoint images took about 57 MiB, and
the first check about 45 ms longer to capture them. Equivalence and cost
evaluation continues in [Compiler services](future-plans.md#compiler-services).

On a program of 130,000 lines, an edit to its last package is checked again in 0.5
seconds instead of 2.2, and one to a package in the middle in 1.7 (2026-12-28). The
image takes 0.9 GiB for the first and 0.4 for the second, and the snapshot after it
0.5 seconds.

## Language server

`lsp/` builds `loke-lsp.exe`, which speaks the Language Server Protocol on
stdio. Behavior and configuration for users are in
[Language server](compiler-guide.md#language-server).
The server never duplicates the front end: every result comes from the
[session](#reusable-batch-sessions) and [snapshot](#snapshots-and-queries) APIs.

| File | Responsibility |
| --- | --- |
| `main.odin` | Command line, reader thread, inbox, debounce, and the main loop. |
| `jsonrpc.odin` | `Content-Length` framing, JSON output, and tolerant field access. |
| `server.odin` | Lifecycle, request/notification dispatch, cancellation, configuration, and open documents. |
| `disk.odin` | Changes on disk, for a client that cannot watch files. |
| `roots.odin` | Root assignment, checking, diagnostic conversion, and publication. |
| `requests.odin` | Request queueing, waiting, cancelled and stale requests; hover, definition, and document symbols. |
| `editing.odin` | Completion and signature help, from the compiler's tokens and the queries above. |
| `calls.odin` | Call hierarchy and go to implementation, across roots. |
| `rename.odin` | References and rename across roots, and rename's refusals. |
| `tools.odin` | Formatting and the documentation command, through `-fmt` and `-api`. |
| `actions.odin` | Quick fixes, from the [corrections](#corrections) of the root's diagnostics. |
| `paths.odin` | `file:` URIs, path keys, UTF-8/UTF-16 positions, and a snapshot location as a protocol location and range. |

A reader thread frames stdin into an inbox. The main thread runs checks, so it
has the compiler's [stack reservation](#driver-source-and-syntax). It applies
every queued message in order, then waits for edits to pause briefly, then
performs one step of `run_pending_work`. A `$/cancelRequest` cancels a request
queued in the same batch or still waiting for a check. A running check is not
interrupted: its result is discarded if an edit arrives first. `shutdown` drops
pending work; `exit` and the end of input stop the process.

Each root is one `lokec` input with its own `Compilation_Session` and the same
fixed configuration. Every open document is an overlay in every session, applied
by `apply_overlays` when the root is checked, since an overlay expires the
session's snapshot. An edit marks every root dirty because any root may import
the edited file. Opening or closing a document whose text is what a root last
read leaves that root as it was (`mark_reread`). A change
that leaves the text as it was changes only the version its diagnostics are
published with, so no root checks again and no waiting request becomes stale. A
document's own root is its directory, or the file when two or more sibling files
declare `main`. `refresh_roots` assigns a document to another root whose last
check loaded its file, provided that root is a project root, which the client
named in `roots`, or some other open document's own root, so closing an application returns its imported packages to their own
roots. If several roots qualify, it picks the outermost: the one whose own
package no other candidate loads. Otherwise the document gets its own root.
`declares_entry` runs the compiler's lexer and looks for `main :` outside
brackets, once per document revision; each refresh counts open entries by
directory. Assignment runs again after every check, so it does not depend on the
order documents were opened, and waits for the first check of a project root,
which shows what it loads. Roots that no open document uses are destroyed,
project roots excepted. `check_root` uses `check_session_incremental`, in
documentation mode when the root package is not `main`, so a root reuses the packages before
the first one an edit reached. A root no edit reached reruns only its last
package. It records the paths of loaded sources and copies snapshot diagnostics
into the root's result arena with client positions. Diagnostics with no source
location are shown on that root's open documents.

A client that cannot watch files reports no change made outside it, and may
never reopen a document it has open. `notice_disk_changes` runs for one before
each batch of messages. It lists each watched directory and compares the names,
sizes, and modification times of its sources and manifest with what it saw
last; a difference is handled as `workspace/didChangeWatchedFiles` is.
`watch_root` adds directories after each check: those of the loaded sources, the
root's own, and `Compiler.missing_packages`, where discovery found no package. A
directory is first seen only after the check that read it, so a file in it
written since that check began has the root check again. A document is `saved`
while its text is what its client opened or saved the file with; when its
directory changes, it takes the file's text, or moves to `Server.missing` while
the file is gone, and the client's next edit or the file's return brings it
back. An unsaved document stays an overlay.

`check_root` defers the whole-program analyses, which take most of a check: on a
program of 130,000 lines, 9 of 11 seconds (2026-12-22), so an edit there is
answered in 3 to 5 seconds instead of 13. An edit that arrives meanwhile abandons
the check (`poll_edits`), as its answers would be superseded. When nothing else is left to do,
`analyze_root` runs them. Between bodies it handles arrived messages through
`Server.poll` and answers requests from the snapshot `check_root` left; an edit
to the root, or a request that needs another root checked, abandons the
analysis. Every pass that builds each body's graph asks `analysis_abandoned`
first, so a message waits for one body at most: 0.75 seconds for the largest of
that program (2026-12-22). The compiler's allocators are current while
it runs, so the callback restores the server's context first. A root that no
document uses any more is abandoned too, and then destroyed.

`loke.documentation` needs the program's summaries settled again, without the
code its target selected, which took 14 seconds there (2026-12-22).
`settle_root_interface` does it as a step of its own, handling messages as
`analyze_root` does, and stops when nothing waits for the interface any more.
`settle_interface_summaries` has the compiler hold the reduced program while it
runs, and puts the checked one back whenever it asks for messages, so a hover
never shows half-settled facts. The result is kept until the next check.

Diagnostics are published only after every root has been checked since the last
edit, and again after each analysis. In between, `publish` holds back a list that
differs from the one the client has only by lacking what an analysis still to
run found last ([why](comments.md#borrow-errors-are-held-until-the-analysis-ends)).
A file's list is the deduplicated union across roots, because an imported
package is checked by each importer. Notes are part of a diagnostic's identity:
two programs can report one error with different declarations behind it, and the
client gets both. The server records what it sent for each file and sends only
changes, including an empty list when a file has no diagnostics left. An open
document keeps the client's URI spelling and receives its version.

Position requests wait in `pending` until `refresh_roots` has run and their
document's root is clean, so the root's snapshot was taken from the document's
current text; references, workspace symbols, and rename also wait for every
other root, rename for every analysis, and `loke.documentation` for its own
root's analysis and interface. `run_pending_work` answers them before anything
else and checks a requested root before other dirty roots. Each document records the server's edit `revision`; a
request whose document changed or closed while it waited is answered
`ContentModified`, and a later `$/cancelRequest` or `shutdown` answers it as
cancelled. Before answering, the server confirms the snapshot's text for the
file equals the document's; otherwise, and whenever `query_at` records no
binding, the result is `null`. Positions just past a name fall back to the name.
Hover text and the outline come only from `Query_Symbol`, signatures, recorded
type names, written declaration extents, and `query_documentation`. Document
symbols omit anything whose `parent` chain reaches a procedure, which leaves
package-level declarations with their fields and enum members as children. Kinds
after `Array` are sent only to a client that lists them in
`symbolKind.valueSet`; others get `Class` for a struct and `Constant` for an
enum member.

Quick fixes come from the results `collect_results` kept, whose corrections have client
positions already; one that would edit the bundled library is left out there. A
generic body is reported once for each of its copies, and what corrects one, such as a
conversion to its `T`, may not suit the next, so copies that disagree get none.

Completion and signature help lex the document with the compiler's lexer to find
the cursor's context, then ask the snapshot. Neither answers inside a comment or
a literal, including one the lexer rejected, which an unclosed literal holds to
its end. After `operand.`, the operand's last byte goes to `query_at` and then
`query_members`; a `.` with no operand is recorded with the type its place
expects, whose alternatives are offered; elsewhere `query_visible` lists the
names in scope, followed by the keywords. Signature help takes the innermost
bracket open before the cursor, which must be a `(` after a name, and the
procedure or group `query_at` records there; commas at that depth, a named
argument, and a method call's implicit `self` choose the active parameter. A
parameter's label offsets point at its name, never at a type spelled the same,
and count UTF-16 units under either position encoding, as the protocol defines
them. Completion kinds after `Reference` are negotiated like symbol kinds.

References and rename identify a binding by its written definition, so every
root whose snapshot has the same binding at that place contributes its recorded
uses. Rename refuses rather than guesses: every root that loads the binding's
file must check without errors, since references from a failed check are
partial, and every occurrence of the old name in those roots' non-bundled
sources must have a recorded binding, so an inactive `when` branch, a
generic declaration nothing uses, or an interface slot's name stops it. The new name may not capture or be captured, as
`query_visible` and each binding's `scope` show, and a field or member rename
is checked at every selector against the members `query_selector_operand`
records. [rename.odin](../lsp/rename.odin) states each
refusal beside the check that makes it.

A call hierarchy item is answered statelessly: `incomingCalls` and
`outgoingCalls` find the procedure again by the item's file and position, in any
root that loads it, so its file need not be open. Callers are the recorded
references grouped by the declaration outside procedures that holds each
([why](comments.md#callers-in-the-call-hierarchy)); calls made are the names in
the declaration's extent that `query_at` binds to a procedure.
`query_implementations` lists what `interface_check` recorded in
`Compiler.interface_subjects`.

Formatting and documentation call the procedures behind `-fmt` and `-api`
rather than reimplementing them. `textDocument/formatting` needs no check, so
it is answered as soon as it is dispatched: `format_text` registers the
document's text in a scratch `Compiler` under the same encoding rules
`load_source` applies, then runs `format_source`. The reply replaces the lines
from the first that changed to the last in one edit, so both ends of its range
start a line. A refusal reports the first error and its line. The
`loke.documentation` command queues like a position request and answers with
`interface_of_source`, the interface file of the document's package. It skips
the position requests' check that the snapshot holds the document, so a check
that failed before loading it, such as for a malformed manifest, still fails
the command, and a failure names the first error `lokec -api` would report. The
root's own check serves a program as well as a library:
`Compilation_Session.documentable` says whether a documentation check would have
passed, so an executable-only error such as a missing `main` does not block the
interface. The text is built in the request's temporary memory because `interface_of_source` frees
little.

`editors/vscode/` is a thin client for VS Code and VSCodium: it starts the
server for `.loke` documents only, passes its settings as
`initializationOptions`, and shows the interface the documentation command
returns as a Loke document. Its TextMate grammar highlights from the text
alone, naming the keywords and predeclared names; `tests/editor_test.odin`
compares those lists with grammar.md "Keywords" and design.md "Predeclared
names" in both directions, so a new keyword or built-in also needs the grammar.

`lsp/server_test.odin` drives the server in process, choosing when checks run
relative to edits, and compares results after rapid edits and disk changes with
a fresh batch check. It compares formatting with `format_files` and the
documentation command with a fresh documentation-mode check.
`tests/lsp_test.odin` runs the built executable over pipes, and compares its
formatting and documentation with `lokec.exe -fmt` and `-api`.
`perf.ps1` times the built server editing `bench/workspace`, from each
notification to its answer: opening it, edits to its root package and to a
library package, and completion in an unfinished statement. Each figure
includes the 150 ms pause the server waits for further edits. When incremental
checking was introduced (2026-10-14), it answered an edit in about 295 ms
instead of 340 ms, and completion in about 290 ms instead of 340 to 470 ms,
while the server's peak working set grew from about 33 MB to about 89 MB for
the checkpoints. The provenance-normalization records in
`bench/baselines/README.md` include later timings of the same operations.

## Deliberate boundaries

- Windows x64 and Linux x86-64 only, each with its foreign ABI classification,
  and each built on its own host.
- Whole-program, single-process emission through textual LLVM, clang/NASM, and
  the C runtime. Object output exists; separate or parallel package compilation
  does not. Introduce a durable MIR only for a concrete consumer.
- The compiler remains in Odin; [self-hosting](future-plans.md#self-hosting) is
  future work.
- Debug information covers source procedures, statements, scopes, locals, and
  file-scope variables;
  compiler-contributed methods lack it. Natvis describes maps and erased values.
  See [compiler options](compiler-guide.md#common-options) for debug
  limitations.
- Recoverable panic, macros, owning type erasure, and a GC allocator are absent.
- Raw-pointer provenance, `core:unsafe`, foreign retention/aliasing, and
  cross-thread transfer remain trust boundaries.

Record spec divergences with reproductions in [known-gaps.md](known-gaps.md).
Rationale belongs in [comments.md](comments.md), unresolved questions in
[open-questions.md](open-questions.md), and later initiatives in
[future-plans.md](future-plans.md).
