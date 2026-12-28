// Completion and signature help, answered while code is being written. Both
// read the snapshot of the document's current text, which is often unfinished:
// the compiler still checks a statement it could not parse to the end, so the
// operand of `value.` or the callee of `call(first, ` keeps its recorded
// meaning (compiler-architecture.md "Language server").
package lsp

import "core:fmt"
import "core:strings"

import lokec "../src"

// LSP `CompletionItemKind` values.
Completion_Kind :: enum {
	Method = 2, Function = 3, Field = 5, Variable = 6, Class = 7, Interface = 8,
	Module = 9, Value = 12, Enum = 13, Keyword = 14, Enum_Member = 20,
	Constant = 21, Struct = 22,
}

// The kind as the client can show it: the kinds after `Reference` have an
// older equivalent for clients that do not list them.
@(private = "file")
completion_client_kind :: proc(s: ^Server, kind: Completion_Kind) -> int {
	if int(kind) in s.completion_kinds { return int(kind) }
	#partial switch kind {
	case .Enum_Member, .Constant: return int(Completion_Kind.Value)
	case .Struct:                 return int(Completion_Kind.Class)
	}
	return int(kind)
}

@(private = "file")
Completion_Item :: struct {
	label:  string,
	kind:   Completion_Kind,
	detail: string,
	symbol: lokec.Symbol_Handle, // for documentation; zero for a keyword or variant
}

EMPTY_COMPLETION :: `{"isIncomplete":false,"items":[]}`

// After `operand.`, what the operand's recorded type or package offers.
// Elsewhere, every binding an unqualified name could reach there, innermost
// first, then the keywords. Nothing inside a comment or literal, and nothing
// after a `.` whose operand, or the type its place expects, is unknown.
completion :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, text: string, position: Position) -> string {
	offset := u32(position_to_offset(text, position, s.utf8_positions))
	comments := make([dynamic]lokec.Span, context.temp_allocator)
	tokens := lokec.lex_text(text, &comments)
	defer delete(tokens)
	if inside_comment_or_literal(text, tokens, comments[:], offset) { return EMPTY_COMPLETION }
	start := offset
	for start > 0 && lokec.is_ident_part(text[start - 1]) { start -= 1 }
	before := -1
	for token, index in tokens {
		if token.hi > start { break }
		before = index
	}
	items: []Completion_Item
	found: bool
	if before >= 0 && tokens[before].kind == .Period {
		if before > 0 && ends_operand(tokens[before - 1].kind) {
			items, found = member_items(session, snapshot, file, text, tokens[before - 1])
		} else {
			items, found = bare_member_items(session, snapshot, file, tokens[before])
		}
	} else {
		items, found = scope_items(session, snapshot, file, start)
	}
	if !found { return EMPTY_COMPLETION }
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"isIncomplete":false,"items":[`)
	for item, index in items {
		if index > 0 { strings.write_byte(&b, ',') }
		strings.write_string(&b, `{"label":`)
		write_json_string(&b, item.label)
		fmt.sbprintf(&b, `,"kind":%d,"sortText":"%05d"`, completion_client_kind(s, item.kind), index)
		if item.detail != "" {
			strings.write_string(&b, `,"detail":`)
			write_json_string(&b, item.detail)
		}
		if documentation, documented := lokec.query_documentation(session, item.symbol, context.temp_allocator); documented {
			if s.markdown_completion {
				strings.write_string(&b, `,"documentation":{"kind":"markdown","value":`)
				write_json_string(&b, documentation)
				strings.write_byte(&b, '}')
			} else {
				strings.write_string(&b, `,"documentation":`)
				write_json_string(&b, documentation)
			}
		}
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

// What the operand ending in the token `last` offers after a `.`. An unfinished
// type, as in `x: strings.`, records nothing of the package it names, which is then
// found by its name.
@(private = "file")
member_items :: proc(session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, text: string, last: lokec.Token) -> (items: []Completion_Item, found: bool) {
	operand, recorded := lokec.query_at(session, snapshot, file, last.hi - 1)
	if !recorded {
		if last.kind != .Ident { return }
		named := lokec.query_visible(session, snapshot, file, last.lo, text[last.lo:last.hi], context.temp_allocator) or_return
		if len(named) == 0 { return }
		symbol := lokec.query_symbol(session, named[0]) or_return
		if symbol.kind != .Package_Alias { return }
		operand = {location = symbol.definition, symbol = symbol.handle}
	}
	return listed_members(session, operand, file, false)
}

// What a `.` with no operand offers: the enum members or union variants of the type
// its place expects.
@(private = "file")
bare_member_items :: proc(session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, period: lokec.Token) -> (items: []Completion_Item, found: bool) {
	expected := lokec.query_at(session, snapshot, file, period.lo) or_return
	if expected.location.span.lo != period.lo { return }
	expected.type_value = true
	return listed_members(session, expected, file, true)
}

@(private = "file")
listed_members :: proc(session: ^lokec.Compilation_Session, operand: lokec.Query_Position, file: u32, alternatives_only: bool) -> (items: []Completion_Item, found: bool) {
	members := lokec.query_members(session, operand, file, context.temp_allocator) or_return
	list := make([dynamic]Completion_Item, context.temp_allocator)
	for member in members {
		if alternatives_only && !member.variant {
			symbol := lokec.query_symbol(session, member.symbol) or_continue
			if symbol.kind != .Enum_Member { continue }
		}
		item := Completion_Item{label = member.name, kind = .Enum_Member}
		if member.variant {
			item.symbol = member.symbol
			if type, typed := lokec.query_type(session, member.type); typed { item.detail = type.name }
		} else if member.signature != "" {
			item.kind, item.detail = .Method, member.signature
		} else if symbol, known := lokec.query_symbol(session, member.symbol); known {
			item.kind, item.detail, item.symbol = completion_kind(session, symbol, member = true), symbol_detail(session, symbol), member.symbol
		}
		append(&list, item)
	}
	return list[:], true
}

// Every binding an unqualified name reaches at the offset, then the keywords.
@(private = "file")
scope_items :: proc(session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file, offset: u32) -> (items: []Completion_Item, found: bool) {
	visible := lokec.query_visible(session, snapshot, file, offset, allocator = context.temp_allocator) or_return
	list := make([dynamic]Completion_Item, context.temp_allocator)
	for handle in visible {
		symbol, known := lokec.query_symbol(session, handle)
		if !known { continue }
		append(&list, Completion_Item{symbol.name, completion_kind(session, symbol, member = false), symbol_detail(session, symbol), handle})
	}
	for keyword in lokec.keyword_table {
		append(&list, Completion_Item{label = keyword.text, kind = .Keyword})
	}
	return list[:], true
}

// A token that can end the operand of a selector.
ends_operand :: proc(kind: lokec.Token_Kind) -> bool {
	#partial switch kind {
	case .Ident, .Rparen, .Rbracket, .Rbrace, .Caret, .String, .Raw_String: return true
	}
	return false
}

@(private = "file")
completion_kind :: proc(session: ^lokec.Compilation_Session, symbol: lokec.Query_Symbol, member: bool) -> Completion_Kind {
	#partial switch symbol.kind {
	case .Proc, .Proc_Group: return member ? .Method : .Function
	case .Builtin:           return .Function
	case .Var, .Parameter:   return .Variable
	case .Const:             return .Constant
	case .Field:             return .Field
	case .Enum_Member:       return .Enum_Member
	case .Package_Alias:     return .Module
	case .Type:
		type, _ := lokec.query_type(session, symbol.type)
		#partial switch type.kind {
		case .Struct:    return .Struct
		case .Enum:      return .Enum
		case .Interface: return .Interface
		}
	}
	return .Class
}

// A procedure's signature on one line, or the recorded type of anything with
// a value.
symbol_detail :: proc(session: ^lokec.Compilation_Session, symbol: lokec.Query_Symbol) -> string {
	#partial switch symbol.kind {
	case .Proc, .Proc_Group:
		if signatures, found := lokec.query_signatures(session, symbol.handle); found {
			return one_line(signatures[0].text)
		}
	case .Var, .Const, .Field, .Parameter, .Enum_Member:
		if type, found := lokec.query_type(session, symbol.type); found { return type.name }
	case .Package_Alias:
		return "package"
	}
	return ""
}

// A signature written over several lines, on one: space and comments between
// tokens become one space, none after `(` or before `)`, and a trailing comma
// goes. Literals keep their text.
@(private = "file")
one_line :: proc(text: string) -> string {
	tokens := lokec.lex_text(text)
	defer delete(tokens)
	b := strings.builder_make(context.temp_allocator)
	for token, index in tokens {
		if token.kind == .EOF { break }
		if token.kind == .Comma && index + 1 < len(tokens) && tokens[index + 1].kind == .Rparen { continue }
		if index > 0 {
			before := tokens[index - 1]
			if before.hi < token.lo && before.kind != .Lparen && token.kind != .Rparen { strings.write_byte(&b, ' ') }
		}
		strings.write_string(&b, text[token.lo:token.hi])
	}
	return strings.to_string(b)
}

// The signatures of the call whose argument list holds the cursor: the
// innermost bracket still open before it must be that call's `(`, and the name
// before it must be a procedure or group the snapshot recorded. The active
// parameter counts the commas written so far, or follows a named argument; a
// method call's receiver is not one of them.
signature_help :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, text: string, position: Position) -> string {
	offset := u32(position_to_offset(text, position, s.utf8_positions))
	comments := make([dynamic]lokec.Span, context.temp_allocator)
	tokens := lokec.lex_text(text, &comments)
	defer delete(tokens)
	if inside_comment_or_literal(text, tokens, comments[:], offset) { return "null" }
	paren, in_call := open_call(tokens, offset)
	if !in_call || paren == 0 || tokens[paren - 1].kind != .Ident { return "null" }
	callee, found := lokec.query_at(session, snapshot, file, tokens[paren - 1].lo)
	if !found { return "null" }
	symbol, known := lokec.query_symbol(session, callee.symbol)
	if !known || (symbol.kind != .Proc && symbol.kind != .Proc_Group && symbol.kind != .Builtin) { return "null" }
	signatures, signed := lokec.query_signatures(session, callee.symbol)
	if !signed { return "null" }

	// The commas at the call's own depth before the cursor, and where the
	// argument after the last of them starts.
	active, argument, depth := 0, paren + 1, 0
	for index in paren + 1 ..< len(tokens) {
		token := tokens[index]
		if token.lo >= offset { break }
		#partial switch token.kind {
		case .Lparen, .Lbracket, .Lbrace: depth += 1
		case .Rparen, .Rbracket, .Rbrace: depth -= 1
		case .Comma:
			if depth == 0 { active, argument = active + 1, index + 1 }
		}
	}
	named := ""
	if argument + 1 < len(tokens) && tokens[argument].kind == .Ident && tokens[argument + 1].kind == .Assign && tokens[argument + 1].lo < offset {
		named = text[tokens[argument].lo:tokens[argument].hi]
	}
	// `value.method(` supplies `self` before the parentheses.
	receiver := false
	if paren >= 3 && tokens[paren - 2].kind == .Period && ends_operand(tokens[paren - 3].kind) {
		if operand, typed := lokec.query_at(session, snapshot, file, tokens[paren - 3].hi - 1); typed && !operand.type_value {
			alias, _ := lokec.query_symbol(session, operand.symbol)
			receiver = alias.kind != .Package_Alias
		}
	}

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"signatures":[`)
	chosen, chosen_parameter := -1, 0
	for signature, index in signatures {
		name := symbol.name
		if member, member_found := lokec.query_symbol(session, signature.symbol); member_found { name = member.name }
		label := fmt.tprintf("%s :: %s", name, signature.text)
		parameter := active
		if receiver && len(signature.parameters) > 0 && signature.parameters[0] == "self" { parameter += 1 }
		if named != "" {
			parameter = -1
			for candidate, slot in signature.parameters { if candidate == named { parameter = slot } }
		}
		if chosen < 0 && parameter >= 0 && parameter < len(signature.parameters) { chosen, chosen_parameter = index, parameter }
		if index > 0 { strings.write_byte(&b, ',') }
		strings.write_string(&b, `{"label":`)
		write_json_string(&b, label)
		if documentation, documented := lokec.query_documentation(session, signature.symbol, context.temp_allocator); documented {
			strings.write_string(&b, `,"documentation":`)
			write_json_string(&b, documentation)
		}
		strings.write_string(&b, `,"parameters":[`)
		write_parameter_labels(s, &b, label, signature.parameters)
		fmt.sbprintf(&b, `],"activeParameter":%d}}`, max(parameter, 0))
	}
	fmt.sbprintf(&b, `],"activeSignature":%d,"activeParameter":%d}}`, max(chosen, 0), chosen_parameter)
	return strings.to_string(b)
}

// The `(` of the innermost bracket still open before the offset, when that
// bracket is a parenthesis.
@(private = "file")
open_call :: proc(tokens: []lokec.Token, offset: u32) -> (int, bool) {
	open := make([dynamic]int, context.temp_allocator)
	for token, index in tokens {
		if token.lo >= offset { break }
		#partial switch token.kind {
		case .Lparen, .Lbracket, .Lbrace: append(&open, index)
		case .Rparen, .Rbracket, .Rbrace: if len(open) > 0 { pop(&open) }
		}
	}
	if len(open) == 0 || tokens[open[len(open) - 1]].kind != .Lparen { return 0, false }
	return open[len(open) - 1], true
}

// Each parameter as its name's place in the label, found in order among the
// names inside the label's outer parentheses; a client without offsets gets
// the name itself. grammar.md "Procedures": a parameter's names come before
// its `:`, and its type and default after it, so a type spelled like a later
// parameter is never taken for that name. Label offsets count UTF-16 units
// whatever position encoding was negotiated, as the protocol defines them.
@(private = "file")
write_parameter_labels :: proc(s: ^Server, b: ^strings.Builder, label: string, parameters: []string) {
	if !s.label_offsets {
		for parameter, index in parameters {
			if index > 0 { strings.write_byte(b, ',') }
			write_parameter_name(b, parameter)
		}
		return
	}
	tokens := lokec.lex_text(label)
	defer delete(tokens)
	next, depth, names := 0, 0, true
	for parameter, index in parameters {
		if index > 0 { strings.write_byte(b, ',') }
		lo, hi := -1, -1
		for next < len(tokens) && lo < 0 {
			token := tokens[next]
			next += 1
			#partial switch token.kind {
			case .Lparen, .Lbracket, .Lbrace:
				depth += 1
				if depth == 1 { names = true }
			case .Rparen, .Rbracket, .Rbrace: depth -= 1
			case .Colon: if depth == 1 { names = false }
			case .Comma: if depth == 1 { names = true }
			case .Ident:
				if depth == 1 && names && label[token.lo:token.hi] == parameter { lo, hi = int(token.lo), int(token.hi) }
			}
		}
		if lo >= 0 {
			fmt.sbprintf(b, `{{"label":[%d,%d]}}`, utf16_length(label[:lo]), utf16_length(label[:hi]))
		} else {
			write_parameter_name(b, parameter)
		}
	}
}

@(private = "file")
write_parameter_name :: proc(b: ^strings.Builder, name: string) {
	strings.write_string(b, `{"label":`)
	write_json_string(b, name)
	strings.write_byte(b, '}')
}

// Whether the token is a string or rune literal, and whether it is one the
// text never closes.
@(private = "file")
literal_token :: proc(text: string, token: lokec.Token) -> (literal, open_ended: bool) {
	#partial switch token.kind {
	case .String, .Raw_String, .Rune: return true, false
	case .Error:
	case: return false, false
	}
	written := text[token.lo:token.hi]
	if written == "" || (written[0] != '"' && written[0] != '`' && written[0] != '\'') { return false, false }
	quote := written[0]
	if len(written) < 2 || written[len(written) - 1] != quote { return true, true }
	// A backslash escapes the quote after it, except in a raw string.
	escapes := 0
	for i := len(written) - 2; i > 0 && written[i] == '\\' && quote != '`'; i -= 1 { escapes += 1 }
	return true, escapes % 2 == 1
}

// Whether the offset falls inside a string or rune literal, or a comment as
// the lexer found it, nesting included. A literal the lexer rejected, for an
// invalid escape or a missing close, is still one. The end of a `//` comment,
// and of a literal or block comment the text never closes, is still inside it.
@(private = "file")
inside_comment_or_literal :: proc(text: string, tokens: []lokec.Token, comments: []lokec.Span, offset: u32) -> bool {
	for token in tokens {
		if token.lo >= offset || token.kind == .EOF { break }
		literal, open_ended := literal_token(text, token)
		if offset < token.hi { return literal }
		if offset == token.hi && open_ended { return true }
	}
	for comment in comments {
		if comment.lo >= offset { break }
		written := text[comment.lo:comment.hi]
		open_ended := strings.has_prefix(written, "//") || !strings.has_suffix(written, "*/")
		if offset < comment.hi || (offset == comment.hi && open_ended) { return true }
	}
	return false
}
