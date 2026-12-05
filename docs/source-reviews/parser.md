# Review of `src/parser.odin`

## Empty generic parameter lists pass syntax checking

`lokec -parse-only` accepts each of these declarations after `package main;`. The grammar requires at least one group between the parentheses. The parser sees the closing parenthesis before its loop runs and returns success. Records may omit the entire list, so check for the empty list only after consuming its opening parenthesis. The procedure-group parser already diagnoses the equivalent case at its closing delimiter. [Generic list parser](../../src/parser.odin#L3720), [procedure groups](../../src/parser.odin#L3563), [record grammar](../grammar.md#records), [interface grammar](../grammar.md#interfaces).

```loke
A :: struct() {}
B :: union() { yes, no }
C :: interface() {}
```

Controls with `struct {}` and `struct($T: type) { x: T }` both passed.

## Compound assignment accepts multiple destinations during parsing

The program below passes `-parse-only` and fails during checking with L0360. The assignment production permits a list of destinations only for plain `=`. The parser restricts the right side when it recognizes a compound operator but keeps the whole left list. Report the arity error at the compound operator while the parser still has the list and keep the recovered assignment for editor queries. A single-destination compound assignment and an ordinary multiple assignment both passed the syntax check. [Statement parser](../../src/parser.odin#L1480), [checker diagnostic](../../src/check_stmt.odin#L1097), [assignment grammar](../grammar.md#statements).

```loke
package main;
main :: proc() { a := 1; b := 2; a, b += 1; }
```

## Hooks admit procedure types and procedure groups

Inside `impl T`, both `h :: hook(drop) proc(self: inout);` and `h :: hook(drop) proc{destroy};` pass `-parse-only`. The grammar admits a procedure body or an explicit `---` declaration. The hook parser accepts every result of the general procedure parser. Check the returned syntax kind before constructing the hook node and keep the conventional forms valid. The operator parser already diagnoses a bare signature with L0243 and deliberately accepts groups for operators. [Hook parser](../../src/parser.odin#L4125), [operator parser](../../src/parser.odin#L4085), [procedure grammar](../grammar.md#procedures).

## Structure and simplification

- **Eliminate a delimiter scan on valid parallel blocks.** Recognition scans a parenthesized header once, then parsing scans the header again and scans the entire body to inspect the token after its closing brace. For nested parallel blocks each enclosing scan revisits the inner tokens. With nesting depth D, that lookahead alone can visit O(D²) tokens over D nested empty blocks, within the parser's nesting limit. Keep the lookahead needed to distinguish a call from a block. After parsing the block, inspect the next token and its adjacency to the closing brace to diagnose a mistaken composite literal. Preserve recovery for malformed bodies. [Recognition](../../src/parser.odin#L1932), [body scan](../../src/parser.odin#L1971).
- **Give multi-token operator spelling one recognizer.** Lookahead accepts an optional equals sign after both bracket forms. The consuming parser only accepts it after `[]`. A shared recognizer returning the canonical spelling and token count would keep these two decisions consistent and preserve diagnostic spans. The grammar lists `[]`, `[]=` and `[:]`. [Lookahead](../../src/parser.odin#L4049), [consumption](../../src/parser.odin#L4153), [operator grammar](../grammar.md#procedures).
- **Keep the token slice, cursor, and per-file arena.** Lookahead uses indexed access and the result owns the lifetime of many small syntax nodes. The cached type-or-literal probe avoids reparsing nested literals. These choices suit forward parsing and editor recovery. The existing declaration, statement, expression, and type production groups are natural boundaries if the file is split. Keep cursor state, progress checks and recovery primitives shared across the groups. [Parser entry](../../src/parser.odin#L63), [statement recovery](../../src/parser.odin#L1356), [precedence parsing](../../src/parser.odin#L2320), [argument probe](../../src/parser.odin#L2758).

Verification used the workspace compiler's parse-only entry point for the three syntax discrepancies and checked the compound assignment through the normal compiler frontend. The complexity estimate follows the token scans in source. No timing benchmark was run.
