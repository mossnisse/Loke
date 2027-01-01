// Erased views, compiler-owned two-word structs:
//
//   dyn Interface  { ptr data, ptr witness }
//   dyn proc(...)  { ptr data, ptr code }
//
// A `dyn proc` view is `dyn Callable(...)`, whose one slot is held
// directly: its second word is the code to call, not a table of slots.
//
// A witness is one private global per `(Interface, Concrete, arguments)`. Its
// slots come from inherent members plus extensions in the slot's declaring
// package, so one key means one behavior everywhere.
package lokec

import "core:fmt"
import "core:slice"
import "core:strings"

DYN_DATA :: 0
DYN_WITNESS :: 1

// design.md "Variadic parameters": the element of a `..dyn I` pack, which views
// each value written at the call. A `dyn mut I` pack and a `dyn proc` pack take
// views as they are.
@(private = "file")
variadic_view_element :: proc(c: ^Compiler, element: Type_Id) -> bool {
	info := underlying_info(c, element)
	return info != nil && info.kind == .Dyn && !info.mutable && !dyn_is_callable(c, info)
}

// Whether a value of type `from` written into a `..dyn I` pack is viewed. A
// value already assignable to the element, such as a `dyn I`, a `dyn mut I`, or
// a view of a composing interface, is passed as it is.
variadic_view_accepts :: proc(c: ^Compiler, from, element: Type_Id) -> bool {
	if !variadic_view_element(c, element) || from == INVALID_TYPE || assignable(c, from, element) {
		return false
	}
	if type_is_untyped(c, from) {
		return from != TYPE_UNTYPED_NIL // through its default type
	}
	// design.md "Zero values": a `type` or descriptor exists only while
	// compiling, so there is nothing at run time for a view to point at.
	return type_is_supported(c, from) && compile_time_only_component(c, from) == INVALID_TYPE &&
	       !type_is_capture_record(c, from)
}

// Whether `concrete` satisfies the interface a `..dyn I` pack views through,
// reporting nothing, as ranking an overload must.
variadic_view_satisfied :: proc(k: ^Checker, concrete, element: Type_Id, span: Span) -> bool {
	return satisfied_view_interface(k, concrete, element, span, report = false) != nil
}

// The interface the `dyn` type `view` erases, when `concrete` satisfies it.
@(private = "file")
satisfied_view_interface :: proc(k: ^Checker, concrete, view: Type_Id, span: Span, report: bool) -> ^Interface_Info {
	dyn := underlying_info(k.c, view)
	info := interface_info_for(k, dyn.dyn_interface)
	if info == nil || !interface_satisfied(k, info, interface_application(k.c, info, concrete, dyn.dyn_args), span, report = report) {
		return nil
	}
	return info
}

// A value, or a pointer to one, where a `dyn` view of it is wanted.
note_dyn_pointer :: proc(k: ^Checker, e: Expr, found, target: Type_Id) {
	if !type_is_dyn(k.c, target) || dyn_proc_signature(k.c, target) != INVALID_TYPE || type_is_dyn(k.c, found) {
		return
	}
	base, writes := expr_base(e), dyn_is_mutable(k.c, target)
	concrete, sign := found, writes ? "&mut " : "&"
	if info := underlying_info(k.c, found); info != nil && info.kind == .Pointer {
		if writes && !info.mutable {
			return
		}
		concrete, sign = info.element, ""
	} else if !base.addressable || writes && !base.assignable {
		return
	}
	if satisfied_view_interface(k, concrete, target, expr_span(e), report = false) != nil {
		opening := fmt.tprintf("(%s)(%s", type_name(k.c, target), sign)
		add_notef(k.c, NO_SPAN, "a view is made from a pointer to the value: `%s%s)`", opening, source_excerpt(k.c, e))
	}
}

// The witness by which `concrete` is viewed as the `dyn` type `view`, or nil once
// it has reported why there is none.
@(private = "file")
dyn_view_witness :: proc(k: ^Checker, concrete, view: Type_Id, span: Span) -> ^Witness {
	info := satisfied_view_interface(k, concrete, view, span, report = true)
	if info == nil {
		return nil
	}
	witness := request_witness(k, info, concrete, underlying_info(k.c, view).dyn_args, span)
	for slot in witness.slots {
		if slot.target == INVALID_SYMBOL {
			errorf(
				k.c, span, "L0464",
				"`%s` supplies no coherent `%s` for `%s`",
				type_name(k.c, concrete), identifier_text(k.c, slot.name), type_name(k.c, view),
			)
			return nil
		}
	}
	return witness
}

// One element of a pack. A `..^T` pack lends it (`pass_lent_element`), and a
// `..dyn I` pack views it where it is, or in a temporary that lives through the
// call, with the witness of its type; any other takes it as an argument.
pass_variadic_element :: proc(k: ^Checker, e: Expr, element: Type_Id, prechecked: bool) -> (Expr, bool) {
	if pointee, lends := variadic_lent_pointee(k.c, element); lends {
		return pass_lent_element(k, e, element, pointee, prechecked)
	}
	if !variadic_view_element(k.c, element) {
		return pass_argument(k, e, element, prechecked)
	}
	base := checked_pack_element(k, e, element, prechecked)
	if base == nil {
		return e, false
	}
	if !variadic_view_accepts(k.c, base.type, element) {
		if offender := compile_time_only_component(k.c, base.type); offender != INVALID_TYPE {
			report_compile_time_only(k, offender, base.span)
			return e, false
		}
		// design.md "Borrowed callable views": a capture literal is held only by
		// a `dyn proc` view.
		if type_is_capture_record(k.c, base.type) {
			errorf(
				k.c, base.span, "L0310",
				"`%s` is a capture literal, which only a `dyn proc` view holds, so no `%s` can view it",
				type_name(k.c, base.type), type_name(k.c, element),
			)
			return e, false
		}
		return e, materialize_argument(k, e, element)
	}
	if type_is_untyped(k.c, base.type) && !materialize(k, e, default_type(k.c, base.type)) {
		return e, false
	}
	concrete := base.type
	// standard-library.md "Printed forms": a `format` that cannot serve printing
	// is reported once, at its declaration (L0572), not at each print.
	if !(dyn_views_printing(k.c, element) && misdeclared_format(k.c, concrete) != nil) &&
	   dyn_view_witness(k, concrete, element, base.span) == nil {
		return e, false
	}
	base.erased_from = concrete
	base.type = element
	return e, true
}

// `dyn Interface(args...)`, whose arguments omit the erased subject.
@(private = "file")
dyn_type :: proc(
	k: ^Checker,
	info: ^Interface_Info,
	args: []Generic_Arg,
	span: Span,
	mutable: bool,
) -> Type_Id {
	if !dyn_compatible(k, info) {
		errorf(
			k.c,
			span,
			"L0463",
			"`%s` is not dyn-compatible: %s",
			identifier_text(k.c, symbol_of(k.c, info.symbol).name),
			info.dyn_reason,
		)
		return INVALID_TYPE
	}
	key := dyn_key(k.c, info.symbol, args, mutable)
	if existing, found := k.c.dyn_types[key]; found {
		return existing
	}
	if failure, holds := interface_predicates_check(k, info, interface_application(k.c, info, TYPE_RAWPTR, args)); !holds {
		errorf(
			k.c,
			span,
			"L0463",
			"`%s` does not satisfy its interface `where` clause",
			dyn_display_name(k.c, info, args, mutable),
		)
		add_notef(k.c, failure.span, "this predicate does not hold: %s", failure.reason)
		return INVALID_TYPE
	}
	read_only := INVALID_TYPE
	if mutable {
		read_only = dyn_type(k, info, args, span, false)
		if read_only == INVALID_TYPE {
			return INVALID_TYPE
		}
		// A slot of the interface that names this type has just made it.
		if existing, found := k.c.dyn_types[key]; found {
			return existing
		}
	}
	// A slot may name another application of its interface, and that one a further
	// one. Past the limit, what is still being formed unwinds without retrying.
	if k.c.dyn_depth > 0 && k.c.instantiation_limit_hit {
		return INVALID_TYPE
	}
	if k.c.dyn_depth >= MAX_INSTANTIATION_DEPTH {
		mark := len(k.c.diagnostics)
		// Held, since the slot that led here rolls back what its signature reports.
		defer hold_diagnostics(k.c, mark)
		report_instantiation_limit(
			k, span, "forming `%s` exceeds the compiler's limit of %d `dyn` types whose slots name one another",
			short_instantiation_name(k.c, dyn_display_name(k.c, info, args, mutable)), MAX_INSTANTIATION_DEPTH,
		)
		return INVALID_TYPE
	}
	k.c.dyn_depth += 1
	defer k.c.dyn_depth -= 1
	name := intern_identifier(k.c, dyn_display_name(k.c, info, args, mutable))
	type := new_type(k.c, Type_Info {
		kind          = .Dyn,
		name          = name,
		mutable       = mutable,
		dyn_interface = info.symbol,
		dyn_args      = args,
		dyn_read_only = read_only,
	})
	stored := type_of(k.c, type)
	stored.fields = owned_fields(k.c, {DYN_DATA = {"data", TYPE_RAWPTR, false}, DYN_WITNESS = {"witness", TYPE_RAWPTR, false}})
	stored.backend_label = fmt.aprintf("dyn.%s", identifier_text(k.c, name), allocator = k.c.semantic_allocator)
	key = strings.clone(key, k.c.semantic_allocator)
	k.c.dyn_types[key] = type
	if failure, installed := install_dyn_forwarding_slots(k, info, args, type); !installed {
		// Forgotten, so that a later request reports it again.
		delete_key(&k.c.dyn_types, key)
		if !k.c.instantiation_limit_hit {
			errorf(k.c, span, "L0463", "`%s` cannot be formed: %s", type_name(k.c, type), failure.reason)
			add_notef(k.c, failure.span, "this is the requirement")
		}
		return INVALID_TYPE
	}
	return type
}

// design.md "Borrowed dynamic interface values": `dyn I` satisfies `I` through
// forwarding methods that call through the view's own witness. The requirement
// that does not resolve for these arguments, if one does not.
@(private = "file")
install_dyn_forwarding_slots :: proc(
	k: ^Checker, info: ^Interface_Info, args: []Generic_Arg, dyn: Type_Id,
) -> (failure: Requirement_Failure, ok: bool) {
	if signature := dyn_proc_signature(k.c, dyn); signature != INVALID_TYPE {
		install_dyn_call_slot(k, dyn, signature)
		return {}, true
	}
	flattened := make([dynamic]Interface_Slot, 0, 4, context.temp_allocator)
	bases := make([dynamic]Interface_Application, 0, 2, k.c.semantic_allocator)
	if unresolved := interface_slots(k, info, interface_application(k.c, info, dyn, args), &flattened, &bases); unresolved != NO_SPAN {
		return Requirement_Failure{unresolved, "the arguments of an interface it composes do not resolve"}, false
	}
	k.c.dyn_bases[dyn] = bases[:]

	dyn_mutable := dyn_is_mutable(k.c, dyn)
	k.c.dyn_slots[dyn] = slice.clone(flattened[:], k.c.semantic_allocator)
	members := make([]Symbol_Id, len(flattened), k.c.semantic_allocator)
	type_of(k.c, dyn).members = members
	for entry, index in flattened {
		// The slot's own type, so a call through the view is checked as the slot
		// states: its parameters' modes, reset effects, escape levels, and thread
		// checks.
		proc_type, problem := slot_signature_for(k, entry, dyn)
		if proc_type == INVALID_TYPE {
			return Requirement_Failure{entry.span, reasonf(
				k, "slot `%s` has no signature here%s%s",
				identifier_text(k.c, entry.name), problem == "" ? "" : ": ", problem,
			)}, false
		}
		// A read-only view leaves a hole for an `inout` slot, so calling it is a
		// capability error (L0643) rather than a missing member.
		if !dyn_mutable && slot_mutates_receiver(entry) {
			continue
		}
		slot := type_of(k.c, proc_type)
		params := slot.parameters
		// The slot's parameter names, so `(dyn I).slot(view, name = ...)` binds
		// named arguments as `check_dyn_slot_call` does.
		param_symbols := make([]Symbol_Id, len(params), k.c.semantic_allocator)
		for written, position in slot_parameter_names(k, entry) {
			if written != INVALID_IDENTIFIER && position < len(params) {
				param_symbols[position] = new_parameter(k.c, written, params[position], param_mode_at(slot, position))
			}
		}
		id := new_symbol(k.c, Symbol {
			name           = entry.name,
			span           = entry.span,
			kind           = .Proc,
			public         = true,
			owner_type     = dyn,
			params         = params,
			result         = slot.result,
			result_inout   = slot.result_inout,
			param_symbols  = param_symbols,
			param_defaults = make([]Expr, len(params), k.c.semantic_allocator),
			proc_type      = proc_type,
			synth          = .Dyn_Forward,
			has_receiver   = true,
			receiver       = param_mode_at(slot, 0),
			index          = u32(index),
		})
		// A later slot's signature may ask for a member, as one of `Holder(dyn I)` may.
		set_table_member(k.c, members, index, id)
		enroll_synth(k.c, id)
	}
	return {}, true
}

// Whether a slot's receiver is `self: inout`. The `inout` of a split
// `proc(self, canvas: inout Canvas)` belongs to `canvas`.
@(private = "file")
slot_mutates_receiver :: proc(entry: Interface_Slot) -> bool {
	first := entry.type.params[0]
	return first.mode == .Inout && !parameter_splits_receiver(first, 0)
}

// design.md "Borrowed callable views": a `dyn proc` view's one member is the
// `call` its signature describes. It keeps the signature's escape levels and
// reset effects, so a call through the view is checked as a call of the
// signature. A procedure the view holds is called through an adapter of the
// same shape.
@(private = "file")
install_dyn_call_slot :: proc(k: ^Checker, dyn, signature: Type_Id) {
	wanted := underlying_info(k.c, signature)
	count := len(wanted.parameters) + 1
	params := make([]Type_Id, count, k.c.semantic_allocator)
	modes := make([]Param_Mode, count, k.c.semantic_allocator)
	resets := make([]bool, count, k.c.semantic_allocator)
	escapes := make([]Escape_Level, count, k.c.semantic_allocator)
	thread_checks := make([]Thread_Check, count, k.c.semantic_allocator)
	params[0], modes[0], escapes[0] = dyn, .Value, .Result
	for parameter, index in wanted.parameters {
		params[index + 1] = parameter
		modes[index + 1] = proc_parameter_mode(k.c, signature, index)
		resets[index + 1] = proc_param_resets(k.c, signature, index)
		escapes[index + 1] = proc_param_escape(k.c, signature, index)
		thread_checks[index + 1] = proc_param_thread_check(wanted, index)
	}
	proc_type := intern_proc_type(
		k.c, params, modes, wanted.result, wanted.result_inout, "",
		param_resets = resets, param_escapes = escapes,
		proc_contract = receiver_contract(k.c, wanted.proc_contract),
		param_thread_checks = thread_checks,
	)
	member := new_symbol(k.c, Symbol {
		name           = intern_identifier(k.c, "call"),
		span           = NO_SPAN,
		kind           = .Proc,
		public         = true,
		owner_type     = dyn,
		params         = params,
		result         = wanted.result,
		result_inout   = wanted.result_inout,
		param_symbols  = make([]Symbol_Id, count, k.c.semantic_allocator),
		param_defaults = make([]Expr, count, k.c.semantic_allocator),
		proc_type      = proc_type,
		synth          = .Dyn_Forward,
		has_receiver   = true,
		receiver       = .Value,
	})
	enroll_synth(k.c, member)
	adapter_params := make([]Type_Id, count, k.c.semantic_allocator)
	copy(adapter_params, params)
	adapter_params[0] = TYPE_RAWPTR
	k.c.dyn_proc_adapters[dyn] = new_symbol(k.c, Symbol {
		name           = intern_identifier(k.c, "call$procedure"),
		span           = NO_SPAN,
		kind           = .Proc,
		owner_type     = dyn,
		params         = adapter_params,
		result         = wanted.result,
		result_inout   = wanted.result_inout,
		param_symbols  = make([]Symbol_Id, count, k.c.semantic_allocator),
		param_defaults = make([]Expr, count, k.c.semantic_allocator),
		proc_type      = intern_proc_type(k.c, adapter_params, modes, wanted.result, wanted.result_inout, ""),
		synth          = .Dyn_Proc_Adapter,
	})
	members := make([]Symbol_Id, 1, k.c.semantic_allocator)
	members[0] = member
	type_of(k.c, dyn).members = members
}

// design.md "Borrowed callable views": `dyn Callable(Signature)`,
// spelled `dyn proc(...)`.
@(private = "file")
dyn_is_callable :: proc(c: ^Compiler, info: ^Type_Info) -> bool {
	return info != nil && info.kind == .Dyn && len(info.dyn_args) == 1 && info.dyn_args[0].is_type &&
	       symbol_is_callable(c, info.dyn_interface)
}

// The signature a `dyn proc` view calls, or INVALID_TYPE for any other type.
dyn_proc_signature :: proc(c: ^Compiler, type: Type_Id) -> Type_Id {
	info := underlying_info(c, type)
	return dyn_is_callable(c, info) ? info.dyn_args[0].type : INVALID_TYPE
}

// design.md "Borrowed callable views": what converts to a `dyn proc` view
// without being written: a procedure that converts to its signature, and a
// capture literal whose `call` meets it. A named callable record converts only
// where it is written, as any `dyn` view does.
dyn_proc_accepts :: proc(c: ^Compiler, from, signature: Type_Id) -> bool {
	if underlying_kind(c, from) == .Proc {
		// A value of a distinct procedure type is viewed as what it wraps.
		return assignable(c, type_underlying(c, from), signature)
	}
	method, is_capture := c.capture_records[from]
	return is_capture && call_method_matches(c, symbol_of(c, method.symbol), from, signature)
}

// The signature a value converting implicitly to a `dyn proc` view calls with:
// a procedure's own type, or a capture literal's `call` without its receiver.
// INVALID_TYPE for anything else.
dyn_proc_source_signature :: proc(c: ^Compiler, from: Type_Id) -> Type_Id {
	if underlying_kind(c, from) == .Proc {
		return type_underlying(c, from)
	}
	method, is_capture := c.capture_records[from]
	sym := is_capture ? symbol_of(c, method.symbol) : nil
	info := sym == nil ? nil : type_of(c, sym.proc_type)
	if info == nil || len(info.parameters) == 0 {
		return INVALID_TYPE
	}
	return intern_proc_type(
		c, info.parameters[1:], info.param_modes[1:], info.result, info.result_inout, "",
		param_resets = after_first(info.param_resets),
		param_escapes = after_first(info.param_escapes),
		param_thread_checks = after_first(info.param_thread_checks),
	)
}

@(private = "file")
after_first :: proc(s: $T/[]$E) -> T {
	return len(s) > 1 ? s[1:] : nil
}

// Records what emission needs to build the view: the adapter for a procedure,
// or the capture literal's witness.
request_dyn_proc_view :: proc(k: ^Checker, from, view: Type_Id, span: Span) {
	if underlying_kind(k.c, from) == .Proc {
		enroll_synth(k.c, k.c.dyn_proc_adapters[carrier_abi_type(k.c, view)])
		return
	}
	dyn := underlying_info(k.c, view)
	if info := interface_info_for(k, dyn.dyn_interface); info != nil {
		request_witness(k, info, from, dyn.dyn_args, span)
	}
}

// The witness already requested for one key.
lookup_witness :: proc(c: ^Compiler, interface_symbol: Symbol_Id, concrete: Type_Id, args: []Generic_Arg) -> ^Witness {
	return c.witnesses[witness_key(c, interface_symbol, concrete, args)]
}

@(private = "file")
write_arg_keys :: proc(c: ^Compiler, b: ^strings.Builder, args: []Generic_Arg) {
	for arg in args {
		strings.write_string(b, "|")
		write_generic_arg_key(c, b, arg)
	}
}

// A key for lookup, which the caller clones to keep.
@(private = "file")
dyn_key :: proc(c: ^Compiler, interface_symbol: Symbol_Id, args: []Generic_Arg, mutable: bool) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%d%s", u32(interface_symbol), mutable ? "m" : "")
	write_arg_keys(c, &b, args)
	return strings.to_string(b)
}

@(private = "file")
dyn_display_name :: proc(c: ^Compiler, info: ^Interface_Info, args: []Generic_Arg, mutable: bool) -> string {
	prefix := mutable ? "dyn mut " : "dyn "
	if interface_is_callable(c, info) && len(args) == 1 && args[0].is_type {
		return concat(c, prefix, type_name(c, args[0].type))
	}
	return concat(c, prefix, interface_application_text(c, info, args))
}

type_is_dyn :: proc(c: ^Compiler, id: Type_Id) -> bool {
	return underlying_kind(c, id) == .Dyn
}

@(private = "file")
dyn_is_mutable :: proc(c: ^Compiler, id: Type_Id) -> bool {
	info := underlying_info(c, id)
	return info != nil && info.kind == .Dyn && info.mutable
}

// The same interface and arguments, whatever the capability.
dyn_same_application :: proc(c: ^Compiler, a, b: ^Type_Info) -> bool {
	return a.dyn_interface == b.dyn_interface && generic_args_equal(c, a.dyn_args, b.dyn_args)
}

// design.md "Globals while tasks run": the concrete types the program converts
// to `view`'s interface application, under either capability. A procedure a
// callable view holds directly has no witness, and reaches nothing.
view_witness_types :: proc(c: ^Compiler, view: ^Type_Info) -> []Type_Id {
	out := make([dynamic]Type_Id, 0, 4, context.temp_allocator)
	same_interface := c.interface_witnesses[view.dyn_interface]
	for witness in same_interface {
		if generic_args_equal(c, witness.args, view.dyn_args) {
			append(&out, witness.concrete)
		}
	}
	return out[:]
}

// The composed base interface of the `dyn` type `from` that `to` views, by its
// index in `dyn_bases`; -1 when `from` composes none or `to` asks for a
// capability it lacks. design.md "Implicit type conversions": `dyn Derived`
// converts to `dyn Base`. Nominal, as `carrier_weakens_to` is.
dyn_base_index :: proc(c: ^Compiler, from, to: Type_Id) -> int {
	derived, base := type_of(c, from), type_of(c, to)
	if derived == nil || base == nil || derived.kind != .Dyn || base.kind != .Dyn || base.mutable && !derived.mutable {
		return -1
	}
	for application, index in c.dyn_bases[from] {
		// The first argument is the erased subject.
		if application.interface == base.dyn_interface && generic_args_equal(c, application.args[1:], base.dyn_args) {
			return index
		}
	}
	return -1
}

dyn_converts_to_base :: proc(c: ^Compiler, from, to: Type_Id) -> bool {
	return dyn_base_index(c, from, to) >= 0
}

// Has every witness a `from` view may hold, those requested later included, point
// at its type's witness for the base interface `to` views. A program that never
// converts a view this way keeps its witnesses as small as their slots.
request_dyn_base :: proc(k: ^Checker, from, to: Type_Id) {
	view := carrier_abi_type(k.c, from)
	base := dyn_base_index(k.c, from, to)
	if !committing(k.c) || slice.contains(k.c.dyn_bases_used[view][:], base) {
		return
	}
	append_to_list(&k.c.dyn_bases_used, view, base, k.c.semantic_allocator)
	info := type_of(k.c, view)
	// By index, since a base's own request may be of this interface and grow the list.
	for index := 0; index < len(k.c.interface_witnesses[info.dyn_interface]); index += 1 {
		witness := k.c.interface_witnesses[info.dyn_interface][index]
		if generic_args_equal(k.c, witness.args, info.dyn_args) {
			request_base_witnesses(k, witness, view)
		}
	}
}

// The witnesses `witness` points at after its slots, in the order of
// `dyn_bases_used[view]`.
@(private = "file")
request_base_witnesses :: proc(k: ^Checker, witness: ^Witness, view: Type_Id) {
	for len(witness.bases) < len(k.c.dyn_bases_used[view]) {
		application := k.c.dyn_bases[view][k.c.dyn_bases_used[view][len(witness.bases)]]
		info := interface_info_for(k, application.interface)
		append(&witness.bases, request_witness(k, info, witness.concrete, application.args[1:], NO_SPAN))
	}
}

// design.md "Dyn compatibility", computed once per declaration.
dyn_compatible :: proc(k: ^Checker, info: ^Interface_Info) -> bool {
	if info.dyn_computed {
		return info.dyn_ok
	}
	info.dyn_computed = true
	info.dyn_reason = "it composes itself"

	// design.md "Borrowed callable views": its one slot, `call`, comes from the
	// signature, and the view holds it directly.
	if interface_is_callable(k.c, info) {
		info.dyn_ok = true
		return true
	}

	if len(info.params) == 0 {
		info.dyn_reason = "it declares no subject parameter"
		return false
	}
	if _, is_type := info.params[0].type_syntax.(^Type_Type); !is_type {
		info.dyn_reason = "its subject parameter does not have type `type`"
		return false
	}
	subject := info.params[0].name
	for parameter, index in info.params {
		if index > 0 && type_syntax_names(parameter.type_syntax, subject) {
			info.dyn_reason = reasonf(k, "parameter `%s` has a type that depends on the erased subject", identifier_text(k.c, parameter.name))
			return false
		}
	}
	for clause in info.node.where_clauses {
		if type_syntax_names(clause, subject) {
			info.dyn_reason = reasonf(k, "the `where` predicate on line %d depends on the erased subject", span_line(k.c, expr_span(clause)))
			return false
		}
	}
	for requirement in info.node.requirements {
		is_compatible := requirement.kind == .Slot ? dyn_slot_is_compatible : dyn_composition_is_compatible
		if reason, ok := is_compatible(k, requirement, subject); !ok {
			info.dyn_reason = reason
			return false
		}
	}
	info.dyn_ok = true
	return true
}

@(private = "file")
reasonf :: proc(k: ^Checker, format: string, args: ..any) -> string {
	return fmt.aprintf(format, ..args, allocator = k.c.semantic_allocator)
}

@(private = "file")
dyn_composition_is_compatible :: proc(k: ^Checker, requirement: Requirement, subject: Identifier_Id) -> (string, bool) {
	composed := composed_interface_of(k, requirement)
	if composed == nil {
		return reasonf(k, "the requirement on line %d is a free expression; every runtime operation must be a named `slot`", span_line(k.c, requirement.span)), false
	}
	name := identifier_text(k.c, symbol_of(k.c, composed.symbol).name)
	call := requirement.expr.(^Expr_Call)
	first: ^Expr_Ident
	has_subject := false
	if len(call.args) > 0 {
		first, has_subject = call.args[0].value.(^Expr_Ident)
	}
	if !has_subject || first.name_id != subject {
		return reasonf(k, "the composed interface `%s` does not use this interface's subject as its first argument", name), false
	}
	for arg, index in call.args {
		if index > 0 && type_syntax_names(arg.value, subject) {
			return reasonf(k, "the composed interface `%s` derives an explicit argument from the erased subject", name), false
		}
	}
	// Its `call` is held by a `dyn proc` view alone, never as one slot of many.
	if interface_is_callable(k.c, composed) {
		return "it composes `Callable`, whose `call` only a `dyn proc` view erases", false
	}
	if !dyn_compatible(k, composed) {
		return reasonf(k, "the composed interface `%s` is not dyn-compatible: %s", name, composed.dyn_reason), false
	}
	return "", true
}

@(private = "file")
span_line :: proc(c: ^Compiler, span: Span) -> int {
	source := span_source(c, span)
	if source == nil {
		return 0
	}
	line, _ := line_col(source, span.lo)
	return line
}

// design.md "Dyn compatibility": the rules on one slot.
@(private = "file")
dyn_slot_is_compatible :: proc(k: ^Checker, requirement: Requirement, subject: Identifier_Id) -> (string, bool) {
	signature, is_proc := requirement.slot_type.(^Type_Proc)
	if !is_proc {
		return "a `slot` requirement needs a procedure type", false
	}
	name := requirement.name.text
	if signature.convention != "" {
		return reasonf(k, "slot `%s` uses a foreign calling convention", name), false
	}
	if len(signature.params) == 0 {
		return reasonf(k, "slot `%s` has no receiver", name), false
	}
	for parameter, position in signature.params {
		if parameter.mode == .Variadic {
			return reasonf(k, "slot `%s` is variadic", name), false
		}
		if parameter.default != nil {
			return reasonf(k, "slot `%s` has a default argument", name), false
		}
		if parameter_is_poly(parameter) || type_syntax_has_poly(parameter.type) {
			return reasonf(k, "slot `%s` is generic", name), false
		}
		// In `proc(self, canvas: inout Canvas)` the type belongs to `canvas`.
		split := parameter_splits_receiver(parameter, position)
		if position == 0 && !split {
			if parameter.mode == .Move {
				return reasonf(k, "slot `%s` consumes its receiver, which a borrowed view cannot supply", name), false
			}
			continue
		}
		if type_syntax_names(parameter.type, subject) {
			return reasonf(k, "slot `%s` mentions the subject outside its receiver, so its size is not erasable", name), false
		}
	}
	if result := signature.result; result != nil && type_syntax_names(result.type, subject) {
		return reasonf(k, "slot `%s` returns the subject, whose size is not known behind the view", name), false
	}
	return "", true
}

// Whether the syntax mentions `name`; no arguments are bound yet.
@(private = "file")
type_syntax_names :: proc(e: Expr, name: Identifier_Id) -> bool {
	name := name
	return type_syntax_any_name(e, &name, proc(data: rawptr, node: Expr) -> bool {
		#partial switch v in node {
		case ^Expr_Ident:
			return v.name_id == (^Identifier_Id)(data)^
		case ^Type_Poly, ^Expr_Selector, ^Type_Distinct:
			return false
		}
		return true // a declared body, conservatively
	}, skip_field_keys = true)
}

// Evidence that one concrete type satisfies one interface application.
Witness :: struct {
	interface_symbol: Symbol_Id,
	concrete:         Type_Id,
	args:             []Generic_Arg,
	// In the flattened order slot calls index by.
	slots:            []Witness_Slot,
	// The same type's witnesses for the base interfaces a view converts to, which
	// the table holds after its slots (`request_dyn_base`).
	bases:            [dynamic]^Witness,
}

Witness_Slot :: struct {
	name:   Identifier_Id,
	target: Symbol_Id,
}

// Materializes, or reuses, the witness for one key.
request_witness :: proc(k: ^Checker, info: ^Interface_Info, concrete: Type_Id, args: []Generic_Arg, span: Span) -> ^Witness {
	key := witness_key(k.c, info.symbol, concrete, args)
	if existing, found := k.c.witnesses[key]; found {
		return existing
	}
	witness := new(Witness, k.c.semantic_allocator)
	witness.interface_symbol = info.symbol
	witness.concrete = concrete
	witness.args = args
	witness.bases = make([dynamic]^Witness, k.c.semantic_allocator)
	if interface_is_callable(k.c, info) {
		witness.slots = callable_witness_slots(k, info, concrete, args, span)
	} else {
		witness.slots = interface_witness_slots(k, info, concrete, args)
	}
	if committing(k.c) {
		k.c.witnesses[strings.clone(key, k.c.semantic_allocator)] = witness
		append(&k.c.witness_order, witness)
		append_to_list(&k.c.interface_witnesses, info.symbol, witness, k.c.semantic_allocator)
		for slot in witness.slots {
			enroll_synth(k.c, slot.target)
			if target := symbol_of(k.c, slot.target); target != nil {
				check_container_value(k, span, target)
			}
		}
		if view, viewed := k.c.dyn_types[dyn_key(k.c, info.symbol, args, false)]; viewed {
			request_base_witnesses(k, witness, view)
		}
	}
	return witness
}

// The target of each flattened slot, in the order slot calls index by.
@(private = "file")
interface_witness_slots :: proc(k: ^Checker, info: ^Interface_Info, concrete: Type_Id, args: []Generic_Arg) -> []Witness_Slot {
	flattened := make([dynamic]Interface_Slot, 0, 4, context.temp_allocator)
	interface_slots(k, info, interface_application(k.c, info, concrete, args), &flattened)
	slots := make([]Witness_Slot, len(flattened), k.c.semantic_allocator)
	for entry, index in flattened {
		slots[index] = Witness_Slot{name = entry.name, target = slot_target(k, entry, concrete)}
	}
	return slots
}

// A callable's one slot is its `call` method, for `Callable(concrete,
// Signature)` with the signature as the one non-subject argument. The method
// behind the view meets the signature's inferred contract.
@(private = "file")
callable_witness_slots :: proc(k: ^Checker, info: ^Interface_Info, concrete: Type_Id, args: []Generic_Arg, span: Span) -> []Witness_Slot {
	target, _ := callable_call_method(k, info, concrete, args[0].type)
	slots := make([]Witness_Slot, 1, k.c.semantic_allocator)
	slots[0] = Witness_Slot{name = intern_identifier(k.c, "call"), target = target}
	if method := symbol_of(k.c, target); method != nil {
		// The view is built before its witness; checked anyway, as a missing one
		// would otherwise crash rather than skip a contract check.
		view := type_of(k.c, k.c.dyn_types[dyn_key(k.c, info.symbol, args, false)])
		if view != nil && len(view.members) > 0 {
			record_call_contract_check(k.c, method.proc_type, symbol_of(k.c, view.members[0]).proc_type, span)
		}
	}
	return slots
}

@(private = "file")
witness_key :: proc(c: ^Compiler, interface_symbol: Symbol_Id, concrete: Type_Id, args: []Generic_Arg) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%d|%d", u32(interface_symbol), u32(concrete))
	write_arg_keys(c, &b, args)
	return strings.to_string(b)
}

// The name each of a slot's parameters is written with, aligned with
// `slot_signature`'s parameters; an unnamed one is INVALID_IDENTIFIER.
@(private = "file")
slot_parameter_names :: proc(k: ^Checker, entry: Interface_Slot) -> []Identifier_Id {
	names := make([dynamic]Identifier_Id, 0, len(entry.type.params), context.temp_allocator)
	for parameter in entry.type.params {
		if len(parameter.names) == 0 {
			append(&names, INVALID_IDENTIFIER)
		}
		for written in parameter.names {
			append(&names, name_identifier(k.c, written.name))
		}
	}
	return names[:]
}

// The slot a `dyn` value's method call selects, and its index in the witness.
@(private = "file")
dyn_slot_index :: proc(k: ^Checker, dyn: Type_Id, name: Identifier_Id) -> (index: int, entry: Interface_Slot, found: bool) {
	slots := k.c.dyn_slots[type_underlying(k.c, dyn)]
	for slot, position in slots {
		if slot.name == name {
			return position, slot, true
		}
	}
	return
}

// `dyn Interface(args...)`. Satisfaction waits for a concrete subject.
resolve_dyn_type :: proc(k: ^Checker, v: ^Type_Dyn) -> Type_Id {
	if signature, is_proc := v.interface_expr.(^Type_Proc); is_proc {
		info := callable_interface(k)
		resolved := resolve_type_syntax(k, signature)
		if info == nil || resolved == INVALID_TYPE {
			return INVALID_TYPE
		}
		return callable_dyn_type(k, info, resolved, v)
	}
	callee, args := application_parts(v.interface_expr)
	info := dyn_interface(k, v, callee)
	if info == nil {
		return INVALID_TYPE
	}
	if !dyn_compatible(k, info) {
		return dyn_type(k, info, nil, v.span, v.mutable)
	}
	if !dyn_arguments_fit(k, v, info, len(args)) {
		return INVALID_TYPE
	}
	bound, ok := interface_arguments_for(k, args, info, dyn_view = true, report = true)
	if !ok {
		return INVALID_TYPE
	}
	if interface_is_callable(k.c, info) {
		return callable_dyn_type(k, info, bound[0].type, v)
	}
	return dyn_type(k, info, bound, v.span, v.mutable)
}

// The interface `dyn` type syntax names by `callee`, or nil, reported.
dyn_interface :: proc(k: ^Checker, v: ^Type_Dyn, callee: Expr) -> ^Interface_Info {
	named := named_callee_symbol(k, callee)
	info := interface_info_for(k, named)
	if info == nil {
		if named != INVALID_SYMBOL || resolve_type_reporting(k, callee) != INVALID_TYPE {
			errorf(k.c, expr_span(v.interface_expr), "L0463", "`dyn` needs an interface, and `%s` is not one", source_excerpt(k.c, callee))
		}
		return nil
	}
	// For the language server, which reads what each written name was resolved to.
	expr_base(callee).resolution.symbol = named
	return info
}

// Whether `dyn` type syntax writes an argument for each of its interface's
// parameters but the erased subject; reported.
dyn_arguments_fit :: proc(k: ^Checker, v: ^Type_Dyn, info: ^Interface_Info, count: int) -> bool {
	wanted := len(info.params) - 1
	if count == wanted {
		return true
	}
	errorf(
		k.c, v.span, "L0463", "`dyn %s` takes %d argument%s beyond its erased subject, found %d",
		identifier_text(k.c, symbol_of(k.c, info.symbol).name), wanted, wanted == 1 ? "" : "s", count,
	)
	return false
}

// design.md "Borrowed callable views": the view of one signature, which a
// method's plain `self` makes read-only and a slot makes Loke-convention.
@(private = "file")
callable_dyn_type :: proc(k: ^Checker, info: ^Interface_Info, signature: Type_Id, v: ^Type_Dyn) -> Type_Id {
	wanted := underlying_info(k.c, signature)
	if wanted == nil || wanted.kind != .Proc {
		errorf(k.c, v.span, "L0463", "a callable view takes a procedure type, found `%s`", type_name(k.c, signature))
		return INVALID_TYPE
	}
	if v.mutable {
		errorf(k.c, v.span, "L0463", "a callable view is read-only: a `call` takes a plain `self`, so write `dyn %s`", type_name(k.c, signature))
		return INVALID_TYPE
	}
	if wanted.convention != "" || wanted.c_vararg {
		errorf(k.c, v.span, "L0463", "a callable view calls through the Loke convention, so its signature cannot be `%s`", type_name(k.c, signature))
		return INVALID_TYPE
	}
	args := make([]Generic_Arg, 1, k.c.semantic_allocator)
	// A distinct procedure type is called as what it wraps, so its view is the same.
	args[0] = Generic_Arg{is_type = true, type = type_underlying(k.c, signature)}
	return dyn_type(k, info, args, v.span, false)
}

// design.md "Borrowed dynamic interface values": `(dyn I)(&concrete)` checks
// `I(Concrete, args...)` and requests the witness.
check_dyn_conversion :: proc(k: ^Checker, v: ^Expr_Call, target: Type_Id) {
	// design.md "Type conversion": one plain operand, no name or marker.
	if !has_one_plain_argument(v) {
		errorf(k.c, v.span, "L0464", "a `dyn` conversion takes one pointer to the concrete value")
		return
	}
	source := check_single_expr(k, v.args[0].value)
	if source == INVALID_TYPE {
		return
	}
	v.bound = bound_exprs(k, v.args[0].value)
	v.operation = Call_Dyn_Conversion{}
	v.resolution = {}

	pointer := underlying_info(k.c, source)
	is_pointer := pointer != nil && pointer.kind == .Pointer
	callable := dyn_proc_signature(k.c, target) != INVALID_TYPE
	if callable && is_pointer && underlying_kind(k.c, pointer.element) == .Proc {
		errorf(
			k.c, expr_span(v.args[0].value), "L0464",
			"a procedure converts to `%s` by value, so it takes `%s`, not a pointer to one",
			type_name(k.c, target), type_name(k.c, pointer.element),
		)
		return
	}
	// The implicit conversions written out: a procedure or a capture literal to a
	// callable view (design.md "Borrowed callable views"), and a view to its
	// read-only capability or a composed base interface ("Borrowed dynamic
	// interface values").
	if callable && !is_pointer || type_is_dyn(k.c, source) && assignable(k.c, source, target) {
		v.operation = Call_Conversion{}
		if materialize_value_expr(k, v.args[0].value, target, .Convert) {
			v.type = target
		}
		return
	}
	if !is_pointer {
		errorf(
			k.c,
			expr_span(v.args[0].value),
			"L0464",
			"a `dyn` conversion takes a pointer to the value, found `%s`",
			type_name(k.c, source),
		)
		if base := expr_base(v.args[0].value); base.addressable && base.value_category == .Place {
			sign := dyn_is_mutable(k.c, target) ? "&mut " : "&"
			add_notef(k.c, NO_SPAN, "a pointer to it is written `%s%s`", sign, source_excerpt(k.c, v.args[0].value))
		}
		return
	}
	if dyn_is_mutable(k.c, target) && !pointer.mutable {
		errorf(
			k.c,
			expr_span(v.args[0].value),
			"L0642",
			"`%s` needs `^mut Concrete`, found `%s`",
			type_name(k.c, target),
			type_name(k.c, source),
		)
		return
	}
	witness := dyn_view_witness(k, pointer.element, target, v.span)
	if witness == nil {
		return
	}
	v.operation = Call_Dyn_Conversion{witness = witness}
	v.type = target
}

// L0467 for no such slot, L0643 for a mutating slot through `dyn I` (design.md
// "Borrowed dynamic interface values"); a callable view's member is not a slot.
report_missing_dyn_slot :: proc(k: ^Checker, span: Span, dyn: Type_Id, name: string) -> bool {
	if !type_is_dyn(k.c, dyn) || dyn_proc_signature(k.c, dyn) != INVALID_TYPE {
		return false
	}
	_, entry, found := dyn_slot_index(k, dyn, intern_identifier(k.c, name))
	if !found {
		errorf(k.c, span, "L0467", "`%s` has no slot `%s`", type_name(k.c, dyn), name)
		return true
	}
	return report_read_only_slot(k, span, dyn, entry)
}

@(private = "file")
report_read_only_slot :: proc(k: ^Checker, span: Span, dyn: Type_Id, entry: Interface_Slot) -> bool {
	if dyn_is_mutable(k.c, dyn) || !slot_mutates_receiver(entry) {
		return false
	}
	errorf(
		k.c,
		span,
		"L0643",
		"slot `%s` mutates its subject, so it needs `dyn mut %s`",
		identifier_text(k.c, entry.name),
		identifier_text(k.c, symbol_of(k.c, entry.owner).name),
	)
	return true
}

// `view.draw(inout canvas)`: an indirect call through the witness.
check_dyn_slot_call :: proc(k: ^Checker, v: ^Expr_Call, sel: ^Expr_Selector, dyn: Type_Id) -> bool {
	index, entry, found := dyn_slot_index(k, dyn, name_identifier(k.c, sel.name))
	if !found {
		return false
	}
	if report_read_only_slot(k, v.span, dyn, entry) {
		return true
	}
	member_id := underlying_info(k.c, dyn).members[index]
	member := symbol_of(k.c, member_id)
	if member == nil {
		errorf(k.c, v.span, "L0467", "`%s`'s signature does not resolve here", sel.name.text)
		return true
	}
	if !bind_dyn_slot_arguments(k, v, sel, member_id) {
		return true
	}
	v.operation = Call_Dyn_Slot{index = index}
	sel.type = member.proc_type
	set_call_result(v, member.result, member.result_inout)
	return true
}

// The receiver, then the written arguments, positional or named, against the
// slot's forwarding member.
@(private = "file")
bind_dyn_slot_arguments :: proc(k: ^Checker, v: ^Expr_Call, sel: ^Expr_Selector, member_id: Symbol_Id) -> bool {
	member := symbol_of(k.c, member_id)
	count := len(member.params)
	if len(v.args) != count - 1 {
		errorf(
			k.c,
			v.span,
			"L0467",
			"slot `%s` takes %d argument%s, found %d",
			sel.name.text,
			count - 1,
			count - 1 == 1 ? "" : "s",
			len(v.args),
		)
		return false
	}
	bound := make([]Expr, count, k.c.semantic_allocator)
	order := make([dynamic]int, 0, count, context.temp_allocator)
	bound[0] = sel.operand
	append(&order, 0)
	named := false
	for arg, position in v.args {
		slot := position + 1
		if arg.name.text != "" {
			named = true
			slot = named_argument_slot(k, arg, member, bound)
			if slot < 0 {
				return false
			}
		} else if named {
			errorf(k.c, arg.span, "L0372", "a positional argument cannot follow a named one")
			return false
		}
		append(&order, slot)
		if arg.mode == .Spread {
			errorf(k.c, arg.span, "L0371", "`..` needs a variadic parameter to spread into")
			return false
		}
		// design.md "Parameters": the written mode must match the slot's, as in
		// any other call.
		value, passed := bind_written_argument(k, arg, member.params[slot], proc_parameter_mode(k.c, member.proc_type, slot))
		if !passed {
			return false
		}
		bound[slot] = value
	}
	v.bound = bound
	keep_evaluation_order(k.c, v, order[:])
	// design.md "Parameter semantics and ABI lowering": a place passed to a
	// `move` slot spells the transfer, as in any other call.
	require_argument_ownership(k, v, member_id)
	return true
}
