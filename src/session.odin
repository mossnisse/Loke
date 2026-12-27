// Reusable batch compilations. The driver owns presentation and artifact
// choices; a session owns configuration and all state of its current program.
package lokec

import "core:mem"
import "core:mem/virtual"
import "core:strings"

Compilation_Config :: struct {
	using settings: Compilation_Settings,
	defines:        []string,
	collections:    []string,
}

DEFAULT_COMPILATION_CONFIG :: Compilation_Config{
	settings = {copy_cost_threshold = 512, copy_cost_enabled = true, panic_unwind = true, target_id = HOST_TARGET},
}

// Never copy a live session: its allocators point into it (compiler-architecture.md "Reusable batch sessions").
Compilation_Session :: struct {
	compiler: Compiler,
	config: Compilation_Config,
	allocator: mem.Allocator,
	configuration_arena: virtual.Arena,
	scratch_arena: virtual.Arena,
	overlays: map[string]Source_Overlay,
	query_arena: virtual.Arena,
	package_cache: Package_Check_Cache,
	check_stats: Compilation_Check_Stats,
	stats_arena: virtual.Arena,
	snapshot: Snapshot_Id,
	queries: Snapshot_Queries,
	queries_ready: bool,
	initialized, configured, started, ready: bool,
	// Every body is checked, and the program waits for `analyze_session`, which
	// finishes the check in the mode it began in.
	analysis_owed, documentation: bool,
	// `-check`: with `documentation`, a root `package main` is still a program, and needs
	// its entry point.
	main_is_program: bool,
	// The analyzed program has no error a documentation check would report, so
	// its interfaces can be written, though one may keep it from being built.
	documentable: bool,
}

init_session :: proc(s: ^Compilation_Session, config := DEFAULT_COMPILATION_CONFIG) -> bool {
	if s.initialized { return false }
	s.initialized = true
	s.allocator = context.allocator
	s.overlays = make(map[string]Source_Overlay, s.allocator)
	s.snapshot = next_snapshot_id()
	s.config = config
	allocator := virtual.arena_allocator(&s.configuration_arena)
	s.config.defines = clone_strings(config.defines, allocator)
	s.config.collections = clone_strings(config.collections, allocator)
	configure_session(s)
	s.configured = s.compiler.error_count == 0
	return s.configured
}

// Makes a checked program ready for emission. Each step is idempotent.
finalize_semantics :: proc(c: ^Compiler) {
	freeze_typeids(c)
	discover_formatters(c)
	_ = finalize_lifecycle_operations(c)
}

// Expires the checked result after an external change, which the caller reports (compiler-architecture.md "Invalidation rules").
invalidate_session :: proc(s: ^Compilation_Session) -> bool {
	if !s.initialized { return false }
	invalidate_session_snapshot(s)
	return true
}

@(private = "file")
configure_session :: proc(s: ^Compilation_Session) {
	context.allocator = s.allocator
	context.temp_allocator = virtual.arena_allocator(&s.scratch_arena)
	c, config := &s.compiler, s.config
	c.settings = config.settings
	init_semantic_stores(c)
	seed_defines(c, config.defines)
	register_collections(c, config.collections)
	c.source_overlays = &s.overlays
}

// Every check reloads sources, manifests and imports and runs the whole-program
// pipeline. Even a failed check replaces the preceding compilation. Documentation
// checks omit entry validation and finalization, as the CLI's -doc path does.
// A session whose initialization failed starts no check, so its configuration
// diagnostics stay queryable (compiler-architecture.md "Invalidation rules").
check_session :: proc(s: ^Compilation_Session, input: string, documentation := false) -> bool {
	return check_session_impl(s, input, documentation, false, {})
}

// Reuse a dependency prefix when source edits preserve the static package graph.
// Unknown inputs and discovery changes fall back to the ordinary full pipeline
// (compiler-architecture.md "Incremental checking").
//
// With `defer_analysis` it stops once every body is checked, without errors when
// it returns true: names, types, and their diagnostics are settled, and
// `analyze_session` adds what the whole-program analyses report.
//
// `poll` is asked between bodies, and may query nothing of this session. When it
// returns true the check is abandoned: `s.compiler.check_abandoned` is set, and there is
// no snapshot. The next check reuses what this one finished.
check_session_incremental :: proc(s: ^Compilation_Session, input: string, documentation := false, defer_analysis := false, poll: proc(data: rawptr) -> bool = nil, poll_data: rawptr = nil) -> bool {
	return check_session_impl(s, input, documentation, true, {poll, poll_data}, defer_analysis)
}

// Finishes a check that deferred its analysis, and returns what the check would
// have. The snapshot taken before stays valid, its diagnostics completed.
//
// `poll` is asked between bodies and may query that snapshot. When it returns
// true the analysis is abandoned: `finished` is false, the snapshot stays as it
// was, and the program must be checked again.
analyze_session :: proc(s: ^Compilation_Session, poll: proc(data: rawptr) -> bool = nil, poll_data: rawptr = nil) -> (ok, finished: bool) {
	if !s.analysis_owed { return s.compiler.error_count == 0, true }
	context.allocator = s.allocator
	context.temp_allocator = virtual.arena_allocator(&s.scratch_arena)
	c := &s.compiler
	s.analysis_owed = false
	c.analysis_poll, c.analysis_poll_data = poll, poll_data
	k := Checker{c = c}
	finished = finish_program_analysis(&k)
	c.analysis_poll, c.analysis_poll_data = nil, nil
	if !finished { return false, false }
	ok = finish_session_check(s)
	refresh_snapshot_diagnostics(s)
	return ok, true
}

// Whether `interface_of_source` would first settle what the program's interfaces
// say of its procedures on every target, which takes as long as an analysis.
interface_owed :: proc(s: ^Compilation_Session) -> bool {
	return s.documentable && s.compiler.every_target == nil
}

// Settles it ahead of `interface_of_source`. `poll` is as for `analyze_session`,
// but a program it abandons stays checked, and this can start over.
settle_interface :: proc(s: ^Compilation_Session, poll: proc(data: rawptr) -> bool = nil, poll_data: rawptr = nil) -> (finished: bool) {
	if !interface_owed(s) { return true }
	context.allocator = s.allocator
	context.temp_allocator = virtual.arena_allocator(&s.scratch_arena)
	scratch := virtual.arena_temp_begin(&s.scratch_arena)
	defer virtual.arena_temp_end(scratch)
	c := &s.compiler
	c.analysis_poll, c.analysis_poll_data = poll, poll_data
	defer c.analysis_poll, c.analysis_poll_data = nil, nil
	return settle_interface_summaries(c)
}

@(private = "file")
Check_Poll :: struct { ask: proc(data: rawptr) -> bool, data: rawptr }

@(private = "file")
check_session_impl :: proc(s: ^Compilation_Session, input: string, documentation, incremental: bool, poll: Check_Poll, defer_analysis := false) -> bool {
	if !s.configured { return false }
	context.allocator = s.allocator
	context.temp_allocator = virtual.arena_allocator(&s.scratch_arena)
	// Input may itself be borrowed from the preceding snapshot.
	input_copy := strings.clone(input)
	defer delete(input_copy)
	invalidate_session_snapshot(s)
	s.snapshot = next_snapshot_id()
	virtual.arena_destroy(&s.stats_arena)
	s.check_stats = {}
	s.documentation, s.documentable = documentation, false
	c := &s.compiler
	defer c.analysis_poll, c.analysis_poll_data = nil, nil
	c.analysis_poll, c.analysis_poll_data = poll.ask, poll.data
	if incremental && s.started && try_incremental_check(s, input_copy, documentation) {
		return finish_checked_bodies(s, defer_analysis)
	}
	edited := incremental && s.started ? s.package_cache.edited : -1
	if s.started {
		release_program(s)
		configure_session(s)
	}
	s.started = true
	c.analysis_poll, c.analysis_poll_data = poll.ask, poll.data
	if incremental {
		s.package_cache.allocator, s.package_cache.edited = s.allocator, edited
		c.package_cache = &s.package_cache
		// Checkpoint images cover sources, syntax and diagnostics only in the semantic arena.
		c.sources.allocator, c.parsed_files.allocator = c.semantic_allocator, c.semantic_allocator
		c.diagnostics.allocator, c.held_diagnostics.allocator = c.semantic_allocator, c.semantic_allocator
	}
	// The compiler keeps its path; input_copy is freed on return.
	path := strings.clone(input_copy, c.semantic_allocator)
	s.analysis_owed = false
	if !register_project(c, path) { return false }
	checked := compile_program(c, path)
	if incremental && c.static_graph {
		remember_incremental_inputs(s, input_copy, documentation)
	}
	// A package discovery loaded is rechecked once it is prepared, which a missing
	// root or an import cycle stops short of; one checked with errors still counts.
	rechecked := make([dynamic]Package_Id, 0, len(c.packages), virtual.arena_allocator(&s.stats_arena))
	for index in 1 ..< len(c.packages) {
		if c.packages[index].scope != nil { append(&rechecked, Package_Id(index)) }
	}
	s.check_stats.rechecked_packages = rechecked[:]
	return finish_checked_bodies(s, defer_analysis) if checked || c.check_abandoned else finish_session_check(s)
}

@(private = "file")
finish_checked_bodies :: proc(s: ^Compilation_Session, defer_analysis: bool) -> bool {
	if s.compiler.check_abandoned {
		invalidate_session_snapshot(s)
		return false
	}
	s.analysis_owed = true
	if defer_analysis { return s.compiler.error_count == 0 }
	ok, _ := analyze_session(s)
	return ok
}

// Releases the checked program and what was cached of it, in the order their
// storage depends on. Configuration and overlays outlive it.
@(private = "file")
release_program :: proc(s: ^Compilation_Session) {
	destroy_package_cache(&s.package_cache)
	destroy_compilation(&s.compiler)
	virtual.arena_destroy(&s.scratch_arena)
}

@(private = "file")
finish_session_check :: proc(s: ^Compilation_Session) -> bool {
	c, documentation := &s.compiler, s.documentation
	if c.error_count > 0 { return false }
	entry_export := check_exports(c)
	s.documentable = c.error_count == 0
	if documentation && !(s.main_is_program && identifier_text(c, package_of(c, c.root_package).name) == "main") {
		return s.documentable
	}
	if c.build_mode == .Exe { validate_executable(c, c.root_package) }
	if c.build_mode == .Test { collect_tests(c, c.root_package) }
	if c.build_mode != .Obj { reject_entry_export(c, entry_export) }
	if c.error_count > 0 { return false }
	finalize_semantics(c)
	s.ready = c.error_count == 0
	return s.ready
}

// Each of `values`, and the slice holding them, in `allocator`.
@(private = "file")
clone_strings :: proc(values: []string, allocator: mem.Allocator) -> []string {
	out := make([]string, len(values), allocator)
	for entry, index in values {
		out[index] = strings.clone(entry, allocator)
	}
	return out
}

// Rejects an unchecked, failed or documentation session.
// ponytail: every call adds a module to the emission arena until the next check;
// resetting it per call would also free emission diagnostics living there.
emit_session_ir :: proc(s: ^Compilation_Session) -> (string, bool) {
	if !s.ready || s.compiler.error_count > 0 { return "", false }
	context.temp_allocator = virtual.arena_allocator(&s.scratch_arena)
	return emit_llvm_module(&s.compiler)
}

// A missing output path is the caller's mistake, rejected like an unchecked
// session: no diagnostic, so it cannot block later emission of the same check.
emit_session :: proc(s: ^Compilation_Session, opts: Emission_Options) -> int {
	if !s.ready || s.compiler.error_count > 0 || opts.output == "" { return 2 }
	context.temp_allocator = virtual.arena_allocator(&s.scratch_arena)
	return emit_package(&s.compiler, opts)
}

// Safe after a failed initialization/check and on an already destroyed session.
destroy_session :: proc(s: ^Compilation_Session) {
	context.allocator = s.allocator if s.initialized else context.allocator
	invalidate_session_snapshot(s)
	release_program(s)
	virtual.arena_destroy(&s.configuration_arena)
	virtual.arena_destroy(&s.stats_arena)
	for key, overlay in s.overlays {
		delete(key)
		delete_overlay(overlay)
	}
	delete(s.overlays)
	s^ = {}
}
