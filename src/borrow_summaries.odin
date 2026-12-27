// What a body's provenance leaves for the summaries its callers read, collected by
// `summarize_body` in `borrow_program.odin`: the carriers a call moves among what its
// arguments hold, the `thread_local` storage it writes, the regions it leaves in what
// it may write, and what its borrows and regions may escape into.
package lokec

import "core:mem"
import "core:slice"

// design.md "Values that contain borrows": what a body may store in the storage
// a writable parameter names out of what that argument held, as `links[0] =
// links[1]` or `pair^.a = pair^.b` (`prov_call_carrier_moves`).
Carrier_Move :: struct {
	// The carriers stored there, or `any` for every one.
	types: []Moved_Carrier,
	any:   bool,
	// A mutable carrier stored there may also stay where it was read, unlike
	// one read from below the place it lands, as `list^.head = list^.head^.next`
	// (design.md "Weakening and reborrows").
	copied: bool,
	// One may be stored through a carrier the argument held, as `pack^.dest^.view =
	// pack^.src`, so in storage the argument does not name and that may outlive what
	// it held (`held_destinations`).
	through_held: bool,
	// A mutable carrier the argument leads to may be stored where another argument leads
	// (`prov_call_retention`).
	handed_on: bool,
}

// A carrier of type `into` stored, and the type of the one that held what it holds:
// `[]int` for the `^int` of `s^.p = &s^.xs[0]`, and INVALID_TYPE when it may be any.
Moved_Carrier :: struct {
	into, from: Type_Id,
}

// Whether a body stores an owner of a region it received where only its loans say
// (`prov_region_left_through`).
@(private)
graph_leaves_regions :: proc(graph: ^Flow_Graph) -> bool {
	for block in graph.blocks {
		for event in block.prov {
			if event.kind == .Region_Escape && len(event.into) > 0 {
				return true
			}
		}
	}
	return false
}

@(private)
graph_may_move_carriers :: proc(graph: ^Flow_Graph) -> bool {
	for block in graph.blocks {
		for event in block.prov {
			switch {
			case event.kind == .Publish && len(event.sources) > 0 && len(event.into) > 0, event.kind == .Rearrange:
				return true
			case event.kind == .Def && len(event.sources) > 0:
				if slot_stores_in_caller(graph, event.slot) {
					return true
				}
			}
		}
	}
	return false
}

// Whether `slot` is storage of an `inout` parameter, or what a by-value one shares with
// its caller: a store into it needs no carrier to name the caller's storage.
@(private = "file")
slot_stores_in_caller :: proc(graph: ^Flow_Graph, slot: int) -> bool {
	sym := symbol_of(graph.k.c, graph.prov_slots[slot].symbol)
	if sym == nil || sym.kind != .Parameter { return false }
	return sym.mode == .Inout || sym.mode == .Value && slot_is_shared_by_value(graph, slot)
}

// The parameter root for the caller's storage that `loan` names, which for a place a
// by-value parameter shares with its caller is not the root of its frame storage.
@(private = "file")
loan_caller_root :: proc(graph: ^Flow_Graph, loan: Prov_Loan) -> Root_Id {
	root := graph.roots[int(loan.root)]
	if root.kind == .Param || retain_kind_for_place(graph.k.c, root, loan.path) != .Caller {
		return loan.root
	}
	for own, at in graph.roots {
		if own.kind == .Param && own.symbol == root.symbol { return Root_Id(at) }
	}
	return loan.root
}

// A `Carrier_Move` a store makes into the storage parameter root `root` names.
@(private = "file")
Noted_Move :: struct {
	root: Root_Id,
	move: Carrier_Move,
}

// What one replay of a solved body leaves for its callers' summaries: with
// `leaves_borrows`, the borrows of globals it leaves in caller storage
// (`note_borrow_left`); with a `summary`, what its result may borrow
// (`merge_escape_event`); and with `moves_carriers`, the carriers it moves
// (`settle_carrier_moves`). Returns whether any of them grew.
@(private)
collect_body_summaries :: proc(
	state: ^Prov_Solve, declaration: Symbol_Id, summary: ^Result_Provenance, leaves_borrows, moves_carriers: bool,
) -> bool {
	graph := state.graph
	moves := make([dynamic]Noted_Move, graph.alloc)
	if moves_carriers {
		state.copied_types = find_copied_types(graph)
	}
	changed := false
	for block in graph.blocks {
		if !solve_enter_block(state, block) {
			continue
		}
		for event in block.prov {
			#partial switch event.kind {
			case .Retain:
				if leaves_borrows {
					changed = note_borrow_left(state, event, declaration) || changed
				}
			case .Escape:
				if summary != nil {
					changed = merge_escape_event(state, event, declaration, summary) || changed
				}
			case .Publish:
				if moves_carriers { note_published_move(state, event, &moves) }
			case .Def:
				if moves_carriers { note_inout_move(state, event, &moves) }
			case .Rearrange:
				if moves_carriers { note_rearranged_move(state, event, &moves) }
			case .Region_Escape:
				if len(event.into) > 0 {
					changed = note_region_left(state, event, declaration) || changed
				}
			}
			run_prov_event(state, event, state.reach, state.ended)
		}
	}
	// Last, as whether a copy outlasts the body takes solving the links, which settles
	// the graph's loads and stores for the checks.
	if moves_carriers {
		changed = settle_carrier_moves(state, declaration, moves[:]) || changed
	}
	return changed
}

// `Carrier_Move` of a body, read off each store that reaches its end of solving. A
// store that copies counts as one only if the copy outlasts the body, which a later
// store over the place it was read from ends, as `held := links[0]; links[0] =
// links[1]; links[1] = held;` does (`copies_outlast_body`).
@(private = "file")
settle_carrier_moves :: proc(state: ^Prov_Solve, declaration: Symbol_Id, moves: []Noted_Move) -> bool {
	graph := state.graph
	copies := false
	for noted in moves {
		copies ||= noted.move.copied
	}
	if copies {
		solve_links(state)
	}
	changed := false
	outlast := make(map[Root_Id]bool, graph.alloc)
	for noted in moves {
		move := noted.move
		if move.copied {
			if noted.root not_in outlast {
				outlast[noted.root] = copies_outlast_body(state, noted.root)
			}
			move.copied = outlast[noted.root]
		}
		changed = merge_carrier_move(graph.k.c, declaration, graph.roots[int(noted.root)].param_index, move) || changed
	}
	return changed
}

// design.md "Weakening and reborrows": whether a carrier the body copied within the
// storage parameter root `root` names may still be in two places of it when the body
// ends. A carrier read out of that storage holds a link from the slot it was read from
// until the slot holds another (`end_links_of_value`), so a copy is left only where one
// of the storage's slots holds a link from another, at an end of the body. A reordering's
// link moves the carrier, leaving none behind. A borrow through a carrier of the
// storage, as `s^.p = &mut s^.xs[0]`, is held by its place loan instead, for as long as
// that carrier still holds what it lent. With no links solved, nothing says the copy
// ended.
@(private = "file")
copies_outlast_body :: proc(state: ^Prov_Solve, root: Root_Id) -> bool {
	graph := state.graph
	if state.link_row_bytes == 0 {
		return true
	}
	storage := make([]bool, state.slots, graph.alloc)
	for loan, slots in graph.caller_slots {
		if graph.loans[int(loan)].root == root {
			for slot in slots { storage[slot] = true }
		}
	}
	for slot in root_own_slots(graph, graph.roots[int(root)]) {
		storage[slot] = true
	}
	// The links that leave a copy behind: out of the storage, and not moved.
	copies := make([]u8, state.link_row_bytes, graph.alloc)
	for link, index in graph.reborrows {
		if storage[link.source] && !link.moved {
			bit_mark(copies, index)
		}
	}
	lenders := place_loan_lenders(graph, storage)
	for block in graph.blocks {
		if len(block.succs) > 0 || block.unwind {
			continue
		}
		reach_load(state, block.reach_exit)
		for from, index in lenders {
			for holds, slot in storage {
				if holds && bit_get(reach_row(state, state.reach, slot), place_bit(state, index)) && lender_holds_too(state, from, slot) {
					return true
				}
			}
		}
		block_table_put(block.links_exit, state.links_held)
		for held, slot in state.links_held {
			if held == 0 || !storage[slot] {
				continue
			}
			for byte, at in state.link_rows.rows[held] {
				if byte & copies[at] != 0 {
					return true
				}
			}
		}
	}
	return false
}

// Per place loan that is a mutable borrow, the slots of `storage` whose carriers it was
// taken through, as the links from them to its own carriers say.
@(private = "file")
place_loan_lenders :: proc(graph: ^Flow_Graph, storage: []bool) -> [][]int {
	out := make([][]int, len(graph.place_loans), graph.alloc)
	for block in graph.blocks {
		for event in block.prov {
			if event.kind != .Def || event.place_loan == 0 {
				continue
			}
			loan := graph.place_loans[event.place_loan - 1]
			if !loan.borrows || !loan.mutable {
				continue
			}
			lenders := make([dynamic]int, 0, 2, graph.alloc)
			reached := slice.clone_to_dynamic(event.sources, graph.alloc)
			for index := 0; index < len(reached); index += 1 {
				if storage[reached[index]] {
					append_unique(&lenders, reached[index])
					continue
				}
				taken := prov_reborrows_deriving(graph, reached[index])
				for reborrow in prov_next_reborrow(graph, &taken) {
					append_unique(&reached, reborrow.source)
				}
			}
			out[event.place_loan - 1] = lenders[:]
		}
	}
	return out
}

// Whether a slot of `lenders` other than `slot` holds a loan `slot` does.
@(private = "file")
lender_holds_too :: proc(state: ^Prov_Solve, lenders: []int, slot: int) -> bool {
	for lender in lenders {
		if lender == slot {
			continue
		}
		loans := set_bits(reach_row(state, state.reach, slot), state.loans)
		for index in next_set_bit(&loans) {
			if bit_get(reach_row(state, state.reach, lender), index) {
				return true
			}
		}
	}
	return false
}

// A store through carriers moves what it stores to every loan they hold.
@(private = "file")
note_published_move :: proc(state: ^Prov_Solve, event: Prov_Event, moves: ^[dynamic]Noted_Move) {
	graph := state.graph
	types, any := carried_types(graph.k.c, event.carried, graph.alloc)
	it := slots_loans(state, event.into)
	for _, index in next_live_loan(&it) {
		loan := graph.loans[index]
		if !content_loan_may_take(graph.k.c, graph, loan, types, any) {
			continue
		}
		// Reordering copies nothing: no place is deep enough to count.
		level := event.permutes ? -1 : loan.depth + 1
		root := loan_caller_root(graph, loan)
		note_handed_on(state, moves, root, event.sources)
		note_carrier_move(state, moves, root, level, event.sources, types, any, through_held = loan.content)
	}
}

// A definition of storage a parameter shares with its caller moves what it stores there.
@(private = "file")
note_inout_move :: proc(state: ^Prov_Solve, event: Prov_Event, moves: ^[dynamic]Noted_Move) {
	graph := state.graph
	if len(event.sources) == 0 || !slot_stores_in_caller(graph, event.slot) {
		return
	}
	types, any := carried_types(graph.k.c, slot_carrier_type(graph, event.slot), graph.alloc)
	symbol := graph.prov_slots[event.slot].symbol
	for root, at in graph.roots {
		if root.kind == .Param && root.symbol == symbol {
			note_handed_on(state, moves, Root_Id(at), event.sources)
			note_carrier_move(state, moves, Root_Id(at), 0, event.sources, types, any, except = event.slot)
		}
	}
}

// A call's own moves apply to every parameter its argument's carriers name, and one
// through what the argument held to every parameter that lent both ends of it, as
// `pack := Pack{p^.dest, p^.src}` does.
@(private = "file")
note_rearranged_move :: proc(state: ^Prov_Solve, event: Prov_Event, moves: ^[dynamic]Noted_Move) {
	graph := state.graph
	types := make([dynamic]Type_Id, 0, len(event.rearranged.types), context.temp_allocator)
	for moved in event.rearranged.types { append(&types, moved.into) }
	it := slots_loans(state, event.into)
	for _, index in next_live_loan(&it) {
		loan := graph.loans[index]
		if !content_loan_may_take(graph.k.c, graph, loan, types[:], event.rearranged.any) {
			continue
		}
		if root := loan_caller_root(graph, loan); graph.roots[int(root)].kind == .Param {
			move := event.rearranged
			move.through_held ||= loan.content
			append(moves, Noted_Move{root, move})
		}
	}
	if !event.rearranged.through_held {
		return
	}
	destinations, _ := held_destinations(state, event)
	for destination in destinations {
		root := loan_caller_root(graph, graph.loans[destination])
		if graph.roots[int(root)].kind != .Param {
			continue
		}
		moved := slots_loans(state, state.rearranged[:])
		for _, index in next_live_loan(&moved) {
			if loan := graph.loans[index]; loan.root == root && loan.content {
				append(moves, Noted_Move{root, event.rearranged})
				break
			}
		}
	}
}

// A store of `sources` into the storage `into` names: of each other parameter whose mutable
// carriers they hold, `Carrier_Move.handed_on`.
@(private = "file")
note_handed_on :: proc(state: ^Prov_Solve, moves: ^[dynamic]Noted_Move, into: Root_Id, sources: []int) {
	graph := state.graph
	for source in sources {
		if graph.prov_slots[source].only_reached {
			continue
		}
		held := slots_loans(state, {source})
		for _, index in next_live_loan(&held) {
			loan := graph.loans[index]
			if loan.content && loan.root != into && graph.roots[int(loan.root)].kind == .Param && content_loan_is_mutable(graph, loan) {
				append(moves, Noted_Move{loan.root, Carrier_Move{handed_on = true}})
			}
		}
	}
}

// Whether what a parameter's content `loan` stands for may be a mutable carrier. One
// pointee path's loan says whether that path holds one; otherwise the path it is on is not
// known.
@(private = "file")
content_loan_is_mutable :: proc(graph: ^Flow_Graph, loan: Prov_Loan) -> bool {
	if loan.pointee != 0 {
		return loan.mutable
	}
	c := graph.k.c
	pointee := carrier_pointee_shape(c, symbol_of(c, graph.roots[int(loan.root)].symbol).type)
	for path in pointee {
		if path.mutable { return true }
	}
	return len(pointee) == 0 && loan.mutable
}

// A store of `types` into parameter storage at `root`, at `level` loads below
// the parameter, of what each of `sources` holds: a move when that is what the
// same parameter held, and a copy when it came from no deeper than it lands.
@(private = "file")
note_carrier_move :: proc(
	state: ^Prov_Solve, moves: ^[dynamic]Noted_Move, root: Root_Id, level: int, sources: []int, types: []Type_Id, any: bool,
	except := -1, through_held := false,
) {
	graph := state.graph
	if graph.roots[int(root)].kind != .Param {
		return
	}
	for source in sources {
		if source == except {
			continue
		}
		row := reach_row(state, state.reach, source)
		held := make([dynamic]Type_Id, 0, 2, context.temp_allocator)
		copied := false
		for loan, index in graph.loans {
			if loan.root != root || !loan.content || !bit_get(row, index) {
				continue
			}
			add_loan_holders(graph, Loan_Id(index), &held)
			// A mutable carrier stored as a read-only one is a reborrow all the same.
			copied ||= loan.depth <= level && content_loan_is_mutable(graph, loan)
		}
		if len(held) > 0 {
			append(moves, Noted_Move{root, Carrier_Move{moved_carriers(state, source, types, held[:]), any, copied, through_held, false}})
		}
	}
}

// Adds the type of each carrier that held `loan` when the call began, or
// INVALID_TYPE where they are not known. The last of a parameter's content loans
// also stands for what is below it (`prov_caller_slots`), which is nothing where
// what its carriers point at holds no carrier.
@(private = "file")
add_loan_holders :: proc(graph: ^Flow_Graph, loan: Loan_Id, held: ^[dynamic]Type_Id) {
	c := graph.k.c
	known, unknown, stands_below, holds_below := false, false, false, false
	for entry in graph.entry_defs {
		if entry.loan != loan {
			continue
		}
		type := slot_carrier_type(graph, entry.slot)
		if type != INVALID_TYPE {
			known = true
			append_unique(held, type)
			#partial switch underlying_kind(c, type) {
			case .Pointer, .Slice:
				holds_below ||= type_carries_borrow(c, prov_pointee_type(c, type)).any
			case .String_View, .CString_View:
			case:
				holds_below = true
			}
		} else if slice.contains(graph.caller_slots[loan][:], entry.slot) {
			stands_below = true
		} else {
			unknown = true
		}
	}
	if !known || unknown || stands_below && holds_below {
		append_unique(held, INVALID_TYPE)
	}
}

// Per slot, the type of the carrier its value is a copy of, as loaded, or INVALID_TYPE
// where a definition made it another way, as by borrowing through that carrier.
@(private = "file")
find_copied_types :: proc(graph: ^Flow_Graph) -> []Type_Id {
	copied := make([]Type_Id, len(graph.prov_slots), graph.alloc)
	settled := make([]bool, len(graph.prov_slots), graph.alloc)
	for entry in graph.entry_defs {
		settled[entry.slot] = true
	}
	for entry, slot in graph.prov_slots {
		if entry.loaded {
			copied[slot] = slot_carrier_type(graph, slot)
		}
	}
	// A copy takes its source's type until another definition disagrees.
	for changed := true; changed; {
		changed = false
		for block in graph.blocks {
			for event in block.prov {
				if event.kind != .Def || settled[event.slot] || graph.prov_slots[event.slot].loaded {
					continue
				}
				own := slot_carrier_type(graph, event.slot)
				agree := event.loan == NO_LOAN && event.place_loan == 0
				type := copied[event.slot]
				for source in event.sources {
					from := copied[source]
					if from == INVALID_TYPE && !settled[source] && !graph.prov_slots[source].loaded {
						continue // not known yet
					}
					agree &&= from != INVALID_TYPE && (type == INVALID_TYPE || from == type) && (own == INVALID_TYPE || own == from)
					type = from
				}
				if !agree {
					copied[event.slot], settled[event.slot], changed = INVALID_TYPE, true, true
				} else if type != copied[event.slot] {
					copied[event.slot], changed = type, true
				}
			}
		}
	}
	return copied
}

// What a store of `types` out of the slot `source` moves, of what carriers of the
// types `held` held. A slot of one carrier is stored as that one, and a copy of one
// loaded came from a carrier of its own type (`find_copied_types`).
@(private = "file")
moved_carriers :: proc(state: ^Prov_Solve, source: int, types, held: []Type_Id) -> []Moved_Carrier {
	graph := state.graph
	c := graph.k.c
	type := slot_carrier_type(graph, source)
	fitting :: proc(c: ^Compiler, types: []Type_Id, type: Type_Id) -> []Type_Id {
		out := make([dynamic]Type_Id, 0, len(types), context.temp_allocator)
		for each in types {
			if carrier_may_land_in(c, each, type) { append(&out, each) }
		}
		return out[:] if len(out) > 0 else types
	}
	from := held
	if copied := state.copied_types[source]; copied != INVALID_TYPE {
		from = slice.clone([]Type_Id{copied}, context.temp_allocator)
	}
	out := make([dynamic]Moved_Carrier, 0, len(types), graph.alloc)
	for into in fitting(c, types, type) {
		for each in from {
			append(&out, Moved_Carrier{into, each})
		}
	}
	return out[:]
}

// The carriers in a value of `type`, or `any` when they are not all known. An
// allocator and a region provider are shared by design, so moving one says
// nothing (design.md "Weakening and reborrows").
carried_types :: proc(c: ^Compiler, type: Type_Id, allocator: mem.Allocator) -> (out: []Type_Id, any: bool) {
	if type == INVALID_TYPE {
		return nil, true
	}
	list := make([dynamic]Type_Id, 0, 2, allocator)
	add :: proc(c: ^Compiler, list: ^[dynamic]Type_Id, type: Type_Id) {
		if !type_is_region_provider(c, type) && !type_is_allocator(c, type) {
			append_unique(list, type)
		}
	}
	if type_is_carrier(c, type) {
		add(c, &list, type)
		return list[:], false
	}
	for path in carrier_shape(c, type) {
		if path.truncated {
			return nil, true
		}
		add(c, &list, path.type)
	}
	return list[:], false
}

@(private = "file")
merge_carrier_move :: proc(c: ^Compiler, declaration: Symbol_Id, index: int, move: Carrier_Move) -> bool {
	if !move.any && !move.handed_on && len(move.types) == 0 {
		return false
	}
	rows, found := c.carrier_moves[declaration]
	if !found {
		rows = make([]Carrier_Move, len(symbol_of(c, declaration).param_symbols), c.semantic_allocator)
		c.carrier_moves[declaration] = rows
	}
	row := &rows[index]
	return join_carrier_move(row, move, c.semantic_allocator)
}

// Adds what `move` says to `row`; returns whether that says more now.
@(private)
join_carrier_move :: proc(row: ^Carrier_Move, move: Carrier_Move, allocator: mem.Allocator) -> bool {
	changed := move.any && !row.any || move.copied && !row.copied || move.through_held && !row.through_held || move.handed_on && !row.handed_on
	row.any ||= move.any
	row.copied ||= move.copied
	row.through_held ||= move.through_held
	row.handed_on ||= move.handed_on
	return set_join(&row.types, move.types, allocator) || changed
}

// The bodies whose summaries this one read. A callback's summary is read only
// once a callee is seen to call it, so the set may grow on a later round.
@(private)
record_summary_dependencies :: proc(c: ^Compiler, declaration: Symbol_Id, callees: []Symbol_Id) {
	// Appended, as the worklist registers only what follows those it has.
	known := c.result_summary_dependencies[declaration]
	if set_join(&known, callees, c.semantic_allocator) {
		c.result_summary_dependencies[declaration] = known
	}
}

@(private)
graph_borrows_globals :: proc(graph: ^Flow_Graph) -> bool {
	for root in graph.roots {
		if root.kind == .Thread_Local || root.forwarded || root.kind == .Static && (root.symbol != INVALID_SYMBOL || root.origin != INVALID_SYMBOL) {
			return true
		}
	}
	return false
}

// design.md "Global write effects", "Borrows crossing between tasks": each global a
// stored value borrows, or whose stored carriers it holds (`Global_Borrow_Write`), and
// each callback's stand-in it holds (`Callback_Write`), recorded for each parameter whose
// caller storage receives it: the stored place's root, or the roots of the carrier it was
// written through. A call leaves the same borrows in its argument
// (`prov_call_borrows_left`), and a task's call that hands a `thread_local` one back to
// its parent is seen at the spawn.
@(private = "file")
note_borrow_left :: proc(state: ^Prov_Solve, event: Prov_Event, declaration: Symbol_Id) -> bool {
	graph := state.graph
	c := state.k.c
	globals, forwarded := stored_global_borrows(state, event.sources)
	if len(globals) == 0 && len(forwarded) == 0 {
		return false
	}
	destinations := make([dynamic]Prov_Root, 0, 2, context.temp_allocator)
	if len(event.into) > 0 {
		it := slots_loans(state, event.into)
		for _, index in next_live_loan(&it) {
			append(&destinations, graph.roots[int(graph.loans[index].root)])
		}
	} else if event.root != NO_ROOT {
		append(&destinations, graph.roots[int(event.root)])
	}
	changed := false
	count := len(symbol_of(c, declaration).param_symbols)
	for root in destinations {
		if root.kind != .Param || root.param_index >= count {
			continue
		}
		for global in globals {
			write := Global_Borrow_Write{param = root.param_index, lent = global}
			changed = add_unique(c, &c.global_borrow_writes, declaration, write) || changed
		}
		for stand_in in forwarded {
			write := Callback_Write{callback = stand_in.param_index, argument = stand_in.argument, into = root.param_index}
			changed = add_unique(c, &c.callback_writes, declaration, write) || changed
		}
	}
	return changed
}

// Adds `value` to `table`'s set for `declaration`; returns whether it grew.
@(private = "file")
add_unique :: proc(c: ^Compiler, table: ^map[Symbol_Id][]$T, declaration: Symbol_Id, value: T) -> bool {
	known := table[declaration]
	if !set_add(&known, value, c.semantic_allocator) {
		return false
	}
	table[declaration] = known
	return true
}

// The globals that what a store's sources hold borrows, and each callback's stand-in.
@(private = "file")
stored_global_borrows :: proc(state: ^Prov_Solve, sources: []int) -> (globals: []Lent_Global, forwarded: []Prov_Root) {
	graph := state.graph
	found := make([dynamic]Lent_Global, 0, 2, context.temp_allocator)
	out := make([dynamic]Prov_Root, 0, 2, context.temp_allocator)
	it := slots_loans(state, sources)
	for _, index in next_live_loan(&it) {
		loan := graph.loans[index]
		root := graph.roots[int(loan.root)]
		switch {
		case root.forwarded:
			append(&out, root)
		case root.kind != .Static && root.kind != .Thread_Local:
		case root.symbol != INVALID_SYMBOL:
			append_unique(&found, Lent_Global{global = root.symbol, mutable = loan.mutable})
		case root.origin != INVALID_SYMBOL:
			append_unique(&found, Lent_Global{global = root.origin, contents = root.kind == .Static, mutable = loan.mutable})
		}
	}
	return found[:], out[:]
}

param_writes_caller :: proc(c: ^Compiler, param: ^Symbol) -> bool {
	return param != nil && (param.mode == .Inout || carrier_is_mutable(c, param.type) || prov_type_reaches_mutable(c, param.type) ||
	       param.mode == .Value && value_lends_synchronized(c, param.type, owners = true))
}

@(private)
proc_may_write_owners :: proc(c: ^Compiler, sym: ^Symbol) -> bool {
	for id in sym.param_symbols {
		if param_writes_caller(c, symbol_of(c, id)) {
			return true
		}
	}
	return false
}

// What a body leaves in each argument it may write: the regions, those backing
// owners rather than allocator handles, and the same by path, to which a call
// resolves what stays within one argument.
Written_Summary :: struct {
	regions: []Region_Set,
	owners:  []Region_Set,
	content: [][]Prov_Region_Content,
}

// design.md "Allocator regions and region provenance": the regions of owners a
// body leaves in each argument it may write, read off its flow-insensitive
// region facts. A region local to the body is its own error there.
@(private)
collect_written_regions :: proc(c: ^Compiler, graph: ^Flow_Graph, declaration: Symbol_Id, sym: ^Symbol) -> bool {
	summary := written_summary_of(c, declaration, len(sym.param_symbols))
	changed := false
	for id, index in sym.param_symbols {
		if !param_writes_caller(c, symbol_of(c, id)) {
			continue
		}
		// The whole-argument unions join the path-indexed row; there a copy
		// within the argument stands for the whole argument, and only what is
		// not an allocator handle backs an owner.
		content := prov_written_parameter_content(graph, id, index)
		for entry in content {
			region := entry.region
			if from, copied := entry.from.?; copied {
				// Moving what any element holds to any element leaves the argument
				// nothing it did not hold, so only its row says so.
				if prov_same_path(from.path, entry.path) {
					continue
				}
				// A carrier copied within the argument leads below what it names.
				region = {}
				if type_carries_borrow(c, prov_parameter_type_at(c, symbol_of(c, id), from.path)).any {
					region_add_loaded_param(&region, index)
				} else {
					region_add_param(&region, index)
				}
			}
			changed = region_merge(&summary.regions[index], region) || changed
			if !entry.handle {
				changed = region_merge(&summary.owners[index], region) || changed
			}
		}
		changed = merge_written_content(c, &summary.content[index], content) || changed
	}
	return changed
}

// The summary of `declaration`, of `count` parameters, made empty where there is none.
@(private = "file")
written_summary_of :: proc(c: ^Compiler, declaration: Symbol_Id, count: int) -> Written_Summary {
	summary, found := c.written_summaries[declaration]
	if !found {
		summary = Written_Summary{
			regions = make([]Region_Set, count, c.semantic_allocator),
			owners  = make([]Region_Set, count, c.semantic_allocator),
			content = make([][]Prov_Region_Content, count, c.semantic_allocator),
		}
		c.written_summaries[declaration] = summary
	}
	return summary
}

// An owner stored through carriers the facts could not place (`prov_region_left_through`)
// is in what each parameter those carriers may borrow leads to, at no known path.
@(private = "file")
note_region_left :: proc(state: ^Prov_Solve, event: Prov_Event, declaration: Symbol_Id) -> bool {
	c := state.k.c
	count := len(symbol_of(c, declaration).param_symbols)
	changed := false
	it := slots_loans(state, event.into)
	for _, index in next_live_loan(&it) {
		root := state.graph.roots[int(state.graph.loans[index].root)]
		at := root.kind == .Param ? root.param_index : -1
		// A by-value parameter is a local, which shares what it owns with the caller.
		if sym := symbol_of(c, root.symbol); root.kind == .Local && sym != nil && sym.kind == .Parameter && param_writes_caller(c, sym) {
			at = int(sym.index)
		}
		if at < 0 || at >= count {
			continue
		}
		summary := written_summary_of(c, declaration, count)
		changed = region_merge(&summary.regions[at], event.region) || changed
		changed = region_merge(&summary.owners[at], event.region) || changed
		changed = merge_written_content(c, &summary.content[at], {{region = event.region}}) || changed
		c.written_summaries[declaration] = summary
	}
	return changed
}

// Merges a body's path-indexed content into a parameter's summary row. A
// region reaching a new path is growth even when the row's union is unchanged.
// Paths stop at the written-alias depth, as a recursive call can lengthen them
// on every round; a cut entry reaches every path below it, and an entry covered
// by one already there adds only its region (`prov_region_content_covers`).
@(private = "file")
merge_written_content :: proc(c: ^Compiler, row: ^[]Prov_Region_Content, from: []Prov_Region_Content) -> bool {
	changed := false
	// A new entry goes to `grown`, made once with room for all of `from`.
	grown: [dynamic]Prov_Region_Content
	index := make(Fact_Index, c.analysis_allocator)
	for entry in from {
		entry := entry
		if len(entry.path) > WRITTEN_ALIAS_DEPTH {
			entry.path, entry.own = entry.path[:WRITTEN_ALIAS_DEPTH], false
		}
		if from, copied := entry.from.?; copied && len(from.path) > WRITTEN_ALIAS_DEPTH {
			entry.from = Prov_Region_Source{from.path[:WRITTEN_ALIAS_DEPTH], .All}
		}
		rows := grown != nil ? grown[:] : row^
		if at := find_fact(&index, 0, rows, entry, hash_region_content, prov_region_content_covers); at < len(rows) {
			changed = region_merge(&rows[at].region, entry.region) || changed
			continue
		}
		if grown == nil {
			grown = make([dynamic]Prov_Region_Content, 0, len(row^) + len(from), c.semantic_allocator)
			append(&grown, ..row^)
		}
		append(&grown, prov_clone_region_content(entry, entry.region, c.semantic_allocator))
		changed = true
	}
	if grown != nil {
		row^ = grown[:]
	}
	return changed
}

// Every loan that can reach a `return` becomes a possibility in the summary.
@(private = "file")
merge_escape_event :: proc(state: ^Prov_Solve, event: Prov_Event, declaration: Symbol_Id, into: ^Result_Provenance) -> bool {
	graph := state.graph
	changed := region_merge(&into.region, event.region)
	for escaped in event.region_content {
		for &content in into.region_content {
			if prov_same_path(content.path, escaped.path) {
				changed = region_merge(&content.region, escaped.region) || changed
			}
		}
	}
	for source in event.sources {
		slot := graph.prov_slots[source]
		changed = merge_precision(&into.precision, state.precision[source]) || changed
		row := reach_row(state, state.reach, source)
		for &content in into.content {
			if slot.content_shape == into.content_type && !paths_overlap(slot.path, content.path.steps) {
				continue
			}
			changed = merge_precision(&content.dependencies.precision, state.precision[source]) || changed
			loans := set_bits(row, state.loans)
			for index in next_set_bit(&loans) {
				if !graph.roots[int(graph.loans[index].root)].forwarded {
					changed = merge_loan_provenance(state, &content.dependencies, index) || changed
				}
			}
		}
		loans := set_bits(row, state.loans)
		for index in next_set_bit(&loans) {
			// What a callback leaves is the caller's to name.
			if stand_in := graph.roots[int(graph.loans[index].root)]; stand_in.forwarded {
				read := Callback_Read{callback = stand_in.param_index, argument = stand_in.argument}
				changed = add_unique(state.k.c, &state.k.c.callback_result_reads, declaration, read) || changed
				continue
			}
			changed = merge_loan_provenance(state, &into.dependencies, index) || changed
		}
	}
	return changed
}

@(private)
merge_loan_provenance :: proc(state: ^Prov_Solve, into: ^Result_Dependencies, index: int) -> bool {
	loan := state.graph.loans[index]
	root := state.graph.roots[int(loan.root)]
	// The loans of what a pattern bound come with a borrow of the binding, and say where
	// it is of.
	if root_names_source(state.graph, root) {
		return false
	}
	one := Result_Dependencies{}
	switch root.kind {
	case .Param:
		if loan.depth > 0 && root.param_index < len(into.param_loads) {
			bit := u8(1) << u8(loan.depth - 1)
			changed := into.param_loads[root.param_index] & bit == 0
			changed = merge_param_load_paths(state, into, root, loan) || changed
			into.param_loads[root.param_index] |= bit
			return changed
		}
		if root.param_index >= 0 && root.param_index < len(into.params) {
			changed := merge_param_paths(state, into, root, loan)
			if !into.params[root.param_index] {
				into.params[root.param_index] = true
				changed = true
			}
			return changed
		}
		one.unknown = true
	case .Static, .Thread_Local:
		if root.symbol != INVALID_SYMBOL {
			one.globals = []Symbol_Id{root.symbol}
		} else if root.origin != INVALID_SYMBOL {
			one.contents = []Symbol_Id{root.origin}
		} else if root.kind == .Static {
			one.static = true
		} else {
			one.thread = true
		}
	case .Materialized:
		one.static = true
	case .Local, .Slice_Literal, .Temporary, .Provider:
		one.local = true
	case .Unknown:
		one.unknown = true
	}
	return merge_provenance(into, one, state.k.c.semantic_allocator)
}

// Narrows a parameter dependency to the shape paths the loan overlaps, so a
// caller substitutes only those fields. Nil means the whole parameter.
@(private)
merge_param_paths :: proc(
	state: ^Prov_Solve,
	into: ^Result_Dependencies,
	root: Prov_Root,
	loan: Prov_Loan,
) -> bool {
	index := root.param_index
	if index >= len(into.param_paths) {
		return false
	}
	sym := symbol_of(state.k.c, root.symbol)
	shape: []Carrier_Path
	if sym != nil && !type_is_carrier(state.k.c, sym.type) {
		shape = carrier_shape(state.k.c, sym.type)
	}
	if len(shape) == 0 {
		changed := len(into.param_paths[index]) > 0
		into.param_paths[index] = nil
		return changed
	}
	if into.param_paths[index] == nil && into.params[index] {
		return false // already widened to the whole parameter
	}
	if into.param_paths[index] == nil {
		into.param_paths[index] = make([]bool, len(shape), state.k.c.semantic_allocator)
	}
	loan_path := slice.clone(loan.path, state.graph.alloc)
	widen_summary_map_path(state.k.c, sym.type, loan_path)
	changed := merge_precision(&into.precision, path_precision(loan_path))
	// A borrow of the parameter's own storage, as `self.items[:]`, is none of the
	// carriers it holds, though some may be in what is borrowed: depend on all of it.
	matched := false
	for path, position in loan.content ? shape : nil {
		if !paths_overlap(path.steps, loan_path) {
			continue
		}
		matched = true
		if !into.param_paths[index][position] {
			into.param_paths[index][position] = true
			changed = true
		}
	}
	if !matched {
		into.param_paths[index] = nil
		return true
	}
	return changed
}

// Narrows a load dependency to the path the loan's loads start along
// (`param_load_shape`), and below it to the path its last goes along where the loan says
// (`Prov_Loan.last`), so a caller loads only through those fields. Nil means every
// path. Runs before the load's bit is set, which is how a first narrowing tells
// itself apart from a dependency already widened to the whole pointee.
@(private = "file")
merge_param_load_paths :: proc(
	state: ^Prov_Solve,
	into: ^Result_Dependencies,
	root: Prov_Root,
	loan: Prov_Loan,
) -> bool {
	index := root.param_index
	if index >= len(into.param_load_paths) {
		return false
	}
	c := state.k.c
	fresh := into.param_loads[index] & (u8(1) << u8(loan.depth - 1)) == 0
	sym := symbol_of(c, root.symbol)
	pointee: []Carrier_Path
	held := 0
	if sym != nil {
		pointee, held = param_load_shape(c, sym.type)
	}
	paths := load_paths_at(into, index, loan.depth, c.semantic_allocator)
	// The path the loads start along: the loan's, or the one there is.
	along := -1
	switch {
	case loan.pointee > 0 && loan.pointee <= len(pointee):
		along = loan.pointee - 1
	case loan.pointee == 0 && len(pointee) == 1:
		along = 0
	}
	// Whether a loan went along it before, read before `first` takes this one in.
	seen := !fresh && along >= 0 && load_goes_along(paths.first, along)
	changed := narrow_path_row(&paths.first, loan.pointee, len(pointee), fresh, c.semantic_allocator)
	if along < 0 || (!fresh && paths.last == nil) {
		// Along any of several paths, or already below every path.
		if paths.last == nil {
			return changed
		}
		paths.last = nil
		return true
	}
	if paths.last == nil {
		paths.last = make([][]bool, len(pointee), c.semantic_allocator)
	}
	count := len(last_load_shape(c, pointee[along], loan.depth + held))
	return narrow_path_row(&paths.last[along], loan.last, count, !seen, c.semantic_allocator) || changed
}

// Marks path `position` (plus one) of `count` in `row`, or widens the row to
// every path when `position` names none. `fresh` says nothing has been marked yet,
// as a nil row is also one widened already.
@(private = "file")
narrow_path_row :: proc(row: ^[]bool, position, count: int, fresh: bool, allocator: mem.Allocator) -> bool {
	if position == 0 || position > count {
		if row^ == nil {
			return false
		}
		row^ = nil
		return true
	}
	if row^ == nil {
		if !fresh {
			return false // already widened to every path
		}
		row^ = make([]bool, count, allocator)
	}
	if row[position - 1] {
		return false
	}
	row[position - 1] = true
	return true
}
