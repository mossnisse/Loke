// Local liveness: where each local is live, moved, or dropped, and its cleanup slots.
// The special forms that move and drop are checked in `ownership_forms.odin`.
package lokec

import "core:fmt"
import "core:slice"

// ------------------------------------------------------------- liveness --

// Where a local sits at one program point. The join of two different states is
// `Conditional`, which is exactly design.md's "conditionally live".
Liveness :: enum u8 {
	Dead,
	Live,
	Conditional,
}

@(private = "file")
join :: proc(a, b: Liveness) -> Liveness {
	return a == b ? a : .Conditional
}

// What one path leaves in a local: a value, none yet, or none since a `move`, a
// `drop`, or a cleanup ended the last one.
Path_State :: enum u8 {
	Unwritten,
	Live,
	Ended,
}

// What the paths reaching one program point leave in a local. The join is the
// union, so a dead local still knows whether a path ended a value.
Path_States :: bit_set[Path_State; u8]

@(private = "file")
liveness :: proc(paths: Path_States) -> Liveness {
	if .Live not_in paths {
		return .Dead
	}
	return paths == {.Live} ? .Live : .Conditional
}

// One concrete body's answer, run after checking so every node carries its type
// and every `defer` already has its slot. `held` is how many copy reports were
// held before this body.
analyze_ownership :: proc(k: ^Checker, literal: ^Expr_Proc, held: int) {
	if graph := build_flow_graph(k, literal); graph != nil {
		settle_last_uses(graph)
		owners := managed_slots(k, graph)
		solve_liveness(k, graph, owners)
		assign_cleanup_slots(k, graph, owners)
	}
	flush_held_copy_reports(k, held)
	// A nested literal is checked, and analysed, before the body containing it
	// reaches here, so one reserved arena reset per body is enough.
	free_all(k.c.analysis_allocator)
}

// The tracked slots of managed locals, in tracking order: the owners a panic or
// a region's end may find live, and the locals with a cleanup.
@(private = "file")
managed_slots :: proc(k: ^Checker, graph: ^Flow_Graph) -> []int {
	owners := make([dynamic]int, 0, len(graph.tracked), graph.alloc)
	for local, slot in graph.tracked {
		if sym := symbol_of(k.c, local.symbol); sym != nil && type_is_managed(k.c, sym.type) {
			append(&owners, slot)
		}
	}
	return owners[:]
}

// Forward dataflow to a fixed point. The lattice has three points and the graph
// is finite, so the worklist terminates; a block is re-queued only when one of
// its predecessors produced a new exit state.
@(private = "file")
solve_liveness :: proc(k: ^Checker, graph: ^Flow_Graph, owners: []int) {
	tracked := len(graph.tracked)
	if tracked == 0 {
		return
	}
	for block in graph.blocks {
		block.entry_state = make([]Path_States, tracked, graph.alloc)
		block.exit_state = make([]Path_States, tracked, graph.alloc)
		block.visited = false
	}

	queue := block_queue_from_entry(graph)
	state := make([]Path_States, tracked, graph.alloc)
	for id in block_queue_pop(&queue) {
		block := graph.blocks[id]
		if id == 0 {
			// An ordinary parameter is a borrow and a local is dead until its
			// declaration completes; a `move` parameter arrives owned.
			for slot in 0 ..< tracked {
				state[slot] = graph.tracked[slot].live_on_entry ? {.Live} : {.Unwritten}
			}
		} else {
			first := true
			for predecessor in block.preds {
				source := graph.blocks[predecessor]
				if !source.visited {
					continue
				}
				for slot in 0 ..< tracked {
					state[slot] = first ? source.exit_state[slot] : state[slot] + source.exit_state[slot]
				}
				first = false
			}
		}
		if slot, dropping := block.dropping.?; dropping && liveness(state[slot]) == .Dead {
			continue // no hook runs, so none panics
		}
		copy(block.entry_state, state)
		for event in block.events {
			run_event(event, state)
		}
		if block.visited && slice.equal(block.exit_state, state) {
			continue
		}
		copy(block.exit_state, state)
		block.visited = true
		block_queue_wake_all(&queue, block.succs[:])
	}

	// A second walk with the fixed point in hand: this is where the events that
	// need an answer — a use, a cleanup point — read their state.
	assigned := make(map[Assigned_Destination]bool, allocator = graph.alloc)
	reported := make(map[Flow_Point]bool, allocator = graph.alloc)
	// A mistake a normal path makes is reported there, not on a panic's.
	for unwinding in ([2]bool{false, true}) {
		for block, id in graph.blocks {
			if !block.visited || block.unwind != unwinding {
				continue
			}
			copy(state, block.entry_state)
			report_events(k, graph, Block_Id(id), state, owners, &assigned, &reported)
		}
	}
}

// One destination of an assignment node, which a `defer` expands at each exit.
@(private = "file")
Assigned_Destination :: struct {
	assign: ^Stmt_Assign,
	target: int,
}

@(private = "file")
run_event :: proc(event: Flow_Event, state: []Path_States) {
	#partial switch event.kind {
	case .Init, .Assign, .Spawn_Result:
		state[event.slot] = {.Live}
	case .Kill, .Cleanup:
		state[event.slot] = {.Ended}
	case .Declare:
		state[event.slot] = {.Unwritten}
	}
}

// The diagnostics and the cleanup obligations, with the solved entry state.
@(private = "file")
report_events :: proc(
	k: ^Checker, graph: ^Flow_Graph, id: Block_Id, state: []Path_States, owners: []int,
	assigned: ^map[Assigned_Destination]bool, reported: ^map[Flow_Point]bool,
) {
	block := graph.blocks[id]
	for event, index in block.events {
		#partial switch event.kind {
		case .Reset_Point:
			record_reset_liveness(k, graph, event, state, owners)
		case .Panic_Point:
			for slot in owners {
				graph.tracked[slot].live_at_panic ||= liveness(state[slot]) != .Dead
			}
		case .Kill:
			if liveness(state[event.slot]) != .Live {
				report_not_live(k, graph, {id, index}, state[event.slot], reported)
			}
		case .Use:
			// `x: T = ---` asserts that something else fills the storage, so an
			// ordinary read, borrow, or address of it is accepted (design.md
			// "Built-in values") until a `move` or a `drop` may have ended what it
			// holds. Those are `.Kill`, which needs it live.
			local := graph.tracked[event.slot]
			if liveness(state[event.slot]) != .Live && (!local.unchecked || .Ended in state[event.slot]) {
				report_not_live(k, graph, {id, index}, state[event.slot], reported)
			}
		case .Assign:
			record_destination_state(graph, event, liveness(state[event.slot]), assigned)
		case .Cleanup:
			// A deferred assignment may have revived what no panic point finds live.
			graph.tracked[event.slot].live_at_panic ||= event.unwinding && liveness(state[event.slot]) != .Dead
		}
		// An unwind's deferred statements read what they name, which must be live
		// as it must be on any exit, and a deferred assignment drops what it
		// finds: both are checked above. What the panic left behind is no cleanup
		// point. What a deferred statement declares is its own: it starts and ends
		// in the statement, which may have no other expansion to count its cleanup.
		if !block.unwind || event.kind == .Cleanup && !event.unwinding {
			report_normal_event(k, graph, id, event, state)
		}
		run_event(event, state)
	}
}

// design.md: assignment drops the destination's previous value, so what the
// emitter needs here is the state on the way in, not on the way out. A deferred
// assignment's expansions share one node, unwinding ones included, so the state
// it keeps is the join of every expansion's, and a disagreement needs the
// runtime flag.
@(private = "file")
record_destination_state :: proc(
	graph: ^Flow_Graph, event: Flow_Event, state: Liveness, assigned: ^map[Assigned_Destination]bool,
) {
	destination_state := state
	// Only a plain assignment drops what it replaces, and a destination never
	// recorded is read as live, so the states are allocated by the first one.
	if s := event.assign; s != nil && s.op == .Assign && event.target < len(s.lhs) {
		if s.destination_live == nil {
			s.destination_live = make([]Liveness, len(s.lhs), graph.k.c.semantic_allocator)
			for &live in s.destination_live {
				live = .Live
			}
		}
		key := Assigned_Destination{s, event.target}
		recorded := &s.destination_live[event.target]
		if key in assigned {
			destination_state = join(recorded^, destination_state)
		}
		recorded^ = destination_state
		assigned[key] = true
	}
	if destination_state == .Conditional {
		graph.tracked[event.slot].conditional_assign = true
	}
}

// What only a normal path's event reports or counts.
@(private = "file")
report_normal_event :: proc(k: ^Checker, graph: ^Flow_Graph, id: Block_Id, event: Flow_Event, state: []Path_States) {
	#partial switch event.kind {
	case .Spawn_Result:
		// design.md "Spawn statements": neither a live value nor another
		// task's result is replaced.
		if live := liveness(state[event.slot]); live != .Dead {
			reason := live == .Conditional ? "it holds a value, or another task's result, on some of the paths that reach this point" :
				"it already holds a value, or another task's result"
			errorf(k.c, event.span, "L0728", "`%s` cannot take a task's result here: %s", event.name, reason)
			if sym := symbol_of(k.c, graph.tracked[event.slot].symbol); sym != nil && sym.type != INVALID_TYPE && !block_reaches(graph, id, id) {
				add_notef(k.c, sym.span, "a task gives its result to a local declared without a value, as `%s: %s;`", event.name, type_name(k.c, sym.type))
			}
		}
	case .Cleanup:
		// Every cleanup point of one local votes: any disagreement between
		// them, or a conditional state at one of them, makes the drop
		// conditional and gives the slot a runtime flag.
		local := &graph.tracked[event.slot]
		switch liveness(state[event.slot]) {
		case .Live:
			local.live_exit = true
		case .Dead:
			local.dead_exit = true
		case .Conditional:
			local.live_exit, local.dead_exit = true, true
		}
	}
}

// Only `.Dead` unblocks a reset (design.md "Allocators"): a conditionally live
// owner may still need cleanup on one path. In the compilation arena, since the
// reset check runs later, over a different graph. A point keyed by a symbol asks
// whether that symbol is dead, and only one ending a region who else is live.
@(private = "file")
record_reset_liveness :: proc(k: ^Checker, graph: ^Flow_Graph, event: Flow_Event, state: []Path_States, owners: []int) {
	live := Reset_Liveness{reached = true}
	if slot, tracked := graph.by_symbol[event.reset.symbol]; tracked {
		live.dead = liveness(state[slot]) == .Dead
	}
	if event.reset.symbol == INVALID_SYMBOL || provider_local(k.c, event.reset.symbol) {
		live_owners := make([dynamic]Symbol_Id, 0, len(owners), k.c.semantic_allocator)
		for slot in owners {
			if liveness(state[slot]) != .Dead {
				append(&live_owners, graph.tracked[slot].symbol)
			}
		}
		live.owners = live_owners[:]
	}
	table := event.call != nil ? &k.c.reset_dead : &k.c.cleanup_reset_dead
	// Two exits may unwind through one point, which is dead only if it is on both.
	if earlier := table[event.reset]; earlier.reached {
		live.dead &&= earlier.dead
		owners := make([dynamic]Symbol_Id, 0, len(live.owners) + len(earlier.owners), k.c.semantic_allocator)
		append(&owners, ..earlier.owners)
		for owner in live.owners {
			append_unique(&owners, owner)
		}
		live.owners = owners[:]
	}
	table[event.reset] = live
}

// One event of a body's graph.
@(private = "file")
Flow_Point :: struct {
	block: Block_Id,
	event: int,
}

// The events that ended the value of the local at `at` on the paths reaching it, the
// nearest on each: the moves and drops a diagnostic there names.
@(private = "file")
value_ended_at :: proc(graph: ^Flow_Graph, at: Flow_Point) -> []Flow_Point {
	slot := graph.blocks[at.block].events[at.event].slot
	found := make([dynamic]Flow_Point, 0, 4, graph.alloc)
	walked := make([]bool, len(graph.blocks), graph.alloc)
	pending := make([dynamic]Flow_Point, 0, 8, graph.alloc)
	append(&pending, at)
	next: for len(pending) > 0 {
		from := pop(&pending)
		block := graph.blocks[from.block]
		#reverse for event, index in block.events[:from.event] {
			if event.slot != slot {
				continue
			}
			#partial switch event.kind {
			case .Kill:
				append(&found, Flow_Point{from.block, index})
				continue next
			case .Init, .Assign, .Spawn_Result, .Declare, .Cleanup:
				continue next
			}
		}
		for before in block.preds {
			if !walked[before] && graph.blocks[before].visited {
				walked[before] = true
				append(&pending, Flow_Point{before, len(graph.blocks[before].events)})
			}
		}
	}
	slice.sort_by(found[:], proc(a, b: Flow_Point) -> bool { return a.block < b.block || a.block == b.block && a.event < b.event })
	return found[:]
}

// Whether control goes on from the end of block `from` to `to`, as it does from one in
// a loop to itself.
block_reaches :: proc(graph: ^Flow_Graph, from, to: Block_Id) -> bool {
	walked := make([]bool, len(graph.blocks), graph.alloc)
	pending := make([dynamic]Block_Id, 0, 8, graph.alloc)
	append(&pending, from)
	for len(pending) > 0 {
		for after in graph.blocks[pop(&pending)].succs {
			if after == to {
				return true
			}
			if !walked[after] {
				walked[after] = true
				append(&pending, after)
			}
		}
	}
	return false
}

// A local used at `at` where some path leaves it no value. Uses after one move, or of
// one local never given a value, are one mistake and reported once.
@(private = "file")
report_not_live :: proc(k: ^Checker, graph: ^Flow_Graph, at: Flow_Point, paths: Path_States, reported: ^map[Flow_Point]bool) {
	block := graph.blocks[at.block]
	event := block.events[at.event]
	local := &graph.tracked[event.slot]
	sym := symbol_of(k.c, local.symbol)
	// One whose type was rejected has been reported at its declaration.
	if sym != nil && sym.type == INVALID_TYPE && any_error_reported(k.c) {
		return
	}
	if .Ended not_in paths {
		if local.unwritten_reported {
			return
		}
		local.unwritten_reported = true
	}
	ends := value_ended_at(graph, at) if .Ended in paths else nil
	moved, dropped, repeats := false, false, len(ends) > 0
	for end in ends {
		if graph.blocks[end.block].events[end.event].verb == "dropped" { dropped = true } else { moved = true }
		repeats &&= reported[end]
	}
	if repeats {
		return
	}
	for end in ends { reported[end] = true }

	action := event.verb == "" ? "used" : event.verb
	ended := moved && dropped ? "moved or dropped" : moved ? "moved" : dropped ? "dropped" : "moved, dropped, or released"
	// design.md "Variable declarations": a local starts dead, so one no path
	// assigns holds no value rather than having lost one.
	reason: string
	switch paths {
	case {.Ended}:
		reason = fmt.tprintf("it has already been %s", ended)
	case {.Live, .Ended}:
		reason = fmt.tprintf("it has already been %s on some of the paths that reach this point", ended)
	case {.Live, .Unwritten}:
		reason = "it has no value yet on some of the paths that reach this point"
	case {.Unwritten}:
		reason = "it has no value yet"
	case:
		reason = fmt.tprintf("it has no value yet on some of the paths that reach this point, and has been %s on others", ended)
	}
	errorf(k.c, event.span, "L0500", "`%s` cannot be %s here: %s", event.name, action, reason)
	if .Unwritten in paths && sym != nil && sym.type != INVALID_TYPE && type_has_zero(k.c, sym.type) {
		add_notef(k.c, sym.span, "`%s` is declared here without one; %s starts it as the zero value", event.name, "`= {}`")
	}
	// A deferred statement has an event at each exit it runs at.
	noted := make([dynamic]Span, 0, len(ends), graph.alloc)
	for end in ends {
		span := graph.blocks[end.block].events[end.event].span
		if !slice.contains(noted[:], span) {
			append(&noted, span)
			note_value_ended(k, graph, at, end)
		}
	}
	if block.unwind {
		add_notef(k.c, block.unwind_at, "a panic in this statement runs the deferred statement")
	}
}

// Where the value used at `at` went, and what to write there to keep it.
@(private = "file")
note_value_ended :: proc(k: ^Checker, graph: ^Flow_Graph, at, end: Flow_Point) {
	use := graph.blocks[at.block].events[at.event]
	ending := graph.blocks[end.block].events[end.event]
	sym := symbol_of(k.c, graph.tracked[use.slot].symbol)
	// design.md "Returned constructions": a move the program did not write needs
	// saying where it came from.
	if sym != nil && sym.returned_at == ending.span {
		add_notef(
			k.c, ending.span,
			"this `return` transfers `%s` into its result before deferred statements run; write `%s.clone()` to return a copy",
			use.name, use.name,
		)
		return
	}
	step := ending.span.lo >= use.span.lo && (at.block == end.block && at.event <= end.event || block_reaches(graph, at.block, end.block)) ? ", on an earlier step of the loop" : ""
	if ending.verb == "dropped" {
		add_notef(k.c, ending.span, "`%s` is dropped here%s", use.name, step)
	} else if sym != nil && type_is_managed(k.c, sym.type) && !type_clone_disabled(k.c, sym.type) {
		add_notef(k.c, ending.span, "`%s` is moved here%s; write `%s.clone()` instead to keep it", use.name, step, use.name)
	} else {
		add_notef(k.c, ending.span, "`%s` is moved here%s", use.name, step)
	}
}

// A managed local declaration places an implicit conditional
// `defer drop(value)` at the declaration point (design.md). The slot joins the
// same registration order every explicit `defer` uses, so cleanup replays one
// reverse order, not two.
@(private = "file")
assign_cleanup_slots :: proc(k: ^Checker, graph: ^Flow_Graph, owners: []int) {
	// Definite initialization follows every local; only a managed one has a
	// cleanup a hidden flag could have to disambiguate.
	for slot in owners {
		local := graph.tracked[slot]
		sym := symbol_of(k.c, local.symbol)
		// Reaching a cleanup point live is what gives a local an implicit drop.
		sym.drop_at_exit = local.live_exit
		sym.drop_on_unwind = local.live_at_panic
		// A hidden flag exists only where a lowering has to tell the runtime paths
		// apart: cleanup points that disagree, or an assignment whose destination
		// is live on one path and dead on another (design.md "Managed values and
		// storage": "No flag is required for every variable").
		sym.drop_conditional = (sym.drop_at_exit && local.dead_exit) || local.conditional_assign
		if sym.drop_conditional {
			sym.cleanup_slot = k.drop_flag_count
			k.drop_flag_count += 1
		}
	}
}
