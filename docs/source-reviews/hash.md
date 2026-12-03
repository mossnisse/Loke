# Review of `src/hash.odin`

## Confirmed specification gap

### P2. A map key's hash can require an `inout` seed

`key_hash_signature_ok` checks the receiver mode and the seed's type but misses the seed's passing mode. The catalogue calls `value.hash(seed)` with a value, and the emitter supplies an integer seed. An `inout uint` seed instead requires a writable place, which makes the accepted method incompatible with the map's calling convention. Validate the seed mode while settling the key policy. The same predicate checks hashes used by generated record and union hashes, so the change covers those callers too. [Signature guard](../../src/hash.odin#L233), [key policy validation](../../src/hash.odin#L282), [hash call](../../src/emit_llvm_equality.odin#L159), [map key requirements](../design.md#maps), [interface catalogue](../standard-library.md#standard-interface-catalogue).

```loke
package main;
Key :: struct { n: int }
impl Key {
    equal :: operator(==) proc(a, b: Key) -> bool { return a.n == b.n; }
    hash :: proc(self, seed: inout uint) -> uint { return 0; }
}
admit :: proc(keyed: map[Key]int) {}
main :: proc() {}
```

`lokec.exe -emit-ll` accepts the signature even though `map[Key]int` should report `L0586`. The probe only declares a map type and does not execute a map operation.

## Simplification and structure

- **P3 — Reuse the key pair already found in the structural walk.** `type_is_hashable_walk` calls `key_pair` and then forwards custom keys to `part_own_hash`, which calls `key_pair` again through `part_hash_member`. Validate the pair and its holder from the first lookup. Preserve `part_own_hash` for downstream callers that have only a type. This saves two member searches per distinct layer on that path and keeps half-pair rejection in the same decision. [Structural walk](../../src/hash.odin#L34), [pair lookup](../../src/hash.odin#L86), [part validation](../../src/hash.odin#L102).
- **Keep the type-keyed policy and component walk.** Checking settles inherent operations at the concrete key type, so a `distinct` key can have its own pair and extensions cannot change the pair across caller packages. The evaluator and backend consume the settled policy. The component walk uses visited type IDs so repeated record subgraphs can be checked once. A linear scan over each layer's small member list is adequate without measurements showing otherwise. [Policy storage](../../src/hash.odin#L255), [type walk](../../src/types.odin#L334), [evaluator policy](../../src/eval_containers.odin#L74), [backend policy](../../src/emit_llvm_containers.odin#L171).
- **Keep scalar mixing beside the policy and aggregation in its execution layer.** Compile-time values, emitted expressions, and runtime bytes need different representations. They share the mixing multiplier and fold order. Reusing the semantic type walk for execution would lose the distinction between validating all union variants and hashing only the active one. [Scalar mixing](../../src/hash.odin#L346), [text hashing](../../src/hash.odin#L370), [evaluator aggregate hashing](../../src/eval.odin#L1607), [LLVM aggregate hashing](../../src/emit_llvm_equality.odin#L307).

Verification used the workspace compiler's IR-only mode and static inspection of the policy, evaluator, and emitter.
