# Review of `src/enums.odin`

## Findings

1. **P3 — A discard member silently consumes a representation without declaring a variant.** `resolve_enum_members` includes `_` in duplicate-representation checks and advances the implicit counter. `new_binding_symbol` returns `INVALID_SYMBOL` for `_`, so the member is absent from both `values()` and `from_int`. A scratch package containing the following assertions passed with `lokec -api`. Separately, `enum u8 { _ = 5, A = 5 }` reported `L0380` for a duplicate representation. The enumeration specification describes named variants, while the grammar permits the discard identifier without binding a name. Define whether enum bodies reject `_` or support it as an explicit representation reservation, then align diagnostics and tests with that decision. [Member resolution](../../src/enums.odin#L37), [binding creation](../../src/check.odin#L1463), [enumerations](../design.md#enumerations), [identifiers](../grammar.md#identifiers).

   ```loke
   package probe;

   E :: enum u8 { _, A }
   static_assert(E.values().len() == 1);
   static_assert(E.from_int(0) == .none);
   static_assert(u8(E.A) == 1);
   ```

2. **P3 — Compile-time membership can scan large enums repeatedly.** A constant `from_int` call or evaluator invocation scans all members in the worst case. Performing one such lookup per member can take quadratic work. The adjacent map builder already provides exact lookup for wide representations, but the switch checker rebuilds that map per switch. Measure a generated enum with repeated constant lookups before adding retained state. If the cost matters, reuse a semantic-lifetime representation index for large enums across the switch checker and single-value queries. Keep the declaration-order slice for `values()` and reflection, and retain the cheaper linear path for small enums if measurements support it. [Map builder and scan](../../src/enums.odin#L87), [constant call folding](../../src/enums.odin#L198), [evaluator call](../../src/eval.odin#L1463), [switch map construction](../../src/switch.odin#L68).

3. **P3 — Skip unnecessary arbitrary-precision increments.** Member resolution allocates a fresh big integer for `1` and computes `next` after each member, including the final member and cases where the following member has a valid explicit representation. Compute the implicit value when needed and reuse a single increment operand. Preserve the existing fallback to the implicit value when a written initializer fails, since that affects recovery diagnostics. Reuse the backing width and signedness already read during resolution for the implicit range check. [Member loop](../../src/enums.odin#L15), [integer allocation](../../src/bigint.odin#L73).

## Structure and duplication

The file owns enum declaration semantics, synthesized enum creation, and the two built-in member checks. Each entry point has production callers, and evaluation and LLVM lowering consume the checked call through their existing operation dispatch. Separate source and synthesized member construction keeps AST binding and diagnostics in the source path and gives compiler-created enums explicit symbols without manufacturing AST nodes. The declaration-order slice and temporary exact integer set serve their respective iteration and uniqueness checks. The overlapping membership traversals are covered in finding 2. [Synthesized enums](../../src/enums.odin#L118), [built-in dispatch](../../src/enums.odin#L148), [LLVM dispatch](../../src/emit_llvm_calls.odin#L46).

Verification used static inspection and scratch compiler probes for finding 1. No repository sources or tests were changed.
