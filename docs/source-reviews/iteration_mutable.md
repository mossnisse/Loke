# Review of `src/iteration_mutable.odin`

Reviewed at `a88166a4`. The focused probes used the workspace `lokec.exe -emit-ll`.

## Confirmed specification gap

### P2. Reversed mutable traversal can pass an immutable value to an `inout` receiver — fixed

`check_mutable_protocol_foreach` checks assignability against the forward `iter_mut` receiver. It then selects `iter_mut_reverse` and discards the receiver mode returned by validation. Lowering uses the selected method's actual mode, so an `inout` reverse method can receive a place the checker considers immutable. Check assignability against the selected method after selecting the direction. Stored `reversed()` views also need attention because their construction discards the reverse receiver mode before creating a non-`inout` forwarding member. A mutable adapter borrowing a source cannot supply an exclusive receiver from an immutable place. [Loop checking](../../src/iteration_mutable.odin#L56), [adapter checking](../../src/iteration_adapters.odin#L184), [selected call lowering](../../src/emit_llvm_iteration.odin#L549), [receiver forms](../design.md#receiver-forms), [by-reference iteration](../design.md#by-reference-iteration).

```loke
package main;

Source :: struct { count: int }
Cursor :: struct {}
impl Source {
    Element :: int;
    iter :: proc(self) -> Cursor { return Cursor{}; }
    iter_reverse :: proc(self) -> Cursor { return Cursor{}; }
    iter_mut :: proc(self) -> Cursor { return Cursor{}; }
    iter_mut_reverse :: proc(self: inout) -> Cursor {
        self.count += 1;
        return Cursor{};
    }
}
impl Cursor {
    next :: proc(self: inout Cursor) -> Option(^mut int) { return .none; }
}
inspect :: proc(source: Source) {
    foreach (&mut value in source.reversed()) { value += 1; }
}
main :: proc() { inspect(Source{0}); }
```

The loop compiles and the IR calls `Source.iter_mut_reverse` with the address of `source`. Storing `source.reversed()` first also compiles. Replacing the loop with `_ = source.iter_mut_reverse();` reports `L0358` because a value parameter is immutable. Forward mutable traversal is accepted as expected.

## Simplification and structure

- **Validate the receiver signature once.** `mutable_iteration_receiver` runs the common signature predicate twice on every value or borrowed receiver. Determine the declared mode once, reject unsupported modes, and run the existing signature predicate with that mode. Keep the receiver decision available to both the loop and the adapter. The shared predicate should continue to own arity, result, calling convention, and parameter validation. [Mutable receiver validation](../../src/iteration_mutable.odin#L104), [common validation](../../src/iterate.odin#L445).
- **Skip lookup once an associated type is missing.** `mutable_protocol` looks up and resolves `iter_mut` even after `Element` or `Mut_Iterator` returned `INVALID_TYPE`. Move the final lookup after the existing guard. Keep both associated-type queries, since they can trigger type derivation, and leave the direction-specific receiver test in mutable traversal. [Protocol discovery](../../src/iteration_mutable.odin#L94), [associated-type lookup](../../src/iterate.odin#L493).
- **Keep the synthesized iterator types and common pattern binder.** Maps need distinct read-only key and mutable value loans, while sequences hand back one mutable element pointer. The two constructors use the existing cursor representations and publish their members once per type through `contributed`. That type-local bit and the fixed-size member lists fit the bounded work. Direct loops, explicit `iter_mut()` calls, and adapter traversal need their current entry points. The existing shared binder keeps destructuring policy out of iterator construction. [Contribution](../../src/iteration_mutable.odin#L6), [map cursor](../../src/iteration_mutable.odin#L25), [sequence cursor](../../src/iteration_mutable.odin#L39), [pattern binding](../../src/iteration_foreach.odin#L305), [compiler architecture](../compiler-architecture.md#checking-and-language-features).
