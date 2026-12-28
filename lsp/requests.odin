// Requests about a document, answered from the snapshot of the check that read
// its current text: hover, go-to-definition, and document symbols here,
// completion and signature help in `editing.odin`, references and rename in
// `rename.odin`, calls and implementations in `calls.odin`, and generated documentation in `tools.odin`. A request waits
// until its document's root has been checked since the last edit, and one that
// reads every program waits for every root;
// a result the compiler did not record is answered as `null`, never guessed
// from the text.
package lsp

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

import lokec "../src"

// Long type declarations are cut to this many lines in a hover.
HOVER_LINES :: 24

Request_Kind :: enum {
	Hover, Definition, Highlight, Document_Symbol, Completion, Signature_Help,
	References, Prepare_Rename, Rename, Documentation, Workspace_Symbol,
	Implementation, Prepare_Calls, Incoming_Calls, Outgoing_Calls, Code_Action,
}

Pending_Request :: struct {
	id:       json.Value, // an owned copy
	kind:     Request_Kind,
	key:      string,     // the document's path key; empty for a request that names none
	revision: int,        // the document's text when the request arrived
	position: Position,
	end:      Position,   // of a code action's range, which starts at `position`
	include_declaration: bool,   // for references
	// Rename's new name, the workspace symbol query, or the path of the file a
	// call hierarchy item is in; owned.
	text:     string,
}

// Requests that read every program the server checks, not only the
// document's own.
@(private = "file")
reads_every_root :: proc(kind: Request_Kind) -> bool {
	#partial switch kind {
	case .References, .Rename, .Workspace_Symbol, .Implementation, .Incoming_Calls, .Outgoing_Calls: return true
	}
	return false
}

// Requests that ask whether every program is without errors, and so wait for the
// whole-program analyses.
@(private = "file")
reads_analysis :: proc(kind: Request_Kind) -> bool {
	return kind == .Prepare_Rename || kind == .Rename
}

queue_request :: proc(s: ^Server, id: json.Value, kind: Request_Kind, params: json.Value) {
	queue_document_request(s, id, kind, find_document(s, member(params, "textDocument")), params)
}

queue_document_request :: proc(s: ^Server, id: json.Value, kind: Request_Kind, doc: ^Document, params: json.Value) {
	if doc == nil {
		// Only open documents have a checked text the client agrees on.
		send_result(s, id, "null")
		return
	}
	new_name, _ := member_string(params, "newName")
	request := new_request(id, kind, new_name)
	request.key, request.revision = strings.clone(doc.key), doc.revision
	#partial switch kind {
	case .Document_Symbol, .Documentation:
	case .Code_Action:
		range := member(params, "range")
		request.position, request.end = json_position(member(range, "start")), json_position(member(range, "end"))
	case:
		request.position = json_position(member(params, "position"))
	}
	request.include_declaration = member_bool(member(params, "context"), "includeDeclaration")
	append(&s.pending, request)
}

// `workspace/symbol` names no document.
queue_workspace_symbol :: proc(s: ^Server, id: json.Value, params: json.Value) {
	query, _ := member_string(params, "query")
	append(&s.pending, new_request(id, .Workspace_Symbol, query))
}

// A request owning copies of its ID and text.
new_request :: proc(id: json.Value, kind: Request_Kind, text: string) -> Pending_Request {
	request := Pending_Request{id = id, kind = kind, text = strings.clone(text)}
	if name, is_text := id.(json.String); is_text { request.id = json.String(strings.clone(name)) }
	return request
}

// A `$/cancelRequest` for a request still waiting for its check.
cancel_request :: proc(s: ^Server, id: json.Value) {
	key := id_key(id)
	for request, index in s.pending {
		if id_key(request.id) != key { continue }
		send_error(s, request.id, REQUEST_CANCELLED, "the request was cancelled")
		destroy_request(request)
		ordered_remove(&s.pending, index)
		return
	}
}

// At `shutdown`, nothing still waiting will be checked.
cancel_all_requests :: proc(s: ^Server) {
	for request in s.pending {
		send_error(s, request.id, REQUEST_CANCELLED, "the server is shutting down")
		destroy_request(request)
	}
	clear(&s.pending)
}

destroy_request :: proc(request: Pending_Request) {
	if text, is_text := request.id.(json.String); is_text { delete(text) }
	delete(request.key)
	delete(request.text)
}

// The dirty root a waiting request needs, checked before any other.
requested_root :: proc(s: ^Server) -> ^Root {
	for request in s.pending {
		doc := s.documents[request.key]
		if request.key != "" && (doc == nil || doc.revision != request.revision) { continue }
		if doc != nil && doc.root != nil && doc.root.dirty { return doc.root }
		if reads_every_root(request.kind) { if root := next_dirty_root(s); root != nil { return root } }
	}
	return nil
}

// Whether a waiting documentation request needs the root's interface settled.
awaits_interface :: proc(s: ^Server, root: ^Root) -> bool {
	if root.dirty || root.unanalyzed || !lokec.interface_owed(&root.session) { return false }
	for request in s.pending {
		if request.kind != .Documentation { continue }
		if doc := s.documents[request.key]; doc != nil && doc.revision == request.revision && doc.root == root { return true }
	}
	return false
}

// Whether what the request reads has been checked; `doc` is nil for a request
// that names no document.
@(private = "file")
is_checked :: proc(s: ^Server, request: Pending_Request, doc: ^Document) -> bool {
	if doc != nil && (doc.root == nil || doc.root.dirty) { return false }
	if reads_every_root(request.kind) && any_root_dirty(s) { return false }
	if request.kind == .Documentation && (doc.root.unanalyzed || lokec.interface_owed(&doc.root.session)) { return false }
	return !reads_analysis(request.kind) || next_unanalyzed_root(s) == nil
}

// Answers every waiting request whose document's root is checked, and every
// request whose document changed or closed since it arrived.
answer_requests :: proc(s: ^Server) {
	if s.layout_dirty { return }
	// Requests still waiting move down over answered ones, in arrival order.
	kept := 0
	for request in s.pending {
		doc := s.documents[request.key]
		switch {
		case request.key != "" && (doc == nil || doc.revision != request.revision):
			send_error(s, request.id, CONTENT_MODIFIED, "the document changed before the request was answered")
		case !is_checked(s, request, doc):
			s.pending[kept] = request
			kept += 1
			continue
		case:
			answer(s, request, doc)
		}
		destroy_request(request)
	}
	resize(&s.pending, kept)
}

any_root_dirty :: proc(s: ^Server) -> bool {
	for _, root in s.roots { if root.dirty { return true } }
	return false
}

@(private = "file")
answer :: proc(s: ^Server, request: Pending_Request, doc: ^Document) {
	#partial switch request.kind {
	case .Documentation:
		answer_documentation(s, request, doc)
		return
	case .Workspace_Symbol:
		send_result(s, request.id, workspace_symbols(s, request.text))
		return
	case .Incoming_Calls:
		send_result(s, request.id, incoming_calls(s, request.text, request.position))
		return
	case .Outgoing_Calls:
		send_result(s, request.id, outgoing_calls(s, request.text, request.position))
		return
	}
	session := &doc.root.session
	snapshot, captured := lokec.session_snapshot(session)
	file, loaded := lokec.query_file(session, snapshot, doc.path)
	source, found := lokec.query_source(session, snapshot, file)
	// The root's program may not read this document at all, as when it is
	// excluded from its package; then nothing about it is known.
	if !captured || !loaded || !found || source.text != doc.text {
		send_result(s, request.id, "null")
		return
	}
	result := "null"
	switch request.kind {
	case .Hover:
		if at, ok := symbol_at(s, session, snapshot, file, doc.text, request.position); ok {
			result = hover(s, session, at)
		} else {
			result = hover_operation(s, session, snapshot, file, doc.text, request.position)
		}
	case .Definition:
		if at, ok := symbol_at(s, session, snapshot, file, doc.text, request.position); ok {
			location, defined := lokec.query_definition(session, at.symbol)
			if !defined { location, defined = lokec.query_import(session, at.symbol) }
			if defined {
				if path, range, placed := place(s, session, snapshot, location, context.temp_allocator); placed {
					b := strings.builder_make(context.temp_allocator)
					write_location(s, &b, path, range)
					result = strings.to_string(b)
				}
			}
		}
	case .Highlight:
		result = highlights(s, session, snapshot, file, doc.text, request.position)
	case .Document_Symbol:
		result = document_symbols(s, session, snapshot, file, doc)
	case .Completion:
		result = completion(s, session, snapshot, file, doc.text, request.position)
	case .Signature_Help:
		result = signature_help(s, session, snapshot, file, doc.text, request.position)
	case .References:
		result = references(s, session, snapshot, file, doc.text, request.position, request.include_declaration)
	case .Implementation:
		result = implementations(s, session, snapshot, file, doc.text, request.position)
	case .Prepare_Calls:
		result = prepare_calls(s, session, snapshot, file, doc.text, request.position)
	case .Code_Action:
		result = code_actions(s, doc.root, doc, Range{request.position, request.end})
	case .Prepare_Rename, .Rename:
		failure: string
		if request.kind == .Rename {
			result, failure = rename(s, session, snapshot, file, doc.text, request.position, request.text)
		} else {
			result, failure = prepare_rename(s, session, snapshot, file, doc.text, request.position)
		}
		if failure != "" {
			send_error(s, request.id, REQUEST_FAILED, failure)
			return
		}
	case .Documentation, .Workspace_Symbol, .Incoming_Calls, .Outgoing_Calls:
		// Answered without the document's snapshot.
	}
	send_result(s, request.id, result)
}

// The binding written at `position`, or just before it: a cursor placed at the
// end of a name still means that name.
symbol_at :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, text: string, position: Position) -> (lokec.Query_Position, bool) {
	offset := position_to_offset(text, position, s.utf8_positions)
	if at, found := lokec.query_at(session, snapshot, file, u32(offset)); found && at.symbol.id != lokec.INVALID_SYMBOL {
		return at, true
	}
	if offset > 0 && lokec.is_ident_part(text[offset - 1]) {
		if at, found := lokec.query_at(session, snapshot, file, u32(offset - 1)); found && at.symbol.id != lokec.INVALID_SYMBOL {
			return at, true
		}
	}
	return {}, false
}

// The binding's declaration as code, then the comments written above it.
@(private = "file")
hover :: proc(s: ^Server, session: ^lokec.Compilation_Session, at: lokec.Query_Position) -> string {
	symbol, found := lokec.query_symbol(session, at.symbol)
	if !found { return "null" }
	documentation, _ := lokec.query_documentation(session, at.symbol, context.temp_allocator)
	return hover_text(s, session, at.location, declaration_text(session, symbol), documentation)
}

// A member no symbol stands for, as `text.bytes()` or `value.as(.some)`: what
// completion shows of it.
@(private = "file")
hover_operation :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, text: string, position: Position) -> string {
	offset := position_to_offset(text, position, s.utf8_positions)
	lo, hi := offset, offset
	for lo > 0 && lokec.is_ident_part(text[lo - 1]) { lo -= 1 }
	for hi < len(text) && lokec.is_ident_part(text[hi]) { hi += 1 }
	operand, selected := lokec.query_selector_operand(session, snapshot, file, u32(lo))
	if !selected { return "null" }
	members, _ := lokec.query_members(session, operand, file, context.temp_allocator)
	for member in members {
		if member.name == text[lo:hi] && member.signature != "" {
			location := lokec.Query_Location{snapshot.id, lokec.Span{file, u32(lo), u32(hi)}}
			return hover_text(s, session, location, fmt.tprintf("%s :: %s", member.name, member.signature), "")
		}
	}
	return "null"
}

// `code`, then its documentation.
@(private = "file")
hover_text :: proc(s: ^Server, session: ^lokec.Compilation_Session, at: lokec.Query_Location, code, documentation: string) -> string {
	value := s.markdown_hover ? fmt.tprintf("```loke\n%s\n```", code) : code
	if documentation != "" { value = fmt.tprintf("%s\n\n%s", value, documentation) }
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"contents":{{"kind":"%s","value":`, s.markdown_hover ? "markdown" : "plaintext")
	write_json_string(&b, value)
	strings.write_string(&b, "}")
	if _, range, placed := place(s, session, lokec.Compilation_Snapshot{at.snapshot}, at, context.temp_allocator); placed {
		strings.write_string(&b, `,"range":`)
		write_range(&b, range)
	}
	strings.write_string(&b, "}")
	return strings.to_string(b)
}

// How a binding reads in a hover. A procedure shows its signature under what
// the compiler inferred of it, as its interface file does; a type or constant
// its declaration; and anything else its name and recorded type.
@(private = "file")
declaration_text :: proc(session: ^lokec.Compilation_Session, symbol: lokec.Query_Symbol) -> string {
	#partial switch symbol.kind {
	case .Proc, .Proc_Group, .Builtin:
		signatures, _ := lokec.query_signatures(session, symbol.handle)
		lines := make([dynamic]string, context.temp_allocator)
		for signature in signatures {
			name := symbol.name
			if member, found := lokec.query_symbol(session, signature.symbol); found { name = member.name }
			for fact in lokec.query_inferred(session, signature.symbol, context.temp_allocator) {
				append(&lines, fmt.tprintf("// inferred: %s", fact))
			}
			append(&lines, fmt.tprintf("%s :: %s", name, signature.text))
		}
		if len(lines) > 0 { return strings.join(lines[:], "\n", context.temp_allocator) }
	case .Type, .Const:
		if written, found := written_text(session, symbol.extent); found {
			lines := strings.split_lines(written, context.temp_allocator)
			if symbol.kind == .Type && len(lines) > HOVER_LINES {
				return fmt.tprintf("%s\n\t...", strings.join(lines[:HOVER_LINES], "\n", context.temp_allocator))
			}
			// A generic parameter's declaration is its name alone.
			if symbol.kind == .Type || len(lines) == 1 && symbol.extent != symbol.definition { return written }
		}
	case .Package_Alias:
		return fmt.tprintf("package %s", symbol.name)
	case .Variant:
		// As it is constructed: `Shape.circle(f64)`, `Option.none`.
		parent, _ := lokec.query_symbol(session, symbol.parent)
		payload, _ := lokec.query_type(session, symbol.type)
		text := payload.name
		if written, found := written_text(session, symbol.extent); found && text == "" {
			// A generic union's own payload is only written.
			if colon := strings.index_byte(written, ':'); colon >= 0 { text = strings.trim_space(written[colon + 1:]) }
		}
		return fmt.tprintf(text == "" ? "%s.%s%s" : "%s.%s(%s)", parent.name, symbol.name, text)
	}
	if type, found := lokec.query_type(session, symbol.type); found && type.name != "" && symbol.kind != .Type {
		return fmt.tprintf("%s: %s", symbol.name, type.name)
	}
	return symbol.name
}

// The source text of a location, without the `;` that ends a statement.
@(private = "file")
written_text :: proc(session: ^lokec.Compilation_Session, location: lokec.Query_Location) -> (string, bool) {
	span := location.span
	if span.file == lokec.NO_FILE { return "", false }
	source, found := lokec.query_source(session, lokec.Compilation_Snapshot{location.snapshot}, span.file)
	if !found || int(span.hi) > len(source.text) || span.lo >= span.hi { return "", false }
	return strings.trim_right(strings.trim_space(source.text[span.lo:span.hi]), ";"), true
}

// LSP `SymbolKind` values.
Lsp_Symbol_Kind :: enum {
	Class = 5, Field = 8, Enum = 10, Interface = 11, Function = 12, Variable = 13,
	Constant = 14, Enum_Member = 22, Struct = 23,
}

// The kind as the client can show it: the kinds after `Array` have an older
// equivalent for clients that do not list them.
client_kind :: proc(s: ^Server, kind: Lsp_Symbol_Kind) -> int {
	if int(kind) in s.symbol_kinds { return int(kind) }
	#partial switch kind {
	case .Struct:      return int(Lsp_Symbol_Kind.Class)
	case .Enum_Member: return int(Lsp_Symbol_Kind.Constant)
	}
	return int(kind)
}

@(private = "file")
Outline_Entry :: struct {
	symbol:   lokec.Query_Symbol,
	kind:     Lsp_Symbol_Kind,
	detail:   string,
	range, selection: Range,
	children: [dynamic]int,
	nested:   bool,
}

// The file's package-level declarations, with the fields of its records and the
// members of its enums inside them. Parameters and locals are left out.
@(private = "file")
document_symbols :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, doc: ^Document) -> string {
	handles, _ := lokec.query_symbols(session, snapshot, file)
	source, _ := lokec.query_source(session, snapshot, file)
	span_range :: proc(s: ^Server, source: lokec.Query_Source, span: lokec.Span) -> Range {
		return {offset_to_position(source.text, source.line_starts, span.lo, s.utf8_positions), offset_to_position(source.text, source.line_starts, max(span.hi, span.lo), s.utf8_positions)}
	}
	entries := make([dynamic]Outline_Entry, context.temp_allocator)
	slot_of := make(map[lokec.Symbol_Id]int, context.temp_allocator)
	for handle in handles {
		symbol, found := lokec.query_symbol(session, handle)
		if !found || symbol.extent.span.file != file || is_local(session, symbol) { continue }
		kind, listed := outline_kind(session, symbol)
		if !listed { continue }
		slot_of[handle.id] = len(entries)
		// Only the hierarchical form shows a detail.
		append(&entries, Outline_Entry{
			symbol = symbol, kind = kind, detail = symbol_detail(session, symbol) if s.hierarchical_symbols else "",
			range = span_range(s, source, symbol.extent.span), selection = span_range(s, source, symbol.definition.span),
			children = make([dynamic]int, context.temp_allocator),
		})
	}
	for &entry, index in entries {
		if parent, found := slot_of[entry.symbol.parent.id]; found && entry.symbol.parent.id != lokec.INVALID_SYMBOL {
			append(&entries[parent].children, index)
			entry.nested = true
		}
	}
	top := make([dynamic]int, context.temp_allocator)
	for entry, index in entries { if !entry.nested { append(&top, index) } }
	b := strings.builder_make(context.temp_allocator)
	if s.hierarchical_symbols {
		write_symbol_list(s, &b, entries[:], top[:])
	} else {
		strings.write_byte(&b, '[')
		first := true
		write_symbol_information(s, &b, entries[:], top[:], doc, "", &first)
		strings.write_byte(&b, ']')
	}
	return strings.to_string(b)
}

// The most matches `workspace/symbol` answers with.
WORKSPACE_SYMBOLS :: 100

// `SymbolInformation[]`: the declarations outside procedures, in every checked
// program but not the bundled library, whose names hold `query` in any case. A
// name that is the query comes first, then one that starts with it.
@(private = "file")
workspace_symbols :: proc(s: ^Server, query: string) -> string {
	Match :: struct { rank: int, name, container, path: string, kind: Lsp_Symbol_Kind, range: Range }
	wanted := strings.to_lower(query, context.temp_allocator)
	matches := make([dynamic]Match, context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	for _, root in s.roots {
		session := &root.session
		snapshot := lokec.session_snapshot(session) or_continue
		for file := u32(0); ; file += 1 {
			source := lokec.query_source(session, snapshot, file) or_break
			if source.bundled { continue }
			handles, _ := lokec.query_symbols(session, snapshot, file)
			for handle in handles {
				symbol := lokec.query_symbol(session, handle) or_continue
				name := strings.to_lower(symbol.name, context.temp_allocator)
				at := strings.index(name, wanted)
				if at < 0 || is_local(session, symbol) { continue }
				kind := outline_kind(session, symbol) or_continue
				path, range := place(s, session, snapshot, symbol.definition, context.temp_allocator) or_continue
				if !first_sighting(&seen, lokec.dir_key(path), symbol.definition.span.lo) { continue }
				container := ""
				if parent, found := lokec.query_symbol(session, symbol.parent); found { container = parent.name }
				append(&matches, Match{name == wanted ? 0 : at == 0 ? 1 : 2, symbol.name, container, path, kind, range})
			}
		}
	}
	slice.sort_by(matches[:], proc(a, b: Match) -> bool {
		if a.rank != b.rank { return a.rank < b.rank }
		if a.name != b.name { return a.name < b.name }
		if a.path != b.path { return a.path < b.path }
		return a.range.start.line < b.range.start.line
	})
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '[')
	for match, index in matches[:min(len(matches), WORKSPACE_SYMBOLS)] {
		if index > 0 { strings.write_byte(&b, ',') }
		write_symbol(s, &b, match.name, match.container, match.path, match.kind, match.range)
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

// One `SymbolInformation`.
@(private = "file")
write_symbol :: proc(s: ^Server, b: ^strings.Builder, name, container, path: string, kind: Lsp_Symbol_Kind, range: Range) {
	strings.write_string(b, `{"name":`)
	write_json_string(b, name)
	fmt.sbprintf(b, `,"kind":%d,"location":`, client_kind(s, kind))
	write_location(s, b, path, range)
	if container != "" {
		strings.write_string(b, `,"containerName":`)
		write_json_string(b, container)
	}
	strings.write_byte(b, '}')
}

// Parameters, generic ones included, locals, and anything declared in a procedure body.
is_local :: proc(session: ^lokec.Compilation_Session, symbol: lokec.Query_Symbol) -> bool {
	if symbol.scope.span.file != lokec.NO_FILE { return true }
	current := symbol
	for _ in 0 ..< 64 {
		if current.parent.id == lokec.INVALID_SYMBOL { return false }
		parent, found := lokec.query_symbol(session, current.parent)
		if !found { return false }
		if parent.kind == .Proc || parent.kind == .Proc_Group { return true }
		current = parent
	}
	return true
}

outline_kind :: proc(session: ^lokec.Compilation_Session, symbol: lokec.Query_Symbol) -> (Lsp_Symbol_Kind, bool) {
	#partial switch symbol.kind {
	case .Proc, .Proc_Group: return .Function, true
	case .Var:               return .Variable, true
	case .Const:             return .Constant, true
	case .Field:             return .Field, true
	case .Enum_Member, .Variant: return .Enum_Member, true
	case .Type:
		type, _ := lokec.query_type(session, symbol.type)
		#partial switch type.kind {
		case .Struct:    return .Struct, true
		case .Enum:      return .Enum, true
		case .Interface: return .Interface, true
		}
		return .Class, true
	}
	return {}, false
}

@(private = "file")
sort_by_position :: proc(entries: []Outline_Entry, slots: []int) {
	context.user_ptr = raw_data(entries)
	slice.sort_by(slots, proc(a, b: int) -> bool {
		entries := ([^]Outline_Entry)(context.user_ptr)
		x, y := entries[a].range.start, entries[b].range.start
		return x.line < y.line || (x.line == y.line && x.character < y.character)
	})
}

// `DocumentSymbol[]`.
@(private = "file")
write_symbol_list :: proc(s: ^Server, b: ^strings.Builder, entries: []Outline_Entry, slots: []int) {
	sort_by_position(entries, slots)
	strings.write_byte(b, '[')
	for slot, index in slots {
		entry := entries[slot]
		if index > 0 { strings.write_byte(b, ',') }
		strings.write_string(b, `{"name":`)
		write_json_string(b, entry.symbol.name)
		if entry.detail != "" {
			strings.write_string(b, `,"detail":`)
			write_json_string(b, entry.detail)
		}
		fmt.sbprintf(b, `,"kind":%d,"range":`, client_kind(s, entry.kind))
		write_range(b, entry.range)
		strings.write_string(b, `,"selectionRange":`)
		write_range(b, entry.selection)
		if len(entry.children) > 0 {
			strings.write_string(b, `,"children":`)
			write_symbol_list(s, b, entries, entry.children[:])
		}
		strings.write_byte(b, '}')
	}
	strings.write_byte(b, ']')
}

// `SymbolInformation[]`, for a client without hierarchical symbols: the same
// entries, each naming its container.
@(private = "file")
write_symbol_information :: proc(s: ^Server, b: ^strings.Builder, entries: []Outline_Entry, slots: []int, doc: ^Document, container: string, first: ^bool) {
	sort_by_position(entries, slots)
	for slot in slots {
		entry := entries[slot]
		if !first^ { strings.write_byte(b, ',') }
		first^ = false
		write_symbol(s, b, entry.symbol.name, container, doc.path, entry.kind, entry.range)
		write_symbol_information(s, b, entries, entry.children[:], doc, entry.symbol.name, first)
	}
}
