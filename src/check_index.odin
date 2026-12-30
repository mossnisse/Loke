// Indexing and slicing: built-in carriers, maps, user `operator([])` and
// `operator([:])` overloads, and the packed fields a place reaches. Other
// expressions are in `check_expr.odin`.
package lokec

import "core:slice"

// ---------------------------------------------------------------- indexing --

check_index :: proc(k: ^Checker, v: ^Expr_Index, position: Expr_Position) {
	reach := operand_position(position)
	// In `outer[key][i] = v` only the last index may insert; `outer[key]` must
	// already exist (design.md "Maps").
	operand := check_carrier_expr(k, v.operand, reach)
	if operand == INVALID_TYPE {
		return
	}

	if payload, boxed := index_box_payload(k.c, operand); boxed {
		v.operand = implicit_box_deref(k, v.operand, payload)
		operand = payload
	}

	base_type := operand
	operand_base := expr_base(v.operand)
	through_pointer := false
	pointer_mutable := false
	pointee := INVALID_TYPE
	if info := type_of(k.c, base_type); info != nil && info.kind == .Pointer {
		pointee = info.element
		base_type = info.element
		through_pointer = true
		pointer_mutable = info.mutable
	}
	info := type_of(k.c, base_type)
	if !index_is_builtin(k, operand, v.indices, "[]") {
		// A user `operator([])` supplies what built-in indexing does not.
		if !check_user_index(k, v, operand, position) {
			report_not_indexable(k, v, operand, info)
		}
		return
	}
	// A carrier is reached through its header, so the hop is written as p^.
	if through_pointer && (info.kind == .Slice || info.kind == .Dynamic_Array || info.kind == .Map || info.kind == .C_Pointer) {
		v.operand = implicit_pointer_deref(k, v.operand, pointee, pointer_mutable)
		operand_base = expr_base(v.operand)
		through_pointer = false
	}
	#partial switch info.kind {
	case .C_Pointer:
		// Unchecked, and writable exactly as `p^` is (design.md "C pointers").
		if !check_integer_index(k, v.indices[0]) { return }
		if !require_unsafe_import(k, v.span, "indexing a C pointer") {
			return
		}
		v.type = info.element
		mark_writable_place(&v.base)
	case .Slice:
		// The element lives in the slice's root, so `[]mut T` decides the write,
		// not whether the slice variable itself is assignable.
		if !check_integer_index(k, v.indices[0]) { return }
		v.type = info.element
		v.value_category = .Place
		v.addressable = true
		v.assignable = info.mutable
		v.immutable = info.mutable ? .None : .Through_Slice
	case .Dynamic_Array:
		// The element lives in the container's allocation, so it has the
		// container's capability (design.md "Dynamic arrays").
		if !check_integer_index(k, v.indices[0]) { return }
		owned_element_place(&v.base, info.element, operand_base)
	case .Map:
		check_map_index(k, v, info, position == .Insert, operand_base)
	case .Simd:
		// A lane index must be a constant (design.md "SIMD vectors").
		check_simd_index(k, v, info, base_type, operand_base, through_pointer, pointer_mutable)
	case .Array:
		check_array_index(k, v, info, base_type, operand_base, through_pointer, pointer_mutable)
	}
}

// design.md "Owned values": `b[i]` indexes the payload. Nominal (design.md
// "Distinct types"): a distinct type over a box is no box, so it reaches its
// own `operator([])`.
index_box_payload :: proc(c: ^Compiler, operand: Type_Id) -> (Type_Id, bool) {
	info := type_of(c, operand)
	if info == nil || info.kind != .Box {
		return INVALID_TYPE, false
	}
	return info.element, true
}

// Neither the language nor an overload indexes `operand`, which reaches `info`.
@(private = "file")
report_not_indexable :: proc(k: ^Checker, v: ^Expr_Index, operand: Type_Id, info: ^Type_Info) {
	#partial switch info == nil ? .Invalid : info.kind {
	case .String, .String_View:
		// A UTF-8 code point may span several bytes (design.md "string type").
		errorf(
			k.c, v.span, "L0563",
			"`%s` cannot be indexed by an integer, because a UTF-8 code point may span several bytes",
			type_name(k.c, operand),
		)
		add_notef(k.c, v.span, "use `text.bytes()[index]`, a subrange `text[low:high]`, or rune iteration")
	case .Array, .Slice, .Dynamic_Array, .Map, .Simd, .C_Pointer:
		// Permanently reserved for a user `operator([])` (design.md "Indexing
		// and slicing").
		errorf(
			k.c, v.span, "L0362",
			"`%s` takes one index; `a[i, j]` is reserved for a user `operator([])` taking that many",
			type_name(k.c, operand),
		)
	case:
		errorf(k.c, v.span, "L0362", "`%s` cannot be indexed", type_name(k.c, operand))
		// One hop is implicit, and a box behind a pointer is the second.
		note_sequence_behind(k, v.operand, v.span, info, "index")
	}
}

// Names the `^` that reaches a sequence behind the pointer or box `info`.
@(private = "file")
note_sequence_behind :: proc(k: ^Checker, operand: Expr, span: Span, info: ^Type_Info, action: string) {
	if info == nil || (info.kind != .Pointer && info.kind != .Box) {
		return
	}
	#partial switch type_kind(k.c, info.element) {
	case .Array, .Slice, .Dynamic_Array, .Map, .Simd:
		add_notef(k.c, span, "write `p^[...]` to %s the `%s` it leads to", action, type_name(k.c, info.element))
		fix_followed(k.c, operand, "^")
	}
}

// Whether built-in indexing answers `operand[indices]`, directly or through a
// pointer: a built-in sequence, map, or vector with one index it takes. A
// distinct type is nominal, so it never answers one. It cannot be shadowed, so
// only an index it does not take leaves the operand to the overloads of `symbol`
// (design.md "Operator lookup and overload resolution").
index_is_builtin :: proc(k: ^Checker, operand: Type_Id, indices: []Expr, symbol: string) -> bool {
	info := type_of(k.c, operand)
	if info != nil && info.kind == .Pointer {
		info = type_of(k.c, info.element)
	}
	if info == nil || len(indices) != 1 {
		return false
	}
	#partial switch info.kind {
	case .C_Pointer, .Slice, .Dynamic_Array, .Map, .Simd, .Array:
	case:
		return false
	}
	if overloads, _ := index_operators(k, symbol, operand); len(overloads) == 0 {
		return true
	}
	probe := begin_probe(k.c)
	defer end_probe(k.c, probe)
	index := clone_expr(k.c, indices[0])
	return info.kind == .Map ? check_map_key(k, index, info.key, true) : check_integer_index(k, index)
}

// The indexing overloads of `symbol` that take `operand`: its own, and failing
// those what a pointer leads to, as a method is found.
index_operators :: proc(k: ^Checker, symbol: string, operand: Type_Id) -> (overloads: []Symbol_Id, through_pointer: bool) {
	overloads = operator_candidates_for_receiver(k, symbol, operand)
	info := type_of(k.c, operand)
	if len(overloads) > 0 || info == nil || info.kind != .Pointer {
		return overloads, false
	}
	return operator_candidates_for_receiver(k, symbol, info.element), true
}

// `a[i]` for a fixed array.
@(private = "file")
check_array_index :: proc(
	k: ^Checker, v: ^Expr_Index, info: ^Type_Info, array: Type_Id, operand: ^Expr_Base,
	through_pointer, pointer_mutable: bool,
) {
	if !check_integer_index(k, v.indices[0]) {
		return
	}
	v.type = info.element
	v.value_category = .Place
	inherit_capability(&v.base, operand, through_pointer, pointer_mutable)

	index := expr_base(v.indices[0])
	// A constant indexed at runtime needs read-only storage (design.md
	// "Materialization"); a constant index folds below instead.
	if base_is_const(operand) && !base_is_const(index) && request_materialization(k, v.operand) {
		v.addressable = false
		v.assignable = false
		v.immutable = .Read_Only
	}
	if !const_is_integral(index.const_value) {
		return
	}
	value, ok := bi_to_i64(k.c, index.const_value.integer)
	if !ok || value < 0 || u64(value) >= info.count {
		errorf(
			k.c, expr_span(v.indices[0]), "L0361", "index %s is out of range for `%s`",
			bi_text(k.c, index.const_value.integer), type_name(k.c, array),
		)
		v.type = INVALID_TYPE
		return
	}
	fold_constant_element(v, operand, value)
}

// A constant array's or vector's element, at an index already in range, is a
// constant.
fold_constant_element :: proc(v: ^Expr_Index, operand: ^Expr_Base, index: i64) {
	if operand.const_value.kind == .Aggregate {
		v.const_value = operand.const_value.aggregate.elements[index]
		v.immutable = .Constant
	}
}

// An index into a built-in sequence, or a slice's `bound`: an integer or a rune,
// `int` when unfixed (design.md "Fixed arrays", "Slices").
check_integer_index :: proc(k: ^Checker, e: Expr, bound := false) -> bool {
	type := check_single_expr(k, e, TYPE_INT)
	if type == INVALID_TYPE || !materialize(k, e, TYPE_INT) {
		return false
	}
	if index_type := expr_base(e).type; !type_is_integer(k.c, index_type) && !type_is_rune(k.c, index_type) {
		if bound {
			errorf(k.c, expr_span(e), "L0477", "a slice bound must be an integer or rune, found `%s`", type_name(k.c, type))
		} else {
			errorf(k.c, expr_span(e), "L0362", "an index must be an integer or rune, found `%s`", type_name(k.c, type))
			if type_of(k.c, type).is_range {
				add_notef(k.c, NO_SPAN, "a part of a sequence is written `values[low:high]`, without the element at `high`")
			}
		}
		return false
	}
	return true
}

// `ok := key in m` (design.md "Maps") and `ok := x in low ..< high`
// (design.md "Ranges").
check_in :: proc(k: ^Checker, v: ^Expr_Binary) {
	// A written range takes its endpoint type from a typed element, so
	// `ch in 'a' ..= 'z'` tests a `u8` against a `Range(u8)`.
	if written, is_range := v.rhs.(^Expr_Range); is_range {
		element := check_single_expr(k, v.lhs)
		if element == INVALID_TYPE {
			return
		}
		hint := INVALID_TYPE
		if !type_is_untyped(k.c, element) && (type_is_integer(k.c, element) || type_is_rune(k.c, element)) {
			hint = range_type(k.c, element)
		}
		if check_single_expr(k, written, hint) == INVALID_TYPE {
			return
		}
		tested := type_of(k.c, written.type).element
		if user_in_applies(k, v, written.type, tested) && check_user_binary(k, v, element, written.type) {
			return
		}
		check_range_membership(k, v, written.type)
		return
	}
	container := check_single_expr(k, v.rhs)
	if container == INVALID_TYPE {
		return
	}
	// Nominal (design.md "Distinct types"): a distinct map reaches its own `in`.
	info := type_of(k.c, container)
	tested := info.is_range ? info.element : info.kind == .Map ? info.key : INVALID_TYPE
	if tested == INVALID_TYPE || user_in_applies(k, v, container, tested) {
		// design.md "Operator declarations": an element with no type of its own waits
		// for the declared operator's parameter, as an argument does.
		waits := argument_context(v.lhs) == .Waits
		element := waits ? INVALID_TYPE : check_single_expr(k, v.lhs)
		if element == INVALID_TYPE && !waits {
			return
		}
		if check_user_binary(k, v, element, container) {
			return
		}
		errorf(
			k.c, v.op_span, "L0587",
			"`in` tests a `map[K]V` for a key or a `Range(T)` for a value, found `%s`", type_name(k.c, container),
		)
		return
	}
	if info.is_range {
		if check_single_expr(k, v.lhs, tested) != INVALID_TYPE {
			check_range_membership(k, v, container)
		}
	} else if check_map_key(k, v.lhs, tested, true) {
		v.type = TYPE_BOOL
	}
}

// Whether a user `operator(in)` answers `v` for a built-in container of
// `tested`: the element is no such value, and an overload mentions the operands.
@(private = "file")
user_in_applies :: proc(k: ^Checker, v: ^Expr_Binary, container, tested: Type_Id) -> bool {
	probe := begin_probe(k.c)
	defer end_probe(k.c, probe)
	if check_map_key(k, clone_expr(k.c, v.lhs), tested, true) {
		return false
	}
	element := INVALID_TYPE
	if argument_context(v.lhs) != .Waits {
		element = check_single_expr(k, clone_expr(k.c, v.lhs))
		if element == INVALID_TYPE {
			return false
		}
	}
	operands := []Type_Id{element, container}
	return operator_exists(k, operator_candidates(k, "in", operands), operands)
}

// design.md "Ranges": `x in r` holds when `r.low <= x` and `x` is below
// `r.high`, or at it for a closed range. The element is already checked.
@(private = "file")
check_range_membership :: proc(k: ^Checker, v: ^Expr_Binary, range: Type_Id) {
	element := type_of(k.c, range).element
	if !materialize_value_expr(k, v.lhs, element, .Range) {
		return
	}
	v.type = TYPE_BOOL
}

// design.md "Maps": a key that is only compared may be a `string_view` for a
// `map[string]V`; one that is stored must be the owned `string`.
@(private = "file")
check_map_key :: proc(k: ^Checker, e: Expr, key: Type_Id, borrows: bool) -> bool {
	type := check_single_expr(k, e, key)
	if type == INVALID_TYPE || key == INVALID_TYPE {
		return false
	}
	if key == TYPE_STRING && type == TYPE_STRING_VIEW {
		if borrows {
			return true
		}
		errorf(k.c, expr_span(e), "L0310", "an inserted key must be an owned `string`, found `string_view`")
		add_notef(k.c, NO_SPAN, "`.copy()` makes a `string` from a `string_view`")
		fix_followed(k.c, e, ".copy()")
		return false
	}
	return materialize_value_expr(k, e, key, .Look_Up)
}

// design.md "Maps": only `m[key] = elem` creates an entry. Every other position
// names part of an element that must already be there, and panics for a missing
// key. Insertion may reallocate, so it is a mutable borrow of `m` for the
// statement, which `src/cfg.odin` records.
@(private = "file")
check_map_index :: proc(
	k: ^Checker, v: ^Expr_Index, info: ^Type_Info, inserts: bool, operand: ^Expr_Base,
) {
	if !check_map_key(k, v.indices[0], info.key, !inserts) {
		return
	}
	v.map_inserts = inserts
	v.type = info.element
	contribute_lifecycle_members(k, info.key)
	contribute_lifecycle_members(k, info.element)
	// The element lives in the map's storage, so a read copies it and a switch
	// borrows it, as for a dynamic array's (design.md "Switch ownership").
	owned_element_place(&v.base, info.element, operand)
	if inserts && !v.assignable {
		report_not_assignable(k, &v.base, "an inserting map index")
		v.type = INVALID_TYPE
	}
}

// design.md "Indexing and slicing": a place position requires the `inout`
// overload; any other position prefers the value one.
@(private = "file")
check_user_index :: proc(k: ^Checker, v: ^Expr_Index, operand: Type_Id, position: Expr_Position) -> bool {
	all, through_pointer := index_operators(k, "[]", operand)
	if len(all) == 0 {
		return false
	}
	if through_pointer {
		info := type_of(k.c, operand)
		v.operand = implicit_pointer_deref(k, v.operand, info.element, info.mutable)
	}
	candidates: []Symbol_Id
	if position == .Projected { candidates = select_leading_elsewhere(k, all) }
	if len(candidates) == 0 {
		candidates = select_by_place(k, all, operand_position(position) != .Value)
	}
	if len(candidates) == 0 && position == .Sliced_Mutably {
		candidates = all
	}
	if len(candidates) == 0 {
		errorf(
			k.c,
			v.span,
			"L0419",
			"`%s` has no `operator([])` returning `inout`, so this is not a place",
			type_name(k.c, operand),
		)
		return true
	}

	args, ok := index_arguments(k, v.operand, v.indices, candidates)
	if !ok {
		return true
	}
	chosen, bound := resolve_operator(k, v.span, "[]", candidates, args)
	if chosen == INVALID_SYMBOL {
		note_other_index_form(k, all, candidates, args, operand)
		return true
	}
	v.bound = bound
	annotate_user_operator(k, &v.base, chosen)
	if operator_result_is_place(k, chosen) {
		mark_writable_place(&v.base)
	}
	return true
}

// design.md "Indexing and slicing": position has selected `candidates`, none of
// which takes `args`, so an overload of the other form that does is named.
@(private = "file")
note_other_index_form :: proc(k: ^Checker, all, candidates: []Symbol_Id, args: []Arg_Info, operand: Type_Id) {
	for id in all {
		if slice.contains(candidates, id) || !candidates_viable(form_candidates(k, {id}, args, NO_SPAN)) {
			continue
		}
		sym := symbol_of(k.c, id)
		if operator_result_is_place(k, id) {
			add_notef(k.c, sym.span, "`%s` takes this index, but is for a location, and a value is read here", identifier_text(k.c, sym.name))
		} else {
			add_notef(k.c, sym.span, "`%s` takes this index, but returns a value, and a location is needed here", identifier_text(k.c, sym.name))
		}
	}
	if len(candidates) > 0 && operator_result_is_place(k, candidates[0]) {
		setters, _ := index_operators(k, "[]=", operand)
		for id in setters {
			sym := symbol_of(k.c, id)
			add_notef(k.c, sym.span, "`%s` is for a type with no `operator([])` returning `inout`", identifier_text(k.c, sym.name))
		}
	}
}

// The value overloads when each returns a pointer or a slice, which reaches a
// place without being one, or nil.
@(private = "file")
select_leading_elsewhere :: proc(k: ^Checker, all: []Symbol_Id) -> []Symbol_Id {
	values := select_by_place(k, all, false)
	for id in values {
		sym := symbol_of(k.c, id)
		if sym == nil || operator_result_is_place(k, id) {
			return nil
		}
		#partial switch underlying_kind(k.c, sym.result) {
		case .Pointer, .C_Pointer, .Slice:
		case:
			return nil
		}
	}
	return values
}

// `x[lo:hi]`: built in for a carrier, `operator([:])` for anything else.
check_slice :: proc(k: ^Checker, v: ^Expr_Slice) {
	operand := check_carrier_expr(k, v.operand, v.mutable ? .Sliced_Mutably : .Value)
	if operand == INVALID_TYPE {
		return
	}
	if check_builtin_slice(k, v, operand) {
		return
	}
	all := operator_candidates_for_receiver(k, "[:]", operand)
	if len(all) == 0 {
		errorf(
			k.c, v.span, "L0362",
			"`%s` cannot be sliced; a user type needs an `operator([:])` overload",
			type_name(k.c, operand),
		)
		note_sequence_behind(k, v.operand, v.span, type_of(k.c, operand), "slice")
		return
	}
	slicers := select_slicers(k, all, v.mutable)
	if len(slicers) == 0 {
		if v.mutable {
			errorf(
				k.c, v.span, "L0419",
				"`%s` has no `operator([:])` yielding a `[]mut T`, so it cannot be sliced mutably",
				type_name(k.c, operand),
			)
		} else {
			errorf(
				k.c, v.span, "L0419",
				"`%s` has only a mutable `operator([:])`; slice it with `mut`, as in `x[mut a:b]`",
				type_name(k.c, operand),
			)
		}
		return
	}
	// design.md "Indexing and slicing": an omitted endpoint means what it means
	// for built-in slicing, 0 and `x.len()`. The length is read from a second copy
	// of the operand, so only an operand whose evaluation has no effect qualifies.
	if v.lo == nil {
		zero := new(Expr_Literal, k.c.semantic_allocator)
		zero.span = v.span
		zero.kind = .Int
		zero.text = "0"
		v.lo = zero
	}
	length_omitted := false
	if v.hi == nil {
		if !is_effect_free_place(v.operand) {
			errorf(
				k.c, v.span, "L0421",
				"an omitted high endpoint is the operand's `len()`, so the operand must be a variable, field, or dereference; write the endpoint",
			)
			return
		}
		v.hi = synth_call(k.c, synth_selector(k.c, clone_expr(k.c, v.operand), "len", v.span), nil, v.span)
		length_omitted = true
	}
	endpoints := make([]Expr, 2, k.c.semantic_allocator)
	endpoints[0], endpoints[1] = v.lo, v.hi
	args, ok := index_arguments(k, v.operand, endpoints, slicers)
	if !ok {
		if length_omitted && expr_base(v.hi).type == INVALID_TYPE {
			add_notef(k.c, v.span, "an omitted high endpoint is the operand's `len()`")
		}
		return
	}
	chosen, bound := resolve_operator(k, v.span, "[:]", slicers, args)
	if chosen == INVALID_SYMBOL {
		return
	}
	v.bound = bound
	sym := annotate_user_operator(k, &v.base, chosen)
	// A `[]mut T` needs an exclusive receiver (design.md "Capabilities and the
	// one rule").
	if slice_is_mutable(k.c, v.type) && sym.receiver != .Inout {
		errorf(
			k.c,
			v.span,
			"L0547",
			"this `operator([:])` yields `%s`, which is an exclusive borrow, so its `self` parameter must be `inout`",
			type_name(k.c, v.type),
		)
		add_notef(k.c, sym.span, "declared here with a read-only receiver, which can only yield a read-only slice")
		v.type = INVALID_TYPE
	}
}

// design.md "Indexing and slicing": `x[mut a:b]` selects the overload yielding
// `[]mut T`, and `x[a:b]` the one yielding anything else. The destination
// selects nothing.
@(private = "file")
select_slicers :: proc(k: ^Checker, all: []Symbol_Id, mutable: bool) -> []Symbol_Id {
	out := make([dynamic]Symbol_Id, 0, len(all), context.temp_allocator)
	for candidate in all {
		if sym := symbol_of(k.c, candidate); sym != nil && slice_is_mutable(k.c, sym.result) == mutable {
			append(&out, candidate)
		}
	}
	return out[:]
}

// A variable, a field path, or a dereference: evaluating one twice reads the same
// place and runs nothing.
is_effect_free_place :: proc(e: Expr) -> bool {
	#partial switch v in e {
	case ^Expr_Ident:
		return true
	case ^Expr_Selector:
		return is_effect_free_place(v.operand)
	case ^Expr_Postfix:
		return v.op == .Caret && is_effect_free_place(v.operand)
	}
	return false
}

// design.md "Slices". False for anything but a built-in carrier.
@(private = "file")
check_builtin_slice :: proc(k: ^Checker, v: ^Expr_Slice, operand: Type_Id) -> bool {
	// Nominal, like `check_index`: a `distinct []T` leaves this to the user
	// `operator([:])` its declaration has to bring over.
	info := type_of(k.c, operand)
	if info == nil {
		return false
	}
	#partial switch info.kind {
	case .Array, .Slice, .Dynamic_Array, .String, .String_View, .C_Pointer:
	case:
		return false
	}
	base := expr_base(v.operand)
	// A constant array slices its materialised storage, which is static and
	// read-only.
	materialized := info.kind == .Array && request_materialization(k, v.operand)
	lo := v.lo == nil || check_integer_index(k, v.lo, bound = true)
	hi := v.hi == nil || check_integer_index(k, v.hi, bound = true)
	ok := lo && hi
	// The slice keeps its root's address, which a temporary would not outlive.
	if info.kind == .Array && !materialized && !base.addressable {
		errorf(k.c, v.span, "L0477", "`%s` has no storage to slice; bind it to a variable first", type_name(k.c, operand))
		ok = false
	}
	if info.kind == .Array && reject_packed_place(k, v.operand, v.span, "slice") {
		ok = false
	}
	v.immutable = .Temporary
	if info.kind == .C_Pointer && !require_unsafe_import(k, v.span, "slicing a C pointer") {
		ok = false
	}
	if !ok {
		return true
	}
	// design.md "Slices": `a[lo:hi]` is read-only; `a[mut lo:hi]` asks for the
	// mutable capability, which the operand must have.
	#partial switch info.kind {
	case .Array, .Dynamic_Array:
		if v.mutable && !base.assignable {
			report_not_assignable(k, base, "sliced mutably")
			return true
		}
		v.type = slice_of(k.c, info.element, v.mutable)
	case .Slice:
		if v.mutable && !info.mutable {
			errorf(
				k.c, v.span, "L0478",
				"`%s` is read-only, and a read-only slice never becomes mutable", type_name(k.c, operand),
			)
			return true
		}
		v.type = slice_of(k.c, info.element, v.mutable)
	case .String, .String_View:
		if v.mutable {
			errorf(k.c, v.span, "L0478", "a string is immutable and cannot be sliced mutably")
			return true
		}
		// The bounds are checked at run time against the length and the encoding.
		v.type = TYPE_STRING_VIEW
	case .C_Pointer:
		// Without a high bound there is no length, so the result stays a C
		// pointer (design.md "C pointers").
		v.type = v.hi == nil ? c_pointer_to(k.c, info.element) : slice_of(k.c, info.element, mutable = true)
	}
	return true
}

// The overloads a place or value position may use; a value position falls back
// to `inout` ones when there is nothing else.
@(private = "file")
select_by_place :: proc(k: ^Checker, all: []Symbol_Id, place: bool) -> []Symbol_Id {
	out := make([dynamic]Symbol_Id, 0, len(all), context.temp_allocator)
	for candidate in all {
		if operator_result_is_place(k, candidate) == place {
			append(&out, candidate)
		}
	}
	if len(out) == 0 && !place {
		return all
	}
	return out[:]
}

// The already-checked receiver, then every index, checked here once.
index_arguments :: proc(
	k: ^Checker,
	receiver: Expr,
	indices: []Expr,
	candidates: []Symbol_Id,
) -> ([]Arg_Info, bool) {
	args := make([]Arg_Info, len(indices) + 1, context.temp_allocator)
	args[0] = arg_from_expr(receiver)
	args[0].is_receiver = true
	ok := true
	for index, position in indices {
		expected := agreed_index_param(k, candidates, position, len(indices))
		// design.md "Arguments typed after inference".
		if expected == INVALID_TYPE && argument_context(index) == .Waits &&
		   argument_waits(k, candidates, INVALID_IDENTIFIER, position + 1) {
			args[position + 1] = Arg_Info{expr = index, span = expr_span(index), waiting = true}
			continue
		}
		if check_single_expr(k, index, expected) == INVALID_TYPE {
			ok = false
			continue
		}
		args[position + 1] = arg_from_expr(index)
	}
	return args, ok
}

// The expected type for an index, so `counts[.North]` resolves: the parameter
// type every candidate the indices can bind agrees on, or INVALID_TYPE.
agreed_index_param :: proc(k: ^Checker, candidates: []Symbol_Id, position: int, arity: int) -> Type_Id {
	agreed := INVALID_TYPE
	for id in candidates {
		sym := symbol_of(k.c, id)
		if sym == nil || !indices_bind(sym, arity) {
			continue
		}
		if agreed == INVALID_TYPE {
			agreed = sym.params[position + 1]
		} else if agreed != sym.params[position + 1] {
			return INVALID_TYPE
		}
	}
	return agreed
}

// Whether `arity` indices after the receiver bind `sym`'s parameters as
// positional arguments do (`build_candidate`): one each, with a default for
// every parameter left over.
@(private = "file")
indices_bind :: proc(sym: ^Symbol, arity: int) -> bool {
	if arity + 1 > len(sym.params) {
		return false
	}
	for slot in arity + 1 ..< len(sym.params) {
		if slot >= len(sym.param_defaults) || sym.param_defaults[slot] == nil {
			return false
		}
	}
	return true
}

// ---------------------------------------------------------- packed fields --

// design.md "@(packed)": a pointer, a view, or an `inout` argument is an
// ordinary, aligned place, so one reaching `place` through a packed struct is
// reported, as what `verb` does to it.
reject_packed_place :: proc(k: ^Checker, place: Expr, span: Span, verb: string) -> bool {
	field, packed := packed_field_reached(k, place)
	if packed {
		errorf(k.c, span, "L0614", "cannot %s `%s`: it is reached through a packed struct", verb, field)
	}
	return packed
}

// design.md "@(packed)": the name of a field that may be misaligned because
// it, or a field holding it in the same storage, sits in a packed struct.
@(private)
packed_field_reached :: proc(k: ^Checker, operand: Expr) -> (string, bool) {
	cur := operand
	for {
		name: string
		next: Expr
		#partial switch v in cur {
		case ^Expr_Ident:
			// A case binding over a packed field names that field.
			if sym := symbol_of(k.c, v.symbol); sym != nil && sym.packed_field != "" {
				return sym.packed_field, true
			}
			return "", false
		case ^Expr_Selector:
			name, next = v.name.text, v.operand
		case ^Expr_Index:
			// An embedded array's element or vector's lane shares its storage; any
			// other indexed container is separate storage.
			#partial switch underlying_kind(k.c, expr_base(v.operand).type) {
			case .Array, .Simd:
				cur = v.operand
				continue
			}
			return "", false
		case ^Expr_Call:
			// `field.get(value)` selects from what `value` points at.
			reflect, is_reflect := v.operation.(Call_Reflect)
			sym := symbol_of(k.c, reflect.field)
			if !is_reflect || reflect.op != .Field_Get || sym == nil || len(v.bound) != 1 {
				return "", false
			}
			name, next = identifier_text(k.c, sym.name), v.bound[0]
		}
		if next == nil {
			return "", false
		}
		struct_type := type_underlying(k.c, expr_base(next).type)
		through_pointer := false
		if info := type_of(k.c, struct_type); info != nil && info.kind == .Pointer {
			struct_type = type_underlying(k.c, info.element)
			through_pointer = true
		}
		if info := type_of(k.c, struct_type); info != nil && info.kind == .Struct && info.packed {
			return name, true
		}
		// A pointer's target is separate storage, aligned for its own type.
		if through_pointer {
			return "", false
		}
		cur = next
	}
}
