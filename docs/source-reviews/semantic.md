# Review of `src/semantic.odin`

## A borrowed method and its pointer signature get different types

[Receiver forms](../design.md#receiver-forms) gives the unbound method below the procedure type `proc(^Cell) -> int`. The checker rejects the assignment with L0310, printing that same type on both sides. Reversing the declarations to `f := read_free; f = Cell.read;` succeeds. Declaring `f: proc(p: ^Cell) -> int = Cell.read;` also accepts the subsequent assignment. Neither scalar result needs an [inferred contract](../../src/proc_contracts.odin#L16).

```loke
package main;
Cell :: struct { n: int }
impl Cell { read :: proc(self: ^) -> int { return self.n; } }
read_free :: proc(p: ^Cell) -> int { return p.n; }
main :: proc() { f := Cell.read; f = read_free; }
```

The [signature builder](../../src/check.odin#L1080) records a borrowed `Cell` for the method and a value of type `^Cell` for the free procedure. [Interning](../../src/semantic.odin#L1213) distinguishes both representations, and [conversion](../../src/semantic.odin#L1535) bridges them in only one direction. The [type printer](../../src/types.odin#L696) displays them alike. In separate checks both `static_assert(type_of(Cell.read) == type_of(read_free));` and the corresponding comparison of their `typeid_of` values fail.

Use the pointer signature for the method's procedure-value identity. Preserve the [implicit address and explicit pointer forms](../../src/check_calls.odin#L686) for a stored method separately from that identity. Simply accepting the reverse assignment would still leave two type IDs. Extend the [receiver tests](../../tests/run/receiver_borrows.loke#L90) with both assignment orders, both identity checks, and calls through an inferred method with a value and its address. Keep result contracts and parameter effects in the comparison.

## The FIFO worklist retains consumed entries until it empties

The [queue](../../src/semantic.odin#L1355) has a membership mask, so at most `count` items can be pending. Its array grows with **total wakeups** while any item remains queued. [Popping](../../src/semantic.odin#L1394) advances the head and [waking](../../src/semantic.odin#L1372) appends after the spent prefix. In a standalone Odin probe using these procedures, seeding 0 and 1, then popping and waking the popped item 1,000 times left two live items, length 1,002 and capacity 1,024. The latest-first mode retained length and capacity 2.

Use a circular buffer of `count` slots with a head and live count. FIFO removes the head, latest-first removes the tail, and both append at the tail. Preserve duplicate suppression, wake order and the empty check for a zero-sized list. The [forward solver](../../src/borrow_tables.odin#L317) and [summary solver](../../src/borrow_program.odin#L137) may wake earlier items again before draining. Add the alternating two-item probe beside the [convergence test](../../src/front_end_test.odin#L2507). The worklist and its operations form a self-contained unit separate from symbol and type storage.

## Simplification and boundaries

- Remove [`Symbol.owner_proc`](../../src/semantic.odin#L595) and its assignments on [parameters](../../src/check.odin#L1355) and [case bindings](../../src/switch.odin#L406). No reader of that field was found. Keep [`Scope.owner_proc`](../../src/semantic.odin#L757). The [lookup](../../src/check_expr.odin#L389) returns the defining scope and the [capture check](../../src/check_expr.odin#L418) reads the procedure from it.
- Key the [predeclared type initializers](../../src/semantic.odin#L962) by their existing IDs as the [name table](../../src/types.odin#L503) does. The current length assertion misses a swap between equal-sized lists of entries. Retain the target-dependent widths and check that every nonzero slot is initialized.
- [Anonymous records](../../src/semantic.odin#L1612) and [anonymous unions](../../src/semantic.odin#L1697) repeat the same bucket search, length check and ordered comparison. Share the search over `Anon_Member` with a small accessor for the field symbol or variant pair. Keep construction separate since records also intern the positional counterpart. Retain exact comparison after hashing and defer creating field symbols until a miss.
- Correct the [allocation helper comment](../../src/semantic.odin#L501). Its three cases cover `try_box`, `unsafe.try_new` and `try_make`, as [Allocation failure](../design.md#allocation-failure) lists. The comment still mentions `try_new_clone`.

## Verification

Reviewed the complete file at `a2030e95`. A fresh Windows build checked the procedure examples with `-doc`. The worklist experiment used the unmodified declarations and procedures from lines 1351–1404 in a standalone Odin program. It measured array length and capacity only. No compiler-wide performance measurement or runtime method call was made.
