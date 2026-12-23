// Compile-time statements: blocks, `defer`, declarations, assignment, loops,
// `switch`, and `return`.
package lokec

import "core:slice"

@(private)
eval_block :: proc(ev: ^Evaluator, b: ^Block) -> Eval_Flow {
	return b == nil ? .Normal : eval_stmts(ev, b.stmts, true)
}

// Runs `stmts` until one leaves; a scope then runs the `defer`s it registered,
// in reverse.
@(private = "file")
eval_stmts :: proc(ev: ^Evaluator, stmts: []Stmt, scope: bool) -> Eval_Flow {
	frame := current_frame(ev)
	mark := len(frame.defers)
	flow := Eval_Flow.Normal
	for stmt in stmts {
		flow = eval_stmt(ev, stmt)
		if flow != .Normal {
			break
		}
	}
	if scope {
		flow = run_defers(ev, frame, mark, flow)
	}
	return flow
}

// An `errdefer` runs only when the scope is left by returning the failure
// variant (design.md "defer statement").
@(private = "file")
run_defers :: proc(ev: ^Evaluator, frame: ^Eval_Frame, mark: int, flow: Eval_Flow) -> Eval_Flow {
	result := flow
	failing := false
	if flow == .Return && frame.result_type != INVALID_TYPE {
		if shape, fallible := fallible_of(ev.k.c, frame.result_type); fallible {
			failing = frame.result.variant == shape.failure
		}
	}
	for index := len(frame.defers) - 1; index >= mark; index -= 1 {
		deferred := frame.defers[index]
		if deferred.on_failure && !failing {
			continue
		}
		if eval_stmt(ev, deferred.stmt) == .Fail {
			result = .Fail
		}
	}
	resize(&frame.defers, mark)
	return result
}

@(private)
eval_stmt :: proc(ev: ^Evaluator, stmt: Stmt) -> Eval_Flow {
	result := eval_stmt_inner(ev, stmt)
	if !eval_memory_ok(ev) { return .Fail }
	// The signal of an `or_return` or an `or_else` exit is spent here, so a later
	// failure is not one (design.md "or_else expression").
	if frame := current_frame(ev); result == .Fail && frame.exiting != .Normal && !ev.failed {
		flow := frame.exiting
		frame.exiting = .Normal
		return flow
	}
	return result
}

@(private = "file")
eval_stmt_inner :: proc(ev: ^Evaluator, stmt: Stmt) -> Eval_Flow {
	if !eval_step(ev, stmt_span(stmt)) { return .Fail }
	switch s in stmt {
	case ^Stmt_Error:
		return .Normal

	case ^Item_Impl:
		return .Normal

	case ^Decl:
		return eval_local_decl(ev, s)

	case ^Stmt_Expr:
		for expr in s.exprs {
			if _, ok := eval_expr(ev, expr); !ok {
				return .Fail
			}
		}
		return .Normal

	case ^Stmt_Assign:
		return eval_assign(ev, s)

	case ^Stmt_If:
		if s.init != nil {
			if flow := eval_stmt(ev, s.init); flow != .Normal {
				return flow
			}
		}
		cond, ok := eval_expr(ev, s.cond)
		if !ok { return .Fail }
		if cond.boolean {
			return eval_block(ev, s.then)
		}
		if s.otherwise != nil {
			return eval_stmt(ev, s.otherwise)
		}
		return .Normal

	case ^Stmt_For:
		return eval_for(ev, s)

	case ^Stmt_Switch:
		return eval_switch(ev, s)

	case ^Stmt_Defer:
		append(&current_frame(ev).defers, s)
		return .Normal

	case ^Stmt_Return:
		return eval_return(ev, s)

	case ^Stmt_Branch:
		return s.kind == .Break ? .Break : .Continue

	case ^Block:
		return eval_block(ev, s)

	case ^Stmt_When:
		// Not a scope: its `defer`s belong to the surrounding one.
		return s.selected == nil ? .Normal : eval_stmts(ev, s.selected.stmts, false)

	case ^Stmt_Foreach:
		return eval_foreach(ev, s)

	case ^Stmt_Parallel:
		// design.md "Parallel blocks": running the tasks serially would
		// not be a faithful substitute.
		eval_fail(ev, s.keyword, "L0341", "a `parallel` block cannot run during compile-time evaluation")
		return .Fail

	case ^Stmt_Spawn:
	}
	eval_fail(ev, stmt_span(stmt), "L0341", "this statement has no compile-time meaning")
	return .Fail
}

@(private = "file")
eval_local_decl :: proc(ev: ^Evaluator, d: ^Decl) -> Eval_Flow {
	frame := current_frame(ev)
	// design.md "Storage modifiers": the storage persists between calls, so it
	// is runtime state that evaluation can neither read nor modify.
	if d.duration != .None {
		eval_fail(
			ev, d.span, "L0341", "a `%s` local has no compile-time meaning",
			d.duration == .Static ? "static" : "thread_local",
		)
		return .Fail
	}
	if d.destructure.active {
		values, ok := eval_destructure(ev, &d.destructure, d.values[0])
		if !ok { return .Fail }
		// Scratch, as for assignment: each binding's slot copies its value out.
		defer delete(values, ev.alloc)
		for symbol_id, index in d.symbols {
			if !eval_bind_local(ev, frame, symbol_id, values[index]) { return .Fail }
		}
		return .Normal
	}
	for symbol_id, index in d.symbols {
		symbol := symbol_of(ev.k.c, symbol_id)
		// A body-local type holds no value.
		if symbol != nil && symbol.kind == .Type {
			continue
		}
		// Only a declaration without an initializer needs its type's zero; an
		// unfixed constant such as `N :: 3` has none, and `_: T` binds nothing.
		value: Eval_Value
		ok: bool
		if index < len(d.values) && d.values[index] != nil {
			value, ok = eval_copied(ev, d.values[index])
		} else if symbol == nil {
			continue
		} else {
			ok = eval_hooks_supported(ev, symbol.type, d.span)
			if ok {
				value, ok = zero_value(ev, symbol.type)
			}
		}
		if !ok || !eval_bind_local(ev, frame, symbol_id, value) {
			return .Fail
		}
	}
	return .Normal
}

@(private = "file")
eval_bind_local :: proc(ev: ^Evaluator, frame: ^Eval_Frame, symbol_id: Symbol_Id, value: Eval_Value) -> bool {
	if symbol_id == INVALID_SYMBOL {
		return true
	}
	// A fresh slot per declaration, so each loop iteration has its own.
	slot, ok := eval_slot(ev, value)
	if !ok {
		return false
	}
	frame.locals[symbol_id] = slot
	return true
}

// design.md "Destructuring": one evaluation; fields the record does not own are
// copied.
@(private = "file")
eval_destructure :: proc(ev: ^Evaluator, plan: ^Destructure, operand: Expr) -> (out: []Eval_Value, success: bool) {
	record := eval_expr(ev, operand) or_return
	if record.kind != .Aggregate || len(record.elements) < len(plan.fields) {
		return nil, eval_fail(ev, expr_span(operand), "L0341", "this value has no compile-time fields to destructure")
	}
	values, err := make([]Eval_Value, len(plan.fields), ev.alloc)
	if err != nil {
		return nil, false
	}
	owned := eval_owns_value(operand)
	for index in 0 ..< len(plan.fields) {
		if index < len(plan.retained) && !plan.retained[index] {
			continue
		}
		// A padding field fills no binding, so the field's own slot is read.
		slot := int(symbol_of(ev.k.c, plan.fields[index]).index)
		values[index] = record.elements[slot]
		if !owned {
			values[index] = copy_value(ev, record.elements[slot]) or_return
		}
	}
	return values, true
}

@(private = "file")
eval_assign :: proc(ev: ^Evaluator, s: ^Stmt_Assign) -> Eval_Flow {
	if s.lowered != nil {
		return eval_stmts(ev, s.lowered.stmts, scope = !s.lowered_inline)
	}
	if s.op != .Assign {
		return eval_compound_assign(ev, s)
	}
	if s.destructure.active {
		values, ok := eval_destructure(ev, &s.destructure, s.rhs[0])
		if !ok { return .Fail }
		defer delete(values, ev.alloc)
		// design.md "Destructuring": a narrower union widens to its destination's.
		for target, index in s.lhs {
			from, to := symbol_of(ev.k.c, s.destructure.fields[index]).type, expr_base(target).type
			if !is_discard(target) && union_widens_to(ev.k.c, from, to) {
				values[index] = widen_eval_value(ev.k.c, values[index], from, to)
			}
		}
		return eval_write_targets(ev, s, values)
	}
	// The array is scratch: each write copies a value out.
	values, value_err := make([]Eval_Value, len(s.rhs), ev.alloc)
	if value_err != nil { return .Fail }
	defer delete(values, ev.alloc)
	for value, index in s.rhs {
		if assign_setter(s, index) != nil {
			continue
		}
		copied, ok := eval_copied(ev, value)
		if !ok { return .Fail }
		values[index] = copied
	}
	return eval_write_targets(ev, s, values)
}

// design.md "Assignment statements": values, then destinations, then writes.
// design.md "Indexing and slicing": a setter destination's write calls
// `operator([]=)` with the arguments the checker bound, its value among them.
@(private = "file")
eval_write_targets :: proc(ev: ^Evaluator, s: ^Stmt_Assign, values: []Eval_Value) -> Eval_Flow {
	destinations, err := make([]Eval_Destination, len(s.lhs), ev.alloc)
	if err != nil { return .Fail }
	defer delete(destinations, ev.alloc)
	for target, index in s.lhs {
		for preparation in assign_preparations(s, index) {
			if flow := eval_stmt(ev, preparation); flow != .Normal {
				return flow
			}
		}
		if assign_setter(s, index) != nil {
			continue
		}
		destination, ok := eval_destination(ev, target)
		if !ok { return .Fail }
		destinations[index] = destination
	}
	for destination, index in destinations {
		if setter := assign_setter(s, index); setter != nil {
			if _, ok := eval_operator_call(ev, setter.symbol, setter.bound, s.op_span); !ok { return .Fail }
			continue
		}
		slot, ok := destination_slot(ev, destination)
		if !ok { return .Fail }
		retyped := values[index]
		retyped.type = slot.type != INVALID_TYPE ? slot.type : retyped.type
		store_in_place(ev.k.c, slot, retyped)
	}
	return .Normal
}

// design.md "Evaluation order": an inline element keeps its place when its
// array or struct is written whole, so a later destination prepared inside it
// still names the storage it writes.
@(private = "file")
store_in_place :: proc(c: ^Compiler, slot: ^Eval_Value, value: Eval_Value) {
	elements := slot.elements
	#partial switch underlying_kind(c, slot.type) {
	case .Array, .Simd, .Struct:
		if len(elements) == len(value.elements) {
			for element, index in value.elements {
				store_in_place(c, &elements[index], element)
			}
			slot^ = value
			slot.elements = elements
			return
		}
	}
	slot^ = value
}

// A prepared assignment destination. `m[key] = elem` keeps its map and key and
// inserts in the write phase, as at run time, so the insertion cannot move an
// entry that another destination already names.
@(private = "file")
Eval_Destination :: struct {
	slot:   ^Eval_Value,
	map_of: ^Eval_Value,
	key:    Eval_Value,
}

@(private = "file")
eval_destination :: proc(ev: ^Evaluator, target: Expr) -> (out: Eval_Destination, success: bool) {
	if index, is_index := target.(^Expr_Index); is_index && index.map_inserts {
		base := eval_aggregate_place(ev, index.operand) or_return
		if type_is_map(ev.k.c, base.type) {
			key := eval_copied(ev, index.indices[0]) or_return
			return Eval_Destination{map_of = base, key = key}, true
		}
	}
	slot := eval_place(ev, target) or_return
	return Eval_Destination{slot = slot}, true
}

@(private = "file")
destination_slot :: proc(ev: ^Evaluator, destination: Eval_Destination) -> (^Eval_Value, bool) {
	if destination.map_of != nil {
		return map_entry_place(ev, destination.map_of, destination.key)
	}
	return destination.slot, true
}

@(private = "file")
eval_compound_assign :: proc(ev: ^Evaluator, s: ^Stmt_Assign) -> Eval_Flow {
	// A direct user `+=` writes through its `inout` destination.
	if s.operator != INVALID_SYMBOL && s.operator_direct {
		operands := [2]Expr{s.lhs[0], s.rhs[0]}
		_, ok := eval_operator_call(ev, s.operator, operands[:], s.op_span)
		return ok ? .Normal : .Fail
	}
	slot, ok := eval_place(ev, s.lhs[0])
	if !ok { return .Fail }
	operand, operand_ok := eval_expr(ev, s.rhs[0])
	if !operand_ok { return .Fail }
	// design.md "Evaluation order": the destination is read after the right operand.
	result: Eval_Value
	switch {
	case s.operator != INVALID_SYMBOL:
		// The user `+` it falls back to, its destination evaluated once, then a
		// replacing write.
		result, ok = eval_operator_call(ev, s.operator, nil, s.op_span, []Eval_Value{slot^, operand})
		// design.md "Widening by label": a narrower result takes the destination's tags.
		if from := symbol_of(ev.k.c, s.operator).result; ok && union_widens_to(ev.k.c, from, slot.type) {
			result = widen_eval_value(ev.k.c, result, from, slot.type)
		}
	case type_is_simd(ev.k.c, slot.type):
		// Lane-wise, since `constant` carries no lanes.
		result, ok = eval_simd_binary_values(ev, compound_operator(s.op), s.op_span, slot.type, slot^, operand)
	case:
		result, ok = eval_scalar_binary(ev, compound_operator(s.op), s.op_span, slot^, operand, slot.type, slot.type)
	}
	if !ok { return .Fail }
	slot^ = result
	return .Normal
}

@(private = "file")
eval_for :: proc(ev: ^Evaluator, s: ^Stmt_For) -> Eval_Flow {
	if s.init != nil {
		if flow := eval_stmt(ev, s.init); flow != .Normal {
			return flow
		}
	}
	for {
		if !eval_step(ev, s.span) { return .Fail }
		if s.cond != nil {
			cond, ok := eval_expr(ev, s.cond)
			if !ok { return .Fail }
			if !cond.boolean {
				return .Normal
			}
		}
		flow := eval_block(ev, s.body)
		#partial switch flow {
		case .Fail, .Return:
			return flow
		case .Break:
			return .Normal
		}
		if s.post != nil {
			// An `or_return` in the post statement leaves the loop too.
			if post := eval_stmt(ev, s.post); post != .Normal {
				return post
			}
		}
	}
}

// design.md "foreach statement": a range walks its endpoints; other kinds
// already hold their elements.
@(private = "file")
eval_foreach :: proc(ev: ^Evaluator, s: ^Stmt_Foreach) -> Eval_Flow {
	#partial switch s.kind {
	case .Static:
		// The checked copies run in order.
		for copy_block in s.expansion {
			if flow := eval_block(ev, copy_block); flow != .Normal {
				return flow
			}
		}
		return .Normal

	case .Range, .Stored_Range:
		return eval_range_foreach(ev, s)

	case .Array, .Slice, .Dynamic:
		// A `&mut` loop needs the container's own storage, and so does a
		// borrowed binding over a place or a named constant, which is
		// materialized for it (design.md "Borrowing iteration"). A slice is a
		// view of that storage, whichever expression made it.
		_, constant := constant_root_of(ev.k.c, s.iterable)
		stored := eval_frame_place(ev, s.iterable) || constant != INVALID_SYMBOL
		if s.kind != .Slice && (foreach_is_place_loop(s) || s.borrows && stored) {
			container, ok := eval_place(ev, s.iterable)
			if !ok { return .Fail }
			return eval_sequence_foreach(ev, s, container.elements)
		}
		// The loop borrows a place, so nothing writes it meanwhile; what another
		// value was read from may be written.
		container, ok := eval_owned(ev, s.iterable, !eval_borrows_storage(ev, s.iterable))
		if !ok { return .Fail }
		return eval_sequence_foreach(ev, s, container.elements)

	case .Text:
		return eval_text_foreach(ev, s)

	case .Map:
		return eval_map_foreach(ev, s)

	case .Protocol:
		return eval_protocol_foreach(ev, s)
	}
	eval_fail(ev, s.span, "L0341", "this `foreach` has no compile-time meaning")
	return .Fail
}

// Counts out from the low end, so `..= max` needs no `max + 1`. `reversed()`
// mirrors the value; `indexed()` still counts up (design.md "Reverse iteration").
@(private = "file")
eval_range_foreach :: proc(ev: ^Evaluator, s: ^Stmt_Foreach) -> Eval_Flow {
	lo, hi: Eval_Value
	closed := false
	if written, is_range := s.iterable.(^Expr_Range); is_range {
		low, low_ok := eval_expr(ev, written.lo)
		if !low_ok { return .Fail }
		high, high_ok := eval_expr(ev, written.hi)
		if !high_ok { return .Fail }
		lo, hi = low, high
		closed = written.op == .Range_Incl
	} else {
		stored, ok := eval_expr(ev, s.iterable)
		if !ok { return .Fail }
		if stored.kind != .Aggregate || len(stored.elements) <= RANGE_CLOSED || stored.elements[RANGE_CLOSED].kind != .Boolean {
			eval_fail(ev, expr_span(s.iterable), "L0341", "this range has no compile-time meaning")
			return .Fail
		}
		lo = stored.elements[RANGE_LOW]
		hi = stored.elements[RANGE_HIGH]
		closed = stored.elements[RANGE_CLOSED].boolean
	}
	if lo.kind != .Integer && lo.kind != .Rune {
		eval_fail(ev, expr_span(s.iterable), "L0341", "this range has no compile-time meaning")
		return .Fail
	}
	one := bi_from_i64(ev.alloc, 1)
	span := bi_sub(ev.alloc, hi.integer, lo.integer)
	if closed {
		open_span := span
		span = bi_add(ev.alloc, open_span, one)
		bi_release(open_span)
	}
	// Only a reversed range counts down from its last offset.
	last: Big_Int
	if s.reversed {
		last = bi_sub(ev.alloc, span, one)
	}
	defer bi_release(last)
	count, fits := bi_to_i64(ev.alloc, span)
	if !fits {
		// A high endpoint far below the low one yields nothing; the step limit
		// ends a very long range first.
		count = bi_sign(span) < 0 ? 0 : max(i64)
	}
	bi_release(one, span)
	for index in 0 ..< int(min(count, i64(max(int)))) {
		offset := bi_from_i64(ev.alloc, i64(index))
		if s.reversed {
			forward := offset
			offset = bi_sub(ev.alloc, last, forward)
			bi_release(forward)
		}
		value := lo
		// The loop variable holds the sum, which the body may keep; the offset
		// is only this step's.
		value.integer = bi_add(ev.alloc, lo.integer, offset)
		bi_release(offset)
		flow := eval_foreach_step(ev, s, Eval_Yield{owned = value}, index)
		if flow != .Normal {
			return flow == .Break ? .Normal : flow
		}
	}
	return .Normal
}

// design.md "String iteration": yields Unicode scalar values, decoded as the
// loop steps, so `break` and `return` stop decoding.
@(private = "file")
eval_text_foreach :: proc(ev: ^Evaluator, s: ^Stmt_Foreach) -> Eval_Flow {
	subject, ok := eval_expr(ev, s.iterable)
	if !ok { return .Fail }
	index := 0
	for point in subject.text {
		element := Eval_Value{kind = .Rune, type = TYPE_RUNE, integer = bi_from_i64(ev.alloc, i64(point))}
		flow := eval_foreach_step(ev, s, Eval_Yield{owned = element}, index)
		if flow != .Normal {
			return flow == .Break ? .Normal : flow
		}
		index += 1
	}
	return .Normal
}

// design.md "Maps": the order is unspecified, so a map is not traversed.
@(private = "file")
eval_map_foreach :: proc(ev: ^Evaluator, s: ^Stmt_Foreach) -> Eval_Flow {
	eval_map_order_fail(ev, s.span)
	return .Fail
}

// design.md "Iteration protocol": `it := x.iter()`, then `it.next()` each step
// until it yields `.none`, as `emit_protocol_foreach` runs it. A member the
// compiler wrote runs by its shape (`eval_iteration_member`).
@(private = "file")
eval_protocol_foreach :: proc(ev: ^Evaluator, s: ^Stmt_Foreach) -> Eval_Flow {
	c := ev.k.c
	next := symbol_of(c, s.next_symbol)
	some := union_index_of(c, next.result, "some")
	traversed := foreach_traversed_type(c, s)
	handed := union_variant_payload(c, next.result, some)
	iterator, made := eval_invoke(ev, s.iter_symbol, []Expr{s.iterable}, s.span)
	if !made { return .Fail }
	cursor, held := eval_slot(ev, iterator)
	if !held { return .Fail }
	for index := 0; ; index += 1 {
		option, ok := eval_invoke(ev, s.next_symbol, nil, s.span, receiver = cursor)
		if !ok { return .Fail }
		if option.variant != some {
			return .Normal
		}
		yielded, lent := eval_handed_yield(ev, traversed, handed, eval_union_payload(option), s.span)
		if !lent { return .Fail }
		flow := eval_foreach_step(ev, s, yielded, index)
		if flow != .Normal {
			return flow == .Break ? .Normal : flow
		}
	}
}

@(private = "file")
eval_sequence_foreach :: proc(ev: ^Evaluator, s: ^Stmt_Foreach, elements: []Eval_Value) -> Eval_Flow {
	for index in 0 ..< len(elements) {
		at := s.reversed ? len(elements) - 1 - index : index
		flow := eval_foreach_step(ev, s, Eval_Yield{lent = &elements[at]}, index)
		if flow != .Normal {
			return flow == .Break ? .Normal : flow
		}
	}
	return .Normal
}

// What a step hands the header's pattern (design.md "Yield modes"): storage the
// source lends, or a value the step owns. A record handed over part by part is
// `parts`, or an owned record `next` returned as `handed` rather than as the
// element, whose fields are read against the element's.
@(private = "file")
Eval_Yield :: struct {
	lent:   ^Eval_Value,
	owned:  Eval_Value,
	handed: Type_Id,
	parts:  []Eval_Yield,
}

// `value` as `next` handed it over at type `handed`, read against `logical`: the
// element itself is owned, and a pointer to it lends the storage it names.
@(private = "file")
eval_handed_yield :: proc(ev: ^Evaluator, logical, handed: Type_Id, value: Eval_Value, span: Span) -> (Eval_Yield, bool) {
	switch {
	case handed == logical:
		return Eval_Yield{owned = value}, true
	case type_is_pointer(ev.k.c, handed):
		if value.target == nil {
			return {}, eval_fail(ev, span, "L0343", "this iterator lent a nil pointer")
		}
		return Eval_Yield{lent = value.target}, true
	}
	return Eval_Yield{owned = value, handed = handed}, true
}

// Part `slot` of `source`, a record over `logical`.
@(private = "file")
eval_yield_part :: proc(ev: ^Evaluator, logical: Type_Id, source: Eval_Yield, slot: int, span: Span) -> (Eval_Yield, bool) {
	if len(source.parts) > 0 {
		return source.parts[slot], true
	}
	record := source.lent != nil ? source.lent^ : source.owned
	if record.kind != .Aggregate || slot >= len(record.elements) {
		return {}, eval_fail(ev, span, "L0341", "this element has no compile-time fields to destructure")
	}
	if source.lent != nil {
		return Eval_Yield{lent = &record.elements[slot]}, true
	}
	c := ev.k.c
	field := element_type_at(c, logical, slot, 0)
	handed := source.handed != INVALID_TYPE ? element_type_at(c, source.handed, slot, 0) : field
	return eval_handed_yield(ev, field, handed, record.elements[slot], span)
}

// `continue` ends only the step.
@(private = "file")
eval_foreach_step :: proc(ev: ^Evaluator, s: ^Stmt_Foreach, yielded: Eval_Yield, index: int) -> Eval_Flow {
	if !eval_step(ev, s.span) { return .Fail }
	if !bind_numbered_element(ev, s, yielded, index, s.indexings) { return .Fail }
	flow := eval_block(ev, s.body)
	return flow == .Continue ? .Normal : flow
}

// Binds the header to `element` once each of `indexings` `indexed()` calls has
// paired what is below it with the step's count (design.md "Iteration
// adapters").
@(private = "file")
bind_numbered_element :: proc(ev: ^Evaluator, s: ^Stmt_Foreach, element: Eval_Yield, index, indexings: int) -> bool {
	if indexings == 0 {
		return bind_eval_pattern(ev, current_frame(ev), s.bindings, s.element_type, s.item_type, element, s.span)
	}
	pair := [2]Eval_Yield{ELEMENT_FIRST = element, ELEMENT_SECOND = {owned = eval_count_value(ev, index)}}
	return bind_numbered_element(ev, s, Eval_Yield{parts = pair[:]}, index, indexings - 1)
}

// design.md "Element bindings", as `bind_foreach_pattern` emits it: one name is
// the whole of `source`, and several are its fields. A lent leaf is the source's
// storage and an owned one the step's value; a name over a record of lent parts
// receives a fresh record of pointers to them, at `item`.
@(private = "file")
bind_eval_pattern :: proc(
	ev: ^Evaluator, frame: ^Eval_Frame, bindings: []Foreach_Binding, logical, item: Type_Id, source: Eval_Yield, span: Span,
) -> bool {
	c := ev.k.c
	if len(bindings) == 1 {
		binding := bindings[0]
		if len(binding.group) > 0 {
			return bind_eval_pattern(ev, frame, binding.group, logical, item, source, span)
		}
		if binding.symbol == INVALID_SYMBOL {
			return true
		}
		projected := foreach_projected_record(c, logical, item)
		if projected || len(source.parts) > 0 || source.handed != INVALID_TYPE {
			record := eval_yield_record(ev, logical, projected ? item : logical, source, span) or_return
			return eval_bind_local(ev, frame, binding.symbol, record)
		}
		if source.lent != nil {
			frame.locals[binding.symbol] = source.lent
			return true
		}
		return eval_bind_local(ev, frame, binding.symbol, source.owned)
	}
	// design.md "Destructuring": a padding field fills no binding.
	info := underlying_info(c, logical)
	if named_field_count(c, info) != len(bindings) {
		return eval_fail(ev, span, "L0341", "this element has no compile-time fields to destructure")
	}
	position := 0
	for field_id in info.fields {
		if field_is_padding(c, field_id) {
			continue
		}
		field := symbol_of(c, field_id)
		slot := int(field.index)
		part := eval_yield_part(ev, logical, source, slot, span) or_return
		bind_eval_pattern(ev, frame, bindings[position:][:1], field.type, foreach_projected_field(c, item, slot), part, span) or_return
		position += 1
	}
	return true
}

// The record one name receives, at `bound`: `logical` itself, or its projection
// to pointers at the lent parts. An owned part moves in, and a lent one that
// `bound` holds by value is copied out.
@(private = "file")
eval_yield_record :: proc(ev: ^Evaluator, logical, bound: Type_Id, source: Eval_Yield, span: Span) -> (out: Eval_Value, success: bool) {
	c := ev.k.c
	logical_info, bound_info := underlying_info(c, logical), underlying_info(c, bound)
	elements := eval_elements(ev, len(bound_info.fields)) or_return
	for field_id, slot in bound_info.fields {
		want, have := symbol_of(c, field_id).type, symbol_of(c, logical_info.fields[slot]).type
		part := eval_yield_part(ev, logical, source, slot, span) or_return
		switch {
		case want != have && type_is_pointer(c, want):
			elements[slot] = Eval_Value{kind = .Nil, type = want, target = part.lent}
		case want != have || len(part.parts) > 0:
			elements[slot] = eval_yield_record(ev, have, want, part, span) or_return
		case part.lent != nil:
			elements[slot] = copy_value(ev, part.lent^) or_return
		case:
			elements[slot] = part.owned
		}
	}
	return Eval_Value{kind = .Aggregate, type = bound, elements = elements}, true
}

@(private = "file")
eval_switch :: proc(ev: ^Evaluator, s: ^Stmt_Switch) -> Eval_Flow {
	if s.init != nil {
		if flow := eval_stmt(ev, s.init); flow != .Normal {
			return flow
		}
	}
	// A `.name(&mut binding)` case binds the payload in the subject's own storage,
	// and so does any binding over a place (design.md "Switch ownership").
	if switch_binds_place(s) || s.kind == .Pattern && eval_frame_place(ev, s.subject) {
		place, ok := eval_place(ev, s.subject)
		if !ok { return .Fail }
		return eval_variant_switch(ev, s, place^, place)
	}
	if s.kind == .Pattern {
		subject, ok := eval_expr(ev, s.subject)
		return ok ? eval_variant_switch(ev, s, subject) : .Fail
	}
	tests_write := false
	for entry in s.cases {
		tests_write ||= prov_indices_may_write(ev.k.c, entry.values)
	}
	subject, ok := eval_owned(ev, s.subject, tests_write)
	if !ok { return .Fail }
	default_index := -1
	for entry, index in s.cases {
		if len(entry.values) == 0 {
			default_index = index
			continue
		}
		for value in entry.values {
			matched, match_ok := eval_case_matches(ev, subject, value)
			if !match_ok { return .Fail }
			if matched {
				return eval_stmts(ev, s.cases[index].stmts, true)
			}
		}
	}
	if default_index >= 0 {
		return eval_stmts(ev, s.cases[default_index].stmts, true)
	}
	return .Normal
}

// Dispatches on the variant index, as the emitter compares the tag.
@(private = "file")
eval_variant_switch :: proc(ev: ^Evaluator, s: ^Stmt_Switch, subject: Eval_Value, place: ^Eval_Value = nil) -> Eval_Flow {
	chosen := -1
	fallback := -1
	for entry, index in s.cases {
		if len(entry.variant_indices) == 0 {
			fallback = index
			continue
		}
		if slice.contains(entry.variant_indices, subject.variant) {
			chosen = index
			break
		}
	}
	if chosen < 0 {
		chosen = fallback
	}
	if chosen < 0 {
		return .Normal
	}
	entry := s.cases[chosen]
	if len(entry.fields) > 0 {
		return eval_case_fields(ev, s, entry, subject, place)
	}
	if entry.binding_symbol != INVALID_SYMBOL && !eval_bind_case_payload(ev, current_frame(ev), entry, subject, place) {
		return .Fail
	}
	return eval_stmts(ev, entry.stmts, true)
}

// design.md "Switch ownership": a binding over a place names the payload in the
// subject's storage, and any other binding owns a copy.
@(private = "file")
eval_bind_case_payload :: proc(
	ev: ^Evaluator, frame: ^Eval_Frame, entry: Switch_Case, subject: Eval_Value, place: ^Eval_Value,
) -> bool {
	if place != nil && len(place.elements) > 0 {
		frame.locals[entry.binding_symbol] = &place.elements[0]
		return true
	}
	bound, copied := copy_value(ev, eval_union_payload(subject))
	return copied && eval_bind_local(ev, frame, entry.binding_symbol, bound)
}

// design.md "Union argument expansion": the arm for the subject's variant, with
// the payload bound as the switch it stands for binds it.
@(private)
eval_dispatch :: proc(ev: ^Evaluator, s: ^Stmt_Switch) -> (out: Eval_Value, success: bool) {
	subject: Eval_Value
	place: ^Eval_Value
	if eval_frame_place(ev, s.subject) {
		found := eval_place(ev, s.subject) or_return
		subject, place = found^, found
	} else {
		value := eval_expr(ev, s.subject) or_return
		subject = value
	}
	for entry in s.cases {
		if len(entry.variant_indices) != 1 || entry.variant_indices[0] != subject.variant {
			continue
		}
		if entry.binding_symbol == INVALID_SYMBOL {
			return eval_expr(ev, entry.arm)
		}
		// A constant initialiser has no frame, so the payload gets one of its own.
		frame := current_frame(ev)
		own_frame := frame == nil
		if own_frame {
			frame = eval_push_frame(ev, INVALID_SYMBOL, s.span) or_return
		}
		defer if own_frame {
			eval_pop_frame(ev, frame)
		}
		eval_bind_case_payload(ev, frame, entry, subject, place) or_return
		return eval_expr(ev, entry.arm)
	}
	return {}, eval_fail(ev, s.span, "L0341", "this union value has no variant to dispatch")
}

// Whether `subject` is a place rooted in this frame's storage or reached through a
// pointer, which a binding then names rather than copies.
@(private = "file")
eval_frame_place :: proc(ev: ^Evaluator, subject: Expr) -> bool {
	if !expression_is_borrowed_place(subject) {
		return false
	}
	frame := current_frame(ev)
	if frame == nil {
		return false
	}
	cur := subject
	for {
		#partial switch v in cur {
		case ^Expr_Ident:
			_, local := frame.locals[v.symbol]
			return local
		case ^Expr_Selector:
			if v.operand == nil {
				return false
			}
			// `p.f` is a field of what `p` points at.
			if type_is_pointer(ev.k.c, expr_base(v.operand).type) {
				return true
			}
			cur = v.operand
		case ^Expr_Index:
			// An element lives in its container's storage, which `eval_place`
			// reaches through the operand; a slice's is the storage it views.
			if v.resolution.kind == .User_Operator {
				return false
			}
			#partial switch underlying_kind(ev.k.c, expr_base(v.operand).type) {
			case .Array, .Dynamic_Array, .Slice, .Map:
				cur = v.operand
			case:
				return false
			}
		case ^Expr_Postfix:
			// A pointer's target is storage wherever it lives; a box's payload is
			// its own.
			if v.op != .Caret {
				return false
			}
			if !v.boxed {
				return true
			}
			cur = v.operand
		case:
			return false
		}
	}
}

// design.md "Inspecting a union": each field binding names its field of the
// payload in the subject's storage when the subject is a place, and reads a
// copy otherwise.
@(private = "file")
eval_case_fields :: proc(ev: ^Evaluator, s: ^Stmt_Switch, entry: Switch_Case, subject: Eval_Value, place: ^Eval_Value) -> Eval_Flow {
	frame := current_frame(ev)
	payload := place != nil && len(place.elements) > 0 ? &place.elements[0] : nil
	record := payload^ if payload != nil else eval_union_payload(subject)
	for field in entry.fields {
		if field.symbol == INVALID_SYMBOL {
			continue
		}
		if record.kind != .Aggregate || field.slot >= len(record.elements) {
			eval_fail(ev, s.span, "L0341", "this payload has no compile-time fields to bind")
			return .Fail
		}
		if payload != nil {
			frame.locals[field.symbol] = &payload.elements[field.slot]
			continue
		}
		bound, copied := copy_value(ev, record.elements[field.slot])
		if !copied || !eval_bind_local(ev, frame, field.symbol, bound) {
			return .Fail
		}
	}
	return eval_stmts(ev, entry.stmts, true)
}

@(private = "file")
eval_case_matches :: proc(ev: ^Evaluator, subject: Eval_Value, value: Expr) -> (out: bool, success: bool) {
	matched, compared: bool
	if range, is_range := value.(^Expr_Range); is_range {
		lo := eval_expr(ev, range.lo) or_return
		hi := eval_expr(ev, range.hi) or_return
		matched, compared = eval_in_range(ev, subject, lo, hi, range.op == .Range_Incl)
	} else {
		other := eval_expr(ev, value) or_return
		matched, compared = eval_compare(ev, .Eq_Eq, subject, other)
	}
	if !compared {
		return false, eval_fail(ev, expr_span(value), "L0341", "this case has no compile-time meaning")
	}
	return matched, true
}

@(private = "file")
eval_return :: proc(ev: ^Evaluator, s: ^Stmt_Return) -> Eval_Flow {
	frame := current_frame(ev)
	if s.value == nil {
		return .Return
	}
	computed: Eval_Value
	if s.value.is_inout {
		place, place_ok := eval_place(ev, s.value.expr)
		if !place_ok { return .Fail }
		frame.result_place = place
		computed = place^
	} else {
		value, ok := eval_expr(ev, s.value.expr)
		if !ok { return .Fail }
		computed = value
	}
	copied, copied_ok := copy_value(ev, computed)
	if !copied_ok { return .Fail }
	frame.result = copied
	return .Return
}
