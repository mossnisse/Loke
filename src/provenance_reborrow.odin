// What a stored carrier takes from the slots it was read from: a weakened fresh
// loan, or a reborrow of an existing mutable carrier that stays suspended while
// the destination is live (design.md "Weakening and reborrows").
package lokec

import "core:mem"

// `graph.reborrows` chained by the slot each derives and by the slot each is taken
// from, in the order made, so a slot's reborrows cost what it has rather than every
// reborrow of the body. Each entry is one more than a reborrow's index, 0 for none:
// per slot the first and last of its chain, per reborrow the next in each chain.
Prov_Reborrow_Chains :: struct {
	derived_first, derived_last, source_first, source_last: [dynamic]int,
	derived_next, source_next: [dynamic]int,
}

// A walk along one chain (`prov_next_reborrow`). `before` stops it at the reborrows
// that existed when it started, so one appended meanwhile is not met.
Prov_Reborrow_Cursor :: struct {
	next:      int,
	by_source: bool,
	before:    int,
}

// The one way a reborrow is made, which chains it by its slots.
@(private)
prov_add_reborrow :: proc(graph: ^Flow_Graph, reborrow: Prov_Reborrow) {
	append(&graph.reborrows, reborrow)
	prov_chain_reborrow(graph, len(graph.reborrows) - 1)
}

@(private = "file")
prov_chain_reborrow :: proc(graph: ^Flow_Graph, index: int) {
	chains := &graph.reborrow_chains
	reborrow := graph.reborrows[index]
	assert(reborrow.source >= 0 && reborrow.derived >= 0, "a reborrow names two slots")
	if slots := len(graph.prov_slots); len(chains.derived_first) < slots {
		// Doubled, as `resize` alone would copy every table each time a slot is added.
		for table in ([4]^[dynamic]int{&chains.derived_first, &chains.derived_last, &chains.source_first, &chains.source_last}) {
			if cap(table) < slots {
				reserve(table, max(slots, 2 * cap(table)))
			}
			resize(table, slots)
		}
	}
	append(&chains.derived_next, 0)
	append(&chains.source_next, 0)
	link :: proc(first, last, next: []int, slot, index: int) {
		if last[slot] == 0 {
			first[slot] = index + 1
		} else {
			next[last[slot] - 1] = index + 1
		}
		last[slot] = index + 1
	}
	link(chains.derived_first[:], chains.derived_last[:], chains.derived_next[:], reborrow.derived, index)
	link(chains.source_first[:], chains.source_last[:], chains.source_next[:], reborrow.source, index)
}

// Chains `graph.reborrows` again after the list was compacted.
@(private = "file")
prov_rechain_reborrows :: proc(graph: ^Flow_Graph) {
	chains := &graph.reborrow_chains
	for table in ([4]^[dynamic]int{&chains.derived_first, &chains.derived_last, &chains.source_first, &chains.source_last}) {
		mem.zero_slice(table[:])
	}
	clear(&chains.derived_next)
	clear(&chains.source_next)
	for index in 0 ..< len(graph.reborrows) {
		prov_chain_reborrow(graph, index)
	}
}

// The reborrows deriving `slot`, and those taken from it, made so far.
@(private)
prov_reborrows_deriving :: proc(graph: ^Flow_Graph, slot: int) -> Prov_Reborrow_Cursor {
	first := graph.reborrow_chains.derived_first
	return {next = slot < len(first) ? first[slot] : 0, before = len(graph.reborrows)}
}

@(private)
prov_reborrows_from :: proc(graph: ^Flow_Graph, slot: int) -> Prov_Reborrow_Cursor {
	first := graph.reborrow_chains.source_first
	return {next = slot < len(first) ? first[slot] : 0, by_source = true, before = len(graph.reborrows)}
}

// The next reborrow along `cursor`'s chain, and its index in `graph.reborrows`. The
// pointer is good until the next reborrow is made.
@(private)
prov_next_reborrow :: proc(graph: ^Flow_Graph, cursor: ^Prov_Reborrow_Cursor) -> (reborrow: ^Prov_Reborrow, index: int, ok: bool) {
	if cursor.next == 0 || cursor.next > cursor.before {
		return nil, -1, false
	}
	index = cursor.next - 1
	chains := &graph.reborrow_chains
	cursor.next = cursor.by_source ? chains.source_next[index] : chains.derived_next[index]
	return &graph.reborrows[index], index, true
}

// What a destination holds of a carrier stored into it: whether it is one at all,
// and whether a copy there may write through it. `type` is the carrier's, or
// INVALID_TYPE for a destination standing for every carrier below a path
// (design.md "Minimum provenance precision"), which is as capable as any of
// those may be: lost precision removes no capability check.
Prov_Held :: struct {
	type:    Type_Id,
	carrier: bool,
	mutable: bool,
}

@(private)
prov_held_as :: proc(c: ^Compiler, type: Type_Id) -> Prov_Held {
	return {type, type_is_carrier(c, type), carrier_is_mutable(c, type)}
}

// What the place `path` names in a value's shape holds.
@(private)
prov_held_below :: proc(c: ^Compiler, path: Carrier_Path) -> Prov_Held {
	return path.truncated ? Prov_Held{INVALID_TYPE, true, path.mutable} : prov_held_as(c, path.type)
}

// What `slot` holds.
@(private)
prov_held_in :: proc(graph: ^Flow_Graph, slot: int) -> Prov_Held {
	if entry := graph.prov_slots[slot]; entry.content_truncated {
		return {INVALID_TYPE, true, entry.content_mutable}
	}
	return prov_held_as(graph.k.c, slot_carrier_type(graph, slot))
}

// What a value of `type` holds, taken as one: that carrier, or every carrier in a value
// that holds some.
@(private)
prov_held_by_value :: proc(c: ^Compiler, type: Type_Id) -> Prov_Held {
	if type == INVALID_TYPE || type_is_carrier(c, type) {
		return prov_held_as(c, type)
	}
	return {INVALID_TYPE, true, type_carries_borrow(c, type).mutable}
}

// Makes the temporary `slot` hold what `held` says.
@(private)
prov_slot_takes :: proc(graph: ^Flow_Graph, slot: int, held: Prov_Held) {
	entry := &graph.prov_slots[slot]
	if held.type != INVALID_TYPE {
		entry.content_type = held.type
	} else {
		entry.content_truncated, entry.content_mutable = true, held.mutable
	}
}

// design.md "Weakening and reborrows": a carrier stored into `into` from `slots`.
// A fresh mutable loan weakens to a read-only destination; an existing mutable
// carrier is reborrowed and suspended while `into` is live. `into` is -1 for a call
// argument, which `prov_call` gives derived slots of its own, and for storage
// written through a carrier. A `copies` destination that is named storage takes a
// copy (`prov_use_copied`); a temporary holding a read is no copy. The destination
// is given by its type, or by what it holds where it has no one type.
@(private)
prov_reborrow :: proc{prov_reborrow_as, prov_reborrow_held}

@(private)
prov_reborrow_as :: proc(graph: ^Flow_Graph, slots: []int, destination: Type_Id, into := -1, span := Span{}, copies := false) {
	prov_reborrow_held(graph, slots, prov_held_as(graph.k.c, destination), into, span, copies)
}

// Of the `sources` stored into parts of one value, each part holding as `held` says, those
// a mutable part takes where another part is read-only: what the read-only one takes them
// for settles nothing of them (`prov_reborrow`).
@(private)
prov_kept_mutable :: proc(graph: ^Flow_Graph, held: []Prov_Held, sources: [][]int) -> (kept: []int) {
	read_only := false
	for part in held {
		read_only ||= part.carrier && !part.mutable
	}
	if !read_only {
		return nil
	}
	for part, index in held {
		if part.mutable {
			kept = prov_join(graph, kept, sources[index])
		}
	}
	return
}

// Whether `slot` is one of `kept`, or stands for the same borrow (`prov_stand_in`).
@(private = "file")
prov_slot_is_kept :: proc(graph: ^Flow_Graph, slot: int, kept: []int) -> bool {
	loan := prov_slot_fresh_loan(graph, slot)
	place, is_place := graph.place_loan_of[slot]
	for other in kept {
		if other == slot || loan != NO_LOAN && prov_slot_fresh_loan(graph, other) == loan {
			return true
		}
		if at, found := graph.place_loan_of[other]; found && is_place && at == place {
			return true
		}
	}
	return false
}

@(private)
prov_reborrow_held :: proc(graph: ^Flow_Graph, slots: []int, destination: Prov_Held, into := -1, span := Span{}, copies := false, kept: []int = nil) {
	if !destination.carrier {
		return
	}
	weakens := !destination.mutable
	if copies && (into < 0 || prov_slot_is_stored(graph.prov_slots[into])) {
		prov_use_copied(graph, slots, destination, span, !weakens, into)
	}
	for slot in slots {
		entry := graph.prov_slots[slot]
		// A borrow weakened to a read-only destination is taken read-only, where that is
		// its only one.
		settles := weakens && !prov_slot_is_kept(graph, slot, kept)
		if settles {
			if at, is_snapshot := graph.place_loan_of[slot]; is_snapshot && graph.place_loans[at].borrows {
				graph.place_loans[at].mutable = false
			}
		}
		switch borrow in entry.borrow {
		case Prov_Through_Borrow:
			if settles {
				// It still reads what it borrows.
				if borrow.writes.event >= 0 {
					for index in borrow.writes.event ..< borrow.writes_end {
						graph.blocks[borrow.writes.block].prov[index].access = .Read
					}
				}
				for at in borrow.walk_reads {
					graph.blocks[at.block].prov[at.event].reads_only = true
				}
			}
			continue
		case Prov_Fresh_Borrow:
			if settles && !path_is_synchronized(graph.loans[int(borrow.loan)].path) {
				graph.loans[int(borrow.loan)].mutable = false
				if borrow.access.event >= 0 {
					access := &graph.blocks[borrow.access.block].prov[borrow.access.event]
					access.access, access.verb = .Read, ""
				}
			}
			continue
		}
		// Storing a carrier into itself, as `xs = xs[1:]`, suspends nothing. A
		// reborrow passes on to its copies and to what is taken from its elements.
		if into < 0 || into == slot {
			continue
		}
		// A copy of a lent element reborrows the stored carrier it names.
		if aliased, lent := graph.lent_aliases[slot]; lent {
			prov_reborrow(graph, aliased, destination, into, span, copies, kept)
		}
		mutable_source := prov_slot_is_mutable_carrier(graph, slot) || prov_slot_is_loaded_mutable(graph, slot)
		reborrowed := prov_slot_is_reborrow(graph, slot)
		// A read-only copy may copy a reborrow only the solve can tell of
		// (`prov_settle_pending_reborrows`).
		pending := !mutable_source && !reborrowed && prov_slot_may_come_to_reborrow(graph, slot)
		reborrowed ||= pending
		if !mutable_source && !reborrowed {
			continue
		}
		// An unnamed value read out of a mutable carrier, as `held.items`, has
		// only this destination, so it takes the destination's capability as a
		// fresh loan does.
		if settles && !prov_slot_is_stored(graph.prov_slots[slot]) {
			earlier := prov_reborrows_deriving(graph, slot)
			for reborrow in prov_next_reborrow(graph, &earlier) {
				reborrow.mutable = false
			}
		}
		// A named read-only reborrow is not itself suspended by its copies, nor
		// is a read-only carrier loaded out through a pointer, nor a temporary
		// standing for every carrier a load read, as what a call hands back
		// before its paths are told apart: each copy may be of another of them.
		passes_on := !mutable_source && (prov_slot_is_stored(entry) || prov_slot_is_loaded_read_only(graph, slot)) ||
			entry.kind == .Temporary && entry.loaded && entry.content_truncated
		prov_add_reborrow(graph, Prov_Reborrow {
			source = slot, derived = into, span = span, mutable = !weakens, passes_on = passes_on, pending = pending,
		})
	}
}

// A value holding carriers stored through carriers, as `p^ = q^` for a record of
// pointers, copies each of them (design.md "Weakening and reborrows"). Where it is
// written, each copy uses what its carrier points to, and weakens what it copies.
// Which storage the target names is known only to the solve, which links each to
// where it lands (`prov_link_landed`).
@(private)
prov_use_stored :: proc(graph: ^Flow_Graph, sources: []int, stored: Type_Id, span: Span) {
	c := graph.k.c
	if type_is_carrier(c, stored) {
		prov_reborrow(graph, sources, stored, span = span, copies = true)
		return
	}
	held, selected, kept := prov_stored_parts(graph, sources, stored)
	for part, index in held {
		prov_reborrow(graph, selected[index], part, span = span, copies = true, kept = kept)
	}
}

// What each part of a value of type `stored` holds, what it takes of `sources`, and what
// of those a mutable part does (`prov_kept_mutable`).
@(private = "file")
prov_stored_parts :: proc(graph: ^Flow_Graph, sources: []int, stored: Type_Id) -> (held: []Prov_Held, selected: [][]int, kept: []int) {
	shape := carrier_shape(graph.k.c, stored)
	held, selected = make([]Prov_Held, len(shape), graph.alloc), make([][]int, len(shape), graph.alloc)
	for path, index in shape {
		held[index], selected[index] = prov_held_below(graph.k.c, path), prov_select_content(graph, sources, stored, path.steps)
	}
	return held, selected, prov_kept_mutable(graph, held, selected)
}

// design.md "Weakening and reborrows": each carrier a store through carriers copies
// reborrows the slots the solve found it landing in, from that store on
// (`Prov_Reborrow.from_store`). An untyped caller slot takes a carrier stored alone,
// as it stands for what the storage holds whatever that is, and a slot standing
// for every carrier below its path takes each that lands there.
@(private)
prov_link_landed :: proc(graph: ^Flow_Graph, event: Prov_Event, landed: []int) {
	c := graph.k.c
	stored := event.carried
	held, selected, kept := prov_stored_parts(graph, event.sources, stored)
	for into in landed {
		entry := graph.prov_slots[into]
		type := slot_carrier_type(graph, into)
		below := entry.content_truncated && entry.kind != .Caller
		if type_is_carrier(c, stored) {
			if type == stored || below || entry.kind == .Caller && type == INVALID_TYPE {
				prov_reborrow(graph, event.sources, stored, into, event.span)
			}
			continue
		}
		for path, index in carrier_shape(c, stored) {
			if !below && (path.truncated || type != path.type || !prov_path_may_end_in(entry.path, path.steps)) {
				continue
			}
			prov_reborrow(graph, selected[index], held[index], into, event.span, kept = kept)
		}
	}
}

// Whether `slot`, of a place a store of `stored` lands along, holds a carrier it
// stores: the carrier itself, or one on a path inside it whose place the slot may be.
@(private)
prov_slot_holds_stored :: proc(c: ^Compiler, slot: Prov_Slot, stored: Type_Id) -> bool {
	if type_is_carrier(c, stored) {
		return slot.content_type == stored
	}
	for inner in carrier_shape(c, stored) {
		if !inner.truncated && inner.type == slot.content_type && prov_path_may_end_in(slot.path, inner.steps) {
			return true
		}
	}
	return false
}

// `Prov_Event.linked` for a store of `stored` through carriers: whether the solve
// links each carrier it copies to where it lands (`prov_link_landed`).
@(private)
prov_store_linked :: proc(c: ^Compiler, stored: Type_Id) -> bool {
	if type_is_carrier(c, stored) {
		return true
	}
	paths := carrier_shape(c, stored)
	if len(paths) == 0 {
		return false
	}
	for path in paths {
		if path.truncated || path.type == INVALID_TYPE {
			return false
		}
	}
	return true
}

// `Prov_Through_Borrow`
@(private)
prov_slot_is_through :: proc(graph: ^Flow_Graph, slot: int) -> bool {
	_, through := graph.prov_slots[slot].borrow.(Prov_Through_Borrow)
	return through
}

// `Prov_Fresh_Borrow`, or NO_LOAN.
@(private)
prov_slot_fresh_loan :: proc(graph: ^Flow_Graph, slot: int) -> Loan_Id {
	if fresh, is_fresh := graph.prov_slots[slot].borrow.(Prov_Fresh_Borrow); is_fresh {
		return fresh.loan
	}
	return NO_LOAN
}

// design.md "Weakening and reborrows": a mutable carrier copied out through a
// pointer, as `pp^`, reborrows each carrier the `Load` read. A read-only copy only
// extends what the carrier it was read from belongs to, settled with every link
// made (`Prov_Reborrow.pending`); one a call hands back (`prov_load_deep`) may be
// of a mutable carrier the callee weakened, which it reborrows read-only.
@(private)
prov_reborrow_loaded :: proc(graph: ^Flow_Graph, event: Prov_Event) {
	read_only := prov_slot_is_loaded_read_only(graph, event.slot)
	if !read_only && !prov_slot_is_loaded_mutable(graph, event.slot) {
		return
	}
	// Only a call's result is a deep load into a `loaded` slot (`prov_load_deep`).
	weakened := read_only && event.load == .Deep
	// Its capability is the one the copy is stored with, or none for a read. A
	// binding's copy may be stored more than once, as a traversal's is in two
	// branches of its body, and is mutable when any of those is.
	mutable := !read_only && !event.reads_only
	if taken := prov_reborrows_from(graph, event.slot); mutable && taken.next != 0 {
		mutable = false
		for reborrow in prov_next_reborrow(graph, &taken) {
			mutable ||= reborrow.mutable
		}
	}
	entry := graph.prov_slots[event.slot]
	// A call hands back a carrier it read, or one that points into what that one leads to.
	pointee := event.load == .Deep ? prov_pointee_type(graph.k.c, entry.content_type) : INVALID_TYPE
	for source in event.sources {
		if pointee != INVALID_TYPE && !prov_slot_leads_to(graph, source, pointee) {
			continue
		}
		mutable_source := prov_slot_is_mutable_carrier(graph, source) || graph.prov_slots[source].caller_mutable
		switch {
		case mutable_source && (!read_only || weakened):
			prov_add_reborrow(graph, Prov_Reborrow {
				source = source, derived = event.slot, span = event.span, mutable = mutable, passes_on = entry.viewed,
				moved = entry.moved_out, names_element = entry.names_element,
			})
		case read_only:
			prov_add_reborrow(graph, Prov_Reborrow{source = source, derived = event.slot, span = event.span, passes_on = true, pending = true})
		}
	}
}

// A read-only copy of a place that may hold a reborrow of a mutable carrier reborrows it
// too (design.md "Weakening and reborrows"): a store or a call may leave one there, or a
// definition met after the copy, over a loop's back edge. So this asks once every link is
// made: one taken from a slot that comes to reborrow a mutable carrier, directly or through
// the reborrows it derives from, extends that, and any other is gone. A copy made before
// the reborrow holds no loan of it, which the overlap check sees.
@(private)
prov_settle_pending_reborrows :: proc(graph: ^Flow_Graph) {
	// Each slot that comes to reborrow a mutable carrier, found from those that
	// reborrow one directly along the reborrows taken from it.
	reborrows_mutable := make([]bool, len(graph.prov_slots), graph.alloc)
	found := make([dynamic]int, graph.alloc)
	for reborrow in graph.reborrows {
		source := reborrow.source
		if !reborrow.pending && !reborrows_mutable[reborrow.derived] &&
		   (prov_slot_is_mutable_carrier(graph, source) || prov_slot_is_loaded_mutable(graph, source) || graph.prov_slots[source].caller_mutable) {
			reborrows_mutable[reborrow.derived] = true
			append(&found, reborrow.derived)
		}
	}
	for len(found) > 0 {
		taken := prov_reborrows_from(graph, pop(&found))
		for reborrow in prov_next_reborrow(graph, &taken) {
			reborrow.pending = false
			if !reborrows_mutable[reborrow.derived] {
				reborrows_mutable[reborrow.derived] = true
				append(&found, reborrow.derived)
			}
		}
	}
	kept := 0
	for reborrow in graph.reborrows {
		if !reborrow.pending {
			graph.reborrows[kept] = reborrow
			kept += 1
		}
	}
	if kept < len(graph.reborrows) {
		resize(&graph.reborrows, kept)
		prov_rechain_reborrows(graph)
	}
}

// Whether a read-only carrier may come to hold a reborrow of a mutable one, whatever the
// links made so far say: read out through a pointer, copied from one that may, or in a
// place something may store to.
@(private)
prov_slot_may_come_to_reborrow :: proc(graph: ^Flow_Graph, slot: int) -> bool {
	return prov_slot_is_loaded_read_only(graph, slot) || prov_slot_is_pending(graph, slot) || prov_slot_may_take_store(graph, slot)
}

// Whether a read-only carrier sits in lasting storage a store through carriers or a
// call may write. A parameter's own binding is no such place: nothing can write it.
@(private = "file")
prov_slot_may_take_store :: proc(graph: ^Flow_Graph, slot: int) -> bool {
	entry := graph.prov_slots[slot]
	sym := symbol_of(graph.k.c, entry.symbol)
	if !prov_slot_is_stored(entry) || sym == nil || sym.kind == .Parameter && sym.immutable {
		return false
	}
	return prov_type_is_read_only_carrier(graph.k.c, slot_carrier_type(graph, slot))
}

// `Prov_Reborrow.pending`
@(private)
prov_slot_is_pending :: proc(graph: ^Flow_Graph, slot: int) -> bool {
	deriving := prov_reborrows_deriving(graph, slot)
	for reborrow in prov_next_reborrow(graph, &deriving) {
		if reborrow.pending {
			return true
		}
	}
	return false
}

@(private)
prov_slot_is_loaded_read_only :: proc(graph: ^Flow_Graph, slot: int) -> bool {
	entry := graph.prov_slots[slot]
	if !entry.loaded {
		return false
	}
	// One standing for every carrier below its path is read-only where none of
	// those may be mutable.
	return entry.content_truncated ? !entry.content_mutable : prov_type_is_read_only_carrier(graph.k.c, entry.content_type)
}

@(private)
prov_type_is_read_only_carrier :: proc(c: ^Compiler, type: Type_Id) -> bool {
	return prov_type_is_view_carrier(c, type) && !carrier_is_mutable(c, type)
}

// A carrier that views storage, as a provider or an allocator handle does not.
@(private)
prov_type_is_view_carrier :: proc(c: ^Compiler, type: Type_Id) -> bool {
	return type_is_carrier(c, type) && !type_is_region_provider(c, type) && !type_is_allocator(c, type)
}

// design.md "Allocator regions and region provenance": an owner moved in, a copy
// of one passed in, and what a carrier passed in views keep the argument's
// region, which the caller substitutes; so does an allocator handle, alone or
// inside a record or an `Option(Allocator)` passed in, and what a view carrier
// inside a record passed in views.
@(private)
prov_type_keeps_argument_region :: proc(c: ^Compiler, type: Type_Id) -> bool {
	if prov_holds_allocator(c, type) || type_is_managed(c, type) || prov_type_is_view_carrier(c, type) {
		return true
	}
	for path in carrier_shape(c, type) {
		if path.truncated || prov_type_is_view_carrier(c, path.type) {
			return true
		}
	}
	return false
}

@(private)
prov_slot_is_loaded_mutable :: proc(graph: ^Flow_Graph, slot: int) -> bool {
	held := prov_held_in(graph, slot)
	return graph.prov_slots[slot].loaded && held.mutable && !type_is_region_provider(graph.k.c, held.type)
}

// A traversal of a mutable carrier reborrows it for as long as the traversal,
// or anything taken from an element, is used: the carrier is suspended, as a
// local source is by its loop loan.
@(private)
prov_reborrow_traversal :: proc(graph: ^Flow_Graph, sources: []int, span: Span, mutable: bool) -> []int {
	return prov_reborrow_each(graph, sources, span, mutable, prov_slot_is_mutable_carrier)
}

// Each slot of `sources` that `reborrowed` holds of replaced by a temporary
// reborrowing it, with `mutable` its capability.
@(private)
prov_reborrow_each :: proc(graph: ^Flow_Graph, sources: []int, span: Span, mutable: bool, reborrowed: proc(graph: ^Flow_Graph, slot: int) -> bool) -> []int {
	out := make([dynamic]int, 0, len(sources), graph.alloc)
	for slot in sources {
		append(&out, prov_reborrow_into_temp(graph, slot, span, mutable) if reborrowed(graph, slot) else slot)
	}
	return out[:]
}

// A temporary holding what `slot` holds, as a reborrow of it. It keeps the place
// `slot` stands for, so a result summary naming one field of a record argument
// selects that field's reborrow and not its siblings' (design.md "Procedure
// result contracts").
@(private)
prov_reborrow_into_temp :: proc(graph: ^Flow_Graph, slot: int, span: Span, mutable: bool) -> int {
	derived := prov_temp_slot_at(graph, slot)
	prov_def_copy(graph, derived, slot, span)
	prov_add_reborrow(graph, Prov_Reborrow{source = slot, derived = derived, span = span, mutable = mutable})
	// What is taken from a lent element reborrows the stored carrier it names, which the
	// traversal itself only read.
	existing := len(graph.reborrows)
	for aliased in graph.lent_aliases[slot] {
		prov_add_reborrow(graph, Prov_Reborrow{source = aliased, derived = derived, span = span, mutable = mutable, lent_by = slot + 1})
		deriving := prov_reborrows_deriving(graph, aliased)
		deriving.before = existing
		for traversal in prov_next_reborrow(graph, &deriving) {
			prov_add_reborrow(graph, Prov_Reborrow{source = traversal.source, derived = derived, span = span, mutable = mutable, lent_by = slot + 1})
		}
	}
	return derived
}

// A reborrow of a carrier, named or a traversal's, whose copies extend it.
@(private)
prov_slot_is_reborrow :: proc(graph: ^Flow_Graph, slot: int, mutable_only := false) -> bool {
	deriving := prov_reborrows_deriving(graph, slot)
	for reborrow in prov_next_reborrow(graph, &deriving) {
		if !reborrow.pending && (reborrow.mutable || !mutable_only) {
			return true
		}
	}
	return false
}

// A named slot, or a field of one, holding a mutable view (`^mut T`, `[]mut T`,
// `dyn mut I`); a temporary is left alone. A region provider is not one: copies
// of an allocator share it by design.
@(private)
prov_slot_is_mutable_carrier :: proc(graph: ^Flow_Graph, slot: int) -> bool {
	held := prov_held_in(graph, slot)
	return prov_slot_is_stored(graph.prov_slots[slot]) && held.mutable && !type_is_region_provider(graph.k.c, held.type)
}
