# Review of `src/speculation.odin`

## A later probe makes an unrelated procedure appear invalid

Save this as `case.loke` and run `lokec case.loke -doc`.

```loke
package main;
identity :: proc(v: $T) -> T { return v; }
X :: f();
f :: proc() -> int { return missing; }
g :: proc() -> int { return identity(1); }
Y :: g();
main :: proc() {}
```

The compiler reports the unknown name in `f` (L0315) and rejects its compile-time call (L0344). It also reports L0344 at `Y`, claiming that `g` has errors. Moving just the definition of `f` above `X` eliminates the error on `g`. So does changing `g` to return `1` directly. Replacing `missing` with `7` makes the original order pass.

1. [Checking the call to `f`](../../src/eval.odin#L142) enters a commit even at depth zero and holds the body's diagnostics aside. [Ending the commit](../../src/speculation.odin#L87) leaves them there.
2. [Checking `g`](../../src/check.odin#L1529) marks the visible list. Resolving `identity(1)` [probes a generic signature](../../src/generic.odin#L2272). The [outermost probe exit](../../src/speculation.odin#L66) restores **all** held reports, including the earlier error from `f`.
3. [`errors_since`](../../src/speculation.odin#L122) finds that error past the mark for `g`, so the checker sets `g.check_failed`. The [evaluator](../../src/eval.odin#L1791) then refuses to run `g`.

Keep committed diagnostics separate until a point where no declaration or body is measuring its own errors. The [package and program boundaries](../../src/packages.odin#L130) already drain that list. Check the other checking paths and [reporting](../../src/source.odin#L347) before removing the drain at probe exit. If earlier release is needed, track diagnostic ownership independently of insertion order. Merely draining at every commit exit can still cross a caller's mark. Add the two declaration orders to the [settlement cases](../../tests/err/declaration_settled_in_probe.loke) and require both to report only the failures of `f`.

## A nested commit disables the registry check for the entire probe

The [registry assertion](../../src/speculation.odin#L58) skips comparison once the commit counter changes. This leaves writes before and after the permitted commit unchecked. In an Odin harness with a zero-initialized `Compiler`, the following deliberate violation reached the final assertion with assertions enabled.

```odin
p := begin_probe(&c)
s := begin_settling_file_scope(&c)
end_settling(&c, s)
assert(!committing(&c))
c.format_requested = true
end_probe(&c, p)
assert(c.format_requested)
```

This is a gap in the internal check. No real checker path was found making that write. Move the assertion to the registration sites or check the registry snapshot on entry to a nested commit and reset the expected state on return for all open probes. Extend the [registry test](../../src/front_end_test.odin#L597) with a legitimate nested commit followed by a speculative request. Verify only the committed change remains.

## Structure and cost

- Keep the nested rollback and commit distinction. [Compile-time calls](../../src/eval.odin#L140) and [file-scope declarations](../../src/check.odin#L1527) both need a durable result, as the [architecture](../compiler-architecture.md#checking-and-overload-resolution) explains. Update the [single-commit comment](../../src/speculation.odin#L77) to name both. A shared commit record could capture the diagnostic mark and saved depth once. The conditional entry for file scope must remain separate from the evaluator's unconditional entry.
- [Holding](../../src/speculation.odin#L131) and [taking](../../src/speculation.odin#L151) duplicate clamping, error counting and shrinking. Put that bookkeeping next to [diagnostic rollback](../../src/source.odin#L327). Let each caller copy the suffix to its chosen storage before a common detach operation. Keep the reusable held array and the caller-owned temporary slice for [provenance](../../src/borrow_program.odin#L294) and [default arguments](../../src/check_builtin.odin#L1192). Cloning into a temporary slice just to append it to the held array would add work.
- Each [snapshot](../../src/speculation.odin#L42) sums instance counts across every package. A probe without a commit makes two such scans with assertions enabled. Keep the compact mark and linear scan over new diagnostics. If profiling many-package builds shows the registry scans matter, checking writes at registration would also remove the need for repeated package scans. Preserve the full snapshot for the existing before-and-after tests.

## Verification

Reviewed all 172 lines at `88658ac4`. Built a fresh Windows compiler and ran the example, the three controls, [declaration settlement](../../tests/err/declaration_settled_in_probe.loke) and [bound reports](../../tests/err/where_bound_reports.loke) with `-doc`. A separate Odin harness simulated the registry write and verified that rolling back a warning preserved a pre-existing error and one committed error with its note. No full suite or benchmark was run for this review. The reproduced user-facing failure concerns diagnostic attribution in an already invalid program.
