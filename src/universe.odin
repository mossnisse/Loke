// Predeclared names as symbols, so `byte` is a second name for `u8`, not a second
// type.
package lokec

import "core:slice"

// One universe per compilation, not per package: `bind_runtime_bootstrap`
// binds the `base:runtime` bootstrap names into it once for every package.
build_universe :: proc(c: ^Compiler) -> ^Scope {
	if c.universe != nil {
		return c.universe
	}
	universe := new_scope(c, nil, .Universe)
	c.universe = universe

	for entry, index in PREDECLARED_NAMES {
		if !entry.universe {
			continue
		}
		define_universe(c, entry.text, Symbol{kind = .Type, type = Type_Id(index)})
	}
	define_universe(c, "byte", Symbol{kind = .Type, type = TYPE_U8})

	// design.md "Predeclared names": literals are `reserved`, so no declaration
	// can change what `true` means.
	literals := []struct{name: string, type: Type_Id, value: Const_Value} {
		{"true", TYPE_UNTYPED_BOOL, bool_const(true)},
		{"false", TYPE_UNTYPED_BOOL, bool_const(false)},
		{"nil", TYPE_UNTYPED_NIL, nil_const()},
	}
	for entry in literals {
		define_universe(c, entry.name, Symbol{kind = .Const, type = entry.type, const_value = entry.value, reserved = true})
	}

	for entry in PREDECLARED_BUILTINS {
		c.universe.names[intern_identifier(c, entry.name)] = new_builtin_symbol(c, entry.name, entry.kind)
	}

	// Not predeclared: programs write `mem.default_allocator()`, which
	// `core:mem` binds to this symbol, as does a hook's generated default argument.
	c.default_allocator_symbol = new_builtin_symbol(c, "default_allocator", .Default_Allocator)

	predeclare_build_config(c)
	return universe
}

// What an editor shows of one is its `signature`, in the nearest thing to Loke that
// says how it is called, and `about`.
Predeclared_Builtin :: struct {
	name:      string,
	kind:      Builtin_Kind,
	signature: string,
	about:     string,
}

@(rodata)
PREDECLARED_BUILTINS := [?]Predeclared_Builtin {
	{"assert", .Assert, "proc(condition: bool, message: string = \"assertion failed\", args: ..dyn Formattable)", "Panics unless `condition` holds, printing the constant `message` and then `args`, which are evaluated only then."},
	{"panic", .Panic, "proc(message: string = \"explicit panic\", args: ..dyn Formattable) -> !", "Ends the program, printing the constant `message` and then `args`."},
	{"static_assert", .Static_Assert, "proc(condition: bool, message: string = \"\")", "An error of the build unless the constant `condition` holds."},
	{"build_config", .Build_Config, "proc(NAME, default: $T) -> T", "The value `-define:NAME=VALUE` gave the build, or `default`; a constant."},
	{"source_location", .Source_Location, "proc(name) -> runtime.Source_Location", "Where a name is declared; a constant."},
	{"caller_location", .Caller_Location, "proc() -> runtime.Source_Location", "Where the call is written that leaves out the parameter this is the default of."},
	{"size_of", .Size_Of, "proc($T: type) -> int", "The size in bytes of a type or an expression; a constant."},
	{"align_of", .Align_Of, "proc($T: type) -> int", "The alignment in bytes of a type or an expression; a constant."},
	{"offset_of", .Offset_Of, "proc($T: type, field) -> int", "How many bytes into `T` the field starts; a constant."},
	{"is_copyable", .Is_Copyable, "proc($T: type) -> bool", "Whether a value of `T` can be copied; a constant."},
	{"is_union", .Is_Union, "proc($T: type) -> bool", "Whether `T` is a union, named or anonymous; a constant."},
	{"type_of", .Type_Of, "proc(value) -> type", "The type of an expression, which is not evaluated; a constant."},
	{"typeid_of", .Typeid_Of, "proc($T: type) -> typeid", "The number a type has at run time; a constant."},
	{"fields_of", .Fields_Of, "proc($T: type) -> [N]Field", "A record's fields, as a compile-time array for `foreach ($field in ...)`."},
	{"enum_values_of", .Enum_Values_Of, "proc($T: type) -> [N]Enum_Value", "An enum's members, as a compile-time array for `foreach ($member in ...)`."},
	{"variants_of", .Variants_Of, "proc($T: type) -> [N]Variant", "A union's variants, as a compile-time array for `foreach ($variant in ...)`."},
	{"type_info_of", .Type_Info_Of, "proc(id: typeid) -> ^runtime.Type_Info", "What is known at run time of the type `id` names."},
	{"free_all", .Free_All, "proc(@(allocator_reset) allocator: Allocator)", "Frees every allocation in the allocator's region."},
	{"box", .Box_New, "proc(value: move $T, allocator: Allocator = mem.default_allocator()) -> Box(T)", "Moves a value into an allocation of its own, which the box owns."},
	{"try_box", .Try_Box, "proc(value: move $T, allocator: Allocator = mem.default_allocator()) -> Result(Box(T), Allocator_Error)", "As `box`, with an allocation that fails as a result."},
	{"make", .Make, "proc($T: type, len: int = 0, cap: int = len, allocator: Allocator = mem.default_allocator()) -> T", "A `[dynamic]E` of `len` zero elements, or an empty `map[K]V`, which takes `cap` alone."},
	{"try_make", .Try_Make, "proc($T: type, len: int = 0, cap: int = len, allocator: Allocator = mem.default_allocator()) -> Result(T, Allocator_Error)", "As `make`, with an allocation that fails as a result."},
	{"drop", .Drop, "proc(place: move $T)", "Ends an owned value now, and not where its scope ends."},
	{"exchange", .Exchange, "proc(destination: inout $T, replacement: move T) -> T", "Puts `replacement` in a live place and returns what it held."},
}

// Built-ins share an empty signature: `check_builtin_call` settles arity and
// operand types.
new_builtin_symbol :: proc(c: ^Compiler, name: string, kind: Builtin_Kind, public := false) -> Symbol_Id {
	return new_symbol(c, Symbol {
		name      = intern_identifier(c, name),
		span      = NO_SPAN,
		kind      = .Builtin,
		builtin   = kind,
		type      = TYPE_VOID,
		proc_type = intern_proc_type(c, nil, nil, INVALID_TYPE, false, ""),
		public    = public,
	})
}

// design.md "Predeclared names": `Simd`, `Range`, and `Box` are recognized by
// name, with no universe binding, so a program's own declaration shadows them.
predeclared_callee :: proc(k: ^Checker, callee: Expr, names: ..string) -> bool {
	ident, is_ident := callee.(^Expr_Ident)
	return is_ident && slice.contains(names, ident.name) && lookup_symbol(k.scope, identifier_of(k.c, ident)) == INVALID_SYMBOL
}

define_universe :: proc(c: ^Compiler, name: string, template: Symbol) {
	symbol := template
	symbol.name = intern_identifier(c, name)
	symbol.span = NO_SPAN
	c.universe.names[symbol.name] = new_symbol(c, symbol)
}
