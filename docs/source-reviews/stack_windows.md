# Review of `src/stack_windows.odin`

## The linker flag depends on a call to the evaluator

The [Windows import](../../src/stack_windows.odin#L7) carries the 64 MiB reservation. The [evaluator](../../src/eval.odin#L221) keeps that import reachable through `stack_remaining`. A program that uses only the [parser](../../src/parser.odin#L63) still gets the [nesting budget](../../src/parser.odin#L24) for 64 MiB, but its executable reserves just 1 MiB. Both `lokec` and `loke-lsp` have the intended reservation. This concerns programs embedding part of the compiler.

Save this as `tests/tmp/stack-check/parse.odin` and run `odin build tests/tmp/stack-check/parse.odin -file -out:tests/tmp/stack-check/parse.exe` on Windows x64.

```odin
package main
import l "../../../src"
import "core:fmt"
main :: proc() {
    c: l.Compiler
    file := l.add_source(&c, "<probe>", "package main; n :: 1;")
    defer l.destroy_compilation(&c)
    tokens := l.lex(&c, file)
    defer delete(tokens)
    ast := l.parse(&c, file, tokens)
    defer l.destroy_ast(&ast)
    fmt.println(l.COMPILER_STACK, c.error_count)
}
```

The program prints `67108864 0`. Reading the 64-bit `SizeOfStackReserve` field at offset 72 in its PE32+ optional header gives `1048576`. The [shared stack review](stack.md#the-parser-assumes-the-full-stack-budget) reproduces a stack overflow with 1,000 nested calls in a parser client. The control below isolates the linker behavior.

1. Copy [the size declaration](../../src/stack.odin#L9) and [the Windows implementation](../../src/stack_windows.odin#L1) into a package of their own. Import that package from a program that prints only `l.COMPILER_STACK`. The executable reserves 1 MiB.
2. Change the copied attribute to `@(require, extra_linker_flags = "/STACK:67108864")` and rebuild. The executable reserves 64 MiB without any call to `stack_remaining`.

If every program importing the compiler should reserve that much, add `require` and test a standalone parser client. This would also affect clients that only use the lexer. If embedding programs should control their own stack, document the required reserve and account for smaller stacks in the parser. A unit test that itself calls `stack_remaining` would keep the import alive and miss this dependency.

## Structure and cost

- Keep the [compile-time assertion](../../src/stack_windows.odin#L6). It checks the numeric copy of the shared size. It cannot catch a typo in the linker string or a discarded import. A check of the built executable would cover both.
- The [stack measurement](../../src/stack_windows.odin#L15) needs two output addresses for the Windows call. Use `uintptr(&low) - low` to remove the separate one-byte local. Either address approximates the current frame position. The [one MiB margin](../../src/eval.odin#L16) allows for that imprecision. The change saves one declaration and has no demonstrated speed benefit.
- Keep the two host implementations separate. [Linux](../../src/stack_linux.odin#L39) caches a thread attribute lookup. Windows obtains the current bounds directly, with constant storage and no allocation. Sharing the final subtraction would obscure which frame supplies the address. Measure the Windows call cost before adding thread-local state to a check performed at each evaluation step.

## Verification

Reviewed all 20 lines at `6b3c1908` on Windows x64 with Odin `dev-2026-10-nightly:84bc3fc`. Fresh compiler and language server builds both had a 67,108,864-byte reserve. A separate Odin probe on the main thread and a default worker reported just under 64 MiB remaining on both. Four additional recursive frames with 4 KiB locals reduced both readings by more than 16 KiB, including at `-o:speed`. The [existing deep evaluation test](../../src/front_end_test.odin#L2002) checks for L0342 when the evaluator approaches exhaustion. The parser-only experiment measured the reservation and parsed a small input. It did not attempt to exhaust the stack.
