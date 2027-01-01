// LLVM module orchestration, emitter state, procedures, and instruction plumbing.
//
// Part of the textual LLVM backend; see compiler-architecture.md.
package lokec

import "core:fmt"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"

// An `or_return` mapper's error and the hold that drops it until the mapper
// takes it.
@(private)
Mapper_Error :: struct {
	value: string,
	hold:  Deferred,
}

@(private)
Emitter :: struct {
	c:    ^Compiler,
	b:    strings.Builder,
	failed: bool,
	// Set while emitting synthesized members, whose uncallable copies (L0491)
	// abort instead of failing the build.
	synth_bodies: bool,
	names:        map[Symbol_Id]string,
	// Every foreign member the naming pass met, in declaration order.
	foreign_symbols: [dynamic]Symbol_Id,
	// Every internal name handed out, across all packages (`claim_name`).
	taken_names:  map[string]bool,
	// Per base `claim_name` suffixed, the first suffix not known to be taken.
	next_suffix:  map[string]int,
	// What each name asked for at several uses was claimed as (`generated_name`).
	generated_names: map[string]string,
	struct_names: map[Type_Id]string,
	// Every witness table's global, numbered in commit order (`name_witnesses`).
	witness_names: map[^Witness]string,
	// Whether the module has copies for a level with wider vector registers than
	// the build's, and per type whether it holds a vector that shows it
	// (`holds_wide_vector`).
	widens_registers: bool,
	wide_vectors:     map[Type_Id]bool,
	// Every materialized constant's global (`emit_materialized_constants`).
	materialized_names: map[^Materialized]string,
	// The error each `or_return` mapper is called with, while its failure path
	// is emitted.
	propagated_errors: map[^Expr_Postfix]Mapper_Error,
	// Under `-g`, the span the last location marker named.
	debug_span:   Span,
	// The function being written; saved and cleared around a nested thunk.
	using fn: Function_State,
	// The module's tail: what it holds because something names it, which is thunks,
	// panic-cleanup replays, constants, and declarations. `prune_unreachable` gives
	// these their order.
	tail: [dynamic]string,
	// How many `value_tag`s there are.
	value_tags: int,
	// Interned per type or per name, so each is emitted once.
	container_ops: map[Type_Id]string,
	// The same tables with no element clone: an owned element relocates in.
	container_move_ops: map[Type_Id]string,
	// The memoised private functions written so far (`memo_thunk`), by name.
	memo_thunks: map[string]bool,
	literals: map[string]string,
	// Private constant globals by type and initializer (`private_constant`).
	constants: map[string]string,
	// The global that holds a constant already spelled (`spelled_constant`), and how
	// many `[]mut` literals have an array so far, each its own.
	spelled: map[Spelled_Constant]string,
	mutable_literals: int,
	// One zeroed global per large type that has a zero constant (`large_zero`).
	large_zeros: map[Type_Id]string,
	// Set while a `thread_local`'s initializer is written, and the pointers to
	// per-thread slice literal arrays that a thread installs when it attaches.
	thread_local_initializer: bool,
	thread_local_pointers:    [dynamic]Thread_Local_Pointer,
	// Every function or global this module declares, by LLVM name with its `@`:
	// runtime entries (`declare_runtime_entry`), foreign bindings
	// (`emit_foreign_declarations`), and intrinsics on first use
	// (`declare_intrinsic`). Each is declared once (`register_declaration`).
	declared: map[string]Declaration,
	// Every function or global the program or the compiler defines in this
	// module, by LLVM name with its `@`, which a declaration must not repeat
	// (`emit_foreign_declarations`).
	defined:  map[string]Declaration,
	// compiler-architecture.md "CPU dispatch": the copies for a higher level by
	// name, those still to write, and each level's processor check
	// (`src/emit_llvm_dispatch.odin`).
	cpu_copies:       map[Cpu_Copy]string,
	unwritten_copies: [dynamic]Cpu_Copy,
	dispatch_checks:  [Cpu_Level]string,
	// What is written only once something names it (`src/emit_llvm_demand.odin`).
	demand: Demand,
	// Buffers whose text has been copied elsewhere (`take_buffer`).
	spare_buffers: [dynamic]strings.Builder,
}

make_emitter :: proc(c: ^Compiler) -> Emitter {
	return Emitter{c = c, b = strings.builder_make()}
}

// The whole checked program as one LLVM module, in memory.
emit_llvm_module :: proc(c: ^Compiler) -> (module: string, ok: bool) {
	context.allocator = virtual.arena_allocator(&c.emission_arena)
	c.backend_failed = false
	if !validate_emission_dependencies(c) { return "", false }
	// Emission reads the checked program; only the layout cache may change.
	before := semantic_extent(c)
	defer if ok && semantic_extent(c) != before {
		module, ok = "", emission_contract_error(c, "emission added to the checked program")
	}
	e := make_emitter(c)
	for sym in c.symbols {
		e.widens_registers ||= sym != nil && sym.dispatch_cpu > c.target.cpu && sym.dispatch_cpu >= .X86_64_V3
	}

	reserve_link_names(&e)
	emit_preamble(&e)
	preamble := strings.to_string(e.b)
	use_builder(&e, strings.builder_make())

	// Every procedure is named before any body refers to it, and listed before
	// anything that may name it is written.
	order := package_order(c)
	for id in order {
		name_package_symbols(&e, package_of(c, id))
	}
	name_synth_procs(&e)
	name_witnesses(&e)
	begin_demand(&e)
	emit_materialized_constants(&e)
	emit_foreign_declarations(&e)
	emit_static_locals(&e)
	for id in order {
		emit_package_globals(&e, package_of(c, id))
	}
	// What the runtime and the host call names the first bodies, so it is written
	// before them, and it goes after them in the module.
	declarations := strings.to_string(e.b)
	use_builder(&e, strings.builder_make())
	// Every module, object builds included: the runtime's `thread_detach` calls it.
	emit_thread_local_teardown(&e)
	emit_thread_local_setup(&e)
	emit_sink_bridge(&e)
	emit_sink_write_bytes(&e)
	// design.md "Build-selected providers": no initializer unless one is selected.
	if any_provider_selected(c) {
		emit_program_init(&e)
	}
	// design.md "Build modes": an object build's host owns the entry.
	if c.build_mode == .Exe {
		emit_entry(&e)
	} else if c.build_mode == .Test {
		emit_test_entry(&e)
	} else if c.target.cpu != .X86_64 {
		emit_object_cpu_check(&e)
	}
	emit_type_info_tables(&e)
	emit_format_thunks(&e)
	entries := strings.to_string(e.b)
	parts := make([dynamic]string)
	append(&parts, declarations)
	write_demanded(&e, &parts)
	append(&parts, entries)
	if e.failed || c.error_count != 0 {
		return "", false
	}
	tail := 0
	for part in parts {
		tail += len(part)
	}
	append(&parts, ..e.tail[:])
	module = number_names(&e, preamble, prune_unreachable(strings.concatenate(parts[:]), tail))
	if e.failed {
		return "", false
	}
	if c.debug_info {
		module = attach_debug_info(&e, module)
	}
	return module, true
}

// Where `break` and `continue` go, and what they owe on the way
// (`leave_scopes`): the scopes above `cleanup_depth`, and the temporaries made
// since the loop began, above `outer`.
@(private)
Loop_Targets :: struct {
	break_label, continue_label: string,
	breaks, continues: Exit_Chain,
	cleanup_depth: int,
	outer: Temporary_Depth,
}

// The enclosing function's buffer and state, restored when a nested one ends.
@(private)
Function_Emission :: struct {
	parent: strings.Builder,
	saved:  Function_State,
}

// The per-function half of `Emitter`. `emit_unwind_thunk` starts its replay from
// an empty one and copies in the few fields it shares, so a field a replay must
// share needs adding there too.
@(private)
Function_State :: struct {
	// The newest number in the names of the function's values and labels.
	next: int,
	// Whether the current block already ends in a terminator.
	terminated: bool,
	// What is written ahead of the function's frame, while its body is written
	// aside (`begin_generated_frame`).
	frame_header: Maybe(strings.Builder),
	// The current block's label, which a phi names for the edge leaving it. Only
	// `place_label` keeps it current, so a label written by hand belongs in a body
	// of fixed text, which names no block through `current_block`.
	block:      string,
	// Where the entry block's first instruction goes in `b`, which is where the
	// prologue goes (`write_function`); 0 until `open_entry_block`.
	entry:      int,
	// The level of the procedure copy being written, whose direct calls name
	// copies too, or `.X86_64` outside one: dispatch is only to a higher level
	// (compiler-architecture.md "CPU dispatch").
	copy_cpu:   Cpu_Level,
	// INVALID_TYPE, with an empty `result_slot`, when there is no result.
	result_type: Type_Id,
	result_slot: string,
	// An `inout` result is returned as the address of a place.
	result_inout: bool,
	// design.md "Calling conventions": the target's C classification applies.
	abi_foreign: bool,
	// The hidden `sret` pointer, which the result slot aliases, or "".
	abi_sret:    string,
	// A foreign-convention body's classification (`emit_foreign_signature`).
	abi:         Foreign_Abi,
	// By `Symbol.cleanup_slot`, the hidden `i1` of each conditionally live local.
	drop_flags:  []string,
	cleanups:    [dynamic]Cleanup_Scope,
	returns:     Exit_Chain,
	// design.md "Borrows and lifetimes": one frame per full expression, since a
	// value temporary dies at its end.
	temporaries: [dynamic][dynamic]Deferred,
	// Owned values an operation holds while it evaluates its later operands,
	// such as a call's earlier arguments: an exit from one of those operands,
	// `or_return` or an `or_else` exit, drops them on its own path.
	held: [dynamic]Deferred,
	// How many operands that may not run enclose the code being written: the
	// right of `&&` and `||`, a conditional's arms, an `or_else` fallback.
	conditional: int,
	// The innermost loop.
	loop: Loop_Targets,
	unwind: Unwind_State,
	// Fixed-size allocas, spliced into the entry block so a loop can't grow the stack.
	prologue: [dynamic]string,
	// design.md "@(packed)": a place's alignment, by pointer temporary, when it is
	// below the pointee's natural one.
	place_align: map[string]u64,
	// Large temporaries, shared by the full expressions that need one: taken ones
	// in order, a mark per open full expression, and the free ones.
	large_taken: [dynamic]Large_Slot,
	large_marks: [dynamic]int,
	large_free:  [dynamic]Large_Slot,
	// The large locals of the open scopes, in the order they were declared.
	large_locals: [dynamic]Large_Slot,
	// Every large local and temporary slot so far, whose lifetimes are marked
	// (emit_llvm_lifetime.odin).
	large_slots: [dynamic]Large_Slot,
	// How many calls so far were handed an address, which they may keep past
	// their return (`note_lent_arguments`).
	lent_to_calls: int,
	// The slot the newest call wrote its large result into, or "" if it returned
	// none that way (`hold_in_temporary`).
	call_slot: string,
	// Per open full expression, the slot holding the stack pointer saved before
	// its first runtime-sized alloca, or "" while it has none.
	stack_saves: [dynamic]string,
	// The value the newest `load` read, and the loads `store` turned into copies
	// (`write_function`).
	loaded: Loaded_Value,
	copied: [dynamic]string,
}

// A loaded value, the place it was read from, and where in `b` the newest line
// ends that left the place as it was, the load's own at first (`keep_loaded`):
// while `b` ends there too, the place holds the value.
@(private)
Loaded_Value :: struct {
	value, from: string,
	end:         int,
}

@(private)
Large_Slot :: struct {
	type, name: string,
	size:       u64,
	// Whether an earlier full expression, or operand of this one, used it too.
	reused:     bool,
}

// What ends the line of every `define`. Unless told to, LLVM drops the unwind
// table of a function it finds cannot throw, though the Windows x64 ABI wants
// one for every frame but a leaf's. A foreign handler, the system after a crash,
// or a crash dump walking the stack would take the frame for a leaf's and read
// its return address from the wrong place. A frame larger than a page touches each
// page as it opens, so that one past the end of the stack faults on the page below
// it (design.md "@(stack_size=N)"): on Windows LLVM always does, and on Linux it has
// to be told, as Clang's `-fstack-clash-protection` does.
@(private)
header_end :: proc(e: ^Emitter) -> string {
	return e.c.target.os == .Linux ? ` uwtable "probe-stack"="inline-asm" {` : " uwtable {"
}

// `define <signature> {` and the entry label.
@(private)
open_function :: proc(e: ^Emitter, format: string, args: ..any) {
	fmt.sbprintf(&e.b, format, ..args)
	fmt.sbprintln(&e.b, header_end(e))
	open_entry_block(e)
}

// The entry label, after the line that opens the function.
@(private)
open_entry_block :: proc(e: ^Emitter) {
	fmt.sbprintln(&e.b, "entry:")
	e.block = "entry"
	e.entry = len(e.b.buf)
}

// A synthesized member's header: its receiver at `%arg0`, after any `%sret`.
@(private)
open_synth_receiver :: proc(e: ^Emitter, name: string, result: Type_Id) {
	open_function(e, "define %s%s %s(%sptr %%arg0)", llvm_linkage(name), llvm_result_type(e, result), name, sret_param(e, result))
}

// A synthesized member's header: its result, any `%sret`, and each parameter at
// `%argN`, then the already spelled `extra` parameters.
@(private)
open_synth_function :: proc(e: ^Emitter, symbol: ^Symbol, name: string, extra := "") {
	fmt.sbprintf(
		&e.b, "define %s%s %s(%s", llvm_linkage(name), llvm_result_type(e, symbol.result, symbol.result_inout),
		name, sret_param(e, symbol.result, symbol.result_inout),
	)
	for _, index in symbol.params {
		if index > 0 {
			fmt.sbprint(&e.b, ", ")
		}
		fmt.sbprintf(&e.b, "%s %%arg%d%s", synth_param_llvm(e, symbol, index), index, arrives_as_vector(e, symbol, index) ? ".at" : "")
	}
	open_function(e, "%s)", extra)
	// The body names each value parameter by its value.
	for type, index in symbol.params {
		if arrives_as_vector(e, symbol, index) {
			fmt.sbprintfln(&e.b, "  %%arg%d = load %s, ptr %%arg%d.at", index, llvm_type(e, type), index)
		}
	}
}

// Whether value parameter `index` is a vector passed by address.
@(private = "file")
arrives_as_vector :: proc(e: ^Emitter, symbol: ^Symbol, index: int) -> bool {
	type := symbol.params[index]
	return !param_mode_is_pointer(symbol_param_mode(e.c, symbol, index)) && passes_by_address(e, type) && !is_large_value(e, type)
}

// An empty buffer for text that is copied elsewhere once it is finished. The emission
// arena frees nothing, so a buffer grown for one function is used again for the next.
@(private)
take_buffer :: proc(e: ^Emitter) -> strings.Builder {
	if len(e.spare_buffers) == 0 {
		return strings.builder_make()
	}
	buffer := pop(&e.spare_buffers)
	strings.builder_reset(&buffer)
	return buffer
}

// Nothing may refer to the text in `buffer` any longer.
@(private)
give_back_buffer :: proc(e: ^Emitter, buffer: strings.Builder) {
	append(&e.spare_buffers, buffer)
}

@(private)
begin_function_emission :: proc(e: ^Emitter) -> Function_Emission {
	state := Function_Emission{parent = e.b, saved = e.fn}
	use_builder(e, take_buffer(e))
	e.fn = {}
	return state
}

// Writes the finished function into the enclosing one's buffer.
@(private)
finish_function_emission :: proc(e: ^Emitter, state: Function_Emission) {
	parent := state.parent
	close_function(e, &parent)
	use_builder(e, parent)
	e.fn = state.saved
}

// A function made mid-body goes in the module's tail.
@(private)
finish_pending_thunk :: proc(e: ^Emitter, state: Function_Emission) {
	thunk := strings.builder_make()
	close_function(e, &thunk)
	use_builder(e, state.parent)
	e.fn = state.saved
	append(&e.tail, strings.to_string(thunk))
}

// The function in `e.b`, closing brace and all, written to `out` with its frame if
// it began one. Gives its buffer back.
@(private = "file")
close_function :: proc(e: ^Emitter, out: ^strings.Builder) {
	end_generated_frame(e)
	write_function(e, out, end_lifetimes_at_returns(e, strings.to_string(e.b)), e.entry, e.prologue[:], e.copied[:])
	give_back_buffer(e, e.b)
}

// A function's `text` with the `prologue` allocas opening its entry block, which
// starts at `entry`, and without the loads among `copied` that nothing uses.
@(private)
write_function :: proc(
	e: ^Emitter, out: ^strings.Builder, text: string, entry: int, prologue: []string, copied: []string = nil,
) {
	if entry == 0 && len(prologue) > 0 {
		backend_fail(e, "a function has no entry block to hold its storage")
	}
	strings.write_string(out, text[:entry])
	for line in prologue {
		fmt.sbprintln(out, line)
	}
	write_without_unused_loads(out, text[entry:], copied)
}

@(private)
backend_fail :: proc(e: ^Emitter, message: string) {
	if e.failed {
		return
	}
	e.failed = true
	emission_contract_error(e.c, message)
}

// The body of a procedure `name_package_symbols` listed.
@(private)
emit_proc :: proc(e: ^Emitter, symbol_id: Symbol_Id, literal: ^Expr_Proc) {
	symbol := symbol_of(e.c, symbol_id)
	llvm_name := symbol_name(e, symbol_id)
	if !convention_is_foreign(proc_convention_of(e, symbol)) {
		// It asks for a level the build does not already have.
		if symbol.dispatch_cpu > e.c.target.cpu {
			emit_dispatched_proc(e, symbol_id, literal, llvm_name)
		} else {
			emit_proc_definition(e, symbol_id, literal, llvm_name)
		}
		return
	}
	// design.md "Floating-point operators" and "Values that outlive every
	// scope": foreign code may call it in another environment, and on a thread
	// the runtime did not start, so its name is the guard, and the body is apart.
	body := entry_body_name(e, llvm_name)
	emit_proc_definition(e, symbol_id, literal, body)
	emit_foreign_entry_guard(e, symbol, llvm_name, body)
}

// design.md "@(cold)": what follows the signature of each function the
// procedure is emitted as, or "". A generic instance's declaration is a clone of
// the template's, attributes and all.
@(private)
cold_attributes :: proc(symbol: ^Symbol) -> string {
	return symbol.decl != nil && has_attribute(symbol.decl.attributes, "cold") ? " cold noinline" : ""
}

// A Loke procedure's parameters as its definition spells them.
@(private)
loke_param_list :: proc(e: ^Emitter, symbol: ^Symbol, inout: bool) -> string {
	params := make([dynamic]string)
	if returns_sret(e, symbol.result, inout) {
		append(&params, SRET_PARAM)
	}
	for parameter, index in symbol.params {
		mode := symbol_param_mode(e.c, symbol, index)
		append(&params, fmt.aprintf("%s%s %%arg%d", param_llvm(e, parameter, mode), param_nonnull(e, parameter, mode), index))
	}
	return strings.join(params[:], ", ")
}

// Calls `callee` and returns what it returned.
@(private)
emit_forward_ret :: proc(e: ^Emitter, call_word, result, callee, arguments: string) {
	if result == "void" {
		fmt.sbprintfln(&e.b, "  %s void %s(%s)", call_word, callee, arguments)
		fmt.sbprintln(&e.b, "  ret void")
		return
	}
	out := emit_value(e, "%s %s %s(%s)", call_word, result, callee, arguments)
	fmt.sbprintfln(&e.b, "  ret %s %s", result, out)
}

// The procedure's own function, under `llvm_name`; a foreign-convention one is
// a guard's body, which no caller may inline (`emit_foreign_entry_guard`). With
// `copy_cpu`, the copy compiled for that level.
@(private)
emit_proc_definition :: proc(
	e: ^Emitter, symbol_id: Symbol_Id, literal: ^Expr_Proc, llvm_name: string, copy_cpu := Cpu_Level.X86_64,
) {
	symbol := symbol_of(e.c, symbol_id)
	function := begin_function_emission(e)
	defer finish_function_emission(e, function)
	e.copy_cpu = copy_cpu

	e.result_type = symbol.result
	e.result_inout = result_inout_of(e, symbol.proc_type)
	e.abi_foreign = convention_is_foreign(proc_convention_of(e, symbol))

	if e.abi_foreign {
		emit_foreign_signature(e, symbol, llvm_name)
	} else {
		emit_loke_signature(e, symbol, llvm_name)
	}
	debug_mark_proc(e, symbol_id)
	open_entry_block(e)
	begin_generated_frame(e, llvm_name)

	bind_parameters(e, symbol)
	open_result_slot(e, symbol)

	open_drop_flags(e, literal.drop_flag_count, "%dropflag")

	// design.md "Parameter semantics and ABI lowering": the callee drops a `move`
	// parameter, in a scope outside the body's.
	push_scope(e)
	for binding in symbol.param_symbols {
		register_implicit_drop(e, binding)
	}

	e.returns.span = literal.body.span
	emit_scoped_block(e, literal.body)
	if !e.terminated {
		emit_epilogue(e)
	}
	fmt.sbprintln(&e.b, "}")
	fmt.sbprintln(&e.b, "")
}

@(private)
emit_loke_signature :: proc(e: ^Emitter, symbol: ^Symbol, llvm_name: string) {
	if returns_sret(e, symbol.result, e.result_inout) {
		e.abi_sret = "%sret"
	}
	fmt.sbprintf(
		&e.b, "define %s%s %s(%s)%s%s",
		llvm_linkage(llvm_name), llvm_result_type(e, symbol.result, e.result_inout), llvm_name,
		loke_param_list(e, symbol, e.result_inout), cold_attributes(symbol), copy_attributes(e),
	)
	fmt.sbprintln(&e.b, header_end(e))
}

// A value parameter gets its own storage; a pointer-mode one is already an
// alias (design.md "Receiver forms"), and so is a large one: an immutable one's
// caller passes storage nothing else writes during the call, and a `move` one's
// passes storage of the call's own, which the callee writes and drops where it
// is (design.md "Parameter semantics and ABI lowering").
@(private = "file")
bind_parameters :: proc(e: ^Emitter, symbol: ^Symbol) {
	for parameter, index in symbol.params {
		binding := symbol.param_symbols[index]
		if binding == INVALID_SYMBOL {
			continue
		}
		by_pointer := param_mode_is_pointer(symbol_param_mode(e.c, symbol, index))
		bound := symbol_of(e.c, binding)
		place := fmt.aprintf("%%arg%d", index)
		switch {
		case by_pointer && bound != nil && bound.type != parameter:
			// `self: ^Self` binds the address itself, which needs a slot.
			slot := fmt.aprintf("%%p%d.%d", index, next_id(e))
			alloca_named(e, slot, "ptr")
			store_scalar(e, "ptr", place, slot)
			place = slot
		case by_pointer:
		case e.abi_foreign:
			place = emit_foreign_param_slot(e, parameter, index)
		case !passes_by_address(e, parameter):
			slot := fmt.aprintf("%%p%d.%d", index, next_id(e))
			alloca_named(e, slot, llvm_type(e, parameter))
			store(e, parameter, place, slot)
			place = slot
		}
		bind_local(e, binding, place)
	}
}

// The result slot starts at zero, so `or_return` can publish into it. An `sret`
// result writes straight into the caller's storage.
@(private = "file")
open_result_slot :: proc(e: ^Emitter, symbol: ^Symbol) {
	result := symbol.result
	if result == INVALID_TYPE {
		return
	}
	type := e.result_inout ? "ptr" : llvm_type(e, result)
	e.result_slot = e.abi_sret
	if e.result_slot == "" {
		e.result_slot = fmt.aprintf("%%r0.%d", next_id(e))
		alloca_named(e, e.result_slot, type)
	}
	if e.result_inout {
		store_scalar(e, "ptr", "null", e.result_slot)
	} else if zero, ok := llvm_zero(e, result); ok {
		store(e, result, zero, e.result_slot)
	}
}

@(private)
next_id :: proc(e: ^Emitter) -> int {
	e.next += 1
	return e.next
}

@(private)
temp :: proc(e: ^Emitter) -> string {
	return numbered_name("%t", "", next_id(e))
}

// The LLVM intrinsic `key`, declared on its first use unless the module already
// declares the name, as a foreign binding to it does, or defines it. An export
// of a C name the compiler calls, such as `memcmp`, is then what the call
// reaches, as it would be from C, so it must have the type the call expects.
@(private)
declare_intrinsic :: proc(e: ^Emitter, key, result, parameters: string) {
	name := strings.concatenate({"@", key})
	signature := function_type(result, parameters)
	if definition, defined := &e.defined[name]; defined {
		if export := symbol_of(e.c, definition.binding); export != nil && definition.signature != signature {
			errorf(
				e.c, export.span, "L0600", "the exported symbol `%s` has a different type from the compiler's own use of it, `%s`",
				export.link_name, signature,
			)
			definition.binding = INVALID_SYMBOL // reported once
		}
		return
	}
	if register_declaration(e, name, signature) {
		append(&e.tail, fmt.aprintf("declare %s %s(%s)\n", result, name, parameters))
	}
}

// What every use of a declared or defined name agrees on: the LLVM function type
// (`function_type`), or `global <type>`, and the foreign binding that declared
// it or the export that defines it, if one did.
@(private)
Declaration :: struct {
	signature: string,
	binding:   Symbol_Id,
}

@(private)
function_type :: proc(result, parameters: string) -> string {
	return fmt.aprintf("%s (%s)", result, parameters)
}

// Records `name`'s declaration, and reports whether it is the first, which the
// caller then writes. A later one refers to the first, so a foreign binding to
// a name the compiler declares itself, a runtime entry or an intrinsic a
// built-in calls, must lower to the same type (compiler-guide.md "C runtime").
@(private)
register_declaration :: proc(e: ^Emitter, name, signature: string, binding := INVALID_SYMBOL) -> bool {
	first, found := e.declared[name]
	if !found {
		e.declared[name] = {signature, binding}
		return true
	}
	if first.signature == signature {
		return false
	}
	// Reported once: the compiler's own uses follow.
	compiler := first.binding == INVALID_SYMBOL ? first.signature : signature
	bound := symbol_of(e.c, first.binding != INVALID_SYMBOL ? first.binding : binding)
	e.declared[name] = {compiler, INVALID_SYMBOL}
	if bound == nil {
		backend_fail(e, "the compiler declares one name with two types")
		return false
	}
	errorf(
		e.c, bound.span, "L0600", "the foreign symbol `%s` has a different type from the compiler's own declaration, `%s`",
		bound.link_name, compiler,
	)
	return false
}

@(private)
new_label :: proc(e: ^Emitter, prefix: string) -> string {
	return numbered_name(prefix, ".", next_id(e))
}

// `prefix`, `separator`, and `id` in decimal. Nearly every instruction names
// a value or label, so this skips `fmt`'s format parsing.
@(private = "file")
numbered_name :: proc(prefix, separator: string, id: int) -> string {
	digits: [24]u8
	return strings.concatenate({prefix, separator, strconv.write_int(digits[:], i64(id), 10)})
}

// Common instructions, each naming its own result. Types are LLVM text.

// A `bool`, and a flag of the compiler's own, is `i1` as a value and a byte in
// storage: a member of an aggregate, an array element, or a slot. Clang does the
// same for C. LLVM gives an `i1` its own byte, but will not forward a store of
// one to the byte load that a copy of the record around it becomes, so a `bool`
// field would stay in memory where an integer field folds. `load`, `store`,
// `insert`, and `extract` convert, so only what spells storage names the byte.

// The LLVM type storage holds a value of the first-class type `llvm` as.
@(private)
stored_llvm :: proc(llvm: string) -> string {
	return llvm == "i1" ? "i8" : llvm
}

// `value`, of the first-class type `llvm`, as storage holds it.
@(private)
to_stored :: proc(e: ^Emitter, llvm, value: string) -> string {
	if llvm != "i1" {
		return value
	}
	switch value {
	case "true":
		return "1"
	case "false":
		return "0"
	}
	// Any other constant, `zeroinitializer` or `undef`, is spelled alike for both.
	return value[0] == '%' ? emit_value(e, "zext i1 %s to i8", value) : value
}

// The inverse: `value`, read from storage, as the first-class type `llvm`.
@(private)
from_stored :: proc(e: ^Emitter, llvm, value: string) -> string {
	return llvm == "i1" ? emit_value(e, "trunc i8 %s to i1", value) : value
}

// Member `index` of `value`; `member` is its first-class type when that differs
// from what the aggregate holds it as (`stored_llvm`).
@(private)
extract :: proc(e: ^Emitter, aggregate: string, value: string, index: int, member := "") -> string {
	return from_stored(e, member, emit_value(e, "extractvalue %s %s, %d", aggregate, value, index))
}

// `into` is "undef" for the first field of a fresh aggregate.
@(private)
insert :: proc(e: ^Emitter, aggregate, into, field_type, value: string, index: int) -> string {
	return emit_value(
		e, "insertvalue %s %s, %s %s, %d", aggregate, into, stored_llvm(field_type), to_stored(e, field_type, value), index,
	)
}

// A member of an aggregate: its index, its first-class type, and its value.
@(private)
Aggregate_Member :: struct {
	index:       int,
	type, value: string,
}

// A value of the LLVM struct type `aggregate`, from all its members.
@(private)
build_aggregate :: proc(e: ^Emitter, aggregate: string, members: ..Aggregate_Member) -> string {
	built := "undef"
	for member in members {
		built = insert(e, aggregate, built, member.type, member.value, member.index)
	}
	return built
}

// Makes `b` the builder lines are written to, forgetting the newest `load`:
// `Loaded_Value.end` is an offset into the builder `b` replaces.
@(private)
use_builder :: proc(e: ^Emitter, b: strings.Builder) {
	e.b = b
	e.loaded = {end = -1}
}

// A naturally aligned load; an under-aligned place needs `, align N` as `align`.
@(private)
load :: proc(e: ^Emitter, type: string, address: string, align := "") -> string {
	// design.md "Invalid representations": a `bool` byte is 0 or 1.
	range := type == "i1" ? ", !range !{i8 0, i8 2}" : ""
	value := from_stored(e, type, emit_value(e, "load %s, ptr %s%s%s", stored_llvm(type), address, align, range))
	e.loaded = {value, address, len(e.b.buf)}
	return value
}

@(private)
alloca :: proc(e: ^Emitter, type: string) -> string {
	out := temp(e)
	alloca_named(e, out, type)
	return out
}

@(private)
alloca_named :: proc(e: ^Emitter, name, type: string) {
	append(&e.prologue, fmt.aprintf("  %s = alloca %s", name, stored_llvm(type)))
}

// Runtime-sized, so it stays where its count exists.
@(private)
alloca_count :: proc(e: ^Emitter, name, type, count: string) {
	fmt.sbprintfln(&e.b, "  %s = alloca %s, i64 %s", name, stored_llvm(type), count)
}

// The address `format`, a `getelementptr`, spells. Computing it writes nothing,
// so the place the newest `load` read holds what was read as it did before.
@(private)
emit_gep :: proc(e: ^Emitter, format: string, args: ..any) -> string {
	held := loaded_is_newest(e)
	out := emit_value(e, format, ..args)
	keep_loaded(e, held)
	return out
}

// Whether the place the newest `load` read still holds what was read.
@(private)
loaded_is_newest :: proc(e: ^Emitter) -> bool {
	return e.loaded.end == len(e.b.buf)
}

// With `held` what `loaded_is_newest` said before the lines just written, which
// wrote nothing to the place the newest `load` read: it says the same after them.
@(private)
keep_loaded :: proc(e: ^Emitter, held: bool) {
	if held {
		e.loaded.end = len(e.b.buf)
	}
}

@(private)
gep_field :: proc(e: ^Emitter, aggregate: string, address: string, index: int) -> string {
	return emit_gep(e, "getelementptr inbounds %s, ptr %s, i32 0, i32 %d", aggregate, address, index)
}

// The address of part `index`: a struct field or an array element.
// Prefer it to `gep_field` for a Loke record, whose field may be under-aligned.
@(private)
element_address :: proc(e: ^Emitter, owner: Type_Id, base: string, index: int) -> string {
	info := underlying_info(e.c, owner)
	if info != nil && info.kind == .Array {
		out := emit_gep(e, "getelementptr inbounds %s, ptr %s, i64 0, i64 %d", llvm_type(e, owner), base, index)
		if align, known := e.place_align[base]; known {
			e.place_align[out] = align
		}
		return out
	}
	out := gep_field(e, llvm_type(e, owner), base, index)
	// design.md "@(packed)": a packed field is loaded and stored unaligned.
	if info != nil && info.kind == .Struct && index < len(info.fields) {
		if field := symbol_of(e.c, info.fields[index]); field != nil {
			record_field_align(e, owner, base, out, field.type)
		}
	}
	return out
}

// The address of element `index`, an i64 operand.
@(private)
gep_at :: proc(e: ^Emitter, element: string, address: string, index: string) -> string {
	out := emit_gep(e, "getelementptr inbounds %s, ptr %s, i64 %s", stored_llvm(element), address, index)
	// An element of under-aligned storage, such as an array in a packed struct,
	// is as unaligned as the storage.
	if align, known := e.place_align[address]; known {
		e.place_align[out] = align
	}
	return out
}

// The instruction `format` spells, its result named by a new temporary.
@(private)
emit_value :: proc(e: ^Emitter, format: string, args: ..any) -> string {
	out := temp(e)
	fmt.sbprintf(&e.b, "  %s = ", out)
	fmt.sbprintfln(&e.b, format, ..args)
	return out
}

// Whether `value`, an integer of LLVM `type`, is zero, or with `equal` false,
// whether it is not.
@(private)
icmp_zero :: proc(e: ^Emitter, type, value: string, equal := true) -> string {
	return emit_value(e, "icmp %s %s %s, 0", equal ? "eq" : "ne", type, value)
}

@(private)
is_null :: proc(e: ^Emitter, pointer: string) -> string {
	return emit_value(e, "icmp eq ptr %s, null", pointer)
}

@(private)
not_null :: proc(e: ^Emitter, pointer: string) -> string {
	return emit_value(e, "icmp ne ptr %s, null", pointer)
}

// The negation of the `i1` `flag`.
@(private)
not_i1 :: proc(e: ^Emitter, flag: string) -> string {
	return emit_value(e, "xor i1 %s, true", flag)
}

// `a && b` over `i1`s, where `a` may be the literal `true` a fold starts from.
@(private)
combine_and :: proc(e: ^Emitter, a, b: string) -> string {
	return a == "true" ? b : emit_value(e, "and i1 %s, %s", a, b)
}

// `a || b` over `i1`s, where `a` may be the literal `false` a fold starts from.
@(private)
combine_or :: proc(e: ^Emitter, a, b: string) -> string {
	return a == "false" ? b : emit_value(e, "or i1 %s, %s", a, b)
}

// An integer `value` of `from` bits as one of `to` bits: truncated, or extended
// by its sign when `signed`.
@(private)
resize_int :: proc(e: ^Emitter, value: string, from, to: int, signed: bool) -> string {
	if from == to {
		return value
	}
	return emit_value(e, "%s i%d %s to i%d", from > to ? "trunc" : signed ? "sext" : "zext", from, value, to)
}

@(private)
place_label :: proc(e: ^Emitter, label: string) {
	branch(e, label)
	fmt.sbprintfln(&e.b, "%s:", label)
	e.terminated = false
	e.block = label
}

// The current block, for a phi to name the edge leaving it. After a terminator,
// what follows is unreachable and goes in a new block, which this opens.
@(private)
current_block :: proc(e: ^Emitter, prefix: string) -> string {
	if e.terminated {
		place_label(e, new_label(e, prefix))
	}
	return e.block
}

// Ends the current block in `unreachable`.
@(private)
emit_unreachable :: proc(e: ^Emitter) {
	fmt.sbprintln(&e.b, "  unreachable")
	e.terminated = true
}

@(private)
branch :: proc(e: ^Emitter, label: string) {
	if e.terminated {
		return
	}
	fmt.sbprintfln(&e.b, "  br label %%%s", label)
	e.terminated = true
}

@(private)
branch_if :: proc(e: ^Emitter, cond: string, then_label, else_label: string) {
	if e.terminated {
		return
	}
	fmt.sbprintfln(&e.b, "  br i1 %s, label %%%s, label %%%s", cond, then_label, else_label)
	e.terminated = true
}

// A branch whose `then_label` is a failure path, taken only on the way to a
// panic. The weights state what the cold callee would let LLVM infer; the
// tuple is written inline so that it takes no number from the debug metadata.
@(private)
branch_if_unlikely :: proc(e: ^Emitter, cond: string, then_label, else_label: string) {
	if e.terminated {
		return
	}
	fmt.sbprintfln(
		&e.b, `  br i1 %s, label %%%s, label %%%s, !prof !{{!"branch_weights", i32 1, i32 1048575}`,
		cond, then_label, else_label,
	)
	e.terminated = true
}

// Opens the block that runs only where the `i1` `cond` holds. Answers the label of
// what comes after it, which the caller places.
@(private)
enter_if :: proc(e: ^Emitter, cond, body, after: string) -> string {
	body_label, after_label := new_label(e, body), new_label(e, after)
	branch_if(e, cond, body_label, after_label)
	place_label(e, body_label)
	return after_label
}

// `enter_if` where `cond` does not hold.
@(private)
enter_unless :: proc(e: ^Emitter, cond, body, after: string) -> string {
	body_label, after_label := new_label(e, body), new_label(e, after)
	branch_if(e, cond, after_label, body_label)
	place_label(e, body_label)
	return after_label
}

// A memoised private function being written, between `begin_thunk` and `end_thunk`.
@(private)
Thunk_Emission :: struct {
	frame: Function_Emission,
	synth_bodies: bool,
}

// `fresh` is false when `name` is already written, and nothing has begun.
@(private)
begin_thunk :: proc(e: ^Emitter, name: string) -> (thunk: Thunk_Emission, fresh: bool) {
	if e.memo_thunks[name] {
		return
	}
	e.memo_thunks[name] = true
	// Shared with user code, so it never inherits a dead body's licence to abort.
	thunk.synth_bodies = e.synth_bodies
	e.synth_bodies = false
	thunk.frame = begin_function_emission(e)
	return thunk, true
}

// Parks the thunk, once its closing brace is written, in `e.tail`.
@(private)
end_thunk :: proc(e: ^Emitter, thunk: Thunk_Emission) {
	fmt.sbprintln(&e.b, "")
	finish_pending_thunk(e, thunk.frame)
	e.synth_bodies = thunk.synth_bodies
}

// A memoised private function with one entry block. Each body writes its own
// `ret`.
@(private)
memo_thunk :: proc(
	e: ^Emitter,
	name: string,
	part: Type_Id,
	result, params: string,
	body: proc(e: ^Emitter, part: Type_Id),
	framed := false,
) -> string {
	thunk, fresh := begin_thunk(e, name)
	if !fresh {
		return name
	}
	open_function(e, "define private %s %s(%s)", result, name, params)
	if framed {
		begin_generated_frame(e, name)
	}
	body(e, part)
	fmt.sbprintln(&e.b, "}")
	end_thunk(e, thunk)
	return name
}
