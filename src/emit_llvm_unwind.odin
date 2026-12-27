// Panic replay: a procedure's runtime-visible registration, and the generated
// thunk that runs what is still registered.
//
// Part of the textual LLVM backend; see compiler-architecture.md.
package lokec

import "core:fmt"
import "core:strings"

@(private)
Unwind_Env_Binding :: struct {
	symbol: Symbol_Id,
	index:  int,
	// Whether the thunk reads it. One it does not is never stored.
	read: bool,
}

// A line of a procedure's body that may turn out unneeded: the env store of the
// binding at index `binding` in `env_bindings`, or a frame pop when `binding` is
// negative. Offsets are into the body's builder, which only grows.
@(private)
Unwind_Body_Line :: struct {
	start, end, binding: int,
}

// One procedure's runtime-visible cleanup registration. A panic never unwinds
// the native stack: the runtime calls each live frame's generated thunk, which
// reads which actions are registered (`live`) and where their storage is (`env`).
@(private)
Unwind_State :: struct {
	live:  string, // `[n x i8]`: whether action `i` is registered right now
	env:   string, // `[n x ptr]`: the storage each replayed action addresses
	frame: string, // the `{previous, cleanup, context}` record this frame pushes
	ctx:   string, // `[2 x ptr]` = {live, env}, the thunk's one argument
	thunk: string,
	// Every action in source order, so descending-index replay is reverse
	// registration order.
	actions:      [dynamic]Deferred,
	// Per action, whether the body's last word on it registered it rather than
	// cleared it.
	open:         [dynamic]bool,
	// While `reusing`, the next temporary's drop takes action `reuse_at` if that
	// one is the same, as every action from there on is dead (`unwind_rewind`).
	reusing:      bool,
	reuse_at:     int,
	// Each published local's index in `env_bindings`.
	binding_of:   map[Symbol_Id]int,
	env_bindings: [dynamic]Unwind_Env_Binding,
	env_count:    int,
	// In the order they were written.
	body_lines:   [dynamic]Unwind_Body_Line,
	// Registration slots (`Deferred.slot`), so `move` and `drop` can clear them.
	slot_by_symbol: map[Symbol_Id]int,
	// True while the thunk is emitted, so replayed code registers nothing.
	replaying: bool,
	// While replaying, each name the thunk gave a symbol and what the symbol was
	// named before, restored once the thunk is written (`rebind_name`).
	shadowed: [dynamic]Shadowed_Name,
	// The lowest `Function_State.place_align` of the addresses published in an env
	// slot, for the thunk to read a packed place by.
	env_align: map[int]u64,
}

@(private)
Shadowed_Name :: struct {
	symbol: Symbol_Id,
	name:   string,
	bound:  bool,
}

// Names `symbol` `name`; in the thunk, only until the thunk is written, since the
// name is one of the thunk's own.
@(private = "file")
rebind_name :: proc(e: ^Emitter, symbol: Symbol_Id, name: string) {
	if e.unwind.replaying {
		previous, bound := e.names[symbol]
		append(&e.unwind.shadowed, Shadowed_Name{symbol, previous, bound})
	}
	e.names[symbol] = name
}

// Under `-panic=abort` nothing is registered and no thunk is generated.
@(private)
unwind_enabled :: proc(e: ^Emitter) -> bool {
	return e.c.panic_unwind && !e.unwind.replaying && e.unwind.frame != ""
}

// Fresh registration state for one procedure. The names are chosen up front
// because the array sizes are only known once the body is emitted.
@(private)
begin_unwind_frame :: proc(e: ^Emitter, llvm_name: string) {
	e.unwind = Unwind_State {
		actions        = make([dynamic]Deferred),
		open           = make([dynamic]bool),
		binding_of     = make(map[Symbol_Id]int),
		env_bindings   = make([dynamic]Unwind_Env_Binding),
		body_lines     = make([dynamic]Unwind_Body_Line),
		slot_by_symbol = make(map[Symbol_Id]int),
		env_align      = make(map[int]u64),
	}
	if !e.c.panic_unwind {
		return
	}
	id := next_id(e)
	e.unwind.frame = fmt.aprintf("%%uframe.%d", id)
	e.unwind.live = fmt.aprintf("%%ulive.%d", id)
	e.unwind.env = fmt.aprintf("%%uenv.%d", id)
	e.unwind.ctx = fmt.aprintf("%%uctx.%d", id)
	e.unwind.thunk = claim_name(e, fmt.aprintf("@loke.u%d.%s", id, strings.trim_prefix(llvm_name, "@")))
}

@(private)
unwind_reserve :: proc(e: ^Emitter, entry: ^Deferred) {
	if !unwind_enabled(e) {
		return
	}
	entry.slot = len(e.unwind.actions) + 1
	append(&e.unwind.actions, entry^)
	append(&e.unwind.open, false)
	// An action reused after this one would replay after it, though registered later.
	e.unwind.reusing = false
}

// design.md "What the unwind runs, and what it does not": a temporary's drop that the
// action at the rewind point already is takes that action, its env slot included, and
// the next one is asked about the action after it. Its replay is newest first among
// the live ones still, as every action from the rewind point on was dead, so a long
// literal's entries share their actions rather than each adding its own to the frame.
@(private)
unwind_reuse :: proc(e: ^Emitter, entry: ^Deferred) -> bool {
	u := &e.unwind
	if !unwind_enabled(e) || !u.reusing || u.reuse_at >= len(u.actions) {
		return false
	}
	kept := u.actions[u.reuse_at]
	if !is_plain_temporary(kept) || !is_plain_temporary(entry^) || kept.type != entry.type {
		u.reusing = false
		return false
	}
	entry.slot = u.reuse_at + 1
	entry.place_env = kept.place_env
	u.reuse_at += 1
	return true
}

@(private = "file")
is_plain_temporary :: proc(entry: Deferred) -> bool {
	return entry.kind == .Temporary && entry.flag == "" && !entry.on_failure
}

// Where the next action would go: a reused one, or a new one.
@(private)
unwind_next_action :: proc(e: ^Emitter) -> int {
	return e.unwind.reusing ? e.unwind.reuse_at : len(e.unwind.actions)
}

// Every action from `from` on is a temporary's drop the body has cleared since it last
// registered it, so later temporaries may take them again in order (`unwind_reuse`).
// Nothing changes when one is not.
@(private)
unwind_rewind :: proc(e: ^Emitter, from: int) {
	u := &e.unwind
	if !unwind_enabled(e) || from > len(u.actions) {
		return
	}
	for index in from ..< len(u.actions) {
		if !is_plain_temporary(u.actions[index]) || u.open[index] {
			return
		}
	}
	u.reusing, u.reuse_at = true, from
}

@(private)
unwind_stop_reusing :: proc(e: ^Emitter) {
	e.unwind.reusing = false
}

@(private)
unwind_reserve_env :: proc(e: ^Emitter) -> int {
	index := e.unwind.env_count
	e.unwind.env_count += 1
	return index
}

@(private)
unwind_publish_env :: proc(e: ^Emitter, index: int, address: string) {
	if align, known := e.place_align[address]; known {
		published, lower := e.unwind.env_align[index]
		e.unwind.env_align[index] = lower ? min(align, published) : align
	}
	store_scalar(e, "ptr", address, unwind_env_address(e, index))
}

// Records the line written to the body since `start` as one the thunk may turn
// out not to need.
@(private = "file")
unwind_note_body_line :: proc(e: ^Emitter, start, binding: int) {
	append(&e.unwind.body_lines, Unwind_Body_Line{start, len(e.b.buf), binding})
}

// Names a local and publishes its address into the env for the thunk. Which
// locals the thunk reads is known only once it is written, after the body, so
// every one is stored here through its slot's name, and `unwind_finished_body`
// then removes the stores of those it does not read, which are all of them when
// nothing is registered. The prologue defines the names of those it does. `computed`
// says the address is of a place in another value (`debug_mark_variable`).
@(private)
bind_local :: proc(e: ^Emitter, symbol_id: Symbol_Id, name: string, computed := false) {
	rebind_name(e, symbol_id, name)
	debug_mark_variable(e, symbol_id, name, computed)
	if symbol_id == INVALID_SYMBOL || !unwind_enabled(e) {
		return
	}
	u := &e.unwind
	binding, found := u.binding_of[symbol_id]
	if !found {
		binding = len(u.env_bindings)
		u.binding_of[symbol_id] = binding
		append(&u.env_bindings, Unwind_Env_Binding{symbol = symbol_id, index = unwind_reserve_env(e)})
	}
	start := len(e.b.buf)
	fmt.sbprintfln(&e.b, "  store ptr %s, ptr %s.%d", name, u.env, u.env_bindings[binding].index)
	unwind_note_body_line(e, start, binding)
}

// The body, without the lines noted by `unwind_note_body_line` that the finished
// thunk left unneeded.
@(private)
unwind_finished_body :: proc(e: ^Emitter) -> string {
	u := &e.unwind
	body := strings.to_string(e.b)
	if len(u.body_lines) == 0 {
		return body
	}
	stripped := strings.builder_make(0, len(body))
	kept := 0
	for line in u.body_lines {
		if line.binding < 0 ? len(u.actions) != 0 : u.env_bindings[line.binding].read {
			continue
		}
		strings.write_string(&stripped, body[kept:line.start])
		kept = line.end
	}
	strings.write_string(&stripped, body[kept:])
	return strings.to_string(stripped)
}

@(private = "file")
unwind_live_address :: proc(e: ^Emitter, slot: int) -> string {
	return emit_value(e, "getelementptr i8, ptr %s, i64 %d", e.unwind.live, slot)
}

@(private = "file")
unwind_env_address :: proc(e: ^Emitter, index: int) -> string {
	return emit_value(e, "getelementptr ptr, ptr %s, i64 %d", e.unwind.env, index)
}

@(private = "file")
unwind_env_load :: proc(e: ^Emitter, env: string, index: int) -> string {
	address := emit_value(e, "getelementptr ptr, ptr %s, i64 %d", env, index)
	published := emit_value(e, "load ptr, ptr %s", address)
	if align, known := e.unwind.env_align[index]; known {
		e.place_align[published] = align
	}
	return published
}

// Marks an action registered, only once it is *fully* registered
// (design.md "What the unwind runs, and what it does not").
@(private)
unwind_register :: proc(e: ^Emitter, entry: Deferred) {
	if entry.slot == 0 || !unwind_enabled(e) {
		return
	}
	e.unwind.open[entry.slot - 1] = true
	store_scalar(e, "i1", "true", unwind_live_address(e, entry.slot - 1))
}

// A local holds a value again, so its implicit drop is registered once more. A
// replayed deferred assignment does this too: what it names was registered before
// it, so that drop's turn in the thunk is still to come.
@(private)
unwind_revive :: proc(e: ^Emitter, symbol: Symbol_Id) {
	slot := e.unwind.slot_by_symbol[symbol]
	if !e.unwind.replaying {
		unwind_register(e, Deferred{slot = slot})
	} else if slot != 0 {
		store_scalar(e, "i1", "true", unwind_live_address(e, slot - 1))
	}
}

// The `i1` saying whether a flagged local holds a value. The thunk's flags are
// stand-ins seeded `true`, so replayed code asks a body local's registration.
@(private)
unwind_flag_address :: proc(e: ^Emitter, symbol: Symbol_Id) -> string {
	if slot := e.unwind.slot_by_symbol[symbol]; e.unwind.replaying && slot != 0 {
		return unwind_live_address(e, slot - 1)
	}
	return drop_flag_of(e, symbol)
}

// Clears a registration before the action's own code runs, so a panic raised
// by a cleanup cannot ask for it again. It also runs inside the thunk, where
// `e.unwind.live` names the thunk's own view of the array, so a replayed
// `drop(x)` stops x's implicit drop from replaying too.
@(private)
unwind_clear :: proc(e: ^Emitter, slot: int) {
	if slot == 0 {
		return
	}
	if !e.unwind.replaying && slot <= len(e.unwind.open) {
		e.unwind.open[slot - 1] = false
	}
	store_scalar(e, "i1", "false", unwind_live_address(e, slot - 1))
}

// The code this path branches to expects the value `from` registers under `to`, whose
// place it shares and whose turn in the replay is right among that code's own actions.
@(private)
unwind_hand_over :: proc(e: ^Emitter, from, to: Deferred) {
	if from.slot == to.slot {
		return
	}
	unwind_publish_env(e, to.place_env, to.place)
	store_scalar(e, "i1", "true", unwind_live_address(e, to.slot - 1))
	unwind_clear(e, from.slot)
}

// The frame prologue, written once the body and the thunk are emitted and the
// array lengths and the locals the thunk reads are known.
@(private)
emit_unwind_prologue :: proc(e: ^Emitter) {
	u := &e.unwind
	if len(u.actions) == 0 {
		return
	}
	// `{` is a directive to core:fmt, so the record type is written literally;
	// the push fills in all of it.
	alloca_named(e, u.frame, "{ ptr, ptr, ptr }")
	alloca_named(e, u.live, fmt.aprintf("[%d x i8]", len(u.actions)))
	fmt.sbprintfln(
		&e.b, "  call void @llvm.memset.p0.i64(ptr %s, i8 0, i64 %d, i1 false)",
		u.live, len(u.actions),
	)
	alloca_named(e, u.env, fmt.aprintf("[%d x ptr]", max(u.env_count, 1)))
	for binding in u.env_bindings {
		if binding.read {
			fmt.sbprintfln(
				&e.b, "  %s.%d = getelementptr ptr, ptr %s, i64 %d", u.env, binding.index, u.env, binding.index,
			)
		}
	}
	alloca_named(e, u.ctx, "[2 x ptr]")
	store_scalar(e, "ptr", u.live, u.ctx)
	slot := emit_value(e, "getelementptr ptr, ptr %s, i64 1", u.ctx)
	store_scalar(e, "ptr", u.env, slot)
	fmt.sbprintfln(
		&e.b, "  call void @loke_rt_v1_frame_push(ptr %s, ptr %s, ptr %s)",
		u.frame, u.thunk, u.ctx,
	)
}

// A procedure that registers nothing pushes nothing, so `unwind_finished_body`
// removes this pop: a call into the runtime is one the optimizer cannot remove,
// and every return would pay for it.
@(private)
emit_unwind_pop :: proc(e: ^Emitter) {
	if !unwind_enabled(e) {
		return
	}
	start := len(e.b.buf)
	fmt.sbprintfln(&e.b, "  call void @loke_rt_v1_frame_pop(ptr %s)", e.unwind.frame)
	unwind_note_body_line(e, start, -1)
}

// design.md "What the unwind runs, and what it does not": a generated body that
// holds owners registers them as a procedure does, and a procedure's starts here
// too. It starts the frame while still in its entry block; what it emits next is
// written aside, since the prologue depends on all of it. `emit_ret` pops the
// frame.
@(private)
begin_generated_frame :: proc(e: ^Emitter, name: string) -> strings.Builder {
	begin_unwind_frame(e, name)
	header := e.b
	use_builder(e, take_buffer(e))
	return header
}

// Called once the body's closing brace is written.
@(private)
end_generated_frame :: proc(e: ^Emitter, header: strings.Builder) {
	// The thunk first: the locals it reads are the ones the body publishes.
	emit_unwind_thunk(e)
	body, written := unwind_finished_body(e), e.b
	use_builder(e, header)
	emit_unwind_prologue(e)
	strings.write_string(&e.b, body)
	give_back_buffer(e, written)
}

// The generated thunk: replay every still-registered action of one frame,
// newest first. LLVM functions do not nest, so it waits for the end of the module.
@(private)
emit_unwind_thunk :: proc(e: ^Emitter) {
	u := &e.unwind
	if len(u.actions) == 0 {
		return
	}
	// A function state of its own, which keeps only the parent's actions and the
	// CPU copy being written, with its output empty. Runs after the parent's body
	// and before its prologue.
	parent, parent_body := e.fn, e.b
	use_builder(e, take_buffer(e))
	e.fn = Function_State {
		unwind   = parent.unwind,
		copy_cpu = parent.copy_cpu,
	}
	u.replaying = true

	open_function(e, "define private void %s(ptr %%ctx)%s", u.thunk, copy_attributes(e))
	u.live = load(e, "ptr", "%ctx")
	env := unwind_env_load(e, "%ctx", 1)

	// Rebind every published local to the value its address will be loaded into
	// from the env. The loads are written once the replay is, and only for the
	// locals it names.
	loads_at := len(e.b.buf)
	values := make([dynamic]string, 0, len(u.env_bindings), context.temp_allocator)
	for binding in u.env_bindings {
		value := temp(e)
		append(&values, value)
		rebind_name(e, binding.symbol, value)
	}

	// The drop flags are parent allocas the thunk cannot reach. Each gets a local
	// stand-in seeded `true`: an action only runs where its live byte already says
	// so.
	open_drop_flags(e, len(parent.drop_flags), "%udropflag")
	for flag in e.drop_flags {
		store_scalar(e, "i1", "true", flag)
	}

	for index := len(u.actions) - 1; index >= 0; index -= 1 {
		if first := first_plain_drop(e, index); first <= index {
			emit_replay_drops(e, first, index, env)
			index = first
			continue
		}
		address := unwind_live_address(e, index)
		flag := load(e, "i1", address)
		run, skip := new_label(e, "unwind.run"), new_label(e, "unwind.skip")
		branch_if(e, flag, run, skip)
		place_label(e, run)
		store_scalar(e, "i1", "false", address)
		emit_replay_action(e, u.actions[index], env)
		place_label(e, skip)
	}
	fmt.sbprintln(&e.b, "  ret void")
	fmt.sbprintln(&e.b, "}")
	fmt.sbprintln(&e.b, "")

	replay := strings.to_string(e.b)
	mark_replay_reads(u, replay[loads_at:], values[:])
	loads := strings.builder_make()
	// A local the replay binds again, as one declared in a deferred block, has
	// a name of the replay's own by now, so the values are the ones chosen above.
	for binding, index in u.env_bindings {
		if binding.read {
			address := temp(e)
			fmt.sbprintfln(&loads, "  %s = getelementptr ptr, ptr %s, i64 %d", address, env, binding.index)
			fmt.sbprintfln(&loads, "  %s = load ptr, ptr %s", values[index], address)
		}
	}
	text := strings.builder_make()
	replay = strings.concatenate({replay[:loads_at], strings.to_string(loads), replay[loads_at:]})
	write_function(e, &text, end_lifetimes_at_returns(e, replay), e.entry, e.prologue[:], e.copied[:])
	append(&e.pending_thunks, strings.to_string(text))

	#reverse for shadowed in u.shadowed {
		if shadowed.bound {
			e.names[shadowed.symbol] = shadowed.name
		} else {
			delete_key(&e.names, shadowed.symbol)
		}
	}
	give_back_buffer(e, e.b)
	use_builder(e, parent_body)
	e.fn = parent
}

// The env slot holding the address of what an action drops, where a drop is all
// it does and that is the type's own (`drop_thunk`); -1 for any other action.
@(private = "file")
plain_drop_env :: proc(e: ^Emitter, entry: Deferred) -> int {
	env := -1
	#partial switch entry.kind {
	case .Temporary:
		env = entry.place_env
	case .Local:
		if binding, bound := e.unwind.binding_of[entry.place_symbol]; bound {
			env = e.unwind.env_bindings[binding].index
		}
	}
	return env in e.unwind.env_align ? -1 : env
}

// Where the run of plain drops ending at action `last` starts: past `last` when
// that action is none.
@(private = "file")
first_plain_drop :: proc(e: ^Emitter, last: int) -> int {
	first := last + 1
	for first > 0 && plain_drop_env(e, e.unwind.actions[first - 1]) >= 0 {
		first -= 1
	}
	return first
}

// Replays the plain drops `first ..= last` from a table. Nearly every action is
// one, so a replay written out as code is as large as the body it serves, and
// only a panic runs it.
@(private = "file")
emit_replay_drops :: proc(e: ^Emitter, first, last: int, env: string) {
	u := &e.unwind
	table := claim_name(e, fmt.aprintf("@.loke.drops.%d", next_id(e)))
	rows := strings.builder_make()
	for entry, index in u.actions[first:last + 1] {
		fmt.sbprintf(&rows, "%s{{ ptr, i64 } {{ ptr %s, i64 %d }", index > 0 ? ", " : "", drop_thunk(e, entry.type), plain_drop_env(e, entry))
		if entry.kind == .Local {
			u.env_bindings[u.binding_of[entry.place_symbol]].read = true
		}
	}
	count := last - first + 1
	append(&e.globals, fmt.aprintf(
		"%s = private unnamed_addr constant [%d x {{ ptr, i64 }] [%s]\n", table, count, strings.to_string(rows),
	))
	fmt.sbprintfln(
		&e.b, "  call void @loke_rt_v1_replay_drops(ptr %s, ptr %s, ptr %s, i64 %d)",
		unwind_live_address(e, first), env, table, count,
	)
}

// What the thunk runs for one registered action. `env` is its view of the env.
@(private = "file")
emit_replay_action :: proc(e: ^Emitter, entry: Deferred, env: string) {
	switch entry.kind {
	case .Array:
		buffer := unwind_env_load(e, env, entry.array_buffer_env)
		count := load(e, "i64", unwind_env_load(e, env, entry.array_count_env))
		flags := entry.array_flags == "" ? "" : unwind_env_load(e, env, entry.array_flags_env)
		emit_drop_elements_reversed(e, entry.type, buffer, count, flags)
	case .Written:
		emit_scoped_statement(e, entry.stmt)
	case .Box_Release:
		emit_box_release(e, entry.type, unwind_env_load(e, env, entry.place_env))
	case .Frame_Release:
		emit_frame_release(e, entry.type, unwind_env_load(e, env, entry.place_env))
	case .Pack_Release:
		emit_pack_release(e, entry.type, unwind_env_load(e, env, entry.place_env))
	case .Temporary:
		emit_drop_place(e, entry.type, unwind_env_load(e, env, entry.place_env))
	case .Local:
		if place, bound := e.names[entry.place_symbol]; bound {
			emit_drop_place(e, entry.type, place)
		}
	}
}

// Mark the locals the replay's text names.
@(private = "file")
mark_replay_reads :: proc(u: ^Unwind_State, replay: string, values: []string) {
	reads := make(map[string]int, len(values), context.temp_allocator)
	for value, index in values {
		reads[value] = index
	}
	for at := 0; at < len(replay); {
		found := strings.index_byte(replay[at:], '%')
		if found < 0 {
			break
		}
		start := at + found
		end := start + 1
		for end < len(replay) && unquoted_name_byte(replay[end]) {
			end += 1
		}
		if index, bound := reads[replay[start:end]]; bound {
			u.env_bindings[index].read = true
		}
		at = end
	}
}
