// What a call may leave behind: carriers it moves among its arguments, and what
// `@(escape=...)` lets it keep (design.md "Retaining a borrow").
package lokec

import "core:fmt"

// design.md "Values that contain borrows": what a call may do to the carriers its
// arguments lead to (`Carrier_Move`). What it may leave in two places is linked as a
// reborrow of the other, in each direction, as which place it was read from is not
// known; the links hold only while the two hold the same loan.
@(private)
prov_call_carrier_moves :: proc(graph: ^Flow_Graph, v: ^Expr_Call, container_op: Container_Op, actuals: [][]int) {
	c := graph.k.c
	consulted := make([dynamic]Symbol_Id, 0, 4, graph.alloc)
	moves := call_carrier_moves(c, v, graph.literal.symbol, len(actuals), &consulted, graph.alloc)
	prov_note_summary_dependencies(graph, consulted[:])
	if .Moves_Elements in CONTAINER_OP_EFFECTS[container_op] && len(actuals) > 0 {
		if moves == nil {
			moves = make([]Carrier_Move, len(actuals), graph.alloc)
		}
		receiver := underlying_info(c, prov_parameter_type(graph, v, 0))
		element := receiver == nil ? INVALID_TYPE : receiver.element
		if type_carries_borrow(c, element).any {
			types, any := carried_types(c, element, graph.alloc)
			moved := make([]Moved_Carrier, len(types), graph.alloc)
			for type, index in types {
				moved[index] = {type, type}
			}
			moves[0].types, moves[0].any = moved, any
		}
	}
	for move, index in moves {
		if !move.any && len(move.types) == 0 {
			continue
		}
		if len(actuals[index]) == 0 && (index != 0 || .Removes_Element not_in CONTAINER_OP_EFFECTS[container_op]) {
			continue
		}
		into := actuals[index]
		if index == 0 && .Removes_Element in CONTAINER_OP_EFFECTS[container_op] {
			// Its actual is what the removal hands back, not the storage it shifts.
			if root, path, ok := prov_place_of(graph, v.bound[0]); ok {
				into = prov_borrow(graph, root, path, true, v.span, "borrow")
			} else {
				into = prov_carrier_slots(graph, v.bound[0])
			}
		}
		if prov_argument_lends_synchronized(graph, v, index) {
			into = prov_join(graph, into, prov_shared_places(graph, v.bound[index]))
		}
		slot := prov_temp_slot(graph)
		prov_emit(graph, Prov_Event{kind = .Rearrange, slot = slot, into = into, span = v.span, rearranged = move})
		graph.has_linked_store ||= move.copied
	}
}

// Every slot of lasting storage, or slot standing for caller storage, that holds a
// carrier a call may have copied there, of those `rearranged` found it reaching, is
// linked to the others through the slot of the call's `Rearrange`, as there may be many:
// one that may have been read from as what the others reborrow, and one of a type stored
// as a reborrow. Between two of one type, which was read is not known. A carrier in a
// record passed by value (`names_own_carrier`) is only read from, unless the record
// shares the place holding it with the call.
// Each link holds from that event on (`Prov_Reborrow.from_store`).
@(private)
prov_link_copied_carriers :: proc(graph: ^Flow_Graph, event: Prov_Event, rearranged: []int) {
	c := graph.k.c
	hub := event.slot
	// Whether the call may have read a carrier of `type`, and stored one.
	may_move :: proc(c: ^Compiler, type: Type_Id, move: Carrier_Move) -> (read, stored: bool) {
		if type == INVALID_TYPE || move.any {
			return true, true
		}
		for moved in move.types {
			read ||= carrier_may_land_in(c, moved.from, type)
			stored ||= carrier_may_land_in(c, moved.into, type)
		}
		return
	}
	// A body that leaves only read-only carriers there weakened what it copied, so what
	// came of it suspends no read of the carrier it came from.
	copies_mutable := event.rearranged.any
	for moved in event.rearranged.types {
		copies_mutable ||= carrier_is_mutable(c, moved.into)
	}
	for part, at in ([2][]int{rearranged, event.into}) {
		own := at == 1
		for candidate in part {
			entry := graph.prov_slots[candidate]
			if own ? !names_own_carrier(graph, candidate) : entry.kind == .Temporary || slot_is_read_only_binding(graph, candidate) {
				continue
			}
			type := slot_carrier_type(graph, candidate)
			if type != INVALID_TYPE && (!type_is_carrier(c, type) || type_is_region_provider(c, type)) {
				continue
			}
			read, stored := may_move(c, type, event.rearranged)
			if read {
				// Only a mutable one suspends a read of it.
				mutable := copies_mutable && (type == INVALID_TYPE || carrier_is_mutable(c, type))
				prov_add_reborrow(graph, Prov_Reborrow{source = candidate, derived = hub, span = event.span, mutable = mutable})
			}
			if stored && (!own || slot_is_shared_by_value(graph, candidate)) {
				prov_add_reborrow(graph, Prov_Reborrow{source = hub, derived = candidate, span = event.span, mutable = true})
			}
		}
	}
}

// The caller's half of `@(escape=...)`. `static` must outlive the process;
// `stored` is modelled as an assignment into each writable argument, so the loan
// travels and ordinary scope rules handle the rest.
@(private)
prov_call_retention :: proc(graph: ^Flow_Graph, v: ^Expr_Call, actuals: [][]int) {
	proc_type := call_proc_type(graph.k.c, v)
	info := underlying_info(graph.k.c, proc_type)
	if info == nil {
		return
	}
	prov_call_written_regions(graph, prov_input_value(graph, v))
	prov_call_borrows_left(graph, v, actuals)
	// What a container operation keeps lands in its place (`prov_container_content`).
	if call_container_op(graph.k.c, v) != .None {
		return
	}
	destinations: []int
	into_mutable := false // whether a place the call may store in holds a mutable carrier
	for held, index in actuals {
		level := proc_param_escape(graph.k.c, proc_type, index)
		if level >= .Stored && param_mode_at(info, index) == .Move {
			prov_call_moved_owner(graph, v, index, level)
		}
		if len(held) == 0 || level < .Stored {
			continue
		}
		if destinations == nil {
			destinations = prov_writable_arguments(graph, v, proc_type)
			for target in destinations {
				into_mutable ||= prov_leads_to_mutable(graph, v, target)
			}
		}
		// The callee may keep what the argument reaches as well as the argument, or
		// of a pack what lies below what it lends: of a mutable carrier, a copy where what the
		// call may run says so (design.md "Weakening and reborrows").
		reaches_mutable := prov_leads_to_mutable(graph, v, index) && prov_call_hands_on(graph, v, index, len(actuals))
		copied := Prov_Held{carrier = reaches_mutable, mutable = into_mutable}
		slots := prov_argument_kept(graph, v, proc_type, index, held, copied)
		if len(slots) == 0 {
			continue
		}
		if level == .Static {
			prov_emit(graph, Prov_Event {
				kind    = .Retain,
				span    = v.span,
				sources = slots,
				root    = NO_ROOT,
				retain  = .Process,
				verb    = prov_parameter_label(graph, v, index),
			})
		}
		type := prov_parameter_type(graph, v, index)
		mutable := type_carries_borrow(graph.k.c, type).mutable || reaches_mutable && into_mutable
		stored, is_stored := prov_inout_stored(graph, v, index)
		if is_stored {
			stored = prov_argument_kept(graph, v, proc_type, index, stored, copied)
		}
		for target in destinations {
			left, names_place := slots, true
			if is_stored && !prov_may_point_at_place(graph.k.c, prov_parameter_type(graph, v, target), type) {
				left, names_place = stored, false
			}
			if target != index {
				prov_retain_into_argument(graph, v, target, actuals[target], left, retained = true, retained_mutable = mutable)
			} else if names_place {
				prov_retain_into_self(graph, v, index, left, mutable)
			}
		}
	}
	prov_retain_into_globals(graph, v, proc_type, actuals)
}

// What a call may keep of its `static` arguments in the globals it may write: until this
// body writes one again, a later use of it is a use of what the call left there. No summary
// says which mutable carriers it leaves in one, so each an argument reaches counts. All is
// read before any of it is left, and after the arguments are left in one another, since
// either is a use that would end what a global already held.
@(private = "file")
prov_retain_into_globals :: proc(graph: ^Flow_Graph, v: ^Expr_Call, proc_type: Type_Id, actuals: [][]int) {
	c := graph.k.c
	target, known := call_effect(c, v)
	if !known || !c.global_writes_ready {
		return
	}
	Left :: struct {
		slot:    int,
		sources: []int,
		mutable: bool,
	}
	kept := make([dynamic]Left, graph.alloc)
	for held, index in actuals {
		if len(held) == 0 || proc_param_escape(c, proc_type, index) != .Static {
			continue
		}
		type := prov_parameter_type(graph, v, index)
		reaches_mutable := prov_leads_to_mutable(graph, v, index)
		for global in effect_call_writes(c, graph.literal.symbol, target) {
			if v == graph.spawning && global_is_thread_local(c, global) {
				continue // the worker's own
			}
			slots := prov_content_slots(graph, global)
			if slot, is_carrier := prov_slot_for_symbol(graph, global); is_carrier {
				slots = prov_one(graph, slot)
			}
			for slot in slots {
				pointee := prov_pointee_type(c, slot_carrier_type(graph, slot))
				if !type_may_lead_to(c, type, pointee) {
					continue
				}
				copied := Prov_Held{carrier = reaches_mutable, mutable = prov_held_in(graph, slot).mutable}
				sources := make([dynamic]int, graph.alloc)
				for source in prov_argument_kept(graph, v, proc_type, index, held, copied) {
					if prov_slot_leads_to(graph, source, pointee) { append(&sources, source) }
				}
				append(&kept, Left{slot, sources[:], type_holds_or_leads_to_mutable(c, type)})
			}
		}
	}
	for left in kept {
		prov_retain_into_slots(graph, prov_one(graph, left.slot), left.sources, v.span, true, left.mutable)
	}
}

// `Carrier_Move.handed_on` of argument `index` of `count`.
@(private = "file")
prov_call_hands_on :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index, count: int) -> bool {
	consulted := make([dynamic]Symbol_Id, 0, 4, graph.alloc)
	moves := call_carrier_moves(graph.k.c, v, graph.literal.symbol, count, &consulted, graph.alloc)
	prov_note_summary_dependencies(graph, consulted[:])
	return moves != nil && moves[index].handed_on
}

// Whether argument `index` leads to a value holding a mutable carrier, any number of loads
// down.
@(private = "file")
prov_leads_to_mutable :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int) -> bool {
	for type in prov_types_reached(graph, v, index) {
		if type_carries_borrow(graph.k.c, type).mutable {
			return true
		}
	}
	return false
}

// Whether a carrier in a value of type `destination` could point at a variable of the
// carrier type `variable`, as an `^[]int` can at a `[]int` and another `[]int` cannot: one
// that points only at values holding no borrow points at no variable that holds one.
@(private = "file")
prov_may_point_at_place :: proc(c: ^Compiler, destination, variable: Type_Id) -> bool {
	if !type_is_carrier(c, variable) {
		return true
	}
	for path in carrier_shape(c, destination) {
		if path.truncated {
			return true
		}
		#partial switch info := underlying_info(c, path.type); info.kind {
		case .String_View, .CString_View:
		case .Slice, .Pointer:
			if type_carries_borrow(c, info.element).any {
				return true
			}
		case:
			return true
		}
	}
	return false
}

// design.md "Borrows crossing between tasks": what the task's call may write
// into an argument stays behind after the worker's thread ends, wherever the
// argument came from, a local or the parent's own caller.
@(private)
report_thread_local_writes :: proc(c: ^Compiler, call: ^Expr_Call, body: Symbol_Id) {
	consulted := make([dynamic]Symbol_Id, 0, 4, context.temp_allocator)
	reported := make([]bool, len(call.bound), context.temp_allocator)
	for left in call_borrows_left(c, call, body, false, &consulted) {
		if !global_is_thread_local(c, left.global) || left.at >= len(call.bound) || reported[left.at] {
			continue
		}
		span, written := prov_argument_span(call, left.at)
		sym := symbol_of(c, left.global)
		if sym == nil || !written {
			continue
		}
		reported[left.at] = true
		errorf(
			c, span, "L0730",
			"this task's call may leave a borrow of `%s` in this argument, but it is the worker's own `thread_local` storage, so it cannot cross to the parent",
			identifier_text(c, sym.name),
		)
		add_notef(c, sym.span, "each thread has its own `thread_local` storage, which ends with that thread")
	}
}

// Where bound argument `index` is written: its expression, or for a variadic
// pack its first operand. False for an empty pack, which nothing is left in.
@(private = "file")
prov_argument_span :: proc(call: ^Expr_Call, index: int) -> (Span, bool) {
	if !call_packs(call, index) {
		argument := call.bound[index]
		return argument == nil ? Span{} : expr_span(argument), argument != nil
	}
	if len(call.variadic_pack) == 0 {
		return {}, false
	}
	return expr_span(call.variadic_pack[0].value), true
}

// design.md "Global write effects", "Borrows crossing between tasks": a callee that may
// leave a borrow of a global in an argument leaves it in the caller's storage, so what
// writes the global later is seen to conflict, and a task's call that does is seen to hand it to the parent. While a body is
// summarized, a callback it received leaves its stand-in instead.
@(private)
prov_call_borrows_left :: proc(graph: ^Flow_Graph, v: ^Expr_Call, actuals: [][]int) {
	c := graph.k.c
	consulted := make([dynamic]Symbol_Id, 0, 4, graph.alloc)
	lefts := call_borrows_left(c, v, graph.literal.symbol, graph.mode == .Prov_Summary, &consulted)
	prov_note_summary_dependencies(graph, consulted[:])
	spawned := v == graph.spawning
	for left in lefts {
		if left.at >= len(actuals) || (v.bound[left.at] == nil && !call_packs(v, left.at)) {
			continue
		}
		if left.callback != INVALID_SYMBOL {
			stand_in := prov_forwarded_root(graph, left.callback, left.argument, v.span)
			sources := prov_borrow(graph, stand_in, nil, false, v.span, "callback's write")
			prov_retain_into_argument(graph, v, left.at, actuals[left.at], sources)
		}
		if left.global != INVALID_SYMBOL {
			// Made first, as what the global held before is not written back.
			if left.contents { _ = prov_global_slots(graph, left.global) }
			first := len(graph.loans)
			sources := prov_lent_borrow(graph, left.lent, left.mutable, v.span, spawned ? "written-back borrow" : "borrow")
			// The spawn reports it from the summary, so the crossing check passes over it.
			for &loan in graph.loans[first:] { loan.written_back = spawned }
			prov_retain_into_argument(graph, v, left.at, actuals[left.at], sources, left.contents, left.contents && left.mutable)
		}
	}
}

// The carriers among `carriers`, a value of `type`, that a write may go
// through: each mutable one, and in what any carrier points at, each mutable
// one again. A read-only carrier is no destination unless it names an atomic
// (`path_names_destination`), but a mutable one read through it is. Below a
// truncated path, or a pointee whose type was already walked, the walk goes on in
// the analysis (`prov_load_writable`): a recursive type reaches any depth, and
// types that name each other have a path for every order of them. A read-only
// truncated path counts when a carrier in it leads to a destination.
@(private)
prov_mutable_reach :: proc(graph: ^Flow_Graph, carriers: []int, type: Type_Id, span: Span, walking: ^map[Type_Id]bool = nil) -> []int {
	c := graph.k.c
	walked := walking
	if walked == nil {
		walked = new(map[Type_Id]bool, graph.alloc)
		walked^ = make(map[Type_Id]bool, graph.alloc)
	}
	out: []int
	for path in carrier_shape(c, type) {
		if path.truncated && !path.mutable {
			visited := make(map[Type_Id]bool, graph.alloc)
			if !truncated_reaches_destination(c, path, &visited) {
				continue
			}
		}
		selected := prov_select_content(graph, carriers, type, path.steps)
		if len(selected) == 0 {
			continue
		}
		if path_names_destination(c, path) {
			out = prov_join(graph, out, selected)
		}
		info := underlying_info(c, path.type)
		if !path.truncated && (info == nil || !prov_type_reaches_destination(c, info.element)) {
			continue
		}
		if path.truncated || walked[info.element] {
			below := prov_load_writable(graph, selected, span)
			// design.md "Minimum provenance precision": what is below a cut is
			// merged, so a borrow written there may land in any of it. A
			// recursive type merges nothing the walk would have kept apart.
			if path.truncated {
				for slot in below { graph.prov_slots[slot].precision |= path.precision }
			}
			out = prov_join(graph, out, below)
			continue
		}
		// design.md "Variadic parameters": a pack also carries its operands'
		// loans, so what it holds may be an element as well as the storage it
		// views. That storage is searched by its own carriers' types, since an
		// element's loan names no element.
		if info.kind == .Slice {
			walked[info.element] = true
			out = prov_join(graph, out, prov_mutable_reach(graph, selected, info.element, span, walked))
			out = prov_join(graph, out, prov_load_writable(graph, selected, span))
			continue
		}
		pointee := prov_temp_content(graph, info.element)
		for slot in pointee {
			prov_emit(graph, Prov_Event{kind = .Load, slot = slot, into = selected, path = graph.prov_slots[slot].path, span = span})
		}
		graph.has_content_load ||= len(pointee) > 0
		walked[info.element] = true
		out = prov_join(graph, out, prov_mutable_reach(graph, pointee, info.element, span, walked))
	}
	return out
}

// The stand-in for what the callback in `callback`, this body's parameter,
// leaves in its argument `argument`.
@(private)
prov_forwarded_root :: proc(graph: ^Flow_Graph, callback: Symbol_Id, argument: int, span: Span) -> Root_Id {
	sym := symbol_of(graph.k.c, callback)
	root := prov_new_root(graph, .Static, span, identifier_text(graph.k.c, sym.name))
	graph.roots[int(root)].forwarded = true
	graph.roots[int(root)].param_index = int(sym.index)
	graph.roots[int(root)].argument = argument
	return root
}

// Where a `stored` argument may land: an `inout` parameter or receiver, or a
// mutable carrier, each only when it can hold a borrow.
@(private = "file")
prov_writable_arguments :: proc(graph: ^Flow_Graph, v: ^Expr_Call, proc_type: Type_Id) -> []int {
	c := graph.k.c
	out := make([dynamic]int, 0, len(v.bound), graph.alloc)
	sym := symbol_of(c, v.resolution.chosen_overload)
	start := 0
	if sym != nil && sym.has_receiver {
		start = 1
		if len(v.bound) > 0 && v.bound[0] != nil {
			type := prov_type(graph, v.bound[0])
			if sym.receiver == .Inout && type_carries_borrow(c, type).any || prov_receiver_is_synchronized(graph, v) ||
			   prov_type_reaches_destination(c, type) || prov_argument_lends_synchronized(graph, v, 0) {
				append(&out, 0)
			}
		}
	}
	info := underlying_info(c, proc_type)
	if info == nil {
		return out[:]
	}
	for index in start ..< min(len(v.bound), len(info.parameters)) {
		type := info.parameters[index]
		if prov_argument_is_inout(graph, v, index) && type_carries_borrow(c, type).any || prov_type_reaches_destination(c, type) ||
		   prov_argument_lends_synchronized(graph, v, index) {
			append(&out, index)
		}
	}
	return out[:]
}

// design.md "Retaining a borrow": whether the call borrows as its receiver a
// record an atomic operation or a lock's guard may store a borrow in, as
// `cell.store(value)` does.
@(private = "file")
prov_receiver_is_synchronized :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> bool {
	input := prov_input_call(graph, v)
	return input.has_receiver && input.receiver == .Borrow && len(v.bound) > 0 && v.bound[0] != nil &&
	       synchronized_field_within(graph.k.c, prov_type(graph, v.bound[0]), borrowing = true) != nil
}

// design.md "Retaining a borrow": whether an argument is passed by value and owns
// storage, shared with the callee for the call, that an atomic operation or a lock's
// guard may store a borrow in.
@(private = "file")
prov_argument_lends_synchronized :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int) -> bool {
	if call_packs(v, index) || v.bound[index] == nil {
		return false
	}
	input := prov_input_call(graph, v)
	by_value := input.arguments[index].mode == .Value && !(index == 0 && input.has_receiver && input.receiver != .Value)
	return by_value && value_lends_synchronized(graph.k.c, prov_type(graph, v.bound[index]))
}

// Where the call may store what it moves in the place `argument`, which it is passed by
// value: the slots there that it shares (`slot_is_shared_by_value`), or the carriers
// the place is reached through. A value computed for the call is seen by nothing after.
@(private = "file")
prov_shared_places :: proc(graph: ^Flow_Graph, argument: Expr) -> []int {
	root, path, named := prov_place_of(graph, argument)
	if !named {
		holders, _, _ := prov_read_through_carrier(graph, argument, reads_only = true, reads = false, again = true)
		return holders
	}
	out := make([dynamic]int, graph.alloc)
	for slot in prov_content_at(graph, root, path) {
		if slot_is_shared_by_value(graph, slot) { append(&out, slot) }
	}
	return out[:]
}

// One argument receiving what another may leave in it, joined since the callee
// may leave it alone. An `inout` argument is the place, as is a borrowed receiver an
// atomic operation stores in, or a by-value argument whose storage it does, when a
// root names it; a `^mut`/`[]mut` one goes through its `carrier` loans.
@(private = "file")
prov_retain_into_argument :: proc(
	graph: ^Flow_Graph,
	v: ^Expr_Call,
	index: int,
	carrier: []int,
	sources: []int,
	retained := false,
	retained_mutable := false,
) {
	argument := v.bound[index]
	// A variadic pack is a slice over its operands, which no place names.
	packed := call_packs(v, index)
	if argument == nil && !packed {
		return
	}
	place := !packed && prov_argument_is_place(graph, v, index)
	synchronized := !packed && !place && index == 0 && prov_receiver_is_synchronized(graph, v)
	if synchronized {
		_, _, place = prov_place_of(graph, argument)
	}
	if synchronized && !place {
		prov_retain_into_receiver(graph, v, carrier, sources, retained, retained_mutable)
		return
	}
	if !place && !packed && prov_argument_lends_synchronized(graph, v, index) {
		_, _, place = prov_place_of(graph, argument)
		if holders, _, through := prov_read_through_carrier(graph, argument, reads_only = true, reads = false, again = true); through {
			prov_retain_through(graph, holders, INVALID_TYPE, sources, v.span, retained, retained_mutable, names_place = true)
		}
	}
	if !place {
		prov_retain_through(graph, carrier, prov_parameter_type(graph, v, index), sources, v.span, retained, retained_mutable)
		return
	}
	root, path, rooted := prov_place_of(graph, argument)
	if !rooted {
		// `inout p^.b^`: the carrier the call lends names what holds the place
		// (`prov_lend_carrier`), read through every carrier outside it. As for a
		// rooted place below, what the place holds leads on only where its own
		// carriers do, not what is beside it there, as `other` is beside `first`
		// in `inout p.first`.
		prov_retain_through(graph, carrier, INVALID_TYPE, sources, v.span, retained, retained_mutable, names_place = true)
		type := prov_type(graph, argument)
		if hops := prov_place_hops(graph, argument); len(hops) > 0 && prov_type_reaches_destination(graph.k.c, type) {
			held := prov_load_content(graph, carrier, hops[0].path, type, v.span, reads_only = true)
			prov_retain_through(graph, held, type, sources, v.span, retained, retained_mutable)
		}
		return
	}
	// `inout p` with `p: ^mut T`: through `p` as well as into it.
	if prov_type_reaches_destination(graph.k.c, prov_type(graph, argument)) {
		prov_retain_through(graph, prov_carrier_slots(graph, argument), prov_type(graph, argument), sources, v.span, retained, retained_mutable)
	}
	prov_retain_root(graph, root, sources, v.span, path)
	slots := prov_content_at(graph, root, path)
	if len(slots) == 0 {
		ident, is_ident := argument.(^Expr_Ident)
		if !is_ident {
			return
		}
		slot, is_carrier := prov_slot_for_symbol(graph, ident.symbol)
		if !is_carrier {
			return
		}
		slots = prov_one(graph, slot)
	}
	prov_retain_into_slots(graph, slots, sources, v.span, retained, retained_mutable)
}

// Joins what a call may leave in `slots`, a named place's, to what they hold. What it
// leaves of a `stored` argument is linked to where it may land from what the call lent
// it from (`prov_link_retained`), since the carrier it lends the argument through ends
// with the call.
@(private = "file")
prov_retain_into_slots :: proc(graph: ^Flow_Graph, slots, sources: []int, span: Span, retained, retained_mutable: bool) {
	for slot in slots {
		prov_define_one_content(graph, slot, prov_join(graph, prov_one(graph, slot), sources), span, reborrows = !retained)
	}
	if retained {
		prov_link_retained_places(graph, sources, slots, retained_mutable, span)
	}
}

// A synchronized receiver no root names, as `target.store(...)` through
// `target: ^sync.Atomic(...)`, is what the borrow of it names. What the
// receiver holds (`receiver_content`), which the call lends beside that borrow,
// leads on only where its own carriers do: a store replaces the pointer an
// atomic holds rather than writing through it, but a `^mut` field beside the
// atomic is written through.
@(private = "file")
prov_retain_into_receiver :: proc(graph: ^Flow_Graph, v: ^Expr_Call, carrier, sources: []int, retained, retained_mutable: bool) {
	held := graph.receiver_content[v]
	is_held := make(map[int]struct{}, graph.alloc)
	for slot in held { is_held[slot] = {} }
	place := make([dynamic]int, 0, len(carrier), graph.alloc)
	for slot in carrier {
		if slot not_in is_held {
			append(&place, slot)
		}
	}
	prov_retain_through(graph, place[:], INVALID_TYPE, sources, v.span, retained, retained_mutable, names_place = true)
	prov_retain_through(graph, held, prov_type(graph, v.bound[0]), sources, v.span, retained, retained_mutable)
}

// What a call leaves of a `stored` argument in slots the walk can name, for the solve
// to link (`prov_link_retained`).
@(private = "file")
prov_link_retained_places :: proc(graph: ^Flow_Graph, sources, places: []int, mutable: bool, span: Span) {
	if len(places) == 0 {
		return
	}
	graph.has_linked_store = true
	prov_emit(graph, Prov_Event{kind = .Publish, span = span, sources = sources, store = Prov_Store_Retained{mutable = mutable, places = places}})
}

// Through an argument's carriers, of `type`, and what they reach in turn.
// design.md "Retaining a borrow", "Borrows crossing between tasks": what a
// callee keeps or writes back lands in the storage the mutable carriers name,
// and below that only where another mutable carrier leads
// (`prov_mutable_reach`), so neither what `slot: ^int` points at in
// `publish(&mut slot)` nor a read-only field beside a mutable one is a
// destination. Carriers that `names_place`, lent for an `inout` place or an
// atomic receiver, are the destination themselves. What a callee writes back through a
// view lands in the subject the view hides, or where that leads.
@(private = "file")
prov_retain_through :: proc(
	graph: ^Flow_Graph, held: []int, type: Type_Id, sources: []int, span: Span, retained, retained_mutable: bool, names_place := false,
) {
	carriers := names_place ? held : prov_mutable_reach(graph, held, type, span)
	if !names_place && !retained {
		for path in carrier_shape(graph.k.c, type) {
			if info := underlying_info(graph.k.c, path.type); info != nil && info.kind == .Dyn {
				subjects := prov_select_content(graph, held, type, path.steps)
				carriers = prov_join(graph, carriers, subjects)
				carriers = prov_join(graph, carriers, prov_load_writable(graph, subjects, span))
			}
		}
	}
	if len(carriers) == 0 {
		return
	}
	prov_emit(graph, Prov_Event{kind = .Retain, span = span, sources = sources, root = NO_ROOT, into = carriers})
	lands: Prov_Store_Target
	if retained {
		lands = Prov_Store_Retained{mutable = retained_mutable}
		graph.has_linked_store = true
	}
	through_element := false
	for slot in carriers {
		through_element ||= retained && prov_may_point_at_element(graph, prov_one(graph, slot))
	}
	prov_emit(graph, Prov_Event{kind = .Publish, span = span, sources = sources, into = carriers, store = lands, through_element = through_element})
}

// design.md "Retaining a borrow", "Weakening and reborrows": each carrier among
// the store's `sources` is linked as a reborrow to the slots a destination may
// stand for. A parameter's own binding is no destination: no call can write it.
// The carrier a call lends its argument through (`prov_lend_carrier`) ends with the
// call, so what it was lent from is linked instead.
@(private)
prov_link_retained :: proc(graph: ^Flow_Graph, event: Prov_Event, retained: Prov_Store_Retained, landed: []int) {
	c := graph.k.c
	linked := make(map[int]struct{}, graph.alloc)
	pending := make([dynamic]int, 0, len(event.sources), graph.alloc)
	append(&pending, ..event.sources)
	for len(pending) > 0 {
		source := pop(&pending)
		if source in linked {
			continue
		}
		linked[source] = {}
		entry := graph.prov_slots[source]
		if entry.borrow != nil {
			continue
		}
		if entry.kind == .Temporary && !entry.loaded {
			deriving := prov_reborrows_deriving(graph, source)
			for reborrow in prov_next_reborrow(graph, &deriving) {
				append(&pending, reborrow.source)
			}
			continue
		}
		mutable_caller := entry.kind == .Caller && entry.content_type != INVALID_TYPE && carrier_is_mutable(c, entry.content_type)
		mutable_source := prov_slot_is_mutable_carrier(graph, source) || prov_slot_is_loaded_mutable(graph, source) || mutable_caller
		// As for a copy (`prov_reborrow`), a named read-only reborrow, or a
		// read-only carrier loaded out through a pointer, is not itself
		// suspended by what the call leaves of it: that only extends it.
		passes_on := !mutable_source && (prov_slot_is_stored(entry) || prov_slot_is_loaded_read_only(graph, source))
		settles_later := !mutable_source && !prov_slot_is_reborrow(graph, source)
		link := proc(graph: ^Flow_Graph, source, into: int, mutable, passes_on, pending: bool, span: Span) {
			c := graph.k.c
			if into == source {
				return
			}
			candidate := graph.prov_slots[into]
			held := prov_held_in(graph, into)
			if candidate.symbol != INVALID_SYMBOL {
				if symbol_of(c, candidate.symbol) == nil || slot_is_read_only_binding(graph, into) || !held.carrier {
					return
				}
			} else if candidate.kind == .Temporary {
				return
			}
			if type_is_region_provider(c, held.type) {
				return
			}
			prov_add_reborrow(graph, Prov_Reborrow {
				source = source, derived = into, span = span, mutable = mutable && (held.mutable || candidate.caller_mutable),
				passes_on = passes_on, pending = pending,
			})
		}
		for into in landed {
			link(graph, source, into, retained.mutable, passes_on, settles_later, event.span)
		}
		for into in retained.places {
			link(graph, source, into, retained.mutable, passes_on, settles_later, event.span)
		}
	}
}

// A `stored` argument that is also a destination may be left borrowing its own
// storage, as `h.view = h.items[:]` leaves it. Each content slot of the place
// gets a new borrow of it, weakened to that slot's capability; the argument's
// own loan keeps its. Any other carrier, one lent for a place no root names or
// one the place itself holds among them, publishes its loans as they are.
@(private = "file")
prov_retain_into_self :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int, carrier: []int, mutable: bool) {
	place, what := v.bound[index], "borrow"
	named := prov_argument_is_place(graph, v, index)
	if unary, is_unary := place.(^Expr_Unary); !named && is_unary && unary.op == .Amp {
		place, what, named = unary.operand, "pointer", true
	}
	root, path, ok := prov_place_of(graph, place)
	if !named || !ok {
		// `&mut p^.h` leaves what `p` names borrowed, as `p` itself would: the
		// reborrow the call was lent ends with it.
		sources := carrier
		if through, _, reached := prov_read_through_carrier(graph, place, reads = false, again = true); named && reached {
			sources = through
		}
		prov_retain_into_argument(graph, v, index, carrier, sources, retained = true, retained_mutable = mutable)
		return
	}
	prov_retain_root(graph, root, prov_borrow(graph, root, path, true, v.span, "pointer"), v.span, path)
	// design.md "Escape levels": the callee may store any of the argument's
	// content into any compatible part of it, so each part keeps its own
	// sources, gains every other part's, and borrows the argument's own root. That
	// borrow stands for the argument's own loan, which another argument may keep whole.
	parts := make([dynamic]int, 0, len(carrier), graph.alloc)
	for part in carrier {
		if prov_slot_fresh_loan(graph, part) == NO_LOAN {
			append(&parts, part)
		}
	}
	slots := prov_content_at(graph, root, path)
	for slot in slots {
		own := prov_borrow(graph, root, path, true, expr_span(v.bound[index]), what)
		kept := prov_join(graph, prov_one(graph, slot), parts[:])
		prov_define_one_content(graph, slot, prov_join(graph, kept, own), v.span)
	}
	prov_link_retained_places(graph, carrier, slots, mutable, v.span)
	// Where the place's own carriers lead may be left borrowing what they hold, and the
	// place itself where a carrier reached there can name it.
	if type := prov_type(graph, place); prov_type_reaches_destination(graph.k.c, type) {
		held := prov_carrier_slots(graph, place)
		prov_retain_through(graph, held, type, prov_carriers_may_name(graph.k.c, type) ? carrier : held, v.span, true, mutable)
	}
}

// Whether a carrier that a value of `type` leads to can point at that value, or at
// something the value holds inline. A view's own binding is never lent: a call through
// it is handed the subject.
@(private = "file")
prov_carriers_may_name :: proc(c: ^Compiler, type: Type_Id) -> bool {
	walk :: proc(c: ^Compiler, from, whole: Type_Id, visited: ^map[Type_Id]bool) -> bool {
		if visited[from] {
			return false
		}
		visited[from] = true
		for path in carrier_shape(c, from) {
			info := underlying_info(c, path.type)
			if path.truncated || info == nil || info.element == whole || walk(c, info.element, whole, visited) {
				return true
			}
		}
		return false
	}
	if !type_is_carrier(c, type) {
		return true
	}
	visited := make(map[Type_Id]bool, context.temp_allocator)
	return underlying_kind(c, type) != .Dyn && walk(c, type, type, &visited)
}

// Whether this argument names the destination itself rather than pointing at it.
@(private)
prov_argument_is_place :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int) -> bool {
	input := prov_input_call(graph, v)
	return index < len(input.arguments) && input.arguments[index].place
}

@(private = "file")
prov_parameter_label :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int) -> string {
	if sym := symbol_of(graph.k.c, v.resolution.chosen_overload); sym != nil && index < len(sym.param_symbols) {
		if bound := symbol_of(graph.k.c, sym.param_symbols[index]); bound != nil {
			return fmt.aprintf(
				"`%s`, which `%s` may keep",
				identifier_text(graph.k.c, bound.name),
				identifier_text(graph.k.c, sym.name),
				allocator = graph.alloc,
			)
		}
	}
	return "a parameter this call may keep"
}

// The content path a removal reads; a map removal reads only the value.
@(private)
prov_element_path :: proc(
	graph: ^Flow_Graph,
	v: ^Expr_Call,
	path: []Proj_Step,
	op: Container_Op,
) -> []Proj_Step {
	if op != .Map_Remove {
		return prov_extend(graph, path, proj_wild())
	}
	entry := prov_extend(graph, path, prov_map_call_step(graph, v))
	return prov_extend(graph, entry, proj_field(PROJ_MAP_VALUE))
}

// The entry step for a map operation that takes its key as an argument.
@(private)
prov_map_call_step :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> Proj_Step {
	if len(v.bound) < 2 || v.bound[0] == nil {
		return proj_wild()
	}
	return prov_map_entry_step(graph, prov_type(graph, v.bound[0]), v.bound[1])
}

// design.md "Allocator regions and region provenance": a call leaves in each
// argument it may write the owners its body leaves there, with the regions of
// the arguments they came from. With no body to summarize, every allocator or
// moved-owner argument may land in every such argument.
@(private)
prov_call_written_regions :: proc(graph: ^Flow_Graph, id: Value_Id) {
	form := prov_value(graph, id).form.(Prov_Form_Call)
	v, bound := form.call, prov_bound_values(form)
	prov_effect_scope(graph, prov_effect_active(graph) && prov_input_call(graph, v).writes_facts, Prov_Effect_Call{id, .Write})
	c := graph.k.c
	proc_type := call_proc_type(c, v)
	info := underlying_info(c, proc_type)
	if info == nil || call_plain_clone(c, v) != nil {
		return
	}
	callee := call_contract_declaration(c, v)
	direct := prov_has_direct_body(c, callee)
	prov_note_summary_dependency(graph, callee)
	written, found := written_region_summary(c, callee)
	if !found && direct {
		return // no parameter it writes can hold an owner
	}
	// What backs an owner left there, as opposed to an allocator handle.
	owners, _ := written_region_summary(c, callee, owners = true)
	targets: [dynamic]Symbol_Id
	if !direct && c.global_writes_ready {
		targets, _ = call_summary_targets(c, v, graph.literal.symbol, forward = false)
		prov_note_summary_dependencies(graph, targets[:])
	}
	// With no body to follow at all, an allocator is any handle an argument leads to.
	unfollowed := !direct && c.global_writes_ready && len(targets) == 0
	everything := Region_Set{}
	if !found {
		for argument, index in bound {
			if argument == 0 || index >= len(info.parameters) {
				continue
			}
			moved := param_mode_at(info, index) == .Move
			if moved || (unfollowed ? prov_holds_allocator : type_is_allocator)(c, info.parameters[index]) {
				region_merge(&everything, prov_region_of(graph, argument))
			} else if unfollowed {
				region_merge(&everything, prov_argument_handles(graph, argument))
			}
		}
		if unfollowed {
			for operand in form.pack { region_merge(&everything, prov_region_of(graph, operand)) }
		}
	}
	// What a view hides is written whatever its contract says.
	through_view := !direct && c.global_writes_ready && len(info.parameters) > 0 && underlying_kind(c, info.parameters[0]) == .Dyn
	// Where the summary keeps paths, what it leaves lands at them, so a field
	// the callee never wrote keeps its own regions.
	rows, has_rows := written_content_summary(c, callee)
	taken := make(Prov_Argument_Regions, graph.alloc)
	for destination, index in bound {
		packed := call_packs(v, index)
		if (destination == 0 && !packed) || index >= len(info.parameters) {
			continue
		}
		region, owned := everything, everything
		contents: []Prov_Region_Content
		if index == 0 && through_view {
			region, owned = prov_targets_left(graph, form, targets[:], index)
		} else if found {
			if index >= len(written) {
				continue
			}
			clear(&taken) // an earlier destination's regions may be stored since
			region = prov_substitute_region(graph, form, written[index], &taken)
			owned = Region_Set{}
			if index < len(owners) {
				owned = prov_substitute_region(graph, form, owners[index], &taken)
			}
			if has_rows && !packed && index < len(rows) {
				contents = make([]Prov_Region_Content, len(rows[index]), graph.alloc)
				for entry, position in rows[index] {
					contents[position] = entry
					contents[position].region = prov_substitute_region(graph, form, entry.region, &taken)
				}
			}
		} else if packed || !prov_argument_is_place(graph, v, index) {
			type := info.parameters[index]
			if !carrier_is_mutable(c, type) && !prov_type_reaches_mutable(c, type) && !value_lends_synchronized(c, type, owners = true) {
				continue
			}
		}
		if !found && !(index == 0 && through_view) {
			left, left_owned := prov_targets_left(graph, form, targets[:], index)
			region_merge(&region, left)
			region_merge(&owned, left_owned)
		}
		if packed {
			for element in form.pack { prov_leave_region(graph, element, region, owned) }
		} else if prov_argument_is_place(graph, v, index) || value_lends_synchronized(c, info.parameters[index], owners = true) {
			prov_leave_in_place(graph, destination, region, owned, contents)
		} else if prov_parameter_is_record_by_value(c, param_mode_at(info, index), info.parameters[index]) {
			prov_store_region_through(graph, destination, region, owned, CALL_LEFT_OWNER, contents = contents, by_carrier = contents != nil)
		} else {
			prov_leave_region(graph, destination, region, owned, contents)
		}
	}
}

// What the bodies a call through a value or a `dyn` slot may run, `targets`, leave in
// the argument at `index`. A plain procedure a callable view holds has no parameter for
// the view, so it leaves nothing there, and its others are one position on.
@(private = "file")
prov_targets_left :: proc(graph: ^Flow_Graph, form: Prov_Form_Call, targets: []Symbol_Id, index: int) -> (region, owned: Region_Set) {
	c := graph.k.c
	for target in targets {
		sym := symbol_of(c, target)
		// A container's insertion called through a value or a slot has no body to
		// summarize: it leaves in the container what it stores.
		if .Stores_Content in CONTAINER_OP_EFFECTS[sym.container_op] {
			if index == 0 && call_container_op(c, form.call) == .None {
				for parameter in 1 ..< len(sym.params) {
					region_add_param(&region, parameter)
					region_add_param(&owned, parameter)
				}
			}
			continue
		}
		summary, found := c.written_summaries[target]
		hidden := len(form.call.bound) - len(sym.param_symbols)
		if !found || hidden < 0 || hidden > 1 || index < hidden {
			continue
		}
		left, left_owned := summary.regions[index - hidden], summary.owners[index - hidden]
		if hidden == 1 {
			left, left_owned = receiver_region(left), receiver_region(left_owned)
		}
		region_merge(&region, left)
		region_merge(&owned, left_owned)
	}
	return prov_substitute_region(graph, form, region), prov_substitute_region(graph, form, owned)
}

// The caller's half: a moved owner the call may keep takes its region into each
// argument it may be written to, or into static storage.
@(private)
prov_call_moved_owner :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int, level: Escape_Level) {
	value := v.bound[index]
	info := underlying_info(graph.k.c, call_proc_type(graph.k.c, v))
	if value == nil || info == nil {
		return
	}
	if level == .Static {
		prov_event(graph, Prov_Event_Static_Escape{prov_input_value(graph, value), expr_span(value), prov_owner_name(graph, value)})
	}
	for destination, target in v.bound {
		if target == index || destination == nil || target >= len(info.parameters) {
			continue
		}
		place := destination
		if !prov_argument_is_place(graph, v, target) {
			if !carrier_is_mutable(graph.k.c, info.parameters[target]) {
				continue
			}
			if unary, is_unary := destination.(^Expr_Unary); is_unary && unary.op == .Amp {
				place = unary.operand
			}
		}
		prov_store_region(graph, prov_input_value(graph, place), prov_input_value(graph, value))
	}
}
