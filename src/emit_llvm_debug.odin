// Markers keep source tracking out of individual instruction-emission sites;
// they are resolved once the module is complete. See compiler-architecture.md
// "LLVM and toolchain". Natvis follows runtime map entries and erased values
// that LLVM metadata cannot describe.
package lokec

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

@(private = "file")
PROC_MARKER :: ";dbg.proc "
@(private = "file")
LOCATION_MARKER :: ";dbg.loc "
@(private = "file")
VARIABLE_MARKER :: ";dbg.var "
@(private = "file")
OPEN_MARKER :: ";dbg.open"
@(private = "file")
CLOSE_MARKER :: ";dbg.close"
@(private = "file")
WITNESS_MARKER :: ";dbg.witness "
@(private = "file")
GLOBAL_MARKER :: ";dbg.global "

// Writes a line that `attach_debug_info` takes out again, so that marking code
// does not change it: the newest `load` stays the newest.
@(private = "file")
debug_mark :: proc(e: ^Emitter, format: string, args: ..any) {
	held := loaded_is_newest(e)
	fmt.sbprintfln(&e.b, format, ..args)
	keep_loaded(e, held)
}

@(private)
debug_mark_proc :: proc(e: ^Emitter, symbol_id: Symbol_Id) {
	if e.c.debug_info {
		fmt.sbprintfln(&e.b, "%s%d", PROC_MARKER, u32(symbol_id))
	}
}

@(private)
debug_mark_location :: proc(e: ^Emitter, span: Span) {
	if e.c.debug_info && span.file != NO_FILE {
		debug_mark(e, "%s%d %d", LOCATION_MARKER, span.file, span.lo)
		e.debug_span = span
	}
}

// The code a statement or block runs as it ends, such as its scope's cleanup,
// at its closing `}`.
@(private)
debug_mark_end :: proc(e: ^Emitter, span: Span) {
	if span.hi > span.lo {
		debug_mark_location(e, Span{file = span.file, lo = span.hi - 1})
	}
}

@(private)
debug_mark_scope :: proc(e: ^Emitter, open: bool) {
	if e.c.debug_info {
		debug_mark(e, "%s", open ? OPEN_MARKER : CLOSE_MARKER)
	}
}

// The witness table written next is `witness_order[index]`. A table without
// slots may share its address with another, so natvis compares no view's
// `witness` with it (`debug_dyn_natvis`) and it gets no debug name.
@(private)
debug_mark_witness :: proc(e: ^Emitter, index: int) {
	if e.c.debug_info && len(e.c.witness_order[index].slots) > 0 {
		fmt.sbprintfln(&e.b, "%s%d", WITNESS_MARKER, index)
	}
}

// The global written next is the storage of `symbol_id`, a file-scope
// variable or a `static` or `thread_local` local.
@(private)
debug_mark_global :: proc(e: ^Emitter, symbol_id: Symbol_Id) {
	if e.c.debug_info {
		fmt.sbprintfln(&e.b, "%s%d", GLOBAL_MARKER, u32(symbol_id))
	}
}

// The local `symbol_id` is at `address` from here on: its slot, or with `computed` a
// place in another value's storage. LLVM keeps a computed address only until its last
// use, so the debugger reads that one from a slot of its own, written `*<slot>`.
@(private)
debug_mark_variable :: proc(e: ^Emitter, symbol_id: Symbol_Id, address: string, computed := false) {
	if !e.c.debug_info || symbol_id == INVALID_SYMBOL {
		return
	}
	held := loaded_is_newest(e)
	named := address
	if computed {
		slot := alloca(e, "ptr")
		store_scalar(e, "ptr", address, slot)
		named = fmt.tprintf("*%s", slot)
	}
	keep_loaded(e, held) // a slot of the debugger's own
	debug_mark(e, "%s%d %s", VARIABLE_MARKER, u32(symbol_id), named)
}

@(private = "file")
Debug_Info :: struct {
	c:         ^Compiler,
	meta:      strings.Builder,
	count:     int,
	files:     map[u32]int,
	types:     map[Type_Id]int,
	// The pointers, arrays, and `distinct` types being described, with no record
	// between them (`debug_type`).
	chain:     [dynamic]Type_Id,
	// By scope, line, and column.
	locations: map[[3]int]int,
	// Types only natvis names, kept by the compile unit.
	retained:  [dynamic]int,
	map_table: int,
	natvis:    strings.Builder,
	// The `witness$<n>` variables the witness tables' definitions carry.
	globals:   [dynamic]int,
	// The witness tables the module defines, by their place in `witness_order`,
	// each at the `<n>` it is named by: one that nothing refers to is dropped with
	// its marker (`prune_unreachable`).
	witnesses: [dynamic]int,
	dyns:      [dynamic]Type_Id,
	// The type names taken.
	names:     map[string]bool,
	// A procedure's subprogram made for its static locals, whose globals come
	// before its `define`; the procedure's marker takes it.
	early:     map[Symbol_Id]int,
}

// Metadata `!0` to `!3` are fixed: the unit, the two module flags, and the one
// subroutine type every procedure shares, since no debugger needs its
// parameter types to set a breakpoint or walk the stack.
@(private = "file")
UNIT :: 0
@(private = "file")
SUBROUTINE_TYPE :: 3

@(private = "file")
Debug_Proc :: struct {
	symbol:     ^Symbol,
	subprogram: int,
	location:   int,
	// The statement `location` names.
	span:       Span,
	// The open scopes, innermost last: each one's `DILexicalBlock`, or -1 until
	// a local is declared in it, so a scope without locals adds no block.
	blocks:     [dynamic]int,
}

// The module with every marker replaced: a marked procedure's `define` and its
// instructions carry `!dbg`, its locals are declared where they get their
// addresses, and the metadata they name follows the module. An unmarked
// function, such as a thunk, gets none, and markers inside it vanish.
@(private)
attach_debug_info :: proc(e: ^Emitter, module: string) -> string {
	c := e.c
	d := Debug_Info{c = c, count = SUBROUTINE_TYPE + 1}
	strings.write_string(&d.natvis, NATVIS_HEADER)
	out: strings.Builder
	current: Maybe(Debug_Proc)
	// The metadata of the global the next line defines, or -1.
	global := -1
	rest := module
	for line in strings.split_lines_iterator(&rest) {
		p, inside := &current.?
		switch {
		case strings.has_prefix(line, PROC_MARKER):
			id, _ := strconv.parse_uint(line[len(PROC_MARKER):])
			symbol := symbol_of(c, Symbol_Id(id))
			// A CPU copy's marker follows the plain body's, so only one of
			// them takes the subprogram its static locals name.
			subprogram, early := d.early[Symbol_Id(id)]
			if early {
				delete_key(&d.early, Symbol_Id(id))
			} else {
				subprogram = debug_subprogram(&d, symbol, e.names[Symbol_Id(id)])
			}
			current = Debug_Proc {
				symbol     = symbol,
				subprogram = subprogram,
				location   = debug_location(&d, subprogram, symbol.span),
				span       = symbol.span,
			}
			// The `define` line just written ends in ` {`.
			resize(&out.buf, len(out.buf) - len(" {\n"))
			fmt.sbprintfln(&out, " !dbg !%d {{", subprogram)
		case strings.has_prefix(line, LOCATION_MARKER):
			file_text, _, lo_text := strings.partition(line[len(LOCATION_MARKER):], " ")
			file, _ := strconv.parse_uint(file_text)
			lo, _ := strconv.parse_uint(lo_text)
			// A location's file is its subprogram's, so a statement written in
			// another file keeps the location before it.
			if inside && u32(file) == p.symbol.span.file {
				p.span = Span{file = u32(file), lo = u32(lo)}
				p.location = debug_location(&d, debug_scope(p), p.span)
			}
		case line == OPEN_MARKER:
			if inside {
				append(&p.blocks, -1)
			}
		case line == CLOSE_MARKER:
			// The code after a scope keeps its location's line, outside the scope.
			if inside && len(p.blocks) > 0 {
				pop(&p.blocks)
				p.location = debug_location(&d, debug_scope(p), p.span)
			}
		case strings.has_prefix(line, VARIABLE_MARKER):
			if inside {
				debug_declare(&d, &out, p, line[len(VARIABLE_MARKER):])
			}
		case strings.has_prefix(line, WITNESS_MARKER):
			index, _ := strconv.parse_uint(line[len(WITNESS_MARKER):])
			global = debug_witness(&d, int(index))
		case strings.has_prefix(line, GLOBAL_MARKER):
			id, _ := strconv.parse_uint(line[len(GLOBAL_MARKER):])
			global = debug_variable_global(&d, e, Symbol_Id(id))
		case inside && strings.has_prefix(line, "  "):
			write_with_dbg(&out, line, p.location)
		case global >= 0:
			write_with_dbg(&out, line, global)
			global = -1
		case:
			if line == "}" {
				current = nil
			}
			fmt.sbprintln(&out, line)
		}
	}

	debug_module_trailer(&d, &out)
	return strings.to_string(out)
}

// `line` with its `!dbg` attachment. Every instruction of a `-g` module passes
// through here, so this writes without `fmt`'s format parsing.
@(private = "file")
write_with_dbg :: proc(out: ^strings.Builder, line: string, metadata: int) {
	strings.write_string(out, line)
	strings.write_string(out, ", !dbg !")
	strings.write_int(out, metadata)
	strings.write_byte(out, '\n')
}

// What follows the module's code: the natvis rules, which the compiler keeps, the
// compile unit and its flags, and the metadata the code named.
@(private = "file")
debug_module_trailer :: proc(d: ^Debug_Info, out: ^strings.Builder) {
	c := d.c
	debug_dyn_natvis(d)
	strings.write_string(&d.natvis, "</AutoVisualizer>\n")
	retained := debug_list_field(d, "retainedTypes", d.retained[:])
	globals := debug_list_field(d, "globals", d.globals[:])

	optimized := c.opt_mode != .None
	fmt.sbprintln(out, "declare void @llvm.dbg.declare(metadata, metadata, metadata)")
	fmt.sbprintln(out, "!llvm.dbg.cu = !{!0}")
	fmt.sbprintln(out, "!llvm.module.flags = !{!1, !2}")
	// Loke has no DWARF language code; C's describes its procedures well enough.
	// The producer is what `lokec -version` reports, so a PDB names the revision
	// that compiled it.
	fmt.sbprintfln(
		out,
		`!0 = distinct !DICompileUnit(language: DW_LANG_C99, file: !%d, producer: "lokec %s", isOptimized: %v, runtimeVersion: 0, emissionKind: FullDebug%s%s)`,
		debug_file(d, package_of(c, c.root_package).files[0].file), VERSION_WITH_REVISION, optimized, retained, globals,
	)
	fmt.sbprintln(out, `!1 = !{i32 2, !"Debug Info Version", i32 3}`)
	switch c.target.debug_format {
	case .Codeview:
		// Windows debuggers read CodeView, in a PDB the linker writes, and the
		// natvis rules the linker puts in it.
		fmt.sbprintln(out, `!2 = !{i32 2, !"CodeView", i32 1}`)
		c.natvis = strings.to_string(d.natvis)
	case .Dwarf:
		// The version Clang 18 and later default to on Linux.
		fmt.sbprintln(out, `!2 = !{i32 7, !"Dwarf Version", i32 5}`)
	}
	fmt.sbprintln(out, "!3 = !DISubroutineType(types: !{})")
	strings.write_string(out, strings.to_string(d.meta))
}

// `, field: !<n>` for a list that has nodes.
@(private = "file")
debug_list_field :: proc(d: ^Debug_Info, field: string, list: []int) -> string {
	if len(list) == 0 {
		return ""
	}
	nodes: strings.Builder
	for node, index in list {
		fmt.sbprintf(&nodes, "%s!%d", index > 0 ? ", " : "", node)
	}
	return fmt.aprintf(", %s: !%d", field, debug_node(d, "!{{%s}", strings.to_string(nodes)))
}

@(private = "file")
debug_scope :: proc(p: ^Debug_Proc) -> int {
	#reverse for block in p.blocks {
		if block >= 0 {
			return block
		}
	}
	return p.subprogram
}

// `<symbol> <address>` (`debug_mark_variable`) becomes the local's declaration, at
// its own line, in the innermost open scope, so two sibling scopes' locals of one
// name never appear side by side. That scope's block starts here: the code before a
// local's declaration does not see it.
@(private = "file")
debug_declare :: proc(d: ^Debug_Info, out: ^strings.Builder, p: ^Debug_Proc, marker: string) {
	id_text, _, address := strings.partition(marker, " ")
	id, _ := strconv.parse_uint(id_text)
	expression := ""
	if strings.has_prefix(address, "*") {
		address, expression = address[1:], "DW_OP_deref"
	}
	symbol_id := Symbol_Id(id)
	symbol := symbol_of(d.c, symbol_id)
	if symbol.span.file != p.symbol.span.file {
		return
	}
	file := debug_file(d, symbol.span.file)
	line, column := debug_line_col(d, symbol.span)
	if len(p.blocks) > 0 && p.blocks[len(p.blocks) - 1] < 0 {
		p.blocks[len(p.blocks) - 1] = debug_node(
			d, "distinct !DILexicalBlock(scope: !%d, file: !%d, line: %d, column: %d)",
			debug_scope(p), file, line, column,
		)
		p.location = debug_location(d, debug_scope(p), p.span)
	}
	scope := debug_scope(p)
	// A debugger reads a parameter of any other size as a pointer to it, as it would
	// be on Win64, but Loke's slot holds the value.
	arg := ""
	switch type_size(d.c, symbol.type) {
	case 1, 2, 4, 8:
		if index := int(symbol.index); index < len(p.symbol.param_symbols) && p.symbol.param_symbols[index] == symbol_id {
			arg = fmt.aprintf("arg: %d, ", index + 1)
		}
	}
	variable := debug_node(
		d, `!DILocalVariable(name: "%s", %sscope: !%d, file: !%d, line: %d, type: !%d)`,
		llvm_escape(identifier_text(d.c, symbol.name)), arg, scope, file, line,
		debug_type(d, symbol.type),
	)
	fmt.sbprintfln(
		out,
		"  call void @llvm.dbg.declare(metadata ptr %s, metadata !%d, metadata !DIExpression(%s)), !dbg !%d",
		address, variable, expression, debug_location(d, scope, symbol.span),
	)
}

// A variable with static storage. A file-scope one is named as its package's
// procedures are, `core:log.selected`, so another package's of the same name stays
// apart. A `static` or `thread_local` local is described as C describes a
// function-scope static: a global variable scoped to its procedure, which a
// debugger lists with that procedure's locals. LLVM gives a `thread_local` one
// the thread-relative location its storage has.
@(private = "file")
debug_variable_global :: proc(d: ^Debug_Info, e: ^Emitter, symbol_id: Symbol_Id) -> int {
	symbol := symbol_of(d.c, symbol_id)
	scope, name := UNIT, symbol.exported ? symbol.link_name : debug_symbol_name(e.names[symbol_id])
	if symbol.def_scope != nil && symbol.def_scope.owner_proc != nil {
		owner := (^Expr_Proc)(symbol.def_scope.owner_proc).symbol
		subprogram, found := d.early[owner]
		if !found {
			subprogram = debug_subprogram(d, symbol_of(d.c, owner), e.names[owner])
			d.early[owner] = subprogram
		}
		scope, name = subprogram, identifier_text(d.c, symbol.name)
	}
	line, _ := line_col(&d.c.sources[symbol.span.file], symbol.span.lo)
	variable := debug_node(
		d, `distinct !DIGlobalVariable(name: "%s", scope: !%d, file: !%d, line: %d, type: !%d, isLocal: true, isDefinition: true)`,
		llvm_escape(name), scope, debug_file(d, symbol.span.file), line, debug_type(d, symbol.type),
	)
	return debug_global(d, variable)
}

@(private = "file")
debug_node :: proc(d: ^Debug_Info, format: string, args: ..any) -> int {
	id := d.count
	d.count += 1
	debug_node_at(d, id, format, ..args)
	return id
}

// A node whose number was taken before its operands were, so a type can refer
// to itself through a pointer.
@(private = "file")
debug_node_at :: proc(d: ^Debug_Info, id: int, format: string, args: ..any) {
	fmt.sbprintf(&d.meta, "!%d = ", id)
	fmt.sbprintfln(&d.meta, format, ..args)
}

@(private = "file")
debug_file :: proc(d: ^Debug_Info, file: u32) -> int {
	if id, found := d.files[file]; found {
		return id
	}
	path, _ := absolute_path(d.c.sources[file].path)
	id := debug_node(
		d, `!DIFile(filename: "%s", directory: "%s")`,
		llvm_escape(filepath.base(path)), llvm_escape(path_dir(path)),
	)
	d.files[file] = id
	return id
}

@(private = "file")
debug_subprogram :: proc(d: ^Debug_Info, symbol: ^Symbol, llvm_name: string) -> int {
	file := debug_file(d, symbol.span.file)
	line, _ := line_col(&d.c.sources[symbol.span.file], symbol.span.lo)
	name := symbol.exported ? symbol.link_name : debug_symbol_name(llvm_name)
	flags := d.c.opt_mode != .None ? "DISPFlagDefinition | DISPFlagOptimized" : "DISPFlagDefinition"
	return debug_node(
		d,
		`distinct !DISubprogram(name: "%s", scope: !%d, file: !%d, line: %d, type: !%d, scopeLine: %d, spFlags: %s, unit: !%d)`,
		llvm_escape(name), file, file, line, SUBROUTINE_TYPE, line, flags, UNIT,
	)
}

// LLVM allows a column 16 bits; 0 is an unknown one.
@(private = "file")
debug_line_col :: proc(d: ^Debug_Info, span: Span) -> (line, column: int) {
	line, column = line_col(&d.c.sources[span.file], span.lo)
	return line, column > int(max(u16)) ? 0 : column
}

@(private = "file")
debug_location :: proc(d: ^Debug_Info, scope: int, span: Span) -> int {
	line, column := debug_line_col(d, span)
	key := [3]int{scope, line, column}
	if id, found := d.locations[key]; found {
		return id
	}
	id := debug_node(d, "!DILocation(line: %d, column: %d, scope: !%d)", line, column, scope)
	d.locations[key] = id
	return id
}

// The name a type goes by in the debug info. cdb resolves a by-name reference to one
// definition, so same-named types, from two packages or two bodies, would show each
// other's layout: a name already taken is followed by the type's own node.
@(private = "file")
debug_type_name :: proc(d: ^Debug_Info, id: int, type: Type_Id) -> string {
	name := llvm_escape(type_name(d.c, type))
	if d.names[name] {
		return fmt.aprintf("%s$%d", name, id)
	}
	d.names[name] = true
	return name
}

// A type as a debugger shows it, laid out as the program stores it. A type
// with no closer description is a named block of its size.
@(private = "file")
debug_type :: proc(d: ^Debug_Info, type: Type_Id) -> int {
	c := d.c
	if id, found := d.types[type]; found {
		// Only a record may close a cycle: LLVM follows any other type to its end, so
		// where `P :: distinct ^P` reaches itself it is a name for nothing.
		if slice.contains(d.chain[:], type) {
			return debug_node(d, `!DIDerivedType(tag: DW_TAG_typedef, name: "%s", baseType: null)`, llvm_escape(type_name(c, type)))
		}
		return id
	}
	outer := d.chain
	defer d.chain = outer
	d.chain = {}
	#partial switch type_of(c, type).kind {
	case .Pointer, .C_Pointer, .Distinct, .Array:
		append(&d.chain, ..outer[:])
		append(&d.chain, type)
	}
	id := d.count
	d.count += 1
	d.types[type] = id
	info := type_of(c, type)
	name := debug_type_name(d, id, type)
	size := type_size(c, type) * 8
	// CodeView clamps wide enumerators; expose their exact stored bits.
	if (info.kind == .Int || info.kind == .Enum) && size == 128 {
		members: strings.Builder
		debug_member(d, &members, "low", TYPE_U64, 0)
		debug_member(d, &members, "high", TYPE_U64, 8)
		debug_composite(d, id, name, size, strings.to_string(members))
		return id
	}
	#partial switch info.kind {
	case .Bool:
		debug_node_at(d, id, `!DIBasicType(name: "%s", size: 8, encoding: DW_ATE_boolean)`, name)
	case .Int:
		encoding := info.signed ? "DW_ATE_signed" : "DW_ATE_unsigned"
		debug_node_at(d, id, `!DIBasicType(name: "%s", size: %d, encoding: %s)`, name, size, encoding)
	case .Float:
		debug_node_at(d, id, `!DIBasicType(name: "%s", size: %d, encoding: DW_ATE_float)`, name, size)
	case .Rune:
		debug_node_at(d, id, `!DIBasicType(name: "%s", size: 32, encoding: DW_ATE_UTF)`, name)
	case .Typeid:
		debug_node_at(d, id, `!DIBasicType(name: "%s", size: %d, encoding: DW_ATE_unsigned)`, name, size)
	case .Pointer, .C_Pointer:
		debug_node_at(d, id, "!DIDerivedType(tag: DW_TAG_pointer_type, baseType: !%d, size: 64)", debug_type(d, info.element))
	case .Box:
		// The allocation behind it, a record that names the payload.
		block := d.count
		d.count += 1
		debug_node_at(d, id, `!DIDerivedType(tag: DW_TAG_pointer_type, name: "%s", baseType: !%d, size: 64)`, name, block)
		members: strings.Builder
		debug_member(d, &members, "value", info.element, box_payload_offset(c, info.element))
		debug_composite(d, block, fmt.aprintf("%s$block", name), box_block_size(c, info.element) * 8, strings.to_string(members))
	case .Raw_Pointer, .CString_View:
		debug_node_at(d, id, `!DIDerivedType(tag: DW_TAG_pointer_type, name: "%s", baseType: null, size: 64)`, name)
	case .Proc:
		debug_node_at(d, id, `!DIDerivedType(tag: DW_TAG_pointer_type, name: "%s", baseType: !%d, size: 64)`, name, SUBROUTINE_TYPE)
	case .Distinct:
		debug_node_at(
			d, id, `!DIDerivedType(tag: DW_TAG_typedef, name: "%s", baseType: !%d)`,
			name, debug_type(d, info.element),
		)
	case .Array, .Simd:
		debug_node_at(
			d, id, "!DICompositeType(tag: DW_TAG_array_type, baseType: !%d, size: %d, elements: !{{!DISubrange(count: %d)}})",
			debug_type(d, info.element), size, info.count,
		)
	case .Enum:
		debug_enum(d, id, type, name)
	case .Struct, .Dyn:
		debug_record(d, id, type, name)
	case .String, .String_View, .Slice, .Dynamic_Array:
		debug_sequence(d, id, type, name)
	case .Union:
		debug_union(d, id, type, name)
	case .Map:
		debug_map(d, id, type)
	case:
		debug_composite(d, id, name, size, "")
	}
	return id
}

@(private = "file")
debug_enum :: proc(d: ^Debug_Info, id: int, type: Type_Id, name: string) {
	c := d.c
	info := type_of(c, type)
	enumerators: strings.Builder
	for field, index in info.fields {
		member := symbol_of(c, field)
		fmt.sbprintf(
			&enumerators, "%s!DIEnumerator(name: \"%s\", value: %s%s)",
			index > 0 ? ", " : "", llvm_escape(identifier_text(c, member.name)),
			bi_text(c, member.const_value.integer), type_signed(c, type) ? "" : ", isUnsigned: true",
		)
	}
	debug_node_at(
		d, id, `!DICompositeType(tag: DW_TAG_enumeration_type, name: "%s", baseType: !%d, size: %d, elements: !{{%s})`,
		name, debug_type(d, info.element), type_size(c, type) * 8, strings.to_string(enumerators),
	)
}

@(private = "file")
debug_record :: proc(d: ^Debug_Info, id: int, type: Type_Id, name: string) {
	c := d.c
	info := type_of(c, type)
	name := name
	if info.kind == .Dyn {
		name = fmt.aprintf("dyn$%d", id)
		append(&d.dyns, type)
	}
	members: strings.Builder
	for field, index in info.fields {
		member := symbol_of(c, field)
		if field_is_padding(c, field) {
			continue
		}
		// A debugger's expression evaluator reads a positional field as
		// `__0`, as it does a Rust tuple's; `0` is no member name it parses.
		member_name := identifier_text(c, member.name)
		if field_is_positional(c, field) {
			member_name = fmt.aprintf("__%s", member_name)
		}
		debug_member(d, &members, member_name, member.type, type_field_offset(c, type, index))
	}
	debug_composite(d, id, name, type_size(c, type) * 8, strings.to_string(members))
}

// design.md "string type" and "Slices".
@(private = "file")
debug_sequence :: proc(d: ^Debug_Info, id: int, type: Type_Id, name: string) {
	c := d.c
	info := type_of(c, type)
	name := name
	element := info.kind == .String || info.kind == .String_View ? TYPE_U8 : info.element
	members: strings.Builder
	debug_pointer_member(d, &members, "data", debug_type(d, element), 0)
	debug_member(d, &members, "len", TYPE_INT, 8)
	if info.kind == .Dynamic_Array {
		debug_member(d, &members, "cap", TYPE_INT, 16)
	}
	// WinDbg shows a type named `string` its own way and ignores natvis for it.
	// The built-in view's name is one no declared type can take either, so a
	// local type called `string_view` cannot claim the view's natvis rule.
	switch type {
	case TYPE_STRING:
		name = "string$"
	case TYPE_STRING_VIEW:
		name = "string_view$"
	}
	debug_composite(d, id, name, type_size(c, type) * 8, strings.to_string(members))
}

@(private = "file")
debug_composite :: proc(d: ^Debug_Info, id: int, name: string, size: u64, members: string) {
	debug_node_at(
		d, id, `distinct !DICompositeType(tag: DW_TAG_structure_type, name: "%s", size: %d, elements: !{{%s})`,
		name, size, members,
	)
}

@(private = "file")
debug_member :: proc(d: ^Debug_Info, members: ^strings.Builder, name: string, type: Type_Id, offset: u64) {
	debug_member_node(d, members, name, debug_type(d, type), type_size(d.c, type) * 8, offset * 8)
}

// Sizes and offsets are in bits.
@(private = "file")
debug_member_node :: proc(d: ^Debug_Info, members: ^strings.Builder, name: string, base: int, size, offset: u64) {
	member := debug_node(
		d, `!DIDerivedType(tag: DW_TAG_member, name: "%s", baseType: !%d, size: %d, offset: %d)`,
		llvm_escape(name), base, size, offset,
	)
	fmt.sbprintf(members, "%s!%d", strings.builder_len(members^) > 0 ? ", " : "", member)
}

@(private = "file")
debug_pointer_member :: proc(d: ^Debug_Info, members: ^strings.Builder, name: string, pointee: int, offset: u64) {
	pointer := debug_node(d, "!DIDerivedType(tag: DW_TAG_pointer_type, baseType: !%d, size: 64)", pointee)
	debug_member_node(d, members, name, pointer, 64, offset * 8)
}

// compiler-architecture.md "Union layout": the payload overlaps at offset zero,
// one member per variant that carries one, and the tag, which is the variant's
// index, follows. The payload is `<name>$payload`, and `<name>$variant`
// enumerates the variants by their indexes: the tag's type, which a debugger
// shows by name, and for a niche union, which has no tag, a type the lldb
// formatters look up (editors/lldb/loke.py).
@(private = "file")
debug_union :: proc(d: ^Debug_Info, id: int, type: Type_Id, name: string) {
	c := d.c
	info := type_of(c, type)
	shape := union_layout(c, type)
	variants, enumerators: strings.Builder
	for payload, index in info.variants {
		variant := identifier_text(c, info.variant_names[index])
		if payload != TYPE_VOID {
			debug_member(d, &variants, variant, payload, 0)
		}
		fmt.sbprintf(
			&enumerators, "%s!DIEnumerator(name: \"%s\", value: %d, isUnsigned: true)",
			index > 0 ? ", " : "", llvm_escape(variant), index,
		)
	}
	payload := debug_node(
		d, `distinct !DICompositeType(tag: DW_TAG_union_type, name: "%s$payload", size: %d, elements: !{{%s})`,
		name, shape.payload_size * 8, strings.to_string(variants),
	)
	tag_type := debug_node(d, `!DIBasicType(name: "u%d", size: %d, encoding: DW_ATE_unsigned)`, shape.tag_bytes * 8, shape.tag_bytes * 8)
	tag := debug_node(
		d, `!DICompositeType(tag: DW_TAG_enumeration_type, name: "%s$variant", baseType: !%d, size: %d, elements: !{{%s})`,
		name, tag_type, shape.tag_bytes * 8, strings.to_string(enumerators),
	)
	members: strings.Builder
	debug_member_node(d, &members, "payload", payload, u64(shape.payload_size) * 8, 0)
	if shape.niche {
		append(&d.retained, tag)
	} else {
		debug_member_node(d, &members, "tag", tag, u64(shape.tag_bytes) * 8, u64(shape.payload_size) * 8)
	}
	debug_composite(d, id, name, shape.size * 8, strings.to_string(members))
}

// Natvis reads `{expr}` in display text, so these rules are plain text, and the
// map's a template filled by replacement; `debug_dyn_natvis` doubles its braces.
@(private = "file")
NATVIS_HEADER :: `<?xml version="1.0" encoding="utf-8"?>
<AutoVisualizer xmlns="http://schemas.microsoft.com/vstudio/debugger/natvis/2010">
  <Type Name="string$">
    <DisplayString>{(char*)data,[len]s8}</DisplayString>
  </Type>
  <Type Name="string_view$">
    <DisplayString>{(char*)data,[len]s8}</DisplayString>
  </Type>
`

@(private = "file")
NATVIS_MAP :: `  <Type Name="@MAP@">
    <DisplayString>{{ len={len} }}</DisplayString>
    <Expand>
      <Item Name="[len]">len</Item>
      <Item Name="[allocator]">allocator</Item>
      <CustomListItems Condition="table != 0">
        <Variable Name="slot" InitialValue="0"/>
        <Loop Condition="slot &lt; table->slot_count">
          <If Condition="((unsigned char*)(table + 1))[slot] == 2">
            <Item Name="[{*(@MAP@$key*)((char*)table + table->keys_offset + slot * @KEY_SIZE@)}]">*(@MAP@$value*)((char*)table + table->values_offset + slot * @VALUE_SIZE@)</Item>
          </If>
          <Exec>slot++</Exec>
        </Loop>
      </CustomListItems>
    </Expand>
  </Type>
`

// A typedef natvis can cast to: `[]u8` or `map[string]int` is no C++ name.
@(private = "file")
debug_natvis_type :: proc(d: ^Debug_Info, name: string, type: Type_Id) {
	append(&d.retained, debug_node(d, `!DIDerivedType(tag: DW_TAG_typedef, name: "%s", baseType: !%d)`, name, debug_type(d, type)))
}

// A map's header, named `map$<n>` for natvis to match, and a rule listing
// its occupied slots. The table is `loke_rt_map_table_v1` in
// runtime/loke_rt.h: a header, then control bytes right after it, then keys and
// values at offsets the header stores.
@(private = "file")
debug_map :: proc(d: ^Debug_Info, id: int, type: Type_Id) {
	c := d.c
	info := type_of(c, type)
	if d.map_table == 0 {
		d.map_table = d.count
		d.count += 1
		header: strings.Builder
		for field, index in ([]string{"slot_count", "tombstones"}) {
			debug_member(d, &header, field, TYPE_INT, u64(index) * 8)
		}
		for field, index in ([]string{"seed", "keys_offset", "values_offset", "block_size", "block_align"}) {
			debug_member(d, &header, field, TYPE_U64, u64(index + 2) * 8)
		}
		// No declared type can take the name from the natvis rules, which cast to it.
		debug_composite(d, d.map_table, "map$table", 7 * 64, strings.to_string(header))
	}
	name := fmt.aprintf("map$%d", id)
	members: strings.Builder
	debug_pointer_member(d, &members, "table", d.map_table, 0)
	debug_member(d, &members, "len", TYPE_INT, 8)
	debug_member(d, &members, "cap", TYPE_INT, 16)
	debug_member(d, &members, "allocator", TYPE_ALLOCATOR, 24)
	debug_composite(d, id, name, type_size(c, type) * 8, strings.to_string(members))

	debug_natvis_type(d, fmt.aprintf("%s$key", name), info.key)
	debug_natvis_type(d, fmt.aprintf("%s$value", name), info.element)
	rule, _ := strings.replace_all(NATVIS_MAP, "@MAP@", name)
	rule, _ = strings.replace_all(rule, "@KEY_SIZE@", fmt.aprint(type_size(c, info.key)))
	rule, _ = strings.replace_all(rule, "@VALUE_SIZE@", fmt.aprint(type_size(c, info.element)))
	strings.write_string(&d.natvis, rule)
}

// design.md "Borrowed dynamic interface values": a witness table's global, as
// `witness$<n>` for natvis to compare a view's `witness` with, and the type its
// views point at, as `witness$<n>$type`.
@(private = "file")
debug_witness :: proc(d: ^Debug_Info, index: int) -> int {
	witness, number := d.c.witness_order[index], len(d.witnesses)
	append(&d.witnesses, index)
	debug_natvis_type(d, fmt.aprintf("witness$%d$type", number), witness.concrete)
	variable := debug_node(
		d, `distinct !DIGlobalVariable(name: "witness$%d", scope: !%d, type: !%d, isLocal: true, isDefinition: true)`,
		number, UNIT, debug_type(d, TYPE_RAWPTR),
	)
	return debug_global(d, variable)
}

// The attachment of a global's definition, which the compile unit lists.
@(private = "file")
debug_global :: proc(d: ^Debug_Info, variable: int) -> int {
	expression := debug_node(d, "!DIGlobalVariableExpression(var: !%d, expr: !DIExpression())", variable)
	append(&d.globals, expression)
	return expression
}

// A `dyn` view shows the value its witness table's type says `data` points at,
// for each table that has a variable to compare with (`debug_mark_witness`).
@(private = "file")
debug_dyn_natvis :: proc(d: ^Debug_Info) {
	for type in d.dyns {
		info := type_of(d.c, type)
		shown, expanded: strings.Builder
		for index, number in d.witnesses {
			witness := d.c.witness_order[index]
			if witness.interface_symbol != info.dyn_interface || !generic_args_equal(d.c, witness.args, info.dyn_args) {
				continue
			}
			fmt.sbprintfln(&shown, `    <DisplayString Condition="witness == &amp;witness$%d">{{*(witness$%d$type*)data}}</DisplayString>`, number, number)
			fmt.sbprintfln(&expanded, `      <ExpandedItem Condition="witness == &amp;witness$%d">*(witness$%d$type*)data</ExpandedItem>`, number, number)
		}
		fmt.sbprintf(
			&d.natvis,
			"  <Type Name=\"dyn$%d\">\n    <DisplayString Condition=\"data == 0\">nil</DisplayString>\n%s    <DisplayString>{{{{ data={{data}} }}}}</DisplayString>\n    <Expand>\n%s    </Expand>\n  </Type>\n",
			d.types[type], strings.to_string(shown), strings.to_string(expanded),
		)
	}
}

// The name a debugger shows for a procedure or file-scope variable, with
// `llvm_safe` undone: `@loke.p.core$3afmt.print` is `core:fmt.print`.
@(private = "file")
debug_symbol_name :: proc(llvm_name: string) -> string {
	name := strings.trim_prefix(llvm_name, "@")
	name = strings.trim_prefix(strings.trim_prefix(name, "loke.p."), "loke.g.")
	out := make([dynamic]u8, 0, len(name))
	for i := 0; i < len(name); i += 1 {
		if name[i] == '$' && i + 2 < len(name) {
			if value, ok := strconv.parse_uint(name[i + 1:i + 3], 16); ok {
				append(&out, u8(value))
				i += 2
				continue
			}
		}
		append(&out, name[i])
	}
	return string(out[:])
}
