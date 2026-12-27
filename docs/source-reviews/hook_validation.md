# Review of `src/hook_validation.odin`

Reviewed at `a88166a4`. Verified the examples with the workspace `lokec.exe -emit-ll`.

## Confirmed specification gaps

### P2. A copy hook can take ownership of or mutate its allocator parameter — fixed

`require_hook_shape` checks the allocator's type but omits its parameter mode. Both `inout Allocator` and `move Allocator` are accepted, although the fixed signature requires an ordinary value parameter. Require value mode for the allocator parameter before binding the hook. Generated `try_clone` uses that fixed signature when forwarding the allocator. [Shape check](../../src/hook_validation.odin#L174), [generated call](../../src/emit_llvm_lifecycle.odin#L143), [lifecycle signatures](../design.md#lifecycle-hooks-and-resource-types).

```loke
package main;

R :: struct {}
impl R {
    duplicate :: hook(copy) proc(self, allocator: inout Allocator) -> Result(R, Allocator_Error) {
        return .ok(R{});
    }
}
main :: proc() { r := R{}; _ = r.try_clone(); }
```

The example emits IR. Replacing `inout` with `move` also emits IR. Both forms should fail the fixed signature check.

### P3. A generic file-scope lifecycle hook evades the placement check — fixed

Generic procedure signatures return after template registration. `mark_template_hook` only checks placement for `hook(convert)`, so file-scope generic lifecycle hooks skip the inherent-member diagnostic. Check placement for every declared role before selectively marking conversion candidates for lookup. `decl_hook_kind` already recognizes the constant wrapper. [Generic signature dispatch](../../src/check.odin#L710), [template hook](../../src/hook_validation.odin#L26), [wrapper helper](../../src/ast.odin#L1348), [hook placement](../design.md#hooks).

```loke
package main;
release :: hook(drop) proc(x: $T) {}
main :: proc() {}
```

The example emits IR. Replacing `$T` with `int` reports `L0488` because the hook is outside an inherent implementation block.

### P3. An uninstantiated record can hide a generic copy hook — fixed

The generic-block precheck rejects a malformed written drop signature. It leaves a copy hook entirely to instance validation, even when the procedure has its own compile-time parameter and is forbidden for every instance. Reject lifecycle procedures that have their own generic parameters when checking the block. Resolve instance-dependent parameter and result types later. [Block precheck](../../src/hook_validation.odin#L218), [instance check](../../src/hook_validation.odin#L241), [generic hook restriction](../design.md#conversion-hooks).

```loke
package main;

R :: struct($T: type) { n: T }
impl R($T) {
    release :: hook(drop) proc(self: inout) {}
    duplicate :: hook(copy) proc(self, allocator: Allocator, $N: int = 0) -> Result(R(T), Allocator_Error) {
        return .ok(R(T){self.n});
    }
}
main :: proc() {}
```

The example emits IR. Adding `_ = R(int){1};` to `main` reports `L0488` on the copy hook.

## Open question and simplifications

- **P3 — Decide whether a drop hook may declare divergence.** An ordinary record accepts `hook(drop) proc(self: inout R) -> ! { panic("drop"); }`. The same hook on a generic record, with its receiver inferred as `self: inout`, reports `L0488` in the written-shape check. Divergence belongs to the declaration and is absent from the resolved procedure type, which accounts for the two outcomes. Apply one rule at both checks once the fixed declaration shape is clarified. [Resolved shape](../../src/hook_validation.odin#L174), [written shape](../../src/hook_validation.odin#L276), [diverging procedures](../design.md#diverging-procedures).
- **P3 — Reuse the already resolved drop shape for the generic copy decision where it is available.** `template_written_hooks` scans every inherent block and tests each drop hook's written signature again. The generic precheck already reads the same syntax, so the two paths must stay in agreement about when a malformed declaration counts. Keep one written-shape predicate and consume any recorded rejection when it is already settled. Generic copy-policy classification still needs the block's coverage and must work before instances exist. [Precheck](../../src/hook_validation.odin#L218), [template hooks](../../src/hook_validation.odin#L325), [copy decision](../../src/hook_validation.odin#L419).
- **P3 — Index duplicate conversion source types only if generated workloads justify it.** Each hook scans the type's member slice, so a type with many distinct conversion hooks does quadratic duplicate-check work. The current slice needs no extra state and works for short lists. If measurement shows a cost, a temporary role-and-source index can use resolved type IDs while retaining the first earlier declaration and respecting excluded or superseded members. [Duplicate checking](../../src/hook_validation.odin#L107), [conversion hook uniqueness](../design.md#conversion-hooks).

## Structure and data choices

Declaration validation belongs here, while `hooks.odin` interprets the validated roles for copyability and code generation. Generic block syntax and resolved instance signatures supply different information, so both checks have live callers. The per-source-span sets suppress repeated diagnostics across specialized bodies and preserve distinctions between separate copy-policy failures. The copy decision also needs both a written hook and a valid bound drop because a rejected drop does not demand a copy decision while a rejected copy can count as the author's intent. [Instance driver](../../src/generic_impl.odin#L646), [hook queries](../../src/hooks.odin#L256), [diagnostic deduplication](../../src/hook_validation.odin#L298), [copy decision rules](../design.md#lifecycle-hooks-and-resource-types).
