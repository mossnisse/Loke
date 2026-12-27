package lokec

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// compiler-architecture.md "Passes over the bodies": enough bodies for several
// threads, each with one error only an analysis finds, are reported once each and in
// the program's order. Half are reported from their summary's solve, and half, which
// have no summary, from the pass that diagnoses.
@(test)
a_pass_over_many_bodies_reports_in_program_order :: proc(t: ^testing.T) {
	BODIES :: 600
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena) // a session's, which locks
	context.temp_allocator = context.allocator
	source := strings.builder_make()
	defer strings.builder_destroy(&source)
	strings.write_string(&source, "package main;\nshared_count: int;\nmain :: proc() {}\n")
	for index in 0 ..< BODIES {
		if index % 2 == 0 {
			fmt.sbprintfln(&source, "p%d :: proc() -> inout int {{ local := [4]int{{1, 2, 3, 4}}; return inout local[0]; }}", index)
		} else {
			fmt.sbprintfln(&source, "p%d :: proc() {{ xs: [dynamic]int = {{1}}; first := &xs[0]; xs.clear(); shared_count += first^; }}", index)
		}
	}
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, strings.to_string(source))
	if !testing.expectf(t, p.c.error_count == 0, "checking failed: %v", p.c.diagnostics[:]) {
		return
	}
	k := Checker{c = &p.c}
	testing.expect(t, analyze_program_provenance(&k))
	testing.expect_value(t, p.c.error_count, BODIES)
	if !testing.expect_value(t, len(p.c.diagnostics), BODIES) {
		return
	}
	for d, index in p.c.diagnostics {
		if index > 0 && !testing.expect(t, p.c.diagnostics[index - 1].span.lo < d.span.lo, "the reports are out of order") {
			return
		}
	}
}

// Each index is taken once, by a thread whose list of diagnostics and arenas are its
// own, and an abandoned pass stops them all. The runner's own temporary allocator
// takes no lock, so with it the pass starts no thread.
@(test)
a_body_pass_takes_each_index_once :: proc(t: ^testing.T) {
	COUNT :: 5000
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, "package main;\nmain :: proc() {}\n")
	k := Checker{c = &p.c}
	Data :: struct {
		c:      ^Compiler,
		taken:  [COUNT]int,
		copies: int,
		shared: bool,
		began:  time.Tick,
	}
	data := new(Data)
	data.c = &p.c
	work :: proc(k: ^Checker, data: ^Data, index: int, results: mem.Allocator) {
		sync.atomic_add(&data.taken[index], 1)
		if k.c != data.c {
			sync.atomic_add(&data.copies, 1)
			assert(k.c.analysis_allocator.data == &k.c.analysis_arena, "a thread's scratch is another's")
		} else if data.shared {
			// Leaves some for the others, however late they start.
			for sync.atomic_load(&data.copies) == 0 && time.tick_since(data.began) < 10 * time.Second {
				time.sleep(time.Millisecond)
			}
		}
	}
	testing.expect(t, run_body_pass(&k, COUNT, data, work))
	testing.expect_value(t, data.copies, 0)
	context.temp_allocator = context.allocator
	data.began = time.tick_now()
	data.shared = os.get_processor_core_count() > 1 && LOKE_ANALYSIS_THREADS != 1
	testing.expect(t, run_body_pass(&k, COUNT, data, work))
	testing.expect_value(t, data.copies > 0, data.shared)
	for taken in data.taken {
		if !testing.expect_value(t, taken, 2) {
			break
		}
	}
	p.c.analysis_poll = proc(data: rawptr) -> bool { return true }
	testing.expect(t, !run_body_pass(&k, COUNT, data, work), "an abandoned pass says it finished")
}
