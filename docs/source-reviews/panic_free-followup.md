# Follow-up review of `src/panic_free.odin`

## A call inside an if branch creates an unwind edge before the condition — fixed

The checker rejects the deferred read below with L0500 and points to the entire `if`. On the true branch the only call that can panic runs after `dst` has a value. The comparison and both assignments use plain integers. Both normal exits also initialize `dst`.

```loke
package main;
import "core:fmt";
test :: proc(value: int) {
    dst: int;
    defer fmt.println(dst);
    if (value > 0) { dst = value; fmt.println(dst); }
    else { dst = value; }
}
main :: proc() { test(1); }
```

The classifier recursively includes the whole branch when answering whether the enclosing statement can panic. CFG construction uses that answer to add an unwind edge at the start of the `if`, at which point `dst` is uninitialized. Model the condition at its evaluation point and use the nested statements' own unwind edges for their effects. Include a negative control where the call precedes the assignment on one branch. [Classifier](../../src/panic_free.odin#L71), [statement entry](../../src/cfg.odin#L699), [branch walk](../../src/cfg.odin#L1432), [defer rule](../design.md#defer-statement).

## A compile-time when adds an unwind edge even for a scalar assignment — fixed

In the same program, replace the entire `if` with `when (true) { dst = value; }`. This also produces L0500. Replacing it with `dst = value; fmt.println(dst);` compiles. The classifier unconditionally returns false for `Stmt_When`, while the CFG walks just the selected statements. The selection itself has no runtime operation. Let those statements supply their own unwind edges, including any calls that can panic. [Classification](../../src/panic_free.odin#L101), [selected statement walk](../../src/cfg.odin#L1004), [when statement](../design.md#when-statement).

## Earlier findings and simplifications

- The unary path still accepts a float negation without checking for a user-defined operator. Fixed-array range initialization still falls outside the operation-level container check even when lowering duplicates an element through its copy hook. Signed division and remainder still require an unsigned result to pass the nonzero-constant test. The earlier report supplies probes for all three. [Earlier findings](panic_free.md#confirmed-specification-gaps).
- The per-graph map currently avoids repeated subtree walks when statements nest. If the CFG classifies each compound statement's condition and visits the children individually, recheck whether any statement is still classified repeatedly before retaining the map. This change also removes a source of disagreement between classification order and execution order. [Memoization](../../src/panic_free.odin#L12), [graph storage](../../src/cfg.odin#L224).
- Keep distinct questions for reading a value, naming its place, and the operation performed after its operands. Share the duplicated field and pointer-dereference rules through the existing place helper. A single pass through declaration bindings can check each initializer for a whole-local move once. Both changes preserve the conservative result for unsupported expressions. [Declaration checks](../../src/panic_free.odin#L29), [scalar reads](../../src/panic_free.odin#L159), [place checks](../../src/panic_free.odin#L224).

Reviewed the complete file and traced its CFG consumers in the working tree. The workspace compiler reproduced both new L0500 diagnostics and emitted LLVM IR for the control with the assignment before the call. The three earlier findings were checked by source inspection.
