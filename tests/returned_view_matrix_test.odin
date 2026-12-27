package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// A borrow a call hands back, or leaves in an `inout` argument or a global, against the
// same borrow taken in place: wherever writing its source is refused of the one, it is
// refused of the other. What a call says of the loads it made is less than what the
// expression says, and saying less may refuse more programs but never fewer.

// The types a borrow is read out of, and the places below a `TYPE` it is taken from and
// written through.
@(private = "file")
Returned_Family :: struct {
	name, declared: string,
	roots:          []Returned_Root,
}

@(private = "file")
Returned_Root :: struct {
	type:  string,
	below: []string,
}

@(private = "file")
RETURNED_FAMILIES :: []Returned_Family{
	{"recursive", "N :: struct { log: ^mut Items, l: ^mut N, r: ^mut N }", {{"N", {"", ".r", ".l", ".r.l", ".r.l.r", ".r.l.r.l"}}}},
	{"chain", "S1 :: struct { log: ^mut Items } S2 :: struct { n: ^mut S1 } S3 :: struct { n: ^mut S2 } S4 :: struct { n: ^mut S3 } S5 :: struct { n: ^mut S4 }", {
		{"S1", {""}}, {"S2", {".n"}}, {"S3", {".n.n"}}, {"S4", {".n.n.n"}}, {"S5", {".n.n.n.n"}},
	}},
	{"branching", "T1 :: struct { log: ^mut Items, other: ^mut Items } T2 :: struct { l: ^mut T1, r: ^mut T1 } T3 :: struct { l: ^mut T2, r: ^mut T2 }", {{"T3", {".l.l", ".l.r", ".r.l", ".r.r"}}}},
	{"indexed", "K :: struct { log: ^mut Items, two: [2]^mut K, kids: []^mut K }", {{"K", {".two[0]", ".two[1]", ".two[i]", ".kids[0]", ".kids[i]", ".two[i].two[0]", ".two[0].two[0]"}}}},
	{"rooted", "N :: struct { log: ^mut Items, l: ^mut N, r: ^mut N } M :: struct { x: ^mut N, y: ^mut N }", {{"M", {".x", ".y", ".x.r", ".y.r.l", ".y.r.l.r"}}}},
}

// How the procedure takes the value, and how a call passes it on. A method is called on
// `self`.
@(private = "file")
Returned_Form :: struct {
	name, parameter, argument: string,
}

@(private = "file")
RETURNED_FORMS :: []Returned_Form{
	{"mutable_pointer", "p: ^mut TYPE", "p"},
	{"pointer", "p: ^TYPE", "p"},
	{"value", "p: TYPE", "p"},
	{"inout", "p: inout TYPE", "inout p"},
	{"self", "self", ""},
	{"self_inout", "self: inout", ""},
	{"self_pointer", "self: ^", ""},
}

// What is borrowed of the `Items` at `LOG`, where it goes, and how it is used after.
@(private = "file")
Returned_Borrow :: struct {
	name, type, taken, used: string,
	left_in:                 string, // the place the call leaves it in, "" for its result
	escape:                  string,
}

@(private = "file")
RETURNED_BORROWS :: []Returned_Borrow{
	{name = "view", type = "[]int", taken = "LOG^[:]", used = "_ = v[0];"},
	{name = "mutable_pointer", type = "^mut Items", taken = "LOG", used = "_ = v^.len();"},
	{name = "pointer", type = "^Items", taken = "LOG", used = "_ = v^.len();"},
	{name = "record", type = "Kept", taken = "Kept{LOG^[:]}", used = "_ = v.view[0];"},
	{name = "option", type = "Option([]int)", taken = ".some(LOG^[:])", used = "if (case .some(x) = v) { _ = x[0]; }"},
	{name = "stored", taken = "LOG^[:]", used = "_ = keep.view[0];", left_in = "keep.view", escape = "@(escape=stored) "},
	{name = "global", taken = "LOG^[:]", used = "_ = shared[0];", left_in = "shared", escape = "@(escape=static) "},
}

@(private = "file")
RETURNED_PRELUDE :: "package main;\nItems :: [dynamic]int;\nKept :: struct { view: []int }\nshared: []int = {};\n"

@(private = "file")
RETURNED_DIR :: TMP + "/returned_view_matrix"

@(private = "file")
Returned_Case :: struct {
	name:          string,
	inlined, call: int, // the line each is on
	// The call's with the borrow used only before the write, 0 where the call may leave it
	// in the argument as well, which the write goes through.
	done:          int,
	one_place:     bool, // the borrow is of the place written
}

@(test)
returned_view_matrix :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	os.make_directory(RETURNED_DIR)
	jobs := make([dynamic]Exec, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	cases := make([dynamic][]Returned_Case, context.temp_allocator)
	for family in RETURNED_FAMILIES {
		for form in RETURNED_FORMS {
			name := fmt.tprintf("%s_%s", family.name, form.name)
			source, listed := returned_program(family, form)
			path := fmt.tprintf("%s/%s.loke", RETURNED_DIR, name)
			if !testing.expectf(t, os.write_entire_file(path, transmute([]byte)source) == nil, "%s: cannot write", path) {
				return
			}
			command := make([]string, 6, context.temp_allocator)
			command[0], command[1], command[2], command[3] = compiler_path(), path, "-emit-ll", "-copy-cost=off"
			command[4], command[5] = "-o", fmt.tprintf("%s/%s.ll", RETURNED_DIR, name)
			append(&jobs, Exec{command = command})
			append(&names, name)
			append(&cases, listed)
		}
	}
	exec_all(jobs[:])
	for job, index in jobs {
		errors := matrix_errors(string(job.stderr))
		if !testing.expectf(t, job.err == nil && matrix_exit_matches_diagnostics(job.state, errors), "%s: cannot compile: %v", names[index], job.err) {
			continue
		}
		refused := make(map[int]bool, context.temp_allocator)
		for error in errors {
			owned := error.code == "L0511" || error.code == "L0512" || error.code == "L0641"
			testing.expectf(t, owned, "%s:%d: unexpected %s", names[index], error.line, error.code)
			refused[error.line] = true
		}
		for entry in cases[index] {
			testing.expectf(t, refused[entry.inlined] || !entry.one_place, "%s:%d: %s: accepted, taken in place", names[index], entry.inlined, entry.name)
			testing.expectf(t, !refused[entry.done], "%s:%d: %s: refused, though done with", names[index], entry.done, entry.name)
			testing.expectf(t, refused[entry.call] || !refused[entry.inlined], "%s:%d: %s: accepted, refused when taken in place", names[index], entry.call, entry.name)
		}
	}
}

// Each case and each procedure it calls is one line, so an error's line names its case.
@(private = "file")
returned_program :: proc(family: Returned_Family, form: Returned_Form) -> (string, []Returned_Case) {
	b := strings.builder_make(context.temp_allocator)
	cases := make([dynamic]Returned_Case, context.temp_allocator)
	strings.write_string(&b, RETURNED_PRELUDE)
	strings.write_string(&b, family.declared)
	strings.write_string(&b, "\n")
	line := strings.count(RETURNED_PRELUDE, "\n") + 1

	is_method := form.argument == ""
	base := is_method ? "self" : "p"
	write :: proc(b: ^strings.Builder, line: ^int, method_of, text: string) {
		if method_of != "" {
			fmt.sbprintf(b, "impl %s {{ %s }}\n", method_of, text)
		} else {
			fmt.sbprintf(b, "%s\n", text)
		}
		line^ += 1
	}
	for root in family.roots {
		method_of := is_method ? root.type : ""
		parameter, _ := strings.replace(form.parameter, "TYPE", root.type, 1, context.temp_allocator)
		for borrow in RETURNED_BORROWS {
			// `@(escape=...) self, ...` would name a group of parameters.
			if form.name == "self" && borrow.escape != "" {
				continue
			}
			// Only a call that leaves the borrow in `keep` is given it, since any other may
			// too, as far as its contract says.
			keeps := borrow.name == "stored"
			taking := fmt.tprintf("%s%s, i: int%s", borrow.escape, parameter, keeps ? ", keep: inout Kept" : "")
			passed := keeps ? "i, inout keep" : "i"
			for from, at in root.below {
				callee := fmt.tprintf("take_%s_%s_%d", borrow.name, root.type, at)
				taken, _ := strings.replace(borrow.taken, "LOG", fmt.tprintf("%s%s.log", base, from), 1, context.temp_allocator)
				call := is_method ? fmt.tprintf("self.%s(%s)", callee, passed) : fmt.tprintf("%s(%s, %s)", callee, form.argument, passed)
				inlined: string
				if borrow.left_in != "" {
					inlined = fmt.tprintf("%s = %s;", borrow.left_in, taken)
					call = fmt.tprintf("%s;", call)
					write(&b, &line, method_of, fmt.tprintf("%s :: proc(%s) {{ %s }}", callee, taking, inlined))
				} else {
					inlined = fmt.tprintf("v: %s = %s;", borrow.type, taken)
					call = fmt.tprintf("v := %s;", call)
					write(&b, &line, method_of, fmt.tprintf("%s :: proc(%s) -> %s {{ return %s; }}", callee, taking, borrow.type, taken))
				}
				for into, other in root.below {
					entry := Returned_Case{
						name      = fmt.tprintf("%s of `%s`, writing `%s`", borrow.name, from, into),
						one_place = from == into,
					}
					cleared := fmt.tprintf("%s%s.log^.clear();", base, into)
					bodies := [3][3]string{{inlined, cleared, borrow.used}, {call, cleared, borrow.used}, {call, borrow.used, cleared}}
					for body, which in bodies[:borrow.left_in == "" ? 3 : 2] {
						write(&b, &line, method_of, fmt.tprintf(
							"case_%s_%d_%d_%d_%s :: proc(%s) {{ %s %s %s }}",
							borrow.name, at, other, which, root.type, taking, body[0], body[1], body[2],
						))
						([3]^int{&entry.inlined, &entry.call, &entry.done})[which]^ = line
					}
					append(&cases, entry)
				}
			}
		}
	}
	strings.write_string(&b, "main :: proc() {}\n")
	return strings.to_string(b), cases[:]
}

// What a body calls a procedure on: how it got the value, and how it writes the value's
// place, a pointer to it, a mutable one, and an `inout` or moved argument. An empty one is
// what the body cannot write. `first` and `last` are written around the rest of the body.
@(private = "file")
Written_Caller :: struct {
	name, parameter, first, last:        string,
	place, pointer, mutable, lent, moved: string,
	view:                                string, // a `dyn` view of it
}

@(private = "file")
WRITTEN_CALLERS :: []Written_Caller{
	{name = "pointer", parameter = "s: ^TYPE", place = "s^", pointer = "s"},
	{name = "mutable_pointer", parameter = "s: ^mut TYPE", place = "s^", pointer = "s", mutable = "s", lent = "inout s^"},
	{name = "value", parameter = "s: TYPE", place = "s", pointer = "&s"},
	{name = "inout", parameter = "s: inout TYPE", place = "s", pointer = "&s", mutable = "&mut s", lent = "inout s"},
	{name = "local", parameter = "x: TYPE", first = "s := x; ", place = "s", pointer = "&s", mutable = "&mut s", lent = "inout s", moved = "move(s)"},
	{name = "field", parameter = "h: ^mut Holder", place = "h.held", pointer = "&h.held", mutable = "&mut h.held", lent = "inout h.held"},
	{name = "loop", parameter = "l: ^mut [2]TYPE", first = "foreach (&mut s in l^) { ", last = " }", place = "s", pointer = "&s", mutable = "&mut s", lent = "inout s"},
	{name = "read_only_loop", parameter = "l: ^[2]TYPE", first = "foreach (s in l^) { ", last = " }", place = "s", pointer = "&s"},
	{name = "slice_loop", parameter = "l: []mut TYPE", first = "foreach (&mut s in l) { ", last = " }", place = "s", pointer = "&s", mutable = "&mut s", lent = "inout s"},
	{name = "view", parameter = "s: dyn Lent", view = "s"},
	{name = "local_view", parameter = "x: dyn Lent", first = "s := x; ", view = "s"},
}

// Two read-only ways to one value that a body is given apart: it takes the view through the
// first, `caller`, and writes through `other`.
@(private = "file")
Lent_Pair :: struct {
	using caller: Written_Caller,
	other:        Written_Caller,
}

@(private = "file")
LENT_PAIRS :: []Lent_Pair{
	{{name = "pointers", parameter = "a: ^TYPE, b: ^TYPE", place = "a^", pointer = "a"}, {place = "b^", pointer = "b"}},
	{{name = "whole_then_part", parameter = "a: ^Outer, b: ^TYPE", place = "a.left", pointer = "&a.left"}, {place = "b^", pointer = "b"}},
	{{name = "part_then_whole", parameter = "a: ^TYPE, b: ^Outer", place = "a^", pointer = "a"}, {place = "b.right", pointer = "&b.right"}},
	{{name = "slices", parameter = "a: []TYPE, b: []TYPE", place = "a[0]", pointer = "&a[0]"}, {place = "b[1]", pointer = "&b[1]"}},
	{{name = "slice_and_pointer", parameter = "a: []TYPE, b: ^TYPE", place = "a[0]", pointer = "&a[0]"}, {place = "b^", pointer = "b"}},
	{{name = "record", parameter = "r: Refs", place = "r.one^", pointer = "r.one"}, {place = "r.two^", pointer = "r.two"}},
	{{name = "record_pointer", parameter = "r: ^Refs", place = "r.one^", pointer = "r.one"}, {place = "r.two^", pointer = "r.two"}},
	{{name = "record_and_pointer", parameter = "r: ^Refs, b: ^TYPE", place = "r.two^", pointer = "r.two"}, {place = "b^", pointer = "b"}},
	{{name = "array", parameter = "r: [2]^TYPE", place = "r[0]^", pointer = "r[0]"}, {place = "r[1]^", pointer = "r[1]"}},
	{{name = "mutable_pointers", parameter = "a: ^mut ^TYPE, b: ^mut ^TYPE", place = "a^^", pointer = "a^"}, {place = "b^^", pointer = "b^"}},
	{{name = "mixed", parameter = "a: ^mut Refs, b: ^TYPE", place = "a.one^", pointer = "a.one"}, {place = "b^", pointer = "b"}},
	{{name = "copied", parameter = "x: ^TYPE, y: ^TYPE", first = "a := x; b := y; ", place = "a^", pointer = "a"}, {place = "b^", pointer = "b"}},
	{{name = "captured", parameter = "a: ^TYPE, b: ^TYPE", first = "both := proc() capture(a, b) { ", last = " }; both();", place = "a^", pointer = "a"}, {place = "b^", pointer = "b"}},
	{{name = "views", parameter = "a: dyn Lent, b: dyn Lent", view = "a"}, {view = "b"}},
	{{name = "view_and_pointer", parameter = "a: dyn Lent, b: ^TYPE", view = "a"}, {place = "b^", pointer = "b"}},
	{{name = "pointer_and_view", parameter = "a: ^TYPE, b: dyn Lent", place = "a^", pointer = "a"}, {view = "b"}},
}

// A parameter and a global, or two globals, that may lead to one value, and one global alone.
@(private = "file")
GLOBAL_PAIRS :: []Lent_Pair{
	{{name = "in_storage", parameter = "a: ^TYPE", place = "a^", pointer = "a"}, KEPT},
	{KEPT, {place = "b^", pointer = "b"}},
	{{name = "in_a_map", parameter = "a: ^TYPE", place = "a^", pointer = "a"}, {place = "kept_held[2].held", pointer = "&kept_held[2].held"}},
	{{name = "by_reference", parameter = "a: ^TYPE", place = "a^", pointer = "a"}, {place = "kept_refs[0]^", pointer = "kept_refs[0]"}},
	{{name = "from_reference", parameter = "b: ^TYPE", place = "kept_refs[0]^", pointer = "kept_refs[0]"}, {place = "b^", pointer = "b"}},
	{{name = "by_mutable", parameter = "a: ^TYPE", place = "a^", pointer = "a"}, {place = "kept_mutable[0]^", pointer = "kept_mutable[0]", mutable = "kept_mutable[0]", lent = "inout kept_mutable[0]^"}},
	{{name = "deeper", parameter = "a: ^TYPE", place = "a^", pointer = "a"}, {place = "kept_deep[0]^^", pointer = "kept_deep[0]^"}},
	{{name = "slice", parameter = "a: []TYPE", place = "a[0]", pointer = "&a[0]"}, KEPT},
	{{name = "record", parameter = "r: ^Refs", place = "r.two^", pointer = "r.two"}, KEPT},
	{{name = "holder", parameter = "h: ^Holder", place = "h.held", pointer = "&h.held"}, {place = "kept_held[1].held", pointer = "&kept_held[1].held"}},
	{{name = "view", parameter = "a: dyn Lent", view = "a"}, KEPT},
	{{name = "two_globals", place = "kept_refs[0]^", pointer = "kept_refs[0]"}, KEPT},
	{KEPT_ALONE, KEPT_ALONE},
	{KEPT_REFERENCE, KEPT_REFERENCE},
	{KEPT_MUTABLE, KEPT_MUTABLE},
	{KEPT_DEEP, KEPT_DEEP},
}

@(private = "file")
KEPT :: Written_Caller{name = "kept", parameter = "b: ^TYPE", place = "kept[0]", pointer = "&kept[0]", mutable = "&mut kept[0]", lent = "inout kept[0]"}

@(private = "file")
KEPT_ALONE :: Written_Caller{name = "alone", place = "kept[0]", pointer = "&kept[0]", mutable = "&mut kept[0]", lent = "inout kept[0]"}
@(private = "file")
KEPT_REFERENCE :: Written_Caller{name = "reference", place = "kept_refs[0]^", pointer = "kept_refs[0]"}
@(private = "file")
KEPT_MUTABLE :: Written_Caller{name = "mutable", place = "kept_mutable[0]^", pointer = "kept_mutable[0]", mutable = "kept_mutable[0]", lent = "inout kept_mutable[0]^"}
@(private = "file")
KEPT_DEEP :: Written_Caller{name = "deep", place = "kept_deep[0]^^", pointer = "kept_deep[0]^"}

// A way to take the view, or to write what it is of. Each word in capitals is what the
// caller writes there, and `BELOW` leads from the value to the `Items`.
@(private = "file")
Written_Way :: struct {
	name, text: string,
	lends:      bool, // whether the caller must be able to lend the place `inout`
}

@(private = "file")
WRITTEN_VIEWS :: []Written_Way{
	{name = "in_place", text = "PLACE.BELOW^[:]"},
	{name = "pointer", text = "view_pointer(POINTER)"},
	{name = "mutable_pointer", text = "view_mutable(MUTABLE)"},
	{name = "value", text = "view_value(PLACE)"},
	{name = "inout", text = "view_inout(LENT)"},
	{name = "self", text = "PLACE.view()"},
	{name = "self_pointer", text = "PLACE.view_lent()"},
	{name = "self_inout", text = "PLACE.view_inout()", lends = true},
	{name = "generic", text = "view_generic(POINTER)"},
	{name = "dyn", text = "view_dyn((dyn Lent)(POINTER))"},
	{name = "slot", text = "VIEW.view()"},
	{name = "slot_pointer", text = "VIEW.view_lent()"},
	{name = "dyn_passed", text = "view_dyn(VIEW)"},
}

@(private = "file")
WRITTEN_WRITES :: []Written_Way{
	{name = "in_place", text = "PLACE.BELOW^.clear();"},
	{name = "pointer", text = "clear_pointer(POINTER);"},
	{name = "mutable_pointer", text = "clear_mutable(MUTABLE);"},
	{name = "value", text = "clear_value(PLACE);"},
	{name = "inout", text = "clear_inout(LENT);"},
	{name = "move", text = "clear_moved(MOVED);"},
	{name = "self", text = "PLACE.clear();"},
	{name = "self_pointer", text = "PLACE.clear_lent();"},
	{name = "self_inout", text = "PLACE.clear_inout();", lends = true},
	{name = "generic", text = "clear_generic(POINTER);"},
	{name = "generic_value", text = "clear_generic_value(PLACE);"},
	{name = "dyn", text = "clear_dyn((dyn Lent)(POINTER));"},
	{name = "dyn_mut", text = "clear_dyn_mut((dyn mut Written)(MUTABLE));"},
	{name = "pack", text = "clear_pack(POINTER);"},
	{name = "procedure_pointer", text = "q: proc(k: ^TYPE) = clear_pointer; q(POINTER);"},
	{name = "procedure_value", text = "q: proc(k: TYPE) = clear_value; q(PLACE);"},
	{name = "procedure_inout", text = "q: proc(k: inout TYPE) = clear_inout; q(LENT);"},
	{name = "closure", text = "q := proc() capture(c = POINTER) { c.BELOW^.clear(); }; q();"},
	{name = "closure_mutable", text = "q := proc() capture(c = MUTABLE) { c.BELOW^.clear(); }; q();"},
	{name = "closure_passed", text = "q := proc() capture(c = POINTER) { c.BELOW^.clear(); }; run(q);"},
	{name = "slot", text = "VIEW.clear();"},
	{name = "slot_pointer", text = "VIEW.clear_lent();"},
	{name = "dyn_passed", text = "clear_dyn(VIEW);"},
}

@(private = "file")
WRITTEN_PRELUDE :: `package main;
Items :: [dynamic]int;
S1 :: struct { log: ^mut Items }
S2 :: struct { n: ^mut S1 }
S3 :: struct { n: ^mut S2 }
S4 :: struct { n: ^mut S3 }
S5 :: struct { n: ^mut S4 }
Holder :: struct { held: TYPE, count: int }
Outer :: struct { left, right: TYPE }
Refs :: struct { one, two: ^TYPE }
kept: [dynamic]TYPE = {};
kept_held: map[int]Holder = {};
kept_refs: []^TYPE = {};
kept_mutable: [dynamic]^mut TYPE = {};
kept_deep: [] ^ ^TYPE = {};
Lent :: interface($Self: type) {
	slot view: proc(self) -> []int;
	slot view_lent: proc(self: ^) -> []int;
	slot clear: proc(self);
	slot clear_lent: proc(self: ^);
}
Written :: interface($Self: type) { slot clear_inout: proc(self: inout); }
impl TYPE {
	view :: proc(self) -> []int { return self.BELOW^[:]; }
	view_lent :: proc(self: ^) -> []int { return self.BELOW^[:]; }
	view_inout :: proc(self: inout) -> []int { return self.BELOW^[:]; }
	clear :: proc(self) { self.BELOW^.clear(); }
	clear_lent :: proc(self: ^) { self.BELOW^.clear(); }
	clear_inout :: proc(self: inout) { self.BELOW^.clear(); }
}
view_pointer :: proc(k: ^TYPE) -> []int { return k.BELOW^[:]; }
view_mutable :: proc(k: ^mut TYPE) -> []int { return k.BELOW^[:]; }
view_value :: proc(k: TYPE) -> []int { return k.BELOW^[:]; }
view_inout :: proc(k: inout TYPE) -> []int { return k.BELOW^[:]; }
view_generic :: proc(k: ^$G) -> []int { return k.view_lent(); }
view_dyn :: proc(k: dyn Lent) -> []int { return k.view(); }
clear_pointer :: proc(k: ^TYPE) { k.BELOW^.clear(); }
clear_mutable :: proc(k: ^mut TYPE) { k.BELOW^.clear(); }
clear_value :: proc(k: TYPE) { k.BELOW^.clear(); }
clear_inout :: proc(k: inout TYPE) { k.BELOW^.clear(); }
clear_moved :: proc(k: move TYPE) { k.BELOW^.clear(); }
clear_generic :: proc(k: ^$G) { k.clear_lent(); }
clear_generic_value :: proc(k: $G) { k.clear_lent(); }
clear_dyn :: proc(k: dyn Lent) { k.clear_lent(); }
clear_dyn_mut :: proc(k: dyn mut Written) { k.clear_inout(); }
clear_pack :: proc(ks: ..^TYPE) { foreach (k in ks) { k.BELOW^.clear(); } }
run :: proc(q: dyn proc()) { q(); }
`

// design.md "Weakening and reborrows": a call uses every mutable carrier it can reach
// through an argument, at any depth and however the argument is passed. So each way to
// write what a view is of, after each way to take it, is refused while the view is in use
// and accepted once it is not.
@(test)
written_by_call_matrix :: proc(t: ^testing.T) {
	pairs := make([]Lent_Pair, len(WRITTEN_CALLERS), context.temp_allocator)
	for caller, index in WRITTEN_CALLERS {
		pairs[index] = {caller, caller}
	}
	check_written_matrix(t, "written", pairs)
}

// design.md "Weakening and reborrows": a caller may give one read-only pointer or view
// twice, so what is taken through one of two is in use where the other leads to it too.
@(test)
lent_twice_matrix :: proc(t: ^testing.T) {
	check_written_matrix(t, "lent_twice", LENT_PAIRS)
}

// The same of a parameter and a global the body names, as a caller may give it a pointer to
// what the global holds.
@(test)
global_twice_matrix :: proc(t: ^testing.T) {
	check_written_matrix(t, "global_twice", GLOBAL_PAIRS)
}

// A type that leads to more of its `Items` by read-only pointers and views, through either
// of `steps`.
@(private = "file")
Linked_Family :: struct {
	type, declared: string,
	steps:          [2]string,
	paths:          int, // how many are tried, the shortest first
	linked:         bool, // whether a step leads back to the type itself
}

@(private = "file")
LINKED_FAMILIES :: []Linked_Family{
	{"L0", "L0 :: struct { l, r: ^L1 } L1 :: struct { l, r: ^L2 } L2 :: struct { l, r: ^L3 } L3 :: struct { log: ^mut Items }", {".l", ".r"}, 15, false},
	{"Tree", "Tree :: struct { l, r: ^Tree, log: ^mut Items }", {".l", ".r"}, 7, true},
	{"Views", "Views :: struct { l, r: []Views, log: ^mut Items }", {".l[0]", ".r[0]"}, 7, true},
	{"Node", "Nodes :: struct { items: []Node } Node :: struct { l, r: ^Nodes, log: ^mut Items }", {".l.items[0]", ".r.items[1]"}, 7, true},
}

// As `lent_twice_matrix`, of two places below one parameter, which leads to the value by up
// to three more loads.
@(test)
linked_twice_matrix :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	os.make_directory(RETURNED_DIR)
	lines := make([dynamic]string, context.temp_allocator)
	append(&lines, "package main;", "Items :: [dynamic]int;", "main :: proc() {}")
	Case :: struct {
		line:   int, // with the view used after the write
		unused: bool, // it is used before instead
	}
	cases := make([dynamic]Case, context.temp_allocator)
	for family in LINKED_FAMILIES {
		append(&lines, family.declared)
		paths := make([dynamic]string, context.temp_allocator)
		append(&paths, "")
		for at := 0; len(paths) < family.paths; at += 1 {
			append(&paths, fmt.tprint(paths[at], family.steps[0], sep = ""), fmt.tprint(paths[at], family.steps[1], sep = ""))
		}
		type, place := family.type, "p"
		for above in 0 ..= 3 {
			for one, first in paths {
				for other, second in paths {
					// Without a link back, only places as far down have one type.
					ends := family.linked || first >= family.paths / 2 && second >= family.paths / 2
					if first == second || !ends {
						continue
					}
					write := fmt.tprintf("%s%s.log^.clear();", place, other)
					for unused in ([2]bool{false, true}) {
						append(&lines, fmt.tprintf(
							"case_%d :: proc(p: ^%s) {{ v := %s%s.log^[:]; %s _ = v[0]; %s }}",
							len(cases), type, place, one, unused ? "" : write, unused ? write : "",
						))
						append(&cases, Case{len(lines), unused})
					}
				}
			}
			wrapped := fmt.tprintf("%s_%d", family.type, above)
			append(&lines, fmt.tprintf("%s :: struct {{ to: ^%s }}", wrapped, type))
			type, place = wrapped, fmt.tprint(place, ".to", sep = "")
		}
	}
	path := RETURNED_DIR + "/linked_twice.loke"
	source := strings.join(lines[:], "\n", context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(path, transmute([]byte)source) == nil, "cannot write") {
		return
	}
	jobs := []Exec{{command = {compiler_path(), path, "-emit-ll", "-copy-cost=off", "-o", RETURNED_DIR + "/linked_twice.ll"}}}
	exec_all(jobs)
	errors := matrix_errors(string(jobs[0].stderr))
	if !testing.expect(t, jobs[0].err == nil && matrix_exit_matches_diagnostics(jobs[0].state, errors), "cannot compile") {
		return
	}
	refused := make(map[int]bool, context.temp_allocator)
	for error in errors {
		testing.expectf(t, error.code == "L0641", "%d: unexpected %s", error.line, error.code)
		refused[error.line] = true
	}
	for entry in cases {
		text := lines[entry.line - 1]
		testing.expectf(t, refused[entry.line] != entry.unused, "%d: %s: %s", entry.line, entry.unused ? "refused" : "accepted", text)
	}
}

@(private = "file")
check_written_matrix :: proc(t: ^testing.T, prefix: string, callers: []Lent_Pair) {
	os.make_directory(TMP)
	os.make_directory(RETURNED_DIR)
	Case :: struct {
		name:          string,
		line:          int, // with the view used after the write; the next has it used before
	}
	jobs := make([]Exec, 5, context.temp_allocator)
	cases := make([][dynamic]Case, len(jobs), context.temp_allocator)
	for &job, index in jobs {
		type, below := fmt.tprintf("S%d", index + 1), strings.repeat("n.", index, context.temp_allocator)
		below = fmt.tprintf("%slog", below)
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, written_fill(WRITTEN_PRELUDE, {}, type, below))
		line := strings.count(WRITTEN_PRELUDE, "\n")
		cases[index] = make([dynamic]Case, context.temp_allocator)
		for pair in callers {
			caller := pair.caller
			for view in WRITTEN_VIEWS {
				if !written_applies(view, caller) {
					continue
				}
				for write in WRITTEN_WRITES {
					if !written_applies(write, pair.other) || view.name == "in_place" && write.name == "in_place" && caller.place == pair.other.place {
						continue
					}
					name := fmt.tprintf("%s__%s__%s", caller.name, view.name, write.name)
					append(&cases[index], Case{name, line + 1})
					uses := "_ = v[0];"
					written := written_fill(write.text, pair.other, type, below)
					for order, which in ([2][2]string{{written, uses}, {uses, written}}) {
						text := fmt.tprintf(
							"case_%s_%d :: proc(%s) {{ %sv := %s; %s %s%s }}\n",
							name, which, caller.parameter, caller.first, view.text, order[0], order[1], caller.last,
						)
						strings.write_string(&b, written_fill(text, caller, type, below))
						line += 1
					}
				}
			}
		}
		// What makes `TYPE` a type a `dyn Lent` may view.
		fmt.sbprintf(&b, "main :: proc() {{}}\nviewed :: proc(k: ^%s) {{ _ = view_dyn((dyn Lent)(k)); }}\n", type)
		path := fmt.tprintf("%s/%s_%s.loke", RETURNED_DIR, prefix, type)
		if !testing.expectf(t, os.write_entire_file(path, b.buf[:]) == nil, "%s: cannot write", path) {
			return
		}
		job.command = make([]string, 6, context.temp_allocator)
		copy(job.command, []string{compiler_path(), path, "-emit-ll", "-copy-cost=off", "-o", fmt.tprintf("%s/%s_%s.ll", RETURNED_DIR, prefix, type)})
	}
	exec_all(jobs)
	for job, index in jobs {
		depth := index + 1
		errors := matrix_errors(string(job.stderr))
		if !testing.expectf(t, job.err == nil && matrix_exit_matches_diagnostics(job.state, errors), "depth %d: cannot compile: %v", depth, job.err) {
			continue
		}
		refused := make(map[int]bool, context.temp_allocator)
		first := cases[index][0].line
		for error in errors {
			owned := error.code == "L0511" || error.code == "L0512" || error.code == "L0641"
			testing.expectf(t, owned && error.line >= first, "depth %d:%d: unexpected %s", depth, error.line, error.code)
			refused[error.line] = true
		}
		for entry in cases[index] {
			testing.expectf(t, refused[entry.line], "depth %d:%d: %s: accepted while the view is in use", depth, entry.line, entry.name)
			testing.expectf(t, !refused[entry.line + 1], "depth %d:%d: %s: refused once the view is done with", depth, entry.line + 1, entry.name)
		}
	}
}

// The words of a `Written_Way` a caller fills in.
@(private = "file")
written_words :: proc(caller: Written_Caller) -> [6][2]string {
	return {
		{"PLACE", caller.place}, {"POINTER", caller.pointer}, {"MUTABLE", caller.mutable}, {"LENT", caller.lent},
		{"MOVED", caller.moved}, {"VIEW", caller.view},
	}
}

@(private = "file")
written_applies :: proc(way: Written_Way, caller: Written_Caller) -> bool {
	if way.lends && caller.lent == "" {
		return false
	}
	for word in written_words(caller) {
		if word[1] == "" && strings.contains(way.text, word[0]) {
			return false
		}
	}
	return true
}

@(private = "file")
written_fill :: proc(text: string, caller: Written_Caller, type, below: string) -> string {
	out, _ := strings.replace_all(text, "TYPE", type, context.temp_allocator)
	out, _ = strings.replace_all(out, "BELOW", below, context.temp_allocator)
	for word in written_words(caller) {
		if word[1] != "" {
			out, _ = strings.replace_all(out, word[0], word[1], context.temp_allocator)
		}
	}
	return out
}
