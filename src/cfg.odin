// A disposable per-procedure control-flow view over the annotated AST, rebuilt
// per concrete body instance. A local goes live at a completed initialization,
// dies at `move`/`drop`, and must be live at a use; a managed one is also
// cleaned up, innermost first, wherever control leaves its scope. Provenance
// events are built in cfg_provenance.odin and the provenance_*.odin files.
package lokec

import "core:mem"
import "core:slice"

Block_Id :: distinct int

// One walk, three jobs. Only Lifecycle reports; the provenance modes rebuild the
// same topology without repeating its diagnostics or annotations. The two
// provenance modes build one graph, but for a body that receives a callback,
// which a summary leaves to its callers to name (`call_summary_targets`), and
// for what crosses to another thread or runs beside a task, which only a
// diagnosing walk checks. A summary walk marks each (`Prov_State.summary_only`).
Flow_Mode :: enum u8 {
	Lifecycle,
	Prov_Summary,
	Prov_Diagnose,
	// As `Prov_Diagnose`, of a body that may reach one mutable carrier through two of its
	// parameters and globals (`check_lent_twice`).
	Prov_Lent_Twice,
	// Whether what one global holds of another's storage lasts (`check_standing_borrows`).
	Prov_Standing,
}

Flow_Event_Kind :: enum {
	Init,
	// Like `Init`, but the state before it decides whether the old value drops.
	Assign,
	Kill,
	Use,
	Cleanup,
	// A region reset, where the provenance pass later asks which owners were
	// dead (design.md "Allocators": a dropped owner no longer blocks a reset).
	Reset_Point,
	// Like `Init`, from a task's result: the local must hold no value yet
	// (design.md "Spawn statements").
	Spawn_Result,
	// A declaration without a value: the local starts dead, also on a loop's
	// next iteration, which reaches it holding the last one's value.
	Declare,
	// A statement that may panic starts: the unwind drops what is live here, so
	// a local no normal exit drops may still need its cleanup (design.md "What
	// the unwind runs, and what it does not").
	Panic_Point,
}

Flow_Event :: struct {
	kind:          Flow_Event_Kind,
	slot:          int,
	span:          Span,
	name:          string,
	assign:        ^Stmt_Assign,
	target:        int,
	// `Reset_Point`: where it is, and the resetting call, if it is one.
	reset:         Reset_Key,
	call:          ^Expr_Call,
	// The attempted operation, for diagnostics.
	verb:          string,
	// `Kill`: by a `return` that takes the local into its result, though no `move` is
	// written (design.md "Returned constructions").
	returned:      bool,
	// `Cleanup`: run by a panic's unwind, not by the end of the local's own scope.
	unwinding:     bool,
}

// A point where a region may end, named alike by the lifecycle walk, which
// records who is dead there, and the provenance walk, which reads it. `node` is
// the resetting call, the `drop`, `move`, `exchange`, or assignment, or the
// jump whose cleanups end `symbol`'s region; nil where its scope ends. A
// deferred statement is walked once per exit, so `expansion` names the walk,
// and a `return`'s unwind apart from the return itself.
Reset_Key :: struct {
	body:      ^Expr_Proc,
	node:      rawptr,
	symbol:    Symbol_Id,
	expansion: Defer_Expansion,
}

@(private)
reset_key :: proc(graph: ^Flow_Graph, node: rawptr, symbol := INVALID_SYMBOL) -> Reset_Key {
	return Reset_Key{graph.literal, node, symbol, graph.expansion}
}

// One walk of a `defer` body: the deferred statement and the exit running it,
// nil at its scope's end. `unwinding` is set from the start of a panic's unwind
// path, whose cleanups may name the same exit, with no `defer` being walked yet.
Defer_Expansion :: struct {
	deferred:  ^Stmt_Defer,
	exit:      rawptr,
	unwinding: bool,
}

// Whether the key's symbol is dead, and where a region ends, the owners live at
// one reset point. Lifecycle registers every point it walks and solves the
// reachable ones, so the provenance walk tells an unreachable point from one the
// walks keyed differently, a compiler bug.
Reset_Liveness :: struct {
	dead:    bool,
	owners:  []Symbol_Id,
	reached: bool,
}

Flow_Block :: struct {
	events: [dynamic]Flow_Event,
	preds:  [dynamic]Block_Id,
	succs:  [dynamic]Block_Id,
	// Some path from the procedure's entry gets here. Where every branch leaves,
	// none gets to the block their paths would meet in.
	reached: bool,
	// Filled by `src/lifecycle.odin`'s solver.
	entry_state: []Path_States,
	exit_state:  []Path_States,
	visited:     bool,
	// On a panic's unwind path: the lifecycle pass records liveness there but
	// checks only what deferred statements read, and counts only the cleanups of
	// what those statements declare themselves (`Flow_Event.unwinding`).
	unwind:      bool,
	unwind_at:   Span,
	// The unwind path of a local's `drop` hook starts here, and is taken only
	// where the local, by its tracked slot, is live to drop.
	dropping:    Maybe(int),

	// Provenance modes, solved by `src/borrow.odin`. Each table is the solver's flat
	// one at this block's entry or exit, kept in pages shared with its neighbors
	// (`src/borrow_tables.odin`). Reaching loans are per slot a handle of a row of
	// `Prov_Solve.reach_rows`.
	prov:            [dynamic]Prov_Event,
	reach_entry:     [][]u32,
	reach_exit:      [][]u32,
	precision_entry: [][]Precision_Loss,
	precision_exit:  [][]Precision_Loss,
	ended_entry:     [][]bool,
	ended_exit:      [][]bool,
	// Per slot, a handle of what it holds of the reborrows (`solve_links_held`).
	links_entry:     [][]u32,
	links_exit:      [][]u32,
	// Per slot, a handle of what carriers it was loaded below (`Loaded_Below`).
	below_entry:     [][]u32,
	below_exit:      [][]u32,
	live_entry:      [][]Slot_Use,
	live_exit:       [][]Slot_Use,
	use_entry:       [][]Span,
	use_exit:        [][]Span,
	prov_visited:    bool,
	// A walk took what reaches this block's end, or what its last definition
	// left, so a new predecessor or definition invalidates that
	// (`prov_reach_invalidate`).
	reach_known:     bool,
}

Flow_Cleanup_Kind :: enum {
	Local,
	Defer,
	// A `move` parameter, whose drop at the end of the body may use what it borrows.
	Move_Parameter,
	// A provenance root whose storage ends with its scope.
	Prov_Root,
}

// Locals and defers share one cleanup order: a deferred read is valid only if
// every local it names is still live where it runs.
Flow_Cleanup :: struct {
	kind:      Flow_Cleanup_Kind,
	slot:      int,
	deferred:  ^Stmt_Defer,
	root:      Root_Id,
	parameter: Symbol_Id,
	span:      Span,
	// How many of `temp_roots` outlive this registration, as those of the header
	// its block is under do. An exit ends the rest before running it.
	temps:     int,
}

Tracked_Local :: struct {
	symbol:        Symbol_Id,
	// A `move` parameter arrives owned.
	live_on_entry: bool,
	// `x: T = ---`: followed, but a use is reported only where a `move`, a
	// `drop`, or a cleanup may have ended it (design.md "Built-in values").
	unchecked:     bool,
	// Filled while reporting: which states reach a cleanup, and whether an
	// assignment sees it live on one path and dead on another.
	live_exit:          bool,
	dead_exit:          bool,
	conditional_assign: bool,
	// Whether a statement that may panic finds it live, or an unwind leaves it so.
	live_at_panic:      bool,
	// A use before any value was given has been reported, which stands for the rest.
	unwritten_reported: bool,
}

// A call that leaves an argument to `parameter`'s default.
Default_Use :: struct {
	call:      Span,
	parameter: Symbol_Id,
}

Flow_Graph :: struct {
	blocks:    [dynamic]^Flow_Block,
	tracked:   [dynamic]Tracked_Local,
	by_symbol: map[Symbol_Id]int,
	alloc:     mem.Allocator,
	mode:      Flow_Mode,
	effect_program: ^Prov_Effect_Program,
	effect_depth: int,
	replaying_facts: bool,

	// Nil in lifecycle mode, so a lifecycle walk cannot read what only the
	// provenance walks build.
	using prov: ^Prov_State,
	// Walk state both modes keep.
	// Temporaries ending with the current statement (design.md "Temporaries and
	// procedure boundaries"); alternative branches keep theirs apart.
	temp_roots:     [dynamic]Root_Id,
	// Owned operands held while later operands are evaluated. A moved argument
	// leaves the set on entry to the callee, and an exit drops the rest before
	// the cleanups it runs, keeping what the returned value depends on.
	held_owners:    [dynamic]Expr,
	// How many of `temp_roots` were made before the statement being walked, or by
	// the header of the one whose bindings are being made: `Flow_Cleanup.temps`.
	statement_temps: int,
	// The destinations of the assignment being walked whose subscripts were
	// walked when they were prepared (`prov_walk_subscripts`): a compound
	// assignment's, before its right operand, and each of a multiple
	// assignment's, before the first write.
	prepared:       []^Expr_Base,
	// The call whose `inout` result a compound assignment's destination is, or
	// is part of, made when the destination was prepared
	// (`prov_prepare_inout_result`): `prov_call` does not make it again.
	prepared_call:  ^Expr_Call,
	// The call the `spawn` being walked starts. It runs on the worker, so one that
	// diverges does not end this path.
	spawned:        ^Expr_Call,
	// The innermost union argument expansion being walked (design.md "Union argument
	// expansion").
	dispatch:       ^Stmt_Switch,
	// The call whose argument the default being walked is, the outermost of them.
	default_of:     ^Default_Use,
	// Lifecycle counts temporary providers until their statement boundary;
	// provenance keeps their region tokens in `temp_providers` instead.
	temp_provider_count: int,
	extended_content: map[^Expr_Base][]int,
	// The statement a panic's unwind path leaves from, while
	// `expansion.unwinding` says one is walked; its blocks are marked.
	unwind_at:      Span,
	// Where the unwind path of the statement being walked starts, or
	// NO_BLOCK (`emit_unwind_branch`). An operation that may panic links to it
	// again once `kills`, the `Kill` events and the copies that may become one
	// (`Last_Use`) so far, passes `unwind_kills`, the count when it was last
	// linked (`link_unwind_after_moves`).
	unwind_entry:   Block_Id,
	kills:          int,
	unwind_kills:   int,
	// The `move`s and `exchange`s whose value becomes a new local or a result,
	// which takes the provider's region with it rather than ending it.
	aliased_moves:    map[rawptr]bool,
	// The content of the error each `or_return` mapper is called with.
	propagated_errors: map[^Expr_Postfix][]int,

	k:       ^Checker,
	literal: ^Expr_Proc,
	current: Block_Id,
	// The cleanups of every open scope, in registration order; `scopes` marks
	// where each scope starts. Only `leave_flow_scope` pops them, so an abrupt
	// exit can run a scope's cleanups without ending it.
	in_scope:       [dynamic]Flow_Cleanup,
	scopes:         [dynamic]int,
	// The `defer` body being walked, if any, and how many loans it has made so far.
	expansion:      Defer_Expansion,
	deferred_loans: int,
	// Where an abrupt exit of the innermost loop lands, and how far down
	// `in_scope` and `temp_roots` it unwinds.
	break_block:    Block_Id,
	continue_block: Block_Id,
	loop_depth:     int,
	loop_temps:     int,

	// Lifecycle only, for design.md "Last-use transfer": the locals read while
	// `reads` is set, those an enclosing `foreach` or `switch` holds a borrow
	// of, those ever bound into a borrow-carrying value, and the clones of a
	// whole local that may turn out to be its last use. `operands` are the
	// locals that the bound values being walked take as construction operands.
	reads:     ^[dynamic]int,
	held:      [dynamic]int,
	lent:      map[int]bool,
	last_uses: [dynamic]Last_Use,
	operands:  [dynamic]Operand_Site,
	// The copies of a local that a returned value names once.
	returned_copies: [dynamic]Returned_Copy,
	// design.md "@(require_results)": the writes of a required result, each
	// checked for a read before the next write or the scope's end.
	required:  [dynamic]Required_Write,
}

Required_Write :: struct {
	block:  Block_Id,
	event:  int,
	// The declaration requiring it, or "" when the result type does.
	source: string,
}

Returned_Copy :: struct {
	block: Block_Id,
	event: int,
	ident: ^Expr_Ident,
}

// A clone of a local that may allocate, and the `Use` event that reads it: the
// operand and the flag that make it a move instead. A variant construction
// keeps its payload as written too, in `also`.
Last_Use :: struct {
	block: Block_Id,
	event: int,
	site:  ^Expr,
	clone: ^bool,
	also:  ^Expr,
}

NO_BLOCK :: Block_Id(-1)

// Built in the analysis arena, which the caller frees. Lifecycle mode returns
// nil for a body with nothing to track; a provenance mode always builds one.
build_flow_graph :: proc(k: ^Checker, literal: ^Expr_Proc, mode := Flow_Mode.Lifecycle, lent := Lent_Round{}) -> ^Flow_Graph {
	if mode == .Lifecycle || literal == nil || literal.body == nil {
		return build_flow_pass(k, literal, k.c.analysis_allocator, mode)
	}
	graph, _ := build_provenance_replay(k, literal, mode, lent = lent)
	return graph
}

@(private)
new_flow_graph :: proc(k: ^Checker, literal: ^Expr_Proc, allocator: mem.Allocator, mode: Flow_Mode, normalized_input: ^Prov_Input = nil) -> ^Flow_Graph {
	if literal == nil || literal.body == nil {
		return nil
	}
	graph := new_bound(Flow_Graph, allocator)
	graph.k = k
	graph.literal = literal
	graph.alloc = allocator
	graph.mode = mode
	if mode != .Lifecycle {
		graph.prov = new_prov_state(allocator, normalized_input != nil ? normalized_input : new_prov_input(allocator))
		graph.summary_only = mode == .Prov_Summary && body_receives_callback(k.c, literal.symbol)
		if literal.signature != nil {
			params := make([dynamic]Symbol_Id, 0, len(literal.signature.params), allocator)
			for parameter in literal.signature.params {
				append(&params, ..parameter.symbols)
			}
			graph.param_symbols = params[:]
		}
	}
	graph.break_block, graph.continue_block, graph.unwind_entry = NO_BLOCK, NO_BLOCK, NO_BLOCK
	graph.current = new_flow_block(graph)
	graph.blocks[graph.current].reached = true

	return graph
}

@(private)
build_flow_pass :: proc(
	k: ^Checker,
	literal: ^Expr_Proc,
	allocator: mem.Allocator,
	mode: Flow_Mode,
	program: ^Prov_Effect_Program = nil,
	lent := Lent_Round{},
) -> ^Flow_Graph {
	graph := new_flow_graph(k, literal, allocator, mode)
	if graph == nil { return nil }
	graph.effect_program = program

	// Parameters live in a scope outside the body's, so a `move` parameter's
	// cleanup is the outermost.
	enter_flow_scope(graph)
	if mode == .Lifecycle {
		track_move_parameters(graph, literal)
	} else {
		prov_bind_parameters(graph, literal)
		if mode == .Prov_Lent_Twice {
			prov_lend_twice(graph, lent)
		}
	}
	walk_flow_block(graph, literal.body)
	leave_flow_scope(graph)

	if mode != .Lifecycle {
		prov_standing_end(graph)
		prov_end_overwrites(graph)
		return graph
	}
	return len(graph.tracked) == 0 ? nil : graph
}

@(private)
new_flow_block :: proc(graph: ^Flow_Graph) -> Block_Id {
	block := new(Flow_Block, graph.alloc)
	block.events = make([dynamic]Flow_Event, graph.alloc)
	block.preds = make([dynamic]Block_Id, graph.alloc)
	block.succs = make([dynamic]Block_Id, graph.alloc)
	block.prov = make([dynamic]Prov_Event, graph.alloc)
	block.unwind = graph.expansion.unwinding
	block.unwind_at = graph.unwind_at
	append(&graph.blocks, block)
	return Block_Id(len(graph.blocks) - 1)
}

@(private = "file")
link :: proc(graph: ^Flow_Graph, from, to: Block_Id) {
	if from == NO_BLOCK || to == NO_BLOCK {
		return
	}
	append(&graph.blocks[to].preds, from)
	if graph.blocks[from].reached {
		if graph.prov != nil {
			prov_link_overwrites(graph, from, to)
		}
		graph.blocks[to].reached = true
	}
	if graph.blocks[to].reach_known {
		// As a loop's head is linked to its back edge (`prov_reaching_offsets`).
		prov_reach_invalidate(graph, to)
	}
	append(&graph.blocks[from].succs, to)
}

// The blocks a fixed point has yet to visit. It takes them along the flow, each after the
// blocks leading to it but for a loop's back edge, or against it, so a block many paths meet
// in is visited once for all of them. In the order they were woken it was visited, and joined
// all of them, once for each.
@(private)
Block_Queue :: struct {
	order:   []Block_Id,
	rank:    []int, // each block's place in `order`
	waiting: []u8,  // a bit for each place
	at:      int,   // no place before this one waits
}

// A forward problem starts where the procedure does.
@(private)
block_queue_from_entry :: proc(graph: ^Flow_Graph) -> Block_Queue {
	queue := block_queue_make(graph, block_order(graph))
	block_queue_wake(&queue, 0)
	return queue
}

// A backward problem starts from every block, since any may hold a use.
@(private)
block_queue_last_first :: proc(graph: ^Flow_Graph) -> Block_Queue {
	order := block_order(graph)
	slice.reverse(order)
	queue := block_queue_make(graph, order)
	for index in 0 ..< len(order) {
		bit_mark(queue.waiting, index)
	}
	return queue
}

@(private = "file")
block_queue_make :: proc(graph: ^Flow_Graph, order: []Block_Id) -> Block_Queue {
	queue := Block_Queue{order = order, rank = make([]int, len(order), graph.alloc)}
	for id, index in order {
		queue.rank[id] = index
	}
	queue.waiting = make([]u8, (len(order) + 7) / 8, graph.alloc)
	return queue
}

@(private)
block_queue_wake :: proc(queue: ^Block_Queue, id: Block_Id) {
	bit_mark(queue.waiting, queue.rank[id])
	queue.at = min(queue.at, queue.rank[id])
}

@(private)
block_queue_wake_all :: proc(queue: ^Block_Queue, ids: []Block_Id) {
	for id in ids {
		block_queue_wake(queue, id)
	}
}

@(private)
block_queue_pop :: proc(queue: ^Block_Queue) -> (id: Block_Id, ok: bool) {
	waiting := Set_Bits{row = queue.waiting, at = queue.at, count = len(queue.order)}
	queue.at = next_set_bit(&waiting) or_return
	bit_clear(queue.waiting, queue.at)
	return queue.order[queue.at], true
}

// Every block, each before the blocks it leads to but for a loop's back edge: the reverse of
// the order a depth-first walk from the entry leaves them in.
@(private = "file")
block_order :: proc(graph: ^Flow_Graph) -> []Block_Id {
	order := make([]Block_Id, len(graph.blocks), graph.alloc)
	met := make([]bool, len(graph.blocks), graph.alloc)
	Open :: struct { block: Block_Id, next: int }
	path := make([dynamic]Open, 0, 16, graph.alloc)
	free := len(order)
	for root in 0 ..< len(graph.blocks) {
		if met[root] {
			continue
		}
		met[root] = true
		append(&path, Open{block = Block_Id(root)})
		for len(path) > 0 {
			open := &path[len(path) - 1]
			succs := graph.blocks[open.block].succs[:]
			if open.next < len(succs) {
				next := succs[open.next]
				open.next += 1
				if !met[next] {
					met[next] = true
					append(&path, Open{block = next})
				}
				continue
			}
			free -= 1
			order[free] = open.block
			pop(&path)
		}
	}
	return order
}

@(private)
flow_emit :: proc(graph: ^Flow_Graph, event: Flow_Event) {
	if graph.current == NO_BLOCK {
		return // unreachable code carries no obligation
	}
	if graph.reads != nil && event.kind == .Use {
		append(graph.reads, event.slot)
	}
	append(&graph.blocks[graph.current].events, event)
	if event.kind == .Kill {
		graph.kills += 1
	}
}

// design.md "Evaluation order": a statement moves an operand before it
// evaluates the next, so an operation after a move that may panic reaches the
// statement's unwind path with the local moved (`emit_unwind_branch`).
@(private = "file")
link_unwind_after_moves :: proc(graph: ^Flow_Graph, e: Expr) {
	if moved_since_unwind_link(graph) && expr_may_panic_itself(graph.k.c, e) {
		link_unwind(graph)
	}
}

// So do an assignment's writes when they run a `drop` hook: each drops its
// destination's old value first, and `_ =` drops the value itself. A setter
// destination's write is a call.
@(private = "file")
link_unwind_before_writes :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign) {
	if s.op != .Assign || !moved_since_unwind_link(graph) {
		return
	}
	for target, index in s.lhs {
		dropped := is_discard(target) && index < len(s.rhs) ? expr_base(s.rhs[index]) : expr_base(target)
		if assign_setter(s, index) != nil || dropped != nil && type_drop_runs_hook(graph.k.c, dropped.type) {
			link_unwind(graph)
			return
		}
	}
}

@(private = "file")
moved_since_unwind_link :: proc(graph: ^Flow_Graph) -> bool {
	return graph.unwind_entry != NO_BLOCK && graph.current != NO_BLOCK && graph.kills != graph.unwind_kills
}

// Where a conditional's arms rejoin, a link one arm made did not see what
// another moved, so the count before them stands again.
@(private = "file")
relink_after_arms :: proc(graph: ^Flow_Graph, kills, unwind_kills: int) {
	if graph.kills != kills {
		graph.unwind_kills = unwind_kills
	}
}

@(private = "file")
link_unwind :: proc(graph: ^Flow_Graph) {
	if graph.unwind_entry == NO_BLOCK || graph.current == NO_BLOCK {
		return
	}
	graph.unwind_kills = graph.kills
	from := graph.current
	link(graph, from, graph.unwind_entry)
	graph.current = new_flow_block(graph)
	link(graph, from, graph.current)
}

// Lifecycle mode: walks `e` and returns the tracked locals it reads.
@(private = "file")
walk_flow_reads :: proc(graph: ^Flow_Graph, e: Expr) -> []int {
	outer := graph.reads
	reads := make([dynamic]int, 0, 4, graph.alloc)
	graph.reads = &reads
	walk_flow_expr(graph, e)
	graph.reads = outer
	if outer != nil {
		append(outer, ..reads[:])
	}
	return reads[:]
}

// Lifecycle mode: walks a value that is stored. One that carries a borrow may
// keep one of any local it reads, so those locals never move at a last use; a
// bare local is copied, not borrowed.
@(private = "file")
walk_flow_stored :: proc(graph: ^Flow_Graph, value: Expr) {
	_, is_ident := value.(^Expr_Ident)
	base := expr_base(value)
	if is_ident || base == nil || !type_carries_borrow(graph.k.c, base.type).any {
		walk_flow_expr(graph, value)
		return
	}
	for slot in walk_flow_reads(graph, value) {
		graph.lent[slot] = true
	}
}

// Whether a call has somewhere to keep an argument: an `inout` argument or
// receiver, such as the container of an `append`.
@(private = "file")
call_may_store :: proc(c: ^Compiler, v: ^Expr_Call) -> bool {
	info := underlying_info(c, call_proc_type(c, v))
	return info != nil && slice.contains(info.param_modes, Param_Mode.Inout)
}

// Lifecycle mode: walks a value bound into a destination, which is stored, and
// which is a candidate last use when it is a bare local. The locals a bound
// construction takes as operands are candidates too, noted as the walk reads them.
@(private = "file")
walk_flow_bound_value :: proc(graph: ^Flow_Graph, value: Expr, decl: ^Decl, assign: ^Stmt_Assign, index: int) {
	outer := len(graph.operands)
	note_bound_operands(graph, value, decl, assign, index)
	walk_flow_stored(graph, value)
	resize(&graph.operands, outer)
	ident, is_ident := value.(^Expr_Ident)
	if !is_ident {
		return
	}
	slot, tracked := graph.by_symbol[ident.symbol]
	if !tracked || graph.current == NO_BLOCK || slice.contains(graph.held[:], slot) {
		return
	}
	events := graph.blocks[graph.current].events
	if len(events) == 0 || events[len(events) - 1].kind != .Use || events[len(events) - 1].slot != slot {
		return
	}
	site, clone := last_use_site(graph, decl, assign, index)
	if clone != nil && clone^ && clone_may_allocate(graph.k.c, copied_type(ident, prov_type(graph, ident))) {
		note_last_use(graph, Last_Use{graph.current, len(events) - 1, site, clone, nil})
	}
}

// The operand and clone flag of one bound value, or nil when it cannot become a
// move: a destination with a `via` allocates from it, which a move would not, and
// `x = x` would move the value out of the place it is stored back into.
@(private = "file")
last_use_site :: proc(graph: ^Flow_Graph, decl: ^Decl, assign: ^Stmt_Assign, index: int) -> (site: ^Expr, clone: ^bool) {
	if decl != nil {
		if index < len(decl.value_clones) && decl.via == nil {
			return &decl.values[index], &decl.value_clones[index]
		}
		return nil, nil
	}
	if index >= len(assign.rhs_clones) || index >= len(assign.lhs) {
		return nil, nil
	}
	target := place_root_symbol(assign.lhs[index])
	ident, is_ident := assign.rhs[index].(^Expr_Ident)
	if is_ident && ident.symbol == target || symbol_via_allocator(graph.k.c, target) != nil {
		return nil, nil
	}
	return &assign.rhs[index], &assign.rhs_clones[index]
}

// design.md "Last-use transfer": the locals that the construction bound here
// takes as operands, each a candidate when the statement names it once. A clone
// into a destination with a `via` allocates from it, which a move would not, and
// a compound assignment's value is an operator's argument.
@(private = "file")
note_bound_operands :: proc(graph: ^Flow_Graph, value: Expr, decl: ^Decl, assign: ^Stmt_Assign, index: int) {
	c := graph.k.c
	if decl != nil {
		if decl.via != nil {
			return
		}
	} else {
		if assign.op != .Assign {
			return
		}
		for target, at in assign.lhs {
			paired := len(assign.lhs) != len(assign.rhs) || at == index
			if paired && symbol_via_allocator(c, place_root_symbol(target)) != nil {
				return
			}
		}
	}
	first := len(graph.operands)
	collect_operand_sites(graph, value)
	if len(graph.operands) == first {
		return
	}
	names := make([dynamic]^Expr_Ident, graph.alloc)
	if decl != nil {
		for written in decl.values {
			collect_local_names(written, &names)
		}
	} else {
		for written in assign.lhs {
			collect_local_names(written, &names)
		}
		for written in assign.rhs {
			collect_local_names(written, &names)
		}
	}
	kept := first
	for operand in graph.operands[first:] {
		count := 0
		for name in names {
			if name.symbol == operand.ident.symbol {
				count += 1
			}
		}
		if count == 1 {
			graph.operands[kept] = operand
			kept += 1
		}
	}
	resize(&graph.operands, kept)
}

// One operand: a whole tracked local that is cloned at its own type, where the
// clone may allocate, is a candidate.
@(private = "file")
collect_operand_sites :: proc(graph: ^Flow_Graph, e: Expr) {
	each_cloned_operand(e, graph, proc(data: rawptr, operand: Operand_Site) {
		graph := (^Flow_Graph)(data)
		if operand.ident.symbol in graph.by_symbol && clone_may_allocate(graph.k.c, operand.ident.type) {
			append(&graph.operands, operand)
		}
	})
}

// The `Use` just emitted reads `ident`: when a bound construction takes it as an
// operand, that read is a candidate last use, unless an enclosing `foreach` or
// `switch` holds the local.
@(private = "file")
note_operand_use :: proc(graph: ^Flow_Graph, ident: ^Expr_Ident, slot: int) {
	if graph.current == NO_BLOCK || slice.contains(graph.held[:], slot) {
		return
	}
	for operand in graph.operands {
		if operand.ident == ident {
			event := len(graph.blocks[graph.current].events) - 1
			note_last_use(graph, Last_Use{graph.current, event, operand.site, operand.clone, operand.also})
			return
		}
	}
}

// The copy may become a move, so what may panic after it links to the unwind
// path, whose deferred reads then keep it a copy.
@(private = "file")
note_last_use :: proc(graph: ^Flow_Graph, use: Last_Use) {
	append(&graph.last_uses, use)
	graph.kills += 1
}

// ------------------------------------------------------------- the walk --

@(private = "file")
walk_flow_block :: proc(graph: ^Flow_Graph, b: ^Block) {
	if b == nil {
		return
	}
	enter_flow_scope(graph)
	walk_flow_stmts(graph, b.stmts)
	leave_flow_scope(graph)
}

// Every local is followed, since `move` and `drop` kill it; only a managed one is
// cleaned up (design.md "Variable declarations"). A deferred declaration keeps
// one slot across its expansions but registers a cleanup in each.
@(private = "file")
track_local :: proc(graph: ^Flow_Graph, id: Symbol_Id, sym: ^Symbol) -> int {
	slot, tracked := graph.by_symbol[id]
	if !tracked {
		append(&graph.tracked, Tracked_Local{symbol = id})
		slot = len(graph.tracked) - 1
		graph.by_symbol[id] = slot
	}
	if type_is_managed(graph.k.c, sym.type) {
		register_cleanup(graph, {kind = .Local, slot = slot})
	}
	return slot
}

@(private = "file")
track_move_parameters :: proc(graph: ^Flow_Graph, literal: ^Expr_Proc) {
	if literal.signature == nil {
		return
	}
	for parameter in literal.signature.params {
		for id in parameter.symbols {
			// The symbol's mode, not the group's: in `proc(self, error: move E)` the
			// `move` belongs to `error`, and the caller still owns `self`.
			if sym := symbol_of(graph.k.c, id); sym != nil && sym.mode == .Move {
				slot := track_local(graph, id, sym)
				graph.tracked[slot].live_on_entry = true
			}
		}
	}
}

// What is live here drops if a panic comes next. A panic while unwinding aborts.
@(private = "file")
emit_panic_point :: proc(graph: ^Flow_Graph) {
	if graph.mode == .Lifecycle && !graph.expansion.unwinding {
		flow_emit(graph, Flow_Event{kind = .Panic_Point})
	}
}

// Splits off a path that may be skipped: control stays in the branch, and the
// block returned is where the paths rejoin.
@(private = "file")
fork_flow_branch :: proc(graph: ^Flow_Graph) -> Block_Id {
	entry := graph.current
	join := new_flow_block(graph)
	link(graph, entry, join)
	graph.current = new_flow_block(graph)
	link(graph, entry, graph.current)
	return join
}

@(private = "file")
enter_flow_scope :: proc(graph: ^Flow_Graph) {
	append(&graph.scopes, len(graph.in_scope))
}

@(private = "file")
leave_flow_scope :: proc(graph: ^Flow_Graph) {
	cleanups := pop(&graph.scopes)
	emit_cleanups(graph, cleanups, nil)
	resize(&graph.in_scope, cleanups)
}

// Closes the scope of an arm of a union argument expansion, which its slice literals
// outlive: the block holding the statement ends them (design.md "Slice literals").
@(private = "file")
leave_flow_arm :: proc(graph: ^Flow_Graph) {
	start := graph.scopes[len(graph.scopes) - 1]
	literals := make([dynamic]Flow_Cleanup, context.temp_allocator)
	for index := start; index < len(graph.in_scope); {
		action := graph.in_scope[index]
		if action.kind == .Prov_Root && graph.roots[int(action.root)].kind == .Slice_Literal {
			append(&literals, action)
			ordered_remove(&graph.in_scope, index)
		} else {
			index += 1
		}
	}
	leave_flow_scope(graph)
	append(&graph.in_scope, ..literals[:])
}

@(private)
register_cleanup :: proc(graph: ^Flow_Graph, action: Flow_Cleanup) {
	action := action
	action.temps = graph.statement_temps
	append(&graph.in_scope, action)
}

@(private = "file")
walk_flow_stmts :: proc(graph: ^Flow_Graph, stmts: []Stmt, lends := true) {
	// A move in these statements is still one the enclosing statement made.
	outer, outer_kills := graph.unwind_entry, graph.unwind_kills
	defer graph.unwind_entry, graph.unwind_kills = outer, outer_kills
	for stmt in stmts {
		graph.unwind_entry = emit_unwind_branch(graph, stmt)
		graph.unwind_kills = graph.kills
		walk_flow_stmt(graph, stmt, lends = lends)
	}
}

// design.md "Panics and unwinding": a panic in a statement runs the cleanups
// registered so far, newest first, as an exit from the procedure does. Only a
// registered `defer` can observe them afterwards, so the path is modeled where
// one is in scope, from the statement's start, from each operation in it that
// may panic after a local was moved (`link_unwind_after_moves`), and from each
// repeat of a loop's header (`link_unwind`); without one, the owners live there
// need only their drops. A statement that cannot panic has no such path. A
// `drop` hook at a scope's end has its own (`emit_drop_unwind`). Returns where
// the path starts, or NO_BLOCK.
@(private = "file")
emit_unwind_branch :: proc(graph: ^Flow_Graph, stmt: Stmt) -> Block_Id {
	if graph.current == NO_BLOCK || graph.expansion.unwinding {
		return NO_BLOCK
	}
	// Checked before classifying the statement, which visits its expressions.
	deferred, owner := false, false
	for action in graph.in_scope {
		deferred ||= action.kind == .Defer
		owner ||= action.kind == .Local
	}
	if !deferred && !owner || stmt_cannot_panic(graph.k.c, stmt) {
		return NO_BLOCK
	}
	if owner {
		emit_panic_point(graph)
	}
	if !deferred {
		return NO_BLOCK
	}
	return walk_unwind(graph, stmt_span(stmt), stmt_base(stmt))
}

// The path of a panic at `at`, which runs every registration in scope. The
// block ends here, so the path sees the state before what panics. Lifecycle
// takes the path of a `dropping` local's hook only where that local is live,
// and records whether it is.
@(private = "file")
walk_unwind :: proc(graph: ^Flow_Graph, at: Span, exit: rawptr, dropping := INVALID_SYMBOL) -> Block_Id {
	from := graph.current
	outer := graph.expansion
	graph.expansion.unwinding = true
	graph.unwind_at = at
	entry := new_flow_block(graph)
	graph.current = entry
	link(graph, from, entry)
	if dropping != INVALID_SYMBOL && graph.mode == .Lifecycle {
		graph.blocks[entry].dropping = graph.by_symbol[dropping]
		key := Reset_Key{graph.literal, exit, dropping, outer}
		graph.k.c.cleanup_reset_dead[key] = {}
		flow_emit(graph, Flow_Event{kind = .Reset_Point, reset = key, span = at})
	}
	emit_cleanups(graph, 0, exit, unwinding = true)
	graph.expansion = outer
	resume := new_flow_block(graph)
	link(graph, from, resume)
	graph.current = resume
	return entry
}

// A local's `drop` hook may panic as its scope ends, with what the statements
// before it moved. The older `defer`s this exit runs itself read the same
// state after it, so only one it leaves pending, or an `errdefer` it discards,
// needs the path: `down_to` and `failing` are `emit_cleanups`'. The lifecycle
// walk records a reset point where the path starts, and the provenance walk
// follows each path that one found the local live on.
@(private = "file")
emit_drop_unwind :: proc(graph: ^Flow_Graph, id: Symbol_Id, down_to: int, failing: bool) {
	sym := symbol_of(graph.k.c, id)
	if graph.current == NO_BLOCK || graph.expansion.unwinding || sym == nil || !type_drop_runs_hook(graph.k.c, sym.type) {
		return
	}
	// The local stands for the statement: an exit's own would name its unwind.
	node := rawptr(uintptr(id))
	if graph.mode != .Lifecycle {
		if graph.k.c.cleanup_reset_dead[reset_key(graph, node, id)].reached {
			walk_unwind(graph, sym.span, node)
		}
		return
	}
	pending := false
	for action, index in graph.in_scope {
		pending ||= action.kind == .Defer && (index < down_to || action.deferred.on_failure && !failing)
	}
	if pending {
		walk_unwind(graph, sym.span, node, dropping = id)
	}
}

// The cleanup walk already popped this registration and everything after it,
// as at runtime, so a diagnosed `return` cannot expand this defer again. What
// the deferred statement moves is no part of the unwinding statement's state.
@(private = "file")
emit_deferred :: proc(graph: ^Flow_Graph, action: Flow_Cleanup, exit: rawptr) {
	outer := graph.expansion
	graph.expansion = {action.deferred, exit, outer.unwinding}
	outer_loans := graph.deferred_loans
	graph.deferred_loans = 0
	defer graph.deferred_loans = outer_loans
	stmts := [1]Stmt{action.deferred.stmt}
	enter_flow_scope(graph)
	walk_flow_stmts(graph, stmts[:], lends = false)
	leave_flow_scope(graph)
	graph.expansion = outer
}

// How a `return` meets a pending `errdefer` (design.md "defer statement"): one
// that constructs the result's success variant discards it, one that constructs
// the failure variant runs it, and otherwise the tag decides at run time.
@(private = "file")
returned_variant :: proc(graph: ^Flow_Graph, s: ^Stmt_Return) -> (returning, failing: bool) {
	sym := symbol_of(graph.k.c, graph.literal.symbol)
	if s.value == nil || s.value.is_inout || sym == nil {
		return true, false
	}
	selector, is_selector := s.value.expr.(^Expr_Selector)
	if call, is_call := s.value.expr.(^Expr_Call); is_call {
		selector, is_selector = call.callee.(^Expr_Selector)
	}
	if !is_selector || selector.variant_union == INVALID_TYPE || selector.variant_union != sym.result {
		return true, false
	}
	shape, fallible := fallible_of(graph.k.c, sym.result)
	switch {
	case !fallible:
		return true, false
	case selector.variant_index == shape.success:
		return false, false
	case selector.variant_index == shape.failure:
		return false, true
	}
	return true, false
}

// Cleanup events for every registration above `down_to`, innermost first
// (design.md "Managed values and storage"). `exit` is the jump that runs them,
// nil at a scope's end; an `unwinding` exit drops each local only where the
// lifecycle pass found it live.
// An `errdefer` runs on an unwinding or `failing` exit, may run on another
// `returning` one, and is discarded otherwise (design.md "defer statement").
// An exit ends each temporary with the scope it was made in (design.md
// "Temporaries and procedure boundaries"): the leaving expression's own before
// any registration, and a header's after its body's, down to the first `temps`.
// What a returned value depends on stays in `graph.returning` and its held loans.
@(private = "file")
emit_cleanups :: proc(
	graph: ^Flow_Graph, down_to: int, exit: rawptr, temps := 0, unwinding := false, returning := false, failing := false,
) {
	leaves := unwinding || exit != nil
	temporaries: []Root_Id
	owners: []Expr
	if leaves {
		temporaries = slice.clone(graph.temp_roots[:], graph.alloc)
		owners = slice.clone(graph.held_owners[:], graph.alloc)
		clear(&graph.held_owners)
		end_temp_roots(graph, graph.statement_temps)
	}
	defer if leaves {
		end_temp_roots(graph, temps)
		clear(&graph.temp_roots)
		append(&graph.temp_roots, ..temporaries)
		append(&graph.held_owners, ..owners)
	}
	// An already-diagnosed exit inside a defer can name a scope deeper than
	// its currently popped stack. It has no registrations left to run.
	if down_to >= len(graph.in_scope) { return }
	// Pop registrations as they run. A reset in an earlier cleanup must not
	// see a temporary owner already dropped by a later registration. Restore
	// the stack afterwards so another control-flow exit can replay it.
	tail := slice.clone(graph.in_scope[down_to:], graph.alloc)
	defer {
		resize(&graph.in_scope, down_to)
		append(&graph.in_scope, ..tail)
	}
	for index := len(tail) - 1; index >= 0; index -= 1 {
		resize(&graph.in_scope, down_to + index)
		action := tail[index]
		if leaves {
			end_temp_roots(graph, action.temps)
		}
		switch action.kind {
		case .Defer:
			if action.deferred.on_failure && !unwinding && !failing {
				if !returning {
					continue
				}
				// The result's tag decides at run time, so both paths join.
				merge := fork_flow_branch(graph)
				emit_deferred(graph, action, exit)
				link(graph, graph.current, merge)
				graph.current = merge
				continue
			}
			emit_deferred(graph, action, exit)
		case .Move_Parameter:
			prov_drop_use(graph, action.parameter, action.span, at_scope_exit = true)
		case .Prov_Root:
			root := graph.roots[int(action.root)]
			if root.extended && root.dropped != INVALID_TYPE {
				prov_extended_drop(graph, root, unwinding ? graph.unwind_at : action.span, action.span)
			}
			provider_region_end(graph, root.symbol, action.span, exit)
			if unwinding {
				unwind_drop_effects(graph, root.symbol, graph.unwind_at, exit)
			} else {
				prov_scope_drop_effects(graph, root.symbol, action.span)
				emit_drop_unwind(graph, root.symbol, down_to, failing)
			}
			prov_drop_use(graph, root.symbol, action.span, at_scope_exit = true)
			prov_emit(graph, Prov_Event{kind = .Root_End, root = action.root, span = action.span})
		case .Local:
			id := graph.tracked[action.slot].symbol
			sym := symbol_of(graph.k.c, id)
			provider_region_end(graph, id, sym.span, exit)
			if unwinding {
				unwind_drop_effects(graph, id, graph.unwind_at, exit)
			} else {
				emit_drop_unwind(graph, id, down_to, failing)
			}
			flow_emit(graph, Flow_Event {
				kind = .Cleanup,
				slot = action.slot,
				span = sym.span,
				name = flow_symbol_name(graph, sym),
				unwinding = unwinding,
			})
		}
	}
}

// An unwind drops a local only if it is still live where the panic happens,
// which the lifecycle pass records one pass ahead of provenance. `span` is the
// statement the panic would unwind from.
@(private = "file")
unwind_drop_effects :: proc(graph: ^Flow_Graph, id: Symbol_Id, span: Span, exit: rawptr) {
	sym := symbol_of(graph.k.c, id)
	if sym == nil || sym.kind != .Var || !type_drop_runs_hook(graph.k.c, sym.type) {
		return
	}
	// A view such as a `&` loop element owns nothing, so an unwind drops nothing.
	if sym.borrowed_binding != .None {
		return
	}
	live, provenance := cleanup_reset_point(graph, exit, id, span)
	if !provenance || !live.reached || live.dead {
		return
	}
	prov_drop_effects(graph, sym.type, span, flow_symbol_name(graph, sym), region = prov_symbol_drop_region(graph, id))
}

// A cleanup that may end a region, as one reset point of both walks. The lifecycle
// walk registers it; the provenance walk gets what lifecycle found there.
@(private)
cleanup_reset_point :: proc(
	graph: ^Flow_Graph, node: rawptr, symbol: Symbol_Id, span: Span, location := #caller_location,
) -> (live: Reset_Liveness, provenance: bool) {
	key := reset_key(graph, node, symbol)
	if graph.mode == .Lifecycle {
		graph.k.c.cleanup_reset_dead[key] = {}
		flow_emit(graph, Flow_Event{kind = .Reset_Point, reset = key, span = span})
		return {}, false
	}
	found: bool
	live, found = graph.k.c.cleanup_reset_dead[key]
	assert(found, "the provenance walk reached a cleanup the lifecycle walk did not", location)
	return live, true
}

// Where a complete expression's temporaries start.
@(private = "file")
Temporaries_Mark :: struct {
	roots, providers: int,
}

@(private = "file")
mark_temporaries :: proc(graph: ^Flow_Graph) -> Temporaries_Mark {
	return {len(graph.temp_roots), graph.mode == .Lifecycle ? graph.temp_provider_count : len(graph.temp_providers)}
}

// The temporaries of the complete expression or statement at `node` end with it:
// providers first, so an owner backed by one is reported, then the temporary
// roots.
@(private = "file")
end_temporaries :: proc(graph: ^Flow_Graph, mark: Temporaries_Mark, node: rawptr, span: Span) {
	// These owners finish with the expression, before its providers end. A
	// temporary extended to the block remains in the cleanup stack instead.
	roots := slice.clone(graph.temp_roots[mark.roots:], graph.alloc)
	resize(&graph.temp_roots, mark.roots)
	// A temporary provider can end after a declaration has installed its
	// owner. Record that boundary in lifecycle too, after the statement's writes.
	key := reset_key(graph, node)
	if graph.mode == .Lifecycle && graph.temp_provider_count > mark.providers {
		graph.k.c.cleanup_reset_dead[key] = {}
		if len(graph.tracked) > 0 {
			flow_emit(graph, Flow_Event{kind = .Reset_Point, span = span, reset = key})
		}
		graph.temp_provider_count = mark.providers
	}
	if graph.mode != .Lifecycle && len(graph.temp_providers) > mark.providers {
		live, found := graph.k.c.cleanup_reset_dead[key]
		assert(found, "the provenance walk ended a temporary provider the lifecycle walk did not")
		for index := len(graph.temp_providers) - 1; index >= mark.providers; index -= 1 {
			prov_temp_provider_end(graph, graph.temp_providers[index], live)
		}
		resize(&graph.temp_providers, mark.providers)
	}
	append(&graph.temp_roots, ..roots)
	end_temp_roots(graph, mark.roots)
}

// Ends the temporary roots above the first `count`, newest first. One that owns
// what it lends is dropped, and its drop hooks write what they would anywhere
// (design.md "Global write effects").
@(private = "file")
end_temp_roots :: proc(graph: ^Flow_Graph, count: int) {
	for len(graph.temp_roots) > count {
		id := pop(&graph.temp_roots)
		if root := graph.roots[int(id)]; root.owner != nil {
			at := graph.expansion.unwinding ? graph.unwind_at : root.span
			prov_drop_effects(graph, root.dropped, at, region = prov_drop_region(graph, root.owner))
		}
		prov_emit(graph, Prov_Event{kind = .Root_End, root = id})
	}
}

// A complete expression whose value nothing keeps: a loop's condition or a
// case's test, which has a scope of its own for the slice literals in it
// (design.md "Slice literals"). `end_full_expression` closes it.
@(private = "file")
begin_full_expression :: proc(graph: ^Flow_Graph) -> Temporaries_Mark {
	enter_flow_scope(graph)
	return mark_temporaries(graph)
}

@(private = "file")
end_full_expression :: proc(graph: ^Flow_Graph, mark: Temporaries_Mark, e: Expr) {
	end_temporaries(graph, mark, expr_base(e), expr_span(e))
	leave_flow_scope(graph)
}

// Temporaries end with their statement, but a header's initial statement
// `extend`s them to the whole enclosing statement (design.md "Temporaries and
// procedure boundaries"). A statement that `lends` is one of its block's own, so a local it stores a borrow of a
// temporary into keeps that temporary until the block ends; a `for` update and
// a deferred statement rerun in one scope and lend nothing.
@(private = "file")
walk_flow_stmt :: proc(graph: ^Flow_Graph, stmt: Stmt, extend := false, lends := false) {
	if lends && graph.mode == .Lifecycle {
		mark_extended_temporaries(graph.k.c, stmt)
	}
	mark, outer_temps := mark_temporaries(graph), graph.statement_temps
	graph.statement_temps = mark.roots
	defer {
		if !extend {
			end_temporaries(graph, mark, stmt_base(stmt), stmt_span(stmt))
		}
		graph.statement_temps = outer_temps
	}
	switch s in stmt {
	case ^Stmt_Error, ^Item_Impl:

	case ^Decl:
		walk_flow_decl(graph, s)

	case ^Stmt_Expr:
		for expr in s.exprs {
			prov_discarded_drop_effects(graph, expr, walk_flow_expr(graph, expr))
		}

	case ^Stmt_Assign:
		walk_flow_assign(graph, s)

	case ^Stmt_If:
		walk_flow_if(graph, s)

	case ^Stmt_For:
		walk_flow_for(graph, s)

	case ^Stmt_Foreach:
		walk_flow_foreach(graph, s)

	case ^Stmt_Switch:
		walk_flow_switch(graph, s)

	case ^Stmt_Defer:
		register_cleanup(graph, {kind = .Defer, deferred = s})

	case ^Stmt_Return:
		walk_flow_return(graph, s)

	case ^Stmt_Branch:
		emit_cleanups(graph, graph.loop_depth, s, temps = graph.loop_temps)
		link(graph, graph.current, s.kind == .Break ? graph.break_block : graph.continue_block)
		graph.current = NO_BLOCK

	case ^Block:
		walk_flow_block(graph, s)

	case ^Stmt_When:
		if s.selected != nil {
			walk_flow_stmts(graph, s.selected.stmts)
		}

	case ^Stmt_Parallel:
		// The provenance modes check what runs while the block's tasks may.
		if graph.mode != .Lifecycle {
			graph.parallel_depth += 1
			graph.has_parallel = true
			graph.summary_only = true // its window checks read the thread summaries
			prov_enter_parallel(graph, s)
		}
		walk_flow_block(graph, s.lowered != nil ? s.lowered : s.body)
		if graph.mode != .Lifecycle {
			graph.parallel_depth -= 1
		}

	case ^Stmt_Spawn:
		walk_flow_spawn(graph, s)
	}
}

@(private = "file")
walk_flow_return :: proc(graph: ^Flow_Graph, s: ^Stmt_Return) {
	value := s.value
	if value != nil && !value.is_inout {
		mark_aliased_moves(graph, value.expr)
	}
	returning, failing := returned_variant(graph, s)
	if graph.mode == .Lifecycle {
		if value != nil {
			walk_returned_value(graph, value)
		}
		emit_cleanups(graph, 0, s, returning = returning, failing = failing)
		graph.current = NO_BLOCK
		return
	}
	outer := graph.returning
	held: []int
	if value != nil {
		held = prov_return_value(graph, value)
	}
	emit_cleanups(graph, 0, s, returning = returning, failing = failing)
	graph.returning = outer
	prov_entry_report_effects(graph, held, s.span)
	if len(held) > 0 {
		prov_emit(graph, Prov_Event{kind = .Live, sources = held, span = expr_span(value.expr)})
	}
	prov_standing_end(graph)
	graph.current = NO_BLOCK
}

// The local a `return` hands over: returning an owned one moves it (design.md "Parameter
// semantics and ABI lowering"). Only a managed local transfers; a scalar is
// copied, so a deferred read still sees it (design.md "defer statement").
@(private)
returned_local :: proc(graph: ^Flow_Graph, value: ^Return_Value) -> (^Expr_Ident, bool) {
	ident, is_ident := value.expr.(^Expr_Ident)
	return ident, is_ident && !value.is_inout && !value.clone_on_return && type_is_managed(graph.k.c, copied_type(ident, prov_type(graph, ident)))
}

@(private = "file")
walk_returned_value :: proc(graph: ^Flow_Graph, value: ^Return_Value) {
	if ident, transfers := returned_local(graph, value); transfers {
		if slot, tracked := graph.by_symbol[ident.symbol]; tracked {
			flow_emit(graph, Flow_Event{kind = .Kill, slot = slot, span = ident.span, name = ident.name})
			return
		}
	}
	walk_flow_expr(graph, value.expr)
}

// design.md "Spawn statements": a spawn's arguments are prepared as its
// call's are, and its result local holds a value from the spawn on, which the
// enclosing scope's cleanup drops after the join.
@(private = "file")
walk_flow_spawn :: proc(graph: ^Flow_Graph, s: ^Stmt_Spawn) {
	outer := graph.spawned
	defer graph.spawned = outer
	graph.spawned, _ = s.call.(^Expr_Call)
	if graph.mode != .Lifecycle {
		prov_spawn(graph, s)
		return
	}
	walk_flow_expr(graph, s.call)
	if s.result == nil {
		return
	}
	if slot, tracked := graph.by_symbol[s.result.symbol]; tracked {
		// A refused spawn is not reported again for what the local held.
		flow_emit(graph, Flow_Event{kind = s.task == nil ? .Init : .Spawn_Result, slot = slot, span = s.result.span, name = s.result.name})
	}
}

// The symbol one declared value initializes alone, or `INVALID_SYMBOL` when it
// is destructured or spread over several.
@(private = "file")
decl_value_symbol :: proc(d: ^Decl, index: int) -> Symbol_Id {
	if d.destructure.active || len(d.values) != len(d.symbols) {
		return INVALID_SYMBOL
	}
	return d.symbols[index]
}

// One assigned value, read as a declaration's initializer is: stored into a
// read-only carrier, it is only read.
@(private = "file")
walk_flow_assigned :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign, value: Expr, index: int) -> []int {
	if s.op != .Assign || s.destructure.active || len(s.lhs) != len(s.rhs) || is_discard(s.lhs[index]) {
		return walk_flow_expr(graph, value)
	}
	if target := expr_base(s.lhs[index]); target != nil {
		return prov_walk_stored(graph, value, target.type)
	}
	return walk_flow_expr(graph, value)
}

@(private = "file")
walk_flow_decl :: proc(graph: ^Flow_Graph, d: ^Decl) {
	if d.kind == .Const || d.top_level {
		return
	}
	// A destructured value is split between bindings, so its region cannot follow.
	if !d.destructure.active {
		for value in d.values {
			mark_aliased_moves(graph, value)
		}
	}
	if graph.mode == .Lifecycle {
		walk_flow_decl_lifecycle(graph, d)
	} else {
		walk_flow_decl_provenance(graph, d)
	}
}

@(private = "file")
walk_declared_vias :: proc(graph: ^Flow_Graph, d: ^Decl) {
	for _, index in d.symbols {
		if declaration_evaluates_via(graph.k.c, d, index) {
			walk_flow_expr(graph, d.via)
		}
	}
}

@(private = "file")
walk_flow_decl_provenance :: proc(graph: ^Flow_Graph, d: ^Decl) {
	held := len(graph.held_owners)
	defer resize(&graph.held_owners, held)
	value_loans, stored := make([][]int, len(d.values), graph.alloc), make([]Type_Id, len(d.values), graph.alloc)
	for value, index in d.values {
		stored[index] = prov_type(graph, value)
		if sym := symbol_of(graph.k.c, decl_value_symbol(d, index)); sym != nil {
			stored[index] = sym.type
			value_loans[index] = prov_walk_stored(graph, value, sym.type)
		} else {
			value_loans[index] = walk_flow_expr(graph, value)
		}
		value_loans[index] = prov_capture_before(
			graph, value_loans[index], d.values[index + 1:], expr_span(value), type_carries_borrow(graph.k.c, stored[index]).mutable,
		)
		prov_hold_owner(graph, value)
	}
	prov_use_earlier_values(graph, d.values, value_loans, stored)
	walk_declared_vias(graph, d)
	prov_note_declared_procs(graph, d)
	if d.destructure.active {
		prov_destructure_copy_effects(graph, &d.destructure, d.values[0], value_loans[0])
	}
	prov_declare(graph, d, value_loans)
}

@(private = "file")
walk_flow_decl_lifecycle :: proc(graph: ^Flow_Graph, d: ^Decl) {
	for value, index in d.values {
		walk_flow_bound_value(graph, value, d, nil, index)
	}
	walk_declared_vias(graph, d)
	for id, symbol_index in d.symbols {
		sym := symbol_of(graph.k.c, id)
		// Static storage is never dropped automatically (design.md "Values that
		// outlive every scope").
		if sym == nil || sym.kind != .Var || sym.duration != .None {
			continue
		}
		slot := track_local(graph, id, sym)
		// Without an initializer, or with `---`, the local starts dead.
		initializer, written := declared_initializer(d, symbol_index)
		if written && initializer == nil {
			graph.tracked[slot].unchecked = true
		}
		if initializer == nil {
			flow_emit(graph, Flow_Event{kind = .Declare, slot = slot, span = sym.span})
			continue
		}
		flow_emit(graph, Flow_Event {
			kind = .Init,
			slot = slot,
			span = sym.span,
			name = flow_symbol_name(graph, sym),
		})
		note_required_write(graph, id, symbol_index < len(d.values) ? initializer : nil)
	}
}

// design.md "@(require_results)": the write just emitted stores the required
// result of a call. A local never named again is the name check's to report.
@(private = "file")
note_required_write :: proc(graph: ^Flow_Graph, id: Symbol_Id, value: Expr) {
	sym := symbol_of(graph.k.c, id)
	if sym == nil || !sym.named || graph.current == NO_BLOCK || !is_call_result(value) {
		return
	}
	if source, required := required_result_of_call(graph.k, value); required {
		event := len(graph.blocks[graph.current].events) - 1
		append(&graph.required, Required_Write{graph.current, event, source})
	}
}

// Whether the declaration itself evaluates its `via` for one binding, mirroring
// `emit_local_decl`: an eager binding or a clone into the destination. A
// non-empty literal evaluates it as part of the literal.
@(private = "file")
declaration_evaluates_via :: proc(c: ^Compiler, d: ^Decl, index: int) -> bool {
	if d.via == nil || d.destructure.active {
		return false
	}
	sym := symbol_of(c, d.symbols[index])
	if sym == nil || sym.kind != .Var || sym.duration != .None {
		return false
	}
	if index >= len(d.values) || d.values[index] == nil {
		return type_is_container(c, sym.type)
	}
	if index < len(d.value_clones) && d.value_clones[index] {
		return true
	}
	literal, is_literal := d.values[index].(^Expr_Composite)
	return is_literal && len(literal.elements) == 0 && type_is_container(c, sym.type)
}

// One binding's initializer, and whether one was written; a written nil is
// `---`. One value spread over several bindings initializes each.
declared_initializer :: proc(d: ^Decl, symbol_index: int) -> (initializer: Expr, written: bool) {
	if len(d.values) == 0 {
		return nil, false
	}
	if len(d.values) == 1 && len(d.symbols) > 1 {
		return d.values[0], true
	}
	if symbol_index < len(d.values) {
		return d.values[symbol_index], true
	}
	return nil, false
}

@(private = "file")
walk_flow_assign :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign) {
	held := len(graph.held_owners)
	defer resize(&graph.held_owners, held)
	if s.lowered != nil {
		if s.lowered_inline {
			// `mark_extended_temporaries` marked them if this statement lends.
			walk_flow_stmts(graph, s.lowered.stmts, lends = false)
		} else {
			walk_flow_block(graph, s.lowered)
		}
		return
	}
	// A provider moved into a local's storage goes on backing its owners there.
	if s.op == .Assign && !s.destructure.active {
		for target, index in s.lhs {
			if index < len(s.rhs) && provider_place_root(graph, target) != INVALID_SYMBOL {
				mark_aliased_moves(graph, s.rhs[index])
			}
		}
	}
	if graph.mode == .Lifecycle {
		walk_flow_assign_lifecycle(graph, s)
	} else {
		walk_flow_assign_provenance(graph, s)
	}
}

@(private = "file")
walk_flow_assign_provenance :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign) {
	prov_note_assigned_procs(graph, s)
	value_loans, stored := make([][]int, len(s.rhs), graph.alloc), make([]Type_Id, len(s.rhs), graph.alloc)
	// design.md "Operator declarations": a direct compound overload is the
	// whole statement, a call like any other.
	if s.operator_direct {
		bound, _ := compound_operator_operands(s)
		prov_call(graph, prov_synthetic_call(graph, s.operator, bound[:], TYPE_VOID, s.op_span))
		return
	}
	// design.md "Evaluation order": a compound assignment prepares its
	// destination, evaluates the right operand, and writes the place prepared,
	// which is held meanwhile where the operand could free the storage it is in
	// (`prov_hold_place`), through the carriers it is reached through. A multiple
	// assignment's destinations are prepared in `prov_assign`.
	hold: []int
	outer, outer_call := graph.prepared, graph.prepared_call
	defer graph.prepared, graph.prepared_call = outer, outer_call
	destination: [1]^Expr_Base
	if s.op != .Assign {
		// design.md "`inout` results": the call naming the destination is made
		// here, and the place it names stays borrowed until it is written.
		through, is_result := prov_prepare_inout_result(graph, s.lhs[0])
		if !is_result {
			through, _, _ = prov_read_through_carrier(graph, s.lhs[0], store = true)
		}
		prov_walk_subscripts(graph, s.lhs[0], through = through)
		destination[0] = expr_base(s.lhs[0])
		graph.prepared = destination[:]
		hold = prov_hold_place(graph, s.lhs[0], s.rhs, through)
	}
	if compound_replaces(s) {
		// The binary operator reads the destination after the right operand, and
		// the destination, prepared above, is then assigned its result:
		// `lhs = lhs op rhs`, which keeps what the result borrows.
		result: Expr
		if s.concat != nil {
			result = s.concat
			value_loans[0] = walk_flow_expr(graph, result)
		} else {
			bound, order := compound_operator_operands(s)
			call := prov_synthetic_call(graph, s.operator, bound[:], symbol_of(graph.k.c, s.operator).result, s.op_span, order = order)
			result = call
			value_loans[0] = prov_call(graph, call)
		}
		prov_end_hold(graph, hold, s.rhs)
		store := s^
		store.op, store.rhs, store.rhs_clones = .Assign, {result}, nil
		prov_assign(graph, &store, value_loans)
		prov_note_overwrites(graph, s)
		return
	}
	// design.md "Evaluation order": what is evaluated after each value: the values
	// after it, and then the destinations.
	later := make([dynamic]Expr, 0, len(s.rhs), graph.alloc)
	append(&later, ..s.rhs)
	if s.op == .Assign {
		for target in s.lhs {
			prov_segment_indices(target, nil, &later)
		}
	}
	for value, index in s.rhs {
		// A setter's call reads its value with its other arguments (`prov_assign`).
		if assign_setter(s, index) != nil {
			continue
		}
		stored[index] = prov_type(graph, s.destructure.active || index >= len(s.lhs) || is_discard(s.lhs[index]) ? value : s.lhs[index])
		value_loans[index] = prov_capture_before(
			graph, walk_flow_assigned(graph, s, value, index), later[index + 1:], expr_span(value),
			type_carries_borrow(graph.k.c, stored[index]).mutable,
		)
		prov_hold_owner(graph, value)
		walk_clone_via(graph, s, index)
	}
	prov_end_hold(graph, hold, s.rhs)
	prov_use_earlier_values(graph, s.rhs, value_loans, stored)
	if s.destructure.active {
		prov_destructure_copy_effects(graph, &s.destructure, s.rhs[0], value_loans[0])
	}
	prov_assign(graph, s, value_loans)
	prov_note_overwrites(graph, s)
}

@(private = "file")
walk_flow_assign_lifecycle :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign) {
	// design.md "Evaluation order": a compound assignment evaluates its
	// destination place, then its right operand, and then reads and writes the
	// place, so its root is used again after what the operand moved.
	compound := s.op != .Assign
	if compound {
		walk_flow_preparations(graph, s, 0)
		walk_flow_expr(graph, s.lhs[0])
	}
	for value, index in s.rhs {
		walk_flow_bound_value(graph, value, nil, s, index)
		walk_clone_via(graph, s, index)
	}
	if compound {
		if root := place_root_ident(s.lhs[0]); root != nil {
			walk_flow_expr(graph, root)
		}
		if compound_replaces(s) {
			provider_assign_end(graph, s.lhs[0])
		}
		return
	}
	// design.md "Evaluation order": every destination is prepared before any
	// write. A write through a field or element is a use of its root.
	revived := make([]bool, len(s.lhs), graph.alloc)
	prepared_at := make([]int, len(s.lhs), graph.alloc)
	for target, index in s.lhs {
		defer prepared_at[index] = graph.kills
		walk_flow_preparations(graph, s, index)
		if s.op == .Assign {
			if ident, is_ident := target.(^Expr_Ident); is_ident {
				if _, tracked := graph.by_symbol[ident.symbol]; tracked {
					revived[index] = true
					continue
				}
			}
			provider_assign_end(graph, target)
		}
		walk_flow_expr(graph, target)
	}
	for target, index in s.lhs {
		if !revived[index] {
			use_storage_after_moves(graph, target, prepared_at[index])
		}
	}
	link_unwind_before_writes(graph, s)
	// Then the writes, in order: a full assignment revives the variable.
	for target, index in s.lhs {
		if !revived[index] {
			continue
		}
		ident := target.(^Expr_Ident)
		provider_assign_end(graph, ident)
		flow_emit(graph, Flow_Event {
			kind   = .Assign,
			slot   = graph.by_symbol[ident.symbol],
			span   = expr_span(target),
			name   = ident.name,
			assign = s,
			target = index,
		})
		note_required_write(graph, ident.symbol, index < len(s.rhs) && len(s.rhs) == len(s.lhs) ? s.rhs[index] : nil)
	}
}

// The variable a place is a part of or reached through, as `xs` for
// `xs[i].count` and `p` for `p^.next`, or nil where it starts in a value.
@(private = "file")
place_root_ident :: proc(place: Expr) -> ^Expr_Ident {
	#partial switch v in place {
	case ^Expr_Ident:
		return v
	case ^Expr_Selector:
		return place_root_ident(v.operand)
	case ^Expr_Index:
		return place_root_ident(v.operand)
	case ^Expr_Postfix:
		if v.op == .Caret {
			return place_root_ident(v.operand)
		}
	}
	return nil
}

@(private = "file")
is_view :: proc(c: ^Compiler, type: Type_Id) -> bool {
	kind := underlying_kind(c, type)
	return kind == .Slice || kind == .String_View
}

// design.md "Evaluation order": an element is found in its variable's storage
// after the index is evaluated, and a destination is written after every
// operand is, so the variable is used again after what they moved since `kills`
// counted `since`. A pointer or a slice on the way was read before them.
@(private = "file")
use_storage_after_moves :: proc(graph: ^Flow_Graph, place: Expr, since: int) {
	if graph.kills == since {
		return
	}
	place := place
	for {
		#partial switch v in place {
		case ^Expr_Ident:
			walk_flow_expr(graph, v)
			return
		case ^Expr_Selector:
			place = v.operand
		case ^Expr_Index:
			place = v.operand
		case ^Expr_Postfix:
			if !v.boxed {
				return
			}
			place = v.operand
		case:
			return
		}
		if base := expr_base(place); base == nil || is_view(graph.k.c, base.type) {
			return
		}
	}
}

// What prepares destination `index` of `s`, in its turn (`Stmt_Assign.preparations`).
@(private)
walk_flow_preparations :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign, index: int) {
	for preparation in assign_preparations(s, index) {
		walk_flow_stmt(graph, preparation)
	}
}

// A clone allocates through the destination's `via`, evaluated after the value.
@(private = "file")
walk_clone_via :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign, index: int) {
	if index < len(s.rhs_clones) && s.rhs_clones[index] && index < len(s.lhs) {
		walk_flow_expr(graph, symbol_via_allocator(graph.k.c, place_root_symbol(s.lhs[index])))
	}
}

// A header declaration is scoped to the whole statement (design.md "Control-flow
// headers"), as in `emit_if`/`emit_for`/`emit_switch`; a header that declares
// nothing leaves its slice literals to the block around it (design.md "Slice
// literals"). The caller closes it with `defer leave_flow_header_scope(graph, init)`.
@(private = "file")
enter_flow_header_scope :: proc(graph: ^Flow_Graph, init: Stmt) {
	if init == nil {
		return
	}
	enter_flow_scope(graph)
	start := len(graph.in_scope)
	walk_flow_stmt(graph, init, extend = true, lends = true)
	// The initial statement's temporaries end after what it declares.
	for &action in graph.in_scope[start:] { action.temps = len(graph.temp_roots) }
	emit_panic_point(graph) // what the header goes on to evaluate may panic
}

@(private = "file")
leave_flow_header_scope :: proc(graph: ^Flow_Graph, init: Stmt) {
	if init != nil {
		leave_flow_scope(graph)
	}
}

@(private = "file")
walk_flow_if :: proc(graph: ^Flow_Graph, s: ^Stmt_If) {
	enter_flow_header_scope(graph, s.init)
	defer leave_flow_header_scope(graph, s.init)
	// The condition's temporaries end before either branch runs.
	mark := mark_temporaries(graph)
	walk_flow_expr(graph, s.cond)
	end_temporaries(graph, mark, expr_base(s.cond), expr_span(s.cond))
	entry := graph.current
	merge := new_flow_block(graph)

	graph.current = new_flow_block(graph)
	link(graph, entry, graph.current)
	walk_flow_block(graph, s.then)
	link(graph, graph.current, merge)

	// Without an `else`, the false edge goes straight to the merge: an empty block
	// would still cost the solvers their tables for it.
	if s.otherwise == nil {
		link(graph, entry, merge)
	} else {
		graph.current = new_flow_block(graph)
		link(graph, entry, graph.current)
		walk_flow_stmt(graph, s.otherwise)
		link(graph, graph.current, merge)
	}

	graph.current = merge
}

@(private = "file")
walk_flow_for :: proc(graph: ^Flow_Graph, s: ^Stmt_For) {
	enter_flow_header_scope(graph, s.init)
	defer leave_flow_header_scope(graph, s.init)
	head := new_flow_block(graph)
	link(graph, graph.current, head)
	graph.current = head
	// The condition and the update run again with what the body moved.
	if s.cond != nil && !expr_cannot_panic(graph.k.c, s.cond) {
		link_unwind(graph)
	}
	if s.cond != nil {
		mark := begin_full_expression(graph)
		walk_flow_expr(graph, s.cond)
		end_full_expression(graph, mark, s.cond)
	}
	// A condition can split into blocks of its own; both edges leave the last.
	tested := graph.current
	done := new_flow_block(graph)
	if s.cond != nil {
		link(graph, tested, done)
	}
	post := new_flow_block(graph)

	body := new_flow_block(graph)
	link(graph, tested, body)
	graph.current = body
	walk_flow_loop_body(graph, s.body, post, done)
	link(graph, graph.current, post)
	graph.current = post
	if s.post != nil {
		if !stmt_cannot_panic(graph.k.c, s.post) {
			link_unwind(graph)
		}
		enter_flow_scope(graph)
		walk_flow_stmt(graph, s.post)
		leave_flow_scope(graph)
	}
	link(graph, graph.current, head)
	graph.current = done
}

@(private = "file")
walk_flow_foreach :: proc(graph: ^Flow_Graph, s: ^Stmt_Foreach) {
	if s.kind == .Static {
		// An expansion is not a loop: its checked copies run in iterable order, and
		// the written body is never checked, so only the copies carry types.
		for copy_block in s.expansion {
			walk_flow_block(graph, copy_block)
		}
		return
	}
	place_loop := foreach_is_place_loop(s)
	iterable := s.iterable
	// The iteration borrows what it reads until the loop ends.
	held := len(graph.held)
	defer resize(&graph.held, held)
	iterated, elements, through: []int
	if graph.mode == .Lifecycle {
		append(&graph.held, ..walk_flow_reads(graph, iterable))
	} else {
		iterated, elements, through = walk_foreach_source(graph, s, place_loop)
	}
	graph.statement_temps = len(graph.temp_roots)
	// The loop owns a protocol's iterator, dropped however the loop ends.
	enter_flow_scope(graph)
	defer leave_flow_scope(graph)
	if graph.mode != .Lifecycle && s.kind == .Protocol {
		prov_note_scope_drop(graph, s.iterator_type, expr_span(iterable), "this iterator")
	}
	head := new_flow_block(graph)
	link(graph, graph.current, head)
	graph.current = head
	// A step runs again with what the body moved, and a protocol's `next` or an
	// element's clone may panic.
	clones := !s.borrows && !place_loop && s.element_type != INVALID_TYPE && type_is_managed(graph.k.c, s.element_type)
	if s.kind == .Protocol || clones {
		link_unwind(graph)
	}
	step := graph.current
	done := new_flow_block(graph)
	link(graph, step, done)
	// The iteration reads its source every step, so the loan stays live through
	// the body (design.md "Borrowing iteration"). A by-value step reads its
	// element only when it runs, so the element's own borrows are read on entering the body, not on the way
	// out: a copy of the last element may outlive the loop.
	head_reads, step_reads: []int = iterated, nil
	// Of a place reached through a carrier, a step finds what the element it lends holds
	// (`walk_foreach_binding_provenance`), so what the header read is not held.
	lends_pointed := (place_loop || s.borrows) && s.kind != .Protocol && len(through) > 0
	if (!place_loop || lends_pointed) && len(elements) > 0 {
		outer := make([dynamic]int, 0, len(iterated), graph.alloc)
		for slot in iterated {
			if !slice.contains(elements, slot) {
				append(&outer, slot)
			}
		}
		head_reads, step_reads = outer[:], lends_pointed ? nil : elements
	}
	if len(head_reads) > 0 {
		prov_emit(graph, Prov_Event{
			kind = .Live, sources = head_reads, span = expr_span(s.iterable), revives = true,
		})
	}
	// Each step reads the source through the traversal's reborrow, which a
	// read-only one kept from an earlier step's element does not conflict with.
	if len(through) > 0 {
		prov_emit(graph, Prov_Event{
			kind = .Live, sources = through, span = expr_span(s.iterable), revives = true, reads_only = !place_loop,
		})
	}
	// design.md "Iteration protocol": each step of a protocol loop calls `next`.
	if graph.mode != .Lifecycle && s.kind == .Protocol {
		prov_iteration_call_effects(graph, s.next_symbol, iterated, expr_span(s.iterable), prov_drop_region(graph, s.iterable))
	}

	body := new_flow_block(graph)
	link(graph, step, body)
	graph.current = body
	if len(step_reads) > 0 {
		prov_emit(graph, Prov_Event{
			kind = .Live, sources = step_reads, span = expr_span(s.iterable), revives = true,
		})
		// Through a view, the step reads the element as `values[i]` does, which a
		// mutable reborrow of it forbids (design.md "Weakening and reborrows").
		if s.kind != .Protocol && type_is_carrier(graph.k.c, prov_type(graph, iterable)) {
			prov_read_through(graph, step_reads, nil, expr_span(iterable))
		}
	}
	if graph.mode != .Lifecycle {
		// A step of a built-in traversal that does not lend its element clones it
		// out of the source. A protocol's `next` hands back what it hands back.
		if s.kind != .Protocol && !s.borrows && !place_loop && s.element_type != INVALID_TYPE {
			prov_copy_of_held_effects(graph, s.element_type, elements, expr_span(s.iterable))
		}
		prov_bind_foreach(graph, s, iterated, elements, through)
	}
	// design.md "By-reference iteration": a `&mut` binding's loan ends with its
	// step, and a copied element is a local of its step.
	walk_flow_loop_body(graph, s.body, head, done, s.bindings, place_loop || !s.borrows, s.kind == .Protocol && !s.borrows ? s.element_type : INVALID_TYPE)
	link(graph, graph.current, head)
	graph.current = done
}

// Evaluates what `s` traverses, in the header, for the provenance walk: `iterated` is
// what the loop holds until it ends, `elements` what the traversal of the source alone
// reads, and `through` the place loan of a source reached through a carrier.
@(private = "file")
walk_foreach_source :: proc(graph: ^Flow_Graph, s: ^Stmt_Foreach, place_loop: bool) -> (iterated, elements, through: []int) {
	iterable := s.iterable
	span := expr_span(iterable)
	if ident, plain := prov_plain_slice_local(graph, iterable); plain && !place_loop {
		iterated = prov_read_ident(graph, ident, reads_only = true) // traversed by value
	} else {
		iterated = walk_flow_expr(graph, iterable)
	}
	// design.md "Borrowing iteration": the traversal keeps the source its header
	// computed, which the body may write the variables of. A place is read again
	// at each step.
	if !prov_reads_as_place(graph, iterable) {
		iterated = prov_capture(graph, iterated, span, mutable = place_loop, keep_fresh = true)
	}
	first_read := len(graph.reborrows)
	iterated = prov_reborrow_traversal(graph, iterated, span, place_loop)
	for &reborrow in graph.reborrows[first_read:] {
		reborrow.names_element = place_loop
	}
	// A copied element keeps its own borrows without borrowing the container.
	elements = iterated
	// A diagnostic about what a step reads names what the loop traverses.
	traversed := span_text(graph.k.c, span)
	for slot in elements {
		if entry := &graph.prov_slots[slot]; entry.name == "" {
			entry.name = traversed
		}
	}
	if s.kind != .Protocol && type_is_carrier(graph.k.c, prov_type(graph, iterable)) && type_carries_borrow(graph.k.c, s.element_type).mutable {
		// The loop as a whole uses the carriers its elements hold, which its steps then
		// lend one after another (`lent_again`).
		_ = prov_load_content(graph, elements, nil, s.element_type, span)
	}
	iterated = prov_iterate(graph, s, iterated)
	through = foreach_reborrow_through_carrier(graph, s, place_loop)
	if s.kind == .Protocol {
		// The iterator was given the place, and an element may be anything it was given.
		iterated = prov_join(graph, iterated, through)
		prov_iteration_call_effects(graph, s.iter_symbol, iterated, span, prov_drop_region(graph, iterable))
	}
	prov_note_temporary(graph, iterable)
	return
}

// design.md "Borrowing iteration": the source cannot change while the
// traversal is live. A source reached through a pointer, as `items^`, has no
// root for the iterator loan, so the traversal takes a place loan of it
// instead (`prov_place_loan`), mutable for a place loop: changing the source
// through any pointer naming it, as `items.append(x)` or `p^.append(x)` for
// `p^^`, conflicts until the loop ends.
@(private = "file")
foreach_reborrow_through_carrier :: proc(graph: ^Flow_Graph, s: ^Stmt_Foreach, place_loop: bool) -> []int {
	source := s.iterable
	if type_is_carrier(graph.k.c, prov_type(graph, source)) {
		return nil
	}
	// Only the source is traversed, so another field beside it stays usable.
	carriers, below, through := prov_read_through_carrier(graph, source, reads_only = !place_loop)
	if !through {
		return nil
	}
	if place_loop {
		prov_write_through(graph, carriers, below, expr_span(source), "mutable traversal", source)
	}
	return prov_place_loan(graph, carriers, below, place_loop, "element", source, borrows = true)
}

@(private = "file")
walk_flow_loop_body :: proc(
	graph: ^Flow_Graph, body: ^Block, next, done: Block_Id,
	bindings: []Foreach_Binding = nil, all_step_locals := false, owned := INVALID_TYPE,
) {
	outer_break, outer_continue := graph.break_block, graph.continue_block
	outer_depth, outer_temps := graph.loop_depth, graph.loop_temps
	graph.break_block, graph.continue_block = done, next
	graph.loop_depth, graph.loop_temps = len(graph.in_scope), len(graph.temp_roots)
	enter_flow_scope(graph)
	if graph.mode != .Lifecycle {
		add_foreach_ref_cleanups(graph, bindings, all_step_locals)
		note_discarded_leaves(graph, bindings, owned)
	} else {
		track_owned_foreach_leaves(graph, bindings)
	}
	walk_flow_block(graph, body)
	leave_flow_scope(graph)
	graph.break_block, graph.continue_block = outer_break, outer_continue
	graph.loop_depth, graph.loop_temps = outer_depth, outer_temps
}

// design.md "Element bindings": an owned leaf is a local of its step, so
// `move` and `drop` end it as they end any local.
@(private = "file")
track_owned_foreach_leaves :: proc(graph: ^Flow_Graph, bindings: []Foreach_Binding) {
	for binding in bindings {
		if len(binding.group) > 0 {
			track_owned_foreach_leaves(graph, binding.group)
			continue
		}
		sym := symbol_of(graph.k.c, binding.symbol)
		if sym != nil && sym.borrowed_binding == .None {
			track_owned_binding(graph, binding.symbol, sym)
		}
	}
}

// What a step hands over that a `_` takes is dropped with the step. `element` is the
// type `bindings` take apart, when the step owns it.
@(private = "file")
note_discarded_leaves :: proc(graph: ^Flow_Graph, bindings: []Foreach_Binding, element: Type_Id) {
	info := underlying_info(graph.k.c, element)
	if info == nil {
		return
	}
	fields: []Symbol_Id
	if len(bindings) > 1 && info.kind == .Struct {
		fields = named_fields(graph.k.c, info)
	}
	for binding, position in bindings {
		type := element
		if len(bindings) > 1 {
			if position >= len(fields) { return }
			type = symbol_of(graph.k.c, fields[position]).type
		}
		if len(binding.group) > 0 {
			note_discarded_leaves(graph, binding.group, type)
		} else if binding.symbol == INVALID_SYMBOL {
			prov_note_scope_drop(graph, type, binding.name.span, "this element")
		}
	}
}

// What a message calls `sym`: a union argument expansion's payload has no written name,
// and is what the program names the union for.
@(private)
flow_symbol_name :: proc(graph: ^Flow_Graph, sym: ^Symbol) -> string {
	name := identifier_text(graph.k.c, sym.name)
	if graph.dispatch != nil && name == DISPATCH_PAYLOAD {
		return source_text(graph.k.c, graph.dispatch.subject)
	}
	return name
}

// An owned binding starts live (design.md "Variable declarations"; see
// `track_local`).
@(private = "file")
track_owned_binding :: proc(graph: ^Flow_Graph, symbol: Symbol_Id, sym: ^Symbol) {
	slot := track_local(graph, symbol, sym)
	flow_emit(graph, Flow_Event {
		kind = .Init,
		slot = slot,
		span = sym.span,
		name = flow_symbol_name(graph, sym),
	})
}

@(private = "file")
add_foreach_ref_cleanups :: proc(graph: ^Flow_Graph, bindings: []Foreach_Binding, all: bool) {
	for binding in bindings {
		if len(binding.group) > 0 {
			add_foreach_ref_cleanups(graph, binding.group, all)
			continue
		}
		// An owned leaf is a local of its step, even beside lent siblings.
		sym := symbol_of(graph.k.c, binding.symbol)
		if sym != nil && (all || binding.is_ref || sym.borrowed_binding == .None) {
			root := prov_root_for_symbol(graph, binding.symbol)
			register_cleanup(graph, {kind = .Prov_Root, root = root, span = binding.name.span})
		}
	}
}

// A union argument expansion's switch is walked here too: each case's `arm` is
// its value, and the loans the call carries are every arm's (design.md "Union
// argument expansion").
@(private = "file")
walk_flow_switch :: proc(graph: ^Flow_Graph, s: ^Stmt_Switch) -> []int {
	enter_flow_header_scope(graph, s.init)
	// A subject's temporaries end with the statement, before what an initial
	// statement declared, which they may borrow.
	mark, outer_temps := mark_temporaries(graph), graph.statement_temps
	defer {
		if s.init != nil {
			end_temporaries(graph, mark, expr_base(s.subject), expr_span(s.subject))
		}
		graph.statement_temps = outer_temps
		leave_flow_header_scope(graph, s.init)
	}
	// A switch over a temporary consumes it into the case binding; one over a
	// place borrows it, for the whole switch.
	consumes := s.kind != .Value && s.subject != nil &&
		!expression_is_borrowed_place(s.subject)
	held := len(graph.held)
	defer resize(&graph.held, held)
	subject, tested, tested_held: []int
	if graph.mode != .Lifecycle && s.kind == .Value {
		// Each test reads the subject once its value is evaluated.
		values_write := false
		for c in s.cases {
			values_write ||= prov_indices_may_write(graph.k.c, c.values)
		}
		tested, tested_held = prov_walk_operand(graph, s.subject, values_write)
	} else if graph.mode == .Lifecycle && s.kind != .Value && !consumes {
		append(&graph.held, ..walk_flow_reads(graph, s.subject))
	} else {
		subject = walk_flow_expr(graph, s.subject)
	}
	if graph.mode != .Lifecycle && !consumes {
		prov_note_temporary(graph, s.subject)
	}
	graph.statement_temps = len(graph.temp_roots)
	kills, unwind_kills := graph.kills, graph.unwind_kills
	defer relink_after_arms(graph, kills, unwind_kills)
	merge := new_flow_block(graph)
	bodies := make([]Block_Id, len(s.cases), graph.alloc)
	for _, index in s.cases {
		bodies[index] = new_flow_block(graph)
	}
	if s.kind == .Value {
		// design.md "switch statement": values are tested in order, stopping at the
		// first match, and the default runs only once every test has failed.
		fallback := s.exhaustive ? NO_BLOCK : merge
		for c, index in s.cases {
			if len(c.values) == 0 {
				fallback = bodies[index]
				continue
			}
			for value in c.values {
				test := begin_full_expression(graph)
				held := walk_flow_expr(graph, value)
				if graph.mode != .Lifecycle && s.subject != nil {
					prov_equality_effects(graph, expr_base(s.subject).type, prov_join(graph, tested_held, held), expr_span(value))
					prov_release_hold(graph, tested, expr_span(value))
				}
				end_full_expression(graph, test, value)
				link(graph, graph.current, bodies[index])
				next := new_flow_block(graph)
				link(graph, graph.current, next)
				graph.current = next
			}
		}
		link(graph, graph.current, fallback)
	} else {
		for _, index in s.cases {
			link(graph, graph.current, bodies[index])
		}
		if !s.exhaustive {
			link(graph, graph.current, merge)
		}
	}
	arms := begin_arms(graph)
	roots := len(graph.temp_roots)
	arm_roots := make([dynamic]Root_Id, graph.alloc)
	carried := make([dynamic]int, graph.alloc)
	shared_view: Prov_Case_View
	for c, index in s.cases {
		graph.current = bodies[index]
		enter_flow_scope(graph)
		if graph.mode != .Lifecycle {
			// A case that names nothing takes no view of the subject, which was
			// read above: a loan per case is a loan per block, and the solver's
			// tables grow with both.
			if len(c.fields) == 0 && c.binding_symbol != INVALID_SYMBOL {
				prov_bind_case_name(graph, s, c.binding_symbol, c.binding_ref, prov_case_payload(graph, s, c, subject), c.span, consumes, c.variant_indices, &shared_view)
			}
			// design.md "Inspecting a union": each field binding is that field of
			// the payload, borrowed apart from its siblings.
			if consumes && len(c.fields) == 0 && c.binding_symbol == INVALID_SYMBOL {
				unbound := prov_type(graph, s.subject)
				if len(c.variant_indices) == 1 {
					unbound = union_variant_payload(graph.k.c, unbound, c.variant_indices[0])
				}
				prov_note_scope_drop(graph, unbound, c.span, "this payload")
			}
			for field in c.fields {
				if field.symbol == INVALID_SYMBOL {
					if consumes { prov_note_scope_drop(graph, field.type, c.span, "this field") }
					continue
				}
				sources := prov_case_field(graph, s, c, field, subject)
				prov_bind_case_name(graph, s, field.symbol, field.is_ref, sources, c.span, consumes, c.variant_indices, &shared_view, field.slot)
			}
		} else {
			track_case_binding(graph, c.binding_symbol, consumes)
			for field in c.fields {
				track_case_binding(graph, field.symbol, consumes)
			}
		}
		walk_flow_stmts(graph, c.stmts)
		if c.arm != nil {
			emit_panic_point(graph)
			append(&carried, ..walk_flow_expr(graph, c.arm))
			leave_flow_arm(graph)
		} else {
			leave_flow_scope(graph)
		}
		if graph.current != NO_BLOCK { append(&arm_roots, ..graph.temp_roots[roots:]) }
		resize(&graph.temp_roots, roots)
		link(graph, graph.current, merge)
	}
	append(&graph.temp_roots, ..arm_roots[:])
	forget_arm_values(graph, arms, carried[:])
	graph.current = merge
	return carried[:]
}

// A consuming switch's binding is an ordinary local of its case.
@(private = "file")
track_case_binding :: proc(graph: ^Flow_Graph, symbol: Symbol_Id, consumes: bool) {
	if !consumes || symbol == INVALID_SYMBOL {
		return
	}
	if sym := symbol_of(graph.k.c, symbol); sym != nil {
		track_owned_binding(graph, symbol, sym)
	}
}

// ------------------------------------------------------------ expressions --

// Walks each of `exprs` for its events alone, as an absent argument's nil.
@(private)
walk_flow_each :: proc(graph: ^Flow_Graph, exprs: []Expr) {
	for e in exprs {
		walk_flow_expr(graph, e)
	}
}

// Walks an expression (nil is a no-op) in evaluation order and returns the
// carrier slots holding the loans its value carries.
@(private)
walk_flow_expr :: proc(graph: ^Flow_Graph, e: Expr) -> (carried: []int) {
	assert(!graph.replaying_facts, "fact replay evaluated source syntax")
	// Nor may what is absent panic, as `link_unwind_after_moves` would take it to.
	if e == nil {
		return nil
	}
	prov := graph.mode != .Lifecycle
	// design.md "Widening by label": the smaller union is evaluated, and then each
	// of its alternatives is one of the larger.
	if prov && expr_base(e) != nil {
		repr := prov_repr(graph, e)
		if union_widens_to(graph.k.c, repr.widened_from, repr.type) {
			prov_begin_conversion(graph, e, .Widening)
			narrow := walk_flow_expr(graph, e)
			prov_end_conversion(graph)
			return prov_project_content(graph, narrow, repr.widened_from, nil, repr.type, expr_span(e))
		}
	}
	if prov {
		prov_note_proc_value(graph, e)
	}
	// Once its operands' own temporaries are made, which end after it.
	defer if prov {
		prov_note_read_temporaries(graph, e)
	}
	// After the operands, as the operation itself may panic. A copy of a local
	// panics before it could become the local's move.
	_, is_ident := e.(^Expr_Ident)
	if is_ident {
		link_unwind_after_moves(graph, e)
	}
	defer if !is_ident {
		link_unwind_after_moves(graph, e)
	}
	// An extended temporary keeps what it carries live until its drop, though
	// the borrow extending it may name only a field of it.
	defer if prov {
		if base := expr_base(e); base != nil {
			if base.extended {
				graph.extended_content[base] = carried
			}
			if base.copied_as != INVALID_TYPE {
				prov_copy_of_held_effects(graph, base.copied_as, carried, base.span)
			}
		}
	}
	// design.md "Variadic parameters", "Borrowed callable views": an implicit view
	// borrows the place it came from.
	if prov && expr_base(e) != nil {
		repr := prov_repr(graph, e)
		if repr.erased_from != INVALID_TYPE {
			return prov_erase(graph, e)
		}
		if repr.view_from != INVALID_TYPE {
			return prov_owner_view(graph, e)
		}
	}
	switch v in e {
	case ^Expr_Ident:
		if !prov {
			if slot, tracked := graph.by_symbol[v.symbol]; tracked {
				flow_emit(graph, Flow_Event{kind = .Use, slot = slot, span = v.span, name = v.name})
				if len(graph.operands) > 0 {
					note_operand_use(graph, v, slot)
				}
				if v.return_uses == .Once && v.copied_as != INVALID_TYPE && graph.current != NO_BLOCK && !slice.contains(graph.held[:], slot) {
					append(&graph.returned_copies, Returned_Copy{graph.current, len(graph.blocks[graph.current].events) - 1, v})
				}
			}
			return nil
		}
		return prov_read_ident(graph, v)

	case ^Expr_Move:
		provider_move_end(graph, v)
		if prov {
			consumed := prov_consume(graph, v.value, v.span, !v.implicit ? "moved" : v.returned ? RETURNED_VERB : LAST_USE_VERB)
			// design.md "Global write effects": a copy last-use transfer made a move
			// still counts, as the program cannot tell which it gets.
			if copied := expr_base(v.value).copied_as; v.implicit && copied != INVALID_TYPE {
				prov_copy_of_held_effects(graph, copied, consumed, v.span)
			}
			return consumed
		}
		// `Kill` alone: it already requires the source live.
		walk_flow_operand(graph, v.value, .Kill, v.span, "moved", returned = v.returned)

	case ^Expr_Call:
		if v.dispatch != nil {
			outer := graph.dispatch
			graph.dispatch = v.dispatch
			defer graph.dispatch = outer
			return walk_flow_switch(graph, v.dispatch)
		}
		loans := walk_flow_call(graph, v)
		// design.md "Diverging procedures": once its operands are evaluated, a
		// diverging call ends the path, so nothing after it is reached.
		if v != graph.spawned && call_diverges(graph.k.c, v) {
			link_unwind_after_moves(graph, e)
			graph.current = NO_BLOCK
		}
		return loans

	case ^Expr_Binary:
		if prov && v.resolution.kind == .User_Operator {
			return prov_call(graph, prov_operator_call(graph, v))
		}
		first, second := v.lhs, v.rhs
		if v.right_first {
			first, second = second, first
		}
		if v.op == .And_And || v.op == .Or_Or {
			walk_flow_expr(graph, first)
			merge := fork_flow_branch(graph)
			walk_flow_expr(graph, second)
			link(graph, graph.current, merge)
			graph.current = merge
		} else if prov {
			hold, held := prov_walk_operand(graph, first, prov_expr_may_write(graph.k.c, second))
			held = prov_join(graph, held, walk_flow_expr(graph, second))
			prov_operator_effects(graph, v, held)
			prov_note_fresh_owner(graph, v)
			prov_release_hold(graph, hold, v.span)
		} else {
			walk_flow_expr(graph, first)
			walk_flow_expr(graph, second)
		}

	case ^Expr_Unary:
		if prov && v.op == .Amp {
			return prov_borrow_place(graph, v.operand, v.mutable, v.span, "pointer")
		}
		if prov && v.resolution.kind == .User_Operator {
			return prov_call(graph, prov_operator_call(graph, v))
		}
		walk_flow_expr(graph, v.operand)

	case ^Expr_Postfix:
		if prov && v.op == .Caret {
			return prov_read_deref(graph, v)
		}
		operand_loans := walk_flow_expr(graph, v.operand)
		if v.op == .Or_Return {
			return walk_flow_or_return(graph, v, operand_loans)
		}

	case ^Expr_Selector:
		if prov {
			return prov_read_selector(graph, v)
		}
		walk_flow_expr(graph, v.operand)

	case ^Expr_Index:
		if prov {
			return prov_read_index(graph, v)
		}
		walk_flow_expr(graph, v.operand)
		since := graph.kills
		for index in v.indices {
			walk_flow_expr(graph, index)
		}
		use_storage_after_moves(graph, v, since)

	case ^Expr_Slice:
		if prov {
			return prov_slice(graph, v)
		}
		walk_flow_expr(graph, v.operand)
		since := graph.kills
		walk_flow_expr(graph, v.lo)
		walk_flow_expr(graph, v.hi)
		if !is_view(graph.k.c, expr_base(v.operand).type) {
			use_storage_after_moves(graph, v.operand, since)
		}

	case ^Expr_Composite:
		return walk_flow_composite(graph, v)

	case ^Expr_Cond:
		return walk_flow_cond(graph, v)

	case ^Expr_Propagated_Error:
		// A fresh value: moved out of a temporary, or copied out of a place.
		return graph.propagated_errors[v.owner]

	case ^Expr_Or_Else:
		return walk_flow_or_else(graph, v)

	case ^Expr_Range:
		walk_flow_expr(graph, v.lo)
		walk_flow_expr(graph, v.hi)

	case ^Expr_Literal, ^Expr_Proc, ^Expr_Proc_Group, ^Expr_Operator,
	     ^Expr_Error,
	     ^Type_Pointer, ^Type_C_Pointer, ^Type_Slice, ^Type_Dynamic_Array,
	     ^Type_Array, ^Type_Map, ^Type_Distinct, ^Type_Dyn, ^Type_Type,
	     ^Type_Poly, ^Type_Proc, ^Type_Record, ^Type_Anon_Record, ^Type_Anon_Union, ^Type_Enum, ^Type_Interface:
	}
	return nil
}

@(private = "file")
walk_flow_composite :: proc(graph: ^Flow_Graph, v: ^Expr_Composite) -> []int {
	prov := graph.mode != .Lifecycle
	held := len(graph.held_owners)
	defer resize(&graph.held_owners, held)
	// A non-empty container literal evaluates its destination's `via` first.
	if len(v.elements) > 0 {
		walk_flow_expr(graph, v.via)
		if prov && type_is_container(graph.k.c, prov_type(graph, v)) {
			prov_note_fresh_owner(graph, v, v.via)
		}
	}
	if prov {
		if prov_repr(graph, v).backing != INVALID_TYPE {
			return prov_slice_literal(graph, v, carrier_is_mutable(graph.k.c, prov_type(graph, v)))
		}
		if content := prov_temp_content(graph, prov_type(graph, v)); len(content) > 0 {
			return prov_composite_content(graph, v, content, prov_type(graph, v))
		}
	}
	is_map := underlying_kind(graph.k.c, prov_type(graph, v)) == .Map
	for element, index in v.elements {
		lent: []int
		if is_map {
			walk_flow_expr(graph, element.key)
			if prov {
				prov_hold_owner(graph, element.key)
				lent = prov_lend_copied_place(graph, element.key)
			}
		}
		loans := walk_flow_expr(graph, element.value)
		if prov {
			prov_use_lent_place(graph, lent, v.span)
			prov_hold_owner(graph, element.value)
			prov_repeated_element_effects(graph, v, prov_type(graph, v), index, loans)
			// Each entry is inserted once its value is evaluated.
			if is_map { prov_key_effects(graph, prov_type(graph, v), nil, v.span) }
		}
	}
	return nil
}

// Where an expression's arms leave: the block, and the first slot an arm makes.
@(private = "file")
Arms_Mark :: struct {
	entry: Block_Id,
	slots: int,
}

@(private = "file")
begin_arms :: proc(graph: ^Flow_Graph) -> Arms_Mark {
	return {graph.current, graph.mode == .Lifecycle ? 0 : len(graph.prov_slots)}
}

// The value of an expression joins what each of its arms `carried`, on whichever path
// ran. The slots an arm made hold nothing where another ran: one an earlier round of a
// loop took may have ended since. So they are emptied where the arms leave.
@(private = "file")
forget_arm_values :: proc(graph: ^Flow_Graph, arms: Arms_Mark, carried: []int) {
	if graph.mode == .Lifecycle {
		return
	}
	current := graph.current
	defer graph.current = current
	graph.current = arms.entry
	for slot in carried {
		if slot >= arms.slots && graph.prov_slots[slot].symbol == INVALID_SYMBOL && !prov_slot_is_stored(graph.prov_slots[slot]) {
			prov_emit(graph, Prov_Event{kind = .Def, slot = slot, loan = NO_LOAN})
		}
	}
}

// A branch's temporaries and cleanups reach the merge only if the branch does.
@(private = "file")
walk_flow_cond :: proc(graph: ^Flow_Graph, v: ^Expr_Cond) -> []int {
	walk_flow_expr(graph, v.cond)
	kills, unwind_kills := graph.kills, graph.unwind_kills
	defer relink_after_arms(graph, kills, unwind_kills)
	roots, cleanups := len(graph.temp_roots), len(graph.in_scope)
	arms := begin_arms(graph)
	merge := new_flow_block(graph)
	graph.current = new_flow_block(graph)
	link(graph, arms.entry, graph.current)
	then_loans := walk_flow_expr(graph, v.then)
	then_reaches := graph.current != NO_BLOCK
	then_roots: []Root_Id
	then_cleanups: []Flow_Cleanup
	if then_reaches {
		then_roots = slice.clone(graph.temp_roots[roots:], graph.alloc)
		then_cleanups = slice.clone(graph.in_scope[cleanups:], graph.alloc)
	}
	resize(&graph.temp_roots, roots)
	resize(&graph.in_scope, cleanups)
	link(graph, graph.current, merge)
	graph.current = new_flow_block(graph)
	link(graph, arms.entry, graph.current)
	else_loans := walk_flow_expr(graph, v.otherwise)
	else_reaches := graph.current != NO_BLOCK
	if !else_reaches {
		resize(&graph.temp_roots, roots)
		resize(&graph.in_scope, cleanups)
	}
	append(&graph.temp_roots, ..then_roots)
	append(&graph.in_scope, ..then_cleanups)
	link(graph, graph.current, merge)
	graph.current = then_reaches || else_reaches ? merge : NO_BLOCK
	carried := prov_join(graph, then_loans, else_loans)
	forget_arm_values(graph, arms, carried)
	return carried
}

@(private = "file")
walk_flow_or_else :: proc(graph: ^Flow_Graph, v: ^Expr_Or_Else) -> []int {
	value_loans := walk_flow_expr(graph, v.value)
	shape, _ := fallible_of(graph.k.c, prov_type(graph, v.value))
	drops_error :: proc(graph: ^Flow_Graph, v: ^Expr_Or_Else, shape: Fallible) {
		if graph.mode != .Lifecycle && !v.borrows {
			prov_drop_effects(graph, shape.failure_type, v.span, "the replaced error", unnamed = true)
		}
	}
	// design.md "or_else expression": the failure leaves through its exit,
	// which runs the cleanups the statement would, and only success resumes.
	if v.exit != nil {
		resume := fork_flow_branch(graph)
		drops_error(graph, v, shape)
		walk_flow_stmt(graph, v.exit)
		graph.current = resume
		return prov_payload_content(graph, value_loans, prov_type(graph, v.value), {shape.success}, prov_type(graph, v), v.span)
	}
	arms := begin_arms(graph)
	merge := fork_flow_branch(graph)
	drops_error(graph, v, shape)
	fallback_loans := walk_flow_expr(graph, v.fallback)
	forget_arm_values(graph, arms, fallback_loans)
	link(graph, graph.current, merge)
	graph.current = merge
	payload := prov_payload_content(graph, value_loans, prov_type(graph, v.value), {shape.success}, prov_type(graph, v), v.span)
	return prov_join(graph, payload, fallback_loans)
}

// design.md "or_return operator": a failure operand leaves through its `return`,
// as an `or_else` exit does; a mapper's error carries the operand's failure
// content. The success payload carries the operand's loans and regions.
@(private = "file")
walk_flow_or_return :: proc(graph: ^Flow_Graph, v: ^Expr_Postfix, operand_loans: []int) -> []int {
	prov := graph.mode != .Lifecycle
	resume := fork_flow_branch(graph)
	shape, _ := fallible_of(graph.k.c, prov_type(graph, v.operand))
	if v.failure_exit != nil {
		if prov && v.failure_maps {
			graph.propagated_errors[v] = prov_payload_content(
				graph, operand_loans, prov_type(graph, v.operand), {shape.failure}, shape.failure_type, v.span,
			)
		} else if prov && !v.borrows {
			// A replacement drops a temporary's error before it runs.
			prov_drop_effects(graph, shape.failure_type, v.op_span, "the replaced error", unnamed = true)
		}
		walk_flow_stmt(graph, v.failure_exit)
	} else if prov {
		outer := graph.returning
		held := prov_or_return_escape(graph, v, operand_loans)
		emit_cleanups(graph, 0, v, failing = true)
		graph.returning = outer
		prov_entry_report_effects(graph, held, v.span)
		if len(held) > 0 {
			prov_emit(graph, Prov_Event{kind = .Live, sources = held, span = v.span})
		}
	} else {
		emit_cleanups(graph, 0, v, failing = true)
	}
	graph.current = resume
	return prov_payload_content(graph, operand_loans, prov_type(graph, v.operand), {shape.success}, prov_type(graph, v), v.span)
}

@(private = "file")
walk_flow_operand :: proc(graph: ^Flow_Graph, operand: Expr, kind: Flow_Event_Kind, span: Span, verb: string, returned := false) {
	if ident, is_ident := operand.(^Expr_Ident); is_ident {
		if slot, tracked := graph.by_symbol[ident.symbol]; tracked {
			flow_emit(graph, Flow_Event{kind = kind, slot = slot, span = span, name = ident.name, verb = verb, returned = returned})
			return
		}
	}
	walk_flow_expr(graph, operand)
}

// design.md "Evaluation order": the receiver of a method, a text operation, or a
// `dyn` slot is evaluated once, as `bound[0]`, though it is also the callee's
// operand. A walk takes it as the argument alone, so `move(value).method()` kills
// its source once.
call_receiver_is_bound :: proc(c: ^Compiler, v: ^Expr_Call) -> bool {
	if len(v.bound) == 0 {
		return false
	}
	#partial switch _ in v.operation {
	case Call_Dyn_Slot, Call_Text:
		return true
	}
	sym := symbol_of(c, v.resolution.chosen_overload)
	return sym != nil && sym.has_receiver
}

@(private = "file")
walk_flow_call :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> []int {
	#partial switch operation in v.operation {
	case Call_Enum_From_Int:
		walk_flow_expr(graph, v.bound[0])
		return nil
	case Call_Box_Unbox:
		// The payload carries what the consumed box carried below its one step.
		loans := walk_flow_expr(graph, v.bound[0])
		if graph.mode == .Lifecycle {
			return nil
		}
		return prov_project_content(graph, loans, prov_type(graph, v.bound[0]), {proj_wild()}, prov_type(graph, v), v.span)
	case Call_Union_As:
		loans := walk_flow_expr(graph, v.bound[0])
		if graph.mode == .Lifecycle {
			return nil
		}
		// It clones the payload out, of a temporary that ends with the statement.
		prov_note_temporary(graph, v.bound[0])
		from, payload := prov_type(graph, v.bound[0]), union_variant_payload(graph.k.c, prov_type(graph, v.bound[0]), operation.index)
		held := prov_project_content(graph, loans, from, {proj_field(operation.index)}, payload, v.span)
		prov_copy_of_held_effects(graph, payload, held, v.span)
		return prov_wrapped_content(graph, v, held, payload, 1)
	case Call_Union_Construct:
		loans: []int
		if len(v.bound) == 1 {
			loans = walk_flow_expr(graph, v.bound[0])
		}
		return graph.mode == .Lifecycle ? nil : prov_variant_content(graph, v, operation.index, loans)
	case Call_Reflect:
		// `field.get(value)` reads the place `field.pointer(value)^`.
		if operation.op == .Field_Get {
			carriers := walk_flow_expr(graph, v.bound[0])
			return graph.mode == .Lifecycle ? nil : prov_load_content(graph, carriers, nil, prov_type(graph, v), v.span)
		}
	}
	builtin := Builtin_Kind.None
	if sym := symbol_of(graph.k.c, v.resolution.symbol); sym != nil && sym.kind == .Builtin {
		builtin = sym.builtin
	}
	#partial switch builtin {
	// Unevaluated operands read nothing (design.md "Variable declarations").
	case .Size_Of, .Align_Of, .Offset_Of, .Is_Copyable, .Is_Union, .Type_Of, .Source_Location:
		return nil
	}
	provider_container_moves(graph, v)
	if graph.mode == .Lifecycle && call_provider_op(graph.k.c, v) == .Handle &&
	   len(v.bound) > 0 && prov_expr_is_temporary(v.bound[0]) {
		graph.temp_provider_count += 1
	}
	if graph.mode != .Lifecycle {
		out := prov_call(graph, v)
		provider_container_end(graph, v)
		prov_container_drop_effects(graph, v)
		return out
	}
	#partial switch builtin {
	case .Exchange:
		// The destination must be live and stays live (design.md "Exchange").
		if len(v.bound) == 2 {
			provider_exchange_end(graph, v)
			walk_flow_operand(graph, v.bound[0], .Use, v.span, "exchanged")
			since := graph.kills
			walk_flow_expr(graph, v.bound[1])
			use_storage_after_moves(graph, v.bound[0], since)
		}
		return nil
	case .Unsafe_Take, .Unsafe_Write, .Unsafe_Storage:
		walk_flow_each(graph, v.bound)
		return nil
	case .Drop:
		if len(v.bound) == 1 {
			provider_drop_end(graph, v)
			walk_flow_operand(graph, v.bound[0], .Kill, v.span, "dropped")
		}
		return nil
	}
	if !call_receiver_is_bound(graph.k.c, v) {
		walk_flow_expr(graph, v.callee)
	}
	stores := call_may_store(graph.k.c, v)
	for step in 0 ..< len(v.bound) {
		index := call_slot_at(v, step)
		if v.is_variadic && index == v.variadic_slot && !v.variadic_forwards {
			walk_variadic_pack(graph, v, stores)
		} else if stores {
			walk_flow_stored(graph, v.bound[index])
		} else {
			walk_flow_expr(graph, v.bound[index])
		}
	}
	if len(v.bound) == 0 {
		for argument in v.args {
			walk_flow_expr(graph, argument.value)
		}
	}
	provider_container_end(graph, v)
	note_reset_point(graph, v)
	return nil
}

// An unforwarded variadic pack's operands in written order.
@(private = "file")
walk_variadic_pack :: proc(graph: ^Flow_Graph, v: ^Expr_Call, stores: bool) {
	for operand in v.variadic_pack {
		if stores {
			walk_flow_stored(graph, operand.value)
		} else {
			walk_flow_expr(graph, operand.value)
		}
	}
}

// The next argument a call passes to an `@(allocator_reset)` parameter. A walk
// that acts on these needs the reset point `call_is_reset` has it note.
@(private)
call_reset_arguments :: proc(c: ^Compiler, v: ^Expr_Call, cursor: ^int) -> (argument: Expr, more: bool) {
	proc_type := call_proc_type(c, v)
	for cursor^ < len(v.bound) {
		index := cursor^
		cursor^ += 1
		if v.bound[index] != nil && proc_param_resets(c, proc_type, index) {
			return v.bound[index], true
		}
	}
	return nil, false
}

// `free_all`, or an argument to an `@(allocator_reset)` parameter.
@(private = "file")
call_is_reset :: proc(c: ^Compiler, v: ^Expr_Call) -> bool {
	if sym := symbol_of(c, v.resolution.symbol); sym != nil && sym.builtin == .Free_All {
		return true
	}
	cursor := 0
	_, resets := call_reset_arguments(c, v, &cursor)
	return resets
}

// After the arguments, which may themselves move an owner out.
@(private = "file")
note_reset_point :: proc(graph: ^Flow_Graph, v: ^Expr_Call) {
	if !call_is_reset(graph.k.c, v) {
		return
	}
	key := reset_key(graph, v)
	graph.k.c.reset_dead[key] = {}
	if len(graph.tracked) > 0 {
		flow_emit(graph, Flow_Event{kind = .Reset_Point, span = v.span, reset = key, call = v})
	}
}

// ------------------------------------------------------------ last uses --

// The verb a borrow diagnostic uses for a move the program did not write.
LAST_USE_VERB :: "moved by its last use"

// And for the move a `return` makes of a local its value is built from
// (design.md "Returned constructions").
RETURNED_VERB :: "moved into the returned value"

// design.md "Last-use transfer": a clone of a whole local that no path reads
// again, bound itself or as an operand of the construction bound, becomes a
// move of it, unless something may still borrow it. A read is
// a use, a move, or a drop; a new value ends the old one's reads. The events
// stay in place, with the move's `Kill` where its `Use` was, so the forward
// solve that follows sees the local end there.
settle_last_uses :: proc(graph: ^Flow_Graph) {
	if !committing(graph.k.c) {
		return
	}
	if len(graph.required) > 0 {
		report_unread_required(graph)
	}
	if len(graph.last_uses) > 0 {
		transfer_last_uses(graph)
	}
	if len(graph.returned_copies) > 0 {
		note_returned_copies(graph)
	}
}

// compiler-guide.md "Copy-cost diagnostics": the copies a returned value makes, as
// `return box(list);` does, that a written `move` would replace: nothing reads the
// local afterwards, as a deferred statement may, or may still borrow it. A body
// with a provider of its own may have the local in a region that ends here.
@(private = "file")
note_returned_copies :: proc(graph: ^Flow_Graph) {
	for local in graph.tracked {
		if sym := symbol_of(graph.k.c, local.symbol); sym != nil && type_carries_provider(graph.k.c, sym.type) {
			return
		}
	}
	rows := solve_reads(graph, through_unwind = false)
	reads := make([]u64, rows.words, graph.alloc)
	// A panic later in the statement runs what an `errdefer` reads too. The copy is no
	// kill, so no edge says so, and a read on any unwind path counts.
	unwound := make([]u64, rows.words, graph.alloc)
	for block, index in graph.blocks {
		if !block.unwind { continue }
		for word, at in read_row(rows, Block_Id(index)) {
			unwound[at] |= word
		}
	}
	for copied in graph.returned_copies {
		slot := graph.by_symbol[copied.ident.symbol]
		copied.ident.returned_last = !reads_get(unwound, slot) && !read_after(graph, rows, copied.block, copied.event, reads)
	}
}

// design.md "@(require_results)": a required result no path reads before it
// is overwritten or leaves scope was dropped unseen. One lent elsewhere may
// be read through the borrow. What an unwind's deferred statements read keeps
// no result from going unread, and unreachable code has no obligation.
@(private = "file")
report_unread_required :: proc(graph: ^Flow_Graph) {
	rows := solve_reads(graph, through_unwind = false)
	reads := make([]u64, rows.words, graph.alloc)
	for write in graph.required {
		if !graph.blocks[write.block].reached {
			continue
		}
		event := graph.blocks[write.block].events[write.event]
		if read_after(graph, rows, write.block, write.event, reads) {
			continue
		}
		what := write.source != "" ? concat(graph.k.c, "the result of `", write.source, "`") : "the result of this call"
		errorf(
			graph.k.c, event.span, "L0698",
			"%s stored in `%s` is never read before it is overwritten or goes out of scope: inspect it, or discard it with `_ = ...`",
			what, event.name,
		)
	}
}

// A deferred copy is one node at every exit it expands at, so it becomes a
// move only when no expansion's source is read again, on an unwind or otherwise.
@(private = "file")
transfer_last_uses :: proc(graph: ^Flow_Graph) {
	rows := solve_reads(graph, through_unwind = true)
	reads := make([]u64, rows.words, graph.alloc)
	kept := make(map[^bool]bool, allocator = graph.alloc)
	for use in graph.last_uses {
		if read_after(graph, rows, use.block, use.event, reads) {
			kept[use.clone] = true
		}
	}
	for use in graph.last_uses {
		if use.clone in kept {
			continue
		}
		// The verb stays the copy's, so a liveness error reads as the use written.
		graph.blocks[use.block].events[use.event].kind = .Kill
		// An earlier expansion may already have made it a move.
		if use.clone^ {
			use.clone^ = false
			ident := use.site^.(^Expr_Ident)
			moved := new(Expr_Move, graph.k.c.semantic_allocator)
			moved.span, moved.type, moved.value_category = ident.span, ident.type, .Value
			moved.value = ident
			moved.implicit = true
			use.site^ = moved
			if use.also != nil {
				use.also^ = moved
			}
		}
	}
}

// Per block, the locals its code and successors may read, packed one row of
// `words` per block.
@(private = "file")
Read_Rows :: struct {
	bits:           []u64,
	words:          int,
	through_unwind: bool,
}

@(private = "file")
read_row :: proc(rows: Read_Rows, block: Block_Id) -> []u64 {
	return rows.bits[int(block) * rows.words:][:rows.words]
}

@(private = "file")
reads_get :: proc(row: []u64, slot: int) -> bool {
	return row[slot / 64] & (u64(1) << uint(slot % 64)) != 0
}

// Whether the slot of event `event` in `block` is read after that event, or is
// lent and so may be read through the borrow. `scratch` holds one row.
@(private = "file")
read_after :: proc(graph: ^Flow_Graph, rows: Read_Rows, block: Block_Id, event: int, scratch: []u64) -> bool {
	events := graph.blocks[block].events[:]
	slot := events[event].slot
	if graph.lent[slot] {
		return true
	}
	reads_at_exit(graph, rows, block, scratch)
	reads_before(events, event + 1, scratch)
	return reads_get(scratch, slot)
}

// Backward to a fixed point: reads only grow, so this stops. A block whose
// reads change wakes its predecessors.
@(private = "file")
solve_reads :: proc(graph: ^Flow_Graph, through_unwind: bool) -> Read_Rows {
	rows := Read_Rows{words = (len(graph.tracked) + 63) / 64, through_unwind = through_unwind}
	rows.bits = make([]u64, rows.words * len(graph.blocks), graph.alloc)
	reads := make([]u64, rows.words, graph.alloc)
	queue := block_queue_last_first(graph)
	for block in block_queue_pop(&queue) {
		reads_at_exit(graph, rows, block, reads)
		reads_before(graph.blocks[block].events[:], 0, reads)
		if row := read_row(rows, block); !slice.equal(reads, row) {
			copy(row, reads)
			block_queue_wake_all(&queue, graph.blocks[block].preds[:])
		}
	}
	return rows
}

// Which locals a block's successors may read.
@(private = "file")
reads_at_exit :: proc(graph: ^Flow_Graph, rows: Read_Rows, block: Block_Id, reads: []u64) {
	slice.zero(reads)
	for successor in graph.blocks[int(block)].succs {
		if !rows.through_unwind && graph.blocks[int(successor)].unwind && !graph.blocks[int(block)].unwind {
			continue
		}
		for word, at in read_row(rows, successor) {
			reads[at] |= word
		}
	}
}

@(private = "file")
reads_before :: proc(events: []Flow_Event, from: int, reads: []u64) {
	for index := len(events) - 1; index >= from; index -= 1 {
		event := events[index]
		bit := u64(1) << uint(event.slot % 64)
		#partial switch event.kind {
		case .Use, .Kill:
			reads[event.slot / 64] |= bit
		case .Init, .Assign, .Spawn_Result, .Declare:
			reads[event.slot / 64] &~= bit
		}
	}
}
