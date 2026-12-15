# Review of `src/stdlib.odin`

## An unused collection can disable compiler contributions

Save this as `bare.loke` and run the commands from the repository root with a compiler built there.

```loke
package main;
main :: proc() {}
```

```powershell
.\lokec.exe bare.loke -doc -collection:extra=base
.\lokec.exe bare.loke -doc -collection:extra=base/runtime
```

The first command succeeds. The second reports L0734 on `Allocator` and other intrinsic declarations in the runtime. Neither program imports `extra`. The [bootstrap loader](../../src/packages.odin#L148) loads the runtime for every program. The [longest matching collection root](../../src/packages.odin#L518) changes its key from `base:runtime` to `extra:`. The [contribution switch](../../src/stdlib.odin#L68) then skips the runtime, the [intrinsic binder](../../src/intrinsic.odin#L108) finds no supplied names and the [bootstrap check](../../src/bootstrap.odin#L23) misses the package too.

The same problem affects explicit imports. The following program passes with `-collection:extra=core` or `-collection:extra=core/math`. With `-collection:extra=core/mem` it reports L0335 for `mem.Allocator` and L0734 in the imported package.

```loke
package main;
import "core:mem";
main :: proc() { a: mem.Allocator = mem.default_allocator(); b: Allocator = a; _ = b; }
```

Settle the precedence rule in [package key selection](../../src/packages.odin#L510). Prefer the standard key for a directory supplying a compiler-recognized package under the configured `base` or `core` root. Keep the longest-root rule for other packages. Changing only the switch would leave [lookups by key](../../src/stdlib.odin#L34) inconsistent. Preserve [explicit collection replacement](../compiler-guide.md#import-collections) and add both overlapping roots as regression cases beside the [replacement fixture](../../tests/pkg/m6a_replaced_core/main.loke#L3). The [import rules](../design.md#import-statement) require aliases to share identities but leave overlapping collection precedence unspecified.

An independent `check_session` probe confirmed the change. With `extra=core`, `core:mem` had eight contributions and `base:runtime` had 19. The nested collection changed the affected key to `extra:` and its contribution count to zero in each case.

Correct the [opening comment](../../src/stdlib.odin#L13) as well. Contributions follow the directory's selected key. With `-collection:extra=core`, changing the import above to `"extra:mem"` still gives access to the supplied allocator because the bundled name wins equal-root ties.

## Structure and cost

- The [three registration procedures](../../src/stdlib.odin#L234) each append the identifier and write the package scope. Use one private helper that takes an existing symbol ID and records its `symbol.name` in both places. The [built-in constructor](../../src/universe.odin#L78) already interns the name. The [provider constructors](../../src/region.odin#L54) and [default allocator](../../src/universe.odin#L70) also carry the spelling now repeated at binding time. Keep public visibility explicit for existing symbols so the shared helper cannot publish private built-ins. Preserve the [invalid type guard](../../src/stdlib.odin#L244) and its [missing ordering test](../../src/front_end_test.odin#L2399).
- [Every package](../../src/check.odin#L170) gets an [eight-slot contribution list](../../src/stdlib.odin#L67). An Odin probe measured length and capacity of 0 and 8 for an ordinary package, 19 and 32 each for runtime and math, and 11 and 16 for unsafe. Initialize the list with the semantic allocator and zero capacity, letting the first append allocate it. Keep the ordered list for [missing declaration diagnostics](../../src/intrinsic.odin#L255) and the scope map for direct lookup. These small lists give little reason for another index or hand-maintained capacity counts.
- Keep the [shared allocator identities](../../src/stdlib.odin#L211), the [single list of atomic operations](../../src/stdlib.odin#L220) and the separation between contributions and [checking their declarations](../compiler-architecture.md#intrinsic-declarations). The five private formatting operations include the same two string allocation operations as [the strings package](../../src/stdlib.odin#L135). Group `STD_FMT` and `STD_STRINGS` in one case and install the three process sinks only for `STD_FMT`. Preserve registration order and private visibility.

## Verification

Reviewed all 268 lines at `6b3c1908`. Built a fresh Windows compiler under `tests/tmp` and supplied `-collection:base=base -collection:core=core` to point it at the repository libraries. Ran the examples and controls with `-doc`, including the alias import and the existing replacement fixture with its own core root. A separate Odin probe called `contribute_standard_members` directly and checked the list sizes and symbol names. No throughput benchmark or native Linux run was performed.
