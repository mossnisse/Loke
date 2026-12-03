# Review of `src/migrate.odin`

Reviewed at `a88166a4`. Verification used scratch files and the workspace `lokec.exe`.

## Confirmed formatting gap

### P3. A multiline mutable slice gains trailing whitespace

The insertion after `[` tests for a space or tab before choosing between `mut` and `mut `. A line break also separates `mut` from the slice bound, so the extra space becomes trailing whitespace. Treat LF and CRLF as existing separators. Keep the current spacing for a bound or colon on the same line. [Slice insertion](../../src/migrate.odin#L43), [migration contract](../comments.md#formatting).

```loke
package main;

main :: proc() {
	x := &mut a[
		:
	];
}
```

`lokec -migrate` succeeds and writes a space between `a[mut` and the line break. `lokec -fmt-check` then lists the rewritten file and exits 1. Running `-fmt` removes that space. The rewrite adds the trailing space with either LF or CRLF.

## Simplification and boundaries

- **P3 — Limit the comment scan to the moved groups.** Every `migrate_spelling` visits all file comments, even for a bare legacy `move_only` with no groups to inspect. This multiplies work by the number of declarations and comments in a generated file. Skip the scan when there are no groups. For groups, binary-search the lexer-ordered comments for the first offset in the span and stop at its end. Check coverage by the moved attributes only. [Comment validation](../../src/migrate.odin#L140), [ordered lexer collection](../../src/lexer.odin#L190).
- **P3 — Share a temporary rewritten-source scope with the formatter.** Both tools clone the entire output, register it as a new source, and lex and parse it. The source loader takes ownership of that copy through compiler teardown, so checking many changed files retains one extra copy and line index per file. Use a scoped probe that borrows the rewrite buffer and releases temporary metadata when no diagnostics refer to it. Keep the migration tree comparison and formatter token comparison in their own validators. Preserve probe diagnostic spans until they are discarded or reported. [Migration probe](../../src/migrate.odin#L62), [formatter probe](../../src/formatter.odin#L79), [source ownership](../../src/source.odin#L127).
- **Keep parser-derived spans, ordered edits, and pre-write validation.** Parser spans distinguish legacy mutable slice syntax from an address operation. Sorting edit spans enables a single forward copy and makes overlap detection independent of AST traversal order. The AST comparison catches precedence changes and the shared rewrite driver keeps file selection, check mode, and writing together. The supported refusals for anonymous records and comments have dedicated coverage. [Legacy slice recognition](../../src/parser.odin#L2550), [ordered edits](../../src/migrate.odin#L93), [shared rewrite driver](../../src/formatter.odin#L20), [refusal cases](../../tests/corpus_test.odin#L1985).
