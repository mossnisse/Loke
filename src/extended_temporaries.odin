// Which temporaries a local's declaration or assignment extends to its block's end.
package lokec

// design.md "Temporaries and procedure boundaries": a temporary that a local's
// declaration or whole assignment borrows along an extending path lives until
// the end of the block holding the statement. Marks, for each such value, the
// borrowed nodes from the borrowed value down to the temporary that holds it;
// the borrow checker and the backend each consult the node they materialize.
mark_extended_temporaries :: proc(c: ^Compiler, stmt: Stmt) {
	#partial switch s in stmt {
	case ^Decl:
		if s.kind == .Const || s.top_level || s.destructure.active {
			return
		}
		for value, index in s.values {
			if index < len(s.symbols) && extends_into_local(c, s.symbols[index]) {
				mark_extending_path(c, value)
			}
		}
	case ^Stmt_Assign:
		if s.lowered_inline {
			// Statements in the scope holding `s` lend as `s` does: a `for`
			// update or a deferred statement does not ask.
			for inner in s.lowered.stmts {
				mark_extended_temporaries(c, inner)
			}
			return
		}
		if s.op != .Assign || s.destructure.active || s.lowered != nil {
			return
		}
		for target, index in s.lhs {
			ident, is_ident := target.(^Expr_Ident)
			if is_ident && index < len(s.rhs) && extends_into_local(c, ident.symbol) {
				mark_extending_path(c, s.rhs[index])
			}
		}
	}
}

// A procedure's own variable; a parameter, `static`, or global is not one.
extends_into_local :: proc(c: ^Compiler, id: Symbol_Id) -> bool {
	sym := symbol_of(c, id)
	return sym != nil && sym.kind == .Var && !symbol_outlives_bodies(sym)
}

// The value a local receives: an implicit view conversion borrows the value it
// converts; otherwise the value borrows what its own expression does.
@(private = "file")
mark_extending_path :: proc(c: ^Compiler, value: Expr) {
	base := expr_base(value)
	if base == nil {
		return
	}
	if base.erased_from != INVALID_TYPE || base.view_from != INVALID_TYPE {
		mark_borrowed_temporary(c, value)
	} else {
		mark_borrows_of(c, value)
	}
}

// What a value's expression borrows, before any implicit conversion: `&`,
// `&mut`, and slicing borrow their operand, and reslicing a view borrows what
// the view does, so the path goes on through it. Calls end it, except an
// explicit view or `dyn proc` conversion, which is the implicit one written out
// (design.md "Borrowed callable views"), and a `dyn` conversion of a pointer,
// which views what the pointer borrows (design.md "Borrowed dynamic interface
// values").
@(private = "file")
mark_borrows_of :: proc(c: ^Compiler, value: Expr) {
	if operand, viewing := explicit_view_operand(value); viewing {
		mark_extending_path(c, operand)
		return
	}
	#partial switch v in value {
	case ^Expr_Call:
		if _, erasing := v.operation.(Call_Dyn_Conversion); erasing && len(v.bound) == 1 && v.bound[0] != nil {
			mark_extending_path(c, v.bound[0])
		}
	case ^Expr_Unary:
		if v.op == .Amp {
			mark_borrowed_temporary(c, v.operand)
		}
	case ^Expr_Slice:
		if v.resolution.kind == .User_Operator {
			return
		}
		#partial switch underlying_kind(c, expr_base(v.operand).type) {
		case .Slice, .String_View:
			mark_extending_path(c, v.operand)
		case:
			mark_borrowed_temporary(c, v.operand)
		}
	}
}

// The operand of an explicit view or `dyn proc` conversion, through identity conversions.
explicit_view_operand :: proc(value: Expr) -> (Expr, bool) {
	node := value
	for {
		call, is_call := node.(^Expr_Call)
		if !is_call || len(call.bound) != 1 || call.bound[0] == nil {
			return nil, false
		}
		if _, conversion := call.operation.(Call_Conversion); !conversion {
			return nil, false
		}
		operand := call.bound[0]
		base := expr_base(operand)
		if base == nil {
			return nil, false
		}
		if base.erased_from != INVALID_TYPE || base.view_from != INVALID_TYPE {
			return operand, true
		}
		if base.type != call.type {
			return nil, false
		}
		node = operand
	}
}

// A borrowed value and the projections leading to the value holding it. When
// that value is itself a borrow, a view or a pointer, the borrowed part lives in
// what it borrows, so the path goes on there: `&[dynamic]int{7}[:][0]` extends
// the dynamic array (design.md "Temporaries and procedure boundaries").
@(private = "file")
mark_borrowed_temporary :: proc(c: ^Compiler, value: Expr) {
	whole := value
	for node := value; node != nil; node = part_of(node) {
		expr_base(node).extended = true
		whole = node
	}
	mark_borrows_of(c, whole)
}

// The value `e` is a part of, in whose storage it is, or nil for a whole value:
// what holds a field or a built-in element, and the box of a payload (design.md
// "Owned values"). An enum's `Type.member` resolves as a field too and is part
// of no value, as `pkg.name` and a user operator's result are not.
part_of :: proc(e: Expr) -> Expr {
	#partial switch v in e {
	case ^Expr_Selector:
		if v.resolution.kind == .Field && v.operand != nil && expr_base(v.operand).value_category != .Type {
			return v.operand
		}
	case ^Expr_Index:
		if v.resolution.kind != .User_Operator {
			return v.operand
		}
	case ^Expr_Postfix:
		if v.boxed {
			return v.operand
		}
	}
	return nil
}

// `part_of`, where `e` is in the storage of that value itself: nil too where a
// pointer or a view stands between, whose target the value does not hold.
part_held_in :: proc(c: ^Compiler, e: Expr) -> Expr {
	whole := part_of(e)
	if whole == nil {
		return nil
	}
	type := expr_base(whole).type
	#partial switch v in e {
	case ^Expr_Selector:
		return type_is_pointer(c, type) ? nil : whole
	case ^Expr_Index:
		return underlying_kind(c, type) in Type_Kinds{.Array, .Dynamic_Array, .Map, .Simd} ? whole : nil
	}
	return whole
}

// design.md "`inout` results": the call whose `inout` result `e` is, or is a part of
// with no carrier between, or nil. Such an `e` is a place.
inout_result_holding :: proc(c: ^Compiler, e: Expr) -> Expr {
	at := e
	for at != nil && !names_inout_result(c, at) {
		at = part_held_in(c, at)
	}
	return at
}

// Whether `e` is itself a call, or a user operator's, whose result is `inout`.
names_inout_result :: proc(c: ^Compiler, e: Expr) -> bool {
	#partial switch v in e {
	case ^Expr_Call:
		info := v.dispatch == nil ? underlying_info(c, call_proc_type(c, v)) : nil
		return info != nil && info.result_inout
	case ^Expr_Index, ^Expr_Slice, ^Expr_Binary, ^Expr_Unary:
		resolution := expr_base(e).resolution
		sym := resolution.kind == .User_Operator ? symbol_of(c, resolution.symbol) : nil
		return sym != nil && sym.result_inout
	}
	return false
}

// design.md "Variadic parameters": whether a view of `e`, a `type`, that a call makes
// for itself is of a copy: `e` is in a call's `inout` result and owns nothing, so it
// is read as a `value: T` argument is, and the result's borrow ends there. The
// provenance walk and the emitter both ask, so what is viewed in place is borrowed. A
// capture literal is viewed where it is, since a `dyn proc` view of it may be kept.
viewed_as_copy :: proc(c: ^Compiler, e: Expr, type: Type_Id) -> bool {
	return !type_is_managed(c, type) && !type_is_capture_record(c, type) && inout_result_holding(c, e) != nil
}

// The whole value `e` is a part of: itself, when it is part of none.
whole_of :: proc(e: Expr) -> Expr {
	whole := e
	for outer := part_of(whole); outer != nil; outer = part_of(whole) {
		whole = outer
	}
	return whole
}
