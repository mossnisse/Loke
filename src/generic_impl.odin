// Generic `impl` blocks: kept aside until an instance of their type exists, then
// installed on it, with their members settled against other blocks'.
package lokec

import "core:slice"

// An `impl` block written against a generic type, kept aside until an
// instantiation of that type exists to install it on.
Generic_Impl :: struct {
	item:        ^Item_Impl,
	template:    Symbol_Id,
	using location: Generic_Location,
	// Written arguments, so `impl Table(string, int)` applies to one instance and
	// `impl Table($K, $V)` to every one.
	args:        []Expr,
	specificity: int,
	// design.md "Parametric aliases": the subject as written, for a block over
	// an alias's applications. `args` are then its view's, which give the
	// block's shape but not its names: those of the alias's body resolve where
	// the alias is declared, so an instance is matched against this instead.
	alias:       ^Expr_Call,
	// Where `args` are read, when an alias another package declares supplied them
	// (`Item_Impl.applies`); INVALID_SYMBOL reads them where the block is.
	args_from:   Symbol_Id,
}

Impl_Member_Key :: struct {
	name: Identifier_Id,
	kind: Impl_Kind,
	pkg:  Package_Id, // an extension table's package; none for inherent members
}

Impl_Candidate :: struct {
	symbol: Symbol_Id,
	block:  ^Generic_Impl,
}

// An instantiated `impl` block waiting for its bodies to be checked.
// Signatures are installed as soon as the instance exists, so a method is
// callable right away; bodies wait until the requesting package is finished,
// so a method may itself use the instance.
Pending_Impl :: struct {
	item:      ^Item_Impl,
	block:     ^Generic_Impl,
	using location: Generic_Location,
	// Members another installed block also supplies, reported when the block is
	// checked: installing may happen inside a probe, which would roll them back.
	conflicts: []Impl_Conflict,
}

// A member name two `impl` blocks both give one instance and no use can
// decide: their patterns are equal, they cross over what is not an ordinary
// procedure (`crossing_conflicts`), or the name was already looked up when the
// later block arrived.
Impl_Conflict :: struct {
	name:  Name,
	other: ^Generic_Impl,
	// The later block is the more specialized, but arrived after a use.
	late:  bool,
}

// `impl Table($K, $V)` or `impl Table(string, int)`, kept until an instance
// exists to install it on. `alias` is the subject of a block written through a
// parametric alias, whose view `args` are.
register_generic_impl :: proc(k: ^Checker, item: ^Item_Impl, template: Symbol_Id, args: []Argument, alias: ^Expr_Call = nil) {
	// Inherent in the template's own package, an extension elsewhere.
	owner := symbol_of(k.c, template)
	item.kind = owner != nil && owner.pkg == k.pkg ? .Impl : .Extend

	written := make([]Expr, len(args), k.c.semantic_allocator)
	specificity := 0
	for arg, index in args {
		written[index] = arg.value
		// Orders `impl` blocks for installation: every written layer counts;
		// `$T` none.
		layers, _ := pattern_shape(arg.value)
		specificity += layers
	}
	block := new(Generic_Impl, k.c.semantic_allocator)
	block.item = item
	block.template = template
	block.location = Generic_Location {
		scope      = package_of(k.c, k.pkg).scope,
		pkg        = k.pkg,
		lookup_pkg = k.pkg,
		impl_type  = INVALID_TYPE,
		file       = k.file,
		file_node  = k.file_node,
	}
	block.args = written
	block.specificity = specificity
	block.alias = alias
	block.args_from = item.applies_from
	register_generic_extension_groups(k, block)
	mark_growing_methods(k, block)
	append_to_list(&k.c.generic_impls, template, block, k.c.semantic_allocator)
	item.declared = true
	// A late block still applies to instances that already exist. An instance
	// made while it is installed gets it with the other blocks.
	if existing := k.c.generic_templates[template]; existing != nil {
		pairs := make([dynamic]Impl_Pair, 0, len(existing.instances), context.temp_allocator)
		queued: for instance in existing.instances {
			for waiting in k.c.queued_instances {
				if waiting.instance == instance {
					continue queued
				}
			}
			append(&pairs, Impl_Pair{instance, block})
		}
		install_generic_impl_blocks(k, pairs[:])
	}
}

// Marks each method of the block whose signature applies the block's type to more
// than the instance's own arguments, as `-> Option(^T)` in `impl Option($T)`: every
// instance would need the next one's signatures. Such a method is a template, whose
// signature is resolved for the calls that find it (design.md "Generics").
@(private = "file")
mark_growing_methods :: proc(k: ^Checker, block: ^Generic_Impl) {
	for member in block.item.members {
		d, is_decl := member.(^Decl)
		literal := is_decl ? decl_proc_literal(d) : nil
		if literal == nil || literal.signature == nil || decl_hook_kind(d) != .None {
			continue
		}
		result := literal.signature.result
		literal.grows = result != nil && type_grows(k, block, result.type)
		for parameter in literal.signature.params {
			literal.grows ||= type_grows(k, block, parameter.type)
		}
	}
}

// Whether `e` applies the block's type with a type built around one of the block's
// bare `$` names in that name's own place. Any other argument may be a smaller type.
@(private = "file")
type_grows :: proc(k: ^Checker, block: ^Generic_Impl, e: Expr) -> bool {
	if call, is_call := e.(^Expr_Call); is_call && len(call.args) == len(block.args) &&
	   named_callee_symbol(k, call.callee) == block.template {
		for written, index in block.args {
			poly, bare := written.(^Type_Poly)
			if bare && type_wraps_name(k, call.args[index].value, poly.name.text) {
				return true
			}
		}
	}
	for part in type_pattern_parts(e) {
		if type_grows(k, block, part) {
			return true
		}
	}
	return false
}

// Whether `e` is built around the type `name`, at any depth: by a built-in type
// constructor or a generic record. A compile-time call may compute any type.
@(private = "file")
type_wraps_name :: proc(k: ^Checker, e: Expr, name: string) -> bool {
	if call, is_call := e.(^Expr_Call); is_call && !predeclared_callee(k, call.callee, "Box") {
		sym := symbol_of(k.c, named_callee_symbol(k, call.callee))
		if sym == nil || declaration_generic_kind(sym.decl) != .Record {
			return false
		}
	}
	for part in type_pattern_parts(e) {
		if ident, is_ident := part.(^Expr_Ident); is_ident && ident.name == name || type_wraps_name(k, part, name) {
			return true
		}
	}
	return false
}

// A generic `impl` subject with the wrong argument count, or a written argument
// that does not resolve, would silently match no instance. A member no instance
// can declare would be silently dropped from all of them.
check_generic_impl_subject :: proc(k: ^Checker, item: ^Item_Impl) {
	if _, template := impl_subject_generic(k, item); template != nil {
		for member in item.members {
			if d, is_decl := member.(^Decl); is_decl {
				require_impl_member_form(k, d)
				reject_member_attributes(k, d, item.type)
			}
		}
	}
	// The application the block itself writes. That of an alias the subject
	// names, `impl Names`, is reported by the alias's own declaration.
	call, written := item.type.(^Expr_Call)
	if !written {
		return
	}
	names := new_scope(k.c, k.scope, .Local)
	for arg in call.args {
		for name in pattern_names(arg.value) {
			reject_reserved_name(k, name_identifier(k.c, name), name.span)
			declare_stand_in(k, names, name.text, name.span)
		}
	}
	// A generic type, or a parametric alias that stands for one. An alias's
	// application that is a block on one type was resolved as any subject is,
	// which reported it.
	applies := generic_template_of_callee(k, call.callee, TYPE_GENERICS)
	if applies == nil || (applies.kind == .Alias && item.applies == nil && !type_syntax_has_poly(call)) {
		return
	}
	// No instance resolves the subject as written, so a query is told here what
	// its head names.
	expr_base(call.callee).resolution = Resolution{kind = .Type, symbol = applies.symbol}
	if template_rejected(k, applies) || !generic_application_fits(k, call.args, expr_span(item.type), applies, true) {
		return
	}
	errors := k.c.error_count
	check_subject_parts(k, call, names)
	if k.c.error_count > errors {
		note_unmarked_subject(k, call)
	}
}

// Each part of a pattern in a block's subject, against what it is bound by. `names`
// stands in for the subject's `$` names: a part may name one another part binds, as in
// `Pair($T, T)` and `Pair($T, Vec(T, $N))`, and what it means waits for an instance.
@(private = "file")
check_subject_parts :: proc(k: ^Checker, pattern: Expr, names: ^Scope) {
	for position in pattern_positions(k, pattern) {
		// The template said why, as this parameter's type names no other.
		if position.kind == INVALID_TYPE && position.dependent_on == nil {
			continue
		}
		check_subject_argument(k, position.part, position.kind, names)
	}
}

// One part of a subject: a type for `TYPE_TYPE`, or a constant of type `wanted`,
// which is INVALID_TYPE where an earlier argument decides it: only constness is
// then known, as for `$V` in `struct($T: type, $V: T)`.
@(private = "file")
check_subject_argument :: proc(k: ^Checker, e: Expr, wanted: Type_Id, names: ^Scope) {
	is_type := wanted == TYPE_TYPE
	if type_syntax_has_poly(e) {
		if is_type {
			check_subject_pattern(k, e, names)
		}
		return
	}
	if _, reached := check_against_stand_ins(k, names, e, is_type); reached {
		return
	}
	if is_type {
		resolve_type_reporting(k, e)
		return
	}
	if check_single_expr(k, e, wanted) == INVALID_TYPE {
		return
	}
	value, evaluated := require_const(k, e, "a generic argument", "L0432")
	if !evaluated || wanted == INVALID_TYPE {
		return
	}
	if _, problem := convert_generic_value(k, value, expr_base(e).type, wanted); problem != "" {
		errorf(k.c, expr_span(e), "L0432", "%s", problem)
	}
}

// The concrete parts of a pattern. One that names nothing would match no instance.
@(private = "file")
check_subject_pattern :: proc(k: ^Checker, pattern: Expr, names: ^Scope) {
	#partial switch v in pattern {
	case ^Type_Dyn:
		if call, is_call := v.interface_expr.(^Expr_Call); is_call {
			if info := dyn_interface(k, v, call.callee); info == nil || !dyn_arguments_fit(k, v, info, len(call.args)) {
				return
			}
		}
	case ^Expr_Call:
		if !predeclared_callee(k, v.callee, "Simd", "Box", "Range") {
			applies := generic_template_of_callee(k, v.callee, TYPE_GENERICS)
			if applies == nil {
				report_unresolved_type(k, pattern)
				return
			}
			if template_rejected(k, applies) || !generic_application_fits(k, v.args, v.span, applies, true) {
				return
			}
		}
	}
	check_subject_parts(k, pattern, names)
}

// A public procedure on a generic extension gets its package name as an empty
// group before any instance exists; instances fill it, whichever generic type
// they are of.
@(private = "file")
register_generic_extension_groups :: proc(k: ^Checker, block: ^Generic_Impl) {
	if block.item.kind != .Extend {
		return
	}
	pkg := package_of(k.c, block.pkg)
	if pkg == nil || pkg.scope == nil {
		return
	}
	for member in block.item.members {
		d, is_decl := member.(^Decl)
		if !is_decl || d.kind != .Const || decl_proc_literal(d) == nil || !declaration_is_public(k, d) {
			continue
		}
		for name in d.names {
			if name.text == "_" {
				continue
			}
			name_id := name_identifier(k.c, name)
			// Never displaces a name the package already owns, and another generic
			// extension's group is this name's too.
			if _, taken := pkg.scope.names[name_id]; taken {
				continue
			}
			group := new_symbol(k.c, Symbol {
				name          = name_id,
				span          = name.span,
				kind          = .Proc_Group,
				pkg           = block.pkg,
				lookup_pkg    = block.pkg,
				def_scope     = block.scope,
				def_file      = block.file,
				def_file_node = block.file_node,
				public        = true,
			})
			pkg.scope.names[name_id] = group
			k.c.extension_groups[group] = make([dynamic]Symbol_Id, 0, 4, k.c.semantic_allocator)
		}
	}
}

// A fresh instance of a generic record, with its fields resolved, whose blocks are
// not installed yet.
Queued_Instance :: struct {
	template: ^Generic_Template,
	instance: ^Instance,
}

// Installs every matching block on a fresh instance. One that refers to a record
// still resolving its fields waits for it: `A(int)` and `B(int)` that name each other
// get their members together, whichever of them the program names first, since a bound
// on either may ask for a member of the other. A lookup that needs it earlier installs
// it then (`settle_installing_members`).
install_generic_impls :: proc(k: ^Checker, template: ^Generic_Template, instance: ^Instance) {
	if len(k.c.generic_impls[template.symbol]) > 0 {
		set_hooks_resolving(k.c, instance.type, true)
		append(&k.c.queued_instances, Queued_Instance{template, instance})
	}
	if k.c.instances_resolving == 0 {
		install_queued_instances(k)
		return
	}
	seen: Type_Walk
	defer delete(seen)
	if !type_names_resolving_instance(k.c, instance.type, &seen) {
		install_queued_instances(k, instance.type)
	}
}

// Whether `type` is, or anywhere names, an instance whose fields are being resolved.
@(private = "file")
type_names_resolving_instance :: proc(c: ^Compiler, type: Type_Id, seen: ^Type_Walk) -> bool {
	info := type_of(c, type)
	if info == nil || !type_walk_enter(seen, type, info) {
		return false
	}
	if info.instance_of != INVALID_SYMBOL && record_resolving(c, info) {
		return true
	}
	for part in type_parts(c, info) {
		if type_names_resolving_instance(c, part, seen) {
			return true
		}
	}
	return false
}

// Installs the queued instances, or only that of `type`, each block after those more
// specialized, so a specialized member wins (tie-breaker 5).
install_queued_instances :: proc(k: ^Checker, type := INVALID_TYPE) {
	if len(k.c.queued_instances) == 0 {
		return
	}
	pairs := make([dynamic]Impl_Pair, context.temp_allocator)
	kept := 0
	for queued in k.c.queued_instances {
		if type != INVALID_TYPE && queued.instance.type != type {
			k.c.queued_instances[kept] = queued
			kept += 1
			continue
		}
		ordered := slice.clone(k.c.generic_impls[queued.template.symbol][:], context.temp_allocator)
		slice.stable_sort_by(ordered, proc(a, b: ^Generic_Impl) -> bool {
			return a.specificity > b.specificity
		})
		for block in ordered {
			append(&pairs, Impl_Pair{queued.instance, block})
		}
	}
	resize(&k.c.queued_instances, kept)
	install_generic_impl_blocks(k, pairs[:])
}

@(private = "file")
Impl_Pair :: struct {
	instance: ^Instance,
	block:    ^Generic_Impl,
}

// One block being installed on one instance.
Impl_Install :: struct {
	instance:  ^Instance,
	block:     ^Generic_Impl,
	clone:     ^Item_Impl,
	scope:     ^Scope,
	conflicts: [dynamic]Impl_Conflict,
	// Members a more specialized block's member keeps out unless that member's
	// bound fails.
	held:      [dynamic]Held_Member,
	// Which of the clone's members have been asked for their bound.
	settled:   []bool,
}

// design.md "where clauses": a member a more specialized one supersedes only if
// that one's bound holds, kept aside until the bound is evaluated. Its symbol is
// marked superseded meanwhile; `symbol` is cleared once it is settled.
@(private = "file")
Held_Member :: struct {
	key:       Impl_Member_Key,
	name:      Name,
	candidate: Impl_Candidate,
	// Held for its own bound, not a supplier's: its block arrived after the
	// instance had the name, so it changes what the name means only if its bound
	// holds.
	late:      bool,
}

// design.md "Lifecycle hooks and resource types": a hook counts wherever it is
// written among the blocks. So every member of every block is declared first,
// which makes each hook's role known, and the hooks' bounds are evaluated before
// any other member's: a bound on `helper` that asks `is_copyable` sees a
// `hook(copy)` written after it, in this block or another. A hook's own bound
// that asks gets what is known so far (`Type_Info.hooks_resolving`).
//
// A bound that asks for a member whose own bound is still to be evaluated has it
// evaluated then (`settle_installing_members`), so neither the order of a block's
// members nor that of the instances decides an answer. A member held behind a more
// specialized one is settled with it.
@(private = "file")
install_generic_impl_blocks :: proc(k: ^Checker, pairs: []Impl_Pair) {
	installs := make([dynamic]Impl_Install, 0, len(pairs), context.temp_allocator)
	for pair in pairs {
		set_hooks_resolving(k.c, pair.instance.type, true)
	}
	for pair in pairs {
		if install, matched := declare_generic_impl_block(k, pair.instance, pair.block); matched {
			append(&installs, install)
		}
	}
	append(&k.c.installing, installs[:])
	settle_install_members(k, installs[:], hooks = true)
	for pair in pairs {
		set_hooks_resolving(k.c, pair.instance.type, false)
	}
	settle_install_members(k, installs[:], hooks = false)
	pop(&k.c.installing)
	for install in installs {
		instance := install.instance
		location := impl_install_location(install)
		saved := enter_generic_location(k, location)
		// Groups go last: a group declared before its members must not take one in
		// before its bound has excluded it.
		for member in install.clone.members {
			if d, is_decl := member.(^Decl); is_decl && decl_is_proc_group(d) && !decl_replaced(k.c, d) {
				resolve_declaration_signature(k, d)
			}
		}
		for member in install.clone.members {
			if delegate, is_delegate := member.(^Item_Delegate); is_delegate {
				check_delegate(k, delegate, instance.type, install.clone.kind, location.pkg)
			}
		}
		append(&k.c.pending_impl_instances, Pending_Impl {
			item = install.clone, block = install.block, location = location, conflicts = install.conflicts[:],
		})
		k.location = saved
	}
}

// Reacquires the type: resolving a member may grow the type store.
set_hooks_resolving :: proc(c: ^Compiler, type: Type_Id, resolving: bool) {
	if info := type_of(c, type); info != nil && info.hooks_resolving != resolving {
		info.hooks_resolving = resolving
		c.definitions_open += resolving ? 1 : -1
	}
}

@(private = "file")
impl_install_location :: proc(install: Impl_Install) -> Generic_Location {
	location := install.block.location
	location.scope = install.scope
	location.impl_type = install.instance.type
	return location
}

// The blocks' lifecycle hooks, or their other members.
@(private = "file")
settle_install_members :: proc(k: ^Checker, installs: []Impl_Install, hooks: bool) {
	for &install in installs {
		for member, index in install.clone.members {
			if d, is_decl := member.(^Decl); is_decl && decl_is_lifecycle_hook(d) == hooks {
				settle_install_member(k, &install, index)
			}
		}
	}
}

// Settles, ahead of its turn, what a lookup of `name`, or of the operator `operator`,
// in the members of `type` may find: an instance still queued gets its blocks, and one
// being given them has the bounds of those members evaluated. A bound that leads back
// to its own member finds that member as it is.
settle_installing_members :: proc(k: ^Checker, type: Type_Id, name := INVALID_IDENTIFIER, operator := "") {
	for queued in k.c.queued_instances {
		if queued.instance.type == type {
			install_queued_instances(k, type)
			break
		}
	}
	#reverse for installs in k.c.installing {
		for &install in installs {
			if install.instance.type != type {
				continue
			}
			for member, index in install.clone.members {
				d, is_decl := member.(^Decl)
				if !is_decl || install.settled[index] {
					continue
				}
				wanted := false
				if operator != "" {
					symbol, _ := decl_role(d)
					wanted = symbol == operator
				} else {
					for written in d.names {
						wanted ||= name_identifier(k.c, written) == name
					}
				}
				if wanted {
					settle_install_member(k, &install, index)
				}
			}
		}
	}
}

// Resolves one member that is not a group and evaluates its bound, or joins it to the
// instance if it is held and no supplier's bound kept it out.
@(private = "file")
settle_install_member :: proc(k: ^Checker, install: ^Impl_Install, index: int) {
	d := install.clone.members[index].(^Decl)
	if install.settled[index] || decl_is_proc_group(d) {
		return
	}
	install.settled[index] = true
	if !decl_replaced(k.c, d) {
		resolve_impl_member(k, install, d)
	}
	for &held in install.held {
		if sym := symbol_of(k.c, held.candidate.symbol); sym != nil && sym.decl == d {
			settle_held_member(k, install, &held)
			// Still held: the supplier's own bound led here, and its turn comes again.
			install.settled[index] &&= held.candidate.symbol == INVALID_SYMBOL
		}
	}
}

@(private = "file")
resolve_impl_member :: proc(k: ^Checker, install: ^Impl_Install, d: ^Decl) {
	saved := enter_generic_location(k, impl_install_location(install^))
	outer := enter_instance_members(k.c, install.instance)
	defer k.c.instantiations_below = outer
	before := len(k.c.diagnostics)
	resolve_declaration_signature(k, d)
	exclude_member_on_failed_bound(k, d)
	note_instance(k, install.instance, before)
	k.location = saved
}

// Whether no name `d` declares is a member of the instance as things stand: each is
// superseded, held, or never got a symbol, as one a more specialized block supplies.
// `_` names no member, so what it is given is checked all the same.
@(private = "file")
decl_replaced :: proc(c: ^Compiler, d: ^Decl) -> bool {
	for id, index in d.symbols {
		if sym := symbol_of(c, id); sym != nil ? !sym.superseded : d.names[index].text == "_" {
			return false
		}
	}
	return len(d.symbols) > 0
}

@(private = "file")
declare_generic_impl_block :: proc(k: ^Checker, instance: ^Instance, block: ^Generic_Impl) -> (install: Impl_Install, matched: bool) {
	if len(block.args) != len(instance.bindings) {
		return
	}
	scope := new_scope(k.c, block.scope, .Local)
	scope.instance = instance
	location := block.location
	location.scope = scope
	saved := enter_generic_location(k, location)
	defer k.location = saved

	applies := block.alias != nil ? alias_subject_matches(k, block.alias, instance, scope) : written_arguments_match(k, block, instance, scope)
	if !applies {
		return
	}

	clone := clone_impl(k.c, block.item)
	clone.subject = instance.type
	clone.declared = true
	k.impl_type = instance.type
	install = Impl_Install {
		instance  = instance,
		block     = block,
		clone     = clone,
		scope     = scope,
		conflicts = make([dynamic]Impl_Conflict, 0, 0, k.c.semantic_allocator),
		held      = make([dynamic]Held_Member, 0, 0, context.temp_allocator),
		settled   = make([]bool, len(clone.members), context.temp_allocator),
	}
	declare_instance_impl_members(k, &install)
	return install, true
}

// Whether a block's written arguments are the instance's, binding the block's
// `$` names in `scope`. A written argument that differs from the bound one
// skips this instance; `check_generic_impl_subject` reports one that could
// never match, so each comparison here is a speculation whose diagnostics are
// rolled back. A pattern binds its `$` names as a parameter's does, so
// `impl Pair($T, $T)` needs both arguments equal and `impl Box([]$E)` binds `E`.
// Resolving `Pair($T, Vec(T, $U))` must not make a `Vec` the program never names, and
// one that does not exist is no part of the instance (`Compiler.finding_instances`).
@(private = "file")
written_arguments_match :: proc(k: ^Checker, block: ^Generic_Impl, instance: ^Instance, scope: ^Scope) -> bool {
	saved := k.location
	defer k.location = saved
	if block.args_from != INVALID_SYMBOL {
		enter_generic_location(k, declaration_location(k.c, symbol_of(k.c, block.args_from)))
	}
	k.c.finding_instances += 1
	defer k.c.finding_instances -= 1
	bindings := make([dynamic]Generic_Binding, 0, len(block.args), context.temp_allocator)
	// Every name first, since an argument's pattern may name one a later argument
	// binds.
	for written, index in block.args {
		if !match_generic_arg(k, written, instance.bindings[index].arg, scope, &bindings) {
			return false
		}
	}
	for written, index in block.args {
		bound := instance.bindings[index].arg
		// A bare `$T` asks for nothing the matcher has not bound.
		if _, bare := written.(^Type_Poly); bare {
			continue
		}
		// The matcher binds the `$` names and leaves concrete parts to overload
		// ranking, which installation never reaches: `[2]$E` must not take `[3]int`,
		// nor `Pair(int, $T)` take `Pair(bool, int)`.
		if bound.is_type {
			probe := begin_probe(k.c)
			// A copy: type syntax keeps what it denoted, which the block's next
			// instance would then be compared with.
			resolved := resolve_type_syntax(k, clone_expr(k.c, written))
			end_probe(k.c, probe)
			if resolved != bound.type {
				return false
			}
			continue
		}
		if type_syntax_has_poly(written) {
			continue
		}
		folded, evaluated := Const_Value{}, false
		finding := pause_finding_instances(k.c)
		defer k.c.finding_instances = finding
		probe := begin_probe(k.c)
		constant := clone_expr(k.c, written)
		if check_single_expr(k, constant, bound.value_type) != INVALID_TYPE {
			folded, evaluated = require_const(k, constant, "a generic argument", "L0432")
			if evaluated {
				folded, evaluated = convert_const(k.c, folded, bound.value_type, false)
			}
		}
		end_probe(k.c, probe)
		if !evaluated || !generic_arg_equal(k.c, Generic_Arg{value = folded, value_type = bound.value_type}, bound) {
			return false
		}
	}
	return true
}

// design.md "Parametric aliases": whether the instance is an application of
// the alias a block's subject applies, binding the block's `$` names in
// `scope`. The alias's body is matched where the alias is declared and the
// written arguments where the block is (`match_alias_pattern`). As for a
// written argument, the matcher leaves concrete parts alone, so the subject
// with its names bound must then denote the instance: `impl Io_Result($T)`
// does not take `Result(int, Other_Error)`. Resolving the subject would make
// `Result(int, Io_Error)` to learn that, one instance for each that nearly
// matched, so the instance is looked up instead.
@(private = "file")
alias_subject_matches :: proc(k: ^Checker, subject: ^Expr_Call, instance: ^Instance, scope: ^Scope) -> bool {
	// A copy, since a checked argument keeps what it denoted. Its heads are
	// read before the block's `$` names are bound: `impl Short($Short)` binds
	// one spelled as its alias is.
	head, _ := alias_expansion_head(k, clone_expr(k.c, subject).(^Expr_Call))
	bindings := make([dynamic]Generic_Binding, 0, len(subject.args), context.temp_allocator)
	if head.record == nil || !match_type_pattern(k, subject, instance.type, scope, &bindings) {
		return false
	}
	probe := begin_probe(k.c)
	k.c.finding_instances += 1
	existing := existing_expansion_instance(k, head)
	k.c.finding_instances -= 1
	end_probe(k.c, probe)
	return existing == instance
}

decl_is_proc_group :: proc(d: ^Decl) -> bool {
	if len(d.values) != 1 {
		return false
	}
	_, is_group := d.values[0].(^Expr_Proc_Group)
	return is_group
}

// The operator a member declares, or "", and its hook.
@(private = "file")
decl_role :: proc(d: ^Decl) -> (operator: string, hook: Hook_Kind) {
	wrapper, is_wrapper := decl_value(d).(^Expr_Operator)
	return wrapper.symbol if is_wrapper else "", wrapper.hook if is_wrapper else .None
}

// design.md "where clauses": a method whose bound fails is dropped from that
// instance, as `Small_Array` drops copying methods for a move-only `T`.
// Evaluated beside the signature, since calls resolve before bodies.
@(private = "file")
exclude_member_on_failed_bound :: proc(k: ^Checker, d: ^Decl) {
	bounds := instance_bounds(k.c, d)
	if len(bounds) == 0 || len(d.symbols) == 0 || d.symbols[0] == INVALID_SYMBOL {
		return
	}
	symbol := symbol_of(k.c, d.symbols[0])
	if symbol == nil {
		return
	}
	name := identifier_text(k.c, symbol.name)
	// A malformed bound is reported and keeps the member, rather than removing it
	// over a typo.
	errors := k.c.error_count
	literal := decl_proc_literal(d)
	ok := check_where_clauses(k, bounds, literal.span, name, report = false, report_malformed = true)
	symbol.bound_pending = false
	if !ok && k.c.error_count == errors {
		symbol.bound_excluded = true
	}
}

// The bounds of the method `d` that each instance evaluates. One naming a generic
// parameter of the method's own waits for a call to instantiate it; the others are
// copied, since that call reads them again.
@(private = "file")
instance_bounds :: proc(c: ^Compiler, d: ^Decl) -> []Expr {
	literal := decl_proc_literal(d)
	if literal == nil || len(literal.where_clauses) == 0 || !proc_signature_is_generic(literal) {
		return literal == nil ? nil : literal.where_clauses
	}
	own := make([dynamic]string, context.temp_allocator)
	for name in signature_poly_names(literal) {
		append(&own, name.text)
	}
	bounds := make([dynamic]Expr, context.temp_allocator)
	for clause in literal.where_clauses {
		if !reads_any_name(clause, own[:]) {
			append(&bounds, clone_expr(c, clause))
		}
	}
	return bounds[:]
}

// Members of an instantiated block. A name a more specialized block already
// supplied is left alone, or held while that block's bound is pending; one this
// block is more specialized than every supplier of is taken over; a crossed one
// is kept beside the others for a use to find ambiguous (design.md "Generic
// types": tie-breaker 5). A block that arrives after the instance has the name
// does either, and one that conflicts does so, only once its own bound holds
// (`Held_Member.late`).
@(private = "file")
declare_instance_impl_members :: proc(k: ^Checker, install: ^Impl_Install) {
	item := install.clone
	added := make([dynamic]Symbol_Id, 0, len(item.members), context.temp_allocator)
	for member in item.members {
		d, is_decl := member.(^Decl)
		if !is_decl || d.kind != .Const {
			continue
		}
		symbols := make([]Symbol_Id, len(d.names), k.c.semantic_allocator)
		d.top_level = true
		for name, index in d.names {
			symbols[index] = declare_instance_impl_member(k, install, d, name, &added)
		}
		d.symbols = symbols
	}
	install_impl_members(k, item.kind, install.instance.type, added[:], install.block.pkg)
}

@(private = "file")
declare_instance_impl_member :: proc(
	k: ^Checker, install: ^Impl_Install, d: ^Decl, name: Name, added: ^[dynamic]Symbol_Id,
) -> Symbol_Id {
	if name.text == "_" {
		return INVALID_SYMBOL
	}
	instance := install.instance
	block, kind, subject := install.block, install.clone.kind, instance.type
	name_id := name_identifier(k.c, name)
	key := Impl_Member_Key{name = name_id, kind = kind, pkg = kind == .Impl ? INVALID_PACKAGE : block.pkg}
	current := member_named(k.c, impl_member_table(k, kind, subject, block.pkg), name_id)
	judgement: Impl_Judgement
	bounded := len(instance_bounds(k.c, d)) > 0
	late := false
	if current != INVALID_SYMBOL {
		// A name from outside the generic blocks keeps its meaning.
		candidates := instance.impl_candidates[key]
		if len(candidates) == 0 {
			return INVALID_SYMBOL
		}
		judgement = judge_impl_candidate(k, candidates[:], block, d, name_id)
		#partial switch judgement.verdict {
		case .Lose:
			return INVALID_SYMBOL
		case .Conflict:
			if !bounded {
				append(&install.conflicts, Impl_Conflict{name = name, other = judgement.other})
				return INVALID_SYMBOL
			}
			judgement.verdict, late = .Hold, true
		case .Join:
			// The block arrived after the name had a meaning here. Taking a
			// candidate's place or changing a name already looked up needs this
			// member's own bound to hold, so one with a bound waits for it.
			looked_up := symbol_of(k.c, current).looked_up
			switch {
			case bounded && (looked_up || len(judgement.superseded) > 0):
				judgement.verdict, late = .Hold, true
			case looked_up:
				append(&install.conflicts, Impl_Conflict{name = name, other = candidates[0].block, late = !judgement.crossed})
				return INVALID_SYMBOL
			}
		}
	}
	if clash := impl_member_clash(k, subject, name.text, name_id, added[:]); clash != "" {
		errorf(k.c, name.span, "L0409", "`%s` already has a %s `%s`", type_name(k.c, subject), clash, name.text)
		return INVALID_SYMBOL
	}
	id := new_impl_member(k, d, name, name_id, subject, block.pkg)
	symbol_of(k.c, id).bound_pending = bounded
	candidate := Impl_Candidate{symbol = id, block = block}
	#partial switch judgement.verdict {
	case .Hold:
		symbol_of(k.c, id).superseded = true
		append(&install.held, Held_Member{key = key, name = name, candidate = candidate, late = late})
		return id
	case .Fall_Back:
		join_public_fallback(k, key, candidate, current)
		return id
	}
	if current == INVALID_SYMBOL {
		append(added, id)
	}
	join_impl_candidates(k, instance, key, candidate, judgement.superseded, current)
	return id
}

@(private = "file")
Impl_Verdict :: enum {
	Join,
	Hold,
	Lose,
	// It loses, but stays what packages that cannot see the winner find.
	Fall_Back,
	Conflict,
}

@(private = "file")
Impl_Judgement :: struct {
	verdict:    Impl_Verdict,
	// For one that joins, the indices, ascending, of the candidates it supersedes:
	// those its block is more specialized than, and those whose bound failed.
	superseded: []int,
	// The block it conflicts with.
	other:      ^Generic_Impl,
	// Some candidate stays beside it.
	crossed:    bool,
}

// Whether `block`'s member joins the candidates for its name. A more specialized
// supplier makes it lose, and an equal one or some crossed ones
// (`crossing_conflicts`) are a conflict; while such a supplier's bound may still
// exclude it, the member is held instead.
@(private = "file")
judge_impl_candidate :: proc(
	k: ^Checker, candidates: []Impl_Candidate, block: ^Generic_Impl, d: ^Decl, name: Identifier_Id,
) -> (out: Impl_Judgement) {
	superseded := make([dynamic]int, 0, len(candidates), context.temp_allocator)
	held := false
	for candidate, index in candidates {
		sym := symbol_of(k.c, candidate.symbol)
		if sym.bound_excluded {
			append(&superseded, index)
			continue
		}
		switch pattern_relations(candidate.block.args, block.args) {
		case .Left:
			if !sym.bound_pending {
				return {verdict = hides_public_member(k, sym.decl, d, name) ? .Fall_Back : .Lose}
			}
			held = true
		case .Equal:
			held ||= sym.bound_pending
			out.other = candidate.block
		case .Crossed:
			if crossing_conflicts(k, sym.decl, d, name) {
				held ||= sym.bound_pending
				out.other = candidate.block
			} else {
				out.crossed = true
			}
		case .Right:
			append(&superseded, index)
		}
	}
	out.superseded = superseded[:]
	switch {
	case held:             out.verdict = .Hold
	case out.other != nil: out.verdict = .Conflict
	}
	return
}

// Whether two members of one name from crossed blocks cannot stand side by side for a
// use to choose between. No use chooses a constant. Nor does one name a lifecycle
// hook, an `==` or a `hash`: a type has one of each, which the compiler runs. Two
// different roles are no overloads of each other.
@(private = "file")
crossing_conflicts :: proc(k: ^Checker, a, b: ^Decl, name: Identifier_Id) -> bool {
	if decl_proc_literal(a) == nil || decl_proc_literal(b) == nil {
		return true
	}
	operator, hook := decl_role(a)
	other_operator, other_hook := decl_role(b)
	return operator != other_operator || hook != other_hook || hook == .Copy || hook == .Drop || operator == "==" ||
		identifier_text(k.c, name) == "hash"
}

// design.md "Generic types": the more specialized member wins where both are visible,
// so the public `general` stays what other packages find in place of a private
// `special`. Not one whose role the compiler itself gives a meaning, which a type has
// once, whoever asks.
@(private = "file")
hides_public_member :: proc(k: ^Checker, special, general: ^Decl, name: Identifier_Id) -> bool {
	if declaration_is_public(k, special) || !declaration_is_public(k, general) {
		return false
	}
	for d in ([2]^Decl{special, general}) {
		if _, has_role := decl_value(d).(^Expr_Operator); has_role {
			return false
		}
	}
	switch identifier_text(k.c, name) {
	case "hash", "format", "iter", "next", "Element", "Iterator":
		return false
	}
	return true
}

// Settles a held member unless a more specialized supplier's bound is still being
// evaluated, further up: if they all failed, it joins the instance with its own
// bound evaluated now, as it would have been had it never been held. A late
// member whose bound holds finds its name already looked up as any late member
// does: a conflict, where one whose bound failed leaves the name alone.
@(private = "file")
settle_held_member :: proc(k: ^Checker, install: ^Impl_Install, held: ^Held_Member) {
	instance := install.instance
	settle_installing_members(k, instance.type, held.key.name)
	sym := symbol_of(k.c, held.candidate.symbol)
	if sym == nil {
		return
	}
	judgement := judge_impl_candidate(k, instance.impl_candidates[held.key][:], install.block, sym.decl, held.key.name)
	if judgement.verdict == .Hold {
		return
	}
	candidate := held.candidate
	held.candidate.symbol = INVALID_SYMBOL
	if judgement.verdict == .Lose {
		return
	}
	sym.superseded = false
	resolve_impl_member(k, install, sym.decl)
	if sym.bound_excluded {
		return
	}
	// Its bound may have settled others of its name.
	judgement = judge_impl_candidate(k, instance.impl_candidates[held.key][:], install.block, sym.decl, held.key.name)
	current := member_named(k.c, impl_member_table(k, held.key.kind, instance.type, install.block.pkg), held.key.name)
	#partial switch judgement.verdict {
	case .Fall_Back:
		join_public_fallback(k, held.key, candidate, current)
		return
	case .Conflict:
		sym.superseded = true
		append(&install.conflicts, Impl_Conflict{name = held.name, other = judgement.other})
		return
	}
	if held.late && current != INVALID_SYMBOL && symbol_of(k.c, current).looked_up {
		sym.superseded = true
		other := instance.impl_candidates[held.key][0].block
		append(&install.conflicts, Impl_Conflict{name = held.name, other = other, late = !judgement.crossed})
		return
	}
	join_impl_candidates(k, instance, held.key, candidate, judgement.superseded, current)
}

// Keeps `candidate` for the packages that cannot see the private member in the table,
// `current`. The first is the most specialized.
@(private = "file")
join_public_fallback :: proc(k: ^Checker, key: Impl_Member_Key, candidate: Impl_Candidate, current: Symbol_Id) {
	winner := symbol_of(k.c, current)
	if winner.public_fallback != INVALID_SYMBOL {
		symbol_of(k.c, candidate.symbol).superseded = true
		return
	}
	winner.public_fallback = candidate.symbol
	register_instance_extension_name(k, key, candidate)
}

// Adds `candidate` in place of the candidates it supersedes, and puts the
// survivor, or a group of the crossed survivors, in the table where `current`
// was.
@(private = "file")
join_impl_candidates :: proc(
	k: ^Checker, instance: ^Instance, key: Impl_Member_Key, candidate: Impl_Candidate, superseded: []int, current: Symbol_Id,
) {
	member := symbol_of(k.c, candidate.symbol)
	register_instance_extension_name(k, key, candidate)
	_, stored, inserted, _ := map_entry(&instance.impl_candidates, key)
	if inserted {
		stored^ = make([dynamic]Impl_Candidate, 0, 1, k.c.semantic_allocator)
	}
	fallback := current == INVALID_SYMBOL ? INVALID_SYMBOL : symbol_of(k.c, current).public_fallback
	#reverse for index in superseded {
		replaced := stored[index]
		ordered_remove(stored, index)
		sym := symbol_of(k.c, replaced.symbol)
		if fallback == INVALID_SYMBOL && !sym.bound_excluded && hides_public_member(k, member.decl, sym.decl, key.name) {
			fallback = replaced.symbol
			continue
		}
		// Never checked or emitted for this instance.
		sym.superseded = true
		withdraw_instance_extension_name(k, replaced, key.name)
	}
	append(stored, candidate)
	if current == INVALID_SYMBOL {
		return
	}
	survivors := stored[:]
	entry := candidate.symbol
	if len(survivors) > 1 {
		members := make([]Symbol_Id, len(survivors), k.c.semantic_allocator)
		public := false
		for survivor, index in survivors {
			members[index] = survivor.symbol
			public ||= symbol_of(k.c, survivor.symbol).public
		}
		// The survivors share a role (`crossing_conflicts`).
		operator, _ := decl_role(member.decl)
		entry = new_symbol(k.c, Symbol {
			name        = key.name,
			span        = member.span,
			kind        = .Proc_Group,
			pkg         = candidate.block.pkg,
			lookup_pkg  = candidate.block.pkg,
			owner_type  = instance.type,
			operator    = operator,
			public      = public,
			members     = members,
		})
	}
	symbol_of(k.c, entry).public_fallback = fallback
	replace_impl_member(k, key.kind, instance.type, candidate.block.pkg, current, entry)
}

// The members of the group `sym` that the lookup in progress may find: all of one that
// is written, which stands for them, and those visible of one crossed blocks made
// (`join_impl_candidates`), which only gathers them.
append_group_members :: proc(k: ^Checker, sym: ^Symbol, out: ^[dynamic]Symbol_Id) {
	for nested in sym.members {
		if member := symbol_of(k.c, nested); !member.bound_excluded && (sym.decl != nil || member_is_visible(k, member)) {
			append(out, nested)
		}
	}
}

@(private = "file")
impl_block_member_name :: proc(k: ^Checker, block: ^Generic_Impl, name: Identifier_Id) -> ^Name {
	for member in block.item.members {
		if d, is_decl := member.(^Decl); is_decl && d.kind == .Const {
			for &written in d.names {
				if name_identifier(k.c, written) == name {
					return &written
				}
			}
		}
	}
	return nil
}

// The group `register_generic_extension_groups` reserved for `name` in a block's
// package. A name the package uses for something else keeps its meaning, so it
// has none.
@(private = "file")
extension_group_members :: proc(
	k: ^Checker, block: ^Generic_Impl, name: Identifier_Id,
) -> (group: ^Symbol, members: ^[dynamic]Symbol_Id) {
	pkg := package_of(k.c, block.pkg)
	if pkg == nil || pkg.scope == nil {
		return
	}
	id := pkg.scope.names[name]
	return symbol_of(k.c, id), &k.c.extension_groups[id]
}

// design.md "Methods and implementation blocks": a public extension procedure also
// gets its plain package-qualified spelling, in a group each instance adds its own to.
// A constant has none, since each instance gives it its own value.
@(private = "file")
register_instance_extension_name :: proc(k: ^Checker, key: Impl_Member_Key, candidate: Impl_Candidate) {
	member := symbol_of(k.c, candidate.symbol)
	if key.kind != .Extend || !member.public || member.kind != .Proc {
		return
	}
	if group, members := extension_group_members(k, candidate.block, key.name); members != nil {
		append(members, candidate.symbol)
		group.members = members[:]
	}
}

// Takes a superseded candidate out of the group its name joined, if any.
@(private = "file")
withdraw_instance_extension_name :: proc(k: ^Checker, candidate: Impl_Candidate, name: Identifier_Id) {
	group, members := extension_group_members(k, candidate.block, name)
	if members == nil {
		return
	}
	if index, found := slice.linear_search(members[:], candidate.symbol); found {
		ordered_remove(members, index)
		group.members = members[:]
	}
}

// Positions the checker in the instantiated block that declares `sym`, as
// `check_pending_impl_instances` will: a compile-time call can need a member's
// body before that pass reaches it. False for any other symbol. The caller
// restores its own location.
enter_instance_impl_member :: proc(k: ^Checker, sym: ^Symbol) -> bool {
	scope := sym.def_scope
	if sym.instance_of != INVALID_SYMBOL || sym.owner_type == INVALID_TYPE || scope == nil ||
	   scope.instance == nil || scope.instance.type != sym.owner_type {
		return false
	}
	enter_generic_location(k, declaration_location(k.c, sym))
	return true
}

// The block instances discovered so far are checked after the package that
// requested them, so a method's body sees every instantiation its own signature
// created.
check_pending_impl_instances :: proc(k: ^Checker) {
	for {
		for k.c.next_pending_impl < len(k.c.pending_impl_instances) {
			pending := k.c.pending_impl_instances[k.c.next_pending_impl]
			k.c.next_pending_impl += 1
			check_pending_impl_instance(k, pending)
		}
		// An instance's body may have asked about a union, as a package's did.
		check_deferred_union_zeros(k)
		check_deferred_escape_parts(k)

		// What the reads select may instantiate a block.
		if !check_pending_private_reads(k) {
			return
		}
	}
}

@(private = "file")
check_pending_impl_instance :: proc(k: ^Checker, pending: Pending_Impl) {
	saved := enter_generic_location(k, pending.location)
	defer k.location = saved
	outer := enter_instance_members(k.c, pending.scope.instance)
	defer k.c.instantiations_below = outer
	before := len(k.c.diagnostics)
	defer note_instance(k, pending.scope.instance, before)
	report_impl_conflicts(k, pending)
	for member in pending.item.members {
		if d, is_decl := member.(^Decl); is_decl && !decl_replaced(k.c, d) {
			check_decl(k, d)
		}
	}
	validate_instance_hooks(k, pending.item)
	// As for an ordinary block, a written associated type answers to the
	// signatures whether or not a lookup reaches it.
	ensure_derived_members(k, pending.impl_type)
	// Each constant has its type now.
	check_instance_private_names(k, pending)
	enroll_impl_members(k, pending)
}

@(private = "file")
report_impl_conflicts :: proc(k: ^Checker, pending: Pending_Impl) {
	for conflict in pending.conflicts {
		if conflict_settled(k, pending, conflict) {
			continue
		}
		subject := type_name(k.c, pending.impl_type)
		if conflict.late {
			errorf(
				k.c, conflict.name.span, "L0409",
				"`%s` already has a member `%s`: this block is more specialized, but it is declared after `%s` was first used",
				subject, conflict.name.text, subject,
			)
		} else {
			errorf(
				k.c, conflict.name.span, "L0409",
				"`%s` gets a member `%s` from two `impl` blocks, and neither is more specialized",
				subject, conflict.name.text,
			)
		}
		if other := impl_block_member_name(k, conflict.other, name_identifier(k.c, conflict.name)); other != nil {
			add_notef(k.c, other.span, "the other `%s` is declared here", conflict.name.text)
		}
	}
}

// Whether a block more specialized than the one that conflicted has given the instance
// the name since, which leaves the conflict nothing to decide.
@(private = "file")
conflict_settled :: proc(k: ^Checker, pending: Pending_Impl, conflict: Impl_Conflict) -> bool {
	if conflict.late {
		return false
	}
	key := Impl_Member_Key {
		name = name_identifier(k.c, conflict.name),
		kind = pending.item.kind,
		pkg  = pending.item.kind == .Impl ? INVALID_PACKAGE : pending.pkg,
	}
	for candidate in pending.scope.instance.impl_candidates[key] {
		if !symbol_of(k.c, candidate.symbol).bound_excluded &&
		   pattern_relations(candidate.block.args, pending.block.args) == .Left {
			return true
		}
	}
	return false
}

// Queues the block's procedures for emission with their package's items.
@(private = "file")
enroll_impl_members :: proc(k: ^Checker, pending: Pending_Impl) {
	pkg := package_of(k.c, pending.pkg)
	if pkg == nil {
		return
	}
	for member in pending.item.members {
		d, is_decl := member.(^Decl)
		if !is_decl || len(d.symbols) == 0 || d.symbols[0] == INVALID_SYMBOL || decl_proc_literal(d) == nil {
			continue
		}
		sym := symbol_of(k.c, d.symbols[0])
		// A method whose bound did not hold, or that a more specialized block
		// replaced, is not part of this instantiation: its body was never
		// checked, so there is no body to emit.
		if sym != nil && member_left_out(sym) {
			continue
		}
		append(&pkg.instances, Instance_Decl{symbol = d.symbols[0], decl = d})
	}
}
