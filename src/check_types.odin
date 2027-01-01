// Type syntax: resolving a written type, the finite-size check every declared
// type passes, and the diagnostics for a type that does not resolve.
// Declarations and signatures are in `check.odin`.
package lokec

import "core:slice"
import "core:strings"

// ------------------------------------------------------- finite size --

check_declaration_size :: proc(k: ^Checker, d: ^Decl) {
	if len(d.symbols) != 1 || d.symbols[0] == INVALID_SYMBOL {
		return
	}
	symbol := symbol_of(k.c, d.symbols[0])
	if symbol == nil {
		return
	}
	// An anonymous type past the maximum has no span of its own, so each is
	// measured here where its declaration can say where it is.
	if symbol.kind == .Proc && !symbol.generic {
		if info := type_of(k.c, symbol.proc_type); info != nil {
			for parameter in info.parameters {
				type_size(k.c, parameter, symbol.span)
			}
			type_size(k.c, info.result, symbol.span)
		}
	}
	if symbol.kind == .Const && len(d.values) == 1 {
		// An alias of an array or an anonymous record, which nothing else may
		// measure. Every record has its fields, so the alias can be checked early.
		#partial switch _ in d.values[0] {
		case ^Type_Array, ^Type_Anon_Record, ^Type_Anon_Union:
			type_size(k.c, const_type_value(k, d.symbols[0]), symbol.span)
		}
	}
	if symbol.kind != .Type {
		return
	}
	if check_finite_size(k, symbol.type) {
		// A field past the maximum is reported at its own span, and then the
		// whole type, which also measures a union or a distinct type nothing
		// else asks the size of.
		if info := type_of(k.c, symbol.type); info.kind == .Struct {
			for field in info.fields {
				if sym := symbol_of(k.c, field); sym != nil {
					type_size(k.c, sym.type, sym.span)
				}
			}
		}
		type_size(k.c, symbol.type, symbol.span)
	}
	check_union_zero_payload(k, symbol.type, d.attributes)
}

// Reports a type that contains itself by value.
check_finite_size :: proc(k: ^Checker, type: Type_Id) -> bool {
	walk := Size_Walk{reports = true}
	return walk_finite_size(k.c, &walk, type)
}

// Whether `type` holds no value of itself. Its declaration is what reports one that
// does, and may not have been checked yet: a constant is folded where it is needed.
size_is_finite :: proc(c: ^Compiler, type: Type_Id) -> bool {
	walk: Size_Walk
	return walk_finite_size(c, &walk, type)
}

@(private = "file")
Size_Walk :: struct {
	// Off, a cycle is only answered, and left for the walk that reports it.
	reports:    bool,
	path:       [dynamic]Type_Id,
	// The walk reached a record still resolving its fields, so the answer is not
	// cached.
	incomplete: bool,
	// The types it has been through without an answer to cache.
	open:       map[Type_Id]bool,
}

// Walks value edges only, since a pointer breaks a containment cycle.
@(private = "file")
walk_finite_size :: proc(c: ^Compiler, walk: ^Size_Walk, type: Type_Id) -> bool {
	info := type_of(c, type)
	if info == nil {
		return true
	}
	switch info.size_state {
	case .Finite:
		return true
	case .Cyclic:
		return false
	case .Checking:
		if walk.reports {
			report_size_cycle(c, walk.path[:], type)
			info.size_state = .Cyclic
		}
		return false
	case .Unchecked:
	}

	#partial switch info.kind {
	case .Struct, .Array, .Distinct, .Union:
	case:
		info.size_state = .Finite
		return true
	}
	// A generic instance whose fields are still resolving is walked again once
	// they have; an answer through it now would be cached from a partial record.
	if record_resolving(c, info) {
		walk.incomplete = true
		return true
	}
	// This walk went through it already and found no cycle; going again at each
	// place that holds it would take time exponential in the nesting.
	if walk.open[type] {
		walk.incomplete = true
		return true
	}
	outer_incomplete := walk.incomplete
	walk.incomplete = false

	info.size_state = .Checking
	walk.path.allocator, walk.open.allocator = context.temp_allocator, context.temp_allocator
	append(&walk.path, type)
	defer pop(&walk.path)

	ok := true
	for part in type_parts(c, info) {
		if part != INVALID_TYPE && !walk_finite_size(c, walk, part) {
			ok = false
			if !walk.reports {
				break
			}
		}
	}
	// Reacquired: the walk may have grown the type store.
	info = type_of(c, type)
	switch {
	case !ok:
		info.size_state = walk.reports ? .Cyclic : .Unchecked
	case walk.incomplete:
		info.size_state = .Unchecked
		walk.open[type] = true
	case:
		info.size_state = .Finite
	}
	walk.incomplete ||= outer_incomplete
	return ok
}

// A record or a distinct type whose parts are still being resolved: its declaration
// signature is on the stack.
record_resolving :: proc(c: ^Compiler, info: ^Type_Info) -> bool {
	return info.kind in DECLARED_KINDS && type_resolving(c, info)
}

// A record or an enum whose members are still being resolved.
type_resolving :: proc(c: ^Compiler, info: ^Type_Info) -> bool {
	sym := symbol_of(c, info.symbol)
	return sym != nil && sym.decl != nil && sym.decl.sig_state == .Checking
}

// design.md "Built-in procedures": a type's own definition cannot ask what the rest of
// that definition decides. `what` names the question.
report_own_definition :: proc(k: ^Checker, span: Span, type: Type_Id, what: string) {
	note_unfinished(k.c)
	errorf(k.c, span, "L0364", "`%s` asks about `%s` inside the definition of `%s`", what, type_name(k.c, type), type_name(k.c, type))
}

// `path` led to `closing`, which is on it. The cycle is told from a type the program
// declares, and reported there: `Option` is no place to break one.
@(private = "file")
report_size_cycle :: proc(c: ^Compiler, path: []Type_Id, closing: Type_Id) {
	first, _ := slice.linear_search(path, closing)
	cycle := path[first:]
	head := 0
	for type, index in cycle {
		sym := symbol_of(c, type_of(c, type).symbol)
		if sym != nil && sym.decl != nil && !is_bundled_key(package_of(c, sym.pkg).key) {
			head = index
			break
		}
	}
	names := make([dynamic]string, 0, len(cycle) + 1, context.temp_allocator)
	for offset in 0 ..= len(cycle) {
		append(&names, type_name(c, cycle[(head + offset) % len(cycle)]))
	}
	errorf(
		c, symbol_of(c, type_of(c, cycle[head]).symbol).decl.span, "L0364", "`%s` contains itself by value: %s",
		names[0], strings.join(names[:], " -> ", context.temp_allocator),
	)
	add_notef(c, NO_SPAN, "an owned value of its own type is held through a box, as in `Option(Box(%s))`", names[0])
}

concat :: proc(c: ^Compiler, parts: ..string) -> string {
	return strings.concatenate(parts, c.semantic_allocator)
}

// ---------------------------------------------------------- type syntax --

// Records what type syntax denotes.
@(private = "file")
denote :: proc(base: ^Expr_Base, type: Type_Id) -> Type_Id {
	base.denoted_type = type
	base.resolution.kind = .Type
	return type
}

// Resolves written type syntax, reporting what `resolve_type_syntax` left silent.
// No syntax is no type, and nothing to report.
resolve_type_reporting :: proc(k: ^Checker, syntax: Expr) -> Type_Id {
	if syntax == nil {
		return INVALID_TYPE
	}
	mark := len(k.c.diagnostics)
	resolved := resolve_type_syntax(k, syntax)
	if resolved == INVALID_TYPE && !own_errors_since(k.c, mark) {
		report_unresolved_type(k, syntax)
	}
	return resolved
}

// The type `e` names where a type or an expression may be written: type
// syntax, or another constant `type` expression such as `A if WIDE else B`
// (design.md "`type` and `typeid`"). `checked` is false when the reading
// reported an error; an expression that names no type is left checked.
resolve_type_expression :: proc(k: ^Checker, e: Expr) -> (type: Type_Id, checked: bool) {
	// The type reading comes first. It is silent for non-type syntax, so an
	// error means broken type syntax, which the value reading would report again.
	mark := len(k.c.diagnostics)
	if denoted := resolve_type_syntax(k, e); denoted != INVALID_TYPE {
		return denoted, true
	}
	if own_errors_since(k.c, mark) || check_single_expr(k, e) == INVALID_TYPE {
		return INVALID_TYPE, false
	}
	base := expr_base(e)
	return base.value_category == .Type ? base.denoted_type : INVALID_TYPE, true
}

// The type argument of a predeclared application such as `Box(T)`, as one of a
// declared generic type is read (`bind_record_argument`).
resolve_type_argument :: proc(k: ^Checker, e: Expr) -> Type_Id {
	type, checked := resolve_type_expression(k, e)
	if type == INVALID_TYPE && checked {
		errorf(k.c, expr_span(e), "L0432", "a generic `type` parameter needs a type argument")
	}
	return type
}

resolve_type_syntax :: proc(k: ^Checker, syntax: Expr) -> Type_Id {
	#partial switch value in syntax {
	case ^Expr_Ident:
		symbol_id := lookup_symbol(k.scope, identifier_of(k.c, value))
		// A template names no type on its own.
		if symbol_is_generic(k, symbol_id) {
			return INVALID_TYPE
		}
		if symbol := symbol_of(k.c, symbol_id); symbol != nil && symbol.kind == .Type {
			resolve_symbol_signature_in_place(k, symbol_id)
			value.symbol = symbol_id
			return mark_denotes_type(&value.base, symbol_of(k.c, symbol_id).type, symbol_id)
		}
		// A type alias is a constant whose value is a type: `Alias :: u32`.
		if named := const_type_value(k, symbol_id); named != INVALID_TYPE {
			value.symbol = symbol_id
			return mark_denotes_type(&value.base, named, symbol_id)
		}

	case ^Expr_Selector:
		// `pkg.Point`.
		if ident, alias, is_alias := selector_package_alias(k, value); is_alias {
			check_package_selector(k, value, ident, alias, false)
			return value.value_category == .Type ? value.denoted_type : INVALID_TYPE
		}
		// An associated type, `Countdown.Iterator`.
		return resolve_associated_type(k, value)

	case ^Type_Pointer, ^Type_C_Pointer, ^Type_Slice, ^Type_Dynamic_Array, ^Type_Array, ^Type_Map:
		return resolve_composite_type(k, syntax)

	case ^Type_Distinct:
		// A fresh identity; a named one got its shell in `prepare_package`.
		if value.denoted_type == INVALID_TYPE {
			element := resolve_distinct_element(k, value)
			value.denoted_type = new_type(k.c, Type_Info {
				kind = .Distinct,
				element = element,
				site = Type_Site{lookup_package(k), value.span, k.scope},
			})
		}
		return denote(&value.base, value.denoted_type)

	case ^Type_Record:
		if value.denoted_type == INVALID_TYPE {
			value.denoted_type = reject_in_place_record(k, value)
		}
		return denote(&value.base, value.denoted_type)

	case ^Type_Anon_Record:
		if value.denoted_type == INVALID_TYPE {
			value.denoted_type = resolve_anon_record(k, value)
		}
		return denote(&value.base, value.denoted_type)

	case ^Type_Anon_Union:
		if value.denoted_type == INVALID_TYPE {
			value.denoted_type = resolve_anon_union(k, value)
		}
		return denote(&value.base, value.denoted_type)

	case ^Type_Enum:
		if value.denoted_type == INVALID_TYPE {
			// design.md "Enumerations": every one has a name.
			errorf(
				k.c, value.span, "L0717",
				"an `enum` type is declared, `Name :: enum {{ ... }}`, not written in place",
			)
			value.denoted_type = new_type(k.c, Type_Info{kind = .Enum})
			resolve_enum_members(k, value.denoted_type, value)
		}
		return denote(&value.base, value.denoted_type)

	case ^Type_Interface:
		// design.md "Interfaces as reusable constraints": declared, and never a value's type.
		errorf(
			k.c, value.span, "L0717",
			"an `interface` is declared, `Name :: interface(...) {{ ... }}`, not written in place",
		)

	case ^Type_Proc:
		return resolve_proc_type(k, value)

	case ^Type_Dyn:
		// `dyn Interface(args...)`, without the subject parameter.
		if value.denoted_type != INVALID_TYPE {
			return value.denoted_type
		}
		return denote(&value.base, resolve_dyn_type(k, value))

	case ^Type_Type:
		return denote(&value.base, TYPE_TYPE)

	case ^Type_Poly:
		// Inside an instance, `$E` is bound in the instance scope.
		bound := lookup_symbol(k.scope, name_identifier(k.c, value.name))
		if sym := symbol_of(k.c, bound); sym != nil && sym.kind == .Type {
			return mark_denotes_type(&value.base, sym.type, bound)
		}

	case ^Expr_Call:
		return resolve_call_type(k, value)
	}
	return INVALID_TYPE
}

// What a bare name in type syntax stands for, read off the declarations as they
// are written, with none of them resolved or evaluated: `nominal` is a nominal
// type's symbol, or else `value` is what the last alias on the way is declared
// as, in `scope`. `named` is the symbol the name itself binds, and
// `INVALID_SYMBOL` says the name is neither.
Shell_Name :: struct {
	named, nominal: Symbol_Id,
	value:          Expr,
	scope:          ^Scope,
}

// Bounds the aliases followed, so aliases naming each other end; they are
// reported where they are checked.
MAX_SHELL_ALIASES :: 16

shell_name_target :: proc(k: ^Checker, ident: ^Expr_Ident, hops := 0) -> Shell_Name {
	named := lookup_symbol(k.scope, identifier_of(k.c, ident))
	id := named
	for _ in hops ..< MAX_SHELL_ALIASES {
		sym := symbol_of(k.c, id)
		if sym == nil {
			break
		}
		if sym.kind == .Type {
			if sym.type == INVALID_TYPE || symbol_is_generic(k, id) {
				break
			}
			return {named = named, nominal = id}
		}
		if sym.kind != .Const || sym.decl == nil || sym.def_scope == nil || len(sym.decl.names) != 1 || sym.decl.declared_type != nil {
			break
		}
		value := decl_value(sym.decl)
		target, is_name := value.(^Expr_Ident)
		if !is_name {
			return {named = named, nominal = INVALID_SYMBOL, value = value, scope = sym.def_scope}
		}
		id = lookup_symbol(sym.def_scope, identifier_of(k.c, target))
	}
	return {named = INVALID_SYMBOL, nominal = INVALID_SYMBOL}
}

// What type syntax denotes, where finding out resolves no declaration: the name
// of a nominal type, or of an alias followed as it is written, under pointers,
// slices, dynamic arrays, maps, and arrays of a literal length. `INVALID_TYPE`
// for any other syntax, which `resolve_type_syntax` resolves.
//
// A record named this way is its shell: its fields stay unresolved, so nothing
// here instantiates a generic or asks a bound. An `impl` subject is read this
// way while a package's blocks are still being declared (`declare_impl_block`).
resolve_type_shell :: proc(k: ^Checker, syntax: Expr, hops := 0) -> Type_Id {
	ident, is_ident := syntax.(^Expr_Ident)
	if !is_ident {
		return resolve_composite_type(k, syntax, shell = true, hops = hops)
	}
	target := shell_name_target(k, ident, hops)
	type := INVALID_TYPE
	switch {
	case target.nominal != INVALID_SYMBOL:
		type = symbol_of(k.c, target.nominal).type
	case target.value != nil:
		saved := k.scope
		k.scope = target.scope
		type = resolve_type_shell(k, target.value, hops + 1)
		k.scope = saved
	}
	if type == INVALID_TYPE {
		return INVALID_TYPE
	}
	ident.symbol = target.named
	return mark_denotes_type(&ident.base, type, target.named)
}

// Whether type syntax may be a way to write `type`, read off the syntax as
// `resolve_type_shell` reads it, with no declaration resolved. False only where
// the two cannot agree: a slice's syntax and a pointer, a nominal type's name
// and another type, an application of one generic type and an instance of
// another. Whatever only resolving could tell, as an array's length, a
// procedure type's parameters, or what a call computes, may be.
//
// A lookup of a type's members asks this of the `impl` subjects still to be
// declared (`declare_impl_blocks_on`).
type_syntax_may_denote :: proc(k: ^Checker, syntax: Expr, type: Type_Id, hops := 0) -> bool {
	info := type_of(k.c, type)
	if info == nil {
		return false
	}
	#partial switch value in syntax {
	case ^Expr_Ident:
		target := shell_name_target(k, value, hops)
		switch {
		case target.nominal != INVALID_SYMBOL:
			return symbol_of(k.c, target.nominal).type == type
		case target.value != nil:
			saved := k.scope
			k.scope = target.scope
			defer k.scope = saved
			return type_syntax_may_denote(k, target.value, type, hops + 1)
		}

	case ^Type_Pointer:
		return info.kind == .Pointer && info.mutable == value.mutable && type_syntax_may_denote(k, value.elem, info.element, hops)

	case ^Type_C_Pointer:
		return info.kind == .C_Pointer && type_syntax_may_denote(k, value.elem, info.element, hops)

	case ^Type_Slice:
		return info.kind == .Slice && info.mutable == value.mutable && type_syntax_may_denote(k, value.elem, info.element, hops)

	case ^Type_Dynamic_Array:
		return info.kind == .Dynamic_Array && type_syntax_may_denote(k, value.elem, info.element, hops)

	case ^Type_Array:
		return info.kind == .Array && type_syntax_may_denote(k, value.elem, info.element, hops)

	case ^Type_Map:
		return info.kind == .Map && type_syntax_may_denote(k, value.key, info.key, hops) &&
		       type_syntax_may_denote(k, value.value, info.element, hops)

	case ^Type_Proc:
		return info.kind == .Proc

	case ^Type_Anon_Record:
		return info.anonymous_record

	case ^Type_Anon_Union:
		return info.anonymous_union

	case ^Type_Dyn:
		return info.kind == .Dyn

	case ^Expr_Call:
		// `Table(string, int)` denotes an instance of `Table` with those arguments.
		// An alias's application, or a call that computes a type, may denote any.
		template := generic_template_of_callee(k, value.callee, {.Record})
		if template == nil {
			return true
		}
		if info.instance_of != template.symbol || len(info.instance_args) != len(value.args) {
			return false
		}
		for arg, index in value.args {
			if given := info.instance_args[index]; given.is_type && !type_syntax_may_denote(k, arg.value, given.type, hops) {
				return false
			}
		}
	}
	return true
}

// The type pointer, slice, dynamic-array, array, or map syntax denotes, built
// from its elements: each resolved by `resolve_type_syntax`, or, with `shell`,
// read by `resolve_type_shell`, which also takes an array's length only as a
// literal. `INVALID_TYPE` for any other syntax.
//
// `[?]T` takes its length from the literal it types, which `check_composite`
// fills in; on its own it has none.
@(private = "file")
resolve_composite_type :: proc(k: ^Checker, syntax: Expr, shell := false, hops := 0) -> Type_Id {
	element_of :: proc(k: ^Checker, syntax: Expr, shell: bool, hops: int) -> Type_Id {
		return shell ? resolve_type_shell(k, syntax, hops) : resolve_type_syntax(k, syntax)
	}
	#partial switch value in syntax {
	case ^Type_Pointer:
		if element := element_of(k, value.elem, shell, hops); element != INVALID_TYPE {
			return denote(&value.base, pointer_to(k.c, element, value.mutable))
		}

	case ^Type_C_Pointer:
		if element := element_of(k, value.elem, shell, hops); element != INVALID_TYPE {
			return denote(&value.base, c_pointer_to(k.c, element))
		}

	case ^Type_Slice:
		if element := element_of(k, value.elem, shell, hops); element != INVALID_TYPE {
			return denote(&value.base, slice_of(k.c, element, value.mutable))
		}

	case ^Type_Dynamic_Array:
		if element := element_of(k, value.elem, shell, hops); element != INVALID_TYPE {
			return denote(&value.base, dynamic_array_of(k.c, element))
		}

	case ^Type_Array:
		// A named length is a constant to evaluate, which can resolve anything.
		if literal, is_literal := value.length.(^Expr_Literal); shell && (!is_literal || literal.kind != .Int) {
			return INVALID_TYPE
		}
		element := element_of(k, value.elem, shell, hops)
		if element == INVALID_TYPE || value.length == nil {
			return INVALID_TYPE
		}
		if value.denoted_type != INVALID_TYPE {
			return value.denoted_type
		}
		length, counted := constant_count(k, value.length, "an array length", "L0384")
		if !counted && expr_base(value.length).value_category == .Type {
			add_notef(k.c, NO_SPAN, "a map is written `map[Key]Value`")
		}
		return counted ? denote(&value.base, array_of(k.c, element, length)) : INVALID_TYPE

	case ^Type_Map:
		// A shell read stops at a key it cannot read; a resolution reports both.
		key := element_of(k, value.key, shell, hops)
		if shell && key == INVALID_TYPE {
			return INVALID_TYPE
		}
		element := element_of(k, value.value, shell, hops)
		if key != INVALID_TYPE && element != INVALID_TYPE {
			return denote(&value.base, map_of(k.c, key, element))
		}
	}
	return INVALID_TYPE
}

// A written `[N]E` length or `Simd(T, N)` lane count: a constant, or `$N` bound
// inside an instance. An unbound `$N` reports nothing here; `report_unresolved_type`
// names it.
constant_count :: proc(k: ^Checker, written: Expr, what, code: string) -> (u64, bool) {
	finding := pause_finding_instances(k.c)
	defer k.c.finding_instances = finding
	folded: Const_Value
	type: Type_Id
	if poly, is_poly := written.(^Type_Poly); is_poly {
		bound := symbol_of(k.c, lookup_symbol(k.scope, name_identifier(k.c, poly.name)))
		if bound == nil || bound.kind != .Const {
			return 0, false
		}
		folded, type = bound.const_value, bound.type
	} else {
		if check_single_expr(k, written, TYPE_INT) == INVALID_TYPE {
			return 0, false
		}
		evaluated: bool
		folded, evaluated = require_const(k, written, what, code)
		if !evaluated {
			return 0, false
		}
		type = expr_base(written).type
	}
	// An enum is closed, so its constant's backing integer is no count, as it is no
	// index.
	if folded.kind != .Integer || type_is_enum(k.c, type) {
		errorf(k.c, expr_span(written), code, "%s must be a constant integer", what)
		return 0, false
	}
	count, fits := bi_to_i64(k.c, folded.integer)
	if !fits || count < 0 {
		errorf(k.c, expr_span(written), code, "%s must be a non-negative constant", what)
		return 0, false
	}
	return u64(count), true
}

// design.md "Structs", "Unions": a declaration's value only. The type is still
// made, once, so its uses report nothing more.
@(private = "file")
reject_in_place_record :: proc(k: ^Checker, value: ^Type_Record) -> Type_Id {
	is_struct := value.kind == .Struct
	keyword := is_struct ? "struct" : "union"
	errorf(
		k.c, value.span, "L0717",
		"a `%s` type is declared, `Name :: %s {{ ... }}`, not written in place",
		keyword, keyword,
	)
	add_notef(
		k.c, value.span, "a %s written in place is an anonymous %s, `%s`",
		is_struct ? "record" : "union", is_struct ? "record" : "union",
		is_struct ? "(x: int, y: int)" : "(a: int | b: bool)",
	)
	validate_record_attributes(k, value)
	type := new_type(k.c, Type_Info{kind = is_struct ? Type_Kind.Struct : Type_Kind.Union, move_only = value.move_only})
	resolve_record_body(k, type, value)
	return type
}

// `proc(...) -> R`. A clean answer is kept: one with diagnostics may have been
// rolled back, so it is reported again by the check that commits.
@(private = "file")
resolve_proc_type :: proc(k: ^Checker, value: ^Type_Proc) -> Type_Id {
	if value.denoted_type != INVALID_TYPE {
		return value.denoted_type
	}
	reported := k.c.error_count
	validate_param_attributes(k, value.params)
	builder := procedure_type_builder(len(value.params))
	generic := in_generic_signature(k)
	for parameter, position in value.params {
		count := max(len(parameter.names), 1)
		if parameter.type == nil {
			// A procedure type has no receiver to take a type from.
			name := len(parameter.names) > 0 ? parameter.names[0].name.text : "value"
			if parameter.default == nil && parameter.mode == .Value {
				// A bare word was meant as the type.
				errorf(
					k.c, parameter.span, "L0697",
					"`%s` is a parameter name here, not a type: a procedure type is written `proc(value: %s)`",
					name, name,
				)
			} else {
				errorf(
					k.c, parameter.span, "L0697",
					"a parameter of a procedure type needs a written type, as in `proc(%s: T)`", name,
				)
			}
		}
		written := resolve_type_reporting(k, parameter.type)
		for name_index in 0 ..< count {
			checked := check_signature_parameter(
				k, value.params, position, name_index, written, generic, in_foreign = false,
			)
			append_signature_parameter(&builder, checked)
		}
	}
	result_type, result_inout := resolve_signature_result(k, value.result)
	check_signature_convention(
		k, value.convention, builder.params[:], builder.modes[:], nil, result_type, result_inout, value.span,
	)
	type := intern_built_proc_type(k.c, &builder, result_type, result_inout, value.convention)
	if k.c.error_count == reported {
		value.denoted_type = type
	}
	value.resolution.kind = .Type
	return type
}

// A predeclared type constructor's application, `Simd(f32, 4)`, `Range(int)` or
// `Box(Node)` (design.md "SIMD vectors", "Ranges", and "Owned values"), resolved
// once and cached on the call. False when the callee is none of them; the type is
// INVALID_TYPE when the application was rejected.
resolve_predeclared_application :: proc(k: ^Checker, v: ^Expr_Call) -> (type: Type_Id, predeclared: bool) {
	build: proc(k: ^Checker, v: ^Expr_Call) -> Type_Id
	switch {
	case predeclared_callee(k, v.callee, "Simd"):  build = resolve_simd_application
	case predeclared_callee(k, v.callee, "Range"): build = resolve_range_application
	case predeclared_callee(k, v.callee, "Box"):   build = resolve_box_application
	case:                                          return INVALID_TYPE, false
	}
	if v.denoted_type == INVALID_TYPE {
		v.denoted_type = build(k, v)
		if v.denoted_type != INVALID_TYPE {
			v.resolution.kind = .Type
			v.value_category = .Type
		}
	}
	return v.denoted_type, true
}

// A call in type position: a predeclared type constructor, a generic application,
// or a procedure that computes a type.
@(private = "file")
resolve_call_type :: proc(k: ^Checker, value: ^Expr_Call) -> Type_Id {
	if type, predeclared := resolve_predeclared_application(k, value); predeclared {
		return type
	}
	// `Index_Type(1000)`: a call that computes a type (design.md "`type` and
	// `typeid`"), checked as the expression it also is and folded there. Any
	// other call names none, and its receiver or argument position checks it once.
	if callee, subject := type_call_callee(k, value.callee); callee_may_compute_type(k, callee, subject) {
		if value.denoted_type == INVALID_TYPE {
			check_expr(k, value)
		}
		return value.denoted_type
	}
	// design.md "Parametric aliases": `Status(int)` denotes its body's type.
	if alias := generic_template_of_callee(k, value.callee, {.Alias}); alias != nil {
		return resolve_alias_application(k, value, alias)
	}
	// `Table(string, int)`: a generic application in type position.
	template := generic_template_of_callee(k, value.callee, {.Record})
	if template == nil {
		return INVALID_TYPE
	}
	if value.denoted_type != INVALID_TYPE {
		return value.denoted_type
	}
	return instantiate_record_application(k, value, template)
}

// What a call in type position calls: a name, plain or package-qualified, or
// an associated procedure, `Record.Make(...)`, with the type it is a member of.
@(private = "file")
type_call_callee :: proc(k: ^Checker, callee: Expr) -> (id: Symbol_Id, subject: Type_Id) {
	if id = named_callee_symbol(k, callee); id != INVALID_SYMBOL {
		return
	}
	selector, is_selector := callee.(^Expr_Selector)
	if !is_selector {
		return
	}
	// Silent when the operand is a value: a method call computes no type.
	if subject = resolve_type_syntax(k, selector.operand); subject != INVALID_TYPE {
		id = find_member(k, subject, name_identifier(k.c, selector.name))
	}
	return
}

// Whether a call of `id` may compute a type, so type position checks it: a
// procedure returning `type`, one whose signature is still resolving, a generic
// one, `type_of`, or a group with such a member. A call of any other
// procedure is left unchecked, so a silent type lookup reports nothing.
@(private = "file")
callee_may_compute_type :: proc(k: ^Checker, id: Symbol_Id, subject: Type_Id) -> bool {
	if template := generic_template_for(k, id); template != nil {
		return template.kind == .Procedure
	}
	sym := symbol_of(k.c, id)
	if sym == nil {
		return false
	}
	#partial switch sym.kind {
	case .Proc:
		sym = member_with_signature(k, id, subject)
		return (sym.decl != nil && sym.decl.sig_state != .Checked) || compile_time_only_procedure(k.c, sym)
	case .Proc_Group:
		sym = member_with_signature(k, id, subject)
		for member in sym.members {
			if callee_may_compute_type(k, member, subject) {
				return true
			}
		}
	case .Builtin:
		return sym.builtin == .Type_Of
	}
	return false
}

// `Type.Member` where the member is an associated type. Silent when the operand
// is not a type or the member is not one, so an ordinary value selection is
// still free to mean what it means.
@(private = "file")
resolve_associated_type :: proc(k: ^Checker, value: ^Expr_Selector) -> Type_Id {
	subject := resolve_type_syntax(k, value.operand)
	if subject == INVALID_TYPE {
		return INVALID_TYPE
	}
	member := find_member(k, subject, intern_identifier(k.c, value.name.text))
	sym := symbol_of(k.c, member)
	if sym == nil {
		return INVALID_TYPE
	}
	denoted := sym.kind == .Type ? sym.type : const_type_value(k, member, subject)
	if denoted == INVALID_TYPE {
		return INVALID_TYPE
	}
	return mark_denotes_type(&value.base, denoted, member)
}

// An invariant guard: every construct is compiled or has its own diagnostic,
// so reaching this is a compiler defect.
unsupported_construct :: proc(k: ^Checker, span: Span) {
	errorf(
		k.c,
		span,
		"L0350",
		"this construct parses, but the checker has no rule for it; this is a compiler defect",
	)
}

// Whether a type may be used for runtime storage, reported once per declaration.
gate_type :: proc(k: ^Checker, type: Type_Id, span: Span) -> bool {
	if type == INVALID_TYPE {
		return false
	}
	if !type_is_supported(k.c, type) {
		// design.md "Interfaces as reusable constraints".
		if interface := interface_component(k.c, type); interface != INVALID_TYPE {
			name := type_name(k.c, interface)
			info := interface_info_for(k, type_of(k.c, interface).symbol)
			more := info != nil && len(info.params) > 1
			if info != nil && dyn_compatible(k, info) {
				errorf(
					k.c, span, "L0441", "`%s` is an interface, not the type of a value; `dyn %s%s` is a view of any value that satisfies it",
					name, name, more ? "(...)" : "",
				)
			} else {
				errorf(
					k.c, span, "L0441", "`%s` is an interface, not the type of a value; a generic procedure bounds its `$T` by it, with `where %s(T%s)`",
					name, name, more ? ", ..." : "",
				)
			}
			return false
		}
		// A component that never resolved was already reported.
		if type_mentions_invalid(k.c, type) {
			return false
		}
		// A descriptor is unsupported on purpose, not by omission, so say which.
		if offender := compile_time_only_component(k.c, type); offender != INVALID_TYPE {
			report_compile_time_only(k, offender, span)
		} else {
			unsupported_construct(k, span)
		}
		return false
	}
	// design.md "Maps": key policies are settled where the map type is named.
	return require_nested_map_key_policies(k, type, span)
}

// Whether `e`, which is no type syntax, is a constant expression that names a type all
// the same, as a field descriptor's `type` is (design.md "`type` and `typeid`").
@(private = "file")
computes_type :: proc(k: ^Checker, e: Expr) -> bool {
	probe := begin_probe(k.c)
	defer end_probe(k.c, probe)
	type, _ := resolve_type_expression(k, clone_expr(k.c, e))
	return type != INVALID_TYPE
}

// Says why a written type did not resolve, for the paths where
// `resolve_type_syntax` reported nothing itself.
report_unresolved_type :: proc(k: ^Checker, syntax: Expr) {
	// The parser already reported it: an error node, or a shape it marked,
	// such as `[1]proc(x: int) -> int{one}`, a type around a procedure
	// literal, whose components would otherwise be reported again.
	if _, is_error := syntax.(^Expr_Error); is_error || expr_has_error(syntax) {
		return
	}
	#partial switch value in syntax {
	case ^Expr_Ident:
		report_unresolved_name(k, value)

	case ^Expr_Call:
		report_unresolved_call(k, value)

	case ^Type_Dyn:
		// `resolve_dyn_type` says why itself, perhaps in a report now held aside.
		if !any_error_reported(k.c) {
			unsupported_construct(k, value.span)
		}

	case ^Type_Poly:
		errorf(k.c, value.span, "L0437", "`$%s` is not bound here", value.name.text)

	case ^Expr_Selector:
		if computes_type(k, value) {
			written := source_text(k.c, value)
			errorf(k.c, value.span, "L0306", "`%s` computes a type, and only a written type may stand here", written)
			add_notef(k.c, NO_SPAN, "name the type first, as in `T :: %s;`, and write `T` here", written)
			return
		}
		if _, alias, is_alias := selector_package_alias(k, value); is_alias {
			target := package_of(k.c, symbol_of(k.c, alias).pkg)
			named := symbol_of(k.c, target.scope.names[value.name.id])
			// Reported already where the package lacks or keeps the name, or a use of it alone is wrong.
			if named == nil || !named.public || named.generic || named.kind == .Proc_Group {
				return
			}
			if what := kind_of_no_type(k, named); what != "" {
				errorf(k.c, value.span, "L0306", "`%s` is %s, not a type", source_text(k.c, value), what)
			}
			return
		}
		// `x.Name` where `x` is not an imported package.
		operand, operand_is_ident := value.operand.(^Expr_Ident)
		if operand_is_ident && resolve_type_syntax(k, operand) == INVALID_TYPE {
			if names_unbound_import(k.c, operand.name, value.span) {
				return
			}
			errorf(
				k.c, value.span, "L0306", "unknown type `%s.%s`: `%s` is not an imported package",
				operand.name, value.name.text, operand.name,
			)
			note_unknown_name(k, operand.name, operand.span)
			return
		}
		// `S.Item` or `S.Iterator.Item` names an associated type.
		if subject := resolve_type_syntax(k, value.operand); subject != INVALID_TYPE &&
		   report_conflicting_constants(k, subject, name_identifier(k.c, value.name), value.span) {
			return
		}
		head := source_text(k.c, value.operand)
		errorf(
			k.c, value.span, "L0306", "unknown type `%s.%s`: `%s` has no associated type `%s`",
			head, value.name.text, head, value.name.text,
		)

	case:
		// Name the component that failed rather than the shape around it.
		if component := unresolved_component(k, syntax); component != nil {
			report_unresolved_type(k, component)
			return
		}
		if array, is_array := syntax.(^Type_Array); is_array {
			// grammar.md "Types": `[?]T` is valid only on a composite literal.
			if array.length == nil {
				errorf(k.c, array.span, "L0384", "`[?]T` takes its length from a composite literal, so it is not a type on its own")
				return
			}
			if poly, is_poly := array.length.(^Type_Poly); is_poly {
				report_unresolved_type(k, poly)
				return
			}
		}
		// The length of an array whose element resolves, or a field of a record, reads a
		// declaration that said why, perhaps when it was settled, before the caller began,
		// so a mark the caller took would not see it. With no error anywhere, nothing did.
		if !any_error_reported(k.c) {
			unsupported_construct(k, expr_span(syntax))
		}
	}
}

@(private = "file")
report_unresolved_name :: proc(k: ^Checker, ident: ^Expr_Ident) {
	if predeclared_callee(k, ident, "Simd") {
		errorf(k.c, ident.span, "L0681", "`Simd` needs its element type and lane count, as in `Simd(f32, 4)`")
		return
	}
	if predeclared_callee(k, ident, "Box") {
		errorf(k.c, ident.span, "L0713", "`Box` needs its element type, as in `Box(Node)`")
		return
	}
	named := lookup_symbol(k.scope, identifier_of(k.c, ident))
	if symbol_is_generic(k, named) {
		errorf(k.c, ident.span, "L0431", "`%s` is generic and needs its arguments, as in `%s(...)`", ident.name, ident.name)
		return
	}
	report_name_of_no_type(k, ident)
}

// Says that a name stands for something that is no type, or for nothing.
@(private = "file")
report_name_of_no_type :: proc(k: ^Checker, ident: ^Expr_Ident) {
	sym := ident_symbol(k, ident)
	// Its own declaration's error, or that of one it names, is enough.
	if sym != nil && sym.kind == .Const && sym.type == INVALID_TYPE && sym.decl != nil && sym.decl.check_state == .Checked && any_error_reported(k.c) {
		return
	}
	if what := kind_of_no_type(k, sym); what != "" {
		errorf(k.c, ident.span, "L0306", "`%s` is %s, not a type", ident.name, what)
		return
	}
	errorf(k.c, ident.span, "L0306", "unknown type `%s`", ident.name)
	note_unknown_name(k, ident.name, ident.span, types_only = true)
}

// What `symbol` is where a type belongs, or "" when that has no name.
@(private = "file")
kind_of_no_type :: proc(k: ^Checker, symbol: ^Symbol) -> string {
	if symbol == nil {
		return ""
	}
	#partial switch symbol.kind {
	case .Var:
		return "a variable"
	case .Parameter:
		return "a parameter"
	case .Proc, .Proc_Group, .Builtin:
		return "a procedure"
	case .Package_Alias:
		return "a package"
	case .Const:
		// design.md "`type` and `typeid`": a typeid is not usable as a type.
		if symbol.type != INVALID_TYPE {
			return type_underlying(k.c, symbol.type) == TYPE_TYPEID ? "a `typeid` value" : "a constant"
		}
	}
	return ""
}

// `Name(args)` that names no type.
@(private = "file")
report_unresolved_call :: proc(k: ^Checker, call: ^Expr_Call) {
	if report_handle_type_spelling(k, call, type_position = true) {
		return
	}
	// A generic rejected at its declaration was reported there, and an
	// application of a known one reported its own arguments.
	if generic_template_of_callee(k, call.callee, TYPE_GENERICS) != nil {
		return
	}
	callee_id, _ := type_call_callee(k, call.callee)
	if callee := symbol_of(k.c, callee_id); callee != nil && callee.kind == .Proc {
		returned := call.type != INVALID_TYPE ? call.type : callee.result
		if returned == INVALID_TYPE {
			errorf(k.c, call.span, "L0306", "this call does not compute a type: it returns nothing")
		} else {
			errorf(k.c, call.span, "L0306", "this call does not compute a type: it returns `%s`", type_name(k.c, returned))
		}
		return
	}
	// `resolve_simd_application` reports all but an unbound `Simd(f32, $M)`.
	if predeclared_callee(k, call.callee, "Simd") {
		if len(call.args) == 2 {
			if poly, is_poly := call.args[1].value.(^Type_Poly); is_poly {
				report_unresolved_type(k, poly)
			}
		}
		return
	}
	// An argument that names what has an error in its own declaration was no reason to say more.
	if predeclared_callee(k, call.callee, "Box") || predeclared_callee(k, call.callee, "Range") {
		return
	}
	name := source_text(k.c, call.callee)
	if callee_id != INVALID_SYMBOL && resolve_type_syntax(k, call.callee) != INVALID_TYPE {
		errorf(k.c, call.span, "L0306", "`%s` is not generic, so it takes no arguments", name)
		return
	}
	if selector, is_selector := call.callee.(^Expr_Selector); is_selector {
		if operand, is_ident := selector.operand.(^Expr_Ident); is_ident && names_unbound_import(k.c, operand.name, operand.span) {
			return
		}
	}
	if ident, is_ident := call.callee.(^Expr_Ident); is_ident {
		report_name_of_no_type(k, ident)
		return
	}
	errorf(k.c, expr_span(call.callee), "L0306", "unknown type `%s`", name)
}

// The component of a composed type that did not resolve, or nil.
@(private = "file")
unresolved_component :: proc(k: ^Checker, syntax: Expr) -> Expr {
	#partial switch _ in syntax {
	case ^Type_Pointer, ^Type_C_Pointer, ^Type_Slice, ^Type_Dynamic_Array, ^Type_Array, ^Type_Distinct, ^Type_Map:
		for part in type_pattern_parts(syntax) {
			// An array's length is a value, not a component type.
			if array, is_array := syntax.(^Type_Array); is_array && part == array.length {
				continue
			}
			if part != nil && resolve_type_syntax(k, part) == INVALID_TYPE {
				return part
			}
		}
	}
	return nil
}
