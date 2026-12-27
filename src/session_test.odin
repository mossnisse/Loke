package lokec

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

@(private)
session_test_config :: proc() -> Compilation_Config {
	config := DEFAULT_COMPILATION_CONFIG
	config.collections = make([]string, 2, context.temp_allocator)
	config.collections[0] = fmt.tprintf("base=%s", canonical_dir("base"))
	config.collections[1] = fmt.tprintf("core=%s", canonical_dir("core"))
	return config
}

@(private)
session_fixture :: proc(t: ^testing.T, name: string) -> string {
	root := fmt.tprintf("tests/tmp/session-%d-%s", os.get_pid(), name)
	if !testing.expect(t, os.make_directory_all(root) == nil) { return "" }
	return root
}

@(private)
write_session_source :: proc(t: ^testing.T, path, text: string) -> bool {
	return testing.expect(t, os.write_entire_file(path, transmute([]u8)text) == nil)
}

@(private = "file")
expect_session_diagnostics :: proc(t: ^testing.T, a, b: ^Compiler) {
	testing.expect_value(t, a.error_count, b.error_count)
	if testing.expect_value(t, len(a.sources), len(b.sources)) {
		for source, index in a.sources {
			testing.expect_value(t, filepath.base(source.path), filepath.base(b.sources[index].path))
		}
	}
	if !testing.expect_value(t, len(a.diagnostics), len(b.diagnostics)) { return }
	for diagnostic, index in a.diagnostics {
		other := b.diagnostics[index]
		testing.expect_value(t, diagnostic.severity, other.severity)
		testing.expect_value(t, diagnostic.code, other.code)
		testing.expect_value(t, diagnostic.message, other.message)
		testing.expect_value(t, diagnostic.label, other.label)
		testing.expect_value(t, diagnostic.span, other.span)
		if !testing.expect_value(t, len(diagnostic.notes), len(other.notes)) { continue }
		for note, note_index in diagnostic.notes {
			testing.expect_value(t, note, other.notes[note_index])
		}
	}
}

// Rechecking reloads both package contents and manifest-selected dependencies.
// Compare each result, including a broken edit, with a new batch session.
@(test)
session_rechecks_match_fresh_compilations :: proc(t: ^testing.T) {
	root := session_fixture(t, "edits")
	if root == "" { return }
	defer remove_tree(root)
	app := join_path({root, "app"}, context.temp_allocator)
	for dir in ([]string{app, join_path({root, "lib", "values"}, context.temp_allocator), join_path({root, "replacement", "values"}, context.temp_allocator)}) {
		if !testing.expect(t, os.make_directory_all(dir) == nil) { return }
	}
	path := join_path({app, "main.loke"}, context.temp_allocator)
	manifest := join_path({app, "loke.project"}, context.temp_allocator)
	valid := `package main;
import "library:values";
main :: proc() {
    when (build_config(FEATURE, false)) { assert(LOKE_DEBUG); }
    assert(values.identity(7) == 7);
}`
	if !write_session_source(t, path, valid) ||
	   !write_session_source(t, manifest, "require library ../lib\n") ||
	   !write_session_source(t, join_path({root, "lib", "values", "values.loke"}, context.temp_allocator),
	                         "package values; @(public) identity :: proc(value: $T) -> T { return value; }") ||
	   !write_session_source(t, join_path({root, "replacement", "values", "values.loke"}, context.temp_allocator),
	                         "package values; @(public) identity :: proc(value: $T) -> T { return value + 2; }") { return }

	config := session_test_config()
	config.defines = []string{"FEATURE=true"}
	config.debug, config.opt_mode, config.panic_unwind = true, .Size, false
	// All caller-owned configuration storage may disappear after initialization.
	owned := config
	owned.defines = make([]string, len(config.defines))
	owned.collections = make([]string, len(config.collections))
	for entry, index in config.defines { owned.defines[index] = strings.clone(entry) }
	for entry, index in config.collections { owned.collections[index] = strings.clone(entry) }
	s: Compilation_Session
	initialized := init_session(&s, owned)
	for entry in owned.defines { delete(entry) }
	for entry in owned.collections { delete(entry) }
	delete(owned.defines)
	delete(owned.collections)
	defer destroy_session(&s)
	if !testing.expect(t, initialized) { return }
	testing.expect(t, !init_session(&s), "initializing a live session must not replace its state")
	testing.expect(t, s.compiler.debug && s.compiler.opt_mode == .Size && !s.compiler.panic_unwind)
	previous_ir := ""
	defer delete(previous_ir)
	for edit in 0 ..< 5 {
		switch edit {
		case 1:
			if !write_session_source(t, join_path({root, "lib", "values", "values.loke"}, context.temp_allocator),
			                         "package values; @(public) identity :: proc(value: $T) -> T { return value + 1; }") { return }
		case 2:
			if !write_session_source(t, manifest, "require library ../replacement\n") { return }
		case 3:
			if !write_session_source(t, path, "package main; main :: proc() { missing(); }") { return }
		case 4:
			if !write_session_source(t, path, valid) { return }
		}
		input := strings.clone(app)
		checked := check_session(&s, input)
		delete(input)
		fresh: Compilation_Session
		if !testing.expect(t, init_session(&fresh, config)) { destroy_session(&fresh); return }
		fresh_checked := check_session(&fresh, app)
		if checked != (edit != 3) { report(&s.compiler) }
		testing.expect_value(t, checked, edit != 3)
		testing.expect_value(t, checked, fresh_checked)
		expect_session_diagnostics(t, &s.compiler, &fresh.compiler)
		ir, emitted := emit_session_ir(&s)
		fresh_ir, fresh_emitted := emit_session_ir(&fresh)
		testing.expect_value(t, emitted, checked)
		testing.expect_value(t, emitted, fresh_emitted)
		testing.expect_value(t, ir, fresh_ir)
		if emitted {
			again, again_emitted := emit_session_ir(&s)
			testing.expect(t, again_emitted && again == ir, "repeated emission changed the checked program")
			if edit == 1 || edit == 2 {
				testing.expect(t, ir != previous_ir, "the edit reused obsolete IR")
			}
			delete(previous_ir)
			previous_ir = strings.clone(ir)
		}
		destroy_session(&fresh)
	}
}

@(test)
session_check_modes_preserve_entry_requirements :: proc(t: ^testing.T) {
	root := session_fixture(t, "modes")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "library.loke"}, context.temp_allocator)
	if !write_session_source(t, path, "package library; @(public) answer :: proc() -> int { return 42; }") { return }
	s: Compilation_Session
	defer destroy_session(&s)
	testing.expect(t, !check_session(&s, path))
	_, emitted := emit_session_ir(&s)
	testing.expect(t, !emitted)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	if !testing.expect(t, check_session(&s, path, documentation = true)) { report(&s.compiler); return }
	testing.expect(t, strings.contains(temporary_documentation(&s), "answer"))
	_, emitted = emit_session_ir(&s)
	testing.expect(t, !emitted, "documentation checking must not enable executable emission")
	testing.expect(t, !check_session(&s, path), "an executable still requires main")
	testing.expect(t, s.compiler.error_count > 0)
	destroy_session(&s)
	config := session_test_config()
	config.build_mode = .Obj
	if !testing.expect(t, init_session(&s, config) && check_session(&s, path)) { return }
	ir, generated := emit_session_ir(&s)
	testing.expect(t, generated && !strings.contains(ir, "define i32 @main("), "an object must not emit process entry")
	output := join_path({root, "library.obj"}, context.temp_allocator)
	testing.expect_value(t, emit_session(&s, Emission_Options{output = output, emit_ll = true}), 0)
	ll_path := replace_ext(output, ".ll")
	defer delete(ll_path)
	bytes, read_error := os.read_entire_file(ll_path, context.allocator)
	testing.expect(t, read_error == nil && string(bytes) == ir, "artifact emission differs from in-memory emission")
	delete(bytes)
	testing.expect_value(t, emit_session(&s, Emission_Options{}), 2)
	_, generated = emit_session_ir(&s)
	testing.expect(t, generated && len(s.compiler.diagnostics) == 0, "a missing output path must not block emission")
	unwritable := join_path({root, "missing", "library.obj"}, context.temp_allocator)
	testing.expect_value(t, emit_session(&s, Emission_Options{output = unwritable}), 2)
	testing.expect(t, s.compiler.error_count == 1 && s.compiler.diagnostics[0].code == "L0401")
	testing.expect(t, check_session(&s, path), "a new check must clear emission failures")
	_, generated = emit_session_ir(&s)
	testing.expect(t, generated)
}

// `document_project` allocates as it goes, so the page and everything built for
// it live only as long as the test's temporary allocator, as in the server.
@(private = "file")
temporary_documentation :: proc(s: ^Compilation_Session) -> string {
	context.allocator = context.temp_allocator
	return document_project(&s.compiler, s.compiler.root_package)
}

// compiler-guide.md "Interface files": the file means what the source does. An
// escaped import path binds what it decodes to; a comment spelling `proc` is
// not the keyword, nor one before a convention a convention; a foreign member
// keeps its block's convention, `"c"` by default; and a raw string keeps the CR
// it holds, which no checkout can then turn into a line end. Checked for
// Windows on any host, the target that has `stdcall`.
@(test)
interface_file_keeps_what_the_source_means :: proc(t: ^testing.T) {
	root := session_fixture(t, "interface")
	if root == "" { return }
	defer remove_tree(root)
	dep := join_path({root, "dep"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory_all(dep) == nil) { return }
	if !write_session_source(t, join_path({dep, "dep.loke"}, context.temp_allocator), "@(public)\npackage dep;\nT :: struct {}\n") { return }
	path := join_path({root, "probe.loke"}, context.temp_allocator)
	text := "@(public)\npackage probe;\nimport \"./d\\u0065p\";\nget :: proc() -> dep.T { return {}; }\n" +
		"foreign import user32 \"system:user32.lib\";\n" +
		"@(default_calling_convention=\"stdcall\")\nforeign user32 {\n\tnamed :: /** proc */ proc() -> u32 ---;\n\townconv :: proc /** a note */ \"c\" () -> u32 ---;\n}\n" +
		"foreign user32 {\n\tplain :: proc() -> u32 ---;\n}\n" +
		"TEXT :: `left\r\nright`;\n"
	if !write_session_source(t, path, text) { return }
	s: Compilation_Session
	defer destroy_session(&s)
	config := session_test_config()
	config.target_id = .Windows_Amd64
	if !testing.expect(t, init_session(&s, config)) { return }
	if !testing.expect(t, check_session(&s, root, documentation = true)) { report(&s.compiler); return }
	context.allocator = context.temp_allocator
	written, ok := interface_of_source(&s.compiler, path)
	testing.expect(t, ok)
	testing.expect_value(t, written,
		"// Generated by `lokec -api` from this directory's .loke files. Do not edit.\n\npackage probe;\n\n" +
		"import \"./d\\u0065p\";\n\nget :: proc() -> dep.T ---;\n\n" +
		"named ::  proc \"stdcall\" () -> u32 ---;\n\nownconv :: proc  \"c\" () -> u32 ---;\n\n" +
		"plain :: proc \"c\" () -> u32 ---;\n\nTEXT :: \"left\\r\\nright\";\n",
	)
}

// Odin's test allocator checks ordinary allocations and frees in this loop;
// the arena assertions also check release of virtual reservations.
@(test)
session_creation_and_destruction_release_owned_state :: proc(t: ^testing.T) {
	root := session_fixture(t, "lifetime")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "main.loke"}, context.temp_allocator)
	if !write_session_source(t, path, "package main; main :: proc() {}") { return }
	for iteration in 0 ..< 12 {
		s: Compilation_Session
		config := session_test_config()
		if iteration % 3 == 0 { config.defines = []string{"INVALID-NAME=1"} }
		initialized := init_session(&s, config)
		if initialized {
			testing.expect(t, check_session(&s, path))
			_, emitted := emit_session_ir(&s)
			testing.expect(t, emitted)
		} else {
			testing.expect(t, s.compiler.error_count == 1 && s.compiler.diagnostics[0].code == "L0388")
			testing.expect(t, !check_session(&s, path))
		}
		destroy_session(&s)
		testing.expect(t, !s.initialized && !s.compiler.semantic_initialized && len(s.compiler.sources) == 0 && len(s.compiler.diagnostics) == 0)
		testing.expect(t, s.configuration_arena.curr_block == nil && s.scratch_arena.curr_block == nil && s.compiler.emission_arena.curr_block == nil)
		destroy_session(&s)
	}
}

// A host that never frees its temp allocator must not grow it by checking.
@(test)
session_checks_leave_the_callers_temp_allocator_alone :: proc(t: ^testing.T) {
	root := session_fixture(t, "caller-temp")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "main.loke"}, context.temp_allocator)
	if !write_session_source(t, path, "package main; import \"core:fmt\"; main :: proc() { fmt.println(1); }") { return }
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }

	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	caller_temp := mem.tracking_allocator(&tracker)
	{
		context.temp_allocator = caller_temp
		testing.expect(t, check_session_incremental(&s, path))
		testing.expect(t, check_session_incremental(&s, path))
		testing.expect(t, check_session(&s, path))
	}
	testing.expectf(t, tracker.total_allocation_count == 0, "%d allocations on the caller's temp allocator", tracker.total_allocation_count)
}

@(private = "file")
snapshot_test_symbol :: proc(t: ^testing.T, s: ^Compilation_Session, snapshot: Compilation_Snapshot, file: u32, name: string) -> Symbol_Handle {
	handles, found := query_symbols(s, snapshot, file)
	if !testing.expect(t, found) { return {} }
	for handle in handles {
		if symbol, ok := query_symbol(s, handle); ok && symbol.name == name { return handle }
	}
	testing.expect(t, false, fmt.tprintf("missing query symbol %s", name))
	return {}
}

@(private = "file")
snapshot_test_position :: proc(t: ^testing.T, s: ^Compilation_Session, snapshot: Compilation_Snapshot, file: u32, text, needle: string) -> Query_Position {
	offset := strings.index(text, needle)
	if !testing.expect(t, offset >= 0) { return {} }
	position, found := query_at(s, snapshot, file, u32(offset))
	testing.expect(t, found, fmt.tprintf("missing query at %s", needle))
	return position
}

// The same source loader checks overlays and disk, and the same package loader
// discovers both. Caller memory, alias spelling, unsaved directories, and file
// order matter: an unsaved file sorts by name among listed ones.
@(test)
session_overlays_match_disk_compilation :: proc(t: ^testing.T) {
	root := session_fixture(t, "overlays")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "main.loke"}, context.temp_allocator)
	extra := join_path({root, "z_extra.loke"}, context.temp_allocator)
	dependency := join_path({root, "lib", "values", "values.loke"}, context.temp_allocator)
	disk := "package main; main :: proc() {}"
	text := `package main; import "library:values"; main :: proc() { assert(values.identity(answer) == 42); }`
	lib_text := "package values; @(public) identity :: proc(value: $T) -> T { return value; }"
	if !write_session_source(t, path, disk) || !write_session_source(t, join_path({root, "loke.project"}, context.temp_allocator), "require library ./lib\n") { return }
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	owned_path, owned_text := strings.clone(path), strings.clone(text)
	testing.expect(t, set_session_overlay(&s, owned_path, owned_text))
	delete(owned_path)
	delete(owned_text)
	// Another spelling of `path`: its case where the host ignores that, and a
	// `.` component where it does not.
	alias: string
	when PATHS_FOLD_CASE {
		alias = strings.to_upper(canonical_dir(path), context.temp_allocator)
	} else {
		alias = strings.concatenate({root, "/./main.loke"}, context.temp_allocator)
	}
	testing.expect(t, set_session_overlay(&s, alias, text))
	testing.expect_value(t, len(s.overlays), 1)
	testing.expect(t, set_session_overlay(&s, extra, "package main; answer :: 42;"))
	testing.expect(t, set_session_overlay(&s, dependency, lib_text))
	if !testing.expect(t, check_session(&s, root, documentation = true)) { report(&s.compiler); return }
	snapshot, captured := session_snapshot(&s)
	if !testing.expect(t, captured) { return }
	file, found := query_file(&s, snapshot, alias)
	if !testing.expect(t, found) { return }
	source: Query_Source
	source, found = query_source(&s, snapshot, file)
	testing.expect(t, found && source.text == text)
	bytes, read_error := os.read_entire_file(path, context.allocator)
	testing.expect(t, read_error == nil && string(bytes) == disk, "overlay changed the disk")
	delete(bytes)
	testing.expect(t, !os.exists(dependency), "checking created an unsaved directory")
	// Removing the only unsaved source removes that package from discovery.
	testing.expect(t, remove_session_overlay(&s, dependency) && !check_session(&s, root))
	_, found = query_source(&s, snapshot, file)
	testing.expect(t, !found)
	testing.expect(t, set_session_overlay(&s, dependency, lib_text) && check_session(&s, root))
	snapshot, captured = session_snapshot(&s)
	testing.expect(t, captured)
	file, found = query_file(&s, snapshot, path)
	testing.expect(t, found)
	source, found = query_source(&s, snapshot, file)
	testing.expect(t, found)
	ir, emitted := emit_session_ir(&s)
	if !testing.expect(t, emitted) { return }
	// Materialize exactly the same program to compare with a fresh batch check.
	if !testing.expect(t, os.make_directory_all(path_dir(dependency, context.temp_allocator)) == nil) ||
	   !write_session_source(t, path, text) || !write_session_source(t, extra, "package main; answer :: 42;") ||
	   !write_session_source(t, dependency, lib_text) { return }
	fresh: Compilation_Session
	defer destroy_session(&fresh)
	if !testing.expect(t, init_session(&fresh, session_test_config()) && check_session(&fresh, root)) { report(&fresh.compiler); return }
	expect_session_diagnostics(t, &s.compiler, &fresh.compiler)
	fresh_ir, fresh_emitted := emit_session_ir(&fresh)
	testing.expect(t, fresh_emitted && fresh_ir == ir, "overlay and disk produced different IR")
	// A no-op removal preserves handles; an edit invalidates emission and queries.
	testing.expect(t, !remove_session_overlay(&s, "absent.loke"))
	_, found = query_source(&s, snapshot, file)
	testing.expect(t, found)
	testing.expect(t, set_session_overlay(&s, path, source.text))
	_, found = query_source(&s, snapshot, file)
	testing.expect(t, !found)
	_, emitted = emit_session_ir(&s)
	testing.expect(t, !emitted)
	testing.expect(t, remove_session_overlay(&s, alias))
	testing.expect_value(t, len(s.overlays), 2)
	testing.expect(t, check_session(&s, root))
	again, again_emitted := emit_session_ir(&s)
	testing.expect(t, again_emitted && again == fresh_ir)
}

// A `\` separates directories on Windows alone. On Linux `a\b.loke` is a file
// beside the directory `a`, so its overlay is its own, and removing it leaves
// the one inside `a`.
@(test)
session_overlays_keep_a_backslash_name_apart :: proc(t: ^testing.T) {
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	nested, named := "tests/tmp/overlay-names/a/b.loke", `tests/tmp/overlay-names/a\b.loke`
	testing.expect(t, set_session_overlay(&s, nested, "package nested;") && set_session_overlay(&s, named, "package named;"))
	testing.expect_value(t, len(s.overlays), 1 when ODIN_OS == .Windows else 2)
	when ODIN_OS != .Windows {
		testing.expect_value(t, s.overlays[path_key(nested)].text, "package nested;")
		testing.expect_value(t, s.overlays[path_key(named)].text, "package named;")
		testing.expect(t, remove_session_overlay(&s, named))
		testing.expect_value(t, s.overlays[path_key(nested)].text, "package nested;")
	}
}

@(test)
session_snapshot_queries_follow_checked_bindings :: proc(t: ^testing.T) {
	root := session_fixture(t, "queries")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "unsaved", "main.loke"}, context.temp_allocator)
	dependency := join_path({root, "unsaved", "values", "values.loke"}, context.temp_allocator)
	text := `package main;
import "values";
/// A box of
/// one item.
Box :: struct { item: int }
Wrap :: struct($Element: type) { content: Element }
// Only a note for maintainers.
plain :: proc(value: int = 1) -> int { return value; }
floating :: proc(value: f64) -> f64 { return value; }
pick :: proc{plain, floating};
when (false) { inactive :: proc() { unknown(); } }
value :: 9;
other :: proc() -> int { value := 8; return value; }
main :: proc() {
    value := 7;
    box := Box{item = value};
    wrapped: Wrap(int) = {content = 1};
    assert(wrapped.content == 1);
    assert(box.item == plain());
    assert(values.identity(value) == value);
    assert(values.identity(f64(2)) == f64(2));
    assert(pick(1) == 1);
    foreach ($number in [2]int{1, 2}) { assert(number > 0); }
}`
	lib_text := "package values; @(public) identity :: proc(value: $T) -> T { return value; }"
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	testing.expect(t, set_session_overlay(&s, path, text) && set_session_overlay(&s, dependency, lib_text))
	if !testing.expect(t, check_session(&s, path_dir(path, context.temp_allocator))) { report(&s.compiler); return }
	semantic_used, extent := s.compiler.semantic_arena.total_used, semantic_extent(&s.compiler)
	snapshot, captured := session_snapshot(&s)
	if !testing.expect(t, captured) { return }
	testing.expect_value(t, s.compiler.semantic_arena.total_used, semantic_used)
	file, found := query_file(&s, snapshot, path)
	if !testing.expect(t, found) { return }
	lib_file: u32
	lib_file, found = query_file(&s, snapshot, dependency)
	if !testing.expect(t, found) { return }
	identity := snapshot_test_symbol(t, &s, snapshot, lib_file, "identity")
	position := snapshot_test_position(t, &s, snapshot, file, text, "identity(value)")
	definition: Query_Location
	definition, found = query_definition(&s, position.symbol)
	testing.expect(t, found && definition.span.file == lib_file && lib_text[definition.span.lo:definition.span.hi] == "identity")
	references: []Query_Location
	references, found = query_references(&s, identity, include_definition = true)
	testing.expect(t, found && len(references) == 3, "generic instances must share a written definition")
	delete(references)
	// Generic bodies share binding identity, but their differing types are unknown.
	lib_position := snapshot_test_position(t, &s, snapshot, lib_file, lib_text, "value; }")
	testing.expect(t, lib_position.symbol.id != INVALID_SYMBOL && lib_position.type.id == INVALID_TYPE)
	references, found = query_references(&s, lib_position.symbol)
	testing.expect(t, found && len(references) == 1, "generic cloned uses were duplicated")
	delete(references)
	outer := snapshot_test_position(t, &s, snapshot, file, text, "value := 7")
	inner := snapshot_test_position(t, &s, snapshot, file, text, "value := 8")
	testing.expect(t, outer.symbol.id != inner.symbol.id, "shadowed bindings were conflated")
	references, found = query_references(&s, outer.symbol)
	testing.expect(t, found && len(references) == 3)
	delete(references)
	references, found = query_references(&s, inner.symbol)
	testing.expect(t, found && len(references) == 1)
	delete(references)
	type: Query_Type
	type, found = query_type(&s, outer.type)
	testing.expect(t, found && type.kind == .Int && type.name == "int")
	position = snapshot_test_position(t, &s, snapshot, file, text, "int) = {content")
	argument_symbol, argument_ok := query_symbol(&s, position.symbol)
	testing.expect(t, argument_ok && argument_symbol.name == "int" && position.type.id == TYPE_INT, "an inferred generic binding must not masquerade as a written definition at its argument")
	box := snapshot_test_symbol(t, &s, snapshot, file, "Box")
	box_symbol: Query_Symbol
	box_symbol, found = query_symbol(&s, box)
	testing.expect(t, found)
	type, found = query_type(&s, box_symbol.type)
	testing.expect_value(t, text[box_symbol.extent.span.lo:box_symbol.extent.span.hi], "Box :: struct { item: int }")
	testing.expect(t, box_symbol.parent.id == INVALID_SYMBOL)
	documentation: string
	documentation, found = query_documentation(&s, box)
	testing.expect(t, found && documentation == "A box of\none item.")
	delete(documentation)
	if testing.expect(t, found && type.kind == .Struct && len(type.fields) == 1) {
		field, field_found := query_symbol(&s, type.fields[0])
		testing.expect(t, field_found && field.parent == box && text[field.extent.span.lo:field.extent.span.hi] == "item: int")
		references, found = query_references(&s, type.fields[0])
		testing.expect(t, found && len(references) == 2, "field selectors and composite keys must refer to the field")
		delete(references)
		position = snapshot_test_position(t, &s, snapshot, file, text, "item ==")
		testing.expect_value(t, position.symbol, type.fields[0])
		position = snapshot_test_position(t, &s, snapshot, file, text, "item = value")
		testing.expect_value(t, position.symbol, type.fields[0])
	}
	plain := snapshot_test_symbol(t, &s, snapshot, file, "plain")
	_, found = query_documentation(&s, plain)
	testing.expect(t, !found, "a declaration with no doc comment above it has no documentation")
	main_handle := snapshot_test_symbol(t, &s, snapshot, file, "main")
	local, local_found := query_symbol(&s, outer.symbol)
	testing.expect(t, local_found && local.parent == main_handle && strings.has_prefix(text[local.extent.span.lo:local.extent.span.hi], "value := 7"))
	loop_binding, loop_found := query_symbol(&s, snapshot_test_position(t, &s, snapshot, file, text, "number in").symbol)
	testing.expect(t, loop_found && loop_binding.parent == main_handle, "a loop binding belongs to its procedure")
	wrap := snapshot_test_symbol(t, &s, snapshot, file, "Wrap")
	content, content_found := query_symbol(&s, snapshot_test_position(t, &s, snapshot, file, text, "content: Element").symbol)
	testing.expect(t, content_found && content.parent == wrap, "an instantiated generic field belongs to its written record")
	parameter := snapshot_test_position(t, &s, snapshot, file, text, "value: int = 1")
	parameter_symbol, parameter_found := query_symbol(&s, parameter.symbol)
	testing.expect(t, parameter_found && parameter_symbol.parent == plain && text[parameter_symbol.extent.span.lo:parameter_symbol.extent.span.hi] == "value: int = 1")
	signatures: []Query_Signature
	signatures, found = query_signatures(&s, plain)
	if testing.expect(t, found && len(signatures) == 1 && len(signatures[0].parameters) == 1) {
		testing.expect_value(t, signatures[0].parameters[0], "value")
		testing.expect(t, strings.contains(signatures[0].text, "int = 1"))
	}
	pick := snapshot_test_symbol(t, &s, snapshot, file, "pick")
	signatures, found = query_signatures(&s, pick)
	testing.expect(t, found && len(signatures) == 2)
	references, found = query_references(&s, plain)
	testing.expect(t, found && len(references) == 3, "group membership and selected overload calls must retain their recorded bindings")
	delete(references)
	position = snapshot_test_position(t, &s, snapshot, file, text, "pick(1)")
	testing.expect_value(t, position.symbol, plain)
	position = snapshot_test_position(t, &s, snapshot, file, text, "number > 0")
	references, found = query_references(&s, position.symbol)
	testing.expect(t, found && len(references) == 1, "static loop cloned uses were duplicated")
	delete(references)
	signatures, found = query_signatures(&s, identity)
	testing.expect(t, found && len(signatures) == 1 && strings.contains(signatures[0].text, "$T"))
	testing.expect(t, found && slice.equal(signatures[0].parameters, []string{"value"}), "a template's parameters are the written ones")
	_, found = query_at(&s, snapshot, file, u32(strings.index(text, "unknown()")))
	testing.expect(t, !found, "inactive syntax must not invent checked bindings")
	query_used := s.query_arena.total_used
	for _ in 0 ..< 4 {
		again, _ := session_snapshot(&s)
		testing.expect_value(t, again, snapshot)
		_, _ = query_type(&s, outer.type)
		_, _ = query_signatures(&s, pick)
		_, _ = query_at(&s, snapshot, file, u32(strings.index(text, "identity(value)")))
	}
	testing.expect_value(t, s.query_arena.total_used, query_used)
	testing.expect_value(t, s.compiler.semantic_arena.total_used, semantic_used)
	testing.expect_value(t, semantic_extent(&s.compiler), extent)
	ir, emitted := emit_session_ir(&s)
	testing.expect(t, emitted && ir != "", "queries changed emission readiness")
	// Emission diagnostics after capture do not mutate a read-only snapshot.
	diagnostics, diagnostics_ok := query_diagnostics(&s, snapshot)
	testing.expect(t, diagnostics_ok && len(diagnostics) == 0)
	unwritable := join_path({root, "missing", "main.obj"}, context.temp_allocator)
	testing.expect_value(t, emit_session(&s, Emission_Options{output = unwritable}), 2)
	diagnostics, diagnostics_ok = query_diagnostics(&s, snapshot)
	testing.expect(t, diagnostics_ok && len(diagnostics) == 0 && len(s.compiler.diagnostics) == 1)
}

// design.md "Union argument expansion": an argument before the expansion is
// checked once per variant, and is one use of what it names. design.md
// "Parametric aliases": the subject of a block over an alias's applications
// names the alias, as one over a generic type's names the type.
@(test)
session_queries_reach_expansion_arguments_and_alias_subjects :: proc(t: ^testing.T) {
	root := session_fixture(t, "expansions")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "unsaved", "main.loke"}, context.temp_allocator)
	text := `package main;
Event :: union { key: rune, quit }
Model :: struct { keys: int }
on_key :: proc(model: inout Model, key: rune) { model.keys += 1; }
on_quit :: proc(model: inout Model, quit: Unit) {}
update :: proc{on_key, on_quit};
Failure :: enum { Closed }
Outcome :: Result($T, Failure);
impl Outcome($T) { closed :: proc(self) -> bool { return false; } }
Cell :: struct($T: type) { value: T }
impl Cell($T) { get :: proc(self) -> T { return self.value; } }
main :: proc() {
    state := Model{0};
    event: Event = .quit;
    update(inout state, ..event);
    outcome: Outcome(int) = .ok(1);
    assert(!outcome.closed());
}`
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	testing.expect(t, set_session_overlay(&s, path, text))
	if !testing.expect(t, check_session(&s, path_dir(path, context.temp_allocator))) { report(&s.compiler); return }
	snapshot, captured := session_snapshot(&s)
	if !testing.expect(t, captured) { return }
	file, found := query_file(&s, snapshot, path)
	if !testing.expect(t, found) { return }
	state := snapshot_test_position(t, &s, snapshot, file, text, "state := Model")
	argument := snapshot_test_position(t, &s, snapshot, file, text, "state, ..event")
	testing.expect_value(t, argument.symbol, state.symbol)
	references: []Query_Location
	references, found = query_references(&s, state.symbol)
	testing.expect(t, found && len(references) == 1, "an expansion's copies of an argument were counted apart")
	delete(references)
	subject := snapshot_test_position(t, &s, snapshot, file, text, "Outcome($T) {")
	testing.expect_value(t, subject.symbol, snapshot_test_symbol(t, &s, snapshot, file, "Outcome"))
	subject = snapshot_test_position(t, &s, snapshot, file, text, "Cell($T) {")
	testing.expect_value(t, subject.symbol, snapshot_test_symbol(t, &s, snapshot, file, "Cell"))
}

// What a generic signature, an interface, or an alias names is checked in a copy for
// each call or application, and is one use of the name however many there are
// (design.md "Generics", "Interface bodies", "Parametric aliases"). `Never` is applied
// nowhere, and `$P`'s type is its declaration's all the same.
@(test)
session_queries_reach_the_parts_of_signatures :: proc(t: ^testing.T) {
	root := session_fixture(t, "signatures")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "unsaved", "main.loke"}, context.temp_allocator)
	text := `package main;
Only :: struct { x: int }
LIMIT :: 2;
Window :: interface($Self: type, $NN: int, $P: Only, $A: [NN]int) {
    slot slide: proc(self: ^, by: Only, at: [LIMIT]int) -> [NN]Only;
}
Never :: interface($Self: type, $P: Only, $A: [LIMIT]int) { Self -> type; }
Taker :: interface($Self: type) where size_of(Only) > LIMIT { (a: Self, b: Only) a.take(b, LIMIT) -> Only; }
Cell :: struct($TT: type, $P: Only, $A: [LIMIT]TT) { value: TT }
Either :: union($TT: type, $P: Only) { one: TT, other: Only }
Fixed :: Cell($T, Only{LIMIT}, $A);
Row :: [$N]Only;
picked :: proc($P: Only, $A: [LIMIT]int) -> int { return P.x + A[0]; }
sized :: proc($UU: type, $N: int = size_of(UU) + LIMIT, $S: Only = Only{LIMIT}) -> int { return N + S.x; }
taken :: proc(x: $T) -> int where Taker(T) { return 1; }
Tape :: struct {}
impl Tape {
    slide :: proc(self: ^, by: Only, at: [LIMIT]int) -> [2]Only { return {}; }
    take :: proc(self: ^, o: Only, n: int) -> Only { return o; }
}
main :: proc() {
    tape := Tape{};
    two := (dyn Window(2, {1}, {1, 2}))(&tape);
    _ = two.slide({}, {});
    _ = size_of(dyn Window(3, {1}, {1, 2, 3}));
    cell: Cell(int, {1}, {1, 2}) = {};
    small: Cell(u8, {1}, {1, 2}) = {};
    either: Either(int, {1}) = .one(cell.value + int(small.value));
    _ = either;
    fixed: Fixed(int, {1, 2}) = {};
    row: Row(3) = {};
    _ = picked({1}, {1, 2}) + sized(int) + sized(u8) + taken(tape) + fixed.value + row[0].x;
}`
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	testing.expect(t, set_session_overlay(&s, path, text))
	if !testing.expect(t, check_session(&s, path_dir(path, context.temp_allocator))) { report(&s.compiler); return }
	snapshot, captured := session_snapshot(&s)
	if !testing.expect(t, captured) { return }
	file, found := query_file(&s, snapshot, path)
	if !testing.expect(t, found) { return }
	for name in ([]string{"Only", "LIMIT", "NN", "TT", "UU"}) {
		between := strings.split(text, name, context.temp_allocator)
		testing.expect(t, len(between) > 2)
		at := 0
		for before in between[:len(between) - 1] {
			at += len(before)
			defer at += len(name)
			// Two declarations bind `TT`, so each use is asked for its own binding, which
			// must then list it.
			position, bound := query_at(&s, snapshot, file, u32(at))
			testing.expectf(t, bound && position.symbol.id != INVALID_SYMBOL, "nothing is recorded for the `%s` at %d", name, at)
			references, _ := query_references(&s, position.symbol, include_definition = true)
			defer delete(references)
			times := 0
			for reference in references { times += int(reference.span.lo) == at ? 1 : 0 }
			testing.expectf(t, times == 1, "the `%s` at %d is listed %d times", name, at, times)
		}
	}
	// Applications that disagree on a constant have no one type to show.
	_, agreed := query_at(&s, snapshot, file, u32(strings.index(text, "[NN]Only")))
	testing.expect(t, !agreed)
}

// A path names one thing: what is on disk, then an unsaved file at it. Unsaved
// files under a file's path do not make it a directory, an unsaved file at a
// directory's path is no source of the package holding that directory, and a
// path with a NUL, which the host would read as its prefix, names nothing.
@(test)
session_overlay_paths_name_one_thing :: proc(t: ^testing.T) {
	root := session_fixture(t, "overlay-paths")
	if root == "" { return }
	defer remove_tree(root)
	disk := join_path({root, "disk.loke"}, context.temp_allocator)
	unsaved := join_path({root, "unsaved", "unsaved.loke"}, context.temp_allocator)
	folder := join_path({root, "assets.loke"}, context.temp_allocator)
	body := "package main; main :: proc() {}"
	if !write_session_source(t, disk, body) || !testing.expect(t, os.make_directory(folder) == nil) { return }
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }

	nul := strings.concatenate({disk, "\x00.loke"}, context.temp_allocator)
	testing.expect(t, !set_session_overlay(&s, nul, "package other;") && len(s.overlays) == 0)
	testing.expect(t, set_session_overlay(&s, disk, body) && !remove_session_overlay(&s, nul) && len(s.overlays) == 1)

	// Each would be a second `main` if it were loaded.
	disk_child := join_path({disk, "child.loke"}, context.temp_allocator)
	unsaved_child := join_path({unsaved, "child.loke"}, context.temp_allocator)
	for path in ([]string{disk_child, unsaved, unsaved_child, folder}) {
		testing.expect(t, set_session_overlay(&s, path, body))
	}
	for input in ([]string{disk, unsaved, root}) {
		if !testing.expect(t, check_session(&s, input), input) { report(&s.compiler); continue }
		snapshot, captured := session_snapshot(&s)
		if !testing.expect(t, captured) { continue }
		_, found := query_file(&s, snapshot, input == root ? disk : input)
		testing.expect(t, found, input)
		for absent in ([]string{disk_child, unsaved_child, folder}) {
			_, found = query_file(&s, snapshot, absent)
			testing.expect(t, !found, absent)
		}
	}
}

// A package no source names (`bind_implied_edge`) is found where an import
// would find it, in unsaved files too, and one that is not there is no error
// until a use needs it: a `sort` member may be the program's own.
@(test)
session_implied_packages_are_optional_and_may_be_unsaved :: proc(t: ^testing.T) {
	root := session_fixture(t, "implied-packages")
	if root == "" { return }
	defer remove_tree(root)
	cases := []struct { core, unsaved_slice, program: string } {
		{
			"unsaved-core", "package slice; @(public) sort :: proc(values: []mut $T) {}",
			"package main; main :: proc() { a: [2]int = {2, 1}; a[mut :].sort(); }",
		},
		// The directory is there, with no source in it.
		{"empty-core", "", "package main; R :: struct {} impl R { sort :: proc(self: ^) {} } main :: proc() { r := R{}; r.sort(); }"},
	}
	for c in cases {
		slice_dir := join_path({root, c.core, "slice"}, context.temp_allocator)
		if c.unsaved_slice == "" && !testing.expect(t, os.make_directory_all(slice_dir) == nil) { continue }
		config := session_test_config()
		config.collections[1] = fmt.tprintf("core=%s", canonical_dir(join_path({root, c.core}, context.temp_allocator)))
		s: Compilation_Session
		if !testing.expect(t, init_session(&s, config)) { continue }
		defer destroy_session(&s)
		if c.unsaved_slice != "" {
			testing.expect(t, set_session_overlay(&s, join_path({slice_dir, "slice.loke"}, context.temp_allocator), c.unsaved_slice))
		}
		path := join_path({root, c.core, "main.loke"}, context.temp_allocator)
		testing.expect(t, set_session_overlay(&s, path, c.program))
		if !testing.expectf(t, check_session(&s, path), "%s does not check", c.core) { report(&s.compiler) }
	}
}

// A formatted panic binds `core:strconv/decimal`, which spells a float it prints.
// Without the package, only a panic that prints one is an error.
@(test)
session_printed_float_needs_its_spelling :: proc(t: ^testing.T) {
	root := session_fixture(t, "implied-decimal")
	if root == "" { return }
	defer remove_tree(root)
	decimal := "package decimal; @(public) spell_f32 :: proc(value: f32, out: ^mut [32]u8) -> int { return 0; }"
	cases := []struct { core, unsaved_decimal, argument: string, ok: bool } {
		{"spelled", decimal, "f32(1.5)", true},
		{"no-float", "", "1", true},
		{"missing", "", "f32(1.5)", false},
		{"other-width", decimal, "1.5", false},
	}
	for c in cases {
		config := session_test_config()
		config.collections[1] = fmt.tprintf("core=%s", canonical_dir(join_path({root, c.core}, context.temp_allocator)))
		s: Compilation_Session
		if !testing.expect(t, init_session(&s, config)) { continue }
		defer destroy_session(&s)
		if c.unsaved_decimal != "" {
			testing.expect(t, set_session_overlay(&s, join_path({root, c.core, "strconv", "decimal", "decimal.loke"}, context.temp_allocator), c.unsaved_decimal))
		}
		path := join_path({root, c.core, "main.loke"}, context.temp_allocator)
		testing.expect(t, set_session_overlay(&s, path, fmt.tprintf("package main; main :: proc() {{ panic(\"bad\", %s); }}", c.argument)))
		ok := check_session(&s, path)
		if !testing.expectf(t, ok == c.ok, "%s: checked is %v", c.core, ok) { report(&s.compiler) }
		if !c.ok && testing.expect(t, len(s.compiler.diagnostics) == 1) {
			testing.expect_value(t, s.compiler.diagnostics[0].code, "L0329")
		}
	}
}

// An implied edge is bound from the syntax, so a `sort` member of a package's
// own closes a cycle where `core:slice` imports that package. The report is at
// the member that asked for the edge (comments.md "An implied package is bound
// from syntax").
@(test)
session_implied_cycle_names_the_use :: proc(t: ^testing.T) {
	root := session_fixture(t, "implied-cycle")
	if root == "" { return }
	defer remove_tree(root)
	config := session_test_config()
	config.collections[1] = fmt.tprintf("core=%s", canonical_dir(join_path({root, "core"}, context.temp_allocator)))
	s: Compilation_Session
	if !testing.expect(t, init_session(&s, config)) { return }
	defer destroy_session(&s)
	sources := [][2]string {
		{"core/slice/slice.loke", `package slice; import "core:helper"; @(public) sort :: proc(values: []mut $T) { helper.touch(); }`},
		{"core/helper/helper.loke", "package helper; R :: struct {} impl R { sort :: proc(self: ^) {} } @(public) touch :: proc() { r := R{}; r.sort(); }"},
		{"main.loke", "package main; main :: proc() { a: [2]int = {2, 1}; a[mut :].sort(); }"},
	}
	path: string
	for source in sources {
		path = join_path({root, source[0]}, context.temp_allocator)
		testing.expect(t, set_session_overlay(&s, path, source[1]))
	}
	testing.expect(t, !check_session(&s, path))
	c := &s.compiler
	for diagnostic in c.diagnostics {
		if diagnostic.code != "L0330" { continue }
		// The edge the walk closed the cycle on is either one; the implied one is
		// located whichever it was.
		spans := make([dynamic]Span, context.temp_allocator)
		append(&spans, diagnostic.span)
		for note in diagnostic.notes { append(&spans, note.span) }
		for span in spans {
			if !testing.expect(t, span != NO_SPAN, "every edge of the cycle is located") { return }
			source := c.sources[span.file]
			if filepath.base(source.path) == "helper.loke" {
				testing.expect_value(t, source.text[span.lo:span.hi], "sort")
				return
			}
		}
	}
	testing.expect(t, false, "the cycle through the implied edge was not reported")
}

@(test)
session_snapshot_errors_and_stale_handles :: proc(t: ^testing.T) {
	root := session_fixture(t, "snapshot-errors")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "new.loke"}, context.temp_allocator)
	s: Compilation_Session
	defer destroy_session(&s)
	_, found := session_snapshot(&s)
	testing.expect(t, !found && !set_session_overlay(&s, path, ""))
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	testing.expect(t, !set_session_overlay(&s, "loke.project", ""))
	text := "package main; good :: proc(value: int) -> int { return value; } main :: proc() { assert(good(1) == 1); missing(); }"
	testing.expect(t, set_session_overlay(&s, path, text) && !check_session(&s, path))
	snapshot, captured := session_snapshot(&s)
	if !testing.expect(t, captured) { return }
	file: u32
	file, found = query_file(&s, snapshot, path)
	if !testing.expect(t, found) { return }
	good := snapshot_test_symbol(t, &s, snapshot, file, "good")
	position := snapshot_test_position(t, &s, snapshot, file, text, "good(1)")
	testing.expect_value(t, position.symbol, good)
	_, found = query_at(&s, snapshot, file, u32(strings.index(text, "missing()")))
	testing.expect(t, !found, "an unresolved name must not inherit its parent's type")
	diagnostics: []Query_Diagnostic
	diagnostics, found = query_diagnostics(&s, snapshot)
	testing.expect(t, found && len(diagnostics) > 0 && diagnostics[0].severity == .Error && diagnostics[0].code != "")
	_, found = query_signatures(&s, good)
	testing.expect(t, found, "a body error must not hide a valid signature")
	_, found = query_source(&s, snapshot, NO_FILE)
	testing.expect(t, !found)
	_, found = query_symbol(&s, Symbol_Handle{snapshot.id, Symbol_Id(max(u32))})
	testing.expect(t, !found)
	_, found = query_type(&s, Type_Handle{snapshot.id, Type_Id(max(u32))})
	testing.expect(t, !found)
	_, found = query_at(&s, snapshot, file, u32(len(text)))
	testing.expect(t, !found)
	// A member lookup takes a symbol, a type, or both, each of this snapshot.
	typed := snapshot_test_position(t, &s, snapshot, file, text, "value; }")
	_, found = query_members(&s, Query_Position{location = typed.location, type = typed.type}, file, context.temp_allocator)
	testing.expect(t, found, "a position may name a type alone")
	_, found = query_members(&s, Query_Position{location = typed.location, type = Type_Handle{snapshot.id, Type_Id(max(u32))}}, file, context.temp_allocator)
	testing.expect(t, !found, "a type past the table is no type")
	other: Compilation_Session
	testing.expect(t, init_session(&other, session_test_config()))
	_, _ = session_snapshot(&other)
	_, found = query_symbol(&other, good)
	testing.expect(t, !found)
	destroy_session(&other)
	// Rechecking the same bytes also replaces the snapshot.
	borrowed, borrowed_ok := query_source(&s, snapshot, file)
	testing.expect(t, borrowed_ok && !check_session(&s, borrowed.path))
	_, found = query_symbol(&s, good)
	testing.expect(t, !found)
	if fresh, recaptured := session_snapshot(&s); testing.expect(t, recaptured) {
		current := snapshot_test_position(t, &s, fresh, file, text, "value; }")
		_, found = query_members(&s, Query_Position{location = current.location, type = typed.type}, file, context.temp_allocator)
		testing.expect(t, !found, "a stale type in a current position")
		_, found = query_members(&s, Query_Position{location = current.location, symbol = typed.symbol, type = current.type}, file, context.temp_allocator)
		testing.expect(t, !found, "a stale symbol in a current position")
		_, found = query_members(&s, current, file, context.temp_allocator)
		testing.expect(t, found)
	}
	for invalid, index in ([]string{"", "\xef\xbb\xbfpackage main;", "package main;\xff", "package main; main :: proc() {", "package main; bad :: proc(x: Missing) {} main :: proc() {}"}) {
		testing.expect(t, set_session_overlay(&s, path, invalid))
		_, found = session_snapshot(&s)
		testing.expect(t, !found, "overlay edits require a check before querying")
		testing.expect(t, !check_session(&s, path))
		broken, ok := session_snapshot(&s)
		if !testing.expect(t, ok) { continue }
		diagnostics, found = query_diagnostics(&s, broken)
		testing.expect(t, found && len(diagnostics) > 0)
		if index == 1 { testing.expect_value(t, diagnostics[0].code, "L0002") }
		if index == 2 { testing.expect_value(t, diagnostics[0].code, "L0003") }
		if index == 4 {
			file, found = query_file(&s, broken, path)
			if testing.expect(t, found) {
				bad := snapshot_test_symbol(t, &s, broken, file, "bad")
				_, found = query_signatures(&s, bad)
				testing.expect(t, !found, "an erroneous signature must not appear complete")
			}
		}
	}
	testing.expect(t, set_session_overlay(&s, path, "package main; main :: proc() {}") && check_session(&s, path))
	latest, _ := session_snapshot(&s)
	destroy_session(&s)
	testing.expect(t, s.query_arena.curr_block == nil && len(s.overlays) == 0)
	_, found = query_diagnostics(&s, latest)
	testing.expect(t, !found)
	testing.expect(t, init_session(&s, session_test_config()))
	_, _ = session_snapshot(&s)
	_, found = query_diagnostics(&s, latest)
	testing.expect(t, !found, "recreating a session must not resurrect handles")
	destroy_session(&s)
	config := session_test_config()
	config.defines = []string{"INVALID-NAME=1"}
	testing.expect(t, !init_session(&s, config))
	failed, ok := session_snapshot(&s)
	diagnostics, found = query_diagnostics(&s, failed)
	testing.expect(t, ok && found && len(diagnostics) == 1 && diagnostics[0].code == "L0388")
	// compiler-architecture.md "Invalidation rules": an unconfigured session starts
	// no check, so neither entry point replaces the configuration's diagnostics;
	// an overlay edit expires them as it does any view, and no check recreates one.
	testing.expect(t, !check_session(&s, path) && !check_session_incremental(&s, path))
	diagnostics, found = query_diagnostics(&s, failed)
	testing.expect(t, found && len(diagnostics) == 1, "a refused check replaced the configuration diagnostics")
	testing.expect(t, set_session_overlay(&s, path, "package main; main :: proc() {}"))
	_, found = query_diagnostics(&s, failed)
	testing.expect(t, !found, "an overlay edit left the failed configuration's snapshot valid")
	testing.expect(t, !check_session(&s, path))
	_, ok = session_snapshot(&s)
	testing.expect(t, !ok, "a refused check made a snapshot")
}

@(private)
expect_session_matches_fresh :: proc(t: ^testing.T, s: ^Compilation_Session, input: string, config: Compilation_Config, expected: bool, documentation := false) -> Compilation_Snapshot {
	checked := check_session_incremental(s, input, documentation)
	if checked != expected { report(&s.compiler) }
	testing.expect_value(t, checked, expected)
	fresh: Compilation_Session
	defer destroy_session(&fresh)
	if !testing.expect(t, init_session(&fresh, config)) { return {} }
	testing.expect_value(t, check_session(&fresh, input, documentation), checked)
	expect_session_diagnostics(t, &s.compiler, &fresh.compiler)
	testing.expect_value(t, semantic_extent(&s.compiler), semantic_extent(&fresh.compiler))
	ir, emitted := emit_session_ir(s)
	fresh_ir, fresh_emitted := emit_session_ir(&fresh)
	testing.expect(t, emitted == (checked && !documentation) && fresh_emitted == emitted && ir == fresh_ir, "recheck differs from a fresh batch's IR")
	snapshot, captured := session_snapshot(s)
	testing.expect(t, captured)
	return snapshot
}

@(test)
session_explicit_invalidation_rejects_all_cached_views :: proc(t: ^testing.T) {
	root := session_fixture(t, "invalidate")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "main.loke"}, context.temp_allocator)
	text := "package main; main :: proc() {}"
	if !write_session_source(t, path, text) { return }
	s: Compilation_Session
	defer destroy_session(&s)
	testing.expect(t, !invalidate_session(&s))
	config := session_test_config()
	config.defines = []string{"FEATURE=true"}
	if !testing.expect(t, init_session(&s, config)) { return }
	testing.expect(t, invalidate_session(&s))
	testing.expect(t, set_session_overlay(&s, path, text))
	snapshot := expect_session_matches_fresh(t, &s, path, config, true)
	file, found := query_file(&s, snapshot, path)
	if !testing.expect(t, found) { return }
	handle := snapshot_test_symbol(t, &s, snapshot, file, "main")
	symbol, symbol_ok := query_symbol(&s, handle)
	if !testing.expect(t, symbol_ok) { return }
	testing.expect(t, s.query_arena.curr_block != nil)
	testing.expect(t, invalidate_session(&s) && invalidate_session(&s))
	testing.expect(t, s.query_arena.curr_block == nil && !s.ready && len(s.overlays) == 1 && s.config.defines[0] == "FEATURE=true")
	_, found = session_snapshot(&s)
	testing.expect(t, !found)
	_, found = query_file(&s, snapshot, path)
	testing.expect(t, !found)
	_, found = query_source(&s, snapshot, file)
	testing.expect(t, !found)
	_, found = query_symbols(&s, snapshot, file)
	testing.expect(t, !found)
	_, found = query_symbol(&s, handle)
	testing.expect(t, !found)
	_, found = query_type(&s, symbol.type)
	testing.expect(t, !found)
	_, found = query_definition(&s, handle)
	testing.expect(t, !found)
	_, found = query_references(&s, handle)
	testing.expect(t, !found)
	_, found = query_signatures(&s, handle)
	testing.expect(t, !found)
	_, found = query_diagnostics(&s, snapshot)
	testing.expect(t, !found)
	_, found = query_at(&s, snapshot, file, 14)
	testing.expect(t, !found)
	_, found = emit_session_ir(&s)
	testing.expect(t, !found)
	testing.expect_value(t, emit_session(&s, Emission_Options{output = "unused.exe"}), 2)
	new_snapshot := expect_session_matches_fresh(t, &s, path, config, true)
	testing.expect(t, new_snapshot.id != snapshot.id)
	destroy_session(&s)
	testing.expect(t, !invalidate_session(&s))
}

// Body-only CTFE edits change the selected import graph. Directory membership,
// nearest-manifest existence, effective collections, and rejected generic
// instances must also be re-read, even when exported signatures stay the same.
@(test)
session_discovery_and_ctfe_changes_match_fresh_checks :: proc(t: ^testing.T) {
	root := session_fixture(t, "invalidation-discovery")
	if root == "" { return }
	defer remove_tree(root)
	for dir in ([]string{"first/feature", "second/feature", "fast", "slow"}) {
		if !testing.expect(t, os.make_directory_all(join_path({root, dir}, context.temp_allocator)) == nil) { return }
	}
	path := join_path({root, "main.loke"}, context.temp_allocator)
	manifest := join_path({root, "loke.project"}, context.temp_allocator)
	first := join_path({root, "first", "feature", "feature.loke"}, context.temp_allocator)
	second := join_path({root, "second", "feature", "feature.loke"}, context.temp_allocator)
	fast := join_path({root, "fast", "answer.loke"}, context.temp_allocator)
	slow := join_path({root, "slow", "answer.loke"}, context.temp_allocator)
	extra := join_path({root, "extra.loke"}, context.temp_allocator)
	feature_false := "package feature; @(public) enabled :: proc() -> bool { return false; } @(public) identity :: proc(value: $T) -> T { return value; }"
	feature_true, _ := strings.replace_all(feature_false, "return false;", "return true;", context.temp_allocator)
	text := `package main;
import "settings:feature";
when (feature.enabled()) {
    import "fast";
    chosen :: proc() -> int { return fast.answer(); }
} else {
    import "slow";
    chosen :: proc() -> int { return slow.answer(); }
}
main :: proc() { assert(chosen() > 0); static_assert(feature.identity(7) == 7); }`
	if !write_session_source(t, path, text) || !write_session_source(t, manifest, "require settings ./first\n") ||
	   !write_session_source(t, first, feature_false) || !write_session_source(t, second, feature_false) ||
	   !write_session_source(t, fast, "package fast; @(public) answer :: proc() -> int { return 1; }") ||
	   !write_session_source(t, slow, "package slow; @(public) answer :: proc() -> int { return 2; }") { return }
	s: Compilation_Session
	defer destroy_session(&s)
	config := session_test_config()
	if !testing.expect(t, init_session(&s, config)) { return }
	previous: Compilation_Snapshot
	for edit in 0 ..< 11 {
		switch edit {
		case 1: if !write_session_source(t, first, feature_true) { return }
		case 2: if !write_session_source(t, extra, "package main; extra :: 3;") { return }
		case 3: if !testing.expect(t, os.remove(extra) == nil) { return }
		case 4: if !write_session_source(t, fast, "package fast; @(public) answer :: proc() -> int { return missing; }") { return }
		case 5: if !write_session_source(t, fast, "package fast; @(public) answer :: proc() -> int { return 4; }") { return }
		case 6: if !write_session_source(t, manifest, "require settings ./second\n") { return }
		case 7: if !testing.expect(t, os.remove(manifest) == nil) { return }
		case 8: if !write_session_source(t, manifest, "require settings ./first\n") { return }
		case 9:
			bad, _ := strings.replace_all(feature_true, "-> T {", "-> T where false {", context.temp_allocator)
			if !write_session_source(t, first, bad) { return }
		case 10: if !write_session_source(t, first, feature_true) { return }
		}
		testing.expect(t, invalidate_session(&s))
		_, old_valid := query_diagnostics(&s, previous)
		testing.expect(t, !old_valid)
		expected := edit != 4 && edit != 7 && edit != 9
		snapshot := expect_session_matches_fresh(t, &s, path, config, expected)
		if expected {
			_, fast_loaded := query_file(&s, snapshot, fast)
			_, slow_loaded := query_file(&s, snapshot, slow)
			fast_selected := edit != 0 && edit != 6
			testing.expect(t, fast_loaded == fast_selected && slow_loaded != fast_selected, "obsolete conditional import survived rechecking")
			// A file root remains standalone; a directory root discovers additions.
			if edit == 2 || edit == 3 {
				snapshot = expect_session_matches_fresh(t, &s, root, config, true)
				_, extra_loaded := query_file(&s, snapshot, extra)
				testing.expect_value(t, extra_loaded, edit == 2)
			}
		}
		previous = snapshot
	}
}

// A dependency's signature alone does not describe its effects or its result's
// provenance. Change only bodies, make a previously safe caller fail, then fix
// the body and check that held diagnostics and inferred summaries are rebuilt.
@(test)
session_body_effect_changes_match_fresh_checks :: proc(t: ^testing.T) {
	root := session_fixture(t, "invalidation-effects")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "main.loke"}, context.temp_allocator)
	s: Compilation_Session
	defer destroy_session(&s)
	config := session_test_config()
	if !testing.expect(t, init_session(&s, config)) { return }
	Scenario :: enum { Global_Write, Returned_View, Global_Read, Stored_Carrier }
	for scenario in Scenario {
		for edit in 0 ..< 3 {
			text := ""
			switch scenario {
			case .Global_Read:
				// design.md "Global write effects": a body that starts reading the
				// global a mutable borrow of it is live across.
				result := edit == 1 ? "value" : "1"
				template := `package main;
value: int;
peek :: proc() -> int { return RESULT; }
bump :: proc(p: ^mut int) { p^ = peek(); }
main :: proc() { bump(&mut value); assert(value == 1); }`
				text, _ = strings.replace_all(template, "RESULT", result, context.temp_allocator)
			case .Global_Write:
				body := edit == 1 ? "values.clear();" : ""
				template := `package main;
values: [dynamic]int;
reset :: proc() { BODY }
first :: proc(input: []int) -> int { reset(); return input[0]; }
main :: proc() { values.append(1); assert(first(values) == 1); }`
				text, _ = strings.replace_all(template, "BODY", body, context.temp_allocator)
			case .Stored_Carrier:
				body := edit == 1 ? "pair^.a = pair^.b;" : ""
				template := `package main;
Pair :: struct { a: ^mut int, b: ^mut int }
share :: proc(pair: ^mut Pair) { BODY }
main :: proc() {
    x := 1; y := 2;
    pair := Pair{&mut x, &mut y};
    share(&mut pair);
    held := pair.a;
    y = 5;
    held^ = 4;
}`
				text, _ = strings.replace_all(template, "BODY", body, context.temp_allocator)
			case .Returned_View:
				result := edit == 1 ? "b" : "a"
				template := `package main;
choose :: proc(a, b: []int) -> []int { return RESULT; }
main :: proc() {
    left := [dynamic]int{1}; right := [dynamic]int{2};
    view := choose(left, right); right.clear(); assert(view.len() == 1);
}`
				text, _ = strings.replace_all(template, "RESULT", result, context.temp_allocator)
			}
			if !write_session_source(t, path, text) { return }
			snapshot := expect_session_matches_fresh(t, &s, path, config, edit != 1)
			if edit > 0 { testing.expect(t, len(session_check_stats(&s).reused_packages) > 0) }
			if edit == 1 {
				diagnostics, captured := query_diagnostics(&s, snapshot)
				found_borrow_error := false
				for diagnostic in diagnostics { found_borrow_error ||= diagnostic.code == (scenario == .Global_Read ? "L0511" : "L0512") }
				testing.expect(t, captured && found_borrow_error)
			}
		}
	}
}

// Providers are dependencies without source imports. A formatter/drop hook
// edit keeps the nominal type's declaration intact but changes final registries.
@(test)
session_provider_and_registry_changes_match_fresh_checks :: proc(t: ^testing.T) {
	root := session_fixture(t, "invalidation-registries")
	if root == "" { return }
	defer remove_tree(root)
	for dir in ([]string{"provider", "data"}) {
		if !testing.expect(t, os.make_directory_all(join_path({root, dir}, context.temp_allocator)) == nil) { return }
	}
	path := join_path({root, "main.loke"}, context.temp_allocator)
	provider := join_path({root, "provider", "provider.loke"}, context.temp_allocator)
	data := join_path({root, "data", "data.loke"}, context.temp_allocator)
	text := `@(default_allocator = "./provider:factory") package main;
import "core:fmt"; import "data";
main :: proc() { value := data.Value{item = 1}; fmt.println(value, typeid_of(data.Value)); assert(type_info_of(typeid_of(data.Value)).id == typeid_of(data.Value)); }`
	selected_missing, _ := strings.replace_all(text, "provider:factory", "provider:other", context.temp_allocator)
	provider_text := "package provider; @(public) factory :: proc() -> Allocator { return {}; }"
	if !write_session_source(t, path, text) || !write_session_source(t, provider, provider_text) ||
	   !write_session_source(t, data, "@(public) package data; @(move_only) Value :: struct { item: int }") { return }
	s: Compilation_Session
	defer destroy_session(&s)
	config := session_test_config()
	if !testing.expect(t, init_session(&s, config)) { return }
	for edit in 0 ..< 8 {
		switch edit {
		case 1:
			changed := `@(public) package data; import "core:fmt";
@(move_only) Value :: struct { item: int }
impl Value {
    format :: proc(self: ^, writer: fmt.Writer, options: fmt.Options) { fmt.concat_to(writer, "changed"); }
    done :: hook(drop) proc(self: inout) {}
}`
			if !write_session_source(t, data, changed) { return }
		case 2: if !write_session_source(t, path, selected_missing) { return }
		case 3, 5:
			if !write_session_source(t, provider, strings.concatenate({provider_text, " @(public) other :: proc() -> Allocator { return {}; }"}, context.temp_allocator)) { return }
		case 4:
			if !write_session_source(t, provider, strings.concatenate({provider_text, " @(public) other :: proc() -> int { return 0; }"}, context.temp_allocator)) { return }
		case 6: if !write_session_source(t, path, "package main; main :: proc() {}") { return }
		case 7: if !write_session_source(t, path, text) { return }
		}
		snapshot := expect_session_matches_fresh(t, &s, path, config, edit != 2 && edit != 4)
		testing.expect_value(t, len(session_check_stats(&s).reused_packages), 0)
		c := &s.compiler
		testing.expect_value(t, c.providers[.Allocator].selected, edit != 6)
		if edit != 2 && edit != 4 {
			testing.expect(t, c.program_analyzed && c.typeid_frozen && c.formatters_ready && c.lifecycle_operations_ready)
			_, loaded := query_file(&s, snapshot, provider)
			testing.expect_value(t, loaded, edit != 6)
			if edit == 6 {
				testing.expect(t, !c.format_requested && !c.type_info_requested && len(c.formatters) == 0 && len(c.typeid_order) == 0)
			} else {
				factory := symbol_of(c, c.providers[.Allocator].factory)
				if testing.expect(t, factory != nil) {
					testing.expect_value(t, identifier_text(c, factory.name), edit >= 3 && edit <= 5 ? "other" : "factory")
				}
				testing.expect(t, c.format_requested && c.type_info_requested && len(c.formatters) > 0 && len(c.typeid_order) > 0)
			}
		}
	}
}

@(private = "file")
visible_test_names :: proc(s: ^Compilation_Session, snapshot: Compilation_Snapshot, file: u32, text, needle: string) -> []string {
	handles, found := query_visible(s, snapshot, file, u32(strings.index(text, needle)), allocator = context.temp_allocator)
	if !found { return nil }
	names := make([]string, len(handles), context.temp_allocator)
	for handle, index in handles {
		symbol, _ := query_symbol(s, handle)
		names[index] = symbol.name
	}
	return names
}

@(private = "file")
member_test_names :: proc(t: ^testing.T, s: ^Compilation_Session, snapshot: Compilation_Snapshot, file: u32, text, needle: string) -> string {
	members, found := query_members(s, snapshot_test_position(t, s, snapshot, file, text, needle), file, context.temp_allocator)
	if !found { return "<none>" }
	b := strings.builder_make(context.temp_allocator)
	for member, index in members {
		if index > 0 { strings.write_byte(&b, ' ') }
		strings.write_string(&b, member.name)
		if member.variant { strings.write_byte(&b, '!') }
	}
	return strings.to_string(b)
}

// Completion reads scopes and members from the snapshot, and an unfinished
// statement still records what its operand is.
@(test)
session_queries_list_visible_names_and_members :: proc(t: ^testing.T) {
	root := session_fixture(t, "visible")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "unsaved", "main.loke"}, context.temp_allocator)
	dependency := join_path({root, "unsaved", "values", "values.loke"}, context.temp_allocator)
	text := `package main;
import "values";
Color :: enum { Red, Green }
Shape :: union { circle: f64, empty:, }
Tint_Alias :: values.Tint;
Point :: struct { x, y: int }
impl Point {
	length :: proc(self) -> int { return self.x + self.y; }
	origin :: proc() -> Point { return {}; }
}
total := 0;
walk :: proc(limit: int) -> int {
	before := limit;
	if (before > 0) {
		inner := before;
		before = inner;
	}
	{
		sibling := 1;
		before = sibling;
	}
	after := before;
	return after;
}
main :: proc() {
	p := Point{1, 2};
	pp := &p;
	c := Color.Red;
	shape := Shape.empty;
	_ = pp.x;
	_ = c == .Red;
	_ = shape;
	_ = values.shared;
	_ = values.Tint.red;
	_ = values.Form.solid;
	_ = Tint_Alias.blue;
	q := p.;
	pp.
}
`
	lib_text := `package values;
@(public) shared :: 1;
hidden :: 2;
@(public) Tint :: enum { red, blue }
@(public) Form :: union { solid: int, hollow, }
`
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	testing.expect(t, set_session_overlay(&s, path, text) && set_session_overlay(&s, dependency, lib_text))
	testing.expect(t, !check_session(&s, path_dir(path, context.temp_allocator)), "the unfinished selectors are syntax errors")
	snapshot, captured := session_snapshot(&s)
	if !testing.expect(t, captured) { return }
	file, found := query_file(&s, snapshot, path)
	if !testing.expect(t, found) { return }
	// The parser reports each missing name once; checking adds nothing.
	diagnostics, _ := query_diagnostics(&s, snapshot)
	if testing.expect_value(t, len(diagnostics), 2) {
		testing.expect(t, diagnostics[0].code == "L0225" && diagnostics[1].code == "L0225")
	}

	names := visible_test_names(&s, snapshot, file, text, "before = inner")
	testing.expect(t, len(names) > 4 && names[0] == "inner" && names[1] == "before" && names[2] == "limit", "locals come innermost first")
	testing.expect(t, slice.contains(names, "walk") && slice.contains(names, "total") && slice.contains(names, "values") && slice.contains(names, "int"))
	testing.expect(t, !slice.contains(names, "sibling") && !slice.contains(names, "after") && !slice.contains(names, "x") && !slice.contains(names, "Red"), "a later, sibling, field, or member binding is not reachable")
	names = visible_test_names(&s, snapshot, file, text, "after := before")
	testing.expect(t, !slice.contains(names, "inner") && !slice.contains(names, "sibling") && names[0] == "before")
	source, _ := query_source(&s, snapshot, file)
	testing.expect(t, !source.bundled, "the program is not the bundled library")

	testing.expect_value(t, member_test_names(t, &s, snapshot, file, text, "p.;"), "length x y")
	// A statement the parser could not finish is still checked.
	testing.expect_value(t, member_test_names(t, &s, snapshot, file, text, "pp.\n"), "length x y")
	testing.expect_value(t, member_test_names(t, &s, snapshot, file, text, "pp.x"), "length x y")
	testing.expect_value(t, member_test_names(t, &s, snapshot, file, text, "Color.Red"), "Green Red from_int values")
	testing.expect_value(t, member_test_names(t, &s, snapshot, file, text, "Shape.empty"), "circle! empty!")
	testing.expect_value(t, member_test_names(t, &s, snapshot, file, text, "values.shared"), "Form Tint shared")
	// A type named through its package is a type, and an enum's members have no
	// visibility of their own (design.md "Compile-time reflection").
	testing.expect_value(t, member_test_names(t, &s, snapshot, file, text, "Tint.red"), "blue from_int red values")
	testing.expect_value(t, member_test_names(t, &s, snapshot, file, text, "Tint_Alias.blue"), "blue from_int red values")
	testing.expect_value(t, member_test_names(t, &s, snapshot, file, text, "Form.solid"), "hollow! solid!")
	testing.expect_value(t, member_test_names(t, &s, snapshot, file, text, "Point{1"), "length origin")
}

// design.md "foreach statement": the iterable is checked before the loop binds
// its names, so a binding is in scope in the body alone.
@(test)
session_queries_bind_a_loop_name_in_its_body :: proc(t: ^testing.T) {
	root := session_fixture(t, "loop_scope")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "main.loke"}, context.temp_allocator)
	text := "package main;\nnumbers :: [2]int{1, 2};\nmain :: proc() {\n\tforeach (numbers in numbers) { _ = numbers; }\n}\n"
	if !write_session_source(t, path, text) { return }
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	if !testing.expect(t, check_session(&s, path)) { report(&s.compiler); return }
	snapshot, captured := session_snapshot(&s)
	file, found := query_file(&s, snapshot, path)
	if !testing.expect(t, captured && found) { return }
	constant := snapshot_test_position(t, &s, snapshot, file, text, "numbers ::").symbol
	binding := snapshot_test_position(t, &s, snapshot, file, text, "numbers in").symbol
	testing.expect(t, constant.id != binding.id)
	// What each position resolves to is what completion and rename are offered there.
	for use in ([]struct { needle: string, expected: Symbol_Handle }{{"numbers) {", constant}, {"numbers; }", binding}}) {
		testing.expect_value(t, snapshot_test_position(t, &s, snapshot, file, text, use.needle).symbol, use.expected)
		visible, listed := query_visible(&s, snapshot, file, u32(strings.index(text, use.needle)), allocator = context.temp_allocator)
		testing.expect(t, listed)
		for handle in visible {
			if symbol, _ := query_symbol(&s, handle); symbol.name == "numbers" {
				testing.expectf(t, handle == use.expected, "at `%s`, `numbers` is visible as the wrong binding", use.needle)
				break
			}
		}
	}
	symbol, _ := query_symbol(&s, binding)
	testing.expect_value(t, text[symbol.scope.span.lo:symbol.scope.span.hi], "{ _ = numbers; }")
}

// known-gaps.md findings: a selected `when` branch opens no scope, and names the
// compiler looks up itself are listed. A nested struct's fields are not members
// of the struct that holds it.
@(test)
session_queries_follow_when_and_protocols :: proc(t: ^testing.T) {
	root := session_fixture(t, "when_protocols")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "unsaved", "main.loke"}, context.temp_allocator)
	text := `package main;
Inner :: struct { deep: int, next: int }
Outer :: struct { inner: Inner, next: int }
Shape :: interface($T: type) { slot area: proc(self) -> f64; }
Square :: struct { side: f64 }
impl Square { area :: proc(self) -> f64 { return self.side * self.side; } }
measure :: proc(shape: dyn Shape) -> f64 { return shape.area(); }
main :: proc() {
	outer := Outer{Inner{1, 2}, 3};
	when (true) { kept := outer.inner.deep; _ = kept; }
	square := Square{2};
	_ = measure((dyn Shape)(&square));
	_ = kept;
}
`
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	testing.expect(t, set_session_overlay(&s, path, text))
	if !testing.expect(t, check_session(&s, path_dir(path, context.temp_allocator))) { report(&s.compiler); return }
	snapshot, captured := session_snapshot(&s)
	if !testing.expect(t, captured) { return }
	file, _ := query_file(&s, snapshot, path)
	testing.expect_value(t, member_test_names(t, &s, snapshot, file, text, "outer.inner"), "inner next")
	names := visible_test_names(&s, snapshot, file, text, "kept;\n}")
	testing.expect(t, len(names) > 0 && names[0] == "square" && slice.contains(names, "kept"), "a `when` branch's local is in the enclosing scope")
	implicit, found := query_implicit_names(&s, snapshot, context.temp_allocator)
	testing.expect(t, found && slice.contains(implicit, "call") && slice.contains(implicit, "area"), "protocol and interface slot names")
	testing.expect(t, slice.contains(implicit, "Element") && slice.contains(implicit, "Item"), "associated types the compiler looks up by name")
}

// A member an interface reaches counts wherever its requirement spells it: in a
// result, a binding's type, or a slot's type, and under any expression form.
@(test)
session_implicit_names_read_whole_requirements :: proc(t: ^testing.T) {
	root := session_fixture(t, "implicit")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "unsaved", "main.loke"}, context.temp_allocator)
	text := `package main;
Reached :: interface($T: type) {
	(x: T) x.through_postfix()^ -> int;
	(x: T) -x.through_unary -> int;
	(x: T, y: T.Through_Binding) x.plain -> T.Through_Result;
	slot read: proc(self) -> T.Through_Slot;
}
main :: proc() {}
`
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	testing.expect(t, set_session_overlay(&s, path, text))
	check_session(&s, path_dir(path, context.temp_allocator))
	snapshot, captured := session_snapshot(&s)
	if !testing.expect(t, captured) { return }
	implicit, found := query_implicit_names(&s, snapshot, context.temp_allocator)
	testing.expect(t, found)
	for name in ([]string{"through_postfix", "through_unary", "Through_Binding", "plain", "Through_Result", "read", "Through_Slot"}) {
		testing.expectf(t, slice.contains(implicit, name), "%s is reached by name", name)
	}
}

// A selector in a generic records its operand in the unchecked template and in
// each checked instance; only instances that disagree hide its type. Through an
// implicit dereference, the operand is the written pointer.
@(test)
session_selector_operands_merge_instances :: proc(t: ^testing.T) {
	root := session_fixture(t, "operands")
	if root == "" { return }
	defer remove_tree(root)
	Case :: struct { name, text, needle, type: string }
	cases := []Case {
		{"one", "package main;\nInner :: struct { old: int }\nread :: proc(value: $T) -> int { return value.old; }\nmain :: proc() { _ = read(Inner{1}); }\n", "old; }", "Inner"},
		{"agree", "package main;\nInner :: struct { old: int }\nread :: proc(value: $T, extra: $U) -> int { return value.old; }\nmain :: proc() { _ = read(Inner{1}, 1); _ = read(Inner{2}, true); }\n", "old; }", "Inner"},
		{"differ", "package main;\nInner :: struct { old: int }\nOther :: struct { old: int }\nread :: proc(value: $T) -> int { return value.old; }\nmain :: proc() { _ = read(Inner{1}); _ = read(Other{2}); }\n", "old; }", ""},
		{"pointer", "package main;\nItem :: struct { n: int }\nimpl Item { old :: proc(self) -> int { return self.n; } }\nmain :: proc() { item := Item{1}; p := &item; _ = p.old(); }\n", "old()", "^Item"},
	}
	for c in cases {
		path := join_path({root, fmt.tprintf("%s.loke", c.name)}, context.temp_allocator)
		if !write_session_source(t, path, c.text) { continue }
		s: Compilation_Session
		if !testing.expect(t, init_session(&s, session_test_config())) { continue }
		defer destroy_session(&s)
		testing.expectf(t, check_session(&s, path), "%s does not check", c.name)
		snapshot, captured := session_snapshot(&s)
		file, found := query_file(&s, snapshot, path)
		if !testing.expect(t, captured && found) { continue }
		operand, typed := query_selector_operand(&s, snapshot, file, u32(strings.index(c.text, c.needle)))
		type, known := query_type(&s, operand.type)
		got := known ? type.name : ""
		if type.kind == .Pointer { got = "^Item" }
		testing.expectf(t, typed && got == c.type, "%s: operand %v %q", c.name, typed, got)
	}
}

// Syntax only checking's results reach: the clones in a setter assignment's
// lowered block, a group under `operator`, an `else when` condition, a record
// literal passed as a `dyn` view, and a capture literal's body. A use there is a
// reference to its binding.
@(test)
session_queries_reach_lowered_grouped_and_chained_names :: proc(t: ^testing.T) {
	root := session_fixture(t, "reach")
	if root == "" { return }
	defer remove_tree(root)
	setter :: `package main;
Vec :: struct { n: int }
Pair :: struct { a, b: Vec }
impl Vec { add :: operator(+) proc(a, b: Vec) -> Vec { return Vec{a.n + b.n}; } }
Grid :: struct { cells: [4]Vec }
impl Grid {
	get :: operator([]) proc(self: Grid, key: string) -> Vec { return self.cells[0]; }
	set :: operator([]=) proc(self: inout Grid, key: string, value: Vec) { self.cells[0] = value; }
}
`
	compound :: setter + "main :: proc() {\n\tgrid := Grid{};\n\tkey := \"a\";\n\tval := Vec{1};\n\tgrid[key] += val;\n}\n"
	// design.md "Capture literals": the body reads a capture through the record
	// the literal lowers to, and the source wrote the capture's name.
	capture :: `package main;
Token :: struct { n: int }
main :: proc() {
	limit := 2;
	get := proc() -> int capture(bound = limit) { return bound; };
	peek := proc() -> int capture(&seen = limit) { return seen; };
	token := Token{3};
	take := proc() -> int capture(move(token)) { return token.n; };
	_ = get() + peek() + take();
}
`
	Case :: struct { name, text, definition, use: string }
	cases := []Case {
		{"compound_value", compound, "val :=", "val;"},
		{"compound_index", compound, "key :=", "key] +="},
		{"compound_receiver", compound, "grid :=", "grid[key] +="},
		{"parallel", setter + "main :: proc() {\n\tgrid := Grid{};\n\tkey := \"a\";\n\tother := Vec{1};\n\tgrid[key], other = other, other;\n}\n", "key :=", "key], other"},
		{"destructure", setter + "main :: proc() {\n\tgrid := Grid{};\n\tkey := \"a\";\n\tother := Vec{1};\n\tgrid[key], other = Pair{other, other};\n}\n", "key :=", "key], other"},
		{"lowered_closure", setter + "main :: proc() {\n\tgrid := Grid{};\n\tgrid[\"a\"] += (proc() -> Vec { inner := Vec{1}; return inner; })();\n}\n", "inner :=", "inner; }"},
		{"operator_group", "package main;\nReverse :: distinct int;\nimpl Reverse {\n\treversed :: proc(a, b: Reverse) -> bool { return int(b) < int(a); }\n\tless :: operator(<) proc { reversed };\n}\nmain :: proc() {}\n", "reversed ::", "reversed }"},
		{"else_when", "package main;\nA :: false;\nB :: true;\nmain :: proc() {\n\twhen (A) { _ = 1; } else when (B) { _ = 2; }\n}\n", "B ::", "B) {"},
		{"else_when_later", "package main;\nA :: false;\nB :: false;\nC :: true;\nmain :: proc() {\n\twhen (A) { } else when (B) { } else when (C) { _ = 3; }\n}\n", "C ::", "C) {"},
		{"erased_key", "package main;\nShow :: interface($Self: type) { slot show: proc(self: ^) -> int; }\nPoint :: struct { x: int }\nimpl Point { show :: proc(self) -> int { return 1; } }\ntake :: proc(args: ..dyn Show) {}\nmain :: proc() {\n\ttake(Point{x = 2});\n}\n", "x: int", "x = 2"},
		{"capture_copy", capture, "bound =", "bound; }"},
		{"capture_borrow", capture, "seen =", "seen; }"},
		{"capture_initializer", capture, "limit :=", "limit) {"},
		{"capture_generic", "package main;\nadd :: proc(base: $T) -> T {\n\tstep := base;\n\tget := proc() -> T capture(kept = step) { return kept; };\n\treturn get();\n}\nmain :: proc() { _ = add(1); _ = add(2.5); }\n", "kept =", "kept; }"},
		{"else_when_selected", "package main;\nA :: false;\nB :: true;\nmain :: proc() {\n\twhen (A) { } else when (B) { kept := 1; _ = kept; }\n}\n", "kept :=", "kept; }"},
	}
	for c in cases {
		path := join_path({root, fmt.tprintf("%s.loke", c.name)}, context.temp_allocator)
		if !write_session_source(t, path, c.text) { continue }
		s: Compilation_Session
		if !testing.expect(t, init_session(&s, session_test_config())) { continue }
		defer destroy_session(&s)
		if !testing.expectf(t, check_session(&s, path), "%s does not check", c.name) { report(&s.compiler); continue }
		snapshot, captured := session_snapshot(&s)
		file, found := query_file(&s, snapshot, path)
		if !testing.expect(t, captured && found) { continue }
		binding := snapshot_test_position(t, &s, snapshot, file, c.text, c.definition)
		use := snapshot_test_position(t, &s, snapshot, file, c.text, c.use)
		testing.expectf(t, use.symbol.id != INVALID_SYMBOL && s.queries.canonical[use.symbol.id] == s.queries.canonical[binding.symbol.id], "%s: the use resolves to its binding", c.name)
		references, listed := query_references(&s, binding.symbol)
		defer delete(references)
		listed_use := false
		for reference in references {
			listed_use ||= reference.span.lo == u32(strings.index(c.text, c.use))
		}
		testing.expectf(t, listed && listed_use, "%s: references list the use", c.name)
	}
	// The lowered block's generated nodes carry the statement's span, which is
	// no syntax of theirs to describe. A capture that takes a local's own name is
	// defined where the clause names the local, which is also a use of the local,
	// so that position answers neither; the body reads the capture.
	Probe :: struct { name, text: string }
	for probe in ([]Probe{{"operator_token", compound}, {"capture_named_for_its_local", capture}}) {
		path := join_path({root, fmt.tprintf("%s.loke", probe.name)}, context.temp_allocator)
		if !write_session_source(t, path, probe.text) { continue }
		s: Compilation_Session
		if !testing.expect(t, init_session(&s, session_test_config())) { continue }
		defer destroy_session(&s)
		if !testing.expect(t, check_session(&s, path)) { continue }
		snapshot, _ := session_snapshot(&s)
		file, _ := query_file(&s, snapshot, path)
		if probe.text == compound {
			token, _ := query_at(&s, snapshot, file, u32(strings.index(compound, "+= val")))
			testing.expect(t, token.location.span.lo != u32(strings.index(compound, "grid[key] +=")), "the operator token is not a generated node")
		} else {
			taken, _ := query_definition(&s, snapshot_test_position(t, &s, snapshot, file, capture, "token.n").symbol)
			testing.expect_value(t, taken.span.lo, u32(strings.index(capture, "token))")))
		}
	}
}

// compiler-guide.md "Projects": a manifest is a file. A directory of its name
// neither hides the manifest above it nor is read as a dependency's own.
@(test)
session_project_manifest_is_a_file :: proc(t: ^testing.T) {
	root := session_fixture(t, "manifest-directory")
	if root == "" { return }
	defer remove_tree(root)
	for dir in ([]string{"app/inner/loke.project", "lib/loke.project", "lib/values"}) {
		if !testing.expect(t, os.make_directory_all(join_path({root, dir}, context.temp_allocator)) == nil) { return }
	}
	path := join_path({root, "app", "inner", "main.loke"}, context.temp_allocator)
	if !write_session_source(t, join_path({root, "app", "loke.project"}, context.temp_allocator), "require library ../lib\n") ||
	   !write_session_source(t, path, `package main; import "library:values"; main :: proc() { assert(values.seven() == 7); }`) ||
	   !write_session_source(t, join_path({root, "lib", "values", "values.loke"}, context.temp_allocator),
	                         "package values; @(public) seven :: proc() -> int { return 7; }") { return }
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	if !testing.expect(t, check_session(&s, path)) { report(&s.compiler) }
}

// Every pass of the analysis can be abandoned between bodies, and the next check
// reports what a fresh one does.
@(test)
an_abandoned_analysis_leaves_nothing_behind :: proc(t: ^testing.T) {
	root := session_fixture(t, "abandoned")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "main.loke"}, context.temp_allocator)
	if !write_session_source(t, path, `package main;
Node :: struct { value: int }
work :: proc(value: int) -> int { return value + 1; }
main :: proc() {
	parallel { spawn work(1); }
	n := Node{1};
	a := &mut n;
	b := &mut n;
	a^.value = 1;
	b^.value = 2;
}
`) { return }
	fresh: Compilation_Session
	defer destroy_session(&fresh)
	testing.expect(t, init_session(&fresh, session_test_config()))
	testing.expect(t, !check_session(&fresh, path) && fresh.compiler.error_count > 0)

	Polls :: struct { c: ^Compiler, count, stop: int, effects, threads: bool }
	poll :: proc(data: rawptr) -> bool {
		polls := (^Polls)(data)
		polls.count += 1
		polls.effects ||= !polls.c.global_writes_ready
		polls.threads ||= polls.c.thread_facts_pending
		return polls.count == polls.stop
	}
	s: Compilation_Session
	defer destroy_session(&s)
	testing.expect(t, init_session(&s, session_test_config()))
	all := Polls{c = &s.compiler}
	check_session_incremental(&s, path, defer_analysis = true)
	_, finished := analyze_session(&s, poll, &all)
	testing.expect(t, finished)
	testing.expect(t, all.effects, "nothing asked for messages while the global effects were collected")
	testing.expect(t, all.threads, "nothing asked for messages while the thread summaries were collected")
	expect_session_diagnostics(t, &s.compiler, &fresh.compiler)
	for step in 0 ..< 16 {
		some := Polls{c = &s.compiler, stop = 1 + step * (all.count - 1) / 15}
		check_session_incremental(&s, path, defer_analysis = true)
		_, finished = analyze_session(&s, poll, &some)
		// How many bodies this thread takes, and so how often it asks, is chance on several.
		if LOKE_ANALYSIS_THREADS <= 1 {
			testing.expectf(t, !finished, "poll %d of %d did not abandon the analysis", some.stop, all.count)
		}
		check_session_incremental(&s, path)
		expect_session_diagnostics(t, &s.compiler, &fresh.compiler)
	}
}

// Every pass that settles an interface can be abandoned between bodies, and the
// program stays checked: its own facts are there whenever `poll` asks, and the
// interface is still written as a check that was never interrupted writes it.
@(test)
an_abandoned_interface_leaves_the_program_checked :: proc(t: ^testing.T) {
	root := session_fixture(t, "abandoned-interface")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "main.loke"}, context.temp_allocator)
	// `main` is missing, which only an executable needs.
	if !write_session_source(t, path, `package main;
count := 0;
@(public) bump :: proc() { when (LOKE_ENDIAN == .Little) { count += 1; } }
@(public) twice :: proc() { bump(); bump(); }
@(public) reset :: proc() { count = 0; }
`) { return }
	written :: proc(s: ^Compilation_Session, path: string) -> string {
		context.allocator = context.temp_allocator
		text, ok := interface_of_source(&s.compiler, path)
		return ok ? text : ""
	}
	fresh: Compilation_Session
	defer destroy_session(&fresh)
	testing.expect(t, init_session(&fresh, session_test_config()))
	testing.expect(t, check_session(&fresh, path, documentation = true))
	expected := written(&fresh, path)
	testing.expect_value(t, strings.count(expected, "writes package state"), 1)

	s: Compilation_Session
	defer destroy_session(&s)
	testing.expect(t, init_session(&s, session_test_config()))
	testing.expect(t, !check_session(&s, path) && s.documentable)
	Polls :: struct { c: ^Compiler, bump: Symbol_Id, count, stop, wrong: int }
	poll :: proc(data: rawptr) -> bool {
		polls := (^Polls)(data)
		polls.count += 1
		if len(inferred_facts(polls.c, polls.bump)) != 1 { polls.wrong += 1 }
		return polls.count == polls.stop
	}
	bump := lookup_symbol(package_of(&s.compiler, s.compiler.root_package).scope, intern_identifier(&s.compiler, "bump"))
	reported := len(s.compiler.diagnostics)
	finished := false
	for stop := 1; !finished; stop += 1 {
		polls := Polls{c = &s.compiler, bump = bump, stop = stop}
		finished = settle_interface(&s, poll, &polls)
		testing.expect_value(t, polls.wrong, 0)
		testing.expect(t, finished == (polls.count < stop) && interface_owed(&s) == !finished)
		testing.expect(t, len(inferred_facts(&s.compiler, bump)) == 1 && len(s.compiler.diagnostics) == reported)
		testing.expect(t, stop > 1 || !finished, "nothing asked for messages")
	}
	testing.expect_value(t, written(&s, path), expected)
}
