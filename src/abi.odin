package lokec

// Foreign ABI validation and the target's C argument classification.
// design.md "Foreign-ABI-safe types" and "Calling conventions".

import "core:fmt"

convention_is_foreign :: proc(convention: string) -> bool {
	return convention == "c" || convention == "stdcall"
}

// design.md "Foreign-ABI-safe types": a pointer's pointee need not be ABI-safe.
foreign_param_is_pointer :: proc(modes: []Param_Mode, by_ptr: []bool, index: int) -> bool {
	mode := index < len(modes) ? modes[index] : Param_Mode.Value
	return param_mode_is_pointer(mode) || (index < len(by_ptr) && by_ptr[index])
}

report_unknown_convention :: proc(k: ^Checker, convention: string, span: Span) {
	accepted := k.c.target.os == .Windows ? "the accepted conventions are `c` and `stdcall`" : "the accepted convention is `c`"
	errorf(k.c, span, "L0618", "unknown calling convention `%s`; %s", convention, accepted)
}

// design.md "Calling conventions": `stdcall` exists only on a target that
// supports it, Windows. Elsewhere a binding written for Windows is reported, not
// quietly given the C convention.
convention_on_target :: proc(k: ^Checker, convention: string, span: Span) -> bool {
	if convention == "stdcall" && k.c.target.os != .Windows {
		errorf(k.c, span, "L0618", "the %s target has no `stdcall` calling convention; write `c`", k.c.target.name)
		return false
	}
	return true
}

// design.md "Calling conventions": the default is spelled as an empty string.
// design.md "Parameter semantics and ABI lowering": move and Loke variadics have no C form.
check_signature_convention :: proc(
	k: ^Checker,
	convention: string,
	params: []Type_Id,
	modes: []Param_Mode,
	by_ptr: []bool,
	result: Type_Id,
	result_inout: bool,
	span: Span,
) {
	if convention == "" {
		return
	}
	if !convention_is_foreign(convention) {
		report_unknown_convention(k, convention, span)
		return
	}
	if !convention_on_target(k, convention, span) {
		return
	}
	for param, index in params {
		#partial switch modes[index] {
		case .Move:
			errorf(k.c, span, "L0621", "a foreign parameter cannot use `move`: a C call acquires no cleanup responsibility")
		case .Variadic:
			errorf(k.c, span, "L0619", "a foreign parameter is not ABI-safe: a variadic `..T` is a slice, which has no C form")
		case:
			if !foreign_param_is_pointer(modes, by_ptr, index) {
				check_foreign_part(k, Foreign_Part{param, "parameter", span})
			}
		}
	}
	if result != INVALID_TYPE && !result_inout {
		check_foreign_part(k, Foreign_Part{result, "result", span})
	}
}

// A by-value part of a foreign signature, and what it is called in a report.
Foreign_Part :: struct {
	type: Type_Id,
	what: string,
	span: Span,
}

check_deferred_foreign_parts :: proc(k: ^Checker) {
	count := len(k.deferred_foreign_parts)
	for index in 0 ..< count {
		check_foreign_part(k, k.deferred_foreign_parts[index])
	}
	remove_range(&k.deferred_foreign_parts, 0, count)
}

@(private = "file")
check_foreign_part :: proc(k: ^Checker, part: Foreign_Part) {
	ok, reason, incomplete := abi_safety(k.c, part.type)
	if incomplete {
		if cap(k.deferred_foreign_parts) == 0 {
			k.deferred_foreign_parts = make([dynamic]Foreign_Part, 0, 4, k.c.semantic_allocator)
		}
		append(&k.deferred_foreign_parts, part)
	} else if !ok {
		errorf(k.c, part.span, "L0619", "a foreign %s is not ABI-safe: %s", part.what, reason)
	}
}

// reason names the unsafe member.
foreign_abi_safe :: proc(c: ^Compiler, type: Type_Id) -> (ok: bool, reason: string) {
	ok, reason, _ = abi_safety(c, type)
	return
}

@(private = "file")
Abi_Walk :: struct {
	// Each record and array reached: true while it is still open.
	seen:       map[Type_Id]bool,
	// A by-value cycle or an unresolved type, which are reported elsewhere, so a
	// record's lifecycle and layout are no answer yet.
	reported:   bool,
	incomplete: bool,
}

// Incomplete answers must be checked again after fields resolve.
@(private = "file")
abi_safety :: proc(c: ^Compiler, type: Type_Id) -> (ok: bool, reason: string, incomplete: bool) {
	walk := Abi_Walk{seen = make(map[Type_Id]bool, context.temp_allocator)}
	safe, noun, path := abi_walk(c, type, true, &walk)
	if safe {
		return true, "", walk.incomplete
	}
	if path == "" {
		return false, fmt.tprintf("`%s` is %s", type_name(c, type), noun), false
	}
	return false, fmt.tprintf("member `%s` of `%s` is %s", path, type_name(c, type), noun), false
}

// Whether the walk has been at this type: an unsafe member would have ended it, and
// the finite-size pass diagnoses a by-value cycle. If not, it is now open.
@(private = "file")
abi_seen :: proc(walk: ^Abi_Walk, type: Type_Id) -> bool {
	if open, seen := walk.seen[type]; seen {
		walk.reported ||= open
		return true
	}
	walk.seen[type] = true
	return false
}

@(private = "file")
abi_walk :: proc(
	c: ^Compiler,
	type: Type_Id,
	top_level: bool,
	walk: ^Abi_Walk,
) -> (safe: bool, noun: string, path: string) {
	under := type_underlying(c, type)
	info := type_of(c, under)
	if info == nil || info.kind == .Invalid {
		walk.reported = true
		return true, "", ""
	}
	if top_level && info.kind == .Array {
		return false, "a fixed array (write `[^]T` or `^T` at a C boundary)", ""
	}
	// Resolve fields and variants before asking for layout, lifecycle, or niche.
	if record_resolving(c, info) {
		walk.incomplete = true
		return true, "", ""
	}
	// Every Type_Kind must define its boundary rule.
	switch info.kind {
	case .Int:
		// 128-bit scalar lowering is not implemented.
		if info.bits > 64 {
			return false, fmt.tprintf("an integer wider than 64 bits on the %s C ABI", C_ABI_NAMES[c.target.c_abi]), ""
		}
		return true, "", ""
	case .Simd:
		// design.md "SIMD vectors": vectors do not cross foreign boundaries.
		return false, "a SIMD vector", ""
	case .Box:
		// An owner whose drop releases through a Loke allocator.
		return false, "a `box`", ""
	case .Enum:
		if !info.enum_backing_explicit {
			return false, "an enum without an explicit integer backing type", ""
		}
		return abi_walk(c, info.element, false, walk)
	case .Float:
		// design.md "Foreign-ABI-safe types": safe only where the target ABI classifies it.
		if info.bits == 16 {
			return false, fmt.tprintf("not classified by the %s C ABI", C_ABI_NAMES[c.target.c_abi]), ""
		}
		return true, "", ""
	case .Rune, .Bool, .Raw_Pointer, .Pointer, .C_Pointer, .CString_View:
		return true, "", ""
	case .Proc:
		if !convention_is_foreign(info.convention) {
			return false, "a `loke`-convention procedure pointer", ""
		}
		// Its signature is checked where the type is written.
		return true, "", ""
	case .Array:
		if abi_seen(walk, under) {
			return true, "", ""
		}
		defer walk.seen[under] = false
		return abi_walk(c, info.element, false, walk)
	case .Struct:
		if abi_seen(walk, under) {
			return true, "", ""
		}
		defer walk.seen[under] = false
		for field in info.fields {
			sym := symbol_of(c, field)
			if sym == nil {
				continue
			}
			if s, n, p := abi_walk(c, sym.type, false, walk); !s {
				name := identifier_text(c, sym.name)
				if p != "" {
					return false, n, fmt.tprintf("%s.%s", name, p)
				}
				return false, n, name
			}
		}
		if !walk.reported && !walk.incomplete {
			if type_is_managed(c, under) {
				return false, "a record with a non-trivial lifecycle", ""
			}
			if type_size(c, under) == 0 {
				return false, fmt.tprintf("a zero-sized record with no compatible %s C layout", C_ABI_NAMES[c.target.c_abi]), ""
			}
		}
		return true, "", ""
	case .String:
		return false, "a managed `string`", ""
	case .String_View:
		return false, "a `string_view` (two words, not a C type)", ""
	case .Slice:
		return false, "a slice", ""
	case .Dynamic_Array:
		return false, "a managed dynamic array", ""
	case .Map:
		return false, "a managed map", ""
	case .Union:
		// design.md "Foreign-ABI-safe types": an `Option` that is a nullable C
		// pointer. A union a program declares in that shape may be aligned past
		// its pointer, and is passed as the aggregate it is.
		payload := option_niche_payload(c, under)
		#partial switch underlying_kind(c, payload) {
		case .Pointer, .CString_View, .Proc:
			return abi_walk(c, payload, false, walk)
		}
		return false, "a tagged union", ""
	case .Dyn:
		return false, "a `dyn` interface value", ""
	case .Interface:
		return false, "an interface, which has no runtime ABI", ""
	case .Typeid:
		return false, "a `typeid`", ""
	case .Type:
		return false, "a compile-time `type`, which has no runtime ABI", ""
	case .Allocator, .Allocator_Error:
		return false, "a Loke-specific runtime handle", ""
	case .Invalid, .Void, .Distinct,
	     .Untyped_Int, .Untyped_Float, .Untyped_Bool, .Untyped_Rune, .Untyped_Nil,
	     .Untyped_String:
		return false, "not foreign-ABI-safe", ""
	}
	return false, "not foreign-ABI-safe", ""
}

// How a C call passes one argument or its result.
Abi_Pass :: enum {
	Direct,   // a scalar or pointer, passed as its own LLVM type
	Bool_I1,  // a direct C `_Bool`: `i1 zeroext` in the signature, one byte stored
	Coerce,   // an aggregate in registers, read as its `pieces`
	Indirect, // Win64: any other aggregate, as a pointer to a caller-owned copy
	Memory,   // System V: any other aggregate, copied to the stack (`byval`)
}

// One register's worth of an aggregate passed in registers: an integer of
// `bytes` bytes, or in an SSE register an `f64`, or one or two `f32` lanes.
Abi_Piece :: struct {
	sse:    bool,
	bytes:  u8,
	floats: u8,
}

// How the target's C ABI passes one value. A result that is `Indirect` or
// `Memory` is written through a hidden leading `sret` pointer.
Abi_Arg :: struct {
	pass:   Abi_Pass,
	pieces: [2]Abi_Piece,
	count:  u8,
	// System V: an integer narrower than 32 bits that the caller widens, as
	// Clang does, `signext` when it is signed and `zeroext` otherwise.
	extend: string,
}

// The argument registers a System V call has left; a value that does not fit
// whole goes to memory. Win64 assigns registers by position and needs none.
Abi_Registers :: struct {
	int_left, sse_left: int,
}

// System V x86-64 "Parameter Passing": six integer and eight SSE argument
// registers.
abi_registers :: proc() -> Abi_Registers {
	return {int_left = 6, sse_left = 8}
}

// How the target's C ABI passes a value of `type`: as an argument with the
// registers `regs` still has, taking what it uses, or as a result when `regs`
// is nil.
abi_classify :: proc(c: ^Compiler, type: Type_Id, regs: ^Abi_Registers = nil) -> Abi_Arg {
	switch c.target.c_abi {
	case .Win64:
		return win64_classify(c, type)
	case .Sysv:
		return sysv_classify(c, type, regs)
	}
	return {}
}

// Takes an integer register for an argument that is a pointer whatever its
// type, the hidden `sret` pointer among them.
abi_take_pointer :: proc(regs: ^Abi_Registers) {
	if regs != nil && regs.int_left > 0 {
		regs.int_left -= 1
	}
}

// How diagnostics name a C ABI.
@(rodata)
C_ABI_NAMES := [C_Abi]string {
	.Win64 = "Win64",
	.Sysv  = "System V x86-64",
}

@(private = "file")
win64_classify :: proc(c: ^Compiler, type: Type_Id) -> Abi_Arg {
	under := type_underlying(c, type)
	info := type_of(c, under)
	if info == nil {
		return {}
	}
	#partial switch info.kind {
	case .Bool:
		return {pass = .Bool_I1}
	case .Struct, .Array, .Union:
		switch size := type_size(c, under); size {
		case 1, 2, 4, 8:
			return {pass = .Coerce, pieces = {0 = {bytes = u8(size)}}, count = 1}
		}
		return {pass = .Indirect}
	}
	return {}
}

// System V x86-64 "Classification": a scalar takes a register of its class;
// an aggregate of at most two eightbytes whose fields all sit at their
// natural alignment takes one register per eightbyte, integer where an
// eightbyte holds anything but floating point, if all of them are free.
@(private = "file")
sysv_classify :: proc(c: ^Compiler, type: Type_Id, regs: ^Abi_Registers) -> Abi_Arg {
	under := type_underlying(c, type)
	info := type_of(c, under)
	if info == nil {
		return {}
	}
	#partial switch info.kind {
	case .Bool:
		abi_take_pointer(regs)
		return {pass = .Bool_I1}
	case .Float:
		if regs != nil && regs.sse_left > 0 {
			regs.sse_left -= 1
		}
		return {}
	case .Struct, .Array, .Union:
	case:
		abi_take_pointer(regs)
		if (info.kind == .Int || info.kind == .Enum) && type_bits(c, under) < 32 {
			return {extend = type_signed(c, under) ? "signext" : "zeroext"}
		}
		return {}
	}
	size := type_size(c, under)
	eightbytes: [2]Sysv_Eightbyte
	if size > 16 || !sysv_classify_into(c, under, 0, &eightbytes) {
		return {pass = .Memory}
	}
	arg := Abi_Arg{pass = .Coerce, count = u8((size + 7) / 8)}
	// Padding alone classifies nothing, and crosses nowhere.
	for arg.count > 1 && eightbytes[arg.count - 1].class == .None {
		arg.count -= 1
	}
	// A pair's second piece is at offset 8, so its first is read as a whole
	// eightbyte, as Clang reads it: a lone `f32` as a `double`, or the second
	// would land at offset 4 of the pair.
	if arg.count == 2 && eightbytes[0].class == .Sse && !eightbytes[0].double && eightbytes[0].floats == 1 {
		eightbytes[0].double = true
	}
	ints, sses := 0, 0
	for index in 0 ..< int(arg.count) {
		eightbyte := eightbytes[index]
		bytes := u8(min(8, size - 8 * u64(index)))
		if eightbyte.class == .Sse {
			sses += 1
			arg.pieces[index] = {sse = true, bytes = bytes, floats = eightbyte.double ? 0 : (eightbyte.floats == 1 ? 1 : 2)}
		} else {
			ints += 1
			arg.pieces[index] = {bytes = bytes}
		}
	}
	if regs != nil {
		if ints > regs.int_left || sses > regs.sse_left {
			return {pass = .Memory}
		}
		regs.int_left -= ints
		regs.sse_left -= sses
	}
	return arg
}

@(private = "file")
Sysv_Class :: enum u8 {
	None,
	Int,
	Sse,
}

// What one eightbyte of an aggregate holds: for an SSE one, an `f64`, or the
// `f32` lanes as a mask, bit 0 for the low four bytes.
@(private = "file")
Sysv_Eightbyte :: struct {
	class:  Sysv_Class,
	double: bool,
	floats: u8,
}

// Merges each scalar of `type`, at `offset` in the aggregate, into the class of
// its eightbyte; false when one sits off its natural alignment, which puts the
// aggregate in memory. The checker admits no type wider than 64 bits.
@(private = "file")
sysv_classify_into :: proc(c: ^Compiler, type: Type_Id, offset: u64, eightbytes: ^[2]Sysv_Eightbyte) -> bool {
	under := type_underlying(c, type)
	info := type_of(c, under)
	if info == nil || offset % type_align(c, under) != 0 {
		return false
	}
	#partial switch info.kind {
	case .Struct:
		for field, index in info.fields {
			if sym := symbol_of(c, field); sym != nil {
				sysv_classify_into(c, sym.type, offset + type_field_offset(c, under, index), eightbytes) or_return
			}
		}
		return true
	case .Array:
		// Elements that take no storage are all alike, however many there are.
		step := type_size(c, info.element)
		count := step == 0 ? min(u64(info.count), 1) : u64(info.count)
		for index in 0 ..< count {
			sysv_classify_into(c, info.element, offset + index * step, eightbytes) or_return
		}
		return true
	case .Union:
		// Only an `Option` shaped as a nullable pointer crosses (`abi_walk`).
		for at := offset; at < offset + type_size(c, under); at += 8 {
			eightbytes[at / 8].class = .Int
		}
		return true
	case .Float:
		eightbyte := &eightbytes[offset / 8]
		if eightbyte.class == .None {
			eightbyte.class = .Sse
		}
		if info.bits == 32 {
			eightbyte.floats |= 1 << ((offset % 8) / 4)
		} else {
			eightbyte.double = true
		}
		return true
	}
	eightbytes[offset / 8].class = .Int
	return true
}
