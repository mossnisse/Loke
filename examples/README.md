# Loke examples

These programs are small enough to read in one sitting, but each exercises a
different part of the language:

- `hello.loke` — the smallest useful program.
- `tour.loke` — the program design.md opens with: a record with a method and an
  operator, typed failure, and an owning container handed back with `move`. It
  carries no header comment because the spec section is its explanation, and a
  test holds the two byte-identical.
- `greeting.loke` — prompting, text-file I/O, and typed error handling.
- `streaming.loke` — bounded reads, fixed-buffer streaming, and explicit close errors.
- `keys.loke` — raw terminal input and automatic terminal restoration.
- `game_of_life.loke` — fixed arrays, custom indexing operators, `inout`, and ranges as values.
- `word_frequency.loke` — strings and borrowed views, maps, dynamic arrays, and closed-range iteration.
- `aliasing.loke` — places and overlap: disjoint mutable slices and elements loaned at once, a mutable borrow returned as an `inout` result, and `@(escape=stored)`.
- `arena_pipeline.loke` — allocators, `via`, local arena and scratch regions, and reusable reset.
- `shapes.loke` — interfaces dispatched two ways: specialized generics and erased `dyn`.
- `parallel.loke` — `parallel` blocks: a quicksort whose halves sort on separate threads, a sum whose tasks hand back their results, and chunks of one array scaled by a task each.
- `channels.loke` — `thread.Channel`: a producer task feeding the parent, and a pipeline of workers sharing a job queue and feeding a collector, with endpoints split inside the block and spares dropped after setup.
- `mixer.loke` — `thread.Pool`: an audio loop that renders its voices on a pool in a `parallel (pool)` block once per buffer, taking a user interface's commands from a `thread.Ring` without waiting, and ending when the interface's sender drops.
- `config_parser.loke` — unions, `or_return`, optional-ok, `or_else`, `defer`, lifecycle hooks, and `indexed()`.
- `tokens.loke` — declaring a union, variant switches, and `case` lists that match ranges.
- `orders.loke` — anonymous unions: a union written in a signature with no declaration, labels that keep equal payload types apart, an error set per helper that a bare `or_return` widens by label into the caller's, a wrapping label that keeps a layer, and success returns.
- `corpus_runner.loke` — a test harness: child processes, captured output, directory listing, sorting, and a pool of threads sharing a `Mutex`. It compiles and runs each case in a corpus directory, a file or a package directory, as the compiler's own run, trap, and package suites do, or checks each case's errors (`-diagnostics`, `-syntax`) or generated IR (`-ir`, assembled with the clang `lokec -print-toolchain` finds), as the diagnostic, syntax-error, and IR suites do.
- `lexer.loke` — the compiler's lexer in Loke: byte scanning, enums, a constant table, `inout` parameters, and a recursive directory walk. The lexer is a package, `lexer/`, which `parser/` imports too. It agrees with `lokec -dump-tokens` on every token's kind and span.
- `parser/` — the compiler's parser in Loke, a program of several files and the largest here: a syntax tree of unions whose nodes own their children and whose names view the source, recursive descent in methods that pass a failure on with `or_return`, a parametric alias for their result, and a printer over a `fmt.Writer`. It accepts what `lokec` does and prints the tree `lokec -dump-ast` prints, or stops at the first error.
- `interpreter.loke` — an interpreter for a small language with closures: tokens that view the source, a syntax tree whose nodes own their children through `Box` and arrays, an evaluator that is one `switch` over the tree, and functions as `Shared` values. It runs the program in its source, or a file.
- `dice.loke` — `core:random`: dice, a shuffled deck, a Monte Carlo estimate of pi, a loaded die from a weighted table, and a lottery draw without replacement, replayable from the seed it prints.
- `lockstep.loke` — a lockstep simulation with `core:math/repro` and `core:random`: a fixed timestep, an input log, a hash of a canonical serialization each simulated second, a replay from the seed and from a snapshot that reach the same state, and the versions a recording carries so that a build computing other values refuses it. It prints the same hashes on every CPU level and optimization level.
- `binary_records.loke` — `core:encoding/binary` and `core:checksum`: a record of big-endian fields written and read back through memory and a file, a length patched in once it is known, a CRC checked before anything in the body is believed, and every truncation and flipped bit refused.
- `zip_archive.loke` — reflection over records: the three headers of a ZIP archive read and written by one procedure in each direction, an enum field checked as it is read, `core:compress/deflate`, and damaged archives refused. It packs and reads an archive in memory, or lists a file.
- `entities.loke` — `core:container`: ships in a `Slot_Map` that name the ships they chase by handle, are removed while others still name them, and arrive in the order an `Ordered_Map` keeps.
- `png_image.loke` — `core:image` and `core:image/png`: a picture with alpha drawn in memory, written as a PNG file, and read back, its size first. The file is its argument, or `png_image.png`, and stays.
- `timestamps.loke` — `core:time`: ISO 8601 and RFC 3339 timestamps and durations read back and printed in UTC, at an offset, and in the basic format, with weekdays and ISO weeks; without arguments, a stamp from the clock and a sleep timed with the monotonic clock.
- `compile_time.loke` — ordinary procedures run during compilation, `build_config`, `static_assert`, `when`, static expansion over reflection, and folded layout.

From the repository root, compile and run any example with:

```powershell
.\lokec.exe examples\hello.loke -o hello.exe
.\hello.exe
```

`parser` is a directory, which compiles as one program:

```powershell
.\lokec.exe examples\parser -o parser.exe
.\parser.exe examples\hello.loke
```

`compile_time.loke` takes a build value, which changes the size of the tables it
computes during compilation:

```powershell
.\lokec.exe examples\compile_time.loke -o compile_time.exe -define:SIEVE_LIMIT=200
```

`fmt.println` takes any number of values of any printable type and separates
them with a space, so the examples print ordinary readable output.
`game_of_life.loke` intentionally prints one bare population count per
generation. `base:` and `core:` packages are found beside the compiler
automatically, so no collection flags are needed.

## How these are checked

`odin test tests` compiles all twenty-eight from these sources — not from copies — and
compares the output of the ones that produce a fixed result. `greeting` is run
twice in a scratch directory with supplied input, so the second run has to find
what the first wrote; `streaming` is run against a real file, a missing one, and
one past its own read limit; `dice` is compared in full with the seed 2026, and
run once unseeded, when it only has to print the seed it chose; `timestamps` is
compared in full given fixed timestamps, and run once without them, when it
only has to read its own stamp back; `png_image` is given a file to write among the
tests' own; `lexer` and `parser` are compared with `lokec` over the libraries, the
examples, and the test programs; `lockstep` is also compared at every
[CPU level](../docs/compiler-guide.md#cpu-levels). Every example must be classified in
`tests/corpus_test.odin`, so a new one cannot arrive unchecked.

### Checking `keys` by hand

`keys` is the one example a test cannot drive: it needs a real console, and
redirected input is `Not_A_Terminal` on purpose. Run it from a terminal —

```powershell
.\lokec.exe examples\keys.loke -o keys.exe
.\keys.exe
```

— and confirm three things:

1. ordinary keys, arrows, and modified keys are each reported once per press,
   with `ctrl+`/`alt+` prefixes where they apply, and holding one down repeats
   it — the console reports a held key as one record carrying a count;
2. Escape prints `escape` and exits;
3. the terminal is left usable: typing echoes again, and Ctrl+C works. Closing
   the window mid-run must also leave a usable terminal, which is the console
   control handler rather than the drop.

On Linux, build it with `./lokec examples/keys.loke -o keys` and run `./keys` in
a terminal. The same three hold, except that a terminal repeats a held key's
bytes rather than sending a count, and that Ctrl+C, closing the terminal, and
`kill` from another shell must each leave it usable: the signal handler
restores it there, not the drop.
