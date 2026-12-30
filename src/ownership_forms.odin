// The checker's ownership special forms: `move`, `drop`, `forget`, `exchange` and the
// capacity builtins, what a call's arguments must own, and the variable a place is
// rooted in. Liveness, which they feed, is in `lifecycle.odin`.
package lokec

import "core:fmt"
import "core:strings"

check_move :: proc(k: ^Checker, v: ^Expr_Move) {
	operand := check_single_expr(k, v.value)
	if operand != INVALID_TYPE && require_lexical_owner(k, v.value, v.span, .Move) {
		v.type = operand
	}
}

check_drop_builtin :: proc(k: ^Checker, v: ^Expr_Call) {
	if !has_one_plain_argument(v) {
		errorf(k.c, v.span, "L0496", "`drop` takes one argument, the variable being cleaned up")
		return
	}
	if check_single_expr(k, v.args[0].value) == INVALID_TYPE || !require_lexical_owner(k, v.args[0].value, v.span, .Drop) {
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

// How the value in a place is taken out of it, for a diagnostic to say.
Taking :: struct {
	form:  string, // the expression that takes it, or "" where nothing here may
	moves: bool,   // `form` is a `move` of the whole variable
	why:   string, // what keeps this body from taking it, and what would let it
	at:    Span,
}

// A `move` ends a whole local. A value inside another, or in storage that is always
// live, leaves its zero value behind (design.md "Exchange"), and an element of a dynamic
// array leaves the array.
how_to_take :: proc(k: ^Checker, place: Expr) -> Taking {
	excerpt := source_excerpt(k.c, place)
	ident, is_ident := place.(^Expr_Ident)
	sym := is_ident ? symbol_of(k.c, ident.symbol) : nil
	if symbol_is_owned_here(sym) {
		return {form = fmt.tprintf("move(%s)", excerpt), moves = true}
	}
	if indexed, is_index := place.(^Expr_Index); is_index && len(indexed.indices) == 1 &&
	   underlying_kind(k.c, expr_base(indexed.operand).type) == .Dynamic_Array && is_inout_place(k, indexed.operand) {
		return {form = fmt.tprintf("%s.remove(%s)", source_excerpt(k.c, indexed.operand), source_excerpt(k.c, indexed.indices[0]))}
	}
	if is_inout_place(k, place) && type_has_zero(k.c, expr_base(place).type) {
		return {form = fmt.tprintf("exchange(inout %s, {{}})", excerpt)}
	}
	if place_is_capture(place) {
		return {
			why = fmt.tprintf("`%s` stays with the literal that captured it, which may be called again; capture it with `&mut` to take its value out", excerpt),
			at  = expr_span(place),
		}
	}
	if sym == nil {
		return {}
	}
	switch {
	case sym.borrowed_binding == .Switch_Payload:
		return {why = fmt.tprintf("`%s` views the payload of a switch over a place, which still owns it; `switch (move(...))` hands it over first", excerpt), at = sym.span}
	case sym.borrowed_binding != .None:
		return {why = fmt.tprintf("`%s` views an element a `foreach` source still owns; take the element out of the source instead", excerpt), at = sym.span}
	case sym.kind == .Parameter && sym.mode == .Value:
		return {why = fmt.tprintf("`%s` belongs to the caller; declare the parameter `move` to own it", excerpt), at = sym.span}
	}
	return {}
}

// What follows a message that says a place's value is not copied: how to take it, or a
// note of why this body cannot, for `note_not_taken` to add.
taking_advice :: proc(taking: Taking) -> string {
	if taking.form == "" {
		return ""
	}
	return fmt.tprintf("; write `%s` to %s", taking.form, taking.moves ? "transfer ownership instead" : "take it out")
}

note_not_taken :: proc(k: ^Checker, taking: Taking) {
	if taking.why != "" {
		add_notef(k.c, taking.at, "%s", taking.why)
	}
}

@(private = "file")
Ending_Form :: enum {
	Move,
	Drop,
}

// `move` and `drop`, written over `whole`, require an owned lexical variable.
@(private = "file")
require_lexical_owner :: proc(k: ^Checker, e: Expr, whole: Span, ending: Ending_Form) -> bool {
	form := ending == .Move ? "move" : "drop"
	ident, is_ident := e.(^Expr_Ident)
	sym := is_ident ? symbol_of(k.c, ident.symbol) : nil
	// design.md "Default values": at the declaration the parameter is named, and a
	// call's copy of the default reads it through a pointer.
	if _, copied := e.(^Expr_Postfix); k.in_default && (copied || sym != nil && sym.kind == .Parameter) {
		errorf(k.c, expr_span(e), "L0497", "a default cannot %s a parameter, which the procedure's body is given", form)
		return false
	}
	if sym == nil || (sym.kind != .Var && sym.kind != .Parameter) {
		if !expression_is_borrowed_place(e) {
			errorf(
				k.c, expr_span(e), "L0497", "`%s` names a variable, and this is a value none holds; %s", form,
				ending == .Move ? "it is handed over as it is, without `move`" : "it is dropped when its statement ends",
			)
			return false
		}
		taking := how_to_take(k, e)
		if taking.why != "" {
			errorf(k.c, expr_span(e), "L0497", "`%s` needs a variable this procedure owns: %s", form, taking.why)
			return false
		}
		errorf(k.c, expr_span(e), "L0497", "`%s` takes a whole variable, which `%s` is not%s", form, source_excerpt(k.c, e), ending_advice(k, e, taking, ending))
		if ending == .Move && taking.form != "" && !strings.contains(taking.form, "...") {
			fix_with(k.c, whole, taking.form)
		}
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
	if symbol_is_owned_here(sym) {
		return true
	}
	taking := how_to_take(k, e)
	reason := taking.why
	if reason == "" {
		reason = fmt.tprintf("`%s` belongs to %s%s", ident.name, sym.kind == .Parameter ? "the caller" : "what it was bound from", ending_advice(k, e, taking, ending))
	}
	errorf(k.c, expr_span(e), sym.borrowed_binding != .None ? "L0690" : "L0499", "`%s` needs a variable this procedure owns: %s", form, reason)
	add_notef(k.c, sym.span, sym.kind == .Parameter ? "declared here" : "bound here")
	return false
}

// `taking_advice` for the value a `move` or a `drop` names: an assignment drops the one it
// replaces.
@(private = "file")
ending_advice :: proc(k: ^Checker, e: Expr, taking: Taking, ending: Ending_Form) -> string {
	if ending == .Move || taking.form == "" {
		return taking_advice(taking)
	}
	if !is_inout_place(k, e) || !type_has_zero(k.c, expr_base(e).type) {
		return ""
	}
	return fmt.tprintf("; `%s = {{}}` drops its value and leaves the zero value", source_excerpt(k.c, e))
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
	if !check_value_expr(k, replacement, destination, .Exchange) {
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
	if !check_value_expr(k, v.args[1].value, place, .Write) {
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
		taking := how_to_take(k, argument)
		copying := copy_spelling_advice(k.c, argument)
		if taking.form != "" {
			errorf(k.c, expr_span(argument), "L0501", "%s is a `move` parameter, so this argument is written `%s`%s", name, taking.form, copying)
		} else {
			errorf(k.c, expr_span(argument), "L0501", "%s is a `move` parameter, so this argument is a value this procedure owns%s", name, copying)
		}
		note_not_taken(k, taking)
		fix_moved(k.c, argument)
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
