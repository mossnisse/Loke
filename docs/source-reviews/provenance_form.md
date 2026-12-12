# Review of `src/provenance_form.odin`

## Reuse the checked form for operator lookup

The region query already has the value's form. Two branches call
`prov_operator_value(graph, id)`, which fetches the same value again and
switches on its form. These are the helper's only callers. Pass the form
directly and share the return of the operator's result region. Keep this
check after the transfer rule, and preserve the ordinary place lookup for
a built-in index. A selector cannot carry an operator. Avoid adding another
lookup to the common symbol path when consolidating the two branches.
[Operator query](../../src/provenance_form.odin#L104),
[region dispatch](../../src/provenance_regions.odin#L795).

## Representation and boundaries

- A slice literal and its backing array have separate value IDs. Interning
  both within one expansion builds the same list of element IDs twice.
  The second visit still allocates a slice and looks up each operand even
  when every operand is already interned. If large literals contribute
  materially to arena usage, reuse the immutable element list when deriving
  the backing value from its parent. Keep the two representations and
  their read points distinct. This cost follows from the construction path
  and has no timing measurement.
  [Backing transfer](../../src/provenance_transfer.odin#L142),
  [interning](../../src/provenance_input.odin#L235),
  [element construction](../../src/provenance_form.odin#L63).
- Keep distinct index and slice variants despite their identical fields.
  Region analysis handles ordinary indexing as a place and follows a slice's
  operand when determining the viewed storage. Combining the records would
  require another way to distinguish those operations.
  [Forms](../../src/provenance_form.odin#L11),
  [viewed regions](../../src/provenance_regions.odin#L875).
- Keep argument and variadic operand IDs in ordered slices. Construction
  visits each slot once, and consumers can address a parameter directly.
  A written argument can exist without a bound slot. Keep that distinction
  in `prov_bound_values`. The two operand loops read different AST fields,
  so a shared callback would add indirection for little reduction.
  [Argument construction](../../src/provenance_form.odin#L83),
  [bound arguments](../../src/provenance_form.odin#L116),
  [alias consumer](../../src/provenance_aliases.odin#L115).
- Keep `prov_operand_value` separate from `prov_input_value`. The former uses
  the operand's checked representation. The latter accounts for a conversion
  currently being evaluated. The interning key includes the representation
  and expansion, so using one query for both can select a different value.
  [Operand lookup](../../src/provenance_form.odin#L33),
  [conversion state and interning](../../src/provenance_input.odin#L194).

## Verification

Reviewed the module and its region, alias and interning consumers. The
focused Odin test `lokec.normalization_operator_pack_form_contract` passed
with memory tracking. It checks a two-element variadic pack and the
synthetic call for an overloaded addition. No user-visible failure was
established. The additional test `lokec.normalization_value_form_contract`
passed with memory tracking and checked a call through a field selection
and pointer dereference. [Operator and pack test](../../src/provenance_normalization_test.odin#L727),
[value form test](../../src/provenance_normalization_test.odin#L657).
