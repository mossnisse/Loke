// Source selection: file-scope selection, and the condition rule both scopes
// share.
//
// design.md "when statement": an unselected branch is parsed and nothing else.
//
// Checking annotates the parser's AST in place rather than building a second
// tree, so the selected view must persist: `File.active_items` is rebuilt
// after each activation by flattening every selected branch at its
// surrounding position, and every semantic consumer iterates that.
package lokec

import "core:slice"
import "core:strings"

// Parser-owned item lists are never mutated. Every round of the activation fixed
// point calls this, so an unchanged view keeps its array rather than
// arena-allocating a copy.
rebuild_active_items :: proc(c: ^Compiler, pkg: ^Package) {
	for file in pkg.files {
		out := make([dynamic]Item, 0, len(file.items), context.temp_allocator)
		for item in file.items {
			flatten_item(item, &out)
		}
		if slice.equal(file.active_items, out[:]) {
			continue
		}
		file.active_items = slice.clone(out[:], c.semantic_allocator)
	}
	note_pending_whens(c, pkg)
}

@(private = "file")
flatten_item :: proc(item: Item, out: ^[dynamic]Item) {
	#partial switch v in item {
	case ^Item_Block:
		// A top-level block groups items; it introduces no scope, so its members
		// take its place in source order.
		for sub in v.items {
			flatten_item(sub, out)
		}
		return
	case ^Item_When:
		if selected := item_when_selected(v); selected != nil {
			flatten_item(selected, out)
		}
		return
	case ^Decl:
		// design.md "`@(intrinsic)`": a description of what the compiler supplies,
		// which `src/intrinsic.odin` binds; no other pass declares or checks it.
		if decl_is_intrinsic(v) {
			return
		}
	case ^Item_Impl:
		if impl_is_intrinsic(v) {
			return
		}
	}
	append(out, item)
}

// The branch this file-scope `when` selected, or nil: the counterpart of
// `Stmt_When.selected`.
item_when_selected :: proc(v: ^Item_When) -> Item {
	#partial switch v.state {
	case .Taken:
		return v.then
	case .Not_Taken:
		return v.otherwise
	}
	return nil
}

// Every file-scope `when` under `item` that is reachable -- at top level, inside
// an active block, or inside a selected branch -- and has not settled yet.
@(private = "file")
collect_pending_whens :: proc(item: Item, out: ^[dynamic]^Item_When) {
	#partial switch v in item {
	case ^Item_Block:
		for sub in v.items {
			collect_pending_whens(sub, out)
		}
	case ^Item_When:
		if v.state == .Pending {
			append(out, v)
		} else {
			collect_pending_whens(item_when_selected(v), out)
		}
	}
}

// The pending file-scope `when`s of one file.
file_pending_whens :: proc(file: ^File) -> []^Item_When {
	pending := make([dynamic]^Item_When, 0, 4, context.temp_allocator)
	for item in file.items {
		collect_pending_whens(item, &pending)
	}
	return pending[:]
}

// Rebuilt only between rounds: a round reads what its predecessor left, which
// still covers whatever this round selects until `prepare_package` declares it.
@(private = "file")
note_pending_whens :: proc(c: ^Compiler, pkg: ^Package) {
	forget_pending_whens(c, pkg)
	for file in pkg.files {
		for item in file_pending_whens(file) {
			pkg.has_pending_whens = true
			note_branch_names(c, item, pkg)
		}
	}
}

@(private = "file")
forget_pending_whens :: proc(c: ^Compiler, pkg: ^Package) {
	pkg.has_pending_whens = false
	pkg.pending_when_names = make(map[Identifier_Id]bool, c.semantic_allocator)
	pkg.pending_block_members = make(map[Identifier_Id]bool, c.semantic_allocator)
	pkg.pending_operators = make(map[string]bool, c.semantic_allocator)
	pkg.pending_block_hooks = false
}

// The key `Package.pending_operators` has a `hook(convert)` under, which `T(x)`
// looks up by role as an operator is by symbol.
@(private = "file")
CONVERT_HOOK :: "hook(convert)"

@(private = "file")
note_pending_operator :: proc(pkg: ^Package, d: ^Decl) {
	if operator, is_operator := decl_value(d).(^Expr_Operator); is_operator {
		#partial switch operator.hook {
		case .None:
			pkg.pending_operators[operator.symbol] = true
		case .Convert:
			pkg.pending_operators[CONVERT_HOOK] = true
		}
	}
}

// Every name selecting something under `item` could bring into the package scope,
// every operator, and every member and hook it could bring into an `impl` block.
@(private = "file")
note_branch_names :: proc(c: ^Compiler, item: Item, pkg: ^Package) {
	#partial switch v in item {
	case ^Decl:
		note_pending_operator(pkg, v)
		for name in v.names {
			pkg.pending_when_names[intern_identifier(c, name.text)] = true
		}
	case ^Item_Import:
		pkg.pending_when_names[intern_identifier(c, import_binding_name(v, context.temp_allocator))] = true
	case ^Item_Impl:
		for member in v.members {
			#partial switch d in member {
			case ^Decl:
				pkg.pending_block_hooks ||= decl_is_lifecycle_hook(d)
				note_pending_operator(pkg, d)
				for name in d.names {
					pkg.pending_block_members[intern_identifier(c, name.text)] = true
				}
			case ^Item_Delegate:
				for symbol in d.symbols {
					pkg.pending_operators[symbol] = true
				}
			}
		}
	case ^Item_Foreign_Block:
		for member in v.members {
			note_branch_names(c, member, pkg)
		}
	case ^Item_Block:
		for sub in v.items {
			note_branch_names(c, sub, pkg)
		}
	case ^Item_When:
		note_branch_names(c, v.then, pkg)
		note_branch_names(c, v.otherwise, pkg)
	}
}

// What the active view declares that a condition may ask for: each operator whose
// signature names nothing a pending `when` may declare is queued, so a lookup
// finds it, and what still waits on such a name is noted with what the pending
// branches hold. That is an operator, an `impl` block whose subject does, and a
// lifecycle hook whose `where` does. Runs once the round's blocks are declared.
note_waiting_declarations :: proc(k: ^Checker, pkg: ^Package) {
	saved := k.location
	defer k.location = saved
	k.scope, k.pkg, k.lookup_pkg = pkg.scope, pkg.id, pkg.id
	for file in pkg.files {
		k.file, k.file_node = file.file, file
		for item in file.active_items {
			#partial switch v in item {
			case ^Decl:
				note_waiting_operator(k, pkg, v, nil)
			case ^Item_Impl:
				if !v.declared && waits_on_branch(k, pkg, nil, v.type) {
					note_branch_names(k.c, v, pkg)
					continue
				}
				k.impl_type = v.subject
				for member in v.members {
					d, is_decl := member.(^Decl)
					if !is_decl {
						continue
					}
					if v.subject != INVALID_TYPE {
						note_waiting_operator(k, pkg, d, v.type)
					}
					if literal := decl_proc_literal(d); literal != nil && decl_is_lifecycle_hook(d) &&
					   waits_on_branch(k, pkg, v.type, ..literal.where_clauses) {
						pkg.pending_block_hooks = true
					}
				}
				k.impl_type = INVALID_TYPE
			}
		}
	}
}

@(private = "file")
note_waiting_operator :: proc(k: ^Checker, pkg: ^Package, d: ^Decl, subject: Expr) {
	operator, is_operator := decl_value(d).(^Expr_Operator)
	if !is_operator || operator.hook != .None {
		return
	}
	waits: bool
	if literal := decl_proc_literal(d); literal != nil {
		waits = waits_on_branch(k, pkg, subject, literal.signature) || waits_on_branch(k, pkg, subject, ..literal.where_clauses)
	} else {
		waits = waits_on_branch(k, pkg, subject, operator.value)
	}
	if waits {
		note_pending_operator(pkg, d)
		return
	}
	queue_operator(k, d)
}

// Whether `exprs`, which see the `$` names of `subject`, wait on what a pending
// `when` may declare. A name none may is an error the bodies' check reports.
@(private = "file")
waits_on_branch :: proc(k: ^Checker, pkg: ^Package, subject: Expr, exprs: ..Expr) -> bool {
	if !package_closure_has_pending_whens(k.c, pkg.id) {
		return false
	}
	w := make_when_walk(k)
	bind_poly_names(&w.bound, subject)
	missing := unresolved_in(&w, ..exprs)
	if missing == "" || w.wait != .Name {
		return missing != ""
	}
	name := missing[strings.last_index_byte(missing, '.') + 1:]
	return closure_any(k.c, pkg.id, proc(pkg: ^Package, name: Identifier_Id) -> bool {
		return name in pkg.pending_when_names
	}, intern_identifier(k.c, name))
}

// Whether a `when` of the package being walked may yet declare this name.
@(private = "file")
when_branch_may_declare :: proc(k: ^Checker, name: Identifier_Id) -> bool {
	return name in package_of(k.c, k.pkg).pending_when_names
}

// Whether any file-scope `when` is still pending in this package or in anything
// it imports. Resolving a record resolves its fields, and a field type is named
// in the record's own package through the record's own imports -- so whether a
// declaration there has stopped changing shape is not a question one package
// answers alone.
package_closure_has_pending_whens :: proc(c: ^Compiler, id: Package_Id) -> bool {
	return closure_any(c, id, proc(pkg: ^Package, _: Identifier_Id) -> bool {
		return pkg.has_pending_whens
	})
}

// Whether an `impl` block inside a `when` still pending in this package or in
// anything it imports may declare a member named `name`.
@(private = "file")
pending_block_may_declare :: proc(c: ^Compiler, id: Package_Id, name: Identifier_Id) -> bool {
	return closure_any(c, id, proc(pkg: ^Package, name: Identifier_Id) -> bool {
		return name in pkg.pending_block_members
	}, name)
}

// Whether an `impl` block inside a `when` still pending in this package or in
// anything it imports holds a lifecycle hook.
@(private = "file")
pending_block_holds_hook :: proc(c: ^Compiler, id: Package_Id) -> bool {
	return closure_any(c, id, proc(pkg: ^Package, _: Identifier_Id) -> bool {
		return pkg.pending_block_hooks
	})
}

// Whether an operator, by its symbol or `CONVERT_HOOK`, may still be declared in
// this package or in anything it imports.
@(private = "file")
pending_operator_may_exist :: proc(c: ^Compiler, id: Package_Id, symbol: string) -> bool {
	seen := make([]bool, len(c.packages), context.temp_allocator)
	walk :: proc(c: ^Compiler, id: Package_Id, symbol: string, seen: []bool) -> bool {
		if id == INVALID_PACKAGE || seen[id] {
			return false
		}
		seen[id] = true
		pkg := package_of(c, id)
		if symbol in pkg.pending_operators {
			return true
		}
		for edge in pkg.imports {
			if walk(c, edge.target, symbol, seen) {
				return true
			}
		}
		return false
	}
	return walk(c, id, symbol, seen)
}

// Whether `holds` is true of this package or of anything it imports.
@(private = "file")
closure_any :: proc(
	c: ^Compiler, id: Package_Id, holds: proc(pkg: ^Package, name: Identifier_Id) -> bool, name := INVALID_IDENTIFIER,
) -> bool {
	walk :: proc(c: ^Compiler, id: Package_Id, seen: []bool, holds: proc(pkg: ^Package, name: Identifier_Id) -> bool, name: Identifier_Id) -> bool {
		if id == INVALID_PACKAGE || seen[id] {
			return false
		}
		seen[id] = true
		pkg := package_of(c, id)
		if holds(pkg, name) {
			return true
		}
		for edge in pkg.imports {
			if walk(c, edge.target, seen, holds, name) {
				return true
			}
		}
		return false
	}
	return walk(c, id, make([]bool, len(c.packages), context.temp_allocator), holds, name)
}

// Calls `visit` on each pending `when` of the package, from its own location, and
// reports whether any call returned true.
@(private = "file")
visit_pending_whens :: proc(k: ^Checker, pkg: ^Package, visit: proc(k: ^Checker, item: ^Item_When) -> bool) -> bool {
	saved := k.location
	defer k.location = saved
	k.scope, k.pkg, k.lookup_pkg = pkg.scope, pkg.id, pkg.id

	progressed := false
	for file in pkg.files {
		k.file, k.file_node = file.file, file
		for item in file_pending_whens(file) {
			progressed |= visit(k, item)
		}
	}
	return progressed
}

// One activation round. Returns true when a `when` settled, which is what makes
// the surrounding fixed point terminate.
activate_when_items :: proc(k: ^Checker, pkg: ^Package) -> bool {
	k.c.impls_declaring += 1
	defer k.c.impls_declaring -= 1
	return visit_pending_whens(k, pkg, resolve_item_when)
}

// The active items of a package just loaded or parsed again. A `when` that holds an
// import and asks only which build this is, as `LOKE_OS == .Linux`, settles at once, so
// the package graph is known before any package is prepared (`static_package_graph`).
activate_loaded_items :: proc(c: ^Compiler, pkg: ^Package) {
	rebuild_active_items(c, pkg)
	if !package_when_holds_dependency(pkg) {
		return
	}
	// What the package itself calls `LOKE_OS` is not the build's.
	declared: Package
	{
		context.allocator = context.temp_allocator
		for file in pkg.files {
			for item in file.items {
				note_branch_names(c, item, &declared)
			}
		}
	}
	k := Checker{c = c}
	universe := build_universe(c)
	for {
		settled := false
		for file in pkg.files {
			k.location = Checker_Location{file = file.file, file_node = file, pkg = pkg.id, lookup_pkg = pkg.id, scope = universe}
			for item in file_pending_whens(file) {
				if names_only_the_build(c, item.cond, &declared) {
					settled |= resolve_item_when(&k, item)
				}
			}
		}
		if !settled {
			return
		}
		rebuild_active_items(c, pkg)
	}
}

// Whether a condition is made of build constants, their members, and literals.
@(private = "file")
names_only_the_build :: proc(c: ^Compiler, e: Expr, declared: ^Package) -> bool {
	#partial switch v in e {
	case ^Expr_Literal, ^Expr_Unary, ^Expr_Binary:
	case ^Expr_Ident:
		return strings.has_prefix(v.name, "LOKE_") && identifier_of(c, v) not_in declared.pending_when_names
	case ^Expr_Selector:
		return v.operand == nil
	case:
		return false
	}
	return !expr_children(e, &[2]rawptr{c, declared}, proc(data: rawptr, child: Expr) -> bool {
		data := (^[2]rawptr)(data)
		return !names_only_the_build((^Compiler)(data[0]), child, (^Package)(data[1]))
	})
}

@(private = "file")
resolve_item_when :: proc(k: ^Checker, item: ^Item_When) -> bool {
	// A condition waiting on a declaration another branch may still supply is
	// pending, not wrong; it is only an error once no round can add anything.
	if first_unresolved_name(k, item.cond) != "" {
		return false
	}
	value, ok := check_when_condition(k, item.cond)
	if !ok {
		// Rejected: settles as stalled, as `check_when_stmt` does; `false` would
		// check the `else` on a refused condition.
		item.state = .Stalled
		return true
	}
	item.state = value ? .Taken : .Not_Taken
	return true
}

// Everything still pending once no round can make progress. Naming the
// dependency distinguishes a condition waiting on discovery from a typo.
//
// Each condition is asked what it waits on from the last round's view, which
// nothing here changes until every package is reported: one may wait on a block
// in another's branch, its own, or another package's.
report_stalled_whens :: proc(k: ^Checker, packages: []^Package) {
	for pkg in packages {
		if pkg.has_pending_whens {
			note_waiting_declarations(k, pkg)
		}
	}
	for pkg in packages {
		visit_pending_whens(k, pkg, report_stalled_when)
	}
	for pkg in packages {
		forget_pending_whens(k.c, pkg)
	}
}

@(private = "file")
report_stalled_when :: proc(k: ^Checker, item: ^Item_When) -> bool {
	item.state = .Stalled
	missing, wait := first_unresolved(k, item.cond)
	// design.md "when statement": a block no round can select, such as one in
	// this condition's own branch, cannot answer it.
	switch wait {
	case .Member:
		errorf(
			k.c, expr_span(item.cond), "L0389",
			"this `when` condition needs `%s`, which an `impl` block in a `when` not selected may declare",
			missing,
		)
		return false
	case .Hook:
		asks := missing == "is_copyable" || missing == "try_clone" || missing == "clone"
		errorf(
			k.c, expr_span(item.cond), "L0389",
			"this `when` condition %s `%s`, whose %s a lifecycle hook in an `impl` block in a `when` not selected may change",
			asks ? "asks" : "runs a body that uses", missing, asks ? "answer" : "copies and drops",
		)
		return false
	case .Operator:
		errorf(
			k.c, expr_span(item.cond), "L0389",
			"this `when` condition may use `%s`, which a `when` not selected may declare",
			missing,
		)
		return false
	case .Name:
	}
	// A condition that could only be answered by an import inside its own
	// branch can never be answered: selecting the branch is what would supply
	// the name, and the name is what selects the branch.
	if bootstrap := find_import_binding(item, missing); bootstrap != nil {
		errorf(
			k.c,
			expr_span(item.cond),
			"L0337",
			"this `when` condition needs `%s`, which only its own branch imports",
			missing,
		)
		add_notef(k.c, bootstrap.span, "imported here, inside the branch this condition selects")
	} else if lookup_symbol(k.scope, intern_identifier(k.c, missing)) != INVALID_SYMBOL {
		errorf(k.c, expr_span(item.cond), "L0389", "`%s` is predeclared, but a `when` branch may declare it, so this `when` condition cannot be answered", missing)
	} else {
		errorf(k.c, expr_span(item.cond), "L0389", "`%s` is not declared, so this `when` condition cannot be answered", missing)
	}
	return false
}

@(private = "file")
find_import_binding :: proc(item: Item, name: string) -> ^Item_Import {
	#partial switch v in item {
	case ^Item_Import:
		if import_binding_name(v, context.temp_allocator) == name {
			return v
		}
	case ^Item_Block:
		for entry in v.items {
			if found := find_import_binding(entry, name); found != nil {
				return found
			}
		}
	case ^Item_When:
		if found := find_import_binding(v.then, name); found != nil {
			return found
		}
		return find_import_binding(v.otherwise, name)
	}
	return nil
}

// The shared condition rule for both scopes: `bool`, and a compile-time
// constant.
check_when_condition :: proc(k: ^Checker, cond: Expr) -> (bool, bool) {
	type := check_single_expr(k, cond, TYPE_BOOL)
	if type == INVALID_TYPE {
		return false, false
	}
	// Asked before materialising: converting first would report an unrelated
	// representability failure on the way to the real complaint.
	if !type_is_boolean(k.c, type) {
		errorf(k.c, expr_span(cond), "L0389", "a `when` condition must be `bool`, found `%s`", type_name(k.c, type))
		return false, false
	}
	materialize(k, cond, TYPE_BOOL)
	folded, evaluated := require_const(k, cond, "a `when` condition", "L0389")
	if !evaluated || folded.kind != .Boolean {
		return false, false
	}
	return folded.boolean, true
}

// The built-in a callee names, or `.None`. Used where an argument is a token
// rather than a lexical value, which only the built-in's identity can say.
@(private = "file")
callee_builtin :: proc(w: ^When_Walk, callee: Expr) -> Builtin_Kind {
	ident, is_ident := callee.(^Expr_Ident)
	if !is_ident || is_bound(w, ident.name) {
		return .None
	}
	sym := ident_symbol(w.k, ident)
	return sym != nil && sym.kind == .Builtin ? sym.builtin : .None
}

// One condition's walk through what it reads.
@(private = "file")
When_Walk :: struct {
	k:         ^Checker,
	// Past the condition's own text, where a name that resolves nowhere and that
	// no branch may declare is left for the check to report.
	following: bool,
	seen:      map[Symbol_Id]bool,
	// What the reached declarations bind for themselves: parameters and locals.
	// Only those from `visible` on are in scope: each package-scope declaration
	// starts a range of its own, so a caller's names hide nothing in its callee.
	bound:     [dynamic]string,
	visible:   int,
	// What is known of the ones holding a value, by index in `bound`, each with the
	// name it is of, as an index is reused once its name's scope ends.
	values:    map[int]Bound_Value,
	// The `impl` subject a procedure group written as the member being read takes
	// its members from; none inside a body, where a group names what is in scope.
	group_owner: Type_Id,
	// The answer of the child that ended a walk of `expr_children`.
	missing:   string,
	// What ended the walk.
	wait:      When_Wait,
	// Inside a body the condition runs, whose copies and drops are decided when it is
	// checked, and it is checked once.
	in_body:   bool,
	// The package whose imports bound which pending `impl` blocks it waits on.
	origin:    Package_Id,
}

// What a condition waits on: a name a branch may declare, a member an `impl`
// block in a branch may declare, an operator or conversion one may, or, for
// `is_copyable`, `Cloneable`, or a record a body it runs handles, a hook one may hold.
When_Wait :: enum u8 {
	Name,
	Member,
	Operator,
	Hook,
}

// What an operand's type says of the operators declared for it, as far as the walk
// can tell: a scalar or text has none, and a container none for indexing or
// slicing it. `Unknown` may have any.
Operand_Kind :: enum u8 {
	Unknown,
	Scalar,
	Container,
}

@(private = "file")
Operand :: struct {
	kind: Operand_Kind,
	type: Type_Id, // `INVALID_TYPE` when the walk cannot type it
}

@(private = "file")
Bound_Value :: struct {
	name:    string,
	operand: Operand,
}

// The first name `e` depends on that is not settled, or "" when all are. Only
// value positions are visited: a selector's field and a record literal's field
// key are tokens, not lookups.
//
// Type syntax counts: `size_of(^T)` depends on `T` as `size_of(T)` does. So does
// what a name declares, a called procedure's body included, since evaluating the
// condition reads it (design.md "when statement"). A name is settled once it is in
// its package's scope, or else, for a predeclared name, once no branch may shadow it.
first_unresolved_name :: proc(k: ^Checker, e: Expr) -> string {
	missing, _ := first_unresolved(k, e)
	return missing
}

// As `first_unresolved_name`, and what kind of declaration is missing.
@(private = "file")
first_unresolved :: proc(k: ^Checker, e: Expr) -> (string, When_Wait) {
	w := make_when_walk(k)
	missing := unresolved_in(&w, e)
	return missing, w.wait
}

@(private = "file")
make_when_walk :: proc(k: ^Checker) -> When_Walk {
	return {
		k      = k,
		seen   = make(map[Symbol_Id]bool, context.temp_allocator),
		bound  = make([dynamic]string, context.temp_allocator),
		values = make(map[int]Bound_Value, context.temp_allocator),
		origin = k.pkg,
	}
}

@(private = "file")
unresolved_in :: proc(w: ^When_Walk, exprs: ..Expr) -> string {
	for e in exprs {
		if missing := unresolved_name(w, e); missing != "" {
			return missing
		}
	}
	return ""
}

@(private = "file")
unresolved_name :: proc(w: ^When_Walk, e: Expr) -> string {
	k := w.k
	#partial switch v in e {
	case ^Type_Proc:
		bound := len(w.bound)
		defer resize(&w.bound, bound)
		return unresolved_in_signature(w, v)
	case ^Expr_Composite:
		return unresolved_in_literal(w, v, {})
	case ^Expr_Ident:
		return unresolved_in_bare_name(w, v.name, identifier_of(k.c, v))
	case ^Expr_Proc_Group:
		return unresolved_in_group(w, v)
	case ^Expr_Selector:
		if ident, alias, is_alias := selector_package_alias(k, v); is_alias && !is_bound(w, ident.name) {
			return unresolved_in_package(w, package_of(k.c, symbol_of(k.c, alias).pkg), ident, v)
		}
		if missing := unresolved_name(w, v.operand); missing != "" {
			return missing
		}
		if v.operand != nil && (v.name.text == "sort" || v.name.text == "reverse_sort") {
			if missing := unresolved_in_operation(w, {"<"}, v.operand); missing != "" {
				return missing
			}
		}
		return unresolved_in_member(w, v)
	case ^Expr_Call:
		// A copy the answer counts may run a hook a pending block declares.
		builtin := callee_builtin(w, v.callee)
		if builtin == .Is_Copyable && pending_block_holds_hook(k.c, w.origin) {
			w.wait = .Hook
			return "is_copyable"
		}
		if missing := unresolved_name(w, v.callee); missing != "" {
			// `Simd`, `Range`, and `Box` are predeclared type constructors recognized
			// by name, with no universe binding to find (design.md "Predeclared names").
			predeclared := predeclared_callee(k, v.callee, "Simd", "Range", "Box")
			if !predeclared || when_branch_may_declare(k, intern_identifier(k.c, missing)) {
				return missing
			}
		}
		// `build_config(NAME, default)` names a configuration key and
		// `offset_of(T, field)` a field of `T`, neither of them a binding.
		skip := builtin == .Build_Config ? 0 : builtin == .Offset_Of ? 1 : -1
		for argument, index in v.args {
			if index == skip {
				continue
			}
			if missing := unresolved_name(w, argument.value); missing != "" {
				return missing
			}
		}
		return builtin == .None ? unresolved_in_conversion(w, v) : ""
	case ^Type_Poly:
		append(&w.bound, v.name.text)
	case ^Expr_Proc, ^Type_Record, ^Type_Enum, ^Type_Interface:
		return unresolved_in_own_scope(w, e)
	}
	found := expr_children(e, w, proc(data: rawptr, child: Expr) -> bool {
		w := (^When_Walk)(data)
		w.missing = unresolved_name(w, child)
		return w.missing != ""
	})
	if found {
		return w.missing
	}
	#partial switch v in e {
	case ^Expr_Binary:
		return unresolved_in_binary(w, v.op, v.lhs, v.rhs)
	case ^Expr_Unary:
		if v.op != .Amp {
			return unresolved_in_operation(w, {operator_text(v.op)}, v.operand)
		}
	case ^Expr_Index:
		return unresolved_in_operation(w, {"[]"}, v.operand)
	case ^Expr_Slice:
		return unresolved_in_operation(w, {"[:]"}, v.operand)
	}
	return ""
}

// ------------------------------------------------------------- operators --

// design.md "Operator lookup and overload resolution": an operator is found by its
// symbol and operands, with no name the walk could wait on. So once the operands
// have settled, one that may be a declared operator waits while a pending branch
// may declare that symbol, and what the declared ones for the operands read is
// read. `symbols` is the operator and what may stand in for it.
@(private = "file")
unresolved_in_operation :: proc(w: ^When_Walk, symbols: []string, operands: ..Expr) -> string {
	k := w.k
	types := make([dynamic]Type_Id, 0, len(operands), context.temp_allocator)
	declared := false
	for e in operands {
		operand := operand_of(w, e)
		if operand.type != INVALID_TYPE {
			append(&types, operand.type)
		}
		declared ||= operand.kind == .Unknown || operand.kind == .Container && symbols[0][0] != '['
	}
	if !declared {
		return ""
	}
	for symbol in symbols {
		if pending_operator_may_exist(k.c, w.origin, symbol) {
			w.wait = .Operator
			return concat(k.c, "operator(", symbol, ")")
		}
		if missing := unresolved_in_operators(w, operator_candidates(k, symbol, types[:])); missing != "" {
			return missing
		}
		if symbol != "==" {
			continue
		}
		// A structural comparison runs each part's own.
		parts := make([dynamic]Type_Id, 0, 2, context.temp_allocator)
		for type in types {
			own_equalities_within(k.c, type, &parts)
		}
		for part in parts {
			if missing := unresolved_in_operators(w, {type_own_equality(k.c, part)}); missing != "" {
				return missing
			}
		}
	}
	return ""
}

@(private = "file")
unresolved_in_operators :: proc(w: ^When_Walk, operators: []Symbol_Id) -> string {
	for operator in operators {
		end, _ := operator_delegate_end(w.k.c, operator)
		if missing := unresolved_in_symbol(w, end); missing != "" {
			return missing
		}
	}
	return ""
}

@(private = "file")
unresolved_in_binary :: proc(w: ^When_Walk, op: Token_Kind, lhs, rhs: Expr) -> string {
	#partial switch op {
	case .And_And, .Or_Or:
		return ""
	case .In:
		if missing := unresolved_in_operation(w, {"in"}, lhs, rhs); missing != "" {
			return missing
		}
		// A map compares the key with its own, and a range orders it.
		return unresolved_in_operation(w, {"==", "<"}, lhs)
	}
	fallback, found := operator_fallback(op)
	symbols := [2]string{operator_text(op), fallback.symbol}
	return unresolved_in_operation(w, symbols[:found ? 2 : 1], lhs, rhs)
}

// `T(x)` calls the `hook(convert)` of `T` that takes `x`.
@(private = "file")
unresolved_in_conversion :: proc(w: ^When_Walk, v: ^Expr_Call) -> string {
	k := w.k
	if len(v.args) != 1 {
		return ""
	}
	target, is_value, typed := callee_type(w, v.callee)
	if typed ? is_value || operand_is_builtin(k, target) :
	   !names_bound_type(w, v.callee) || operand_of(w, v.args[0].value).kind == .Scalar {
		return ""
	}
	if pending_operator_may_exist(k.c, w.origin, CONVERT_HOOK) {
		w.wait = .Operator
		return CONVERT_HOOK
	}
	return unresolved_in_operators(w, conversion_hooks(k, target)) if typed else ""
}

// Whether `callee` may be a type only an instance knows, as `T`, `T.Element`, or
// `Box(T)` in a generic body is.
@(private = "file")
names_bound_type :: proc(w: ^When_Walk, callee: Expr) -> bool {
	#partial switch v in callee {
	case ^Expr_Ident:
		value, holds_value := bound_value(w, v.name)
		return is_bound(w, v.name) && (!holds_value || value.type == TYPE_TYPE)
	case ^Expr_Selector:
		return names_bound_type(w, v.operand)
	case ^Expr_Call:
		return generic_template_of_callee(w.k, v.callee, TYPE_GENERICS) != nil && reads_bound_name(w, v)
	case ^Expr_Cond:
		return names_bound_type(w, v.then) || names_bound_type(w, v.otherwise)
	}
	return false
}

// design.md "Iteration protocol": a loop over a value that is no built-in sequence
// calls its `iter` and the iterator's `next`.
@(private = "file")
unresolved_in_iteration :: proc(w: ^When_Walk, iterable: Expr) -> string {
	k := w.k
	operand := operand_of(w, iterable)
	if operand.kind != .Unknown || operand.type != INVALID_TYPE && operand_is_builtin(k, operand.type) {
		return ""
	}
	walked := operand.type
	for name in ([3]string{"iter", "Iterator", "next"}) {
		if name == "next" && walked != INVALID_TYPE {
			walked = associated_type_of(k, walked, "Iterator")
		}
		member := walked == INVALID_TYPE ? INVALID_SYMBOL : find_member(k, walked, intern_identifier(k.c, name))
		if missing := unresolved_in_symbol(w, member); missing != "" {
			return missing
		}
		if member == INVALID_SYMBOL {
			break
		} else if name == "next" {
			return ""
		}
	}
	for name in ([2]string{"iter", "next"}) {
		if pending_block_may_declare(k.c, w.origin, intern_identifier(k.c, name)) {
			w.wait = .Member
			return concat(k.c, source_text(k.c, iterable), ".", name)
		}
	}
	return ""
}

// What `e`, which has settled, is as an operand. Only what reads no name the walk
// bound can be checked (`receiver_type`); of the rest, what is written says.
@(private = "file")
operand_of :: proc(w: ^When_Walk, e: Expr) -> Operand {
	#partial switch v in e {
	case ^Expr_Literal:
		return {kind = .Scalar}
	case ^Expr_Range:
		return {kind = .Container}
	case ^Expr_Ident:
		if is_bound(w, v.name) {
			operand, _ := bound_value(w, v.name)
			return operand
		}
	case ^Expr_Composite:
		if v.type_expr != nil {
			return operand_of_type(w, v.type_expr)
		}
	case ^Expr_Unary:
		if v.op != .Amp {
			return operand_of(w, v.operand)
		}
	case ^Expr_Binary:
		#partial switch v.op {
		case .And_And, .Or_Or, .In, .Eq_Eq, .Not_Eq, .Lt, .Lt_Eq, .Gt, .Gt_Eq:
			return {kind = .Scalar}
		}
		if operand_of(w, v.lhs).kind == .Scalar && operand_of(w, v.rhs).kind == .Scalar {
			return {kind = .Scalar}
		}
	case ^Expr_Cond:
		if operand_of(w, v.then).kind == .Scalar && operand_of(w, v.otherwise).kind == .Scalar {
			return {kind = .Scalar}
		}
	case ^Expr_Call:
		#partial switch callee_builtin(w, v.callee) {
		case .Size_Of, .Align_Of, .Offset_Of, .Is_Copyable:
			return {kind = .Scalar}
		}
		if callee, is_value, typed := callee_type(w, v.callee); typed {
			if is_value {
				callee = underlying_kind(w.k.c, callee) == .Proc ? underlying_info(w.k.c, callee).result : INVALID_TYPE
			}
			return typed_operand(w.k, callee)
		}
	}
	type, is_value, typed := receiver_type(w, e)
	return typed_operand(w.k, type) if typed && is_value else {}
}

// `receiver_type` of a callee, but for a member's, which is found by the call.
@(private = "file")
callee_type :: proc(w: ^When_Walk, callee: Expr) -> (type: Type_Id, is_value: bool, typed: bool) {
	if selector, is_selector := callee.(^Expr_Selector); is_selector {
		if _, _, is_alias := selector_package_alias(w.k, selector); !is_alias {
			return
		}
	}
	return receiver_type(w, callee)
}

// A value of the type written `type`.
@(private = "file")
operand_of_type :: proc(w: ^When_Walk, type: Expr) -> Operand {
	#partial switch _ in type {
	case nil:
		return {}
	case ^Type_Slice, ^Type_Array, ^Type_Dynamic_Array, ^Type_Map, ^Type_C_Pointer:
		return {kind = .Container}
	}
	denoted, is_value, typed := receiver_type(w, type)
	return typed_operand(w.k, denoted) if typed && !is_value else {}
}

@(private = "file")
typed_operand :: proc(k: ^Checker, type: Type_Id) -> Operand {
	if type == INVALID_TYPE || !operand_is_builtin(k, type) {
		return {type = type}
	}
	#partial switch underlying_kind(k.c, type) {
	case .Array, .Slice, .Dynamic_Array, .Map, .C_Pointer:
		return {.Container, type}
	case .String, .String_View, .CString_View:
		return {.Scalar, type}
	}
	scalar := type_is_numeric(k.c, type) || type_is_boolean(k.c, type)
	return {scalar ? .Scalar : .Unknown, type}
}

// Binds `name`, holding a value `operand` describes.
@(private = "file")
bind_value :: proc(w: ^When_Walk, name: string, operand: Operand) {
	w.values[len(w.bound)] = {name, operand}
	append(&w.bound, name)
}

// What is known of the innermost binding of `name`, if that one holds a value.
@(private = "file")
bound_value :: proc(w: ^When_Walk, name: string) -> (operand: Operand, found: bool) {
	#reverse for bound, index in w.bound[w.visible:] {
		if bound == name {
			value := w.values[w.visible + index]
			return value.operand, value.name == name
		}
	}
	return
}

// Whether a reached declaration binds `name` for itself where the walk stands.
@(private = "file")
is_bound :: proc(w: ^When_Walk, name: string) -> bool {
	return slice.contains(w.bound[w.visible:], name)
}

// A name written bare: what it declares at package scope, read there.
@(private = "file")
unresolved_in_bare_name :: proc(w: ^When_Walk, text: string, name: Identifier_Id) -> string {
	k := w.k
	if is_bound(w, text) {
		return ""
	}
	symbol, found_in := lookup_symbol_with_scope(k.scope, name)
	if found_in != nil && found_in.kind != .Universe {
		return found_in.kind == .Package ? unresolved_in_symbol(w, symbol) : ""
	}
	if when_branch_may_declare(k, name) || (symbol == INVALID_SYMBOL && !w.following) {
		return text
	}
	// What a predeclared name declares, as `Ordered` does the `<` it asks for.
	return unresolved_in_symbol(w, symbol)
}

// design.md "Explicit procedure overloading": a call through a group runs one of
// its members, and which one is not known until what they read has settled, so
// every member's declaration is read. A member is looked up as
// `resolve_group_members` looks it up: among the subject's members for a group
// written as an `impl` member, and in scope for any other.
@(private = "file")
unresolved_in_group :: proc(w: ^When_Walk, v: ^Expr_Proc_Group) -> string {
	k := w.k
	for name in v.names {
		id := name_identifier(k.c, name)
		missing := ""
		if w.group_owner == INVALID_TYPE {
			missing = unresolved_in_bare_name(w, name.text, id)
		} else if member := find_member(k, w.group_owner, id); member != INVALID_SYMBOL {
			missing = unresolved_in_symbol(w, member)
		} else if pending_block_may_declare(k.c, w.origin, id) {
			w.wait = .Member
			missing = concat(k.c, type_name(k.c, w.group_owner), ".", name.text)
		}
		if missing != "" {
			return missing
		}
	}
	return ""
}

// A literal, whose type is the one it writes or else the one its context gives.
@(private = "file")
unresolved_in_literal :: proc(w: ^When_Walk, v: ^Expr_Composite, context_type: Written_Type) -> string {
	if v.capture != nil {
		return unresolved_in_capture(w, v.capture)
	}
	if missing := unresolved_in(w, v.type_expr, v.via); missing != "" {
		return missing
	}
	type := v.type_expr == nil ? context_type : Written_Type{v.type_expr, w.k.location}
	keys_are_values, element_type := literal_shape(w, type, probe = v.type_expr != nil)
	for element in v.elements {
		if keys_are_values || !key_names_field(v, element.key) {
			if missing := unresolved_name(w, element.key); missing != "" {
				return missing
			}
		}
		if missing := unresolved_in_value(w, element.value, element_type); missing != "" {
			return missing
		}
	}
	return ""
}

// A value whose context gives `type`, which a literal written without one takes.
@(private = "file")
unresolved_in_value :: proc(w: ^When_Walk, e: Expr, type: Written_Type) -> string {
	if literal, is_literal := e.(^Expr_Composite); is_literal && literal.type_expr == nil {
		return unresolved_in_literal(w, literal, type)
	}
	return unresolved_name(w, e)
}

// `x.member`, once `x` is settled: what the member declares, read as a called
// procedure's body is. A member not found waits while a block inside a pending
// `when` may declare one of that name, which may be the block that supplies it;
// so does one whose receiver the walk cannot type, as a local of a body it reads.
@(private = "file")
unresolved_in_member :: proc(w: ^When_Walk, v: ^Expr_Selector) -> string {
	k := w.k
	if v.operand == nil || v.name.text == "" {
		return ""
	}
	name := intern_identifier(k.c, v.name.text)
	if receiver, is_value, typed := receiver_type(w, v.operand); typed {
		if is_value && selects_field(k, receiver, name) {
			return ""
		}
		if member := receiver_member(k, receiver, name, is_value); member != INVALID_SYMBOL {
			return unresolved_in_symbol(w, member)
		}
	}
	if pending_block_may_declare(k.c, w.origin, name) {
		w.wait = .Member
		return concat(k.c, source_text(k.c, v.operand), ".", v.name.text)
	}
	return ""
}

// What `operand` is as a selector's operand: the type it denotes, or the type of
// its value. It is checked as `check_selector` checks it, in a probe, so only once
// nothing it reads can change, and not when it reads a name the walk bound, which
// has no binding here.
@(private = "file")
receiver_type :: proc(w: ^When_Walk, operand: Expr) -> (type: Type_Id, is_value: bool, typed: bool) {
	k := w.k
	if reads_bound_name(w, operand) {
		return
	}
	probe := begin_probe(k.c)
	checked := check_single_expr(k, operand)
	end_probe(k.c, probe)
	if checked == INVALID_TYPE {
		return
	}
	if base := expr_base(operand); base.value_category == .Type {
		return base.denoted_type, false, true
	}
	return checked, true, true
}

@(private = "file")
reads_bound_name :: proc(w: ^When_Walk, e: Expr) -> bool {
	#partial switch v in e {
	case ^Expr_Ident:
		return is_bound(w, v.name)
	case ^Type_Poly:
		return true
	}
	return expr_children(e, w, proc(data: rawptr, child: Expr) -> bool {
		return reads_bound_name((^When_Walk)(data), child)
	})
}

// Whether `x.name` on a value of `type` selects a field, which wins over a member
// (design.md "Methods and implementation blocks"), through one box or pointer as
// `check_value_selector` reaches it.
@(private = "file")
selects_field :: proc(k: ^Checker, type: Type_Id, name: Identifier_Id) -> bool {
	base := type_underlying(k.c, type)
	if info := type_of(k.c, base); info != nil && (info.kind == .Pointer || info.kind == .Box) {
		base = type_underlying(k.c, info.element)
	}
	return struct_field_named(k.c, base, name) != INVALID_SYMBOL
}

// The member `name` of `type`, or of a value's box or pointer target after the
// value's own, as `check_value_selector` finds it.
@(private = "file")
receiver_member :: proc(k: ^Checker, type: Type_Id, name: Identifier_Id, is_value: bool) -> Symbol_Id {
	if member := find_member(k, type, name); member != INVALID_SYMBOL || !is_value {
		return member
	}
	if info := underlying_info(k.c, type); info != nil && (info.kind == .Pointer || info.kind == .Box) {
		return find_member(k, info.element, name)
	}
	return INVALID_SYMBOL
}

// `name` selected from an imported package.
@(private = "file")
unresolved_in_package :: proc(w: ^When_Walk, target: ^Package, ident: ^Expr_Ident, v: ^Expr_Selector) -> string {
	k := w.k
	name := intern_identifier(k.c, v.name.text)
	if target != nil && target.scope != nil {
		if symbol, found := target.scope.names[name]; found {
			return unresolved_in_symbol(w, symbol)
		}
		if w.following && name not_in target.pending_when_names {
			return ""
		}
	}
	return concat(k.c, ident.name, ".", v.name.text)
}

// What a package-scope name declares, read where it was declared. It sees nothing
// the declaration that led here binds, a parameter of its caller's included, and
// what it binds itself, its own name included, ends with it, so a receiver read
// later is not taken for a local (`receiver_type`).
@(private = "file")
unresolved_in_symbol :: proc(w: ^When_Walk, id: Symbol_Id) -> string {
	k := w.k
	symbol := symbol_of(k.c, id)
	if symbol == nil || symbol.decl == nil {
		return ""
	}
	if w.in_body && decl_may_have_hook(symbol.decl) && pending_block_holds_hook(k.c, w.origin) {
		w.wait = .Hook
		return identifier_text(k.c, symbol.name)
	}
	if id in w.seen {
		return ""
	}
	w.seen[id] = true
	saved, following, bound, visible, group_owner := k.location, w.following, len(w.bound), w.visible, w.group_owner
	defer {
		k.location = saved
		w.following = following
		resize(&w.bound, bound)
		w.visible = visible
		w.group_owner = group_owner
	}
	enter_symbol_location(k, symbol)
	w.following = true
	w.visible = bound
	w.group_owner = symbol.owner_type
	return unresolved_in_stmt(w, symbol.decl)
}

// Whether `d` declares a type a lifecycle hook can belong to: a record, a union that may
// hold one, or a distinct type.
@(private = "file")
decl_may_have_hook :: proc(d: ^Decl) -> bool {
	#partial switch _ in decl_value(d) {
	case ^Type_Record, ^Type_Distinct:
		return true
	}
	return false
}

// A form that binds names of its own, which end with it.
@(private = "file")
unresolved_in_own_scope :: proc(w: ^When_Walk, e: Expr) -> string {
	following, bound, group_owner := w.following, len(w.bound), w.group_owner
	defer {
		w.following = following
		resize(&w.bound, bound)
		w.group_owner = group_owner
	}
	w.following = true
	w.group_owner = INVALID_TYPE
	#partial switch v in e {
	case ^Expr_Proc:
		if missing := unresolved_in_signature(w, v.signature); missing != "" {
			return missing
		}
		if missing := unresolved_in(w, ..v.where_clauses); missing != "" {
			return missing
		}
		in_body := w.in_body
		defer w.in_body = in_body
		w.in_body = true
		return unresolved_in_stmt(w, v.body)
	case ^Type_Record:
		if missing := unresolved_in_generics(w, v.generic_params); missing != "" {
			return missing
		}
		for attribute in v.attributes {
			if missing := unresolved_name(w, attribute.value); missing != "" {
				return missing
			}
		}
		if missing := unresolved_in(w, ..v.where_clauses); missing != "" {
			return missing
		}
		if missing := unresolved_in_fields(w, v.fields); missing != "" {
			return missing
		}
		return unresolved_in_variants(w, v.variants)
	case ^Type_Enum:
		if missing := unresolved_name(w, v.backing); missing != "" {
			return missing
		}
		for field in v.fields {
			if missing := unresolved_name(w, field.value); missing != "" {
				return missing
			}
		}
	case ^Type_Interface:
		if missing := unresolved_in_generics(w, v.generic_params); missing != "" {
			return missing
		}
		if missing := unresolved_in(w, ..v.where_clauses); missing != "" {
			return missing
		}
		for requirement in v.requirements {
			// The compiler supplies these two to what a hook leaves copyable.
			if slot := requirement.name.text; (slot == "try_clone" || slot == "clone") && pending_block_holds_hook(w.k.c, w.origin) {
				w.wait = .Hook
				return slot
			}
			// A requirement's bindings are its own, and name values only in its expression.
			requirement_bound := len(w.bound)
			for group in requirement.bindings {
				if missing := unresolved_name(w, group.type); missing != "" {
					return missing
				}
			}
			if missing := unresolved_in(w, requirement.result, requirement.slot_type); missing != "" {
				return missing
			}
			for group in requirement.bindings {
				bind_names(w, group.names)
			}
			if missing := unresolved_name(w, requirement.expr); missing != "" {
				return missing
			}
			resize(&w.bound, requirement_bound)
		}
	}
	return ""
}

// design.md "Capture literals": each entry's value is read where the literal is
// written, and the body reads the captures by the names the clause gives them.
@(private = "file")
unresolved_in_capture :: proc(w: ^When_Walk, capture: ^Capture_Literal) -> string {
	for entry in capture.entries {
		if missing := unresolved_name(w, entry.value); missing != "" {
			return missing
		}
	}
	bound := len(w.bound)
	defer resize(&w.bound, bound)
	for entry in capture.entries {
		append(&w.bound, entry.name.text)
	}
	return unresolved_name(w, capture.procedure)
}

@(private = "file")
bind_names :: proc(w: ^When_Walk, names: []Name) {
	for name in names {
		bind_value(w, name.text, {})
	}
}

// The `$` names first, as one may appear in an earlier type; a plain parameter's
// name is in no type's scope, only in a default and the body.
@(private = "file")
unresolved_in_signature :: proc(w: ^When_Walk, v: ^Type_Proc) -> string {
	bind_signature(&w.bound, v)
	for parameter in v.params {
		if missing := unresolved_name(w, parameter.type); missing != "" {
			return missing
		}
	}
	if v.result != nil {
		if missing := unresolved_name(w, v.result.type); missing != "" {
			return missing
		}
	}
	for parameter in v.params {
		operand := operand_of_type(w, parameter.type)
		if parameter.mode == .Variadic {
			operand = {kind = .Container}
		}
		for name in parameter.names {
			bind_value(w, name.name.text, operand)
		}
	}
	for parameter in v.params {
		if missing := unresolved_name(w, parameter.default); missing != "" {
			return missing
		}
	}
	return ""
}

@(private = "file")
unresolved_in_generics :: proc(w: ^When_Walk, params: []Generic_Param) -> string {
	bind_generic_params(&w.bound, params)
	for param in params {
		if missing := unresolved_name(w, param.type); missing != "" {
			return missing
		}
	}
	return ""
}

@(private = "file")
unresolved_in_fields :: proc(w: ^When_Walk, fields: []Field) -> string {
	for field in fields {
		if missing := unresolved_name(w, field.type); missing != "" {
			return missing
		}
	}
	return ""
}

@(private = "file")
unresolved_in_variants :: proc(w: ^When_Walk, variants: []Variant) -> string {
	for variant in variants {
		if missing := unresolved_name(w, variant.type); missing != "" {
			return missing
		}
	}
	return ""
}

@(private = "file")
bind_foreach :: proc(w: ^When_Walk, bindings: []Foreach_Binding) {
	for binding in bindings {
		append(&w.bound, binding.name.text)
		bind_foreach(w, binding.group)
	}
}

@(private = "file")
unresolved_in_stmts :: proc(w: ^When_Walk, stmts: ..Stmt) -> string {
	for stmt in stmts {
		if missing := unresolved_in_stmt(w, stmt); missing != "" {
			return missing
		}
	}
	return ""
}

@(private = "file")
unresolved_in_header :: proc(w: ^When_Walk, init: Stmt, cond: Expr) -> string {
	if missing := unresolved_in_stmt(w, init); missing != "" {
		return missing
	}
	return unresolved_name(w, cond)
}

// What a statement binds ends with it: a block's locals, a header's, a loop's
// elements. Only a declaration's names last, to the end of the block holding it,
// and those of a `when`, whose selected branch stands in its place.
@(private = "file")
unresolved_in_stmt :: proc(w: ^When_Walk, stmt: Stmt) -> string {
	bound := len(w.bound)
	missing := unresolved_in_form(w, stmt)
	#partial switch _ in stmt {
	case ^Decl, ^Stmt_Error, ^Stmt_When:
	case:
		resize(&w.bound, bound)
	}
	return missing
}

@(private = "file")
unresolved_in_form :: proc(w: ^When_Walk, stmt: Stmt) -> string {
	switch v in stmt {
	case ^Decl:
		first := len(w.bound)
		bind_names(w, v.names)
		if missing := unresolved_in(w, v.declared_type, v.via); missing != "" {
			return missing
		}
		// A literal written without a type takes the declared one.
		declared := Written_Type{v.declared_type, w.k.location}
		for value in v.values {
			if missing := unresolved_in_value(w, value, declared); missing != "" {
				return missing
			}
		}
		if v.kind == .Var {
			// In a scope of its own, `x := x` reads the outer `x`, but the names are
			// bound above already, so what is known of them is set last.
			for name, index in v.names {
				operand := operand_of_type(w, v.declared_type)
				if v.declared_type == nil && len(v.values) == len(v.names) {
					operand = operand_of(w, v.values[index])
				}
				w.values[first + index] = {name.text, operand}
			}
		}
		return ""
	case ^Stmt_Error:
		return unresolved_in_stmt(w, v.partial)
	case ^Stmt_Expr:
		return unresolved_in(w, ..v.exprs)
	case ^Stmt_Assign:
		if missing := unresolved_in(w, ..v.lhs); missing != "" {
			return missing
		}
		if missing := unresolved_in(w, ..v.rhs); missing != "" {
			return missing
		}
		for target in v.lhs {
			if index, is_index := target.(^Expr_Index); is_index {
				if missing := unresolved_in_operation(w, {"[]="}, index.operand); missing != "" {
					return missing
				}
			}
		}
		if v.op != .Assign && len(v.lhs) == 1 && len(v.rhs) == 1 {
			symbols := [2]string{operator_text(v.op), operator_text(compound_operator(v.op))}
			return unresolved_in_operation(w, symbols[:], v.lhs[0], v.rhs[0])
		}
		return ""
	case ^Stmt_If:
		if missing := unresolved_in_header(w, v.init, v.cond); missing != "" {
			return missing
		}
		return unresolved_in_stmts(w, v.then, v.otherwise)
	case ^Stmt_For:
		if missing := unresolved_in_header(w, v.init, v.cond); missing != "" {
			return missing
		}
		return unresolved_in_stmts(w, v.post, v.body)
	case ^Stmt_Foreach:
		// As `check_foreach` reads it: the iterable where the loop is written, and
		// the bindings in the body alone.
		if missing := unresolved_name(w, v.iterable); missing != "" {
			return missing
		}
		if missing := unresolved_in_iteration(w, v.iterable); missing != "" {
			return missing
		}
		bind_foreach(w, v.bindings)
		return unresolved_in_stmt(w, v.body)
	case ^Stmt_When:
		return unresolved_in_when(w, v)
	case ^Stmt_Switch:
		if missing := unresolved_in_header(w, v.init, v.subject); missing != "" {
			return missing
		}
		for entry in v.cases {
			case_bound := len(w.bound)
			defer resize(&w.bound, case_bound)
			append(&w.bound, entry.binding.text)
			append(&w.bound, entry.expanded.text)
			for field in entry.fields {
				append(&w.bound, field.name.text)
			}
			if missing := unresolved_in(w, ..entry.values); missing != "" {
				return missing
			}
			if v.kind == .Value && v.subject != nil {
				for value in entry.values {
					if missing := unresolved_in_operation(w, {"==", "<"}, v.subject, value); missing != "" {
						return missing
					}
				}
			}
			if missing := unresolved_in_stmts(w, ..entry.stmts); missing != "" {
				return missing
			}
		}
	case ^Stmt_Defer:
		return unresolved_in_stmt(w, v.stmt)
	case ^Stmt_Return:
		return v.value == nil ? "" : unresolved_name(w, v.value.expr)
	case ^Stmt_Parallel:
		if missing := unresolved_name(w, v.executor); missing != "" {
			return missing
		}
		return unresolved_in_stmt(w, v.body)
	case ^Stmt_Spawn:
		return unresolved_name(w, v.call)
	case ^Block:
		return v == nil ? "" : unresolved_in_stmts(w, ..v.stmts)
	case ^Item_Impl:
		// A member's name is reached through the type, so it hides nothing.
		for member in v.members {
			d, is_decl := member.(^Decl)
			if !is_decl {
				continue
			}
			member_bound := len(w.bound)
			missing := unresolved_in_form(w, d)
			resize(&w.bound, member_bound)
			if missing != "" {
				return missing
			}
		}
	case ^Stmt_Branch:
	}
	return ""
}

// design.md "when statement": a procedure-scope `when` checks its selected branch
// and nothing else, so the walk reads no other: the branch already selected, or
// the one a condition that can be answered here selects, whose declarations stay in
// scope after it. A condition that cannot leaves either branch possible, and both
// are read, each apart from the other and from what follows.
@(private = "file")
unresolved_in_when :: proc(w: ^When_Walk, v: ^Stmt_When) -> string {
	if v.resolved {
		return v.selected == nil ? "" : unresolved_in_stmts(w, ..v.selected.stmts)
	}
	if missing := unresolved_name(w, v.cond); missing != "" {
		return missing
	}
	value, known := known_condition(w, v.cond)
	bound := len(w.bound)
	defer if !known {
		resize(&w.bound, bound)
	}
	if v.then != nil && (value || !known) {
		if missing := unresolved_in_stmts(w, ..v.then.stmts); missing != "" {
			return missing
		}
		if !known {
			resize(&w.bound, bound)
		}
	}
	if value && known {
		return ""
	}
	#partial switch otherwise in v.otherwise {
	case ^Stmt_When:
		return unresolved_in_when(w, otherwise)
	case ^Block:
		return unresolved_in_stmts(w, ..otherwise.stmts)
	}
	return ""
}

// The answer of a reached `when` condition, once nothing it reads can change. It
// is asked in a probe from the declaration's package scope, as `receiver_type`
// types an operand, so not of a condition reading a name the walk bound, such as
// a generic parameter, whose answer waits for the body's own check.
@(private = "file")
known_condition :: proc(w: ^When_Walk, cond: Expr) -> (value: bool, known: bool) {
	k := w.k
	if cond == nil || reads_bound_name(w, cond) {
		return
	}
	probe := begin_probe(k.c)
	defer end_probe(k.c, probe)
	return check_when_condition(k, cond)
}

// Type syntax and where it is written, which is where its names are looked up.
@(private = "file")
Written_Type :: struct {
	expr:     Expr,
	location: Checker_Location,
}

// What `type` says of a literal of it: whether its keys are expressions, an
// array's index or index range or a map's key, where a record literal's key is a
// field name; and the type its elements take from it.
//
// The type is read as syntax, through the package-scope names it is declared
// under, so nothing is resolved before it has settled. With `probe`, a type
// written in the condition's own text that the syntax does not classify, as a
// generic instance, is resolved in a probe. A literal with no type from either
// source has field names for keys, and a bare name keying it is left for the
// check to report.
@(private = "file")
literal_shape :: proc(w: ^When_Walk, type: Written_Type, probe: bool) -> (keys_are_values: bool, element: Written_Type) {
	k := w.k
	saved := k.location
	defer k.location = saved
	k.location = type.location

	syntax := type.expr
	followed := make([dynamic]Symbol_Id, 0, 4, context.temp_allocator)
	for {
		#partial switch v in syntax {
		case ^Type_Distinct:
			syntax = v.elem
			continue
		case ^Expr_Ident:
			// Bound names are those of the declaration being read, which ends at the
			// first alias followed out of it.
			if len(followed) == 0 && is_bound(w, v.name) {
				break
			}
			id, found_in := lookup_symbol_with_scope(k.scope, identifier_of(k.c, v))
			symbol := symbol_of(k.c, id)
			if found_in == nil || found_in.kind != .Package || symbol.decl == nil || slice.contains(followed[:], id) {
				break
			}
			if value := decl_value(symbol.decl); value != nil {
				append(&followed, id)
				enter_symbol_location(k, symbol)
				syntax = value
				continue
			}
		}
		break
	}
	#partial switch v in syntax {
	case nil:
		return false, {}
	case ^Type_Record:
		if v.kind == .Struct {
			return false, {}
		}
	case ^Type_Array:
		return true, {v.elem, k.location}
	case ^Type_Slice:
		return true, {v.elem, k.location}
	case ^Type_Dynamic_Array:
		return true, {v.elem, k.location}
	case ^Type_Map:
		return true, {v.value, k.location}
	}
	if !probe || w.following {
		return false, {}
	}
	k.location = saved
	speculation := begin_probe(k.c)
	target := resolve_type_syntax(k, type.expr)
	end_probe(k.c, speculation)
	info := underlying_info(k.c, target)
	return info != nil && info.kind != .Struct, {}
}
