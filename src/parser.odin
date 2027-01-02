// Recursive-descent parser for grammar.md.
//
// Two invariants:
//   * A node's span ends at the last token actually *consumed*, never at the
//     token an `expect` tripped over.
//   * Nothing recurses without a depth guard. Recursive descent plus a fuzzer
//     that duplicates `(` is a stack overflow otherwise.
package lokec

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

// The limit is on *node* nesting, not just parser recursion, because every
// later phase walks the tree recursively — a flat parse of `1 + 1 + 1 + ...`
// still builds a left spine one node deep per term.
//
// Nested calls are the costliest shape measured: about 10 KB of stack per level
// through checking and emission, crashing near 6500 on `COMPILER_STACK`. A
// 32 KB budget per level keeps a threefold margin and leaves room for
// compile-time evaluation beneath the deepest expression.
//
// A thread may have less: a Linux hard limit caps the stack, and a host that
// embeds the compiler may parse on a small one. `nest_limit` lowers the limit
// only where half of `COMPILER_STACK` is not left, so that how deep the parser
// was called never changes which programs an ordinary run accepts.
@(private = "file")
MAX_NEST :: COMPILER_STACK / (32 * 1024)

@(private = "file")
nest_limit :: proc() -> int {
	return min(MAX_NEST, int(stack_remaining() / (16 * 1024)))
}

// `Case` is a `case` label that begins with `$`, where a call of that is a pattern
// (grammar.md "Switch").
@(private = "file")
Type_Value :: enum { None, Whole, Case }

@(private = "file")
Parser :: struct {
	c:              ^Compiler,
	file:           u32,
	tokens:         []Token,
	index:          int,
	last:           Token, // last token consumed; every node's span ends here
	depth:          int,
	max_depth:      int, // `nest_limit` where parsing began
	// The deepest `depth` reached, which measures a finished subtree's height.
	peak:           int,
	depth_reported: bool,
	// The next `{` opens a body, not a composite literal: a `where` declaration's,
	// or a header's that lost its `(`.
	no_composite:   bool,
	statement_at:   u32, // where the statement after a `.` that ends its line begins, once one does
	// Where a written type may be the whole of a value; `parse_postfix` consumes it.
	type_value:     Type_Value,
	// In a declaration's type and in no list there, so a `:` after `$T` begins the constant's
	// value (grammar.md "Declarations").
	declared_type:  bool,
	// Silences diagnostics while frames unwind from the depth limit.
	suppress:       bool,
	// The last `parse_error` reported nothing, so it takes no note.
	unreported:     bool,
	// The last declaration whose line went on after it: what reads as its value is only
	// how that began.
	unread:         ^Decl,
	// The last item was none, so the next one that is none is not reported.
	stray_item:     bool,
	// Inside a result type, where a `proc` is a type: what follows its
	// signature belongs to the procedure being declared, and an expression
	// nested in the type is an expression again (grammar.md "Procedures").
	signature_only: bool,
	// A type or literal an argument's type probe already parsed, handed to the
	// expression reparse so nested ones are not parsed exponentially.
	probed:         Probed_Literal,
	imports:        [dynamic]^Item_Import,
	implied:        [Implied_Dependency][dynamic]u32, // `File.implied`
	earlier_spellings: [dynamic]Earlier_Spelling,
	earlier_slices: [dynamic]Earlier_Slice,
	// Just past the `[` of the slice parsed last, where `-migrate` writes `mut`.
	slice_open:     u32,
	unopened:       Unopened_Header, // the last header without its `(`
	// `T` of a `proc<T>`, which its first mention in the parameters then binds.
	unbound:        []Token,
	bound:          [dynamic]Text_Edit, // where that is
	unbound_mark:   int,
	accept_earlier_spellings: bool, // `-migrate`, which rewrites them
	allocator:      mem.Allocator,
}

// With an explicit allocator, syntax borrows its lifetime and File.arena stays
// empty. The default owns a per-file arena.
parse :: proc(c: ^Compiler, file: u32, tokens: []Token, syntax_allocator := mem.Allocator{}, accept_earlier_spellings := false) -> File {
	result := File {
		file = file,
	}
	// Not `mem.Dynamic_Arena`: it refuses allocations over its block size, and
	// `append` drops that error.
	allocator := syntax_allocator
	if allocator.procedure == nil {
		if err := virtual.arena_init_growing(&result.arena); err != nil {
			panic("cannot reserve a syntax arena")
		}
		allocator = virtual.arena_allocator(&result.arena)
	}
	p := Parser {
		c         = c,
		file      = file,
		tokens    = tokens,
		max_depth = nest_limit(),
		allocator = allocator,
		imports   = make([dynamic]^Item_Import, 0, 0, allocator),
		earlier_spellings = make([dynamic]Earlier_Spelling, 0, 0, allocator),
		earlier_slices = make([dynamic]Earlier_Slice, 0, 0, allocator),
		accept_earlier_spellings = accept_earlier_spellings,
	}
	for &offsets in p.implied {
		offsets = make([dynamic]u32, 0, 0, allocator)
	}
	tag_written_move_only(&p)
	parse_package_clause(&p, &result)
	result.items = parse_items(&p, stop_at_rbrace = false)
	result.imports = p.imports[:]
	for &offsets, kind in p.implied {
		// Ascending, as `File.implied` promises: a declaration or a call records
		// its use at its start once it is parsed, after those inside it.
		slice.sort(offsets[:])
		result.implied[kind] = offsets[:]
	}
	result.earlier_spellings = p.earlier_spellings[:]
	result.earlier_slices = p.earlier_slices[:]
	return result
}

// The tokens of a text no file holds, as the parser left them: a contextual
// keyword it read as one carries the keyword's kind, and a reserved word it
// read as a member name is an identifier (grammar.md "Keywords"). What the
// parser would report goes unsaid.
parse_text_tokens :: proc(text: string) -> []Token {
	scratch: Compiler
	defer destroy_compilation(&scratch)
	append(&scratch.sources, Source{text = text})
	tokens := lex(&scratch, 0)
	file := parse(&scratch, 0, tokens)
	destroy_ast(&file)
	return tokens
}

@(private = "file")
parse_items :: proc(p: ^Parser, stop_at_rbrace: bool) -> []Item {
	items := make([dynamic]Item, 0, 0, p.allocator)
	for !at(p, .EOF) {
		if stop_at_rbrace && at(p, .Rbrace) {
			break
		}
		before := p.index
		if item, ok := parse_top_level_item(p); ok {
			append(&items, item)
		}
		if p.index == before {
			// Recovery must always make progress.
			advance(p)
		}
	}
	return items[:]
}

@(private = "file")
ast_new :: proc(p: ^Parser, $T: typeid) -> ^T {
	return new(T, p.allocator)
}

@(private = "file")
one :: proc(p: ^Parser, value: $T) -> []T {
	list := make([]T, 1, p.allocator)
	list[0] = value
	return list
}

// Call after parsing children so the span ends at the last consumed token.
@(private = "file")
new_expr :: proc(p: ^Parser, $T: typeid, lo: u32) -> ^T {
	n := new(T, p.allocator)
	n.span = Span {
		file = p.file,
		lo   = lo,
		hi   = max(p.last.hi, lo),
	}
	return n
}

@(private = "file")
error_item :: proc(p: ^Parser, span: Span) -> Item {
	item := ast_new(p, Item_Error)
	item.span = span
	item.has_error = true
	return item
}

@(private = "file")
error_stmt :: proc(p: ^Parser, span: Span) -> Stmt {
	stmt := ast_new(p, Stmt_Error)
	stmt.span = span
	stmt.has_error = true
	return stmt
}

@(private = "file")
new_stmt :: proc(p: ^Parser, $T: typeid, start: Token) -> ^T {
	n := new(T, p.allocator)
	n.span = span_to_here(p, start)
	return n
}

@(private = "file")
error_expr :: proc(p: ^Parser, span: Span) -> Expr {
	expr := ast_new(p, Expr_Error)
	expr.span = span
	expr.has_error = true
	return expr
}

@(private = "file")
current :: proc(p: ^Parser) -> Token {
	return p.tokens[min(p.index, len(p.tokens) - 1)]
}

@(private = "file")
peek_token :: proc(p: ^Parser, offset: int) -> Token {
	return p.tokens[min(p.index + offset, len(p.tokens) - 1)]
}

@(private = "file")
at :: proc(p: ^Parser, kind: Token_Kind) -> bool {
	return current(p).kind == kind
}

@(private = "file")
advance :: proc(p: ^Parser) -> Token {
	t := current(p)
	if p.index < len(p.tokens) - 1 {
		p.index += 1
	}
	p.last = t
	return t
}

@(private = "file")
advance_by :: proc(p: ^Parser, count: int) {
	for _ in 0 ..< count {
		advance(p)
	}
}

@(private = "file")
allow :: proc(p: ^Parser, kind: Token_Kind) -> bool {
	if at(p, kind) {
		advance(p)
		return true
	}
	return false
}

@(private = "file")
span_of :: proc(p: ^Parser, t: Token) -> Span {
	return Span{file = p.file, lo = t.lo, hi = t.hi}
}

@(private = "file")
span_to_here :: proc(p: ^Parser, start: Token) -> Span {
	return Span{file = p.file, lo = start.lo, hi = max(p.last.hi, start.hi)}
}

@(private = "file")
text_of :: proc(p: ^Parser, t: Token) -> string {
	return p.c.sources[p.file].text[t.lo:t.hi]
}

// Contextual keywords arrive as identifiers.
@(private = "file")
is_contextual :: proc(p: ^Parser, word: string) -> bool {
	return at(p, .Ident) && text_of(p, current(p)) == word
}

// Whether a value follows `t` on its line, and not a word that other languages write
// after one, as in `p^ not in xs` and `if p^ do`.
@(private = "file")
value_follows :: proc(p: ^Parser, t: Token) -> bool {
	next := current(p)
	if line_ends_between(p, t, next) {
		return false
	}
	#partial switch next.kind {
	case .Int, .Float: return true
	case .Ident:       return !(is_contextual(p, "not") || is_contextual(p, "do") || is_contextual(p, "then"))
	}
	return false
}

@(private = "file")
append_implied :: proc(p: ^Parser, kind: Implied_Dependency, offset: u32) {
	append(&p.implied[kind], offset)
}

@(private = "file")
name_of :: proc(p: ^Parser, t: Token) -> Name {
	text := text_of(p, t)
	return Name{text = text, span = span_of(p, t), id = intern_identifier(p.c, text)}
}

@(private = "file")
parse_error :: proc(
	p: ^Parser,
	span: Span,
	code: string,
	label: string,
	format: string,
	args: ..any,
) {
	// Where one error already stands, a second is about how parsing went on.
	last := len(p.c.diagnostics) - 1
	p.unreported = p.suppress || last >= 0 && p.c.diagnostics[last].span.file == span.file && p.c.diagnostics[last].span.lo == span.lo
	if !p.unreported {
		error_labelf(p.c, span, code, label, format, ..args)
	}
}

// An error at a token that is not what belongs there, labelled with what it is.
@(private = "file")
found_error :: proc(p: ^Parser, t: Token, code: string, format: string, args: ..any) {
	if t.kind == .Error || p.last.kind == .Error && p.last.hi == t.lo {
		// The lexer has said what is wrong with it, or with what may have taken the one that
		// belongs here.
		p.unreported = true
		return
	}
	parse_error(p, span_of(p, t), code, fmt_found(p, t), format, ..args)
}

// An error for a `;`, a `,`, or an arm's `:` that is not here. Where the next line begins
// what can only follow it, it is missing from the end of the line before.
@(private = "file")
missing_separator :: proc(p: ^Parser, mark, code, what: string) {
	t := current(p)
	if !line_ends_between(p, p.last, t) || !begins_line(t.kind) {
		found_error(p, t, code, "expected %s", what)
		note_other_spelling(p, t)
		return
	}
	at := end_of(span_of(p, p.last))
	parse_error(p, at, code, fmt.tprintf("no `%s` here", mark), "expected %s", what)
	parse_fix(p, fmt.tprintf("Write the missing `%s`", mark), Text_Edit{at, mark})
}

// Whether a token of `kind` begins a statement, a declaration, or an element, or ends
// what holds them, and continues nothing.
@(private = "file")
begins_line :: proc(kind: Token_Kind) -> bool {
	#partial switch kind {
	case .EOF, .Ident, .Int, .Float, .String, .Raw_String, .Rune, .At, .Rbrace, .Period, .Dollar:
		return true
	case .In, .Or_Else, .Or_Return, .Else:
		return false
	}
	return any_keyword(kind)
}

// Notes which opening the end of the file leaves unclosed. A `}` that is indented unlike
// the line of its `{` closes that one by mistake, and tells better than the count which
// block lacks its own.
@(private = "file")
note_unclosed :: proc(p: ^Parser) {
	if p.unreported {
		return
	}
	open := make([dynamic]Token, context.temp_allocator)
	for t, index in p.tokens {
		#partial switch t.kind {
		case .Lparen, .Lbracket, .Lbrace:
			append(&open, t)
		case .Rparen, .Rbracket, .Rbrace:
			if len(open) == 0 {
				return
			}
			from := pop(&open)
			if t.kind == .Rbrace && from.kind == .Lbrace && line_ends_between(p, p.tokens[max(index - 1, 0)], t) &&
			   line_indent(p, from) != line_indent(p, t) {
				parse_note(p, span_of(p, from), "this `{{` may be the one left open: the `}}` that closes it is indented for another")
				return
			}
		}
	}
	if len(open) > 0 {
		last := open[len(open) - 1]
		parse_note(p, span_of(p, last), "this `%s` is not closed", text_of(p, last))
	}
}

// The spaces and tabs that begin the line `t` is on.
@(private = "file")
line_indent :: proc(p: ^Parser, t: Token) -> string {
	text := p.c.sources[p.file].text
	line := text[strings.last_index_byte(text[:t.lo], '\n') + 1:]
	return line[:len(line) - len(strings.trim_left(line, " \t"))]
}

// Adds to what the `parse_error` just before reported.
@(private = "file")
parse_note :: proc(p: ^Parser, span: Span, format: string, args: ..any) {
	if !p.unreported {
		add_notef(p.c, span, format, ..args)
	}
}

// Attaches a correction to it.
@(private = "file")
parse_fix :: proc(p: ^Parser, title: string, edits: ..Text_Edit) {
	if !p.unreported {
		add_fix(p.c, title, ..apart(p, edits))
	}
}

// The edits with a blank wherever a word or number would otherwise join one beside it, as
// `x??0` would become `xor_else0`.
@(private = "file")
apart :: proc(p: ^Parser, edits: []Text_Edit) -> []Text_Edit {
	source := p.c.sources[p.file].text
	separated := slice.clone(edits, context.temp_allocator)
	for &edit in separated {
		before := edit.span.lo > 0 && is_ident_part(source[edit.span.lo - 1])
		after := int(edit.span.hi) < len(source) && is_ident_part(source[edit.span.hi])
		text := edit.text
		if text == "" {
			edit.text = " " if before && after else ""
			continue
		}
		edit.text = strings.concatenate({
			" " if before && is_ident_part(text[0]) else "", text, " " if after && is_ident_part(text[len(text) - 1]) else "",
		}, context.temp_allocator)
	}
	return separated
}

// For a correction whose edits are known only further on: the error just reported, and
// the correction, unless something was wrong on the way there.
@(private = "file")
report_mark :: proc(p: ^Parser) -> int {
	return p.unreported ? -1 : len(p.c.diagnostics)
}

@(private = "file")
fix_marked :: proc(p: ^Parser, mark: int, title: string, edits: ..Text_Edit) {
	if mark == len(p.c.diagnostics) {
		add_fix(p.c, title, ..apart(p, edits))
	}
}

// grammar.md "Keywords": a reserved word is a member name wherever one is
// written, and is retagged as the name it is read as.
@(private = "file")
expect_member_name :: proc(p: ^Parser, code: string, what: string) -> (Token, bool) {
	if next_statement_follows(p) {
		p.statement_at = current(p).lo
		found_error(p, current(p), code, "expected %s", what)
		return current(p), false
	}
	if reserved_keyword(current(p).kind) {
		return take_as(p, .Ident), true
	}
	return expect(p, .Ident, code, what)
}

// Whether the statement that cut an expression off at a `.` begins here.
@(private = "file")
at_cutting_statement :: proc(p: ^Parser) -> bool {
	return p.statement_at > 0 && current(p).lo == p.statement_at
}

// Whether what stands here, on a line after the `.` it follows, begins the next statement,
// as after a half-typed `if (r.`. Only where the program has an error either way: no `:=`,
// name, literal, or block follows a member.
@(private = "file")
next_statement_follows :: proc(p: ^Parser) -> bool {
	t, next := current(p), peek_token(p, 1)
	if p.last.kind != .Period || !line_ends_between(p, p.last, t) {
		return false
	}
	#partial switch t.kind {
	case .Ident:
		after := peek_token(p, 2)
		return next.kind == .Colon && (after.kind == .Assign || after.kind == .Colon) && next.hi == after.lo
	case .Return, .Defer, .Errdefer, .Mut, .Case, .Static, .Thread_Local:
		#partial switch next.kind {
		case .Int, .Float, .String, .Raw_String, .Rune:
			return true
		case .Ident:
			word := text_of(p, next)
			return word != "where" && word != "via"
		}
	case .If, .For, .Foreach, .Switch, .When:
		// `T.map(int){1}` is a literal, which holds no statement.
		body := next.kind == .Lparen ? matching_offset(p, 1) + 1 : 0
		if body == 0 || peek_token(p, body).kind != .Lbrace {
			return false
		}
		depth := 0
		for at := body; ; at += 1 {
			#partial switch kind := peek_token(p, at).kind; kind {
			case .Lparen, .Lbracket, .Lbrace:
				depth += 1
			case .Rparen, .Rbracket, .Rbrace:
				depth -= 1
				if depth == 0 { return false }
			case .Semicolon:
				if depth == 1 { return true }
			case .If, .For, .Foreach, .Switch, .When:
				if at == body + 1 && peek_token(p, at + 1).kind == .Lparen { return true }
			case .EOF:
				return true
			}
		}
	}
	return false
}

@(private = "file")
member_name_at :: proc(p: ^Parser, offset: int) -> bool {
	kind := peek_token(p, offset).kind
	return kind == .Ident || reserved_keyword(kind)
}

// A comma-separated list of names, or of member names. `ok` is false when a name
// was missing, which has been reported; the names before it are kept.
@(private = "file")
parse_name_list :: proc(p: ^Parser, code: string, what: string, members: bool) -> (names: []Name, ok: bool) {
	list := make([dynamic]Name, 0, 0, p.allocator)
	for {
		name: Token
		if members {
			name, ok = expect_member_name(p, code, what)
		} else {
			name, ok = expect(p, .Ident, code, what)
		}
		if !ok {
			break
		}
		append(&list, name_of(p, name))
		if !allow(p, .Comma) {
			break
		}
	}
	return list[:], ok
}

// A name already consumed, as an expression.
@(private = "file")
ident_expr :: proc(p: ^Parser, t: Token) -> ^Expr_Ident {
	e := new_expr(p, Expr_Ident, t.lo)
	// A token may have been taken after it.
	e.span.hi = t.hi
	e.name = text_of(p, t)
	e.name_id = intern_identifier(p.c, e.name)
	return e
}

// Consumes the current token as `kind`. The formatter lays out these tokens,
// so a contextual keyword the parser reads as one is spaced as a keyword, and a
// reserved word read as a member name as a name.
@(private = "file")
take_as :: proc(p: ^Parser, kind: Token_Kind) -> Token {
	if p.index < len(p.tokens) - 1 {
		p.tokens[p.index].kind = kind
	}
	return advance(p)
}

// `move_only` is a name. Directly before `struct`, which no name can be, it is
// the earlier spelling of `@(move_only)`, named so that it can be rejected well
// and rewritten by `-migrate`.
@(private = "file")
tag_written_move_only :: proc(p: ^Parser) {
	for index := 0; index + 1 < len(p.tokens); index += 1 {
		if p.tokens[index].kind == .Ident && p.tokens[index + 1].kind == .Struct && text_of(p, p.tokens[index]) == "move_only" {
			p.tokens[index].kind = .Move_Only
		}
	}
}

// A contextual keyword is lexed as `Ident`; a probe the parser rolled back may
// already have retagged it.
@(private = "file")
contextual_at :: proc(p: ^Parser, offset: int, kind: Token_Kind, word: string) -> bool {
	t := peek_token(p, offset)
	return t.kind == kind || t.kind == .Ident && text_of(p, t) == word
}

@(private = "file")
expect :: proc(p: ^Parser, kind: Token_Kind, code: string, what: string) -> (Token, bool) {
	if at(p, kind) {
		return advance(p), true
	}
	t := current(p)
	if kind == .Semicolon {
		missing_separator(p, ";", code, what)
	} else {
		found_error(p, t, code, "expected %s", what)
		note_other_spelling(p, t)
	}
	#partial switch kind {
	case .Rparen, .Rbracket, .Rbrace:
		if t.kind == .EOF { note_unclosed(p) }
	}
	if p.last.kind == .Ident && t.kind == .Ident && !line_ends_between(p, p.last, t) && token_spelling(p, t) == "" {
		// `new Account(...)` stops at the name after the word that is not Loke's.
		if hint := other_spelling(text_of(p, p.last)); hint != "" {
			parse_note(p, NO_SPAN, "%s", hint)
		}
	}
	return t, false // NOT consumed: never use this token to end a span
}

// What Loke writes for the word or operator `t`, on the error just reported there.
@(private = "file")
note_other_spelling :: proc(p: ^Parser, t: Token) {
	if hint := token_spelling(p, t); hint != "" {
		parse_note(p, NO_SPAN, "%s", hint)
		fix_other_spelling(p, t)
	}
}

// The edits that `token_spelling` describes, where they are few and need no value the
// source does not hold.
@(private = "file")
fix_other_spelling :: proc(p: ^Parser, t: Token) {
	at := span_of(p, t)
	next, second := peek_token(p, 1), peek_token(p, 2)
	#partial switch t.kind {
	case .Mut:
		fix_declaring_word(p, t)
	case .Arrow:
		if last := p.tokens[max(p.index - 1, 0)]; last.kind == .Ident && last.hi == t.lo && next.lo == t.hi && next.kind == .Ident {
			parse_fix(p, "Write `.`", Text_Edit{at, "."})
		}
	case .Not:
		parse_fix(p, "Remove `!`", Text_Edit{at, ""})
	case .Star, .Amp:
		// `p: *int`, `-> &Node`, and `[]*int`, where a type is due.
		#partial switch p.last.kind {
		case .Colon, .Arrow, .Rbracket:
			if next.kind == .Ident { parse_fix(p, "Write `^`", Text_Edit{Span{p.file, t.lo, next.lo}, "^"}) }
		}
	case .Else:
		if next.kind == .Colon { parse_fix(p, "Write `default`", Text_Edit{at, "default"}) }
	case .Semicolon, .Rparen:
		first := p.tokens[p.index - 2]
		parse_fix(p, first.kind == .Plus ? "Write `+= 1`" : "Write `-= 1`", Text_Edit{Span{p.file, first.lo, t.lo}, first.kind == .Plus ? " += 1" : " -= 1"})
	case .Ident:
		word := text_of(p, t)
		if exact := exact_spelling(word); exact != "" {
			parse_fix(p, fmt.tprintf("Write `%s`", exact), Text_Edit{at, exact})
			return
		}
		switch word {
		case "var", "let", "auto":
			fix_declaring_word(p, t)
		case "public", "pub", "export":
			if next.kind == .Ident && second.kind == .Colon { parse_fix(p, "Write `@(public)`", Text_Edit{at, "@(public)"}) }
		case "const":
			if next.kind == .Ident && second.kind == .Assign {
				parse_fix(p, fmt.tprintf("Write `%s :: ...`", text_of(p, next)), Text_Edit{Span{p.file, t.lo, next.lo}, ""}, Text_Edit{span_of(p, second), "::"})
			}
		case "while":
			if next.kind == .Lparen { parse_fix(p, "Write `for`", Text_Edit{at, "for"}) }
		case "loop":
			if next.kind == .Lbrace { parse_fix(p, "Write `for (;;)`", Text_Edit{at, "for (;;)"}) }
		case "elif", "elsif", "elseif":
			if next.kind == .Lparen { parse_fix(p, "Write `else if`", Text_Edit{at, "else if"}) }
		}
	}
}

// `var x = 1`, `let mut x: T = 1`, and `mut x := 1` without the words before the name.
@(private = "file")
fix_declaring_word :: proc(p: ^Parser, t: Token) {
	name, follows := peek_token(p, 1), peek_token(p, 2)
	if name.kind == .Mut { name, follows = follows, peek_token(p, 3) }
	if name.kind != .Ident { return }
	dropped := Text_Edit{Span{p.file, t.lo, name.lo}, ""}
	#partial switch follows.kind {
	case .Assign: parse_fix(p, fmt.tprintf("Write `%s := ...`", text_of(p, name)), dropped, Text_Edit{span_of(p, follows), ":="})
	case .Colon:  parse_fix(p, fmt.tprintf("Remove `%s`", text_of(p, t)), dropped)
	}
}

// Whether `mut x := 1;` or `mut x = 1;` stands here, where a statement may.
@(private = "file")
declares_mut :: proc(p: ^Parser) -> bool {
	follows := peek_token(p, 2).kind
	return at(p, .Mut) && peek_token(p, 1).kind == .Ident && (follows == .Colon || follows == .Assign) &&
		(p.last.kind == .Semicolon || p.last.kind == .Lbrace || p.last.kind == .Rbrace)
}

@(private = "file")
TYPE_DECLARATION :: "a type is declared `Name :: struct { ... }`, and so with `union`, `enum`, and `interface`"

@(private = "file")
PROC_DECLARATION :: "a procedure is declared `name :: proc(...) -> Result { ... }`"

@(private = "file")
NAMELESS :: "a procedure without a name is written `proc(x: int) -> int { return x; }`"

@(private = "file")
POWER :: "a power is `x * x`, or `pow(x, y)` of `core:math`"

@(private = "file")
token_spelling :: proc(p: ^Parser, t: Token) -> (hint: string) {
	#partial switch t.kind {
	case .Ident:
		hint = other_spelling(text_of(p, t))
		// `Point struct {` and `main proc() {`, without the `::` between.
		if next := peek_token(p, 1); hint == "" && t.lo == current(p).lo && !line_ends_between(p, t, next) {
			#partial switch next.kind {
			case .Struct, .Union, .Enum, .Interface: hint = TYPE_DECLARATION
			case .Proc:                              hint = PROC_DECLARATION
			case .Ident:
				if peek_token(p, 2).kind == .Lparen && p.last.kind != .Ident { hint = PROC_DECLARATION } // `int add(...) {`
			}
		}
	case .Mut:
		if declares_mut(p) {
			hint = "a local may always be assigned again, so it is declared `name := value;`"
		} else if p.last.kind == .Colon {
			hint = "`mut` stands in a type only after its `^` or `[]`, as in `^mut T`; a parameter that its procedure changes is `name: inout T`"
		}
	case .Comma:
		if p.index >= 2 && p.tokens[p.index - 2].kind == .Arrow {
			hint = "a procedure returns one value; several are the fields of a record: `-> (count: int, name: string)`"
		}
	case .Range, .Period:
		// `...`, before the type or after it.
		before, next := p.tokens[max(p.index - 1, 0)], peek_token(p, 1)
		if before.kind == .Range && before.hi == t.lo || t.lo == current(p).lo && next.kind == .Period && next.lo == t.hi {
			hint = "a parameter that takes any number of arguments is written `values: ..T`"
		}
	case .Type:
		aliases := t.lo == current(p).lo && peek_token(p, 2).kind == .Assign
		hint = aliases ? "another name for a type is declared `Name :: Type;`" : TYPE_DECLARATION
	case .Struct, .Union, .Enum, .Interface:
		hint = TYPE_DECLARATION
	case .Proc:
		hint = PROC_DECLARATION
	case .Else:
		if peek_token(p, 1).kind == .Colon {
			hint = "the arm for every other value is written `default:`"
		} else {
			hint = "an `else` stands right after the `}` of its `if`"
		}
	case .Question:
		hint = "a value that may be absent has the type `Option(T)`"
	case .Not:
		// `assert!(x)`, which names a macro.
		if p.last.kind == .Ident && p.last.hi == t.lo && peek_token(p, 1).kind == .Lparen {
			hint = "a call is the procedure's name and its arguments, `name(value)`"
		}
	case .Lt, .Lbracket:
		#partial switch p.last.kind {
		case .Ident:
			if t.kind == .Lt {
				hint = fmt.tprintf("the arguments of a generic type are written in parentheses: `%s(...)`", text_of(p, p.last))
			} else {
				hint = "an array's length comes before the type of its elements: `[10]int`, or `[]int` for a slice"
			}
		case .Map:
			hint = "a map type is written `map[Key]Value`"
		case .Proc, .Struct, .Union:
			hint = "a generic parameter is marked by `$` where it is first named: `proc(values: []$T) -> T`, or `struct($T: type) { ... }`"
		}
	case .Assign:
		if at_fat_arrow(p, t) {
			hint = NAMELESS
		} else if before := p.tokens[max(p.index - 1, 0)]; before.hi == t.lo {
			#partial switch before.kind {
			case .Eq_Eq, .Not_Eq:   hint = "two values are compared with `==` or `!=`"
			case .And_And, .Or_Or: hint = "`&&` and `||` have no assignment of their own: write `x = x && y`"
			}
		}
	case .Pipe, .Or_Or:
		if p.last.kind == .Ident {
			hint = "a type that is one of several is a union with labels: `(number: int | text: string)`"
		} else {
			hint = NAMELESS
		}
	case .Star, .Star_Eq, .Caret, .Amp:
		if t.kind == .Amp && receiver_follows(p) {
			hint = other_spelling("self")
			break
		}
		if before := p.tokens[max(p.index - 1, 0)]; t.kind != .Caret && before.kind == .Star && before.hi == t.lo {
			hint = POWER
			break
		}
		hint = "a pointer type is written `^T`, and what `p` points to is `p^`"
	case .Arrow:
		// `p->x`, or a signature with no `proc` before it.
		if last := p.tokens[max(p.index - 1, 0)]; last.kind == .Ident && last.hi == t.lo {
			hint = "a member is selected by `.`, through a pointer too"
		} else {
			hint = "a procedure is written `proc(...) -> Result { ... }`"
		}
	case .Semicolon, .Rparen:
		// `x++` reads as `x` plus the operand after a unary `+`.
		if p.index < 2 {
			break
		}
		first, second := p.tokens[p.index - 2], p.tokens[p.index - 1]
		if first.kind == second.kind && first.hi == second.lo && (first.kind == .Plus || first.kind == .Minus) {
			hint = first.kind == .Plus ? "one is added by `x += 1`" : "one is subtracted by `x -= 1`"
		}
	}
	if hint == "" && follows_cast(p, t) {
		hint = fmt.tprintf("a conversion is written `%s(value)`", text_of(p, p.tokens[p.index - 2]))
	}
	return
}

// Whether `&self` or `&mut self` stands here.
@(private = "file")
receiver_follows :: proc(p: ^Parser) -> bool {
	name := peek_token(p, peek_token(p, 1).kind == .Mut ? 2 : 1)
	return name.kind == .Ident && text_of(p, name) == "self"
}

// Whether `t` is the operand of `(int)x`, a cast of another language.
@(private = "file")
follows_cast :: proc(p: ^Parser, t: Token) -> bool {
	if p.index < 4 || t.lo != current(p).lo || line_ends_between(p, p.last, t) || !begins_failure_operand(p) {
		return false
	}
	before := p.tokens[p.index - 4:p.index]
	#partial switch before[0].kind {
	case .Ident, .Rparen, .Rbracket: // a call
		return false
	}
	return before[1].kind == .Lparen && before[3].kind == .Rparen && is_predeclared_type_name(text_of(p, before[2]))
}

@(private = "file")
fmt_found :: proc(p: ^Parser, t: Token) -> string {
	if t.kind == .EOF {
		return "end of file"
	}
	if at_fat_arrow(p, t) {
		return "found `=>`"
	}
	return strings.concatenate({"found `", text_of(p, t), "`"}, context.temp_allocator)
}

// Whether `t` begins a `=>`, which is two tokens.
@(private = "file")
at_fat_arrow :: proc(p: ^Parser, t: Token) -> bool {
	next := peek_token(p, 1)
	return t.kind == .Assign && t.lo == current(p).lo && next.kind == .Gt && next.lo == t.hi
}

@(private = "file")
deepen :: proc(p: ^Parser, by: int) {
	p.depth += by
	p.peak = max(p.peak, p.depth)
}

// One level deeper, and whether that passes the limit. The caller undoes the
// level with `defer p.depth -= 1`.
@(private = "file")
too_deep :: proc(p: ^Parser) -> bool {
	deepen(p, 1)
	return p.depth > p.max_depth
}

// How much deeper than its start the subtree `parse` built goes. Once that
// subtree returns, `depth` is back at the start, so a spine built on it, as
// `(a.b.c).d.e` builds one, starts from this height instead.
@(private = "file")
measure_height :: proc(p: ^Parser, parse: proc(p: ^Parser) -> Expr) -> (Expr, int) {
	base, outer := p.depth, p.peak
	p.peak = base
	e := parse(p)
	height := p.peak - base
	p.peak = max(outer, p.peak)
	return e, height
}

// Report the depth limit once, then silence the unwind.
@(private = "file")
depth_exceeded :: proc(p: ^Parser) -> Expr {
	t := current(p)
	if !p.depth_reported {
		p.depth_reported = true
		errorf(
			p.c,
			span_of(p, t),
			"L0222",
			"expression nests more than %d levels deep",
			p.max_depth,
		)
		if p.max_depth < MAX_NEST {
			add_notef(p.c, NO_SPAN, "the limit is %d where the compiler has its full %d MiB of stack", MAX_NEST, COMPILER_STACK / (1024 * 1024))
		}
	}
	p.suppress = true
	return error_expr(p, span_of(p, t))
}

@(private = "file")
sync_to_item :: proc(p: ^Parser) {
	sync_to_boundary(p, .Item, true)
}

// Resynchronises one malformed list element without consuming its close.
@(private = "file")
resync_list :: proc(p: ^Parser) -> bool {
	paren, bracket, brace := 0, 0, 0
	if at_cutting_statement(p) {
		return false
	}
	for !at(p, .EOF) {
		kind := current(p).kind
		if paren == 0 && bracket == 0 && brace == 0 {
			if kind == .Semicolon || kind == .Rbrace {
				return false // a boundary an enclosing construct owns
			}
			if kind == .Comma {
				advance(p)
				return true
			}
		}
		#partial switch kind {
		case .Lparen:
			paren += 1
		case .Rparen:
			if paren == 0 {
				return false
			}
			paren -= 1
		case .Lbracket:
			bracket += 1
		case .Rbracket:
			if bracket == 0 {
				return false
			}
			bracket -= 1
		case .Lbrace:
			brace += 1
		case .Rbrace:
			// Clamp a stray nested brace so the outer separator stays visible.
			brace = max(brace - 1, 0)
		}
		advance(p)
	}
	return false
}

// Consumes a list separator or resynchronises, and returns whether another
// element may follow. `malformed` says the element just parsed has reported
// itself; it and any skipped tokens are folded into `bad`, for the enclosing node.
@(private = "file")
next_element :: proc(p: ^Parser, malformed: bool, what: string, bad: ^bool) -> bool {
	bad^ ||= malformed
	if allow(p, .Comma) {
		return true
	}
	#partial switch current(p).kind {
	case .EOF, .Semicolon, .Rparen, .Rbrace, .Rbracket:
		return false // the missing close is the useful error, not this token
	}
	if !malformed {
		missing_separator(p, ",", "L0253", what)
		// On a line of its own stands the next element, unless it is a declaration.
		if line_ends_between(p, p.last, current(p)) && begins_line(current(p).kind) && !scans_list_colon(p, 0, false) {
			bad^ = true
			return true
		}
	}
	bad^ = true
	return resync_list(p)
}

// `next_element` for the body of a record or an enum, whose entries stand on
// lines of their own: a `;` between two, or nothing, is one error that loses
// neither.
@(private = "file")
next_body_entry :: proc(p: ^Parser, malformed: bool, what: string, bad: ^bool) -> bool {
	separated := at(p, .Semicolon)
	next := separated ? 1 : 0
	entry_follows := separated && peek_token(p, 1).kind == .Rbrace || peek_token(p, next).kind == .At
	if member_name_at(p, next) {
		// A constant or a variable begins what follows a body that was not closed.
		name, after := peek_token(p, next), peek_token(p, next + 1)
		#partial switch after.kind {
		case .Comma, .Semicolon, .Rbrace, .Assign:
			entry_follows = true
		case .Colon:
			second := peek_token(p, next + 2).kind
			entry_follows = second != .Colon && second != .Assign
		case:
			// A name alone on its line, as an enum's member may be, or `int x`.
			entry_follows = separated && after.kind == .Ident || line_ends_between(p, name, after)
		}
	}
	if !entry_follows {
		return next_element(p, malformed, what, bad)
	}
	if !malformed {
		missing_separator(p, ",", "L0253", what)
		if separated { parse_fix(p, "Write `,`", Text_Edit{span_of(p, current(p)), ","}) }
	}
	bad^ = true
	allow(p, .Semicolon)
	return true
}

// Skips to the next of `kinds` outside braces opened on the way, or to the end of
// the file.
@(private = "file")
skip_to :: proc(p: ^Parser, kinds: ..Token_Kind) {
	braces := 0
	for !at(p, .EOF) && (braces > 0 || !slice.contains(kinds, current(p).kind)) {
		#partial switch advance(p).kind {
		case .Lbrace: braces += 1
		case .Rbrace: braces = max(braces - 1, 0)
		}
	}
}

// True when recovery already stands at the next construct or boundary.
@(private = "file")
at_construct_start :: proc(p: ^Parser) -> bool {
	#partial switch current(p).kind {
	case .EOF, .Semicolon, .Rbrace, .At, .Import, .Foreign, .Impl, .When:
		return true
	}
	return starts_declaration(p) || at_cutting_statement(p)
}

@(private = "file")
sync_to_statement :: proc(p: ^Parser, stop_after_brace := false) {
	if at_cutting_statement(p) {
		return
	}
	sync_to_boundary(p, .Statement, stop_after_brace)
}

@(private = "file")
Sync_Context :: enum {
	Item,
	Statement,
	Header, // an initial statement's, which stops short of its `)` and the body
}

// Nested delimiters are skipped; an unmatched `}` belongs to the outer block.
@(private = "file")
sync_to_boundary :: proc(p: ^Parser, mode: Sync_Context, stop_after_brace: bool) {
	paren_depth, bracket_depth, brace_depth := 0, 0, 0
	consumed := false
	for !at(p, .EOF) {
		t := current(p)
		at_outer := paren_depth == 0 && bracket_depth == 0 && brace_depth == 0
		if at_outer {
			if t.kind == .Semicolon {
				advance(p)
				return
			}
			if t.kind == .Rbrace {
				return
			}
			if mode == .Header && (t.kind == .Rparen || t.kind == .Lbrace) {
				return
			}
			if mode == .Item && consumed {
				#partial switch t.kind {
				case .Import, .Foreign, .Impl, .When, .Package:
					return
				}
			}
		}

		#partial switch t.kind {
		case .Lparen:
			paren_depth += 1
		case .Rparen:
			paren_depth = max(paren_depth - 1, 0)
		case .Lbracket:
			bracket_depth += 1
		case .Rbracket:
			bracket_depth = max(bracket_depth - 1, 0)
		case .Lbrace:
			brace_depth += 1
		case .Rbrace:
			if brace_depth > 0 {
				brace_depth -= 1
			}
		}
		advance(p)
		consumed = true
		if stop_after_brace &&
		   t.kind == .Rbrace &&
		   paren_depth == 0 &&
		   bracket_depth == 0 &&
		   brace_depth == 0 {
			return
		}
	}
}

// Attribute groups flatten into one list.
@(private = "file")
parse_attributes :: proc(p: ^Parser) -> []Attribute {
	if !at(p, .At) {
		return nil
	}

	list := make([dynamic]Attribute, 0, 0, p.allocator)
	for at(p, .At) {
		advance(p)
		if name := current(p); name.kind == .Ident {
			// `@test`, or `@name(value)`, whose value has no one spelling here.
			found_error(p, name, "L0249", "expected `(` to open the attribute group")
			advance(p)
			if at(p, .Lparen) {
				advance_by(p, max(matching_offset(p, 0), 0) + 1)
				parse_note(p, NO_SPAN, "an attribute is written in parentheses: `@(name)`, or `@(name=value)`")
			} else {
				parse_note(p, NO_SPAN, "an attribute is written in parentheses: `@(%s)`", text_of(p, name))
				parse_fix(p, "Write the attribute in parentheses", Text_Edit{start_of(span_of(p, name)), "("}, Text_Edit{end_of(span_of(p, name)), ")"})
			}
			append(&list, Attribute{path = one(p, name_of(p, name)), span = span_of(p, name)})
			continue
		}
		expect(p, .Lparen, "L0249", "`(` to open the attribute group")
		if at(p, .Rparen) {
			parse_error(
				p,
				span_of(p, current(p)),
				"L0249",
				"attribute group is empty",
				"expected an attribute",
			)
		}
		for !at(p, .Rparen) && !at(p, .EOF) {
			start := current(p)
			attribute: Attribute

			path := make([dynamic]Name, 0, 0, p.allocator)
			for {
				name, ok := expect(p, .Ident, "L0249", "an attribute name")
				if !ok {
					break
				}
				append(&path, name_of(p, name))
				if !allow(p, .Period) {
					break
				}
			}
			attribute.path = path[:]
			if at(p, .Colon) && len(path) > 0 {
				parse_error(p, span_of(p, current(p)), "L0249", "written `=`", "an attribute's value follows `=`: `@(name=value)`")
				parse_fix(p, "Write `=`", Text_Edit{Span{p.file, p.last.hi, current(p).hi}, "="})
				p.tokens[p.index].kind = .Assign
			}
			if allow(p, .Assign) {
				// grammar.md "Attributes": a bare reserved word is a value, as in
				// `@(escape=static)`; no expression is a keyword alone.
				next := peek_token(p, 1).kind
				if reserved_keyword(current(p).kind) && (next == .Comma || next == .Rparen) {
					attribute.value = ident_expr(p, take_as(p, .Ident))
				} else {
					attribute.value = parse_expr(p)
				}
			}
			attribute.span = span_to_here(p, start)
			named := len(attribute.path) > 0
			if named {
				append(&list, attribute)
			}

			bad := !named || expr_has_error(attribute.value)
			if !next_element(p, bad, "`,` or `)` after the attribute", &bad) {
				break
			}
		}
		expect(p, .Rparen, "L0249", "`)` to close the attribute group")
	}
	return list[:]
}

@(private = "file")
parse_package_clause :: proc(p: ^Parser, f: ^File) {
	f.package_lo = current(p).lo
	f.attributes = parse_attributes(p)

	if _, ok := expect(p, .Package, "L0202", "a `package` clause"); !ok {
		parse_note(p, NO_SPAN, "a file begins by naming its package, `package main;` for a program")
		return
	}
	name, name_ok := expect(p, .Ident, "L0203", "a package name")
	if name_ok {
		f.package_name = text_of(p, name)
		f.package_span = span_of(p, name)
	}
	expect(p, .Semicolon, "L0204", "`;` after the package clause")
}

@(private = "file")
parse_top_level_item :: proc(p: ^Parser) -> (Item, bool) {
	p.suppress = false
	if allow(p, .Semicolon) {
		return nil, false // empty item
	}

	start := current(p)
	attributes := parse_attributes(p)

	t := current(p)
	#partial switch t.kind {
	case .Import:
		return parse_import(p, attributes, start), true
	case .Foreign:
		return parse_foreign(p, attributes, start), true
	case .Impl:
		return parse_impl(p, attributes, start), true
	case .When:
		return parse_top_level_when(p, attributes, start), true
	case .Error:
		advance(p)
		sync_to_item(p)
		return error_item(p, span_of(p, t)), true
	case .Package:
		errorf(p.c, span_of(p, t), "L0205", "a file has exactly one `package` clause, at the top")
		sync_to_item(p)
		return error_item(p, span_of(p, t)), true
	}

	// `static_assert` is the only expression admitted at file scope.
	if is_contextual(p, "static_assert") && peek_token(p, 1).kind == .Lparen {
		return parse_top_level_static_assert(p, attributes, start), true
	}

	if !starts_declaration(p) {
		// A `}` too many leaves the rest of a body here, where the first statement
		// is error enough. Another language's declaration is a mistake of its own.
		if !p.stray_item || token_spelling(p, t) != "" {
			found_error(p, t, "L0206", "expected a declaration")
			note_other_spelling(p, t)
			if token_spelling(p, t) == "" && begins_statement(p) {
				parse_note(p, NO_SPAN, "a statement stands in the body of a procedure, which a `}` too many may have ended")
			}
		}
		p.stray_item = true
		sync_to_item(p)
		return error_item(p, span_of(p, t)), true
	}
	d := parse_declaration(p, attributes, start)
	// A variable may be the body's too; a constant is what a file is made of.
	p.stray_item &&= d.kind != .Const
	return d, true
}

// Whether a statement that declares nothing begins here: a call, an assignment, or a
// keyword of one.
@(private = "file")
begins_statement :: proc(p: ^Parser) -> bool {
	#partial switch current(p).kind {
	case .Return, .If, .For, .Foreach, .Switch, .Defer, .Errdefer, .Break, .Continue:
		return true
	case .Ident:
		next := peek_token(p, 1).kind
		return next == .Lparen || next == .Period || next == .Assign || next == .Lbracket || compound_operator(next) != .EOF
	}
	return false
}

@(private = "file")
parse_top_level_static_assert :: proc(p: ^Parser, attributes: []Attribute, start: Token) -> Item {
	item := ast_new(p, Item_Static_Assert)
	item.attributes = attributes
	item.call = parse_expr(p)
	// Reject expressions merely beginning with `static_assert(...)`.
	call, is_call := item.call.(^Expr_Call)
	exact_call := false
	if is_call {
		if ident, is_ident := call.callee.(^Expr_Ident); is_ident {
			exact_call = ident.name == "static_assert"
		}
	}
	if !exact_call && !expr_has_error(item.call) {
		parse_error(
			p,
			expr_span(item.call),
			"L0250",
			"invalid file-scope assertion",
			"a file-scope assertion is exactly `static_assert(...);`",
		)
	}
	expect(p, .Semicolon, "L0250", "`;` after the assertion")
	item.span = span_to_here(p, start)
	return item
}

@(private = "file")
parse_import :: proc(p: ^Parser, attributes: []Attribute, start: Token) -> Item {
	advance(p) // `import`

	item := ast_new(p, Item_Import)
	append(&p.imports, item)
	item.attributes = attributes
	if at(p, .Ident) {
		item.alias = name_of(p, advance(p))
	}
	if path, has_path := expect(p, .String, "L0250", "the import path, as a string literal"); has_path {
		item.path = text_of(p, path)
	} else {
		item.has_error = true
		parse_note(p, NO_SPAN, "a package is imported by its path, as in `import \"core:fmt\";`")
		skip_unread_line(p)
		item.span = span_to_here(p, start)
		return item
	}
	if name := peek_token(p, 1); is_contextual(p, "as") && name.kind == .Ident && item.alias.text == "" {
		path := p.last
		found_error(p, current(p), "L0250", "expected `;` after the import")
		written := strings.concatenate({text_of(p, name), " "}, context.temp_allocator)
		parse_note(p, NO_SPAN, "a name for the package comes before its path: `import %s%s;`", written, text_of(p, path))
		parse_fix(p, "Write the name before the path", Text_Edit{start_of(span_of(p, path)), written}, Text_Edit{Span{p.file, path.hi, name.hi}, ""})
		advance(p)
		item.alias = name_of(p, advance(p))
	}
	expect(p, .Semicolon, "L0250", "`;` after the import")

	item.span = span_to_here(p, start)
	return item
}

// The token after `foreign` distinguishes imports from blocks.
@(private = "file")
parse_foreign :: proc(p: ^Parser, attributes: []Attribute, start: Token) -> Item {
	advance(p) // `foreign`

	if allow(p, .Import) {
		item := ast_new(p, Item_Foreign_Import)
		item.attributes = attributes
		if name, has_name := expect(p, .Ident, "L0250", "a name for the foreign library"); has_name {
			item.name = name_of(p, name)
		}
		if path, has_path := expect(p, .String, "L0250", "the library path, as a string literal"); has_path {
			decoded, decoded_ok := decode_string_literal(text_of(p, path), false, p.c.semantic_allocator)
			item.path = strings.clone(decoded, p.allocator)
			item.path_written = decoded_ok
		}
		expect(p, .Semicolon, "L0250", "`;` after the foreign import")

		item.span = span_to_here(p, start)
		return item
	}

	item := ast_new(p, Item_Foreign_Block)
	item.attributes = attributes
	if name, has_name := expect(p, .Ident, "L0251", "the foreign library's name"); has_name {
		item.library = name_of(p, name)
	}
	_, opened := expect(p, .Lbrace, "L0251", "`{` to open the foreign block")
	items := parse_member_list(p, .Foreign)
	close_body(p, opened, "L0251", "`}` to close the foreign block")
	// Anything but a declaration is an already reported `Item_Error`.
	members := make([dynamic]^Decl, 0, len(items), p.allocator)
	for member in items {
		if d, is_decl := member.(^Decl); is_decl {
			append(&members, d)
		}
	}
	item.members = members[:]

	item.span = span_to_here(p, start)
	return item
}

// `impl Shape for Circle {`, which Rust writes. The block is kept as `Circle`'s.
@(private = "file")
parse_impl_for :: proc(p: ^Parser, item: ^Item_Impl) {
	keyword, named := current(p), expr_span(item.type)
	found_error(p, keyword, "L0252", "an `impl` block names one type")
	advance(p)
	first := current(p)
	item.type = parse_signature_type(p)
	parse_note(p, NO_SPAN, "a type satisfies an interface by having the members it asks for: write `impl %s {{ ... }}`", source_excerpt(p.c, item.type))
	parse_fix(p, fmt.tprintf("Write `impl %s`", source_excerpt(p.c, item.type)), Text_Edit{Span{p.file, named.lo, first.lo}, ""})
}

// The checker derives inherent versus extension from the subject package.
@(private = "file")
parse_impl :: proc(p: ^Parser, attributes: []Attribute, start: Token) -> ^Item_Impl {
	advance(p) // `impl`

	item := ast_new(p, Item_Impl)
	item.attributes = attributes
	// grammar.md "Source files": the `{` after the subject opens the block.
	item.type = parse_signature_type(p)
	// What the subject said is enough: the items after it are not this block's.
	if !at(p, .Lbrace) && expr_has_error(item.type) {
		item.span = span_to_here(p, start)
		return item
	}
	if at(p, .For) {
		parse_impl_for(p, item)
	}
	_, opened := expect(p, .Lbrace, "L0252", "`{` to open the block")
	if !opened && allow(p, .Semicolon) {
		item.span = span_to_here(p, start)
		return item
	}
	item.members = parse_member_list(p, .Impl)
	close_body(p, opened, "L0252", "`}` to close the block")

	item.span = span_to_here(p, start)
	return item
}

@(private = "file")
Member_Context :: enum {
	Foreign,
	Impl,
}

// Foreign and impl members share declaration parsing; impls also allow delegates.
@(private = "file")
parse_member_list :: proc(p: ^Parser, kind: Member_Context) -> []Item {
	members := make([dynamic]Item, 0, 0, p.allocator)
	for !at(p, .Rbrace) && !at(p, .EOF) {
		before := p.index
		if allow(p, .Semicolon) {
			continue // empty member
		}

		start := current(p)
		attributes := parse_attributes(p)

		// grammar.md "Source files": an impl member is reached through its type, so its
		// name is a `Member_Name`, and no keyword begins a member before `:`.
		if kind == .Impl && reserved_keyword(current(p).kind) && peek_token(p, 1).kind == .Colon {
			p.tokens[p.index].kind = .Ident
		}

		switch {
		// `delegate` remains an identifier unless followed by `(`.
		case kind == .Impl && is_contextual(p, "delegate") && peek_token(p, 1).kind == .Lparen:
			append(&members, parse_delegate(p, attributes, start))
		case starts_declaration(p):
			append(&members, parse_declaration(p, attributes, start))
		case:
			t := current(p)
			found_error(p, t, "L0206", "expected a declaration")
			note_other_spelling(p, t)
			sync_to_statement(p, true)
			append(&members, error_item(p, span_of(p, t)))
		}

		if p.index == before {
			advance(p)
		}
	}
	return members[:]
}

@(private = "file")
parse_delegate :: proc(p: ^Parser, attributes: []Attribute, start: Token) -> Item {
	advance(p) // `delegate`

	item := ast_new(p, Item_Delegate)
	item.attributes = attributes
	_, opened := expect(p, .Lparen, "L0243", "`(` before the delegated operators")
	symbols := make([dynamic]string, 0, 0, p.allocator)
	for !at(p, .Rparen) && !at(p, .EOF) {
		symbol, _ := parse_operator_symbol(p)
		append(&symbols, symbol)
		if !allow(p, .Comma) {
			break
		}
	}
	if opened && len(symbols) == 0 && at(p, .Rparen) {
		parse_error(p, span_of(p, current(p)), "L0243", "found `)`", "`delegate` names at least one operator")
	}
	expect(p, .Rparen, "L0243", "`)` after the delegated operators")
	expect(p, .Semicolon, "L0243", "`;` after the delegation")

	item.symbols = symbols[:]
	item.span = span_to_here(p, start)
	return item
}

@(private = "file")
parse_top_level_when :: proc(p: ^Parser, attributes: []Attribute, start: Token) -> Item {
	defer p.depth -= 1
	if too_deep(p) {
		depth_exceeded(p)
		t := current(p)
		sync_to_item(p)
		return error_item(p, span_of(p, t))
	}

	advance(p) // `when`

	item := ast_new(p, Item_When)
	item.attributes = attributes
	opened := open_header(p, "`(` to open the `when` header")
	item.cond = parse_expr(p)
	close_header(p, opened, "`)` to close the `when` header")

	then_start := current(p)
	item.then = parse_top_level_block(p, parse_attributes(p), then_start)

	if allow(p, .Else) {
		else_start := current(p)
		else_attributes := parse_attributes(p)
		if at(p, .When) {
			item.otherwise = parse_top_level_when(p, else_attributes, else_start)
		} else {
			item.otherwise = parse_top_level_block(p, else_attributes, else_start)
		}
	}

	item.span = span_to_here(p, start)
	return item
}

@(private = "file")
parse_top_level_block :: proc(
	p: ^Parser,
	attributes: []Attribute,
	start: Token,
) -> ^Item_Block {
	block := ast_new(p, Item_Block)
	block.attributes = attributes
	_, opened := expect(p, .Lbrace, "L0252", "`{` to open the block")
	block.items = parse_items(p, stop_at_rbrace = true)
	close_body(p, opened, "L0252", "`}` to close the block")

	block.span = span_to_here(p, start)
	return block
}

// An identifier list followed by `:` begins a declaration.
@(private = "file")
starts_declaration :: proc(p: ^Parser) -> bool {
	return scans_list_colon(p, 0, false) || declares_type_first(p)
}

// Whether what stands here is `int count = 1;`, the order of another language.
// Without a value one of the two must be a predeclared type.
@(private = "file")
declares_type_first :: proc(p: ^Parser) -> bool {
	if !names_type_first(p) || other_spelling(text_of(p, current(p))) != "" {
		return false
	}
	#partial switch peek_token(p, 2).kind {
	case .Assign:
		return true
	case .Colon:
		return peek_token(p, 3).kind == .Assign
	case .Lbracket:
		return is_predeclared_type_name(text_of(p, current(p))) && matching_offset(p, 2) > 0
	case .Semicolon:
		return is_predeclared_type_name(text_of(p, current(p))) || is_predeclared_type_name(text_of(p, peek_token(p, 1)))
	}
	return false
}

// Whether two names stand here on one line with nothing between them.
@(private = "file")
names_type_first :: proc(p: ^Parser) -> bool {
	return at(p, .Ident) && peek_token(p, 1).kind == .Ident && !line_ends_between(p, current(p), peek_token(p, 1))
}

@(private = "file")
line_ends_between :: proc(p: ^Parser, a, b: Token) -> bool {
	// A repeated token, as the recovery tests make, stands where the first does.
	return a.hi < b.lo && strings.index_byte(p.c.sources[p.file].text[a.hi:b.lo], '\n') >= 0
}

// Reports `int count` and reads it as the `count: int` it means.
@(private = "file")
take_type_first :: proc(p: ^Parser) -> (name: Name, type: Expr) {
	first, second := advance(p), advance(p)
	// `count int` leaves out only the `:`.
	if is_predeclared_type_name(text_of(p, second)) && !is_predeclared_type_name(text_of(p, first)) {
		first, second = second, first
	}
	span := Span{file = p.file, lo = min(first.lo, second.lo), hi = max(first.hi, second.hi)}
	// `int row[10]`, whose length belongs to the type too.
	length := ""
	if close := at(p, .Lbracket) ? matching_offset(p, 0) : -1; close > 0 {
		length = p.c.sources[p.file].text[current(p).lo:peek_token(p, close).hi]
		advance_by(p, close + 1)
		span.hi = p.last.hi
	}
	parse_error(p, span, "L0207", "no `:` here", "a name comes before its type: `%s: %s%s`", text_of(p, second), length, text_of(p, first))
	return name_of(p, second), ident_expr(p, first)
}

// A record type's labels are member names, so a reserved word may be one.
@(private = "file")
scans_label_list_colon :: proc(p: ^Parser, offset: int) -> bool {
	return scans_list_colon(p, offset, true)
}

@(private = "file")
scans_list_colon :: proc(p: ^Parser, offset: int, labels: bool) -> bool {
	offset := offset
	for {
		if labels ? !member_name_at(p, offset) : peek_token(p, offset).kind != .Ident {
			return false
		}
		offset += 1
		#partial switch peek_token(p, offset).kind {
		case .Comma:
			offset += 1
		case .Colon:
			return true
		case:
			return false
		}
	}
}

// grammar.md "Statements": `:=` and `=` destructure one flat list, so names and
// comma-holding groups followed by `:` or `=` are a nested pattern written where
// none is allowed. `(x) = 1` holds no comma and stays an assignment.
@(private = "file")
scans_nested_pattern :: proc(p: ^Parser) -> (group: Token, found: bool) {
	offset := 0
	for {
		#partial switch peek_token(p, offset).kind {
		case .Ident:
			offset += 1
		case .Lparen:
			if !found {
				group, found = peek_token(p, offset), true
			}
			depth, comma := 0, false
			for {
				#partial switch peek_token(p, offset).kind {
				case .Lparen:
					depth += 1
				case .Rparen:
					depth -= 1
				case .Comma:
					comma = true
				case .Ident:
				case:
					return {}, false
				}
				offset += 1
				if depth == 0 {
					break
				}
			}
			if !comma {
				return {}, false
			}
		case:
			return {}, false
		}
		#partial switch peek_token(p, offset).kind {
		case .Comma:
			offset += 1
		case .Colon, .Assign:
			return group, found
		case:
			return {}, false
		}
	}
}

// grammar.md "Primary expressions": a labelled first field, or a comma at the
// group's own depth, distinguishes a record type from `(expression)`. The one
// such comma an expression holds separates a definition's `where` conditions,
// and the definition's `{` ends that list ("Resolved ambiguities").
@(private = "file")
starts_anon_record_type :: proc(p: ^Parser) -> bool {
	if !at(p, .Lparen) {
		return false
	}
	if scans_label_list_colon(p, 1) {
		return true
	}
	depth := 0
	in_where := false
	for offset := 0; ; offset += 1 {
		#partial switch peek_token(p, offset).kind {
		case .Ident, .Where:
			// The clause's `where` follows the signature or generics it
			// constrains; a name `where` cannot follow those.
			#partial switch peek_token(p, offset - 1).kind {
			case .Ident, .Rparen, .Rbracket, .Type, .Not:
				if depth == 1 && contextual_at(p, offset, .Where, "where") {
					in_where = true
				}
			}
		case .Lbrace:
			if depth == 1 {
				in_where = false
			}
			depth += 1
		case .Lparen, .Lbracket:
			depth += 1
		case .Rparen, .Rbracket, .Rbrace:
			depth -= 1
			if depth == 0 {
				return false
			}
		case .Comma:
			if depth == 1 && !in_where {
				return true
			}
		case .EOF:
			return false
		}
	}
}

// Entered through `starts_declaration`. A malformed type or value recovers here, within
// the header when `in_header`, and marks the declaration, which still names what it
// declares.
@(private = "file")
parse_declaration :: proc(p: ^Parser, attributes: []Attribute, start: Token, in_header := false) -> ^Decl {
	d := ast_new(p, Decl)
	d.attributes = attributes
	if declares_type_first(p) {
		name, type := take_type_first(p)
		d.names, d.declared_type = one(p, name), type
		allow(p, .Colon)
		if allow(p, .Assign) {
			return finish_variable(p, d, start, in_header)
		}
		d.kind = .Var
		return end_declaration(p, d, start, in_header)
	}
	d.names, _ = parse_name_list(p, "L0207", "a name", false)
	advance(p) // `:`

	if !at(p, .Colon) && !at(p, .Assign) {
		parse_storage_modifiers(p, d)
		if !at(p, .Assign) {
			outer := p.declared_type
			p.declared_type = true
			d.declared_type = parse_type(p)
			p.declared_type = outer
			if expr_has_error(d.declared_type) {
				d.kind = .Var
				d.has_error = true
				if in_header {
					sync_to_boundary(p, .Header, false)
				} else {
					sync_to_item(p)
				}
				d.span = span_to_here(p, start)
				return d
			}
			// grammar.md "Resolved ambiguities": no name can follow a declared type.
			if contextual_at(p, 0, .Via, "via") {
				take_as(p, .Via)
				d.via = parse_unary(p) // grammar.md: exactly one unary expression
			}
		}
	}

	switch {
	case allow(p, .Colon):
		return finish_constant(p, d, start, in_header)
	case allow(p, .Assign):
		return finish_variable(p, d, start, in_header)
	}

	d.kind = .Var
	return end_declaration(p, d, start, in_header)
}

@(private = "file")
end_declaration :: proc(p: ^Parser, d: ^Decl, start: Token, in_header: bool) -> ^Decl {
	_, terminated := expect(p, .Semicolon, "L0209", "`;` after the declaration")
	d.span = span_to_here(p, start)
	if !terminated {
		d.has_error = true
		if !in_header {
			if len(d.values) > 0 && !line_ends_between(p, p.last, current(p)) && !at(p, .Rbrace) {
				p.unread = d
			}
			skip_unread_line(p)
		}
	}
	return d
}

// What follows a statement on its own line, where a `;` was missing, is a part of it
// that did not parse, and no statement of its own unless a keyword begins it.
@(private = "file")
skip_unread_line :: proc(p: ^Parser) {
	depth := 0
	for !at(p, .EOF) && (depth > 0 || !line_ends_between(p, p.last, current(p))) {
		#partial switch current(p).kind {
		case .Lparen, .Lbracket, .Lbrace:
			depth += 1
		case .Rparen, .Rbracket:
			depth = max(depth - 1, 0)
		case .Rbrace:
			if depth == 0 {
				return
			}
			depth -= 1
		case .Semicolon:
			if depth == 0 {
				advance(p)
				return
			}
		case .If, .For, .Foreach, .Switch, .When, .Return, .Break, .Continue, .Defer, .Errdefer, .Case, .Default, .Else:
			if depth == 0 {
				return
			}
		}
		advance(p)
	}
}

// grammar.md "Declarations": `Storage_Modifier`.
@(private = "file")
parse_storage_modifiers :: proc(p: ^Parser, d: ^Decl) {
	for at(p, .Static) || at(p, .Thread_Local) {
		duration := at(p, .Static) ? Duration.Static : .Thread_Local
		word := advance(p)
		if d.duration != .None {
			parse_error(
				p,
				span_of(p, word),
				"L0232",
				"already given",
				"repeated storage modifier",
			)
		} else {
			d.duration = duration
		}
	}
}

@(private = "file")
finish_constant :: proc(p: ^Parser, d: ^Decl, start: Token, in_header: bool) -> ^Decl {
	d.kind = .Const

	if len(d.names) > 1 {
		parse_error(
			p,
			d.names[1].span,
			"L0233",
			"only the first name is bound",
			"a constant declares exactly one name",
		)
	}
	if d.duration != .None || d.via != nil {
		parse_error(
			p,
			span_of(p, start),
			"L0234",
			"not allowed on a constant",
			"storage modifiers and `via` belong to variables",
		)
	}

	// design.md "`@(intrinsic)`": `Name :: ---;` describes a type the compiler
	// supplies, so it has no value; nothing else may leave a constant without one.
	if at(p, .Uninit) {
		marker := advance(p)
		if !has_attribute(d.attributes, "intrinsic") {
			parse_error(
				p,
				span_of(p, marker),
				"L0262",
				"no value",
				"a constant needs a value; `Name :: ---;` describes a type the compiler supplies, with `@(intrinsic)`",
			)
			d.has_error = true
		}
		d.values = one(p, Expr{})
		return end_declaration(p, d, start, in_header)
	}

	parenthesized := at(p, .Lparen)
	value := parse_constant_value(p)
	if record, is_record := value.(^Type_Record); is_record {
		adopt_record_attributes(p, d, record)
	}
	d.values = one(p, value)
	// design.md "Program entry and exit": a failure `main` returns is printed.
	if literal, is_proc := value.(^Expr_Proc); is_proc && !in_header && len(d.names) == 1 &&
	   d.names[0].text == "main" && literal.signature.result != nil {
		append_implied(p, .Decimal, d.names[0].span.lo)
	}

	// Do not compound a malformed value with a missing-`;` diagnostic.
	if expr_has_error(value) {
		if !at_construct_start(p) {
			sync_to_boundary(p, in_header ? .Header : .Item, true)
		}
		d.has_error = true
		d.span = span_to_here(p, start)
		return d
	}

	// A brace-bodied value ends at its own `}`; everything else needs `;`, one in
	// parentheses too.
	if !parenthesized && ends_with_brace(value) {
		d.span = span_to_here(p, start)
		return d
	}
	return end_declaration(p, d, start, in_header)
}

@(private = "file")
finish_variable :: proc(p: ^Parser, d: ^Decl, start: Token, in_header: bool) -> ^Decl {
	d.kind = .Var

	values := make([dynamic]Expr, 0, 0, p.allocator)
	invalid := false
	for {
		if at(p, .Uninit) {
			marker := advance(p)
			if d.declared_type == nil {
				parse_error(
					p,
					span_of(p, marker),
					"L0235",
					"no declared type",
					"`---` needs a written type, as in `x: T = ---;`",
				)
				invalid = true
			}
			append(&values, nil)
		} else {
			value := parse_expr(p)
			invalid = expr_has_error(value) || invalid
			append(&values, value)
		}
		if !allow(p, .Comma) {
			break
		}
	}
	d.values = values[:]
	if invalid {
		if in_header { sync_to_boundary(p, .Header, false) } else { sync_to_statement(p) }
		d.has_error = true
		d.span = span_to_here(p, start)
		return d
	}
	return end_declaration(p, d, start, in_header)
}

// design.md "Attributes": a record's attributes are its declaration's. Those
// of an earlier spelling, which only `-migrate` gets past `L0750`, join the list
// after the declaration's own, so the rewrite can be proved by comparing trees.
@(private = "file")
adopt_record_attributes :: proc(p: ^Parser, d: ^Decl, record: ^Type_Record) {
	if len(record.attributes) > 0 {
		merged := make([]Attribute, len(d.attributes) + len(record.attributes), p.allocator)
		copy(merged, d.attributes)
		copy(merged[len(d.attributes):], record.attributes)
		d.attributes = merged
	}
	record.attributes = d.attributes
	record.move_only = has_attribute(d.attributes, "move_only")
	for &spelling in p.earlier_spellings {
		if spelling.record == record {
			spelling.declaration = d
		}
	}
}

// design.md "Attributes": `attributes` as the declaration would write them.
@(private = "file")
reject_earlier_spelling :: proc(p: ^Parser, span: Span, attributes, keyword: string) {
	if p.accept_earlier_spellings || p.suppress {
		return
	}
	parse_error(
		p, span, "L0750", "write this on the declaration",
		"a record's attributes are written on its declaration: `%s Name :: %s {{ ... }}`",
		attributes, keyword,
	)
	parse_note(p, NO_SPAN, "`lokec -migrate` rewrites this")
}

// `move_only struct`, the earlier spelling of `@(move_only)`, puts it in the
// list where that would be.
@(private = "file")
parse_move_only_record :: proc(p: ^Parser) -> ^Type_Record {
	keyword := advance(p)
	record := parse_record(p)
	attributes := make([]Attribute, len(record.attributes) + 1, p.allocator)
	attributes[0] = Attribute{path = one(p, name_of(p, keyword)), span = span_of(p, keyword)}
	copy(attributes[1:], record.attributes)
	record.attributes = attributes
	record.move_only = true
	earlier_spelling_of(p, record).keyword = span_of(p, keyword)
	record.span.lo = keyword.lo
	reject_earlier_spelling(p, span_of(p, keyword), "@(move_only)", "struct")
	return record
}

// The entry for `record`, added at its first earlier spelling. Keyed on the
// source offset of its `struct` or `union`: a probe the parser rolled back wrote
// the same record again, and the last parse of it is the one that counts.
@(private = "file")
earlier_spelling_of :: proc(p: ^Parser, record: ^Type_Record) -> ^Earlier_Spelling {
	for &spelling in p.earlier_spellings {
		if spelling.offset == record.span.lo {
			spelling.record = record
			return &spelling
		}
	}
	append(&p.earlier_spellings, Earlier_Spelling{offset = record.span.lo, record = record})
	return &p.earlier_spellings[len(p.earlier_spellings) - 1]
}

@(private = "file")
parse_constant_value :: proc(p: ^Parser) -> Expr {
	#partial switch current(p).kind {
	case .Struct, .Union, .Enum, .Interface, .Proc, .Move_Only:
		return parse_type_or_literal(p) // the braced forms all live in the type grammar
	}
	switch {
	case starts_operator(p):
		return parse_operator(p)
	case starts_hook(p):
		return parse_hook(p)
	}
	// Allow `My_Int :: int` to use a type as its value.
	p.type_value = .Whole
	defer p.type_value = .None
	return parse_expr(p)
}

// Brace-bodied declarations omit `;`; composite literals do not.
@(private = "file")
ends_with_brace :: proc(e: Expr) -> bool {
	#partial switch v in e {
	case ^Type_Record, ^Type_Enum, ^Type_Interface, ^Expr_Proc_Group:
		return true
	case ^Expr_Proc:
		return v.body != nil
	case ^Expr_Composite:
		// A capture literal ends with its body, as the procedure it lowers does.
		return v.capture != nil && v.capture.procedure.body != nil
	case ^Expr_Operator:
		return ends_with_brace(v.value)
	}
	return false
}

// The body of a control-flow statement, which braces hold even where it is one
// statement; that statement is kept as the body.
@(private = "file")
parse_body :: proc(p: ^Parser) -> ^Block {
	if at(p, .Lbrace) || at(p, .At) || at(p, .Semicolon) || at(p, .Rbrace) || at(p, .EOF) || p.suppress {
		return parse_block(p)
	}
	start := current(p)
	found_error(p, start, "L0213", "expected `{{` to open a block")
	parse_note(p, NO_SPAN, "a body is written in braces even where it is one statement: `{{ ... }}`")
	reported := report_mark(p)
	worded := is_contextual(p, "do") || is_contextual(p, "then")
	if worded {
		advance(p)
	}
	first := current(p)
	b := ast_new(p, Block)
	if s, got := parse_statement(p); got {
		b.stmts = one(p, s)
		fix_marked(p, reported, "Put the body in braces", Text_Edit{Span{p.file, start.lo, first.lo}, "{ "}, Text_Edit{end_of(stmt_span(s)), " }"})
	}
	b.span = span_to_here(p, start)
	return b
}

// Nil when no `{` opened it, which has been reported.
@(private = "file")
parse_block :: proc(p: ^Parser) -> ^Block {
	start := current(p)
	attributes := parse_attributes(p)
	if _, ok := expect(p, .Lbrace, "L0213", "`{` to open a block"); !ok {
		return nil
	}

	// Composite literals are allowed inside a nested block of a `where` clause.
	outer := p.no_composite
	p.no_composite = false
	defer p.no_composite = outer

	stmts := parse_statement_list(p, false)
	expect(p, .Rbrace, "L0214", "`}` to close the block")

	b := ast_new(p, Block)
	b.span = span_to_here(p, start)
	b.attributes = attributes
	b.stmts = stmts
	return b
}

// Up to the enclosing `}`, and in a switch body up to the next arm.
@(private = "file")
parse_statement_list :: proc(p: ^Parser, in_switch: bool) -> []Stmt {
	stmts := make([dynamic]Stmt, 0, 0, p.allocator)
	for !at(p, .EOF) && !at(p, .Rbrace) && !(in_switch && (at(p, .Case) || at(p, .Default))) {
		before := p.index
		if s, got := parse_statement(p); got {
			append(&stmts, s)
		}
		if p.index == before {
			advance(p)
		}
	}
	return stmts[:]
}

// Reports the depth limit and skips the statement, so the blocks it opens
// leave no surplus `}` to close the outer ones.
@(private = "file")
statement_too_deep :: proc(p: ^Parser) -> Stmt {
	depth_exceeded(p)
	t := current(p)
	sync_to_statement(p, true)
	return error_stmt(p, span_of(p, t))
}

@(private = "file")
parse_statement :: proc(p: ^Parser) -> (Stmt, bool) {
	p.suppress = false
	defer p.depth -= 1
	if too_deep(p) {
		return statement_too_deep(p), true
	}

	start := current(p)
	attributes := parse_attributes(p)

	t := current(p)

	#partial switch t.kind {
	case .Semicolon:
		if len(attributes) > 0 {
			found_error(p, t, "L0206", "expected a statement after the attributes")
		}
		advance(p)
		return nil, false // empty statement
	case .Lbrace:
		// A leading `{` is a block, not a context-inferred composite literal.
		return with_attributes(parse_block(p), attributes), true
	case .If:
		return with_attributes(parse_if(p), attributes), true
	case .For:
		return with_attributes(parse_for(p), attributes), true
	case .Foreach:
		return with_attributes(parse_foreach(p), attributes), true
	case .Switch:
		return with_attributes(parse_switch(p), attributes), true
	case .When:
		return with_attributes(parse_when(p), attributes), true
	case .Impl:
		return parse_impl(p, attributes, start), true
	case .Defer, .Errdefer:
		return with_attributes(parse_defer(p), attributes), true
	case .Return:
		return with_attributes(parse_return(p), attributes), true
	case .Break, .Continue:
		return with_attributes(parse_branch(p), attributes), true
	case .Error:
		advance(p)
		sync_to_statement(p)
		return error_stmt(p, span_of(p, t)), true
	}

	if starts_parallel(p) {
		return with_attributes(parse_parallel(p), attributes), true
	}
	if contextual_at(p, 0, .Spawn, "spawn") && peek_token(p, 1).kind == .Ident {
		return with_attributes(parse_spawn(p), attributes), true
	}

	if group, nested := scans_nested_pattern(p); nested {
		errorf(
			p.c, span_of(p, group), "L0207",
			"a declaration or assignment destructures one flat list; bind the inner record, then destructure it in a second step",
		)
		sync_to_statement(p)
		return error_stmt(p, span_of(p, t)), true
	}

	if at(p, .Ident) && peek_token(p, 1).kind == .Colon {
		#partial switch peek_token(p, 2).kind {
		case .For, .Foreach, .Switch, .If:
			found_error(p, t, "L0206", "a statement has no label")
			parse_note(p, NO_SPAN, "`break` and `continue` act on the innermost loop; more loops are left by `return` from a procedure that holds them, or by their conditions")
			advance(p)
			advance(p)
			return parse_statement(p)
		}
	}

	if starts_declaration(p) {
		d := parse_declaration(p, attributes, start)
		if p.unread != d {
			return d, true
		}
		recovered := error_stmt(p, d.span)
		recovered.(^Stmt_Error).partial = d
		return recovered, true
	}

	if starts_foreign_statement(p) {
		found_error(p, t, "L0206", "expected a statement")
		note_other_spelling(p, t)
		if reads_as_declaration(p) {
			return parse_declaration(p, attributes, current(p)), true
		}
		sync_to_statement(p, true)
		if text_of(p, t) == "do" && at(p, .Ident) && text_of(p, current(p)) == "while" {
			sync_to_statement(p)
		}
		for at(p, .Else) {
			sync_to_statement(p, true)
		}
		return error_stmt(p, span_to_here(p, t)), true
	}

	simple := parse_simple_statement(p)
	if stmt_has_error(simple) || at(p, .Error) {
		sync_to_statement(p)
		// Through where recovery stopped: a placeholder for a missing operand
		// sits on the token that ended the statement.
		span := stmt_span(simple)
		span.hi = max(span.hi, p.last.hi, at(p, .Rbrace) ? current(p).hi : 0)
		recovered := error_stmt(p, span)
		recovered.(^Stmt_Error).partial = simple
		return recovered, true
	}
	_, terminated := expect(p, .Semicolon, "L0216", "`;` after the statement")
	stmt_base(simple).span = span_to_here(p, start)
	if !terminated {
		// What reads as a statement here is only how its line began.
		unread := !line_ends_between(p, p.last, current(p)) && !at(p, .Rbrace)
		skip_unread_line(p)
		if unread {
			recovered := error_stmt(p, stmt_span(simple))
			recovered.(^Stmt_Error).partial = simple
			return recovered, true
		}
	}
	return with_attributes(simple, attributes), true
}

@(private = "file")
with_attributes :: proc(s: Stmt, attributes: []Attribute) -> Stmt {
	base := stmt_base(s)
	if base == nil || len(attributes) == 0 {
		return s
	}
	base.attributes = attributes
	base.span.lo = attributes[0].span.lo
	return s
}

// Headers reuse simple statements before their trailing separator.
@(private = "file")
parse_simple_statement :: proc(p: ^Parser) -> Stmt {
	start := current(p)
	lhs := parse_expression_list(p)

	if at(p, .Assign) || compound_operator(current(p).kind) != .EOF {
		op := advance(p)
		// Compound assignment takes one expression on each side.
		compound := op.kind != .Assign
		rhs := compound ? one(p, parse_expr(p)) : parse_expression_list(p)

		s := new_stmt(p, Stmt_Assign, start)
		s.op = op.kind
		s.op_span = span_of(p, op)
		s.lhs = lhs
		s.rhs = rhs
		s.has_error = exprs_have_error(lhs) || exprs_have_error(rhs)
		if compound && len(lhs) > 1 && !s.has_error {
			parse_error(
				p, s.op_span, "L0246", "a compound assignment",
				"`%s` takes one destination; only `=` assigns to a list",
				text_of(p, op),
			)
			s.has_error = true
		}
		return s
	}

	s := new_stmt(p, Stmt_Expr, start)
	s.exprs = lhs
	s.has_error = exprs_have_error(lhs)
	return s
}

@(private = "file")
parse_expression_list :: proc(p: ^Parser) -> []Expr {
	exprs := make([dynamic]Expr, 0, 0, p.allocator)
	for {
		append(&exprs, parse_expr(p))
		if !allow(p, .Comma) {
			break
		}
	}
	return exprs[:]
}

@(private = "file")
exprs_have_error :: proc(list: []Expr) -> bool {
	for e in list {
		if expr_has_error(e) {
			return true
		}
	}
	return false
}

// A control-flow subject is one expression, never an assignment or list.
@(private = "file")
expr_of_simple :: proc(p: ^Parser, s: Stmt) -> Expr {
	if simple, ok := s.(^Stmt_Expr); ok && len(simple.exprs) == 1 {
		return simple.exprs[0]
	}
	parse_error(
		p,
		stmt_span(s),
		"L0246",
		"not an expression",
		"a control-flow header takes one expression",
	)
	if assign, is_assign := s.(^Stmt_Assign); is_assign && assign.op == .Assign {
		parse_note(p, assign.op_span, "`=` assigns; two values are compared with `==`")
		if len(assign.lhs) == 1 && len(assign.rhs) == 1 {
			parse_fix(p, "Compare with `==`", Text_Edit{assign.op_span, "=="})
		}
	}
	return error_expr(p, stmt_span(s))
}

// What opens a header: grammar.md `Init_Statement`, a `Variable_Decl` or a simple
// statement. `is_init` says it supplied its `;`; without one, a simple statement
// is the whole header.
@(private = "file")
parse_header_statement :: proc(p: ^Parser) -> (s: Stmt, is_init: bool) {
	start := current(p)
	attributes := parse_attributes(p)
	if starts_declaration(p) {
		return parse_init_declaration(p, attributes, start), true
	}
	if len(attributes) > 0 {
		parse_error(
			p, span_to_here(p, start), "L0245", "attributes",
			"in a control-flow header, only a declaration takes attributes",
		)
	}
	s = parse_simple_statement(p)
	return s, allow(p, .Semicolon)
}

// grammar.md `Init_Statement` declares variables only. A constant there, a
// brace-bodied one especially, runs into the condition with no `;` between.
@(private = "file")
parse_init_declaration :: proc(p: ^Parser, attributes: []Attribute, start: Token) -> Stmt {
	d := parse_declaration(p, attributes, start, in_header = true)
	if d.kind == .Const && !d.has_error {
		parse_error(
			p, d.span, "L0245", "a constant",
			"an initial statement declares a variable; declare the constant before the statement",
		)
		d.has_error = true
	}
	return d
}

// An initial statement that failed and recovered to the header's `)` or the body
// has reported the header's trouble: nothing more of it is there to parse.
@(private = "file")
header_abandoned :: proc(p: ^Parser, init: Stmt) -> bool {
	return stmt_has_error(init) && (at(p, .Rparen) || at(p, .Lbrace))
}

// `Init_Statement? Expression`, the header of an `if` or a `switch`.
@(private = "file")
parse_init_and_expr :: proc(p: ^Parser) -> (init: Stmt, subject: Expr) {
	first, is_init := parse_header_statement(p)
	if !is_init {
		return nil, expr_of_simple(p, first)
	}
	if header_abandoned(p, first) {
		return first, error_expr(p, span_of(p, current(p)))
	}
	return first, parse_expr(p)
}

// Where a header that lacks its `(` starts, and how many diagnostics there were once
// that was reported.
@(private = "file")
Unopened_Header :: struct { lo: u32, reported: int }

// Without `(`, prevent the body brace from becoming a composite literal.
@(private = "file")
open_header :: proc(p: ^Parser, message: string) -> bool {
	open := current(p)
	if _, ok := expect(p, .Lparen, "L0245", message); ok {
		return true
	}
	p.no_composite = true
	p.unopened = Unopened_Header{open.lo, report_mark(p)}
	return false
}

// Never consume an enclosing `}` when this body never opened.
@(private = "file")
close_body :: proc(p: ^Parser, opened: bool, code: string, message: string) -> bool {
	if !opened {
		return false
	}
	_, ok := expect(p, .Rbrace, code, message)
	return ok
}

// A header that never opened has no closing parenthesis to consume.
@(private = "file")
close_header :: proc(p: ^Parser, opened: bool, message: string) {
	p.no_composite = false
	if !opened {
		if at(p, .Lbrace) {
			at := Span{p.file, p.unopened.lo, p.unopened.lo}
			fix_marked(p, p.unopened.reported, "Put the header in parentheses", Text_Edit{at, "("}, Text_Edit{end_of(span_of(p, p.last)), ")"})
		}
		return
	}
	if _, closed := expect(p, .Rparen, "L0245", message); closed {
		return
	}
	// The `)` may stand after what did not parse, and the body after that.
	depth := 0
	for offset := 0; ; offset += 1 {
		#partial switch peek_token(p, offset).kind {
		case .Lparen, .Lbracket:
			depth += 1
		case .Rbracket:
			depth -= 1
		case .Rparen:
			if depth == 0 {
				advance_by(p, offset + 1)
				return
			}
			depth -= 1
		case .Semicolon, .Lbrace, .Rbrace, .EOF:
			return
		}
	}
}

// `else`, then the same statement again as `chain`, or a block. `If_Statement`
// and `When_Statement` carry their own attributes.
@(private = "file")
parse_else :: proc(p: ^Parser, keyword: Token_Kind, chain: proc(p: ^Parser) -> Stmt) -> Stmt {
	if !allow(p, .Else) {
		return nil
	}
	attributes := parse_attributes(p)
	if at(p, keyword) {
		return with_attributes(chain(p), attributes)
	}
	if block := parse_body(p); block != nil {
		return with_attributes(block, attributes)
	}
	return nil
}

@(private = "file")
parse_if :: proc(p: ^Parser) -> Stmt {
	defer p.depth -= 1
	if too_deep(p) {
		return statement_too_deep(p)
	}

	start := advance(p) // `if`
	opened := open_header(p, "`(` to open the `if` header")

	init: Stmt
	cond: Expr
	pattern: Expr
	if at(p, .Case) {
		pattern, cond = parse_case_header(p)
	} else {
		init, cond = parse_init_and_expr(p)
	}
	close_header(p, opened, "`)` to close the `if` header")

	then := parse_body(p)
	otherwise := parse_else(p, .If, parse_if)

	if pattern != nil {
		return case_switch(p, start, pattern, cond, then, otherwise != nil ? one(p, otherwise) : nil)
	}

	s := new_stmt(p, Stmt_If, start)
	s.init = init
	s.cond = cond
	s.then = then
	s.otherwise = otherwise
	return s
}

// grammar.md "Statements": `case Pattern = subject` in an `if` or `for`
// header is one switch case.
@(private = "file")
parse_case_header :: proc(p: ^Parser) -> (pattern: Expr, subject: Expr) {
	advance(p) // `case`
	// design.md "Per-variant switch cases": an expanded case covers every
	// variant, so it means nothing as the one case of a header.
	expanded := at(p, .Dollar)
	p.type_value = .Case if expanded else .None
	pattern = parse_expr(p)
	p.type_value = .None
	if expanded && !expr_has_error(pattern) {
		errorf(p.c, expr_span(pattern), "L0245", "an expanded case covers every variant, so it is written in a `switch`, not a `case` header")
		pattern = error_expr(p, expr_span(pattern))
	}
	expect(p, .Assign, "L0245", "`=` and the value the pattern matches")
	subject = parse_expr(p)
	return
}

// design.md "Conditional patterns": the header is parsed as the switch it
// means, `switch (subject) { case pattern: matched  default: otherwise }`, so
// binding, ownership, and `break`/`continue` are the switch's own.
@(private = "file")
case_switch :: proc(p: ^Parser, start: Token, pattern, subject: Expr, matched: ^Block, otherwise: []Stmt) -> ^Stmt_Switch {
	s := new_stmt(p, Stmt_Switch, start)
	s.subject = subject
	cases := make([]Switch_Case, 2, p.allocator)
	cases[0] = Switch_Case{span = expr_span(pattern), values = one(p, pattern)}
	// A body that never opened has been reported, and holds nothing to walk.
	if matched != nil {
		cases[0].stmts = one(p, Stmt(matched))
	}
	cases[1] = Switch_Case{span = s.span, stmts = otherwise}
	s.cases = cases
	return s
}

@(private = "file")
parse_when :: proc(p: ^Parser) -> Stmt {
	defer p.depth -= 1
	if too_deep(p) {
		return statement_too_deep(p)
	}

	start := advance(p) // `when`
	opened := open_header(p, "`(` to open the `when` header")
	cond := parse_expr(p)
	close_header(p, opened, "`)` to close the `when` header")

	then := parse_body(p)
	otherwise := parse_else(p, .When, parse_when)

	s := new_stmt(p, Stmt_When, start)
	s.cond = cond
	s.then = then
	s.otherwise = otherwise
	return s
}

// The first `;` distinguishes a three-part loop from a condition-only loop.
@(private = "file")
parse_for :: proc(p: ^Parser) -> Stmt {
	start := advance(p) // `for`
	if starts_iteration(p) {
		return parse_iterating_for(p, start)
	}
	if at(p, .Lbrace) {
		found_error(p, current(p), "L0245", "expected `(` to open the `for` header")
		parse_note(p, NO_SPAN, "%s", other_spelling("loop"))
		parse_fix(p, "Write `for (;;)`", Text_Edit{Span{p.file, start.hi, current(p).lo}, " (;;) "})
		s := new_stmt(p, Stmt_For, start)
		s.body = parse_block(p)
		return s
	}
	opened := open_header(p, "`(` to open the `for` header")

	if at(p, .Case) {
		return parse_for_case(p, start, opened)
	}

	init: Stmt
	cond: Expr
	post: Stmt
	condition_only := false

	switch {
	case allow(p, .Semicolon):
	case at(p, .Rparen):
		t := current(p)
		found_error(p, t, "L0245", "a `for` header cannot be empty; `for (;;)` loops forever")
		condition_only = true
	case:
		name_in := at(p, .Ident) && peek_token(p, 1).kind == .In
		first, is_init := parse_header_statement(p)
		if is_init {
			init = first
			condition_only = header_abandoned(p, first)
		} else {
			condition_only = true
			cond = expr_of_simple(p, first)
			if test, is_binary := cond.(^Expr_Binary); name_in && is_binary && test.op == .In {
				if name, is_name := test.lhs.(^Expr_Ident); is_name {
					return parse_bare_in(p, start, opened, test, name)
				}
			}
		}
	}

	if !condition_only {
		if !at(p, .Semicolon) {
			cond = parse_expr(p)
		}
		expect(p, .Semicolon, "L0245", "`;` after the loop condition")
		if !at(p, .Rparen) {
			post = parse_simple_statement(p)
		}
	}
	close_header(p, opened, "`)` to close the `for` header")

	body := parse_body(p)

	s := new_stmt(p, Stmt_For, start)
	s.init = init
	s.cond = cond
	s.post = post
	s.body = body
	s.condition_only = condition_only
	return s
}

// `for (case P = e) body` loops `switch (e) { case P: body  default: break; }`.
@(private = "file")
parse_for_case :: proc(p: ^Parser, start: Token, opened: bool) -> Stmt {
	pattern, subject := parse_case_header(p)
	close_header(p, opened, "`)` to close the `for` header")
	body := parse_body(p)
	stop := new_stmt(p, Stmt_Branch, start)
	stop.kind = .Break
	stop.span = expr_span(pattern)
	step := case_switch(p, start, pattern, subject, body, one(p, Stmt(stop)))
	loop_body := new_stmt(p, Block, start)
	loop_body.stmts = one(p, Stmt(step))
	s := new_stmt(p, Stmt_For, start)
	s.body = loop_body
	return s
}

// Whether a `for` header names what it iterates as no membership test can: with several
// names, a type, or another language's word for `in`, or without its parentheses.
@(private = "file")
starts_iteration :: proc(p: ^Parser) -> bool {
	first := at(p, .Lparen) ? 1 : 0
	offset := first
	if peek_token(p, offset).kind == .Ident && peek_token(p, offset + 1).kind == .Ident && iteration_word(p, offset + 1) == 0 {
		offset += 1 // `int x`
	}
	for peek_token(p, offset).kind == .Ident && peek_token(p, offset + 1).kind == .Comma {
		offset += 2
	}
	if peek_token(p, offset).kind != .Ident {
		return false
	}
	#partial switch peek_token(p, offset + 1).kind {
	case .In:
		return offset > first || first == 0
	case .Colon:
		// `x: T = v; ...` declares, and holds a `;` before its `)`.
		if peek_token(p, offset + 2).kind != .Assign {
			close := first == 1 && peek_token(p, offset + 2).kind != .Rparen ? matching_offset(p, 0) : -1
			for at in offset + 2 ..< close {
				if kind := peek_token(p, at).kind; kind == .Semicolon || kind == .Assign { return false }
			}
			return close > 0
		}
	}
	return iteration_word(p, offset + 1) > 0
}

// How many tokens at `offset` stand where `in` does in a loop of another language:
// `x : xs`, `x of xs`, and `x := range xs`.
@(private = "file")
iteration_word :: proc(p: ^Parser, offset: int) -> int {
	t, next := peek_token(p, offset), peek_token(p, offset + 1)
	#partial switch t.kind {
	case .Colon:
		if next.kind != .Assign { return 1 }
		if ranged := peek_token(p, offset + 2); ranged.kind == .Ident && text_of(p, ranged) == "range" && peek_token(p, offset + 3).kind == .Ident { return 3 }
	case .Ident:
		if text_of(p, t) == "of" && next.kind != .In { return 1 }
	}
	return 0
}

// `names in iterable`, with the edits that make it so. What another language writes beside
// the names or for the `in` is an error of its own unless `reported` covers it.
@(private = "file")
parse_iteration :: proc(p: ^Parser, reported: bool) -> (bindings: []Foreach_Binding, iterable: Expr, edits: [dynamic]Text_Edit) {
	edits = make([dynamic]Text_Edit, context.temp_allocator)
	correct :: proc(p: ^Parser, edits: ^[dynamic]Text_Edit, reported: bool, edit: Text_Edit, t: Token, title, format: string) {
		if !reported {
			found_error(p, t, "L0247", format)
			parse_fix(p, title, edit)
		}
		append(edits, edit)
	}
	TYPED :: "a binding is written without a type: it has the element's"

	if follows := peek_token(p, 2).kind; names_type_first(p) && (follows == .In || follows == .Colon || follows == .Comma || iteration_word(p, 2) > 0) {
		word := current(p)
		correct(p, &edits, reported, Text_Edit{Span{p.file, word.lo, peek_token(p, 1).lo}, ""}, word, "Remove the type", TYPED)
		advance(p)
	}
	bindings = parse_binding_list(p)
	if at(p, .Colon) && peek_token(p, 1).kind == .Ident && peek_token(p, 2).kind == .In {
		type := peek_token(p, 1)
		correct(p, &edits, reported, Text_Edit{Span{p.file, p.last.hi, type.hi}, ""}, type, "Remove the type", TYPED)
		advance_by(p, 2)
	}
	t := current(p)
	if width := iteration_word(p, 0); width > 0 {
		correct(p, &edits, reported, Text_Edit{Span{p.file, p.last.hi, peek_token(p, width).lo}, " in "}, t, "Write `in`", "expected `in` and the iterable")
		advance_by(p, width)
	} else if is_contextual(p, "as") {
		found_error(p, t, "L0247", "expected `in` and the iterable")
		parse_note(p, NO_SPAN, "the binding comes first: `foreach (value in values)`")
		return bindings, error_expr(p, span_of(p, t)), edits
	} else if _, ok := expect(p, .In, "L0247", "`in` and the iterable"); !ok {
		return bindings, error_expr(p, span_of(p, t)), edits
	}
	return bindings, parse_expr(p), edits
}

// `for (key, value in xs)`, `for x in xs`, and `for (int x : xs)`, which other languages
// write for a `foreach`, and which is kept as one.
@(private = "file")
parse_iterating_for :: proc(p: ^Parser, start: Token) -> Stmt {
	parse_error(p, span_of(p, start), "L0245", "takes a condition", "a loop over a container or a range is a `foreach`: `foreach (value in values) {{ ... }}`")
	reported := report_mark(p)
	open := current(p)
	opened := allow(p, .Lparen)
	at_range_loop := !opened && peek_token(p, 1).kind == .Comma && peek_token(p, 3).kind == .Colon
	p.no_composite = !opened
	bindings, iterable, edits := parse_iteration(p, true)
	if at_range_loop && len(bindings) > 1 {
		reported = -1 // Go's index comes first, where a pair's value does here
	}
	close_header(p, opened, "`)` to close the `for` header")
	append(&edits, Text_Edit{span_of(p, start), "foreach"})
	if !opened {
		append(&edits, Text_Edit{start_of(span_of(p, open)), "("}, Text_Edit{end_of(span_of(p, p.last)), ")"})
	}
	fix_marked(p, reported, opened ? "Write `foreach`" : "Write `foreach (...)`", ..edits[:])
	return foreach_stmt(p, start, bindings, iterable)
}

@(private = "file")
foreach_stmt :: proc(p: ^Parser, start: Token, bindings: []Foreach_Binding, iterable: Expr) -> Stmt {
	body := parse_body(p)
	s := new_stmt(p, Stmt_Foreach, start)
	s.bindings = bindings
	s.iterable = iterable
	s.body = body
	return s
}

// `for (name in xs)` is Odin's iteration header; membership needs
// `for ((name in xs))` (design.md "for statement"). The loop is kept as the
// `foreach` it was meant as, so its body finds the name.
@(private = "file")
parse_bare_in :: proc(p: ^Parser, start: Token, opened: bool, test: ^Expr_Binary, name: ^Expr_Ident) -> Stmt {
	parse_error(
		p, test.op_span, "L0245", "membership test",
		"a `for` header cannot be a bare `%s in ...`", name.name,
	)
	parse_note(
		p, test.op_span,
		"iterate with `foreach (%s in ...)`; the membership loop is `for ((%s in ...))`",
		name.name, name.name,
	)
	parse_fix(p, "Write `foreach`", Text_Edit{span_of(p, start), "foreach"})
	close_header(p, opened, "`)` to close the `for` header")

	bindings := make([]Foreach_Binding, 1, p.allocator)
	bindings[0].name = Name{text = name.name, span = name.span, id = name.name_id}
	return foreach_stmt(p, start, bindings, test.rhs)
}

// A binding is a leaf or a parenthesized group; `$` and `&` apply to leaves.
@(private = "file")
parse_foreach_binding :: proc(p: ^Parser) -> Foreach_Binding {
	defer p.depth -= 1
	if too_deep(p) {
		t := current(p)
		depth_exceeded(p)
		sync_to_statement(p, true)
		return Foreach_Binding{name = Name{span = span_of(p, t)}}
	}

	binding: Foreach_Binding
	if at(p, .Lparen) {
		start := advance(p)
		binding.group = parse_binding_list(p)
		expect(p, .Rparen, "L0247", "`)` to close the binding group")
		// Store the group span in its otherwise empty name.
		binding.name = Name{span = span_to_here(p, start)}
		return binding
	}
	binding.is_static = allow(p, .Dollar)
	// grammar.md "Statements": a writable binding is `&mut name`, as a mutable
	// address is `&mut place`; a bare `&` would read as a read-only pointer.
	if at(p, .Amp) {
		amp := advance(p)
		binding.is_ref = true
		if !allow(p, .Mut) {
			errorf(p.c, span_of(p, amp), "L0247", "a writable binding is written `&mut name`")
		}
	}
	// What is said of a binding without a name is said where that would be.
	at := span_of(p, current(p))
	binding.name.span = Span{at.file, at.lo, at.lo}
	if name, ok := expect(p, .Ident, "L0247", "a binding name"); ok {
		binding.name = name_of(p, name)
	}
	return binding
}

@(private = "file")
parse_binding_list :: proc(p: ^Parser) -> []Foreach_Binding {
	bindings := make([dynamic]Foreach_Binding, 0, 0, p.allocator)
	for {
		append(&bindings, parse_foreach_binding(p))
		if !allow(p, .Comma) {
			break
		}
	}
	return bindings[:]
}

@(private = "file")
parse_foreach :: proc(p: ^Parser) -> Stmt {
	start := advance(p) // `foreach`
	opened := open_header(p, "`(` to open the `foreach` header")

	bindings, iterable, _ := parse_iteration(p, false)
	close_header(p, opened, "`)` to close the `foreach` header")
	return foreach_stmt(p, start, bindings, iterable)
}

@(private = "file")
parse_defer :: proc(p: ^Parser) -> Stmt {
	start := advance(p) // `defer` or `errdefer`
	inner_start := current(p)
	inner, got := parse_statement(p)
	if !got {
		parse_error(
			p, span_of(p, inner_start), "L0216", "empty statement",
			start.kind == .Errdefer ? "expected a statement after `errdefer`" : "expected a statement after `defer`",
		)
		inner = error_stmt(p, span_of(p, inner_start))
	}

	s := new_stmt(p, Stmt_Defer, start)
	s.on_failure = start.kind == .Errdefer
	s.stmt = inner
	return s
}

// grammar.md "Resolved ambiguities": at statement start `parallel` is a keyword
// only before `{`, or before a parenthesized header whose matching `)` is
// followed by `{`, so `parallel(pool);` stays a call.
@(private = "file")
starts_parallel :: proc(p: ^Parser) -> bool {
	if !contextual_at(p, 0, .Parallel, "parallel") {
		return false
	}
	#partial switch peek_token(p, 1).kind {
	case .Lbrace:
		return true
	case .Lparen:
		close := matching_offset(p, 1)
		return close > 0 && peek_token(p, close + 1).kind == .Lbrace
	}
	return false
}

// Whether what stands here is another language's statement, such as `while (x) { }`
// or `var x = 1;`: a word `other_spelling` knows, before a name or a body. A
// literal of a type so named goes on after its `}`.
@(private = "file")
starts_foreign_statement :: proc(p: ^Parser) -> bool {
	if declares_mut(p) {
		return true
	}
	if !at(p, .Ident) || other_spelling(text_of(p, current(p))) == "" {
		return false
	}
	next := 1
	#partial switch peek_token(p, next).kind {
	case .Ident, .Mut, .String, .Raw_String:
		return true
	case .Lparen:
		next = matching_offset(p, next) + 1
	}
	if next == 0 || peek_token(p, next).kind != .Lbrace {
		return false
	}
	#partial switch peek_token(p, matching_offset(p, next) + 1).kind {
	case .Period, .Lbracket:
		return false
	}
	return true
}

// Whether `var x = v;`, `let mut x: T = v;`, or `const X = v;` stands here, which is
// then retagged as the declaration it was meant as, so that the uses of the name find it.
@(private = "file")
reads_as_declaration :: proc(p: ^Parser) -> bool {
	constant := false
	switch text_of(p, current(p)) {
	case "var", "let", "auto", "mut":
	case "const": constant = true
	case: return false
	}
	name := peek_token(p, 1).kind == .Mut ? 2 : 1
	if peek_token(p, name).kind != .Ident {
		return false
	}
	#partial switch follows := peek_token(p, name + 1); follows.kind {
	case .Colon:
	case .Assign:
		// The name moves up one token, to leave its own for the `:`.
		tokens := p.tokens[p.index + name - 1:]
		tokens[0] = tokens[1]
		tokens[1] = Token{kind = .Colon, lo = tokens[0].hi, hi = tokens[0].hi}
		if constant { tokens[2].kind = .Colon }
		name -= 1
	case:
		return false
	}
	p.index += name
	return true
}

// The offset of the token closing the bracket at `offset`, or -1 when the
// brackets between do not balance.
@(private = "file")
matching_offset :: proc(p: ^Parser, offset: int) -> int {
	open := peek_token(p, offset).kind
	depth := 0
	for at := offset; ; at += 1 {
		kind := peek_token(p, at).kind
		#partial switch kind {
		case .Lparen, .Lbracket, .Lbrace:
			depth += 1
		case .Rparen, .Rbracket, .Rbrace:
			depth -= 1
			if depth == 0 {
				closes := open == .Lparen && kind == .Rparen || open == .Lbracket && kind == .Rbracket ||
					open == .Lbrace && kind == .Rbrace
				return closes ? at : -1
			}
		case .EOF:
			return -1
		}
	}
}

@(private = "file")
parse_parallel :: proc(p: ^Parser) -> Stmt {
	start := take_as(p, .Parallel)
	// `parallel{...}.run();` at statement start is this statement; one followed by
	// a selector or adjacent call is reported as that literal.
	body_at := at(p, .Lbrace) ? 0 : matching_offset(p, 0) + 1
	if close := matching_offset(p, body_at); close > 0 {
		end, follows := peek_token(p, close), peek_token(p, close + 1)
		if follows.kind == .Period || follows.kind == .Lparen && follows.lo == end.hi {
			parse_error(
				p, span_of(p, start), "L0261", "a `parallel` block",
				"a `parallel` block ends with its `}`; parenthesize a composite literal of a type named `parallel` that starts a statement, as in `%s`",
				"(parallel{...}).run();",
			)
			sync_to_statement(p)
			return error_stmt(p, span_to_here(p, start))
		}
	}

	append_implied(p, .Thread, start.lo)
	executor: Expr
	if allow(p, .Lparen) {
		executor = parse_expr(p)
		expect(p, .Rparen, "L0245", "`)` to close the `parallel` header")
	}
	body := parse_block(p)

	s := new_stmt(p, Stmt_Parallel, start)
	s.keyword = span_of(p, start)
	s.executor = executor
	s.body = body
	return s
}

// `spawn` (Identifier "=")? Task_Call ";" (grammar.md "Control flow"),
// where the call is the whole expression.
@(private = "file")
parse_spawn :: proc(p: ^Parser) -> Stmt {
	start := take_as(p, .Spawn)
	result: ^Expr_Ident
	if peek_token(p, 1).kind == .Assign {
		result = ident_expr(p, advance(p))
		advance(p) // `=`
	}
	call := parse_expr(p)
	ok := !expr_has_error(call)
	// design.md "Spawn statements": a field, an index, or a destructuring
	// is no result destination.
	if ok && at(p, .Assign) {
		parse_error(
			p, expr_span(call), "L0261", "not a local variable",
			"a task's result goes to a local variable: `spawn name = call;`",
		)
		ok = false
	}
	if _, is_call := call.(^Expr_Call); ok && !is_call {
		if postfix, is_postfix := call.(^Expr_Postfix); is_postfix && postfix.op == .Or_Return {
			parse_error(
				p, postfix.op_span, "L0261", "found `or_return`",
				"a task's failure is a value: assign the outcome with `spawn outcome = call;` and propagate it after the block joins",
			)
		} else {
			parse_error(p, expr_span(call), "L0261", "not a call", "`spawn` starts one call: `spawn work(arguments);`")
		}
		ok = false
	}
	if ok {
		expect(p, .Semicolon, "L0216", "`;` after the statement")
	} else {
		sync_to_statement(p)
	}

	s := new_stmt(p, Stmt_Spawn, start)
	s.keyword = span_of(p, start)
	s.result = result
	s.call = call
	return s
}

@(private = "file")
parse_return_value :: proc(p: ^Parser) -> ^Return_Value {
	start := current(p)
	value := new(Return_Value, p.allocator)
	value.is_inout = allow(p, .Inout)
	value.expr = parse_expr(p)
	value.span = span_to_here(p, start)
	return value
}

@(private = "file")
parse_return :: proc(p: ^Parser) -> Stmt {
	start := advance(p) // `return`

	bad := false
	value: ^Return_Value
	// Treat `}` as a missing `;`, not as a missing return expression too.
	if !at(p, .Semicolon) && !at(p, .Rbrace) {
		value = parse_return_value(p)
		bad = expr_has_error(value.expr)
		if at(p, .Comma) {
			parse_error(
				p, span_of(p, current(p)), "L0215", "found `,`",
				"a `return` carries at most one value; write a record literal to return several",
			)
			bad = true
			for allow(p, .Comma) {
				parse_expr(p)
			}
		}
	}
	// Do not compound a malformed value with a missing-`;` diagnostic.
	if bad {
		sync_to_statement(p)
	} else {
		if _, ended := expect(p, .Semicolon, "L0215", "`;` after `return`"); !ended {
			skip_unread_line(p)
		}
	}

	s := new_stmt(p, Stmt_Return, start)
	s.value = value
	return s
}

// `break`, `continue`, or `return value` after `or_else`: the statement the
// failure runs, without the `;` that ends the enclosing statement. A value
// runs to the end of the expression, as any `or_else` fallback does.
@(private = "file")
parse_or_else_exit :: proc(p: ^Parser) -> Stmt {
	keyword := advance(p)
	if keyword.kind != .Return {
		s := new_stmt(p, Stmt_Branch, keyword)
		s.kind = keyword.kind
		return s
	}
	value: ^Return_Value
	#partial switch current(p).kind {
	case .Semicolon, .Rbrace, .Rparen, .Rbracket, .Comma, .EOF:
	case:
		value = parse_return_value(p)
	}
	s := new_stmt(p, Stmt_Return, keyword)
	s.value = value
	s.has_error = value != nil && expr_has_error(value.expr)
	return s
}

@(private = "file")
parse_branch :: proc(p: ^Parser) -> Stmt {
	keyword := advance(p) // `break` or `continue`
	if name := current(p); name.kind == .Ident && !line_ends_between(p, keyword, name) {
		parse_error(p, span_of(p, name), "L0215", "a label", "`%s` takes no label: it acts on the innermost loop", text_of(p, keyword))
		advance(p)
	}
	if _, ended := expect(p, .Semicolon, "L0215", "`;` after the branch"); !ended {
		skip_unread_line(p)
	}

	s := new_stmt(p, Stmt_Branch, keyword)
	s.kind = keyword.kind
	return s
}

@(private = "file")
parse_switch :: proc(p: ^Parser) -> Stmt {
	start := advance(p) // `switch`
	opened := open_header(p, "`(` to open the `switch` header")

	init, subject := parse_init_and_expr(p)
	close_header(p, opened, "`)` to close the `switch` header")

	_, body_opened := expect(p, .Lbrace, "L0248", "`{` to open the switch body")
	cases := make([dynamic]Switch_Case, 0, 0, p.allocator)
	bad := !body_opened
	for {
		if at(p, .Case) || at(p, .Default) {
			entry, bad_label := parse_switch_case(p)
			append(&cases, entry)
			bad ||= bad_label
			continue
		}
		if !body_opened || at(p, .Rbrace) || at(p, .EOF) {
			break
		}
		expect(p, .Case, "L0248", "`case` or `default` to begin an arm")
		parse_note(p, NO_SPAN, "%s", ARM)
		skip_to(p, .Case, .Default, .Rbrace)
		bad = true
	}
	close_body(p, body_opened, "L0248", "`}` to close the switch body")

	s := new_stmt(p, Stmt_Switch, start)
	s.has_error = bad
	s.init = init
	s.subject = subject
	s.cases = cases[:]
	return s
}

@(private = "file")
ARM :: "an arm is written `case value: statements`, and runs to the next one"

// Whether an arm's label ends in what another language writes for the `:`.
@(private = "file")
at_foreign_arm :: proc(p: ^Parser) -> bool {
	t := current(p)
	return t.kind == .Arrow || t.kind == .Lbrace || t.kind == .Semicolon || at_fat_arrow(p, t)
}

// A case runs until the next `case`, `default`, or the switch body's `}`.
// `default:` is the same arm as `case:` (grammar.md "Switch").
@(private = "file")
parse_switch_case :: proc(p: ^Parser) -> (entry: Switch_Case, bad_label: bool) {
	start := advance(p) // `case` or `default`

	values := make([dynamic]Expr, 0, 0, p.allocator)
	if start.kind == .Default && !at(p, .Colon) && !at_foreign_arm(p) {
		errorf(p.c, span_of(p, current(p)), "L0248", "`default` takes no values; an arm with values is written `case`")
		bad_label = true
	} else if start.kind == .Case && !at(p, .Colon) {
		for {
			// `case $variant:` is an expanded case with no payload binding, and
			// its `:` ends the case rather than annotating the `$` name
			// (design.md "Per-variant switch cases").
			if at(p, .Dollar) && peek_token(p, 1).kind == .Ident && peek_token(p, 2).kind == .Colon {
				lo := advance(p).lo
				name := name_of(p, advance(p))
				poly := new_expr(p, Type_Poly, lo)
				poly.name = name
				append(&values, poly)
				break
			}
			// `$v(name)` is an expanded case with a binding, which begins as a
			// type does.
			p.type_value = .Case if at(p, .Dollar) else .None
			append(&values, parse_expr(p))
			p.type_value = .None
			bad_label ||= expr_has_error(values[len(values) - 1])
			if !allow(p, .Comma) {
				break
			}
		}
	}
	entry.values = values[:]
	// A label that failed to parse has reported itself; the rest of it up to
	// the `:` is not statements, so skip it rather than report it again.
	if bad_label && !at(p, .Colon) {
		skip_to(p, .Colon, .Semicolon, .Case, .Default, .Rbrace)
		allow(p, .Colon)
	} else if at_foreign_arm(p) {
		// `case 1 => ...`, `case 1 -> ...`, `case 1 { ... }`, and `case 1;`.
		t, last := current(p), p.last
		found_error(p, t, "L0248", "expected `:` after the case")
		parse_note(p, NO_SPAN, "%s", ARM)
		if t.kind == .Assign { advance(p) }
		if t.kind != .Lbrace { advance(p) }
		parse_fix(p, "Write `:`", Text_Edit{Span{p.file, last.hi, max(p.last.hi, last.hi)}, ":"})
	} else if !allow(p, .Colon) {
		missing_separator(p, ":", "L0248", "`:` after the case")
	}

	entry.stmts = parse_statement_list(p, true)
	entry.span = span_to_here(p, start)
	return
}

// -------------------------------------------------------------- expressions --

// `or_else` and conditionals are right-associative.
@(private = "file")
parse_expr :: proc(p: ^Parser) -> Expr {
	defer p.depth -= 1
	if too_deep(p) {
		return depth_exceeded(p)
	}
	outer_signature_only := p.signature_only
	p.signature_only = false
	defer p.signature_only = outer_signature_only

	lo := current(p).lo
	lhs := parse_binary(p, 2)

	#partial switch current(p).kind {
	case .Or_Else:
		advance(p)
		// design.md "or_else expression": the failure may leave instead.
		exit: Stmt
		fallback: Expr
		#partial switch current(p).kind {
		case .Break, .Continue, .Return:
			exit = parse_or_else_exit(p)
		case .Lbrace:
			fallback = or_else_block(p)
			if fallback == nil {
				fallback = parse_expr(p)
			}
		case:
			fallback = parse_expr(p)
		}
		e := new_expr(p, Expr_Or_Else, lo)
		e.value = lhs
		e.exit = exit
		e.fallback = fallback
		e.has_error = expr_has_error(lhs) || stmt_has_error(exit) || expr_has_error(fallback)
		return e
	case .If:
		if at_cutting_statement(p) {
			return lhs
		}
		advance(p)
		cond := parse_binary(p, 2)
		_, has_else := expect(p, .Else, "L0221", "`else` to complete the conditional expression")
		otherwise: Expr
		if has_else {
			otherwise = parse_expr(p)
		}
		e := new_expr(p, Expr_Cond, lo)
		e.then = lhs
		e.cond = cond
		e.otherwise = otherwise
		e.has_error =
			!has_else ||
			expr_has_error(lhs) ||
			expr_has_error(cond) ||
			expr_has_error(otherwise)
		return e
	case .Question:
		if second := peek_token(p, 1); second.kind == .Question && second.lo == current(p).hi {
			parse_error(p, Span{p.file, current(p).lo, second.hi}, "L0221", "found `??`", "a value in place of an absent one is written `value or_else other`")
			parse_fix(p, "Write `or_else`", Text_Edit{Span{p.file, current(p).lo, second.hi}, "or_else"})
			advance_by(p, 2)
			if begins_failure_operand(p) {
				parse_expr(p)
			}
			return error_expr(p, Span{p.file, lo, p.last.hi})
		}
		#partial switch peek_token(p, 1).kind {
		case .Semicolon, .Comma, .Rparen, .Rbracket, .Rbrace, .Period:
			found_error(p, current(p), "L0221", "a failure is passed on by `or_return`, as in `f() or_return`")
			advance(p)
			return error_expr(p, span_of(p, p.last))
		}
		// Parsed whole, so the rest of it is not reported too.
		found_error(p, current(p), "L0221", "a conditional expression is written `value if condition else other`")
		advance(p)
		parse_expr(p)
		if allow(p, .Colon) {
			parse_expr(p)
		}
		return error_expr(p, span_of(p, p.last))
	case .Error:
		// `a ≤ b`: what the lexer refused joins the two, and no part of it is a value.
		if !line_ends_between(p, p.last, current(p)) {
			advance(p)
			if begins_failure_operand(p) {
				parse_expr(p)
			}
			return error_expr(p, Span{p.file, lo, p.last.hi})
		}
	}
	return lhs
}

// `x or_else { report(); return; }`, a block other languages take there. It is skipped
// whole, and nil when the braces hold no statement and so are a literal.
@(private = "file")
or_else_block :: proc(p: ^Parser) -> Expr {
	close := matching_offset(p, 0)
	depth := 0
	for offset in 1 ..< close {
		#partial switch peek_token(p, offset).kind {
		case .Lparen, .Lbracket, .Lbrace: depth += 1
		case .Rparen, .Rbracket, .Rbrace: depth -= 1
		case .Semicolon:
			if depth > 0 {
				continue
			}
			open := span_of(p, current(p))
			parse_error(p, open, "L0220", "opens a block", "`or_else` takes a value, or the one statement that leaves")
			parse_note(p, NO_SPAN, "leave by `or_else return value`, or `break`, `continue`, and `panic(...)`; to do more first, use a `switch` on the cases")
			p.index += close
			if peek_token(p, 1).kind == .Semicolon {
				advance(p)
			} else {
				// The statement ends here, where a block needs no `;`.
				p.tokens[p.index].kind = .Semicolon
			}
			return error_expr(p, open)
		}
	}
	return nil
}

// Ranges are non-associative and bind tighter than comparison, so
// `c in 'a'..='z'` tests a range (design.md "Operator precedence").
@(private = "file")
parse_range :: proc(p: ^Parser) -> Expr {
	lo := current(p).lo
	lhs := parse_binary(p, 6)
	if at(p, .Range) {
		t := current(p)
		parse_error(
			p, span_of(p, t), "L0223", "says neither",
			"a range leaves out its end, `lo..<hi`, or includes it, `lo..=hi`",
		)
		p.tokens[p.index].kind = .Range_Excl // read on, so that the rest is no error too
	}
	if !is_range_op(current(p).kind) {
		return lhs
	}

	op := advance(p)
	rhs := parse_binary(p, 6)
	e := new_expr(p, Expr_Range, lo)
	e.op = op.kind
	e.op_span = span_of(p, op)
	e.lo = lhs
	e.hi = rhs
	e.has_error = expr_has_error(lhs) || expr_has_error(rhs)

	if is_range_op(current(p).kind) {
		extra := current(p)
		parse_error(
			p,
			span_of(p, extra),
			"L0223",
			"a range has two endpoints",
			"`%s` cannot chain; parenthesise to nest a range",
			text_of(p, extra),
		)
		for is_range_op(current(p).kind) {
			advance(p)
			parse_binary(p, 6) // consume the operand so recovery lands past it
		}
		e.has_error = true
		e.span.hi = p.last.hi
	}
	return e
}

@(private = "file")
is_range_op :: proc(kind: Token_Kind) -> bool {
	return kind == .Range_Incl || kind == .Range_Excl
}

// Binary levels 2, 3, 6 and 7 are left-associative and level 4 does not
// chain (design.md "Operator precedence"); level 5, ranges, is parsed by
// `parse_range`, and zero is not an operator.
@(private = "file")
binary_level :: proc(kind: Token_Kind) -> int {
	#partial switch kind {
	case .Or_Or:
		return 2
	case .And_And:
		return 3
	case .Eq_Eq, .Not_Eq, .Lt, .Gt, .Lt_Eq, .Gt_Eq, .In:
		return 4
	case .Plus, .Minus, .Plus_Wrap, .Minus_Wrap, .Pipe, .Tilde:
		return 6
	case .Star, .Star_Wrap, .Slash, .Percent, .Amp, .Amp_Tilde, .Shl, .Shr:
		return 7
	}
	return 0
}

// Count the left-associated AST spine against the recursion budget.
@(private = "file")
parse_binary :: proc(p: ^Parser, min_level: int) -> Expr {
	lo := current(p).lo
	// An operand of a level at or below the comparisons may be a range. Its
	// height counts: a parenthesized operand is a subtree of its own.
	lhs, spine := measure_height(p, parse_range if min_level <= 5 else parse_unary)
	deepen(p, spine)
	defer p.depth -= spine
	chain_reported := false

	for {
		// `key not in m` is read as the membership test it asks for the negation of.
		negated := current(p)
		if negated.kind != .Ident || text_of(p, negated) != "not" || peek_token(p, 1).kind != .In {
			negated = {}
		}
		level := binary_level(negated == {} ? current(p).kind : .In)
		if level < min_level {
			return lhs
		}
		if p.suppress {
			return lhs
		}
		if p.depth > p.max_depth {
			return depth_exceeded(p)
		}
		spine += 1
		deepen(p, 1)

		if negated != {} { advance(p) }
		op := advance(p)
		// level+1 on the right is what makes these left-associative.
		rhs := parse_binary(p, level + 1)
		e := new_expr(p, Expr_Binary, lo)
		e.op = op.kind
		e.op_span = span_of(p, op)
		e.lhs = lhs
		e.rhs = rhs
		e.has_error = expr_has_error(lhs) || expr_has_error(rhs)
		if negated != {} {
			key, values := "key", "values"
			compared, is_binary := lhs.(^Expr_Binary)
			whole := !e.has_error && !(is_binary && binary_level(compared.op) == 4)
			if whole {
				key, values = source_excerpt(p.c, lhs), source_excerpt(p.c, rhs)
			}
			parse_error(
				p, span_of(p, negated), "L0256", "`not` is no operator",
				"a negated membership test is written `!(%s in %s)`", key, values,
			)
			if whole {
				test := span_to_here(p, Token{lo = lo})
				parse_fix(p, "Write `!( in )`", Text_Edit{start_of(test), "!("}, Text_Edit{Span{p.file, negated.lo, op.lo}, ""}, Text_Edit{end_of(test), ")"})
			}
		}
		lhs = e

		// `a == b == c` reads as a chain and is not one. Recovery groups it
		// left, so the error comes once per chain.
		if level == 4 && binary_level(current(p).kind) == 4 {
			e.has_error = true
			if !chain_reported {
				chain_reported = true
				next := current(p)
				parse_error(
					p, span_of(p, next), "L0256", "comparisons do not chain",
					"`%s` cannot follow a comparison", text_of(p, next),
				)
				parse_note(
					p, span_of(p, next),
					"write `(a %s b) %s c` to compare the result, or `a %s b && b %s c` for a chain",
					text_of(p, op), text_of(p, next), text_of(p, op), text_of(p, next),
				)
			}
		}
	}
}

@(private = "file")
parse_unary :: proc(p: ^Parser) -> Expr {
	t := current(p)
	#partial switch t.kind {
	case .Plus, .Minus, .Not, .Tilde, .Amp:
		defer p.depth -= 1
		if too_deep(p) {
			return depth_exceeded(p)
		}
		advance(p)
		p.type_value = .None
		mutable := t.kind == .Amp && allow(p, .Mut)
		keyword := p.last
		operand := parse_unary(p)
		// A slice is a value, so `&mut` of one written last had no other reading
		// than the earlier spelling of `a[mut lo:hi]`.
		if s, is_slice := operand.(^Expr_Slice); is_slice && mutable && !s.mutable && p.last.kind == .Rbracket {
			earlier_mutable_slice(p, s, t, keyword)
			return s
		}
		e := new_expr(p, Expr_Unary, t.lo)
		e.op = t.kind
		e.op_span = span_of(p, t)
		e.mutable = mutable
		e.operand = operand
		e.has_error = expr_has_error(operand)
		return e
	}
	return parse_postfix(p)
}

@(private = "file")
parse_postfix :: proc(p: ^Parser) -> Expr {
	lo := current(p).lo
	// The tree drops the parentheses, and grammar.md `Composite_Type` has none.
	parenthesized := at(p, .Lparen)
	started_as_type := starts_type(current(p).kind)
	type_value := p.type_value
	p.type_value = .None
	e, height := measure_height(p, parse_primary)
	direct_type_is_expression := is_proc_literal(e)

	// Count the postfix AST spine against the recursion budget, from the
	// height of the primary it is built on.
	spine := height
	deepen(p, spine)
	defer p.depth -= spine

	chain: for {
		if p.suppress {
			return e
		}
		if p.depth > p.max_depth {
			depth_exceeded(p)
			// Marked, so the statement recovers past the chain it stopped in.
			if base := expr_base(e); base != nil {
				base.has_error = true
			}
			return e
		}
		t := current(p)
		#partial switch t.kind {
		case .Period, .Lparen, .Lbracket, .Caret, .Or_Return:
		case .Lbrace:
			// Calls are composite types only when their callee names a type.
			if p.no_composite || parenthesized || !is_composite_type(e) {
				break chain
			}
		case:
			break chain
		}
		// A level counts once a postfix follows, as `parse_binary` counts one
		// once an operator does, so a chain's height is the nodes it builds.
		spine += 1
		deepen(p, 1)

		#partial switch t.kind {
		case .Period:
			advance(p)
			// design.md "Inspecting a union": no value has a runtime type to
			// extract, so `.(T)` names nothing.
			what := "a name after `.`"
			if at(p, .Lparen) {
				what = "a name after `.`; a union's variant is read with `.as(.name)` or a `switch`, and an interface's behavior through a slot"
			}
			if number, is_literal := e.(^Expr_Literal); is_literal && number.kind == .Int && strings.index_any(number.text, "xob") < 0 && !member_name_at(p, 0) && p.last.lo == number.span.hi {
				parse_error(p, Span{p.file, lo, p.last.hi}, "L0225", "no digit after the point", "a number has a digit on each side of its point: `%s.0`", number.text)
				parse_fix(p, fmt.tprintf("Write `%s.0`", number.text), Text_Edit{end_of(span_of(p, p.last)), "0"})
				e = error_expr(p, Span{p.file, lo, p.last.hi})
				continue
			}
			name, ok := expect_member_name(p, "L0225", what)
			s := new_expr(p, Expr_Selector, lo)
			s.operand = e
			if ok {
				s.name = name_of(p, name)
				// standard-library.md "Sorting slices": possibly a container's or a
				// slice's sort, which is `core:slice`'s.
				if s.name.text == "sort" || s.name.text == "reverse_sort" {
					append_implied(p, .Slice, name.lo)
				}
			}
			s.has_error = !ok || expr_has_error(e)
			e = s

		case .Lparen:
			args, args_ok := parse_argument_list(p)
			c := new_expr(p, Expr_Call, lo)
			c.callee = e
			c.args = args
			c.has_error = !args_ok || expr_has_error(e)
			// design.md "Built-in procedures": the values after the message are
			// printed, and `core:strconv/decimal` spells a float among them.
			if callee, named := e.(^Expr_Ident); named &&
			   (callee.name == "panic" && len(args) > 1 || callee.name == "assert" && len(args) > 2) {
				append_implied(p, .Decimal, callee.span.lo)
			}
			e = c

		case .Lbracket:
			e = parse_index_or_slice(p, e, lo)

		case .Caret, .Or_Return:
			advance(p)
			if t.kind == .Caret && value_follows(p, t) {
				parse_error(p, span_of(p, t), "L0220", "reads what a pointer leads to", "`^` joins no two values")
				parse_note(p, NO_SPAN, "exclusive or is `a ~ b`, and a power is `x * x` or `pow(x, y)` of `core:math`")
				parse_postfix(p)
				e = error_expr(p, Span{p.file, lo, p.last.hi})
				continue
			}
			// grammar.md "Expressions": a token that begins a primary
			// expression begins the failure operand, so `f() or_return + 1`
			// keeps its binary operator.
			failure: Expr
			if t.kind == .Or_Return && begins_failure_operand(p) {
				failure = parse_postfix(p)
			}
			n := new_expr(p, Expr_Postfix, lo)
			n.op = t.kind
			n.op_span = span_of(p, t)
			n.operand = e
			n.failure = failure
			n.has_error = expr_has_error(e) || expr_has_error(failure)
			e = n

		case .Lbrace:
			e = parse_composite_body(p, e, lo)
			direct_type_is_expression = true

		case:
			// The switch above admits only the tokens this one consumes; a token
			// it lets through unconsumed would loop here forever.
			unreachable()
		}
	}

	is_pattern := type_value == .Case && is_expanded_case(e)
	is_operand := type_value == .None || spine > height && !is_pattern || operator_follows(p)
	if started_as_type && is_operand && !direct_type_is_expression && !expr_has_error(e) {
		parse_error(
			p,
			expr_span(e),
			"L0220",
			"a type is not an expression",
			"parenthesise a type used as a conversion or an operand, or pass it as an argument",
		)
		expr_base(e).has_error = true
	}
	return e
}

// `$variant(payload)`, a case's pattern and no call.
@(private = "file")
is_expanded_case :: proc(e: Expr) -> bool {
	call, is_call := e.(^Expr_Call)
	if !is_call {
		return false
	}
	_, is_expanded := call.callee.(^Type_Poly)
	return is_expanded
}

// Whether the expression just parsed is the left operand of what comes next.
@(private = "file")
operator_follows :: proc(p: ^Parser) -> bool {
	kind := current(p).kind
	return binary_level(kind) > 0 || is_range_op(kind) || kind == .Or_Else || kind == .If
}

@(private = "file")
begins_failure_operand :: proc(p: ^Parser) -> bool {
	#partial switch current(p).kind {
	case .Ident, .Int, .Float, .String, .Raw_String, .Rune, .Period, .Lparen, .Lbracket, .Move, .Proc:
		return true
	case .Lbrace:
		return !p.no_composite
	}
	return false
}

@(private = "file")
is_proc_literal :: proc(e: Expr) -> bool {
	#partial switch v in e {
	case ^Expr_Proc:
		return true
	case ^Expr_Composite:
		return v.capture != nil
	}
	return false
}

// `&mut a[lo:hi]`, the earlier spelling of `a[mut lo:hi]`: the tree `-migrate`
// compares is the one the new spelling parses to.
@(private = "file")
earlier_mutable_slice :: proc(p: ^Parser, s: ^Expr_Slice, amp, keyword: Token) {
	s.mutable = true
	if p.suppress {
		return
	}
	written := Earlier_Slice{span_of(p, amp), span_of(p, keyword), p.slice_open}
	if !p.accept_earlier_spellings {
		parse_error(
			p, Span{file = p.file, lo = amp.lo, hi = keyword.hi}, "L0750", "write `mut` inside the brackets",
			"a mutable slice is written `a[mut lo:hi]`",
		)
		parse_note(p, NO_SPAN, "`lokec -migrate` rewrites this")
		parse_fix(p, "Write `mut` inside the brackets", ..mutable_slice_edits(p.c.sources[p.file].text, written))
		return
	}
	// A probe the parser rolled back wrote the same slice again.
	for earlier in p.earlier_slices {
		if earlier.amp.lo == amp.lo {
			return
		}
	}
	append(&p.earlier_slices, written)
}

@(private = "file")
parse_index_or_slice :: proc(p: ^Parser, operand: Expr, lo: u32) -> Expr {
	open := advance(p) // `[`
	outer := p.no_composite
	p.no_composite = false
	defer p.no_composite = outer

	// grammar.md "Expressions": `mut` asks a slice for a `[]mut T`.
	keyword := current(p)
	mutable := allow(p, .Mut)

	low: Expr
	if !at(p, .Colon) {
		low = parse_expr(p)
	}

	if allow(p, .Colon) {
		high: Expr
		if !at(p, .Rbracket) {
			high = parse_expr(p)
		}
		_, closed := expect(p, .Rbracket, "L0226", "`]` to close the slice")
		s := new_expr(p, Expr_Slice, lo)
		s.operand = operand
		s.lo = low
		s.hi = high
		s.mutable = mutable
		s.has_error =
			!closed || expr_has_error(operand) || expr_has_error(low) || expr_has_error(high)
		p.slice_open = open.hi
		return s
	}
	if mutable && !expr_has_error(low) {
		parse_error(
			p, span_of(p, keyword), "L0263", "an index takes no `mut`",
			"`mut` begins a mutable slice, `a[mut lo:hi]`; a mutable pointer to an element is `&mut a[i]`",
		)
	}

	indices := make([dynamic]Expr, 0, 0, p.allocator)
	append(&indices, low)
	for allow(p, .Comma) {
		if at(p, .Rbracket) {
			break
		}
		append(&indices, parse_expr(p))
	}
	_, closed := expect(p, .Rbracket, "L0226", "`]` to close the index")

	n := new_expr(p, Expr_Index, lo)
	n.operand = operand
	n.indices = indices[:]
	n.has_error = mutable || !closed || expr_has_error(operand) || exprs_have_error(n.indices)
	return n
}

@(private = "file")
is_composite_type :: proc(e: Expr) -> bool {
	#partial switch v in e {
	case ^Type_Slice, ^Type_Array, ^Type_Dynamic_Array, ^Type_Map:
		return true
	case ^Expr_Call:
		// `Matrix(f32, 4){...}` is a generic application.
		return is_type_name(v.callee)
	}
	return is_type_name(e)
}

// grammar.md `Composite_Type`: a name with at most one selector, so `a.b.c{}` is
// never a literal.
@(private = "file")
is_type_name :: proc(e: Expr) -> bool {
	#partial switch v in e {
	case ^Expr_Ident:
		return true
	case ^Expr_Selector:
		_, is_ident := v.operand.(^Expr_Ident)
		return is_ident
	}
	return false
}

@(private = "file")
parse_composite_body :: proc(p: ^Parser, type_expr: Expr, lo: u32) -> Expr {
	advance(p) // `{`

	elements := make([dynamic]Element, 0, 0, p.allocator)
	malformed := false
	colons := make([dynamic]Text_Edit, context.temp_allocator) // one report covers them
	mark := -1
	for !at(p, .Rbrace) && !at(p, .EOF) {
		start := current(p)
		el: Element
		first: Expr
		if reserved_keyword(current(p).kind) && peek_token(p, 1).kind == .Assign {
			// A `Member_Name` may be a reserved word, so a keyed literal must
			// reach it too; no expression begins with a keyword and `=`.
			first = ident_expr(p, take_as(p, .Ident))
		} else {
			first = parse_expr(p)
		}
		if at(p, .Colon) && !expr_has_error(first) {
			if len(colons) == 0 {
				parse_error(p, span_of(p, current(p)), "L0227", "written `=`", "an element's key is followed by `=`: `key = value`")
				mark = report_mark(p)
			}
			append(&colons, Text_Edit{Span{p.file, p.last.hi, current(p).hi}, " ="})
			p.tokens[p.index].kind = .Assign
		}
		if allow(p, .Assign) {
			el.key = first
			el.value = parse_expr(p)
		} else {
			el.value = first
		}
		el.span = span_to_here(p, start)
		append(&elements, el)

		bad := expr_has_error(el.key) || expr_has_error(el.value)
		if !next_element(p, bad, "`,` or `}` after the composite element", &malformed) {
			break
		}
	}
	if at(p, .Rbrace) {
		fix_marked(p, mark, "Write `=`", ..colons[:])
	}
	_, closed := expect(p, .Rbrace, "L0227", "`}` to close the composite literal")

	c := new_expr(p, Expr_Composite, lo)
	c.type_expr = type_expr
	c.elements = elements[:]
	c.has_error = malformed || !closed || expr_has_error(type_expr)
	return c
}

// Calls and generic applications share argument syntax.
@(private = "file")
parse_argument_list :: proc(p: ^Parser) -> ([]Argument, bool) {
	advance(p) // `(`
	outer := p.no_composite
	p.no_composite = false
	defer p.no_composite = outer
	outer_signature_only := p.signature_only
	p.signature_only = false
	defer p.signature_only = outer_signature_only

	args := make([dynamic]Argument, 0, 0, p.allocator)
	malformed := false
	for !at(p, .Rparen) && !at(p, .EOF) {
		arg := parse_argument(p)
		append(&args, arg)

		if !next_element(p, expr_has_error(arg.value), "`,` or `)` after the argument", &malformed) {
			break
		}
	}
	_, closed := expect(p, .Rparen, "L0217", "`)` to close the argument list")
	return args[:], closed && !malformed
}

@(private = "file")
parse_argument :: proc(p: ^Parser) -> Argument {
	start := current(p)
	a: Argument

	if at(p, .Ident) && peek_token(p, 1).kind == .Assign {
		a.name = name_of(p, advance(p))
		advance(p) // `=`
	}

	#partial switch current(p).kind {
	case .Inout:
		advance(p)
		a.mode = .Inout
	case .Range:
		// A spread cannot be named.
		if a.name.text == "" {
			advance(p)
			a.mode = .Spread
		}
	}

	a.value = a.mode == .Value ? parse_argument_value(p) : parse_expr(p)
	a.span = span_to_here(p, start)
	return a
}

@(private = "file")
Probed_Literal :: struct {
	index:  int, // where the literal starts
	end:    int,
	last:   Token,
	height: int,
	expr:   Expr,
}

// Proc and composite literals are reparsed as expressions after a type probe.
// What the probe parsed, a procedure literal or a composite literal's type, is
// reused there rather than parsed again.
@(private = "file")
parse_argument_value :: proc(p: ^Parser) -> Expr {
	if !starts_type(current(p).kind) {
		return parse_expr(p)
	}

	index := p.index
	last := p.last

	candidate, height := measure_height(p, parse_type_or_literal)
	proc_literal := is_proc_literal(candidate)
	composite_literal := at(p, .Lbrace) && is_composite_type(candidate)
	if !proc_literal && !composite_literal {
		if _, proc_group := candidate.(^Expr_Proc_Group); proc_group && !expr_has_error(candidate) {
			parse_error(
				p,
				expr_span(candidate),
				"L0220",
				"a procedure group is not an argument value",
				"procedure groups are only constant declaration bodies",
			)
			expr_base(candidate).has_error = true
		}
		return candidate
	}

	// One that reached the depth limit too: parsing it again would double the
	// work at each enclosing argument.
	p.probed = {index, p.index, p.last, height, candidate}
	p.index = index
	p.last = last
	value := parse_expr(p)
	p.probed = {}
	return value
}

@(private = "file")
parse_primary :: proc(p: ^Parser) -> Expr {
	t := current(p)

	if starts_type(t.kind) {
		return parse_type_or_literal(p)
	}

	#partial switch t.kind {
	case .Int, .Float, .String, .Raw_String, .Rune:
		advance(p)
		e := new_expr(p, Expr_Literal, t.lo)
		e.kind = literal_kind(t.kind)
		e.text = text_of(p, t)
		return e

	case .Ident:
		advance(p)
		if text := current(p); (text.kind == .String || text.kind == .Raw_String) && text.lo == t.hi {
			parse_error(p, span_of(p, t), "L0220", "a prefix", "a string literal takes no prefix")
			parse_note(p, NO_SPAN, "a string with no escapes is written between backticks, and a value is printed beside a text: `fmt.println(\"n is\", n)`")
			advance(p)
			return error_expr(p, Span{p.file, t.lo, text.hi})
		}
		return ident_expr(p, t)

	case .Period:
		// `.Member` takes its operand from context.
		advance(p)
		if digits := current(p); digits.kind == .Int && digits.lo == t.hi && p.tokens[max(p.index - 2, 0)].kind != .Case {
			advance(p)
			whole := Span{p.file, t.lo, digits.hi}
			parse_error(p, whole, "L0225", "no digit before the point", "a number has a digit on each side of its point: `0%s`", span_text(p.c, whole))
			parse_fix(p, fmt.tprintf("Write `0%s`", span_text(p.c, whole)), Text_Edit{start_of(whole), "0"})
			return error_expr(p, whole)
		}
		name, ok := expect_member_name(p, "L0225", "a name after `.`")
		e := new_expr(p, Expr_Selector, t.lo)
		if ok {
			e.name = name_of(p, name)
		}
		e.has_error = !ok
		return e

	case .Move:
		advance(p)
		_, opened := expect(p, .Lparen, "L0228", "`(` after `move`")
		if !opened {
			return error_expr(p, span_of(p, t))
		}
		value := parse_expr(p)
		_, closed := expect(p, .Rparen, "L0228", "`)` to close `move`")
		e := new_expr(p, Expr_Move, t.lo)
		e.value = value
		e.has_error = !closed || expr_has_error(value)
		return e

	case .Lbrace:
		// A composite literal whose type comes from context.
		if p.no_composite {
			found_error(p, t, "L0220", "expected an expression")
			return error_expr(p, span_of(p, t))
		}
		return parse_composite_body(p, nil, t.lo)

	case .Lparen:
		// A labelled group is an anonymous record type.
		if starts_anon_record_type(p) {
			if member_name_at(p, 1) && peek_token(p, 2).kind == .Assign {
				return parenthesized_record_value(p)
			}
			return parse_type(p)
		}
		advance(p)
		outer := p.no_composite
		p.no_composite = false
		inner: Expr
		kind := current(p).kind
		if starts_type(kind) && kind != .Lbracket && kind != .Map && kind != .Proc {
			inner = parse_type(p)
		} else {
			// Bracket and map types may continue into literals or conversions,
			// and a procedure literal into a call.
			p.type_value = .Whole if kind == .Lbracket || kind == .Map || kind == .Proc else .None
			inner = parse_expr(p)
			p.type_value = .None // one too deep was not read
		}
		if _, closed := expect(p, .Rparen, "L0219", "`)` to close the parenthesised expression"); !closed {
			expr_base(inner).has_error = true
		}
		p.no_composite = outer
		return inner

	case .Error:
		// The lexer already reported this one.
		advance(p)
		return error_expr(p, span_of(p, t))
	}

	found_error(p, t, "L0220", "expected an expression")
	note_other_spelling(p, t)
	if t.kind == .If {
		parse_note(p, NO_SPAN, "a conditional expression is written `value if condition else other`")
	}
	if t.kind != .EOF &&
	   t.kind != .Semicolon &&
	   t.kind != .Rparen &&
	   t.kind != .Rbracket &&
	   t.kind != .Rbrace {
		advance(p)
	}
	return error_expr(p, span_of(p, t))
}

@(private = "file")
literal_kind :: proc(kind: Token_Kind) -> Literal_Kind {
	#partial switch kind {
	case .Float:
		return .Float
	case .String:
		return .String
	case .Raw_String:
		return .Raw_String
	case .Rune:
		return .Rune
	}
	return .Int
}

// -------------------------------------------------------------------- types --

@(private = "file")
starts_type :: proc(kind: Token_Kind) -> bool {
	#partial switch kind {
	case .Caret, .Lbracket, .Map, .Distinct, .Dyn, .Type, .Dollar, .Move_Only:
		return true
	case .Proc, .Struct, .Enum, .Union, .Interface:
		return true
	}
	return false
}

// A type, where grammar.md "Types" has nothing else: only a `Proc_Type` is a
// procedure there, so a literal or a group is reported rather than left for the
// checker to find.
@(private = "file")
parse_type :: proc(p: ^Parser) -> Expr {
	e := parse_type_or_literal(p)
	_, is_group := e.(^Expr_Proc_Group)
	if !is_group && !is_proc_literal(e) {
		return e
	}
	if !expr_has_error(e) {
		parse_error(
			p, expr_span(e), "L0210", "not a type",
			is_group ? "expected a type; a procedure group is not one" : "expected a type; a procedure type has no body",
		)
	}
	return error_expr(p, expr_span(e))
}

// Procedure literals and groups share `proc` with `Proc_Type`, so this is also
// where an expression or a constant's value reads them.
@(private = "file")
parse_type_or_literal :: proc(p: ^Parser) -> Expr {
	if p.probed.expr != nil && p.probed.index == p.index {
		e := p.probed.expr
		p.index = p.probed.end
		p.last = p.probed.last
		// Its height still counts toward a spine built on it.
		p.peak = max(p.peak, p.depth + p.probed.height)
		p.probed = {}
		return e
	}

	defer p.depth -= 1
	if too_deep(p) {
		return depth_exceeded(p)
	}

	t := current(p)
	lo := t.lo
	if index := unbound_index(p, t); index >= 0 {
		p.unbound[index].kind = .Error
		append(&p.bound, Text_Edit{start_of(span_of(p, t)), "$"})
		n := new_expr(p, Type_Poly, lo)
		n.name = name_of(p, advance(p))
		return n
	}
	#partial switch t.kind {
	case .Caret:
		advance(p)
		mutable := allow(p, .Mut)
		elem := parse_type(p)
		n := new_expr(p, Type_Pointer, lo)
		n.mutable = mutable
		n.elem = elem
		n.has_error = expr_has_error(elem)
		return n

	case .Lbracket:
		return parse_bracket_type(p)

	case .Map:
		advance(p)
		_, opened := expect(p, .Lbracket, "L0229", "`[` after `map`")
		key: Expr
		if opened {
			key = parse_type(p)
			if comma := current(p); comma.kind == .Comma && !expr_has_error(key) {
				found_error(p, comma, "L0229", "expected `]` after the map key type")
				parse_note(p, NO_SPAN, "a map type is written `map[Key]Value`")
				mark := report_mark(p)
				advance(p)
				value_lo := current(p).lo
				value := parse_type(p)
				if closing := current(p); allow(p, .Rbracket) && !expr_has_error(value) {
					fix_marked(p, mark, "Write `map[Key]Value`", Text_Edit{Span{p.file, comma.lo, value_lo}, "]"}, Text_Edit{span_of(p, closing), ""})
				}
				return error_expr(p, Span{p.file, lo, p.last.hi})
			}
			expect(p, .Rbracket, "L0229", "`]` after the map key type")
		}
		value := parse_type(p)
		n := new_expr(p, Type_Map, lo)
		n.key = key
		n.value = value
		n.has_error = !opened || expr_has_error(key) || expr_has_error(value)
		return n

	case .Distinct:
		advance(p)
		elem := parse_type(p)
		n := new_expr(p, Type_Distinct, lo)
		n.elem = elem
		n.has_error = expr_has_error(elem)
		return n

	case .Dyn:
		advance(p)
		mutable := allow(p, .Mut)
		// design.md "Borrowed callable views": `dyn proc(...)` erases a callable.
		iface := at(p, .Proc) ? parse_type(p) : parse_type_name(p)
		n := new_expr(p, Type_Dyn, lo)
		n.mutable = mutable
		n.interface_expr = iface
		n.has_error = expr_has_error(iface)
		return n

	case .Type:
		advance(p)
		return new_expr(p, Type_Type, lo)

	case .Dollar:
		advance(p)
		name, ok := expect(p, .Ident, "L0230", "a name after `$`")
		if !p.declared_type && allow(p, .Colon) {
			// design.md "Inferred generic parameters": the binding has no
			// colon annotation. Consume its type to recover the signature.
			parse_type(p)
			span := span_to_here(p, t)
			parse_error(
				p, span, "L0258", "unsupported inferred constraint",
				"an inferred `$` binding cannot have a `:` annotation; write the shape directly or use a `where` clause",
			)
			return error_expr(p, span)
		}
		n := new_expr(p, Type_Poly, lo)
		if ok {
			n.name = name_of(p, name)
		}
		n.has_error = !ok
		return n

	case .Proc:
		return parse_proc(p)

	case .Struct, .Union:
		return parse_record(p)

	case .Move_Only:
		return parse_move_only_record(p)

	case .Enum:
		return parse_enum(p)

	case .Interface:
		return parse_interface(p)

	case .Lparen:
		return parse_anon_record_type(p)

	case .Ident:
		return parse_type_name(p)
	}

	found_error(p, t, "L0210", "expected a type")
	note_other_spelling(p, t)
	return error_expr(p, span_of(p, t))
}

// `(x = 1, y = 2)`, an argument list with nothing to call, where a value is expected.
@(private = "file")
parenthesized_record_value :: proc(p: ^Parser) -> Expr {
	open := current(p)
	_, complete := parse_argument_list(p)
	e := error_expr(p, span_to_here(p, open))
	if complete {
		written := source_excerpt(p.c, e)
		parse_error(
			p, expr_span(e), "L0254", "in parentheses", "a record value is written in braces: `{{%s}}`",
			strings.trim_suffix(strings.trim_prefix(written, "("), ")"),
		)
	}
	return e
}

// Anonymous record fields deliberately exclude parameter-only syntax. Whether
// the first field is labelled decides the record's kind, and every other field
// agrees (design.md "Anonymous records").
@(private = "file")
parse_anon_record_type :: proc(p: ^Parser) -> Expr {
	outer := p.declared_type
	p.declared_type = false
	defer p.declared_type = outer
	open := advance(p) // `(`
	labelled := scans_label_list_colon(p, 0)
	if labelled && scans_anon_union(p) {
		return parse_anon_union_type(p, open)
	}
	fields := make([dynamic]Field, 0, 0, p.allocator)
	bad := false
	for !at(p, .Rparen) && !at(p, .EOF) {
		field, ok := parse_anon_record_field(p, labelled)
		bad = bad || !ok
		append(&fields, field)
		if !allow(p, .Comma) {
			break
		}
	}
	if at(p, .Pipe) && !labelled {
		// design.md "Anonymous unions": `(int | string)` is a union written
		// without its labels.
		parse_error(
			p, span_of(p, current(p)), "L0254", "found `|`",
			"each alternative of an anonymous union is labelled: `(a: int | b: string)`",
		)
		skip_to(p, .Rparen)
		bad = true
	}
	_, closed := expect(p, .Rparen, "L0254", "`)` to close the record type")
	n := new_expr(p, Type_Anon_Record, open.lo)
	n.fields = fields[:]
	n.has_error = bad || !closed
	switch {
	case len(fields) == 0 && closed:
		parse_error(p, n.span, "L0254", "found `()`", "a record type has at least one field")
		n.has_error = true
	case len(fields) == 1 && !labelled && !bad && closed:
		parse_error(
			p, n.span, "L0254", "found one unlabelled field",
			"an unlabelled record type has at least two fields; one value is written as its type alone",
		)
		n.has_error = true
	}
	// Every error above is reported, so whatever needs this type stays silent.
	if n.has_error {
		return error_expr(p, n.span)
	}
	return n
}

// grammar.md "Types": a `|` at the group's own depth makes a labelled group an
// anonymous union rather than a record.
@(private = "file")
scans_anon_union :: proc(p: ^Parser) -> bool {
	depth := 0
	for offset := 0; ; offset += 1 {
		#partial switch peek_token(p, offset).kind {
		case .Lparen, .Lbracket, .Lbrace:
			depth += 1
		case .Rparen, .Rbracket, .Rbrace:
			if depth == 0 {
				return false
			}
			depth -= 1
		case .Pipe:
			if depth == 0 {
				return true
			}
		case .EOF:
			return false
		}
	}
}

// `(name: Type | name:)`, entered after the `(`. Each alternative is one label,
// so a name list, which a record field allows, is rejected here. A `|` before
// the `)` is a trailing separator, as a trailing comma is in a record (design.md
// "Anonymous unions").
@(private = "file")
parse_anon_union_type :: proc(p: ^Parser, open: Token) -> Expr {
	variants := make([dynamic]Variant, 0, 2, p.allocator)
	bad := false
	for !at(p, .Rparen) && !at(p, .EOF) {
		start := current(p)
		variant: Variant
		name, named := expect_member_name(p, "L0254", "an alternative's label")
		if !named {
			bad = true
			skip_to(p, .Pipe, .Rparen)
		} else {
			variant.name = name_of(p, name)
			if at(p, .Comma) {
				parse_error(
					p, span_of(p, current(p)), "L0254", "found `,`",
					"an anonymous union alternative has one label; write `a: T | b: T`",
				)
				bad = true
				skip_to(p, .Colon, .Pipe, .Rparen)
			}
			if _, colon := expect(p, .Colon, "L0254", "`:` after the alternative's label"); !colon {
				bad = true
			} else if !at(p, .Pipe) && !at(p, .Rparen) {
				variant.type = parse_type(p)
				bad = bad || expr_has_error(variant.type)
			}
		}
		variant.span = span_to_here(p, start)
		append(&variants, variant)
		if !allow(p, .Pipe) {
			break
		}
	}
	_, closed := expect(p, .Rparen, "L0254", "`)` to close the union type")
	n := new_expr(p, Type_Anon_Union, open.lo)
	n.variants = variants[:]
	n.has_error = bad || !closed
	if !n.has_error && len(variants) < 2 {
		parse_error(
			p, n.span, "L0254", "found one alternative",
			"an anonymous union has at least two alternatives; one value is written as its type alone",
		)
		n.has_error = true
	}
	if n.has_error {
		return error_expr(p, n.span)
	}
	return n
}

@(private = "file")
parse_anon_record_field :: proc(p: ^Parser, labelled: bool) -> (Field, bool) {
	start := current(p)
	field: Field
	if scans_label_list_colon(p, 0) != labelled {
		what := "a record field is a type; every field of an unlabelled record type is unnamed"
		if labelled {
			what = "a record field is `name: Type`; every field of a labelled record type is named"
		}
		found_error(p, start, "L0254", what)
		skip_to(p, .Comma, .Rparen)
		field.span = span_to_here(p, start)
		return field, false
	}
	if labelled {
		field.names, _ = parse_name_list(p, "L0254", "a record field name", true)
		advance(p) // `:`
	}
	ok := true
	if what := anon_record_excluded_spelling(p); what != "" {
		found_error(p, current(p), "L0254", what)
		advance(p) // the mode marker, so the type after it still parses
		ok = false
	}
	field.type = parse_type(p)
	if allow(p, .Assign) {
		parse_error(
			p, span_of(p, current(p)), "L0254", "found `=`",
			"a record type field has no default value",
		)
		parse_expr(p)
		ok = false
	}
	field.span = span_to_here(p, start)
	return field, ok && !expr_has_error(field.type)
}

@(private = "file")
anon_record_excluded_spelling :: proc(p: ^Parser) -> string {
	#partial switch current(p).kind {
	case .Inout:
		return "a record type field has no `inout` mode"
	case .Move:
		return "a record type field has no `move` mode"
	case .Range:
		return "a record type field cannot be variadic"
	case .At:
		return "a record type field takes no attributes; declare a `struct` for that"
	}
	return ""
}

@(private = "file")
parse_bracket_type :: proc(p: ^Parser) -> Expr {
	lo := advance(p).lo // `[`

	// grammar.md "Resolved ambiguities": `[dynamic]` is the dynamic array even
	// where a constant is named `dynamic`.
	if contextual_at(p, 0, .Dynamic, "dynamic") && peek_token(p, 1).kind == .Rbracket {
		take_as(p, .Dynamic)
		advance(p) // `]`
		elem := parse_type(p)
		n := new_expr(p, Type_Dynamic_Array, lo)
		n.elem = elem
		n.has_error = expr_has_error(elem)
		return n
	}

	#partial switch current(p).kind {
	case .Caret:
		advance(p)
		_, closed := expect(p, .Rbracket, "L0231", "`]` after `[^`")
		elem := parse_type(p)
		n := new_expr(p, Type_C_Pointer, lo)
		n.elem = elem
		n.has_error = !closed || expr_has_error(elem)
		return n

	case .Rbracket:
		advance(p)
		mutable := allow(p, .Mut)
		elem := parse_type(p)
		n := new_expr(p, Type_Slice, lo)
		n.mutable = mutable
		n.elem = elem
		n.has_error = expr_has_error(elem)
		return n

	case .Question:
		advance(p)
		_, closed := expect(p, .Rbracket, "L0231", "`]` after `[?`")
		elem := parse_type(p)
		n := new_expr(p, Type_Array, lo)
		n.elem = elem
		n.has_error = !closed || expr_has_error(elem)
		return n
	}

	if kind := current(p).kind; (kind == .Range || kind == .Star) && peek_token(p, 1).kind == .Rbracket {
		meant := kind == .Range ? "dynamic" : "^"
		found_error(p, current(p), "L0231", kind == .Range ? "a growable array is written `[dynamic]T`" : "a C pointer, which is indexed, is written `[^]T`")
		parse_fix(p, fmt.tprintf("Write `[%s]`", meant), Text_Edit{span_of(p, current(p)), meant})
		advance(p)
		advance(p)
		parse_type(p)
		return error_expr(p, Span{p.file, lo, p.last.hi})
	}

	// `[$N]E` uses a type-level generic parameter as the length.
	length := at(p, .Dollar) ? parse_type(p) : parse_expr(p)
	if at(p, .Comma) {
		if !expr_has_error(length) { // the first of nested lists says it for them all
			parse_error(
				p, span_of(p, current(p)), "L0231", "a second length",
				"an array type has one length, and its elements are written in braces: `[3]int{{1, 2, 3}}`",
			)
		}
		for depth := 1; depth > 0 && !at(p, .Semicolon) && !at(p, .EOF); {
			#partial switch advance(p).kind {
			case .Lbracket: depth += 1
			case .Rbracket: depth -= 1
			}
		}
		return error_expr(p, Span{file = p.file, lo = lo, hi = p.last.hi})
	}
	if separator := current(p); separator.kind == .Semicolon && peek_token(p, 2).kind == .Rbracket {
		// `[int; 3]`, and `[0; 3]` for a value.
		length_after := peek_token(p, 1)
		element := p.last
		found_error(p, separator, "L0231", "expected `]` after the array length")
		parse_note(p, NO_SPAN, "an array type is written `[3]int`, and a value of it `[3]int{{1, 2, 3}}`")
		if element.kind == .Ident && element.lo == p.tokens[p.index - 1].lo && p.tokens[max(p.index - 2, 0)].lo == lo {
			parse_fix(
				p, fmt.tprintf("Write `[%s]%s`", text_of(p, length_after), text_of(p, element)),
				Text_Edit{Span{p.file, lo, peek_token(p, 2).hi}, fmt.tprintf("[%s]%s", text_of(p, length_after), text_of(p, element))},
			)
		}
		advance_by(p, 3)
		return error_expr(p, Span{p.file, lo, p.last.hi})
	}
	_, closed := expect(p, .Rbracket, "L0231", "`]` after the array length")
	elem := parse_type(p)
	n := new_expr(p, Type_Array, lo)
	n.length = length
	n.elem = elem
	n.has_error = !closed || expr_has_error(length) || expr_has_error(elem)
	return n
}

@(private = "file")
parse_type_name :: proc(p: ^Parser) -> Expr {
	start := current(p)
	name, ok := expect(p, .Ident, "L0210", "a type name")
	if !ok {
		return error_expr(p, span_of(p, start))
	}

	e: Expr = ident_expr(p, name)

	// Count the selector spine against the recursion budget, as `parse_postfix`
	// does: later phases walk it recursively however it was parsed.
	spine := 0
	defer p.depth -= spine
	// An associated type is a member, so a reserved word may name it.
	for at(p, .Period) && member_name_at(p, 1) {
		if p.depth > p.max_depth {
			return depth_exceeded(p)
		}
		spine += 1
		deepen(p, 1)
		advance(p)
		field := take_as(p, .Ident)
		s := new_expr(p, Expr_Selector, start.lo)
		s.operand = e
		s.name = name_of(p, field)
		e = s
	}

	if at(p, .Lparen) {
		if scans_label_list_colon(p, 1) {
			// Diagnose `Foo(x: int)` as a misplaced record type.
			parse_error(
				p, span_of(p, current(p)), "L0254", "found a labelled field list",
				"a record type is written on its own, `(x: int)`, not applied to a name",
			)
			parse_anon_record_type(p)
			return error_expr(p, span_to_here(p, start))
		}
		args, args_ok := parse_argument_list(p)
		c := new_expr(p, Expr_Call, start.lo)
		c.callee = e
		c.args = args
		c.has_error = !args_ok
		for arg in args {
			// grammar.md `Generic_Argument`: a bare type or value, never named or moded.
			if arg.name.text != "" || arg.mode != .Value {
				parse_error(
					p, arg.span, "L0253", "not a bare type or value",
					"a generic argument is positional and takes no `name =`, `inout`, or `..`",
				)
				c.has_error = true
			}
		}
		e = c
	}
	return e
}

// ------------------------------------------ procedures, records, interfaces --

// `proc` begins a group, type, definition, or `---` declaration.
@(private = "file")
parse_proc :: proc(p: ^Parser) -> Expr {
	lo := advance(p).lo // `proc`

	if at(p, .Lbrace) {
		return parse_proc_group(p, lo)
	}

	convention := ""
	if at(p, .String) {
		// Calling conventions are quoted bare words. design.md "Calling
		// conventions": Loke's has no string, so an empty one is no omission.
		token := advance(p)
		raw := text_of(p, token)
		convention = raw[1:len(raw) - 1]
		if convention == "" {
			parse_error(
				p, span_of(p, token), "L0618", "not a calling convention",
				"an empty string names no calling convention; write `\"c\"`, or none for Loke's",
			)
		}
	}

	angled := current(p)
	if angled.kind == .Lt || angled.kind == .Lbracket {
		parse_angled_names(p)
	}
	params, params_ok := parse_parameter_list(p)
	if len(p.unbound) > 0 {
		if len(p.bound) == len(p.unbound) + 1 {
			fix_marked(p, p.unbound_mark, "Write `$` where the parameter is first named", ..p.bound[:])
		}
		p.unbound = nil
	}
	result, result_ok := parse_results(p)
	bad := !params_ok || !result_ok

	signature := new_expr(p, Type_Proc, lo)
	signature.convention = convention
	signature.params = params
	signature.result = result
	signature.has_error = bad
	if p.signature_only {
		reject_diverging_type(p, signature)
		return signature
	}

	// grammar.md "Resolved ambiguities": `capture` is a keyword only here, before
	// `(`, where nothing else can follow a complete signature.
	capture: ^Capture_Literal
	if is_contextual(p, "capture") && peek_token(p, 1).kind == .Lparen {
		capture = parse_capture_clause(p)
		bad = bad || capture == nil
	}

	where_clauses := parse_where_clause(p)

	// grammar.md "Resolved ambiguities": a header with a clause is a
	// `Proc_Definition`, so nothing but a body follows it.
	if capture != nil && !at(p, .Lbrace) && !at(p, .At) {
		parse_error(p, capture.clause_span, "L0259", "a capture clause", "a procedure with a capture clause needs a body")
		bad = true
	}

	body: ^Block
	bodiless, body_failed := false, false
	switch {
	case at(p, .Lbrace), at(p, .At):
		mark := len(p.c.diagnostics)
		body = parse_block(p)
		body_failed = errors_since(p.c, mark)
		if body == nil { // Attributes and no `{`. Only `---` leaves out the body.
			bad = true
			body = ast_new(p, Block)
			body.span = span_of(p, current(p))
		}
	case at(p, .Uninit):
		advance(p)
		bodiless = true
	case len(where_clauses) > 0:
		t := current(p)
		found_error(p, t, "L0236", "expected a procedure body or `---` after the `where` clause")
		return error_expr(p, signature.span)
	case:
		reject_diverging_type(p, signature)
		signature.has_error ||= bad
		return signature // a `Proc_Type`: a signature and nothing else
	}

	e := new_expr(p, Expr_Proc, lo)
	e.signature = signature
	e.where_clauses = where_clauses
	e.body = body
	e.bodiless = bodiless
	e.body_failed = body_failed
	e.has_error = bad || exprs_have_error(where_clauses)
	if capture == nil {
		return e
	}
	// The literal with its captures is a value of a record checking declares.
	capture.procedure = e
	literal := new_expr(p, Expr_Composite, lo)
	literal.capture = capture
	literal.has_error = e.has_error
	return literal
}

// Divergence belongs to a declared procedure, not to a procedure type
// (design.md "Diverging procedures").
@(private = "file")
reject_diverging_type :: proc(p: ^Parser, signature: ^Type_Proc) {
	if signature.result != nil && signature.result.diverges {
		parse_error(
			p, signature.result.span, "L0257", "`-> !` on a procedure type",
			"only a declared procedure can be `-> !`; a procedure type cannot",
		)
		signature.has_error = true
	}
}

// `capture(limit, &cfg = self.config, &mut count, move(buffer))`. Each entry
// is a mode, a name, and optionally `= value`; a written path needs the name.
@(private = "file")
parse_capture_clause :: proc(p: ^Parser) -> ^Capture_Literal {
	start := advance(p) // `capture`
	advance(p) // `(`
	entries := make([dynamic]Capture_Entry, 0, 4, p.allocator)
	bad := false
	for !at(p, .Rparen) && !at(p, .EOF) {
		entry, ok := parse_capture_entry(p)
		if ok {
			append(&entries, entry)
		}
		if !next_element(p, !ok, "`,` or `)` after the capture", &bad) {
			break
		}
	}
	_, closed := expect(p, .Rparen, "L0259", "`)` to close the capture clause")
	clause_span := span_to_here(p, start)
	if len(entries) == 0 && !bad {
		parse_error(p, clause_span, "L0259", "`capture()`", "a capture clause names at least one capture; a literal that captures nothing has no clause")
		bad = true
	}
	if bad || !closed {
		return nil
	}
	capture := new(Capture_Literal, p.allocator)
	capture.entries = entries[:]
	capture.clause_span = clause_span
	return capture
}

@(private = "file")
parse_capture_entry :: proc(p: ^Parser) -> (Capture_Entry, bool) {
	start := current(p)
	entry := Capture_Entry{mode = .Copy}
	if at(p, .Move) && peek_token(p, 1).kind == .Lparen {
		// `move(buffer)` names one local, which it ends.
		advance(p)
		advance(p)
		name, ok := expect(p, .Ident, "L0259", "the local `move` captures")
		if !ok {
			return entry, false
		}
		entry.mode = .Move
		entry.name = name_of(p, name)
		entry.value = ident_expr(p, name)
		if _, closed := expect(p, .Rparen, "L0259", "`)` after the moved local"); !closed {
			return entry, false
		}
		entry.span = span_to_here(p, start)
		return entry, true
	}
	if allow(p, .Amp) {
		entry.mode = allow(p, .Mut) ? .Borrow_Mut : .Borrow
	}
	at_name := p.index
	name, ok := expect(p, .Ident, "L0259", "a capture name")
	if !ok {
		return entry, false
	}
	entry.name = name_of(p, name)
	if allow(p, .Assign) {
		entry.value = parse_expr(p)
		entry.span = span_to_here(p, start)
		return entry, !expr_has_error(entry.value)
	}
	// A path has no name of its own to give the capture.
	#partial switch current(p).kind {
	case .Period, .Lbracket, .Caret:
		p.index = at_name
		path := parse_postfix(p)
		// `self.limit` suggests its last segment; `a[i]` has none to offer.
		suggested := "name"
		if selector, is_selector := path.(^Expr_Selector); is_selector {
			suggested = selector.name.text
		}
		parse_error(
			p, expr_span(path), "L0259", "a captured path",
			"a captured path is named: write `%s = %s`",
			suggested, span_text(p.c, expr_span(path)),
		)
		return entry, false
	}
	entry.value = ident_expr(p, name)
	entry.span = span_to_here(p, start)
	return entry, true
}

// `<T, U>` or `[T, U]` before a parameter list, where other languages name what is generic.
@(private = "file")
parse_angled_names :: proc(p: ^Parser) {
	open := current(p)
	names := make([dynamic]Token, context.temp_allocator)
	offset := 1
	for peek_token(p, offset).kind == .Ident {
		append(&names, peek_token(p, offset))
		offset += peek_token(p, offset + 1).kind == .Comma ? 2 : 1
	}
	if close := peek_token(p, offset); (close.kind == .Gt || close.kind == .Rbracket) && peek_token(p, offset + 1).kind == .Lparen {
		found_error(p, open, "L0211", "a procedure lists no generic parameters")
		note_other_spelling(p, open)
		p.unbound_mark = report_mark(p)
		p.unbound = names[:]
		p.bound = make([dynamic]Text_Edit, context.temp_allocator)
		append(&p.bound, Text_Edit{Span{p.file, open.lo, close.hi}, ""})
		p.index += offset + 1
	}
}

@(private = "file")
unbound_index :: proc(p: ^Parser, t: Token) -> int {
	for name, index in p.unbound {
		if t.kind == .Ident && name.kind == .Ident && text_of(p, name) == text_of(p, t) { return index }
	}
	return -1
}

@(private = "file")
parse_proc_group :: proc(p: ^Parser, lo: u32) -> Expr {
	advance(p) // `{`

	names := make([dynamic]Name, 0, 0, p.allocator)
	bad := false
	for !at(p, .Rbrace) && !at(p, .EOF) {
		name, ok := expect(p, .Ident, "L0244", "a procedure name")
		if ok {
			append(&names, name_of(p, name))
		}
		if !next_element(p, !ok, "`,` or `}` after the procedure name", &bad) {
			break
		}
	}
	if len(names) == 0 && !bad && at(p, .Rbrace) {
		parse_error(p, span_of(p, current(p)), "L0244", "found `}`", "a procedure group names at least one procedure")
		parse_note(p, NO_SPAN, "a procedure without parameters is written `proc() {{ ... }}`")
		bad = true
	}
	_, closed := expect(p, .Rbrace, "L0244", "`}` to close the procedure group")

	e := new_expr(p, Expr_Proc_Group, lo)
	e.names = names[:]
	e.has_error = !closed || bad
	return e
}

@(private = "file")
parse_parameter_list :: proc(p: ^Parser) -> ([]Parameter, bool) {
	outer := p.declared_type
	p.declared_type = false
	defer p.declared_type = outer
	if _, ok := expect(p, .Lparen, "L0211", "`(` to open the parameter list"); !ok {
		return nil, false
	}

	params := make([dynamic]Parameter, 0, 0, p.allocator)
	bad := false
	for !at(p, .Rparen) && !at(p, .EOF) {
		param, ok := parse_parameter(p)
		// A parameter with no name to report against is dropped.
		if len(param.names) > 0 {
			append(&params, param)
		}
		if !next_element(p, !ok, "`,` or `)` after the parameter", &bad) {
			break
		}
	}
	_, closed := expect(p, .Rparen, "L0212", "`)` to close the parameter list")
	return params[:], closed && !bad
}

// An untyped parameter is the enclosing impl's `self` receiver.
@(private = "file")
parse_parameter :: proc(p: ^Parser) -> (Parameter, bool) {
	start := current(p)

	param: Parameter
	param.attributes = parse_attributes(p)
	#partial switch mode := current(p); mode.kind {
	case .Mut, .Inout, .Move:
		// `proc(move int)` names no parameter, which is another mistake.
		if peek_token(p, 1).kind != .Ident || mode.kind != .Mut && peek_token(p, 2).kind != .Colon { break }
		found_error(p, mode, "L0237", "expected a parameter name")
		if mode.kind == .Move {
			parse_note(p, NO_SPAN, "a parameter that takes its value over is written `name: move T`")
		} else {
			parse_note(p, NO_SPAN, "a parameter that its procedure changes is written `name: inout T`")
		}
		if colon := peek_token(p, 2); mode.kind != .Mut {
			parse_fix(
				p, "Write it after the `:`", Text_Edit{Span{p.file, mode.lo, peek_token(p, 1).lo}, ""},
				Text_Edit{end_of(span_of(p, colon)), strings.concatenate({" ", text_of(p, mode)}, context.temp_allocator)},
			)
		}
		advance(p)
	}
	if names_type_first(p) {
		#partial switch peek_token(p, 2).kind {
		case .Comma, .Rparen, .Assign:
			name, type := take_type_first(p)
			param.names, param.type = one(p, Param_Name{name = name}), type
			if allow(p, .Assign) {
				param.default = parse_expr(p)
			}
			param.span = span_to_here(p, start)
			return param, !expr_has_error(param.default)
		}
	}
	named := true
	names := make([dynamic]Param_Name, 0, 0, p.allocator)
	for {
		entry: Param_Name
		entry.is_poly = allow(p, .Dollar)
		name, ok := expect(p, .Ident, "L0237", "a parameter name")
		if !ok {
			named = false
			break
		}
		entry.name = name_of(p, name)
		append(&names, entry)
		// A comma before `)` is the list's trailing comma, not another name, and
		// one before `@` ends the group: the attributes open the next parameter,
		// as in `proc(self, @(escape=none) scratch: []int)`.
		if !at(p, .Comma) || peek_token(p, 1).kind == .Rparen || peek_token(p, 1).kind == .At {
			break
		}
		advance(p)
	}
	param.names = names[:]

	if !allow(p, .Colon) {
		param.span = span_to_here(p, start)
		return param, named
	}

	// `self: inout`, `self: move` and `self: ^` may omit the receiver type.
	receiver_type_omitted := peek_token(p, 1).kind == .Comma || peek_token(p, 1).kind == .Rparen
	kind := current(p).kind
	switch {
	case kind == .Caret && receiver_type_omitted:
		advance(p)
		param.mode = .Borrow
	case kind == .Inout, kind == .Move, kind == .Range:
		advance(p)
		param.mode = kind == .Inout ? .Inout : kind == .Move ? .Move : .Variadic
		// design.md "`@(c_vararg)`": a C variadic parameter writes no Loke type.
		if !receiver_type_omitted {
			param.type = parse_type(p)
		}
	case kind == .Assign:
		advance(p) // `x: = default`, an inferred-type default
		param.default = parse_expr(p)
	case:
		param.type = parse_type(p)
		if allow(p, .Assign) {
			param.default = parse_expr(p)
		}
	}
	param.span = span_to_here(p, start)
	return param, named && !expr_has_error(param.type) && !expr_has_error(param.default)
}

// A procedure returns one type; a parenthesised group is one anonymous record
// type, labelled or not (design.md "One result").
@(private = "file")
parse_results :: proc(p: ^Parser) -> (^Result, bool) {
	if !allow(p, .Arrow) && !take_foreign_arrow(p) {
		return nil, true
	}

	start := current(p)
	item := new(Result, p.allocator)
	if allow(p, .Not) {
		item.diverges = true
		item.span = span_to_here(p, start)
		return item, true
	}
	if at(p, .Lbrace) {
		arrow := p.last
		found_error(p, start, "L0210", "expected a type")
		parse_note(p, NO_SPAN, "a procedure that returns nothing is written without `->` and a result")
		parse_fix(p, "Remove `->`", Text_Edit{Span{p.file, arrow.lo, start.lo}, ""})
		return nil, true
	}
	item.is_inout = allow(p, .Inout)
	item.type = parse_signature_type(p)
	item.span = span_to_here(p, start)
	return item, !expr_has_error(item.type)
}

// `proc() int {`, `proc(): int {`, and `proc() => int {`, where nothing but a body could
// follow the parameters: reported, and read as the `->` it is.
@(private = "file")
take_foreign_arrow :: proc(p: ^Parser) -> bool {
	t := current(p)
	width := 0
	#partial switch t.kind {
	case .Colon:
		if !is_predeclared_type_name(text_of(p, peek_token(p, 1))) { return false }
		width = 1
	case .Assign:
		if !at_fat_arrow(p, t) { return false }
		width = 2
	case .Ident:
		if line_ends_between(p, p.last, t) || is_contextual(p, "where") || is_contextual(p, "capture") { return false }
	case:
		return false
	}
	if type := peek_token(p, width); type.kind != .Ident || peek_token(p, width + 1).kind != .Lbrace {
		return false
	}
	found_error(p, t, "L0211", "the result of a procedure follows `->`: `proc(...) -> %s`", text_of(p, peek_token(p, width)))
	parse_fix(p, "Write `->`", Text_Edit{Span{p.file, p.last.hi, peek_token(p, width).lo}, " -> "})
	advance_by(p, width)
	return true
}

// A type that a body or a block may follow, so that a `proc` in it is a
// `Proc_Type` and nothing after its signature is its own.
@(private = "file")
parse_signature_type :: proc(p: ^Parser) -> Expr {
	outer := p.signature_only
	p.signature_only = true
	defer p.signature_only = outer
	return parse_type(p)
}

// A top-level `where` expression stops before the declaration body.
@(private = "file")
parse_where_clause :: proc(p: ^Parser) -> []Expr {
	// No name can follow a signature, generics, or attributes, so `where`
	// here is the keyword.
	if !contextual_at(p, 0, .Where, "where") {
		return nil
	}
	take_as(p, .Where)

	outer := p.no_composite
	p.no_composite = true
	defer p.no_composite = outer
	return parse_expression_list(p)
}

// `none` is the hint for a list written with no parameter in it.
@(private = "file")
parse_generic_params :: proc(
	p: ^Parser, none := "generic parameters name at least one parameter; a type with none takes no `()`",
) -> ([]Generic_Param, bool) {
	// The edits that mark what `struct(T)`, `struct<T>`, or `struct[T]` names.
	marks := make([dynamic]Text_Edit, context.temp_allocator)
	if (at(p, .Lt) || at(p, .Lbracket)) && peek_token(p, 1).kind == .Ident {
		append(&marks, Text_Edit{span_of(p, current(p)), "("})
		take_as(p, .Lparen)
	} else if !allow(p, .Lparen) {
		return nil, true
	}
	angled := len(marks) > 0
	mark := -1

	params := make([dynamic]Generic_Param, 0, 0, p.allocator)
	bad := false
	for !at(p, .Rparen) && !at(p, .EOF) {
		start := current(p)
		group: Generic_Param

		named, unmarked := true, false
		names := make([dynamic]Name, 0, 0, p.allocator)
		for {
			if t := current(p); t.kind == .Ident {
				if len(marks) == (angled ? 1 : 0) {
					found_error(p, t, "L0240", "a generic parameter is written `$%s: type`", text_of(p, t))
					mark = report_mark(p)
				}
				append(&marks, Text_Edit{start_of(span_of(p, t)), "$"})
				unmarked = true
			} else if _, has_dollar := expect(p, .Dollar, "L0240", "`$` before a generic parameter name"); !has_dollar {
				named = false
				break
			}
			name, ok := expect(p, .Ident, "L0240", "a generic parameter name")
			if !ok {
				named = false
				break
			}
			append(&names, name_of(p, name))
			if !allow(p, .Comma) {
				break
			}
		}
		// Avoid follow-up errors when no name was recognized.
		if !named {
			if !next_element(p, true, "", &bad) {
				break
			}
			continue
		}
		group.names = names[:]
		typed := true
		if unmarked && !at(p, .Colon) {
			append(&marks, Text_Edit{end_of(span_of(p, p.last)), ": type"})
			group.type = new_expr(p, Type_Type, p.last.hi)
		} else {
			_, typed = expect(p, .Colon, "L0240", "`:` and the generic parameter's type")
			group.type = parse_type(p)
		}
		group.span = span_to_here(p, start)
		append(&params, group)

		if angled && (at(p, .Gt) || at(p, .Rbracket)) {
			append(&marks, Text_Edit{span_of(p, current(p)), ")"})
			p.tokens[p.index].kind = .Rparen
		}
		malformed := !typed || expr_has_error(group.type)
		if !next_element(p, malformed, "`,` or `)` after the generic parameter", &bad) {
			break
		}
	}
	// grammar.md "Records": a list that is written holds a parameter.
	if len(params) == 0 && !bad && at(p, .Rparen) {
		parse_error(p, span_of(p, current(p)), "L0240", "found `)`", none)
		bad = true
	}
	if at(p, .Rparen) {
		fix_marked(p, mark, "Write `($T: type)`", ..marks[:])
	}
	_, closed := expect(p, .Rparen, "L0240", "`)` to close the generic parameters")
	return params[:], closed && !bad
}

@(private = "file")
parse_record :: proc(p: ^Parser) -> ^Type_Record {
	keyword := advance(p) // `struct` or `union`

	generics, generics_ok := parse_generic_params(p)
	first := current(p)
	attributes := parse_attributes(p)
	groups := span_to_here(p, first)
	where_clauses := parse_where_clause(p)

	brace, opened := expect(p, .Lbrace, "L0239", "`{` to open the body")

	fields: []Field
	variants: []Variant
	members_ok: bool
	if keyword.kind == .Union {
		variants, members_ok = parse_variant_list(p)
	} else {
		fields, members_ok = parse_field_list(p)
	}
	closed := close_body(p, opened, "L0239", "`}` to close the body")

	e := new_expr(p, Type_Record, keyword.lo)
	e.kind = keyword.kind == .Union ? .Union : .Struct
	e.generic_params = generics
	e.attributes = attributes
	e.move_only = has_attribute(attributes, "move_only")
	e.where_clauses = where_clauses
	e.body_lo = brace.lo
	e.fields = fields
	e.variants = variants
	e.has_error = !opened || !closed || !generics_ok || !members_ok
	if len(attributes) > 0 {
		earlier_spelling_of(p, e).groups = groups
		reject_earlier_spelling(p, groups, span_text(p.c, groups), keyword.kind == .Union ? "union" : "struct")
	}
	return e
}

@(private = "file")
parse_variant_list :: proc(p: ^Parser) -> ([]Variant, bool) {
	variants := make([dynamic]Variant, 0, 0, p.allocator)
	bad := false
	for !at(p, .Rbrace) && !at(p, .EOF) {
		start := current(p)
		entry: Variant
		name, named := expect_member_name(p, "L0239", "a variant name")
		if !named {
			if !next_element(p, true, "", &bad) {
				break
			}
			continue
		}
		entry.name = name_of(p, name)
		// grammar.md "Records": `name` and `name:` are payloadless variants.
		if allow(p, .Colon) && !at(p, .Comma) && !at(p, .Rbrace) && !at(p, .EOF) {
			entry.type = parse_type(p)
		} else if close := at(p, .Lparen) ? matching_offset(p, 0) : -1; close > 0 {
			// `circle(f64)`, and `rect(f64, f64)`, whose fields have no names here.
			open := current(p)
			payload := p.c.sources[p.file].text[open.hi:peek_token(p, close).lo]
			single := close > 1 && strings.index_byte(payload, ',') < 0
			parse_error(p, Span{p.file, open.lo, peek_token(p, close).hi}, "L0253", "no `:` here", "what a variant holds follows `:`: `%s: %s`", entry.name.text, single ? payload : "(x: int, y: int)")
			if single {
				parse_fix(p, "Write `:`", Text_Edit{span_of(p, open), ": "}, Text_Edit{span_of(p, peek_token(p, close)), ""})
			}
			advance_by(p, close + 1)
			entry.type = error_expr(p, Span{p.file, open.lo, p.last.hi})
			bad = true
		}
		entry.span = span_to_here(p, start)
		append(&variants, entry)

		if !next_body_entry(p, expr_has_error(entry.type), "`,` or `}` after the variant", &bad) {
			break
		}
	}
	return variants[:], !bad
}

@(private = "file")
parse_field_list :: proc(p: ^Parser) -> ([]Field, bool) {
	fields := make([dynamic]Field, 0, 0, p.allocator)
	bad := false
	for !at(p, .Rbrace) && !at(p, .EOF) {
		start := current(p)

		field: Field
		field.attributes = parse_attributes(p)
		// `using name: T` once promoted the field's own fields. `using` is an
		// ordinary field name, so this is two names with nothing between them;
		// the error names the removed form, and the field parses as a plain one.
		if is_contextual(p, "using") && member_name_at(p, 1) {
			parse_error(
				p, span_of(p, current(p)), "L0241", "remove `using`",
				"a field does not promote its own fields: declare `%s` as a plain field and select through it",
				text_of(p, peek_token(p, 1)),
			)
			advance(p)
		}

		// One error is enough when no field can begin here.
		if !member_name_at(p, 0) {
			expect_member_name(p, "L0241", "a field name")
			if !next_element(p, true, "", &bad) {
				break
			}
			continue
		}

		typed := true
		if names_type_first(p) {
			name, type := take_type_first(p)
			field.names, field.type, typed = one(p, name), type, false
		} else {
			field.names, _ = parse_name_list(p, "L0241", "a field name", true)
			_, typed = expect(p, .Colon, "L0241", "`:` and the field's type")
			if typed && at(p, .Colon) {
				t := current(p)
				parse_error(p, span_of(p, t), "L0241", "a constant or a procedure", "the body of a `struct` holds only its fields")
				parse_note(p, NO_SPAN, "methods and constants go in an `impl` block of the type: `impl Name {{ ... }}`")
				bad = true
				advance(p)
				parse_constant_value(p)
				if !allow(p, .Comma) { allow(p, .Semicolon) }
				continue
			}
			field.type = parse_type(p)
		}
		field.span = span_to_here(p, start)
		append(&fields, field)
		if typed && at(p, .Assign) && !expr_has_error(field.type) {
			t := current(p)
			parse_error(p, span_of(p, t), "L0253", "a value", "a field has no default value")
			parse_note(p, NO_SPAN, "a literal that leaves the field out gives it its type's zero value; for another, declare a procedure in the type's `impl` that returns the literal")
			bad = true
			advance(p)
			parse_expr(p)
		}

		malformed := !typed || expr_has_error(field.type)
		if !next_body_entry(p, malformed, "`,` or `}` after the field", &bad) {
			break
		}
	}
	return fields[:], !bad
}

@(private = "file")
parse_enum :: proc(p: ^Parser) -> Expr {
	lo := advance(p).lo // `enum`

	backing: Expr
	if !at(p, .Lbrace) {
		backing = parse_type(p)
	}
	_, opened := expect(p, .Lbrace, "L0239", "`{` to open the enum body")

	fields := make([dynamic]Enum_Field, 0, 0, p.allocator)
	bad := false
	for !at(p, .Rbrace) && !at(p, .EOF) {
		start := current(p)
		field: Enum_Field
		name, ok := expect_member_name(p, "L0241", "an enum member name")
		if ok {
			field.name = name_of(p, name)
		} else {
			// No member takes attributes, yet `next_body_entry` reads an `@` as an
			// entry's start and would leave it there forever.
			allow(p, .At)
		}
		if follows := peek_token(p, 1).kind; ok && at(p, .Colon) && follows != .Colon && follows != .Assign {
			parse_error(p, span_of(p, current(p)), "L0253", "written `=`", "the value of an enum member follows `=`: `%s = value`", text_of(p, name))
			parse_fix(p, "Write `=`", Text_Edit{Span{p.file, p.last.hi, current(p).hi}, " ="})
			p.tokens[p.index].kind = .Assign
			bad = true
		}
		if allow(p, .Assign) {
			field.value = parse_expr(p)
		}
		field.span = span_to_here(p, start)
		append(&fields, field)

		malformed := !ok || expr_has_error(field.value)
		if !next_body_entry(p, malformed, "`,` or `}` after the enum member", &bad) {
			break
		}
	}
	closed := close_body(p, opened, "L0239", "`}` to close the enum body")

	e := new_expr(p, Type_Enum, lo)
	e.backing = backing
	e.fields = fields[:]
	e.has_error = !opened || !closed || bad || expr_has_error(backing)
	return e
}

@(private = "file")
parse_interface :: proc(p: ^Parser) -> Expr {
	lo := advance(p).lo // `interface`

	// grammar.md "Interfaces": the list is required, and its first parameter is
	// the subject.
	SUBJECT :: "an interface declares its subject as a generic parameter, as in `interface($Self: type)`"
	if !at(p, .Lparen) {
		t := current(p)
		found_error(p, t, "L0240", SUBJECT)
	}
	generics, generics_ok := parse_generic_params(p, SUBJECT)
	where_clauses := parse_where_clause(p)
	_, opened := expect(p, .Lbrace, "L0239", "`{` to open the interface body")

	requirements := make([dynamic]Requirement, 0, 0, p.allocator)
	bad := false
	for !at(p, .Rbrace) && !at(p, .EOF) {
		before := p.index
		requirement, ok := parse_requirement(p)
		append(&requirements, requirement)
		bad = bad || !ok
		if p.index == before {
			advance(p) // requirements end in `;`, so force progress
		}
	}
	closed := close_body(p, opened, "L0239", "`}` to close the interface body")

	e := new_expr(p, Type_Interface, lo)
	e.generic_params = generics
	e.where_clauses = where_clauses
	e.requirements = requirements[:]
	e.has_error = !opened || !closed || !generics_ok || bad
	return e
}

// Lookahead distinguishes contextual `slot` and binding lists from expressions.
@(private = "file")
parse_requirement :: proc(p: ^Parser) -> (Requirement, bool) {
	start := current(p)
	requirement: Requirement

	bindings_ok := true
	if is_contextual(p, "slot") &&
	   member_name_at(p, 1) &&
	   peek_token(p, 2).kind == .Colon &&
	   peek_token(p, 3).kind == .Proc {
		advance(p) // `slot`
		requirement.kind = .Slot
		requirement.name = name_of(p, take_as(p, .Ident))
		advance(p) // `:`
		requirement.slot_type = parse_type(p)
	} else {
		if at(p, .Lparen) &&
		   peek_token(p, 1).kind == .Ident &&
		   (peek_token(p, 2).kind == .Comma || peek_token(p, 2).kind == .Colon) {
			requirement.bindings, bindings_ok = parse_bindings(p)
		}
		requirement.expr = parse_expr(p)
		if allow(p, .Arrow) {
			requirement.result_inout = allow(p, .Inout)
			requirement.result = parse_type(p)
		}
	}
	_, terminated := expect(p, .Semicolon, "L0242", "`;` after the requirement")
	if named, is_name := requirement.expr.(^Expr_Ident); !terminated && is_name && at(p, .Colon) {
		parse_note(p, NO_SPAN, "a method that a `dyn` view calls is written `slot %s: proc(self) -> Result;`", named.name)
	}
	if !terminated {
		sync_to_statement(p) // to the next `;`, or the body's `}`
	}
	requirement.span = span_to_here(p, start)
	result_ok := true
	if len(requirement.bindings) > 0 && requirement.result == nil && bindings_ok {
		parse_error(
			p, requirement.span, "L0255", "a binding list with no result",
			"a requirement with bindings needs a result: write `-> Type`, or `-> _` to require only that it compiles",
		)
		result_ok = false
	}
	ok :=
		bindings_ok &&
		result_ok &&
		terminated &&
		!expr_has_error(requirement.slot_type) &&
		!expr_has_error(requirement.expr) &&
		!expr_has_error(requirement.result)
	return requirement, ok
}

@(private = "file")
parse_bindings :: proc(p: ^Parser) -> ([]Binding_Group, bool) {
	advance(p) // `(`

	groups := make([dynamic]Binding_Group, 0, 0, p.allocator)
	bad := false
	for !at(p, .Rparen) && !at(p, .EOF) {
		start := current(p)
		group: Binding_Group

		names, named := parse_name_list(p, "L0242", "a binding name", false)
		// Avoid follow-up errors when no name was recognized.
		if !named {
			if !next_element(p, true, "", &bad) {
				break
			}
			continue
		}
		group.names = names
		_, typed := expect(p, .Colon, "L0242", "`:` and the binding's type")
		group.is_inout = allow(p, .Inout)
		group.type = parse_type(p)
		group.span = span_to_here(p, start)
		append(&groups, group)

		malformed := !typed || expr_has_error(group.type)
		if !next_element(p, malformed, "`,` or `)` after the binding group", &bad) {
			break
		}
	}
	_, closed := expect(p, .Rparen, "L0242", "`)` to close the bindings")
	return groups[:], closed && !bad
}

// grammar.md "Resolved ambiguities": `operator(+)` is never a call, since no
// operator symbol is an expression by itself.
@(private = "file")
starts_operator :: proc(p: ^Parser) -> bool {
	if !contextual_at(p, 0, .Operator, "operator") || peek_token(p, 1).kind != .Lparen {
		return false
	}
	offset := 2
	if peek_token(p, offset).kind == .Lbracket {
		offset += 1
		if peek_token(p, offset).kind == .Colon {
			offset += 1
		}
		if peek_token(p, offset).kind != .Rbracket {
			return false
		}
		offset += 1
		if peek_token(p, offset).kind == .Assign {
			offset += 1
		}
	} else if is_operator_symbol(peek_token(p, offset).kind) {
		offset += 1
	} else {
		return false
	}
	return peek_token(p, offset).kind == .Rparen
}

// `hook(drop)` alone is a call; the `proc` after it makes the hook.
@(private = "file")
starts_hook :: proc(p: ^Parser) -> bool {
	return contextual_at(p, 0, .Hook, "hook") &&
	       peek_token(p, 1).kind == .Lparen &&
	       peek_token(p, 2).kind == .Ident &&
	       peek_token(p, 3).kind == .Rparen &&
	       peek_token(p, 4).kind == .Proc
}

@(private = "file")
parse_operator :: proc(p: ^Parser) -> Expr {
	lo := take_as(p, .Operator).lo

	advance(p) // `(`
	symbol, symbol_span := parse_operator_symbol(p)
	_, closed := expect(p, .Rparen, "L0243", "`)` after the operator symbol")

	value: Expr
	if at(p, .Proc) {
		value = parse_proc(p)
		// A bare signature is a `Proc_Type`, which declares no operator at all.
		if signature, bare := value.(^Type_Proc); bare && !signature.has_error {
			parse_error(
				p, signature.span, "L0243", "a procedure type",
				"an operator needs a procedure body, a procedure group, or `---`",
			)
			signature.has_error = true
		}
	} else {
		t := current(p)
		found_error(p, t, "L0243", "expected a procedure or procedure group for this operator")
		value = error_expr(p, span_of(p, t))
	}

	e := new_expr(p, Expr_Operator, lo)
	e.symbol = symbol
	e.symbol_span = symbol_span
	e.value = value
	e.has_error = !closed || expr_has_error(value)
	return e
}

// Entered through `starts_hook`, which has seen the role and the `proc`.
@(private = "file")
parse_hook :: proc(p: ^Parser) -> Expr {
	lo := take_as(p, .Hook).lo
	advance(p) // `(`
	role_token := advance(p)
	role := Hook_Kind.None
	role_text := text_of(p, role_token)
	role_span := span_of(p, role_token)
	switch role_text {
	case "convert": role = .Convert
	case "copy":    role = .Copy
	case "drop":    role = .Drop
	case:
		parse_error(p, role_span, "L0243", fmt_found(p, role_token), "expected one of `convert`, `copy`, or `drop`")
	}
	advance(p) // `)`
	value := parse_proc(p)
	// grammar.md "Procedures": a hook is one procedure, with a body or `---`.
	if !is_proc_literal(value) && !expr_has_error(value) {
		_, is_group := value.(^Expr_Proc_Group)
		parse_error(
			p, expr_span(value), "L0243", is_group ? "a procedure group" : "a procedure type",
			"a hook needs a procedure body or `---`",
		)
		expr_base(value).has_error = true
	}

	e := new_expr(p, Expr_Operator, lo)
	e.symbol = role_text
	e.symbol_span = role_span
	e.hook = role
	e.value = value
	e.has_error = role == .None || expr_has_error(value)
	return e
}

// Multi-token index operators are stored in canonical form.
@(private = "file")
parse_operator_symbol :: proc(p: ^Parser) -> (string, Span) {
	start := current(p)
	if allow(p, .Lbracket) {
		if allow(p, .Colon) {
			expect(p, .Rbracket, "L0243", "`]` to close `[:]`")
			return "[:]", span_to_here(p, start)
		}
		expect(p, .Rbracket, "L0243", "`]` to close `[]`")
		if allow(p, .Assign) {
			return "[]=", span_to_here(p, start)
		}
		return "[]", span_to_here(p, start)
	}

	if is_operator_symbol(current(p).kind) {
		symbol := advance(p)
		return text_of(p, symbol), span_of(p, symbol)
	}

	found_error(p, start, "L0243", "expected an operator symbol")
	return "", span_of(p, start)
}

@(private = "file")
is_operator_symbol :: proc(kind: Token_Kind) -> bool {
	// Every compound assignment, as the lexer pairs it with its operator.
	if compound_operator(kind) != .EOF {
		return true
	}
	#partial switch kind {
	case .Plus, .Minus, .Star, .Plus_Wrap, .Minus_Wrap, .Star_Wrap, .Slash, .Percent:
		return true
	case .Pipe, .Tilde, .Amp, .Amp_Tilde, .Shl, .Shr:
		return true
	case .Eq_Eq, .Not_Eq, .Lt, .Lt_Eq, .Gt, .Gt_Eq, .Not, .In:
		return true
	}
	return false
}
