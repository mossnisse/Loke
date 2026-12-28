package lokec

import "core:fmt"
import "core:os"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:testing"

@(test)
session_incremental_reuses_dependencies_and_reclaims_edits :: proc(t: ^testing.T) {
	root := session_fixture(t, "incremental")
	if root == "" { return }
	defer remove_tree(root)
	for name in ([]string{"steady", "values", "bridge"}) {
		if !testing.expect(t, os.make_directory_all(join_path({root, name}, context.temp_allocator)) == nil) { return }
	}
	path := join_path({root, "main.loke"}, context.temp_allocator)
	values := join_path({root, "values", "values.loke"}, context.temp_allocator)
	bridge := join_path({root, "bridge", "bridge.loke"}, context.temp_allocator)
	main_text := `package main; import "steady"; import "bridge";
main :: proc() {
    assert(steady.answer() == 8);
    when (bridge.answer() == 42) { assert(bridge.answer() == 42); }
    else { assert(bridge.answer() == 61); }
}`
	values_text := "package values; @(public) identity :: proc(value: $T) -> T { return value + 1; }"
	bridge_text := `package bridge; import "../values"; @(public) answer :: proc() -> int { return values.identity(41); }`
	if !write_session_source(t, path, main_text) ||
	   !write_session_source(t, values, values_text) ||
	   !write_session_source(t, bridge, bridge_text) ||
	   !write_session_source(t, join_path({root, "steady", "steady.loke"}, context.temp_allocator), "package steady; @(public) answer :: proc() -> int { return 8; }") { return }
	config := session_test_config()
	config.debug_info = true
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, config)) { return }
	previous := expect_session_matches_fresh(t, &s, path, config, true)
	stats := session_check_stats(&s)
	testing.expect(t, len(stats.reused_packages) == 0 && len(stats.rechecked_packages) == len(s.compiler.packages) - 1)
	testing.expect(t, stats.cache_bytes > 0 && stats.cache_bytes <= MAX_PACKAGE_CACHE_BYTES)
	steady := s.compiler.package_by_dir[path_key(join_path({root, "steady"}, context.temp_allocator))]
	values_id := s.compiler.package_by_dir[path_key(join_path({root, "values"}, context.temp_allocator))]
	bridge_id := s.compiler.package_by_dir[path_key(join_path({root, "bridge"}, context.temp_allocator))]
	for edit in 0 ..< 8 {
		switch edit {
		case 0: if !write_session_source(t, path, strings.concatenate({main_text, "\nextra :: proc() -> int { return 123; }"}, context.temp_allocator)) { return }
		case 1:
			text, _ := strings.replace_all(values_text, "value + 1", "value + 20", context.temp_allocator)
			if !write_session_source(t, values, text) { return }
		case 2:
			text, _ := strings.replace_all(bridge_text, "values.identity(41)", "missing", context.temp_allocator)
			if !write_session_source(t, bridge, text) { return }
		case 3: if !write_session_source(t, bridge, bridge_text) { return }
		case 4: if !write_session_source(t, values, values_text) { return }
		case 5: if !write_session_source(t, path, main_text) { return }
		case 6:
			text, _ := strings.replace_all(values_text, "-> T {", "-> T where false {", context.temp_allocator)
			if !write_session_source(t, values, text) { return }
		case 7: if !write_session_source(t, values, values_text) { return }
		}
		current := expect_session_matches_fresh(t, &s, path, config, edit != 2 && edit != 6)
		_, stale := query_file(&s, previous, path)
		testing.expect(t, !stale && current.id != previous.id)
		previous = current
		stats = session_check_stats(&s)
		testing.expect(t, slice.contains(stats.reused_packages, steady), "an unrelated package was rechecked")
		testing.expect(t, slice.contains(stats.rechecked_packages, s.compiler.root_package))
		testing.expect_value(t, slice.contains(stats.rechecked_packages, values_id), edit == 1 || edit == 4 || edit >= 6)
		testing.expect_value(t, slice.contains(stats.rechecked_packages, bridge_id), (edit >= 1 && edit <= 4) || edit >= 6)
	}
	// An unchanged check still issues a new snapshot and reruns final analyses.
	expect_session_matches_fresh(t, &s, path, config, true)
	testing.expect_value(t, len(session_check_stats(&s).rechecked_packages), 1)
	// Repeated arbitrary-length overlays must not retain obsolete syntax,
	// diagnostics, generic instances, query indexes, or emitted modules.
	semantic, cached: [2]u64
	for edit in 0 ..< 40 {
		variant := edit % 2
		text := main_text if variant == 0 else strings.concatenate({main_text, "\nextra :: proc() -> int { return 123; }"}, context.temp_allocator)
		testing.expect(t, set_session_overlay(&s, path, text))
		// The fresh oracle consumes the identical overlay as disk bytes.
		if !write_session_source(t, path, text) { return }
		current := expect_session_matches_fresh(t, &s, path, config, true)
		_, queried := query_file(&s, current, path)
		testing.expect(t, queried)
		stats = session_check_stats(&s)
		testing.expect_value(t, len(stats.rechecked_packages), 1)
		if edit < 2 {
			semantic[variant], cached[variant] = stats.semantic_bytes, stats.cache_bytes
		} else {
			// Which thread of a pass over the bodies caches what is by chance.
			if LOKE_ANALYSIS_THREADS <= 1 {
				testing.expect_value(t, stats.semantic_bytes, semantic[variant])
			}
			testing.expect_value(t, stats.cache_bytes, cached[variant])
		}
	}
	// Invalidation expires views but keeps checkpoints: the next check revalidates.
	testing.expect(t, invalidate_session(&s))
	testing.expect(t, session_check_stats(&s).cache_bytes > 0)
	expect_session_matches_fresh(t, &s, path, config, true)
	testing.expect(t, slice.contains(session_check_stats(&s).reused_packages, steady))
	destroy_session(&s)
	testing.expect(t, s.compiler.semantic_arena.curr_block == nil && s.package_cache.bytes == 0 && len(s.package_cache.entries) == 0)
}

// A check that fails in discovery prepares no package, so it rechecked none,
// whichever entry point ran it. One that fails later rechecked what it prepared.
@(test)
session_stats_count_only_prepared_packages :: proc(t: ^testing.T) {
	root := session_fixture(t, "stats-discovery")
	if root == "" { return }
	defer remove_tree(root)
	for name in ([]string{"child", "other"}) {
		if !testing.expect(t, os.make_directory_all(join_path({root, name}, context.temp_allocator)) == nil) { return }
	}
	path := join_path({root, "main.loke"}, context.temp_allocator)
	other := join_path({root, "other", "other.loke"}, context.temp_allocator)
	main_text := `package main; import "child"; main :: proc() { assert(child.answer() == 1); }`
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }

	testing.expect(t, !check_session(&s, join_path({root, "absent.loke"}, context.temp_allocator)))
	testing.expect_value(t, len(session_check_stats(&s).rechecked_packages), 0)

	if !write_session_source(t, path, main_text) ||
	   !write_session_source(t, join_path({root, "child", "child.loke"}, context.temp_allocator), `package child; import "../other"; @(public) answer :: proc() -> int { return other.answer(); }`) ||
	   !write_session_source(t, other, `package other; import "../child"; @(public) answer :: proc() -> int { return child.answer(); }`) { return }
	testing.expect(t, !check_session(&s, path))
	testing.expect_value(t, len(session_check_stats(&s).rechecked_packages), 0)
	testing.expect(t, !check_session_incremental(&s, path))
	testing.expect_value(t, len(session_check_stats(&s).rechecked_packages), 0)

	// Repaired, every package is prepared; an error in a body leaves them counted.
	if !write_session_source(t, other, "package other; @(public) answer :: proc() -> int { return 1; }") { return }
	for broken in ([]bool{false, true}) {
		text := strings.concatenate({main_text, " broken :: proc() { missing(); }"}, context.temp_allocator) if broken else main_text
		if !write_session_source(t, path, text) { return }
		testing.expect_value(t, check_session(&s, path), !broken)
		rechecked := session_check_stats(&s).rechecked_packages
		for name in ([]string{"child", "other"}) {
			id := s.compiler.package_by_dir[path_key(join_path({root, name}, context.temp_allocator))]
			testing.expectf(t, slice.contains(rechecked, id), "`%s` was checked and not counted", name)
		}
		testing.expect(t, slice.contains(rechecked, s.compiler.root_package))
		for id in rechecked {
			testing.expect(t, s.compiler.packages[id].scope != nil, "a package counted as rechecked was never prepared")
		}
	}
}

// Checkpoints stop at a package with errors. An edit after it restarts from the
// nearest earlier boundary, not from scratch.
@(test)
session_incremental_reuses_prefix_before_an_error :: proc(t: ^testing.T) {
	root := session_fixture(t, "incremental-error-prefix")
	if root == "" { return }
	defer remove_tree(root)
	if !testing.expect(t, os.make_directory_all(join_path({root, "dep"}, context.temp_allocator)) == nil) { return }
	path := join_path({root, "main.loke"}, context.temp_allocator)
	main_text := `package main; import "dep"; main :: proc() { assert(dep.answer() == 1); }`
	if !write_session_source(t, join_path({root, "dep", "dep.loke"}, context.temp_allocator), "package dep; @(public) answer :: proc() -> int { return missing; }") ||
	   !write_session_source(t, path, main_text) { return }
	config := session_test_config()
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, config)) { return }
	expect_session_matches_fresh(t, &s, path, config, false)
	edited, _ := strings.replace_all(main_text, "== 1", "== 2", context.temp_allocator)
	if !write_session_source(t, path, edited) { return }
	expect_session_matches_fresh(t, &s, path, config, false)
	dep := s.compiler.package_by_dir[path_key(join_path({root, "dep"}, context.temp_allocator))]
	stats := session_check_stats(&s)
	testing.expect(t, len(stats.reused_packages) > 0, "an edit after a failing dependency rechecked everything")
	testing.expect(t, slice.contains(stats.rechecked_packages, dep) && slice.contains(stats.rechecked_packages, s.compiler.root_package))
}

@(test)
session_incremental_discovery_changes_use_full_checks :: proc(t: ^testing.T) {
	root := session_fixture(t, "incremental-discovery")
	if root == "" { return }
	defer remove_tree(root)
	lib := join_path({root, "lib"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory_all(lib) == nil) { return }
	path := join_path({root, "main.loke"}, context.temp_allocator)
	other := join_path({lib, "other.loke"}, context.temp_allocator)
	main_text := `package main; import "lib"; main :: proc() { assert(lib.answer() > 0); }`
	if !write_session_source(t, path, main_text) ||
	   !write_session_source(t, join_path({lib, "lib.loke"}, context.temp_allocator), "package lib; @(public) answer :: proc() -> int { return 1; }") { return }
	config := session_test_config()
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, config)) { return }
	for edit in 0 ..< 12 {
		switch edit {
		case 1: if !write_session_source(t, other, "package lib; other :: 2;") { return }
		case 2: if !testing.expect(t, os.remove(other) == nil) { return }
		case 3: if !write_session_source(t, path, "package main; main :: proc() {}") { return }
		case 4: if !write_session_source(t, path, main_text) { return }
		case 5: if !write_session_source(t, path, strings.concatenate({main_text, "\nwhen (true) { import again \"lib\"; }"}, context.temp_allocator)) { return }
		case 6: if !write_session_source(t, path, main_text) { return }
		case 7: if !write_session_source(t, path, "package main; main :: proc() {") { return }
		case 8: if !write_session_source(t, path, main_text) { return }
		case 9: if !write_session_source(t, join_path({root, PROJECT_FILE}, context.temp_allocator), "# newly nearer manifest\n") { return }
		case 10: if !write_session_source(t, path, strings.concatenate({"@(public) ", main_text}, context.temp_allocator)) { return }
		// The same number of file attributes, but a root's attribute can select
		// a provider, which discovery reads.
		case 11: if !write_session_source(t, path, strings.concatenate({"@(default_allocator = \"./missing:factory\") ", main_text}, context.temp_allocator)) { return }
		}
		expect_session_matches_fresh(t, &s, path, config, edit != 7 && edit != 11)
		testing.expectf(t, len(session_check_stats(&s).reused_packages) == 0, "edit %d reused an invalid graph", edit)
	}
	if !write_session_source(t, path, main_text) { return }
	// Switching between documentation and executable checking checks fully and
	// keeps the new mode's checkpoints; batch checking clears them.
	testing.expect(t, check_session_incremental(&s, path, documentation = true))
	testing.expect(t, !s.ready && len(session_check_stats(&s).reused_packages) == 0 && session_check_stats(&s).cache_bytes > 0)
	testing.expect(t, check_session_incremental(&s, path))
	testing.expect(t, s.ready && len(session_check_stats(&s).reused_packages) == 0)
	testing.expect(t, check_session(&s, path))
	testing.expect_value(t, session_check_stats(&s).cache_bytes, u64(0))
	// Path spelling is an input to source_location and reflection.
	testing.expect(t, check_session_incremental(&s, path))
	alias := strings.concatenate({root, "/./main.loke"}, context.temp_allocator)
	expect_session_matches_fresh(t, &s, alias, config, true)
	testing.expect_value(t, len(session_check_stats(&s).reused_packages), 0)
}

@(test)
session_incremental_cache_limit_evicts_old_boundaries :: proc(t: ^testing.T) {
	cache := Package_Check_Cache{allocator = context.allocator, edited = -1}
	c := Compiler{package_cache = &cache}
	defer destroy_compilation(&c)
	defer destroy_package_cache(&cache)
	init_semantic_stores(&c)
	// More than one arena block, and enough payload to evict older images.
	padding := make([]u8, 17 * 1024 * 1024, c.semantic_allocator)
	padding[0], padding[len(padding) - 1] = 1, 2
	for index in 0 ..< 5 { cache_package_checkpoint(&c, index) }
	testing.expect_value(t, len(cache.entries), 3)
	testing.expect_value(t, cache.entries[0].index, 2)
	testing.expect(t, cache.bytes <= MAX_PACKAGE_CACHE_BYTES)
	testing.expect(t, len(cache.entries[0].blocks) > 1)
	// Past the limit only the boundary before the edited package is kept, and it is not
	// given up for a later one.
	_ = make([]u8, MAX_PACKAGE_CACHE_BYTES, c.semantic_allocator)
	cache.edited = 6
	for index in 5 ..< 8 { cache_package_checkpoint(&c, index) }
	testing.expect_value(t, slice.last(cache.entries[:]).index, 6)
	cache.edited = 7
	cache_package_checkpoint(&c, 7)
	testing.expect_value(t, slice.last(cache.entries[:]).index, 7)
	testing.expect(t, cache.bytes <= MAX_EDITED_CACHE_BYTES)
	destroy_package_cache(&cache)
	virtual.arena_check_temp(&c.semantic_arena)
	testing.expect(t, len(cache.entries) == 0 && cache.bytes == 0)
}

@(test)
session_incremental_rebuilds_final_registry_demands :: proc(t: ^testing.T) {
	root := session_fixture(t, "incremental-registries")
	if root == "" { return }
	defer remove_tree(root)
	data_dir := join_path({root, "data"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory_all(data_dir) == nil) { return }
	path := join_path({root, "main.loke"}, context.temp_allocator)
	if !write_session_source(t, join_path({data_dir, "data.loke"}, context.temp_allocator), "@(public) package data; Value :: struct { item: int }") { return }
	rich := `package main; import "core:fmt"; import "data";
main :: proc() { value := data.Value{item = 1}; fmt.println(value, typeid_of(data.Value)); assert(type_info_of(typeid_of(data.Value)).id == typeid_of(data.Value)); }`
	simple := `package main; import "core:fmt"; import "data"; main :: proc() {}`
	config := session_test_config()
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, config)) { return }
	rich_typeids := 0
	for edit in 0 ..< 3 {
		if !write_session_source(t, path, simple if edit == 1 else rich) { return }
		expect_session_matches_fresh(t, &s, path, config, true)
		if edit == 0 { rich_typeids = len(s.compiler.typeid_order) }
		if edit == 1 { testing.expect(t, len(s.compiler.typeid_order) < rich_typeids, "unused metadata survived the edit") }
		if edit > 0 { testing.expect_value(t, len(session_check_stats(&s).rechecked_packages), 1) }
	}
}

// A file-scope `when` that selects only declarations, as the bundled library's
// platform code does, settles inside its own package, so the package graph stays
// static. Syntax errors in an edited file and documentation checks also keep the
// reusable prefix.
@(test)
session_incremental_keeps_the_prefix_across_selection_and_syntax_errors :: proc(t: ^testing.T) {
	root := session_fixture(t, "incremental-selection")
	if root == "" { return }
	defer remove_tree(root)
	for name in ([]string{"platform", "lib"}) {
		if !testing.expect(t, os.make_directory_all(join_path({root, name}, context.temp_allocator)) == nil) { return }
	}
	path := join_path({root, "main.loke"}, context.temp_allocator)
	platform := join_path({root, "platform", "platform.loke"}, context.temp_allocator)
	lib := join_path({root, "lib", "lib.loke"}, context.temp_allocator)
	main_text := `package main; import "core:fmt"; import "core:path"; import "lib";
main :: proc() { fmt.println(lib.size(), path.separator()); }`
	platform_text := `@(public) package platform;
when (LOKE_OS == .Windows) { NAME :: "windows"; } else { NAME :: "other"; }
when (WIDE) { WIDTH :: 64; } else { WIDTH :: 32; }
WIDE :: true;`
	lib_text := `@(public) package lib; import "../platform";
when (platform.WIDTH == 64) { size :: proc() -> int { return platform.WIDTH; } }
else { size :: proc() -> int { return 0; } }`
	if !write_session_source(t, path, main_text) || !write_session_source(t, platform, platform_text) || !write_session_source(t, lib, lib_text) { return }
	config := session_test_config()
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, config)) { return }
	expect_session_matches_fresh(t, &s, path, config, true)
	testing.expect(t, session_check_stats(&s).cache_bytes > 0, "selection without imports took the full path")
	platform_id := s.compiler.package_by_dir[path_key(join_path({root, "platform"}, context.temp_allocator))]
	lib_id := s.compiler.package_by_dir[path_key(join_path({root, "lib"}, context.temp_allocator))]
	replace :: proc(text, old, new: string) -> string {
		out, _ := strings.replace_all(text, old, new, context.temp_allocator)
		return out
	}
	Reuse :: enum { None, Platform, Lib }
	for edit in 0 ..< 12 {
		text, file := main_text, path
		reuse, expected := Reuse.Lib, true
		switch edit {
		case 0: text = replace(main_text, "path.separator()", "path.separator(), 1")
		case 1: text, file, reuse = replace(platform_text, "WIDE :: true", "WIDE :: false"), platform, .None
		case 2: text, file, reuse = platform_text, platform, .None
		// A condition no round can answer is reported once the package settles.
		case 3: text, file, reuse, expected = strings.concatenate({lib_text, "\nwhen (MISSING == 64) { unused :: 1; }"}, context.temp_allocator), lib, .Platform, false
		case 4: text, file, reuse = lib_text, lib, .Platform
		case 5: text, expected = replace(main_text, "lib.size()", "lib.size(), lib."), false
		case 6:
		case 7:
			// Changed file attributes are a discovery input.
			text, file, reuse = replace(replace(lib_text, "@(public) package lib;", "package lib;"), "size ::", "@(public) size ::"), lib, .None
		case 8:
			// Restoring the attributes is a change as well.
			text, file, reuse = replace(lib_text, "return 0; } }", "return old(); } }\n@(deprecated = \"use size\") old :: proc() -> int { return 1; }"), lib, .None
			text = replace(text, "WIDTH == 64", "WIDTH == 32")
		case 9:
			// The boundary before `main` keeps `old`'s warning, which a batch
			// reports after the syntax error, so this checks fully.
			text, reuse, expected = replace(main_text, "lib.size()", "lib.size(), lib."), .None, false
		case 10: reuse = .None // no checkpoint survives a full check with syntax errors
		case 11: text = replace(main_text, "path.separator()", "path.separator(), 2")
		}
		if !write_session_source(t, file, text) { return }
		expect_session_matches_fresh(t, &s, path, config, expected)
		stats := session_check_stats(&s)
		testing.expectf(t, slice.contains(stats.reused_packages, platform_id) == (reuse != .None), "edit %d: platform reuse", edit)
		testing.expectf(t, slice.contains(stats.reused_packages, lib_id) == (reuse == .Lib), "edit %d: lib reuse", edit)
		testing.expectf(t, slice.contains(stats.rechecked_packages, s.compiler.root_package), "edit %d: main was not rechecked", edit)
	}
	// Documentation checks reuse their own checkpoints.
	expect_session_matches_fresh(t, &s, path, config, true, documentation = true)
	testing.expect_value(t, len(session_check_stats(&s).reused_packages), 0)
	if !write_session_source(t, path, main_text) { return }
	expect_session_matches_fresh(t, &s, path, config, true, documentation = true)
	testing.expect(t, slice.contains(session_check_stats(&s).reused_packages, lib_id))
}

// A package clause's value is folded again when the constant it names changes
// in another file.
@(test)
session_incremental_folds_a_stack_size_again :: proc(t: ^testing.T) {
	root := session_fixture(t, "incremental-stack-size")
	if root == "" { return }
	defer remove_tree(root)
	size := join_path({root, "size.loke"}, context.temp_allocator)
	if !write_session_source(t, join_path({root, "main.loke"}, context.temp_allocator), "@(stack_size = SIZE) package main; main :: proc() {}") { return }
	config := session_test_config()
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, config)) { return }
	for bytes in ([]i64{1 << 20, 1, 1 << 21}) {
		if !write_session_source(t, size, fmt.tprintf("package main; SIZE :: %d;", bytes)) { return }
		expect_session_matches_fresh(t, &s, root, config, bytes != 1)
		if bytes == 1 { continue }
		reserved, written := root_stack_size(&s.compiler)
		testing.expectf(t, written && reserved == bytes, "the stack is %d bytes, not %d", reserved, bytes)
	}
}

// Syntax errors in several edited packages keep a fresh check's order: the
// loading order, which puts the root before what it imports.
@(test)
session_incremental_syntax_errors_follow_loading_order :: proc(t: ^testing.T) {
	root := session_fixture(t, "incremental-syntax-order")
	if root == "" { return }
	defer remove_tree(root)
	if !testing.expect(t, os.make_directory_all(join_path({root, "dep"}, context.temp_allocator)) == nil) { return }
	path := join_path({root, "main.loke"}, context.temp_allocator)
	dep := join_path({root, "dep", "dep.loke"}, context.temp_allocator)
	if !write_session_source(t, path, `package main; import "dep"; main :: proc() { _ = dep.answer(); }`) ||
	   !write_session_source(t, dep, "package dep; @(public) answer :: proc() -> int { return 1; }") { return }
	config := session_test_config()
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, config)) { return }
	expect_session_matches_fresh(t, &s, path, config, true)
	if !write_session_source(t, path, `package main; import "dep"; main :: proc() { _ = ; }`) ||
	   !write_session_source(t, dep, "package dep; @(public) answer :: proc() -> int { _ = ; return 1; }") { return }
	expect_session_matches_fresh(t, &s, path, config, false)
	testing.expect(t, len(session_check_stats(&s).reused_packages) > 0, "the edit checked fully")
	testing.expect_value(t, len(s.compiler.diagnostics), 2)
}

// Editing one file of a package rebinds its siblings' imports and `parallel`
// edge, and editing two at once settles their selection on the final syntax.
@(test)
session_incremental_rebinds_an_edited_multi_file_package :: proc(t: ^testing.T) {
	root := session_fixture(t, "incremental-multi-file")
	if root == "" { return }
	defer remove_tree(root)
	for name in ([]string{"lib", "dep"}) {
		if !testing.expect(t, os.make_directory_all(join_path({root, name}, context.temp_allocator)) == nil) { return }
	}
	path := join_path({root, "main.loke"}, context.temp_allocator)
	first := join_path({root, "lib", "first.loke"}, context.temp_allocator)
	second := join_path({root, "lib", "second.loke"}, context.temp_allocator)
	first_text := `@(public) package lib; import "../dep";
when (dep.WIDE) { one :: proc() -> int { return dep.WIDTH; } } else { one :: proc() -> int { return 0; } }`
	second_text := `@(public) package lib; import d "../dep";
two :: proc() -> int { parallel { } return d.WIDTH; }`
	if !write_session_source(t, path, `package main; import "lib"; main :: proc() { assert(lib.one() == lib.two()); }`) ||
	   !write_session_source(t, first, first_text) ||
	   !write_session_source(t, second, second_text) ||
	   !write_session_source(t, join_path({root, "dep", "dep.loke"}, context.temp_allocator), "@(public) package dep; WIDE :: true; WIDTH :: 64;") { return }
	config := session_test_config()
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, config)) { return }
	expect_session_matches_fresh(t, &s, path, config, true)
	dep := s.compiler.package_by_dir[path_key(join_path({root, "dep"}, context.temp_allocator))]
	for edit in 0 ..< 3 {
		if edit != 1 && !write_session_source(t, first, strings.concatenate({first_text, "\nextra :: 1;"}, context.temp_allocator) if edit == 0 else first_text) { return }
		if edit != 0 && !write_session_source(t, second, strings.concatenate({second_text, "\nother :: 2;"}, context.temp_allocator)) { return }
		expect_session_matches_fresh(t, &s, path, config, true)
		testing.expectf(t, slice.contains(session_check_stats(&s).reused_packages, dep), "edit %d did not reuse the dependency", edit)
	}
}

// An import under a condition on the build alone is known before any package is
// prepared, so it costs a program none of its reuse; what the program calls
// `LOKE_OS` itself, or any other name, is not.
@(test)
a_when_on_the_build_settles_with_its_package :: proc(t: ^testing.T) {
	Case :: struct { source: string, static, checks: bool }
	cases := []Case {
		{`when (LOKE_OS == .Windows) { import "core:math"; } else { import "core:math"; } x := math.PI;`, true, true},
		{`when (!LOKE_DEBUG && LOKE_ARCH != .Arm64) { import "core:math"; } else when (LOKE_ENDIAN == .Big) { import "core:math"; }`, true, true},
		{`when (LOKE_ENDIAN == .Little) { when (LOKE_VENDOR == .Loke) { import "core:math"; x := math.PI; } }`, true, true},
		{`when (LOKE_ENDIAN == .Little) { when (WIDE) { import "core:math"; } } WIDE :: true;`, false, true},
		{`when (LOKE_ENDIAN == .Little) { X :: 1; } else { import "core:math"; WIDE :: true; } when (X == 1) { Y :: 2; }`, true, true},
		{`LOKE_OS :: 3; when (LOKE_OS == 3) { import "core:math"; } x := math.PI;`, false, true},
		{`when (LOKE_OS == .Nowhere) { import "core:math"; }`, true, false},
		{`when (LOKE_NOTHING == 1) { import "core:math"; }`, false, false},
		// The library's own platform code.
		{`import "core:fs"; import "core:process"; import "core:term"; import "core:thread"; import "core:time"; import "core:random";`, true, true},
	}
	root := session_fixture(t, "build-whens")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "main.loke"}, context.temp_allocator)
	for entry in cases {
		if !write_session_source(t, path, strings.concatenate({"package main;\n", entry.source, "\nmain :: proc() {}\n"}, context.temp_allocator)) { return }
		s: Compilation_Session
		defer destroy_session(&s)
		testing.expect(t, init_session(&s, session_test_config()))
		testing.expectf(t, check_session(&s, path) == entry.checks, "%s", entry.source)
		testing.expectf(t, entry.checks || s.compiler.error_count == 1, "%s: %d errors", entry.source, s.compiler.error_count)
		testing.expectf(t, s.compiler.static_graph == entry.static, "%s", entry.source)
	}
}

// Whenever a check is abandoned, the next one finds what a fresh one finds, and reuses
// the packages that were finished.
@(test)
session_incremental_check_can_be_abandoned :: proc(t: ^testing.T) {
	root := session_fixture(t, "abandoned-check")
	if root == "" { return }
	defer remove_tree(root)
	if !testing.expect(t, os.make_directory_all(join_path({root, "lib"}, context.temp_allocator)) == nil) { return }
	path := join_path({root, "main.loke"}, context.temp_allocator)
	main_text := `package main; import "core:fmt"; import "lib"; first :: proc() {} second :: proc() {} main :: proc() { fmt.println(lib.size()); }`
	if !write_session_source(t, join_path({root, "lib", "lib.loke"}, context.temp_allocator), "@(public) package lib; size :: proc() -> int { return 3; }") { return }
	Polls :: struct { count, stop: int }
	poll :: proc(data: rawptr) -> bool {
		polls := (^Polls)(data)
		polls.count += 1
		return polls.count == polls.stop
	}
	config := session_test_config()
	s: Compilation_Session
	defer destroy_session(&s)
	testing.expect(t, init_session(&s, config))
	if !write_session_source(t, path, main_text) { return }
	all: Polls
	testing.expect(t, check_session_incremental(&s, path, poll = poll, poll_data = &all))
	testing.expect(t, all.count > 10)
	destroy_session(&s)
	testing.expect(t, init_session(&s, config))
	for step in 0 ..= 12 {
		text := step % 2 == 0 ? main_text : strings.concatenate({main_text, " extra :: proc() {}"}, context.temp_allocator)
		if !write_session_source(t, path, text) { return }
		// The first one stops a full check, and the others one that reuses packages.
		some := Polls{stop = step == 0 ? all.count - 1 : 1 + step % 4}
		testing.expect(t, !check_session_incremental(&s, path, defer_analysis = true, poll = poll, poll_data = &some))
		_, captured := session_snapshot(&s)
		testing.expect(t, s.compiler.check_abandoned && !captured, "an abandoned check has a result")
		if step % 3 == 0 { continue }
		expect_session_matches_fresh(t, &s, path, config, true)
		testing.expect_value(t, len(session_check_stats(&s).rechecked_packages), 1)
	}
}

@(test)
when_holds_dependency_looks_inside_every_branch :: proc(t: ^testing.T) {
	Case :: struct { source: string, imports: int, holds: bool }
	cases := []Case {
		{`package p; import "a"; import b "c"; when (true) { X :: 1; } else { Y :: 2; }`, 2, false},
		{`package p; when (true) { import "a"; }`, 1, true},
		{`package p; when (true) { X :: 1; } else { import "a"; }`, 1, true},
		{`package p; when (true) { X :: 1; } else when (false) { Y :: 2; } else { import "a"; }`, 1, true},
		{`package p; when (true) { when (false) { import "a"; } }`, 1, true},
		{`package p; f :: proc() { parallel { } } when (true) { X :: 1; }`, 0, false},
		{`package p; when (true) { X :: 1; } else { f :: proc() { parallel { } } }`, 0, true},
	}
	for entry in cases {
		p: Checked
		defer destroy_checked(&p)
		parse_source(&p, entry.source)
		testing.expectf(t, len(p.f.imports) == entry.imports, "%s: %d imports", entry.source, len(p.f.imports))
		testing.expectf(t, when_holds_dependency(&p.f) == entry.holds, "%s", entry.source)
	}
}
