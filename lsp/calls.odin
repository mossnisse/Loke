// The call hierarchy and go-to-implementation, across every program the server
// checks. Like references, both come from what the checks recorded. A caller is
// the declaration outside procedures that holds a use, so a procedure that passes
// another as a value is listed as calling it: leaving it out would hide who has
// it called (comments.md "Callers in the call hierarchy").
package lsp

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

import lokec "../src"

// A declaration at one end of a call, and where the calls are written.
@(private = "file")
Call_End :: struct {
	place:  Found_Location,
	item:   string, // `CallHierarchyItem`
	ranges: [dynamic]Range,
}

// Collects the calls of one answer: by declaration, each written call once.
@(private = "file")
Call_List :: struct {
	s:       ^Server,
	ends:    [dynamic]Call_End,
	slots:   map[string]int, // into `ends`, by path key and offset
	seen:    map[string]bool,
}

// `callHierarchy/incomingCalls` and `outgoingCalls` name a declaration by an
// item an earlier answer gave, whose file need not be open.
queue_item_request :: proc(s: ^Server, id: json.Value, kind: Request_Kind, params: json.Value) {
	item := member(params, "item")
	uri, has_uri := member_string(item, "uri")
	path, is_file := uri_to_path(uri, context.temp_allocator)
	if !has_uri || !is_file {
		send_error(s, id, INVALID_PARAMS, "`item` is not one `textDocument/prepareCallHierarchy` answered")
		return
	}
	request := new_request(id, kind, path)
	request.position = json_position(member(member(item, "selectionRange"), "start"))
	append(&s.pending, request)
}

// The procedure at the position, as the one item the calls are asked of.
prepare_calls :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, text: string, position: Position) -> string {
	at, found := symbol_at(s, session, snapshot, file, text, position)
	if !found { return "null" }
	symbol, known := lokec.query_symbol(session, at.symbol)
	if !known || !is_procedure(symbol) { return "null" }
	_, item, written := call_item(s, session, snapshot, at.symbol)
	return fmt.tprintf("[%s]", item) if written else "null"
}

incoming_calls :: proc(s: ^Server, path: string, position: Position) -> string {
	target, found := item_target(s, path, position)
	if !found { return "null" }
	list := call_list(s)
	for _, root in s.roots {
		snapshot, handle, _, same := binding_in(root, target)
		if !same { continue }
		session := &root.session
		uses := lokec.query_references(session, handle) or_continue
		defer delete(uses)
		callers := make(map[u32][]lokec.Query_Symbol, context.temp_allocator)
		for use in uses {
			file := use.span.file
			if file not_in callers { callers[file] = file_declarations(session, snapshot, file) }
			if caller, held := innermost(callers[file], use.span.lo); held {
				add_call(&list, session, snapshot, caller.handle, use)
			}
		}
	}
	return write_calls(&list, "from")
}

outgoing_calls :: proc(s: ^Server, path: string, position: Position) -> string {
	target, found := item_target(s, path, position)
	if !found { return "null" }
	list := call_list(s)
	for _, root in s.roots {
		snapshot, handle, _, same := binding_in(root, target)
		if !same { continue }
		session := &root.session
		extent := (lokec.query_symbol(session, handle) or_continue).extent.span
		source := lokec.query_source(session, snapshot, extent.file) or_continue
		tokens := lokec.lex_text(source.text)
		defer delete(tokens)
		for token in tokens {
			if token.kind != .Ident || token.lo < extent.lo || token.hi > extent.hi { continue }
			at := lokec.query_at(session, snapshot, extent.file, token.lo) or_continue
			callee := lokec.query_symbol(session, at.symbol) or_continue
			// The token must be the name itself, and not where it is declared.
			written := lokec.Span{file = extent.file, lo = token.lo, hi = token.hi}
			if !is_procedure(callee) || at.location.span != written || callee.definition.span == written { continue }
			add_call(&list, session, snapshot, at.symbol, at.location)
		}
	}
	return write_calls(&list, "to")
}

// `Location[]`: the declared types some program needed to satisfy the interface
// at the position, for a bound, an assertion, or a `dyn` conversion. Satisfaction
// is structural, so a type nothing uses as the interface is not listed.
implementations :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32, text: string, position: Position) -> string {
	target, found := find_target(s, session, snapshot, file, text, position)
	if !found || !target.defined { return "null" }
	if type, typed := lokec.query_type(session, target.symbol.type); !typed || type.kind != .Interface { return "null" }
	locations := make([dynamic]Found_Location, context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	for _, root in s.roots {
		root_snapshot, handle, _, same := binding_in(root, target)
		if !same { continue }
		for type in lokec.query_implementations(&root.session, handle, context.temp_allocator) {
			definition := lokec.query_definition(&root.session, type) or_continue
			add_location(s, &locations, &seen, &root.session, root_snapshot, definition)
		}
	}
	return location_list(s, locations[:])
}

@(private = "file")
is_procedure :: proc(symbol: lokec.Query_Symbol) -> bool {
	return symbol.kind == .Proc || symbol.kind == .Proc_Group
}

// The binding an item names, in the first program that has one declared there.
@(private = "file")
item_target :: proc(s: ^Server, path: string, position: Position) -> (target: Target, found: bool) {
	for _, root in s.roots {
		if root.unconfigured { continue }
		snapshot := lokec.session_snapshot(&root.session) or_continue
		file := lokec.query_file(&root.session, snapshot, path) or_continue
		source := lokec.query_source(&root.session, snapshot, file) or_continue
		target = find_target(s, &root.session, snapshot, file, source.text, position) or_continue
		if target.defined && is_procedure(target.symbol) { return target, true }
	}
	return {}, false
}

// The file's declarations outside procedures that can hold a use of their own.
// A record's field is not one: the record is.
@(private = "file")
file_declarations :: proc(session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, file: u32) -> []lokec.Query_Symbol {
	out := make([dynamic]lokec.Query_Symbol, context.temp_allocator)
	handles, _ := lokec.query_symbols(session, snapshot, file)
	for handle in handles {
		symbol := lokec.query_symbol(session, handle) or_continue
		if symbol.kind == .Field || symbol.kind == .Enum_Member || symbol.kind == .Variant || is_local(session, symbol) { continue }
		if _, listed := outline_kind(session, symbol); listed { append(&out, symbol) }
	}
	return out[:]
}

@(private = "file")
innermost :: proc(declarations: []lokec.Query_Symbol, offset: u32) -> (best: lokec.Query_Symbol, found: bool) {
	for symbol in declarations {
		span := symbol.extent.span
		if offset < span.lo || offset >= span.hi { continue }
		if !found || span.hi - span.lo < best.extent.span.hi - best.extent.span.lo { best, found = symbol, true }
	}
	return
}

// A declaration as a `CallHierarchyItem`, and where its name is written.
@(private = "file")
call_item :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, handle: lokec.Symbol_Handle) -> (at: Found_Location, item: string, ok: bool) {
	symbol := lokec.query_symbol(session, handle) or_return
	definition := lokec.query_definition(session, handle) or_return
	kind := outline_kind(session, symbol) or_return
	path, selection := place(s, session, snapshot, definition, context.temp_allocator) or_return
	_, range := place(s, session, snapshot, symbol.extent, context.temp_allocator) or_return
	at = Found_Location{lokec.dir_key(path), path, definition.span.lo, selection}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"name":`)
	write_json_string(&b, symbol.name)
	fmt.sbprintf(&b, `,"kind":%d,"detail":`, client_kind(s, kind))
	write_json_string(&b, symbol_detail(session, symbol))
	strings.write_string(&b, `,"uri":`)
	write_json_string(&b, uri_for(s, at.key, path))
	strings.write_string(&b, `,"range":`)
	write_range(&b, range)
	strings.write_string(&b, `,"selectionRange":`)
	write_range(&b, selection)
	strings.write_byte(&b, '}')
	return at, strings.to_string(b), true
}

@(private = "file")
call_list :: proc(s: ^Server) -> Call_List {
	return Call_List{
		s = s, ends = make([dynamic]Call_End, context.temp_allocator),
		slots = make(map[string]int, context.temp_allocator), seen = make(map[string]bool, context.temp_allocator),
	}
}

// Adds a call written at `use`, whose other end is `handle`.
@(private = "file")
add_call :: proc(list: ^Call_List, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, handle: lokec.Symbol_Handle, use: lokec.Query_Location) {
	path, range, placed := place(list.s, session, snapshot, use, context.temp_allocator)
	if !placed { return }
	at, item, written := call_item(list.s, session, snapshot, handle)
	if !written || !first_sighting(&list.seen, lokec.dir_key(path), use.span.lo) { return }
	identity := fmt.tprintf("%s\x00%d", at.key, at.lo)
	slot, known := list.slots[identity]
	if !known {
		slot = len(list.ends)
		list.slots[identity] = slot
		append(&list.ends, Call_End{at, item, make([dynamic]Range, context.temp_allocator)})
	}
	append(&list.ends[slot].ranges, range)
}

// The calls, by where the other end is declared, each end under the name `end`.
@(private = "file")
write_calls :: proc(list: ^Call_List, end: string) -> string {
	slice.sort_by(list.ends[:], proc(a, b: Call_End) -> bool {
		if a.place.key != b.place.key { return a.place.key < b.place.key }
		return a.place.lo < b.place.lo
	})
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '[')
	for call, index in list.ends {
		slice.sort_by(call.ranges[:], proc(a, b: Range) -> bool {
			if a.start.line != b.start.line { return a.start.line < b.start.line }
			return a.start.character < b.start.character
		})
		if index > 0 { strings.write_byte(&b, ',') }
		fmt.sbprintf(&b, `{{"%s":%s,"fromRanges":[`, end, call.item)
		for range, slot in call.ranges {
			if slot > 0 { strings.write_byte(&b, ',') }
			write_range(&b, range)
		}
		strings.write_string(&b, "]}")
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}
