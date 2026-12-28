// Lifecycle bodies: value clones and drops, and the generated `try_clone` and
// `clone` members.
//
// Part of the textual LLVM backend; see compiler-architecture.md.
package lokec

import "core:fmt"

// Deep-copies `src` into `out`, answering an `i1` that is true on success. On
// failure `out` owns nothing, so the caller can destroy exactly the prefix it did
// build.
@(private)
emit_try_clone_into :: proc(e: ^Emitter, type: Type_Id, out, src, allocator: string) -> string {
	operations := emit_lifecycle(e, type)
	if operations.boxed {
		return emit_box_try_clone_into(e, type, out, src, allocator)
	}
	if operations.container {
		if operations.try_clone == INVALID_SYMBOL {
			// `container_clone_thunk` relies on it for the elements.
			backend_fail(e, fmt.aprintf("a copy of `%s` was not enrolled", type_name(e.c, type)))
			return "false"
		}
		helper := type_is_map(e.c, type) ? "loke_rt_v1_map_clone" : "loke_rt_v1_dyn_clone"
		// design.md "What the unwind runs, and what it does not": the elements copied
		// so far are the unwind's while a later one's hook runs.
		guard := Deferred{}
		if emit_lifecycle(e, container_element(e.c, type)).clone_fallible || emit_lifecycle(e, container_key(e.c, type)).clone_fallible {
			guard = begin_temporary_drop(e, type, out)
		}
		status := emit_value(
			e, "call i32 @%s(ptr %s, ptr %s, ptr %s, ptr %s)", helper, out, src, container_ops_global(e, type), allocator,
		)
		finish_temporary_drop(e, guard)
		return icmp_zero(e, "i32", status, equal = false)
	}
	value := clone_operand(e, type, src)
	if !operations.clone_fallible {
		store(e, type, emit_clone_value(e, type, value, allocator), out)
		return "true"
	}
	hook := operations.try_clone
	if hook == INVALID_SYMBOL {
		if emit_dead_move_only_copy(e, type) {
			return "false"
		}
		backend_fail(e, "a fallible container element has no `try_clone` member")
		return "false"
	}
	cloned, broke, error := emit_clone_call(e, hook, type, value, allocator)
	ok := not_i1(e, broke)
	// A failed clone returns an inert zero the caller must not count as
	// initialised, so the value is stored only on success.
	store_label, fail_label, done_label := new_label(e, "clone.store"), new_label(e, "clone.refused"), new_label(e, "clone.done")
	branch_if(e, ok, store_label, fail_label)
	place_label(e, store_label)
	store(e, type, cloned, out)
	branch(e, done_label)
	place_label(e, fail_label)
	emit_restore_refusal(e, allocator, error)
	place_label(e, done_label)
	return ok
}

// The value at `source` for a clone to read. A large one is read where it is, with
// no copy of it in the frame: it is borrowed meanwhile, and a `hook(copy)` writes
// no storage but its own (design.md "Lifecycle hooks and resource types").
@(private)
clone_operand :: proc(e: ^Emitter, type: Type_Id, source: string) -> string {
	if is_large_value(e, type) {
		return aligned_copy_if_needed(e, type, source)
	}
	return load_place(e, type, source)
}

// `try_clone`s the value at `source` into storage of its own, which starts
// `zeroed` when the caller hands it on even after a failure: the copy, which
// holds a value only where `ok` is true.
@(private)
try_clone_value :: proc(e: ^Emitter, type: Type_Id, source, allocator: string, zeroed := false) -> (cloned, ok: string) {
	if hook := emit_lifecycle(e, type).try_clone; is_large_value(e, type) && hook != INVALID_SYMBOL {
		// The call's own result holds the copy.
		refused, error: string
		cloned, refused, error = emit_clone_call(e, hook, type, clone_operand(e, type, source), allocator)
		fail_label, done_label := new_label(e, "clone.refused"), new_label(e, "clone.done")
		branch_if(e, refused, fail_label, done_label)
		place_label(e, fail_label)
		emit_restore_refusal(e, allocator, error)
		place_label(e, done_label)
		return cloned, not_i1(e, refused)
	}
	destination := alloca(e, llvm_type(e, type))
	if zeroed {
		store(e, type, "zeroinitializer", destination)
	}
	ok = emit_try_clone_into(e, type, destination, source, allocator)
	return load_temporary(e, type, destination), ok
}

// An implicit copy goes through `clone`, which calls `try_clone` once and
// applies the allocator's failure policy (design.md "Allocation failure"). An
// empty `allocator` means the build-selected default.
@(private)
emit_clone_value :: proc(e: ^Emitter, type: Type_Id, value: string, allocator := "") -> string {
	entry := emit_lifecycle(e, type)
	// A string copy retains a shared handle; only `.copy()` allocates.
	if entry.intrinsic && !entry.container {
		owner := extract(e, STRING_TYPE, value, STRING_OWNER)
		fmt.sbprintfln(&e.b, "  call void @loke_rt_v1_string_retain(i64 %s)", owner)
		return value
	}
	provider := allocator == "" ? emit_default_allocator(e) : allocator
	if entry.container || entry.boxed {
		cloned, ok := try_clone_value(e, type, spill(e, type, value), provider)
		fail_label, done_label := new_label(e, "cclone.fail"), new_label(e, "cclone.done")
		branch_if(e, ok, done_label, fail_label)
		place_label(e, fail_label)
		emit_alloc_failed(e, provider)
		place_label(e, done_label)
		return cloned
	}
	// Fixed arrays have a generated `try_clone` but no public `clone` member.
	if info := underlying_info(e.c, type); info != nil && info.kind == .Array {
		return emit_clone_with_policy(e, type, value, provider)
	}
	hook := entry.clone
	if hook == INVALID_SYMBOL {
		if emit_dead_move_only_copy(e, type) {
			return "undef"
		}
		backend_fail(e, fmt.aprintf("an implicit copy of `%s` has no `clone` member", type_name(e.c, type)))
		return "0"
	}
	receiver_type, receiver := call_receiver_operand(e, hook, type, value)
	return emit_call_result(
		e, type, callee_name(e, hook), fmt.aprintf("%s %s, ptr %s", receiver_type, receiver, provider),
	)
}

// Calls one `try_clone`, which returns `Result(T, Allocator_Error)`. `cloned` is
// only meaningful where `failed` is false, and `error`, the `Allocator_Error`,
// only where it is true.
@(private)
emit_clone_call :: proc(
	e: ^Emitter, hook: Symbol_Id, subject: Type_Id, value, allocator: string,
) -> (cloned: string, failed: string, error: string) {
	result := symbol_of(e.c, hook).result
	receiver_type, receiver := call_receiver_operand(e, hook, subject, value)
	returned := emit_call_result(
		e, result, callee_name(e, hook), fmt.aprintf("%s %s, ptr %s", receiver_type, receiver, allocator),
	)
	slot := value_address(e, result, returned)
	failed = emit_union_failed(e, result, returned)
	cloned = load_temporary(e, subject, slot)
	error = load_place(e, TYPE_ALLOCATOR_ERROR, slot)
	return
}

// Generated field-wise `try_clone`: clones every owning part, destroys the
// partial result on failure, and returns zero plus the error
// (design.md "Lifecycle hooks and resource types").
@(private)
emit_synth_try_clone :: proc(e: ^Emitter, symbol: ^Symbol, name: string) {
	function := begin_function_emission(e)
	defer finish_function_emission(e, function)
	subject := symbol.params[0]
	operations := emit_lifecycle(e, subject)
	value_type := llvm_type(e, subject)
	result := symbol.result
	open_synth_function(e, symbol, name)
	header := begin_generated_frame(e, name)
	subject_value := synth_receiver_value(e, symbol)
	info := underlying_info(e.c, subject)

	if hook := operations.custom_try_clone; hook != INVALID_SYMBOL {
		// A user `hook(copy)` is the primitive; forward the receiver in its own
		// mode, a large value as the address it travels as.
		hook_type, hook_receiver := param_llvm(e, subject, .Value), subject_value
		if hook_sym := symbol_of(e.c, hook);
		   hook_sym != nil && param_mode_is_pointer(symbol_param_mode(e.c, hook_sym, 0)) {
			hook_type, hook_receiver = "ptr", "%arg0"
		}
		custom := emit_call_result(e, result, symbol_name(e, hook), fmt.aprintf("%s %s, ptr %%arg1", hook_type, hook_receiver))
		emit_ret(e, result, custom)
	} else if !operations.managed {
		// An unmanaged value is its own clone. (A `string` part is infallible but
		// managed: it still needs a retain.)
		emit_ret_alloc_result(e, result, "false", subject_value)
	} else if info != nil && info.kind == .Union {
		emit_union_try_clone_body(e, subject, info, result, value_type, subject_value)
	} else if operations.intrinsic || operations.boxed {
		// `string`, `[dynamic]T`, `map[K]V` and `Box(T)` carry a `try_clone` whose
		// body is the same intrinsic copy the implicit paths use.
		value, ok := try_clone_value(e, subject, spill(e, subject, subject_value), "%arg1", zeroed = true)
		emit_ret(e, result, emit_alloc_result(e, result, not_i1(e, ok), value))
	} else {
		emit_fieldwise_try_clone_body(e, subject, info, result, value_type, subject_value)
	}
	fmt.sbprintln(&e.b, "}")
	end_generated_frame(e, header)
}

// Both sides live in memory: a failure path drops what the destination holds,
// and it starts zeroed so every hook sees the inert value, never garbage.
// A panicking hook leaves the completed parts to the unwind, apart from the
// incomplete result, whose own drop hook must not run. A large copy is built in
// the caller's result, which holds its payload at its start.
@(private = "file")
emit_fieldwise_try_clone_body :: proc(
	e: ^Emitter, subject: Type_Id, info: ^Type_Info, result: Type_Id, value_type: string,
	subject_value: string,
) {
	self := value_address(e, subject, subject_value)
	in_place := returns_sret(e, result, false)
	out := in_place ? "%sret" : alloca(e, value_type)
	store(e, in_place ? result : subject, "zeroinitializer", out)
	if info != nil && info.kind == .Array {
		guard := emit_clone_elements(e, info.element, self, out, fmt.aprintf("%d", info.count), subject, out, nil, result)
		finish_temporary_drop(e, guard)
	} else {
		emit_clone_record_parts(e, subject, self, out, result)
	}
	if in_place {
		emit_union_store_tag(e, result, out, union_index_of(e.c, result, "ok"))
		emit_ret_sret(e)
		return
	}
	emit_ret(e, result, emit_alloc_result(e, result, "false", load_place(e, subject, out)))
}

// Returns an `emit_alloc_result` whose outcome is known, `failed` being "true" or
// "false". A large one is written where the caller wants it.
@(private = "file")
emit_ret_alloc_result :: proc(e: ^Emitter, result: Type_Id, failed: string, value := "", error := "") {
	if !returns_sret(e, result, false) {
		emit_ret(e, result, emit_alloc_result(e, result, failed, value, error))
		return
	}
	refused := failed == "true"
	payload := !refused ? value : error != "" ? error : emit_take_refusal(e)
	store(e, result, "zeroinitializer", "%sret")
	emit_union_write_variant(e, result, "%sret", union_index_of(e.c, result, refused ? "err" : "ok"), payload)
	emit_ret_sret(e)
}

// Clones a record's parts in order into `out`, leaving each completed one to the
// unwind until the whole record is built.
@(private = "file")
emit_clone_record_parts :: proc(e: ^Emitter, subject: Type_Id, self, out: string, result: Type_Id) {
	guards := make([]Deferred, clone_part_count(e.c, subject))
	for index in 0 ..< len(guards) {
		part := clone_part(e.c, subject, index)
		source := element_address(e, subject, self, index)
		destination := element_address(e, subject, out, index)
		if !emit_lifecycle(e, part).managed {
			store(e, part, load_temporary(e, part, source), destination)
			continue
		}
		cloned, failed, error := emit_part_clone(e, part, source)
		if failed != "" {
			unwind, ok := new_label(e, "clone.unwind"), new_label(e, "clone.ok")
			branch_if(e, failed, unwind, ok)

			// Drop the parts already built, in reverse; later ones are still zero.
			place_label(e, unwind)
			drop_built_parts(e, subject, out, guards[:index])
			emit_ret_alloc_result(e, result, "true", error = error)
			// Only a successful part is published, so a hook that returns a live value
			// beside an error cannot leak it into the temporary.
			place_label(e, ok)
		}
		store(e, part, cloned, destination)
		guards[index] = guard_record_part(e, subject, out, index)
	}
	for guard in guards {
		finish_temporary_drop(e, guard)
	}
}

// Drops a record's completed parts, last first, each unregistered just before
// its drop, so a panic in one still leaves the others to the unwind.
@(private = "file")
drop_built_parts :: proc(e: ^Emitter, record: Type_Id, out: string, guards: []Deferred) {
	for done := len(guards) - 1; done >= 0; done -= 1 {
		finish_temporary_drop(e, guards[done])
		emit_drop_record_part(e, record, out, done)
	}
}

// Drops the first `count` elements, last first. Without `flags`, the unwind still
// owns the elements before the one whose drop is running. With them, an element
// is live only where its flag says so, and the flag is cleared before its hook
// runs, so a panic from that hook cannot replay the same element.
@(private)
emit_drop_elements_reversed :: proc(e: ^Emitter, element: Type_Id, items, count: string, flags := "") {
	cursor := alloca(e, "i64")
	store_scalar(e, "i64", count, cursor)
	guard := Deferred{}
	if flags == "" && emit_lifecycle(e, element).drop_may_panic {
		guard = register_array_cleanup(e, element, items, "", cursor)
	}
	emit_drop_counted_elements(e, element, items, cursor, flags)
	finish_temporary_drop(e, guard)
}

// `emit_drop_elements_reversed` over the first `cursor` elements, counting the
// cursor down before each drop, so a registration the caller holds over the
// cursor, and the flags, leaves the unwind exactly the elements not yet dropped.
@(private)
emit_drop_counted_elements :: proc(e: ^Emitter, element: Type_Id, items, cursor: string, flags := "") {
	head := new_label(e, "elements.drop.head")
	body, done := new_label(e, "elements.drop.body"), new_label(e, "elements.drop.done")
	place_label(e, head)
	remaining := load(e, "i64", cursor)
	more := emit_value(e, "icmp sgt i64 %s, 0", remaining)
	branch_if(e, more, body, done)
	place_label(e, body)
	index := emit_value(e, "sub i64 %s, 1", remaining)
	store_scalar(e, "i64", index, cursor)
	if flags != "" {
		flag_address := gep_at(e, "i1", flags, index)
		live := load(e, "i1", flag_address)
		run := new_label(e, "elements.drop.run")
		branch_if(e, live, run, head)
		place_label(e, run)
		store_scalar(e, "i1", "false", flag_address)
	}
	emit_drop_place(e, element, gep_at(e, llvm_type(e, element), items, index))
	branch(e, head)
	place_label(e, done)
}

// Drops what a variadic call's staged array, `entry`, still flags as owned.
@(private)
emit_drop_staged_array :: proc(e: ^Emitter, entry: Deferred) {
	emit_drop_elements_reversed(e, entry.type, entry.array_buffer, load(e, "i64", entry.array_count), entry.array_flags)
}

// Registers one completed part of a record for the unwind, apart from the
// record, whose own hook must not run for it.
@(private)
guard_record_part :: proc(e: ^Emitter, record: Type_Id, base: string, index: int) -> Deferred {
	if !unwind_enabled(e) {
		return Deferred{}
	}
	return record_part_cleanup(e, record, base, index)
}

// `guard_record_part` for a record literal, whose later fields are expressions
// that may exit: the part is held too, so such an exit drops it (`hold_built_part`).
@(private)
hold_record_part :: proc(e: ^Emitter, record: Type_Id, base: string, index: int) -> Deferred {
	return hold_cleanup(e, record_part_cleanup(e, record, base, index))
}

// The drop of one part of a record, registered for the unwind where there is one.
@(private = "file")
record_part_cleanup :: proc(e: ^Emitter, record: Type_Id, base: string, index: int) -> Deferred {
	if !emit_lifecycle(e, clone_part(e.c, record, index)).managed {
		return Deferred{}
	}
	return begin_temporary_drop(e, clone_part(e.c, record, index), element_address(e, record, base, index))
}

// design.md "What the unwind runs, and what it does not": a panic from the
// record's hook, or from one part's drop, still leaves the parts not yet
// dropped to the unwind. Each is registered until its own drop starts.
@(private = "file")
guard_record_parts :: proc(e: ^Emitter, record: Type_Id, base: string, hook: bool) -> []Deferred {
	guards := make([]Deferred, clone_part_count(e.c, record))
	if !unwind_enabled(e) {
		return guards
	}
	at_risk := make([]bool, len(guards))
	risky := hook
	for index := len(guards) - 1; index >= 0; index -= 1 {
		at_risk[index] = risky
		risky ||= emit_lifecycle(e, clone_part(e.c, record, index)).drop_may_panic
	}
	// Registered in declaration order, so the unwind replays them in drop order.
	for index in 0 ..< len(guards) {
		if at_risk[index] {
			guards[index] = guard_record_part(e, record, base, index)
		}
	}
	return guards
}

@(private = "file")
emit_drop_record_part :: proc(e: ^Emitter, record: Type_Id, base: string, index: int) {
	part := clone_part(e.c, record, index)
	if !emit_lifecycle(e, part).managed {
		return
	}
	emit_drop_place(e, part, element_address(e, record, base, index))
}

// Clones the first `total` elements from `source` in one runtime loop. A cursor
// counts the completed elements, and so is also their registration, which the
// caller clears once what holds them is complete. A failure drops exactly the
// progress the cursor holds, then `built_parts`, the parts of `record` at `out`
// finished before these, and returns the error.
@(private = "file")
emit_clone_elements :: proc(
	e: ^Emitter, element: Type_Id, source, destination, total: string,
	record: Type_Id, out: string, built_parts: []Deferred, result: Type_Id,
) -> Deferred {
	element_llvm := llvm_type(e, element)
	cursor := new_counter(e)
	guard := register_array_cleanup(e, element, destination, "", cursor)
	loop := open_counted_loop(e, cursor, "elements.clone", total)

	from := gep_at(e, element_llvm, source, loop.index)
	into := gep_at(e, element_llvm, destination, loop.index)
	cloned, failed, error := emit_part_clone(e, element, from)
	if failed != "" {
		fail, ok := new_label(e, "elements.clone.fail"), new_label(e, "elements.clone.ok")
		branch_if(e, failed, fail, ok)
		place_label(e, fail)
		finish_temporary_drop(e, guard)
		emit_drop_elements_reversed(e, element, destination, loop.index)
		drop_built_parts(e, record, out, built_parts)
		emit_ret_alloc_result(e, result, "true", error = error)
		place_label(e, ok)
	}
	store(e, element, cloned, into)
	close_counted_loop(e, loop)
	return guard
}

// Clones one part through its own `try_clone`. Returns the value, the error flag,
// "" for a part whose clone cannot fail, and the `Allocator_Error`, empty when the
// failure is still a status in the runtime's note; the caller publishes the value
// only on success.
@(private = "file")
emit_part_clone :: proc(e: ^Emitter, part: Type_Id, source: string) -> (cloned, failed, error: string) {
	operations := emit_lifecycle(e, part)
	if !operations.clone_fallible {
		return emit_clone_value(e, part, clone_operand(e, part, source), "%arg1"), "", ""
	}
	if operations.container || operations.boxed {
		value, ok := try_clone_value(e, part, source, "%arg1")
		return value, not_i1(e, ok), ""
	}
	hook := operations.try_clone
	if hook == INVALID_SYMBOL {
		backend_fail(e, "a fallible clone part has no `try_clone` member")
		return "0", "true", ""
	}
	return emit_clone_call(e, hook, part, clone_operand(e, part, source), "%arg1")
}

@(private)
emit_synth_clone :: proc(e: ^Emitter, symbol: ^Symbol, name: string) {
	function := begin_function_emission(e)
	defer finish_function_emission(e, function)
	subject := symbol.params[0]
	open_synth_function(e, symbol, name)
	cloned := emit_clone_with_policy(e, subject, synth_receiver_value(e, symbol), "%arg1")
	emit_ret(e, subject, cloned)
	fmt.sbprintln(&e.b, "}")
}

// An implicit copy has nowhere to return an error, so the runtime applies the
// allocator's own policy (design.md "Allocation failure").
@(private = "file")
emit_clone_with_policy :: proc(e: ^Emitter, subject: Type_Id, value, allocator: string) -> string {
	hook := emit_lifecycle(e, subject).try_clone
	if hook == INVALID_SYMBOL {
		backend_fail(e, "a policy-following copy has no `try_clone` operation")
		return "0"
	}
	cloned, failed, error := emit_clone_call(e, hook, subject, value, allocator)
	fail, ok := new_label(e, "clone.failed"), new_label(e, "ok")
	branch_if(e, failed, fail, ok)
	place_label(e, fail)
	emit_restore_refusal(e, allocator, error)
	emit_alloc_failed(e, allocator)
	place_label(e, ok)
	return cloned
}

// Lifecycle decisions come from the completed semantic snapshot.
@(private)
emit_lifecycle :: proc(e: ^Emitter, type: Type_Id) -> Lifecycle_Operations {
	if type == INVALID_TYPE { return Lifecycle_Operations{} }
	operations, resolved := resolved_lifecycle_operations(e.c, type)
	if !resolved {
		backend_fail(e, "lifecycle operations were not finalized during checking")
		return Lifecycle_Operations{}
	}
	return operations
}

// Drops the value at `address`. One drop per type serves every place that would
// write out several: each exit and each unwind owes the drops of all it holds, so
// written out at each they were half of a large program's code. A place below the
// type's alignment has its own (design.md "@(packed)").
@(private)
emit_drop_place :: proc(e: ^Emitter, type: Type_Id, address: string) {
	if !emit_lifecycle(e, type).managed {
		return
	}
	if drop_has_steps(e, type) && place_align_of(e, address, type) >= type_align(e.c, type) {
		fmt.sbprintfln(&e.b, "  call void %s(ptr %s)", drop_thunk(e, type), address)
		return
	}
	emit_drop_steps(e, type, address)
}

// Whether a drop is more than one call: a union's tests its tag, an array's is a
// loop, and a record's runs its hook and drops each part.
@(private = "file")
drop_has_steps :: proc(e: ^Emitter, type: Type_Id) -> bool {
	operations := emit_lifecycle(e, type)
	if operations.boxed || operations.container || operations.provider || operations.intrinsic {
		return false
	}
	if info := underlying_info(e.c, type); info != nil && (info.kind == .Array || info.kind == .Union) {
		return true
	}
	steps := operations.custom_drop != INVALID_SYMBOL ? 1 : 0
	for index in 0 ..< clone_part_count(e.c, type) {
		if emit_lifecycle(e, clone_part(e.c, type, index)).managed {
			steps += 1
		}
	}
	return steps > 1
}

// The one drop of a managed type, which is also what a container calls for each
// element. design.md "What the unwind runs, and what it does not": it registers
// what it has not dropped yet, as a procedure's would.
@(private)
drop_thunk :: proc(e: ^Emitter, type: Type_Id) -> string {
	return memo_thunk(
		e, generated_name(e, fmt.aprintf("@loke.cdrop.%d", int(type_underlying(e.c, type)))), type,
		"void", "ptr %p",
		proc(e: ^Emitter, type: Type_Id) {
			emit_drop_steps(e, type, "%p")
			emit_unwind_pop(e)
			fmt.sbprintln(&e.b, "  ret void")
		},
		framed = true,
	)
}

// `drop(value)` runs the user hook, then drops fields in reverse declaration
// order (design.md "Lifecycle hooks and resource types").
@(private = "file")
emit_drop_steps :: proc(e: ^Emitter, type: Type_Id, address: string) {
	operations := emit_lifecycle(e, type)
	if operations.boxed {
		emit_box_drop(e, type, address)
		return
	}
	// The container helper leaves the inert zero, and dropping zero is a no-op.
	// design.md "What the unwind runs, and what it does not": the container
	// stays registered while the helper runs, which takes each element out
	// before its hook, so a panicking hook leaves the rest to the unwind.
	if operations.container {
		helper := type_is_map(e.c, type) ? "loke_rt_v1_map_drop" : "loke_rt_v1_dyn_drop"
		guard := Deferred{}
		if unwind_enabled(e) && operations.drop_may_panic {
			guard = begin_temporary_drop(e, type, address)
		}
		fmt.sbprintfln(&e.b, "  call void @%s(ptr %s, ptr %s)", helper, address, container_ops_global(e, type))
		finish_temporary_drop(e, guard)
		return
	}
	// Ending a local region releases every block it handed out.
	if operations.provider {
		control := load(e, "ptr", address)
		fmt.sbprintfln(&e.b, "  call void @loke_rt_v1_arena_drop(ptr %s)", control)
		store_scalar(e, "ptr", "null", address)
		return
	}
	if operations.intrinsic {
		value := load_place(e, type, address)
		owner := extract(e, STRING_TYPE, value, STRING_OWNER)
		fmt.sbprintfln(&e.b, "  call void @loke_rt_v1_string_release(i64 %s)", owner)
		return
	}
	info := underlying_info(e.c, type)
	if info != nil && info.kind == .Array {
		emit_drop_elements_reversed(e, info.element, address, fmt.aprintf("%d", info.count))
		return
	}
	if info != nil && info.kind == .Union {
		emit_union_drop(e, type, info, address)
		return
	}
	hook := operations.custom_drop
	address := address
	if hook != INVALID_SYMBOL {
		// The hook reads its receiver at the type's alignment, which a packed field
		// lacks (design.md "@(packed)"), so it and the parts drop from a copy.
		address = aligned_copy_if_needed(e, type, address)
	}
	guards := guard_record_parts(e, type, address, hook != INVALID_SYMBOL)
	emit_drop_hook(e, hook, address)
	for index := len(guards) - 1; index >= 0; index -= 1 {
		finish_temporary_drop(e, guards[index])
		emit_drop_record_part(e, type, address, index)
	}
}

@(private = "file")
emit_drop_hook :: proc(e: ^Emitter, hook: Symbol_Id, address: string) {
	if hook != INVALID_SYMBOL {
		fmt.sbprintfln(&e.b, "  call void %s(ptr %s)", callee_name(e, hook), address)
	}
}

// Drops the active variant's payload only, then leaves the union inert so a
// second drop is a no-op.
@(private = "file")
emit_union_drop :: proc(e: ^Emitter, type: Type_Id, info: ^Type_Info, address: string) {
	value := load_place(e, type, address)
	tag := emit_union_tag(e, type, value)
	done := new_label(e, "uniondrop.done")
	hits := variant_labels(e, info, "uniondrop.hit", .Managed)
	emit_union_switch(e, type, tag, hits, done)
	for variant, index in info.variants {
		if hits[index] == "" {
			continue
		}
		place_label(e, hits[index])
		emit_drop_place(e, variant, address)
		branch(e, done)
	}
	place_label(e, done)
	store(e, type, "zeroinitializer", address)
}

// Each managed variant clones its one payload and rebuilds the union; there is
// no partial result to unwind.
@(private = "file")
emit_union_try_clone_body :: proc(
	e: ^Emitter, subject: Type_Id, info: ^Type_Info, result: Type_Id, value_type: string,
	subject_value: string,
) {
	self := value_address(e, subject, subject_value)
	tag := emit_union_tag(e, subject, subject_value)
	copied := new_label(e, "unionclone.copied")
	hits := variant_labels(e, info, "unionclone.hit", .Managed)
	emit_union_switch(e, subject, tag, hits, copied)

	for variant, index in info.variants {
		if hits[index] == "" {
			continue
		}
		place_label(e, hits[index])
		source := gep_field(e, value_type, self, 0)
		cloned, failed, error := emit_part_clone(e, variant, source)
		if failed != "" {
			broke, ok := new_label(e, "unionclone.failed"), new_label(e, "unionclone.ok")
			branch_if(e, failed, broke, ok)
			place_label(e, broke)
			emit_ret_alloc_result(e, result, "true", error = error)
			place_label(e, ok)
		}
		emit_ret_alloc_result(e, result, "false", emit_union_value(e, subject, index, cloned))
	}

	// Every remaining tag holds a payload the representation already copies.
	place_label(e, copied)
	emit_ret_alloc_result(e, result, "false", subject_value)
}
