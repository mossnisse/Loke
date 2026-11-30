# Linux support plan (2026-11-30)

The order of work that takes Loke from a Windows x64 compiler to one that also
supports Linux, with what is Windows-specific today and the decisions each step
needs. It expands the Linux part of
[More platforms](future-plans.md#more-platforms), which stays the summary. It
is non-normative: [design.md](design.md) and [grammar.md](grammar.md) decide
what the language means, [compiler-guide.md](compiler-guide.md) how the
compiler is used, and a decision settled here moves to the document that owns
it. The inventory is a survey of the tree on 2026-11-30, made by reading it;
line counts and test counts are that day's.

Update the [status table](#where-the-port-stands) as milestones ship, and
delete this file when the last one has.

## Goal

A release of Loke that supports **Linux x86-64** as it supports Windows x64:
`lokec` and `loke-lsp` run there, programs built there pass the same suites,
and a release bundle is published and smoke-tested for it.

The first supported configuration:

| Choice | Value | Why |
| --- | --- | --- |
| Host and target | Linux x86-64, native | The pair this machine and CI can run end to end |
| C library | glibc, linked dynamically | What distributions and their Clang use by default, and what system libraries, debuggers and sanitizers expect |
| Toolchain | Clang 18 or later, with lld | The same Clang requirement as Windows; lld gives the runtime-as-bitcode link |
| Debugger | lldb | Ships with the LLVM the compiler already requires, so the versions match |

Later work, each with the reason it waits:

- **ARM64 Linux.** A second C ABI, hardware FMA, and its own SIMD conformance;
  testable only on CI runners.
- **Cross-compilation.** [More platforms](future-plans.md#more-platforms) puts
  declared cross pairs last: they need a sysroot and foreign-library story, and
  a produced program must run on its target to count.
- **Static linking against musl.** The counterpart of the dynamic-runtime
  option noted for Windows: a second C runtime choice once one is supported.
- **macOS.** Reuses the target boundary of milestone 2 and the POSIX backends
  of milestone 5.

## Where the port stands

| # | Milestone | Status |
| --- | --- | --- |
| 0 | [Host port](#0-host-port) | Done |
| 1 | [Linux CI and a compiling test harness](#1-linux-ci-and-a-compiling-test-harness) | Next |
| 2 | [Target boundary on Windows](#2-target-boundary-on-windows) | Not started |
| 3 | [Linux objects: target, C ABI, runtime](#3-linux-objects-target-c-abi-runtime) | Not started |
| 4 | [Executables](#4-executables) | Not started |
| 5 | [Standard library backends](#5-standard-library-backends) | Not started |
| 6 | [Debugging and stack traces](#6-debugging-and-stack-traces) | Not started |
| 7 | [Numerical certification](#7-numerical-certification) | Not started |
| 8 | [Tooling, release, documentation](#8-tooling-release-documentation) | Not started |

Two rules for running anything on Linux until milestone 8 writes them into the
scripts:

- **Use a checkout on a Linux file system.** Under WSL, a tree on `/mnt/c` has
  Windows file semantics: a directory holding an open file cannot be renamed,
  and names compare without case. Two unit-test failures were hidden that way.
- **Keep the language server's test binary inside the repository.** It finds
  the bundled libraries from where it runs:
  `odin test lsp -out:lsp-tests`, from the root.

## What is Windows-specific today

### Compiler

The compiler has one target and names it in one place, but the consequences of
that target are spread through the emitter and the driver.

| Area | Where | What assumes Windows x64 |
| --- | --- | --- |
| Target description | `Target_Info`, `windows_x64_target` in [build_config.odin](../src/build_config.odin); set once in [semantic.odin](../src/semantic.odin) | Triple, pointer and `int` width, maximum alignment, CPU level. No OS, C ABI, object format or debug format |
| Build constants | `predeclare_build_config` in [build_config.odin](../src/build_config.odin) | `LOKE_OS`, `LOKE_ARCH` and `LOKE_ENDIAN` are fixed at their first member |
| C ABI | [abi.odin](../src/abi.odin), [emit_llvm_abi.odin](../src/emit_llvm_abi.odin) | Win64 classification: an aggregate of 1, 2, 4 or 8 bytes in one integer register, every other one by pointer. No two-register or SSE class, no `byval`; integers over 64 bits and `f16` are rejected at the boundary |
| Entry point | [emit_llvm_entry.odin](../src/emit_llvm_entry.odin) | `wmain` with a UTF-16 `argv`; `wmain` is a reserved export name |
| Code-generation flags | `append_codegen_flags` in [emit_llvm_toolchain.odin](../src/emit_llvm_toolchain.odin) | Target-neutral already: the single source for the module, the link and the runtime |
| Link | `link` in [emit_llvm_toolchain.odin](../src/emit_llvm_toolchain.odin) | `/NATVIS`, `/SUBSYSTEM`, `/ENTRY`, `-rtlib=compiler-rt` for the MSVC C runtime, failure text matched against `link.exe` and `lld-link` wording |
| Toolchain discovery | `find_clang`, `msvc_toolchain_flags`, `links_runtime_bitcode` | `Program Files` paths, the MSVC toolset and Windows SDK, `lld-link.exe` beside Clang; `find_on_path` splits on `;` and appends `.exe` |
| Foreign inputs | [emit_llvm_coff.odin](../src/emit_llvm_coff.odin), [foreign.odin](../src/foreign.odin) | A COFF reader finds which C runtime an input asks for (`L0755`); `system:` names lose `.lib` or `.a` |
| Assembly | `assemble_nasm` | `nasm -f win64` |
| Debug information | [emit_llvm_debug.odin](../src/emit_llvm_debug.odin) | CodeView module flag, natvis rules, type names chosen around WinDbg |
| Artifact names | `default_output_path` in [main.odin](../src/main.odin), `tree_output_path` in [test_runner.odin](../src/test_runner.odin), the layout probe | `.exe`, `.obj`, `.test.exe`, `.layout.exe`, `.pdb`, `.natvis` |
| Runtime cache | [emit_llvm_runtime_cache.odin](../src/emit_llvm_runtime_cache.odin) | The directory name holds the CPU level and mode, not the triple |
| Running the result | `run_tests`, `check_layout_agreement` | Assume the program runs on the host |

Not present, so nothing to port: native unwinding (panics replay registered
cleanups), SEH, stack probes, `dllimport`, symbol decoration, section names.
The internal Loke calling convention is LLVM's default and target-neutral.

### Runtime

Twelve C files, about 3,850 lines. No file includes `windows.h`; the Windows
calls are declared by hand in four of them.

| File | Windows-specific part |
| --- | --- |
| `trace.c` | All of it: `RtlCaptureStackBackTrace`, DbgHelp, the PDB |
| `args.c` | Most of it: UTF-16 `argv` through `WideCharToMultiByte`, `_setmode` for binary standard streams |
| `fail.c` | Most of it: the debugger fallback (`OutputDebugStringW`) for a program with no standard error |
| `alloc.c` | `_aligned_malloc`, `_aligned_realloc`, `_aligned_free` |
| `format.c` | `_create_locale`, `_strtod_l` for the C numeric locale |
| `panic.c`, `alloc.c`, `fail.c` | The spelling `__declspec(thread)` |
| `cpu.c` | Only its no-standard-error fallback; detection is compiler-rt's |
| `atomic.c`, `container.c`, `arena.c`, `text.c` | Nothing |

The runtime creates no threads, installs no signal or exception handler, and
sets up no floating-point environment: it relies on the default the process is
given ([The floating-point environment is fixed](comments.md#the-floating-point-environment-is-fixed)).

### Libraries

`base` and most of `core` are pure Loke. Platform code is selected by
`when (LOKE_OS == .Windows)` inside one file, never by file name
([Build constants](design.md#build-constants)), and the generated `api.loki`
files repeat the `when`. Only `kernel32` and `bcrypt` are bound.

| Package | Foreign procedures | Shape |
| --- | --- | --- |
| `core:fs` | 21 | Isolated behind private helpers, about 750 lines; `Directory_Reader` is public inside the Windows arm |
| `core:process` | 18 | Mostly isolated, but program lookup (`;`, `.exe`), argument quoting and case-insensitive environment keys sit outside the `when` |
| `core:thread` | 11 | Spread through the bodies of `Thread`, `Mutex`, `Monitor` and the pool; entries are `"stdcall"`; a lock is one pointer-sized word because an SRW lock is |
| `core:term` | 11 | The public `Input.read` and `Output.write` call Win32 outside the `when`; raw mode and key decoding have no other arm |
| `core:os` | 7 | Environment, working directory and executable path: the whole file is the Windows arm |
| `core:time` | 4 + 2 | Clocks are three private procedures; the local zone's `Year_Rule` is shaped like Windows' rules |
| `core:sync` | 4 | Clean; the other arm exists and spins without parking |
| `core:random` | 1 | `BCryptGenRandom` behind one private procedure |
| `core:math` | 26 | Binds the C library's math functions with no `when`; Linux needs `-lm` |
| `core:path` | 0 | Drive letters, UNC and `\\?\` are written unconditionally |
| `core:io` | 0 | `from_native_code` maps Windows error numbers |

The library's rule is already the right one
([Portable contract, platform-specific implementation](standard-library.md#portable-contract-platform-specific-implementation)),
and several contracts were written with POSIX in view: positional I/O, advisory
whole-file locks, rename.

### Tests and tooling

- **The `tests` package does not compile on Linux.** `lsp_test.odin`,
  `os_test.odin` and `windowed_test.odin` import `core:sys/windows`, and none
  is gated by host.
- **Of its 124 tests**, about 57 stop at `-emit-ll` or run in process and are
  portable once it compiles; about 55 need a Linux target; about 11 are
  Windows-only (windowed programs, cdb, natvis and the PDB, the `/MD` warning,
  a `windows.h` host).
- **The corpus** has no way to say that an expectation depends on the target.
  About 13 `run` and `trap` programs import Windows libraries, about 8 `ll`
  cases pin `wmain`, CodeView or the Win64 ABI, and `lib_path`, `lib_time_zone`
  and the child-process cases expect Windows behaviour.
- **Harness habits:** `cmd.exe` and `powershell.exe` as children,
  `filepath.abs` on paths not yet created (which fails on Linux),
  `"file:///" + path`, `TEMP`, `;` in `PATH`, `icacls`.
- **Scripts** mostly run under `pwsh` on Linux. Known exceptions:
  `test-all.ps1` and `bundle.ps1` name `lokec.exe`; `check-citations.ps1`
  matches `core\` with a backslash, so one rule silently never fires;
  `perf.ps1` reads peak memory through `psapi.dll`.
- **CI and release** run on `windows-latest`; only the `publish` job, which
  builds nothing, runs on Ubuntu. The bundle is
  `loke-vX.Y.Z-windows-amd64.zip`.
- **Documents** state or assume Windows in `readme.md`, about nine sections of
  [compiler-guide.md](compiler-guide.md), and tutorials 01, 02 and 13.
  [releasing.md](releasing.md) has no supported-platforms statement.

## Milestones

Windows stays green at every one: `.\test-all.ps1` before each commit, and CI's
`-Full -RequireTools` on `main`. A milestone is done when its check passes in
CI, not on one machine.

### 0. Host port

**Done** in `757af587` and `7685516e`. The compiler's own Win32 calls
(`src/subprocess`, the stack reservation) have a file per host, path identity
folds case only where the host does (`PATHS_FOLD_CASE`), and absolute paths are
found without the file system (`absolute_path`).

**Check:** `odin test src` (251 tests) and `odin test lsp` (48) pass on Linux.

### 1. Linux CI and a compiling test harness

Lock in milestone 0 before building on it.

- An `ubuntu-latest` job in [ci.yml](../.github/workflows/ci.yml): the Odin
  release the Windows job pins, as its Linux archive; Clang 22 and lld from
  apt.llvm.org; NASM. It builds both binaries and runs both unit suites.
- Gate `os_test.odin` and `windowed_test.odin` to Windows, and give
  `lsp_test.odin`'s pipe and watchdog wrapper a Linux arm.
- Replace the harness habits listed above; route its `filepath.abs` calls
  through one helper that does not open the path.
- A helper for artifact names, so no test spells `.exe`.
- `.gitignore` entries for `lokec`, `loke-lsp` and `*.o`.

**Check:** on Linux, CI runs both unit suites and the integration tests that
need no Linux target.

### 2. Target boundary on Windows

Step 1 of [More platforms](future-plans.md#more-platforms): no behaviour
changes, and Windows x64 stays the only target.

- Extend `Target_Info` with the OS, architecture, C ABI, object format, debug
  format, artifact extensions and entry symbol.
- Route every row of the [compiler inventory](#compiler) through it: the
  build constants, the classification in `abi.odin`, the entry point, `link`'s
  arguments, toolchain discovery, the foreign-input scan, the assembler format,
  debug emission, artifact names.
- Add the triple to the runtime cache's key and directory name.
- Separate host from target where they are one today: `find_on_path` is a host
  matter; whether a built program can run is host against target.
- No `-target` option yet, for the reason that section gives.

**Check:** the Windows gate passes, and the IR and artifacts of the corpus are
byte-identical to those of the commit before.

### 3. Linux objects: target, C ABI, runtime

The C ABI comes before the first program because the runtime's own interface
passes aggregates by value: a string is two words, which Win64 passes by
pointer and System V passes in two registers.

- `linux_x64_target`, and the `-target` option with it; the default is the
  host. A triple the compiler recognizes is not thereby supported.
- System V x86-64 classification beside Win64: the integer, SSE and memory
  classes, two-eightbyte aggregates, `byval` and `sret`, variadic calls, and
  what the boundary accepts of wide integers and `f16`.
- The runtime compiles for Linux: `_Thread_local`, `posix_memalign` with a
  reallocation of its own, `strtod_l`, an `args_init` taking bytes, plain
  standard error in `fail.c` and `cpu.c`. `trace.c` waits for milestone 6.
- `nasm -f elf64`; no COFF scan for ELF inputs.

**Check:** `ll` shape cases for each target; a Loke object linked into the C
hosts of `tests/obj`, ported from `_beginthreadex` to pthreads, runs on Linux;
`-check-layout` agrees.

### 4. Executables

- A `main(argc, argv)` entry, and `main` as the reserved export name there.
- The Linux link: `-lm`, `-pthread`, `ld.lld` beside Clang for the bitcode
  runtime, no natvis or subsystem arguments, GNU and lld wording for an
  undefined symbol.
- Toolchain discovery and `-print-toolchain` for Linux.
- Artifact names; `run`, `-test` and the layout probe.
- A way for a corpus case to carry per-target expectations or to name the one
  target it belongs to.

**Check:** [hello.loke](../examples/hello.loke) builds and runs; the `run`,
`trap` and `pkg` cases that use no OS-bound package pass on Linux.

### 5. Standard library backends

One package at a time, smallest first, each behind its existing public
contract. Where Windows logic sits outside a `when`, moving it inside is part
of the package's step.

1. `core:os`: environment, working directory, `/proc/self/exe`.
2. `core:time` clocks and sleep; `core:random` entropy from `getrandom`.
3. `core:sync` parking; `core:math`'s link.
4. `core:io`'s error table for `errno`.
5. `core:path`.
6. `core:fs`, the largest: a whole backend with `Directory_Reader`.
7. `core:thread` and its pool: pthreads for threads, a futex for locks.
8. `core:process`: spawn, pipes, `:` in `PATH`, no quoting.
9. `core:term`: termios raw mode, keys decoded from escape sequences, the
   terminal restored on a signal.
10. `core:time` zones: the local zone from the system's TZif files, without
    shipping zone data ([Named time zones](future-plans.md#named-time-zones)).

**Check:** each package's `-test` and its `run/lib_*` cases pass on Linux;
every program in `examples` builds and runs there.

### 6. Debugging and stack traces

- DWARF where CodeView is emitted today; natvis and the WinDbg naming stay
  with the Windows target.
- lldb formatters for strings, slices, dynamic arrays, maps and unions, the
  counterpart of the natvis rules.
- A `trace.c` for ELF: frames from the unwinder, names and lines from DWARF.

**Check:** an lldb test that reads the values `a_debugger_shows_values` reads
through cdb; `trap/panic_trace` passes with the same expected text.

### 7. Numerical certification

As [More platforms](future-plans.md#more-platforms) requires of each target:
`core:math/repro`'s corpus, the oracle, and the hashes of
[lockstep.loke](../examples/lockstep.loke) pass on Linux, and a test records
the floating-point environment a new process and a new thread are given
(MXCSR's rounding, FTZ and DAZ). The kernels are Loke's own, never glibc's.

**Check:** all pass in CI; Linux x86-64 is listed as certified.

### 8. Tooling, release, documentation

- `test-all.ps1`, `bundle.ps1`, `check-citations.ps1` and `perf.ps1` run under
  `pwsh` on Linux; `perf.ps1` reads peak memory another way.
- CI runs `-Full -RequireTools` on Linux, with the Windows-only tests gated
  so the flag keeps its meaning.
- A `loke-vX.Y.Z-linux-amd64` bundle and a `verify` job that installs it on a
  fresh runner.
- `readme.md`, [compiler-guide.md](compiler-guide.md) and tutorials 01, 02
  and 13 gain their Linux counterparts; `.vscode/tasks.json` too.
- [releasing.md](releasing.md) states the supported platforms.

**Check:** the completion check of
[More platforms](future-plans.md#more-platforms): the shared suites pass in CI
with explicit platform differences in place of blanket skips, and debugging
and installed-bundle smoke tests pass.

## Decisions to make

Each is needed by the milestone named, and carries a recommendation, not a
ruling. A settled one is written where it belongs: language rules in
[design.md](design.md), compiler behaviour in
[compiler-guide.md](compiler-guide.md), the reason in
[comments.md](comments.md).

| Milestone | Decision | Recommendation |
| --- | --- | --- |
| 3 | How `-target` is spelled, and what an unsupported triple reports | A short list of supported names, not free-form triples; anything else is an error naming the list |
| 3 | `"stdcall"` on Linux | Reject it: [Calling conventions](design.md#calling-conventions) gives it meaning only "on targets that support it", and a silent no-op hides a binding written for Windows |
| 3 | Integers over 64 bits and `f16` at the C boundary | Keep both rejected until a use needs them, so one rule covers both targets |
| 4 | Artifact names | `hello`, `hello.o`, `hello.test`, as Linux tools name theirs |
| 4 | compiler-rt or libgcc for `f16` helpers and CPU detection | Whichever Clang links by default, if it has both; verify before choosing |
| 4 | `argv` bytes that are not UTF-8 | The rule Windows has for unpaired surrogates, applied to invalid bytes |
| 4 | `SIGPIPE` | Ignore it at startup, so a write to a closed pipe is an error the program sees, as on Windows |
| 4 | Per-target corpus expectations | A sibling file that replaces `.expected` for one target, and a marker for a case that has one target only |
| 4 | The compiler's 64 MiB stack limit reaching the programs it starts | Restore the limit it found in the child, before `execve` |
| 5 | `core:path`: the target's semantics only, or both callable | The target's, as the library's portable-contract rule implies; a program that must parse the other kind is a separate need |
| 5 | Locks in `core:thread` | A futex word, which keeps the one-word, zero-initialized layout |
| 5 | The local zone | A TZif reader in Loke, and a look at whether `Year_Rule` can hold its transitions |
| 6 | Symbolizing a stack trace | Compare a vendored libbacktrace with a line-table reader of the runtime's own, by size and by what a stripped binary gives |
| 8 | The glibc a released `lokec` needs | Build on the oldest runner image still supported, and state the floor |

## Risks

- **The System V ABI** is the largest single piece, and it sits under
  everything: a wrong class corrupts a call into the runtime, not only into a
  user's C library. The C-host fixtures and `-check-layout` are its tests, and
  milestone 3 ends on them for that reason.
- **`core:thread`** has Win32 in its bodies, not behind a seam. The first step
  there is the seam, on Windows, with no behaviour change.
- **Debugger coverage** has no Linux counterpart to start from, and lldb's
  formatters are a second description of every type natvis describes.
- **WSL is not CI.** It has no hardware performance counters, so `perf.ps1`'s
  numbers there are rough, and its `/mnt/c` is not a Linux file system. CI on
  `ubuntu-latest` is the authority.
