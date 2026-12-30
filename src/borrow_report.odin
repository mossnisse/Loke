// The diagnostics of root and region provenance. Once `solve_provenance` in
// `borrow.odin` settles a body, `report_provenance` replays each block's events
// against the settled facts and reports conflicting accesses, borrows that outlive
// their storage, escapes, region resets, and retention.
package lokec

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

@(private)
report_provenance :: proc(state: ^Prov_Solve) {
	graph := state.graph
	// One expression gets one borrow diagnostic: a receiver and the call it
	// starts, or two rules meeting the same mistake, report once.
	state.reported = make(map[[2]u32]bool, graph.alloc)
	reported := &state.reported
	window_entry := task_window(state)
	window := make([]u8, (len(graph.task_sites) + 7) / 8, graph.alloc)
	shared := Shared_Reports{
		seen   = make(map[Shared_Report]bool, graph.alloc),
		scopes = make(map[int]bool, graph.alloc),
	}
	// What each event's replay changed, so going forward undoes it.
	changes := make([dynamic]Live_Change, 0, 64, graph.alloc)
	marks := make([dynamic]int, 0, 64, graph.alloc)
	for block, id in graph.blocks {
		if !block.prov_visited || len(block.prov) == 0 {
			continue
		}
		copy(window, window_entry[id])
		count := len(block.prov)
		// Replayed from the block's exit; event `index`'s changes are those from
		// `marks[index + 1]` up to `marks[index]`.
		clear(&changes)
		resize(&marks, count + 1)
		load_live(state, block.live_exit, block.use_exit)
		marks[count] = 0
		for index := count - 1; index >= 0; index -= 1 {
			run_live_event(state, block.prov[index], &changes)
			marks[index] = len(changes)
		}
		solve_enter_block(state, block)
		enter_link_tables(state, block.links_entry, block.below_entry)
		for &event, index in block.prov {
			state.reporting = {Block_Id(id), index}
			// Liveness after this event, which is what it consults.
			undo := changes[marks[index + 1]:marks[index]]
			#reverse for change in undo {
				set_live(state, change.slot, change.live, change.use)
			}
			// What a default does is of the call that uses it.
			span := event.default_of == nil ? event.span : event.default_of.call
			// A temporary's end has no span of its own and is never merged.
			at := [2]u32{span.file, span.lo}
			placed := event.span != Span{}
			before := len(state.k.c.diagnostics)
			if !placed || !reported^[at] {
				starts_call := event.reserved_call != Span{}
				already := event.repeats_inner && reported_within(reported^, span) ||
				           starts_call && reported_within(reported^, event.reserved_call)
				if !already {
					check_prov_event(state, event)
					// design.md "Weakening and reborrows": the event is at its argument,
					// but the loan it takes starts after the later arguments, which is to
					// be said where one of them took what it conflicts with.
					if starts_call && len(state.k.c.diagnostics) > before && noted_within_arguments(state.k.c, event.reserved_call) {
						add_notef(state.k.c, event.reserved_call, "this call takes its borrow when it starts, after its later arguments are evaluated")
					}
				}
				if placed && (already || len(state.k.c.diagnostics) > before) {
					reported^[at] = true
				}
			}
			check_shared_event(state, event, window, &shared)
			report_at_call(state.k.c, before, event)
			window_step(graph, window, event)
			run_prov_event(state, event)
			if graph.mode == .Prov_Summary || graph.mode == .Prov_Diagnose { note_standing_borrows(state, event) }
			run_links_held_event(state, event)
		}
	}
}

// The diagnostics since `mark` at an `event` of a default are of the call that uses it,
// which is what there is to change.
@(private = "file")
report_at_call :: proc(c: ^Compiler, mark: int, event: Prov_Event) {
	if event.default_of == nil {
		return
	}
	for &d in c.diagnostics[mark:] {
		if d.span == event.span {
			d.span = event.default_of.call
			parameter := identifier_text(c, symbol_of(c, event.default_of.parameter).name)
			context.allocator = diagnostic_allocator(c)
			inject_at(&d.notes, 0, Note{span = event.span, message = fmt.aprintf("in the default of `%s`, which this call uses", parameter)})
		}
	}
}

@(private = "file")
span_within :: proc(inner, outer: Span) -> bool {
	return inner.file == outer.file && inner.lo >= outer.lo && inner.hi <= outer.hi
}

// Whether the last diagnostic has a note at an argument of `call`.
@(private = "file")
noted_within_arguments :: proc(c: ^Compiler, call: Span) -> bool {
	for note in c.diagnostics[len(c.diagnostics) - 1].notes {
		if note.span.lo > call.lo && span_within(note.span, call) {
			return true
		}
	}
	return false
}

// Whether a diagnostic was reported inside `span`, as for an argument of the call
// `span` is.
@(private = "file")
reported_within :: proc(reported: map[[2]u32]bool, span: Span) -> bool {
	for at in reported {
		if at[0] == span.file && at[1] >= span.lo && at[1] < span.hi {
			return true
		}
	}
	return false
}

// Whether a reset ends storage rooted here: a control block the provider's
// destruction ends, in a region it may name or one never recorded. `free_all`
// leaves handles usable.
@(private)
reset_ends_root :: proc(root: Prov_Root, event: Prov_Event) -> bool {
	if root.kind != .Provider || !event.provider_end {
		return false
	}
	return region_is_empty(root.region) || regions_may_overlap(root.region, event.region)
}

// Whether an `Access` reaches what `loan` borrows: an overlapping place of its
// root, which one that only releases what the root owns must also be part of.
access_reaches :: proc(graph: ^Flow_Graph, loan: Prov_Loan, event: Prov_Event) -> bool {
	return loan.root == event.root && paths_overlap(loan.path, event.path) &&
	       (!event.owned_only || loan_borrows_owned_storage(graph, loan))
}

// design.md "Global write effects": whether `loan` is of storage its root owns
// outside itself, or of a value that owns some, which a write of the root may
// release. The loan's path is followed while it stays in the root's own bytes,
// through fields, variants, and fixed array elements. Where that ends, a managed
// value is an owner or holds one, and any other names nothing the root owns,
// being plain bytes of it or what a carrier stored in it points to.
@(private = "file")
loan_borrows_owned_storage :: proc(graph: ^Flow_Graph, loan: Prov_Loan) -> bool {
	c := graph.k.c
	sym := symbol_of(c, graph.roots[int(loan.root)].symbol)
	if sym == nil {
		return true
	}
	_, at := inline_part(c, sym.type, loan.path)
	return type_is_managed(c, at)
}

// The first slot with a later use that holds a still-valid loan the event ends or, as an
// access, conflicts with, and the first such loan it holds.
@(private = "file")
conflicting_holder :: proc(state: ^Prov_Solve, event: Prov_Event) -> (holder: int, conflict: int, found: bool) {
	graph := state.graph
	reads := event.kind == .Access && event.access == .Read
	loans := root_loans(state, event.root, mutable = reads)
	if len(loans) == 0 {
		return
	}
	task_owned := graph.roots[int(event.root)].task_owned
	live := set_bits(state.live_bits, state.slots)
	for slot in next_set_bit(&live) {
		if state.reach_handles.now[slot] == 0 {
			continue
		}
		entry := &graph.prov_slots[slot]
		// A result borrowing frame storage is the `Escape` event's error.
		if event.kind == .Root_End ? entry.returned || task_owned && entry.task_hold : reads && entry.read_only_hold {
			continue
		}
		// Those a slot holds are few beside what a root of a large body has lent.
		held := Set_Bits{row = reach_row(state, slot), at = loans[0], count = loans[len(loans) - 1] + 1}
		for index in next_set_bit(&held) {
			if loan := &graph.loans[index]; !state.ended.now[index] && loan.root == event.root && (!reads || loan.mutable) &&
			   (event.kind == .Root_End || !loan.assumed && access_reaches(graph, loan^, event)) {
				return slot, index, true
			}
		}
	}
	return
}

@(private = "file")
check_prov_event :: proc(state: ^Prov_Solve, event: Prov_Event) {
	graph := state.graph
	if graph.mode == .Prov_Standing {
		check_standing(state, event)
		return
	}
	before := len(state.k.c.diagnostics)
	state.diagnostic_precision = path_precision(event.path)
	for source in event.sources { state.diagnostic_precision |= state.precision.now[source] }
	defer {
		if len(state.k.c.diagnostics) > before {
			add_precision_notes(state.k.c, event.span, state.diagnostic_precision, event.region.crowded, event.region.crowded_params || event.owner_crowded_params)
		}
	}
	#partial switch event.kind {
	case .Cross:
		check_crossing(state, event)
	case .Access:
		if slot, index, found := conflicting_holder(state, event); found {
			state.diagnostic_precision |= state.precision.now[slot]
			report_borrow_conflict(state, event, graph.loans[index], state.uses.now[slot])
		}
	case .Task_Join:
		check_join_retention(state, event)
	case .Through:
		check_place_loans(state, event)
	case .Live, .Load:
		// A reborrow suspends its source until its own last use, and the last use
		// of whatever was reborrowed from it in turn.
		holders_listed := false
		for source in event.sources {
			if reborrow, derived, found := live_reborrow_of(state, source, event, &holders_listed); found {
				state.diagnostic_precision |= state.precision.now[derived]
				report_suspended_reborrow(state, event, reborrow, event.span if event.load == .At_Once else state.uses.now[derived])
				return
			}
		}
	case .Root_End:
		if slot, index, found := conflicting_holder(state, event); found {
			state.diagnostic_precision |= state.precision.now[slot]
			report_root_outlived(state, event, graph.loans[index], state.uses.now[slot])
		}
	case .Escape:
		check_escape(state, event)
	case .Retain:
		check_retention(state, event)
	case .Rearrange:
		check_rearranged(state, event)
	case .Reset:
		check_region_reset(state, event)
	case .Region_Escape:
		check_region_escape(state, event)
	}
}

// A result backed by a region created here, as an owner or an allocation, or
// borrowing storage that ends with the frame.
@(private = "file")
check_escape :: proc(state: ^Prov_Solve, event: Prov_Event) {
	graph := state.graph
	c := state.k.c
	if region_has_local(event.region) {
		// design.md "Minimum provenance precision": a callee that tells no more
		// parameters apart may have built its result with any later argument.
		backed := event.region.crowded_params ? "may be" : "is"
		if event.name != "" {
			errorf(c, event.span, "L0592", "this result %s backed by `%s`, an allocator region that ends when this procedure returns", backed, event.name)
		} else {
			errorf(c, event.span, "L0592", "this result %s backed by an allocator region created in this procedure, which ends when it returns", backed)
		}
		return
	}
	it := slots_loans(state, prov_join(graph, event.sources, event.into))
	for slot, index in next_live_loan(&it) {
		loan := graph.loans[index]
		root := graph.roots[int(loan.root)]
		if root_outlives_body(root.kind) || root_names_source(graph, root) {
			continue
		}
		state.diagnostic_precision |= state.precision.now[slot]
		// As in `report_borrow_conflict`.
		if state.diagnostic_precision == {} && root_is_lent_parameter(c, root) {
			errorf(c, event.span, "L0526", "this %s cannot be returned: %s is a parameter, lent only for the call", loan.what, root_phrase(root))
			add_notef(c, root.span, "%s", returnable_parameter(c, symbol_of(c, root.symbol)))
			if loan.span != event.span {
				add_notef(c, loan.span, "the %s is created here", loan.what)
			}
			add_plain_call_note(state, loan)
			return
		}
		escaping := "this %s cannot be returned: %s ends %s"
		if state.diagnostic_precision != {} {
			escaping = "this %s may depend on %s, which ends %s"
		}
		ends := root_is_step(graph, root) ? "with its step of the loop" : "when this procedure returns"
		errorf(c, event.span, "L0526", escaping, loan.what, root_phrase(root), ends)
		add_root_notes(state, root, loan)
		add_plain_call_note(state, loan)
		return
	}
}

// Whether a root is the storage of a parameter passed by value, which the caller lends
// for the call. One that is a carrier is a copy the procedure holds.
@(private = "file")
root_is_lent_parameter :: proc(c: ^Compiler, root: Prov_Root) -> bool {
	sym := symbol_of(c, root.symbol)
	return sym != nil && sym.kind == .Parameter && sym.mode == .Value && !type_is_carrier(c, sym.type)
}

// How a by-value parameter is declared for a borrow of the caller's value to be returned.
@(private = "file")
returnable_parameter :: proc(c: ^Compiler, sym: ^Symbol) -> string {
	name := identifier_text(c, sym.name)
	if name == "self" {
		return "declare it `self: ^` to return a borrow of the caller's value"
	}
	#partial switch underlying_kind(c, sym.type) {
	case .String:
		return fmt.tprintf("declare it `%s: string_view` to return a view of the caller's text", name)
	case .Dynamic_Array:
		return fmt.tprintf("declare it `%s: []%s` to return a borrow of the caller's elements", name, type_name(c, type_of(c, sym.type).element))
	}
	return fmt.tprintf("declare it `%s: ^%s` to return a borrow of the caller's value", name, type_name(c, sym.type))
}

// An owner stored in longer-lived storage than its region.
@(private = "file")
check_region_escape :: proc(state: ^Prov_Solve, event: Prov_Event) {
	c := state.k.c
	if event.moved != "" {
		errorf(c, event.span, "L0536", "`%s` was received by `move`, and its `@(escape=...)` level does not let it be stored in %s", event.moved, event.name)
		return
	}
	destination := event.name
	if len(event.into) > 0 {
		it := slots_loans(state, event.into)
		for _, index in next_live_loan(&it) {
			root := state.graph.roots[int(state.graph.loans[index].root)]
			if root.kind == .Static || root.kind == .Thread_Local {
				destination = root_phrase(root)
			}
		}
		if destination == "" {
			return
		}
	}
	errorf(
		c, event.span, "L0536", "%s is backed by an allocator region %s, so it cannot be stored in %s, which outlives that region",
		event.verb, region_has_local(event.region) ? "created in this procedure" : "this procedure received", destination,
	)
}

// Whether `use` is only of the element a loop's binding is lent now, or its step to it,
// and `reborrow` was taken from what the binding was lent (`Prov_Reborrow.lent_by`). A
// binding's own slot tells the element it is lent now from an earlier step's.
@(private = "file")
lent_again :: proc(graph: ^Flow_Graph, reborrow: Prov_Reborrow, use: Prov_Event) -> bool {
	lender := reborrow.lent_by
	if lender == 0 {
		lender = graph.lent_loads[reborrow.derived]
	}
	if lender == 0 {
		return false
	}
	walk, steps := graph.lent_steps[lender - 1]
	if !steps {
		return false
	}
	if use.revives || use.steps {
		return use.span == walk
	}
	return use.symbol != INVALID_SYMBOL && use.symbol == graph.prov_slots[lender - 1].symbol
}

// design.md "Weakening and reborrows": the first reborrow of `source` that a live slot still
// holds a value derived through (`solve_links_held`), and that live slot. The slots that
// may, the same for every source of `use`, are listed in `state.link_holders` once
// `listed^`, and what they hold in `state.link_row_edit`.
@(private)
live_reborrow_of :: proc(state: ^Prov_Solve, source: int, use: Prov_Event, listed: ^bool) -> (Prov_Reborrow, int, bool) {
	graph := state.graph
	links := prov_reborrows_from(graph, source)
	if links.next == 0 {
		return {}, -1, false
	}
	at_once := use.load == .At_Once
	if !listed^ {
		listed^ = true
		clear(&state.link_holders)
		if at_once {
			append(&state.link_holders, ..use.sources)
			slice.sort(state.link_holders[:])
		} else {
			used := set_bits(state.live_bits, state.slots)
			for slot in next_set_bit(&used) {
				if state.links_held.now[slot] != 0 && state.live.now[slot] == .Used { append(&state.link_holders, slot) }
			}
		}
		mem.zero_slice(state.link_row_edit)
		for slot in state.link_holders {
			bytes_or(state.link_row_edit, state.link_rows.rows[state.links_held.now[slot]])
		}
	}
	for taken, index in prov_next_reborrow(graph, &links) {
		// Of a source's many reborrows most are held no more.
		if !bit_get(state.link_row_edit, index) {
			continue
		}
		// A copy: the pointer lasts only until a reborrow is made.
		reborrow := taken^
		// Only a mutable reborrow excludes a read; what is derived from a
		// read-only one is read-only too.
		if reborrow.passes_on || reborrow.moved || (use.reads_only && !reborrow.mutable) {
			continue
		}
		if lent_again(graph, reborrow, use) {
			continue
		}
		// Only its own expression reads a temporary, so a later use of one is of a new
		// value; what it was copied from is what a store's link suspends.
		if reborrow.from_store > 0 && graph.prov_slots[source].kind == .Temporary {
			continue
		}
		for slot in state.link_holders {
			if !at_once && slot == source || !bit_get(state.link_rows.rows[state.links_held.now[slot]], index) {
				continue
			}
			// A slot standing for many places holds the copy too, whichever it is.
			if slot == source {
				return reborrow, source, true
			}
			// A load through the reborrow itself is no competing use, as a slice argument
			// holding a reborrow of the elements a call reads through it, or `cur^.next`
			// once `cur = cur^.next` has stepped; nor is one only through what was loaded
			// below it, as `cur^.next^.next`.
			// So is a load through a borrow of a place one through what else was read of it
			// for the same argument.
			if use.kind == .Load && !at_once &&
			   (slice.contains(use.into, slot) || slice.contains(use.beside, slot) || loads_below(state, use.into, slot)) {
				continue
			}
			// A load defines its slot afresh, as a loop's `list^.head` loads its temporary
			// again, so that slot's later uses are of the new value.
			if use.kind == .Load && slot == use.slot || use.reads_only && graph.prov_slots[slot].read_only_hold || !prov_slots_overlap(state, source, slot) {
				continue
			}
			// One expression's loads are one read, so what one of them copied into its
			// temporary another reads again: a call's result may be a copy made at any
			// of several depths.
			if holder := graph.prov_slots[slot];
			   use.kind == .Load && slot == reborrow.derived && reborrow.span == use.span && holder.kind == .Temporary && holder.loaded {
				continue
			}
			// Nor is a deep load that reaches `source` only through the reborrow, as a
			// call given `&mut held` reads `held.node^.next` once `held.node` is a copy
			// of `node^.next`.
			if use.load == .Deep && !deep_load_reaches_beside(state, use, source, slot) {
				continue
			}
			same := Same_Storage.Yes
			if use.kind == .Load && graph.prov_slots[source].kind == .Caller {
				same = copied_where_read(state, use, slot)
				if same == .No {
					continue
				}
			}
			if !at_once || at_once_reaches(state, use, source) {
				state.diagnostic_precision |= shared_depth_precision(state, source, slot, same)
				return reborrow, slot, true
			}
		}
	}
	return {}, -1, false
}

// Whether every carrier a load goes through was loaded below `cursor`'s current value
// (`Loaded_Below`). One slot stands for a field of every node, as a list's `next`, so what
// the cursor was copied out of and what is read below it share a slot. In a structure no
// mutable path reaches twice, a place below the cursor's value is not the one that value
// was copied from.
@(private = "file")
loads_below :: proc(state: ^Prov_Solve, carriers: []int, cursor: int) -> bool {
	for carrier in carriers {
		if !loaded_below(state, carrier, cursor) {
			return false
		}
	}
	return len(carriers) > 0
}

// Whether a deep load reaches `source` by other than `cursor`'s value and what was
// loaded at or below it (`Loaded_Below`): the reborrow points where `source` does, so
// what is read through it lies below `source`, as for `loads_below`.
@(private = "file")
deep_load_reaches_beside :: proc(state: ^Prov_Solve, use: Prov_Event, source, cursor: int) -> bool {
	through := make([dynamic]int, 0, 8, context.temp_allocator)
	for slot in 0 ..< state.slots {
		if slot == cursor || slot != source && loaded_below(state, slot, cursor) {
			append(&through, slot)
		}
	}
	return load_reads_without(state, use, source, through[:])
}

// Whether a call's `At_Once` load reaches `source` by other than what was reborrowed
// from it. A copy points where `source` does, so what it reaches is not `source` in
// any program that keeps one mutable path to each place: finding `source` that way
// only says the copy's loan names storage holding `source` too, as a value split out
// of a view borrows the view (design.md "Weakening and reborrows").
@(private = "file")
at_once_reaches :: proc(state: ^Prov_Solve, use: Prov_Event, source: int) -> bool {
	derived := make([dynamic]int, 0, 8, context.temp_allocator)
	graph := state.graph
	for held, slot in state.links_held.now {
		if slot == source || held == 0 {
			continue
		}
		links := prov_reborrows_from(graph, source)
		for _, index in prov_next_reborrow(graph, &links) {
			if bit_get(state.link_rows.rows[held], index) {
				append(&derived, slot)
				break
			}
		}
	}
	return load_reads_without(state, use, source, derived[:])
}

// Whether the load `use` reads `source` when the slots of `hidden` hold nothing.
@(private = "file")
load_reads_without :: proc(state: ^Prov_Solve, use: Prov_Event, source: int, hidden: []int) -> bool {
	if slice.contains(use.into, source) {
		return true
	}
	saved := make([][]u8, len(hidden), context.temp_allocator)
	for slot, at in hidden {
		saved[at], state.reach[slot] = state.reach[slot], state.reach_rows.rows[0]
	}
	reads := make([dynamic]int, 0, 8, context.temp_allocator)
	_ = read_pointee_content(state, use, &reads)
	for slot, at in hidden {
		state.reach[slot] = saved[at]
	}
	return slice.contains(reads[:], source)
}

// An access through carriers that name storage a live place loan names, at
// an overlapping path, as a store replacing the payload a switch binding
// still views (design.md "Switch ownership"), or a read of a place a mutable
// borrow through another carrier still holds (design.md "Weakening and
// reborrows"). An access through the loan itself, a carrier holding its bit,
// is its own.
@(private = "file")
check_place_loans :: proc(state: ^Prov_Solve, event: Prov_Event) {
	if len(state.graph.place_loans) == 0 {
		return
	}
	clear(&state.carried)
	if len(event.path) > 0 {
		for carrier in event.into {
			add_places_pointed_at(state, reach_row(state, carrier), {event.path}, event.below)
		}
	}
	// Few of a body's place loans are still in use at one access.
	carrying := live_place_bits(state, event.access == .Read)
	in_use := Set_Bits{row = carrying.row, at = state.bits.lent, count = state.bits.count}
	for bit in next_set_bit(&in_use) {
		index := bit - state.bits.lent
		loan := &state.graph.place_loans[index]
		if event.access == .Read && !loan.mutable {
			continue
		}
		// What one expression borrows and reaches is by one path, which is not known by its
		// place where a pointer the caller gave twice led there. The first check asks it.
		if len(state.graph.lent_twice) > 0 && loan.span == event.span {
			continue
		}
		later, lent := place_loan_use(state, index, carrying)
		if !lent || !place_loan_accessed(state, loan^, event.path) {
			continue
		}
		for carrier in event.into {
			if !prov_slots_overlap(state, loan.slot, carrier) || !accessed_apart(state, index, carrier, event) ||
			   accessed_beside(state, index, carrier) || view_elements_apart(state, loan.element, loan.slot, event.element, carrier) ||
			   in_another_part(state, loan^, carrier) || taken_where_reported(state, carrier) {
				continue
			}
			// `accessed_apart` found the value on some path no use of the loan, and it is
			// no other holder of it than itself.
			same := lent_to_a_holder(state, index, carrier, carrying, itself = !bit_get(reach_row(state, carrier), place_bit(state, index)))
			if same == .No {
				continue
			}
			state.diagnostic_precision |= shared_depth_precision(state, loan.slot, carrier, same)
			state.diagnostic_precision |= state.precision.now[loan.slot] | state.precision.now[carrier] | event.precision
			if loan.borrows {
				report_place_borrowed(state, event, loan^, carrier, later)
				return
			}
			// As in `report_borrow_conflict`.
			errorf(
				state.k.c, event.span, "L0511",
				"this %s %s the %s %s of `%s` that is still in use",
				event.verb, state.diagnostic_precision != {} ? "may not be compatible with" : "is not compatible with",
				loan.mutable ? "mutable" : "read-only", loan.what, loan.place,
			)
			add_notef(state.k.c, loan.span, "the switch borrows the %s here", loan.what)
			add_use_note(state, later)
			return
		}
	}
}

// Whether the place of a place loan is in what `carrier` points at, by each live slot
// keeping it lent (`place_loan_use`), `carrier` among them with `itself`.
@(private = "file")
lent_to_a_holder :: proc(state: ^Prov_Solve, place_loan, carrier: int, carrying: Live_Place_Bits, itself: bool) -> Same_Storage {
	out := Same_Storage.No
	snapshot := state.graph.place_loans[place_loan].slot
	if state.live.now[snapshot] != .None {
		out = lent_where_accessed(state, place_loan, carrier, snapshot)
	}
	bit := lent_bit(state, place_loan)
	for slot in carrying.slots {
		if (itself || slot != carrier) && bit_get(reach_row(state, slot), bit) {
			out = max(out, lent_where_accessed(state, place_loan, carrier, slot))
		}
	}
	return out
}

// design.md "Minimum provenance precision": what a conflict between two slots owes to the
// limit on loads told apart, where positions do not say (`Same_Storage`): the only loans
// they share are the last of a parameter, each standing for every depth from its own on.
@(private = "file")
shared_depth_precision :: proc(state: ^Prov_Solve, a, b: int, same: Same_Storage) -> Precision_Loss {
	if same != .Maybe {
		return {}
	}
	graph := state.graph
	it := slots_loans(state, {a})
	for _, index in next_live_loan(&it) {
		if !bit_get(reach_row(state, b), index) {
			continue
		}
		loan := graph.loans[index]
		root := graph.roots[int(loan.root)]
		if !loan.content || len(root.content_loans) < CARRIER_DEPTH || deeper_content_loan(root, loan, index) != index {
			return {}
		}
	}
	return {.Depth}
}

// standard-library.md "Splitting a mutable slice", "Chunks of a mutable slice": no
// two parts of a division overlap, so a place lent out of one part is storage a
// carrier viewing another does not reach (`Prov_Division`). That holds of some
// division when `carrier` holds one of its marks and the loan's snapshot the
// other, and neither holds both: each time the loan is taken defines the snapshot
// from what the place was reached through, so its row says where the places lent
// are.
//
// A traversal's loan is told apart only from the chunk bound now. A step leaves
// the snapshot saying where the place last lent is, and the places lent on steps
// before it are in earlier chunks, any of which a carrier holding an earlier
// chunk may view.
//
// The loan must reborrow a part of that division (`prov_place_loan`): dividing
// the same storage again makes parts that are no parts of the first division, and
// uses a source that what the first lent then still suspends.
@(private = "file")
in_another_part :: proc(state: ^Prov_Solve, loan: Prov_Place_Loan, carrier: int) -> bool {
	graph := state.graph
	if len(graph.divisions) == 0 || loan.slot >= state.slots {
		return false
	}
	lent := reach_row(state, loan.slot)
	used := reach_row(state, carrier)
	only :: proc(row: []u8, mark, other: int) -> bool {
		return bit_get(row, mark) && !bit_get(row, other)
	}
	for division, index in graph.divisions {
		first, second := division_marks(index)
		first, second = division_bit(state, first), division_bit(state, second)
		apart := only(used, first, second) && only(lent, second, first)
		if !division.steps {
			apart ||= only(used, second, first) && only(lent, first, second)
		}
		if !apart {
			continue
		}
		deriving := prov_reborrows_deriving(graph, loan.slot)
		for link in prov_next_reborrow(graph, &deriving) {
			if made_in, is_part := graph.division_of[link.source]; is_part && made_in == index {
				return true
			}
		}
	}
	return false
}

// Whether `carrier` is in a chunk whose traversal was reported where it starts,
// as `xs.chunks_mut(1)` is while a task still holds a place in `xs`: each place
// the traversal lends conflicts with what that diagnostic names, so one report
// covers them all. Follows the first reborrow into each slot, as `carrier_name`
// does.
@(private = "file")
taken_where_reported :: proc(state: ^Prov_Solve, carrier: int) -> bool {
	graph := state.graph
	at := carrier
	for _ in 0 ..< len(graph.reborrows) + 1 {
		link, found := first_reborrow_into(graph, at)
		if !found {
			return false
		}
		if division, is_part := graph.division_of[link.derived]; is_part && graph.divisions[division].steps {
			return state.reported[{link.span.file, link.span.lo}]
		}
		at = link.source
	}
	return false
}

// Whether an access through `carrier` may be to the place of place loan `index` and no use
// of the loan itself, by each borrow the carrier's value may be: one that came through the
// loan on some paths only, as `q` after `if (c) { q = &mut r^.a; }`, conflicts where it
// points on the others, and only in the storage each names. A value that is no such borrow
// is wherever the walk found it, which `check_place_loans` asked.
@(private = "file")
accessed_apart :: proc(state: ^Prov_Solve, index, carrier: int, event: Prov_Event) -> bool {
	graph := state.graph
	loan := graph.place_loans[index]
	row, lent := reach_row(state, carrier), reach_row(state, loan.slot)
	partly := bit_get(row, place_bit(state, index))
	if came_through(state, row, index) {
		return false
	}
	pointed := pointed_at(state, row)
	for at in next_pointing(state, &pointed) {
		pointing := graph.pointings[at]
		if at == loan.pointing || !rows_share_loan(state, pointing.loans, lent) {
			continue
		}
		// A call's result may be joined to what the call was given.
		if pointing.place_loan < 0 && partly {
			continue
		}
		if pointing.place_loan >= 0 {
			other := graph.place_loans[pointing.place_loan]
			if view_elements_apart(state, other.element, other.slot, loan.element, loan.slot) || in_another_part(state, loan, other.slot) {
				continue
			}
		}
		for path, position in pointing.paths {
			if position < len(pointing.through) && bit_get(pointing.through[position], index) {
				continue
			}
			for lent_at in graph.pointings[loan.pointing].paths {
				if paths_overlap_joined(lent_at, path, pointing.merged ? nil : event.below) { return true }
			}
		}
	}
	return !partly && !borrows_name_shared_loans(state, row, lent)
}

@(private = "file")
rows_share_loan :: proc(state: ^Prov_Solve, a, b: []u8) -> bool {
	loans := set_bits(a, state.loans)
	for index in next_set_bit(&loans) {
		if !state.ended.now[index] && bit_get(b, index) { return true }
	}
	return false
}

// Whether each loan `row` shares with `lent` is one its value has by a borrow of a place.
@(private = "file")
borrows_name_shared_loans :: proc(state: ^Prov_Solve, row, lent: []u8) -> bool {
	loans := set_bits(row, state.loans)
	next: for index in next_set_bit(&loans) {
		if state.ended.now[index] || !bit_get(lent, index) { continue }
		pointed := pointed_at(state, row)
		for at in next_pointing(state, &pointed) {
			if bit_get(state.graph.pointings[at].loans, index) { continue next }
		}
		return false
	}
	return true
}

// Whether `carrier` was read out through another place loan of the storage
// place loan `index` names, at a place beside it, as `left` is for `right`
// in `.add(&mut left, &mut right)`: what it reaches is inside that place, so
// an access through it is beside this one too. One that may be at another place,
// as a pointer moved on one branch, was not on every path.
@(private = "file")
accessed_beside :: proc(state: ^Prov_Solve, index: int, carrier: int) -> bool {
	loans := state.graph.place_loans
	row := reach_row(state, carrier)
	for &other, at in loans {
		if at == index || !other.borrows || !came_through(state, row, at) || !prov_slots_overlap(state, other.slot, loans[index].slot) {
			continue
		}
		if !place_loans_overlap(state.graph, other, loans[index]) || view_elements_apart(state, other.element, other.slot, loans[index].element, loans[index].slot) {
			return true
		}
	}
	return false
}

@(private = "file")
place_loan_overlaps :: proc(graph: ^Flow_Graph, loan: Prov_Place_Loan, path: []Proj_Step) -> bool {
	for at in graph.pointings[loan.pointing].paths {
		if paths_overlap(at, path) {
			return true
		}
	}
	return false
}

// Whether an access at `path`, or at one of the places in `state.carried`, is in the
// place of `loan`.
@(private = "file")
place_loan_accessed :: proc(state: ^Prov_Solve, loan: Prov_Place_Loan, path: []Proj_Step) -> bool {
	if place_loan_overlaps(state.graph, loan, path) {
		return true
	}
	for at in state.carried {
		for lent in state.graph.pointings[loan.pointing].paths {
			if paths_overlap_joined(lent, at.path, at.below) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
place_loans_overlap :: proc(graph: ^Flow_Graph, a, b: Prov_Place_Loan) -> bool {
	for at in graph.pointings[a.pointing].paths {
		if place_loan_overlaps(graph, b, at) {
			return true
		}
	}
	return false
}

// The source is suspended only while both slots' current values share a valid
// loan, so overwriting either one ends the reborrow.
@(private = "file")
prov_slots_overlap :: proc(state: ^Prov_Solve, source_slot, derived_slot: int) -> bool {
	return rows_share_loan(state, reach_row(state, source_slot), reach_row(state, derived_slot))
}

// A reset is rejected when the body may not reset that region at all, or when an
// owner or borrow of the region is still live.
@(private = "file")
check_region_reset :: proc(state: ^Prov_Solve, event: Prov_Event) {
	graph := state.graph
	if event.access == .Invalidate && !event.reset_covered {
		errorf(
			state.k.c, event.span, "L0538",
			"this resets a region that existed before the call, so the allocator must arrive through an `@(allocator_reset)` parameter",
		)
		return
	}
	if event.access == .Write && !event.reset_covered {
		// A reset-capable call given one of this body's own allocators.
		if event.name != "" {
			errorf(state.k.c, event.span, "L0538", "this call may reset `%s`, so `%s` must be marked `@(allocator_reset)`", event.name, event.name)
		} else {
			errorf(
				state.k.c, event.span, "L0538",
				"this call may reset a pre-existing or unknown allocator region, so the reset cannot be hidden in this procedure",
			)
		}
		return
	}
	// design.md "Minimum provenance precision": past the regions a body tells apart, or
	// where a store reached the owner only through a merged target, the dependency is
	// only possible.
	state.diagnostic_precision |= event.precision
	would := event.region.crowded || event.region.crowded_params || event.owner_crowded_params || state.diagnostic_precision != {} ? "may" : "would"
	if event.ends_result {
		errorf(
			state.k.c, event.span, "L0537",
			"%s %s end the region backing the returned value, which the caller already holds when deferred statements run",
			event.ends != "" ? event.ends : "this reset", would,
		)
		add_notef(state.k.c, event.owner_span, "the value is returned here")
		return
	}
	if event.verb != "" {
		errorf(
			state.k.c, event.span, "L0537", "%s %s end the region backing `%s`, which is still live here",
			event.ends != "" ? event.ends : "this reset", would, event.verb,
		)
		add_notef(state.k.c, event.owner_span, "`%s` is declared here and is cleaned up after this point", event.verb)
		if from, unwinding := event.unwind_from.?; unwinding {
			add_notef(state.k.c, from, "a panic in this statement unwinds through the cleanup, before `%s` is dropped", event.verb)
		}
		return
	}
	it := live_loans(state)
	for slot, index in next_live_loan(&it) {
		loan := graph.loans[index]
		root := graph.roots[int(loan.root)]
		if !reset_ends_root(root, event) {
			continue
		}
		// A result backed by this frame's region is the `Escape` event's error.
		if graph.prov_slots[slot].returned && region_is_local_only(root.region) {
			continue
		}
		// The handle may be live only through what its own slot merged.
		state.diagnostic_precision |= state.precision.now[slot]
		if state.diagnostic_precision != {} {
			would = "may"
		}
		errorf(state.k.c, event.span, "L0537", "%s %s end an allocator control block whose handle is still in use", event.ends != "" ? event.ends : "this cleanup", would)
		add_notef(state.k.c, loan.span, "the %s is created here", loan.what)
		add_use_note(state, state.uses.now[slot])
		return
	}
}

@(private)
report_borrow_conflict :: proc(state: ^Prov_Solve, event: Prov_Event, loan: Prov_Loan, later: Span) {
	k := state.k
	root := state.graph.roots[int(loan.root)]
	// A merged dependency may be the only reason these two look like one place,
	// so the message claims no more than the analysis knows (design.md "Minimum
	// provenance precision"); the notes added after it say which budget merged
	// them and how to keep the two apart.
	merged := state.diagnostic_precision != {}
	invalidated := "%s cannot be %s here: a %s %s of it is still in use"
	conflicting := "this %s of %s is not compatible with the %s %s of it that is still in use"
	if merged {
		invalidated = "%s cannot be %s here: a %s %s of it may still be in use"
		conflicting = "this %s of %s may overlap the %s %s of it that is still in use"
	}
	// A read that reserves the place for a call conflicts as what the call does
	// when it starts (`Prov_Event.starts`).
	access_kind := event.starts != .Read ? event.starts : event.access
	if span_within(event.span, loan.loop) {
		report_loop_conflict(state, event, access_kind, root, loan, later)
		return
	}
	if access_kind == .Invalidate {
		errorf(
			k.c, event.span, "L0512", invalidated,
			root_label(root), event.verb == "" ? "invalidated" : event.verb, capability_text(loan.mutable, loan.reserved), loan.what,
		)
	} else if access_kind == .Read && event.verb != "" {
		// design.md "Global write effects": a call's read of a global.
		errorf(k.c, event.span, "L0511", invalidated, root_label(root), event.verb, "mutable", loan.what)
	} else if access_kind == .Write && event.verb != "" && !path_is_synchronized(event.path) && !path_is_synchronized(loan.path) {
		errorf(k.c, event.span, "L0511", invalidated, root_label(root), event.verb, capability_text(loan.mutable, loan.reserved), loan.what)
	} else {
		// design.md "@(synchronized)": such an access counts as a write, and a
		// borrow of the field as a mutable one, whatever was written.
		access := access_kind == .Write ? "write" : "read"
		if path_is_synchronized(event.path) {
			access = "access through a synchronized field"
		}
		errorf(
			k.c, event.span, "L0511", conflicting,
			access, root_label(root), path_is_synchronized(loan.path) ? "exclusive" : capability_text(loan.mutable, loan.reserved), loan.what,
		)
	}
	add_borrow_notes(state, event.span, root, loan, later)
	if !merged && indexed_at_run_time(k.c, root, event, loan) {
		add_notef(k.c, NO_SPAN, "elements of %s chosen by an index known only when the program runs may be the same one", root_label(root))
	}
	if event.owned_only {
		add_notef(
			k.c, root.span,
			"%s is `@(synchronized)`, which covers each access to it but not how long the storage it owns lasts, and the write may release that storage",
			root_label(root),
		)
	}
	note_last_use_move(k.c, event.verb)
}

// Whether an access and a pointer are to elements of one array, one of which an index
// chooses at run time. A slice's bounds may leave its range as unknown and are no index.
@(private = "file")
indexed_at_run_time :: proc(c: ^Compiler, root: Prov_Root, event: Prov_Event, loan: Prov_Loan) -> bool {
	sym := symbol_of(c, root.symbol)
	written := event.span.file == NO_FILE ? "" : c.sources[event.span.file].text[event.span.lo:event.span.hi]
	if sym == nil || loan.what != "pointer" || strings.contains(written, ":") {
		return false
	}
	for index in 0 ..< min(len(event.path), len(loan.path)) {
		if event.path[index].kind == .Wild || loan.path[index].kind == .Wild {
			at, _ := prov_type_along(c, sym.type, loan.path[:index])
			kind := underlying_kind(c, at)
			return kind == .Array || kind == .Dynamic_Array
		}
	}
	return false
}

// An access in the body of the `foreach` over what it reaches, which lends the loop its
// elements until the loop ends, or until the last use of one where the loop is left.
@(private = "file")
report_loop_conflict :: proc(state: ^Prov_Solve, event: Prov_Event, access: Access_Kind, root: Prov_Root, loan: Prov_Loan, later: Span) {
	c := state.k.c
	label := root_label(root)
	verb := event.verb
	if verb == "" {
		verb = access == .Read ? "read" : access == .Write ? "written" : "invalidated"
	}
	over := state.diagnostic_precision != {} ? "a `foreach` that may be over it" : len(loan.path) > 0 ? "the `foreach` over part of it" : "the `foreach` over it"
	errorf(
		c, event.span, access == .Invalidate ? "L0512" : "L0511", "%s cannot be %s here: %s%s is still running",
		label, verb, over, loan.mutable ? " with `&mut`" : "",
	)
	add_notef(c, loan.span, "the loop borrows %s here until it ends; %s it before or after the loop", label, access == .Read ? "read" : "change")
	if later != loan.span && later != event.span {
		add_use_note(state, later)
	}
	note_last_use_move(c, event.verb)
}

// A move the program did not write needs saying where it came from.
@(private = "file")
note_last_use_move :: proc(c: ^Compiler, verb: string) {
	switch verb {
	case LAST_USE_VERB:
		add_notef(c, NO_SPAN, "a copy of a local that nothing reads afterwards moves it; write `.clone()` to copy it instead")
	case RETURNED_VERB:
		add_notef(c, NO_SPAN, "a `return` transfers a local its value is built from; write `.clone()` to return a copy")
	}
}

@(private = "file")
report_suspended_reborrow :: proc(
	state: ^Prov_Solve,
	event: Prov_Event,
	reborrow: Prov_Reborrow,
	later: Span,
) {
	k := state.k
	source := state.graph.prov_slots[reborrow.source]
	derived := state.graph.prov_slots[reborrow.derived]
	capability := capability_text(reborrow.mutable, reborrow.reserved)
	// A place, or a temporary, used through a binding that views it. A slice
	// literal's element has a description rather than a name.
	name := used_name(event.name if event.name != "" else source.name)
	if event.name == "" && source.kind == .Literal {
		name = source.name
	}
	covers := state.diagnostic_precision != {} ? " that may cover this place" : ""
	errorf(k.c, event.span, "L0641", "%s cannot be used here: a %s reborrow of it%s is still in use", name, capability, covers)
	if derived.name != "" {
		add_notef(k.c, reborrow.span, "`%s` reborrows it %s here", derived.name, reborrow.mutable ? "mutably" : "read-only")
	} else {
		add_notef(k.c, reborrow.span, "the %s reborrow is taken here", capability)
	}
	add_use_note(state, later, reborrow.reserved)
}

// A carrier used for a place a borrow through another carrier still holds,
// as `h` for `h^.count += 1` while `count := &mut h^.count` is in use.
@(private = "file")
report_place_borrowed :: proc(state: ^Prov_Solve, event: Prov_Event, loan: Prov_Place_Loan, carrier: int, later: Span) {
	k := state.k
	name := used_name(event.name if event.name != "" else carrier_name(state, carrier))
	capability := capability_text(loan.mutable, loan.reserved)
	// As in `report_borrow_conflict`.
	covers := state.diagnostic_precision != {} ? " that may cover this place" : ""
	errorf(k.c, event.span, "L0641", "%s cannot be used here: a %s reborrow of it%s is still in use", name, capability, covers)
	add_notef(k.c, loan.span, "the %s reborrow of `%s` is taken here", capability, loan.place)
	add_use_note(state, later, loan.reserved)
}

// How a message starts that says a carrier called `name` cannot be used: one read out of
// a place has none.
@(private = "file")
used_name :: proc(name: string) -> string {
	return name == "" ? "this value" : fmt.tprintf("`%s`", name)
}

// A carrier's name, or for a temporary reborrowed from one, as the read-only
// reborrow of `p^` that `p^^[1]` reads through, the name of what it reborrows.
@(private = "file")
carrier_name :: proc(state: ^Prov_Solve, carrier: int) -> string {
	graph := state.graph
	at := carrier
	for _ in 0 ..< len(graph.reborrows) + 1 {
		if graph.prov_slots[at].name != "" {
			return graph.prov_slots[at].name
		}
		link := first_reborrow_into(graph, at) or_break
		at = link.source
	}
	return ""
}

// The first reborrow made into `slot`.
@(private = "file")
first_reborrow_into :: proc(graph: ^Flow_Graph, slot: int) -> (link: Prov_Reborrow, found: bool) {
	deriving := prov_reborrows_deriving(graph, slot)
	first, _ := prov_next_reborrow(graph, &deriving) or_return
	return first^, true
}

@(private = "file")
report_root_outlived :: proc(state: ^Prov_Solve, event: Prov_Event, loan: Prov_Loan, later: Span) {
	k := state.k
	root := state.graph.roots[int(loan.root)]
	label := root_label(root)
	// As in `report_borrow_conflict`.
	used := state.diagnostic_precision != {} ? "may be used" : "is used"
	// Points at the later use: the storage ends at no written operation.
	span := later.file == NO_FILE ? event.span : later
	if root.symbol == INVALID_SYMBOL {
		errorf(k.c, span, "L0513", "this %s %s after %s has ended", loan.what, used, label)
	} else {
		errorf(k.c, span, "L0513", "this %s %s after %s, the %s it borrows, has ended", loan.what, used, label, root_noun(state.graph, root))
	}
	if root.span.file != NO_FILE {
		if root.kind == .Temporary && root.extended {
			add_notef(k.c, root.span, "%s is kept until the end of the block that created it", label)
		} else if root.kind == .Temporary {
			add_notef(k.c, root.span, "%s ends with the statement that created it", label)
		} else if root_is_step(state.graph, root) {
			add_step_note(state, root)
		} else {
			add_notef(k.c, root.span, "%s is declared here and ends with its scope", label)
		}
	}
	add_notef(k.c, loan.span, "the %s is created here", loan.what)
	// design.md "Task borrows and the join": the block's own
	// locals end before its join.
	if later_is_task_hold(state, later) {
		add_notef(
			k.c, later,
			"a task holds the %s until this `parallel` block joins, after its own locals end; declare the storage before the block, or spawn from a `parallel` block nested after it",
			loan.what,
		)
	}
}

// Whether a later use is a `parallel` block's join, which holds what its tasks hold.
@(private = "file")
later_is_task_hold :: proc(state: ^Prov_Solve, later: Span) -> bool {
	for scope in state.graph.task_slots {
		if sym := symbol_of(state.k.c, scope); sym != nil && sym.span == later {
			return true
		}
	}
	return false
}

@(private = "file")
add_root_notes :: proc(state: ^Prov_Solve, root: Prov_Root, loan: Prov_Loan) {
	if root_is_step(state.graph, root) {
		add_step_note(state, root)
	} else if root.symbol != INVALID_SYMBOL && root.span.file != NO_FILE {
		lent := root_is_lent_parameter(state.k.c, root)
		add_notef(state.k.c, root.span, "%s is %s", root_label(root), lent ? "a parameter, lent only for the call" : "declared here")
	}
	// What a parameter was given is borrowed before the call.
	if loan.span != root.span {
		add_notef(state.k.c, loan.span, "the %s is created here", loan.what)
	}
}

// design.md "By-reference iteration": what an `&mut` element lends ends with its step.
@(private = "file")
add_step_note :: proc(state: ^Prov_Solve, root: Prov_Root) {
	add_notef(
		state.k.c, root.span,
		"%s names an element for one step of this loop, and what is borrowed from it ends with the step; borrow the element by its index to keep the borrow",
		root_label(root),
	)
}

// design.md "Procedure result contracts": a loan created in the arguments of a
// call through a type with no result contract reached the result only because
// that type states no bound. Names the innermost such call.
@(private = "file")
add_plain_call_note :: proc(state: ^Prov_Solve, loan: Prov_Loan) {
	found: ^Expr_Call
	for call in state.graph.plain_calls {
		if call.span.file == loan.span.file && call.span.lo <= loan.span.lo && loan.span.hi <= call.span.hi &&
		   (found == nil || call.span.hi - call.span.lo < found.span.hi - found.span.lo) {
			found = call
		}
	}
	if found != nil {
		add_notef(
			state.k.c, found.span,
			"a call through `%s` may return a borrow of any argument, because that type states no result bound; `@(escape=none)` on a parameter excludes it",
			type_name(state.k.c, call_proc_type(state.k.c, found)),
		)
	}
}

@(private = "file")
add_borrow_notes :: proc(state: ^Prov_Solve, span: Span, root: Prov_Root, loan: Prov_Loan, later: Span) {
	k := state.k
	if root.symbol != INVALID_SYMBOL && root.span.file != NO_FILE {
		add_notef(
			k.c,
			root.span,
			"%s is the %s %s",
			root_label(root),
			root_noun(state.graph, root),
			loan.what == "borrow" ? "borrowed" : fmt.tprintf("this %s borrows", loan.what),
		)
	}
	// A borrow a loop takes again, while what an earlier step took is still held.
	again := loan.span == span && block_reaches(state.graph, state.reporting.block, state.reporting.block)
	add_notef(k.c, loan.span, "the %s is created here%s", loan.what, again ? " too, on an earlier step of the loop" : "")
	add_use_note(state, later, loan.reserved)
}

// How a diagnostic names a borrow's capability. One reserved is read-only until
// what it is reserved for (design.md "Weakening and reborrows").
@(private = "file")
capability_text :: proc(mutable: bool, reserved: Prov_Reservation) -> string {
	return reserved != .None ? "reserved" : mutable ? "mutable" : "read-only"
}

// The later use keeping a borrow live. One at a declaration is that local's
// `drop` hook, run when its scope ends.
@(private = "file")
add_use_note :: proc(state: ^Prov_Solve, later: Span, reserved := Prov_Reservation.None) {
	if later.file == NO_FILE {
		return
	}
	// design.md "Weakening and reborrows": the use is what it is reserved for.
	switch reserved {
	case .None:
	case .Call:
		add_notef(state.k.c, later, "and is reserved until this call starts: its place may be read until then, not written")
		return
	case .Place:
		add_notef(
			state.k.c, later,
			"and is reserved while this is evaluated, since a write could free the storage the place was found in: bind this to a local first",
		)
		return
	case .Destination:
		add_notef(
			state.k.c, later,
			"and is reserved until it is written, since this write runs code that could free the storage it was prepared in: write it in a statement of its own",
		)
		return
	}
	if later_is_task_hold(state, later) {
		add_notef(state.k.c, later, "and a task holds it until this `parallel` block joins, which keeps it live")
		return
	}
	if state.graph.scope_drops[later] {
		add_notef(state.k.c, later, "and is still used when this is dropped at the end of its scope, which keeps it live")
	} else {
		add_notef(state.k.c, later, "and is still used here, which keeps it live")
	}
}

// A stored borrow must still be valid for as long as its destination lives.
@(private = "file")
check_retention :: proc(state: ^Prov_Solve, event: Prov_Event) {
	graph := state.graph
	// Written through a carrier (`p^.view`): the destinations are its loans' roots,
	// live or not.
	if len(event.into) > 0 {
		// A destination a symbol names is reported before what it already holds.
		seen := make(map[Root_Id]bool, context.temp_allocator)
		types, any := carried_types(state.k.c, event.carried, context.temp_allocator)
		for named in ([2]bool{true, false}) {
			it := slots_loans(state, event.into)
			for slot, index in next_live_loan(&it) {
				target := graph.loans[index].root
				destination := graph.roots[int(target)]
				// A view leads to what its subject only reads as well, and a parameter's
				// content to what it holds, which is written only where its type can be.
				if destination.kind != .Param ? !loan_may_be_stored_in(state.k.c, graph, index) : graph.loans[index].content && only_reads_content(state.k.c, destination) {
					continue
				}
				if !content_loan_may_take(state.k.c, graph, graph.loans[index], types, any) {
					continue
				}
				if seen[target] || (destination.symbol != INVALID_SYMBOL) != named {
					continue
				}
				seen[target] = true
				into := retain_kind_for_place(state.k.c, destination, graph.loans[index].path)
				if into != .None && report_retention(state, event, into, target, destination, state.precision.now[slot]) {
					return
				}
			}
		}
		return
	}
	destination := Prov_Root{symbol = INVALID_SYMBOL}
	if event.root != NO_ROOT {
		destination = graph.roots[int(event.root)]
	}
	report_retention(state, event, event.retain, event.root, destination)
}

// Whether nothing can be written through what the parameter `root` stands for holds.
@(private = "file")
only_reads_content :: proc(c: ^Compiler, root: Prov_Root) -> bool {
	sym := symbol_of(c, root.symbol)
	return sym != nil && !prov_type_is_written_through(c, sym.type)
}

// design.md "Retaining a borrow": a call that stores through what its
// argument holds may leave any borrow it moves in any storage reached there that can
// hold it (`rearrange_carriers`), so the borrow must outlive that storage.
@(private = "file")
check_rearranged :: proc(state: ^Prov_Solve, event: Prov_Event) {
	if !event.rearranged.through_held {
		return
	}
	graph := state.graph
	c := state.k.c
	destinations, loss := held_destinations(state, event)
	every := [1]Moved_Carrier{{INVALID_TYPE, INVALID_TYPE}}
	moves := event.rearranged.any ? every[:] : event.rearranged.types
	sources := make([dynamic]int, context.temp_allocator)
	for index in destinations {
		loan := graph.loans[index]
		destination := graph.roots[int(loan.root)]
		into := retain_kind_for_place(c, destination, loan.path)
		if into == .None {
			continue
		}
		clear(&sources)
		for moved in moves {
			if !loan_may_hold(c, loan, destination, moved.into) {
				continue
			}
			for slot in state.rearranged {
				if carrier_may_land_in(c, moved.from, slot_carrier_type(graph, slot)) {
					append_unique(&sources, slot)
				}
			}
		}
		stored := event
		stored.sources = sources[:]
		if report_retention(state, stored, into, loan.root, destination, loss) {
			add_notef(c, event.span, "this call may move a borrow from one place its argument leads to into another")
			return
		}
	}
}

// Reports the first loan of the stored value that does not reach the
// destination; returns whether it did. `destination_loss` is the precision of
// the carrier that names the destination.
//
// design.md "Minimum provenance precision": a merged dependency may be the
// only reason the value looks like a borrow of that storage, or the carrier
// like one naming that destination, so the message says each may be so.
@(private = "file")
report_retention :: proc(
	state: ^Prov_Solve,
	event: Prov_Event,
	into: Retain_Kind,
	target: Root_Id,
	destination: Prov_Root,
	destination_loss: Precision_Loss = {},
) -> bool {
	graph := state.graph
	borrows := state.diagnostic_precision != {} ? "may borrow" : "borrows"
	stored := destination_loss != {} ? ", where it may be stored" : ""
	it := slots_loans(state, event.sources)
	for _, index in next_live_loan(&it) {
		loan := graph.loans[index]
		root := graph.roots[int(loan.root)]
		// Storing into the same storage is not retention. A parameter has two
		// roots (entry loan and places), so compare the symbol too. A new
		// borrow of a parameter's own storage is, since the caller's root would
		// then borrow itself; so is one of a by-value parameter's frame storage
		// stored in what a carrier inside that parameter leads to.
		names_same := root.symbol != INVALID_SYMBOL && root.symbol == destination.symbol
		same := loan.root == target || names_same && root.kind == .Param
		if same && (root.kind != .Param || loan.content) {
			continue
		}
		if root.kind == .Param {
			sym := symbol_of(state.k.c, root.symbol)
			if lending, packs := param_symbol_pack_lending(state.k.c, sym); packs && loan_names_lent_value(loan, lending) {
				lends, reaches, _ := pack_lent_phrases(lending)
				errorf(
					state.k.c, event.span, "L0646",
					"`%s` %s, so %s %s%s",
					identifier_text(state.k.c, sym.name), lends, reaches, retain_destination(event, destination), stored,
				)
				state.diagnostic_precision |= destination_loss
				add_root_notes(state, root, loan)
				return true
			}
			if parameter_allows_retention(state, root, into) {
				continue
			}
			errorf(
				state.k.c, event.span, "L0646",
				"this %s %s %s, which is not written `@(escape=%s)`, so it cannot reach %s%s",
				loan.what, borrows, root_phrase(root), escape_level_name(retain_kind_level(into)), retain_destination(event, destination), stored,
			)
		} else {
			if root_satisfies_retention(root.kind, into) || root_names_source(graph, root) {
				continue
			}
			errorf(
				state.k.c, event.span, "L0647",
				"this %s %s %s, which does not outlive %s%s%s: %s",
				loan.what, borrows, root_phrase(root), names_same ? "what is reached through " : "",
				retain_destination(event, destination), stored, retain_kind_text(into),
			)
		}
		state.diagnostic_precision |= destination_loss
		add_root_notes(state, root, loan)
		// design.md "@(cross_thread)": this is why one cannot reach a thread.
		if root.kind == .Thread_Local && into == .Process {
			add_notef(state.k.c, root.span, "each thread has its own `thread_local` storage, which ends with that thread")
		}
		return true
	}
	return false
}

// The destination place, or the callee parameter that may keep the borrow.
@(private = "file")
retain_destination :: proc(event: Prov_Event, destination: Prov_Root) -> string {
	if destination.symbol != INVALID_SYMBOL && destination.name != "" {
		return fmt.tprintf("`%s`", destination.name)
	}
	// A root no symbol names describes itself, as what a global already holds.
	return event.verb != "" ? event.verb : destination.name
}

@(private = "file")
parameter_allows_retention :: proc(state: ^Prov_Solve, root: Prov_Root, into: Retain_Kind) -> bool {
	sym := symbol_of(state.k.c, root.symbol)
	if sym == nil {
		return false
	}
	return sym.escape >= retain_kind_level(into)
}
