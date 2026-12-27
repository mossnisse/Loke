// Places reached through carriers: their loans, the accesses through them, the
// carrier hops a place is read through, and its subscripts.
package lokec

import "core:slice"

// A loan of `place`, reached through `carriers`, at `path` below their
// pointee (`Prov_Place_Loan`), as a switch over `h^.first` takes while a payload
// binding is in use (design.md "Switch ownership"). The slot returned is the
// snapshot, whose value carries the loan wherever it is copied.
@(private)
prov_place_loan :: proc(
	graph: ^Flow_Graph, carriers: []int, path: []Proj_Step, mutable: bool, what: string, place: Expr, borrows := false,
	reserved := Prov_Reservation.None,
) -> []int {
	if len(carriers) == 0 || graph.current == NO_BLOCK {
		return nil
	}
	span := expr_span(place)
	offsets, _, merged := prov_value_offset(graph, carriers)
	places := prov_offsets_below(graph, offsets, merged, path)
	element := prov_view_at(graph, place, carriers)
	in_element: Prov_Element_Slots
	if borrows {
		in_element, _ = prov_view_element(graph, place)
	}
	slot := prov_temp_slot(graph)
	graph.place_loan_of[slot] = len(graph.place_loans)
	below := make([][]Proj_Step, 1, graph.alloc)
	below[0] = path
	prov_add_pointing(graph, below, places, merged, len(graph.place_loans))
	append(&graph.place_loans, Prov_Place_Loan {
		slot = slot, pointing = len(graph.pointings) - 1, mutable = mutable, borrows = borrows, reserved = reserved,
		what = what, span = span,
		place = span_text(graph.k.c, span), element = element, in_element = in_element,
	})
	graph.prov_slots[slot].element_defs = len(in_element.slots) > 0
	// design.md "Minimum provenance precision": a loan of places merged past
	// the limit, or of places of several storages, may cover a place the
	// carriers never point at, so a rejection it causes names the limit.
	graph.prov_slots[slot].precision |= prov_offset_precision(places, merged)
	prov_emit(graph, Prov_Event {
		kind = .Def, slot = slot, loan = NO_LOAN, sources = carriers, span = span, place_loan = len(graph.place_loans),
		pointing = len(graph.pointings), element = element,
	})
	// A place in a chunk or a half is lent out of that part, whichever copy of
	// the part it was reached through (`Prov_Division`). The loan reborrows what
	// the part does, as a copy of the part would, so what was divided stays
	// suspended while it is held, without suspending the part itself, which the
	// place loan guards.
	for part in prov_parts_reached_through(graph, carriers) {
		prov_add_reborrow(graph, Prov_Reborrow{source = part, derived = slot, span = span, mutable = mutable, passes_on = true})
	}
	// A borrow points at the place it is of (`Prov_Slot.offsets`).
	if borrows {
		graph.prov_slots[slot].offsets = places
		graph.prov_slots[slot].offsets_merged = merged
	}
	return prov_one(graph, slot)
}

// The slots a part of a division is made in (`Flow_Graph.division_of`) that what
// `carriers` hold may be in: each that is one of them, and each one of them
// reborrows by the links made so far, as `chunk` does `rows` after `chunk :=
// rows`, and as the chunks of `rows.chunks_mut(1)` do `rows`, which is itself a
// chunk of the traversal that bound it.
@(private = "file")
prov_parts_reached_through :: proc(graph: ^Flow_Graph, carriers: []int) -> []int {
	if len(graph.divisions) == 0 {
		return nil
	}
	parts := make([dynamic]int, 0, 2, graph.alloc)
	seen := make(map[int]bool, graph.alloc)
	pending := make([dynamic]int, 0, len(carriers), graph.alloc)
	append(&pending, ..carriers)
	for len(pending) > 0 {
		slot := pop(&pending)
		if seen[slot] {
			continue
		}
		seen[slot] = true
		if slot in graph.division_of {
			append(&parts, slot)
		}
		deriving := prov_reborrows_deriving(graph, slot)
		for reborrow in prov_next_reborrow(graph, &deriving) {
			if !reborrow.pending {
				append(&pending, reborrow.source)
			}
		}
	}
	return parts[:]
}

// A write through `carriers` at `path` below their pointee, which a place
// loan of the same storage forbids (`prov_place_loan`). A carrier that is a
// borrow of a place, as `count` for `count := &mut h^.count`, writes below
// that place (`prov_value_offset`). The event's index in the current block,
// -1 without carriers. `place`, when given, is the place accessed, which may be
// one element of a view (`prov_view_at`).
@(private)
prov_write_through :: proc(graph: ^Flow_Graph, carriers: []int, path: []Proj_Step, span: Span, verb: string, place: Expr = nil) -> int {
	return prov_access_through(graph, carriers, path, span, .Write, verb, prov_view_at(graph, place, carriers))
}

// A read through `carriers` at `path` below their pointee, which a mutable
// place loan of the same storage forbids.
@(private)
prov_read_through :: proc(graph: ^Flow_Graph, carriers: []int, path: []Proj_Step, span: Span, place: Expr = nil) {
	prov_access_through(graph, carriers, path, span, .Read, "read", prov_view_at(graph, place, carriers))
}

// A read through `carriers` at `path` below their pointee that reserves the place
// for a call (design.md "Weakening and reborrows"). `verb` names what the call
// does to the place when it starts, so a conflict reads as one with that.
@(private)
prov_reserve_through :: proc(graph: ^Flow_Graph, carriers: []int, path: []Proj_Step, span: Span, verb: string, place: Expr = nil) {
	prov_access_through(graph, carriers, path, span, .Read, verb, prov_view_at(graph, place, carriers))
}

// Carriers pointing at different places, as a record holding `&mut h^.count`
// and `&mut h^.total` does, are each accessed at their own, and a carrier
// that may point at either, as one chosen between the two, at both. The
// events emitted are contiguous; the index of the first.
@(private = "file")
prov_access_through :: proc(
	graph: ^Flow_Graph, carriers: []int, path: []Proj_Step, span: Span, access: Access_Kind, verb: string, element: Prov_View_At,
) -> int {
	if len(carriers) == 0 || graph.current == NO_BLOCK {
		return -1
	}
	if access == .Write {
		graph.through_writes += 1
	}
	first := len(graph.blocks[graph.current].prov)
	offsets, _, merged := prov_value_offset(graph, carriers)
	if prov_offsets_agree(graph, carriers, offsets) {
		// As for a place loan (`prov_place_loan`): merged places name the limit.
		precision := prov_offset_precision(offsets, merged)
		for at in prov_offset_paths(graph, prov_offsets_below(graph, offsets, merged, path)) {
			prov_emit(graph, Prov_Event {
				kind = .Through, into = carriers, path = at, below = path, span = span, verb = verb, access = access,
				precision = precision, element = element,
			})
		}
		return first
	}
	for carrier in carriers {
		if !prov_slot_is_through(graph, carrier) {
			prov_access_through(graph, prov_one(graph, carrier), path, span, access, verb, element)
		}
	}
	return first
}

// design.md "Places and overlap": the constant element of a named view that
// `place` is in, when `carriers` are that view's own slot, as for `s[1].count`
// (`Prov_View_At`). A view parameter's element is where its index says
// relative to the parameter's own loan; a local view's is worked out by the
// solve from where the view starts. None for any other place, or one reached
// through a copy of the view, whose start is not known.
@(private)
prov_view_at :: proc(graph: ^Flow_Graph, place: Expr, carriers: []int) -> Prov_View_At {
	if place == nil || len(carriers) != 1 {
		return {}
	}
	view, index, found := prov_constant_view_element(graph, place)
	if !found {
		return {}
	}
	slot, named := prov_slot_for_symbol(graph, view)
	if !named || carriers[0] != slot {
		return {}
	}
	if symbol_of(graph.k.c, view).kind != .Parameter {
		return Prov_View_At{slot = slot + 1, index = index}
	}
	if _, own := prov_view_parameter_loan(graph, view); own != NO_LOAN {
		return Prov_View_At{slot = slot + 1, loan = int(own) + 1, index = index}
	}
	return {}
}

// Whether every slot of `carriers` that names storage points at `offsets`, what
// they point at together (`prov_value_offset`), which is all one carrier does.
@(private)
prov_offsets_agree :: proc(graph: ^Flow_Graph, carriers: []int, offsets: []Prov_Offset) -> bool {
	if len(carriers) == 1 {
		return true
	}
	for carrier in carriers {
		if prov_slot_points(graph, carrier) {
			own, _ := prov_carrier_offsets(graph, carrier)
			if !prov_offsets_cover(own, offsets, any_storage = true) || !prov_offsets_cover(offsets, own, any_storage = true) {
				return false
			}
		}
	}
	return true
}

// `prov_write_through` for a place its caller walked as a value, as a
// compound assignment or an `inout` receiver does. That walk only read the
// carriers, so they are read again as written through, which a reborrow of
// the place suspends (design.md "Weakening and reborrows"); the subscripts
// below the last carrier were walked already. Returns what
// `prov_read_through_carrier` does.
@(private)
prov_write_through_place :: proc(graph: ^Flow_Graph, place: Expr, span: Span) -> (carriers: []int, below: []Proj_Step, through: bool) {
	carriers, below, through = prov_read_through_carrier(graph, place, store = true)
	if through {
		prov_write_through(graph, carriers, below, span, "write", place)
	}
	return
}

// design.md "Weakening and reborrows": one carrier an access to a place goes
// through, read off the normalized place. `path` is where below the carrier's
// pointee the access goes on: to the place itself for the first hop, to the
// carrier of the hop before it for each later one.
Place_Hop :: struct {
	carrier: Value_Id,
	path:    []Proj_Step,
}

// The carriers a place is reached through, the one whose pointee holds it
// first and the outermost last; none for a place in lexical storage or one
// not reached through a carrier. Every access to a place, whether it loads,
// borrows, or stores, goes through these.
@(private)
prov_place_hops :: proc(graph: ^Flow_Graph, place: Expr) -> []Place_Hop {
	hops := make([dynamic]Place_Hop, 0, 2, graph.alloc)
	for at := prov_input_place(graph, place); true; {
		carrier, indirect := at.base.(Value_Id)
		if !indirect {
			break
		}
		// A view's loans already name the elements it views, so an element is
		// at no step below them.
		path := at.path
		if type_indexes_through_view(graph.k.c, prov_value(graph, carrier).type) {
			path = path[min(1, len(path)):]
		}
		append(&hops, Place_Hop{carrier, path})
		at = prov_value(graph, carrier).place
	}
	return hops[:]
}

// Reads the carriers `place` is reached through, outermost first, loading each
// inner one out of the pointee of the one before it, and returns the slots of
// the one whose pointee holds `place`, with the path below it. A `store`
// leaves the subscripts below the last carrier to itself. False when `place`
// is not reached through a carrier. `walk`, when given, collects the events
// reading the carriers (`Prov_Through_Borrow.walk_reads`). `again` reads the
// carriers of a place already evaluated, where a call starts
// (`prov_place_reservable`) or as a prepared destination
// (`Flow_Graph.prepared`): no index is evaluated a second time.
@(private)
prov_read_through_carrier :: proc(
	graph: ^Flow_Graph, place: Expr, reads_only := false, store := false, walk: ^[dynamic]Prov_Event_At = nil, reads := true,
	again := false,
) -> ([]int, []Proj_Step, bool) {
	hops := prov_place_hops(graph, place)
	if len(hops) == 0 {
		return nil, nil, false
	}
	carriers := prov_reach_hop(graph, place, hops, 0, reads_only, store, walk, again || prov_is_prepared(graph, place))
	if !store && reads {
		prov_read_through(graph, carriers, hops[0].path, expr_span(place), place)
	}
	return carriers, hops[0].path, true
}

// Adds to `walk` the `.Live` and `.Load` events emitted in the current block
// from index `from` on.
@(private)
prov_note_walk_reads :: proc(graph: ^Flow_Graph, walk: ^[dynamic]Prov_Event_At, from: int) {
	if walk == nil || graph.current == NO_BLOCK {
		return
	}
	events := graph.blocks[graph.current].prov[:]
	for index in from ..< len(events) {
		if events[index].kind == .Live || events[index].kind == .Load {
			append(walk, Prov_Event_At{graph.current, index})
		}
	}
}

@(private)
prov_next_event :: proc(graph: ^Flow_Graph) -> int {
	return graph.current == NO_BLOCK ? 0 : len(graph.blocks[graph.current].prov)
}

// The slots holding `hops[at]`'s carrier, read through the hops outside it,
// and then the subscripts between it and what it leads to. Read only, a
// mutable carrier copied out of another, as `p^` in `p^^[0]`, reborrows the
// carrier it came from read-only, which another read-only reborrow of that one
// allows (design.md "Weakening and reborrows"): a loop over `p^^` may still
// read through `p`. Only the carriers' own reads go to `walk`: an index may
// write, as `idx(q)` in `p^.cells[idx(q)]` does, so a subscript, or a carrier
// whose own subscripts may, is walked without it.
//
// An index that may run a program's code is evaluated after the carrier was
// read, so the carrier is captured as it was (design.md "Evaluation order"),
// with the capability it was read with: read only, the capture reborrows a
// mutable carrier read-only, so the index, and whatever is evaluated while the
// place is reserved for a call, may still read through it.
@(private = "file")
prov_reach_hop :: proc(
	graph: ^Flow_Graph, place: Expr, hops: []Place_Hop, at: int, reads_only, store: bool, walk: ^[dynamic]Prov_Event_At, again := false,
) -> []int {
	carrier := prov_value(graph, hops[at].carrier).origin
	inner := at == 0 ? place : prov_value(graph, hops[at - 1].carrier).origin
	indices := make([dynamic]Expr, 0, 0, graph.alloc)
	prov_segment_indices(inner, carrier, &indices)
	slots: []int
	if at == len(hops) - 1 {
		if _, _, named := prov_place_of(graph, carrier); named {
			own := make([dynamic]Expr, 0, 0, graph.alloc)
			prov_segment_indices(carrier, nil, &own)
			from := prov_next_event(graph)
			slots = again ? prov_reread_carrier(graph, carrier, reads_only) : prov_read_carrier(graph, carrier, reads_only)
			if !prov_indices_may_write(graph.k.c, own[:]) {
				prov_note_walk_reads(graph, walk, from)
			}
		} else if read, found := graph.computed_carriers[expr_base(carrier)]; again && found {
			slots = read
		} else {
			slots = walk_flow_expr(graph, carrier)
			graph.computed_carriers[expr_base(carrier)] = slots
		}
	} else {
		loads := reads_only || prov_read_is_reads_only(graph.k.c, prov_type(graph, carrier))
		outer := prov_reach_hop(graph, place, hops, at + 1, loads, false, walk, again)
		from := prov_next_event(graph)
		slots = prov_load_content(
			graph, outer, hops[at + 1].path, prov_type(graph, carrier), expr_span(carrier), reads_only = loads,
			place = carrier,
		)
		prov_note_walk_reads(graph, walk, from)
		if reads_only {
			// Each loaded mutable carrier is replaced by a read-only reborrow of it.
			slots = prov_reborrow_each(graph, slots, expr_span(carrier), false, prov_slot_is_loaded_mutable)
		}
	}
	// Neither a store's own subscripts, which its caller walks, nor a place found
	// again where a call starts has an index evaluated here.
	if !(store && at == 0) && !again {
		writes := prov_indices_may_write(graph.k.c, indices[:])
		if writes {
			slots = prov_capture(graph, slots, expr_span(inner), mutable = !reads_only)
		}
		prov_walk_segment(graph, inner, carrier, slots)
		if writes {
			prov_keep_found(graph, slots, expr_span(inner))
		}
	}
	return prov_reach(graph, slots, expr_span(inner))
}

// What `carriers`, read before an index that may write, lead to is still there at
// `span`, where that index is done. The index may give the variable a carrier was read
// from another one, so this is no use of that (`Slot_Use.Kept`).
@(private = "file")
prov_keep_found :: proc(graph: ^Flow_Graph, carriers: []int, span: Span) {
	if len(carriers) > 0 {
		prov_emit(graph, Prov_Event{kind = .Live, holds = carriers, span = span})
	}
}

// Walks the index expressions from `from` down to the carrier `to`, in the
// order they are evaluated (`prov_segment_indices`). `carriers` hold `to`, and
// each indexed operand is held through them while its indices are walked
// (`prov_hold_place`).
@(private = "file")
prov_walk_segment :: proc(graph: ^Flow_Graph, from, to: Expr, carriers: []int) {
	if from == nil || expr_base(from) == expr_base(to) {
		return
	}
	#partial switch v in from {
	case ^Expr_Selector:
		prov_walk_segment(graph, v.operand, to, carriers)
	case ^Expr_Postfix:
		prov_walk_segment(graph, v.operand, to, carriers)
	case ^Expr_Index:
		prov_walk_segment(graph, v.operand, to, carriers)
		prov_walk_indices(graph, v, carriers)
	}
}

// Evaluates the indices of `v`, whose operand was found through `carriers`, and returns
// what the first holds. A map index hashes its key and compares it with the stored ones.
@(private = "file")
prov_walk_indices :: proc(graph: ^Flow_Graph, v: ^Expr_Index, carriers: []int) -> (first: []int) {
	hold := prov_hold_place(graph, v.operand, v.indices, carriers)
	for index, position in v.indices {
		loans := walk_flow_expr(graph, index)
		if position == 0 { first = loans }
	}
	prov_end_hold(graph, hold, v.indices)
	if type := prov_type(graph, v.operand); len(v.bound) == 0 && underlying_kind(graph.k.c, type) == .Map {
		held := first
		if map_keys_run_own_equality(graph.k.c, type) {
			_, _, named := prov_place_of(graph, v.operand)
			held = prov_join(graph, held, (named ? prov_reread_carrier : prov_reread_through)(graph, v.operand, true))
		}
		prov_key_effects(graph, type, held, v.span)
	}
	return
}

// A carrier loaded through another, as `p^` for `p^^.count`, is named in
// diagnostics by the carrier it was loaded through, `p`.
@(private)
prov_name_loaded :: proc(graph: ^Flow_Graph, slots, outer: []int) {
	name := ""
	for slot in outer {
		if graph.prov_slots[slot].name != "" {
			name = graph.prov_slots[slot].name
			break
		}
	}
	for slot in slots {
		if entry := &graph.prov_slots[slot]; entry.name == "" && entry.loaded && entry.symbol == INVALID_SYMBOL {
			entry.name = name
		}
	}
}

// The named place holding the outermost carrier `place` is reached through, or
// false when it is reached through none, or the outermost one is computed, as a
// call's result is.
@(private = "file")
prov_outermost_carrier_place :: proc(graph: ^Flow_Graph, place: Expr) -> (held_in: Prov_Reserved_Place, named: bool) {
	hops := prov_place_hops(graph, place)
	if len(hops) == 0 {
		return {}, false
	}
	held_in.root, held_in.path, named = prov_place_of(graph, prov_value(graph, hops[len(hops) - 1].carrier).origin)
	return
}

// Whether `place`, reached through carriers, can be found again through them
// where a call starts (`Prov_Reserved`): the outermost carrier is read from a
// named place, which is read again there, and the others are loaded through it.
// No index is evaluated a second time (`prov_reach_hop`), so one that runs a
// program's code, or looks a map's key up, is no obstacle.
@(private)
prov_place_reservable :: proc(graph: ^Flow_Graph, place: Expr) -> bool {
	_, named := prov_outermost_carrier_place(graph, place)
	return named
}

// The places holding the named carriers `place` is reached through
// (`Prov_Reserved.watched`).
@(private)
prov_reserved_carriers :: proc(graph: ^Flow_Graph, place: Expr) -> []Prov_Reserved_Place {
	held_in, named := prov_outermost_carrier_place(graph, place)
	if !named {
		return nil
	}
	out := make([]Prov_Reserved_Place, 1, graph.alloc)
	out[0] = held_in
	return out
}


// The index expressions from `from` down to the carrier `to`, or to the root
// when `to` is nil, in the order they are evaluated.
@(private)
prov_segment_indices :: proc(from, to: Expr, out: ^[dynamic]Expr) {
	if from == nil || to != nil && expr_base(from) == expr_base(to) {
		return
	}
	#partial switch v in from {
	case ^Expr_Selector:
		prov_segment_indices(v.operand, to, out)
	case ^Expr_Postfix:
		prov_segment_indices(v.operand, to, out)
	case ^Expr_Index:
		prov_segment_indices(v.operand, to, out)
		append(out, ..v.indices)
	}
}

// An index that may run a program's code may write the carrier being indexed.
@(private)
prov_indices_may_write :: proc(c: ^Compiler, indices: []Expr) -> bool {
	for index in indices {
		if prov_expr_may_write(c, index) {
			return true
		}
	}
	return false
}

// The root and projection a place names, or none when it goes through a carrier;
// that is a use of the carrier, not a competing access to a root.
@(private)
prov_place_of :: proc(graph: ^Flow_Graph, e: Expr) -> (Root_Id, []Proj_Step, bool) {
	return prov_root_place(graph, prov_input_place(graph, e))
}

@(private)
prov_value_place_of :: proc(graph: ^Flow_Graph, id: Value_Id) -> (Root_Id, []Proj_Step, bool) {
	return prov_root_place(graph, prov_value(graph, id).place)
}

@(private)
prov_root_place :: proc(graph: ^Flow_Graph, place: Prov_Place) -> (Root_Id, []Proj_Step, bool) {
	if storage, direct := place.base.(Storage_Id); direct {
		root := prov_root_for_storage(graph, storage)
		return root, place.path, root != NO_ROOT
	}
	return NO_ROOT, nil, false
}

// Walks a place chain's index expressions; the place is one access, not one per
// link. A call's `inout` result the chain starts in was walked as the call, and
// a prepared destination's when it was prepared (`Flow_Graph.prepared`).
// design.md "Maps": only `m[key] = elem` creates an entry, so a store whose
// whole target is a map entry publishes its key, into `through` when the map is
// reached through carriers (`prov_read_through_carrier`); a lookup on the way to
// the target, as `m[key].n`, leaves none.
@(private)
prov_walk_subscripts :: proc(graph: ^Flow_Graph, e: Expr, publish_map_key := false, through: []int = nil) {
	if names_inout_result(graph.k.c, e) || prov_is_prepared(graph, e) {
		return
	}
	#partial switch v in e {
	case ^Expr_Selector:
		prov_walk_subscripts(graph, v.operand, through = through)
	case ^Expr_Postfix:
		if v.boxed {
			prov_walk_subscripts(graph, v.operand, through = through)
		}
	case ^Expr_Index:
		prov_walk_subscripts(graph, v.operand, through = through)
		key_sources := prov_walk_indices(graph, v, through)
		if prov_indices_may_write(graph.k.c, v.indices) {
			prov_keep_found(graph, through, v.span)
		}
		if publish_map_key && len(v.bound) == 0 && len(v.indices) == 1 && underlying_kind(graph.k.c, prov_type(graph, v.operand)) == .Map {
			prov_publish_map_key(graph, v, key_sources, through)
		}
	}
}

// design.md "Evaluation order": `place` is found before `later` is evaluated
// and used after it: an indexed or sliced operand and its indices or bounds, a
// compound assignment's destination and its right operand, or a multiple
// assignment's destination and those prepared after it. One that lies in
// storage a dynamic array, a map, or a box owns is reserved meanwhile, as an
// argument's place is until its call starts (design.md "Weakening and
// reborrows"): `later` may read it, and may not write it or what owns its
// storage. `through` are the carriers the place is reached through, when it is.
// Returns the hold, a read-only loan of the place that `prov_end_hold` ends;
// none where nothing of `later` runs a program's code, since nothing else
// writes.
@(private)
prov_hold_place :: proc(graph: ^Flow_Graph, place: Expr, later: []Expr, through: []int = nil) -> []int {
	if !prov_indices_may_write(graph.k.c, later) {
		return nil
	}
	if at, in_result := prov_inout_result_place(graph, place, expr_span(place)); in_result {
		// The write of a prepared destination uses what the call names itself.
		return prov_is_prepared(graph, place) ? nil : at
	}
	return prov_hold_found(graph, place, through, .Place)
}

// The hold `prov_hold_place` takes, whatever runs meanwhile, which
// `prov_release_hold` ends: none for a place no write can free the storage of.
@(private)
prov_hold_found :: proc(graph: ^Flow_Graph, place: Expr, through: []int, reserved: Prov_Reservation) -> []int {
	if !in_owned_storage(graph.k.c, place) {
		return nil
	}
	span := expr_span(place)
	if root, path, named := prov_place_of(graph, place); named {
		return prov_reserve_place(graph, root, path, .Read, span, "", span, "borrow", reserved)
	}
	if hops := prov_place_hops(graph, place); len(hops) > 0 {
		return prov_place_loan(graph, through, hops[0].path, false, "borrow", place, borrows = true, reserved = reserved)
	}
	return nil
}

// What `prov_hold_place` held a place for, `later`, is evaluated. A conflict
// names the first of it that runs a program's code as what the hold is for.
@(private)
prov_end_hold :: proc(graph: ^Flow_Graph, hold: []int, later: []Expr) {
	for e in later {
		if prov_expr_may_write(graph.k.c, e) {
			prov_release_hold(graph, hold, expr_span(e))
			return
		}
	}
}

// What a hold was taken for, at `span`, is done.
@(private)
prov_release_hold :: proc(graph: ^Flow_Graph, hold: []int, span: Span) {
	if len(hold) > 0 {
		prov_emit(graph, Prov_Event{kind = .Live, sources = hold, span = span, reads_only = true})
	}
}

// design.md "Evaluation order": a built-in operation that reads what an operand
// names, as text `+`, a comparison, a map's `in`, and a `switch` test do, reads
// it once its last operand is evaluated. Walks `operand` and returns what its value
// holds, and what it borrows until then, which `prov_release_hold` ends: none unless an
// operand after it runs a program's code (`later_writes`), since nothing else writes.
@(private)
prov_walk_operand :: proc(graph: ^Flow_Graph, operand: Expr, later_writes: bool) -> (hold, held: []int) {
	c := graph.k.c
	if !later_writes || operand == nil || is_const_expr(operand) {
		return nil, walk_flow_expr(graph, operand)
	}
	// `a + b + c` is one operation, so `a` is borrowed while `c` is evaluated.
	if concat, is_binary := operand.(^Expr_Binary); is_binary && is_builtin_text_concat(c, concat) {
		first, _ := prov_walk_operand(graph, concat.lhs, true)
		second, _ := prov_walk_operand(graph, concat.rhs, true)
		return prov_join(graph, first, second), nil
	}
	type, span, repr := prov_type(graph, operand), expr_span(operand), prov_repr(graph, operand)
	converted := repr.view_from != INVALID_TYPE || repr.erased_from != INVALID_TYPE
	reads_views := converted || comparison_reads_view(c, type)
	// A type's own `==` is given what the operand holds, and may write through it.
	given := comparison_runs_own_equality(c, type)
	if converted || !type_is_managed(c, type) || !expression_is_borrowed_place(operand) {
		held = walk_flow_expr(graph, operand)
		if reads_views {
			hold = prov_capture(graph, held, span, mutable = given)
			if given { held = hold }
		}
		return
	}
	// A managed value is read where it is, so its place is borrowed, as an argument
	// a view parameter takes is, along with what any view in it borrows.
	hold = prov_borrow_place(graph, operand, false, span, "borrow")
	if reads_views || given {
		_, _, named := prov_place_of(graph, operand)
		held = named ? prov_reread_carrier(graph, operand, reads_only = true) : prov_reread_through(graph, operand, reads_only = true)
	}
	if reads_views {
		captured := prov_capture(graph, held, span, mutable = given)
		if given { held = captured }
		hold = prov_join(graph, hold, captured)
	}
	return
}

// Whether `e` is a destination whose subscripts were walked when it was
// prepared (`Flow_Graph.prepared`).
@(private = "file")
prov_is_prepared :: proc(graph: ^Flow_Graph, e: Expr) -> bool {
	base := expr_base(e)
	return base != nil && slice.contains(graph.prepared, base)
}

// Assigning through a map place may insert its key; an existing equal key stays,
// so the key dependency joins.
@(private = "file")
prov_publish_map_key :: proc(graph: ^Flow_Graph, v: ^Expr_Index, key_sources, through: []int) {
	map_type := prov_type(graph, v.operand)
	key_type := underlying_info(graph.k.c, map_type).key
	prov_copy_effects(graph, key_type, v.span)
	root, path, ok := prov_place_of(graph, v.operand)
	key := prov_input_value(graph, v.indices[0])
	if !ok {
		prov_store_copied_region(graph, prov_input_value(graph, v.operand), key, {proj_wild(), proj_field(PROJ_MAP_KEY)})
		// Reached through a carrier: publish to what it may name.
		prov_retain_into(graph, through, key_sources, v.span)
		if len(through) > 0 {
			prov_reborrow(graph, key_sources, key_type)
			prov_emit(graph, Prov_Event {
				kind = .Publish, span = v.span, sources = key_sources, into = through,
			})
		}
		return
	}
	prov_retain_root(graph, root, key_sources, v.span)
	entry := []Proj_Step{prov_map_entry_step(graph, map_type, v.indices[0]), proj_field(PROJ_MAP_KEY)}
	written := prov_concat_path(graph, path, entry)
	prov_store_copied_region(graph, prov_input_value(graph, v.operand), key, entry)
	if content := prov_content_at(graph, root, written); len(content) > 0 {
		prov_define_content(graph, content, key_sources, v.span, written, key_type, true)
	}
}

@(private)
prov_const_int :: proc(graph: ^Flow_Graph, e: Expr) -> (i64, bool) {
	base := expr_base(e)
	if base == nil || base.const_value.kind != .Integer {
		return 0, false
	}
	return bi_to_i64(graph.k.c, base.const_value.integer)
}

// A slice's optional constant bound, `default` when it is not written.
@(private)
prov_const_bound :: proc(graph: ^Flow_Graph, e: Expr, default: i64) -> (i64, bool) {
	if e == nil {
		return default, true
	}
	return prov_const_int(graph, e)
}

@(private)
prov_range_step :: proc(graph: ^Flow_Graph, v: ^Expr_Slice) -> Proj_Step {
	low, low_ok := prov_const_bound(graph, v.lo, 0)
	high, high_ok := i64(0), false
	if v.hi != nil {
		high, high_ok = prov_const_int(graph, v.hi)
	} else if info := underlying_info(graph.k.c, prov_type(graph, v.operand)); info != nil && info.kind == .Array {
		high, high_ok = i64(info.count), true
	}
	if !low_ok || !high_ok || high <= low {
		return proj_wild()
	}
	return proj_range(low, high)
}
