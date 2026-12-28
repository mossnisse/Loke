// design.md "Places and overlap": where in what a parameter reaches each slot's value was
// loaded from. Loans tell the storage a parameter reaches apart by how many loads lead to
// it, up to a limit past which one loan stands for every depth, and a cursor stepped in a
// loop holds the loans of all of them. A position tells more: after `t := top^.b^.b`, what
// `t^.side` points at is one load below `t^`, so it is neither `t^` nor what `t^.next`
// points at, in storage no mutable path reaches twice.
//
// A position is the loads from a root: a parameter's value, or a value nothing more is
// known of. It says where the value was when the body began, so it stays true of a value
// whatever is stored later, and a load that may read what a store left gets a root of its
// own. Only a conflict about to be reported asks (`lent_where_accessed`), so the positions of
// a body are solved then, and most bodies never need them.
package lokec

import "core:mem"
import "core:slice"

@(private = "file")
Position :: struct {
	parent: u32,
	// The first position of the chain, which has no parent.
	root:   u32,
	depth:  int,
	// The load that led here from `parent`.
	path:   []Proj_Step,
	// Any number of further loads followed it.
	deep:   bool,
	// The positions one load below this one, chained.
	child, sibling: u32,
	// A root's own: whether it is a parameter's value, which no event gives anew, and
	// the block whose entry gives it, plus one.
	fixed:  bool,
	joined: int,
}

// A slot whose value has no one known position.
@(private = "file")
NOWHERE :: u32(0)

// What a slot's value points at, and one more than the place loan it is a copy of, or 0
// for a value that was not borrowed here. A loan is of the storage such a copy points at.
@(private = "file")
Held_Position :: struct {
	at:   u32,
	loan: u32,
}

// Storage a store writes: `path` below what is at a position. A `deep` one may write
// anything reached from there.
@(private = "file")
Store_Place :: struct {
	at:   u32,
	path: []Proj_Step,
	deep: bool,
	type: Type_Id,
	met:  bool,
}

@(private)
Positions :: struct {
	solved:  bool,
	known:   [dynamic]Position,
	roots:   map[[3]int]u32,
	stores:  [dynamic]Store_Place,
	store_of: map[Prov_Event_At]int,
	// Whether a store's place turned out other than an earlier round took it for.
	moved:   bool,
	// The slots something may store to through a carrier.
	lent:    []bool,
	// Per block, the position each slot's value has on entry and exit, and the stores
	// that may have run by then.
	entry, exit:         [][]Held_Position,
	entry_ran, exit_ran: [][]u8,
	// The same before the event `cursor`.
	held:    []Held_Position,
	ran:     []u8,
	cursor:  Prov_Event_At,
}

// How the storage two values point at lies.
@(private = "file")
Relation :: enum {
	Unknown,
	Same,
	Apart,
	Above, // the first's leads to the second's
	Below,
}

@(private = "file")
position_root :: proc(positions: ^Positions, key: [3]int, fixed := false, joined := 0) -> u32 {
	if found, known := positions.roots[key]; known {
		return found
	}
	at := u32(len(positions.known))
	append(&positions.known, Position{root = at, fixed = fixed, joined = joined})
	positions.roots[key] = at
	return at
}

@(private = "file")
position_below :: proc(positions: ^Positions, parent: u32, path: []Proj_Step, deep: bool) -> u32 {
	if parent == NOWHERE || positions.known[parent].deep {
		return parent // already at any depth below
	}
	for at := positions.known[parent].child; at != 0; at = positions.known[at].sibling {
		if known := positions.known[at]; known.deep == deep && prov_same_path(known.path, path) {
			return at
		}
	}
	at := u32(len(positions.known))
	above := positions.known[parent]
	append(&positions.known, Position{
		parent = parent, root = above.root, depth = above.depth + 1, path = path, deep = deep, sibling = above.child,
	})
	positions.known[parent].child = at
	return at
}

// How what is at `a` lies to what is at `b`, and when one leads to the other, the first
// load on the way.
@(private = "file")
position_relation :: proc(positions: ^Positions, a, b: u32) -> (relation: Relation, first: []Proj_Step) {
	known := positions.known[:]
	if a == NOWHERE || b == NOWHERE || known[a].root != known[b].root {
		return .Unknown, nil
	}
	ancestor :: proc(known: []Position, at: u32, depth: int) -> u32 {
		at := at
		for known[at].depth > depth { at = known[at].parent }
		return at
	}
	shared := min(known[a].depth, known[b].depth)
	for depth in 1 ..= shared {
		left, right := known[ancestor(known, a, depth)], known[ancestor(known, b, depth)]
		if !paths_overlap(left.path, right.path) {
			return .Apart, nil
		}
		if left.deep || right.deep {
			return .Unknown, nil
		}
	}
	switch {
	case known[a].depth > shared: return .Below, known[ancestor(known, a, shared + 1)].path
	case known[b].depth > shared: return .Above, known[ancestor(known, b, shared + 1)].path
	}
	return .Same, nil
}

// Whether a load of `path` below what is at `at` may read what an earlier store left.
@(private = "file")
load_may_read_stored :: proc(state: ^Prov_Solve, at: u32, event: Prov_Event, path: []Proj_Step) -> bool {
	positions := &state.positions
	ran := set_bits(positions.ran, len(positions.stores))
	stores: for index in next_set_bit(&ran) {
		store := positions.stores[index]
		if event.load == .Place && store.type != INVALID_TYPE {
			lands := false
			for source in event.sources {
				lands ||= store_may_hold(state.k.c, store.type, slot_carrier_type(state.graph, source))
			}
			if !lands { continue }
		}
		relation, first := position_relation(positions, at, store.at)
		switch relation {
		case .Apart:
			continue stores
		case .Same:
			if !paths_overlap(path, store.path) { continue stores }
		case .Above:
			if event.load == .Place || !paths_overlap(path, first) { continue stores }
		case .Below:
			if !store.deep || !paths_overlap(store.path, first) { continue stores }
		case .Unknown:
		}
		return true
	}
	return false
}

// Whether a stored value of type `stored` may put a carrier where one of `type` is read.
@(private = "file")
store_may_hold :: proc(c: ^Compiler, stored, type: Type_Id) -> bool {
	for path in carrier_shape(c, stored) {
		if path.truncated || carrier_may_land_in(c, type, path.type) {
			return true
		}
	}
	return false
}

// The one place a load reads below what its carriers point at; false for several.
@(private = "file")
load_place :: proc(event: Prov_Event) -> (path: []Proj_Step, one: bool) {
	if event.several_places {
		return nil, false
	}
	switch len(event.load_places) {
	case 0: return event.path, true
	case 1: return event.load_places[0], true
	}
	return nil, false
}

// The position every slot of `slots` has, or none. A slot standing for a borrow's
// access holds no value.
@(private = "file")
position_of_slots :: proc(state: ^Prov_Solve, slots: []int) -> (at: Held_Position) {
	for slot in slots {
		if prov_slot_is_through(state.graph, slot) {
			continue
		}
		held := state.positions.held[slot]
		if held.at == NOWHERE || at.at != NOWHERE && at != held {
			return {}
		}
		at = held
	}
	return at
}

@(private = "file")
run_position_event :: proc(state: ^Prov_Solve, event: Prov_Event, site: Prov_Event_At) {
	graph := state.graph
	positions := &state.positions
	#partial switch event.kind {
	case .Def, .Load:
		value: Held_Position
		if event.kind == .Def {
			if event.loan == NO_LOAN {
				value = position_of_slots(state, event.sources)
			}
			if event.place_loan > 0 {
				value.loan = u32(event.place_loan)
			}
		} else if path, one := load_place(event); one && event.reads_parameter {
			at := position_of_slots(state, event.into).at
			if at != NOWHERE && !load_may_read_stored(state, at, event, path) {
				value.at = position_below(positions, at, path, event.load != .Place)
			}
		}
		// Where a pointer the caller gave twice was read does not say where it points, which
		// is where the other does (`prov_lend_twice`).
		if event.kind == .Def && slice.contains(graph.lent_twice[:], event.slot) {
			value = {}
		} else if event.kind == .Load && len(event.sources) == 1 && slice.contains(graph.lent_twice[:], event.sources[0]) {
			value.at = value.at == NOWHERE ? NOWHERE : position_root(positions, {2, event.sources[0], 0}, fixed = true)
		} else if event.kind == .Load && len(graph.lent_twice) > 0 {
			for slot in event.sources {
				if slice.contains(graph.lent_twice[:], slot) { value = {} }
			}
		}
		if !holds_one_value(graph.prov_slots[event.slot]) {
			value = {}
		} else if value.at == NOWHERE {
			// A value of its own, and no longer the one an earlier run of this gave.
			value.at = position_root(positions, {1, int(site.block), site.event})
			for &held in positions.held {
				if positions.known[held.at].root == value.at { held = {} }
			}
		}
		positions.held[event.slot] = value
	case .Publish, .Rearrange:
		if event.kind == .Publish && len(event.sources) == 0 {
			return
		}
		note_store_place(state, event, site)
		for lent, slot in positions.lent {
			if lent { positions.held[slot] = {} }
		}
		if retained, is_retained := event.store.(Prov_Store_Retained); is_retained {
			for slot in retained.places { positions.held[slot] = {} }
		}
	}
}

// Marks the store `event` as run, at the place it writes. Only a place found from a
// parameter is one place whenever it runs.
@(private = "file")
note_store_place :: proc(state: ^Prov_Solve, event: Prov_Event, site: Prov_Event_At) {
	positions := &state.positions
	index := positions.store_of[site]
	bit_mark(positions.ran, index)
	_, retained := event.store.(Prov_Store_Retained)
	place := Store_Place{type = event.carried, deep = retained || event.kind == .Rearrange, met = true}
	if len(event.into) > 0 {
		place.at = position_of_slots(state, event.into).at
	}
	if !positions.known[positions.known[place.at].root].fixed {
		place.at = NOWHERE
	}
	if !place.deep && !event.several_places {
		place.path = event.path
	}
	store := &positions.stores[index]
	if store.met {
		if store.at == place.at || store.at == NOWHERE {
			return
		}
		place.at = NOWHERE
		positions.moved = true
	}
	store^ = place
}

// What reaches `block` of its predecessors met so far. A value that differs between them
// is one of its own from here on, which the block gives anew each time it is entered.
@(private = "file")
join_positions :: proc(state: ^Prov_Solve, block: ^Flow_Block, id, visits: int, visited: []int) {
	graph := state.graph
	positions := &state.positions
	mem.zero_slice(positions.ran)
	if id == 0 {
		mem.zero_slice(positions.held)
		for entry in graph.entry_defs {
			slot := graph.prov_slots[entry.slot]
			root := graph.roots[int(graph.loans[int(entry.loan)].root)]
			if slot.kind != .Local || !holds_one_value(slot) || root.kind != .Param {
				continue
			}
			at := position_root(positions, {0, int(root.symbol), 0}, fixed = true)
			if len(slot.path) > 0 {
				at = position_below(positions, at, slot.path, false)
			}
			positions.held[entry.slot] = {at = at}
		}
		return
	}
	for predecessor in block.preds {
		bytes_or(positions.ran, positions.exit_ran[int(predecessor)])
	}
	before := positions.entry[id]
	for slot in 0 ..< state.slots {
		at: Held_Position
		same, first := true, true
		for predecessor in block.preds {
			if visited[int(predecessor)] == 0 {
				continue
			}
			held := positions.exit[int(predecessor)][slot]
			if positions.known[positions.known[held.at].root].joined == id + 1 {
				held = {} // the value an earlier entry gave
				same = false
			}
			same &&= first || held == at
			at, first = held, false
		}
		was_joined := visits > 0 && positions.known[before[slot].at].joined == id + 1
		// Past this many visits a value still changing is given up.
		if visits > 16 && at != before[slot] {
			at = {}
		} else if !same || was_joined {
			at = {}
			if entry := graph.prov_slots[slot]; entry.kind == .Local && holds_one_value(entry) {
				at.at = position_root(positions, {2, id, slot}, joined = id + 1)
			}
		}
		positions.held[slot] = at
	}
}

@(private = "file")
solve_positions :: proc(state: ^Prov_Solve) {
	graph := state.graph
	positions := &state.positions
	context.allocator = graph.alloc
	positions.solved = true
	positions.known = make([dynamic]Position)
	append(&positions.known, Position{})
	positions.roots = make(map[[3]int]u32)
	positions.stores = make([dynamic]Store_Place)
	positions.store_of = make(map[Prov_Event_At]int)
	for block, id in graph.blocks {
		for event, index in block.prov {
			if event.kind == .Publish || event.kind == .Rearrange {
				positions.store_of[{Block_Id(id), index}] = len(positions.stores)
				append(&positions.stores, Store_Place{})
			}
		}
	}
	positions.lent = make([]bool, state.slots)
	for loan in graph.loans {
		if loan.root != NO_ROOT {
			for slot in loan_own_slots(graph, loan, graph.roots[int(loan.root)]) { positions.lent[slot] = true }
		}
	}
	width := (len(positions.stores) + 7) / 8
	positions.entry = make([][]Held_Position, len(graph.blocks))
	positions.exit = make([][]Held_Position, len(graph.blocks))
	for id in 0 ..< len(graph.blocks) {
		positions.entry[id] = make([]Held_Position, state.slots)
		positions.exit[id] = make([]Held_Position, state.slots)
	}
	positions.entry_ran, positions.exit_ran = block_rows(graph, width), block_rows(graph, width)
	positions.held = make([]Held_Position, state.slots)
	positions.ran = make([]u8, width)
	visited := make([]int, len(graph.blocks))
	queue := block_queue_from_entry(graph)
	for {
		positions.moved = false
		for id in block_queue_pop(&queue) {
			block := graph.blocks[id]
			join_positions(state, block, int(id), visited[id], visited)
			copy(positions.entry[id], positions.held)
			copy(positions.entry_ran[id], positions.ran)
			for event, index in block.prov {
				run_position_event(state, event, {Block_Id(id), index})
			}
			if visited[id] > 0 && slice.equal(positions.exit[id], positions.held) && slice.equal(positions.exit_ran[id], positions.ran) {
				continue
			}
			visited[id] += 1
			copy(positions.exit[id], positions.held)
			copy(positions.exit_ran[id], positions.ran)
			block_queue_wake_all(&queue, block.succs[:])
		}
		if !positions.moved {
			break
		}
		for count, id in visited {
			if count > 0 { block_queue_wake(&queue, Block_Id(id)) }
		}
	}
	positions.cursor.block = NO_BLOCK
}

// Makes `state.positions.held` what the slots hold before the event the report is at.
@(private = "file")
positions_here :: proc(state: ^Prov_Solve) -> ^Positions {
	positions := &state.positions
	if !positions.solved {
		solve_positions(state)
	}
	at := state.reporting
	if positions.cursor.block != at.block || positions.cursor.event > at.event {
		positions.cursor = {at.block, 0}
		copy(positions.held, positions.entry[int(at.block)])
		copy(positions.ran, positions.entry_ran[int(at.block)])
	}
	block := state.graph.blocks[int(at.block)]
	for ; positions.cursor.event < at.event; positions.cursor.event += 1 {
		run_position_event(state, block.prov[positions.cursor.event], positions.cursor)
	}
	return positions
}

// Whether two storages are one, as far as positions tell.
@(private)
Same_Storage :: enum {
	No,
	Maybe,
	Yes,
}

// Whether what `carrier` points at is what place loan `loan` is of, where `holder` holds
// what was lent out of it. That is where a copy of the borrow points, and where a value
// read through it does, or on the way there, so anything below is other storage.
@(private)
lent_where_accessed :: proc(state: ^Prov_Solve, loan, carrier, holder: int) -> Same_Storage {
	positions := positions_here(state)
	lent := positions.held[holder]
	relation, _ := position_relation(positions, positions.held[carrier].at, lent.at)
	copies := lent.loan == u32(loan) + 1
	switch relation {
	case .Apart, .Below:
		return .No
	case .Above:
		return .No if copies else .Maybe
	case .Same:
		return .Yes if copies else .Maybe
	case .Unknown:
	}
	return .Maybe
}

// Whether the load `use` reads the place `holder`'s value was copied out of, where one
// slot stands for it and for what the load reads. That place is what the last load on the
// way to `holder` read, so a load of one place reads it only from right above.
@(private)
copied_where_read :: proc(state: ^Prov_Solve, use: Prov_Event, holder: int) -> Same_Storage {
	path, one := load_place(use)
	if !one || !use.reads_parameter {
		return .Maybe
	}
	positions := positions_here(state)
	copied := positions.held[holder].at
	out := Same_Storage.No
	for carrier in use.into {
		at := positions.held[carrier].at
		relation, first := position_relation(positions, at, copied)
		if relation == .Unknown || load_may_read_stored(state, at, use, path) {
			return .Maybe
		}
		if relation != .Above || !paths_overlap(path, first) {
			continue
		}
		// One load down from there, whether or not the two came the same way: a place read
		// at an index, or by a call that says less of its loads, may be the one read here.
		switch above := positions.known[copied]; {
		case use.load != .Place, above.parent == at:
			out = .Yes
		case above.depth == positions.known[at].depth + 1:
			out = max(out, Same_Storage.Maybe)
		}
	}
	return out
}
