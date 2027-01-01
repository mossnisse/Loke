// Enum members, `Enum.from_int`, and `Enum.values`.
package lokec

// design.md "Enumerations": an enum's members are named constants that need not be
// contiguous, and `_` reserves a representation without declaring one.
resolve_enum_members :: proc(k: ^Checker, type: Type_Id, value: ^Type_Enum) {
	backing := TYPE_INT
	if resolved := resolve_type_reporting(k, value.backing); resolved != INVALID_TYPE {
		if type_is_integer(k.c, resolved) {
			backing = resolved
		} else {
			errorf(k.c, expr_span(value.backing), "L0380", "an enum's backing type must be an integer type")
		}
	}
	bits, signed := type_bits(k.c, backing), type_signed(k.c, backing)
	info := type_of(k.c, type)
	if info != nil {
		info.element = backing
		info.bits = u16(bits)
		info.signed = signed
		info.enum_backing_explicit = value.backing != nil
	}

	members := make([dynamic]Symbol_Id, 0, len(value.fields), k.c.semantic_allocator)
	by_value := new_enum_members(k.c, len(value.fields))
	named := make(map[Identifier_Id]bool, len(value.fields), context.temp_allocator)
	next := bi_from_i64(k.c, 0)
	one := bi_from_i64(k.c, 1)
	for &field in value.fields {
		// The parser reported the missing name, and its place is no member.
		if field.name.text == "" { continue }
		discriminant := next
		if field.value != nil {
			if written, ok := enum_member_value(k, field.value, backing); ok {
				discriminant = written
			}
		} else if !bi_fits(discriminant, bits, signed) {
			errorf(k.c, field.name.span, "L0352", "enum member representation does not fit `%s`", type_name(k.c, backing))
		}
		if field.name.text != "_" {
			name := name_identifier(k.c, field.name)
			if name in named {
				errorf(k.c, field.name.span, "L0304", "`%s` is already a member of this enum", field.name.text)
				continue // no `switch` could cover a second one
			}
			named[name] = true
		}
		field.symbol = new_binding_symbol(k, field.name, .Enum_Member)
		if !integer_map_add(k.c, by_value, discriminant, field.symbol) {
			errorf(k.c, field.name.span, "L0380", "enum variants must have distinct integer representations")
			earlier, _ := integer_map_find(k.c, by_value, discriminant)
			if other := symbol_of(k.c, earlier); other != nil {
				add_notef(k.c, other.span, "`%s` is %s too", identifier_text(k.c, other.name), bi_text(k.c, discriminant))
			}
		}
		if symbol := symbol_of(k.c, field.symbol); symbol != nil {
			symbol.type = type
			symbol.index = u32(len(members))
			symbol.const_value = Const_Value{kind = .Integer, integer = discriminant}
		}
		if field.symbol != INVALID_SYMBOL {
			append(&members, field.symbol)
		}
		next = bi_add(k.c, discriminant, one)
	}
	if info != nil {
		info.fields = members[:]
		info.enum_members = by_value
	}
}

// Looked up, not scanned: a generated enum can have thousands of members, and
// a switch, a constant `from_int`, and the evaluator each ask per value.
@(private = "file")
new_enum_members :: proc(c: ^Compiler, count: int) -> ^Integer_Map(Symbol_Id) {
	return new_clone(new_integer_map(Symbol_Id, count, c.semantic_allocator), c.semantic_allocator)
}

// A member's written value, reported when it is not one the backing type holds.
@(private = "file")
enum_member_value :: proc(k: ^Checker, value: Expr, backing: Type_Id) -> (Big_Int, bool) {
	if check_single_expr(k, value, backing) == INVALID_TYPE {
		return {}, false
	}
	folded, evaluated := require_const(k, value, "an enum member's value", "L0380")
	if !evaluated {
		return {}, false
	}
	if !const_is_integral(folded) {
		errorf(k.c, expr_span(value), "L0380", "an enum member's value must be a constant integer")
		return {}, false
	}
	if !bi_fits(folded.integer, type_bits(k.c, backing), type_signed(k.c, backing)) {
		errorf(
			k.c, expr_span(value), "L0352", "%s is not representable by `%s`",
			bi_text(k.c, folded.integer), type_name(k.c, backing),
		)
		return {}, false
	}
	return folded.integer, true
}

// The member whose value is `value`, or none: a value the type never admits,
// a reserved representation included.
enum_member_by_value :: proc(c: ^Compiler, type: Type_Id, value: Const_Value) -> Symbol_Id {
	info := underlying_info(c, type)
	if info == nil || info.enum_members == nil || value.kind != .Integer {
		return INVALID_SYMBOL
	}
	member, _ := integer_map_find(c, info.enum_members, value.integer)
	return member
}

// An enum the compiler declares, over `int`, numbered in member order.
synth_enum :: proc(c: ^Compiler, name: string, members: []string) -> Type_Id {
	type := new_type(c, Type_Info {
		kind    = .Enum,
		name    = intern_identifier(c, name),
		element = TYPE_INT,
		bits    = u16(type_bits(c, TYPE_INT)),
		signed  = true,
	})
	fields := make([]Symbol_Id, len(members), c.semantic_allocator)
	by_value := new_enum_members(c, len(members))
	for member, index in members {
		value := bi_from_i64(c, i64(index))
		fields[index] = new_symbol(c, Symbol {
			name        = intern_identifier(c, member),
			span        = NO_SPAN,
			kind        = .Enum_Member,
			type        = type,
			index       = u32(index),
			const_value = Const_Value{kind = .Integer, integer = value},
		})
		integer_map_add(c, by_value, value, fields[index])
	}
	info := type_of(c, type)
	info.fields = fields
	info.enum_members = by_value
	return type
}

// The compiler-defined `Enum.from_int` and `Enum.values`, which no `impl` or
// `extend` member may shadow.
enum_builtin_member :: proc(name: string) -> bool {
	return name == "from_int" || name == "values"
}

// A `Type.from_int(...)` or `Type.values()` call on an enum, or false if this
// is not one.
check_enum_builtin :: proc(k: ^Checker, v: ^Expr_Call, sel: ^Expr_Selector) -> bool {
	if !enum_builtin_member(sel.name.text) {
		return false
	}
	subject := receiver_denoted_type(k, sel)
	if subject == INVALID_TYPE || !type_is_enum(k.c, subject) {
		return false
	}
	v.value_category = .Value
	v.resolution = Resolution{kind = .Builtin_Operator}
	// The members are still being resolved, so they cannot be counted or searched.
	if sym := symbol_of(k.c, underlying_info(k.c, subject).symbol); sym != nil && sym.decl != nil && sym.decl.sig_state == .Checking {
		note_unfinished(k.c)
		errorf(k.c, v.span, "L0324", "constant initialisation cycle involving `%s`", type_name(k.c, subject))
		return true
	}
	if sel.name.text == "values" {
		check_enum_values(k, v, subject)
	} else {
		check_enum_from_int(k, v, subject)
	}
	return true
}

// design.md "Integer conversion": validation is a named fallible constructor,
// never a representation-only type conversion.
@(private = "file")
check_enum_from_int :: proc(k: ^Checker, v: ^Expr_Call, subject: Type_Id) {
	if !has_one_plain_argument(v) {
		errorf(k.c, v.span, "L0410", "`%s.from_int` takes exactly one plain integer argument", type_name(k.c, subject))
		return
	}
	// An untyped constant takes the backing type.
	arg := v.args[0].value
	backing := underlying_info(k.c, subject).element
	arg_type := check_single_expr(k, arg, backing)
	if arg_type == INVALID_TYPE || (type_is_untyped(k.c, arg_type) && !materialize(k, arg, backing)) {
		return
	}
	if !type_is_integer(k.c, expr_base(arg).type) {
		errorf(k.c, expr_span(arg), "L0410", "`%s.from_int` takes an integer, found `%s`", type_name(k.c, subject), type_name(k.c, arg_type))
		return
	}
	v.operation = Call_Enum_From_Int{type = subject}
	v.bound = bound_exprs(k, arg)
	v.type = option_type(k, subject, v.span)
	if v.type == INVALID_TYPE {
		return
	}
	if base := expr_base(arg); base_is_const(base) {
		present := enum_member_by_value(k.c, subject, base.const_value) != INVALID_SYMBOL
		index := union_index_of(k.c, v.type, present ? "some" : "none")
		v.const_value = union_const(k.c, v.type, index, present ? base.const_value : Const_Value{})
	}
}

// design.md "Iterating an enumeration".
@(private = "file")
check_enum_values :: proc(k: ^Checker, v: ^Expr_Call, subject: Type_Id) {
	if len(v.args) != 0 {
		errorf(k.c, v.span, "L0460", "`%s.values` takes no arguments", type_name(k.c, subject))
		return
	}
	fields := underlying_info(k.c, subject).fields
	members := make([]Const_Value, len(fields), k.c.semantic_allocator)
	for member, index in fields {
		members[index] = symbol_of(k.c, member).const_value
	}
	v.type = array_of(k.c, subject, u64(len(members)))
	v.const_value = aggregate_const(k.c, v.type, members)
	v.immutable = .Constant
}
