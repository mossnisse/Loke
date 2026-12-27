package lokec

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

// `check_source`, plus the bootstrap's bodies and entry validation.
@(private)
check_for_emission :: proc(p: ^Checked, source: string, key := "", mode := Build_Mode.Exe) {
	parse_source(p, source)
	p.c.build_mode = mode
	p.pkg = new_package(&p.c, p.f.package_name, key)
	p.c.root_package = p.pkg
	add_package_file(&p.c, p.pkg, &p.f)
	k := Checker{c = &p.c}
	ensure_runtime_bootstrap(&k)
	rebuild_active_items(&p.c, package_of(&p.c, p.pkg))
	prepare_package(&k, p.pkg)
	order := package_order(&p.c)
	for id in order {
		if id == p.pkg { continue }
		check_package_bodies(&k, id)
		check_pending_impl_instances(&k)
	}
	check_package_bodies(&k, p.pkg)
	check_pending_impl_instances(&k)
	// The production pipeline's own tail, so emission sees what the driver's does.
	_ = finish_program_analysis(&k)
	if p.c.build_mode == .Exe && p.c.error_count == 0 { validate_executable(&p.c, p.pkg) }
}

// The module `source` is emitted as, kept past its compilation.
@(private)
emitted_module :: proc(t: ^testing.T, source: string, debug_info := false, panic_unwind := false, loc := #caller_location) -> (module: string, ok: bool) {
	p: Checked
	check_for_emission(&p, source)
	defer destroy_checked(&p)
	reject_entry_export(&p.c, check_exports(&p.c))
	if !testing.expect(t, p.c.error_count == 0, loc = loc) { report(&p.c); return }
	p.c.debug_info, p.c.panic_unwind = debug_info, panic_unwind
	finalize_semantics(&p.c)
	text, emitted := emit_llvm_module(&p.c)
	if !testing.expect(t, emitted && p.c.error_count == 0, loc = loc) { report(&p.c); return }
	return strings.clone(text, context.temp_allocator), true
}

// The text of the function whose `define` line holds `signature`, from there to
// its closing brace, or "".
@(private = "file")
function_text :: proc(t: ^testing.T, module, signature: string, loc := #caller_location) -> string {
	start := strings.index(module, signature)
	if !testing.expectf(t, start >= 0, "`%s` is missing", signature, loc = loc) { return "" }
	rest := module[start:]
	return rest[:max(strings.index(rest, "\n}"), 0)]
}

@(private = "file")
expect_rejection :: proc(t: ^testing.T, c: ^Compiler, message: string, loc := #caller_location) {
	last := len(c.diagnostics) > 0 ? c.diagnostics[len(c.diagnostics) - 1].message : ""
	testing.expectf(t, c.error_count == 1 && strings.contains(last, message),
	                "expected only %q, got %d errors ending in %q", message, c.error_count, last, loc = loc)
}

// comments.md "`-opt=speed` unswitches loops": only that level asks Clang for
// what `-O3` already does.
@(test)
speed_alone_asks_for_loop_unswitching :: proc(t: ^testing.T) {
	for mode in Opt_Mode {
		command := make([dynamic]string, context.temp_allocator)
		append_codegen_flags(&command, {}, mode)
		asked := false
		for word in command { asked ||= word == "-enable-nontrivial-unswitch" }
		testing.expectf(t, asked == (mode == .Speed), "-opt=%v: unswitching asked for is %v", mode, asked)
	}
}

@(test)
debug_defer_copies_bind_each_local_address :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
stop :: proc() {}
work :: proc(early: bool) {
    seed := 42;
    defer {
        deferred := seed;
        stop();
        assert(deferred == 42);
    }
    if (early) { return; }
}
main :: proc() { work(false); }
`, debug_info = true)
	if !ok { return }
	body := function_text(t, module, "define internal void @loke.p.work(")
	copies := 0
	for raw in strings.split_lines(body, context.temp_allocator) {
		line := strings.trim_space(raw)
		if !strings.has_prefix(line, "%deferred.") || !strings.contains(line, " = alloca ") { continue }
		address := line[:strings.index(line, " = ")]
		copies += 1
		testing.expectf(t, strings.contains(body, fmt.tprintf("@llvm.dbg.declare(metadata ptr %s,", address)),
		                "cleanup storage %s has no debug binding", address)
	}
	testing.expect(t, copies == 2, "the regression must cover both cleanup exits")
}

// A binding that names a place has a computed address, which LLVM keeps only until its
// last use, so its declaration reads that from a slot. One with a slot of its own is
// declared there.
@(test)
debug_places_are_read_from_a_slot :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
Pair :: struct { a: int, b: int, c: int }
Shape :: union { pair: Pair, none }
stop :: proc() {}
main :: proc() {
    pairs := [2]Pair{};
    foreach (item, index in pairs.indexed()) { _ = item.a; _ = index; stop(); }
    shape: Shape = .pair(pairs[0]);
    switch (shape) {
    case .pair(_, second, _): _ = second; stop();
    case .none:
    }
    switch (shape) {
    case .pair(whole): _ = whole.a; stop();
    case .none:
    }
}
`, debug_info = true)
	if !ok { return }
	testing.expect_value(t, strings.count(module, "metadata !DIExpression(DW_OP_deref)), !dbg"), 3)
	testing.expect_value(t, strings.count(module, "metadata !DIExpression()), !dbg"), 3)
}

@(test)
debug_exports_preserve_literal_link_names :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
@(export, link_name = "payment$41")
answer :: proc "c" () -> i32 { return 7; }
@(export, link_name = "loke.p.payment$41")
prefixed :: proc "c" () -> i32 { return 8; }
main :: proc() { _ = answer(); _ = prefixed(); }
`, debug_info = true)
	if !ok { return }
	for name in ([]string{"payment$41", "loke.p.payment$41"}) {
		testing.expectf(t, strings.contains(module, fmt.tprintf(`!DISubprogram(name: "%s",`, name)),
		                "literal export %q was changed in debug metadata", name)
	}
}

// `-g` describes the code and does not change it: a marker between a `load` and
// the `store` of what it read leaves that a copy (`Loaded_Value`).
@(test)
debug_info_leaves_the_code_alone :: proc(t: ^testing.T) {
	source :: `package main;
Failure :: struct { line: int, column: int, text: string_view }
Outcome :: union { ok: int, failed: Failure }
read :: proc(n: int) -> Result(int, Failure) {
    if (n > 0) { return .err(Failure{n, 1, "late"}); }
    return .ok(n);
}
twice :: proc(n: int) -> Result(int, Failure) { return .ok(read(n) or_return * 2); }
main :: proc() { _ = twice(1); }
`
	count :: proc(module: string) -> [2]int { return {strings.count(module, " = load "), strings.count(module, "llvm.memcpy")} }
	plain, plain_ok := emitted_module(t, source)
	described, described_ok := emitted_module(t, source, debug_info = true)
	if !plain_ok || !described_ok { return }
	testing.expect_value(t, count(described), count(plain))
}

// A box is a pointer to a record of its payload, so a list linked by boxes can
// be followed, and a vector is an array of its lanes.
@(test)
debug_boxes_and_vectors_show_what_they_hold :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
@(align=16) Wide :: struct { first: int }
Node :: struct { value: int, next: Option(Box(Node)) }
main :: proc() {
    list := Node{1, .some(box(Node{2, .none}))};
    wide := box(Wide{3});
    lanes := Simd(f32, 4){1, 2, 3, 4};
    _ = lanes[0];
}
`, debug_info = true)
	if !ok { return }
	for shape in ([]string{
		`!DIDerivedType(tag: DW_TAG_pointer_type, name: "Box(Node)", baseType: !`,
		`!DICompositeType(tag: DW_TAG_structure_type, name: "Box(Node)$block", size: 192, elements: !{!`,
		`!DICompositeType(tag: DW_TAG_structure_type, name: "Box(Wide)$block", size: 256, elements: !{!`,
		`size: 128, offset: 128)`,
		`size: 128, elements: !{!DISubrange(count: 4)})`,
	}) {
		testing.expectf(t, strings.contains(module, shape), "missing `%s`", shape)
	}
}

@(test)
debug_wide_enums_expose_exact_storage :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
Wide :: enum u128 { Small = 1, Huge = 18446744073709551617 }
Negative :: enum i128 { Huge = -(1 << 100) }
main :: proc() {
    unsigned := Wide.Huge;
    signed := Negative.Huge;
    integer: u128 = 1 << 100;
}
`, debug_info = true)
	if !ok { return }
	for name in ([]string{"Wide", "Negative", "u128"}) {
		testing.expectf(t, strings.contains(module,
		                fmt.tprintf(`!DICompositeType(tag: DW_TAG_structure_type, name: "%s", size: 128,`, name)),
		                "wide type %q has no exact storage description", name)
	}
	testing.expect(t, !strings.contains(module, `!DIEnumerator(name: "Huge",`),
	               "a wide enumerator can be saturated by CodeView")
	testing.expect(t, strings.contains(module, `name: "low", baseType: !`) &&
	               strings.contains(module, `name: "high", baseType: !`) &&
	               strings.contains(module, "size: 64, offset: 64)"), "wide storage has no two-word layout")
}

// A local type may be called `string_view`; the built-in view's debug name and
// natvis rule are ones it cannot take.
@(test)
debug_local_string_view_type_keeps_the_view_rule :: proc(t: ^testing.T) {
	p: Checked
	check_for_emission(&p, `package main;
Builtin_View :: string_view;
main :: proc() {
    string_view :: struct { n: int }
    record := string_view{n = 7};
    original: Builtin_View = "message";
    assert(record.n == original.len());
}
`)
	defer destroy_checked(&p)
	c := &p.c
	reject_entry_export(c, check_exports(c))
	if !testing.expect(t, c.error_count == 0) { report(c); return }
	c.debug_info = true
	finalize_semantics(c)
	module, emitted := emit_llvm_module(c)
	if !testing.expect(t, emitted && c.error_count == 0) { report(c); return }
	testing.expect(t, strings.contains(module, `!DICompositeType(tag: DW_TAG_structure_type, name: "string_view", size: 64,`),
	               "the local record lost its own name")
	testing.expect(t, strings.contains(module, `!DICompositeType(tag: DW_TAG_structure_type, name: "string_view$", size: 128,`),
	               "the built-in view is not named `string_view$`")
	testing.expect(t, strings.contains(c.natvis, `<Type Name="string_view$">`) && !strings.contains(c.natvis, `<Type Name="string_view">`),
	               "the natvis rule does not select the built-in view alone")
}

// design.md "Storage modifiers": a `static` or `thread_local` local is a global
// scoped to its procedure, as C describes a function-scope static.
@(test)
debug_static_locals_are_procedure_scoped_globals :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
main :: proc() {
    visits: static int = 5;
    local_tls: thread_local int = 6;
    visits += 2;
    local_tls += 3;
    assert(visits + local_tls == 16);
}
`, debug_info = true)
	if !ok { return }
	// The metadata number after `!` in `text` at `marker`.
	number_after :: proc(text, marker: string) -> string {
		at := strings.index(text, marker)
		if at < 0 { return "" }
		rest := text[at + len(marker):]
		end := 0
		for end < len(rest) && rest[end] >= '0' && rest[end] <= '9' { end += 1 }
		return rest[:end]
	}
	main_scope := number_after(module[max(strings.index(module, " @loke.p.main() uwtable"), 0):], " !dbg !")
	if !testing.expect(t, main_scope != "", "main has no subprogram") { return }
	for local in ([2][2]string{{"visits", " = internal global i64 5, !dbg !"}, {"local_tls", " = internal thread_local global i64 6, !dbg !"}}) {
		attached := number_after(module, local[1])
		variable := number_after(module, fmt.tprintf("\n!%s = !DIGlobalVariableExpression(var: !", attached))
		testing.expectf(t, attached != "" && strings.contains(module, fmt.tprintf(
			`!%s = distinct !DIGlobalVariable(name: "%s", scope: !%s, file: !`, variable, local[0], main_scope)),
			"`%s` is not described as a global scoped to main", local[0])
	}
}

// LLVM reads a column in 16 bits, so one past them is unknown.
@(test)
debug_columns_past_llvms_limit_are_unknown :: proc(t: ^testing.T) {
	padding := strings.repeat(" ", int(max(u16)), context.temp_allocator)
	source := strings.concatenate({
		"package main;\nmain :: proc() {", padding, "{ far := 1; assert(far == 1); } }\n",
	}, context.temp_allocator)
	module, ok := emitted_module(t, source, debug_info = true)
	if !ok { return }
	testing.expect(t, strings.contains(module, "!DILexicalBlock(") && strings.contains(module, "line: 2, column: 0"), "no column is unknown")
	for line in strings.split_lines(module, context.temp_allocator) {
		if at := strings.index(line, "column: "); at >= 0 {
			column, _ := strconv.parse_int(line[at + len("column: "):strings.last_index_any(line, ",)")])
			testing.expectf(t, column <= int(max(u16)), "a column LLVM cannot read: %s", line)
		}
	}
}

// A file-scope variable is named as its package's procedures are, so that two
// packages' variables of one name stay apart in a debugger.
@(test)
debug_file_scope_variables_are_named_globals :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
count: int = 3;
local_count: thread_local int = 4;
main :: proc() { count += local_count; }
`, debug_info = true)
	if !ok { return }
	for global in ([2][2]string{{"count", "@loke.g.count = internal global i64 3, !dbg !"}, {"local_count", "@loke.g.local_count = internal thread_local global i64 4, !dbg !"}}) {
		testing.expectf(t, strings.contains(module, global[1]), "`%s` has no debug attachment", global[0])
		testing.expectf(t, strings.contains(module, fmt.tprintf(`!DIGlobalVariable(name: "%s", scope: !0, file: !`, global[0])),
			"`%s` is not described as a global of the compile unit", global[0])
	}
}

@(test)
checked_call_operations_are_cleared_by_syntax_cloning :: proc(t: ^testing.T) {
	p: Checked
	check_for_emission(&p, `package main;
Color :: enum { red, blue }
Value :: union { number: int }
identity :: proc(value: int, scale := 1) -> int { return value * scale; }
main :: proc() {
    n := 7;
    text: string = "abc";
    ordinary := identity(scale = 2, value = n);
    converted := i32(n);
    wrapped: Value = .number(n);
    length := text.byte_len();
    color := Color.from_int(n);
}
`)
	defer destroy_checked(&p)
	c, f := &p.c, &p.f
	if !testing.expect(t, c.error_count == 0) { report(c); return }
	body := decl_proc(f.items[len(f.items) - 1].(^Decl)).body
	calls: [dynamic]^Expr_Call
	defer delete(calls)
	for statement in body.stmts {
		if declaration, ok := statement.(^Decl); ok {
			for value in declaration.values {
				if call, is_call := value.(^Expr_Call); is_call { append(&calls, call) }
			}
		}
	}
	if !testing.expect(t, len(calls) == 5) { return }
	_, ordinary := calls[0].operation.(Call_Procedure)
	_, conversion := calls[1].operation.(Call_Conversion)
	construction, wrapped := calls[2].operation.(Call_Union_Construct)
	text, text_call := calls[3].operation.(Call_Text)
	enum_conversion, enum_call := calls[4].operation.(Call_Enum_From_Int)
	testing.expect(t, ordinary && conversion && wrapped && text_call && enum_call)
	testing.expect(t, construction.index == 0 && !construction.clone)
	testing.expect(t, text.op == .Byte_Len && type_is_enum(c, enum_conversion.type))
	testing.expect(t, len(calls[0].bound_order) == 2 && calls[0].bound_order[0] == 1)
	for call in calls {
		clone := clone_expr(c, call).(^Expr_Call)
		testing.expect(t, clone.operation == nil && clone.bound == nil && clone.bound_order == nil,
		               "syntax cloning retained a checked call operation or argument binding")
		testing.expect(t, len(clone.args) == len(call.args))
	}
	finalize_semantics(c)
	_, emitted := emit_llvm_module(c)
	if !testing.expect(t, emitted && c.error_count == 0) { report(c); return }
	// Symbol resolution alone cannot stand in for an unchecked operation.
	calls[0].operation = nil
	module, unchecked := emit_llvm_module(c)
	testing.expect(t, !unchecked && module == "", "an unchecked call was emitted using its resolved symbol")
	expect_rejection(t, c, "an unchecked or compile-time call reached emission")
}

@(test)
composite_consumers_use_checked_field_indices :: proc(t: ^testing.T) {
	p: Checked
	check_for_emission(&p, `package main;
Pair :: struct { first, second: int }
value :: proc() -> int {
    number := 7;
    pair := Pair{second = number + 1, first = number};
    return pair.first * 10 + pair.second;
}
main :: proc() { assert(value() == 78); }
`)
	defer destroy_checked(&p)
	c, f := &p.c, &p.f
	if !testing.expect(t, c.error_count == 0) { report(c); return }
	value_decl := f.items[1].(^Decl)
	body := decl_proc(value_decl).body
	literal := body.stmts[1].(^Decl).values[0].(^Expr_Composite)
	if !testing.expect(t, len(literal.field_indices) == 2) { return }
	testing.expect(t, literal.field_indices[0] == 1 && literal.field_indices[1] == 0)
	cloned := clone_expr(c, literal).(^Expr_Composite)
	testing.expect(t, len(cloned.field_indices) == 0, "a syntax clone retained checked field indices")
	finalize_semantics(c)
	before, emitted := emit_llvm_module(c)
	if !testing.expect(t, emitted && c.error_count == 0) { report(c); return }

	// Swap the written keys; both consumers must keep the checked slots.
	literal.elements[0].key.(^Expr_Ident).name = "first"
	literal.elements[1].key.(^Expr_Ident).name = "second"
	call := int_call_of(value_decl.symbols[0])
	checker := Checker{c = c}
	value, evaluated := require_const(&checker, &call, "test result")
	testing.expect(t, evaluated && bi_eq_i64(c, value.integer, 78), "CTFE repeated field lookup")
	after, emitted_again := emit_llvm_module(c)
	if !testing.expect(t, emitted_again && c.error_count == 0 && before == after,
	                   "LLVM repeated field lookup") { report(c); return }
	literal.field_indices = nil
	module, missing := emit_llvm_module(c)
	testing.expect(t, !missing && module == "", "missing field indices did not reject the module")
	expect_rejection(t, c, "a struct literal element has no resolved field index")
}

// A frame without an unwind table ends or misleads every walk of the stack, so
// each function asks for one, whichever part of the emitter writes it.
@(test)
every_function_keeps_an_unwind_table :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
Shape :: interface($Self: type) { slot area: proc(self: ^) -> int; }
Square :: struct { side: int, notes: [dynamic]string }
impl Square { area :: proc(self: ^) -> int { return self.side * self.side; } }
thread_owner: thread_local [dynamic]int;
@(export) from_c :: proc "c" (n: i32) -> i32 { return n; }
@(cpu_dispatch="x86-64-v3") wide :: proc(n: int) -> int { return n; }
main :: proc() {
	square := Square{2, {}};
	copied := square.clone();
	total := 0;
	foreach (n in 0..<3) { total += n; }
	thread_owner.append(wide(total));
	assert((dyn Shape)(&copied).area() == 4, "area", copied.side);
}
`, debug_info = true, panic_unwind = true)
	if !ok {
		return
	}
	defined := 0
	for line in strings.split_lines_iterator(&module) {
		if strings.has_prefix(line, "define ") {
			defined += 1
			testing.expectf(t, strings.contains(line, " uwtable"), "no unwind table: %s", line)
		}
	}
	testing.expect(t, defined > 10, "the program defines too little to test")
}

// A foreign binding of the target's startup entry refers to the entry the build
// defines, whatever the target names it: the declaration pass once skipped only
// `wmain`, so another target's entry was declared and defined both.
@(test)
a_foreign_binding_of_the_entry_is_not_declared :: proc(t: ^testing.T) {
	p: Checked
	check_for_emission(&p, `package main;
foreign loke_runtime {
	@(link_name="alternate_start")
	entry_again :: proc "c" (argc: i32, argv: rawptr) -> i32 ---;
}
main :: proc() { }`)
	defer destroy_checked(&p)
	c := &p.c
	c.target.entry_symbol = "alternate_start"
	finalize_semantics(c)
	module, emitted := emit_llvm_module(c)
	if !testing.expect(t, emitted && c.error_count == 0) { report(c); return }
	testing.expect(t, strings.contains(module, "define i32 @alternate_start(i32 %argc, ptr %argv)"), "the entry is not defined under the target's name")
	testing.expect(t, !strings.contains(module, "declare i32 @alternate_start"), "the entry is declared as well as defined")
}

@(test)
entry_emission_requires_validated_symbol :: proc(t: ^testing.T) {
	for scenario in ([]string{"lookup_removed", "missing_symbol", "missing_name", "object"}) {
		object := scenario == "object"
		p: Checked
		// A nonempty package key makes a hardcoded entry-name fallback observable.
		check_for_emission(&p, object ? "package utility; helper :: proc() { }" : "package main; main :: proc() { }",
		                   "entry_check", object ? .Obj : .Exe)
		defer destroy_checked(&p)
		c := &p.c
		finalize_semantics(c)
		before, emitted := emit_llvm_module(c)
		if !testing.expectf(t, emitted && c.error_count == 0, "%s setup failed", scenario) {
			report(c)
			continue
		}
		if object {
			testing.expect(t, c.entry_point == INVALID_SYMBOL && !strings.contains(before, "define i32 @wmain"),
			               "an object build required or emitted an entry point")
			testing.expect(t, !strings.contains(before, "call void @loke_rt_v1_enable_stack_report"),
			               "an object build installs a handler in its host's process")
			continue
		}
		testing.expect(t, c.entry_point == p.f.items[0].(^Decl).symbols[0], "validation lost the entry symbol")
		switch scenario {
		case "lookup_removed":
			delete_key(&package_of(c, p.pkg).scope.names, symbol_of(c, c.entry_point).name)
		case "missing_symbol": c.entry_point = INVALID_SYMBOL
		case "missing_name": p.f.active_items = nil
		}
		after, emitted_again := emit_llvm_module(c)
		if scenario == "lookup_removed" {
			testing.expect(t, emitted_again && c.error_count == 0 && before == after,
			               "LLVM repeated the entry lookup or used a hardcoded name")
		} else {
			testing.expect(t, !emitted_again && after == "")
			expect_rejection(t, c, scenario == "missing_name" ? "entry procedure has no emitted name" : "no validated entry procedure")
		}
	}
}

@(test)
coercion_emission_preserves_checked_annotations :: proc(t: ^testing.T) {
	p: Checked
	check_for_emission(&p, `package main;
main :: proc() {
    number := 7;
    text: string = "hello";
    view: string_view = text;
    vector: Simd(int, 4) = -number;
}
`)
	defer destroy_checked(&p)
	c, f := &p.c, &p.f
	if !testing.expect(t, c.error_count == 0) { report(c); return }
	finalize_semantics(c)

	body := decl_proc(f.items[0].(^Decl)).body
	number := body.stmts[0].(^Decl).symbols[0]
	text := body.stmts[1].(^Decl).symbols[0]
	sources := [2]Type_Id{TYPE_STRING, TYPE_INT}
	// design.md "Integer overflow": signed arithmetic is the checked intrinsic.
	operations := [2]string{"load " + STRING_TYPE, "ssub.with.overflow.i64"}
	expressions: [2]Expr
	saved: [2]Expr_Base
	for index in 0 ..< len(expressions) {
		expr := body.stmts[index + 2].(^Decl).values[0]
		expressions[index] = expr
		saved[index] = expr_base(expr)^
	}
	testing.expect(t, saved[0].view_from == TYPE_STRING && saved[1].splat_from == TYPE_INT)

	// A source-type request skips only this node's conversion.
	for expr, index in expressions {
		context.allocator = virtual.arena_allocator(&c.emission_arena)
		e := make_emitter(c)
		e.names[number] = "%number"
		e.names[text] = "%text"
		emit_expr_at(&e, expr, sources[index])
		ir := strings.to_string(e.b)
		testing.expectf(t, !e.failed && strings.contains(ir, operations[index]),
		                "source emission used the converted type:\n%s", ir)
		// The overflow check reads its `{ i64, i1 }` pair; no converted view is read.
		testing.expect(t, !strings.contains(ir, "insertvalue") &&
		               !strings.contains(ir, "extractvalue %") && !strings.contains(ir, "shufflevector"),
		               "source emission reapplied the node's conversion")
	}

	previous := ""
	for pass in 0 ..< 2 {
		module, emitted := emit_llvm_module(c)
		if !testing.expect(t, emitted && c.error_count == 0) { report(c); return }
		if pass > 0 { testing.expect(t, module == previous, "repeated emission changed the LLVM module") }
		previous = module
		for expr, index in expressions {
			base := expr_base(expr)
			before := saved[index]
			testing.expect(t, base.type == before.type && base.erased_from == before.erased_from &&
			               base.view_from == before.view_from && base.splat_from == before.splat_from,
			               "emission changed checker annotations")
		}
	}
}

@(test)
unreferenced_generic_templates_are_not_emitted :: proc(t: ^testing.T) {
	p: Checked
	check_for_emission(&p, `package main;
unused :: proc(value: $T) -> T { return value; }
main :: proc() { }
`)
	defer destroy_checked(&p)
	c := &p.c
	if !testing.expect(t, c.error_count == 0) { report(c); return }
	// A template whose signature was never forced is still recognized by syntax.
	for symbol in c.symbols {
		if symbol.kind == .Proc && identifier_text(c, symbol.name) == "unused" {
			symbol.generic = false
		}
	}
	finalize_semantics(c)
	_, valid := emit_llvm_module(c)
	if !testing.expect(t, valid && c.error_count == 0, "an unreferenced generic template reached LLVM emission") { report(c) }
}

@(test)
maps_declared_only_in_fields_have_key_policies :: proc(t: ^testing.T) {
	p: Checked
	check_for_emission(&p, `package main;
Key :: struct { id: int }
impl Key {
    hash :: proc(self, seed: uint) -> uint { return seed; }
    equal :: operator(==) proc(a, b: Key) -> bool { return a.id == b.id; }
}
Grid :: struct { entries: map[string]f32, nested: [1]map[Key]int, next: Option(^Grid) }
main :: proc() {
    g: Grid = {};
    p := g.entries.find("a");
    value := g.entries.lookup_value("a");
    g.nested[0][{1}] = 7;
    n := g.nested[0].lookup_value(key = {1});
}
`)
	defer destroy_checked(&p)
	c := &p.c
	if !testing.expect(t, c.error_count == 0) { report(c); return }
	finalize_semantics(c)
	_, valid := emit_llvm_module(c)
	if !testing.expect(t, valid && c.error_count == 0, "field-only map types must reach emission with resolved key policies") { report(c) }
}

@(test)
unregistered_typeid_is_a_backend_contract_error :: proc(t: ^testing.T) {
	p: Checked
	check_for_emission(&p, "package main; main :: proc() { zero: typeid; id := typeid_of(int); }")
	defer destroy_checked(&p)
	c := &p.c
	finalize_semantics(c)
	_, valid := emit_llvm_module(c)
	testing.expect(t, valid && c.error_count == 0, "registered and nil typeids must both emit")
	delete_key(&c.typeid_values, TYPE_INT)
	module, missing := emit_llvm_module(c)
	testing.expect(t, !missing && module == "", "a missing dependency silently became the nil typeid")
	expect_rejection(t, c, "typeid registry is incomplete")
}

@(test)
emission_rejects_incomplete_registries :: proc(t: ^testing.T) {
	cases := [][2]string{
		{"unfrozen", "typeids must be frozen"},
		{"speculative", "during speculative checking"},
		{"typeid", "typeid registry is incomplete"},
		{"typeid_range", "no unique frozen typeid"},
		{"map", "map key operation was not resolved"},
		{"formatter", "formatter has no emitted witness"},
		{"formatter_slots", "formatter has no emitted witness"},
		{"float_spelling", "printed float has no checked spelling"},
		{"instance", "generic body is missing from its package"},
		{"witness", "witness has no concrete type"},
		{"spawn", "spawn has no registered frame"},
		{"constant", "materialized constant has no registered definition"},
		{"lifecycle_unready", "must be finalized before emission"},
		{"lifecycle_missing", "no finalized lifecycle operations"},
		{"lifecycle_incomplete", "no finalized lifecycle operations"},
		{"lifecycle_hook", "lifecycle hook has no checked procedure"},
		{"lifecycle_hook_owner", "lifecycle hook has no checked procedure"},
		{"held", "diagnostics are still held aside"},
		{"unanalyzed", "whole-program analyses have not completed"},
		{"formatters", "formatter discovery has not completed"},
		{"carrier", "carrier type has no installed fields"},
	}
	for entry in cases {
		broken, message := entry[0], entry[1]
		c: Compiler
		c.build_mode = .Obj
		init_semantic_stores(&c)
		request_typeid(&c, TYPE_INT)
		c.program_analyzed = true
		finalize_semantics(&c)
		switch broken {
		case "unfrozen": c.typeid_frozen = false
		case "speculative": c.speculation_depth = 1
		case "typeid": delete_key(&c.typeid_values, TYPE_INT)
		case "typeid_range": c.typeid_values[TYPE_INT] = 2
		case "map":
			map_type := map_of(&c, TYPE_INT, TYPE_INT)
			type_of(&c, map_type).contributed += {.Container}
		case "formatter":
			// Complete, but only an ordered witness is named and emitted as a table.
			witness := new(Witness, c.semantic_allocator)
			witness.concrete = TYPE_INT
			witness.slots = make([]Witness_Slot, 1, c.semantic_allocator)
			witness.slots[0].target = new_symbol(&c, Symbol{kind = .Proc, is_foreign = true, proc_type = TYPE_INT})
			c.formatters[TYPE_INT] = witness
		case "formatter_slots":
			witness := new(Witness, c.semantic_allocator)
			witness.concrete = TYPE_INT
			append(&c.witness_order, witness)
			c.formatters[TYPE_INT] = witness
		case "float_spelling": c.float_spellings[TYPE_F64] = INVALID_SYMBOL
		case "instance":
			instance := new(Instance, c.semantic_allocator)
			instance.body_checked = true
			c.procedure_instances[Symbol_Id(1)] = instance
		case "witness": append(&c.witness_order, new(Witness, c.semantic_allocator))
		case "spawn": append(&c.spawn_tasks, nil)
		case "constant": append(&c.materialized_order, new(Materialized, c.semantic_allocator))
		case "lifecycle_unready": c.lifecycle_operations_ready = false
		case "lifecycle_missing": delete_key(&c.lifecycle_operations, TYPE_INT)
		case "lifecycle_incomplete":
			operations := c.lifecycle_operations[TYPE_INT]
			operations.state = .Checking
			c.lifecycle_operations[TYPE_INT] = operations
		case "lifecycle_hook":
			operations := c.lifecycle_operations[TYPE_INT]
			operations.custom_drop = Symbol_Id(len(c.symbols) + 1)
			c.lifecycle_operations[TYPE_INT] = operations
		case "lifecycle_hook_owner":
			// Emittable, but owned by another type.
			operations := c.lifecycle_operations[TYPE_INT]
			operations.custom_drop = new_symbol(&c, Symbol{kind = .Proc, is_foreign = true, proc_type = TYPE_INT, owner_type = TYPE_BOOL})
			c.lifecycle_operations[TYPE_INT] = operations
		case "held":
			// Out of `error_count`, so only the held list shows it.
			append(&c.held_diagnostics, Diagnostic{severity = .Error, code = "L0000"})
		case "unanalyzed": c.program_analyzed = false
		case "formatters": c.formatters_ready = false
		case "carrier": type_of(&c, slice_of(&c, TYPE_INT, false)).fields = nil
		}
		testing.expectf(t, !validate_emission_dependencies(&c), "%s registry was accepted at the emission boundary", broken)
		expect_rejection(t, &c, message)
		destroy_compilation(&c)
	}
}

@(test)
frozen_typeids_reject_new_dependencies :: proc(t: ^testing.T) {
	c: Compiler
	defer destroy_compilation(&c)
	init_semantic_stores(&c)
	request_typeid(&c, TYPE_INT)
	freeze_typeids(&c)
	request_typeid(&c, TYPE_INT) // Reusing an existing dependency remains legal.
	testing.expect(t, c.error_count == 0)
	request_typeid(&c, TYPE_BOOL)
	testing.expect(t, c.error_count == 1 && !c.typeid_requested[TYPE_BOOL] && len(c.typeid_order) == 1,
	               "late registration mutated the frozen type set")
}

@(test)
map_consumers_use_the_checked_operation_ids :: proc(t: ^testing.T) {
	p: Checked
	check_for_emission(&p, `package main;
Key :: struct { id, annotation: int }
impl Key {
    hash :: proc(self, seed: uint) -> uint { return seed; }
    equal :: operator(==) proc(a, b: Key) -> bool { return a.id == b.id; }
}
lookup :: proc() -> int {
    m := map[Key]int{Key{1, 10} = 7};
    return m[Key{1, 20}];
}
main :: proc() { assert(lookup() == 7); }
`)
	defer destroy_checked(&p)
	c := &p.c
	if !testing.expect(t, c.error_count == 0) { report(c); return }
	for key, policy in c.map_key_policies {
		if !testing.expect(t, policy.kind == .Inherent) { return }
		// CTFE and LLVM must use the checked IDs, not a member lookup.
		members := make([dynamic]Symbol_Id, c.semantic_allocator)
		for member in type_of(c, key).members {
			if member != policy.hash && member != policy.equal { append(&members, member) }
		}
		type_of(c, key).members = members[:]
	}
	call := int_call_of(symbol_named(t, &p, "lookup", .Proc))
	checker := Checker{c = c}
	value, evaluated := require_const(&checker, &call, "test result")
	testing.expect(t, evaluated && bi_eq_i64(c, value.integer, 7), "CTFE repeated member lookup")
	finalize_semantics(c)
	_, emitted := emit_llvm_module(c)
	if !testing.expect(t, emitted && c.error_count == 0, "LLVM repeated member lookup") { report(c) }
}

// Exits share the cleanup they both owe rather than each writing all of it.
@(test)
exit_cleanup_ir_grows_linearly :: proc(t: ^testing.T) {
	sizes: [2]int
	counts := [2]int{64, 128}
	for count, index in counts {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `package main;
@(move_only) R :: struct { n: int }
impl R { release :: hook(drop) proc(self: inout R) { self.n = 0; } }
work :: proc(n: int) -> R {
`)
		for i in 0 ..< count {
			fmt.sbprintfln(&b, "    r%d := R{{%d}}; if (n == %d) {{ return R{{n}}; }}", i, i, i)
		}
		strings.write_string(&b, "    return R{n};\n}\nmain :: proc() { _ = work(1); }\n")
		module, emitted := emitted_module(t, strings.to_string(b), panic_unwind = true)
		if !emitted { return }
		sizes[index] = len(module)
	}
	testing.expectf(t, sizes[1] < 3 * sizes[0], "doubling the exits grew the IR from %d to %d bytes", sizes[0], sizes[1])
}

// Failure cleanup must not emit a separate copy of every earlier array part.
@(test)
fixed_array_clone_ir_grows_linearly :: proc(t: ^testing.T) {
	sizes: [2]int
	counts := [2]int{128, 256}
	for count, index in counts {
		p: Checked
		source, _ := strings.replace_all(`package main;
Value :: struct { id: int }
impl Value {
    copy_owned :: hook(copy) proc(self, allocator: Allocator) -> Result(Value, Allocator_Error) {
        return .ok(Value{self.id});
    }
    release :: hook(drop) proc(self: inout Value) { self.id = 0; }
}
main :: proc() { items := [ARRAY_COUNT]Value{Value{1}}; }
`, "ARRAY_COUNT", fmt.aprintf("%d", count, allocator = context.temp_allocator), context.temp_allocator)
		check_for_emission(&p, source)
		defer destroy_checked(&p)
		if !testing.expect(t, p.c.error_count == 0) { report(&p.c); return }
		finalize_semantics(&p.c)
		module, emitted := emit_llvm_module(&p.c)
		if !testing.expect(t, emitted && p.c.error_count == 0) { report(&p.c); return }
		sizes[index] = len(module)
	}
	testing.expectf(t, sizes[1] < 3 * sizes[0], "doubling an array grew its IR from %d to %d bytes", sizes[0], sizes[1])
}

// A map key's hash loops where its equality does, so its IR does not grow with
// the array: one of up to the large-value size was unrolled, one mix per element.
@(test)
fixed_array_hash_ir_stays_flat :: proc(t: ^testing.T) {
	sizes: [2]int
	counts := [2]int{1024, 2048}
	for count, index in counts {
		p: Checked
		source, _ := strings.replace_all(`package main;
main :: proc() {
    table: map[[ARRAY_COUNT]u8]int = {};
    key: [ARRAY_COUNT]u8 = {};
    table[key] = 1;
}
`, "ARRAY_COUNT", fmt.aprintf("%d", count, allocator = context.temp_allocator), context.temp_allocator)
		check_for_emission(&p, source)
		defer destroy_checked(&p)
		if !testing.expect(t, p.c.error_count == 0) { report(&p.c); return }
		finalize_semantics(&p.c)
		module, emitted := emit_llvm_module(&p.c)
		if !testing.expect(t, emitted && p.c.error_count == 0) { report(&p.c); return }
		sizes[index] = len(module)
	}
	testing.expectf(t, sizes[1] < 3 * sizes[0] / 2, "doubling a key array grew its IR from %d to %d bytes", sizes[0], sizes[1])
}

@(test)
lifecycle_consumers_use_finalized_operations :: proc(t: ^testing.T) {
	p: Checked
	check_for_emission(&p, `package main;
Resource :: struct { value: int }
impl Resource {
    copy_owned :: hook(copy) proc(self, allocator: Allocator) -> Result(Resource, Allocator_Error) {
        return .ok(Resource{self.value + 1});
    }
    release :: hook(drop) proc(self: inout Resource) { self.value = 0; }
}
Nested :: struct { parts: [2]Resource, empty: [0]Resource, text: string }
Empty :: struct { parts: [0]Resource }
Shape :: union { two: int, one: Resource }
main :: proc() {
    x: Nested = {};
    y := x.clone();
    z: Empty = {};
    w := z.clone();
    s: Shape = .one(Resource{5});
    u := s.clone();
    keys: map[string]int = {};
    keys["one"] = 1;
}
`)
	defer destroy_checked(&p)
	c := &p.c
	freeze_typeids(c)
	types_before, symbols_before, procs_before := len(c.types), len(c.symbols), len(c.synth_procs)
	if !testing.expect(t, finalize_lifecycle_operations(c)) { report(c); return }
	testing.expect(t, len(c.types) == types_before && len(c.symbols) == symbols_before && len(c.synth_procs) == procs_before,
	               "finalizing lifecycle facts created semantic dependencies")
	for index in 1 ..< len(c.types) {
		type := Type_Id(index)
		operations, resolved := resolved_lifecycle_operations(c, type)
		testing.expect(t, resolved && operations.managed == type_is_managed(c, type) &&
		               operations.clone_disabled == type_clone_disabled(c, type),
		               "the snapshot changed lifecycle semantics")
	}
	// A generated clone fails when some part's can, and a `[0]T` has no part.
	for expected in ([]struct { name: string, fallible: bool }{{"Resource", true}, {"Nested", true}, {"Empty", false}, {"Shape", true}}) {
		operations, _ := resolved_lifecycle_operations(c, named_type(t, &p, expected.name))
		testing.expectf(t, operations.clone_fallible == expected.fallible, "%s: clone_fallible is %v", expected.name, operations.clone_fallible)
	}
	finalize_semantics(c)
	before, emitted := emit_llvm_module(c)
	if !testing.expect(t, emitted && c.error_count == 0) { report(c); return }
	// Without the lazy lifecycle sources the IR must not change.
	for info in c.types {
		members := make([dynamic]Symbol_Id, c.semantic_allocator)
		for member in info.members {
			symbol := symbol_of(c, member)
			if symbol.synth != .Clone && symbol.synth != .Try_Clone && symbol.hook != .Copy && symbol.hook != .Drop {
				append(&members, member)
			}
		}
		info.members = members[:]
	}
	clear(&c.lifecycles)
	after, emitted_again := emit_llvm_module(c)
	testing.expect(t, emitted_again && c.error_count == 0 && before == after,
	               "LLVM repeated lifecycle member lookup or classification")
	testing.expect(t, len(c.lifecycles) == 0, "LLVM repopulated the checker's lifecycle cache")
}

@(test)
lifecycle_copy_dependencies_are_closed :: proc(t: ^testing.T) {
	cases := [][2]string{
		{"missing_operation", "no recorded operation"},
		{"wrong_operation", "no recorded operation"},
		{"missing_body", "copy operation has no registered procedure"},
		{"late_contribution", "requested after finalization"},
	}
	for entry in cases {
		broken := entry[0]
		p: Checked
		check_for_emission(&p, "package main; Record :: struct { value: int } main :: proc() { x: Record = {}; y := x.clone(); }")
		defer destroy_checked(&p)
		c := &p.c
		finalize_semantics(c)
		if !testing.expect(t, validate_emission_dependencies(c) && c.error_count == 0) { report(c); return }
		target: Type_Id
		for type, operations in c.lifecycle_operations {
			if operations.clone != INVALID_SYMBOL && underlying_info(c, type).kind == .Struct {
				target = type
				break
			}
		}
		if !testing.expect(t, target != INVALID_TYPE, "Record has no clone operation") { return }
		switch broken {
		case "missing_operation", "wrong_operation":
			operations := c.lifecycle_operations[target]
			operations.try_clone = broken == "missing_operation" ? INVALID_SYMBOL : operations.clone
			c.lifecycle_operations[target] = operations
		case "missing_body": clear(&c.synth_procs)
		case "late_contribution":
			// Clearing the marker models a late request; it must not change state.
			info := type_of(c, target)
			info.contributed -= {.Lifecycle, .Lifecycle_Enrolled}
			symbols_before, procs_before, members_before := len(c.symbols), len(c.synth_procs), len(info.members)
			checker := Checker{c = c}
			contribute_lifecycle_members(&checker, target)
			testing.expect(t, .Lifecycle not_in info.contributed && len(c.symbols) == symbols_before &&
			               len(c.synth_procs) == procs_before && len(info.members) == members_before,
			               "a late lifecycle request mutated semantic state")
		}
		module, emitted := emit_llvm_module(c)
		testing.expectf(t, !emitted && module == "", "%s lifecycle dependency was accepted", broken)
		expect_rejection(t, c, entry[1])
	}
}

@(test)
converted_string_temporary_is_cleaned_up :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
make_key :: proc() -> string { return "x" + ""; }
main :: proc() {
    m: map[string]int = {};
    m["x"] = 1;
    _ = m.find(make_key());
}
`)
	if !ok { return }
	main_ir := function_text(t, module, "define internal void @loke.p.main()")
	made := strings.index(main_ir, "call %loke.string @loke.p.make_key()")
	if !testing.expect(t, made >= 0) { return }
	after_make := main_ir[made:]
	lookup := strings.index(after_make, ".find(")
	release := strings.index(after_make, "call void @loke_rt_v1_string_release")
	testing.expectf(t, lookup >= 0 && release > lookup, "converted query key was not released:\n%s", main_ir)
}

@(test)
artifact_extension_ignores_dotted_parent_directories :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	actual := replace_ext("release.v2/program", ".ll")
	testing.expectf(t, actual == "release.v2/program.ll", "unexpected artifact path %q", actual)
	when ODIN_OS == .Windows {
		actual = replace_ext(`C:\release.v2\program`, ".ll")
		testing.expectf(t, actual == `C:\release.v2\program.ll`, "unexpected artifact path %q", actual)
	}
}

@(test)
assembly_temporaries_include_the_source_identity :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	target := target_info(.Windows_Amd64, .X86_64)
	first := assembly_object_path(`C:\one\helper.asm`, `C:\out\program.exe`, target)
	second := assembly_object_path(`C:\two\helper.asm`, `C:\out\program.exe`, target)
	again := assembly_object_path(`c:\ONE\helper.asm`, `C:\out\program.exe`, target)
	testing.expectf(t, first != second, "different assembly sources collide at %q", first)
	testing.expectf(t, (first == again) == PATHS_FOLD_CASE, "a source path in another case produced %q and %q", first, again)
}

// Fixed-size allocas move to the entry block; runtime-sized ones stay put.
@(test)
fixed_allocas_reach_the_entry_block :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	body :=
		"define void @first(i64 %n) {\n" +
		"entry:\n" +
		"  br label %loop\n" +
		"loop:\n" +
		"  %pack = alloca i8, i64 %n\n" +
		"  br label %loop\n" +
		"}\n"
	expected :=
		"define void @first(i64 %n) {\n" +
		"entry:\n" +
		"  %pair = alloca { i64, i64 }\n" +
		"  %byte = alloca i8\n" +
		"  br label %loop\n" +
		"loop:\n" +
		"  %pack = alloca i8, i64 %n\n" +
		"  br label %loop\n" +
		"}\n"
	c := test_compiler("package main;")
	defer destroy_compilation(&c)
	e := make_emitter(&c)
	entry := len("define void @first(i64 %n) {\nentry:\n")
	spliced := strings.builder_make()
	write_function(&e, &spliced, body, entry, {"  %pair = alloca { i64, i64 }", "  %byte = alloca i8"})
	actual := strings.to_string(spliced)
	testing.expectf(t, actual == expected, "unexpected prologue splice:\n%s", actual)

	unchanged := strings.builder_make()
	write_function(&e, &unchanged, body, entry, nil)
	testing.expect(t, strings.to_string(unchanged) == body)
	testing.expect(t, !e.failed && c.error_count == 0, "an ordinary splice reported a failure")

	// No entry block fails the module.
	orphan := strings.builder_make()
	write_function(&e, &orphan, "declare void @outside()\n", 0, {"  %x = alloca i8"})
	testing.expect(t, e.failed && c.error_count == 1, "a dropped prologue was not reported")
}

@(test)
toolchain_discovery_picks_the_newest_complete_version :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := fmt.tprintf("loke-sdk-test-%d", os.get_pid())
	defer remove_tree(root)
	// Every version holds `ucrt` except the newest, which must be skipped.
	for version in ([]string{"10.0.19041.0", "10.0.22621.0", "10.0.26100.0"}) {
		dir := join_path({root, version})
		os.make_directory_all(version == "10.0.26100.0" ? dir : join_path({dir, "ucrt"}))
	}
	found := newest_containing({join_path({root, "*"})}, "ucrt")
	testing.expectf(t, filepath.base(found) == "10.0.22621.0", "picked %q", found)
}

// Nesting just under the limit goes through checking and emission. The limit
// was once 128, so a 140-term `||` chain was rejected; a nested call costs two
// levels, one for the call and one for its argument.
@(test)
nesting_below_the_limit_is_compiled :: proc(t: ^testing.T) {
	text := strings.concatenate(
		{
			"package main;\nid :: proc(v: int) -> int { return v; }\nmain :: proc() {\n\tx := 3;\n\tb := x > 0",
			strings.repeat(" || x > 1", 2000, context.temp_allocator),
			";\n\ty := ",
			strings.repeat("id(", 1000, context.temp_allocator),
			"x",
			strings.repeat(")", 1000, context.temp_allocator),
			";\n}\n",
		},
		context.temp_allocator,
	)
	p: Checked
	check_for_emission(&p, text)
	defer destroy_checked(&p)
	if !testing.expectf(t, p.c.error_count == 0, "expected no diagnostics, got %d", p.c.error_count) {
		return
	}
	finalize_semantics(&p.c)
	_, emitted := emit_llvm_module(&p.c)
	testing.expect(t, emitted, "deep nesting did not emit")
}

@(test)
debug_else_if_conditions_keep_their_source_locations :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
choose :: proc(x: int) -> int {
    if (x == 1) {
        return 10;
    }
    else if (
        y := x;
        y == 2
    ) {
        return 20;
    }
    else {
        return 30;
    }
}
main :: proc() { assert(choose(2) == 20); }
`, debug_info = true)
	if !ok { return }
	expected := [2]int{3, 8}
	conditions := 0
	for line in strings.split_lines(function_text(t, module, "define internal i64 @loke.p.choose("), context.temp_allocator) {
		if !strings.contains(line, " = icmp eq i64 ") { continue }
		if !testing.expect(t, conditions < len(expected)) { return }
		_, _, location := strings.partition(line, ", !dbg ")
		definition := fmt.tprintf("\n%s = !DILocation(line: %d,", location, expected[conditions])
		testing.expectf(t, location != "" && strings.contains(module, definition),
		                "condition %d has no location on source line %d:\n%s", conditions + 1, expected[conditions], line)
		conditions += 1
	}
	testing.expectf(t, conditions == len(expected), "expected two conditions, got %d", conditions)
}

// Installing a prebuilt runtime set renames its staging directory, which
// Windows refuses while another process, typically a scanner, holds one of its
// files open. `rename_directory` waits the hold out instead of giving up on the
// cache. No other host holds a directory so.
@(test)
rename_directory_waits_for_a_held_file :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		return
	}
	root := fmt.tprintf("loke-rename-held-%d", os.get_pid())
	defer remove_tree(root)
	from, to := fmt.tprintf("%s/staging", root), fmt.tprintf("%s/installed", root)
	if !testing.expect(t, os.make_directory_all(from) == nil, "cannot create the staging directory") {
		return
	}
	held, open_err := os.open(fmt.tprintf("%s/alloc.o", from), {.Read, .Write, .Create})
	if !testing.expectf(t, open_err == nil, "cannot create a file in it: %v", open_err) {
		return
	}
	if os.rename(from, to) == nil {
		os.close(held)
		testing.expect(t, false, "the directory moved while a file in it was open, so nothing here is held")
		return
	}
	release := thread.create_and_start_with_poly_data(held, proc(held: ^os.File) {
		time.sleep(100 * time.Millisecond)
		os.close(held)
	})
	err := rename_directory(from, to)
	thread.join(release)
	thread.destroy(release)
	testing.expectf(t, err == nil && os.exists(to), "the rename gave up while the file was held: %v", err)
}

// The loser of a race to install a set finds the winner's in place, which is a
// refusal no wait changes.
@(test)
rename_directory_does_not_wait_on_an_existing_target :: proc(t: ^testing.T) {
	root := fmt.tprintf("loke-rename-exists-%d", os.get_pid())
	defer remove_tree(root)
	from, to := fmt.tprintf("%s/staging", root), fmt.tprintf("%s/installed", root)
	if !testing.expect(t, os.make_directory_all(from) == nil && os.make_directory_all(to) == nil, "cannot create the directories") {
		return
	}
	// An installed set holds its objects, and it is a directory holding
	// something that every host refuses to replace.
	if !testing.expect(t, os.write_entire_file(fmt.tprintf("%s/alloc.o", to), []byte{0}) == nil, "cannot write the installed set") {
		return
	}
	started := time.tick_now()
	err := rename_directory(from, to)
	testing.expectf(t, err != nil, "the rename replaced an installed set")
	testing.expectf(t, time.tick_since(started) < time.Second, "the rename waited %v for a target that will not go away", time.tick_since(started))
}

// An optimized build that links the runtime as bitcode compiles every runtime
// file with `-flto` except the CPU check, which stays machine code in a command
// of its own; an unoptimized build compiles them all in one command, as before.
// Only an unoptimized build never asks for lld-link.
@(test)
runtime_bitcode_keeps_the_cpu_check_native :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	sources := []string{"runtime/alloc.c", "runtime/cpu.c", "runtime/panic.c"}
	target := target_info(.Windows_Amd64, .X86_64)
	has :: proc(command: []string, word: string) -> bool {
		for each in command {
			if each == word { return true }
		}
		return false
	}
	plain := runtime_compile_commands("clang", "runtime", sources, nil, target, .Speed, false)
	if testing.expectf(t, len(plain) == 1, "an unoptimized set took %d commands", len(plain)) {
		testing.expect(t, !has(plain[0], "-flto"), "a machine-code set was compiled with -flto")
		testing.expect(t, has(plain[0], "runtime/cpu.c") && has(plain[0], "runtime/alloc.c"), "a source is missing from the one command")
	}
	bitcode := runtime_compile_commands("clang", "runtime", sources, nil, target, .Speed, true)
	if testing.expectf(t, len(bitcode) == 2, "a bitcode set took %d commands", len(bitcode)) {
		testing.expect(t, has(bitcode[0], "-flto") && has(bitcode[0], "runtime/alloc.c") && has(bitcode[0], "runtime/panic.c"), "the runtime was not compiled to bitcode")
		testing.expect(t, !has(bitcode[0], "runtime/cpu.c"), "the CPU check was compiled to bitcode")
		testing.expect(t, has(bitcode[1], "runtime/cpu.c") && !has(bitcode[1], "-flto"), "the CPU check is not machine code of its own")
		testing.expect(t, has(bitcode[1], "-O2") && has(bitcode[1], "-march=x86-64"), "the CPU check lost the build's code-generation flags")
	}
	testing.expect(t, !links_runtime_bitcode(`C:\Program Files\LLVM\bin\clang.exe`, .None, target), "an unoptimized build links bitcode")
	testing.expect(t, !links_runtime_bitcode("clang", .Speed, target), "a clang found on PATH, with no directory, was taken to have lld-link beside it")
}

// What `main`'s frame holds at `-opt=none` for a literal of `count` entries: its unwind
// actions, its allocas, and the values used outside the block defining them, each of
// which unoptimized code generation gives a stack slot.
@(private = "file")
Literal_Frame :: struct {
	actions, allocas, crossing: int,
}

@(private = "file")
literal_frame :: proc(t: ^testing.T, open, entry, close: string, count: int) -> (frame: Literal_Frame, ok: bool) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package main;\nmain :: proc() {\n\tm := ")
	strings.write_string(&b, open)
	for index in 0 ..< count {
		if index > 0 { strings.write_string(&b, ", ") }
		numbered, _ := strings.replace_all(entry, "#", fmt.tprint(index), context.temp_allocator)
		strings.write_string(&b, numbered)
	}
	strings.write_string(&b, close)
	strings.write_string(&b, ";\n}\n")
	module, emitted := emitted_module(t, strings.to_string(b), panic_unwind = true)
	if !emitted { return }
	body := function_text(t, module, "define internal void @loke.p.main()")
	if body == "" { return }
	defined := make(map[string]string, 64, context.temp_allocator)
	block := "entry"
	for line in strings.split_lines(body, context.temp_allocator)[1:] {
		if len(line) > 0 && line[0] != ' ' && strings.has_suffix(line, ":") {
			block = line[:len(line) - 1]
			continue
		}
		text := strings.trim_left_space(line)
		name := ""
		if equals := strings.index(text, " = "); strings.has_prefix(text, "%") && equals > 0 {
			name, text = text[:equals], text[equals + 3:]
			if strings.has_prefix(text, "alloca ") {
				frame.allocas += 1
				if strings.has_prefix(name, "%ulive.") {
					frame.actions = len(text)
				}
				continue
			}
		}
		for rest := text; len(rest) > 0; {
			at := strings.index_byte(rest, '%')
			if at < 0 { break }
			end := at + 1
			for end < len(rest) && (rest[end] == '.' || rest[end] == '_' || rest[end] >= '0' && rest[end] <= '9' || rest[end] >= 'a' && rest[end] <= 'z' || rest[end] >= 'A' && rest[end] <= 'Z') {
				end += 1
			}
			if from, found := defined[rest[at:end]]; found && from != block {
				frame.crossing += 1
			}
			rest = rest[end:]
		}
		if name != "" { defined[name] = block }
	}
	return frame, true
}

// design.md "Maps": a literal's entries share their storage, so its frame does not
// grow with it at `-opt=none`. Each entry of a map literal took unwind actions of its
// own and left the entry and its value live across the check for a failed insertion,
// and 100000 of them overflowed the stack. `actions` is the text of the action
// array's alloca, whose length grows with its count.
@(test)
long_literal_frames_do_not_grow :: proc(t: ^testing.T) {
	Literal :: struct { open, entry, close: string }
	literals := []Literal{{"map[string]string{ ", `"k#" = "v#"`, " }"}, {"[dynamic]string{ ", `"v#"`, " }"}}
	for literal in literals {
		small, small_ok := literal_frame(t, literal.open, literal.entry, literal.close, 20)
		large, large_ok := literal_frame(t, literal.open, literal.entry, literal.close, 200)
		if !small_ok || !large_ok { return }
		testing.expectf(t, small == large, "%s: 20 entries left %v in the frame, 200 left %v", literal.open, small, large)
	}
}

// A phi after `&&`, `||` or a conditional names the block each value leaves,
// so no block is opened only to be named: none holds just a branch.
@(test)
short_circuit_phis_name_their_own_blocks :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
pick :: proc(a, b: int) -> int {
    both := a > 0 && b > 0;
    either := a > 0 || (b > 0 && a < b);
    return (a if either else b) if both else b;
}
main :: proc() { _ = pick(1, 2); }
`)
	if !ok { return }
	body := function_text(t, module, "@loke.p.pick(")
	if body == "" { return }
	lines := strings.split_lines(body, context.temp_allocator)
	phis := 0
	for line, index in lines {
		phis += strings.contains(line, " = phi ") ? 1 : 0
		if strings.has_suffix(line, ":") && index + 1 < len(lines) && strings.has_prefix(lines[index + 1], "  br label %") {
			testing.expectf(t, false, "block `%s` only branches", line)
		}
	}
	testing.expect_value(t, phis, 5)
}

// Dispatch on a union's tag is one `switch`, never a chain of tag comparisons:
// in a type switch, `==`, a widening, a drop, a clone and hashing alike.
// `tests/ll/union_format_switch.loke` checks formatting, which needs `core:fmt`.
@(test)
union_dispatch_is_one_switch :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
Shape :: union { none, circle: int, square: int, label: string }
Narrow :: (circle: int | square: int);
Wide :: (circle: int | square: int | other:);
area :: proc(s: Shape) -> int {
    switch (s) {
    case .circle(r): return r * 3;
    case .square(w): return w * w;
    case .none, .label: return 0;
    }
}
same :: proc(a, b: Shape) -> bool { return a == b; }
widen :: proc(n: Narrow) -> Wide { return n; }
main :: proc() {
    s := Shape.label("x".copy());
    _ = area(s);
    _ = same(Shape.circle(1), Shape.square(1));
    _ = widen(Narrow.circle(2));
    seen := map[Shape]int{};
    seen[s.clone()] = 1;
}
`)
	if !ok { return }
	// Each dispatch by the label its `switch` goes to: a user procedure's own,
	// or the first switch to a label only that dispatch makes.
	Dispatch :: struct { what, procedure, target: string }
	dispatches := []Dispatch {
		{"a type switch", "@loke.p.area(", "label %typecase.body."},
		{"`==`", "@loke.p.same(", "label %unioneq.hit."},
		{"a widening", "@loke.p.widen(", "label %widen.hit."},
		{"a drop", "", "label %uniondrop.hit."},
		{"a clone", "", "label %unionclone.hit."},
		{"hashing", "", "label %unionhash.hit."},
	}
	for dispatch in dispatches {
		at := strings.index(module, dispatch.procedure != "" ? dispatch.procedure : dispatch.target)
		if !testing.expectf(t, at >= 0, "%s was not emitted", dispatch.what) { continue }
		begin := strings.last_index(module[:at], "\ndefine ")
		length := strings.index(module[at:], "\n}")
		if !testing.expectf(t, begin >= 0 && length >= 0, "%s is not inside a definition", dispatch.what) { continue }
		body := module[begin:at + length]
		switches := 0
		for line in strings.split_lines(body, context.temp_allocator) {
			if strings.has_prefix(line, "  switch i8 ") && strings.contains(line, dispatch.target) {
				switches += 1
			}
			// Only `==` compares two tags; none is compared with a variant's number.
			if strings.contains(line, "= icmp eq i8 ") {
				_, numbered := strconv.parse_int(line[strings.last_index(line, " ") + 1:])
				testing.expectf(t, !numbered, "%s compares tags one by one: %s", dispatch.what, line)
			}
		}
		testing.expectf(t, switches >= 1, "%s does not dispatch with a switch", dispatch.what)
	}
}

// Every use of the same large constant copies from one private global, as every
// use of the same text reads one literal.
@(test)
equal_constants_share_one_global :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
TABLE :: [1024]int{1, 2, 3, 4};
VIEW := []int{5, 6, 7};
OTHER := []int{5, 6, 7};
main :: proc() {
    first := TABLE;
    second := TABLE;
    _ = first[1] + second[2] + VIEW[0] + OTHER[0];
}
`)
	if !ok { return }
	tables, views := 0, 0
	for line in strings.split_lines(module, context.temp_allocator) {
		if strings.contains(line, "= private unnamed_addr constant [1024 x i64]") { tables += 1 }
		if strings.contains(line, "= private unnamed_addr constant [3 x i64]") { views += 1 }
	}
	testing.expectf(t, tables == 1, "%d globals hold `TABLE`", tables)
	testing.expectf(t, views == 1, "%d globals hold the read-only slice literals", views)
}

// Interning shares read-only storage only: a `[]mut T` literal keeps its own
// elements, which a write through one must not show in another. A large zero
// is one global per type for the whole module.
@(test)
mutable_slice_literals_keep_their_own_storage :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
FIRST := []mut int{5, 6, 7};
SECOND := []mut int{5, 6, 7};
Big :: struct { cells: [1024]int }
cell :: proc(big: Big, at: int) -> int { return big.cells[at]; }
main :: proc() {
    FIRST[0] = 1;
    _ = SECOND[0] + cell(Big{}, 0) + cell(Big{}, 1);
}
`)
	if !ok { return }
	mutable, zeros := 0, 0
	for line in strings.split_lines(module, context.temp_allocator) {
		if strings.contains(line, "= private global [3 x i64]") { mutable += 1 }
		if strings.has_prefix(line, LARGE_ZERO_PREFIX) { zeros += 1 }
	}
	testing.expectf(t, mutable == 2, "%d globals hold the two mutable slice literals", mutable)
	testing.expectf(t, zeros == 1, "%d globals hold the large zero of one type", zeros)
}

// A conditional whose arm diverges still meets in a phi that names only blocks
// that branch to it: each incoming block exists, and its terminator names the
// phi's block.
@(test)
phi_after_a_diverging_arm_names_its_predecessors :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
stop :: proc() -> ! { panic("stop"); }
pick :: proc(c: bool, n: int) -> int {
    a: int = n if c else stop();
    b: int = stop() if n > 3 else n + 1;
    return a + b;
}
main :: proc() { _ = pick(true, 2); }
`)
	if !ok { return }
	body := function_text(t, module, "@loke.p.pick(")
	if body == "" { return }
	lines := strings.split_lines(body, context.temp_allocator)[1:]
	// Each block's last line.
	terminators := make(map[string]string, context.temp_allocator)
	block, last := "entry", ""
	for line in lines {
		if strings.has_suffix(line, ":") && !strings.has_prefix(line, " ") {
			terminators[block] = last
			block = line[:len(line) - 1]
		} else if strings.trim_space(line) != "" {
			last = line
		}
	}
	terminators[block] = last
	phis := 0
	block = "entry"
	for line in lines {
		if strings.has_suffix(line, ":") && !strings.has_prefix(line, " ") {
			block = line[:len(line) - 1]
			continue
		}
		if !strings.contains(line, " = phi ") {
			continue
		}
		phis += 1
		rest := line
		for at := strings.index(rest, ", %"); at >= 0; at = strings.index(rest, ", %") {
			rest = rest[at + len(", %"):]
			incoming := rest[:strings.index_byte(rest, ' ')]
			terminator, known := terminators[incoming]
			testing.expectf(t, known, "a phi in `%s` names `%s`, which is no block", block, incoming)
			reaches := strings.contains(terminator, fmt.tprintf("%%%s,", block)) || strings.has_suffix(terminator, fmt.tprintf("%%%s", block))
			testing.expectf(t, reaches, "`%s` ends in `%s`, which does not reach the phi in `%s`", incoming, terminator, block)
		}
	}
	testing.expect(t, phis > 0, "no phi joins the arms")
}

// A procedure nothing calls is checked and not emitted (`prune_unreachable`); one
// reached only through a witness table is, and an export is reached by its host.
@(test)
unreachable_definitions_are_not_emitted :: proc(t: ^testing.T) {
	p: Checked
	check_for_emission(&p, `package main;
Drawable :: interface($Self: type) { slot size: proc(self) -> int; }
Circle :: struct { radius: int }
Square :: struct { side: int }
impl Circle { size :: proc(self) -> int { return self.radius; } }
impl Square { size :: proc(self) -> int { return self.side; } }
through_view :: proc(target: dyn Drawable) -> int { return target.size(); }
unused :: proc() -> int { s := Square{2}; return through_view((dyn Drawable)(&s)); }
@(export, link_name = "hosted")
hosted :: proc "c" () -> i32 { return helper(); }
helper :: proc() -> i32 { return 7; }
main :: proc() { c := Circle{3}; assert(through_view((dyn Drawable)(&c)) == 3); }
`)
	defer destroy_checked(&p)
	c := &p.c
	reject_entry_export(c, check_exports(c))
	if !testing.expect(t, c.error_count == 0) { report(c); return }
	c.debug_info = true
	finalize_semantics(c)
	module, emitted := emit_llvm_module(c)
	if !testing.expect(t, emitted && c.error_count == 0) { report(c); return }
	for kept in ([]string{"@loke.p.through_view(", "@loke.p.Circle.size(", "@loke.w.Drawable.Circle = ", "@hosted(", "@loke.p.helper("}) {
		testing.expectf(t, strings.contains(module, kept), "`%s` was dropped", kept)
	}
	for dropped in ([]string{"@loke.p.unused", "@loke.p.Square.size", "@loke.w.Drawable.Square"}) {
		testing.expectf(t, !strings.contains(module, dropped), "`%s` was emitted", dropped)
	}
	// A dropped table has no variable for a natvis rule to compare with.
	testing.expect(t, strings.count(module, `!DIGlobalVariable(name: "witness$`) == 1, "the module does not describe one witness table")
	testing.expectf(t, strings.count(c.natvis, `Condition="witness == &amp;witness$`) == 2, "natvis names a dropped witness table:\n%s", c.natvis)
}

// A view of one instance of a generic interface never holds another instance's
// witness, so no natvis rule compares it with one.
@(test)
natvis_compares_a_view_with_its_own_instances_witnesses :: proc(t: ^testing.T) {
	p: Checked
	check_for_emission(&p, `package main;
Holds :: interface($Self: type, $T: type) { slot take: proc(self) -> T; }
Number :: struct { n: int }
impl Number {
    take :: proc(self) -> int { return self.n; }
}
Flag :: struct { set: bool }
impl Flag {
    take :: proc(self) -> bool { return self.set; }
}
main :: proc() {
    number, flag := Number{3}, Flag{true};
    n := (dyn Holds(int))(&number);
    f := (dyn Holds(bool))(&flag);
    assert(f.take() && n.take() == 3);
}
`)
	defer destroy_checked(&p)
	c := &p.c
	if !testing.expect(t, c.error_count == 0) { report(c); return }
	c.debug_info = true
	finalize_semantics(c)
	_, emitted := emit_llvm_module(c)
	if !testing.expect(t, emitted && c.error_count == 0) { report(c); return }
	// Each view names its one witness in a display string and in an expansion.
	testing.expectf(t, strings.count(c.natvis, `Condition="witness == &amp;witness$`) == 4, "natvis compares a view with another instance's witness:\n%s", c.natvis)
}

// The System V classification of an array ends however many elements of no size
// it has.
@(test)
sysv_classifies_many_elements_of_no_size :: proc(t: ^testing.T) {
	p: Checked
	check_for_emission(&p, `package main;
T :: struct { x: i32, y: [4000000000][0]u8 }
@(export) f :: proc "c" (t: T) -> T { return t; }
main :: proc() {}
`)
	defer destroy_checked(&p)
	c := &p.c
	reject_entry_export(c, check_exports(c))
	if !testing.expect(t, c.error_count == 0) { report(c); return }
	c.target = target_info(.Linux_Amd64, .X86_64)
	finalize_semantics(c)
	module, emitted := emit_llvm_module(c)
	if !testing.expect(t, emitted && c.error_count == 0) { report(c); return }
	testing.expect(t, strings.contains(module, "define i32 @f(i32 %arg0) uwtable"), "the record does not cross in an integer register")
}

// design.md "@(stack_size=N)": a frame larger than a page touches each page as it
// opens, which LLVM does on Windows unasked. There the attribute would name a
// procedure to call instead.
@(test)
every_linux_function_probes_its_stack :: proc(t: ^testing.T) {
	for id in ([]Target_Id{.Linux_Amd64, .Windows_Amd64}) {
		p: Checked
		check_for_emission(&p, `package main;
Held :: struct { a: [dynamic]string, b: string }
@(export) f :: proc "c" (n: i32) -> i32 { return n; }
main :: proc() { held := Held{b = "a"}; assert(held.b == "a"); }
`)
		defer destroy_checked(&p)
		c := &p.c
		reject_entry_export(c, check_exports(c))
		if !testing.expect(t, c.error_count == 0) { report(c); return }
		c.target = target_info(id, .X86_64)
		finalize_semantics(c)
		module, emitted := emit_llvm_module(c)
		if !testing.expect(t, emitted && c.error_count == 0) { report(c); return }
		for line in strings.split_lines_iterator(&module) {
			if strings.has_prefix(line, "define ") {
				probes := strings.contains(line, `"probe-stack"="inline-asm"`)
				testing.expectf(t, probes == (id == .Linux_Amd64), "%v: %s", id, line)
			}
		}
	}
}

// compiler-architecture.md "Union layout": a union's payload is spelled in
// units of its alignment, in its storage and in a constant, so a copy moves
// words, and nothing is spelled after the tag.
@(test)
union_copies_move_words :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
Words :: union { ok: [3]int, err: u8 }
Halves :: union { ok: [3]i32, err: u8 }
Shorts :: union { ok: [3]i16, err: u8 }
Bytes :: union { ok: [5]u8, none }
Wide :: union { ok: [2]i128, err: u8 }
words: Words = .ok({1, 2, 3});
failed: Words = .err(7);
halves: Halves = .ok({1, 2, 3});
shorts: Shorts = .ok({1, 2, 3});
bytes: Bytes = .ok({1, 2, 3, 4, 5});
wide: Wide = .ok({1, 2});
main :: proc() {
    copy := words;
    assert(copy == words && failed != words);
    halves = .err(1); shorts = .err(1); bytes = .none; wide = .err(1);
}
`)
	if !ok { return }
	for spelled in ([]string {
		"{ i64, [2 x i64], i8 }\n", "{ i32, [2 x i32], i8 }\n", "{ i16, [2 x i16], i8 }\n", "{ i8, [4 x i8], i8 }\n",
		"{ i128, [1 x i128], i8 }\n",
		"{ i64 1, [2 x i64] [i64 2, i64 3], i8 0 }\n", "{ i64 7, [2 x i64] zeroinitializer, i8 1 }\n",
		"{ i32 1, [2 x i32] [i32 2, i32 3], i8 0 }\n", "{ i16 1, [2 x i16] [i16 2, i16 3], i8 0 }\n",
		"{ i8 1, [4 x i8] [i8 2, i8 3, i8 4, i8 5], i8 0 }\n", "{ i128 1, [1 x i128] [i128 2], i8 0 }\n",
	}) {
		testing.expectf(t, strings.contains(module, spelled), "the module has no `%s`", strings.trim_space(spelled))
	}
}

// A struct or a union copied from one place to another moves as bytes, also
// when the address it goes to is computed in between or it goes into a union
// being built, and a zeroed one is set as bytes: none of them is a first-class
// load or store.
@(test)
aggregate_copies_and_zeroes_move_bytes :: proc(t: ^testing.T) {
	module, ok := emitted_module(t, `package main;
Pair :: struct { left: int, right: int, kind: u8 }
Maybe :: union { some: Pair, none }
Grid :: struct { cells: [4]Pair }
main :: proc() {
    first := Pair{1, 2, 3};
    second := first;
    grid := Grid{};
    maybe: Maybe = .some(grid.cells[1]);
    other := maybe;
    assert(maybe == other && second.kind == 3);
}
`)
	if !ok { return }

	// The line of `module` that writes to the local `name`, less the numbers
	// that tell one local from another.
	written :: proc(module, name: string) -> string {
		at := strings.index(module, fmt.tprintf("(ptr %%%s.", name))
		if at < 0 {
			return ""
		}
		line := module[at:][:strings.index_byte(module[at:], '\n')]
		spelled := strings.builder_make(context.temp_allocator)
		for index := 0; index < len(line); index += 1 {
			if line[index] == '.' && index + 1 < len(line) && line[index + 1] >= '0' && line[index + 1] <= '9' {
				for index + 1 < len(line) && line[index + 1] >= '0' && line[index + 1] <= '9' {
					index += 1
				}
				continue
			}
			strings.write_byte(&spelled, line[index])
		}
		return strings.to_string(spelled)
	}
	for expected in ([][2]string {
		{"second", "(ptr %second, ptr %first, i64 24, i1 false)"},
		{"grid", "(ptr %grid, i8 0, i64 96, i1 false)"},
		{"other", "(ptr %other, ptr %maybe, i64 32, i1 false)"},
	}) {
		line := written(module, expected[0])
		testing.expectf(t, line == expected[1], "`%s` is written by `%s`", expected[0], line)
	}
	// The payload, read through the address of an element, and the built union.
	main := function_text(t, module, "@loke.p.main()")
	testing.expect(t, strings.count(main, ", i64 24, i1 false)") == 2, "the payload is not copied into the union")
	testing.expect(t, strings.count(main, "llvm.memcpy.p0.p0.i64(ptr %maybe.") == 1, "the built union is not copied")
}

// A load that a copy replaced goes, unless something else names its value. One
// name may open another.
@(test)
a_copied_load_stays_only_for_another_use :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	copy :: "  call void @llvm.memcpy.p0.p0.i64(ptr %b, ptr %a, i64 16, i1 false)\n"
	body := "  %t1 = load %T, ptr %a\n" + copy +
		"  %t12 = load %T, ptr %a\n" + copy +
		"  %t13 = extractvalue %T %t12, 0\n" +
		"  %t2 = load %T, ptr %a, align 1\n" + copy +
		"  ret void\n}\n"
	expected := copy +
		"  %t12 = load %T, ptr %a\n" + copy +
		"  %t13 = extractvalue %T %t12, 0\n" + copy +
		"  ret void\n}\n"
	out := strings.builder_make()
	write_without_unused_loads(&out, body, {"%t1", "%t12", "%t2"})
	testing.expectf(t, strings.to_string(out) == expected, "written as:\n%s", strings.to_string(out))

	unchanged := strings.builder_make()
	write_without_unused_loads(&unchanged, body, nil)
	testing.expect(t, strings.to_string(unchanged) == body)
}

// `Loaded_Value.end` is an offset into one builder: after a switch to another,
// the newest `load` is forgotten even where the new builder reaches that length.
@(test)
a_new_builder_forgets_the_newest_load :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	e: Emitter
	load(&e, "i32", "%p")
	testing.expect(t, loaded_is_newest(&e))
	held := len(e.b.buf)
	use_builder(&e, strings.builder_make())
	for len(e.b.buf) < held { strings.write_byte(&e.b, ' ') }
	testing.expect(t, !loaded_is_newest(&e))
}
