package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// design.md "Borrowed dynamic interface values": a slot is given what the view it is called on
// views, and never the view itself. What a slot returns therefore outlives the view, conflicts
// with a call that may change what is viewed, by whichever view of it, and with nothing else.

// Where a `dyn mut Items` is, in the parameters `parameter`, after `before`. `outlives`:
// what it views outlives the procedure.
@(private = "file")
View_Place :: struct {
	name, parameter, before, place: string,
	outlives:                       bool,
}

@(private = "file")
VIEW_PLACES :: []View_Place{
	{"parameter", "s: dyn mut Items", "", "s", true},
	{"copied", "s: dyn mut Items", "t := s;", "t", true},
	{"field", "h: inout Holds", "", "h.s", true},
	{"pointer", "h: ^mut Holds", "", "h^.s", true},
	{"element", "h: []mut Holds", "", "h[0].s", true},
	{"record", "h: Holds", "", "h.s", true},
	{"converted", "c: inout Array", "s := (dyn mut Items)(&mut c);", "s", true},
	{"owned", "", "c := Array{}; s := (dyn mut Items)(&mut c);", "s", false},
	{"temporary", "c: inout Array", "", "(dyn mut Items)(&mut c)", true},
}

// A slot whose result borrows, and a use of that result `r`.
@(private = "file")
TAKES :: [][3]string{
	{"PLACE.see()", "[]int", "_ = r[0];"},
	{"PLACE.at(0)", "^int", "_ = r^;"},
	{"PLACE.grow()", "[]mut int", "r[0] = 1;"},
	{"PLACE.first()", "^mut int", "r^ = 1;"},
	{"PLACE.see()", "[]int", "foreach (n in r) {}"},
	{"PLACE.held()", "Held", "_ = r.rows[0];"},
}

@(private = "file")
CHANGES :: []string{"PLACE.put(1);", "_ = PLACE.grow();", "put_to(PLACE);", "o := PLACE; o.put(1);", "for (i := 0; i < 2; i += 1) { PLACE.put(i); }"}

// What reads only, which no read-only result conflicts with.
@(private = "file")
READS :: []string{"_ = PLACE.count();", "_ = PLACE.see();", "_ = count_of(PLACE);"}

@(private = "file")
VIEW_PRELUDE :: `package main;
Held :: struct { rows: []int, n: int }
Items :: interface($Self: type) {
	slot see: proc(self: ^) -> []int;
	slot at: proc(self: ^, i: int) -> ^int;
	slot held: proc(self: ^) -> Held;
	slot count: proc(self: ^) -> int;
	slot grow: proc(self: inout) -> []mut int;
	slot first: proc(self: inout) -> ^mut int;
	slot put: proc(self: inout, n: int);
}
Array :: struct { items: [dynamic]int }
impl Array {
	see :: proc(self: ^) -> []int { return self.items[:]; }
	at :: proc(self: ^, i: int) -> ^int { return &self.items[i]; }
	held :: proc(self: ^) -> Held { return {self.items[:], 0}; }
	count :: proc(self: ^) -> int { return self.items.len(); }
	grow :: proc(self: inout) -> []mut int { self.items.append(0); return self.items[mut :]; }
	first :: proc(self: inout) -> ^mut int { return &mut self.items[0]; }
	put :: proc(self: inout, n: int) { self.items.append(n); }
}
Holds :: struct { s: dyn mut Items }
put_to :: proc(s: dyn mut Items) { s.put(1); }
count_of :: proc(s: dyn Items) -> int { return s.count(); }
main :: proc() {}
`

@(test)
dyn_slot_matrix :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	PATH :: TMP + "/dyn_slot_matrix.loke"
	Case :: struct {
		line:    int,
		refused: bool,
	}
	b := strings.builder_make(context.temp_allocator)
	cases := make([dynamic]Case, context.temp_allocator)
	strings.write_string(&b, VIEW_PRELUDE)
	line := strings.count(VIEW_PRELUDE, "\n")
	add :: proc(b: ^strings.Builder, line: ^int, cases: ^[dynamic]Case, place: View_Place, refused: bool, result: string, statements: ..string) {
		line^ += 1
		append(cases, Case{line^, refused})
		body := strings.join(statements, " ", context.temp_allocator)
		text := fmt.tprintf("case_%d_%s :: proc(%s)%s {{ %s %s }}\n", len(cases), place.name, place.parameter, result, place.before, body)
		filled, _ := strings.replace_all(text, "PLACE", place.place, context.temp_allocator)
		strings.write_string(b, filled)
	}
	for place in VIEW_PLACES {
		for take in TAKES {
			taken := fmt.tprintf("r := %s;", take[0])
			for change in CHANGES {
				add(&b, &line, &cases, place, true, "", taken, change, take[2])
				add(&b, &line, &cases, place, false, "", taken, take[2], change)
			}
			for read in READS {
				mutable := strings.contains(take[1], "mut")
				add(&b, &line, &cases, place, mutable, "", taken, read, take[2])
				add(&b, &line, &cases, place, false, "", taken, take[2], read)
			}
			returned := fmt.tprintf(" -> %s", take[1])
			add(&b, &line, &cases, place, !place.outlives, returned, fmt.tprintf("return %s;", take[0]))
			add(&b, &line, &cases, place, !place.outlives, returned, taken, "return r;")
		}
		// The call's own argument may read what its receiver changes, but for a view made of
		// `&mut c` before it.
		add(&b, &line, &cases, place, place.name == "temporary", "", "PLACE.put(PLACE.count());")
	}
	if !testing.expectf(t, os.write_entire_file(PATH, b.buf[:]) == nil, "%s: cannot write", PATH) {
		return
	}
	job := [1]Exec{{command = []string{compiler_path(), PATH, "-emit-ll", "-copy-cost=off", "-o", TMP + "/dyn_slot_matrix.ll"}}}
	exec_all(job[:])
	errors := matrix_errors(string(job[0].stderr))
	if !testing.expectf(t, job[0].err == nil && matrix_exit_matches_diagnostics(job[0].state, errors), "cannot compile: %v", job[0].err) {
		return
	}
	refused := make(map[int]bool, context.temp_allocator)
	for error in errors {
		owned := error.code == "L0511" || error.code == "L0512" || error.code == "L0526" || error.code == "L0641"
		testing.expectf(t, owned && error.line >= cases[0].line, "%d: unexpected %s", error.line, error.code)
		refused[error.line] = true
	}
	lines := strings.split_lines(strings.to_string(b), context.temp_allocator)
	for entry in cases {
		testing.expectf(t, refused[entry.line] == entry.refused, "%d: %s: %s", entry.line, entry.refused ? "accepted" : "refused", lines[entry.line - 1])
	}
}
