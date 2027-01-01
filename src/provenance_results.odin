// What a call's result borrows and is in: resets, cross-thread checks, and result
// summaries substituted at the call (design.md "Temporaries and procedure boundaries").
package lokec

import "core:slice"

@(private)
prov_store_call_results :: proc(graph: ^Flow_Graph, v: ^Expr_Call, actuals: [][]int) -> []int {
	type := prov_type(graph, v)
	prov_effect_scope(
		graph, prov_effect_active(graph) && prov_type_has_region(graph.k.c, type),
		Prov_Effect_Call{prov_input_value(graph, v), .Result},
	)
	// A diverging call's value is never produced (design.md "Diverging
	// procedures"), so it contributes no sources.
	if type == TYPE_VOID || type == INVALID_TYPE || call_diverges(graph.k.c, v) {
		return nil
	}
	result: Prov_Call_Result
	if prov_result_is_inout(graph, v) {
		place := prov_inout_actuals(graph, v, actuals, type)
		loans := prov_inout_value(graph, place, type, v.span)
		result = prov_call_result_regions(graph, prov_input_value(graph, v), type)
		result.loans, result.place = loans, place
	} else {
		loans := prov_call_result(graph, v, actuals, type)
		prov_divide_halves(graph, v, actuals, loans)
		result = prov_call_result_regions(graph, prov_input_value(graph, v), type)
		result.loans = loans
	}
	graph.call_results[v] = result
	return result.loans
}

// standard-library.md "Splitting a mutable slice": the halves `split_at_mut`
// returns never overlap, so each is a part of a division of its own
// (`Prov_Division`), marked where the call makes it. Each half reborrows what
// the call was lent, so that a copy of one, as `halves.left`, extends it
// (`prov_reborrow`); a receiver that is itself a reborrow has linked them
// already.
@(private = "file")
prov_divide_halves :: proc(graph: ^Flow_Graph, v: ^Expr_Call, actuals: [][]int, halves: []int) {
	member := symbol_of(graph.k.c, call_contract_declaration(graph.k.c, v))
	if member == nil || member.synth != .Container_Op || member.container_op != .Split_At_Mut || len(halves) != 2 || len(actuals) == 0 {
		return
	}
	division := len(graph.divisions)
	append(&graph.divisions, Prov_Division{})
	left, right := division_marks(division)
	for half, index in halves {
		graph.division_of[half] = division
		if !prov_slot_is_reborrow(graph, half) {
			for lent in actuals[0] {
				prov_add_reborrow(graph, Prov_Reborrow{source = lent, derived = half, span = v.span, mutable = true, passes_on = true})
			}
		}
		prov_emit(graph, Prov_Event {
			kind = .Def, slot = half, loan = NO_LOAN, sources = prov_one(graph, half), span = v.span,
			division_mark = (index == 0 ? left : right) + 1,
		})
	}
}

// The regions a call's result is in and holds, which its fact operation
// replays.
@(private)
prov_call_result_regions :: proc(graph: ^Flow_Graph, id: Value_Id, type: Type_Id) -> Prov_Call_Result {
	return Prov_Call_Result{region = prov_call_region(graph, id, type), region_content = prov_call_region_content(graph, id)}
}

// Resets propagate through wrappers and indirect calls (design.md "@(allocator_reset)").
@(private)
prov_call_resets :: proc(graph: ^Flow_Graph, v: ^Expr_Call) {
	cursor := 0
	for argument in call_reset_arguments(graph.k.c, v, &cursor) {
		prov_reset(graph, prov_input_value(graph, argument), v.span, false, v)
	}
}

// design.md "@(cross_thread)": @(escape=static) already rules out a thread_local
// borrow; this checks thread affinity, erasure, and the allocator region.
// design.md "@(concurrent_regions)": the regions alone. Only a diagnosing walk
// does: a summary walk marks that there was something to check. A spawn's
// arguments are checked where the parent evaluates them, not in the call its
// `run` makes, which receives every one of them through the frame.
@(private)
prov_call_thread_checks :: proc(graph: ^Flow_Graph, v: ^Expr_Call) {
	c := graph.k.c
	info := underlying_info(c, call_proc_type(c, v))
	if !committing(c) || info == nil || len(info.param_thread_checks) == 0 || v in c.spawn_calls {
		return
	}
	if graph.mode != .Prov_Diagnose {
		graph.summary_only = true
		return
	}
	for argument, index in v.bound {
		if argument != nil && proc_param_thread_check(info, index) == .Regions {
			prov_event(graph, Prov_Event_Thread_Regions {
				prov_input_value(graph, argument), expr_span(argument), prov_owner_name(graph, argument), .Regions,
			})
		}
	}
	crossings := call_cross_thread_operands(c, v, graph.alloc)
	// A procedure value carries no state, so only its writes are checked
	// (`note_thread_spawn`).
	for crossing in crossings {
		if crossing.of_proc {
			continue
		}
		argument := crossing.operand
		base := expr_base(argument)
		if base == nil || base.type == INVALID_TYPE {
			continue
		}
		facts := transfer_facts(c, prov_transferred_type(c, argument), through_views = true)
		span := expr_span(argument)
		report_transfer_facts(c, base.type, facts, span)
		prov_event(graph, Prov_Event_Thread_Regions{prov_input_value(graph, argument), span, prov_owner_name(graph, argument), .Crosses})
	}
}

// design.md "Sharing with tasks", "Borrows crossing between tasks": the argument
// and result checks at a spawn; the solver checks thread_local borrows on crossing.
// Only a diagnosing walk makes them, and the `Cross` events the solver reads.
@(private)
prov_spawn_transfers :: proc(graph: ^Flow_Graph, s: ^Stmt_Spawn, call: ^Expr_Call, held, result: []int) {
	c := graph.k.c
	task := s.task
	if graph.mode != .Prov_Diagnose || !committing(c) {
		graph.summary_only = true
		return
	}
	info := underlying_info(c, call_proc_type(c, call))
	for argument, index in call.bound {
		if info == nil || index >= len(info.parameters) || index >= len(task.kinds) {
			continue
		}
		// A pack element is the task's own when it is a temporary or moved in.
		// One copied from a place the parent keeps is shared, as a copy of
		// what that place reaches, and so is a spread, as the slice it views.
		if call_packs(call, index) {
			for operand in call.variadic_pack {
				if operand.spread {
					prov_transfer_argument(c, operand.value, true)
					continue
				}
				_, moved := operand.value.(^Expr_Move)
				prov_transfer_argument(c, operand.value, !moved && expression_is_borrowed_place(operand.value))
			}
			continue
		}
		if argument == nil {
			continue
		}
		mode := param_mode_at(info, index)
		// A moved argument is the task's alone, even one copied into the frame.
		_, moved := argument.(^Expr_Move)
		prov_transfer_argument(c, argument, task.kinds[index] != .Owned && mode != .Inout && !moved)
	}
	if s.result != nil {
		if sym := symbol_of(c, task.result); sym != nil {
			report_transfer_facts(c, sym.type, transfer_facts(c, sym.type, through_views = true), call.span)
		}
	}
	report_thread_local_writes(c, call, graph.literal.symbol)
	prov_emit(graph, Prov_Event {
		kind = .Cross, sources = prov_join(graph, held, prov_load_deep(graph, held, call.span)),
		span = call.span, verb = "argument",
	})
	if len(result) > 0 {
		prov_emit(graph, Prov_Event {
			kind = .Cross, sources = prov_join(graph, result, prov_load_deep(graph, result, call.span)),
			span = call.span, verb = "result",
		})
	}
}

// design.md "Temporaries and procedure boundaries": a direct call substitutes
// argument roots into the callee's result summary. An indirect call has none,
// so its result derives from every escaping argument.
@(private = "file")
prov_call_result :: proc(
	graph: ^Flow_Graph,
	v: ^Expr_Call,
	actuals: [][]int,
	result_type: Type_Id,
) -> []int {
	c := graph.k.c
	// design.md "Shared ownership": a borrow from a handle derives from it. The
	// body can't show that through its `rawptr`, so it is asserted here.
	if len(actuals) > 0 && prov_receiver_is_shared_handle(graph, v) {
		if !type_is_carrier(c, result_type) {
			return prov_value_content(graph, actuals[0], result_type, v.span)
		}
		return prov_point_within(graph, actuals[0], {prov_parameter_type(graph, v, 0)}, prov_pointee_type(c, result_type), v.span)
	}
	// A result that is not itself a borrow can still hold one.
	if !type_carries_borrow(c, result_type).any || call_makes_container(c, v) {
		return nil
	}
	// design.md "Shared ownership": the payload's borrows land below the handle's
	// one step, as for a box; the library body hides them in a `rawptr`.
	if payload, fallible := shared_constructor_payload(c, v); payload != nil {
		return prov_wrapped_content(graph, v, actuals[0], prov_type(graph, payload), fallible ? 2 : 1)
	}
	// A conversion's result is its operand, carrier by carrier: a distinct
	// type and its underlying type share one carrier shape.
	if _, conversion := v.operation.(Call_Conversion); conversion && len(v.bound) == 1 && v.bound[0] != nil {
		if type_is_carrier(c, result_type) {
			return actuals[0]
		}
		return prov_project_content(graph, actuals[0], expr_base(v.bound[0]).type, nil, result_type, v.span)
	}
	callee := call_contract_declaration(c, v)
	if clone := call_plain_clone(c, v); clone != nil && prov_type(graph, v.bound[0]) == clone.owner_type {
		if type_is_carrier(c, result_type) {
			return actuals[0]
		}
		return prov_wrapped_content(graph, v, actuals[0], clone.owner_type, clone.synth == .Try_Clone ? 1 : 0)
	}
	direct := prov_has_direct_body(c, callee)
	prov_note_summary_dependency(graph, callee)
	out: []int
	if summary, found := result_summary(c, callee); found {
		// Sibling fields share one synthesized root per kind.
		synthetic := [3]Root_Id{NO_ROOT, NO_ROOT, NO_ROOT}
		read := prov_callback_result(graph, v, callee, result_type)
		if summary.content_type == result_type && len(summary.content) > 0 {
			content := prov_temp_content(graph, result_type)
			sources := make([][]int, len(content), graph.alloc)
			for slot, index in content {
				sources[index] = read
				for path in summary.content {
					if paths_overlap(graph.prov_slots[slot].path, path.path.steps) {
						leaf_type := path.path.truncated ? result_type : path.path.type
						sources[index] = prov_join(graph, sources[index], prov_substitute_result(graph, v, actuals, path.dependencies, leaf_type, &synthetic))
					}
				}
			}
			prov_define_parts(graph, content, sources, v.span)
			return content
		}
		out = prov_join(graph, read, prov_substitute_result(graph, v, actuals, summary.dependencies, result_type, &synthetic))
	} else if direct {
		// No summary yet is a forward fixed-point edge, not erased metadata.
		return nil
	} else {
		// Without a mapping every escaping argument can reach every result path.
		// Only a procedure can have copied a carrier out of what one reaches: an
		// operation of the compiler's own, as a conversion, hands back its operand.
		copied := INVALID_TYPE
		#partial switch _ in v.operation {
		case Call_Procedure, Call_Dyn_Slot:
			copied = result_type
		}
		escaping := prov_escaping_actuals(graph, v, actuals, copied)
		if copied != INVALID_TYPE {
			for &argument in escaping {
				argument.kept = prov_handed_back(graph, argument.kept, type_carries_borrow(c, result_type).mutable)
			}
		}
		if _, is_call := v.operation.(Call_Procedure); is_call && symbol_of(c, callee) == nil {
			append(&graph.plain_calls, v)
		}
		// design.md "Temporaries and procedure boundaries": with no escaping
		// argument to derive from, the result's root is unknown. An argument
		// borrowed only for the call establishes nothing.
		derives := false
		for argument in escaping {
			derives ||= len(argument.kept) > 0
		}
		if !derives {
			out = prov_synthetic_borrow(graph, v, .Unknown, result_type)
		}
		out = prov_join(graph, out, prov_callback_returned(graph, v, result_type))
		if type_is_carrier(c, result_type) {
			return prov_join(graph, prov_escaping_as(graph, escaping, result_type, v.span), out)
		}
		content := prov_temp_content(graph, result_type)
		sources := make([][]int, len(content), graph.alloc)
		for slot, index in content {
			sources[index] = prov_join(graph, prov_escaping_as(graph, escaping, graph.prov_slots[slot].content_type, v.span), out)
			prov_emit(graph, Prov_Event{kind = .Live, sources = sources[index], span = v.span})
		}
		prov_define_parts(graph, content, sources, v.span)
		return content
	}
	return type_is_carrier(c, result_type) ? out : prov_value_content(graph, out, result_type, v.span)
}

// design.md "Borrows crossing between tasks": what the result may hold that a
// callback the callee calls leaves in an argument, with the callback this call
// passes: its `thread_local` borrow, or while a body is summarized and the
// callback is that body's own, its stand-in.
@(private = "file")
prov_callback_result :: proc(graph: ^Flow_Graph, v: ^Expr_Call, callee: Symbol_Id, result_type: Type_Id) -> []int {
	consulted := make([dynamic]Symbol_Id, 0, 4, graph.alloc)
	reads := call_callback_reads(graph.k.c, v, callee, graph.literal.symbol, graph.mode == .Prov_Summary, &consulted)
	return prov_callback_loans(graph, v, reads, consulted[:], result_type)
}

// design.md "Global write effects", "Borrows crossing between tasks": a call through a
// value may return a borrow of a global, which an unknown root does not show: what each procedure the value may be
// returns, or while a body is summarized and the value is a callback that body
// received, the one its caller passes (`call_callback_returns`).
@(private = "file")
prov_callback_returned :: proc(graph: ^Flow_Graph, v: ^Expr_Call, result_type: Type_Id) -> []int {
	consulted := make([dynamic]Symbol_Id, 0, 4, graph.alloc)
	returned := call_callback_returns(graph.k.c, v, graph.literal.symbol, graph.mode == .Prov_Summary, &consulted)
	return prov_callback_loans(graph, v, returned, consulted[:], result_type)
}

@(private = "file")
prov_callback_loans :: proc(graph: ^Flow_Graph, v: ^Expr_Call, lefts: []Borrow_Left, consulted: []Symbol_Id, result_type: Type_Id) -> []int {
	prov_note_summary_dependencies(graph, consulted)
	out: []int
	for left in lefts {
		if left.callback != INVALID_SYMBOL {
			root := prov_forwarded_root(graph, left.callback, left.argument, v.span)
			out = prov_join(graph, out, prov_root_borrow(graph, root, result_type, v.span))
			continue
		}
		mutable := type_carries_borrow(graph.k.c, result_type).mutable
		out = prov_join(graph, out, prov_lent_borrow(graph, left.lent, mutable, v.span, carrier_noun(graph.k.c, result_type)))
	}
	return out
}

// The root of what the carriers stored in `global` view, for one a call handed on.
@(private = "file")
prov_stored_content_root :: proc(graph: ^Flow_Graph, global: Symbol_Id) -> Root_Id {
	if root, found := graph.stored_content_roots[global]; found {
		return root
	}
	root := prov_existing_content_root(graph, global, symbol_of(graph.k.c, global))
	graph.stored_content_roots[global] = root
	return root
}

// What a call hands on that borrows `lent`: the global, or with `contents`, what the
// carriers stored in it lead to, at any depth, or a copy of one of them.
@(private)
prov_lent_borrow :: proc(graph: ^Flow_Graph, lent: Lent_Global, mutable: bool, span: Span, what: string) -> []int {
	if !lent.contents {
		return prov_borrow(graph, prov_root_for_symbol(graph, lent.global), nil, mutable, span, what)
	}
	out := prov_borrow(graph, prov_stored_content_root(graph, lent.global), nil, mutable, span, what)
	out = prov_join(graph, out, prov_standing_content(graph, lent.global, span))
	if type_holds_or_leads_to_mutable(graph.k.c, symbol_of(graph.k.c, lent.global).type) {
		stored := prov_symbol_slots(graph, lent.global)
		out = prov_join(graph, out, stored)
		out = prov_join(graph, out, prov_load_deep(graph, stored, span, copied = {INVALID_TYPE, true, mutable}))
	}
	return out
}

// A borrow of all of `root`, at `type`'s capability and noun.
@(private = "file")
prov_root_borrow :: proc(graph: ^Flow_Graph, root: Root_Id, type: Type_Id, span: Span) -> []int {
	return prov_borrow(graph, root, nil, type_carries_borrow(graph.k.c, type).mutable, span, carrier_noun(graph.k.c, type))
}

// The value a call's `inout` result reads as, of `type`: the carriers stored in its
// `place`. Reading them is no use yet, as the call may only be a place to write.
@(private = "file")
prov_inout_value :: proc(graph: ^Flow_Graph, place: []int, type: Type_Id, span: Span) -> []int {
	if len(place) == 0 {
		return nil
	}
	content := prov_temp_content(graph, type)
	for slot in content {
		graph.prov_slots[slot].loaded = true
		prov_emit(graph, Prov_Event{kind = .Load, slot = slot, into = place, path = graph.prov_slots[slot].path, span = span})
	}
	return content
}

// design.md "`inout` results": the place a call's `inout` result names, of
// `result_type`, is in what an `inout` argument is, or in what a mutable carrier it is
// given leads to, where the callee's summary says it may be, or in what the callee
// reaches by itself, as a global.
@(private = "file")
prov_inout_actuals :: proc(graph: ^Flow_Graph, v: ^Expr_Call, actuals: [][]int, result_type: Type_Id) -> []int {
	c := graph.k.c
	proc_type := call_proc_type(c, v)
	callee := call_contract_declaration(c, v)
	prov_note_summary_dependency(graph, callee)
	summary, _ := result_summary(c, callee)
	direct := prov_has_direct_body(c, callee)
	// A place the body reaches by unsafe means, as a lock's guard does, is in nothing the
	// summary names, so any `inout` argument may have lent it.
	traced := summary.static || summary.thread || len(summary.globals) > 0 || len(summary.contents) > 0
	for wanted, index in summary.params {
		traced ||= wanted || summary.param_loads[index] != 0
	}
	out: []int
	for slots, index in actuals {
		is_inout := prov_argument_is_inout(graph, v, index)
		if !is_inout && (!type_carries_borrow(c, prov_parameter_type(graph, v, index)).mutable || proc_param_escape(c, proc_type, index) == .None) {
			continue
		}
		summarized := index < len(summary.params)
		loads := summarized ? summary.param_loads[index] != 0 : !direct
		if !loads && !(summarized && summary.params[index]) && !(is_inout && !traced) {
			continue
		}
		if is_inout {
			// Reached through what the argument holds, the place still ends with it, as
			// what a lock's guard hands out does.
			named := []Type_Id{prov_parameter_type(graph, v, index)}
			out = prov_join(graph, out, prov_point_within(graph, slots, named, result_type, v.span))
			if !loads {
				continue
			}
		}
		kept := prov_argument_kept(graph, v, proc_type, index, slots)
		out = prov_join(graph, out, prov_point_within(graph, kept, prov_types_reached(graph, v, index), result_type, v.span))
	}
	// Only with nothing of the call's to be in is the place unknown.
	summary.unknown = (summary.unknown || !direct) && len(out) == 0
	synthetic := [3]Root_Id{NO_ROOT, NO_ROOT, NO_ROOT}
	return prov_join(graph, out, prov_summary_roots(graph, v, summary.dependencies, result_type, true, "borrow", &synthetic))
}

// Whether argument `index` is lent as the place it is, `inout` or as a `self: ^`
// receiver, and not as a value.
@(private)
prov_argument_lends_place :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int) -> bool {
	input := prov_input_call(graph, v)
	return prov_argument_is_inout(graph, v, index) || index == 0 && input.has_receiver && input.receiver == .Borrow
}

// The types of what argument `index` names, `depth` loads down: what it points at,
// or the argument itself where it is lent, as a `self: ^` receiver is. A summary
// counts loads past `CARRIER_DEPTH` as that many, so those reach any type below.
@(private = "file")
prov_types_named :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index, depth: int) -> []Type_Id {
	if depth >= CARRIER_DEPTH {
		return prov_types_reached(graph, v, index)
	}
	c := graph.k.c
	named := []Type_Id{prov_parameter_type(graph, v, index)}
	if !prov_argument_lends_place(graph, v, index) {
		named = types_pointed_at(c, named, context.temp_allocator)
	}
	for _ in 0 ..< depth {
		named = types_pointed_at(c, named, context.temp_allocator)
	}
	return slice.clone(named, context.temp_allocator)
}

// The types of everything argument `index` leads to, any number of loads down.
@(private)
prov_types_reached :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int) -> []Type_Id {
	reached := slice.clone_to_dynamic(prov_types_named(graph, v, index, 0), context.temp_allocator)
	for from := 0; from < len(reached); {
		next := types_pointed_at(graph.k.c, reached[from:], context.temp_allocator)
		from = len(reached)
		for type in next {
			append_unique(&reached, type)
		}
	}
	return reached[:]
}

@(private)
prov_receiver_is_shared_handle :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> bool {
	sym := symbol_of(graph.k.c, v.resolution.chosen_overload)
	if sym == nil || !sym.has_receiver {
		return false
	}
	return type_is_shared_handle(graph.k.c, sym.owner_type)
}

// Substitutes one result path's dependencies, matching parameter paths by shape.
@(private)
prov_substitute_result :: proc(
	graph: ^Flow_Graph,
	v: ^Expr_Call,
	actuals: [][]int,
	dependencies: Result_Dependencies,
	type: Type_Id,
	synthetic: ^[3]Root_Id,
) -> []int {
	pointee := prov_pointee_type(graph.k.c, type)
	out: []int
	for depths, index in dependencies.param_loads {
		if index >= len(actuals) {
			continue
		}
		// design.md "Procedure result contracts": a `self: ^` receiver's actual
		// also holds what its place holds, which is what one load through the
		// receiver reads, selected at the loaded path. Loading through those
		// carriers instead would reach what every field views, and loading
		// through the borrow of the place adds nothing but, for a temporary,
		// the temporary itself.
		through := actuals[index]
		held: []int
		held_type := prov_parameter_type(graph, v, index)
		if content, found := graph.receiver_content[v]; found && index == 0 {
			through, held = nil, content
		} else if call_packs(v, index) {
			// design.md "Variadic parameters": the operands are what one load through the
			// pack reads, but for a spread copied into it, which stands as the pack does.
			operands, split := graph.pack_operands[v]
			through, held = operands.spreads, split ? operands.elements : through
			held_type = slice_element(graph.k.c, held_type)
		}
		shape, below := prov_parameter_load_shape(graph, v, index)
		// A record holds the carriers its loads start along, whatever lent it.
		if below > 0 {
			through, held = nil, through
			if stored, found := prov_inout_stored(graph, v, index); found {
				held = stored
			}
		}
		remaining := depths
		for depth in next_load_depth(&remaining) {
			// A load narrowed to some of the pointee's paths goes along only
			// those, and so do the loads below it, the last along its own.
			loaded: []int
			for route in result_load_routes(graph.k.c, dependencies, index, depth, shape, below, graph.alloc) {
				loaded = prov_join(graph, loaded, prov_load_held(graph, held, held_type, depth + below, route, type, v.span))
				loaded = prov_join(graph, loaded, prov_load_deep(graph, through, v.span, depth, route, prov_held_by_value(graph.k.c, type)))
			}
			named := prov_types_named(graph, v, index, depth)
			out = prov_join(graph, out, prov_point_within(graph, loaded, named, pointee, v.span))
		}
	}
	for wanted, index in dependencies.params {
		if !wanted || index >= len(actuals) {
			continue
		}
		lent := prov_handed_back(graph, actuals[index], type_carries_borrow(graph.k.c, type).mutable)
		paths := index < len(dependencies.param_paths) ? dependencies.param_paths[index] : nil
		param_type := prov_parameter_type(graph, v, index)
		shape := carrier_shape(graph.k.c, param_type)
		if len(paths) == 0 || len(paths) != len(shape) {
			named := prov_types_named(graph, v, index, 0)
			out = prov_join(graph, out, prov_point_within(graph, lent, named, pointee, v.span))
			continue
		}
		// A view copied out of the place keeps no borrow of it (design.md "Weakening and
		// reborrows"), where a mutable one reborrows what is stored there.
		stored, copied := []int{}, !type_carries_borrow(graph.k.c, type).mutable
		if copied {
			stored, copied = prov_inout_stored(graph, v, index)
		}
		if !copied {
			stored = lent
		}
		for named, position in paths {
			if named {
				held := prov_select_content(graph, stored, param_type, shape[position].steps)
				path := shape[position]
				named := types_pointed_at(graph.k.c, {path.truncated ? path.cut : path.type}, context.temp_allocator)
				out = prov_join(graph, out, prov_point_within(graph, held, named, pointee, v.span))
			}
		}
	}
	c := graph.k.c
	out = prov_join(graph, out,
		prov_summary_roots(graph, v, dependencies, pointee, type_carries_borrow(c, type).mutable, carrier_noun(c, type), synthetic))
	if dependencies.precision != {} && len(out) > 0 {
		// It holds what the result does, so it reborrows what that would
		// (design.md "Weakening and reborrows").
		slot := prov_temp_slot(graph)
		graph.prov_slots[slot].precision = dependencies.precision
		prov_slot_takes(graph, slot, prov_held_by_value(graph.k.c, type))
		prov_define_one_content(graph, slot, out, v.span)
		return prov_one(graph, slot)
	}
	return out
}

// design.md "Weakening and reborrows": what a call hands back of `lent`. A mutable borrow
// made for the call excludes others until the call is over, whatever takes the result, which
// holds one of its own from then on, `mutable` or not. So weakening that says nothing of
// the call.
@(private = "file")
prov_handed_back :: proc(graph: ^Flow_Graph, lent: []int, mutable: bool) -> (out: []int) {
	for slot in lent {
		held := prov_one(graph, slot)
		if loan := prov_slot_fresh_loan(graph, slot); loan != NO_LOAN && graph.loans[int(loan)].mutable {
			taken := graph.loans[int(loan)]
			held = prov_borrow(graph, taken.root, taken.path, mutable, taken.span, taken.what)
		}
		out = prov_join(graph, out, held)
	}
	return
}

// The carriers that the place given to `inout` parameter `index` stores, without the
// borrow of the place that the call was lent.
@(private)
prov_inout_stored :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int) -> (stored: []int, ok: bool) {
	argument := v.bound[index]
	if argument == nil || !prov_argument_is_inout(graph, v, index) {
		return
	}
	if _, _, named := prov_place_of(graph, argument); named {
		return prov_carrier_slots(graph, argument), true
	}
	carriers: []int
	below: []Proj_Step
	if prov_place_reservable(graph, argument) {
		carriers, below, ok = prov_read_through_carrier(graph, argument, reads_only = true, reads = false, again = true)
	} else {
		carriers, ok = prov_inout_result_place(graph, argument, v.span)
	}
	if ok {
		stored = prov_load_content(graph, carriers, below, prov_type(graph, argument), v.span, reads_only = true, place = argument)
	}
	return
}

// The roots besides its arguments that a result with `dependencies` borrows, each
// borrowed as `what`: the globals it names and what they hold, and storage only its
// duration is known of, which `synthetic` keeps one root of each kind for. What the
// result points at, or the place an `inout` result is, is a `pointee`.
@(private = "file")
prov_summary_roots :: proc(
	graph: ^Flow_Graph, v: ^Expr_Call, dependencies: Result_Dependencies, pointee: Type_Id, mutable: bool, what: string,
	synthetic: ^[3]Root_Id,
) -> []int {
	out: []int
	// design.md "Global write effects": a borrow of a named global is a loan on
	// that global's own root, as the same borrow written here would be.
	for global in dependencies.globals {
		borrow := prov_borrow(graph, prov_root_for_symbol(graph, global), nil, mutable, v.span, what)
		named := []Type_Id{symbol_of(graph.k.c, global).type}
		out = prov_join(graph, out, prov_point_within(graph, borrow, named, pointee, v.span))
	}
	for global in dependencies.contents {
		out = prov_join(graph, out, prov_lent_borrow(graph, {global = global, contents = true}, mutable, v.span, what))
	}
	kinds := [3]Root_Kind{.Static, .Thread_Local, .Unknown}
	wanted := [3]bool{dependencies.static, dependencies.thread, dependencies.unknown || dependencies.local}
	for needed, index in wanted {
		if !needed {
			continue
		}
		if synthetic[index] == NO_ROOT {
			synthetic[index] = prov_synthetic_root(graph, v, kinds[index])
		}
		out = prov_join(graph, out, prov_borrow(graph, synthetic[index], nil, mutable, v.span, what))
	}
	return out
}

// What `depth` loads read, along `route`, into a result of type `copied`, where the first
// is of a value of type `type` whose carriers are `held`: what the place of a `self: ^`
// receiver holds, or an element of a pack.
@(private = "file")
prov_load_held :: proc(graph: ^Flow_Graph, held: []int, type: Type_Id, depth: int, route: Load_Route, copied: Type_Id, span: Span) -> []int {
	if len(held) == 0 {
		return nil
	}
	selected := prov_select_content(graph, held, type, route.first)
	if depth == 1 {
		return selected
	}
	return prov_load_deep(graph, selected, span, depth - 1, Load_Route{last = route.last}, prov_held_by_value(graph.k.c, copied))
}

// `param_load_shape` of parameter `index`. A `self: ^` receiver's signature type is the
// pointee itself.
@(private)
prov_parameter_load_shape :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int) -> (shape: []Carrier_Path, held: int) {
	type := prov_parameter_type(graph, v, index)
	if input := prov_input_call(graph, v); index == 0 && input.has_receiver && input.receiver == .Borrow {
		return carrier_shape(graph.k.c, type), 0
	}
	return param_load_shape(graph.k.c, type)
}

@(private)
prov_note_summary_dependencies :: proc(graph: ^Flow_Graph, targets: []Symbol_Id) {
	for target in targets {
		prov_note_summary_dependency(graph, target)
	}
}

@(private)
prov_note_summary_dependency :: proc(graph: ^Flow_Graph, callee: Symbol_Id) {
	if graph.mode != .Prov_Summary || !prov_has_direct_body(graph.k.c, callee) {
		return
	}
	if is_contract_join(graph.k.c, callee) {
		for member in symbol_of(graph.k.c, callee).members {
			prov_note_summary_dependency(graph, member)
		}
		return
	}
	append_unique(&graph.summary_callees, callee)
}

@(private = "file")
prov_synthetic_root :: proc(graph: ^Flow_Graph, v: ^Expr_Call, kind: Root_Kind) -> Root_Id {
	name: string
	#partial switch kind {
	case .Static:       name = "static storage"
	case .Thread_Local: name = "`thread_local` storage"
	case:               name = "unknown storage"
	}
	return prov_new_root(graph, kind, v.span, name)
}

@(private)
prov_synthetic_borrow :: proc(graph: ^Flow_Graph, v: ^Expr_Call, kind: Root_Kind, type: Type_Id) -> []int {
	root := prov_synthetic_root(graph, v, kind)
	return prov_borrow(
		graph,
		root,
		nil,
		carrier_is_mutable(graph.k.c, type),
		v.span,
		carrier_noun(graph.k.c, type),
	)
}

// Whether the result reaches this parameter only through a view it holds: a
// narrowed summary entry means exactly that, since `merge_param_paths` widens
// on any loan of the parameter's own storage.
@(private)
prov_result_reads_through_receiver :: proc(c: ^Compiler, v: ^Expr_Call, type: Type_Id, index: int) -> bool {
	// A mutable yield keeps naming the receiver (design.md "By-reference
	// iteration"); a mutable slice out of `operator([:])` reborrows the view
	// it reads through instead (design.md "Indexing and slicing").
	sym := symbol_of(c, v.resolution.chosen_overload)
	if type_carries_borrow(c, type).mutable && (sym == nil || sym.operator != "[:]") {
		return false
	}
	summary, found := result_summary(c, call_contract_declaration(c, v))
	if !found || index >= len(summary.param_paths) {
		return false
	}
	if summary.param_loads[index] != 0 && !summary.params[index] {
		return true
	}
	for named in summary.param_paths[index] {
		if named {
			return true
		}
	}
	return false
}

// What `callee`'s result may depend on, where its body says: nothing yet for a summary still
// to be made, as at a direct call. What a caller took it to be instead would stay in the
// caller's own summary, and which of a recursion is summarized first would decide it.
@(private)
prov_result_summary :: proc(c: ^Compiler, callee: Symbol_Id) -> (summary: Result_Provenance, known: bool) {
	if summary, known = result_summary(c, callee); known || !prov_has_direct_body(c, callee) {
		return summary, known
	}
	return new_result_provenance(c, len(symbol_of(c, callee).param_symbols), INVALID_TYPE, c.analysis_allocator), true
}

prov_has_direct_body :: proc(c: ^Compiler, id: Symbol_Id) -> bool {
	if is_contract_join(c, id) {
		for member in symbol_of(c, id).members {
			if !prov_has_direct_body(c, member) {
				return false
			}
		}
		return true
	}
	sym := symbol_of(c, id)
	if sym == nil || sym.kind != .Proc {
		return false
	}
	if is_selected_code(c, id) {
		return true // one that is never summarized, so a call of it adds nothing
	}
	if sym.proc_literal != nil {
		return sym.proc_literal.body != nil
	}
	if literal := sym.decl != nil ? decl_proc(sym.decl) : nil; literal != nil {
		return literal.body != nil
	}
	// A hook member's declaration is not a procedure declaration; the
	// checked-body registry is authoritative for it.
	return c.checked_body_symbols[id]
}
