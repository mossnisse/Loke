package lokec

import "core:fmt"
import "core:mem"
import "core:slice"

// design.md "Global write effects": a call writes whatever static-duration
// storage its callee may write, directly or through its own callees. Each body's
// set is settled over the whole program before provenance runs, and a call then
// counts as a write to every global in its callee's set, so a borrow of one that
// is still in use across the call conflicts exactly as a local write would. A
// read settles the same way and counts as a read there, which only a mutable
// borrow conflicts with.

// What one call may reach: a direct procedure, a `dyn` slot, or any procedure of
// a compatible type called through a value. A slot is that of `dyn_view`'s
// interface application, the underlying `dyn` type, so a witness of the same
// interface with other arguments is never reached.
Effect_Call :: struct {
	callee:        Symbol_Id,
	type:          Type_Id,
	dyn_view:      Type_Id,
	dyn_index:     int,
	// Through a procedure value held in this body's parameter or local
	// `variable`, whose values the write effects resolve
	// (`Compiler.called_values`), or the procedure a callable view converted at
	// the call holds.
	variable:      Symbol_Id,
	held:          Symbol_Id,
	// A direct call's arguments that may be followed, each with the callee
	// parameter it binds; one missing there may be any procedure of its type.
	// Kept only until the body is summarized (`Compiler.argument_values`).
	args:          []Effect_Arg,
	// A task's call on its worker: its values are those the `spawn` in this
	// procedure resolved, where none of its parameters are `run`'s.
	values_from:   Symbol_Id,
	// The call, nil for one no expression spells, and where it is; and while the
	// thread summaries collect, the region of each argument by callee parameter,
	// nil when no argument has one.
	call:          ^Expr_Call,
	span:          Span,
	regions:       []Region_Set,
	// The call is a bare block's task, which runs on a thread of its own: its
	// `thread_local` writes are that thread's, not the caller's (design.md
	// "Globals while tasks run"). A pooled block's task may run on the thread
	// joining it, so its writes count, at that join.
	elsewhere:     bool,
}

// A call in one body. A generic's instances share its spans, and so do an
// unrolled `foreach`'s passes, whose calls are apart by node. Calls no
// expression spells share a site where they share a span (`note_site_values`).
Call_Site :: struct {
	body: Symbol_Id,
	span: Span,
	call: ^Expr_Call,
}

// `call` as a `Call_Site` holds it: nil for a node the walk made for a user
// operator (`prov_synthetic_call`), which does not outlast the body's graph.
@(private)
site_call :: proc(call: ^Expr_Call) -> ^Expr_Call {
	return nil if call == nil || call.resolution.kind == .User_Operator else call
}

@(private)
call_site :: proc(body: Symbol_Id, call: ^Expr_Call) -> Call_Site {
	return {body = body, span = call.span, call = site_call(call)}
}

// What a procedure value may be.
Effect_Arg :: struct {
	kind:      Effect_Arg_Kind,
	binding:   int,       // in `Effect_Call.args`: the callee parameter it binds
	parameter: int,       // `.Parameter`: the body's own parameter
	symbol:    Symbol_Id, // `.Procedure`, or `.Variable` until summarized
}

Effect_Arg_Kind :: enum u8 {
	Other,     // any procedure of its type
	Parameter, // what the caller passed for the parameter
	Procedure, // a named procedure
	Variable,  // whatever a variable of this body may hold
	Nil,       // none: a declaration without a value
}

// What a body stores into a variable that holds a procedure, each value once. A
// declaration makes the variable followed; a parameter is followed from the start.
Effect_Variable :: struct {
	declared: bool,
	values:   [dynamic]Effect_Arg,
	stored:   map[Effect_Arg]bool,
}

// A call passing a named procedure for a `@(cross_thread)` parameter, and that
// procedure.
Thread_Spawn :: struct {
	entry: Symbol_Id,
	span:  Span,
}

// The bodies an indirect call may reach, kept from the write effects for the
// summaries settled after them: every clean body, and which are used as values.
Effect_Body :: struct {
	symbol: Symbol_Id,
	type:   Type_Id,
}

Effect_Program :: struct {
	bodies:        []Effect_Body,
	index_of:      map[Symbol_Id]int,
	used_as_value: map[Symbol_Id]bool,
	// Per body, as `bodies`: all it does, and its own part apart from the
	// procedure values it received and calls (`Callback_Summary`), which is all
	// of it for a body that calls none.
	whole:         []Body_Summary,
	own:           []Body_Summary,
	// Per body, whether the thread summaries settle it (`thread_fact_bodies`);
	// nil when no check reads them.
	thread_bodies: []bool,
	// The members the compiler supplies that a value may run, each a body from
	// `len(bodies) - len(supplied)` on. They are apart from `index_of`, as a
	// direct call of one records what it runs itself.
	supplied:      []Supplied_Body,
	supplied_of:   map[Symbol_Id]int,
	// Whether a global stores a carrier no window may reach through
	// (`shared_carrier_hazard`), found with them.
	stores_hazards: bool,
	// What every thread's exit runs (`thread_exit_hooks`), found with them.
	exit_hooks:    []Thread_Exit_Hook,
	// The clean bodies by their index in `checked_bodies` (`bodies_callees_first`).
	callees_first: []int,
	// Where each group of bodies that call each other ends in it.
	group_ends:    []int,
}

// What a member the compiler supplies runs, and the allocator regions it uses
// itself, in terms of its own parameters.
Supplied_Body :: struct {
	calls: []Effect_Call,
	use:   Region_Set,
}

// The body a value naming `symbol`, or a `dyn` slot it fills, runs: its own or a
// supplied member's.
@(private = "file")
value_body :: proc(c: ^Compiler, symbol: Symbol_Id) -> (index: int, found: bool) {
	program := &c.effect_program
	if index, found = program.index_of[symbol]; found {
		return
	}
	return program.supplied_of[symbol]
}

// design.md "Global write effects", "Globals while tasks run": the globals a
// body may write or read, those whose stored carriers it may reach, and the
// allocator regions it may use. The last two come from the thread summaries,
// settled after the rest, and stay empty when no check reads them.
Body_Summary :: struct {
	writes: []Symbol_Id,
	reads:  []Symbol_Id,
	reach:  []Global_Effect,
	use:    Region_Set,
	// It may run a `parallel` block.
	spawns: bool,
}

// The whole summary of `body`, or an empty one for a body the effects did not
// settle over.
body_summary :: proc(c: ^Compiler, body: Symbol_Id) -> Body_Summary {
	program := &c.effect_program
	if index, found := program.index_of[body]; found && index < len(program.whole) {
		return program.whole[index]
	}
	return {}
}

// What one part of a call contributes: the whole summary of a body, or a
// direct callee's own part apart from its callbacks.
@(private)
part_summary :: proc(c: ^Compiler, part: Call_Part) -> ^Body_Summary {
	program := &c.effect_program
	return &program.whole[part.body] if part.whole else &program.own[part.body]
}

// `body_summary` and `part_summary` for a reader of `reach` or `use`, which
// only the bodies in `thread_bodies` have. One left out would read as reaching
// and using nothing, and a data race would be accepted, so the compiler stops
// instead.
@(private)
thread_body_summary :: proc(c: ^Compiler, body: Symbol_Id) -> Body_Summary {
	index, found := value_body(c, body)
	if !found {
		return {}
	}
	assert_thread_body(c, index)
	return c.effect_program.whole[index]
}

@(private)
thread_part_summary :: proc(c: ^Compiler, part: Call_Part) -> ^Body_Summary {
	assert_thread_body(c, part.body)
	return part_summary(c, part)
}

@(private)
assert_thread_body :: proc(c: ^Compiler, index: int) {
	bodies := c.effect_program.thread_bodies
	assert(index < len(bodies) && bodies[index], "a thread summary is read of a body it was not settled for")
}

// Globals in the order found, which diagnostics show, with a bit for each by its
// dense number: a body near `main` may reach most of a program's.
@(private = "file")
Global_Set :: struct {
	list: [dynamic]Symbol_Id,
	row:  []u8,
}

// The globals a body, or its own part, may write and read, and whether it may run a
// `parallel` block.
@(private = "file")
Effect_Sets :: struct {
	writes, reads: Global_Set,
	spawns:        bool,
}

@(private = "file")
effect_sets_make :: proc(writes, reads: []Symbol_Id, spawns: bool, allocator: mem.Allocator) -> Effect_Sets {
	return {{list = slice.clone_to_dynamic(writes, allocator)}, {list = slice.clone_to_dynamic(reads, allocator)}, spawns}
}

// One body's own writes and calls, before the fixed point.
@(private = "file")
Body_Effects :: struct {
	symbol:  Symbol_Id,
	type:    Type_Id,
	checked: int, // its index in `checked_bodies`; -1 for a supplied body
	// Its own part, apart from the callbacks it calls, then all of it.
	own, whole: Effect_Sets,
	calls:      []Effect_Call,
	// For `thread_fact_bodies`: it has a `parallel` statement, and it names a
	// global whose own storage it could lend.
	has_parallel:   bool,
	names_lendable: bool,
}

// design.md "Global write effects": `own` leaves out what received callbacks run,
// which is reported where the crossing call passes them.
@(private = "file")
warn_thread_races :: proc(c: ^Compiler, bodies: []Body_Effects) {
	for spawn in c.thread_spawns {
		index, found := c.effect_program.index_of[spawn.entry]
		if !found {
			continue
		}
		for global in bodies[index].own.writes.list {
			sym := symbol_of(c, global)
			if sym == nil || sym.duration == .Thread_Local || sym.synchronized {
				continue
			}
			warnf(
				c, spawn.span, "L0707",
				"`%s` writes `%s`, which every thread shares, so this thread may race with another",
				identifier_text(c, symbol_of(c, spawn.entry).name), identifier_text(c, sym.name),
			)
			add_notef(c, sym.span, "declared here; make it `thread_local`, an `Atomic`, or a `thread.Mutex`")
		}
	}
}

// ------------------------------------------------------- per-call effects --

// design.md "Global write effects": a parameter a body calls, itself or by
// passing it where a callee calls its own, runs what each caller passes there.
// `elsewhere`: only on a bare block's task, whose `thread_local` writes are its
// own thread's. `span` is a call that runs it.
Called_Parameter :: struct {
	parameter: int,
	elsewhere: bool,
	span:      Span,
}

// The procedure values a body received and calls, so each call of the body
// takes in what its caller passes there instead of every procedure of the
// parameter's type: its own part (`Effect_Program.own`) leaves them out, and
// its whole summary adds that union. `regions` is, per `called`, the regions of
// what the body passes the callback.
Callback_Summary :: struct {
	called:  []Called_Parameter,
	regions: []Region_Set,
}

// One body whose summary a call takes in: the direct callee's own part, or all
// of what a procedure value, a callback the callee calls, or a member of a
// union runs. A callback is the callee `via`'s `called[callback]`, given the
// regions `via` passes it.
@(private)
Call_Part :: struct {
	body:      int,
	whole:     bool,
	elsewhere: bool,
	via:       int,
	callback:  int,
}

// The procedure-valued arguments a call passes, and what the value it goes
// through may be, as the write effects resolved them at its site. A task's
// call on its worker is resolved where its `spawn` is, whose parameters are
// not this body's.
@(private)
call_values :: proc(c: ^Compiler, body: Symbol_Id, call: Effect_Call) -> (args: []Effect_Arg, values: []Effect_Arg, followed: bool) {
	if call.held != INVALID_SYMBOL {
		return nil, slice.clone([]Effect_Arg{{kind = .Procedure, symbol = call.held}}, context.temp_allocator), true
	}
	from := call.values_from if call.values_from != INVALID_SYMBOL else body
	site := Call_Site{body = from, span = call.span, call = call.call}
	args = c.argument_values[site]
	values, followed = c.called_values[site]
	if from != body {
		args, values = foreign_values(args), foreign_values(values)
	}
	return
}

// The parent's own call site still names its parameters, so a value naming one
// is rewritten in a copy, as any procedure of its type.
@(private = "file")
foreign_values :: proc(values: []Effect_Arg) -> []Effect_Arg {
	out := values
	for value, index in values {
		if value.kind != .Parameter {
			continue
		}
		if raw_data(out) == raw_data(values) {
			out = slice.clone(values, context.temp_allocator)
		}
		out[index] = Effect_Arg{binding = value.binding}
	}
	return out
}

// What one call in `body` takes in. A direct call takes its callee's own part,
// and for each callback the callee calls, what this call passes there; a call
// through a followed value, what each value runs; any other, every body its
// union holds. A value `body` itself received is its caller's to resolve
// while the summaries settle (`Called_Parameter`), or with `open`, any
// procedure of its type.
@(private)
call_parts :: proc(c: ^Compiler, body: Symbol_Id, call: Effect_Call, open: bool) -> []Call_Part {
	program := &c.effect_program
	out := make([dynamic]Call_Part, 0, 2, context.temp_allocator)
	whole := Call_Part{whole = true, elsewhere = call.elsewhere, via = -1, callback = -1}
	args, values, followed := call_values(c, body, call)
	switch {
	case call.callee != INVALID_SYMBOL:
		target, found := program.index_of[call.callee]
		if !found {
			break
		}
		append(&out, Call_Part{body = target, elsewhere = call.elsewhere, via = -1, callback = -1})
		summary := c.callback_summaries[call.callee]
		if summary == nil {
			break
		}
		for called, position in summary.called {
			type := proc_parameter_type(c, program.bodies[target].type, called.parameter)
			part := Call_Part{whole = true, elsewhere = call.elsewhere || called.elsewhere, via = target, callback = position}
			bound := false
			for arg in args {
				if arg.binding == called.parameter {
					bound = true
					value_parts(c, &out, arg, any_value_call(c, type), part, open)
				}
			}
			if !bound {
				value_parts(c, &out, Effect_Arg{}, any_value_call(c, type), part, open)
			}
		}
	case followed:
		any := Effect_Call{type = call.type, dyn_view = call.dyn_view, dyn_index = call.dyn_index}
		for value in values {
			value_parts(c, &out, value, any, whole, open)
		}
	case:
		for reached in effect_targets(c, call) {
			part := whole
			part.body = reached
			append(&out, part)
		}
	}
	return out[:]
}

// The parts one value contributes; `any` reaches every value it may be.
@(private = "file")
value_parts :: proc(c: ^Compiler, out: ^[dynamic]Call_Part, value: Effect_Arg, any: Effect_Call, part: Call_Part, open: bool) {
	#partial switch value.kind {
	case .Procedure:
		if index, found := value_body(c, value.symbol); found {
			named := part
			named.body = index
			append(out, named)
		}
		return
	case .Nil:
		return
	case .Parameter:
		if !open {
			return
		}
	}
	for reached in effect_targets(c, any) {
		member := part
		member.body = reached
		append(out, member)
	}
}

// A call reaching any value of `type`: any procedure of a procedure type, or
// whatever a `dyn proc` view of its signature may run.
@(private = "file")
any_value_call :: proc(c: ^Compiler, type: Type_Id) -> Effect_Call {
	if signature, view, _ := callable_signature(c, type); view != INVALID_TYPE {
		return Effect_Call{dyn_view = view, type = signature}
	}
	return Effect_Call{type = type}
}

// What a body's whole summary adds to its own part: every procedure of each
// called parameter's type, given the regions the body passes it.
@(private)
closing_parts :: proc(c: ^Compiler, index: int) -> []Call_Part {
	program := &c.effect_program
	summary := c.callback_summaries[program.bodies[index].symbol]
	if summary == nil {
		return nil
	}
	out := make([dynamic]Call_Part, 0, 2, context.temp_allocator)
	for called, position in summary.called {
		type := proc_parameter_type(c, program.bodies[index].type, called.parameter)
		part := Call_Part{whole = true, elsewhere = called.elsewhere, via = index, callback = position}
		value_parts(c, &out, Effect_Arg{}, any_value_call(c, type), part, true)
	}
	return out[:]
}

// Which parameters each body calls, through a variable that may hold one, or
// by passing one where a callee calls its own. Settled before the effects,
// which need it to tell a body's own part from its callbacks.
@(private = "file")
settle_called_parameters :: proc(c: ^Compiler, bodies: []Body_Effects) -> [][dynamic]Called_Parameter {
	program := &c.effect_program
	called := make([][dynamic]Called_Parameter, len(bodies), context.temp_allocator)
	callers := make([][dynamic]int, len(bodies), context.temp_allocator)
	for &list in called {
		list = make([dynamic]Called_Parameter, context.temp_allocator)
	}
	for &list in callers {
		list = make([dynamic]int, context.temp_allocator)
	}
	for body, index in bodies {
		for call in body.calls {
			if target, found := program.index_of[call.callee]; found {
				append(&callers[target], index)
			}
		}
	}
	queue := body_queue_make(len(bodies))
	for index in worklist_pop(&queue) {
		grew := false
		for call in bodies[index].calls {
			args, values, followed := call_values(c, bodies[index].symbol, call)
			if target, found := program.index_of[call.callee]; found {
				for passed in called[target] {
					for arg in args {
						if arg.binding == passed.parameter && arg.kind == .Parameter {
							grew |= add_called_parameter(&called[index], arg.parameter, call.elsewhere || passed.elsewhere, call.span)
						}
					}
				}
			} else if followed {
				for value in values {
					if value.kind == .Parameter {
						grew |= add_called_parameter(&called[index], value.parameter, call.elsewhere, call.span)
					}
				}
			}
		}
		if grew {
			worklist_wake_all(&queue, callers[index][:])
		}
	}
	return called
}

// A parameter called on the body's own thread is not only a task's.
@(private = "file")
add_called_parameter :: proc(list: ^[dynamic]Called_Parameter, parameter: int, elsewhere: bool, span: Span) -> bool {
	for &existing in list {
		if existing.parameter == parameter {
			if existing.elsewhere && !elsewhere {
				existing.elsewhere = false
				return true
			}
			return false
		}
	}
	append(list, Called_Parameter{parameter = parameter, elsewhere = elsewhere, span = span})
	return true
}

@(private = "file")
proc_parameter_type :: proc(c: ^Compiler, proc_type: Type_Id, index: int) -> Type_Id {
	info := underlying_info(c, proc_type)
	if info == nil || index >= len(info.parameters) {
		return INVALID_TYPE
	}
	return info.parameters[index]
}

// A body fixed point visits the latest woken body first. Every body in
// `settled`, every one when nil, is queued, to be visited first to last.
@(private)
body_queue_make :: proc(count: int, settled: []bool = nil) -> Worklist {
	queue := worklist_make(count, context.temp_allocator, latest_first = true)
	for index := count - 1; index >= 0; index -= 1 {
		if settled == nil || settled[index] {
			worklist_wake(&queue, index)
		}
	}
	return queue
}

// A fixed point over each body's call parts `parts`, as the write effects and the
// thread summaries settle: `closing` is what each whole summary adds to its own
// part (`closing_parts`), and a body that grew wakes only the bodies that read
// its summaries, through the parts of their calls or of their whole summaries.
@(private)
Part_Fixpoint :: struct {
	closing: [][]Call_Part,
	readers: [][dynamic]int,
	queue:   Worklist,
}

// `settled` says which bodies take part, every one when nil; it must be closed
// under the parts and closing parts of those it holds (`thread_fact_bodies`).
// One left out is never visited, so its summaries stay empty.
@(private)
part_fixpoint_make :: proc(c: ^Compiler, parts: [][]Call_Part, settled: []bool = nil) -> Part_Fixpoint {
	closing := make([][]Call_Part, len(parts), context.temp_allocator)
	readers := make([][dynamic]int, len(parts), context.temp_allocator)
	for &list in readers {
		list = make([dynamic]int, context.temp_allocator)
	}
	for index in 0 ..< len(parts) {
		if settled != nil && !settled[index] {
			continue
		}
		closing[index] = closing_parts(c, index)
		for part in parts[index] {
			append(&readers[part.body], index)
		}
		for part in closing[index] {
			append(&readers[part.body], index)
		}
	}
	return {closing, readers, body_queue_make(len(parts), settled)}
}

@(private)
part_fixpoint_grew :: proc(settle: ^Part_Fixpoint, index: int) {
	worklist_wake_all(&settle.queue, settle.readers[index][:])
}

global_is_thread_local :: proc(c: ^Compiler, global: Symbol_Id) -> bool {
	sym := symbol_of(c, global)
	return sym != nil && sym.duration == .Thread_Local
}

// The regions a callback is given, in its callee's terms; unknown until the
// thread summaries settle them.
@(private)
callback_region :: proc(c: ^Compiler, part: Call_Part) -> Region_Set {
	assert_thread_body(c, part.via)
	summary := c.callback_summaries[c.effect_program.bodies[part.via].symbol]
	if part.callback >= len(summary.regions) {
		return Region_Set{unknown = true}
	}
	return summary.regions[part.callback]
}

// What a call reached through `target` is said to do in a diagnostic.
@(private)
effect_call_description :: proc(c: ^Compiler, target: Effect_Call, verb, dropped, described: string, unnamed: bool) -> string {
	sym := symbol_of(c, target.callee)
	switch {
	case described != "":
		return fmt.tprintf("%s by %s", verb, described)
	case sym == nil:
		return fmt.tprintf("%s by a procedure this call may reach", verb)
	case dropped == "":
		return fmt.tprintf("%s by `%s`", verb, identifier_text(c, sym.name))
	case unnamed:
		return fmt.tprintf("%s by `%s` when %s is dropped", verb, identifier_text(c, sym.name), dropped)
	}
	return fmt.tprintf("%s by `%s` when `%s` is dropped", verb, identifier_text(c, sym.name), dropped)
}

// The globals whose stored carriers one call may reach, from the thread
// summaries, with its callbacks resolved as its writes are.
@(private)
effect_call_reach :: proc(c: ^Compiler, body: Symbol_Id, target: Effect_Call) -> []Global_Effect {
	out := effect_list_make(context.temp_allocator)
	for part in call_parts(c, body, target, open = true) {
		for reached in thread_part_summary(c, part).reach {
			add_global_effect(&out, reached.global, reached.source)
		}
	}
	return out.list[:]
}

// Whether one call may run a `parallel` block, itself or in what it calls.
@(private)
effect_call_spawns :: proc(c: ^Compiler, body: Symbol_Id, target: Effect_Call) -> bool {
	for part in call_parts(c, body, target, open = true) {
		if part_summary(c, part).spawns {
			return true
		}
	}
	return false
}

// The settled writes of one call. A union is settled once per key.
@(private)
effect_call_writes :: proc(c: ^Compiler, body: Symbol_Id, target: Effect_Call) -> []Symbol_Id {
	return effect_call_globals(c, body, target, writes = true)
}

@(private)
effect_call_reads :: proc(c: ^Compiler, body: Symbol_Id, target: Effect_Call) -> []Symbol_Id {
	return effect_call_globals(c, body, target, writes = false)
}

@(private = "file")
effect_call_globals :: proc(c: ^Compiler, body: Symbol_Id, target: Effect_Call, writes: bool) -> []Symbol_Id {
	globals_of :: proc(summary: Body_Summary, writes: bool) -> []Symbol_Id {
		return summary.writes if writes else summary.reads
	}
	switch {
	case target.callee != INVALID_SYMBOL:
		if c.callback_summaries[target.callee] == nil {
			return globals_of(body_summary(c, target.callee), writes)
		}
	case target.held == INVALID_SYMBOL && target.variable == INVALID_SYMBOL:
		indirect := &c.indirect_writes if writes else &c.indirect_reads
		key := effect_key(target)
		if globals, found := indirect[key]; found {
			return globals
		}
		globals := global_list_make()
		for reached in effect_targets(c, target) {
			for global in globals_of(c.effect_program.whole[reached], writes) {
				global_list_add(&globals, global)
			}
		}
		settled := slice.clone(globals.list[:], c.semantic_allocator)
		indirect[key] = settled
		return settled
	}
	out := global_list_make()
	for part in call_parts(c, body, target, open = true) {
		for global in globals_of(part_summary(c, part)^, writes) {
			// A bare block's task's `thread_local` storage is its own thread's,
			// not the caller's.
			if !part.elsewhere || !global_is_thread_local(c, global) {
				global_list_add(&out, global)
			}
		}
	}
	return out.list[:]
}

// Globals in the order found, each once, however many a call takes in.
@(private = "file")
Global_List :: struct {
	list: [dynamic]Symbol_Id,
	seen: map[Symbol_Id]bool,
}

@(private = "file")
global_list_make :: proc() -> Global_List {
	return {make([dynamic]Symbol_Id, 0, 4, context.temp_allocator), make(map[Symbol_Id]bool, context.temp_allocator)}
}

@(private = "file")
global_list_add :: proc(globals: ^Global_List, global: Symbol_Id) {
	if !globals.seen[global] {
		globals.seen[global] = true
		append(&globals.list, global)
	}
}

// An indirect target's key: a `dyn` slot, or a procedure type.
Effect_Key :: struct {
	dyn_view:  Type_Id,
	dyn_index: int,
	type:      Type_Id,
}

@(private = "file")
effect_key :: proc(target: Effect_Call) -> Effect_Key {
	return Effect_Key{target.dyn_view, target.dyn_index, target.type}
}

// Gathers every clean body's effects, then settles them; `call_parts` says what a
// call takes in. False when `analysis_poll` abandoned it.
compute_global_writes :: proc(k: ^Checker) -> bool {
	c := k.c
	c.indirect_writes = make(map[Effect_Key][]Symbol_Id, c.semantic_allocator)
	c.indirect_reads = make(map[Effect_Key][]Symbol_Id, c.semantic_allocator)
	c.callback_summaries = make(map[Symbol_Id]^Callback_Summary, c.semantic_allocator)
	c.thread_spawns = make([dynamic]Thread_Spawn, c.semantic_allocator)
	bodies := collect_body_effects(k) or_return
	// Kept for the thread summaries, which settle over the same calls.
	program := &c.effect_program
	program.bodies = make([]Effect_Body, len(bodies), c.semantic_allocator)
	program.index_of = make(map[Symbol_Id]int, len(bodies), c.semantic_allocator)
	program.supplied_of = make(map[Symbol_Id]int, c.semantic_allocator)
	first_supplied := len(bodies) - len(program.supplied)
	for body, index in bodies {
		program.bodies[index] = Effect_Body{symbol = body.symbol, type = body.type}
		if index < first_supplied {
			program.index_of[body.symbol] = index
		} else {
			program.supplied_of[body.symbol] = index
		}
	}
	program.callees_first, program.group_ends = bodies_callees_first(c, bodies)
	c.effect_unions = make(map[Effect_Key][]int, 16, c.semantic_allocator)
	for called, index in settle_called_parameters(c, bodies) {
		if len(called) > 0 {
			summary := new(Callback_Summary, c.semantic_allocator)
			summary.called = slice.clone(called[:], c.semantic_allocator)
			c.callback_summaries[bodies[index].symbol] = summary
		}
	}
	settle_body_effects(c, bodies)
	program.whole = make([]Body_Summary, len(bodies), c.semantic_allocator)
	program.own = make([]Body_Summary, len(bodies), c.semantic_allocator)
	summarized :: proc(c: ^Compiler, sets: Effect_Sets) -> Body_Summary {
		return {
			writes = slice.clone(sets.writes.list[:], c.semantic_allocator),
			reads  = slice.clone(sets.reads.list[:], c.semantic_allocator),
			spawns = sets.spawns,
		}
	}
	for body, index in bodies {
		program.whole[index] = summarized(c, body.whole)
		program.own[index] = program.whole[index]
		if c.callback_summaries[body.symbol] != nil {
			program.own[index] = summarized(c, body.own)
		}
	}
	c.global_writes_ready = true
	program.thread_bodies, program.exit_hooks, program.stores_hazards = nil, nil, false
	if c.thread_summaries_wanted {
		program.stores_hazards = globals_store_hazard(c)
		program.exit_hooks = thread_exit_hooks(c)
		program.thread_bodies = thread_fact_bodies(c, bodies)
	}
	warn_thread_races(c, bodies)
	reject_copy_hook_writes(c)
	return true
}

// The clean bodies in groups that call each other directly, by whatever way round, each
// group after those it calls, and in a group each body after those it calls, but for the
// calls that close the recursion. So a summary is most often settled before a caller reads
// it. `ends` is where each group ends in `order`.
@(private = "file")
bodies_callees_first :: proc(c: ^Compiler, bodies: []Body_Effects) -> (order, ends: []int) {
	// `lowest` is the earliest body entered that this one leads back to (Tarjan's algorithm).
	Visit :: struct { body, next, lowest: int }
	visited := make([dynamic]int, 0, len(bodies), c.semantic_allocator)
	groups := make([dynamic]int, 0, len(bodies), c.semantic_allocator)
	// When each body was entered, from 1, and `GROUPED` once its group is complete.
	GROUPED :: max(int)
	entered := make([]int, len(bodies), context.temp_allocator)
	clock := 0
	path := make([dynamic]Visit, context.temp_allocator)
	// The bodies that are left and whose group is not complete, each after those it calls.
	waiting := make([dynamic]int, context.temp_allocator)
	for body, root in bodies {
		if entered[root] != 0 || body.checked < 0 { continue }
		clock += 1
		entered[root] = clock
		append(&path, Visit{body = root, lowest = clock})
		for len(path) > 0 {
			at := &path[len(path) - 1]
			calls := bodies[at.body].calls
			if at.next < len(calls) {
				callee, found := c.effect_program.index_of[calls[at.next].callee]
				at.next += 1
				if !found { continue }
				if entered[callee] == 0 {
					clock += 1
					entered[callee] = clock
					append(&path, Visit{body = callee, lowest = clock})
				} else {
					at.lowest = min(at.lowest, entered[callee])
				}
				continue
			}
			left := pop(&path)
			append(&waiting, left.body)
			if left.lowest < entered[left.body] {
				caller := &path[len(path) - 1]
				caller.lowest = min(caller.lowest, left.lowest)
				continue
			}
			first := len(waiting) - 1
			for first > 0 && entered[waiting[first - 1]] > entered[left.body] { first -= 1 }
			for member in waiting[first:] {
				entered[member] = GROUPED
				append(&visited, bodies[member].checked)
			}
			append(&groups, len(visited))
			resize(&waiting, first)
		}
	}
	return visited[:], groups[:]
}

// What one body's walk finds, for `collect_body_effects` to take up in the bodies' order.
@(private = "file")
Walked_Body :: struct {
	using effects: Body_Effects,
	thread_spawns: []Thread_Spawn,
	// The procedures it uses as values, and what those it calls through, or passes,
	// may be, by site.
	used_as_value: []Symbol_Id,
	called:        []Site_Values,
	passed:        []Site_Values,
}

@(private = "file")
Site_Values :: struct {
	site:   Call_Site,
	values: []Effect_Arg,
}

// Builds each clean body's graph and keeps what it writes, reads, and calls.
@(private = "file")
collect_body_effects :: proc(k: ^Checker) -> (effects: []Body_Effects, ok: bool) {
	c := k.c
	intern_plain_procedure_types(c)
	bodies_walked := make([]Walked_Body, len(c.checked_bodies), context.temp_allocator)
	run_body_pass(k, len(bodies_walked), &bodies_walked, proc(k: ^Checker, walked: ^[]Walked_Body, index: int, results: mem.Allocator) {
		if body := k.c.checked_bodies[index]; body.clean {
			walk_body_effects(k, body.literal, index, &walked[index], results)
		}
	}) or_return

	used_as_value := make(map[Symbol_Id]bool, 16, c.semantic_allocator)
	bodies := make([dynamic]Body_Effects, 0, len(c.checked_bodies), context.temp_allocator)
	for body, index in c.checked_bodies {
		if !body.clean {
			continue
		}
		walked := &bodies_walked[index]
		for call in walked.called {
			note_site_values(c, &c.called_values, call.site, call.values)
		}
		for call in walked.passed {
			note_site_values(c, &c.argument_values, call.site, call.values)
		}
		for id in walked.used_as_value {
			used_as_value[id] = true
		}
		append(&c.thread_spawns, ..walked.thread_spawns)
		append(&bodies, walked.effects)
	}
	for id in c.constant_procedures {
		used_as_value[id] = true
	}
	c.effect_program.used_as_value = used_as_value
	intern_value_types(c)
	collect_supplied_bodies(k, &bodies)
	return bodies[:], true
}

// Everything kept is in `allocator`.
@(private = "file")
walk_body_effects :: proc(k: ^Checker, literal: ^Expr_Proc, index: int, out: ^Walked_Body, allocator: mem.Allocator) {
	c := k.c
	defer free_all(c.analysis_allocator)
	// Every list read here is filled by the construction walk, and none by
	// the facts a full build goes on to settle.
	graph, _ := build_provenance_replay(k, literal, .Prov_Summary, walk_only = true)
	out.effects = {
		symbol         = literal.symbol,
		checked        = index,
		type           = symbol_of(c, literal.symbol).proc_type,
		own            = effect_sets_make(graph.effect_writes[:], graph.effect_reads[:], graph.has_parallel, allocator),
		whole          = effect_sets_make(nil, nil, false, allocator),
		calls          = slice.clone(graph.effect_calls[:], allocator),
		has_parallel   = graph.has_parallel,
		names_lendable = c.thread_summaries_wanted && graph_names_lendable_global(graph),
	}
	// The graph's storage is reset on return; what each call's values may be is
	// kept by site. A task's call on its worker is resolved at its `spawn`.
	called, passed := make([dynamic]Site_Values, allocator), make([dynamic]Site_Values, allocator)
	for &call in out.calls {
		site := Call_Site{body = literal.symbol, span = call.span, call = call.call}
		if call.variable != INVALID_SYMBOL && call.values_from == INVALID_SYMBOL {
			append(&called, Site_Values{site, slice.clone(effect_variable_values(graph, call.variable), allocator)})
		}
		// A call with no node may share its site with one that has values.
		if len(call.args) > 0 || call.call == nil && call.callee != INVALID_SYMBOL {
			append(&passed, Site_Values{site, slice.clone(effect_resolved_args(graph, call.args), allocator)})
		}
		call.args, call.regions = nil, nil
	}
	out.called, out.passed = called[:], passed[:]
	out.thread_spawns = slice.clone(graph.thread_spawns[:], allocator)
	out.used_as_value = make([]Symbol_Id, len(graph.effect_values), allocator)
	for id, at in graph.effect_values {
		out.used_as_value[at] = id
	}
}

// A pass over the bodies adds no type (`run_body_pass`), so those that finding what a
// call may run compares are interned ahead: each procedure type without its contract
// (`indirect_call_targets`), and that of each procedure used as a value.
@(private = "file")
intern_plain_procedure_types :: proc(c: ^Compiler) {
	for index in 1 ..< len(c.types) {
		_ = erase_proc_contract(c, Type_Id(index))
	}
}

@(private = "file")
intern_value_types :: proc(c: ^Compiler) {
	ids, _ := slice.map_keys(c.effect_program.used_as_value, context.temp_allocator)
	slice.sort(ids) // a type's number does not follow the map's order
	for id in ids {
		if sym := symbol_of(c, id); sym != nil {
			_ = procedure_value_type(c, sym)
		}
	}
}

// Keeps what a call at `site` resolved to. Two calls sharing one hold what
// either does, and an argument only one of them follows may be anything.
@(private = "file")
note_site_values :: proc(c: ^Compiler, sites: ^map[Call_Site][]Effect_Arg, site: Call_Site, values: []Effect_Arg) {
	kept, shared := sites[site]
	if !shared {
		sites[site] = slice.clone(values, c.semantic_allocator)
		return
	}
	binds :: proc(values: []Effect_Arg, binding: int) -> bool {
		for value in values {
			if value.binding == binding {
				return true
			}
		}
		return false
	}
	merged := make([dynamic]Effect_Arg, 0, len(kept) + len(values), c.semantic_allocator)
	for pair in ([2][2][]Effect_Arg{{kept, values}, {values, kept}}) {
		for value in pair[0] {
			append_unique(&merged, value)
			if !binds(pair[1], value.binding) {
				append_unique(&merged, Effect_Arg{binding = value.binding})
			}
		}
	}
	sites[site] = merged[:]
}

// design.md "Global write effects": a member the compiler supplies has no body,
// and a direct call records what it runs, such as the `hook(drop)`s of what a
// `clear` drops. One used as a value, or filling a `dyn` slot, gets a body here
// that a call through the value or the slot reaches.
@(private = "file")
collect_supplied_bodies :: proc(k: ^Checker, bodies: ^[dynamic]Body_Effects) {
	c := k.c
	symbols := make([dynamic]Symbol_Id, context.temp_allocator)
	add :: proc(c: ^Compiler, symbols: ^[dynamic]Symbol_Id, id: Symbol_Id) {
		if sym := symbol_of(c, id); sym != nil && sym.kind == .Proc && sym.synth != .None {
			append(symbols, id)
		}
	}
	for id in c.effect_program.used_as_value {
		add(c, &symbols, id)
	}
	for _, witnesses in c.interface_witnesses {
		for witness in witnesses {
			for slot in witness.slots {
				add(c, &symbols, slot.target)
			}
		}
	}
	// The maps' order is not the program's.
	slice.sort(symbols[:])
	ids := slice.unique(symbols[:])
	supplied := make([]Supplied_Body, len(ids), c.semantic_allocator)
	for id, index in ids {
		graph := supplied_member_graph(k, id)
		calls := slice.clone(graph.effect_calls[:], c.semantic_allocator)
		for &call in calls {
			call.regions = clone_regions(call.regions, c.semantic_allocator)
		}
		supplied[index] = {calls, graph.allocator_use}
		append(bodies, Body_Effects {
			symbol  = id,
			checked = -1,
			type    = symbol_of(c, id).proc_type,
			own     = effect_sets_make(nil, nil, false, context.temp_allocator),
			whole   = effect_sets_make(nil, nil, false, context.temp_allocator),
			calls   = calls,
		})
		free_all(c.analysis_allocator)
	}
	c.effect_program.supplied = supplied
}

// design.md "Globals while tasks run": the bodies whose thread summaries some
// check reads, found before any is built, since each costs a graph
// (`collect_thread_facts`). A window reads those of what its body calls, a
// task's those of the procedure it runs, every thread's exit those of its
// `thread_local` owners' drop hooks, and a global is lent by a body that names
// it: one that gets the borrow from a call gets it from a body that lent it
// first. Each summary settles over those of what its body calls, so the set is
// closed under the calls.
@(private = "file")
thread_fact_bodies :: proc(c: ^Compiler, bodies: []Body_Effects) -> []bool {
	Wanted :: struct {
		c:       ^Compiler,
		bodies:  []bool,
		pending: [dynamic]int,
	}
	want :: proc(wanted: ^Wanted, index: int) {
		if index >= 0 && !wanted.bodies[index] {
			wanted.bodies[index] = true
			append(&wanted.pending, index)
		}
	}
	want_symbol :: proc(wanted: ^Wanted, body: Symbol_Id) {
		if index, found := wanted.c.effect_program.index_of[body]; found {
			want(wanted, index)
		}
	}
	want_parts :: proc(wanted: ^Wanted, parts: []Call_Part) {
		for part in parts {
			want(wanted, part.body)
			want(wanted, part.via)
		}
	}
	wanted := Wanted{c, make([]bool, len(bodies), c.semantic_allocator), make([dynamic]int, context.temp_allocator)}
	if c.every_thread_summary {
		slice.fill(wanted.bodies, true)
		return wanted.bodies
	}
	for body, index in bodies {
		if body.names_lendable {
			want(&wanted, index)
		}
		// Every call of the body stands for those inside its blocks.
		if body.has_parallel {
			for call in body.calls {
				want_parts(&wanted, call_parts(c, body.symbol, call, open = true))
			}
		}
	}
	for _, task in c.spawn_calls {
		want_symbol(&wanted, task.run)
		if task.call != nil {
			want_symbol(&wanted, task.call.resolution.symbol)
		}
	}
	for exit in c.effect_program.exit_hooks {
		want_symbol(&wanted, exit.hook)
	}
	for len(wanted.pending) > 0 {
		index := pop(&wanted.pending)
		for call in bodies[index].calls {
			want_parts(&wanted, call_parts(c, bodies[index].symbol, call, open = false))
			want_symbol(&wanted, call.callee)
		}
		want_parts(&wanted, closing_parts(c, index))
	}
	return wanted.bodies
}

// Whether the body names a global whose own storage `note_lent_global` could
// record as lent: a root is made for each global a body names.
@(private = "file")
graph_names_lendable_global :: proc(graph: ^Flow_Graph) -> bool {
	for root in graph.roots {
		if root.kind == .Static && global_is_lendable(graph.k.c, root.symbol) {
			return true
		}
	}
	return false
}

// A body writes what it writes itself and what anything it may call writes, and
// reads likewise.
@(private = "file")
settle_body_effects :: proc(c: ^Compiler, bodies: []Body_Effects) {
	parts := make([][]Call_Part, len(bodies), context.temp_allocator)
	for body, index in bodies {
		list := make([dynamic]Call_Part, 0, len(body.calls), context.temp_allocator)
		for call in body.calls {
			append(&list, ..call_parts(c, body.symbol, call, open = false))
		}
		parts[index] = list[:]
	}
	numbers := number_body_globals(c, bodies)
	settle := part_fixpoint_make(c, parts)
	for index in worklist_pop(&settle.queue) {
		body := &bodies[index]
		grew := false
		for part in parts[index] {
			reached := &bodies[part.body]
			grew |= join_effect_sets(c, numbers, &body.own, reached.whole if part.whole else reached.own, part.elsewhere)
		}
		grew |= join_effect_sets(c, numbers, &body.whole, body.own, false)
		for part in settle.closing[index] {
			grew |= join_effect_sets(c, numbers, &body.whole, bodies[part.body].whole, part.elsewhere)
		}
		if grew {
			part_fixpoint_grew(&settle, index)
		}
	}
}

// Joins `from` into `into`, but for the `thread_local` globals of what runs `elsewhere`
// (`Effect_Call.elsewhere`); returns whether `into` grew.
@(private = "file")
join_effect_sets :: proc(c: ^Compiler, numbers: []int, into: ^Effect_Sets, from: Effect_Sets, elsewhere: bool) -> bool {
	grew := from.spawns && !into.spawns
	into.spawns ||= from.spawns
	grew |= join_globals(c, numbers, &into.writes, from.writes, elsewhere)
	grew |= join_globals(c, numbers, &into.reads, from.reads, elsewhere)
	return grew
}

// Numbers, by symbol, every global a body names itself, the only ones its sets can
// come to hold, and gives each set its row.
@(private = "file")
number_body_globals :: proc(c: ^Compiler, bodies: []Body_Effects) -> []int {
	numbers := make([]int, len(c.symbols), context.temp_allocator)
	count := 0
	for body in bodies {
		for list in ([2][dynamic]Symbol_Id{body.own.writes.list, body.own.reads.list}) {
			for global in list {
				if numbers[global] == 0 {
					count += 1
					numbers[global] = count
				}
			}
		}
	}
	for &body in bodies {
		for set in ([4]^Global_Set{&body.own.writes, &body.whole.writes, &body.own.reads, &body.whole.reads}) {
			set.row = make([]u8, count / 8 + 1, context.temp_allocator)
			for global in set.list {
				bit_mark(set.row, numbers[global])
			}
		}
	}
	return numbers
}

@(private = "file")
join_globals :: proc(c: ^Compiler, numbers: []int, into: ^Global_Set, from: Global_Set, elsewhere: bool) -> bool {
	grew := false
	for global in from.list {
		if !bit_get(into.row, numbers[global]) && (!elsewhere || !global_is_thread_local(c, global)) {
			bit_mark(into.row, numbers[global])
			append(&into.list, global)
			grew = true
		}
	}
	return grew
}

// design.md "Lifecycle hooks and resource types": how many copies run is
// unspecified, so a copy hook writes no global. Reported once per declaration,
// not per generic instance.
@(private = "file")
reject_copy_hook_writes :: proc(c: ^Compiler) {
	reported := make(map[Span]bool, context.temp_allocator)
	for body in c.checked_bodies {
		sym := symbol_of(c, body.literal.symbol)
		writes := body_summary(c, body.literal.symbol).writes
		if sym == nil || sym.hook != .Copy || len(writes) == 0 || reported[sym.span] {
			continue
		}
		reported[sym.span] = true
		global := symbol_of(c, writes[0])
		errorf(
			c, sym.span, "L0711",
			"`%s` is a copy hook and may not write `%s`: how many copies run is unspecified",
			identifier_text(c, sym.name), identifier_text(c, global.name),
		)
		add_notef(c, global.span, "declared here; a count kept by copies can be a `sync.Atomic`, whose updates are not writes")
	}
}

// A union is kept once settled, each body once, but a `dyn` slot's walk from
// inside another's leaves out what that one has reached.
@(private = "file")
effect_targets :: proc(c: ^Compiler, call: Effect_Call, seen: ^map[Effect_Key]bool = nil) -> []int {
	bodies, used_as_value := c.effect_program.bodies, c.effect_program.used_as_value
	key := effect_key(call)
	// A view of itself would otherwise recurse.
	if seen != nil && key in seen^ {
		return nil
	}
	if cached, found := c.effect_unions[key]; found {
		return cached
	}
	visited := seen
	if visited == nil {
		first := make(map[Effect_Key]bool, context.temp_allocator)
		visited = &first
	}
	visited^[key] = true
	out := make([dynamic]int, 0, 4, context.temp_allocator)
	if call.dyn_view == INVALID_TYPE {
		// A distinct procedure type holds what the type it wraps holds.
		held := type_underlying(c, call.type)
		for body, index in bodies {
			if used_as_value[body.symbol] && assignable(c, procedure_value_type(c, symbol_of(c, body.symbol)), held) {
				append(&out, index)
			}
		}
	} else {
		// Two witnesses may share an inherited or default method, and a
		// forwarded slot may reach a body found elsewhere.
		taken := make(map[int]bool, context.temp_allocator)
		add :: proc(out: ^[dynamic]int, taken: ^map[int]bool, index: int) {
			if !taken[index] {
				taken[index] = true
				append(out, index)
			}
		}
		view := type_of(c, call.dyn_view)
		// Copied out first: ranging over the lookup itself reads through a nil
		// pointer when no witness of the interface exists.
		same_interface := c.interface_witnesses[view.dyn_interface]
		for witness in same_interface {
			// A callable view's witnesses are per signature, its one argument.
			if call.dyn_index >= len(witness.slots) || !generic_args_equal(c, witness.args, view.dyn_args) {
				continue
			}
			target := witness.slots[call.dyn_index].target
			if index, found := value_body(c, target); found {
				add(&out, &taken, index)
			}
			// A view of a view runs what the inner view may run.
			if sym := symbol_of(c, target); sym != nil {
				if inner, is_forward := forwarding_effect(c, sym); is_forward {
					for index in effect_targets(c, inner, visited) {
						add(&out, &taken, index)
					}
				}
			}
		}
		// design.md "Borrowed callable views": or a procedure the view holds.
		if call.type != INVALID_TYPE {
			for index in effect_targets(c, Effect_Call{type = call.type}, visited) {
				add(&out, &taken, index)
			}
		}
		// standard-library.md "Printed forms": the witnesses nested and generic
		// printing reach are built after this pass, so the slot may reach any
		// `format` method.
		if interface_is_printing(c, view.dyn_interface) {
			for body, index in bodies {
				if sym := symbol_of(c, body.symbol); sym != nil && sym.has_receiver && identifier_text(c, sym.name) == "format" {
					add(&out, &taken, index)
				}
			}
		}
	}
	if c.effect_unions != nil && (seen == nil || call.dyn_view == INVALID_TYPE) {
		kept := slice.clone(out[:], c.semantic_allocator)
		c.effect_unions[key] = kept
		return kept
	}
	return out[:]
}

// Whether a call's effects come from bodies the effects settle over: a direct
// callee with a body, or any call through a value or a `dyn` slot.
call_follows_bodies :: proc(c: ^Compiler, v: ^Expr_Call) -> bool {
	target, ok := call_effect(c, v)
	if !ok {
		return false
	}
	return target.callee == INVALID_SYMBOL || target.callee in c.effect_program.index_of
}

// The bodies a call through a value or a `dyn` slot may run, as the write
// effects found them, and whether the call is one; none before they settle.
// A procedure type's inferred contract bounds only what its result borrows, so
// any body of its plain signature may be the one called.
indirect_call_targets :: proc(c: ^Compiler, v: ^Expr_Call) -> ([]Symbol_Id, bool) {
	target, ok := call_effect(c, v)
	if !ok {
		return nil, false
	}
	// A view converted at the call runs what its concrete value supplies.
	if converted := target.callee if target.callee != INVALID_SYMBOL else target.held; converted != INVALID_SYMBOL {
		if !prov_dispatches_on_view(c, v) {
			return nil, false
		}
		return slice.clone([]Symbol_Id{converted}, context.temp_allocator), true
	}
	if target.dyn_view == INVALID_TYPE {
		target.type = erase_proc_contract(c, type_underlying(c, target.type))
	}
	return effect_target_symbols(c, target), true
}

// design.md "Allocator regions and region provenance": the procedures a call
// through a procedure value may run, when their summaries say every region its
// result may be in: each procedure of its type the program uses as a value has
// a body the effects settled over, or is a compiler-contributed member, whose
// summary is written directly (`set_synth_result_summary`). False for any other
// call, before the effects settle, when such a procedure has no summary, as a
// foreign one, and when no procedure is such a value, as one foreign code hands
// over.
procedure_value_targets :: proc(c: ^Compiler, v: ^Expr_Call) -> ([]Symbol_Id, bool) {
	if !c.global_writes_ready {
		return nil, false
	}
	target, ok := call_effect(c, v)
	if !ok || target.callee != INVALID_SYMBOL || target.held != INVALID_SYMBOL || target.dyn_view != INVALID_TYPE ||
	   underlying_kind(c, target.type) != .Proc {
		return nil, false
	}
	target.type = erase_proc_contract(c, type_underlying(c, target.type))
	program := &c.effect_program
	targets := make([dynamic]Symbol_Id, 0, 4, context.temp_allocator)
	append(&targets, ..effect_target_symbols(c, target))
	for symbol in program.used_as_value {
		if symbol in program.index_of {
			continue
		}
		sym := symbol_of(c, symbol)
		if sym == nil {
			return nil, false
		}
		if !assignable(c, procedure_value_type(c, sym), target.type) {
			continue
		}
		if _, summarized := result_summary(c, symbol); !summarized {
			return nil, false
		}
		append(&targets, symbol)
	}
	return targets[:], len(targets) > 0
}

// What brings `global` into a call's writes, or its reach, besides its
// callee's own part: a procedure value, a callback, or a union member, and for
// a callback, the callee that calls it and the parameter it was passed for.
Effect_Origin :: struct {
	target:    Symbol_Id,
	callee:    Symbol_Id,
	parameter: int,
}

// Each origin of `global` at `call` in `body`, as the summaries resolve it
// there, for a diagnostic to name. A direct callee's own part is the call's
// subject, except the concrete target of a view converted at the call.
call_effect_origins :: proc(c: ^Compiler, body: Symbol_Id, call: ^Expr_Call, global: Symbol_Id, writes: bool) -> []Effect_Origin {
	target, ok := call_effect(c, call)
	if !ok {
		return nil
	}
	target.span = call.span
	bodies := c.effect_program.bodies
	converted := prov_dispatches_on_view(c, call)
	out := make([dynamic]Effect_Origin, 0, 2, context.temp_allocator)
	for part in call_parts(c, body, target, open = true) {
		if !part.whole && !converted {
			continue
		}
		found := false
		if writes {
			found = slice.contains(part_summary(c, part).writes, global)
		} else {
			for reached in part_summary(c, part).reach {
				found ||= reached.global == global
			}
		}
		if !found {
			continue
		}
		origin := Effect_Origin{target = bodies[part.body].symbol, parameter = -1}
		if part.callback >= 0 {
			origin.callee = bodies[part.via].symbol
			origin.parameter = c.callback_summaries[origin.callee].called[part.callback].parameter
		}
		append_unique(&out, origin)
	}
	return out[:]
}

// The bodies a value of a procedure type or a `dyn proc` view may run.
callable_type_targets :: proc(c: ^Compiler, type: Type_Id) -> []Symbol_Id {
	signature, view, callable := callable_signature(c, type)
	if !callable {
		return nil
	}
	if view == INVALID_TYPE {
		signature = erase_proc_contract(c, signature)
	}
	return effect_target_symbols(c, Effect_Call{dyn_view = view, type = signature})
}

@(private = "file")
effect_target_symbols :: proc(c: ^Compiler, call: Effect_Call) -> []Symbol_Id {
	reached := effect_targets(c, call)
	out := make([dynamic]Symbol_Id, 0, len(reached), context.temp_allocator)
	program := &c.effect_program
	for index in reached {
		// A supplied member's result has a summary of its own
		// (`procedure_value_targets`), and it leaves nothing in its arguments.
		if index < len(program.bodies) - len(program.supplied) {
			append(&out, program.bodies[index].symbol)
		}
	}
	return out[:]
}
