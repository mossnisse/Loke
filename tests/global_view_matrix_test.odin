package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// design.md "Borrows between globals": one procedure leaves a view of what a global owns in
// another global, one releases that storage, and one reads the view, each written in place or
// by a call. Every combination is refused where the read comes last, and accepted where the
// view is read before, taken again, or only written past.

@(private = "file")
Named_Text :: struct {
	name, text: string,
}

// A global that owns an array of `int`.
@(private = "file")
OWNERS :: []Named_Text{
	{"array", "nums"},
	{"field", "world.cells"},
	{"nested", "levels[0].cells"},
}

// A place in a global that holds a view of one.
@(private = "file")
HOLDERS :: []Named_Text{
	{"slice", "view"},
	{"field", "shown.rows"},
	{"beside", "world.rows"},
	{"element", "views[1]"},
	{"thread_local", "own_view"},
}

@(private = "file")
SETS :: []Named_Text{
	{"in_place", "HOLDER = OWNER[:];"},
	{"by_call", "set_PAIR();"},
	{"by_argument", "lend_OWNED(&mut HOLDER);"},
	{"from_another", "set_other_OWNED(); HOLDER = other;"},
}

@(private = "file")
RELEASES :: []Named_Text{
	{"in_place", "OWNER.clear();"},
	{"assigned", "OWNER = {};"},
	{"by_call", "wipe_OWNED();"},
	{"deeper", "wipe_deeper_OWNED();"},
	{"by_argument", "wipe_inout(inout OWNER);"},
	{"by_value", "f: proc() = wipe_OWNED; f();"},
	{"by_callback", "run(wipe_OWNED);"},
	{"by_literal", "run(proc() { OWNER.append(1); });"},
	{"by_slot", "wipe_slot((dyn Wiped)(&Wipe_OWNED{}));"},
	{"by_drop", "{ dropped := Wipe_OWNED{}; }"},
	{"by_generic", "wipe_generic(Wipe_OWNED{});"},
	{"some_path", "if (c) { wipe_OWNED(); }"},
}

@(private = "file")
USES :: []Named_Text{
	{"in_place", "_ = HOLDER[0];"},
	{"copied", "copy := HOLDER; _ = copy[0];"},
	{"by_call", "_ = first_PAIR();"},
	{"returned", "_ = get_PAIR()[0];"},
	{"passed", "_ = first_of(HOLDER);"},
	{"by_callback", "run(use_PAIR);"},
	{"looped", "for (i := 0; i < 2; i += 1) { use_PAIR(); }"},
}

// What lies between setting the view and reading it where the read is legal.
@(private = "file")
HARMLESS :: []Named_Text{
	{"element", "OWNER[0] = 1;"},
	{"by_call", "poke_OWNED();"},
	{"by_callback", "run(poke_OWNED);"},
	{"traversed", "foreach (&mut n in OWNER) { n += 1; }"},
	{"read", "_ = OWNER.len();"},
	{"another", "spare.clear();"},
	{"taken_again", "wipe_OWNED(); set_PAIR();"},
	{"emptied", "wipe_OWNED(); HOLDER = {}; set_PAIR();"},
	{"returned_early", "if (c) { wipe_OWNED(); return; }"},
}

@(private = "file")
PRELUDE :: `package main;
Items :: [dynamic]int;
Level :: struct { cells: Items }
World :: struct { cells: Items, rows: []int }
Shown :: struct { rows: []int, count: int }
nums: Items = {};
spare: Items = {};
levels: [dynamic]Level = {};
world: World = {};
view: []int = {};
other: []int = {};
shown: Shown = {};
views: [3][]int = {};
own_view: thread_local []int = {};
Wiped :: interface($Self: type) { slot wipe: proc(self: ^); }
run :: proc(f: proc()) { f(); }
first_of :: proc(rows: []int) -> int { return rows[0]; }
wipe_inout :: proc(items: inout Items) { items.clear(); }
wipe_slot :: proc(w: dyn Wiped) { w.wipe(); }
wipe_generic :: proc(w: $T) { w.wipe(); }
main :: proc() {}
`

@(private = "file")
FOR_OWNER :: `set_other_OWNED :: proc() { other = OWNER[:]; }
lend_OWNED :: proc(out: ^mut []int) { out^ = OWNER[:]; }
wipe_OWNED :: proc() { OWNER.clear(); }
wipe_deeper_OWNED :: proc() { wipe_OWNED(); }
poke_OWNED :: proc() { OWNER[0] = 1; }
@(move_only) Wipe_OWNED :: struct { n: int }
impl Wipe_OWNED { wipe :: proc(self: ^) { OWNER.clear(); } dropped :: hook(drop) proc(self: inout) { OWNER.clear(); } }
`

@(private = "file")
FOR_PAIR :: `set_PAIR :: proc() { HOLDER = OWNER[:]; }
first_PAIR :: proc() -> int { return HOLDER[0]; }
use_PAIR :: proc() { _ = HOLDER[0]; }
get_PAIR :: proc() -> []int { return HOLDER; }
`

@(private = "file")
GLOBAL_VIEW_DIR :: TMP + "/global_view_matrix"

@(test)
global_view_matrix :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	os.make_directory(GLOBAL_VIEW_DIR)
	Case :: struct {
		line:    int,
		refused: bool,
	}
	jobs := make([]Exec, len(OWNERS), context.temp_allocator)
	cases := make([][dynamic]Case, len(OWNERS), context.temp_allocator)
	sources := make([]string, len(OWNERS), context.temp_allocator)
	owners := OWNERS
	for owner, index in owners {
		b := strings.builder_make(context.temp_allocator)
		line := 0
		put :: proc(b: ^strings.Builder, line: ^int, text: string, owner, holder: Named_Text) {
			filled, pair := text, fmt.tprintf("%s_%s", owner.name, holder.name)
			for word in ([4][2]string{{"PAIR", pair}, {"OWNED", owner.name}, {"OWNER", owner.text}, {"HOLDER", holder.text}}) {
				filled, _ = strings.replace_all(filled, word[0], word[1], context.temp_allocator)
			}
			strings.write_string(b, filled)
			line^ += strings.count(filled, "\n")
		}
		cases[index] = make([dynamic]Case, context.temp_allocator)
		put(&b, &line, PRELUDE, owner, {})
		put(&b, &line, FOR_OWNER, owner, {})
		for holder in HOLDERS {
			put(&b, &line, FOR_PAIR, owner, holder)
			add :: proc(b: ^strings.Builder, line: ^int, cases: ^[dynamic]Case, owner, holder: Named_Text, refused: bool, statements: ..string) {
				append(cases, Case{line^ + 1, refused})
				body := strings.join(statements, " ", context.temp_allocator)
				put(b, line, fmt.tprintf("case_PAIR_%d :: proc(c: bool) {{ %s }}\n", len(cases), body), owner, holder)
			}
			for set in SETS {
				// What a call leaves is a borrow of the whole of `world`, which holds a view too.
				if set.name == "by_argument" && owner.name == "field" { continue }
				for use in USES {
					for release in RELEASES {
						add(&b, &line, &cases[index], owner, holder, true, set.text, release.text, use.text)
						add(&b, &line, &cases[index], owner, holder, false, set.text, use.text, "HOLDER = {};", release.text)
					}
					for harmless in HARMLESS {
						// A view taken here is one the ordinary rule keeps from any write.
						if set.name != "by_call" { continue }
						// Storing one element of an array leaves what the others may hold.
						if harmless.name == "taken_again" && holder.name == "element" { continue }
						add(&b, &line, &cases[index], owner, holder, false, set.text, harmless.text, use.text)
					}
				}
			}
		}
		sources[index] = strings.to_string(b)
		path := fmt.tprintf("%s/%s.loke", GLOBAL_VIEW_DIR, owner.name)
		if !testing.expectf(t, os.write_entire_file(path, b.buf[:]) == nil, "%s: cannot write", path) {
			return
		}
		jobs[index].command = make([]string, 6, context.temp_allocator)
		copy(jobs[index].command, []string{compiler_path(), path, "-emit-ll", "-copy-cost=off", "-o", fmt.tprintf("%s/%s.ll", GLOBAL_VIEW_DIR, owner.name)})
	}
	exec_all(jobs)
	for job, index in jobs {
		owner := owners[index].name
		errors := matrix_errors(string(job.stderr))
		if !testing.expectf(t, job.err == nil && matrix_exit_matches_diagnostics(job.state, errors), "%s: cannot compile: %v", owner, job.err) {
			continue
		}
		refused := make(map[int]bool, context.temp_allocator)
		first := cases[index][0].line
		for error in errors {
			owned := error.code == "L0511" || error.code == "L0512"
			testing.expectf(t, owned && error.line >= first, "%s:%d: unexpected %s", owner, error.line, error.code)
			refused[error.line] = true
		}
		lines := strings.split_lines(sources[index], context.temp_allocator)
		for entry in cases[index] {
			testing.expectf(t, refused[entry.line] == entry.refused, "%s:%d: %s: %s", owner, entry.line, entry.refused ? "accepted" : "refused", lines[entry.line - 1])
		}
	}
}
