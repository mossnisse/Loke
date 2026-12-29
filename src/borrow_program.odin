// The whole program's provenance: the result summaries settled over a worklist of
// direct callers, each body's declared escape checked against its own, and then each
// body's diagnostics, one graph at a time on each thread. The solver itself is in `borrow.odin`.
package lokec

import "core:fmt"
import "core:mem"
import "core:slice"

// Built with `-define:LOKE_RECHECK_PROVENANCE=true`, the compiler also builds
// the diagnosing graph of each body whose summary solve reported for it, and
// stops where the two disagree (compiler-architecture.md "Disposable
// control-flow graphs"). It also builds the thread facts of the bodies left
// out of them (`recheck_thread_facts`).
LOKE_RECHECK_PROVENANCE :: #config(LOKE_RECHECK_PROVENANCE, false)

// A body whose checking failed is skipped, so provenance adds no noise to it.
Checked_Body :: struct {
	literal: ^Expr_Proc,
	clean:   bool,
	// The conditions of the `when` statements written in it.
	whens:   []Expr,
}

// What the solve of a body's last summary found to report, kept out of the
// compiler's list until every summary is settled.
@(private)
Body_Report :: struct {
	diagnostics: []Diagnostic,
	// Whether that solve stands for the body's diagnosing one.
	diagnosed:   bool,
	// What the body leaves in globals of others' storage, and what it reports of that
	// (`check_standing_borrows`).
	leaves:      []Standing_Borrow,
	// The globals it may find a mutable carrier through (`check_lent_twice`).
	globals:     []Symbol_Id,
	standing:    []Diagnostic,
}

// The whole program's provenance, after every body is checked. Summaries settle
// first, over a worklist of direct callers, then each body's diagnostics are
// reported: those its last summary solved for, or else those of a graph built
// for them. Each thread builds and releases one graph at a time.
// False when `analysis_poll` abandoned it, which leaves its summaries and
// diagnostics partial: only another check of the program can follow.
analyze_program_provenance :: proc(k: ^Checker) -> (finished: bool) {
	if !compute_global_writes(k) { return false }
	reports, settled := settle_result_summaries(k, diagnose = true)
	defer if !finished {
		for &report in reports { drop_body_report(k.c, &report) }
	}
	if !settled { return false }
	check_proc_contracts(k)
	if k.c.thread_summaries_wanted && !(compute_thread_summaries(k) && settle_window_summaries(k)) {
		return false
	}
	if !diagnose_bodies(k, reports) || !check_standing_borrows(k, reports) { return false }
	// Summaries are settled, so a body's declared escape is checked with it;
	// `report` sorts diagnostics by position.
	for body, index in k.c.checked_bodies {
		if body.clean {
			first := len(k.c.diagnostics)
			when LOKE_RECHECK_PROVENANCE {
				recheck_body_report(k, body.literal, reports[index])
			}
			restore_diagnostics(k.c, reports[index].diagnostics)
			restore_diagnostics(k.c, reports[index].standing)
			check_declared_escape(k, body.literal)
			note_instance_sites(k, body.literal, first)
		}
	}
	return true
}

// Fills in the report of each clean body its last summary did not solve for, and adds what
// a body reports where its parameters lead to one mutable carrier twice.
@(private = "file")
diagnose_bodies :: proc(k: ^Checker, reports: []Body_Report) -> (finished: bool) {
	reports := reports
	return run_body_pass(k, len(reports), &reports, proc(k: ^Checker, reports: ^[]Body_Report, index: int, results: mem.Allocator) {
		body := k.c.checked_bodies[index]
		if !body.clean {
			return
		}
		reported := len(k.c.diagnostics)
		if !reports[index].diagnosed {
			leaves, globals := analyze_provenance(k, body.literal, results)
			reports[index] = {diagnostics = take_diagnostics(k.c, reported, results), diagnosed = true, leaves = leaves, globals = globals}
		}
		check_lent_twice(k, body.literal, reports[index].globals, reports[index].diagnostics)
		if again := take_diagnostics(k.c, reported, context.temp_allocator); len(again) > 0 {
			reports[index].diagnostics = slice.concatenate([][]Diagnostic{reports[index].diagnostics, again}, results)
		}
	})
}

// Asked before each body by every pass that builds the whole program's graphs, so
// that a message waits for one body at most.
@(private)
analysis_abandoned :: proc(c: ^Compiler) -> bool {
	return c.analysis_poll != nil && c.analysis_poll(c.analysis_poll_data)
}

// The same for the check of the bodies, whose passes cannot stop part way: once it is
// true, what is left of them does nothing, and the program holds no result.
@(private)
check_abandoned :: proc(c: ^Compiler) -> bool {
	c.check_abandoned ||= analysis_abandoned(c)
	return c.check_abandoned
}

// Bodies are visited callees first, so that most read only settled summaries: a
// body that takes a whole program's state costs much of the analysis to visit once,
// and one visited early is visited again for each growth of what it calls.
// Recursion and calls through values still read a summary too soon, so a body is
// queued again, and revisited, only if one it read grew since its last visit
// (`clock` stamps `grew_at` and `visited_at`). A body's last visit therefore read
// every summary as settled as its diagnostics would, so it solves for them too, and
// its report is by its index in `checked_bodies`. A body whose diagnosing graph
// would be another (`Prov_State.summary_only`), or that read a summary still to be
// made (`made_at`), is left to `analyze_provenance` instead: a caller reads a
// summary that is there, even an empty one, otherwise than one that is not, and
// making an empty one is no growth to visit the caller again for.
@(private)
settle_result_summaries :: proc(k: ^Checker, diagnose: bool) -> (reports: []Body_Report, settled: bool) {
	c := k.c
	reports = make([]Body_Report, len(c.checked_bodies), context.temp_allocator)
	rounds := Summary_Rounds {
		reports    = reports if diagnose else nil,
		grew_at    = make([]int, len(c.symbols), context.temp_allocator),
		made_at    = make([]int, len(c.symbols), context.temp_allocator),
		visited_at = make([]int, len(c.symbols), context.temp_allocator),
		callers    = make(map[Symbol_Id][dynamic]int, context.temp_allocator),
		registered = make([]int, len(c.symbols), context.temp_allocator),
	}
	for index in c.effect_program.callees_first {
		if analysis_abandoned(c) { return reports, false }
		_ = visit_summary(k, &rounds, index)
	}
	// Bodies by their index in `checked_bodies`.
	queue := worklist_make(len(c.checked_bodies), context.temp_allocator)
	for index in c.effect_program.callees_first {
		if summary_is_stale(c, &rounds, rounds.grew_at, index) { worklist_wake(&queue, index) }
	}
	for index in worklist_pop(&queue) {
		if analysis_abandoned(c) { return reports, false }
		if summary_is_stale(c, &rounds, rounds.grew_at, index) && visit_summary(k, &rounds, index) {
			// Bound to a local first: iterating the map index directly miscompiles.
			affected := rounds.callers[c.checked_bodies[index].literal.symbol]
			worklist_wake_all(&queue, affected[:])
		}
	}
	for &report, index in reports {
		if report.diagnosed && summary_is_stale(c, &rounds, rounds.made_at, index) { drop_body_report(c, &report) }
	}
	return reports, true
}

// Where the visits of `settle_result_summaries` have come to.
@(private = "file")
Summary_Rounds :: struct {
	// Where each visit leaves what it found to report, nil for a caller that wants none.
	reports: []Body_Report,
	clock:   int,
	// `clock` as each body's summary last grew or was made, and at the body's last visit.
	grew_at, made_at, visited_at: []int,
	// The bodies that read each summary, by their index in `checked_bodies`, and how many
	// of each body's dependencies are in it: a resolved callback adds more on a later
	// round, appended after them.
	callers:    map[Symbol_Id][dynamic]int,
	registered: []int,
}

// Visits the body `index` of `checked_bodies`; returns whether its summary grew.
@(private = "file")
visit_summary :: proc(k: ^Checker, rounds: ^Summary_Rounds, index: int) -> (grew: bool) {
	c := k.c
	summarized :: proc(c: ^Compiler, body: Symbol_Id) -> bool {
		return body in c.result_summaries || body in c.written_summaries
	}
	literal := c.checked_bodies[index].literal
	body := literal.symbol
	rounds.visited_at[body] = rounds.clock
	had := summarized(c, body)
	grew = summarize_body(k, literal, &rounds.reports[index] if rounds.reports != nil else nil)
	made := !had && summarized(c, body)
	if grew || made { rounds.clock += 1 }
	if grew { rounds.grew_at[body] = rounds.clock }
	if made { rounds.made_at[body] = rounds.clock }
	dependencies := c.result_summary_dependencies[body]
	for callee in dependencies[rounds.registered[body]:] {
		if callee not_in rounds.callers {
			rounds.callers[callee] = make([dynamic]int, 0, 4, context.temp_allocator)
		}
		append(&rounds.callers[callee], index)
	}
	rounds.registered[body] = len(dependencies)
	return
}

// Whether a summary the body `index` read changed, by `changed_at`, since its last visit.
@(private = "file")
summary_is_stale :: proc(c: ^Compiler, rounds: ^Summary_Rounds, changed_at: []int, index: int) -> bool {
	body := c.checked_bodies[index].literal.symbol
	for callee in c.result_summary_dependencies[body] {
		if changed_at[callee] > rounds.visited_at[body] { return true }
	}
	return false
}

// `LOKE_RECHECK_PROVENANCE`: what `analyze_provenance` reports for the body is
// what `report` holds.
@(private = "file")
recheck_body_report :: proc(k: ^Checker, literal: ^Expr_Proc, report: Body_Report) {
	c := k.c
	first := len(c.diagnostics)
	_, globals := analyze_provenance(k, literal)
	check_lent_twice(k, literal, globals, slice.clone(c.diagnostics[first:], context.temp_allocator))
	again := c.diagnostics[first:]
	same := len(again) == len(report.diagnostics)
	for index := 0; same && index < len(again); index += 1 {
		same = diagnostic_order(again[index], report.diagnostics[index]) == .Equal &&
			slice.equal(again[index].notes[:], report.diagnostics[index].notes[:])
	}
	if !same {
		fmt.eprintfln("provenance recheck: `%s` differs", identifier_text(c, symbol_of(c, literal.symbol).name))
		for list, built in ([2][]Diagnostic{report.diagnostics, again}) {
			fmt.eprintfln("  from its %s:", built == 0 ? "last summary" : "diagnosing graph")
			for d in list {
				fmt.eprintfln("    %s %v %s (%d notes)", d.code, d.span, d.message, len(d.notes))
			}
		}
		panic("a body's summary solve and its diagnosing graph report differently")
	}
	truncate_diagnostics(c, first)
}

// `LOKE_RECHECK_PROVENANCE`: stops the compiler where a shortcut disagrees with
// what it stands for.
@(private)
recheck_panic :: proc(c: ^Compiler, symbol: Symbol_Id, what: string) -> ! {
	fmt.panicf("provenance recheck: `%s` %s", identifier_text(c, symbol_of(c, symbol).name), what)
}

@(private = "file")
drop_body_report :: proc(c: ^Compiler, report: ^Body_Report) {
	for list in ([2][]Diagnostic{report.diagnostics, report.standing}) {
		for &diagnostic in list { destroy_diagnostic(c, &diagnostic) }
	}
	report^ = {}
}

// `@(escape=none)` contradicted by the body's own result summary.
@(private = "file")
check_declared_escape :: proc(k: ^Checker, literal: ^Expr_Proc) {
	sym := symbol_of(k.c, literal.symbol)
	if sym == nil {
		return
	}
	summary, found := k.c.result_summaries[literal.symbol]
	if !found {
		return
	}
	for id, index in sym.param_symbols {
		bound := symbol_of(k.c, id)
		// design.md "Variadic parameters": a pack, and a `..^T` pack's values, are
		// temporaries of the call, so the result may hold only what they hold.
		if lending, packs := param_symbol_pack_lending(k.c, bound); packs && result_borrows_lent(summary.dependencies, index, lending) {
			lends, _, borrowed := pack_lent_phrases(lending)
			errorf(
				k.c, bound.span, "L0644",
				"`%s` %s, but the result of `%s` may borrow %s",
				identifier_text(k.c, bound.name), lends, identifier_text(k.c, sym.name), borrowed,
			)
			add_precision_notes(k.c, bound.span, summary.precision)
			continue
		}
		if bound == nil || bound.escape != .None {
			continue
		}
		if result_uses_param(summary^, index) {
			errorf(
				k.c,
				bound.span,
				"L0644",
				"`%s` is written `@(escape=none)`, but the result of `%s` may borrow it",
				identifier_text(k.c, bound.name),
				identifier_text(k.c, sym.name),
			)
			add_precision_notes(k.c, bound.span, summary.precision)
		}
	}
}

// One round of one body's result equations; returns whether its summary grew.
// With a `report`, the round also solves for the body's diagnostics and leaves
// there what it found, in place of an earlier round's, unless the body's
// diagnosing graph would be another (`Prov_State.summary_only`).
@(private)
summarize_body :: proc(k: ^Checker, literal: ^Expr_Proc, report: ^Body_Report = nil) -> bool {
	sym := symbol_of(k.c, literal.symbol)
	if sym == nil {
		return false
	}
	writes := proc_may_write_owners(k.c, sym)
	// An atomic or a lock is written through a read-only carrier.
	stores_borrows := writes
	for id in sym.param_symbols {
		param := symbol_of(k.c, id)
		stores_borrows ||= param != nil && (prov_type_is_written_through(k.c, param.type) ||
			param.mode == .Value && value_lends_synchronized(k.c, param.type))
	}
	returns := sym.result != INVALID_TYPE
	if !returns && !stores_borrows {
		return false
	}
	defer free_all(k.c.analysis_allocator)
	reported := len(k.c.diagnostics)
	graph := build_flow_graph(k, literal, .Prov_Summary)
	if graph == nil {
		return false
	}
	changed := writes && collect_written_regions(k.c, graph, literal.symbol, sym)
	record_summary_dependencies(k.c, literal.symbol, graph.summary_callees[:])
	// What a body stores in caller storage needs solving only when it borrows
	// a global at all, or may store what an argument held.
	leaves_borrows := stores_borrows && graph_borrows_globals(graph)
	moves_carriers := stores_borrows && graph_may_move_carriers(graph)
	summary: ^Result_Provenance
	if returns {
		found: bool
		if summary, found = k.c.result_summaries[literal.symbol]; !found {
			summary = new(Result_Provenance, k.c.semantic_allocator)
			summary^ = new_result_provenance(k.c, len(sym.param_symbols), sym.result, k.c.semantic_allocator)
			k.c.result_summaries[literal.symbol] = summary
		}
	}
	summarizes := returns || leaves_borrows || moves_carriers || graph_leaves_regions(graph)
	diagnoses := report != nil && !graph.summary_only
	state := Prov_Solve{graph = graph, k = k}
	if (summarizes || diagnoses) && prepare_state(&state) {
		solve_reaching(&state)
		if summarizes {
			changed = collect_body_summaries(&state, literal.symbol, summary, leaves_borrows, moves_carriers) || changed
		}
		if diagnoses {
			report_solved(&state)
		}
	}
	if diagnoses {
		drop_body_report(k.c, report)
		report^ = {
			diagnostics = take_diagnostics(k.c, reported, context.temp_allocator), diagnosed = true,
			leaves = clone_standing_borrows(graph.standing_left[:], context.temp_allocator),
			globals = lending_globals(graph, context.temp_allocator),
		}
	}
	return changed
}

// One concrete body's root and region diagnostics.
analyze_provenance :: proc(k: ^Checker, literal: ^Expr_Proc, results := context.temp_allocator) -> (leaves: []Standing_Borrow, globals: []Symbol_Id) {
	defer free_all(k.c.analysis_allocator)
	graph := build_flow_graph(k, literal, .Prov_Diagnose)
	if graph == nil {
		return nil, nil
	}
	solve_provenance(k, graph)
	return clone_standing_borrows(graph.standing_left[:], results), lending_globals(graph, results)
}

// An error in a generic instance's body, or about its declared escape, names the
// call that selected it, as the checker's do, which run before this pass: the
// body may be a library's, and the call the caller's.
@(private = "file")
note_instance_sites :: proc(k: ^Checker, literal: ^Expr_Proc, first: int) {
	note_instance(k, k.c.procedure_instances[literal.symbol], first)
}
