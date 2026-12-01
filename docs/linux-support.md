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
| Debugger | lldb | Install the debugger matching the LLVM toolchain used for the debug tests |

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
| 0 | [Host port](#0-host-port) | Implemented and tested locally on Linux |
| 1 | [Linux CI and a compiling test harness](#1-linux-ci-and-a-compiling-test-harness) | Implemented and tested locally on Linux; awaiting its CI run |
| 2 | [Target boundary on Windows](#2-target-boundary-on-windows) | Implemented and checked locally on Windows; awaiting its CI run |
| 3 | [Linux objects: target, C ABI, runtime](#3-linux-objects-target-c-abi-runtime) | Implemented and tested locally on Windows and Linux; awaiting its CI run |
| 4 | [Executables](#4-executables) | Implemented and tested locally on Windows and Linux; awaiting its CI run |
| 5 | [Standard library backends](#5-standard-library-backends) | Implemented and tested locally on Windows and Linux; awaiting its CI run |
| 6 | [Debugging and stack traces](#6-debugging-and-stack-traces) | Implemented and tested locally on Linux; awaiting its CI run |
| 7 | [Numerical certification](#7-numerical-certification) | Implemented and tested locally on Linux; awaiting its CI run |
| 8 | [Tooling, release, documentation](#8-tooling-release-documentation) | Implemented and tested locally on Windows and Linux; awaiting its CI run and a release |

Two rules for running anything on Linux, which `test-all.ps1` keeps since
milestone 8:

- **Use a checkout on a Linux file system.** Under WSL, a tree on `/mnt/c` has
  Windows file semantics: a directory holding an open file cannot be renamed,
  and names compare without case. Two unit-test failures were hidden that way.
  The gate refuses such a checkout.
- **Keep the language server's test binary inside the repository.** It finds
  the bundled libraries from where it runs:
  `odin test lsp -out:lsp-tests`, from the root, as the gate runs it.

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
| Code-generation flags | `append_codegen_flags` in [emit_llvm_toolchain.odin](../src/emit_llvm_toolchain.odin) | Shares CPU and optimization flags across module, runtime and link. Clang still selects its default target and the driver suppresses triple-override warnings |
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

**Implemented** in `757af587` and `7685516e`. The compiler's own Win32 calls
(`src/subprocess`, the stack reservation) have a file per host, path identity
folds case only where the host does (`PATHS_FOLD_CASE`), and absolute paths are
found without the file system (`absolute_path`).

**Local result.** `odin test src` (251 tests) and `odin test lsp -out:lsp-tests`
(48) passed on Linux. Milestone 1 repeats both on CI.

### 1. Linux CI and a compiling test harness

Lock in milestone 0 before building on it.

- An `ubuntu-latest` job in [ci.yml](../.github/workflows/ci.yml): the Odin
  release the Windows job pins, as its Linux archive; Clang 22 and lld from
  apt.llvm.org; NASM. It builds both binaries and runs both unit suites.
- Keep `windowed_test.odin` and the Windows symlink privilege probe in
  [os_test.odin](../tests/os_test.odin) host-specific. Keep the file-link
  assertions available to both hosts for milestone 5. Give
  `lsp_test.odin`'s pipe and watchdog wrapper a Linux implementation.
- Replace the harness habits listed above; route its `filepath.abs` calls
  through one helper that does not open the path.
- Resolve the host tools (`lokec` and `loke-lsp`) separately from the names
  of artifacts produced for the target. At this stage both hosts emit Windows IR.
- `.gitignore` entries for `lokec`, `loke-lsp` and `*.o`.

**Check:** on Linux, CI runs both unit suites and the integration tests that
need no Linux target.

**Implemented.** CI's `linux` job builds both binaries and runs the three
suites. A test that links a program returns early on Linux through
`builds_executables` in [corpus_test.odin](../tests/corpus_test.odin); its 32
callers are the list milestone 4 works through. Host pieces of the harness
live in `_windows.odin` and `_linux.odin` files, and `HOST_EXE` and
`POWERSHELL` name the host's tools. The language server harness catches
`SIGPIPE` with a handler, not `SIG_IGN`, so the programs it starts keep the
default that milestone 4's decision concerns. Three compiler faults surfaced: the language
server spelled `/home/a` as `file:////home/a` and read `/c:/a` back as the
relative `c:/a`, and a runtime directory Linux
would not list was reported missing, since Odin's `stat` opens the path there.
The IR shape test assembles every module with Clang here too: it asks only
that Clang runs, not that a Windows link could.

**Local result.** Under WSL, on the native file system, the 251 compiler and
48 language server unit tests and 120 integration tests passed; the
integration run takes under a minute.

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

**Check.** On Windows, build the corpus before and after the refactor with the
same toolchain, flags and paths. Compare emitted IR byte for byte. Check the
object format, machine type, exported symbols and executable subsystem, then
run the Windows gate against its existing expected output and exit statuses.
Two builds of [m3_eval.loke](../tests/run/m3_eval.loke) with the same compiler
and output path produced different PE timestamps and executable hashes.

**Implemented.** `Target_Info` in [build_config.odin](../src/build_config.odin)
carries a name for diagnostics, the OS, architecture, endianness, C ABI,
object and debug formats, entry symbol, and executable and object
extensions. The build constants take their members and values from it;
`abi_pass` classifies by its C ABI, and the reasons `L0619` gives name it;
the entry and `L0635` take its entry symbol; NASM's `-f`, the lld that links
bitcode and the COFF scan behind `L0755` follow its object format; the
CodeView flag and natvis rules follow its debug format; `artifact_extension`
names what `-o`, a tree's tests, the layout probe and an assembled `.asm`
default to; and the runtime cache's key and directory name hold its triple.
The host is apart from it: `HOST_EXE_EXT` and the host's list separator serve
`find_on_path`, and `runs_on_host` guards running a test build and the layout
probe. Left for milestone 3: Clang still takes its default target, and
`find_clang`'s candidates and the missing-Clang hint are Windows'.

**Local result.** Every `.loke` file and package directory in the tree was
compiled with `-emit-ll` by the compiler before and after the change: 5,555
compilations in four modes (default; `-g -opt=speed -cpu=x86-64-v3`; object
for [tests/obj](../tests/obj); `-build-mode=test -g` for each directory).
Their IR, output and exit status were identical. Executables, a `-g` build, a
windowed program, a test build and objects built by both had the same headers,
machine type, subsystem, entry point and symbols, apart from timestamps.
The Windows gate passed, and on Linux the three suites still pass.

### 3. Linux objects: target, C ABI, runtime

A C host supplies `main` and performs the final link. This lets CI check
Loke's object format, runtime interface and foreign calling convention before
the compiler can link a Linux executable itself.

1. Add the native Linux x86-64 target and `-target`. Default to the host.
   Validate the host/target pair before invoking Clang or writing an artifact.
   Pass the selected triple to Clang for module, runtime and link. In the
   review, Windows Clang accepted Linux-triple IR with the current flags and
   produced x64 COFF.
2. Implement Linux toolchain discovery and `-print-toolchain` for the
   [C-host harness](../tests/corpus_test.odin). Use the reported Clang and
   flags to link the C host, Loke object and runtime. Add target selection to
   the corpus harness now. Use the shared expectation by default, a
   target-specific expectation for a differing result, and a target restriction
   for a fixture that exercises one platform. Apply this first to the IR cases.
3. Lower System V x86-64 foreign arguments and returns, including integer,
   SSE and memory classes, aggregates spanning two eightbytes, register
   exhaustion, `byval`, `sret` and C variadics. Use plain C-compatible
   records for these tests. The [runtime header](../runtime/loke_rt.h)
   defines an owning string as three words and constructs it through an
   output pointer.
4. Port runtime TLS, aligned allocation and resize, numeric-locale parsing,
   byte-vector arguments, and standard-error reporting. The driver compiles
   every runtime C file and [panic.c](../runtime/panic.c) calls the trace
   hook on every panic end. Give both `loke_rt_v1_enable_panic_trace` and
   `loke_rt_v1_panic_trace` empty Linux implementations until milestone 6.
   Select ELF64 for NASM and restrict the COFF runtime scan to Windows inputs.

**Checks on native CI**

- On both hosts, verify the object header (x86-64 ELF or x64 COFF) and the
  diagnostic for requesting the other target. A rejected pair leaves the
  requested output path untouched.
- Run the target's IR cases and [runtime header ABI check](../tests/runtime_test.odin).
  Link and execute the portable [C-host fixtures](../tests/obj) on Linux,
  including the threaded hosts ported to pthreads. Set
  `LOKE_TEST_REQUIRE_TOOLS=1` for these tests so a missing tool fails CI.
  Keep the Windows SDK fixture and Win64 alignment assertion on Windows.
- Call Clang-built C from Loke and exported Loke from C. Compare argument
  fields and return values for integer, floating-point, mixed and
  memory-class records. Pass a `{double, int64_t}` record both first and
  after six integer arguments to exercise the change from registers to
  memory. Include calls through a callback and a variadic C callee.

**Implemented.** `Target_Id` and `target_info` in
[build_config.odin](../src/build_config.odin) describe both targets, and
`-target` names one; `unsupported_target` refuses any but the host's in
`run`, before a tool runs or a file is written. Every Clang command starts
with the target's `--target`, and a link adds the target's libraries, which
`-print-toolchain` prints as `link=` lines. `abi_classify` in
[abi.odin](../src/abi.odin) classifies by the System V eightbyte rules,
counting registers so that a record that no longer fits goes to memory while
a later scalar still takes one; [emit_llvm_abi.odin](../src/emit_llvm_abi.odin)
lowers its result to `byval`, `sret`, `signext`/`zeroext` and coerced
first-class values, and classifies a variadic call's extra arguments too. The
runtime builds for Linux: `LOKE_RT_THREAD_LOCAL`, `posix_memalign` with a
copying resize, a `newlocale` numeric locale, byte `argv`, standard error
always present, and empty trace hooks. The corpus harness reads
`<case>.<target>.expected` beside a shared expectation and skips a case whose
`<case>.targets` does not list the target.

Decisions settled: the target names, the refusal and the Linux artifact names
are in [Targets](compiler-guide.md#targets); `stdcall` is rejected off Windows
([Calling conventions](design.md#calling-conventions); `L0618`); integers over
64 bits and `f16` stay rejected at the C boundary on both targets; libgcc,
Clang's default, supplies the `f16` conversions and CPU detection the runtime
needs; and an `argv` byte that is not UTF-8 becomes U+FFFD. Two pieces of
milestone 4 came with the target: the `main(argc, argv)` entry with `main` as
its reserved export name, and the `-lm -pthread` link flags. So that every
bundled package checks on Linux, milestone 5's packages got Linux arms ahead
of their backends: `core:time`'s clocks and sleep and `core:random` are real,
`core:term` reads and writes descriptors, and the rest report `Unsupported`
([milestone 5](#5-standard-library-backends) says which).

**Local result.** On Windows, the IR of 1,095 `.loke` files, by default and
with `-g -opt=speed -cpu=x86-64-v3`, was identical before and after, and the
Windows gate passed. On Linux under WSL (Ubuntu 24.04, Clang 18), the unit,
LSP and integration suites passed with `LOKE_TEST_REQUIRE_TOOLS=1`, including
the [ABI conformance fixture](../tests/obj/abi_host.c), whose Loke and
Clang-built C each call the other with every record class, in registers and
after them, through a callback and a variadic callee.

### 4. Executables

- The Linux link: `ld.lld` beside Clang for the bitcode runtime, no natvis or
  subsystem arguments, GNU and lld wording for an undefined symbol. Milestone
  3 added the `main(argc, argv)` entry, with `main` reserved, and `-lm
  -pthread`.
- Use milestone 3's toolchain discovery for the executable link. Check that
  the readiness reported by `-print-toolchain` agrees with a real build.
- Define the default output for file and directory inputs, tree tests, and
  the [layout probe](../src/emit_llvm_layout_probe.odin). The current
  [driver](../src/main.odin) uses the directory path as its stem, so simply
  dropping `.exe` would give the linker the source directory as its output.

**Checks on Linux**

- Build and run [hello.loke](../examples/hello.loke) and the
  [diamond package](../tests/pkg/diamond). Build the package once by name and
  once from inside it as `lokec .`, both without `-o`. Run the executable at
  the documented default path in each case. Check explicit `-o`, package and
  tree `-test`, and `-check-layout` on the [layout corpus](../tests/layout).
- Run the `run`, `trap` and `pkg` cases whose dependencies are available.
  Check panic messages and exit statuses now. The
  [symbolized panic trace](../tests/trap/panic_trace.expected-err) joins the
  Linux gate in milestone 6. Enable package-dependent cases as each backend lands.

**Implemented.** The link needed nothing new: milestone 3's target flags,
`ld.lld` beside Clang for the bitcode runtime and the absence of natvis and
subsystem arguments already made it, and GNU ld's "undefined reference" now
counts as a missing foreign name (`L0633`) as lld's wording does. A
directory's default executable is `<directory>.out`, by
`default_output_path` in [main.odin](../src/main.odin), for `lokec .` too; a
file's is its stem, and tree tests and the layout probe take `.test` and
`.layout` from the target's extensions. An executable's startup ignores
`SIGPIPE` ([args.c](../runtime/args.c)), and a child of the compiler gets back
the stack limit the compiler was started with
([subprocess_linux.odin](../src/subprocess/subprocess_linux.odin)). So that the
`run`, `trap` and `pkg` cases that start threads pass, `core:thread`'s Linux
arm starts pthreads, ahead of milestone 5.

The harness builds executables on both hosts. A case that needs a Windows
library, `stdcall`, the Windows `core:path` rules, a panic's stack trace, or a
backend Linux lacks lists `windows-amd64` in its `.targets`; a test that needs
a backend asks `has_backend`, and a tutorial program `not_runnable_here`. The C
runtime cases that named `legacy_stdio_definitions.lib` import `system:c` on
Linux, so they call glibc through the System V ABI.

**Local result.** On Linux under WSL (Ubuntu 24.04, Clang 18), the unit, LSP
and integration suites pass with `LOKE_TEST_REQUIRE_TOOLS=1`: 54 more `run`,
`trap` and `pkg` cases than before run, including every `parallel` and
`core:thread` one; [hello.loke](../examples/hello.loke) and the
[diamond package](../tests/pkg/diamond) build without `-o`, by name and as
`lokec .`, and run from their default paths; `-check-layout` agrees on the
[layout corpus](../tests/layout). New tests for `SIGPIPE`, the stack limit and
the default paths fail without their changes. The Windows gate passes.

### 5. Standard library backends

Until this milestone, the Linux arms milestone 3 added stood in, each where
its backend goes, behind the same private procedures as the Windows arm:
`core:fs` and `core:process` reported `Unsupported` until steps 6 and 8,
`core:term`'s raw mode `Not_A_Terminal` until step 9, and the local time zone
was UTC until step 10. The cases these stubs failed listed `windows-amd64` in
their `.targets` until the backend landed.

Port one package at a time, starting with the dependencies other backends
need. Keep each implementation behind the package's existing public contract.

1. `core:io`'s error table for `errno`, used by the OS and filesystem APIs. Done.
2. `core:os` environment, working directory and `/proc/self/exe`. Done.
3. `core:time` clocks and sleep, and `core:random` entropy from `getrandom`. Done in milestone 3.
4. `core:sync` parking and `core:math`'s system math bindings. Done; the math
   bindings needed only milestone 3's `-lm`.
5. `core:path`. Done.
6. `core:fs`, including `Directory_Reader`. Move link creation for the
   [file-link fixture](../tests/os/file_links.loke) into host-side setup so
   it can run before `core:process` is ready. On Linux CI, create real
   symlinks and run the shared checks for reading and writing through a link,
   and for removing, renaming or replacing it while preserving its target. Done.
7. `core:thread` and its pool: pthreads for threads, a futex for locks. Done.
8. `core:process`: spawn, pipes, `:` in `PATH`, no quoting. Done.
9. `core:term`: termios raw mode, keys decoded from escape sequences, the
   terminal restored on a signal. Done.
10. `core:time` zones: the local zone from the system's TZif files, without
    shipping zone data ([Named time zones](future-plans.md#named-time-zones)).
    Done.

**Done so far.** `io.from_native_code` maps `errno` by a second table with the
Windows one's codes, and `core:term`'s Linux arm uses it. `core:os` calls
glibc's `getenv`, `setenv` and `unsetenv` under the runtime's
`pthread_rwlock_t` ([cpu.c](../runtime/cpu.c)), since `setenv` may reallocate
the array `getenv` walks; the CPU dispatch check reads `LOKE_DISPATCH_CPU`
under it too, and `core:process` must take it when it reads the environment
to start a child.
`core:path` has no volumes on Linux and only `/` separates, so `lib_path`
stays a Windows case and `lib_path_posix` is its Linux counterpart. A
`sync.Once` waiter sleeps on the state word itself as a futex, so a wake
reaches only that `Once`'s waiters. `lib_process` and
`lib_environment_shrink` run on both targets, with each target's error number
and invalid path, and so does the empty-value environment test.
`core:fs` binds glibc 2.28's `statx` and `renameat2` and passes each path to
the kernel as written, so `..` after a link leaves the link's target, as for
every other Linux program; `lib_fs_posix` pins that, the Linux counterpart of
the two Windows normalization cases. A link reads as the kind it leads to,
`remove_directory` unlinks a link to a directory, a directory never replaces
another, and a rename flushes the directories it changed. The file-link
fixture gets its links from the harness on both hosts.
`core:process` forks and execs, since glibc 2.28's `posix_spawn` can neither
change directory nor close the descriptors it would pass on; the child closes
every descriptor above the standard three, resets `SIGPIPE`, and sends an
`exec` failure back through a close-on-exec pipe. `PATH` splits at `:` and
takes only executable files, environment names keep their case, and a status
is the exit code or the negated signal. `lib_child_process` runs on both
targets with a Linux expectation, `lib_child_process_posix` checks the rest,
and `lib_fs_lock` and the scratch-allocation package run on Linux too.
`core:term`'s raw mode sets termios and keeps only Ctrl+C's signal, so Ctrl+\\
and Ctrl+Z are keys as on Windows. While it lives, `SIGHUP`, `SIGINT`,
`SIGQUIT` and `SIGTERM`, where still at their default, restore the settings
and end the process with the signal again. `read_key` decodes UTF-8, control
characters, and the CSI, SS3 and Linux console sequences with xterm's
modifiers, and decides a lone Escape after 50 milliseconds. `lib_term_posix`
drives it through a pseudo-terminal it opens, and checks restoration on a
signal in a child that inherits it; [keys.loke](../examples/keys.loke), run in
a pseudo-terminal it controls, reports the keys typed and leaves the terminal
cooked after Escape and after Ctrl+C.
`core:time`'s system zone is the one `TZ` names or `/etc/localtime` holds, read
as glibc reads them. A TZif file's transitions are a history the rule
evaluation searches, and its footer TZ string becomes a year rule like
Windows', so `Year_Rule` holds the rule after the history but not the history
itself. Both readers are shared code, which `tzif_test.loke` checks on every
target; `lib_time_zone_posix` compares the system zone with glibc's
`localtime_r` for 19 zone settings from 1850 and five TZ strings from 1970,
to the second at each change.

The cases still restricted to Windows bind Windows on purpose.
`trap/thread_spawn_failure_unwind` caps memory with a job object so that
`CreateThread` fails; its Linux counterpart,
`trap/thread_spawn_failure_unwind_posix`, installs a seccomp filter that makes
`clone` and `clone3` fail with `EAGAIN`, so that `pthread_create` fails even for
root, whom a resource limit would not bind.

**Check.** Each package's `-test` and `run/lib_*` cases pass on Linux.
Build every example and run the existing driven cases. Exercise the
[interactive keys example](../examples/README.md#checking-keys-by-hand)
in a pseudo-terminal, including restoration of terminal settings on exit.

### 6. Debugging and stack traces

- DWARF where CodeView is emitted today; natvis and the WinDbg naming stay
  with the Windows target.
- lldb formatters for strings, slices, dynamic arrays, maps and unions, the
  counterpart of the natvis rules.
- Implement the two Linux trace hooks introduced in milestone 3. Recover
  frames from the unwinder and names, source lines and inline calls from DWARF.

**Check.** Install lldb on Linux CI and read the same values that
`a_debugger_shows_values` reads through cdb. Enable `trap/panic_trace` on
Linux with the shared expected stderr. Check the frame order and source
lines at every optimization level, including the inlined calls.

**Implemented.** The trace hooks: `backtrace` gives the frames, and the
runtime reads names, lines and inlined calls from the executable's DWARF
itself ([A panic trace reads DWARF itself on
Linux](comments.md#a-panic-trace-reads-dwarf-itself-on-linux)).
`trap/panic_trace` runs on Linux with the shared expected stderr, and gave it
at every optimization level locally. Across packages and on a spawned thread,
its frames matched gdb's backtrace; a stripped executable prints the report
alone.
The lldb formatters, [loke.py](../editors/lldb/loke.py), show strings,
slices, dynamic arrays, maps, `dyn` values and unions from the type names
`-g` gives, so one script serves every build
([lldb's formatters are one script for every
build](comments.md#lldbs-formatters-are-one-script-for-every-build)). For
unions, `-g` now names the payload `<name>$payload` and makes the tag an
enumeration of the variants, `<name>$variant`, which a niche union keeps as a
type of its own. `lldb_shows_values` reads through lldb the values
`a_debugger_shows_values` reads through cdb, and a slice, a dynamic array and
both kinds of union besides; CI installs lldb with Clang.

### 7. Numerical certification

As [More platforms](future-plans.md#more-platforms) requires of each target:
`core:math/repro`'s corpus, the oracle, and the hashes of
[lockstep.loke](../examples/lockstep.loke) pass on Linux, and a test records
the floating-point environment a new process and a new thread are given
(MXCSR's rounding, FTZ and DAZ). The kernels are Loke's own, never glibc's.

**Check:** all pass in CI; Linux x86-64 is listed as certified.

**Implemented.** Nothing in the compiler, runtime or `core:math/repro` needed
to change: the package's kernels and `math.fma`'s fallback are Loke code, and
`math.sqrt` is the instruction. The checks already ran in the Linux job's
integration step, but only at the default optimization level and without
`LOKE_TEST_REQUIRE_TOOLS`, so a runner without `x86-64-v3` or `llvm-objdump`
would have skipped their CPU levels quietly. A CI step, *Numerical
certification*, reruns the oracle comparison, the CPU-level corpus, the
dispatched copies, the object-code check, the examples and the run corpus at
each optimization level with the variable set. Linux starts a process in the
default environment at `exec` and gives a thread its creator's
([The floating-point environment is
fixed](comments.md#the-floating-point-environment-is-fixed)), so no startup
setup was added; [float_environment.loke](../tests/run/float_environment.loke)
records it on both targets, at baseline, `x86-64-v2` and `x86-64-v3` as one
of the CPU-level cases, and now raises underflow too, the one masked
exception it did not reach. [`core:math/repro`](standard-library.md#coremathrepro)
lists Linux x86-64 as passing locally; once the step passes in CI, that
listing and this milestone's status say certified.

**Local result.** On Linux under WSL (Ubuntu 24.04, Clang 22), with
`LOKE_TEST_REQUIRE_TOOLS=1`, the oracle's own tests, the repro tests, the
CPU-level, dispatch and object-code tests, the examples (with
[lockstep.loke](../examples/lockstep.loke)'s hashes) and the run corpus passed
by default and at each of the four optimization levels, and
`float_environment` gave its expected output at `x86-64-v2` and `x86-64-v3`
in the CPU-level test.
The exhaustive `f32` comparison (`LOKE_TEST_EXHAUSTIVE=1`) passed in 15
minutes on six cores. On Windows, `float_environment` gives the same output.

### 8. Tooling, release, documentation

- `test-all.ps1`, `bundle.ps1`, `check-citations.ps1` and `perf.ps1` run under
  `pwsh` on Linux; `perf.ps1` reads peak memory another way.
- CI runs `-Full -RequireTools` on Linux, with the Windows-only tests gated
  so the flag keeps its meaning; it replaces milestone 7's numerical step.
- The [release checklist](releasing.md#release-checklist) runs `-Exhaustive`
  on each certified target.
- Package `loke-vX.Y.Z-linux-amd64` with executable permissions preserved.
  In a fresh runner at the documented glibc floor, unpack the release, start
  the bundled language server and compile and run a file and a multi-package
  program from outside any checkout. Publish after both native bundles pass.
- `readme.md`, [compiler-guide.md](compiler-guide.md) and tutorials 01, 02
  and 13 gain their Linux counterparts; `.vscode/tasks.json` too.
- [releasing.md](releasing.md) states the supported platforms.

**Check:** the completion check of
[More platforms](future-plans.md#more-platforms): the shared suites pass in CI
with explicit platform differences in place of blanket skips, and debugging
and installed-bundle smoke tests pass.

**Implemented.** The scripts name the host's binaries, `lokec` and `loke-lsp`
on Linux. `test-all.ps1` writes the language server's test binary to
`lsp-tests` and refuses a WSL checkout under `/mnt`, keeping the
[two rules](#where-the-port-stands); `check-citations.ps1`'s doc-comment rule
matches either separator; `bundle.ps1` copies the host's binaries, whose
executable bit the copy keeps; and `perf.ps1` runs each program under GNU time
for its peak resident set, since .NET's own wait takes an exited child's, and
reads the language server's high-water mark from `/proc` before it shuts
down. CI's Linux job is now `pwsh ./test-all.ps1 -Full -RequireTools`, which
replaces milestone 7's step; no test needed new gating, since milestones 1 to
6 had already given each Windows-only check its `.targets` or host test.
[release.yml](../.github/workflows/release.yml) builds
`loke-vX.Y.Z-linux-amd64.tar.gz` on Ubuntu 22.04, installs it on a fresh
Ubuntu 22.04 runner with Clang 18 and lld from apt.llvm.org, checks its
documents' links, starts its language server, builds and runs `hello.loke`
and a two-package program from outside a checkout, and publishes only after
both platforms' bundles pass. The readme, the compiler guide, tutorials 01,
02 and 13 and `.vscode/tasks.json` cover Linux; tutorial 13 imports `system:c`
there, so the tutorial harness's Linux skip is gone.
[Supported platforms](releasing.md#supported-platforms) states the platforms
and the glibc floor, and the release checklist runs `-Exhaustive` on each.

**Local result.** On Linux under WSL (Ubuntu 24.04, Clang 22, PowerShell 7.7),
`pwsh ./test-all.ps1 -Full -RequireTools` passed in 19 minutes on six cores;
the tutorials then ran with no program skipped. A bundle staged by
`bundle.ps1`, packed with `tar` and unpacked elsewhere kept its executable
bits, passed `bundle.ps1 -Check`, and from outside the checkout built and ran
`hello.loke` and a two-package program by its default `app.out`.
`perf.ps1 -Repeat 1` measured every program and the language server. The
release workflow itself, on Ubuntu 22.04 with Clang 18, runs only at a tag.
On Windows, `.\test-all.ps1` passed with the changed scripts and tutorials.

## Decisions to make

Each is needed by the milestone named, and carries a recommendation, not a
ruling. A settled one is written where it belongs: language rules in
[design.md](design.md), compiler behaviour in
[compiler-guide.md](compiler-guide.md), the reason in
[comments.md](comments.md).

None is open. The last, the glibc a released `lokec` needs, was settled in
milestone 8: the bundle is built on Ubuntu 22.04, and
[Supported platforms](releasing.md#supported-platforms) states glibc 2.35 as
the floor.

## Risks

- **The System V ABI** can give a record the right size and field offsets
  while placing its arguments in the wrong registers. Milestone 3 checks
  calls against independently compiled C. Milestone 4 checks in-memory
  layout with the executable probe.
- **`core:thread`** has Win32 in its bodies, not behind a seam. The first step
  there is the seam, on Windows, with no behaviour change.
- **Debugger coverage** has no Linux counterpart to start from, and lldb's
  formatters are a second description of every type natvis describes.
- **Host filesystem behaviour.** A successful run on a Windows-mounted WSL
  checkout can hide differences in path identity and renaming open files.
  Run the Linux CI gate on its native filesystem.
