// Compile-time iteration members: the `iter` and `next` the compiler contributes
// to a built-in iterable, and the views and iterators of the iteration adapters
// (design.md "Iteration protocol", "Iteration adapters"). The backend writes
// their bodies by shape (`emit_synth_iter`, `emit_synth_adapter`); evaluation
// runs the same shapes over records holding the fields the emitted ones hold.
package lokec

import "core:unicode/utf8"

// Whether a member of `kind` is one `eval_iteration_member` runs.
@(private)
eval_runs_by_shape :: proc(kind: Synth_Kind) -> bool {
	#partial switch kind {
	case .Adapter_View, .Adapter_Iter, .Iterator_Copy, .Indexed_Next, .Copied_Next,
	     .Range_Iter, .Range_Iter_Reverse, .Range_Next,
	     .Array_Iter, .Array_Iter_Reverse, .Dynamic_Iter, .Dynamic_Iter_Reverse,
	     .Array_Next, .Slice_Ref_Next, .Slice_Mut_Next,
	     .Text_Iter, .Text_Next, .Rune_Offsets_Next,
	     .Map_Iter, .Map_View_Iter, .Map_Next, .Map_Keys_Next, .Map_Values_Next:
		return true
	}
	return false
}

// design.md "Maps": the order is unspecified, so no traversal of a map advances.
@(private)
eval_map_order_fail :: proc(ev: ^Evaluator, span: Span) -> bool {
	return eval_fail(ev, span, "L0593", "a map cannot be iterated at compile time: its iteration order is unspecified")
}

// Runs the member `symbol` on the receiver stored at `self`.
@(private)
eval_iteration_member :: proc(ev: ^Evaluator, symbol: ^Symbol, self: ^Eval_Value, site: Span) -> (out: Eval_Value, success: bool) {
	c := ev.k.c
	eval_step(ev, site) or_return
	#partial switch symbol.synth {
	case .Map_Iter, .Map_View_Iter:
		// Making a cursor asks nothing of the order, and no step of it runs, so
		// the cursor's zero stands for it.
		return zero_value(ev, symbol.result)

	case .Map_Next, .Map_Keys_Next, .Map_Values_Next:
		return {}, eval_map_order_fail(ev, site)

	case .Adapter_View:
		// A view holds its source, or points at it.
		held := Eval_Value{kind = .Nil, type = TYPE_RAWPTR, target = self}
		if type_of(c, symbol.result).adapter_by_value {
			held = copy_value(ev, self^) or_return
		}
		return eval_record(ev, symbol.result, held)

	case .Adapter_Iter:
		view := type_of(c, symbol.params[0])
		source := shape_field(ev, self, ADAPTER_SOURCE, site) or_return
		if !view.adapter_by_value {
			source = source.target
		}
		if source == nil {
			return {}, eval_fail(ev, site, "L0341", "this view has no compile-time source")
		}
		inner := eval_invoke(ev, symbol.iteration_target, nil, site, receiver = source) or_return
		#partial switch view.adapter_kind {
		case .Indexed:
			return eval_record(ev, symbol.result, inner, eval_count_value(ev, 0))
		case .Copied:
			return eval_record(ev, symbol.result, inner)
		}
		return inner, true

	case .Iterator_Copy:
		return copy_value(ev, self^)

	case .Indexed_Next, .Copied_Next:
		inner := shape_field(ev, self, ITER_ADAPTER_INNER, site) or_return
		handed := symbol_of(c, symbol.iteration_target).result
		option := eval_invoke(ev, symbol.iteration_target, nil, site, receiver = inner) or_return
		if option.variant != union_index_of(c, handed, "some") {
			return eval_option(ev, symbol.result, {}, false)
		}
		item := option_payload(c, symbol.result)
		yielded := eval_union_payload(option)
		if symbol.synth == .Indexed_Next {
			counter := shape_field(ev, self, ITER_ADAPTER_INDEX, site) or_return
			index := counter^
			counter^ = eval_count_value(ev, cursor_position(ev, counter) + 1)
			yielded = eval_record(ev, item, yielded, index) or_return
		} else {
			yielded = eval_own_yielded(ev, yielded, option_payload(c, handed), item, site) or_return
		}
		return eval_option(ev, symbol.result, yielded, true)

	case .Range_Iter, .Range_Iter_Reverse:
		// `{ current, bound, closed, reversed }`: a reverse cursor counts down
		// from the high endpoint to the low one.
		low := shape_field(ev, self, RANGE_LOW, site) or_return
		high := shape_field(ev, self, RANGE_HIGH, site) or_return
		closed := shape_field(ev, self, RANGE_CLOSED, site) or_return
		if symbol.synth == .Range_Iter_Reverse {
			return eval_record(ev, symbol.result, high^, low^, closed^, eval_bool(true))
		}
		return eval_record(ev, symbol.result, low^, high^, closed^, eval_bool(false))

	case .Range_Next:
		return eval_range_next(ev, symbol, self, site)

	case .Array_Iter, .Array_Iter_Reverse, .Dynamic_Iter, .Dynamic_Iter_Reverse:
		// `{ data, index, reversed }` over the elements the source holds now. A
		// reverse cursor starts one past the end and steps back before use.
		reversed := symbol.synth == .Array_Iter_Reverse || symbol.synth == .Dynamic_Iter_Reverse
		data := Eval_Value {
			kind     = .Aggregate,
			type     = element_type_at(c, symbol.result, ITER_ARRAY_DATA, 0),
			elements = self.elements,
		}
		return eval_record(ev, symbol.result, data, eval_count_value(ev, reversed ? len(self.elements) : 0), eval_bool(reversed))

	case .Array_Next, .Slice_Ref_Next, .Slice_Mut_Next:
		data := shape_field(ev, self, ITER_ARRAY_DATA, site) or_return
		index := shape_field(ev, self, ITER_ARRAY_INDEX, site) or_return
		reversed := shape_field(ev, self, ITER_ARRAY_REVERSED, site) or_return
		at := cursor_position(ev, index)
		if reversed.boolean ? at <= 0 : at >= len(data.elements) {
			return eval_option(ev, symbol.result, {}, false)
		}
		if reversed.boolean {
			at -= 1
		}
		index^ = eval_count_value(ev, reversed.boolean ? at : at + 1)
		// A slice lends the element where it is stored. Only a compile-time-only
		// element, which has no storage to lend, is handed over by value.
		yielded := Eval_Value{kind = .Nil, type = option_payload(c, symbol.result), target = &data.elements[at]}
		if symbol.synth == .Array_Next {
			yielded = copy_value(ev, data.elements[at]) or_return
		}
		return eval_option(ev, symbol.result, yielded, true)

	case .Text_Iter:
		// `{ view, offset }`. A `rune_offsets()` view holds the text it walks.
		text := self^
		if text.kind != .String {
			held := shape_field(ev, self, VIEW_SOURCE, site) or_return
			text = held^
		}
		text.type = TYPE_STRING_VIEW
		return eval_record(ev, symbol.result, text, eval_count_value(ev, 0))

	case .Text_Next, .Rune_Offsets_Next:
		view := shape_field(ev, self, ITER_TEXT_VIEW, site) or_return
		offset := shape_field(ev, self, ITER_TEXT_OFFSET, site) or_return
		at := cursor_position(ev, offset)
		if at >= len(view.text) {
			return eval_option(ev, symbol.result, {}, false)
		}
		point, used := utf8.decode_rune_in_string(view.text[at:])
		offset^ = eval_count_value(ev, at + used)
		yielded := Eval_Value{kind = .Rune, type = TYPE_RUNE, integer = bi_from_i64(ev.alloc, i64(point))}
		if symbol.synth == .Rune_Offsets_Next {
			yielded = eval_record(ev, option_payload(c, symbol.result), yielded, eval_count_value(ev, at)) or_return
		}
		return eval_option(ev, symbol.result, yielded, true)
	}
	return {}, eval_fail(ev, site, "L0341", "`%s` has no body to evaluate", identifier_text(c, symbol.name))
}

// One step of a range cursor, as `emit_synth_range_next` takes it: yielding a
// closed range's last value clears `closed` instead of stepping past it, so
// `..= max` never needs `max + 1`.
@(private = "file")
eval_range_next :: proc(ev: ^Evaluator, symbol: ^Symbol, self: ^Eval_Value, site: Span) -> (out: Eval_Value, success: bool) {
	current := shape_field(ev, self, ITER_RANGE_CURRENT, site) or_return
	bound := shape_field(ev, self, ITER_RANGE_HIGH, site) or_return
	closed := shape_field(ev, self, ITER_RANGE_CLOSED, site) or_return
	reversed := shape_field(ev, self, ITER_RANGE_REVERSED, site) or_return
	order := bi_cmp(current.integer, bound.integer)
	// A reverse cursor is live above its bound, and a forward one below it; at
	// the bound only a closed one is.
	if (reversed.boolean ? order < 0 : order > 0) || order == 0 && !closed.boolean {
		return eval_option(ev, symbol.result, {}, false)
	}
	one := bi_from_i64(ev.alloc, 1)
	defer bi_release(one)
	yielded := current^
	if reversed.boolean {
		// An open cursor is one above what it yields next.
		if !closed.boolean {
			yielded.integer = bi_sub(ev.alloc, current.integer, one)
			current^ = yielded
		}
		closed.boolean = false
	} else if closed.boolean && order == 0 {
		closed.boolean = false
	} else {
		current.integer = bi_add(ev.alloc, current.integer, one)
	}
	return eval_option(ev, symbol.result, yielded, true)
}

// `copied()` clones what `next` lent and passes on what it already owned
// (`own_yielded`).
@(private = "file")
eval_own_yielded :: proc(ev: ^Evaluator, value: Eval_Value, handed, wanted: Type_Id, site: Span) -> (out: Eval_Value, success: bool) {
	c := ev.k.c
	if handed == wanted {
		return value, true
	}
	if type_is_pointer(c, handed) {
		if value.target == nil {
			return {}, eval_fail(ev, site, "L0343", "this iterator lent a nil pointer")
		}
		return copy_value(ev, value.target^)
	}
	held, target := underlying_info(c, handed), underlying_info(c, wanted)
	if value.kind != .Aggregate || len(value.elements) != len(target.fields) {
		return {}, eval_fail(ev, site, "L0341", "this element has no compile-time fields to copy")
	}
	elements := eval_elements(ev, len(target.fields)) or_return
	for field, index in target.fields {
		elements[index] = eval_own_yielded(
			ev, value.elements[index], symbol_of(c, held.fields[index]).type, symbol_of(c, field).type, site,
		) or_return
	}
	return Eval_Value{kind = .Aggregate, type = wanted, elements = elements}, true
}

// A record of `type` holding `fields` in order.
@(private = "file")
eval_record :: proc(ev: ^Evaluator, type: Type_Id, fields: ..Eval_Value) -> (out: Eval_Value, success: bool) {
	elements := eval_elements(ev, len(fields)) or_return
	copy(elements, fields)
	return Eval_Value{kind = .Aggregate, type = type, elements = elements}, true
}

@(private = "file")
eval_bool :: proc(value: bool) -> Eval_Value {
	return Eval_Value{kind = .Boolean, type = TYPE_BOOL, boolean = value}
}

// Field `index` of the view or iterator at `record`. One that evaluation did not
// make, such as a zero value, has no fields to read.
@(private = "file")
shape_field :: proc(ev: ^Evaluator, record: ^Eval_Value, index: int, site: Span) -> (^Eval_Value, bool) {
	if record == nil || index >= len(record.elements) {
		return nil, eval_fail(ev, site, "L0341", "this view or iterator has no compile-time value")
	}
	return &record.elements[index], true
}

// The position an `int` cursor field holds.
@(private = "file")
cursor_position :: proc(ev: ^Evaluator, field: ^Eval_Value) -> int {
	position, _ := bi_to_i64(ev.alloc, field.integer)
	return int(position)
}
