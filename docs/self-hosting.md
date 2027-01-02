# Self-hosting plan (2026-12-30)

The order of work that replaces the Odin compiler with one written in Loke, the
structure the new one has, and how each step is shown to be right. It expands
[Self-hosting](future-plans.md#self-hosting), which stays the summary. It is
non-normative: [design.md](design.md) and [grammar.md](grammar.md) decide what
the language means, and [compiler-architecture.md](compiler-architecture.md)
describes the compiler that exists.

Counts and timings are of `84f67bd2`, taken on 2026-12-30 on one six-core
Windows machine with `lokec` built `-o:speed`. Update the
[status table](#status) as milestones ship, move what has become true of the
compiler to `compiler-architecture.md`, and delete this file when the last
milestone has shipped.

## The strategy

1. **Keep the output stable.** Each ported phase must match the Odin compiler
   [byte for byte](#how-a-phase-is-shown-to-be-right). By the switch this
   covers all diagnostics and LLVM IR.
2. **Redesign the data, then port the rules.** The improvement comes from new
   representations and package boundaries, decided first. The language rules
   inside them are ported closely, since they hold five months of fixes.
3. **Build itself early, check borrows last.** Emission needs [nothing of the
   borrow analysis](#what-was-tried), the largest and fastest-changing part. A
   compiler without it can already build itself, while the Odin `lokec` keeps
   checking its source.
4. **Prove the risky shapes in a thin slice** through every phase before any phase
   is ported in full.
5. **Keep one compiler in charge.** The Odin `lokec` is what ships, and where
   fixes land first, until the [switch](#8-switch). New language features
   [wait](#while-there-are-two-compilers) from milestone 3.

## Status

| # | Milestone | Replaces | Status |
| --- | --- | ---: | --- |
| 0 | [Groundwork](#0-groundwork) | | Built, and its check passes on Windows and Linux; to pass in CI on both |
| 1 | [Thin slice](#1-thin-slice) | | [Built](#built-so-far) and [measured](#what-the-slice-measured), and its check passes on Windows and Linux; to pass in CI on both |
| 2 | [Source and syntax](#2-source-and-syntax) | 9,800 | [Built](#what-was-ported), and its check passes on Windows; to pass in CI on both |
| 3 | [Checking, generics, and evaluation](#3-checking-generics-and-evaluation) | 39,600 | [Steps 1 and 2](#steps-1-and-2), and [3 and 4](#steps-3-and-4), of 6 built, compared on Windows |
| 4 | [Ownership](#4-ownership) | 5,300 | Not started |
| 5 | [Emission and the first self-build](#5-emission-and-the-first-self-build) | 13,900 | [The toolchain driver](#the-toolchain-driver) built; the emitter not started |
| 6 | [Borrow analysis](#6-borrow-analysis) | 27,500 | Not started |
| 7 | [Sessions, tools, and the language server](#7-sessions-tools-and-the-language-server) | 11,500 | Not started |
| 8 | [Switch](#8-switch) | | Not started |
| 9 | [Retire the Odin compiler](#9-retire-the-odin-compiler) | | Not started |

The third column is the Odin code a milestone replaces, in lines, from the
[parts below](#where-it-starts) and the language server. Milestone 3 also takes
the per-body part of milestone 4's, and package loading from milestone 7's.

## Where it starts

The compiler is 208 files in one Odin package, about 104,000 lines without
blanks and comments:

| Part | Lines | Part | Lines |
| --- | ---: | --- | ---: |
| Borrow and region analysis, effects | 27,500 | Syntax and formatting | 9,800 |
| Checker | 20,200 | Driver, packages, queries, documentation | 7,600 |
| LLVM emission and toolchain | 13,900 | Lifecycle, hooks, control flow | 5,300 |
| Generics, interfaces, overloads | 10,300 | Evaluation and constants | 5,900 |
| | | Types, symbols, layout | 3,200 |

Beside it stand 311 unit tests that call its internals, the language server
(3,900 lines, importing the compiler as a package), and the integration suites.
`LOKEC` and `LOKE_LSP` select the binaries, though [some tests](#7-sessions-tools-and-the-language-server)
also read the Odin sources. The C runtime, Clang, and the libraries are outside
the rewrite.

### What is worth improving

- **Everything depends on everything.** By the names they call, 186 of the 208
  files form one cycle, down to the parser, which asks the checker's tables what
  a name is. Nothing can be read, tested, or rechecked alone.
- **One record holds all state.** `Compiler` has 163 fields, 63 of them maps,
  and about 1,070 procedures take it. Which phase may write which field is
  kept by comments, by text searches in `test-all.ps1`, and by run-time
  comparisons such as `assert_program_unchanged`.
- **The syntax tree is also the result.** Every expression has 17 fields that
  the checker fills in. So a generic instance, a default argument,
  and a static loop step each clone the syntax and clear it, a probe has to
  annotate clones, and evaluation, control flow, provenance, and emission each
  interpret the same fields (`view_from`, `widened_from`, `copied_as`) again.
- **Undoing is done by hand.** A probe must discard its own work while
  preserving nested commits. An incremental checkpoint copies the whole semantic arena,
  because pointers lead everywhere in it: 0.9 GiB for a program of 130,000 lines.

The procedures themselves are in good shape: 47 of 5,541 are longer than 100
lines. The work is in the data and the boundaries, not in tidying bodies.

### What was tried

Small programs, and a copy of the compiler with one call removed, tested what the
plan rests on.

| Question | Result |
| --- | --- |
| Does the borrow checker accept a recursive checker over nodes named by index, with read-only syntax and mutable type, fact, and diagnostic tables? | Yes, once no node held a view. |
| Can a probe be undone by truncating its tables, and can tasks of a `parallel` block read one program across a package boundary? | Yes for a probe without nested commits, and yes for the tasks. |
| What does it cost to check such code? | 1.4 s for 40,900 generated lines, growing linearly. |
| Why does `examples/parser`, 2,300 lines, take 0.6 s to check? | Its tree holds a borrowed `string_view` in most nodes. With byte offsets in their place, its tree and parser (1,500 lines) check in 0.15 s instead of 0.47. |
| Does emission need the borrow analysis? | No. With it skipped, 273 of 277 programs (`bench/`, the examples, a quarter of `tests/run/`) give identical IR. The other four differed only in the numbers inside LLVM type names, which were the compiler's `Type_Id`s. |

So **nodes hold ids and spans, never views or pointers**. The generated program is
regular, at 34 µs a line, and real code will cost more. The parser example's
tree and parser are the one hand-written case: with their views gone they cost
[40 µs a line](#0-groundwork), and with them 228. The one
large program measured, a game of 130,000 lines, takes 6.9 s to its IR, emission
included (the repository's `bench/baselines/README.md`, "Passes over the bodies
on several threads"). An executable of the generated program took 5.7 s at
`-opt=none` and 17 s at `-opt=speed`, 1.8 s of each before Clang.

Two shapes were not tried here: the borrow solver's own records, which are
[ported rather than redesigned](#what-is-not-redesigned), and a
[pass over the bodies](compiler-architecture.md#passes-over-the-bodies) in which
each task of a `parallel` block fills caches of its own. The
[thin slice](#built-so-far) has both, and the borrow checker accepts them.

## The new structure

### Packages

The new compiler lives in `compiler/`, beside `src/`. A Loke package graph
[has no cycles](design.md#import-cycles), so the layers below are enforced by the
compiler:

| Package | Holds | Imports |
| --- | --- | --- |
| `number` | Exact integers and floats | |
| `source` | Sources, spans, diagnostics, corrections | |
| `syntax` | Tokens, lexer, tree, parser, dump, formatter, doc comments | `source` |
| `program` | Names, types, symbols, packages, [checked bodies](#checked-bodies), layout, ABI | `number`, `syntax` |
| `evaluate` | Compile-time execution of checked bodies | `program` |
| `ownership` | Control flow, initialization, moves, cleanup | `program` |
| `check` | Declarations, expressions, overloads, generics, interfaces, hooks, provider factories, entry and export validation, finalization | `evaluate`, `ownership` |
| `borrow` | Normalized provenance input, solver, summaries, effects, reports | `ownership` |
| `llvm` | The checked program to IR text | `program` |
| `build` | Clang, NASM, linking, the runtime cache, test runs | `source` |
| `session` | Package discovery, provider and `when` selection, phase order, snapshots, queries, `-doc`, `-api` | all but `build` |
| `lokec`, `lsp` | The two programs | `session`, `build` |

The last column gives the layering: a package may also import whatever those
import.

Three cycles have to be cut, and each has one way to do it:

- **Checking and evaluation.** The evaluator asks `check` for a body through an
  interface of two methods, the other of which lends the program: checking a body may add to
  that, so the evaluator holds none of it across a call. On first demand, `check` types the body, runs
  [ownership checking](compiler-architecture.md#ownership-lifecycle-and-provenance)
  and records success or failure, just as for a body reached in source order.
  Evaluation can run only a successful body. Later requests reuse the result.
- **Checking and ownership.** Whether a type is managed, its hooks, and whether it
  holds a borrow are facts about types, so they live in `program` and `check`
  settles them. Only flow analysis is in `ownership`.
- **Parsing and names.** The predeclared names the parser asks for are a fixed
  list of words, which belongs in `syntax`.

`check` stays large, about 30,000 lines. Expressions, overloads, and generics
really are mutually recursive, and splitting them would only move the cycle into
callbacks. The architecture audit of 2026-09-28 [advised against splitting the
compiler into packages](comments.md#compiler-architecture-audit-2026-09-28). In
Loke the balance differs: a package is the unit of visibility, of testing, and
of [incremental checking](compiler-architecture.md#incremental-checking), so one
package of 100,000 lines would be checked whole after every edit.

### Ids and tables

- Each kind of thing has a `distinct u32` id, `Expr_Id`, `Type_Id`, `Symbol_Id`,
  and lies in a table owned by one record. Zero names nothing.
- A package checkpoint saves the lengths of append-only tables and the position
  in a journal of changes to older entries and indexes. Restore it by undoing
  those changes and truncating the tables. The [slice](#what-the-slice-measured) has no
  journal yet, but shows that it would be short.
- A **trial** checks something whose ids and reports are then dropped, as the signature that
  a generic procedure would have for a call. It only appends, so truncating the tables undoes
  it, and an index loses the keys of the entries that go. It needs no journal.
- A trial never commits. Where it needs a file-scope declaration settled, or a body checked
  for a call at compile time, it notes that as a demand and goes on as if refused. When the
  outermost trial has been undone, the demands are met as ordinary checking, and the trial is
  made again. So no committed entry can refer to an id of a trial, and what a demand reports
  is never held back. Every new round has settled a declaration or a body more than the last,
  so they end. The Odin compiler commits [from inside a
  probe](compiler-architecture.md#checking-and-overload-resolution) instead, and has to hold
  the diagnostics apart and prove that nothing committed names what is dropped.
- `Program` is what later phases read, as `^Program`. What only one phase needs is
  a private field of that phase's own record. The borrow checker then keeps what
  `test-all.ps1` searches for and `assert_program_unchanged` compares today.
- A map is never walked where order can reach the output, since its [order is
  unspecified](design.md#maps). A table with a map beside it as its index gives the order.
- Text is a name id or a span. Diagnostics own their strings.

### Checked bodies

Parsing produces syntax that nothing writes to afterwards. Checking a body
produces a **checked body**: a tree of its own in which

- every node has one type, and every conversion, copy, move, borrow, dereference,
  and omitted argument is a node rather than an annotation;
- calls name the selected procedure, with their arguments in parameter order and
  the order of evaluation recorded;
- each node keeps the span and id of the syntax it came from, for diagnostics,
  debug information, and queries;
- a list, as a call's arguments, is a range of a table of the body, and no array in the
  node, which would be [larger and slower](#what-the-slice-measured).

A generic instance or an unrolled loop step checks the one syntax tree with other
bindings and gets a body of its own, so syntax cloning, about 800 lines and a
test that classifies every field, goes away. Compiler-made code, such as a
capture's record, a task's `run`, and a generated `clone`, is built as checked
nodes instead of as syntax to be checked.

This is not the durable MIR that [Deliberate
boundaries](compiler-architecture.md#deliberate-boundaries) puts off: it is a
tree, and control-flow graphs stay disposable. It does have the concrete
consumers asked for there: evaluation, ownership, borrow input, and emission.

### What is not redesigned

- **The borrow solver.** Its input comes from checked bodies, which should shorten
  [normalization](compiler-architecture.md#normalized-provenance-input). Its
  events, facts, and solving order are ported as they are. The open
  [generalizations](open-questions.md#provenance-architecture) come after the switch,
  with the matrices as their check.
- **Textual IR, Clang, and the C runtime.**
- **Any language rule.** A rule the port shows to be wrong is changed in
  `design.md` and the Odin compiler first.

## How a phase is shown to be right

The comparison driver covers all of `tests/`, `base/`, `core/`, the examples,
tutorials, and `bench/`, plus malformed programs from the [mutation
fuzzer](../tests/checker_fuzz_test.odin). Generate each mutation once. Run the
two compilers with the same flags and relative paths in separate clean copies
of the input tree. Give each run private output paths, including the files
[`-fmt` and `-api`](compiler-guide.md#common-options) rewrite. Compare exit
status, both output streams, and the names and contents of the resulting files.

| Phase | Compared, byte for byte |
| --- | --- |
| Lexer, parser | `-dump-tokens`, `-dump-ast`, `-parse-only` diagnostics, `-fmt` |
| Checker, generics, evaluation | Diagnostics through per-body ownership checking, before whole-program analysis, and a new checked dump |
| Ownership | The dump's moves, drops, and cleanup on every exit, and the checker comparison again |
| Emission | `-emit-ll` for programs Odin accepts, on each [host target](compiler-guide.md#targets): the whole corpus at the defaults and with each `-opt`, `-panic`, `-cpu`, and `-g` setting changed alone, and a sample with them combined |
| Borrow analysis | All diagnostics and exit statuses, including rejection of borrow errors with no IR written |
| Tools | Complete `-api` files, including [inferred lines](compiler-guide.md#inferred-lines) |
| Everything | The integration suites with `LOKEC` and `LOKE_LSP` naming the new binaries |

The settings are not all combined over the whole corpus, which would be sixty
runs of each program. `-opt` reaches the IR only through
`LOKE_OPTIMIZATION_MODE` and two flags of the debug information, so most of
those runs would compare the same text.

The **checked dump** starts with each package's active declarations in source
order: a type's size, alignment, and field offsets, a constant's value, and a
procedure's signature as resolved. A generic declaration's instances follow it,
ordered by their names. This part is what compares packages, declarations,
types, and layout before any body is ported.

The dump then identifies a body by its declaration, generic arguments,
and enclosing static loop steps, in that order. Record each instance and step
before [queries](compiler-architecture.md#snapshots-and-queries) merge uses at
the same span. Within a body, print spans in source order with the type name,
constant, selected definition, conversions, moves, and where each local that owns something is
dropped. From milestone 4, list each exit's cleanups in execution order, including unwinding.
Use source locations and language names throughout so table ids stay private.

**While a phase is partly ported**, stopping at the first thing the new
compiler lacks, as the [thin slice](#1-thin-slice) does, would leave most of the
corpus uncompared: nearly every program reaches generic code in `base:runtime`.
From milestone 3 it marks that declaration or body, and whatever depends on it,
as not ported in the dump, and goes on. The driver compares the entries without
a mark, leaves the diagnostics of a program that has one uncompared, and counts
the marks over the corpus. CI records the count, which may only fall. A
milestone has shipped when it is zero.

A difference is a bug in one of the two. When it is in the Odin compiler, fix it
there with a regression test, so that the two agree again. Where the new
structure cannot give the same order cheaply, record the exception here. A
growing list of them is a sign of a wrong structure.

The 311 unit tests are not translated one by one. Where one checks behavior that a
dump or a corpus case can show, it becomes a case that tests both compilers.
What remains, such as solver tables and exact arithmetic, becomes `@(test)`
procedures of the new packages.

## While there are two compilers

In December 2026, 364 commits touched `src/`. A third of the file changes were to
the borrow and flow analysis, more than to any other part. This, not the size of
the code, is the main cost of the plan, so:

- **Track the Odin inputs of each ported phase.** A checked-in manifest maps
  every Odin source to the phases that use it. As each milestone ships, record
  a digest of each file its phase uses. CI recomputes the digests from the
  checkout and fails on an unassigned source or a stale digest, naming the file
  and the ported phases it belongs to. Most files are shared, so a change to
  the unported analysis will often trip it; the names say where to look.
- **A change to a ported phase lands in both compilers in one commit.** Update
  the file's digest in that commit. Its corpus case tests both.
- **Hold language features from milestone 3 until the switch.** Fixes continue,
  soundness first. Library work and the unported analysis are not affected.
  The hold spans the porting of some 98,000 of the 108,000 lines in the
  [status table](#status), so its length is the plan's largest unknown.
  The thin slice was written to estimate it: [two to three weeks](#the-length-of-the-hold).
- **No mixed compiler.** Linking Loke phases into the Odin compiler would need
  both trees across a C ABI and a translation that is thrown away.

## Milestones

Each milestone ends with its check in CI on Windows and Linux.

### 0. Groundwork

In the Odin compiler and `core:`, useful whether or not the rest follows:

1. **The comparison driver and checked dump.** [tests/compare](../tests/compare/compare.loke)
   is the driver ([Comparing two compilers](compiler-architecture.md#comparing-two-compilers)),
   and [`-dump-checked`](compiler-guide.md#inspecting-a-compilation) the dump, which
   stops after per-body checking. The driver runs cases in parallel and reports
   the first difference of each kind.
2. **LLVM type names.** Their numbers count the types from the first the module
   uses, and since [milestone 5's change](#5-emission-and-the-first-self-build) those of constants do so too. No text the compiler writes shows an id of its own, which
   `no_output_shows_the_compilers_ids` checks with every id shifted.
3. **Reproducible linking.** The Windows linker is passed `/Brepro`
   ([Reproducible builds](compiler-guide.md#reproducible-builds)). Two outputs do
   not take part in the bootstrap and still differ: an object file, which keeps
   its time, and a `-g` build in another directory.
4. **What the library lacked.** Integers of any size are the compiler's
   [`number`](../compiler/number/integer.loke) package.
   [`fs.canonicalize`](standard-library.md#filesystem-operations) gives a
   directory's identity; the port needs its `.Keep`, as [a junction is a directory of
   its own](comments.md#relative-imports-through-a-junction).
   [`Command.kills_tree`](standard-library.md#coreprocess) ends a child with all
   it started, and [`thread.stack_remaining`](standard-library.md#corethread) is
   what the evaluator and the nesting limit follow.
5. **What checked slowly.** Below.
6. **The phase manifest.** [`src/phases.txt`](../src/phases.txt) assigns every
   source of the compiler and the language server, and `check-phases.ps1`, which
   the quick gate runs, compares the digests of the ported phases' files. A
   milestone that ships adds its phase to the `ported` line and runs
   `check-phases.ps1 -Update`.

Checking the parser example's tree and parser, 1,540 lines, takes this many
microseconds a line beyond a program that uses only the lexer package and the
libraries they import (the fastest of three checks in one process, by
[the profiling probe](../bench/provenance_profile/main.odin)):

| | At `84f67bd2` | Now |
| --- | ---: | ---: |
| As written, with a view in most nodes | 253 | 228 |
| With byte offsets in their place | 47 | 40 |

So views in the tree cost nearly six times what the rest does, almost all of it in the
borrow analysis: what each local, argument, and result may point at is followed
through every node that may hold a view. The 85 µs once counted here for the tree without them
took in the time of the 554-line lexer, of the libraries, and of starting the
compiler, and not their lines.

Three things were slow in both and are not now. A type's lifecycle was settled by
walking every type it reaches, though nothing was still being defined. The regions
of a type too wide to be followed one by one were listed before they were dropped. And the
carriers in a type were found again at each question. What is left has no
single cause: half is the borrow analysis, spread over its steps.

[bench/tables.loke](../bench/tables.loke), 600 lines in the shape of the
prototypes, has a parser that fills tables, a recursive checker that reads them
through a `^`, and types, facts, and diagnostics in tables of its own. It costs
25 µs a line. Both are within the [limit set for milestone 1](#risks-and-when-to-stop).

Some orders of the Odin compiler do still reach the IR, and a second compiler has
to take them over: that of the witnesses, the compiler-made procedures, the
instances in a package, the procedures hoisted out of a body, the `static` locals, and the
values of `typeid`s.

**Check:** the driver finds no difference between two Odin runs and catches a
deliberate change to one run's output. Build hello twice in separate clean
directories at least a second apart at each of the two optimization levels.
The IR and executable must match byte for byte within each pair on each host.
It passes on Windows, and on Linux under WSL (Ubuntu 24.04, Clang 22).

### 1. Thin slice

All packages, with a program that uses a generic record, a map, a `string`, a
`defer`, a compile-time constant, an overload, and `fmt.println` going from source
to an executable. Enough of `base:runtime` has to work, which makes this more than
hello world. Code outside the slice stops with "not ported".

This is where the design is allowed to change. Write down what the packages export
and how a snapshot is taken, and measure. Measure the rate of the work as well,
in lines ported and compared, and write the expected length of the
[hold on language features](#while-there-are-two-compilers) into this file
before milestone 3 starts.

Exercise [rollback](#ids-and-tables) with speculative writes before and after what
is to stay. Try both [settling a declaration](../tests/err/declaration_settled_in_probe.loke)
and checking a body for a compile-time call. After rollback, use each result
again. Its ids and dependencies must still resolve, its diagnostics must
appear exactly once, and neither speculative write may survive.

Take the rejected path through every phase too, with one program for each: a
syntax error, a type error, a use after a move, and a write to a local while a
borrow of it is live. The last goes through the borrow solver with its records
as they are in Odin. They are the code Loke's own borrow checker is likeliest
to refuse, and milestone 6 is too late to learn it.

Run that analysis as a pass over several bodies in a `parallel` block. Each
task fills caches of its own, and the caller takes up findings and diagnostics
in the bodies' order.

#### Built so far

The way from a file to its syntax tree, in `source` and `syntax`, with `-parse-only`,
`-dump-ast`, and `-dump-tokens`, from there to the checked dump of the slice, in
`program`, `evaluate`, `ownership`, and `check`, with `-dump-checked`, and from there, past
`borrow`, to its LLVM IR, in `llvm`, with `-emit-ll`, and its executable, in `build`. `session`
loads and orders, and `lokec` takes the options.

- [The tree](../compiler/syntax/tree.loke) is tables of nodes that name each other by id and
  text by span. A list is a range of a table for its kind of entry.
- [The parser](../compiler/syntax/parser.loke) reads the whole grammar and not only the
  slice's, since the slice loads `base:runtime` and `core:fmt`. It
  accepts a tree of exactly the depth that the Odin parser does, by the greatest depth of
  350 shapes of type, expression, and statement.
- What the compiler lacks it reports as not ported and exits 3, which no `lokec` does but in a panic.
  The [driver](compiler-architecture.md#comparing-two-compilers) counts such runs apart, and
  `the_compiler_in_loke_agrees` compares the rest.
- [The program](../compiler/program/program.loke) is tables of types, symbols, and values, and
  a [body](../compiler/program/body.loke) is a tree of nodes in tables of its own, with every
  conversion, copy, borrow, and omitted argument a node.
- [Loading](../compiler/session/packages.loke) reads every package that the program reaches, but
  `check` settles in the others only what the program's own package uses of them. The dump
  marks each of the others as [not ported](#how-a-phase-is-shown-to-be-right) and lists it by
  name.
- Beside the [accepted slice](../tests/run/thin_slice.loke), the checker gives the diagnostics
  of the [rejected one](../tests/err/thin_slice_refusals.loke): a constant or value of another
  type, a constant that does not fit, an overflow, a division by zero, a missing `return`,
  and a destination in [what an earlier one
  replaces](../tests/err/thin_slice_replaced_destination.loke). [Of types](../tests/err/thin_slice_types.loke),
  it refuses a variadic parameter before another, a field left out whose type has no zero, and a
  `dyn` of what is no interface. Any other error is not ported.
- [The evaluator](../compiler/evaluate/machine.loke) walks the checked body itself, where every copy
  and move is a node already. A place is a slot and the way from it, and no pointer, so nothing that
  grows can move it. It counts the steps that `lokec` does, one by one, and so [stops a run at the
  same place](../tests/err/thin_slice_evaluation_limits.loke). `lokec` also stops one that holds 64 MiB
  of its own records or runs out of stack, which no other compiler could do alike. A run that may
  come near the first is not ported. One that fits this stack and not `lokec`'s is accepted, which
  the corpus has none of. Nor is one ported that reads a zero the evaluator has no value for, as a
  `rune`'s, or that replaces what a place still in use is in, as `m[1] += clear(inout m)` may. No
  legal program does that, but the borrow checker says so only after the bodies ran.
- [Ownership](../compiler/ownership/liveness.loke) is found once for each body, before anything runs or
  asks about it: what is used without a value, which copies are a last use and so moves, and where each
  local is dropped. It has a [rejected program](../tests/err/thin_slice_use_after_move.loke) and an
  [accepted one](../tests/run/thin_slice_ownership.loke). `check` holds back its warnings of copies
  until then.
- A constant or variable whose value alone has an error keeps its type, and what uses it is checked
  as if it had the value.
- [Trials](../compiler/check/trials.loke) are used for calls of [generic
  procedures](../compiler/check/generics.loke) whose `$` names are each the whole type of a
  parameter. An [accepted program](../tests/run/thin_slice_rollback.loke) and a [rejected
  one](../tests/err/thin_slice_rollback.loke) reach constants, and the body that one needs, first
  from a trial. In those the body is checked for a constant that a trial asked for. No
  construct of the slice makes a call at compile time in a trial itself, so [the tests of
  `check`](../compiler/check/trials_test.loke) do: for each case they write to every table
  before and after, and compare what is left with a program that made no trial.
- The body of an instance is checked where it is first asked for, not from a queue, since how
  deep instances are in each other decides which program is refused. `lokec` counts them along
  the way it first comes by each, up to 64. Past that they are not ported.

- [The IR](../compiler/llvm/module.loke) is written as text, a function at a time, from the first
  that the entry names on. What nothing reaches is cut out of the finished text, and types
  and constants get their numbers, and what follows the procedures its order, as the text first names them. It is that of `lokec` byte for byte, so it
  is compared as it stands. How each type lies in memory is
  [settled for all of them](../compiler/llvm/shapes.loke) before the first function.
- A function that owes a drop or a `defer` [records what it
  owes](../compiler/llvm/frame.loke) for a panic, and leaves by [shared code](../compiler/llvm/cleanup.loke)
  where it has many exits. A [program](../tests/run/thin_slice_emission.loke) has these and the
  integers, maps, and moves that the others of the slice do not.
- [The build](../compiler/build/build.loke) finds Clang and the MSVC toolset as `lokec` does, writes
  the module, and links it. The [runtime's objects](../compiler/build/runtime.loke) are compiled once and
  named by the digest of what they were built from, so the two compilers share a set where they
  are installed side by side. The executables are equal as well. It takes `-o`, `-keep-temps`, and
  `-runtime=`, and has no NASM, foreign inputs, optimization levels, or test runs yet.
- [The borrow pass](../compiler/borrow/borrow.loke) judges every body that has no error of its own,
  also where others have one. It makes a [graph](../compiler/borrow/graph.loke) of the body, with the
  Odin compiler's roots, loans, slots, and events, [solves](../compiler/borrow/solver.loke) it, and
  drops it with all but its [reports](../compiler/borrow/report.loke). What a call does to borrows is
  a [summary](../compiler/borrow/summaries.loke) of the callee's body, settled for all bodies first,
  on one thread. The bodies are then taken by up to eight tasks of a `parallel` block, each with
  caches of its own, and what they report is put in the bodies' order.
  It has a [rejected program](../tests/err/thin_slice_borrows.loke), an [accepted
  one](../tests/run/thin_slice_borrows.loke), and a [test](../compiler/session/packages_test.loke) that
  one, two, three, and eight threads report the same.
- The pass knows views of text, what holds them, and `inout` arguments. It takes the libraries' bodies
  to be right, as `lokec` has checked them. The rest is not ported: a call that leaves a borrow
  in what it writes, a borrow of one variable at file scope that another keeps, a second use of a
  `dyn mut`, a report on borrows that `lokec` too only tells apart in part, and one in the body of
  an instance. [Allocator
  regions](design.md#allocator-regions-and-region-provenance) are not either, so
  a [body that may store its caller's memory](../compiler/borrow/regions.loke) in what outlives
  that has no answer.

Of the 2,727 programs and packages in the repository, the compiler has an answer for 43, and
each is Odin's. Of the 2,677 that are programs, 37 are answered with IR or an error. That few say little of the checker, so it was also compared on some 30,000 small
changes to the slice's own programs, of which it answers about 8,000. They found an order, a
suppressed error, and a hang that the corpus did not. Some 2,900 changes to the programs with
trials, 800 of them answered, found that a constant with an error had lost its type, which decides
what else is reported about it. Such changes rarely make a program of another shape: a review
found an overload chosen wrongly, instances without end, and three errors missed. So 3,100 random
programs of generic procedures, groups, and defaults were compared as well, 670 of them answered.

Moves, drops, and evaluation were compared on some 4,000 random programs of maps, records, text, loops,
`defer`, and `move`, whose procedures run at compile time. Nothing differs any more, and
about a sixth of those answered are refused. The steps of 800 runs were compared as well, and one
kind, a new key in a map, had been counted short.

A review then found what those programs had no shape for: an operand that replaces the map its
destination is in, an assignment whose destinations lie in each other, and a zero `rune`. The first
ended the new compiler with a panic, which exits 3 as well, so the driver took it for not ported. It
asks for the message now. The storage that a run is taken to need was a guess, and too low. It is now
measured against what `lokec` holds, over 50 loops of one kind of statement each and 1,000 random runs.

The IR was compared on 4,000 random programs of the same kinds. Of 3,234 it is identical, 111 are not
ported, and of the rest all but about 50 are refused with the same errors. Those 50 had errors that
only the borrow solver finds, which was not there yet. The one change this asked of the Odin
compiler was to write no blank line for a package without variables, since the new compiler does
not know of those that nothing uses.

A review then found what those programs had no shape for: variables used before they are declared,
the outcome of a copy that is larger than what is copied, a float in a record, and `fmt.stdout()`
in a variable. The last was a rule taken from the wrong place: whether a type has a zero is a
question for the checker alone, since the emitter clears storage of every type.

A second review found a local that only a deferred statement declares, of which the frame told what a
panic runs, though that declares its own. The IR was not Odin's, but the program did the same. 4,000 random
programs whose deferred statements have locals, branches, and loops were compared after that. Of the
3,983 answered all are identical, 157 of them refusals. It also found that both compilers wrote over a source
named `src.ll` with `-o src.exe`, and removed it.

The Odin compiler had five mistakes, which are fixed there. The key of a type with a long name depended
on where in another key it stood. A record literal after a move was taken for something that may
panic. Of several `return`s that hand over one local, only the last was called one. A `switch`
on a part of a call's result that takes a payload apart, which `ownership` is the first code to have,
gave IR that Clang refuses. And an operator on a constant that has an error gave a second one.

Borrows were compared on some 16,000 random programs of one to four procedures, with views in
records and maps, `inout` and `move` parameters, loops, `defer`, and variables at file scope. At first
one in ten differed, and of the last 4,800 none does. 875 of those are not ported, and three quarters of
the rest are refused. They showed that `lokec` judges the bodies
beside one with an error, that a call's conflict with its own arguments stays when its result only
reads, and that what `false && x` never evaluates counts as used. One mistake was in `ownership`: the
note on a local that a `return` takes, where `move` is written.

A review then found what those programs had no shape for: records that lead back to themselves, maps
of wide values, and a view of one variable at file scope that another keeps. What the pass knew of a map
depended on which type it met first, so that threads disagreed. Whether a record borrows was
settled before the records it leads to were. `lokec` had the first mistake too, and accepted a call that
reads what it was lent to write, if its result was kept. Some 6,800 random programs with
these shapes were compared after that. At first six differed, by a third mistake of `lokec`: it took a
temporary stored at file scope to last until the block ends. Of the last 2,700 none does, and
some 1,200 of those are not ported.

The borrow checker refused one natural shape in the 1,800 lines of the parser: a method that reads
`self`, given what one that changes `self` returns, as in `self.span_of(self.advance())`. The
receiver is borrowed before the argument runs. A method that does both, `take`, reads better
than a local for each, so this is no reason to stop, but a checker will write the shape often.
It does: `check` needed a local about 20 times in 1,500 lines where one method that changes
`self` takes what another returns. The local usually has a name worth giving. No code
needed `core:unsafe`.

The solver was the code it was likeliest to refuse, and it refused little there. Its records name each
other by index, as the Odin ones do, and a graph borrows only the program and the summaries. The builder needs
the same local as `check`, and as often. The pass lends each task its caches by `chunks_mut(1)`, as the
[specification's example](design.md#allocators-and-tasks) does, and the counter of the bodies
is an atomic.

One shape made `check` slow to check, at 60 µs a line for all of it: a method in the middle of
its recursion that put a table held by a record of its own back into the checker. The borrow
analysis follows what the table may hold through every procedure that is recursive with it. A
trial holds only lengths and flags now. So what the checker saves and restores should be plain
numbers, or a table moved by one `exchange`.

Another made `evaluate` slow, at 970 µs a line: a value that holds the values in it in three lists, a
record's fields and a map's keys and values. The analysis follows where each list may have been
allocated, through each value in it, so the paths triple with each level. With one list for all three,
as the Odin compiler has, it costs 114 µs. So a type that contains itself should do so in one place.
The rest is a recursion of eight procedures through all of the evaluator's state, each analysed six
times. No one field or call of it stands out. So `evaluate` is to be measured again as
[milestone 3](#3-checking-generics-and-evaluation) makes it grow.

A third made `llvm` slow, at 114 µs a line, and all of `compiler/` 67: a pointer in a record that is
moved. The function being written held a `^Body`, and one that is begun inside another takes its
place in the emitter until it is finished. Each move then carried what the pointer may lead to
into all that the emitter holds, and every call cost four times what it does elsewhere. With the
body's index in its place `llvm` costs 49 µs. So the rule for [nodes](#what-was-tried) holds
for any record that is moved, exchanged, or kept in a list: ids, and no pointer.

#### What the slice measured

On 2027-01-01, on Windows with six cores and both compilers optimized, the fastest of several runs
taken in turn. Lines are those that are not blank.

**What the packages export.** Each phase is one or two procedures over tables that the next one reads:

| Package | Gives |
| --- | --- |
| `source` | `Sources`, `Span`, `Diagnostics`, `Target` |
| `syntax` | `lex`, `parse` to a `Tree`, `dump` |
| `program` | `Program` and `Body` with their ids, `mark` and `restore`, `dump` |
| `evaluate` | `value_of`, given `Bodies`, the interface that asks for a checked body |
| `ownership` | `settle` for one body |
| `check` | `check_package` |
| `borrow` | `check_borrows` |
| `llvm` | `emit` to text |
| `build` | `write_module`, `executable` |
| `session` | `Session`, with `check`, `emit`, and `report` |

The two widest are `syntax` and `program`, whose tables are all public, as every later phase reads them.

**Checking the compiler's own source** takes 49 µs a line beyond its imports, where the limit is 60:

| Package | µs a line | Package | µs a line |
| --- | ---: | --- | ---: |
| `source` | 30 | `check` | 62 |
| `syntax` | 34 | `borrow` | 34 |
| `program` | 33 | `llvm` | 55 |
| `evaluate` | 117 | `build` | 41 |
| `ownership` | 26 | `session` | 37 |

With each package as large as the [part of the Odin compiler](#where-it-starts) that it replaces, and at the
same cost a line, the whole would take 50 µs a line. `check` is over the limit by itself and is to be
fifteen times as long, and nothing here shows that its cost a line stays the same. So measure it after each part of
[milestone 3](#3-checking-generics-and-evaluation).

**Speed.** Odin checks every body of the libraries, which the slice does not, so whole runs of a small
program cannot be compared. Instead, six of the slice's programs were put into one package 2 and 20 times over, each copy
with names of its own. What the added 7,380 lines cost is the same work in both. The IR is the same too.

| | Odin | Loke | Ratio | Limit |
| --- | ---: | ---: | ---: | ---: |
| Checked dump, a line more | 14.2 µs | 15.3 µs | 1.08 | 1.5 |
| IR, a line more | 29.6 µs | 26.0 µs | 0.88 | 1.5 |
| IR of 32,800 lines | 1,230 ms | 1,016 ms | 0.83 | 1.5 |
| Memory for that, at most | 411 MiB | 224 MiB | 0.55 | |
| Parsing 117,000 lines, the day before | 158 ms | 136 ms | 0.86 | 1.5 |

The Odin compiler still does some work in these lines that the new one lacks, such as interning names while it
parses, looking for hints, and following allocator regions. So the ratios will rise. More than half of
the new compiler's time is emission.

**The borrow pass on several threads** takes 92 ms on one for 6,089 bodies, 54 on two, 34 on four, and 30 on
six. The summaries, which are settled on one thread first, keep it from more.

**A snapshot** for a [trial](#ids-and-tables) is the lengths of 19 tables, which are read in 0.2 µs at most. The
largest program made 1,360 trials, which dropped 5,123 entries. A package checkpoint would need a journal as well.
Checking that package changed six entries that were there before it, each the meaning of a library's symbol that
was settled on demand, in 64 bytes. Copying the whole program instead takes 12 ms for 32,800 lines, 3% of the time to check it.

**Lists in checked bodies.** The nodes of 6,089 bodies were built with their 16,970 lists, of which 88% have one to
three entries, in three ways:

| A list is | Node | Building | Reading | Dropping |
| --- | ---: | ---: | ---: | ---: |
| A range of the body's table | 40 bytes | 2.7 ms | 0.32 ms | 0.3 ms |
| An array of its own | 64 bytes | 5.1 ms | 0.43 ms | 1.7 ms |
| Up to four entries in the node, or a range | 52 bytes | 3.0 ms | 0.36 ms | 0.6 ms |

So they stay ranges. None of it is 2% of the time to check those bodies, but a node with an array could not be
copied freely either, and undoing a trial would have to drop each.

#### The length of the hold

The slice was written and compared in one day, from 09:54 to 00:49, by one agent session with a review of each
step: 13,500 lines without blanks and comments, 900 an hour. A quarter of the time went to fixing what the reviews found.

The [hold](#while-there-are-two-compilers) spans 97,800 lines of Odin. Exact integers, the one part that is ported
whole, took 0.8 lines of Loke for each of Odin. The lexer, tree, parser, and dump, which
lacked recovery and corrections then, took 0.4. That makes 39,000 to 78,000 lines, of which 10,000 are in the slice, and so two to five days like that one.

It will take longer. The slice chose what it covers and could answer "not ported" to the rest, and did for all but 43 of
2,727 programs. From milestone 3 the whole corpus has to agree, and the last differences cost more than the first lines. Allowing three
times as long, which is a judgment and no measurement, the hold is **two to three weeks** of such days.
Measure the rate again after the first two parts of milestone 3, the first that are compared over the whole corpus, and
before the hold begins to matter to anyone. In December 2026, `src/` changed in 364 commits, so a hold of months would be a
reason to [stop](#risks-and-when-to-stop), and one of weeks is not.

#### The reasons to stop

None [holds](#risks-and-when-to-stop):

- **The borrow checker** asked for a local where one method that changes `self` takes what another returns, and for ids in place of
  pointers in what is moved. No code needs `core:unsafe`, the solver's included.
- **Checking** and **speed** are within their limits, as above.
- **Identical IR** forced one piece of code whose only purpose was a number. `lokec` numbered the values and texts of a module
  also in functions that nothing reaches, which it then cut out, so the new emitter had to count those. The Odin emitter was
  [changed instead](#5-emission-and-the-first-self-build), and that code is gone.
- **The language** did not move while the slice was written, which says nothing of a longer port.

So nothing measured here speaks against going on with [milestone 2](#2-source-and-syntax), which needs no hold.

**Check:** both rollback cases pass, the slice's IR is identical, each rejected
program gives the Odin compiler's diagnostics and exit status, the pass gives
the same on one thread and on several, and none of these
[reasons to stop](#risks-and-when-to-stop) holds.

### 2. Source and syntax

Port the lexer and parser with spans, comments, recovery, and corrections.
`examples/lexer` and `examples/parser` are the start; recovery and spans are what
they lack. Include `-fmt` and doc comments, and leave `-migrate` out: it is
[to be deleted](future-plans.md#retiring-the-earlier-spellings).

**Check:** the syntax row of the table, with no run of `syntax` or `format` left
unported in the corpus or in the [mutants](../tests/compare_test.odin), and parsing
`core/` no slower than now. Neither dump holds comments and the command line prints no
[corrections](compiler-architecture.md#corrections), so check both directly.

#### What was ported

- **The lexer and the parser answer every source.** Recovery is in [a file of its
  own](../compiler/syntax/recovery.loke). A node made of what an error left is `mistaken`, and so is
  each around it up to the list element, statement, or item that reads on behind it. Nothing returns
  early, so the parser has no `or_return`. The mistaken nodes are in a map beside the tree, which is
  empty for a valid source.
- **Corrections** are printed by neither compiler, so [tests/syntax_record](../tests/syntax_record/record.odin)
  is a program in each language that writes what lexing and parsing give of a list of sources. A test
  compares the two over every source here, those in the tutorials too, and in full over the mutants.
- **The formatter** is [made from the tokens](../compiler/syntax/formatter.loke), as the Odin one is. The parser
  leaves in them which words it read as keywords. `-fmt` writes a file in place, so that it keeps its
  permissions and a link to it stays one, and puts the old text back where writing fails.
- **Doc comments** are [found by where an item begins](../compiler/syntax/doc_comments.loke). The items are read from the
  tree's tables, so no walk over the syntax is needed. `tests/syntax_record` writes the text of
  each, 49,000 items over the sources here. The warning of one that documents nothing belongs to the
  check in Odin, and `session` asks for it there.

Over the corpus, 16,250 runs of `syntax` and `format`, none differs and none is not ported. The
repository's sources are laid out already, so the driver gives `-fmt` a second copy of each in another
layout.

Generated sources found what the corpus and the mutants did not. 190,000 broken ones, cut off, with
tokens deleted, doubled, and inserted, or nested around the limit of 2,048 levels, give no difference after
the last fix, and neither do 29,000 valid ones with blanks removed, newlines moved, and comments put
between any two tokens. They showed four mistakes of `lokec`, which are fixed there: a statement after a
half-typed `x := r.` was hidden, parentheses too deep let a bare type stand as a statement, the error on an unknown
escape quoted half a character, and `-fmt` wrote `(none: |other: int)`, which a second run changed.

A review then read both compilers side by side, and tried 2,000,000 systematic mutations of 552 snippets,
3,100 edge sources, 136 unusual paths, and 36 cases of files on Linux. The port had swallowed the line
after an unterminated string that ends in a blank outside ASCII, and showed some paths unlike `lokec`. In
`lokec`, `-fmt` lost a file whose write failed, a hook with a capture clause was a syntax error, and an
operator with one declared nothing. All are fixed. Two limits on Linux come from `core:fs`: a FIFO named as
a source is read, where `lokec` passes over it, and a name that is not UTF-8 is refused.

A second review found what both compilers had wrong, so that no comparison could: the correction of `x??0`
wrote `xor_else0`, and a field documented in an attribute or a `via` expression was said to document
nothing. It also found that `-fmt` still wrote with a wrong `-define` or `-collection`, which had come with the
options of milestone 3. The test of the command lines now has such ones.

Measured with other work on the machine, so as ratios to `lokec`: parsing `core/` takes 0.84 of the time,
131,000 lines 0.77, `-fmt-check` of `core/` 0.88, and `-fmt` of 71,900 badly laid out lines 0.92. The lexer
alone takes twice as long as Odin's, which the parser makes up for. Checking `syntax` costs 36 µs a line.

### 3. Checking, generics, and evaluation

The largest milestone, in this order, each compared by the dump, over what it
[leaves unmarked](#how-a-phase-is-shown-to-be-right), before the next:

1. Package loading, declarations, and the `when` selection that asks only
   which build this is.
2. Types, layout, symbols, and signatures.
3. Expressions, calls, and overloads without generics.
4. Per-body control flow, initialization, last uses, and move checks needed to
   decide whether a body can run. Then constants and evaluation, and with them
   the `when` conditions that [name a declaration](compiler-architecture.md#package-preparation-and-source-selection).
5. Generics, `impl` blocks, interfaces, aliases, hooks, and copy sites.
6. Iteration, `dyn`, captures, reflection, formatting, `parallel`, and atomics.
   Then provider factories, entry and export validation, and finalization.

**Check:** the checker row of the table, including the generated overload matrix.
Add a variant of [the `where` predicate](../tests/err/where_predicate_keeps_body_errors.loke)
with only the `bad: int` line removed. The use after a move (`L0500`) must
prevent the compile-time call (`L0344`) even though that branch never runs.

#### Steps 1 and 2

Built, and compared on Windows. When they were, nothing differed over the corpus of 6,035 cases. 183 of its 2,745
runs of `check` were answered completely, and 71,934 of the 984,445 entries of the checked dumps had a mark.

- **A mark is of a declaration, a body, or a package.** Each is settled as a unit. Where that needs
  something not ported, its reports are withdrawn, and what depends on it gets a mark as well, so nothing is
  said that a later step would take back.
- **A type may wait** for the layout of one that is being settled, and is completed when that is.
- **What a syntax error leaves is checked too.** A type with a syntax error in it gets a mark where a part
  of it is refused, as `lokec` then says only some of what is wrong.
- **What stands beside a refused part has to be checked as well.** An operand, an argument, or a field after
  a refused one was passed over at first, and its errors were missing without a mark. The corpus did not
  show that, as its programs have one mistake each. Small generators did, of types and of statements
  with several wrong parts, and so did their programs with tokens changed at random. Write one for each later
  step.
- **Where the order of declarations decided what `lokec` says, `lokec` was changed.** An error in a declaration
  settled on demand counted as one of its user. Such an error is now `elsewhere` (`Diagnostic` in
  [source.odin](../src/source.odin)).
- **What can only be asked later has one list.** Whether the zero of a union has one, or a parameter borrows,
  is asked once every type is there. A trial took back two such lists and missed a third, which a review
  found to stop the compiler. So there is one list (`Later` in
  [check.loke](../compiler/check/check.loke)), and a trial takes that back.
- **A fact of a type is kept when it is completed, and not searched for.** What holds one type many times over
  was walked once for each way to it. `complete` in [types.loke](../compiler/program/types.loke) makes each
  fact of those of the parts, so a question costs one look.
- **A list that is open hides what it lacks.** The dump did not list an instance that only a later package
  names, and the mark of an open list let that pass. What the dump makes has unit tests for that reason.
- **The corpus says little of step 1,** as it has few options, manifests, and roots in a collection. A review
  found by hand that a `-define` outside ASCII stopped the compiler, that `build_config` took arguments
  that it may not have, and that an import without an alias did not hide a build constant.
  `loads_as_lokec` in [compare_test.odin](../tests/compare_test.odin) has such programs now. Add one there for
  each rule that no program of the corpus reaches.

A line more cost the compiler in Loke 13 µs to a checked dump, 0.92 to 0.98 of what it costs `lokec`. That ratio
was 1.7 while each import asked the file system again for the true path of its directory, which takes most of a
millisecond. Measure it after each part, with many files.

One difference is known and left. A package on another Windows drive than the program, in no collection, is
called by a digest of its path. Where that has a small letter outside ASCII the two digests differ, as `lokec`
folds case by the table of Windows (`dir_key` in [paths.odin](../src/paths.odin)).

#### Steps 3 and 4

Built, and compared on Windows. Over the corpus of 6,391 cases nothing differs. 1,178 of its 2,878 runs of `check` are
answered completely, and 58,293 of the 1,019,031 entries of the checked dumps have a mark.

- **`check` is split by subject**, into files of at most some 600 lines, as four sessions wrote in it at once. They
  merged each other's branches every few hours, which kept the conflicts small.
- **Random programs found what the corpus does not show.** Of those that were used, tokens changed in dense programs
  written by hand found most: 19 differences in the first 4,000. Most were errors that were left out without a mark, as
  a place that fails and neither reports nor marks is silent. Look for those first in a review.
- **Running a body uses the checked tree that there is.** Steps are counted as in `lokec`, so a limit is met at the same
  one. Values are held as plain numbers, and constants are folded by the same procedures in
  [evaluate](../compiler/evaluate/machine.loke) and in `check`.
- **Whole numbers that fit 64 bits are not computed exactly.** Each operation allocated at first, and loops at
  compile time took 2.3 to 6 times as long as in `lokec`. They take 0.2 to 1.4 times as long now. A unit test holds the
  short way against the exact one.
- **A body may be checked while another runs.** The one that is open is put aside, and is back when the run ends
  (`computed` in [evaluation.loke](../compiler/check/evaluation.loke)).
- **What a use after a move prevents is tested.** `L0500` keeps a call from running at compile time
  ([compile_time_moved_body](../tests/err/compile_time_moved_body.loke)). The variant that the check above asks for is
  [where_predicate_keeps_moved_body](../tests/err/where_predicate_keeps_moved_body.loke), and has a mark until step 5.

These still have a mark:

- hooks, declared operators, interfaces, `where`, and calls of generic procedures, which are step 5;
- `dyn`, captures, the iteration protocol, formatting, and reflection, which are step 6;
- a run over what has an error, a cycle that the condition of a `when` may have met first, and the limits of stack
  and storage where the count is unsure, as the order of what `lokec` says cannot be told there;
- a chain of more than some 3,000 declarations that each name the next, which `lokec` has
  [a limit for too](known-gaps.md#a-chain-of-some-tens-of-thousands-of-declarations-overflows-the-stack);
- a constant that takes a record apart, and a `type` as part of another type;
- a procedure whose own declaration has an error, where it is called or is one of several;
- [defaults in a written procedure type](open-questions.md#a-default-in-a-written-procedure-type);
- the value of `@(stack_size)`, the entry checks of `main`, and foreign and exported declarations in a build.

Checking `check` costs `lokec` 47 µs a line, of the 60 allowed, `evaluate` 30, and `program` 25. It was 56 after step 2, and rose as the package grew.
What grew with the package was `lokec`'s borrow analysis: it settled mutually recursive bodies over and
over, and searched each member table from its start. It settles such a group once now, before those that call it, so
ten times as many methods cost no more a line. Each field of `Checker` that owns memory still adds about 0.07 µs to
every line of the package, so keep them few.

### 4. Ownership

Use the per-body analysis from milestone 3 to record moves, assign cleanup
slots and plan drops for normal exits and unwinding.

**Check:** compare the ownership dump and rerun the full checker comparison,
including the predicate above, with cleanup enabled.

### 5. Emission and the first self-build

Port the emitter and the toolchain driver. A small builder that takes typed values
writes each instruction, where some 540 `sbprint` calls with positional formats do
now. The text stays the same.

The one change that this needed is made in the Odin emitter: what is written and then cut out of the
module leaves no trace in it. Constants get their numbers in the finished text, as [types](#0-groundwork)
do, values and labels count within their function, and thunks, constants, and the declarations of intrinsics stand in
the order in which the module first names them. Numbers alone were not enough, as the order of writing showed too.
So an emitter may write functions in any order, and what it writes for nothing does not matter. It costs no
measurable time, and the IR of a program of 64,000 lines is 14% smaller.

For the first self-build, stage 0 is the Odin `lokec` from the same checkout.
It builds stage 1, and stage 1 builds stage 2. Use the checkout's libraries and
runtime throughout and record the [build inputs](#bootstrapping-afterwards).
The two compilers write the same IR from the same source, so stages 1 and 2
must already be identical. A third stage is needed only once stage 0 is a
[release with libraries of its own](#bootstrapping-afterwards).

Until milestone 6 the new compiler accepts programs with borrow errors. It is
unreleased and prints a warning on every run. The driver checks that exact
warning separately and compares the rest of the output. Run the Odin compiler
first for each emission case. Compare IR and run programs only for inputs
it accepts. Keep rejected cases for milestone 6. The gate also checks the
compiler's own source with the Odin compiler.

**Check:** the emission row of the table passes. Build stages 1 and 2 in clean
directories and compare their IR and executables byte for byte. Every `run/`,
`trap/`, `obj/`, and `layout/` case must pass.

#### The toolchain driver

Built ahead of the emitter, as it needs only the IR of the slice: the options and what they say, settings of a project,
foreign files, resources, the runtime with its cache, objects, libraries, and the link
([build](../compiler/build/build.loke) and [lokec](../compiler/lokec/main.loke)). On Windows, 120 of 120 combinations of
options make the same files as `lokec` from the slice's programs, and an earlier state of it did on Linux.

- Left are `-g`, which is the emitter's, and running tests, which is [milestone 7](#7-sessions-tools-and-the-language-server).
- The two compilers share the cache of the runtime's objects, so a change of its key belongs in both.
- Two differences are known. A quoted entry of `PATH` is understood by the one in Loke alone, and a path that is not
  UTF-8 is printed with U+FFFD, where `lokec` prints its bytes.

### 6. Borrow analysis

Port the normalized input, the solver, summaries, and effects, in the order one
body, calls, globals, then tasks. Settle each group of mutually recursive bodies before those that call it, as `lokec`
does; the slice's `of_program` in [summaries.loke](../compiler/borrow/summaries.loke) does not yet. It comes last because the Odin side changes
most, and because by now a compiler that builds itself exercises
everything below it.

**Check:** remove the temporary warning and its special handling. Repeat the
emission comparison over the full corpus, now requiring matching diagnostics,
exit status and absence of IR on rejected inputs. Run the borrow, store,
region, returned-view, global-view, `dyn`-slot, and implicit-call matrices.

### 7. Sessions, tools, and the language server

Port sessions, snapshots, incremental checks using [package checkpoints](#ids-and-tables),
queries, `-doc`, `-api`, `-test`, and the language server.

Prepare the integration harness to run without the Odin compiler. Move
`src/subprocess` to a shared test support directory outside `src/` and update
its importers. Have the [diagnostic coverage test](../tests/corpus_test.odin)
read the new compiler's codes and the [runtime ABI test](../tests/runtime_test.odin)
compare all its runtime declarations with Clang's lowering of the header.
Update binary freshness checks to track the Loke sources.

**Check:** compare complete interface files including inferred lines. Run the
ported server tests. Run the integration suites, including the [server
tests](../tests/lsp_test.odin), with `LOKEC` and `LOKE_LSP` set to the candidate
binaries. Repeat the integration run in a clean tree without `src/` or `lsp/`.
An incremental check must equal a fresh one and editing `bench/workspace`
must be no slower.

### 8. Switch

Ship the new compiler as `lokec`, with the Odin one still built and compared in CI.
This is a release like any other, with the [release
checklist](releasing.md#release-checklist), and it needs:

- a [bootstrap from the latest release](#bootstrapping-afterwards) and the
  full gate, AddressSanitizer included, on both platforms;
- `perf.ps1` within 10% of the Odin compiler in time and peak memory, or each
  exception explained;
- a bundle that, installed on a clean machine with the [recorded inputs](#bootstrapping-afterwards),
  rebuilds the tagged compiler to the same bytes as CI;
- two weeks of daily use on real programs with no difference found.

### 9. Retire the Odin compiler

One minor release after the switch, remove `src/` and `lsp/`, the phase
manifest and the requirement to land changes twice. Run the full gate from
a clean checkout after removal. Start improvements that change output only now.

The integration harness and its independent oracles, such as `math_oracle.odin`
and the PNG comparison, can stay in Odin. They are a test dependency, and an
oracle in another language is worth having. Porting the harness is separate work.

## Bootstrapping afterwards

- **Pin stage 0 for each tag.** For a new release, CI downloads the latest
  published release. Record its tag and bundle digest for each host so a later
  rebuild selects the same compiler. The chain ends at the last Odin-built
  release, whose source and Odin version the switch records in
  [releasing.md](releasing.md).
- **Build the same source at every stage.** Stage 0 builds stage 1 with
  [its own `base/`, `core/` and `runtime/`](releasing.md#version-policy).
  Stage 1 builds stage 2 and stage 2 builds stage 3, both with the checkout's
  libraries and runtime. So the compiler's source has to build with the last
  release and with the checkout. A new language feature or library procedure
  can be used in the compiler one release after it ships. A spelling or
  library procedure the compiler uses can be removed, or changed
  incompatibly, only one release after the compiler stops using it, although
  a minor release before 1.0 [may otherwise break source](releasing.md#version-policy).
- **Record the build inputs** with each release, per host and stage. Include
  the source revision and build stamp, library and runtime revisions, compiler
  and linker flags, Clang, linker and assembler versions, SDK and system
  libraries. Pin the build environment so a clean machine can reproduce it.
- **Compare stages 2 and 3** on both platforms in separate clean directories.
  Compare the raw IR and executables. Make paths, timestamps and debug
  information deterministic at generation time.

## Risks and when to stop

| Risk | What to watch | What to do |
| --- | --- | --- |
| The borrow checker refuses natural compiler code | Code reshaped only to please it, or `core:unsafe` outside `build`, in milestone 1, its solver slice included | Fix the checker or change the design. This is worth learning even if the plan stops here. |
| The compiler takes too long to check itself | More than 60 µs for each line of the slice at milestone 1, beyond what a file with only its imports takes, which is 6 s for the whole | Find the shape at fault, as with views in trees, before porting more. |
| The new compiler is slow | More than 1.5 times the Odin one on the slice, both optimized | Profile. Bounds checks and `string` counts are the likely causes. |
| Identical IR forces the old structure back in | Code whose only purpose is an order or a number | Change the Odin emitter to the better order first, then port it. |
| The language moves faster than the port | Changes to a phase's Odin inputs accumulate faster than they can be ported | Hold features, or pause the port. Do not carry a stale phase. |
| Both compilers share a bug | A port copies its source's mistakes | The matrices and oracles, which have models of their own, are run on the new compiler as well. |

Milestones 0 and 1 are the decision point. They are a small part of the work, and
their results stay useful if the answer is to wait. The decision weighs the
length of the [hold on language features](#while-there-are-two-compilers), which
milestone 1 estimates.

## Open decisions

- **When to start.** The [suggested order](future-plans.md#suggested-order) puts
  this phase after dependencies and incremental equivalence, so that shared
  contracts are stable. Milestones 0 and 1 depend on neither and can start at any
  time. Milestone 3 should wait until language features can be held.
- **Whether one body or one package is the unit of a checked table.** The slice has
  tables per body, and nothing in it names another body's node yet. That
  allows checking bodies on several threads later, and costs an id pair wherever
  one body does. Evaluation and the borrow pass needed no other: a call is an evaluation
  of the other body, or its summary.
