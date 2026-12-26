// What a call may leave in its arguments or return of `thread_local` storage,
// with each callback its callee calls substituted by the one the call passes, and
// what it may move among or leave in the storage its arguments name, read from its
// callee's summaries (`borrow_summaries.odin`). It reads the summaries through
// `Compiler`, and pairs with `indirect_call_targets` and `callable_type_targets` in
// `global_effects.odin`.
package lokec

import "core:mem"
import "core:slice"

// design.md "Borrows crossing between tasks": a body that calls a callback it
// received may leave in its parameter `into` what that callback leaves in its
// own argument `argument`, counted among the callback's parameters. Each call
// of the body substitutes the callback it passes (`call_thread_local_left`).
Callback_Write :: struct {
	callback, argument, into: int,
}

// A callback's own result, as the argument a `Callback_Write` or
// `Callback_Read` names: what a call through it returns.
CALLBACK_RESULT :: -1

// The subject a callable view hides, as such an argument: the record a capture literal's
// body writes its captures through.
CALLBACK_SUBJECT :: -2

// design.md "Borrows crossing between tasks": a body's result may hold what a
// callback it received, in parameter `callback`, leaves in its own argument
// `argument`. Each call of the body substitutes the callback it passes
// (`call_callback_reads`).
Callback_Read :: struct {
	callback, argument: int,
}

// design.md "Borrows crossing between tasks": a body may leave a borrow of the
// `thread_local` global `global` in the caller storage its parameter `param`
// names. A call leaves each in its argument (`call_thread_local_left`). A `global` that is
// not `thread_local` is one whose stored carriers the body may leave there, which design.md
// "Globals while tasks run" asks about.
Thread_Local_Write :: struct {
	param:  int,
	global: Symbol_Id,
}

// What a call may leave in its argument `at`, by its position in the call's
// bound arguments: a borrow of `global`, or while a body is summarized, what
// the callback that body received in parameter `callback` leaves in its own
// argument `argument`.
Thread_Local_Left :: struct {
	at:       int,
	global:   Symbol_Id,
	callback: Symbol_Id,
	argument: int,
}

// What a call may leave in its arguments. A direct call substitutes the
// procedure it passes for each callback its callee calls. A summary with one
// parameter fewer than the call has arguments is a procedure a callable view
// holds, after the view itself; one with one more is a callable record's `call`,
// whose record the view hides. With `forward`, a callback the calling `body`
// received itself stays its own caller's to name. `consulted` gathers each
// summary read.
call_thread_local_left :: proc(
	c: ^Compiler, call: ^Expr_Call, body: Symbol_Id, forward: bool, consulted: ^[dynamic]Symbol_Id,
) -> []Thread_Local_Left {
	if !call_writes_caller(c, call) {
		return nil
	}
	count := len(call.bound)
	out := make([dynamic]Thread_Local_Left, 0, 2, context.temp_allocator)
	seen := make(map[[2]int]bool, context.temp_allocator)
	targets, stand_ins := call_summary_targets(c, call, body, forward)
	info := underlying_info(c, call_proc_type(c, call))
	for callback in stand_ins {
		type := symbol_of(c, callback).type
		for argument, index in call.bound {
			if argument == nil || index >= len(info.parameters) || !parameter_may_hold_written_borrow(c, info, index) {
				continue
			}
			position := index - (count - callable_arity(c, type))
			if position < 0 {
				position = CALLBACK_SUBJECT
			}
			// Only a type some procedure of which may leave one needs a stand-in.
			if type_may_leave(c, type, position, consulted, &seen) {
				append(&out, Thread_Local_Left{at = index, global = INVALID_SYMBOL, callback = callback, argument = position})
			}
		}
	}
	for target in targets {
		append(consulted, target)
		sym := symbol_of(c, target)
		if sym == nil {
			continue
		}
		shift := count - len(sym.param_symbols)
		for write in c.thread_local_writes[target] {
			if at := write.param + shift; at >= 0 && at < count {
				append(&out, Thread_Local_Left{at = at, global = write.global, callback = INVALID_SYMBOL})
			}
		}
		for write in c.callback_thread_local_writes[target] {
			at, passed := write.into + shift, write.callback + shift
			if at < 0 || at >= count {
				continue
			}
			type := symbol_of(c, sym.param_symbols[write.callback]).type
			for value in passed_values(c, body, call, passed) {
				value_left(c, value, type, write.argument, at, body, forward, consulted, &seen, &out)
			}
		}
	}
	return out[:]
}

// The bodies a call may run, whose summaries say what it does: what a procedure
// value it goes through may be (`callee_values`), or else its callee, or every
// body a call through a value or a `dyn` slot may run. A value the effects did
// not resolve may run any body they found for the call (`indirect_call_targets`),
// whatever contract its type carries, since a contract bounds only what the
// result borrows. With `forward`, a callback the calling `body` received is a
// stand-in instead.
@(private)
call_summary_targets :: proc(c: ^Compiler, call: ^Expr_Call, body: Symbol_Id, forward: bool) -> (targets, stand_ins: [dynamic]Symbol_Id) {
	targets = make([dynamic]Symbol_Id, 0, 4, context.temp_allocator)
	// Only a call through a value, with `forward`, has any.
	stand_ins = make([dynamic]Symbol_Id, context.temp_allocator)
	values, through := callee_values(c, call, body)
	if !through {
		if indirect, found := indirect_call_targets(c, call); found {
			append(&targets, ..indirect)
		} else if declaration := call_contract_declaration(c, call); declaration != INVALID_SYMBOL {
			append(&targets, declaration)
		}
		return
	}
	unresolved := false
	for value in values {
		#partial switch value.kind {
		case .Procedure:
			append(&targets, value.symbol)
		case .Nil:
		case .Parameter:
			if callback := body_parameter(c, body, value.parameter); forward && callback != INVALID_SYMBOL {
				append(&stand_ins, callback)
			} else {
				unresolved = true
			}
		case:
			unresolved = true
		}
	}
	if unresolved {
		indirect, _ := indirect_call_targets(c, call)
		append(&targets, ..indirect)
	}
	return
}

// What the value a call goes through may be: what the write effects resolved
// for a procedure variable, or a callable view the calling body received.
@(private = "file")
callee_values :: proc(c: ^Compiler, call: ^Expr_Call, body: Symbol_Id) -> ([]Effect_Arg, bool) {
	if values, found := c.called_values[call_site(body, call)]; found {
		return values, true
	}
	if callback := called_parameter(c, call, body); callback != INVALID_SYMBOL {
		single := make([]Effect_Arg, 1, context.temp_allocator)
		single[0] = Effect_Arg{kind = .Parameter, parameter = int(symbol_of(c, callback).index)}
		return single, true
	}
	return nil, false
}

// What the argument a call passes at `passed` may be: what the write effects
// resolved for it, or else what the expression names.
@(private = "file")
passed_values :: proc(c: ^Compiler, body: Symbol_Id, call: ^Expr_Call, passed: int) -> []Effect_Arg {
	out := make([dynamic]Effect_Arg, 0, 2, context.temp_allocator)
	for value in c.argument_values[call_site(body, call)] {
		if value.binding == passed {
			append(&out, value)
		}
	}
	if len(out) > 0 {
		return out[:]
	}
	value: Expr = passed >= 0 && passed < len(call.bound) ? call.bound[passed] : nil
	if moved, is_move := value.(^Expr_Move); is_move {
		value = moved.value
	}
	id := named_value_symbol(value)
	named := Effect_Arg{}
	if sym := symbol_of(c, id); sym != nil && sym.kind == .Proc {
		named = Effect_Arg{kind = .Procedure, symbol = id}
	} else if sym != nil && body_declares_parameter(c, body, id) {
		named = Effect_Arg{kind = .Parameter, parameter = int(sym.index)}
	}
	append(&out, named)
	return out[:]
}

// The parameter of `body` at `index`, if it holds a callable.
@(private = "file")
body_parameter :: proc(c: ^Compiler, body: Symbol_Id, index: int) -> Symbol_Id {
	sym := symbol_of(c, body)
	if sym == nil || index < 0 || index >= len(sym.param_symbols) {
		return INVALID_SYMBOL
	}
	parameter := symbol_of(c, sym.param_symbols[index])
	if parameter == nil || callable_arity(c, parameter.type) < 0 {
		return INVALID_SYMBOL
	}
	return sym.param_symbols[index]
}

// Whether `id` is a parameter of `body` itself: a call that omits an argument
// also names its callee's, which the default it passes reads.
@(private)
body_declares_parameter :: proc(c: ^Compiler, body, id: Symbol_Id) -> bool {
	declared := symbol_of(c, body)
	return declared != nil && slice.contains(declared.param_symbols, id)
}

// Whether `body` has a parameter that holds a callable: what `forward` tells
// apart in the queries here.
body_receives_callback :: proc(c: ^Compiler, body: Symbol_Id) -> bool {
	sym := symbol_of(c, body)
	if sym == nil {
		return false
	}
	for _, index in sym.param_symbols {
		if body_parameter(c, body, index) != INVALID_SYMBOL {
			return true
		}
	}
	return false
}

// What a call's result may hold from the callbacks its callee calls
// (`Callback_Read`): the callback each passes resolved as for a write-back
// (`value_left`), `at` unused. A callable view's contract reads its
// original's, past the view.
call_callback_reads :: proc(
	c: ^Compiler, call: ^Expr_Call, declaration, body: Symbol_Id, forward: bool, consulted: ^[dynamic]Symbol_Id,
) -> []Thread_Local_Left {
	if declaration == INVALID_SYMBOL {
		return nil
	}
	contract := declaration
	if original, shifted := c.receiver_contract_of[declaration]; shifted {
		contract = original
	}
	out := make([dynamic]Thread_Local_Left, 0, 2, context.temp_allocator)
	seen := make(map[[2]int]bool, context.temp_allocator)
	for member in contract_members(c, contract) {
		append(consulted, member)
		sym := symbol_of(c, member)
		if sym == nil {
			continue
		}
		shift := len(call.bound) - len(sym.param_symbols)
		for read in c.callback_result_reads[member] {
			type := symbol_of(c, sym.param_symbols[read.callback]).type
			for value in passed_values(c, body, call, read.callback + shift) {
				value_left(c, value, type, read.argument, 0, body, forward, consulted, &seen, &out)
			}
		}
	}
	return out[:]
}

// The parameter of the calling body a call goes through: `f(out)`, or
// `f.call(out)` on a callable view.
@(private = "file")
called_parameter :: proc(c: ^Compiler, call: ^Expr_Call, body: Symbol_Id) -> Symbol_Id {
	ident, is_ident := callable_view_operand(c, call.callee).(^Expr_Ident)
	if !is_ident {
		return INVALID_SYMBOL
	}
	sym := symbol_of(c, ident.symbol)
	if sym == nil || !body_declares_parameter(c, body, ident.symbol) || callable_arity(c, sym.type) < 0 {
		return INVALID_SYMBOL
	}
	return ident.symbol
}

// The view `f` of a callee `f.call`, and any other callee as it is.
@(private = "file")
callable_view_operand :: proc(c: ^Compiler, callee: Expr) -> Expr {
	if selector, is_selector := callee.(^Expr_Selector); is_selector && selector.operand != nil {
		if base := expr_base(selector.operand); base != nil && dyn_proc_signature(c, base.type) != INVALID_TYPE {
			return selector.operand
		}
	}
	return callee
}

// How many parameters a procedure type or a `dyn proc` view's signature has,
// or -1 for any other type.
@(private = "file")
callable_arity :: proc(c: ^Compiler, type: Type_Id) -> int {
	signature, _, callable := callable_signature(c, type)
	info := underlying_info(c, signature)
	if !callable || info == nil || info.kind != .Proc {
		return -1
	}
	return len(info.parameters)
}

// Appends to `out`, at `at`, what a callback that may be `value`, of `type`,
// leaves in its argument `argument`: a named procedure's own summary; with
// `forward`, a callback the calling `body` received as a stand-in, where any
// procedure of the type may leave one at all; otherwise what any procedure of
// the type may leave. design.md "Borrows and lifetimes": each `thread_local`
// global it may leave is a possible root of its own. `seen` is this query's
// own, as what an earlier one visited it may yet leave here
// (`procedure_left_at`).
@(private = "file")
value_left :: proc(
	c: ^Compiler, value: Effect_Arg, type: Type_Id, argument, at: int, body: Symbol_Id, forward: bool,
	consulted: ^[dynamic]Symbol_Id, seen: ^map[[2]int]bool, out: ^[dynamic]Thread_Local_Left,
) {
	clear(seen)
	globals := make([dynamic]Symbol_Id, context.temp_allocator)
	#partial switch value.kind {
	case .Nil:
		return
	case .Procedure:
		if prov_has_direct_body(c, value.symbol) {
			procedure_left_at(c, value.symbol, callable_arity(c, type), argument, consulted, seen, &globals)
			append_globals_left(out, at, globals[:])
			return
		}
	case .Parameter:
		callback := body_parameter(c, body, value.parameter)
		if forward && callback != INVALID_SYMBOL && callable_arity(c, symbol_of(c, callback).type) == callable_arity(c, type) {
			if type_may_leave(c, type, argument, consulted, seen) {
				append(out, Thread_Local_Left{at = at, global = INVALID_SYMBOL, callback = callback, argument = argument})
			}
			return
		}
	}
	type_left_at(c, type, argument, consulted, seen, &globals)
	append_globals_left(out, at, globals[:])
}

@(private = "file")
append_globals_left :: proc(out: ^[dynamic]Thread_Local_Left, at: int, globals: []Symbol_Id) {
	for global in globals {
		append(out, Thread_Local_Left{at = at, global = global, callback = INVALID_SYMBOL})
	}
}

// Adds to `globals` each `thread_local` global that procedure `id`, standing
// for a callback whose signature has `arity` parameters, may leave in that
// signature's argument `argument`. A callback it calls in turn may be any
// procedure of its type.
@(private = "file")
procedure_left_at :: proc(
	c: ^Compiler, id: Symbol_Id, arity, argument: int, consulted: ^[dynamic]Symbol_Id, seen: ^map[[2]int]bool,
	globals: ^[dynamic]Symbol_Id,
) {
	sym := symbol_of(c, id)
	if sym == nil || arity < 0 {
		return
	}
	index := argument
	switch argument {
	case CALLBACK_RESULT:
	case CALLBACK_SUBJECT:
		index = len(sym.param_symbols) - arity - 1
		if index < 0 {
			return // a plain procedure
		}
	case:
		index += len(sym.param_symbols) - arity
	}
	// A cycle of callbacks adds nothing its first visit does not.
	key := [2]int{int(id), index}
	if seen[key] {
		return
	}
	seen[key] = true
	append(consulted, id)
	if index == CALLBACK_RESULT {
		returned_thread_locals(c, id, consulted, seen, globals)
		return
	}
	for write in c.thread_local_writes[id] {
		if write.param == index {
			append_unique(globals, write.global)
		}
	}
	for write in c.callback_thread_local_writes[id] {
		if write.into == index {
			type_left_at(c, symbol_of(c, sym.param_symbols[write.callback]).type, write.argument, consulted, seen, globals)
		}
	}
}

// Adds to `globals` each `thread_local` global procedure `id` may return a
// borrow of: those its result summary names, and what a callback it calls may
// leave for its result.
@(private = "file")
returned_thread_locals :: proc(
	c: ^Compiler, id: Symbol_Id, consulted: ^[dynamic]Symbol_Id, seen: ^map[[2]int]bool, globals: ^[dynamic]Symbol_Id,
) {
	if summary, found := result_summary(c, id); found {
		for global in summary.globals {
			if global_sym := symbol_of(c, global); global_sym != nil && global_sym.duration == .Thread_Local {
				append_unique(globals, global)
			}
		}
	}
	sym := symbol_of(c, id)
	for read in c.callback_result_reads[id] {
		type_left_at(c, symbol_of(c, sym.param_symbols[read.callback]).type, read.argument, consulted, seen, globals)
	}
}

// What a call through a value or a `dyn` slot may return of a callback's
// `thread_local` storage, which a call with no summary does not show: for each
// value it may go through (`callee_values`), as `value_left` resolves it, or
// with none resolved, what any body the global-write effects found for the
// call may return (`indirect_call_targets`), as for a write-back. `at` is
// unused.
call_callback_returns :: proc(
	c: ^Compiler, call: ^Expr_Call, body: Symbol_Id, forward: bool, consulted: ^[dynamic]Symbol_Id,
) -> []Thread_Local_Left {
	type := INVALID_TYPE
	if base := expr_base(callable_view_operand(c, call.callee)); base != nil {
		type = base.type
	}
	if callable_arity(c, type) < 0 {
		return nil
	}
	out := make([dynamic]Thread_Local_Left, 0, 2, context.temp_allocator)
	seen := make(map[[2]int]bool, context.temp_allocator)
	values, through := callee_values(c, call, body)
	if !through {
		targets, _ := indirect_call_targets(c, call)
		globals := make([dynamic]Symbol_Id, context.temp_allocator)
		for target in targets {
			procedure_left_at(c, target, callable_arity(c, type), CALLBACK_RESULT, consulted, &seen, &globals)
		}
		append_globals_left(&out, 0, globals[:])
		return out[:]
	}
	for value in values {
		value_left(c, value, type, CALLBACK_RESULT, 0, body, forward, consulted, &seen, &out)
	}
	return out[:]
}

// Adds to `globals` what any procedure a value of the callable `type` may hold
// leaves in its argument `argument`.
@(private = "file")
type_left_at :: proc(
	c: ^Compiler, type: Type_Id, argument: int, consulted: ^[dynamic]Symbol_Id, seen: ^map[[2]int]bool,
	globals: ^[dynamic]Symbol_Id,
) {
	arity := callable_arity(c, type)
	for target in callable_type_targets(c, type) {
		procedure_left_at(c, target, arity, argument, consulted, seen, globals)
	}
}

// Whether any procedure a value of the callable `type` may hold leaves a
// `thread_local` global in its argument `argument`; it starts `seen` afresh.
@(private = "file")
type_may_leave :: proc(
	c: ^Compiler, type: Type_Id, argument: int, consulted: ^[dynamic]Symbol_Id, seen: ^map[[2]int]bool,
) -> bool {
	clear(seen)
	globals := make([dynamic]Symbol_Id, context.temp_allocator)
	type_left_at(c, type, argument, consulted, seen, &globals)
	return len(globals) > 0
}

@(private)
call_writes_caller :: proc(c: ^Compiler, call: ^Expr_Call) -> bool {
	info := underlying_info(c, call_proc_type(c, call))
	if info == nil {
		return false
	}
	for _, index in info.parameters {
		if parameter_may_hold_written_borrow(c, info, index) {
			return true
		}
	}
	return false
}

// design.md "Borrows crossing between tasks": a read-only carrier that reaches a mutable
// one counts too, such as `outs: []^mut ^int` or a variadic `..^mut ^int`, and so does a
// value owning an atomic, which it shares with the caller.
@(private = "file")
parameter_may_hold_written_borrow :: proc(c: ^Compiler, info: ^Type_Info, index: int) -> bool {
	mode, type := param_mode_at(info, index), info.parameters[index]
	return mode == .Inout || prov_type_is_written_through(c, type) || mode == .Value && value_lends_synchronized(c, type)
}

// What a call may do to each of its `count` arguments' carriers, by argument,
// from the summary of every body it may run; `consulted` collects those. A
// foreign procedure may do anything with what it can reach.
call_carrier_moves :: proc(
	c: ^Compiler, call: ^Expr_Call, body: Symbol_Id, count: int, consulted: ^[dynamic]Symbol_Id, allocator: mem.Allocator,
) -> []Carrier_Move {
	if !c.global_writes_ready || !call_writes_caller(c, call) {
		return nil
	}
	targets, _ := call_summary_targets(c, call, body, forward = false)
	out := make([]Carrier_Move, count, allocator)
	for index := 0; index < len(targets); index += 1 {
		target := targets[index]
		if original, shifted := c.receiver_contract_of[target]; shifted {
			target = original
		}
		if is_contract_join(c, target) {
			append(&targets, ..symbol_of(c, target).members)
			continue
		}
		sym := symbol_of(c, target)
		if sym == nil {
			continue
		}
		append(consulted, target)
		if sym.is_foreign {
			for &move in out { move.any, move.through_held, move.handed_on = true, true, true }
			continue
		}
		shift := count - len(sym.param_symbols)
		for row, position in c.carrier_moves[target] {
			if at := position + shift; at >= 0 && at < count {
				join_carrier_move(&out[at], row, allocator)
			}
		}
	}
	return out
}

// The path-indexed written content of a call's declaration, or not found for a
// contract join, whose members a call takes together as whole regions.
written_content_summary :: proc(c: ^Compiler, declaration: Symbol_Id) -> ([][]Prov_Region_Content, bool) {
	if original, shifted := c.receiver_contract_of[declaration]; shifted {
		rows, found := written_content_summary(c, original)
		if !found {
			return nil, false
		}
		out := make([][]Prov_Region_Content, len(rows) + 1, context.temp_allocator)
		for row, index in rows {
			shifted_row := make([]Prov_Region_Content, len(row), context.temp_allocator)
			for entry, position in row {
				shifted_row[position] = entry
				shifted_row[position].region = receiver_region(entry.region)
			}
			out[index + 1] = shifted_row
		}
		return out, true
	}
	if is_contract_join(c, declaration) {
		return nil, false
	}
	summary, found := c.written_summaries[declaration]
	return summary.content, found
}

// The written regions of a call's declaration; a join's members are unioned.
// `owners` asks only for the regions backing owners left there, without an
// allocator handle's.
written_region_summary :: proc(c: ^Compiler, declaration: Symbol_Id, owners := false) -> ([]Region_Set, bool) {
	// A view's own row is empty: a plain receiver is not written.
	if original, shifted := c.receiver_contract_of[declaration]; shifted {
		written, found := written_region_summary(c, original, owners)
		if !found {
			return nil, false
		}
		out := make([]Region_Set, len(written) + 1, context.temp_allocator)
		for set, index in written {
			out[index + 1] = receiver_region(set)
		}
		return out, true
	}
	if !is_contract_join(c, declaration) {
		summary, found := c.written_summaries[declaration]
		return owners ? summary.owners : summary.regions, found
	}
	out: []Region_Set
	for member in symbol_of(c, declaration).members {
		summary, found := c.written_summaries[member]
		if !found {
			continue
		}
		written := owners ? summary.owners : summary.regions
		if out == nil {
			out = make([]Region_Set, len(written), context.temp_allocator)
		}
		for set, index in written {
			if index < len(out) {
				region_merge(&out[index], set)
			}
		}
	}
	return out, out != nil
}
