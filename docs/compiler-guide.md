# Compiler guide

This is the command-line reference for `lokec`. Start with
[Getting started](../tutorials/01-getting-started.md) for installation and a first
program, or [Building from source](../readme.md#building-from-source) to build the
compiler. The commands below use PowerShell on Windows from the repository
root; examples under `tests/` require a source checkout. On Linux, run them in
a POSIX shell as `./lokec`, with `/` for the backslash and without `.exe`: an
executable has no extension, and a directory's is `<directory>.out` (see
[Targets](#targets)).

- [Inputs and output paths](#inputs-and-output-paths)
- [Common options](#common-options)
- [Targets](#targets)
- [Build configuration](#build-configuration)
- [Import collections](#import-collections)
- [Projects](#projects)
- [Interface files](#interface-files)
- [Running tests](#running-tests)
- [Default allocator and logger](#default-allocator-and-logger)
- [Inspecting a compilation](#inspecting-a-compilation)
- [Build times](#build-times)
- [Building an object for a C host](#building-an-object-for-a-c-host)
- [Language server](#language-server)
- [Toolchain troubleshooting](#toolchain-troubleshooting)

## Inputs and output paths

```text
lokec <file.loke | directory | directory/...> [options]
```

Each invocation accepts one root input:

- A **file** compiles that file as the root package, plus its imports. Other
  `.loke` files beside it are not automatically included in the root package.
- A **directory** compiles all `.loke` files directly inside it as one package,
  plus its imports. It does not recursively compile every subdirectory.
- A **tree**, a directory followed by `/...` or `\...`, names each package in
  that directory and below it. `-test`, `-fmt`, `-migrate`, and `-api` take
  one; see [Trees](#trees).

Executable builds require a root package named `main` with a `main` procedure
that takes no parameters. It may return nothing, an `i32` exit status, or a
fallible result such as `Status(E)`, whose failure is reported after cleanup
with exit status 1; see
[Program entry and exit](design.md#program-entry-and-exit). For a multi-file
package, pass its directory:

```powershell
.\lokec.exe tests\pkg\diamond -o diamond.exe
```

Use `-o <path>` to choose an output location. Without it, `examples\hello.loke`
produces `examples\hello.exe`, and `tests\pkg\diamond` produces
`tests\pkg\diamond.exe`. Object builds use `.obj` instead; other targets'
extensions are in [Targets](#targets). A Linux executable has none, so a
directory's or an extensionless file's takes `.out`: `hello` produces
`hello.out`. No build replaces its input: a source named like its
artifact or like a file the build may write beside it, such as `hello.exe` or
`hello.ll`, needs an `-o` of another name or directory. Create the
destination directory first if it does not exist, and quote paths containing
spaces. Other files at the selected path can be overwritten.

A `.loke` file of the directory that cannot be read, or a directory that cannot
be listed, is an error, and no build leaves it out. On Windows a path may be longer
than the 260 characters of `MAX_PATH`, whatever the system's `LongPathsEnabled`
setting; the programs a build runs, such as clang, have limits of their own.

Compile examples individually: `examples/` contains separate programs, not one
multi-file package. [Examples](../examples/README.md) describes each one.
`greeting.loke` writes `greetings.txt` in the working directory; `keys.loke`
requires a real console and exits on Escape.

Program arguments go to the built executable:

```powershell
.\lokec.exe tests\os\args.loke -o args.exe
if ($LASTEXITCODE -eq 0) { .\args.exe first "two words" }
```

### Trees

A directory followed by `/...` or `\...` names a tree of packages: that
directory and each directory below it that directly holds a `.loke` file. A
directory whose name begins with `.` or `_` is skipped, with everything below
it, so a project can keep packages that are meant not to compile under a `_`
directory, and a link to a directory is not followed. `...` alone names the
working directory's tree. The packages are taken in turn, a directory before
those below it and the directories in one by name. A tree with no package at
all is an error. A directory that cannot be read is reported on standard error
and makes the exit status 1, and the rest of the tree is still taken.

These actions take a tree, and every other takes a file or one directory:

- `-test`, and `-build-mode=test`, build and test each package; see
  [Testing a tree](#testing-a-tree).
- `-fmt`, `-fmt-check`, `-migrate`, and `-migrate-check` take the `.loke` files
  of each package, as they take one directory's.
- `-api` and `-api-check` check each package as the root of a compilation of
  its own, and write or compare that package's [interface
  file](#interface-files) alone. A package that others of the tree import is
  therefore written, or listed as stale, once. One that does not compile is
  reported, the exit status is 1, and the rest are still taken.

```powershell
.\lokec.exe ... -fmt-check
.\lokec.exe core\... -api-check
```

## Common options

| Option | Purpose and default |
| --- | --- |
| `-o <path>` | Set the executable or object output path. Defaults to the input path with the [target's](#targets) extension: `.exe`, `.obj`, or, for a test build, `.test.exe` on Windows, and none, `.o`, or `.test` on Linux, where a directory's executable, which would otherwise be the directory itself, is `<directory>.out`. With a tree input, it names a directory; see [Testing a tree](#testing-a-tree). |
| `-check` | Report the program's errors and warnings and stop, with nothing built and no toolchain needed. A `package main` needs its `main`; any other package is checked as the library it is. With `-test`, the program is checked as its test build. |
| `-test` | Build the root package's tests and run each in its own process, or do so for each package of a tree; see [Running tests](#running-tests). |
| `-test-jobs=N` | With `-test`, run up to `N` tests at once. Default: one for each logical processor; see [Running tests at once](#running-tests-at-once). |
| `-opt=<mode>` | Set optimization: `none` (default), `minimal`, `size`, `speed`, or `aggressive`. These map to Clang `-O0`, `-O1`, `-Os`, `-O2`, and `-O3`; `speed` also unswitches loops, as `-O3` does, so that a checked index whose test does not vary in a loop does not hold the loop back. Above `none`, when the LLVM linker is installed beside Clang, `lld-link.exe` as Windows' LLVM installer does or `ld.lld` from Linux's lld package, the runtime is linked as bitcode and optimized with the program; `-print-toolchain` reports this as `lto=yes`. |
| `-target=<name>` | Name the platform to build for: `windows-amd64` or `linux-amd64`. Default: the host's own, the only one supported; see [Targets](#targets). |
| `-cpu=<level>` | Set the instruction set the build may use: `x86-64` (default), `x86-64-v2`, or `x86-64-v3`; see [CPU levels](#cpu-levels). |
| `-panic=unwind\|abort` | Select whether a panic runs registered cleanup before termination. Default: `unwind`. |
| `-define:NAME=VALUE` | Supply a project-wide `build_config` value. Repeat for different names. |
| `-collection name=path` | Map an import prefix to a directory; `-collection:name=path` is the same. Repeat for different prefixes. |
| `-copy-cost=N` | Warn about copies that may allocate, and about copies of at least `N` inline bytes. Default: `512`; use `-copy-cost=off` to disable both. See [Copy-cost diagnostics](#copy-cost-diagnostics). |
| `-build-mode=exe\|obj\|test` | Produce an executable (default), one relocatable object, or a test executable without running it. |
| `-runtime=<dir>` | Override the C runtime source directory, normally `runtime/` beside the compiler. |
| `-log-level=debug\|info\|warning\|error\|off` | Set the compiled `LOKE_LOG_LEVEL` used by `core:log`. Default: `debug`. |
| `-fmt`, `-fmt-check` | Rewrite a file, a directory's `.loke` files, or those of each package of a [tree](#trees), in the canonical layout (see [Formatting](comments.md#formatting)); `-fmt-check` only lists the files that would change and exits 1 if there are any. Only whitespace changes. |
| `-migrate`, `-migrate-check` | Rewrite spellings an earlier release accepted, in a file, a directory's `.loke` files, or those of each package of a [tree](#trees), leaving everything else as written; `-migrate-check` only lists the files that would change and exits 1 if there are any. It moves a record's attributes to its [declaration](design.md#attributes) and a mutable slice's `mut` into its [brackets](design.md#slices), and refuses a record that has no declaration or a comment it cannot carry with the attributes. |
| `-doc` | Print the package's public API as Markdown and stop: the [doc comments](design.md#doc-comments) of its `package` clauses, then each public declaration's signature and public struct field, with its doc comment, then a page for each package of the project it imports. A doc comment is a `///` line or a `/** */` block; other comments are not shown. A standard-library directory works too: `lokec core\strings -doc`. |
| `-api`, `-api-check` | Write the [interface file](#interface-files) `api.loki` in the directory of the root package and of each package of the project it imports, and stop; `-api-check` writes nothing, lists the interface files `-api` would change, and exits 1 if there are any. The input must be a directory, or a [tree](#trees), where each package answers for its own file. |
| `-g` | Emit debug information at any `-opt` level: procedures, local variables, `static` and `thread_local` ones included, file-scope variables, named with their package's key as procedures are (`core:log.selected`), and their types, and a line for each statement, loop update, and block's closing `}`. A union's tag is an enumeration of its variants, so a debugger names the active one. On Linux it is DWARF, in the executable, and lldb shows a string's text, a slice's and a dynamic array's elements, a map's entries, the value a `dyn` points at, and a union's active variant through the formatters in `editors/lldb/loke.py` (see [Targets](#targets)). On Windows it is CodeView: an executable gets a `.pdb` beside it, carrying natvis rules that show a string's text, a map's entries, and the value a `dyn` points at in Visual Studio and WinDbg. On either, a panic prints the Loke call stack after its report, newest call first, with each inlined call as a frame of its own; a stripped Linux executable has no DWARF left to read, and prints the report alone. |
| `-debug` | Set `LOKE_DEBUG` to `true`, and check each call to a foreign procedure, or through a procedure value with a foreign calling convention: one that returns with the [floating-point environment](design.md#floating-point-operators) changed panics, naming the procedure. It does not imply `-g`, and `-g` does not imply it. |

Under `-g`, 128-bit integers and enums are shown as two unsigned 64-bit fields,
`low` and `high`. Signed values use two's complement; this avoids CodeView's
64-bit enumerator limit. A procedure the program never reaches is not compiled,
so a debugger can neither break in it nor call it.

On Windows, CDB can report missing type information for an `f16` even
when the [PDB records its type](comments.md#keeping-the-debug-type-of-f16).

For an optimized executable:

```powershell
.\lokec.exe examples\word_frequency.loke -opt=speed -o word_frequency.exe
```

## Targets

A build is for one target, which `-target` names; without it, the target is
the host's own. Only the host's own is supported: `lokec` builds for Windows
x64 on Windows and for Linux x86-64 on Linux, and refuses another pair before
it runs any tool or writes any file, leaving the `-o` path as it was:

```text
error: cannot build for `linux-amd64` on this windows-amd64 host: a build is only for the host's own target, `windows-amd64`
```

| `-target` | Windows x64: `windows-amd64` | Linux x86-64: `linux-amd64` |
| --- | --- | --- |
| `LOKE_OS` | `.Windows` | `.Linux` |
| Clang target | `x86_64-pc-windows-msvc` | `x86_64-pc-linux-gnu` |
| C ABI | Win64 | System V x86-64 |
| Entry | `wmain`, with UTF-16 arguments | `main`, with the bytes the process was given |
| Executable, object, test build | `.exe`, `.obj`, `.test.exe` | no extension (`.out` for a directory's or an extensionless file's), `.o`, `.test` |
| C runtime | Microsoft's static one; see [C runtime](#c-runtime) | glibc, linked dynamically |
| `-g` | CodeView in a `.pdb`, with natvis rules | DWARF 5, in the executable, with lldb formatters beside the compiler |
| Calling conventions | `c` and `stdcall`, which lower alike | `c`; `stdcall` is an error |

On Linux an executable ignores `SIGPIPE`, so a write to a closed pipe is an
error the program sees, as on Windows, and a program `lokec` starts, a test
build or the layout probe, gets the stack limit `lokec` was started with,
not the larger one it sets itself. `lokec` asks for 64 MiB; under a hard limit
(`ulimit -H -s`) below 32 MiB it accepts less deeply nested source, and `L0222`
says what the limit is.

The lldb formatters are a Python script the release ships, not part of a
program: load them with `command script import <loke>/editors/lldb/loke.py`, or
put that line in `~/.lldbinit`. Without them lldb shows a string, a map or a
`dyn` as the record that holds it.

Linux is a target in progress ([Linux support plan](linux-support.md)).

## Copy-cost diagnostics

`-copy-cost` warns about costly copies of aggregates and managed owners. The
warnings are not part of the language: a program means the same with them on
or off. They cover every copy [the ownership
rule](design.md#value-semantics-and-the-ownership-rule) makes: bindings,
assignments, argument copies, those of a declared
[operator](design.md#operator-declarations)'s operands, returns, place operands and fallbacks of
[`or_else` or `or_return`](design.md#operator-ownership), [aggregate
literal](design.md#struct-literals) elements, [variant](design.md#unions)
payloads, [container insertion](design.md#container-insertion), variadic pack
elements, and [`copied()`](design.md#iteration-adapters) calls.

A warning names what a copy costs. A copy that may allocate (of a container, of
a record with a [`hook(copy)`](design.md#lifecycle-hooks-and-resource-types), or
of anything holding one) reports as a clone whatever its inline size, since its
inline bytes say nothing of what it duplicates. A copy that retains storage, of
a [`string`](design.md#string-type) or [`Shared(T)`](design.md#shared-ownership),
is not costly. Any other copy is measured by the inline bytes it duplicates. A
copy that [last-use transfer](design.md#last-use-transfer) makes a move is not
reported, an operand that a
[returned construction](design.md#returned-constructions) transfers is not a
copy, and a written `clone()` is not reported either, since it states that the
copy is intended. So does an [index range](design.md#fixed-arrays) of several
slots in an array literal, which is written to copy its value into each.

A warning about an owned local that an argument in a returned value copies, as
`return box(list);` does, suggests `box(move(list))` where that is legal: nothing
reads the local afterwards, a [deferred statement](design.md#defer-statement)
included, nothing may still borrow it, and the procedure has no allocator of its
own that may back it.

Converting an operand to a destination type is not itself a copy:
`fmt.print(count)` views an `int` as a borrowing `dyn fmt.Formattable`,
duplicating nothing. Ordinary `value: T` parameters borrow managed owners for
the call and are not copies either. Nor is an [iteration
adapter](design.md#iteration-adapters)'s copy of its source when a `foreach` is
written directly over the adapter.

## CPU levels

`-cpu` selects one of the standard x86-64 microarchitecture levels. Each adds
to the one before it:

| Level | The processor needs |
| --- | --- |
| `x86-64` | SSE2, which every 64-bit x86 processor has. The default. |
| `x86-64-v2` | SSE3, SSSE3, SSE4.1, SSE4.2, POPCNT, CMPXCHG16B, and LAHF/SAHF |
| `x86-64-v3` | AVX, AVX2, BMI1, BMI2, F16C, FMA, LZCNT, and MOVBE, with an operating system that saves the AVX registers |

The level reaches Clang as `-march` for the generated module and the runtime
alike, and the runtime's [prebuilt objects](compiler-architecture.md#runtime-and-library-boundary)
are kept per level. A level changes speed, never results: `a*b + c` is not
fused at any level ([Floating-point operators](design.md#floating-point-operators)),
since every Clang command also passes `-ffp-contract=off`. At `x86-64-v3`,
`math.fma` is a single instruction, with the result the integer arithmetic of
the other levels computes; a constant `math.fma` has that result too.
`math.fma_is_instruction()` is then true, and `core:math/repro` takes its
exact products from the instruction, with the same results.

A procedure marked [`@(cpu_dispatch="x86-64-v3")`](design.md#cpu_dispatchstring)
also has a copy for that level in a build for a lower one, which its calls run
where the processor has the level. `core:math/repro`'s `f64` functions are
marked, so a baseline executable runs them with the FMA instruction on a
processor with `x86-64-v3`, most of the way to a `x86-64-v3` build's speed,
with the same results either way. The answer for each level is cached on the
first call, and threads making the first call together may each ask. Setting the environment variable `LOKE_DISPATCH_CPU` to a level caps
the copies that run at that level, and a value naming no level runs none, so
a test can take the other path on any processor:

```powershell
$env:LOKE_DISPATCH_CPU = "x86-64"
```

A program built for a level runs only on a processor that has it. An
executable built above `x86-64` therefore checks the processor before any
other code runs: its entry is baseline code whose first act is the check. On a
processor without the level it writes, for example,

```text
loke: this processor does not support x86-64-v3, which the program was built for
```

to standard error and exits with status 3. A program for distribution to
machines you do not control is usually built for `x86-64`; `x86-64-v2` costs
almost nothing on current hardware.

An [object build](#building-an-object-for-a-c-host) has no entry, so above
`x86-64` it carries a baseline static constructor that makes the same check,
which the host's C runtime runs during its startup: before the host's `main`,
or while a DLL loads. A host's own static constructor that calls an
export may run first, so it checks for itself. The runtime exports
`int32_t loke_rt_v1_cpu_supports(int32_t level)` and
`void loke_rt_v1_require_cpu(int32_t level)`, with `level` 0, 1, or 2 for the
three levels in order; the second reports and exits as the executable does.
`int32_t loke_rt_v1_cpu_dispatch(int32_t level)` is the first with
`LOKE_DISPATCH_CPU` applied, which dispatched procedures ask. All three are
baseline code, so a host may call them before anything else, for
example to choose between a baseline and a `x86-64-v3` build of a DLL before
loading one. The host also compiles the runtime sources for the object's
level: `-print-toolchain -cpu=<level>` prints the `-march` and
`-ffp-contract=off` flags with the rest.

## Build configuration

`-define` supplies values read by `build_config(NAME, default)` in source; it is
not a textual macro. Values are parsed as `true`/`false`, integers, or otherwise
strings. A name may be defined only once per invocation, and is an identifier
that is not a reserved [keyword](grammar.md#keywords), since `build_config`
could not name one; a contextual keyword such as `where` is a name. Quote the whole option
when its value contains spaces, for example `'-define:APP_NAME=My App'`.

The compile-time example uses `build_config(SIEVE_LIMIT, 50)`:

```powershell
.\lokec.exe examples\compile_time.loke -define:SIEVE_LIMIT=200 -o compile_time.exe
if ($LASTEXITCODE -eq 0) { .\compile_time.exe }
```

## Import collections

`base:` and `core:` resolve to directories beside `lokec.exe` automatically.
Ordinary use of the bundled library needs no collection flags. For example,
`import "core:fmt";` resolves to the `fmt/` package inside that `core/` directory.

An explicit collection replaces the default for that prefix. This command uses
the repository's `core/` explicitly:

```powershell
.\lokec.exe examples\hello.loke -collection core=core -o hello.exe
```

Custom collections use the same form: `-collection vendor=path\to\packages`
lets source import `"vendor:package_name"`. Collection paths supplied on the
command line are relative to the shell's working directory; relative imports
in source, package and [foreign](design.md#foreign-system) imports alike, are
resolved from the importing file's directory.

A collection may name a directory inside another's. A package there is one
package whichever prefix imports it, and diagnostics and documentation name it
by `base:` or `core:` if its directory is under one of those roots, else by the
collection with the innermost root.

## Projects

A `loke.project` file names the directories a program's collections come from,
so a build needs no `-collection` flags. `lokec` reads the nearest one at or
above its input:

```text
# Each line: require <name> <path>. The path is relative to this file.
require shapes ../shapes
require json vendor/json
```

Source then imports `"shapes:area"` as if `-collection shapes=../shapes` had
been passed. A dependency's own `loke.project` is read too, and one name must
name one directory across all of them: two manifests requiring one name as
different directories is `L0399`. A `-collection` for a name replaces every
manifest's directory for it, which is how a dependency is patched or vendored.
Moving or vendoring a dependency that only this manifest requires changes one
line here and no source. Replacing one that another manifest also requires,
as `require json vendor/json` above when `../shapes/loke.project` still says
`require json ../json`, needs the `-collection` as well, since the manifests
alone conflict:

```powershell
.\lokec.exe app -collection json=app\vendor\json -o app.exe
```

`base` and `core` cannot appear in a manifest; they default to the bundled
library, but an explicit `-collection` can override either. Dependencies are
local directories for now ([open-questions.md "Package and import versioning"](open-questions.md#package-and-import-versioning)).

## Interface files

A package's interface file, `api.loki`, is its public API as Loke source: what
an importer can name, each declaration after its
[doc comment](design.md#doc-comments), without bodies. Every comment in the
file is for the package's users, so a doc comment of one line is written `//`
and a longer one as a `/* */` block; one whose text contains `/*` or `*/`
stays in `//` lines. It is generated from the package and checked in beside its `.loke` files, so it
shows up in a directory listing, a search, and a code review. To use a
package, read its `api.loki`; read its source only to change it.

```powershell
.\lokec.exe shapes -api          # write shapes\api.loki, and one per project package
.\lokec.exe shapes -api-check    # list the stale ones, and exit 1 if there are any
```

A name the compiler supplies to a bundled package, such as `mem.Arena` or
`unsafe.transmute`, is declared in the package's source with
[`@(intrinsic)`](design.md#intrinsic), so its interface file and `-doc` show it
like any other declaration.

Every package in `core/` and `base/` has one, and the test suite runs
`-api-check` on each, so a change to a bundled package's public API shows up
as a diff of its `api.loki` in the same commit. A project can run
`-api-check` in its own build the same way, on a [tree](#trees) to cover every
package it holds: `lokec src\... -api-check`.

The file holds, in order:

- a comment saying it is generated, then the doc comments of the package's
  `package` clauses, file by file, and the `package` clause;
- an import for each package the written declarations and conditions name,
  except one written inside a `when`, which stays in its branch;
- each public declaration, in the order of the package's file names and then
  of the source. A procedure is its signature with a `---` body; a struct
  shows its public fields and says when it has others; anything else is shown
  as written. Of the comments, only doc comments are kept;
- the public members of an `impl`, in an `impl` block;
- a file-scope `when` with its condition as written, and every branch that
  holds something shown, so the file is the same on every target. `-doc`
  shows only the branch taken.

A private declaration is shown too once a shown one names it, after a comment
saying it is private: a type that a public procedure returns or a public field
has, and the members of its `impl`; a procedure that a public overload group
gathers; a constant in a default value; and whatever those name in turn. An
importer cannot name such a declaration, but does reach it. Apart from a
group's members and values, naming one is also the warning `L0740`
([Private names in public declarations](design.md#private-names-in-public-declarations)).
A name is followed
to the declaration the checker resolved it to, so a parameter spelled like a
private type does not reach the type, and a private alias reaches the type it
names. In syntax the checker never resolved, an untaken `when` branch or a
generic template, a name a parameter or `$` name binds still means that
binding, so the file is the same with and without `-debug`. There a name means
a declaration in its own branch, or outside it, never one in a branch the
same `when` chooses instead, and an `impl` block is on the type its subject
names there. A member selected through its type, as `Boxed.DEFAULT` or
`Box(T).Hidden`, and a constant in `@(align=N)` are followed too. `-doc`
follows only what its taken branches name. Tests and variables are never
shown.

A public member of a foreign block is shown as a plain declaration, with the
block's calling convention written into its signature, `"c"` unless its
`default_calling_convention` says otherwise, and the block's
`require_results` among its attributes. A raw string holding a carriage
return is written as an escaped string, which keeps it where the file's line
ends would not. `-api` checks the packages as
[`-doc`](#common-options) does, so a `package main` needs no `main`.

The file is valid Loke that [`-fmt`](#common-options) leaves unchanged, but no
compilation reads it: the `.loke` files stay the only source of the package,
and the `.loki` extension keeps the file out of it. `-api-check` compares the
text without carriage returns, so a checkout that turned its line ends into
CRLF does not make it stale.

### Inferred lines

Some of what a caller needs to know is in no signature: the compiler infers
whether a result borrows an argument and which allocator backs it (its
[result contract](design.md#procedure-result-contracts)), and whether a call
writes package state (its [write effect](design.md#global-write-effects)).
The interface file says so in `// inferred:` lines above a public procedure,
after its doc comment, one fact a line, and writes none when there is nothing
to say:

```loke
// The part of `text` after its first byte.
// inferred: result borrows `text`
rest :: proc(text: string_view) -> string_view ---;

// inferred: result is backed by `allocator`
filled :: proc(count: int, allocator: Allocator = mem.default_allocator()) -> [dynamic]int ---;

// inferred: writes package state
// inferred: writes state of `core:log`
record :: proc(n: int) ---;
```

| Line | Meaning |
| --- | --- |
| ``result borrows `text` `` | The result may view or point into what the argument names, so the argument outlives it. A path, as `pair.left`, names the public field of a record argument it borrows through; the others are free. A path stops before a private field, which an importer cannot name, so a borrow through one reads as a borrow of the record holding it. |
| ``result borrows through `list` `` | The result may be a borrow that the storage the argument names holds, as a view stored in the record a pointer leads to, and not a borrow of that storage. |
| ``result is backed by `allocator` `` | Storage the result owns, or views, comes from that allocator. For an argument that is no allocator handle, the line reads ``the allocator of `list` ``: the one that argument's storage uses. The compiler tells only the first 64 parameters apart, so for a later one it reads `the allocator of a parameter`. |
| `result borrows package state` | The result may point into a variable of the procedure's own package; ``state of `core:log` `` names another package's. |
| `writes package state` | A call may write a variable of the procedure's own package, itself or through what it calls; ``state of `core:log` `` names another package's. |

A parameter gets one line, its strongest: an allocator handle that backs the
result is not also listed as borrowed, and an argument the result borrows is
not also listed for its allocator. The receiver is the parameter `self`.

Three things get no line. A generic procedure has a contract for each
instantiation, not one. What a procedure value or `dyn` view handed to the
procedure writes is the caller's to know, so only state of the procedure's own
package and of the packages it imports is named. And code a `when` selects is
checked for one target, and the file is every target's, so the lines leave out:

- a procedure or variable declared inside a file-scope `when`, and whatever
  another procedure takes from one by calling, returning, or writing it;
- a procedure with a `when` statement that asks for the target: its condition
  names `LOKE_OS`, `LOKE_ARCH`, `LOKE_ENDIAN`, a declaration inside a
  file-scope `when`, or a constant computed from one of them.

The lines are therefore the same whichever program the package is checked in,
and for whichever target. No line does not say that there is nothing to know:
`os.working_directory` calls a procedure each platform has its own of, and its
doc comment says which allocator its result uses.

The lines report what the compiler found in this version of the body. They
are not part of the signature, and editing a body can change them; a release
names a changed line of a bundled package among its
[upgrade notes](releasing.md#upgrade-notes) as a possible break.

## Running tests

`-test` builds the root package's [test procedures](design.md#test-procedures)
into a test executable, then runs each test in a process of its own, so a panic
ends only its test. The package need not be `main`:

```powershell
.\lokec.exe tests\test\outcomes.loke -test
```

```text
ok   parses_a_digit
FAIL returns_its_failure (tests/test/outcomes.loke:21:1)
     error: Not_A_Digit
ok   prints_and_passes
FAIL fails_an_assert (tests/test/outcomes.loke:31:1)
     shown before the assert
     loke: panic: assertion failed
     loke: panicked
...
3 passed, 3 failed
```

A passing test's output is hidden; a failing one's standard output and then
standard error follow its name and declaration. `lokec` exits 1 when a test
fails, and 2 when the executable cannot be run. Only the root package's tests
run; to test an imported package, pass its directory, or
[test a tree](#testing-a-tree).

The executable is written to `-o`, by default the input path with `.test.exe`,
and stays there. Run it with a test's name to repeat that test alone, under a
debugger or with `-g` for a panic's call stack, or with no argument to run every
test until the first failure. `-build-mode=test` builds it without running it.

### Running tests at once

The tests of a package run several at once, one for each logical processor.
`-test-jobs=N` sets another limit, and `-test-jobs=1` runs one test after another,
in order. The report is the same at any setting: each test is reported whole, in
the order of the package's file names and then source order, as soon as it and
every test before it has ended. If a run stands still, the first test
that is not listed yet is the one it is waiting for.

The tests of a package share its files. Two that write the same one, or that use the same
directory or port, may fail when they run at once, and seldom do so twice in the same
way. Give each test a name of its own for what it writes. Where that cannot be done,
mark each of those that share something [`@(test=alone)`](design.md#test), which
runs before the others and beside none, or pass `-test-jobs=1` for the whole package.
A test that fails only sometimes, and passes with `-test-jobs=1`, points to such a
pair.

The limit is that of one `lokec`. A script that starts several gives each its share
of the processors.

Ending `lokec`, with Ctrl+C or in any other way, ends the tests it is running.

### Testing a tree

`-test` takes each package of a [tree](#trees) in turn as the root of a
compilation of its own, as if it had been given alone:

```powershell
.\lokec.exe core\... -test
```

```text
core/slice
ok   forced_fallback_selects_among_duplicates
ok   forced_fallback_selects_among_equal_keys
2 passed, 0 failed

core/time
ok   eu_offsets_change_at_one_utc
...
13 passed, 0 failed

30 packages, 2 with tests: 15 passed, 0 failed
```

A package's tests therefore run once, under its own path, however many
packages of the tree import it. Every package is checked, so one that declares
no test must still compile. Only packages that declare a test are built and
run. The report lists those, and every package that is not built, because it
does not compile or its executable cannot be built: such a package is listed
with `not built` under its path, its diagnostics go to standard error, and the
last line counts it, as `30 packages, 2 with tests, 1 not built`. "With tests"
counts the packages that were built, so a package whose tests do not compile
is counted only as not built. The run goes on to the next package either way,
and past a directory that cannot be read, which is reported on standard error.
Packages are built and tested in turn, so `-test-jobs` limits the whole tree.
`lokec` exits 2 when an executable cannot be built or run, otherwise 1 when a
package does not compile, a directory cannot be read, or a test fails, and 0
when none does; a tree with no package at all is an error.

Each test executable is written where `-test` alone would write it: `core\slice`
makes `core\slice.test.exe`. With a tree, `-o` names a directory that takes the
place of the one holding the tree's directory: `-o out` makes
`out\core\slice.test.exe` for `core\slice`, and would make `out\core.test.exe`
for `core` itself. `-build-mode=test` builds the executables without running
them. No other action takes a tree.

## Default allocator and logger

The root package keeps its allocator and logger choices in source. The value
names a public zero-argument provider factory; its package does not also need
to be imported:

```loke
@(
	default_allocator = "./providers:allocator_factory",
	default_logger = "./providers:logger_factory",
)
package main;
```

Relative provider paths resolve from this file. Collection-qualified paths such
as `"platform:runtime:allocator_factory"` work as well. Only the root package
may use these attributes, so an import cannot change the program's
process-wide policy, and each may be written once across a multi-file root
package. An `obj` build selects the same way.

## Windowed programs

A game or other windowed program asks for no console window in source, so
every build of it gets the same:

```loke
@(subsystem = "windows")
package main;
```

On Windows, `lokec` then links the executable for the GUI subsystem, rather
than the console subsystem `"console"`, the default, selects; Linux has no
subsystem, and its build ignores the attribute. Nothing else changes:
`main`, `os.args` and the exit status work as before. A `-test` build of the
package is still a console program, so a terminal shows its report, and an
object build's host links its own. The attribute's rules are in
[`@(subsystem)`](design.md#subsystemstring).

A windowed program started from a terminal does not share it, and one started
from Explorer has no standard output or error. What it prints to standard
output is dropped. What `core:fmt` and the runtime write to standard error, a
panic report included, goes to an attached debugger instead, one line at a time
(through `OutputDebugString`), which Visual Studio's Output window and
Sysinternals DebugView show. Neither changes the program's behavior or its exit
status. [`core:term`](standard-library.md#standard-byte-streams-and-line-input)
writes the handles directly, so its writes report an error instead. To keep the
output, redirect it: `.\demo.exe > out.txt 2> err.txt`; a program started with
redirected handles writes to them as any program does.

## Stack size

Without a say in it, a Windows executable reserves 1 MiB of stack for the main
thread and for each thread it starts. A program that needs more asks for it in
source, in bytes:

```loke
@(stack_size = 8 * 1024 * 1024)
package main;
```

`lokec` writes the size into the executable, or into a `-test` build of the
package. The main thread gets it, and so does every thread started with the
default size: those of `core:thread`, whose pool workers run the program's
tasks, and those of a foreign library that names no size. Only address space is
reserved, and a thread takes up memory as its calls reach further down, so a
large size costs a thread little. The attribute's rules are in
[`@(stack_size)`](design.md#stack_sizen). Only the root package may write it: a
package that others import has the default in its own test build, so tests that
need more go in a package of their own that imports it.

On Linux the attribute has no effect. The main thread's stack grows up to the
limit the program was started with, which `ulimit -s` shows and sets, commonly
8 MiB, and `core:thread`'s threads each reserve that much. An object build's
host sizes its own threads.

A thread that runs out of stack ends the process without unwinding. On Windows
an executable first says so on standard error:

```text
loke: stack overflow: the thread used its whole stack of 1024 KiB
```

The exit status is still the system's own, `0xC00000FD`, and an attached
debugger or a crash handler sees the exception as before. No call stack is
printed, under `-g` either; a debugger shows it. An object build leaves
reporting to its host. On Linux nothing is written, and the shell that ran the
program says `Segmentation fault`. Either way, what the program printed and the
C runtime still held is lost, as in any crash.

## Inspecting a compilation

A run takes at most one of these but `-keep-temps`, or of `-fmt`, `-migrate`,
`-api`, and their `-check` forms; a second is a usage error.

| Option | Result |
| --- | --- |
| `-parse-only` | Lex and parse one source file, then stop. No import discovery, type checking, or executable. |
| `-dump-ast` | Print that file's syntax tree, then stop at the same stage. |
| `-dump-tokens` | Print that file's tokens, one `lo hi Kind` line each with the byte span, then stop after lexing. |
| `-emit-ll` | Check the program and write LLVM IR, without invoking Clang or linking. The `.ll` path is derived from `-o`; a later build to the same `-o` writes that file again and, without `-keep-temps`, removes it. It is the module a build compiles, which holds what the entry point, an export, or a test reaches: a procedure nothing calls is checked and not written. With `-test` it is the test module, and no test runs. |
| `-dump-checked` | Check the program or library up to its whole-program borrow analysis and print what that settled, then stop. For each package it lists the declarations in source order, with sizes, field offsets, constants, and signatures as resolved, and each generic declaration's instances; then each body, its instances and static loop steps apart, with one line for every expression that has a type or names one: its span and type, and any conversion, copy, move, constant, selected definition, and way of calling. A local that owns something says where it is dropped, `exit`, `unwind`, or both, and `flag` where only the running program can tell; an assignment says `over Dead` or `over Conditional` where its destination may hold nothing to drop. Nothing in it shows the compiler's own numbering. It is for comparing compilers, and its format may change with any release. A program with errors prints only its diagnostics. |
| `-keep-temps` | Keep the build's temporaries: the generated LLVM IR, the `-g` natvis rules, `-check-layout`'s probe, and any object NASM assembled for a `.asm` foreign import. Normally they are removed after the Clang step. |
| `-check-layout` | Build and run an LLVM layout probe and compare sizes, alignments, and field offsets with the compiler's calculations. The probe is a temporary beside the `-o` path, named `<name>.layout.exe`, and the output itself is left alone. Requires the native toolchain. |
| `-print-toolchain` | Print the Clang the build uses, on Windows the MSVC toolset, the flags that compile for the [target](#targets) on this machine (one `flag=` line per word, starting with Clang's `--target`; on Windows, outside a developer prompt, they also name the MSVC toolset and Windows SDK, whose headers include `windows.h`), the libraries a link adds (one `link=` line per word), whether an optimized build links the runtime as bitcode (`lto=yes`), and whether a link could run at all (`ready=yes`), then stop. Takes no input. |

### Reproducible builds

Two builds of one program by one `lokec`, with the same flags and the same Clang
and libraries, give the same LLVM IR and the same executable, byte for byte,
whenever and in whatever directory they are made. On Windows the linker is asked
for that (`/Brepro`), and the timestamp in the executable's header is then a hash
of its contents. Two outputs differ still:

- with [`-g`](#common-options), the debug information names the source
  directory, and on Windows the `.pdb`, so only builds of one directory agree;
- a Windows object of an [object build](#building-an-object-for-a-c-host) holds
  the time it was made, which `link.exe` reads for an incremental link.

### Examples

The parsing modes take a **file**, not a package directory:

```powershell
.\lokec.exe examples\hello.loke -parse-only
.\lokec.exe examples\hello.loke -dump-ast
.\lokec.exe examples\hello.loke -dump-tokens
.\lokec.exe examples\hello.loke -emit-ll -o hello.exe  # writes hello.ll only
.\lokec.exe tests\layout\types.loke -check-layout
```

`.\lokec.exe -h` prints the built-in usage summary and `-version` the compiler
version. A release prints its version alone, `lokec 0.9.0`. A build from any
other revision adds the `git describe` output it was built from, such as
`lokec 0.9.0 (v0.9.0-14-g01989c09-dirty)`: 14 commits past `v0.9.0`, at commit
`01989c09`, with uncommitted changes, which include new untracked files under
`src` or `lsp`. A checkout with no release tag, such as a shallow clone, gives
`g` and the commit alone: `(g01989c09)`. `(unstamped)` marks a build that
recorded no revision. To build against a development tree, pin a commit and compare it
with the stamp; a `-dirty` stamp names no revision that can be rebuilt. See
[Building from source](../readme.md#building-from-source) for stamping a build.
Compiler exit codes are `0` for success, `1` for source/configuration diagnostics
or a failing test under `-test`, and `2` for invalid command-line usage or
backend/toolchain failure. In PowerShell, inspect `$LASTEXITCODE` immediately
after the command.

## Build times

`lokec` checks a large program and writes its LLVM IR in seconds. Nearly all the
rest of a build is Clang's, and grows with the IR and with the
[`-opt` level](#common-options):

- **To see only the errors**, build with `-emit-ll`. It runs every check and
  stops before Clang.
- **While editing**, build at the default `-opt=none`, which takes a small part
  of the time `-opt=speed` does.
- **Test one package** with `lokec <package> -test`. A build holds only what its
  entry point, exports, and tests reach, so it is smaller than the program's.
- **A body written many times** is compiled as often: a static `foreach` writes
  its body once for each element, and a generic procedure once for each set of
  arguments. Where such a body is long, move what does not depend on the element
  or the type into an ordinary procedure that it calls.

To see what a program's IR consists of, write it with `-emit-ll` and look for its
longest `define`s. A procedure keeps its name there, after `loke.p.`.

An optimized build with `lto=yes` writes its machine code in eight parts at once,
so it uses several processors as it ends. The number is the same on every
machine, so the code is too.

## C runtime

On Windows an executable links Microsoft's static C runtime, the one the MSVC
compiler's `/MT` selects. It needs no DLL beyond the ones Windows itself provides, so it
runs on a machine without the Visual C++ redistributable.

The Loke runtime's symbols all begin with `loke_rt_`, and an executable's entry
is `wmain` on Windows and `main` on Linux, which converts the arguments,
attaches the initial thread, initializes the providers, and calls `main`; a
test build's selects its test before initializing the providers. On Linux an
argument's bytes that are not UTF-8 each become U+FFFD, as an unpaired
surrogate does on Windows. An
[`@(export)`](design.md#export) may not use the `loke_rt_` prefix, nor the `llvm.`
prefix, which names LLVM's intrinsics, and an executable or test build may not
export its entry's name.

An exported name may be one of the C library's. Comparing text calls `memcmp`, so
a program that exports `memcmp` supplies it, and the build reports `L0600` at an
export whose type does not lower to the signature that call expects.

A [foreign](design.md#foreign-system) declaration may bind a name the compiler
declares itself: a runtime entry, or an LLVM intrinsic a built-in calls, such
as `llvm.ctpop.i64` for `math.count_ones` on an `i64`. It then refers to that
declaration, so its type must lower to the same LLVM signature, or the build
reports `L0600` at the binding. The compiler declares an intrinsic, and the
runtime entries of containers, atomics, and text, only where code the program
reaches uses one, so a binding that differs is reported once such code is
reached.

A foreign library compiled for a different C runtime brings that runtime with
it, and the program then holds two, each with its own heap, `errno`, and
standard streams. Neither linker reports this, so choose the build of each
library that matches:

| A foreign import of | Links |
| --- | --- |
| a static library or object compiled with `/MT` | one runtime |
| a DLL's import library | one runtime here; the DLL keeps its own |
| a static library or object compiled with `/MD`, `/MDd`, or `/MTd` | two runtimes, with warning `L0755` at the import; from a static library, only if the link takes such an object |

A DLL's runtime stays inside the DLL, so memory a DLL allocates is released
through that library's own functions, never `free` from the program's side;
the same goes for a `FILE *` or other C runtime handle. GLFW's prebuilt Windows
binaries, for example, have `glfw3_mt.lib` compiled with `/MT`, `glfw3.lib`
with `/MD`, and `glfw3dll.lib` for `glfw3.dll`: import the first or the last.

`lokec` reads the runtime each object asks for from its `/DEFAULTLIB`
directives, before the link, in the objects and libraries an import names by
path. The linker takes from a static library only the objects that define a
symbol the program needs, so for a library any of whose objects asks for
another runtime, `L0755` says the second runtime arrives if the linker takes
those objects. A
`system:` library comes from the Windows SDK or the MSVC toolset, which use
the same runtime, and is not read. Nor is an object compiled for link-time
optimization, by clang's `-flto` or MSVC's `/GL`: a library built that way
draws no warning whatever its runtime. An object build links nothing, so the
C host's link chooses its runtime.

On Linux an executable links glibc dynamically, with `-lm` and `-pthread`, and
Clang's default support library, libgcc, which has the `f16` conversions and
the CPU detection the runtime calls. No foreign input is read for its runtime.

## Building an object for a C host

For a [packed record](design.md#packed), check the size, alignment and
field offsets on both sides. On Windows x64, an [explicitly aligned
field](comments.md#a-packed-c-record-with-an-over-aligned-field) can still
have padding before it in C under `#pragma pack(1)`. If the layouts
differ, copy through an [ordinary ABI record](design.md#foreign-abi-safe-types).

```powershell
.\lokec.exe tests\obj\lib.loke -build-mode=obj -o widget.obj
```

An object build accepts a root package without `main` and emits no executable
entry point. Declarations marked `@(export)` provide symbols to the host.
The final C host link must supply the required Loke runtime and foreign
libraries; the object does not bundle them. A host links one Loke object: each
defines the entries the runtime calls back into, such as
`loke_rt_v1_program_tls_init`, so a second one does not link. Build what the
host needs as one root package. To link the example object with
[its C host](../tests/obj/host.c), use an x64 Visual Studio developer PowerShell
with Clang on `PATH`, from the repository root:

```powershell
$runtimeSources = (Get-ChildItem runtime\*.c).FullName
clang tests\obj\host.c widget.obj @runtimeSources -I runtime -rtlib=compiler-rt -o widget-host.exe
if ($LASTEXITCODE -eq 0) { .\widget-host.exe }
```

The host exits with code `0` on success. `-rtlib=compiler-rt`, the `link=`
value `lokec -print-toolchain` prints, supplies the 128-bit arithmetic helpers
the runtime needs. On Linux, build the object as `widget.o` and add the
`flag=` and `link=` values it prints there:

```sh
clang tests/obj/host.c widget.o runtime/*.c -I runtime --target=x86_64-pc-linux-gnu -march=x86-64 -ffp-contract=off -lm -pthread -o widget-host
```

On Windows, outside a developer prompt, add the `flag=` values
`lokec -print-toolchain` prints, in order: they name the
MSVC toolset and Windows SDK with Clang's `-Xmicrosoft-visualc-tools-root`,
`-Xmicrosoft-windows-sdk-root`, and `-Xmicrosoft-windows-sdk-version`, so Clang
takes headers and libraries from them and keeps its own intrinsic headers ahead
of MSVC's. An object built with `-cpu` also needs the runtime compiled for its
level, and checks the processor before the host's `main`; see
[CPU levels](#cpu-levels).

A host thread attaches to the runtime when it first calls a Loke export or a
callback Loke handed it, so the host need not attach it. To have the thread's
`thread_local` values dropped, detach it once it is done calling into Loke,
outside every such call. A thread that never detaches keeps them until the
process ends, and one that calls in again after detaching attaches again:

```c
void loke_rt_v1_thread_detach(void);

int main(void) {
    /* Call Loke exports here. */
    loke_rt_v1_thread_detach();
    return 0;
}
```

`loke_rt_v1_thread_attach()` attaches without calling into Loke, and does
nothing on an attached thread.

A host may call an export, a callback Loke handed it,
`loke_rt_v1_program_init`, or `loke_rt_v1_thread_detach` with its own
floating-point environment, such as another rounding mode or flush-to-zero:
the Loke code each runs, the providers' factories and the thread-local drops
included, runs in Loke's environment, and the host gets its own back on
return ([Floating-point operators](design.md#floating-point-operators)). A C
function the object calls must return with Loke's environment intact; build
the object with `-debug` to have each such call checked.

If the object's root package selected a provider, it also exports
`loke_rt_v1_program_init()`. Call that once on the startup thread, before
calling any Loke export or starting worker threads. Repeated calls after
initialization are harmless. An object built without a selected provider does
not export this initializer.

An assembly import (`.asm`, `.s`, or `.S`) cannot be included in this
single-object build: assemble it separately and link it at the host's final
link step.

## Language server

`loke-lsp` (`loke-lsp.exe` on Windows) is a [Language Server Protocol](https://microsoft.github.io/language-server-protocol/)
server for editors. Keep it beside `lokec`, `base/`, and `core/`; it finds
the bundled library the same way. An editor starts it with no arguments and
talks to it on stdin and stdout. `loke-lsp -version` prints its version.
For VS Code and VSCodium, [editors/vscode](../editors/vscode/README.md) holds an
extension that starts the server and highlights Loke source; its README says
how to build and install it.

The server publishes diagnostics for open `.loke` documents as you type,
including unsaved edits. Each one is a diagnostic `lokec` reports for the same
inputs, with its code (such as `L0310`) and notes. A diagnostic belongs to the
document version it was computed from; when a later edit arrives first, the
server discards the stale result and checks again.

The server also answers these requests for open documents, from the same check
that produced the diagnostics:

- **Hover** shows the declaration of the name under the cursor and its
  [doc comment](design.md#doc-comments), as [`-doc`](#common-options) shows it. A
  procedure shows its signature, under the [`// inferred:` lines](#inferred-lines)
  of its interface file and what else holds on the target being checked, once
  the whole-program analysis has found them, a type
  or constant its declaration, and a
  variable, parameter, or field its type. A union's variant shows its payload, as
  `Option.some(int)`.
- **Go to definition** jumps to where the name is declared, including in an
  imported package or the bundled library, and from a package's name to its
  import.
- **Document symbols** list the file's package-level declarations, with the
  fields of each record, the members of each enum, and the variants of each
  union inside it.
- **Completion** after `value.` offers the fields and methods of `value`'s
  type, also those the compiler supplies, such as `text.bytes`, `items.append`,
  and `items.indexed`, the members of an enum or union named before the `.`, or
  the public declarations of an imported package. A bare `.`, as in `case .` or
  `color = .`, offers the members of the enum or the variants of the union its
  place expects. Elsewhere it offers every name in scope at the cursor, innermost
  first, then the keywords. It offers nothing inside a comment or a literal.
- **Signature help** shows the parameters of the call whose argument list holds
  the cursor, and which one is being written. It follows named arguments, and a
  method call's receiver is not counted.
- **Find references** lists every use of the binding under the cursor, in every
  program the server checks. A local of the same name in another scope is a
  different binding.
- **Document highlight** marks the uses of the binding under the cursor in its
  file, and not another binding of the same name.
- **Call hierarchy** lists who calls a procedure and what it calls, in every
  program the server checks, with the places. A declaration that passes the
  procedure on as a value is among its callers. A call through a procedure group
  is one of the member it chose. The body of a generic that is never
  instantiated holds no recorded calls.
- **Go to implementation**, on an interface, lists the declared types that some
  program the server checks needed to satisfy it, for a `where` bound, an
  assertion, or a `dyn` conversion. Satisfaction is structural, so a type that
  would fit but is never used as the interface is not listed.
- **Workspace symbols** finds the declarations outside procedures whose names
  contain the text given, in any case, in every program the server checks but
  not in the bundled library: at most 100, exact names first.
- **Quick fixes** make the edit that a diagnostic asks for, where the compiler knows it:
  import a package, write the declared name a misspelled one is near to, qualify a
  member, write a conversion, `inout`, `move(...)`, or `.some(...)` around a value, add a switch's
  missing cases, make a declaration public in its own file, or write in Loke what
  another language writes, such as `x := 1;` for `var x = 1;`. After one the program no longer gets that
  diagnostic; it may show the next one. A diagnostic without a quick fix still says in its
  notes what to do.
- **Rename** changes the binding's declaration and every use, in every program
  the server checks, including a named argument for a parameter and a
  record literal's field name. It refuses rather than guess, and says why:
  - when a program that loads the binding's file has errors;
  - when the new name is already visible where the binding is used, or a
    local with the new name is declared later where the binding is visible,
    so the meaning would change or a local would shadow another;
  - when the binding's type, or the type a selector reaches it through,
    already has a member with the new name;
  - when a method's old or new name is one the compiler or an interface looks
    up by name, such as `call`, `next`, or `format`, or when a parameter is
    renamed to or from `self`;
  - when the old name appears where the compiler recorded no binding for it,
    such as an inactive `when` branch, a generic that is never instantiated,
    or a capture named after its local,
    `capture(limit)`, which renames once it is written `capture(limit = limit)`.
    For a local or a parameter this is so only where it is in scope, or where a
    parameter's name labels an argument;
  - when the new name is a contextual keyword that would be read as the
    keyword at a renamed use, as `[n]int` renamed to `[dynamic]int`;
  - when the binding is predeclared, or belongs to or is used by the bundled
    library.

These work in unfinished code: a statement the compiler could not parse to the
end, such as `value.` or `call(first, `, is still checked for the names and
types it contains. A name the compiler could not resolve, such as one from a
missing import, has no hover or definition, and nor has one in a generic that is
never instantiated. A request waits for the check of the text it was asked
about, and references, calls, implementations, and rename wait for every program;
if the document changes first, the server answers that the content was
modified, and the editor asks again. References, workspace symbols, and rename
see only the programs of open documents and the `roots` the editor names,
together with the packages those programs load, so a program that is neither
and uses the binding is not changed.

A check has two stages. Once every procedure body is checked, requests are
answered and the diagnostics found so far are published. The whole-program
analysis, which finds borrow errors and takes most of the time in a large
program, follows, and its diagnostics are added when it ends. Until then a file
whose list would only lose what the last analysis found keeps it. Rename waits
for it. So does `loke.documentation`, whose first answer after a check then
takes about as long again; the server answers other requests meanwhile. An edit
starts the check over.

Two more operations reuse the command-line tools:

- **Format document** lays out the document's unsaved text as
  [`-fmt`](#common-options) would write the file, without waiting for a check.
  Only whitespace changes, and formatting the result again changes nothing.
  The editor's tab size and spaces setting are ignored, because the layout is
  fixed. Text `-fmt` refuses, such as a document that does not parse, is
  refused with the line of the first error.
- **Documentation** is the command `loke.documentation`, which an editor sends
  as `workspace/executeCommand` with an open document's URI as its only
  argument. It answers with the [interface file](#interface-files) `-api`
  writes for the document's package, checked through the document's root,
  described below, and using unsaved text. It waits for the root's check, as
  other requests do, and fails when `lokec -api` would fail because the
  program has errors. How the text is shown is up to the editor; the bundled
  extension opens it as a Loke document. The server does not check an
  `api.loki` the editor opens.

Each open document is checked through a root, which is what `lokec` would be
given:

- A document that another open document's program imports is checked as part
  of that program. It keeps the collections the program's
  [`loke.project`](#projects) supplies, which its own directory may lack. If
  more than one such program exists, the outermost importer is used. When the
  importing documents close, the document is checked through its own root
  again.
- A document that one of the `roots` below loads is checked as part of that
  program, whether or not a document of the root's own is open.
- Otherwise the root is the document's directory, so a package split across
  files is checked as one package, together with everything it imports.
- If two or more files in that directory declare `main` outside any brackets,
  the directory holds separate programs, as `examples/` does, so each file is
  its own root. A `main` in a comment or a string does not count.
- The root is checked as `lokec <root> -check` checks it: only a package named
  `main` needs an entry point.

Unsaved text in any open document is used by every root, so an edit to an
imported package updates its importers' diagnostics. After its first check, a
root rechecks from the first package an edit reached and reuses the packages
before it, the bundled library among them. Adding or removing files, or
changing imports, manifests, or file attributes, checks the whole program
again. Reuse costs memory: up to 64 MiB per root, about 57 MiB for a program
of five packages, and for a large program as much again as the check takes, up to
1 GiB, from the first edit on. Errors found in files that are not open, such as an imported
package, are published for those files too.

The nearest [`loke.project`](#projects) is read as `lokec` reads it. Changes
made outside the editor are picked up when the editor reports changed files:
the server asks to watch `**/*.loke` and `**/loke.project` when the editor
supports it. For a client that does not, such as Claude Code, the server looks
at the disk itself whenever the client sends something: at the directories its
programs load, except the bundled library, and at those an import names without
finding a package. An open document whose file held its text when it was opened
or saved then follows the file, also when the file is removed and when it comes
back; one with unsaved edits keeps them. A `loke.project` added in a directory
that holds no loaded source is not noticed until the next edit.

Editors pass configuration as `initializationOptions`. These options apply until
the server restarts:

```json
{
  "collections": ["shapes=../shapes"],
  "defines": ["VERBOSE=true"],
  "roots": ["src/app"],
  "notesInMessages": true
}
```

Each entry of the first two means what the same `-collection` or `-define`
value means. `roots` lists inputs, each a package directory or a file, that are
checked from the start and stay checked, so that references into a library find
the uses in programs that are not open. One root is one program in memory: a
project of several programs can name a package that imports them all. A
relative path is relative to the first workspace folder. A root that is not
there is reported on every open document, since answers then lack its uses.

`notesInMessages` puts a diagnostic's notes in its message. That is what an
editor without related information gets anyway; the option is for a client that
says it supports related information and drops it, as Claude Code does.

## Toolchain troubleshooting

- **Clang cannot be found:** `lokec` checks `LOKE_CLANG` first, then, on
  Windows, the standard LLVM installation directories, then `PATH`. To select
  an installation for the current PowerShell session, set
  `$env:LOKE_CLANG = 'C:\Program Files\LLVM\bin\clang.exe'`. On Linux, a
  versioned install such as apt.llvm.org's names its `clang` only in
  `/usr/lib/llvm-<version>/bin`: put that directory on `PATH`, or
  `export LOKE_CLANG=/usr/lib/llvm-18/bin/clang`.
- **An optimized build does not link the runtime as bitcode (`lto=no`):**
  `lokec` looks for the LLVM linker beside the Clang it uses, `lld-link.exe` on
  Windows and `ld.lld` on Linux. Install lld for that Clang; without it the
  build still links, with the runtime compiled apart.
- **Clang reports `invalid cpu feature string for builtin` in `cpu.c`:** the
  runtime needs Clang 18 or later, whose compiler-rt detects the
  [CPU levels](#cpu-levels). `lokec -print-toolchain` names the Clang it
  uses; install a newer LLVM, or select one with `LOKE_CLANG`.
- **A `.asm` import cannot be assembled (`L0632`):** a foreign import of a
  `.asm` file is assembled with NASM, which `lokec` finds through `LOKE_NASM`
  and then `PATH`. Install NASM, or set `LOKE_NASM` to its executable.
  Clang assembles `.s` and `.S` files itself.
- **C headers or runtime libraries cannot be found:** on Linux, install the C
  library's development files (`libc6-dev` on Debian and Ubuntu), which a
  distribution's Clang package usually brings. On Windows, check that the MSVC
  C++ toolset and Windows SDK are installed. An x64 Visual Studio developer shell
  can provide the required include and library environment; `lokec` uses
  `INCLUDE` and `LIB` only when both are set, and otherwise names the newest
  toolset and SDK it finds.
- **Bundled packages or runtime sources cannot be found:** keep `base/`, `core/`,
  and `runtime/` beside the compiler, or select their locations with
  `-collection base=...`, `-collection core=...`, and `-runtime=...`.
- **An output file cannot be written:** make sure its parent directory exists
  and the previous executable is not still running.
