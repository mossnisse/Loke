// Expressions, branching expressions, and unsafe operations.
//
// Part of the textual LLVM backend; see compiler-architecture.md.
package lokec

import "core:fmt"
import "core:strings"

// ------------------------------------------------------------ expressions --

// An operand: a literal, a `%name`, or a large value's address.
@(private)
emit_expr :: proc(e: ^Emitter, expr: Expr) -> string {
	if expr == nil {
		return "0"
	}
	return emit_expr_at(e, expr, expr_base(expr).type)
}

// `expr` at `type`, cloned when its copy site `clones`: through `allocator`,
// or through the allocator of the variable `destination` initializes, which is
// evaluated after the value. A widened union is cloned at its own type and the
// copy remapped (design.md "Widening by label"), since the wider union may
// have a move-only alternative that the smaller one lacks.
@(private)
emit_copied_expr :: proc(
	e: ^Emitter, expr: Expr, type: Type_Id, clones: bool, allocator := "", destination := INVALID_SYMBOL,
) -> string {
	if !clones {
		return emit_expr(e, expr)
	}
	value, from := emit_copy_source(e, expr, type)
	provider := allocator
	if destination != INVALID_SYMBOL {
		provider = emit_destination_allocator(e, destination)
	}
	return emit_copy_of(e, value, from, type, provider)
}

// `expr` as a copy site for a `type` reads it before cloning: at `from`, the
// type its copy clones at.
@(private)
emit_copy_source :: proc(e: ^Emitter, expr: Expr, type: Type_Id) -> (value: string, from: Type_Id) {
	from = copied_type(expr, type)
	converts := from == type && expression_converts_storage(expr)
	if !converts && is_large_value(e, from) && emit_lifecycle(e, from).managed && expression_is_borrowed_place(expr) {
		return clone_operand(e, from, emit_address_at(e, expr, from)), from
	}
	return from == type ? emit_expr(e, expr) : emit_expr_at(e, expr, from), from
}

// A copy of `value`, a `from`, as a `type`, cloned through `allocator`.
@(private)
emit_copy_of :: proc(e: ^Emitter, value: string, from, type: Type_Id, allocator := "") -> string {
	copied := value
	if emit_lifecycle(e, from).managed {
		copied = emit_clone_value(e, from, value, allocator)
	}
	return from == type ? copied : emit_union_widen(e, copied, from, type)
}

@(private = "file")
emit_move :: proc(e: ^Emitter, v: ^Expr_Move) -> string {
	value := emit_expr(e, v.value)
	if ident, is_ident := v.value.(^Expr_Ident); is_ident {
		kill_place(e, ident.symbol)
	}
	return value
}

// The address an erased view of `expr` holds: the place itself, or a temporary
// holding the value, dropped when its full expression ends if it is owned, or a copy
// of the place (`viewed_as_copy`). A view reads its target at the type's alignment,
// so it views an aligned copy of a packed place.
@(private)
emit_viewed_address :: proc(e: ^Emitter, expr: Expr, from: Type_Id) -> string {
	base := expr_base(expr)
	if base.addressable && !viewed_as_copy(e.c, expr, from) {
		return aligned_copy_if_needed(e, from, emit_lent_address(e, expr, from))
	}
	value := emit_expr_at(e, expr, from)
	slot := temporary_slot_for(e, expr, from)
	store(e, from, value, slot)
	if !constant_needs_no_drop(e, base, from) {
		hold_addressed_temporary(e, expr, from, slot)
	}
	return slot
}

// `address`, or where it is less aligned than `type` asks, as a packed field
// may be (design.md "@(packed)"), an aligned copy of what it holds, for a
// reader that reads at the type's alignment.
@(private)
aligned_copy_if_needed :: proc(e: ^Emitter, type: Type_Id, address: string) -> string {
	if align, known := e.place_align[address]; !known || align >= type_align(e.c, type) {
		return address
	}
	aligned := temporary_slot(e, type)
	copy_bytes(e, aligned, address, type_size(e.c, type))
	return aligned
}

// The implicit conversion the checker recorded on `expr`'s node, when one applies
// at `as_type`.
@(private = "file")
emit_implicit_conversion :: proc(e: ^Emitter, expr: Expr, as_type: Type_Id) -> (string, bool) {
	base := expr_base(expr)
	// design.md "Widening by label": the smaller union remapped into the wider.
	if from := base.widened_from; from != INVALID_TYPE && union_widens_to(e.c, from, as_type) {
		return emit_union_widen(e, emit_expr_at(e, expr, from), from, as_type), true
	}
	// design.md "Borrowed dynamic interface values": a view of a composed base.
	if from := base.widened_from; from != INVALID_TYPE && from != as_type && type_is_dyn(e.c, from) {
		return emit_dyn_base_view(e, emit_expr_at(e, expr, from), from, as_type), true
	}
	// design.md "Borrowed callable views": a procedure or capture value becoming
	// a `dyn proc` view.
	if from := base.erased_from; from != INVALID_TYPE && type_is_dyn(e.c, as_type) &&
	   dyn_proc_signature(e.c, base.type) != INVALID_TYPE {
		return emit_dyn_proc_value(e, expr, from, as_type), true
	}
	// design.md "Variadic parameters": a value a `..dyn I` pack views, with the
	// witness of its type. A `dyn` value passed as it is keeps its own type and
	// is not viewed again.
	if from := base.erased_from; from != INVALID_TYPE && as_type == base.type && type_is_dyn(e.c, as_type) {
		return emit_dyn_view_value(e, emit_viewed_address(e, expr, from), from, as_type), true
	}
	// At the source type there is nothing to convert: a `[]T` or `string_view`
	// temporary a `..^T` pack lends is emitted at its own type for the address,
	// and is a view type itself, which the cases below would convert again.
	if from := base.view_from; from != INVALID_TYPE && from != as_type {
		// design.md "Variadic parameters": a `T` a `..^T` pack lends, where it is or
		// in a temporary that lives through the call.
		if pointee, lends := variadic_lent_pointee(e.c, as_type); lends && pointee == from {
			return emit_lent_address(e, expr, from), true
		}
		#partial switch underlying_kind(e.c, as_type) {
		case .String_View, .Pointer, .Slice:
			// Addressing the source keeps an owned temporary alive.
			return emit_owner_view(e, emit_lent_address(e, expr, from), from, as_type), true
		}
	}
	// design.md "SIMD vectors": a scalar widened to every lane.
	if from := base.splat_from; from != INVALID_TYPE && type_is_simd(e.c, as_type) {
		return emit_simd_splat(e, emit_expr_at(e, expr, from), as_type), true
	}
	return "", false
}

// The owner stored at `address`, a `from`, lent as the view type `into`. A packed
// field's header may be byte-aligned (design.md "@(packed)").
@(private = "file")
emit_owner_view :: proc(e: ^Emitter, address: string, from, into: Type_Id) -> string {
	#partial switch underlying_kind(e.c, from) {
	case .String:
		// The owning word is dropped.
		return string_as_view(e, STRING_TYPE, load_place(e, from, address))
	case .Box:
		// The `^T` of its payload.
		return emit_box_payload_address(e, from, load_place(e, from, address))
	case .Array:
		// A `[]T` of all its elements.
		return emit_slice_value(e, into, address, fmt.aprintf("%d", underlying_info(e.c, from).count))
	case .Dynamic_Array:
		// A `[]T` of its live elements.
		value := load_place(e, from, address)
		data := extract(e, CONTAINER_TYPE, value, CONTAINER_STORAGE)
		return emit_slice_value(e, into, data, extract(e, CONTAINER_TYPE, value, CONTAINER_LEN))
	}
	backend_fail(e, "a value with no borrowed view reached a view's conversion")
	return "undef"
}

// Emits `expr` at `as_type`: its checked type, or the source type an implicit
// conversion recorded on this node. Children keep their own checked types.
@(private)
emit_expr_at :: proc(e: ^Emitter, expr: Expr, as_type: Type_Id) -> string {
	if converted, is_converted := emit_implicit_conversion(e, expr, as_type); is_converted {
		return converted
	}
	base := expr_base(expr)
	if base_is_const(base) && !folds_owned_temporary(e, expr) {
		return const_operand(e, base.const_value, as_type)
	}

	switch v in expr {
	case ^Expr_Error:
		return "0"

	case ^Expr_Literal:
		return const_operand(e, v.const_value, as_type)

	case ^Expr_Ident:
		symbol := symbol_of(e.c, v.symbol)
		if symbol != nil && symbol.kind == .Proc {
			return symbol_name(e, v.symbol)
		}
		address, ok := e.names[v.symbol]
		if !ok {
			backend_fail(e, "a resolved value has no storage")
			return "0"
		}
		return load_place(e, as_type, address)

	case ^Expr_Slice:
		if v.resolution.kind == .User_Operator {
			return emit_operator_call(e, v.resolution.symbol, v.bound)
		}
		return emit_builtin_slice(e, v, as_type)

	case ^Expr_Postfix:
		if v.op == .Or_Return {
			return emit_or_return(e, v)
		}
		return load_place(e, as_type, emit_address_at(e, expr, as_type))

	case ^Expr_Propagated_Error:
		if error, ok := e.propagated_errors[v.owner]; ok {
			// The mapper's argument takes it over from here.
			finish_temporary_drop(e, error.hold)
			return error.value
		}
		backend_fail(e, "an `or_return` mapper's error has no value")
		return "0"

	case ^Expr_Selector, ^Expr_Index:
		if index, is_index := expr.(^Expr_Index); is_index {
			// A value `operator([])` produces the element; an `inout` one its address.
			if base.resolution.kind == .User_Operator {
				result := emit_operator_call(e, index.resolution.symbol, index.bound)
				if base.value_category != .Place {
					return result
				}
				return load_place(e, as_type, result)
			}
			// A read does not insert and panics for a missing key (design.md "Maps").
			if !index.map_inserts && type_is_map(e.c, expr_base(index.operand).type) {
				return emit_map_lookup(e, index)
			}
		}
		// `pkg.f` as a value is the procedure itself, not storage holding one.
		if symbol := symbol_of(e.c, base.resolution.symbol); symbol != nil && symbol.kind == .Proc {
			return symbol_name(e, base.resolution.symbol)
		}
		return load_place(e, as_type, emit_address_at(e, expr, as_type))

	case ^Expr_Unary:
		return emit_unary(e, v, as_type)

	case ^Expr_Binary:
		return emit_binary(e, v, as_type)

	case ^Expr_Cond:
		return emit_cond(e, v, as_type)

	case ^Expr_Call:
		result := emit_call(e, v, as_type)
		if base.value_category != .Place {
			return result
		}
		return load_place(e, as_type, result)

	case ^Expr_Or_Else:
		return emit_or_else(e, v)

	case ^Expr_Composite:
		if v.backing != INVALID_TYPE {
			return emit_slice_literal(e, v, as_type)
		}
		return load_temporary(e, as_type, emit_address_at(e, expr, as_type))

	case ^Expr_Proc:
		// Every reachable literal is hoisted and named before any body is emitted.
		return symbol_name(e, v.symbol)

	case ^Expr_Range:
		return emit_range_value(e, v, as_type)

	case ^Expr_Move:
		return emit_move(e, v)

	case ^Expr_Proc_Group, ^Expr_Operator,
	     ^Type_Pointer, ^Type_C_Pointer, ^Type_Slice, ^Type_Dynamic_Array,
	     ^Type_Array, ^Type_Map, ^Type_Distinct, ^Type_Dyn, ^Type_Type,
	     ^Type_Poly, ^Type_Proc, ^Type_Record, ^Type_Anon_Record, ^Type_Anon_Union, ^Type_Enum, ^Type_Interface:
	}
	backend_fail(e, "an unresolved expression reached emission")
	return "0"
}

// A slice literal views a hidden fixed array owned by the enclosing block
// (design.md "Slice literals"), which drops its elements like a named `[N]T`.
@(private = "file")
emit_slice_literal :: proc(e: ^Emitter, v: ^Expr_Composite, as_type: Type_Id) -> string {
	backing := v.backing
	info := type_of(e.c, backing)
	root := alloca(e, llvm_type(e, backing))

	// Each element is the literal's to drop, on a panic or an exit from a later
	// one, until the scope owns the array.
	guards := make([]Deferred, len(v.elements))
	for element, index in v.elements {
		slot := element_address(e, backing, root, index)
		operand := begin_operand_temporaries(e)
		value := emit_copied_expr(e, element.value, info.element, index < len(v.element_clones) && v.element_clones[index])
		store(e, info.element, value, slot)
		end_operand_temporaries(e, operand, info.element)
		guards[index] = hold_built_part(e, info.element, slot)
	}
	finish_built_parts(e, guards)
	register_literal_array(e, backing, root)
	return emit_slice_value(e, as_type, root, fmt.aprintf("%d", len(v.elements)))
}

// A designated index range longer than this is filled by a loop.
@(private = "file")
RANGE_UNROLL_LIMIT :: 16

// Fills the first `count` elements at `buffer` for a designated index range:
// each with a copy of `value`, a `from`, but the first with `value` itself unless
// `copies_first`. The cursor counts the finished elements, which the literal holds
// through the result until it is complete.
@(private = "file")
emit_range_fill :: proc(e: ^Emitter, element: Type_Id, buffer, value: string, from: Type_Id, count: int, copies_first: bool) -> Deferred {
	cursor, guard := new_counter(e), Deferred{}
	if emit_lifecycle(e, element).managed {
		guard = hold_cleanup(e, register_array_cleanup(e, element, buffer, "", cursor))
	}
	if !copies_first {
		store(e, element, value, buffer)
		store_scalar(e, "i64", "1", cursor)
	}
	loop := open_counted_loop(e, cursor, "range.fill", fmt.aprintf("%d", count))
	store(e, element, emit_copy_of(e, value, from, element), gep_at(e, llvm_type(e, element), buffer, loop.index))
	close_counted_loop(e, loop)
	return guard
}

@(private)
emit_composite_into :: proc(e: ^Emitter, v: ^Expr_Composite, address: string, as_type: Type_Id) {
	// Start from all-zero bits so an omitted field holds its zero value
	// (design.md "Struct literals", "Zero values"). The literal's own type may
	// have no zero, as with a `Box` field: every part without one is supplied.
	// A record whose every field is supplied needs none: padding between its
	// fields holds no value, which a first-class copy does not carry either.
	info := underlying_info(e.c, as_type)
	if info == nil || info.kind != .Struct || len(v.elements) < len(info.fields) {
		store(e, as_type, "zeroinitializer", address)
	}
	if info == nil {
		return
	}
	if info.kind == .Dynamic_Array {
		emit_dynamic_literal_into(e, v, address, info.element, as_type)
		return
	}
	if info.kind == .Map {
		emit_map_literal_into(e, v, address, info.element, as_type)
		return
	}
	// design.md "What the unwind runs, and what it does not": a part is the
	// unwind's to drop from when it is stored until the literal is complete, so
	// a later element that panics releases exactly the parts already built. So
	// does one that exits, with `or_return` or an `or_else` exit (design.md
	// "or_else expression"): the parts are held meanwhile.
	guards := make([dynamic]Deferred)
	defer delete(guards)
	for element, index in v.elements {
		slot := index
		element_type := info.element
		if info.kind == .Struct {
			if len(v.field_indices) != len(v.elements) ||
			   v.field_indices[index] < 0 || v.field_indices[index] >= len(info.fields) {
				backend_fail(e, "a struct literal element has no resolved field index")
				return
			}
			slot = v.field_indices[index]
			element_type = symbol_of(e.c, info.fields[slot]).type
		}
		// A part stored as soon as it is evaluated leaves its large slots to the
		// parts after it (`end_operand_temporaries`). A range's later slots still
		// copy the value, so it keeps its own.
		operand := begin_operand_temporaries(e)
		clones := index < len(v.element_clones) && v.element_clones[index]
		end := slot + 1
		if info.kind == .Array {
			slot, end = composite_element_slots(v, index)
		}
		// design.md "Fixed arrays": a designated index range evaluates its value
		// once, and every slot holds a copy of that value. A value the literal
		// owns goes to the first slot as it is; a place the range copies owns
		// none of them, so the first slot's copy is made in the loop too.
		copies_first := clones && end > slot + 1
		from := element_type
		// A large place is copied from where it is, by the `store` below.
		value: string
		if place := large_copy_place(e, element.value, element_type, clones); place != nil {
			value = emit_address(e, place)
		} else if copies_first {
			value, from = emit_copy_source(e, element.value, element_type)
		} else {
			value = emit_copied_expr(e, element.value, element_type, clones)
		}
		if end - slot > RANGE_UNROLL_LIMIT {
			first := gep_field(e, llvm_type(e, as_type), address, slot)
			record_field_align(e, as_type, address, first, element_type)
			append(&guards, emit_range_fill(e, element_type, first, value, from, end - slot, copies_first))
			continue
		}
		for target in slot ..< end {
			stored := value
			if copies_first || target > slot {
				stored = emit_copy_of(e, value, from, element_type)
			}
			field_address := gep_field(e, llvm_type(e, as_type), address, target)
			record_field_align(e, as_type, address, field_address, element_type)
			store(e, element_type, stored, field_address)
			if end == slot + 1 {
				end_operand_temporaries(e, operand, element_type)
			}
			if info.kind == .Struct {
				append(&guards, hold_record_part(e, as_type, address, target))
			} else {
				append(&guards, hold_built_part(e, element_type, field_address))
			}
		}
	}
	finish_built_parts(e, guards[:])
}

// The finished literal owns its parts, `guards`. The newest goes first, which
// `release_held` finds at once.
@(private = "file")
finish_built_parts :: proc(e: ^Emitter, guards: []Deferred) {
	unwind_stop_reusing(e)
	#reverse for guard in guards {
		finish_temporary_drop(e, guard)
	}
}

@(private = "file")
emit_unary :: proc(e: ^Emitter, v: ^Expr_Unary, as_type: Type_Id) -> string {
	if v.op == .Amp {
		if expression_converts_storage(v.operand) {
			return emit_address(e, v.operand)
		}
		return emit_lent_address(e, v.operand, expr_base(v.operand).type)
	}
	if v.resolution.kind == .User_Operator {
		operands := [1]Expr{v.operand}
		return emit_operator_call(e, v.resolution.symbol, operands[:])
	}
	return emit_unary_op(e, v.op, as_type, emit_expr(e, v.operand))
}

// A unary operation on an evaluated operand of `type`, lane-wise on a vector; a
// delegated operator applies it to the unwrapped value too.
emit_unary_op :: proc(e: ^Emitter, op: Token_Kind, type: Type_Id, operand: string) -> string {
	llvm := llvm_type(e, type)
	#partial switch op {
	case .Minus:
		if type_is_float(e.c, lane_type(e.c, type)) {
			return emit_value(e, "fneg %s %s", llvm, operand)
		}
		form := int_form(e, type)
		return emit_checked_integer(e, .Minus, form, form_zero(form), operand)
	case .Tilde:
		return emit_complement(e, type, operand)
	case .Not:
		return not_i1(e, operand)
	}
	return operand
}

@(private = "file")
emit_binary :: proc(e: ^Emitter, v: ^Expr_Binary, as_type: Type_Id) -> string {
	if v.resolution.kind == .User_Operator {
		operands, order := binary_operator_operands(v)
		result := emit_operator_call(e, v.resolution.symbol, operands[:], order = order)
		if !v.negated {
			return result
		}
		// A fallback such as `!(a == b)` for `a != b`.
		return not_i1(e, result)
	}
	// SIMD is lane-wise, and its comparisons produce a mask, not a `bool`.
	if type_is_simd(e.c, expr_base(v.lhs).type) || type_is_simd(e.c, expr_base(v.rhs).type) {
		return emit_simd_binary(e, v)
	}
	#partial switch v.op {
	case .And_And, .Or_Or:
		return emit_short_circuit(e, v)
	case .In:
		if info := type_of(e.c, expr_base(v.rhs).type); info != nil && info.is_range {
			return emit_range_membership(e, v)
		}
		return emit_map_membership(e, v)
	case .Eq_Eq, .Not_Eq, .Lt, .Lt_Eq, .Gt, .Gt_Eq:
		operand_type := expr_base(v.lhs).type
		lhs := emit_borrowed_operand(e, v.lhs)
		rhs := emit_borrowed_operand(e, v.rhs)
		return emit_compare(e, v.op, operand_type, lhs, rhs)
	}
	if is_builtin_text_concat(e.c, v) {
		return emit_text_concat(e, v)
	}
	lhs := emit_expr(e, v.lhs)
	rhs := emit_expr(e, v.rhs)
	return emit_binary_op(e, v.op, as_type, expr_base(v.rhs).type, lhs, rhs)
}

// Concatenation allocates from the default allocator and follows its failure
// policy. Every operand is valid UTF-8, so the result is too. A chain such as
// `a + b + c` evaluates its operands in order and allocates once, with no
// string for `a + b`. A compound assignment's reads its destination last
// (`right_first`), at `left_place` when that is already prepared.
@(private)
emit_text_concat :: proc(e: ^Emitter, v: ^Expr_Binary, left_place := "") -> string {
	operands := make([dynamic]Expr, context.temp_allocator)
	collect_concat_operands(e, v, &operands)
	parts := make([]Text_Part, len(operands), context.temp_allocator)
	for step in 0 ..< len(operands) {
		i := v.right_first ? (step + 1) % len(operands) : step
		if i == 0 && left_place != "" {
			storage := llvm_type(e, expr_base(v.lhs).type)
			parts[0].data, parts[0].length = ptr_len_parts(e, storage, load(e, storage, left_place))
		} else {
			parts[i].data, parts[i].length = emit_text_parts(e, operands[i])
		}
	}
	return emit_text_concat_parts(e, parts)
}

// The operands of the built-in text `+` that `v` is, read through the operands
// that are themselves one and not folded to a constant.
@(private = "file")
collect_concat_operands :: proc(e: ^Emitter, v: ^Expr_Binary, operands: ^[dynamic]Expr) {
	for operand in ([2]Expr{v.lhs, v.rhs}) {
		inner, is_binary := operand.(^Expr_Binary)
		if is_binary && is_builtin_text_concat(e.c, inner) && !base_is_const(expr_base(operand)) {
			collect_concat_operands(e, inner, operands)
		} else {
			append(operands, operand)
		}
	}
}

// Two evaluated operands of one text `type`, as a delegated `+` has them.
@(private)
emit_text_concat_values :: proc(e: ^Emitter, type: Type_Id, lhs, rhs: string) -> string {
	storage := llvm_type(e, type)
	parts: [2]Text_Part
	parts[0].data, parts[0].length = ptr_len_parts(e, storage, lhs)
	parts[1].data, parts[1].length = ptr_len_parts(e, storage, rhs)
	return emit_text_concat_parts(e, parts[:])
}

@(private = "file")
Text_Part :: struct {
	data, length: string,
}

// `loke_rt_v1_string_concat` over `parts`, written into an array of
// `loke_rt_text_part_v1`.
@(private = "file")
emit_text_concat_parts :: proc(e: ^Emitter, parts: []Text_Part) -> string {
	array := fmt.aprintf("[%d x {{ ptr, i64 }}]", len(parts))
	parts_slot := alloca(e, array)
	for part, i in parts {
		data := emit_gep(e, "getelementptr inbounds %s, ptr %s, i64 0, i64 %d, i32 0", array, parts_slot, i)
		length := emit_gep(e, "getelementptr inbounds %s, ptr %s, i64 0, i64 %d, i32 1", array, parts_slot, i)
		store_scalar(e, "ptr", part.data, data)
		store_scalar(e, "i64", part.length, length)
	}
	provider := emit_default_allocator(e)
	return emit_text_allocating_call(
		e, "loke_rt_v1_string_concat",
		fmt.aprintf("ptr %s, i64 %d, ptr %s", parts_slot, len(parts), provider),
		provider,
	)
}

// A checked integer `+`, `-`, or `*` and an integer `/` or `%` have lowerings of
// their own, and a float has no bitwise operators.
Arith_Mnemonic :: struct {
	integer, float: string,
}

arith_mnemonic :: proc(op: Token_Kind) -> Arith_Mnemonic {
	#partial switch op {
	case .Plus:       return {"",    "fadd"}
	case .Minus:      return {"",    "fsub"}
	case .Star:       return {"",    "fmul"}
	case .Slash:      return {"",    "fdiv"}
	case .Plus_Wrap:  return {"add", ""}
	case .Minus_Wrap: return {"sub", ""}
	case .Star_Wrap:  return {"mul", ""}
	case .Amp:        return {"and", ""}
	case .Pipe:       return {"or",  ""}
	case .Tilde:      return {"xor", ""}
	}
	return {}
}

// An arithmetic or bitwise operator over two evaluated operands: numbers, or
// vectors, lane by lane (design.md "Lane-wise operators").
@(private)
emit_binary_op :: proc(e: ^Emitter, op: Token_Kind, type: Type_Id, rhs_type: Type_Id, lhs, rhs: string) -> string {
	llvm := llvm_type(e, type)
	float := type_is_float(e.c, lane_type(e.c, type))
	right := rhs
	if !float {
		#partial switch op {
		case .Plus, .Minus, .Star:
			return emit_checked_integer(e, op, int_form(e, type), lhs, rhs)
		case .Slash, .Percent:
			return emit_divrem(e, op, int_form(e, type), lhs, rhs)
		case .Shl, .Shr:
			return emit_shift(e, op, int_form(e, type), int_form(e, rhs_type), lhs, rhs)
		case .Amp_Tilde:
			right = emit_complement(e, type, rhs)
		}
	}
	mnemonics := arith_mnemonic(op == .Amp_Tilde ? .Amp : op)
	mnemonic := float ? mnemonics.float : mnemonics.integer
	if mnemonic == "" {
		backend_fail(e, "an unhandled binary operator reached emission")
		return "zeroinitializer"
	}
	return emit_value(e, "%s %s %s, %s", mnemonic, llvm, lhs, right)
}

// Every bit flipped, except that a mask's lanes stay 0 or 1.
@(private = "file")
emit_complement :: proc(e: ^Emitter, type: Type_Id, value: string) -> string {
	ones := type_is_boolean(e.c, lane_type(e.c, type)) ? "1" : "-1"
	return emit_value(e, "xor %s %s, %s", llvm_type(e, type), value, form_const(e, int_form(e, type), ones))
}

// design.md "Integer overflow": a `+`, `-`, or `*` result that does not fit its
// integer type panics. A `*.with.overflow` intrinsic answers the wrapped value and
// whether it wrapped.
@(private)
emit_checked_integer :: proc(e: ^Emitter, op: Token_Kind, form: Int_Form, lhs, rhs: string) -> string {
	operation := form.signed ? "smul" : "umul"
	#partial switch op {
	case .Plus:  operation = form.signed ? "sadd" : "uadd"
	case .Minus: operation = form.signed ? "ssub" : "usub"
	}
	suffix := form.lanes == nil ? form.llvm : fmt.aprintf("v%di%d", form.lanes.count, form.bits)
	key := strings.concatenate({"llvm.", operation, ".with.overflow.", suffix})
	pair_type := strings.concatenate({"{ ", form.llvm, ", ", form.mask, " }"})
	declare_intrinsic(e, key, pair_type, strings.concatenate({form.llvm, ", ", form.llvm}))
	pair := emit_value(e, "call %s @%s(%s %s, %s %s)", pair_type, key, form.llvm, lhs, form.llvm, rhs)
	wrapped, overflowed := extract(e, pair_type, pair, 0), extract(e, pair_type, pair, 1)
	panic_if(e, form_any(e, form, overflowed), "int.overflow", overflow_message(form.signed))
	return wrapped
}

overflow_message :: proc(signed: bool) -> string {
	return signed ? "signed integer overflow" : "unsigned integer overflow"
}

// What a checked operation lowers over: one number, or a vector's lanes, where
// `mask` is the comparison type and `lanes` the vector's type. Over lanes, a
// failing lane panics the whole operation (design.md "Lane-wise operators").
@(private)
Int_Form :: struct {
	llvm, mask: string,
	bits:       int,
	signed:     bool,
	lanes:      ^Type_Info,
}

@(private)
int_form :: proc(e: ^Emitter, type: Type_Id) -> Int_Form {
	lane := lane_type(e.c, type)
	form := Int_Form{llvm = llvm_type(e, type), mask = "i1", bits = type_bits(e.c, lane), signed = type_signed(e.c, lane)}
	if type_is_simd(e.c, type) {
		form.lanes = underlying_info(e.c, type)
		form.mask = fmt.aprintf("<%d x i1>", form.lanes.count)
	}
	return form
}

// A vector's lane type, or a number's own.
@(private = "file")
lane_type :: proc(c: ^Compiler, type: Type_Id) -> Type_Id {
	return type_is_simd(c, type) ? underlying_info(c, type).element : type
}

@(private)
form_const :: proc(e: ^Emitter, form: Int_Form, value: string) -> string {
	return form.lanes == nil ? value : simd_repeated(e, form.lanes, value)
}

@(private = "file")
form_zero :: proc(form: Int_Form) -> string {
	return form.lanes == nil ? "0" : "zeroinitializer"
}

// The `i1` a `panic_if` tests: whether any lane of `mask` is set.
@(private)
form_any :: proc(e: ^Emitter, form: Int_Form, mask: string) -> string {
	return form.lanes == nil ? mask : simd_any_lane(e, form.lanes, mask)
}

@(private = "file")
form_select :: proc(e: ^Emitter, form: Int_Form, condition, if_true, if_false: string) -> string {
	return emit_value(e, "select %s %s, %s %s, %s %s", form.mask, condition, form.llvm, if_true, form.llvm, if_false)
}

// Zero takes the trap seam. `MIN / -1` does not fit, so it panics as any signed
// overflow does, and `MIN % -1` is 0 (design.md "Integer operators"); neither
// reaches `sdiv`/`srem`, where it would be poison.
@(private)
emit_divrem :: proc(e: ^Emitter, op: Token_Kind, form: Int_Form, lhs, rhs: string) -> string {
	llvm := form.llvm

	is_zero := emit_value(e, "icmp eq %s %s, %s", llvm, rhs, form_zero(form))
	panic_if(e, form_any(e, form, is_zero), "div.zero", "integer division by zero")

	if !form.signed {
		return emit_value(e, "%s %s %s, %s", op == .Slash ? "udiv" : "urem", llvm, lhs, rhs)
	}

	minimum := form_const(e, form, bi_text(e.c, bi_neg(e.c, bi_pow2(e.c, form.bits - 1))))
	is_min := emit_value(e, "icmp eq %s %s, %s", llvm, lhs, minimum)
	is_neg_one := emit_value(e, "icmp eq %s %s, %s", llvm, rhs, form_const(e, form, "-1"))
	is_overflow := emit_value(e, "and %s %s, %s", form.mask, is_min, is_neg_one)
	if op == .Slash {
		panic_if(e, form_any(e, form, is_overflow), "int.overflow", "signed integer overflow")
		return emit_value(e, "sdiv %s %s, %s", llvm, lhs, rhs)
	}
	// `MIN % -1` is 0, and so is `MIN % 1`, which `srem` defines.
	divisor := form_select(e, form, is_overflow, form_const(e, form, "1"), rhs)
	return emit_value(e, "srem %s %s, %s", llvm, lhs, divisor)
}

// design.md "Arithmetic operators": a negative count panics, and a count at or
// beyond the width is defined (zero, or the sign bit for an arithmetic right
// shift), so none reaches an LLVM shift as poison. A vector's count has its form.
@(private)
emit_shift :: proc(e: ^Emitter, op: Token_Kind, form, count_form: Int_Form, lhs, rhs: string) -> string {
	llvm := form.llvm
	count_llvm := count_form.llvm

	if count_form.signed {
		negative := emit_value(e, "icmp slt %s %s, %s", count_llvm, rhs, form_zero(count_form))
		panic_if(e, form_any(e, count_form, negative), "shift.negative", "negative shift count")
	}

	// Compared in the count's own width, before truncation could hide its size.
	oversized := emit_value(
		e, "icmp uge %s %s, %s",
		count_llvm, rhs, form_const(e, count_form, fmt.aprintf("%d", form.bits)),
	)

	count := rhs
	if count_form.bits != form.bits {
		operation := count_form.bits > form.bits ? "trunc" : "zext"
		count = emit_value(e, "%s %s %s to %s", operation, count_llvm, rhs, llvm)
	}

	if op == .Shr && form.signed {
		clamped := form_select(e, form, oversized, form_const(e, form, fmt.aprintf("%d", form.bits - 1)), count)
		return emit_value(e, "ashr %s %s, %s", llvm, lhs, clamped)
	}

	safe := form_select(e, form, oversized, form_zero(form), count)
	raw := emit_value(e, "%s %s %s, %s", op == .Shl ? "shl" : "lshr", llvm, lhs, safe)
	return form_select(e, form, oversized, form_zero(form), raw)
}

// ---------------------------------------------------- branching expressions --

@(private = "file")
emit_short_circuit :: proc(e: ^Emitter, v: ^Expr_Binary) -> string {
	lhs := emit_expr(e, v.lhs)
	// The left operand may have opened blocks of its own; the phi names the last.
	entry_label := current_block(e, "sc.entry")
	rhs_label := new_label(e, "sc.rhs")
	done_label := new_label(e, "sc.done")
	if v.op == .And_And {
		branch_if(e, lhs, rhs_label, done_label)
	} else {
		branch_if(e, lhs, done_label, rhs_label)
	}

	place_label(e, rhs_label)
	begin_conditional(e)
	rhs := emit_expr(e, v.rhs)
	end_conditional(e)
	rhs_exit := current_block(e, "sc.rhs.exit")
	branch(e, done_label)

	place_label(e, done_label)
	out := temp(e)
	short := v.op == .And_And ? "false" : "true"
	fmt.sbprintfln(
		&e.b,
		"  %s = phi i1 [ %s, %%%s ], [ %s, %%%s ]",
		out, short, entry_label, rhs, rhs_exit,
	)
	return out
}

// One arm of a conditional, and, when the arms meet in a phi, the block it ends
// in, for the phi to name.
@(private = "file")
emit_cond_arm :: proc(
	e: ^Emitter, label, exit_prefix: string, arm: Expr, as_type: Type_Id, clones: bool, joined, done: string,
) -> (value, exit: string) {
	place_label(e, label)
	begin_conditional(e)
	value = emit_copied_expr(e, arm, as_type, clones)
	end_conditional(e)
	if joined != "" {
		store(e, as_type, value, joined)
	} else {
		exit = current_block(e, exit_prefix)
	}
	branch(e, done)
	return value, exit
}

@(private = "file")
emit_cond :: proc(e: ^Emitter, v: ^Expr_Cond, as_type: Type_Id) -> string {
	cond := emit_expr(e, v.cond)
	// A large value cannot be a phi operand, so each arm writes one slot.
	joined := is_large_value(e, as_type) ? temporary_slot(e, as_type) : ""
	then_label := new_label(e, "cond.then")
	else_label := new_label(e, "cond.else")
	done_label := new_label(e, "cond.done")
	branch_if(e, cond, then_label, else_label)

	then_value, then_exit := emit_cond_arm(e, then_label, "cond.then.exit", v.then, as_type, v.then_clone, joined, done_label)
	else_value, else_exit := emit_cond_arm(e, else_label, "cond.else.exit", v.otherwise, as_type, v.else_clone, joined, done_label)

	place_label(e, done_label)
	if joined != "" {
		return joined
	}
	return emit_value(
		e, "phi %s [ %s, %%%s ], [ %s, %%%s ]",
		llvm_type(e, as_type), then_value, then_exit, else_value, else_exit,
	)
}

@(private)
emit_union_failed :: proc(e: ^Emitter, union_type: Type_Id, value: string) -> string {
	shape, _ := fallible_of(e.c, union_type)
	return emit_union_tag_is(e, union_type, value, shape.failure)
}

// A bare `or_return`'s failure payload `value`, a `from` stored at `address`, as
// the `into` the result carries (design.md "or_return operator"). The checker
// recorded no conversion on a node, since no expression names the payload.
@(private = "file")
emit_failure_conversion :: proc(e: ^Emitter, value, address: string, from, into: Type_Id) -> string {
	// A view of the payload where it is, as `emit_implicit_conversion` views an
	// expression's.
	if type_views_as(e.c, from, into) {
		return emit_owner_view(e, address, from, into)
	}
	// design.md "Borrowed callable views": a procedure is the view's data word,
	// and a capture value is viewed where it is.
	if from != into && dyn_proc_signature(e.c, into) != INVALID_TYPE {
		return emit_dyn_proc_view(e, underlying_kind(e.c, from) == .Proc ? value : address, from, into)
	}
	// Carrier weakening, procedure escape weakening, checked/C-pointer
	// interchange, and pointer-to-rawptr all share one backend representation.
	return emit_value_as(e, value, from, into)
}

// A failure path's exit statement, whose temporaries are made only on this path.
@(private = "file")
emit_conditional_exit :: proc(e: ^Emitter, exit: Stmt) {
	begin_conditional(e)
	emit_stmt(e, exit)
	end_conditional(e)
	if !e.terminated {
		emit_unreachable(e)
	}
}

// The fallback is evaluated only for the failure variant.
@(private = "file")
emit_or_else :: proc(e: ^Emitter, v: ^Expr_Or_Else) -> string {
	operand_type := type_underlying(e.c, expr_base(v.value).type)
	shape, _ := fallible_of(e.c, operand_type)
	// A success that carries nothing yields `Unit`.
	unit := shape.success_type == TYPE_VOID
	payload_type := payload_value_type(e.c, shape.success_type)

	value := emit_expr(e, v.value)
	slot := value_address(e, operand_type, value)
	failed := emit_union_failed(e, operand_type, value)
	joined := temporary_slot(e, payload_type)
	success_label := new_label(e, "orelse.success")
	fallback_label := new_label(e, "orelse.fallback")
	done := new_label(e, "orelse.done")
	branch_if(e, failed, fallback_label, success_label)

	place_label(e, success_label)
	taken := "zeroinitializer"
	if !unit {
		taken = load_temporary(e, payload_type, slot)
	}
	if v.borrows && emit_lifecycle(e, payload_type).managed {
		taken = emit_clone_value(e, payload_type, taken)
	}
	store(e, payload_type, taken, joined)
	branch(e, done)

	place_label(e, fallback_label)
	// design.md: `or_else` never copies the error, so a managed failure payload of
	// a *temporary* is dropped here, before the fallback runs, since the operand's
	// value is discarded on this path. A place still owns its own.
	if !v.borrows && emit_lifecycle(e, shape.failure_type).managed {
		emit_drop_place(e, shape.failure_type, slot)
	}
	// design.md "or_else expression": an exit leaves here, and only the success
	// arm reaches the rest of the expression.
	if v.exit != nil {
		emit_conditional_exit(e, v.exit)
	} else {
		begin_conditional(e)
		fallback := emit_copied_expr(e, v.fallback, payload_type, v.fallback_clone)
		end_conditional(e)
		store(e, payload_type, fallback, joined)
		branch(e, done)
	}

	place_label(e, done)
	return load_temporary(e, payload_type, joined)
}

// Rewraps a failure and exits through the ordinary epilogue.
@(private = "file")
emit_or_return :: proc(e: ^Emitter, v: ^Expr_Postfix) -> string {
	operand_type := type_underlying(e.c, expr_base(v.operand).type)
	shape, _ := fallible_of(e.c, operand_type)
	operand_address := ""
	value := ""
	if v.borrows {
		// A place is evaluated once and retained as an address.
		operand_address = emit_address(e, v.operand)
		value = load_place(e, operand_type, operand_address)
	} else {
		value = emit_expr(e, v.operand)
	}
	slot := value_address(e, operand_type, value)
	failed := emit_union_failed(e, operand_type, value)

	fail_label := new_label(e, "orreturn.fail")
	ok_label := new_label(e, "orreturn.ok")
	branch_if(e, failed, fail_label, ok_label)

	place_label(e, fail_label)
	if v.failure_exit != nil {
		// design.md "or_return operator": the failure operand runs only here. A
		// mapper takes the error, copied out of a place; a replacement leaves a
		// place's error where it is and drops a temporary's first, as `or_else`
		// does.
		failure_type := shape.failure_type
		if v.failure_maps {
			error := load_place(e, failure_type, slot)
			if v.borrows && emit_lifecycle(e, failure_type).managed {
				error = emit_clone_value(e, failure_type, error)
			}
			// Held until the mapper takes it, so an exit or a panic while the
			// mapper is selected still drops it.
			e.propagated_errors[v] = {error, hold_temporary_value(e, failure_type, error)}
		} else if !v.borrows && failure_type != TYPE_VOID && emit_lifecycle(e, failure_type).managed {
			emit_drop_place(e, failure_type, slot)
		}
		emit_conditional_exit(e, v.failure_exit)
	} else {
		target, _ := fallible_of(e.c, e.result_type)
		error := ""
		if failure_type := shape.failure_type; failure_type != TYPE_VOID {
			error = load_place(e, failure_type, slot)
			failure_into := target.failure_type
			if v.borrows && emit_lifecycle(e, failure_type).managed &&
			   !failure_assignment_borrows(e.c, failure_type, failure_into) {
				error = emit_clone_value(e, failure_type, error)
			}
			error = emit_failure_conversion(e, error, v.borrows ? operand_address : slot, failure_type, failure_into)
		}
		wrapped := emit_union_value(e, e.result_type, target.failure, error)
		store(e, e.result_type, wrapped, e.result_slot)
		emit_epilogue(e)
	}

	place_label(e, ok_label)
	if shape.success_type == TYPE_VOID {
		return "zeroinitializer"
	}
	out := load_temporary(e, shape.success_type, slot)
	if v.borrows && emit_lifecycle(e, shape.success_type).managed {
		out = emit_clone_value(e, shape.success_type, out)
	}
	return out
}

// ------------------------------------------------------ unsafe operations --

// `unsafe.transmute(T, value)`: the same bits read as a `T`. The checker has
// settled equal size and trivial lifecycles, so only the LLVM spelling is left:
// a register cast where the two lowered types have one, and a read of the
// operand's storage otherwise, where it already is when the operand is a place.
@(private)
emit_transmute :: proc(e: ^Emitter, v: ^Expr_Call, as_type: Type_Id) -> string {
	operand := v.bound[0]
	source := expr_base(operand).type
	place := transmuted_place(operand)
	if is_large_value(e, as_type) {
		// Both sides are addresses; the copy is aligned for `as_type`.
		from := place ? emit_address(e, operand) : emit_expr(e, operand)
		slot := temporary_slot(e, as_type)
		copy_bytes(e, slot, from, type_size(e.c, as_type))
		return slot
	}
	// A `bool` crosses as the byte storage holds it as.
	from, to := llvm_stored_type(e, source), llvm_stored_type(e, as_type)
	convert := register_cast(from, to)
	result: string
	if convert == "" && place {
		// Read where it is, at the alignment it has there, rather than copied
		// into storage of its own and loaded back.
		address := emit_address(e, operand)
		align, known := e.place_align[address]
		if !known {
			align = type_align(e.c, source)
		}
		result = load(e, to, address, align < type_align(e.c, as_type) ? fmt.aprintf(", align %d", align) : "")
	} else {
		value := to_stored(e, llvm_type(e, source), emit_expr(e, operand))
		switch {
		case from == to:
			result = value
		case convert != "":
			result = emit_value(e, "%s %s %s to %s", convert, from, value, to)
		case:
			// Through equally sized storage aligned for the stricter side.
			slot := alloca(e, type_align(e.c, as_type) > type_align(e.c, source) ? to : from)
			store_scalar(e, from, value, slot)
			result = load(e, to, slot)
		}
	}
	// A `bool` is bit 0 of its byte; a valid pattern is the caller's obligation
	// (design.md "Invalid representations").
	return from_stored(e, llvm_type(e, as_type), result)
}

// Whether a `transmute` reads `operand` where it is: a place it does not
// convert on the way.
@(private = "file")
transmuted_place :: proc(operand: Expr) -> bool {
	return expression_is_borrowed_place(operand) && !expression_converts_storage(operand)
}

// The place a large value of `type` is copied from as it is, when `value` is
// nothing but a read of one, through a `transmute` or not; nil otherwise, and
// for a clone or a conversion, which builds a value of its own. Storage that
// nothing else names, and that nothing runs before, copies the bytes from there
// instead of from a snapshot of them.
@(private)
large_copy_place :: proc(e: ^Emitter, value: Expr, type: Type_Id, clones: bool) -> Expr {
	if clones || !is_large_value(e, type) || expression_converts_storage(value) {
		return nil
	}
	if expression_is_borrowed_place(value) {
		return value
	}
	// A folded call keeps no operand.
	call, called := value.(^Expr_Call)
	if called && !base_is_const(&call.base) &&
	   call_builtin_kind(e, call) == .Unsafe_Transmute && transmuted_place(call.bound[0]) {
		return call.bound[0]
	}
	return nil
}

// The instruction that reinterprets a register of the LLVM type `from` as the
// equally sized `to`. There is none for an aggregate, nor between a pointer and
// anything but an integer, and those bits cross through storage.
@(private = "file")
register_cast :: proc(from, to: string) -> string {
	switch {
	case is_llvm_aggregate(from) || is_llvm_aggregate(to):
		return ""
	case from == "ptr":
		return to[0] == 'i' ? "ptrtoint" : ""
	case to == "ptr":
		return from[0] == 'i' ? "inttoptr" : ""
	}
	return "bitcast"
}

// `unsafe.raw_data`, `unsafe.cstring_view` and `unsafe.string_view`; the last
// still validates, since `string_view` promises UTF-8.
@(private)
emit_unsafe_builtin :: proc(e: ^Emitter, v: ^Expr_Call, kind: Builtin_Kind, as_type: Type_Id) -> string {
	out := "null"
	operand_type := expr_base(v.bound[0]).type
	#partial switch kind {
	case .Unsafe_Raw_Data:
		#partial switch underlying_kind(e.c, operand_type) {
		case .Slice, .String, .String_View, .Dynamic_Array:
			// Each header's first field. A dynamic array's is its current
			// allocation, which nothing keeps current.
			#assert(SLICE_DATA == 0 && STRING_DATA == 0 && VIEW_DATA == 0 && CONTAINER_STORAGE == 0)
			out = extract(e, llvm_type(e, operand_type), emit_borrowed_operand(e, v.bound[0]), 0)
		case:
			// A pointer to a fixed array, or a `cstring_view`, is already the address.
			out = emit_expr(e, v.bound[0])
		}

	case .Unsafe_C_String_View:
		out = emit_expr(e, v.bound[0])
		guard_null_reference(e, out, operand_type, TYPE_CSTRING_VIEW)

	case .Unsafe_String_View:
		// design.md "string type conversions": a negative length is a bounds
		// error, as in `pointer[0:length]`, not input to report.
		data := emit_expr(e, v.bound[0])
		length := checked_index_to_i64(e, emit_expr(e, v.bound[1]), expr_base(v.bound[1]).type)
		negative := emit_value(e, "icmp slt i64 %s, 0", length)
		panic_if(e, negative, "slice.bounds", "slice bounds out of range")
		return emit_checked_view(e, as_type, data, length)
	}
	return out
}
