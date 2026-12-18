# Review of `core/sync`

Covers `sync.loke` at `a5426098`. Nothing here is wrong or slow; the findings shorten the source and fill the generated interface.

## Findings

### P3. Orderings are written with their type where the selector alone is accepted

Every default is `$order: Memory_Order = Memory_Order.Sequentially_Consistent`, ten times, which pushes [`store`](../../core/sync/sync.loke#L82), [`exchange`](../../core/sync/sync.loke#L90) and the five read-modify-writes ([`add`](../../core/sync/sync.loke#L114) to `bit_xor`) onto four-line signatures, in the source and again in `api.loki`. The bodies qualify `Memory_Order.Acquire` and `Once_State.Running` the same way at every call. An [implicit selector](../design.md#implicit-selector-expression) is accepted in each position: a `$order: Order = .Relaxed` default compiles and is used when omitted, and `state.compare_exchange(.Running, .Parked, .Acquire, .Acquire)` on an `Atomic` of an enum compiles and runs (both probed from outside the package). `core:mem` already writes `policy: Failure_Policy = .Panic`. With the selector each read-modify-write is one line of signature:

```loke
add :: proc(self: ^, value: T, $order: Memory_Order = .Sequentially_Consistent) -> T {
```

About fifteen lines go from the source and as many from the interface. The one call that names the intrinsic directly, in [`claim`](../../core/sync/sync.loke#L234), was not probed.

### P3. `park` is written twice with the same first half

The [Windows](../../core/sync/sync.loke#L310) and [Linux](../../core/sync/sync.loke#L354) `park` open with the same four lines: the compare-exchange that marks the state `Parked`, and the return when another state stopped it. Only the sleep differs. Hoist the mark into one `park` outside the `when`, and leave each branch a `sleep_while_parked(state)` holding its loop. The comment on the marking is then written once, and the two system-specific comments say only what differs: the lock held across the check on Windows, the kernel's comparison on Linux.

### P3. Seven operations and one supported type are missing from the documentation

A doc comment documents the one item below it ([Doc comments](../design.md#doc-comments)). "The five read-modify-writes, each answering the *previous* value" sits on [`add`](../../core/sync/sync.loke#L113), so `sub`, `bit_and`, `bit_or` and `bit_xor` are bare in `api.loki` and in hover, and `load` and `store` have nothing at all. The spec's [table](../standard-library.md#atomic-operations-and-once) has a line for each, including which orderings each accepts and that `add` and `sub` wrap, none of which the interface says. A `///` line each is enough.

`Atomic`'s own [doc comment](../../core/sync/sync.loke#L44) lists the atomic types without `Option(^T)`, which the spec names as the way to hold a pointer that starts empty.

### P3. Small inconsistencies

- [`value`](../../core/sync/sync.loke#L69) is `@(public, synchronized)`. The package is `@(public)`, `thread.Mutex` writes `@(synchronized) value: T` for the same kind of field, and `api.loki` prints it without `public`.
- [`Once.do`](../../core/sync/sync.loke#L202) spells its receiver `self: ^Once`; the rest of the block writes `self: ^`.

## Structure and cost

- `Atomic`'s methods are one intrinsic call each with a `$` ordering, which is the least that keeps the ordering constant across the call. `compare_exchange` turning the intrinsic's `Option` into `(observed, swapped)` is the one place with logic, and `claim` rightly bypasses it to use `or_else`.
- `Once` as one `u32` with a `Parked` mark, a short spin, and on Windows one process-wide lock and condition is a measured design ([comments.md](../comments.md#tasks-that-borrow-joined-by-their-block), "A waiting `Once` blocks"). A `Once` nothing waits on settles with one exchange. Nothing to change.
- `fire` and `Lazy.fill` are the same four lines around different calls. Sharing them needs `fire` to take a capturing callable that writes the slot; the duplication is cheaper than that.
- `wake_parked` takes a `state` it does not use on Windows, to keep one call in `settle`. Fine.
- The kernel32 and futex declarations repeat `core:thread`'s because `core:thread` imports this package and a symbol must be declared with one type everywhere.
- Not verified: the Linux branch, and the selector inside the package's own call to `atomic_compare_exchange`.
