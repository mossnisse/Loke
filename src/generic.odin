// Generics: templates, inference, `where`, and the monomorphization cache.
// Each argument vector gets a cloned declaration whose scope binds the `$`
// names and hangs off the declaration's own scope, never the caller's.
package lokec

import "base:runtime"
import "core:fmt"
import "core:reflect"
import "core:slice"
import "core:strings"

// Recursive instantiation need not terminate; running out is a diagnostic. The
// depth stops a recursion that nests. The total stops one that branches, which
// can make 2^40 instances 41 deep. It counts the whole program, whose element
// types cost several instances each, so it is far past what one is written with.
MAX_INSTANTIATION_DEPTH :: 64
MAX_INSTANTIATIONS :: 65536

// What is left of the total once a limit is reported: enough to check the rest
// of most programs, and not all of it, which a recursion that branches would
// spend on the siblings of each frame it leaves.
INSTANTIATIONS_PAST_LIMIT :: 4096

Generic_Kind :: enum {
	None,
	Procedure,
	Record,
	// design.md "Parametric aliases": a type alias whose body binds `$` names.
	// It is never instantiated; an application denotes its body's type.
	Alias,
}

// One bound generic argument. A `type` parameter carries a `Type_Id`; every
// other parameter carries a frozen constant.
Generic_Arg :: struct {
	is_type:    bool,
	type:       Type_Id,
	value:      Const_Value,
	value_type: Type_Id,
}

Generic_Binding :: struct {
	name: Identifier_Id,
	span: Span,
	arg:  Generic_Arg,
}

// Where a generic declaration is read, which `enter_generic_location` enters.
Generic_Location :: struct {
	// A template's is the declaration's own lexical scope: an instance's scope
	// hangs off this one so a caller's names can never enter the instantiation.
	scope:      ^Scope,
	pkg:        Package_Id,
	lookup_pkg: Package_Id,
	impl_type:  Type_Id,
	file:       u32,
	file_node:  ^File,
}

// A declaration that means nothing until its arguments are supplied.
Generic_Template :: struct {
	symbol:     Symbol_Id,
	decl:       ^Decl,
	kind:       Generic_Kind,
	using location: Generic_Location,
	// Record templates only, in declaration order.
	params:     []Generic_Param_Decl,
	// Record templates only: every instance made so far, so a block registered
	// after one exists still reaches it.
	instances:   [dynamic]^Instance,
	// Its declaration was rejected and reported; a use reports nothing more.
	rejected:    bool,
	// Alias templates only: the view of an application is being built, so one
	// reached again from inside stays an application (`alias_view_of_application`).
	expanding:   bool,
	// Procedure templates only, once asked for (`runtime_parameter_patterns`).
	runtime_patterns: []Expr,
}

Generic_Param_Decl :: struct {
	name:        Identifier_Id,
	span:        Span,
	type_syntax: Expr,
	// Alias templates only, which have no written parameter types: `type` for a
	// parameter bound by a type, or the constant's type, as `int` for `$N` in
	// `[$N]u8` (design.md "Parametric aliases").
	fixed_type:  Type_Id,
	// Alias templates only: the application in the body that decides a constant's
	// type once the arguments before it are bound, as `Value($T, $V)` for `$V`
	// where `Value :: struct($T: type, $V: T)`, and which of its parameters that
	// is. With one, `fixed_type` means nothing.
	dependent_on:    ^Expr_Call,
	dependent_index: int,
}

// One entry in the monomorphization cache.
Instance :: struct {
	symbol:       Symbol_Id,
	type:         Type_Id,
	decl:         ^Decl,
	scope:        ^Scope,
	template:     Symbol_Id,
	bindings:     []Generic_Binding,
	// A provisional entry is on the instantiation stack: a request that reaches it
	// again is recursion, not a cache hit.
	provisional:  bool,
	signature_ok: bool,
	// Deferred so an unselected overload never has its body diagnosed.
	body_checked: bool,
	span:         Span,
	// How many instantiations it was in when it was made, with its own.
	depth:        int,
	// The call that selected this instance for its body to be checked, or the first use
	// of a record, which a later diagnostic in the body or a method names
	// (`note_instance`), and the instantiations it was itself in, outermost first: a
	// library's instance selects another, and only the outermost is the caller's.
	selected_at:    Span,
	selected_under: []Instantiation_Frame,
	// Why a silent probe rejected this cached instance, for a later request that
	// reports.
	rejection:    Instance_Rejection,
	// The `where` bound a silent probe found false, so an overload note can name
	// it; a later request that reports re-checks the bounds itself.
	failed_bound: Expr,
	// Whether the `where` bounds were checked by a reporting request. A silent
	// probe's check is rolled back, so committing the body checks them again.
	bounds_committed: bool,
	// Record instances only: the members of those blocks no other block is more
	// specialized than, by name and table. The table holds the one survivor,
	// or a group of crossed ones a call finds ambiguous (design.md "Generic
	// types": tie-breaker 5 decides for a use).
	impl_candidates: map[Impl_Member_Key][dynamic]Impl_Candidate,
}

// The head diagnostic of a contained rejection, kept rather than the whole
// list: it is the cause, and everything after it is that cause's fallout.
Instance_Rejection :: struct {
	code:    string,
	message: string,
	span:    Span,
}

// One step of an instantiation. Named only if a note is written
// (`note_instantiation_stack`), since most never are.
Instantiation_Frame :: struct {
	symbol:   Symbol_Id,
	bindings: []Generic_Binding,
	span:     Span,
	// A silent probe: what is reported beneath it is truncated if it fails.
	silent:   bool,
}

// A procedure instance waiting to be named and emitted with its defining
// package's items: a template's instance, or with no `template` a member of an
// instantiated `impl` block.
Instance_Decl :: struct {
	symbol:   Symbol_Id,
	decl:     ^Decl,
	template: Symbol_Id,
	args:     []Generic_Arg,
}

// ------------------------------------------------------------- templates --

// The template a symbol denotes, or nil. Registered lazily, since another
// package may name it before its own signature phase.
generic_template_for :: proc(k: ^Checker, symbol_id: Symbol_Id) -> ^Generic_Template {
	if symbol_id == INVALID_SYMBOL {
		return nil
	}
	if template, found := k.c.generic_templates[symbol_id]; found {
		return template
	}
	sym := symbol_of(k.c, symbol_id)
	if sym == nil || sym.decl == nil || sym.instance_of != INVALID_SYMBOL {
		return nil
	}
	kind := declaration_generic_kind(sym.decl)
	if kind == .None {
		return nil
	}
	return register_generic_template(k, symbol_id, sym.decl, kind)
}

// Whether `template`'s declaration was rejected and reported, settling that
// declaration first so a use checked before it cannot miss the answer.
template_rejected :: proc(k: ^Checker, template: ^Generic_Template) -> bool {
	resolve_symbol_signature_in_place(k, template.symbol, template.impl_type)
	return template.rejected
}

symbol_is_generic :: proc(k: ^Checker, symbol_id: Symbol_Id) -> bool {
	return generic_template_for(k, symbol_id) != nil
}

// design.md "Generics": a generic declaration has no runtime representation
// before instantiation, so it is not part of any ABI.
reject_uninstantiated_generic :: proc(k: ^Checker, d: ^Decl) {
	if has_attribute(d.attributes, "export") {
		errorf(
			k.c,
			d.span,
			"L0438",
			"a generic declaration has no ABI until it is instantiated, so it cannot be `@(export)`",
		)
	}
	literal := decl_proc_literal(d)
	if literal != nil && literal.bodiless && !symbol_of(k.c, d.symbols[0]).is_foreign {
		proc_shape_ok(k, literal, is_value = false)
	}
	rejected := false
	if literal != nil && literal.signature != nil {
		stand_ins := signature_stand_ins(k, literal.signature.params)
		check_independent_poly_defaults(k, literal.signature.params, stand_ins)
		rejected |= reject_independent_attributes(k, literal.signature.params, stand_ins)
		for parameter in literal.signature.params {
			for entry in parameter.names {
				if entry.is_poly {
					// Its own name is not what its type can mean.
					id := name_identifier(k.c, entry.name)
					own := stand_ins.names[id]
					delete_key(&stand_ins.names, id)
					rejected |= reject_generic_parameter_type(k, stand_ins, entry.name, parameter.type)
					stand_ins.names[id] = own
				}
			}
		}
		for name in signature_poly_names(literal) {
			rejected |= reject_reserved_name(k, name.id, name.span)
		}
		rejected |= reject_unknown_signature_names(k, literal.signature)
	}
	if record := decl_record(d); record != nil {
		stand_ins := new_scope(k.c, k.scope, .Local)
		// design.md "Generic data types": bound from left to right, so a type names
		// only the parameters before it.
		for group in record.generic_params {
			for name in group.names {
				rejected |= reject_generic_parameter_type(k, stand_ins, name, group.type)
				rejected |= reject_reserved_name(k, name.id, name.span)
			}
			for name in group.names {
				declare_stand_in(k, stand_ins, name.text, name.span)
			}
		}
	}
	if rejected && len(d.symbols) > 0 {
		if template := generic_template_for(k, d.symbols[0]); template != nil {
			template.rejected = true
		}
	}
	if literal != nil && literal.signature != nil && literal.signature.convention != "" {
		// A foreign member inherited its convention; L0624 already reports it.
		if len(d.symbols) > 0 {
			if sym := symbol_of(k.c, d.symbols[0]); sym != nil && sym.is_foreign {
				return
			}
		}
		errorf(k.c, d.span, "L0438", "a generic procedure cannot use a foreign calling convention")
	}
}

// A name in a generic signature that nothing declares is an error in every
// instance, so it is reported here: a call would otherwise find only that the
// procedure does not apply, and a group would pass over it for another member.
@(private = "file")
reject_unknown_signature_names :: proc(k: ^Checker, signature: ^Type_Proc) -> bool {
	Search :: struct {
		k:     ^Checker,
		bound: [dynamic]string,
		found: bool,
	}
	search := Search{k = k, bound = make([dynamic]string, context.temp_allocator)}
	bind_signature(&search.bound, signature)
	unknown :: proc(data: rawptr, node: Expr) -> bool {
		search := (^Search)(data)
		ident, is_ident := node.(^Expr_Ident)
		if !is_ident || slice.contains(search.bound[:], ident.name) ||
		   lookup_symbol(search.k.scope, identifier_of(search.k.c, ident)) != INVALID_SYMBOL ||
		   predeclared_callee(search.k, ident, "Simd", "Range", "Box") {
			return false
		}
		errorf(search.k.c, ident.span, "L0306", "unknown type `%s`", ident.name)
		note_unknown_name(search.k, ident.name, ident.span, types_only = true)
		search.found = true
		return false
	}
	for parameter in signature.params {
		type_syntax_any_name(parameter.type, &search, unknown, skip_field_keys = true)
	}
	if signature.result != nil {
		type_syntax_any_name(signature.result.type, &search, unknown, skip_field_keys = true)
	}
	return search.found
}

// What a `$` parameter's type may name that only an instance binds, as a type
// naming an earlier `$T` does, and in a block's member what the block's `subject`
// binds. Each stand-in resolves to nothing, and marks the scope.
@(private = "file")
signature_stand_ins :: proc(k: ^Checker, params: []Parameter, subject: Expr = nil) -> ^Scope {
	stand_ins := new_scope(k.c, k.scope, .Local)
	for name in pattern_names(subject) {
		declare_stand_in(k, stand_ins, name.text, name.span)
	}
	for parameter in params {
		for entry in parameter.names {
			declare_stand_in(k, stand_ins, entry.name.text, entry.name.span)
		}
		for name in pattern_names(parameter.type) {
			declare_stand_in(k, stand_ins, name.text, name.span)
		}
	}
	return stand_ins
}

// A `$` parameter's type names the same thing in every instance unless it names
// another parameter, so what is wrong with it is said here rather than at the first
// instance, which a declaration need never have. design.md "`type` and `typeid`": a
// `typeid` is a runtime value and does not make a generic declaration, so a `$`
// parameter of that type is an error here rather than a failure at every call.
@(private = "file")
reject_generic_parameter_type :: proc(k: ^Checker, stand_ins: ^Scope, name: Name, type_syntax: Expr) -> bool {
	if type_syntax == nil || type_syntax_has_poly(type_syntax) {
		return false
	}
	// From before the probe: a declaration it settled may have said why already.
	reported := k.c.error_count
	if _, reached := check_against_stand_ins(k, stand_ins, type_syntax, as_type = true); reached {
		return false
	}
	type := resolve_type_syntax(k, clone_signature_part(k.c, type_syntax))
	if type == INVALID_TYPE {
		if k.c.error_count == reported {
			report_unresolved_type(k, type_syntax)
		}
		return true
	}
	if type_underlying(k.c, type) != TYPE_TYPEID {
		return false
	}
	errorf(
		k.c, expr_span(type_syntax), "L0439",
		"a `$` parameter cannot be a `typeid`: a runtime type identifier does not specialize a declaration",
	)
	add_notef(k.c, name.span, "write `$%s: type`, and `typeid_of(%s)` where the identifier is needed", name.text, name.text)
	return true
}

// A `$` default naming no parameter means the same in every instance, so it is
// checked here; one naming a parameter waits for the call. A speculative check
// against stand-ins for every parameter name tells them apart.
@(private = "file")
check_independent_poly_defaults :: proc(k: ^Checker, params: []Parameter, stand_ins: ^Scope) {
	for parameter in params {
		if !parameter_is_poly(parameter) || parameter.default == nil {
			continue
		}
		// The parameter's type may still name `$T`; then only constness is known.
		probe := begin_probe(k.c)
		wanted := resolve_type_syntax(k, parameter.type)
		saved := k.scope
		k.scope = stand_ins
		stand_ins.reached = false
		check_poly_default(k, clone_expr(k.c, parameter.default), wanted)
		k.scope = saved
		end_probe(k.c, probe)
		if !stand_ins.reached {
			check_poly_default(k, parameter.default, wanted)
		}
	}
}

// What a parameter's attributes ask is the same in every instance where its type
// names no `$` parameter, so it is asked here; of another, only what holds for any
// type is.
@(private = "file")
reject_independent_attributes :: proc(k: ^Checker, params: []Parameter, stand_ins: ^Scope) -> bool {
	reported := k.c.error_count
	for parameter, position in params {
		if len(parameter.attributes) == 0 || parameter_is_poly(parameter) {
			continue
		}
		type := INVALID_TYPE
		if parameter.type != nil && !type_syntax_has_poly(parameter.type) {
			if independent, reached := check_against_stand_ins(k, stand_ins, parameter.type, as_type = true); !reached {
				type = independent
			}
		}
		for _, name_index in parameter.names {
			check_signature_parameter(
				k, params, position, name_index, type,
				generic = type == INVALID_TYPE || in_generic_signature(k), in_foreign = false, receiver = k.impl_type,
			)
		}
	}
	return k.c.error_count > reported
}

// The same for a member of a generic `impl` block on `subject`.
reject_member_attributes :: proc(k: ^Checker, member: ^Decl, subject: Expr) {
	if literal := decl_proc_literal(member); literal != nil && literal.signature != nil {
		reject_independent_attributes(k, literal.signature.params, signature_stand_ins(k, literal.signature.params, subject))
	}
}

@(private = "file")
check_poly_default :: proc(k: ^Checker, default: Expr, wanted: Type_Id) {
	if wanted == TYPE_TYPE {
		resolve_type_reporting(k, default)
		return
	}
	checked := false
	if wanted == INVALID_TYPE {
		checked = check_single_expr(k, default) != INVALID_TYPE
	} else {
		checked = check_value_expr(k, default, wanted, .Pass)
	}
	if checked {
		require_const(k, default, "a `$` parameter's default", "L0432")
	}
}

declare_stand_in :: proc(k: ^Checker, scope: ^Scope, name: string, span: Span) {
	id := intern_identifier(k.c, name)
	scope.names[id] = new_symbol(k.c, Symbol{name = id, span = span, pkg = k.pkg})
}

// A declaration is a template when its signature binds a `$` name, or when its
// record body declares generic parameters.
declaration_generic_kind :: proc(d: ^Decl) -> Generic_Kind {
	if d == nil || d.kind != .Const || len(d.values) != 1 {
		return .None
	}
	if literal := decl_proc_literal(d); literal != nil {
		return proc_signature_is_generic(literal) ? .Procedure : .None
	}
	if record := decl_record(d); record != nil && len(record.generic_params) > 0 {
		return .Record
	}
	// design.md "Parametric aliases": `Status :: Result(Unit, $E);`.
	if type_syntax_has_poly(d.values[0]) {
		return .Alias
	}
	return .None
}

proc_signature_is_generic :: proc(literal: ^Expr_Proc) -> bool {
	if literal == nil || literal.signature == nil {
		return false
	}
	if literal.grows {
		return true
	}
	for parameter in literal.signature.params {
		if parameter_is_poly(parameter) || type_syntax_has_poly(parameter.type) {
			return true
		}
	}
	return false
}

type_syntax_has_poly :: proc(e: Expr) -> bool {
	_, poly := pattern_shape(e)
	return poly
}

Pattern_Relation :: enum {
	Equal,
	Left,
	Right,
	Crossed,
}

@(private = "file")
merge_pattern_relation :: proc(a, b: Pattern_Relation) -> Pattern_Relation {
	if a == .Crossed || b == .Crossed {
		return .Crossed
	}
	if a == .Equal {
		return b
	}
	if b == .Equal || a == b {
		return a
	}
	return .Crossed
}

@(private = "file")
capability_relation :: proc(left, right: bool) -> Pattern_Relation {
	if left == right {
		return .Equal
	}
	return left ? .Left : .Right
}

// A receiver written without a type is nil: concrete, as its block's type is.
@(private = "file")
pattern_relation :: proc(a, b: Expr) -> Pattern_Relation {
	a_poly := type_syntax_has_poly(a)
	b_poly := type_syntax_has_poly(b)
	if !a_poly || !b_poly {
		switch {
		case a_poly: return .Right
		case b_poly: return .Left
		case:        return .Equal
		}
	}
	_, a_is_poly := a.(^Type_Poly)
	_, b_is_poly := b.(^Type_Poly)
	if a_is_poly || b_is_poly {
		switch {
		case a_is_poly && b_is_poly: return .Equal
		case a_is_poly:              return .Right
		case:                        return .Left
		}
	}

	#partial switch left in a {
	case ^Type_Pointer, ^Type_C_Pointer, ^Type_Slice, ^Type_Dynamic_Array, ^Type_Distinct, ^Type_Dyn, ^Type_Array, ^Type_Map,
	     ^Expr_Call:
		// Same constructor: its parts relate pairwise, and a `mut` capability
		// is one more part.
		if reflect.union_variant_typeid(a) != reflect.union_variant_typeid(b) {
			return .Crossed
		}
		parts := pattern_relations(type_pattern_parts(a), type_pattern_parts(b))
		return merge_pattern_relation(capability_relation(written_mutable(a), written_mutable(b)), parts)
	case ^Type_Proc:
		right, ok := b.(^Type_Proc)
		if !ok || (left.result == nil) != (right.result == nil) {
			return .Crossed
		}
		relation := pattern_relations(flat_parameter_types(left.params), flat_parameter_types(right.params))
		if left.result != nil {
			relation = merge_pattern_relation(relation, pattern_relation(left.result.type, right.result.type))
		}
		return relation
	case ^Type_Anon_Record:
		right, ok := b.(^Type_Anon_Record)
		if !ok { return .Crossed }
		left_fields := anon_record_pattern_fields(left)
		right_fields := anon_record_pattern_fields(right)
		if len(left_fields) != len(right_fields) {
			return .Crossed
		}
		relation := Pattern_Relation.Equal
		for field, index in left_fields {
			if field.name != right_fields[index].name {
				return .Crossed
			}
			relation = merge_pattern_relation(relation, pattern_relation(field.type, right_fields[index].type))
		}
		return relation
	case ^Type_Anon_Union:
		right, ok := b.(^Type_Anon_Union)
		if !ok || len(left.variants) != len(right.variants) {
			return .Crossed
		}
		relation := Pattern_Relation.Equal
		for variant in left.variants {
			other := anon_union_pattern_variant(right, variant.name.text)
			if other == nil || (variant.type == nil) != (other.type == nil) {
				return .Crossed
			}
			if variant.type != nil {
				relation = merge_pattern_relation(relation, pattern_relation(variant.type, other.type))
			}
		}
		return relation
	}
	return .Equal
}

// Equal lists relate as their elements merged; lists of different lengths cross.
pattern_relations :: proc(left, right: []Expr) -> Pattern_Relation {
	if len(left) != len(right) {
		return .Crossed
	}
	relation := Pattern_Relation.Equal
	for pattern, index in left {
		relation = merge_pattern_relation(relation, pattern_relation(pattern, right[index]))
	}
	return relation
}

// Whether a pointer, slice or `dyn` is written `mut`; false for any other syntax.
@(private = "file")
written_mutable :: proc(e: Expr) -> bool {
	#partial switch v in e {
	case ^Type_Pointer: return v.mutable
	case ^Type_Slice:   return v.mutable
	case ^Type_Dyn:     return v.mutable
	}
	return false
}

// A signature's parameter types one per name, `a, b: T` as two.
@(private = "file")
flat_parameter_types :: proc(params: []Parameter) -> []Expr {
	types := make([dynamic]Expr, context.temp_allocator)
	for parameter in params {
		for _ in 0 ..< max(len(parameter.names), 1) {
			append(&types, parameter.type)
		}
	}
	return types[:]
}

// A written record's fields one per name, `a, b: T` as two; an unlabelled
// field's name is empty, since its position is its name.
@(private = "file")
Pattern_Field :: struct {
	name: string,
	type: Expr,
}

@(private = "file")
anon_record_pattern_fields :: proc(record: ^Type_Anon_Record) -> []Pattern_Field {
	fields := make([dynamic]Pattern_Field, context.temp_allocator)
	for field in record.fields {
		if len(field.names) == 0 {
			append(&fields, Pattern_Field{type = field.type})
		}
		for name in field.names {
			append(&fields, Pattern_Field{name = name.text, type = field.type})
		}
	}
	return fields[:]
}

@(private = "file")
anon_union_pattern_variant :: proc(written: ^Type_Anon_Union, label: string) -> ^Variant {
	for &variant in written.variants {
		if variant.name.text == label {
			return &variant
		}
	}
	return nil
}

// The written types of a procedure template's runtime parameters, one per name,
// for `pattern_relations` to compare; nil for a receiver, which takes its block's
// type. design.md "Parametric aliases": a parameter written through an alias ranks
// as its expansion, so `Io_Result($T)` is more specialized than `Result($T, $E)`.
// Kept with the template: the views are clones in the semantic arena, which a
// group called at thousands of sites would otherwise build again at each.
runtime_parameter_patterns :: proc(k: ^Checker, template: ^Generic_Template) -> []Expr {
	if template.runtime_patterns != nil {
		return template.runtime_patterns
	}
	patterns := make([dynamic]Expr, k.c.semantic_allocator)
	for parameter, parameter_index in decl_proc_literal(template.decl).signature.params {
		// `proc(self, u: $U)` is one group, but `self` takes the block's type.
		splits := template.impl_type != INVALID_TYPE && parameter_splits_receiver(parameter, parameter_index)
		view: Expr
		for entry, index in parameter.names {
			if entry.is_poly {
				continue
			}
			if splits && index == 0 {
				append(&patterns, nil)
				continue
			}
			if view == nil {
				view = alias_view(k, template.scope, parameter.type)
			}
			append(&patterns, view)
		}
	}
	template.runtime_patterns = patterns[:]
	return template.runtime_patterns
}

// The patterns a written type is built from, in written order. design.md
// "Specialization": a structural type's fields and payloads are patterns, matched
// by label and order.
type_pattern_parts :: proc(e: Expr) -> []Expr {
	parts := make([dynamic]Expr, context.temp_allocator)
	#partial switch v in e {
	case ^Type_Pointer:
		append(&parts, v.elem)
	case ^Type_C_Pointer:
		append(&parts, v.elem)
	case ^Type_Slice:
		append(&parts, v.elem)
	case ^Type_Dynamic_Array:
		append(&parts, v.elem)
	case ^Type_Distinct:
		append(&parts, v.elem)
	case ^Type_Dyn:
		append(&parts, v.interface_expr)
	case ^Type_Array:
		append(&parts, v.length, v.elem)
	case ^Type_Map:
		append(&parts, v.key, v.value)
	case ^Type_Proc:
		for parameter in v.params {
			append(&parts, parameter.type)
		}
		if v.result != nil {
			append(&parts, v.result.type)
		}
	case ^Expr_Call:
		for arg in v.args {
			append(&parts, arg.value)
		}
	case ^Type_Anon_Record:
		for field in v.fields {
			append(&parts, field.type)
		}
	case ^Type_Anon_Union:
		for variant in v.variants {
			if variant.type != nil {
				append(&parts, variant.type)
			}
		}
	}
	return parts[:]
}

// Also collects the parsed bindings for default checking (design.md "Default values"),
// so comments and literal text cannot introduce parameter names.
pattern_shape :: proc(e: Expr, bindings: ^[dynamic]Name = nil) -> (specificity: int, has_poly: bool) {
	if e == nil {
		return 0, false
	}
	switch v in e {
	case ^Type_Poly:
		if bindings != nil {
			append(bindings, v.name)
		}
		return 0, true
	case ^Expr_Call:
		_, has_poly = pattern_shape(v.callee, bindings)
	case ^Type_Pointer, ^Type_C_Pointer, ^Type_Slice, ^Type_Dynamic_Array, ^Type_Distinct, ^Type_Dyn, ^Type_Array, ^Type_Map,
	     ^Type_Proc, ^Type_Anon_Record, ^Type_Anon_Union:
	// One layer each, holding no pattern: a name, a value, or a declared body.
	case ^Expr_Error, ^Expr_Literal, ^Expr_Ident, ^Expr_Selector, ^Expr_Index,
	     ^Expr_Slice, ^Expr_Postfix, ^Expr_Propagated_Error, ^Expr_Unary, ^Expr_Binary, ^Expr_Range, ^Expr_Or_Else, ^Expr_Cond,
	     ^Expr_Move, ^Expr_Composite, ^Expr_Proc, ^Expr_Proc_Group, ^Expr_Operator, ^Type_Type,
	     ^Type_Record, ^Type_Enum, ^Type_Interface:
		return 1, false
	}
	specificity = 1
	for part in type_pattern_parts(e) {
		part_specificity, part_poly := pattern_shape(part, bindings)
		specificity += part_specificity
		has_poly ||= part_poly
	}
	return specificity, has_poly
}

// The `$` names a pattern binds, in written order, repeats included. Only
// pattern positions count: not a value, an inline definition, or a default,
// which `bind_poly_names` and `bind_signature` in ast.odin also walk, since
// their readers ask which names written syntax can see, not what a match binds.
pattern_names :: proc(e: Expr) -> []Name {
	names := make([dynamic]Name, context.temp_allocator)
	pattern_shape(e, &names)
	return names[:]
}

// Every `$` name a procedure's signature binds, in written order, repeats
// included.
signature_poly_names :: proc(literal: ^Expr_Proc) -> [dynamic]Name {
	names := make([dynamic]Name, context.temp_allocator)
	for parameter in literal.signature.params {
		for entry in parameter.names {
			if entry.is_poly {
				append(&names, entry.name)
			}
		}
		pattern_shape(parameter.type, &names)
	}
	return names
}

// Where `sym`'s declaration is read: its own lexical scope, or its package's
// when it has none.
declaration_location :: proc(c: ^Compiler, sym: ^Symbol) -> Generic_Location {
	location := Generic_Location {
		scope      = sym.def_scope,
		pkg        = sym.pkg,
		lookup_pkg = sym.lookup_pkg == INVALID_PACKAGE ? sym.pkg : sym.lookup_pkg,
		impl_type  = sym.owner_type,
		file       = sym.def_file,
		file_node  = sym.def_file_node,
	}
	if location.scope == nil {
		if pkg := package_of(c, sym.pkg); pkg != nil {
			location.scope = pkg.scope
		}
	}
	return location
}

// One parameter per written name, in declaration order.
written_generic_params :: proc(c: ^Compiler, groups: []Generic_Param) -> []Generic_Param_Decl {
	params := make([dynamic]Generic_Param_Decl, 0, len(groups), c.semantic_allocator)
	for group in groups {
		for name in group.names {
			append(&params, Generic_Param_Decl{name = name_identifier(c, name), span = name.span, type_syntax = group.type})
		}
	}
	return params[:]
}

@(private = "file")
register_generic_template :: proc(k: ^Checker, symbol_id: Symbol_Id, d: ^Decl, kind: Generic_Kind) -> ^Generic_Template {
	sym := symbol_of(k.c, symbol_id)
	template := new(Generic_Template, k.c.semantic_allocator)
	template.symbol = symbol_id
	template.decl = d
	template.kind = kind
	template.location = declaration_location(k.c, sym)

	switch kind {
	case .Record:
		template.instances = make([dynamic]^Instance, 0, 2, k.c.semantic_allocator)
		template.params = written_generic_params(k.c, d.values[0].(^Type_Record).generic_params)
	case .Alias:
		template.params = alias_parameters(k, d.values[0])
	case .Procedure:
	case .None:
	}

	sym.generic = true
	k.c.generic_templates[symbol_id] = template
	return template
}

// design.md "One result": which of a union template's parameters the payload
// of its variant `success` names, as `Result`'s `ok: T` names `T`, or, for an
// alias, which of its parameters reach that payload of the union its body
// applies, as `Status(E)` reaches none. A payload holding an inline
// definition, or a template that applies no union, marks every parameter, so
// the caller assumes the worst.
success_parameters :: proc(k: ^Checker, template: ^Generic_Template, success: int) -> []bool {
	marks := make([]bool, len(template.params), context.temp_allocator)
	if template.kind == .Alias {
		saved := k.scope
		k.scope = template.scope
		defer k.scope = saved
		call, is_call := template.decl.values[0].(^Expr_Call)
		applied: ^Generic_Template
		if is_call {
			applied = generic_template_for(k, named_callee_symbol(k, call.callee))
		}
		if applied == nil || (applied.kind != .Record && applied.kind != .Alias) || len(call.args) != len(applied.params) {
			slice.fill(marks, true)
			return marks
		}
		reached := success_parameters(k, applied, success)
		for arg, index in call.args {
			if reached[index] {
				mark_named_parameters(k, template.params, arg.value, marks)
			}
		}
		return marks
	}
	record, is_record := template.decl.values[0].(^Type_Record)
	if template.kind != .Record || !is_record || success >= len(record.variants) {
		slice.fill(marks, true)
		return marks
	}
	mark_named_parameters(k, template.params, record.variants[success].type, marks)
	return marks
}

// Whether the success payload of a written fallible result depends on a
// generic argument bound in `scope`. `Result(Unit, E)` does not, though `E` is
// one; `Result(T, E)` and a bare `R` do.
success_names_generic :: proc(k: ^Checker, scope: ^Scope, syntax: Expr, success: int) -> bool {
	if !type_syntax_names_generic(k, scope, syntax) {
		return false
	}
	read_alias :: proc(k: ^Checker, id: Symbol_Id, success: int) -> (depends, is_alias: bool) {
		target, target_scope := local_alias_target(k, id)
		if target == nil {
			return false, false
		}
		saved := k.scope
		k.scope = target_scope
		defer k.scope = saved
		return success_names_generic(k, target_scope, target, success), true
	}
	#partial switch v in syntax {
	case ^Expr_Ident:
		// An alias means what it names, so `Outcome :: Result(Unit, E)` leaves the
		// success as `Unit` as written, and `Outcome :: Result(T, E)` does not.
		if depends, is_alias := read_alias(k, lookup_symbol(scope, identifier_of(k.c, v)), success); is_alias {
			return depends
		}
	case ^Expr_Selector:
		// `Local.Outcome` reads the same way. `T.Outcome` and `Box(T).Outcome` do
		// not, since which member they select depends on the argument.
		if type_syntax_names_generic(k, scope, v.operand) {
			return true
		}
		if depends, is_alias := read_alias(k, v.resolution.symbol, success); is_alias {
			return depends
		}
	case ^Expr_Call:
		template := generic_template_of_callee(k, v.callee, TYPE_GENERICS)
		if template == nil || len(v.args) != len(template.params) {
			return true
		}
		depends := success_parameters(k, template, success)
		for arg, i in v.args {
			if depends[i] && type_syntax_names_generic(k, scope, arg.value) {
				return true
			}
		}
		return false
	case ^Type_Record:
		if success < len(v.variants) {
			payload := v.variants[success].type
			return payload != nil && type_syntax_names_generic(k, scope, payload)
		}
	}
	return true
}

// Whether type syntax names a generic argument bound in `scope`, as
// `Result(T, Error)`, `Result($T, Error)`, or `[N + 1]int` does in an instance
// generic over `T` or `N`. Outside an instance nothing is bound, so nothing is
// walked.
type_syntax_names_generic :: proc(k: ^Checker, scope: ^Scope, e: Expr) -> bool {
	if !scope_in_instance(scope) {
		return false
	}
	lookup := Generic_Lookup{k = k, scope = scope, from = scope, followed = make([dynamic]Symbol_Id, context.temp_allocator)}
	return type_syntax_any_name(e, &lookup, names_generic_binding)
}

scope_in_instance :: proc(scope: ^Scope) -> bool {
	for enclosing := scope; enclosing != nil; enclosing = enclosing.parent {
		if enclosing.instance != nil {
			return true
		}
	}
	return false
}

// What a constant declared in a generic body stands for wherever it is named,
// and the scope that reads it: `Result(T, E)` for `Outcome :: Result(T, E)`, or
// `N * 2` for `Twice :: N * 2`. A package-scope constant cannot name a binding,
// and a declaration that defines something, such as `Local :: struct { x: T }`,
// is one type in each instance rather than a spelling of its arguments.
@(private = "file")
local_alias_target :: proc(k: ^Checker, id: Symbol_Id) -> (target: Expr, scope: ^Scope) {
	symbol := symbol_of(k.c, id)
	if symbol == nil || symbol.generic || symbol.decl == nil || symbol.decl.kind != .Const || !scope_in_instance(symbol.def_scope) {
		return nil, nil
	}
	// grammar.md "Declarations": a constant binds one name, and an incomplete
	// declaration may have no initializer.
	if len(symbol.decl.symbols) != 1 || symbol.decl.symbols[0] != id || len(symbol.decl.values) == 0 {
		return nil, nil
	}
	#partial switch _ in symbol.decl.values[0] {
	case ^Type_Record, ^Type_Enum, ^Type_Distinct, ^Type_Interface, ^Expr_Proc, ^Expr_Proc_Group, ^Expr_Operator:
		return nil, nil
	}
	return symbol.decl.values[0], symbol.def_scope
}

@(private = "file")
Generic_Lookup :: struct {
	k:        ^Checker,
	scope:    ^Scope,
	// Where the syntax is written. A selected member can name a binding this
	// scope does not bind: `B.Outcome` for `B :: Box(Unit)` reads `Box`'s own `$U`,
	// which is not a generic argument here.
	from:     ^Scope,
	// The aliases already read, since each answers once and a cyclic one, which
	// its declaration reports, must not be read forever.
	followed: [dynamic]Symbol_Id,
}

// A `$` name is a generic argument, and a local alias, named or selected from a
// type, depends on one through what it names (design.md "Success returns").
@(private = "file")
names_generic_binding :: proc(data: rawptr, node: Expr) -> bool {
	lookup := (^Generic_Lookup)(data)
	#partial switch v in node {
	case ^Expr_Ident:
		id := lookup_symbol(lookup.scope, identifier_of(lookup.k.c, v))
		symbol := symbol_of(lookup.k.c, id)
		if symbol == nil {
			return false
		}
		if symbol.generic_binding {
			return lookup_symbol(lookup.from, symbol.name) == id
		}
		return alias_names_generic(lookup, id)
	case ^Expr_Selector:
		return alias_names_generic(lookup, v.resolution.symbol)
	case ^Type_Poly:
		return true
	case ^Expr_Proc:
		return type_syntax_any_name(v.signature, data, names_generic_binding)
	}
	// A declaration defines its own type; its contents name no argument here.
	return false
}

// Whether the local alias `id`, if it is one, names a generic argument.
@(private = "file")
alias_names_generic :: proc(lookup: ^Generic_Lookup, id: Symbol_Id) -> bool {
	target, target_scope := local_alias_target(lookup.k, id)
	if target == nil || slice.contains(lookup.followed[:], id) {
		return false
	}
	append(&lookup.followed, id)
	saved := lookup.scope
	lookup.scope = target_scope
	defer lookup.scope = saved
	return type_syntax_any_name(target, lookup, names_generic_binding)
}

// What a `Name_Match` reads of a node: a name written there, none for a selector
// or `distinct`, which the walk goes on through, or an inline definition, which
// is not looked into.
@(private = "file")
classify_type_name :: proc(node: Expr) -> (name: string, inline: bool) {
	#partial switch v in node {
	case ^Expr_Ident:
		return v.name, false
	case ^Type_Poly:
		return v.name.text, false
	case ^Expr_Selector, ^Type_Distinct:
		return "", false
	}
	return "", true
}

// Marks each of `params` that `syntax` names, by `$` name or plain name; an
// inline definition marks them all.
mark_named_parameters :: proc(k: ^Checker, params: []Generic_Param_Decl, syntax: Expr, marks: []bool) {
	Param_Marks :: struct {
		c:      ^Compiler,
		params: []Generic_Param_Decl,
		marks:  []bool,
	}
	data := Param_Marks{c = k.c, params = params, marks = marks}
	type_syntax_any_name(syntax, &data, proc(data: rawptr, node: Expr) -> bool {
		data := (^Param_Marks)(data)
		name, inline := classify_type_name(node)
		if inline {
			slice.fill(data.marks, true)
			return false
		}
		for parameter, i in data.params {
			if identifier_text(data.c, parameter.name) == name {
				data.marks[i] = true
			}
		}
		return false
	})
}

// The symbol a callee names, whether written plainly or package-qualified.
named_callee_symbol :: proc(k: ^Checker, callee: Expr) -> Symbol_Id {
	#partial switch v in callee {
	case ^Expr_Ident:
		return lookup_symbol(k.scope, identifier_of(k.c, v))
	case ^Expr_Selector:
		ident, alias, is_alias := selector_package_alias(k, v)
		if !is_alias {
			return INVALID_SYMBOL
		}
		annotate_package_alias(ident, alias)
		target := package_of(k.c, symbol_of(k.c, alias).pkg)
		if target == nil || target.scope == nil {
			return INVALID_SYMBOL
		}
		member, found := target.scope.names[name_identifier(k.c, v.name)]
		if !found {
			return INVALID_SYMBOL
		}
		if sym := symbol_of(k.c, member); sym == nil || !sym.public {
			return INVALID_SYMBOL
		}
		return member
	}
	return INVALID_SYMBOL
}

// `Name(args...)` as its callee and arguments; a bare `Name` has none.
application_parts :: proc(e: Expr) -> (callee: Expr, args: []Argument) {
	if call, is_call := e.(^Expr_Call); is_call {
		return call.callee, call.args
	}
	return e, nil
}

// The generics whose application names a type: a record or a parametric alias.
TYPE_GENERICS :: bit_set[Generic_Kind]{.Record, .Alias}

// The generic of one of `kinds` that `callee` names, or nil.
generic_template_of_callee :: proc(k: ^Checker, callee: Expr, kinds: bit_set[Generic_Kind]) -> ^Generic_Template {
	template := generic_template_for(k, named_callee_symbol(k, callee))
	return template != nil && template.kind in kinds ? template : nil
}

// -------------------------------------------------------------- cache key --

// In the temp allocator, read under a guard: a key is kept only once an entry is
// inserted under it (`cached_or_key`).
@(private = "file")
instance_key :: proc(c: ^Compiler, template: Symbol_Id, bindings: []Generic_Binding) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%d", u32(template))
	for binding in bindings {
		// The name keeps two orders of the same arguments apart.
		fmt.sbprintf(&b, "|%d=", u32(binding.name))
		write_generic_arg_key(c, &b, binding.arg)
	}
	return strings.to_string(b)
}

// The instance for these arguments, if one exists, for a query that makes none.
cached_instance :: proc(c: ^Compiler, template: Symbol_Id, bindings: []Generic_Binding) -> (^Instance, bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return c.instances[instance_key(c, template, bindings)]
}

// The entry `cache` holds for these arguments, or on a miss the key to insert
// one under. Most requests find theirs, so a hit keeps nothing of its key.
cached_or_key :: proc(
	c: ^Compiler, cache: map[string]$V, template: Symbol_Id, bindings: []Generic_Binding,
) -> (value: V, key: string, found: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	lookup := instance_key(c, template, bindings)
	if value, found = cache[lookup]; !found {
		key = strings.clone(lookup, c.semantic_allocator)
	}
	return
}

// One argument's part of a cache key: a type's number, or a constant's type and
// value, length-prefixed since a string may contain `|`.
write_generic_arg_key :: proc(c: ^Compiler, b: ^strings.Builder, arg: Generic_Arg) {
	if arg.is_type {
		fmt.sbprintf(b, "T%d", u32(arg.type))
	} else {
		text := const_key_text(c, arg.value)
		fmt.sbprintf(b, "V%d:%d:%s", u32(arg.value_type), len(text), text)
	}
}

// In the temp allocator: every caller reads it at once. `write_value_key` in
// typeid.odin follows the same aggregate encoding, but spells a type by its
// canonical key rather than by its `Type_Id`; a change to one may need the other.
const_key_text :: proc(c: ^Compiler, value: Const_Value) -> string {
	#partial switch value.kind {
	case .Integer, .Rune:
		return bi_text(context.temp_allocator, value.integer)
	case .Boolean:
		return value.boolean ? "true" : "false"
	case .Float:
		// design.md "Generic argument identity": keep the converted encoding,
		// including signalling NaNs the widened numeric field cannot preserve.
		return fmt.aprintf("f%d:%x", value.float_bits, value.float_raw, allocator = context.temp_allocator)
	case .String:
		return value.text
	case .Type:
		// A bit-cast `typeid` names no type, only its number.
		if number, known := typeid_const_number(c, value); known && number != 0 {
			return fmt.aprintf("n%d", number, allocator = context.temp_allocator)
		}
		return fmt.aprintf("t%d", u32(value.type_value), allocator = context.temp_allocator)
	case .Nil:
		return "nil"
	case .Procedure:
		return fmt.aprintf("p%d", u32(value.procedure), allocator = context.temp_allocator)
	case .Address:
		constant := value.address.constant
		return fmt.aprintf("a%d:%d%v", u32(constant.symbol), u32(constant.type), value.address.path, allocator = context.temp_allocator)
	case .Aggregate:
		if value.aggregate == nil {
			return "{}"
		}
		b := strings.builder_make(context.temp_allocator)
		// The variant leads: `.ok(1)` and `.err(1)` have the same elements.
		fmt.sbprintf(&b, "{{%d", value.aggregate.variant)
		for element in value.aggregate.elements {
			// Length-prefixed, like `instance_key`.
			text := const_key_text(c, element)
			fmt.sbprintf(&b, ",%d:%s", len(text), text)
		}
		strings.write_string(&b, "}")
		return strings.to_string(b)
	}
	return "?"
}

// Compare the same type and value identity encoded by instance and witness keys
// (design.md "Generic argument identity"), including aggregate elements.
generic_arg_equal :: proc(c: ^Compiler, a, b: Generic_Arg) -> bool {
	if a.is_type != b.is_type {
		return false
	}
	if a.is_type {
		return a.type == b.type
	}
	return a.value_type == b.value_type && const_key_text(c, a.value) == const_key_text(c, b.value)
}

generic_args_equal :: proc(c: ^Compiler, a, b: []Generic_Arg) -> bool {
	if len(a) != len(b) {
		return false
	}
	for arg, index in a {
		if !generic_arg_equal(c, arg, b[index]) {
			return false
		}
	}
	return true
}

// A readable `Table(string, int)` for diagnostics.
@(private = "file")
generic_instance_name :: proc(c: ^Compiler, template: Symbol_Id, bindings: []Generic_Binding) -> string {
	b := strings.builder_make(c.semantic_allocator)
	if sym := symbol_of(c, template); sym != nil {
		if sym.owner_type != INVALID_TYPE {
			strings.write_string(&b, type_name(c, sym.owner_type))
			strings.write_string(&b, ".")
		}
		strings.write_string(&b, identifier_text(c, sym.name))
	}
	strings.write_string(&b, "(")
	for binding, index in bindings {
		if index > 0 {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, generic_argument_text(c, binding.arg))
	}
	strings.write_string(&b, ")")
	return strings.to_string(b)
}

// Human-readable arguments are separate from cache and backend identity.
generic_argument_text :: proc(c: ^Compiler, arg: Generic_Arg) -> string {
	if arg.is_type {
		return type_name(c, arg.type)
	}
	// An enum argument reads as it is written, `Order.Big` rather than `1`.
	if info := underlying_info(c, arg.value_type); info != nil && info.kind == .Enum {
		if member := symbol_of(c, enum_member_by_value(c, arg.value_type, arg.value)); member != nil {
			return fmt.aprintf(
				"%s.%s", type_name(c, arg.value_type), identifier_text(c, member.name),
				allocator = c.semantic_allocator,
			)
		}
	}
	return generic_value_text(c, arg.value)
}

generic_value_text :: proc(c: ^Compiler, value: Const_Value, depth := 0) -> string {
	switch value.kind {
	case .String:
		return fmt.aprintf("%q", value.text, allocator = c.semantic_allocator)
	case .Nil:
		return "nil"
	case .Rune:
		code, _ := bi_to_i64(c, value.integer)
		return fmt.aprintf("%q", rune(code), allocator = c.semantic_allocator)
	case .Float:
		if value.float != value.float {
			return fmt.aprintf("NaN(f%d, 0x%x)", value.float_bits, value.float_raw, allocator = c.semantic_allocator)
		}
		if value.float == 0 { return value.float_raw == 0 ? "0.0" : "-0.0" }
		return const_display_text(c, value)
	case .Aggregate:
		aggregate := value.aggregate
		if aggregate == nil { return "{}" }
		if depth >= 4 { return "..." }
		b := strings.builder_make(c.semantic_allocator)
		strings.write_string(&b, type_name(c, aggregate.type))
		info := underlying_info(c, aggregate.type)
		if info != nil && info.kind == .Union {
			strings.write_string(&b, ".")
			strings.write_string(&b, identifier_text(c, info.variant_names[aggregate.variant]))
			if payload := info.variants[aggregate.variant]; payload == TYPE_VOID || payload == c.unit_type { return strings.to_string(b) }
			strings.write_string(&b, "(")
		} else {
			strings.write_string(&b, "{")
		}
		for element, index in aggregate.elements {
			if index > 0 { strings.write_string(&b, ", ") }
			if index == 8 { strings.write_string(&b, "..."); break }
			strings.write_string(&b, generic_value_text(c, element, depth + 1))
		}
		strings.write_string(&b, info != nil && info.kind == .Union ? ")" : "}")
		return strings.to_string(b)
	case .Invalid:
		return "<invalid value>"
	case .Integer, .Boolean, .Type, .Procedure, .Address:
		return const_display_text(c, value)
	}
	return "<value>"
}

// Keep the beginning and end of deep instance names without cutting UTF-8.
short_instantiation_name :: proc(c: ^Compiler, name: string) -> string {
	if len(name) <= 80 { return name }
	end, start := 64, len(name) - 12
	for end > 0 && name[end] & 0xC0 == 0x80 { end -= 1 }
	for start < len(name) && name[start] & 0xC0 == 0x80 { start += 1 }
	return fmt.aprintf("%s...%s", name[:end], name[start:], allocator = c.semantic_allocator)
}

// ---------------------------------------------------------- instance scope --

// A scope whose parent is the declaration's lexical scope, holding one symbol
// per bound generic name: a `Type` symbol for a type argument and a `Const` for
// a value argument, so ordinary name resolution finds both.
new_instance_scope :: proc(k: ^Checker, template: ^Generic_Template) -> ^Scope {
	return new_param_scope(k, template.scope)
}

// A local scope for binding generic parameters, inside `parent`, or the
// universe for a template declared without one.
new_param_scope :: proc(k: ^Checker, parent: ^Scope) -> ^Scope {
	return new_scope(k.c, parent if parent != nil else build_universe(k.c), .Local)
}

// An instance scope for arguments bound without one (`bind_pattern_name`).
new_bound_instance_scope :: proc(k: ^Checker, template: ^Generic_Template, bindings: []Generic_Binding) -> ^Scope {
	scope := new_instance_scope(k, template)
	for binding in bindings {
		bind_generic_name(k, scope, binding)
	}
	return scope
}

bind_generic_name :: proc(k: ^Checker, scope: ^Scope, binding: Generic_Binding) {
	sym := Symbol {
		name = binding.name,
		span = binding.span,
		pkg  = k.pkg,
		generic_binding = true,
	}
	if binding.arg.is_type {
		sym.kind = .Type
		sym.type = binding.arg.type
	} else {
		sym.kind = .Const
		sym.type = binding.arg.value_type
		sym.const_value = binding.arg.value
	}
	scope.names[binding.name] = new_symbol(k.c, sym)
}

// -------------------------------------------------------- pattern matching --

// Matches the whole written type of a parameter or pack element. design.md
// "Specialization": a pattern binds through an implicit conversion of the argument,
// so a `[dynamic]T` or `[N]T` is also matched as the `[]T` it is viewed as, and a
// `Box(T)` as a `^T`. The argument's type is what changes, so a pattern written
// through an alias matches as its expansion does.
@(private = "file")
match_parameter_pattern :: proc(
	k: ^Checker, pattern: Expr, actual: Type_Id, scope: ^Scope, out: ^[dynamic]Generic_Binding,
) -> bool {
	if match_type_pattern(k, pattern, actual, scope, out) {
		return true
	}
	info := underlying_info(k.c, actual)
	if info == nil {
		return false
	}
	#partial switch info.kind {
	case .Box:
		return match_type_pattern(k, pattern, pointer_to(k.c, info.element, false), scope, out)
	case .Dynamic_Array, .Array:
		return match_type_pattern(k, pattern, slice_of(k.c, info.element, false), scope, out)
	}
	return false
}

// The `$` name a pattern is, written `$T` or through an alias as `Same($T)` for
// `Same :: $T`. Read in `k.scope`.
@(private = "file")
bare_pattern :: proc(k: ^Checker, pattern: Expr) -> (poly: ^Type_Poly, bare: bool) {
	view := pattern
	if _, is_call := pattern.(^Expr_Call); is_call {
		view = alias_view(k, k.scope, pattern)
	}
	return view.(^Type_Poly)
}

// Binds every `$` name in a written parameter type from the shape of a supplied
// argument's type. Returns false only when a binding is impossible — a pattern
// with no `$` is not this function's business, and ordinary conversion ranking
// still decides whether the argument fits.
match_type_pattern :: proc(
	k: ^Checker,
	pattern: Expr,
	actual: Type_Id,
	scope: ^Scope,
	out: ^[dynamic]Generic_Binding,
) -> bool {
	if pattern == nil || actual == INVALID_TYPE {
		return true
	}
	if !type_syntax_has_poly(pattern) {
		return true
	}
	info := type_of(k.c, actual)
	if info == nil {
		return false
	}
	#partial switch v in pattern {
	case ^Type_Poly:
		// An untyped constant binds a generic parameter at its default type: `$T`
		// stands for a real type, and `untyped int` is not one a body could use.
		// `nil` has no default type, so it binds nothing. A constant filling a
		// parameter written `$T` is held back first (`hold_unfixed_constant`).
		bound := default_type(k.c, actual)
		if bound == INVALID_TYPE {
			return false
		}
		return bind_pattern_name(k, v.name, Generic_Arg{is_type = true, type = bound}, scope, out)

	case ^Type_Pointer:
		// A `^mut E` argument reaches a `^$E` parameter through capability
		// weakening, but not the reverse. Slices follow the same rule, so one
		// helper written on the read-only spelling serves both capabilities.
		return info.kind == .Pointer && (!v.mutable || info.mutable) && match_type_pattern(k, v.elem, info.element, scope, out)

	case ^Type_C_Pointer:
		return info.kind == .C_Pointer && match_type_pattern(k, v.elem, info.element, scope, out)

	case ^Type_Slice:
		return info.kind == .Slice && (!v.mutable || info.mutable) && match_type_pattern(k, v.elem, info.element, scope, out)

	case ^Type_Dynamic_Array:
		return info.kind == .Dynamic_Array && match_type_pattern(k, v.elem, info.element, scope, out)

	case ^Type_Distinct:
		return info.kind == .Distinct && match_type_pattern(k, v.elem, info.element, scope, out)

	case ^Type_Dyn:
		// `dyn proc(...)` is the callable view: its one argument is the
		// signature, which a procedure or capture literal converting to the view
		// supplies too (design.md "Borrowed callable views").
		if signature, is_proc := v.interface_expr.(^Type_Proc); is_proc {
			called := info.kind == .Dyn ? dyn_proc_signature(k.c, actual) : dyn_proc_source_signature(k.c, actual)
			return called != INVALID_TYPE && match_type_pattern(k, signature, called, scope, out)
		}
		if info.kind != .Dyn || (v.mutable && !info.mutable) {
			return false
		}
		callee, args := application_parts(v.interface_expr)
		if named_callee_symbol(k, callee) != info.dyn_interface || len(args) != len(info.dyn_args) {
			return false
		}
		return match_generic_args(k, args, info.dyn_args, scope, out)

	case ^Type_Map:
		return info.kind == .Map && match_type_pattern(k, v.key, info.key, scope, out) &&
		       match_type_pattern(k, v.value, info.element, scope, out)

	case ^Type_Array:
		return info.kind == .Array && bind_count_pattern(k, v.length, info.count, scope, out) &&
		       match_type_pattern(k, v.elem, info.element, scope, out)

	case ^Expr_Call:
		// design.md "Owned values": `Box($T)` matches a box and binds its element.
		if predeclared_callee(k, v.callee, "Box") {
			return info.kind == .Box && len(v.args) == 1 && match_type_pattern(k, v.args[0].value, info.element, scope, out)
		}
		// design.md "SIMD vectors": `Simd($T, $N)` is written like a generic
		// application but is a predeclared type constructor, so its parts come
		// from the type itself rather than from a template's bound arguments.
		if predeclared_callee(k, v.callee, "Simd") {
			return info.kind == .Simd && len(v.args) == 2 && bind_count_pattern(k, v.args[1].value, info.count, scope, out) &&
			       match_type_pattern(k, v.args[0].value, info.element, scope, out)
		}
		// `Range($T)` is the same shape: one part, taken from the type itself.
		if predeclared_callee(k, v.callee, "Range") {
			return info.is_range && len(v.args) == 1 && match_type_pattern(k, v.args[0].value, info.element, scope, out)
		}
		// design.md "Specialization": `Status($E)` matches what its body does.
		if template := generic_template_of_callee(k, v.callee, {.Alias}); template != nil {
			return match_alias_pattern(k, v, template, actual, scope, out)
		}
		// `Table($K, $V)`: an instance of that template supplies the parts.
		if info.instance_of == INVALID_SYMBOL || named_callee_symbol(k, v.callee) != info.instance_of ||
		   len(v.args) != len(info.instance_args) {
			return false
		}
		return match_generic_args(k, v.args, info.instance_args, scope, out)

	case ^Type_Proc:
		if info.kind != .Proc {
			return false
		}
		parameters := flat_parameter_types(v.params)
		if len(parameters) != len(info.parameters) || (v.result == nil) != (info.result == INVALID_TYPE) {
			return false
		}
		for parameter, index in parameters {
			taken := info.parameters[index]
			// A pack is written by its element and held as a slice of it. Only the
			// last parameter is one.
			if index == len(parameters) - 1 && v.params[len(v.params) - 1].mode == .Variadic {
				taken = slice_element(k.c, taken)
			}
			if taken == INVALID_TYPE || !match_type_pattern(k, parameter, taken, scope, out) {
				return false
			}
		}
		return v.result == nil || match_type_pattern(k, v.result.type, info.result, scope, out)

	case ^Type_Anon_Record:
		// design.md "Specialization": the same labels in the same order, each
		// field's pattern against that field's type. An unlabelled pattern takes
		// a labelled record by position, as the record converts to it.
		if info.kind != .Struct || !info.anonymous_record {
			return false
		}
		fields := anon_record_pattern_fields(v)
		if len(fields) != len(info.fields) {
			return false
		}
		for field, index in fields {
			member := symbol_of(k.c, info.fields[index])
			padding := field_is_padding(k.c, info.fields[index])
			if member == nil || padding != (field.name == "_") ||
			   !padding && field.name != "" && identifier_text(k.c, member.name) != field.name {
				return false
			}
			if !match_type_pattern(k, field.type, member.type, scope, out) {
				return false
			}
		}
		return true

	case ^Type_Anon_Union:
		// Each of the argument's alternatives is one of the pattern's by label,
		// in any order, as widening asks; its payload binds that alternative's
		// pattern. An alternative the argument lacks binds nothing.
		if info.kind != .Union || !info.anonymous_union {
			return false
		}
		for name, index in info.variant_names {
			written := anon_union_pattern_variant(v, identifier_text(k.c, name))
			payload := info.variants[index]
			if written == nil || (written.type == nil) != (payload == TYPE_VOID) {
				return false
			}
			if written.type != nil && !match_type_pattern(k, written.type, payload, scope, out) {
				return false
			}
		}
		return true
	}
	return false
}

// A `[$N]` length or `Simd(_, $N)` lane count binds the type's count.
@(private = "file")
bind_count_pattern :: proc(k: ^Checker, e: Expr, count: u64, scope: ^Scope, out: ^[dynamic]Generic_Binding) -> bool {
	poly, is_poly := e.(^Type_Poly)
	if !is_poly {
		return true
	}
	return bind_pattern_name(k, poly.name, Generic_Arg{value = int_const(k.c, i64(count)), value_type = TYPE_INT}, scope, out)
}

// Written arguments of `Name(...)` against an instance's bound ones: a `$` name
// binds, and a written argument is left to ranking.
@(private = "file")
match_generic_args :: proc(
	k: ^Checker, args: []Argument, bound: []Generic_Arg, scope: ^Scope, out: ^[dynamic]Generic_Binding,
) -> bool {
	for arg, index in args {
		if !match_generic_arg(k, arg.value, bound[index], scope, out) {
			return false
		}
	}
	return true
}

// One written generic argument against its bound one. A written argument with
// no `$` matches here; the caller compares it.
match_generic_arg :: proc(k: ^Checker, written: Expr, bound: Generic_Arg, scope: ^Scope, out: ^[dynamic]Generic_Binding) -> bool {
	if poly, is_poly := written.(^Type_Poly); is_poly {
		return bind_pattern_name(k, poly.name, bound, scope, out)
	}
	if type_syntax_has_poly(written) {
		return bound.is_type && match_type_pattern(k, written, bound.type, scope, out)
	}
	return true
}

@(private = "file")
bind_pattern_name :: proc(
	k: ^Checker,
	name: Name,
	arg: Generic_Arg,
	scope: ^Scope,
	out: ^[dynamic]Generic_Binding,
) -> bool {
	id := name_identifier(k.c, name)
	for existing in out {
		if existing.name != id {
			continue
		}
		// `proc(a, b: [2]$E)` binds `E` twice: the two argument types must agree.
		return generic_arg_equal(k.c, existing.arg, arg)
	}
	binding := Generic_Binding{name = id, span = name.span, arg = arg}
	append(out, binding)
	// A record whose parameters are all types binds on a cache miss instead.
	if scope != nil {
		bind_generic_name(k, scope, binding)
	}
	return true
}

// -------------------------------------------------------------- inference --

Inference :: struct {
	bindings:     []Generic_Binding,
	runtime_args: []Arg_Info,
	// Which written arguments were consumed by `$` parameters, and the concrete
	// type each was converted to. Overload ordering still ranks these even
	// though they don't survive into the runtime signature.
	compile_time:    []bool,
	compile_targets: []Type_Id,
	compile_omitted: int,
	scope:        ^Scope,
	reason:       string,
	// No argument was left for a parameter that needs one, which `reason` names.
	missing:      bool,
	// design.md "Arguments typed after inference": the waiting argument whose
	// parameter type still names an unbound `$` name, which `reason` explains.
	unbound_wait: bool,
	waiting_arg:  int,
	ok:           bool,
}

// An argument that waits for inference, and the written parameter type it will
// take (the element type, for a variadic pack).
@(private = "file")
Waiting_Argument :: struct {
	index:     int,
	written:   Expr,
	parameter: string,
}

// design.md "Implicit selector expression": the type a generic procedure's
// parameter gives an argument that needs one, such as `.ZYX`, before
// inference. Only a parameter whose written type names none of the
// procedure's `$` parameters has one then, as `order: Euler_Order` beside
// `first: $T` does, and so does a `$` parameter's, as `$mode: Mode`;
// `Option(T)` waits for `T` (`generic_parameter_waits`). `has_parameter` is false
// when the argument fills no parameter of this procedure.
generic_parameter_context_type :: proc(
	k: ^Checker, template: ^Generic_Template, name: Identifier_Id, position: int,
) -> (type: Type_Id, has_parameter: bool) {
	written, _, variadic := generic_parameter_written(k, template, name, position)
	if written == nil {
		return INVALID_TYPE, false
	}
	if names_poly_parameter_in(template, written) {
		return INVALID_TYPE, true
	}
	saved := enter_instance(k, template, new_instance_scope(k, template))
	defer k.location = saved
	type, _ = resolve_written_type(k, written)
	return variadic ? pack_element_context(k.c, type) : type, true
}

// The type of a generic type's, an alias's, or an interface's parameter, for the
// application whose earlier arguments `k.scope` binds. INVALID_TYPE where it does not
// resolve; `report` reports one that depends on itself.
resolve_parameter_type :: proc(k: ^Checker, parameter: Generic_Param_Decl, report: bool) -> Type_Id {
	type, finite := resolve_written_type(k, parameter.type_syntax)
	if !finite && report {
		errorf(
			k.c, expr_span(parameter.type_syntax), "L0324",
			"the type of `$%s` depends on itself", identifier_text(k.c, parameter.name),
		)
	}
	return type
}

// The type a generic signature writes for a parameter, for one call or application:
// from a copy, so `[N]int` names this one's `N` and not a cached earlier one's.
// `finite` is false, and nothing is reported, where resolving it has come back to
// it, as for `$A: [f(1)]int` in `f`.
@(private = "file")
resolve_written_type :: proc(k: ^Checker, written: Expr) -> (type: Type_Id, finite: bool) {
	if !open_signature_part(k.c, written) {
		return INVALID_TYPE, false
	}
	defer pop(&k.c.open_signature_parts)
	return resolve_type_syntax(k, clone_signature_part(k.c, written)), true
}

// Starts on a part of a generic signature, which the caller pops when done. False
// where it is already being resolved, before any instance exists to say so: every
// instance needs all of its signature, so none it asks for could be finished.
@(private = "file")
open_signature_part :: proc(c: ^Compiler, written: Expr) -> bool {
	for part in c.open_signature_parts {
		if expr_base(part) == expr_base(written) {
			note_unfinished(c)
			return false
		}
	}
	append(&c.open_signature_parts, written)
	return true
}

// design.md "Arguments typed after inference": whether an argument that needs
// its parameter's type waits for the other arguments' inference here, because
// the runtime parameter it fills names the procedure's `$` parameters. A `$`
// parameter's argument never waits, since it selects the instance.
generic_parameter_waits :: proc(k: ^Checker, template: ^Generic_Template, name: Identifier_Id, position: int) -> bool {
	written, compile_time, _ := generic_parameter_written(k, template, name, position)
	return written != nil && !compile_time && names_poly_parameter_in(template, written)
}

// The written type of the parameter an argument fills, by name or position (a
// variadic pack takes every later position), whether that parameter is a `$`
// one, and whether it is the pack, whose written type is its element's.
@(private = "file")
generic_parameter_written :: proc(
	k: ^Checker, template: ^Generic_Template, name: Identifier_Id, position: int,
) -> (written: Expr, compile_time, variadic: bool) {
	literal := decl_proc_literal(template.decl)
	if literal == nil || literal.signature == nil {
		return
	}
	current := 0
	for parameter in literal.signature.params {
		for entry in parameter.names {
			selected := current == position || (parameter.mode == .Variadic && current <= position)
			if name != INVALID_IDENTIFIER {
				selected = name_identifier(k.c, entry.name) == name
			}
			if selected {
				return parameter.type, entry.is_poly, parameter.mode == .Variadic
			}
			current += 1
		}
	}
	return
}

// Some of a procedure's `$` names, and the first one written type syntax names
// (`names_sought`); an inline definition, which is not looked into, counts as
// naming the first.
@(private = "file")
Name_Search :: struct {
	names: [dynamic]Name,
	found: string,
}

@(private = "file")
names_sought :: proc(data: rawptr, node: Expr) -> bool {
	search := (^Name_Search)(data)
	text, inline := classify_type_name(node)
	if inline {
		search.found = search.names[0].text
		return true
	}
	for name in search.names {
		if name.text == text {
			search.found = text
			return true
		}
	}
	return false
}

// Whether written type syntax names one of the procedure's `$` parameters, or
// holds an inline definition, which is not looked into.
@(private = "file")
names_poly_parameter_in :: proc(template: ^Generic_Template, written: Expr) -> bool {
	search := Name_Search{names = signature_poly_names(decl_proc_literal(template.decl))}
	return type_syntax_any_name(written, &search, names_sought)
}

// Whether a written signature ends in a variadic pack.
@(private = "file")
signature_is_variadic :: proc(signature: ^Type_Proc) -> bool {
	params := signature.params
	return len(params) > 0 && params[len(params) - 1].mode == .Variadic
}

// What a walk over a call's arguments has claimed, bound and left waiting so far.
@(private = "file")
Inference_Walk :: struct {
	args:     []Arg_Info,
	claimed:  []bool,
	next:     int,
	scope:    ^Scope,
	bindings: [dynamic]Generic_Binding,
	waits:    [dynamic]Waiting_Argument,
	// Unfixed constants filling a `$T` parameter, until `bind_constants`.
	constants: [dynamic]Unfixed_Binder,
	// The signature ends in a pack, which takes the first spread and what follows.
	spread_ends_fixed: bool,
	// The call, when there is one, for an omitted `$` default.
	caller: ^Caller_Site,
}

// An unfixed constant's type, the `$` name its parameter's type is, and that
// parameter's position.
@(private = "file")
Unfixed_Binder :: struct {
	name:     Name,
	type:     Type_Id,
	position: int,
}

// design.md "Procedures with inferred generic parameters": an unfixed constant,
// `nil` among them, filling a parameter or pack element written `$T` leaves `T`
// to the typed arguments, and is ranked against what they bind. Whether this
// one was held.
@(private = "file")
hold_unfixed_constant :: proc(k: ^Checker, walk: ^Inference_Walk, written: Expr, arg: Arg_Info, position: int) -> bool {
	if arg.mode == .Spread || !type_is_untyped(k.c, arg.type) {
		return false
	}
	poly, bare := bare_pattern(k, written)
	if !bare {
		return false
	}
	append(&walk.constants, Unfixed_Binder{poly.name, arg.type, position})
	return true
}

// Binds the `$` names only held constants fill, at their default type, once
// `needed`, a `$` parameter's type or omitted default, names one of them, or
// with `every` at the end of the walk. Until then a later typed argument may
// still bind them. A floating constant is bound first, so `pick(1, 2.5)` is of
// `f64` as `1 + 2.5` is; any other mix keeps the first, and ranking refuses the
// rest. `nil` has no default type, so a name only `nil` fills stays held and
// unbound: why, when this reads it, or empty.
@(private = "file")
bind_constants :: proc(k: ^Checker, walk: ^Inference_Walk, needed: Expr, every := false) -> string {
	if len(walk.constants) == 0 {
		return ""
	}
	held := Name_Search{names = make([dynamic]Name, 0, len(walk.constants), context.temp_allocator)}
	for constant in walk.constants {
		append(&held.names, constant.name)
	}
	reads_held := proc(needed: Expr, held: ^Name_Search) -> bool {
		return needed != nil && type_syntax_any_name(needed, held, names_sought)
	}
	if !every && !reads_held(needed, &held) {
		return ""
	}
	for floating in ([2]bool{true, false}) {
		for constant in walk.constants {
			if constant.type != TYPE_UNTYPED_NIL && (constant.type == TYPE_UNTYPED_FLOAT) == floating {
				// A name already bound stays as it is.
				arg := Generic_Arg{is_type = true, type = default_type(k.c, constant.type)}
				bind_pattern_name(k, constant.name, arg, walk.scope, &walk.bindings)
			}
		}
	}
	clear(&held.names)
	kept := 0
	for constant in walk.constants {
		if constant.type == TYPE_UNTYPED_NIL && !name_is_bound(k.c, walk.bindings[:], constant.name) {
			walk.constants[kept] = constant
			kept += 1
			append(&held.names, constant.name)
		}
	}
	resize(&walk.constants, kept)
	if kept == 0 {
		return ""
	}
	held.found = held.names[0].text
	if !every && !reads_held(needed, &held) {
		return ""
	}
	for constant in walk.constants {
		if constant.name.text == held.found {
			return fmt.aprintf(
				"`nil` has no type to infer parameter %d from", constant.position, allocator = k.c.semantic_allocator,
			)
		}
	}
	unreachable()
}

// Whether inference has bound the `$` name `name`.
@(private = "file")
name_is_bound :: proc(c: ^Compiler, bindings: []Generic_Binding, name: Name) -> bool {
	id := name_identifier(c, name)
	for binding in bindings {
		if binding.name == id {
			return true
		}
	}
	return false
}

@(private = "file")
all_names_bound :: proc(c: ^Compiler, bindings: []Generic_Binding, names: []Name) -> bool {
	for name in names {
		if !name_is_bound(c, bindings, name) {
			return false
		}
	}
	return true
}

@(private = "file")
refuse :: proc(k: ^Checker, result: ^Inference, format: string, args: ..any) -> Inference {
	result.reason = fmt.aprintf(format, ..args, allocator = k.c.semantic_allocator)
	return result^
}

// Walks a template's written signature left to right, binding every `$` name
// as it goes, so a later parameter type may name an earlier binding. `$`
// parameters are compile-time inputs and do not survive into the instance's
// runtime signature. `site` is the call's, if there is one, which an omitted `$`
// default's `caller_location()` names.
infer_generic_arguments :: proc(k: ^Checker, template: ^Generic_Template, args: []Arg_Info, site: Span) -> Inference {
	result := Inference{}
	literal := decl_proc_literal(template.decl)
	if literal == nil || literal.signature == nil {
		return refuse(k, &result, "this name is not a procedure")
	}
	// Taken before the template's location replaces the caller's.
	caller := caller_site(k, site)

	scope := new_instance_scope(k, template)
	result.scope = scope

	saved := enter_instance(k, template, scope)
	defer k.location = saved

	// Checked on the written call, before `$` arguments leave the signature.
	named := false
	for arg in args {
		if arg.name != INVALID_IDENTIFIER {
			named = true
		} else if named {
			return refuse(k, &result, "a positional argument cannot follow a named one")
		}
	}

	walk := Inference_Walk {
		args     = args,
		claimed  = make([]bool, len(args), context.temp_allocator),
		scope    = scope,
		bindings = make([dynamic]Generic_Binding, 0, 4, context.temp_allocator),
		waits    = make([dynamic]Waiting_Argument, 0, 2, context.temp_allocator),
		constants = make([dynamic]Unfixed_Binder, 0, 2, context.temp_allocator),
		spread_ends_fixed = signature_is_variadic(literal.signature),
		caller   = site == NO_SPAN ? nil : &caller,
	}
	result.compile_time = make([]bool, len(args), k.c.semantic_allocator)
	result.compile_targets = make([]Type_Id, len(args), k.c.semantic_allocator)
	position := 0
	for parameter, parameter_index in literal.signature.params {
		names := parameter.names
		// `proc(self, u: $U)` is one parameter group, but `self` is the receiver
		// and takes the block's type, not `$U` (`parameter_splits_receiver`).
		// The receiver's own type is checked when the candidate is ranked.
		if template.impl_type != INVALID_TYPE && parameter_splits_receiver(parameter, parameter_index) {
			position += 1
			if _, found := claim_argument(args, names[0].name.id, &walk.next, walk.claimed); !found {
				return refuse(k, &result, "it needs an argument for `self`")
			}
			names = names[1:]
		}
		if parameter.mode == .Variadic {
			result.reason = infer_variadic_pack(k, &walk, parameter.type, len(names) > 0 ? names[0].name.text : "", position + 1)
			if result.reason != "" {
				return result
			}
			continue
		}
		for entry in names {
			position += 1
			result.reason = infer_parameter_argument(k, &walk, &result, parameter, entry, position)
			if result.missing {
				// One it names as well as gives by position left this parameter short.
				for arg, index in args {
					earlier := parameter_position_named(literal, arg.name)
					if !walk.claimed[index] && earlier > 0 && earlier < position {
						result.reason = unclaimed_argument_reason(k, literal, args, index, position)
						break
					}
				}
			}
			if result.reason != "" {
				return result
			}
		}
	}
	for _, index in args {
		if !walk.claimed[index] {
			result.reason = unclaimed_argument_reason(k, literal, args, index, position)
			return result
		}
	}
	if result.reason = bind_constants(k, &walk, nil, every = true); result.reason != "" {
		return result
	}
	if reason, waiting := unbound_wait_reason(k, literal, walk.waits[:], walk.bindings[:]); reason != "" {
		result.reason = reason
		result.unbound_wait = true
		result.waiting_arg = waiting
		return result
	}
	// Runtime arguments keep their written order for `build_candidate`.
	runtime_args := make([dynamic]Arg_Info, 0, len(args), k.c.semantic_allocator)
	for arg, index in args {
		if !result.compile_time[index] {
			append(&runtime_args, arg)
		}
	}

	result.bindings = bindings_in_declaration_order(k, literal, walk.bindings[:])
	result.runtime_args = runtime_args[:]
	result.ok = true
	return result
}

// The argument one named parameter claims, matched against its written type or
// bound to its `$` name, or an omitted `$` parameter's default bound. Why not, or
// empty.
@(private = "file")
infer_parameter_argument :: proc(
	k: ^Checker, walk: ^Inference_Walk, result: ^Inference, parameter: Parameter, entry: Param_Name, position: int,
) -> string {
	index, found := claim_argument(walk.args, entry.name.id, &walk.next, walk.claimed, walk.spread_ends_fixed)
	if !found && parameter.default == nil {
		result.missing = true
		return fmt.aprintf("it needs an argument for `%s`", entry.name.text, allocator = k.c.semantic_allocator)
	}
	if entry.is_poly {
		// A `$` parameter's type, and an omitted one's default, read what is
		// bound so far, constants held for a later typed argument included.
		reason := bind_constants(k, walk, parameter.type)
		if reason == "" && !found {
			reason = bind_constants(k, walk, parameter.default)
		}
		if reason != "" {
			return reason
		}
	}
	if !found {
		// An omitted `$` default is bound, since it selects the instance.
		if !entry.is_poly {
			return ""
		}
		result.compile_omitted += 1
		return bind_default_compile_time_argument(k, entry.name, parameter.default, parameter.type, walk)
	}
	arg := walk.args[index]
	if arg.waiting {
		// A `$` argument selects the instance, so it cannot wait for one.
		if entry.is_poly {
			return fmt.aprintf(
				"argument %d needs its parameter's type, which the `$` parameter `%s` does not give",
				index + 1, entry.name.text, allocator = k.c.semantic_allocator,
			)
		}
		append(&walk.waits, Waiting_Argument{index, parameter.type, entry.name.text})
		return ""
	}
	if !entry.is_poly {
		// An ordinary runtime parameter, whose written type may still be a
		// pattern binding parts of the argument's type.
		if hold_unfixed_constant(k, walk, parameter.type, arg, position) ||
		   match_parameter_pattern(k, parameter.type, arg.type, walk.scope, &walk.bindings) {
			return ""
		}
		if arg.type == TYPE_UNTYPED_NIL {
			return fmt.aprintf("`nil` has no type to infer parameter %d from", position, allocator = k.c.semantic_allocator)
		}
		return fmt.aprintf(
			"argument %d is `%s` where `%s` is wanted", index + 1 - receivers(walk.args), type_name(k.c, arg.type), source_excerpt(k.c, parameter.type),
			allocator = k.c.semantic_allocator,
		)
	}
	// design.md "Variadic parameters": only a pack takes a spread.
	if arg.mode == .Spread {
		return "`..` spreads into a variadic parameter"
	}
	result.compile_time[index] = true
	wanted, reason := poly_parameter_type(k, parameter.type, arg.type, walk.scope, &walk.bindings)
	if reason == "" {
		reason = bind_compile_time_argument(k, entry.name, arg, wanted, walk.scope, &walk.bindings)
	}
	if reason == "" {
		result.compile_targets[index] = wanted != INVALID_TYPE ? wanted : default_type(k.c, arg.type)
	}
	return reason
}

// The rest of the arguments, into a variadic pack. A pattern in the element type
// binds from the first that neither waits nor is held as an unfixed constant, and a
// name that one lacks, as `T` in a `(some: $T | none:)` given `(none:)`, from a later
// one; the rest are ranked, not matched. Why not, or empty.
@(private = "file")
infer_variadic_pack :: proc(k: ^Checker, walk: ^Inference_Walk, element: Expr, label: string, position: int) -> string {
	matched_one := false
	names := pattern_names(element)
	for {
		index, found := claim_argument(walk.args, INVALID_IDENTIFIER, &walk.next, walk.claimed)
		if !found {
			return ""
		}
		if walk.args[index].waiting {
			append(&walk.waits, Waiting_Argument{index, element, label})
			continue
		}
		if matched_one && all_names_bound(k.c, walk.bindings[:], names) ||
		   hold_unfixed_constant(k, walk, element, walk.args[index], position) {
			continue
		}
		matched := walk.args[index].type
		// A spread supplies the pack slice, while the written variadic type is
		// its element. Infer `$T` in `..$T` from `..values`, not from the
		// whole `[]T` carrier.
		if walk.args[index].mode == .Spread {
			matched = slice_element(k.c, matched)
		}
		fits := matched != INVALID_TYPE && match_parameter_pattern(k, element, matched, walk.scope, &walk.bindings)
		if !fits && !matched_one {
			return fmt.aprintf(
				"`%s` does not match the variadic parameter's element shape",
				type_name(k.c, walk.args[index].type),
				allocator = k.c.semantic_allocator,
			)
		}
		matched_one = true
	}
}

// Why an argument no parameter claimed is one too many. A named one says so by
// name, as a call of a procedure that is not generic does (`named_slot_is_open`).
@(private = "file")
unclaimed_argument_reason :: proc(k: ^Checker, literal: ^Expr_Proc, args: []Arg_Info, index, count: int) -> string {
	name := args[index].name
	if name == INVALID_IDENTIFIER {
		return arity_reason(count, args)
	}
	return fmt.aprintf(
		parameter_position_named(literal, name) > 0 ? "`%s` is given twice" : "no parameter named `%s`",
		identifier_text(k.c, name), allocator = k.c.semantic_allocator,
	)
}

// The position, from 1, of the parameter `name` names, or 0. No name reaches a pack.
@(private = "file")
parameter_position_named :: proc(literal: ^Expr_Proc, name: Identifier_Id) -> int {
	position := 0
	for parameter in literal.signature.params {
		if name == INVALID_IDENTIFIER || parameter.mode == .Variadic {
			break
		}
		for entry in parameter.names {
			position += 1
			if entry.name.id == name {
				return position
			}
		}
	}
	return 0
}

// design.md "Arguments typed after inference": a waiting argument takes its
// parameter's type once every `$` name that type names is bound by the other
// arguments. One that only it could bind stays unbound, so the call is rejected;
// the argument is typed after selection (`bind_chosen_call`). Why, and which
// argument, or empty.
@(private = "file")
unbound_wait_reason :: proc(
	k: ^Checker, literal: ^Expr_Proc, waits: []Waiting_Argument, bindings: []Generic_Binding,
) -> (reason: string, waiting: int) {
	if len(waits) == 0 {
		return
	}
	unbound := Name_Search{names = make([dynamic]Name, 0, 2, context.temp_allocator)}
	for name in signature_poly_names(literal) {
		if !name_is_bound(k.c, bindings, name) {
			append(&unbound.names, name)
		}
	}
	if len(unbound.names) == 0 {
		return
	}
	for wait in waits {
		if type_syntax_any_name(wait.written, &unbound, names_sought) {
			return fmt.aprintf(
				"argument %d takes its type from parameter `%s`, whose type names `%s`, and no other argument binds `%s`",
				wait.index + 1, wait.parameter, unbound.found, unbound.found,
				allocator = k.c.semantic_allocator,
			), wait.index
		}
	}
	return
}

// The type a `$` parameter's argument takes. A declared type of `$I` binds the
// argument's own type. Why not, or empty.
@(private = "file")
poly_parameter_type :: proc(
	k: ^Checker, declared: Expr, arg_type: Type_Id, scope: ^Scope, out: ^[dynamic]Generic_Binding,
) -> (wanted: Type_Id, reason: string) {
	if poly, is_poly := bare_pattern(k, declared); is_poly {
		value_type := default_type(k.c, arg_type)
		if value_type == INVALID_TYPE {
			return INVALID_TYPE, fmt.aprintf("`nil` has no type to infer `$%s` from", poly.name.text, allocator = k.c.semantic_allocator)
		}
		if !bind_pattern_name(k, poly.name, Generic_Arg{is_type = true, type = value_type}, scope, out) {
			return INVALID_TYPE, "its generic parameter types do not agree"
		}
	}
	finite: bool
	if wanted, finite = resolve_written_type(k, declared); !finite {
		return INVALID_TYPE, "the type of a `$` parameter depends on itself"
	}
	return wanted, ""
}

// design.md "Generic argument identity": an instance is its declaration and its
// ordered arguments, so bindings take the order their `$` names are written in
// the signature. Matching order is not that order: a union pattern binds in the
// argument's alternative order, and a name an absent alternative holds is
// bound by a later parameter.
@(private = "file")
bindings_in_declaration_order :: proc(
	k: ^Checker, literal: ^Expr_Proc, bindings: []Generic_Binding,
) -> []Generic_Binding {
	ordered := make([dynamic]Generic_Binding, 0, len(bindings), k.c.semantic_allocator)
	taken := make([]bool, len(bindings), context.temp_allocator)
	for name in signature_poly_names(literal) {
		id := name_identifier(k.c, name)
		for binding, index in bindings {
			if !taken[index] && binding.name == id {
				taken[index] = true
				append(&ordered, binding)
			}
		}
	}
	// Every binding comes from a name written in the signature.
	assert(len(ordered) == len(bindings))
	return ordered[:]
}

// The argument a parameter takes: the next positional one, all of which come
// before the named ones, or else the one written with its name. One named as well
// as given by position stays unclaimed. With `stop_at_spread`, a fixed parameter of a
// variadic procedure takes no spread, which is the pack's: one left before it
// is omitted, as `bind_variadic_arguments` places it.
@(private = "file")
claim_argument :: proc(
	args: []Arg_Info, name: Identifier_Id, next: ^int, claimed: []bool, stop_at_spread := false,
) -> (int, bool) {
	for next^ < len(args) {
		index := next^
		next^ += 1
		if claimed[index] {
			continue
		}
		if args[index].name != INVALID_IDENTIFIER {
			continue
		}
		if args[index].mode == .Spread && stop_at_spread {
			next^ = index
			break
		}
		claimed[index] = true
		return index, true
	}
	if name != INVALID_IDENTIFIER {
		for arg, index in args {
			if !claimed[index] && arg.name == name {
				claimed[index] = true
				return index, true
			}
		}
	}
	return -1, false
}

// The default of an omitted `$` parameter, checked in the declaration's own
// scope and bound as if it had been written at the call, whose site its
// `caller_location()` names (design.md "`caller_location()`"). A default that is
// not a constant is the same mistake a non-constant argument is, and says so in
// the same words. Why not, or empty.
@(private = "file")
bind_default_compile_time_argument :: proc(
	k: ^Checker, name: Name, default, declared: Expr, walk: ^Inference_Walk,
) -> string {
	context_type, _ := resolve_written_type(k, declared)
	if !open_signature_part(k.c, default) {
		return "its omitted `$` argument's default depends on itself"
	}
	defer pop(&k.c.open_signature_parts)
	// Checked per call on a copy, as `twice(size_of(T))` resolves per `T`. A failure
	// only makes the candidate inapplicable, so this is a speculation.
	per_call := clone_signature_part(k.c, default)
	outer_caller := k.body.caller
	k.body.caller = walk.caller
	probe := begin_probe(k.c)
	type := check_expr(k, per_call, context_type)
	folded, evaluated := Const_Value{}, false
	if type != INVALID_TYPE && context_type != TYPE_TYPE {
		folded, evaluated = require_const(k, per_call, "a `$` parameter's default", "L0432")
	}
	end_probe(k.c, probe)
	k.body.caller = outer_caller
	if type == INVALID_TYPE {
		return "its omitted `$` argument's default does not check"
	}
	// `$N: $I = 3` binds `I` from the default's type, as a written argument's
	// type binds it.
	wanted, reason := poly_parameter_type(k, declared, type, walk.scope, &walk.bindings)
	if reason != "" {
		return reason
	}
	arg := Arg_Info {
		expr        = per_call,
		span        = expr_span(per_call),
		name        = INVALID_IDENTIFIER,
		type        = type,
		const_value = folded,
	}
	return bind_compile_time_argument(k, name, arg, wanted, walk.scope, &walk.bindings)
}

// A `$N: int` or `$T: type` argument. `type` receives a type; everything else
// receives a compile-time constant. Why not, or empty.
@(private = "file")
bind_compile_time_argument :: proc(
	k: ^Checker,
	name: Name,
	arg: Arg_Info,
	wanted: Type_Id,
	scope: ^Scope,
	out: ^[dynamic]Generic_Binding,
) -> string {
	if wanted == TYPE_TYPE {
		denoted := INVALID_TYPE
		if base := expr_base(arg.expr); base != nil {
			denoted = base.denoted_type
		}
		// Not resolved again: this is the template's scope, not the caller's.
		if denoted == INVALID_TYPE && arg.const_value.kind == .Type {
			denoted = arg.const_value.type_value
		}
		if denoted == INVALID_TYPE {
			return "a `$` parameter of type `type` needs a type argument"
		}
		// design.md "Maps": settled where the map type is named, as for an
		// interface argument, since the body may reach its members without ever
		// declaring a value of it.
		if !require_nested_map_key_policies(k, denoted, arg.span) {
			return "its type argument names a map with an invalid key"
		}
		if !bind_pattern_name(k, name, Generic_Arg{is_type = true, type = denoted}, scope, out) {
			return "its generic arguments do not agree"
		}
		return ""
	}
	value := arg.const_value
	if value.kind == .Invalid {
		// A procedure's name is a constant that no fold has made one.
		id := named_value_symbol(arg.expr)
		if sym := symbol_of(k.c, id); sym == nil || sym.kind != .Proc {
			return fmt.aprintf("`$%s` needs a value known at compile time", name.text, allocator = k.c.semantic_allocator)
		}
		value = keep_procedure_const(k.c, id)
	}
	value_type := default_type(k.c, arg.type)
	if wanted != INVALID_TYPE {
		converted, problem := convert_generic_value(k, value, arg.type, wanted)
		if problem != "" {
			return problem
		}
		value, value_type = converted, wanted
	}
	if !bind_pattern_name(k, name, Generic_Arg{value = value, value_type = value_type}, scope, out) {
		return "its generic arguments do not agree"
	}
	return ""
}

// ---------------------------------------------------------- instantiation --

// The instance for one argument vector, creating it on first request. The
// signature is resolved and every `where` bound evaluated; the body is not
// checked until the instance is actually selected.
instantiate_generic :: proc(
	k: ^Checker,
	template: ^Generic_Template,
	bindings: []Generic_Binding,
	scope: ^Scope,
	span: Span,
	report: bool,
) -> (^Instance, bool) {
	existing, key, found := cached_or_key(k.c, k.c.instances, template.symbol, bindings)
	if found {
		if existing.provisional {
			note_unfinished(k.c)
			if report {
				report_instantiation_cycle(k, span, template, bindings)
			}
			return nil, false
		}
		if !existing.signature_ok && report {
			report_rejected_instance(k, template, existing, span)
		}
		return existing, existing.signature_ok
	}

	if k.c.finding_instances > 0 && template.kind == .Record {
		return nil, false
	}
	if instantiation_depth(k.c) >= MAX_INSTANTIATION_DEPTH ||
	   k.c.instantiation_count >= MAX_INSTANTIATIONS {
		report_instantiation_limit(
			k, span, "instantiating `%s` exceeds the compiler's generic instantiation limit (%d deep, %d instances)",
			short_instantiation_name(k.c, generic_instance_name(k.c, template.symbol, bindings)),
			MAX_INSTANTIATION_DEPTH, MAX_INSTANTIATIONS,
		)
		return nil, false
	}

	instance := new(Instance, k.c.semantic_allocator)
	instance.template = template.symbol
	instance.bindings = slice.clone(bindings, k.c.semantic_allocator)
	instance.scope = scope != nil ? scope : new_bound_instance_scope(k, template, bindings)
	instance.scope.instance = instance
	instance.depth = instantiation_depth(k.c) + 1
	instance.provisional = true
	instance.span = span
	k.c.instances[key] = instance
	// Reserved before resolution, which may instantiate recursively. A rejected
	// entry stays cached, so repeated probes cost no further slots.
	k.c.instantiation_count += 1
	unfinished := k.c.unfinished_answers

	name := generic_instance_name(k.c, template.symbol, bindings)
	append(&k.c.instantiation_stack, Instantiation_Frame{symbol = template.symbol, bindings = instance.bindings, span = span, silent = !report})
	defer {
		pop(&k.c.instantiation_stack)
		instance.provisional = false
	}

	// A silent request is a probe: it must not fail the compilation over a
	// signature that does not resolve, so a rejection rolls its diagnostics back
	// and keeps the head one for a later request that reports.
	reported := len(k.c.diagnostics)
	probe: Probe
	if !report {
		probe = begin_probe(k.c)
	}
	switch template.kind {
	case .Record:
		instance.signature_ok = instantiate_record_body(k, template, instance, name, report)
	case .Procedure:
		instance.signature_ok = instantiate_procedure_signature(k, template, instance, name, report)
	case .Alias, .None:
		// An alias application denotes its body's type (`resolve_alias_application`).
	}
	// A request that reports may itself be under a probe, which rolls the reason back.
	if !instance.signature_ok && diagnostics_provisional(k) {
		instance.rejection = instance_rejection_since(k.c, reported)
		// A rejection that asked about something half made holds only until that
		// is finished, so a later request asks again. A record past its bounds
		// may already be named by what its fields reached, and keeps its entry.
		if instance.provisional && k.c.unfinished_answers != unfinished {
			delete_key(&k.c.instances, key)
		}
	}
	if !report {
		end_probe(k.c, probe, keep = instance.signature_ok)
	}
	return instance, instance.signature_ok
}

// The first error since `mark`: the cause of a contained rejection, kept for a
// later request that reports.
@(private = "file")
instance_rejection_since :: proc(c: ^Compiler, mark: int) -> Instance_Rejection {
	for d in c.diagnostics[mark:] {
		if d.severity == .Error {
			return {code = d.code, message = strings.clone(d.message, c.semantic_allocator), span = d.span}
		}
	}
	return {}
}

// What was asked had no answer yet: a signature or definition being resolved, or an
// instance past the limit. A silent rejection made meanwhile is not kept.
note_unfinished :: proc(c: ^Compiler) {
	c.unfinished_answers += 1
}

@(private = "file")
report_rejected_instance :: proc(k: ^Checker, template: ^Generic_Template, instance: ^Instance, span: Span) {
	name := generic_instance_name(k.c, template.symbol, instance.bindings)
	saved := enter_instance(k, template, instance.scope)
	defer k.location = saved

	append(&k.c.instantiation_stack, Instantiation_Frame{symbol = template.symbol, bindings = instance.bindings, span = span})
	defer pop(&k.c.instantiation_stack)
	// A contained rejection: the caret on this request, a note at the original.
	if instance.rejection.code != "" {
		errorf(k.c, span, instance.rejection.code, "%s", instance.rejection.message)
		add_notef(k.c, instance.rejection.span, "in the %s of `%s`", template.kind == .Record ? "fields" : "signature", name)
		note_instantiation_stack(k)
		return
	}
	// A bound that asks for this instance again, through another it rejected, is a
	// cycle, as it was when the instance was first made.
	instance.provisional = true
	defer instance.provisional = false
	#partial switch template.kind {
	case .Record:
		check_where_clauses(k, instance.decl.values[0].(^Type_Record).where_clauses, span, name, report = true)
	case .Procedure:
		check_where_clauses(k, decl_proc_literal(instance.decl).where_clauses, span, name, report = true)
	}
}

// Whether a diagnostic reported now may yet be rolled back: by a probe, or by a
// silent instantiation that fails. A silent instantiation is a probe, but
// compile-time evaluation beneath it runs at depth zero, so its frame is asked.
@(private = "file")
diagnostics_provisional :: proc(k: ^Checker) -> bool {
	if !committing(k.c) {
		return true
	}
	for frame in k.c.instantiation_stack {
		if frame.silent {
			return true
		}
	}
	return false
}

@(private = "file")
report_instantiation_cycle :: proc(k: ^Checker, span: Span, template: ^Generic_Template, bindings: []Generic_Binding) {
	errorf(
		k.c,
		span,
		"L0436",
		"`%s` is being instantiated in terms of itself",
		short_instantiation_name(k.c, generic_instance_name(k.c, template.symbol, bindings)),
	)
	note_instantiation_stack(k)
}

// How many instantiations, each asked for by the one before, lead to here.
@(private = "file")
instantiation_depth :: proc(c: ^Compiler) -> int {
	return c.instantiations_below + len(c.instantiation_stack)
}

// The members of an instance's blocks are checked once what asked for it is done. What
// they ask for is as deep as if it were not, or an associated type `Next :: Wrap(^T)` of
// `Wrap($T)` would make instances without end. The caller restores what this returns.
enter_instance_members :: proc(c: ^Compiler, instance: ^Instance) -> (outer: int) {
	outer = c.instantiations_below
	c.instantiations_below = max(outer, instance.depth - len(c.instantiation_stack))
	return
}

// Counts a step of a type application that happens before any instance exists.
// False, reported once, past the instantiation limit; otherwise the caller pops
// the frame.
push_application_frame :: proc(k: ^Checker, span: Span, symbol: Symbol_Id, bindings: []Generic_Binding, report: bool) -> bool {
	if instantiation_depth(k.c) >= MAX_INSTANTIATION_DEPTH {
		report_instantiation_limit(
			k, span, "expanding `%s` exceeds the compiler's generic instantiation limit (%d deep)",
			short_instantiation_name(k.c, generic_instance_name(k.c, symbol, bindings)), MAX_INSTANTIATION_DEPTH,
		)
		return false
	}
	append(&k.c.instantiation_stack, Instantiation_Frame{symbol = symbol, bindings = bindings, span = span, silent = !report})
	return true
}

// The limit's report, made once, and for the program even from a probe: past the
// limit a candidate has no answer, so a selection that dropped it would be a guess.
report_instantiation_limit :: proc(k: ^Checker, span: Span, format: string, args: ..any) {
	note_unfinished(k.c)
	if k.c.instantiation_limit_hit {
		return
	}
	k.c.instantiation_limit_hit = true
	k.c.instantiation_count = max(k.c.instantiation_count, MAX_INSTANTIATIONS - INSTANTIATIONS_PAST_LIMIT)
	// A candidate tried for a call has no place of its own.
	at := span
	if stack := k.c.instantiation_stack[:]; at.file == NO_FILE && len(stack) > 0 {
		at = stack[len(stack) - 1].span
	}
	mark := len(k.c.diagnostics)
	settling := begin_settling_file_scope(k.c)
	errorf(k.c, at, "L0436", format, ..args)
	note_instantiation_stack(k, mark)
	end_settling(k.c, settling)
}

// The innermost frames name a recursion, and the outermost the call that began
// it, which is the one in the caller's code; the rest are counted.
NOTED_INSTANTIATION_FRAMES :: 4

note_instantiation_stack :: proc(k: ^Checker, from := -1) {
	// Every unwinding level sees the same diagnostic; note the stack once.
	if len(k.c.diagnostics) == 0 || (from < 0 && k.c.last_noted_diagnostic == len(k.c.diagnostics)) {
		return
	}
	k.c.last_noted_diagnostic = len(k.c.diagnostics)
	context.allocator = diagnostic_allocator(k.c)
	for index := from < 0 ? len(k.c.diagnostics) - 1 : from; index < len(k.c.diagnostics); index += 1 {
		diagnostic := &k.c.diagnostics[index]
		if diagnostic.severity != .Error { continue }
		noted := false
		for note in diagnostic.notes { noted ||= strings.has_prefix(note.message, "while instantiating `") }
		if noted { continue }
		stack := k.c.instantiation_stack[:]
		// Frames 1 through `skipped` are counted, not named.
		skipped := max(len(stack) - NOTED_INSTANTIATION_FRAMES, 0)
		#reverse for frame, depth in stack {
			if depth >= 1 && depth <= skipped {
				if depth == skipped {
					append(&diagnostic.notes, Note{span = NO_SPAN, message = fmt.aprintf(
						"and %d more instantiation%s", skipped, skipped == 1 ? "" : "s",
					), is_context = true})
				}
				continue
			}
			append(&diagnostic.notes, Note{span = frame.span, message = fmt.aprintf(
				"while instantiating `%s`", short_instantiation_name(k.c, generic_instance_name(k.c, frame.symbol, frame.bindings)),
			), is_context = true})
		}
	}
}

// Names on the errors reported since `from` the use that asked for `instance`, for one
// found when its own instantiation is over. The code may be a library's, and the
// use the caller's.
note_instance :: proc(k: ^Checker, instance: ^Instance, from: int) {
	if instance == nil || instance.selected_at.file == NO_FILE || len(k.c.diagnostics) == from || diagnostics_provisional(k) {
		return
	}
	stack := make([dynamic]Instantiation_Frame, 0, len(instance.selected_under) + 1, context.temp_allocator)
	append(&stack, ..instance.selected_under)
	append(&stack, Instantiation_Frame{symbol = instance.template, bindings = instance.bindings, span = instance.selected_at})
	saved := k.c.instantiation_stack
	k.c.instantiation_stack = stack
	note_instantiation_stack(k, from)
	k.c.instantiation_stack = saved
}

// Positions the checker at an instance's definition: its scope, package, and
// file. Restored by assigning `k.location`.
enter_generic_location :: proc(k: ^Checker, location: Generic_Location) -> Checker_Location {
	saved := k.location
	k.scope = location.scope
	k.pkg, k.lookup_pkg = location.pkg, location.lookup_pkg
	k.impl_type = location.impl_type
	k.body = {}
	k.generic_depth += 1
	if location.file_node != nil {
		k.file, k.file_node = location.file, location.file_node
	}
	return saved
}

enter_instance :: proc(k: ^Checker, template: ^Generic_Template, scope: ^Scope) -> Checker_Location {
	location := template.location
	location.scope = scope
	return enter_generic_location(k, location)
}

// ------------------------------------------------------- record instances --

@(private = "file")
instantiate_record_body :: proc(
	k: ^Checker,
	template: ^Generic_Template,
	instance: ^Instance,
	name: string,
	report: bool,
) -> bool {
	clone := clone_decl(k.c, template.decl)
	record := clone.values[0].(^Type_Record)
	instance.decl = clone

	kind := record.kind == .Struct ? Type_Kind.Struct : Type_Kind.Union
	name_id := intern_identifier(k.c, name)
	symbol_id := new_symbol(k.c, Symbol {
		name        = name_id,
		span        = template.decl.span,
		kind        = .Type,
		pkg         = template.pkg,
		lookup_pkg  = template.lookup_pkg,
		decl        = clone,
		instance_of = template.symbol,
		def_scope   = instance.scope,
	})
	type := new_type(k.c, Type_Info{kind = kind, name = name_id, symbol = symbol_id, move_only = record.move_only})
	if sym := symbol_of(k.c, symbol_id); sym != nil {
		sym.type = type
	}
	if info := type_of(k.c, type); info != nil {
		info.instance_of = template.symbol
		info.instance_args = generic_args_of(k.c, instance.bindings)
	}
	instance.symbol = symbol_id
	instance.type = type
	// The last frame is this instance's own.
	instance.selected_at = instance.span
	instance.selected_under = slice.clone(k.c.instantiation_stack[:len(k.c.instantiation_stack) - 1], k.c.semantic_allocator)
	instance.impl_candidates = make(map[Impl_Member_Key][dynamic]Impl_Candidate, k.c.semantic_allocator)
	saved := enter_instance(k, template, instance.scope)
	defer k.location = saved

	// Bounds first: `where N > 0` is what makes `[N]int` well formed.
	if !check_where_clauses(k, record.where_clauses, instance.span, name, report) {
		return false
	}
	// Settled once its bounds hold, as a non-generic record is once declared: a
	// field or a method of another instance can name this one while its own
	// fields resolve. Until they have, `sig_state` marks them incomplete, so
	// nothing measures or caches a partial record.
	instance.provisional = false
	instance.signature_ok = true
	clone.sig_state = .Checking
	k.c.definitions_open += 1
	before := len(k.c.diagnostics)
	// design.md "Interface bodies": the fields have the grant of the record's bounds.
	k.body.bounds, k.body.bounds_set = record.where_clauses, true
	k.c.instances_resolving += 1
	resolve_record_body(k, type, record)
	k.body.bounds, k.body.bounds_set = nil, false
	apply_type_metadata(k, clone, type)
	clone.sig_state = .Checked
	k.c.definitions_open -= 1
	// A record containing itself by value is one of those errors.
	check_finite_size(k, type)
	k.c.instances_resolving -= 1
	if report && len(k.c.diagnostics) > before {
		note_instantiation_stack(k, before)
	}
	// Errors an enclosing probe will roll back would leave a broken instance in
	// the cache that no later use reports, so the instance is rejected and keeps
	// its cause, as a silently rejected signature does.
	if errors_since(k.c, before) && diagnostics_provisional(k) {
		instance.rejection = instance_rejection_since(k.c, before)
		// Emptied like an instance whose bound failed, since the backend defines
		// every record in the type store.
		if info := type_of(k.c, type); info != nil {
			info.fields, info.variants = nil, nil
		}
		instance.signature_ok = false
		if k.c.instances_resolving == 0 {
			install_queued_instances(k)
		}
		return false
	}

	append(&template.instances, instance)
	pend_template_private_read(k, template, instance.scope)
	install_generic_impls(k, template, instance)
	return true
}

generic_args_of :: proc(c: ^Compiler, bindings: []Generic_Binding) -> []Generic_Arg {
	out := make([]Generic_Arg, len(bindings), c.semantic_allocator)
	for binding, index in bindings {
		out[index] = binding.arg
	}
	return out
}

// A generic type applied in type position: `Table(string, int)`.
instantiate_record_application :: proc(k: ^Checker, v: ^Expr_Call, template: ^Generic_Template) -> Type_Id {
	bindings, scope, bound := bind_application(k, v, template, report = true)
	if !bound {
		return INVALID_TYPE
	}
	instance, made := instantiate_generic(k, template, bindings, scope, v.span, report = true)
	if !made {
		return INVALID_TYPE
	}
	v.denoted_type = instance.type
	v.value_category = .Type
	v.resolution = Resolution{kind = .Type, symbol = instance.symbol}
	return instance.type
}

// The arguments of a generic type's or a parametric alias's application, bound to
// its parameters: the key of its instance or expansion. `scope` is the one to
// read either in, or nil where the parameters need none.
bind_application :: proc(
	k: ^Checker, v: ^Expr_Call, template: ^Generic_Template, report: bool,
) -> (bound: []Generic_Binding, scope: ^Scope, ok: bool) {
	if template_rejected(k, template) || !generic_application_fits(k, v.args, v.span, template, report) {
		return
	}
	// Every use of `Option(int)` comes here, and all but the first find its
	// instance: a scope is made only if the cache misses, unless a parameter's
	// type must be read in one.
	for parameter in template.params {
		if written_parameter_kind(parameter) == INVALID_TYPE {
			scope = new_instance_scope(k, template)
			break
		}
	}
	applied := template_parameters(template)
	bindings := make([dynamic]Generic_Binding, 0, len(template.params), context.temp_allocator)
	saved_scope := k.scope
	ok = true
	for parameter, index in template.params {
		wanted := written_parameter_kind(parameter)
		if wanted == INVALID_TYPE {
			wanted = parameter_type_in(k, applied, index, scope, report)
			k.scope = saved_scope
			// Reported there, or by the earlier argument it names; this one has no
			// type to be read by.
			if wanted == INVALID_TYPE {
				return nil, scope, false
			}
		}
		if !bind_record_argument(k, parameter, v.args[index], wanted, scope, &bindings, report) {
			ok = false
		}
	}
	return bindings[:], scope, ok
}

// grammar.md `Type_Arguments`: a generic argument is a bare type or value. The
// call syntax it shares would otherwise let a name or mode through unread, so
// `Box(N = int, T = 2)` bound by position.
generic_arguments_positional :: proc(k: ^Checker, args: []Argument, code: string, report: bool) -> bool {
	for arg in args {
		what := ""
		switch {
		case arg.name.text != "":
			what = "cannot be named; generic arguments are positional"
		case arg.mode == .Inout:
			what = "cannot be `inout`"
		case arg.mode == .Spread:
			what = "cannot be spread"
		case:
			continue
		}
		if report {
			errorf(k.c, arg.span, code, "a generic argument %s", what)
		}
		return false
	}
	return true
}

// What a parameter is bound by where its declaration alone says: `type` for one
// written `$T: type`, or the kind an alias's body settled. INVALID_TYPE where its
// type must be resolved.
written_parameter_kind :: proc(parameter: Generic_Param_Decl) -> Type_Id {
	if parameter.dependent_on != nil {
		return INVALID_TYPE
	}
	if _, is_type := parameter.type_syntax.(^Type_Type); is_type || parameter.type_syntax == nil {
		return parameter.fixed_type != INVALID_TYPE ? parameter.fixed_type : TYPE_TYPE
	}
	return INVALID_TYPE
}

// Whether an application's arguments are positional and as many as the template
// takes; reported when `report`.
generic_application_fits :: proc(k: ^Checker, args: []Argument, span: Span, template: ^Generic_Template, report: bool) -> bool {
	if !generic_arguments_positional(k, args, "L0431", report) {
		return false
	}
	if len(args) == len(template.params) {
		return true
	}
	if report {
		errorf(
			k.c, span, "L0431", "`%s` takes %d generic argument%s, found %d",
			identifier_text(k.c, symbol_of(k.c, template.symbol).name),
			len(template.params), len(template.params) == 1 ? "" : "s", len(args),
		)
	}
	return false
}

// `Option(int)` from type ids, for compiler-built uses of source-declared
// templates.
instantiate_record_types :: proc(k: ^Checker, symbol: Symbol_Id, args: []Type_Id, span: Span) -> Type_Id {
	template := generic_template_for(k, symbol)
	if template == nil || len(template.params) != len(args) {
		return INVALID_TYPE
	}
	bindings := make([dynamic]Generic_Binding, 0, len(args), context.temp_allocator)
	for parameter, index in template.params {
		append(&bindings, Generic_Binding{name = parameter.name, span = parameter.span, arg = Generic_Arg{is_type = true, type = args[index]}})
	}
	instance, made := instantiate_generic(k, template, bindings[:], nil, span, report = true)
	if !made {
		return INVALID_TYPE
	}
	return instance.type
}

// A constant is evaluated in full even where a type is only looked for, as in
// `[size_of(Slot(T))]u8`: what its value asks about need not exist yet. The caller
// restores what this returns.
pause_finding_instances :: proc(c: ^Compiler) -> int {
	finding := c.finding_instances
	c.finding_instances = 0
	return finding
}

// One written argument of a type application against its parameter: a type, or a
// constant converted to `wanted`. Reported when `report`, or rolled back with it.
bind_record_argument :: proc(
	k: ^Checker,
	parameter: Generic_Param_Decl,
	arg: Argument,
	wanted: Type_Id,
	scope: ^Scope,
	out: ^[dynamic]Generic_Binding,
	report: bool,
) -> bool {
	reject :: proc(k: ^Checker, arg: Argument, problem: string, report: bool) -> bool {
		if report {
			errorf(k.c, arg.span, "L0432", "%s", problem)
		}
		return false
	}
	bound: Generic_Arg
	if wanted == TYPE_TYPE {
		denoted, checked := resolve_type_expression(k, arg.value)
		if !checked {
			return false
		}
		if denoted == INVALID_TYPE {
			if call, is_call := arg.value.(^Expr_Call); is_call && report && report_handle_type_spelling(k, call, type_position = true) {
				return false
			}
			return reject(k, arg, "a generic `type` parameter needs a type argument", report)
		}
		// design.md "Maps": settled where the map type is named, before the
		// instance's own member signatures name it inside the template, and
		// whether or not a field holds it: `Shared(T)` keeps `T` behind a `rawptr`.
		if !require_nested_map_key_policies(k, denoted, arg.span) {
			return false
		}
		bound = Generic_Arg{is_type = true, type = denoted}
	} else {
		value: Const_Value
		value_type: Type_Id
		// `M($R, $C)` re-read inside the instance that bound them, as `[$N]E` and
		// `Simd($T, $N)` are: the `$` name stands for its constant.
		if poly, is_poly := arg.value.(^Type_Poly); is_poly {
			sym := symbol_of(k.c, lookup_symbol(k.scope, name_identifier(k.c, poly.name)))
			if sym == nil || sym.kind != .Const {
				if report {
					report_unresolved_type(k, poly)
				}
				return false
			}
			value, value_type = sym.const_value, sym.type
		} else {
			finding := pause_finding_instances(k.c)
			defer k.c.finding_instances = finding
			if check_single_expr(k, arg.value, wanted) == INVALID_TYPE {
				return false
			}
			folded, evaluated := require_const(k, arg.value, "a generic argument", "L0432")
			if !evaluated {
				return false
			}
			value, value_type = folded, expr_base(arg.value).type
		}
		converted, problem := convert_generic_value(k, value, value_type, wanted)
		if problem != "" {
			return reject(k, arg, problem, report)
		}
		bound = Generic_Arg{value = converted, value_type = wanted}
	}
	name := Name{text = identifier_text(k.c, parameter.name), span = parameter.span, id = parameter.name}
	if !bind_pattern_name(k, name, bound, scope, out) {
		return reject(k, arg, "this generic argument disagrees with an earlier one", report)
	}
	return true
}

// A constant generic argument converted to its parameter's type, or why not. One
// of a built-in type converts by its value, as `$N` written as a length does where an
// `i64` is wanted; an enum or a `distinct` type keeps its values apart.
convert_generic_value :: proc(k: ^Checker, value: Const_Value, value_type, wanted: Type_Id) -> (Const_Value, string) {
	// An untyped constant is no enum's variant.
	is_enum := type_is_enum(k.c, wanted)
	nominal := is_enum || value.kind == .Procedure || value.kind == .Address || type_kind(k.c, wanted) == .Distinct || type_kind(k.c, value_type) == .Distinct
	untyped := type_is_untyped(k.c, value_type) && !is_enum
	if nominal && !untyped && !assignable(k.c, value_type, wanted) {
		if is_enum {
			return {}, "an enum generic argument must be a variant of the parameter's enum type"
		}
		return {}, fmt.aprintf(
			"`%s` has type `%s`, and the generic parameter's type is `%s`",
			generic_value_text(k.c, value), type_name(k.c, value_type), type_name(k.c, wanted),
			allocator = k.c.semantic_allocator,
		)
	}
	if converted, fits := convert_const(k.c, value, wanted, false); fits && nil_converts(k.c, value_type, wanted) {
		return converted, ""
	}
	return {}, fmt.aprintf(
		"`%s` is not representable by the generic parameter's type `%s`",
		generic_value_text(k.c, value), type_name(k.c, wanted), allocator = k.c.semantic_allocator,
	)
}


// ---------------------------------------------------- procedure instances --

@(private = "file")
instantiate_procedure_signature :: proc(
	k: ^Checker,
	template: ^Generic_Template,
	instance: ^Instance,
	name: string,
	report: bool,
) -> bool {
	clone := clone_decl(k.c, template.decl)
	literal := decl_proc_literal(clone)
	literal.generic_instance = true
	instance.decl = clone

	origin := symbol_of(k.c, template.symbol)
	symbol_id := new_symbol(k.c, Symbol {
		name        = intern_identifier(k.c, name),
		span        = origin.span,
		kind        = .Proc,
		type        = TYPE_VOID,
		pkg         = template.pkg,
		lookup_pkg  = template.lookup_pkg,
		public      = origin.public,
		decl        = clone,
		owner_type  = origin.owner_type,
		operator    = origin.operator,
		instance_of = template.symbol,
		def_scope   = instance.scope,
	})
	instance.symbol = symbol_id
	clone.symbols = make([]Symbol_Id, 1, k.c.semantic_allocator)
	k.c.procedure_instances[symbol_id] = instance
	clone.symbols[0] = symbol_id
	literal.symbol = symbol_id

	saved := enter_instance(k, template, instance.scope)
	defer k.location = saved

	before := k.c.error_count
	clone.sig_state = .Checked
	resolve_proc_signature(k, literal, symbol_id)
	if origin.operator != "" {
		validate_operator_instance(k, clone, symbol_id)
	}
	if k.c.error_count > before {
		if report {
			note_instantiation_stack(k)
		}
		return false
	}
	if !check_where_clauses(k, literal.where_clauses, instance.span, name, report, false_bound = &instance.failed_bound) {
		return false
	}
	instance.bounds_committed = report
	return true
}

// Checks a selected instance's body exactly once, and queues it for emission
// with its defining package's items.
promote_generic_instance :: proc(k: ^Checker, instance: ^Instance, span: Span) {
	// Speculation must not commit a body whose dependencies it suppressed.
	if !committing(k.c) || instance == nil || instance.body_checked || !instance.signature_ok {
		return
	}
	instance.body_checked = true
	template, found := k.c.generic_templates[instance.template]
	if !found || template.kind != .Procedure {
		return
	}
	instance.selected_at = span.file == NO_FILE ? instance.span : span
	instance.selected_under = slice.clone(k.c.instantiation_stack[:], k.c.semantic_allocator)
	pend_template_private_read(k, template, instance.scope)
	literal := decl_proc_literal(instance.decl)
	if literal == nil || literal.body == nil {
		return
	}

	saved := enter_instance(k, template, instance.scope)
	defer k.location = saved

	sym := symbol_of(k.c, instance.symbol)
	// Diagnosed against the selecting call; a probe-created instance has none.
	append(&k.c.instantiation_stack, Instantiation_Frame {
		symbol   = instance.template,
		bindings = instance.bindings,
		span     = instance.selected_at,
	})
	defer pop(&k.c.instantiation_stack)

	before := len(k.c.diagnostics)
	if !instance.bounds_committed {
		// Known to hold; checked again only for what it reports, such as a
		// deprecated call, which the probe rolled back.
		instance.bounds_committed = true
		_ = check_where_clauses(k, literal.where_clauses, instance.span, identifier_text(k.c, sym.name), true)
	}
	instance.decl.check_state = .Checked
	// An inferred `$T` can be a compile-time-only type the template never wrote,
	// such as `type` from `f(int)`, so the instance's runtime shape is gated.
	if compile_time_only_procedure(k.c, sym) {
		check_proc_body(k, literal)
	} else if offender := compile_time_only_component(k.c, sym.proc_type); offender != INVALID_TYPE {
		report_compile_time_only(k, offender, literal.span)
	} else if gate_type(k, sym.proc_type, literal.span) {
		check_proc_body(k, literal)
	}
	instance.decl.check_failed = errors_since(k.c, before)
	if len(k.c.diagnostics) > before {
		note_instantiation_stack(k, before)
	}

	if pkg := package_of(k.c, template.pkg); pkg != nil {
		append(&pkg.instances, Instance_Decl {
			symbol   = instance.symbol,
			decl     = instance.decl,
			template = template.symbol,
			args     = generic_args_of(k.c, instance.bindings),
		})
	}
}

// ------------------------------------------------------------ where clauses --

// design.md "where clauses": a failed bound silently drops a candidate, or is an
// error when `report` is set. `report_malformed` still reports a bound that is
// not a compile-time boolean at all. An unknown name in one is reported even so: no
// argument makes it known, and dropping the candidate would hide the mistake.
check_where_clauses :: proc(
	k: ^Checker, clauses: []Expr, span: Span, what: string, report: bool,
	report_malformed := false, false_bound: ^Expr = nil,
) -> bool {
	// design.md "Interface bodies": each bound has the grant of the others, and a
	// member's of its block's subject's.
	outer := enter_own_bounds(k, clauses)
	defer k.body.grants = outer
	for clause in clauses {
		if unknown_name_reported(k.c, clause) {
			return false
		}
		errors := k.c.error_count
		probe: Probe
		if !report {
			probe = begin_probe(k.c)
		}
		type := check_single_expr(k, clause, TYPE_BOOL)
		folded, evaluated := require_const(k, clause, "a `where` bound", "L0435")
		failed := type == INVALID_TYPE || !evaluated || folded.kind != .Boolean
		// A reporting check is committed, so what a passing bound reported stays;
		// so does a malformed bound's report when that is asked for.
		if !report {
			if type == INVALID_TYPE && !report_malformed {
				keep_unknown_name(k.c, clause, probe.diagnostics)
			}
			end_probe(k.c, probe, keep = failed && report_malformed)
		}
		if !failed && folded.boolean {
			continue
		}
		if !report && !(failed && report_malformed) {
			if !failed && false_bound != nil {
				false_bound^ = clause
			}
			return false
		}
		if failed {
			// An invalid bound whose cause was reported elsewhere, such as a map key
			// a report-once cache already rejected, needs no second error.
			if k.c.error_count == errors && !(type == INVALID_TYPE && any_error_reported(k.c)) {
				errorf(k.c, expr_span(clause), "L0435", "a `where` bound must be a compile-time boolean")
			}
		} else if !report_failed_interface_bound(k, clause, span) {
			// An interface bound names the failed requirement; a predicate, itself.
			errorf(k.c, span, "L0434", "`%s` does not satisfy the bound `%s`", what, where_bound_text(k.c, clause))
			add_notef(k.c, expr_span(clause), "the bound is written here")
		}
		note_instantiation_stack(k)
		return false
	}
	return true
}

@(private = "file")
is_unknown_name_in :: proc(d: Diagnostic, clause: Expr) -> bool {
	span := expr_span(clause)
	return d.code == "L0315" && d.span.file == span.file && d.span.lo >= span.lo && d.span.hi <= span.hi
}

@(private = "file")
unknown_name_reported :: proc(c: ^Compiler, clause: Expr) -> bool {
	for list in ([2][]Diagnostic{c.diagnostics[:], c.held_diagnostics[:]}) {
		for d in list {
			if is_unknown_name_in(d, clause) {
				return true
			}
		}
	}
	return false
}

// Reports for the program the unknown name a probe found in `clause` since `mark`.
@(private = "file")
keep_unknown_name :: proc(c: ^Compiler, clause: Expr, mark: int) {
	for d in diagnostics_since(c, mark) {
		if is_unknown_name_in(d, clause) {
			span, message := d.span, strings.clone(d.message, context.temp_allocator)
			notes := slice.clone(d.notes[:], context.temp_allocator)
			for &note in notes {
				note.message = strings.clone(note.message, context.temp_allocator)
			}
			settling := begin_settling_file_scope(c)
			errorf(c, span, "L0315", "%s", message)
			for note in notes {
				add_notef(c, note.span, "%s", note.message)
			}
			end_settling(c, settling)
			return
		}
	}
}

// Why a silent probe's `where` bounds rejected `instance`, for an overload note.
// Read in the instance's scope, as the bound was, and leaves no diagnostic.
failed_bound_reason :: proc(k: ^Checker, template: ^Generic_Template, instance: ^Instance) -> string {
	saved := enter_instance(k, template, instance.scope)
	defer k.location = saved
	probe := begin_probe(k.c)
	text := failed_bound_text(k, instance.failed_bound)
	end_probe(k.c, probe)
	return text
}

where_bound_text :: proc(c: ^Compiler, clause: Expr) -> string {
	text := source_text(c, clause)
	return text != "" ? text : "where"
}
