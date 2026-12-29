// Constant values and their arithmetic, shared by the checker and the
// compile-time evaluator so both fold identically. `src/bigint.odin` is the
// arbitrary-precision integer half and `src/const_float.odin` the exact float one.
package lokec

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

Const_Kind :: enum u8 {
	Invalid,
	Integer,
	Boolean,
	Float,
	String,
	Rune,
	Nil,
	Type,
	Procedure,
	Address,
	Aggregate,
}

// Struct, array, and union constants. Behind a pointer so `Const_Value` stays a
// fixed-size value an AST node can embed.
Const_Aggregate :: struct {
	type:     Type_Id,
	elements: []Const_Value,
	// For a union constant: the variant held, with `elements[0]` its payload (an
	// `Invalid` value when the variant is payloadless).
	variant:  int,
}

// design.md "Materialization": where a named constant is stored, or the part of it
// that `path` reaches, by the index of each field or element on the way in.
Const_Address :: struct {
	constant: Materialized_Key,
	path:     []int,
}

// Text is source/compilation backed; `integer` is arena-owned and immutable
// after publication (see `src/bigint.odin`).
Const_Value :: struct {
	kind:       Const_Kind,
	boolean:    bool,
	float_bits: u16,     // the semantic width a Float was last rounded to
	type_value: Type_Id,
	using payload: Const_Payload,
}

// Every expression holds a `Const_Value`, so what its kinds hold shares storage: a
// field may be read only once `kind` is one that has it, or is `.Nil` or `.Invalid`,
// whose payload is all zero.
Const_Payload :: struct #raw_union {
	integer:    Big_Int, // an Integer's, a Rune's, and a Type's known only by number
	using number: Const_Float,
	text:       string, // a String's
	aggregate:  ^Const_Aggregate,
	procedure:  Symbol_Id, // a Procedure's
	address:    ^Const_Address, // an Address's
}

Const_Float :: struct {
	float:      f64,
	// The exact encoding at `float_bits`. `float` alone cannot carry it: an f32
	// signalling NaN round-tripped through the f64 field comes back quiet, so
	// `unsafe.transmute(u32, x)` would not answer the bits it was handed.
	float_raw:  u64,
	// A finite unfixed Float's exact value, so a destination rounds it once
	// (design.md "Number literals"); `float` is its nearest `f64`. Nil for a
	// typed Float, an infinity, or a NaN.
	exact:      ^Rational,
}

// What `value` is made of, or nil for one that is no aggregate or is all zero.
const_aggregate :: proc(value: Const_Value) -> ^Const_Aggregate {
	return value.kind == .Aggregate ? value.aggregate : nil
}

procedure_const :: proc(procedure: Symbol_Id) -> Const_Value {
	return Const_Value{kind = .Procedure, procedure = procedure}
}

// A `procedure_const` that outlives the check: a call through any value of its type
// may then reach the procedure (design.md "Global write effects").
keep_procedure_const :: proc(c: ^Compiler, procedure: Symbol_Id) -> Const_Value {
	c.constant_procedures[procedure] = true
	return procedure_const(procedure)
}

integer_const :: proc(value: Big_Int) -> Const_Value {
	return Const_Value{kind = .Integer, integer = value}
}

int_const :: proc(c: ^Compiler, value: i64) -> Const_Value {
	return Const_Value{kind = .Integer, integer = bi_from_i64(c, value)}
}

rune_const :: proc(value: Big_Int) -> Const_Value {
	return Const_Value{kind = .Rune, integer = value}
}

string_const :: proc(text: string) -> Const_Value {
	return Const_Value{kind = .String, text = text}
}

bool_const :: proc(value: bool) -> Const_Value {
	return Const_Value{kind = .Boolean, boolean = value}
}

nil_const :: proc() -> Const_Value {
	return Const_Value{kind = .Nil}
}

type_const :: proc(type: Type_Id) -> Const_Value {
	return Const_Value{kind = .Type, type_value = type}
}

// `value` rounded to `bits`: the encoding is the rounding, and the numeric view
// is read back from it.
float_const :: proc(value: f64, bits: u16) -> Const_Value {
	return float_bits_const(float_pattern(value, bits), bits)
}

aggregate_const :: proc(c: ^Compiler, type: Type_Id, elements: []Const_Value) -> Const_Value {
	aggregate := new(Const_Aggregate, c.semantic_allocator)
	aggregate.type = type
	aggregate.elements = elements
	return Const_Value{kind = .Aggregate, aggregate = aggregate}
}

// The `unsafe.transmute` direction: exact bits in, the nearest `f64` view of
// them alongside for every ordinary constant operation.
float_bits_const :: proc(raw: u64, bits: u16) -> Const_Value {
	return Const_Value{kind = .Float, float = float_from_pattern(raw, bits), float_bits = bits, float_raw = raw}
}

// The compile-time value of `core:math.count_ones`, `leading_zeros`,
// `trailing_zeros`, or `bit_width` (`builtin`) of `value` as a `bits`-wide
// integer. Zero has `bits` leading and trailing zeros, as LLVM's `ctlz` and
// `cttz` with a defined zero result give, and so a bit width of 0.
bit_count :: proc(value: Big_Int, bits: int, builtin: Builtin_Kind) -> int {
	x := bi_pattern(value, bits)
	#partial switch builtin {
	case .Math_Count_Ones:
		return int(intrinsics.count_ones(x))
	case .Math_Leading_Zeros:
		return int(intrinsics.count_leading_zeros(x)) - (128 - bits)
	case .Math_Bit_Width:
		return 128 - int(intrinsics.count_leading_zeros(x))
	}
	return x == 0 ? bits : int(intrinsics.count_trailing_zeros(x))
}

// The compile-time value of a `core:math` operation that reads a bit pattern
// (`builtin`): a count or the width of `value`, an integer of type `type`, its
// reversal, or its rotation by `count`, which only a rotation reads.
bit_pattern_const :: proc(c: ^Compiler, builtin: Builtin_Kind, value, count: Big_Int, type: Type_Id, allocator: mem.Allocator = {}) -> Big_Int {
	storage := value_allocator(c, allocator)
	bits := type_bits(c, type)
	#partial switch builtin {
	case .Math_Rotate_Left, .Math_Rotate_Right:
		return rotate_const(c, value, count, type, builtin, storage)
	case .Math_Reverse_Bits:
		reversed := intrinsics.reverse_bits(bi_pattern(value, bits)) >> uint(128 - bits)
		return bi_from_pattern(storage, reversed, bits, type_signed(c, type))
	}
	return bi_from_i64(storage, i64(bit_count(value, bits, builtin)))
}

// The compile-time value of `core:math.is_power_of_two` or `next_power_of_two`
// (`builtin`) of `value`, of integer type `type`. Both read the value: a power
// of two is positive, and every value up to 1 rounds up to 1. A
// `next_power_of_two` that does not fit `type` is not `fits`, and `result` is
// then the mathematical power, for the overflow diagnostic.
power_of_two_const :: proc(c: ^Compiler, value: Big_Int, type: Type_Id, builtin: Builtin_Kind, allocator: mem.Allocator = {}) -> (result: Const_Value, fits: bool) {
	storage := value_allocator(c, allocator)
	bits := type_bits(c, type)
	x := bi_pattern(value, bits)
	if builtin == .Math_Is_Power_Of_Two {
		return bool_const(bi_sign(value) > 0 && intrinsics.count_ones(x) == 1), true
	}
	if bi_sign(value) <= 0 || bi_magnitude_bits(value) == 1 {
		return integer_const(bi_from_i64(storage, 1)), true
	}
	// `value` is above 1 here, so its pattern is its value.
	exponent := 128 - int(intrinsics.count_leading_zeros(x - 1))
	return integer_const(bi_pow2(storage, exponent)), exponent < bits - (type_signed(c, type) ? 1 : 0)
}

// The compile-time value of `core:math.rotate_left` or `rotate_right`
// (`builtin`): `value` of integer type `type` rotated by `count` modulo its
// width, which the floored remainder makes a left rotation for a negative
// right count and the reverse.
rotate_const :: proc(c: ^Compiler, value, count: Big_Int, type: Type_Id, builtin: Builtin_Kind, allocator: mem.Allocator = {}) -> Big_Int {
	storage := value_allocator(c, allocator)
	bits := type_bits(c, type)
	amount, _ := bi_to_i64(storage, count)
	left := int(amount) & (bits - 1)
	if builtin == .Math_Rotate_Right {
		left = (bits - left) % bits
	}
	rotated := bi_pattern(value, bits)
	if left != 0 {
		rotated = rotated << uint(left) | rotated >> uint(bits - left)
		if bits < 128 {
			rotated &= u128(1) << uint(bits) - 1
		}
	}
	return bi_from_pattern(storage, rotated, bits, type_signed(c, type))
}

value_allocator :: proc(c: ^Compiler, requested: mem.Allocator) -> mem.Allocator {
	return requested.procedure == nil ? c.semantic_allocator : requested
}

fold_arithmetic :: proc(
	c: ^Compiler,
	op: Token_Kind,
	op_span: Span,
	a, b: Const_Value,
	type: Type_Id,
	allocator: mem.Allocator = {},
) -> (Const_Value, bool) {
	switch {
	case a.kind == .Invalid || b.kind == .Invalid:
		// An operand already reported, whose failure is not repeated.
		return Const_Value{}, false
	case a.kind == .String && b.kind == .String && op == .Plus:
		joined, err := strings.concatenate({a.text, b.text}, value_allocator(c, allocator))
		return string_const(joined), err == nil
	case a.kind == .Float && b.kind == .Float && type_is_untyped(c, type):
		if folded, status, ok := fold_unfixed_float(op, a, b, value_allocator(c, allocator)); ok {
			if status == .Too_Large {
				errorf(c, op_span, "L0390", "the unfixed result of `%s` is too large to fold exactly", operator_text(op))
			}
			return folded, status == .Exact
		}
	case a.kind == .Float && b.kind == .Float:
		if result, ok := fold_float(op, a.float, b.float); ok {
			return float_const(result, u16(type_bits(c, type))), true
		}
	case a.kind == .Boolean && b.kind == .Boolean:
		// design.md "SIMD vectors": bitwise operators apply to `bool` lanes too.
		if result, ok := fold_bool(op, a.boolean, b.boolean); ok {
			return bool_const(result), true
		}
	case const_is_integral(a) && const_is_integral(b):
		result, ok := fold_integer(c, op, op_span, a.integer, b.integer, type, value_allocator(c, allocator))
		return Const_Value{kind = a.kind, integer = result}, ok
	}
	report_inapplicable_operator(c, op, op_span, type)
	return Const_Value{}, false
}

@(private = "file")
report_inapplicable_operator :: proc(c: ^Compiler, op: Token_Kind, op_span: Span, type: Type_Id) {
	errorf(c, op_span, "L0355", "`%s` does not apply to `%s`", operator_text(op), type_name(c, type))
}

// A scalar unary operator, or one lane of a vector's. `~` on a boolean is a mask
// lane's.
fold_unary :: proc(
	c: ^Compiler,
	op: Token_Kind,
	op_span: Span,
	value: Const_Value,
	type: Type_Id,
	allocator: mem.Allocator = {},
) -> (Const_Value, bool) {
	storage := value_allocator(c, allocator)
	folded: Const_Value
	#partial switch op {
	case .Plus:
		folded = value
	case .Minus:
		if value.kind == .Float {
			folded = float_const(-value.float, value.float_bits)
			if value.exact != nil {
				folded.exact = new_clone(Rational{bi_neg(storage, value.exact.numerator), value.exact.denominator}, storage)
			}
		} else {
			folded = Const_Value{kind = value.kind, integer = bi_neg(storage, value.integer)}
		}
	case .Tilde:
		if value.kind == .Boolean {
			folded = bool_const(!value.boolean)
		} else {
			folded = Const_Value{kind = value.kind, integer = bi_not(storage, value.integer)}
		}
	case .Not:
		folded = bool_const(!value.boolean)
	}
	if const_is_integral(folded) {
		if op == .Minus && !integer_fits(c, folded.integer, type) {
			report_integer_overflow(c, op_span, folded.integer, type, storage)
			return {}, false
		}
		if op == .Plus {
			// Unary plus built nothing: its result is the operand.
			folded.integer = wrap_to_type(c, folded.integer, type, storage)
		} else {
			folded.integer = wrap_built_to_type(c, folded.integer, type, storage)
		}
	}
	return folded, true
}

const_is_integral :: proc(value: Const_Value) -> bool {
	return value.kind == .Integer || value.kind == .Rune
}

// design.md "Number literals": two unfixed floats, exactly while both are
// finite and the result is. An infinity, a NaN, or a division by zero follows
// IEEE-754, which reads only the class and sign of a finite operand, and so does
// the sign of an exact zero. Not `ok` for an operator that does not apply.
@(private = "file")
fold_unfixed_float :: proc(op: Token_Kind, a, b: Const_Value, storage: mem.Allocator) -> (Const_Value, Exact_Status, bool) {
	// A finite operand as IEEE-754 sees it.
	class :: proc(value: Const_Value) -> f64 {
		if value.exact == nil || bi_is_zero(value.exact.numerator) {
			return value.float
		}
		return bi_sign(value.exact.numerator) < 0 ? -1 : 1
	}
	ieee, applies := fold_float(op, class(a), class(b))
	if !applies {
		return {}, .Exact, false
	}
	x, y := a.exact, b.exact
	if x == nil || y == nil || (op == .Slash && bi_is_zero(y.numerator)) {
		if ieee == 0 {
			// A finite operand over an infinity.
			value, _ := exact_const(storage, bi_zero(storage), bi_from_i64(storage, 1), math.sign_bit(ieee))
			return value, .Exact, true
		}
		return float_const(ieee, 64), .Exact, true
	}
	numerator, denominator: Big_Int
	#partial switch op {
	case .Plus, .Minus:
		left, right := bi_mul(storage, x.numerator, y.denominator), bi_mul(storage, y.numerator, x.denominator)
		defer bi_release(left, right)
		numerator = op == .Plus ? bi_add(storage, left, right) : bi_sub(storage, left, right)
		denominator = bi_mul(storage, x.denominator, y.denominator)
	case .Star:
		numerator, denominator = bi_mul(storage, x.numerator, y.numerator), bi_mul(storage, x.denominator, y.denominator)
	case .Slash:
		numerator, denominator = bi_mul(storage, x.numerator, y.denominator), bi_mul(storage, x.denominator, y.numerator)
	}
	value, status := exact_const(storage, numerator, denominator, math.sign_bit(ieee))
	return value, status, true
}

// design.md "Floating-point operators": IEEE-754, and no panic.
@(private = "file")
fold_float :: proc(op: Token_Kind, x, y: f64) -> (f64, bool) {
	#partial switch op {
	case .Plus:
		return x + y, true
	case .Minus:
		return x - y, true
	case .Star:
		return x * y, true
	case .Slash:
		return x / y, true
	}
	return 0, false
}

@(private = "file")
fold_bool :: proc(op: Token_Kind, x, y: bool) -> (bool, bool) {
	#partial switch op {
	case .Amp:
		return x && y, true
	case .Pipe:
		return x || y, true
	case .Tilde:
		return x != y, true
	case .Amp_Tilde:
		return x && !y, true
	}
	return false, false
}

comparison_operator :: proc(op: Token_Kind) -> bool {
	#partial switch op {
	case .Eq_Eq, .Not_Eq, .Lt, .Lt_Eq, .Gt, .Gt_Eq:
		return true
	}
	return false
}

// Only the operators that can leave `type`'s range check or wrap: the rest stay
// in range for in-range operands.
@(private = "file")
fold_integer :: proc(c: ^Compiler, op: Token_Kind, op_span: Span, x, y: Big_Int, type: Type_Id, storage: mem.Allocator) -> (result: Big_Int, ok: bool) {
	if (op == .Slash || op == .Percent) && bi_is_zero(y) {
		errorf(c, op_span, "L0319", "division by zero")
		return
	}
	#partial switch op {
	case .Plus, .Plus_Wrap:
		result = bi_add(storage, x, y)
	case .Minus, .Minus_Wrap:
		result = bi_sub(storage, x, y)
	case .Star, .Star_Wrap:
		result = bi_mul(storage, x, y)
	case .Slash:
		result = bi_quo(storage, x, y)
	case .Percent:
		result = bi_rem(storage, x, y)
	case .Amp:
		result = bi_and(storage, x, y)
	case .Pipe:
		result = bi_or(storage, x, y)
	case .Tilde:
		result = bi_xor(storage, x, y)
	case .Amp_Tilde:
		result = bi_and_not(storage, x, y)
	case .Shl, .Shr:
		result = fold_shift(c, op, op_span, x, y, type, storage) or_return
	case:
		report_inapplicable_operator(c, op, op_span, type)
		return
	}
	#partial switch op {
	case .Plus, .Minus, .Star, .Slash:
		if !integer_fits(c, result, type) {
			report_integer_overflow(c, op_span, result, type, storage)
			return result, false
		}
	case .Plus_Wrap, .Minus_Wrap, .Star_Wrap, .Shl:
		result = wrap_built_to_type(c, result, type, storage)
	}
	return result, true
}

// design.md "Integer operators": a shift saturates, so a larger count folds as
// the limit. Only an untyped `<<` grows, up to a storage cap. A negative count,
// which only a signed type holds, panics at run time.
@(private = "file")
fold_shift :: proc(c: ^Compiler, op: Token_Kind, op_span: Span, x, y: Big_Int, type: Type_Id, storage: mem.Allocator) -> (Big_Int, bool) {
	if bi_sign(y) < 0 {
		errorf(c, op_span, "L0356", "a shift count cannot be negative, found %s", bi_text(storage, y))
		return {}, false
	}
	untyped := type_is_untyped(c, type)
	limit := u64(bi_magnitude_bits(x))
	if op == .Shl {
		limit = untyped ? 1 << 20 : u64(type_bits(c, type))
	}
	count, fits := bi_to_u64(storage, y)
	if !fits || count > limit {
		if op == .Shl && untyped {
			errorf(c, op_span, "L0356", "shift count %s is too large to fold", bi_text(storage, y))
			return {}, false
		}
		count = limit
	}
	return op == .Shl ? bi_shl(storage, x, int(count)) : bi_shr(storage, x, int(count)), true
}

// design.md "Integer overflow": a result that does not fit its integer type is
// a compile-time error where a runtime one would panic. An untyped constant is
// exact, and only `+%`, `-%`, and `*%` wrap.
integer_fits :: proc(c: ^Compiler, value: Big_Int, type: Type_Id) -> bool {
	if type_is_untyped(c, type) {
		return true
	}
	bits := type_bits(c, type)
	return bits <= 0 || bi_fits(value, bits, type_signed(c, type))
}

report_integer_overflow :: proc(c: ^Compiler, span: Span, value: Big_Int, type: Type_Id, allocator: mem.Allocator = {}) {
	errorf(
		c, span, "L0397", "%s overflow: the result %s does not fit `%s`",
		type_signed(c, type) ? "signed" : "unsigned",
		bi_text(value_allocator(c, allocator), value), type_name(c, type),
	)
}

// design.md "Integer overflow": a typed result keeps the low bits of its
// width, as `+%`, `<<`, and `math.wrap` do; an untyped one stays exact.
wrap_to_type :: proc(c: ^Compiler, value: Big_Int, type: Type_Id, allocator: mem.Allocator = {}) -> Big_Int {
	if type_is_untyped(c, type) {
		return value
	}
	bits := type_bits(c, type)
	if bits <= 0 {
		return value
	}
	return bi_wrap(value_allocator(c, allocator), value, bits, type_signed(c, type))
}

// `wrap_to_type` of an integer the caller built and holds nowhere else: it is
// released when the wrap builds another, and is the result when it already
// fits, since `bi_wrap` then returns it rather than a copy.
wrap_built_to_type :: proc(c: ^Compiler, built: Big_Int, type: Type_Id, storage: mem.Allocator) -> Big_Int {
	wrapped := wrap_to_type(c, built, type, storage)
	if raw_data(wrapped.digit) != raw_data(built.digit) {
		bi_release(built)
	}
	return wrapped
}

fold_comparison :: proc(c: ^Compiler, op: Token_Kind, a, b: Const_Value, allocator: mem.Allocator = {}) -> (bool, bool) {
	storage := value_allocator(c, allocator)
	order := 0
	switch {
	case a.kind == .String || b.kind == .String:
		if a.kind != .String || b.kind != .String {
			return false, false
		}
		// Byte order. The empty string may have no storage at all, which
		// `strings.compare` orders first.
		order = len(a.text) == 0 && len(b.text) == 0 ? 0 : strings.compare(a.text, b.text)
	case a.kind == .Float && b.kind == .Float:
		// NaN compares false against everything, including itself.
		if a.float != a.float || b.float != b.float {
			return op == .Not_Eq, true
		}
		order = float_order(storage, a, b)
	case a.kind == .Float || b.kind == .Float:
		// An unfixed integer against an unfixed float, exactly, and without making
		// the integer a float, whose size is limited (design.md "Comparison
		// operators").
		float, integer := a, b
		if b.kind == .Float {
			float, integer = b, a
		}
		if !const_is_integral(integer) {
			return false, false
		}
		if float.float != float.float {
			return op == .Not_Eq, true
		}
		if float.exact == nil {
			order = float.float > 0 ? -1 : 1
		} else {
			scaled := bi_mul(storage, integer.integer, float.exact.denominator)
			defer bi_release(scaled)
			order = bi_cmp(scaled, float.exact.numerator)
		}
		if a.kind == .Float {
			order = -order
		}
	case const_is_integral(a) && const_is_integral(b):
		order = bi_cmp(a.integer, b.integer)
	case a.kind == .Boolean && b.kind == .Boolean:
		return equality_answer(op, a.boolean == b.boolean, true)
	case a.kind == .Nil && b.kind == .Nil:
		// design.md "Comparison operators": two null addresses are both zero, so
		// equal, and ordered as equal values are.
		order = 0
	case a.kind == .Nil && const_is_integral(b), const_is_integral(a) && b.kind == .Nil:
		// design.md "Allocation failure": no failure is the zero error, `.Nil`
		// here, and a refused size is never zero (`const_from_storage`).
		order = a.kind == .Nil ? -1 : 1
	case a.kind == .Procedure && b.kind == .Procedure:
		return equality_answer(op, a.procedure == b.procedure, true)
	case a.kind == .Address && b.kind == .Address:
		// Two spellings may reach one address, as a record and its first field do,
		// so only the same one is known here.
		same := a.address.constant == b.address.constant && slice.equal(a.address.path, b.address.path)
		return equality_answer(op, true, same)
	case a.kind == .Address && b.kind == .Nil, a.kind == .Nil && b.kind == .Address:
		return equality_answer(op, false, true)
	case a.kind == .Type && b.kind == .Type:
		return equality_answer(op, type_consts_equal(storage, a, b))
	case a.kind == .Aggregate && b.kind == .Aggregate:
		if op != .Eq_Eq && op != .Not_Eq {
			return aggregate_order(c, op, a.aggregate, b.aggregate, storage)
		}
		return equality_answer(op, aggregate_equal(c, a.aggregate, b.aggregate, storage))
	case:
		return false, false
	}

	#partial switch op {
	case .Eq_Eq:
		return order == 0, true
	case .Not_Eq:
		return order != 0, true
	case .Lt:
		return order < 0, true
	case .Lt_Eq:
		return order <= 0, true
	case .Gt:
		return order > 0, true
	case .Gt_Eq:
		return order >= 0, true
	}
	return false, false
}

// What `op` answers for operands that only `==` and `!=` compare, and whether it
// is known: they have no order.
@(private = "file")
equality_answer :: proc(op: Token_Kind, equal, known: bool) -> (result: bool, ok: bool) {
	return equal == (op == .Eq_Eq), known && (op == .Eq_Eq || op == .Not_Eq)
}

// Two floats that are not NaN; two unfixed finite ones by their exact values,
// and an infinity before or after every exact value by its sign.
@(private = "file")
float_order :: proc(storage: mem.Allocator, a, b: Const_Value) -> int {
	x, y := a.exact, b.exact
	switch {
	case x != nil && y != nil:
		left, right := bi_mul(storage, x.numerator, y.denominator), bi_mul(storage, y.numerator, x.denominator)
		defer bi_release(left, right)
		return bi_cmp(left, right)
	case x != nil:
		return b.float > 0 ? -1 : 1
	case y != nil:
		return a.float > 0 ? 1 : -1
	}
	return a.float < b.float ? -1 : (a.float > b.float ? 1 : 0)
}

// Unknown while a part has no compile-time comparison, as a `typeid` awaiting its
// number (`type_consts_equal`), and then only if no other part already differs.
// `eval_compare` in eval.odin follows the same rule.
@(private = "file")
aggregate_equal :: proc(c: ^Compiler, a, b: ^Const_Aggregate, allocator: mem.Allocator) -> (equal: bool, known: bool) {
	if a == nil || b == nil || len(a.elements) != len(b.elements) {
		return false, true
	}
	// design.md "Unions": equal values hold the same variant.
	if type_is_union(c, a.type) {
		if a.variant != b.variant {
			return false, true
		}
		if union_variant_payload(c, a.type, a.variant) == TYPE_VOID {
			return true, true
		}
	}
	// A pair with no compile-time comparison defers the answer, since taking it
	// as a difference could fold `==` wrongly; a later difference still settles it.
	known = true
	for element, index in a.elements {
		same, ok := fold_comparison(c, .Eq_Eq, element, b.elements[index], allocator)
		if ok && !same {
			return false, true
		}
		known &&= ok
	}
	return known, known
}

// design.md "Comparison operators": an anonymous record orders by its first
// unequal field, and equal records answer `<=` and `>=`.
@(private = "file")
aggregate_order :: proc(c: ^Compiler, op: Token_Kind, a, b: ^Const_Aggregate, allocator: mem.Allocator) -> (bool, bool) {
	if a == nil || b == nil || len(a.elements) != len(b.elements) || !type_is_ordered(c, a.type) {
		return false, false
	}
	for element, index in a.elements {
		other := b.elements[index]
		equal, ok := fold_comparison(c, .Eq_Eq, element, other, allocator)
		if !ok {
			return false, false
		}
		if equal {
			continue
		}
		if op == .Gt || op == .Gt_Eq {
			return fold_comparison(c, .Lt, other, element, allocator)
		}
		return fold_comparison(c, .Lt, element, other, allocator)
	}
	return op == .Lt_Eq || op == .Gt_Eq, true
}

// ---------------------------------------------------- bit reinterpretation --

Const_Pattern :: enum {
	Folded,
	// Not a value of the type at all.
	Invalid,
	// Reads padding, whose bits no value put there.
	Padding,
	// Valid, but with no compile-time storage (a pointer, a union, an
	// `Uninit(T)`, or a `typeid_of(T)` not yet numbered).
	Unfoldable,
}

// design.md "`unsafe.transmute`" at compile time: the constant's storage, read
// back as `target`. The result and the byte image are built in `allocator`, the
// evaluator's scratch when it asks, so they count against its limit; a refused
// allocation is `.Unfoldable`, which the evaluator reports as that limit.
transmute_const :: proc(c: ^Compiler, value: Const_Value, source, target: Type_Id, allocator: mem.Allocator = {}) -> (Const_Value, Const_Pattern) {
	scratch := allocator.procedure == nil ? context.allocator : allocator
	size := int(type_size(c, source))
	bytes, refused := make([]u8, size, scratch)
	defer delete(bytes, scratch)
	written, unavailable := make([]bool, size, scratch)
	defer delete(written, scratch)
	if refused != nil || unavailable != nil || !const_storage(c, value, source, bytes, written) {
		return {}, .Unfoldable
	}
	return const_from_storage(c, value_allocator(c, allocator), bytes, written, target)
}

// Where the `index`th member of an array, vector, or struct `type`, whose
// underlying info is `info`, sits in its storage: for the bit cast here and the
// LLVM constant writer, which keep their own policies for what the member holds.
storage_member :: proc(c: ^Compiler, type: Type_Id, info: ^Type_Info, index: int) -> (member: Type_Id, at, end: int, ok: bool) {
	if info.kind != .Struct {
		step := int(type_size(c, info.element))
		return info.element, index * step, (index + 1) * step, true
	}
	field := symbol_of(c, info.fields[index])
	at = int(type_field_offset(c, type, index))
	if field == nil || index >= len(info.offsets) {
		return
	}
	return field.type, at, at + int(type_size(c, field.type)), true
}

// Little-endian, like every target. `written` marks the bytes a value occupies,
// so padding stays unwritten.
@(private = "file")
const_storage :: proc(c: ^Compiler, value: Const_Value, type: Type_Id, bytes: []u8, written: []bool) -> bool {
	info := underlying_info(c, type)
	if info == nil {
		return false
	}
	pattern: u128
	#partial switch info.kind {
	case .Float, .Bool, .Int, .Rune, .Enum, .Allocator_Error:
		pattern = scalar_const_pattern(value, info, len(bytes) * 8) or_return
	case .Typeid:
		// design.md "`type` and `typeid`": a `typeid_of(T)` has no number until
		// `freeze_typeids` gives it one, and folding it now would fix one that
		// emission might not agree with.
		number, known := typeid_const_number(c, value)
		if !known {
			return false
		}
		pattern = u128(number)
	case .Array, .Simd, .Struct:
		// design.md "Uninitialized capacity": an `Uninit(T)` has no compile-time
		// storage.
		count := info.kind == .Struct ? len(info.fields) : int(info.count)
		if type_info_is_uninit(c, info) || value.kind != .Aggregate || value.aggregate == nil || len(value.aggregate.elements) != count {
			return false
		}
		for element, index in value.aggregate.elements {
			member, at, end, ok := storage_member(c, type, info, index)
			if !ok || !const_storage(c, element, member, bytes[at:end], written[at:end]) {
				return false
			}
		}
		return true
	case:
		return false
	}
	write_pattern_bytes(bytes, pattern)
	slice.fill(written, true)
	return true
}

// The bits a scalar constant of `info`'s kind stores, `bits` wide; not `ok` when
// `value` is not one.
scalar_const_pattern :: proc(value: Const_Value, info: ^Type_Info, bits: int) -> (pattern: u128, ok: bool) {
	#partial switch info.kind {
	case .Float:
		if value.kind == .Float {
			return u128(const_float_pattern(value, info.bits)), true
		}
	case .Bool:
		if value.kind == .Boolean {
			return value.boolean ? 1 : 0, true
		}
	case .Int, .Rune, .Enum, .Allocator_Error:
		if const_is_integral(value) {
			return bi_pattern(value.integer, bits), true
		}
		// design.md "Allocation failure": no failure is the zero error.
		if info.kind == .Allocator_Error && value.kind == .Nil {
			return 0, true
		}
	}
	return 0, false
}

// `pattern` in `out`, little-endian like every target.
write_pattern_bytes :: proc(out: []u8, pattern: u128) {
	for _, index in out {
		out[index] = u8(pattern >> uint(index * 8))
	}
}

@(private = "file")
const_from_storage :: proc(c: ^Compiler, storage: mem.Allocator, bytes: []u8, written: []bool, type: Type_Id) -> (Const_Value, Const_Pattern) {
	info := underlying_info(c, type)
	if info == nil {
		return {}, .Unfoldable
	}
	#partial switch info.kind {
	case .Float, .Bool, .Int, .Rune, .Enum, .Typeid, .Allocator_Error:
		raw: u128
		for index := len(bytes) - 1; index >= 0; index -= 1 {
			if !written[index] {
				return {}, .Padding
			}
			raw = raw << 8 | u128(bytes[index])
		}
		#partial switch info.kind {
		case .Float:
			return float_bits_const(u64(raw), info.bits), .Folded
		case .Bool:
			if raw > 1 {
				return {}, .Invalid
			}
			return bool_const(raw != 0), .Folded
		case .Int:
			return integer_const(bi_from_pattern(storage, raw, int(info.bits), info.signed)), .Folded
		case .Allocator_Error:
			// design.md "Allocation failure": zero is no failure, whose constant
			// is `.Nil` (`zero_const`); any other pattern is a refused size.
			if raw == 0 {
				return nil_const(), .Folded
			}
			return integer_const(bi_from_pattern(storage, raw, int(info.bits), false)), .Folded
		case .Rune:
			// design.md "Invalid representations": every 32-bit pattern is a `rune`.
			return rune_const(bi_from_pattern(storage, raw, 32, true)), .Folded
		case .Typeid:
			// design.md "Invalid representations": and every pattern a `typeid`.
			return typeid_number_const(storage, u64(raw)), .Folded
		case .Enum:
			candidate := integer_const(bi_from_pattern(storage, raw, int(info.bits), info.signed))
			if enum_member_by_value(c, type, candidate) == INVALID_SYMBOL {
				return {}, .Invalid
			}
			return candidate, .Folded
		}
	case .Array, .Simd, .Struct:
		if type_info_is_uninit(c, info) {
			return {}, .Unfoldable
		}
		count := info.kind == .Struct ? len(info.fields) : int(info.count)
		aggregate, allocated := new_const_aggregate(storage, type, count)
		if !allocated {
			return {}, .Unfoldable
		}
		for index in 0 ..< count {
			member, at, end, ok := storage_member(c, type, info, index)
			if !ok {
				return {}, .Unfoldable
			}
			element, status := const_from_storage(c, storage, bytes[at:end], written[at:end], member)
			if status != .Folded {
				return {}, status
			}
			aggregate.elements[index] = element
		}
		return Const_Value{kind = .Aggregate, aggregate = aggregate}, .Folded
	}
	return {}, .Unfoldable
}

// An aggregate of `count` zero elements, or false when `storage` refuses it.
@(private = "file")
new_const_aggregate :: proc(storage: mem.Allocator, type: Type_Id, count: int) -> (^Const_Aggregate, bool) {
	elements, refused := make([]Const_Value, count, storage)
	aggregate, unavailable := new(Const_Aggregate, storage)
	if refused != nil || unavailable != nil {
		return nil, false
	}
	aggregate^ = Const_Aggregate{type = type, elements = elements}
	return aggregate, true
}

// Converts a constant to a target type. Only an `explicit` `T(v)` turns a float
// into an integer, truncating it; an implicit conversion refuses even an
// integral float. `typed` says that the value has a runtime type: an integer
// that overflows a float is then an infinity, as at run time, where an unfixed
// one is refused.
convert_const :: proc(
	c: ^Compiler, value: Const_Value, target: Type_Id, explicit: bool, allocator: mem.Allocator = {}, typed := false,
) -> (Const_Value, bool) {
	storage := value_allocator(c, allocator)
	info := underlying_info(c, target)
	if info == nil {
		return value, false
	}
	// A typed zero such as an empty slice shares `.Nil` with the written `nil`;
	// the sites converting an untyped constant refuse `nil` for other types.
	if value.kind == .Nil {
		return value, info.kind == .Untyped_Nil || type_accepts_nil(c, target) || zero_is_nil(c, target)
	}
	#partial switch info.kind {
	case .Untyped_Int, .Untyped_Rune:
		if const_is_integral(value) {
			return Const_Value{kind = info.kind == .Untyped_Rune ? .Rune : .Integer, integer = value.integer}, true
		}
	case .Untyped_Float:
		if value.kind == .Float {
			return value, true
		}
		if value.kind == .Integer || (value.kind == .Rune && explicit) {
			converted, status := exact_const(storage, value.integer, bi_from_i64(storage, 1))
			return status == .Exact ? converted : value, status == .Exact
		}
	// Whether one procedure type converts to another is the caller's to check.
	case .Proc:
		return value, value.kind == .Procedure
	// And here whether one pointer type does.
	case .Pointer, .C_Pointer, .Raw_Pointer:
		return value, value.kind == .Address
	case .Untyped_Bool, .Bool:
		if value.kind == .Boolean {
			return value, true
		}
	case .Untyped_String, .CString_View:
		if value.kind == .String {
			return value, true
		}
	// A `string` always holds valid UTF-8 (design.md "string type"). It is checked
	// after folding, so `"\xc3" + "\xa9"` is the `é` it spells.
	case .String, .String_View:
		if value.kind == .String {
			return value, utf8.valid_string(value.text)
		}
	case .Enum:
		// Retyping a constant must never manufacture a non-variant. Source-type
		// checks at conversion and generic-binding sites enforce enum identity.
		return value, value.kind == .Integer && enum_member_by_value(c, target, value) != INVALID_SYMBOL
	case .Int:
		bits, signed := type_bits(c, target), type_signed(c, target)
		#partial switch value.kind {
		case .Integer, .Rune:
			if !bi_fits(value.integer, bits, signed) {
				return value, false
			}
			return Const_Value{kind = .Integer, integer = value.integer}, true
		case .Float:
			return truncate_float_const(storage, value, bits, signed, .Integer, explicit)
		}
	case .Rune:
		#partial switch value.kind {
		case .Integer, .Rune:
			if !bi_fits(value.integer, 32, true) {
				return value, false
			}
			return Const_Value{kind = .Rune, integer = value.integer}, true
		case .Float:
			// A rune converts as the signed 32-bit integer the runtime checks.
			return truncate_float_const(storage, value, 32, true, .Rune, explicit)
		}
	case .Float:
		#partial switch value.kind {
		case .Float:
			// Kept as is, so a signalling NaN is not quieted.
			if value.float_bits == info.bits && value.exact == nil {
				return value, true
			}
			// design.md "Number literals": a finite unfixed value is rounded once,
			// and may not round to an infinity. A typed value has no exact one.
			converted := float_const(exact_to_float(storage, value, info.bits), info.bits)
			return converted, value.exact == nil || !math.is_inf(converted.float)
		case .Integer, .Rune:
			// design.md "Implicit type conversions": a rune constant never
			// becomes a float implicitly.
			if value.kind == .Rune && !explicit {
				return value, false
			}
			converted, fits := bi_to_float(storage, value.integer, info.bits)
			fits ||= typed
			return fits ? float_const(converted, info.bits) : value, fits
		}
	case .Typeid, .Type:
		// A folded `typeid_of(T)` keeps the type it identifies; the value's own
		// type, checked before this, is what separates it from a type.
		if value.kind == .Type {
			return value, true
		}
	case .Allocator_Error:
		return value, value.kind == .Integer
	case .Simd:
		// design.md "SIMD vectors": each lane converts as a scalar would, and a
		// scalar splats into every lane.
		if value.kind == .Aggregate {
			if value.aggregate == nil || len(value.aggregate.elements) != int(info.count) {
				return value, false
			}
			if value.aggregate.type == target {
				return value, true
			}
		}
		// A refused allocation fails the conversion; the evaluator reports its limit.
		aggregate, allocated := new_const_aggregate(storage, target, int(info.count))
		if !allocated {
			return value, false
		}
		if value.kind == .Aggregate {
			for lane, index in value.aggregate.elements {
				converted, fits := convert_const(c, lane, info.element, explicit, allocator, typed = true)
				if !fits {
					return value, false
				}
				aggregate.elements[index] = converted
			}
		} else {
			splat, fits := convert_const(c, value, info.element, explicit, allocator, typed)
			if !fits {
				return value, false
			}
			slice.fill(aggregate.elements, splat)
		}
		return Const_Value{kind = .Aggregate, aggregate = aggregate}, true
	case .Struct, .Array, .Slice, .Union, .Dynamic_Array, .Map:
		return retype_aggregate(c, value, target, explicit, storage)
	}
	return value, false
}

// design.md "Type conversion": a float written into an integer or rune type of
// `bits` checks the interval the runtime conversion does, so NaN and the
// infinities fail, and then truncates toward zero. "Implicit type conversions":
// a float never becomes one implicitly, even when it is integral.
@(private = "file")
truncate_float_const :: proc(storage: mem.Allocator, value: Const_Value, bits: int, signed: bool, kind: Const_Kind, explicit: bool) -> (Const_Value, bool) {
	if !explicit {
		return value, false
	}
	if value.exact != nil {
		// The same interval, on the exact value: `numerator / denominator` against
		// the bounds scaled by the positive denominator.
		numerator, denominator := value.exact.numerator, value.exact.denominator
		high := bi_pow2(storage, bits - (signed ? 1 : 0))
		scaled_high := bi_mul(storage, high, denominator)
		low := signed ? bi_neg(storage, scaled_high) : bi_zero(storage)
		defer bi_release(high, scaled_high, low)
		if bi_cmp(numerator, low) < 0 || bi_cmp(numerator, scaled_high) >= 0 {
			return value, false
		}
		return Const_Value{kind = kind, integer = bi_quo(storage, numerator, denominator)}, true
	}
	limit := power_of_two(bits - (signed ? 1 : 0))
	if !(value.float >= (signed ? -limit : 0) && value.float < limit) {
		return value, false
	}
	truncated, _ := bi_from_f64_trunc(storage, value.float)
	if !bi_fits(truncated, bits, signed) {
		return value, false
	}
	return Const_Value{kind = kind, integer = truncated}, true
}

// A struct, array, slice, union, or empty container constant keeps its representation when it converts
// to its own type, when a labelled record drops its labels, or, written out,
// between a distinct type and its underlying one (design.md "Distinct types").
@(private = "file")
retype_aggregate :: proc(c: ^Compiler, value: Const_Value, target: Type_Id, explicit: bool, storage: mem.Allocator) -> (Const_Value, bool) {
	if value.kind != .Aggregate || value.aggregate == nil {
		return value, false
	}
	source := value.aggregate.type
	if source == target {
		return value, true
	}
	relabelled := record_drops_labels_to(c, source, target)
	if union_widens_to(c, source, target) {
		return widen_const(c, value, source, target, storage)
	}
	if !relabelled && (!explicit || type_underlying(c, source) != type_underlying(c, target)) {
		return value, false
	}
	retyped, refused := new_clone(value.aggregate^, storage)
	if refused != nil {
		return value, false
	}
	retyped.type = target
	return Const_Value{kind = .Aggregate, aggregate = retyped}, true
}

// Is `.Nil` the zero value of `type`? A reference's zero_const is `.Nil` too,
// but a reference has no zero.
@(private = "file")
zero_is_nil :: proc(c: ^Compiler, type: Type_Id) -> bool {
	zero, ok := zero_const(c, type, false)
	return ok && zero.kind == .Nil && type_has_zero(c, type)
}

const_display_text :: proc(c: ^Compiler, value: Const_Value) -> string {
	#partial switch value.kind {
	case .Integer, .Rune:
		return bi_text(c, value.integer)
	case .Boolean:
		return value.boolean ? "true" : "false"
	case .String:
		return value.text
	case .Type:
		return type_name(c, value.type_value)
	case .Procedure:
		return identifier_text(c, symbol_of(c, value.procedure).name)
	case .Address:
		return const_address_text(c, value.address^)
	case .Float:
		return fmt.aprintf("%v", value.float, allocator = c.semantic_allocator)
	}
	return "<value>"
}

// `&C`, or `&C.field[2]` for a part of it.
@(private = "file")
const_address_text :: proc(c: ^Compiler, address: Const_Address) -> string {
	b := strings.builder_make(c.semantic_allocator)
	fmt.sbprintf(&b, "&%s", identifier_text(c, symbol_of(c, address.constant.symbol).name))
	type := materialized_type(c, address.constant)
	for index in address.path {
		info := underlying_info(c, type)
		if info.kind == .Struct {
			field := symbol_of(c, info.fields[index])
			fmt.sbprintf(&b, ".%s", identifier_text(c, field.name))
			type = field.type
		} else {
			fmt.sbprintf(&b, "[%d]", index)
			type = info.element
		}
	}
	return strings.to_string(b)
}
