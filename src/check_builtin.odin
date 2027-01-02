// Checking for the built-ins whose argument rules are the compiler's own. A
// built-in call is an ordinary `Expr_Call` whose callee names a `.Builtin`
// symbol, annotated like any other call.
package lokec

import "core:fmt"
import "core:slice"
import "core:strings"

check_builtin_call :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, symbol_id: Symbol_Id, expected: Type_Id) {
	sym := symbol_of(k.c, symbol_id)
	ident.symbol = symbol_id
	callee := expr_base(v.callee)
	callee.resolution = Resolution{kind = .Value, symbol = symbol_id}
	callee.type = sym.proc_type
	v.resolution = Resolution{kind = .Call, symbol = symbol_id, chosen_overload = symbol_id}
	v.operation = Call_Builtin{}

	// Exhaustive, so a new built-in cannot go unchecked.
	switch sym.builtin {
	case .Assert, .Panic:
		check_assert_or_panic(k, v, ident, sym.builtin)
	case .Static_Assert:
		check_static_assert(k, v)
	case .Build_Config:
		check_config(k, v)
	case .Source_Location, .Caller_Location:
		check_location(k, v, ident, sym.builtin)
	case .Size_Of, .Align_Of, .Offset_Of:
		check_layout_builtin(k, v, ident, sym.builtin)
	case .Is_Copyable, .Is_Union:
		check_type_predicate_builtin(k, v, ident, sym.builtin)
	case .Type_Of, .Typeid_Of, .Fields_Of, .Enum_Values_Of, .Variants_Of:
		check_reflection_builtin(k, v, ident, sym.builtin)
	case .Make, .Try_Make:
		check_make_builtin(k, v, sym.builtin == .Try_Make)
	case .Simd_Select, .Simd_Reduce:
		check_simd_builtin(k, v, ident, sym.builtin)
	case .Unsafe_Free, .Free_All:
		check_allocation_builtin(k, v, ident, sym.builtin)
	case .Box_New, .Try_Box, .Unsafe_New, .Unsafe_Try_New:
		check_box_builtin(k, v, ident, sym.builtin, expected)
	case .Drop:
		check_drop_builtin(k, v)
	case .Exchange:
		check_exchange_builtin(k, v)
	case .Unsafe_Raw_Data, .Unsafe_String_View, .Unsafe_C_String_View:
		check_unsafe_builtin(k, v, ident, sym.builtin)
	case .Unsafe_Forget:
		check_forget_builtin(k, v)
	case .Unsafe_Take, .Unsafe_Write:
		check_capacity_builtin(k, v, sym.builtin)
	case .Unsafe_Storage:
		check_storage_builtin(k, v)
	case .Unsafe_Transmute:
		check_transmute_builtin(k, v, ident)
	case .Math_Wrap:
		check_wrap_builtin(k, v)
	case .Math_Fma_Available:
		// A `bool` each emitted copy of its procedure answers for itself
		// (design.md "@(cpu_dispatch=<string>)"), so no constant.
		if builtin_arity_ok(k, v, ident, "L0738", 0) {
			v.type = TYPE_BOOL
		}
	case .Math_Fma_Instruction, .Math_Sqrt_Instruction, .Math_Floor_Instruction, .Math_Ceil_Instruction,
	     .Math_Trunc_Instruction, .Math_Round_Instruction, .Math_Mod_Instruction:
		check_float_instruction_builtin(k, v, ident, sym.builtin)
	case .Math_Count_Ones, .Math_Leading_Zeros, .Math_Trailing_Zeros, .Math_Bit_Width, .Math_Reverse_Bits:
		check_bit_pattern_builtin(k, v, ident, sym.builtin)
	case .Math_Is_Power_Of_Two, .Math_Next_Power_Of_Two, .Math_Checked_Next_Power_Of_Two:
		check_power_of_two_builtin(k, v, ident, sym.builtin)
	case .Math_Rotate_Left, .Math_Rotate_Right:
		check_rotate_builtin(k, v, ident, sym.builtin)
	case .Type_Info_Of:
		check_type_info_of(k, v, ident)
	case .Strings_Allocate:
		check_strings_allocate(k, v, ident)
	case .Strings_View_Of_Valid:
		check_strings_view_of_valid(k, v, ident)
	case .Allocation_Failed:
		check_allocation_failed(k, v, ident)
	case .Atomic_Load, .Atomic_Store, .Atomic_Exchange, .Atomic_Compare_Exchange,
	     .Atomic_Add, .Atomic_Sub, .Atomic_And, .Atomic_Or, .Atomic_Xor, .Atomic_Fence:
		check_atomic_builtin(k, v, ident, sym.builtin)
	case .Fmt_Stdout_Writer, .Fmt_Stderr_Writer, .Fmt_Write_Bytes:
		check_fmt_builtin(k, v, ident, sym.builtin)
	case .Default_Allocator:
		if len(v.args) != 0 {
			errorf(k.c, v.span, "L0490", "`default_allocator` takes no arguments")
			return
		}
		v.type = TYPE_ALLOCATOR
	case .None:
		unsupported_construct(k, v.span)
	}
}

// `allocation_failed(error, allocator)`: an `Allocator_Error` and the allocator
// whose policy answers it. Like `panic`, its call is `void` and diverges.
@(private = "file")
check_allocation_failed :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident) {
	targets := []Type_Id{TYPE_ALLOCATOR_ERROR, TYPE_ALLOCATOR}
	if check_typed_builtin_args(k, v, ident, "L0322", "an `Allocator_Error` and an `Allocator`", targets) {
		v.type = TYPE_VOID
	}
}

// `allocate_string(text, allocator) -> (string, Allocator_Error)`, the
// package-private primitive `core:strings` wraps: a copy of already-valid UTF-8
// from the caller's allocator.
@(private = "file")
check_strings_allocate :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident) {
	targets := []Type_Id{TYPE_STRING_VIEW, TYPE_ALLOCATOR}
	if check_typed_builtin_args(k, v, ident, "L0637", "a `string_view` and an `Allocator`", targets) {
		v.type = result_type(k, TYPE_STRING, TYPE_ALLOCATOR_ERROR)
	}
}

// `view_of_valid(bytes) -> string_view`, package-private to `core:strings`: the
// text conversion `string_view.from_utf8` is, without its validation.
@(private = "file")
check_strings_view_of_valid :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident) {
	targets := []Type_Id{slice_of(k.c, TYPE_U8, mutable = false)}
	if check_typed_builtin_args(k, v, ident, "L0637", "a `[]u8`", targets) {
		v.operation = Call_Text_Conversion{op = .View_Of_Valid}
		v.type = TYPE_STRING_VIEW
	}
}

// Whether the call passes one positional value of each type in `targets`,
// reporting the first thing wrong, and binds them. `wanted` says what it takes.
@(private = "file")
check_typed_builtin_args :: proc(
	k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, code, wanted: string, targets: []Type_Id,
) -> bool {
	if !builtin_argument_count_ok(k, v, ident.name, code, len(targets), wanted) || !builtin_arguments_ok(k, v) {
		return false
	}
	return bind_typed_arguments(k, v, targets)
}

// Checks one argument against each of `targets`, stopping at the first that
// fails, and binds them.
bind_typed_arguments :: proc(k: ^Checker, v: ^Expr_Call, targets: []Type_Id) -> bool {
	bound := make([]Expr, len(targets), k.c.semantic_allocator)
	for target, index in targets {
		value, passed := check_argument_value(k, v.args[index].value, target)
		if !passed {
			return false
		}
		bound[index] = value
	}
	v.bound = bound
	return true
}

// design.md "unsafe.raw_data procedure", and the two view constructors whose
// operands the compiler cannot trace to an owner.
@(private = "file")
check_unsafe_builtin :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, kind: Builtin_Kind) {
	// Positional value arguments only (design.md "Parameters").
	if !builtin_arguments_ok(k, v) {
		return
	}
	arity := kind == .Unsafe_String_View ? 2 : 1
	if !builtin_argument_count_ok(k, v, fmt.tprintf("unsafe.%s", ident.name), "L0569", arity) {
		return
	}
	bound := make([]Expr, arity, k.c.semantic_allocator)
	for index in 0 ..< arity {
		bound[index] = v.args[index].value
	}
	v.bound = bound
	operand := check_carrier_expr(k, bound[0])
	if operand == INVALID_TYPE {
		return
	}
	info := underlying_info(k.c, operand)
	if kind != .Unsafe_Raw_Data && !(info.kind == .C_Pointer && info.element == TYPE_U8) {
		errorf(
			k.c, expr_span(bound[0]), "L0569",
			"`unsafe.%s` takes %s, found `%s`",
			ident.name, kind == .Unsafe_String_View ? "a `[^]u8` and a length" : "a `[^]u8`", type_name(k.c, operand),
		)
		return
	}

	#partial switch kind {
	case .Unsafe_Raw_Data:
		element := INVALID_TYPE
		#partial switch info.kind {
		case .Slice, .Dynamic_Array:
			element = info.element
		case .Pointer:
			if pointee := underlying_info(k.c, info.element); pointee != nil && pointee.kind == .Array {
				element = pointee.element
			}
		case .String, .String_View, .CString_View:
			element = TYPE_U8
		}
		if element == INVALID_TYPE {
			errorf(
				k.c, expr_span(bound[0]), "L0569",
				"`unsafe.raw_data` takes a slice, a pointer to a fixed array, or text, found `%s`",
				type_name(k.c, operand),
			)
			return
		}
		v.type = c_pointer_to(k.c, element)

	case .Unsafe_String_View:
		// Borrowed from an owner the compiler cannot see, but still validated: the
		// result promises UTF-8.
		length := check_single_expr(k, bound[1], TYPE_INT)
		if length == INVALID_TYPE || !materialize(k, bound[1], TYPE_INT) {
			return
		}
		if !type_is_integer(k.c, expr_base(bound[1]).type) {
			errorf(k.c, expr_span(bound[1]), "L0569", "a length must be an integer, found `%s`", type_name(k.c, length))
			return
		}
		v.type = option_type(k, TYPE_STRING_VIEW, v.span)

	case .Unsafe_C_String_View:
		// Not validated at all: a `cstring_view` promises no encoding.
		v.type = TYPE_CSTRING_VIEW
	}
}

// A built-in has no declaration to name a parameter and no `inout`/`move`/spread
// position to fill.
reject_builtin_argument_shape :: proc(k: ^Checker, arg: Argument) {
	if arg.name.text != "" {
		errorf(k.c, arg.span, "L0371", "a built-in takes positional arguments only")
		return
	}
	errorf(k.c, arg.span, "L0370", "a built-in takes value arguments only")
}

builtin_arguments_ok :: proc(k: ^Checker, v: ^Expr_Call) -> bool {
	for arg in v.args {
		if !argument_is_plain(arg) {
			reject_builtin_argument_shape(k, arg)
			return false
		}
	}
	return true
}

// A value written by position with no marker.
argument_is_plain :: proc(arg: Argument) -> bool {
	return arg.name.text == "" && arg.mode == .Value
}

has_one_plain_argument :: proc(v: ^Expr_Call) -> bool {
	return len(v.args) == 1 && argument_is_plain(v.args[0])
}

// Whether the call passes exactly `wanted` positional values, reporting the
// first thing wrong. The call stays invalid until the caller sets its result type.
builtin_arity_ok :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, code: string, wanted: int) -> bool {
	return builtin_argument_count_ok(k, v, ident.name, code, wanted) && builtin_arguments_ok(k, v)
}

// Whether the call passes `wanted` arguments of any shape, reporting it if not:
// that `name` takes `shape`, or without one, that many arguments.
builtin_argument_count_ok :: proc(k: ^Checker, v: ^Expr_Call, name, code: string, wanted: int, shape := "") -> bool {
	found := len(v.args)
	if found == wanted {
		return true
	}
	if shape != "" {
		errorf(k.c, v.span, code, "`%s` takes %s, found %d argument%s", name, shape, found, found == 1 ? "" : "s")
		return false
	}
	errorf(
		k.c, v.span, code, "`%s` takes %d argument%s, found %d",
		name, wanted, wanted == 1 ? "" : "s", found,
	)
	return false
}

// An allocator argument, which the caller binds so the backend never re-derives it.
// Another type is reported as `expected`, then what was found.
check_allocator_argument :: proc(
	k: ^Checker, e: Expr, code := "L0490", expected := "an allocator argument is an `Allocator`",
) -> bool {
	allocator := check_single_expr(k, e, TYPE_ALLOCATOR)
	if allocator == INVALID_TYPE {
		return false
	}
	if !type_is_allocator(k.c, allocator) {
		errorf(k.c, expr_span(e), code, "%s, found `%s`", expected, type_name(k.c, allocator))
		return false
	}
	return true
}

// Binds `first` and, when the call writes one, a trailing allocator argument.
bind_with_allocator :: proc(k: ^Checker, v: ^Expr_Call, first: Expr) -> bool {
	if len(v.args) == 2 && !check_allocator_argument(k, v.args[1].value) {
		return false
	}
	bound := make([]Expr, len(v.args), k.c.semantic_allocator)
	bound[0] = first
	if len(v.args) == 2 {
		bound[1] = v.args[1].value
	}
	v.bound = bound
	return true
}

// A call's operands, in the order the backend reads them.
bound_exprs :: proc(k: ^Checker, operands: ..Expr) -> []Expr {
	bound := make([]Expr, len(operands), k.c.semantic_allocator)
	copy(bound, operands)
	return bound
}

// A value operand's type, an untyped constant taking `expected` when there is
// one and otherwise its default type. `nil` has no default to take.
check_defaulted_operand :: proc(k: ^Checker, e: Expr, expected := INVALID_TYPE) -> (type: Type_Id, ok: bool) {
	type = check_single_expr(k, e, expected)
	if type == INVALID_TYPE {
		return INVALID_TYPE, false
	}
	typed := expected != INVALID_TYPE && type_is_untyped(k.c, type) ? expected : inferred_type(k, e, type)
	if typed == INVALID_TYPE {
		return INVALID_TYPE, false
	}
	if !materialize(k, e, typed) {
		return INVALID_TYPE, false
	}
	return expr_base(e).type, true
}

// `assert(condition[, message, ..args])` and `panic([message, ..args])`. Neither
// folds: the evaluator diagnoses a compile-time occurrence and the backend
// lowers the rest. Each argument after the message prints as its type does.
@(private = "file")
check_assert_or_panic :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, kind: Builtin_Kind) {
	first := kind == .Assert ? 1 : 0
	if len(v.args) < first {
		errorf(
			k.c,
			v.span,
			"L0322",
			"`%s` takes %s, found %d",
			ident.name,
			kind == .Assert ? "a condition and an optional message" : "an optional message",
			len(v.args),
		)
		return
	}
	if !builtin_arguments_ok(k, v) {
		return
	}
	bound := make([]Expr, len(v.args), k.c.semantic_allocator)
	for arg, index in v.args {
		bound[index] = arg.value
		switch {
		case index < first:
			check_condition(k, arg.value)
		case index == first:
			check_message_arg(k, arg.value, formatted = true)
		case:
			check_printed_argument(k, arg.value)
			if committing(k.c) {
				k.c.format_requested = true
			}
		}
	}
	v.bound = bound
	v.type = TYPE_VOID
}

// An `assert`/`panic`/`static_assert` message is a compile-time string. The
// `formatted` ones may be followed by runtime values.
@(private = "file")
check_message_arg :: proc(k: ^Checker, e: Expr, formatted: bool) {
	if check_single_expr(k, e) == INVALID_TYPE {
		return
	}
	base := expr_base(e)
	if base.const_value.kind != .String {
		errorf(k.c, expr_span(e), "L0345", "this message must be a compile-time string")
		if formatted {
			add_notef(k.c, expr_span(e), "print a runtime value after a constant message: `panic(\"failed:\", value)`")
		}
	}
}

// design.md "Built-in procedures": a value an `assert` or `panic` prints after
// its message, borrowed for the report and printed as its type prints. An
// untyped constant takes its default type.
@(private = "file")
check_printed_argument :: proc(k: ^Checker, e: Expr) {
	type := check_single_expr(k, e)
	if type == INVALID_TYPE {
		return
	}
	if type == TYPE_UNTYPED_NIL {
		errorf(k.c, expr_span(e), "L0310", "`nil` has no type, so it has no printed form")
		return
	}
	if type_is_untyped(k.c, type) {
		if !materialize(k, e, default_type(k.c, type)) {
			return
		}
		type = expr_base(e).type
	}
	// design.md "Zero values": a `type` or descriptor exists only while
	// compiling, so there is nothing at run time to print.
	if offender := compile_time_only_component(k.c, type); offender != INVALID_TYPE {
		report_compile_time_only(k, offender, expr_span(e))
		return
	}
	// design.md "Capture literals": a callable has no printed form.
	if !type_is_printable(k.c, type) {
		errorf(k.c, expr_span(e), "L0310", "`%s` has no printed form", type_name(k.c, type))
		return
	}
	request_typeid(k.c, type)
}

// `static_assert(condition[, message])` answers here, whatever phase surrounds it.
@(private = "file")
check_static_assert :: proc(k: ^Checker, v: ^Expr_Call) {
	if len(v.args) < 1 || len(v.args) > 2 {
		errorf(k.c, v.span, "L0387", "`static_assert` takes a condition and an optional message")
		return
	}
	if !builtin_arguments_ok(k, v) {
		return
	}
	check_condition(k, v.args[0].value)
	message := ""
	if len(v.args) == 2 {
		check_message_arg(k, v.args[1].value, formatted = false)
		if base := expr_base(v.args[1].value); base.const_value.kind == .String {
			message = base.const_value.text
		}
	}
	folded, evaluated := require_const(k, v.args[0].value, "a `static_assert` condition", "L0387")
	if !evaluated {
		return
	}
	v.type = TYPE_VOID
	if folded.kind == .Boolean && !folded.boolean {
		// design.md "Interface bodies": a failed interface application names the
		// requirement, not a bare "static assertion failed".
		if report_failed_interface_bound(k, v.args[0].value, v.span) {
			if message != "" {
				add_notef(k.c, v.span, "%s", message)
			}
			return
		}
		errorf(
			k.c,
			v.span,
			"L0387",
			"static assertion failed%s",
			message == "" ? "" : concat(k.c, ": ", message),
		)
		note_compared_values(k, v.args[0].value)
	}
}

// What the sides of a failed comparison are, where one is not a value as written.
@(private = "file")
note_compared_values :: proc(k: ^Checker, condition: Expr) {
	comparison, is_binary := condition.(^Expr_Binary)
	if !is_binary || !comparison_operator(comparison.op) {
		return
	}
	for side in ([]Expr{comparison.lhs, comparison.rhs}) {
		base := expr_base(side)
		if _, written := side.(^Expr_Literal); written || !type_is_numeric(k.c, base.type) && !type_is_boolean(k.c, base.type) && !type_is_enum(k.c, base.type) {
			continue
		}
		value := require_const(k, side, "a `static_assert` condition", "L0387") or_continue
		text := const_display_text(k.c, value)
		if member := symbol_of(k.c, enum_member_by_value(k.c, base.type, value)); member != nil {
			text = concat(k.c, ".", identifier_text(k.c, member.name))
		}
		if written := source_excerpt(k.c, side); !strings.has_suffix(written, text) {
			add_notef(k.c, NO_SPAN, "`%s` is `%s`", written, text)
		}
	}
}

// An operand that is a name rather than a value, as written, or nil. In a
// capture literal's body the name may also be a capture, which the argument
// read as its place; the written name takes that place back (design.md
// "Capture literals").
@(private = "file")
name_operand :: proc(arg: ^Argument) -> ^Expr_Ident {
	if arg.written != nil {
		arg.value = arg.written
	}
	name, _ := arg.value.(^Expr_Ident)
	return name
}

// `build_config(NAME, default)`: the name is a token, and the default fixes the
// result's type and what an override may say.
@(private = "file")
check_config :: proc(k: ^Checker, v: ^Expr_Call) {
	if len(v.args) != 2 {
		errorf(k.c, v.span, "L0388", "`build_config` takes a name and a default value")
		return
	}
	if !builtin_arguments_ok(k, v) {
		return
	}
	name := name_operand(&v.args[0])
	if name == nil {
		errorf(k.c, expr_span(v.args[0].value), "L0388", "`build_config` needs a name")
		return
	}
	if check_single_expr(k, v.args[1].value) == INVALID_TYPE {
		return
	}
	fallback, evaluated := require_const(k, v.args[1].value, "a `build_config` default", "L0388")
	if !evaluated {
		return
	}
	#partial switch fallback.kind {
	case .Boolean, .Integer, .String:
	case:
		errorf(k.c, expr_span(v.args[1].value), "L0388", "a `build_config` default must be a boolean, an integer, or a string")
		return
	}

	v.type = expr_base(v.args[1].value).type
	v.const_value = fallback
	override, defined := k.c.defines[name.name]
	if !defined {
		return
	}
	if override.kind != fallback.kind {
		errorf(
			k.c,
			v.span,
			"L0388",
			"`-define:%s` gives %s, but this `build_config` defaults to %s",
			name.name,
			const_kind_name(override.kind),
			const_kind_name(fallback.kind),
		)
		return
	}
	if fallback.kind == .Integer && !type_is_untyped(k.c, v.type) {
		if !bi_fits(override.integer, type_bits(k.c, v.type), type_signed(k.c, v.type)) {
			errorf(
				k.c,
				v.span,
				"L0388",
				"`-define:%s=%s` is not representable by `%s`",
				name.name,
				bi_text(k.c, override.integer),
				type_name(k.c, v.type),
			)
			return
		}
		// design.md "Invalid representations": checked code never makes a
		// non-member.
		if type_is_enum(k.c, v.type) && enum_member_by_value(k.c, v.type, override) == INVALID_SYMBOL {
			errorf(
				k.c,
				v.span,
				"L0388",
				"`-define:%s=%s` names no variant of `%s`",
				name.name,
				bi_text(k.c, override.integer),
				type_name(k.c, v.type),
			)
			return
		}
	}
	v.const_value = override
}

@(private = "file")
const_kind_name :: proc(kind: Const_Kind) -> string {
	#partial switch kind {
	case .Boolean:
		return "a boolean"
	case .Integer:
		return "an integer"
	case .String:
		return "a string"
	}
	return "a value"
}

// `size_of`, `align_of`, and `offset_of` inspect their operand's type and fold;
// the operand is never evaluated.
@(private = "file")
check_layout_builtin :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, kind: Builtin_Kind) {
	if !builtin_arity_ok(k, v, ident, "L0322", kind == .Offset_Of ? 2 : 1) {
		return
	}

	operand := operand_type(k, v.args[0].value, ident.name, true)
	if operand == INVALID_TYPE || !gate_runtime_type(k, operand, expr_span(v.args[0].value)) {
		return
	}

	result := u64(0)
	#partial switch kind {
	case .Size_Of:
		result = type_size(k.c, operand, expr_span(v.args[0].value))
	case .Align_Of:
		result = type_align(k.c, operand, expr_span(v.args[0].value))
	case .Offset_Of:
		// A member name, not a value: resolving it would find a same-named variable.
		name := name_operand(&v.args[1])
		if name == nil {
			errorf(k.c, expr_span(v.args[1].value), "L0386", "`offset_of` needs a field name")
			return
		}
		if info := underlying_info(k.c, operand); info != nil && record_resolving(k.c, info) {
			report_own_definition(k, v.span, operand, ident.name)
			return
		}
		field := field_named(k.c, operand, intern_identifier(k.c, name.name))
		// An enum's members share its `fields` list but have no storage, and what a
		// container is made of is no field that a program can name.
		if underlying_kind(k.c, operand) != .Struct {
			field = INVALID_SYMBOL
		}
		if field == INVALID_SYMBOL {
			if member_may_be_rejected(k.c, operand) {
				return
			}
			errorf(k.c, name.span, "L0363", "`%s` has no field `%s`", type_name(k.c, operand), name.name)
			note_near_field(k, operand, name.name, name.span)
			return
		}
		if !require_visible_field(k, name.span, operand, field, "L0472", "measured with `offset_of`") {
			return
		}
		name.symbol = field
		name.resolution = Resolution{kind = .Field, symbol = field}
		result = type_field_offset(k.c, operand, int(symbol_of(k.c, field).index), name.span)
	}
	v.type = TYPE_INT
	v.const_value = int_const(k.c, i64(result))
}

// design.md "Built-in procedures": `is_copyable(T)` is false exactly when `T` is
// move-only, the same question the move-only diagnostics ask. `is_union(T)` asks
// what per-variant expansion asks of its subject. Neither evaluates its operand.
@(private = "file")
check_type_predicate_builtin :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, builtin: Builtin_Kind) {
	if !builtin_arity_ok(k, v, ident, "L0322", 1) {
		return
	}
	operand := operand_type(k, v.args[0].value, ident.name, true)
	if operand == INVALID_TYPE {
		return
	}
	// A kind needs no runtime storage, so a reflection descriptor or an
	// interface is simply not a union. Copying asks about runtime values.
	if builtin == .Is_Copyable {
		if !gate_runtime_type(k, operand, expr_span(v.args[0].value)) {
			return
		}
		visiting := make(map[Type_Id]bool, context.temp_allocator)
		hooks_open: bool
		if own := resolving_owned_part(k.c, operand, &visiting, &hooks_open); own != INVALID_TYPE {
			report_own_definition(k, v.span, own, ident.name)
			return
		}
	}
	v.type = TYPE_BOOL
	// design.md "Distinct types": a distinct type over a union is not one here.
	holds := builtin == .Is_Union ? type_kind(k.c, operand) == .Union : !type_clone_disabled(k.c, operand)
	v.const_value = bool_const(holds)
}

// A built-in that measures a runtime value of the type: `type` itself, which a
// parameter may be written with, has none.
@(private = "file")
gate_runtime_type :: proc(k: ^Checker, type: Type_Id, span: Span) -> bool {
	if offender := compile_time_only_component(k.c, type); offender != INVALID_TYPE {
		report_compile_time_only(k, offender, span)
		return false
	}
	return gate_type(k, type, span)
}

// The type an operand denotes, checked once and never evaluated. Only
// `accepts_value` built-ins take a value's type, defaulting an untyped constant
// as a declaration would.
operand_type :: proc(k: ^Checker, e: Expr, builtin: string, accepts_value: bool) -> Type_Id {
	if denoted, checked := resolve_type_expression(k, e); denoted != INVALID_TYPE || !checked {
		return denoted
	}
	base := expr_base(e)
	if !accepts_value {
		errorf(k.c, expr_span(e), "L0386", "`%s` needs a type, found a value of type `%s`", builtin, type_name(k.c, base.type))
		return INVALID_TYPE
	}
	if !type_is_untyped(k.c, base.type) {
		return base.type
	}
	typed := default_type(k.c, base.type)
	if typed == INVALID_TYPE {
		errorf(k.c, expr_span(e), "L0386", "`%s` needs a typed value, found `%s`", builtin, type_name(k.c, base.type))
		return INVALID_TYPE
	}
	return materialize(k, e, typed) ? typed : INVALID_TYPE
}

// design.md "Allocators": `free_all(allocator)`, and design.md "The `unsafe`
// package": `unsafe.free(pointer[, allocator])`. Neither returns anything, and
// an omitted allocator is the default.
@(private = "file")
check_allocation_builtin :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, kind: Builtin_Kind) {
	arity_high := kind == .Free_All ? 1 : 2
	if len(v.args) < 1 || len(v.args) > arity_high {
		errorf(
			k.c,
			v.span,
			"L0490",
			"`%s` takes %s",
			ident.name,
			arity_high == 1 ? "one argument" : "an operand and an optional allocator",
		)
		return
	}
	if !builtin_arguments_ok(k, v) {
		return
	}

	#partial switch kind {
	case .Unsafe_Free:
		pointer := check_single_expr(k, v.args[0].value)
		// `unsafe.free` is spelled through its package, whose import is the gate.
		if pointer == INVALID_TYPE || !check_free_operand(k, v.args[0].value, pointer) {
			return
		}

	case .Free_All:
		// Whether the reset is allowed is region provenance (`src/borrow.odin`).
		if !check_allocator_argument(k, v.args[0].value, expected = "`free_all` names the allocator being reset") {
			return
		}
	}

	if bind_with_allocator(k, v, v.args[0].value) {
		v.type = TYPE_VOID
	}
}

// `unsafe.free` releases the allocation a typed address names: a `[^]T` from
// `unsafe.new`, or a `^mut T` the caller rebuilt. The element type is what the
// allocator is told the size of.
@(private = "file")
check_free_operand :: proc(k: ^Checker, e: Expr, pointer: Type_Id) -> bool {
	info := underlying_info(k.c, pointer)
	if info != nil && (info.kind == .C_Pointer || (info.kind == .Pointer && info.mutable)) {
		return true
	}
	errorf(
		k.c, expr_span(e), "L0493",
		"`unsafe.free` takes the `[^]T` or `^mut T` of an allocation, found `%s`", type_name(k.c, pointer),
	)
	return false
}

// The written destination type of `unsafe.transmute` or `math.wrap`: a variable
// here is a mistake, not `type_of(x)`.
@(private = "file")
check_destination_type :: proc(k: ^Checker, e: Expr, code, builtin: string) -> Type_Id {
	target, checked := resolve_type_expression(k, e)
	if target == INVALID_TYPE && checked {
		errorf(k.c, expr_span(e), code, "`%s` names the destination type first", builtin)
	}
	return target
}

// design.md "`unsafe.transmute`": reads `value`'s storage as a `T`. Only equal
// size and trivial lifecycles are checked; the meaning is the caller's.
@(private = "file")
check_transmute_builtin :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident) {
	name := fmt.tprintf("unsafe.%s", ident.name)
	if !builtin_argument_count_ok(k, v, name, "L0688", 2, "a destination type and a value") || !builtin_arguments_ok(k, v) {
		return
	}
	target := check_destination_type(k, v.args[0].value, "L0688", "unsafe.transmute")
	if target == INVALID_TYPE || !gate_type(k, target, expr_span(v.args[0].value)) {
		return
	}
	source, ok := check_defaulted_operand(k, v.args[1].value)
	if !ok {
		return
	}
	if !transmute_side_ok(k, source, expr_span(v.args[1].value), "source") ||
	   !transmute_side_ok(k, target, expr_span(v.args[0].value), "destination") {
		return
	}
	// design.md "Procedure type": a procedure value is a code pointer, and a
	// pointer destination is `rawptr` or a C pointer.
	if underlying_kind(k.c, target) == .Proc {
		errorf(
			k.c, expr_span(v.args[0].value), "L0688",
			"`unsafe.transmute` cannot make the code pointer `%s`; a pointer destination is `rawptr` or a C pointer",
			type_name(k.c, target),
		)
		return
	}
	source_size, target_size := type_size(k.c, source), type_size(k.c, target)
	if source_size != target_size {
		errorf(
			k.c, v.span, "L0688",
			"`unsafe.transmute` needs equal sizes: `%s` is %d byte%s and `%s` is %d byte%s",
			type_name(k.c, source), source_size, source_size == 1 ? "" : "s",
			type_name(k.c, target), target_size, target_size == 1 ? "" : "s",
		)
		return
	}
	v.bound = bound_exprs(k, v.args[1].value)
	v.type = target
	fold_transmute(k, v, source, target)
}

// A managed side could duplicate or forge an owner, and a borrow carrier a loan
// the analysis never saw. `rawptr` and `[^]T` carry neither. A type written where
// the value goes is compile-time only, with no storage to read.
@(private = "file")
transmute_side_ok :: proc(k: ^Checker, type: Type_Id, span: Span, side: string) -> bool {
	reason := ""
	switch {
	case compile_time_only_component(k.c, type) != INVALID_TYPE:
		reason = "exists only during compilation"
	case type_is_managed(k.c, type):
		reason = "has a non-trivial lifecycle"
	case type_carries_borrow(k.c, type).any:
		reason = "is or contains a reference"
	case underlying_kind(k.c, type) == .Void:
		reason = "has no storage"
	}
	if reason == "" {
		return true
	}
	errorf(
		k.c, span, "L0688",
		"an `unsafe.transmute` %s type must be bitwise-copyable: `%s` %s",
		side, type_name(k.c, type), reason,
	)
	return false
}

// A scalar bit cast of a constant folds, which is how `core:math` spells an
// infinity or a NaN as a constant. An aggregate result is left to the
// evaluator, which a compile-time context asks.
@(private = "file")
fold_transmute :: proc(k: ^Checker, v: ^Expr_Call, source, target: Type_Id) {
	base := expr_base(v.args[1].value)
	if !base_is_const(base) {
		return
	}
	#partial switch underlying_kind(k.c, target) {
	case .Float, .Bool, .Int, .Rune, .Enum, .Typeid, .Allocator_Error:
	case:
		return
	}
	folded, status := transmute_const(k.c, base.const_value, source, target)
	#partial switch status {
	case .Invalid:
		// A `bool` outside {0, 1}, or an enum with no such member.
		errorf(
			k.c, v.span, "L0688",
			"this bit pattern is not a valid `%s`", type_name(k.c, target),
		)
		v.type = INVALID_TYPE
	case .Folded:
		v.const_value = folded
		v.bound = nil
	}
}

// design.md "Type conversion": `math.wrap(T, value)` converts between integer
// types, or between integer vectors of one lane count, keeping the low bits.
@(private = "file")
check_wrap_builtin :: proc(k: ^Checker, v: ^Expr_Call) {
	if !builtin_argument_count_ok(k, v, "math.wrap", "L0712", 2, "a destination type and a value") || !builtin_arguments_ok(k, v) {
		return
	}
	target := check_destination_type(k, v.args[0].value, "L0712", "math.wrap")
	if target == INVALID_TYPE {
		return
	}
	source, ok := check_defaulted_operand(k, v.args[1].value)
	if !ok {
		return
	}
	if !wrap_operands_ok(k.c, source, target) {
		errorf(
			k.c, v.span, "L0712",
			"`math.wrap` converts an integer to an integer type; found `%s` to `%s`",
			type_name(k.c, source), type_name(k.c, target),
		)
		return
	}
	v.bound = bound_exprs(k, v.args[1].value)
	v.type = target
	if base := expr_base(v.args[1].value); const_is_integral(base.const_value) {
		v.const_value = base.const_value
		v.const_value.kind = type_is_rune(k.c, target) ? .Rune : .Integer
		v.const_value.integer = wrap_to_type(k.c, base.const_value.integer, target)
		v.bound = nil
	}
}

// An enum source wraps its backing value; a destination is a plain integer.
@(private = "file")
wrap_operands_ok :: proc(c: ^Compiler, source, target: Type_Id) -> bool {
	from, to := type_underlying(c, source), type_underlying(c, target)
	if type_is_simd(c, from) && type_is_simd(c, to) {
		left, right := type_of(c, from), type_of(c, to)
		if left.count != right.count {
			return false
		}
		from, to = type_underlying(c, left.element), type_underlying(c, right.element)
	}
	integral := type_is_integer(c, from) || type_is_rune(c, from) || underlying_kind(c, from) == .Enum
	return integral && (type_is_integer(c, to) || type_is_rune(c, to))
}

// A copy of `fma_instruction` without the instruction traps on it rather than
// calling LLVM's libcall, the C library's `fma`.
@(private = "file")
check_float_instruction_builtin :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, kind: Builtin_Kind) {
	wanted, shape := 1, "an `f32` or `f64` operand"
	#partial switch kind {
	case .Math_Mod_Instruction:
		wanted, shape = 2, "two `f32` or two `f64` operands"
	case .Math_Fma_Instruction:
		wanted, shape = 3, "three `f32` or three `f64` operands"
	}
	if !builtin_arity_ok(k, v, ident, "L0738", wanted) {
		return
	}
	bound := make([]Expr, wanted, k.c.semantic_allocator)
	operand := INVALID_TYPE
	for arg, index in v.args {
		type, ok := check_defaulted_operand(k, arg.value)
		if !ok {
			return
		}
		if (type != TYPE_F32 && type != TYPE_F64) || (operand != INVALID_TYPE && type != operand) {
			errorf(k.c, expr_span(arg.value), "L0738", "`%s` takes %s; found `%s`", ident.name, shape, type_name(k.c, type))
			return
		}
		operand = type
		bound[index] = arg.value
	}
	v.bound = bound
	v.type = operand
}

// standard-library.md "Integer bit operations": a count, the width, or the
// reversal of a bit pattern. A count is an `int` whatever the operand's width,
// as a length is; a vector answers lane by lane, in a vector of its own type.
@(private = "file")
check_bit_pattern_builtin :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, kind: Builtin_Kind) {
	if !builtin_arity_ok(k, v, ident, "L0738", 1) {
		return
	}
	type, ok := check_integer_operand(k, v.args[0].value, ident, lanes = true)
	if !ok {
		return
	}
	v.bound = bound_exprs(k, v.args[0].value)
	v.type = kind == .Math_Reverse_Bits || simd_operand(k.c, type) ? type : TYPE_INT
	fold_bit_pattern(k, v, kind, type)
}

// A vector's count is a vector of its type, which a lane's scalar splats to, as
// a shift's count is (design.md "Lane-wise operators").
@(private = "file")
check_rotate_builtin :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, kind: Builtin_Kind) {
	if !builtin_arity_ok(k, v, ident, "L0738", 2) {
		return
	}
	value, count := v.args[0].value, v.args[1].value
	type, ok := check_integer_operand(k, value, ident, lanes = true)
	if !ok {
		return
	}
	wanted := simd_operand(k.c, type) ? type : TYPE_INT
	count_type := check_single_expr(k, count, wanted)
	if count_type == INVALID_TYPE {
		return
	}
	lane := wanted != TYPE_INT && assignable(k.c, count_type, type_of(k.c, wanted).element)
	if count_type != wanted && !type_is_untyped(k.c, count_type) && !lane {
		shape := wanted == TYPE_INT ? "an `int` count" : fmt.tprintf("a count of `%s` or of its lane type", type_name(k.c, wanted))
		errorf(k.c, expr_span(count), "L0738", "`%s` takes %s; found `%s`", ident.name, shape, type_name(k.c, count_type))
		return
	}
	if !materialize(k, count, wanted) {
		return
	}
	v.bound = bound_exprs(k, value, count)
	v.type = type
	fold_bit_pattern(k, v, kind, type)
}

// Constant operands fold: a scalar to the operation's value, and a vector lane
// by lane.
@(private = "file")
fold_bit_pattern :: proc(k: ^Checker, v: ^Expr_Call, kind: Builtin_Kind, type: Type_Id) {
	operands: [2]Const_Value
	for bound, index in v.bound {
		operands[index] = expr_base(bound).const_value
		if operands[index].kind != .Integer && operands[index].kind != .Aggregate {
			return
		}
	}
	if !simd_operand(k.c, type) {
		v.const_value = integer_const(bit_pattern_const(k.c, kind, operands[0].integer, operands[1].integer, type))
		return
	}
	info := type_of(k.c, type)
	elements := make([]Const_Value, info.count, k.c.semantic_allocator)
	for &element, index in elements {
		lanes: [2]Big_Int
		for operand, at in operands[:len(v.bound)] {
			lanes[at] = operand.aggregate.elements[index].integer
		}
		element = integer_const(bit_pattern_const(k.c, kind, lanes[0], lanes[1], info.element))
	}
	v.const_value = aggregate_const(k.c, type, elements)
}

// A power-of-two operation reads the value, not its pattern, and takes no
// vector. A constant `next_power_of_two` that does not fit is design.md
// "Integer overflow"'s compile-time diagnostic. An `Option` is not a constant,
// so the checked form folds only by evaluation.
@(private = "file")
check_power_of_two_builtin :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, kind: Builtin_Kind) {
	if !builtin_arity_ok(k, v, ident, "L0738", 1) {
		return
	}
	arg := v.args[0].value
	type, ok := check_integer_operand(k, arg, ident)
	if !ok {
		return
	}
	v.bound = bound_exprs(k, arg)
	if kind == .Math_Checked_Next_Power_Of_Two {
		v.type = option_type(k, type, v.span)
		return
	}
	v.type = kind == .Math_Is_Power_Of_Two ? TYPE_BOOL : type
	base := expr_base(arg)
	if base.const_value.kind != .Integer {
		return
	}
	result, fits := power_of_two_const(k.c, base.const_value.integer, type, kind)
	if !fits {
		report_integer_overflow(k.c, v.span, result.integer, type)
		v.type = INVALID_TYPE
		return
	}
	v.const_value = result
}

// A value of an integer type, distinct ones included; an unfixed constant is an
// `int`. With `lanes`, a vector of integer lanes too.
@(private = "file")
check_integer_operand :: proc(k: ^Checker, e: Expr, ident: ^Expr_Ident, lanes := false) -> (type: Type_Id, ok: bool) {
	type, ok = check_defaulted_operand(k, e)
	if !ok {
		return
	}
	integer := lanes && simd_operand(k.c, type) ? type_of(k.c, type).element : type
	if !type_is_integer(k.c, integer) {
		errorf(k.c, expr_span(e), "L0738", "`%s` takes a value of an integer type; found `%s`", ident.name, type_name(k.c, type))
		return type, false
	}
	return type, true
}

// ------------------------------------------------------- source locations --

// design.md "`source_location() or source_location(<entity>)`" and
// "`caller_location()`": a constant `runtime.Source_Code_Location` for the call,
// or for a named entity's declaration. A `caller_location()` default is folded
// again at every call that omits it, by `default_for_call`.
@(private = "file")
check_location :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, kind: Builtin_Kind) {
	// Positional value arguments only (design.md "Parameters").
	if !builtin_arguments_ok(k, v) {
		return
	}
	type, resolved := runtime_type_named(k, "Source_Code_Location", SOURCE_CODE_LOCATION_LAYOUT[:])
	if !resolved {
		errorf(
			k.c, v.span, "L0573",
			"`%s` produces a `runtime.Source_Code_Location`, and this program's `base:runtime` declares none",
			ident.name,
		)
		return
	}
	span, procedure := v.span, proc_literal_name(k.c, k.proc_literal)
	switch {
	case len(v.args) == 0 && kind == .Caller_Location && k.caller != nil:
		span, procedure = k.caller.span, k.caller.procedure
	case len(v.args) == 0:
	case kind == .Caller_Location:
		errorf(k.c, v.span, "L0573", "`caller_location` takes no arguments, found %d", len(v.args))
		return
	case len(v.args) > 1:
		errorf(k.c, v.span, "L0573", "`source_location` takes at most one name, found %d", len(v.args))
		return
	case:
		// A capture literal's body read a captured name as its place.
		name_operand(&v.args[0])
		ok: bool
		span, procedure, ok = entity_declaration(k, v.args[0].value)
		if !ok {
			return
		}
	}
	if type == INVALID_TYPE {
		return
	}
	v.type = type
	v.const_value = source_location_const(k, type, span, procedure)
}

// `{file, procedure: string_view, line, column: int}`, over the type this
// package's `base:runtime` declares.
@(private = "file")
source_location_const :: proc(k: ^Checker, type: Type_Id, span: Span, procedure: string) -> Const_Value {
	file, line, column := "", 0, 0
	if source := span_source(k.c, span); source != nil {
		file = source.path
		line, column = line_col(source, span.lo)
	}
	elements := make([]Const_Value, 4, k.c.semantic_allocator)
	elements[0] = string_const(file)
	elements[1] = string_const(procedure)
	elements[2] = int_const(k.c, i64(line))
	elements[3] = int_const(k.c, i64(column))
	return aggregate_const(k.c, type, elements)
}

// A call at `at` in the procedure being checked.
caller_site :: proc(k: ^Checker, at: Span) -> Caller_Site {
	return {at, proc_literal_name(k.c, k.proc_literal)}
}

@(private = "file")
proc_literal_name :: proc(c: ^Compiler, literal: ^Expr_Proc) -> string {
	if literal != nil && literal.symbol != INVALID_SYMBOL {
		if sym := symbol_of(c, literal.symbol); sym != nil {
			return identifier_text(c, sym.name)
		}
	}
	return ""
}

// Where a named variable or procedure is declared, and the procedure that
// declaration belongs to: a procedure's own, or for a variable the one around
// it, if any.
@(private = "file")
entity_declaration :: proc(k: ^Checker, e: Expr) -> (span: Span, procedure: string, ok: bool) {
	symbol_id, scope := INVALID_SYMBOL, (^Scope)(nil)
	#partial switch v in e {
	case ^Expr_Ident:
		symbol_id, scope = lookup_symbol_with_scope(k.scope, identifier_of(k.c, v))
	case ^Expr_Selector:
		// An imported package's public declaration, `dependency.greet`.
		symbol_id = named_callee_symbol(k, v)
	}
	if sym := symbol_of(k.c, symbol_id); sym != nil {
		// design.md "Test procedures": naming a test is an error here too.
		if reject_test_procedure_use(k, sym, source_text(k.c, e), expr_span(e)) {
			return
		}
		#partial switch sym.kind {
		case .Proc, .Proc_Group:
			return sym.span, identifier_text(k.c, sym.name), true
		case .Var, .Parameter:
			// A package's variable is in no procedure.
			owner := scope == nil ? nil : (^Expr_Proc)(scope.owner_proc)
			return sym.span, proc_literal_name(k.c, owner), true
		}
	}
	errorf(k.c, expr_span(e), "L0573", "`source_location` takes the name of a variable or a procedure")
	return
}

// The default of `callee`'s parameter `index` for a call at `at` that omits it.
// One holding `caller_location()` is folded for *this* call (design.md
// "`caller_location()`"), and one reading a parameter to its left reads what this call
// binds to it, `bound` (`Default_Parameter`); any other passes through untouched.
default_for_call :: proc(k: ^Checker, callee: ^Symbol, index: int, bound: []Expr, at: Span) -> Expr {
	default := callee.param_defaults[index]
	caller := caller_site(k, at)
	if call, is_call := default.(^Expr_Call); is_call && call.type != INVALID_TYPE && is_caller_location(k.c, call) {
		substituted := new(Expr_Call, k.c.semantic_allocator)
		substituted^ = call^
		substituted.span = at
		substituted.const_value = source_location_const(k, call.type, at, caller.procedure)
		substituted.default_copy = true
		return substituted
	}
	// Nested, as in `caller_location().line`, it has folded into what holds it,
	// so a copy of the default as written is checked for this call, in the scope
	// of the procedure that declares it: a delegated operator's target
	// (design.md "Delegating operators").
	written, kept := k.c.written_defaults[expr_base(default)]
	declared := callee
	for declared != nil && declared.delegated {
		declared = symbol_of(k.c, declared.delegate_target)
	}
	if !kept || declared == nil || declared.decl == nil {
		return default
	}
	literal := decl_proc_literal(declared.decl)
	if literal == nil {
		return default
	}
	saved := k.location
	defer k.location = saved
	enter_symbol_location(k, declared)
	enter_procedure_body(k, literal, declared)
	k.in_default = true
	pointed := make([dynamic]Identifier_Id, context.temp_allocator)
	reads := default_parameters_read(k.c, declared, index, written, bound, &pointed)
	for read in reads {
		install_symbols(k.scope, k.c, {read.symbol})
	}
	k.body.caller = &caller
	clone := clone_expr(k.c, written, {share_literals = true, pointed = pointed[:]})
	mark := len(k.c.diagnostics)
	check_value_expr(k, clone, declared.params[index], .Pass)
	if !keep_call_diagnostics(k.c, mark, declared, index, at) {
		return default
	}
	expr_base(clone).default_copy = true
	if len(reads) > 0 {
		k.c.default_parameters[expr_base(clone)] = reads
	}
	return clone
}

// A parameter that a default copied for one call reads, by a symbol of the call's own:
// the callee's parameter holds what each call binds to it, and is the caller's too where
// the call is recursive.
Default_Parameter :: struct {
	index:       int,
	symbol:      Symbol_Id,
	// The symbol is a pointer to what the call binds, which is a place, or a managed
	// value the call borrows, that the default reads where it is.
	pointed:     bool,
	// What the symbol holds: the argument, or its address when `pointed`.
	initializer: Expr,
}

// The parameters the default `written` of parameter `index` names, and in `pointed` the
// names of those read through a pointer.
@(private = "file")
default_parameters_read :: proc(
	c: ^Compiler, declared: ^Symbol, index: int, written: Expr, bound: []Expr, pointed: ^[dynamic]Identifier_Id,
) -> []Default_Parameter {
	reads := make([dynamic]Default_Parameter, c.semantic_allocator)
	for id, at in declared.param_symbols[:index] {
		parameter := symbol_of(c, id)
		if parameter == nil || !names_identifier(written, identifier_text(c, parameter.name)) {
			continue
		}
		mode := symbol_param_mode(c, declared, at)
		read := Default_Parameter{index = at, initializer = bound[at]}
		local := parameter^
		local.kind, local.mode = .Var, .Value
		// A `self: ^` parameter is a pointer already.
		if read.pointed = mode == .Inout || mode != .Borrow && type_is_managed(c, parameter.type); read.pointed {
			local.type = pointer_to(c, parameter.type, mode == .Inout)
			append(pointed, parameter.name)
		}
		if read.pointed || mode == .Borrow {
			read.initializer = address_of_argument(c, bound[at], local.type)
		}
		read.symbol = new_symbol(c, local)
		append(&reads, read)
	}
	return reads[:]
}

// `&argument`, or `&mut argument`, of the pointer type `type`, unless `argument` is such a
// pointer already, as in `Type.method(&value)`.
@(private = "file")
address_of_argument :: proc(c: ^Compiler, argument: Expr, type: Type_Id) -> Expr {
	base := expr_base(argument)
	if type_is_pointer(c, base.type) && pointer_to_element(c, base.type) == pointer_to_element(c, type) {
		return argument
	}
	address := synth_address(c, argument, carrier_is_mutable(c, type), base.span)
	address.type, address.value_category = type, .Value
	return address
}

// The diagnostics checking a default's copy gave since `mark`, past those its
// declaration gave already, are this call's, and say so. Whether none is an
// error.
@(private = "file")
keep_call_diagnostics :: proc(c: ^Compiler, mark: int, declared: ^Symbol, index: int, at: Span) -> bool {
	taken := take_diagnostics(c, mark, context.temp_allocator)
	clean := true
	for &d in taken {
		clean &&= d.severity != .Error
		if reported_already(c, d) {
			destroy_diagnostic(c, &d)
			continue
		}
		restore_diagnostics(c, {d})
		parameter := symbol_of(c, declared.param_symbols[index])
		add_notef(c, at, "in the default of `%s` for this call", parameter == nil ? "" : identifier_text(c, parameter.name))
	}
	return clean
}

@(private = "file")
reported_already :: proc(c: ^Compiler, d: Diagnostic) -> bool {
	for list in ([2][]Diagnostic{c.diagnostics[:], c.held_diagnostics[:]}) {
		for earlier in list {
			if earlier.severity == d.severity && earlier.span == d.span && earlier.code == d.code && earlier.message == d.message {
				return true
			}
		}
	}
	return false
}

// Keeps the written syntax of `literal`'s defaults that name `caller_location` or a
// parameter for `default_for_call`, before its signature checks them. A default
// whose name resolves elsewhere is only checked again to the same result. A
// procedure literal stays the declaration's own, one value however many calls
// copy the default.
keep_written_defaults :: proc(c: ^Compiler, literal: ^Expr_Proc) {
	names := make([dynamic]string, context.temp_allocator)
	append(&names, "caller_location")
	for parameter in literal.signature.params {
		for entry in parameter.names {
			append(&names, entry.name.text)
		}
		default := parameter.default
		if default != nil && expr_base(default) not_in c.written_defaults && names_identifier(default, ..names[:]) {
			c.written_defaults[expr_base(default)] = clone_expr(c, default, {share_literals = true})
		}
	}
}

// Whether `argument`, bound to `callee`'s parameter `index`, is that parameter's
// default, as declared or copied for its call, which reads the parameters to its
// left rather than the caller's names.
is_default_argument :: proc(callee: ^Symbol, index: int, argument: Expr) -> bool {
	if argument == nil {
		return false
	}
	return expr_base(argument).default_copy || index < len(callee.param_defaults) && argument == callee.param_defaults[index]
}

@(private = "file")
is_caller_location :: proc(c: ^Compiler, call: ^Expr_Call) -> bool {
	sym := symbol_of(c, call.resolution.symbol)
	return sym != nil && sym.kind == .Builtin && sym.builtin == .Caller_Location
}

// Whether `e` holds an identifier spelled as one of `names`, a literal's bare key
// included: whether that is a field's name or a map's key is not known yet.
@(private = "file")
names_identifier :: proc(e: Expr, names: ..string) -> bool {
	names := names
	return type_syntax_any_name(e, &names, proc(data: rawptr, node: Expr) -> bool {
		ident, is_ident := node.(^Expr_Ident)
		return is_ident && slice.contains((^[]string)(data)^, ident.name)
	})
}

// ------------------------------------------------------ runtime metadata --

// design.md "`type` and `typeid`": `type_info_of(id)` maps a runtime `typeid` to
// a read-only `^runtime.Type_Info` from a shared static table. A `typeid` can
// be forged, so the zero id and any id without an entry answer the table's
// entry zero, whose kind is `Invalid`.
@(private = "file")
check_type_info_of :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident) {
	if !builtin_arity_ok(k, v, ident, "L0322", 1) {
		return
	}
	record, resolved := runtime_type_named(k, "Type_Info", TYPE_INFO_LAYOUT[:])
	if !resolved {
		errorf(
			k.c, v.span, "L0575",
			"`type_info_of` produces a `^runtime.Type_Info`, and this program's `base:runtime` declares none",
		)
		return
	}
	if record == INVALID_TYPE {
		return
	}
	operand := check_single_expr(k, v.args[0].value, TYPE_TYPEID)
	if operand == INVALID_TYPE {
		return
	}
	if type_underlying(k.c, operand) != TYPE_TYPEID {
		errorf(
			k.c, expr_span(v.args[0].value), "L0575",
			"`type_info_of` takes a `typeid`, found `%s`", type_name(k.c, operand),
		)
		return
	}
	if committing(k.c) {
		k.c.type_info_requested = true
	}
	v.bound = bound_exprs(k, v.args[0].value)
	v.type = pointer_to(k.c, record, false)
}
