# Review of `core/thread`

Covers `thread.loke`, `channel.loke`, `ring.loke`, and `pool.loke` at `a5426098`.

## Findings

### P2. The channel's slot index divides twice per item — fixed

[`Channel_State.slot`](../../core/thread/channel.loke#L71) computes `(self.head + offset) % self.slots.len()`. The length is not a constant, so this is a signed 64-bit division, and it runs under the lock once in every [`push`](../../core/thread/channel.loke#L98) and once in every [`pop`](../../core/thread/channel.loke#L105). Every caller passes an offset below the length: `push` is reached only with `count < len`, and the largest offset written is `len - 1` for the new head of an urgent push. So `head + offset` is below `2 * len` and one conditional subtraction is the whole wrap, as [`Ring.next`](../../core/thread/ring.loke#L88) already does it:

```loke
slot :: proc(self: ^, offset: int) -> int {
	at := self.head + offset;
	return at - self.slots.len() if at >= self.slots.len() else at;
}
```

Measured on the i5-9600K at `-opt=speed` with a copy of the ordinary `push` and `pop` over `[dynamic]Option(int)`, capacity 7, two items pushed and popped per round, medians of five runs: 18 ns per item with `%`, 3 ns with the comparison. The library's uncontended `try_send` plus `try_receive` took 45 to 55 ns per item in the same program, so the two divisions are about a third of it, and all of it is time the lock is held. The change keeps the lock, the conditions and the queue order as they are.

### P2. On Linux every wake is a system call, whether or not a thread sleeps — fixed

The Linux [`rt_wake_one`](../../core/thread/thread.loke#L172) and [`rt_wake_all`](../../core/thread/thread.loke#L178) add one to the condition word and then always call `futex`. The lock beside them avoids exactly this: [`rt_unlock`](../../core/thread/thread.loke#L149) enters the system only when the word says a thread may be asleep. The callers wake unconditionally, which [comments.md](../comments.md#a-channel-keeps-its-own-queue-and-wakes-one-waiter) justifies with "a wake with no sleeper costs little", a Windows measurement where the condition variable checks its own word in user mode. On Linux an uncontended [`commit`](../../core/thread/channel.loke#L280), [`receive`](../../core/thread/channel.loke#L322), [`try_receive`](../../core/thread/channel.loke#L338), pool [`submit`](../../core/thread/pool.loke#L102), and every [changed monitor guard](../../core/thread/thread.loke#L579) therefore pay one system call each. This is read from the code, not measured: no Linux run was made for this review.

The condition word is 64 bits and the futex compares only its low half, so the high half can count sleepers and the fix stays inside the two Linux procedures, serving monitors, channels and pools at once:

```loke
@(private) SLEEPER :: uintptr(1) << 32;

rt_sleep :: proc(condition: rawptr, lock: rawptr, ...) {
	word := futex_word(condition);
	seen := word.add(SLEEPER);          // registers and reads the count in one step, under the lock
	rt_unlock(lock);
	futex_wait(condition, seen);
	_ = word.sub(SLEEPER);
	rt_lock(lock);
}

rt_wake_one :: proc(condition: rawptr) {
	word := futex_word(condition);
	if (word.load() < SLEEPER) { return; }
	_ = word.add(1);
	futex_wake(condition, 1);
}
```

Why no wake is lost: every caller of `rt_sleep` holds the lock, and every waker changes the state under that lock and wakes after releasing it. A sleeper that could miss the change checked its condition before the waker locked, so its `add(SLEEPER)` precedes the waker's unlock and the waker's sequentially consistent `load` sees it. A sleeper that registers after that `load` took the lock after the change and has seen it. A count left high by a sleeper between its wake and its `sub` only costs a call. If the low half ever carries after 2^32 wakes, the high half stays one too large and every later wake makes the call it makes today.

### P2. The Linux half imitates Win32 signatures, so every call site carries Win32's placeholders — fixed

Windows binds `CreateThread`, `WaitForSingleObject`, `CloseHandle`, `SleepConditionVariableSRW` and `GetActiveProcessorCount` as they are. Linux then defines [procedures of the same names and parameter lists](../../core/thread/thread.loke#L85): `rt_create_thread` ignores four of its six parameters, `rt_wait` ignores a timeout and returns a constant, `rt_close` is a stub returning 1, [`rt_sleep`](../../core/thread/thread.loke#L161) ignores two parameters and returns a constant, and `rt_processor_count` ignores a group and narrows to `u32` so that [`processor_count`](../../core/thread/thread.loke#L213) can widen it and repeat the same `> 0` test. The package's own code pays for the shape: `rt_create_thread(nil, 0, entry, frame, 0, nil)` three times ([`spawn_with`](../../core/thread/thread.loke#L291), [`Task_Scope.start`](../../core/thread/thread.loke#L363), [`Pool.init`](../../core/thread/pool.loke#L77)), `rt_sleep(…, INFINITE, 0)` four times, and a wait followed by a close in [`join`](../../core/thread/thread.loke#L233). The comment "so the callers above serve both targets" also points the wrong way: the callers are below.

Name the four operations the package needs and define each per system:

```loke
start_thread :: proc(entry: Thread_Entry, parameter: rawptr) -> int   // zero: none started
join_thread  :: proc(handle: int)                                     // waits and releases
sleep        :: proc(condition: rawptr, lock: rawptr)
processors   :: proc() -> int
```

On Windows each is a one- to three-line wrapper, and `INFINITE` and `ALL_PROCESSOR_GROUPS` move inside the branch that uses them. On Linux the bodies stay and lose their placeholders, and `rt_close` goes. None of the four is on a fast path (starting, joining, about to sleep), so the added call on Windows costs nothing that matters; `rt_lock`, `rt_unlock` and the wakes keep their direct bindings. The foreign declarations must stay `rawptr`: a second declaration of `AcquireSRWLockExclusive` taking `^sync.Atomic(uintptr)` is rejected with `L0600` against `core:sync`'s, which a probe confirmed.

`pool.loke` writes `rawptr(&state^.word.value)` fourteen times and the two condition words six more. Three private procedures on `Pool_State` (`lock`, `unlock`, and `sleep(condition)`) would leave [`wait_for`](../../core/thread/pool.loke#L113), [`run_next`](../../core/thread/pool.loke#L190) and [`pool_worker`](../../core/thread/pool.loke#L221) reading as the protocol they implement. The pool takes the lock per task, not per item, so the extra call is not a cost there either.

### P2. `spawn` has no documentation; its text is a maintainer comment on a private procedure — fixed

The package's main entry point is [`spawn :: proc{spawn_with, spawn_plain}`](../../core/thread/thread.loke#L315) with nothing above it. What a user needs (the argument is moved in, a borrow must be of process-lifetime storage, both cross threads, running out of memory or threads panics) is a `//` comment on [`spawn_with`](../../core/thread/thread.loke#L277). `api.loki` therefore shows `spawn` bare and its two members under "Private to the package, but a public declaration names it", and hover shows nothing. `core:container` documents the set itself, as [`Deque.append`](../../core/container/deque.loke#L170) does. Move the user-facing sentences into a `/** */` on `spawn`, keep the two spec citations in a `//` line under it, and regenerate `api.loki`.

### P3. An endpoint's last drop wakes both sides, and only the other one can be waiting — fixed

[`Sender.release`](../../core/thread/channel.loke#L287) and [`Receiver.release`](../../core/thread/channel.loke#L353) call [`wake_all`](../../core/thread/channel.loke#L208), which wakes `not_empty` and `not_full`. A thread waiting on `not_full` is inside `commit`, which borrows a `Sender`, so the sender count cannot have reached zero while one waits; the same holds for receivers and `not_empty`. The last sender needs to wake receivers only and the last receiver senders only, which is also what the [lifecycle table](../standard-library.md#channels) says. Make the two wakes `wake_receivers` and `wake_senders`, have each `release` call one and [`close`](../../core/thread/channel.loke#L181) both. One wake call per side closing goes, which on Linux is a system call today.

### P3. Two private maximum constants guard what checked arithmetic already stops — fixed

[`MAX_ENDPOINTS`](../../core/thread/channel.loke#L223) exists so that both `fork`s can panic before `senders += 1` overflows, and [`MAX_INT`](../../core/thread/ring.loke#L47) so that [`Ring.init`](../../core/thread/ring.loke#L73) can panic before `capacity + 1` does. Both additions are checked and panic on their own ([Integer overflow](../design.md#integer-overflow)); a guard held across the panic unlocks on the unwind. The endpoint count would need 2^63 live or forgotten endpoints. The ring's test catches one value: `init(MAX_INT - 1)` already reports the allocator's failure, not "capacity is too large". Remove both constants and the three tests; the spec's "a count that would overflow panics first" and "one too large to allocate, panics" still hold.

### P3. `Ring.drain` needs no flag — fixed

[`drain`](../../core/thread/ring.loke#L97) sets `finished`, defers a second `drop_queued` guarded by it, calls `drop_queued`, and sets the flag. A second call on an empty ring compares `head` with `tail` and returns, so the flag buys nothing:

```loke
drain :: hook(drop) proc(self: inout) {
	defer self.drop_queued();
	self.drop_queued();
}
```

### P3. `try_receive` asks whether the queue is empty twice — fixed

[`try_receive`](../../core/thread/channel.loke#L330) tests `queue.count == 0`, then calls `pop`, which tests it again, and supplies an `or_else return .empty` that cannot run. Let `pop`'s answer carry the test, as `receive` does:

```loke
item := queue.pop() or_else return (.closed if queue.ended(queue.senders) else .empty);
```

### P3. The ring spells every ordering in full — fixed

`ring.loke` writes `sync.Memory_Order.Acquire`, `.Release` or `.Relaxed` eleven times. An ordering is an enum argument, and an [implicit selector](../design.md#implicit-selector-expression) fills a `$order` parameter: `ring.head.load(.Acquire)` compiles and runs (probed with `load`, `store`, `exchange`, `compare_exchange` and `fence`). The spec's [listing of the algorithm](../standard-library.md#the-ring-algorithm) already writes them that way, so the source would read line for line as the listing does.

### P3. The spec's listings have drifted from the source — fixed

- [The ring algorithm](../standard-library.md#the-ring-algorithm) declares `size: uint`, `tail` and `head` as `sync.Atomic(uint)`, and `uint` indices in both endpoints. The [source](../../core/thread/ring.loke#L20) has no `size` field, reads `slots.len()` in [`next`](../../core/thread/ring.loke#L88), and uses `int` throughout. The algorithm is the same; update the listing and the `next(p)` sketch, since an index into a dynamic array is an `int`.
- The signature block that opens [`core:thread`](../standard-library.md#corethread) lists `send` and `try_send` but not `send_urgent` and `try_send_urgent`, nor `Receiver.iter`.
- `tests/model/ring_measure.loke` describes its 16-byte variant "as the library's `Ring_Slot(int)` is"; the library has had `Uninit(T)` slots since.

### P3. Small inconsistencies — fixed

- [`can_send`](../../core/thread/channel.loke#L61) and [`can_receive`](../../core/thread/channel.loke#L66) spell their receiver `self: ^Channel_State(T)`; every other procedure of the block writes `self: ^`.
- [`spawn_plain`](../../core/thread/thread.loke#L304) copies `entry` into a local only to `move` it. `spawn_with(run_plain, entry.clone())` says the same in one line (the shape compiles in a probe).
- `Mutex`'s [doc comment](../../core/thread/thread.loke#L381) omits what `Monitor`'s states and the spec promises: the zero value is unlocked and holds `T`'s zero.
- [`Task_Scope.start`](../../core/thread/thread.loke#L359) names `wanted` for one use.

## Structure and cost

- The channel's `Mutex` with two conditions, one wake per item, and its own ring of slots are measured choices recorded in [comments.md](../comments.md#a-channel-keeps-its-own-queue-and-wakes-one-waiter); nothing here reopens them. `commit` is one body for four sends, and the wakes all follow the unlock.
- The ring follows the spec's listing step for step, with the orderings the model checked. No change to its algorithm is proposed.
- `Option(T)` slots in the channel against `Uninit(T)` in the ring: considered and left. The option lets the generated drop release what is queued and lets `shift` use `exchange`; `Uninit` would save a tag per slot for a `T` without a niche and cost a drop hook like the ring's.
- Building `Monitor` over `Mutex` would remove about ten duplicated lines (`lock`, `get`, the unlock) and move the public `value` field a level down. Not worth an interface change.
- [`Monitor_Guard.read`](../../core/thread/thread.loke#L559)'s call through a procedure-typed local looks like a candidate for removal and is not: a probe returning `(^T)(rawptr(&self.m.value))` directly compiled a use of the result after the guard's drop.
- The pool on a raw lock word, not a `Mutex(T)` as the channel has: `pending` lives in each block's scope and `run_next` releases the lock mid-procedure, so a guard would have to be dropped and retaken across calls. The raw word fits; the finding above only shortens how it is written.
- Merging the two `fork`s and the two `release`s into one body each was considered. It needs a side selector for a five-line body and saves under ten lines.
- `core:sync` repeats four of the kernel32 bindings and the futex constants. `core:thread` imports `core:sync`, neither has a way to share a private name, and both comments say so.
- The pool's [`take`](../../core/thread/pool.loke#L152) walks the queue calling `descends` for a helping join, O(queue length times nesting depth) under the lock. A worker looking for any task returns the head at once. Left as it is without a workload that shows it.
- Not verified: anything on Linux. The futex finding and the portable-procedure sketch were read and reasoned, not run.
