// How the provenance walk records a call: a user operator as the call it
// resolved to, the arguments bound to their parameters, and what the call's result
// and its `inout` arguments hold afterwards.
package lokec

import "core:slice"
import "core:strings"

// design.md "Operator declarations": a user operator is a call to the procedure
// it resolved to, its operands bound in parameter order. Each operator node keeps
// one call node, so a later region or place query finds that call's result. The
// call yields the procedure's result, beneath any implicit conversion of the
// node: an erased `[dynamic]T` result still depends on its allocator.
@(private)
prov_operator_call :: proc(graph: ^Flow_Graph, e: Expr) -> ^Expr_Call {
	if call, found := graph.operator_calls[rawptr(expr_base(e))]; found {
		return call
	}
	assert(!graph.replaying_facts, "fact replay reached an operator call absent from normalization")
	// `prov_synthetic_call` keeps its own copy of the operands.
	operands: [2]Expr
	bound: []Expr
	order: []int
	indexes := false
	#partial switch v in e {
	case ^Expr_Index:
		bound, indexes = v.bound, true
	case ^Expr_Slice:
		bound, indexes = v.bound, true
	case ^Expr_Binary:
		operands, order = binary_operator_operands(v)
		bound = operands[:]
	case ^Expr_Unary:
		operands[0] = v.operand
		bound = operands[:1]
	}
	base := expr_base(e)
	call := prov_synthetic_call(graph, base.resolution.chosen_overload, bound, prov_unconverted_type(e), base.span, indexes, order)
	graph.operator_calls[rawptr(base)] = call
	return call
}

// A call to `callee` that no `Expr_Call` spells: a user operator, a compound
// assignment's, or `operator([]=)`. An indexing receiver is borrowed after its
// operands, as a built-in container is, so `x[x.len() - 1]` and the `len()` an
// omitted endpoint reads are not uses under the receiver's own borrow; an
// operand's borrow that outlives it still conflicts at the call. Any other
// call takes `order`, its slots in evaluation order. `bound` is copied, so a
// caller's may be short-lived.
@(private)
prov_synthetic_call :: proc(
	graph: ^Flow_Graph, callee: Symbol_Id, bound: []Expr, type: Type_Id, span: Span, indexes := false,
	order: []int = nil,
) -> ^Expr_Call {
	key := Prov_Synthetic_Call_Key{rawptr(expr_base(bound[0])), callee, type, span, graph.expansion, indexes}
	cached := graph.effect_program != nil
	if cached {
		if call, found := graph.input.synthetic_calls[key]; found { return call }
		prov_writable_input(graph)
	}
	call := new(Expr_Call, graph.alloc)
	call.span = span
	call.type = type
	call.bound = slice.clone(bound, graph.alloc)
	call.resolution = Resolution{kind = .User_Operator, symbol = callee, chosen_overload = callee}
	call.operation = Call_Procedure{}
	call.bound_order = order
	if indexes && len(bound) > 1 && prov_receiver_found_again(graph, bound[0]) {
		call.bound_order = make([]int, len(bound), graph.alloc)
		for index in 1 ..< len(bound) {
			call.bound_order[index - 1] = index
		}
		call.bound_order[len(bound) - 1] = 0
	}
	if cached { graph.input.synthetic_calls[key] = call }
	return call
}

// Whether an indexing receiver is a place named or reached from a named one.
@(private = "file")
prov_receiver_found_again :: proc(graph: ^Flow_Graph, receiver: Expr) -> bool {
	if _, _, named := prov_place_of(graph, receiver); named {
		return true
	}
	return prov_place_reservable(graph, receiver)
}

// The call an expression makes, if it is one: a spelled call or a user operator.
@(private = "file")
prov_call_node :: proc(graph: ^Flow_Graph, e: Expr) -> ^Expr_Call {
	#partial switch v in e {
	case ^Expr_Call:
		return v.dispatch == nil ? v : nil
	case ^Expr_Index, ^Expr_Slice, ^Expr_Binary, ^Expr_Unary:
		if expr_base(e).resolution.kind == .User_Operator {
			return prov_operator_call(graph, e)
		}
	}
	return nil
}

// The loan a borrow of `e` holds, where the walk evaluated `e` and it is no place
// that a root or a carrier holds: what the `inout` result it is in names, which that
// call's `inout` arguments borrow, or the temporary it is part of, beside the
// `content` it carries.
@(private)
prov_borrow_evaluated :: proc(graph: ^Flow_Graph, e: Expr, content: []int, mutable: bool, span: Span, what: string) -> []int {
	if place, in_result := prov_inout_result_place(graph, e, span); in_result {
		return place
	}
	if !prov_expr_is_temporary(e) {
		return content
	}
	// A borrow of a temporary cannot escape its expression (design.md), even
	// when the temporary also holds borrows, as `&box(view)^` does. What it holds is
	// found through its root, not beside the borrow, as for a named place.
	return prov_borrow(graph, prov_temp_root_of(graph, e, content), nil, mutable, span, what)
}

// design.md "`inout` results": the place a store's target `e` is in when it
// is a call's `inout` result, or a part of one with no carrier between, as
// `.value` in `guard.get().value`: the place that result names, and the part below
// it. The call is walked unless it was already, as a call's receiver is.
@(private)
prov_inout_result_store :: proc(graph: ^Flow_Graph, e: Expr, walk := true) -> (place: []int, below: []Proj_Step, ok: bool) {
	at: Expr
	at, below = prov_inout_result_in(graph, e)
	if at == nil {
		return
	}
	if walk {
		walk_flow_expr(graph, at)
	}
	return graph.call_results[prov_call_node(graph, at)].place, below, true
}

// Carriers of the place `e` is, where it is a call's `inout` result or a part of one,
// and the call was walked.
@(private)
prov_inout_result_place :: proc(graph: ^Flow_Graph, e: Expr, span: Span) -> (place: []int, ok: bool) {
	named, below, in_result := prov_inout_result_store(graph, e, walk = false)
	return in_result ? prov_point_below(graph, named, below, span) : nil, in_result
}

// The call `e` is, or is part of the result of (`inout_result_holding`), and `e`'s
// path `below` that result; nil where there is none.
@(private)
prov_inout_result_in :: proc(graph: ^Flow_Graph, e: Expr) -> (at: Expr, below: []Proj_Step) {
	at = inout_result_holding(graph.k.c, e)
	if at == nil {
		return
	}
	for part := e; part != at; part = part_held_in(graph.k.c, part) {
		step: []Proj_Step
		#partial switch v in part {
		case ^Expr_Selector: step = prov_extend(graph, nil, prov_field_step(graph, v))
		case ^Expr_Index:    step = prov_index_path(graph, v)
		case:                step = prov_extend(graph, nil, proj_wild()) // a box's payload
		}
		below = prov_concat_path(graph, step, below)
	}
	return
}

// design.md "Evaluation order": a compound assignment evaluates its destination
// once, before its right operand. Where the destination is in a call's `inout`
// result (`prov_inout_result_store`), that call is made here and becomes
// `Flow_Graph.prepared_call`, which the caller restores: reading the destination
// after the operand reads the result this call gave. Returns the place the
// result names, which stays borrowed until the destination is written
// (`prov_write_prepared_result`).
@(private)
prov_prepare_inout_result :: proc(graph: ^Flow_Graph, e: Expr) -> (place: []int, ok: bool) {
	at := inout_result_holding(graph.k.c, e)
	if at == nil {
		return nil, false
	}
	walk_flow_expr(graph, at)
	graph.prepared_call = prov_call_node(graph, at)
	return graph.call_results[graph.prepared_call].place, true
}

// The write of a compound assignment whose destination `prov_prepare_inout_result`
// prepared, at `span`: a use of the place the result names, which the call's
// `inout` arguments are borrowed for until here. False when there is none.
@(private)
prov_write_prepared_result :: proc(graph: ^Flow_Graph, span: Span) -> bool {
	if graph.prepared_call == nil {
		return false
	}
	place := graph.call_results[graph.prepared_call].place
	prov_emit(graph, Prov_Event{kind = .Live, sources = place, span = span})
	prov_reach(graph, place, span)
	return true
}

// The loans of every argument not marked `@(escape=none)`, as far as a callee may
// hand them back in a result of type `copied` (`prov_argument_kept`), and for one that
// has a type, those of every value the argument leads to.
@(private)
prov_escaping_actuals :: proc(graph: ^Flow_Graph, v: ^Expr_Call, actuals: [][]int, copied: Type_Id) -> []Prov_Escaping {
	proc_type := call_proc_type(graph.k.c, v)
	out := make([dynamic]Prov_Escaping, 0, len(actuals), graph.alloc)
	for slots, index in actuals {
		if proc_param_escape(graph.k.c, proc_type, index) == .None {
			continue
		}
		kept := prov_argument_kept(graph, v, proc_type, index, slots, prov_held_by_value(graph.k.c, copied))
		append(&out, Prov_Escaping{kept, prov_types_reached(graph, v, index) if copied != INVALID_TYPE else nil})
	}
	return out[:]
}

// What an argument may hand back, and the types of what it leads to.
Prov_Escaping :: struct {
	kept:    []int,
	reached: []Type_Id,
}

// What a carrier of `type` that a call hands back holds of `escaping`: any value an
// argument leads to, or a place in one.
@(private)
prov_escaping_as :: proc(graph: ^Flow_Graph, escaping: []Prov_Escaping, type: Type_Id, span: Span) -> []int {
	out: []int
	for argument in escaping {
		kept := argument.kept
		if argument.reached != nil {
			kept = prov_point_within(graph, kept, argument.reached, prov_pointee_type(graph.k.c, type), span)
		}
		out = prov_join(graph, out, kept)
	}
	return out
}

// The operands of a built pack, by how they stand to it: `elements` as its
// elements, and `spreads` at the pack's type, copied in, one load above them.
Prov_Pack_Operands :: struct {
	elements, spreads: []int,
}

// What a callee may hand back or keep of argument `index`, whose loans are `held`:
// the argument and what it reaches, or of a pack only what lies below what it lends
// for the call (design.md "Variadic parameters"). Elements, and a spread a `..^T`
// pack lends, stand as one element; a forwarded spread, and a spread copied into
// a built pack, stand as the pack, one load above. Values that hold no borrow leave
// nothing, where a load into storage with no carriers would stand for the storage
// itself. What is handed back or kept is copied into what `copied` says
// (`prov_load_deep`).
@(private)
prov_argument_kept :: proc(
	graph: ^Flow_Graph, v: ^Expr_Call, proc_type: Type_Id, index: int, held: []int, copied := Prov_Held{},
) -> []int {
	lending, packs := proc_param_pack_lending(graph.k.c, proc_type, index)
	if !packs {
		return prov_kept_below(graph, held, v.span, 0, copied)
	}
	if !type_carries_borrow(graph.k.c, lending.held).any {
		return nil
	}
	if !call_packs(v, index) {
		return prov_kept_below(graph, held, v.span, lending.depth + 1, copied)
	}
	if operands, split := graph.pack_operands[v]; split {
		return prov_join(
			graph,
			prov_kept_below(graph, operands.elements, v.span, lending.depth, copied),
			prov_kept_below(graph, operands.spreads, v.span, lending.depth + 1, copied),
		)
	}
	return prov_kept_below(graph, held, v.span, lending.depth, copied)
}

// What `held` reaches `from` loads down and below; at 0 also `held` itself, for a
// callee with no summary to say which of the two it hands back or keeps.
@(private = "file")
prov_kept_below :: proc(graph: ^Flow_Graph, held: []int, span: Span, from: int, copied: Prov_Held) -> []int {
	below := prov_load_deep(graph, held, span, max(from, 1), copied = copied)
	return from == 0 ? prov_join(graph, held, below) : below
}

// What is stored behind `carriers`, `from` loads down and at every depth below:
// what a callee may hand back or keep from the storage an argument reaches.
// `route` narrows the first load to one place in what `carriers` name, and the
// last, the `from`th, to one place in what it reads; when they are one load, the
// last's place wins, as `prov_load_held` has taken the first's already.
// design.md "Weakening and reborrows": what a call's result, or a place the call may
// store in, takes from there is a copy of each carrier read, as one a written load makes
// (`prov_reborrow_loaded`); `copied` is what that holds, and none for a mere read.
@(private)
prov_load_deep :: proc(
	graph: ^Flow_Graph, carriers: []int, span: Span, from := 1, route := Load_Route{}, copied := Prov_Held{},
) -> []int {
	if len(carriers) == 0 {
		return nil
	}
	graph.has_content_load = true
	through := carriers
	for depth in 1 ..= from {
		slot := prov_temp_slot(graph)
		along: []Proj_Step
		switch {
		case depth == from && route.last != nil:
			along = route.last
		case depth == 1:
			along = route.first
		}
		prov_emit(graph, Prov_Event{
			kind = .Load, slot = slot, into = through, path = along, load = .Deep if depth == from else .Place, span = span,
			// Copying a read-only carrier only reads what leads to it.
			reads_only = copied.carrier && !copied.mutable,
		})
		through = prov_one(graph, slot)
	}
	if copied.carrier {
		graph.prov_slots[through[0]].loaded = true
		prov_slot_takes(graph, through[0], copied)
	} else {
		graph.prov_slots[through[0]].only_reached = true
	}
	return through
}

// Where a write through `carriers` may land at any depth: the storage each
// mutable carrier below them names, reached through mutable carriers and
// through read-only ones whose pointee still reaches a destination, so
// `view: ^int` beside a recursive `next: ^mut Node` names no destination.
prov_load_writable :: proc(graph: ^Flow_Graph, carriers: []int, span: Span) -> []int {
	if len(carriers) == 0 {
		return nil
	}
	graph.has_content_load = true
	slot := prov_temp_slot(graph)
	prov_emit(graph, Prov_Event{kind = .Load, slot = slot, into = carriers, load = .Writable, span = span})
	return prov_one(graph, slot)
}

// A call dispatching through the `dyn` view it takes as its receiver: a slot
// call, or a view's forwarding member.
@(private)
prov_dispatches_on_view :: proc(c: ^Compiler, v: ^Expr_Call) -> bool {
	if _, slot := v.operation.(Call_Dyn_Slot); slot {
		return true
	}
	sym := symbol_of(c, v.resolution.symbol)
	return sym != nil && sym.synth == .Dyn_Forward
}

@(private)
prov_parameter_type :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int) -> Type_Id {
	input := prov_input_call(graph, v)
	return index < len(input.arguments) ? input.arguments[index].type : INVALID_TYPE
}

@(private)
prov_result_is_inout :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> bool {
	return prov_input_call(graph, v).result_inout
}

@(private)
prov_argument_is_inout :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int) -> bool {
	input := prov_input_call(graph, v)
	return index < len(input.arguments) && input.arguments[index].mode == .Inout
}

// design.md "Allocators": the control block follows the region's lifecycle,
// independently of its movable owner's inline storage.
@(private = "file")
prov_handle_call :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> []int {
	receiver := v.bound[0]
	loans := walk_flow_expr(graph, receiver)
	receiver_value := prov_input_value(graph, receiver)
	region, _ := prov_handle_region(graph, v, receiver_value)
	// Querying a policy does not evaluate it. Only this walk creates a
	// provider whose lifetime ends with the statement (design.md "Allocators").
	temporary := prov_value(graph, receiver_value).temporary
	if temporary && region.locals != 0 {
		append(&graph.temp_providers, Temp_Provider{bit = region.locals, span = expr_span(receiver)})
	}
	root: Root_Id
	if place, path, ok := prov_place_of(graph, receiver); ok {
		provider := graph.roots[int(place)]
		if provider.kind != .Local {
			return prov_join(graph, loans, prov_borrow(graph, place, path, false, v.span, "allocator handle"))
		}
		root = prov_new_root(graph, .Provider, expr_span(receiver), "this allocator control block")
		graph.roots[int(root)].region = region
		// A named provider's region is a carried fact, settled later; one in
		// a record is its position's token, from the walk.
		if _, named := receiver.(^Expr_Ident); named && graph.effect_program != nil {
			append(&graph.effect_program.root_regions, Prov_Root_Region{root, v, receiver_value})
		}
	} else if held, in_result := prov_inout_result_place(graph, receiver, expr_span(receiver)); in_result {
		return prov_join(graph, loans, held)
	} else if temporary {
		root = prov_temp_root(graph, expr_span(receiver))
	} else {
		return loans
	}
	return prov_join(graph, loans, prov_borrow(graph, root, nil, false, v.span, "allocator handle"))
}

// design.md "Dynamic arrays": `x.allocator()` borrows the control block of the
// provider backing `x`, as `arena.allocator()` borrows `arena`'s, and nothing of
// `x`, which may change while the handle is held. Only a provider of this body can
// end while the handle is live, so only a local region gets a root, whose region is
// settled with the other handles' (`prov_handle_region`). Otherwise the handle holds
// what `x` holds, as one read from a record's field does.
@(private = "file")
prov_container_handle_call :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> []int {
	held := walk_flow_expr(graph, v.bound[0])
	receiver := prov_input_value(graph, v.bound[0])
	region, _ := prov_handle_region(graph, v, receiver)
	if region.locals == 0 {
		return held
	}
	root := prov_new_root(graph, .Provider, v.span, "the allocator control block behind this container")
	graph.roots[int(root)].region = region
	if graph.effect_program != nil {
		append(&graph.effect_program.root_regions, Prov_Root_Region{root, v, receiver})
	}
	return prov_join(graph, held, prov_borrow(graph, root, nil, false, v.span, "allocator handle"))
}

// A call that bound no arguments: `v.args` are all there is to walk.
@(private = "file")
prov_unbound_call :: proc(graph: ^Flow_Graph, v: ^Expr_Call, callee: []int, spawned: bool) -> []int {
	actuals := make([][]int, max(len(v.args), 1), graph.alloc)
	borrowed: []int
	for argument, index in v.args {
		actuals[index] = walk_flow_expr(graph, argument.value)
		prov_hold_owner(graph, argument.value)
		borrowed = prov_join(graph, borrowed, actuals[index])
	}
	if !spawned {
		prov_reach_call(graph, callee, actuals, v.span)
	}
	// The reset precedes the boundary use, so the actuals are live at it.
	prov_call_resets(graph, v)
	{
		prov_task_effects_scope(graph, spawned)
		prov_call_effects(graph, v, nil)
	}
	if !spawned {
		prov_task_arguments(graph, v, callee, nil)
	}
	if len(borrowed) > 0 {
		prov_emit(graph, Prov_Event{kind = .Live, sources = borrowed, span = v.span, hands_on = true})
	}
	prov_call_carrier_moves(graph, v, .None, actuals)
	return prov_store_call_results(graph, v, actuals)
}

// Evaluation order, not parameter order: a named argument written first borrows
// before a later one invalidates.
@(private = "file")
prov_bound_arguments :: proc(graph: ^Flow_Graph, v: ^Expr_Call, input: Prov_Call_Input) -> (actuals: [][]int, borrowed: []int) {
	actuals = make([][]int, len(v.bound), graph.alloc)
	split_receiver: []int
	// design.md "Weakening and reborrows": the mutable loans the arguments take,
	// which start once they are all evaluated.
	reserved := make([dynamic]Prov_Reserved, 0, 0, graph.alloc)
	// What each argument lends besides, which a default after it may read.
	lends := make([][]int, len(v.bound), graph.alloc)
	callee := symbol_of(graph.k.c, call_contract_declaration(graph.k.c, v))
	outer := graph.default_of
	defer graph.default_of = outer
	indexed, hold := prov_hold_indexed(graph, v)
	for step in 0 ..< len(v.bound) {
		index := call_slot_at(v, step)
		if step == len(indexed) {
			prov_end_hold(graph, hold, indexed)
		}
		if index == 0 && input.capture != 0 {
			split_receiver = walk_flow_expr(graph, v.bound[0])
			graph.captured_values[input.capture] = prov_snapshot(graph, split_receiver, expr_span(v.bound[0]))
			continue
		}
		if graph.default_of = outer; outer == nil && callee != nil && is_default_argument(callee, index, v.bound[index]) {
			graph.default_of = new_clone(Default_Use{v.span, callee.param_symbols[index]}, graph.alloc)
		}
		prov_bind_default_parameters(graph, v, index, actuals, lends, reserved[:])
		before := len(borrowed)
		actuals[index] = prov_call_argument(graph, v, index, input, &borrowed, &reserved)
		lends[index] = borrowed[before:]
		prov_hold_owner(graph, v.bound[index])
	}
	graph.default_of = outer
	prov_start_reserved(graph, v, reserved[:], actuals, &borrowed)
	if input.capture != 0 {
		actuals[0] = prov_lend_split_receiver(graph, split_receiver, graph.captured_values[input.capture], expr_span(v.bound[0]))
		borrowed = prov_join(graph, borrowed, actuals[0])
	}
	return
}

// design.md "Evaluation order": an indexing operator finds its receiver before its
// indices, and borrows it after them, as a built-in container is indexed
// (`prov_synthetic_call`). The indices `indexed` it is held for, and the hold.
@(private = "file")
prov_hold_indexed :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> (indexed: []Expr, hold: []int) {
	c := graph.k.c
	operator := symbol_of(c, v.resolution.chosen_overload)
	if v.resolution.kind != .User_Operator || operator == nil || !strings.has_prefix(operator.operator, "[") {
		return
	}
	// The value a setter stores is no index.
	indexed = v.bound[1:operator.operator == "[]=" ? len(v.bound) - 1 : len(v.bound)]
	receiver := v.bound[0]
	if !prov_indices_may_write(c, indexed) || !in_owned_storage(c, receiver) {
		return
	}
	through: []int
	if _, _, named := prov_place_of(graph, receiver); !named {
		through, _, _ = prov_read_through_carrier(graph, receiver, reads_only = true, again = true)
	}
	return indexed, prov_hold_place(graph, receiver, indexed, through)
}

// Declares what the default that argument `index` is, if it is one, reads of the
// parameters to its left, as this call binds them (`Default_Parameter`): each a local
// holding the argument, or a pointer to it. One whose loan is reserved until the call
// starts holds what the reservation does.
@(private = "file")
prov_bind_default_parameters :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int, actuals, lends: [][]int, reserved: []Prov_Reserved) {
	if v.bound[index] == nil {
		return
	}
	for read in graph.k.c.default_parameters[expr_base(v.bound[index])] {
		held := actuals[read.index]
		name := identifier_text(graph.k.c, symbol_of(graph.k.c, read.symbol).name)
		if read.pointed {
			// The loan of the place, without what the place holds.
			loans := make([dynamic]int, 0, len(lends[read.index]), graph.alloc)
			for slot in lends[read.index] {
				if !prov_slot_is_stored(graph.prov_slots[slot]) {
					append(&loans, slot)
				}
			}
			held = loans[:]
		}
		for entry in reserved {
			if entry.index == read.index {
				held = entry.hold
			}
		}
		// A diagnostic about the parameter names it.
		for slot in held {
			if graph.prov_slots[slot].name == "" {
				graph.prov_slots[slot].name = name
			}
		}
		declared := new(Decl, graph.alloc)
		declared.kind = .Var
		declared.span = expr_span(v.bound[index])
		declared.symbols = slice.clone([]Symbol_Id{read.symbol}, graph.alloc)
		declared.values = slice.clone([]Expr{read.initializer}, graph.alloc)
		prov_declare(graph, declared, slice.clone([][]int{held}, graph.alloc))
		if v == graph.spawning && !read.pointed {
			graph.roots[int(prov_root_for_symbol(graph, read.symbol))].task_owned = true
		}
	}
}

@(private)
prov_call :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> []int {
	c := graph.k.c
	// Made when the destination it names was prepared, and not again.
	if v == graph.prepared_call {
		return graph.call_results[v].loans
	}
	// design.md "Uninitialized capacity": normalization describes storage as
	// its checked borrow, so evaluate that borrow without recording call effects.
	if borrow := storage_borrow(c, v); expr_base(borrow) != &v.base {
		return walk_flow_expr(graph, borrow)
	}
	input := prov_input_call(graph, v)
	defer prov_call_written_aliases(graph, prov_input_value(graph, v))
	held := len(graph.held_owners)
	defer resize(&graph.held_owners, held)
	// A spawned call runs on its task, whose reach and effects its start checks;
	// the parent only prepares the arguments, which are copied for the task.
	spawned := v == graph.spawning && !c.thread_facts_pending
	{
		prov_task_effects_scope(graph, spawned)
		prov_event(graph, Prov_Event_Call_Allocator_Use{v})
	}
	#partial switch _ in v.operation {
	case Call_Text, Call_Text_Conversion:
		return prov_text_call(graph, v)
	case Call_Conversion, Call_Dyn_Conversion:
		// design.md "Implicit type conversions", "Borrowed callable views": a view
		// conversion is the implicit conversion written out. The operand is the
		// result, so it borrows what it views as at a typed destination.
		if operand, viewing := explicit_view_operand(v); viewing {
			return walk_flow_expr(graph, operand)
		}
		if viewed, is_view := prov_read_only_conversion(graph, v); is_view {
			return viewed
		}
	}
	if result, handled := prov_builtin_call(graph, v); handled {
		return result
	}
	if call_container_op(c, v) == .Allocator && len(v.bound) > 0 {
		return prov_container_handle_call(graph, v)
	}
	#partial switch call_provider_op(c, v) {
	case .Handle:
		if len(v.bound) > 0 {
			return prov_handle_call(graph, v)
		}
	case .Open, .Try_Open, .Open_Fixed:
		// In evaluation order, as `prov_bound_arguments` walks any other call's.
		opened: []int
		for step in 0 ..< len(v.bound) {
			if argument := v.bound[call_slot_at(v, step)]; argument != nil {
				opened = prov_join(graph, opened, walk_flow_expr(graph, argument))
			}
		}
		return prov_value_content(graph, opened, prov_type(graph, v), v.span)
	}
	callee: []int
	if !call_receiver_is_bound(c, v) {
		// A procedure the call names is not used as a value; one an
		// immediately called literal or other expression evaluates is.
		if !call_through_value(c, v) {
			graph.callee_expr = v.callee
		}
		callee = walk_flow_expr(graph, v.callee)
	}
	// design.md "Spawn statements": a procedure value a task calls is evaluated
	// on the parent, before the arguments, and held with them until the join.
	if v == graph.spawning && input.callee != 0 {
		graph.spawn_held = callee
	}
	if len(v.bound) == 0 {
		return prov_unbound_call(graph, v, callee, spawned)
	}
	actuals, borrowed := prov_bound_arguments(graph, v, input)
	if !spawned {
		prov_reach_call(graph, callee, actuals, v.span)
	}
	// A moved argument now belongs to the callee, which checks its own resets
	// against that parameter's lifetime. Value arguments remain caller-owned
	// until the call returns (design.md "Parameter semantics and ABI lowering").
	resize(&graph.held_owners, held)
	for argument, index in v.bound {
		mode := index == 0 && input.has_receiver ? input.receiver : input.arguments[index].mode
		if mode != .Move { prov_hold_owner(graph, argument) }
		if argument != nil && len(actuals[index]) > 0 {
			graph.input.written_through[prov_input_value(graph, argument)] = actuals[index]
		}
	}
	prov_call_resets(graph, v)
	prov_call_thread_checks(graph, v)
	{
		prov_task_effects_scope(graph, spawned)
		prov_call_effects(graph, v, actuals)
		prov_argument_drop_effects(graph, v)
	}
	if !spawned {
		prov_lend_to_tasks(graph, v, callee, actuals)
		prov_task_arguments(graph, v, callee, actuals)
	}
	prov_use_reached_at_once(graph, v, actuals, borrowed)
	if CONTAINER_OP_EFFECTS[input.container] & {.Drops_Contents, .Drops_Element} != {} {
		prov_hook_writes(graph, actuals[0], input.arguments[0].type, place_root_symbol(v.bound[0]), v.span)
	}
	if prov_call_copies_receiver(graph, v, input.container) {
		prov_copy_hook_writes(graph, actuals[0], input.arguments[0].type, place_root_symbol(v.bound[0]), v.span)
	}
	if len(borrowed) > 0 {
		prov_emit(graph, Prov_Event{kind = .Live, sources = borrowed, span = v.span, hands_on = true})
	}
	// What the call or its container stores reborrows the arguments, so it is stored
	// after their use in the call: the operation's own read of an argument is not a
	// use of it while the stored copy lives.
	prov_call_retention(graph, v, actuals)
	prov_container_content(graph, v, input.container, actuals)
	prov_call_carrier_moves(graph, v, input.container, actuals)
	if v == graph.spawning {
		graph.spawn_held = prov_join(graph, graph.spawn_held, borrowed)
		for actual, index in actuals {
			graph.spawn_held = prov_join(graph, graph.spawn_held, actual)
			prov_spawn_lends_loaded(graph, v, index, actual)
		}
	}
	return prov_store_call_results(graph, v, actuals)
}

// Whether a call is of a supplied member that hands back a copy of its receiver, or of
// an element of it.
@(private = "file")
prov_call_copies_receiver :: proc(graph: ^Flow_Graph, v: ^Expr_Call, container: Container_Op) -> bool {
	if container == .Map_Lookup_Value {
		return true
	}
	callee := symbol_of(graph.k.c, call_contract_declaration(graph.k.c, v))
	return callee != nil && (callee.synth == .Clone || callee.synth == .Try_Clone)
}

// Until the end of the enclosing scope, what is recorded is the effect of a
// call spawned on a task when `spawned`, and of the parent's own call otherwise.
// The outer setting comes back at the end of the scope.
@(private = "file", deferred_out = prov_end_task_effects)
prov_task_effects_scope :: proc(graph: ^Flow_Graph, spawned: bool) -> (^Flow_Graph, bool) {
	outer := graph.task_effects
	graph.task_effects = spawned
	return graph, outer
}

@(private = "file")
prov_end_task_effects :: proc(graph: ^Flow_Graph, outer: bool) {
	graph.task_effects = outer
}

// design.md "Evaluation order": an owned value already evaluated is live
// while later operands run, even when its named source has been moved.
@(private)
prov_hold_owner :: proc(graph: ^Flow_Graph, value: Expr) {
	if value != nil && type_is_managed(graph.k.c, prov_type(graph, value)) && !expression_is_borrowed_place(value) {
		append(&graph.held_owners, value)
	}
}

// design.md "Evaluation order": a managed place given to `box`, or written as a map
// literal's key, is read when it is reached but cloned only after the allocator or the
// entry's value is evaluated, so it stays borrowed until then (`prov_use_lent_place`), as
// a call's argument does.
@(private)
prov_lend_copied_place :: proc(graph: ^Flow_Graph, value: Expr) -> []int {
	if !type_is_managed(graph.k.c, prov_type(graph, value)) || !expression_is_borrowed_place(value) {
		return nil
	}
	if root, path, named := prov_place_of(graph, value); named && !expression_converts_storage(value) {
		return prov_borrow(graph, root, path, false, expr_span(value), "borrow")
	}
	if carriers, _, through := prov_read_through_carrier(graph, value, reads_only = true); through {
		return prov_reborrow_traversal(graph, carriers, expr_span(value), false)
	}
	if inout_result_holding(graph.k.c, value) != nil {
		walk_flow_expr(graph, value)
		place, _ := prov_inout_result_place(graph, value, expr_span(value))
		return place
	}
	return nil
}

// Where the place `prov_lend_copied_place` lent is cloned, at `span`.
@(private)
prov_use_lent_place :: proc(graph: ^Flow_Graph, lent: []int, span: Span) {
	if len(lent) > 0 {
		prov_emit(graph, Prov_Event{kind = .Live, sources = lent, span = span, hands_on = true})
	}
}
