// Read-only views of the current compilation. All handles carry a snapshot ID;
// no query resolves a name, checks syntax, or exposes a mutable semantic node.
package lokec

import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"

Snapshot_Id :: distinct u64
Compilation_Snapshot :: struct { id: Snapshot_Id }
Symbol_Handle :: struct { snapshot: Snapshot_Id, id: Symbol_Id }
Type_Handle :: struct { snapshot: Snapshot_Id, id: Type_Id }
Query_Location :: struct { snapshot: Snapshot_Id, span: Span }

// `bundled` marks a file of the library shipped with the compiler, `base:` or
// `core:`, which no editor operation should rewrite.
Query_Source :: struct { path, text: string, line_starts: []u32, bundled: bool }
Query_Symbol :: struct {
	handle: Symbol_Handle,
	name: string,
	kind: Symbol_Kind,
	type: Type_Handle,
	definition: Query_Location,
	// The whole written declaration, from its first attribute through its end:
	// `name :: value`, a field, an enum member, or a parameter. It contains
	// `definition` and has no span exactly when `definition` has none.
	extent: Query_Location,
	// The innermost other written binding whose extent contains this one's:
	// the record or enum of a field or member, the procedure of a parameter,
	// local, or loop binding. Zero for a package-level declaration or a method.
	parent: Symbol_Handle,
	// The type an `impl` or `extend` member belongs to; zero otherwise.
	owner: Type_Handle,
	// The declaration is an item a doc comment can document (design.md "Doc
	// comments"), so the comments above `extent` are its documentation.
	documentable: bool,
	// Where a local, parameter, or loop binding can be named: the innermost
	// block, statement, or procedure holding its name, or a `foreach` binding's
	// loop body; the whole declaration for its generic parameter. No span otherwise.
	scope: Query_Location,
}
Query_Type :: struct {
	name: string,
	kind: Type_Kind,
	element: Type_Handle,
	fields: []Symbol_Handle,
}
// `parameters` holds each parameter's name, empty when it has none.
Query_Signature :: struct {
	symbol: Symbol_Handle,
	text: string,
	parameters: []string,
}
Query_Note :: struct { location: Query_Location, message: string }
Query_Diagnostic :: struct {
	severity: Severity,
	code, message, label: string,
	location: Query_Location,
	notes: []Query_Note,
	fixes: []Fix,
}
// `type_value` is set when the node denotes `type` itself, as `Color` in
// `Color.Red`, rather than a value of it. `label` is set at a name that declares
// something with no symbol, a parameter of a procedure type for one, so that it
// is no use of another binding.
Query_Position :: struct { location: Query_Location, symbol: Symbol_Handle, type: Type_Handle, type_value, label: bool }
// One name that may follow `operand.`. A union variant's type is its payload's, or
// zero when it has none. An operation the compiler checks itself, such as
// `text.copy()`, has no symbol: `signature` says what it is.
Query_Member :: struct { name: string, symbol: Symbol_Handle, type: Type_Handle, variant: bool, signature: string }

@(private = "file")
snapshot_counter: u64
next_snapshot_id :: proc() -> Snapshot_Id {
	// Process-wide identity also rejects handles from other sessions or from a
	// session destroyed and recreated at the same address.
	return Snapshot_Id(sync.atomic_add(&snapshot_counter, 1) + 1)
}

invalidate_session_snapshot :: proc(s: ^Compilation_Session) {
	s.snapshot, s.ready, s.queries_ready = 0, false, false
	virtual.arena_destroy(&s.query_arena)
	s.queries = {}
}

// Later diagnostics of the check a captured snapshot belongs to.
@(private)
refresh_snapshot_diagnostics :: proc(s: ^Compilation_Session) {
	if !s.queries_ready { return }
	context.allocator = virtual.arena_allocator(&s.query_arena)
	build_query_diagnostics(s)
}

// Capture views once, on demand, including after failed initialization/checking.
// Later calls and every query only read, so several threads may share them;
// keep it that way (compiler-architecture.md "Snapshots and queries").
// Returned strings/slices are borrowed and read-only until invalidation.
session_snapshot :: proc(s: ^Compilation_Session) -> (Compilation_Snapshot, bool) {
	if !s.initialized || s.snapshot == 0 { return {}, false }
	if !s.queries_ready {
		build_snapshot_queries(s)
		s.queries_ready = true
	}
	return Compilation_Snapshot{s.snapshot}, true
}

@(private = "file")
valid_snapshot :: proc(s: ^Compilation_Session, id: Snapshot_Id) -> bool {
	return s.initialized && s.queries_ready && id == s.snapshot
}

query_source :: proc(s: ^Compilation_Session, snapshot: Compilation_Snapshot, file: u32) -> (Query_Source, bool) {
	if !valid_snapshot(s, snapshot.id) || int(file) >= len(s.compiler.sources) { return {}, false }
	source := s.compiler.sources[file]
	bundled := false
	if pkg := package_of(&s.compiler, s.queries.packages[file]); pkg != nil {
		bundled = is_bundled_key(pkg.key)
	}
	return Query_Source{source.path, source.text, source.line_starts, bundled}, true
}

query_file :: proc(s: ^Compilation_Session, snapshot: Compilation_Snapshot, path: string) -> (u32, bool) {
	if !valid_snapshot(s, snapshot.id) { return 0, false }
	file, found := s.queries.files[path_key(path)]
	return file, found
}

// In the order `lokec` prints them, each mistake once, with the notes of its repeats.
query_diagnostics :: proc(s: ^Compilation_Session, snapshot: Compilation_Snapshot) -> ([]Query_Diagnostic, bool) {
	if !valid_snapshot(s, snapshot.id) { return nil, false }
	return s.queries.diagnostics, true
}

// All source-backed bindings in a file, including locals/fields/parameters,
// once per written definition. Missing or uncollected declarations are omitted.
query_symbols :: proc(s: ^Compilation_Session, snapshot: Compilation_Snapshot, file: u32) -> ([]Symbol_Handle, bool) {
	if !valid_snapshot(s, snapshot.id) || int(file) >= len(s.queries.documents) { return nil, false }
	return s.queries.documents[file][:], true
}

// A handle names something of this snapshot, or nothing: its ID is not checked
// against another snapshot's tables.
@(private = "file")
valid_symbol :: proc(s: ^Compilation_Session, handle: Symbol_Handle) -> bool {
	return valid_snapshot(s, handle.snapshot) && handle.id != INVALID_SYMBOL && int(handle.id) < len(s.queries.symbols)
}

@(private = "file")
valid_type :: proc(s: ^Compilation_Session, handle: Type_Handle) -> bool {
	return valid_snapshot(s, handle.snapshot) && handle.id != INVALID_TYPE && int(handle.id) < len(s.queries.types)
}

query_symbol :: proc(s: ^Compilation_Session, handle: Symbol_Handle) -> (Query_Symbol, bool) {
	if !valid_symbol(s, handle) { return {}, false }
	return s.queries.symbols[handle.id], true
}

query_type :: proc(s: ^Compilation_Session, handle: Type_Handle) -> (Query_Type, bool) {
	if !valid_type(s, handle) { return {}, false }
	return s.queries.types[handle.id], true
}

query_definition :: proc(s: ^Compilation_Session, handle: Symbol_Handle) -> (Query_Location, bool) {
	if !valid_symbol(s, handle) { return {}, false }
	id := s.queries.canonical[handle.id]
	location := s.queries.symbols[id].definition
	return location, location.span.file != NO_FILE
}

// The import that binds a package's name, for a name written only as the last
// element of its path, which has no definition of its own.
query_import :: proc(s: ^Compilation_Session, handle: Symbol_Handle) -> (Query_Location, bool) {
	if !valid_symbol(s, handle) || s.queries.symbols[handle.id].kind != .Package_Alias { return {}, false }
	return Query_Location{s.snapshot, s.compiler.symbols[handle.id].span}, true
}

// Exact binding identity, not matching spelling. The caller owns the array.
query_references :: proc(s: ^Compilation_Session, handle: Symbol_Handle, include_definition := false) -> ([]Query_Location, bool) {
	if !valid_symbol(s, handle) { return nil, false }
	id := s.queries.canonical[handle.id]
	out := make([dynamic]Query_Location)
	seen := make(map[Span]bool)
	defer delete(seen)
	if location := s.queries.symbols[id].definition; include_definition && location.span.file != NO_FILE {
		append(&out, location)
		seen[location.span] = true
	}
	for occurrences in s.queries.occurrences {
		for occurrence in occurrences {
			if occurrence.reference && occurrence.symbol != INVALID_SYMBOL &&
			   s.queries.canonical[occurrence.symbol] == id && !seen[occurrence.span] {
				append(&out, Query_Location{s.snapshot, occurrence.span})
				seen[occurrence.span] = true
			}
		}
	}
	return out[:], true
}

// The declared types the program needed to satisfy the interface, for a bound, an
// assertion, or a `dyn` conversion: satisfaction is structural (design.md
// "Interfaces as reusable constraints"), so nothing else says which were meant
// to. Each written type once, in no order; an undeclared one, such as `int`, is
// left out. The caller owns the array.
query_implementations :: proc(s: ^Compilation_Session, handle: Symbol_Handle, allocator := context.allocator) -> []Symbol_Handle {
	if !valid_symbol(s, handle) { return nil }
	canonical := s.queries.canonical
	out := make([dynamic]Symbol_Handle, allocator)
	seen := make(map[Symbol_Id]bool)
	defer delete(seen)
	for subject in s.compiler.interface_subjects {
		if canonical[subject.interface] != canonical[handle.id] { continue }
		type := canonical[s.compiler.types[subject.type].symbol]
		if type == INVALID_SYMBOL || seen[type] || s.queries.symbols[type].definition.span.file == NO_FILE { continue }
		seen[type] = true
		append(&out, Symbol_Handle{s.snapshot, type})
	}
	return out[:]
}

// The binding's doc comment (design.md "Doc comments"), as `-doc` shows
// it. The caller owns the text. False when there are none.
query_documentation :: proc(s: ^Compilation_Session, handle: Symbol_Handle, allocator := context.allocator) -> (string, bool) {
	symbol, found := query_symbol(s, handle)
	if builtin := predeclared_builtin(&s.compiler, handle.id); found && builtin.about != "" { return strings.clone(builtin.about, allocator), true }
	if !found || !symbol.documentable { return "", false }
	context.allocator = allocator
	text := doc_comment(&s.compiler, symbol.extent.span)
	return text, text != ""
}

// What the compiler inferred of a procedure, one phrase each, as its interface
// file shows them (`inferred_facts`). The caller owns the phrases.
query_inferred :: proc(s: ^Compilation_Session, handle: Symbol_Handle, allocator := context.allocator) -> []string {
	if !valid_symbol(s, handle) { return nil }
	return inferred_facts(&s.compiler, handle.id, allocator)
}

// A procedure group returns its available members. A generic template supplies
// written syntax; erroneous/unresolved signatures are absent.
query_signatures :: proc(s: ^Compilation_Session, handle: Symbol_Handle) -> ([]Query_Signature, bool) {
	if !valid_symbol(s, handle) { return nil, false }
	signatures := s.queries.signatures[handle.id]
	return signatures[:], len(signatures) > 0
}

// Byte offsets are half-open, as Span is. Choose the narrowest written node;
// do not fall back to a parent when that node is unresolved. Instantiations
// disagreeing at the same source position yield no symbol/type for that part.
query_at :: proc(s: ^Compilation_Session, snapshot: Compilation_Snapshot, file, offset: u32) -> (Query_Position, bool) {
	return occurrence_at(s, snapshot, s.queries.occurrences, file, offset)
}

@(private = "file")
occurrence_at :: proc(s: ^Compilation_Session, snapshot: Compilation_Snapshot, lists: [][dynamic]Query_Occurrence, file, offset: u32) -> (Query_Position, bool) {
	if source, found := query_source(s, snapshot, file); !found || int(offset) >= len(source.text) { return {}, false }
	// Syntax nests, so of the nodes starting at or before the offset, sorted by start
	// and then outermost first, the last one holding it is the narrowest.
	occurrences := lists[file][:]
	at, _ := slice.binary_search_by(occurrences, offset, proc(occurrence: Query_Occurrence, offset: u32) -> slice.Ordering {
		return occurrence.span.lo <= offset ? .Less : .Greater
	})
	at -= 1
	for at >= 0 && offset >= occurrences[at].span.hi { at -= 1 }
	if at < 0 { return {}, false }
	first := at
	for first > 0 && occurrences[first - 1].span == occurrences[at].span { first -= 1 }
	best := occurrences[first]
	symbol_conflict, type_conflict := false, false
	for occurrence in occurrences[first + 1:at + 1] {
		merge_occurrence(s, &best, occurrence, &symbol_conflict, &type_conflict)
	}
	if best.span.file == NO_FILE || (best.symbol == INVALID_SYMBOL && best.type == INVALID_TYPE && !best.label) { return {}, false }
	return Query_Position{
		Query_Location{s.snapshot, best.span}, Symbol_Handle{s.snapshot, best.symbol}, Type_Handle{s.snapshot, best.type},
		best.type_value && best.type != INVALID_TYPE, best.label,
	}, true
}

// A structural wrapper, or an unchecked generic template, may have no binding
// or type of its own. Merge known annotations, but never restore a conflicting
// specialization.
@(private = "file")
merge_occurrence :: proc(s: ^Compilation_Session, best: ^Query_Occurrence, occurrence: Query_Occurrence, symbol_conflict, type_conflict: ^bool) {
	best.type_value ||= occurrence.type_value
	best.label ||= occurrence.label
	if occurrence.type != INVALID_TYPE && !type_conflict^ {
		if best.type == INVALID_TYPE { best.type = occurrence.type }
		else if occurrence.type != best.type { best.type, type_conflict^ = INVALID_TYPE, true }
	}
	if occurrence.symbol != INVALID_SYMBOL && !symbol_conflict^ {
		if best.symbol == INVALID_SYMBOL { best.symbol = occurrence.symbol }
		else if s.queries.canonical[occurrence.symbol] != s.queries.canonical[best.symbol] {
			best.symbol, symbol_conflict^ = INVALID_SYMBOL, true
		}
	}
}

// The operand of the selector whose name holds the byte offset, as `query_at`
// would describe the operand itself, located at the name. Written parentheses
// are not part of the operand's recorded span, so the token before the `.`
// cannot locate it.
// Instantiations disagreeing about it yield no symbol/type for that part.
query_selector_operand :: proc(s: ^Compilation_Session, snapshot: Compilation_Snapshot, file, offset: u32) -> (Query_Position, bool) {
	return occurrence_at(s, snapshot, s.queries.operands, file, offset)
}

// Innermost first; a shadowed binding is omitted. A local is reachable from the
// end of its name, so its own initializer counts. With `named`, only the binding that
// name reaches, if any. The caller owns the array.
query_visible :: proc(s: ^Compilation_Session, snapshot: Compilation_Snapshot, file, offset: u32, named := "", allocator := context.allocator) -> ([]Symbol_Handle, bool) {
	source, found := query_source(s, snapshot, file)
	if !found || int(offset) > len(source.text) { return nil, false }
	c, q := &s.compiler, &s.queries
	pkg := package_of(c, q.packages[file])
	if pkg == nil || pkg.scope == nil { return nil, false }
	Local :: struct { size, lo: u32, id: Symbol_Id }
	locals := make([dynamic]Local, allocator)
	defer delete(locals)
	for handle in q.documents[file] {
		symbol := &q.symbols[handle.id]
		if named != "" && symbol.name != named { continue }
		scope, definition := symbol.scope.span, symbol.definition.span
		if scope.file != file || offset < definition.hi || offset < scope.lo || offset >= scope.hi { continue }
		append(&locals, Local{scope.hi - scope.lo, definition.lo, handle.id})
	}
	slice.sort_by(locals[:], proc(a, b: Local) -> bool {
		if a.size != b.size { return a.size < b.size }
		return a.lo > b.lo
	})
	out := make([dynamic]Symbol_Handle, allocator)
	seen := make(map[string]bool, allocator = allocator)
	defer delete(seen)
	for local in locals {
		name := q.symbols[local.id].name
		if seen[name] { continue }
		seen[name] = true
		append(&out, Symbol_Handle{s.snapshot, local.id})
	}
	// A name the program never spells is not interned, and a query interns none.
	wanted, spelled := c.identifier_by_name[named]
	for scope := pkg.scope; scope != nil; scope = scope.parent {
		if named != "" {
			id, bound := scope.names[wanted]
			if len(out) > 0 || !spelled { break }
			if bound && int(id) > 0 && int(id) < len(q.symbols) { append(&out, Symbol_Handle{s.snapshot, id}) }
			continue
		}
		start := len(out)
		for _, id in scope.names {
			if int(id) <= 0 || int(id) >= len(q.symbols) { continue }
			name := q.symbols[id].name
			if seen[name] || !identifier_spelling(name) { continue }
			seen[name] = true
			append(&out, Symbol_Handle{s.snapshot, id})
		}
		// A map has no order; declarations do.
		slice.sort_by(out[start:], proc(a, b: Symbol_Handle) -> bool { return a.id < b.id })
	}
	return out[:], true
}

// What may follow `operand.`, as compiler-architecture.md "Snapshots and queries"
// lists. One the checker contributes on demand appears once a lookup created it.
// The operand may lack a symbol or a type, as a position has either; one it has
// is this snapshot's. Sorted by name; the caller owns the array.
query_members :: proc(s: ^Compilation_Session, operand: Query_Position, file: u32, allocator := context.allocator) -> ([]Query_Member, bool) {
	if !valid_snapshot(s, operand.location.snapshot) || int(file) >= len(s.queries.packages) { return nil, false }
	if operand.symbol.id != INVALID_SYMBOL && !valid_symbol(s, operand.symbol) { return nil, false }
	if operand.type.id != INVALID_TYPE && !valid_type(s, operand.type) { return nil, false }
	m := Member_List{
		s = s, observer = s.queries.packages[file], out = make([dynamic]Query_Member, allocator),
		seen = make(map[string]bool, allocator = allocator),
	}
	defer delete(m.seen)
	c := &s.compiler
	alias := symbol_of(c, operand.symbol.id)
	switch {
	case alias != nil && alias.kind == .Package_Alias:
		if target := package_of(c, alias.pkg); target != nil && target.scope != nil {
			for _, id in target.scope.names {
				if symbol := symbol_of(c, id); symbol != nil && symbol.public && symbol.kind != .Package_Alias { list_member(&m, id, false) }
			}
		}
	case operand.type.id == INVALID_TYPE:
		delete(m.out)
		return nil, false
	case operand.type_value:
		subject := operand.type.id
		if info := underlying_info(c, subject); info != nil {
			#partial switch info.kind {
			case .Enum: for member in info.fields { list_member(&m, member, false) }
			case .Union: list_variants(&m, type_underlying(c, subject))
			}
		}
		list_type_members(&m, subject, false)
		list_operations(&m, subject, true)
	case:
		subjects := [2]Type_Id{operand.type.id, INVALID_TYPE}
		if info := underlying_info(c, operand.type.id); info != nil && (info.kind == .Pointer || info.kind == .Box) {
			subjects[1] = info.element
		}
		for subject in subjects {
			if subject == INVALID_TYPE { continue }
			list_fields(&m, subject)
			list_type_members(&m, subject, true)
			for kind in Adapter_Kind { list_member(&m, c.adapter_members[Adapter_Key{subject, kind, m.observer}], true) }
			list_operations(&m, subject, false)
		}
	}
	slice.sort_by(m.out[:], proc(a, b: Query_Member) -> bool { return a.name < b.name })
	return m.out[:], true
}

@(private = "file")
Member_List :: struct { s: ^Compilation_Session, observer: Package_Id, out: [dynamic]Query_Member, seen: map[string]bool }

// design.md "Compile-time reflection": an enum's members have no visibility of
// their own.
@(private = "file")
list_member :: proc(m: ^Member_List, id: Symbol_Id, methods: bool) {
	c := &m.s.compiler
	symbol := symbol_of(c, id)
	if symbol == nil || symbol.bound_excluded || symbol.superseded || (methods && !callable_on_value(c, symbol)) { return }
	if symbol.kind != .Enum_Member && symbol.pkg != m.observer && !symbol.public { return }
	if standard_format_hidden(c, symbol, m.observer) { return }
	add_member(m, identifier_text(c, symbol.name), id, symbol_value_type(symbol))
}

// A group is called on a value when one of its procedures is.
@(private = "file")
callable_on_value :: proc(c: ^Compiler, symbol: ^Symbol) -> bool {
	if symbol.kind != .Proc_Group { return symbol.has_receiver }
	for member in symbol.members {
		if candidate := symbol_of(c, member); candidate != nil && callable_on_value(c, candidate) { return true }
	}
	return false
}

// The operations the compiler checks itself, which no symbol stands for: those
// written on a value of the type, or on the type.
@(private = "file")
list_operations :: proc(m: ^Member_List, type: Type_Id, on_type: bool) {
	c := &m.s.compiler
	// Nominal, as their lookup is; an enum's and a union's are its `distinct` type's too.
	info, under := type_of(c, type), underlying_info(c, type)
	if info == nil || under == nil { return }
	if !on_type {
		for spelling, op in TEXT_OPS {
			if text_op_available(info.kind, op) { add_operation(m, spelling.name, spelling.signature) }
		}
		if under.kind == .Union { add_operation(m, "as", "proc(self, variant) -> Option(P)") }
		if under.kind == .Box { add_operation(m, "unbox", "proc(self: move) -> T") }
		return
	}
	for constructor in TEXT_CONSTRUCTORS {
		if constructor.target == type { add_operation(m, constructor.name, constructor.signature) }
	}
	if under.kind == .Enum {
		add_operation(m, "from_int", "proc(value: int) -> Option(Enum)")
		add_operation(m, "values", "proc() -> [N]Enum")
	}
}

@(private = "file")
add_operation :: proc(m: ^Member_List, name, signature: string) {
	if m.seen[name] { return }
	m.seen[name] = true
	append(&m.out, Query_Member{name = name, signature = signature})
}

@(private = "file")
list_variants :: proc(m: ^Member_List, type: Type_Id) {
	info := type_of(&m.s.compiler, type)
	for name, index in info.variant_names {
		payload := info.variants[index]
		symbol := m.s.queries.variants[Query_Variant_Key{type = type, name = name}]
		add_member(m, identifier_text(&m.s.compiler, name), symbol, payload == TYPE_VOID ? INVALID_TYPE : payload, variant = true)
	}
}

// A written name is listed once, as the first to claim it.
@(private = "file")
add_member :: proc(m: ^Member_List, name: string, symbol: Symbol_Id, type: Type_Id, variant := false) {
	if m.seen[name] || !identifier_spelling(name) { return }
	m.seen[name] = true
	append(&m.out, Query_Member{name, Symbol_Handle{m.s.snapshot, symbol}, Type_Handle{m.s.snapshot, type}, variant, ""})
}

@(private = "file")
list_fields :: proc(m: ^Member_List, type: Type_Id) {
	info := underlying_info(&m.s.compiler, type)
	if info == nil || info.kind != .Struct { return }
	for field in info.fields { list_member(m, field, false) }
}

@(private = "file")
list_type_members :: proc(m: ^Member_List, type: Type_Id, methods: bool) {
	c := &m.s.compiler
	if info := type_of(c, type); info != nil {
		for member in info.members { list_member(m, member, methods) }
	}
	if pkg := package_of(c, m.observer); pkg != nil {
		for member in pkg.extensions[type] { list_member(m, member, methods) }
	}
}

// design.md "Calling a value", "Iteration protocol", "Reverse iteration",
// "Maps", "Indexing and slicing", and standard-library.md "Printed forms": member names
// the compiler looks up itself, where no use spells them.
@(private = "file")
IMPLICIT_MEMBER_NAMES := [?]string{
	"call", "iter", "iter_mut", "iter_reverse", "iter_mut_reverse", "next", "format", "hash", "len",
	"Element", "Iterator", "Mut_Iterator", "Item",
}

// Member names a program can reach without writing them at a use: those the
// compiler looks up itself, and the requirements of every interface the
// checked program uses, as slot names and as the members their expressions and
// types select. A member so named may be used where no reference records it. The
// caller owns the array; its strings are borrowed.
query_implicit_names :: proc(s: ^Compilation_Session, snapshot: Compilation_Snapshot, allocator := context.allocator) -> ([]string, bool) {
	if !valid_snapshot(s, snapshot.id) { return nil, false }
	out := make([dynamic]string, allocator)
	append(&out, ..IMPLICIT_MEMBER_NAMES[:])
	selected :: proc(out: ^[dynamic]string, syntax: Expr) {
		type_syntax_any_name(syntax, out, proc(data: rawptr, node: Expr) -> bool {
			if selector, found := node.(^Expr_Selector); found && selector.name.text != "" {
				append((^[dynamic]string)(data), selector.name.text)
			}
			return false
		})
	}
	for _, info in s.compiler.interfaces {
		if info == nil || info.node == nil { continue }
		for requirement in info.node.requirements {
			if requirement.kind == .Slot { append(&out, requirement.name.text) }
			for group in requirement.bindings { selected(&out, group.type) }
			selected(&out, requirement.expr)
			selected(&out, requirement.result)
			selected(&out, requirement.slot_type)
		}
	}
	return out[:], true
}

@(private)
Query_Occurrence :: struct { span: Span, symbol: Symbol_Id, type: Type_Id, reference, type_value, label: bool }
// A variant of a union type, or of a union's declaration, which a generic one's
// instances share.
@(private)
Query_Variant_Key :: struct { type: Type_Id, declared_by: Symbol_Id, name: Identifier_Id }
@(private)
Snapshot_Queries :: struct {
	// The compiler's symbols by their IDs, then the variants.
	symbols: []Query_Symbol,
	types: []Query_Type,
	canonical: []Symbol_Id,
	variants: map[Query_Variant_Key]Symbol_Id,
	documents: [][dynamic]Symbol_Handle,
	signatures: [][]Query_Signature,
	diagnostics: []Query_Diagnostic,
	// One list per source file.
	occurrences: [][dynamic]Query_Occurrence,
	// Each selector's operand, at the span of the name it selects; one list per
	// source file.
	operands: [][dynamic]Query_Occurrence,
	// Each source file's package, or none for a manifest.
	packages: []Package_Id,
	// Each source file, by the `dir_key` of its canonical path.
	files: map[string]u32,
}

// Builds in the query arena, with what only the build reads in a scratch arena.
@(private = "file")
build_snapshot_queries :: proc(s: ^Compilation_Session) {
	context.allocator = virtual.arena_allocator(&s.query_arena)
	scratch: virtual.Arena
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	build_query_files(s)
	build_query_symbols(s)
	build_query_types(s)
	build_query_signatures(s)
	build_query_diagnostics(s)
	build_query_index(s)
}

@(private = "file")
build_query_files :: proc(s: ^Compilation_Session) {
	c, q := &s.compiler, &s.queries
	q.packages = make([]Package_Id, len(c.sources))
	for pkg in c.packages {
		for file in pkg.files {
			if file != nil && int(file.file) < len(q.packages) { q.packages[file.file] = pkg.id }
		}
	}
	q.files = make(map[string]u32, len(c.sources))
	for source, index in c.sources {
		key := path_key(source.path, context.allocator)
		if key not_in q.files { q.files[key] = u32(index) }
	}
	q.documents = make([][dynamic]Symbol_Handle, len(c.sources))
	q.occurrences = make([][dynamic]Query_Occurrence, len(c.sources))
	q.operands = make([][dynamic]Query_Occurrence, len(c.sources))
}

@(private = "file")
build_query_symbols :: proc(s: ^Compilation_Session) {
	c, q := &s.compiler, &s.queries
	q.symbols = make([]Query_Symbol, len(c.symbols))
	q.canonical = make([]Symbol_Id, len(c.symbols))
	// Cloned syntax represents the same written binding, even when its types
	// differ by specialization. Instance procedures point back to the template.
	template_of :: proc(c: ^Compiler, id: Symbol_Id) -> Symbol_Id {
		id := id
		for source := symbol_of(c, id); source.instance_of != INVALID_SYMBOL; source = symbol_of(c, id) { id = source.instance_of }
		return id
	}
	Binding_Key :: struct { span: Span, name: Identifier_Id }
	bindings := make(map[Binding_Key]Symbol_Id, allocator = context.temp_allocator)
	// The first symbol made for a binding is its own, but one a checked declaration
	// has comes before a stand-in its generic declaration was read with.
	for stand_ins in ([2]bool{false, true}) {
		for symbol, index in c.symbols {
			if index == 0 || (symbol.kind == .Invalid) != stand_ins { continue }
			id := template_of(c, Symbol_Id(index))
			source := symbol_of(c, id)
			key := Binding_Key{source.span, source.name}
			if key not_in bindings && written_query_binding(c, source) { bindings[key] = id }
		}
	}
	for symbol, index in c.symbols {
		if index == 0 { continue }
		id := template_of(c, Symbol_Id(index))
		source := symbol_of(c, id)
		binding, written := bindings[Binding_Key{source.span, source.name}]
		if written { id = binding }
		q.canonical[index] = id
		type := symbol_value_type(symbol)
		q.symbols[index] = Query_Symbol{
			handle = Symbol_Handle{s.snapshot, Symbol_Id(index)}, name = identifier_text(c, symbol.name), kind = symbol.kind,
			type = Type_Handle{s.snapshot, type}, definition = Query_Location{s.snapshot, written ? symbol.span : NO_SPAN},
			extent = Query_Location{s.snapshot, NO_SPAN}, parent = Symbol_Handle{s.snapshot, INVALID_SYMBOL},
			owner = Type_Handle{s.snapshot, symbol.owner_type}, scope = Query_Location{s.snapshot, NO_SPAN},
		}
		if written {
			if id == Symbol_Id(index) { append(&q.documents[source.span.file], Symbol_Handle{s.snapshot, id}) }
			if valid_query_span(c, symbol.span) {
				append(&q.occurrences[symbol.span.file], Query_Occurrence{span = symbol.span, symbol = Symbol_Id(index), type = type})
			}
		}
	}
	for id, index in q.canonical {
		if index > 0 && int(id) != index && c.symbols[index].kind != .Invalid && q.symbols[id].type.id != q.symbols[index].type.id { q.symbols[id].type.id = INVALID_TYPE }
	}
	add_query_variants(s)
}

// The checker knows a variant by its union and its index, so its symbols are made here:
// one for each union declaration's, and one for each union type's, whose written binding is
// the declaration's. A variant of an anonymous union has none, as a field of an anonymous
// record has none.
@(private = "file")
add_query_variants :: proc(s: ^Compilation_Session) {
	c, q := &s.compiler, &s.queries
	symbols, canonical := slice.to_dynamic(q.symbols), slice.to_dynamic(q.canonical)
	no_type := Type_Handle{s.snapshot, INVALID_TYPE}
	no_place := Query_Location{s.snapshot, NO_SPAN}
	for symbol, index in c.symbols {
		if index == 0 || symbol.kind != .Type || symbol.decl == nil || int(q.canonical[index]) != index { continue }
		record := decl_union(symbol.decl) or_continue
		for variant in record.variants {
			if !valid_query_span(c, variant.name.span) { continue }
			id := Symbol_Id(len(symbols))
			q.variants[Query_Variant_Key{declared_by = Symbol_Id(index), name = variant.name.id}] = id
			handle := Symbol_Handle{s.snapshot, id}
			append(&canonical, id)
			append(&symbols, Query_Symbol{
				handle = handle, name = variant.name.text, kind = .Variant, type = no_type,
				definition = Query_Location{s.snapshot, variant.name.span}, extent = Query_Location{s.snapshot, variant.span},
				parent = Symbol_Handle{s.snapshot, INVALID_SYMBOL}, owner = no_type, scope = no_place,
			})
			append(&q.documents[variant.name.span.file], handle)
			append(&q.occurrences[variant.name.span.file], Query_Occurrence{span = variant.name.span, symbol = id})
		}
	}
	typed := make(map[Symbol_Id]bool, allocator = context.temp_allocator)
	for info, index in c.types {
		if index == 0 || info.kind != .Union { continue }
		declared_by := info.symbol == INVALID_SYMBOL ? INVALID_SYMBOL : q.canonical[info.symbol]
		for name, slot in info.variant_names {
			payload := info.variants[slot]
			if payload == TYPE_VOID { payload = INVALID_TYPE }
			id := Symbol_Id(len(symbols))
			q.variants[Query_Variant_Key{type = Type_Id(index), name = name}] = id
			variant := Query_Symbol{
				name = identifier_text(c, name), kind = .Variant, definition = no_place, extent = no_place,
				parent = Symbol_Handle{s.snapshot, INVALID_SYMBOL}, owner = no_type, scope = no_place,
			}
			binding := id
			if declared, written := q.variants[Query_Variant_Key{declared_by = declared_by, name = name}]; written {
				// Instances that disagree about the payload leave the declaration without one.
				shared := &symbols[declared]
				shared.type.id = typed[declared] && shared.type.id != payload ? INVALID_TYPE : payload
				typed[declared] = true
				binding, variant = declared, shared^
			}
			variant.handle, variant.type = Symbol_Handle{s.snapshot, id}, Type_Handle{s.snapshot, payload}
			append(&symbols, variant)
			append(&canonical, binding)
		}
	}
	q.symbols, q.canonical = symbols[:], canonical[:]
}

// The union a declaration declares, if it declares one.
@(private)
decl_union :: proc(decl: ^Decl) -> (^Type_Record, bool) {
	if len(decl.values) != 1 { return nil, false }
	record, found := decl.values[0].(^Type_Record)
	return record, found && record.kind == .Union
}

@(private = "file")
build_query_types :: proc(s: ^Compilation_Session) {
	c, q := &s.compiler, &s.queries
	q.types = make([]Query_Type, len(c.types))
	for info, index in c.types {
		if index == 0 { continue }
		fields := make([]Symbol_Handle, len(info.fields))
		for field, slot in info.fields { fields[slot] = Symbol_Handle{s.snapshot, field} }
		q.types[index] = Query_Type{
			name = type_name_alloc(c, Type_Id(index), context.allocator), kind = info.kind,
			element = Type_Handle{s.snapshot, info.element}, fields = fields,
		}
	}
}

// The predeclared built-in a symbol is, or nothing.
@(private = "file")
predeclared_builtin :: proc(c: ^Compiler, id: Symbol_Id) -> (builtin: Predeclared_Builtin) {
	if symbol := symbol_of(c, id); symbol != nil && symbol.kind == .Builtin && symbol.span == NO_SPAN {
		for entry in PREDECLARED_BUILTINS { if entry.kind == symbol.builtin { return entry } }
	}
	return
}

// The names in a signature that groups none of its parameters: the first in each.
@(private = "file")
parameter_names :: proc(signature: string) -> []string {
	names := make([dynamic]string)
	tokens := lex_text(signature)
	defer delete(tokens)
	depth, named := 0, false
	for token in tokens {
		#partial switch token.kind {
		case .Lparen, .Lbracket, .Lbrace: depth += 1
		case .Rparen, .Rbracket, .Rbrace: depth -= 1; if depth == 0 { return names[:] }
		case .Comma: if depth == 1 { named = false }
		case .Ident:
			if depth == 1 && !named { append(&names, signature[token.lo:token.hi]); named = true }
		}
	}
	return names[:]
}

// Reads the types' names.
@(private = "file")
build_query_signatures :: proc(s: ^Compilation_Session) {
	c, q := &s.compiler, &s.queries
	q.signatures = make([][]Query_Signature, len(q.symbols))
	described := make(map[Symbol_Id]^Decl, allocator = context.temp_allocator)
	for pkg in c.packages { for entry in pkg.intrinsics { described[entry.symbol] = entry.decl } }
	for symbol, index in c.symbols {
		if index == 0 { continue }
		if builtin := predeclared_builtin(c, Symbol_Id(index)); builtin.signature != "" {
			signature := make([]Query_Signature, 1)
			signature[0] = Query_Signature{Symbol_Handle{s.snapshot, Symbol_Id(index)}, builtin.signature, parameter_names(builtin.signature)}
			q.signatures[index] = signature
			continue
		}
		if symbol.kind != .Proc && symbol.kind != .Builtin || symbol.signature_error { continue }
		if symbol.proc_type == INVALID_TYPE && !symbol.generic { continue }
		text := ""
		literal := symbol.proc_literal
		decl := symbol.kind == .Builtin ? described[Symbol_Id(index)] : symbol.decl
		if literal == nil && decl != nil { literal = decl_proc_literal(decl) }
		if literal != nil && literal.signature != nil {
			span := literal.signature.span
			if valid_query_span(c, span) {
				text = span_text(c, span)
			}
		}
		if text == "" && symbol.proc_type != INVALID_TYPE { text = q.types[symbol.proc_type].name }
		parameters := make([dynamic]string, 0, len(symbol.params))
		if (symbol.generic || symbol.kind == .Builtin) && literal != nil && literal.signature != nil {
			// A template's and a built-in's parameters are only written, each group's
			// names in turn.
			for group in literal.signature.params {
				if len(group.names) == 0 { append(&parameters, "") }
				for written in group.names { append(&parameters, written.name.text) }
			}
		} else {
			for _, slot in symbol.params {
				parameter := slot < len(symbol.param_symbols) ? symbol_of(c, symbol.param_symbols[slot]) : nil
				append(&parameters, parameter != nil ? identifier_text(c, parameter.name) : "")
			}
		}
		signature := make([]Query_Signature, 1)
		signature[0] = Query_Signature{Symbol_Handle{s.snapshot, Symbol_Id(index)}, text, parameters[:]}
		q.signatures[index] = signature
	}
	for symbol, index in c.symbols {
		if symbol.kind != .Proc_Group { continue }
		count := 0
		for member in symbol.members { count += len(q.signatures[member]) }
		signatures := make([dynamic]Query_Signature, 0, count)
		for member in symbol.members { append(&signatures, ..q.signatures[member]) }
		q.signatures[index] = signatures[:]
	}
}

@(private = "file")
build_query_diagnostics :: proc(s: ^Compilation_Session) {
	c, q := &s.compiler, &s.queries
	rest, group := slice.clone(c.diagnostics[:], context.temp_allocator), []Diagnostic{}
	sort_diagnostics(rest)
	diagnostics := make([dynamic]Query_Diagnostic, 0, len(rest))
	for len(rest) > 0 {
		group, rest = split_repeats(rest)
		diagnostic, merged := group[0], merged_notes(group, context.temp_allocator)
		notes := make([]Query_Note, len(merged))
		for note, slot in merged { notes[slot] = Query_Note{Query_Location{s.snapshot, note.span}, note.message} }
		append(&diagnostics, Query_Diagnostic{
			diagnostic.severity, diagnostic.code, diagnostic.message, diagnostic.label,
			Query_Location{s.snapshot, diagnostic.span}, notes, diagnostic.fixes[:],
		})
	}
	q.diagnostics = diagnostics[:]
}

// Walks the checked syntax, then places each written binding by what it found.
@(private = "file")
build_query_index :: proc(s: ^Compilation_Session) {
	c, q := &s.compiler, &s.queries
	regions, loops, generics := index_query_syntax(c, q)
	for lists in ([2][][dynamic]Query_Occurrence{q.occurrences, q.operands}) {
		for list in lists {
			// Stable, so the first recorded of the nodes at one span is still first.
			slice.stable_sort_by(list[:], proc(a, b: Query_Occurrence) -> bool {
				if a.span.lo != b.span.lo { return a.span.lo < b.span.lo }
				return a.span.hi > b.span.hi
			})
		}
	}
	slice.sort_by(regions, proc(a, b: Span) -> bool {
		if a.file != b.file { return a.file < b.file }
		if a.lo != b.lo { return a.lo < b.lo }
		return a.hi > b.hi
	})
	for handles, file in q.documents {
		// A written binding the walk gave no declaration, such as a loop binding,
		// is described by its name alone.
		for handle in handles {
			symbol := &q.symbols[handle.id]
			if symbol.extent.span.file == NO_FILE { symbol.extent = symbol.definition }
		}
		nest_query_bindings(q, handles[:])
		scope_query_locals(q, handles[:], u32(file), regions, loops, generics)
	}
	// The same items `check_doc_comments` accepts a doc comment above.
	for pkg in c.packages {
		for file in pkg.files {
			starts := make(map[u32]bool, allocator = context.temp_allocator)
			for lo in documentable_items(file, context.temp_allocator) {
				starts[lo] = true
			}
			for handle in q.documents[file.file] {
				symbol := &q.symbols[handle.id]
				symbol.documentable = symbol.extent.span.file == file.file && symbol.extent.span.lo in starts
			}
		}
	}
	// Clones share their written binding's declaration, parent, and scope.
	for &symbol, slot in q.symbols {
		if slot == 0 || symbol.definition.span.file == NO_FILE { continue }
		canonical := q.symbols[q.canonical[slot]]
		symbol.extent, symbol.parent, symbol.scope = canonical.extent, canonical.parent, canonical.scope
		symbol.documentable = canonical.documentable
	}
}

// A local is reachable inside the innermost block, statement, or procedure
// holding its name: syntax nests, so a sweep in source order finds it. A
// `foreach` holds its bindings' names and no other's outside its body, and its
// iterable is checked before they are bound (design.md "foreach statement"), so theirs is
// the body, which `loops` gives for the loop, as it does for an `if (case ...)`. A
// generic parameter of a record, an interface, or an `impl` block is reachable in all of
// it, which `generics` gives by the parameter's name. A field or member is not a local,
// nor is a package-level declaration, which no region holds.
@(private = "file")
scope_query_locals :: proc(q: ^Snapshot_Queries, handles: []Symbol_Handle, file: u32, regions: []Span, loops, generics: map[Span]Span) {
	Binding :: struct { lo: u32, id: Symbol_Id }
	bindings := make([dynamic]Binding, context.temp_allocator)
	for handle in handles {
		symbol := &q.symbols[handle.id]
		if declaration, generic := generics[symbol.definition.span]; generic {
			symbol.scope.span = declaration
			continue
		}
		#partial switch symbol.kind {
		case .Field, .Enum_Member, .Variant, .Package_Alias, .Builtin, .Invalid: continue
		}
		if parent := symbol.parent.id; parent != INVALID_SYMBOL && q.symbols[parent].kind == .Type { continue }
		append(&bindings, Binding{symbol.definition.span.lo, handle.id})
	}
	slice.sort_by(bindings[:], proc(a, b: Binding) -> bool { return a.lo < b.lo })
	first, _ := slice.binary_search_by(regions, file, proc(region: Span, file: u32) -> slice.Ordering {
		return region.file < file ? .Less : .Greater
	})
	open := make([dynamic]Span, context.temp_allocator)
	next := first
	for binding in bindings {
		for next < len(regions) && regions[next].file == file && regions[next].lo <= binding.lo {
			region := regions[next]
			for len(open) > 0 && open[len(open) - 1].hi <= region.lo { pop(&open) }
			append(&open, region)
			next += 1
		}
		for len(open) > 0 && open[len(open) - 1].hi <= binding.lo { pop(&open) }
		if len(open) == 0 { continue }
		scope := open[len(open) - 1]
		if body, looped := loops[scope]; looped { scope = body }
		q.symbols[binding.id].scope.span = scope
	}
}

// Parents by position: written syntax nests, so the innermost extent strictly
// containing a binding's own is the declaration it is written in. Bindings
// declared together, as `a, b: int`, share an extent and a parent.
@(private = "file")
nest_query_bindings :: proc(q: ^Snapshot_Queries, handles: []Symbol_Handle) {
	Nest :: struct { lo, hi: u32, id: Symbol_Id }
	nests := make([]Nest, len(handles), context.temp_allocator)
	for handle, index in handles {
		span := q.symbols[handle.id].extent.span
		nests[index] = Nest{span.lo, span.hi, handle.id}
	}
	slice.sort_by(nests, proc(a, b: Nest) -> bool {
		if a.lo != b.lo { return a.lo < b.lo }
		if a.hi != b.hi { return a.hi > b.hi }
		return a.id < b.id
	})
	// The outermost entry reaches past every extent and is no binding, so it
	// stays, and what it holds has no parent.
	open := make([dynamic]Nest, context.temp_allocator)
	append(&open, Nest{hi = max(u32)})
	for nest in nests {
		for open[len(open) - 1].hi < nest.hi { pop(&open) }
		enclosing := open[len(open) - 1]
		if enclosing.lo == nest.lo && enclosing.hi == nest.hi {
			q.symbols[nest.id].parent.id = q.symbols[enclosing.id].parent.id
		} else {
			q.symbols[nest.id].parent.id = enclosing.id
			append(&open, nest)
		}
	}
}
