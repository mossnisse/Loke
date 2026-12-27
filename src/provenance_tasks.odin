// Spawn statements and `parallel` blocks: what a task holds until its join
// (design.md "Task borrows and the join").
package lokec

// design.md "Task borrows and the join": a spawn is checked as
// a call whose duration extends to the join. What its arguments lend and
// carry, and the result local it reserves, are held by the block's hidden
// scope from here on, so its drop at the join is a use of every loan. The
// result takes the call's provenance as an assignment would, with no access:
// the parent cannot reach it before the join.
@(private)
prov_spawn :: proc(graph: ^Flow_Graph, s: ^Stmt_Spawn) {
	call, is_call := s.call.(^Expr_Call)
	if !is_call {
		return
	}
	// A spawn that failed to lower, which was reported, starts no task: its
	// call's effects would be recorded for a task site that is never added.
	if s.task == nil {
		walk_flow_expr(graph, call)
		return
	}
	outer, outer_held, outer_pooled := graph.spawning, graph.spawn_held, graph.spawning_pooled
	graph.spawning, graph.spawn_held = call, nil
	graph.spawning_pooled = s.task.pooled
	graph.task_reserve = {}
	result := walk_flow_expr(graph, call)
	held := graph.spawn_held
	graph.spawning, graph.spawn_held, graph.spawning_pooled = outer, outer_held, outer_pooled
	task := s.task
	prov_spawn_transfers(graph, s, call, held, result)
	if s.result != nil {
		// A local, so a place of a root of its own.
		if root, path, ok := prov_place_of(graph, s.result); ok {
			prov_store_value(graph, s.result, call, root, path, result, call.span)
			held = prov_join(graph, held, prov_borrow(graph, root, path, true, s.result.span, "task result"))
		}
	}
	// The task runs from here: what it reaches, and what the parent does
	// until the join, are checked against the globals (design.md "Globals while
	// tasks run").
	runs := spawn_runs(graph, s)
	graph.has_window_event = true
	name := spawn_callee_name(graph.k.c, call)
	// The task may read what the storage it is lent holds, at any depth, for as
	// long as it runs, so those borrows last until the join too. They are held
	// apart from the arguments' own: the task waits on none of them, so the join
	// check passes over them (design.md "Releasing before the join"). The load
	// uses again what the call used, which is reported there, and comes before
	// the task's own reborrows suspend what it reads through.
	content, held_apart := graph.task_content[task.scope]
	reached: []int
	if held_apart && len(held) > 0 {
		reached = prov_one(graph, prov_temp_slot(graph))
		graph.has_content_load = true
		prov_emit(graph, Prov_Event{kind = .Load, slot = reached[0], into = held, load = .Deep, span = s.span, repeats_inner = true})
	}
	append(&graph.task_sites, Task_Site {
		block = prov_window_bit(graph, task.scope), reserve = graph.task_reserve, span = s.span, call = call, runs = runs, name = name,
	})
	prov_emit(graph, Prov_Event{
		kind = .Task_Start, slot = len(graph.task_sites) - 1, symbol = runs, sources = prov_join(graph, held, reached), span = s.span,
		name = name,
	})
	slot, found := graph.task_slots[task.scope]
	hold, has_hold := graph.spawn_holds[s]
	if !found || !has_hold {
		return // registered by `prov_enter_parallel` unless its block failed to lower
	}
	join := s.span
	if scope := symbol_of(graph.k.c, task.scope); scope != nil {
		join = scope.span
	}
	prov_hold_until_join(graph, slot, held, s.span, join)
	prov_spawn_reborrows(graph, hold, held, s.span, join)
	if len(reached) > 0 {
		prov_hold_until_join(graph, content, reached, s.span, join)
	}
}

// design.md "Globals while tasks run": a call that may start a task holds what its
// arguments and its captures lend it while the task runs, so a mutable borrow of a global
// among that is checked as one in use at a `spawn` is. Only a diagnosing walk does,
// as the check reads the thread summaries: a summary walk marks that there was a call.
@(private)
prov_lend_to_tasks :: proc(graph: ^Flow_Graph, v: ^Expr_Call, callee: []int, actuals: [][]int) {
	c := graph.k.c
	if !prov_checks_lent_to_tasks(graph) {
		return
	}
	input := prov_input_call(graph, v)
	lent := callee
	for actual, index in actuals {
		if input.arguments[index].mode == .Inout || prov_type_reaches_mutable(c, input.arguments[index].type) {
			lent = prov_join(graph, lent, actual)
		}
	}
	if len(lent) == 0 {
		return
	}
	target, known := call_effect(c, v)
	target.span = v.span
	if known {
		prov_lend_to_tasks_of(graph, target, lent, v.span)
	}
}

@(private = "file")
prov_checks_lent_to_tasks :: proc(graph: ^Flow_Graph) -> bool {
	c := graph.k.c
	return c.global_writes_ready && !c.thread_facts_pending && c.thread_summaries_wanted &&
	       (graph.mode != .Prov_Diagnose || len(c.lent_globals) > 0 || len(c.thread_exit_drops) > 0)
}

// `prov_lend_to_tasks` for a call of `target` given what holds `lent`.
@(private = "file")
prov_lend_to_tasks_of :: proc(graph: ^Flow_Graph, target: Effect_Call, lent: []int, span: Span) {
	if !effect_call_spawns(graph.k.c, graph.literal.symbol, target) {
		return
	}
	if graph.mode != .Prov_Diagnose {
		graph.summary_only = true
	} else {
		prov_emit(graph, Prov_Event{kind = .Task_Call, sources = prov_join(graph, lent, prov_load_deep(graph, lent, span)), span = span})
	}
}

// design.md "Globals while tasks run": what a call that may start tasks reaches of its
// arguments while they run, by its callee's `Window_Summary`. A callback the callee runs
// is given arguments of the callee's own, and what a called value captured is apart from
// its arguments, so either may reach through anything the call is handed.
@(private)
prov_task_arguments :: proc(graph: ^Flow_Graph, v: ^Expr_Call, callee: []int, actuals: [][]int) {
	c := graph.k.c
	target, known := call_effect(c, v)
	target.span = v.span
	if !known || !prov_checks_task_arguments(graph, target) {
		return
	}
	for part in call_parts(c, graph.literal.symbol, target, open = !c.window_facts_pending) {
		summary, unplaced := window_of_part(c, part)
		if summary == nil {
			continue
		}
		if unplaced || len(callee) > 0 || len(summary.at) != len(actuals) {
			given := callee
			for actual in actuals {
				given = prov_join(graph, given, actual)
			}
			prov_task_argument(graph, part, {}, prov_join(graph, given, prov_load_deep(graph, given, v.span)), v.span)
			continue
		}
		synthetic := [3]Root_Id{NO_ROOT, NO_ROOT, NO_ROOT}
		for source, index in summary.at {
			if result_uses_param(summary.through, index) {
				through := parameter_dependencies(summary.through, index, graph.alloc)
				prov_task_argument(graph, part, source, prov_substitute_result(graph, v, actuals, through, INVALID_TYPE, &synthetic), v.span)
			}
		}
	}
}

// The language calls each of `callees` itself, as a lifecycle hook, an `==`, or an iterator's
// `next`, and gives it a value that holds `held`. As for a written call, what the value holds
// is in use, the callee may write through the mutable carriers its parameter has, and it may
// reach through them while tasks run, its own or this body's. `id` is what holds the value,
// if it has a name.
@(private)
prov_give_implicitly :: proc(graph: ^Flow_Graph, callees: []Symbol_Id, held: []int, span: Span, verb: string, id := INVALID_SYMBOL) {
	c := graph.k.c
	if len(callees) == 0 || len(held) == 0 {
		return
	}
	prov_emit(graph, Prov_Event{kind = .Live, sources = held, span = span})
	for callee in callees {
		if type_holds_or_leads_to_mutable(c, symbol_of(c, callee).params[0]) {
			prov_write_held(graph, held, id, span, verb)
			break
		}
	}
	for callee in callees {
		prov_give_beside_tasks(graph, {callee = callee}, held, span)
	}
}

// What a call of `target`, given a value that holds `held`, may reach through it while
// tasks run, the call's own or this body's.
@(private)
prov_give_beside_tasks :: proc(graph: ^Flow_Graph, target: Effect_Call, held: []int, span: Span) {
	if len(held) == 0 {
		return
	}
	c := graph.k.c
	prov_reach_handed(graph, held, span)
	if prov_checks_lent_to_tasks(graph) {
		prov_lend_to_tasks_of(graph, target, held, span)
	}
	if !prov_checks_task_arguments(graph, target) {
		return
	}
	for part in call_parts(c, graph.literal.symbol, target, open = true) {
		if summary, _ := window_of_part(c, part); summary != nil {
			prov_task_argument(graph, part, {}, prov_join(graph, held, prov_load_deep(graph, held, span)), span)
		}
	}
}

// Whether this walk records what `target` reaches while tasks it starts run: a
// diagnosing one, or one settling the window summaries. Any other summary walk of a call
// that may start tasks marks that a diagnosing one would.
@(private = "file")
prov_checks_task_arguments :: proc(graph: ^Flow_Graph, target: Effect_Call) -> bool {
	c := graph.k.c
	if !c.global_writes_ready || c.thread_facts_pending || !c.thread_summaries_wanted ||
	   !effect_call_spawns(c, graph.literal.symbol, target) {
		return false
	}
	if graph.mode == .Prov_Summary && !c.window_facts_pending {
		graph.summary_only = true
		return false
	}
	return true
}

@(private = "file")
prov_task_argument :: proc(graph: ^Flow_Graph, part: Call_Part, source: Effect_Source, given: []int, span: Span) {
	if len(given) == 0 {
		return
	}
	graph.has_window_event = true
	append(&graph.task_arguments, Task_Argument{graph.k.c.effect_program.bodies[part.body].symbol, source})
	prov_emit(graph, Prov_Event{kind = .Task_Argument, slot = len(graph.task_arguments) - 1, sources = given, span = span})
}

// The procedure a spawn's task runs: its `run` wrapper, or the declared
// callee when the effect analysis has no body for the wrapper.
@(private = "file")
spawn_runs :: proc(graph: ^Flow_Graph, s: ^Stmt_Spawn) -> Symbol_Id {
	callee := s.call.(^Expr_Call).resolution.symbol
	sym := symbol_of(graph.k.c, callee)
	if s.task.run in graph.k.c.effect_program.index_of || s.task.through_value || sym == nil || sym.synth != .None {
		return s.task.run
	}
	return callee
}

// design.md "Task borrows and the join": every exit of a `parallel` block
// joins its tasks, including an exit the walk reaches before a spawn that a
// loop's back edge runs earlier. So the slot of what the block's tasks lend,
// each spawn site's reborrow slot, and a pooled block's tasks are registered
// as the block is entered, before the walk reaches any exit.
@(private)
prov_enter_parallel :: proc(graph: ^Flow_Graph, s: ^Stmt_Parallel) {
	if len(s.spawns) == 0 {
		return
	}
	prov_window_bit(graph, s.scope)
	graph.task_slots[s.scope] = prov_task_hold_slot(graph)
	graph.task_content[s.scope] = prov_task_hold_slot(graph)
	holds := make([dynamic]int, 0, len(s.spawns), graph.alloc)
	tasks: [dynamic]Pool_Task
	for spawn in s.spawns {
		hold := prov_task_hold_slot(graph)
		append(&holds, hold)
		graph.spawn_holds[spawn] = hold
		if spawn.task.pooled {
			if tasks == nil {
				tasks = make([dynamic]Pool_Task, 0, len(s.spawns), graph.alloc)
			}
			append(&tasks, Pool_Task{runs = spawn_runs(graph, spawn), name = spawn_callee_name(graph.k.c, spawn.call.(^Expr_Call))})
		}
	}
	graph.task_holds[s.scope] = holds[:]
	if tasks != nil {
		graph.pool_tasks[s.scope] = tasks[:]
	}
}

@(private = "file")
prov_task_hold_slot :: proc(graph: ^Flow_Graph) -> int {
	slot := prov_temp_slot(graph)
	graph.prov_slots[slot].task_hold = true
	return slot
}

// Adds what a task holds to `slot`. Earlier tasks, of another spawn or of this
// one on an earlier iteration, still hold theirs through this spawn's own
// accesses: a redefinition alone is not a use of what it keeps, so the slot is
// used first, at the join, which is what holds it.
@(private = "file")
prov_hold_until_join :: proc(graph: ^Flow_Graph, slot: int, held: []int, span, join: Span) {
	prov_emit(graph, Prov_Event{kind = .Live, sources = prov_one(graph, slot), span = join})
	prov_emit(graph, Prov_Event{kind = .Def, slot = slot, loan = NO_LOAN, sources = prov_join(graph, prov_one(graph, slot), held), span = span})
}

// design.md "Task borrows and the join": a carrier loaded out of a place, as `l^.to`, is
// reborrowed as one passed by name is, under the capability of the parameter it is
// lent to, which only the call knows.
@(private)
prov_spawn_lends_loaded :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int, actual: []int) {
	mutable := type_carries_borrow(graph.k.c, prov_parameter_type(graph, v, index)).mutable
	for slot in actual {
		if !graph.prov_slots[slot].loaded {
			continue
		}
		derived := prov_reborrow_into_temp(graph, slot, v.span, mutable)
		graph.spawn_held = prov_join(graph, graph.spawn_held, prov_one(graph, derived))
	}
}

// design.md "Task borrows and the join": a carrier the spawned call reborrows stays
// reborrowed until the join, as far as the reborrow's own capability says. The hold
// is the spawn site's own, so the next spawn's argument is not mistaken for what an
// earlier task holds, and a loop's chunk binding may be lent again on the next step.
@(private = "file")
prov_spawn_reborrows :: proc(graph: ^Flow_Graph, hold: int, held: []int, span, join: Span) {
	reborrows := false
	existing := len(graph.reborrows)
	for lent in held {
		deriving := prov_reborrows_deriving(graph, lent)
		deriving.before = existing
		for taken in prov_next_reborrow(graph, &deriving) {
			reborrow := taken^
			reborrows = true
			prov_add_reborrow(graph, Prov_Reborrow {
				source = reborrow.source, derived = hold, span = span, mutable = reborrow.mutable, passes_on = reborrow.passes_on, pending = reborrow.pending,
				lent_by = reborrow.lent_by,
			})
		}
		if prov_slot_may_come_to_reborrow(graph, lent) {
			reborrows = true
			prov_add_reborrow(graph, Prov_Reborrow{source = lent, derived = hold, span = span, passes_on = true, pending = true})
		}
	}
	if reborrows {
		prov_hold_until_join(graph, hold, held, span, join)
	}
}

// A `parallel` block's index, in the order the walk enters it.
@(private)
prov_window_bit :: proc(graph: ^Flow_Graph, scope: Symbol_Id) -> int {
	for existing, index in graph.parallel_scopes {
		if existing == scope {
			return index
		}
	}
	append(&graph.parallel_scopes, scope)
	return len(graph.parallel_scopes) - 1
}
