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
	using location: Generic_Location,
	// Members another installed block also supplies, reported when the block is
	// checked: installing may happen inside a probe, which would roll them back.
	conflicts: []Impl_Conflict,
}

// A member name two `impl` blocks both give one instance and no use can
// decide: their patterns are equal, the member is not a procedure, or the name
// was already looked up when the later block arrived.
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
	if template not_in k.c.generic_impls {
		k.c.generic_impls[template] = make([dynamic]^Generic_Impl, 0, 2, k.c.semantic_allocator)
	}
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
	register_generic_extension_groups(k, block)
	append(&k.c.generic_impls[template], block)
	item.declared = true
	// A late block still applies to instances that already exist. An instance
	// made while it is installed gets it with the other blocks.
	if existing := k.c.generic_templates[template]; existing != nil {
		install_generic_impl_blocks(k, slice.clone(existing.instances[:], context.temp_allocator), {block})
	}
}

// A generic `impl` subject with the wrong argument count, or a written argument
// that does not resolve, would silently match no instance. A member no instance
// can declare would be silently dropped from all of them.
check_generic_impl_subject :: proc(k: ^Checker, item: ^Item_Impl) {
	if _, template := impl_subject_generic(k, item); template != nil {
		for member in item.members {
			if d, is_decl := member.(^Decl); is_decl {
				require_impl_member_form(k, d)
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
	check_subject_parts(k, call, names, nested = false)
}

// Each part of a pattern in a block's subject, against what it is bound by. `names`
// stands in for the subject's `$` names: a part `nested` in an argument may name one
// another part binds, as in `Pair($T, Vec(T, $N))`, and what it means waits for an
// instance.
@(private = "file")
check_subject_parts :: proc(k: ^Checker, pattern: Expr, names: ^Scope, nested := true) {
	for position in pattern_positions(k, pattern) {
		// The template said why, as this parameter's type names no other.
		if position.kind == INVALID_TYPE && position.dependent_on == nil {
			continue
		}
		check_subject_argument(k, position.part, position.kind, names, nested)
	}
}

// One part of a subject: a type for `TYPE_TYPE`, or a constant of type `wanted`,
// which is INVALID_TYPE where an earlier argument decides it: only constness is
// then known, as for `$V` in `struct($T: type, $V: T)`.
@(private = "file")
check_subject_argument :: proc(k: ^Checker, e: Expr, wanted: Type_Id, names: ^Scope, nested := true) {
	is_type := wanted == TYPE_TYPE
	if type_syntax_has_poly(e) {
		if is_type {
			check_subject_pattern(k, e, names)
		}
		return
	}
	if nested {
		if _, reached := check_against_stand_ins(k, names, e, is_type); reached {
			return
		}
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

// Installs every matching block on a fresh instance, most specialized first, so
// a specialized member wins (tie-breaker 5).
install_generic_impls :: proc(k: ^Checker, template: ^Generic_Template, instance: ^Instance) {
	blocks, found := k.c.generic_impls[template.symbol]
	if !found || len(blocks) == 0 {
		return
	}
	ordered := slice.clone(blocks[:], context.temp_allocator)
	slice.stable_sort_by(ordered, proc(a, b: ^Generic_Impl) -> bool {
		return a.specificity > b.specificity
	})
	install_generic_impl_blocks(k, {instance}, ordered)
}

@(private = "file")
Impl_Install :: struct {
	instance:  ^Instance,
	block:     ^Generic_Impl,
	clone:     ^Item_Impl,
	scope:     ^Scope,
	conflicts: [dynamic]Impl_Conflict,
	// Members a more specialized block's member keeps out unless that member's
	// bound fails.
	held:      [dynamic]Held_Member,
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
	// holds. Every supplier is settled by then, so it is settled at its turn
	// among the block's members, where a sibling's bound after it sees the result.
	late:      bool,
}

// How far the bounds of an instance's members have been evaluated.
@(private = "file")
Bound_Phase :: enum {
	Declared,
	Hooks,
	Members,
}

// design.md "Lifecycle hooks and resource types": a hook counts wherever it is
// written among the blocks. So every member of every block is declared first,
// which makes each hook's role known, and the hooks' bounds are evaluated before
// any other member's: a bound on `helper` that asks `is_copyable` sees a
// `hook(copy)` written after it, in this block or another. A hook's own bound
// that asks gets what is known so far (`Type_Info.hooks_resolving`). A member
// held behind a more specialized one joins as soon as that one's bound fails.
//
// A fresh instance takes every block and a late block every instance there is,
// each phase on all of them before the next: the block is declared on every
// instance before any bound is evaluated, since a bound may ask about another
// instance.
@(private = "file")
install_generic_impl_blocks :: proc(k: ^Checker, instances: []^Instance, blocks: []^Generic_Impl) {
	installs := make([dynamic]Impl_Install, 0, len(instances) * len(blocks), context.temp_allocator)
	for instance in instances {
		set_hooks_resolving(k.c, instance.type, true)
	}
	for block in blocks {
		for instance in instances {
			if install, matched := declare_generic_impl_block(k, instance, block); matched {
				append(&installs, install)
			}
		}
	}
	resolve_impl_members(k, installs[:], hooks = true)
	release_held_members(k, installs[:], .Hooks)
	for instance in instances {
		set_hooks_resolving(k.c, instance.type, false)
	}
	resolve_impl_members(k, installs[:], hooks = false)
	release_held_members(k, installs[:], .Members)
	for install in installs {
		instance := install.instance
		location := impl_install_location(install)
		saved := enter_generic_location(k, location)
		// Groups go last: a group declared before its members must not take one in
		// before its bound has excluded it.
		for member in install.clone.members {
			if d, is_decl := member.(^Decl); is_decl && decl_is_proc_group(d) && !decl_held(k.c, d) {
				resolve_declaration_signature(k, d)
			}
		}
		for member in install.clone.members {
			if delegate, is_delegate := member.(^Item_Delegate); is_delegate {
				check_delegate(k, delegate, instance.type, install.clone.kind, location.pkg)
			}
		}
		append(&k.c.pending_impl_instances, Pending_Impl{item = install.clone, location = location, conflicts = install.conflicts[:]})
		k.location = saved
	}
}

// Reacquires the type: resolving a member may grow the type store.
@(private = "file")
set_hooks_resolving :: proc(c: ^Compiler, type: Type_Id, resolving: bool) {
	if info := type_of(c, type); info != nil {
		info.hooks_resolving = resolving
	}
}

@(private = "file")
impl_install_location :: proc(install: Impl_Install) -> Generic_Location {
	location := install.block.location
	location.scope = install.scope
	location.impl_type = install.instance.type
	return location
}

// The blocks' lifecycle hooks, or their other members that are not groups, each
// with its bound, a block at a time in written order. The installs of one block
// are adjacent, and each member is resolved on all of their instances before
// the next, so a bound that asks about another of those instances finds the
// members written before it settled there too.
@(private = "file")
resolve_impl_members :: proc(k: ^Checker, installs: []Impl_Install, hooks: bool) {
	rest := installs
	for len(rest) > 0 {
		count := 1
		for count < len(rest) && rest[count].block == rest[0].block {
			count += 1
		}
		for index in 0 ..< len(rest[0].clone.members) {
			for &install in rest[:count] {
				resolve_instance_impl_member(k, &install, install.clone.members[index], hooks)
			}
		}
		rest = rest[count:]
	}
}

// A held member waits for `release_held_members`, a late one only for its turn
// here.
@(private = "file")
resolve_instance_impl_member :: proc(k: ^Checker, install: ^Impl_Install, member: Item, hooks: bool) {
	d, is_decl := member.(^Decl)
	if !is_decl || decl_is_proc_group(d) || decl_is_lifecycle_hook(d) != hooks {
		return
	}
	if !decl_held(k.c, d) {
		saved := enter_generic_location(k, impl_install_location(install^))
		resolve_declaration_signature(k, d)
		exclude_member_on_failed_bound(k, d)
		k.location = saved
		return
	}
	for &held in install.held {
		if sym := symbol_of(k.c, held.candidate.symbol); held.late && sym != nil && sym.decl == d {
			settle_held_member(k, install, &held, .Members)
		}
	}
}

// Whether every name `d` declares for the instance is superseded: held, or
// replaced by a more specialized block.
@(private = "file")
decl_held :: proc(c: ^Compiler, d: ^Decl) -> bool {
	held := false
	for id in d.symbols {
		if sym := symbol_of(c, id); sym != nil {
			if !sym.superseded {
				return false
			}
			held = true
		}
	}
	return held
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
@(private = "file")
written_arguments_match :: proc(k: ^Checker, block: ^Generic_Impl, instance: ^Instance, scope: ^Scope) -> bool {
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
	existing := existing_expansion_instance(k, head)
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

// design.md "where clauses": a method whose bound fails is dropped from that
// instance, as `Small_Array` drops copying methods for a move-only `T`.
// Evaluated beside the signature, since calls resolve before bodies.
@(private = "file")
exclude_member_on_failed_bound :: proc(k: ^Checker, d: ^Decl) {
	if !member_has_instance_bound(d) || len(d.symbols) == 0 || d.symbols[0] == INVALID_SYMBOL {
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
	ok := check_where_clauses(k, literal.where_clauses, literal.span, name, report = false, report_malformed = true)
	if !ok && k.c.error_count == errors {
		symbol.bound_excluded = true
	}
}

// Whether `d` is a method whose bound each instance evaluates. One with its own
// generic parameters is a generic procedure, whose bounds may name those
// parameters; they are evaluated when a call instantiates it.
@(private = "file")
member_has_instance_bound :: proc(d: ^Decl) -> bool {
	literal := decl_proc_literal(d)
	return literal != nil && len(literal.where_clauses) > 0 && !proc_signature_is_generic(literal)
}

// Members of an instantiated block. A name a more specialized block already
// supplied is left alone, or held while that block's bound is pending; one this
// block is more specialized than every supplier of is taken over; a crossed one
// is kept beside the others for a use to find ambiguous (design.md "Generic
// types": tie-breaker 5). A block that arrives after the instance has the name
// does either only once its own bound holds (`Held_Member.late`).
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
	verdict := Impl_Verdict.Join
	superseded: []int
	late := false
	if current != INVALID_SYMBOL {
		// A name from outside the generic blocks keeps its meaning.
		candidates := instance.impl_candidates[key]
		if len(candidates) == 0 {
			return INVALID_SYMBOL
		}
		crossed: bool
		verdict, superseded, crossed = judge_impl_candidate(k, candidates[:], block, d, name, .Declared, &install.conflicts)
		if verdict == .Lose {
			return INVALID_SYMBOL
		}
		if verdict == .Join {
			// The block arrived after the name had a meaning here. Taking a
			// candidate's place or changing a name already looked up needs this
			// member's own bound to hold, so one with a bound waits for it.
			looked_up := symbol_of(k.c, current).looked_up
			switch {
			case member_has_instance_bound(d) && (looked_up || len(superseded) > 0):
				verdict, late = .Hold, true
			case looked_up:
				append(&install.conflicts, Impl_Conflict{name = name, other = candidates[0].block, late = !crossed})
				return INVALID_SYMBOL
			}
		}
	}
	if clash := impl_member_clash(k, subject, name.text, name_id, added[:]); clash != "" {
		errorf(k.c, name.span, "L0409", "`%s` already has a %s `%s`", type_name(k.c, subject), clash, name.text)
		return INVALID_SYMBOL
	}
	id := new_impl_member(k, d, name, name_id, subject, block.pkg)
	candidate := Impl_Candidate{symbol = id, block = block}
	if verdict == .Hold {
		symbol_of(k.c, id).superseded = true
		append(&install.held, Held_Member{key = key, name = name, candidate = candidate, late = late})
		return id
	}
	if current == INVALID_SYMBOL {
		append(added, id)
	}
	join_impl_candidates(k, instance, key, candidate, superseded, current)
	return id
}

@(private = "file")
Impl_Verdict :: enum {
	Join,
	Hold,
	Lose,
}

// Whether `block`'s member joins the candidates for its name, and the indices,
// ascending, of those it supersedes: the candidates its block is more
// specialized than, and those whose bound failed. A more specialized supplier
// makes it lose silently, or holds it while that supplier's bound is pending in
// `phase`; an equal one or a crossed constant is a conflict.
@(private = "file")
judge_impl_candidate :: proc(
	k: ^Checker, candidates: []Impl_Candidate, block: ^Generic_Impl, d: ^Decl, name: Name, phase: Bound_Phase,
	conflicts: ^[dynamic]Impl_Conflict,
) -> (verdict: Impl_Verdict, superseded: []int, crossed: bool) {
	dropped := make([dynamic]int, 0, len(candidates), context.temp_allocator)
	for candidate, index in candidates {
		sym := symbol_of(k.c, candidate.symbol)
		if sym.bound_excluded {
			append(&dropped, index)
			continue
		}
		switch pattern_relations(candidate.block.args, block.args) {
		case .Left:
			// Only a procedure waits: a constant has no body to leave unchecked.
			if !bound_pending(sym, phase) || decl_proc_literal(d) == nil {
				return .Lose, nil, crossed
			}
			verdict = .Hold
		case .Equal:
			append(conflicts, Impl_Conflict{name = name, other = candidate.block})
			return .Lose, nil, crossed
		case .Crossed:
			crossed = true
			if decl_proc_literal(d) == nil || sym.kind != .Proc {
				append(conflicts, Impl_Conflict{name = name, other = candidate.block})
				return .Lose, nil, crossed
			}
		case .Right:
			append(&dropped, index)
		}
	}
	return verdict, dropped[:], crossed
}

// Whether `sym`'s bound may still exclude it from the instance: hooks' bounds
// are evaluated first.
@(private = "file")
bound_pending :: proc(sym: ^Symbol, phase: Bound_Phase) -> bool {
	switch phase {
	case .Declared: return member_has_instance_bound(sym.decl)
	case .Hooks:    return member_has_instance_bound(sym.decl) && !decl_is_lifecycle_hook(sym.decl)
	case .Members:
	}
	return false
}

// Settles each held member whose more specialized suppliers' bounds are known.
@(private = "file")
release_held_members :: proc(k: ^Checker, installs: []Impl_Install, phase: Bound_Phase) {
	for &install in installs {
		for &held in install.held {
			sym := symbol_of(k.c, held.candidate.symbol)
			if sym != nil && (phase != .Hooks || decl_is_lifecycle_hook(sym.decl)) {
				settle_held_member(k, &install, &held, phase)
			}
		}
	}
}

// Settles a held member unless a more specialized supplier's bound is still
// pending in `phase`: if they all failed, it joins the instance with its own
// bound evaluated now, as it would have been had it never been held. A late
// member whose bound holds finds its name already looked up as any late member
// does: a conflict, where one whose bound failed leaves the name alone.
@(private = "file")
settle_held_member :: proc(k: ^Checker, install: ^Impl_Install, held: ^Held_Member, phase: Bound_Phase) {
	instance := install.instance
	sym := symbol_of(k.c, held.candidate.symbol)
	candidates := instance.impl_candidates[held.key]
	verdict, superseded, crossed := judge_impl_candidate(k, candidates[:], install.block, sym.decl, held.name, phase, &install.conflicts)
	if verdict == .Hold {
		return
	}
	candidate := held.candidate
	held.candidate.symbol = INVALID_SYMBOL
	if verdict == .Lose {
		return
	}
	sym.superseded = false
	saved := enter_generic_location(k, impl_install_location(install^))
	resolve_declaration_signature(k, sym.decl)
	exclude_member_on_failed_bound(k, sym.decl)
	k.location = saved
	if sym.bound_excluded {
		return
	}
	current := member_named(k.c, impl_member_table(k, held.key.kind, instance.type, install.block.pkg), held.key.name)
	if held.late && current != INVALID_SYMBOL && symbol_of(k.c, current).looked_up {
		sym.superseded = true
		append(&install.conflicts, Impl_Conflict{name = held.name, other = candidates[0].block, late = !crossed})
		return
	}
	join_impl_candidates(k, instance, held.key, candidate, superseded, current)
}

// Adds `candidate` in place of the candidates it supersedes, and puts the
// survivor, or a group of the crossed survivors, in the table where `current`
// was. A public extension procedure also joins its package-qualified name.
@(private = "file")
join_impl_candidates :: proc(
	k: ^Checker, instance: ^Instance, key: Impl_Member_Key, candidate: Impl_Candidate, superseded: []int, current: Symbol_Id,
) {
	member := symbol_of(k.c, candidate.symbol)
	// design.md "Methods and implementation blocks": a public extension procedure
	// also gets its plain package-qualified spelling. A constant has none, since
	// each instance gives it its own value.
	if key.kind == .Extend && member.public && member.kind == .Proc {
		register_instance_extension_name(k, candidate.block, key.name, candidate.symbol)
	}
	_, stored, inserted, _ := map_entry(&instance.impl_candidates, key)
	if inserted {
		stored^ = make([dynamic]Impl_Candidate, 0, 1, k.c.semantic_allocator)
	}
	#reverse for index in superseded {
		// Never checked or emitted for this instance.
		symbol_of(k.c, stored[index].symbol).superseded = true
		withdraw_instance_extension_name(k, stored[index], key.name)
		ordered_remove(stored, index)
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
		entry = new_symbol(k.c, Symbol {
			name        = key.name,
			span        = member.span,
			kind        = .Proc_Group,
			pkg         = candidate.block.pkg,
			lookup_pkg  = candidate.block.pkg,
			owner_type  = instance.type,
			public      = public,
			members     = members,
		})
	}
	replace_impl_member(k, key.kind, instance.type, candidate.block.pkg, current, entry)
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

// The package-qualified name of a public procedure of an instantiated `extend`
// block: each instance adds its own to the name's group.
@(private = "file")
register_instance_extension_name :: proc(k: ^Checker, block: ^Generic_Impl, name: Identifier_Id, member: Symbol_Id) {
	if group, members := extension_group_members(k, block, name); members != nil {
		append(members, member)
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
	report_impl_conflicts(k, pending)
	for member in pending.item.members {
		if d, is_decl := member.(^Decl); is_decl {
			check_decl(k, d)
			validate_instance_member_position(k, d)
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
		if sym != nil && (sym.bound_excluded || sym.superseded) {
			continue
		}
		append(&pkg.instances, Instance_Decl{symbol = d.symbols[0], decl = d})
	}
}
