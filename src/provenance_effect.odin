// Ordered semantic fact operations. The flow walk selects checked inputs;
// saturation replays these operations without evaluating source operands.
package lokec

import "core:math/bits"
import "core:mem"
import "core:slice"
import "core:time"

Prov_Replay_Statistics :: struct {
	body_builds, replay_passes: int,
	// The blocks whose reaching loans were solved, and how often what left one was joined
	// into another for that.
	solved_blocks, block_joins: int,
	normalization_time, replay_time, materialization_time: time.Duration,
	peak_build_bytes: uint,
}

@(private)
add_replay_statistics :: proc(total: ^Prov_Replay_Statistics, part: Prov_Replay_Statistics) {
	total.body_builds += part.body_builds
	total.replay_passes += part.replay_passes
	total.solved_blocks += part.solved_blocks
	total.block_joins += part.block_joins
	total.normalization_time += part.normalization_time
	total.replay_time += part.replay_time
	total.materialization_time += part.materialization_time
	total.peak_build_bytes = max(total.peak_build_bytes, part.peak_build_bytes)
}

Prov_Effect_Declare :: struct { symbol: Symbol_Id, value: Value_Id, source: []Proj_Step, copies: bool }
Prov_Effect_Element :: struct { symbol: Symbol_Id, value: Value_Id, element: []Proj_Step, traversed: bool, next: Symbol_Id }
Prov_Effect_Case :: struct { symbol: Symbol_Id, value: Value_Id, variants: []int, slot: int }
Prov_Effect_Targets :: struct { storage: Storage_Id, value: Value_Id, path, source: []Proj_Step }
Prov_Effect_Call :: struct { value: Value_Id, kind: enum { Result, Write, Invalidate } }
Prov_Effect_Store :: struct { destination, value: Value_Id, element: bool }
Prov_Effect_Copy_In :: struct { destination, value: Value_Id, at, source: []Proj_Step, allocated_by: Maybe(Symbol_Id) }
Prov_Effect_Insert :: struct { into, value: Value_Id, element: []Proj_Step, spread: bool }
Prov_Effect_Permute :: struct { receiver: Value_Id }
Prov_Effect_Define :: struct { storage: Storage_Id, path: []Proj_Step, value: Value_Id, source: []Proj_Step, copies: bool, allocated_by: Symbol_Id }
Prov_Effect_Merge_Value :: struct { symbol: Symbol_Id, value: Value_Id, source: []Proj_Step, storage, provider: bool }
Prov_Effect_Move_Provider :: struct { symbol: Symbol_Id, value: Value_Id, path: []Proj_Step }
Prov_Effect_Forget_Binding :: struct { symbol: Symbol_Id }
Prov_Effect_Borrow_Owner :: struct { value: Value_Id }
Prov_Fact_Operation :: union {
	Prov_Effect_Declare, Prov_Effect_Element, Prov_Effect_Case,
	Prov_Effect_Targets, Prov_Effect_Call, Prov_Effect_Store,
	Prov_Effect_Copy_In, Prov_Effect_Insert, Prov_Effect_Permute, Prov_Effect_Define,
	Prov_Effect_Merge_Value, Prov_Effect_Move_Provider,
	Prov_Effect_Forget_Binding, Prov_Effect_Borrow_Owner,
}

Prov_Effect_Site :: struct {
	operation: Prov_Fact_Operation,
	using at: Prov_Site,
}

Prov_Effect_Program :: struct {
	operations: [dynamic]Prov_Effect_Site,
	events: [dynamic]Prov_Event_Site,
	root_regions: [dynamic]Prov_Root_Region,
	sequence: int,
	// Materialized owner views already recorded by a query.
	borrowed_owners: map[Value_Id]bool,
	input: ^Prov_Input,
	// The walk's graph, whose topology every round takes (`prov_fact_graph`).
	construction: ^Flow_Graph,
	replays: int,
}

// design.md "Allocator regions and region provenance": saturate flow-insensitive
// facts before producing the graph consumed by the borrow and region solvers.
// `walk_only` stops after the construction walk, for a caller that reads only
// what the walk itself records (`collect_body_effects`).
build_provenance_replay :: proc(k: ^Checker, literal: ^Expr_Proc, mode: Flow_Mode, walk_only := false, lent := Lent_Round{}) -> (^Flow_Graph, ^Prov_Effect_Program) {
	stats := &k.c.provenance_stats
	stats.body_builds += 1
	allocator := k.c.analysis_allocator
	started := time.tick_now()
	initial_bytes := scratch_arena_used(&k.c.analysis_arena)
	program := new_bound(Prov_Effect_Program, allocator)
	reported := len(k.c.diagnostics)
	initial := build_flow_pass(k, literal, allocator, mode, program, lent)
	initial.effect_program = nil
	program.input, program.construction = initial.input, initial
	// A caller asking for the walk alone reads no fact, so none is weighed.
	weight := walk_only ? 0 : prov_fact_weight(&initial.facts)
	if weight == 0 {
		// The walk recorded no carried fact, so replay could change nothing: this
		// graph is final.
		stats.normalization_time += time.tick_since(started)
		stats.peak_build_bytes = max(stats.peak_build_bytes, scratch_arena_used(&k.c.analysis_arena) - initial_bytes)
		return initial, program
	}
	prov_freeze_input(initial)
	// What a recorded event reported from unsettled facts is reported again
	// once they settle; the rest of the construction diagnostics stand.
	prov_drop_event_diagnostics(k.c, program, reported)
	stats.normalization_time += time.tick_since(started)
	replay_started := time.tick_now()
	// Bodies are not replayed within one another, so one pair of arenas serves
	// every body.
	carry_arena, replay_arena := &k.c.replay_carry_arena, &k.c.replay_round_arena
	defer scratch_arena_reset(carry_arena)
	carry := prov_carry_facts(initial, scratch_allocator(carry_arena))
	seeded := weight
	for {
		graph := prov_fact_graph(k, literal, mode, program, scratch_allocator(replay_arena))
		prov_seed_regions(graph, carry)
		replayed_diagnostics := len(k.c.diagnostics)
		prov_replay_fact_operations(graph, program)
		assert(len(k.c.diagnostics) == replayed_diagnostics, "fact replay reported a diagnostic")
		current_weight := prov_fact_weight(&graph.facts)
		// Facts only grow from what seeded them, which is what makes an equal
		// weight a fixed point and bounds the passes.
		assert(current_weight >= seeded, "fact replay shrank the facts that seeded it")
		settled := current_weight == seeded
		if !settled {
			scratch_arena_reset(carry_arena)
			carry = prov_carry_facts(graph, scratch_allocator(carry_arena))
		}
		stats.peak_build_bytes = max(stats.peak_build_bytes,
		                             scratch_arena_used(&k.c.analysis_arena) - initial_bytes + scratch_arena_used(carry_arena) + scratch_arena_used(replay_arena))
		scratch_arena_reset(replay_arena)
		if settled { break }
		seeded = current_weight
	}
	stats.replay_passes += program.replays
	stats.replay_time += time.tick_since(replay_started)
	// Only fact-dependent events change once the facts settle; they are
	// materialized again, interleaved with one more replay.
	materialization_started := time.tick_now()
	final := prov_fact_graph(k, literal, mode, program, allocator)
	prov_seed_regions(final, carry)
	prov_materialize_events(initial, final, program)
	prov_seed_regions(initial, carry)
	stats.materialization_time += time.tick_since(materialization_started)
	stats.peak_build_bytes = max(stats.peak_build_bytes, scratch_arena_used(&k.c.analysis_arena) - initial_bytes + scratch_arena_used(carry_arena))
	return initial, program
}

// Describe every value: no later fact round may add values, storage, or checked
// call descriptions. A later round can follow another branch of a query; the
// operands it reaches are in the values' forms and transfers, interned with them.
@(private = "file")
prov_freeze_input :: proc(graph: ^Flow_Graph) {
	for index := 1; index < len(graph.input.values); index += 1 {
		_ = prov_value_transfer(graph, Value_Id(index))
	}
}

// Starts a pass from carried facts, copied so this pass's merges leave them
// alone and the round that produced them can be reclaimed.
@(private)
prov_seed_regions :: proc(graph: ^Flow_Graph, seed: ^Prov_Facts) {
	for id, set in seed.region_of {
		prov_merge_region_of(graph, id, set, written = false)
	}
	for id in seed.restored {
		graph.restored[id] = true
	}
	for id, set in seed.provider_parents {
		prov_merge_parent(graph, id, set)
	}
	for id in seed.lent_locals {
		graph.lent_locals[id] = true
	}
	for id, aliases in seed.written_aliases {
		// A list `prov_add_written_alias` built is merged and cut to depth already,
		// so a round's fresh graph takes it whole; the construction graph, seeded
		// last, has aliases of its own to merge with.
		if id not_in graph.written_aliases {
			graph.written_aliases[id] = prov_clone_written_aliases(aliases[:], graph.alloc)
			continue
		}
		for alias in aliases {
			prov_add_written_alias(graph, id, alias)
		}
	}
	clear(&graph.region_index) // the lists replaced here are not those it knows
	for id, content in seed.region_content {
		graph.region_content[id] = prov_clone_region_contents(content[:], graph.alloc)
	}
	for id, merged in seed.merged_regions {
		prov_note_merged_region(graph, id, merged.region, merged.precision)
	}
}

// A round's facts alone, deep-copied into `allocator` to seed the next round
// after this one's graph is reclaimed.
@(private)
prov_carry_facts :: proc(graph: ^Flow_Graph, allocator: mem.Allocator) -> ^Prov_Facts {
	carry := new_bound(Prov_Facts, allocator)
	prov_copy_map(&carry.region_of, graph.region_of)
	prov_copy_map(&carry.provider_parents, graph.provider_parents)
	prov_copy_map(&carry.lent_locals, graph.lent_locals)
	prov_copy_map(&carry.restored, graph.restored)
	prov_copy_map(&carry.merged_regions, graph.merged_regions)
	reserve(&carry.written_aliases, len(graph.written_aliases))
	for id, aliases in graph.written_aliases {
		carry.written_aliases[id] = prov_clone_written_aliases(aliases[:], allocator)
	}
	reserve(&carry.region_content, len(graph.region_content))
	for id, content in graph.region_content {
		carry.region_content[id] = prov_clone_region_contents(content[:], allocator)
	}
	return carry
}

// How many facts a round holds. They only grow, so a round that ends with as
// many as it was seeded with read every one at its final value.
@(private)
prov_fact_weight :: proc(facts: ^Prov_Facts) -> int {
	weight := 0
	for _, set in facts.region_of {
		weight += region_weight(set)
	}
	for _, set in facts.provider_parents {
		weight += region_weight(set)
	}
	for _, content in facts.region_content {
		for entry in content {
			weight += 1 + region_weight(entry.region)
		}
	}
	// An alias read at a load below a parameter is a fact of its own, which a replay
	// that only sets `loaded` grows by, and so is one found without a budget. An
	// alias loses its budget whole: `.Depth` is the one reason any is given
	// (`prov_load_aliases_below`), so a merge that clears it leaves none. A
	// second reason would need each cleared one counted.
	for _, aliases in facts.written_aliases {
		weight += len(aliases)
		for alias in aliases {
			weight += int(alias.loaded) + int(alias.precision == {})
		}
	}
	for _, merged in facts.merged_regions {
		weight += 1 + region_weight(merged.region) + card(merged.precision)
	}
	return weight + len(facts.lent_locals) + len(facts.restored)
}

@(private = "file")
param_reads_weight :: proc(reads: Param_Reads) -> int {
	return int(bits.count_ones(reads.handles)) + int(bits.count_ones(reads.owners)) + int(bits.count_ones(reads.viewed))
}

@(private = "file")
region_weight :: proc(set: Region_Set) -> int {
	return int(bits.count_ones(set.locals)) + int(bits.count_ones(set.params)) + int(bits.count_ones(set.loaded)) +
		param_reads_weight(set.named) + param_reads_weight(set.below) +
		int(set.default) + int(set.unknown) + int(set.crowded) + int(set.crowded_params)
}

@(private = "file")
prov_copy_map :: proc(into: ^$M/map[$K]$V, from: M) {
	reserve(into, len(from))
	for key, value in from { into[key] = value }
}

// A replay round starts from the ordinary constructor, so every map grows in its
// arena, and takes the body's topology: its storage roots, provider tokens,
// user-operator calls, and block count. A query there may still number a
// temporary provider the walk never named, so the round has its own copy of all
// but the operator calls, which it only reads (`prov_operator_call`). The caller
// seeds its facts; its loan and lifecycle buffers stay empty.
@(private)
prov_fact_graph :: proc(k: ^Checker, literal: ^Expr_Proc, mode: Flow_Mode, program: ^Prov_Effect_Program, allocator: mem.Allocator) -> ^Flow_Graph {
	graph := new_flow_graph(k, literal, allocator, mode, normalized_input = program.input)
	graph.replaying_facts = true
	construction := program.construction
	append(&graph.roots, ..construction.roots[:])
	prov_copy_map(&graph.root_by_symbol, construction.root_by_symbol)
	prov_copy_map(&graph.root_by_storage, construction.root_by_storage)
	prov_copy_map(&graph.provider_bits, construction.provider_bits)
	append(&graph.provider_symbols, ..construction.provider_symbols[:])
	prov_copy_map(&graph.provider_paths, construction.provider_paths)
	prov_copy_map(&graph.temp_provider_bits, construction.temp_provider_bits)
	graph.operator_calls = construction.operator_calls
	for len(graph.blocks) < len(construction.blocks) { _ = new_flow_block(graph) }
	return graph
}

// One high-level operation owns the nested fact writes it performs. Recording
// both would freeze intermediate results and replay the same write twice.
prov_effect_active :: #force_inline proc(graph: ^Flow_Graph) -> bool {
	return graph.effect_program != nil && graph.effect_depth == 0
}

prov_effect_symbol_relevant :: proc(graph: ^Flow_Graph, id: Symbol_Id) -> bool {
	sym := symbol_of(graph.k.c, id)
	return sym != nil && prov_type_has_region(graph.k.c, sym.type)
}

// The record helpers below run only while prov_effect_active holds.
prov_effect_begin :: proc(graph: ^Flow_Graph, operation: Prov_Fact_Operation) {
	program := graph.effect_program
	at := prov_site_here(graph)
	program.sequence += 1
	at.sequence = program.sequence
	append(&program.operations, Prov_Effect_Site{operation, at})
	graph.effect_depth += 1
}

prov_effect_end :: proc(graph: ^Flow_Graph, recorded: bool) {
	if !recorded { return }
	graph.effect_depth -= 1
	site := &graph.effect_program.operations[len(graph.effect_program.operations) - 1]
	assert(site.block == graph.current, "a fact operation changed blocks")
	site.count = prov_next_event(graph) - site.first
}

// Records `operation` as the fact operation the calling procedure performs, when
// `recorded`, until that procedure's scope ends. Build it with `prov_effect_copy`,
// which copies nothing while no operation is being recorded.
@(deferred_out = prov_effect_end)
prov_effect_scope :: proc(graph: ^Flow_Graph, recorded: bool, operation: Prov_Fact_Operation) -> (^Flow_Graph, bool) {
	if recorded { prov_effect_begin(graph, operation) }
	return graph, recorded
}

prov_effect_copy :: proc(graph: ^Flow_Graph, items: $S/[]$T) -> S {
	return slice.clone(items, graph.alloc) if prov_effect_active(graph) else nil
}

prov_replay_fact_operations :: proc(graph: ^Flow_Graph, program: ^Prov_Effect_Program) {
	for site in program.operations {
		graph.current, graph.expansion = site.block, site.expansion
		prov_replay_fact_operation(graph, site.operation)
	}
	program.replays += 1
}

// compiler-architecture.md "Normalized provenance input": replay reads recorded values.
@(private)
prov_replay_fact_operation :: proc(graph: ^Flow_Graph, op: Prov_Fact_Operation) {
	switch operation in op {
	case Prov_Effect_Declare:
		prov_declare_region(graph, operation.symbol, symbol_of(graph.k.c, operation.symbol), operation.value, operation.source, operation.copies)
	case Prov_Effect_Element:
		prov_bind_element_region(graph, operation.symbol, operation.value, operation.element, operation.traversed, operation.next)
	case Prov_Effect_Case:
		prov_bind_case_region(graph, operation.symbol, operation.value, operation.variants, operation.slot)
	case Prov_Effect_Targets:
		prov_note_alias_source(graph, operation.storage, operation.value, operation.path, operation.source)
	case Prov_Effect_Call:
		call := prov_value(graph, operation.value).form.(Prov_Form_Call).call
		switch operation.kind {
		case .Result:
			graph.call_results[call] = prov_call_result_regions(graph, operation.value, prov_value(graph, operation.value).type)
		case .Write: prov_call_written_regions(graph, operation.value)
		case .Invalidate: prov_call_written_aliases(graph, operation.value)
		}
	case Prov_Effect_Store:
		prov_store_region(graph, operation.destination, operation.value, operation.element)
	case Prov_Effect_Copy_In:
		prov_store_copied_region(graph, operation.destination, operation.value, operation.at, operation.source, operation.allocated_by)
	case Prov_Effect_Insert:
		prov_note_inserted_alias(graph, operation.into, operation.value, operation.element, operation.spread)
	case Prov_Effect_Permute:
		prov_store_permuted_region(graph, operation.receiver)
	case Prov_Effect_Define:
		root := prov_root_for_storage(graph, operation.storage)
		prov_define_value_regions(graph, root, operation.path, operation.value, operation.source, operation.copies, operation.allocated_by)
	case Prov_Effect_Merge_Value:
		prov_merge_value_region(graph, operation.symbol, operation.value, operation.source, operation.storage, operation.provider)
	case Prov_Effect_Move_Provider:
		prov_merge_moved_providers(graph, operation.symbol, operation.value, operation.path)
	case Prov_Effect_Forget_Binding:
		prov_forget_region_binding(graph, operation.symbol)
	case Prov_Effect_Borrow_Owner:
		prov_note_borrowed_owner(graph, operation.value)
	case:
		unreachable()
	}
}
