// Runtime text: the operations a `string`, `string_view`, or `cstring_view`
// answers to (design.md "string type", "string type conversions", "C string
// views"). They are compiler-defined because their operand and result types are
// all built in, and Loke has no methods on built-in types.
package lokec

import "core:fmt"

// The two carriers that promise valid UTF-8 and carry a byte length. A
// `cstring_view` makes no encoding promise (design.md).
type_is_utf8_text :: proc(c: ^Compiler, id: Type_Id) -> bool {
	#partial switch underlying_kind(c, id) {
	case .String, .String_View:
		return true
	}
	return false
}

// Whether `v` is the built-in `+` on text. A chain of them is one operation, which
// reads its operands once all of them are evaluated (`emit_text_concat`).
is_builtin_text_concat :: proc(c: ^Compiler, v: ^Expr_Binary) -> bool {
	return v.op == .Plus && v.resolution.kind != .User_Operator && type_is_utf8_text(c, expr_base(v.lhs).type)
}

// Nominal: a `distinct` text type inherits none of these operations (design.md
// "Distinct types").
@(private = "file")
type_is_text :: proc(c: ^Compiler, id: Type_Id) -> bool {
	info := type_of(c, id)
	return info != nil && (info.kind == .String || info.kind == .String_View || info.kind == .CString_View)
}

// `text.op()`, `string.from_runes(...)`, `string.from_utf8(...)` /
// `string_view.from_utf8(...)`, `string_view.from_utf8_prefix(...)`, or
// `cstring_view.from_bytes(...)`. Returns true when the selector named one, so
// the caller stops looking for an ordinary method.
check_text_operation :: proc(k: ^Checker, v: ^Expr_Call, sel: ^Expr_Selector) -> bool {
	name := sel.name.text
	op := text_op_named(name)
	if op == .None && !names_text_constructor(name) {
		return false
	}
	operand := check_receiver(k, sel)
	if operand == INVALID_TYPE {
		return false
	}
	// design.md "string type": an unfixed string receiver is a `string_view` of the
	// literal's static storage, so it takes the view's methods and borrows nothing
	// that ends.
	if operand == TYPE_UNTYPED_STRING && op != .None {
		operand = materialize(k, sel.operand, TYPE_STRING_VIEW) ? TYPE_STRING_VIEW : INVALID_TYPE
	}

	if base := expr_base(sel.operand); base.value_category == .Type {
		for constructor in TEXT_CONSTRUCTORS {
			if constructor.name == name && constructor.target == base.denoted_type {
				check_text_constructor(k, v, constructor)
				return true
			}
		}
		return false
	}
	if op == .None || !type_is_text(k.c, operand) {
		return false
	}

	v.operation = Call_Text{op = op}
	v.resolution = Resolution{kind = .Builtin_Operator}
	v.bound = bound_exprs(k, sel.operand)
	if len(v.args) != 0 {
		errorf(k.c, v.span, "L0561", "`%s` takes no arguments, found %d", name, len(v.args))
		return true
	}
	if !text_op_available(type_of(k.c, operand).kind, op) {
		errorf(k.c, sel.span, "L0561", "`%s` is not available on `%s`", name, type_name(k.c, operand))
		return true
	}

	#partial switch op {
	case .Byte_Len, .Rune_Count:
		v.type = TYPE_INT
	case .Bytes:
		v.type = slice_of(k.c, TYPE_U8, mutable = false)
	case .Runes:
		// design.md "String iteration": the rune traversal is the view's own
		// `Element`, so this borrows rather than copies.
		v.type = TYPE_STRING_VIEW
		ensure_iteration_members(k, TYPE_STRING_VIEW)
	case .Rune_Offsets:
		v.type = container_view_type(k.c, TYPE_STRING_VIEW, .Rune_Offsets)
		ensure_iteration_members(k, v.type)
	case .Copy:
		v.type = TYPE_STRING
	case .To_C_View:
		v.type = TYPE_CSTRING_VIEW
	case .To_Runes:
		// An owner, so its lifecycle members must exist before it is built.
		v.type = dynamic_array_of(k.c, TYPE_RUNE)
		ensure_container_members(k, v.type)
		contribute_lifecycle_members(k, v.type)
	}
	return true
}

// The member each operation is written as, and what an editor shows of it.
Text_Op_Spelling :: struct {
	name:      string,
	signature: string,
}

@(rodata)
TEXT_OPS := [Text_Op]Text_Op_Spelling {
	.None         = {},
	.Byte_Len     = {"byte_len", "proc(self) -> int"},
	.Rune_Count   = {"rune_count", "proc(self) -> int"},
	.Bytes        = {"bytes", "proc(self: ^) -> []u8"},
	.Runes        = {"runes", "proc(self: ^) -> string_view"},
	.Rune_Offsets = {"rune_offsets", "proc(self: ^) -> Rune_Offsets"},
	.Copy         = {"copy", "proc(self) -> string"},
	.To_C_View    = {"to_c_view", "proc(self: ^) -> cstring_view"},
	.To_Runes     = {"to_runes", "proc(self) -> [dynamic]rune"},
}

@(private = "file")
text_op_named :: proc(name: string) -> Text_Op {
	for spelling, op in TEXT_OPS {
		if spelling.name == name {
			return op
		}
	}
	return .None
}

// A `cstring_view` is terminated, not measured, so it has no operation; `to_c_view`
// needs a `string`'s terminator.
text_op_available :: proc(kind: Type_Kind, op: Text_Op) -> bool {
	return op != .None && (kind == .String || kind == .String_View && op != .To_C_View)
}

// A constructor written on a text type, `target.name(...)`.
Text_Constructor :: struct {
	name:   string,
	target: Type_Id,
	op:     Text_Conversion,
	// What an editor shows of it.
	signature: string,
}

@(rodata)
TEXT_CONSTRUCTORS := [?]Text_Constructor {
	{"from_utf8", TYPE_STRING, .String_From_Bytes, "proc(bytes: []u8) -> Option(string)"},
	{"from_utf8", TYPE_STRING_VIEW, .View_From_Bytes, "proc(bytes: []u8) -> Option(string_view)"},
	{"from_utf8_prefix", TYPE_STRING_VIEW, .Prefix_From_Bytes, "proc(bytes: []u8) -> string_view"},
	{"from_bytes", TYPE_CSTRING_VIEW, .C_View_From_Bytes, "proc(bytes: []u8) -> Option(cstring_view)"},
	{"from_runes", TYPE_STRING, .String_From_Runes, "proc(runes: []rune) -> Option(string)"},
}

// Asked before the receiver is checked, so another member's name falls through.
@(private = "file")
names_text_constructor :: proc(name: string) -> bool {
	for constructor in TEXT_CONSTRUCTORS {
		if constructor.name == name {
			return true
		}
	}
	return false
}

// design.md "string type conversions" and "Typed fallibility": the validating
// constructors produce `Option(T)`, `.none` for invalid input, and the prefix
// one a view, since some prefix is always valid. The one argument is a value, by
// position or by name, and a `[dynamic]T` or `[N]T` reads as the slice expected
// (design.md "Implicit type conversions").
@(private = "file")
check_text_constructor :: proc(k: ^Checker, v: ^Expr_Call, constructor: Text_Constructor) {
	op, target := constructor.op, constructor.target
	name := fmt.tprintf("%s.%s", type_name(k.c, target), constructor.name)
	element, parameter := TYPE_U8, "bytes"
	if op == .String_From_Runes {
		element, parameter = TYPE_RUNE, "runes"
	}
	if len(v.args) != 1 {
		errorf(k.c, v.span, "L0561", "`%s` takes one argument, found %d", name, len(v.args))
		return
	}
	arg := v.args[0]
	if arg.mode != .Value || (arg.name.text != "" && arg.name.text != parameter) {
		errorf(k.c, arg.span, "L0561", "`%s` takes one value argument named `%s`", name, parameter)
		return
	}
	expected := slice_of(k.c, element, mutable = false)
	source := check_single_expr(k, arg.value, expected)
	if source == INVALID_TYPE || (array_views_as(k.c, source, expected) && !materialize(k, arg.value, expected)) {
		return
	}
	// design.md "Implicit type conversions": an unfixed string is the `cstring_view`
	// source, read up to its first zero byte and validated like any other.
	if op == .String_From_Bytes && expr_base(arg.value).type == TYPE_UNTYPED_STRING && !materialize(k, arg.value, TYPE_CSTRING_VIEW) {
		return
	}
	// Nominal, like the receivers: a `distinct` slice needs a written conversion.
	source = expr_base(arg.value).type
	info := type_of(k.c, source)
	if op == .String_From_Bytes && info.kind == .CString_View {
		op = .String_From_C_View
	} else if info.kind != .Slice || info.element != element {
		accepted := op == .String_From_Bytes ? " or `cstring_view`" : ""
		errorf(
			k.c, expr_span(arg.value), "L0561", "`%s` takes a `%s`%s, found `%s`",
			name, type_name(k.c, expected), accepted, type_name(k.c, source),
		)
		return
	}
	v.resolution = Resolution{kind = .Builtin_Operator}
	v.operation = Call_Text_Conversion{op = op}
	v.bound = bound_exprs(k, arg.value)
	v.type = op == .Prefix_From_Bytes ? target : option_type(k, target, v.span)
}
