// LLVM type representation and foreign procedure ABI lowering.
//
// Part of the textual LLVM backend; see compiler-architecture.md.
package lokec

import "core:fmt"
import "core:strings"

// Preserve an external symbol byte-for-byte; LLVM quotes names with punctuation,
// and drops one leading byte 1, so a name that starts with one is given another.
// One that starts `loke.` is quoted too, to read apart from a generated name
// (`llvm_linkage`).
@(private)
llvm_external_name :: proc(name: string) -> string {
	plain := llvm_plain_name(name) && !(name[0] >= '0' && name[0] <= '9') && !strings.has_prefix(name, "loke.")
	return plain ? fmt.aprintf("@%s", name) : fmt.aprintf("@\"%s%s\"", name[0] == 1 ? "\\01" : "", llvm_escape(name))
}

// Emit each foreign symbol once, under the name the naming pass gave it, unless
// this module already declares the name or defines it: the binding then refers
// to that one. Each is registered, so an intrinsic declared later on first use
// is not declared again, and must agree with the binding (`register_declaration`).
@(private)
emit_foreign_declarations :: proc(e: ^Emitter) {
	for symbol_id, name in e.names {
		if sym := symbol_of(e.c, symbol_id);
		   sym != nil && !sym.is_foreign && (sym.kind == .Proc || sym.kind == .Var) {
			e.defined[name] = sym.exported ? {declared_signature(e, sym), symbol_id} : {}
		}
	}
	// What the compiler defines after this point.
	e.defined["@loke_rt_v1_program_tls_cleanup"] = {}
	e.defined["@loke_rt_v1_program_tls_init"] = {}
	e.defined["@loke_rt_v1_sink_write"] = {}
	if any_provider_selected(e.c) {
		e.defined["@loke_rt_v1_program_init"] = {}
	}
	if e.c.build_mode != .Obj {
		e.defined[entry_llvm_name(e)] = {}
	}
	for id in e.foreign_symbols {
		sym := symbol_of(e.c, id)
		name := e.names[id]
		if name in e.defined {
			continue
		}
		if register_declaration(e, name, declared_signature(e, sym), id) {
			emit_foreign_declare(e, sym, name)
		}
	}
}

// What a foreign binding or an export lowers to, as a `Declaration` holds it.
@(private = "file")
declared_signature :: proc(e: ^Emitter, sym: ^Symbol) -> string {
	if sym.kind == .Proc {
		return foreign_function_type(e, type_of(e.c, sym.proc_type))
	}
	return fmt.aprintf("global %s", llvm_stored_type(e, sym.type))
}

@(private = "file")
emit_foreign_declare :: proc(e: ^Emitter, sym: ^Symbol, name: string) {
	if sym.kind != .Proc {
		fmt.sbprintfln(&e.b, "%s = external global %s", name, llvm_stored_type(e, sym.type))
		return
	}
	ret, params, _, _ := foreign_parameters(e, type_of(e.c, sym.proc_type), sym.result, sym.params, named = false)
	fmt.sbprintfln(&e.b, "declare %s %s(%s)", ret, name, strings.join(params, ", "))
}

// ------------------------------------------------------------ LLVM types --

// One named definition per record. LLVM reads a by-value member's name ahead of
// its definition, so the order is the type table's.
@(private)
emit_struct_definitions :: proc(e: ^Emitter) {
	for index in 0 ..< len(e.c.types) {
		define_struct(e, Type_Id(index))
	}
	fmt.sbprintln(&e.b, "")
}

@(private = "file")
define_struct :: proc(e: ^Emitter, type: Type_Id) {
	info := type_of(e.c, type)
	// A labelled record is spelled by its unlabelled counterpart's definition.
	if info == nil || record_abi_type(e.c, type) != type {
		return
	}
	// A generic record's own shell is a placeholder for its instances and has no
	// layout of its own.
	if sym := symbol_of(e.c, info.symbol); sym != nil && sym.generic {
		return
	}
	#partial switch info.kind {
	case .Union:
		if type_is_supported(e.c, type) {
			fmt.sbprintfln(&e.b, "%s = type %s", struct_name(e, type), union_storage_definition(e, type))
		}
		return
	case .Slice:
		// Only the read-only variant is defined; `[]mut T` shares its name.
		if !type_is_supported(e.c, type) || carrier_abi_type(e.c, type) != type {
			return
		}
	case .Dyn:
		// The same for a dyn view: one struct per interface application, named by
		// the read-only variant, whatever capabilities the program spells.
		if carrier_abi_type(e.c, type) != type {
			return
		}
	case .Struct:
	case:
		return
	}
	fmt.sbprintfln(&e.b, "%s = type %s", struct_name(e, type), struct_body(e, type, info))
}

// A `@(packed)`/`@(align=N)` record is spelled so LLVM's layout matches the
// checker's; GEP indices equal field indices in every form.
@(private = "file")
struct_body :: proc(e: ^Emitter, type: Type_Id, info: ^Type_Info) -> string {
	byte_members := record_uses_byte_members(e, type, info)
	angled := info.packed && !byte_members
	b := strings.builder_make()
	strings.write_string(&b, angled ? "<{" : "{")
	for field, index in info.fields {
		symbol := symbol_of(e.c, field)
		if index > 0 {
			strings.write_string(&b, ",")
		}
		if byte_members {
			fmt.sbprintf(&b, " [%d x i8]", type_size(e.c, symbol.type))
		} else {
			fmt.sbprintf(&b, " %s", llvm_stored_type(e, symbol.type))
		}
	}
	// The zero-length tail raises alignment.
	if info.align > info.natural_align {
		if len(info.fields) > 0 {
			strings.write_string(&b, ",")
		}
		fmt.sbprintf(&b, " [0 x i%d]", info.align * 8)
	}
	strings.write_string(&b, angled ? " }>" : " }")
	return strings.to_string(b)
}

// Whether this record is the combined `@(packed, align=N)` body, whose LLVM
// members are byte arrays that keep packed offsets. It computes the layout, so
// the record's cached alignment and size may be read after it.
@(private)
record_uses_byte_members :: proc(e: ^Emitter, type: Type_Id, info: ^Type_Info) -> bool {
	type_size(e.c, type)
	return info.packed && info.align > info.natural_align
}

@(private)
struct_name :: proc(e: ^Emitter, raw: Type_Id) -> string {
	// Both capabilities of a carrier share one backend type, so `[]mut T` and
	// `dyn mut I` weakening is the no-op the design says it is, and so do a
	// labelled record and its unlabelled counterpart.
	type := record_abi_type(e.c, carrier_abi_type(e.c, raw))
	if name, ok := e.struct_names[type]; ok {
		return name
	}
	info := type_of(e.c, type)
	// An instantiation or a compiler-made type has its own backend spelling; a
	// written name may still mention punctuation LLVM would need quoting for.
	text := type_spelling(e, type)
	if text == "" && info != nil && info.name != INVALID_IDENTIFIER {
		text = llvm_safe(identifier_text(e.c, info.name))
	}
	prefix := info != nil && info.kind == .Union ? "union" : "struct"
	name := fmt.aprintf("%%%s.%s.%d", prefix, text == "" ? "anon" : text, int(type))
	e.struct_names[type] = name
	return name
}

// The LLVM type storage holds a value of `type` as: a struct member, an array
// element, a vector lane, or a global. It is `llvm_type` except for `bool`.
llvm_stored_type :: proc(e: ^Emitter, type: Type_Id) -> string {
	return stored_llvm(llvm_type(e, type))
}

// The first-class LLVM type of a value of `type`.
llvm_type :: proc(e: ^Emitter, type: Type_Id) -> string {
	// Nothing untyped should reach the backend, but taking its default type here
	// keeps a leak from silently becoming a zero of the wrong width.
	under := type_underlying(e.c, default_type(e.c, type))
	info := type_of(e.c, under)
	if info == nil {
		return "i64"
	}
	// Exhaustive on purpose: `i64` is a plausible-looking wrong width, so a new
	// `Type_Kind` has to choose a spelling here rather than inherit one.
	switch info.kind {
	case .Void:
		return "void"
	case .Bool:
		// As a value; storage holds a byte (`stored_llvm`).
		return "i1"
	case .Int, .Enum, .Allocator_Error:
		return fmt.aprintf("i%d", type_bits(e.c, under))
	case .Typeid, .Type:
		// design.md: an ordinary runtime scalar holding one concrete type's unique
		// identifier; zero is nil. A compile-time `type` borrows the spelling,
		// reaching the backend only as the `type` member of a `meta.Field`
		// descriptor, whose values are folded before anything is emitted.
		return "i64"
	case .Rune:
		return "i32"
	case .Float:
		switch info.bits {
		case 16:
			return "half"
		case 32:
			return "float"
		}
		return "double"
	case .Pointer, .C_Pointer, .Raw_Pointer, .Proc, .Allocator, .CString_View, .Box:
		return "ptr"
	case .String:
		return STRING_TYPE
	case .String_View:
		return STRING_VIEW_TYPE
	case .Dynamic_Array, .Map:
		// Both headers are the same four words, so they share one backend type
		// exactly as the two slice capabilities do.
		return CONTAINER_TYPE
	case .Array:
		return fmt.aprintf("[%d x %s]", info.count, llvm_stored_type(e, info.element))
	case .Simd:
		// design.md "SIMD vectors": `Simd(T, N)` lowers to LLVM's own `<N x T>`,
		// which is where the lane-wise operators and the vector alignment rule
		// both come from.
		return fmt.aprintf("<%d x %s>", info.count, llvm_stored_type(e, info.element))
	case .Struct, .Union, .Dyn, .Slice:
		// A two-word erased view or slice is an ordinary aggregate to the backend.
		return struct_name(e, under)
	case .Invalid, .Distinct, .Interface,
	     .Untyped_Int, .Untyped_Float, .Untyped_Bool, .Untyped_Rune, .Untyped_Nil,
	     .Untyped_String:
		// `type_underlying` has already resolved a `distinct` and `default_type`
		// every untyped constant, so arriving here means a compile-time-only type
		// escaped the checker. Say which one instead of picking a width for it.
		backend_fail(e, fmt.aprintf("`%s` has no backend representation", type_name(e.c, type)))
	}
	return "i64"
}

// Overloaded intrinsics are mangled by bit width, so `double` is `f64`.
intrinsic_type_suffix :: proc(llvm: string) -> string {
	switch llvm {
	case "half":   return "f16"
	case "float":  return "f32"
	case "double": return "f64"
	}
	return llvm
}

// The suffix of an intrinsic overloaded on `type`: a vector's is its lane
// count before its lane's.
intrinsic_suffix_of :: proc(e: ^Emitter, type: Type_Id) -> string {
	if info := underlying_info(e.c, type); info != nil && info.kind == .Simd {
		return fmt.aprintf("v%d%s", info.count, intrinsic_type_suffix(llvm_stored_type(e, info.element)))
	}
	return intrinsic_type_suffix(llvm_type(e, type))
}

// ----------------------------------------------------------- foreign calls --

// How a foreign signature's result and each of its arguments cross under the
// target's C classification (`abi_classify`), assigned in the order the call
// passes them: the hidden `sret` pointer, then each argument, those past the
// fixed parameters of a C variadic call (`extra`) last.
@(private)
Foreign_Abi :: struct {
	result: Abi_Arg,
	params: []Abi_Arg,
}

@(private)
foreign_abi :: proc(e: ^Emitter, info: ^Type_Info, result: Type_Id, parameters: []Type_Id, extra: []Type_Id = nil) -> Foreign_Abi {
	regs := abi_registers()
	out := Foreign_Abi{params = make([]Abi_Arg, len(parameters) + len(extra))}
	if result != INVALID_TYPE && !info.result_inout {
		out.result = abi_classify(e.c, result)
		if through_sret(out.result) {
			abi_take_pointer(&regs)
		}
	}
	for parameter, index in parameters {
		if foreign_param_is_pointer(info.param_modes, info.param_by_ptr, index) {
			abi_take_pointer(&regs)
		} else {
			out.params[index] = abi_classify(e.c, parameter, &regs)
		}
	}
	for type, index in extra {
		out.params[len(parameters) + index] = abi_classify(e.c, type, &regs)
	}
	return out
}

// Whether a result classified so is written through a hidden `sret` pointer.
@(private = "file")
through_sret :: proc(arg: Abi_Arg) -> bool {
	return arg.pass == .Indirect || arg.pass == .Memory
}

// The LLVM type an aggregate crossing in registers is read as: one piece, or
// a pair, which LLVM passes in the two registers its members take.
@(private = "file")
coerce_type :: proc(arg: Abi_Arg) -> string {
	piece :: proc(piece: Abi_Piece) -> string {
		if !piece.sse {
			return fmt.aprintf("i%d", int(piece.bytes) * 8)
		}
		switch piece.floats {
		case 0: return "double"
		case 1: return "float"
		}
		return "<2 x float>"
	}
	if arg.count == 1 {
		return piece(arg.pieces[0])
	}
	return strings.concatenate({"{ ", piece(arg.pieces[0]), ", ", piece(arg.pieces[1]), " }"})
}

// The size and alignment LLVM gives `coerce_type`. A pair's first piece is a
// whole eightbyte, so the pair takes sixteen bytes.
@(private = "file")
coerce_layout :: proc(arg: Abi_Arg) -> (size: u64, align: u64) {
	if arg.count == 2 {
		return 16, 8
	}
	piece := arg.pieces[0]
	if piece.sse {
		return piece.floats == 1 ? 4 : 8, piece.floats == 1 ? 4 : 8
	}
	size = 1
	for size < u64(piece.bytes) {
		size *= 2
	}
	return size, size
}

// A `Memory` argument's copy: aligned as its type, to at least eight bytes.
@(private = "file")
memory_align :: proc(e: ^Emitter, type: Type_Id) -> u64 {
	return max(8, type_align(e.c, type))
}

// The `define` signature of a foreign-convention procedure's body under the
// target's C classification, which no caller may inline (`emit_entry_guard`).
// A result that crosses in memory becomes a hidden leading `sret` pointer and a
// `void` return; `e.abi_sret` records it, and `e.abi` the classification the
// body's parameters and return follow.
@(private)
emit_foreign_signature :: proc(e: ^Emitter, symbol: ^Symbol, llvm_name: string) {
	ret: string
	params: []string
	ret, params, e.abi_sret, e.abi = foreign_signature(e, symbol)
	fmt.sbprintf(&e.b, "define %s%s %s(%s) noinline", llvm_linkage(llvm_name), ret, llvm_name, strings.join(params, ", "))
	// design.md "@(cold)": the body is `noinline` already.
	if cold_attributes(symbol) != "" {
		fmt.sbprint(&e.b, " cold")
	}
	fmt.sbprintln(&e.b, header_end(e))
}

// The hidden result pointer with its attributes, as a declaration, a definition
// (with its name after it), or a call (with the operand) spells it.
@(private = "file")
sret_parameter :: proc(e: ^Emitter, result: Type_Id) -> string {
	return fmt.aprintf("ptr sret(%s) align %d", llvm_type(e, result), type_align(e.c, result))
}

// The return type and the parameters, each with its attributes and name, as
// a `define` writes them and a call that forwards them writes them again, the
// name of the hidden `sret` pointer among them, or "", and the classification.
@(private = "file")
foreign_signature :: proc(e: ^Emitter, symbol: ^Symbol) -> (ret: string, params: []string, sret: string, abi: Foreign_Abi) {
	return foreign_parameters(e, type_of(e.c, symbol.proc_type), symbol.result, symbol.params, named = true)
}

// The return type and the parameters of a foreign signature, the hidden `sret`
// pointer first when the result takes one, and a C variadic's `...` last. A
// `declare` spells them with their attributes; `named` adds the names a
// `define` gives the parameters, and the `sret` pointer's is returned. Without
// `attributes`, they are the bare types a function type names. `abi` is the
// classification they follow.
@(private = "file")
foreign_parameters :: proc(
	e: ^Emitter, info: ^Type_Info, result: Type_Id, parameters: []Type_Id, named: bool, attributes := true,
) -> (ret: string, params: []string, sret: string, abi: Foreign_Abi) {
	out := make([dynamic]string, 0, len(parameters) + 2)
	abi = foreign_abi(e, info, result, parameters)
	indirect: bool
	ret, indirect = foreign_result_llvm(e, result, info, abi.result)
	if !attributes {
		ret = bare_result(ret)
	}
	if indirect {
		pointer := attributes ? sret_parameter(e, result) : "ptr"
		if named {
			sret = "%arg.sret"
			pointer = fmt.aprintf("%s %s", pointer, sret)
		}
		append(&out, pointer)
	}
	for parameter, index in parameters {
		spelled := foreign_param_llvm(e, info, parameter, index, abi.params[index], attributes)
		append(&out, named ? fmt.aprintf("%s %%arg%d", spelled, index) : spelled)
	}
	if info.c_vararg {
		append(&out, "...")
	}
	return ret, out[:], sret, abi
}

// design.md "Floating-point operators": MXCSR's control bits, the rounding
// mode, flush-to-zero, denormals-are-zero, and the exception masks, and their
// value in Loke's environment, which is also the Windows x64 default. The six
// bits below are the exception flags, which the environment leaves free.
@(private = "file")
MXCSR_CONTROL :: 0xffc0
@(private = "file")
MXCSR_LOKE :: 0x1f80
@(private = "file")
MXCSR_FLAGS :: 0x3f

@(private)
emit_foreign_entry_guard :: proc(e: ^Emitter, symbol: ^Symbol, llvm_name, body: string) {
	ret, params, _, _ := foreign_signature(e, symbol)
	emit_entry_guard(e, llvm_name, ret, params, body, cold_attributes(symbol))
}

// The externally callable half of a function foreign code enters, a Loke
// procedure with a foreign calling convention or a generated entry such as
// `loke_rt_v1_program_init`, under its own name: foreign code may enter it on
// a thread the runtime did not start, so it attaches the thread, and in any
// environment, so it sets Loke's when the caller's differs, calls `body`
// with the same arguments, and restores the caller's control bits on return,
// keeping the flags raised meanwhile. `body` is `noinline`, so none of its
// arithmetic can be moved into this function and run before the switch; this
// one does no floating-point arithmetic of its own. `attributes` follow its
// signature.
@(private)
emit_entry_guard :: proc(e: ^Emitter, llvm_name, ret: string, params: []string, body: string, attributes := "") {
	// Calls `body`, binding what it returns to `result`, and gives the `ret` that
	// returns the same. A `ret` names the type without the return attribute a
	// `define` carries.
	call_body :: proc(e: ^Emitter, ret, body, arguments, result: string) -> (ret_line: string) {
		if ret == "void" {
			fmt.sbprintfln(&e.b, "  call void %s(%s)", body, arguments)
			return "  ret void"
		}
		fmt.sbprintfln(&e.b, "  %s = call %s %s(%s)", result, ret, body, arguments)
		return fmt.aprintf("  ret %s %s", bare_result(ret), result)
	}

	arguments := strings.join(params, ", ")
	open_function(e, "define %s%s %s(%s)%s", llvm_linkage(llvm_name), ret, llvm_name, arguments, attributes)
	// design.md "Values that outlive every scope": a thread the runtime did not
	// start attaches the first time it enters; attaching again does nothing.
	fmt.sbprintln(&e.b, "  call void @loke_rt_v1_thread_attach()")
	fmt.sbprintln(&e.b, "  %mxcsr = alloca i32, align 4")
	fmt.sbprintln(&e.b, "  call void @llvm.x86.sse.stmxcsr(ptr %mxcsr)")
	fmt.sbprintln(&e.b, "  %mxcsr.caller = load i32, ptr %mxcsr, align 4")
	fmt.sbprintfln(&e.b, "  %%mxcsr.control = and i32 %%mxcsr.caller, %d", MXCSR_CONTROL)
	fmt.sbprintfln(&e.b, "  %%mxcsr.ours = icmp eq i32 %%mxcsr.control, %d", MXCSR_LOKE)
	fmt.sbprintln(&e.b, "  br i1 %mxcsr.ours, label %same, label %switched")

	fmt.sbprintln(&e.b, "same:")
	fmt.sbprintln(&e.b, call_body(e, ret, body, arguments, "%result"))

	fmt.sbprintln(&e.b, "switched:")
	fmt.sbprintfln(&e.b, "  %%mxcsr.held = and i32 %%mxcsr.caller, %d", MXCSR_FLAGS)
	fmt.sbprintfln(&e.b, "  %%mxcsr.loke = or i32 %%mxcsr.held, %d", MXCSR_LOKE)
	fmt.sbprintln(&e.b, "  store i32 %mxcsr.loke, ptr %mxcsr, align 4")
	fmt.sbprintln(&e.b, "  call void @llvm.x86.sse.ldmxcsr(ptr %mxcsr)")
	ret_line := call_body(e, ret, body, arguments, "%switched.result")
	fmt.sbprintln(&e.b, "  call void @llvm.x86.sse.stmxcsr(ptr %mxcsr)")
	fmt.sbprintln(&e.b, "  %mxcsr.after = load i32, ptr %mxcsr, align 4")
	fmt.sbprintfln(&e.b, "  %%mxcsr.raised = and i32 %%mxcsr.after, %d", MXCSR_FLAGS)
	fmt.sbprintln(&e.b, "  %mxcsr.back = or i32 %mxcsr.control, %mxcsr.raised")
	fmt.sbprintln(&e.b, "  store i32 %mxcsr.back, ptr %mxcsr, align 4")
	fmt.sbprintln(&e.b, "  call void @llvm.x86.sse.ldmxcsr(ptr %mxcsr)")
	fmt.sbprintln(&e.b, ret_line)
	fmt.sbprintln(&e.b, "}")
	fmt.sbprintln(&e.b, "")
}

// design.md "Floating-point operators": with `-debug`, a call into foreign code
// that returns with Loke's environment changed panics, naming the callee, after
// putting the environment back so the report and the unwind run in it. A
// procedure Loke defines guards its own entry, so a call to one is not checked.
@(private = "file")
emit_foreign_environment_check :: proc(e: ^Emitter, symbol: ^Symbol) {
	if !e.c.debug || (symbol != nil && !symbol.is_foreign) {
		return
	}
	slot := alloca(e, "i32")
	fmt.sbprintfln(&e.b, "  call void @llvm.x86.sse.stmxcsr(ptr %s)", slot)
	value := emit_value(e, "load i32, ptr %s, align 4", slot)
	control := emit_value(e, "and i32 %s, %d", value, MXCSR_CONTROL)
	kept := emit_value(e, "icmp eq i32 %s, %d", control, MXCSR_LOKE)
	changed, after := new_label(e, "fenv.changed"), new_label(e, "fenv.kept")
	branch_if(e, kept, after, changed)
	place_label(e, changed)
	flags := emit_value(e, "and i32 %s, %d", value, MXCSR_FLAGS)
	restored := emit_value(e, "or i32 %s, %d", flags, MXCSR_LOKE)
	fmt.sbprintfln(&e.b, "  store i32 %s, ptr %s, align 4", restored, slot)
	fmt.sbprintfln(&e.b, "  call void @llvm.x86.sse.ldmxcsr(ptr %s)", slot)
	call := "a foreign call through a procedure value"
	if symbol != nil {
		call = fmt.aprintf("the foreign call to `%s`", identifier_text(e.c, symbol.name))
	}
	emit_panic(e, fmt.aprintf("%s returned with the floating-point environment changed", call))
	place_label(e, after)
}

// A foreign procedure's LLVM return type, with its attribute, or `void` and
// `indirect` for a result through an `sret` pointer the signature adds.
@(private = "file")
foreign_result_llvm :: proc(e: ^Emitter, result: Type_Id, info: ^Type_Info, arg: Abi_Arg) -> (ret: string, indirect: bool) {
	if result == INVALID_TYPE {
		return "void", false
	}
	if info != nil && info.result_inout {
		return "ptr", false
	}
	switch arg.pass {
	case .Indirect, .Memory:
		return "void", true
	case .Coerce:
		return coerce_type(arg), false
	case .Bool_I1:
		return "zeroext i1", false
	case .Direct:
		if arg.extend != "" {
			return fmt.aprintf("%s %s", arg.extend, llvm_type(e, result)), false
		}
		return llvm_type(e, result), false
	}
	unreachable()
}

// A return type without the attribute `foreign_result_llvm` may give it, as a
// `ret` or a function type names it.
@(private = "file")
bare_result :: proc(ret: string) -> string {
	for attribute in ([]string{"zeroext ", "signext "}) {
		if strings.has_prefix(ret, attribute) {
			return ret[len(attribute):]
		}
	}
	return ret
}

@(private = "file")
foreign_param_llvm :: proc(e: ^Emitter, info: ^Type_Info, parameter: Type_Id, index: int, arg: Abi_Arg, attributes: bool) -> string {
	// design.md: a `self: ^` receiver, `inout T`, and `@(by_ptr) T` cross as a pointer.
	if foreign_param_is_pointer(info.param_modes, info.param_by_ptr, index) {
		return "ptr"
	}
	switch arg.pass {
	case .Bool_I1:
		// A parameter attribute follows the type, unlike the return attribute.
		return attributes ? "i1 zeroext" : "i1"
	case .Coerce:
		return coerce_type(arg)
	case .Indirect:
		return "ptr"
	case .Memory:
		return attributes ? memory_parameter(e, parameter) : "ptr"
	case .Direct:
		if attributes && arg.extend != "" {
			return fmt.aprintf("%s %s", llvm_type(e, parameter), arg.extend)
		}
		return llvm_type(e, parameter)
	}
	unreachable()
}

// A `Memory` argument as a declaration, a definition (with its name after it),
// or a call (with the operand) spells it.
@(private = "file")
memory_parameter :: proc(e: ^Emitter, type: Type_Id) -> string {
	return fmt.aprintf("ptr byval(%s) align %d", llvm_type(e, type), memory_align(e, type))
}

// Materializes a foreign value parameter's addressable storage from its incoming
// register, and returns the slot the body binds to. An aggregate in registers is
// stored byte-exact as the type it crossed as; one in memory is already a
// pointer to storage the immutable value parameter uses directly.
@(private)
emit_foreign_param_slot :: proc(e: ^Emitter, parameter: Type_Id, index: int) -> string {
	arg := fmt.aprintf("%%arg%d", index)
	abi := e.abi.params[index]
	switch abi.pass {
	case .Indirect, .Memory:
		return arg
	case .Coerce:
		slot, align := coerce_slot(e, parameter, abi, fmt.aprintf("%%p%d.%d", index, next_id(e)))
		fmt.sbprintfln(&e.b, "  store %s %s, ptr %s, align %d", coerce_type(abi), arg, slot, align)
		return slot
	case .Bool_I1, .Direct:
	}
	slot := fmt.aprintf("%%p%d.%d", index, next_id(e))
	alloca_named(e, slot, llvm_type(e, parameter))
	store(e, parameter, arg, slot)
	return slot
}

// The classified `ret` of a foreign-convention procedure: an aggregate in
// registers is read back byte-exact as the type it crosses as, one in memory
// has already been written through `sret`.
@(private)
emit_foreign_return :: proc(e: ^Emitter) {
	if e.result_type == INVALID_TYPE {
		fmt.sbprintln(&e.b, "  ret void")
		return
	}
	result := e.result_type
	slot := e.result_slot
	if e.result_inout {
		v := load(e, "ptr", slot)
		fmt.sbprintfln(&e.b, "  ret ptr %s", v)
		return
	}
	abi := e.abi.result
	switch abi.pass {
	case .Indirect, .Memory:
		fmt.sbprintln(&e.b, "  ret void")
	case .Coerce:
		coerced := coerce_type(abi)
		v: string
		// The result slot is the result's own type.
		if size, _ := coerce_layout(abi); size <= type_size(e.c, result) {
			v = emit_value(e, "load %s, ptr %s, align %d", coerced, slot, type_align(e.c, result))
		} else {
			v = coerce_reinterpret(e, result, abi, load_place(e, result, slot), to_coerced = true)
		}
		fmt.sbprintfln(&e.b, "  ret %s %s", coerced, v)
	case .Bool_I1, .Direct:
		v := load_place(e, result, slot)
		fmt.sbprintfln(&e.b, "  ret %s %s", llvm_type(e, result), v)
	}
}

// Storage for an aggregate crossing in registers, under `slot`, and the
// alignment it is accessed at: its own type, unless the type it crosses as is
// larger, which then gives the storage, so a whole store or load of either
// stays inside it.
@(private = "file")
coerce_slot :: proc(e: ^Emitter, type: Type_Id, arg: Abi_Arg, slot: string) -> (string, u64) {
	size, coerced_align := coerce_layout(arg)
	align := type_align(e.c, type)
	if size <= type_size(e.c, type) {
		alloca_named(e, slot, llvm_type(e, type))
		return slot, align
	}
	align = max(align, coerced_align)
	alloca_named(e, slot, fmt.aprintf("%s, align %d", coerce_type(arg), align))
	return slot, align
}

// An aggregate read back byte-exact as the type it crosses in registers as, or
// that read back as the aggregate, through a slot of its own.
@(private = "file")
coerce_reinterpret :: proc(e: ^Emitter, type: Type_Id, arg: Abi_Arg, value: string, to_coerced: bool) -> string {
	slot, align := coerce_slot(e, type, arg, temp(e))
	whole, coerced := llvm_type(e, type), coerce_type(arg)
	fmt.sbprintfln(&e.b, "  store %s %s, ptr %s, align %d", to_coerced ? whole : coerced, value, slot, align)
	return emit_value(e, "load %s, ptr %s, align %d", to_coerced ? coerced : whole, slot, align)
}

// A value copied to storage for the call, as the operand that crosses for it, its
// address `spelled` as the parameter is. Windows x64 aligns the caller's copy of an aggregate passed by
// reference to 16 bytes; a `@(by_ptr)` copy is aligned as its pointee
// (`align` 0).
@(private = "file")
foreign_spill_operand :: proc(e: ^Emitter, type: Type_Id, operand: string, align: u64 = 0, spelled := "ptr") -> string {
	slot := temporary_slot(e, type, align)
	store(e, type, operand, slot)
	return fmt.aprintf("%s %s", spelled, slot)
}

@(private = "file")
WIN64_INDIRECT_ALIGN :: 16

// A by-value argument under its classification, as a `<type> <value>` operand.
@(private = "file")
foreign_value_operand :: proc(e: ^Emitter, type: Type_Id, arg: Abi_Arg, operand: string) -> string {
	switch arg.pass {
	case .Bool_I1:
		return fmt.aprintf("i1 zeroext %s", operand)
	case .Coerce:
		return fmt.aprintf("%s %s", coerce_type(arg), coerce_reinterpret(e, type, arg, operand, to_coerced = true))
	case .Indirect:
		return foreign_spill_operand(e, type, operand, max(WIN64_INDIRECT_ALIGN, type_align(e.c, type)))
	case .Memory:
		return foreign_spill_operand(e, type, operand, memory_align(e, type), memory_parameter(e, type))
	case .Direct:
		if arg.extend != "" {
			return fmt.aprintf("%s %s %s", llvm_type(e, type), arg.extend, operand)
		}
		return fmt.aprintf("%s %s", llvm_type(e, type), operand)
	}
	unreachable()
}

// design.md "`@(c_vararg)`": the C default argument promotions. Returns the
// promoted `<type> <value>` operand.
@(private = "file")
emit_c_vararg_promote :: proc(e: ^Emitter, type: Type_Id, arg: Abi_Arg, operand: string) -> string {
	under := type_underlying(e.c, type)
	info := type_of(e.c, under)
	if info == nil {
		return fmt.aprintf("%s %s", llvm_type(e, type), operand)
	}
	#partial switch info.kind {
	case .Float:
		if info.bits == 32 {
			out := emit_value(e, "fpext float %s to double", operand)
			return fmt.aprintf("double %s", out)
		}
	case .Bool:
		out := emit_value(e, "zext i1 %s to i32", operand)
		return fmt.aprintf("i32 %s", out)
	case .Int, .Enum:
		if bits := type_bits(e.c, under); bits < 32 {
			return fmt.aprintf("i32 %s", resize_int(e, operand, bits, 32, type_signed(e.c, under)))
		}
	case .Struct, .Union:
		// The checker rejects a fixed array here, as at any C boundary.
		return foreign_value_operand(e, under, arg, operand)
	}
	return fmt.aprintf("%s %s", llvm_type(e, type), operand)
}

// A foreign procedure's LLVM function type, `<ret> (<parameters>)`, with `...`
// for C variadics: the `declare`'s types without their attributes, which a
// variadic call names explicitly.
@(private = "file")
foreign_function_type :: proc(e: ^Emitter, callee_type: ^Type_Info) -> string {
	ret, params, _, _ := foreign_parameters(e, callee_type, callee_type.result, callee_type.parameters, named = false, attributes = false)
	return function_type(ret, strings.join(params, ", "))
}

// The operands of a foreign call, ahead of them the `sret` pointer it writes its
// result through, if any.
@(private = "file")
foreign_arguments :: proc(e: ^Emitter, callee_type: ^Type_Info, abi: Foreign_Abi, operands: []string, bound: []Expr, sret: string) -> []string {
	args := make([dynamic]string, 0, len(operands) + 1)
	if sret != "" {
		append(&args, fmt.aprintf("%s %s", sret_parameter(e, callee_type.result), sret))
	}
	for operand, index in operands {
		// design.md "`@(c_vararg)`": arguments past the fixed parameters are concrete
		// C variadics with the default promotions applied here.
		if callee_type.c_vararg && index >= len(callee_type.parameters) {
			append(&args, emit_c_vararg_promote(e, expr_base(bound[index]).type, abi.params[index], operand))
			continue
		}
		parameter := callee_type.parameters[index]
		// An `inout` operand is already the address; a `@(by_ptr)` value gets one.
		switch {
		case foreign_param_is_pointer(callee_type.param_modes, nil, index):
			append(&args, fmt.aprintf("ptr %s", operand))
		case foreign_param_is_pointer(callee_type.param_modes, callee_type.param_by_ptr, index):
			append(&args, foreign_spill_operand(e, parameter, operand))
		case:
			append(&args, foreign_value_operand(e, parameter, abi.params[index], operand))
		}
	}
	return args[:]
}

// What a foreign call's result is to its caller, from what the call returned or
// wrote through `sret`.
@(private = "file")
foreign_call_result :: proc(e: ^Emitter, callee_type: ^Type_Info, arg: Abi_Arg, call, sret: string) -> string {
	result := callee_type.result
	if result == INVALID_TYPE {
		return "0"
	}
	if callee_type.result_inout {
		return call
	}
	#partial switch arg.pass {
	case .Indirect, .Memory:
		// Only the call writes `sret`, so a large result goes on naming it.
		return load_temporary(e, result, sret)
	case .Coerce:
		return coerce_reinterpret(e, result, arg, call, to_coerced = false)
	}
	return call
}

@(private)
emit_foreign_call :: proc(
	e: ^Emitter, callee: string, callee_type: ^Type_Info, operands: []string,
	symbol: ^Symbol, bound: []Expr,
) -> string {
	// A C variadic call's extra arguments take registers too.
	extra := make([]Type_Id, max(0, len(operands) - len(callee_type.parameters)))
	for &type, index in extra {
		type = expr_base(bound[len(callee_type.parameters) + index]).type
	}
	abi := foreign_abi(e, callee_type, callee_type.result, callee_type.parameters, extra)
	ret, indirect := foreign_result_llvm(e, callee_type.result, callee_type, abi.result)
	// Storage for the full expression, as an ordinary call's: a later statement
	// reuses a large one.
	sret := indirect ? temporary_slot(e, callee_type.result) : ""
	args := strings.join(foreign_arguments(e, callee_type, abi, operands, bound, sret), ", ")

	// A variadic call names the explicit function type in place of the plain
	// return type, after its attribute; a fixed call names only the return type.
	head := ret
	if callee_type.c_vararg {
		head = strings.concatenate({strings.trim_suffix(ret, bare_result(ret)), foreign_function_type(e, callee_type)})
	}
	call := ""
	if ret == "void" {
		fmt.sbprintfln(&e.b, "  call %s %s(%s)", head, callee, args)
	} else {
		call = emit_value(e, "call %s %s(%s)", head, callee, args)
	}
	emit_foreign_environment_check(e, symbol)
	return foreign_call_result(e, callee_type, abi.result, call, sret)
}
