// Lexer for grammar.md "Lexical structure". Invalid input becomes an Error
// token so parsing can continue.
package lokec

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

Token_Kind :: enum {
	EOF,
	Error,

	// literals and names
	Ident,
	Int,
	Float,
	String,
	Raw_String,
	Rune,

	// Keywords, reserved in every position. `reserved_keyword` and `any_keyword`
	// read these ranges, so a new one goes inside its range, with a row in
	// `keyword_table`.
	Break,
	Case,
	Continue,
	Default,
	Defer,
	Distinct,
	Dyn,
	Else,
	Enum,
	Errdefer,
	For,
	Foreach,
	Foreign,
	If,
	Impl,
	Import,
	In,
	Inout,
	Interface,
	Map,
	Move,
	Mut,
	Or_Else,
	Or_Return,
	Package,
	Proc,
	Return,
	Static,
	Struct,
	Switch,
	Thread_Local,
	Type,
	Union,
	When,

	// Contextual keywords (grammar.md "Keywords"). The lexer produces them as
	// `Ident`; the parser retags one it reads as the keyword, so a tool laying
	// out the parsed tokens sees the keyword.
	Dynamic,
	Hook,
	Operator,
	Parallel,
	Spawn,
	Via,
	Where,

	// `move_only` is a name. The parser retags it directly before `struct`, where
	// it is the earlier spelling of `@(move_only)`.
	Move_Only,

	// operators and punctuation
	Plus,
	Minus,
	Star,
	Plus_Wrap,
	Minus_Wrap,
	Star_Wrap,
	Slash,
	Percent,
	Amp,
	Amp_Tilde,
	Pipe,
	Tilde,
	Shl,
	Shr,
	And_And,
	Or_Or,
	Not,
	Eq_Eq,
	Not_Eq,
	Lt,
	Lt_Eq,
	Gt,
	Gt_Eq,
	Assign,
	Plus_Eq,
	Minus_Eq,
	Star_Eq,
	Plus_Wrap_Eq,
	Minus_Wrap_Eq,
	Star_Wrap_Eq,
	Slash_Eq,
	Percent_Eq,
	Pipe_Eq,
	Tilde_Eq,
	Amp_Eq,
	Amp_Tilde_Eq,
	Shl_Eq,
	Shr_Eq,
	Colon,
	Semicolon,
	Comma,
	Period,
	Range,
	Range_Incl,
	Range_Excl,
	Arrow,
	Uninit,
	Question,
	Dollar,
	Caret,
	At,
	Lparen,
	Rparen,
	Lbracket,
	Rbracket,
	Lbrace,
	Rbrace,
}

Token :: struct {
	kind: Token_Kind,
	lo:   u32,
	hi:   u32,
}

// Without a Compiler the lexer is silent: what it would report goes unsaid.
@(private = "file")
Lexer :: struct {
	c:        ^Compiler,
	file:     u32,
	src:      string,
	pos:      u32,
	comments: ^[dynamic]Span, // where each comment's span goes, if anywhere
	unclosed: bool, // the last string literal ran on into the next line
	in_comment: bool, // the text ended inside a block comment
}

lex :: proc(c: ^Compiler, file: u32) -> []Token {
	clear(&c.sources[file].comments)
	l := Lexer {
		c        = c,
		file     = file,
		src      = c.sources[file].text,
		comments = &c.sources[file].comments,
	}
	reject_lone_carriage_returns(&l)
	return lex_all(&l)
}

// The tokens of a text no file holds, comments left out, their spans appended
// to `comments` when it is given. What the lexer would report goes unsaid.
lex_text :: proc(text: string, comments: ^[dynamic]Span = nil) -> []Token {
	l := Lexer {
		src      = text,
		comments = comments,
	}
	return lex_all(&l)
}

@(private = "file")
lex_all :: proc(l: ^Lexer) -> []Token {
	tokens := make([dynamic]Token)
	for {
		t := next_token(l)
		append(&tokens, t)
		if t.kind == .EOF {
			break
		}
	}
	return tokens[:]
}

@(private = "file")
lex_error :: proc(l: ^Lexer, span: Span, code, format: string, args: ..any) {
	if l.c != nil {
		errorf(l.c, span, code, format, ..args)
	}
}

// Adds to what `lex_error` just reported.
@(private = "file")
lex_note :: proc(l: ^Lexer, format: string, args: ..any) {
	if l.c != nil {
		add_notef(l.c, NO_SPAN, format, ..args)
	}
}

// Attaches a correction to it.
@(private = "file")
lex_fix :: proc(l: ^Lexer, lo, hi: u32, text: string) {
	if l.c != nil {
		fix_with(l.c, Span{file = l.file, lo = lo, hi = hi}, text)
	}
}

@(private = "file")
note_comment :: proc(l: ^Lexer, span: Span) {
	if l.comments != nil {
		append(l.comments, span)
	}
}

// grammar.md "Whitespace and comments": a carriage return only ever begins a
// `\r\n`. Checked over the whole text, comments and literals included, so that
// every line table, which only `\n` ends, agrees with an editor's. The first
// is reported: a file that has one usually ends every line that way.
@(private = "file")
reject_lone_carriage_returns :: proc(l: ^Lexer) {
	for i := 0; i < len(l.src); i += 1 {
		if l.src[i] == '\r' && (i + 1 == len(l.src) || l.src[i + 1] != '\n') {
			lex_error(
				l,
				Span{file = l.file, lo = u32(i), hi = u32(i + 1)},
				"L0115",
				"a carriage return must be followed by a newline",
			)
			return
		}
	}
}

@(private = "file")
at_end :: proc(l: ^Lexer) -> bool {
	return int(l.pos) >= len(l.src)
}

@(private = "file")
peek :: proc(l: ^Lexer, offset: u32 = 0) -> u8 {
	i := int(l.pos + offset)
	return i < len(l.src) ? l.src[i] : 0
}

@(private = "file")
matches :: proc(l: ^Lexer, text: string) -> bool {
	return strings.has_prefix(l.src[l.pos:], text)
}

@(private = "file")
span_from :: proc(l: ^Lexer, lo: u32) -> Span {
	return Span{file = l.file, lo = lo, hi = l.pos}
}

@(private = "file")
is_digit :: proc(ch: u8) -> bool {return ch >= '0' && ch <= '9'}

// A digit's value in any base up to 16; anything else is larger than every radix.
digit_value :: proc(ch: u8) -> int {
	switch ch {
	case '0' ..= '9':
		return int(ch - '0')
	case 'a' ..= 'f':
		return int(ch - 'a') + 10
	case 'A' ..= 'F':
		return int(ch - 'A') + 10
	}
	return 99
}

@(private = "file")
is_ident_start :: proc(ch: u8) -> bool {
	return ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
}

is_ident_part :: proc(ch: u8) -> bool {
	return is_ident_start(ch) || is_digit(ch)
}

// Whether `text` is spelled as a name, keyword or not.
identifier_spelling :: proc(text: string) -> bool {
	if text == "" || !is_ident_start(text[0]) { return false }
	for i in 1 ..< len(text) {
		if !is_ident_part(text[i]) { return false }
	}
	return true
}

@(private = "file")
at_literal_end :: proc(l: ^Lexer) -> bool {
	return at_end(l) || peek(l) == '\n' || peek(l) == '\r'
}

@(private = "file")
skip_ident_tail :: proc(l: ^Lexer) {
	for is_ident_part(peek(l)) {
		l.pos += 1
	}
}

@(private = "file")
skip_trivia :: proc(l: ^Lexer) {
	for !at_end(l) {
		switch peek(l) {
		case ' ', '\t', '\r', '\n':
			l.pos += 1
		case '/':
			lo := l.pos
			if peek(l, 1) == '/' {
				for !at_end(l) && peek(l) != '\n' {
					l.pos += 1
				}
				hi := l.pos
				if l.src[hi - 1] == '\r' {
					hi -= 1
				}
				note_comment(l, Span{file = l.file, lo = lo, hi = hi})
			} else if peek(l, 1) == '*' {
				block_comment(l)
				note_comment(l, span_from(l, lo))
			} else {
				return
			}
		case '#':
			if !foreign_line(l) {
				return
			}
		case 0x80 ..= 0xff:
			if !stray_space(l) {
				return
			}
		case:
			return
		}
	}
}

// `# text` and `#include <stdio.h>`, lines of other languages that hold no Loke. Each is
// reported and skipped whole, so that what it says is not read as tokens.
@(private = "file")
foreign_line :: proc(l: ^Lexer) -> bool {
	lo, end := l.pos, l.pos
	for int(end) < len(l.src) && l.src[end] != '\n' && l.src[end] != '\r' {
		end += 1
	}
	l.pos += 1
	skip_ident_tail(l)
	word := l.src[lo + 1:l.pos]
	hint := ""
	switch word {
	case "":
		if next := peek(l); next != ' ' && next != '\t' && next != '!' && next != '#' && !at_literal_end(l) {
			l.pos = lo
			return false
		}
		hint = "a comment is written `// ...`, or `/* ... */`"
	case "include":
		hint = "a package is imported by its path: `import \"core:fmt\";`"
	case "define":
		hint = "a constant is declared `NAME :: value;`, and there are no macros"
	case "if", "ifdef", "ifndef", "else", "elif", "endif", "undef", "pragma":
		hint = "there is no preprocessor; `when (condition) { ... }` chooses code as the program is compiled"
	case:
		l.pos = lo
		return false
	}
	lex_error(l, span_from(l, lo), "L0101", "invalid character `#`")
	lex_note(l, "%s", hint)
	if word == "" {
		lex_fix(l, lo, lo + 1, "//")
	}
	l.pos = end
	return true
}

// A space or a mark that no editor shows, pasted in from elsewhere. It is reported and
// skipped, as it separates tokens where it stands.
@(private = "file")
stray_space :: proc(l: ^Lexer) -> bool {
	lo := l.pos
	found, width := utf8.decode_rune_in_string(l.src[lo:])
	switch found {
	case 0xa0, 0x1680, 0x2000 ..= 0x200f, 0x2028, 0x2029, 0x202f, 0x205f, 0x2060, 0x3000, 0xfeff:
	case:
		return false
	}
	// A run of them, as an indentation is, was pasted once.
	for strings.has_prefix(l.src[l.pos:], l.src[lo:lo + u32(width)]) {
		l.pos += u32(width)
	}
	lex_error(l, span_from(l, lo), "L0102", "non-ASCII character U+%04X, which an editor shows as a space or not at all", int(found))
	if l.c != nil {
		// Those from U+200B to U+200F, U+2060, and U+FEFF have no width.
		empty := found >= 0x200b && found <= 0x200f || found == 0x2060 || found == 0xfeff
		add_fix(l.c, empty ? "Remove the character" : "Write a space", Text_Edit{span_from(l, lo), empty ? "" : " "})
	}
	return true
}

// Block comments nest, so this counts depth rather than scanning for the first
// `*/`.
@(private = "file")
block_comment :: proc(l: ^Lexer) {
	start := l.pos
	depth := 0
	for !at_end(l) {
		if matches(l, "/*") {
			depth += 1
			l.pos += 2
		} else if matches(l, "*/") {
			depth -= 1
			l.pos += 2
			if depth == 0 {
				return
			}
		} else {
			l.pos += 1
		}
	}
	lex_error(
		l,
		Span{file = l.file, lo = start, hi = start + 2},
		"L0103",
		"unterminated block comment",
	)
	l.in_comment = true
	if strings.contains(l.src[start:], "*/") {
		lex_note(l, "block comments nest, so each `/*` inside one needs a `*/` of its own")
	}
}

// Reports over the text since `lo`, which becomes one bad token.
@(private = "file")
error_token :: proc(l: ^Lexer, lo: u32, code, format: string, args: ..any) -> Token {
	lex_error(l, span_from(l, lo), code, format, ..args)
	return Token{kind = .Error, lo = lo, hi = l.pos}
}

// Reports at the opening quote of what never closes.
@(private = "file")
unterminated :: proc(l: ^Lexer, lo: u32, code, what: string) -> Token {
	lex_error(l, Span{file = l.file, lo = lo, hi = lo + 1}, code, "unterminated %s", what)
	return Token{kind = .Error, lo = lo, hi = l.pos}
}

@(private = "file")
next_token :: proc(l: ^Lexer) -> Token {
	skip_trivia(l)
	lo := l.pos
	if l.in_comment {
		// What the comment took is missing from the tokens, so the parser is told.
		l.in_comment = false
		return Token{kind = .Error, lo = lo, hi = lo}
	}
	if at_end(l) {
		return Token{kind = .EOF, lo = lo, hi = lo}
	}

	ch := peek(l)
	switch {
	case is_ident_start(ch):
		return ident_or_keyword(l)
	case is_digit(ch):
		return number(l)
	case ch == '"':
		return string_literal(l)
	case ch == '`':
		return raw_string_literal(l)
	case ch == '\'':
		return rune_literal(l)
	case ch == '#':
		l.pos += 1
		skip_ident_tail(l)
		bad := error_token(l, lo, "L0101", "invalid character `#`")
		lex_note(l, "there are no `#` directives: an attribute is written `@(name)` before a declaration, and a built-in is called by its name, as `static_assert(condition)` is")
		return bad
	case ch >= 0x80:
		return non_ascii(l, lo)
	}

	return operator(l)
}

// grammar.md "Source encoding": only strings, comments, and character literals hold such
// a character. The rest of the token is what it was meant as: a whole name, or quoted text.
@(private = "file")
non_ascii :: proc(l: ^Lexer, lo: u32) -> Token {
	at := l.pos
	found, width := utf8.decode_rune_in_string(l.src[at:])
	l.pos += u32(width)
	lex_error(l, span_from(l, at), "L0102", "non-ASCII character `%s` outside a string, comment or character literal", l.src[at:l.pos])
	switch {
	case foreign_letter(found):
		lex_note(l, "a name holds only the letters `a` to `z` and `A` to `Z`, digits, and `_`")
		for !at_end(l) {
			next, size := utf8.decode_rune_in_string(l.src[l.pos:])
			if !foreign_letter(next) && !(next < 0x80 && is_ident_part(u8(next))) {
				break
			}
			l.pos += u32(size)
		}
	case found == '“', found == '”', found == '„':
		lex_note(l, "a string literal is written between two `\"`")
		line := l.src[l.pos:]
		if end := strings.index_any(line, "\r\n"); end >= 0 {
			line = line[:end]
		}
		if close := strings.index_any(line, "“”\""); close >= 0 {
			_, size := utf8.decode_rune_in_string(line[close:])
			text := line[:close]
			l.pos += u32(close + size)
			if strings.index_byte(text, '\\') < 0 {
				lex_fix(l, at, l.pos, strings.concatenate({"\"", text, "\""}, context.temp_allocator))
			}
		}
	case:
		if meant := ascii_for(found); meant != "" {
			lex_note(l, "here it is written `%s`", meant)
			lex_fix(l, at, l.pos, meant)
		}
	}
	return Token{kind = .Error, lo = lo, hi = l.pos}
}

// Whether a character outside ASCII belongs to a word: all but `×`, `÷`, and the blocks of
// punctuation, symbols, and emoji.
@(private = "file")
foreign_letter :: proc(found: rune) -> bool {
	return found >= 0xc0 && found < 0x2000 && found != '×' && found != '÷' || found >= 0x3040 && found < 0xfe00
}

// The operator or the mark that `found` looks like or stands for, or "".
@(private = "file")
ascii_for :: proc(found: rune) -> string {
	switch found {
	case '‘', '’', '´':      return "'"
	case '–', '—', '−', '‐', '‑': return "-"
	case '×', '∗', '·':      return "*"
	case '÷':                return "/"
	case '≤':                return "<="
	case '≥':                return ">="
	case '≠':                return "!="
	case '→':                return "->"
	case '∧':                return "&&"
	case '∨':                return "||"
	case '¬':                return "!"
	case '∈':                return "in"
	}
	// The full-width forms are the ASCII ones, in the same order.
	if found >= 0xff01 && found <= 0xff5e {
		return fmt.tprintf("%c", found - 0xfee0)
	}
	return ""
}

// The reserved keywords run from `.Break` to this one, and `keyword_table` lists
// them first, in the same order.
@(private = "file")
LAST_RESERVED_KEYWORD :: Token_Kind.When

// A word reserved in every position (grammar.md "Keywords"), which is still a
// member name.
reserved_keyword :: proc(kind: Token_Kind) -> bool {
	return kind >= .Break && kind <= LAST_RESERVED_KEYWORD
}

// A reserved or a contextual keyword.
any_keyword :: proc(kind: Token_Kind) -> bool {
	return kind >= .Break && kind <= .Where
}

// Every keyword's spelling, the reserved ones first. Read-only data, as
// `operator_table` is.
@(rodata)
keyword_table := [?]struct {
	text: string,
	kind: Token_Kind,
}{
	{"break", .Break},
	{"case", .Case},
	{"continue", .Continue},
	{"default", .Default},
	{"defer", .Defer},
	{"distinct", .Distinct},
	{"dyn", .Dyn},
	{"else", .Else},
	{"enum", .Enum},
	{"errdefer", .Errdefer},
	{"for", .For},
	{"foreach", .Foreach},
	{"foreign", .Foreign},
	{"if", .If},
	{"impl", .Impl},
	{"import", .Import},
	{"in", .In},
	{"inout", .Inout},
	{"interface", .Interface},
	{"map", .Map},
	{"move", .Move},
	{"mut", .Mut},
	{"or_else", .Or_Else},
	{"or_return", .Or_Return},
	{"package", .Package},
	{"proc", .Proc},
	{"return", .Return},
	{"static", .Static},
	{"struct", .Struct},
	{"switch", .Switch},
	{"thread_local", .Thread_Local},
	{"type", .Type},
	{"union", .Union},
	{"when", .When},
	{"dynamic", .Dynamic},
	{"hook", .Hook},
	{"operator", .Operator},
	{"parallel", .Parallel},
	{"spawn", .Spawn},
	{"via", .Via},
	{"where", .Where},
}

@(private = "file")
ident_or_keyword :: proc(l: ^Lexer) -> Token {
	lo := l.pos
	skip_ident_tail(l)
	if peek(l) >= 0x80 {
		if next, _ := utf8.decode_rune_in_string(l.src[l.pos:]); foreign_letter(next) {
			return non_ascii(l, lo)
		}
	}
	return Token{kind = reserved_word_kind(l.src[lo:l.pos]), lo = lo, hi = l.pos}
}

// The keyword reserved in every position that `word` spells, or `.Ident` for
// any other word, a contextual keyword included. Only the rows that start with
// the word's first letter are compared.
reserved_word_kind :: proc(word: string) -> Token_Kind {
	if len(word) == 0 || word[0] >= 0x80 {
		return .Ident
	}
	for row in rows_starting_with(&reserved_keyword_index, word[0]) {
		if keyword_table[row].text == word {
			return keyword_table[row].kind
		}
	}
	return .Ident
}

// The rows of a table grouped by the first byte of their spelling, each group in
// table order: `rows[start[b]:start[b + 1]]` start with byte `b`.
@(private = "file")
First_Byte_Index :: struct($N: int) {
	start: [129]u8,
	rows:  [N]u8,
}

@(private = "file")
rows_starting_with :: #force_inline proc(index: ^First_Byte_Index($N), first: u8) -> []u8 {
	return index.rows[index.start[first]:index.start[first + 1]]
}

// A counting sort by first byte, stable, so the operators' longest-first order
// holds within a group. Every spelling is ASCII.
@(private = "file")
index_first_bytes :: proc "contextless" (table: []$Row, index: ^First_Byte_Index($N)) {
	count: [128]u8
	for row in table {
		count[row.text[0]] += 1
	}
	for b in 0 ..< 128 {
		index.start[b + 1] = index.start[b] + count[b]
	}
	next := index.start
	for row, i in table {
		index.rows[next[row.text[0]]] = u8(i)
		next[row.text[0]] += 1
	}
}

@(private = "file")
RESERVED_KEYWORDS :: int(LAST_RESERVED_KEYWORD) - int(Token_Kind.Break) + 1

@(private = "file")
reserved_keyword_index: First_Byte_Index(RESERVED_KEYWORDS)

@(private = "file")
operator_index: First_Byte_Index(len(operator_table))

@(init, private = "file")
index_lexer_tables :: proc "contextless" () {
	index_first_bytes(keyword_table[:RESERVED_KEYWORDS], &reserved_keyword_index)
	index_first_bytes(operator_table[:], &operator_index)
}

@(private = "file")
number :: proc(l: ^Lexer) -> Token {
	lo := l.pos
	kind := Token_Kind.Int

	if peek(l) == '0' && (peek(l, 1) == 'b' || peek(l, 1) == 'o' || peek(l, 1) == 'x') {
		base := peek(l, 1)
		radix := base == 'b' ? 2 : (base == 'o' ? 8 : 16)
		l.pos += 2
		digits := 0
		for {
			ch := peek(l)
			if digit_value(ch) < radix {
				digits += 1
			} else if ch != '_' {
				break
			}
			l.pos += 1
		}
		// With a tail still to come (`0o8`, `0xzz`) `number_end` gives the better
		// message; L0110 is for a prefix with nothing after it at all.
		if digits == 0 && !is_ident_part(peek(l)) {
			return error_token(l, lo, "L0110", "expected digits after `0%c`", base)
		}
		return number_end(l, lo, .Int)
	}

	for is_digit(peek(l)) || peek(l) == '_' {
		l.pos += 1
	}

	// A float needs a digit after the point, which is what keeps `1..5` from
	// swallowing the range operator.
	if peek(l) == '.' && is_digit(peek(l, 1)) {
		kind = .Float
		l.pos += 1
		for is_digit(peek(l)) || peek(l) == '_' {
			l.pos += 1
		}
	}

	if peek(l) == 'e' || peek(l) == 'E' {
		l.pos += peek(l, 1) == '+' || peek(l, 1) == '-' ? 2 : 1
		if !is_digit(peek(l)) {
			// Take a bad exponent as one token, like other malformed numbers.
			skip_ident_tail(l)
			return error_token(l, lo, "L0112", "an exponent needs at least one digit")
		}
		kind = .Float
		for is_digit(peek(l)) {
			l.pos += 1
		}
	}

	return number_end(l, lo, kind)
}

// A number never abuts a name: `0b12`, `123abc` and `1_000u` are typos, not
// two tokens; consuming the tail keeps the parser from tripping over a stray
// identifier a line later.
@(private = "file")
number_end :: proc(l: ^Lexer, lo: u32, kind: Token_Kind) -> Token {
	if peek(l) == '\'' && is_digit(peek(l, 1)) {
		return quoted_digits(l, lo)
	}
	if !is_ident_part(peek(l)) {
		return Token{kind = kind, lo = lo, hi = l.pos}
	}
	bad := l.pos
	skip_ident_tail(l)
	number, tail := strings.trim_right(l.src[lo:bad], "_"), l.src[bad:l.pos]
	lower := strings.to_lower(tail, context.temp_allocator)
	token := error_token(l, lo, "L0113", "unexpected `%s` in a number", tail)
	prefixed := len(number) > 1 && number[0] == '0' && !is_digit(number[1]) && number[1] != '.'
	switch {
	case number == "0" && (lower[0] == 'x' || lower[0] == 'b' || lower[0] == 'o'):
		lex_note(l, "the prefix of a base is in lower case: `0x`, `0o`, and `0b`")
		if len(tail) > 1 {
			lex_fix(l, bad, bad + 1, lower[:1])
		}
	case prefixed && is_digit(tail[0]):
		lex_note(l, number[1] == 'b' ? "a binary digit is `0` or `1`" : "an octal digit is `0` to `7`")
	case is_predeclared_type_name(tail):
		lex_note(l, "a literal has no suffix; its type is written `%s(%s)`", tail, number)
		lex_fix(l, lo, l.pos, fmt.tprintf("%s(%s)", tail, number))
	case prefixed:
	case lower == "f" || lower == "d" || lower == "u" || lower == "l" || lower == "ul" || lower == "ll" || lower == "ull" || lower == "lu" || lower == "n":
		lex_note(l, "a literal has no suffix: it takes its type from its use, or from a conversion such as `%s(%s)`", kind == .Float || lower == "f" ? "f32" : "u64", number)
	}
	return token
}

// `1'000`, which C++ and others group digits as. No literal follows a number.
@(private = "file")
quoted_digits :: proc(l: ^Lexer, lo: u32) -> Token {
	for peek(l) == '\'' && is_digit(peek(l, 1)) {
		l.pos += 1
		skip_ident_tail(l)
	}
	token := error_token(l, lo, "L0113", "unexpected `'` in a number")
	lex_note(l, "its digits are grouped by `_`")
	grouped, _ := strings.replace_all(l.src[lo:l.pos], "'", "_", context.temp_allocator)
	lex_fix(l, lo, l.pos, grouped)
	return token
}

Escape_Problem :: enum {
	None,
	Incomplete,
	Short_Hex,
	Octal,
	Unknown,
	Not_A_Character,
}

@(private = "file")
hex_escape_digits :: proc(ch: u8) -> int {
	return ch == 'x' ? 2 : (ch == 'u' ? 4 : 8)
}

// The escape that `text` begins with, backslash first: its value and how many
// bytes it spans, which on a problem end where reading stopped. A line ending is
// not something a backslash escapes. Leaving it unread is what lets a literal end
// there instead of scanning into the next line for a closing quote.
scan_escape :: proc(text: string) -> (value: rune, width: int, problem: Escape_Problem) {
	if len(text) < 2 || text[1] == '\n' || text[1] == '\r' {
		return 0, 1, .Incomplete
	}
	ch := text[1]
	switch ch {
	case 'a': return '\a', 2, .None
	case 'b': return '\b', 2, .None
	case 'e': return 0x1b, 2, .None
	case 'f': return '\f', 2, .None
	case 'n': return '\n', 2, .None
	case 'r': return '\r', 2, .None
	case 't': return '\t', 2, .None
	case 'v': return '\v', 2, .None
	case '\\', '"', '\'': return rune(ch), 2, .None
	case 'x', 'u', 'U':
		digits: u32 = 0
		width = 2
		for _ in 0 ..< hex_escape_digits(ch) {
			digit := width < len(text) ? digit_value(text[width]) : 99
			if digit >= 16 { return 0, width, .Short_Hex }
			digits = digits * 16 + u32(digit)
			width += 1
		}
		// `\x` is a raw byte; `\u` and `\U` name a character, and the surrogate
		// range has no character in it.
		if ch != 'x' && (digits > 0x10ffff || (digits >= 0xd800 && digits <= 0xdfff)) {
			return 0, width, .Not_A_Character
		}
		return rune(digits), width, .None
	case '0' ..= '9':
		return 0, 2, .Octal
	}
	// The whole character, which is what the message quotes.
	_, size := utf8.decode_rune_in_string(text[1:])
	return 0, 1 + size, .Unknown
}

@(private = "file")
escape :: proc(l: ^Lexer) -> bool {
	lo := l.pos
	_, width, problem := scan_escape(l.src[lo:])
	l.pos += u32(width)
	switch problem {
	case .None:
		return true
	case .Incomplete:
		lex_error(l, span_from(l, lo), "L0105", "incomplete escape sequence")
	case .Short_Hex:
		ch := l.src[lo + 1]
		lex_error(l, span_from(l, lo), "L0105", "`\\%c` needs %d hexadecimal digits", ch, hex_escape_digits(ch))
		if width == 2 && peek(l) == '{' {
			braced_escape(l, lo)
		} else if width == 2 {
			note_backslash(l)
		}
	case .Not_A_Character:
		lex_error(l, span_from(l, lo), "L0114", "`%s` is not a Unicode character", l.src[lo:l.pos])
	case .Octal:
		// C's octal byte escape; Loke has none (comments.md "No octal escapes").
		value, end := 0, lo + 1
		for int(end) < len(l.src) && l.src[end] >= '0' && l.src[end] <= '7' && end < lo + 4 {
			value = value * 8 + digit_value(l.src[end])
			end += 1
		}
		if end == lo + 1 || value > 0xff {
			lex_error(l, span_from(l, lo), "L0105", "there are no octal escapes; write a byte as `\\xNN` or a character as `\\uNNNN`")
			break
		}
		lex_error(l, span_from(l, lo), "L0105", "there are no octal escapes; write the byte as `\\x%02x` or the character as `\\u%04x`", value, value)
		lex_fix(l, lo, end, fmt.tprintf("\\x%02x", value))
	case .Unknown:
		lex_error(l, span_from(l, lo), "L0105", "unknown escape sequence `%s`", l.src[lo:l.pos])
		note_backslash(l)
	}
	return false
}

@(private = "file")
note_backslash :: proc(l: ^Lexer) {
	lex_note(l, "a backslash itself is written `\\\\`, and in a string between backticks as it is")
}

// Corrects `\u{1f600}`, whose `{` stands here.
@(private = "file")
braced_escape :: proc(l: ^Lexer, lo: u32) {
	length := strings.index_byte(l.src[l.pos:min(int(l.pos) + 10, len(l.src))], '}')
	if length < 2 {
		return
	}
	digits := l.src[l.pos + 1:][:length - 1]
	for digit in transmute([]u8)digits {
		if digit_value(digit) >= 16 { return }
	}
	letter, zeros := len(digits) > 4 ? "\\U" : "\\u", "00000000"
	written := strings.concatenate({letter, zeros[:(len(digits) > 4 ? 8 : 4) - len(digits)], digits}, context.temp_allocator)
	lex_note(l, "the digits take no braces: `%s`", written)
	lex_fix(l, lo, l.pos + u32(length) + 1, written)
}

@(private = "file")
string_literal :: proc(l: ^Lexer) -> Token {
	lo := l.pos
	if matches(l, `"""`) {
		if token, closed := triple_quoted(l); closed {
			return token
		}
	}
	l.pos += 1
	valid := true
	after_unclosed := l.unclosed
	l.unclosed = false
	for {
		if at_literal_end(l) {
			ended := give_back_ending(l, lo)
			// The quote that closes a string begun on an earlier line opens none.
			if after_unclosed {
				return Token{kind = .Error, lo = lo, hi = l.pos}
			}
			l.unclosed = !ended
			token := unterminated(l, lo, "L0104", "string literal")
			lex_note(l, "a string literal ends on the line it begins on; one between backticks may span lines")
			return token
		}
		switch peek(l) {
		case '"':
			l.pos += 1
			return Token{kind = valid ? .String : .Error, lo = lo, hi = l.pos}
		case '\\':
			escape_ok := escape(l)
			valid = escape_ok && valid
			// One diagnostic per literal: no L0104 after a failed escape.
			if !escape_ok && at_literal_end(l) {
				return Token{kind = .Error, lo = lo, hi = l.pos}
			}
		case:
			l.pos += 1
		}
	}
}

// Leaves the `;` that ends the line, and the `)` before it that the text does not open, to
// the statement an unterminated literal stands in, and returns whether there was one.
@(private = "file")
give_back_ending :: proc(l: ^Lexer, lo: u32) -> bool {
	text := l.src[lo:l.pos]
	kept := strings.trim_right_space(text)
	if !strings.has_suffix(kept, ";") {
		return false
	}
	kept = kept[:len(kept) - 1]
	for strings.has_suffix(kept, ")") && strings.count(kept, ")") > strings.count(kept, "(") {
		kept = kept[:len(kept) - 1]
	}
	l.pos = lo + u32(max(len(kept), 1))
	return true
}

// `"""text"""`, which is no literal: two strings never stand side by side.
@(private = "file")
triple_quoted :: proc(l: ^Lexer) -> (token: Token, closed: bool) {
	lo := l.pos
	length := strings.index(l.src[lo + 3:], `"""`)
	if length < 0 {
		return
	}
	text := l.src[lo + 3:][:length]
	l.pos += 3
	lex_error(l, span_from(l, lo), "L0104", "no string literal begins with `\"\"\"`; one that spans lines is written between backticks")
	l.pos += u32(length) + 3
	if strings.index_any(text, "`\\") < 0 {
		if l.c != nil {
			add_fix(l.c, "Write it between backticks", Text_Edit{Span{l.file, lo, lo + 3}, "`"}, Text_Edit{Span{l.file, l.pos - 3, l.pos}, "`"})
		}
	}
	return Token{kind = .Error, lo = lo, hi = l.pos}, true
}

@(private = "file")
raw_string_literal :: proc(l: ^Lexer) -> Token {
	lo := l.pos
	l.pos += 1
	for !at_end(l) && peek(l) != '`' {
		l.pos += 1
	}
	if at_end(l) {
		return unterminated(l, lo, "L0111", "raw string literal")
	}
	l.pos += 1
	return Token{kind = .Raw_String, lo = lo, hi = l.pos}
}

@(private = "file")
rune_literal :: proc(l: ^Lexer) -> Token {
	lo := l.pos
	l.pos += 1
	if at_literal_end(l) {
		return unterminated(l, lo, "L0106", "character literal")
	}

	// Consume a closed but empty literal without scanning past it.
	if peek(l) == '\'' {
		l.pos += 1
		return error_token(l, lo, "L0107", "a character literal holds exactly one character; an empty string is written `\"\"`")
	}

	valid := true
	if peek(l) == '\\' {
		valid = escape(l)
	} else {
		// One Unicode scalar: step over a whole UTF-8 sequence.
		l.pos += 1
		for peek(l) >= 0x80 && peek(l) < 0xc0 {
			l.pos += 1
		}
	}

	if peek(l) != '\'' {
		// Escapes are stepped over, unreported, so `'ab\''` ends at its final quote.
		for !at_literal_end(l) && peek(l) != '\'' {
			width := 1
			if peek(l) == '\\' {
				_, width, _ = scan_escape(l.src[l.pos:])
			}
			l.pos += u32(width)
		}
		if peek(l) == '\'' {
			l.pos += 1
			if valid {
				lex_error(
					l,
					span_from(l, lo),
					"L0107",
					"a character literal holds exactly one character; text is written in double quotes",
				)
				if text := l.src[lo + 1:l.pos - 1]; strings.index_any(text, "\"\\") < 0 {
					lex_fix(l, lo, l.pos, strings.concatenate({"\"", text, "\""}, context.temp_allocator))
				}
			}
		} else if valid {
			return unterminated(l, lo, "L0106", "character literal")
		}
		return Token{kind = .Error, lo = lo, hi = l.pos}
	}
	l.pos += 1
	return Token{kind = valid ? .Rune : .Error, lo = lo, hi = l.pos}
}

// First match among the rows that share a first byte wins, so longer operators
// must precede their prefixes. `:` stays separate because `::` and `:=` are
// token pairs. Read-only data rather than a constant, so a scan does not
// materialize the table first.
@(private, rodata)
operator_table := [?]struct {
	text: string,
	kind: Token_Kind,
}{
	{"(", .Lparen},
	{")", .Rparen},
	{"[", .Lbracket},
	{"]", .Rbracket},
	{"{", .Lbrace},
	{"}", .Rbrace},
	{";", .Semicolon},
	{",", .Comma},
	{"&~=", .Amp_Tilde_Eq},
	{"+%=", .Plus_Wrap_Eq},
	{"-%=", .Minus_Wrap_Eq},
	{"*%=", .Star_Wrap_Eq},
	{"..=", .Range_Incl},
	{"..<", .Range_Excl},
	{"<<=", .Shl_Eq},
	{">>=", .Shr_Eq},
	{"---", .Uninit},
	{"&~", .Amp_Tilde},
	{"+%", .Plus_Wrap},
	{"-%", .Minus_Wrap},
	{"*%", .Star_Wrap},
	{"&&", .And_And},
	{"||", .Or_Or},
	{"==", .Eq_Eq},
	{"!=", .Not_Eq},
	{"<=", .Lt_Eq},
	{">=", .Gt_Eq},
	{"<<", .Shl},
	{">>", .Shr},
	{"+=", .Plus_Eq},
	{"-=", .Minus_Eq},
	{"*=", .Star_Eq},
	{"/=", .Slash_Eq},
	{"%=", .Percent_Eq},
	{"|=", .Pipe_Eq},
	{"~=", .Tilde_Eq},
	{"&=", .Amp_Eq},
	{"->", .Arrow},
	{"..", .Range},
	{"+", .Plus},
	{"-", .Minus},
	{"*", .Star},
	{"/", .Slash},
	{"%", .Percent},
	{"&", .Amp},
	{"|", .Pipe},
	{"~", .Tilde},
	{"!", .Not},
	{"<", .Lt},
	{">", .Gt},
	{"=", .Assign},
	{":", .Colon},
	{".", .Period},
	{"?", .Question},
	{"$", .Dollar},
	{"^", .Caret},
	{"@", .At},
}

operator_spelling :: proc(kind: Token_Kind) -> string {
	for op in operator_table {
		if op.kind == kind {
			return op.text
		}
	}
	return ""
}

// The token an operator's spelling stands for, or `.EOF` for the index forms and
// `in`, which no operator token spells.
operator_token :: proc(symbol: string) -> Token_Kind {
	for op in operator_table {
		if op.text == symbol {
			return op.kind
		}
	}
	return .EOF
}

// The binary operator a compound assignment applies, or `.EOF`; the parser
// recognizes a compound assignment by this answer.
compound_operator :: proc(op: Token_Kind) -> Token_Kind {
	#partial switch op {
	case .Plus_Eq:         return .Plus
	case .Minus_Eq:        return .Minus
	case .Star_Eq:         return .Star
	case .Plus_Wrap_Eq:    return .Plus_Wrap
	case .Minus_Wrap_Eq:   return .Minus_Wrap
	case .Star_Wrap_Eq:    return .Star_Wrap
	case .Slash_Eq:        return .Slash
	case .Percent_Eq:      return .Percent
	case .Pipe_Eq:         return .Pipe
	case .Tilde_Eq:        return .Tilde
	case .Amp_Eq:          return .Amp
	case .Amp_Tilde_Eq:    return .Amp_Tilde
	case .Shl_Eq:          return .Shl
	case .Shr_Eq:          return .Shr
	}
	return .EOF
}

@(private = "file")
operator :: proc(l: ^Lexer) -> Token {
	lo := l.pos
	// ASCII: `next_token` has taken everything else.
	for row in rows_starting_with(&operator_index, peek(l)) {
		op := operator_table[row]
		if matches(l, op.text) {
			l.pos += u32(len(op.text))
			return Token{kind = op.kind, lo = lo, hi = l.pos}
		}
	}
	l.pos += 1
	return error_token(l, lo, "L0101", "invalid character `%s`", l.src[lo:l.pos])
}

// The lexer has already validated the spelling.
decode_string_literal :: proc(text: string, raw: bool, allocator := context.allocator) -> (string, bool) {
	if len(text) < 2 {
		return "", false
	}
	body := text[1:len(text) - 1]
	// A raw string has no escapes at all, and most others have none to decode.
	if raw || strings.index_byte(body, '\\') < 0 {
		return body, true
	}
	out := strings.builder_make(0, len(body), allocator)
	for i := 0; i < len(body); {
		if body[i] != '\\' {
			strings.write_byte(&out, body[i])
			i += 1
			continue
		}
		value, width, problem := scan_escape(body[i:])
		if problem != .None {
			return "", false
		}
		// `\xNN` is one byte; every other escape names a code point.
		if body[i + 1] == 'x' {
			strings.write_byte(&out, u8(value))
		} else {
			strings.write_rune(&out, value)
		}
		i += width
	}
	return strings.to_string(out), true
}

// The lexer has already validated the spelling.
decode_rune_literal :: proc(text: string) -> (value: rune, ok: bool) {
	if len(text) < 3 || text[0] != '\'' || text[len(text) - 1] != '\'' {
		return 0, false
	}
	body := text[1:len(text) - 1]
	if body[0] != '\\' {
		decoded, width := utf8.decode_rune_in_string(body)
		return decoded, width == len(body)
	}
	decoded, width, problem := scan_escape(body)
	return decoded, problem == .None && width == len(body)
}
