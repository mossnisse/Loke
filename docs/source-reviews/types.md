# Review of `src/types.odin`

## A procedure name can exceed the display limit by a whole identifier

The [procedure writer](../../src/types.odin#L712) checks that some space remains, then appends the entire result contract with `fmt.sbprintf`. This is the last write, so nothing checks the length again. For a procedure named with 5,000 ASCII letters returning a [borrow carrier](../../src/proc_contracts.odin#L16), the [checker](../../src/check.odin#L1276) records its symbol as the contract. Formatting that procedure type can print all 5,000 letters without the ellipsis promised by [Printed forms](../standard-library.md#printed-forms). The [typeid formatter](../../src/emit_llvm_format.odin#L122) uses this same writer.

Send the prefix, identifier and closing bracket separately through [type_name_text](../../src/types.odin#L578). This reuses the UTF-8 boundary check without allocating a second copy of the full name. Audit the other [direct writes](../../src/types.odin#L623) for the same bypass. Stop the [parameter loop](../../src/types.odin#L674) once `w.cut` is set so the remaining parameters cost no work. Test a long contract name with a multibyte character crossing byte 4096 and check for valid UTF-8 and exactly one trailing ellipsis.

## Repeated destructuring allocates the same field list

[named_fields](../../src/types.odin#L249) scans once to count non-padding fields, then scans again and allocates a fresh slice in the semantic allocator whenever padding exists. [Compile-time pattern binding](../../src/eval_stmt.odin#L702) calls it for each destructured element. A loop over N padded records with F visible fields can thus allocate N × F symbol IDs for the same projection. Keep the existing shared slice for unpadded records. For the evaluator, iterate the original fields, skip padding and advance a separate binding index. Preserve the arity check, including the case of extra bindings. Measure repeated destructuring with padding between two fields before adding a compiler-wide cache.

## Smaller changes and boundaries

- [Numeric classification](../../src/types.odin#L166) can unwrap a distinct chain three times. Compute the underlying ID once and pass it to the three existing predicates, or share kind sets if profiling justifies it.
- [type_components](../../src/types.odin#L400) copies a freshly allocated [struct field array](../../src/types.odin#L365) into a second array. A helper filling a caller-provided slice could serve both paths, with the second path passing `components[2:]`. Keep the separate questions about declared parts, owned parts and metadata. They follow different edges.
- Keep the [lazy field index](../../src/types.odin#L127) and [visited set](../../src/types.odin#L323). The index preserves first-match lookup on large enums. The set prevents repeated visits through shared structural types even in an acyclic graph.

I ran a program printing `typeid_of(type_of(p))`, for a procedure `p` named with 5,000 `a` characters and returning `string`, with the local Windows compiler. The printed line contained 5,036 ASCII characters excluding the newline and ended in `]` without an ellipsis. The multibyte boundary case and allocation estimates remain untested.
