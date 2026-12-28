// References and rename across every program the server checks. A binding is
// its written definition: each root whose program loads that file contributes
// the uses its own check recorded, and nothing is matched by spelling alone.
// Rename refuses rather than guess: every program involved must check without
// errors, and every written use of the old name must be one the compiler
// resolved.
package lsp

import "core:fmt"
import "core:slice"
import "core:strings"

import lokec "../src"

// The binding a request names, by where it is written.
Target :: struct {
	symbol:  lokec.Query_Symbol,
	path:    string,
	lo, hi:  u32,
	defined: bool,
}

// The binding at the position in the document's own root.
find_target :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, text: string, position: Position) -> (target: Target, found: bool) {
	at := symbol_at(s, session, snapshot, file, text, position) or_return
	target.symbol = lokec.query_symbol(session, at.symbol) or_return
	definition, defined := lokec.query_definition(session, at.symbol)
	if !defined { return target, true }
	source := lokec.query_source(session, snapshot, definition.span.file) or_return
	target.path, target.lo, target.hi, target.defined = source.path, definition.span.lo, definition.span.hi, true
	// An instance of a generic is named with its arguments.
	target.symbol.name = source.text[target.lo:target.hi]
	return target, true
}

// The target as a root's snapshot knows it: the binding written at the same
// place. `loaded` is false when the root's program does not read that file.
binding_in :: proc(root: ^Root, target: Target) -> (snapshot: lokec.Compilation_Snapshot, handle: lokec.Symbol_Handle, loaded, found: bool) {
	if root.unconfigured { return }
	captured: bool
	snapshot, captured = lokec.session_snapshot(&root.session)
	if !captured { return }
	file, in_program := lokec.query_file(&root.session, snapshot, target.path)
	if !in_program { return }
	loaded = true
	at, recorded := lokec.query_at(&root.session, snapshot, file, target.lo)
	if !recorded { return }
	return snapshot, at.symbol, true, same_binding(&root.session, at.symbol, target)
}

@(private = "file")
same_binding :: proc(session: ^lokec.Compilation_Session, handle: lokec.Symbol_Handle, target: Target) -> bool {
	definition, defined := lokec.query_definition(session, handle)
	if !defined { return false }
	source, found := lokec.query_source(session, lokec.Compilation_Snapshot{definition.snapshot}, definition.span.file)
	return found && definition.span.lo == target.lo && definition.span.hi == target.hi && lokec.path_key(source.path, context.temp_allocator) == lokec.path_key(target.path, context.temp_allocator)
}

Found_Location :: struct { key, path: string, lo: u32, range: Range }

// Whether the location, by path key and offset, is new to `seen`, which marks it.
first_sighting :: proc(seen: ^map[string]bool, key: string, lo: u32) -> bool {
	identity := fmt.tprintf("%s\x00%d", key, lo)
	if seen[identity] { return false }
	seen[identity] = true
	return true
}

@(private = "file")
location_less :: proc(a, b: Found_Location) -> bool {
	if a.key != b.key { return a.key < b.key }
	return a.lo < b.lo
}

// "path:line:column", one-based as in a diagnostic, for a refusal.
@(private = "file")
written_at :: proc(source: lokec.Query_Source, offset: u32) -> string {
	position := offset_to_position(source.text, source.line_starts, offset, true)
	return fmt.tprintf("%s:%d:%d", source.path, position.line + 1, position.character + 1)
}

// Every recorded use of the binding, in every root, once each and in order.
references :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, text: string, position: Position, include_declaration: bool) -> string {
	target, found := find_target(s, session, snapshot, file, text, position)
	if !found || !target.defined { return "null" }
	locations := make([dynamic]Found_Location, context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	for _, root in s.roots {
		root_snapshot, handle, _, same := binding_in(root, target)
		if !same { continue }
		uses, listed := lokec.query_references(&root.session, handle, include_declaration)
		if !listed { continue }
		defer delete(uses)
		for use in uses { add_location(s, &locations, &seen, &root.session, root_snapshot, use) }
	}
	return location_list(s, locations[:])
}

// `DocumentHighlight[]`: where the document itself writes the binding, as its own root's
// program has it. A client marks every equal word where there is no binding.
highlights :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, text: string, position: Position) -> string {
	at, bound := symbol_at(s, session, snapshot, file, text, position)
	if !bound { return "null" }
	uses, _ := lokec.query_references(session, at.symbol, include_definition = true)
	defer delete(uses)
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '[')
	for use in uses {
		if use.span.file != file { continue }
		_, range := place(s, session, snapshot, use, context.temp_allocator) or_continue
		strings.write_string(&b, len(b.buf) > 1 ? `,{"range":` : `{"range":`)
		write_range(&b, range)
		strings.write_byte(&b, '}')
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

// Adds a location the list does not have.
add_location :: proc(s: ^Server, locations: ^[dynamic]Found_Location, seen: ^map[string]bool, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, at: lokec.Query_Location) {
	path, range, placed := place(s, session, snapshot, at, context.temp_allocator)
	if !placed { return }
	key := lokec.dir_key(path)
	if first_sighting(seen, key, at.span.lo) { append(locations, Found_Location{key, path, at.span.lo, range}) }
}

// `Location[]`, in order.
location_list :: proc(s: ^Server, locations: []Found_Location) -> string {
	slice.sort_by(locations, location_less)
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '[')
	for location, index in locations {
		if index > 0 { strings.write_byte(&b, ',') }
		write_location(s, &b, location.path, location.range)
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

// The name's range and spelling, when a rename could start here.
prepare_rename :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, text: string, position: Position) -> (result, failure: string) {
	target, found := find_target(s, session, snapshot, file, text, position)
	if !found { return "null", "" }
	if failure = renameable(s, target); failure != "" { return }
	at, _ := symbol_at(s, session, snapshot, file, text, position)
	_, range, _ := place(s, session, snapshot, at.location, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"range":`)
	write_range(&b, range)
	strings.write_string(&b, `,"placeholder":`)
	write_json_string(&b, target.symbol.name)
	strings.write_byte(&b, '}')
	return strings.to_string(b), ""
}

// Why the binding cannot be renamed at all, or "".
@(private = "file")
renameable :: proc(s: ^Server, target: Target) -> string {
	name := target.symbol.name
	if !target.defined || target.symbol.kind == .Builtin {
		return fmt.tprintf("`%s` has no written declaration to rename.", name)
	}
	for _, root in s.roots {
		if root.unconfigured { continue }
		snapshot, captured := lokec.session_snapshot(&root.session)
		if !captured { continue }
		file, loaded := lokec.query_file(&root.session, snapshot, target.path)
		if !loaded { continue }
		if source, found := lokec.query_source(&root.session, snapshot, file); found && source.bundled {
			return fmt.tprintf("`%s` belongs to the library bundled with the compiler.", name)
		}
	}
	return ""
}

// One rename request: what each root's program is checked against, and the
// edits found so far.
@(private = "file")
Renaming :: struct {
	s:             ^Server,
	target:        Target,
	old, new_name: string,
	// Fields, enum members, variants, and `impl` or `extend` members are reached through
	// a value or type, so scope cannot capture them; their type's other
	// members can.
	member:        bool,
	edits:         [dynamic]Found_Location,
	seen:          map[string]bool,
	// Each source's tokens by path key, so a package several roots load is
	// lexed and parsed once.
	parsed:        map[string]Parsed_Source,
}

@(private = "file")
Parsed_Source :: struct { text: string, tokens: []lokec.Token }

// A workspace edit that renames every use of the binding in every program the
// server checks, or why it would be unsafe.
rename :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, text: string, position: Position, new_name: string) -> (result, failure: string) {
	target, found := find_target(s, session, snapshot, file, text, position)
	if !found { return "", "There is no binding at this position to rename." }
	if failure = renameable(s, target); failure != "" { return }
	old := target.symbol.name
	member := part_of_type(target.symbol) || target.symbol.owner.id != lokec.INVALID_TYPE
	// grammar.md "Keywords": a reserved word is a member name too.
	kind, single := single_token(new_name)
	if !single || (kind != .Ident && !(member && lokec.reserved_keyword(kind))) {
		return "", fmt.tprintf("`%s` is not a name.", new_name)
	}
	if new_name == old { return `{"changes":{}}`, "" }
	// design.md "Receiver forms": a first parameter named `self` is what
	// makes a procedure a method.
	if target.symbol.kind == .Parameter && (old == "self" || new_name == "self") {
		return "", "`self` marks a method's receiver, so a parameter cannot be renamed to or from it."
	}
	r := Renaming {
		s = s, target = target, old = old, new_name = new_name, member = member,
		edits = make([dynamic]Found_Location, context.temp_allocator),
		seen = make(map[string]bool, context.temp_allocator),
		parsed = make(map[string]Parsed_Source, context.temp_allocator),
	}
	defer for _, parsed in r.parsed { delete(parsed.tokens) }
	for _, root in s.roots {
		if failure = rename_in_root(&r, root); failure != "" { return }
	}
	edits := make([]File_Edit, len(r.edits), context.temp_allocator)
	for at, index in r.edits { edits[index] = File_Edit{at, new_name} }
	return workspace_edit(s, edits), ""
}

// Text to write over a range of a file.
File_Edit :: struct { using at: Found_Location, text: string }

// `{"changes":{uri:[edit,...],...}}`, in order of place, and as given at one place.
workspace_edit :: proc(s: ^Server, edits: []File_Edit) -> string {
	slice.stable_sort_by(edits, proc(a, b: File_Edit) -> bool { return location_less(a.at, b.at) })
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"changes":{`)
	for edit, index in edits {
		if index == 0 || edits[index - 1].key != edit.key {
			if index > 0 { strings.write_string(&b, "],") }
			write_json_string(&b, uri_for(s, edit.key, edit.path))
			strings.write_string(&b, ":[")
		} else {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, `{"range":`)
		write_range(&b, edit.range)
		strings.write_string(&b, `,"newText":`)
		write_json_string(&b, edit.text)
		strings.write_byte(&b, '}')
	}
	if len(edits) > 0 { strings.write_byte(&b, ']') }
	strings.write_string(&b, "}}")
	return strings.to_string(b)
}

// Checks the rename against one root's program and adds the edits its
// sources need, or says why the rename would be unsafe there.
@(private = "file")
rename_in_root :: proc(r: ^Renaming, root: ^Root) -> string {
	snapshot, handle, loaded, same := binding_in(root, r.target)
	if !loaded { return "" }
	rs := &root.session
	if failure := program_error(rs, snapshot); failure != "" { return failure }
	if same {
		if failure := binding_refusal(r, rs, snapshot, handle); failure != "" { return failure }
	}
	for source_file := u32(0); ; source_file += 1 {
		source := lokec.query_source(rs, snapshot, source_file) or_break
		if source.bundled || !strings.has_suffix(source.path, ".loke") { continue }
		if failure := rename_in_source(r, rs, snapshot, source_file, source, handle, same); failure != "" { return failure }
	}
	return ""
}

// Rename needs every program that loads the binding to check without errors.
@(private = "file")
program_error :: proc(session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot) -> string {
	diagnostics, _ := lokec.query_diagnostics(session, snapshot)
	for diagnostic in diagnostics {
		if diagnostic.severity != .Error { continue }
		at := ""
		if source, placed := lokec.query_source(session, snapshot, diagnostic.location.span.file); placed {
			at = fmt.tprintf(" (%s)", written_at(source, diagnostic.location.span.lo))
		}
		return fmt.tprintf("Rename needs every program that loads the binding to check without errors first: %s%s", first_line(diagnostic.message), at)
	}
	return ""
}

// Why a program that records the binding's uses cannot have it renamed: a use
// in the bundled library, or, for a member, a name its type or a by-name
// lookup already has.
@(private = "file")
binding_refusal :: proc(r: ^Renaming, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, handle: lokec.Symbol_Handle) -> string {
	// The bundled library reaches a program's names only through a generic it
	// instantiates, which records the use.
	uses, _ := lokec.query_references(session, handle)
	defer delete(uses)
	for use in uses {
		if source, _ := lokec.query_source(session, snapshot, use.span.file); source.bundled {
			return fmt.tprintf("`%s` is used by the library bundled with the compiler, at %s.", r.old, written_at(source, use.span.lo))
		}
	}
	if !r.member { return "" }
	if conflict := member_conflict(session, snapshot, handle, r.new_name); conflict != "" { return conflict }
	// A method or associated type the compiler or an interface reaches by name
	// has uses no reference records, such as `value()` for `call`. No such
	// lookup finds a field, an enum member, or a variant.
	if part_of_type(r.target.symbol) { return "" }
	implicit, _ := lokec.query_implicit_names(session, snapshot, context.temp_allocator)
	for name in implicit {
		if name == r.old || name == r.new_name {
			return fmt.tprintf("`%s` is a member name the compiler or an interface looks up by name, so renaming `%s` could change uses no reference records.", name, r.old)
		}
	}
	return ""
}

// The source's tokens as the parser left them, so a reserved word written as a
// member name is an identifier and one written as syntax stays a keyword.
// Roots that load the same text share them.
@(private = "file")
parsed_source :: proc(r: ^Renaming, key, text: string) -> []lokec.Token {
	cached, found := r.parsed[key]
	if found && cached.text == text { return cached.tokens }
	delete(cached.tokens)
	tokens := lokec.parse_text_tokens(text)
	r.parsed[key] = Parsed_Source{text, tokens}
	return tokens
}

// Adds an edit for each written use of the binding in one source, or says
// why renaming it there would be unsafe.
@(private = "file")
rename_in_source :: proc(r: ^Renaming, rs: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, source_file: u32, source: lokec.Query_Source, handle: lokec.Symbol_Handle, same: bool) -> string {
	target, old, new_name, member := r.target, r.old, r.new_name, r.member
	local := !member && target.symbol.scope.span.file != lokec.NO_FILE
	key := lokec.path_key(source.path, context.temp_allocator)
	tokens := parsed_source(r, key, source.text)
	open := make([dynamic]int, context.temp_allocator) // the brackets around the token, by index
	edited := make([dynamic]u32, context.temp_allocator)
	for token, index in tokens {
		#partial switch token.kind {
		case .Lparen, .Lbracket, .Lbrace: append(&open, index)
		case .Rparen, .Rbracket, .Rbrace: if len(open) > 0 { pop(&open) }
		}
		if token.kind != .Ident { continue }
		word := source.text[token.lo:token.hi]
		qualified := index > 0 && tokens[index - 1].kind == .Period
		// A member's new name matters where a selector could reach it.
		if word != old && (word != new_name || (member && !qualified)) { continue }
		// A package clause names no binding, nor does an import's alias another
		// name's use.
		if index > 0 && tokens[index - 1].kind == .Package { continue }
		if index > 0 && tokens[index - 1].kind == .Import && target.symbol.kind != .Package_Alias { continue }
		at, recorded := lokec.query_at(rs, snapshot, source_file, token.lo)
		resolved := recorded && at.symbol.id != lokec.INVALID_SYMBOL
		if !resolved && at.label { continue }
		where_written := written_at(source, token.lo)
		if word == old {
			// `f(old = value)` names the callee's parameter, which the caller's
			// scope cannot capture.
			label := target.symbol.kind == .Parameter && index > 0 && index + 1 < len(tokens) && tokens[index + 1].kind == .Assign &&
				(tokens[index - 1].kind == .Lparen || tokens[index - 1].kind == .Comma) && len(open) > 0 && tokens[open[len(open) - 1]].kind == .Lparen
			if !resolved {
				// A local's name can mean nothing where its scope does not reach.
				if local && !label && (qualified || !reaches(rs, snapshot, source_file, token.lo, target)) { continue }
				failure := fmt.tprintf("Cannot rename `%s`. The compiler could not resolve `%s` at %s.", old, old, where_written)
				// What an inactive branch or an unused generic holds has no type either.
				if recorded && at.location.span.lo == token.lo && at.location.span.hi == token.hi {
					if named := named_capture(source.text, tokens, open[:], index); named != "" {
						return fmt.tprintf("%s It names the capture and the local both; write `capture(%s)` to rename either.", failure, named)
					}
				}
				return failure
			}
			if !same_binding(rs, at.symbol, target) { continue }
			// Through a package, a selector reads that package's declarations,
			// not this scope. A public extension is also one of its package's
			// names.
			if (!member && !qualified && !label) || (member && !qualified && reaches(rs, snapshot, source_file, token.lo, target, package_only = true)) {
				if other, visible := visible_named(rs, snapshot, source_file, token.lo, new_name); visible {
					return fmt.tprintf("`%s` already names %s where `%s` appears, at %s.", new_name, describe(rs, other), old, where_written)
				}
			}
			// The operand is the selector's own, not whatever ends at the token
			// before the `.`: in `(outer).old` that is a `)`. A `.Member` with no
			// operand takes its type from context.
			if member && qualified && index >= 2 && ends_operand(tokens[index - 2].kind) {
				if failure := selection_conflict(r, rs, snapshot, source_file, token.lo, where_written); failure != "" { return failure }
			}
			if !first_sighting(&r.seen, key, token.lo) { continue }
			path, range, _ := place(r.s, rs, snapshot, at.location, context.temp_allocator)
			append(&r.edits, Found_Location{lokec.dir_key(path), path, token.lo, range})
			append(&edited, token.lo)
		} else if !member && resolved && same {
			if conflict := local_conflict(rs, snapshot, source_file, at, handle, target); conflict != "" {
				return fmt.tprintf("`%s` is declared at %s, %s.", new_name, where_written, conflict)
			}
		}
	}
	if at, keyword := reads_as_keyword(source.text, edited[:], old, new_name); keyword {
		return fmt.tprintf("At %s, `%s` would be read as a keyword there, not as the renamed name.", written_at(source, at), new_name)
	}
	return ""
}

// The named form of the capture that the token at `index` is the short form of
// (design.md "Capture literals"), or "" for any other token.
@(private = "file")
named_capture :: proc(text: string, tokens: []lokec.Token, open: []int, index: int) -> string {
	if len(open) == 0 || index + 1 >= len(tokens) { return "" }
	name := text[tokens[index].lo:tokens[index].hi]
	group, first, last := open[len(open) - 1], index, index
	form := fmt.tprintf("%s = %s", name, name)
	if group > 0 && tokens[group - 1].kind == .Move && len(open) > 1 {
		group, first, last = open[len(open) - 2], group - 1, index + 1
		form = fmt.tprintf("%s = move(%s)", name, name)
	} else {
		for tokens[first - 1].kind == .Mut || tokens[first - 1].kind == .Amp { first -= 1 }
		form = strings.concatenate({text[tokens[first].lo:tokens[index].lo], form}, context.temp_allocator)
	}
	if group < 1 || text[tokens[group - 1].lo:tokens[group - 1].hi] != "capture" { return "" }
	if tokens[first - 1].kind != .Comma && first - 1 != group || last + 1 >= len(tokens) { return "" }
	after := tokens[last + 1].kind
	return form if after == .Comma || after == .Rparen else ""
}

// Why `.new_name` would select something else from the operand of the selector
// at the offset, or "". design.md "Methods and implementation blocks": the
// operand's fields and methods share one lookup.
@(private = "file")
selection_conflict :: proc(r: ^Renaming, rs: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file, offset: u32, where_written: string) -> string {
	operand, typed := lokec.query_selector_operand(rs, snapshot, file, offset)
	if !typed {
		return fmt.tprintf("At %s, rename cannot tell what `.%s` is selected from, so it cannot check what `.%s` would select.", where_written, r.old, r.new_name)
	}
	members, listed := lokec.query_members(rs, operand, file, context.temp_allocator)
	if !listed {
		return fmt.tprintf("At %s, rename cannot list the members `.%s` is selected from, so it cannot check what `.%s` would select.", where_written, r.old, r.new_name)
	}
	for candidate in members {
		if candidate.name == r.new_name {
			return fmt.tprintf("At %s, `.%s` would select the existing member `%s` instead.", where_written, r.new_name, r.new_name)
		}
	}
	return ""
}

// grammar.md "Keywords": a contextual keyword is a name except in its own
// position. The first edited offset at which the renamed text parses the new
// name as the keyword, if any; `edited` is ascending, as the scan finds them.
@(private = "file")
reads_as_keyword :: proc(text: string, edited: []u32, old, new_name: string) -> (u32, bool) {
	if len(edited) == 0 { return 0, false }
	b := strings.builder_make(context.temp_allocator)
	written := u32(0)
	for lo in edited {
		strings.write_string(&b, text[written:lo])
		strings.write_string(&b, new_name)
		written = lo + u32(len(old))
	}
	strings.write_string(&b, text[written:])
	tokens := lokec.parse_text_tokens(strings.to_string(b))
	defer delete(tokens)
	next := 0
	for lo, k in edited {
		shifted := u32(int(lo) + k * (len(new_name) - len(old)))
		for next < len(tokens) && tokens[next].lo < shifted { next += 1 }
		if next < len(tokens) && tokens[next].lo == shifted && tokens[next].kind != .Ident { return lo, true }
	}
	return 0, false
}

// The kind of the one token `name` lexes to, when it is exactly one token and
// not the blank `_`.
@(private = "file")
single_token :: proc(name: string) -> (lokec.Token_Kind, bool) {
	if name == "" || name == "_" { return .EOF, false }
	tokens := lokec.lex_text(name)
	defer delete(tokens)
	count := 0
	for token in tokens { if token.kind != .EOF { count += 1 } }
	return tokens[0].kind, count == 1 && tokens[0].lo == 0 && int(tokens[0].hi) == len(name)
}

first_line :: proc(text: string) -> string {
	if newline := strings.index_byte(text, '\n'); newline >= 0 { return text[:newline] }
	return text
}

// The binding an unqualified `name` reaches at the offset, if any.
@(private = "file")
visible_named :: proc(session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file, offset: u32, name: string) -> (lokec.Query_Symbol, bool) {
	visible, found := lokec.query_visible(session, snapshot, file, offset, name, context.temp_allocator)
	if !found || len(visible) == 0 { return {}, false }
	return lokec.query_symbol(session, visible[0])
}

// Why a local declared with the new name at `at` would conflict once the
// renamed local takes that name, or "". Where the renamed one is visible, the
// declaration either shares its scope, a redeclaration, or is nested in it,
// and design.md "Variable declarations" forbids a local shadowing an outer
// variable or parameter. One declared before the renamed binding is instead
// visible at its declaration, which the use check refuses. Between them, the
// two checks cover capture: a binding the renamed one would shadow at some use
// is declared before it in an enclosing scope or later in its own.
@(private = "file")
local_conflict :: proc(session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, at: lokec.Query_Position, renamed: lokec.Symbol_Handle, target: Target) -> string {
	symbol, known := lokec.query_symbol(session, at.symbol)
	outer, found := lokec.query_symbol(session, renamed)
	if !known || !found || symbol.definition.span != at.location.span { return "" }
	if outer.scope.span.file == lokec.NO_FILE || symbol.scope.span.file == lokec.NO_FILE { return "" }
	if !reaches(session, snapshot, file, at.location.span.lo, target) { return "" }
	if symbol.scope.span == outer.scope.span { return "in the same scope" }
	if outer.kind == .Var || outer.kind == .Parameter { return fmt.tprintf("where the local `%s` is visible, and a local cannot shadow another", target.symbol.name) }
	return ""
}

// Whether the renamed binding is what its own name reaches at the offset,
// with `package_only` as one of its package's names rather than a local.
@(private = "file")
reaches :: proc(session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file, offset: u32, target: Target, package_only := false) -> bool {
	symbol, visible := visible_named(session, snapshot, file, offset, target.symbol.name)
	return visible && same_binding(session, symbol.handle, target) && (!package_only || symbol.scope.span.file == lokec.NO_FILE)
}

// Whether the binding is written in its type's own body.
@(private = "file")
part_of_type :: proc(symbol: lokec.Query_Symbol) -> bool {
	return symbol.kind == .Field || symbol.kind == .Enum_Member || symbol.kind == .Variant
}

// Whether the member's type already has a member spelled `new_name`, as its
// declaration writes them or as the type is seen from where it is declared.
@(private = "file")
member_conflict :: proc(session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, handle: lokec.Symbol_Handle, new_name: string) -> string {
	symbol, _ := lokec.query_symbol(session, handle)
	owner := symbol.owner
	file := symbol.definition.span.file
	if symbol.parent.id != lokec.INVALID_SYMBOL && part_of_type(symbol) {
		parent, _ := lokec.query_symbol(session, symbol.parent)
		owner = parent.type
		siblings, _ := lokec.query_symbols(session, snapshot, file)
		for sibling in siblings {
			other, known := lokec.query_symbol(session, sibling)
			if known && other.parent == symbol.parent && other.name == new_name {
				return fmt.tprintf("`%s` already has a member `%s`.", parent.name, new_name)
			}
		}
	}
	if owner.id == lokec.INVALID_TYPE { return "" }
	type, _ := lokec.query_type(session, owner)
	for type_value in ([]bool{false, true}) {
		operand := lokec.Query_Position{location = lokec.Query_Location{snapshot = snapshot.id}, type = owner, type_value = type_value}
		members, listed := lokec.query_members(session, operand, file, context.temp_allocator)
		if !listed { continue }
		for candidate in members {
			if candidate.name == new_name { return fmt.tprintf("`%s` already has a member `%s`.", type.name, new_name) }
		}
	}
	return ""
}

// "the local `count` declared at line 4", for a refusal.
@(private = "file")
describe :: proc(session: ^lokec.Compilation_Session, symbol: lokec.Query_Symbol) -> string {
	definition := symbol.definition.span
	if definition.file == lokec.NO_FILE && symbol.kind == .Package_Alias { return fmt.tprintf("the imported package `%s`", symbol.name) }
	if definition.file == lokec.NO_FILE { return fmt.tprintf("the predeclared `%s`", symbol.name) }
	source, found := lokec.query_source(session, lokec.Compilation_Snapshot{symbol.definition.snapshot}, definition.file)
	if !found { return fmt.tprintf("`%s`", symbol.name) }
	return fmt.tprintf("`%s` declared at %s", symbol.name, written_at(source, definition.lo))
}
