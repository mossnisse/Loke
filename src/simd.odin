// `Simd(T, N)`: its element and lane-count rules, its lane-wise operators, and
// the `core:simd` intrinsics (design.md "SIMD vectors").
//
// `Simd` is predeclared, so it needs no import and can be shadowed.
package lokec

import "core:reflect"

SIMD_MAX_LANES :: 64
SIMD_MAX_BYTES :: 64

// `Simd(T, N)` in type position, for `resolve_predeclared_application`. Reports
// rather than staying silent: once the name is the predeclared one there is no
// other reading to fall back to.
resolve_simd_application :: proc(k: ^Checker, v: ^Expr_Call) -> Type_Id {
	if len(v.args) != 2 || v.args[0].name.text != "" || v.args[1].name.text != "" ||
	   v.args[0].mode != .Value || v.args[1].mode != .Value {
		errorf(k.c, v.span, "L0681", "`Simd` takes an element type and a lane count, as in `Simd(f32, 4)`")
		return INVALID_TYPE
	}
	element := resolve_type_reporting(k, v.args[0].value)
	if element == INVALID_TYPE {
		return INVALID_TYPE
	}
	if !simd_element_permitted(k.c, element) {
		errorf(
			k.c, expr_span(v.args[0].value), "L0682",
			"`%s` is not a SIMD lane type; lanes are `bool`, an integer up to 64 bits, or a float",
			type_name(k.c, element),
		)
		return INVALID_TYPE
	}
	count, counted := constant_count(k, v.args[1].value, "a SIMD lane count", "L0683")
	if !counted || !simd_lane_count_permitted(k, v.args[1].value, element, count) {
		return INVALID_TYPE
	}
	return simd_of(k.c, element, count)
}

@(private = "file")
simd_element_permitted :: proc(c: ^Compiler, element: Type_Id) -> bool {
	info := underlying_info(c, element)
	if info == nil {
		return false
	}
	#partial switch info.kind {
	case .Bool, .Float:
		return true
	case .Int:
		return info.bits <= 64
	}
	return false
}

@(private = "file")
simd_lane_count_permitted :: proc(k: ^Checker, written: Expr, element: Type_Id, count: u64) -> bool {
	if count == 0 || count > SIMD_MAX_LANES || (count & (count - 1)) != 0 {
		errorf(
			k.c, expr_span(written), "L0683",
			"a SIMD lane count is a power of two from 1 through %d, found %d",
			SIMD_MAX_LANES, count,
		)
		return false
	}
	if bytes := type_size(k.c, element) * count; bytes > SIMD_MAX_BYTES {
		errorf(
			k.c, expr_span(written), "L0683",
			"`Simd(%s, %d)` is %d bytes; a SIMD vector is at most %d",
			type_name(k.c, element), count, bytes, SIMD_MAX_BYTES,
		)
		return false
	}
	return true
}

type_is_simd :: proc(c: ^Compiler, id: Type_Id) -> bool {
	return underlying_kind(c, id) == .Simd
}

// Nominal, where `type_is_simd` reaches through: a `distinct` type inherits
// none of the underlying type's operations, so `distinct Simd(f32, 4)` reaches
// the operators and the intrinsics through an overload, as `distinct f64` does.
// `builtin_operator_applies` rejects `.Distinct` the same way, and the two must
// answer alike or `v += x` and `v = v + x` would disagree.
simd_operand :: proc(c: ^Compiler, id: Type_Id) -> bool {
	return type_kind(c, id) == .Simd
}

// `v[i]`. The index must be a constant in range: a dynamic lane index has no
// efficient lowering and hides a store-and-reload the source did not write.
check_simd_index :: proc(
	k: ^Checker, v: ^Expr_Index, info: ^Type_Info, vector: Type_Id,
	operand: ^Expr_Base, through_pointer: bool, pointer_mutable: bool,
) {
	if check_single_expr(k, v.indices[0], TYPE_INT) == INVALID_TYPE {
		return
	}
	if !materialize(k, v.indices[0], TYPE_INT) { return }
	index := expr_base(v.indices[0])
	if !type_is_integer(k.c, index.type) {
		errorf(k.c, expr_span(v.indices[0]), "L0684", "a lane index must be an integer, found `%s`", type_name(k.c, index.type))
		return
	}
	if index.const_value.kind != .Integer {
		errorf(
			k.c, expr_span(v.indices[0]), "L0684",
			"a lane index must be a constant; `%s` has %d lanes, and a runtime lane index has no efficient lowering",
			type_name(k.c, vector), info.count,
		)
		add_notef(k.c, v.span, "use a fixed array when the index is a runtime value")
		return
	}
	value, fits := bi_to_i64(k.c, index.const_value.integer)
	if !fits || value < 0 || u64(value) >= info.count {
		errorf(
			k.c, expr_span(v.indices[0]), "L0685",
			"lane %s is out of range for `%s`",
			bi_text(k.c, index.const_value.integer), type_name(k.c, vector),
		)
		return
	}

	v.type = info.element
	v.value_category = .Place
	inherit_capability(&v.base, operand, through_pointer, pointer_mutable)
	fold_constant_element(v, operand, value)
}

// ----------------------------------------------------------- operators --

// Lane-wise, both operands at one vector type after splatting. Answered ahead
// of the scalar table rather than by widening `type_is_numeric` and friends, so
// that "is this arithmetic?" keeps its meaning everywhere else in the checker.
check_simd_binary :: proc(k: ^Checker, v: ^Expr_Binary, lhs, rhs: Type_Id) {
	vector, other := simd_operands(k.c, lhs, rhs)
	if type_is_simd(k.c, other) && other != vector {
		errorf(
			k.c, v.op_span, "L0686",
			"`%s` applies lane-wise to one vector type; `%s` and `%s` are different vector types",
			operator_text(v.op), type_name(k.c, lhs), type_name(k.c, rhs),
		)
		return
	}
	info := type_of(k.c, vector)
	// A shift's count splats like any other operand; the scalar rule that a count
	// keeps its own type has nothing lane-wise to mean.
	if !simd_splat_operands(k, v, vector, info.element) {
		return
	}
	if !simd_operator_applies(k.c, v.op, info.element) {
		errorf(
			k.c, v.op_span, "L0686",
			"`%s` does not apply to `%s` lanes",
			operator_text(v.op), type_name(k.c, info.element),
		)
		return
	}
	if reject_constant_lanes(k, v.op, v.op_span, v.rhs, vector) {
		return
	}
	// A comparison makes a mask, not a `bool`: not an `if` condition until
	// `simd.any` reduces it.
	v.type = comparison_operator(v.op) ? simd_of(k.c, TYPE_BOOL, info.count) : vector
	fold_simd_binary(k, v)
}

// The vector operand of a lane-wise operator, one of whose operands is one, and
// the operand it meets.
simd_operands :: proc(c: ^Compiler, lhs, rhs: Type_Id) -> (vector, other: Type_Id) {
	return simd_operand(c, lhs) ? lhs : rhs, simd_operand(c, lhs) ? rhs : lhs
}

// Whether `other` meets `vector` in a built-in lane-wise operator: `vector`
// itself, or a scalar that splats to it. `v + x` and `v += x` both ask, and an
// overload is found only where this says no.
simd_operand_is_builtin :: proc(c: ^Compiler, vector, other: Type_Id) -> bool {
	return other == vector || (!type_is_simd(c, other) && assignable(c, other, type_of(c, vector).element))
}

// design.md "Lane-wise operators": a constant negative count lane and a constant
// zero divisor lane are errors, whatever the other lanes hold. `right` is the
// right operand of `v op c` or `v op= c`, at the type `vector`.
reject_constant_lanes :: proc(k: ^Checker, op: Token_Kind, op_span: Span, right: Expr, vector: Type_Id) -> bool {
	shift := op == .Shl || op == .Shr
	if !shift && op != .Slash && op != .Percent {
		return false
	}
	info := underlying_info(k.c, vector)
	for index in 0 ..< int(info.count) {
		lane, known := constant_lane(k, right, info.element, index)
		if !known || (lane.kind != .Integer && lane.kind != .Rune) {
			continue
		}
		if shift && bi_sign(lane.integer) < 0 {
			errorf(
				k.c, expr_span(right), "L0356", "a shift count cannot be negative, found %s in lane %d",
				bi_text(k.c, lane.integer), index,
			)
			return true
		}
		if !shift && bi_is_zero(lane.integer) {
			errorf(k.c, op_span, "L0319", "division by zero in lane %d", index)
			return true
		}
	}
	return false
}

// Lane `index` of a vector operand, where the checker knows it: any lane of a
// constant, and of a literal with a runtime lane the ones it wrote as constants
// and the ones it left out, which are zero (design.md "Construction and
// conversion"). A literal's lanes are positional (`check_array_literal`).
@(private = "file")
constant_lane :: proc(k: ^Checker, vector: Expr, element: Type_Id, index: int) -> (lane: Const_Value, known: bool) {
	if base := expr_base(vector); base_is_const(base) {
		return base.const_value.aggregate.elements[index], true
	}
	literal, is_literal := vector.(^Expr_Composite)
	if !is_literal {
		return {}, false
	}
	if index >= len(literal.elements) {
		return zero_const(k.c, element)
	}
	written := expr_base(literal.elements[index].value)
	return written.const_value, base_is_const(written)
}

@(private = "file")
fold_simd_binary :: proc(k: ^Checker, v: ^Expr_Binary) {
	left, right := expr_base(v.lhs), expr_base(v.rhs)
	if !base_is_const(left) || !base_is_const(right) {
		return
	}
	info := underlying_info(k.c, v.type)
	elements := make([]Const_Value, info.count, k.c.semantic_allocator)
	for index in 0 ..< int(info.count) {
		a, b := left.const_value.aggregate.elements[index], right.const_value.aggregate.elements[index]
		if comparison_operator(v.op) {
			result, ok := fold_comparison(k.c, v.op, a, b)
			if !ok {
				return
			}
			elements[index] = bool_const(result)
			continue
		}
		folded, ok := fold_arithmetic(k.c, v.op, v.op_span, a, b, info.element)
		if !ok {
			v.type = INVALID_TYPE
			return
		}
		elements[index] = folded
	}
	v.const_value = aggregate_const(k.c, v.type, elements)
}

// A scalar operand splats. Materialising it at the vector type makes a written
// constant the splat aggregate and records `splat_from` on a runtime scalar, so
// both operands reach the backend as the vector.
@(private = "file")
simd_splat_operands :: proc(k: ^Checker, v: ^Expr_Binary, vector, element: Type_Id) -> bool {
	ok := true
	for side in ([2]Expr{v.lhs, v.rhs}) {
		base := expr_base(side)
		if base.type == vector {
			continue
		}
		if !base_is_const(base) && !assignable(k.c, base.type, element) {
			errorf(
				k.c, v.op_span, "L0686",
				"`%s` is neither `%s` nor one of its lanes",
				type_name(k.c, base.type), type_name(k.c, vector),
			)
			ok = false
			continue
		}
		if !materialize(k, side, vector) {
			ok = false
		}
	}
	return ok
}

// design.md's operator table, read by lane type. `builtin_operator_applies`
// reads it too, so `v += 1` and `v = v + 1` answer alike.
simd_operator_applies :: proc(c: ^Compiler, op: Token_Kind, element: Type_Id) -> bool {
	integer := type_is_integer(c, element)
	float := type_is_float(c, element)
	boolean := type_is_boolean(c, element)
	#partial switch op {
	case .Plus, .Minus, .Star, .Slash:
		return integer || float
	case .Plus_Wrap, .Minus_Wrap, .Star_Wrap, .Percent, .Shl, .Shr:
		return integer
	case .Amp, .Pipe, .Tilde, .Amp_Tilde:
		return integer || boolean
	case .Eq_Eq, .Not_Eq:
		return integer || float || boolean
	case .Lt, .Lt_Eq, .Gt, .Gt_Eq:
		return integer || float
	}
	return false
}

// `-v` and `~v`. Not `!v`: a mask is negated with `~`, and `!` stays scalar.
simd_unary_applies :: proc(c: ^Compiler, op: Token_Kind, element: Type_Id) -> bool {
	#partial switch op {
	case .Minus:
		return (type_is_integer(c, element) && type_signed(c, element)) || type_is_float(c, element)
	case .Tilde:
		return type_is_integer(c, element) || type_is_boolean(c, element)
	}
	return false
}

check_simd_unary :: proc(k: ^Checker, v: ^Expr_Unary, operand: Type_Id) {
	info := type_of(k.c, operand)
	element := info.element
	if !simd_unary_applies(k.c, v.op, element) {
		errorf(
			k.c, v.op_span, "L0686",
			"unary `%s` does not apply to `%s` lanes",
			operator_text(v.op), type_name(k.c, element),
		)
		if v.op == .Not {
			add_notef(k.c, v.op_span, "a lane mask is negated with `~`")
		}
		return
	}
	v.type = operand
	operand_base := expr_base(v.operand)
	if !base_is_const(operand_base) {
		return
	}
	elements := make([]Const_Value, info.count, k.c.semantic_allocator)
	for lane, index in operand_base.const_value.aggregate.elements {
		folded, ok := fold_unary(k.c, v.op, v.op_span, lane, element)
		if !ok {
			v.type = INVALID_TYPE
			return
		}
		elements[index] = folded
	}
	v.const_value = aggregate_const(k.c, v.type, elements)
}

reject_simd_logical :: proc(k: ^Checker, v: ^Expr_Binary, lhs, rhs: Type_Id) -> bool {
	if !simd_operand(k.c, lhs) && !simd_operand(k.c, rhs) {
		return false
	}
	errorf(
		k.c, v.op_span, "L0686",
		"`%s` short-circuits, so it does not apply lane-wise; use `%s` on the masks",
		operator_text(v.op), v.op == .And_And ? "&" : "|",
	)
	return true
}

// ------------------------------------------------------- `core:simd` --

// The folds, matched by member name against the `Fold` enum `core:simd`
// declares. Only that package can reach the intrinsic, so the constant needs no
// bound compiler-side identity the way an atomic ordering does.
Simd_Fold :: enum {
	Add,
	Mul,
	Min,
	Max,
	Any,
	All,
}

// Only `core:simd` reaches these. The bundled package's signatures settle the
// operands' shapes, but an import collection can replace it (compiler-guide.md
// "Import collections"), so each shape the backend relies on is checked here.
check_simd_builtin :: proc(k: ^Checker, v: ^Expr_Call, ident: ^Expr_Ident, kind: Builtin_Kind) {
	v.value_category = .Value
	if !builtin_arity_ok(k, v, ident, "L0687", kind == .Simd_Select ? 3 : 2) {
		return
	}
	if kind == .Simd_Select {
		if check_simd_select(k, v) {
			v.bound = bound_exprs(k, v.args[0].value, v.args[1].value, v.args[2].value)
		}
	} else if check_simd_reduce(k, v) {
		v.bound = bound_exprs(k, v.args[0].value)
	}
}

// Whether one of `a` and `b` is a vector and the other an array of its lanes:
// the same elements in the same order, apart from alignment.
vector_and_its_array :: proc(c: ^Compiler, a, b: Type_Id) -> bool {
	x, y := underlying_info(c, a), underlying_info(c, b)
	if x == nil || y == nil || x.element != y.element || x.count != y.count {
		return false
	}
	return x.kind == .Simd && y.kind == .Array || x.kind == .Array && y.kind == .Simd
}

// A lane mask and two vectors of one type, with a lane of the mask for each of
// theirs.
@(private = "file")
check_simd_select :: proc(k: ^Checker, v: ^Expr_Call) -> bool {
	types: [3]Type_Id
	for arg, index in v.args {
		types[index] = check_single_expr(k, arg.value)
		if types[index] == INVALID_TYPE {
			return false
		}
	}
	if !type_is_simd(k.c, types[0]) || !type_is_simd(k.c, types[1]) || types[1] != types[2] ||
	   !type_is_boolean(k.c, underlying_info(k.c, types[0]).element) ||
	   underlying_info(k.c, types[0]).count != underlying_info(k.c, types[1]).count {
		errorf(
			k.c, v.span, "L0687",
			"`simd_select` takes a lane mask and two vectors of one type with as many lanes, found `%s`, `%s`, and `%s`",
			type_name(k.c, types[0]), type_name(k.c, types[1]), type_name(k.c, types[2]),
		)
		return false
	}
	v.type = types[1]
	return true
}

// The reductions, plus `any` and `all` over a mask.
@(private = "file")
check_simd_reduce :: proc(k: ^Checker, v: ^Expr_Call) -> bool {
	vector := check_single_expr(k, v.args[0].value)
	if vector == INVALID_TYPE {
		return false
	}
	if !type_is_simd(k.c, vector) {
		errorf(k.c, expr_span(v.args[0].value), "L0687", "`simd_reduce` folds a SIMD vector, found `%s`", type_name(k.c, vector))
		return false
	}
	info := underlying_info(k.c, vector)
	fold := simd_written_fold(k, v.args[1].value) or_return
	mask := type_is_boolean(k.c, info.element)
	if mask != (fold == .Any || fold == .All) {
		errorf(
			k.c, expr_span(v.args[1].value), "L0687",
			mask ? "`%s` folds numeric lanes, and `%s` is a lane mask" : "`%s` folds a lane mask, and `%s` has numeric lanes",
			reflect.enum_string(fold), type_name(k.c, vector),
		)
		return false
	}
	v.type = mask ? TYPE_BOOL : info.element
	v.operation = Call_Simd_Reduce{fold = fold}
	return true
}

// The `Fold` member a call wrote.
@(private = "file")
simd_written_fold :: proc(k: ^Checker, written: Expr) -> (Simd_Fold, bool) {
	if check_single_expr(k, written) == INVALID_TYPE {
		return .Add, false
	}
	base := expr_base(written)
	member := symbol_of(k.c, enum_member_by_value(k.c, base.type, base.const_value))
	if member != nil {
		if fold, named := reflect.enum_from_name(Simd_Fold, identifier_text(k.c, member.name)); named {
			return fold, true
		}
	}
	// A replaced `core:simd` can pass a runtime value, or a member the
	// compiler has no instruction for.
	errorf(k.c, expr_span(written), "L0687", "a SIMD fold must be a constant `Add`, `Mul`, `Min`, `Max`, `Any`, or `All`")
	return .Add, false
}
