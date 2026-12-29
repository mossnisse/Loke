// Interfaces and requirement checking.
//
// An application such as `Additive(int)` is a compile-time boolean. Each
// requirement is checked as ordinary code in a scratch checker whose diagnostics
// become the failure reason. Free requirements use the application's lookup
// package; a slot is matched by an inherent method or an extension in the
// package of the interface that declares it.
package lokec

import "core:fmt"
import "core:slice"
import "core:strings"

// A flattened slot, with the interface that declared it and that interface's
// arguments, so its signature resolves in its own package.
Interface_Slot :: struct {
	name:  Identifier_Id,
	span:  Span,
	type:  ^Type_Proc,
	owner: Symbol_Id,
	args:  []Generic_Arg,
}

Interface_Info :: struct {
	symbol:    Symbol_Id,
	node:      ^Type_Interface,
	using location: Generic_Location,
	params:    []Generic_Param_Decl,
	checked:   bool,
	// Computed once per declaration, with the rule that disqualified it.
	dyn_computed: bool,
	dyn_ok:       bool,
	dyn_reason:   string,
}

// ------------------------------------------------------------ registration --

interface_info_for :: proc(k: ^Checker, symbol_id: Symbol_Id) -> ^Interface_Info {
	if symbol_id == INVALID_SYMBOL {
		return nil
	}
	if info, found := k.c.interfaces[symbol_id]; found {
		return info
	}
	sym := symbol_of(k.c, symbol_id)
	if sym == nil || sym.decl == nil || sym.kind != .Type || len(sym.decl.values) != 1 {
		return nil
	}
	node, is_interface := sym.decl.values[0].(^Type_Interface)
	if !is_interface {
		return nil
	}

	info := new(Interface_Info, k.c.semantic_allocator)
	info.symbol = symbol_id
	info.node = node
	info.location = declaration_location(k.c, sym)
	// Requirements are read in the interface's own package, with no `impl`.
	info.lookup_pkg, info.impl_type = info.pkg, INVALID_TYPE
	info.params = written_generic_params(k.c, node.generic_params)
	k.c.interfaces[symbol_id] = info
	return info
}

type_is_interface :: proc(c: ^Compiler, id: Type_Id) -> bool {
	return type_kind(c, id) == .Interface
}

// --------------------------------------------------------- declaration --

// design.md "Interface bodies": the shape rules that hold whatever the
// arguments are. Satisfaction is checked per application, not here.
check_interface_declaration :: proc(k: ^Checker, symbol_id: Symbol_Id) {
	info := interface_info_for(k, symbol_id)
	if info == nil || info.checked {
		return
	}
	info.checked = true
	// The parser reported an interface with no parameters (`L0240`).
	if len(info.params) == 0 {
	} else if _, is_type := info.params[0].type_syntax.(^Type_Type); !is_type {
		errorf(
			k.c,
			info.params[0].span,
			"L0441",
			"an interface's first generic parameter is its subject and must have type `type`",
		)
	}
	// A type that names no earlier parameter is every application's.
	saved := k.location
	enter_interface(k, info, nil)
	for index in 1 ..< len(info.params) {
		generic_parameter_kind(k, {params = info.params, scope = k.scope}, index)
	}
	k.location = saved

	seen := make([dynamic]Identifier_Id, 0, 4, context.temp_allocator)
	for requirement in info.node.requirements {
		if requirement.kind != .Slot {
			continue
		}
		name := name_identifier(k.c, requirement.name)
		if slice.contains(seen[:], name) {
			errorf(k.c, requirement.span, "L0442", "`%s` is already a slot of this interface", requirement.name.text)
		} else {
			append(&seen, name)
		}
		signature, is_proc := requirement.slot_type.(^Type_Proc)
		if !is_proc {
			errorf(k.c, requirement.span, "L0442", "a `slot` requirement needs a procedure type")
			continue
		}
		// What each attribute asks of its parameter's type waits for an
		// application, which binds that type (`slot_signature`).
		validate_param_attributes(k, signature.params)
		if len(signature.params) == 0 || len(signature.params[0].names) == 0 ||
		   signature.params[0].names[0].name.text != "self" {
			errorf(
				k.c,
				requirement.span,
				"L0442",
				"a `slot` requirement's first parameter is the receiver `self`",
			)
		} else if !slot_receiver_is_subject(k, info, signature.params[0]) {
			errorf(
				k.c,
				requirement.span,
				"L0442",
				"a `slot` requirement's receiver `self` must have the interface's subject type",
			)
		}
	}
	check_composed_slot_names(k, info)
}

// design.md "Receiver forms": a receiver's type, left out, is the subject, and
// written it must be, behind a read-only pointer for `self: ^Self`. In
// `proc(self, other: T)` the type belongs to `other`.
@(private = "file")
slot_receiver_is_subject :: proc(k: ^Checker, info: ^Interface_Info, receiver: Parameter) -> bool {
	if receiver.type == nil || parameter_splits_receiver(receiver, 0) || len(info.params) == 0 {
		return true
	}
	written := receiver.type
	if pointer, is_pointer := written.(^Type_Pointer); is_pointer && receiver.mode == .Value && !pointer.mutable {
		written = pointer.elem
	}
	name, is_name := written.(^Expr_Ident)
	return is_name && identifier_of(k.c, name) == info.params[0].name
}

// design.md "Interface bodies": slot names are unique across everything an
// interface composes. Names do not depend on arguments, so this is syntactic.
@(private = "file")
check_composed_slot_names :: proc(k: ^Checker, info: ^Interface_Info) {
	owners := make(map[Identifier_Id]Symbol_Id, 8, context.temp_allocator)
	visited := make(map[Symbol_Id]bool, 8, context.temp_allocator)
	visited[info.symbol] = true
	for requirement in info.node.requirements {
		add_slot_owners(k, info, requirement, requirement.span, &owners, &visited)
	}
}

// Records the slots `requirement` brings in, reporting any name an earlier one
// already brought from a different interface.
@(private = "file")
add_slot_owners :: proc(
	k: ^Checker,
	owner: ^Interface_Info,
	requirement: Requirement,
	at: Span,
	owners: ^map[Identifier_Id]Symbol_Id,
	visited: ^map[Symbol_Id]bool,
) {
	if requirement.kind == .Slot {
		name := name_identifier(k.c, requirement.name)
		previous, found := owners[name]
		if !found {
			owners[name] = owner.symbol
		} else if previous != owner.symbol {
			errorf(
				k.c, at, "L0442", "`%s` is a slot of both `%s` and `%s`",
				requirement.name.text,
				identifier_text(k.c, symbol_of(k.c, previous).name),
				identifier_text(k.c, symbol_of(k.c, owner.symbol).name),
			)
		}
		return
	}
	saved := k.location
	defer k.location = saved
	enter_interface(k, owner, nil)
	composed := composed_interface_of(k, requirement)
	if composed == nil || visited[composed.symbol] {
		return
	}
	visited[composed.symbol] = true
	for nested in composed.node.requirements {
		add_slot_owners(k, composed, nested, at, owners, visited)
	}
}

// ------------------------------------------------------------ application --

// `Additive(int)` as an expression. Only argument mistakes are errors; an
// unsatisfied interface is just `false`.
check_interface_application :: proc(k: ^Checker, v: ^Expr_Call, info: ^Interface_Info) {
	v.value_category = .Value
	if len(v.args) != len(info.params) {
		errorf(
			k.c,
			v.span,
			"L0443",
			"`%s` takes %d argument%s, found %d",
			identifier_text(k.c, symbol_of(k.c, info.symbol).name),
			len(info.params),
			len(info.params) == 1 ? "" : "s",
			len(v.args),
		)
		return
	}
	args, ok := interface_arguments_for(k, v.args, info, dyn_view = false, report = true)
	if !ok {
		return
	}
	v.type = TYPE_BOOL
	v.resolution = Resolution{kind = .Call, symbol = info.symbol}
	v.const_value = bool_const(interface_satisfied(k, info, args, v.span, report = false))
}

// The one argument path. Parameter types resolve in the interface's scope with
// earlier parameters bound; arguments resolve at the use site. Values are
// converted to the parameter type, so equivalent spellings share witnesses. A
// `dyn` view writes every parameter but its erased subject. The caller has
// checked the number of arguments.
interface_arguments_for :: proc(
	k: ^Checker,
	written: []Argument,
	info: ^Interface_Info,
	dyn_view: bool,
	report: bool,
) -> ([]Generic_Arg, bool) {
	code := dyn_view ? "L0463" : "L0443"
	description := dyn_view ? "a `dyn` interface argument" : "an interface argument"
	if !generic_arguments_positional(k, written, code, report) {
		return nil, false
	}
	erased_subject := [1]Generic_Arg{{is_type = true, type = TYPE_RAWPTR}}
	first := dyn_view ? 1 : 0
	bindings := interface_scope(k, info, erased_subject[:first])
	out := make([]Generic_Arg, len(written), k.c.semantic_allocator)

	for arg, index in written {
		parameter := info.params[first + index]
		wanted := interface_parameter_type(k, bindings, parameter, report)
		if wanted == INVALID_TYPE {
			return nil, false
		}
		value: Generic_Arg
		ok: bool
		if wanted == TYPE_TYPE {
			value, ok = type_interface_argument(k, arg, code, description, report)
		} else {
			value, ok = constant_interface_argument(k, arg, parameter, wanted, code, description, report)
		}
		if !ok {
			return nil, false
		}
		out[index] = value
		bind_generic_name(k, bindings, Generic_Binding {
			name = parameter.name,
			span = parameter.span,
			arg  = value,
		})
	}
	return out, true
}

// The type of `parameter`, resolved in `bindings`, which binds the parameters
// before it.
@(private = "file")
interface_parameter_type :: proc(k: ^Checker, bindings: ^Scope, parameter: Generic_Param_Decl, report: bool) -> Type_Id {
	use_scope := k.scope
	k.scope = bindings
	errors := k.c.error_count
	wanted := resolve_parameter_type(k, parameter, report)
	k.scope = use_scope
	if wanted == INVALID_TYPE && report && k.c.error_count == errors {
		report_unresolved_type(k, parameter.type_syntax)
	}
	return wanted
}

// A type for a parameter of type `type`.
@(private = "file")
type_interface_argument :: proc(k: ^Checker, arg: Argument, code, description: string, report: bool) -> (Generic_Arg, bool) {
	errors := k.c.error_count
	denoted := resolve_type_syntax(k, arg.value)
	if denoted == INVALID_TYPE {
		if report && k.c.error_count == errors {
			errorf(k.c, arg.span, code, "%s of type `type` needs a type", description)
		}
		return {}, false
	}
	// design.md "Maps": key policies are settled where the map type is named.
	// Requirement checks on it contribute members whose bodies need one, even
	// when no value of the type is ever declared.
	if !require_nested_map_key_policies(k, denoted, arg.span) {
		return {}, false
	}
	return Generic_Arg{is_type = true, type = denoted}, true
}

// A compile-time value for a parameter of type `wanted`, converted to it.
@(private = "file")
constant_interface_argument :: proc(
	k: ^Checker,
	arg: Argument,
	parameter: Generic_Param_Decl,
	wanted: Type_Id,
	code, description: string,
	report: bool,
) -> (Generic_Arg, bool) {
	named: ^Symbol
	if poly, is_poly := arg.value.(^Type_Poly); is_poly {
		named = symbol_of(k.c, lookup_symbol(k.scope, name_identifier(k.c, poly.name)))
	}
	value: Const_Value
	value_type: Type_Id
	if named != nil && named.kind == .Const {
		value, value_type = named.const_value, named.type
	} else {
		if check_single_expr(k, arg.value, wanted) == INVALID_TYPE {
			return {}, false
		}
		if base := expr_base(arg.value); base != nil && base.denoted_type != INVALID_TYPE {
			if report {
				errorf(
					k.c,
					arg.span,
					code,
					"%s for `$%s: %s` must be a compile-time value, found a type",
					description,
					identifier_text(k.c, parameter.name),
					type_name(k.c, wanted),
				)
			}
			return {}, false
		}
		folded, evaluated := require_const(k, arg.value, description, code)
		if !evaluated {
			return {}, false
		}
		value, value_type = folded, expr_base(arg.value).type
	}
	converted, problem := convert_generic_value(k, value, value_type, wanted)
	if problem != "" {
		if report {
			errorf(k.c, arg.span, code, "%s", problem)
		}
		return {}, false
	}
	return Generic_Arg{value = converted, value_type = wanted}, true
}

// The arguments of an application written as `I(...)`: a composition, a `where`
// bound, or a slot's composed interface. Whatever goes wrong stays quiet, since
// such an application may simply be false (design.md "Interface bodies").
bound_arguments :: proc(k: ^Checker, call: ^Expr_Call, info: ^Interface_Info) -> ([]Generic_Arg, bool) {
	if len(call.args) != len(info.params) {
		return nil, false
	}
	probe := begin_probe(k.c)
	defer end_probe(k.c, probe)
	args, ok := interface_arguments_for(k, call.args, info, dyn_view = false, report = false)
	return args, ok && !errors_since(k.c, probe.diagnostics)
}

// `subject` followed by the non-subject `rest`: a full interface application.
interface_application :: proc(c: ^Compiler, info: ^Interface_Info, subject: Type_Id, rest: []Generic_Arg) -> []Generic_Arg {
	full := make([]Generic_Arg, len(info.params), c.semantic_allocator)
	if len(full) > 0 {
		full[0] = Generic_Arg{is_type = true, type = subject}
		copy(full[1:], rest)
	}
	return full
}

// A scope binding the interface's parameters to one application's arguments.
interface_scope :: proc(k: ^Checker, info: ^Interface_Info, args: []Generic_Arg) -> ^Scope {
	scope := new_param_scope(k, info.scope)
	// The names bound here are the interface's own, also where a body declares it.
	scope.owner_proc = nil
	for parameter, index in info.params {
		if index < len(args) {
			bind_generic_name(k, scope, Generic_Binding{name = parameter.name, span = parameter.span, arg = args[index]})
		}
	}
	return scope
}

// Moves into one application's scope, package and file, under the grant its
// requirements have: they, and the arguments of what it composes, reach its
// associated constants, and what its own bare bounds grant. The caller saves
// `k.location` and restores it.
enter_interface :: proc(k: ^Checker, info: ^Interface_Info, args: []Generic_Arg) {
	k.scope, k.pkg, k.lookup_pkg = interface_scope(k, info, args), info.pkg, info.pkg
	if info.file_node != nil {
		k.file, k.file_node = info.file, info.file_node
	}
	k.body = {grants = {requiring = info, requiring_args = args, bounds = info.node.where_clauses, bounds_set = true}}
}

// The call an expression is, and the interface it applies if any.
interface_call_of :: proc(k: ^Checker, expr: Expr) -> (^Expr_Call, ^Interface_Info) {
	call, is_call := expr.(^Expr_Call)
	if !is_call {
		return nil, nil
	}
	return call, interface_info_for(k, named_callee_symbol(k, call.callee))
}

// ------------------------------------------------------- satisfaction --

Requirement_Failure :: struct {
	span:    Span,
	reason:  string,
}

@(private = "file")
requirement_failuref :: proc(k: ^Checker, span: Span, format: string, args: ..any) -> (Requirement_Failure, bool) {
	return Requirement_Failure{span = span, reason = fmt.aprintf(format, ..args, allocator = k.c.semantic_allocator)}, false
}

// Does `info` hold for these arguments? Only a `where` bound or a `dyn`
// conversion asks for the failure to be reported.
interface_satisfied :: proc(
	k: ^Checker,
	info: ^Interface_Info,
	args: []Generic_Arg,
	span: Span,
	report: bool,
) -> bool {
	failure, ok := interface_check(k, info, args)
	if !ok && report {
		errorf(k.c, span, "L0444", "%s", unsatisfied_text(k, info, args))
		if failure.reason != "" {
			add_notef(k.c, failure.span, "this requirement does not hold: %s", failure.reason)
		} else {
			add_notef(k.c, failure.span, "this requirement does not hold")
		}
	}
	return ok
}

@(private = "file")
unsatisfied_text :: proc(k: ^Checker, info: ^Interface_Info, args: []Generic_Arg) -> string {
	subject := len(args) > 0 && args[0].is_type ? args[0].type : INVALID_TYPE
	return fmt.aprintf(
		"`%s` does not satisfy `%s`",
		type_name(k.c, subject), interface_application_text(k.c, info, args),
		allocator = k.c.semantic_allocator,
	)
}

// A `where` bound that is a bare interface application reports the requirement
// that failed. Returns false for any other bound, which reports itself.
report_failed_interface_bound :: proc(k: ^Checker, clause: Expr, span: Span) -> bool {
	info, args, ok := bound_interface_application(k, clause)
	return ok && !interface_satisfied(k, info, args, span, report = true)
}

// The same failure as text, for a note on a candidate a false bound filtered
// out: the interface and its failed requirement, or else the bound as written.
failed_bound_text :: proc(k: ^Checker, clause: Expr) -> string {
	if info, args, ok := bound_interface_application(k, clause); ok {
		if failure, held := interface_check(k, info, args); !held {
			text := unsatisfied_text(k, info, args)
			if failure.reason != "" {
				text = fmt.aprintf("%s: %s", text, failure.reason, allocator = k.c.semantic_allocator)
			}
			return text
		}
	}
	return fmt.aprintf("its bound `%s` does not hold", where_bound_text(k.c, clause), allocator = k.c.semantic_allocator)
}

@(private = "file")
bound_interface_application :: proc(k: ^Checker, clause: Expr) -> (^Interface_Info, []Generic_Arg, bool) {
	call, info := interface_call_of(k, clause)
	if info == nil {
		return nil, nil, false
	}
	args, ok := bound_arguments(k, call, info)
	return info, args, ok
}

// `I(a, b)`, or `I` when it has no arguments.
interface_application_text :: proc(c: ^Compiler, info: ^Interface_Info, args: []Generic_Arg) -> string {
	text := identifier_text(c, symbol_of(c, info.symbol).name)
	if len(args) == 0 {
		return text
	}
	// One builder, as `generic_instance_name` writes `Name(a, b)`, rather than a
	// copy of the whole text per argument.
	b := strings.builder_make(c.semantic_allocator)
	strings.write_string(&b, text)
	strings.write_byte(&b, '(')
	for arg, index in args {
		if index > 0 {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, generic_argument_text(c, arg))
	}
	strings.write_byte(&b, ')')
	return strings.to_string(b)
}

// What stops a composition that goes on with ever larger arguments: how deep it
// goes, and how much one outermost application may ask of it, since each level
// can apply several more.
MAX_INTERFACE_DEPTH :: MAX_INSTANTIATION_DEPTH
MAX_INTERFACE_STEPS :: 1 << 14

// Counts one application entered, or says the limits are reached. When it
// returns true the caller owes `k.interface_depth -= 1`.
step_into_interface :: proc(k: ^Checker) -> bool {
	if k.interface_depth == 0 {
		k.interface_steps = 0
		clear(&k.c.interfaces_found)
	}
	if k.interface_depth >= MAX_INTERFACE_DEPTH || k.interface_steps >= MAX_INTERFACE_STEPS {
		return false
	}
	k.interface_depth += 1
	k.interface_steps += 1
	return true
}

// An application being checked, in the frame that checks it, and the one whose
// requirements or predicates led to it.
Open_Interface :: struct {
	outer: ^Open_Interface,
	info:  ^Interface_Info,
	args:  []Generic_Arg,
}

// An application of an interface to at most four types, and the package whose
// members its requirements may select.
Satisfaction_Key :: struct {
	info:  ^Interface_Info,
	pkg:   Package_Id,
	count: int,
	types: [4]Type_Id,
}

// A type that satisfied an interface, whatever the interface's other arguments.
Interface_Subject :: struct { interface: Symbol_Id, type: Type_Id }

@(private = "file")
satisfaction_key :: proc(k: ^Checker, info: ^Interface_Info, args: []Generic_Arg) -> (key: Satisfaction_Key, keyed: bool) {
	if len(args) > len(key.types) {
		return
	}
	key = Satisfaction_Key{info = info, pkg = lookup_package(k), count = len(args)}
	for arg, index in args {
		if !arg.is_type {
			return
		}
		key.types[index] = arg.type
	}
	return key, true
}

// One interface is applied to the same types many times, and checking its
// requirements clones and checks each again. An application a committed check
// found satisfied is answered from `satisfied_interfaces`, since that check kept
// the witnesses and typeids it registered, which a probe's check rolls back. One
// a probe found is kept until the outermost check ends (`interfaces_found`). A
// failure is checked again, to report its reason where it fails. Nothing is
// kept while file-scope selection runs (`impls_declaring`): an operator or an
// `impl` block not declared yet can still make a `!` requirement false.
@(private = "file")
interface_check :: proc(k: ^Checker, info: ^Interface_Info, args: []Generic_Arg) -> (failure: Requirement_Failure, ok: bool) {
	key, keyed := satisfaction_key(k, info, args)
	if keyed && (key in k.c.satisfied_interfaces || k.interface_depth > 0 && key in k.c.interfaces_found) {
		return {}, true
	}
	defer if ok && k.c.impls_declaring == 0 {
		if !committing(k.c) {
			if keyed { k.c.interfaces_found[key] = {} }
		} else {
			if keyed { k.c.satisfied_interfaces[key] = {} }
			if len(args) > 0 && args[0].is_type { k.c.interface_subjects[Interface_Subject{info.symbol, args[0].type}] = {} }
		}
	}
	return interface_check_requirements(k, info, args)
}

@(private = "file")
interface_check_requirements :: proc(k: ^Checker, info: ^Interface_Info, args: []Generic_Arg) -> (Requirement_Failure, bool) {
	applied := false
	for open := k.open_interface; open != nil; open = open.outer {
		if open.info != info {
			continue
		}
		if generic_args_equal(k.c, open.args, args) {
			return requirement_failuref(k, info.node.span, "this interface composes itself")
		}
		applied = true
	}
	if !step_into_interface(k) {
		// The declarations of a composition of distinct interfaces end somewhere, so
		// to call it false would be a guess.
		if !applied {
			report_instantiation_limit(
				k, info.node.span, "checking `%s` exceeds the compiler's limit of %d interfaces that compose one another",
				interface_application_text(k.c, info, args), MAX_INTERFACE_DEPTH,
			)
			return {span = info.node.span}, false
		}
		return requirement_failuref(k, info.node.span, "this interface composes itself on ever larger arguments")
	}
	defer k.interface_depth -= 1
	open := Open_Interface{k.open_interface, info, args}
	k.open_interface = &open
	defer k.open_interface = open.outer

	if failure, ok := interface_predicates_check(k, info, args); !ok {
		return failure, false
	}
	if interface_is_callable(k.c, info) {
		return callable_check(k, info, args)
	}
	// Speculation keeps a rejected probe from registering typeids or witnesses.
	// Each requirement rolls back its own diagnostics.
	probe := begin_probe(k.c)
	defer end_probe(k.c, probe, keep = true)

	application_pkg := lookup_package(k)
	saved := k.location
	defer k.location = saved
	enter_interface(k, info, args)
	scope := k.scope
	for requirement in info.node.requirements {
		// Checking annotates syntax, and one interface is applied to many types.
		clone := clone_requirement(k.c, requirement)
		k.scope = new_scope(k.c, scope, .Local)
		k.lookup_pkg = requirement.kind == .Slot ? info.pkg : application_pkg

		failure, ok := check_one_requirement(k, info, clone, args, application_pkg)
		if !ok {
			return failure, false
		}
	}
	if failure, ok := composed_slots_distinct(k, info, args); !ok {
		return failure, false
	}
	// design.md "Private names in public declarations": what the requirements
	// select, this application says.
	pend_private_read(k, symbol_of(k.c, info.symbol).decl, info.location, scope)
	return {}, true
}

// design.md "Interface bodies": slot names are unique across a composition.
// The declaration reports two slot declarations of one name; one declaration
// composed through applications whose arguments differ is two slots, which
// only bound arguments tell apart. A diamond's same application is one slot.
@(private = "file")
composed_slots_distinct :: proc(k: ^Checker, info: ^Interface_Info, args: []Generic_Arg) -> (Requirement_Failure, bool) {
	flattened := make([dynamic]Interface_Slot, 0, 4, context.temp_allocator)
	interface_slots(k, info, args, &flattened)
	for entry, index in flattened {
		for earlier in flattened[:index] {
			if earlier.name != entry.name || earlier.owner != entry.owner || generic_args_equal(k.c, earlier.args, entry.args) {
				continue
			}
			owner := interface_info_for(k, entry.owner)
			return requirement_failuref(
				k, info.node.span, "`%s` is a slot of both `%s` and `%s`",
				identifier_text(k.c, entry.name),
				interface_application_text(k.c, owner, earlier.args),
				interface_application_text(k.c, owner, entry.args),
			)
		}
	}
	return {}, true
}

// An interface's own `where` clauses, which must be true before any requirement
// is checked. `dyn` calls this with a placeholder subject, which dyn
// compatibility guarantees the predicates never inspect.
interface_predicates_check :: proc(
	k: ^Checker,
	info: ^Interface_Info,
	args: []Generic_Arg,
) -> (Requirement_Failure, bool) {
	if len(info.node.where_clauses) == 0 {
		return {}, true
	}
	probe := begin_probe(k.c)
	defer end_probe(k.c, probe, keep = true)
	saved := k.location
	defer k.location = saved
	enter_interface(k, info, args)
	k.body = {}

	for clause in info.node.where_clauses {
		clone := clone_signature_part(k.c, clause)
		mark := len(k.c.diagnostics)
		type := check_single_expr(k, clone, TYPE_BOOL)
		folded, evaluated := require_const(k, clone, "an interface `where` bound", "L0444")
		reason, failed := captured_reason(k, mark, "this predicate is not a compile-time boolean")
		if type == INVALID_TYPE || failed || !evaluated || folded.kind != .Boolean {
			return Requirement_Failure{span = expr_span(clause), reason = reason}, false
		}
		if !folded.boolean {
			return requirement_failuref(k, expr_span(clause), "the predicate `%s` evaluates to false", where_bound_text(k.c, clause))
		}
	}
	return {}, true
}

// Rolls back the diagnostics since `mark`, returning what the first one said,
// or else `fallback`, and whether any was an error.
@(private = "file")
captured_reason :: proc(k: ^Checker, mark: int, fallback: string) -> (reason: string, failed: bool) {
	reason = fallback
	if mark < len(k.c.diagnostics) {
		reason = strings.clone(k.c.diagnostics[mark].message, k.c.semantic_allocator)
	}
	failed = errors_since(k.c, mark)
	truncate_diagnostics(k.c, mark)
	return
}

@(private = "file")
check_one_requirement :: proc(
	k: ^Checker,
	info: ^Interface_Info,
	requirement: Requirement,
	args: []Generic_Arg,
	application_pkg: Package_Id,
) -> (Requirement_Failure, bool) {
	if requirement.kind == .Slot {
		return check_slot_requirement(k, info, requirement, args, application_pkg)
	}

	// Composition: a bare interface application must hold, not merely compile.
	if requirement.result == nil {
		if call, composed := interface_call_of(k, requirement.expr); composed != nil {
			composed_args, ok := bound_arguments(k, call, composed)
			if !ok {
				return requirement_failuref(k, requirement.span, "its interface arguments do not resolve")
			}
			return interface_check(k, composed, composed_args)
		}
	}

	if failure, ok := bind_requirement_names(k, requirement); !ok {
		return failure, false
	}
	mark := len(k.c.diagnostics)
	// `-> inout T` asks for a place, which selects an `inout` `operator([])`
	// (design.md "Indexing and slicing").
	type := check_expr(k, requirement.expr, position = requirement.result_inout ? .Place : .Value)
	reason, failed := captured_reason(k, mark, "this expression does not compile for these arguments")
	if type == INVALID_TYPE || failed {
		return Requirement_Failure{span = requirement.span, reason = reason}, false
	}
	if requirement.result == nil {
		return truth_requirement_holds(k, requirement)
	}
	return requirement_result_holds(k, requirement)
}

// Bindings name hypothetical values or places; nothing ever constructs them.
@(private = "file")
bind_requirement_names :: proc(k: ^Checker, requirement: Requirement) -> (Requirement_Failure, bool) {
	for group in requirement.bindings {
		bound := resolve_type_syntax(k, group.type)
		if bound == INVALID_TYPE {
			return requirement_failuref(k, group.span, "a binding's type does not resolve")
		}
		for name in group.names {
			id := name_identifier(k.c, name)
			k.scope.names[id] = new_symbol(k.c, Symbol {
				name      = id,
				span      = name.span,
				kind      = .Var,
				type      = bound,
				pkg       = k.pkg,
				immutable = !group.is_inout,
			})
		}
	}
	return {}, true
}

// design.md "Interface bodies": a bare requirement must be true, not just compile.
@(private = "file")
truth_requirement_holds :: proc(k: ^Checker, requirement: Requirement) -> (Requirement_Failure, bool) {
	mark := len(k.c.diagnostics)
	folded, evaluated := require_const(k, requirement.expr, "an interface requirement", "L0444")
	truncate_diagnostics(k.c, mark)
	if !evaluated || folded.kind != .Boolean {
		return requirement_failuref(
			k, requirement.span,
			"this requirement is not a compile-time boolean; write `-> _` to require only that it compiles",
		)
	}
	if !folded.boolean {
		return requirement_failuref(k, requirement.span, "the predicate `%s` evaluates to false", where_bound_text(k.c, requirement.expr))
	}
	return {}, true
}

// What `expr -> R` asks of the checked `expr` beyond compiling.
@(private = "file")
requirement_result_holds :: proc(k: ^Checker, requirement: Requirement) -> (Requirement_Failure, bool) {
	// `-> _`: compiling is the whole requirement.
	if any, is_ident := requirement.result.(^Expr_Ident); is_ident && any.name == "_" {
		return {}, true
	}

	base := expr_base(requirement.expr)
	// `T.Element -> type;`: an associated type later requirements can use.
	if _, is_type_keyword := requirement.result.(^Type_Type); is_type_keyword {
		if base.denoted_type == INVALID_TYPE && base.const_value.kind != .Type {
			return requirement_failuref(k, requirement.span, "this member is not a compile-time type")
		}
		return {}, true
	}

	wanted := resolve_type_syntax(k, requirement.result)
	if wanted == INVALID_TYPE {
		return requirement_failuref(k, requirement.span, "its result type does not resolve")
	}
	// `-> inout T`: an assignable place of exactly `T`, with no conversions.
	if requirement.result_inout {
		if !base.assignable || base.type != wanted {
			return requirement_failuref(k, requirement.span, "it does not produce an assignable `%s`", type_name(k.c, wanted))
		}
		return {}, true
	}
	if !expr_assignable(k.c, requirement.expr, wanted) {
		return requirement_failuref(k, requirement.span, "it produces `%s`, not `%s`", type_name(k.c, base.type), type_name(k.c, wanted))
	}
	// A value result from a place is a copy of it, which a move-only type
	// forbids; bindings are never consumed, so nothing can be moved out either.
	// This is what `value[index] -> Element` asks of a sequence.
	if base.value_category == .Place && type_clone_disabled(k.c, base.type) {
		return requirement_failuref(
			k, requirement.span,
			"it lends a move-only `%s`, which cannot be copied out as a value",
			type_name(k.c, base.type),
		)
	}
	// A constant converts by its value, as `300` does not to a `u8`.
	mark := len(k.c.diagnostics)
	fits := materialize(k, requirement.expr, wanted)
	if reason, _ := captured_reason(k, mark, "its result does not convert"); !fits {
		return Requirement_Failure{span = requirement.span, reason = reason}, false
	}
	return {}, true
}

// A slot holds when an inherent method, or an extension from the interface's
// package, matches its signature exactly.
@(private = "file")
check_slot_requirement :: proc(
	k: ^Checker,
	info: ^Interface_Info,
	requirement: Requirement,
	args: []Generic_Arg,
	application_pkg: Package_Id,
) -> (Requirement_Failure, bool) {
	subject := len(args) > 0 && args[0].is_type ? args[0].type : INVALID_TYPE
	if subject == INVALID_TYPE {
		return requirement_failuref(k, requirement.span, "its subject is not a type")
	}
	signature, is_proc := requirement.slot_type.(^Type_Proc)
	if !is_proc {
		return requirement_failuref(k, requirement.span, "its slot has no procedure type")
	}

	name := name_identifier(k.c, requirement.name)
	// The signature resolves at the application site: a `Self.Assoc` in it is the
	// subject's own member, which need not be public.
	slot_pkg := k.lookup_pkg
	k.lookup_pkg = application_pkg
	slot, problem := slot_signature(k, signature, subject)
	k.lookup_pkg = slot_pkg
	if slot == INVALID_TYPE {
		return requirement_failuref(k, requirement.span, "%s", problem == "" ? "its slot signature does not resolve" : problem)
	}

	method, shaped := matching_slot(k, subject, name, info.pkg, slot)
	if method != INVALID_SYMBOL {
		return {}, true
	}
	// The types name the attributes, which is all that keeps this method out.
	if near := symbol_of(k.c, shaped); near != nil {
		return requirement_failuref(
			k, requirement.span, "`%s.%s` is a `%s`, whose parameter attributes do not meet this slot's `%s`",
			type_name(k.c, subject), identifier_text(k.c, name), type_name(k.c, near.proc_type), type_name(k.c, slot),
		)
	}
	if private_slot_member(k, subject, name) != nil {
		return private_slot_failure(k, requirement.span, subject, name)
	}
	return requirement_failuref(
		k, requirement.span, "`%s` has no method `%s` with this signature",
		type_name(k.c, subject), identifier_text(k.c, name),
	)
}

// A slot's candidates (design.md "Interface bodies"), shared with witness
// construction so `dyn` selects what satisfaction promised, in temporary memory.
slot_candidates :: proc(k: ^Checker, subject: Type_Id, name: Identifier_Id, owner_pkg: Package_Id) -> []Symbol_Id {
	// design.md "when statement": a bound holds wherever the block that meets it
	// is written.
	declare_impl_blocks_on(k, subject, name)
	ensure_format_member(k, subject, name)
	ensure_iteration_members(k, subject)
	ensure_lifecycle_members(k, subject, name)
	ensure_container_members(k, subject)
	out := make([dynamic]Symbol_Id, 0, 4, context.temp_allocator)
	// design.md "Distinct types": a `distinct` name's own members, never its
	// underlying type's, as for ordinary member lookup.
	if info := type_of(k.c, subject); info != nil {
		collect_slot_members(k, info.members, name, &out, private_ok = !type_is_exported(k.c, subject))
	}
	if pkg := package_of(k.c, owner_pkg); pkg != nil {
		if members, found := pkg.extensions[subject]; found {
			collect_slot_members(k, members, name, &out, private_ok = true)
		}
	}
	return out[:]
}

// A private inherent method `slot_candidates` passed over, so a failure can say
// why. Anything else of that name could not meet the slot even if it were public.
@(private = "file")
private_slot_member :: proc(k: ^Checker, subject: Type_Id, name: Identifier_Id) -> ^Symbol {
	info := type_of(k.c, subject)
	if info == nil || !type_is_exported(k.c, subject) {
		return nil
	}
	for member in info.members {
		sym := symbol_of(k.c, member)
		if sym != nil && sym.name == name && !sym.public && sym.synth == .None && !sym.bound_excluded && member_has_receiver(k, member) {
			return sym
		}
	}
	return nil
}

// Whether a member is a method, or an overload group with one among its members.
@(private = "file")
member_has_receiver :: proc(k: ^Checker, member: Symbol_Id) -> bool {
	sym := symbol_of(k.c, member)
	if sym == nil {
		return false
	}
	sym = member_with_signature(k, member, sym.owner_type)
	if sym.kind == .Proc_Group {
		for nested in sym.members {
			if member_has_receiver(k, nested) {
				return true
			}
		}
		return false
	}
	return sym.kind == .Proc && sym.has_receiver
}

@(private = "file")
private_slot_failure :: proc(k: ^Checker, span: Span, subject: Type_Id, name: Identifier_Id) -> (Requirement_Failure, bool) {
	return requirement_failuref(
		k, span, "`%s.%s` is private, and a public type's private method meets no slot",
		type_name(k.c, subject), identifier_text(k.c, name),
	)
}

// Whether an importer can name `type`: a public declaration outside `package
// main`, or an instance of one.
type_is_exported :: proc(c: ^Compiler, type: Type_Id) -> bool {
	info := type_of(c, type)
	if info == nil {
		return false
	}
	sym := symbol_of(c, info.instance_of != INVALID_SYMBOL ? info.instance_of : info.symbol)
	if sym == nil || !sym.public {
		return false
	}
	pkg := package_of(c, sym.pkg)
	return pkg != nil && identifier_text(c, pkg.name) != "main"
}

@(private = "file")
collect_slot_members :: proc(k: ^Checker, members: []Symbol_Id, name: Identifier_Id, out: ^[dynamic]Symbol_Id, private_ok: bool) {
	for entry in members {
		member := entry
		sym := symbol_of(k.c, member)
		if sym == nil || sym.name != name {
			continue
		}
		// This bypasses `member_is_visible`, so it repeats its `where` exclusion.
		if sym.bound_excluded {
			continue
		}
		// What the compiler contributes is the type's own behavior, not a member
		// its author kept private.
		if !private_ok && !sym.public && sym.synth == .None {
			// Unless its package keeps a public one for others to find.
			member = sym.public_fallback
			sym = symbol_of(k.c, member)
			if sym == nil || sym.bound_excluded {
				continue
			}
		}
		// In the member's own file and block: a bound probed from an earlier
		// file, or from another type's block, would otherwise read `self` as
		// that block's subject.
		sym = member_with_signature(k, member, sym.owner_type)
		// A witness member is never a group, so the group's members are candidates.
		if sym.kind == .Proc_Group {
			for nested in sym.members {
				inner := symbol_of(k.c, nested)
				// Crossed blocks' private members are gathered with the public ones.
				if !inner.bound_excluded && (sym.decl != nil || private_ok || inner.public) {
					append(out, nested)
				}
			}
			continue
		}
		append(out, member)
	}
}

// The procedure type a slot's written signature asks for, with the receiver's
// own type supplied by the subject, or INVALID_TYPE when a type in it does not
// resolve or, with the `problem` found, a parameter is ill-formed. Its
// parameters are checked as a procedure type's are (design.md "Variadic
// parameters"), so it states their attributes, and as a generic signature's,
// since one slot serves every subject. Nothing is reported: an application whose
// slot does not resolve is false. Each type is read from a copy, so `[N]int` names
// this application's `N` and not a cached earlier one's.
slot_signature :: proc(k: ^Checker, signature: ^Type_Proc, subject: Type_Id) -> (type: Type_Id, problem: string) {
	unresolved :: proc(k: ^Checker, mark: int, type: Expr = nil) -> (Type_Id, string) {
		// A requirement says which type; an intrinsic's declaration says what the
		// compiler supplies instead.
		if type != nil && k.in_slot && !errors_since(k.c, mark) {
			report_unresolved_type(k, type)
		}
		reason, _ := captured_reason(k, mark, "")
		return INVALID_TYPE, reason
	}
	outer := k.in_slot
	k.in_slot = k.requiring != nil
	defer k.in_slot = outer
	mark := len(k.c.diagnostics)
	builder := Signature_Builder {
		params        = make([dynamic]Type_Id, 0, len(signature.params), context.temp_allocator),
		modes         = make([dynamic]Param_Mode, 0, len(signature.params), context.temp_allocator),
		resets        = make([dynamic]bool, 0, len(signature.params), context.temp_allocator),
		escapes       = make([dynamic]Escape_Level, 0, len(signature.params), context.temp_allocator),
		thread_checks = make([dynamic]Thread_Check, 0, len(signature.params), context.temp_allocator),
	}
	for parameter, position in signature.params {
		written := parameter_is_bare_self(parameter, position) ? subject : resolve_type_syntax(k, clone_signature_part(k.c, parameter.type))
		if written == INVALID_TYPE {
			return unresolved(k, mark, parameter.type)
		}
		for name_index in 0 ..< max(len(parameter.names), 1) {
			checked := check_signature_parameter(
				k, signature.params, position, name_index, written, generic = true, in_foreign = false, receiver = subject,
			)
			append_signature_parameter(&builder, checked)
		}
	}
	result_type := INVALID_TYPE
	result_inout := false
	// `-> !` returns nothing; only an intrinsic procedure's signature has one.
	if result := signature.result; result != nil && !result.diverges {
		result_type = resolve_type_syntax(k, clone_signature_part(k.c, result.type))
		if result_type == INVALID_TYPE {
			return unresolved(k, mark, result.type)
		}
		result_inout = result.is_inout
	}
	if errors_since(k.c, mark) {
		return unresolved(k, mark)
	}
	return intern_proc_type(
		k.c, builder.params[:], builder.modes[:], result_type, result_inout, signature.convention, builder.resets[:],
		param_escapes = builder.escapes[:],
		param_thread_checks = builder.thread_checks[:],
	), ""
}

// One candidate against a slot's procedure type (design.md "Interface bodies"),
// or with `effects` false against its shape alone.
slot_matches :: proc(c: ^Compiler, sym: ^Symbol, slot: Type_Id, effects := true) -> bool {
	wanted, have := type_of(c, slot), type_of(c, sym.proc_type)
	if have == nil || len(sym.params) != len(wanted.parameters) || sym.result != wanted.result ||
	   have.convention != wanted.convention || have.result_inout != wanted.result_inout {
		return false
	}
	for want, index in wanted.parameters {
		have_mode, want_mode := param_mode_at(have, index), param_mode_at(wanted, index)
		// A `self: ^` slot is met by a value `self` too: the method only lends less.
		if sym.params[index] != want || effects && !parameter_effects_meet(c, have, index, wanted, index) ||
		   have_mode != want_mode && !(index == 0 && want_mode == .Borrow && have_mode == .Value) {
			return false
		}
	}
	return true
}

// One flattened slot's procedure type for `receiver`, with its interface's
// parameters bound, or INVALID_TYPE.
slot_signature_for :: proc(k: ^Checker, entry: Interface_Slot, receiver: Type_Id) -> (type: Type_Id, problem: string) {
	saved := k.location
	defer k.location = saved
	// The slot's declaring package decides which extensions may supply it and what
	// its types name, so a view's slots and its witnesses' agree wherever either is
	// first asked for (design.md "Runtime polymorphism").
	enter_interface(k, interface_info_for(k, entry.owner), entry.args)
	return slot_signature(k, entry.type, receiver)
}

// The method that meets one flattened slot on `subject`, or INVALID_SYMBOL:
// what a witness holds and a bare bound grants.
slot_target :: proc(k: ^Checker, entry: Interface_Slot, subject: Type_Id) -> Symbol_Id {
	slot, _ := slot_signature_for(k, entry, subject)
	if slot == INVALID_TYPE {
		return INVALID_SYMBOL
	}
	method, _ := matching_slot(k, subject, entry.name, interface_info_for(k, entry.owner).pkg, slot)
	return method
}

// The method that meets a slot's procedure type, or INVALID_SYMBOL and the
// first that meets its shape, which only its parameter attributes keep out.
matching_slot :: proc(
	k: ^Checker,
	subject: Type_Id,
	name: Identifier_Id,
	owner_pkg: Package_Id,
	slot: Type_Id,
) -> (method, shaped: Symbol_Id) {
	for candidate in slot_candidates(k, subject, name, owner_pkg) {
		sym := symbol_of(k.c, candidate)
		if sym == nil || sym.kind != .Proc || !sym.has_receiver || !slot_matches(k.c, sym, slot, effects = false) {
			continue
		}
		if slot_matches(k.c, sym, slot) {
			return candidate, INVALID_SYMBOL
		}
		if shaped == INVALID_SYMBOL {
			shaped = candidate
		}
	}
	return INVALID_SYMBOL, shaped
}

// ------------------------------------------------------------- composition --

composed_interface_of :: proc(k: ^Checker, requirement: Requirement) -> ^Interface_Info {
	if requirement.result != nil || len(requirement.bindings) > 0 {
		return nil
	}
	_, info := interface_call_of(k, requirement.expr)
	return info
}

// The application a requirement composes, with its arguments resolved. A slot
// composes nothing.
@(private = "file")
composed_application :: proc(k: ^Checker, requirement: Requirement) -> (^Interface_Info, []Generic_Arg, bool) {
	composed := composed_interface_of(k, requirement)
	if composed == nil {
		return nil, nil, false
	}
	// Clone before annotating: one declaration serves many applications.
	args, valid := bound_arguments(k, clone_signature_part(k.c, requirement.expr).(^Expr_Call), composed)
	return composed, args, valid
}

// One interface applied to its arguments, subject included.
Interface_Application :: struct {
	interface: Symbol_Id,
	args:      []Generic_Arg,
}

// The flattened slots of an interface application, composition included, and in
// `bases`, if asked for, each application it composes, once however often it is
// reached. The composition whose arguments do not resolve, whose slots are then
// missing, or NO_SPAN.
interface_slots :: proc(
	k: ^Checker, info: ^Interface_Info, args: []Generic_Arg, out: ^[dynamic]Interface_Slot,
	bases: ^[dynamic]Interface_Application = nil,
) -> (unresolved: Span) {
	unresolved = NO_SPAN
	if !step_into_interface(k) {
		return
	}
	defer k.interface_depth -= 1
	saved := k.location
	defer k.location = saved
	enter_interface(k, info, args)

	own_bases := make([dynamic]Interface_Application, 0, 4, context.temp_allocator)
	bases := bases == nil ? &own_bases : bases
	reached: for requirement in info.node.requirements {
		if requirement.kind == .Slot {
			signature, is_proc := requirement.slot_type.(^Type_Proc)
			if !is_proc {
				continue
			}
			append(out, Interface_Slot {
				name  = name_identifier(k.c, requirement.name),
				span  = requirement.span,
				type  = signature,
				owner = info.symbol,
				args  = args,
			})
			continue
		}
		composed, composed_args, valid := composed_application(k, requirement)
		if valid {
			for base in bases {
				if base.interface == composed.symbol && generic_args_equal(k.c, base.args, composed_args) {
					continue reached
				}
			}
			append(bases, Interface_Application{composed.symbol, composed_args})
			if inner := interface_slots(k, composed, composed_args, out, bases); inner != NO_SPAN {
				unresolved = inner
			}
		} else if composed != nil {
			unresolved = requirement.span
		}
	}
	return
}

// ---------------------------------------------------------------- Callable --

// The catalogue's `Callable`, whose one requirement the compiler states: a
// signature's parameter list is not something an interface body can spell.
interface_is_callable :: proc(c: ^Compiler, info: ^Interface_Info) -> bool {
	return symbol_is_callable(c, info.symbol)
}

symbol_is_callable :: proc(c: ^Compiler, id: Symbol_Id) -> bool {
	sym := symbol_of(c, id)
	if sym == nil {
		return false
	}
	pkg := package_of(c, sym.pkg)
	return pkg != nil && pkg.key == STD_INTERFACES && identifier_text(c, sym.name) == "Callable"
}

// The catalogue's `Callable`, which `base:runtime` imports, so it is always loaded.
callable_interface :: proc(k: ^Checker) -> ^Interface_Info {
	symbol := package_symbol_named(k.c, standard_package(k.c, STD_INTERFACES), "Callable")
	return symbol == INVALID_SYMBOL ? nil : interface_info_for(k, symbol)
}

// standard-library.md "Standard interface catalogue". A field named `call` is
// not a method.
@(private = "file")
callable_check :: proc(k: ^Checker, info: ^Interface_Info, args: []Generic_Arg) -> (Requirement_Failure, bool) {
	at := info.node.span
	if len(args) != 2 || !args[0].is_type || !args[1].is_type {
		return requirement_failuref(k, at, "its arguments are not types")
	}
	subject, signature := args[0].type, args[1].type
	wanted := underlying_info(k.c, signature)
	if wanted == nil || wanted.kind != .Proc {
		return requirement_failuref(k, at, "its signature `%s` is not a procedure type", type_name(k.c, signature))
	}
	if have := underlying_info(k.c, subject); have != nil && have.kind == .Proc {
		// A distinct procedure type is called as what it wraps.
		if assignable(k.c, type_underlying(k.c, subject), signature) {
			return {}, true
		}
		return requirement_failuref(k, at, "`%s` does not convert to `%s`", type_name(k.c, subject), type_name(k.c, signature))
	}

	method, shaped := callable_call_method(k, info, subject, signature)
	if method != INVALID_SYMBOL {
		return {}, true
	}
	// The types name the attributes, which is all that keeps this method out.
	if near := symbol_of(k.c, shaped); near != nil {
		return requirement_failuref(
			k, at, "`%s.call` is a `%s`, whose parameter attributes, its receiver's included, do not meet `%s`",
			type_name(k.c, subject), type_name(k.c, near.proc_type), type_name(k.c, signature),
		)
	}
	if hidden := private_slot_member(k, subject, intern_identifier(k.c, "call")); hidden != nil {
		return private_slot_failure(k, at, subject, hidden.name)
	}
	return requirement_failuref(
		k, at, "`%s` has no method `call(self, ...)` matching `%s`",
		type_name(k.c, subject), type_name(k.c, signature),
	)
}

// The `call` method of `subject` that meets `signature`, as `Callable` asks, or
// INVALID_SYMBOL and the first that would but for its parameters' attributes.
callable_call_method :: proc(k: ^Checker, info: ^Interface_Info, subject, signature: Type_Id) -> (method, shaped: Symbol_Id) {
	for candidate in slot_candidates(k, subject, intern_identifier(k.c, "call"), info.pkg) {
		sym := symbol_of(k.c, candidate)
		if !call_method_matches(k.c, sym, subject, signature, effects = false) {
			continue
		}
		if call_method_matches(k.c, sym, subject, signature) {
			return candidate, INVALID_SYMBOL
		}
		if shaped == INVALID_SYMBOL {
			shaped = candidate
		}
	}
	return INVALID_SYMBOL, shaped
}

// standard-library.md "Standard interface catalogue". The method matches the
// rest of procedure type identity as a procedure converting to the signature
// must, with its parameter `index + 1` as the signature's `index`, and asks
// nothing of its receiver, which the signature does not state (design.md
// "Borrowed callable views").
call_method_matches :: proc(c: ^Compiler, sym: ^Symbol, subject, signature: Type_Id, effects := true) -> bool {
	wanted := underlying_info(c, signature)
	if sym == nil || sym.kind != .Proc || !sym.has_receiver || wanted == nil || wanted.kind != .Proc {
		return false
	}
	have := underlying_info(c, sym.proc_type)
	if have == nil || len(sym.params) != len(wanted.parameters) + 1 || sym.params[0] != subject ||
	   proc_parameter_mode(c, sym.proc_type, 0) != .Value || effects && !parameter_effects_meet(c, have, 0, nil, 0) ||
	   sym.result != wanted.result || have.result_inout != wanted.result_inout ||
	   have.convention != wanted.convention || have.c_vararg != wanted.c_vararg {
		return false
	}
	flag_at :: proc(flags: []bool, index: int) -> bool {
		return index < len(flags) && flags[index]
	}
	for parameter, index in wanted.parameters {
		if sym.params[index + 1] != parameter ||
		   param_mode_at(have, index + 1) != param_mode_at(wanted, index) ||
		   flag_at(have.param_by_ptr, index + 1) != flag_at(wanted.param_by_ptr, index) ||
		   effects && !parameter_effects_meet(c, have, index + 1, wanted, index) {
			return false
		}
	}
	return true
}

// The result of a type's first `call` method, and a later one that returns
// something else. `INVALID_TYPE` is a method that returns nothing, or no method.
@(private = "file")
callable_method_results :: proc(k: ^Checker, type: Type_Id) -> (result: Type_Id, conflicting: ^Symbol) {
	result = INVALID_TYPE
	seen := false
	for candidate in slot_candidates(k, type, intern_identifier(k.c, "call"), INVALID_PACKAGE) {
		sym := symbol_of(k.c, candidate)
		if sym == nil || sym.kind != .Proc || !sym.has_receiver {
			continue
		}
		if !seen {
			result, seen = sym.result, true
		} else if sym.result != result {
			return result, sym
		}
	}
	return result, nil
}

// standard-library.md "Standard interface catalogue": `C.Result`. A type
// declaring its own `Result` keeps it.
ensure_callable_result_member :: proc(k: ^Checker, type: Type_Id, name: Identifier_Id) {
	if identifier_text(k.c, name) != "Result" {
		return
	}
	info := type_of(k.c, type)
	if info == nil || member_named(k.c, info.members, name) != INVALID_SYMBOL {
		return
	}
	result := INVALID_TYPE
	if under := underlying_info(k.c, type); under != nil && under.kind == .Proc {
		result = under.result
	} else {
		conflicting: ^Symbol
		result, conflicting = callable_method_results(k, type)
		if conflicting != nil {
			return
		}
	}
	if result == INVALID_TYPE {
		return
	}
	install_impl_members(k, .Impl, type, []Symbol_Id{new_associated_type(k.c, "Result", result, type)}, INVALID_PACKAGE)
}

// Why `type.Result` is missing when `Callable` would have contributed it: two
// `call` methods that disagree on their result.
note_missing_callable_result :: proc(k: ^Checker, type: Type_Id, name: string) {
	if name != "Result" {
		return
	}
	if _, conflicting := callable_method_results(k, type); conflicting != nil {
		add_notef(
			k.c, conflicting.span, "its `call` methods return different types, so `%s.Result` names neither",
			type_name(k.c, type),
		)
	}
}

// The `Callable` application that `info(args)` is or composes on `type`, at any
// depth, as `interface_slots` flattens written slots (design.md "Interface
// bodies").
@(private = "file")
composed_callable :: proc(k: ^Checker, info: ^Interface_Info, args: []Generic_Arg, type: Type_Id) -> (^Interface_Info, []Generic_Arg) {
	if interface_is_callable(k.c, info) {
		if len(args) > 0 && args[0].is_type && args[0].type == type {
			return info, args
		}
		return nil, nil
	}
	if !step_into_interface(k) {
		return nil, nil
	}
	defer k.interface_depth -= 1
	saved := k.location
	defer k.location = saved
	enter_interface(k, info, args)
	for requirement in info.node.requirements {
		if composed, composed_args, valid := composed_application(k, requirement); valid {
			if found, found_args := composed_callable(k, composed, composed_args, type); found != nil {
				return found, found_args
			}
		}
	}
	return nil, nil
}

// ------------------------------------------------------------------ grants --

// design.md "Interface bodies": the `where` clauses whose bare bounds grant the
// code being checked what satisfied them. A body's are its own procedure's,
// and only while the code is in that body: a declaration elsewhere that its
// checking reaches is checked in its own scope and gets nothing.
granting_bounds :: proc(k: ^Checker) -> []Expr {
	if k.bounds_set {
		return k.bounds
	}
	literal := k.proc_literal
	if literal == nil || len(literal.where_clauses) == 0 || !in_own_body(k) {
		return nil
	}
	return literal.where_clauses
}

// Puts a declaration's signature or `where` clauses under the grant of its own
// bounds and of its block's subject's. The caller restores the grants returned.
enter_own_bounds :: proc(k: ^Checker, clauses: []Expr) -> (outer: Grants) {
	outer = k.body.grants
	k.body.bounds, k.body.bounds_set, k.body.subject = clauses, true, k.impl_type
	return
}

// Whether the code being checked is in the scopes of `k.proc_literal`'s body.
@(private = "file")
in_own_body :: proc(k: ^Checker) -> bool {
	for scope := k.scope; scope != nil; scope = scope.parent {
		if scope.owner_proc == rawptr(k.proc_literal) {
			return true
		}
	}
	return false
}

// design.md "Interface bodies": moves to where the bounds of the generic record
// whose `impl` member is being checked were written, under their grant, which
// the member has too: no instance exists that failed them. The caller restores
// `k.location`. A record's own location has no subject, so what is read there
// does not come back here.
@(private = "file")
enter_subject_bounds :: proc(k: ^Checker) -> (saved: Checker_Location, entered: bool) {
	if !k.bounds_set && (k.proc_literal == nil || !in_own_body(k)) {
		return
	}
	info := type_of(k.c, k.body.subject)
	if info == nil || info.instance_of == INVALID_SYMBOL {
		return
	}
	symbol := symbol_of(k.c, info.symbol)
	template := k.c.generic_templates[info.instance_of]
	if symbol == nil || symbol.decl == nil || symbol.def_scope == nil || template == nil || len(symbol.decl.values) == 0 {
		return
	}
	record, is_record := symbol.decl.values[0].(^Type_Record)
	if !is_record || len(record.where_clauses) == 0 {
		return
	}
	saved = enter_instance(k, template, symbol.def_scope)
	k.body.bounds, k.body.bounds_set = record.where_clauses, true
	return saved, true
}

// design.md "Interface bodies": a bare `where I(T)` bound grants the slots of
// `I` and of the applications it composes, each on its own subject, under the
// interface's visibility, which ordinary lookup in the body would reject.
required_slot_candidates :: proc(k: ^Checker, type: Type_Id, name: Identifier_Id) -> []Symbol_Id {
	if found := bound_slot_candidates(k, type, name); len(found) > 0 {
		return found
	}
	if saved, entered := enter_subject_bounds(k); entered {
		defer k.location = saved
		return bound_slot_candidates(k, type, name)
	}
	return nil
}

// The methods that met the slots `granting_bounds` grants here, each once, in
// temporary memory. Clearing the bounds guards recursion.
@(private = "file")
bound_slot_candidates :: proc(k: ^Checker, type: Type_Id, name: Identifier_Id) -> []Symbol_Id {
	bounds := granting_bounds(k)
	if len(bounds) == 0 {
		return nil
	}
	outer := k.body
	k.body.bounds, k.body.bounds_set = nil, true
	defer k.body = outer

	out := make([dynamic]Symbol_Id, 0, 1, context.temp_allocator)
	grant :: proc(out: ^[dynamic]Symbol_Id, method: Symbol_Id) {
		if method != INVALID_SYMBOL {
			append_unique(out, method)
		}
	}
	for clause in bounds {
		call, info := interface_call_of(k, clause)
		if info == nil || len(call.args) == 0 {
			continue
		}
		args, bound := bound_arguments(k, call, info)
		if !bound || !args[0].is_type {
			continue
		}
		// `Callable` states its slot by a built-in rule, so it grants `call`
		// itself, directly or composed: what `c(args)` in the constrained body
		// reaches.
		if identifier_text(k.c, name) == "call" {
			if callable, callable_args := composed_callable(k, info, args, type); callable != nil && len(callable_args) == 2 {
				method, _ := callable_call_method(k, callable, type, callable_args[1].type)
				grant(&out, method)
			}
		}
		if interface_is_callable(k.c, info) {
			continue
		}
		flattened := make([dynamic]Interface_Slot, 0, 4, context.temp_allocator)
		interface_slots(k, info, args, &flattened)
		for entry in flattened {
			// On the subject of the application that wrote the slot: `Real(T.Real)`
			// in `Scalar(T)` grants `abs` on `T.Real`, not on `T`.
			if entry.name == name && len(entry.args) > 0 && entry.args[0].is_type && entry.args[0].type == type {
				grant(&out, slot_target(k, entry, type))
			}
		}
	}
	return out[:]
}

// design.md "Interface bodies": the associated constant `type.name` that the
// application being checked, or a bare bound of this declaration, requires.
// Ordinary lookup has already failed.
required_associated_constant :: proc(k: ^Checker, type: Type_Id, name: Identifier_Id) -> (required: Required_Constant) {
	if k.requiring != nil {
		application_constant(k, k.requiring, k.requiring_args, type, name, &required)
		if k.in_slot && required.found == INVALID_SYMBOL {
			slot_constant(k, type, name, k.requiring.pkg, &required)
		}
	}
	bound_associated_constant(k, type, name, &required)
	if required.found == INVALID_SYMBOL {
		if saved, entered := enter_subject_bounds(k); entered {
			defer k.location = saved
			bound_associated_constant(k, type, name, &required)
		}
	}
	return
}

// What every requirement of one selector found: they must agree (design.md
// "Interface bodies"), so a member of another value is `conflicting`.
Required_Constant :: struct {
	found, conflicting: Symbol_Id,
}

@(private = "file")
add_required_constant :: proc(c: ^Compiler, required: ^Required_Constant, id: Symbol_Id) {
	if required.found == INVALID_SYMBOL {
		required.found = id
		return
	}
	a, b := symbol_of(c, required.found), symbol_of(c, id)
	agree := a.kind == b.kind && a.type == b.type &&
		(a.kind == .Type || const_key_text(c, a.const_value) == const_key_text(c, b.const_value))
	if !agree && required.conflicting == INVALID_SYMBOL {
		required.conflicting = id
	}
}

// Says so when `type.name` names nothing because the constraints here require
// members of that name that differ.
report_conflicting_constants :: proc(k: ^Checker, type: Type_Id, name: Identifier_Id, span: Span) -> bool {
	required := required_associated_constant(k, type, name)
	if required.conflicting == INVALID_SYMBOL {
		return false
	}
	errorf(
		k.c, span, "L0408", "`%s.%s` is ambiguous: the constraints here require members of that name that differ",
		type_name(k.c, type), identifier_text(k.c, name),
	)
	add_notef(k.c, symbol_of(k.c, required.found).span, "one is declared here")
	add_notef(k.c, symbol_of(k.c, required.conflicting).span, "and another here")
	return true
}

// The associated constants `granting_bounds` grants here.
@(private = "file")
bound_associated_constant :: proc(k: ^Checker, type: Type_Id, name: Identifier_Id, required: ^Required_Constant) {
	for clause in granting_bounds(k) {
		call, info := interface_call_of(k, clause)
		if info == nil || interface_is_callable(k.c, info) || !interface_names_constant(k, info, name) {
			continue
		}
		// The bound's arguments are read where it is written, without its grant.
		outer := k.body
		k.body.bounds, k.body.bounds_set, k.body.requiring = nil, true, nil
		args, bound := bound_arguments(k, call, info)
		k.body = outer
		if bound {
			application_constant(k, info, args, type, name, required)
		}
	}
}

// Whether `info` or an interface it composes writes a requirement `X.name -> R`,
// read from the syntax alone so a failed lookup costs little.
@(private = "file")
interface_names_constant :: proc(k: ^Checker, info: ^Interface_Info, name: Identifier_Id) -> bool {
	visited := make(map[Symbol_Id]bool, 8, context.temp_allocator)
	return composition_names_constant(k, info, name, &visited)
}

@(private = "file")
composition_names_constant :: proc(k: ^Checker, info: ^Interface_Info, name: Identifier_Id, visited: ^map[Symbol_Id]bool) -> bool {
	visited[info.symbol] = true
	saved := k.location
	defer k.location = saved
	enter_interface(k, info, nil)
	for requirement in info.node.requirements {
		if requirement.kind == .Slot {
			continue
		}
		if selector, is_selector := requirement.expr.(^Expr_Selector); is_selector && requirement.result != nil {
			if name_identifier(k.c, selector.name) == name {
				return true
			}
			continue
		}
		if composed := composed_interface_of(k, requirement); composed != nil && !visited[composed.symbol] {
			if composition_names_constant(k, composed, name, visited) {
				return true
			}
		}
	}
	return false
}

// The associated constant `type.name` a slot of an interface in `owner_pkg` would
// find, as `slot_candidates` finds its method. Whether there is one.
@(private = "file")
slot_constant :: proc(k: ^Checker, type: Type_Id, name: Identifier_Id, owner_pkg: Package_Id, required: ^Required_Constant) -> bool {
	for candidate in slot_candidates(k, type, name, owner_pkg) {
		if sym := symbol_of(k.c, candidate); sym != nil && (sym.kind == .Const || sym.kind == .Type) {
			add_required_constant(k.c, required, candidate)
			return true
		}
	}
	return false
}

// The member a requirement `X.name -> R` of `info(args)`, or of an application
// it composes, requires of `type`, as `slot_candidates` finds a slot's.
@(private = "file")
application_constant :: proc(
	k: ^Checker, info: ^Interface_Info, args: []Generic_Arg, type: Type_Id, name: Identifier_Id, required: ^Required_Constant,
) {
	if interface_is_callable(k.c, info) || !interface_names_constant(k, info, name) || !step_into_interface(k) {
		return
	}
	defer k.interface_depth -= 1
	saved := k.location
	defer k.location = saved
	enter_interface(k, info, args)

	// The application's own requirements first. A composed argument that names
	// what one of them found would compose again, so it is then left out.
	own: for requirement in info.node.requirements {
		if requirement.kind == .Slot || requirement.result == nil || len(requirement.bindings) > 0 {
			continue
		}
		selector, is_selector := requirement.expr.(^Expr_Selector)
		if !is_selector || name_identifier(k.c, selector.name) != name {
			continue
		}
		if resolve_type_syntax(k, clone_expr(k.c, selector.operand)) != type {
			continue
		}
		if slot_constant(k, type, name, info.pkg, required) {
			k.body = {}
			break own
		}
	}
	for requirement in info.node.requirements {
		if composed, composed_args, valid := composed_application(k, requirement); valid {
			application_constant(k, composed, composed_args, type, name, required)
		}
	}
}
