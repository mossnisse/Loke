// Checked extractions and the typed failure protocol.
package lokec

import "core:fmt"
import "core:strings"

// ----------------------------------------------------- failure operators --

Fallible :: struct {
	union_type:   Type_Id,
	failure:      int,
	success:      int,
	failure_type: Type_Id,
	success_type: Type_Id,
}

// Whether a failure payload propagates as a view of its source, which then has
// to outlive the result (design.md "or_return operator"). A `dyn proc` views a
// capture value where it is, and holds a procedure as its own data word.
failure_assignment_borrows :: proc(c: ^Compiler, from, into: Type_Id) -> bool {
	return type_views_as(c, from, into) ||
		from != into && dyn_proc_signature(c, into) != INVALID_TYPE && underlying_kind(c, from) != .Proc
}

fallible_of :: proc(c: ^Compiler, type: Type_Id) -> (Fallible, bool) {
	info := underlying_info(c, type)
	if info == nil || info.kind != .Union || !info.failure_designated {
		return Fallible{}, false
	}
	failure := info.failure_variant
	success := 1 - failure
	return Fallible {
		union_type = type,
		failure = failure,
		success = success,
		failure_type = info.variants[failure],
		success_type = info.variants[success],
	}, true
}

// design.md "Anonymous unions": one carries no attributes, so no alternative
// is its failure.
@(private = "file")
note_anonymous_union_is_data :: proc(k: ^Checker, type: Type_Id, span: Span) {
	if info := underlying_info(k.c, type); info != nil && info.anonymous_union {
		add_notef(
			k.c, span,
			"an anonymous union is plain data; a failure is a `Result`, an `Option`, or a named union with `@(failure=name)`",
		)
	}
}

// What takes the place of a second result that says whether there is a first.
note_optional_replacement :: proc(k: ^Checker, e: Expr) {
	if info := underlying_info(k.c, expr_base(e).type); info != nil && info.failure_designated {
		note_held_value(k.c, expr_base(e).type)
		return
	}
	if index, is_index := e.(^Expr_Index); is_index && index.operand != nil && index.resolution.kind != .User_Operator &&
	   type_is_map(k.c, expr_base(index.operand).type) && !index.map_inserts {
		add_notef(k.c, expr_span(e), "`m[key]` reads one value; `m.lookup_value(key)` yields `Option(V)`")
	}
}

// design.md "The failure protocol and `@(failure=)`", in the words of a report.
@(private = "file")
FALLIBLE :: "an `Option`, a `Result`, or another union with a failure variant"

check_or_else :: proc(k: ^Checker, v: ^Expr_Or_Else) {
	if check_expr(k, v.value) == INVALID_TYPE {
		return
	}
	shape, is_fallible := fallible_of(k.c, expr_base(v.value).type)
	if !is_fallible {
		errorf(
			k.c,
			expr_span(v.value),
			"L0428",
			"`or_else` needs " + FALLIBLE + " on its left, found `%s`",
			type_name(k.c, expr_base(v.value).type),
		)
		note_optional_replacement(k, v.value)
		note_anonymous_union_is_data(k, expr_base(v.value).type, expr_span(v.value))
		return
	}
	// design.md "or_else expression": a payloadless success yields `Unit`.
	payload := payload_value_type(k.c, shape.success_type)
	v.borrows = expr_base(v.value).value_category == .Place
	if v.borrows && type_clone_disabled(k.c, payload) {
		report_move_only_copy(k, v.value, expr_span(v.value), payload, "`or_else` cannot copy it out of a place")
		return
	}
	if v.borrows {
		contribute_lifecycle_members(k, payload)
	}
	// design.md "or_else expression": a failure that leaves supplies no value.
	if v.exit != nil {
		if !check_or_else_exit(k, v) {
			return
		}
	} else {
		if !check_value_expr(k, v.fallback, payload, .Supply) {
			return
		}
		v.fallback_clone = classify_costed_copy(k, v.fallback, payload, .Or_Else_Fallback)
		if type_clone_disabled(k.c, payload) && expression_is_borrowed_place(v.fallback) {
			return
		}
	}
	// design.md "Operator ownership": a place operand's success payload is
	// copied out, and only that copy is reported.
	if v.borrows {
		record_copy(k, .Or_Else, expr_span(v.value), v.value, payload)
	}
	v.type = payload
}

// ----------------------------------------------------------- or_return --

check_or_return :: proc(k: ^Checker, v: ^Expr_Postfix) {
	if k.proc_literal == nil {
		errorf(k.c, v.op_span, "L0429", "`or_return` is only valid inside a procedure")
		return
	}
	if k.in_default {
		errorf(k.c, v.op_span, "L0429", "`or_return` cannot appear in a parameter's default, which is evaluated for the call")
		return
	}
	if k.in_defer {
		errorf(k.c, v.op_span, "L0429", "`or_return` cannot appear inside a deferred statement")
		return
	}
	if check_expr(k, v.operand) == INVALID_TYPE {
		return
	}
	base := expr_base(v.operand)
	shape, is_fallible := fallible_of(k.c, base.type)
	if !is_fallible {
		errorf(
			k.c,
			v.op_span,
			"L0429",
			"`or_return` needs " + FALLIBLE + " on its left, found `%s`",
			type_name(k.c, base.type),
		)
		note_anonymous_union_is_data(k, base.type, v.op_span)
		return
	}
	target, has_target := or_return_target(k, v)
	if !has_target {
		return
	}
	if v.failure != nil {
		if !check_or_return_failure(k, v, shape, target) {
			return
		}
	} else if !check_propagated_payload(k, v, shape, target) {
		return
	}
	success := payload_value_type(k.c, shape.success_type)
	v.borrows = base.value_category == .Place
	if v.borrows {
		// A replacement leaves the error in its place, and a view reads it there,
		// so only a mapped or otherwise propagated one is copied out.
		stays := v.failure != nil ? !v.failure_maps : failure_assignment_borrows(k.c, shape.failure_type, target.failure_type)
		for candidate, index in ([2]Type_Id{shape.success_type, shape.failure_type}) {
			if candidate == TYPE_VOID || (index == 1 && stays) {
				continue
			}
			if type_clone_disabled(k.c, candidate) {
				report_move_only_copy(k, v.operand, v.op_span, candidate, "`or_return` cannot copy it out of a place")
				return
			}
			contribute_lifecycle_members(k, candidate)
		}
		// design.md "Operator ownership": the report names what may be copied out,
		// the whole fallible union unless the error stays.
		record_copy(k, .Or_Return, expr_span(v.operand), v.operand, stays ? success : base.type)
	}
	v.type = success
}

// design.md "The failure operand": builds `v.failure_exit`, the `return` a failure takes.
@(private = "file")
check_or_return_failure :: proc(k: ^Checker, v: ^Expr_Postfix, shape, target: Fallible) -> bool {
	into := target.failure_type
	if into == TYPE_VOID {
		errorf(
			k.c, expr_span(v.failure), "L0429",
			"`%s.%s` carries nothing, so this `or_return` takes no failure operand",
			type_name(k.c, k.result_type), union_variant_name(k.c, k.result_type, target.failure),
		)
		if shape.failure_type == TYPE_VOID {
			add_notef(k.c, v.op_span, "this failure carries nothing either: write `%s or_return`", source_excerpt(k.c, v.operand))
		} else {
			note_discarded_error(k, v, target)
		}
		return false
	}
	from := shape.failure_type
	span := expr_span(v.failure)
	payload, constructs := or_return_constructs(k, v.failure, into)
	if constructs && (from == TYPE_VOID || !assignable(k.c, from, payload)) {
		errorf(
			k.c, span, "L0429", "`.%s` wraps `%s`, but this failure carries %s",
			v.failure.(^Expr_Selector).name.text, type_name(k.c, payload),
			from == TYPE_VOID ? "nothing" : fmt.tprintf("`%s`", type_name(k.c, from)),
		)
		if from != TYPE_VOID {
			note_union_widening(k, span, from, payload)
		}
		return false
	}
	replaces := !constructs && or_return_replaces(k, v.failure, into)
	// A failure that carries nothing takes only a replacement, so anything else
	// is checked as one and reports what is wrong with it.
	v.failure_maps = !replaces && from != TYPE_VOID
	value := v.failure
	if v.failure_maps {
		error := new(Expr_Propagated_Error, k.c.semantic_allocator)
		error.span = span
		error.owner = v
		value = synth_call(k.c, v.failure, {error}, span)
	}
	v.failure_exit = failure_return(k, target, value, span)
	errors := k.c.error_count
	check_stmt(k, v.failure_exit)
	if k.c.error_count == errors {
		return true
	}
	if !replaces && !v.failure_maps && expr_base(v.failure).type != INVALID_TYPE {
		add_notef(
			k.c, span, "`%s.%s` carries no error to map; write the failure to return instead",
			type_name(k.c, shape.union_type), union_variant_name(k.c, shape.union_type, shape.failure),
		)
	}
	// `f() or_return.len()` reads `.len()` as the operand.
	if operand := expr_span(v.operand); span.lo == v.op_span.hi && operand.file == span.file {
		written := source_excerpt(k.c, v.failure)
		add_notef(
			k.c, span, "after `or_return`, `%s` is its failure operand; to reach the success payload, write `(%s or_return)%s`",
			written, source_excerpt(k.c, v.operand), written,
		)
	}
	return false
}

// Says how `v`'s error is dropped on the way into a result whose failure carries none:
// a bare `or_return` never does (design.md "The failure operand").
@(private = "file")
note_discarded_error :: proc(k: ^Checker, v: ^Expr_Postfix, target: Fallible) {
	// `return` takes the rest of a larger expression as its value.
	rest := strings.trim_left_space(k.c.sources[v.span.file].text[v.span.hi:])
	open, close := "", ""
	if rest != "" && strings.index_byte(";,)]}", rest[0]) < 0 {
		open, close = "(", ")"
	}
	add_notef(
		k.c, v.op_span, "to discard the error, write `%s%s or_else return .%s%s`",
		open, source_excerpt(k.c, v.operand), union_variant_name(k.c, target.union_type, target.failure), close,
	)
}

// `return .failure(value);`, for the caller to check as the `return` it is.
@(private = "file")
failure_return :: proc(k: ^Checker, target: Fallible, value: Expr, span: Span) -> ^Stmt_Return {
	wrap := synth_call(k.c, variant_selector(k, target.union_type, target.failure, span), {value}, span)
	return synth_return(k.c, synth_return_value(k.c, wrap, span), span)
}

// The payload of `.name` when it names a variant of the failure payload type
// that carries one: its constructor wraps the error (design.md "Constructing a
// variant").
@(private = "file")
or_return_constructs :: proc(k: ^Checker, failure: Expr, into: Type_Id) -> (payload: Type_Id, constructs: bool) {
	selector, is_selector := failure.(^Expr_Selector)
	if !is_selector || selector.operand != nil || !type_is_union(k.c, into) {
		return INVALID_TYPE, false
	}
	index := union_index_of(k.c, into, selector.name.text)
	if index < 0 {
		return INVALID_TYPE, false
	}
	payload = union_variant_payload(k.c, into, index)
	return payload, payload != TYPE_VOID && payload != k.c.unit_type
}

// Whether the failure operand is a value of the failure payload type, decided on
// a probe of a copy so the real operand is checked once, in its role.
@(private = "file")
or_return_replaces :: proc(k: ^Checker, failure: Expr, into: Type_Id) -> bool {
	#partial switch v in failure {
	case ^Expr_Literal, ^Expr_Composite:
		return true
	case ^Expr_Selector:
		if v.operand == nil {
			return true
		}
	}
	probe := begin_probe(k.c)
	defer end_probe(k.c, probe)
	trial := clone_expr(k.c, failure)
	errors := k.c.error_count
	type := check_single_expr(k, trial, into)
	return k.c.error_count == errors && type != INVALID_TYPE && expr_assignable(k.c, trial, into)
}

// The least result that holds the failure of `v`'s operand.
@(private = "file")
or_return_result_text :: proc(k: ^Checker, v: ^Expr_Postfix) -> string {
	shape, _ := fallible_of(k.c, expr_base(v.operand).type)
	return shape.failure_type == TYPE_VOID ? "`Option(T)`" : fmt.tprintf("`Status(%s)`", type_name(k.c, shape.failure_type))
}

// The procedure's result a failure is returned as, or a report that it has none.
@(private = "file")
or_return_target :: proc(k: ^Checker, v: ^Expr_Postfix) -> (Fallible, bool) {
	if k.result_type == INVALID_TYPE {
		errorf(k.c, v.op_span, "L0429", "`or_return` returns the failure to the caller, and this procedure returns nothing")
		add_notef(
			k.c, NO_SPAN, "handle the failure here with `or_else` or a `switch`, or give the procedure a result that can hold it, such as %s",
			or_return_result_text(k, v),
		)
		return Fallible{}, false
	}
	target, target_fallible := fallible_of(k.c, k.result_type)
	if !target_fallible {
		errorf(
			k.c,
			v.op_span,
			"L0429",
			"`or_return` needs this procedure to return " + FALLIBLE + ", found `%s`",
			type_name(k.c, k.result_type),
		)
		return target, false
	}
	// design.md "`inout` results": the result is a place, and a failure is a value.
	if k.result_inout {
		errorf(
			k.c, v.op_span, "L0429",
			"`or_return` returns the failure as a value, and this procedure's result is `inout`, a place",
		)
		return target, false
	}
	return target, true
}

// A bare `or_return`: the operand's failure payload is the one returned.
@(private = "file")
check_propagated_payload :: proc(k: ^Checker, v: ^Expr_Postfix, shape, target: Fallible) -> bool {
	from := shape.failure_type
	into := target.failure_type
	returned := union_variant_name(k.c, target.union_type, target.failure)
	if from != TYPE_VOID && into == TYPE_VOID {
		errorf(
			k.c, v.op_span, "L0429", "this failure carries `%s`, and `%s.%s` carries nothing",
			type_name(k.c, from), type_name(k.c, target.union_type), returned,
		)
		note_discarded_error(k, v, target)
		return false
	}
	if from == TYPE_VOID && into != TYPE_VOID {
		errorf(
			k.c, v.op_span, "L0429", "this failure, `.%s`, carries nothing, and `%s.%s` needs `%s`",
			union_variant_name(k.c, shape.union_type, shape.failure), type_name(k.c, target.union_type), returned, type_name(k.c, into),
		)
		add_notef(k.c, v.op_span, "write the `%s` to return after `or_return`", type_name(k.c, into))
		return false
	}
	if from != into && !assignable(k.c, from, into) {
		errorf(
			k.c,
			v.op_span,
			"L0429",
			"the failure payload `%s` cannot be returned as `%s`",
			type_name(k.c, from),
			type_name(k.c, into),
		)
		note_union_widening(k, v.op_span, from, into)
		return false
	}
	// No expression names the payload for `materialize` to convert, so what it
	// would check and record of one is done here: a slice's elements are aligned,
	// and a `dyn proc` view needs its adapter or witness.
	if array_views_as(k.c, from, into) && underlying_kind(k.c, from) == .Array &&
	   reject_packed_place(k, v.operand, v.op_span, "slice") {
		return false
	}
	if signature := dyn_proc_signature(k.c, into); signature != INVALID_TYPE && from != into {
		record_proc_contract_check(k.c, from, signature, v.op_span)
		request_dyn_proc_view(k, from, into, v.op_span)
	}
	return true
}

// -------------------------------------------------------- success returns --

// design.md "One result": a body whose result is a fallible union whose
// success carries nothing or `Unit`, such as `Status(E)` or `Result(Unit, E)`,
// may reach its end, which returns that success. The `return` is appended, so
// every later phase sees the statement it means. Its span is empty, at the
// closing brace, so no query finds it.
implicit_success :: proc(k: ^Checker, literal: ^Expr_Proc, symbol: ^Symbol) -> bool {
	if literal.body == nil || !k.body.bare_success {
		return false
	}
	end := literal.body.span
	end.lo = max(end.hi, 1) - 1
	end.hi = end.lo
	exit := synth_return(k.c, bare_success_value(k, symbol.result, end), end)
	stmts := make([]Stmt, len(literal.body.stmts) + 1, k.c.semantic_allocator)
	copy(stmts, literal.body.stmts)
	stmts[len(stmts) - 1] = exit
	literal.body.stmts = stmts
	check_stmt(k, exit)
	return true
}

// The returned value that a body's bare success stands for, at an empty span.
bare_success_value :: proc(k: ^Checker, result: Type_Id, at: Span) -> ^Return_Value {
	shape, _ := fallible_of(k.c, result)
	return synth_return_value(k.c, variant_selector(k, result, shape.success, at), at)
}

// The unchecked `.name` of `result`'s variant `index`, as a compiler-written
// statement spells it. An empty `at` keeps it out of every query.
@(private = "file")
variant_selector :: proc(k: ^Checker, result: Type_Id, index: int, at: Span) -> ^Expr_Selector {
	return synth_selector(k.c, nil, union_variant_name(k.c, result, index), at)
}

// design.md "One result": whether a body may return its success by reaching
// its end or with `return;`. A payloadless success always may. A `Unit` one
// may when the result as written makes it `Unit`, so that a body generic over
// `Result(T, E)` means the same in an instance where `T` is `Unit` as in any
// other.
success_needs_no_value :: proc(k: ^Checker, scope: ^Scope, literal: ^Expr_Proc, symbol: ^Symbol) -> bool {
	if symbol.result_inout {
		return false
	}
	shape, fallible := fallible_of(k.c, symbol.result)
	if !fallible {
		return false
	}
	payload := shape.success_type
	if payload == TYPE_VOID {
		return true
	}
	if payload != k.c.unit_type {
		return false
	}
	result := literal.signature.result
	return result == nil || !success_names_generic(k, scope, result.type, shape.success)
}

// What a returned expression's form says it builds (design.md "Success
// returns"), decided before it has a type.
@(private = "file")
Return_Target :: enum u8 {
	// A variant construction or implicit selector: the whole result.
	Result,
	// A composite literal or an unfixed constant, from which no union is built.
	Payload,
	// An expression with a type of its own: the result when it is assignable.
	Either,
}

@(private = "file")
return_target :: proc(e: Expr) -> Return_Target {
	#partial switch v in e {
	case ^Expr_Selector:
		if v.operand == nil {
			return .Result
		}
	case ^Expr_Call:
		if is_implicit_selector(v.callee) {
			return .Result
		}
	case ^Expr_Cond:
		if return_target(v.then) == .Result || return_target(v.otherwise) == .Result {
			return .Result
		}
	case ^Expr_Composite, ^Expr_Literal:
		return .Payload
	}
	return .Either
}

// Checks a returned value against the result. In a procedure whose result is
// a fallible union with a success payload, a value that is not the whole
// result is checked against the payload, and the statement becomes the
// `.ok(value)` it stands for (design.md "Success returns").
check_returned_value :: proc(k: ^Checker, value: ^Return_Value) -> (ok: bool) {
	result := k.result_type
	e := value.expr
	target := return_target(e)
	shape, fallible := fallible_of(k.c, result)
	payload := fallible ? shape.success_type : TYPE_VOID
	failure := fallible ? shape.failure_type : TYPE_VOID
	// In a generic body the two payloads may be one type in some instance, so a
	// value meant as the error would become the success there.
	wraps := payload != TYPE_VOID && !(k.result_generic && failure != TYPE_VOID)
	expected := result if !wraps || target == .Result else payload
	unsettled := mark_returned_value(k, e, expected)
	written := e
	defer if ok && unsettled {
		settle_returned_value(k, written, expected)
	}
	if !wraps || target == .Result {
		errors := k.c.error_count
		if check_value_expr(k, e, result, .Return) {
			return true
		}
		if fallible && k.c.error_count > errors {
			note_success_return(k, e, shape, target, wraps)
		}
		return false
	}

	type := check_single_expr(k, e, payload)
	if type == INVALID_TYPE {
		return false
	}
	untyped := type_is_untyped(k.c, type)
	// A call that never returns stands in for any value, the result included.
	if call_diverges(k.c, e) {
		expr_base(e).type = result
		return materialize_value_expr(k, e, result, .Return)
	}
	if target == .Either && !untyped && assignable(k.c, type, result) {
		return materialize_value_expr(k, e, result, .Return)
	}
	success := union_variant_name(k.c, result, shape.success)
	if type == TYPE_UNTYPED_NIL {
		report_returned_nil(k, e, shape)
		return false
	}
	if !untyped && !expr_assignable(k.c, e, payload) {
		errorf(
			k.c, expr_span(e), "L0310",
			"cannot return `%s` from a procedure that returns `%s`: it is neither the result nor its `.%s` payload `%s`",
			type_name(k.c, type), type_name(k.c, result), success, type_name(k.c, payload),
		)
		note_success_return(k, e, shape, target, wraps)
		return false
	}
	if !materialize_value_expr(k, e, payload, .Return) {
		return false
	}
	e = transfer_sole_returned_name(k, e, payload)
	// design.md "Widening by label": what is copied is the value before widening.
	if expression_is_borrowed_place(e) && report_borrowed_move_only_return(k, e, copied_type(e, payload)) {
		return false
	}
	value.expr = wrap_returned_success(k, e, shape)
	return true
}

// design.md "Success returns": `nil` is never an implicit success, so `return
// nil;` cannot be read as absence and silently be `.some(nil)`. Only an unchecked
// address takes `nil`, so only there is the success a fix to suggest.
@(private = "file")
report_returned_nil :: proc(k: ^Checker, e: Expr, shape: Fallible) {
	result := k.result_type
	payload := shape.success_type
	success := union_variant_name(k.c, result, shape.success)
	// design.md "Constructing a variant": a failure with a payload takes it.
	failed := union_variant_name(k.c, result, shape.failure)
	if shape.failure_type != TYPE_VOID && shape.failure_type != k.c.unit_type {
		failed = fmt.tprintf("%s(value)", failed)
	}
	if type_accepts_nil(k.c, payload) {
		errorf(
			k.c, expr_span(e), "L0310",
			"`nil` does not build `.%s` implicitly: write `.%s(nil)` for a success, or `.%s` for the failure",
			success, success, failed,
		)
	} else {
		errorf(
			k.c, expr_span(e), "L0310",
			"`nil` is not a value of `%s`, the `.%s` payload: write `.%s` for the failure",
			type_name(k.c, payload), success, failed,
		)
		if shape.failure_type == TYPE_VOID {
			fix_with(k.c, expr_span(e), fmt.tprintf(".%s", failed))
		}
	}
}

// The checked `.ok(e)` a returned payload stands for.
@(private = "file")
wrap_returned_success :: proc(k: ^Checker, e: Expr, shape: Fallible) -> Expr {
	result := k.result_type
	at := expr_span(e)
	at.hi = at.lo
	callee := variant_selector(k, result, shape.success, at)
	call := synth_call(k.c, callee, {e}, at)
	call.args[0].span = expr_span(e)
	check_union_variant_selector(k, callee, result, callee = true)
	finish_union_construct(k, call, result, shape.success, e)
	return call
}

// After a returned value fit nothing: name the variant that would take it.
@(private = "file")
note_success_return :: proc(k: ^Checker, e: Expr, shape: Fallible, target: Return_Target, wraps: bool) {
	result := k.result_type
	success := union_variant_name(k.c, result, shape.success)
	failure := union_variant_name(k.c, result, shape.failure)
	payload := shape.success_type
	failure_payload := shape.failure_type
	if selector, is_selector := e.(^Expr_Selector); is_selector && selector.operand == nil {
		// `return .Bad_Digit;` names a member of a payload, not a variant.
		id := intern_identifier(k.c, selector.name.text)
		switch {
		case type_has_member(k.c, failure_payload, id):
			add_notef(k.c, selector.span, "`.%s` belongs to the `.%s` payload: write `.%s(.%s)`", selector.name.text, failure, failure, selector.name.text)
			fix_wrapped(k.c, e, fmt.tprintf(".%s(", failure), ")")
		case type_has_member(k.c, payload, id):
			add_notef(k.c, selector.span, "`.%s` belongs to the `.%s` payload: write `.%s(.%s)`", selector.name.text, success, success, selector.name.text)
			fix_wrapped(k.c, e, fmt.tprintf(".%s(", success), ")")
		}
		return
	}
	if target == .Result {
		return
	}
	type := expr_base(e).type
	switch {
	case type == INVALID_TYPE:
	case !wraps && payload != TYPE_VOID:
		add_notef(
			k.c, expr_span(e), "this result names a generic argument, so a returned value is never wrapped: write `.%s(value)` or `.%s(value)`",
			success, failure,
		)
	case failure_payload != TYPE_VOID && assignable(k.c, type, failure_payload):
		if payload == TYPE_VOID {
			add_notef(k.c, expr_span(e), "`.%s` carries nothing here; write `.%s(value)` to fail", success, failure)
		} else {
			add_notef(k.c, expr_span(e), "a returned value builds only `.%s`; write `.%s(value)` to fail", success, failure)
		}
		fix_wrapped(k.c, e, fmt.tprintf(".%s(", failure), ")")
	}
}

// Whether `type` is an enum with member `name` or a union with variant `name`.
@(private = "file")
type_has_member :: proc(c: ^Compiler, type: Type_Id, name: Identifier_Id) -> bool {
	if type == TYPE_VOID || type == INVALID_TYPE {
		return false
	}
	underlying := type_underlying(c, type)
	if type_is_enum(c, underlying) {
		return field_named(c, underlying, name) != INVALID_SYMBOL
	}
	return union_variant_index(c, type, name) >= 0
}

// ------------------------------------------------------- or_else exits --

// design.md "or_else expression": `break`, `continue`, and `return value` in the
// fallback position are the statements, run where the failure is found.
@(private = "file")
check_or_else_exit :: proc(k: ^Checker, v: ^Expr_Or_Else) -> bool {
	exit_span := stmt_span(v.exit)
	_, is_return := v.exit.(^Stmt_Return)
	keyword := "return"
	if branch, is_branch := v.exit.(^Stmt_Branch); is_branch {
		keyword = branch.kind == .Break ? "break" : "continue"
	}
	if k.proc_literal == nil {
		errorf(k.c, exit_span, "L0718", "`or_else %s` is only valid inside a procedure", keyword)
		return false
	}
	if is_return && k.in_default {
		errorf(k.c, exit_span, "L0718", "`or_else return` cannot appear in a parameter's default, which is evaluated for the call")
		return false
	}
	if (is_return && k.in_defer) || branch_leaves_defer(k) {
		errorf(k.c, exit_span, "L0369", "a deferred statement cannot leave the construct it is registered in")
		return false
	}
	if !is_return && k.loop_header {
		errorf(
			k.c, exit_span, "L0718",
			"`or_else %s` cannot appear in a loop's header; test the value in the body", keyword,
		)
		return false
	}
	errors := k.c.error_count
	flow := check_stmt(k, v.exit)
	if flow.breaks {
		k.loop_broken = true
	}
	return k.c.error_count == errors
}
