// design.md "Borrows between globals": a body may leave one global borrowing storage that
// another owns, as `shared = table[:]` does, and a body that runs later may release that
// storage, or use the borrow after it was released, with no statement of its own to show it.
//
// A body begins with each global holding what any body may have left there, but for `main`
// and a test, before which none ran. Such a standing borrow says that its storage must last, and
// nothing of who may read or write it: only what releases the storage conflicts with it.
// So this is a check of its own (`Flow_Mode.Prov_Standing`), of the bodies that may use one
// of the globals, and most programs have none.
package lokec

import "core:mem"
import "core:slice"

// A borrow some body leaves in the global `holder`: at the path of its `slot`th carrier, of
// the storage at `path` in the global `root`, or with `contents`, of what `root` holds.
@(private)
Standing_Borrow :: struct {
	holder:   Symbol_Id,
	slot:     int,
	root:     Symbol_Id,
	contents: bool,
	path:     []Proj_Step,
	mutable:  bool,
	what:     string,
	span:     Span, // where it was taken
}

// Storage at `path` in the global `root` may be released. In each global of `replaced`,
// nothing that was there when the body or call began is there afterwards. With `callback`,
// only a callback the body was given may do so.
@(private)
Standing_Release :: struct {
	root:     Symbol_Id,
	path:     []Proj_Step,
	replaced: []Symbol_Id,
	callback: bool,
}

// What a body does with the globals that hold a standing borrow and with what they borrow:
// the globals it may use what it began with of, the storage it may release, and the globals
// that hold nothing they began with once it returns. What only a callback it was given may
// do is apart, as a call that passes one says which.
@(private)
Standing_Summary :: struct {
	settled:       bool,
	uses:          [dynamic]Symbol_Id,
	callback_uses: [dynamic]Symbol_Id,
	releases:      [dynamic]Standing_Release,
	replaced:      [dynamic]Symbol_Id,
	returns:       bool,
}

// `Prov_Event.standing`: a call, which uses what `uses` hold and does `releases`, or the end
// of the body, where every slot of `Prov_State.standing_slots` is left to a later one.
@(private)
Standing_Event :: struct {
	uses:          []int,
	callback_uses: []int,
	releases:      []Standing_Release,
	left:          ^[dynamic]Standing_Slot,
}

// A slot of global storage in one body's graph.
@(private)
Standing_Slot :: struct {
	slot:   int,
	global: Symbol_Id,
	index:  int, // among the global's carriers
}

@(private)
Standing_Program :: struct {
	borrows:   []Standing_Borrow,
	of:        map[Symbol_Id][dynamic]int, // by holder, its indices in `borrows`
	roots:     map[Symbol_Id]bool,
	summaries: []Standing_Summary, // as `Effect_Program.bodies`
	allocator: mem.Allocator,
	// Of the body being checked: what it is found to do, the bodies that was read from, and
	// where a conflict is. None ran before the program's `entry`, which no other calls, and
	// code that is not in the program may call one that is `open`.
	summary:   Standing_Summary,
	consulted: ^map[int]bool,
	conflicts: [dynamic]Span,
	entry:     bool,
	open:      bool,
}

// ------------------------------------------------- what bodies leave in globals --

// Each borrow of another global's storage that this body leaves in a global, at any point.
@(private)
note_standing_borrows :: proc(state: ^Prov_Solve, event: Prov_Event) {
	graph := state.graph
	#partial switch event.kind {
	case .Def, .Publish, .Retain, .Rearrange, .Load:
	case:
		return
	}
	for entry in graph.standing_slots {
		if event.kind == .Def && event.slot != entry.slot { continue }
		it := slots_loans(state, {entry.slot})
		for _, index in next_live_loan(&it) {
			loan := graph.loans[index]
			root := graph.roots[int(loan.root)]
			contents := root.symbol == INVALID_SYMBOL
			from := contents ? root.origin : root.symbol
			if root.kind != .Static && root.kind != .Thread_Local || from == INVALID_SYMBOL || contents && from == entry.global {
				continue
			}
			path := contents ? nil : loan.path
			known := false
			for left in graph.standing_left {
				known ||= left.holder == entry.global && left.slot == entry.index && left.root == from && left.contents == contents && same_path(left.path, path)
			}
			if !known {
				append(&graph.standing_left, Standing_Borrow{entry.global, entry.index, from, contents, path, loan.mutable, loan.what, loan.span})
			}
		}
	}
}

@(private)
clone_standing_borrows :: proc(borrows: []Standing_Borrow, allocator: mem.Allocator) -> []Standing_Borrow {
	out := slice.clone(borrows, allocator)
	for &borrow in out { borrow.path = slice.clone(borrow.path, allocator) }
	return out
}

@(private = "file")
same_path :: proc(a, b: []Proj_Step) -> bool {
	return len(a) == len(b) && slice.equal(a, b)
}

// The borrows that stand between bodies: those the bodies of `left` leave, what each global
// holds of another's among them, of storage that something can release.
@(private = "file")
standing_program :: proc(c: ^Compiler, left: [][]Standing_Borrow, allocator: mem.Allocator) -> ^Standing_Program {
	all := make([dynamic]Standing_Borrow, allocator)
	add :: proc(all: ^[dynamic]Standing_Borrow, borrow: Standing_Borrow) {
		for known in all {
			if known.holder == borrow.holder && known.slot == borrow.slot && known.root == borrow.root &&
			   known.contents == borrow.contents && same_path(known.path, borrow.path) {
				return
			}
		}
		append(all, borrow)
	}
	for borrows in left {
		for borrow in borrows { add(&all, borrow) }
	}
	for index := 0; index < len(all); index += 1 {
		borrow := all[index]
		if !borrow.contents { continue }
		// What `root` holds may grow as others are followed.
		for from := 0; from < len(all); from += 1 {
			held := all[from]
			if held.holder != borrow.root || held.contents { continue }
			held.holder, held.slot = borrow.holder, borrow.slot
			before := len(all)
			add(&all, held)
			if len(all) > before { index = -1 }
		}
		if index < 0 { continue }
	}
	program := new(Standing_Program, allocator)
	program.allocator = allocator
	program.of = make(map[Symbol_Id][dynamic]int, allocator)
	program.roots = make(map[Symbol_Id]bool, allocator)
	kept := make([dynamic]Standing_Borrow, allocator)
	for borrow in all {
		if borrow.contents || !type_is_managed(c, symbol_of(c, borrow.root).type) ||
		   !storage_is_owned(c, symbol_of(c, borrow.root).type, borrow.path, standing_views(c, borrow)) {
			continue
		}
		if borrow.holder not_in program.of {
			program.of[borrow.holder] = make([dynamic]int, allocator)
		}
		append(&program.of[borrow.holder], len(kept))
		program.roots[borrow.root] = true
		append(&kept, borrow)
	}
	program.borrows = kept[:]
	return program
}

// The types of what a standing borrow may point at, empty where that is not known.
@(private = "file")
standing_views :: proc(c: ^Compiler, borrow: Standing_Borrow) -> []Type_Id {
	type := symbol_of(c, borrow.holder).type
	if type_is_carrier(c, type) {
		return carrier_views(c, type, context.temp_allocator)
	}
	shape := carrier_shape(c, type)
	if borrow.slot >= len(shape) || shape[borrow.slot].truncated {
		return nil
	}
	return carrier_views(c, shape[borrow.slot].type, context.temp_allocator)
}

// ------------------------------------------------------- what an access releases --

// How far down `path` in a value of `type` lies inside it, its fields, variants, and fixed
// array elements, and the type there.
@(private = "file")
inline_part :: proc(c: ^Compiler, type: Type_Id, path: []Proj_Step) -> (length: int, at: Type_Id) {
	at = type
	for step, index in path {
		kind := underlying_kind(c, at)
		if kind != .Struct && kind != .Union && kind != .Array || shared_payload_type(c, at) != INVALID_TYPE {
			return index, at
		}
		next, named := prov_type_along(c, at, {step})
		if named == 0 {
			return index, at
		}
		at = next
	}
	return len(path), at
}

// Whether a borrow at `path`, whose end is of type `at`, may be of what the place there owns
// and not of the place: it views no value of that type, or may view another one inside.
@(private = "file")
views_inside :: proc(c: ^Compiler, at: Type_Id, views: []Type_Id) -> bool {
	if !type_is_managed(c, at) {
		return false
	}
	for view in views {
		if type_underlying(c, view) == type_underlying(c, at) {
			places := type_places_within(c, at, view)
			return places.merged || len(places.paths) > 1
		}
	}
	return true
}

// Whether what a borrow at `path` views in a value of `type` is storage the value owns
// outside itself, which a write can release.
@(private = "file")
storage_is_owned :: proc(c: ^Compiler, type: Type_Id, path: []Proj_Step, views: []Type_Id) -> bool {
	length, at := inline_part(c, type, path)
	return length < len(path) || views_inside(c, at, views)
}

// Whether a write of the place at `written` in a value of `type`, or a mutable borrow of it,
// may release the storage that a borrow at `path` views: it is of an owner of that storage, or
// of what holds one. Writing an element releases what that element owns, and not the array.
@(private = "file")
write_releases :: proc(c: ^Compiler, type: Type_Id, written, path: []Proj_Step, views: []Type_Id) -> bool {
	place, named := prov_type_along(c, type, written)
	if named == len(written) && !type_is_managed(c, place) || !paths_overlap(written, path) {
		return false
	}
	at, done := type, 0
	for {
		length, owner := inline_part(c, at, path[done:])
		done += length
		if done >= len(path) {
			return views_inside(c, owner, views)
		}
		if len(written) <= done {
			return true
		}
		next, along := prov_type_along(c, owner, path[done:][:1])
		if along == 0 {
			return true
		}
		at = next
		done += 1
	}
}

// ------------------------------------------------------------------- the events --

// The slots of the global `id` in `graph`, one for each carrier it holds.
@(private)
prov_global_slots :: proc(graph: ^Flow_Graph, id: Symbol_Id) -> []int {
	if slot, is_carrier := prov_slot_for_symbol(graph, id); is_carrier {
		return prov_one(graph, slot)
	}
	return prov_content_slots(graph, id)
}

// Notes that `slot` is of the global `id`, its `index`th carrier, and in the check of
// standing borrows, that it begins with those that bodies leave there.
@(private)
prov_enter_global_slot :: proc(graph: ^Flow_Graph, id: Symbol_Id, slot, index: int) {
	append(&graph.standing_slots, Standing_Slot{slot, id, index})
	program := graph.k.c.standing
	if graph.mode != .Prov_Standing || program.entry {
		return
	}
	// Named first: ranging over an entry that is not there reads through its address.
	left := program.of[id]
	for borrow in left {
		if program.borrows[borrow].slot == index {
			append(&graph.entry_defs, Prov_Entry_Def{slot = slot, loan = prov_standing_loan(graph, borrow)})
		}
	}
}

@(private = "file")
prov_standing_loan :: proc(graph: ^Flow_Graph, index: int) -> Loan_Id {
	if loan, found := graph.standing_loans[index]; found {
		return loan
	}
	borrow := graph.k.c.standing.borrows[index]
	loan := prov_new_loan(graph, prov_root_for_symbol(graph, borrow.root), borrow.path, borrow.mutable, borrow.span, borrow.what)
	graph.standing_loans[index] = loan
	return loan
}

// What the bodies leave in the carriers of the global `id`: in all of them, or in its
// `carrier`th.
@(private)
prov_standing_content :: proc(graph: ^Flow_Graph, id: Symbol_Id, span: Span, carrier := -1) -> []int {
	if graph.mode != .Prov_Standing {
		return nil
	}
	out: []int
	program := graph.k.c.standing
	left := program.of[id]
	for index in left {
		if carrier < 0 || program.borrows[index].slot == carrier {
			slot := prov_temp_slot(graph)
			prov_emit(graph, Prov_Event{kind = .Def, slot = slot, loan = prov_standing_loan(graph, index), span = span})
			out = prov_join(graph, out, prov_one(graph, slot))
		}
	}
	return out
}

// A call, written or implicit, in the check of standing borrows: it uses what some globals
// hold, may release storage, and leaves in each global it may write what bodies leave there.
@(private)
prov_standing_call :: proc(graph: ^Flow_Graph, target: Effect_Call, span: Span, name: string) {
	c := graph.k.c
	program := c.standing
	summary, passed := standing_call_summary(c, graph.literal.symbol, target)
	slots_of :: proc(graph: ^Flow_Graph, globals: []Symbol_Id) -> []int {
		out: []int
		for global in globals { out = prov_join(graph, out, prov_global_slots(graph, global)) }
		return out
	}
	// A callback may run after all that the callee does itself.
	for uses, after in ([2]Standing_Summary{summary, passed}) {
		event := new(Standing_Event, graph.alloc)
		event.uses, event.callback_uses = slots_of(graph, uses.uses[:]), slots_of(graph, uses.callback_uses[:])
		if after == 0 { event.releases = slice.clone(summary.releases[:], graph.alloc) }
		if len(event.uses) > 0 || len(event.callback_uses) > 0 || len(event.releases) > 0 {
			prov_emit(graph, Prov_Event{kind = .Standing, standing = event, span = span, verb = name})
		}
	}
	for global in effect_call_writes(c, graph.literal.symbol, target) {
		if global not_in program.of { continue }
		for slot, index in prov_global_slots(graph, global) {
			sources := prov_standing_content(graph, global, span, index)
			if !slice.contains(summary.replaced[:], global) {
				sources = prov_join(graph, prov_one(graph, slot), sources)
			}
			prov_emit(graph, Prov_Event{kind = .Def, slot = slot, loan = NO_LOAN, sources = sources, span = span})
		}
	}
}

// The end of the body: what each global holds is left to a later one.
@(private)
prov_standing_end :: proc(graph: ^Flow_Graph) {
	if graph.mode == .Prov_Standing {
		if graph.k.c.standing.open {
			// In the order of the borrows, so the one a conflict names is always the same.
			for borrow in graph.k.c.standing.borrows { _ = prov_global_slots(graph, borrow.holder) }
		}
		event := new(Standing_Event, graph.alloc)
		event.left = &graph.standing_slots
		prov_emit(graph, Prov_Event{kind = .Standing, standing = event})
	}
}

// ------------------------------------------------------------------- summaries --

// All that a call may do, of each body it may run, and of that, what the callbacks it passes
// may.
@(private = "file")
standing_call_summary :: proc(c: ^Compiler, body: Symbol_Id, target: Effect_Call) -> (all, passed: Standing_Summary) {
	all, passed = standing_summary_make(context.temp_allocator), standing_summary_make(context.temp_allocator)
	known := call_parts(c, body, target, open = false)
	for part in call_parts(c, body, target, open = true) {
		summary := standing_body_summary(c, part.body)
		if !summary.settled {
			continue // a recursion not yet settled adds nothing
		}
		// What runs a callback this body was given itself is its caller's to say.
		received := !slice.contains(known, part)
		join_standing(&all, summary, part.whole, received, only = part.callback < 0)
		if part.callback >= 0 {
			join_standing(&passed, summary, part.whole, received, only = false)
		}
	}
	return
}

@(private = "file")
standing_body_summary :: proc(c: ^Compiler, index: int) -> Standing_Summary {
	c.standing.consulted[index] = true
	program := &c.effect_program
	supplied := index - (len(program.bodies) - len(program.supplied))
	if supplied < 0 {
		return c.standing.summaries[index]
	}
	// One the compiler supplies does nothing with a global itself.
	out := standing_summary_make(context.temp_allocator)
	if out.settled = c.standing.summaries[index].settled; out.settled {
		return out // reached again from what it runs
	}
	c.standing.summaries[index].settled = true
	defer c.standing.summaries[index].settled = false
	for call in program.supplied[supplied].calls {
		for part in call_parts(c, program.bodies[index].symbol, call, open = true) {
			join_standing(&out, standing_body_summary(c, part.body), part.whole, false, only = false)
		}
	}
	out.settled = true
	return out
}

@(private = "file")
standing_summary_make :: proc(allocator: mem.Allocator) -> Standing_Summary {
	return {
		uses = make([dynamic]Symbol_Id, allocator), callback_uses = make([dynamic]Symbol_Id, allocator),
		releases = make([dynamic]Standing_Release, allocator), replaced = make([dynamic]Symbol_Id, allocator),
	}
}

// Adds to `into` what `from` may do beside it, with the callbacks it was given or without, all
// of it as a callback's when `received`. What it replaces is replaced only where every body
// that may run in its place replaces it, and `only` one of those counts.
@(private = "file")
join_standing :: proc(into: ^Standing_Summary, from: Standing_Summary, whole, received, only: bool) {
	for global in from.uses { append_unique(received ? &into.callback_uses : &into.uses, global) }
	for release in from.releases {
		if whole || !release.callback {
			release := release
			release.callback = received
			add_standing_release(into, release, context.temp_allocator)
		}
	}
	if whole {
		for global in from.callback_uses { append_unique(received ? &into.callback_uses : &into.uses, global) }
	}
	if !only || from.settled && !from.returns {
		return
	}
	if !into.returns {
		into.returns = true
		append(&into.replaced, ..from.replaced[:])
		return
	}
	for index := len(into.replaced) - 1; index >= 0; index -= 1 {
		if !slice.contains(from.replaced[:], into.replaced[index]) { unordered_remove(&into.replaced, index) }
	}
}

// Returns whether `into` says more afterwards.
@(private = "file")
add_standing_release :: proc(into: ^Standing_Summary, release: Standing_Release, allocator: mem.Allocator) -> bool {
	for &known in into.releases {
		if known.root != release.root || known.callback != release.callback || !same_path(known.path, release.path) { continue }
		both := make([dynamic]Symbol_Id, allocator)
		for global in known.replaced {
			if slice.contains(release.replaced, global) { append(&both, global) }
		}
		grew := len(both) < len(known.replaced)
		known.replaced = both[:]
		return grew
	}
	added := release
	added.path, added.replaced = slice.clone(release.path, allocator), slice.clone(release.replaced, allocator)
	append(&into.releases, added)
	return true
}

// ------------------------------------------------------------------- the check --

// A write that may release storage a standing borrow is of, and the end of a body. What a
// global still holds then is its caller's to judge, unless no body here calls this one.
@(private)
check_standing :: proc(state: ^Prov_Solve, event: Prov_Event, live: []Slot_Use, uses: []Span) {
	graph := state.graph
	#partial switch event.kind {
	case .Access:
		root := graph.roots[int(event.root)].symbol
		if event.access == .Read || event.keeps_storage || root not_in state.k.c.standing.roots { return }
		check_standing_release(state, event, {root = root, path = event.path}, live, uses)
	case .Standing:
		for release in event.standing.releases {
			if check_standing_release(state, event, release, live, uses) { return }
		}
		if event.standing.left != nil {
			note_standing_end(state)
		}
	}
}

@(private = "file")
check_standing_release :: proc(state: ^Prov_Solve, event: Prov_Event, release: Standing_Release, live: []Slot_Use, uses: []Span) -> (reported: bool) {
	graph := state.graph
	c := state.k.c
	type := symbol_of(c, release.root).type
	if place, named := prov_type_along(c, type, release.path); named == len(release.path) && !type_is_managed(c, place) {
		return false
	}
	replaced := make([dynamic]Symbol_Id, context.temp_allocator)
	append(&replaced, ..release.replaced)
	for entry in graph.standing_slots {
		if !global_survives(state, entry.global, live) { append_unique(&replaced, entry.global) }
	}
	program := c.standing
	add_standing_release(&program.summary, {release.root, release.path, replaced[:], release.callback}, program.allocator)
	for use, slot in live {
		held := graph.prov_slots[slot]
		if use == .None || slice.contains(release.replaced, held.symbol) || use == .Left && !program.open {
			continue
		}
		it := slots_loans(state, {slot})
		for _, index in next_live_loan(&it) {
			loan := graph.loans[index]
			if graph.roots[int(loan.root)].symbol != release.root { continue }
			views: []Type_Id
			if held.symbol in c.standing.of {
				for entry in graph.standing_slots {
					if entry.slot == slot { views = standing_views(c, Standing_Borrow{holder = entry.global, slot = entry.index}) }
				}
			} else if carrier := prov_held_in(graph, slot).type; carrier != INVALID_TYPE {
				views = carrier_views(c, carrier, context.temp_allocator)
			}
			if !write_releases(c, type, release.path, loan.path, views) { continue }
			released := event
			released.access, released.root = .Invalidate, loan.root
			append(&program.conflicts, event.span)
			report_borrow_conflict(state, released, loan, use == .Left ? NO_SPAN : uses[slot])
			if use == .Left {
				add_notef(c, held.span, "`%s` still holds it when this procedure ends, and what calls this one next may use it", held.name)
			} else if held.symbol in c.standing.of {
				add_notef(c, held.span, "`%s` may hold it from a procedure that ran before", held.name)
			}
			return true
		}
	}
	return false
}

// Whether the global `id` may still hold, at the end of the body, what it holds here and
// held when the body began.
@(private = "file")
global_survives :: proc(state: ^Prov_Solve, id: Symbol_Id, live: []Slot_Use) -> bool {
	for entry in state.graph.standing_slots {
		if entry.global == id && live[entry.slot] != .None && holds_what_it_began_with(state, entry) { return true }
	}
	return false
}

@(private = "file")
holds_what_it_began_with :: proc(state: ^Prov_Solve, entry: Standing_Slot) -> bool {
	graph := state.graph
	it := slots_loans(state, {entry.slot})
	for _, index in next_live_loan(&it) {
		if root := graph.roots[int(graph.loans[index].root)]; root.symbol == INVALID_SYMBOL && root.origin == entry.global { return true }
	}
	return false
}

@(private = "file")
note_standing_end :: proc(state: ^Prov_Solve) {
	here := standing_summary_make(context.temp_allocator)
	here.returns = true
	for entry in state.graph.standing_slots { append_unique(&here.replaced, entry.global) }
	for entry in state.graph.standing_slots {
		if at, found := slice.linear_search(here.replaced[:], entry.global); found && holds_what_it_began_with(state, entry) {
			unordered_remove(&here.replaced, at)
		}
	}
	join_standing(&state.k.c.standing.summary, here, true, false, only = true)
}

// ------------------------------------------------------------------- the driver --

// Reports each use of a borrow that one global held of another's storage after a call
// released it, beside what `reports` has of each body.
@(private)
check_standing_borrows :: proc(k: ^Checker, reports: []Body_Report) -> (finished: bool) {
	c := k.c
	allocator := context.temp_allocator
	left := make([][]Standing_Borrow, len(reports), allocator)
	for report, index in reports { left[index] = report.leaves }
	program := standing_program(c, left, allocator)
	if len(program.borrows) == 0 {
		return true
	}
	program.summaries = make([]Standing_Summary, len(c.effect_program.bodies), allocator)
	c.standing = program
	defer c.standing = nil

	relevant := make([]bool, len(reports), allocator)
	consulted := make([]map[int]bool, len(reports), allocator)
	for body, index in c.checked_bodies {
		if !body.clean { continue }
		at := c.effect_program.index_of[body.literal.symbol] or_continue
		whole := c.effect_program.whole[at]
		for globals in ([2][]Symbol_Id{whole.writes, whole.reads}) {
			for global in globals { relevant[index] ||= global in program.of || global in program.roots }
		}
		// What does nothing with one replaces nothing and returns.
		program.summaries[at] = standing_summary_make(allocator)
		program.summaries[at].settled, program.summaries[at].returns = !relevant[index], true
		consulted[index] = make(map[int]bool, allocator)
	}
	found := make([][]Diagnostic, len(reports), allocator)
	changed := make(map[int]bool, allocator)
	// The bodies checked as the program's first, and those others call, which are not.
	entered := make(map[int]bool, allocator)
	called := make(map[int]bool, allocator)
	for first := true; first || len(changed) > 0; first = false {
		grew := make(map[int]bool, allocator)
		for index in c.effect_program.callees_first {
			if !relevant[index] { continue }
			symbol := c.checked_bodies[index].literal.symbol
			at := c.effect_program.index_of[symbol]
			again := first || at in entered && at in called
			for body in consulted[index] { again ||= body in changed || body in grew }
			if !again { continue }
			if analysis_abandoned(c) { return false }
			for &d in found[index] { destroy_diagnostic(c, &d) }
			program.entry = at not_in called && starts_program(c, symbol_of(c, symbol))
			if program.entry { entered[at] = true } else { delete_key(&entered, at) }
			more: bool
			found[index], more = check_standing_body(k, c.checked_bodies[index].literal, at, &consulted[index], reports[index].diagnostics)
			if more { grew[at] = true }
			for body in consulted[index] {
				called[body] = true
				if body in entered { grew[body] = true }
			}
		}
		changed = grew
	}
	for diagnostics, index in found { reports[index].standing = diagnostics }
	return true
}

// Settles the summary of one body from those of what it calls, and returns what it reports
// and whether the summary grew.
@(private = "file")
check_standing_body :: proc(k: ^Checker, literal: ^Expr_Proc, at: int, consulted: ^map[int]bool, reported: []Diagnostic) -> (out: []Diagnostic, grew: bool) {
	c := k.c
	defer free_all(c.analysis_allocator)
	first := len(c.diagnostics)
	program := c.standing
	sym := symbol_of(c, literal.symbol)
	program.summary, program.consulted = standing_summary_make(program.allocator), consulted
	program.conflicts = make([dynamic]Span, context.temp_allocator)
	program.open = convention_is_foreign(type_of(c, sym.proc_type).convention)
	graph := build_flow_graph(k, literal, .Prov_Standing)
	solve_provenance(k, graph)
	summary := &program.summary
	for entry in graph.standing_slots {
		if block := graph.blocks[0]; block.live_entry != nil {
			#partial switch block_table_at(block.live_entry, entry.slot) {
			case .Used, .Kept: append_unique(&summary.uses, entry.global)
			case .Callback: append_unique(&summary.callback_uses, entry.global)
			}
		}
	}
	summary.settled = true
	known := program.summaries[at]
	grew = !known.settled || standing_grew(known, summary^)
	program.summaries[at] = summary^
	taken := take_diagnostics(c, first, context.temp_allocator)
	kept := make([dynamic]Diagnostic, program.allocator)
	for &d in taken {
		mine := d.code == "L0512" && slice.contains(program.conflicts[:], d.span)
		for other in reported { mine &&= other.span != d.span }
		if mine { append(&kept, d) } else { destroy_diagnostic(c, &d) }
	}
	return kept[:], grew
}

@(private = "file")
standing_grew :: proc(before, after: Standing_Summary) -> bool {
	if len(before.uses) != len(after.uses) || len(before.callback_uses) != len(after.callback_uses) || len(before.releases) != len(after.releases) ||
	   len(before.replaced) != len(after.replaced) || before.returns != after.returns {
		return true
	}
	for release, index in after.releases {
		if len(before.releases[index].replaced) != len(release.replaced) { return true }
	}
	return false
}
