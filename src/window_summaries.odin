// Which parameters a body may reach through while the tasks of its own `parallel`
// blocks run (design.md "Globals while tasks run"): only its callers know whether a
// global stores what such a parameter leads to.
package lokec

import "core:slice"

// `through` says what is reached as a result contract says what a result holds: which
// parameters, along which paths, and how many loads down, so a call gives it the
// carriers it stands for (`prov_substitute_result`). `at` says where each parameter is
// first reached. `callbacks`: a procedure the body received may, called through a value,
// reach through what the body gives it, which is taken to be anything it has; a direct
// call resolves it where it passes one (`Call_Part`).
Window_Summary :: struct {
	through:   Result_Dependencies,
	at:        []Effect_Source,
	callbacks: bool,
}

// What the sources of a `Task_Argument` event are to the call it is of: what `callee`
// reaches while tasks it started run, at `source` where one place is known.
Task_Argument :: struct {
	callee: Symbol_Id,
	source: Effect_Source,
}

// The bodies with a summary, by their index in `checked_bodies` and callees first: each
// may run a block and has a parameter that can lead to a carrier no window may reach
// through. None where no global stores one.
@(private = "file")
window_bodies :: proc(c: ^Compiler) -> []int {
	out := make([dynamic]int, context.temp_allocator)
	if !c.effect_program.stores_hazards {
		return nil
	}
	for body in c.effect_program.callees_first {
		symbol := c.checked_bodies[body].literal.symbol
		if body_summary(c, symbol).spawns && receives_hazard(c, symbol) {
			append(&out, body)
		}
	}
	return out[:]
}

@(private)
globals_store_hazard :: proc(c: ^Compiler) -> bool {
	for sym, index in c.symbols {
		if sym != nil && sym.kind == .Var && symbol_outlives_bodies(sym) && shared_carrier_hazard(c, Symbol_Id(index)).type != INVALID_TYPE {
			return true
		}
	}
	return false
}

@(private = "file")
receives_hazard :: proc(c: ^Compiler, body: Symbol_Id) -> bool {
	for id in symbol_of(c, body).param_symbols {
		if param := symbol_of(c, id); param != nil && type_shared_hazard(c, param.type).type != INVALID_TYPE {
			return true
		}
	}
	return false
}

// Settles `Compiler.window_summaries`, after the write effects and the result summaries
// have. A round visits every body, and only a call to one not visited before it, as in a
// recursion, asks for another. False when `analysis_poll` abandoned it.
settle_window_summaries :: proc(k: ^Checker) -> bool {
	c := k.c
	bodies := window_bodies(c)
	c.window_summaries = make(map[Symbol_Id]^Window_Summary, c.semantic_allocator)
	for body in bodies {
		symbol := c.checked_bodies[body].literal.symbol
		count := len(symbol_of(c, symbol).param_symbols)
		summary := new(Window_Summary, c.semantic_allocator)
		summary.through = new_result_provenance(c, count, INVALID_TYPE, c.semantic_allocator).dependencies
		summary.at = make([]Effect_Source, count, c.semantic_allocator)
		c.window_summaries[symbol] = summary
	}
	c.window_facts_pending = true
	defer c.window_facts_pending = false
	for grew := true; grew; {
		grew = false
		for body in bodies {
			if analysis_abandoned(c) {
				return false
			}
			grew |= summarize_window(k, c.checked_bodies[body].literal)
		}
	}
	return true
}

@(private = "file")
summarize_window :: proc(k: ^Checker, literal: ^Expr_Proc) -> bool {
	c := k.c
	defer free_all(c.analysis_allocator)
	summary := c.window_summaries[literal.symbol]
	grew := false
	if index, found := c.effect_program.index_of[literal.symbol]; found && !summary.callbacks {
		for part in closing_parts(c, index) {
			if reached, _ := window_of_part(c, part); reached != nil {
				summary.callbacks, grew = true, true
				break
			}
		}
	}
	graph := build_flow_graph(k, literal, .Prov_Summary)
	state := Prov_Solve{graph = graph, k = k}
	if !prepare_state(&state) {
		return grew
	}
	solve_reaching(&state)
	window := task_window(&state)
	for block, id in graph.blocks {
		if !solve_enter_block(&state, block) {
			continue
		}
		mask := slice.clone(window[id], graph.alloc) if graph.has_window_event else nil
		for event in block.prov {
			reaches := false
			source := Effect_Source{span = event.span}
			#partial switch event.kind {
			case .Task_Argument:
				source.via = graph.task_arguments[event.slot].callee
				reaches = true
			case .Task_Start:
				reaches = true
			case .Reach, .Escape, .Retain, .Publish:
				reaches = window_is_open(mask)
			}
			if reaches {
				for slot in event.sources {
					grew |= merge_window_loans(&state, slot, source, summary)
				}
			}
			run_prov_event(&state, event, state.reach, state.ended)
			window_step(graph, mask, event)
		}
	}
	return grew
}

@(private = "file")
merge_window_loans :: proc(state: ^Prov_Solve, slot: int, source: Effect_Source, into: ^Window_Summary) -> bool {
	graph := state.graph
	grew := false
	loans := set_bits(reach_row(state, state.reach, slot), state.loans)
	for index in next_set_bit(&loans) {
		root := graph.roots[int(graph.loans[index].root)]
		if root.kind != .Param || root.param_index < 0 || root.param_index >= len(into.at) {
			continue
		}
		if merge_loan_provenance(state, &into.through, index) {
			grew = true
		}
		merge_precision(&into.through.precision, state.precision[slot])
		if at := &into.at[root.param_index]; at.span == (Span{}) {
			at^ = source
		}
	}
	return grew
}

// What the body `part` of a call runs may reach of its parameters while its tasks run,
// or nil for nothing. `unplaced`: nothing says which, so whatever the call is handed.
@(private)
window_of_part :: proc(c: ^Compiler, part: Call_Part) -> (summary: ^Window_Summary, unplaced: bool) {
	summary = c.window_summaries[c.effect_program.bodies[part.body].symbol]
	if summary == nil {
		return
	}
	reaches := false
	for _, index in summary.at {
		reaches ||= result_uses_param(summary.through, index)
	}
	callbacks := part.whole && summary.callbacks
	if !reaches && !callbacks {
		return nil, false
	}
	return summary, callbacks || part.callback >= 0
}

// `from` narrowed to what it says of parameter `index`.
@(private)
parameter_dependencies :: proc(from: Result_Dependencies, index: int, allocator := context.temp_allocator) -> Result_Dependencies {
	out := Result_Dependencies{precision = from.precision}
	new_parameter_rows(&out, len(from.params), allocator)
	out.params[index], out.param_paths[index] = from.params[index], from.param_paths[index]
	out.param_loads[index], out.param_load_paths[index] = from.param_loads[index], from.param_load_paths[index]
	return out
}
