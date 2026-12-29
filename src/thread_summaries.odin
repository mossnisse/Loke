// Reach and allocator-use summaries, settled over the calls the write effects
// resolved, for a `parallel` block's window (design.md "Globals while tasks run").
package lokec

import "core:mem"
import "core:slice"

// compiler-architecture.md "Ownership, lifecycle, and provenance": where one
// part of a summary comes from. `via` is INVALID_SYMBOL for the body's own
// access at `span`; otherwise `span` is the call, hook run, or drop that
// reaches `via`, whose own summary says where it got it, so a diagnostic can
// follow the chain. `precision` is the provenance merge that may have widened
// the access.
Effect_Source :: struct {
	via:       Symbol_Id,
	span:      Span,
	precision: Precision_Loss,
}

// A global whose stored carriers a body may dereference, index, slice, call,
// or dispatch through, read or written: the reach effect. Handing such a
// carrier to a call, returning it, or storing it counts too, since what
// receives it may reach through it.
Global_Effect :: struct {
	global: Symbol_Id,
	source: Effect_Source,
}

// Reach effects in the order found, one per global, with where each is: a body
// near `main` may reach most of a program's globals.
Effect_List :: struct {
	list: [dynamic]Global_Effect,
	at:   map[Symbol_Id]int,
}

effect_list_make :: proc(allocator: mem.Allocator) -> Effect_List {
	return {make([dynamic]Global_Effect, allocator), make(map[Symbol_Id]int, allocator)}
}

// A `thread_local` owner every thread drops when it exits, and one of its hooks,
// with what that does: the hook's settled summary, so `reach` names where the hook
// reaches each global and how precisely. Every task carries all of them, in its
// reservation as well (design.md "Globals while tasks run"). The owner's own
// release is in the default provider's region, which nothing reserves.
Thread_Exit_Drop :: struct {
	variable: Symbol_Id,
	hook:     Symbol_Id,
	writes:   []Symbol_Id,
	reads:    []Symbol_Id,
	reach:    []Global_Effect,
	use:      Region_Set,
}

// A global a body lends (`note_lent_global`), and the first place that does.
@(private = "file")
Lent_Global :: struct {
	global: Symbol_Id,
	span:   Span,
}

// What a body, or its own part, reaches, and the regions it uses.
@(private = "file")
Thread_Effects :: struct {
	reach: Effect_List,
	use:   Region_Set,
}

// One body's thread facts: its own part, apart from the callbacks it calls,
// then all of it; per called parameter, the regions of what it passes there;
// what each of its calls takes in; and the globals it lends.
@(private = "file")
Thread_Body :: struct {
	own, whole: Thread_Effects,
	regions:    []Region_Set,
	calls:      []Effect_Call,
	parts:      [][]Call_Part,
	lends:      [dynamic]Lent_Global,
}

// design.md "Shared ownership": the runtime's handle operations reach their
// one control block through a raw pointer, so its allocator, and every handle
// they rebuild from it, has an unknown region, though the block is the
// handle's region (`prov_call_region`). In those bodies an unknown region is
// the receiver's: the body's own use of one, and an argument of one it passes.
// What a callee uses on its own, such as a payload's drop hook, is its own
// (design.md "Allocators and tasks").
@(private = "file")
runtime_handle_operation :: proc(c: ^Compiler, symbol: Symbol_Id) -> bool {
	sym := symbol_of(c, symbol)
	shared := symbol_of(c, c.shared_symbol)
	return sym != nil && shared != nil && sym.pkg == shared.pkg && sym.has_receiver &&
	       type_is_shared_handle(c, sym.owner_type)
}

@(private = "file")
unknown_as_receiver :: proc(set: ^Region_Set) {
	if set.unknown {
		set.unknown = false
		region_add_param(set, 0)
	}
}

// The graph of each clean body a check reads these summaries of
// (`Effect_Program.thread_bodies`) is built once more, with the result
// summaries settled, recording its own reach and allocator use and its calls;
// then both settle over the calls as the write effects do, each callback taken
// from where its caller passes it and given the regions its callee passes it.
// False when `analysis_poll` abandoned it.
compute_thread_summaries :: proc(k: ^Checker) -> bool {
	c := k.c
	program := &c.effect_program
	c.lent_globals = make(map[Symbol_Id]Span, c.semantic_allocator)
	facts := collect_thread_facts(k, program.thread_bodies) or_return
	settle_thread_facts(c, facts, program.thread_bodies)
	when LOKE_RECHECK_PROVENANCE {
		recheck_thread_facts(k, facts)
	}
	for body, index in facts {
		if !program.thread_bodies[index] {
			continue
		}
		whole, own := &program.whole[index], &program.own[index]
		whole.reach = slice.clone(body.whole.reach.list[:], c.semantic_allocator)
		whole.use = body.whole.use
		own.reach, own.use = whole.reach, whole.use
		if summary := c.callback_summaries[program.bodies[index].symbol]; summary != nil {
			own.reach = slice.clone(body.own.reach.list[:], c.semantic_allocator)
			own.use = body.own.use
			summary.regions = clone_regions(body.regions, c.semantic_allocator)
		}
	}
	collect_thread_exit_drops(c)
	return true
}

// `LOKE_RECHECK_PROVENANCE`: the summaries of the bodies chosen are those they
// have when every body is built, and no global is lent only by a body left
// out. Which statement lends one may differ, as the first found is kept.
@(private = "file")
recheck_thread_facts :: proc(k: ^Checker, chosen: []Thread_Body) {
	c := k.c
	lent := c.lent_globals
	c.lent_globals = make(map[Symbol_Id]Span, context.temp_allocator)
	every, finished := collect_thread_facts(k, nil)
	if !finished {
		c.lent_globals = lent
		return
	}
	settle_thread_facts(c, every, nil)
	same :: proc(a, b: Thread_Effects) -> bool {
		return slice.equal(a.reach.list[:], b.reach.list[:]) && a.use == b.use
	}
	for body, index in chosen {
		if !c.effect_program.thread_bodies[index] {
			continue
		}
		all := every[index]
		if !same(body.own, all.own) || !same(body.whole, all.whole) || !slice.equal(body.regions, all.regions) {
			recheck_panic(c, c.effect_program.bodies[index].symbol, "has other thread summaries when every body is built")
		}
	}
	for global in c.lent_globals {
		if global not_in lent {
			recheck_panic(c, global, "is lent only by a body whose thread summaries were left out")
		}
	}
	c.lent_globals = lent
}

// `wanted` says which bodies to build, every one when nil.
@(private = "file")
collect_thread_facts :: proc(k: ^Checker, wanted: []bool) -> (facts: []Thread_Body, ok: bool) {
	c := k.c
	program := &c.effect_program
	facts = make([]Thread_Body, len(program.bodies), context.temp_allocator)
	for &body in facts {
		body.own.reach = effect_list_make(context.temp_allocator)
		body.whole.reach = effect_list_make(context.temp_allocator)
	}
	c.thread_facts_pending = true
	defer c.thread_facts_pending = false
	Pass :: struct {
		facts:  []Thread_Body,
		wanted: []bool,
	}
	pass := Pass{facts, wanted}
	ok = run_body_pass(k, len(c.checked_bodies), &pass, proc(k: ^Checker, pass: ^Pass, position: int, results: mem.Allocator) {
		body := k.c.checked_bodies[position]
		index, found := k.c.effect_program.index_of[body.literal.symbol]
		if body.clean && found && (pass.wanted == nil || pass.wanted[index]) {
			collect_body_facts(k, body.literal, &pass.facts[index], results)
		}
	})
	if !ok {
		return nil, false
	}
	for body in c.checked_bodies {
		if index, found := program.index_of[body.literal.symbol]; found {
			for lent in facts[index].lends {
				if lent.global not_in c.lent_globals {
					c.lent_globals[lent.global] = lent.span
				}
			}
		}
	}
	for member, position in program.supplied {
		index := len(program.bodies) - len(program.supplied) + position
		if wanted != nil && !wanted[index] {
			continue
		}
		body := &facts[index]
		body.own.use, body.calls = member.use, member.calls
		body.parts = make([][]Call_Part, len(member.calls), context.temp_allocator)
		for call, at in member.calls {
			body.parts[at] = call_parts(c, program.bodies[index].symbol, call, open = false)
		}
	}
	return facts, true
}

// One body's own facts, in `allocator`.
@(private = "file")
collect_body_facts :: proc(k: ^Checker, literal: ^Expr_Proc, body: ^Thread_Body, allocator: mem.Allocator) {
	c := k.c
	defer free_all(c.analysis_allocator)
	graph := build_flow_graph(k, literal, .Prov_Summary)
	handle := runtime_handle_operation(c, literal.symbol)
	body.own.use = graph.allocator_use
	if handle {
		unknown_as_receiver(&body.own.use)
	}
	body.calls = make([]Effect_Call, len(graph.effect_calls), allocator)
	body.parts = make([][]Call_Part, len(graph.effect_calls), allocator)
	for call, position in graph.effect_calls {
		kept := call
		kept.args = nil
		kept.regions = clone_regions(call.regions, allocator)
		if handle {
			handle_call_regions(c, &kept, allocator)
		}
		body.calls[position] = kept
		body.parts[position] = slice.clone(call_parts(c, literal.symbol, kept, open = false), allocator)
	}
	// Solved last: the solve's storage is the graph's.
	body.lends = make([dynamic]Lent_Global, allocator)
	body_global_reach(k, graph, body)
}

// design.md "Globals while tasks run": the globals whose
// stored carriers the body itself reaches, from each `Reach` event and from
// what it returns or stores where another body may reach through it. A
// global's stored carrier is a loan of its existing content, a loan of the
// global's own storage when that holds carriers, or the global's own slot,
// which another call may have refilled. A `@(synchronized)` variable's package
// vouches for every access through it.
body_global_reach :: proc(k: ^Checker, graph: ^Flow_Graph, body: ^Thread_Body) {
	state := Prov_Solve{graph = graph, k = k}
	if !prepare_state(&state) {
		return
	}
	solve_reaching(&state)
	for block in graph.blocks {
		if !solve_enter_block(&state, block) {
			continue
		}
		for event in block.prov {
			#partial switch event.kind {
			case .Reach, .Escape, .Retain, .Publish:
				for slot in event.sources {
					note_reached_globals(&state, slot, event.span, &body.own.reach, event.kind == .Reach ? nil : &body.lends)
				}
			}
			run_prov_event(&state, event)
		}
	}
}

// design.md "Globals while tasks run": a borrow of a global's own storage that
// is returned, retained, or stored through a carrier outlasts the statement
// taking it, and no loan in another body names it from then on. A task may find
// it where it was left and read the global without naming it, so the read
// effect does not vouch for such a global. A borrow that stays in its body is
// a loan there, which a spawn holds until the join when the task is given it.
@(private = "file")
note_lent_global :: proc(c: ^Compiler, lends: ^[dynamic]Lent_Global, global: Symbol_Id, span: Span) {
	for lent in lends {
		if lent.global == global { return }
	}
	if global_is_lendable(c, global) {
		append(lends, Lent_Global{global, span})
	}
}

// A file-scope or `static` variable, whose package does not vouch for every
// access to it.
@(private)
global_is_lendable :: proc(c: ^Compiler, global: Symbol_Id) -> bool {
	sym := symbol_of(c, global)
	return sym != nil && sym.kind == .Var && symbol_outlives_bodies(sym) && !sym.synchronized
}

// What `slot` reaches, into `out`; with `lends`, where the borrows it carries
// leave the statement, also each global whose own storage they borrow
// (`note_lent_global`).
@(private)
note_reached_globals :: proc(state: ^Prov_Solve, slot: int, span: Span, out: ^Effect_List, lends: ^[dynamic]Lent_Global = nil) {
	graph := state.graph
	c := state.k.c
	source := Effect_Source{span = span, precision = state.precision.now[slot]}
	add_reached_global(c, out, graph.prov_slots[slot].symbol, source)
	row := reach_row(state, slot)
	bits := set_bits(row, state.loans)
	for index in next_set_bit(&bits) {
		root := graph.roots[int(graph.loans[index].root)]
		if root.origin != INVALID_SYMBOL {
			add_reached_global(c, out, root.origin, source)
		} else if root.kind == .Static || root.kind == .Thread_Local {
			add_reached_global(c, out, root.symbol, source)
		}
		if lends != nil && root.kind == .Static {
			note_lent_global(c, lends, root.symbol, span)
		}
	}
}

@(private = "file")
add_reached_global :: proc(c: ^Compiler, out: ^Effect_List, global: Symbol_Id, source: Effect_Source) {
	sym := symbol_of(c, global)
	if sym == nil || sym.kind != .Var || !symbol_outlives_bodies(sym) || sym.synchronized ||
	   !type_carries_borrow(c, sym.type).any {
		return
	}
	add_global_effect(out, global, source)
}

// A call in a runtime handle operation: where no argument can carry a region,
// which reads as unknown, what the callee reaches through one is in the block.
@(private = "file")
handle_call_regions :: proc(c: ^Compiler, call: ^Effect_Call, allocator: mem.Allocator) {
	if call.regions == nil {
		count := 1
		if callee := symbol_of(c, call.callee); callee != nil {
			count = max(len(callee.param_symbols), 1)
		}
		call.regions = make([]Region_Set, count, allocator)
		for &set in call.regions {
			set = Region_Set{unknown = true}
		}
	}
	for &set in call.regions {
		unknown_as_receiver(&set)
	}
}

// `built` says which bodies have facts and settle, every one when nil: a body
// with facts reads only those of bodies that have them (`thread_fact_bodies`).
@(private = "file")
settle_thread_facts :: proc(c: ^Compiler, facts: []Thread_Body, built: []bool) {
	program := &c.effect_program
	parts := make([][]Call_Part, len(facts), context.temp_allocator)
	for &body, index in facts {
		if built != nil && !built[index] {
			continue
		}
		list := make([dynamic]Call_Part, 0, len(body.calls), context.temp_allocator)
		for each in body.parts {
			append(&list, ..each)
		}
		if built != nil {
			for part in list {
				assert(built[part.body] && (part.via < 0 || built[part.via]), "a thread summary settles over a body left out")
			}
			for call in body.calls {
				target, found := program.index_of[call.callee]
				assert(!found || built[target], "a thread summary settles over a callee left out")
			}
		}
		parts[index] = list[:]
		if summary := c.callback_summaries[program.bodies[index].symbol]; summary != nil {
			body.regions = make([]Region_Set, len(summary.called), context.temp_allocator)
		}
	}
	settle := part_fixpoint_make(c, parts, built)
	for index in worklist_pop(&settle.queue) {
		body := &facts[index]
		grew := false
		for call, position in body.calls {
			for part in body.parts[position] {
				reached := &facts[part.body].whole if part.whole else &facts[part.body].own
				grew |= join_reach_via(&body.own.reach, reached.reach, program.bodies[part.body].symbol, call.span)
				use: Region_Set
				if part.callback >= 0 {
					use = callback_allocator_use(reached.use, facts[part.via].regions[part.callback], call.regions)
				} else {
					use = substituted_region(reached.use, call.regions, direct = !part.whole)
				}
				grew |= merge_allocator_use(&body.own.use, use)
			}
			grew |= note_callback_regions(c, facts, index, call)
		}
		for reached in body.own.reach.list {
			grew |= add_global_effect(&body.whole.reach, reached.global, reached.source)
		}
		grew |= merge_allocator_use(&body.whole.use, body.own.use)
		summary := c.callback_summaries[program.bodies[index].symbol]
		for part in settle.closing[index] {
			reached := &facts[part.body].whole
			grew |= join_reach_via(&body.whole.reach, reached.reach, program.bodies[part.body].symbol, summary.called[part.callback].span)
			given := []Region_Set{body.regions[part.callback]}
			grew |= merge_allocator_use(&body.whole.use, substituted_region(reached.use, given, direct = false))
		}
		if grew {
			part_fixpoint_grew(&settle, index)
		}
	}
}

// Adds what `from`, the reach of the body `via`, reaches to that of a body that runs it at
// `span`; returns whether that grew.
@(private = "file")
join_reach_via :: proc(into: ^Effect_List, from: Effect_List, via: Symbol_Id, span: Span) -> bool {
	grew := false
	for reached in from.list {
		grew |= add_global_effect(into, reached.global, {via, span, reached.source.precision})
	}
	return grew
}

// What one call passes the callbacks the body received: a call through one
// gives it every argument's region, and a direct call passing one on gives
// it what the callee gives it there.
@(private = "file")
note_callback_regions :: proc(c: ^Compiler, facts: []Thread_Body, index: int, call: Effect_Call) -> bool {
	program := &c.effect_program
	body := &facts[index]
	summary := c.callback_summaries[program.bodies[index].symbol]
	if summary == nil {
		return false
	}
	grew := false
	args, values, followed := call_values(c, program.bodies[index].symbol, call)
	if target, found := program.index_of[call.callee]; found {
		passed := c.callback_summaries[call.callee]
		if passed == nil {
			return false
		}
		for callback, position in passed.called {
			for arg in args {
				own := called_position(summary, arg.parameter)
				if arg.binding != callback.parameter || arg.kind != .Parameter || own < 0 {
					continue
				}
				grew |= region_merge(&body.regions[own], substituted_region(facts[target].regions[position], call.regions))
			}
		}
	} else if followed {
		for value in values {
			own := called_position(summary, value.parameter) if value.kind == .Parameter else -1
			if own < 0 {
				continue
			}
			if call.regions == nil {
				grew |= region_merge(&body.regions[own], Region_Set{unknown = true})
			}
			for set in call.regions {
				grew |= region_merge(&body.regions[own], set)
			}
		}
	}
	return grew
}

@(private = "file")
called_position :: proc(summary: ^Callback_Summary, parameter: int) -> int {
	for called, position in summary.called {
		if called.parameter == parameter {
			return position
		}
	}
	return -1
}

// design.md "Owners and `drop`": a thread's exit drops each `thread_local` owner,
// as a task's completion does under thread-per-spawn. What each hook does comes
// from the settled summaries; its parameter is the owner, in the default provider's
// region, since `via` is forbidden on such storage.
@(private = "file")
collect_thread_exit_drops :: proc(c: ^Compiler) {
	drops := make([dynamic]Thread_Exit_Drop, 0, 4, c.semantic_allocator)
	owner := []Region_Set{{default = true}}
	for exit in c.effect_program.exit_hooks {
		summary := thread_body_summary(c, exit.hook)
		append(&drops, Thread_Exit_Drop {
			variable = exit.variable,
			hook     = exit.hook,
			writes   = summary.writes,
			reads    = summary.reads,
			reach    = summary.reach,
			use      = substituted_region(summary.use, owner),
		})
	}
	c.thread_exit_drops = drops[:]
}

// Each `thread_local` owner the build emits with each drop hook its thread's exit
// runs. design.md "Test procedures": a test's own are checked in every build and
// dropped only where the test is built, as the emitter leaves them out.
@(private)
thread_exit_hooks :: proc(c: ^Compiler) -> []Thread_Exit_Hook {
	out := make([dynamic]Thread_Exit_Hook, c.semantic_allocator)
	for sym, index in c.symbols {
		if sym == nil || sym.kind != .Var || sym.duration != .Thread_Local {
			continue
		}
		hooks := type_drop_hooks(c, sym.type)
		if len(hooks) == 0 || omitted_with_test(c, Symbol_Id(index)) {
			continue
		}
		for hook in hooks {
			append(&out, Thread_Exit_Hook{Symbol_Id(index), hook})
		}
	}
	return out[:]
}

@(private)
Thread_Exit_Hook :: struct {
	variable: Symbol_Id,
	hook:     Symbol_Id,
}

@(private)
add_global_effect :: proc(effects: ^Effect_List, global: Symbol_Id, source: Effect_Source) -> bool {
	if at, found := effects.at[global]; found {
		return merge_effect_source(&effects.list[at].source, source)
	}
	effects.at[global] = len(effects.list)
	append(&effects.list, Global_Effect{global = global, source = source})
	return true
}

// One effect reached by two routes is reported from an exact one where either
// is, since then it certainly happens, and otherwise names both routes'
// precision limits, so whether it "reaches" or "may reach" does not depend on
// which came first. The route the notes follow (`via`, `span`) is still the
// first met of the kind kept.
@(private = "file")
merge_effect_source :: proc(into: ^Effect_Source, from: Effect_Source) -> bool {
	if into.precision == {} {
		return false
	}
	if from.precision == {} {
		into^ = from
		return true
	}
	return merge_precision(&into.precision, from.precision)
}
