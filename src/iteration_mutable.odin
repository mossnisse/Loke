// By-reference iteration (design.md "By-reference iteration"): the `iter_mut`
// members and `Mut_Iterator` types the compiler contributes to arrays, slices and
// maps, and the checking of a `foreach` that binds its elements mutably.
package lokec

ensure_mutable_iteration_members :: proc(k: ^Checker, subject: Type_Id) {
	c := k.c
	info := type_of(c, subject)
	if info == nil || .Mutable_Iteration in info.contributed { return }
	info.contributed += {.Mutable_Iteration}
	if type_is_compile_time_only(c, subject) { return }
	#partial switch info.kind {
	case .Map:
		add_mutable_map_members(k, subject)
	case .Array, .Dynamic_Array:
		add_mutable_sequence_members(k, subject, info)
	case .Slice:
		if info.mutable { add_mutable_sequence_members(k, subject, info) }
	}
}

// design.md "By-reference iteration": an entry lends its key read-only and its
// value mutably.
@(private = "file")
add_mutable_map_members :: proc(k: ^Checker, subject: Type_Id) {
	c := k.c
	entry := map_entry_type(c, subject)
	iterator := new_map_cursor_type(c, subject, entry, "Mutable_Map_Iterator")
	type_of(c, iterator).mutable = true
	lent := yield_pair(c, Yield_Desc{kind = .Borrowed}, Yield_Desc{kind = .Mutable})
	item := yield_item_type(k, entry, lent, NO_SPAN, report = false)
	next := synth_self_member(c, "next", .Map_Next, iterator, .Inout, option_type(k, item))
	add_members(c, iterator, []Symbol_Id{next})
	iter := synth_self_member(c, "iter_mut", .Map_Iter, subject, .Inout, iterator)
	add_members(c, subject, []Symbol_Id{new_associated_type(c, "Mut_Iterator", iterator, subject), iter})
}

@(private = "file")
add_mutable_sequence_members :: proc(k: ^Checker, subject: Type_Id, info: ^Type_Info) {
	c := k.c
	element := info.element
	iterator := array_iterator_record(c, "Mutable_Iterator", subject, slice_of(c, element, true), "items", {element = element})
	next := synth_self_member(c, "next", .Slice_Mut_Next, iterator, .Inout, option_type(k, pointer_to(c, element, true)))
	add_members(c, iterator, []Symbol_Id{next})
	// A view walks as any value; a container needs a mutable place.
	receiver := info.kind == .Slice ? Param_Mode.Value : Param_Mode.Inout
	constructor := info.kind == .Dynamic_Array ? Synth_Kind.Dynamic_Iter : Synth_Kind.Array_Iter
	iter := synth_self_member(c, "iter_mut", constructor, subject, receiver, iterator)
	reverse_kind := info.kind == .Dynamic_Array ? Synth_Kind.Dynamic_Iter_Reverse : Synth_Kind.Array_Iter_Reverse
	reverse := synth_self_member(c, "iter_mut_reverse", reverse_kind, subject, receiver, iterator)
	add_members(c, subject, []Symbol_Id{new_associated_type(c, "Mut_Iterator", iterator, subject), iter, reverse})
}

// design.md "By-reference iteration": an `inout` `iter_mut` belongs to a container,
// which must be a mutable place; any other receiver to a mutable view. The
// receiver that counts is the one of the direction the loop walks.
check_mutable_protocol_foreach :: proc(k: ^Checker, s: ^Stmt_Foreach, subject: Type_Id) -> Flow_Info {
	protocol, found := mutable_protocol(k, subject)
	if !found {
		report_not_mutably_iterable(k, s, subject)
		return FLOWS
	}
	element, iterator, iter, receiver := protocol.element, protocol.iterator, protocol.iter, protocol.receiver
	if s.reversed {
		iter = iteration_member(k, subject, "iter_mut_reverse")
		reversible: bool
		if receiver, reversible = mutable_iteration_receiver(k, iter, subject, iterator); !reversible {
			report_not_mutably_reversible(k, expr_span(s.iterable), subject)
			return FLOWS
		}
	}
	if receiver == .Inout && !expr_base(s.iterable).assignable {
		report_not_assignable(k, expr_base(s.iterable), "a by-reference `foreach`")
		return FLOWS
	}
	next, yield, item, usable := protocol_next(k, iterator, element, .Mutable, expr_span(s.iterable))
	if !usable { return FLOWS }
	if !gate_type(k, element, expr_span(s.iterable)) { return FLOWS }
	logical, projected, handed := foreach_numbered(k.c, s, element, item, yield)
	// A record of lent parts binds through its projection, as a lending loop's does.
	if yield.kind == .Record {
		s.item_type = projected
	}
	bind_protocol_loop(k, s, logical, iterator, iter, next)
	return check_foreach_pattern_and_block(k, s, s.item_type, handed)
}

// What a type's mutable traversal is made of.
Mutable_Protocol :: struct {
	element, iterator: Type_Id,
	iter:              Symbol_Id,
	receiver:          Param_Mode,
}

// False when the type has no well-formed mutable traversal.
mutable_protocol :: proc(k: ^Checker, type: Type_Id) -> (protocol: Mutable_Protocol, ok: bool) {
	protocol.element = associated_type_of(k, type, "Element")
	protocol.iterator = associated_type_of(k, type, "Mut_Iterator")
	if protocol.element == INVALID_TYPE || protocol.iterator == INVALID_TYPE { return }
	protocol.iter = iteration_member(k, type, "iter_mut")
	protocol.receiver, ok = mutable_iteration_receiver(k, protocol.iter, type, protocol.iterator)
	return
}

// The mutable traversal of a mutable view: one whose `iter_mut` takes no `inout`
// receiver, so any value of it walks mutably (design.md "By-reference iteration").
mutable_view_protocol :: proc(k: ^Checker, type: Type_Id) -> (protocol: Mutable_Protocol, ok: bool) {
	protocol, ok = mutable_protocol(k, type)
	return protocol, ok && protocol.receiver != .Inout
}

// The receiver of a well-formed `iter_mut` or `iter_mut_reverse`: `.Inout`, or
// `.Borrow` for a borrowed or value one.
mutable_iteration_receiver :: proc(k: ^Checker, member: Symbol_Id, subject, iterator: Type_Id) -> (Param_Mode, bool) {
	sym := symbol_of(k.c, member)
	if sym == nil || sym.kind != .Proc { return .Borrow, false }
	mode := Param_Mode.Borrow
	if info := type_of(k.c, sym.proc_type); info != nil && len(info.param_modes) == 1 && info.param_modes[0] == .Inout {
		mode = .Inout
	}
	return mode, iteration_proc_matches(k, sym, subject, mode, iterator)
}

// Why a mutable traversal of `subject` cannot walk backward.
@(private = "file")
report_not_mutably_reversible :: proc(k: ^Checker, span: Span, subject: Type_Id) {
	errorf(k.c, span, "L0460", "`%s` cannot be reversed mutably: it needs `iter_mut_reverse`", type_name(k.c, subject))
}

// A read view over a container, stored or written in the header, says how to
// ask for a mutable one (design.md "Iteration adapters").
@(private = "file")
report_not_mutably_iterable :: proc(k: ^Checker, s: ^Stmt_Foreach, subject: Type_Id) {
	info := underlying_info(k.c, subject)
	if info.adapter_kind == .Reversed {
		if source, viewed := mutable_view_protocol(k, info.key); viewed {
			report_stored_reversal(k, expr_span(s.iterable), info.key, source.iterator)
			return
		}
	}
	if info.adapter_kind == .Indexed && underlying_kind(k.c, info.key) == .Map {
		errorf(k.c, ref_span(s), "L0457", "`indexed()` over a map entry is not a mutable traversal; count with a variable")
		return
	}
	if info.adapter_kind == .Indexed || info.adapter_kind == .Reversed {
		name := info.adapter_kind == .Indexed ? "indexed" : "reversed"
		errorf(
			k.c, ref_span(s), "L0457",
			"`%s()` over `%s` is a read-only view, so it cannot be iterated by reference",
			name, type_name(k.c, info.key),
		)
		add_notef(
			k.c, expr_span(s.iterable),
			"apply `%s()` to a mutable view instead, such as `values[mut :].%s()` for an array or `items.slice().%s()` for a `Small_Array`",
			name, name, name,
		)
		return
	}
	if info.view_kind != .None && info.view_kind != .Rune_Offsets {
		errorf(k.c, ref_span(s), "L0457", "a map view is read-only, so it cannot be iterated by reference")
		add_notef(k.c, expr_span(s.iterable), "mutate a map's values with `foreach (key, &mut value in table)`")
		return
	}
	errorf(
		k.c, ref_span(s), "L0457",
		"`%s` cannot be iterated by reference: it needs `Element`, `Mut_Iterator`, and an `iter_mut` returning it",
		type_name(k.c, subject),
	)
}

// design.md "Iteration adapters": a stored `reversed()` walks a mutable view
// mutably only through an `iter_mut_reverse` that, like the view's `iter_mut`,
// takes no `inout` receiver.
@(private = "file")
report_stored_reversal :: proc(k: ^Checker, span: Span, source, iterator: Type_Id) {
	reverse := iteration_member(k, source, "iter_mut_reverse")
	if receiver, ok := mutable_iteration_receiver(k, reverse, source, iterator); !ok || receiver != .Inout {
		report_not_mutably_reversible(k, span, source)
		return
	}
	errorf(
		k.c, span, "L0460",
		"a `reversed()` view of `%s` cannot be iterated by reference: its `iter_mut_reverse` takes `self: inout`",
		type_name(k.c, source),
	)
	add_notef(k.c, span, "write `.reversed()` in the `foreach` header over a mutable place instead")
}
