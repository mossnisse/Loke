# Review of `src/formatter.odin`

## Confirmed formatting gaps

### P2. Formatting can make a valid statement unparsable — fixed

The spacing rule removes the gap between a closing brace and a following `(`. After a `parallel` block, that gap separates two statements. The parser rejects an immediately adjacent `(` with `L0261`. The post-format lexer check accepts the result because the token spellings match. Preserve the separator at this boundary and check that the formatted output still parses before returning it to the CLI or editor. [Spacing](../../src/formatter.odin#L483), [token check](../../src/formatter.odin#L70), [parallel parsing](../../src/parser.odin#L1970), [formatting contract](../comments.md#formatting).

```loke
package main;
f :: proc() {}
main :: proc() { parallel {} (f)(); }
```

Running `lokec -fmt` succeeds and writes `parallel {}(f)();`. Running `lokec -fmt-check` on that output reports `L0261`.

### P3. Flat `when` layout depends on the first token of the line — fixed

`flat_when` recognizes a file-scope `when` or its `else` by whether the line started with `when` or `}`. A flat `else` written on its own line gains a tab on every declaration. Conversely, when `} R :: struct {` follows a file-scope procedure, a column-zero field stays there because the line starts with `}`. Keep the exception tied to the actual `when` branch or its `else`. [Flat layout test](../../src/formatter.odin#L353), [indentation rules](../comments.md#formatting).

```loke
package main;
when (true) {
A :: 1;
}
else {
B :: 2;
}
main :: proc() {}
```

Running `lokec -fmt` adds a tab before `B`. With the brace and `else` on one line, `B` stays at column zero.

## Structure and simplification

- **Keep the shared formatting path.** The CLI, language server, and interface generator all call the same formatting entry point. The disk rewrite loop is also shared with migration, which keeps file I/O and check-mode behavior in one place. Token and comment streams are both ordered by offset, so a single forward merge preserves comment placement in linear time. The bracket stacks and indexed brace marks also keep layout linear. [File rewrite](../../src/formatter.odin#L20), [editor entry point](../../src/formatter.odin#L50), [interface generator](../../src/doc.odin#L124), [layout traversal](../../src/formatter.odin#L151), [brace marks](../../src/formatter.odin#L267).
- **Keep brace marks local to the traversal.** `Layout.statements` is read only by `layout`, which passes each mark to `write_token`. Make the precomputed slice local to `layout` so `Layout` holds only the state the line and token helpers need. The brace prepass is still needed because a later semicolon determines how to indent intervening commas. [Layout state](../../src/formatter.odin#L112), [mark consumption](../../src/formatter.odin#L195), [brace prepass](../../src/formatter.odin#L267).
- **Release discarded layout output.** A token mismatch returns failure after allocating `formatted`, with no caller receiving that buffer to free it. Give the failed path the same ownership discipline as the success path, including any parser validation added for the first finding. [Verification and return](../../src/formatter.odin#L67), [caller ownership](../../src/formatter.odin#L29).

Verification used focused `lokec.exe -fmt` and `-fmt-check` probes for the two findings, with source inspection for the simplifications.
