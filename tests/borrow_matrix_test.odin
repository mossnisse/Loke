// A generated matrix of mutable copies out of a place, borrows, slices and
// traversals of one, and the uses beside them (design.md "Weakening and
// reborrows", "Switch ownership", "Slices", "foreach statement"). Each
// program takes a mutable carrier out of `head` or `first` of a `List`,
// borrows its `count`, or slices or traverses its `cells` or its dynamic
// `items`, reached through one of several place forms, does one thing beside
// it, and maybe uses what it took again, in straight-line code, a branch, or
// a loop, or leaves by `return` or `break` right after the use. Whether that is
// legal comes from `matrix_expected`, a model of the rules written apart from
// the compiler, never from its output, so a form the compiler handles
// differently from the others shows up as a disagreement. Every case is one
// procedure, and a compile checks a whole place form at once.
//
// A second matrix, `reserved_matrix`, is of calls: each lends the `List`, or its
// `items`, mutably to a call through one of the same place forms, and does one
// thing with the place in an argument evaluated after that. `reserved_expected`
// is its model of the reserved loan (design.md "Weakening and reborrows").
package tests

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

@(private = "file")
MATRIX_DIR :: TMP + "/borrow_matrix"

// Where the `List` lives, and how the place is written: `base` is the `List`
// itself, `pointer` a `^mut List` to it, which `local_chosen` chooses between
// two elements of an array, so it may point at either, and
// `param_slice_indexed` reaches at an index that is no constant, and
// `param_slice_called` at one a call returns, so either may be any element of
// the view, while a branch only shortens the view
// `local_shortened` reaches through, which leaves where it starts known. In
// `param_map` the pointer is read out of a map's element. A
// `read_only` place is
// reached through a read-only pointer, so nothing writes the place itself,
// but the mutable carriers stored in it keep their capability (design.md
// "Values that contain borrows"). In a view, `other` is another element at a
// constant index, which is a place of its own (design.md "Places and
// overlap"), and "" elsewhere.
@(private = "file")
Matrix_Place :: struct {
	name, params, setup, base, pointer, other: string,
	read_only:                                 bool,
}

@(private = "file")
MATRIX_NODES :: "a := Node{1, .none}; b := Node{2, .none}; c := Node{3, .none};"
@(private = "file")
MATRIX_LIST :: "List{&mut a, &mut b, 2, .some(&mut c), [2]int{4, 5}, [dynamic]int{1}}"
@(private = "file")
MATRIX_MORE_NODES :: " d := Node{4, .none}; e := Node{5, .none}; f := Node{6, .none};"
@(private = "file")
MATRIX_LAST_NODES :: " g := Node{7, .none}; h := Node{8, .none}; i := Node{9, .none};"
@(private = "file")
MATRIX_OTHER_LIST :: "List{&mut d, &mut e, 2, .some(&mut f), [2]int{4, 5}, [dynamic]int{1}}"
@(private = "file")
MATRIX_LAST_LIST :: "List{&mut g, &mut h, 2, .some(&mut i), [2]int{4, 5}, [dynamic]int{1}}"

@(private = "file")
MATRIX_PLACES := [?]Matrix_Place {
	{"local", "", MATRIX_NODES + " l := " + MATRIX_LIST + ";", "l", "&mut l", "", false},
	{"local_pointer", "", MATRIX_NODES + " l := " + MATRIX_LIST + "; list := &mut l;", "list^", "list", "", false},
	{"param", "list: ^mut List", "", "list^", "list", "", false},
	{"local_two_pointers", "", MATRIX_NODES + " l := " + MATRIX_LIST + "; held := &mut l; p := &mut held;", "p^^", "p^", "", false},
	{"param_two_pointers", "p: ^mut ^mut List", "", "p^^", "p^", "", false},
	{"local_indexed", "", MATRIX_NODES + " lists := [1]List{" + MATRIX_LIST + "}; p := &mut lists;", "p[0]", "&mut p[0]", "", false},
	{"param_indexed", "p: ^mut [1]List", "", "p[0]", "&mut p[0]", "", false},
	{"param_slice", "s: []mut List", "", "s[0]", "&mut s[0]", "s[1]", false},
	{"param_slice_indexed", "s: []mut List, k: int", "", "s[k]", "&mut s[k]", "s[1]", false},
	{"param_slice_called", "s: []mut List", "", "s[at()]", "&mut s[at()]", "s[1]", false},
	{"param_map", "m: ^mut map[int]^mut List", "", "m^[1]^", "m^[1]", "", false},
	{
		"local_slice", "",
		MATRIX_NODES + MATRIX_MORE_NODES + " lists := [2]List{" + MATRIX_LIST + ", " + MATRIX_OTHER_LIST + "}; s := lists[mut :];",
		"s[0]", "&mut s[0]", "s[1]", false,
	},
	{
		"local_resliced", "",
		MATRIX_NODES + MATRIX_MORE_NODES + MATRIX_LAST_NODES + " lists := [3]List{" + MATRIX_OTHER_LIST + ", " + MATRIX_LIST + ", " + MATRIX_LAST_LIST +
		"}; s := lists[mut :]; t := s[mut 1:];",
		"t[0]", "&mut t[0]", "t[1]", false,
	},
	{
		"local_self_resliced", "",
		MATRIX_NODES + MATRIX_MORE_NODES + MATRIX_LAST_NODES + " lists := [3]List{" + MATRIX_OTHER_LIST + ", " + MATRIX_LIST + ", " + MATRIX_LAST_LIST +
		"}; s := lists[mut :]; s = s[mut 1:];",
		"s[0]", "&mut s[0]", "s[1]", false,
	},
	{
		"local_shortened", "",
		MATRIX_NODES + MATRIX_MORE_NODES + MATRIX_LAST_NODES + " lists := [3]List{" + MATRIX_LIST + ", " + MATRIX_OTHER_LIST + ", " + MATRIX_LAST_LIST +
		"}; s := lists[mut :]; if (cond()) { s = s[mut :2]; }",
		"s[0]", "&mut s[0]", "s[1]", false,
	},
	{
		"local_chosen", "",
		MATRIX_NODES + MATRIX_MORE_NODES + " lists := [2]List{" + MATRIX_LIST + ", " + MATRIX_OTHER_LIST +
		"}; chosen := &mut lists[0] if cond() else &mut lists[1];",
		"chosen^", "chosen", "", false,
	},
	{"param_read_only", "list: ^List", "", "list^", "list", "", true},
	{"param_read_only_two_pointers", "p: ^^List", "", "p^^", "p^", "", true},
}

// What is taken: a mutable carrier copied out of `head`, or bound as the
// payload of `first` by a switch over the place, a read-only or mutable
// borrow of `count`, a read-only or mutable slice of `cells`, a borrowing or
// mutable traversal of `cells`, or a slice or borrowing traversal of the
// dynamic array `items`, which a use beside it may reallocate.
@(private = "file")
Matrix_Take :: enum { Copy, Binding, Borrow, Borrow_Mut, Slice, Slice_Mut, Foreach, Foreach_Mut, Slice_Items, Foreach_Items }

// What happens beside the carrier taken. `before` runs between its first use
// and the later one; `after` runs after the later one, keeping anything
// `before` made in use. `$H`, `$T`, `$F`, `$B` and `$P` stand for `head`,
// `tail`, `first`, the `List` and a pointer to it, and `$O` for another
// element of a view.
@(private = "file")
Matrix_Use :: struct {
	name, before, after: string,
}

@(private = "file")
MATRIX_USES := [?]Matrix_Use {
	{"nothing", "", ""},
	{"store_through_same", "$H^.value = 2;", ""},
	{"read_through_same", "sink($H^.value);", ""},
	{"copy_same", "other := $H;", "other^.value = 3;"},
	{"copy_same_option", "other := $F;", "switch (other) { case .some(o): o^.value = 3; case .none: }"},
	{"second_view", "switch ($F) { case .some(o): sink(o^.value); case .none: }", ""},
	{"store_through_sibling", "$T^.value = 2;", ""},
	{"write_count", "$B.count += 1;", ""},
	{"write_cells", "$B.cells[1] = 2;", ""},
	{"read_cells", "sink($B.cells[1]);", ""},
	{"replace_head", "$H = $T;", ""},
	{"replace_first", "$F = .none;", ""},
	{"pass_whole", "touch($P);", ""},
	{"pass_sibling", "bump(&mut $B.count);", ""},
	{"pass_cells", "bump(&mut $B.cells[1]);", ""},
	{"pass_read", "sink(look($P));", ""},
	{"copy_pointer", "q := $P;", ""},
	{"copy_pointer_read", "q: ^List = $P;", ""},
	{"grow_items", "$B.items.append(1);", ""},
	{"pass_items", "grow(&mut $B.items);", ""},
	{"write_other_count", "$O.count += 1;", ""},
	{"write_other_cells", "$O.cells[1] = 2;", ""},
	{"read_other_cells", "sink($O.cells[1]);", ""},
	{"replace_other_first", "$O.first = .none;", ""},
	{"pass_other_count", "bump(&mut $O.count);", ""},
	{"copy_other", "other := $O.head;", "other^.value = 3;"},
}

// The use of the place itself that a use of another element of a view stands
// for where the two may be one element, or "" for a use of the place itself.
@(private = "file")
matrix_same_element :: proc(use: Matrix_Use) -> string {
	switch use.name {
	case "write_other_count": return "write_count"
	case "write_other_cells": return "write_cells"
	case "read_other_cells": return "read_cells"
	case "replace_other_first": return "replace_first"
	case "pass_other_count": return "pass_sibling"
	case "copy_other": return "copy_same"
	}
	return ""
}

// Where the use and the later use stand. `Branch` makes the use one arm of an
// `if`, and `Branch_Later` makes the later use conditional. `Loop_Carried`
// repeats the later use and then the use in a loop, so the later use of one
// iteration follows the use of the one before, and `Loop_Whole` repeats the
// whole case, taking afresh in each iteration. `Leave_Return` returns right
// after the use, and `Break_Traversal` breaks out of a traversal right after
// it, so nothing taken is used after the use. Only what the place holds when
// a later iteration takes from it changes what is legal (`matrix_expected`);
// a use that needs `after` is not put where it would leave its own block
// before `after`.
@(private = "file")
Matrix_Shape :: enum { Straight, Branch, Branch_Later, Loop_Carried, Loop_Whole, Leave_Return, Break_Traversal }

// The rules, for what is taken out of a place and used again later
// (design.md "Weakening and reborrows"): a copy is a mutable reborrow of the
// stored carrier, which suspends every other use of it, a read or a copy
// included, and handing a pointer to the place to a call, or copying one,
// even read-only, lets the callee or the copy use it. Storage beside it, and storing a new carrier into the place, are not
// uses of it. A switch payload binding is no copy but names the stored
// carrier, so it is suspended in turn by a copy of that carrier still in use,
// and the switch borrows the place, which a call given a mutable pointer to
// it, or a mutable copy of one, may write, as storing into the place does
// (design.md "Switch ownership"). A borrow of `count`, or a slice of `cells` (design.md
// "Slices"), reborrows the carriers it goes through for that field only:
// writing it, handing it on mutably, or handing the `List` to a call that may
// write it, conflicts with the borrow, and a mutable borrow excludes reading
// it, or a call that may, too; the other fields stay free. A traversal of
// `cells` is a borrow of it for the whole loop, as the next step uses the
// traversal again, so it conflicts with a use in the body whether or not the
// element is used after it (design.md "foreach statement"), unless the
// traversal is left right after the use, by `break` or `return`, which no
// step follows; a slice or traversal of `items` conflicts in the same way with
// growing `items`, which may reallocate it. A loop that takes
// afresh finds in `head` the copy of `tail` an earlier iteration's
// `replace_head` stored there, so its copy out of `head` reborrows `tail`,
// which copying `tail` again then uses. A store through a pointer that may
// name either of two places replaces neither (design.md "Values that contain
// borrows"), and neither does one into a view at an index that is no
// constant, so there `head` keeps every earlier iteration's copy of `tail`,
// which the next copy out of `head` uses even without a later use. In a
// view, an element at another constant index is another place, so a use of
// it is legal whatever was taken; through an index that is no constant, the
// place may be that element, and the use counts as one of the place itself
// (design.md "Places and overlap").
// The code the rejection is reported with, or "" when the case is legal.
@(private = "file")
matrix_expected :: proc(place: Matrix_Place, take: Matrix_Take, use: Matrix_Use, shape: Matrix_Shape, later: bool) -> string {
	if shape == .Leave_Return || shape == .Break_Traversal {
		return ""
	}
	if same := matrix_same_element(use); same != "" {
		if !matrix_any_element(place) {
			return ""
		}
		return matrix_expected(place, take, Matrix_Use{name = same}, shape, later)
	}
	if (place.name == "local_chosen" || matrix_any_element(place)) && take == .Copy && use.name == "replace_head" &&
	   shape == .Loop_Whole {
		return "L0641"
	}
	if !later && take != .Foreach && take != .Foreach_Mut && take != .Foreach_Items {
		return ""
	}
	// A local's own loan conflicts with an access to it; through a pointer, a
	// reborrow of the pointer is what conflicts.
	conflict := place.name == "local" ? "L0511" : "L0641"
	switch take {
	case .Copy:
		switch use.name {
		case "store_through_same", "read_through_same", "copy_same", "pass_whole", "copy_pointer", "pass_read", "copy_pointer_read":
			return "L0641"
		case "replace_head":
			if shape == .Loop_Whole {
				return "L0641"
			}
		}
	case .Binding:
		switch use.name {
		case "copy_same_option":
			return "L0641"
		case "pass_whole", "replace_first", "copy_pointer":
			return "L0511"
		}
	case .Borrow:
		switch use.name {
		case "write_count", "pass_whole", "copy_pointer", "pass_sibling":
			return conflict
		}
	case .Borrow_Mut:
		switch use.name {
		case "write_count", "pass_whole", "copy_pointer", "pass_sibling", "pass_read", "copy_pointer_read":
			return conflict
		}
	case .Slice, .Foreach:
		switch use.name {
		case "write_cells", "pass_whole", "copy_pointer", "pass_cells":
			return conflict
		}
	case .Slice_Mut, .Foreach_Mut:
		switch use.name {
		case "write_cells", "read_cells", "pass_whole", "copy_pointer", "pass_cells", "pass_read", "copy_pointer_read":
			return conflict
		}
	case .Slice_Items, .Foreach_Items:
		switch use.name {
		case "grow_items":
			// Growing a local's own array invalidates what its loan lends.
			return place.name == "local" ? "L0512" : conflict
		case "pass_items", "pass_whole", "copy_pointer":
			return conflict
		}
	}
	return ""
}

// A view reached at an index that is no constant, which may be any element.
@(private = "file")
matrix_any_element :: proc(place: Matrix_Place) -> bool {
	return place.name == "param_slice_indexed" || place.name == "param_slice_called"
}

// `replace_head` and the uses of `head` say nothing about a binding of
// `first`, and the option copy and view say nothing about a copy of `head`;
// beside a borrow of `count` or a slice of `cells`, both are other fields. A
// read-only place cannot be written, grown, borrowed mutably, or handed on as
// a mutable pointer. Only a traversal can be broken out of.
@(private = "file")
matrix_applies :: proc(place: Matrix_Place, take: Matrix_Take, use: Matrix_Use, shape: Matrix_Shape) -> bool {
	switch take {
	case .Borrow_Mut, .Slice_Mut, .Foreach_Mut:
		if place.read_only {
			return false
		}
	case .Copy, .Binding, .Borrow, .Slice, .Foreach, .Slice_Items, .Foreach_Items:
	}
	if (shape == .Branch || shape == .Loop_Carried || shape == .Leave_Return || shape == .Break_Traversal) && use.after != "" {
		return false
	}
	if shape == .Break_Traversal && take != .Foreach && take != .Foreach_Mut && take != .Foreach_Items {
		return false
	}
	if matrix_same_element(use) != "" && place.other == "" {
		return false
	}
	switch use.name {
	case "write_count", "write_cells", "replace_first", "pass_whole", "pass_sibling", "pass_cells", "copy_pointer", "grow_items", "pass_items":
		return !place.read_only
	case "copy_same_option", "second_view":
		return take != .Copy
	case "store_through_same", "read_through_same", "copy_same", "copy_other":
		return take != .Binding
	case "replace_head":
		return take != .Binding && !place.read_only
	}
	return true
}

@(private = "file")
Matrix_Case :: struct {
	use:        Matrix_Use,
	shape:      Matrix_Shape,
	later:      bool,
	first_line: int,
	last_line:  int,
}

@(private = "file")
matrix_expand :: proc(text: string, place: Matrix_Place) -> string {
	out := text
	out, _ = strings.replace_all(out, "$H", fmt.tprintf("%s.head", place.base), context.temp_allocator)
	out, _ = strings.replace_all(out, "$T", fmt.tprintf("%s.tail", place.base), context.temp_allocator)
	out, _ = strings.replace_all(out, "$F", fmt.tprintf("%s.first", place.base), context.temp_allocator)
	out, _ = strings.replace_all(out, "$B", place.base, context.temp_allocator)
	out, _ = strings.replace_all(out, "$P", place.pointer, context.temp_allocator)
	out, _ = strings.replace_all(out, "$O", place.other, context.temp_allocator)
	return out
}

// One program holding every case of one place form and way of taking the
// carrier, each in its own procedure.
@(private = "file")
matrix_program :: proc(place: Matrix_Place, take: Matrix_Take, cases: ^[dynamic]Matrix_Case) -> string {
	b := strings.builder_make(context.temp_allocator)
	lines := 0
	line :: proc(b: ^strings.Builder, lines: ^int, text: string) {
		strings.write_string(b, text)
		strings.write_byte(b, '\n')
		lines^ += strings.count(text, "\n") + 1
	}
	line(&b, &lines, "package main;")
	line(&b, &lines, "Node :: struct { value: int, next: Option(^mut Node) }")
	line(&b, &lines, "List :: struct { head: ^mut Node, tail: ^mut Node, count: int, first: Option(^mut Node), cells: [2]int, items: [dynamic]int }")
	line(&b, &lines, "sink :: proc(value: int) {}")
	line(&b, &lines, "cond :: proc() -> bool { return true; }")
	line(&b, &lines, "at :: proc() -> int { return 0; }")
	line(&b, &lines, "touch :: proc(list: ^mut List) { list^.head^.value += 1; }")
	line(&b, &lines, "look :: proc(list: ^List) -> int { return list^.head^.value; }")
	line(&b, &lines, "bump :: proc(n: ^mut int) { n^ += 1; }")
	line(&b, &lines, "grow :: proc(items: ^mut [dynamic]int) { items^.append(1); }")
	line(&b, &lines, "main :: proc() {}")

	// How the take opens and closes, and its first and later use.
	open, close, first, again: string
	switch take {
	case .Copy:
		open, first, again = fmt.tprintf("node := %s.head;", place.base), "node^.value = 0;", "node^.value = 1;"
	case .Binding:
		open, close = fmt.tprintf("switch (%s.first) {{\n\tcase .some(node):", place.base), "case .none:\n\t}"
		first, again = "node^.value = 0;", "node^.value = 1;"
	case .Borrow:
		open, first, again = fmt.tprintf("taken := &%s.count;", place.base), "sink(taken^);", "sink(taken^);"
	case .Borrow_Mut:
		open, first, again = fmt.tprintf("taken := &mut %s.count;", place.base), "taken^ = 0;", "taken^ = 1;"
	case .Slice:
		open, first, again = fmt.tprintf("taken := %s.cells[:];", place.base), "sink(taken[0]);", "sink(taken[0]);"
	case .Slice_Mut:
		open, first, again = fmt.tprintf("taken := %s.cells[mut :];", place.base), "taken[0] = 0;", "taken[0] = 1;"
	case .Foreach:
		open, close = fmt.tprintf("foreach (item in %s.cells) {{", place.base), "}"
		first, again = "sink(item);", "sink(item);"
	case .Foreach_Mut:
		open, close = fmt.tprintf("foreach (&mut item in %s.cells) {{", place.base), "}"
		first, again = "item = 0;", "item = 1;"
	case .Slice_Items:
		open, first, again = fmt.tprintf("taken := %s.items[:];", place.base), "sink(taken[0]);", "sink(taken[0]);"
	case .Foreach_Items:
		open, close = fmt.tprintf("foreach (item in %s.items) {{", place.base), "}"
		first, again = "sink(item);", "sink(item);"
	}

	for use in MATRIX_USES {
		for shape in Matrix_Shape {
			if !matrix_applies(place, take, use, shape) {
				continue
			}
			for later in ([2]bool{false, true}) {
				entry := Matrix_Case{use = use, shape = shape, later = later, first_line = lines + 1}
				before, after := matrix_expand(use.before, place), matrix_expand(use.after, place)
				later_use := later ? again : ""
				line(&b, &lines, fmt.tprintf("case_%d :: proc(%s) {{", len(cases), place.params))
				if place.setup != "" {
					line(&b, &lines, fmt.tprintf("\t%s", place.setup))
				}
				if shape == .Loop_Whole {
					line(&b, &lines, "\tfor (round := 0; round < 2; round += 1) {")
				}
				line(&b, &lines, fmt.tprintf("\t%s", open))
				line(&b, &lines, fmt.tprintf("\t%s", first))
				switch shape {
				case .Straight, .Loop_Whole:
					line(&b, &lines, fmt.tprintf("\t%s", before))
					line(&b, &lines, fmt.tprintf("\t%s", later_use))
					line(&b, &lines, fmt.tprintf("\t%s", after))
				case .Branch:
					line(&b, &lines, fmt.tprintf("\tif (cond()) {{ %s }} else {{ sink(0); }}", before))
					line(&b, &lines, fmt.tprintf("\t%s", later_use))
				case .Branch_Later:
					line(&b, &lines, fmt.tprintf("\t%s", before))
					line(&b, &lines, fmt.tprintf("\tif (cond()) {{ %s }}", later_use))
					line(&b, &lines, fmt.tprintf("\t%s", after))
				case .Loop_Carried:
					line(&b, &lines, "\tfor (step := 0; step < 2; step += 1) {")
					line(&b, &lines, fmt.tprintf("\t%s", later_use))
					line(&b, &lines, fmt.tprintf("\t%s", before))
					line(&b, &lines, "\t}")
				case .Leave_Return:
					line(&b, &lines, fmt.tprintf("\tif (cond()) {{ %s return; }}", before))
					line(&b, &lines, fmt.tprintf("\t%s", later_use))
				case .Break_Traversal:
					line(&b, &lines, fmt.tprintf("\tif (cond()) {{ %s break; }}", before))
					line(&b, &lines, fmt.tprintf("\t%s", later_use))
				}
				if close != "" {
					line(&b, &lines, fmt.tprintf("\t%s", close))
				}
				if shape == .Loop_Whole {
					line(&b, &lines, "\t}")
				}
				line(&b, &lines, "}")
				entry.last_line = lines
				append(cases, entry)
			}
		}
	}
	return strings.to_string(b)
}

// The lines of `stderr` that an `error[Lxxxx]` diagnostic is reported at,
// with its code.
@(private)
Matrix_Error :: struct {
	code: string,
	line: int,
}

@(private)
matrix_errors :: proc(stderr: string) -> []Matrix_Error {
	out := make([dynamic]Matrix_Error, context.temp_allocator)
	pending := -1
	for text in strings.split_lines(stderr, context.temp_allocator) {
		trimmed := strings.trim_space(text)
		if strings.has_prefix(trimmed, "error[") {
			code := trimmed[len("error["):]
			if end := strings.index_byte(code, ']'); end >= 0 {
				code = code[:end]
			}
			// Keep even an unlocated or malformed diagnostic: dropping it could
			// turn an internal compiler error into a passing positive case.
			append(&out, Matrix_Error{code = code})
			pending = len(out) - 1
			continue
		}
		if pending < 0 || !strings.has_prefix(trimmed, "-->") {
			continue
		}
		parts := strings.split(trimmed, ":", context.temp_allocator)
		if len(parts) >= 3 {
			if at, ok := strconv.parse_int(parts[len(parts) - 2]); ok {
				out[pending].line = at
			}
		}
		pending = -1
	}
	return out[:]
}

@(private)
matrix_exit_matches_diagnostics :: proc(state: os.Process_State, errors: []Matrix_Error) -> bool {
	return state.exited && state.exit_code == (len(errors) == 0 ? 0 : 1)
}

@(test)
matrix_results_preserve_compiler_failures :: proc(t: ^testing.T) {
	errors := matrix_errors(`error[L0641]: conflict
  --> C:\work\case.loke:12:3
error[L0405]: internal error without a location
error[L0300]: bad location
  --> case.loke:no-line:1
error[malformed
`)
	testing.expect(t, len(errors) == 4)
	if len(errors) != 4 {
		return
	}
	testing.expect(t, errors[0] == Matrix_Error{"L0641", 12})
	testing.expect(t, errors[1] == Matrix_Error{"L0405", 0})
	testing.expect(t, errors[2] == Matrix_Error{"L0300", 0})
	testing.expect(t, errors[3] == Matrix_Error{"malformed", 0})
	testing.expect(t, matrix_exit_matches_diagnostics({exited = true, exit_code = 0}, nil))
	testing.expect(t, matrix_exit_matches_diagnostics({exited = true, exit_code = 1}, errors))
	testing.expect(t, !matrix_exit_matches_diagnostics({exited = true, exit_code = 99}, nil))
	testing.expect(t, !matrix_exit_matches_diagnostics({exited = true, exit_code = 99}, errors))
	testing.expect(t, !matrix_exit_matches_diagnostics({exited = true, exit_code = 1}, nil))
	testing.expect(t, !matrix_exit_matches_diagnostics({exited = true, exit_code = 0}, errors))
	testing.expect(t, !matrix_exit_matches_diagnostics({}, nil))
}

@(test)
borrow_matrix :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	os.make_directory(MATRIX_DIR)
	Program :: struct {
		place: Matrix_Place,
		take:  Matrix_Take,
		cases: [dynamic]Matrix_Case,
	}
	programs := make([dynamic]Program, context.temp_allocator)
	jobs := make([dynamic]Exec, context.temp_allocator)
	for place in MATRIX_PLACES {
		for take in Matrix_Take {
			program := Program{place = place, take = take, cases = make([dynamic]Matrix_Case, context.temp_allocator)}
			source := matrix_program(place, take, &program.cases)
			path := fmt.tprintf("%s/%s_%v.loke", MATRIX_DIR, place.name, take)
			if !testing.expectf(t, os.write_entire_file(path, transmute([]byte)source) == nil, "%s: cannot write", path) {
				continue
			}
			append(&programs, program)
			command := make([]string, 5, context.temp_allocator)
			command[0], command[1], command[2] = compiler_path(), path, "-emit-ll"
			command[3], command[4] = "-o", fmt.tprintf("%s/%s_%v.exe", MATRIX_DIR, place.name, take)
			append(&jobs, Exec{command = command})
		}
	}
	exec_all(jobs[:])
	for program, index in programs {
		job := jobs[index]
		path := job.command[1]
		if !testing.expectf(t, job.err == nil, "%s: cannot run lokec: %v", path, job.err) {
			continue
		}
		errors := matrix_errors(string(job.stderr))
		testing.expectf(t, matrix_exit_matches_diagnostics(job.state, errors), "%s: unexpected compiler exit %d:\n%s", path, job.state.exit_code, string(job.stderr))
		for entry in program.cases {
			expected := matrix_expected(program.place, program.take, entry.use, entry.shape, entry.later)
			code := ""
			for e in errors {
				if e.line >= entry.first_line && e.line <= entry.last_line {
					code = e.code
					break
				}
			}
			testing.expectf(
				t, code == expected,
				"%s (lines %d-%d): %v of a carrier from %s, then %s (%v)%s: expected %s, got %s",
				path, entry.first_line, entry.last_line, program.take, program.place.name, entry.use.name,
				entry.shape, entry.later ? " and a later use" : "", expected if expected != "" else "no error",
				code if code != "" else "no error",
			)
		}
		// An error outside every case is a mistake in the generated program.
		for e in errors {
			expected := ""
			for entry in program.cases {
				if e.line >= entry.first_line && e.line <= entry.last_line {
					expected = matrix_expected(program.place, program.take, entry.use, entry.shape, entry.later)
					break
				}
			}
			testing.expectf(t, expected != "" && e.code == expected, "%s:%d: unexpected %s:\n%s", path, e.line, e.code, string(job.stderr))
		}
	}
}

// How a call takes its mutable loan of the place: as the `inout` receiver of a
// method of the `List`, as an `inout` argument, as a mutable pointer to it,
// which is `&mut place` or an existing carrier as the place form has it
// (`Matrix_Place.pointer`), as an `inout` argument written after the other
// arguments, or as the receiver of `append` on its `items` alone. The last three insert
// a row of its `rows`, which owns storage: into `rows` by `append` and by `insert`, and
// into an array of the case's own, which lends nothing of the place.
@(private = "file")
Reserved_Lend :: enum { Receiver, Inout, Pointer, Inout_Last, Items_Receiver, Rows_Append, Rows_Insert, Own_Append }

@(private = "file")
ROWS_LENDS :: bit_set[Reserved_Lend]{.Rows_Append, .Rows_Insert, .Own_Append}

// What an argument evaluated after the lending one does. `count` is the `int`
// the call is given and `seen` the `^int`, which stays borrowed through the
// call; "" for `seen` borrows a local of the case's own. `$B` and `$P` stand
// for the `List` and a pointer to it, and `$O` for another element of a view.
@(private = "file")
Reserved_Later :: struct {
	name, count, seen: string,
}

@(private = "file")
RESERVED_LATERS := [?]Reserved_Later {
	{"nothing", "1", ""},
	{"read_count", "$B.count", ""},
	{"read_cells", "$B.cells[1]", ""},
	{"read_len", "$B.items.len()", ""},
	{"read_head", "$B.head^.value", ""},
	{"read_by_call", "look($P)", ""},
	{"read_other", "$O.count", ""},
	{"write_count", "bump_get(&mut $B.count)", ""},
	{"write_items", "grow_get(&mut $B.items)", ""},
	{"write_whole", "touch_get($P)", ""},
	{"hand_count", "1", "&$B.count"},
	{"spread_items", "..$B.items[:]", ""},
}

// What is evaluated after the row an insertion copies: `count` is an `int`.
@(private = "file")
ROWS_LATERS := [?]Reserved_Later {
	{"nothing", "0", ""},
	{"read_rows", "$B.rows.len()", ""},
	{"write_count", "bump_get(&mut $B.count)", ""},
	{"write_rows", "wipe_get(&mut $B.rows)", ""},
	{"write_whole", "touch_get($P)", ""},
	{"spread_rows", "..$B.rows[:]", ""},
}

// The rules, for a mutable loan an argument takes for its call (design.md
// "Weakening and reborrows"): it is reserved while the arguments after it are
// evaluated, when its place may be read but not written or borrowed mutably,
// and becomes mutable when the call starts, when it conflicts with whatever is
// still in use. So a read in a later argument is legal, however it is made; a
// write of the place, or of what it is part of, is not; and neither is a
// borrow of it that a later argument hands to the call, which is in use
// through the call. A write beside the place is legal: `count` is beside
// `items`. A loan taken by the last argument reserves nothing, so only a
// borrow handed to the call conflicts with it.
// An insertion copies the row it is given when the call starts (design.md "Container
// insertion"), so until then the row's place is only read, wherever it is inserted, and
// from then on it is no longer borrowed, so it may be in the receiver.
// The code the rejection is reported with, or "" when the case is legal: of a
// local, a write while it is reserved is an access that conflicts with its
// loan, and a receiver's start invalidates what is borrowed of it, where an
// argument's writes it; through a pointer, a reborrow of the pointer is what
// conflicts.
@(private = "file")
reserved_expected :: proc(place: Matrix_Place, lend: Reserved_Lend, later: Reserved_Later) -> string {
	local := place.name == "local"
	at_start := "L0641"
	if local {
		at_start = lend in (bit_set[Reserved_Lend]{.Receiver, .Items_Receiver, .Rows_Append}) ? "L0512" : "L0511"
	}
	while_reserved := local ? "L0511" : "L0641"
	switch later.name {
	case "hand_count", "spread_items":
		return at_start
	case "spread_rows":
		return lend == .Own_Append ? "" : at_start
	case "write_count":
		return lend == .Inout_Last || lend == .Items_Receiver || lend in ROWS_LENDS ? "" : while_reserved
	case "write_items", "write_whole", "write_rows":
		return lend == .Inout_Last ? "" : while_reserved
	}
	return ""
}

// Only `append` takes a spread, and it takes no `seen`. A read-only place lends
// nothing mutably, and only a view has another element.
@(private = "file")
reserved_applies :: proc(place: Matrix_Place, lend: Reserved_Lend, later: Reserved_Later) -> bool {
	if place.read_only {
		return false
	}
	switch later.name {
	case "spread_items":
		return lend == .Items_Receiver
	case "spread_rows":
		return lend != .Rows_Insert
	case "hand_count":
		return lend != .Items_Receiver
	case "read_other":
		return place.other != ""
	}
	return true
}

@(private = "file")
Reserved_Case :: struct {
	later:      Reserved_Later,
	looped:     bool,
	first_line: int,
	last_line:  int,
}

// One program holding every case of one place form and way of lending, each in
// its own procedure, once in straight-line code and once in a loop, where the
// loan of one iteration must not reach the next.
@(private = "file")
reserved_program :: proc(place: Matrix_Place, lend: Reserved_Lend, cases: ^[dynamic]Reserved_Case) -> string {
	b := strings.builder_make(context.temp_allocator)
	lines := 0
	line :: proc(b: ^strings.Builder, lines: ^int, text: string) {
		strings.write_string(b, text)
		strings.write_byte(b, '\n')
		lines^ += strings.count(text, "\n") + 1
	}
	line(&b, &lines, "package main;")
	line(&b, &lines, "Node :: struct { value: int, next: Option(^mut Node) }")
	line(&b, &lines, "List :: struct { head: ^mut Node, tail: ^mut Node, count: int, first: Option(^mut Node), cells: [2]int, items: [dynamic]int, rows: [dynamic][dynamic]int }")
	line(&b, &lines, "impl List { add_count :: proc(self: inout, n: int, seen: ^int) { self.count += n + seen^; } }")
	line(&b, &lines, "cond :: proc() -> bool { return true; }")
	line(&b, &lines, "at :: proc() -> int { return 0; }")
	line(&b, &lines, "put_count :: proc(list: inout List, n: int, seen: ^int) { list.count += n + seen^; }")
	line(&b, &lines, "poke_count :: proc(list: ^mut List, n: int, seen: ^int) { list^.count += n + seen^; }")
	line(&b, &lines, "count_last :: proc(n: int, seen: ^int, list: inout List) { list.count += n + seen^; }")
	line(&b, &lines, "look :: proc(list: ^List) -> int { return list^.head^.value; }")
	line(&b, &lines, "bump_get :: proc(n: ^mut int) -> int { n^ += 1; return n^; }")
	line(&b, &lines, "touch_get :: proc(list: ^mut List) -> int { list^.count += 1; return list^.count; }")
	line(&b, &lines, "grow_get :: proc(items: ^mut [dynamic]int) -> int { items^.append(1); return items^.len(); }")
	line(&b, &lines, "wipe_get :: proc(rows: ^mut [dynamic][dynamic]int) -> int { rows^.clear(); return 0; }")
	line(&b, &lines, "row_of :: proc(n: int) -> [dynamic]int { return {n}; }")
	line(&b, &lines, "main :: proc() {}")

	for later in (lend in ROWS_LENDS ? ROWS_LATERS[:] : RESERVED_LATERS[:]) {
		if !reserved_applies(place, lend, later) {
			continue
		}
		count := matrix_expand(later.count, place)
		seen := later.seen != "" ? matrix_expand(later.seen, place) : "&spare"
		call: string
		switch lend {
		case .Receiver:       call = fmt.tprintf("%s.add_count(%s, %s);", place.base, count, seen)
		case .Inout:          call = fmt.tprintf("put_count(inout %s, %s, %s);", place.base, count, seen)
		case .Pointer:        call = fmt.tprintf("poke_count(%s, %s, %s);", place.pointer, count, seen)
		case .Inout_Last:     call = fmt.tprintf("count_last(%s, %s, inout %s);", count, seen, place.base)
		case .Items_Receiver: call = fmt.tprintf("%s.items.append(%s);", place.base, count)
		case .Rows_Insert:    call = fmt.tprintf("%s.rows.insert(elem = %s.rows[0], index = %s);", place.base, place.base, count)
		case .Rows_Append, .Own_Append:
			into := lend == .Own_Append ? "own" : fmt.tprintf("%s.rows", place.base)
			if later.name == "spread_rows" {
				call = fmt.tprintf("%s.append(%s);", into, count)
			} else {
				call = fmt.tprintf("%s.append(%s.rows[0], row_of(%s));", into, place.base, count)
			}
		}
		for looped in ([2]bool{false, true}) {
			entry := Reserved_Case{later = later, looped = looped, first_line = lines + 1}
			line(&b, &lines, fmt.tprintf("case_%d :: proc(%s) {{", len(cases), place.params))
			if place.setup != "" {
				line(&b, &lines, fmt.tprintf("\t%s", place.setup))
			}
			line(&b, &lines, "\tspare := 0;")
			if lend == .Own_Append {
				line(&b, &lines, "\town: [dynamic][dynamic]int = {};")
			}
			if looped {
				line(&b, &lines, fmt.tprintf("\tfor (round := 0; round < 2; round += 1) {{ %s }}", call))
			} else {
				line(&b, &lines, fmt.tprintf("\t%s", call))
			}
			line(&b, &lines, "}")
			entry.last_line = lines
			append(cases, entry)
		}
	}
	return strings.to_string(b)
}

@(test)
reserved_matrix :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	os.make_directory(MATRIX_DIR)
	Program :: struct {
		place: Matrix_Place,
		lend:  Reserved_Lend,
		cases: [dynamic]Reserved_Case,
	}
	programs := make([dynamic]Program, context.temp_allocator)
	jobs := make([dynamic]Exec, context.temp_allocator)
	for place in MATRIX_PLACES {
		for lend in Reserved_Lend {
			program := Program{place = place, lend = lend, cases = make([dynamic]Reserved_Case, context.temp_allocator)}
			source := reserved_program(place, lend, &program.cases)
			if len(program.cases) == 0 {
				continue
			}
			path := fmt.tprintf("%s/reserved_%s_%v.loke", MATRIX_DIR, place.name, lend)
			if !testing.expectf(t, os.write_entire_file(path, transmute([]byte)source) == nil, "%s: cannot write", path) {
				continue
			}
			append(&programs, program)
			command := make([]string, 5, context.temp_allocator)
			command[0], command[1], command[2] = compiler_path(), path, "-emit-ll"
			command[3], command[4] = "-o", fmt.tprintf("%s/reserved_%s_%v.exe", MATRIX_DIR, place.name, lend)
			append(&jobs, Exec{command = command})
		}
	}
	exec_all(jobs[:])
	for program, index in programs {
		job := jobs[index]
		path := job.command[1]
		if !testing.expectf(t, job.err == nil, "%s: cannot run lokec: %v", path, job.err) {
			continue
		}
		errors := matrix_errors(string(job.stderr))
		testing.expectf(t, matrix_exit_matches_diagnostics(job.state, errors), "%s: unexpected compiler exit %d:\n%s", path, job.state.exit_code, string(job.stderr))
		for entry in program.cases {
			expected := reserved_expected(program.place, program.lend, entry.later)
			code := ""
			for e in errors {
				if e.line >= entry.first_line && e.line <= entry.last_line {
					code = e.code
					break
				}
			}
			testing.expectf(
				t, code == expected,
				"%s (lines %d-%d): %v of %s, then %s%s: expected %s, got %s",
				path, entry.first_line, entry.last_line, program.lend, program.place.name, entry.later.name,
				entry.looped ? " in a loop" : "", expected if expected != "" else "no error",
				code if code != "" else "no error",
			)
		}
		// An error outside every case is a mistake in the generated program.
		for e in errors {
			expected := ""
			for entry in program.cases {
				if e.line >= entry.first_line && e.line <= entry.last_line {
					expected = reserved_expected(program.place, program.lend, entry.later)
					break
				}
			}
			testing.expectf(t, expected != "" && e.code == expected, "%s:%d: unexpected %s:\n%s", path, e.line, e.code, string(job.stderr))
		}
	}
}
