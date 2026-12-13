# Review of `src/source.odin`

## CLI carets start one column late

Save these lines as `case.loke` and run `lokec case.loke -doc`.

```loke
package main;
main :: proc() { a := missing; }
```

L0315 correctly reports line 2, byte column 23. Counting from zero in the printed lines, `missing` starts at index 26 and the first caret at 27. The source row prints the line number followed by ` | `. The spacer and marker rows reserve `gutter + 1` blanks and then print another space before the bar. Use `gutter` in both calls. Check the positions of the bars and the first caret in captured stderr for single- and double-digit lines. Keep the byte column used for source locations separate from the indentation used for display. [Renderer](../../src/source.odin#L399), [byte columns](../../src/source.odin#L181), [location consumer](../../src/check_builtin.odin#L1085).

## A slash pair in earlier text can truncate an unrelated underline

Replace line 2 with either example below. In each case the compiler prints a single caret for `missing` instead of seven.

```loke
main :: proc() { /* // */ a := missing; }
```

```loke
main :: proc() { s := `hello
// world`; a := missing; }
```

`code_end` scans each line from an empty quote state and treats the first unquoted `//` as a trailing comment. It misses nested block comments and raw strings opened on a previous line. A cutoff before the diagnostic makes the width clamp to one. The existing tests cover quoted slashes on a single line. [Comment rules](../grammar.md#whitespace-and-comments), [scanner](../../src/source.odin#L218), [clamp](../../src/source.odin#L407), [tests](../../src/front_end_test.odin#L177).

Remove this second partial lexer. The lexer already records sorted comment spans. Share the binary search in `first_comment_after` with the source layer, find an actual line comment starting inside the marked range on this line, and trim blanks before it. With no such comment, clip only to the line and span ends. This also handles sources rejected before lexing, whose comment list is empty. Keep a test for a real trailing comment alongside both examples. [Comment collection](../../src/lexer.odin#L149), [existing search](../../src/doc_comments.odin#L79), [invalid input](../../src/source.odin#L106).

## A filename beginning with two dots stays absolute

From the file's directory, give the compiler the absolute path to a copy of the first example named `..input.loke`. The diagnostic prints the full path. The prefix check mistakes any name beginning with two dots for a parent directory. After normalizing separators, exclude only `..` and paths starting with `../` from successful relative results. Add this case to the existing inside/outside tests. [Display policy](../../src/source.odin#L119), [host separators](../../src/paths.odin#L108), [path tests](../../src/front_end_test.odin#L160).

## Structure and cost

- Keep the compact file and byte offsets, the exact-sized array of line starts, and binary search. The extra linear pass avoids growing arrays in checkpoint storage. Debug information, editor positions and queries share these offsets. [Index](../../src/source.odin#L144), [debug information](../../src/emit_llvm_debug.odin#L400), [editor positions](../../lsp/paths.odin#L108), [queries](../../src/queries.odin#L107).
- An overlay loaded for a checkpoint is cloned into temporary ownership and then cloned again into the semantic arena. Let the registration helper accept borrowed text and an optional owned disk buffer. Keep the existing size and BOM checks before copying. Clone borrowed text once into its final allocator and retain the batch disk buffer directly. Session overlays can change while an older snapshot still needs its text. [Overlay load](../../src/source.odin#L68), [second copy](../../src/source.odin#L100), [checkpoint setup](../../src/session.odin#L115), [ownership](../compiler-architecture.md#allocation-domains).
- Keep diagnostic ownership and rollback together. Separate CLI formatting from that bookkeeping. Sorting and equality both enumerate the same six fields, and a new field added to only one list could break grouping. Give both one comparison function. Preserve note comparison in the analysis that requires it. Merging many distinct notes for one repeated error can take quadratic time through repeated linear searches. Measure large generic errors before adding a set for membership alongside ordered output. [Rollback](../../src/source.odin#L303), [sort and merge](../../src/source.odin#L347), [equality](../../src/source.odin#L386), [analysis consumer](../../src/borrow_program.odin#L171).

## Verification

Reviewed the complete file at `88658ac4`. Built the compiler on Windows and ran the examples with `-doc`, comparing character positions in captured stderr for the ASCII case. Inspected the [source encoding rules](../grammar.md#source-encoding), [encoding cases](../../tests/corpus_test.odin#L4160) and [size guard test](../../src/front_end_test.odin#L2313). The findings affect presentation. No language acceptance discrepancy was established. Allocation and complexity observations are from inspection. No benchmark or full suite was run.
