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

### P2. An owned map key is not dropped when a later operand exits — fixed

[`emit_map_key_slot`](../../src/emit_llvm_containers.odin) registered the key for the unwind
only, so an `or_return` or `or_else` exit after it leaked it in a map literal, `in`, and a
multiple assignment. The key and its snapshot are held now, as the value beside them was;
`tests/run/map_key_exit_drops.loke` pins it.

### P2. A panicking copy hook leaks the finished parts of a container clone — fixed

A panic from the third element's copy in `ys := xs` never dropped the first two, and a map clone
and `foreach (k, v in m.copied())` lost a cloned key the same way. The runtime now counts each
finished copy as it is made (`LOKE_RT_MAP_KEY_OWED` for a key whose value is still being copied),
and [`emit_try_clone_into`](../../src/emit_llvm_lifecycle.odin) registers the destination.
`tests/trap/container_clone_unwind.loke` pins all three.

### P2. A field of a packed struct loses its alignment in four places — fixed

A field holding a 16-aligned member such as `Simd(f32, 4)` faulted at `-opt=none` in a case that
binds a payload's fields, an inherent `==`, a `dyn proc` view of a capture, and, found while
fixing those, a `drop` hook, also where the unwind runs it. Each reads the field unaligned or
takes an aligned copy, and an address published to the unwind keeps its alignment
(`Unwind_State.env_align`). `tests/run/packed_overaligned_fields.loke` and
`tests/trap/packed_overaligned_unwind.loke` pin it.

### P2. A managed temporary passed `@(by_ptr)` stops the compiler — fixed

[`emit_bound_call`](../../src/emit_llvm_calls.odin) assumed a foreign call owes no drop, and
reported `L0405` for `a("lit")` where `a` takes `@(by_ptr) s: string`. It runs `emit_after_call`
for a foreign call too; `tests/run/foreign_by_ptr_temporary.loke` pins it.

### P2. `-g` stops clang on a `distinct` pointer that reaches itself — fixed

`P :: distinct ^P;` and `P :: distinct ^[2]P;` made metadata cycles with no record in them, which
killed clang. [`debug_type`](../../src/emit_llvm_debug.odin) ends such a cycle in a typedef of
nothing; `tests/run/debug_distinct_cycle.loke` pins it.

### P2. `-g` rejects a column above 65535 — fixed

A generated one-line table reached LLVM's limit of 16 bits. `debug_line_col` writes column 0,
unknown, above it; `debug_columns_past_llvms_limit_are_unknown` pins it.

### P2. A lower-level copy calls a lower-level copy of a higher-level procedure — fixed

An `x86-64-v2` copy called an `x86-64-v2` copy of an `x86-64-v3` procedure, so it never ran the
code marked for the processor. [`callee_name`](../../src/emit_llvm_dispatch.odin) names the
dispatcher where the callee's own level is above the copy's; `tests/ll/cpu_dispatch.loke` pins it.

### P2. `-check-layout` fails to link valid programs — fixed

The probe was linked as if it were the program, so a windowed program wanted `wmain` and a foreign
object the program's exports. [`link`](../../src/emit_llvm_toolchain.odin) leaves out the foreign
inputs, the subsystem, and `-g` for it; `tests/layout/not_the_program.loke` pins it.

### P2. File-scope and `static` variables are external symbols — fixed

[`emit_var_global`](../../src/emit_llvm_runtime.odin) wrote no linkage, so unused variables survived
`prune_unreachable` and clang could not fold one that is never written. They are `internal`.

The guide said two Loke objects could share one C host. Their runtime entries, such as
`loke_rt_v1_program_tls_init`, are defined twice then, so
[it now says](../compiler-guide.md#building-an-object-for-a-c-host) a host links one.

### P2. A ranged array literal is unrolled — fixed

`[N]u8{0 ..< N = x}` wrote a store per slot, which took 41.9 s to build for 20,000 at `-opt=speed`.
[`emit_range_fill`](../../src/emit_llvm_expr.odin) fills a range longer than 16 in a loop, with one
array cleanup: 0.6 s. `tests/run/array_range_fill.loke` pins the ownership.

### P1. A `Box` lent to a `..^Box(T)` pack is lent as its payload — fixed

Found while merging the two copies of the borrowed-view conversion:
[`emit_implicit_conversion`](../../src/emit_llvm_expr.odin) asked whether the source was a `Box`
before whether the pack lends the value itself, so the callee read a payload as a box and crashed.
`tests/run/variadic_lent_box.loke` pins it.

## Simplifications — done

All of the listed ones are in: written `defer`s without flags (what is left are the flags of
conditionally live locals, `drop_flags`), one integer arithmetic path over `Int_Form`, one loop for
`switch` tests, shared unit test setup (`emitted_module`, `function_text`), and the smaller ones.

`Foreach_Field.stored` and its clone were removed because
[a borrowed leaf is never copied](../design.md#element-bindings) and an owned one is a value.

## Smaller findings — fixed

- A clang named without a path is looked up on `PATH` on both hosts (`on_path_or_bare`), so the
  linker beside it is found.
- `mutable_slice_literals_keep_their_own_storage` uses a large zero twice and wants one global.
- The stale comments are corrected.

## Checked without a finding

Programs covered integer, float, 128-bit, and lane edge values; float and union
constants against run-time values; atomics orderings; NaN and `-0.0` comparison; range
limits; aggregate swaps and copies through `Loaded_Value`; drop counts over nested
exits, refused clones, and replaced map values; and Win64 aggregate passing between Loke
procedures.
