# Comparison with C, Rust, Go, and Odin

Six small programs, written the same way in Loke, C, Rust, Go, and Odin, timed
as executables and as builds, plus one large generated program that times
compilers alone. [compare.ps1](compare.ps1) builds and runs everything, checks
that each executable prints exactly what the Loke one prints, and writes
[results.csv](results.csv).

## Reproduce

From the repository root, with Clang, Rust, Go, and Odin on `PATH`:

```powershell
odin build src -out:lokec-bench.exe -o:speed (.\build-stamp.ps1)
.\bench\compare\compare.ps1
```

A shipped `lokec` is built with `-o:speed`, which makes it two to three times
faster than the default build `test-all.ps1` makes, so measure one built that
way. The full run takes about ten minutes. `-Benchmarks @()` times only the
generated program; `-Functions` sets its size.

## Programs

| Program | What it exercises | Size |
| --- | --- | --- |
| `nbody` | Floating point, square roots, a fixed array of structs updated in place | 5,000,000 steps |
| `fannkuch` | Small integer arrays, index-heavy loops, swaps | n = 11 |
| `spectralnorm` | Float loops over slices, a small function called n² times | n = 3,000 |
| `binarytrees` | Many small heap allocations and frees | depth 18 |
| `hashmap` | The standard map: 4 M inserts, 8 M lookups, half of which hit | 64-bit keys |
| `sort` | The standard sort on 10 M pseudo-random `u64` | |

The first four follow the single-threaded Computer Language Benchmarks Game
programs. Each port is the plain version a programmer of that language
would write, with no unsafe tricks, SIMD, or threads. Where a language has no
standard facility, C gets a typical hand-written one: an open-addressing hash
table for `hashmap`, and `qsort` for `sort`. Rust's map keeps its default
SipHash hasher. `loke/nbody.loke` is [../nbody.loke](../nbody.loke) with its output
fixed at nine digits, as the others print it.

## Build modes

| | Debug | Release |
| --- | --- | --- |
| Loke | `-opt=none` | `-opt=speed` (Clang `-O2`, loop unswitching, runtime LTO) |
| C | `clang -O0` | `clang -O2` |
| Rust | `rustc -C opt-level=0` | `rustc -C opt-level=3`, Cargo's release profile |
| Go | `go build -gcflags=all="-N -l"` | `go build` |
| Odin | `-o:none` | `-o:speed` |

All of them target baseline x86-64. Loke keeps its overflow and bounds checks
in every mode, Rust and Go keep bounds checks, and Rust wraps on overflow in
release. Odin keeps bounds checks, and C has neither kind of check. Go caches
packages by content: the script keeps the standard library cached, as a
developer's machine would, and changes a comment so the program itself
compiles every time.

## Results

Measured on 2026-11-29: Windows 10 (build 19045), Intel Core i5-9600K (6 cores),
`lokec` 0.10.0 at `51f3d9f3` built with `-o:speed`, Clang 22.1.8, Rust 1.86.0,
Go 1.25.3, Odin `dev-2026-10-nightly:84bc3fc`. Each figure is the fastest of
5 runs or 3 builds, measured as wall time. Nothing else ran during the
measurement.

### Run time (seconds, lower is better)

| Program | Loke | C | Rust | Go | Odin |
| --- | ---: | ---: | ---: | ---: | ---: |
| nbody | 0.297 | 0.287 | **0.169** | 0.391 | 0.349 |
| fannkuch | **1.848** | 1.971 | 1.864 | 2.342 | 1.893 |
| spectralnorm | 0.620 | **0.353** | 0.389 | 0.478 | 0.426 |
| binarytrees | 4.508 | 3.696 | 3.859 | **1.929** | 4.992 |
| hashmap | 0.783 | **0.479** | 0.781 | 1.144 | 0.904 |
| sort | 0.824 | 1.353 | **0.234** | 0.880 | 3.861 |

### Build time, small programs (seconds)

Each of the six programs takes about the same time to build, so this
table shows the range across them.

| | Loke | C | Rust | Go | Odin |
| --- | ---: | ---: | ---: | ---: | ---: |
| Debug | 0.17–0.19 | 0.14–0.15 | 0.15–0.18 | 0.66–0.68 | 0.21–0.24 |
| Release | 0.25–0.32 | 0.15–0.17 | 0.18–0.28 | 0.65–0.67 | 1.65–1.79 |

### Build time, generated program (seconds)

2,000 functions, each with its own struct, a loop, and a branch, called from
`main` through a table of procedure values: about 20,000 lines in each
language (28,000 in `gofmt` layout).

| | Loke | C | Rust | Go | Odin |
| --- | ---: | ---: | ---: | ---: | ---: |
| Debug | 1.41 | 0.49 | 2.55 | 1.39 | 0.51 |
| Release | 8.63 | 7.36 | 15.32 | **1.38** | 8.45 |

Loke's front end alone (`-emit-ll`: parsing, checking, borrow analysis, and
writing LLVM IR) takes 0.44 s of that, about 46,000 lines a second.

### Executable size (KiB)

| | Loke | C | Rust | Go | Odin |
| --- | ---: | ---: | ---: | ---: | ---: |
| Range across the six | 169–204 | 141–142 | 139–164 | 2,274–2,290 | 420–425 |

## Observations

- **Run time.** Loke is within about 5% of C on `nbody` and `fannkuch`,
  despite checking every integer operation and index. It beats C's `qsort`
  and Odin's sort, and its map matches Rust's default `HashMap`.
- **`spectralnorm` (1.8× C).** The overflow checks in `eval_a` cost most
  of the gap. Its arithmetic rewritten with `+%` and `*%` runs in 0.48 s
  instead of 0.68 s, level with Go. The remaining difference is ordinary
  codegen, and `-cpu=x86-64-v3` does not change it.
- **`sort` (3.5× Rust).** Rust's `sort_unstable` is unusually fast; Loke
  sits with Go. The gap to Rust shows how much a better sorting algorithm
  could still gain.
- **`binarytrees` (1.2× C).** Every language that frees its nodes one at
  a time is held to the speed of the Windows heap, and Go wins with its
  garbage collector. Loke's extra 20% over C is the cost of `Box` and
  `Option(Box)` on top of that heap. An arena (`mem.Arena`) is the Loke
  answer for this workload, but it was left out to keep the ports alike.
- **Small builds.** A Loke build costs about 0.03 s more than Clang on the
  same program, and its release builds are far faster than Odin's.
- **Large builds.** Go's own backend is in a different class. Among the
  LLVM-based compilers, a Loke release build costs about what C and Odin
  do and half what Rust does. The front end is a small part of either
  build mode. In debug, most of the 1.4 s is Clang reading and compiling
  about 10 MB of textual IR at `-O0`, roughly three times C's debug build.
  Smaller unoptimized IR, or emitting bitcode, would be where to gain.
- **A pitfall in the generated program.** Called directly with constant
  arguments, Clang folds the C version into a single `printf`, while
  Loke's checked arithmetic keeps its loops. Called directly with runtime
  arguments, every LLVM-based compiler inlines all 2,000 functions into one
  `main`: release builds then take 20 s (Loke), 23 s (Odin), 33 s (C),
  and 52 s (Rust), most of it in LLVM's IndVarSimplify pass and register
  allocator. That is why the generated `main` calls through a table.
