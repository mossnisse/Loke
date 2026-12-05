# Source review of `overload.odin`

Reviewed [the shared overload resolver](../../src/overload.odin) against [overload resolution](../design.md#operator-lookup-and-overload-resolution), [receiver forms](../design.md#receiver-forms), [arguments typed after inference](../design.md#arguments-typed-after-inference), and [C variadic parameters](../design.md#c_vararg). The resolver is needed for calls, methods, operators, and indexing. Its separation of candidate formation, ordering, and diagnostics gives those callers a common selection policy.

## Correctness

1. **High — An immutable receiver admits a mutating overload.** Receiver ranking accepts `self: inout` at the same adjustment rank as `self: ^` without testing whether the receiver is assignable. The method checker tests assignability only after a candidate wins. Grouping a read-only method with a mutating one makes a call on an immutable value parameter fail with L0391. In the example below, the direct `c.read()` emits LLVM IR and `c.bump()` gives L0358. Share a silent receiver-place check with final binding and keep the existing place diagnostic for a sole rejected mutator. Cover immutable parameters and the valid mutable-carrier receiver cases. [Receiver ranking](../../src/overload.odin#L275), [post-selection check](../../src/check_calls.odin#L460).

   ```loke
   package main;
   Counter :: struct { value: int }
   impl Counter {
       read :: proc(self: ^) -> int { return self.value; }
       bump :: proc(self: inout) -> int { self.value += 1; return self.value; }
       selected :: proc{read, bump};
   }
   observe :: proc(c: Counter) -> int { return c.selected(); }
   main :: proc() { observe(Counter{2}); }
   ```

2. **Medium — A C-variadic overload admits a constant its default type cannot represent.** Viability checks the default type's ABI eligibility and omits the conversion of the actual value. Calling `print("text", 18446744073709551616)` in the program below gives L0391. Direct `printf` gives L0352 because the constant cannot become `int`, and direct `other` emits LLVM IR. Test conversion to the default type before returning rank 3. The `..dyn I` ranking path already checks the same default-type conversion before declaring a candidate viable. [C-variadic viability](../../src/overload.odin#L368), [default conversion in view ranking](../../src/overload.odin#L323), [C-variadic binding](../../src/check_calls.odin#L897).

3. **Medium — A C-variadic overload admits names that its binder rejects.** Ranking resolves named fixed arguments and lets the C-variadic member compete. The binder requires positional arguments. Replacing the call below with `print(fmt = "text")` gives L0391. Direct `printf(fmt = "text")` gives L0371 and direct `other(fmt = "text")` emits LLVM IR. Apply the same name rule during ranking and binding. If fixed C-variadic parameters should support names under the general named-argument rule, extend the binder and document that behavior explicitly. [Named-slot ranking](../../src/overload.odin#L483), [C-variadic binding](../../src/check_calls.odin#L875), [named arguments](../design.md#named-arguments).

   ```loke
   package main;
   foreign import libc "system:legacy_stdio_definitions.lib";
   foreign libc {
       printf :: proc "c" (fmt: cstring_view, @(c_vararg) args: ..) -> i32 ---;
   }
   other :: proc(fmt: cstring_view, args: ..f64) -> i32 { return 0; }
   print :: proc{printf, other}
   main :: proc() { print("text", 18446744073709551616); }
   ```

## Simplification

- [L150](../../src/overload.odin#L150): **shrink**: `argument_needs_context` and `argument_can_wait` repeat conditional traversal, and the second calls the first again for each child. Use the same recursive predicate for both queries, with a waiting-only option that excludes capture literals.
- [L200](../../src/overload.odin#L200): **shrink**: `common_argument_type` checks and sets the agreed type separately for generic and concrete members. Have each branch supply the candidate type or skip a missing slot, then apply one agreement check. Keep the distinction between an absent parameter and one with an unresolved type.
- [L855](../../src/overload.odin#L855): **shrink**: `failing_tie_breaker` can compare each pair of maximal candidates once. Iterate the suffix after the current candidate and remove the self-comparison guard.

net: roughly -15 lines possible.

## Data structures and boundaries

- Conversion ranks form a partial order, with crossed vectors staying ambiguous. The indexed slices fit the positional data, and the two-pass viability and maximal-candidate scan is straightforward. Worst-case ordering compares pairs of viable candidates and scans their arguments, taking O(C² × A) for C viable candidates and A written arguments. A single running winner would lose incomparable candidates. Keep the current approach unless measurements on large groups show that an incremental set of maximal candidates would pay off. [Vector comparison](../../src/overload.odin#L630), [maximal-candidate scan](../../src/overload.odin#L729).
- Candidate formation already records runtime argument slots and filled parameters. Fixed-arity binding consumes them, while the variadic binding path reconstructs written arguments and redoes positional, named, and spread placement. Reuse the selected candidate's placement when binding through a group, or share placement between ranking and direct binding if that also removes code. Preserve source evaluation order and per-path error locations. This is the main duplication across the resolver boundary. [Candidate placement](../../src/overload.odin#L472), [chosen-call binding](../../src/check_calls.odin#L921), [direct variadic placement](../../src/check_calls.odin#L1234).
- The mutable-slice suggestion re-forms candidates for each strengthened argument, so an error path can repeat generic inference. The indexed argument slice and lazy rejection variants otherwise fit this workflow. Keep the diagnostic behavior unless profiling error-heavy input shows the retries are costly. [Lazy rejection](../../src/overload.odin#L28), [mutable-slice retry](../../src/overload.odin#L819).

Verification used a fresh Odin build with `-vet-unused -vet-shadowing`, then compiled the three group calls and their direct-call controls with `-emit-ll`. Each group call produced L0391 and each applicable direct-call control emitted IR. The full compiler suite was outside this review.
