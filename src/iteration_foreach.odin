// Runtime `foreach`: which traversal a header names, and what each binding
// receives.
//
// A `foreach` over a built-in lowers directly to a loop, and anything else walks
// the iteration protocol. `iteration_mutable.odin` holds the mutable protocol
// walk, which shares the binder here.
package lokec

check_runtime_foreach :: proc(k: ^Checker, s: ^Stmt_Foreach) -> Flow_Info {
	if len(s.bindings) == 0 {
		errorf(k.c, s.span, "L0456", "a `foreach` binds at least one name")
		return FLOWS
	}
	outer := k.scope
	k.scope = new_scope(k.c, outer, .Local)
	defer k.scope = outer

	// Resolve calls first, so a user member named `indexed` keeps its meaning.
	if _, is_call := s.iterable.(^Expr_Call); is_call {
		if check_single_expr(k, s.iterable) == INVALID_TYPE { return FLOWS }
	}
	peel_resolved_adapter(k, s)

	if reject_type_iterable(k, s.iterable, "L0456") {
		return FLOWS
	}

	subject := expr_base(s.iterable).type
	if subject == INVALID_TYPE { subject = check_carrier_expr(k, s.iterable) }
	if subject == INVALID_TYPE {
		return FLOWS
	}
	// design.md "Traversal modes": `&mut` together with `move(...)` is an error,
	// even for a mutable view, which could otherwise walk from any value. An
	// adapter's borrowing receiver already refuses `move(...)`.
	if _, moved := s.iterable.(^Expr_Move); moved && foreach_is_place_loop(s) {
		errorf(
			k.c, ref_span(s), "L0457",
			"a by-reference `foreach` cannot traverse `move(...)`; iterate the source itself to mutate its elements",
		)
		return FLOWS
	}
	// Nominal, like indexing and slicing: a `distinct` carrier falls to
	// `check_protocol_foreach`, which asks for the iterator its own type
	// declares (design.md "Distinct types").
	info := type_of(k.c, subject)
	if info == nil {
		return FLOWS
	}

	switch {
	case info.kind == .Array:
		s.kind = .Array
		s.count = info.count
	case info.kind == .Slice:
		s.kind = .Slice
	case info.kind == .Dynamic_Array:
		s.kind = .Dynamic
	case info.kind == .Map:
		s.kind = .Map
	case info.kind == .String || info.kind == .String_View:
		s.kind = .Text
	case info.is_range:
		// A written range lowers without building a `Range(T)`.
		_, written := s.iterable.(^Expr_Range)
		s.kind = written ? .Range : .Stored_Range
	case:
		return check_protocol_foreach(k, s, subject)
	}

	// The indexed lowering needs an array constant's address.
	if s.kind == .Array {
		request_materialization(k, s.iterable)
	}
	if foreach_is_place_loop(s) {
		return check_place_foreach(k, s, subject, info)
	}
	// design.md "Iteration adapters": `reversed()` resolved over a map or text
	// only through the program's own `iter_reverse`, which is a protocol walk.
	if s.reversed && (s.kind == .Map || s.kind == .Text) {
		return check_protocol_foreach(k, s, subject)
	}
	s.element_type = foreach_element_type(k, s, subject, info)
	return check_foreach_body(k, s)
}

// design.md "By-reference iteration": a `&mut` anywhere in the header makes this
// a place loop over the container's own storage.
foreach_is_place_loop :: proc(s: ^Stmt_Foreach) -> bool {
	return first_ref_binding(s.bindings) != nil
}

@(private = "file")
first_ref_binding :: proc(bindings: []Foreach_Binding) -> ^Foreach_Binding {
	for &binding in bindings {
		if binding.is_ref {
			return &binding
		}
		if found := first_ref_binding(binding.group); found != nil {
			return found
		}
	}
	return nil
}

// Where a by-reference loop that cannot be one is reported: at its `&`.
ref_span :: proc(s: ^Stmt_Foreach) -> Span {
	return first_ref_binding(s.bindings).name.span
}

// How a built-in traversal hands over its element: `stored` is the mode of what
// it walks, except that a map's key is always read-only.
@(private = "file")
builtin_yield :: proc(c: ^Compiler, s: ^Stmt_Foreach, stored: Yield_Kind) -> Yield_Desc {
	yield := Yield_Desc{kind = stored}
	if s.kind == .Map {
		yield = yield_pair(c, Yield_Desc{kind = .Borrowed}, yield)
	}
	_, _, yield = foreach_numbered(c, s, INVALID_TYPE, INVALID_TYPE, yield)
	return yield
}

// The traversal's element, item and yield, as each `indexed()` in the header
// numbers them, innermost first. An invalid type stays one.
foreach_numbered :: proc(
	c: ^Compiler, s: ^Stmt_Foreach, element, item: Type_Id, yield: Yield_Desc,
) -> (Type_Id, Type_Id, Yield_Desc) {
	element, item, yield := element, item, yield
	for _ in 0 ..< s.indexings {
		if element != INVALID_TYPE { element = indexed_element_type(c, element) }
		if item != INVALID_TYPE { item = indexed_element_type(c, item) }
		yield = indexed_yield(c, yield)
	}
	return element, item, yield
}

// The `Element` this loop yields, after the header's adapter.
@(private = "file")
foreach_element_type :: proc(k: ^Checker, s: ^Stmt_Foreach, under: Type_Id, info: ^Type_Info) -> Type_Id {
	traversed := s.kind == .Text ? TYPE_RUNE : info.element
	if s.kind == .Map {
		traversed = map_entry_type(k.c, under)
	}
	traversed, _, _ = foreach_numbered(k.c, s, traversed, INVALID_TYPE, Yield_Desc{})
	return traversed
}

@(private = "file")
check_place_foreach :: proc(k: ^Checker, s: ^Stmt_Foreach, subject: Type_Id, info: ^Type_Info) -> Flow_Info {
	#partial switch s.kind {
	case .Array, .Dynamic, .Map:
		if !expr_base(s.iterable).assignable {
			report_not_assignable(k, expr_base(s.iterable), "a by-reference `foreach`")
			return FLOWS
		}
	case .Slice:
		// design.md "Slices": the slice's own `mut`, not its variable's.
		if !info.mutable {
			errorf(
				k.c,
				ref_span(s),
				"L0480",
				"`%s` yields read-only elements, so it cannot be iterated by reference; use `[]mut %s` for mutation, or drop the `&mut` to read them",
				type_name(k.c, subject),
				type_name(k.c, info.element),
			)
			return FLOWS
		}
	case .Range, .Stored_Range:
		errorf(k.c, ref_span(s), "L0457", "a range produces values, so it cannot be iterated by reference")
		return FLOWS
	case .Text:
		errorf(
			k.c, ref_span(s), "L0564",
			"a string yields decoded code points, so it cannot be iterated by reference",
		)
		return FLOWS
	}
	s.element_type = foreach_element_type(k, s, subject, info)
	if !gate_type(k, s.element_type, expr_span(s.iterable)) {
		return FLOWS
	}
	return check_foreach_pattern_and_block(k, s, INVALID_TYPE, builtin_yield(k.c, s, .Mutable))
}

// design.md "Iteration protocol": associated `Element` and `Iterator`,
// `value.iter()`, and `next(self: inout Iterator) -> Option(Element)`.
@(private = "file")
check_protocol_foreach :: proc(k: ^Checker, s: ^Stmt_Foreach, subject: Type_Id) -> Flow_Info {
	if foreach_is_place_loop(s) { return check_mutable_protocol_foreach(k, s, subject) }
	protocol, found := read_protocol(k, subject)
	if !found {
		report_not_iterable(k, s.iterable, subject)
		return FLOWS
	}
	element, iterator, iter := protocol.element, protocol.iterator, protocol.iter
	// Only `reversed()` selects `iter_reverse`.
	if s.reversed {
		reverse := iteration_member(k, subject, "iter_reverse")
		if !iteration_proc_matches(k, symbol_of(k.c, reverse), subject, .Borrow, iterator) {
			errorf(
				k.c,
				expr_span(s.iterable),
				"L0460",
				"`%s` cannot be reversed: it needs `iter_reverse :: proc(self) -> %s`",
				type_name(k.c, subject),
				type_name(k.c, iterator),
			)
			return FLOWS
		}
		iter = reverse
	}
	next, yield, item, usable := protocol_next(k, iterator, element, .Owned, expr_span(s.iterable))
	if !usable {
		return FLOWS
	}

	element, item, yield = foreach_numbered(k.c, s, element, item, yield)
	if !yield_is_owned(yield) {
		s.borrows = true
		s.item_type = item
	}
	bind_protocol_loop(k, s, element, iterator, iter, next)
	return check_foreach_body(k, s, yield)
}

// Says what a loop over a type that is none to iterate was probably for; only a type that
// could be given them is told which members it lacks.
@(private = "file")
report_not_iterable :: proc(k: ^Checker, iterable: Expr, subject: Type_Id) {
	info := underlying_info(k.c, subject)
	kind := type_kind(k.c, type_underlying(k.c, subject))
	next := symbol_of(k.c, find_member(k, subject, intern_identifier(k.c, "next")))
	steps := kind == .Struct && next != nil && next.has_receiver
	needs := "" if steps else ": it needs associated `Element` and `Iterator` members and an `iter` procedure"
	#partial switch kind {
	case .Int, .Untyped_Int, .Float, .Untyped_Float, .Bool, .Untyped_Bool, .Rune, .Untyped_Rune, .Pointer, .Proc:
		needs = ""
	case .Union:
		needs = "" if info.failure_designated else needs
	}
	errorf(k.c, expr_span(iterable), "L0456", "`%s` is not iterable%s", type_name(k.c, subject), needs)
	#partial switch kind {
	case .Int, .Untyped_Int:
		if count := expr_base(iterable).const_value; count.kind == .Integer && bi_sign(count.integer) < 0 { return }
		add_notef(k.c, NO_SPAN, "the numbers from 0 up to it are the range `0 ..< %s`", source_excerpt(k.c, iterable))
		fix_wrapped(k.c, iterable, "0 ..< ", "")
	case .Pointer:
		if type_iterates(k, info.element) {
			add_notef(k.c, NO_SPAN, "what the pointer leads to is read by `^`, as in `p^`")
			fix_followed(k.c, iterable, "^")
		}
	case .Union:
		if info.failure_designated {
			note_held_value(k.c, subject)
		}
	case .Struct:
		if steps {
			add_notef(k.c, NO_SPAN, "it has a `next`, as an iterator does; a loop takes the value that an iterator is made from")
		}
	}
}

@(private = "file")
type_iterates :: proc(k: ^Checker, type: Type_Id) -> bool {
	#partial switch underlying_kind(k.c, type) {
	case .Array, .Slice, .Dynamic_Array, .Map, .String, .String_View:
		return true
	}
	_, iterates := read_protocol(k, type)
	return iterates
}

// What a type's read-only traversal is made of.
Read_Protocol :: struct {
	element, iterator: Type_Id,
	iter:              Symbol_Id,
}

// False when the type has no well-formed read-only traversal.
read_protocol :: proc(k: ^Checker, type: Type_Id) -> (protocol: Read_Protocol, ok: bool) {
	protocol.element = associated_type_of(k, type, "Element")
	protocol.iterator = associated_type_of(k, type, "Iterator")
	protocol.iter = iteration_member(k, type, "iter")
	ok = protocol.element != INVALID_TYPE && protocol.iterator != INVALID_TYPE &&
	     iteration_proc_matches(k, symbol_of(k.c, protocol.iter), type, .Borrow, protocol.iterator)
	return
}

// A protocol loop's traversal, and the members it calls.
bind_protocol_loop :: proc(k: ^Checker, s: ^Stmt_Foreach, element, iterator: Type_Id, iter, next: Symbol_Id) {
	s.kind, s.element_type, s.iterator_type = .Protocol, element, iterator
	s.iter_symbol, s.next_symbol = iter, next
	enroll_synth(k.c, iter)
	enroll_synth(k.c, next)
}

// The iterator's `next`, how it yields against `element`, and what it hands back,
// when it is a `next` the protocol can call. With `report`, one it cannot call is
// reported at `span`.
protocol_next :: proc(k: ^Checker, iterator, element: Type_Id, fallback: Yield_Kind, span: Span, report := true) -> (next: Symbol_Id, yield: Yield_Desc, item: Type_Id, ok: bool) {
	next = iteration_member(k, iterator, "next")
	sym := symbol_of(k.c, next)
	// `next`'s `Item` says how the element is handed over.
	payload := sym != nil ? option_payload(k.c, sym.result) : INVALID_TYPE
	yield = iterator_yield(k.c, element, payload, fallback)
	if !yield_projects(k, element, yield, span, report) {
		return
	}
	// A binding receives a record mode's `Item` as `next` hands it back, which may
	// be a named record (design.md "Yield modes").
	item = yield.kind == .Record ? payload : yield_item_type(k, element, yield, span, report)
	if !iteration_proc_matches(k, sym, iterator, .Inout, option_type(k, item)) {
		if !report {
			return
		}
		errorf(
			k.c,
			span,
			"L0456",
			"`%s` needs `next :: proc(self: inout %s) -> Option(%s)`",
			type_name(k.c, iterator),
			type_name(k.c, iterator),
			type_name(k.c, item),
		)
		// `next` may exist but be excluded by a failed `where`.
		note_excluded_member(k, iterator, "next")
		return
	}
	return next, yield, item, true
}

// design.md "Element bindings": the one binder for every value loop. One name
// binds the whole `Element`; more destructure a record positionally. `yield` is
// how a protocol `next` hands the element over; a built-in traversal decides
// that here.
@(private = "file")
check_foreach_body :: proc(k: ^Checker, s: ^Stmt_Foreach, yield := Yield_Desc{}) -> Flow_Info {
	element := s.element_type
	if !gate_type(k, element, expr_span(s.iterable)) {
		return FLOWS
	}
	handed := yield
	if s.kind != .Protocol {
		// design.md "Borrowing iteration": a container lends its stored elements.
		// Text and ranges generate theirs, so they hand over owned values.
		generated := s.kind == .Text || s.kind == .Range || s.kind == .Stored_Range
		handed = builtin_yield(k.c, s, generated ? .Owned : .Borrowed)
		s.borrows = !yield_is_owned(handed)
		if s.borrows && handed.kind == .Record {
			s.item_type = yield_item_type(k, element, handed, expr_span(s.iterable))
			if s.item_type == INVALID_TYPE {
				return FLOWS
			}
		}
	}
	// An owned element is dropped each step. Asked here too because `indexed()`
	// wraps it in a record of its own.
	if !s.borrows && type_is_managed(k.c, element) {
		contribute_lifecycle_members(k, element)
	}
	return check_foreach_pattern_and_block(k, s, s.item_type, handed)
}

// The header's whole pattern against `s.element_type`, then the body.
check_foreach_pattern_and_block :: proc(k: ^Checker, s: ^Stmt_Foreach, item: Type_Id, desc: Yield_Desc) -> Flow_Info {
	if !check_foreach_pattern(k, s, s.bindings, s.element_type, item, desc, foreach_packed_source(k, s)) {
		return FLOWS
	}
	return check_foreach_block(k, s)
}

// Binds one recursive pattern, for value and place loops alike (only a place
// loop has `&` leaves). `item` is the projected form, where a record of lent
// pointers binds whole; a direct place loop passes INVALID_TYPE. `desc` says
// how each part is handed over, and an `&mut` leaf must land on a mutable one
// (design.md "Element bindings").
@(private = "file")
check_foreach_pattern :: proc(
	k: ^Checker, s: ^Stmt_Foreach, bindings: []Foreach_Binding, logical, item: Type_Id, desc: Yield_Desc,
	packed: string,
) -> bool {
	if len(bindings) == 1 {
		binding := &bindings[0]
		if len(binding.group) > 0 {
			return check_foreach_pattern(k, s, binding.group, logical, item, desc, packed)
		}
		if binding.is_ref && desc.kind != .Mutable {
			report_immutable_ref_leaf(k, binding^, desc)
			return false
		}
		return bind_pattern_leaf(k, s, binding, logical, item, desc, packed)
	}
	// The parser reported a name that is missing, which has no place to report at.
	if bindings[0].name.text == "" && len(bindings[0].group) == 0 {
		return false
	}
	fields, eligible := destructure_fields(
		k, logical, len(bindings), bindings[0].name.span, "L0459", "bound by a `foreach`",
	)
	if !eligible {
		// design.md "Element bindings"
		if raw_data(bindings) == raw_data(s.bindings) && len(bindings) == 2 && !type_is_destructurable(k.c, logical) {
			add_notef(k.c, bindings[0].name.span, "a loop never invents an index; iterate `source.indexed()` to receive one")
		}
		return false
	}
	// design.md "Destructuring": an owned record that `next` hands over is taken
	// apart, which a custom hook forbids. A lent or copied one is projected.
	if desc.kind == .Owned && reject_hooked_destructure(k, logical, bindings[0].name.span) {
		return false
	}
	info := underlying_info(k.c, logical)
	for index in 0 ..< len(bindings) {
		field := symbol_of(k.c, fields[index])
		slot := int(field.index)
		// A record descriptor names each part; any other applies to all of them.
		part := desc.kind == .Record ? desc.fields[slot] : desc
		// design.md "@(packed)": a field of a packed record, and everything
		// stored inside it, may be misaligned.
		origin := packed
		if origin == "" && info.packed {
			origin = identifier_text(k.c, field.name)
		}
		projected := foreach_projected_field(k.c, item, slot)
		if !check_foreach_pattern(k, s, bindings[index:index + 1], field.type, projected, part, origin) {
			return false
		}
	}
	return true
}

@(private = "file")
report_immutable_ref_leaf :: proc(k: ^Checker, binding: Foreach_Binding, desc: Yield_Desc) {
	#partial switch desc.kind {
	case .Owned:
		errorf(
			k.c, binding.name.span, "L0457",
			"`%s` is made by the traversal, like the `indexed()` counter, so it cannot be taken by reference",
			binding.name.text,
		)
	case .Borrowed:
		errorf(
			k.c, binding.name.span, "L0457",
			"`%s` is lent read-only, so it cannot be taken by reference",
			binding.name.text,
		)
	case:
		errorf(
			k.c, binding.name.span, "L0457",
			"`%s` is a record of parts lent separately; bind its fields, and take the mutable ones by reference",
			binding.name.text,
		)
	}
}

// Whether a leaf binds the projected `item`: two different record types.
foreach_projected_record :: proc(c: ^Compiler, logical, item: Type_Id) -> bool {
	if logical == INVALID_TYPE || item == INVALID_TYPE || logical == item { return false }
	a, b := underlying_info(c, logical), underlying_info(c, item)
	return a != nil && b != nil && a.kind == .Struct && b.kind == .Struct
}

// The type field `slot` projects to, when `item` is a record.
foreach_projected_field :: proc(c: ^Compiler, item: Type_Id, slot: int) -> Type_Id {
	info := underlying_info(c, item)
	if info == nil || info.kind != .Struct || slot >= len(info.fields) { return INVALID_TYPE }
	field := symbol_of(c, info.fields[slot])
	return field != nil ? field.type : INVALID_TYPE
}

// A leaf binds its logical type, or the projected record of pointers when both
// are records. A place loop's leaves, like a lending loop's, name storage the
// source still owns, except a part `next` hands over owned (design.md "Element
// bindings"): that leaf owns its value, even beside lent siblings. A projected
// record is the step's own slot, holding the parts' pointers.
@(private = "file")
bind_pattern_leaf :: proc(
	k: ^Checker, s: ^Stmt_Foreach, binding: ^Foreach_Binding, logical, item: Type_Id, part: Yield_Desc,
	packed: string,
) -> bool {
	bound := foreach_projected_record(k.c, logical, item) ? item : logical
	if !gate_type(k, bound, expr_span(s.iterable)) { return false }
	owned := bound == item || yield_is_owned(part)
	// design.md "@(packed)": a writable leaf needs the address of a field
	// that may be misaligned; a read-only one is bound as a copy.
	if packed != "" && binding.is_ref {
		errorf(
			k.c, binding.name.span, "L0614",
			"cannot bind `%s` with `&mut`: it is reached through a packed struct", packed,
		)
		return false
	}
	binding.symbol = bind_loop_name(k, binding^, bound, !owned)
	// It is bound as a copy, which cannot be borrowed (design.md "@(packed)").
	if sym := symbol_of(k.c, binding.symbol); sym != nil && packed != "" && !owned {
		sym.packed_field = packed
	}
	return true
}

// design.md "@(packed)": the elements of a fixed array stored in a packed
// struct are as misaligned as the array. Every other container's elements are
// storage of their own.
@(private = "file")
foreach_packed_source :: proc(k: ^Checker, s: ^Stmt_Foreach) -> string {
	if s.kind != .Array {
		return ""
	}
	field, _ := packed_field_reached(k, s.iterable)
	return field
}

@(private = "file")
check_foreach_block :: proc(k: ^Checker, s: ^Stmt_Foreach) -> Flow_Info {
	outer_header, outer_broken := k.loop_header, k.loop_broken
	k.loop_header, k.loop_broken = false, false
	k.loop_depth += 1
	check_scoped_block(k, s.body)
	k.loop_depth -= 1
	k.loop_header, k.loop_broken = outer_header, outer_broken
	return FLOWS
}

@(private = "file")
bind_loop_name :: proc(k: ^Checker, binding: Foreach_Binding, type: Type_Id, borrows: bool) -> Symbol_Id {
	if !check_new_local(k, binding.name, k.scope) {
		return INVALID_SYMBOL
	}
	id := name_identifier(k.c, binding.name)
	symbol := new_symbol(k.c, Symbol {
		name      = id,
		span      = binding.name.span,
		kind      = .Var,
		type      = type,
		pkg       = k.pkg,
		immutable = !binding.is_ref,
		// Names storage the source still owns.
		borrowed_binding = borrows ? .Loop_Element : .None,
	})
	k.scope.names[id] = symbol
	return symbol
}

// A type is never iterable; an enum name probably meant `.values()`. Whether
// `iterable` names a type, reported as `code`.
reject_type_iterable :: proc(k: ^Checker, iterable: Expr, code: string) -> bool {
	named := resolve_type_syntax(k, iterable)
	if named == INVALID_TYPE {
		return false
	}
	errorf(
		k.c, expr_span(iterable), code,
		"`%s` is a type, so it is not iterable%s",
		type_name(k.c, named),
		type_is_enum(k.c, named) ? "; write `.values()` for its members" : "",
	)
	return true
}
