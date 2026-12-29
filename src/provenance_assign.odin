// Declarations and assignments: what a local or a place is given, and the
// stores through carriers an assignment publishes.
package lokec

import "core:fmt"
import "core:slice"

// design.md "Evaluation order": every value of a declaration or an assignment is
// evaluated before the first write, so what each lends, and takes from a carrier, lasts
// until then: through the values after it here, and until its own write
// (`prov_use_written`). `stored` is the type each value is stored as: a copy of a
// carrier uses all it points to where it is read, so of a mutable carrier and a live
// reborrow of it only one is among the values.
@(private)
prov_use_earlier_values :: proc(graph: ^Flow_Graph, values: []Expr, value_loans: [][]int, stored: []Type_Id) {
	if len(values) < 2 {
		return
	}
	c := graph.k.c
	used := make([dynamic]int, graph.alloc)
	for loans, index in value_loans[:len(values)] {
		if carries := type_carries_borrow(c, stored[index]); index > 0 && carries.any {
			prov_use_copied(graph, prov_stored_slots(graph, loans), prov_held_as(c, stored[index]), expr_span(values[index]), carries.mutable)
		}
		if index + 1 == len(values) {
			break
		}
		for slot in loans {
			if !prov_slot_is_stored(graph.prov_slots[slot]) {
				append(&used, slot)
			}
		}
	}
	if len(used) > 0 {
		prov_emit(graph, Prov_Event{kind = .Live, sources = used[:], span = expr_span(values[len(values) - 1])})
	}
}

@(private = "file")
prov_stored_slots :: proc(graph: ^Flow_Graph, slots: []int) -> []int {
	out := make([dynamic]int, 0, len(slots), graph.alloc)
	for slot in slots {
		if prov_slot_is_stored(graph.prov_slots[slot]) {
			append(&out, slot)
		}
	}
	return out[:]
}

// `value`, which `sources` describe, is written into a place of `type` at `span`, whose
// old value is gone. What it borrows is only held on to: neither that write nor an earlier
// one may end it. One of `several` values uses the carrier it is read from too, which an
// earlier write may have taken a reborrow of.
@(private)
prov_use_written :: proc(graph: ^Flow_Graph, sources: []int, value: Expr, several: bool, type: Type_Id, span: Span) {
	if several {
		if stored := prov_stored_slots(graph, sources); len(stored) > 0 {
			reads_only := !type_carries_borrow(graph.k.c, type).mutable
			prov_emit(graph, Prov_Event{kind = .Live, sources = stored, span = expr_span(value), reads_only = reads_only})
		}
	}
	prov_keep_held(graph, sources, span)
}

// What `held` borrows is still there at `span`: a value has gone from one place to another
// by then, or an index that may write has run since `held` was read. An end of it on the
// way, as of the place the value left or of the one it replaces, conflicts. This uses no
// variable a carrier was read from, which may hold another by now (`Slot_Use.Kept`).
@(private)
prov_keep_held :: proc(graph: ^Flow_Graph, held: []int, span: Span) {
	if len(held) > 0 {
		prov_emit(graph, Prov_Event{kind = .Live, holds = held, span = span})
	}
}

@(private)
prov_declare :: proc(graph: ^Flow_Graph, d: ^Decl, value_loans: [][]int) {
	for id, symbol_index in d.symbols {
		sym := symbol_of(graph.k.c, id)
		if sym == nil || sym.kind != .Var {
			// `_ := value` drops it where it is, as `_ = value` does.
			if sym == nil && !d.destructure.active && symbol_index < len(d.values) {
				prov_discarded_drop_effects(graph, d.values[symbol_index], symbol_index < len(value_loans) ? value_loans[symbol_index] : nil)
			}
			continue
		}
		root := prov_root_for_symbol(graph, id)
		if root != NO_ROOT && graph.roots[int(root)].kind == .Local {
			register_cleanup(graph, {kind = .Prov_Root, root = root, span = sym.span})
		}
		initializer: Expr
		if d.destructure.active {
			initializer = d.values[0]
		} else if symbol_index < len(d.values) {
			initializer = d.values[symbol_index]
		}
		source: []Proj_Step
		if d.destructure.active {
			source = prov_extend(graph, nil, proj_field(prov_destructure_index(graph.k.c, &d.destructure, symbol_index)))
		}
		clones := d.destructure.active ? d.destructure.clones : d.value_clones
		prov_declare_region(graph, id, sym, prov_input_value(graph, initializer), source, symbol_index < len(clones) && clones[symbol_index])
		prov_note_written_alias(graph, id, initializer, source = source)
		slot, is_carrier := prov_slot_for_symbol(graph, id)
		content := prov_content_slots(graph, id)
		if !is_carrier && len(content) == 0 {
			continue
		}
		sources: []int
		if value_loans != nil {
			if d.destructure.active {
				// design.md "Destructuring": each binding takes its own field's root,
				// not the record's joined set.
				sources = prov_project_content(graph, value_loans[0], d.destructure.record, source, sym.type, sym.span)
			} else if symbol_index < len(value_loans) {
				sources = value_loans[symbol_index]
			}
			prov_use_written(graph, sources, initializer, len(d.values) > 1, sym.type, sym.span)
		}
		if !is_carrier {
			prov_define_content(graph, content, sources, sym.span)
			continue
		}
		prov_reborrow(graph, sources, sym.type, slot, expr_span(initializer) if initializer != nil else sym.span, copies = true)
		if !d.destructure.active && initializer != nil {
			prov_note_reslice(graph, slot, initializer)
		}
		prov_emit(graph, Prov_Event {
			kind    = .Def,
			slot    = slot,
			loan    = NO_LOAN,
			sources = sources,
			span    = sym.span,
		})
	}
	if d.destructure.active {
		#reverse for name, index in d.names {
			prov_destructure_discard_effects(graph, &d.destructure, d.values[0], index, name.span)
		}
	}
}

// An allocator binding takes its initializer's region; a managed owner takes
// its constructing call's. A destructured one takes that of its field, `source`.
@(private)
prov_declare_region :: proc(
	graph: ^Flow_Graph,
	id: Symbol_Id,
	sym: ^Symbol,
	value: Value_Id,
	source: []Proj_Step,
	copies: bool,
) {
	prov_effect_scope(
		graph, prov_effect_active(graph) && prov_effect_symbol_relevant(graph, id),
		Prov_Effect_Declare{id, value, prov_effect_copy(graph, source), copies},
	)
	initializer := prov_value(graph, value).origin
	initializer_region := Region_Set{}
	if initializer != nil && type_is_carrier(graph.k.c, sym.type) && !type_is_region_provider(graph.k.c, sym.type) {
		initializer_region = prov_storage_region(graph, value)
	} else if initializer != nil {
		initializer_region = prov_result_region_at(graph, value, source)
	}
	// A provider moved in keeps its region, and so its token.
	if initializer != nil && sym.duration == .None && len(source) == 0 {
		prov_declare_moved_providers(graph, id, value)
	}
	if type_is_region_provider(graph.k.c, sym.type) && sym.duration == .None {
		prov_declare_provider(graph, id, initializer != nil, initializer_region)
		return
	}
	if type_is_carrier(graph.k.c, sym.type) {
		if initializer != nil {
			prov_merge_region_of(graph, id, initializer_region)
		}
		return
	}
	// A record holding an allocator handle keeps its region as an owner does
	// (design.md "Allocator regions and region provenance"), but owns nothing a
	// reset would strand.
	if !prov_type_has_region(graph.k.c, sym.type) {
		return
	}
	set := Region_Set{}
	// An explicit `via` allocator decides the region (design.md).
	if written := symbol_via_allocator(graph.k.c, id); written != nil {
		// An incoming owner keeps its allocator. Only an eager binding of an
		// empty container needs a policy fact of its own; copies and nonempty
		// literals already query the allocator they actually use.
		empty := initializer == nil
		if literal, ok := prov_value(graph, value).form.(Prov_Form_Composite); ok { empty = len(literal.elements) == 0 }
		if empty && type_is_container(graph.k.c, sym.type) { region_merge(&set, prov_region_of(graph, prov_input_value(graph, written))) }
	}
	if initializer != nil {
		// A record's handles and owners keep their own field regions rather
		// than making every field depend on the whole initializer.
		prov_define_value_regions(graph, prov_root_for_symbol(graph, id), nil, value, source, copies, id)
	}
	// An owner copied from a place may be cloned.
	if initializer != nil && clone_may_allocate(graph.k.c, sym.type) && expression_is_borrowed_place(initializer) {
		cloned := prov_destination_allocator(graph, id)
		region_merge(&cloned, initializer_region)
		prov_note_allocator_use(graph, cloned, sym.span, owned = true)
	}
	if !region_is_empty(set) {
		prov_define_region_content(graph, prov_root_for_symbol(graph, id), nil, set, own = true)
	}
	if sym.duration != .None {
		owned := prov_copied_owner_region(graph, value, source, copies, prov_destination_allocator(graph, id))
		region_merge(&owned, set)
		prov_check_lasting_storage(graph, sym, owned)
	}
}

// design.md "Allocator regions and region provenance": a local `mem.Arena` is
// a region of its own, with what it was initialized from as a parent.
@(private = "file")
prov_declare_provider :: proc(graph: ^Flow_Graph, id: Symbol_Id, initialized: bool, initializer_region: Region_Set) {
	prov_merge_region_of(graph, id, prov_provider_region(graph, id))
	if initialized && !region_is_empty(initializer_region) {
		prov_merge_parent(graph, id, initializer_region)
	}
}

// A `static` or `thread_local` local outlives a region the body received or made.
@(private = "file")
prov_check_lasting_storage :: proc(graph: ^Flow_Graph, sym: ^Symbol, owned: Region_Set) {
	if region_is_parameter_backed(owned) || region_has_local(owned) {
		prov_emit(graph, Prov_Event {
			kind   = .Region_Escape,
			span   = sym.span,
			verb   = fmt.aprintf("`%s`", identifier_text(graph.k.c, sym.name), allocator = graph.alloc),
			name   = storage_phrase(sym.duration),
			region = owned,
		})
	}
}

// A padding field fills no binding, so a binding's field is found by its own
// slot.
@(private = "file")
prov_destructure_index :: proc(c: ^Compiler, plan: ^Destructure, index: int) -> int {
	if field := symbol_of(c, plan.fields[index]); field != nil { return int(field.index) }
	return index
}

// A destination of a multiple assignment stored through a carrier or into what
// an `inout` result names, read before any target is written (`prov_assign`):
// what `prov_destination_of` returned, with each carrier another target
// redefines held as it was.
@(private = "file")
Prov_Destination :: struct {
	through: []int,
	below:   []Proj_Step,
	reached: bool,
	// `through` is the place an `inout` result names, whose call is walked.
	walked:  bool,
	read:    bool,
}

// The carriers a store to `target` goes through or, where it reaches none, the
// place an `inout` result names, as `get().value` does; that call is walked.
@(private = "file")
prov_destination_of :: proc(graph: ^Flow_Graph, target: Expr, reads_only := false) -> (destination: Prov_Destination) {
	destination.through, destination.below, destination.reached = prov_read_through_carrier(graph, target, reads_only, store = true)
	if !destination.reached {
		destination.through, destination.below, destination.walked = prov_inout_result_store(graph, target)
	}
	return
}

@(private)
prov_assign :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign, value_loans: [][]int) {
	value_loans := value_loans
	// `prov_assign_destinations` prepares several destinations.
	prepared := graph.prepared
	defer graph.prepared = prepared
	written := prov_assign_redefines(graph, s)
	permutes := prov_assign_permutes(graph, s)
	if len(written) > 0 && value_loans != nil {
		// A reordering has every value in use at once, whatever order they are written in:
		// after `q = p`, `p, q = q, p` reads `p` while its reborrow is still to be stored.
		for loans, index in value_loans {
			if permutes && index + 1 < len(value_loans) && slice.contains(written, len(loans) == 1 ? loans[0] : -1) {
				prov_emit(graph, Prov_Event{kind = .Live, sources = loans, span = expr_span(s.rhs[index]), repeats_inner = true})
			}
		}
		captured := make([][]int, len(value_loans), graph.alloc)
		for loans, index in value_loans {
			captured[index] = prov_capture_slots(graph, loans, written, s.op_span)
		}
		value_loans = captured
	}
	destinations := prov_assign_destinations(graph, s, written)
	clones := s.destructure.active ? s.destructure.clones : s.rhs_clones
	for target, index in s.lhs {
		unwritten := prov_hold_unwritten(graph, s, index, destinations)
		// design.md "Operator declarations": an `operator([]=)` destination's
		// write is a call like any other, made in its turn.
		if setter := assign_setter(s, index); setter != nil {
			prov_call(graph, prov_synthetic_call(graph, setter.symbol, setter.bound, TYPE_VOID, expr_span(target), indexes = true))
			prov_release_hold(graph, unwritten, expr_span(target))
			continue
		}
		copies := index < len(clones) && clones[index]
		source: []Proj_Step
		if s.destructure.active { source = {proj_field(prov_destructure_index(graph.k.c, &s.destructure, index))} }
		sources: []int
		value: Expr
		if s.destructure.active {
			value = s.rhs[0]
			if len(value_loans) > 0 {
				sources = prov_project_content(
					graph, value_loans[0], s.destructure.record, source, prov_type(graph, target), expr_span(target),
				)
			}
		} else if index < len(s.rhs) {
			value = s.rhs[index]
			if index < len(value_loans) {
				sources = value_loans[index]
			}
		}
		if value != nil && s.op == .Assign {
			prov_region_escape(graph, target, prov_input_value(graph, value), source, copies)
			// An owner copied from a place may be cloned.
			if prov_tracks_allocator_use(graph) && clone_may_allocate(graph.k.c, prov_type(graph, target)) &&
			   expression_is_borrowed_place(value) {
				prov_event(graph, Prov_Event_Allocator_Use{prov_input_value(graph, value), expr_span(value), true})
			}
		}
		// design.md "Weakening and reborrows": a reordering leaves each carrier in one
		// place, so what it reads is moved out rather than copied.
		first_reborrow := len(graph.reborrows)
		defer if permutes {
			prov_move_out(graph, sources, first_reborrow)
		}
		target_type := prov_type(graph, target)
		drops := false
		if s.op == .Assign {
			// The old value ends first; a provider moved in then joins the local.
			// A destination already moved out holds nothing to drop, and neither
			// does the `_` of a destructuring, whose field is dropped after the
			// last write (below).
			discards_field := s.destructure.active && is_discard(target)
			drops = !discards_field && (index >= len(s.destination_live) || s.destination_live[index] != .Dead)
			if drops {
				prov_drop_effects(graph, target_type, expr_span(target), region = prov_drop_region(graph, target))
			}
			// `_ = value` drops the value in its turn.
			if is_discard(target) && !s.destructure.active {
				prov_discarded_drop_effects(graph, value, sources)
			}
			prov_release_hold(graph, unwritten, expr_span(target))
			provider_assign_end(graph, target)
			if root := provider_place_root(graph, target); root != INVALID_SYMBOL && value != nil {
				_, path, _ := prov_place_of(graph, target)
				prov_merge_moved_providers(graph, root, prov_input_value(graph, value), path)
			}
		}
		destination := index < len(destinations) ? destinations[index] : Prov_Destination{}
		if ident, is_ident := target.(^Expr_Ident); is_ident && s.op == .Assign {
			prov_assign_local(graph, s, ident, value, sources, source, copies, target_type)
		} else {
			prov_assign_place(graph, s, target, value, sources, source, copies, target_type, destination, permutes, drops)
		}
	}
	if s.destructure.active {
		#reverse for target, index in s.lhs {
			prov_destructure_discard_effects(graph, &s.destructure, s.rhs[0], index, expr_span(target))
		}
	}
}

// Makes a move of what `slots` were read out of, and of what was copied from them since
// the reborrow `first`: no copy stays behind to be suspended (`Prov_Reborrow.moved`).
@(private)
prov_move_out :: proc(graph: ^Flow_Graph, slots: []int, first: int) {
	for slot in slots {
		if graph.prov_slots[slot].kind == .Temporary {
			read := prov_reborrows_deriving(graph, slot)
			for reborrow in prov_next_reborrow(graph, &read) {
				reborrow.moved = true
			}
			graph.prov_slots[slot].moved_out = true
		}
		taken := prov_reborrows_from(graph, slot)
		for reborrow, at in prov_next_reborrow(graph, &taken) {
			reborrow.moved ||= at >= first
		}
	}
}

// What the value `place` holds borrows, read out for good: no copy of it stays in the
// place (`prov_move_out`). A `destination` prepared through carriers is read through
// those, as reading them again would suspend them.
@(private)
prov_moved_content :: proc(graph: ^Flow_Graph, place: Expr, span: Span, destination: Prov_Destination = {}) -> []int {
	type := prov_type(graph, place)
	first := len(graph.reborrows)
	read: []int
	if destination.reached {
		only := prov_read_is_reads_only(graph.k.c, type)
		read = prov_load_content(graph, destination.through, destination.below, type, expr_span(place), only, place = place)
	} else {
		read = walk_flow_expr(graph, place)
	}
	out := prov_project_content(graph, read, type, nil, type, span)
	prov_move_out(graph, read, first)
	prov_move_out(graph, out, first)
	return out
}

// design.md "Exchange": `old := place; place = value; return old`, for loans as
// for regions. The place is evaluated once and before `value`, as a destination
// of a multiple assignment is before those after it (`prov_assign_destinations`):
// one in storage its owner may drop is held while `value` is evaluated, which
// may read the place and may not free it. The old value is read out and the
// place written after that, so a borrow of the place `value` uses for the last
// time is no conflict.
//
// design.md "Uninitialized capacity": `unsafe.write` is the same store into a
// place that holds no value, so with `takes_old` false nothing is read out of
// it: what it held before an `unsafe.take` is not in use again. `verb` is what
// a conflicting borrow of the place is told was done to it. Without
// `keeps_loans` the place takes the value's regions and none of its borrows.
@(private)
prov_replace :: proc(graph: ^Flow_Graph, place, value: Expr, span: Span, verb: string, takes_old: bool, keeps_loans := true) -> (old: []int) {
	outer := graph.prepared
	defer graph.prepared = outer
	root, path, named := prov_place_of(graph, place)
	destination := Prov_Destination{read = true}
	if _, _, is_result := prov_inout_result_store(graph, place, walk = false); is_result {
		// design.md "`inout` results": the call is made here and borrows its
		// `inout` arguments until the place it names is written, so `value`
		// touches neither, and what the place holds is read at once.
		if takes_old {
			old = prov_moved_content(graph, place, span)
		} else {
			walk_flow_expr(graph, place)
		}
		destination.through, destination.below, destination.walked = prov_inout_result_store(graph, place, walk = false)
	} else {
		if !named {
			destination.through, destination.below, destination.reached = prov_read_through_carrier(graph, place, reads_only = true, store = true)
		}
		prov_walk_subscripts(graph, place, through = destination.through)
	}
	prepared := [1]^Expr_Base{expr_base(place)}
	graph.prepared = prepared[:]
	later := []Expr{value}
	hold := prov_hold_place(graph, place, later, destination.through)
	sources := walk_flow_expr(graph, value)
	if !keeps_loans {
		sources = nil
	}
	prov_end_hold(graph, hold, later)
	if destination.reached {
		// `value` may read through the carriers, which it may not change, and the write
		// then takes them as its own.
		prov_release_hold(graph, destination.through, span)
		destination.through, _, _ = prov_read_through_carrier(graph, place, store = true, again = true)
	}
	if takes_old && !destination.walked {
		old = prov_moved_content(graph, place, span, destination)
	}
	if named {
		prov_access(graph, root, path, .Invalidate, span, verb)
		prov_keep_held(graph, sources, span)
		prov_store_value(graph, place, value, root, path, sources, span)
		return old
	}
	// Stored as an assignment stores it there; a place in a temporary keeps
	// only its region.
	if !prov_assign_through_carrier(graph, {place}, place, value, sources, destination, false, false, false) {
		if !takes_old {
			walk_flow_expr(graph, place)
		}
		prov_store_region(graph, prov_input_value(graph, place), prov_input_value(graph, value))
	}
	return old
}

// `prov_assign` of `value` to the local `ident`.
@(private = "file")
prov_assign_local :: proc(
	graph: ^Flow_Graph, s: ^Stmt_Assign, ident: ^Expr_Ident, value: Expr, sources: []int, source: []Proj_Step, copies: bool, target_type: Type_Id,
) {
	target := Expr(ident)
	if value != nil && type_is_region_provider(graph.k.c, target_type) {
		// A provider's own region stays its token; the new value's parent joins
		// the parents it depends on.
		prov_merge_value_region(graph, ident.symbol, prov_input_value(graph, value), source, storage = !s.destructure.active && type_is_carrier(graph.k.c, target_type), provider = true)
	} else if value != nil && prov_type_has_region(graph.k.c, target_type) {
		if !type_is_carrier(graph.k.c, target_type) {
			prov_define_value_regions(graph, prov_root_for_symbol(graph, ident.symbol), nil, prov_input_value(graph, value), source, copies, ident.symbol)
		} else {
			prov_merge_value_region(graph, ident.symbol, prov_input_value(graph, value), source, storage = !s.destructure.active, provider = false)
		}
	}
	prov_note_written_alias(graph, ident.symbol, value, source = source)
	prov_retain_escape(graph, target, sources, expr_span(target))
	prov_drop_use(graph, ident.symbol, expr_span(target))
	prov_invalidate(graph, target, expr_span(target), "assigned")
	prov_use_written(graph, sources, value, len(s.lhs) > 1, is_discard(target) && value != nil ? prov_type(graph, value) : target_type, expr_span(target))
	if slot, is_carrier := prov_slot_for_symbol(graph, ident.symbol); is_carrier {
		if !s.destructure.active && value != nil {
			prov_note_reslice(graph, slot, value)
		}
		prov_define_one_content(graph, slot, sources, expr_span(target))
	} else if content := prov_content_slots(graph, ident.symbol); len(content) > 0 {
		prov_define_content(graph, content, sources, expr_span(target))
	}
}

// `prov_assign` to a place, rooted or reached through carriers, or with an
// operator such as `+=`. `drops` when the place holds a value the write ends.
@(private = "file")
prov_assign_place :: proc(
	graph: ^Flow_Graph, s: ^Stmt_Assign, target, value: Expr, sources: []int, source: []Proj_Step, copies: bool, target_type: Type_Id,
	destination: Prov_Destination, permutes, drops: bool,
) {
	replaces_read := value != nil && len(s.lhs) == 1 && prov_reads_below(graph.k.c, value, target)
	root, path, place_ok := prov_place_of(graph, target)
	if place_ok {
		prov_retain_root(graph, root, sources, expr_span(target))
	}
	if place_ok && s.op == .Assign {
		prov_note_written_alias(graph, graph.roots[int(root)].symbol, value, path, target_type, source)
	}
	if !place_ok && s.op == .Assign {
		if prov_assign_through_carrier(graph, s.lhs, target, value, sources, destination, permutes, replaces_read, drops, source, copies) {
			return
		}
	}
	if place_ok {
		// As for a whole local: a record holding only handles keeps their
		// regions too (design.md "Allocator regions and region provenance").
		if value != nil && s.op == .Assign && prov_store_keeps_region(graph.k.c, target_type) {
			prov_define_value_regions(graph, root, path, prov_input_value(graph, value), source, copies, place_root_symbol(target))
		}
		prov_walk_subscripts(graph, target, s.op == .Assign)
		if drops {
			prov_overwritten_drop_use(graph, target_type, root, nil, path, expr_span(target))
		}
		prov_access(graph, root, prov_assigned_path(target, path), .Write, expr_span(target))
		if s.op == .Assign {
			prov_use_written(graph, sources, value, len(s.lhs) > 1, target_type, expr_span(target))
		}
		if content := prov_content_at(graph, root, path); len(content) > 0 && s.op == .Assign && !prov_stores_back(graph.k.c, s.lhs, target, value) {
			prov_define_content(graph, content, sources, expr_span(target), path, target_type, replaces_read = replaces_read)
		}
		return
	}
	if s.op != .Assign && prov_write_prepared_result(graph, expr_span(target)) {
		return
	}
	walk_flow_expr(graph, target)
	if s.op != .Assign {
		prov_write_through_place(graph, target, expr_span(target))
	}
}

// The slots a multiple assignment's targets redefine: a carrier local's own, or
// the content slots of a record local. design.md "Evaluation order": every value
// is evaluated before any write, so a value read from a variable this statement
// also writes, as in `a, b = b, a`, keeps what the variable held then.
@(private = "file")
prov_assign_redefines :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign) -> []int {
	if len(s.lhs) == 1 {
		return nil
	}
	written := make([dynamic]int, 0, len(s.lhs), graph.alloc)
	for target, index in s.lhs {
		if assign_setter(s, index) != nil {
			continue
		}
		if ident, is_ident := target.(^Expr_Ident); is_ident {
			if slot, is_carrier := prov_slot_for_symbol(graph, ident.symbol); is_carrier {
				append(&written, slot)
			} else {
				append(&written, ..prov_content_slots(graph, ident.symbol))
			}
		} else if root, path, place_ok := prov_place_of(graph, target); place_ok {
			append(&written, ..prov_content_at(graph, root, path))
		}
	}
	return written[:]
}

// Whether no destination of `s` writes a carrier that `target` is reached through. Each
// write may then read those carriers again, as `self.cells` in
// `self.cells[i], self.cells[j] = self.cells[j], self.cells[i]`, where one reborrow for
// each destination, held until its write, would suspend the others.
@(private = "file")
prov_carriers_settled :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign, target: Expr) -> bool {
	if index, is_index := target.(^Expr_Index); is_index && index.map_inserts {
		return false
	}
	c := graph.k.c
	hops := prov_place_hops(graph, target)
	for other in s.lhs {
		written := prov_type(graph, other)
		if is_discard(other) || !type_carries_borrow(c, written).any {
			continue
		}
		if type_is_managed(c, written) {
			return false // its elements may hold one
		}
		for hop in hops {
			if type_holds_inline(c, written, prov_value(graph, hop.carrier).type) {
				return false
			}
		}
	}
	return true
}

// The destinations are evaluated all before the first write, so a store through a
// carrier another target of this statement redefines, as `p^.head` in
// `p, p^.head = &mut y, p^.tail`, goes where the carrier pointed then (design.md
// "Values that contain borrows"). A setter destination's `preparations` run in
// its turn, with one destination too.
//
// With several destinations each one's subscripts are walked here, in its turn
// (`Flow_Graph.prepared`), and one in storage its owner may drop is held while
// those after it are prepared (`prov_hold_place`): an index of theirs that
// grows `xs`, as in `xs[0], ys[grow(inout xs)] = 4, 5;`, would free the storage
// `xs[0]` was prepared in.
@(private = "file")
prov_assign_destinations :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign, written: []int) -> []Prov_Destination {
	if s.op != .Assign {
		return nil
	}
	if len(s.lhs) < 2 {
		for _, index in s.lhs {
			walk_flow_preparations(graph, s, index)
		}
		return nil
	}
	count := len(s.lhs)
	destinations := make([]Prov_Destination, count, graph.alloc)
	graph.prepared = make([]^Expr_Base, count, graph.alloc)
	holds, later := make([][]int, count, graph.alloc), make([][]Expr, count, graph.alloc)
	for target, index in s.lhs {
		walk_flow_preparations(graph, s, index)
		if _, is_ident := target.(^Expr_Ident); is_ident || assign_setter(s, index) != nil {
			continue
		}
		destination: Prov_Destination
		if _, _, place_ok := prov_place_of(graph, target); place_ok {
			prov_walk_subscripts(graph, target, true)
		} else {
			// An `inout` result's call is made then too, so the place it names
			// stays borrowed until this destination is written.
			settled := prov_carriers_settled(graph, s, target)
			destination = prov_destination_of(graph, target, reads_only = settled)
			if destination.reached && !settled {
				held := prov_capture_slots(graph, destination.through, written, expr_span(target))
				// A diagnostic about the store names the carrier it went through.
				for slot, at in held {
					if slot != destination.through[at] && graph.prov_slots[slot].name == "" {
						graph.prov_slots[slot].name = graph.prov_slots[destination.through[at]].name
					}
				}
				destination.through = held
			}
			destination.read = !destination.reached || !settled
			destinations[index] = destination
			// A destination in a temporary is walked whole when it is written.
			if !destination.reached && !destination.walked {
				continue
			}
			prov_walk_subscripts(graph, target, true, destination.through)
		}
		graph.prepared[index] = expr_base(target)
		if in_owned_storage(graph.k.c, target) {
			later[index] = prov_prepared_after(graph, s, index)
			holds[index] = prov_hold_place(graph, target, later[index], destination.through)
		}
	}
	for hold, index in holds {
		prov_end_hold(graph, hold, later[index])
	}
	for destination in destinations {
		if destination.reached && !destination.read {
			prov_release_hold(graph, destination.through, s.op_span)
		}
	}
	// design.md "Evaluation order": a place is prepared before the first
	// write, so one in storage its owner may drop conflicts with a carrier
	// an earlier destination writes through, as `p` in
	// `p^, d[1] = other, 9;` with `p` pointing at `d` (`in_owned_storage`).
	for target, index in s.lhs {
		if graph.prepared[index] != nil && in_owned_storage(graph.k.c, target) {
			if root, path, place_ok := prov_place_of(graph, target); place_ok {
				prov_access(graph, root, prov_assigned_path(target, path), .Write, expr_span(target))
			}
		}
	}
	return destinations
}

// design.md "Evaluation order": every destination is prepared before the first
// write, so the code write `index` of `s` runs, a setter's call or a `drop`
// hook of what it replaces or discards, runs while the destinations after it
// are prepared and unwritten. Each of those in storage its owner may drop is
// held meanwhile (`prov_hold_found`), so that code may not write what owns it.
// A write that runs nothing holds nothing: `xs[i], xs[j] = xs[j], xs[i];`
// writes two places of one array.
@(private = "file")
prov_hold_unwritten :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign, index: int, destinations: []Prov_Destination) -> (hold: []int) {
	if len(destinations) == 0 || s.op != .Assign {
		return nil
	}
	c := graph.k.c
	target := s.lhs[index]
	runs := assign_setter(s, index) != nil
	if !runs && is_discard(target) {
		runs = !s.destructure.active && index < len(s.rhs) && type_drop_runs_hook(c, prov_type(graph, s.rhs[index]))
	} else if !runs {
		runs = (index >= len(s.destination_live) || s.destination_live[index] != .Dead) && type_drop_runs_hook(c, prov_type(graph, target))
	}
	if !runs {
		return nil
	}
	for at in index + 1 ..< len(s.lhs) {
		if graph.prepared[at] != nil {
			hold = prov_join(graph, hold, prov_hold_found(graph, s.lhs[at], destinations[at].through, .Destination))
		}
	}
	return hold
}

// What is evaluated after destination `index` of `s` is prepared and before
// the first write: the indices of each destination after it, and such a
// destination whole where it is a setter's, whose preparations evaluate them.
@(private = "file")
prov_prepared_after :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign, index: int) -> []Expr {
	out := make([dynamic]Expr, graph.alloc)
	for at in index + 1 ..< len(s.lhs) {
		if assign_setter(s, at) != nil {
			append(&out, s.lhs[at])
		} else {
			prov_segment_indices(s.lhs[at], nil, &out)
		}
	}
	return out[:]
}

// The place that assigning `target`, at `path`, writes. design.md "Maps": `m[key] = elem` may
// insert, which moves every entry, so it writes the map and not that entry alone.
@(private = "file")
prov_assigned_path :: proc(target: Expr, path: []Proj_Step) -> []Proj_Step {
	index, is_index := target.(^Expr_Index)
	if !is_index || !index.map_inserts {
		return path
	}
	return path[:len(path) - 2] // the entry and its value (`prov_index_path_in`)
}

// A store through a carrier, or into what an `inout` result names, as
// `get().value` does; false when `target` is neither. design.md "Weakening and
// reborrows": the store reads each carrier it goes through, so one read out of
// another, as `p^^.a` in `p^^.a^.value = 3`, uses what a copy of it, as
// `node := p^^.a`, suspends. `targets` are all that the statement writes. `drops` when
// the place holds a value the store ends. `copies` when it stores a copy of what
// `value` holds at `source`.
@(private = "file")
prov_assign_through_carrier :: proc(
	graph: ^Flow_Graph, targets: []Expr, target, value: Expr, sources: []int, evaluated: Prov_Destination, permutes, replaces_read, drops: bool,
	source: []Proj_Step = nil, copies := false,
) -> bool {
	destination := evaluated.read ? evaluated : prov_destination_of(graph, target)
	through, below, reached, walked := destination.through, destination.below, destination.reached, destination.walked
	if reached && len(through) == 0 {
		prov_walk_subscripts(graph, target, true)
		return true
	}
	if len(through) == 0 && !walked {
		return false
	}
	target_type := prov_type(graph, target)
	if drops {
		prov_overwritten_drop_use(graph, target_type, NO_ROOT, through, below, expr_span(target))
	}
	prov_retain_into(graph, through, sources, expr_span(target), target_type)
	if !walked {
		prov_write_through(graph, through, prov_assigned_path(target, below), expr_span(target), "write", target)
	}
	stored := prov_input_value(graph, target)
	graph.input.written_through[stored] = through
	if copies {
		prov_store_copied_region(graph, stored, prov_input_value(graph, value), nil, source, place_root_symbol(target))
	} else {
		prov_store_region(graph, stored, prov_input_value(graph, value))
	}
	prov_walk_subscripts(graph, target, true, through)
	prov_use_written(graph, sources, value, len(targets) > 1, target_type, expr_span(target))
	if len(through) > 0 && !prov_stores_back(graph.k.c, targets, target, value) {
		prov_publish_store(graph, targets, target, sources, through, below, permutes, replaces_read)
	}
	if walked {
		prov_emit(graph, Prov_Event{kind = .Live, sources = through, span = expr_span(target)})
		prov_reach(graph, through, expr_span(target))
	} else if evaluated.read && len(through) > 0 {
		// Read when the destination was prepared, the carriers are used by
		// this write too (`prov_assign_destinations`).
		prov_emit(graph, Prov_Event{kind = .Live, sources = through, span = expr_span(target)})
	}
	return true
}

// design.md "Weakening and reborrows": what a store through the carriers `through`
// leaves where they point.
@(private = "file")
prov_publish_store :: proc(graph: ^Flow_Graph, targets: []Expr, target: Expr, sources, through: []int, below: []Proj_Step, permutes, replaces_read: bool) {
	target_type := prov_type(graph, target)
	links := len(sources) > 0
	lands: Prov_Store_Target
	if element, found := prov_view_element_store(graph, target, target_type); found {
		lands = element
	}
	if links {
		// What it read below its target was used by that read, which reports a copy of it
		// in use, so it does not use it again.
		if !replaces_read {
			prov_use_stored(graph, sources, target_type, expr_span(target))
		}
		graph.has_linked_store = true
	}
	publish := Prov_Event {
		kind = .Publish, span = expr_span(target), sources = sources, into = through,
		linked = prov_store_linked(graph.k.c, target_type), store = lands, carried = target_type, links_copies = links,
		replaces_read = replaces_read,
		permutes = permutes, element = prov_local_view_element(graph, target),
		through_element = lands == nil && prov_may_point_at_element(graph, through),
	}
	// design.md "Evaluation order": a destination is evaluated before an
	// earlier target of the same statement is written, so the view it
	// went through is not the one the definitions reaching here made.
	for other in targets {
		if ident, is_ident := other.(^Expr_Ident); is_ident && publish.element.slot > 0 {
			if slot, found := prov_slot_for_symbol(graph, ident.symbol); found && slot + 1 == publish.element.slot {
				publish.element = {}
			}
		}
	}
	// design.md "Values that contain borrows": carriers pointing at
	// one place replace what it holds wherever they name one storage
	// (`publish_into_loan`); a prefix places were merged into is not one.
	offsets, found, merged := prov_value_offset(graph, through)
	paths := prov_offset_paths(graph, offsets) if found && !merged else nil
	for at in offsets {
		// A path that is another's prefix stands for both in `paths`.
		if len(paths) == 1 && !prov_same_path(at.path, paths[0]) { paths = nil }
	}
	if len(paths) == 1 && !offsets[0].fitted && prov_offsets_agree(graph, through, offsets) && path_is_exact(paths[0]) {
		if path_is_exact(below) {
			publish.path, publish.one_place, publish.place_path = prov_concat_path(graph, paths[0], below), true, paths[0]
			graph.has_replacing_store = true
		} else if lands == nil && publish.linked {
			// It lands only in the slots along the place it names, whose
			// copy is linked to them.
			publish.path, publish.place_path = prov_concat_path(graph, paths[0], below), paths[0]
		}
	}
	if len(sources) > 0 || publish.one_place {
		prov_emit(graph, publish)
	}
}

// A store of `type` that keeps regions in the place it lands in: an owner, an
// allocator handle, or a value holding either, though a carrier's regions are
// what it points at.
@(private = "file")
prov_store_keeps_region :: proc(c: ^Compiler, type: Type_Id) -> bool {
	return type_is_managed(c, type) || type_is_allocator(c, type) ||
		prov_type_has_region(c, type) && !type_is_carrier(c, type)
}

// Whether a multiple assignment only reorders its targets' values, as
// `a[0], a[1] = a[1], a[0]`: each value ends in one place, so nothing is copied
// (`Carrier_Move`).
@(private)
prov_assign_permutes :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign) -> bool {
	if len(s.lhs) < 2 || len(s.lhs) != len(s.rhs) || s.op != .Assign || s.setters != nil {
		return false
	}
	used := make([]bool, len(s.lhs), graph.alloc)
	next: for value in s.rhs {
		for target, index in s.lhs {
			if !used[index] && prov_names_same_place(graph.k.c, value, target) {
				used[index] = true
				continue next
			}
		}
		return false
	}
	return true
}

// Whether `value` is read out through what `place` holds, as `list.next^.next` for
// `list.next`, so storing it there replaces the carrier it was read through
// (design.md "Weakening and reborrows").
@(private = "file")
prov_reads_below :: proc(c: ^Compiler, value, place: Expr) -> bool {
	at := value
	through := false
	for at != nil {
		if through && prov_names_same_place(c, at, place) {
			return true
		}
		#partial switch v in at {
		case ^Expr_Selector:
			at = v.operand
		case ^Expr_Postfix:
			if v.op != .Caret {
				return false
			}
			at = v.operand
			through = true
		case:
			return false
		}
	}
	return false
}

// design.md "Weakening and reborrows": storing a carrier into itself suspends nothing, and
// leaves what the place holds as it is. Whether an assignment to `targets` does so.
@(private = "file")
prov_stores_back :: proc(c: ^Compiler, targets: []Expr, target, value: Expr) -> bool {
	return value != nil && len(targets) == 1 && prov_names_same_place(c, value, target)
}

// Whether two expressions of one assignment name one place. Each is evaluated
// before any write (design.md "Evaluation order"), so the variables they read
// hold one value for both; what could change that between the evaluations is a
// call, an operator, or a map's indexing, none of which this accepts. Two
// expressions it cannot tell the same are taken to be different.
@(private = "file")
prov_names_same_place :: proc(c: ^Compiler, a, b: Expr) -> bool {
	x, y := expr_base(a), expr_base(b)
	if x == nil || y == nil || x.type != y.type {
		return false
	}
	if base_is_const(x) != base_is_const(y) {
		return false
	}
	if base_is_const(x) {
		equal, comparable := fold_comparison(c, .Eq_Eq, x.const_value, y.const_value)
		return comparable && equal
	}
	if conversion_source(x) != INVALID_TYPE || conversion_source(y) != INVALID_TYPE {
		return false
	}
	#partial switch first in a {
	case ^Expr_Ident:
		second, same := b.(^Expr_Ident)
		return same && first.symbol != INVALID_SYMBOL && first.symbol == second.symbol
	case ^Expr_Selector:
		second, same := b.(^Expr_Selector)
		return same && first.resolution.kind == .Field && second.resolution.kind == .Field && first.name.id == second.name.id &&
		       first.operand != nil && second.operand != nil && prov_names_same_place(c, first.operand, second.operand)
	case ^Expr_Postfix:
		second, same := b.(^Expr_Postfix)
		return same && first.op == .Caret && second.op == .Caret && prov_names_same_place(c, first.operand, second.operand)
	case ^Expr_Index:
		second, same := b.(^Expr_Index)
		if !same || len(first.bound) != 0 || len(second.bound) != 0 || len(first.indices) != len(second.indices) ||
		   first.resolution.kind == .User_Operator || second.resolution.kind == .User_Operator ||
		   underlying_kind(c, expr_base(first.operand).type) == .Map ||
		   !prov_names_same_place(c, first.operand, second.operand) {
			return false
		}
		for index, at in first.indices {
			if !prov_names_same_place(c, index, second.indices[at]) {
				return false
			}
		}
		return true
	}
	return false
}
