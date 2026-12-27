// What the provenance walk records of global effects (design.md "Global write
// effects", "Globals while tasks run"): a body's own static writes and reads, the
// procedure values it stores and calls, and, once the whole program's effects are
// settled in `global_effects.odin`, the accesses each call, hook run, drop, and
// pooled join makes, and what the parent of a `parallel` block does while its tasks
// run.
package lokec

import "core:fmt"
import "core:mem"
import "core:slice"

// The global whose storage `root` is, or INVALID_SYMBOL.
@(private = "file")
prov_root_global :: proc(graph: ^Flow_Graph, root: Root_Id) -> Symbol_Id {
	if root == NO_ROOT {
		return INVALID_SYMBOL
	}
	entry := graph.roots[int(root)]
	return entry.symbol if entry.kind == .Static || entry.kind == .Thread_Local else INVALID_SYMBOL
}

// A write, invalidation, or mutable borrow of a global's storage, kept while the
// effects settle.
prov_note_static_write :: proc(graph: ^Flow_Graph, root: Root_Id, span: Span, name := "") {
	global := prov_root_global(graph, root)
	if global == INVALID_SYMBOL {
		return
	}
	prov_note_shared_effect(graph, global, .Write, span, name)
	if !graph.k.c.global_writes_ready {
		append_unique(&graph.effect_writes, global)
	}
}

// A read of a global's storage by name, or a read-only borrow of it, kept only
// while the effects settle.
prov_note_static_read :: proc(graph: ^Flow_Graph, root: Root_Id) {
	if graph.k.c.global_writes_ready {
		return
	}
	if global := prov_root_global(graph, root); global != INVALID_SYMBOL {
		append_unique(&graph.effect_reads, global)
	}
}

// A procedure named anywhere but as a direct callee may be called through a
// value, so an indirect call's targets are drawn from these.
prov_note_proc_value :: proc(graph: ^Flow_Graph, e: Expr) {
	c := graph.k.c
	if c.global_writes_ready || e == nil {
		return
	}
	id := named_value_symbol(e)
	sym := symbol_of(c, id)
	if sym == nil || sym.kind != .Proc {
		return
	}
	if callee := graph.callee_expr; callee != nil && expr_base(callee) == expr_base(e) {
		graph.callee_expr = nil
		return
	}
	append(&graph.effect_values, id)
}

// The callee a call's global writes come from.
@(private)
call_effect :: proc(c: ^Compiler, v: ^Expr_Call) -> (target: Effect_Call, ok: bool) {
	// A task's `run` makes the spawned call from its frame, which holds what
	// the parent evaluated (design.md "Spawn statements").
	if task, spawned := c.spawn_calls[v]; spawned && task.call != nil {
		target, ok = call_effect(c, task.call)
		target.values_from = task.parent
		return
	}
	target, ok = effect_callee(c, v)
	target.call = site_call(v)
	return
}

@(private = "file")
effect_callee :: proc(c: ^Compiler, v: ^Expr_Call) -> (Effect_Call, bool) {
	#partial switch op in v.operation {
	case Call_Dyn_Slot:
		sel, is_selector := v.callee.(^Expr_Selector)
		if !is_selector || sel.operand == nil {
			return {}, false
		}
		view := type_underlying(c, expr_base(sel.operand).type)
		if info := type_of(c, view); info == nil || info.kind != .Dyn {
			return {}, false
		}
		if converted, found := converted_view_call(c, sel.operand, op.index); found {
			return converted, true
		}
		return Effect_Call{dyn_view = view, dyn_index = op.index}, true
	case Call_Procedure:
	case:
		return {}, false
	}
	id := v.resolution.chosen_overload
	if id == INVALID_SYMBOL {
		id = v.resolution.symbol
	}
	if sym := symbol_of(c, id); sym != nil && sym.kind == .Proc {
		if forwarded, is_forward := forwarding_effect(c, sym); is_forward {
			if len(v.bound) > 0 {
				if converted, found := converted_view_call(c, v.bound[0], int(sym.index)); found {
					converted.type = forwarded.type
					return converted, true
				}
				// A `dyn proc` view this body holds runs what the view may hold.
				if ident, is_ident := v.bound[0].(^Expr_Ident); is_ident && effect_variable(c, ident.symbol) {
					forwarded.variable = ident.symbol
				}
			}
			return forwarded, true
		}
		// A delegated operator has no body: it runs what its chain ends in, and
		// what a built-in one runs is `prov_builtin_operator_effects`'.
		if sym.delegated {
			id, _ = operator_delegate_end(c, id)
		}
		return Effect_Call{callee = id}, id != INVALID_SYMBOL
	}
	if base := expr_base(v.callee); base != nil && underlying_kind(c, base.type) == .Proc {
		call := Effect_Call{type = base.type}
		if ident, is_ident := v.callee.(^Expr_Ident); is_ident && effect_variable(c, ident.symbol) {
			call.variable = ident.symbol
		}
		return call, true
	}
	return {}, false
}

// A `dyn` forwarding member reaches what fills its slot, whatever the receiver
// expression is; a callable view also any procedure it holds.
@(private)
forwarding_effect :: proc(c: ^Compiler, sym: ^Symbol) -> (Effect_Call, bool) {
	view := type_underlying(c, sym.owner_type)
	if info := type_of(c, view); sym.synth != .Dyn_Forward || info == nil || info.kind != .Dyn {
		return {}, false
	}
	return Effect_Call {
		dyn_view  = view,
		dyn_index = int(sym.index),
		type      = dyn_proc_signature(c, view),
	}, true
}

// design.md "Global write effects": a view converted where it is called runs
// what its concrete value supplies for the slot, not any witness of it: the
// concrete type's own method, a capture literal's `call`, or the procedure a
// callable view holds. A view of a view still reaches the inner view's union.
@(private = "file")
converted_view_call :: proc(c: ^Compiler, view: Expr, slot: int) -> (Effect_Call, bool) {
	value := view
	if conversion, is_call := view.(^Expr_Call); is_call {
		#partial switch op in conversion.operation {
		case Call_Dyn_Conversion:
			if op.witness == nil || slot >= len(op.witness.slots) {
				return {}, false
			}
			target := op.witness.slots[slot].target
			if sym := symbol_of(c, target); sym == nil || sym.kind != .Proc || sym.synth != .None {
				return {}, false
			}
			return Effect_Call{callee = target}, true
		case Call_Conversion:
			if len(conversion.args) != 1 {
				return {}, false
			}
			value = conversion.args[0].value
		case:
			return {}, false
		}
	}
	base := expr_base(value)
	if base == nil || base.erased_from == INVALID_TYPE || dyn_proc_signature(c, base.type) == INVALID_TYPE {
		return {}, false
	}
	if method, is_capture := c.capture_records[base.erased_from]; is_capture {
		return Effect_Call{callee = method.symbol}, true
	}
	id := named_value_symbol(value)
	if sym := symbol_of(c, id); sym != nil && sym.kind == .Proc {
		return Effect_Call{held = id}, true
	}
	return {}, false
}

// Records the call while the effects settle; once they have, the callee's
// writes and reads become accesses at the call, after its arguments' loans are
// taken.
prov_call_effects :: proc(graph: ^Flow_Graph, v: ^Expr_Call, actuals: [][]int) {
	c := graph.k.c
	prov_implicit_call_effects(graph, v, actuals)
	target, ok := call_effect(c, v)
	if !ok {
		prov_builtin_operator_effects(graph, v, actuals)
		return
	}
	if !c.global_writes_ready {
		note_thread_spawn(graph, v)
		if target.callee != INVALID_SYMBOL && target.values_from == INVALID_SYMBOL {
			note_default_reads(graph, v)
			target.args = effect_args(c, v, graph.alloc)
		}
	}
	prov_effect_call(graph, target, v.span, regions_of = prov_tracks_allocator_use(graph) ? v : nil)
}

// design.md "Delegating operators": an `==` or `!=` delegated to the built-in one
// compares the operands' parts.
@(private = "file")
prov_builtin_operator_effects :: proc(graph: ^Flow_Graph, v: ^Expr_Call, actuals: [][]int) {
	c := graph.k.c
	operator := v.resolution.chosen_overload
	if sym := symbol_of(c, operator); sym != nil && sym.delegated && sym.result == TYPE_BOOL && len(v.bound) == 2 {
		if _, builtin := operator_delegate_end(c, operator); builtin {
			prov_equality_effects(graph, type_underlying(c, prov_type(graph, v.bound[0])), prov_join(graph, actuals[0], actuals[1]), v.span)
		}
	}
}

// A default the call passes reads what the call binds to the parameters to its left.
@(private = "file")
note_default_reads :: proc(graph: ^Flow_Graph, v: ^Expr_Call) {
	for argument in v.bound {
		for read in argument == nil ? nil : graph.k.c.default_parameters[expr_base(argument)] {
			prov_note_proc_store(graph, read.symbol, v.bound[read.index], declares = true)
		}
	}
}

// Each argument that is a named procedure or a variable's value, with the
// callee's parameter it binds; most calls pass neither.
@(private = "file")
effect_args :: proc(c: ^Compiler, v: ^Expr_Call, allocator: mem.Allocator) -> []Effect_Arg {
	args: [dynamic]Effect_Arg
	for argument, index in v.bound {
		value := effect_value(c, argument)
		if value.kind == .Other {
			continue
		}
		if args == nil {
			args = make([dynamic]Effect_Arg, 0, 2, allocator)
		}
		value.binding = index
		append(&args, value)
	}
	return args[:]
}

// What a value written by its name, or as a procedure literal, names.
@(private)
named_value_symbol :: proc(e: Expr) -> Symbol_Id {
	#partial switch v in e {
	case ^Expr_Ident:
		return v.symbol
	case ^Expr_Selector:
		return v.resolution.symbol
	case ^Expr_Proc:
		return v.symbol
	}
	return INVALID_SYMBOL
}

// The signature a value of `type` is called by: a procedure type's own, or a
// `dyn proc` view's, with the view's underlying type; not `ok` for any other type.
callable_signature :: proc(c: ^Compiler, type: Type_Id) -> (signature: Type_Id, view: Type_Id, ok: bool) {
	if underlying_kind(c, type) == .Proc {
		return type_underlying(c, type), INVALID_TYPE, true
	}
	if signature = dyn_proc_signature(c, type); signature != INVALID_TYPE {
		return signature, type_underlying(c, type), true
	}
	return INVALID_TYPE, INVALID_TYPE, false
}

// A parameter, or a local, whose procedure value or `dyn proc` view is
// followed through the body.
@(private = "file")
effect_variable :: proc(c: ^Compiler, id: Symbol_Id) -> bool {
	sym := symbol_of(c, id)
	if sym == nil {
		return false
	}
	_, _, callable := callable_signature(c, sym.type)
	return callable && (sym.kind == .Parameter || (sym.kind == .Var && sym.duration == .None))
}

// What a procedure-valued expression, or a `dyn proc` view, may be. A view
// converted from a named procedure or a capture literal runs that procedure or
// the literal's `call`.
@(private = "file")
effect_value :: proc(c: ^Compiler, e: Expr) -> Effect_Arg {
	value := e
	if moved, is_move := value.(^Expr_Move); is_move {
		value = moved.value
	}
	base := expr_base(value)
	if base == nil {
		return {}
	}
	_, view, callable := callable_signature(c, base.type)
	if !callable {
		return {}
	}
	if view != INVALID_TYPE {
		if converted, found := converted_view_call(c, value, 0); found {
			return Effect_Arg{kind = .Procedure, symbol = converted.held if converted.held != INVALID_SYMBOL else converted.callee}
		}
	}
	id := named_value_symbol(value)
	if sym := symbol_of(c, id); sym != nil && sym.kind == .Proc {
		return Effect_Arg{kind = .Procedure, symbol = id}
	}
	if effect_variable(c, id) {
		return Effect_Arg{kind = .Variable, symbol = id}
	}
	return {}
}

// design.md "Global write effects": a value stored into a variable that holds a
// procedure, followed so a call through it runs only what it may hold. A write
// that is neither a declaration nor a plain assignment passes no value, and may
// store anything.
prov_note_proc_store :: proc(graph: ^Flow_Graph, variable: Symbol_Id, value: Expr, declares := false, written := true) {
	c := graph.k.c
	if c.global_writes_ready || !effect_variable(c, variable) {
		return
	}
	stored := written ? effect_value(c, value) : Effect_Arg{kind = .Nil}
	held := graph.effect_stores[variable]
	if held == nil {
		held = new_bound(Effect_Variable, graph.alloc)
		graph.effect_stores[variable] = held
	}
	held.declared ||= declares
	append_new(&held.values, &held.stored, stored)
}

// Appends `value` unless `seen`, the set of what `list` holds, has it.
@(private = "file")
append_new :: proc(list: ^[dynamic]Effect_Arg, seen: ^map[Effect_Arg]bool, value: Effect_Arg) {
	if value not_in seen^ {
		seen^[value] = true
		append(list, value)
	}
}

prov_note_declared_procs :: proc(graph: ^Flow_Graph, d: ^Decl) {
	for id, index in d.symbols {
		if d.destructure.active {
			prov_note_proc_store(graph, id, nil, declares = true)
			continue
		}
		initializer, written := declared_initializer(d, index)
		prov_note_proc_store(graph, id, initializer, declares = true, written = written && initializer != nil)
	}
}

prov_note_assigned_procs :: proc(graph: ^Flow_Graph, s: ^Stmt_Assign) {
	plain := s.op == .Assign && !s.destructure.active && len(s.rhs) == len(s.lhs)
	for target, index in s.lhs {
		if ident, is_ident := target.(^Expr_Ident); is_ident {
			prov_note_proc_store(graph, ident.symbol, plain ? s.rhs[index] : nil)
		}
	}
}

// What a variable may hold: the body's own parameter what its caller passed, and
// any variable every value stored into it. One neither declared nor bound here, as
// a loop's binding, may hold anything. Asked once the body is walked, so each
// variable's answer is kept.
@(private)
effect_variable_values :: proc(graph: ^Flow_Graph, variable: Symbol_Id) -> []Effect_Arg {
	if resolved, found := graph.effect_resolved[variable]; found {
		return resolved
	}
	out := make([dynamic]Effect_Arg, 0, 2, graph.alloc)
	seen := make(map[Effect_Arg]bool, 4, context.temp_allocator)
	visited := make(map[Symbol_Id]bool, 4, context.temp_allocator)
	pending := make([dynamic]Symbol_Id, 0, 4, context.temp_allocator)
	visited[variable] = true
	append(&pending, variable)
	for len(pending) > 0 {
		at := pop(&pending)
		declared := false
		if c := graph.k.c; body_declares_parameter(c, graph.literal.symbol, at) {
			append_new(&out, &seen, Effect_Arg{kind = .Parameter, parameter = int(symbol_of(c, at).index)})
			declared = true
		}
		if held := graph.effect_stores[at]; held != nil {
			declared ||= held.declared
			for value in held.values {
				#partial switch value.kind {
				case .Variable:
					if value.symbol not_in visited {
						visited[value.symbol] = true
						append(&pending, value.symbol)
					}
				case .Nil:
				case:
					append_new(&out, &seen, value)
				}
			}
		}
		if !declared {
			append_new(&out, &seen, Effect_Arg{})
		}
	}
	graph.effect_resolved[variable] = out[:]
	return out[:]
}

// A call's arguments with each variable replaced by what it may hold.
@(private)
effect_resolved_args :: proc(graph: ^Flow_Graph, args: []Effect_Arg) -> []Effect_Arg {
	out := make([dynamic]Effect_Arg, 0, len(args), context.temp_allocator)
	seen := make(map[Effect_Arg]bool, len(args), context.temp_allocator)
	for arg in args {
		if arg.kind != .Variable {
			append_new(&out, &seen, arg)
			continue
		}
		for value in effect_variable_values(graph, arg.symbol) {
			bound := value
			bound.binding = arg.binding
			append_new(&out, &seen, bound)
		}
	}
	return out[:]
}

// A call of a member the compiler supplies, by its first argument's type: the
// regions of that argument and of a key's element (`.Drops_Given`), where
// `prov_drop_region` finds them.
@(private = "file")
Supplied_Call :: struct {
	sym:           ^Symbol,
	subject:       Type_Id,
	span:          Span,
	forwards:      bool, // a lone spread lent to the pack
	lends:         bool, // the inserted element is a place, copied once there is room
	region, given: Maybe(Prov_Use_Region),
	actuals:       [][]int, // what each argument lends, where a body makes the call
}

@(private = "file")
prov_implicit_call_effects :: proc(graph: ^Flow_Graph, v: ^Expr_Call, actuals: [][]int) {
	sym := symbol_of(graph.k.c, v.resolution.chosen_overload)
	if sym != nil && len(v.bound) > 0 && v.bound[0] != nil {
		prov_supplied_call_effects(graph, {sym = sym, subject = expr_base(v.bound[0]).type, span = v.span, forwards = v.variadic_forwards, actuals = actuals})
	}
}

// What the supplied member `id` runs and which regions it uses, as a graph
// holding only that. Its parameters' regions are its own.
@(private)
supplied_member_graph :: proc(k: ^Checker, id: Symbol_Id) -> ^Flow_Graph {
	c := k.c
	alloc := c.analysis_allocator
	graph := new_bound(Flow_Graph, alloc)
	graph.k, graph.alloc, graph.mode = k, alloc, .Prov_Summary
	graph.prov = new_prov_state(alloc, new_prov_input(alloc))
	// The regions are noted as the calls are, rather than in a second walk.
	c.thread_facts_pending = true
	defer c.thread_facts_pending = false

	sym := symbol_of(c, id)
	parameter :: proc(index: int) -> (set: Region_Set) {
		region_add_param(&set, index)
		return
	}
	if inner, forwards := forwarding_effect(c, sym); forwards {
		prov_effect_call(graph, inner, sym.span)
	} else if len(sym.params) > 0 {
		call := Supplied_Call{sym = sym, subject = sym.params[0], span = sym.span, forwards = true, region = parameter(0), given = parameter(2)}
		prov_supplied_call_effects(graph, call)
		prov_supplied_drop_effects(graph, call)
	}
	info := underlying_info(c, sym.proc_type)
	allocators := Region_Set{}
	for type, index in sym.params {
		mode := param_mode_at(info, index)
		if type_is_allocator(c, type) {
			region_add_param(&allocators, index)
			prov_note_allocator_use(graph, parameter(index), sym.span)
		} else if supplied_changes_storage(sym) && type_owns_allocation(c, type) && (mode == .Inout || mode == .Move) {
			prov_note_allocator_use(graph, parameter(index), sym.span, owned = true)
		}
	}
	if type_owns_allocation(c, sym.result) {
		prov_note_allocator_use(graph, allocators, sym.span, owned = true)
	}
	return graph
}

// Whether a supplied member changes storage, as only a growing or shrinking
// container operation does.
@(private)
supplied_changes_storage :: proc(member: ^Symbol) -> bool {
	return member.synth == .Container_Op && .Allocates in CONTAINER_OP_EFFECTS[member.container_op]
}

// A member the compiler supplies that calls a type's own `hash`, `==`, or `<`: a
// generated `hash`, a map operation on its keys, or a sort of its elements.
@(private = "file")
prov_supplied_call_effects :: proc(graph: ^Flow_Graph, call: Supplied_Call) {
	c := graph.k.c
	sym, subject, span := call.sym, call.subject, call.span
	#partial switch sym.synth {
	case .Clone, .Try_Clone:
		prov_copy_effects(graph, subject, span)
		// A copy that runs out of memory drops the parts it had made.
		if sym.synth == .Try_Clone { prov_drop_effects(graph, subject, span, region = call.region) }
	case .Adapter_View:
		// A view holding its source by value keeps a copy of it.
		if type_of(c, sym.result).adapter_by_value { prov_copy_effects(graph, subject, span) }
	case .Adapter_Iter, .Iterator_Copy, .Indexed_Next, .Copied_Next, .Array_Next:
		prov_iteration_member_effects(graph, sym, prov_join_all(graph, call.actuals), span)
	case .Standard_Hash:
		prov_hash_effects(graph, subject, prov_join_all(graph, call.actuals), span)
	case .Container_Op:
		effects := CONTAINER_OP_EFFECTS[sym.container_op]
		if .Hashes_Key in effects {
			prov_key_effects(graph, subject, prov_join_all(graph, call.actuals), span)
		}
		// An `append` keeps a copy of what a lone spread lends it, and a lookup
		// hands back a copy of what it finds.
		if sym.container_op == .Map_Lookup_Value || sym.container_op == .Append && call.forwards {
			prov_copy_effects(graph, container_element(c, subject), span)
		}
		if .Stores_Key in effects {
			prov_copy_effects(graph, container_key(c, subject), span)
		}
		// A sort is a call of `core:slice`'s, which compares with the element's `<`.
		if .Compares_Elements in effects {
			if sorter := sort_instance(c, container_element(c, subject), sym.container_op); sorter != INVALID_SYMBOL {
				prov_effect_call(graph, Effect_Call{callee = sorter}, span)
				prov_give_implicitly(graph, []Symbol_Id{sorter}, prov_join_all(graph, call.actuals), span, "<")
			}
		}
	}
}

// design.md "Global write effects": a `foreach` calls a protocol's `iter` once and
// its `next` each step, and each counts as a call there. Both are handed what the
// iterable holds, `held`, so `region` is its region, as `prov_drop_effects` takes a value's.
prov_iteration_call_effects :: proc(graph: ^Flow_Graph, member: Symbol_Id, held: []int, span: Span, region: Maybe(Prov_Use_Region) = nil) {
	if sym := symbol_of(graph.k.c, member); sym != nil {
		prov_effect_call(graph, Effect_Call{callee = member}, span, dropped_region = region)
		if sym.synth == .None {
			prov_give_implicitly(graph, []Symbol_Id{member}, held, span, identifier_text(graph.k.c, sym.name))
		}
		prov_iteration_member_effects(graph, sym, held, span, region)
	}
}

// What a member the compiler supplies on an iterator runs besides itself: the member
// it wraps, and a clone where it hands back a copy (`emit_synth_adapter`). A `copied()`
// over a `next` that hands back its element by value makes none, as there is nothing
// lent to copy out of.
@(private = "file")
prov_iteration_member_effects :: proc(graph: ^Flow_Graph, sym: ^Symbol, held: []int, span: Span, region: Maybe(Prov_Use_Region) = nil) {
	c := graph.k.c
	wrapped := symbol_of(c, sym.iteration_target)
	#partial switch sym.synth {
	case .Iterator_Copy, .Array_Next:
		prov_copy_of_held_effects(graph, sym.result, held, span)
	case .Copied_Next:
		if wrapped != nil && wrapped.result != sym.result {
			prov_copy_of_held_effects(graph, sym.result, held, span)
		}
	}
	if wrapped != nil {
		prov_iteration_call_effects(graph, sym.iteration_target, held, span, region)
	}
}

// design.md "Global write effects": the language calls a type's own `hash` and
// `==` where it hashes or compares one, and each counts as a call there, given what
// the value holds, which is `held`. A generated `hash` calls each part's own `hash`.
prov_hash_effects :: proc(graph: ^Flow_Graph, type: Type_Id, held: []int, span: Span) {
	prov_own_part_effects(graph, type, held, span, "hash", part_own_hash)
}

// A structural `==` calls each part's own `==`. The values compared hold `held`.
prov_equality_effects :: proc(graph: ^Flow_Graph, type: Type_Id, held: []int, span: Span) {
	prov_own_part_effects(graph, type, held, span, "==", type_own_equality)
}

@(private = "file")
prov_own_part_effects :: proc(
	graph: ^Flow_Graph, type: Type_Id, held: []int, span: Span, verb: string, own_of: proc(c: ^Compiler, part: Type_Id) -> Symbol_Id,
) {
	c := graph.k.c
	parts: [dynamic]Type_Id
	defer delete(parts)
	own_equalities_called(c, type, &parts)
	called := make([dynamic]Symbol_Id, 0, len(parts), graph.alloc)
	for part in parts {
		if own := own_of(c, part); own != INVALID_SYMBOL {
			prov_effect_call(graph, Effect_Call{callee = own}, span)
			append(&called, own)
		}
	}
	prov_give_implicitly(graph, called[:], held, span, verb)
}

// Whether a process of this build starts at `sym`: `main`, or a test, each of which has a
// process of its own. The entry point is validated after the bodies are analyzed, so it is
// found as `validate_executable` finds it: what package `main` binds `main` to, which a
// member of that name is not.
@(private)
starts_program :: proc(c: ^Compiler, sym: ^Symbol) -> bool {
	switch c.build_mode {
	case .Exe:
		pkg := package_of(c, sym.pkg)
		return pkg != nil && identifier_text(c, pkg.name) == "main" && identifier_text(c, sym.name) == "main" && symbol_of(c, pkg.scope.names[sym.name]) == sym
	case .Test:
		return symbol_is_test(sym) && sym.pkg == c.root_package
	case .Obj:
	}
	return false
}

// design.md "Program entry and exit": a fallible `main`'s failure is printed
// after its cleanup, while what the result borrows is still in use, so each
// return from it reaches every `format` printing does. design.md "Test
// procedures": so does a test build's from a fallible test.
prov_entry_report_effects :: proc(graph: ^Flow_Graph, held: []int, span: Span) {
	c := graph.k.c
	sym := symbol_of(c, graph.literal.symbol)
	if !starts_program(c, sym) {
		return
	}
	if _, fallible := entry_failure_type(c, sym.result); !fallible {
		return
	}
	described := c.build_mode == .Test ? "printing a failure a test returns" : "printing a failure `main` returns"
	if view := format_view_type(c); view != INVALID_TYPE {
		prov_effect_call(graph, Effect_Call{dyn_view = view}, span, described = described)
		prov_give_beside_tasks(graph, {dyn_view = view}, held, span)
	}
}

// design.md "Global write effects": a copy may run the `hook(copy)` of what it
// copies, whose writes are rejected, so what remains is what it reads. How many
// copies run is unspecified, so each copy site counts, and a copy last-use
// transfer turns into a move counts as well. Answers whether a copy runs a hook.
prov_copy_effects :: proc(graph: ^Flow_Graph, type: Type_Id, span: Span) -> (runs_hooks: bool) {
	hooks := type_copy_hooks(graph.k.c, type)
	for hook in hooks {
		prov_effect_call(graph, Effect_Call{callee = hook, regions = COPY_HOOK_REGIONS[:]}, span)
	}
	return len(hooks) > 0
}

// The regions of a `hook(copy)`'s value and allocator: the copy's own allocation is
// noted where the copy is made, so only what the hook uses besides them counts.
@(private = "file", rodata)
COPY_HOOK_REGIONS := [2]Region_Set{}

// `prov_copy_effects` for a copy of a value holding `loans`. Its hook is handed that
// value, so what it holds is in use across the hook's reads, whether or not the value
// or the copy is used again.
prov_copy_of_held_effects :: proc(graph: ^Flow_Graph, type: Type_Id, loans: []int, span: Span) {
	if prov_copy_effects(graph, type, span) && len(loans) > 0 {
		prov_emit(graph, Prov_Event{kind = .Live, sources = loans, span = span})
		prov_copy_hook_writes(graph, loans, type, INVALID_SYMBOL, span)
	}
}

// design.md "Fixed arrays": an element filling a range of slots is evaluated once
// and then copied into the rest, before the next element is evaluated.
prov_repeated_element_effects :: proc(graph: ^Flow_Graph, v: ^Expr_Composite, literal_type: Type_Id, index: int, loans: []int) {
	first, end := composite_element_slots(v, index)
	if end - first <= 1 || v.elements[index].value == nil {
		return
	}
	type := prov_element_type(graph, v, literal_type, index)
	prov_copy_of_held_effects(graph, type, loans, expr_span(v.elements[index].value))
}

// design.md "Destructuring": a place destructure copies each retained field and
// never calls the containing record's hook, so each cloned field counts alone. The
// operand holds `loans`.
prov_destructure_copy_effects :: proc(graph: ^Flow_Graph, plan: ^Destructure, operand: Expr, loans: []int) {
	span := expr_span(operand)
	for cloned, index in plan.clones {
		if field := symbol_of(graph.k.c, plan.fields[index]); cloned && field != nil {
			held := prov_project_content(graph, loans, plan.record, {proj_field(int(field.index))}, field.type, span)
			prov_copy_of_held_effects(graph, field.type, held, span)
		}
	}
}

// design.md "Destructuring": a consumed record drops the field binding `index`
// discards, at `span`, which the caller reaches once every retained binding is
// published, last binding first (`emit_destructure_discards`). A place keeps its
// own field, so nothing runs.
prov_destructure_discard_effects :: proc(graph: ^Flow_Graph, plan: ^Destructure, operand: Expr, index: int, span: Span) {
	if plan.from_place || plan.retained[index] {
		return
	}
	if field := symbol_of(graph.k.c, plan.fields[index]); field != nil {
		prov_drop_effects(graph, field.type, span, region = prov_drop_region(graph, operand))
	}
}

// design.md "Built-in procedures": an `assert` or `panic` report prints `type`
// through its `format` methods and any `format` slot of a `dyn` view in it. As for
// a failure `main` returns, the slot may reach any `format` method. A value printed
// with no method runs nothing, and that is most of them. The path ends there, so nothing
// held is used after a method wrote through it.
prov_report_effects :: proc(graph: ^Flow_Graph, type: Type_Id, held: []int, span: Span) {
	c := graph.k.c
	view := format_view_type(c)
	if view == INVALID_TYPE || !type_prints_through_method(c, type) {
		return
	}
	prov_effect_call(graph, Effect_Call{dyn_view = view}, span, described = "printing an argument of this report")
	prov_give_beside_tasks(graph, {dyn_view = view}, held, span)
}

// A built-in `==` or `!=` compares structurally, and `in` looks a key up in a
// map. The operands hold `held`.
prov_operator_effects :: proc(graph: ^Flow_Graph, v: ^Expr_Binary, held: []int) {
	#partial switch v.op {
	case .Eq_Eq, .Not_Eq:
		prov_equality_effects(graph, expr_base(v.lhs).type, held, v.span)
	case .In:
		if container := expr_base(v.rhs).type; underlying_kind(graph.k.c, container) == .Map {
			prov_key_effects(graph, container, held, v.span)
		}
	}
}

// A map operation on a key hashes it and compares it with the keys stored. The key and
// the map hold `held`.
prov_key_effects :: proc(graph: ^Flow_Graph, map_type: Type_Id, held: []int, span: Span) {
	key := container_key(graph.k.c, map_type)
	if key == INVALID_TYPE {
		return
	}
	prov_hash_effects(graph, key, held, span)
	prov_equality_effects(graph, key, held, span)
}

// Dropping a value runs its `hook(drop)`s, which write what a call of each
// would. `dropped` names the value, as source text unless it is `unnamed`.
// While the thread summaries collect, `region` is the value's when known
// (`prov_drop_region`): releasing an owner frees in it, and a hook is given it.
prov_drop_effects :: proc(
	graph: ^Flow_Graph, type: Type_Id, span: Span, dropped := "", unnamed := false, region: Maybe(Prov_Use_Region) = nil,
) {
	if set, known := region.?; known && type_owns_allocation(graph.k.c, type) {
		prov_event(graph, Prov_Event_Allocator_Use{set, span, true})
	}
	for hook in type_drop_hooks(graph.k.c, type) {
		prov_effect_call(graph, Effect_Call{callee = hook}, span, dropped, unnamed = unnamed, dropped_region = region)
	}
}

// A value nothing binds, an expression statement's or `_ = value`'s, is
// dropped where it is discarded.
prov_discarded_drop_effects :: proc(graph: ^Flow_Graph, expr: Expr, held: []int) {
	if graph.mode == .Lifecycle || expr == nil || expression_is_borrowed_place(expr) {
		return
	}
	if base := expr_base(expr); base != nil && base.type != INVALID_TYPE && base.type != TYPE_VOID {
		prov_drop_effects(graph, base.type, expr_span(expr), region = prov_drop_region(graph, expr))
		prov_hook_writes(graph, held, base.type, INVALID_SYMBOL, expr_span(expr))
	}
}

prov_container_drop_effects :: proc(graph: ^Flow_Graph, v: ^Expr_Call) {
	c := graph.k.c
	sym := symbol_of(c, v.resolution.chosen_overload)
	if graph.mode == .Lifecycle || sym == nil || sym.synth != .Container_Op || len(v.bound) == 0 {
		return
	}
	slot := container_inserted_slot(sym.container_op)
	given := v.bound[slot] if slot >= 0 && slot < len(v.bound) else nil
	prov_supplied_drop_effects(graph, {
		sym = sym, subject = expr_base(v.bound[0]).type, span = v.span, region = prov_drop_region(graph, v.bound[0]),
		given = prov_drop_region(graph, given), lends = given != nil && expression_is_borrowed_place(given),
	})
}

// `clear` and a `resize` that may shrink drop what they discard. A map's `try_insert`
// drops the element a present key replaces, its `find_or_insert` the one a present
// key does not take, which is in its own region, and its `remove` the stored key;
// `pop` and `remove` hand the element back. A `try_` insertion that runs out of
// memory drops the elements it was given or had copied.
@(private = "file")
prov_supplied_drop_effects :: proc(graph: ^Flow_Graph, call: Supplied_Call) {
	if call.sym.synth != .Container_Op {
		return
	}
	c := graph.k.c
	effects := CONTAINER_OP_EFFECTS[call.sym.container_op]
	if .Drops_Contents in effects {
		prov_drop_effects(graph, call.subject, call.span, region = call.region)
	}
	if .Drops_Element in effects {
		prov_drop_effects(graph, container_element(c, call.subject), call.span, region = call.region)
	}
	inserts := .Inserts_Element in effects || call.sym.container_op == .Append
	if .Drops_Given in effects || inserts && !call.lends && container_member_is_fallible(c, call.sym) {
		prov_drop_effects(graph, container_element(c, call.subject), call.span, region = call.given)
	}
	if .Drops_Key in effects {
		prov_drop_effects(graph, container_key(c, call.subject), call.span, region = call.region)
	}
}

// A local's scope exit drops it only where the lifecycle pass found it may
// still be live there; a moved-out local runs no hook.
prov_scope_drop_effects :: proc(graph: ^Flow_Graph, id: Symbol_Id, span: Span) {
	if sym := symbol_of(graph.k.c, id); sym != nil && sym.drop_at_exit {
		prov_drop_effects(graph, sym.type, span, identifier_text(graph.k.c, sym.name), region = prov_symbol_drop_region(graph, id))
	}
}

// design.md "Global write effects": a named procedure passed for a
// `@(cross_thread)` parameter, or in such a pack, runs on another thread, as an
// entry or as the value an entry calls, so it is kept until the effects settle.
@(private = "file")
note_thread_spawn :: proc(graph: ^Flow_Graph, v: ^Expr_Call) {
	c := graph.k.c
	for crossing in call_cross_thread_operands(c, v, graph.alloc) {
		if !crossing.of_proc {
			continue
		}
		if _, literal := crossing.operand.(^Expr_Proc); literal {
			continue
		}
		entry := named_value_symbol(crossing.operand)
		if entry_sym := symbol_of(c, entry); entry_sym != nil && entry_sym.kind == .Proc {
			append(&graph.thread_spawns, Thread_Spawn{entry = entry, span = v.span})
		}
	}
}

// One operand a call passes to a `@(cross_thread)` parameter, and whether it is a
// procedure.
Cross_Thread_Operand :: struct {
	operand: Expr,
	of_proc: bool,
}

// design.md "@(cross_thread)": the operands `call` passes to its `@(cross_thread)`
// parameters, in parameter order. Each element written in a `..proc()` pack
// crosses as the one argument of a `proc()` parameter would; a spread is a slice
// of procedure values, none of them named, and a pack of any other type cannot
// carry the attribute.
call_cross_thread_operands :: proc(c: ^Compiler, call: ^Expr_Call, allocator: mem.Allocator) -> []Cross_Thread_Operand {
	proc_type := call_proc_type(c, call)
	info := underlying_info(c, proc_type)
	if info == nil || len(info.param_thread_checks) == 0 {
		return nil
	}
	out := make([dynamic]Cross_Thread_Operand, 0, len(call.bound), allocator)
	for index in 0 ..< min(len(call.bound), len(info.parameters)) {
		if !proc_param_crosses_thread(c, proc_type, index) {
			continue
		}
		parameter := info.parameters[index]
		if param_mode_at(info, index) != .Variadic {
			if call.bound[index] != nil {
				append(&out, Cross_Thread_Operand{call.bound[index], underlying_kind(c, parameter) == .Proc})
			}
		} else if call_packs(call, index) && underlying_kind(c, slice_element(c, parameter)) == .Proc {
			for operand in call.variadic_pack {
				if !operand.spread {
					append(&out, Cross_Thread_Operand{operand.value, true})
				}
			}
		}
	}
	return out[:]
}

// `regions_of` or `dropped_region` gives the regions the target's parameters
// are given, read from facts when the effect materializes.
@(private = "file")
prov_effect_call :: proc(
	graph: ^Flow_Graph, target: Effect_Call, span: Span, dropped := "", described := "", unnamed := false,
	regions_of: ^Expr_Call = nil, dropped_region: Maybe(Prov_Use_Region) = nil,
) {
	c := graph.k.c
	target := target
	target.span = span
	effect := -1
	if !c.global_writes_ready || c.thread_facts_pending {
		recorded := target
		recorded.elsewhere = graph.task_effects && !graph.spawning_pooled
		effect = len(graph.effect_calls)
		append(&graph.effect_calls, recorded)
	}
	_, drops := dropped_region.?
	deferred := regions_of != nil || drops
	use := Prov_Event_Effect_Use{target, regions_of, dropped_region, effect, span}
	if !c.global_writes_ready {
		if deferred { prov_event(graph, use) }
		return
	}
	// design.md "Globals while tasks run": what the parent calls while its
	// tasks run reaches what the callee's summaries say. The writes are noted
	// where they become accesses below.
	if graph.parallel_depth > 0 && !graph.task_effects && !c.thread_facts_pending {
		caller := "a procedure this call may reach"
		if sym := symbol_of(c, target.callee); sym != nil {
			caller = fmt.tprintf("`%s`", identifier_text(c, sym.name))
		}
		for reached in effect_call_reach(c, graph.literal.symbol, target) {
			prov_note_shared_effect(graph, reached.global, .Read, span, caller, reached.source.precision)
		}
	}
	if deferred {
		prov_event(graph, use)
	} else {
		prov_window_effect_use(graph, target, span)
	}
	if graph.mode == .Prov_Standing {
		prov_standing_call(graph, target, span, effect_call_description(c, target, "modified", dropped, described, unnamed))
		return
	}
	writes := effect_call_writes(c, graph.literal.symbol, target)
	reads := effect_call_reads(c, graph.literal.symbol, target)
	// Described only for the accesses below, which most calls make none of.
	if len(writes) > 0 {
		name := effect_call_description(c, target, "modified", dropped, described, unnamed)
		graph.effect_name = name
		defer graph.effect_name = ""
		for global in writes {
			if prov_effect_is_access(graph, global) {
				prov_access(graph, prov_root_for_symbol(graph, global), nil, .Invalidate, span, name)
			} else if !prov_effect_may_release(graph, global) {
				continue
			} else if root := prov_root_for_symbol(graph, global); root != NO_ROOT {
				prov_emit(graph, Prov_Event{kind = .Access, root = root, access = .Invalidate, owned_only = true, span = span, verb = name})
			}
		}
	}
	if len(reads) > 0 {
		name := effect_call_description(c, target, "read", dropped, described, unnamed)
		for global in reads {
			// A write above already conflicts with every loan a read would.
			if !slice.contains(writes, global) && prov_effect_is_access(graph, global) {
				prov_access(graph, prov_root_for_symbol(graph, global), nil, .Read, span, name)
			}
		}
	}
}

// design.md "Global write effects": whether a settled effect on `global` is an
// access where the call or hook runs. A `@(synchronized)` variable's package
// vouches for every access to it, so none is; and a task's `thread_local`
// storage is not the parent's at the spawn, where a pooled join counts it
// instead (`prov_pool_join_effects`).
@(private = "file")
prov_effect_is_access :: proc(graph: ^Flow_Graph, global: Symbol_Id) -> bool {
	sym := symbol_of(graph.k.c, global)
	return sym == nil || !sym.synchronized && !(graph.task_effects && sym.duration == .Thread_Local)
}

// design.md "Global write effects": whether a settled write of `global`, which
// is no access, may still release storage a borrow is of. The package of a
// `@(synchronized)` variable vouches for each access to it, not for how long
// what it owns lasts, so the write ends the loans of that storage
// (`loan_borrows_owned_storage`).
@(private = "file")
prov_effect_may_release :: proc(graph: ^Flow_Graph, global: Symbol_Id) -> bool {
	sym := symbol_of(graph.k.c, global)
	return sym != nil && sym.synchronized && type_is_managed(graph.k.c, sym.type)
}

// A task of a pooled block: the procedure that runs it, and how diagnostics
// name what it calls.
Pool_Task :: struct {
	runs: Symbol_Id,
	name: string,
}

// design.md "Parallel blocks": a helping join may run the block's pooled tasks
// and their descendants, so it writes and reads their `thread_local` storage.
prov_pool_join_effects :: proc(graph: ^Flow_Graph, tasks: []Pool_Task, span: Span) {
	c := graph.k.c
	if !c.global_writes_ready || c.thread_facts_pending {
		return
	}
	for task in tasks {
		name := fmt.tprintf("modified by `%s`, which this join may run on this thread,", task.name)
		writes := effect_call_writes(c, INVALID_SYMBOL, Effect_Call{callee = task.runs})
		for global in writes {
			if global_is_thread_local(c, global) {
				prov_access(graph, prov_root_for_symbol(graph, global), nil, .Invalidate, span, name)
			}
		}
		name = fmt.tprintf("read by `%s`, which this join may run on this thread,", task.name)
		for global in effect_call_reads(c, INVALID_SYMBOL, Effect_Call{callee = task.runs}) {
			if global_is_thread_local(c, global) && !slice.contains(writes, global) {
				prov_access(graph, prov_root_for_symbol(graph, global), nil, .Read, span, name)
			}
		}
	}
}

// design.md "Allocators and tasks": a call inside a `parallel` block allocates
// where the callee's summary says, with the call's arguments for its
// parameters, and each callback where what the callee passes it is.
prov_window_effect_use :: proc(graph: ^Flow_Graph, target: Effect_Call, span: Span) {
	c := graph.k.c
	if graph.parallel_depth == 0 || c.thread_facts_pending || !c.global_writes_ready {
		return
	}
	for part in call_parts(c, graph.literal.symbol, target, open = true) {
		from := thread_part_summary(c, part).use
		if part.callback >= 0 {
			from = callback_allocator_use(from, callback_region(c, part), target.regions)
		} else {
			from = substituted_region(from, target.regions, direct = !part.whole)
		}
		prov_note_window_allocator_use(graph, from, span)
	}
}

// design.md "Globals while tasks run": inside a `parallel` block, a write of a
// global or a reach through one it stores is kept for the window check. `name`
// says what call made it, or is empty for the body's own.
prov_note_shared_effect :: proc(graph: ^Flow_Graph, global: Symbol_Id, access: Access_Kind, span: Span, name := "", precision: Precision_Loss = {}) {
	c := graph.k.c
	if graph.parallel_depth == 0 || graph.task_effects || !c.global_writes_ready || c.thread_facts_pending {
		return
	}
	sym := symbol_of(c, global)
	if sym == nil || sym.synchronized || (access != .Read && sym.duration == .Thread_Local) {
		return
	}
	described := name if name != "" else graph.effect_name
	prov_emit(graph, Prov_Event{kind = .Shared_Effect, symbol = global, access = access, span = span, name = described, precision = precision})
}
