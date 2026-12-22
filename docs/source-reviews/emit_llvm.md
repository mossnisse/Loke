# Review of `src/emit_llvm*.odin`

Reviewed at `126fc6d3`: the 36 backend files and their four unit test files.
Programs were built and run on Windows at `-opt=none` and `-opt=speed`. The
System V and DWARF paths were only read. "Confirmed" means the program was run
or built; the simplifications were checked by reading unless they say otherwise.

## Findings

### P1. A built-in operation reads a string that a later operand has freed — fixed

`s + replace(inout s)` compiled and read freed memory, since
[`emit_borrowed_operand`](../../src/emit_llvm_place.odin) returns the header of a string
held in a place. So did chains of `+`, comparisons, a map's `in`, a `switch` value, each of
them on a `string_view` of the string, and `s[0:cut(inout s)]`. The operands are now
borrowed until the operation runs, and a slice reads its string after its bounds
([Evaluation order](../design.md#evaluation-order)).
`tests/err/builtin_operand_borrowed.loke` and `tests/run/builtin_operand_order.loke` pin both.

### P1. `continue` past a spread pack never gives its stack back — fixed

Only the path that fell through an expression restored its stack, so a loop that left one by
`break` or `continue` after building a pack ran out of stack at `-opt=none`.
[`Stmt_Branch`](../../src/emit_llvm_stmt.odin) restores it now;
`tests/run/variadic_pack_loop.loke` pins it.

### P2. An owned map key is not dropped when a later operand exits

[`emit_map_key_slot`](../../src/emit_llvm_containers.odin#L878) registers the key for
the unwind only, so `drain_temporaries` does not see it. With a `Key` that has a
drop hook, none of these drops the key when `fail()` fails:

- `map[Key]int{mk(1) = fail() or_return}`, and the same with `or_else continue`
- `mk(5) in ms[fail() or_return]`
- `m[mk(7)], a[fail() or_return] = 1, 2`

Use `hold_built_part` there and for the key snapshot in `prepare_map_assignment`.
A trial build drops each key once. `tests/run/literal_exit_drops.loke` has no
owned key and should gain one.

### P2. A panicking copy hook leaks the finished parts of a container clone

[The unwind](../design.md#what-the-unwind-runs-and-what-it-does-not) releases the
completed parts of a partially built value. Records and fixed arrays do;
`tests/trap/clone_part_unwind.loke` covers only those. If the third element's copy
panics in `ys := xs` for a dynamic array, the first two copies are never dropped.
A map clone and `foreach (k, v in m.copied())` lose a cloned key the same way.

[`emit_try_clone_into`](../../src/emit_llvm_lifecycle.odin#L19) registers nothing for
its destination, and the runtime sets the clone's length only at the end. Advance
the length per element and register the destination, frame the `copied()` body, and
guard each finished part. A map needs its entries marked occupied as they finish.

### P2. A field of a packed struct loses its alignment in three places

Each segfaults at `-opt=none` when the field has a 16-aligned member such as
`Simd(f32, 4)`:

- [`emit_case_fields`](../../src/emit_llvm_stmt.odin#L925), a `case .big(v, w):` over
  a union in a packed struct. The extra `gep_field(e, storage, from, 0)` drops the
  recorded alignment; the payload is at the union's address, so pass that address.
- [`emit_equal`](../../src/emit_llvm_equality.odin#L124), `==` on a packed struct with a
  field over 128 bytes that has its own `operator(==)`. Pass both addresses through
  `aligned_copy_if_needed`.
- [`emit_dyn_proc_value`](../../src/emit_llvm_erased.odin#L50), a capture in a packed
  field viewed as `dyn proc`. Call `emit_viewed_address`, after which
  `spill_viewed_at` has one caller and can be inlined.

### P2. A managed temporary passed `@(by_ptr)` stops the compiler

The checker accepts any pointee for `@(by_ptr)`, but the
[foreign call](../../src/emit_llvm_calls.odin#L1016) assumes no managed argument exists:

```loke
package main;
foreign import libc "system:legacy_stdio_definitions.lib";
foreign libc { @(link_name="strlen") a :: proc "c" (@(by_ptr) s: string) -> uint ---; }
main :: proc() { a("lit"); }
```

This reports `L0405`, an internal contract violation. A named place compiles. Run
`emit_after_call` for a foreign call too, and delete the guard.

### P2. `-g` stops clang on a `distinct` pointer that reaches itself

`P :: distinct ^P;` with a local of type `Option(P)` builds without `-g` and kills
clang with it. `P :: distinct ^[2]P` does the same. The
[typedef](../../src/emit_llvm_debug.odin#L461) and its pointer refer to each other with
no record between them. Give a typedef reached again through pointers and arrays a
null base.

### P2. `-g` rejects a column above 65535

Both the [scope](../../src/emit_llvm_debug.odin#L298) and
[location](../../src/emit_llvm_debug.odin#L399) writers pass the column through, and LLVM
allows 16 bits: "value for 'column' too large". A generated one-line table reaches it.
Write column 0, unknown, above the limit, from one helper.

### P2. A lower-level copy calls a lower-level copy of a higher-level procedure

[`callee_name`](../../src/emit_llvm_dispatch.odin#L52) gives a copy's callee the
caller's level, even when the callee is marked for a higher one:

```loke
package main;
import "core:fmt";
import "core:math";
@(cpu_dispatch="x86-64-v3") hi :: proc() -> bool { return math.fma_is_instruction(); }
@(cpu_dispatch="x86-64-v2") lo :: proc() -> bool { return hi(); }
main :: proc() { p := hi; fmt.println(hi(), p(), lo()); }
```

This prints `true true false` on a v3 processor.
[`@(cpu_dispatch)`](../design.md#cpu_dispatchstring) has every call run the named
level's copy where the processor has it. Call the dispatcher when the callee's own
level is above the copy's, and add the exception to
[CPU dispatch](../compiler-architecture.md#cpu-dispatch).

### P2. `-check-layout` fails to link valid programs

The [probe](../../src/emit_llvm_layout_probe.odin#L63) is linked as if it were the
program. With `@(subsystem = "windows")` the linker wants `wmain`; with a foreign
object that calls an exported Loke procedure, that export is missing. The probe calls
nothing foreign, so `link` should leave out its foreign inputs, subsystem, and debug
flags. That also removes the save and restore of `c.debug_info`.

### P2. File-scope and `static` variables are external symbols

[`emit_var_global`](../../src/emit_llvm_runtime.odin#L407) writes no linkage, so
`count: int = 3;` becomes `@loke.g.count = global i64 3`.
[LLVM and toolchain](../compiler-architecture.md#llvm-and-toolchain) says a definition
only the module uses is `internal` or `private`. As external symbols, unused ones
survive `prune_unreachable`, and clang cannot fold one that is never written. Apply
`llvm_linkage`; tests that pin `= global` need updating.

The names also collide when two Loke objects are linked into one host, which
[the guide](../compiler-guide.md) describes under processor levels. Linkage fixes only
the variables: `loke_rt_v1_program_tls_init`, `loke_rt_v1_program_tls_cleanup`, and
`loke_rt_v1_sink_write` are duplicates too. Support that or correct the guide.

### P2. A ranged array literal is unrolled

[`emit_composite_into`](../../src/emit_llvm_expr.odin#L379) writes an address and a
store for every slot of `[N]u8{0 ..< N = x}`. One build each at `-opt=speed`:

| N | build |
| --- | --- |
| 2,500 | 0.6 s |
| 5,000 | 1.4 s |
| 10,000 | 6.1 s |
| 20,000 | 41.9 s |

A managed element costs about 1 KB of IR per slot. Its guards are also released first
to last while `release_held` searches from the end, which is quadratic: releasing them
in reverse finds each at once. Above a small limit, emit a counted loop, with one array
cleanup for managed elements.

## Simplifications

### P2

- **Written `defer`s need no flag.** A `Deferred` joins `e.cleanups` where it is
  registered, and everything that runs it later is dominated by that point.
  [`reset_defer_flags`](../../src/emit_llvm_cleanup.odin#L488), `slot_by_defer`, and the
  statement list given to `push_scope_stmts` can go, with a store, load, and branch per
  `defer` and exit. Keep the flags of conditional locals and the `errdefer` test, and
  open a new block after a deferred statement that terminates. A trial build passed the
  248 `run` and `trap` programs tried, not the full gate.
- **One integer arithmetic path.** `Int_Form` already covers a scalar or lanes for
  division and shifts. Merging `scalar_int_form` and `lane_int_form` lets
  `emit_simd_checked` and `emit_checked_integer` be one procedure, reduces
  [`emit_simd_binary_values`](../../src/emit_llvm_simd.odin#L28) to comparisons, and
  removes the lane branches of `guard_float_to_int`.
- **`emit_switch`.** [The test order, position, and last-value cases](../../src/emit_llvm_stmt.odin#L697)
  can be one loop over cases and values that branches to a body or the next test, about
  25 lines shorter.
- **Shared unit test setup.** About 25 tests in
  [`emit_llvm_test.odin`](../../src/emit_llvm_test.odin) repeat the check, finalize, and
  emit steps that `emitted_module` in `emit_llvm_demand_test.odin` has, and about seven
  cut out a procedure's IR by hand. Two helpers save an estimated 150 lines.

### P3

- `emit_failure_conversion` repeats the view cases of `emit_implicit_conversion`.
- `slice_literal_storage` repeats the array constant writer without its byte-string and
  zero forms; share one `sequence_constant`.
- `emit_dispatched_proc` respells the `define` line of `emit_loke_signature`.
- `Emitter.bodies` stores what `Demand` already holds.
- The four runtime declaration tables are always written together; make them one.
- `emit_package_globals` tests what `emit_global` rejects anyway; merge the two.
- The witness lookup is written twice in `emit_llvm_erased.odin`, and
  `emit_forwarding_call` works out `void` again.
- `emit_union_payload` is `load_place`; `string_parts` is `ptr_len_parts`.
- `emit_unary_intrinsic` can add the `llvm.` prefix, removing two wrappers.
- `emit_c_pointer_slice` repeats the low half of `emit_slice_bound_values`, and
  `check_slice_bounds` returns `low` unchanged.
- `emit_format_literal_to` can call `write_bytes_call`.
- `emit_part_clone` can take the infallible case its three callers each choose.
- `Foreach_Field.stored` and the clone in `owned_field_value` appear unreachable. A
  failure planted there never fired in the same 248 programs.
- `next_global_name` and `unwind_rewind` return results no caller reads.
- `runtime_compile_commands` finds clang again for each command; pass the one its caller has.
- A large constant argument is copied before the call though
  [it has a global's address now](../../src/emit_llvm_calls.odin#L921). A consumed operand
  still needs the copy.

## Smaller findings

- **P3 — A clang named without a path gets no LTO on Windows.** `LOKE_CLANG=clang` with
  `lld-link` beside it reports `lto=no`; the full path reports `yes`. Resolve a bare name
  in [`find_clang`](../../src/emit_llvm_toolchain.odin#L463) on both hosts.
- **P3 — A test clause cannot fail.** `mutable_slice_literals_keep_their_own_storage`
  asserts at most one shared zero global, and its program has none.
- **P3 — Stale comments.** `PACK_STACK_BYTES` is not the most a pack may hold, since some
  move to the heap (`emit_llvm_calls.odin:375`). "One process" no longer describes a
  link with prebuilt runtime objects (`emit_llvm_toolchain.odin:120`). A failed container
  clone does write `out` (`emit_llvm_lifecycle.odin:11`). Key hashing is not in
  `emit_llvm_containers.odin`, as its first line says. Not every debugger rule is a
  replaced template (`emit_llvm_debug.odin:629`).

## Checked without a finding

Programs covered integer, float, 128-bit, and lane edge values; float and union
constants against run-time values; atomics orderings; NaN and `-0.0` comparison; range
limits; aggregate swaps and copies through `Loaded_Value`; drop counts over nested
exits, refused clones, and replaced map values; and Win64 aggregate passing between Loke
procedures.
