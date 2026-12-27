// Checked call inputs, and what a compiler-known callee and each argument are to a
// call.
package lokec

Prov_Call_Argument :: struct {
	type: Type_Id,
	mode: Param_Mode,
	place: bool,
}

Prov_Call_Input :: struct {
	result_inout: bool,
	writes_facts: bool,
	arguments: []Prov_Call_Argument,
	receiver: Param_Mode,
	has_receiver: bool,
	container: Container_Op,
	// The receiver is loaded at its argument point and lent after all operands.
	capture: Value_Id,
	// The procedure value a call through one evaluates before its arguments;
	// zero for a call to a named procedure or method.
	callee: Value_Id,
}

// What a compiler-known procedure, which has no body to summarize, does with
// the receiver it is given.
Prov_Receiver_Contract :: enum u8 {
	// Nothing of its own: a summary says, or the receiver is borrowed for what the
	// call returns.
	Unwritten,
	// design.md "Borrowing iteration": its result is lent by the view the receiver
	// holds, not by the receiver.
	Lends_Held,
	// It hashes, which only reads, and its plain result keeps nothing.
	Only_Reads,
	// It reads a length or capacity, which is all it reads of the receiver, and its
	// plain result keeps nothing.
	Measures,
	// Its result holds what the receiver holds, never a loan of the receiver.
	Copies,
}

@(private)
prov_receiver_contract :: proc(c: ^Compiler, callee: ^Symbol) -> Prov_Receiver_Contract {
	if callee == nil {
		return .Unwritten
	}
	#partial switch callee.synth {
	case .Slice_Ref_Next:
		return .Lends_Held
	case .Map_Next, .Map_Keys_Next, .Map_Values_Next:
		// As for `Indexed_Next`, a mutable part ends before the iterator advances.
		return .Lends_Held if !type_carries_borrow(c, callee.result).mutable else .Unwritten
	case .Indexed_Next:
		// `indexed()` lends only while it wraps a lending source.
		return .Lends_Held if indexed_next_lends(c, callee) else .Unwritten
	case .Standard_Hash:
		return .Only_Reads
	case .Standard_Len, .Standard_Cap:
		return .Measures
	case .Adapter_Iter, .Iterator_Copy:
		return .Copies
	case .Adapter_View:
		return .Copies if type_of(c, callee.result).adapter_by_value else .Unwritten
	case .Clone, .Try_Clone:
		// design.md "Standard customization procedures": a clone is
		// ownership-recursive, so a generated one's result carries what its receiver
		// carries. A `hook(copy)` taking `self: ^` is the exception, its own or that of
		// anything the receiver owns, since its body could hand a loan of its receiver
		// out.
		for hook in type_copy_hooks(c, callee.owner_type) {
			if param_mode_is_pointer(symbol_param_mode(c, symbol_of(c, hook), 0)) { return .Unwritten }
		}
		return .Copies
	}
	return .Unwritten
}

// design.md "Standard customization procedures": the contract of a generated `clone` or
// `try_clone` that runs no `hook(copy)`, or nil. It copies its receiver part by part, so it
// writes nothing it is given, and its result holds nothing of the allocator.
@(private)
call_plain_clone :: proc(c: ^Compiler, call: ^Expr_Call) -> ^Symbol {
	callee := symbol_of(c, call_contract_declaration(c, call))
	if callee == nil || callee.synth != .Clone && callee.synth != .Try_Clone || len(type_copy_hooks(c, callee.owner_type)) > 0 {
		return nil
	}
	return callee
}

// What an argument is to its call, which decides what it lends (`prov_call_argument`).
Prov_Argument_Kind :: enum u8 {
	// A bound slot no argument was written for.
	Absent,
	// A variadic pack built from separate arguments.
	Pack,
	Moved_Receiver,
	// A call's `inout` result, or a part of one, passed on `inout`.
	Inout_Result,
	Inout_Receiver,
	// An `inout` argument naming a root's place, or one reached through carriers.
	Inout_Place,
	Inout_Through,
	Lookup_Receiver,
	// A slice local of plain data given to what only reads its receiver.
	Only_Read_Slice,
	// A place given to what reads only its length or capacity.
	Measured_Receiver,
	// A value borrowed from the caller.
	Borrowed,
	// A carrier place given to a parameter that can write through nothing it
	// receives (`prov_argument_only_read`).
	Read_Only,
	// Anything else, walked as a value.
	Value,
}

// The first kind that applies, in this order: a receiver's declared mode decides
// before its parameter's, and an `inout` argument that is neither a place nor reached
// through carriers goes on as any other does.
@(private)
prov_argument_kind :: proc(graph: ^Flow_Graph, v: ^Expr_Call, index: int, input: Prov_Call_Input) -> Prov_Argument_Kind {
	c := graph.k.c
	if call_packs(v, index) {
		return .Pack
	}
	argument := v.bound[index]
	if argument == nil {
		return .Absent
	}
	part := input.arguments[index]
	inout := part.mode == .Inout
	if index == 0 && input.receiver == .Move {
		return .Moved_Receiver
	}
	if inout && inout_result_holding(c, argument) != nil {
		return .Inout_Result
	}
	if index == 0 && input.receiver == .Inout {
		return .Inout_Receiver
	}
	if inout {
		place := prov_input_place(graph, argument)
		if _, _, named := prov_root_place(graph, place); named {
			return .Inout_Place
		}
		if _, through := place.base.(Value_Id); through {
			return .Inout_Through
		}
	}
	if index == 0 && input.container == .Map_Lookup_Value {
		return .Lookup_Receiver
	}
	// A receiver answers with its declared mode: a provider handle takes a managed
	// receiver by value. design.md "Parameter semantics and ABI lowering": managed
	// value parameters borrow caller allocations for the call, independently of
	// machine classification.
	is_receiver := index == 0 && input.has_receiver
	if is_receiver && input.receiver == .Borrow {
		// Only the receiver of a compiler-known callee has a contract.
		#partial switch prov_receiver_contract(c, symbol_of(c, v.resolution.chosen_overload)) {
		case .Only_Reads:
			if _, plain := prov_plain_slice_local(graph, argument); plain {
				return .Only_Read_Slice
			}
		case .Measures:
			if prov_reads_as_place(graph, argument) {
				return .Measured_Receiver
			}
		}
		return .Borrowed
	}
	if param_mode_is_pointer(part.mode) || (part.mode == .Value && type_is_managed(c, part.type)) {
		return .Borrowed
	}
	return .Read_Only if prov_argument_only_read(graph, argument, part.type) else .Value
}

// design.md "Evaluation order", "Parameter semantics and ABI lowering",
// standard-library.md "Splitting a mutable slice".
prov_input_call :: proc(graph: ^Flow_Graph, call: ^Expr_Call) -> Prov_Call_Input {
	key := Prov_Call_Key{&call.base, graph.expansion}
	if input, found := graph.input.calls[key]; found { return input }
	prov_writable_input(graph)
	c := graph.k.c
	input: Prov_Call_Input
	if member := symbol_of(c, call.resolution.chosen_overload); member != nil && member.has_receiver {
		input.receiver, input.has_receiver = member.receiver, true
		if member.synth == .Container_Op { input.container = member.container_op }
	}
	// design.md "Borrowed dynamic interface values": a slot is given what the view it is
	// called on views, and never the view itself, so the view is an argument by value, and
	// a read-only one where the slot changes nothing.
	dispatches := prov_dispatches_on_view(c, call)
	if dispatches { input.receiver = .Value }
	info := underlying_info(c, call_proc_type(c, call))
	if info != nil { input.result_inout = info.result_inout }
	if call_through_value(c, call) { input.callee = prov_input_value(graph, call.callee) }
	input.arguments = make([]Prov_Call_Argument, len(call.bound), graph.alloc)
	for argument, index in call.bound {
		part: Prov_Call_Argument
		// Freeze region-carrying operands before replay reads their facts. Scalar
		// computations keep their evaluation slot; their effects stay in source order.
		if argument != nil && prov_type_has_region(c, expr_base(argument).type) {
			_ = prov_input_value(graph, argument)
		}
		if info != nil && index < len(info.parameters) { part.type = info.parameters[index] }
		part.mode = param_mode_at(info, index)
		if index == 0 && dispatches {
			if view := type_of(c, part.type); part.mode != .Inout && view != nil && view.dyn_read_only != INVALID_TYPE { part.type = view.dyn_read_only }
			part.mode = .Value
		}
		part.place = part.mode == .Inout
		if index == 0 && input.has_receiver { part.place = input.receiver == .Inout }
		if part.type != INVALID_TYPE {
			input.writes_facts ||= part.place && prov_type_has_region(c, part.type) ||
			                     carrier_is_mutable(c, part.type) || prov_type_reaches_mutable(c, part.type)
		}
		input.arguments[index] = part
	}
	if .Lends_Receiver in CONTAINER_OP_EFFECTS[input.container] && len(call.bound) > 0 && call.bound[0] != nil {
		input.capture = prov_input_capture(graph, call, call.bound[0])
	}
	graph.input.calls[key] = input
	return input
}
