# Self-hosting plan (2026-12-30)

The order of work that replaces the Odin compiler with one written in Loke, the
structure the new one has, and how each step is shown to be right. It expands
[Self-hosting](future-plans.md#self-hosting), which stays the summary. It is
non-normative: [design.md](design.md) and [grammar.md](grammar.md) decide what
the language means, and [compiler-architecture.md](compiler-architecture.md)
describes the compiler that exists.

Counts and timings are of `84f67bd2`, taken on 2026-12-30 on one six-core
Windows machine. Update the [status table](#status) as milestones ship, move
what has become true of the compiler to `compiler-architecture.md`, and delete
this file when the last milestone has shipped.

## The strategy

1. **Change the structure, not the output.** The new compiler prints the same
   diagnostics and writes the same LLVM IR as the Odin one until it has replaced
   it. That makes the Odin compiler an exact oracle for every phase, and leaves
   everything behind the output free to change.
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
   language work lands, until the [switch](#8-switch).

## Status

| # | Milestone | Status |
| --- | --- | --- |
| 0 | [Groundwork](#0-groundwork) | Not started |
| 1 | [Thin slice](#1-thin-slice) | Not started |
| 2 | [Source and syntax](#2-source-and-syntax) | Not started |
| 3 | [Checking, generics, and evaluation](#3-checking-generics-and-evaluation) | Not started |
| 4 | [Ownership](#4-ownership) | Not started |
| 5 | [Emission and the first self-build](#5-emission-and-the-first-self-build) | Not started |
| 6 | [Borrow analysis](#6-borrow-analysis) | Not started |
| 7 | [Sessions, tools, and the language server](#7-sessions-tools-and-the-language-server) | Not started |
| 8 | [Switch](#8-switch) | Not started |
| 9 | [Retire the Odin compiler](#9-retire-the-odin-compiler) | Not started |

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
(3,900 lines, importing the compiler as a package), and the integration suites,
which run any `lokec` that `LOKEC` names. The C runtime, Clang, and the
libraries are not part of the rewrite.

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
- **Undoing is done by hand.** A probe rolls diagnostics back and must not enroll
  anything else. An incremental checkpoint copies the whole semantic arena,
  because pointers lead everywhere in it: 0.9 GiB for a program of 130,000 lines.

The procedures themselves are in good shape: 47 of 5,541 are longer than 100
lines. The work is in the data and the boundaries, not in tidying bodies.

### What was tried

Small programs, and a copy of the compiler with one call removed, tested what the
plan rests on.

| Question | Result |
| --- | --- |
| Does the borrow checker accept a recursive checker over nodes named by index, with read-only syntax and mutable type, fact, and diagnostic tables? | Yes, once no node held a view. |
| Can a probe be undone by truncating its tables, and can tasks of a `parallel` block read one program across a package boundary? | Yes. |
| What does it cost to check such code? | 1.4 s for 40,900 generated lines, growing linearly. |
| Why does `examples/parser`, 2,300 lines, take 0.6 s to check? | Its tree holds a borrowed `string_view` in most nodes. With byte offsets in their place, its tree and parser (1,500 lines) check in 0.15 s instead of 0.47. |
| Does emission need the borrow analysis? | No. With it skipped, 273 of 277 programs (`bench/`, the examples, a quarter of `tests/run/`) give identical IR. The other four differ only in the numbers inside LLVM type names, which are the compiler's `Type_Id`s. |

So **nodes hold ids and spans, never views or pointers**. The generated program is
regular, and real code will cost more: a game of 130,000 lines takes 6.9 s to its
IR (the repository's `bench/baselines/README.md`, "Passes over the bodies on
several threads"). An executable of the generated program took 5.7 s at
`-opt=none` and 17 s at `-opt=speed`, 1.8 s of each before Clang.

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
| `check` | Declarations, expressions, overloads, generics, interfaces, hooks | `evaluate` |
| `ownership` | Control flow, initialization, moves, cleanup | `program` |
| `borrow` | Normalized provenance input, solver, summaries, effects, reports | `ownership` |
| `llvm` | The checked program to IR text | `program` |
| `build` | Clang, NASM, linking, the runtime cache, test runs | `source` |
| `session` | Package discovery, `when` selection, phase order, snapshots, queries | all but `build` |
| `lokec`, `lsp` | The two programs | `session`, `build` |

Three cycles have to be cut, and each has one way to do it:

- **Checking and evaluation.** The evaluator reads checked bodies only. When it
  needs one that is not checked yet, it asks a one-method interface that `check`
  implements.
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
- Tables are appended to. A probe's end, a failed instance, and a checkpoint are
  the tables' lengths to go back to. The few entries changed in place, such as a
  symbol whose type is settled, go through a journal that the same rollback
  replays.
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
  debug information, and queries.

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

Each phase is compared with the Odin compiler over all of `tests/`, `base/`,
`core/`, the examples, tutorials, and `bench/`, and over the mutations of
`checker_fuzz_test.odin`, which reach malformed programs no one wrote.

| Phase | Compared, byte for byte |
| --- | --- |
| Lexer, parser | `-dump-tokens`, `-dump-ast`, `-parse-only` diagnostics, `-fmt` |
| Checker, generics, evaluation | `-check` diagnostics up to the analyses, and a new checked dump |
| Ownership | The dump's moves, drops, and cleanup, and lifecycle diagnostics |
| Emission | `-emit-ll`, at each `-opt`, `-panic`, `-cpu`, `-g`, and target |
| Borrow analysis | All diagnostics, and the inferred lines of `-api` |
| Everything | The integration suites with `LOKEC` naming the new compiler |

The **checked dump** is the one new tool the Odin compiler needs. For each body it
prints, in source order, a span, its type's name, its constant, the definition it
names, and its conversions, which the [query
index](compiler-architecture.md#snapshots-and-queries) mostly records already. It
is written in the language's terms, so neither tree shows through.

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

- **A ported phase records the commit it is ported through**, in the status table.
  A script lists later commits to that phase's Odin files. Once the phase's milestone
  is done, the gate fails while the list is not empty.
- **A change to a ported phase lands in both compilers in one commit.** Its corpus
  case tests both.
- **Hold language features from milestone 3 until the switch.** Fixes continue,
  soundness first. Library work and the unported analysis are not affected.
- **No mixed compiler.** Linking Loke phases into the Odin compiler would need
  both trees across a C ABI and a translation that is thrown away.

## Milestones

Each milestone ends with its check in CI on Windows and Linux.

### 0. Groundwork

In the Odin compiler and `core:`, useful whether or not the rest follows:

1. Write the checked dump, a way to stop before the analyses, and a comparison
   driver that runs two compilers over the corpora in parallel and reports the
   first difference of each kind. `examples/corpus_runner.loke` is a start.
2. Number the types in LLVM names by their first use in the module instead of by
   `Type_Id`, and look for other internal ids in the output. Without this no
   second compiler can write the same IR. Then show that `-emit-ll` gives the same
   text twice for every corpus program, on both hosts.
3. Add what the compiler needs and the library lacks:

   | Need | Now |
   | --- | --- |
   | Integers of any size | Only a private fixed-size one in `core:math/repro`. Start as the compiler's `number` package. |
   | A directory's canonical identity | `core:path` works on text; `fs.canonicalize` is on the [list of gaps](future-plans.md#standard-library-maturity). |
   | Ending a child with all it started | `Child.kill` ends the child alone; `lokec -test` ends the tree. |
   | How much stack is left | Nothing; the evaluator and the nesting limit follow it. |

4. Fix what checks slowly. Report the cost of trees holding views, with
   `examples/parser` as the case, and add a `bench/` program in the shape of the
   prototypes.

**Check:** the driver finds no difference between the Odin compiler and itself.

### 1. Thin slice

All packages, with a program that uses a generic record, a map, a `string`, a
`defer`, a compile-time constant, an overload, and `fmt.println` going from source
to an executable. Enough of `base:runtime` has to work, which makes this more than
hello world. Code outside the slice stops with "not ported".

This is where the design is allowed to change. Write down what the packages export
and how a snapshot is taken, and measure.

**Check:** the slice's IR is identical, and none of these [reasons to
stop](#risks-and-when-to-stop) holds.

### 2. Source and syntax

Port the lexer and parser with spans, comments, recovery, and corrections.
`examples/lexer` and `examples/parser` are the start; recovery and spans are what
they lack. Include `-fmt` and doc comments, and leave `-migrate` out: it is
[to be deleted](future-plans.md#retiring-the-earlier-spellings).

**Check:** the syntax row of the table, and parsing `core/` no slower than now.

### 3. Checking, generics, and evaluation

The largest milestone, in this order, each compared by the dump before the next:

1. Package loading, `when` selection, and declarations.
2. Types, layout, symbols, and signatures.
3. Expressions, calls, and overloads without generics.
4. Constants and evaluation.
5. Generics, `impl` blocks, interfaces, aliases, hooks, and copy sites.
6. Iteration, `dyn`, captures, reflection, formatting, `parallel`, and atomics.

**Check:** the checker row of the table, the generated overload matrix included.

### 4. Ownership

Control flow, initialization, last uses, and cleanup, for normal exits and for
unwinding.

**Check:** the ownership row of the table.

### 5. Emission and the first self-build

Port the emitter and the toolchain driver. A small builder that takes typed values
writes each instruction, where some 540 `sbprint` calls with positional formats do
now. The text stays the same.

The new compiler then builds itself: stage 0, the Odin `lokec`, builds stage 1;
stage 1 builds stage 2; stage 2 builds stage 3.

Until milestone 6 it accepts programs with borrow errors. It says so whenever it
runs, is not released, and its own source is checked by the Odin `lokec` in the
gate.

**Check:** the emission row of the table; stages 2 and 3 are identical in IR and
executable; every `run/`, `trap/`, `obj/`, and `layout/` case passes.

### 6. Borrow analysis

Port the normalized input, the solver, summaries, and effects, in the order one
body, calls, globals, then tasks. It comes last because the Odin side changes
most, and because by now a compiler that builds itself exercises
everything below it.

**Check:** the borrow row of the table, and the borrow, store, region, returned-view,
global-view, `dyn`-slot, and implicit-call matrices.

### 7. Sessions, tools, and the language server

Sessions, snapshots, incremental checks by table lengths, queries, `-doc`, `-api`,
`-test`, and the language server. How a snapshot is taken was settled in
milestone 1, so nothing before this has to be undone.

**Check:** `lsp_test.odin` and the ported server tests; an incremental check equals
a fresh one; editing `bench/workspace` is no slower.

### 8. Switch

Ship the new compiler as `lokec`, with the Odin one still built and compared in CI.
This is a release like any other, with the [release
checklist](releasing.md#release-checklist), and it needs:

- the full gate, AddressSanitizer included, on both platforms;
- `perf.ps1` within 10% of the Odin compiler in time and peak memory, or each
  exception explained;
- a bundle that, installed on a clean machine, builds the compiler to the same
  bytes as CI;
- two weeks of daily use on real programs with no difference found.

### 9. Retire the Odin compiler

One minor release after the switch, remove `src/` and `lsp/`, and with them the
double landing. Start the improvements that change output only now.

The integration harness and its independent oracles, such as `math_oracle.odin`
and the PNG comparison, can stay in Odin. They are a test dependency, and an
oracle in another language is worth having. Porting the harness is separate work.

## Bootstrapping afterwards

- **Stage 0 is the latest release**, downloaded by CI as Odin is today. A tagged
  chain of releases leads back to the last Odin-built one, whose source and Odin
  version the switch records in [releasing.md](releasing.md).
- **The compiler's source uses only what the latest release has.** Stage 0 compiles
  it with [its own `base/` and `core/`](releasing.md#version-policy), so a new
  language feature or library procedure can be used in the compiler one release
  after it ships. CI builds with the release, so it notices.
- **CI compares stages 2 and 3** on both platforms and rebuilds from clean
  directories. Paths, times, and debug information that differ are made not to,
  rather than ignored in the comparison.

## Risks and when to stop

| Risk | What to watch | What to do |
| --- | --- | --- |
| The borrow checker refuses natural compiler code | Code reshaped only to please it, or `core:unsafe` outside `build`, in milestone 1 | Fix the checker or change the design. This is worth learning even if the plan stops here. |
| The compiler takes too long to check itself | More than 60 µs a line at milestone 1, which is 6 s for the whole | Find the shape at fault, as with views in trees, before porting more. |
| The new compiler is slow | More than 1.5 times the Odin one on the slice, both optimized | Profile. Bounds checks and `string` counts are the likely causes. |
| Identical IR forces the old structure back in | Code whose only purpose is an order or a number | Change the Odin emitter to the better order first, then port it. |
| The language moves faster than the port | A phase being ported whose list of unported commits keeps growing | Hold features, or pause the port. Do not carry a stale phase. |
| Both compilers share a bug | A port copies its source's mistakes | The matrices and oracles, which have models of their own, are run on the new compiler as well. |

Milestones 0 and 1 are the decision point. They are a small part of the work, and
their results stay useful if the answer is to wait.

## Open decisions

- **When to start.** The [suggested order](future-plans.md#suggested-order) puts
  this phase after dependencies and incremental equivalence, so that shared
  contracts are stable. Milestones 0 and 1 depend on neither and can start at any
  time. Milestone 3 should wait until language features can be held.
- **Whether lists in checked bodies are ranges of a shared table**, as in the
  prototypes, or small arrays in the node. Decide by measuring in milestone 1.
- **Whether one body or one package is the unit of a checked table.** Per body
  allows checking bodies on several threads later, and costs an id pair wherever
  one body names another's node.
