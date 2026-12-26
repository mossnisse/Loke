// Resolved calls, argument packing, and allocation builtins.
package lokec

import "core:fmt"

// ------------------------------------------------------------------- calls --

// design.md "Exchange": the replacement is fully evaluated before the
// destination is touched, and the old value is handed back, not dropped.
@(private = "file")
emit_exchange :: proc(e: ^Emitter, v: ^Expr_Call, as_type: Type_Id) -> string {
	address := emit_address(e, v.bound[0])
	replacement := emit_expr(e, v.bound[1])
	previous := load_place(e, as_type, address)
	store(e, as_type, replacement, address)
	return previous
}

// The allocator a call was given, or the default when it was omitted.
@(private)
emit_allocator_operand :: proc(e: ^Emitter, v: ^Expr_Call, index: int) -> string {
	if len(v.bound) > index {
		return emit_expr(e, v.bound[index])
	}
	return emit_default_allocator(e)
}

// `free_all`: one call through the provider's reset callback, which fails at
// run time for a provider with no region
// (design.md "Allocator regions and region provenance").
@(private = "file")
emit_region_reset :: proc(e: ^Emitter, v: ^Expr_Call) {
	handle := emit_expr(e, v.bound[0])
	fmt.sbprintfln(&e.b, "  call void @loke_rt_v1_reset(ptr %s)", handle)
}

@(private)
emit_call :: proc(e: ^Emitter, v: ^Expr_Call, as_type: Type_Id) -> string {
	if v.dispatch != nil {
		return emit_type_switch(e, v.dispatch, as_type)
	}
	if call_diverges(e.c, v) {
		return emit_diverging_call(e, v, as_type)
	}
	switch operation in v.operation {
	case Call_Enum_From_Int:
		return emit_enum_from_int(e, v, operation.type, as_type)
	case Call_Union_As:
		return emit_union_as(e, v, operation.index, as_type)
	case Call_Box_Unbox:
		return emit_box_unbox(e, v)
	case Call_Dyn_Slot:
		return emit_dyn_slot_call(e, v)
	case Call_Dyn_Conversion:
		return emit_dyn_value(e, v, as_type)
	case Call_Text_Conversion:
		return emit_text_conversion(e, v, as_type)
	case Call_Conversion:
		return emit_conversion(e, v, operation.clones, as_type)
	case Call_Reflect:
		return emit_descriptor_operation(e, v)
	case Call_Union_Construct:
		return emit_union_construct(e, v, operation, as_type)
	case Call_Text:
		return emit_text_operation(e, v, as_type)
	case Call_Procedure:
		return emit_direct_call(e, v)
	case Call_Builtin, Call_Atomic, Call_Allocation, Call_Simd_Reduce:
	case nil, Call_Compile_Time:
		backend_fail(e, "an unchecked or compile-time call reached emission")
		return "0"
	}
	note_lent_arguments(e, nil, v.bound)
	switch kind := call_builtin_kind(e, v); kind {
	case .Assert:
		cond := emit_expr(e, v.bound[0])
		fail, ok := new_label(e, "assert.failed"), new_label(e, "ok")
		branch_if(e, cond, ok, fail)
		place_label(e, fail)
		emit_formatted_panic(e, v, 1, "assertion failed")
		place_label(e, ok)
		return "0"
	case .Panic, .Allocation_Failed:
		backend_fail(e, "a diverging built-in bypassed emit_diverging_call")
		return "0"
	case .Default_Allocator:
		return emit_default_allocator(e)
	case .Box_New, .Try_Box, .Unsafe_New, .Unsafe_Try_New:
		return emit_box_new(e, v, as_type)
	case .Make, .Try_Make:
		return emit_make_container(e, v, as_type)
	case .Drop:
		emit_explicit_drop(e, v)
		return "0"
	case .Exchange:
		return emit_exchange(e, v, as_type)
	case .Unsafe_Raw_Data, .Unsafe_String_View, .Unsafe_C_String_View:
		return emit_unsafe_builtin(e, v, kind, as_type)
	case .Unsafe_Transmute:
		return emit_transmute(e, v, as_type)
	case .Math_Wrap:
		source := expr_base(v.bound[0]).type
		return emit_value_conversion(e, emit_expr(e, v.bound[0]), source, as_type, checked = false)
	case .Math_Fma_Available ..= .Math_Checked_Next_Power_Of_Two:
		return emit_math_builtin(e, v, kind, as_type)
	case .Unsafe_Take:
		return load_place(e, as_type, emit_address(e, v.bound[0]))
	case .Unsafe_Write:
		written := expr_base(v.bound[0]).type
		address := emit_address(e, v.bound[0])
		copies := emit_lifecycle(e, copied_type(v.bound[1], written)).managed && expression_is_borrowed_place(v.bound[1])
		value := emit_copied_expr(e, v.bound[1], written, copies)
		store(e, written, value, address)
		return "0"
	case .Unsafe_Storage:
		// The checker bound the borrow it stands for.
		return emit_expr(e, v.bound[0])
	case .Unsafe_Forget:
		// Skips the drop an owned temporary would get. A moved variable is only
		// killed, as `emit_move` kills it: nothing takes the value, so it is not read.
		if moved, is_move := v.bound[0].(^Expr_Move); is_move {
			if ident, named := moved.value.(^Expr_Ident); named {
				kill_place(e, ident.symbol)
				return "0"
			}
		}
		emit_expr(e, v.bound[0])
		return "0"
	case .Type_Info_Of:
		return emit_type_info_of(e, v)
	case .Fmt_Stdout_Writer, .Fmt_Stderr_Writer, .Fmt_Write_Bytes:
		return emit_fmt_builtin(e, v, kind)
	case .Strings_Allocate:
		return emit_strings_allocate(e, v, as_type)
	case .Atomic_Load, .Atomic_Store, .Atomic_Exchange, .Atomic_Compare_Exchange,
	     .Atomic_Add, .Atomic_Sub, .Atomic_And, .Atomic_Or, .Atomic_Xor, .Atomic_Fence:
		return emit_atomic_builtin(e, v, kind, as_type)
	case .Simd_Select:
		return emit_simd_select(e, v, as_type)
	case .Simd_Reduce:
		return emit_simd_reduce(e, v)
	case .Unsafe_Free:
		emit_free(e, v)
		return "0"
	case .Free_All:
		emit_region_reset(e, v)
		return "0"
	case .None, .Strings_View_Of_Valid, .Size_Of, .Align_Of, .Offset_Of, .Is_Copyable, .Is_Union,
	     .Static_Assert, .Build_Config, .Source_Location, .Caller_Location,
	     .Type_Of, .Typeid_Of, .Fields_Of, .Enum_Values_Of, .Variants_Of:
	}
	backend_fail(e, "a call with no run-time built-in reached emission")
	return "0"
}

// Compare at the argument's width; a member it cannot hold never matches.
@(private = "file")
emit_enum_from_int :: proc(e: ^Emitter, v: ^Expr_Call, enum_type, as_type: Type_Id) -> string {
	source := expr_base(v.bound[0]).type
	bits, signed := type_bits(e.c, source), type_signed(e.c, source)
	value := emit_expr(e, v.bound[0])
	present := "false"
	for member in underlying_info(e.c, enum_type).fields {
		sym := symbol_of(e.c, member)
		if !bi_fits(sym.const_value.integer, bits, signed) {
			continue
		}
		matches := emit_value(e, "icmp eq i%d %s, %s", bits, value, bi_text(e.c, sym.const_value.integer))
		present = combine_or(e, present, matches)
	}
	// A matching value fits both widths, so the resize is exact when it counts.
	value = resize_int(e, value, bits, type_bits(e.c, enum_type), signed)
	return emit_option_value(e, as_type, present, value)
}

// `field.pointer(value)` is the field's address, and so is the place
// `field.get(value)`, which its reader loads.
@(private = "file")
emit_descriptor_operation :: proc(e: ^Emitter, v: ^Expr_Call) -> string {
	checked := v.operation.(Call_Reflect)
	base := emit_expr(e, v.bound[0])
	owner := underlying_info(e.c, expr_base(v.bound[0]).type)
	field := symbol_of(e.c, checked.field)
	return element_address(e, owner.element, base, int(field.index))
}

// An operator, index, or slice call. A non-empty `left_place` is the address
// of an already-evaluated left operand, read in its turn, and `order` is the
// slots of `bound` in evaluation order where that is not their own.
@(private)
emit_operator_call :: proc(e: ^Emitter, symbol_id: Symbol_Id, bound: []Expr, left_place := "", order: []int = nil) -> string {
	symbol := symbol_of(e.c, symbol_id)
	if symbol == nil {
		return "0"
	}
	if symbol.delegated {
		return emit_delegated(e, symbol, bound, left_place, order)
	}
	info := type_of(e.c, symbol.proc_type)
	return emit_bound_call(e, symbol_id, callee_name(e, symbol_id), info, bound, receiver_place = left_place, order = order)
}

// A `distinct` newtype's forwarding overload.
@(private = "file")
emit_delegated :: proc(e: ^Emitter, symbol: ^Symbol, bound: []Expr, left_place: string, order: []int) -> string {
	if symbol.delegate_target != INVALID_SYMBOL {
		return emit_operator_call(e, symbol.delegate_target, bound, left_place, order)
	}
	op := operator_token(symbol.operator)
	underlying := symbol.delegate_underlying
	if len(bound) == 1 {
		return emit_unary_op(e, op, underlying, emit_expr(e, bound[0]))
	}
	operands: [2]string
	for step in 0 ..< 2 {
		index := step < len(order) ? order[step] : step
		if index == 0 && left_place != "" {
			operands[0] = load_place(e, underlying, left_place)
		} else {
			operands[index] = emit_borrowed_operand(e, bound[index])
		}
	}
	lhs, rhs := operands[0], operands[1]
	if type_is_simd(e.c, underlying) {
		return emit_simd_binary_values(e, op, underlying, lhs, rhs)
	}
	if op == .Plus && type_is_utf8_text(e.c, underlying) {
		return emit_text_concat_values(e, underlying, lhs, rhs)
	}
	return emit_binary_op(e, op, underlying, underlying, lhs, rhs)
}

@(private)
call_builtin_kind :: proc(e: ^Emitter, v: ^Expr_Call) -> Builtin_Kind {
	#partial switch _ in v.operation {
	case Call_Builtin, Call_Atomic, Call_Allocation, Call_Simd_Reduce:
		sym := symbol_of(e.c, v.resolution.symbol)
		return sym != nil && sym.kind == .Builtin ? sym.builtin : Builtin_Kind.None
	case:
		return .None
	}
}

// design.md "Allocation failure": the `try_` form returns the failure as a
// `Result`; the plain form applies the allocator's policy, which does not
// return, and produces the value.
@(private)
emit_alloc_outcome :: proc(e: ^Emitter, v: ^Expr_Call, as_type: Type_Id, failed, value, allocator: string) -> string {
	if v.operation.(Call_Allocation).fallible {
		return emit_alloc_result(e, as_type, failed, value)
	}
	alloc_failed_if(e, failed, allocator, "alloc.failed")
	return value
}

// `make(T, counts..., allocator)` receives checker-bound operands in order.
@(private = "file")
emit_make_container :: proc(e: ^Emitter, v: ^Expr_Call, as_type: Type_Id) -> string {
	checked := v.operation.(Call_Allocation)
	is_map := type_is_map(e.c, checked.type)
	counts := is_map ? 1 : 2
	values := make([]string, counts)
	for index in 0 ..< counts {
		values[index] = v.bound[index] == nil ? "" : emit_expr(e, v.bound[index])
	}
	allocator := v.bound[counts] == nil ? emit_default_allocator(e) : emit_expr(e, v.bound[counts])

	header := alloca(e, CONTAINER_TYPE)
	store(e, checked.type, "zeroinitializer", header)
	provider := gep_field(e, CONTAINER_TYPE, header, CONTAINER_ALLOC)
	store_scalar(e, "ptr", allocator, provider)

	// design.md "Allocators": a bad length or capacity is an ordinary program
	// fault rather than an allocation failure. `cap` defaults to `len`.
	length := values[0] == "" ? "0" : values[0]
	capacity := length
	negative := emit_value(e, "icmp slt i64 %s, 0", length)
	panic_if(e, negative, "make.negative_len", is_map ? "a container's capacity cannot be negative" : "a container's length cannot be negative")
	if !is_map && values[1] != "" {
		capacity = values[1]
		negative = emit_value(e, "icmp slt i64 %s, 0", capacity)
		panic_if(e, negative, "make.negative_cap", "a container's capacity cannot be negative")
		bad := emit_value(e, "icmp sgt i64 %s, %s", length, capacity)
		panic_if(e, bad, "make.len_gt_cap", "a container's length cannot exceed its capacity")
	}

	helper := is_map ? "loke_rt_v1_map_reserve" : "loke_rt_v1_dyn_reserve"
	status := emit_value(e, "call i32 @%s(ptr %s, ptr %s, i64 %s)", helper, header, container_ops_global(e, checked.type), capacity)
	failed := icmp_zero(e, "i32", status)
	fill_label, done_label := new_label(e, "make.fill"), new_label(e, "make.done")
	branch_if(e, failed, done_label, fill_label)

	// Dynamic-array zero values are all-zero bits.
	place_label(e, fill_label)
	if !is_map {
		element := container_element(e.c, checked.type)
		data := load(e, "ptr", header)
		bytes := emit_value(e, "mul i64 %s, %d", length, type_size(e.c, element))
		fmt.sbprintfln(&e.b, "  call void @llvm.memset.p0.i64(ptr %s, i8 0, i64 %s, i1 false)", data, bytes)
		count_slot := gep_field(e, CONTAINER_TYPE, header, CONTAINER_LEN)
		store_scalar(e, "i64", length, count_slot)
	}
	place_label(e, done_label)

	built := load(e, CONTAINER_TYPE, header)
	return emit_alloc_outcome(e, v, as_type, failed, built, allocator)
}

// `unsafe.free`: releases an allocation sized by the pointer's element type.
@(private = "file")
emit_free :: proc(e: ^Emitter, v: ^Expr_Call) {
	pointer := emit_expr(e, v.bound[0])
	allocator := emit_allocator_operand(e, v, 1)
	info := underlying_info(e.c, expr_base(v.bound[0]).type)
	if info == nil || (info.kind != .Pointer && info.kind != .C_Pointer) {
		backend_fail(e, "`unsafe.free` did not receive an allocation pointer")
		return
	}
	emit_rt_free(e, allocator, pointer, type_size(e.c, info.element), type_align(e.c, info.element))
}

// design.md "Diverging procedures": the call never returns. In a value position
// the code after it still needs a block and an operand, neither ever reached.
@(private = "file")
emit_diverging_call :: proc(e: ^Emitter, v: ^Expr_Call, as_type: Type_Id) -> string {
	if is_builtin_call(e.c, v, .Panic) {
		emit_formatted_panic(e, v, 0, "explicit panic")
	} else if is_builtin_call(e.c, v, .Allocation_Failed) {
		// The error's size goes back into the runtime's note, so the report names
		// the refused request, and the allocator's policy decides.
		error := emit_expr(e, v.bound[0])
		allocator := emit_expr(e, v.bound[1])
		emit_restore_refusal(e, allocator, error)
		emit_alloc_failed(e, allocator)
	} else {
		emit_direct_call(e, v)
		emit_unreachable(e)
	}
	if as_type == INVALID_TYPE || as_type == TYPE_VOID {
		return "0"
	}
	place_label(e, new_label(e, "unreachable"))
	return "undef"
}

@(private = "file")
emit_direct_call :: proc(e: ^Emitter, v: ^Expr_Call) -> string {
	callee_type := underlying_info(e.c, expr_base(v.callee).type)
	symbol := symbol_of(e.c, v.resolution.symbol)

	callee := ""
	if symbol != nil && symbol.kind == .Proc {
		callee = callee_name(e, v.resolution.symbol)
	} else {
		callee = emit_expr(e, v.callee)
	}

	return emit_bound_call(e, v.resolution.symbol, callee, callee_type, v.bound, v)
}

// A variadic pack is a read-only slice over compiler-owned stack storage, or, for
// a large `..^T` pack, a block its `cleanup` releases.
@(private = "file")
Variadic_Pack :: struct {
	value:   string,
	cleanup: Deferred,
	// Set when a `try_` form's copy may be refused: an `i1` slot holding
	// whether one was, and the `Allocator_Error` slot holding why.
	refused: string,
	error:   string,
}

// design.md "Variadic parameters": the most a pack sized at run time may hold on
// the stack. A `..^T` pack goes to the heap above it (`emit_lent_pack_storage`),
// and any other panics.
PACK_STACK_BYTES :: 256 * 1024

@(private = "file")
checked_variadic_total :: proc(e: ^Emitter, total, added: string) -> string {
	negative := emit_value(e, "icmp slt i64 %s, 0", added)
	panic_if(e, negative, "variadic.length", "invalid variadic spread length")
	sum := emit_value(e, "add i64 %s, %s", total, added)
	overflow := emit_value(e, "icmp ult i64 %s, %s", sum, total)
	panic_if(e, overflow, "variadic.size", "variadic argument pack is too large")
	return sum
}

// A lending pack holds a borrowed place or a spread's elements without cloning
// them, and its flags mark only the elements it owns; the callee clones the rest.
// A pack a container consumes copies through that container's `provider`, and
// for a `try_` form (`fallible`) a refused copy leaves its element unowned and
// is reported in the pack instead of applying the allocator's policy.
@(private = "file")
emit_variadic_pack :: proc(
	e: ^Emitter, v: ^Expr_Call, pack_type: Type_Id, lend := false, provider := "", fallible := false,
) -> Variadic_Pack {
	if v.variadic_forwards {
		return Variadic_Pack{value = emit_expr(e, v.bound[v.variadic_slot])}
	}
	if len(v.variadic_pack) == 0 {
		return Variadic_Pack{value = "zeroinitializer"}
	}
	element := slice_element(e.c, pack_type)
	operands := emit_pack_operands(e, v, element, lend, provider, fallible)
	buffer, cleanup := operands.staging, operands.cleanup
	if len(operands.spread_len) == 0 {
		// Staging already has the pack's shape, so it is the pack.
		release_held(e, cleanup)
	} else {
		buffer, cleanup = emit_spread_pack(e, v, pack_type, operands, lend)
		unwind_clear(e, operands.cleanup.slot)
		release_held(e, operands.cleanup)
	}
	return Variadic_Pack{
		value = emit_slice_value(e, pack_type, buffer, operands.total), cleanup = cleanup,
		refused = operands.refused, error = operands.error,
	}
}

// A pack's operands, evaluated in their written order.
@(private = "file")
Pack_Operands :: struct {
	// The static elements. A managed pack's `cleanup` flags those it owns, and
	// protects them while later operands are evaluated.
	staging: string,
	cleanup: Deferred,
	// Whether the pack owns each static element: a constant, or a refusable
	// copy's outcome.
	owns:    []string,
	spread_data, spread_len: []string,
	total:   string,
	refused: string,
	error:   string,
}

@(private = "file")
emit_pack_operands :: proc(
	e: ^Emitter, v: ^Expr_Call, element: Type_Id, lend: bool, provider: string, fallible: bool,
) -> Pack_Operands {
	element_llvm := llvm_type(e, element)
	managed := emit_lifecycle(e, element).managed
	static_count, spread_count := pack_operand_counts(v)
	out := Pack_Operands {
		owns        = make([]string, static_count),
		spread_data = make([]string, spread_count),
		spread_len  = make([]string, spread_count),
		total       = fmt.aprintf("%d", static_count),
	}
	if static_count > 0 {
		// The call ends with its full expression, so a later one reuses a large pack's.
		out.staging = temporary_storage(
			e, fmt.aprintf("[%d x %s]", static_count, stored_llvm(element_llvm)), u64(static_count) * type_size(e.c, element),
		)
	}
	if managed && static_count > 0 {
		flags, count := alloca(e, fmt.aprintf("[%d x i8]", static_count)), alloca(e, "i64")
		fmt.sbprintfln(&e.b, "  call void @llvm.memset.p0.i64(ptr %s, i8 0, i64 %d, i1 false)", flags, static_count)
		fmt.sbprintfln(&e.b, "  store i64 %d, ptr %s", static_count, count)
		out.cleanup = register_array_cleanup(e, element, out.staging, flags, count)
		// An exit from a later operand drops the elements staged so far.
		append(&e.held, out.cleanup)
	}
	next_element, next_spread := 0, 0
	for operand in v.variadic_pack {
		expr := operand.value
		if operand.spread {
			spread := emit_expr(e, expr)
			storage := llvm_type(e, expr_base(expr).type)
			out.spread_data[next_spread], out.spread_len[next_spread] = ptr_len_parts(e, storage, spread)
			out.total = checked_variadic_total(e, out.total, out.spread_len[next_spread])
			next_spread += 1
			continue
		}
		// Temporaries transfer into staging; borrowed owners are cloned, or lent.
		borrowed := managed && expression_is_borrowed_place(expr)
		out.owns[next_element] = borrowed && lend ? "false" : "true"
		copies := borrowed && !lend
		value := ""
		if from := copied_type(expr, element); copies && fallible && from != element && emit_lifecycle(e, from).clone_fallible {
			if out.refused == "" {
				out.refused, out.error = alloca(e, "i1"), alloca(e, llvm_type(e, TYPE_ALLOCATOR_ERROR))
				store_scalar(e, "i1", "false", out.refused)
			}
			value, out.owns[next_element] = emit_refusable_pack_copy(e, expr, from, element, provider, out.refused, out.error)
		} else {
			value = emit_copied_expr(e, expr, element, copies, provider)
		}
		position := fmt.aprintf("%d", next_element)
		store(e, element, value, gep_at(e, element_llvm, out.staging, position))
		if managed {
			store_scalar(e, "i1", out.owns[next_element], gep_at(e, "i1", out.cleanup.array_flags, position))
		}
		next_element += 1
	}
	return out
}

// The pack of a call with a spread, which only now knows its length: every
// operand in written order, in storage for exactly that many elements.
@(private = "file")
emit_spread_pack :: proc(
	e: ^Emitter, v: ^Expr_Call, pack_type: Type_Id, operands: Pack_Operands, lend: bool,
) -> (buffer: string, cleanup: Deferred) {
	element := slice_element(e.c, pack_type)
	element_llvm := llvm_type(e, element)
	managed := emit_lifecycle(e, element).managed
	size := type_size(e.c, element)
	// Each managed element has a flag beside it, so one of no size is not free.
	limit := size == 0 && !managed ? u64(max(i64)) : PACK_STACK_BYTES / max(size, 1)
	too_large := emit_value(e, "icmp ugt i64 %s, %d", operands.total, limit)
	if _, lends := variadic_lent_pointee(e.c, element); lends {
		buffer, cleanup = emit_lent_pack_storage(e, element, operands.total, too_large)
	} else {
		panic_if(e, too_large, "variadic.size", "variadic argument pack is too large")
		save_stack_for_expression(e)
		buffer = temp(e)
		alloca_count(e, buffer, element_llvm, operands.total)
	}
	flags := ""
	if managed {
		flags = temp(e)
		alloca_count(e, flags, "i1", operands.total)
		fmt.sbprintfln(&e.b, "  call void @llvm.memset.p0.i64(ptr %s, i8 0, i64 %s, i1 false)", flags, operands.total)
		count := alloca(e, "i64")
		store_scalar(e, "i64", operands.total, count)
		cleanup = register_array_cleanup(e, element, buffer, flags, count)
	}

	// The walk is unrolled, so each operand's position is an SSA value.
	position := "0"
	next_element, next_spread := 0, 0
	for operand in v.variadic_pack {
		advance := "1"
		if operand.spread {
			data := operands.spread_data[next_spread]
			advance = operands.spread_len[next_spread]
			next_spread += 1
			if lent, lends := checked_spread_lends(e.c, expr_base(operand.value).type, pack_type); lends {
				emit_pack_lend_spread(e, lent, element, data, advance, buffer, position)
			} else if lend || !managed {
				// Bitwise, with any flags left clear.
				bytes := emit_value(e, "mul i64 %s, %d", advance, size)
				fmt.sbprintfln(
					&e.b, "  call void @llvm.memcpy.p0.p0.i64(ptr %s, ptr %s, i64 %s, i1 false)",
					gep_at(e, element_llvm, buffer, position), data, bytes,
				)
			} else {
				emit_pack_clone_spread(e, element, data, advance, buffer, flags, position)
			}
		} else {
			staged := fmt.aprintf("%d", next_element)
			loaded := load_place(e, element, gep_at(e, element_llvm, operands.staging, staged))
			store(e, element, loaded, gep_at(e, element_llvm, buffer, position))
			if managed {
				store_scalar(e, "i1", operands.owns[next_element], gep_at(e, "i1", flags, position))
				store_scalar(e, "i1", "false", gep_at(e, "i1", operands.cleanup.array_flags, staged))
			}
			next_element += 1
		}
		position = emit_value(e, "add i64 %s, %s", position, advance)
	}
	return buffer, cleanup
}

// design.md "Variadic parameters": a `..^T` pack too `large` for the stack is
// allocated from the default provider, which the call releases when it returns,
// so a spread it lends has no limit.
@(private = "file")
emit_lent_pack_storage :: proc(e: ^Emitter, element: Type_Id, total, large: string) -> (buffer: string, release: Deferred) {
	size := type_size(e.c, element)
	record := alloca(e, PACK_RELEASE_TYPE)
	storage := alloca(e, "ptr")
	heap, stack, ready := new_label(e, "vararg.heap"), new_label(e, "vararg.stack"), new_label(e, "vararg.ready")
	branch_if(e, large, heap, stack)

	place_label(e, heap)
	too_large := emit_value(e, "icmp ugt i64 %s, %d", total, u64(max(i64)) / size)
	panic_if(e, too_large, "variadic.size", "variadic argument pack is too large")
	bytes := emit_value(e, "mul i64 %s, %d", total, size)
	allocator := emit_default_allocator(e)
	block, failed := emit_rt_alloc_sized(e, allocator, bytes, type_align(e.c, element))
	alloc_failed_if(e, failed, allocator, "vararg.no_pack")
	store_scalar(e, "ptr", allocator, gep_field(e, PACK_RELEASE_TYPE, record, 0))
	store_scalar(e, "i64", bytes, gep_field(e, PACK_RELEASE_TYPE, record, 2))
	store_scalar(e, "ptr", block, gep_field(e, PACK_RELEASE_TYPE, record, 1))
	store_scalar(e, "ptr", block, storage)
	branch(e, ready)

	place_label(e, stack)
	save_stack_for_expression(e)
	on_stack := temp(e)
	alloca_count(e, on_stack, llvm_type(e, element), total)
	store_scalar(e, "ptr", "null", gep_field(e, PACK_RELEASE_TYPE, record, 1))
	store_scalar(e, "ptr", on_stack, storage)
	branch(e, ready)

	place_label(e, ready)
	return load(e, "ptr", storage), begin_pack_release(e, element, record)
}

// design.md "Variadic parameters": a `..^T` pack lends each element of a spread of
// `T`s, from `start`.
@(private = "file")
emit_pack_lend_spread :: proc(e: ^Emitter, lent, element: Type_Id, data, length, buffer, start: string) {
	loop := open_counted_loop(e, new_counter(e), "vararg.lend", length, "ult")
	position := emit_value(e, "add i64 %s, %s", start, loop.index)
	store(e, element, gep_at(e, llvm_type(e, lent), data, loop.index), gep_at(e, llvm_type(e, element), buffer, position))
	close_counted_loop(e, loop)
}

// Clones a spread's elements into the pack from `start`, flagging each as it is
// made, so a clone that panics drops only those already there.
@(private = "file")
emit_pack_clone_spread :: proc(e: ^Emitter, element: Type_Id, data, length, buffer, flags, start: string) {
	element_llvm := llvm_type(e, element)
	loop := open_counted_loop(e, new_counter(e), "vararg.copy", length, "ult")
	cloned := emit_clone_value(e, element, load_place(e, element, gep_at(e, element_llvm, data, loop.index)))
	position := emit_value(e, "add i64 %s, %s", start, loop.index)
	store(e, element, cloned, gep_at(e, element_llvm, buffer, position))
	store_scalar(e, "i1", "true", gep_at(e, "i1", flags, position))
	close_counted_loop(e, loop)
}

// design.md "Widening by label" and "Container insertion": a `try_append` copies
// a widened place at its own type, and a refused copy leaves an unowned zero in
// the pack and records the error, so the call can drop the pack and return it.
// Returns the element and whether the pack owns it.
@(private = "file")
emit_refusable_pack_copy :: proc(
	e: ^Emitter, expr: Expr, from, element: Type_Id, provider, refused, error_slot: string,
) -> (value: string, owned: string) {
	source := emit_expr_at(e, expr, from)
	cloned, failed, error := emit_clone_call(e, emit_lifecycle(e, from).try_clone, from, source, provider)
	slot := temporary_slot(e, element)
	refused_label, copied_label := new_label(e, "vararg.refused"), new_label(e, "vararg.copied")
	done := new_label(e, "vararg.done")
	branch_if(e, failed, refused_label, copied_label)
	place_label(e, refused_label)
	store_scalar(e, "i1", "true", refused)
	store(e, TYPE_ALLOCATOR_ERROR, error, error_slot)
	store(e, element, "zeroinitializer", slot)
	branch(e, done)
	place_label(e, copied_label)
	store(e, element, emit_union_widen(e, cloned, from, element), slot)
	place_label(e, done)
	owned = not_i1(e, failed)
	return load_temporary(e, element, slot), owned
}

// The container insertion slot whose element the callee consumes, or -1.
// design.md "Container insertion": a move-only element is always handed over,
// and so is an owned one of any type, through the member's consuming body.
@(private = "file")
consumed_element_slot :: proc(e: ^Emitter, symbol: ^Symbol, call_node: ^Expr_Call) -> (slot: int, consuming_body: bool) {
	if symbol == nil || len(symbol.params) == 0 {
		return -1, false
	}
	slot = symbol.container_op == .Append ? 1 : container_inserted_slot(symbol.container_op)
	if slot < 0 {
		return -1, false
	}
	lifecycle := emit_lifecycle(e, container_element(e.c, symbol.params[0]))
	// A move-only element is handed over by every form; a failed `try_` form
	// drops it.
	if lifecycle.clone_disabled {
		return slot, false
	}
	// A copyable element goes to a `try_` form by copy, so a failure leaves the
	// argument with the caller. A built pack still goes to the lending body,
	// which copies each element itself and so reports a failed copy; the caller
	// keeps and drops the pack.
	if container_member_is_fallible(e.c, symbol) {
		if symbol.container_op != .Append || !lifecycle.managed || call_node == nil ||
		   !call_node.is_variadic || call_node.variadic_forwards {
			return -1, false
		}
		return -1, true
	}
	if !lifecycle.managed || call_node == nil || slot >= len(call_node.bound) {
		return -1, false
	}
	// A built pack owns every element, since a borrowed place or a spread is
	// cloned into it; a lone forwarded spread only lends the caller's slice.
	owned := symbol.container_op == .Append \
		? call_node.is_variadic && !call_node.variadic_forwards \
		: !expression_is_borrowed_place(call_node.bound[slot])
	if !owned {
		return -1, false
	}
	return slot, true
}

// The body of the insertion member `symbol_id` that takes its element owned, a
// second one beside the cloning body, written once this names it.
consuming_op_name :: proc(e: ^Emitter, symbol_id: Symbol_Id) -> string {
	demand_consuming_body(e, symbol_id)
	return fmt.aprintf("%s.consume", e.names[symbol_id])
}

// Binds what the default `argument` reads of the parameters to its left, whose operands
// are evaluated (`Default_Parameter`), to storage of its own. A written argument reads
// none. `places` holds the storage of a by-value operand that has some of its own, which
// outlives this call: what a default borrows of it may be returned, or kept by a task.
// Every operand of a `spawned` call has some, a plain value's being the task's copy.
@(private)
bind_default_parameters :: proc(e: ^Emitter, argument: Expr, callee_type: ^Type_Info, operands, places: []string, spawned := false) {
	if argument == nil {
		return
	}
	for read in e.c.default_parameters[expr_base(argument)] {
		type, mode := callee_type.parameters[read.index], param_mode_at(callee_type, read.index)
		operand, place := operands[read.index], places[read.index]
		if !read.pointed && mode != .Borrow {
			// Never a slot another expression shares: the copy lasts as a local declared
			// at the call would.
			e.names[read.symbol] = spawned ? place : spill(e, type, operand)
			continue
		}
		if spawned || !param_mode_is_pointer(mode) {
			operand = place != "" ? place : value_address(e, type, operand)
		}
		e.names[read.symbol] = spill(e, symbol_of(e.c, read.symbol).type, operand)
	}
}

// Whether the default of an argument after `index` borrows what is bound there.
@(private = "file")
default_borrows_argument :: proc(e: ^Emitter, bound: []Expr, index: int) -> bool {
	for later in bound[index + 1:] {
		if later == nil { continue }
		for read in e.c.default_parameters[expr_base(later)] {
			if read.index == index && read.pointed { return true }
		}
	}
	return false
}

// A call's bound operands, and what the caller still owes once it is made.
@(private = "file")
Bound_Operands :: struct {
	operands:          []string,
	owned_flags:       string,
	pack_cleanup:      Deferred,
	argument_cleanups: [dynamic]Deferred,
	inserted:          Insertion_Copy,
	refused_pack:      Variadic_Pack,
}

// Binds operands in evaluation order: `order`'s slots, or left to right
// without one. The first operand is `receiver`, already evaluated, or what
// `receiver_place` holds, read in its turn. `consumed` and `consuming_body` are
// `consumed_element_slot`'s answer.
@(private = "file")
emit_call_operands :: proc(
	e: ^Emitter, symbol: ^Symbol, callee_type: ^Type_Info, bound: []Expr, call_node: ^Expr_Call, order: []int,
	receiver, receiver_place: string, consumed: int, consuming_body: bool,
) -> Bound_Operands {
	out := Bound_Operands{operands = make([]string, len(bound)), }
	operands := out.operands
	places := make([]string, len(bound))
	defer delete(places)
	pack := -1
	if call_node != nil && call_node.is_variadic {
		pack = call_node.variadic_slot
	}
	handoff_cleanups := make([dynamic]Deferred)
	defer delete(handoff_cleanups)
	result_borrows := callee_type.result != INVALID_TYPE && type_carries_borrow(e.c, callee_type.result).any
	for step in 0 ..< len(bound) {
		index := step < len(order) ? order[step] : step
		argument := bound[index]
		bind_default_parameters(e, argument, callee_type, operands, places)
		if index == 0 && receiver_place != "" {
			places[0] = receiver_place
			pointer := param_mode_is_pointer(param_mode_at(callee_type, 0))
			operands[0] = pointer ? receiver_place : load_place(e, callee_type.parameters[0], receiver_place)
			continue
		}
		if index == 0 && receiver != "" {
			operands[0] = receiver
			continue
		}
		if index == pack {
			// A consuming `append` clones what the pack lends, so a failed clone is its
			// to report.
			lends := consuming_body && symbol.container_op == .Append
			provider, fallible := "", false
			if consumed == pack && symbol.container_op == .Append && operands[0] != "" {
				provider = load(e, "ptr", gep_field(e, CONTAINER_TYPE, operands[0], CONTAINER_ALLOC))
				fallible = container_member_is_fallible(e.c, symbol)
			}
			packed := emit_variadic_pack(
				e, call_node, callee_type.parameters[index], lend = lends, provider = provider, fallible = fallible,
			)
			if packed.refused != "" {
				out.refused_pack = packed
			}
			if lends {
				// Nothing owned crosses into a `try_` form: it copies every element.
				out.owned_flags = consumed == pack && packed.cleanup.kind == .Array ? packed.cleanup.array_flags : "null"
			}
			operands[index] = packed.value
			out.pack_cleanup = packed.cleanup
			continue
		}
		mode := param_mode_at(callee_type, index)
		if index == 0 && param_mode_is_pointer(mode) && symbol != nil && .Lends_Receiver in CONTAINER_OP_EFFECTS[symbol.container_op] {
			// standard-library.md "Splitting a mutable slice": the receiver is evaluated
			// before the index, which may rebind it, and the reborrow is taken of
			// that value, so the callee reads a snapshot rather than the place.
			operands[0] = temporary_slot(e, callee_type.parameters[0])
			store(e, callee_type.parameters[0], emit_expr(e, argument), operands[0])
		} else if param_mode_is_pointer(mode) {
			operands[index] = emit_address(e, argument)
			if _, composite := argument.(^Expr_Composite); mode == .Borrow && composite {
				// A directly borrowed composite belongs to the complete expression.
				hold_addressed_temporary(e, argument, callee_type.parameters[index], operands[index])
			}
		} else if index == consumed && expression_is_borrowed_place(argument) && index < len(callee_type.parameters) {
			out.inserted = emit_insertion_copy(e, argument, callee_type.parameters[index], operands[0], container_member_is_fallible(e.c, symbol))
			operands[index] = out.inserted.value
		} else if mode == .Value && expression_is_borrowed_place(argument) && !expression_converts_storage(argument) &&
		   default_borrows_argument(e, bound, index) {
			places[index] = emit_address(e, argument)
			operands[index] = load_place(e, callee_type.parameters[index], places[index])
		} else {
			operands[index] = emit_expr(e, argument)
		}
		// The caller cleans temporaries passed through non-owning value parameters.
		if mode == .Move && index < len(callee_type.parameters) {
			// Keep a move handoff live until the call begins.
			parameter := callee_type.parameters[index]
			entry := hold_temporary_value(e, parameter, operands[index])
			if entry.place != "" { append(&handoff_cleanups, entry) }
			// The callee binds a large one where it arrives (`bind_parameters`), so
			// it is passed storage nothing else names: the handoff's, or a copy.
			if is_large_value(e, parameter) {
				operands[index] = entry.place != "" ? entry.place : load_place(e, parameter, operands[index])
			}
		} else if mode == .Value && index < len(callee_type.parameters) && index != consumed &&
		   !expression_is_borrowed_place(argument) {
			parameter := callee_type.parameters[index]
			if !result_borrows {
				entry := hold_temporary_value(e, parameter, operands[index])
				if entry.place != "" { append(&out.argument_cleanups, entry) }
			} else if emit_lifecycle(e, parameter).managed {
				// The result may borrow the argument, as `arena.allocator()` borrows
				// its provider, so the temporary lives through the complete
				// expression (design.md "Temporaries and procedure boundaries").
				held := spill(e, parameter, operands[index])
				register_temporary_place(e, parameter, held)
				places[index] = held
			}
		}
	}

	// A consumed pack transfers to the callee.
	if consumed >= 0 && consumed == pack && out.pack_cleanup.kind == .Array {
		unwind_clear(e, out.pack_cleanup.slot)
		out.pack_cleanup = Deferred{}
	}
	// Ownership now crosses the call boundary.
	for entry in handoff_cleanups {
		finish_temporary_drop(e, entry)
	}
	return out
}

// A `try_` form whose copy was refused returns that failure, and the call is not
// made; a refused pack first drops what it owns. With a copy that may be refused,
// returns the label both paths join at and the slot that holds the result there.
@(private = "file")
emit_refusal_branch :: proc(
	e: ^Emitter, call: ^Bound_Operands, callee_type: ^Type_Info, sret_slot: string,
) -> (joined, joined_slot: string) {
	failed, error := call.inserted.failed, call.inserted.error
	if call.refused_pack.refused != "" {
		failed = load(e, "i1", call.refused_pack.refused)
		error = load(e, llvm_type(e, TYPE_ALLOCATOR_ERROR), call.refused_pack.error)
	}
	if failed == "" {
		return "", ""
	}
	refused, attempted := new_label(e, "insert.refused"), new_label(e, "insert.copied")
	joined = new_label(e, "insert.joined")
	joined_slot = sret_slot != "" ? sret_slot : temporary_slot(e, callee_type.result)
	branch_if(e, failed, refused, attempted)
	place_label(e, refused)
	if cleanup := call.refused_pack.cleanup; cleanup.kind == .Array {
		emit_drop_staged_array(e, cleanup)
	}
	store(e, callee_type.result, emit_alloc_result(e, callee_type.result, "true", error = error), joined_slot)
	branch(e, joined)
	place_label(e, attempted)
	return joined, joined_slot
}

// The call instruction, which returns its result operand, `sret_slot` if it has
// one, or nothing.
@(private = "file")
emit_call_instruction :: proc(
	e: ^Emitter, callee: string, callee_type: ^Type_Info, call: ^Bound_Operands, consumed: int, sret_slot, receiver_type: string,
) -> string {
	operands := call.operands
	if call.inserted.from != INVALID_TYPE {
		operands[consumed] = emit_union_widen(e, operands[consumed], call.inserted.from, callee_type.parameters[consumed])
	}
	// A large argument is passed as the address of storage only the callee reads: a
	// copy, or a constant's global, unless the callee takes the value over.
	for &operand, index in operands {
		addressed := operand[0] == '%' || operand[0] == '@' && index != consumed
		parameter := callee_type.parameters[index]
		if param_mode_is_pointer(param_mode_at(callee_type, index)) || index == 0 && receiver_type != "" {
			continue
		}
		if !is_large_value(e, parameter) {
			operand = passed_operand(e, parameter, operand)
		} else if !addressed {
			spill := temporary_slot(e, parameter)
			store(e, parameter, operand, spill)
			operand = spill
		}
	}
	out := sret_slot
	if sret_slot != "" {
		fmt.sbprintf(&e.b, "  call void %s(ptr %s%s", callee, sret_slot, len(operands) > 0 ? ", " : "")
	} else if callee_type.result != INVALID_TYPE {
		out = temp(e)
		fmt.sbprintf(&e.b, "  %s = call %s %s(", out, llvm_result_type(e, callee_type.result, callee_type.result_inout), callee)
	} else {
		fmt.sbprintf(&e.b, "  call void %s(", callee)
	}
	for operand, index in operands {
		if index > 0 {
			fmt.sbprint(&e.b, ", ")
		}
		mode := param_mode_at(callee_type, index)
		type := param_llvm(e, callee_type.parameters[index], mode)
		if index == 0 && receiver_type != "" {
			type = receiver_type
		}
		fmt.sbprintf(&e.b, "%s %s", type, operand)
	}
	if call.owned_flags != "" {
		fmt.sbprintf(&e.b, ", ptr %s", call.owned_flags)
	}
	fmt.sbprintln(&e.b, ")")
	return out
}

// Drops the pack and the temporary arguments, the result held meanwhile.
@(private = "file")
emit_after_call :: proc(e: ^Emitter, call: ^Bound_Operands, callee_type: ^Type_Info, result: string) {
	pack := call.pack_cleanup
	guard := Deferred{}
	if callee_type.result != INVALID_TYPE && !callee_type.result_inout &&
	   (pack.kind == .Array || len(call.argument_cleanups) > 0) {
		guard = hold_temporary_value(e, callee_type.result, result)
	}
	#partial switch pack.kind {
	case .Array:
		emit_drop_staged_array(e, pack)
		unwind_clear(e, pack.slot)
	case .Pack_Release:
		emit_pack_release(e, pack.type, pack.place)
		unwind_clear(e, pack.slot)
	}
	#reverse for entry in call.argument_cleanups {
		drop_temporary_value(e, entry)
	}
	if guard.place != "" { finish_temporary_drop(e, guard) }
}

// Binds operands left to right and emits one call. A non-empty `receiver` is
// slot 0's already-evaluated operand, typed `receiver_type` when that is set.
// Returns the result operand, or "0" for none.
@(private)
emit_bound_call :: proc(
	e: ^Emitter,
	symbol_id: Symbol_Id,
	callee: string,
	callee_type: ^Type_Info,
	bound: []Expr,
	call_node: ^Expr_Call = nil,
	receiver := "",
	receiver_type := "",
	order: []int = nil,
	receiver_place := "",
) -> string {
	if callee_type == nil {
		return "0"
	}
	symbol := symbol_of(e.c, symbol_id)
	callee := callee
	e.call_slot = ""
	if receiver_type == "ptr" {
		e.lent_to_calls += 1 // an erased receiver is the address of the value it views
	} else {
		note_lent_arguments(e, callee_type, bound)
	}
	consumed, consuming_body := consumed_element_slot(e, symbol, call_node)
	if consuming_body {
		callee = consuming_op_name(e, symbol_id)
	}
	order := call_node != nil ? call_node.bound_order : order
	call := emit_call_operands(e, symbol, callee_type, bound, call_node, order, receiver, receiver_place, consumed, consuming_body)
	defer delete(call.argument_cleanups)

	if convention_is_foreign(callee_type.convention) {
		// A `@(by_ptr)` parameter may lend a managed temporary.
		result := emit_foreign_call(e, callee, callee_type, call.operands, symbol, bound)
		emit_after_call(e, &call, callee_type, result)
		return result
	}

	sret := returns_sret(e, callee_type.result, callee_type.result_inout)
	sret_slot := sret ? temporary_slot(e, callee_type.result) : ""
	joined, joined_slot := emit_refusal_branch(e, &call, callee_type, sret_slot)
	result := emit_call_instruction(e, callee, callee_type, &call, consumed, sret_slot, receiver_type)
	result_place := sret_slot
	if joined != "" {
		if !sret {
			store(e, callee_type.result, result, joined_slot)
		}
		place_label(e, joined)
		result_place = joined_slot
	}
	if result_place != "" {
		result = load_temporary(e, callee_type.result, result_place)
	}
	emit_after_call(e, &call, callee_type, result)
	e.call_slot = sret_slot
	return callee_type.result != INVALID_TYPE ? result : "0"
}

// design.md "Widening by label" and "Container insertion": a borrowed smaller
// union inserted as a move-only element is copied at its own type through the
// container's provider, and the copy is handed over; the caller remaps it once
// the copy is known to have succeeded. A `try_` form reports a refused copy as
// its own failure, so the borrowed place is left as it was.
@(private = "file")
Insertion_Copy :: struct {
	value:  string,
	from:   Type_Id, // the smaller union `value` still has, or INVALID_TYPE
	failed: string,  // set when a `try_` copy may be refused
	error:  string,
}

@(private = "file")
emit_insertion_copy :: proc(e: ^Emitter, argument: Expr, element: Type_Id, container: string, fallible: bool) -> Insertion_Copy {
	from := copied_type(argument, element)
	value := emit_expr_at(e, argument, from)
	operations := emit_lifecycle(e, from)
	if from == element || !operations.managed {
		return Insertion_Copy{value = from == element ? value : emit_union_widen(e, value, from, element)}
	}
	provider := load(e, "ptr", gep_field(e, CONTAINER_TYPE, container, CONTAINER_ALLOC))
	if fallible && operations.clone_fallible {
		cloned, failed, error := emit_clone_call(e, operations.try_clone, from, value, provider)
		return Insertion_Copy{value = cloned, from = from, failed = failed, error = error}
	}
	return Insertion_Copy{value = emit_clone_value(e, from, value, provider), from = from}
}

// ------------------------------------------- the Loke calling convention --

// design.md: a procedure returns at most one value. An `inout` result is a
// place, so it travels as its address. A large result is written through a
// leading `ptr %sret` into the caller's storage: a temporary each call takes
// afresh, which no operand names, so the parameter is `noalias` and a store
// the result overwrites is dead.
SRET_PARAM :: "ptr noalias %sret"

@(private)
llvm_result_type :: proc(e: ^Emitter, result: Type_Id, inout := false) -> string {
	if result == INVALID_TYPE || returns_sret(e, result, inout) {
		return "void"
	}
	return inout ? "ptr" : llvm_type(e, result)
}

@(private)
returns_sret :: proc(e: ^Emitter, result: Type_Id, inout: bool) -> bool {
	return !inout && passes_by_address(e, result)
}

// `ptr %sret, ` ahead of a procedure's own parameters when its result is
// large; the procedure then returns with `emit_ret`.
@(private)
sret_param :: proc(e: ^Emitter, result: Type_Id, inout := false) -> string {
	if !returns_sret(e, result, inout) {
		return ""
	}
	e.abi_sret = "%sret"
	return SRET_PARAM + ", "
}

@(private)
emit_ret :: proc(e: ^Emitter, result: Type_Id, value: string) {
	emit_unwind_pop(e)
	e.terminated = true
	if returns_sret(e, result, false) {
		store(e, result, value, "%sret")
		fmt.sbprintln(&e.b, "  ret void")
		return
	}
	fmt.sbprintfln(&e.b, "  ret %s %s", llvm_type(e, result), value)
}

// `emit_ret` of a large result the body has already written to `%sret`.
@(private)
emit_ret_sret :: proc(e: ^Emitter) {
	emit_unwind_pop(e)
	e.terminated = true
	fmt.sbprintln(&e.b, "  ret void")
}

// Calls `callee` with the written `arguments` and returns its result, which a
// large result receives through storage passed ahead of them.
@(private)
emit_call_result :: proc(e: ^Emitter, result: Type_Id, callee, arguments: string) -> string {
	if returns_sret(e, result, false) {
		out := temporary_slot(e, result)
		fmt.sbprintfln(&e.b, "  call void %s(ptr %s%s%s)", callee, out, arguments == "" ? "" : ", ", arguments)
		return load_temporary(e, result, out)
	}
	return emit_value(e, "call %s %s(%s)", llvm_type(e, result), callee, arguments)
}

// A pointer-mode parameter, or a large value, travels as an address.
@(private)
param_llvm :: proc(e: ^Emitter, type: Type_Id, mode: Param_Mode) -> string {
	return param_mode_is_pointer(mode) || passes_by_address(e, type) ? "ptr" : llvm_type(e, type)
}

// design.md "Types with no zero value": a non-null type held as one address,
// and the address a pointer-mode or large parameter arrives at, is never null.
@(private)
param_nonnull :: proc(e: ^Emitter, type: Type_Id, mode: Param_Mode) -> string {
	if param_mode_is_pointer(mode) || passes_by_address(e, type) {
		return " nonnull"
	}
	#partial switch underlying_kind(e.c, type) {
	case .Pointer, .Box, .Proc, .CString_View:
		return " nonnull"
	}
	return ""
}

@(private)
result_inout_of :: proc(e: ^Emitter, proc_type: Type_Id) -> bool {
	info := type_of(e.c, proc_type)
	return info != nil && info.result_inout
}

// The LLVM type of one parameter of a compiler-synthesized member. design.md
// "Receiver forms": a `self: ^` receiver arrives as a pointer to the caller's
// storage, exactly as an `inout` one does.
@(private)
synth_param_llvm :: proc(e: ^Emitter, symbol: ^Symbol, index: int) -> string {
	return param_llvm(e, symbol.params[index], symbol_param_mode(e.c, symbol, index))
}

// The receiver of a synthesized member as a *value*. The bodies below read
// their receiver's words with `extractvalue`, so one that arrived as a pointer
// is loaded once here rather than every body learning both spellings. A large one
// is read where it is, borrowed for the call.
@(private)
synth_receiver_value :: proc(e: ^Emitter, symbol: ^Symbol) -> string {
	if !param_mode_is_pointer(symbol_param_mode(e.c, symbol, 0)) {
		return "%arg0"
	}
	return load_temporary(e, symbol.params[0], "%arg0")
}

// One typed operand, parameter `index`, of a direct call to `hook` when the
// caller holds the argument's address, as a C runtime callback is handed it:
// that address for a pointer-mode parameter, and otherwise the value in the
// parameter ABI, where a large one stays an address.
@(private)
hook_argument :: proc(e: ^Emitter, hook: Symbol_Id, index: int, type: Type_Id, address: string) -> string {
	mode := symbol_param_mode(e.c, symbol_of(e.c, hook), index)
	if param_mode_is_pointer(mode) {
		return fmt.aprintf("ptr %s", address)
	}
	return fmt.aprintf("%s %s", param_llvm(e, type, mode), passed_operand(e, type, load_temporary(e, type, address)))
}

// The receiver operand for a direct call to `hook` when the caller holds the
// receiver as a value. design.md "Receiver forms": a `self: ^` receiver wants
// the address of the value, so a held one is spilled here — once, and LLVM folds
// the round trip away. A large one is an address already, as is one a caller has
// the address of.
@(private)
call_receiver_operand :: proc(
	e: ^Emitter, hook: Symbol_Id, type: Type_Id, value: string,
) -> (receiver_type: string, receiver: string) {
	sym := symbol_of(e.c, hook)
	if sym == nil || !param_mode_is_pointer(symbol_param_mode(e.c, sym, 0)) {
		return param_llvm(e, type, .Value), passed_operand(e, type, value)
	}
	return "ptr", value_address(e, type, value)
}

@(private)
proc_convention_of :: proc(e: ^Emitter, symbol: ^Symbol) -> string {
	info := type_of(e.c, symbol.proc_type)
	return info == nil ? "" : info.convention
}
