// What each argument of a call lends it, and what a callee may use through it
// (design.md "Weakening and reborrows").
package lokec

// An `inout` receiver invalidates borrows of it (design.md "Receiver forms"), and
// its held borrows stay live through the call, as `iterator.next()` reads its slice.
// It does so when the call starts: until then the receiver is reserved (design.md
// "Weakening and reborrows"), held as a `self: ^` receiver holds its place.
@(private = "file")
prov_inout_receiver :: proc(
	graph: ^Flow_Graph, v: ^Expr_Call, index: int, input: Prov_Call_Input, borrowed: ^[]int, reserved: ^[dynamic]Prov_Reserved,
) -> (actual: []int) {
	c := graph.k.c
	argument := v.bound[index]
	borrowed^ = prov_join(graph, borrowed^, prov_carrier_slots(graph, argument))
	root, path, named := prov_place_of(graph, argument)
	carriers: []int
	below: []Proj_Step
	through, reserving := false, false
	hold: []int
	watched: []Prov_Reserved_Place
	mark: Prov_Reserve_Mark
	switch {
	case named:
		prov_walk_subscripts(graph, argument)
		hold = prov_reserve_place(graph, root, path, .Invalidate, v.span, "modified", expr_span(argument), "borrow")
		mark, reserving = prov_begin_reserve(graph), true
		block, at := prov_access(graph, root, path, .Invalidate, v.span, "modified")
		if input.container != .None && !container_op_releases(input.container) { prov_keeps_storage(graph, block, at) }
	case prov_place_reservable(graph, argument):
		// The receiver's value is read, as `prov_invalidate` walks it, which uses
		// the carriers it holds: only read while it is reserved.
		type := prov_type(graph, argument)
		held, at, _ := prov_read_through_carrier(graph, argument, reads_only = true)
		prov_load_content(graph, held, at, type, expr_span(argument), reads_only = true, place = argument)
		hold = prov_place_loan(graph, held, at, false, "borrow", argument, borrows = true, reserved = .Call)
		watched = prov_reserved_carriers(graph, argument)
		mark, reserving = prov_begin_reserve(graph), true
		prov_reread_through(graph, argument)
		carriers, below, through = prov_read_through_carrier(graph, argument, store = true, again = true)
		prov_write_through(graph, carriers, below, v.span, "write", argument)
	case:
		carriers, below, through = prov_invalidate(graph, argument, v.span, "modified")
	}
	// What stays live through the call, which joins `borrowed` when the loan starts.
	lent: []int
	// design.md "Borrowing iteration": a result derived from a view the
	// receiver holds names that view's source, not the receiver, so
	// advancing the receiver cannot invalidate an element already handed
	// back. The summary tells the two apart, or the callee's contract.
	lends := !input.result_inout && prov_result_reads_through_receiver(c, v, prov_type(graph, v), index) ||
	         prov_receiver_contract(c, symbol_of(c, v.resolution.chosen_overload)) == .Lends_Held
	removes := .Removes_Element in CONTAINER_OP_EFFECTS[input.container]
	switch {
	case lends && through:
		actual = prov_load_content(graph, carriers, below, prov_type(graph, argument), expr_span(argument), reads_only = true, place = argument)
	case lends:
		actual = prov_carrier_slots(graph, argument)
	case named && removes:
		// A removal returns what the element held, not a container borrow, and
		// leaves the container nothing of it (`Prov_Reborrow.moved`).
		element := underlying_info(c, prov_type(graph, argument)).element
		taken := len(graph.reborrows)
		actual = prov_read_content(graph, root, prov_element_path(graph, v, path, input.container), element, v.span)
		for &reborrow in graph.reborrows[taken:] {
			reborrow.moved = true
		}
		lent = actual
	case named:
		actual = prov_join(graph, prov_carrier_slots(graph, argument),
			prov_borrow(graph, root, path, true, expr_span(argument), "borrow"))
		lent = actual
	case through && removes:
		// The same as above, read through what it is behind.
		element := underlying_info(c, prov_type(graph, argument)).element
		actual = prov_load_content(graph, carriers, prov_element_path(graph, v, below, input.container), element, v.span)
		for slot in actual {
			graph.prov_slots[slot].moved_out = true
		}
		lent = actual
	case through:
		// design.md "Weakening and reborrows": a receiver behind a carrier is
		// borrowed as `&mut p^` is, for that place only.
		actual = prov_place_loan(graph, carriers, below, true, "borrow", argument, borrows = true)
		lent = actual
	case !removes:
		// design.md "`inout` results": a part of one, as `get(inout x).items`, which
		// the walk above evaluated.
		actual, _ = prov_inout_result_place(graph, argument, expr_span(argument))
		lent = actual
	}
	if reserving {
		prov_end_reserve(graph, reserved, mark, index, hold, actual, lent, watched)
		return nil
	}
	borrowed^ = prov_join(graph, borrowed^, lent)
	return actual
}

// design.md "Receiver forms": a read-only borrow of the caller's value, plus
// whatever borrows the receiver itself carries.
@(private = "file")
prov_borrowed_argument :: proc(
	graph: ^Flow_Graph, v: ^Expr_Call, index: int, input: Prov_Call_Input, borrowed: ^[]int, reserved: ^[dynamic]Prov_Reserved,
) -> []int {
	c := graph.k.c
	argument := v.bound[index]
	is_receiver := index == 0 && input.has_receiver
	if prov_copied_first(graph, index, argument, input) {
		return prov_hold_copied(graph, v, argument, reserved)
	}
	// design.md "Iteration adapters": a map view borrows the map.
	what := index == 0 && .Returns_View in CONTAINER_OP_EFFECTS[input.container] ? "view" : "borrow"
	held := walk_flow_expr(graph, argument)
	loan := prov_borrow_argument(graph, v, index, argument, what)
	// A `value: T` callee shares the owner's allocations only for the call
	// (design.md "Parameter semantics and ABI lowering"): the argument stays
	// borrowed until it returns, but the result cannot derive from it. So with a
	// receiver that is only copied.
	copies := is_receiver && prov_receiver_contract(c, symbol_of(c, v.resolution.chosen_overload)) == .Copies
	if copies || input.arguments[index].mode == .Value {
		borrowed^ = prov_join(graph, borrowed^, loan)
		return held
	}
	if is_receiver && type_underlying(c, prov_type(graph, argument)) == type_underlying(c, input.arguments[index].type) {
		graph.receiver_content[v] = held
	}
	return prov_join(graph, held, loan)
}

// Whether argument `index` of `v`, or `operand` of its pack, is a place that an insertion
// copies before it does anything else (design.md "Container insertion"). `find_or_insert`
// is not one: it copies only once it has looked for the key.
@(private = "file")
prov_copied_first :: proc(graph: ^Flow_Graph, index: int, operand: Expr, input: Prov_Call_Input) -> bool {
	#partial switch input.container {
	case .Append:
		if index != 1 { return false }
	case .Insert, .Map_Try_Insert:
		if index != container_inserted_slot(input.container) { return false }
	case:
		return false
	}
	return type_is_managed(graph.k.c, prov_type(graph, operand)) && expression_is_borrowed_place(operand)
}

// What `operand` (`prov_copied_first`) holds. Its place is borrowed until the call
// starts, when it is copied: it is evaluated by its address, which the arguments after
// it must leave valid.
@(private = "file")
prov_hold_copied :: proc(graph: ^Flow_Graph, v: ^Expr_Call, operand: Expr, reserved: ^[dynamic]Prov_Reserved) -> []int {
	held := walk_flow_expr(graph, operand)
	hold := prov_borrow_argument(graph, v, -1, operand, "borrow")
	prov_end_reserve(graph, reserved, prov_begin_reserve(graph), -1, hold, nil, nil)
	return held
}

// The read-only borrow of `argument`, walked already, that argument `index` of `v`
// makes; -1 for one of a pack.
@(private = "file")
prov_borrow_argument :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int, argument: Expr, what: string) -> (loan: []int) {
	if root, path, ok := prov_place_of(graph, argument); ok && !expression_converts_storage(argument) {
		loan = prov_borrow(graph, root, path, false, expr_span(argument), what)
	} else if carriers, below, through := prov_read_through_carrier(graph, argument, reads_only = true, again = true); through {
		// `Type.method(&value)`, or a place behind a pointer, which is borrowed as
		// `&p^.field` is: for that place only (design.md "Weakening and reborrows").
		loan = prov_place_loan(graph, carriers, below, false, what, argument, borrows = true)
	} else if index == 0 && prov_dispatches_on_view(graph.k.c, v) {
		// design.md "Borrowed dynamic interface values": the slot is given the
		// viewed value, never the view itself, so a temporary view lends only
		// what it views, which walking it gave.
	} else if place, in_result := prov_inout_result_place(graph, argument, expr_span(argument)); in_result {
		loan = place
	} else {
		temporary := prov_temp_root(graph, expr_span(argument))
		graph.roots[int(temporary)].task_owned = v == graph.spawning
		loan = prov_borrow(graph, temporary, nil, false, v.span, what)
	}
	return loan
}

// One argument of `v`, in slot `index`: what it lends to the call. Loans that
// must stay live through the call are added to `borrowed`. A mutable loan the
// argument takes is added to `reserved` instead, and what the argument lends is
// then known where the call starts (`prov_start_reserved`).
@(private)
prov_call_argument :: proc(
	graph: ^Flow_Graph, v: ^Expr_Call, index: int, input: Prov_Call_Input, borrowed: ^[]int, reserved: ^[dynamic]Prov_Reserved,
) -> (actual: []int) {
	c := graph.k.c
	argument := v.bound[index]
	is_lent := prov_receiver_is_lent(graph, v, index)
	param_type := input.arguments[index].type
	switch prov_argument_kind(graph, v, index, input) {
	case .Absent:
		return actual
	case .Pack:
		// design.md "Variadic parameters": the pack slot holds no written
		// expression unless a sole spread is forwarded.
		// Each operand lends as one argument of its type would: an element as the
		// pack's element, a spread as the slice it views. A mutable carrier passed
		// by name is reborrowed, so `fill(out, out)` uses `out` while it is lent.
		// A spread at the pack's type is copied in, so what a callee may keep of it
		// lies a load further down than of an element (`prov_argument_kept`).
		element := slice_element(c, param_type)
		// Grown in place: joined an operand at a time, each list would be copied
		// once per operand.
		lends := make([dynamic]int, graph.alloc)
		spreads := make([dynamic]int, graph.alloc)
		elements := make([dynamic]int, graph.alloc)
		for packed in v.variadic_pack {
			operand := packed.value
			type := packed.spread ? prov_pack_spread_type(c, prov_type(graph, operand), param_type) : element
			lent: []int
			if reserving := prov_reserve_argument(graph, operand, type); reserving.form != .None {
				// The pack's actual names what the operand lends, which is defined
				// where the call starts, and joins `borrowed` there.
				mark := prov_begin_reserve(graph)
				carried := prov_take_reserved_argument(graph, operand, reserving)
				lent = prov_lend_argument(graph, carried, type, borrowed^, expr_span(operand))
				prov_end_reserve(graph, reserved, mark, -1, reserving.hold, nil, lent, reserving.watched)
			} else {
				copied := !packed.spread && prov_copied_first(graph, index, operand, input)
				carried := copied ? prov_hold_copied(graph, v, operand, reserved) : walk_flow_expr(graph, operand)
				lent = prov_lend_argument(graph, carried, type, borrowed^, expr_span(operand))
				borrowed^ = prov_join(graph, borrowed^, lent)
			}
			append(&lends, ..lent)
			append(type == param_type ? &spreads : &elements, ..lent)
		}
		if len(spreads) > 0 {
			graph.pack_operands[v] = {elements = elements[:], spreads = spreads[:]}
		}
		return lends[:]
	case .Moved_Receiver:
		actual = prov_consume(graph, argument, expr_span(argument), "moved")
		borrowed^ = prov_join(graph, borrowed^, actual)
		return actual
	case .Inout_Result:
		// design.md "`inout` results": an `inout` call result passed on `inout`
		// is the place its own `inout` arguments borrow.
		walk_flow_expr(graph, argument)
		actual, _ = prov_inout_result_place(graph, argument, expr_span(argument))
		borrowed^ = prov_join(graph, borrowed^, actual)
		if index == 0 && .Removes_Element in CONTAINER_OP_EFFECTS[input.container] {
			element := underlying_info(c, prov_type(graph, argument)).element
			actual = prov_load_content(graph, actual, prov_element_path(graph, v, nil, input.container), element, v.span)
			for slot in actual {
				graph.prov_slots[slot].moved_out = true
			}
		}
		return actual
	case .Inout_Receiver:
		return prov_inout_receiver(graph, v, index, input, borrowed, reserved)
	case .Inout_Place:
		// design.md "Weakening and reborrows": reserved until the call starts.
		root, path, _ := prov_place_of(graph, argument)
		span := expr_span(argument)
		prov_walk_subscripts(graph, argument)
		hold := prov_reserve_place(graph, root, path, .Write, span, "", span, "borrow")
		mark := prov_begin_reserve(graph)
		prov_access(graph, root, path, .Write, span)
		actual = prov_join(graph, prov_carrier_slots(graph, argument), prov_borrow(graph, root, path, true, span, "borrow"))
		prov_end_reserve(graph, reserved, mark, index, hold, actual, actual)
		return nil
	case .Inout_Through:
		// design.md "Weakening and reborrows": `inout p^` lends what `p` names,
		// as `&mut p^` would, so `p` is suspended for the call, and only read
		// while the loan is reserved.
		span := expr_span(argument)
		if !prov_place_reservable(graph, argument) {
			carriers, below, _ := prov_read_through_carrier(graph, argument)
			prov_write_through(graph, carriers, below, span, "mutable argument", argument)
			actual = prov_lend_place(graph, carriers, below, borrowed^, argument)
			borrowed^ = prov_join(graph, borrowed^, actual)
			return actual
		}
		watched := prov_reserved_carriers(graph, argument)
		start := prov_begin_evaluation(graph)
		held, below, _ := prov_read_through_carrier(graph, argument, reads_only = true)
		carriers := prov_end_evaluation(graph, start, held, watched, argument)
		hold := prov_reserve_carriers(graph, held, span)
		mark := prov_begin_reserve(graph)
		if carriers == nil {
			carriers, _, _ = prov_read_through_carrier(graph, argument, again = true)
		}
		prov_write_through(graph, carriers, below, span, "mutable argument", argument)
		actual = prov_lend_place(graph, carriers, below, borrowed^, argument)
		prov_end_reserve(graph, reserved, mark, index, hold, actual, actual, watched)
		return nil
	case .Lookup_Receiver:
		// `lookup_value` copies the payload, carrying its stored dependencies.
		map_type := prov_type(graph, argument)
		value_type := underlying_info(c, map_type).element
		value := []Proj_Step{prov_map_call_step(graph, v), proj_field(PROJ_MAP_VALUE)}
		if root, path, ok := prov_place_of(graph, argument); ok {
			prov_walk_subscripts(graph, argument)
			prov_access(graph, root, path, .Read, expr_span(argument))
			actual = prov_read_content(graph, root, prov_concat_path(graph, path, value), value_type, v.span)
		} else {
			receiver := walk_flow_expr(graph, argument)
			actual = prov_project_content(graph, receiver, map_type, value, value_type, v.span)
		}
		actual = prov_wrapped_content(graph, v, actual, value_type, 1)
	case .Only_Read_Slice:
		ident, _ := prov_plain_slice_local(graph, argument)
		prov_read_ident(graph, ident, reads_only = true)
		return actual
	case .Measured_Receiver:
		// A carrier holds its length, so that is a read of the carrier. An owner's is
		// beside what it holds, which it reads nothing of. It is still a call, so what
		// the receiver holds must last for it.
		kept: []int
		if type_is_carrier(c, prov_type(graph, argument)) {
			kept = prov_read_carrier(graph, argument, true)
		} else if root, path, named := prov_place_of(graph, argument); named {
			// What a container stores is the content of a loan of it.
			prov_walk_subscripts(graph, argument)
			prov_access(graph, root, path, .Read, expr_span(argument), reads_only = true)
			prov_emit(graph, Prov_Event{kind = .Live, sources = prov_borrow(graph, root, path, false, expr_span(argument), "borrow"), span = expr_span(argument), hands_on = true})
			return actual
		} else if carriers, below, through := prov_read_through_carrier(graph, argument, reads_only = true); through {
			prov_read_through(graph, carriers, below, expr_span(argument), argument)
			kept = carriers
		}
		prov_emit(graph, Prov_Event{kind = .Live, keeps_live = kept, span = expr_span(argument)})
		return actual
	case .Borrowed:
		actual = prov_borrowed_argument(graph, v, index, input, borrowed, reserved)
	case .Read_Only:
		// Weakened to a read-only parameter, the carrier is only read, all of
		// what it points to, while what is stored there keeps its capability.
		actual = prov_read_carrier(graph, argument, true)
		if prov_call_may_use_reach(graph, v) {
			if reached := prov_use_reached(graph, actual, param_type, expr_span(argument)); reached >= 0 {
				prov_write_through(graph, prov_one(graph, reached), nil, expr_span(argument), "mutable argument")
			}
		}
		prov_read_through(graph, actual, nil, expr_span(argument))
	case .Value:
		// design.md "Weakening and reborrows": the events from `mark` on are the
		// mutable loan, which starts with the call.
		reserving := is_lent ? {} : prov_reserve_argument(graph, argument, param_type)
		mark: Prov_Reserve_Mark
		if reserving.form == .None {
			actual = walk_flow_expr(graph, argument)
		} else {
			mark = prov_begin_reserve(graph)
			actual = prov_take_reserved_argument(graph, argument, reserving)
		}
		reached := -1
		if !is_lent {
			reached = prov_use_reached(graph, actual, param_type, expr_span(argument))
		}
		// A callee given a mutable carrier may write what it names, below where
		// the argument points, as `[count]` for `&mut h^.count` or a record
		// holding it; a read-only one reads it, also beside a mutable one in a record.
		// Either way it may write through a mutable carrier stored there.
		if type_carries_borrow(c, param_type).mutable {
			written, read := prov_split_read_only(graph, actual)
			prov_write_through(graph, written, nil, expr_span(argument), "mutable argument")
			prov_read_through(graph, read, nil, expr_span(argument))
			if reached >= 0 {
				prov_write_through(graph, prov_one(graph, reached), nil, expr_span(argument), "mutable argument")
			}
		} else {
			if type_is_carrier(c, param_type) {
				prov_read_through(graph, actual, nil, expr_span(argument))
			}
			if reached >= 0 {
				prov_write_reached(graph, reached, expr_span(argument), "mutable argument")
			}
		}
		if reserving.form != .None {
			prov_use_reached_in_record(graph, v, index, argument, actual, param_type)
			actual = prov_lend_argument(graph, actual, param_type, borrowed^, expr_span(argument))
			prov_end_reserve(graph, reserved, mark, index, reserving.hold, actual, actual, reserving.watched)
			return nil
		}
	}
	prov_use_reached_in_record(graph, v, index, argument, actual, param_type)
	actual = prov_lend_argument(graph, actual, param_type, borrowed^, expr_span(argument), is_lent)
	borrowed^ = prov_join(graph, borrowed^, actual)
	return actual
}

// What `actual`, passed as a parameter of `type`, lends the call. A mutable carrier
// passed on as one is reborrowed until the call and what it returns are done with
// it, so no other argument may use it meanwhile. A record holding one is lent as
// its carriers are (design.md "Values that contain borrows"). One that `is_lent`
// already (`prov_receiver_is_lent`) is the place the call borrows instead. `borrowed` is
// what the arguments before it lend. It takes this where the loan starts, which is the caller's to say: here, or for a
// reserved argument where the call starts (`Prov_Reserved.lent`).
@(private = "file")
prov_lend_argument :: proc(graph: ^Flow_Graph, actual: []int, type: Type_Id, borrowed: []int, span: Span, is_lent := false) -> []int {
	c := graph.k.c
	prov_reborrow(graph, actual, type)
	if is_lent {
		return actual
	}
	if type_carries_borrow(c, type).mutable {
		return prov_lend_carrier(graph, actual, borrowed, span)
	}
	if type_is_carrier(c, type) {
		// design.md "Weakening and reborrows": an existing mutable carrier
		// weakened to a read-only parameter is reborrowed for the call, which
		// suspends it while later arguments are evaluated.
		return prov_reborrow_traversal(graph, actual, span, false)
	}
	return actual
}

// design.md "Weakening and reborrows": what `carriers` hold while the loan of them
// is reserved: each named mutable one is reborrowed read-only, so it is not
// written through, nor reborrowed mutably, until the call starts. So is one read
// on the way to the place, whose own value was captured before the indices after
// it ran (`prov_reach_hop`): the hold starts here, where the place is complete,
// and an index that used the carrier it was read from is no conflict with it.
@(private = "file")
prov_reserve_carriers :: proc(graph: ^Flow_Graph, carriers: []int, span: Span) -> []int {
	made := len(graph.reborrows)
	hold := prov_reborrow_each(graph, carriers, span, false, proc(graph: ^Flow_Graph, slot: int) -> bool {
		return prov_slot_is_mutable_carrier(graph, slot) || graph.prov_slots[slot].kind == .Temporary
	})
	prov_mark_reserved(graph, made)
	// What such a temporary reborrows is held through it, for the call too.
	for slot in carriers {
		if graph.prov_slots[slot].kind != .Temporary {
			continue
		}
		deriving := prov_reborrows_deriving(graph, slot)
		for reborrow in prov_next_reborrow(graph, &deriving) {
			reborrow.reserved = .Call
		}
	}
	return hold
}

// The reborrows made since there were `made` hold a place for a call, so a
// diagnostic calls them reserved (`Prov_Reborrow.reserved`).
@(private = "file")
prov_mark_reserved :: proc(graph: ^Flow_Graph, made: int) {
	for &reborrow in graph.reborrows[made:] {
		reborrow.reserved = .Call
	}
}

// How an argument takes a mutable loan its call reserves (`prov_reserve_argument`).
Prov_Reserved_Form :: enum u8 {
	None,
	// `&mut place` as written, which borrows the place.
	Borrow,
	// A place holding mutable carriers, read where it is: a carrier, a record
	// holding some, or the carrier a reslice `xs[mut lo:hi]` is of.
	Carrier,
}

// The form of `argument`, given to a parameter of `parameter`, with the place a
// `Carrier` is read from and the reslice giving its bounds, if it is one.
@(private = "file")
prov_reserved_form :: proc(
	graph: ^Flow_Graph, argument: Expr, parameter: Type_Id,
) -> (form: Prov_Reserved_Form, place: Expr, bounds: ^Expr_Slice) {
	c := graph.k.c
	clean :: proc(graph: ^Flow_Graph, e: Expr) -> bool {
		base := expr_base(e)
		if base == nil || base.extended {
			return false
		}
		repr := prov_repr(graph, e)
		return repr.erased_from == INVALID_TYPE && repr.view_from == INVALID_TYPE
	}
	if !type_carries_borrow(c, parameter).mutable || type_is_region_provider(c, parameter) || !clean(graph, argument) {
		return
	}
	place = argument
	if prov_borrows_place(argument) {
		if borrowed, _, _, _ := prov_borrowed_place(graph, argument); borrowed != nil {
			return .Borrow, nil, nil
		}
		// A reslice of a carrier borrows nothing new: it lends the carrier.
		is_slice: bool
		if bounds, is_slice = argument.(^Expr_Slice); !is_slice || !clean(graph, bounds.operand) {
			return .None, nil, nil
		}
		place = bounds.operand
	}
	type := prov_type(graph, place)
	if !type_carries_borrow(c, type).mutable || type_is_region_provider(c, type) || !prov_reads_as_place(graph, place) {
		return .None, nil, nil
	}
	if _, _, named := prov_place_of(graph, place); !named {
		if _, is_ident := place.(^Expr_Ident); !is_ident && !prov_place_reservable(graph, place) {
			return .None, nil, nil
		}
	}
	return .Carrier, place, bounds
}

// An argument whose mutable loan its call reserves (`prov_reserve_argument`).
Prov_Reserved_Argument :: struct {
	form:    Prov_Reserved_Form,
	// `Carrier`: the place its carriers are read from.
	place:   Expr,
	// What it holds until the call starts.
	hold:    []int,
	// The places holding the carriers it was reached through
	// (`Prov_Reserved.watched`).
	watched: []Prov_Reserved_Place,
	// What the call uses instead of finding the place again (`prov_end_evaluation`).
	evaluated: []int,
}

// design.md "Weakening and reborrows": whether `argument`, given to a parameter
// that takes a mutable carrier, takes a loan the call reserves: `&mut place`
// written as the argument, or mutable carriers read from a place. If so it is
// evaluated here, read-only, and `prov_take_reserved_argument` takes the loan
// where the call starts. `None` for a carrier the argument computes, as a call's
// result, which is in use from where it is made.
@(private = "file")
prov_reserve_argument :: proc(graph: ^Flow_Graph, argument: Expr, parameter: Type_Id) -> (reserved: Prov_Reserved_Argument) {
	bounds: ^Expr_Slice
	reserved.form, reserved.place, bounds = prov_reserved_form(graph, argument, parameter)
	switch reserved.form {
	case .None:
		return
	case .Borrow:
		ok: bool
		if reserved.hold, reserved.watched, reserved.evaluated, ok = prov_reserve_borrow(graph, argument); !ok {
			return {}
		}
		return
	case .Carrier:
	}
	place := reserved.place
	span := expr_span(argument)
	if root, path, named := prov_place_of(graph, place); named {
		reserved.watched = make([]Prov_Reserved_Place, 1, graph.alloc)
		reserved.watched[0] = Prov_Reserved_Place{root, path}
	} else {
		reserved.watched = prov_reserved_carriers(graph, place)
	}
	// The place is read here, once, so a map's element is cloned out here
	// (`prov_read_index`); where the call starts it is only found again.
	prov_map_element_read_effects(graph, place)
	// A carrier read out of a record reborrows the record read-only, which holds it
	// too.
	made := len(graph.reborrows)
	start := prov_begin_evaluation(graph)
	held := prov_read_carrier(graph, place, true)
	prov_mark_reserved(graph, made)
	if bounds != nil {
		held = prov_walk_slice_bounds(graph, bounds, held)
	}
	reserved.evaluated = prov_end_evaluation(graph, start, held, reserved.watched, place)
	prov_reserve_through(graph, held, nil, span, "mutable argument")
	reserved.hold = prov_reserve_carriers(graph, held, span)
	return
}

// The mutable loan of an argument `prov_reserve_argument` reserved, taken where
// the call starts without evaluating the argument again: what walking it would
// read.
@(private = "file")
prov_take_reserved_argument :: proc(graph: ^Flow_Graph, argument: Expr, reserved: Prov_Reserved_Argument) -> (carried: []int) {
	if reserved.form == .Borrow {
		return prov_take_reserved_borrow(graph, argument, reserved.evaluated)
	}
	place := reserved.place
	_, is_ident := place.(^Expr_Ident)
	if reserved.evaluated != nil {
		carried = reserved.evaluated
	} else if _, _, named := prov_place_of(graph, place); named || is_ident {
		carried = prov_reread_carrier(graph, place)
	} else {
		carried = prov_reread_through(graph, place)
	}
	// A copy that runs a hook hands it what the value holds (`walk_flow_expr`).
	if copied := expr_base(place).copied_as; copied != INVALID_TYPE {
		prov_copy_of_held_effects(graph, copied, carried, expr_base(place).span)
	}
	return carried
}

// design.md "Weakening and reborrows": a carrier handed to a call lets the
// callee use the carriers stored where it points, so passing `list` uses
// `list^.head`, which a mutable copy of it, as `node := list^.head`, suspends
// until its last use. A mutable carrier stored behind a read-only one keeps its capability
// (design.md "Values that contain borrows"), so a call given the read-only one may write
// through it too, and only a `copy` that runs nothing just reads them.
// The slot the load reads into, or -1 when there is none.
@(private = "file")
prov_use_reached :: proc(graph: ^Flow_Graph, slots: []int, parameter: Type_Id, span: Span, copy := false) -> int {
	c := graph.k.c
	if !prov_carrier_reaches_mutable(c, parameter) {
		return -1
	}
	return prov_load_reached(graph, slots, span, reads_only = copy && !carrier_is_mutable(c, parameter))
}

// A write through each mutable carrier that the load into `reached` read, and through no
// read-only one (`Prov_Event.reached`).
@(private)
prov_write_reached :: proc(graph: ^Flow_Graph, reached: int, span: Span, verb: string) {
	if first := prov_write_through(graph, prov_one(graph, reached), nil, span, verb); first >= 0 {
		for &event in graph.blocks[graph.current].prov[first:] { event.reached = reached + 1 }
	}
}

// Whether a mutable carrier may be stored where a carrier of `type` points, or any number
// of loads below that.
@(private = "file")
prov_carrier_reaches_mutable :: proc(c: ^Compiler, type: Type_Id) -> bool {
	return type_is_carrier(c, type) && !type_is_region_provider(c, type) && type_leads_to_mutable(c, type)
}

// design.md "Weakening and reborrows": code given `slots` uses every mutable carrier they
// lead to, at any depth and whatever way it was given them, so a live reborrow of any of it
// is a conflict. One load of them all, into a slot of its own, or -1 when they lead to none.
// A carrier whose type leads to none is left out: the storage it names may be of another
// type that does, as a view split out of a view borrows that view. The code is still given
// it, so a reborrow it holds is no conflict (`Prov_Event.beside`).
@(private = "file")
prov_load_reached :: proc(graph: ^Flow_Graph, slots: []int, span: Span, reads_only := false, repeats_inner := false, beside: []int = nil) -> int {
	c := graph.k.c
	into := make([dynamic]int, 0, len(slots), graph.alloc)
	for slot in slots {
		type := prov_held_in(graph, slot).type
		if !type_is_carrier(c, type) || type_leads_to_mutable(c, type) { append(&into, slot) }
	}
	if len(into) == 0 {
		return -1
	}
	graph.has_content_load = true
	slot := prov_temp_slot(graph)
	prov_emit(graph, Prov_Event{kind = .Load, slot = slot, into = into[:], load = .Deep, span = span, reads_only = reads_only, repeats_inner = repeats_inner, beside = prov_join(graph, slots, beside)})
	return slot
}

// design.md "Weakening and reborrows": a record handed over by value lets the callee use
// what its carriers point to, as a carrier handed over itself does (`prov_use_reached`).
@(private = "file")
prov_use_reached_in_record :: proc(
	graph: ^Flow_Graph, v: ^Expr_Call, index: int, argument: Expr, actual: []int, parameter: Type_Id,
) {
	c := graph.k.c
	// A task holds what it is given until the join (`prov_spawn_reborrows`), which
	// reports a conflict with it once.
	if type_is_carrier(c, parameter) || !type_carries_borrow(c, parameter).any || !prov_call_may_use_reach(graph, v) ||
	   v == graph.spawning || prov_receiver_is_lent(graph, v, index) {
		return
	}
	span := expr_span(argument)
	// One load of them all, as what one holds is no conflict with using another.
	carriers := make([dynamic]int, 0, len(actual), graph.alloc)
	held := actual
	// Only a record named as a place hands over what that place holds: `p^.a` leaves
	// `p` and the rest of what it points to alone.
	if _, _, named := prov_place_of(graph, argument); named {
		held = prov_join(graph, held, prov_carrier_slots(graph, argument))
	}
	for slot in held {
		// One standing for every carrier below its path may point at anything.
		holds := prov_held_in(graph, slot)
		if graph.prov_slots[slot].borrow == nil && holds.carrier && !type_is_region_provider(c, holds.type) {
			append(&carriers, slot)
		}
	}
	if reached := prov_load_reached(graph, carriers[:], span, repeats_inner = true); reached >= 0 {
		prov_write_reached(graph, reached, span, "mutable argument")
	}
}

// A receiver written `self: ^` is lent, not handed over. So is one of an operation of
// the compiler's own, which runs nothing that could use it another way, and a capturing
// procedure value, whose carriers no argument can name: `k(k(1))` is two calls in turn.
@(private = "file")
prov_receiver_is_lent :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int) -> bool {
	input := prov_input_call(graph, v)
	if index != 0 || !input.has_receiver || input.receiver == .Move {
		return false
	}
	return input.receiver != .Value || !prov_call_may_use_reach(graph, v) ||
	       type_is_capture_record(graph.k.c, input.arguments[0].type)
}

// An operation of the compiler's own runs nothing that uses what its arguments reach,
// unless it compares elements with an operator a program wrote.
@(private = "file")
prov_call_may_use_reach :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> bool {
	if callee := symbol_of(graph.k.c, v.resolution.chosen_overload); callee != nil {
		#partial switch callee.synth {
		case .None, .Dyn_Forward, .Dyn_Proc_Adapter:
		case .Container_Op:
			return .Compares_Elements in CONTAINER_OP_EFFECTS[callee.container_op]
		case:
			return false
		}
	}
	return true
}

// design.md "Weakening and reborrows": a call uses every mutable carrier reachable
// through its arguments at once, so one of them and a live reborrow of it are never
// both left to it, however the arguments reach them (`Prov_Load_Kind.At_Once`).
@(private)
prov_use_reached_at_once :: proc(graph: ^Flow_Graph, v: ^Expr_Call, actuals: [][]int, borrowed: []int) {
	c := graph.k.c
	if len(borrowed) == 0 || !prov_call_may_use_reach(graph, v) {
		return
	}
	reaches := false
	into := borrowed
	for argument, index in v.bound {
		parameter := prov_parameter_type(graph, v, index)
		is_carrier := type_is_carrier(c, parameter)
		if !is_carrier && argument != nil {
			// A record passed by value hands over the carriers its place holds.
			into = prov_join(graph, into, prov_carrier_slots(graph, argument))
		}
		reaches ||= !is_carrier && type_carries_borrow(c, parameter).mutable ||
		            type_leads_to_mutable(c, parameter) && !(call_packs(v, index) && !prov_pack_may_write(graph, v))
	}
	if !reaches {
		return
	}
	prov_use_reached_beside(graph, v, actuals)
	prov_use_reached_in_place(graph, v, actuals)
	graph.has_content_load = true
	prov_emit(graph, Prov_Event{kind = .Load, slot = prov_temp_slot(graph), into = into, load = .At_Once, span = v.span, repeats_inner = true})
}

// design.md "Weakening and reborrows": an argument given by its place, as an `inout` one
// or a receiver is, lets the callee write through each mutable carrier stored there, as
// `&mut place` does. So does a capturing procedure value, through what it borrowed, a
// `dyn` view a slot is called on, and each operand of a variadic pack.
@(private = "file")
prov_use_reached_in_place :: proc(graph: ^Flow_Graph, v: ^Expr_Call, actuals: [][]int) {
	c := graph.k.c
	for argument, index in v.bound {
		type := prov_parameter_type(graph, v, index)
		by_place := param_mode_is_pointer(prov_input_call(graph, v).arguments[index].mode) || type_is_capture_record(c, type) ||
		            index == 0 && prov_dispatches_on_view(c, v) || call_packs(v, index) && prov_pack_may_write(graph, v)
		mutable := type_holds_or_leads_to_mutable(c, type)
		if by_place && mutable {
			span := argument == nil ? v.span : expr_span(argument)
			held := call_packs(v, index) ? actuals[index] : prov_of_place(graph, actuals[index])
			prov_write_held(graph, held, place_root_symbol(argument), span, "mutable argument", beside = actuals[index])
		}
	}
}

// Of what an argument lends, the borrow of its place where it was reached through a
// carrier: that leads to all the rest, which the place holds, and says which place it is.
@(private = "file")
prov_of_place :: proc(graph: ^Flow_Graph, lent: []int) -> []int {
	#reverse for slot, index in lent {
		if slot in graph.place_loan_of {
			return lent[index:][:1]
		}
	}
	return lent
}

// Whether a callee may write through what the variadic pack of `v` holds: not where it only
// prints, and each operand's `format` is a generated one.
@(private = "file")
prov_pack_may_write :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> bool {
	c := graph.k.c
	if !dyn_views_printing(c, slice_element(c, prov_parameter_type(graph, v, v.variadic_slot))) {
		return true
	}
	for packed in v.variadic_pack {
		if from := prov_repr(graph, packed.value).erased_from; from == INVALID_TYPE || type_prints_through_method(c, from) {
			return true
		}
	}
	return false
}

// `slots` parted into those that hold a read-only carrier, which code given them only
// reads through, and the others.
@(private = "file")
prov_split_read_only :: proc(graph: ^Flow_Graph, slots: []int) -> (others, read_only: []int) {
	split := [2][dynamic]int{make([dynamic]int, 0, len(slots), graph.alloc), make([dynamic]int, graph.alloc)}
	for slot in slots {
		append(&split[int(prov_type_is_read_only_carrier(graph.k.c, prov_held_in(graph, slot).type))], slot)
	}
	return split[0][:], split[1][:]
}

// `slots` without the read-only carriers that lead to no mutable one. A load through one
// reads no carrier, and so stands for the storage it names, which code given it does not
// write.
@(private = "file")
prov_leading_to_mutable :: proc(graph: ^Flow_Graph, slots: []int) -> []int {
	others, read_only := prov_split_read_only(graph, slots)
	for slot in read_only {
		if type_leads_to_mutable(graph.k.c, prov_held_in(graph, slot).type) {
			others = prov_join(graph, others, prov_one(graph, slot))
		}
	}
	return others
}

// Code given the value of `id`, which holds `held` or is the place `held` lends, uses each
// mutable carrier there and below, and may write through it. `beside` is what else the
// code is given, read out of the place `held` lends.
@(private)
prov_write_held :: proc(graph: ^Flow_Graph, held: []int, id: Symbol_Id, span: Span, verb: string, beside: []int = nil) {
	others, _ := prov_split_read_only(graph, held)
	into := prov_leading_to_mutable(graph, held)
	if len(into) == 0 {
		return
	}
	prov_load_reached(graph, held, span, repeats_inner = true, beside = beside)
	graph.has_content_load = true
	reached := prov_temp_slot(graph)
	if sym := symbol_of(graph.k.c, id); sym != nil {
		graph.prov_slots[reached].name = identifier_text(graph.k.c, sym.name)
	}
	prov_emit(graph, Prov_Event{kind = .Load, slot = reached, into = into, load = .At_Once, span = span, repeats_inner = true})
	prov_write_reached(graph, reached, span, verb)
	// The load reads the carriers of a named place, and not those of a value.
	for slot in others {
		as := prov_held_in(graph, slot)
		mutable := as.carrier && as.mutable || prov_slot_is_reborrow(graph, slot, mutable_only = true)
		if mutable && !prov_slot_is_stored(graph.prov_slots[slot]) {
			prov_write_through(graph, prov_one(graph, slot), nil, span, verb)
		}
	}
}

// A place an argument lends was used with all it reaches where the argument was
// evaluated, before a later one took a reborrow out of it, as in `f(&c, c.v)`: the call
// uses both, so each such place is used again now.
@(private = "file")
prov_use_reached_beside :: proc(graph: ^Flow_Graph, v: ^Expr_Call, actuals: [][]int) {
	c := graph.k.c
	reborrows := false
	#reverse for _, step in v.bound {
		index := call_slot_at(v, step)
		type := prov_parameter_type(graph, v, index)
		if reborrows && prov_carrier_reaches_mutable(c, type) {
			prov_load_reached(graph, actuals[index], v.span, repeats_inner = true)
		}
		reborrows ||= type_carries_borrow(c, type).any
	}
}

// design.md "Weakening and reborrows", "Switch ownership": copying carriers out of
// storage into `destination` uses all of what they point to (`prov_use_reached`),
// and a `mutable` copy may write it. Only carriers read out of storage are copied:
// a borrow taken here already accessed its place, as in `&mut other if flag else h`.
@(private)
prov_use_copied :: proc(graph: ^Flow_Graph, slots: []int, destination: Prov_Held, span: Span, mutable: bool, into := -1) {
	copied := make([dynamic]int, 0, len(slots), graph.alloc)
	// Those a `mutable` copy may write through.
	written := make([dynamic]int, graph.alloc)
	for slot in slots {
		entry := graph.prov_slots[slot]
		if slot == into || (!prov_slot_is_stored(entry) && !entry.loaded) {
			continue
		}
		append(&copied, slot)
		if mutable && (prov_slot_is_mutable_carrier(graph, slot) || prov_slot_is_loaded_mutable(graph, slot)) {
			append(&written, slot)
		}
	}
	reached := -1
	if destination.type != INVALID_TYPE {
		reached = prov_use_reached(graph, copied[:], destination.type, span, copy = true)
	} else if destination.carrier {
		// A destination of no one type holds each carrier as its source does.
		deep := make([dynamic]int, 0, len(copied), graph.alloc)
		for slot in copied {
			source := prov_held_in(graph, slot)
			if source.type == INVALID_TYPE ? source.carrier : prov_carrier_reaches_mutable(graph.k.c, source.type) {
				append(&deep, slot)
			}
		}
		reached = prov_load_reached(graph, deep[:], span, reads_only = !destination.mutable)
	}
	if len(written) > 0 {
		prov_write_through(graph, written[:], nil, span, "mutable copy")
		if reached >= 0 {
			prov_write_through(graph, prov_one(graph, reached), nil, span, "mutable copy")
		}
	} else if destination.carrier {
		prov_read_through(graph, copied[:], nil, span)
	}
}

// design.md "Global write effects": a temporary lent to a value parameter is
// dropped once the call is done with it, and its drop hooks write what they
// would anywhere; one lent by address, as a receiver, lasts until its statement
// ends. A container operation may keep its element, so all but its receiver is
// left to the container's own effects.
@(private)
prov_argument_drop_effects :: proc(graph: ^Flow_Graph, v: ^Expr_Call) {
	c := graph.k.c
	sym := symbol_of(c, v.resolution.chosen_overload)
	stores := sym != nil && sym.synth == .Container_Op
	info := underlying_info(c, call_proc_type(c, v))
	if info == nil {
		return
	}
	for argument, index in v.bound[:stores ? min(1, len(v.bound)) : len(v.bound)] {
		if argument == nil || index >= len(info.param_modes) || expression_is_borrowed_place(argument) {
			continue
		}
		mode := info.param_modes[index]
		if stores || param_mode_is_pointer(mode) {
			prov_note_temporary(graph, argument)
		} else if mode == .Value {
			prov_drop_effects(graph, prov_type(graph, argument), expr_span(argument), region = prov_drop_region(graph, argument))
		}
	}
	// A pack holds each element it was given or copied, and drops them all.
	if slot := v.variadic_slot; !stores && v.is_variadic && call_packs(v, slot) && len(v.variadic_pack) > 0 {
		prov_drop_effects(graph, slice_element(c, info.parameters[slot]), v.span)
	}
}

// `into` now holds what `slot` does.
@(private)
prov_def_copy :: proc(graph: ^Flow_Graph, into, slot: int, span: Span) {
	prov_emit(graph, Prov_Event{kind = .Def, slot = into, loan = NO_LOAN, sources = prov_one(graph, slot), span = span})
}

// What `slots` hold now, in temporaries a later write cannot redefine.
@(private)
prov_snapshot :: proc(graph: ^Flow_Graph, slots: []int, span: Span) -> []int {
	out := make([]int, len(slots), graph.alloc)
	for slot, index in slots {
		out[index] = prov_temp_slot(graph)
		prov_def_copy(graph, out[index], slot, span)
	}
	return out
}

// standard-library.md "Splitting a mutable slice": the receiver is read before `mid` and
// lent after it, so `xs.split_at_mut(xs.len() / 2)` may still read `xs`. The
// value read is what is lent, so the halves stay tied to it even if `mid`
// reassigns `xs`; the reborrow suspends `xs` only while `xs` still views the
// same storage. A receiver read out of a place, as `halves.left` or `p^.rest`,
// is already a reborrow of the carrier stored there, which what is lent extends.
@(private)
prov_lend_split_receiver :: proc(graph: ^Flow_Graph, receiver, read: []int, span: Span) -> []int {
	// It is held until now, and only read meanwhile.
	for slot in read {
		graph.prov_slots[slot].read_only_hold = true
	}
	prov_emit(graph, Prov_Event{kind = .Live, sources = read, span = span, reads_only = true})
	out := prov_snapshot(graph, read, span)
	for slot, index in out {
		from := receiver[index]
		if prov_slot_is_mutable_carrier(graph, from) || prov_slot_is_loaded_mutable(graph, from) || prov_slot_is_reborrow(graph, from, mutable_only = true) {
			prov_add_reborrow(graph, Prov_Reborrow{source = receiver[index], derived = slot, span = span, mutable = true})
		}
	}
	return out
}

// design.md "Weakening and reborrows": a mutable carrier lent to a call is
// reborrowed for it. The arguments already evaluated are held through the call,
// so they are used again after the reborrow is taken, which catches one that
// reads through the same carrier.
@(private)
prov_lend_carrier :: proc(graph: ^Flow_Graph, carriers, held: []int, span: Span) -> []int {
	lent := prov_reborrow_traversal(graph, carriers, span, true)
	if len(held) > 0 {
		prov_emit(graph, Prov_Event{kind = .Live, sources = held, span = span})
	}
	return lent
}

// As `prov_lend_carrier`, for the place `argument` that an `inout` parameter is given,
// `below` what `carriers` name: only that place is lent, as by `&mut p^.field`.
@(private)
prov_lend_place :: proc(graph: ^Flow_Graph, carriers: []int, below: []Proj_Step, held: []int, argument: Expr) -> []int {
	lent := prov_place_loan(graph, carriers, below, true, "borrow", argument, borrows = true)
	if len(held) > 0 {
		prov_emit(graph, Prov_Event{kind = .Live, sources = held, span = expr_span(argument)})
	}
	return lent
}
