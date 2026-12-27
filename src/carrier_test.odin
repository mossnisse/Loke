// Carrier shapes: the structural queries on the type graph, and the provenance
// precision they promise to programs.
package lokec

import "core:strings"
import "core:testing"

named_type :: proc(t: ^testing.T, p: ^Checked, name: string) -> Type_Id {
	for item in p.f.items {
		d, ok := item.(^Decl)
		if !ok || len(d.symbols) == 0 {
			continue
		}
		sym := symbol_of(&p.c, d.symbols[0])
		if sym != nil && sym.kind == .Type && identifier_text(&p.c, sym.name) == name {
			return sym.type
		}
	}
	testing.expectf(t, false, "test type `%s` was not found", name)
	return INVALID_TYPE
}

@(test)
record_fields_are_distinct_paths :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
Pair :: struct { left: []int, count: int, right: ^mut int }
main :: proc() { }`)

	shape := carrier_shape(&p.c, named_type(t, &p, "Pair"))
	if !testing.expectf(t, len(shape) == 2, "expected two carrier fields, got %d", len(shape)) { return }
	has_left, has_right := false, false
	for path in shape {
		if !testing.expect(t, len(path.steps) == 1, "a field path should be one step") { continue }
		switch path.steps[0].lo {
		case 0:
			has_left = true
			testing.expect(t, !path.mutable, "a read-only slice field reported a mutable capability")
		case 2:
			has_right = true
			testing.expect(t, path.mutable, "a `^mut` field reported an immutable capability")
		}
	}
	testing.expect(t, has_left && has_right, "the carrier fields are not at their own field indices")
}

@(test)
a_scalar_cycle_terminates_without_paths :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
Chain :: struct { rest: [dynamic]Chain, value: int }
main :: proc() { }`)

	chain := named_type(t, &p, "Chain")
	testing.expect(t, !type_carries_borrow(&p.c, chain).any, "a cycle of scalars invented a carrier")
	testing.expect(t, len(carrier_shape(&p.c, chain)) == 0, "a cycle of scalars invented a path")
}

// design.md "Minimum provenance precision": a dynamic array's first elements are
// told apart, and every later one shares a path, while the shape keeps to its
// width; past that, it keeps the one path per dynamic array it had before.
@(test)
a_dynamic_arrays_first_elements_are_distinct_paths :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
Links :: struct { items: [dynamic]^int }
Seven :: struct { a, b, c, d, e, f, g: ^int }
Eight :: struct { a, b, c, d, e, f, g, h: ^int }
Sevens :: struct { items: [dynamic]Seven }
Eights :: struct { items: [dynamic]Eight }
Keyed :: struct { entries: map[string][dynamic]^int }
main :: proc() {}`)
	testing.expect(t, p.c.error_count == 0, "boundary types should check")
	links := carrier_shape(&p.c, named_type(t, &p, "Links"))
	testing.expect(t, len(links) == CARRIER_ARRAY_ELEMENTS + 1, "each first element and the rest are a path")
	for path, index in links {
		testing.expect(t, path.precision == {}, "a path of its own reported precision loss")
		step := path.steps[1]
		testing.expect(t, step.kind == .Range && step.lo == i64(index) && step.shifts, "an element's path names its index")
	}
	last := links[CARRIER_ARRAY_ELEMENTS].steps[1]
	testing.expect(t, last.hi == max(i64), "the last path stands for every later element")
	testing.expect(t, len(carrier_shape(&p.c, named_type(t, &p, "Sevens"))) == 7 * (CARRIER_ARRAY_ELEMENTS + 1), "63 paths must remain independent")
	eights := carrier_shape(&p.c, named_type(t, &p, "Eights"))
	testing.expect(t, len(eights) == 8, "past the width each field keeps its one path")
	for path in eights {
		testing.expect(t, !path.truncated && path.steps[1].kind == .Wild && .Array_Elements in path.precision, "the merge must explain itself")
	}
	// The map's keys are decided before its dynamic arrays are told apart.
	keyed := carrier_shape(&p.c, named_type(t, &p, "Keyed"))
	testing.expect(t, len(keyed) == MAP_KEY_SLOTS * (CARRIER_ARRAY_ELEMENTS + 1), "a map of one-path values keeps its keys")
}

// Neither field order nor querying the recursive edge first may change the answer.
@(test)
a_recursive_shape_is_finite_and_order_independent :: proc(t: ^testing.T) {
	forward := `package main;
Node :: struct { children: [dynamic]Node, labels: []int }
main :: proc() { }`
	reversed := `package main;
Node :: struct { labels: []int, children: [dynamic]Node }
main :: proc() { }`

	shape_of_node :: proc(t: ^testing.T, text: string, inner_first: bool) -> (paths: int, reaches: bool) {
		p: Checked
		defer destroy_checked(&p)
		check_source(&p, text)
		node := named_type(t, &p, "Node")
		if inner_first {
			for field in type_of(&p.c, node).fields {
				if sym := symbol_of(&p.c, field); sym != nil {
					_ = carrier_shape(&p.c, sym.type)
					_ = type_carries_borrow(&p.c, sym.type)
				}
			}
		}
		return len(carrier_shape(&p.c, node)), type_carries_borrow(&p.c, node).any
	}

	a, a_reaches := shape_of_node(t, forward, false)
	b, b_reaches := shape_of_node(t, reversed, false)
	inner, inner_reaches := shape_of_node(t, forward, true)

	testing.expectf(t, a == b, "field order changed the shape: %d versus %d", a, b)
	testing.expectf(t, a == inner, "query order changed the shape: %d versus %d", a, inner)
	testing.expect(t, a_reaches && b_reaches && inner_reaches, "a recursive carrier was not reachable")
	testing.expectf(t, a == 3, "the recursive shape changed: %d paths", a)
}

@(test)
depth_beyond_the_limit_becomes_one_truncated_path :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
Five :: struct { view: ^mut int }
Four :: struct { inner: Five }
Three :: struct { inner: Four }
Two :: struct { inner: Three }
One :: struct { inner: Two }
main :: proc() { }`)

	// `Two` reaches its leaf exactly at the limit; `One` is one level deeper.
	deep := carrier_shape(&p.c, named_type(t, &p, "Two"))
	testing.expect(t, len(deep) == 1 && !deep[0].truncated, "a path at the limit was cut")

	over := carrier_shape(&p.c, named_type(t, &p, "One"))
	if !testing.expectf(t, len(over) == 1, "expected one path past the limit, got %d", len(over)) { return }
	testing.expect(t, over[0].truncated, "a path past the depth limit was not marked truncated")
	testing.expect(t, over[0].mutable, "a truncated path hid a mutable carrier below it")
	testing.expect(t, .Depth in over[0].precision, "depth cutoff lost its diagnostic reason")
	testing.expectf(
		t,
		len(over[0].steps) == CARRIER_DEPTH,
		"a truncated path should stop at the limit, got %d steps",
		len(over[0].steps),
	)
}

// A recursive union's entries would multiply up to the depth limit, and later code
// joins them pairwise.
@(test)
a_wide_region_shape_collapses_to_the_whole_value :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
Expr :: union { a: A, b: B, c: C }
A :: struct { x, y, z: [dynamic]Expr }
B :: struct { x, y, z: [dynamic]Expr }
C :: struct { x, y, z: [dynamic]Expr }
Narrow :: struct { x: [dynamic]int, y: ^int }
main :: proc() { }`)
	if !testing.expect(t, p.c.error_count == 0, "fixture should check") { report(&p.c); return }

	wide := region_field_shape(&p.c, named_type(t, &p, "Expr"), context.temp_allocator)
	if !testing.expectf(t, len(wide) == 1, "expected one entry, got %d", len(wide)) { return }
	testing.expect(t, len(wide[0].path) == 0 && !wide[0].own && !wide[0].handle, "the entry should stand for the whole managed value")

	narrow := region_field_shape(&p.c, named_type(t, &p, "Narrow"), context.temp_allocator)
	testing.expectf(t, len(narrow) > 1, "a narrow record lost its fields: %d", len(narrow))
}

@(test)
map_keys_and_values_are_separate_paths :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
Held :: struct { view: []int }
Table :: struct { entries: map[^int]Held }
main :: proc() { }`)
	if !testing.expect(t, p.c.error_count == 0, "map fixture should check") { report(&p.c); return }

	// One key and one value path per constant-key entry.
	shape := carrier_shape(&p.c, named_type(t, &p, "Table"))
	if !testing.expectf(t, len(shape) == 2 * MAP_KEY_SLOTS, "expected a key and a value path per entry, got %d", len(shape)) {
		return
	}
	seen := make(map[[2]i64]bool, 2 * MAP_KEY_SLOTS, context.temp_allocator)
	for path in shape {
		steps := path.steps
		// `entries`, then the entry, then the key or value side.
		if !testing.expectf(t, len(steps) >= 3, "a map path is missing its entry steps: %d", len(steps)) { continue }
		entry, side := steps[1], steps[2]
		testing.expect(t, side.kind == .Field, "a map path does not separate key from value")
		testing.expect(t, entry.kind == .Range, "a keyed map entry is not a constant range")
		slot := [2]i64{entry.lo, side.lo}
		testing.expect(t, !seen[slot], "two paths share one entry side")
		seen[slot] = true
	}
}

@(test)
a_wide_map_value_keeps_one_entry :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
Wide :: struct { a: []int, b: []int, c: []int }
Table :: struct { entries: map[string]Wide }
main :: proc() { }`)

	// Wider than MAP_KEY_PATH_LIMIT, so one wildcard entry instead of per-key copies.
	shape := carrier_shape(&p.c, named_type(t, &p, "Table"))
	if !testing.expectf(t, len(shape) == 3, "expected one path per field, got %d", len(shape)) { return }
	for path in shape {
		if !testing.expect(t, len(path.steps) >= 3, "a map path is missing its entry steps") { continue }
		testing.expect(t, path.steps[len(path.steps) - 3].kind == .Wild, "a wide map value was given keyed entries")
		testing.expect(t, .Map_Width in path.precision, "map width cutoff lost its diagnostic reason")
	}
}

// Maps whose values reach each other are decided together, whichever is asked
// first.
@(test)
recursive_map_keys_do_not_depend_on_query_order :: proc(t: ^testing.T) {
	keyed :: proc(t: ^testing.T, a_first: bool) -> (of_a, of_b: bool) {
		p: Checked
		defer destroy_checked(&p)
		check_source(&p, `package main;
A :: struct { p: ^int, next: map[int]B }
B :: struct { next: map[int]A }
main :: proc() { }`)
		if !testing.expect(t, p.c.error_count == 0, "fixture should check") { report(&p.c); return }
		next_of :: proc(p: ^Checked, record: Type_Id) -> Type_Id {
			fields := type_of(&p.c, record).fields
			return symbol_of(&p.c, fields[len(fields) - 1]).type
		}
		map_of_a := next_of(&p, named_type(t, &p, "B"))
		map_of_b := next_of(&p, named_type(t, &p, "A"))
		if a_first {
			of_a = map_shape_is_keyed(&p.c, map_of_a)
			of_b = map_shape_is_keyed(&p.c, map_of_b)
		} else {
			of_b = map_shape_is_keyed(&p.c, map_of_b)
			of_a = map_shape_is_keyed(&p.c, map_of_a)
		}
		return
	}
	a_first_a, a_first_b := keyed(t, true)
	b_first_a, b_first_b := keyed(t, false)
	testing.expectf(
		t, a_first_a == b_first_a && a_first_b == b_first_b,
		"asking map[int]A first answered (%v, %v), asking map[int]B first (%v, %v)", a_first_a, a_first_b, b_first_a, b_first_b,
	)
}

// design.md "Retaining a borrow": an atomic operation stores through a
// read-only carrier, also one below the depth budget.
@(test)
a_synchronized_destination_survives_truncation :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
Cell :: struct { @(synchronized) value: ^int }
Near :: struct { cell: ^Cell }
Wrap1 :: struct { inner: Near }
Wrap2 :: struct { inner: Wrap1 }
Wrap3 :: struct { inner: Wrap2 }
Far :: struct { inner: Wrap3 }
main :: proc() { }`)
	if !testing.expect(t, p.c.error_count == 0, "fixture should check") { report(&p.c); return }
	far := named_type(t, &p, "Far")
	shape := carrier_shape(&p.c, far)
	testing.expect(t, len(shape) == 1 && shape[0].truncated, "the fixture should cut its path at the depth budget")
	testing.expect(t, prov_type_reaches_destination(&p.c, named_type(t, &p, "Near")), "a read-only pointer to a synchronized field is a destination")
	testing.expect(t, prov_type_reaches_destination(&p.c, far), "a cut path hid a synchronized destination")
}

@(test)
minimum_carrier_precision_boundaries :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
Eight :: struct { values: [8][]int }
Nine :: struct { values: [9][]int }
SixtyFour :: struct { values: [8][8][]int }
SixtyFive :: struct { first: SixtyFour, last: []int }
Pair :: struct { first, second: []int }
MapPairs :: struct { entries: map[int]Pair }
Leaf :: struct { value: []int }
Two :: struct { value: Leaf }
Three :: struct { value: Two }
Four :: struct { value: Three }
main :: proc() {}`)
	testing.expect(t, p.c.error_count == 0, "boundary types should check")
	eight := carrier_shape(&p.c, named_type(t, &p, "Eight"))
	testing.expect(t, len(eight) == 8, "eight elements must remain independent")
	for path in eight { testing.expect(t, path.precision == {}, "exact array reported precision loss") }
	nine := carrier_shape(&p.c, named_type(t, &p, "Nine"))
	testing.expect(t, len(nine) == 1 && .Array_Elements in nine[0].precision, "nine elements must explain their merge")
	full := carrier_shape(&p.c, named_type(t, &p, "SixtyFour"))
	testing.expect(t, len(full) == 64, "64 paths must remain independent")
	for path in full { testing.expect(t, path.precision == {}, "exact width reported precision loss") }
	over := carrier_shape(&p.c, named_type(t, &p, "SixtyFive"))
	testing.expect(t, len(over) == 1 && .Width in over[0].precision, "65 paths must explain their merge")
	pairs := carrier_shape(&p.c, named_type(t, &p, "MapPairs"))
	testing.expect(t, len(pairs) == 8, "two-path map entries must distinguish four keys")
	for path in pairs { testing.expect(t, path.precision == {}, "two-path map entry reported precision loss") }
	deep := carrier_shape(&p.c, named_type(t, &p, "Four"))
	testing.expect(t, len(deep) == 1 && len(deep[0].steps) == 4 && deep[0].precision == {}, "four projection steps must stay precise")
}

@(test)
precision_explanations_follow_values_and_overwrites :: proc(t: ^testing.T) {
	cases := []struct { body: string, note: string } {
		{`bad :: proc(input: []int) -> []int {
    local := [1]int{2};
    large: [9][]int = {}; large[8] = local[:];
    return local[:];
}`, ""},
		{`bad :: proc(input: []int) -> []int {
    local := [1]int{2};
    large: [9][]int = {}; large[0] = input; large[8] = local[:];
    view := large[0];
    view = local[:];
    return view;
}`, ""},
		{`head :: proc(values: [9][]int) -> []int { return values[0]; }
forward :: proc(values: [9][]int) -> []int { f := head; return f(values); }
bad :: proc(input: []int) -> []int {
    local := [1]int{2};
    large: [9][]int = {}; large[0] = input; large[8] = local[:];
    return forward(large);
}`, "fixed arrays longer than 8 elements"},
		{`Holder :: struct { view: []int }
bad :: proc(input: []int) -> []int {
    local := [1]int{2};
    large: [9][]int = {}; large[0] = input; large[8] = local[:];
    holder := Holder{input};
    pointer := &mut holder;
    pointer^.view = large[0];
    return pointer^.view;
}`, "fixed arrays longer than 8 elements"},
		{`bad :: proc(input: []int, choose: bool) -> []int {
    local := [1]int{2};
    large: [9][]int = {}; large[0] = input; large[8] = local[:];
    view := input;
    if (choose) { view = large[0]; }
    return view;
}`, "fixed arrays longer than 8 elements"},
		{`bad :: proc(input: []int) -> []int {
    local := [1]int{2};
    values: map[int][]int = {};
    values[0] = input; values[1] = input; values[2] = input; values[3] = input;
    values[4] = local[:];
    return values[0];
}`, "only 4 constant map keys per procedure"},
		{`Wide :: struct { matrix: [8][8][]int, other: []int }
bad :: proc(input: []int) -> []int {
    local := [1]int{2};
    value: Wide = {}; value.matrix[0][0] = input; value.other = local[:];
    return value.matrix[0][0];
}`, "more than 64 carrier paths"},
		{`Leaf :: struct { wanted, other: []int }
Two :: struct { value: Leaf }
Three :: struct { value: Two }
Four :: struct { value: Three }
Five :: struct { value: Four }
bad :: proc(input: []int) -> []int {
    local := [1]int{2};
    value: Five = {};
    value.value.value.value.value.wanted = input;
    value.value.value.value.value.other = local[:];
    return value.value.value.value.value.wanted;
}`, "below 4 aggregate projection steps"},
	}
	for item, index in cases {
		p: Checked
		source := strings.concatenate({"package main;\n", item.body, "\nmain :: proc() {}"})
		defer delete(source)
		check_source(&p, source)
		defer destroy_checked(&p)
		if !testing.expectf(t, p.c.error_count == 0, "case %d did not type check: %v", index, p.c.diagnostics[:]) { continue }
		k := Checker{c = &p.c}
		analyze_program_provenance(&k)
		if !testing.expectf(t, p.c.error_count == 1, "case %d: expected one lifetime rejection, got %d", index, p.c.error_count) {
			continue
		}
		found := false
		for diagnostic in p.c.diagnostics {
			for note in diagnostic.notes {
				if strings.contains(note.message, "provenance precision") {
					testing.expectf(t, item.note != "", "case %d: an unrelated or overwritten value added a precision note", index)
					found ||= item.note != "" && strings.contains(note.message, item.note)
				}
			}
		}
		testing.expectf(t, found == (item.note != ""), "case %d: the affected value lost its precision explanation", index)
	}
}

@(test)
four_constant_map_keys_preserve_independence :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
read :: proc(input: []int) -> []int {
    local := [1]int{2};
    values: map[int][]int = {};
    values[0] = input; values[1] = input; values[2] = input; values[3] = local[:];
    return values[0];
}
main :: proc() {}`)
	k := Checker{c = &p.c}
	analyze_program_provenance(&k)
	testing.expectf(t, p.c.error_count == 0, "four constant keys lost independence: %v", p.c.diagnostics[:])
}

@(test)
union_alternatives_have_paths_of_their_own :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
Held :: struct { view: []int }
Other :: struct { target: ^mut int }
Choice :: union { held: Held, other: Other, plain: int }
main :: proc() { }`)

	shape := carrier_shape(&p.c, named_type(t, &p, "Choice"))
	testing.expectf(t, len(shape) == 2, "expected one path per carrying alternative, got %d", len(shape))
	for path, index in shape {
		testing.expect(t, len(path.steps) > 0 && same_step(path.steps[0], proj_field(index)), "an alternative is not at its own step")
	}
}

// design.md "Allocator regions and region provenance": a parameter's read, of what its
// argument names and at a load below, keeps the widest of what was merged, `Handles`
// over `Viewed` over `Owners` and `Handles_Alone`, which together are `Handles`. A read through a carrier decides only what a carrier's
// view left open, at either level, so one already of a handle still takes the handles
// its argument names or its carriers lead to (`region_read_through`).
@(test)
parameter_reads_merge_to_the_widest_and_only_views_are_decided :: proc(t: ^testing.T) {
	read_of :: proc(loaded: bool, reads: ..Region_Read) -> Region_Read {
		set: Region_Set
		for read in reads {
			one: Region_Set
			if loaded {
				region_add_loaded_param(&one, 3, read)
			} else {
				region_add_param(&one, 3, read)
			}
			region_merge(&set, one)
		}
		return param_read(loaded ? set.below : set.named, 3)
	}
	for loaded in ([]bool{false, true}) {
		testing.expect_value(t, read_of(loaded, .Owners, .Owners), Region_Read.Owners)
		testing.expect_value(t, read_of(loaded, .Owners, .Viewed), Region_Read.Viewed)
		testing.expect_value(t, read_of(loaded, .Viewed, .Handles), Region_Read.Handles)
		testing.expect_value(t, read_of(loaded, .Owners, .Handles), Region_Read.Handles)
		testing.expect_value(t, read_of(loaded, .Handles_Alone, .Handles_Alone), Region_Read.Handles_Alone)
		testing.expect_value(t, read_of(loaded, .Owners, .Handles_Alone), Region_Read.Handles)
	}
	unread: Region_Set
	region_add_param(&unread, 0)
	testing.expect_value(t, param_read(unread.named, 0), Region_Read.Handles)

	decided: Region_Set
	region_add_loaded_param(&decided, 0, .Handles)
	region_add_loaded_param(&decided, 1, .Viewed)
	region_add_loaded_param(&decided, 2, .Owners)
	region_add_param(&decided, 4, .Viewed)
	owners := decided
	region_read_through(&owners, .Owners)
	testing.expect_value(t, param_read(owners.below, 0), Region_Read.Handles)
	testing.expect_value(t, param_read(owners.below, 1), Region_Read.Owners)
	testing.expect_value(t, param_read(owners.below, 2), Region_Read.Owners)
	testing.expect_value(t, param_read(owners.named, 1), Region_Read.Owners)
	testing.expect_value(t, param_read(owners.named, 4), Region_Read.Owners)
	handles := decided
	region_read_through(&handles, .Handles)
	testing.expect_value(t, param_read(handles.below, 1), Region_Read.Handles)
	testing.expect_value(t, param_read(handles.named, 4), Region_Read.Handles)
	viewed := decided
	region_read_through(&viewed, .Viewed)
	testing.expect_value(t, param_read(viewed.below, 1), Region_Read.Viewed)
	testing.expect_value(t, param_read(viewed.named, 4), Region_Read.Viewed)

	// A contract whose read was of owners alone, at either level, does not admit one
	// that takes the handles too.
	for loaded in ([]bool{false, true}) {
		narrow, wide: Region_Set
		if loaded {
			region_add_loaded_param(&narrow, 0, .Owners)
			region_add_loaded_param(&wide, 0, .Viewed)
		} else {
			region_add_param(&narrow, 0, .Owners)
			region_add_param(&wide, 0, .Viewed)
		}
		testing.expect(t, region_params_within(narrow, wide), "a read of owners alone does not fit one that takes the handles too")
		testing.expect(t, !region_params_within(wide, narrow), "a read that takes the handles fits one of owners alone")
		alone: Region_Set
		region_add_param(&alone, 0, .Handles_Alone)
		testing.expect(t, !region_params_within(alone, narrow) && !region_params_within(narrow, alone), "a read of handles alone passes for one of owners alone, or that for it")
		region_remove_param(&wide, 0)
		testing.expect(t, wide == Region_Set{}, "removing a parameter leaves what it read behind")
	}
}
