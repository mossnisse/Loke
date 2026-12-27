# Loke

Loke is an experimental general-purpose programming language inspired by Odin.
It combines higher-level types and abstractions with explicit control over
memory allocation and C interoperability.

- Owning values clean up at scope exit: strings, containers, and boxes release
  their storage, and an open file closes.
- Local borrow checking tracks views and their lifetimes.
- Generics, interfaces, and compile-time execution support reusable code.
- `Option` and `Result` represent absence and failure as values.

Loke does not provide complete memory safety; see
[what is not checked](docs/design.md#what-is-not-checked). The compiler, `lokec`, is
written in Odin and supports **Windows x64** and **Linux x86-64**
([supported platforms](docs/releasing.md#supported-platforms)). Releases are
**pre-1.0** and minor releases may break compatibility; see the
[version policy](docs/releasing.md#version-policy) and [changelog](CHANGELOG.md).
Current implementation limits are in [known gaps](docs/known-gaps.md).

## Getting started

Install **LLVM/Clang 18 or later**. On Windows, also install the **Microsoft
C++ build tools with the Windows SDK**; on Linux, install **lld** beside Clang.
Then download and extract the compiler bundle for your platform from the
[releases page](https://github.com/mossnisse/Loke/releases): a zip for
Windows, a `.tar.gz` for Linux, which needs glibc 2.35 or later.
[Getting started](tutorials/01-getting-started.md) walks through installation
and adding the compiler to `PATH`.

Keep `lokec` (`lokec.exe` on Windows), `base/`, `core/`, and `runtime/`
together. The compiler finds these directories beside its executable, so you
can invoke it from any working directory. The bundle also includes `loke-lsp`,
the [language server](docs/compiler-guide.md#language-server) for editors, and
the [VS Code extension](editors/vscode/README.md) that starts it. Check the
installation:

```sh
lokec -version
lokec -print-toolchain
```

The toolchain report should end with `ready=yes`. Otherwise, see
[Toolchain troubleshooting](docs/compiler-guide.md#toolchain-troubleshooting).

## A first program

Save this as `hello.loke`:

```loke
package main;
import "core:fmt";

main :: proc() {
	x := 40;
	y: int = x + 2;
	fmt.println("The answer is", y);
}
```

Compile and run it in PowerShell on Windows:

```powershell
lokec hello.loke
if ($LASTEXITCODE -eq 0) { .\hello.exe }
```

or in a Linux shell, where the executable has no extension:

```sh
lokec hello.loke && ./hello
```

```text
The answer is 42
```

`lokec` writes an executable; run that executable to start the program.
Use `-o <path>` to choose its output path, `-opt=speed` to optimize, and `-g`
for debug information; `-check` reports the errors without building. A file
input builds that file and its imports; a
[directory input](docs/compiler-guide.md#inputs-and-output-paths) builds all `.loke`
files directly inside it as one package. `lokec -h` lists the options.

Continue with the [tutorials](tutorials/README.md), or explore the
[examples](examples/README.md). The [language tour](examples/tour.loke) shows
records, methods, operators, typed errors, and ownership in one program.

## Building from source

In addition to the tools above, install **Odin** on `PATH`, and on Linux
**PowerShell 7** (`pwsh`) for the repository's scripts. CI uses `dev-2026-10`
(commit `84bc3fc`); other versions may not build this tree. From the
repository root, on Windows:

```powershell
odin build src -out:lokec.exe
if ($LASTEXITCODE -eq 0) { .\lokec.exe examples\hello.loke -o hello.exe }
if ($LASTEXITCODE -eq 0) { .\hello.exe }
```

On Linux, from a checkout on a Linux file system (under WSL, not `/mnt/c`):

```sh
odin build src -out:lokec && ./lokec examples/hello.loke -o hello && ./hello
```

To build the language server too, run `odin build lsp -out:loke-lsp.exe`, or
`-out:loke-lsp` on Linux. That build is quick to make. A release adds
`-o:speed` to both commands: the build takes about a minute each, and the
compiler runs two to three times faster.

`lokec -version` reports such a build as `(unstamped)`. Add
`(.\build-stamp.ps1)` to either command to record the commit it was built
from, as `test-all.ps1` and the release build do, or on Linux
`$(pwsh -NoProfile -File build-stamp.ps1)`:

```powershell
odin build src -out:lokec.exe (.\build-stamp.ps1)
```

When building other projects against a development tree, pin a Loke commit and
check it against `lokec -version`, as
[Inspecting a compilation](docs/compiler-guide.md#inspecting-a-compilation)
describes.

## Documentation

| To learn about | Read |
| --- | --- |
| Using the language | [Tutorials](tutorials/README.md) and [examples](examples/README.md) |
| Compiler options, projects, and C-host builds | [Compiler guide](docs/compiler-guide.md) |
| Standard-library packages and APIs | [Standard library](docs/standard-library.md) |
| Language rules and syntax | [Design](docs/design.md) and [grammar](docs/grammar.md), both normative |
| Design rationale and differences from Odin | [Comments](docs/comments.md) |
| Open questions and planned work | [Open questions](docs/open-questions.md) and [future plans](docs/future-plans.md) |

The library covers text, containers, files and paths, processes, threads,
synchronization, time, random numbers, JSON, logging, terminal input, math, and
allocators. Import the packages you use, such as `core:fmt` or `core:thread`.
Packages under `base:` hold only what the language itself depends on; import
them like any other. The interface catalogue needs no import: `Ordered`,
`Iterable`, and the rest of it are predeclared.

## Compiler development

Read [AGENTS.md](AGENTS.md) for contributor conventions and
[Compiler architecture](docs/compiler-architecture.md) for the implementation.
Run the quick gate from the repository root, `.\test-all.ps1` on Windows or
on Linux:

```sh
pwsh ./test-all.ps1
```

CI runs the full gate on both platforms. [Testing and verification](docs/compiler-architecture.md#testing-and-verification)
describes individual suites and optional tools; [Releasing](docs/releasing.md)
covers the release process.

## License

Loke uses the [zlib License](LICENSE).
