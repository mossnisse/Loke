# Review of `src/transfer_facts.odin`

## Map views can carry thread-affine values into tasks

Save this as `case.loke`, build with `lokec case.loke -runtime=runtime` from the repository root and run the executable.

```loke
package main;
@(thread_affine) Window :: struct { handle: int }
read :: proc(xs: $T) { foreach (x in xs) { _ = x.handle; } }
main :: proc() {
    m := map[int]Window{1 = Window{7}};
    parallel { spawn read(m.values()); }
}
```

The Windows executable exited with 0. [Borrows crossing between tasks](../design.md#borrows-crossing-between-tasks) forbids even borrowing a `Window` into a task. Passing `m` and reading `x.value.handle` instead gives L0724. Passing `m.entries()` with the same field access succeeds. A task taking `m.iter()` without reading it also passes. An array of one `Window` gives L0724 directly, but its `reversed()` and `indexed()` adapters pass.

The same omission bypasses [the sharing rule](../design.md#sharing-with-tasks). This program writes through a mutable pointer in a shared view and the assertion passes.

```loke
package main;
read :: proc(xs: $T) { foreach (x in xs) { x^ += 1; } }
main :: proc() {
    n := 7;
    m := map[int]^mut int{1 = &mut n};
    v := m.values();
    parallel { spawn read(v); }
    assert(n == 8);
}
```

Removing `v`, passing `m` and iterating `xs.values()` in `read` gives L0729. A read-only `^int` control passes. Spawning twice with `v` gave L0641. The single task demonstrates a missed check without establishing a data race.

The [record walk](../../src/transfer_facts.odin#L268) follows fields and generic arguments. [Map views](../../src/iterate.odin#L315), [map cursors](../../src/iterate.odin#L286) and some [adapters](../../src/iteration_adapters.odin#L108) hold their source behind a raw pointer. Their checked borrow is recorded by [`is_view`](../../src/carrier_shape.odin#L14), with its source type in `info.key`. A separate [kind filter](../../src/transfer_facts.odin#L236) also misses the [mutable flag on a map cursor](../../src/iteration_mutable.odin#L29). For example, wrap `it := m.iter_mut();` on a `map[int]int` in `Box :: struct($T: type) { v: T }` and spawn an empty generic reader on the local `holder := Box(type_of(it)){it};`. Checking succeeds. Using `it := &mut m;` gives L0729.

Follow the borrowed source type of compiler-generated views in the existing walk. Keep ordinary unchecked addresses opaque. Check the view's own capability as [`carrier_is_mutable`](../../src/carrier_shape.odin#L27) does. Reaching a mutable borrow through a read-only adapter must stay a sharing hazard even when the adapter is moved. Keep diagnostic formatting separate from that decision since [`view_chain_text`](../../src/transfer_facts.odin#L176) describes a dynamic interface witness. Add the examples and direct controls to the [task transfer fixture](../../tests/err/parallel_task_transfers.loke#L20), including a moved read-only view and a directly passed mutable cursor.

## Repeated inline fields multiply the work at a join

The [pointee collector](../../src/transfer_facts.odin#L359) uses the current path to recognize a cycle. After popping a type, it walks that same type again in every sibling field. The [inline containment check](../../src/transfer_facts.odin#L401) follows the same edges again for each candidate pair in [root comparison](../../src/borrow_tasks.odin#L331).

For `R0 :: struct { p: ^int }`, followed by `R1 :: struct { a, b: R0 }` and so on through `Rn`, collecting pointees from `Rn` visits the same pointer field 2ⁿ times to add one object type. A negative containment query repeats that descent. These counts follow from the recursion. No wall-clock cost was measured.

Keep the active path for detecting malformed cycles and remember completed type IDs per [root collection](../../src/borrow_tasks.odin#L346). Skip a completed subtree because its pointees already belong to that root's set. For containment, cache completed negative results by outer and inner ID within the comparison. Preserve [storage equivalence](../../src/transfer_facts.odin#L432) for distinct types and pointer capabilities. Test visit counts for repeated siblings alongside the [invalid cycle and recursive pointer cases](../../tests/err/parallel_join_cycle.loke#L10).

## Structure and cost

- Keep the [two cache modes](../../src/transfer_facts.odin#L200) and the [inside-view visit bit](../../src/transfer_facts.odin#L221). A single type can occur directly and behind a read-only dynamic view. Those paths impose different restrictions even for a moved task argument. The [witness lookup](../../src/erased.odin#L435) depends on completed conversions, so retain the phase boundary. A set of visit keys can replace the boolean map, which stores only true.
- [Waker selection](../../src/transfer_facts.odin#L299) needs projection paths to distinguish siblings under [Releasing before the join](../design.md#releasing-before-the-join). Preserve that separate operation. For a struct with many fields, use the field slot directly after checking bounds and confirming the stored index, retaining the conservative fallback for incomplete shapes. The current loop scans the fields again for each [live carrier slot](../../src/borrow_tasks.odin#L250).
- The [storage walks](../../src/transfer_facts.odin#L349) serve only the [join overlap check](../design.md#overlap-at-a-join). Keep them beside their caller in a dedicated section or file. Share enumeration of inline children there to keep the two lists of kinds synchronized. The transfer walk follows pointees and witnesses and must keep its own traversal rules.

## Verification

Reviewed all 446 lines in the working tree based on `12503f56`. Built a fresh Windows compiler, ran the two programs above and checked the diagnostic controls and adapter variants with `-doc`. Linux execution, performance measurements and behavior after a fix remain unverified.
