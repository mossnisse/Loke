// Which statements have no way to panic where they start, from the syntax and
// the types alone. The control-flow walk asks, to skip the unwind path of one
// that cannot.
package lokec

// Whether nothing this statement evaluates itself is an operation design.md
// "Panics and unwinding" lists as able to panic. Conservative: a call, an index,
// a slice, an extraction, a copy of a managed value, a signed or rune `+`, `-`,
// `*`, or negation, and a division that a constant divisor does not make safe
// all may. A `drop` panics only through a `drop` hook it runs.
//
// A statement holding others answers for its header alone, which is what runs
// where the statement starts: the control-flow walk asks each statement of a
// block where that one runs, with what the ones before it initialized or moved.
@(private)
stmt_cannot_panic :: proc(c: ^Compiler, stmt: Stmt) -> bool {
	switch s in stmt {
	case ^Decl:
		if s.kind == .Const {
			return true
		}
		if s.via != nil || s.duration != .None || (len(s.values) != 0 && len(s.values) != len(s.symbols)) {
			return false
		}
		for id, index in s.symbols {
			sym := symbol_of(c, id)
			if sym == nil {
				return false
			}
			if index < len(s.values) {
				if moves_whole_local(s.values[index]) {
					continue
				}
				if !expr_cannot_panic(c, s.values[index]) {
					return false
				}
			}
			if !type_is_panic_free_scalar(c, sym.type) {
				return false
			}
		}
		return true
	case ^Stmt_Expr:
		for e in s.exprs {
			if !expr_cannot_panic(c, e) && !drop_cannot_panic(c, e) {
				return false
			}
		}
		return true
	case ^Stmt_Assign:
		if s.op != .Assign || len(s.lhs) != len(s.rhs) {
			return false
		}
		for target in s.lhs {
			if !is_effect_free_place(target) || !expr_cannot_panic(c, target) {
				return false
			}
		}
		for value in s.rhs {
			if !expr_cannot_panic(c, value) {
				return false
			}
		}
		return true
	case ^Stmt_If:
		// An `else if` is walked as this statement's own, so its header counts here.
		return header_cannot_panic(c, s.init, s.cond) && (s.otherwise == nil || stmt_cannot_panic(c, s.otherwise))
	case ^Stmt_For:
		return header_cannot_panic(c, s.init, s.cond) && (s.post == nil || stmt_cannot_panic(c, s.post))
	case ^Stmt_Switch:
		// design.md "switch statement": a value switch compares its subject with
		// each case value, by the `==` the subject's type declares if it has one.
		// Inspecting a union may copy what a case binds.
		if s.kind != .Value || !header_cannot_panic(c, s.init, s.subject) ||
		   s.subject != nil && type_own_equality(c, expr_base(s.subject).type) != INVALID_SYMBOL {
			return false
		}
		for group in s.cases {
			for value in group.values {
				if !expr_cannot_panic(c, value) {
					return false
				}
			}
		}
		return true
	case ^Stmt_Return:
		if s.value == nil {
			return true
		}
		if s.value.is_inout {
			return false
		}
		// A bare local is moved or copied out as a scalar, unless it is cloned.
		_, is_ident := s.value.expr.(^Expr_Ident)
		return is_ident && !s.value.clone_on_return || moves_whole_local(s.value.expr) || expr_cannot_panic(c, s.value.expr)
	case ^Block, ^Stmt_When, ^Stmt_Defer, ^Stmt_Branch, ^Item_Impl:
		// A block and a `when` run only their statements; a `defer` registers its
		// statement and evaluates none of it (design.md "defer statement").
		return true
	case ^Stmt_Error, ^Stmt_Foreach, ^Stmt_Parallel, ^Stmt_Spawn:
	}
	return false
}

// A header's initial statement and its condition or subject, either of which
// may be absent.
@(private = "file")
header_cannot_panic :: proc(c: ^Compiler, init: Stmt, subject: Expr) -> bool {
	return (init == nil || stmt_cannot_panic(c, init)) && (subject == nil || expr_cannot_panic(c, subject))
}

// `move(x)` of a whole local only transfers it.
@(private = "file")
moves_whole_local :: proc(e: Expr) -> bool {
	moved, is_move := e.(^Expr_Move)
	if !is_move {
		return false
	}
	_, is_ident := moved.value.(^Expr_Ident)
	return is_ident
}

// A type whose values copy as plain bits and whose built-in comparisons call
// nothing.
type_is_panic_free_scalar :: proc(c: ^Compiler, type: Type_Id) -> bool {
	#partial switch underlying_kind(c, type) {
	case .Bool, .Int, .Float, .Rune, .Enum, .Pointer, .C_Pointer, .Raw_Pointer:
		return true
	}
	return false
}

// Whether the operation `e` performs once its operands are evaluated may panic,
// as conservatively as `stmt_cannot_panic` asks: a call, an index, a slice,
// arithmetic, a container literal, which allocates, or a read of a managed value,
// which may copy it. A move, a conditional, or a union's construction passes on
// what its operands made.
@(private)
expr_may_panic_itself :: proc(c: ^Compiler, e: Expr) -> bool {
	base := expr_base(e)
	if base == nil || base.has_error {
		return true
	}
	if base_is_const(base) {
		return false
	}
	#partial switch v in e {
	case ^Expr_Move, ^Expr_Cond, ^Expr_Or_Else, ^Expr_Literal, ^Expr_Proc, ^Expr_Range, ^Expr_Propagated_Error:
		return false
	case ^Expr_Call:
		_, construct := v.operation.(Call_Union_Construct)
		return !construct
	case ^Expr_Composite:
		return type_is_container(c, base.type) || composite_copies_managed_element(c, v)
	case ^Expr_Ident, ^Expr_Selector:
		// The `_` of `_ = value` reads nothing.
		return !is_discard(e) && type_is_managed(c, base.type)
	case ^Expr_Postfix:
		return v.boxed || type_is_managed(c, base.type)
	case ^Expr_Unary, ^Expr_Binary:
		return !expr_cannot_panic(c, e)
	}
	return true
}

// Whether evaluating `e` only reads and computes: it calls nothing, cannot panic
// or leave its expression, and takes nothing owned. The compiler may then evaluate
// it later than written, when nothing in between writes what it reads.
@(private)
expr_is_inert :: proc(c: ^Compiler, e: Expr) -> bool {
	if expr_cannot_panic(c, e) {
		return true
	}
	base := expr_base(e)
	if base == nil || base.has_error || expression_converts_storage(e) {
		return false
	}
	#partial switch v in e {
	case ^Expr_Composite:
		kind := underlying_kind(c, base.type)
		if v.capture != nil || kind != .Struct && kind != .Array {
			return false
		}
		for element in v.elements {
			if !expr_is_inert(c, element.value) {
				return false
			}
		}
		return true
	case ^Expr_Ident, ^Expr_Selector, ^Expr_Postfix:
		return !type_is_managed(c, base.type) && expr_cannot_panic_operand(c, e)
	}
	return false
}

@(private)
expr_cannot_panic :: proc(c: ^Compiler, e: Expr) -> bool {
	base := expr_base(e)
	if base == nil || base.has_error {
		return false
	}
	if base_is_const(base) {
		return true
	}
	if !type_is_panic_free_scalar(c, base.type) {
		return false
	}
	#partial switch v in e {
	case ^Expr_Literal:
		return true
	case ^Expr_Ident, ^Expr_Selector, ^Expr_Postfix:
		return expr_cannot_panic_operand(c, e)
	case ^Expr_Unary:
		// design.md "Operator declarations": a distinct scalar may declare its own.
		if v.resolution.kind == .User_Operator {
			return false
		}
		#partial switch v.op {
		case .Amp:
			return is_effect_free_place(v.operand) && expr_cannot_panic_operand(c, v.operand)
		case .Not, .Tilde:
			return expr_cannot_panic(c, v.operand)
		case .Minus:
			return underlying_kind(c, base.type) == .Float && expr_cannot_panic(c, v.operand)
		}
	case ^Expr_Binary:
		if v.resolution.kind != .Builtin_Operator || !expr_cannot_panic(c, v.lhs) || !expr_cannot_panic(c, v.rhs) {
			return false
		}
		#partial switch v.op {
		case .And_And, .Or_Or, .Eq_Eq, .Not_Eq, .Lt, .Lt_Eq, .Gt, .Gt_Eq,
		     .Amp, .Amp_Tilde, .Pipe, .Tilde, .Plus_Wrap, .Minus_Wrap, .Star_Wrap:
			return true
		case .Shl, .Shr:
			// design.md "Arithmetic operators": only a negative count panics, and
			// the checker rejects a constant one.
			count := expr_base(v.rhs)
			return !type_signed(c, count.type) ||
				(count.const_value.kind == .Integer && bi_sign(count.const_value.integer) >= 0)
		case .Plus, .Minus, .Star:
			// design.md "Integer overflow": floating-point arithmetic never panics;
			// integer arithmetic does when the result does not fit.
			return underlying_kind(c, base.type) == .Float
		case .Slash, .Percent:
			// design.md "Integer operators": only an integer divisor of zero, or a
			// signed `MIN / -1`, panics; `MIN % -1` is 0.
			if underlying_kind(c, base.type) == .Float {
				return true
			}
			divisor := expr_base(v.rhs).const_value
			if divisor.kind != .Integer || bi_is_zero(divisor.integer) {
				return false
			}
			minus_one := bi_sign(divisor.integer) < 0 && bi_magnitude_bits(divisor.integer) == 1
			return v.op == .Percent || !type_signed(c, base.type) || !minus_one
		}
	case ^Expr_Cond:
		return expr_cannot_panic(c, v.cond) && expr_cannot_panic(c, v.then) && expr_cannot_panic(c, v.otherwise)
	}
	return false
}

// A place reached by naming a local, selecting a field, or following a
// reference, which is never null (design.md "Pointers"). A selector or `&` only
// names it, which reads nothing it could copy; a scalar read of it copies bits.
@(private = "file")
expr_cannot_panic_operand :: proc(c: ^Compiler, e: Expr) -> bool {
	#partial switch v in e {
	case ^Expr_Ident:
		return true
	case ^Expr_Selector:
		return v.resolution.kind == .Field && expr_cannot_panic_operand(c, v.operand)
	case ^Expr_Postfix:
		return v.op == .Caret && !v.boxed && expr_cannot_panic(c, v.operand)
	}
	return false
}

// design.md "Fixed arrays": a designated index range evaluates its value once
// and copies it to every later slot, and a managed copy may panic.
@(private = "file")
composite_copies_managed_element :: proc(c: ^Compiler, v: ^Expr_Composite) -> bool {
	info := underlying_info(c, v.type)
	if info == nil || info.kind != .Array || !type_is_managed(c, info.element) {
		return false
	}
	for _, index in v.elements {
		if first, end := composite_element_slots(v, index); end - first > 1 {
			return true
		}
	}
	return false
}

// `drop(x)` of a local whose cleanup runs no `drop` hook: releasing storage is
// not among the operations that panic.
@(private = "file")
drop_cannot_panic :: proc(c: ^Compiler, e: Expr) -> bool {
	if !is_builtin_call(c, e, .Drop) {
		return false
	}
	call := e.(^Expr_Call)
	if len(call.args) != 1 {
		return false
	}
	ident, is_ident := call.args[0].value.(^Expr_Ident)
	return is_ident && !type_drop_runs_hook(c, ident.type)
}
