// A whole-program pass over the checked bodies that looks at each by itself, taken
// by several threads at once (compiler-architecture.md "Passes over the bodies").
package lokec

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:thread"

// Exactly this many threads for every pass, however few its bodies, so a test runs
// what only a large program does; 0 takes them by the work and the machine.
LOKE_ANALYSIS_THREADS :: #config(LOKE_ANALYSIS_THREADS, 0)

// A thread is worth starting for this many bodies, and more than these no longer
// repay the caches each fills for itself.
@(private = "file")
BODIES_PER_THREAD :: 100
@(private = "file")
MAX_THREADS :: 8

// `analyze(k, data, index, results)` for each index below `count`, on this thread and
// on others. False when `analysis_poll`, which only this thread asks, abandoned it.
//
// The checked program is read and never changed while a pass runs, and each thread
// reads it through a `Compiler` of its own: a copy, with its own caches of what is
// asked about types, diagnostics, and scratch arenas. So `analyze` may use all of
// `k` that a body's graph needs, its temporary storage is released after each body,
// and what it finds goes into `data`, by index and in storage of `results`, the
// caller's temporary allocator, for the caller to take up in order. What it reports it must
// take out of the list likewise (`take_diagnostics`).
run_body_pass :: proc(k: ^Checker, count: int, data: ^$T, analyze: proc(k: ^Checker, data: ^T, index: int, results: mem.Allocator)) -> (finished: bool) {
	pass := Body_Pass {
		c       = k.c,
		count   = count,
		data    = data,
		results = context.temp_allocator,
		analyze = auto_cast analyze,
	}
	return take_body_pass(k, &pass)
}

@(private = "file")
Body_Pass :: struct {
	c:       ^Compiler,
	count:   int,
	data:    rawptr,
	analyze: proc(k: ^Checker, data: rawptr, index: int, results: mem.Allocator),
	results: mem.Allocator,
	next:    int, // the first index no thread has taken
	stopped: bool,
	copied:  sync.Wait_Group, // the threads still copying the caches of `c`
}

// Each further thread's own view of the program.
@(private = "file")
Pass_Worker :: struct {
	pass:   ^Body_Pass,
	c:      Compiler,
	thread: ^thread.Thread,
}

@(private = "file")
take_body_pass :: proc(k: ^Checker, pass: ^Body_Pass) -> bool {
	c := k.c
	// The one answer kept in a type itself. Every type of a checked program has one.
	for index in 1 ..< len(c.types) {
		_ = size_is_finite(c, Type_Id(index))
	}
	before := c^
	workers := make([]Pass_Worker, pass_threads(c, pass.count) - 1)
	defer delete(workers)
	started := 0
	for &worker in workers {
		worker = {pass = pass, c = c^, thread = thread.create(run_pass_worker)}
		if worker.thread == nil {
			break // the machine has none to spare, and those it gave take it all
		}
		worker.thread.data = &worker
		worker.thread.init_context = context
		sync.wait_group_add(&pass.copied, 1)
		started += 1
	}
	for worker in workers[:started] {
		thread.start(worker.thread)
	}
	// This thread's own work fills the caches the others copy.
	sync.wait_group_wait(&pass.copied)
	take_bodies(k, pass, polled = true)
	for &worker in workers[:started] {
		thread.destroy(worker.thread)
		assert_program_unchanged(&worker.c, &before)
		add_replay_statistics(&c.provenance_stats, worker.c.provenance_stats)
	}
	// One thread may add to the program, if only by what others would then disagree on.
	if started > 0 || LOKE_RECHECK_PROVENANCE {
		assert_program_unchanged(c, &before)
	}
	return !pass.stopped
}

// Fails when a pass that read the program through `c` added to a table or list of
// it, by interning a type for one, since `before`. What each thread keeps for itself
// is left out.
@(private = "file")
assert_program_unchanged :: proc(c, before: ^Compiler) {
	view := c^
	view.type_caches, view.effect_caches = before.type_caches, before.effect_caches
	view.diagnostics, view.error_count = before.diagnostics, before.error_count
	view.last_noted_diagnostic, view.instantiation_stack = before.last_noted_diagnostic, before.instantiation_stack
	view.semantic_arena, view.provenance_stats = before.semantic_arena, before.provenance_stats
	view.analysis_arena, view.analysis_allocator = before.analysis_arena, before.analysis_allocator
	view.replay_carry_arena, view.replay_round_arena = before.replay_carry_arena, before.replay_round_arena
	info := runtime.type_info_base(type_info_of(Compiler)).variant.(runtime.Type_Info_Struct)
	for offset, index in info.offsets[:info.field_count] {
		now, then := rawptr(uintptr(&view) + offset), rawptr(uintptr(before) + offset)
		if mem.compare_ptrs(now, then, info.types[index].size) != 0 {
			fmt.panicf("analyzing a body changed the checked program: `Compiler.%s`", info.names[index])
		}
	}
}

// Whether each allocator the threads of a pass share takes a lock. One that is not
// known to, as Odin's default temporary allocator does not, keeps the pass on one
// thread, so no caller can race by its choice of allocator.
@(private = "file")
allocators_take_locks :: proc(c: ^Compiler) -> bool {
	for allocator in ([]mem.Allocator{context.allocator, context.temp_allocator, c.semantic_allocator, diagnostic_allocator(c)}) {
		switch allocator.procedure {
		case virtual.arena_allocator_proc, mem.tracking_allocator_proc, os.heap_allocator_proc, runtime.heap_allocator_proc:
		case:
			return false
		}
	}
	return true
}

@(private = "file")
pass_threads :: proc(c: ^Compiler, count: int) -> int {
	if !allocators_take_locks(c) {
		return 1
	}
	if LOKE_ANALYSIS_THREADS > 0 {
		return LOKE_ANALYSIS_THREADS
	}
	return clamp(count / BODIES_PER_THREAD, 1, min(os.get_processor_core_count(), MAX_THREADS))
}

@(private = "file")
run_pass_worker :: proc(t: ^thread.Thread) {
	worker := (^Pass_Worker)(t.data)
	c := &worker.c
	copy_caches(&c.type_caches, c.semantic_allocator)
	copy_caches(&c.effect_caches, c.semantic_allocator)
	sync.wait_group_done(&worker.pass.copied)

	allocator := diagnostic_allocator(c)
	c.diagnostics = make([dynamic]Diagnostic, allocator)
	c.error_count = 0
	c.instantiation_stack = make([dynamic]Instantiation_Frame, c.semantic_allocator)
	c.provenance_stats = {}
	init_analysis_arenas(c)
	defer destroy_analysis_arenas(c)
	k := Checker{c = c}
	take_bodies(&k, worker.pass, polled = false)
	assert(len(c.diagnostics) == 0, "a pass over the bodies left a diagnostic on its thread")
	delete(c.diagnostics)
}

@(private = "file")
take_bodies :: proc(k: ^Checker, pass: ^Body_Pass, polled: bool) {
	temporary: Scratch_Arena
	if err := scratch_arena_init(&temporary, SCRATCH_ARENA_RESERVE); err != nil {
		panic("cannot reserve a body pass's temporary arena")
	}
	defer scratch_arena_destroy(&temporary)
	for !sync.atomic_load(&pass.stopped) {
		if polled && analysis_abandoned(k.c) {
			sync.atomic_store(&pass.stopped, true)
			return
		}
		index := sync.atomic_add(&pass.next, 1)
		if index >= pass.count {
			return
		}
		context.temp_allocator = scratch_allocator(&temporary)
		pass.analyze(k, pass.data, index, pass.results)
		scratch_arena_reset(&temporary)
	}
}

// Replaces each map in `caches`, a record of them or one alone, with a copy that
// grows by itself, and each list, which only a query going on fills, with an empty
// one. What an entry points to is shared, as it is written before the entry is and
// never again.
@(private = "file")
copy_caches :: proc(caches: ^$T, allocator: mem.Allocator) {
	copy_cache(caches, type_info_of(T), allocator)
}

@(private = "file")
copy_cache :: proc(data: rawptr, info: ^runtime.Type_Info, allocator: mem.Allocator) {
	#partial switch v in runtime.type_info_base(info).variant {
	case runtime.Type_Info_Map:
		shared := (^runtime.Raw_Map)(data)
		if shared.len == 0 {
			shared^ = {allocator = allocator}
			return
		}
		// Where an entry lies depends on the map's address, so its bytes are not copied.
		own, err := runtime.map_alloc_dynamic(v.map_info, runtime.map_log2_cap(shared^), allocator)
		assert(err == nil, "cannot copy the caches of a body pass")
		runtime.map_rehash_dynamic(shared^, &own, v.map_info)
		own.len = shared.len
		shared^ = own
	case runtime.Type_Info_Dynamic_Array:
		assert((^runtime.Raw_Dynamic_Array)(data).len == 0, "a body pass began inside a query of a type")
		(^runtime.Raw_Dynamic_Array)(data)^ = {allocator = allocator}
	case runtime.Type_Info_Struct:
		for index in 0 ..< int(v.field_count) {
			copy_cache(rawptr(uintptr(data) + v.offsets[index]), v.types[index], allocator)
		}
	}
}
