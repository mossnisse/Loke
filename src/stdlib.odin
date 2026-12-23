// Compiler-contributed members of the bundled standard packages.
//
// `Allocator`, `Allocator_Error`, `meta.Field` and `meta.Enum_Value` already
// have one identity apiece. Naming them through `core:mem`, `base:runtime` and
// `base:meta` must therefore *bind* those identities rather than declare new
// ones: a second nominal type would silently break every provenance fact and
// every lifecycle signature written against the unqualified spelling.
//
// Everything a package can express in Loke stays in its `.loke` files; only what
// the compiler already owns is contributed here.
package lokec

// The keys of the packages whose members the compiler contributes to. The key
// follows the directory, not the import's spelling (`package_key`): a bundled
// package imported through another collection is still this one, and a directory
// that replaces `core` gets the members under the same names.
STD_RUNTIME :: "base:runtime"
STD_MEM :: "core:mem"
STD_UNSAFE :: "core:unsafe"
STD_FMT :: "core:fmt"
STD_SLICE :: "core:slice"
STD_STRINGS :: "core:strings"
STD_SYNC :: "core:sync"
// Contributes nothing; `parallel.odin` and `packages.odin` find it by this key.
STD_THREAD :: "core:thread"
// `format.odin` also finds the float spellings by this key.
STD_DECIMAL :: "core:strconv/decimal"
STD_DEFLATE :: "core:compress/deflate"
STD_PNG :: "core:image/png"
STD_SIMD :: "core:simd"
STD_LOG :: "core:log"
STD_META :: "base:meta"
// Contributes nothing; `interface.odin` finds its `Callable` by this key, and
// `bootstrap.odin` its interfaces.
STD_INTERFACES :: "base:interfaces"
STD_MATH :: "core:math"

// A bundled package already in the build, by its key, or nil.
standard_package :: proc(c: ^Compiler, key: string) -> ^Package {
	id, found := c.package_by_key[key]
	return found ? package_of(c, id) : nil
}

// What `pkg` declares by `name`. A package that is absent or not yet scoped
// declares nothing.
package_symbol_named :: proc(c: ^Compiler, pkg: ^Package, name: string) -> Symbol_Id {
	if pkg == nil || pkg.scope == nil {
		return INVALID_SYMBOL
	}
	return pkg.scope.names[intern_identifier(c, name)]
}

// A type `pkg` declares by `name`, directly or as an alias such as
// `Writer :: dyn mut Sink` — a constant whose value is a type.
package_type_named :: proc(k: ^Checker, pkg: ^Package, name: string) -> (Type_Id, bool) {
	symbol_id := package_symbol_named(k.c, pkg, name)
	symbol := symbol_of(k.c, symbol_id)
	if symbol != nil && symbol.kind == .Type {
		resolve_symbol_signature_in_place(k, symbol_id)
		symbol = symbol_of(k.c, symbol_id)
		return symbol.type, symbol.type != INVALID_TYPE
	}
	named := const_type_value(k, symbol_id)
	return named, named != INVALID_TYPE
}

// Called once per package, right after its scope exists and before any of its
// own declarations are collected, so a source declaration colliding with a
// contributed name is reported as the ordinary redeclaration it is.
contribute_standard_members :: proc(k: ^Checker, pkg: ^Package) {
	c := k.c
	pkg.contributions = make([dynamic]Identifier_Id, 0, 0, c.semantic_allocator)
	switch pkg.key {
	case STD_RUNTIME:
		contribute_allocator_surface(c, pkg)
		// `Shared(T)` allocates and releases a `rawptr` control block, and this
		// package is below `core:mem` and `core:unsafe`, so these are contributed
		// privately rather than imported.
		contribute_builtin(c, pkg, "default_allocator", .Default_Allocator, public = false)
		contribute_builtin(c, pkg, "unsafe_free", .Unsafe_Free, public = false)
		contribute_builtin(c, pkg, "unsafe_try_new", .Unsafe_Try_New, public = false)
		// The payload is an `Uninit(T)` inside that block, so it arrives and leaves
		// the way a container element does, without asking `T` for a zero.
		contribute_builtin(c, pkg, "unsafe_write", .Unsafe_Write, public = false)
		contribute_builtin(c, pkg, "unsafe_take", .Unsafe_Take, public = false)
		contribute_builtin(c, pkg, "unsafe_storage", .Unsafe_Storage, public = false)
		// The control block is atomic, and `core:sync` is a package every program
		// would then have to load — `Shared` and `Weak` are universe names.
		contribute_atomic_intrinsics(c, pkg)
		// design.md "Allocation failure": `shared(value)` applies the allocator's
		// policy to the error its `try_` form reports.
		contribute_builtin(c, pkg, "allocation_failed", .Allocation_Failed, public = false)
	case STD_MEM:
		contribute_allocator_surface(c, pkg)
		// An `Allocator` comes from the ordinary runtime default expression
		// `mem.default_allocator()` (design.md "Allocators") — the same symbol a
		// public copy operation's generated default argument names, so an omitted
		// allocator and a written call are one call through one provider.
		contribute_symbol(c, pkg, c.default_allocator_symbol)
		// Compiler-owned because the region lattice has to recognise them, not
		// merely call them.
		contribute_provider_types(k, pkg)
	case STD_UNSAFE:
		// Every one of these makes a lost capability visible at the call site — the
		// whole reason they are spelled `unsafe.` rather than applied implicitly.
		// Bounds and borrow capability (design.md "unsafe.raw_data procedure"):
		contribute_builtin(c, pkg, "raw_data", .Unsafe_Raw_Data)
		contribute_builtin(c, pkg, "string_view", .Unsafe_String_View)
		contribute_builtin(c, pkg, "cstring_view", .Unsafe_C_String_View)
		// Cleanup, so the resource leaks or escapes (design.md "`unsafe.forget`"),
		// and the only release a handle over a `rawptr` control block can perform:
		contribute_builtin(c, pkg, "forget", .Unsafe_Forget)
		contribute_builtin(c, pkg, "free", .Unsafe_Free)
		// Raw allocation, which nothing initializes or will clean up:
		contribute_builtin(c, pkg, "new", .Unsafe_New)
		contribute_builtin(c, pkg, "try_new", .Unsafe_Try_New)
		// Knowing whether raw capacity holds a value, so the container author says
		// so (design.md "Uninitialized capacity"):
		contribute_builtin(c, pkg, "take", .Unsafe_Take)
		contribute_builtin(c, pkg, "write", .Unsafe_Write)
		contribute_builtin(c, pkg, "storage", .Unsafe_Storage)
		// And the source type's claim about the destination representation
		// (design.md "`unsafe.transmute`"):
		contribute_builtin(c, pkg, "transmute", .Unsafe_Transmute)
	case STD_FMT:
		// standard-library.md "Printed forms": the library owns Formattable,
		// writer, options, and `print` family. The compiler owns the process sinks.
		// Package-private, because `core:fmt` names them unqualified and nothing
		// outside it should write to a sink directly.
		contribute_builtin(c, pkg, "stdout_writer", .Fmt_Stdout_Writer, public = false)
		contribute_builtin(c, pkg, "stderr_writer", .Fmt_Stderr_Writer, public = false)
		contribute_builtin(c, pkg, "write_bytes", .Fmt_Write_Bytes, public = false)
		// `fmt.to_string(allocator, ...)` needs the same primitive `core:strings`
		// gets below. Contributed again rather than imported: `core:fmt` is in almost
		// every program, and importing `core:strings` would emit that whole package.
		contribute_builtin(c, pkg, "allocate_string", .Strings_Allocate, public = false)
		contribute_builtin(c, pkg, "allocation_failed", .Allocation_Failed, public = false)
	case STD_DECIMAL:
		// A float's encoding. Contributed privately rather than imported: `core:fmt`
		// imports this package, so almost every program would load `core:unsafe`.
		contribute_builtin(c, pkg, "transmute", .Unsafe_Transmute, public = false)
	case STD_SLICE, STD_DEFLATE, STD_PNG:
		contribute_builtin(c, pkg, "allocation_failed", .Allocation_Failed, public = false)
	case STD_STRINGS:
		// Copies known-valid UTF-8 from a supplied allocator, reporting failure;
		// `core:strings` wraps it in `copy`/`try_copy`.
		contribute_builtin(c, pkg, "allocate_string", .Strings_Allocate, public = false)
		// Views a builder's bytes, which only valid UTF-8 is ever appended to,
		// without reading them again. It checks nothing, so no other package has it.
		contribute_builtin(c, pkg, "view_of_valid", .Strings_View_Of_Valid, public = false)
		contribute_builtin(c, pkg, "allocation_failed", .Allocation_Failed, public = false)
	case STD_SYNC:
		// design.md "Concurrency and the memory model": the ordering enum is
		// ordinary `base:runtime` source, and this *binds* that identity rather than
		// declaring a second one, so an ordering forwarded through a `$` parameter
		// keeps meaning what it meant.
		contribute_type(c, pkg, "Memory_Order", memory_order_type(k))
		// Each intrinsic requires a *constant* ordering, the one thing an ordinary
		// signature cannot ask for.
		// Package-private: `core:sync` publishes them as `Atomic(T)`'s methods and
		// as `fence`. The fence intrinsic is `atomic_fence` rather than `fence`
		// because a contributed name and a source declaration share one scope.
		contribute_atomic_intrinsics(c, pkg)
	case STD_SIMD:
		// design.md "SIMD vectors": `core:simd` supplies what the operators cannot
		// spell, because a lane index is constant and none of these can be written
		// as a loop. The reduction's fold is constant too, since it selects the
		// instruction — `Fold` stays an ordinary enum in this package's own source,
		// matched by member name rather than bound as a second identity.
		contribute_builtin(c, pkg, "simd_select", .Simd_Select, public = false)
		contribute_builtin(c, pkg, "simd_reduce", .Simd_Reduce, public = false)
	case STD_MATH:
		// design.md "Type conversion": a checked `T(value)` cannot keep the low
		// bits, so the conversion that does is compiler-known.
		contribute_builtin(c, pkg, "wrap", .Math_Wrap)
		// A target with FMA computes `fma` in one instruction instead of the
		// integer arithmetic every other target uses. The instruction cannot be
		// written in Loke, and neither can the question of whether it exists,
		// which is public, so that an algorithm can choose by it.
		contribute_builtin(c, pkg, "fma_is_instruction", .Math_Fma_Available)
		contribute_builtin(c, pkg, "fma_instruction", .Math_Fma_Instruction, public = false)
		// Every x86-64 level has the square root instruction, and IEEE 754 fixes
		// its result, so `sqrt` needs no C library call that folding cannot see
		// through. Rounding to an integral value is exact, so neither do `floor`,
		// `ceil`, `trunc`, and `round`, though below SSE4.1 LLVM calls the C
		// library's for them.
		contribute_builtin(c, pkg, "sqrt_instruction", .Math_Sqrt_Instruction, public = false)
		contribute_builtin(c, pkg, "floor_instruction", .Math_Floor_Instruction, public = false)
		contribute_builtin(c, pkg, "ceil_instruction", .Math_Ceil_Instruction, public = false)
		contribute_builtin(c, pkg, "trunc_instruction", .Math_Trunc_Instruction, public = false)
		contribute_builtin(c, pkg, "round_instruction", .Math_Round_Instruction, public = false)
		// The remainder is exact too, but no x86-64 level has an instruction for
		// it: `frem` calls the C library's `fmod`, and the built-in gives it a
		// compile-time value.
		contribute_builtin(c, pkg, "mod_instruction", .Math_Mod_Instruction, public = false)
		// The bit counts cannot be written as one instruction in Loke: a loop or
		// a SWAR fold is what an unoptimized build would run.
		contribute_builtin(c, pkg, "count_ones", .Math_Count_Ones)
		contribute_builtin(c, pkg, "leading_zeros", .Math_Leading_Zeros)
		contribute_builtin(c, pkg, "trailing_zeros", .Math_Trailing_Zeros)
		contribute_builtin(c, pkg, "rotate_left", .Math_Rotate_Left)
		contribute_builtin(c, pkg, "rotate_right", .Math_Rotate_Right)
		contribute_builtin(c, pkg, "bit_width", .Math_Bit_Width)
		contribute_builtin(c, pkg, "reverse_bits", .Math_Reverse_Bits)
		contribute_builtin(c, pkg, "is_power_of_two", .Math_Is_Power_Of_Two)
		contribute_builtin(c, pkg, "next_power_of_two", .Math_Next_Power_Of_Two)
		contribute_builtin(c, pkg, "checked_next_power_of_two", .Math_Checked_Next_Power_Of_Two)
	case STD_LOG:
		// standard-library.md "Compiled log level": `LOKE_LOG_LEVEL` and `core:log`'s own
		// `Level` must be one type, or a caller could not compare them.
		contribute_type(c, pkg, "Level", c.log_level_type)
	case STD_META:
		// The compile-time reflection descriptors. They stay compile-time-only
		// types: naming them does not make them storable.
		contribute_type(c, pkg, "Field", meta_field_type(c))
		contribute_type(c, pkg, "Enum_Value", meta_enum_value_type(c))
		contribute_type(c, pkg, "Variant", meta_variant_type(c))
	}
}

// design.md "Allocators": one `Type_Id` under three spellings.
@(private = "file")
contribute_allocator_surface :: proc(c: ^Compiler, pkg: ^Package) {
	contribute_type(c, pkg, "Allocator", TYPE_ALLOCATOR)
	contribute_type(c, pkg, "Allocator_Error", TYPE_ALLOCATOR_ERROR)
}

// The ten atomic intrinsics, contributed package-privately wherever a bundled
// package is written over them. A package that uses only some still takes the
// set: one list beats a per-package subset nothing would keep in step.
@(private = "file")
contribute_atomic_intrinsics :: proc(c: ^Compiler, pkg: ^Package) {
	contribute_builtin(c, pkg, "atomic_load", .Atomic_Load, public = false)
	contribute_builtin(c, pkg, "atomic_store", .Atomic_Store, public = false)
	contribute_builtin(c, pkg, "atomic_exchange", .Atomic_Exchange, public = false)
	contribute_builtin(c, pkg, "atomic_compare_exchange", .Atomic_Compare_Exchange, public = false)
	contribute_builtin(c, pkg, "atomic_add", .Atomic_Add, public = false)
	contribute_builtin(c, pkg, "atomic_sub", .Atomic_Sub, public = false)
	contribute_builtin(c, pkg, "atomic_and", .Atomic_And, public = false)
	contribute_builtin(c, pkg, "atomic_or", .Atomic_Or, public = false)
	contribute_builtin(c, pkg, "atomic_xor", .Atomic_Xor, public = false)
	contribute_builtin(c, pkg, "atomic_fence", .Atomic_Fence, public = false)
}

@(private = "file")
contribute_builtin :: proc(c: ^Compiler, pkg: ^Package, name: string, kind: Builtin_Kind, public := true) {
	bind_contribution(c, pkg, new_builtin_symbol(c, name, kind, public))
}

// A type the compiler owns, under this package's spelling for it. An unresolved
// one binds nothing: a name for `<invalid>` reports as a broken member of a type
// that exists, when the truth is that the type never arrived.
contribute_type :: proc(c: ^Compiler, pkg: ^Package, name: string, type: Type_Id) {
	if type == INVALID_TYPE {
		return
	}
	bind_contribution(c, pkg, new_symbol(c, Symbol {
		name   = intern_identifier(c, name),
		span   = NO_SPAN,
		kind   = .Type,
		type   = type,
		public = true,
	}))
}

// Binds an existing symbol, reached as `pkg.name`, so it must be public.
contribute_symbol :: proc(c: ^Compiler, pkg: ^Package, symbol_id: Symbol_Id) {
	symbol := symbol_of(c, symbol_id)
	if symbol == nil {
		return
	}
	symbol.public = true
	bind_contribution(c, pkg, symbol_id)
}

// Under the symbol's own name, in the order contributed, which is the order a
// name the source fails to declare is reported in.
@(private = "file")
bind_contribution :: proc(c: ^Compiler, pkg: ^Package, symbol_id: Symbol_Id) {
	name := symbol_of(c, symbol_id).name
	append(&pkg.contributions, name)
	pkg.scope.names[name] = symbol_id
}
