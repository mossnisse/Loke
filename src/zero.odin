// Zero values and required results.
//
// design.md "Types with no zero value": every operation that manufactures a zero
// asks `type_has_zero` first.
package lokec

type_has_zero :: proc(c: ^Compiler, type: Type_Id) -> bool {
	seen: Type_Walk
	defer delete(seen)
	return type_has_zero_walk(c, type, &seen)
}

// A cycle contributes no non-zero leaf.
@(private = "file")
type_has_zero_walk :: proc(c: ^Compiler, type: Type_Id, seen: ^Type_Walk) -> bool {
	info := type_of(c, type)
	if info == nil || !type_walk_enter(seen, type, info) {
		return true
	}
	// Before `type_is_non_null`, which would unwrap the whole chain at each step.
	if info.kind == .Distinct {
		return type_has_zero_walk(c, info.element, seen)
	}
	if type_is_non_null(c, type) {
		return false
	}
	#partial switch info.kind {
	case .Enum:
		return enum_member_by_value(c, type, int_const(c, 0)) != INVALID_SYMBOL
	case .Union:
		// The payload until `check_union_zero_payload` has judged it.
		return info.zero_designated && type_has_zero_walk(c, info.variants[0], seen)
	case .Struct:
		// design.md "Uninitialized capacity": the storage holds no value, so it asks
		// `T` for no zero.
		if type_info_is_uninit(c, info) {
			return true
		}
		for field in info.fields {
			symbol := symbol_of(c, field)
			if symbol == nil {
				continue
			}
			// design.md "Required fields": zero is not a value this field may hold.
			if symbol.required || !type_has_zero_walk(c, symbol.type, seen) {
				return false
			}
		}
	case .Array:
		return info.count == 0 || type_has_zero_walk(c, info.element, seen)
	}
	// Scalars, SIMD vectors, and container headers, whose capacity is raw storage.
	return true
}

// The one diagnostic every zero-manufacturing operation raises.
require_type_has_zero :: proc(k: ^Checker, type: Type_Id, span: Span, what: string) -> bool {
	if type_has_zero(k.c, type) {
		return true
	}
	errorf(
		k.c, span, "L0424",
		"`%s` has no zero value, so it cannot be produced by %s",
		type_name(k.c, type), what,
	)
	#partial switch type_kind(k.c, type) {
	case .Pointer, .Box:
		add_notef(k.c, span, "a `%s` always leads to a value; one that may be absent is an `Option(%s)`, whose zero value is `.none`", type_name(k.c, type), type_name(k.c, type))
		return false
	}
	add_notef(k.c, span, "construct the value explicitly, or provide a zero variant (an enum member represented by 0, or a union's `@(zero=first_variant)`)")
	return false
}

type_requires_results :: proc(c: ^Compiler, type: Type_Id) -> bool {
	seen: Type_Walk
	defer delete(seen)
	return type_requires_results_walk(c, type, &seen)
}

// Only values held inline: pointers, views, procedure values, and heap
// containers don't inherit the requirement from what they reach.
@(private = "file")
type_requires_results_walk :: proc(c: ^Compiler, type: Type_Id, seen: ^Type_Walk) -> bool {
	info := type_of(c, type)
	if info == nil || !type_walk_enter(seen, type, info) {
		return false
	}
	if info.requires_results {
		return true
	}
	#partial switch info.kind {
	case .Distinct, .Array:
		return type_requires_results_walk(c, info.element, seen)
	case .Struct:
		for field in info.fields {
			symbol := symbol_of(c, field)
			if symbol != nil && type_requires_results_walk(c, symbol.type, seen) {
				return true
			}
		}
	case .Union:
		for variant in info.variants {
			if type_requires_results_walk(c, variant, seen) {
				return true
			}
		}
	}
	return false
}

// The constant of an `Uninit(T)`: its storage is the one constant that is no
// value. That keeps the distinction for the evaluator, while the backend writes
// the inert representation, `zeroinitializer`.
uninit_const :: proc(c: ^Compiler, type: Type_Id) -> Const_Value {
	return aggregate_const(c, type, make([]Const_Value, 1, c.semantic_allocator))
}

// How large a constant is built, in the elements `const_element_count` measures. A
// number of its own, so which literals are constants does not follow the size of a
// `Const_Value`.
MAX_CONST_ELEMENTS :: u64(559_240)

// Whether a value of `type` is built from more constants than the budget allows.
const_exceeds_budget :: proc(c: ^Compiler, type: Type_Id) -> bool {
	return const_element_count(c, type, MAX_CONST_ELEMENTS) > MAX_CONST_ELEMENTS
}

// The constants a value of `type` is built from, counting through arrays and
// struct fields, or `limit + 1` when they are more than `limit`. The count stops
// there: a record type used for several fields is counted once for each, so a
// chain of records each holding the last twice doubles at every step, and what
// is left of `limit` is all a component is asked for.
@(private = "file")
const_element_count :: proc(c: ^Compiler, type: Type_Id, limit: u64) -> u64 {
	info := underlying_info(c, type)
	if info == nil || limit == 0 {
		return 1
	}
	total := u64(1)
	#partial switch info.kind {
	case .Array, .Simd:
		// An empty array is one constant whatever its element would take.
		if info.count > 0 && size_is_finite(c, type_underlying(c, type)) {
			element := const_element_count(c, info.element, limit)
			total = info.count > limit / element ? limit + 1 : info.count * element
		}
	case .Union:
		if info.zero_designated && size_is_finite(c, type_underlying(c, type)) {
			total += const_element_count(c, info.variants[0], limit - 1)
		}
	case .Struct:
		if !size_is_finite(c, type_underlying(c, type)) {
			break
		}
		for field in info.fields {
			if total > limit {
				break
			}
			if symbol := symbol_of(c, field); symbol != nil {
				total += const_element_count(c, symbol.type, limit - total)
			}
		}
	}
	return total
}

// The all-zero constant of every runtime type (design.md "Zero values").
// Recursive for aggregates. It is how zero bits are written, not whether the
// language gives the type a zero: a reference's is `.Nil`, and `type_has_zero`
// answers for the language. Without `build`, only whether the type has such a
// representation is answered, and an aggregate comes back as an empty
// `.Aggregate`; with it, an aggregate past `MAX_CONST_ELEMENTS` is not built and
// reports false.
zero_const :: proc(c: ^Compiler, type: Type_Id, build := true) -> (Const_Value, bool) {
	if build {
		if const_exceeds_budget(c, type) {
			return Const_Value{}, false
		}
		return zero_value(c, type, nil)
	}
	answered: Type_Walk
	defer delete(answered)
	return zero_value(c, type, &answered)
}

// `zero_const` below its size check. A component counts no more elements than
// the type holding it, so the check made at the top covers every level. Nothing
// is built when `answered` is given, which holds the records already found to
// have a representation: a failure ends the walk, so one met again has one, and
// a record type shared by several fields is walked once.
@(private = "file")
zero_value :: proc(c: ^Compiler, type: Type_Id, answered: ^Type_Walk) -> (Const_Value, bool) {
	build := answered == nil
	under := type_underlying(c, type)
	info := type_of(c, under)
	if info == nil {
		return Const_Value{}, false
	}
	#partial switch info.kind {
	case .Bool:
		return bool_const(false), true
	case .Int:
		return int_const(c, 0), true
	case .Rune:
		return rune_const(bi_from_i64(c, 0)), true
	case .Float:
		return float_const(0, info.bits), true
	case .Enum:
		// Without a member 0, all-zero bits are no value of the type, as for a
		// reference, and still what `---` leaves.
		return int_const(c, 0), !build || type_has_zero(c, type)
	case .Typeid:
		// design.md "`type` and `typeid`": `Invalid`, numerically 0.
		return type_const(INVALID_TYPE), true
	// A slice constant's elements are the viewed ones, so the empty view is the
	// all-zero `.Nil` rather than an aggregate of its two fields.
	case .Pointer, .C_Pointer, .Raw_Pointer, .Proc, .Allocator, .Allocator_Error,
	     .CString_View, .Slice:
		return nil_const(), true
	case .Union:
		// With no designated zero, all-zero bits are no value of the type, as for a
		// reference.
		if !info.zero_designated {
			return nil_const(), true
		}
		if !size_is_finite(c, under) {
			return Const_Value{}, false
		}
		payload := Const_Value{}
		if info.variants[0] != TYPE_VOID {
			ok: bool
			payload, ok = zero_value(c, info.variants[0], answered)
			if !ok {
				return Const_Value{}, false
			}
		}
		if !build {
			return Const_Value{kind = .Aggregate}, true
		}
		return union_const(c, type, 0, payload), true
	case .String, .String_View:
		return Const_Value{kind = .String}, true
	case .Array, .Simd:
		element := Const_Value{}
		if info.count > 0 {
			if !size_is_finite(c, under) {
				return Const_Value{}, false
			}
			ok: bool
			element, ok = zero_value(c, info.element, answered)
			if !ok {
				return Const_Value{}, false
			}
		}
		if !build {
			return Const_Value{kind = .Aggregate}, true
		}
		elements := make([]Const_Value, info.count, c.semantic_allocator)
		for &slot in elements {
			slot = element
		}
		return aggregate_const(c, type, elements), true
	case .Struct, .Dyn, .Dynamic_Array, .Map:
		// A record containing itself by value was already reported and has no
		// zero value to build.
		if !size_is_finite(c, under) {
			return Const_Value{}, false
		}
		if type_info_is_uninit(c, info) {
			return build ? uninit_const(c, type) : Const_Value{kind = .Aggregate}, true
		}
		if !build && under in answered {
			return Const_Value{kind = .Aggregate}, true
		}
		// All-zero fields: a nil view, or an empty container.
		elements: []Const_Value
		if build {
			elements = make([]Const_Value, len(info.fields), c.semantic_allocator)
		}
		for field, index in info.fields {
			symbol := symbol_of(c, field)
			if symbol == nil {
				return Const_Value{}, false
			}
			element, ok := zero_value(c, symbol.type, answered)
			if !ok {
				return Const_Value{}, false
			}
			if build {
				elements[index] = element
			}
		}
		if !build {
			answered[under] = {}
			return Const_Value{kind = .Aggregate}, true
		}
		return aggregate_const(c, type, elements), true
	}
	return Const_Value{}, false
}
