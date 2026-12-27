package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// design.md "Weakening and reborrows": a call the language makes itself uses what the value
// it is given holds, as a written call does. Each such call is made with a value in every
// kind of place, whose carrier leads through one to five loads to what the call may write,
// beside a view of that; and where it runs a block, or its caller has one open, with a value
// that holds what a global stores (design.md "Globals while tasks run").

// `@` stands for a family of types, whose `==`, `<`, `hash`, `format`, `iter`, `next`, and
// copy hook do one thing to the carrier `p` each type holds. `AT` is the place of the value.
// A sort is left out: `core:slice` does not compile for an element holding a mutable carrier
// (known-gaps.md "Most `core:container` types take no element that holds a mutable borrow").
@(private = "file")
Implicit_Call :: struct {
	name, type: string,
	built:      string, // a value of the type holding the carrier `P`
	path:       string, // to `p` in the value, or empty where no path names it
	statement:  string,
	changes:    bool, // whether the statement needs a place it may change
}

@(private = "file")
IMPLICIT_CALLS :: []Implicit_Call{
	{"array", "[1]K@", "[1]K@{K@{P}}", "[0].p", "_ = AT == two;", false},
	{"array_ne", "[1]K@", "[1]K@{K@{P}}", "[0].p", "_ = two != AT;", false},
	{"record", "W@", "W@{K@{P}}", ".r.p", "_ = AT == two;", false},
	{"nested", "[2]W@", "[2]W@{W@{K@{P}}, W@{K@{spare[mut :]}}}", "[0].r.p", "_ = AT == two;", false},
	{"option", "Option(K@)", ".some(K@{P})", "", "_ = AT == two;", false},
	{"switch", "O@", "O@{.some(K@{P})}", "", "switch (AT) { case NONE@: default: }", false},
	{"hash", "W@", "W@{K@{P}}", ".r.p", "_ = AT.hash(0);", false},
	{"hash_array", "[1]K@", "[1]K@{K@{P}}", "[0].p", "_ = AT.hash(0);", false},
	{"next", "I@", "I@{P}", ".p", "foreach (x in AT) {}", false},
	{"iter", "S@", "S@{P}", ".p", "foreach (x in AT) {}", false},
	{"indexed", "I@", "I@{P}", ".p", "foreach (x, i in AT.indexed()) {}", false},
	{"copied", "I@", "I@{P}", ".p", "foreach (x in AT.copied()) {}", false},
	{"copy_hook", "[1]E@", "", "[0].p", "foreach (x in AT.copied()) {}", false},
	{"find", "K@", "K@{P}", ".p", "m: map[K@]int = {}; _ = m.find(AT);", false},
	{"lookup", "K@", "K@{P}", ".p", "m: map[K@]int = {}; _ = m.lookup_value(AT);", false},
	{"remove", "K@", "K@{P}", ".p", "m: map[K@]int = {}; _ = m.remove(AT);", false},
	{"insert", "K@", "K@{P}", ".p", "m: map[K@]int = {}; _ = m.try_insert(AT, 1);", false},
	{"find_insert", "K@", "K@{P}", ".p", "m: map[K@]int = {}; _ = m.find_or_insert(AT, 1);", false},
	{"in", "K@", "K@{P}", ".p", "m: map[K@]int = {}; _ = AT in m;", false},
	{"index", "K@", "K@{P}", ".p", "m: map[K@]int = {}; _ = m[AT];", false},
	{"store", "K@", "K@{P}", ".p", "m: map[K@]int = {}; m[AT] = 1;", false},
	{"compound", "K@", "K@{P}", ".p", "m: map[K@]int = {}; m[AT] += 1;", false},
	{"literal", "K@", "K@{P}", ".p", "m := map[K@]int{AT = 1};", false},
	{"grow", "map[K@]int", "map[K@]int{K@{P} = 1}", "", "AT.reserve(9);", true},
	{"look_among", "map[K@]int", "map[K@]int{K@{P} = 1}", "", "_ = AT[K@{}];", false},
	{"assert", "[1]K@", "[1]K@{K@{P}}", "", `assert(false, "", AT);`, false},
}

// Where the value is: a parameter `TYPE` declares, what runs first, and the place.
@(private = "file")
Value_Place :: struct {
	name, parameter, before, place: string,
	writable:                       bool,
}

@(private = "file")
VALUE_PLACES :: []Value_Place{
	{"local", "from: TYPE", "one := from;", "one", true},
	{"value", "one: TYPE", "", "one", false},
	{"inout", "one: inout TYPE", "", "one", true},
	{"pointer", "at: ^mut TYPE", "", "at^", true},
	{"reader", "at: ^TYPE", "", "at^", false},
	{"field", "h: inout Holds(TYPE)", "", "h.one", true},
	{"element", "h: inout [dynamic]TYPE", "", "h[0]", true},
	{"view", "h: []mut TYPE", "", "h[0]", true},
}

// Ways to the value a global stores, `kept`.
@(private = "file")
KEPT_PLACES :: []Value_Place{
	{"global", "", "", "kept_CALL_@", true},
	{"copied", "", "one := kept_CALL_@;", "one", true},
	{"returned", "", "one := get_CALL_@();", "one", true},
	{"built", "", "one: TYPE = BUILT;", "one", true},
	{"at", "", "at := &mut kept_CALL_@;", "at^", true},
}

@(private = "file")
CALL_PRELUDE :: `package main;
import "core:fmt";
Holds :: struct($T: type) { n: int, one: T }
values: [4]int = {};
others: [4]int = {};
spare: [4]int = {};
carrier: []mut int = {};
work :: proc() {}
reads :: proc() { x := values[0]; }
use :: proc(v: []int) {}
main :: proc() {}
`

// `BODY` is what each call does, of the operand `OF`, and `COPIES` what the copy hook does.
@(private = "file")
CALL_TYPES :: `K@ :: struct { p: CARRIER }
impl K@ {
	equal :: operator(==) proc(a, b: K@) -> bool { BODY(b) return true; }
	less :: operator(<) proc(a, b: K@) -> bool { BODY(b) return true; }
	hash :: proc(self, seed: uint) -> uint { BODY(self) return seed; }
	format :: proc(self, writer: fmt.Writer, options: fmt.Options) { BODY(self) }
}
W@ :: struct { r: K@ }
O@ :: struct { r: Option(K@) }
NONE@ :: O@{.none};
J@ :: struct { p: CARRIER }
impl J@ { next :: proc(self: inout) -> Option(int) { BODY(self) return .none; } }
I@ :: struct { p: CARRIER }
impl I@ { Element :: int; iter :: proc(self) -> J@ { return {self.p}; } }
R@ :: struct { p: CARRIER }
impl R@ { next :: proc(self: inout) -> Option(int) { return .none; } }
S@ :: struct { p: CARRIER }
impl S@ { Element :: int; iter :: proc(self) -> R@ { BODY(self) return {self.p}; } }
`

@(private = "file")
COPIED_TYPE :: `E@ :: struct { p: CARRIER }
impl E@ { copy :: hook(copy) proc(self, allocator: Allocator) -> Result(E@, Allocator_Error) { BODY(self) return .ok(E@{self.p}); } }
`

@(private = "file")
IMPLICIT_CALL_DIR :: TMP + "/implicit_call_matrix"

@(private = "file")
Implicit_Case :: struct {
	line:    int,
	refused: bool,
}

@(private = "file")
Implicit_File :: struct {
	text:  strings.Builder,
	line:  int,
	cases: [dynamic]Implicit_Case,
}

@(private = "file")
fill :: proc(text: string, words: ..[2]string) -> string {
	filled := text
	for word in words { filled, _ = strings.replace_all(filled, word[0], word[1], context.temp_allocator) }
	return filled
}

@(private = "file")
put_text :: proc(file: ^Implicit_File, text: string) {
	strings.write_string(&file.text, text)
	file.line += strings.count(text, "\n")
}

@(private = "file")
put_types :: proc(file: ^Implicit_File, family, carrier, body: string, copies := false) {
	declared := copies ? CALL_TYPES + COPIED_TYPE : CALL_TYPES
	for of in ([2]string{"self", "b"}) {
		declared = fill(declared, {fmt.tprintf("BODY(%s)", of), fill(body, {"OF", of})})
	}
	put_text(file, fill(declared, {"CARRIER", carrier}, {"@", family}))
}

// One procedure: `refused`, or accepted. A comparison is with a second parameter.
@(private = "file")
put_case :: proc(file: ^Implicit_File, call: Implicit_Call, place: Value_Place, family: string, refused: bool, statements: ..string) {
	append(&file.cases, Implicit_Case{file.line + 1, refused})
	parameters := place.parameter
	if strings.contains(call.statement, "two") {
		parameters = len(parameters) == 0 ? "two: TYPE" : fmt.tprintf("two: TYPE, %s", parameters)
	}
	body := strings.join(statements, " ", context.temp_allocator)
	text := fmt.tprintf("case_%d_%s_%s :: proc(%s) {{ %s }}\n", len(file.cases), call.name, place.name, parameters, body)
	text = fill(text, {"STATEMENT", call.statement}, {"BUILT", call.built}, {"P}", "carrier}"}, {"AT", place.place}, {"CALL", call.name}, {"TYPE", call.type})
	put_text(file, fill(text, {"@", family}))
}

@(test)
implicit_call_matrix :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	os.make_directory(IMPLICIT_CALL_DIR)
	DEPTH :: 5
	names := [2]string{"writes", "windows"}
	files: [2]Implicit_File
	for &file in files {
		file.text = strings.builder_make(context.temp_allocator)
		file.cases = make([dynamic]Implicit_Case, context.temp_allocator)
		put_text(&file, CALL_PRELUDE)
	}

	// Each call clears the array that `p` leads to.
	written := &files[0]
	put_text(written, "C1 :: [dynamic]int;\n")
	for depth in 1 ..= DEPTH {
		family := fmt.tprintf("c%d", depth)
		if depth > 1 { put_text(written, fmt.tprintf("C%d :: struct {{ p: ^mut C%d }}\n", depth, depth - 1)) }
		below := strings.repeat("^.p", depth - 1, context.temp_allocator)
		put_types(written, family, fmt.tprintf("^mut C%d", depth), fmt.tprintf("OF.p%s^.clear();", below), copies = true)
		for call in IMPLICIT_CALLS {
			if call.path == "" { continue }
			viewed := fmt.tprintf("%s%s^[:]", call.path, below)
			put_text(written, fill(fmt.tprintf("view_%s_@ :: proc(one: %s) -> []int {{ return one%s; }}\n", call.name, call.type, viewed), {"@", family}))
			for place in VALUE_PLACES {
				if call.changes && !place.writable { continue }
				for view in ([2]string{fmt.tprintf("v := AT%s;", viewed), "v := view_CALL_@(AT);"}) {
					put_case(written, call, place, family, true, place.before, view, "STATEMENT", "use(v);")
					put_case(written, call, place, family, false, place.before, view, "use(v);", "STATEMENT")
				}
			}
		}
	}

	// Each call has a block, and `in` writes in its window, `out` before it, and `by` beside a
	// task that reads `values`.
	windows := &files[1]
	put_types(windows, "in", "[]mut int", "parallel { spawn work(); OF.p[0] += 1; }")
	put_types(windows, "out", "[]mut int", "OF.p[0] += 1; parallel { spawn work(); }")
	put_types(windows, "by", "[]mut int", "parallel { spawn reads(); OF.p[0] += 1; }")
	for call in IMPLICIT_CALLS {
		if call.built == "" { continue }
		for family in ([2]string{"in", "out"}) {
			put_text(windows, fill("kept_CALL_@: TYPE = {};\nget_CALL_@ :: proc() -> TYPE { return kept_CALL_@; }\n", {"CALL", call.name}, {"TYPE", call.type}, {"@", family}))
			for place in KEPT_PLACES {
				// A value printed through `dyn` may run any type's `format`.
				if family == "in" || call.name != "assert" {
					put_case(windows, call, place, family, family == "in", place.before, "STATEMENT")
				}
				// In a window of the caller's own, any call reaches through what it is given.
				if family == "out" {
					put_case(windows, call, place, family, true, place.before, "parallel { spawn work(); STATEMENT }")
				}
			}
		}
		// What a caller gave is not known to be what a global stores.
		for place in VALUE_PLACES {
			if call.changes && !place.writable { continue }
			put_case(windows, call, place, "in", false, place.before, "STATEMENT")
		}
		for lent in ([2]string{"values", "others"}) {
			built, _ := strings.replace(call.built, "P}", fmt.tprintf("%s[mut :]}}", lent), 1, context.temp_allocator)
			put_case(windows, call, {place = "one", name = lent}, "by", lent == "values", fmt.tprintf("one: TYPE = %s;", built), "STATEMENT")
		}
	}

	jobs: [2]Exec
	for &file, index in files {
		path := fmt.tprintf("%s/%s.loke", IMPLICIT_CALL_DIR, names[index])
		if !testing.expectf(t, os.write_entire_file(path, file.text.buf[:]) == nil, "%s: cannot write", path) {
			return
		}
		jobs[index].command = make([]string, 6, context.temp_allocator)
		copy(jobs[index].command, []string{compiler_path(), path, "-emit-ll", "-copy-cost=off", "-o", fmt.tprintf("%s/%s.ll", IMPLICIT_CALL_DIR, names[index])})
	}
	exec_all(jobs[:])
	for job, index in jobs {
		name, file := names[index], files[index]
		errors := matrix_errors(string(job.stderr))
		if !testing.expectf(t, job.err == nil && matrix_exit_matches_diagnostics(job.state, errors), "%s: cannot compile: %v", name, job.err) {
			continue
		}
		refused := make(map[int]bool, context.temp_allocator)
		for error in errors {
			owned := error.code == "L0641" || index == 1 && (error.code == "L0731" || error.code == "L0511")
			testing.expectf(t, owned, "%s:%d: unexpected %s", name, error.line, error.code)
			refused[error.line] = true
		}
		lines := strings.split_lines(strings.to_string(file.text), context.temp_allocator)
		for entry in file.cases {
			testing.expectf(t, refused[entry.line] == entry.refused, "%s:%d: %s: %s", name, entry.line, entry.refused ? "accepted" : "refused", lines[entry.line - 1])
			delete_key(&refused, entry.line)
		}
		testing.expectf(t, len(refused) == 0, "%s: errors outside the cases: %v", name, refused)
	}
}
