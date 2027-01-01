package lokec

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

// A name's text may be temporary: a name outlives whatever buffer spelled it.
@(test)
interned_identifier_keeps_its_own_text :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	buffer := [?]u8{'a', 'b'}
	id := intern_identifier(&c, string(buffer[:]))
	buffer[0] = 'x'
	testing.expect(t, identifier_text(&c, id) == "ab", "the name's text changed with the caller's buffer")
	testing.expect(t, intern_identifier(&c, "ab") == id, "the name was not found under its own text")
	testing.expect(t, intern_identifier(&c, "xb") != id, "the name was found under the buffer's new text")
}

// Recursive errors keep recognizable instance names within a bounded width,
// and name the call that began the recursion last.
@(test)
recursive_generic_diagnostics_bound_instance_names :: proc(t: ^testing.T) {
	p: Checked
	check_source(&p, `package main;
deep :: proc(value: $T) -> int { return deep([1]T{value}); }
main :: proc() { _ = deep(1); }
`)
	defer destroy_checked(&p)
	if !testing.expect(t, p.c.error_count == 1) { report(&p.c); return }
	diagnostic := p.c.diagnostics[0]
	testing.expect_value(t, diagnostic.code, "L0436")
	testing.expect(t, strings.contains(diagnostic.message, "..."))
	testing.expect(t, len(diagnostic.message) < 200)
	frames := make([dynamic]string, context.temp_allocator)
	for note in diagnostic.notes {
		if strings.has_prefix(note.message, "while instantiating `") {
			append(&frames, note.message)
		}
	}
	if !testing.expect_value(t, len(frames), NOTED_INSTANTIATION_FRAMES) { return }
	for frame in frames[:len(frames) - 1] {
		testing.expect(t, len(frame) < 110 && strings.contains(frame, "..."))
	}
	testing.expect_value(t, frames[len(frames) - 1], "while instantiating `deep(int)`")
}

// Checks a `grow(levels, 1)` that makes 2^(levels + 1) - 1 instances, none more
// than `levels + 1` deep, with `spent` of the total already counted.
@(private = "file")
check_branching_generic :: proc(p: ^Checked, levels, spent: int) {
	parse_source(p, fmt.tprint(`package main;
WRAP :: 1 << 60; // Keeps the tag within an int.
grow :: proc($N: int, $P: int) -> int {
	when (N > 0) { return grow(N - 1, 2 * P % WRAP) + grow(N - 1, 2 * P % WRAP + 1); } else { return P; }
}
main :: proc() { _ = grow(`, levels, `, 1); }
`, sep = ""))
	p.c.instantiation_count = spent
	check_parsed(p)
}

// A large program holds more than 4096 instances.
@(test)
generic_instances_of_a_large_program_fit :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_branching_generic(&p, 12, 0)
	testing.expect_value(t, p.c.error_count, 0)
	testing.expect_value(t, p.c.instantiation_count, 8191 + BOOTSTRAP_INSTANCES)
}

// A recursion that branches without nesting deeply ends at the total, once.
@(test)
branching_generic_recursion_stops_at_the_total :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_branching_generic(&p, 40, MAX_INSTANTIATIONS - 100)
	if !testing.expect_value(t, p.c.error_count, 1) { report(&p.c); return }
	testing.expect_value(t, p.c.diagnostics[0].code, "L0436")
	testing.expect_value(t, p.c.instantiation_count, MAX_INSTANTIATIONS)
}

// One that nests past the depth does not then spend the whole total on the
// siblings of each frame it leaves.
@(test)
branching_generic_recursion_stops_after_the_depth :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_branching_generic(&p, 100, 0)
	if !testing.expect_value(t, p.c.error_count, 1) { report(&p.c); return }
	testing.expect_value(t, p.c.diagnostics[0].code, "L0436")
	testing.expect(t, len(p.c.instances) <= MAX_INSTANTIATION_DEPTH + INSTANTIATIONS_PAST_LIMIT + BOOTSTRAP_INSTANCES)
}

// The body of the file's `main :: proc() { ... }`.
@(private = "file")
main_body :: proc(f: ^File) -> ^Block {
	for item in f.items {
		if d, ok := item.(^Decl); ok && len(d.names) == 1 && d.names[0].text == "main" {
			if literal := decl_proc(d); literal != nil {
				return literal.body
			}
		}
	}
	return nil
}

// The bootstrap instantiates `Result(Unit, Allocator_Error)`.
BOOTSTRAP_INSTANCES :: 1

// Bootstraps direct checker entry points that bypass `compile_program`.
ensure_runtime_bootstrap :: proc(k: ^Checker) {
	if k.c.bootstrap_ready {
		return
	}
	init_semantic_stores(k.c)
	if _, seeded := k.c.collections["base"]; !seeded {
		// Test binaries need the working-directory fallback.
		root := install_component("base")
		if root == "" || !os.is_dir(strings.concatenate({root, "/runtime"}, context.temp_allocator)) {
			root = "base"
		}
		k.c.collections["base"] = strings.clone(root, k.c.semantic_allocator)
	}
	id, loaded := load_runtime_bootstrap(k.c)
	if !loaded {
		return
	}
	prepare_package(k, id)
}

// The single-package half of `compile_program`, without `when` discovery.
check_one_package :: proc(c: ^Compiler, pkg_id: Package_Id) {
	k := Checker{c = c}
	ensure_runtime_bootstrap(&k)
	rebuild_active_items(c, package_of(c, pkg_id))
	prepare_package(&k, pkg_id)
	check_package_bodies(&k, pkg_id)
	// Checking is complete here, as `finish_program_analysis` would find it.
	release_held_diagnostics(c)
}

// A single-file program, filled in place because packages keep `&f`.
Checked :: struct {
	c:      Compiler,
	f:      File,
	tokens: []Token,
	pkg:    Package_Id,
}

parse_source :: proc(p: ^Checked, source: string) {
	p.c = test_compiler(source)
	p.tokens = lex(&p.c, 0)
	p.f = parse(&p.c, 0, p.tokens)
}

check_parsed :: proc(p: ^Checked, name := "") {
	p.pkg = new_package(&p.c, name != "" ? name : p.f.package_name)
	add_package_file(&p.c, p.pkg, &p.f)
	check_one_package(&p.c, p.pkg)
}

check_source :: proc(p: ^Checked, source: string, name := "") {
	parse_source(p, source)
	check_parsed(p, name)
}

destroy_checked :: proc(p: ^Checked) {
	destroy_ast(&p.f)
	delete(p.tokens)
	destroy_compilation(&p.c)
}

// The `kind` symbol `name` in a checked program; a missing one fails `t`.
symbol_named :: proc(t: ^testing.T, p: ^Checked, name: string, kind: Symbol_Kind) -> Symbol_Id {
	for sym, index in p.c.symbols {
		if sym != nil && sym.kind == kind && identifier_text(&p.c, sym.name) == name {
			return Symbol_Id(index)
		}
	}
	testing.expectf(t, false, "`%s` was not found", name)
	return INVALID_SYMBOL
}

// A checked call of `procedure`, which takes nothing and returns an `int`, for
// evaluating it directly.
int_call_of :: proc(procedure: Symbol_Id) -> Expr_Call {
	call: Expr_Call
	call.type = TYPE_INT
	call.resolution = Resolution{kind = .Call, symbol = procedure}
	call.operation = Call_Procedure{}
	return call
}

test_compiler :: proc(text: string) -> Compiler {
	c: Compiler
	add_source(&c, "<test>", text)
	return c
}

// A directory's files are loaded by absolute path; a diagnostic still names
// them as the command line would, and a file outside the working directory by
// its whole path, both with `/`.
@(test)
diagnostics_show_paths_relative_to_the_working_directory :: proc(t: ^testing.T) {
	cwd, _ := os.get_working_directory(context.temp_allocator)
	inside := join_path({cwd, "stock", "report.loke"}, context.temp_allocator)
	testing.expect_value(t, display_path(inside), "stock/report.loke")
	// Only Windows separates with `\`; elsewhere it is a character of a name.
	testing.expect_value(t, display_path(`stock\report.loke`), "stock/report.loke" when ODIN_OS == .Windows else `stock\report.loke`)
	outside := join_path({path_dir(cwd, context.temp_allocator), "elsewhere", "x.loke"}, context.temp_allocator)
	testing.expect_value(t, display_path(outside), forward_slashes(outside))
	// A name that begins with two dots is no parent directory.
	testing.expect_value(t, display_path(join_path({cwd, "..input.loke"}, context.temp_allocator)), "..input.loke")
	testing.expect_value(t, display_path(join_path({cwd, "..stock", "x.loke"}, context.temp_allocator)), "..stock/x.loke")
}

// Names that differ by case are one directory on Windows only.
@(test)
a_path_is_below_a_directory_as_the_host_reads_names :: proc(t: ^testing.T) {
	relative, below := path_below("/work/Stock", "/work/stock/x.loke")
	testing.expect_value(t, below, PATHS_FOLD_CASE)
	relative, below = path_below("/work/stock/", "/work/other/../stock/x.loke")
	testing.expect(t, below)
	testing.expect_value(t, relative, "x.loke")
	relative, below = path_below("/", "/x.loke")
	testing.expect(t, below)
	testing.expect_value(t, relative, "x.loke")
}

when ODIN_OS == .Windows {
	// `C:` is the directory that drive is at, and not its root, and a separator alone is the
	// root of the current drive.
	@(test)
	a_drive_is_listed_where_it_is_at :: proc(t: ^testing.T) {
		cwd, _ := os.get_working_directory(context.temp_allocator)
		for pair in ([][2]string{{cwd[:2], cwd}, {`\`, cwd[:3]}, {"/", cwd[:3]}}) {
			listed, err := list_directory(pair[0])
			testing.expectf(t, err == nil, "%s: %v", pair[0], err)
			whole, _ := os.read_all_directory_by_path(pair[1], context.temp_allocator)
			testing.expect_value(t, len(listed), len(whole))
			testing.expect_value(t, listed[0].name, whole[0].name)
		}
	}
}

// A span running past its line is underlined up to the code, not over a
// trailing comment. Only a comment the lexer found ends it: not a `//` in a
// literal, in a block comment, or in a raw string opened on an earlier line.
@(test)
diagnostic_underline_stops_before_a_trailing_comment :: proc(t: ^testing.T) {
	// What is underlined of a span from `from` to the end of the text, on the
	// span's first line.
	underlined :: proc(t: ^testing.T, text, from: string) -> string {
		c := test_compiler(text)
		defer destroy_compilation(&c)
		tokens := lex(&c, 0)
		defer delete(tokens)
		src := &c.sources[0]
		lo := u32(strings.index(text, from))
		if !testing.expectf(t, strings.contains(text, from), "`%s` is not in the text", from) {
			return ""
		}
		line, _ := line_col(src, lo)
		line_end := u32(len(text))
		if line < len(src.line_starts) {
			line_end = src.line_starts[line] - 1
		}
		return text[lo:underline_end(src, Span{lo = lo, hi = u32(len(text))}, line_end)]
	}
	testing.expect_value(t, underlined(t, "\tswitch (x) {  // note\n}", "switch"), "switch (x) {")
	testing.expect_value(t, underlined(t, "\tswitch (x) {\n}", "switch"), "switch (x) {")
	testing.expect_value(t, underlined(t, "url := \"a//b\"; // note\n", "url"), `url := "a//b";`)
	testing.expect_value(t, underlined(t, "s := \"\\\"//\"; c := '/';\n", "s :="), `s := "\"//"; c := '/';`)
	testing.expect_value(t, underlined(t, "/* // */ a := missing;\n", "missing"), "missing;")
	testing.expect_value(t, underlined(t, "/* /* */ // */ a := missing;\n", "missing"), "missing;")
	testing.expect_value(t, underlined(t, "s := `hello\n// world`; a := missing;\n", "missing"), "missing;")
	// A span that marks a comment keeps it.
	testing.expect_value(t, underlined(t, "x := 1; // note\n", "// note"), "// note")
}

@(test)
deep_type_graphs_have_no_arbitrary_cutoff :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)
	deep := TYPE_I32
	for _ in 0 ..< 96 {
		deep = new_type(&c, Type_Info{kind = .Distinct, element = deep})
	}
	testing.expect(t, type_underlying(&c, deep) == TYPE_I32, "a valid distinct chain was truncated")
}

@(private = "file")
deep_typeid_pair :: proc(reverse: bool) -> (u64, u64) {
	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)
	left, right := TYPE_I32, TYPE_I64
	for _ in 0 ..< 96 {
		left = new_type(&c, Type_Info{kind = .Pointer, element = left})
		right = new_type(&c, Type_Info{kind = .Pointer, element = right})
	}
	if reverse {
		request_typeid(&c, right)
		request_typeid(&c, left)
	} else {
		request_typeid(&c, left)
		request_typeid(&c, right)
	}
	freeze_typeids(&c)
	return typeid_value(&c, left), typeid_value(&c, right)
}

@(test)
deep_typeids_are_request_order_independent :: proc(t: ^testing.T) {
	left_first, right_first := deep_typeid_pair(false)
	left_reverse, right_reverse := deep_typeid_pair(true)
	testing.expect(t, left_first != right_first, "different deep type graphs received one identity")
	testing.expect(t, left_first == left_reverse, "deep left typeid depends on request order")
	testing.expect(t, right_first == right_reverse, "deep right typeid depends on request order")
}

// The typeids of the `Token` that `make_id(int)` and `make_id(f64)` each
// declare, with the two instantiated in the order given.
@(private = "file")
local_typeid_pair :: proc(t: ^testing.T, first, second: string) -> (int_id, f64_id: u64) {
	// Built by concatenation: `{` is a directive to core:fmt.
	source := strings.concatenate({`package main;
make_id :: proc($T: type) -> typeid {
	Token :: struct { value: T };
	return typeid_of(Token);
}
main :: proc() {
	a := make_id(`, first, `);
	b := make_id(`, second, `);
}
`}, context.temp_allocator)
	p: Checked
	check_source(&p, source)
	defer destroy_checked(&p)
	c := &p.c
	if !testing.expectf(t, c.error_count == 0, "the probe source did not check") {
		return
	}
	freeze_typeids(c)
	for index in 1 ..< len(c.types) {
		info := type_of(c, Type_Id(index))
		if info == nil || info.kind != .Struct || identifier_text(c, info.name) != "Token" || len(info.fields) != 1 {
			continue
		}
		switch symbol_of(c, info.fields[0]).type {
		case TYPE_INT: int_id = typeid_value(c, Type_Id(index))
		case TYPE_F64: f64_id = typeid_value(c, Type_Id(index))
		}
	}
	return
}

// A type declared in a generic procedure is one type per instance, all with one
// spelling; the order the instances were made in must not decide their ids.
@(test)
instance_local_typeids_are_instantiation_order_independent :: proc(t: ^testing.T) {
	int_first, f64_second := local_typeid_pair(t, "int", "f64")
	int_second, f64_first := local_typeid_pair(t, "f64", "int")
	testing.expect(t, int_first != 0 && f64_second != 0 && int_first != f64_second, "the two local types were not both given ids")
	testing.expect(t, int_first == int_second, "make_id(int)'s Token typeid depends on instantiation order")
	testing.expect(t, f64_second == f64_first, "make_id(f64)'s Token typeid depends on instantiation order")
}

// `Box(a.Token)` and `Box(b.Token)` print alike; their sort keys must not.
@(test)
applied_typeids_do_not_key_on_display_names :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)
	name := intern_identifier(&c, "Box(Token)")
	template := new_symbol(&c, Symbol{name = intern_identifier(&c, "Box"), kind = .Type})
	interface_symbol := new_symbol(&c, Symbol{name = intern_identifier(&c, "Drawable"), kind = .Type})

	applied :: proc(c: ^Compiler, name: Identifier_Id, owner: Symbol_Id, arg: Type_Id, dyn: bool) -> Type_Id {
		args := make([]Generic_Arg, 1, c.semantic_allocator)
		args[0] = Generic_Arg{is_type = true, type = arg}
		info := Type_Info{kind = .Struct, name = name}
		if dyn {
			info.kind, info.dyn_interface, info.dyn_args = .Dyn, owner, args
		} else {
			info.symbol, info.instance_of, info.instance_args = new_symbol(c, Symbol{name = name, kind = .Type}), owner, args
		}
		return new_type(c, info)
	}
	// Two packages' unrelated `Token`: separate nominal types that print alike.
	token :: proc(c: ^Compiler, pkg: string) -> Type_Id {
		symbol := new_symbol(c, Symbol {
			name = intern_identifier(c, "Token"),
			kind = .Type,
			pkg  = new_package(c, pkg, pkg),
		})
		return new_type(c, Type_Info{kind = .Struct, symbol = symbol})
	}
	first, second := token(&c, "a"), token(&c, "b")

	testing.expect(
		t,
		typeid_sort_key(&c, applied(&c, name, template, first, false)) !=
		typeid_sort_key(&c, applied(&c, name, template, second, false)),
		"two generic instances collided on their shared display name",
	)
	dyn_name := intern_identifier(&c, "dyn Drawable")
	testing.expect(
		t,
		typeid_sort_key(&c, applied(&c, dyn_name, interface_symbol, first, true)) !=
		typeid_sort_key(&c, applied(&c, dyn_name, interface_symbol, second, true)),
		"two dyn views collided on their shared display name",
	)
	testing.expect(
		t,
		typeid_sort_key(&c, range_type(&c, first)) != typeid_sort_key(&c, range_type(&c, second)),
		"two compiler-made types collided on their shared display name",
	)
}

// Types that differ only in something the display leaves out, each pair requested
// by one source. Equal keys would number them by request order.
@(test)
requested_types_have_their_own_typeid_keys :: proc(t: ^testing.T) {
	sources := [?]string {
		`package main;
main :: proc() {
	a := typeid_of(proc(@(escape=stored) p: ^int));
	b := typeid_of(proc(p: ^int));
	c := typeid_of(proc(@(cross_thread) f: proc()));
	d := typeid_of(proc(f: proc()));
	e := typeid_of(proc(@(concurrent_regions) p: ^int));
}`,
		`package main;
main :: proc() {
	a := typeid_of(distinct int);
	b := typeid_of(distinct int);
}`,
		`package main;
each :: proc($T: type) -> typeid { return typeid_of(distinct int); }
main :: proc() {
	a := each(int);
	b := each(f64);
}`,
		`package main;
f :: proc() -> typeid { Box :: struct($T: type) { value: T }; return typeid_of(Box(int)); }
g :: proc() -> typeid { Box :: struct($T: type) { value: T }; return typeid_of(Box(int)); }
main :: proc() {
	a := f();
	b := g();
}`,
		`package main;
each :: proc($T: type) -> typeid { Box :: struct($U: type) { value: U }; return typeid_of(Box(int)); }
main :: proc() {
	a := each(int);
	b := each(f64);
}`,
		`package main;
R :: struct { x: int, y: f64 }
main :: proc() {
	foreach ($field in fields_of(R)) {
		Local :: struct { value: int };
		a := typeid_of(Local);
		foreach ($inner in fields_of(R)) {
			Nested :: struct { value: int };
			b := typeid_of(Nested);
		}
	}
}`,
		`package main;
Shape :: union { a: int, b: f64 }
main :: proc() {
	s: Shape = .a(1);
	switch (s) {
	case $variant(payload):
		Local :: struct { value: int };
		a := typeid_of(Local);
	}
}`,
		// Each string holds what would end the other's first argument.
		`package main;
Pair :: struct($a: string_view, $b: string_view) {}
main :: proc() {
	a := typeid_of(Pair("x}:v{y", "z"));
	b := typeid_of(Pair("x", "y}:v{z"));
}`,
	}
	for source in sources {
		p: Checked
		check_source(&p, source)
		defer destroy_checked(&p)
		c := &p.c
		if !testing.expectf(t, c.error_count == 0, "the probe source did not check: %s", source) {
			continue
		}
		testing.expectf(t, len(c.typeid_order) >= 2, "too few types were requested: %s", source)
		seen := make(map[string]bool, context.temp_allocator)
		for type in c.typeid_order {
			key := typeid_sort_key(c, type)
			testing.expectf(t, !seen[key], "two types share the key %q: %s", key, source)
			seen[key] = true
		}
	}
}

// A structural key wraps each nested type's own key in braces, so types that
// differ only inside differ in their keys, and no brace is read as a
// formatting placeholder.
@(test)
nested_typeid_keys_are_well_formed_and_distinct :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)

	slice_of :: proc(c: ^Compiler, element: Type_Id) -> Type_Id {
		return new_type(c, Type_Info{kind = .Slice, element = element})
	}
	map_of :: proc(c: ^Compiler, key, element: Type_Id) -> Type_Id {
		return new_type(c, Type_Info{kind = .Map, key = key, element = element})
	}
	proc_of :: proc(c: ^Compiler, parameter, result: Type_Id) -> Type_Id {
		parameters := make([]Type_Id, 1, c.semantic_allocator)
		parameters[0] = parameter
		return new_type(c, Type_Info{kind = .Proc, parameters = parameters, result = result, convention = "c"})
	}
	pairs := [?][2]Type_Id {
		{slice_of(&c, TYPE_INT), slice_of(&c, TYPE_F64)},
		{slice_of(&c, slice_of(&c, TYPE_INT)), slice_of(&c, slice_of(&c, TYPE_F64))},
		{map_of(&c, TYPE_INT, TYPE_F64), map_of(&c, TYPE_F64, TYPE_INT)},
		{proc_of(&c, TYPE_INT, TYPE_F64), proc_of(&c, TYPE_F64, TYPE_INT)},
	}
	for pair in pairs {
		first, second := typeid_sort_key(&c, pair[0]), typeid_sort_key(&c, pair[1])
		testing.expectf(t, first != second, "two types differing only inside share the key %q", first)
		for key in ([]string{first, second}) {
			testing.expectf(t, !strings.contains(key, "%!"), "the key %q holds a formatting error", key)
		}
	}
	inner := typeid_sort_key(&c, TYPE_INT)
	outer := typeid_sort_key(&c, slice_of(&c, TYPE_INT))
	testing.expectf(
		t, strings.contains(outer, fmt.tprintf(":e{{%s}}", inner)),
		"the slice key %q does not wrap its element's key %q", outer, inner,
	)

	// A long key is a digest wherever it is met first, and not only where it is met again.
	deep, bounded := TYPE_INT, true
	for _ in 0 ..< 12 {
		deep = map_of(&c, deep, deep)
		bounded &&= len(typeid_sort_key(&c, deep)) <= SORT_KEY_LIMIT
	}
	testing.expect(t, bounded, "a deep type's key is longer than the limit")
}

@(test)
written_signatures_agree_on_parameter_shapes :: proc(t: ^testing.T) {
	source := `package main;
Sink :: struct { value: int }
Collects :: interface($T: type) {
    slot append: proc(self, values: ..int) -> int;
    slot show: proc(self, values: ..bool) -> int;
    slot update: proc(self, left, right: inout int);
    slot defaulted: proc(self, value: int) -> int;
    slot take: proc(self: move T) -> int;
    slot place: proc(self: inout T) -> inout int;
}
sum :: proc(self, other: int) -> int { return self + other; }
impl Sink {
    append :: proc(self, values: ..int) -> int { return values.len(); }
    show :: proc(self, values: ..bool) -> int { return values.len(); }
    update :: proc(self, left, right: inout int) { left += 1; right += 1; }
    defaulted :: proc(self, value: int = 7) -> int { return value; }
    take :: proc(self: move Sink) -> int { return self.value; }
    place :: proc(self: inout Sink) -> inout int { return inout self.value; }
    plain_type :: proc(self) -> int {
        // Even inside an impl, a plain proc type gives both names the written type.
        callback: proc(self, other: int) -> int = sum;
        return callback(1, 2);
    }
}
main :: proc() {
    static_assert(Collects(Sink));
    value := Sink{};
    // A plain receiver is a value, so the qualified form passes it like any
    // other argument.
    assert(Sink.append(value, 1, 2) == 2);
    assert(value.append(1, 2) == 2);
    assert(value.show(false, true) == 2);
    assert(value.defaulted() == 7);
    assert(value.plain_type() == 3);
    left, right := 1, 2;
    value.update(inout left, inout right);
}`
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, source)
	if !testing.expect(t, p.c.error_count == 0, "declaration, procedure type, and slot shapes disagree") {
		report(&p.c)
	}
}

@(test)
variadic_slots_remain_static_only :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
Collects :: interface($T: type) { slot append: proc(self, values: ..int) -> int; }
View :: dyn Collects;
main :: proc() {}`)
	if !testing.expect(t, len(p.c.diagnostics) == 1, "expected one dyn compatibility diagnostic") {
		report(&p.c)
		return
	}
	diagnostic := p.c.diagnostics[0]
	testing.expect(t, diagnostic.code == "L0463" && strings.contains(diagnostic.message, "variadic"),
	               "a variadic slot became dyn-compatible")
}

@(test)
generic_probes_do_not_commit_bodies :: proc(t: ^testing.T) {
	source := `package main;
identity :: proc(value: $T) -> typeid { return typeid_of(T); }
Probe :: interface($T: type) { (value: T) identity(value) -> typeid; }
known :: proc($T: type) -> bool { return typeid_of(T) == typeid_of(T); }
bounded :: proc(value: $T) -> int where known(T) { return 1; }
main :: proc() {
    static_assert(Probe(i8));
    static_assert(Probe(int));
    assert(identity(1) != typeid{});
    assert(bounded(true) == 1);
}`
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, source)
	if !testing.expectf(t, p.c.error_count == 0, "probe checking produced %d errors", p.c.error_count) {
		report(&p.c)
		return
	}
	freeze_typeids(&p.c)
	testing.expect(t, typeid_value(&p.c, TYPE_I8) == 0, "a hypothetical call registered its unexecuted body")
	testing.expect(t, typeid_value(&p.c, TYPE_INT) != 0, "a real call lost the probed body's dependencies")
	testing.expect(t, typeid_value(&p.c, TYPE_BOOL) != 0, "an executed generic bound lost its dependencies")
}

@(test)
interface_probes_do_not_register_emission_dependencies :: proc(t: ^testing.T) {
	// A small core:fmt package reaches formatting without checking the real
	// library's bodies, which already request it.
	source := `package fmt;
import "base:runtime";
Writer :: struct {}
Options :: struct {}
Formattable :: interface($Self: type) { slot format: proc(self: ^, writer: Writer, options: Options); }
Record :: struct { value: int }
Tag :: struct { label: string }
Sized :: interface($T: type) { slot size: proc(self) -> int; }
impl Record { size :: proc(self) -> int { return self.value; } }
View :: dyn Sized;
TABLE :: [2]int{1, 2};
identity :: proc(value: $T) -> typeid { return typeid_of(T); }
call_with :: proc(value: Record, f: proc(x: int) -> int) -> int { return f(value.value); }
Probe :: interface($T: type) {
    Formattable(T);
    (value: T) identity(value) -> typeid;
    (tag: Tag) tag.clone() -> Tag;
    (value: T) call_with(value, proc(x: int) -> int { hits: static int = 0; hits += x; a: Tag = {}; b := a; return hits; }) -> int;
    (value: ^T) (dyn Sized)(value) -> View;
    &TABLE -> ^[2]int;
    typeid_of(T) -> typeid;
    type_info_of(typeid_of(T)) -> _;
}
Nested :: interface($T: type) { Probe(T); }
Rejected :: interface($T: type) { Nested(T); T.missing -> _; }
`
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, source)
	k := Checker{c = &p.c}
	ensure_runtime_bootstrap(&k)
	if !testing.expect(t, p.c.error_count == 0) { report(&p.c); return }
	p.pkg = new_package(&p.c, p.f.package_name, STD_FMT)
	add_package_file(&p.c, p.pkg, &p.f)
	append(&package_of(&p.c, p.pkg).imports, Package_Import {
		target = symbol_of(&p.c, p.c.result_symbol).pkg,
		alias  = "runtime",
	})
	check_one_package(&p.c, p.pkg)
	if !testing.expect(t, p.c.error_count == 0) { report(&p.c); return }
	scope := package_of(&p.c, p.pkg).scope
	k = Checker{c = &p.c, location = {pkg = p.pkg, lookup_pkg = p.pkg, scope = scope, file_node = &p.f}}
	record := symbol_of(&p.c, scope.names[intern_identifier(&p.c, "Record")]).type
	table := scope.names[intern_identifier(&p.c, "TABLE")]
	args := []Generic_Arg{{is_type = true, type = record}}
	before := emission_registries(&p.c)
	cached_before := len(p.c.procedure_instances)
	testing.expect(t, !before.format_requested && !before.type_info_requested,
	               "the fixture already requested the runtime tables")

	// Rejection happens after every registration path was reached. Repetition
	// also exercises the signature cache populated by the first accepted probe.
	for name in ([]string{"Probe", "Nested", "Rejected", "Probe"}) {
		info := interface_info_for(&k, scope.names[intern_identifier(&p.c, name)])
		if !testing.expectf(t, info != nil, "missing interface %s", name) { return }
		held := interface_satisfied(&k, info, args, NO_SPAN, report = false)
		testing.expectf(t, held == (name != "Rejected"), "%s returned the wrong probe result", name)
		after := emission_registries(&p.c)
		testing.expectf(t, after == before, "%s changed emission state: before %v, after %v", name, before, after)
		testing.expectf(t, p.c.speculation_depth == 0, "%s did not restore speculation depth", name)
		testing.expectf(t, p.c.error_count == 0, "%s leaked a diagnostic", name)
	}
	testing.expect(t, len(p.c.procedure_instances) > cached_before,
	               "the probe did not exercise signature instantiation")

	// Check real uses in the same compilation so cached probe results cannot
	// hide a missing commitment. CTFE inside a bound is covered separately above.
	real_source := `package fmt;
use_dependencies :: proc(value: ^Record, writer: Writer, options: Options) {
    id := identity(value^);
    view := (dyn Sized)(value);
    address := &TABLE;
    info := type_info_of(typeid_of(Record));
    value^.format(writer, options);
}`
	file_id := add_source(&p.c, "<real-use>", real_source)
	tokens := lex(&p.c, file_id)
	defer delete(tokens)
	f := parse(&p.c, file_id, tokens)
	defer destroy_ast(&f)
	add_package_file(&p.c, p.pkg, &f)
	check_one_package(&p.c, p.pkg)
	if !testing.expect(t, p.c.error_count == 0) { report(&p.c); return }
	after := emission_registries(&p.c)
	testing.expect(t, after.typeids == before.typeids + 1 && after.typeid_order == before.typeid_order + 1 &&
	               p.c.typeid_requested[record], "a real use lost the probed typeid")
	testing.expect(t, after.witnesses == before.witnesses + 1 && after.witness_order == before.witness_order + 1 &&
	               p.c.witness_order[before.witness_order].concrete == record,
	               "a real conversion lost the probed witness")
	testing.expect(t, after.materialized == before.materialized + 1 && after.materialized_order == before.materialized_order + 1 &&
	               p.c.materialized[Materialized_Key{symbol = table}] != nil, "a real address lost the probed constant's storage")
	testing.expect(t, after.instances == before.instances + 1 && after.checked_bodies == before.checked_bodies + 2,
	               "a real call did not commit the probed generic body and its caller")
	testing.expect(t, after.format_requested && after.type_info_requested,
	               "real uses did not request the formatter and reflection tables")
	testing.expect(t, after.synth_procs == before.synth_procs + 1,
	               "a real format call did not enroll its probed default method")
}

// A commit inside a probe may enroll, and what the probe writes after it is
// still the probe's: the check is not off for the rest of the probe.
@(test)
probe_registry_check_survives_a_nested_commit :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)
	probe := begin_probe(&c)
	settling := begin_settling_file_scope(&c)
	testing.expect(t, committing(&c), "a declaration settled from a probe is not committed")
	c.type_info_requested = true
	end_settling(&c, settling)
	testing.expect(t, !committing(&c) && !probes_enrolled(&c), "a commit's enrollment was taken for the probe's")
	c.format_requested = true
	testing.expect(t, probes_enrolled(&c), "a probe's write after a nested commit went unseen")
	c.format_requested = false
	end_probe(&c, probe)
	testing.expect(t, c.type_info_requested && committing(&c), "the committed request did not outlast the probe")
}

@(test)
foreign_abi_walk_defers_by_value_cycles_to_size_check :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)
	record := new_type(&c, Type_Info{kind = .Struct})
	field := new_symbol(&c, Symbol{kind = .Var, type = record})
	fields := make([]Symbol_Id, 1, c.semantic_allocator)
	fields[0] = field
	type_of(&c, record).fields = fields
	safe, _ := foreign_abi_safe(&c, record)
	testing.expect(t, safe, "ABI traversal diagnosed or recursed before finite-size checking")
}

@(test)
foreign_abi_shared_records_finish_within_budget :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)
	root := new_type(&c, Type_Info{kind = .Int, bits = 32, signed = true})
	for _ in 0 ..< 26 {
		fields := make([]Symbol_Id, 2, c.semantic_allocator)
		for index in 0 ..< 2 {
			fields[index] = new_symbol(&c, Symbol{kind = .Var, type = root})
		}
		root = new_type(&c, Type_Info{kind = .Struct, fields = fields})
		_ = type_is_managed(&c, root)
	}
	started := time.now()
	safe, _ := foreign_abi_safe(&c, root)
	elapsed := time.since(started)
	testing.expect(t, safe)
	testing.expectf(t, elapsed < 2 * time.Second,
		"27 shared types should not expand into millions of checks: %v", elapsed)
}

// Each level holds the next twice and a foreign procedure type taking itself. The
// walk once followed that signature, which stopped it remembering any answer.
@(test)
foreign_abi_cyclic_signatures_finish_within_budget :: proc(t: ^testing.T) {
	LEVELS :: 28
	source := strings.builder_make(context.temp_allocator)
	strings.write_string(&source, "package main;\n")
	for level in 0 ..< LEVELS {
		fmt.sbprintf(&source, "A%d :: struct {{ cb: proc \"c\" (a: A%d), l: A%d, r: A%d }}\n", level, level, level + 1, level + 1)
	}
	fmt.sbprintf(&source, "A%d :: struct {{ x: i32 }}\nmain :: proc() {{}}\n", LEVELS)
	started := time.now()
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, strings.to_string(source))
	elapsed := time.since(started)
	testing.expect(t, p.c.error_count == 0, "a valid chain of records was rejected")
	testing.expectf(t, elapsed < 5 * time.Second, "%d shared levels should not double per level: %v", LEVELS, elapsed)
}

@(test)
package_loading_handles_literal_paths_and_regular_files :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := fmt.tprintf("loke-packages-test-%d-[files]", os.get_pid())
	_ = remove_tree(root)
	defer remove_tree(root)
	if !testing.expect(t, os.make_directory_all(join_path({root, "ignored.loke"})) == nil) {
		return
	}
	if !testing.expect(
		t,
		os.write_entire_file(join_path({root, "main.LOKE"}), transmute([]u8)string("package fixture;")) == nil,
	) {
		return
	}

	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)
	id, loaded := load_package_dir(&c, root, root, NO_SPAN)
	if !testing.expect(t, loaded, "a literal directory path containing glob syntax did not load") {
		report(&c)
		return
	}
	pkg := package_of(&c, id)
	testing.expect(t, pkg != nil && len(pkg.files) == 1, "a .loke directory was treated as a source file")
}

@(test)
failed_package_loads_are_not_cached :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := fmt.tprintf("loke-packages-retry-%d", os.get_pid())
	_ = remove_tree(root)
	defer remove_tree(root)
	path := join_path({root, "main.loke"})
	if !testing.expect(t, os.make_directory_all(root) == nil && os.write_entire_file(path, []u8{0xff}) == nil) {
		return
	}

	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)
	before := len(c.packages)
	id, loaded := load_package_dir(&c, root, root, NO_SPAN)
	testing.expect(t, !loaded && id == INVALID_PACKAGE && len(c.packages) == before, "a failed load created a package")

	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)string("package retry;")) == nil) {
		return
	}
	id, loaded = load_package_dir(&c, root, root, NO_SPAN)
	testing.expect(t, loaded && id != INVALID_PACKAGE && len(package_of(&c, id).files) == 1, "a corrected package could not be retried")
}

@(test)
package_paths_handle_root_collections_and_trailing_slashes :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)
	root, abs_err := absolute_path("/", context.temp_allocator)
	if !testing.expect(t, abs_err == nil) {
		return
	}
	c.collections["drive"] = strings.clone(root, c.semantic_allocator)
	dir, why := resolve_import_path(&c, nil, "drive:tmp/loke")
	testing.expect(t, why == .Ok && dir != "", "a collection rooted at a volume root rejected its descendant")
	imported := Item_Import{path = `"core:fmt//"`}
	testing.expect(t, import_binding_name(&imported) == "fmt", "repeated trailing separators erased the default alias")
	// What a branch no check selects binds, too, is the decoded path's.
	escaped := Item_Import{path = `"./d\u0065p"`}
	testing.expect(t, import_binding_name(&escaped, context.temp_allocator) == "dep", "an escaped path bound its spelling")
	// A directory below a root is split from it as the host compares the two.
	rest, under := path_under("C:/lib", "C:/lib/dep/sub")
	testing.expect(t, under && rest == "dep/sub")
	rest, under = path_under("C:/", "C:/dep")
	testing.expect(t, under && rest == "dep")
	_, under = path_under("C:/lib", "C:/library")
	testing.expect(t, !under, "a name the root's only starts is not below it")
	when PATHS_FOLD_CASE {
		// `a` with a stroke is three bytes in lowercase and two in uppercase.
		rest, under = path_under("C:/\u2c65", "C:/\u023a/dep")
		testing.expect(t, under && rest == "dep", "a folded character of another length lost the match")
		rest, under = path_under("C:/\u023a", "C:/\u2c65/dep")
		testing.expect(t, under && rest == "dep", "a folded character of another length lost the match")
	}
}

@(test)
nominal_shells_precede_recursive_field_resolution :: proc(t: ^testing.T) {
	text := `package main;
Node :: struct { next: ^Node, other: ^Node, value: int }
main :: proc() { }`
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, text)
	c, f := &p.c, &p.f

	testing.expectf(t, c.error_count == 0, "expected no diagnostics, got %d", c.error_count)
	node_decl := f.items[0].(^Decl)
	node_symbol := symbol_of(c, node_decl.symbols[0])
	record := node_decl.values[0].(^Type_Record)
	testing.expect(t, node_symbol != nil && node_symbol.kind == .Type, "record has no nominal symbol")
	testing.expect(t, record.denoted_type == node_symbol.type, "record shell and syntax disagree")
	first_field := symbol_of(c, record.fields[0].symbols[0])
	second_field := symbol_of(c, record.fields[1].symbols[0])
	testing.expect(t, first_field != nil && first_field.type != INVALID_TYPE, "recursive field type was not resolved")
	testing.expect(t, second_field != nil && second_field.type == first_field.type, "equal pointer types were not interned")
}

// Each member's value interns a new array type while the enum's own type is
// being filled in. The enum once kept a `^Type_Info` across that loop; when the
// type store grew, its members went into an abandoned copy and every use said
// the enum had no such member.
@(test)
enum_members_survive_type_store_growth :: proc(t: ^testing.T) {
	COUNT :: 300
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package main;\nSizes :: enum {\n")
	for i in 1 ..= COUNT {
		strings.write_string(&b, "\tM")
		strings.write_int(&b, i)
		strings.write_string(&b, " = size_of([")
		strings.write_int(&b, i)
		strings.write_string(&b, "]u8),\n")
	}
	strings.write_string(&b, "}\nmain :: proc() { last := Sizes.M300; }\n")

	p: Checked
	defer destroy_checked(&p)
	check_source(&p, strings.to_string(b))
	testing.expectf(t, p.c.error_count == 0, "expected no diagnostics, got %d", p.c.error_count)
	sizes := symbol_of(&p.c, p.f.items[0].(^Decl).symbols[0])
	if testing.expect(t, sizes != nil && sizes.kind == .Type) {
		testing.expect_value(t, len(type_of(&p.c, sizes.type).fields), COUNT)
	}
}

@(test)
library_check_is_separate_from_executable_validation :: proc(t: ^testing.T) {
	text := `package utility;
helper :: proc() { }`
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, text)
	c, pkg_id := &p.c, p.pkg
	testing.expect(t, c.error_count == 0, "library package was treated as an executable")
	validate_executable(c, pkg_id)
	testing.expect(t, c.error_count == 1 && c.diagnostics[0].code == "L0301", "executable validation did not enforce the package name")
	testing.expect(t, c.entry_point == INVALID_SYMBOL, "failed validation recorded an entry point")
}

@(test)
default_output_keeps_a_dotted_directory_name :: proc(t: ^testing.T) {
	actual := default_output_path("tests/pkg/mangle/a.b", artifact_extension(target_info(.Windows_Amd64, .X86_64), .Obj))
	testing.expectf(
		t,
		actual == "tests/pkg/mangle/a.b.obj" || actual == `tests\pkg\mangle\a.b.obj`,
		"dotted directory defaulted to %q",
		actual,
	)
}

// compiler-guide.md "Inputs and output paths": a Linux executable has no
// extension, so a directory's or an extensionless file's would be the input
// itself; it takes `.out`. Another file's stem is not its own path, and takes
// none.
@(test)
default_output_gives_a_directory_executable_an_extension :: proc(t: ^testing.T) {
	extension := artifact_extension(target_info(.Linux_Amd64, .X86_64), .Exe)
	directory := default_output_path("tests/pkg/diamond", extension)
	testing.expectf(
		t,
		directory == "tests/pkg/diamond.out" || directory == `tests\pkg\diamond.out`,
		"a directory defaulted to %q",
		directory,
	)
	file := default_output_path("examples/hello.loke", extension)
	testing.expectf(t, file == "examples/hello", "a file defaulted to %q", file)
	bare := default_output_path("examples/hello", extension)
	testing.expectf(t, bare == "examples/hello.out", "an extensionless file defaulted to %q", bare)
}

// A source spelled with its artifact's extension, or a sibling's the build
// writes, has no default: the build would replace it. Windows reads `.EXE` as
// `.exe`.
@(test)
default_output_is_never_the_input :: proc(t: ^testing.T) {
	inputs := []string{"examples/hello.exe", "examples/hello.ll", "examples/hello.natvis", "examples/hello.pdb"}
	for input in inputs {
		for extension in ([]string{".exe", ""}) {
			actual := default_output_path(input, extension)
			testing.expectf(t, actual == "" || extension == "" && input == inputs[0], "%q defaulted to %q for %q", input, actual, extension)
		}
	}
	when PATHS_FOLD_CASE {
		actual := default_output_path("examples/hello.LL", ".exe")
		testing.expectf(t, actual == "", "a source named like its module in capitals defaulted to %q", actual)
		actual = default_output_path("examples/hello.EXE", ".exe")
		testing.expectf(t, actual == "", "a source named like its executable in capitals defaulted to %q", actual)
	}
	// Nor may one that is given be, however either is spelled.
	for output in ([]string{"examples/hello.ll", "examples/hello.exe", "./examples/x/../hello", "examples/hello.pdb"}) {
		testing.expectf(t, replaces_input(output, "examples/hello.ll"), "a build to %q keeps its input", output)
	}
	testing.expect(t, !replaces_input("build/hello.exe", "examples/hello.ll") && !replaces_input("examples/hello.exe", "examples/hello.loke"))
}

// `.` and `..` name a directory without spelling any component of it, so the
// sibling executable takes its name from the resolved path rather than from the
// dots themselves — `..exe` is not a name.
@(test)
default_output_resolves_a_dot_directory :: proc(t: ^testing.T) {
	for input in ([]string{".", "./", `.\`}) {
		actual := default_output_path(input, ".exe")
		testing.expectf(
			t,
			filepath.base(actual) != "..exe" && strings.has_suffix(actual, ".exe"),
			"%q defaulted to %q",
			input,
			actual,
		)
	}
	when ODIN_OS == .Windows {
		// Nor does one behind a volume.
		volume := filepath.volume_name(absolute_path(".", context.temp_allocator) or_else "")
		for dots in ([]string{".", ".."}) {
			actual := default_output_path(strings.concatenate({volume, dots}, context.temp_allocator), ".exe")
			testing.expect_value(t, filepath.base(actual), filepath.base(default_output_path(dots, ".exe")))
		}
	}
}

// The roots this host has: `/` on each, the current volume's on Windows, where
// a volume has one of its own.
@(private = "file")
host_roots := []string{"/", `C:\`} when ODIN_OS == .Windows else []string{"/"}

@(test)
default_output_requires_a_name_for_a_root_directory :: proc(t: ^testing.T) {
	for root in host_roots {
		actual := default_output_path(root, ".exe")
		testing.expectf(t, actual == "", "the root %q defaulted to %q", root, actual)
	}
}

// compiler-guide.md "Trees": a final `/...` or `\...` names a tree,
// and a root keeps the separator that makes it one.
@(test)
tree_root_is_the_directory_before_the_dots :: proc(t: ^testing.T) {
	Case :: struct {
		input, root: string,
		is_tree:     bool,
	}
	check :: proc(t: ^testing.T, cases: []Case) {
		for item in cases {
			root, is_tree := tree_root(item.input)
			testing.expectf(
				t, root == item.root && is_tree == item.is_tree,
				"%q gave %q, %v", item.input, root, is_tree,
			)
		}
	}
	check(t, {
		{"...", ".", true},
		{"./...", ".", true},
		{"core/...", "core", true},
		{`core\time\...`, `core\time`, true},
		{"/...", "/", true},
		{"core", "", false},
		{"core/..", "", false},
		{"core...", "", false},
	})
	// Only Windows has volumes, whose roots these are.
	when ODIN_OS == .Windows {
		check(t, {{`C:\...`, `C:\`, true}, {"C:/...", "C:/", true}})
	}
}

// A record the checker rejected any field of is no type, whatever was reported
// before it.
@(test)
synthesized_record_is_whole_or_invalid :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, "package main;\nmain :: proc() {}\n")
	if !testing.expect(t, p.c.error_count == 0) { report(&p.c); return }
	pkg_scope := package_of(&p.c, p.pkg).scope
	k := Checker{c = &p.c, location = {pkg = p.pkg, lookup_pkg = p.pkg, file_node = &p.f}}
	record :: proc(k: ^Checker, outer: ^Scope, names: []string) -> Type_Id {
		k.scope = new_scope(k.c, outer, .Local)
		return synth_record(k, "test$record", "test$type", names, {TYPE_INT, TYPE_BOOL}, NO_SPAN)
	}
	testing.expect(t, record(&k, pkg_scope, {"x", "x"}) == INVALID_TYPE, "a record with a repeated field has a type")
	testing.expect(t, p.c.error_count == 1, "the repeated field was not reported once")
	whole := record(&k, pkg_scope, {"x", "y"})
	if testing.expect(t, whole != INVALID_TYPE, "an earlier error rejected a valid record") {
		testing.expect_value(t, len(type_of(&p.c, whole).fields), 2)
	}
}

// compiler-guide.md "Testing a tree": with `-o`, the output directory takes
// the place of the one holding the tree, and a root has no name either way.
@(test)
tree_output_moves_a_package_below_the_output :: proc(t: ^testing.T) {
	parent, err := absolute_path("tests", context.temp_allocator)
	if !testing.expect(t, err == nil, "cannot resolve tests") { return }
	actual, _ := strings.replace_all(tree_output_path("tests/test_tree/a_failing", parent, "out", artifact_extension(target_info(.Windows_Amd64, .X86_64), .Test)), "\\", "/", context.temp_allocator)
	testing.expectf(t, actual == "out/test_tree/a_failing.test.exe", "a package moved to %q", actual)
	// Only a `..` component leads outside `parent`; `..suite` is a directory's name.
	for dir in ([]string{"..suite", "..suite/child"}) {
		moved := forward_slashes(tree_output_path(join_path({parent, dir}, context.temp_allocator), parent, "out", ".test"))
		testing.expectf(t, moved == strings.concatenate({"out/", dir, ".test"}, context.temp_allocator), "%q moved to %q", dir, moved)
	}
	for dir in ([]string{"..", "../suite", "."}) {
		moved := tree_output_path(join_path({parent, dir}, context.temp_allocator), parent, "out", ".test")
		testing.expectf(t, moved == "", "%q, not below the parent, moved to %q", dir, moved)
	}
	for root in host_roots {
		moved := tree_output_path(root, root, "out", ".test")
		testing.expectf(t, moved == "", "the root %q moved to %q", root, moved)
		moved = tree_output_path(root, "", "", ".test")
		testing.expectf(t, moved == "", "the root %q defaulted to %q", root, moved)
	}
}

// compiler-guide.md "Trees": a directory the walk cannot read is
// reported, not passed over as if it held no package.
@(test)
tree_walk_reports_an_unreadable_directory :: proc(t: ^testing.T) {
	packages := make([dynamic]string, context.temp_allocator)
	testing.expect(t, !collect_tree_packages("tests/no such directory", &packages), "an unreadable directory was read")
	testing.expectf(t, len(packages) == 0, "an unreadable directory gave %v", packages[:])
}

// compiler-guide.md "Trees": the status every action over a tree starts from is
// the walk's, 1 where it found nothing to take in turn.
@(test)
tree_packages_give_the_status_of_the_walk :: proc(t: ^testing.T) {
	packages, code := tree_packages("tests/test_tree")
	testing.expectf(t, code == 0 && len(packages) > 1, "a readable tree gave %d and %v", code, packages)
	packages, code = tree_packages("tests/no such directory")
	testing.expectf(t, code == 1 && len(packages) == 0, "a missing root gave %d and %v", code, packages)

	root := fmt.tprintf("loke-tree-test-%d", os.get_pid())
	_ = remove_tree(root)
	defer remove_tree(root)
	// Neither a set-aside directory nor one with no source below it is a package.
	made := os.make_directory_all(join_path({root, "_aside"}, context.temp_allocator)) == nil &&
		os.make_directory_all(join_path({root, "empty"}, context.temp_allocator)) == nil &&
		os.write_entire_file(join_path({root, "_aside", "a.loke"}, context.temp_allocator), "package a;") == nil
	if !testing.expect(t, made, "cannot make the empty tree") { return }
	packages, code = tree_packages(root)
	testing.expectf(t, code == 1 && len(packages) == 0, "a tree without a package gave %d and %v", code, packages)
}

// standard-library.md "Printed forms": the name of a result contract is cut as
// any other part of a long name is, on a character's boundary.
@(test)
long_result_contract_ends_a_type_name_at_the_limit :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)
	PREFIX :: "proc() [result contract: "
	// A two-byte character whose second byte is the first past the limit.
	name := strings.concatenate(
		{strings.repeat("a", TYPE_NAME_LIMIT - 1 - len(PREFIX), context.temp_allocator), "\u00e9", strings.repeat("b", 900, context.temp_allocator)},
		context.temp_allocator,
	)
	contract := new_symbol(&c, Symbol{name = intern_identifier(&c, name), kind = .Proc})
	printed := type_name(&c, new_type(&c, Type_Info{kind = .Proc, proc_contract = contract}))
	testing.expectf(
		t, len(printed) == TYPE_NAME_LIMIT - 1 + len("...") && strings.has_suffix(printed, "a...") && utf8.valid_string(printed),
		"a long contract name printed %d bytes ending %q", len(printed), printed[max(0, len(printed) - 8):],
	)
	// One that fits keeps its closing bracket.
	short := new_symbol(&c, Symbol{name = intern_identifier(&c, "keeps"), kind = .Proc})
	printed = type_name(&c, new_type(&c, Type_Info{kind = .Proc, proc_contract = short}))
	testing.expect_value(t, printed, PREFIX + "keeps]")
}

// The two properties the cross-volume package key leans on: one directory's
// name is not its identity, and spellings of one path are, which differ by
// case only where the host ignores it.
@(test)
path_digest_separates_paths_and_folds_case :: proc(t: ^testing.T) {
	testing.expect(
		t,
		path_digest("C:/a/util") != path_digest("D:/x/util"),
		"two `util` directories on two volumes digest alike",
	)
	testing.expect(
		t,
		(path_digest("C:/A/Util") == path_digest("c:/a/util")) == PATHS_FOLD_CASE,
		"two spellings digest alike only where the host reads them as one path",
	)
}

// A spelling has one identity: the comparison, the key, and the digest agree
// on every pair, the two lowercase sigmas among them, which fold to one
// letter but do not lowercase to one.
@(test)
path_spellings_have_one_identity :: proc(t: ^testing.T) {
	names := []string{"util", "UTIL", "Util", "utile", "σ", "ς", "Σ", "İ", "i", "I"}
	for a in names {
		for b in names {
			same := same_spelling(a, b)
			testing.expectf(t, same == (dir_key(a) == dir_key(b)), "%q and %q compare and key apart", a, b)
			testing.expectf(t, same == (path_digest(a) == path_digest(b)), "%q and %q compare and digest apart", a, b)
		}
	}
	testing.expect(t, same_spelling("Util", "util") == PATHS_FOLD_CASE)
}

// The names a Windows volume folds are its own, not a Unicode case mapping's.
// An NTFS directory held each pair of `apart` as two files and each pair of
// `alike` as one (2026-12-11), and lowercasing gave every pair of `apart` one
// key.
@(test)
path_spellings_fold_as_the_volume_does :: proc(t: ^testing.T) {
	// An ASCII path's key stays readable.
	testing.expect_value(t, dir_key("C:/Code/Loke") == "c:/code/loke", PATHS_FOLD_CASE)
	when PATHS_FOLD_CASE {
		apart := [][2]string{{"İ", "i"}, {"ǅ", "Ǆ"}, {"ẞ", "ß"}, {"σ", "ς"}, {"\u212a", "k"}, {"𐐀", "𐐨"}, {"ı", "I"}, {"ſ", "s"}}
		alike := [][2]string{{"Å", "å"}, {"Σ", "σ"}, {"Ж", "ж"}, {"Ǆ", "ǆ"}, {"C:/Ünï/Lib", "c:/üNÏ/lib"}}
		for pair in apart {
			testing.expectf(t, !same_spelling(pair[0], pair[1]), "%q and %q are one spelling", pair[0], pair[1])
		}
		for pair in alike {
			testing.expectf(t, same_spelling(pair[0], pair[1]), "%q and %q are two spellings", pair[0], pair[1])
		}
	}
}

// On Windows a path from the root of a drive stays one: `core:path` cleans `\a` to `a`.
@(test)
paths_keep_their_root :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	absolute, _ := absolute_path("/a/b")
	testing.expect_value(t, absolute_path(join_path({"/a", "", "c/../b"})) or_else "", absolute)
	testing.expect_value(t, clean_path(path_dir("/../a/b/c")), clean_path("/a/b"))
	testing.expect_value(t, forward_slashes(clean_path("/../a//b/")), "/a/b")
	testing.expect_value(t, forward_slashes(join_path({"", "a", "", "b/."})), "a/b")
	testing.expect_value(t, path_dir("a"), ".")
}

// A search of PATH passes over what the host would not run, which would
// otherwise hide the program a later directory holds: a directory of the
// command's name, and on Linux a file nobody may execute.
@(test)
program_search_passes_over_what_cannot_run :: proc(t: ^testing.T) {
	root := fmt.tprintf("tests/tmp/program-search-%d", os.get_pid())
	defer remove_tree(root)
	NAME :: "tool" + HOST_EXE_EXT
	first, second, third := join_path({root, "first"}, context.temp_allocator), join_path({root, "second"}, context.temp_allocator), join_path({root, "third"}, context.temp_allocator)
	program := join_path({third, NAME}, context.temp_allocator)
	runnable := os.Permissions_Read_All + {.Write_User, .Execute_User}
	made := os.make_directory_all(join_path({first, NAME}, context.temp_allocator)) == nil && os.make_directory_all(second) == nil &&
		os.make_directory_all(third) == nil && os.write_entire_file(program, "", runnable) == nil
	when ODIN_OS != .Windows {
		made &&= os.write_entire_file(join_path({second, NAME}, context.temp_allocator), "") == nil
	}
	if !testing.expect(t, made, "cannot stage the directories") {
		return
	}
	search := fmt.tprintf("%s%c%s%c%s", first, filepath.LIST_SEPARATOR, second, filepath.LIST_SEPARATOR, third)
	// `search` is relative, and what it finds is not: a caller may run it from
	// another directory.
	absolute, _ := absolute_path(program, context.temp_allocator)
	testing.expect_value(t, find_program("tool", search, context.temp_allocator), absolute)
	testing.expect_value(t, find_program("absent", search, context.temp_allocator), "")
}

@(test)
lexer_golden :: proc(t: ^testing.T) {
	text := `name 123 1.5 "text" ` + "`raw`" + ` 'x'
break case continue default defer distinct dyn dynamic else enum errdefer for foreach foreign if impl import in inout interface map move mut operator or_else or_return package proc return static struct switch thread_local type union via when where
self slot using delegate manual
+ - * +% -% *% / % & &~ | ~ << >> && || ! == != < <= > >= = += -= *= +%= -%= *%= /= %= |= ~= &= &~= <<= >>= : ; , . .. ..= ..< -> --- ? $ ^ @ ( ) [ ] { }
/* nested /* block */ comment */`
	c := test_compiler(text)
	defer destroy_compilation(&c)
	tokens := lex(&c, 0)
	defer delete(tokens)
	expected := []Token_Kind {
		.Ident, .Int, .Float, .String, .Raw_String, .Rune,
		// `dynamic`, `operator`, `via`, and `where` are contextual: the parser
		// retags them where it reads the keyword.
		.Break, .Case, .Continue, .Default, .Defer, .Distinct, .Dyn, .Ident, .Else,
		.Enum, .Errdefer, .For, .Foreach, .Foreign, .If, .Impl, .Import, .In,
		.Inout, .Interface, .Map, .Move, .Mut, .Ident, .Or_Else, .Or_Return,
		.Package, .Proc, .Return, .Static, .Struct, .Switch, .Thread_Local, .Type, .Union, .Ident,
		.When, .Ident,
		.Ident, .Ident, .Ident, .Ident, .Ident,
		.Plus, .Minus, .Star, .Plus_Wrap, .Minus_Wrap, .Star_Wrap, .Slash, .Percent, .Amp,
		.Amp_Tilde, .Pipe, .Tilde, .Shl, .Shr, .And_And, .Or_Or, .Not, .Eq_Eq, .Not_Eq,
		.Lt, .Lt_Eq, .Gt, .Gt_Eq, .Assign, .Plus_Eq, .Minus_Eq, .Star_Eq, .Plus_Wrap_Eq,
		.Minus_Wrap_Eq, .Star_Wrap_Eq, .Slash_Eq,
		.Percent_Eq, .Pipe_Eq, .Tilde_Eq, .Amp_Eq, .Amp_Tilde_Eq, .Shl_Eq,
		.Shr_Eq, .Colon, .Semicolon, .Comma, .Period, .Range, .Range_Incl,
		.Range_Excl, .Arrow, .Uninit, .Question, .Dollar, .Caret, .At, .Lparen,
		.Rparen, .Lbracket, .Rbracket, .Lbrace, .Rbrace, .EOF,
	}
	testing.expectf(t, c.error_count == 0, "valid golden input produced %d diagnostics", c.error_count)
	if !testing.expectf(t, len(tokens) == len(expected), "expected %d tokens, got %d", len(expected), len(tokens)) {
		return
	}
	for token, i in tokens {
		testing.expectf(t, token.kind == expected[i], "token %d: expected %v, got %v", i, expected[i], token.kind)
		testing.expectf(t, int(token.hi) <= len(text), "token %d extends beyond the source", i)
	}
}

// `reserved_keyword` and `any_keyword` read the enum's ranges, and the lexer
// looks words up in the table's rows up to the last reserved one.
@(test)
keyword_table_lists_every_keyword_in_enum_order :: proc(t: ^testing.T) {
	kind := Token_Kind.Break
	for keyword in keyword_table {
		testing.expect_value(t, keyword.kind, kind)
		testing.expect_value(t, keyword.text, strings.to_lower(fmt.tprint(keyword.kind), context.temp_allocator))
		kind = Token_Kind(int(kind) + 1)
	}
	testing.expect_value(t, kind, Token_Kind.Move_Only)
	testing.expect(t, !any_keyword(.Move_Only) && !reserved_keyword(.Move_Only), "`move_only` is a name")
}

// A malformed literal is one bad token, never a good token plus junk the parser
// then has to explain.
@(test)
lexer_rejects_malformed_literals :: proc(t: ^testing.T) {
	cases := []struct {
		text: string,
		code: string,
	} {
		{"0b12", "L0113"}, // 2 is not a binary digit
		{"0o8", "L0113"},
		{"0xzz", "L0113"},
		{"0x", "L0110"}, // a prefix with nothing after it
		{"0b_", "L0110"},
		{"0o_", "L0110"},
		{"0x_", "L0110"},
		{"123abc", "L0113"},
		{"1_000u", "L0113"},
		{"1e", "L0112"},
		{"1.5e+", "L0112"},
		{"1einvalid", "L0112"}, // the bad exponent takes the whole word, like `123abc`
		{"1e_5", "L0112"},
		{"''", "L0107"}, // terminated, just empty
		{`'ab\''`, "L0107"}, // an escaped quote does not end the literal
		{`'\q'`, "L0105"},
		{`'\q\''`, "L0105"},
		{`"\377"`, "L0105"}, // no octal escapes
		{`'\0'`, "L0105"},
		{`"\é"`, "L0105"},

		{`"\ud800"`, "L0114"}, // a surrogate half
		{`"\U00110000"`, "L0114"}, // past the last code point
		{`"\uZZZZ"`, "L0105"},
	}
	for test_case in cases {
		c := test_compiler(test_case.text)
		defer destroy_compilation(&c)
		tokens := lex(&c, 0)
		defer delete(tokens)
		testing.expectf(t, c.error_count == 1, "`%s`: expected one diagnostic, got %d", test_case.text, c.error_count)
		code := len(c.diagnostics) == 1 ? c.diagnostics[0].code : "<none>"
		testing.expectf(t, code == test_case.code, "`%s`: expected %s, got %s", test_case.text, test_case.code, code)
		testing.expectf(t, len(tokens) == 2 && tokens[0].kind == .Error, "`%s`: expected one error token, got %v", test_case.text, tokens)
		testing.expectf(t, int(tokens[0].hi) == len(test_case.text), "`%s`: the error token did not cover the literal", test_case.text)
	}

	// An escape of a longer character is quoted whole.
	accented := test_compiler(`"\é"`)
	defer destroy_compilation(&accented)
	accented_tokens := lex(&accented, 0)
	defer delete(accented_tokens)
	testing.expect_value(t, accented.diagnostics[0].message, "unknown escape sequence `\\é`")

	// The valid neighbours of every rule above still lex.
	valid := test_compiler("0b101 0o777 0xff 1e9 1.5e+3 1_000 " + `"é\U0001f600\xff"`)
	defer destroy_compilation(&valid)
	tokens := lex(&valid, 0)
	defer delete(tokens)
	testing.expectf(t, valid.error_count == 0, "valid literals produced %d diagnostics", valid.error_count)
	testing.expectf(t, len(tokens) == 8, "expected seven literals, got %d tokens", len(tokens) - 1)
}

// comments.md "Formatting": each rule, from input the formatter must change to
// the layout it must produce, which formats to itself again.
@(test)
formatter_lays_out_source :: proc(t: ^testing.T) {
	input, input_err := os.read_entire_file("tests/syntax/layout/unformatted.loke", context.allocator)
	defer delete(input)
	want, want_err := os.read_entire_file("tests/syntax/layout/unformatted.expected", context.allocator)
	defer delete(want)
	if !testing.expect(t, input_err == nil && want_err == nil, "tests/syntax/layout cannot be read") {
		return
	}
	for text, pass in ([]string{string(input), string(want)}) {
		c := test_compiler(text)
		defer destroy_compilation(&c)
		got, ok := format_source(&c, 0)
		defer delete(got)
		if !testing.expectf(t, ok, "pass %d: the formatter refused valid source", pass) {
			continue
		}
		testing.expectf(t, got == string(want), "pass %d: got\n%s\nwant\n%s", pass, got, string(want))
	}

	broken := test_compiler("package main; main :: proc() {")
	defer destroy_compilation(&broken)
	_, ok := format_source(&broken, 0)
	testing.expect(t, !ok, "the formatter wrote source that does not parse")
}

// The token stream leaves comments out, and the source keeps each one's span in
// order: a line comment without its line ending, a nested block comment whole,
// and nothing for a `//` inside a string. Lexing again replaces the list.
@(test)
comments_are_kept_on_the_source :: proc(t: ^testing.T) {
	text := "// doc\r\nx := \"// not\"; /* a /* b */ c */ y := 1; // end"
	c := test_compiler(text)
	defer destroy_compilation(&c)
	for _ in 0 ..< 2 {
		tokens := lex(&c, 0)
		delete(tokens)
	}
	got := make([dynamic]string, context.temp_allocator)
	for span in c.sources[0].comments {
		append(&got, text[span.lo:span.hi])
	}
	want := []string{"// doc", "/* a /* b */ c */", "// end"}
	testing.expectf(t, slice.equal(got[:], want), "comments: got %q, want %q", got[:], want)
}

// grammar.md "Whitespace and comments": a carriage return outside a `\r\n` is
// L0115 wherever it stands, reported once per file at the first one.
@(test)
a_lone_carriage_return_is_rejected :: proc(t: ^testing.T) {
	cases := []struct {
		text: string,
		at:   u32,
	} {
		{"x := 1;\ry := 2;", 7},
		{"x := 1; // a\rb\r\n", 12},
		{"x := `a\rb`;", 7},
		{"/* \r */ x := 1;", 3},
		{"x := 1;\r", 7},
		{"a\rb\rc\r", 1}, // a whole file of them is one diagnostic
	}
	for test_case in cases {
		c := test_compiler(test_case.text)
		defer destroy_compilation(&c)
		tokens := lex(&c, 0)
		delete(tokens)
		testing.expectf(t, c.error_count == 1, "%q: expected one diagnostic, got %d", test_case.text, c.error_count)
		if len(c.diagnostics) == 1 {
			d := c.diagnostics[0]
			testing.expectf(t, d.code == "L0115", "%q: expected L0115, got %s", test_case.text, d.code)
			testing.expectf(t, d.span.lo == test_case.at && d.span.hi == test_case.at + 1, "%q: expected the carriage return at %d, got %v", test_case.text, test_case.at, d.span)
		}
	}

	// Its valid neighbours: a `\r\n` line ending, in a comment and a raw string
	// too, and the `\r` escape.
	valid := test_compiler("x := 1;\r\n// a\r\ny := `a\r\nb`; z := \"\\r\";\r\n")
	defer destroy_compilation(&valid)
	tokens := lex(&valid, 0)
	delete(tokens)
	testing.expectf(t, valid.error_count == 0, "valid line endings produced %d diagnostics", valid.error_count)
}

// A backslash escapes no line ending, so a string missing its closing quote is
// one bad line rather than two: the code below it still reaches the parser.
@(test)
a_string_missing_its_quote_stops_at_the_line_end :: proc(t: ^testing.T) {
	text := "bad := \"abc\\\n\tgood := 1;\n"
	c := test_compiler(text)
	defer destroy_compilation(&c)
	tokens := lex(&c, 0)
	defer delete(tokens)
	survived := false
	for token in tokens {
		if token.kind == .Ident && text[token.lo:token.hi] == "good" {
			survived = true
		}
	}
	testing.expect(t, survived, "the unterminated string swallowed the line after it")
	// One literal, one diagnostic: the escape reports the ending, so the loop
	// must not report it a second time.
	testing.expectf(t, c.error_count == 1, "expected one diagnostic, got %d", c.error_count)

	// The same shape at end of input.
	eof := test_compiler("bad := \"abc\\")
	defer destroy_compilation(&eof)
	eof_tokens := lex(&eof, 0)
	defer delete(eof_tokens)
	testing.expectf(t, eof.error_count == 1, "at end of input: expected one diagnostic, got %d", eof.error_count)
}

@(test)
malformed_escape_stays_in_bounds :: proc(t: ^testing.T) {
	text := `package main; main :: proc() { bad := "abc\`
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, text)
	c, tokens := &p.c, p.tokens
	testing.expect(t, c.error_count > 0, "malformed escape produced no diagnostic")
	for token in tokens {
		testing.expectf(t, int(token.hi) <= len(text), "error token extends beyond source: %d > %d", token.hi, len(text))
	}
}

// A composite literal's type, probed as an argument, is reused rather than parsed
// again, so this nesting takes linear time; parsed twice, it never finishes.
@(test)
nested_composite_arguments_parse_once :: proc(t: ^testing.T) {
	levels := 60
	source := strings.concatenate(
		{
			"package main;\n\nx := ",
			strings.repeat("[g(", levels, context.temp_allocator),
			"[1]int{}",
			strings.repeat(")]int{}", levels, context.temp_allocator),
			";\n",
		},
		context.temp_allocator,
	)
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, source)
	testing.expectf(t, p.c.error_count == 0, "expected no diagnostics, got %d", p.c.error_count)
}

// A compile-time `foreach` over text decodes as it steps, so returning the first
// rune of a 1 MiB literal stays far inside the evaluator's memory limit.
@(test)
compile_time_text_loop_decodes_as_it_steps :: proc(t: ^testing.T) {
	source := strings.concatenate(
		{
			"package main;\n\nfirst :: proc(s: string) -> rune {\n\tforeach (r in s) { return r; }\n\treturn 0;\n}\n\nA :: first(\"",
			strings.repeat("a", 1 << 20, context.temp_allocator),
			"\");\n",
		},
		context.temp_allocator,
	)
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, source)
	testing.expectf(t, p.c.error_count == 0, "expected no diagnostics, got %d", p.c.error_count)
}

// A library path decodes as an import path does, so an escape cannot hide
// `system:` from the linker's test.
@(test)
foreign_import_path_is_decoded :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, `package main;
foreign import k "sys\x74em:kernel32.lib";`)
	testing.expectf(t, p.c.error_count == 0, "expected no diagnostics, got %d", p.c.error_count)
	if !testing.expect(t, len(p.f.items) == 1, "the foreign import was not retained") {
		return
	}
	item, ok := p.f.items[0].(^Item_Foreign_Import)
	testing.expectf(t, ok && item.path == "system:kernel32.lib", "the path was not decoded: %q", item.path)
}

@(test)
parser_recovery_retains_nodes :: proc(t: ^testing.T) {
	text := `package main;
import ;
main :: proc() {
	x := 1 + ;
	sink(2);
}`
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, text)
	c, f := &p.c, &p.f

	testing.expectf(t, c.error_count == 2, "expected two diagnostics, got %d", c.error_count)
	if !testing.expectf(t, len(f.items) == 2, "expected the import and main declaration, got %d items", len(f.items)) {
		return
	}
	_, first_is_import := f.items[0].(^Item_Import)
	_, second_is_decl := f.items[1].(^Decl)
	testing.expect(t, first_is_import, "the malformed import was not retained")
	if !testing.expect(t, second_is_decl, "recovery did not reach the following main declaration") {
		return
	}
	body := main_body(f)
	if !testing.expectf(t, body != nil && len(body.stmts) == 2, "expected the declaration plus the following call") {
		return
	}
	broken, first_is_decl := body.stmts[0].(^Decl)
	_, second_is_expr := body.stmts[1].(^Stmt_Expr)
	testing.expect(t, first_is_decl, "the broken declaration was not retained")
	testing.expect(t, first_is_decl && broken.has_error, "the broken declaration was not marked")
	testing.expect(t, second_is_expr, "delimiter-aware recovery lost the following statement")
}

@(test)
empty_defer_is_rejected_without_reaching_the_checker_as_nil :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
main :: proc() {
	defer ;
	x := 1;
}`)
	if !testing.expectf(t, p.c.error_count == 1, "expected one diagnostic, got %d", p.c.error_count) {
		report(&p.c)
		return
	}
	testing.expect(t, p.c.diagnostics[0].code == "L0216", "empty defer produced the wrong diagnostic")
	body := main_body(&p.f)
	if !testing.expect(t, body != nil && len(body.stmts) == 2, "empty defer swallowed the following statement") {
		return
	}
	deferred, ok := body.stmts[0].(^Stmt_Defer)
	testing.expect(t, ok && deferred.stmt != nil, "empty defer was retained as a clean nil statement")
}

@(test)
delimiter_failures_mark_retained_nodes :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, `package main;
zero: int
A :: [^int;
B :: [dynamic int;
C :: [?int;
sentinel :: 1;
`)
	if !testing.expectf(t, p.c.error_count == 4, "expected four diagnostics, got %d", p.c.error_count) {
		return
	}
	if !testing.expectf(t, len(p.f.items) == 5, "recovery retained %d declarations", len(p.f.items)) {
		return
	}
	for item, index in p.f.items[:4] {
		decl, ok := item.(^Decl)
		testing.expectf(t, ok && decl.has_error, "malformed declaration %d was not marked", index)
	}
}

@(test)
source_utf8_validation :: proc(t: ^testing.T) {
	invalid_bytes := []u8{0xf0, 0x28, 0x8c, 0x28}
	invalid := transmute(string)invalid_bytes
	valid, bad_offset := valid_utf8(invalid)
	testing.expect(t, !valid, "invalid UTF-8 was accepted")
	testing.expectf(t, bad_offset == 0, "expected the invalid sequence at byte 0, got %d", bad_offset)

	replacement_bytes := []u8{0xef, 0xbf, 0xbd}
	replacement_character := transmute(string)replacement_bytes
	valid, _ = valid_utf8(replacement_character)
	testing.expect(t, valid, "a valid encoded U+FFFD was rejected")
}

// A node's span ends at the last token *consumed*, never at the one an
// `expect` tripped over — otherwise a declaration missing its `;` would claim
// the construct that follows it.
@(test)
spans_end_at_the_last_consumed_token :: proc(t: ^testing.T) {
	text := `package main;

main :: proc() {
	x := 1
	sink(2);
}
`
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, text)
	c, f := &p.c, &p.f

	testing.expectf(t, c.error_count == 1, "expected one diagnostic, got %d", c.error_count)
	body := main_body(f)
	if !testing.expectf(
		t,
		body != nil && len(body.stmts) == 2,
		"expected the declaration and the following call",
	) {
		return
	}
	broken := body.stmts[0].(^Decl)
	testing.expectf(
		t,
		text[broken.span.lo:broken.span.hi] == "x := 1",
		"span reaches past the declaration: %q",
		text[broken.span.lo:broken.span.hi],
	)
}

// `Constant_Decl` binds one `Identifier` and has no `Storage_Modifier` or
// `via`; `Variable_Decl` is the one that takes a list.
@(test)
constants_bind_one_plain_name :: proc(t: ^testing.T) {
	text := `package main;

A, B :: 1;
bad: static int : 2;
`
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, text)
	c := &p.c

	if !testing.expectf(t, c.error_count == 2, "expected two diagnostics, got %d", c.error_count) {
		return
	}
	testing.expectf(t, c.diagnostics[0].code == "L0233", "unexpected code %s", c.diagnostics[0].code)
	testing.expectf(t, c.diagnostics[1].code == "L0234", "unexpected code %s", c.diagnostics[1].code)
}

// Level 2 is non-associative: a range takes exactly two endpoints.
@(test)
range_does_not_chain :: proc(t: ^testing.T) {
	text := `package main;

main :: proc() {
	x := 1 ..< 2 ..< 3;
	sink(4);
}
`
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, text)
	c, f := &p.c, &p.f

	if !testing.expectf(t, c.error_count == 1, "expected one diagnostic, got %d", c.error_count) {
		return
	}
	testing.expectf(t, c.diagnostics[0].code == "L0223", "unexpected code %s", c.diagnostics[0].code)

	body := main_body(f)
	if !testing.expectf(
		t,
		body != nil && len(body.stmts) == 2,
		"recovery lost the statement after the bad range",
	) {
		return
	}
	_, sentinel_survived := body.stmts[1].(^Stmt_Expr)
	testing.expect(t, sentinel_survived, "the statement after the bad range did not survive recovery")
}

// `(((x` then `segments` times `count` copies of `step` and a `)`.
@(private = "file")
parenthesized_segments :: proc(step: string, segments, count: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package main;\n\nmain :: proc() {\n\t_ = ")
	strings.write_string(&b, strings.repeat("(", segments, context.temp_allocator))
	strings.write_string(&b, "x")
	for _ in 0 ..< segments {
		strings.write_string(&b, strings.repeat(step, count, context.temp_allocator))
		strings.write_string(&b, ")")
	}
	strings.write_string(&b, ";\n}\n")
	return strings.to_string(b)
}

// Deep parentheses, operator chains, prefix runs, a type name's selector
// chain, bare blocks, and chains built on parenthesized ones or on a literal's
// reused type each give one L0222.
@(test)
parser_depth_is_bounded :: proc(t: ^testing.T) {
	sources := []string {
		strings.concatenate(
			{
				"package main;\n\nmain :: proc() {\n",
				strings.repeat("{", 10_000, context.temp_allocator),
				strings.repeat("}", 10_000, context.temp_allocator),
				"\n}\n",
			},
			context.temp_allocator,
		),
		strings.concatenate(
			{
				"package main;\n\nmain :: proc() {\n\tf(",
				strings.repeat("[1]", 1_500, context.temp_allocator),
				"int{}",
				strings.repeat(".a", 1_500, context.temp_allocator),
				");\n}\n",
			},
			context.temp_allocator,
		),
		strings.concatenate(
			{"package main;\n\nmain :: proc() {\n\tx := ", strings.repeat("(", 10_000, context.temp_allocator), "1;\n}\n"},
			context.temp_allocator,
		),
		strings.concatenate(
			{"package main;\n\nmain :: proc() {\n\tx := 1", strings.repeat(" + 1", 10_000, context.temp_allocator), ";\n}\n"},
			context.temp_allocator,
		),
		strings.concatenate(
			{"package main;\n\nmain :: proc() {\n\tx := ", strings.repeat("!", 10_000, context.temp_allocator), "true;\n}\n"},
			context.temp_allocator,
		),
		strings.concatenate(
			{
				"package main;\n\nmain :: proc() {\n\tforeach (",
				strings.repeat("(", 10_000, context.temp_allocator),
				"value",
				strings.repeat(")", 10_000, context.temp_allocator),
				" in values) { }\n}\n",
			},
			context.temp_allocator,
		),
		strings.concatenate(
			{"package main;\n\nmain :: proc() {\n\tx: T", strings.repeat(".a", 10_000, context.temp_allocator), " = {};\n}\n"},
			context.temp_allocator,
		),
		// Each parenthesized segment stays under the limit, but a chain built on
		// one is as deep as both.
		parenthesized_segments(".a", 5, 1_000),
		parenthesized_segments(" + x", 5, 1_000),
	}

	for text in sources {
		c := test_compiler(text)
		defer destroy_compilation(&c)
		tokens := lex(&c, 0)
		defer delete(tokens)
		f := parse(&c, 0, tokens)
		defer destroy_ast(&f)

		if !testing.expectf(t, c.error_count == 1, "expected one diagnostic, got %d", c.error_count) {
			continue
		}
		testing.expectf(
			t,
			c.diagnostics[0].code == "L0222",
			"deep nesting was not reported as a nesting limit",
		)
		for token in tokens {
			testing.expectf(t, int(token.hi) <= len(text), "token extends beyond the source")
		}
		dump := ast_dump(&f)
		defer delete(dump)
		testing.expect(t, len(dump) > 0, "a depth-limited tree did not dump")
	}
}

// Runs `body` with no more than `left` bytes of this thread's stack below it.
@(private = "file")
with_stack_left :: proc(t: ^testing.T, left: uintptr, body: proc(t: ^testing.T)) {
	used: [64 * 1024]u8
	if stack_remaining() > left {
		with_stack_left(t, left, body)
	} else {
		body(t)
	}
	// Read after the call, so it is no tail call and the frame stays.
	testing.expect(t, used[len(used) - 1] == 0)
}

// With less stack than the full limit needs, as under a Linux hard limit, the
// limit is lower: what it accepts still compiles, and what it refuses is
// reported rather than a dead process.
@(test)
the_nesting_limit_follows_the_stack_left :: proc(t: ^testing.T) {
	with_stack_left(t, 8 * 1024 * 1024, proc(t: ^testing.T) {
		nested :: proc(calls: int) -> string {
			return strings.concatenate(
				{
					"package main;\nid :: proc(v: int) -> int { return v; }\nmain :: proc() { x := ",
					strings.repeat("id(", calls, context.temp_allocator), "3",
					strings.repeat(")", calls, context.temp_allocator), "; }\n",
				},
				context.temp_allocator,
			)
		}
		// A call costs two levels, one for itself and one for its argument.
		accepted: Checked
		check_for_emission(&accepted, nested(240))
		defer destroy_checked(&accepted)
		if testing.expect_value(t, accepted.c.error_count, 0) {
			finalize_semantics(&accepted.c)
			_, emitted := emit_llvm_module(&accepted.c)
			testing.expect(t, emitted, "nesting under the lowered limit did not emit")
		}

		refused := test_compiler(nested(1_000))
		defer destroy_compilation(&refused)
		tokens := lex(&refused, 0)
		defer delete(tokens)
		f := parse(&refused, 0, tokens)
		defer destroy_ast(&f)
		if testing.expect_value(t, len(refused.diagnostics), 1) {
			testing.expect_value(t, refused.diagnostics[0].code, "L0222")
			testing.expect_value(t, len(refused.diagnostics[0].notes), 1)
		}
	})
}

// A postfix and a binary operator each add one level to the spine they extend,
// so on the same operand both reach the nesting limit at the same length. A
// postfix chain counted one level past its last node, which left a binary
// operator built on it one level less room.
@(test)
postfix_and_binary_spines_count_alike :: proc(t: ^testing.T) {
	longest := proc(operand, step: string) -> int {
		fits := proc(operand, step: string, count: int) -> bool {
			text := strings.concatenate(
				{
					"package main;\n\nmain :: proc() {\n\t_ = ",
					operand,
					strings.repeat(step, count, context.temp_allocator),
					";\n}\n",
				},
				context.temp_allocator,
			)
			c := test_compiler(text)
			defer destroy_compilation(&c)
			tokens := lex(&c, 0)
			defer delete(tokens)
			f := parse(&c, 0, tokens)
			defer destroy_ast(&f)
			return c.error_count == 0
		}
		lo, hi := 1, 10_000
		for lo < hi {
			middle := (lo + hi + 1) / 2
			if fits(operand, step, middle) { lo = middle } else { hi = middle - 1 }
		}
		return lo
	}
	segment := strings.concatenate({"(x", strings.repeat(".a", 100, context.temp_allocator), ")"}, context.temp_allocator)
	for operand, index in ([]string{"x", segment}) {
		postfix, binary := longest(operand, ".a"), longest(operand, " + x")
		testing.expectf(
			t, postfix == binary,
			"on %s, a postfix chain reaches %d levels and a binary one %d",
			index == 0 ? "a name" : "a parenthesized chain", postfix, binary,
		)
	}
}

// Every frame of this recursion is fat with nesting, so the stack runs out well
// before the call-depth limit; that must be a diagnostic, not a dead process.
@(test)
evaluation_runs_out_of_stack_cleanly :: proc(t: ^testing.T) {
	text := strings.concatenate(
		{
			"package main;\nDEEP :: fat_frames(250);\nfat_frames :: proc(n: int) -> int {\n\tif (n == 0) { return 0; }\n\treturn ",
			strings.repeat("1 + (", 500, context.temp_allocator),
			"fat_frames(n - 1)",
			strings.repeat(")", 500, context.temp_allocator),
			";\n}\nmain :: proc() { }\n",
		},
		context.temp_allocator,
	)
	p: Checked
	check_source(&p, text)
	defer destroy_checked(&p)
	out_of_stack := false
	for d in p.c.diagnostics {
		out_of_stack ||= d.code == "L0342" && strings.contains(d.message, "ran out of stack")
	}
	testing.expect(t, out_of_stack, "deep evaluation was not stopped by the stack guard")
}

@(test)
bare_types_are_not_expressions :: proc(t: ^testing.T) {
	invalid_text := `package main;

Bad :: struct($T: type) where ^T { }

main :: proc() {
	a := ^int;
	b := type;
	c := proc();
	sink(1);
}
`
	invalid := test_compiler(invalid_text)
	defer destroy_compilation(&invalid)
	invalid_tokens := lex(&invalid, 0)
	defer delete(invalid_tokens)
	invalid_file := parse(&invalid, 0, invalid_tokens)
	defer destroy_ast(&invalid_file)

	if testing.expectf(t, invalid.error_count == 4, "expected four diagnostics, got %d", invalid.error_count) {
		for diagnostic in invalid.diagnostics {
			testing.expectf(t, diagnostic.code == "L0220", "unexpected code %s", diagnostic.code)
		}
	}
	body := main_body(&invalid_file)
	testing.expectf(
		t,
		body != nil && len(body.stmts) == 4,
		"recovery lost the statement after invalid type expressions",
	)

	valid_text := `package main;

main :: proc() {
	f(^int, []int, proc(), []int{1});
}
`
	valid := test_compiler(valid_text)
	defer destroy_compilation(&valid)
	valid_tokens := lex(&valid, 0)
	defer delete(valid_tokens)
	valid_file := parse(&valid, 0, valid_tokens)
	defer destroy_ast(&valid_file)
	testing.expectf(t, valid.error_count == 0, "type arguments produced %d diagnostics", valid.error_count)
}

@(test)
attributes_parse_on_referenced_blocks :: proc(t: ^testing.T) {
	text := `package main;

worker :: proc() @(cold) {
	if (ready) @(hot) { } else @(cold) { }
	for (ready) @(hot) { }
	when (ready) @(hot) { } else @(cold) when (other) @(hot) { } else @(cold) { }
}
`
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, text)
	c := &p.c
	testing.expectf(t, c.error_count == 0, "attributed blocks produced %d diagnostics", c.error_count)
}

@(test)
missing_list_separators_are_diagnosed :: proc(t: ^testing.T) {
	text := `package main;

main :: proc() {
	a := f(1 2);
	b := Point{1 2};
	sink(3);
}
`
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, text)
	c, f := &p.c, &p.f

	if testing.expectf(t, c.error_count == 2, "expected two diagnostics, got %d", c.error_count) {
		for diagnostic in c.diagnostics {
			testing.expectf(t, diagnostic.code == "L0253", "unexpected code %s", diagnostic.code)
		}
	}
	body := main_body(f)
	testing.expectf(
		t,
		body != nil && len(body.stmts) == 3,
		"recovery lost the statement after malformed lists",
	)
}

// An empty group names nothing, which is the error. The trailing comma is not:
// grammar.md gives every delimited list a `","?`, and an attribute group is one.
@(test)
attribute_groups_require_elements :: proc(t: ^testing.T) {
	text := `package main;

main :: proc() {
	@() x := 1;
	@(cold,) y := 2;
	@(a b) z := 3;
	sink(4);
}
`
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, text)
	c, f := &p.c, &p.f

	if testing.expectf(t, c.error_count == 2, "expected two diagnostics, got %d", c.error_count) {
		testing.expectf(t, c.diagnostics[0].code == "L0249", "unexpected code %s", c.diagnostics[0].code)
		// A missing separator, like every other delimited list.
		testing.expectf(t, c.diagnostics[1].code == "L0253", "unexpected code %s", c.diagnostics[1].code)
	}
	body := main_body(f)
	testing.expectf(
		t,
		body != nil && len(body.stmts) == 4,
		"recovery lost a statement after a malformed attribute group",
	)
}

@(test)
where_recovery_does_not_consume_the_body :: proc(t: ^testing.T) {
	text := `package main;
Bad :: struct($T: type) where { }
sentinel :: proc() { }
`
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, text)
	c, f := &p.c, &p.f

	testing.expectf(t, c.error_count == 1, "expected one diagnostic, got %d", c.error_count)
	if !testing.expectf(t, len(f.items) == 2, "recovery lost the sentinel declaration") {
		return
	}
	sentinel, ok := f.items[1].(^Decl)
	testing.expect(t, ok, "the recovered sentinel is not a declaration")
	if ok && testing.expect(t, len(sentinel.names) == 1, "the sentinel declaration has no name") {
		testing.expectf(t, sentinel.names[0].text == "sentinel", "recovered %s instead of sentinel", sentinel.names[0].text)
	}
}

// grammar.md bars composite literals only at a `where` clause's top level, not
// inside a nested block.
@(test)
a_where_clause_restricts_only_its_own_top_level :: proc(t: ^testing.T) {
	text := `package main;
Cfg :: struct { a: int }
nested :: proc() -> int where proc() { c := Cfg{a = 1}; } { return 1; }
header :: proc() -> int where proc() { if (a) { } } == Cfg { return 1; }
top_level :: proc() -> int where Cfg { return 1; }
`
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, text)
	c, f := &p.c, &p.f

	testing.expectf(
		t,
		c.error_count == 0,
		"expected no diagnostics, got %d, first: %s",
		c.error_count,
		c.error_count > 0 ? c.diagnostics[0].message : "",
	)
	testing.expectf(t, len(f.items) == 4, "the clause swallowed a declaration: %d items", len(f.items))
}

// A bad element costs one diagnostic; the list resumes at the next element and
// the following declaration survives.
@(test)
member_lists_recover_at_the_next_element :: proc(t: ^testing.T) {
	cases := []struct {
		body: string,
		code: string,
	}{
		{"S :: struct { a: int b: int }", "L0253"},
		{"S :: struct { a: int, 123, b: int }", "L0241"},
		{"U :: union { a: int b: int }", "L0253"},
		{"U :: union { a: int, 123, b: int }", "L0239"},
		{"E :: enum { A B }", "L0253"},
		{"G :: proc { a b };", "L0253"},
		{"f :: proc(a: int b: int) {}", "L0253"},
		{"S :: struct($T: type $U: type) { a: T }", "L0253"},
		{"I :: interface($Self: type) { (a: Self b: Self) a == b -> bool; }", "L0253"},
	}
	for k in cases {
		text := strings.concatenate({"package main;\n", k.body, "\nsentinel :: proc() { }\n"})
		defer delete(text)
		c := test_compiler(text)
		defer destroy_compilation(&c)
		tokens := lex(&c, 0)
		defer delete(tokens)
		f := parse(&c, 0, tokens)
		defer destroy_ast(&f)

		if !testing.expectf(
			t,
			c.error_count == 1,
			"%s: expected one diagnostic, got %d",
			k.body,
			c.error_count,
		) {
			continue
		}
		testing.expectf(
			t,
			c.diagnostics[0].code == k.code,
			"%s: expected %s, got %s",
			k.body,
			k.code,
			c.diagnostics[0].code,
		)
		if !testing.expectf(
			t,
			len(f.items) == 2,
			"%s: recovery lost the sentinel declaration",
			k.body,
		) {
			continue
		}
		// The list is short a member, so the node must carry the error.
		d, is_decl := f.items[0].(^Decl)
		if !testing.expectf(t, is_decl && len(d.values) == 1, "%s: no declared value", k.body) {
			continue
		}
		testing.expectf(
			t,
			expr_has_error(d.values[0]),
			"%s: the recovered node does not carry the error",
			k.body,
		)
	}
}

// A nested body's `}` does not close the outer one, so the stray `)` is
// reported once.
@(test)
an_unclosed_body_still_resynchronises :: proc(t: ^testing.T) {
	cases := []string{
		"S :: struct { a: struct { b: int } )",
		"S :: struct { a: enum { A } )",
		"S :: struct { a: union { b: int } )",
	}
	for body in cases {
		text := strings.concatenate({"package main;\n", body, "\n"})
		defer delete(text)
		c := test_compiler(text)
		defer destroy_compilation(&c)
		tokens := lex(&c, 0)
		defer delete(tokens)
		f := parse(&c, 0, tokens)
		defer destroy_ast(&f)

		if !testing.expectf(t, c.error_count == 1, "%s: expected one diagnostic, got %d", body, c.error_count) {
			continue
		}
		testing.expectf(
			t,
			c.diagnostics[0].code == "L0239",
			"%s: expected L0239, got %s",
			body,
			c.diagnostics[0].code,
		)
	}
}

// A stray `}` inside a list must not swallow the rest of it.
@(test)
list_recovery_survives_a_stray_brace :: proc(t: ^testing.T) {
	text := `package main;
main :: proc() {
	a := f(1 g(}) , 4);
}
`
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, text)
	c, f := &p.c, &p.f

	testing.expectf(t, c.error_count == 1, "expected one diagnostic, got %d", c.error_count)

	body := main_body(f)
	if !testing.expect(t, body != nil && len(body.stmts) == 1, "the statement did not survive") {
		return
	}
	d, is_decl := body.stmts[0].(^Decl)
	if !testing.expect(t, is_decl && len(d.values) == 1, "the initializer did not survive") {
		return
	}
	call, is_call := d.values[0].(^Expr_Call)
	if !testing.expect(t, is_call, "the initializer is not a call") {
		return
	}
	// The second argument is what the runaway scan used to eat.
	testing.expectf(t, len(call.args) == 2, "recovered %d arguments, expected 2", len(call.args))
}

// Rejected candidates are cached, so a repeated call costs no new instance.
@(test)
rejected_generic_candidates_are_negative_cached :: proc(t: ^testing.T) {
	text := `package main;
large :: proc(values: [$N]int) -> int where N > 5 { return N; }
small :: proc(values: [2]int) -> int { return 2; }
choose :: proc{large, small};
sink :: proc(value: int) {}
main :: proc() {
	sink(choose([2]int{}));
	sink(choose([2]int{}));
	sink(choose([6]int{1, 2, 3, 4, 5, 6}));
}`
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, text, "main")
	validate_executable(&p.c, p.pkg)

	testing.expectf(t, p.c.error_count == 0, "negative generic cache produced %d diagnostics", p.c.error_count)
	testing.expectf(
		t,
		p.c.instantiation_count == 2 + BOOTSTRAP_INSTANCES,
		"one rejected and one selected unique entry should consume the budget, found %d",
		p.c.instantiation_count,
	)
	testing.expectf(t, len(p.c.instances) == 2 + BOOTSTRAP_INSTANCES, "expected one rejected and one successful cache entry, found %d", len(p.c.instances))
}

// Tokens, spans and line starts hold a byte offset in a `u32`, so a longer
// source is refused before anything indexes it.
@(test)
source_loader_refuses_offsets_a_u32_cannot_hold :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	// Only the length is read. The refused bytes are freed, which ignores the
	// length the slice claims.
	data := make([]u8, 1)
	_, loaded := add_loaded_source(&c, "huge.loke", mem.slice_ptr(raw_data(data), int(max(u32)) + 1))
	testing.expect(t, !loaded, "an oversized source was registered")
	testing.expectf(t, len(c.diagnostics) == 1 && c.diagnostics[0].code == "L0004", "expected L0004, got %v", c.diagnostics[:])
	testing.expect_value(t, len(c.sources), 0)
}

@(test)
compilation_destruction_releases_owned_front_end_state :: proc(t: ^testing.T) {
	c: Compiler
	source, loaded := load_source(&c, "examples/hello.loke")
	if !testing.expect(t, loaded, "could not load the lifecycle fixture") {
		destroy_compilation(&c)
		return
	}
	tokens := lex(&c, source)
	file := new(File)
	file^ = parse(&c, source, tokens)
	delete(tokens)
	append(&c.parsed_files, file)
	errorf(&c, file.package_span, "L9999", "owned diagnostic")
	add_notef(&c, file.package_span, "owned note")
	testing.expect(t, len(c.parsed_files) == 1, "parsed file was not registered with the compilation")
	testing.expect(t, len(c.sources) == 1, "source buffer was not registered with the compilation")
	testing.expect(t, len(c.diagnostics) == 1, "diagnostic was not registered with the compilation")

	destroy_compilation(&c)
	testing.expect(t, !c.semantic_initialized, "semantic arena remained initialized")
	testing.expect(t, len(c.parsed_files) == 0, "parsed-file ownership survived destruction")
	testing.expect(t, len(c.sources) == 0, "source ownership survived destruction")
	testing.expect(t, len(c.diagnostics) == 0, "diagnostic ownership survived destruction")
	// Destruction is intentionally idempotent for early-return paths in callers.
	destroy_compilation(&c)
}

// `core:sync` names the `Memory_Order` that `base:runtime` declares. When that
// declaration is missing or malformed the type never arrives, and binding the
// name to `<invalid>` anyway would report every use as a broken member of a type
// that exists.
@(test)
an_unresolved_contributed_type_binds_nothing :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	k := Checker{c = &c}
	id := new_package(&c, "sync", STD_SYNC)
	pkg := package_of(&c, id)
	pkg.scope = new_scope(&c, build_universe(&c), .Package)

	// No `base:runtime` was prepared, so `memory_order_type` cannot answer.
	contribute_standard_members(&k, pkg)
	_, bound := pkg.scope.names[intern_identifier(&c, "Memory_Order")]
	testing.expect(t, !bound, "an unresolved `Memory_Order` was bound anyway")
	// The rest of the arm still lands: one missing type is not a failed package.
	_, atomics := pkg.scope.names[intern_identifier(&c, "atomic_load")]
	testing.expect(t, atomics, "the atomic intrinsics were skipped with it")
}

// design.md "Widening by label": a union that does not widen names the
// alternative it lacks, a payload type that differs, or that only anonymous
// unions widen.
@(test)
a_failed_widening_names_the_alternative :: proc(t: ^testing.T) {
	p: Checked
	check_source(&p, `package main;
Named :: union { a: int, b: string }
missing :: proc(s: (a: int | b: string)) -> (a: int | c:) { return s; }
retyped :: proc(s: (a: int | b: string)) -> (a: int | b: int) { return s; }
named :: proc(s: (a: int | b: string)) -> Named { return s; }
main :: proc() {}
`)
	defer destroy_checked(&p)
	if !testing.expect_value(t, len(p.c.diagnostics), 3) { report(&p.c); return }
	wanted := [3]string{
		"`(a: int | c:)` has no alternative `b`",
		"`b` here carries `string`, but in `(a: int | b: int)` it carries `int`",
		"only an anonymous union widens, and only into another anonymous union",
	}
	for diagnostic, index in p.c.diagnostics {
		testing.expect_value(t, diagnostic.code, "L0310")
		if testing.expect_value(t, len(diagnostic.notes), 1) {
			testing.expect_value(t, diagnostic.notes[0].message, wanted[index])
		}
	}
}

// design.md "Iteration adapters": a `foreach` takes apart no adapter below
// `copied()`, so the copy a mutably walking `reversed()` under it makes advises
// writing `copied()` first, which borrows the source. A stored `reversed()` keeps
// the advice to write a `foreach` over the call. The `.expected` format of
// tests/err pins no notes, so these are pinned here.
@(test)
an_adapter_under_copied_advises_copied_first :: proc(t: ^testing.T) {
	p: Checked
	parse_source(&p, `package main;
Cursor :: struct { at: int }
impl Cursor { next :: proc(self: inout Cursor) -> Option(^mut int) { return .none; } }
Walks_Back :: struct { owned: [dynamic]int }
impl Walks_Back {
	Element :: int;
	Iterator :: Cursor;
	Mut_Iterator :: Cursor;
	iter :: proc(self) -> Cursor { return {0}; }
	iter_reverse :: proc(self) -> Cursor { return {0}; }
	iter_mut :: proc(self) -> Cursor { return {0}; }
	iter_mut_reverse :: proc(self) -> Cursor { return {0}; }
}
main :: proc() {
	walks := Walks_Back{};
	foreach (value in walks.reversed().copied()) { _ = value; }
	view := walks.reversed();
	foreach (value in view) { _ = value; }
}
`)
	defer destroy_checked(&p)
	p.c.copy_cost_enabled, p.c.copy_cost_threshold = true, 512
	check_parsed(&p)
	if !testing.expect_value(t, len(p.c.diagnostics), 2) { report(&p.c); return }
	wanted := [2]string{
		"write `copied()` before this adapter: it borrows the source, and this adapter over it copies nothing",
		"a `foreach` written over the adapter call makes no copy",
	}
	for diagnostic, index in p.c.diagnostics {
		testing.expect_value(t, diagnostic.code, "L0507")
		if testing.expect(t, len(diagnostic.notes) > 0) {
			testing.expect_value(t, diagnostic.notes[len(diagnostic.notes) - 1].message, wanted[index])
		}
	}
}

// A speculative check reports, rolls back, and must leave the compilation
// exactly as it found it — including `error_count`, which decides the exit code.
@(test)
truncating_diagnostics_restores_the_error_count :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	errorf(&c, NO_SPAN, "L9999", "kept")
	mark := len(c.diagnostics)
	errorf(&c, NO_SPAN, "L9998", "speculative")
	warnf(&c, NO_SPAN, "L9997", "speculative warning")
	add_notef(&c, NO_SPAN, "speculative note")

	truncate_diagnostics(&c, mark)
	testing.expectf(t, len(c.diagnostics) == 1, "expected one diagnostic, got %d", len(c.diagnostics))
	testing.expectf(t, c.error_count == 1, "the rollback left the error count at %d", c.error_count)

	// A warning never raised the count, so dropping it must not lower it.
	mark = len(c.diagnostics)
	warnf(&c, NO_SPAN, "L9997", "only a warning")
	truncate_diagnostics(&c, mark)
	testing.expectf(t, c.error_count == 1, "dropping a warning changed the error count to %d", c.error_count)
}

// Odin maps need cache-line-aligned allocations, and `append`/`make` swallow a
// refused oversized block, so the arena must honour alignment and any size.
@(test)
semantic_arena_serves_maps_and_large_blocks :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)

	// Odd sizes, so a bump allocator that is not rounding is off the boundary by
	// the second allocation rather than by luck.
	for size in ([?]int{1, 17, 63, 65, 200}) {
		block, err := mem.alloc_bytes(size, runtime.MAP_CACHE_LINE_SIZE, c.semantic_allocator)
		testing.expectf(t, err == nil, "semantic arena refused %d bytes: %v", size, err)
		testing.expectf(
			t,
			uintptr(raw_data(block)) % runtime.MAP_CACHE_LINE_SIZE == 0,
			"a %d-byte allocation came back %d-aligned; maps on this arena will crash",
			size,
			uintptr(raw_data(block)) % runtime.MAP_CACHE_LINE_SIZE,
		)
	}

	// Well past any block size an arena is likely to be configured with.
	for size in ([?]int{64 * 1024, 1 << 20, 8 << 20}) {
		block, err := mem.alloc_bytes(size, allocator = c.semantic_allocator)
		testing.expectf(t, err == nil, "semantic arena refused a %d-byte block: %v", size, err)
		testing.expectf(t, len(block) == size, "semantic arena returned %d of %d bytes", len(block), size)
	}

	// The stores themselves: growth is what reallocates, so push well past the
	// initial capacity rather than trusting a single insert.
	before := len(c.identifier_names)
	for i in 0 ..< 4096 {
		intern_identifier(&c, fmt.tprintf("name%d", i))
	}
	testing.expect(t, len(c.identifier_names) == before + 4096, "identifier interning lost entries")
	for i in 0 ..< 4096 {
		id := new_symbol(&c, Symbol{name = intern_identifier(&c, fmt.tprintf("sym%d", i))})
		testing.expectf(t, symbol_of(&c, id) != nil, "symbol %d was given an ID it was never stored under", i)
	}
}

// A table of members gives those of a name in its order, and once one has taken the
// place of another that one, whether it is long enough for an index or not.
@(test)
members_are_found_by_name_in_their_order :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)
	k := Checker{c = &c}
	names: [7]Identifier_Id
	for &name, index in names { name = intern_identifier(&c, fmt.tprintf("member%d", index)) }
	expect_scanned :: proc(t: ^testing.T, c: ^Compiler, table: []Symbol_Id, names: []Identifier_Id) {
		for name in names {
			it := members_of_name(c, table, name)
			for member in table {
				if symbol_of(c, member).name != name { continue }
				found, ok := next_of_name(c, &it)
				testing.expect(t, ok && found == member)
			}
			_, more := next_of_name(c, &it)
			testing.expect(t, !more)
		}
	}
	for count in ([]int{1, INDEXED_MEMBERS - 1, INDEXED_MEMBERS, 3 * INDEXED_MEMBERS}) {
		members := make([]Symbol_Id, count, context.temp_allocator)
		// The last name has no member.
		for &member, index in members { member = new_symbol(&c, Symbol{name = names[index * index % 11 % 6], kind = .Proc}) }
		type := new_type(&c, Type_Info{kind = .Struct})
		install_impl_members(&k, .Impl, type, members, INVALID_PACKAGE)
		table := impl_member_table(&k, .Impl, type, INVALID_PACKAGE)
		expect_scanned(t, &c, table, names[:])
		replace_impl_member(&k, .Impl, type, INVALID_PACKAGE, table[count / 2], new_symbol(&c, Symbol{name = names[6], kind = .Proc}))
		expect_scanned(t, &c, impl_member_table(&k, .Impl, type, INVALID_PACKAGE), names[:])
	}
}

// A slot's signature may ask for a member of the `dyn` type whose slots are being made, long
// enough for an index by then. The members made after it are found as well.
@(test)
members_made_after_a_table_was_searched_are_found :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	slots, methods := strings.builder_make(), strings.builder_make()
	for index in 0 ..= INDEXED_MEMBERS {
		fmt.sbprintfln(&slots, "\tslot s%d: proc(self) -> int;", index)
		fmt.sbprintfln(&methods, "\ts%d :: proc(self) -> int {{ return %d; }}", index, index)
	}
	source := fmt.tprintf(`package main;
First :: struct($T: type) {{ at: type_of(T.s0) }}
Many :: interface($Self: type) {{
%s	slot asks: proc(self, first: First(dyn Many)) -> int;
	slot late: proc(self) -> int;
}}
Value :: struct {{ a: int }}
impl Value {{
%s	asks :: proc(self, first: First(dyn Many)) -> int {{ return 1; }}
	late :: proc(self) -> int {{ return 1; }}
}}
use :: proc(view: dyn Many) -> int {{ return view.late() + (dyn Many).late(view); }}
main :: proc() {{ value := Value{{1}}; _ = use((dyn Many)(&value)); }}
`, strings.to_string(slots), strings.to_string(methods))
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, source)
	if !testing.expect_value(t, p.c.error_count, 0) { report(&p.c) }
}

// A worklist holds each item at most once, so its storage is the item count
// however often two items wake each other before it drains, in either order.
@(test)
worklist_storage_is_bounded_by_its_item_count :: proc(t: ^testing.T) {
	for latest_first in ([]bool{false, true}) {
		list := worklist_make(3, context.temp_allocator, latest_first)
		worklist_wake_all(&list, []int{0, 1})
		worklist_wake(&list, 1)
		for round in 0 ..< 1000 {
			item, ok := worklist_pop(&list)
			// Two live items alternate from the front, and the latest is taken again.
			testing.expect(t, ok && item == (latest_first ? 1 : round % 2))
			worklist_wake(&list, item)
		}
		testing.expect_value(t, len(list.pending), 3)
		testing.expect_value(t, list.live, 2)
		worklist_wake(&list, 2)
		order: [3]int
		for &slot in order {
			slot, _ = worklist_pop(&list)
		}
		testing.expect_value(t, order, latest_first ? [3]int{2, 1, 0} : [3]int{0, 1, 2})
		_, more := worklist_pop(&list)
		testing.expect(t, !more, "a drained worklist handed out an item")
	}
	empty := worklist_make(0, context.temp_allocator)
	_, any := worklist_pop(&empty)
	testing.expect(t, !any, "a worklist of no items handed one out")
}

@(test)
ownership_worklist_converges_past_sixty_four_back_edges :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	fmt.sbprintln(&b, "package main;")
	fmt.sbprintln(&b, "@(move_only) Box :: struct { value: int }")
	fmt.sbprintln(&b, "impl Box { release :: hook(drop) proc(self: inout Box) {} }")
	fmt.sbprintln(&b, "main :: proc() {")
	fmt.sbprintln(&b, "x := Box{1};")
	for _ in 0 ..< 70 {
		fmt.sbprintln(&b, "for (true) {")
	}
	fmt.sbprintln(&b, "y := move(x);")
	fmt.sbprintln(&b, "break;")
	for depth := 69; depth >= 0; depth -= 1 {
		fmt.sbprintln(&b, "}")
		if depth > 0 {
			fmt.sbprintln(&b, "break;")
		}
	}
	fmt.sbprintln(&b, "sink(x.value);")
	fmt.sbprintln(&b, "}")
	fmt.sbprintln(&b, "sink :: proc(value: int) {}")

	p: Checked
	defer destroy_checked(&p)
	check_source(&p, strings.to_string(b))

	found := false
	for diagnostic in p.c.diagnostics {
		if diagnostic.code == "L0500" {
			found = true
			break
		}
	}
	testing.expect(t, found, "deep ownership flow stopped before reporting the moved-value use")
}

// Catches a driver enum rename silently changing a language-level member name.
@(test)
build_config_constants_follow_the_driver :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	source := `package main;
static_assert(LOKE_OPTIMIZATION_MODE == .Speed);
static_assert(LOKE_BUILD_MODE == .Obj);
static_assert(LOKE_LOG_LEVEL == .Warning);
static_assert(LOKE_VENDOR == .Loke);
static_assert(LOKE_VERSION == "0.11.0");
static_assert(LOKE_OPTIMIZATION_MODE == .None);
main :: proc() {}`
	parse_source(&p, source)
	p.c.opt_mode, p.c.build_mode, p.c.log_level = .Speed, .Obj, .Warning
	check_parsed(&p)
	// Only the deliberately false last assertion fails.
	false_assert := u32(strings.index(source, "static_assert(LOKE_OPTIMIZATION_MODE == .None"))
	ok := p.c.error_count == 1 && p.c.diagnostics[0].span.lo >= false_assert
	if !testing.expect(t, ok, "build config constants disagree with the driver") {
		report(&p.c)
	}
}

// A body checked during a compile-time call holds its diagnostics; the helper
// must report them as the compiler does.
@(test)
held_body_errors_reach_frontend_assertions :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
candidate :: proc(value: $T) -> int where calculate() { return 1; }
fallback :: proc(value: int) -> int { return 2; }
choose :: proc{candidate, fallback};
main :: proc() { _ = choose(1); }
calculate :: proc() -> bool {
    if (false) { x := 1; y := move(x); _ = x; }
    return true;
}
`)
	testing.expect_value(t, p.c.error_count, 1)
}

// Each nested procedure-literal argument is parsed once, not once per probe.
@(test)
nested_procedure_literal_arguments_parse_linearly :: proc(t: ^testing.T) {
	body := "sink();"
	for _ in 0 ..< 16 {
		body = strings.concatenate({"sink(proc() { ", body, " });"}, context.temp_allocator)
	}
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, strings.concatenate({"package main; main :: proc() { ", body, " }"}, context.temp_allocator))
	testing.expect_value(t, p.c.error_count, 0)
	testing.expect(t, p.f.arena.total_used < 1 << 20)
}

// An argument that reaches the depth limit is not parsed again at each argument
// around it, which took 2^n parses, and the limit is reported once.
@(test)
nested_arguments_past_the_depth_limit_parse_linearly :: proc(t: ^testing.T) {
	LEVELS :: 40
	NEGATIONS :: 2100 // past the limit at any stack size
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package main; main :: proc() { ")
	for _ in 0 ..< LEVELS {
		strings.write_string(&b, "sink(proc() { ")
	}
	strings.write_string(&b, "x = ")
	for _ in 0 ..< NEGATIONS {
		strings.write_byte(&b, '!')
	}
	strings.write_string(&b, "1;")
	for _ in 0 ..< LEVELS {
		strings.write_string(&b, " });")
	}
	strings.write_string(&b, " }")
	p: Checked
	defer destroy_checked(&p)
	parse_source(&p, strings.to_string(b))
	if testing.expect_value(t, p.c.error_count, 1) {
		testing.expect_value(t, p.c.diagnostics[0].code, "L0222")
	}
}

// Where parentheses reach the depth limit at a type in them, that a type may stand there
// does not hold for the statement after: `[]int;` is no expression at any depth before it.
@(test)
a_type_after_the_depth_limit_is_no_expression :: proc(t: ^testing.T) {
	for levels in 2040 ..< 2050 {
		opened, closed := strings.repeat("(", levels, context.temp_allocator), strings.repeat(")", levels, context.temp_allocator)
		p: Checked
		defer destroy_checked(&p)
		parse_source(&p, fmt.tprintf("package p; f :: proc() {{ x = %s[1]int{{}}%s; []int; }}", opened, closed))
		last := p.c.diagnostics[len(p.c.diagnostics) - 1]
		testing.expectf(t, last.code == "L0220", "%d levels: %s", levels, last.message)
	}
}

// A folded array literal's unwritten elements share one zero value, as
// `zero_const`'s elements do, rather than each building its own.
@(test)
unwritten_array_elements_share_one_zero :: proc(t: ^testing.T) {
	p: Checked
	check_source(&p, "package shared_zero;\nROWS :: [4][3]int{{1, 2, 3}};\n")
	defer destroy_checked(&p)
	testing.expect_value(t, len(p.c.diagnostics), 0)
	value := symbol_of(&p.c, symbol_named(t, &p, "ROWS", .Const)).const_value
	if !testing.expect_value(t, value.kind, Const_Kind.Aggregate) {
		return
	}
	rows := value.aggregate.elements
	if !testing.expect_value(t, len(rows), 4) {
		return
	}
	testing.expect(t, rows[1].aggregate == rows[2].aggregate && rows[2].aggregate == rows[3].aggregate, "unwritten rows were each built")
	testing.expect(t, rows[0].aggregate != rows[1].aggregate, "the written row was shared")
}

// A record type held by several fields is counted once for each, so a chain of
// records each holding the last twice has 2^n of them to count: the count stops
// at the budget, and a zero that is not built walks each record type once. An
// array of no elements takes none of what its element would.
@(test)
shared_record_chain_is_counted_within_the_budget :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package shared_records;\nR0 :: struct {}\n")
	for n in 1 ..= 64 {
		fmt.sbprintfln(&b, "R%d :: struct {{ a: R%d, b: R%d }}", n, n - 1, n - 1)
	}
	strings.write_string(&b, "Empty :: struct { none: [0]R64 }\n")
	p: Checked
	check_source(&p, strings.to_string(b))
	defer destroy_checked(&p)
	testing.expect_value(t, len(p.c.diagnostics), 0)
	c := &p.c
	type_named :: proc(t: ^testing.T, p: ^Checked, name: string) -> Type_Id {
		return symbol_of(&p.c, symbol_named(t, p, name, .Type)).type
	}

	deep := type_named(t, &p, "R64")
	testing.expect(t, const_exceeds_budget(c, deep))
	_, built := zero_const(c, deep)
	testing.expect(t, !built, "a zero past the budget was built")
	marker, representable := zero_const(c, deep, build = false)
	testing.expect(t, representable && marker.kind == .Aggregate)
	testing.expect(t, !const_exceeds_budget(c, type_named(t, &p, "Empty")))

	// `R3` is 15 constants: itself, and twice the 7 of `R2`.
	small, small_built := zero_const(c, type_named(t, &p, "R3"))
	if testing.expect(t, small_built && small.kind == .Aggregate) {
		testing.expect_value(t, len(small.aggregate.elements), 2)
	}

	// The budget is inclusive, and an array's count multiplies without overflow.
	testing.expect(t, !const_exceeds_budget(c, array_of(c, TYPE_U8, MAX_CONST_ELEMENTS)))
	testing.expect(t, const_exceeds_budget(c, array_of(c, TYPE_U8, MAX_CONST_ELEMENTS + 1)))
	testing.expect(t, const_exceeds_budget(c, array_of(c, array_of(c, TYPE_U8, max(u64)), max(u64))))
	testing.expect(t, !const_exceeds_budget(c, array_of(c, array_of(c, TYPE_U8, max(u64)), 0)))
}

// A snippet of a long line shows the part around the error, in whole characters.
@(test)
test_snippet_window :: proc(t: ^testing.T) {
	short := "x := # 2;"
	lo, hi := snippet_window(short, 5)
	testing.expect(t, lo == 0 && hi == len(short), "a short line is not shown whole")

	long := strings.repeat("é", 1000, context.temp_allocator)
	for at in ([]int{0, 2, 998, 1000, 1998, 2000}) {
		lo, hi = snippet_window(long, at)
		testing.expectf(t, lo <= at && at <= hi && hi - lo <= SNIPPET_BYTES + 2, "%d is not in %d..%d", at, lo, hi)
		testing.expectf(t, lo % 2 == 0 && hi % 2 == 0, "%d..%d cuts a character", lo, hi)
	}
}

// `ATTRIBUTE_NAMES`, which a misspelled attribute is compared with, holds no name that
// `attribute_spec` refuses.
@(test)
attribute_names_are_attributes :: proc(t: ^testing.T) {
	for name in ATTRIBUTE_NAMES {
		_, known := attribute_spec(name)
		testing.expectf(t, known, "`%s` is no attribute", name)
	}
}
