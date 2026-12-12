# Review of `src/select.odin`

## A block local can change which source branch exists

The checker selects 2, even though `size_of(byte)` at package scope is 8 after selection. Renaming just the local restores 1. The [condition rule](../design.md#when-statement) requires the condition to wait for the possible shadowing declaration. Without the assertion this can silently compile the wrong branch.

```loke
package main;
width :: proc() -> int {
    { byte := 1; _ = byte; }
    return size_of(byte);
}
when (width() == 8) { SELECTED :: 1; } else { SELECTED :: 2; }
when (true) { byte :: i64; }
static_assert(SELECTED == 1);
main :: proc() {}
```

[Local declarations](../../src/select.odin#L815) add names to `w.bound`. [Leaving a block](../../src/select.odin#L878) keeps them there, so [lookup](../../src/select.odin#L462) skips the later use. Restore the binding stack length when ordinary blocks, control headers and switch cases end. Keep the selected statements of a procedure-scope `when` in their enclosing scope.

## Caller names hide dependencies inside a callee

Replace `width` above with the two declarations below and use `ask(1)` in the condition. The checker again selects 2. Renaming only the parameter to `arg` restores 1.

```loke
width :: proc() -> int { return size_of(byte); }
ask :: proc(byte: int) -> int { return width(); }
```

[`unresolved_in_symbol`](../../src/select.odin#L631) switches to the declaration's location but retains the caller's bound names while reading it. Restoring the length on exit cannot fix entry. Start each package declaration with a fresh visible range in the binding stack and restore the old range afterwards. Keep the visited symbol set for recursion. The same range must govern [receiver probing](../../src/select.odin#L574).

## A procedure group hides its members' dependencies

The checker selects 2 here too. Calling `width(1)` directly restores 1. A group with only `width` also fails.

```loke
package main;
width :: proc(x: int) -> int { return size_of(byte); }
width64 :: proc(x: f64) -> int { return 64; }
ask :: proc{width, width64};
when (ask(1) == 8) { SELECTED :: 1; } else { SELECTED :: 2; }
when (true) { byte :: i64; }
static_assert(SELECTED == 1);
main :: proc() {}
```

[Group member names](../../src/ast.odin#L634) have no [expression children](../../src/ast.odin#L1656), so the [fallback walk](../../src/select.odin#L517) misses them. Add a group case that waits for pending member declarations and follows the procedures the call can select. Share the package versus type lookup rule with [group resolution](../../src/check.odin#L784), without committing a signature before its dependencies settle. Test direct and [grouped calls](../design.md#explicit-procedure-overloading) against the same assertion.

## A loop variable hides its own iterable

The checker reports L0315 on the second `items`. Naming the loop variable `item` and changing the body to match makes the program pass.

```loke
package main;
ask :: proc() -> int {
    total := 0;
    foreach (items in items) { total += items; }
    return total;
}
when (ask() == 7) { SELECTED :: 1; } else { SELECTED :: 2; }
when (true) { items :: [1]int{7}; }
static_assert(SELECTED == 1);
main :: proc() {}
```

The [dependency walk](../../src/select.odin#L839) binds the element before reading the iterable. Follow the [checker order](../../src/iteration_foreach.odin#L28) and restrict those names to the body.

## An inactive branch can stall its own caller

The checker reports L0389 because `OTHER` is pending. Replacing the inactive reference with an undeclared name that no branch supplies makes the program pass. Neither spelling affects the result.

```loke
package main;
width :: proc() -> int {
    when (false) { return OTHER; }
    return 7;
}
when (width() == 7) { OTHER :: 1; }
static_assert(OTHER == 1);
main :: proc() {}
```

The [walk visits both branches](../../src/select.odin#L845) where [statement checking](../../src/check_stmt.odin#L314) follows only the selected branch. Follow a settled choice when one is available. For an unchecked body, rule out the inactive branch when the condition is already known, including a literal `false`. A generic condition may still need its arguments. Keep a test where changing `false` to `true` exposes the real dependency cycle.

## An array key is mistaken for a field name

The checker reports L0315 for `SLOT`. Writing `[3]bool` directly in the literal succeeds. The spelling `YES : Flags : {SLOT = true};` fails too.

```loke
package main;
Flags :: [3]bool;
YES :: Flags{SLOT = true};
when (YES[2]) { SELECTED :: 1; } else { SELECTED :: 2; }
when (true) { SLOT :: 2; }
static_assert(SELECTED == 1);
main :: proc() {}
```

[Literal classification](../../src/select.odin#L893) gives up on a named type in a reached declaration and on an omitted literal type. [The syntax fallback](../../src/ast.odin#L797) then treats the bare key as a field. Follow settled aliases to the [array syntax](../design.md#fixed-arrays) and pass a declaration's explicit type down to a contextual literal. Preserve the [record control](../../tests/run/when_composite_key_condition.loke#L10), where waiting on a field label would invent a dependency.

## Structure and cost

- [Flattening](../../src/select.odin#L32) and [pending collection](../../src/select.odin#L75) descend the same selected blocks. [Indexing branch names](../../src/select.odin#L103) and [visiting conditions](../../src/select.odin#L221) each build a fresh pending list. Collect the pending nodes alongside the active items and reuse one ordered list per file for the round. Keep newly reachable nested conditions for the next round, after declarations have been prepared. Preserve the [unchanged active slice](../../src/select.odin#L23).
- The [pending name maps](../../src/select.odin#L109) are allocated in the semantic arena and discarded each round. A chain exposing one declaration per round can recreate a shrinking set of names quadratically. Reuse cleared maps between rounds, keeping the previous view intact until every package has been visited. Keep [import closure traversal](../../src/select.odin#L196) separate from the syntax walk. Its visited set prevents repeated visits through shared dependencies. Measure before adding a closure cache that must track new imports.
- The [activation driver](../../src/packages.odin#L46) needs the distinction between pending, rejected and false conditions. Keep the [shared boolean check](../../src/select.odin#L343) and [two-phase stall reporting](../../src/select.odin#L268). Separate the lexical dependency walk from the package activation routines so binding lifetime and the resolver's scope rules can be tested together.

## Verification

Reviewed the complete file at `a2030e95`. A fresh Windows build checked these cases with `-doc`. For the first three cases the assertion failed with L0387 and `static_assert(SELECTED == 2 && size_of(byte) == 8);` passed. The indicated controls were checked individually. The examples concern compile-time diagnostics and selection. Cost estimates follow from the source.
