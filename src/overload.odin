// Shared overload resolution for calls, methods, operators, construction, and indexing.
package lokec

import "core:slice"
import "core:fmt"

// Conversion ranks (design.md "Operator lookup and overload resolution").
RANK_EXACT :: 0 // exact type and parameter-mode match
RANK_ADJUST :: 1 // a capability adjustment that does not create a value
RANK_CONST_KIND :: 2 // an untyped constant converted without changing its kind
RANK_BUILTIN :: 3 // any other built-in implicit conversion
RANK_NONE :: 4 // no conversion at all: the candidate is not viable

// One supplied argument, checked before candidates rank it.
Arg_Info :: struct {
	expr:        Expr,
	span:        Span,
	name:        Identifier_Id, // INVALID_IDENTIFIER for a positional argument
	mode:        Argument_Mode,
	type:        Type_Id,
	const_value: Const_Value,
	is_receiver: bool,
	// design.md "Arguments typed after inference": unchecked until
	// `bind_chosen_call` types it against the chosen parameter.
	waiting:     bool,
}

// Why a candidate is not viable. The common reasons are worded only if the call
// fails (`rejection_text`), since most rejected members are never reported.
Rejection :: union {
	string,
	Rejected_Arity,
	Rejected_Argument,
	Rejected_Name,
	Rejected_C_Vararg,
}

Rejected_Arity :: struct {
	count: int,
}

// A named argument the candidate has no parameter for, or one given `twice`.
Rejected_Name :: struct {
	name:  Identifier_Id,
	twice: bool,
}

// design.md "`@(c_vararg)`": an argument, by its index, that cannot be passed
// past the fixed parameters, and why.
Rejected_C_Vararg :: struct {
	index: int,
	why:   string,
}

// An argument, by its index in the candidate's `args`, that ranked `RANK_NONE`.
Rejected_Argument :: struct {
	index: int,
	want:  Type_Id,
	mode:  Param_Mode,
}

Candidate :: struct {
	symbol: Symbol_Id,
	// One rank per written argument, compile-time `$` arguments included.
	ranks:  []int,
	slots:  []int,
	filled: []bool,
	// Generic candidates keep only their runtime arguments here.
	args:   []Arg_Info,

	omitted:    int,
	variadic:   bool,
	parametric: bool,
	// Tie-breaker 1: owned arguments (temporaries and `move(...)`) the candidate
	// consumes.
	consumed:   int,
	// Tie-breaker 2: arguments a `..^T` pack lends rather than copies or passes.
	lent:       int,
	instance:   ^Instance,
	// Generic candidates: which written arguments `$` parameters took.
	compile_time: []bool,
	// The originating generic, also used to report a rejected bound.
	template:   ^Generic_Template,
	bindings:   []Generic_Binding,
	scope:      ^Scope,
	viable:     bool,
	reason:     Rejection,
	// The generic, or its signature for these arguments, is itself an error, so
	// this is no overload that merely does not apply.
	broken:     bool,
	// Inference left a waiting argument's parameter type with an unbound `$`
	// name; `waiting_arg` is that argument's index.
	unbound_wait: bool,
	waiting_arg:  int,
}

// ------------------------------------------------------------------ arguments --

// Checks each argument once while leaving scalar constants untyped for ranking.
collect_call_arguments :: proc(
	k: ^Checker,
	args: []Argument,
	candidates: []Symbol_Id = nil,
	offset := 0,
	live_group: Symbol_Id = INVALID_SYMBOL,
) -> ([]Arg_Info, bool) {
	out := make([]Arg_Info, len(args), context.temp_allocator)
	ok := true
	// The first spread ends the fixed parameters, so what follows it is the pack's.
	spread := false
	for arg, index in args {
		position := spread ? max(int) : index + offset
		spread ||= arg.mode == .Spread
		info := Arg_Info {
			expr = arg.value,
			span = arg.span,
			mode = arg.mode,
		}
		if arg.name.text != "" {
			info.name = intern_identifier(k.c, arg.name.text)
		}
		if arg.checked {
			info.type = settle_single_value(k, arg.value, expr_base(arg.value).type, INVALID_TYPE)
		} else {
			expected := INVALID_TYPE
			if need := argument_context(arg.value); need != .None {
				context_candidates := candidates
				if live_group != INVALID_SYMBOL {
					if group := symbol_of(k.c, live_group); group != nil && group.kind == .Proc_Group {
						context_candidates = group.members
					}
				}
				context_candidates = candidates_taking_shape(k, context_candidates, args, offset)
				expected = common_argument_type(k, context_candidates, info.name, position)
				// design.md "Arguments typed after inference": typed once a
				// candidate is chosen, against its parameter.
				if expected == INVALID_TYPE && arg.mode == .Value && need == .Waits && argument_waits(k, context_candidates, info.name, position) {
					info.waiting = true
					out[index] = info
					continue
				}
			}
			info.type = check_single_expr(k, arg.value, expected, arg.mode == .Inout ? .Place : .Value)
		}
		if info.type == INVALID_TYPE {
			ok = false
		} else if base := expr_base(arg.value); base != nil {
			info.const_value = base.const_value
		}
		out[index] = info
	}
	return out, ok
}

// What an argument needs of the parameter it fills.
Argument_Context :: enum {
	None,
	// A capture literal lowers to a composite but has its own type: it is checked,
	// and binds, like any typed argument, with the parameter's type as a hint.
	Hint,
	// It has no type until the parameter gives it one, so it may wait for
	// inference (design.md "Arguments typed after inference").
	Waits,
}

// Typeless aggregates and implicit selectors need a destination type. A
// conditional passes its own to both operands, and so does an operator whose
// result has its operands' type; `&` passes the pointee.
argument_context :: proc(e: Expr) -> Argument_Context {
	#partial switch v in e {
	case ^Expr_Cond:
		return max(argument_context(v.then), argument_context(v.otherwise))
	case ^Expr_Unary:
		return argument_context(v.operand)
	case ^Expr_Binary:
		if comparison_operator(v.op) || v.op == .And_And || v.op == .Or_Or || v.op == .In {
			return .None
		}
		// A shift's count has a type of its own.
		if v.op == .Shl || v.op == .Shr {
			return argument_context(v.lhs)
		}
		return max(argument_context(v.lhs), argument_context(v.rhs))
	case ^Expr_Composite:
		if v.type_expr != nil {
			return .None
		}
		return v.capture == nil ? .Waits : .Hint
	case ^Expr_Selector:
		return v.operand == nil ? .Waits : .None
	case ^Expr_Call:
		return is_implicit_selector(v.callee) ? .Waits : .None
	}
	return .None
}

// Whether `e` takes a type that did not resolve. That type's own report says all
// there is to say of such an argument.
waits_for_rejected_type :: proc(k: ^Checker, e: Expr, target: Type_Id) -> bool {
	return argument_context(e) == .Waits && part_was_rejected(k.c, target)
}

// The candidates the call's argument count and names fit, since no other gives
// an argument its type; all of them when none fits, which the call then reports.
@(private = "file")
candidates_taking_shape :: proc(k: ^Checker, candidates: []Symbol_Id, args: []Argument, offset: int) -> []Symbol_Id {
	if len(candidates) < 2 {
		return candidates
	}
	fitting := make([dynamic]Symbol_Id, 0, len(candidates), context.temp_allocator)
	for candidate in candidates {
		if candidate_takes_shape(k, candidate, args, offset) {
			append(&fitting, candidate)
		}
	}
	return len(fitting) > 0 ? fitting[:] : candidates
}

@(private = "file")
candidate_takes_shape :: proc(k: ^Checker, candidate: Symbol_Id, args: []Argument, offset: int) -> bool {
	Slot :: struct {
		name:           Identifier_Id,
		optional, pack: bool,
	}
	sym := symbol_of(k.c, candidate)
	if sym == nil {
		return true
	}
	slots := make([dynamic]Slot, context.temp_allocator)
	open := false // takes any number of positional arguments
	if sym.generic {
		template := generic_template_for(k, candidate)
		literal := template == nil ? nil : decl_proc_literal(template.decl)
		if literal == nil || literal.signature == nil {
			return true
		}
		for parameter in literal.signature.params {
			pack := parameter.mode == .Variadic
			open ||= pack
			for entry in parameter.names {
				append(&slots, Slot{name_identifier(k.c, entry.name), pack || parameter.default != nil, pack})
			}
		}
	} else {
		info := underlying_info(k.c, sym.proc_type)
		if info == nil || info.kind != .Proc {
			return true
		}
		pack_index := variadic_parameter_index(info)
		open = pack_index >= 0 || info.c_vararg
		for _, index in sym.params {
			slot := Slot{pack = index == pack_index}
			slot.optional = slot.pack || index < len(sym.param_defaults) && sym.param_defaults[index] != nil
			if index < len(sym.param_symbols) {
				if parameter := symbol_of(k.c, sym.param_symbols[index]); parameter != nil {
					slot.name = parameter.name
				}
			}
			append(&slots, slot)
		}
	}
	// What an argument fills needs no default.
	for index in 0 ..< min(offset, len(slots)) {
		slots[index].optional = true
	}
	for arg, index in args {
		if arg.mode == .Spread {
			return open
		}
		if arg.name.text == "" {
			if index + offset < len(slots) {
				slots[index + offset].optional = true
			} else if !open {
				return false
			}
			continue
		}
		name := intern_identifier(k.c, arg.name.text)
		found := false
		for &slot in slots {
			if slot.name == name && !slot.pack {
				slot.optional, found = true, true
				break
			}
		}
		if !found {
			return false
		}
	}
	for slot in slots {
		if !slot.optional {
			return false
		}
	}
	return true
}

// Whether a generic candidate's parameter for this argument names the
// candidate's `$` parameters, so the argument waits for inference. One whose type
// did not resolve is waited for as well: the call then says nothing of it.
argument_waits :: proc(k: ^Checker, candidates: []Symbol_Id, name: Identifier_Id, position: int) -> bool {
	for candidate in candidates {
		sym := symbol_of(k.c, candidate)
		if sym == nil {
			continue
		}
		if !sym.generic {
			if type, has_parameter := parameter_context_type(k, sym, name, position); has_parameter && type == INVALID_TYPE {
				return true
			}
			continue
		}
		template := generic_template_for(k, candidate)
		if template != nil && template.kind == .Procedure && generic_parameter_waits(k, template, name, position) {
			return true
		}
	}
	return false
}

@(private = "file")
common_argument_type :: proc(k: ^Checker, candidates: []Symbol_Id, name: Identifier_Id, position: int) -> Type_Id {
	common := INVALID_TYPE
	for candidate in candidates {
		sym := symbol_of(k.c, candidate)
		if sym == nil { return INVALID_TYPE }
		if sym.generic {
			template := generic_template_for(k, candidate)
			if template == nil || template.kind != .Procedure { return INVALID_TYPE }
			type, has_parameter := generic_parameter_context_type(k, template, name, position)
			if !has_parameter { continue }
			if type == INVALID_TYPE || (common != INVALID_TYPE && common != type) { return INVALID_TYPE }
			common = type
			continue
		}
		type, has_parameter := parameter_context_type(k, sym, name, position)
		if !has_parameter { continue }
		if common != INVALID_TYPE && common != type { return INVALID_TYPE }
		common = type
	}
	return common
}

// What the parameter of `sym`, no generic, wants of an argument: of a written
// variadic element `T`, not the pack's `[]T`, and the `T` that a `..^T` one lends.
@(private = "file")
parameter_context_type :: proc(k: ^Checker, sym: ^Symbol, name: Identifier_Id, position: int) -> (type: Type_Id, has_parameter: bool) {
	slot := name != INVALID_IDENTIFIER ? parameter_slot_named(k.c, sym, name) : position
	pack := variadic_parameter_index(underlying_info(k.c, sym.proc_type))
	if pack >= 0 { slot = min(slot, pack) }
	if slot < 0 || slot >= len(sym.params) {
		return INVALID_TYPE, false
	}
	return slot == pack ? pack_element_context(k.c, slice_element(k.c, sym.params[slot])) : sym.params[slot], true
}

// Wraps an expression already checked by an operator or method path.
arg_from_expr :: proc(e: Expr, mode := Argument_Mode.Value) -> Arg_Info {
	base := expr_base(e)
	if base == nil {
		return Arg_Info{expr = e, type = INVALID_TYPE}
	}
	return Arg_Info {
		expr        = e,
		span        = base.span,
		mode        = mode,
		type        = base.type,
		const_value = base.const_value,
	}
}

// ------------------------------------------------------------------- ranking --

@(private = "file")
constant_conversion_preserves_kind :: proc(c: ^Compiler, from, to: Type_Id) -> bool {
	target := underlying_kind(c, to)
	#partial switch type_kind(c, from) {
	case .Untyped_Int:
		return target == .Int
	case .Untyped_Float:
		return target == .Float
	case .Untyped_Bool:
		return target == .Bool
	case .Untyped_Rune:
		return target == .Rune
	case .Untyped_String:
		return target == .String
	}
	return false
}

// Whether an argument's constant, or each one an unfixed argument with a run-time
// part leaves to its parameter (`materialize_unfixed_parts`), is representable as
// `type`.
@(private = "file")
constant_fits :: proc(c: ^Compiler, arg: Arg_Info, type: Type_Id) -> bool {
	if arg.const_value.kind == .Invalid {
		return unfixed_parts_fit(c, arg.expr, type)
	}
	_, fits := convert_const(c, arg.const_value, type, false)
	return fits
}

@(private = "file")
unfixed_parts_fit :: proc(c: ^Compiler, e: Expr, type: Type_Id) -> bool {
	base := expr_base(e)
	if base == nil || !type_is_untyped(c, base.type) {
		return true
	}
	if base.const_value.kind != .Invalid {
		_, fits := convert_const(c, base.const_value, type, false)
		return fits
	}
	#partial switch v in e {
	case ^Expr_Cond:
		return unfixed_parts_fit(c, v.then, type) && unfixed_parts_fit(c, v.otherwise, type)
	case ^Expr_Unary:
		return unfixed_parts_fit(c, v.operand, type)
	case ^Expr_Binary:
		if comparison_operator(v.op) {
			return true
		}
		shift := v.op == .Shl || v.op == .Shr
		return unfixed_parts_fit(c, v.lhs, type) && (shift || unfixed_parts_fit(c, v.rhs, type))
	}
	return true
}

// Side-effect-free conversion rank; materialization happens after selection.
@(private = "file")
argument_rank :: proc(k: ^Checker, arg: Arg_Info, param: Type_Id, mode: Param_Mode) -> int {
	// design.md "Arguments typed after inference": a waiting argument takes no
	// part in choosing; whether it fits is checked against the chosen
	// candidate's parameter. It is never a place, so it cannot be `inout`.
	if arg.waiting {
		return param == INVALID_TYPE || mode == .Inout ? RANK_NONE : RANK_EXACT
	}
	if param == INVALID_TYPE || arg.type == INVALID_TYPE {
		return RANK_NONE
	}
	// A value for a parameter written `self: ^` is borrowed, whether it is the
	// receiver or passed as an argument to `Type.method`.
	adjusted := mode == .Borrow
	if arg.is_receiver {
		// A receiver's mode is implicit, so an `inout` one costs `RANK_ADJUST`
		// instead of needing a match, and a consuming one takes an owned receiver
		// as it is.
		if mode == .Move {
			if !expression_is_owned_argument(arg.expr) {
				return RANK_NONE
			}
		} else if _, moved := arg.expr.(^Expr_Move); moved {
			return RANK_NONE
		} else if mode == .Inout && !is_inout_place(k, arg.expr) {
			// design.md "Receiver forms": `self: inout` borrows the caller's variable.
			return RANK_NONE
		}
		adjusted ||= mode == .Inout
	} else if (mode == .Inout) != (arg.mode == .Inout) || (mode == .Move && !expression_is_owned_argument(arg.expr)) {
		return RANK_NONE
	}
	if arg.type == param {
		return adjusted ? RANK_ADJUST : RANK_EXACT
	}
	// design.md "Parameter semantics and ABI lowering": the callee writes the
	// caller's variable itself, so no conversion may stand between them.
	if mode == .Inout && !arg.is_receiver {
		return RANK_NONE
	}
	// design.md "Receiver forms": `Type.method(&value)` names the receiver
	// `self: ^T` receives.
	if mode == .Borrow && !arg.is_receiver && pointer_to_element(k.c, arg.type) == param {
		return RANK_ADJUST
	}
	if !assignable(k.c, arg.type, param) {
		// design.md "Implicit type conversions": a named procedure or a procedure
		// literal takes a distinct procedure type.
		return procedure_constant_converts(k.c, arg.expr, param) ? RANK_BUILTIN : RANK_NONE
	}
	if type_is_untyped(k.c, arg.type) {
		if !constant_fits(k.c, arg, param) {
			return RANK_NONE
		}
		return constant_conversion_preserves_kind(k.c, arg.type, param) ? RANK_CONST_KIND : RANK_BUILTIN
	}
	return carrier_weakens_to(k.c, arg.type, param) ? RANK_ADJUST : RANK_BUILTIN
}

// design.md "Variadic parameters": a value a `..dyn I` pack views ranks as a
// built-in conversion, at the default type of an untyped constant.
@(private = "file")
variadic_view_rank :: proc(k: ^Checker, arg: Arg_Info, element: Type_Id) -> int {
	if arg.waiting || arg.mode == .Inout || !variadic_view_accepts(k.c, arg.type, element) {
		return RANK_NONE
	}
	concrete := arg.type
	if type_is_untyped(k.c, concrete) {
		concrete = default_type(k.c, concrete)
		if !constant_fits(k.c, arg, concrete) {
			return RANK_NONE
		}
	}
	return variadic_view_satisfied(k, concrete, element, arg.span) ? RANK_BUILTIN : RANK_NONE
}

// design.md "Operator lookup and overload resolution": a value a `..^T` pack borrows
// ranks as a borrow, an unfixed constant as its conversion to `T`, and a spread
// lending its elements as that spread into a `..T` pack would. Tie-breaker 2 then
// prefers a candidate that lends fewer arguments.
@(private = "file")
variadic_lend_rank :: proc(k: ^Checker, arg: Arg_Info, element, want: Type_Id) -> int {
	pointee, lends := variadic_lent_pointee(k.c, element)
	if !lends || arg.waiting || arg.mode == .Inout {
		return RANK_NONE
	}
	if arg.mode == .Spread {
		lent, spread_lends := variadic_spread_type(k.c, arg.type, want)
		return spread_lends ? argument_rank(k, arg, lent, .Value) : RANK_NONE
	}
	if !variadic_lend_accepts(k.c, arg.type, element, pointee) {
		return RANK_NONE
	}
	return type_is_untyped(k.c, arg.type) ? argument_rank(k, arg, pointee, .Value) : RANK_ADJUST
}

// ----------------------------------------------------------------- candidates --

// The arguments a method call writes, or that a procedure takes from it: its receiver is
// not one to count.
@(private = "file")
receivers :: proc(args: []Arg_Info) -> int {
	return len(args) > 0 && args[0].is_receiver ? 1 : 0
}

arity_reason :: proc(count: int, args: []Arg_Info) -> string {
	taken := count - receivers(args)
	return fmt.tprintf("it takes %d argument%s, found %d", taken, taken == 1 ? "" : "s", len(args) - receivers(args))
}

// design.md "`@(c_vararg)`": why an argument past the fixed parameters cannot be
// passed, or "" when it can.
@(private = "file")
c_vararg_rejection :: proc(k: ^Checker, arg: Arg_Info) -> string {
	switch {
	case arg.mode == .Spread:
		return "a C-variadic call cannot spread"
	case arg.mode == .Inout:
		return "a C-variadic argument is passed by value, so it cannot be `inout`"
	case arg.waiting:
		return "a C-variadic argument needs a concrete type"
	}
	concrete := type_is_untyped(k.c, arg.type) ? default_type(k.c, arg.type) : arg.type
	if concrete == INVALID_TYPE {
		return "a C-variadic argument needs a concrete type"
	}
	// An unfixed constant crosses at its default type, which has to hold it.
	if concrete != arg.type && !constant_fits(k.c, arg, concrete) {
		return fmt.tprintf("the constant does not fit `%s`, the type it is passed as", type_name(k.c, concrete))
	}
	_, why := foreign_abi_safe(k.c, concrete)
	return why
}

@(private = "file")
argument_mismatch_reason :: proc(c: ^Compiler, index: int, found, want: Type_Id) -> string {
	return fmt.tprintf(
		"argument %d is `%s` where `%s` is wanted",
		index + 1,
		type_name_alloc(c, found, context.temp_allocator),
		type_name_alloc(c, want, context.temp_allocator),
	)
}

// Why a candidate cannot take `arg`, which ranked `RANK_NONE` against `want`.
@(private = "file")
rejection_reason :: proc(k: ^Checker, arg: Arg_Info, index: int, want: Type_Id, mode: Param_Mode) -> string {
	if !arg.is_receiver && (mode == .Inout) != (arg.mode == .Inout) {
		format := "it does not take argument %d by `inout`"
		if mode == .Inout {
			format = arg.waiting ? "it takes argument %d by `inout`, which needs a place" : "it takes argument %d by `inout`; write `inout` at the call site"
		}
		return fmt.tprintf(format, index + 1)
	}
	if _, moved := arg.expr.(^Expr_Move); moved && arg.is_receiver && mode != .Move {
		return "it borrows its receiver, so `move(...)` gives away more than it takes"
	}
	if arg.is_receiver && mode == .Inout && !is_inout_place(k, arg.expr) {
		return "it takes its receiver by `inout`, and this receiver is not a place the call may write"
	}
	// A wrong type is the reason whatever the mode, since `move(...)` would not
	// change it.
	if mode == .Move && !expression_is_owned_argument(arg.expr) && argument_rank(k, arg, want, .Value) != RANK_NONE {
		// design.md "Union argument expansion": a place lends its payload, and
		// moving the operand is what gives it up.
		if payload, expanded := arg.expr.(^Expr_Ident); expanded && payload.name == DISPATCH_PAYLOAD {
			return "it takes the payload by `move`, and a place lends it; this is written `..move(...)`"
		}
		if arg.is_receiver {
			return "it consumes its receiver, which is written `move(...)`"
		}
		return fmt.tprintf(
			"it takes argument %d by `move`, which is written `move(...)`%s",
			index + 1, copy_spelling_advice(k.c, arg.expr),
		)
	}
	return argument_mismatch_reason(k.c, index, arg.type, want)
}

@(private = "file")
rejection_text :: proc(k: ^Checker, cand: Candidate) -> string {
	switch why in cand.reason {
	case string:
		return why
	case Rejected_Arity:
		return arity_reason(why.count, cand.args)
	case Rejected_Argument:
		return rejection_reason(k, cand.args[why.index], why.index - receivers(cand.args), why.want, why.mode)
	case Rejected_Name:
		format := why.twice ? "`%s` is given twice" : "it has no parameter named `%s`"
		return fmt.tprintf(format, identifier_text(k.c, why.name))
	case Rejected_C_Vararg:
		return fmt.tprintf("argument %d: %s", why.index - receivers(cand.args) + 1, why.why)
	}
	return "it is not viable here"
}

// Places, ranks, and records why a rejected candidate is rejected.
build_candidate :: proc(k: ^Checker, symbol_id: Symbol_Id, args: []Arg_Info, site: Span) -> Candidate {
	if template := generic_template_for(k, symbol_id); template != nil && template.kind == .Procedure {
		return build_generic_candidate(k, template, args, site)
	}
	cand := Candidate {
		symbol = symbol_id,
		args   = args,
		ranks  = make([]int, len(args), context.temp_allocator),
		slots  = make([]int, len(args), context.temp_allocator),
	}
	sym := symbol_of(k.c, symbol_id)
	if sym == nil {
		cand.reason = "this name is not a procedure"
		return cand
	}
	if sym.proc_type == INVALID_TYPE && sym.decl != nil {
		sym = member_with_signature(k, symbol_id)
		if signature_pending(sym) {
			cand.reason = "its signature depends on this call"
			return cand
		}
	}
	info := type_of(k.c, sym.proc_type)
	if info == nil || info.kind != .Proc {
		cand.reason = "this name is not a procedure"
		return cand
	}

	count := len(sym.params)
	cand.filled = make([]bool, count, context.temp_allocator)
	// Trailing values rank against the pack element; spreads rank against the pack.
	pack := variadic_parameter_index(info)
	element := INVALID_TYPE
	if pack >= 0 {
		element = slice_element(k.c, sym.params[pack])
	}
	cand.variadic = pack >= 0 || info.c_vararg
	named := false
	in_pack := false
	for arg, index in args {
		slot := index
		if arg.name != INVALID_IDENTIFIER {
			// As `bind_c_vararg_arguments` binds them (design.md "`@(c_vararg)`").
			if in_pack || info.c_vararg {
				cand.reason = info.c_vararg ? "a C-variadic call takes positional arguments only" : "a variadic argument cannot be named"
				return cand
			}
			named = true
			slot = parameter_slot_named(k.c, sym, arg.name)
			if slot < 0 || cand.filled[slot] {
				cand.reason = Rejected_Name{arg.name, slot >= 0}
				return cand
			}
		} else if named {
			cand.reason = "a positional argument cannot follow a named one"
			return cand
		} else if pack >= 0 && (in_pack || slot >= pack || arg.mode == .Spread) {
			// As `bind_variadic_arguments` places them: the first spread ends the
			// fixed parameters, which any omitted ones then fill as defaults.
			in_pack = true
			slot = pack
		} else if info.c_vararg && slot >= count {
			if why := c_vararg_rejection(k, arg); why != "" {
				cand.reason = Rejected_C_Vararg{index, why}
				return cand
			}
			cand.slots[index] = -1
			cand.ranks[index] = RANK_BUILTIN
			continue
		} else if slot >= count {
			cand.reason = Rejected_Arity{count}
			return cand
		}
		cand.filled[slot] = true
		cand.slots[index] = slot
		mode := proc_parameter_mode(k.c, sym.proc_type, slot)
		want := sym.params[slot]
		if slot == pack {
			if arg.name != INVALID_IDENTIFIER {
				cand.reason = "a variadic argument cannot be named"
				return cand
			}
			mode = .Value
			want = arg.mode == .Spread ? sym.params[pack] : element
		} else if arg.mode == .Spread {
			cand.reason = "`..` spreads into a variadic parameter"
			return cand
		}
		rank := argument_rank(k, arg, want, mode)
		if rank == RANK_NONE && slot == pack && arg.mode != .Spread {
			rank = variadic_view_rank(k, arg, element)
		}
		if rank == RANK_NONE && slot == pack {
			rank = variadic_lend_rank(k, arg, element, want)
			if rank != RANK_NONE {
				cand.lent += 1
			}
		}
		if rank == RANK_NONE {
			cand.reason = Rejected_Argument{index, want, mode}
			return cand
		}
		cand.ranks[index] = rank
		// `argument_rank` lets only an owned argument reach a `move` parameter, or
		// one that waits, which takes no part in choosing.
		if mode == .Move && !arg.waiting {
			cand.consumed += 1
		}
	}

	for slot in 0 ..< count {
		if cand.filled[slot] || slot == pack {
			continue
		}
		if slot >= len(sym.param_defaults) || sym.param_defaults[slot] == nil {
			cand.reason = Rejected_Arity{count}
			return cand
		}
		cand.omitted += 1
	}
	cand.viable = true
	return cand
}

// The index in the written call of the runtime argument at `runtime`, given
// which written arguments are compile-time ones.
@(private = "file")
written_argument_index :: proc(compile_time: []bool, runtime: int) -> int {
	remaining := runtime
	for is_compile_time, index in compile_time {
		if is_compile_time {
			continue
		}
		if remaining == 0 {
			return index
		}
		remaining -= 1
	}
	return runtime
}

// Instantiates and ranks a generic signature without checking its body.
@(private = "file")
build_generic_candidate :: proc(k: ^Checker, template: ^Generic_Template, args: []Arg_Info, site: Span) -> Candidate {
	if template_rejected(k, template) {
		return Candidate{symbol = template.symbol, args = args, template = template, broken = true}
	}
	inference := infer_generic_arguments(k, template, args, site)
	if !inference.ok {
		return Candidate {
			symbol       = template.symbol,
			args         = args,
			reason       = inference.reason,
			unbound_wait = inference.unbound_wait,
			waiting_arg  = inference.waiting_arg,
		}
	}
	instance, made := instantiate_generic(k, template, inference.bindings, inference.scope, NO_SPAN, report = false)
	if !made {
		reason, broken := "its `where` bounds are not satisfied by these arguments", false
		if instance != nil && instance.rejection.message != "" {
			reason, broken = instance.rejection.message, true
		} else if instance != nil && instance.failed_bound != nil {
			reason = failed_bound_reason(k, template, instance)
		}
		return Candidate {
			symbol   = template.symbol,
			args     = args,
			reason   = reason,
			broken   = broken,
			template = template,
			bindings = inference.bindings,
			scope    = inference.scope,
		}
	}
	cand := build_candidate(k, instance.symbol, inference.runtime_args, site)
	// A rejected argument is reported by its place in the written call, among the
	// compile-time arguments inference took out.
	#partial switch &why in cand.reason {
	case Rejected_Argument:
		why.index = written_argument_index(inference.compile_time, why.index)
		cand.args = args
	case Rejected_C_Vararg:
		why.index = written_argument_index(inference.compile_time, why.index)
	}
	if cand.viable {
		ordering := make([]int, len(args), context.temp_allocator)
		runtime_index := 0
		for arg, index in args {
			if inference.compile_time[index] {
				rank := argument_rank(k, arg, inference.compile_targets[index], .Value)
				if rank == RANK_NONE {
					cand.viable = false
					cand.reason = argument_mismatch_reason(k.c, index - receivers(args), arg.type, inference.compile_targets[index])
					break
				}
				ordering[index] = rank
				continue
			}
			ordering[index] = cand.ranks[runtime_index]
			runtime_index += 1
		}
		cand.ranks = ordering
	}
	if cand.viable {
		cand.template = template
	}
	cand.parametric = true
	cand.omitted += inference.compile_omitted
	cand.instance = instance
	cand.compile_time = inference.compile_time
	return cand
}

// ------------------------------------------------------------------ ordering --

// -1: a wins, 1: b wins, 0: equal, 2: crossed and ambiguous.
@(private = "file")
compare_vectors :: proc(a, b: []int) -> int {
	a_better, b_better := false, false
	for value, index in a {
		if value < b[index] {
			a_better = true
		} else if value > b[index] {
			b_better = true
		}
	}
	switch {
	case a_better && b_better:
		return 2
	case a_better:
		return -1
	case b_better:
		return 1
	}
	return 0
}

// Returns -1 when a wins, 1 when b wins, or 0 when still tied. Ownership comes
// first, so a temporary or `move(...)` reaches a consuming member whatever the
// members' shapes (design.md tie-breaker 1).
@(private = "file")
tie_break :: proc(k: ^Checker, a, b: ^Candidate) -> int {
	if a.consumed != b.consumed {
		return a.consumed > b.consumed ? -1 : 1
	}
	if a.variadic != b.variadic {
		return a.variadic ? 1 : -1
	}
	// A pack that copies beats one that lends.
	if a.lent != b.lent {
		return a.lent < b.lent ? -1 : 1
	}
	if a.omitted != b.omitted {
		return a.omitted < b.omitted ? -1 : 1
	}
	if a.parametric != b.parametric {
		return a.parametric ? 1 : -1
	}
	if !a.parametric {
		return 0
	}
	#partial switch pattern_relations(argument_patterns(k, a), argument_patterns(k, b)) {
	case .Left:  return -1
	case .Right: return 1
	}
	return 0
}

// The written parameter type each of the call's arguments fills, which
// tie-breaker 5 compares, or nil where none takes part: a `$` parameter's is
// concrete, and an argument that waits chooses nothing (design.md "Arguments
// typed after inference").
@(private = "file")
argument_patterns :: proc(k: ^Checker, cand: ^Candidate) -> []Expr {
	patterns := make([]Expr, len(cand.compile_time), context.temp_allocator)
	runtime := runtime_parameter_patterns(k, cand.template)
	next := 0
	for compile_time, index in cand.compile_time {
		if compile_time {
			continue
		}
		slot := cand.slots[next]
		if slot >= 0 && slot < len(runtime) && !cand.args[next].waiting {
			patterns[index] = runtime[slot]
		}
		next += 1
	}
	return patterns
}

@(private = "file")
candidate_better :: proc(k: ^Checker, a, b: ^Candidate) -> bool {
	switch compare_vectors(a.ranks, b.ranks) {
	case -1:
		return true
	case 1, 2:
		return false
	}
	return tie_break(k, a, b) == -1
}

// ------------------------------------------------------------------- entry --

// `description` names the construct in diagnostics. Selection reads only the
// arguments; a destination type checks the chosen result afterwards and never
// selects (design.md "Operator lookup and overload resolution").
resolve_overload :: proc(
	k: ^Checker,
	span: Span,
	description: string,
	members: []Symbol_Id,
	args: []Arg_Info,
) -> (Candidate, bool) {
	return choose_candidate(k, span, description, members, form_candidates(k, members, args, span), args)
}

// `site` is the call's, which an omitted `$` default's `caller_location()` names.
form_candidates :: proc(k: ^Checker, members: []Symbol_Id, args: []Arg_Info, site: Span) -> []Candidate {
	all := make([]Candidate, len(members), context.temp_allocator)
	for member, index in members {
		all[index] = build_candidate(k, member, args, site)
	}
	return all
}

// The best of `all`, formed from `members` against `args`.
choose_candidate :: proc(
	k: ^Checker,
	span: Span,
	description: string,
	members: []Symbol_Id,
	all: []Candidate,
	args: []Arg_Info,
) -> (Candidate, bool) {
	if len(members) == 0 {
		errorf(k.c, span, "L0392", "%s has no overloads", description)
		return Candidate{}, false
	}
	if !candidates_viable(all) {
		report_no_match(k, span, description, all, args, members)
		return Candidate{}, false
	}

	maximal := make([dynamic]int, 0, len(all), context.temp_allocator)
	for &cand, index in all {
		if !cand.viable {
			continue
		}
		dominated := false
		for &other, other_index in all {
			if other.viable && other_index != index && candidate_better(k, &other, &cand) {
				dominated = true
				break
			}
		}
		if !dominated {
			append(&maximal, index)
		}
	}
	if len(maximal) == 1 {
		chosen := all[maximal[0]]
		promote_generic_instance(k, chosen.instance, span)
		return chosen, true
	}
	report_ambiguity(k, span, description, all, maximal[:])
	return Candidate{}, false
}

// Ambiguity counts as viable so syntax fallbacks do not hide it.
candidates_viable :: proc(all: []Candidate) -> bool {
	for cand in all {
		if cand.viable {
			return true
		}
	}
	return false
}

candidates_broken :: proc(all: []Candidate) -> bool {
	for cand in all {
		if cand.broken {
			return true
		}
	}
	return false
}

// ---------------------------------------------------------------- diagnostics --

@(private = "file")
report_no_match :: proc(
	k: ^Checker, span: Span, description: string, all: []Candidate, args: []Arg_Info, members: []Symbol_Id,
) {
	// An argument or a candidate that was rejected already explains the call.
	// An argument still to be typed has no type at all.
	for arg in args {
		if arg.type != INVALID_TYPE && part_was_rejected(k.c, arg.type) {
			return
		}
	}
	for cand in all {
		if cand.template != nil && cand.template.rejected {
			return
		}
		if why, rejected := cand.reason.(Rejected_Argument); rejected && part_was_rejected(k.c, why.want) {
			return
		}
	}
	// design.md "Arguments typed after inference": a sole generic reports at the
	// waiting argument that alone could bind a `$` name.
	if len(all) == 1 && all[0].unbound_wait {
		errorf(k.c, args[all[0].waiting_arg].span, "L0385", "%s", rejection_text(k, all[0]))
		return
	}
	// design.md "Parameter semantics and ABI lowering": a sole candidate reports
	// an `inout` argument of another type as a direct call does, at the argument.
	if len(all) == 1 {
		if why, rejected := all[0].reason.(Rejected_Argument); rejected {
			arg := all[0].args[why.index]
			// A receiver that is no place to write is reported as that, too, unless
			// it is `move(...)`, which a borrowing member refuses for being one.
			_, moved := arg.expr.(^Expr_Move)
			if why.mode == .Inout && (arg.mode == .Inout || arg.is_receiver && !moved && !is_inout_place(k, arg.expr)) {
				check_bound_argument_mode(k, arg.expr, why.want, .Inout, "an `inout` argument")
				return
			}
		}
	}
	// A sole rejected generic can report its precise failed bound.
	if len(all) == 1 && all[0].template != nil {
		instantiate_generic(k, all[0].template, all[0].bindings, all[0].scope, span, report = true)
		return
	}
	// One the instantiation limit stopped, which is reported, may have been the one.
	if k.c.instantiation_limit_hit {
		for cand in all {
			if cand.template == nil {
				continue
			}
			if _, formed := cached_instance(k.c, cand.template.symbol, cand.bindings); !formed {
				return
			}
		}
	}
	errorf(k.c, span, "L0392", "no overload of %s applies to these arguments", description)
	for cand in all {
		sym := symbol_of(k.c, cand.symbol)
		if sym == nil {
			continue
		}
		add_notef(
			k.c,
			sym.span,
			"`%s` does not apply: %s",
			identifier_text(k.c, sym.name),
			rejection_text(k, cand),
		)
		if why, rejected := cand.reason.(Rejected_Argument); rejected {
			note_types_named_alike(k.c, cand.args[why.index].type, why.want)
		}
		if _, counted := cand.reason.(Rejected_Arity); counted && len(cand.args) == 2 && sym.container_op == .Sort {
			add_notef(k.c, NO_SPAN, "`core:slice` sorts by an order of your own: `slice.sort_by(values[mut :], less)`")
		}
	}
	note_mutable_slice_arguments(k, span, args, members)
}

// design.md "Slices": a read-only `a[lo:hi]` passed where an overload wants a
// `[]mut T` is the usual reason none applies, so say so when the mutable
// slice would have selected one.
@(private = "file")
note_mutable_slice_arguments :: proc(k: ^Checker, span: Span, args: []Arg_Info, members: []Symbol_Id) {
	for arg, index in args {
		sliced, is_slice := arg.expr.(^Expr_Slice)
		if !is_slice || sliced.mutable || type_kind(k.c, arg.type) != .Slice || slice_is_mutable(k.c, arg.type) {
			continue
		}
		strengthened := slice.clone(args, context.temp_allocator)
		strengthened[index].type = slice_of(k.c, type_of(k.c, arg.type).element, mutable = true)
		for member in members {
			if build_candidate(k, member, strengthened, span).viable {
				note_mutable_slicing(k, arg.expr, arg.type, strengthened[index].type)
				break
			}
		}
	}
}

@(private = "file")
report_ambiguity :: proc(k: ^Checker, span: Span, description: string, all: []Candidate, maximal: []int) {
	errorf(k.c, span, "L0391", "%s is ambiguous here: %d candidates are equally good", description, len(maximal))
	for index in maximal {
		sym := symbol_of(k.c, all[index].symbol)
		// design.md "Operator lookup and overload resolution": signatures, not
		// rank vectors.
		add_notef(
			k.c,
			sym.span,
			"candidate `%s`: `%s`",
			identifier_text(k.c, sym.name),
			type_name(k.c, sym.proc_type),
		)
	}
	add_notef(k.c, NO_SPAN, "%s", failing_tie_breaker(all, maximal))
}

@(private = "file")
failing_tie_breaker :: proc(all: []Candidate, maximal: []int) -> string {
	// Crossing is symmetric, so each pair is asked once.
	for index, position in maximal {
		for other in maximal[position + 1:] {
			if compare_vectors(all[index].ranks, all[other].ranks) == 2 {
				return "each of these converts a different argument better than the others, which is ambiguous by design; call the one you want by name, or give the arguments the types it declares"
			}
		}
	}
	return "no candidate is more specialized than the others; call the one you want by name, or give the arguments the types it declares"
}
