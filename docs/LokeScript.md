# LokeScript

**Status: brainstorm.** Nothing here is decided or scheduled, and nothing here
is normative. It records the goal, the alternatives considered, and a suggested
direction, so the discussion can continue from a written starting point.

## Goal

A safe way to write mods and plugins for programs written in Loke, in the role
Lua plays for C and C++ programs.

- **Safety.** A distributed script can do only what the host program's API
  allows. It cannot read or write files on the user's computer directly, and it
  cannot access memory in an unsafe way.
- **API compatibility with Loke.** The host describes its scripting API as an
  ordinary Loke package, and a script calls it with ordinary Loke types.

## Summary

1. LokeScript should be a restricted **profile** of Loke, not a second
   language: every script is a valid Loke program with the same meaning.
2. Compiling mods to native DLLs on the user's machine is the weakest route. It
   needs the most work and gives the least safety.
3. Scripts from untrusted authors need a **runtime sandbox**. WebAssembly is
   the nearest one; an interpreter shipped as a Loke package becomes cheap once
   the compiler is self-hosted.
4. Which route matters first depends on the threat model: mods from strangers
   need the sandbox, while plugins from known developers need only the profile.

## What safety has to cover

Memory safety is one part of it. A host that loads code it did not write also
needs:

- **No ambient authority.** The script reaches files, the network, the clock,
  and the process only through what the host hands it.
- **Fault containment.** A script's failure ends the script, not the host.
  Today a panic [terminates the whole program](design.md#threads) and Loke code
  cannot observe one ([Panics and unwinding](design.md#panics-and-unwinding)),
  so an out-of-range index in a mod would take the host down with it.
- **Resource limits.** The host bounds a script's running time, memory, and
  stack depth, and can stop a script that loops forever.
- **No data races.** A data race is undefined behavior
  ([What is not checked](design.md#what-is-not-checked)), so a script cannot be
  given threads.
- **Determinism**, where the host needs it, as a multiplayer game does for
  lockstep simulation.

Static checking by the compiler can deliver the first and the fourth. The
others need either support from the execution engine or new language concepts.

## The profile

The profile is "Loke minus": a mode of `lokec` and the language server, selected
by a flag or a package attribute, that rejects what a script may not use. It is
a small compiler change and is useful on every route below.

Most of its definition already exists. [Compile-time procedure
evaluation](design.md#compile-time-procedure-evaluation) is hermetic: it bans
foreign calls, threads, clocks, random numbers, the file system, the network,
process operations, observing an address, and runtime allocators. LokeScript is
roughly what compile-time evaluation may run, plus calls into the host API and
state that persists between calls.

### Removed for safety

- `import "core:unsafe"`, and with it the four syntax forms that import gates,
  including `x: T = ---` ([The `unsafe` package](design.md#the-unsafe-package)).
- Foreign declarations, `rawptr`, C pointers, and C strings
  ([Foreign system](design.md#foreign-system)).
- Threads, `parallel` blocks, atomics, and `thread_local` storage
  ([Structured concurrency](design.md#structured-concurrency)).
- Provider selection and custom allocators
  ([Build-selected providers](design.md#build-selected-providers),
  [Allocators](design.md#allocators)). A script allocates from one allocator the
  host supplies, which is also where a memory limit is enforced.
- Linking, export, layout, and ABI attributes.
- Every import outside an allowlist: the pure `core:` packages (strings, math,
  sorting, containers, formatting to a string, JSON) and the host's API package.
  The memory, I/O, and OS packages are not on it.

The trust boundary is the collection. `core:` packages use `core:unsafe`
internally and are trusted; the script's own packages are checked against the
profile.

### Removed for simplicity

Nothing, as a starting position.

- The host API will use generics, `Option` and `Result`, methods, and
  interfaces, so the checker must understand them whether or not a script may
  declare them.
- Each removed feature means a second specification to maintain, and breaks the
  rule that a script is also a valid Loke program, which is what lets tooling
  work unchanged and lets a script be promoted to compiled code.
- Removing a feature saves implementation work only where there is a second
  implementation, such as an interpreter. That choice should drive any removal,
  not the other way around.

One point is unresolved here: ownership and borrow checking are the hardest
part of Loke for the audience Lua serves, and the profile does not make them
easier. See [Open questions](#open-questions).

## Ways to run a script

| Route | Sandbox | Work | API fit | Speed |
| --- | --- | --- | --- | --- |
| [Profile, native DLL](#profile-compiled-to-a-native-dll) | Weak | Very high or heavy to ship | Best | Native |
| [Profile, WebAssembly](#webassembly) | Strong | Medium | Generated bindings | Good with a JIT, moderate interpreted |
| [Interpreter package](#an-interpreter-as-a-loke-package) | Strong | High now, small after self-hosting | Good | Slow |
| [Separate process](#a-separate-process) | Strong | Medium | Poor for hot paths | Native plus IPC |
| [Embedded Lua](#embedded-lua) | Proven | Low | A different language | Good |

### Profile compiled to a native DLL

The host ships a compiler, compiles a mod to a DLL the first time it is opened,
caches it, and loads it. This was the first idea. Its advantage is real: the
script and the host share types and layout, so the host can lend a `^mut World`
for the length of a call at no cost, and the borrow checker proves the script
does not keep it.

Its problems:

- **The checker becomes the security boundary.** Native code in the host's
  process can do anything, so safety rests on the profile, the borrow checker,
  and code generation all being sound. Every unsound acceptance, including any
  recorded in [known-gaps.md](known-gaps.md), is a sandbox escape. Rust, the
  closest comparison, does not offer its safe subset as a defense against
  malicious code.
- **No fault containment.** A panic in the script ends the host. Containing it
  needs a new language concept: a boundary where a panic becomes an error.
- **No resource limits.** In-process native code that loops forever, overflows
  the stack, or exhausts memory cannot be stopped.
- **Heavy to ship.** A build invokes Clang and a linker, so either every user
  installs a toolchain or the project gains its own x64 back end, object
  writer, and loader. A second back end doubles the code-generation surface,
  and each of its bugs is again a sandbox escape.
- **Deployment friction.** Freshly generated unsigned DLLs are flagged by
  antivirus software, the DLL cache is itself something an attacker can write
  to, and consoles and phones forbid loading generated native code.

The profile alone, without the compile-on-the-user's-machine step, is still
useful: a plugin author compiles with `lokec` against the profile and ships an
object or DLL ([Building an object for a C
host](compiler-guide.md#building-an-object-for-a-c-host)). That protects a host
from honest mistakes by known authors. It is not a sandbox.

### WebAssembly

The mod author compiles with the ordinary `lokec` to a `.wasm` module; the host
embeds a WebAssembly engine and runs it. A WebAssembly target is already named
under [More platforms](future-plans.md#more-platforms).

- **Safe by construction.** The module can touch only its own linear memory and
  call only the functions the host imports into it. The compiler does not have
  to be sound for the host to be safe, so nothing must be removed from the
  language for safety: a mod could even use `core:unsafe` and harm only itself.
  The profile still decides which packages exist on that target.
- **Faults and limits come with the engine.** A panic is a trap the host
  receives as an error, and engines meter running time and memory.
- **Users need no compiler.** Mods are distributed compiled.
- **The engine.** Bind an existing one through the foreign system first. A
  WebAssembly interpreter written in Loke is a few thousand lines, far smaller
  than a Loke compiler, if the project wants no dependency.
- **The cost is the boundary.** Pointers do not cross it, so a borrow becomes a
  copy or a handle, and the zero-cost lending of the native route is lost.
  `int` may differ in size between host and guest
  ([Basic types](design.md#basic-types) ties it to the register size). The
  bindings on both sides should be generated from the host package's `api.loki`
  ([Interface files](compiler-guide.md#interface-files)).
- **Determinism** needs care: baseline WebAssembly leaves NaN bits to the
  engine, as the WebAssembly paragraph of
  [More platforms](future-plans.md#more-platforms) records.

### An interpreter as a Loke package

The host imports a package that parses, checks, and runs script source. This is
"distribute the compiler as a Loke package" without a native back end.

- **The pieces exist, in Odin.** The compile-time evaluator is a bounded
  typed-AST interpreter with a memory limit
  ([compiler-architecture.md](compiler-architecture.md)); it already enforces
  the hermetic rules the profile needs.
- **It falls out of self-hosting.** [Self-hosting](future-plans.md#self-hosting)
  ports the front end, the checker, and compile-time evaluation to Loke before
  LLVM emission. Once those exist, a script engine is that front end plus the
  evaluator, extended with host calls and persistent state. Before then it
  would mean writing most of a second compiler.
- **Good fit for modding.** Mods ship as source, reload while the host runs,
  and get fuel, memory, and depth limits from the interpreter.
- **Slow.** A tree-walking interpreter is one to two orders of magnitude slower
  than native code: fine for event handlers, not for a loop over every entity
  each frame. A bytecode compiler can follow if that matters.
- **Subsetting pays here.** This is the one route where dropping a feature that
  is expensive to interpret saves work.

### A separate process

The plugin is native code in its own process, confined by the operating system,
and talks to the host over IPC, as language servers do. It is strong and needs
no language work, but every call crosses a process boundary, which rules it out
for per-frame game logic. It suits editor-style plugins.

### Embedded Lua

Binding Lua through the foreign system is the baseline to beat: little work,
well understood, fast enough. What LokeScript offers over it is one language
for host and script, static checking, shared types, and an API described once
in `api.loki`. If those are not worth the work, this is the answer.

## The host API

Whatever runs the script, the API the host exposes is the other half of the
sandbox.

- The API must be safe for any arguments in any order. That is the host
  author's obligation, and no route removes it.
- The compiler can help: a marker on the API package could reject signatures
  that carry `rawptr` or C pointers, or procedures whose contract is an unsafe
  obligation.
- Authority is granted by what the host passes in, not by what a script can
  import. A script that may read one directory receives a handle to that
  directory.

## Suggested order

1. **Define the profile.** Specify it in `design.md`, enforce it in `lokec` and
   the language server. It is small, and every later step uses it.
2. **WebAssembly for untrusted scripts**, when that target is added: the
   target, a host runtime package, and bindings generated from `api.loki`.
3. **Revisit the interpreter after self-hosting**, when it is nearly free and
   gives source-distributed, hot-reloading mods.

Not suggested: a native back end of the project's own for compiling mods on the
user's machine.

## Open questions

- **Threat model.** Are scripts written by strangers, or by known developers?
  This decides whether step 1 is enough for a first release.
- **Audience.** Lua's users are often not programmers. Does the profile need an
  easier ownership story, and can it have one while staying a subset of Loke?
- **Panic boundary.** Should the language gain a way to turn a panic into an
  error at a boundary? The native route needs it; hosts of long-running
  services may want it regardless of scripting.
- **`int` on WebAssembly.** 32 or 64 bits on a 32-bit address space, and what
  that means for values crossing the boundary.
- **Lending across the boundary.** How a borrowed slice or `^mut T` parameter in
  the host API maps onto a sandbox whose memory is separate: copy in and out,
  a handle with accessors, or a restriction on API signatures.
- **Determinism.** Does a script see `core:math/repro` only, and how are
  resource limits made deterministic across machines?
- **State and reloading.** What a script may keep between calls, and what
  happens to it when the script is reloaded or the host saves a game.
