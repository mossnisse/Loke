// design.md "Weakening and reborrows": a caller may give one read-only pointer or view
// twice, as `both(&p, &p)` does, and what it leads to keeps its capability. So in a body
// given two that may lead to one mutable carrier, a use through either is one through both.
//
// Such a body is checked again for each way its parameters may do so, as a caller that
// gives them that way runs it: it begins with one pointing at what the other lends
// (`prov_lend_twice`), and every rule then sees two copies of one pointer. A global the
// body names is one more place to point at: a caller may give `&kept`, or what a pointer in
// `kept` lends, and another body may have left one in a second global. What the body
// hands back and stores is of each apart, so its summary, its escape levels, and the first
// check take no part in this.
package lokec

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

// What the read-only pointers and views in a value of `type` point at, and those any
// number of loads below them, where that holds or leads to a mutable carrier.
@(private = "file")
type_lent_storage :: proc(c: ^Compiler, type: Type_Id) -> []Type_Id {
	if cached, found := c.lent_storage[type]; found {
		return cached
	}
	lent := make([dynamic]Type_Id, 0, 2, c.semantic_allocator)
	reached := make([dynamic]Type_Id, 0, 8, context.temp_allocator)
	append(&reached, type)
	for index := 0; index < len(reached); index += 1 {
		for leaf in type_carrier_leaves(c, reached[index], context.temp_allocator) {
			for below in carrier_views(c, leaf, context.temp_allocator) {
				append_unique(&reached, below)
				if !carrier_is_mutable(c, leaf) && type_holds_or_leads_to_mutable(c, below) {
					append_unique(&lent, below)
				}
			}
		}
	}
	c.lent_storage[type] = lent[:]
	return lent[:]
}

// The types of what a carrier of `type` views: one for a pointer or a slice, and for a
// `dyn` view each that the program converts to it. Printing makes its views of every type,
// and can write only through one whose `format` a program wrote.
@(private)
carrier_views :: proc(c: ^Compiler, type: Type_Id, allocator: mem.Allocator) -> []Type_Id {
	out := make([dynamic]Type_Id, 0, 2, allocator)
	info := underlying_info(c, type)
	switch {
	case info == nil:
	case info.kind == .Pointer, info.kind == .Slice:
		append(&out, info.element)
	case info.kind == .Dyn:
		return dyn_carrier_views(c, type, info)
	case info.is_view && info.key != INVALID_TYPE:
		append(&out, info.key)
	}
	return out[:]
}

@(private = "file")
dyn_carrier_views :: proc(c: ^Compiler, type: Type_Id, info: ^Type_Info) -> []Type_Id {
	if cached, found := c.dyn_viewed[type]; found {
		return cached
	}
	out := make([dynamic]Type_Id, 0, 2, c.semantic_allocator)
	for witness in view_witness_types(c, info) { append_unique(&out, witness) }
	if interface_is_printing(c, info.dyn_interface) {
		for index in 1 ..< len(c.types) {
			if printed := Type_Id(index); type_leads_to_mutable(c, printed) && type_prints_through_method(c, printed) {
				append_unique(&out, printed)
			}
		}
	}
	c.dyn_viewed[type] = out[:]
	return out[:]
}

// A place of a parameter, or of what it leads to, that holds a read-only pointer or view,
// or may hold several: what it lends is of one of the types `views`.
@(private = "file")
Lent_Cell :: struct {
	slot:  int,
	views: []Type_Id,
	// `slot` stands for every carrier below some place, so where in what it lends another
	// points is not known.
	merged: bool,
	// The parameter or global it is a place of.
	holder: Symbol_Id,
	// The slots of the carriers a read through this one reaches, any number of loads on.
	below: []int,
	// Only another cell may point at what it lends: a mutable carrier in a global, or with
	// `storage`, which has no `slot`, the global itself.
	fixed:   bool,
	storage: bool,
}

// Which of the ways its pointers may lead to one carrier a body is solved for, and the
// globals it names.
Lent_Round :: struct {
	round:   int,
	globals: []Symbol_Id,
}

// The cells of `globals`, and of the parameters bound in `graph`, in the order of their
// slots.
@(private = "file")
prov_lent_cells :: proc(graph: ^Flow_Graph, globals: []Symbol_Id) -> []Lent_Cell {
	c := graph.k.c
	cells := make([dynamic]Lent_Cell, graph.alloc)
	seen := make([dynamic]int, context.temp_allocator)
	for global in globals {
		_ = prov_symbol_slots(graph, global)
		storage := make([]Type_Id, 1, graph.alloc)
		storage[0] = symbol_of(c, global).type
		append(&cells, Lent_Cell{slot = -1, views = storage, holder = global, fixed = true, storage = true})
	}
	for entry in graph.entry_defs {
		loan := graph.loans[int(entry.loan)]
		root := graph.roots[int(loan.root)]
		// Where each path of what it lends has loans of its own, no load reads one of all.
		unused := loan.content && loan.pointee == 0 && len(root.pointee_loans) > 0
		if root.kind != .Param && !slice.contains(globals, root.origin) || unused || slice.contains(seen[:], entry.slot) {
			continue
		}
		append(&seen, entry.slot)
		held := prov_held_in(graph, entry.slot)
		holder := root.origin if root.origin != INVALID_SYMBOL else root.symbol
		if held.type == INVALID_TYPE {
			type := symbol_of(c, holder).type
			views := type_lent_storage(c, type)
			if graph.prov_slots[entry.slot].kind == .Caller {
				views = prov_lent_below(graph, entry.slot, type)
			}
			if len(views) > 0 {
				append(&cells, Lent_Cell{slot = entry.slot, views = views, merged = true, holder = holder, below = prov_slots_below(graph, entry.slot)})
			}
		} else if fixed := held.mutable; !fixed || root.kind != .Param {
			if views := views_leading_to_mutable(graph, held.type); len(views) > 0 {
				append(&cells, Lent_Cell{slot = entry.slot, views = views, fixed = fixed, holder = holder, below = prov_slots_below(graph, entry.slot)})
			}
		}
	}
	return cells[:]
}

// The types a carrier of `type` views that hold or lead to a mutable carrier.
@(private = "file")
views_leading_to_mutable :: proc(graph: ^Flow_Graph, type: Type_Id) -> []Type_Id {
	views := make([dynamic]Type_Id, 0, 1, graph.alloc)
	for view in carrier_views(graph.k.c, type, context.temp_allocator) {
		if type_holds_or_leads_to_mutable(graph.k.c, view) { append(&views, view) }
	}
	return views[:]
}

@(private = "file")
prov_slots_below :: proc(graph: ^Flow_Graph, slot: int) -> []int {
	below := make([dynamic]int, graph.alloc)
	add_below :: proc(graph: ^Flow_Graph, slot: int, below: ^[dynamic]int) {
		for entry in graph.entry_defs {
			if entry.slot != slot { continue }
			for stored in graph.caller_slots[entry.loan] or_else nil { append_unique(below, stored) }
		}
	}
	add_below(graph, slot, &below)
	for index := 0; index < len(below); index += 1 { add_below(graph, below[index], &below) }
	return below[:]
}

// The types of what the carriers held in the caller storage `slot` stands for may lend,
// where their own type is not known: those stored any number of loads below what `type`,
// the parameter's, points at, from as many as lead to that storage on.
@(private = "file")
prov_lent_below :: proc(graph: ^Flow_Graph, slot: int, type: Type_Id) -> []Type_Id {
	c := graph.k.c
	loads := CARRIER_DEPTH
	for loan, index in graph.loans {
		if slots, found := graph.caller_slots[Loan_Id(index)]; found && slice.contains(slots[:], slot) {
			if loan.typed && len(loan.holds) == 0 {
				return nil // as what a `string_view` names
			}
			loads = min(loads, loan.depth)
		}
	}
	stored := []Type_Id{type}
	for _ in 0 ..= loads {
		below := make([dynamic]Type_Id, 0, 2, context.temp_allocator)
		for holder in stored {
			for leaf in type_carrier_leaves(c, holder, context.temp_allocator) {
				for view in carrier_views(c, leaf, context.temp_allocator) { append_unique(&below, view) }
			}
		}
		stored = below[:]
	}
	lent := make([dynamic]Type_Id, 0, 2, graph.alloc)
	for holder in stored {
		for view in type_lent_storage(c, holder) { append_unique(&lent, view) }
	}
	return lent[:]
}

// One way two cells may lead to the same storage: `into` points at `path` in what `from`
// lends, or at some place in it that is not known when `merged`.
@(private = "file")
Lent_Pair :: struct {
	from, into: int,
	path:       []Proj_Step,
	merged:     bool,
}

@(private = "file")
prov_lent_pairs :: proc(graph: ^Flow_Graph, cells: []Lent_Cell) -> []Lent_Pair {
	pairs := make([dynamic]Lent_Pair, graph.alloc)
	// The places in what `outer` lends that `inner` may point at.
	within :: proc(graph: ^Flow_Graph, cells: []Lent_Cell, outer, inner: int, pairs: ^[dynamic]Lent_Pair) -> bool {
		found := false
		if cells[inner].fixed { return false }
		for view in cells[outer].views {
			for other in cells[inner].views {
				places := type_places_within(graph.k.c, view, other)
				for path in places.paths {
					append(pairs, Lent_Pair{outer, inner, path, places.merged})
					found = true
				}
			}
		}
		return found
	}
	for index in 0 ..< len(cells) {
		for earlier in 0 ..= index {
			// Of one that stands for every node of a linked structure, two at different depths
			// are found apart.
			if earlier == index && (!cells[index].merged || lends_what_leads_back(graph.k.c, cells[index].views)) { continue }
			first := len(pairs)
			// One reached through the other points where that does, as a read through the other
			// would otherwise start below both.
			outer, inner := earlier, index
			if slice.contains(cells[index].below, cells[earlier].slot) { outer, inner = index, earlier }
			if !within(graph, cells, outer, inner, &pairs) && !within(graph, cells, inner, outer, &pairs) {
				continue
			}
			// One that stands for many carriers may be either of the two.
			if (cells[index].merged || cells[earlier].merged) && !cells[index].storage && !cells[earlier].storage {
				resize(&pairs, first)
				from, into := earlier, index
				if !cells[index].merged { from, into = index, earlier }
				append(&pairs, Lent_Pair{from, into, nil, true})
			}
		}
	}
	return pairs[:]
}

// Whether one of `views` leads to another of its type, as a node of a linked structure does.
@(private = "file")
lends_what_leads_back :: proc(c: ^Compiler, views: []Type_Id) -> bool {
	for view in views {
		if slice.contains(type_lent_storage(c, view), view) { return true }
	}
	return false
}

// A body whose parameters may be lent in more ways is given all that are left at once,
// each possibly so, which may refuse what no one of them does.
@(private = "file")
LENT_ROUNDS :: 16

// Starts the body as a caller does that gives its parameters read-only carriers leading to
// the same storage, in the ways that `round` is for: as many of `prov_lent_pairs` as hold
// at once and no earlier round was for. Their slots are left in `Flow_Graph.lent_twice`,
// empty when no way is left.
@(private)
prov_lend_twice :: proc(graph: ^Flow_Graph, lent: Lent_Round) {
	// Where a cell points: at a place in what another lends, or in its own.
	At :: struct {
		cell: int,
		path: []Proj_Step,
	}
	// Whether a pair settled before this one says of other storage than it would once
	// `into` points elsewhere, or this one than it would by itself: what is reached through
	// a cell is what it points at.
	apart :: proc(cells: []Lent_Cell, at: []At, settled: []bool, pair: Lent_Pair) -> bool {
		for cell, other in cells {
			if !settled[other] { continue }
			moved := at[other].cell != other
			if other != pair.from && slice.contains(cells[pair.into].below, cell.slot) ||
			   moved && (slice.contains(cell.below, cells[pair.into].slot) || slice.contains(cell.below, cells[pair.from].slot)) {
				return true
			}
		}
		return false
	}
	round := lent.round
	cells := prov_lent_cells(graph, lent.globals)
	pairs := prov_lent_pairs(graph, cells)
	at := make([]At, len(cells), context.temp_allocator)
	settled := make([]bool, len(cells), context.temp_allocator)
	taken := make([]bool, len(pairs), context.temp_allocator)
	for current in 0 ..= round {
		if slice.all_of(taken, true) {
			return
		}
		for &place, index in at {
			place, settled[index] = {index, nil}, false
		}
		for pair, index in pairs {
			if taken[index] || settled[pair.into] || cells[pair.into].merged || current == LENT_ROUNDS || apart(cells, at, settled, pair) {
				continue
			}
			taken[index] = true
			settled[pair.from], settled[pair.into] = true, true
			at[pair.into] = {at[pair.from].cell, prov_concat_path(graph, at[pair.from].path, pair.path)}
			if current == round {
				prov_lend_pair(graph, cells, pair, false)
			}
		}
		// What stands for many carriers may be any, and gains what each now points at.
		for pair, index in pairs {
			if cells[pair.into].merged || !taken[index] && current == LENT_ROUNDS {
				taken[index] = true
				if current == round {
					prov_lend_pair(graph, cells, pair, true)
				}
			}
		}
		for pair, index in pairs {
			from, into := at[pair.from], at[pair.into]
			taken[index] ||= from.cell == into.cell && prov_same_path(prov_concat_path(graph, from.path, pair.path), into.path)
		}
	}
}

// Has `into` point where `pair` says in what `from` lends, or possibly so where it `gains`
// that beside what it holds.
@(private = "file")
prov_lend_pair :: proc(graph: ^Flow_Graph, cells: []Lent_Cell, pair: Lent_Pair, gains: bool) {
	from, into := cells[pair.from], cells[pair.into]
	append(&graph.lent_holders, [2]Symbol_Id{from.holder, into.holder})
	span := symbol_of(graph.k.c, from.holder).span
	sources: []int
	if from.storage {
		sources = prov_borrow(graph, prov_root_for_symbol(graph, from.holder), pair.path, false, span, "pointer")
		// A write of the global itself is the caller's to refuse, as the write effect of a
		// call given this borrow.
		graph.loans[len(graph.loans) - 1].assumed = true
	} else {
		append_unique(&graph.lent_twice, from.slot)
		paths := make([][]Proj_Step, 1, graph.alloc)
		paths[0] = pair.path
		sources = prov_one(graph, prov_pointing_at(graph, from.slot, paths, pair.merged, false, span))
	}
	append_unique(&graph.lent_twice, into.slot)
	if gains {
		sources = prov_join(graph, prov_one(graph, into.slot), sources)
	}
	prov_emit(graph, Prov_Event{kind = .Def, slot = into.slot, loan = NO_LOAN, sources = sources, span = symbol_of(graph.k.c, into.holder).span})
}

// Whether `literal` may be lent one carrier twice in the ways `lent` is for, as few bodies
// can at all.
@(private = "file")
body_lends_twice :: proc(k: ^Checker, literal: ^Expr_Proc, lent: Lent_Round) -> bool {
	sym := symbol_of(k.c, literal.symbol)
	lends := false
	if sym != nil {
		for id in sym.param_symbols {
			param := symbol_of(k.c, id)
			lends ||= param != nil && len(type_lent_storage(k.c, param.type)) > 0
		}
	}
	for global in lent.globals {
		lends ||= len(type_lent_storage(k.c, symbol_of(k.c, global).type)) > 0
	}
	if !lends {
		return false
	}
	defer free_all(k.c.analysis_allocator)
	graph := new_flow_graph(k, literal, k.c.analysis_allocator, .Prov_Lent_Twice)
	if graph == nil {
		return false
	}
	prov_bind_parameters(graph, literal)
	prov_lend_twice(graph, lent)
	return len(graph.lent_twice) > 0
}

// Of the globals this graph found a carrier in, those that hold or lead to a mutable one.
@(private)
lending_globals :: proc(graph: ^Flow_Graph, allocator: mem.Allocator) -> []Symbol_Id {
	out: [dynamic]Symbol_Id
	out.allocator = allocator
	for entry in graph.standing_slots {
		if type_holds_or_leads_to_mutable(graph.k.c, symbol_of(graph.k.c, entry.global).type) { append_unique(&out, entry.global) }
	}
	return out[:]
}

// The conflicts of a body that reaches one mutable carrier through two of its parameters
// and `globals`, those it names, beside what it reports by itself, which is `reported`.
@(private)
check_lent_twice :: proc(k: ^Checker, literal: ^Expr_Proc, globals: []Symbol_Id, reported: []Diagnostic) {
	conflicts := len(k.c.diagnostics)
	for round := 0; body_lends_twice(k, literal, {round, globals}); round += 1 {
		defer free_all(k.c.analysis_allocator)
		first := len(k.c.diagnostics)
		graph := build_flow_graph(k, literal, .Prov_Lent_Twice, lent = {round, globals})
		solve_provenance(k, graph)
		found := take_diagnostics(k.c, first, context.temp_allocator)
		for &d in found {
			conflict := d.code == "L0641" || d.code == "L0511" || d.code == "L0512"
			for list in ([2][]Diagnostic{reported, k.c.diagnostics[conflicts:]}) {
				for other in list { conflict &&= other.span != d.span }
			}
			if !conflict {
				destroy_diagnostic(k.c, &d)
				continue
			}
			restore_diagnostics(k.c, {d})
			note_lent_twice(graph)
		}
	}
}

// Says of the last diagnostic which two it takes to lead to one mutable carrier: of those
// this round is for, the two it says most of.
@(private = "file")
note_lent_twice :: proc(graph: ^Flow_Graph) {
	c := graph.k.c
	found := &c.diagnostics[len(c.diagnostics) - 1]
	named :: proc(c: ^Compiler, found: ^Diagnostic, holder: Symbol_Id) -> int {
		quoted := fmt.tprintf("`%s", identifier_text(c, symbol_of(c, holder).name))
		count := strings.contains(found.message, quoted) ? 1 : 0
		for note in found.notes { count += strings.contains(note.message, quoted) ? 1 : 0 }
		return count
	}
	holders, most := graph.lent_holders[0], -1
	for pair in graph.lent_holders {
		said := 2 * min(named(c, found, pair[0]), 2)
		if pair[0] != pair[1] {
			// The other may be said by the name of a local that was read from it.
			said = min(said, 2) + 2 * min(named(c, found, pair[1]), 1) + 1
		}
		if said > most { holders, most = pair, said }
	}
	from, into := symbol_of(c, holders[0]), symbol_of(c, holders[1])
	name, other := identifier_text(c, from.name), identifier_text(c, into.name)
	switch {
	case from == into:
		holder := fmt.tprintf("`%s` holds or leads to", name)
		if type_is_capture_record(c, from.type) {
			holder = "this procedure captured"
		}
		add_notef(c, from.span, "two read-only pointers that %s may lead to one mutable pointer", holder)
	case from.kind == .Parameter && into.kind == .Parameter:
		add_notef(c, into.span, "a caller may give `%s` and `%s` read-only pointers that lead to one mutable pointer", name, other)
	case from.kind == .Parameter || into.kind == .Parameter:
		if from.kind == .Parameter { from, into, name, other = into, from, other, name }
		add_notef(c, into.span, "a caller may give `%s` a read-only pointer to what the global `%s` holds or leads to", other, name)
	case:
		add_notef(c, into.span, "the globals `%s` and `%s` may lead to one mutable pointer", name, other)
	}
}
