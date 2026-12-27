// Compile-time containers and their operations. A compile-time container is only
// its contents: a `[dynamic]T`'s elements, or a map's key/value pairs in
// insertion order. Capacity and map iteration order have no compile-time answer
// and are rejected, never approximated.
package lokec

// The key and value halves of a map entry live at `2i` and `2i+1`.
@(private = "file")
MAP_ENTRY_KEY :: 0
@(private = "file")
MAP_ENTRY_VALUE :: 1

@(private)
eval_container_literal :: proc(ev: ^Evaluator, v: ^Expr_Composite) -> (out: Eval_Value, success: bool) {
	is_map := type_is_map(ev.k.c, unconverted_type(v))
	elements := eval_elements(ev, len(v.elements) * (is_map ? 2 : 1)) or_return
	// A map entry's key is evaluated before its value (design.md "Evaluation
	// order"), and each is copied before later elements can change its source.
	for element, index in v.elements {
		if !is_map {
			elements[index] = eval_copied(ev, element.value) or_return
			continue
		}
		elements[2 * index + MAP_ENTRY_KEY] = eval_copied(ev, element.key) or_return
		elements[2 * index + MAP_ENTRY_VALUE] = eval_copied(ev, element.value) or_return
	}
	literal := Eval_Value{kind = .Aggregate, type = unconverted_type(v), elements = elements}
	if is_map {
		return map_deduplicate(ev, literal)
	}
	return literal, true
}

// A repeated key keeps the last value, as at run time. Entries move down within
// the literal's own block.
@(private = "file")
map_deduplicate :: proc(ev: ^Evaluator, m: Eval_Value) -> (out: Eval_Value, success: bool) {
	out = m
	out.elements = m.elements[:0]
	for index := 0; index < len(m.elements); index += 2 {
		at := map_find(ev, &out, m.elements[index]) or_return
		if at >= 0 {
			out.elements[at + MAP_ENTRY_VALUE] = m.elements[index + MAP_ENTRY_VALUE]
			continue
		}
		kept := len(out.elements)
		m.elements[kept + MAP_ENTRY_KEY] = m.elements[index + MAP_ENTRY_KEY]
		m.elements[kept + MAP_ENTRY_VALUE] = m.elements[index + MAP_ENTRY_VALUE]
		out.elements = m.elements[:kept + 2]
	}
	return out, true
}

// The entry index of `key`, or -1. A linear scan: each comparison costs a step, so
// the step limit stops a map at about 1400 keys, too few to want a hash index.
// design.md "Inferred effects": a map operation on a key runs the key's own
// `hash`, so it runs here too, though its result places nothing.
@(private = "file")
map_find :: proc(ev: ^Evaluator, m: ^Eval_Value, key: Eval_Value) -> (out: int, success: bool) {
	if key_type := container_key(ev.k.c, m.type); comparison_runs_own_equality(ev.k.c, key_type) {
		eval_hash(ev, key, key_type, 0, ev.origin) or_return
	}
	for index := 0; index < len(m.elements); index += 2 {
		same := eval_map_key_equal(ev, m.type, m.elements[index], key) or_return
		if same {
			return index, true
		}
	}
	return -1, true
}

// The runtime's key policy; structural equality only for the built-in one.
@(private = "file")
eval_map_key_equal :: proc(ev: ^Evaluator, map_type: Type_Id, a, b: Eval_Value) -> (out: bool, success: bool) {
	eval_step(ev, ev.origin) or_return
	policy := ev.k.c.map_key_policies[container_key(ev.k.c, map_type)]
	if !key_policy_settled(policy) {
		return false, eval_fail(ev, ev.origin, "L0405", "a map key operation was not resolved during checking")
	}
	if policy.kind == .Builtin {
		return eval_compare(ev, .Eq_Eq, a, b)
	}
	if policy.equal == INVALID_SYMBOL {
		return false, eval_fail(ev, ev.origin, "L0341", "the map key's equality cannot be evaluated")
	}
	result := eval_invoke(ev, policy.equal, nil, ev.origin, []Eval_Value{a, b}) or_return
	if result.kind != .Boolean {
		return false, eval_fail(ev, ev.origin, "L0341", "the map key's equality must return a boolean")
	}
	return result.boolean, true
}

// The value slot of `key`, which must be there.
@(private)
eval_map_entry :: proc(ev: ^Evaluator, m: ^Eval_Value, key: Eval_Value, span: Span) -> (out: ^Eval_Value, success: bool) {
	at := map_find(ev, m, key) or_return
	if at < 0 {
		// What panics at run time is a compile-time error.
		return nil, eval_fail(ev, span, "L0343", "this key is not in the map")
	}
	return &m.elements[at + MAP_ENTRY_VALUE], true
}

// The value slot for `key`, adding a placeholder entry when it is missing. A new
// entry keeps `key` as it is, so the caller has copied it.
@(private)
map_entry_place :: proc(ev: ^Evaluator, m: ^Eval_Value, key: Eval_Value) -> (out: ^Eval_Value, success: bool) {
	at := map_find(ev, m, key) or_return
	if at >= 0 {
		return &m.elements[at + MAP_ENTRY_VALUE], true
	}
	zero := zero_value(ev, container_element(ev.k.c, m.type)) or_return
	eval_splice(ev, m, len(m.elements), 0, key, zero) or_return
	return &m.elements[len(m.elements) - 1], true
}

// Replaces `removed` elements at `at` with `inserted`, in the block `self` has when
// they fit. A new block has room to spare, so a container that grows one element
// at a time costs memory in proportion to its size.
@(private = "file")
eval_splice :: proc(ev: ^Evaluator, self: ^Eval_Value, at, removed: int, inserted: ..Eval_Value) -> bool {
	count := len(self.elements) - removed + len(inserted)
	eval_bulk_step(ev, ev.origin, len(self.elements) - at, EVAL_ELEMENTS_PER_STEP) or_return
	room := max(self.capacity, len(self.elements))
	block := raw_data(self.elements)[:room]
	if count > room {
		block = eval_elements(ev, max(count, 2 * room, 8)) or_return
		self.capacity = len(block)
		copy(block, self.elements[:at])
	}
	copy(block[at + len(inserted):], self.elements[at + removed:])
	copy(block[at:], inserted)
	self.elements = block[:count]
	return true
}

// Appends zeroes to a dynamic array until it has `size` elements.
@(private = "file")
eval_grow :: proc(ev: ^Evaluator, self: ^Eval_Value, size: int, span: Span) -> bool {
	element := container_element(ev.k.c, self.type)
	eval_hooks_supported(ev, element, span) or_return
	for len(self.elements) < size {
		zero := zero_value(ev, element) or_return
		eval_splice(ev, self, len(self.elements), 0, zero) or_return
	}
	return true
}

// `make(T, counts..., allocator)`. design.md "Compile-time procedure evaluation":
// the storage is the evaluator's own, whichever allocator is named, so only what
// the operands do and a bad count are left of the allocation.
@(private)
eval_make :: proc(ev: ^Evaluator, v: ^Expr_Call) -> (out: Eval_Value, success: bool) {
	checked := v.operation.(Call_Allocation)
	allocator := len(v.bound) - 1
	counts: [2]int
	for index in 0 ..< allocator {
		if v.bound[index] != nil {
			count := eval_expr(ev, v.bound[index]) or_return
			counts[index] = eval_count(ev, count, expr_span(v.bound[index])) or_return
		}
	}
	if v.bound[allocator] != nil {
		eval_expr(ev, v.bound[allocator]) or_return
	}
	made := zero_value(ev, checked.type) or_return
	if !type_is_map(ev.k.c, checked.type) {
		if v.bound[1] != nil && counts[0] > counts[1] {
			return {}, eval_fail(ev, v.span, "L0343", "a container's length cannot exceed its capacity")
		}
		if counts[0] > 0 {
			eval_grow(ev, &made, counts[0], v.span) or_return
		}
	}
	if checked.fallible {
		return eval_named_union(ev, unconverted_type(v), "ok", made)
	}
	return made, true
}

// A mutating operation needs a place; a read can take any value.
@(private)
eval_container_op :: proc(ev: ^Evaluator, v: ^Expr_Call, symbol: ^Symbol) -> (out: Eval_Value, success: bool) {
	defer { if !eval_memory_ok(ev) { success = false } }
	if len(v.bound) == 0 || v.bound[0] == nil {
		return Eval_Value{}, false
	}
	receiver: Eval_Value
	self := eval_receiver(ev, v, symbol, &receiver) or_return
	element := container_element(ev.k.c, self.type)
	// What follows the receiver, evaluated in written order; `append` takes a pack.
	operands: [3]Eval_Value
	for step in 1 ..< len(v.bound) {
		if symbol.container_op != .Append {
			index := v.bound_order == nil ? step : v.bound_order[step]
			operands[index] = eval_copied(ev, v.bound[index]) or_return
		}
	}

	switch symbol.container_op {
	case .None:
		return {}, eval_fail(ev, v.span, "L0405", "a container call has no operation")

	case .Allocator:
		// Compile-time storage is the evaluator's own, which the zero handle,
		// the default provider's, stands for (design.md "Allocators").
		return zero_value(ev, TYPE_ALLOCATOR)

	case .Append:
		added := eval_appended(ev, v) or_return
		defer delete(added, ev.alloc)
		eval_splice(ev, self, len(self.elements), 0, ..added) or_return
		return eval_alloc_ok(ev, symbol)

	case .Sort, .Reverse_Sort:
		// A dynamic array is sorted as its place. A slice's receiver is a copy of
		// its header, but the header's elements are the viewed storage itself
		// (`eval_slice`), so sorting them sorts what the slice views (standard-library.md
		// "Sorting slices").
		if symbol.receiver != .Inout && underlying_kind(ev.k.c, self.type) != .Slice {
			return {}, eval_fail(ev, v.span, "L0341", "this value cannot be sorted at compile time")
		}
		// The same `core:slice` procedure the emitted member calls, so a sort's
		// order of equal elements is the same at compile time as at run time.
		sorter := sort_instance(ev.k.c, element, symbol.container_op)
		if sorter == INVALID_SYMBOL {
			return {}, eval_fail(ev, v.span, "L0341", "this value cannot be sorted at compile time")
		}
		values := Eval_Value{kind = .Aggregate, type = slice_of(ev.k.c, element, mutable = true), elements = self.elements}
		eval_invoke(ev, sorter, nil, v.span, []Eval_Value{values}) or_return
		return eval_void(), true

	case .Swap:
		// As for `sort`: a slice swaps the elements it views (standard-library.md
		// "Swapping elements").
		if symbol.receiver != .Inout && underlying_kind(ev.k.c, self.type) != .Slice {
			return {}, eval_fail(ev, v.span, "L0341", "this value cannot be rearranged at compile time")
		}
		left := eval_count(ev, operands[1], expr_span(v.bound[1])) or_return
		right := eval_count(ev, operands[2], expr_span(v.bound[2])) or_return
		for at in ([2]int{left, right}) {
			if at >= len(self.elements) {
				return {}, eval_fail(ev, v.span, "L0361", "index %d is out of range", at)
			}
		}
		held := take_value(ev, self.elements[left]) or_return
		store_in_place(ev.k.c, &self.elements[left], self.elements[right])
		store_in_place(ev.k.c, &self.elements[right], held)
		return eval_void(), true

	case .Chunks_Mut:
		// Its chunks are handed out by a protocol iterator, which compile-time
		// evaluation does not run.
		return {}, eval_fail(ev, v.span, "L0341", "`chunks_mut` has no compile-time meaning yet")

	case .Split_At_Mut:
		// Both halves view the receiver's elements (standard-library.md "Splitting a
		// mutable slice").
		mid := eval_count(ev, operands[1], expr_span(v.bound[1])) or_return
		if mid > len(self.elements) {
			return {}, eval_fail(ev, v.span, "L0361", "split index %d is out of range for length %d", mid, len(self.elements))
		}
		halves := eval_elements(ev, 2) or_return
		halves[0] = Eval_Value{kind = .Aggregate, type = self.type, elements = self.elements[:mid]}
		halves[1] = Eval_Value{kind = .Aggregate, type = self.type, elements = self.elements[mid:]}
		return Eval_Value{kind = .Aggregate, type = symbol.result, elements = halves}, true

	case .Insert:
		at := eval_count(ev, operands[1], expr_span(v.bound[1])) or_return
		if at > len(self.elements) {
			return {}, eval_fail(ev, v.span, "L0361", "index %d is out of range", at)
		}
		eval_splice(ev, self, at, 0, operands[2]) or_return
		return eval_alloc_ok(ev, symbol)

	case .Pop:
		if len(self.elements) == 0 {
			return eval_option(ev, symbol.result, Eval_Value{}, false)
		}
		last := self.elements[len(self.elements) - 1]
		self.elements = self.elements[:len(self.elements) - 1]
		return eval_option(ev, symbol.result, last, true)

	case .Remove, .Remove_Unordered:
		at := eval_count(ev, operands[1], expr_span(v.bound[1])) or_return
		if at >= len(self.elements) {
			return {}, eval_fail(ev, v.span, "L0361", "index %d is out of range", at)
		}
		taken := self.elements[at]
		if symbol.container_op == .Remove {
			eval_splice(ev, self, at, 1) or_return
		} else {
			// The last element moves into the hole.
			self.elements[at] = self.elements[len(self.elements) - 1]
			self.elements = self.elements[:len(self.elements) - 1]
		}
		return taken, true

	case .Clear, .Map_Clear:
		self.elements = self.elements[:0]
		return eval_void(), true

	case .Resize:
		size := eval_count(ev, operands[1], expr_span(v.bound[1])) or_return
		if size <= len(self.elements) {
			self.elements = self.elements[:size]
			return eval_alloc_ok(ev, symbol)
		}
		eval_grow(ev, self, size, v.span) or_return
		return eval_alloc_ok(ev, symbol)

	case .Reserve, .Shrink, .Map_Reserve,
	     .Map_Shrink:
		// No allocation here, so these do nothing observable.
		eval_count(ev, operands[1], expr_span(v.bound[1])) or_return
		return eval_alloc_ok(ev, symbol)

	case .Map_Entries, .Map_Keys, .Map_Values,
	     .Map_Lookup_Value, .Map_Find, .Map_Remove,
	     .Map_Find_Or_Insert, .Map_Try_Insert:
		return eval_map_op(ev, symbol, self, operands[1], operands[2])
	}
	return Eval_Value{}, false
}

@(private = "file")
eval_map_op :: proc(ev: ^Evaluator, symbol: ^Symbol, self: ^Eval_Value, key, value: Eval_Value) -> (out: Eval_Value, success: bool) {
	#partial switch symbol.container_op {
	case .Map_Entries, .Map_Keys, .Map_Values:
		// design.md "Maps": only walking a view asks for the unspecified order,
		// and no step of one runs (`eval_iteration_member`), so the view's zero
		// stands for it.
		return zero_value(ev, symbol.result)

	case .Map_Lookup_Value, .Map_Find, .Map_Remove:
		at := map_find(ev, self, key) or_return
		if at < 0 {
			return eval_option(ev, symbol.result, Eval_Value{}, false)
		}
		entry := &self.elements[at + MAP_ENTRY_VALUE]
		#partial switch symbol.container_op {
		case .Map_Find:
			pointer := Eval_Value {
				kind   = .Nil,
				type   = union_variant_payload(ev.k.c, symbol.result, union_index_of(ev.k.c, symbol.result, "some")),
				target = entry,
			}
			return eval_option(ev, symbol.result, pointer, true)
		case .Map_Remove:
			taken := entry^
			eval_splice(ev, self, at, 2) or_return
			return eval_option(ev, symbol.result, taken, true)
		}
		copied := copy_value(ev, entry^) or_return
		return eval_option(ev, symbol.result, copied, true)

	case .Map_Find_Or_Insert, .Map_Try_Insert:
		at := map_find(ev, self, key) or_return
		if at < 0 {
			at = len(self.elements)
			eval_splice(ev, self, at, 0, key, value) or_return
		} else if symbol.container_op == .Map_Try_Insert {
			// design.md "Map container operations": `find_or_insert` stores
			// `elem` only for a new key; `try_insert` updates an existing one.
			self.elements[at + MAP_ENTRY_VALUE] = value
		}
		if symbol.container_op == .Map_Try_Insert {
			return eval_alloc_ok(ev, symbol)
		}
		return eval_map_slot(ev, symbol, &self.elements[at + MAP_ENTRY_VALUE])
	}
	return Eval_Value{}, false
}

// An `int` argument, with the negative-count fault the runtime raises.
@(private = "file")
eval_count :: proc(ev: ^Evaluator, value: Eval_Value, span: Span) -> (out: int, success: bool) {
	number, fits := bi_to_i64(ev.alloc, value.integer)
	if !fits || number < 0 {
		return 0, eval_fail(ev, span, "L0343", "a container count cannot be negative")
	}
	return int(number), true
}

// What `append` adds, or a call packs as `pack`, in written order; a spread adds a
// copy of each element it views, or its address where a `..^T` pack lends it
// (design.md "Variadic parameters").
@(private)
eval_appended :: proc(ev: ^Evaluator, v: ^Expr_Call, pack := INVALID_TYPE) -> (out: []Eval_Value, success: bool) {
	added := make([dynamic]Eval_Value, 0, len(v.variadic_pack), ev.alloc)
	if v.variadic_forwards {
		eval_append_spread(ev, &added, v.bound[v.variadic_slot], pack) or_return
		return added[:], true
	}
	for operand in v.variadic_pack {
		if operand.spread {
			eval_append_spread(ev, &added, operand.value, pack) or_return
			continue
		}
		copied := eval_copied(ev, operand.value) or_return
		append(&added, copied)
	}
	return added[:], true
}

@(private = "file")
eval_append_spread :: proc(ev: ^Evaluator, added: ^[dynamic]Eval_Value, spread: Expr, pack: Type_Id) -> bool {
	viewed := eval_expr(ev, spread) or_return
	_, lends := checked_spread_lends(ev.k.c, expr_base(spread).type, pack)
	for &element in viewed.elements {
		if lends {
			append(added, Eval_Value{kind = .Nil, type = slice_element(ev.k.c, pack), target = &element})
			continue
		}
		copied := copy_value(ev, element) or_return
		append(added, copied)
	}
	return true
}

// What an operation that might allocate answers when it had nothing to allocate:
// nothing, or `.ok` carrying `Unit` for the `try_` spelling.
@(private = "file")
eval_alloc_ok :: proc(ev: ^Evaluator, symbol: ^Symbol) -> (out: Eval_Value, success: bool) {
	if !container_member_is_fallible(ev.k.c, symbol) {
		return eval_void(), true
	}
	unit := zero_value(ev, ev.k.c.unit_type) or_return
	return eval_named_union(ev, symbol.result, "ok", unit)
}

// `find_or_insert`'s `^mut V`, wrapped in `.ok` for the `try_` spelling.
@(private = "file")
eval_map_slot :: proc(ev: ^Evaluator, symbol: ^Symbol, slot: ^Eval_Value) -> (Eval_Value, bool) {
	if container_member_is_fallible(ev.k.c, symbol) {
		payload := union_variant_payload(ev.k.c, symbol.result, union_index_of(ev.k.c, symbol.result, "ok"))
		return eval_named_union(ev, symbol.result, "ok", Eval_Value{kind = .Nil, type = payload, target = slot})
	}
	return Eval_Value{kind = .Nil, type = symbol.result, target = slot}, true
}

// `key in m`, or `x in r` (design.md "Ranges").
@(private)
eval_in :: proc(ev: ^Evaluator, v: ^Expr_Binary) -> (out: Eval_Value, success: bool) {
	// A failing `or_return` in the key leaves before the subject is evaluated.
	key := eval_operand(ev, v.lhs, {v.rhs}) or_return
	subject := eval_expr(ev, v.rhs) or_return
	present: bool
	if info := type_of(ev.k.c, subject.type); info != nil && info.is_range &&
	   subject.kind == .Aggregate && len(subject.elements) == 3 {
		present = eval_in_range(
			ev, key, subject.elements[RANGE_LOW], subject.elements[RANGE_HIGH], subject.elements[RANGE_CLOSED].boolean,
		) or_return
	} else {
		at := map_find(ev, &subject, key) or_return
		present = at >= 0
	}
	return Eval_Value{kind = .Boolean, type = TYPE_BOOL, boolean = present}, true
}

// Whether `low <= x`, and `x < high`, or `x <= high` when `closed`, for `x in r`
// and a switch's range case alike. Only orderings: a `distinct` endpoint's own
// `==` never runs.
@(private)
eval_in_range :: proc(ev: ^Evaluator, x, low, high: Eval_Value, closed: bool) -> (out: bool, success: bool) {
	above := eval_compare(ev, .Lt_Eq, low, x) or_return
	below := eval_compare(ev, closed ? .Lt_Eq : .Lt, x, high) or_return
	return above && below, true
}
