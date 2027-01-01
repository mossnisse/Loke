// `switch` statements: a value switch over comparable values, and a union switch,
// whose cases name variants and bind their payloads.
package lokec

import "core:fmt"
import "core:slice"
import "core:strings"

// --------------------------------------------------------- value switches --

// design.md "Inspecting a union": a case binds, never the header. `switch (name
// in subject)` with an unresolved name arrives as a membership test.
@(private = "file")
report_header_binding :: proc(k: ^Checker, s: ^Stmt_Switch) -> bool {
	test, is_binary := s.subject.(^Expr_Binary)
	if !is_binary || test.op != .In {
		return false
	}
	name, is_ident := test.lhs.(^Expr_Ident)
	if !is_ident || lookup_symbol(k.scope, identifier_of(k.c, name)) != INVALID_SYMBOL {
		return false
	}
	errorf(
		k.c, expr_span(s.subject), "L0426",
		"a switch binds in its cases: write `switch (subject)` with `case .variant(%s):`",
		name.name,
	)
	return true
}

check_switch :: proc(k: ^Checker, s: ^Stmt_Switch) -> Flow_Info {
	_, flow := enter_statement_header(k, s.init)
	cases := check_switch_subject(k, s)
	flow_then(&flow, flow_past(k.c, {s.subject}))
	flow_then(&flow, cases)
	return flow
}

// The subject and the cases, whose combined flow is returned.
@(private = "file")
check_switch_subject :: proc(k: ^Checker, s: ^Stmt_Switch) -> Flow_Info {
	if report_header_binding(k, s) {
		return Flow_Info{}
	}
	subject := check_single_expr(k, s.subject)
	if subject == INVALID_TYPE {
		// Not falling through, so no missing return is blamed on it.
		return Flow_Info{}
	}
	// design.md "Inspecting a union": the subject's type decides.
	// A `dyn` subject arrives too, so it is told why it has no such switch.
	if type_is_union(k.c, subject) || type_is_dyn(k.c, subject) {
		adopt_branch_patterns(k, s)
		return check_variant_cases(k, s, subject)
	}
	if type_is_untyped(k.c, subject) {
		subject = inferred_type(k, s.subject, subject)
		if !materialize(k, s.subject, subject) {
			return Flow_Info{}
		}
	}
	if !type_is_comparable(k.c, subject) {
		errorf(k.c, expr_span(s.subject), "L0355", "`%s` is not comparable", type_name(k.c, subject))
		return Flow_Info{}
	}
	owned := make([dynamic]Type_Id, context.temp_allocator)
	if !require_part_equalities(k, subject, expr_span(s.subject), &owned) {
		return Flow_Info{}
	}

	// design.md "Per-variant switch cases": reported for any other subject.
	if !expand_variant_cases(k, s, subject) {
		return Flow_Info{}
	}
	cases := Case_Values {
		integers = new_integer_map(Span, 0, context.temp_allocator),
		others   = make([dynamic]Covered_Value, context.temp_allocator),
		covered  = make(map[Symbol_Id]bool, 0, context.temp_allocator),
	}
	has_default := check_default_cases(k, s)
	// A case that names nothing may be the one that seems left out, so nothing is said
	// to be, here or of where the switch ends.
	unnamed := s.has_error
	flow := Flow_Info{}
	for &entry in s.cases {
		for value in entry.values {
			unnamed |= !check_case_value(k, value, subject, &cases)
		}
		flow_either(&flow, check_scoped_stmts(k, entry.stmts))
	}

	s.exhaustive = has_default || unnamed || check_exhaustive(k, s, subject, cases.covered)
	flow.can_fall_through ||= !s.exhaustive
	return flow
}

// Whether a switch has a default case, of which it may have one.
@(private = "file")
check_default_cases :: proc(k: ^Checker, s: ^Stmt_Switch) -> (has_default: bool) {
	first: Span
	for entry in s.cases {
		if len(entry.values) == 0 {
			if has_default {
				errorf(k.c, entry.span, "L0367", "this switch already has a default case")
				add_notef(k.c, first, "it is here")
			} else {
				first = entry.span
			}
			has_default = true
		}
	}
	return
}

@(private = "file")
note_default_case :: proc(c: ^Compiler, s: ^Stmt_Switch) {
	add_notef(c, NO_SPAN, "a case with no value, `case:`, takes every other one")
	fix_uncovered(c, s, {"case:"})
}

// Names the first three of what a switch leaves out, as one diagnostic.
@(private = "file")
report_uncovered :: proc(k: ^Checker, s: ^Stmt_Switch, subject: Type_Id, code: string, missing: []string) {
	listed := strings.join(missing[:min(len(missing), 3)], ", ", k.c.semantic_allocator)
	more := len(missing) > 3 ? ", ..." : ""
	errorf(k.c, s.span, code, "this switch over `%s` does not cover %s%s", type_name(k.c, subject), listed, more)
	headers := make([]string, len(missing), context.temp_allocator)
	for name, index in missing {
		headers[index] = fmt.tprintf("case %s%s:", strings.has_prefix(name, ".") ? "" : ".", name)
	}
	fix_uncovered(k.c, s, headers)
}

// An empty case for each of `headers`, on a line of its own before the `}` that ends the
// switch, as far in as the last case written so, or else as the `}`.
@(private = "file")
fix_uncovered :: proc(c: ^Compiler, s: ^Stmt_Switch, headers: []string) {
	text := span_text(c, s.span)
	if len(s.cases) == 0 || !strings.has_suffix(text, "}") {
		return
	}
	line_of :: proc(text: string, at: int) -> (indent: string, starts: bool) {
		line := text[strings.last_index_byte(text[:at], '\n') + 1:at]
		return line, strings.trim_space(line) == ""
	}
	source := c.sources[s.span.file].text
	brace := int(s.span.hi) - 1
	closing, alone := line_of(source, brace)
	indent, _ := line_of(source, int(s.cases[len(s.cases) - 1].span.lo))
	if !alone || strings.trim_space(indent) != "" {
		return
	}
	line := strings.contains(text, "\r\n") ? "\r\n" : "\n"
	b := strings.builder_make(context.temp_allocator)
	for header in headers {
		strings.write_string(&b, indent)
		strings.write_string(&b, header)
		strings.write_string(&b, line)
	}
	at := u32(brace - len(closing))
	add_fix(c, len(headers) == 1 ? "Add the missing case" : "Add the missing cases", Text_Edit{Span{s.span.file, at, at}, strings.to_string(b)})
}

// What a value switch's cases have named. A generated switch can have thousands,
// so an integer's repeat is looked up, as the enum member it covers is.
@(private = "file")
Case_Values :: struct {
	integers: Integer_Map(Span),
	others:   [dynamic]Covered_Value,
	covered:  map[Symbol_Id]bool,
}

@(private = "file")
Covered_Value :: struct {
	value: Const_Value,
	span:  Span,
}

// False when `value` names nothing, which is reported.
@(private = "file")
check_case_value :: proc(k: ^Checker, value: Expr, subject: Type_Id, cases: ^Case_Values) -> (named: bool) {
	if range, is_range := value.(^Expr_Range); is_range {
		check_value_expr(k, range.lo, subject, .Compare)
		check_value_expr(k, range.hi, subject, .Compare)
		range.type = subject
		if !type_is_ordered(k.c, subject) {
			errorf(k.c, range.op_span, "L0355", "`%s` is not ordered, so a range case is not meaningful", type_name(k.c, subject))
		}
		return true
	}
	// design.md "switch statement": a case names values, so a type is reported
	// rather than compared, unless the subject is a `type` itself.
	if _, is_call := value.(^Expr_Call); !is_call && subject != TYPE_TYPE {
		if type := resolve_type_syntax(k, value); type != INVALID_TYPE {
			errorf(
				k.c, expr_span(value), "L0426",
				"`%s` is a type, and a switch matches values of its subject `%s`, not types; hold the alternatives in a union to match them",
				type_name(k.c, type), type_name(k.c, subject),
			)
			return false
		}
	}
	if !check_value_expr(k, value, subject, .Compare) {
		return false
	}
	base := expr_base(value)
	if !base_is_const(base) {
		// Another is an ordered dynamic case, compared in source order.
		return !names_refused_constant(k.c, value)
	}
	if earlier, repeats := case_value_repeats(k.c, cases, base.const_value, expr_span(value)); repeats {
		errorf(k.c, expr_span(value), "L0367", "this value is already covered by an earlier case")
		add_notef(k.c, earlier, "it is covered here")
		return true
	}
	if type_is_enum(k.c, subject) {
		if member := enum_member_by_value(k.c, subject, base.const_value); member != INVALID_SYMBOL {
			cases.covered[member] = true
		}
	}
	return true
}

// Whether `value` names a constant that has no value, which its declaration reported.
@(private = "file")
names_refused_constant :: proc(c: ^Compiler, value: Expr) -> bool {
	#partial switch named in value {
	case ^Expr_Ident:
		symbol := symbol_of(c, named.resolution.symbol)
		return symbol != nil && symbol.kind == .Const
	case ^Expr_Selector:
		symbol := symbol_of(c, named.resolution.symbol)
		return symbol != nil && symbol.kind == .Const
	}
	return false
}

// Where an earlier case names `value`; otherwise records that the one at `span` does.
@(private = "file")
case_value_repeats :: proc(c: ^Compiler, cases: ^Case_Values, value: Const_Value, span: Span) -> (earlier: Span, repeats: bool) {
	if const_is_integral(value) {
		if earlier, repeats = integer_map_find(c, &cases.integers, value.integer); !repeats {
			integer_map_add(c, &cases.integers, value.integer, span)
		}
		return
	}
	for previous in cases.others {
		if equal, ok := fold_comparison(c, .Eq_Eq, previous.value, value); ok && equal {
			return previous.span, true
		}
	}
	append(&cases.others, Covered_Value{value, span})
	return
}

// design.md "Exhaustive switch": without a default, a value switch must be over
// an enum and name every member. One whose enum has its own `==` always needs the
// default, as that operator may match no case.
@(private = "file")
check_exhaustive :: proc(k: ^Checker, s: ^Stmt_Switch, subject: Type_Id, covered: map[Symbol_Id]bool) -> (complete: bool) {
	if !type_is_enum(k.c, subject) {
		errorf(k.c, s.span, "L0366", "a switch over `%s` needs a default case", type_name(k.c, subject))
		note_default_case(k.c, s)
		return false
	}
	if type_own_equality(k.c, subject) != INVALID_SYMBOL {
		errorf(
			k.c, s.span, "L0366",
			"a switch over `%s` needs a default case: the enum's own `==` compares its cases, and may match none",
			type_name(k.c, subject),
		)
		note_default_case(k.c, s)
		return false
	}
	missing := make([dynamic]string, context.temp_allocator)
	for member in underlying_info(k.c, subject).fields {
		if !covered[member] {
			append(&missing, identifier_text(k.c, symbol_of(k.c, member).name))
		}
	}
	if len(missing) == 0 {
		return true
	}
	report_uncovered(k, s, subject, "L0366", missing[:])
	return false
}

// --------------------------------------------------------- union switches --

// A union subject turns `.name(binding)` and `.name(&mut binding)` calls into
// branch patterns, and `.name(a, &mut b)` into field bindings.
@(private = "file")
adopt_branch_patterns :: proc(k: ^Checker, s: ^Stmt_Switch) {
	s.kind = .Pattern
	for &entry in s.cases {
		if len(entry.values) != 1 {
			continue
		}
		if pattern, leaves, ok := branch_variant_pattern(k, entry.values[0]); ok {
			entry.values[0] = pattern
			if len(leaves) == 1 {
				entry.binding = leaves[0].name
				entry.binding_ref = leaves[0].is_ref
				continue
			}
			entry.fields = slice.clone(leaves, k.c.semantic_allocator)
			for leaf in leaves {
				entry.binding_ref ||= leaf.is_ref
			}
		}
	}
}

// The names are temporary.
@(private = "file")
branch_variant_pattern :: proc(k: ^Checker, value: Expr) -> (Expr, []Case_Field, bool) {
	call, is_call := value.(^Expr_Call)
	if !is_call || len(call.args) == 0 {
		return nil, nil, false
	}
	selector, is_selector := call.callee.(^Expr_Selector)
	if !is_selector || selector.operand != nil {
		return nil, nil, false
	}
	leaves := make([]Case_Field, len(call.args), context.temp_allocator)
	for arg, index in call.args {
		written := arg.value
		ref := false
		plain: ^Expr_Unary
		if unary, is_unary := written.(^Expr_Unary); is_unary && unary.op == .Amp {
			written, ref = unary.operand, true
			if !unary.mutable {
				plain = unary
			}
		}
		ident, is_ident := written.(^Expr_Ident)
		if !is_ident || arg.name.text != "" || arg.mode != .Value {
			return nil, nil, false
		}
		// design.md "Inspecting a union": `&` alone would read as a read-only
		// pointer, but the binding is a writable place. Bound anyway, so the case
		// reports only its spelling.
		if plain != nil {
			errorf(k.c, plain.op_span, "L0367", "a writable payload binding is written `&mut name`")
		}
		leaves[index] = Case_Field {
			name   = Name{text = ident.name, span = ident.span, id = ident.name_id},
			is_ref = ref,
		}
	}
	return call.callee, leaves, true
}

// design.md "Switch ownership": a `.name(&mut binding)` case makes the switch work
// on its subject's storage rather than on a copy.
switch_binds_place :: proc(s: ^Stmt_Switch) -> bool {
	for entry in s.cases {
		if entry.binding_ref {
			return true
		}
	}
	return false
}

// Whether a case binds the payload or a field of it.
@(private = "file")
switch_binds_name :: proc(s: ^Stmt_Switch) -> bool {
	for entry in s.cases {
		if entry.binding.text != "" || len(entry.fields) > 0 {
			return true
		}
	}
	return false
}

check_variant_cases :: proc(k: ^Checker, s: ^Stmt_Switch, subject: Type_Id) -> Flow_Info {
	if type_is_dyn(k.c, subject) {
		errorf(
			k.c,
			expr_span(s.subject),
			"L0466",
			"`%s` is a borrowed view and cannot be matched by type; add a slot for the behavior, or hold the alternatives in a union",
			type_name(k.c, subject),
		)
		return Flow_Info{}
	}
	if !expand_variant_cases(k, s, subject) {
		return Flow_Info{}
	}
	borrows := expression_is_borrowed_place(s.subject)
	// design.md "@(packed)": over a place reached through a packed struct, a
	// binding names a packed field.
	packed_subject := ""
	if borrows {
		packed_subject, _ = packed_field_reached(k, s.subject)
	}
	// design.md "Switch ownership": a mutable payload binding writes the
	// subject's own storage.
	if switch_binds_place(s) && !expr_base(s.subject).assignable {
		report_not_assignable(k, expr_base(s.subject), "switched with a mutable payload binding")
		return Flow_Info{}
	}
	// design.md "Materialization": a binding names the payload in the storage every
	// use of the constant shares, not in a copy that ends with the statement.
	base := expr_base(s.subject)
	if borrows && !base.addressable && switch_binds_name(s) && request_materialization(k, s.subject) {
		base.addressable = true
	}

	// Indexed by tag, as a generated union can have many variants.
	covered := make([]bool, variant_count(k.c, subject), context.temp_allocator)
	covered_count := 0
	has_default := check_default_cases(k, s)
	unnamed := s.has_error
	flow := Flow_Info{}
	outer := k.scope
	for &entry in s.cases {
		entry.variant_indices = case_variants(k, subject, entry.values, covered, &covered_count, &unnamed)
		// The payload binding is in the case's scope, so the case opens it here.
		k.scope = new_scope(k.c, outer, .Local)
		before := len(k.c.diagnostics)
		bind_case(k, &entry, subject, borrows, packed_subject)
		flow_either(&flow, check_stmts(k, entry.stmts))
		if entry.arm != nil {
			check_expr(k, entry.arm, s.arm_expected)
		}
		note_expanded_case(k, entry, before)
		k.scope = outer
	}

	s.exhaustive = has_default || unnamed || covered_count == len(covered)
	if !s.exhaustive {
		report_uncovered_variants(k, s, subject, covered)
	}
	flow.can_fall_through ||= !s.exhaustive
	return flow
}

// The variants a case names that no earlier case covers, each marked in
// `covered` and counted. `unnamed` is set by one that names none, which is reported.
@(private = "file")
case_variants :: proc(k: ^Checker, subject: Type_Id, values: []Expr, covered: []bool, covered_count: ^int, unnamed: ^bool) -> []int {
	indices := make([dynamic]int, 0, len(values), k.c.semantic_allocator)
	for value in values {
		index := case_variant_index(k, subject, value)
		if index < 0 {
			unnamed^ = true
			continue
		}
		if covered[index] {
			errorf(
				k.c, expr_span(value), "L0367",
				"`.%s` is already covered by an earlier case", union_variant_name(k.c, subject, index),
			)
			continue
		}
		append(&indices, index)
		covered[index] = true
		covered_count^ += 1
	}
	return indices[:]
}

// Declares what a case binds, in its open scope. A case that named no variant
// has reported that, so its binding is untyped and its body reports nothing of it.
@(private = "file")
bind_case :: proc(k: ^Checker, entry: ^Switch_Case, subject: Type_Id, borrows: bool, packed_subject: string) {
	// Grouped cases bind the union; singleton cases bind their payload.
	binding_type := len(entry.values) > 0 && len(entry.variant_indices) == 0 ? INVALID_TYPE : subject
	payloadless := false
	if len(entry.variant_indices) == 1 {
		payload := union_variant_payload(k.c, subject, entry.variant_indices[0])
		binding_type = payload_value_type(k.c, payload)
		if (entry.binding.text != "" || len(entry.fields) > 0) && payload == TYPE_VOID && entry.descriptor.aggregate == nil {
			span := entry.binding.span if entry.binding.text != "" else entry.fields[0].name.span
			errorf(
				k.c, span, "L0426",
				"the payloadless variant `.%s` has nothing to bind",
				union_variant_name(k.c, subject, entry.variant_indices[0]),
			)
			payloadless = true
		}
	}
	entry.binding_type = binding_type
	// Fields that cannot be bound are still declared, untyped, so the case
	// reports only its pattern.
	resolved := len(entry.fields) > 0 && len(entry.variant_indices) == 1 && !payloadless &&
		resolve_case_fields(k, entry, binding_type, borrows)
	if entry.descriptor.aggregate != nil && len(entry.variant_indices) == 1 {
		bind_expanded_case(k, entry, union_variant_payload(k.c, subject, entry.variant_indices[0]))
	}
	if len(entry.fields) == 0 {
		entry.binding_symbol = bind_case_name(k, entry.binding, binding_type, entry.binding_ref, borrows)
		mark_packed_binding(k, entry.binding_symbol, entry.binding, entry.binding_ref, packed_subject)
	}
	packed_payload := resolved && underlying_info(k.c, binding_type).packed
	for &field in entry.fields {
		field.symbol = bind_case_name(k, field.name, field.type, field.is_ref, borrows)
		origin := packed_subject
		if origin == "" && borrows && packed_payload {
			origin = identifier_text(k.c, symbol_of(k.c, underlying_info(k.c, binding_type).fields[field.slot]).name)
		}
		mark_packed_binding(k, field.symbol, field.name, field.is_ref, origin)
	}
	if !resolved {
		entry.fields = nil
	}
}

// One name a case binds, in its open scope: the payload, or one of its fields.
// Over a place it names storage the subject still owns (design.md "Switch
// ownership").
@(private = "file")
bind_case_name :: proc(k: ^Checker, binding: Name, type: Type_Id, is_ref, borrows: bool) -> Symbol_Id {
	if !check_new_local(k, binding, k.scope) {
		return INVALID_SYMBOL
	}
	name := name_identifier(k.c, binding)
	symbol := new_symbol(k.c, Symbol {
		name       = name,
		span       = binding.span,
		kind       = .Var,
		type       = type,
		pkg        = k.pkg,
		immutable  = borrows && !is_ref,
		borrowed_binding = borrows ? .Switch_Payload : .None,
	})
	k.scope.names[name] = symbol
	return symbol
}

// design.md "@(packed)": a binding over a packed field is a copy that cannot
// be borrowed, so one that must be a writable place is rejected, and reported
// only there.
@(private = "file")
mark_packed_binding :: proc(k: ^Checker, symbol: Symbol_Id, binding: Name, is_ref: bool, field: string) {
	if field == "" {
		return
	}
	if is_ref {
		errorf(
			k.c, binding.span, "L0614",
			"cannot bind `%s` with `&mut`: it is reached through a packed struct", field,
		)
		return
	}
	if sym := symbol_of(k.c, symbol); sym != nil {
		sym.packed_field = field
	}
}

// design.md "Inspecting a union": `.name(a, b)` destructures a record payload
// as a `foreach` header does an element, under the rules of design.md
// "Destructuring". Over a temporary the fields transfer, which a custom hook
// forbids.
@(private = "file")
resolve_case_fields :: proc(k: ^Checker, entry: ^Switch_Case, payload: Type_Id, borrows: bool) -> bool {
	span := entry.fields[0].name.span
	fields, eligible := destructure_fields(k, payload, len(entry.fields), span, "L0426", "bound by a case")
	if !eligible {
		return false
	}
	if !borrows && reject_hooked_destructure(k, payload, span) {
		return false
	}
	for &leaf, index in entry.fields {
		field := symbol_of(k.c, fields[index])
		if field == nil {
			return false
		}
		leaf.slot = int(field.index)
		leaf.type = field.type
	}
	return true
}

@(private = "file")
case_variant_index :: proc(k: ^Checker, subject: Type_Id, value: Expr) -> int {
	sel, is_selector := value.(^Expr_Selector)
	// A case the parser rejected has reported itself. An editor completes a bare `.`
	// by its type.
	if expr_has_error(value) {
		if is_selector && sel.operand == nil {
			sel.type = subject
		}
		return -1
	}
	if !is_selector || sel.operand != nil {
		if !report_nested_pattern(k, subject, value) {
			errorf(k.c, expr_span(value), "L0426", "a union case names a variant: `case .name:`")
			note_intended_variant(k, subject, value)
		}
		return -1
	}
	index := union_variant_index(k.c, subject, intern_identifier(k.c, sel.name.text))
	if index < 0 {
		report_no_variant(k, expr_span(value), "L0426", subject, sel.name)
		return -1
	}
	sel.type = subject
	sel.variant_union = subject
	sel.variant_index = index
	sel.resolution = Resolution{kind = .Builtin_Operator}
	return index
}

// The variant that a case without its leading dot, `Shape.circle(r)` or `circle(r)`, or one
// that names a payload's type, was written for.
@(private = "file")
note_intended_variant :: proc(k: ^Checker, subject: Type_Id, value: Expr) {
	named, binding := value, ""
	if call, is_call := value.(^Expr_Call); is_call {
		named = call.callee
		binding = span_text(k.c, Span{call.span.file, expr_span(named).hi, call.span.hi})
	}
	name: string
	#partial switch v in named {
	case ^Expr_Ident:    name = v.name
	case ^Expr_Selector: name = v.name.text
	}
	info := underlying_info(k.c, subject)
	for variant in info.variant_names {
		// `Some(x)` is another language's `.some(x)`.
		if text := identifier_text(k.c, variant); strings.equal_fold(text, name) {
			add_notef(k.c, NO_SPAN, "it is written `case .%s%s:`", text, binding)
			fix_with(k.c, expr_span(named), strings.concatenate({".", text}, context.temp_allocator))
			return
		}
	}
	type := resolve_type_syntax(k, value)
	if type == INVALID_TYPE {
		return
	}
	found := -1
	for payload, index in info.variants {
		if payload == type {
			if found >= 0 { return }
			found = index
		}
	}
	if found >= 0 {
		name = union_variant_name(k.c, subject, found)
		add_notef(k.c, NO_SPAN, "the variant that holds `%s` is matched by `case .%s(value):`", type_name(k.c, type), name)
	}
}

// design.md "Inspecting a union": patterns do not nest, so `.some(.Put)` and
// `.number(3)`, which the parser leaves as calls, test what a case only binds.
@(private = "file")
report_nested_pattern :: proc(k: ^Checker, subject: Type_Id, value: Expr) -> bool {
	call, is_call := value.(^Expr_Call)
	if !is_call || !is_implicit_selector(call.callee) || len(call.args) == 0 {
		return false
	}
	name := call.callee.(^Expr_Selector).name.text
	index := union_variant_index(k.c, subject, intern_identifier(k.c, name))
	if index < 0 {
		report_no_variant(k, call.span, "L0426", subject, call.callee.(^Expr_Selector).name)
		return true
	}
	payload := union_variant_payload(k.c, subject, index)
	if payload == TYPE_VOID {
		errorf(k.c, call.args[0].span, "L0426", "the payloadless variant `.%s` has nothing to bind", name)
		return true
	}
	for arg in call.args {
		if _, is_keyword := arg.value.(^Type_Type); is_keyword {
			errorf(k.c, arg.span, "L0426", "`type` is a keyword, so no binding can have that name")
			return true
		}
	}
	errorf(k.c, call.args[0].span, "L0426", "a union case binds the payload of `.%s` to a name, and cannot test it", name)
	if len(call.args) > 1 {
		return true
	}
	if type_is_union(k.c, payload) {
		add_notef(k.c, NO_SPAN, "write `.%s(value)`, and `switch (value)` inside", name)
	} else if type_is_comparable(k.c, payload) {
		add_notef(k.c, NO_SPAN, "write `.%s(value)`, and test `value == %s` inside", name, source_excerpt(k.c, call.args[0].value))
	}
	return true
}

@(private = "file")
report_uncovered_variants :: proc(k: ^Checker, s: ^Stmt_Switch, subject: Type_Id, covered: []bool) {
	missing := make([dynamic]string, context.temp_allocator)
	for is_covered, index in covered {
		if !is_covered {
			append(&missing, concat(k.c, ".", union_variant_name(k.c, subject, index)))
		}
	}
	report_uncovered(k, s, subject, "L0427", missing[:])
}
