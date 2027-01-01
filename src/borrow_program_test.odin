package lokec

import "core:fmt"
import "core:strings"
import "core:testing"

// Checks `source` and runs the whole program's provenance; answers how many
// provenance graphs that built.
@(private = "file")
provenance_builds :: proc(t: ^testing.T, p: ^Checked, source: string, loc := #caller_location) -> int {
	check_source(p, source)
	if !testing.expect(t, p.c.error_count == 0, "checking failed", loc = loc) {
		report(&p.c)
		return 0
	}
	k := Checker{c = &p.c}
	analyze_program_provenance(&k)
	return p.c.provenance_stats.body_builds
}

// A hundred breaks meet after one loop. Solved in the order they were woken, the block
// they meet in was visited, and joined all of them, once for each.
@(test)
paths_that_meet_are_joined_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	b := strings.builder_make()
	strings.write_string(&b, "package main;\nrun :: proc(at: int) -> int {\n\ttotal := 0;\n\tfor (true) {\n")
	for index in 0 ..< 100 {
		fmt.sbprintfln(&b, "\t\ts%d := [dynamic]int{{}}; if (at == %d) {{ break; }} total += s%d[:].len();", index, index, index)
	}
	strings.write_string(&b, "\t}\n\treturn total;\n}\nmain :: proc() {}\n")
	p: Checked
	defer destroy_checked(&p)
	provenance_builds(t, &p, strings.to_string(b))
	stats := p.c.provenance_stats
	testing.expect_value(t, len(p.c.diagnostics), 0)
	testing.expectf(
		t, stats.solved_blocks > 200 && stats.block_joins <= 4 * stats.solved_blocks,
		"%d blocks took %d joins", stats.solved_blocks, stats.block_joins,
	)
}

// A compiler that rechecks builds the bodies these tests count once more.
@(private = "file")
expect_builds :: proc(t: ^testing.T, builds, expected: int, loc := #caller_location) {
	when !LOKE_RECHECK_PROVENANCE {
		testing.expect_value(t, builds, expected, loc = loc)
	}
}

// A body with a summary is built for its write effects and for its summary,
// whose solve reports its diagnostics too, once. One with no summary is built
// for its effects and for its diagnostics.
@(test)
a_summary_solve_reports_the_bodys_diagnostics :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	p: Checked
	defer destroy_checked(&p)
	builds := provenance_builds(t, &p, `package main;
escape :: proc() -> inout int {
    local := [4]int{1, 2, 3, 4};
    return inout local[0];
}
main :: proc() {
    escape() = 1;
}
`)
	expect_builds(t, builds, 4)
	if testing.expect_value(t, len(p.c.diagnostics), 1) {
		testing.expect_value(t, p.c.diagnostics[0].code, "L0526")
	}
	testing.expect_value(t, p.c.error_count, 1)
}

// A body that read a summary still to be made, as a recursion's first does, is built
// again for its diagnostics, which read the summary that is there by then.
@(test)
a_summary_read_before_it_was_made_is_not_diagnosed_from :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	p: Checked
	defer destroy_checked(&p)
	builds := provenance_builds(t, &p, `package main;
caller :: proc(values: []int) -> []int { return callee(values); }
callee :: proc(values: []int) -> []int { if (values.len() > 3) { _ = caller(values); } empty: []int = {}; return empty; }
`)
	expect_builds(t, builds, 5)
	testing.expect_value(t, len(p.c.diagnostics), 0)
}

// Summaries settle callees first, whatever order the bodies are declared in, so a
// chain of callers is built once each for its effects and for its summary.
@(test)
callers_are_summarized_after_what_they_call :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	OUTER :: "outer :: proc(values: []int) -> []int { return middle(values); }\n"
	MIDDLE :: "middle :: proc(values: []int) -> []int { return inner(values); }\n"
	INNER :: "inner :: proc(values: []int) -> []int { return values; }\n"
	for source in ([2]string{"package main;\n" + OUTER + MIDDLE + INNER, "package main;\n" + INNER + MIDDLE + OUTER}) {
		p: Checked
		builds := provenance_builds(t, &p, source)
		expect_builds(t, builds, 6)
		testing.expect_value(t, len(p.c.diagnostics), 0)
		destroy_checked(&p)
	}
}

// A recursion is settled before what calls into it, which is built once for its summary,
// though `odd`'s grows when `even`, visited after it, has one.
@(test)
a_recursion_is_settled_before_its_callers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	p: Checked
	defer destroy_checked(&p)
	builds := provenance_builds(t, &p, `package main;
even :: proc(values: []int, at: int) -> []int { if (at == 0) { return values; } return odd(values, at - 1); }
odd :: proc(values: []int, at: int) -> []int { return even(values, at - 1); }
outer :: proc(values: []int) -> []int { return odd(values, 3); }
`)
	expect_builds(t, builds, 8)
	testing.expect_value(t, len(p.c.diagnostics), 0)
}

// A summary leaves a callback the body received to its callers, and a
// diagnosing graph does not, so such a body is built for each.
@(test)
a_body_that_receives_a_callback_is_diagnosed_apart :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	p: Checked
	defer destroy_checked(&p)
	builds := provenance_builds(t, &p, `package main;
apply :: proc(values: []int, pick: proc(values: []int) -> []int) -> []int { return pick(values); }
`)
	expect_builds(t, builds, 3)
	testing.expect_value(t, len(p.c.diagnostics), 0)
}

// A thread summary costs a graph, so one is settled only for a body some check
// reads it of: what a body with a `parallel` block calls, what a task runs,
// what those call, and a body naming a global it could lend. A body none of
// them reaches is left out, and its summary stays empty: an unused wrapper
// does not take in a selected procedure of its callback's type.
@(test)
thread_summaries_settle_only_the_bodies_a_check_reads :: proc(t: ^testing.T) {
	root := session_fixture(t, "thread-summary-bodies")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "main.loke"}, context.temp_allocator)
	if !write_session_source(t, path, `package main;
import "core:thread";
tf_total: int;
tf_worker :: proc(n: int) -> int { return tf_helper(n); }
tf_helper :: proc(n: int) -> int { return n + 1; }
tf_beside :: proc() -> int { return 2; }
tf_lender :: proc() -> ^int { return &tf_total; }
tf_apart :: proc(n: int) -> int { return n * 2; }
tf_outside :: proc() -> int { return tf_apart(1); }
tf_cells: []int;
tf_reader :: proc() -> int { return tf_cells[0]; }
tf_run :: proc(action: proc() -> int) -> int { return action(); }
tf_unused :: proc(action: proc() -> int) -> int { return action(); }
main :: proc() {
    a: int;
    parallel {
        spawn a = tf_worker(1);
        _ = tf_beside();
        _ = tf_run(tf_reader);
    }
    _ = a + thread.processor_count();
}
`) { return }
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	if !testing.expect(t, check_session(&s, path, false), "checking failed") {
		report(&s.compiler)
		return
	}
	c := &s.compiler
	named :: proc(c: ^Compiler, name: string) -> Symbol_Id {
		for sym, index in c.symbols {
			if sym != nil && identifier_text(c, sym.name) == name { return Symbol_Id(index) }
		}
		return INVALID_SYMBOL
	}
	program := &c.effect_program
	Case :: struct { name: string, settled: bool }
	cases := []Case{{"tf_worker", true}, {"tf_helper", true}, {"tf_beside", true}, {"tf_lender", true}, {"tf_apart", false}, {"tf_outside", false}, {"tf_run", true}, {"tf_unused", false}}
	for entry in cases {
		index, found := program.index_of[named(c, entry.name)]
		if testing.expectf(t, found, "`%s` has no body", entry.name) {
			testing.expectf(t, program.thread_bodies[index] == entry.settled, "`%s`: settled is %v", entry.name, !entry.settled)
		}
	}
	reach_of :: proc(c: ^Compiler, body: Symbol_Id) -> int {
		return len(c.effect_program.whole[c.effect_program.index_of[body]].reach)
	}
	testing.expect_value(t, reach_of(c, named(c, "tf_run")), 1)
	testing.expect_value(t, reach_of(c, named(c, "tf_unused")), 0)
	_, lent := c.lent_globals[named(c, "tf_total")]
	testing.expect(t, lent, "`tf_total` is not recorded as lent")
}
