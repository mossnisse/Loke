# Review of `src/lexer.odin`

Reviewed at `a88166a4`.

## Findings

### P3. A malformed character literal can consume the rest of its line

After the first character, recovery scans until the next apostrophe without handling escapes. When that apostrophe is escaped, the lexer reports it as the end of one bad token and starts a second literal at the real closing quote. The second error token consumes the semicolon and closing brace. During recovery, skip escapes with the existing scanner and stop at the first unescaped apostrophe or line ending. Keep the original error and avoid reporting secondary escape errors during recovery. [Character literal recovery](../../src/lexer.odin#L710), [escape scanner](../../src/lexer.odin#L609), [literal grammar](../grammar.md#literals).

```loke
package main;
main :: proc() { _ = 'ab\''; }
```

`lokec.exe -emit-ll` reports `L0107`, then a spurious unterminated character literal (`L0106`) and a missing brace (`L0214`). Replacing the literal with `'abc'` produces only `L0107`, and `'\''` compiles.

### P3. Source offsets can exceed the cursor's representation

The source loader accepts a `string` length in `int`, while the lexer advances a `u32` position and source line starts are also `u32`. On a file longer than `max(u32)`, advancing a cursor through a long comment or raw string can wrap before reaching EOF. Reject an unrepresentable source length before building its line table. Keep the same byte offset width in tokens and spans so editor queries and parser offsets continue to agree. This finding comes from inspection. [Lexer cursor](../../src/lexer.odin#L141), [raw string scan](../../src/lexer.odin#L696), [source ingestion](../../src/source.odin#L84), [line offsets](../../src/source.odin#L144).

## Structure and data choices

- The first-byte index is shared by the two hot spelling lookups. Its stable construction preserves longest-match order for operators with the same first byte, and token rows retain byte offsets without allocating token text. `operator_token`, the exact spelling lookup used by checking and lowering, can also use those same buckets. The lexer's prefix lookup still needs its separate comparison, and can drop its ASCII guard because `next_token` already rejects non-ASCII before calling it. [Index construction](../../src/lexer.odin#L475), [exact lookup](../../src/lexer.odin#L836), [prefix lookup](../../src/lexer.odin#L868), [operator grammar](../grammar.md#operators-and-punctuation).
- The lexer indexes just the reserved keyword rows. Keep the contextual rows available for editor completion, where their spellings have a separate caller. The parser owns the positional checks and retags a contextual word only when a grammar production consumes it. [Keyword table](../../src/lexer.odin#L406), [editor completions](../../lsp/editing.odin#L116), [contextual parsing](../../src/parser.odin#L1970), [keyword grammar](../grammar.md#keywords).
- The lexer separates trivia collection from tokens, and the same dispatch serves the compiler and editor tooling. File encoding validation belongs to source loading. Literal escape syntax is already shared with value decoding, while diagnostics and token recovery belong to the lexer. Keep that boundary and the fast path that reuses the source slice for unescaped strings. [Entry points](../../src/lexer.odin#L149), [source validation](../../src/source.odin#L83), [string decoding](../../src/lexer.odin#L885), [editor lookup](../../lsp/editing.odin#L43), [source architecture](../compiler-architecture.md#source-and-syntax).

Focused compiler probes reproduced the character-literal diagnostic cascade. The malformed input is rejected as the grammar requires. No accepted-input specification divergence was established.
