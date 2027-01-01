// `-dump-checked`: what checking settled, after every body and before the
// whole-program analyses, for comparing one compiler with another. No internal
// id shows: a type goes by its name, a declaration by its package and where it
// is written, and a place by its bytes in its file.
//
// The declarations of each package come first, in source order, each generic
// one's instances below it, and then the bodies. The syntax a call, a loop, or a
// lowering copied is printed as the source wrote it: each step of a static loop
// and each copy of a case is a body of its own.
package lokec

import "core:fmt"
import "core:math/big"
import "core:slice"
import "core:strings"

@(private = "file")
Dump_Body :: struct {
	// Where its declaration or its step is written: the file's place in the
	// package, the byte, and which copy of that text this is.
	file:     int,
	lo:       u32,
	identity: string,
	text:     string,
}

@(private = "file")
Dump_Node :: struct {
	span: Span,
	text: string,
}

@(private = "file")
Checked_Dump :: struct {
	c:         ^Compiler,
	out:       strings.Builder,
	// The nominal types a body or a declaration names, each once, and those
	// whose layout is written.
	named:     [dynamic]Type_Id,
	is_named:  map[Type_Id]bool,
	described: map[Type_Id]bool,
	bodies:    map[Package_Id][dynamic]Dump_Body,
	// The body being walked.
	pkg:       Package_Id,
	owner:     string,
	file:      u32,
	nodes:     ^[dynamic]Dump_Node,
	// The span of the statement a lowered block stands for, which the nodes
	// lowering made up carry.
	generated: Span,
}

// In temporary storage. The program must have checked without errors.
checked_dump :: proc(c: ^Compiler) -> string {
	context.allocator = context.temp_allocator
	order := package_order(c)
	d := Checked_Dump{c = c, generated = NO_SPAN}
	for body in c.checked_bodies {
		symbol := symbol_of(c, body.literal.symbol)
		if symbol == nil || body.literal.body == nil {
			continue
		}
		d.pkg = symbol.pkg
		dump_unit(&d, declaration_key(c, body.literal.symbol), body.literal.span, body.literal.body.stmts, nil, body.literal.signature)
	}
	for id in order {
		d.pkg = id
		dump_initializers(&d, package_of(c, id))
	}

	// Writing one declaration names more types, so the instances wait.
	instances := make(map[Symbol_Id][dynamic]string)
	listed := make(map[Package_Id][]Symbol_Id)
	for id in order {
		symbols := make([dynamic]Symbol_Id)
		for file in package_of(c, id).files {
			for item in file.active_items {
				list_declared(c, item, &symbols)
			}
		}
		listed[id] = symbols[:]
		for symbol in symbols {
			if type := declared_type_of(c, symbol); type != INVALID_TYPE {
				d.described[type] = true
			}
			name_declared_types(&d, symbol)
		}
		for instance in package_of(c, id).instances {
			append(map_entry_of(&instances, instance.template), declaration_line(&d, instance.symbol))
		}
	}
	for index := 0; index < len(d.named); index += 1 {
		type := d.named[index]
		if d.described[type] {
			continue
		}
		d.described[type] = true
		info := type_of(c, type)
		template := info.instance_of != INVALID_SYMBOL ? info.instance_of : info.symbol
		append(map_entry_of(&instances, template), type_line(&d, type))
	}
	declarations := make(map[Package_Id]string)
	for id in order {
		b := strings.builder_make()
		for symbol in listed[id] {
			strings.write_string(&b, declaration_line(&d, symbol))
			// A member of an instance has no declaration that it is of, as `_` has none.
			if symbol != INVALID_SYMBOL {
				write_sorted(&b, instances[symbol][:])
				delete_key(&instances, symbol)
			}
		}
		declarations[id] = strings.to_string(b)
	}
	// What is declared in a body, by where it is.
	rest := make(map[Package_Id][dynamic]string)
	for template, lines in instances {
		symbol := symbol_of(c, template)
		append(map_entry_of(&rest, symbol == nil ? order[0] : symbol.pkg), ..lines[:])
	}

	for id in order {
		pkg := package_of(c, id)
		fmt.sbprintfln(&d.out, "package %s %q", identifier_text(c, pkg.name), pkg.key)
		strings.write_string(&d.out, declarations[id])
		write_sorted(&d.out, rest[id][:])
		bodies := d.bodies[id][:]
		slice.stable_sort_by(bodies, proc(a, b: Dump_Body) -> bool {
			if a.file != b.file { return a.file < b.file }
			if a.lo != b.lo { return a.lo < b.lo }
			return a.identity < b.identity
		})
		for body in bodies {
			fmt.sbprintfln(&d.out, "body %s", body.identity)
			strings.write_string(&d.out, body.text)
		}
	}
	return strings.to_string(d.out)
}

@(private = "file")
map_entry_of :: proc(m: ^map[$K][dynamic]$V, key: K) -> ^[dynamic]V {
	if key not_in m {
		m[key] = make([dynamic]V)
	}
	return &m[key]
}

@(private = "file")
write_sorted :: proc(b: ^strings.Builder, lines: []string) {
	slice.sort(lines)
	for line in lines {
		strings.write_string(b, "  ")
		strings.write_string(b, line)
	}
}

// ----------------------------------------------------------- declarations --

@(private = "file")
list_declared :: proc(c: ^Compiler, item: Item, out: ^[dynamic]Symbol_Id) {
	#partial switch v in item {
	case ^Decl:
		append(out, ..v.symbols)
	case ^Item_Impl:
		for member in v.members {
			list_declared(c, member, out)
		}
	case ^Item_Foreign_Block:
		for member in v.members {
			append(out, ..member.symbols)
		}
	}
}

// The nominal type `symbol` declares, and not one it is an alias of.
@(private = "file")
declared_type_of :: proc(c: ^Compiler, symbol: Symbol_Id) -> Type_Id {
	sym := symbol_of(c, symbol)
	if sym == nil || sym.kind != .Type {
		return INVALID_TYPE
	}
	info := type_of(c, sym.type)
	return info != nil && info.symbol == symbol ? sym.type : INVALID_TYPE
}

@(private = "file")
name_declared_types :: proc(d: ^Checked_Dump, symbol: Symbol_Id) {
	if type := declared_type_of(d.c, symbol); type != INVALID_TYPE {
		if sym := symbol_of(d.c, symbol); !sym.generic {
			name_parts(d, type)
		}
	}
}

// One declaration: a type's layout, a constant's value, a signature as resolved.
@(private = "file")
declaration_line :: proc(d: ^Checked_Dump, symbol: Symbol_Id) -> string {
	c := d.c
	sym := symbol_of(c, symbol)
	if sym == nil {
		return "_\n"
	}
	key := declaration_key(c, symbol)
	if type := declared_type_of(c, symbol); type != INVALID_TYPE && !sym.generic {
		return type_line(d, type)
	}
	if sym.generic || symbol_is_unchecked_template(c, sym) {
		return fmt.aprintf("generic %s\n", key)
	}
	#partial switch sym.kind {
	case .Proc:
		return fmt.aprintf("proc %s: %s%s\n", key, named_type(d, sym.proc_type), sym.diverges ? " -> !" : "")
	case .Proc_Group:
		b := strings.builder_make()
		fmt.sbprintf(&b, "group %s:", key)
		for member in sym.members {
			fmt.sbprintf(&b, " %s", declaration_key(c, member))
		}
		strings.write_string(&b, "\n")
		return strings.to_string(b)
	case .Type:
		return fmt.aprintf("alias %s: %s\n", key, named_type(d, sym.type))
	case .Var:
		return fmt.aprintf("var %s: %s\n", key, named_type(d, sym.type))
	}
	return fmt.aprintf("const %s: %s = %s\n", key, named_type(d, sym.type), constant_text(d, sym.const_value))
}

// An unused template's signature is never resolved, so it is told by its syntax.
@(private = "file")
symbol_is_unchecked_template :: proc(c: ^Compiler, sym: ^Symbol) -> bool {
	return sym.instance_of == INVALID_SYMBOL && declaration_generic_kind(sym.decl) != .None
}

@(private = "file")
type_line :: proc(d: ^Checked_Dump, type: Type_Id) -> string {
	c := d.c
	info := type_of(c, type)
	b := strings.builder_make()
	fmt.sbprintf(&b, "type %s %s", bounded_sort_key(typeid_sort_key(c, type)), KIND_NAMES[info.kind])
	if type_is_supported(c, type) && info.kind != .Interface {
		fmt.sbprintf(&b, " size=%d align=%d", type_size(c, type), type_align(c, type))
	}
	#partial switch info.kind {
	case .Struct:
		for field, index in info.fields {
			member := symbol_of(c, field)
			fmt.sbprintf(&b, " %s@%d:%s", identifier_text(c, member.name), type_field_offset(c, type, index), named_type(d, member.type))
		}
	case .Union:
		for payload, index in info.variants {
			fmt.sbprintf(&b, " %s:%s", identifier_text(c, info.variant_names[index]), payload == TYPE_VOID ? "" : named_type(d, payload))
		}
	case .Enum:
		for field in info.fields {
			member := symbol_of(c, field)
			fmt.sbprintf(&b, " %s=%s", identifier_text(c, member.name), constant_text(d, member.const_value))
		}
	case .Distinct:
		fmt.sbprintf(&b, " of %s", named_type(d, info.element))
	}
	strings.write_string(&b, "\n")
	return strings.to_string(b)
}

@(private = "file")
KIND_NAMES := #partial [Type_Kind]string {
	.Struct    = "struct",
	.Union     = "union",
	.Enum      = "enum",
	.Interface = "interface",
	.Distinct  = "distinct",
}

// The type's name, noting each nominal type it is made of, whose layout the dump
// then holds.
@(private = "file")
named_type :: proc(d: ^Checked_Dump, type: Type_Id) -> string {
	name_type(d, type)
	return type_name_alloc(d.c, type, context.temp_allocator)
}

@(private = "file")
name_type :: proc(d: ^Checked_Dump, type: Type_Id) {
	if type < FIRST_DYNAMIC_TYPE || d.is_named[type] {
		return
	}
	d.is_named[type] = true
	info := type_of(d.c, type)
	if info == nil {
		return
	}
	#partial switch info.kind {
	case .Struct, .Union, .Enum, .Distinct:
		// A record the compiler made, such as an iterator, has no declaration.
		if symbol_of(d.c, info.symbol) != nil || info.instance_of != INVALID_SYMBOL {
			append(&d.named, type)
		}
	}
	name_parts(d, type)
}

@(private = "file")
name_parts :: proc(d: ^Checked_Dump, type: Type_Id) {
	info := type_of(d.c, type)
	#partial switch info.kind {
	case .Struct:
		for field in info.fields {
			name_type(d, symbol_of(d.c, field).type)
		}
		return
	case .Union:
		for payload in info.variants {
			name_type(d, payload)
		}
		return
	}
	name_type(d, info.element)
	name_type(d, info.key)
	name_type(d, info.result)
	for parameter in info.parameters {
		name_type(d, parameter)
	}
}

// ----------------------------------------------------------------- bodies --

// What the initializers and attributes of `pkg`'s file-scope declarations hold,
// which no procedure does.
@(private = "file")
dump_initializers :: proc(d: ^Checked_Dump, pkg: ^Package) {
	for file in pkg.files {
		for item in file.active_items {
			#partial switch v in item {
			case ^Decl:
				if len(v.symbols) == 0 || declaration_generic_kind(v) != .None {
					continue
				}
				#partial switch _ in decl_value(v) {
				case ^Expr_Proc, ^Expr_Proc_Group, ^Expr_Operator, ^Type_Record, ^Type_Interface:
					continue
				}
				dump_unit(d, declaration_key(d.c, v.symbols[0]), v.span, nil, v.values)
			case ^Item_Static_Assert:
				dump_unit(d, "static_assert", v.span, nil, {v.call})
			}
		}
	}
}

// One body, or one step of a static loop in one: its nodes in source order.
@(private = "file")
dump_unit :: proc(d: ^Checked_Dump, identity: string, span: Span, stmts: []Stmt, exprs: []Expr, signature: ^Type_Proc = nil) {
	outer := d^
	nodes := make([dynamic]Dump_Node)
	d.owner, d.file, d.nodes = identity, span.file, &nodes
	if signature != nil {
		// The parameters that the body owns, and drops as its locals.
		for parameter in signature.params {
			for id, index in parameter.symbols {
				if sym := symbol_of(d.c, id); sym != nil && sym.mode == .Move && index < len(parameter.names) {
					dump_binding(d, Name{text = parameter.names[index].name.text, span = parameter.names[index].name.span}, id)
				}
			}
		}
	}
	for stmt in stmts {
		dump_stmt(d, stmt)
	}
	for expr in exprs {
		dump_expr(d, expr)
	}
	d.owner, d.file, d.nodes, d.generated = outer.owner, outer.file, outer.nodes, outer.generated

	// Outermost first at one place; the walk's order tells the rest apart.
	slice.stable_sort_by(nodes[:], proc(a, b: Dump_Node) -> bool {
		if a.span.lo != b.span.lo { return a.span.lo < b.span.lo }
		return a.span.hi > b.span.hi
	})
	b := strings.builder_make()
	for node in nodes {
		fmt.sbprintfln(&b, "  %d %d %s", node.span.lo, node.span.hi, node.text)
	}
	file := declaring_file_index(d.c, d.pkg, span.file)
	append(map_entry_of(&d.bodies, d.pkg), Dump_Body{file, span.lo, identity, strings.to_string(b)})
}

@(private = "file")
add_node :: proc(d: ^Checked_Dump, span: Span, format: string, args: ..any) {
	if span.file == d.file && span.hi > span.lo {
		append(d.nodes, Dump_Node{span, fmt.aprintf(format, ..args)})
	}
}

@(private = "file")
dump_block :: proc(d: ^Checked_Dump, block: ^Block) {
	if block != nil {
		for stmt in block.stmts {
			dump_stmt(d, stmt)
		}
	}
}

@(private = "file")
dump_binding :: proc(d: ^Checked_Dump, name: Name, symbol: Symbol_Id) {
	if sym := symbol_of(d.c, symbol); sym != nil {
		add_node(d, name.span, "%s: %s%s", name.text, named_type(d, sym.type), drops_text(sym))
	}
}

// Where a managed local is dropped: as its scope ends or is left, as a panic unwinds,
// and whether a hidden flag says if it holds a value (`assign_cleanup_slots`).
@(private = "file")
drops_text :: proc(sym: ^Symbol) -> string {
	if !sym.drop_at_exit && !sym.drop_on_unwind && !sym.drop_conditional {
		return ""
	}
	return strings.concatenate(
		{" drops", sym.drop_at_exit ? " exit" : "", sym.drop_on_unwind ? " unwind" : "", sym.drop_conditional ? " flag" : ""},
	)
}

@(private = "file")
dump_loop_binding :: proc(d: ^Checked_Dump, binding: Foreach_Binding) {
	dump_binding(d, binding.name, binding.symbol)
	for inner in binding.group {
		dump_loop_binding(d, inner)
	}
}

@(private = "file")
dump_stmt :: proc(d: ^Checked_Dump, stmt: Stmt) {
	switch v in stmt {
	case ^Stmt_Error, ^Stmt_Branch, ^Item_Impl:
	case ^Decl:
		for name, index in v.names {
			if index < len(v.symbols) {
				dump_binding(d, name, v.symbols[index])
			}
		}
		if declaration_generic_kind(v) != .None {
			return
		}
		dump_expr(d, v.declared_type)
		dump_expr(d, v.via)
		for value, index in v.values {
			dump_expr(d, value)
			dump_clone(d, value, v.value_clones, index)
		}
	case ^Block:
		dump_block(d, v)
	case ^Stmt_Expr:
		for expr in v.exprs {
			dump_expr(d, expr)
		}
	case ^Stmt_Assign:
		if v.operator != INVALID_SYMBOL {
			add_node(d, v.op_span, "operator %s%s", declaration_key(d.c, v.operator), v.operator_direct ? "" : " then store")
		}
		for setter, index in v.setters {
			if setter.symbol != INVALID_SYMBOL {
				add_node(d, expr_span(v.lhs[index]), "set %s", declaration_key(d.c, setter.symbol))
			}
		}
		// Its operands were checked as copies in the block that runs instead.
		if v.lowered != nil {
			enclosing := d.generated
			d.generated = v.span
			dump_block(d, v.lowered)
			d.generated = enclosing
			return
		}
		for stmts in v.preparations {
			for inner in stmts {
				dump_stmt(d, inner)
			}
		}
		for expr, index in v.lhs {
			dump_expr(d, expr)
			// What the assignment finds there and drops first.
			if index < len(v.destination_live) && v.destination_live[index] != .Live {
				add_node(d, expr_span(expr), "over %v", v.destination_live[index])
			}
		}
		for expr, index in v.rhs {
			dump_expr(d, expr)
			dump_clone(d, expr, v.rhs_clones, index)
		}
	case ^Stmt_If:
		dump_stmt(d, v.init)
		dump_expr(d, v.cond)
		dump_block(d, v.then)
		dump_stmt(d, v.otherwise)
	case ^Stmt_For:
		dump_stmt(d, v.init)
		dump_expr(d, v.cond)
		dump_stmt(d, v.post)
		dump_block(d, v.body)
	case ^Stmt_Foreach:
		dump_foreach(d, v)
	case ^Stmt_When:
		add_node(d, v.span, "when %s", v.selected == nil ? "nothing" : v.selected == v.then ? "then" : "else")
		dump_expr(d, v.cond)
		if chained, is_chain := v.otherwise.(^Stmt_When); is_chain && v.selected != v.then {
			dump_stmt(d, chained)
		} else {
			dump_block(d, v.selected)
		}
	case ^Stmt_Switch:
		dump_switch(d, v)
	case ^Stmt_Defer:
		dump_stmt(d, v.stmt)
	case ^Stmt_Return:
		if v.value != nil {
			dump_expr(d, v.value.expr)
			if v.value.clone_on_return {
				add_node(d, expr_span(v.value.expr), "clone")
			}
		}
	case ^Stmt_Parallel:
		dump_expr(d, v.executor)
		dump_block(d, v.body)
	case ^Stmt_Spawn:
		if v.result != nil {
			dump_expr(d, v.result)
		}
		dump_expr(d, v.call)
	}
}

@(private = "file")
dump_clone :: proc(d: ^Checked_Dump, value: Expr, clones: []bool, index: int) {
	if index < len(clones) && clones[index] {
		add_node(d, expr_span(value), "clone")
	}
}

@(private = "file")
dump_foreach :: proc(d: ^Checked_Dump, v: ^Stmt_Foreach) {
	dump_expr(d, v.iterable)
	if v.kind != .Static {
		add_node(d, v.span, "foreach %s%s", named_type(d, v.element_type), v.borrows ? " lent" : "")
		if v.next_symbol != INVALID_SYMBOL {
			add_node(d, v.span, "next %s", declaration_key(d.c, v.next_symbol))
		}
		for binding in v.bindings {
			dump_loop_binding(d, binding)
		}
		dump_block(d, v.body)
		return
	}
	for body, index in v.expansion {
		step := fmt.aprintf("%s step %d:%d", d.owner, v.span.lo, index)
		dump_unit(d, step, body.span, body.stmts, nil)
	}
}

@(private = "file")
dump_switch :: proc(d: ^Checked_Dump, v: ^Stmt_Switch) {
	dump_stmt(d, v.init)
	dump_expr(d, v.subject)
	for &entry in v.cases {
		if entry.expanded.text != "" {
			// An expanded case's copies share their text, so each is a body.
			copy := fmt.aprintf("%s case %d %s", d.owner, entry.span.lo, constant_text(d, entry.descriptor))
			dump_unit(d, copy, entry.span, entry.stmts, nil)
			continue
		}
		for value in entry.values {
			dump_expr(d, value)
		}
		dump_binding(d, entry.binding, entry.binding_symbol)
		for field in entry.fields {
			dump_binding(d, field.name, field.symbol)
		}
		for stmt in entry.stmts {
			dump_stmt(d, stmt)
		}
	}
}

// A node: its own type, what it converts to, its constant, and what it selects.
@(private = "file")
dump_expr :: proc(d: ^Checked_Dump, expr: Expr) {
	base := expr_base(expr)
	if base == nil {
		return
	}
	c := d.c
	b := strings.builder_make()
	if base.denoted_type != INVALID_TYPE {
		fmt.sbprintf(&b, "type %s", named_type(d, base.denoted_type))
	} else {
		strings.write_string(&b, base.type == INVALID_TYPE ? "_" : named_type(d, unconverted_type(expr)))
		if conversion_source(base) != INVALID_TYPE {
			fmt.sbprintf(&b, " to %s", named_type(d, base.type))
		}
		if base.copied_as != INVALID_TYPE {
			fmt.sbprintf(&b, " copied")
		}
		if base_is_const(base) {
			fmt.sbprintf(&b, " = %s", node_constant_text(d, base.const_value))
		}
	}
	if symbol := base.resolution.symbol; symbol != INVALID_SYMBOL {
		fmt.sbprintf(&b, " is %s", declaration_key(c, symbol))
	}
	// Where a type is applied is not told apart, as only an alias's value is such a node.
	if call, is_call := expr.(^Expr_Call); is_call && base.denoted_type == INVALID_TYPE {
		write_call(d, &b, call)
	}
	// The name of a generic type before its arguments, or of a method, is no value.
	if base.span != d.generated && strings.to_string(b) != "_" {
		add_node(d, base.span, "%s", strings.to_string(b))
	}

	#partial switch v in expr {
	case ^Expr_Proc:
		return // a body of its own
	case ^Expr_Call:
		if v.dispatch != nil {
			// Each variant's call resolved the callee and the arguments afresh.
			dump_expr(d, v.dispatch.subject)
			for entry in v.dispatch.cases {
				if entry.arm != nil {
					arm := entry.arm
					dump_unit(d, fmt.aprintf("%s arm %d %v", d.owner, v.span.lo, entry.variant_indices), v.span, nil, {arm})
				}
			}
			return
		}
	case ^Expr_Composite:
		info := underlying_info(c, unconverted_type(expr))
		for element, index in v.elements {
			if element.key != nil && info != nil && info.kind == .Struct && index < len(v.field_indices) {
				add_node(d, expr_span(element.key), "field %d", v.field_indices[index])
			}
			dump_clone(d, element.value, v.element_clones, index)
		}
	case ^Expr_Or_Else:
		if v.fallback_clone { add_node(d, expr_span(v.fallback), "clone") }
	case ^Expr_Cond:
		if v.then_clone { add_node(d, expr_span(v.then), "clone") }
		if v.else_clone { add_node(d, expr_span(v.otherwise), "clone") }
	}
	expr_children(expr, d, proc(data: rawptr, child: Expr) -> bool {
		dump_expr((^Checked_Dump)(data), child)
		return false
	})
}

// The operation a call is, what fills the parameters no argument does, and the
// order its arguments run in where that is not the parameters'.
@(private = "file")
write_call :: proc(d: ^Checked_Dump, b: ^strings.Builder, call: ^Expr_Call) {
	switch op in call.operation {
	case nil:
	case Call_Procedure:       strings.write_string(b, " call")
	case Call_Compile_Time:    strings.write_string(b, " apply")
	case Call_Builtin:         strings.write_string(b, " builtin")
	case Call_Conversion:      strings.write_string(b, op.clones ? " convert clone" : " convert")
	case Call_Reflect:         fmt.sbprintf(b, " reflect %v %s", op.op, declaration_key(d.c, op.field))
	case Call_Text:            fmt.sbprintf(b, " text %v", op.op)
	case Call_Enum_From_Int:   fmt.sbprintf(b, " enum_from_int %s", named_type(d, op.type))
	case Call_Union_Construct: fmt.sbprintf(b, " construct %d%s", op.index, op.clone ? " clone" : "")
	case Call_Union_As:        fmt.sbprintf(b, " as %d", op.index)
	case Call_Text_Conversion: fmt.sbprintf(b, " text %v", op.op)
	case Call_Atomic:          fmt.sbprintf(b, " atomic %s %v %v", named_type(d, op.type), op.order, op.failure_order)
	case Call_Simd_Reduce:     fmt.sbprintf(b, " reduce %v", op.fold)
	case Call_Dyn_Conversion:  strings.write_string(b, " dyn")
	case Call_Dyn_Slot:        fmt.sbprintf(b, " slot %d", op.index)
	case Call_Allocation:      fmt.sbprintf(b, " allocate %s%s", named_type(d, op.type), op.fallible ? " fallible" : "")
	case Call_Box_Unbox:       strings.write_string(b, " unbox")
	}
	for argument, index in call.bound {
		if base := expr_base(argument); base != nil && base.default_copy {
			fmt.sbprintf(b, " default:%d", index)
		}
	}
	if call.bound_order != nil {
		fmt.sbprintf(b, " order:%v", call.bound_order)
	}
	if call.is_variadic {
		fmt.sbprintf(b, " pack:%d", call.variadic_forwards ? -1 : len(call.variadic_pack))
	}
}

// ------------------------------------------------------------------ names --

// An aggregate's parts are nodes of their own where it is written, and part of
// the constant's declaration where it is named.
@(private = "file")
node_constant_text :: proc(d: ^Checked_Dump, value: Const_Value) -> string {
	return value.kind == .Aggregate ? "aggregate" : constant_text(d, value)
}

@(private = "file")
constant_text :: proc(d: ^Checked_Dump, value: Const_Value) -> string {
	#partial switch value.kind {
	case .Invalid:
		return "_"
	case .Integer, .Rune:
		return integer_text(value.integer)
	case .Boolean, .Nil:
		return const_key_text(d.c, value)
	case .Type:
		if _, known := typeid_const_number(d.c, value); !known {
			return named_type(d, value.type_value)
		}
	case .Float:
		if value.exact != nil {
			return bounded_sort_key(fmt.aprintf("%s/%s", integer_text(value.exact.numerator), integer_text(value.exact.denominator)))
		}
		return const_key_text(d.c, value)
	case .String:
		return fmt.aprintf("%q", bounded_sort_key(value.text))
	}
	return bounded_sort_key(value_key(d.c, value))
}

// Decimal, or hexadecimal past any fixed width: decimal takes time quadratic in
// the length, minutes for a constant of a million bits.
@(private = "file")
integer_text :: proc(value: Big_Int) -> string {
	value := value
	if bits, _ := big.count_bits(&value); bits <= 128 {
		return bi_text(context.temp_allocator, value)
	}
	text, _ := big.int_itoa_string(&value, 16, false, context.temp_allocator)
	return bounded_sort_key(fmt.aprintf("0x%s", text))
}
