# Follow-up review of `overload.odin`

## New finding

**Generic rejection diagnostics number arguments after removing compile-time arguments.** The following call produces L0392 with the note “argument 1 is `untyped bool` where `int` is wanted”. The boolean is the second argument.

```loke
package main;
f :: proc($T: type, x: int) {}
main :: proc() { f(int, true); }
```

Inference removes the first argument. The instantiated candidate then stores the runtime index in `Rejected_Argument`. The diagnostic uses that index both to fetch the correct expression and to print its position. Preserve both indices or translate the printable index using the compile-time argument mask when wrapping a rejected generic candidate. Cover a call with a compile-time argument preceding a rejected runtime argument. Reproduced with the workspace compiler and `-emit-ll`. [Runtime argument filtering](../../src/generic.odin#L1858), [candidate construction](../../src/overload.odin#L599), [diagnostic formatting](../../src/overload.odin#L435).

## Earlier findings checked against current source

| Finding | Current evidence and change |
| --- | --- |
| Immutable receiver competes for a mutating overload | Receiver ranking gives both borrowing and mutating modes the adjustment rank. Assignability and packed-field addressability are checked after selection. Use the same place eligibility during ranking and preserve the targeted diagnostic for a sole mutator. [Ranking](../../src/overload.odin#L275), [binding](../../src/check_calls.odin#L460). |
| Unrepresentable constant competes for a C-variadic overload | The candidate checks the default type's ABI eligibility. Binding additionally materializes the constant into that type and can fail. Check representability during ranking as the variadic interface path already does. [C-variadic ranking](../../src/overload.odin#L368), [interface ranking](../../src/overload.odin#L323), [binding](../../src/check_calls.odin#L897). |
| Named fixed arguments compete for a C-variadic overload | Candidate formation resolves a fixed name to a slot, while the binder rejects every named argument. Give both paths the same rule and preserve the positional-only diagnostic if that rule is retained. [Ranking](../../src/overload.odin#L483), [binding](../../src/check_calls.odin#L875). |

These three discrepancies are visible in the current source. The [earlier report](overload.md#correctness) contains reproductions and direct-call controls. Only the new generic diagnostic reproduction was executed for this follow-up.

## Structure and simplification

- Keep the shared resolver and its division between candidate formation, ordering and diagnostic formatting. Positional slices suit ranks and slot assignments. A running winner could discard an incomparable candidate needed for ambiguity reporting. The pairwise scan is reasonable for small groups. Its worst case scans every candidate against every other one and compares all argument ranks per pair. [Selection](../../src/overload.odin#L729), [language rules](../design.md#operator-lookup-and-overload-resolution).
- The most consequential duplication is argument placement. Fixed-arity binding already uses the selected candidate's slots. Variadic binding reconstructs argument placement, including the first-spread boundary. Share placement facts between ranking and binding and retain source evaluation order. [Candidate placement](../../src/overload.odin#L472), [chosen-call binding](../../src/check_calls.odin#L921), [variadic placement](../../src/check_calls.odin#L1234).
- Classify an expression's need for context and eligibility to wait in one recursive walk. On nested conditionals, the waiting predicate repeatedly traverses a child to establish its need for context. Preserve capture literals' distinct behavior. [Context predicates](../../src/overload.odin#L152).
- Compare each unordered pair of maximal candidates once in the ambiguity diagnostic. Both directions yield the same answer to the crossed-rank question. The generic and concrete arms of `common_argument_type` can also share the final type-agreement check while preserving the distinction between missing and unresolved parameters. [Ambiguity explanation](../../src/overload.odin#L855), [common context](../../src/overload.odin#L200).
