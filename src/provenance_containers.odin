// What a container operation stores, and the provenance of text operations
// (design.md "Values that contain borrows", "string type conversions").
package lokec

// Stored key/value borrows become the container's, checked like an indexed
// assignment. A fallible write joins, since its failure edge changes nothing.
@(private)
prov_container_content :: proc(graph: ^Flow_Graph, v: ^Expr_Call, op: Container_Op, actuals: [][]int) {
	effects := CONTAINER_OP_EFFECTS[op]
	if effects & {.Stores_Content, .Empties, .Permutes} == {} {
		return
	}
	if len(v.bound) == 0 || v.bound[0] == nil {
		return
	}
	c := graph.k.c
	receiver := v.bound[0]
	receiver_type := prov_type(graph, receiver)
	info := underlying_info(c, receiver_type)
	if info == nil {
		return
	}
	if .Permutes in effects {
		// A dynamic array's facts already stand for any element (`prov_region_path`).
		if type_is_carrier(c, receiver_type) && prov_type_has_region(c, info.element) {
			prov_store_permuted_region(graph, prov_input_value(graph, receiver))
		}
		return
	}
	// The first argument the operation stores, or 0 when it stores none. A map
	// insert stores its key there and its value after it.
	first := 0
	#partial switch op {
	case .Append, .Map_Try_Insert, .Map_Find_Or_Insert:
		first = 1
	case .Insert:
		first = 2
	}
	map_op := .Stores_Key in effects
	into := prov_input_value(graph, receiver)
	if op == .Append && v.is_variadic {
		// A spread's elements are copied in, keeping the regions they are in; a
		// lone one is forwarded as its slice, with no pack.
		spreads := type_is_managed(c, info.element)
		add_spread :: proc(graph: ^Flow_Graph, into, value: Value_Id, spreads: bool) {
			if spreads {
				prov_store_copied_region(graph, into, value, {proj_wild()}, {proj_wild()})
			}
			prov_note_inserted_alias(graph, into, value, {proj_wild()}, spread = true)
		}
		if v.variadic_forwards {
			add_spread(graph, into, prov_input_value(graph, v.bound[v.variadic_slot]), spreads)
		}
		for operand in v.variadic_pack {
			value := prov_input_value(graph, operand.value)
			if operand.spread {
				add_spread(graph, into, value, spreads)
			} else {
				prov_store_inserted(graph, into, operand.value, {proj_wild()})
			}
		}
	} else if first > 0 {
		for argument, index in v.bound[min(first, len(v.bound)):] {
			// A map's key is stored first, and then its value.
			entry := []Proj_Step{proj_wild(), proj_field(index == 0 ? PROJ_MAP_KEY : PROJ_MAP_VALUE)}
			prov_store_inserted(graph, into, argument, entry if map_op else entry[:1], is_key = map_op && index == 0)
		}
	}
	if .Empties in effects {
		if root, path, ok := prov_place_of(graph, receiver); ok {
			if content := prov_content_at(graph, root, path); len(content) > 0 {
				prov_define_content(graph, content, nil, v.span, path, receiver_type)
			}
		}
		return
	}
	// What the operation keeps, and where in the entry or element it lands.
	Contained :: struct {
		actual: []int,
		type:   Type_Id,
		step:   Proj_Step,
	}
	parts: [2]Contained
	count := 0
	add :: proc(parts: ^[2]Contained, count: ^int, actuals: [][]int, index: int, type: Type_Id, step: Proj_Step) {
		if index < len(actuals) {
			parts[count^] = Contained{actuals[index], type, step}
			count^ += 1
		}
	}
	if map_op {
		add(&parts, &count, actuals, first, info.key, proj_field(PROJ_MAP_KEY))
		add(&parts, &count, actuals, first + 1, info.element, proj_field(PROJ_MAP_VALUE))
	} else if first > 0 {
		add(&parts, &count, actuals, first, info.element, proj_wild())
		if op == .Append && count > 0 && type_carries_borrow(c, info.element).any {
			parts[0].actual = prov_appended_elements(graph, v, first, parts[0].actual, info.element)
		}
	}
	stored: []int
	for part in parts[:count] {
		if type_carries_borrow(c, part.type).any {
			stored = prov_join(graph, stored, part.actual)
		}
	}
	if len(stored) == 0 {
		return
	}
	root, path, ok := prov_place_of(graph, receiver)
	if !ok {
		through, _, reached := prov_read_through_carrier(graph, receiver, store = true)
		if !reached {
			// In an `inout` result, as `items(inout array).append(x)`, walked as
			// the receiver.
			through, _, _ = prov_inout_result_store(graph, receiver, walk = false)
		}
		prov_retain_into(graph, through, stored, v.span)
		for part in parts[:count] {
			prov_publish_contained(graph, through, part.actual, part.type, v.span)
		}
		return
	}
	prov_retain_root(graph, root, stored, v.span)
	// One keyed entry, whose key and value replace what they held; any element.
	base := map_op ? prov_extend(graph, path, prov_map_call_step(graph, v)) : path
	for part in parts[:count] {
		if len(part.actual) == 0 { continue }
		written := prov_extend(graph, base, part.step)
		if content := prov_content_at(graph, root, written); len(content) > 0 {
			prov_define_content(graph, content, part.actual, v.span, written, part.type, map_op)
		}
	}
}

// The regions and targets of `argument`, stored at `at` in `into`: moved in, or copied
// in where it is a borrowed place. A map copies any key.
@(private = "file")
prov_store_inserted :: proc(graph: ^Flow_Graph, into: Value_Id, argument: Expr, at: []Proj_Step, is_key := false) {
	value := prov_input_value(graph, argument)
	if is_key || type_is_managed(graph.k.c, prov_type(graph, argument)) && expression_is_borrowed_place(argument) {
		prov_store_copied_region(graph, into, value, at)
	} else {
		prov_store_region(graph, into, value, element = true)
	}
	prov_note_inserted_alias(graph, into, value, at)
}

// What the elements that `append` copies in hold, of an argument whose loans are `actual`:
// a spread lends a slice, and it is what the slice's elements hold that is copied.
@(private = "file")
prov_appended_elements :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int, actual: []int, element: Type_Id) -> []int {
	elements, spreads := actual, []int{}
	if operands, split := graph.pack_operands[v]; split {
		elements, spreads = operands.elements, operands.spreads
	} else if !call_packs(v, index) {
		elements, spreads = nil, actual
	}
	if len(spreads) == 0 {
		return elements
	}
	return prov_join(graph, elements, prov_load_content(graph, spreads, nil, element, v.span))
}

// design.md "Weakening and reborrows": a container operation on a receiver behind a
// carrier stores through it, as `d^.append(x)` stores `x` in an element of what `d`
// points to, which reads back as what it holds (`prov_use_stored`, `prov_link_landed`).
@(private = "file")
prov_publish_contained :: proc(graph: ^Flow_Graph, through, sources: []int, type: Type_Id, span: Span) {
	if len(through) == 0 || len(sources) == 0 || !type_carries_borrow(graph.k.c, type).any {
		return
	}
	prov_use_stored(graph, sources, type, span)
	graph.has_linked_store = true
	prov_emit(graph, Prov_Event {
		kind = .Publish, span = span, sources = sources, into = through,
		linked = prov_store_linked(graph.k.c, type), carried = type, links_copies = true,
	})
}

// design.md "string type conversions": a text operation either borrows its
// operand or returns a fresh owner with no loans. The checker binds its one
// operand: the text, or the bytes or runes a conversion reads.
@(private)
prov_text_call :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> []int {
	if len(v.bound) != 1 || v.bound[0] == nil {
		return nil
	}
	operand := v.bound[0]
	borrows := text_result_borrows(graph, v)
	// An owning `string` lends its own storage, as it does read as a view
	// (`prov_owner_view`).
	lends := borrows && !type_is_carrier(graph.k.c, prov_type(graph, operand)) && !is_const_expr(operand)
	source := lends ? prov_borrow_place(graph, operand, false, v.span, "view") : walk_flow_expr(graph, operand)
	if text_reads_bytes(v) {
		prov_reach(graph, source, v.span)
	}
	return borrows ? source : nil
}

// Whether a text operation reads the bytes its operand views. `byte_len` reads
// only the header, and `bytes`, `runes`, and `rune_offsets` only derive views,
// whose later reads, returns, and stores are recorded where they happen.
@(private = "file")
text_reads_bytes :: proc(v: ^Expr_Call) -> bool {
	if operation, is_text := v.operation.(Call_Text); is_text {
		#partial switch operation.op {
		case .Byte_Len, .Bytes, .Runes, .Rune_Offsets:
			return false
		}
	}
	return true
}

// Whether a built-in text operation copies its operand into new storage from
// the default provider, where the others borrow it: `text.copy()` (design.md
// "Allocator regions and region provenance"), `text.to_runes()`, and the
// copying conversions (design.md "string type conversions"). Each is one the
// emitter gives `emit_default_allocator`.
text_call_copies :: proc(v: ^Expr_Call) -> bool {
	#partial switch operation in v.operation {
	case Call_Text:
		return operation.op == .Copy || operation.op == .To_Runes
	case Call_Text_Conversion:
		return operation.op == .String_From_Bytes || operation.op == .String_From_C_View || operation.op == .String_From_Runes
	}
	return false
}

@(private = "file")
text_result_borrows :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> bool {
	return !text_call_copies(v) && prov_type_or_wrapped(graph.k.c, prov_type(graph, v), type_is_carrier)
}
