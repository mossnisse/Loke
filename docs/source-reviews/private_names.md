# Review of `src/private_names.odin`

## Inferred anonymous record constants miss L0740

A public constant with an inferred type must be checked for private types in the type of its value. In the example below, `-doc` succeeds and warns for `TYPED` alone. Both constants expose the same anonymous record, whose first field has the private type `Hidden`. The inferred-type walk follows generic arguments, container elements and map keys but stops at the record. Traverse fields of anonymous records using the existing visited set. Preserve the visibility boundary for named public structs whose private implementation fields do not form part of the written type. Add both declarations to the warning fixtures so the inferred and written cases stay consistent. [Inferred-type traversal](../../src/private_names.odin#L795), [specification](../design.md#private-names-in-public-declarations).

```loke
package shapes;
@(private) Hidden :: enum { One }
@(private) pair :: proc() -> (a: Hidden, b: int) { return {.One, 0}; }
@(public) RECORD :: pair();
@(public) TYPED: (a: Hidden, b: int) : pair();
```

## Simplification and algorithm choices

- Each impl member is classified twice, once for its written subject and once for its block. Compute its declaration metadata once and copy the result into both indexes. Keep `several` specific to each index and keep the group-export annotation on the entry chosen by group lookup. The two indexes answer different questions when specialized impls declare the same member. [Collection](../../src/private_names.odin#L154), [classification](../../src/private_names.odin#L183), [group lookup](../../src/private_names.odin#L275).
- `names_bound` and `names_unscoped` use the same syntax traversal and both match every explicit poly name. For an identifier they differ only in which portion of the bound-name stack they search. Pass that slice to one predicate, retaining the existing mark-and-restore stack for nested scopes. [All names](../../src/private_names.odin#L630), [unscoped names](../../src/private_names.odin#L757).
- The alias-chain walk allocates a visited list and records a span even for a resolved non-type whose stored value is nil. Stop when there is no value to follow, before growing the list. For a chain of length N, linear membership tests can make cycle detection cost O(N²). Consider a span set if long chains are common enough to measure. Preserve the early exit on a resolved type. [Alias walk](../../src/private_names.odin#L648).
- Keep the package index shared across generic instances and keep probes for facts that only an instance can resolve. The written-syntax walk and the inferred-type walk have distinct responsibilities. Separating index construction from diagnostic traversal would be a natural file boundary if this module is divided. [Package cache](../../src/private_names.odin#L75), [syntax walk](../../src/private_names.odin#L528), [instance entry point](../../src/private_names.odin#L1055).

Reviewed the working tree at `f3faa1d3`. A focused workspace-compiler probe used the declarations above plus a direct enum constant as a positive control. The direct constant and explicitly typed record emitted L0740, while the inferred record produced no warning. The complexity estimate follows the source and has no timing measurement.
