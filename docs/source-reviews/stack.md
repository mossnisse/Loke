# Review of `src/stack.odin`

## The parser assumes the full stack budget

The [shared constant](../../src/stack.odin#L9) sets a 64 MiB target. The [parser](../../src/parser.odin#L19) budgets 32 KiB per level and permits 2,048 levels regardless of the actual reservation. An Odin program that imports the compiler solely for parsing can run out of stack before that limit. The shipped Windows compiler and language server both had the full reservation in this review.

On Windows, save this as `tests/tmp/example/main.odin` and run `odin run tests/tmp/example` from the repository root. The input follows the [existing nesting test](../../src/emit_llvm_test.odin#L947).

```odin
package main
import l "../../../src"
import "core:strings"

main :: proc() {
    c: l.Compiler
    defer l.destroy_compilation(&c)
    n := 1000
    text := strings.concatenate({
        "package main; id :: proc(v: int) -> int { return v; } main :: proc() { x := 3; y := ",
        strings.repeat("id(", n, context.temp_allocator), "x",
        strings.repeat(")", n, context.temp_allocator), "; }",
    }, context.temp_allocator)
    file := l.add_source(&c, "a.loke", text)
    tokens := l.lex(&c, file)
    defer delete(tokens)
    ast := l.parse(&c, file, tokens)
    defer l.destroy_ast(&ast)
    assert(c.error_count == 0)
}
```

With 1,000 nested calls the process exited with `0xC00000FD` (stack overflow). With 10 it succeeded. Building the same 1,000-call client with `-extra-linker-flags:"/STACK:67108864"` gave it a 64 MiB reservation and it passed. Adding `assert(l.stack_remaining() > 0)` before `n := 1000` also made the full case pass without an explicit linker flag.

The [Windows reservation](../../src/stack_windows.odin#L7) travels with an import used by the evaluator. The parser alone never calls it. The [Windows review](stack_windows.md#the-linker-flag-depends-on-a-call-to-the-evaluator) covers retaining the flag and the cost to other clients.

Treat the constant as a target in the [shared comment](../../src/stack.odin#L3). Linux can [cap the soft limit at the hard limit](../../src/stack_linux.odin#L23), and a caller can supply a smaller thread. If parser clients are supported, check the available stack at [parse entry](../../src/parser.odin#L63) and report insufficient capacity before descending. Keep the existing tree height limit for the later passes, which can run on a different stack. A focused test should build a parser-only executable, since tests linked with the evaluator mask the missing reservation.

## Structure and cost

- Keep one numeric constant for both hosts. A scalar and compile-time division suffice. No per-node storage or extra walk is needed. The parser must count tree height even where a loop builds a long [binary or postfix spine](../../src/parser.odin#L384).
- Preserve the [evaluator's remaining-byte check](../../src/eval.odin#L219). It starts at varying depths and its frames have different sizes. The [call-depth limit](../../src/eval.odin#L1786) and [scratch allocation ceiling](../../src/eval.odin#L14) protect separate resources. The scratch ceiling also happens to be 64 MiB. Coupling it to the host stack would change which programs evaluate when the reservation changes.
- Leave stack measurement in the host files. The Windows numeric literal in the linker attribute is constrained by a [compile-time assertion](../../src/stack_windows.odin#L6). The shared file can stay small by describing only the target and directing readers to the two consumers. The [language server documentation](../compiler-architecture.md#language-server) links to a pipeline description for the reservation. The [file inventory](../compiler-architecture.md#driver-source-and-syntax) actually records its size.

## Verification

Reviewed all nine lines at `6b3c1908`. Fresh Windows builds of `lokec` and `loke-lsp` had a PE stack reserve of 67,108,864 bytes. A parser-only client reading the same generated input from a file had 1,048,576 bytes and reproduced the failure. `lokec -parse-only` accepted both inputs. A 2,000-term boolean chain emitted LLVM IR, and 2,048 and 2,049 terms inside a procedure returned L0222. The [parser depth](../../src/front_end_test.odin#L1878), [spine](../../src/front_end_test.odin#L1961), [evaluation guard](../../src/front_end_test.odin#L2002) and [emission](../../src/emit_llvm_test.odin#L947) tests all passed with memory tracking. No Linux execution or failure in either shipped executable was established.
