# Review of `src/eval_containers.odin`

## Findings

### P2. Compile-time map insertion skips the key's `hash` — fixed

`map_find` only compares keys. For a single-entry literal it performs zero comparisons, so the evaluator runs neither half of the user-defined key policy. The emitted map insertion invokes `Key.hash` through the map's operation table. An assertion in that hash should fail compilation when the insertion executes during evaluation. [Evaluator lookup](../../src/eval_containers.odin#L57), [runtime hash thunk](../../src/emit_llvm_containers.odin#L135), [Maps](../design.md#maps), [Compile-time procedure evaluation](../design.md#compile-time-procedure-evaluation).

```loke
package main;
Key :: struct { n: int }
impl Key {
    hash :: proc(self, seed: uint) -> uint {
        assert(self.n != 1);
        return self.n.hash(seed);
    }
    equal :: operator(==) proc(a, b: Key) -> bool { return a.n == b.n; }
}
probe :: proc() -> int { m := map[Key]int{Key{n = 1} = 7}; return m.len(); }
RESULT :: probe();
main :: proc() { static_assert(RESULT == 1); assert(probe() == 1); }
```

The compiler accepts `RESULT == 1`. The executable panics in `hash` and exits with status 3. Correcting this requires honoring the key policy on the executed compile-time path. A linear representation for maps with built-in keys can still be appropriate.

### P2. Range membership calls a distinct integer's overloaded equality — fixed

`eval_range_contains` evaluates equality with the upper bound even for a half-open range. `eval_compare` can call a user operator on distinct integers, while the range contract uses only `<=` and `<`. Choose `<` or `<=` for the upper test from the `closed` field. This removes a comparison and preserves the specified order of the two operands. This range handling belongs with `in` expression evaluation. [Range evaluation](../../src/eval_containers.odin#L387), [evaluator comparisons](../../src/eval.odin#L1007), [Ranges](../design.md#ranges).

```loke
package main;
Number :: distinct int;
impl Number {
    equal :: operator(==) proc(a, b: Number) -> bool {
        assert(false);
        return int(a) == int(b);
    }
}
probe :: proc() -> bool { return Number(2) in Number(1) ..< Number(4); }
RESULT :: probe();
main :: proc() { assert(probe()); }
```

Folding `RESULT` fails with `L0343` in `equal`. Removing the `RESULT` declaration lets the same runtime call succeed with exit status 0.

### P3. Map-view diagnostic suggests another rejected operation — fixed

`m.keys()` on a compile-time path reports `L0341` and tells the user to iterate `m` itself. A direct `foreach (entry in m)` fails with `L0593` because map iteration order is unspecified. Remove the suggestion and give the reason for the compile-time restriction. Both diagnostics were reproduced with a one-entry `map[int]int`. [Map-view diagnostic](../../src/eval_containers.odin#L277), [Maps](../design.md#maps).

### P3. Map member insertions build a temporary value they discard — fixed

`map_entry_place` builds a zero value for each missing key. Both member forms already have the value to store, and both immediately overwrite that placeholder on a miss. For a nested aggregate this makes a second aggregate and charges it to the evaluator's memory budget. Let the member path append the evaluated key and value together after one lookup. Keep placeholder construction for callers that require a writable slot before providing its value. This also removes the member path's length comparison to detect a newly inserted entry. [Placeholder construction](../../src/eval_containers.odin#L102), [map member insertion](../../src/eval_containers.odin#L305), [assignment caller](../../src/eval_stmt.odin#L350).

## Structure and algorithms

- The compile-time container representation, literal handling, and operation dispatch have live callers. The interleaved map slice keeps allocation and relocation shared with dynamic arrays. A linear lookup is proportionate for built-in keys under the current step limit, and geometric growth avoids reallocating at every append. [Lookup](../../src/eval_containers.odin#L54), [growth](../../src/eval_containers.odin#L112), [evaluator dispatch](../../src/eval.odin#L1503).
- Literal deduplication and ordinary map operations share one lookup; dynamic-array insertions and ordered removals share one splice. Sorting invokes the same checked `core:slice` procedure as emitted code, which keeps the ordering of equal elements consistent. [Deduplication](../../src/eval_containers.odin#L37), [array operations](../../src/eval_containers.odin#L213), [sorting](../../src/eval_containers.odin#L162).
- The main dispatch owns receiver evaluation and the common memory check. The map dispatch owns map result construction and leaves general call and statement evaluation with the evaluator. The repeated sort and swap receiver check is local to two branches. [Container dispatch](../../src/eval_containers.odin#L131), [map dispatch](../../src/eval_containers.odin#L277), [compiler source map](../compiler-architecture.md#generics-compile-time-features-and-bootstrap).
