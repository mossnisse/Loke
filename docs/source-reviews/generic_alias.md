# Review of `src/generic_alias.odin`

## Findings

### P3. Implementation-block head lookup clones syntax before it knows whether it needs it

`alias_expansion_head` clones every traversed alias body into the semantic arena. The registration caller needs only the target template and whether it has settled. The instance-matching caller also performs this walk before the type pattern has matched, discarding the prepared clones on a mismatch. Walk the written bodies and retain their scopes, then clone each call that actually reaches argument binding. Keep a fresh clone for each bind because checking annotates the arguments. [Head walk](../../src/generic_alias.odin#L567), [registration caller](../../src/impl.odin#L199), [matching caller](../../src/generic_impl.odin#L388), [cloning lifetime](../../src/ast_clone.odin#L1).

### P3. Expansion-step ordering shifts previously collected steps on every insertion

`existing_expansion_instance` inserts at the front of a dynamic array for every link in `head.steps`. A chain of length `n` shifts `n(n-1)/2` pointers before binding. Append the links and traverse the resulting slice in reverse. The depth limit bounds this work, and the change keeps the required outer-to-inner scope order. [Step collection](../../src/generic_alias.odin#L620), [depth limit](../../src/generic.odin#L14).

### P3. The declaration checks repeatedly scan all binding uses

`report_unbindable_alias_names` searches every recorded binding span for each written `$` name, and `settle_alias_parameter_kinds` searches the entire use list for each distinct parameter. Large generated aliases can make both passes quadratic. A scratch set of binding spans can answer the first query. If the second scan is significant on those same inputs, group uses by interned name while preserving their written order for diagnostics. Keep the existing ordered parameter slice for argument binding and cache keys. [Span validation](../../src/generic_alias.odin#L312), [kind settlement](../../src/generic_alias.odin#L342), [parameter collection](../../src/generic_alias.odin#L11), [parameter contract](../design.md#parametric-aliases).

## Structure and verification

Declaration validation, type resolution, matching, and ranking have different consumers. The semantic expansion cache stores a canonical type ID, the matcher binds against an actual type, and the ranking view deliberately discards lexical scope for its shape comparison. Keep those representations separate and reuse the existing generic parameter scopes and cache-key construction. The cycle walk's visited map is appropriate for following multiple alias references to the same declaration. [Cycle check](../../src/generic_alias.odin#L414), [resolution and cache](../../src/generic_alias.odin#L450), [pattern matching](../../src/generic_alias.odin#L662), [ranking view](../../src/generic_alias.odin#L687), [generic architecture](../compiler-architecture.md#compile-time-execution-and-generics).

Focused compiler probes accepted a positional `Buf($N)` parameter pattern and rejected the same pattern with named, spread, and `inout` arguments, as specified. No specification gap was established.
