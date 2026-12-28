// Index recorded semantic choices over written syntax and committed clones.
// No lookup, checking, or compiler registry mutation happens here.
package lokec

@(private = "file")
Query_Index :: struct {
	c:         ^Compiler,
	q:         ^Snapshot_Queries,
	visited:   Node_Marks,
	// Syntax that opens a lexical scope.
	regions:   [dynamic]Span,
	// Each `foreach` among them, to its body, and the pattern of an `if (case ...)`.
	loops:     map[Span]Span,
	// Each generic parameter's name in a record, an interface, or an `impl` subject,
	// to the declaration it can be named in.
	generics:  map[Span]Span,
	// A capture record's field, to the name its literal's body reads it by.
	captures:  map[Symbol_Id]Symbol_Id,
	// The span of the statement a lowered block stands for, which the nodes
	// lowering made up carry.
	generated: Span,
}

// Written syntax first, then the clones and generated declarations only symbols
// reach, and the copies of signatures. Returns the regions, each `foreach` region's body, and the scopes of generic
// parameters, in the temporary allocator like the rest of what only the walk reads.
@(private)
index_query_syntax :: proc(c: ^Compiler, q: ^Snapshot_Queries) -> (regions: []Span, loops, generics: map[Span]Span) {
	index := Query_Index {
		c = c, q = q, visited = {pages = make(map[uintptr]^Node_Mark_Page, allocator = context.temp_allocator)},
		regions = make([dynamic]Span, context.temp_allocator), loops = make(map[Span]Span, allocator = context.temp_allocator),
		generics = make(map[Span]Span, allocator = context.temp_allocator),
		captures = make(map[Symbol_Id]Symbol_Id, allocator = context.temp_allocator),
	}
	for file in c.parsed_files { for item in file.items { index_query_item(&index, item) } }
	for symbol in c.symbols {
		if symbol.decl != nil { index_query_decl(&index, symbol.decl) }
		if symbol.proc_literal != nil { index_query_expr(&index, symbol.proc_literal) }
	}
	for copy in c.signature_copies { index_query_expr(&index, copy) }
	return index.regions[:], index.loops, index.generics
}

@(private)
valid_query_span :: proc(c: ^Compiler, span: Span) -> bool {
	source := span_source(c, span)
	return source != nil && span.lo < span.hi && int(span.hi) <= len(source.text)
}

@(private = "file")
query_span_spells :: proc(c: ^Compiler, span: Span, name: string) -> bool {
	return valid_query_span(c, span) && span_text(c, span) == name
}

// Inferred generic bindings and lowering temporaries can carry a use's span.
// They are semantic symbols, but that span is not a written definition. A
// generated declaration named after the syntax it stands for, such as a capture
// literal's record, is not one either: a written name is an identifier.
@(private)
written_query_binding :: proc(c: ^Compiler, symbol: ^Symbol) -> bool {
	name := identifier_text(c, symbol.name)
	return query_span_spells(c, symbol.span, name) && identifier_spelling(name)
}

@(private = "file")
query_index_enter :: proc(index: ^Query_Index, node: rawptr) -> bool {
	return node != nil && mark_node(&index.visited, node)
}

// A set of syntax nodes, by address: a bit for each eight bytes of the pages that hold
// any. The walk stays on one page for long, as nodes are allocated in source order, so
// this costs a fraction of a map entry for each node.
@(private = "file")
Node_Marks :: struct {
	pages:   map[uintptr]^Node_Mark_Page,
	address: uintptr, // of `page`, the last one asked for
	page:    ^Node_Mark_Page,
}

@(private = "file")
Node_Mark_Page :: [128]u64

// False when the node was marked before.
@(private = "file")
mark_node :: proc(marks: ^Node_Marks, node: rawptr) -> bool {
	slot := uintptr(node) / 8
	bits :: size_of(Node_Mark_Page) * 8
	if address := slot / bits; marks.page == nil || address != marks.address {
		page := marks.pages[address]
		if page == nil {
			page = new(Node_Mark_Page, context.temp_allocator)
			marks.pages[address] = page
		}
		marks.address, marks.page = address, page
	}
	word, bit := &marks.page[slot % bits / 64], u64(1) << (slot % 64)
	marked := word^ & bit != 0
	word^ |= bit
	return !marked
}

// Records a name the source wrote at `span`; false when it wrote none there.
@(private = "file")
index_query_name :: proc(index: ^Query_Index, span: Span, name: string, symbol: Symbol_Id, type: Type_Id, type_value := false) -> bool {
	if !query_span_spells(index.c, span, name) || !identifier_spelling(name) { return false }
	append(&index.q.occurrences[span.file], Query_Occurrence{span, symbol, type, symbol != INVALID_SYMBOL, type_value, false})
	return true
}

// A name declared where no symbol is made for it.
@(private = "file")
index_query_label :: proc(index: ^Query_Index, name: Name) {
	if query_span_spells(index.c, name.span, name.text) {
		append(&index.q.occurrences[name.span.file], Query_Occurrence{span = name.span, label = true})
	}
}

// A node's type at its span. An unresolved one is recorded too, so that no
// enclosing node answers for it.
@(private = "file")
index_query_typed :: proc(index: ^Query_Index, expr: Expr, type: Type_Id) {
	base := expr_base(expr)
	if valid_query_span(index.c, base.span) && base.span != index.generated && !is_implicit_deref(expr) {
		append(&index.q.occurrences[base.span.file], Query_Occurrence{span = base.span, type = type, type_value = base.denoted_type != INVALID_TYPE})
	}
}

// A written name, bound to the candidates spelled the same.
@(private = "file")
index_query_bound_name :: proc(index: ^Query_Index, name: Name, candidates: []Symbol_Id) {
	for candidate in candidates {
		if bound := symbol_of(index.c, candidate); bound != nil && identifier_text(index.c, bound.name) == name.text {
			index_query_name(index, name.span, name.text, candidate, symbol_value_type(bound))
		}
	}
}

// Records a written binding's declaration extent once, on the binding clones
// share; the first walk is over written syntax.
@(private = "file")
index_query_binding :: proc(index: ^Query_Index, id: Symbol_Id, written: Span) {
	if id == INVALID_SYMBOL { return }
	symbol := &index.q.symbols[index.q.canonical[id]]
	span := symbol.definition.span
	if span.file == NO_FILE || span.file != written.file || symbol.extent.span.file != NO_FILE { return }
	symbol.extent.span = Span{file = span.file, lo = min(written.lo, span.lo), hi = max(written.hi, span.hi)}
}

@(private = "file")
index_query_region :: proc(index: ^Query_Index, span: Span) {
	if valid_query_span(index.c, span) { append(&index.regions, span) }
}

@(private = "file")
index_query_attributes :: proc(index: ^Query_Index, attributes: []Attribute) {
	for attribute in attributes { index_query_expr(index, attribute.value) }
}

// A record's fields, named or anonymous.
@(private = "file")
index_query_fields :: proc(index: ^Query_Index, fields: []Field) {
	for field in fields {
		for symbol in field.symbols { index_query_binding(index, symbol, field.span) }
		index_query_attributes(index, field.attributes)
		index_query_expr(index, field.type)
	}
}

// The generic parameters and `where` clauses of the record or interface at `span`.
@(private = "file")
index_query_generics :: proc(index: ^Query_Index, span: Span, parameters: []Generic_Param, clauses: []Expr) {
	for parameter in parameters {
		for name in parameter.names { index.generics[name.span] = span }
		index_query_expr(index, parameter.type)
	}
	for clause in clauses { index_query_expr(index, clause) }
}

@(private = "file")
index_query_decl :: proc(index: ^Query_Index, decl: ^Decl) {
	if !query_index_enter(index, decl) { return }
	index_query_attributes(index, decl.attributes)
	for symbol in decl.symbols { index_query_binding(index, symbol, decl.span) }
	if _, is_union := decl_union(decl); is_union && len(decl.symbols) == 1 && decl.symbols[0] != INVALID_SYMBOL {
		// `@(zero=name)` and `@(failure=name)`.
		for attribute in decl.attributes {
			if name, named := attribute.value.(^Expr_Ident); named {
				variant := index.q.variants[Query_Variant_Key{declared_by = index.q.canonical[decl.symbols[0]], name = name.name_id}]
				if variant != INVALID_SYMBOL { index_query_name(index, name.span, name.name, variant, INVALID_TYPE) }
			}
		}
	}
	index_query_expr(index, decl.declared_type)
	index_query_expr(index, decl.via)
	for value in decl.values {
		index_query_expr(index, value)
		grouped := value
		if operator, is_operator := value.(^Expr_Operator); is_operator { grouped = operator.value }
		if group, found := grouped.(^Expr_Proc_Group); found && len(decl.symbols) == 1 {
			if symbol := symbol_of(index.c, decl.symbols[0]); symbol != nil && symbol.kind == .Proc_Group {
				for name in group.names { index_query_bound_name(index, name, symbol.members) }
			}
		}
	}
}

// An import's written alias. Every file's import of one package under one name
// binds the same symbol; one that conflicts, which is reported, binds none.
@(private = "file")
index_query_import :: proc(index: ^Query_Index, item: ^Item_Import) {
	c := index.c
	pkg := package_of(c, index.q.packages[item.span.file])
	if item.alias.text == "" || pkg == nil || pkg.scope == nil { return }
	id := pkg.scope.names[c.identifier_by_name[item.alias.text]]
	alias := symbol_of(c, id)
	if alias == nil || alias.kind != .Package_Alias { return }
	for edge in pkg.imports {
		if edge.span == item.span && edge.target == alias.pkg { index_query_name(index, item.alias.span, item.alias.text, id, INVALID_TYPE) }
	}
}

@(private = "file")
index_query_item :: proc(index: ^Query_Index, item: Item) {
	if decl, found := item.(^Decl); found { index_query_decl(index, decl); return }
	base := item_base(item)
	if !query_index_enter(index, base) { return }
	index_query_attributes(index, base.attributes)
	switch v in item {
	case ^Decl, ^Item_Error, ^Item_Foreign_Import, ^Item_Delegate:
	case ^Item_Import: index_query_import(index, v)
	case ^Item_Foreign_Block: for member in v.members { index_query_decl(index, member) }
	case ^Item_Impl:
		if subject, applied := v.type.(^Expr_Call); applied {
			for argument in subject.args {
				if poly, named := argument.value.(^Type_Poly); named { index.generics[poly.name.span] = v.span }
			}
		}
		index_query_expr(index, v.type)
		for member in v.members { index_query_item(index, member) }
	case ^Item_Block: for member in v.items { index_query_item(index, member) }
	case ^Item_When:
		index_query_expr(index, v.cond)
		index_query_item(index, item_when_selected(v))
	case ^Item_Static_Assert: index_query_expr(index, v.call)
	}
}

@(private = "file")
index_query_stmt :: proc(index: ^Query_Index, stmt: Stmt) {
	if decl, found := stmt.(^Decl); found { index_query_decl(index, decl); return }
	if impl, found := stmt.(^Item_Impl); found { index_query_item(index, impl); return }
	base := stmt_base(stmt)
	if !query_index_enter(index, base) { return }
	index_query_attributes(index, base.attributes)
	switch v in stmt {
	case ^Decl, ^Item_Impl, ^Stmt_Branch:
	case ^Stmt_Error: index_query_stmt(index, v.partial)
	case ^Block:
		index_query_region(index, v.span)
		for inner in v.stmts { index_query_stmt(index, inner) }
	case ^Stmt_Expr: for expr in v.exprs { index_query_expr(index, expr) }
	case ^Stmt_Assign:
		for expr in v.lhs { index_query_expr(index, expr) }
		for expr in v.rhs { index_query_expr(index, expr) }
		for stmts in v.preparations {
			for inner in stmts { index_query_stmt(index, inner) }
		}
		// Its operands were checked as clones in the block checking ran instead.
		if v.lowered != nil {
			enclosing := index.generated
			index.generated = v.span
			for inner in v.lowered.stmts { index_query_stmt(index, inner) }
			index.generated = enclosing
		}
	case ^Stmt_If:
		index_query_region(index, v.span)
		index_query_stmt(index, v.init)
		index_query_expr(index, v.cond)
		index_query_stmt(index, v.then)
		index_query_stmt(index, v.otherwise)
	case ^Stmt_For:
		index_query_region(index, v.span)
		index_query_stmt(index, v.init)
		index_query_expr(index, v.cond)
		index_query_stmt(index, v.post)
		index_query_stmt(index, v.body)
	case ^Stmt_Foreach:
		index_query_region(index, v.span)
		if v.body != nil { index.loops[v.span] = v.body.span }
		index_query_expr(index, v.adapted)
		index_query_expr(index, v.iterable)
		if v.kind == .Static { for body in v.expansion { index_query_stmt(index, body) } } else { index_query_stmt(index, v.body) }
	case ^Stmt_When:
		index_query_expr(index, v.cond)
		// design.md "when statement": the selected branch's braces open no
		// scope, so its statements belong to the enclosing one.
		if query_index_enter(index, v.selected) {
			for inner in v.selected.stmts { index_query_stmt(index, inner) }
		}
		if chained, found := v.otherwise.(^Stmt_When); found { index_query_stmt(index, chained) }
	case ^Stmt_Switch:
		index_query_region(index, v.span)
		index_query_stmt(index, v.init)
		index_query_expr(index, v.subject)
		for entry in v.cases {
			index_query_region(index, entry.span)
			// `if (case P = x)` binds for its body, past the pattern the case spans.
			if len(entry.stmts) == 1 {
				if body, braced := entry.stmts[0].(^Block); braced && body.span.lo >= entry.span.hi { index.loops[entry.span] = body.span }
			}
			// An expanded case's copies name their variants with selectors the
			// source never wrote (design.md "Per-variant switch cases").
			if entry.descriptor.aggregate == nil {
				for value in entry.values { index_query_expr(index, value) }
			}
			for inner in entry.stmts { index_query_stmt(index, inner) }
		}
	case ^Stmt_Defer: index_query_stmt(index, v.stmt)
	case ^Stmt_Parallel:
		index_query_region(index, v.span)
		index_query_expr(index, v.executor)
		index_query_stmt(index, v.body)
	case ^Stmt_Spawn:
		index_query_expr(index, v.result)
		index_query_expr(index, v.call)
	case ^Stmt_Return: if v.value != nil { index_query_expr(index, v.value.expr) }
	}
}

// The written operand is below any implicit `p^`, since the pointer's own members
// come first (design.md "Methods and implementation blocks").
@(private = "file")
index_query_operand :: proc(index: ^Query_Index, selector: ^Expr_Selector) {
	span := selector.name.span
	if !query_span_spells(index.c, span, selector.name.text) { return }
	operand := selector.operand
	if is_implicit_deref(operand) { operand = operand.(^Expr_Postfix).operand }
	base := expr_base(operand)
	if base == nil { return }
	symbol := base.resolution.symbol
	if ident, named := operand.(^Expr_Ident); named && symbol == INVALID_SYMBOL { symbol = ident.symbol }
	append(&index.q.operands[span.file], Query_Occurrence{span, symbol, query_node_type(base), false, base.denoted_type != INVALID_TYPE, false})
}

@(private = "file")
query_variant :: proc(index: ^Query_Index, type: Type_Id, name: Name) -> Symbol_Id {
	return index.q.variants[Query_Variant_Key{type = type_underlying(index.c, type), name = name.id}]
}

// The type a node denotes, or its value's. A package has neither.
@(private = "file")
query_node_type :: proc(base: ^Expr_Base) -> Type_Id {
	if base.resolution.kind == .Package { return INVALID_TYPE }
	return base.denoted_type != INVALID_TYPE ? base.denoted_type : base.type
}

// An implicit `p^` spans what the source wrote and types what it does not. Recorded
// at that span it would conflict with its operand's type, as two instantiations do.
@(private = "file")
is_implicit_deref :: proc(expr: Expr) -> bool {
	deref, found := expr.(^Expr_Postfix)
	if !found || deref.op != .Caret { return false }
	inner := expr_base(deref.operand)
	return inner != nil && deref.op_span == inner.span
}

// A call's callee and `args`, its written arguments. A named one names a
// parameter of the procedure the call chose.
@(private = "file")
index_query_call :: proc(index: ^Query_Index, call: ^Expr_Call, args: []Argument) {
	if call.qualified != nil { index_query_expr(index, call.qualified) } else { index_query_expr(index, call.callee) }
	callee := symbol_of(index.c, expr_base(call.callee).resolution.symbol)
	// The application of a generic type or an interface resolves as a whole.
	if applied := call.resolution; callee == nil && (applied.kind == .Type || applied.kind == .Call) {
		#partial switch v in call.callee {
		case ^Expr_Ident: index_query_name(index, v.span, v.name, applied.symbol, INVALID_TYPE)
		case ^Expr_Selector: index_query_name(index, v.name.span, v.name.text, applied.symbol, INVALID_TYPE)
		}
	}
	for argument in args {
		if argument.name.text != "" && callee != nil { index_query_bound_name(index, argument.name, callee.param_symbols) }
		index_query_expr(index, argument.value)
	}
}

// The capture a node reads in its literal's body, which the lowering wrote as
// `self.field`, or `self.field^` for a borrow, at the name's span
// (`capture_field_place`); INVALID_SYMBOL for any other node.
@(private = "file")
query_capture_read :: proc(index: ^Query_Index, expr: Expr) -> Symbol_Id {
	place := expr
	if is_implicit_deref(expr) { place = expr.(^Expr_Postfix).operand }
	selector, selected := place.(^Expr_Selector)
	return selected ? index.captures[selector.resolution.symbol] : INVALID_SYMBOL
}

@(private = "file")
index_query_expr :: proc(index: ^Query_Index, expr: Expr) {
	base := expr_base(expr)
	if !query_index_enter(index, base) { return }
	type := query_node_type(base)
	// The source wrote one name, of the place's type: the receiver and the field
	// are not its to describe.
	if capture := query_capture_read(index, expr); capture != INVALID_SYMBOL {
		index_query_name(index, base.span, index.q.symbols[capture].name, capture, type)
		return
	}
	// A written identifier is one occurrence, its name's.
	if _, named := expr.(^Expr_Ident); !named { index_query_typed(index, expr, type) }
	switch v in expr {
	case ^Expr_Error, ^Expr_Literal, ^Expr_Propagated_Error, ^Expr_Proc_Group, ^Type_Type, ^Type_Poly:
	// Forms whose children are all that hold names.
	case ^Expr_Index, ^Expr_Slice, ^Expr_Postfix, ^Expr_Unary, ^Expr_Binary, ^Expr_Range, ^Expr_Or_Else, ^Expr_Cond,
	     ^Expr_Move, ^Expr_Operator, ^Type_Pointer, ^Type_C_Pointer, ^Type_Slice, ^Type_Dynamic_Array, ^Type_Distinct,
	     ^Type_Array, ^Type_Map, ^Type_Dyn:
		expr_children(expr, index, proc(data: rawptr, child: Expr) -> bool {
			index_query_expr((^Query_Index)(data), child)
			return false
		})
	case ^Expr_Ident:
		symbol := v.resolution.symbol != INVALID_SYMBOL ? v.resolution.symbol : v.symbol
		if !index_query_name(index, v.span, v.name, symbol, type, v.denoted_type != INVALID_TYPE) { index_query_typed(index, expr, type) }
	case ^Expr_Selector:
		symbol := v.resolution.symbol
		if v.variant_union != INVALID_TYPE { symbol = query_variant(index, v.variant_union, v.name) }
		index_query_name(index, v.name.span, v.name.text, symbol, type, v.denoted_type != INVALID_TYPE)
		index_query_operand(index, v)
		index_query_expr(index, v.operand)
	case ^Expr_Call:
		// design.md "Union argument expansion": each variant's call resolved the
		// written callee and the arguments before the expansion; its last
		// argument is the expansion's own.
		if v.dispatch != nil {
			index_query_expr(index, v.dispatch.subject)
			for entry in v.dispatch.cases {
				if arm, is_call := entry.arm.(^Expr_Call); is_call { index_query_call(index, arm, arm.args[:len(arm.args) - 1]) }
			}
			return
		}
		index_query_call(index, v, v.args)
	case ^Expr_Composite:
		index_query_expr(index, v.type_expr)
		index_query_expr(index, v.via)
		// A literal passed as a `dyn` view is still its record's.
		record := conversion_source(base)
		info := underlying_info(index.c, record != INVALID_TYPE ? record : type)
		for element, slot in v.elements {
			if name, named := element.key.(^Expr_Ident); named && info != nil && info.kind == .Struct && slot < len(v.field_indices) && v.field_indices[slot] >= 0 && v.field_indices[slot] < len(info.fields) {
				field := info.fields[v.field_indices[slot]]
				index_query_name(index, name.span, name.name, field, symbol_of(index.c, field).type)
			} else { index_query_expr(index, element.key) }
			index_query_expr(index, element.value)
		}
		// A capture literal's body is checked as its record's `call`, whose fields
		// are its entries in order.
		if capture := v.capture; capture != nil {
			if fields := type_of(index.c, capture.record); fields != nil && len(fields.fields) == len(capture.entries) {
				for entry, slot in capture.entries { index.captures[fields.fields[slot]] = entry.binding }
			}
			index_query_expr(index, capture.method)
		}
	case ^Expr_Proc:
		index_query_region(index, v.span)
		index_query_expr(index, v.signature)
		for clause in v.where_clauses { index_query_expr(index, clause) }
		index_query_stmt(index, v.body)
	case ^Type_Proc:
		for parameter in v.params {
			for symbol in parameter.symbols { index_query_binding(index, symbol, parameter.span) }
			if len(parameter.symbols) == 0 { for written in parameter.names { index_query_label(index, written.name) } }
			index_query_attributes(index, parameter.attributes)
			index_query_expr(index, parameter.type)
			index_query_expr(index, parameter.default)
		}
		if v.result != nil { index_query_expr(index, v.result.type) }
	case ^Type_Record:
		index_query_generics(index, v.span, v.generic_params, v.where_clauses)
		index_query_fields(index, v.fields)
		for variant in v.variants { index_query_expr(index, variant.type) }
	case ^Type_Anon_Record:
		index_query_fields(index, v.fields)
		info, slot := type_of(index.c, type), 0
		for field in v.fields {
			for name in field.names {
				index_query_label(index, name)
				if info != nil && slot < len(info.fields) { index_query_name(index, name.span, name.text, info.fields[slot], symbol_of(index.c, info.fields[slot]).type) }
				slot += 1
			}
		}
	case ^Type_Anon_Union:
		for variant in v.variants {
			index_query_label(index, variant.name)
			index_query_name(index, variant.name.span, variant.name.text, query_variant(index, type, variant.name), INVALID_TYPE)
			index_query_expr(index, variant.type)
		}
	case ^Type_Enum:
		index_query_expr(index, v.backing)
		for field in v.fields {
			index_query_binding(index, field.symbol, field.span)
			index_query_expr(index, field.value)
		}
	case ^Type_Interface:
		index_query_generics(index, v.span, v.generic_params, v.where_clauses)
		for requirement in v.requirements {
			index_query_region(index, requirement.span)
			index_query_label(index, requirement.name)
			for binding in requirement.bindings { index_query_expr(index, binding.type) }
			index_query_expr(index, requirement.expr)
			index_query_expr(index, requirement.result)
			index_query_expr(index, requirement.slot_type)
		}
	}
}
