# Review of `src/generic_impl.odin`

## Confirmed specification gaps

### P2. A failed specialized method bound hides a viable general method — fixed

Installation ranks the matching blocks and admits their members before it checks method bounds. The specialized declaration causes the general declaration to be discarded. When the specialized method's `where` clause fails, neither method remains visible. A failed bound excludes that method from the instantiation, leaving the general declaration available. Preserve potential fallbacks until member bounds are settled. Keep the existing hook-before-ordinary-method order so a bound can still query the instance's lifecycle. [Installation phases](../../src/generic_impl.odin#L230), [candidate admission](../../src/generic_impl.odin#L502), [bound exclusion](../../src/generic_impl.odin#L411), [where clauses](../design.md#where-clauses), [generic types](../design.md#generic-types).

```loke
package main;

Cell :: struct($T, $U: type) { x: T }
impl Cell($T, $U) { read :: proc(self) -> int { return 7; } }
impl Cell($T, int) {
    read :: proc(self) -> int where size_of(T) == 0 { return 9; }
}

main :: proc() {
    c := Cell(int, int){1};
    assert(c.read() == 7);
}
```

`lokec.exe -emit-ll` reports `L0363` with a note about the specialized method's failed bound. Changing the receiver to `Cell(int, bool)` compiles. Changing the bound to `size_of(T) > 0` and asserting `9` also compiles.

### P2. A package-qualified extension group admits instances of only one template — fixed

The first public generic extension reserves a package-scope procedure group bearing its template ID. A second public extension of the same name on another generic template gets no separate group, and its instances cannot join the existing one. The exported name should include every instance of both extensions. Recognize package groups created for generic extensions independently of their first template, preserving the precedence of other package-owned declarations. [Group registration](../../src/generic_impl.odin#L163), [instance enrollment](../../src/generic_impl.odin#L591), [public extension lookup](../design.md#methods-and-implementation-blocks), [existing package-name precedence test](../../tests/pkg/generic_extension_name_order/main.loke#L6).

`vendor/vendor.loke`

```loke
@(public) package vendor;
Left :: struct($T: type) { x: T }
Right :: struct($T: type) { x: T }
```

`adapter/adapter.loke`

```loke
package adapter;
import "../vendor";

impl vendor.Left($T) { @(public) tag :: proc(self) -> int { return 1; } }
impl vendor.Right($T) { @(public) tag :: proc(self) -> int { return 2; } }
```

`main.loke`

```loke
package main;
import "./vendor";
import "./adapter";

main :: proc() {
    a := vendor.Left(int){x = 1};
    b := vendor.Right(int){x = 2};
    assert(adapter.tag(a) == 1);
    assert(adapter.tag(b) == 2);
}
```

`lokec.exe -emit-ll` reports `L0392` on `adapter.tag(b)` and offers only `tag(Left(int))`. Calling only the first extension compiles, as does calling only the second with the first declaration removed.

## Simplification and boundaries

- **P3 — Reuse the candidate comparison result.** Admission walks each previous candidate's written pattern, then settlement does the same walk with operands reversed to identify superseded candidates. The relation already distinguishes left, right, and crossed. Collect the dominated candidates during admission and apply the result only once the clash checks pass. This keeps rejection side effects out of the comparison step and leaves group construction with the member-table update. [Admission](../../src/generic_impl.odin#L502), [settlement](../../src/generic_impl.odin#L534), [pattern relation](../../src/generic.odin#L488).
- **P3 — Track candidate storage that survives installation.** Settlement creates a new semantic-arena dynamic array whenever a candidate is accepted, even when it replaces a single survivor. The prior array has no remaining reader after settlement. Compact and append into the stored array after successful admission so only the live candidates occupy it. The keyed table remains appropriate because it separates inherent names from each package's extension names. [Member key](../../src/generic_impl.odin#L24), [candidate publication](../../src/generic_impl.odin#L534), [instance table](../../src/generic.odin#L120).
- **Keep the installation and deferred body checks.** Signatures have to be available while generic instances are being checked. Bodies can request further instances whose signatures depend on that work. The queue's moving cursor handles those additions without rescanning settled blocks, and the alias matcher queries existing instances to avoid instantiating a near match. Keep overload pattern comparison with generic matching, and keep the instance-specific scheduling and member publication here. [Installation](../../src/generic_impl.odin#L201), [alias match](../../src/generic_impl.odin#L374), [deferred work](../../src/generic_impl.odin#L623), [compiler architecture](../compiler-architecture.md#compile-time-execution-and-generics).

Verification used focused `lokec.exe -emit-ll` probes and source inspection. The review changed documentation only.
