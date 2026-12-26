// The checker's ownership special forms: `move`, `drop`, `forget`, `exchange` and the
// capacity builtins, what a call's arguments must own, and the variable a place is
// rooted in. Liveness, which they feed, is in `lifecycle.odin`.
package lokec

import "core:fmt"

check_move :: proc(k: ^Checker, v: ^Expr_Move) {
	operand := check_single_expr(k, v.value)
	if operand != INVALID_TYPE && require_lexical_owner(k, v.value, "move") {
		v.type = operand
	}
}

check_drop_builtin :: proc(k: ^Checker, v: ^Expr_Call) {
	if !has_one_plain_argument(v) {
		errorf(k.c, v.span, "L0496", "`drop` takes one argument, the variable being cleaned up")
		return
	}
	if check_single_expr(k, v.args[0].value) == INVALID_TYPE || !require_lexical_owner(k, v.args[0].value, "drop") {
		return
	}
	v.bound = bound_exprs(k, v.args[0].value)
	v.type = TYPE_VOID
}

// `unsafe.forget` consumes without cleanup; it does not extend borrows.
check_forget_builtin :: proc(k: ^Checker, v: ^Expr_Call) {
	if !has_one_plain_argument(v) {
		errorf(k.c, v.span, "L0649", "`unsafe.forget` takes one argument, the value whose cleanup is suppressed")
		return
	}
	operand := v.args[0].value
	type := check_single_expr(k, operand)
	if type == INVALID_TYPE {
		return
	}
	// A place must spell its transfer; a temporary is already owned.
	if expression_is_borrowed_place(operand) {
		errorf(
			k.c,
			expr_span(operand),
			"L0501",
			"`unsafe.forget` consumes its operand, so a place is written `unsafe.forget(move(...))`",
		)
		return
	}
	// Forgetting a non-owner must not discard borrow provenance.
	if !type_is_managed(k.c, type) && type_carries_borrow(k.c, type).any {
		errorf(
			k.c,
			expr_span(operand),
			"L0650",
			"`%s` owns nothing and carries a borrow, so there is no cleanup for `unsafe.forget` to suppress",
			type_name(k.c, type),
		)
		return
	}
	v.bound = bound_exprs(k, operand)
	v.type = TYPE_VOID
}

// `move` and `drop` require an owned lexical variable.
require_lexical_owner :: proc(k: ^Checker, e: Expr, form: string) -> bool {
	ident, is_ident := e.(^Expr_Ident)
	sym := is_ident ? symbol_of(k.c, ident.symbol) : nil
	// design.md "Default values": at the declaration the parameter is named, and a
	// call's copy of the default reads it through a pointer.
	if _, copied := e.(^Expr_Postfix); k.in_default && (copied || sym != nil && sym.kind == .Parameter) {
		errorf(k.c, expr_span(e), "L0497", "a default cannot %s a parameter, which the procedure's body is given", form)
		return false
	}
	if sym == nil || (sym.kind != .Var && sym.kind != .Parameter) {
		errorf(
			k.c,
			expr_span(e),
			"L0497",
			"`%s` names a variable; move the owner out of the aggregate first, or %s the whole value",
			form,
			form,
		)
		return false
	}
	if symbol_outlives_bodies(sym) {
		errorf(
			k.c,
			expr_span(e),
			"L0498",
			"`%s` cannot be applied to %s, which is always live",
			form,
			storage_phrase(sym.duration),
		)
		add_notef(k.c, sym.span, "declared here; `exchange` replaces a static-duration value instead")
		return false
	}
	if sym.borrowed_binding != .None {
		errorf(
			k.c,
			expr_span(e),
			"L0690",
			sym.borrowed_binding == .Switch_Payload ? "`%s` views the payload of a switch over a place, which still owns it; `switch (move(...))` hands it over first" :
				"`%s` views an element a `foreach` source still owns; take the element out of the source instead",
			form,
		)
		add_notef(k.c, sym.span, "bound here")
		return false
	}
	if sym.kind == .Parameter && sym.mode != .Move {
		errorf(
			k.c,
			expr_span(e),
			"L0499",
			"`%s` borrows `%s`, so this body does not own it; `move` at the call site is what transfers ownership",
			form,
			identifier_text(k.c, sym.name),
		)
		add_notef(k.c, sym.span, "declared here")
		return false
	}
	return true
}


// `exchange` replaces a live value and returns the old one without cloning.
check_exchange_builtin :: proc(k: ^Checker, v: ^Expr_Call) {
	if len(v.args) != 2 {
		errorf(k.c, v.span, "L0505", "`exchange` takes a destination place and its replacement")
		return
	}
	if v.args[0].mode != .Inout {
		errorf(
			k.c,
			v.args[0].span,
			"L0505",
			"`exchange` replaces the destination, so it is written `exchange(inout place, replacement)`",
		)
		return
	}
	if v.args[0].name.text != "" || v.args[1].name.text != "" {
		errorf(k.c, v.span, "L0505", "`exchange` takes positional arguments only")
		return
	}
	if v.args[1].mode != .Value {
		errorf(k.c, v.args[1].span, "L0505", "`exchange`'s replacement is passed by value")
		return
	}

	// A place position, so an indexed destination selects the `inout` overload,
	// as an `inout` argument's does (design.md "Indexing and slicing").
	place := v.args[0].value
	destination := check_single_expr(k, place, position = .Place)
	if destination == INVALID_TYPE || !check_inout_place(k, place, expr_span(place), "the destination of an `exchange`") {
		return
	}
	replacement := v.args[1].value
	if !check_value_expr(k, replacement, destination, "exchange into") {
		return
	}
	// design.md "Exchange": the replacement's bits are stored, and a place would
	// go on owning them.
	if expression_is_borrowed_place(replacement) && type_is_managed(k.c, copied_type(replacement, destination)) {
		errorf(
			k.c,
			expr_span(replacement),
			"L0501",
			"`exchange` takes ownership of its replacement and copies nothing, so a place is written `move(...)`%s",
			copy_spelling_advice(k.c, replacement),
		)
		return
	}

	v.bound = bound_exprs(k, place, replacement)
	v.type = destination
	contribute_lifecycle_members(k, destination)
}

// Move values across container capacity whose liveness the compiler cannot track.
check_capacity_builtin :: proc(k: ^Checker, v: ^Expr_Call, kind: Builtin_Kind) {
	taking := kind == .Unsafe_Take
	name := taking ? "unsafe.take" : "unsafe.write"
	wanted := taking ? 1 : 2
	if len(v.args) != wanted {
		errorf(
			k.c, v.span, "L0692",
			taking ? "`unsafe.take` takes one argument, the place the value is read out of" :
				"`unsafe.write` takes the place and the value written into it",
		)
		return
	}
	for argument in v.args {
		if !argument_is_plain(argument) {
			errorf(k.c, v.span, "L0692", "`%s` takes positional arguments only", name)
			return
		}
	}
	place := check_single_expr(k, v.args[0].value, position = .Place)
	if place == INVALID_TYPE {
		return
	}
	base := expr_base(v.args[0].value)
	if base == nil || !base.assignable {
		report_not_assignable(k, base, taking ? "the place `unsafe.take` reads" : "the place `unsafe.write` fills")
		return
	}
	// design.md "Uninitialized capacity": an `Uninit(T)` is reached as its storage,
	// which no variable's liveness describes.
	stored := uninit_storage_place(k, v.args[0].value)
	if _, is_ident := stored.(^Expr_Ident); is_ident {
		errorf(
			k.c, expr_span(v.args[0].value), "L0692",
			"`%s` reaches storage whose liveness is not tracked, and a variable's is; %s",
			name, taking ? "`move` takes a variable's value out" : "an ordinary assignment fills it",
		)
		return
	}
	place = expr_base(stored).type
	if taking {
		v.bound = bound_exprs(k, stored)
		v.type = place
		contribute_lifecycle_members(k, place)
		return
	}
	if !check_value_expr(k, v.args[1].value, place, "write into") {
		return
	}
	classify_costed_copy(k, v.args[1].value, place, .Write)
	v.bound = bound_exprs(k, stored, v.args[1].value)
	v.type = TYPE_VOID
}

// The storage of an `Uninit(T)` place, as the place of a `T`; any other place is
// itself. The field is private to `base:runtime`, so the selection is written
// into the typed AST here, as the place every later pass already understands.
@(private = "file")
uninit_storage_place :: proc(k: ^Checker, place: Expr) -> Expr {
	base := expr_base(place)
	field := uninit_storage_field(k.c, base.type)
	if field == nil {
		return place
	}
	selected := synth_selector(k.c, place, identifier_text(k.c, field.name), base.span)
	selected.resolution = Resolution{kind = .Field, symbol = underlying_info(k.c, base.type).fields[0]}
	selected.type = field.type
	selected.value_category = .Place
	inherit_capability(&selected.base, base, false, false)
	return selected
}

// design.md "Uninitialized capacity": `unsafe.storage(pointer)` is `&pointer^.value`
// for the field no source can name, and is checked, emitted, and analysed as that
// borrow.
check_storage_builtin :: proc(k: ^Checker, v: ^Expr_Call) {
	if !has_one_plain_argument(v) {
		errorf(k.c, v.span, "L0691", "`unsafe.storage` takes one positional argument, a pointer to an `Uninit(T)`")
		return
	}
	operand := v.args[0].value
	type := check_single_expr(k, operand)
	if type == INVALID_TYPE {
		return
	}
	pointer := underlying_info(k.c, type)
	if pointer == nil || pointer.kind != .Pointer || !type_is_uninit(k.c, pointer.element) {
		errorf(
			k.c, expr_span(operand), "L0691",
			"`unsafe.storage` takes a `^Uninit(T)` or a `^mut Uninit(T)`, found `%s`", type_name(k.c, type),
		)
		return
	}
	// `&place` is the place itself, with no pointer in between.
	pointee: Expr
	if address, written := operand.(^Expr_Unary); written && address.op == .Amp {
		pointee = address.operand
	} else {
		pointee = implicit_pointer_deref(k, operand, pointer.element, pointer.mutable)
	}
	stored := uninit_storage_place(k, pointee)
	borrow := synth_address(k.c, stored, pointer.mutable, v.span)
	borrow.type = pointer_to(k.c, expr_base(stored).type, pointer.mutable)
	v.bound = bound_exprs(k, borrow)
	v.type = borrow.type
}

// The borrow a checked `unsafe.storage(pointer)` stands for; any other
// expression is itself.
storage_borrow :: proc(c: ^Compiler, e: Expr) -> Expr {
	call, is_call := e.(^Expr_Call)
	if !is_call || len(call.bound) != 1 {
		return e
	}
	sym := symbol_of(c, call.resolution.symbol)
	return sym != nil && sym.kind == .Builtin && sym.builtin == .Unsafe_Storage ? call.bound[0] : e
}

// ------------------------------------------------- ownership at the call --

// A place passed to a `move` parameter must spell the transfer.
require_argument_ownership :: proc(
	k: ^Checker, v: ^Expr_Call, declaration: Symbol_Id, signature: ^Type_Info = nil,
) {
	sym := symbol_of(k.c, declaration)
	info := signature
	if info == nil && sym != nil {
		info = type_of(k.c, sym.proc_type)
	}
	if info == nil {
		return
	}
	// A receiver that is not consumed is skipped as any other such slot is: its
	// marker is implicit in method-call syntax.
	for argument, slot in v.bound {
		if param_mode_at(info, slot) != .Move {
			continue
		}
		if argument == nil {
			continue
		}
		if expression_is_owned_argument(argument) {
			continue
		}
		// A call through a procedure value has no declaration to name the parameter.
		name := "this parameter"
		if sym != nil && slot < len(sym.param_symbols) {
			if parameter := symbol_of(k.c, sym.param_symbols[slot]); parameter != nil {
				name = fmt.tprintf("`%s`", identifier_text(k.c, parameter.name))
			}
		}
		errorf(
			k.c,
			expr_span(argument),
			"L0501",
			"%s is a `move` parameter, so this argument is written `move(...)`%s",
			name, copy_spelling_advice(k.c, argument),
		)
	}
}

// The variable a place is rooted in; INVALID_SYMBOL for a temporary or through a dereference.
place_root_symbol :: proc(e: Expr) -> Symbol_Id {
	#partial switch v in e {
	case ^Expr_Ident:
		return v.symbol
	case ^Expr_Selector:
		return place_root_symbol(v.operand)
	case ^Expr_Index:
		// A value-returning `operator([])` produces a temporary, not a place.
		if v.resolution.kind == .User_Operator && v.value_category != .Place {
			return INVALID_SYMBOL
		}
		return place_root_symbol(v.operand)
	}
	return INVALID_SYMBOL
}
