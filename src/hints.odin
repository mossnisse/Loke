// What a report of an unknown name says besides: what Loke writes where another
// language writes this word, the bundled package an import would name, or the
// declared name this one is a slip from. Only notes, so a report reads the same
// without them, and none is made for a name that resolves.
package lokec

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// What Loke writes for `word`, a keyword, type, or built-in of another language,
// or "" for any other word. The parser asks for one where no statement or
// declaration starts, the checker for one that names nothing.
other_spelling :: proc(word: string) -> string {
	switch word {
	case "var", "let", "auto":
		return "a variable is declared `name := value;` or `name: Type = value;`"
	case "const":
		return "a constant is declared `NAME :: value;`"
	case "func", "fn", "def", "function":
		return "a procedure is declared `name :: proc(...) -> Result { ... }`"
	case "class":
		return "a type is declared `Name :: struct { ... }`, and its methods go in an `impl Name { ... }` block"
	case "while", "until":
		return "a loop with a condition is written `for (condition) { ... }`"
	case "loop":
		return "an endless loop is written `for (;;) { ... }`"
	case "do":
		return "a loop that tests its condition last is a `for (;;) { ... }` that ends with `if (!condition) { break; }`"
	case "elif", "elsif", "elseif":
		return "a second condition is written `else if (condition) { ... }`"
	case "match":
		return "a choice between values is written `switch (value) { case ...: ... }`"
	case "goto":
		return "there is no `goto`: leave a loop by `break`, a procedure by `return`, and run cleanup by `defer`"
	case "fallthrough":
		return "a `case` never runs into the next one; values that share an arm are listed, `case 1, 2:`"
	case "unless":
		return "a negated condition is written `if (!condition) { ... }`"
	case "orelse":
		return "a fallback is written `value or_else other`"
	case "instanceof":
		return "a union's variant is asked for by a `switch`, or by `if (case .name(value) = subject)`"
	case "try", "catch", "throw", "raise":
		return "a failure is a `Result` value: `or_return` passes it on, and `or_else` replaces it"
	case "and":
		return "both conditions are required by `&&`"
	case "or":
		return "either condition is enough for `||`"
	case "not":
		return "a condition is negated by `!`"
	case "cast", "as":
		return "a conversion is written `Type(value)`"
	case "null", "NULL", "nullptr", "None", "undefined":
		return "a value that may be absent is an `Option(T)`, and `.none` when it is"
	case "Some", "Just":
		return "a present value is `.some(value)` where an `Option(T)` is expected"
	case "Ok", "Err":
		return "where a `Result(T, E)` is expected, a success is `.ok(value)` and a failure `.err(value)`"
	case "range":
		return "the numbers from 0 up to `n` are the range `0 ..< n`"
	case "enumerate":
		return INDEXED_SPELLING
	case "unreachable", "todo", "unimplemented":
		return "a place that must not be reached calls `panic(\"why\")`"
	case "True":
		return "it is written `true`"
	case "False":
		return "it is written `false`"
	case "this":
		return "a method's receiver is `self`"
	case "Self":
		return "an `impl` writes the type it adds to by its name"
	case "self":
		return "a method declares its receiver first: `name :: proc(self: ^) { ... }`, or `self: inout` to change it"
	case "lambda":
		return "a procedure is written where it is used as `proc(x: int) -> int { return x; }`"
	case "len":
		return "the element count is a member, `values.len()`"
	case "cap":
		return "the capacity is a member, `values.cap()`"
	case "append", "push":
		return "adding an element is a member, `values.append(value)`"
	case "new", "malloc":
		return "a value in an allocation of its own is made by `box(value)`"
	case "public", "pub", "private", "export":
		return "a declaration is private to its package unless `@(public)` is written before it"
	case "delete", "free":
		return "an owned value is released where its scope ends, or before that by `drop(value)`"
	case "sizeof":
		return "it is written `size_of(Type)`"
	case "typeof":
		return "it is written `type_of(value)`"
	case "print", "println", "printf":
		return "`core:fmt` prints: `import \"core:fmt\";` and then `fmt.println(value)`"
	case "float", "double", "float32", "float64":
		return "the floating-point types are `f16`, `f32`, and `f64`"
	case "char":
		return "`rune` holds a character, and `u8` a byte"
	case "str", "String":
		return "`string` owns its text, and `string_view` views text stored elsewhere"
	case "void":
		return "a procedure that returns nothing is written without `->` and a result"
	case "int8", "int16", "int32", "int64", "uint8", "uint16", "uint32", "uint64", "long", "short", "unsigned":
		return "the integer types are `int` and `uint`, or `i32`, `u8`, and so on for a fixed width"
	case "isize":
		return "the integer of the machine's width is `int`"
	case "usize", "size_t":
		return "the unsigned integer of the machine's width is `uint`"
	case "boolean":
		return "it is written `bool`"
	case "byte":
		return "it is written `u8`"
	case "vector", "Vec", "List":
		return "a growable array is a `[dynamic]T`"
	case "dict", "HashMap", "Dictionary":
		return "a map is a `map[Key]Value`"
	}
	return ""
}

@(private = "file")
INDEXED_SPELLING :: "a loop numbers its elements by `foreach (index, value in source.indexed())`"

@(private = "file")
NO_FORMAT_STRING :: "there is no format string: `println(a, b)` prints its arguments, and `to_string(allocator, a, b)` makes text of them"

// The one word that says in Loke what `word` says in another language, or "".
exact_spelling :: proc(word: string) -> string {
	switch word {
	case "True":                 return "true"
	case "False":                return "false"
	case "this":                 return "self"
	case "boolean":              return "bool"
	case "byte":                 return "u8"
	case "float32":              return "f32"
	case "float64", "double":    return "f64"
	case "int8":                 return "i8"
	case "int16":                return "i16"
	case "int32":                return "i32"
	case "int64":                return "i64"
	case "uint8":                return "u8"
	case "uint16":               return "u16"
	case "uint32":               return "u32"
	case "uint64":               return "u64"
	case "isize":                return "int"
	case "usize", "size_t":      return "uint"
	case "sizeof":               return "size_of"
	case "typeof":               return "type_of"
	}
	return ""
}

// The notes of an unknown name just reported at `span`. `types_only` says that
// only a type could stand there.
note_unknown_name :: proc(k: ^Checker, name: string, span: Span, types_only := false) {
	if note_unnamed_import(k.c, name, span) {
		return
	}
	if import_alias(k, "core:fmt") != "" {
		switch name {
		case "print", "println":
			note_bundled_declaration(k, name, span)
			return
		case "printf":
			add_notef(k.c, NO_SPAN, "%s", NO_FORMAT_STRING)
			return
		}
	}
	if info := type_of(k.c, k.result_type); !types_only && info != nil && info.anonymous_record && struct_field_named(k.c, k.result_type, intern_identifier(k.c, name)) != INVALID_SYMBOL {
		add_notef(k.c, NO_SPAN, "`%s` is a field of the result, which has no local: `return` takes every field at once", name)
		return
	}
	if hint := other_spelling(name); hint != "" {
		add_notef(k.c, NO_SPAN, "%s", hint)
		if exact := exact_spelling(name); exact != "" {
			fix_with(k.c, span, exact)
		}
		return
	}
	text := k.c.sources[span.file].text
	next := int(span.hi) < len(text) ? text[span.hi] : 0
	// Only what is selected from can be a package.
	if next == '.' {
		if path := bundled_package_named(k.c, name); path != "" {
			add_notef(k.c, NO_SPAN, "a bundled package has that name: `import \"%s\";`", path)
			fix_import(k.c, span.file, path)
			if committing(k.c) {
				add_unbound_import(k.c, Unbound_Import{file = span.file, name = name, reported = true})
			}
			return
		}
	}
	if note_member_in_reach(k, name, span, types_only) {
		return
	}
	near := near_name(name)
	for scope := k.scope; scope != nil; scope = scope.parent {
		for id, symbol in scope.names {
			if !types_only || symbol_names_type(k, symbol) {
				consider_name(&near, identifier_text(k.c, id))
			}
		}
	}
	// A type or a procedure is likelier to be a bundled package's than a slip.
	slip := near.best != "" && !types_only && next != '('
	if slip || !note_bundled_declaration(k, name, span) {
		note_near_name(k.c, near, span)
		if after := strings.trim_left_space(text[span.hi:]); near.best == "" && !types_only && len(after) > 1 && after[0] == '=' && after[1] != '=' {
			add_notef(k.c, NO_SPAN, "a variable is declared by `%s := value;`", name)
			if starts_line(text, span.lo) {
				equals := span.hi + u32(strings.index_byte(text[span.hi:], '='))
				add_fix(k.c, fmt.tprintf("Declare `%s`", name), Text_Edit{Span{span.file, equals, equals + 1}, ":="})
			}
		}
	}
}

// Whether only blanks stand before the byte `at` on its line.
@(private = "file")
starts_line :: proc(text: string, at: u32) -> bool {
	line := strings.last_index_byte(text[:at], '\n') + 1
	return strings.trim_space(text[line:at]) == ""
}

// Offers `owner.name` for the `name` written at `span`.
@(private = "file")
fix_unqualified :: proc(c: ^Compiler, owner, name: string, span: Span) {
	add_fix(c, fmt.tprintf("Write `%s.%s`", owner, name), Text_Edit{start_of(span), strings.concatenate({owner, "."}, context.temp_allocator)})
}

// `name` as a member of `self`, or of an enum declared here, which is reached only
// through it.
@(private = "file")
note_member_in_reach :: proc(k: ^Checker, name: string, span: Span, types_only: bool) -> bool {
	id := intern_identifier(k.c, name)
	if self := symbol_of(k.c, lookup_symbol(k.scope, intern_identifier(k.c, "self"))); self != nil && self.kind == .Parameter {
		type := self.type
		if info := underlying_info(k.c, type); info != nil && info.kind == .Pointer {
			type = info.element
		}
		member := symbol_of(k.c, find_member(k, type, id))
		if struct_field_named(k.c, type, id) != INVALID_SYMBOL || member != nil && member.has_receiver {
			add_notef(k.c, NO_SPAN, "did you mean `self.%s`?", name)
			fix_unqualified(k.c, "self", name, span)
			return true
		}
	}
	if note_associated_member(k, id, span, types_only) {
		return true
	}
	owner := ""
	for scope := k.scope; scope != nil; scope = scope.parent {
		for type_id, symbol in scope.names {
			sym := symbol_of(k.c, symbol)
			if sym == nil || sym.kind != .Type || !type_is_enum(k.c, sym.type) || field_named(k.c, type_underlying(k.c, sym.type), id) == INVALID_SYMBOL {
				continue
			}
			if text := identifier_text(k.c, type_id); owner == "" || text < owner {
				owner = text
			}
		}
	}
	if owner != "" {
		add_notef(k.c, NO_SPAN, "a member of `%s` is `%s.%s`, or `.%s` where the type is known", owner, owner, name, name)
		fix_unqualified(k.c, owner, name, span)
	}
	return owner != ""
}

// `id` as what the enclosing `impl` associates with its type, which even its own
// procedures reach only through the type. A type position cannot select from a generic
// one, so its alias is declared beside the `impl` (design.md "Parametric aliases").
@(private = "file")
note_associated_member :: proc(k: ^Checker, id: Identifier_Id, span: Span, types_only: bool) -> bool {
	// A local declaration is resolved where it stands, which is in no block.
	subject := k.impl_type != INVALID_TYPE ? k.impl_type : k.body.subject
	member := symbol_of(k.c, find_member(k, subject, id))
	if member == nil || member.has_receiver {
		return false
	}
	name, owner := identifier_text(k.c, id), type_name(k.c, subject)
	template := symbol_of(k.c, type_of(k.c, subject).instance_of)
	if template != nil {
		owner = strings.concatenate({identifier_text(k.c, template.name), "(...)"}, context.temp_allocator)
	}
	if template != nil && types_only {
		add_notef(k.c, NO_SPAN, "`%s` is a member of `%s`, which cannot be selected from here; declare it beside the `impl`, with a `$` before each parameter, and write `%s(...)`", name, owner, name)
	} else {
		add_notef(k.c, NO_SPAN, "a member of `%s` is reached through it: `%s.%s`", owner, owner, name)
		if type_spelling_here(k, subject) != "" {
			fix_unqualified(k.c, owner, name, span)
		}
	}
	return true
}

// Number to text and back, which no conversion does.
note_text_conversion :: proc(k: ^Checker, found, target: Type_Id) {
	from_text := underlying_kind(k.c, found) in Type_Kinds{.String, .String_View, .Untyped_String}
	#partial switch underlying_kind(k.c, target) {
	case .Bool, .Int, .Float:
		if from_text {
			add_notef(k.c, NO_SPAN, "`core:strconv` reads a number from text, as in `strconv.parse_int(text)`")
		}
	case .String, .String_View:
		if type_is_numeric(k.c, found) || type_is_boolean(k.c, found) {
			add_notef(k.c, NO_SPAN, "`core:fmt` writes a value as text: `fmt.to_string(allocator, value)`")
		}
	}
}

// `T(value)` where Loke has another way to write what it asks for.
note_refused_conversion :: proc(k: ^Checker, found, target: Type_Id) {
	kind := underlying_kind(k.c, target)
	switch {
	case kind == .Bool:
		note_number_tested(k, found)
	case type_is_boolean(k.c, found) && (kind == .Int || kind == .Float):
		add_notef(k.c, NO_SPAN, "a number is chosen by the `bool`: `1 if value else 0`")
	case kind == .Struct:
		// The braces are not in the format string, where `{` is a directive.
		add_notef(k.c, NO_SPAN, "a value of its fields is written `%s%s`", type_name(k.c, target), "{...}")
	}
}

// The bundled packages that declare `name`, which another package reaches only
// through an import.
@(private = "file")
note_bundled_declaration :: proc(k: ^Checker, name: string, span: Span) -> bool {
	named := make([dynamic]string, context.temp_allocator)
	for bundled in bundled_packages(k.c) {
		if !declares(bundled, name) {
			continue
		}
		if binding := import_alias(k, bundled.path); binding != "" {
			add_notef(k.c, NO_SPAN, "did you mean `%s.%s`?", binding, name)
			fix_unqualified(k.c, binding, name, span)
			return true
		}
		append(&named, bundled.path)
	}
	if len(named) == 0 {
		return false
	}
	add_notef(
		k.c, NO_SPAN, "`%s`%s: `import \"%s\";` and then `%s.%s`",
		named[0], len(named) == 1 ? " declares it" : strings.concatenate({" and `", named[1], "` declare it"}, context.temp_allocator),
		named[0], last_path_name(named[0]), name,
	)
	for path in named {
		qualifier := strings.concatenate({last_path_name(path), "."}, context.temp_allocator)
		fix_import(k.c, span.file, path, Text_Edit{start_of(span), qualifier})
	}
	return true
}

// The name this file imports the bundled package `path` under, or "".
@(private = "file")
import_alias :: proc(k: ^Checker, path: string) -> string {
	for imported in package_of(k.c, k.pkg).imports {
		if imported.span.file == k.file && imported.alias != "" && package_of(k.c, imported.target).key == path {
			return imported.alias
		}
	}
	return ""
}

@(private = "file")
symbol_names_type :: proc(k: ^Checker, id: Symbol_Id) -> bool {
	if sym := symbol_of(k.c, id); sym == nil || sym.kind != .Type {
		return symbol_is_generic(k, id)
	}
	return true
}

// The nearest of what `type` holds by name: its fields, variants or members, and
// what the visible `impl` and `extend` blocks give it. `on_type` says that the name was
// selected from the type rather than from a value.
note_near_member :: proc(k: ^Checker, type: Type_Id, name: string, span: Span, on_type := false) {
	if info := type_of(k.c, type); info != nil && info.adapter_kind == .Indexed && name == ITERATION_ADAPTER_NAMES[.Reversed] {
		note_indexed_reversal(k, info.key)
		return
	}
	near := near_name(name)
	pkg := lookup_package(k)
	consider_members(k, &near, impl_member_table(k, .Impl, type, pkg))
	consider_members(k, &near, impl_member_table(k, .Extend, type, pkg))
	consider_fields(k, &near, type)
	if near.best != "" {
		note_near_name(k.c, near, span)
		return
	}
	kind := type_kind(k.c, type_underlying(k.c, type))
	if on_type && (kind == .Enum || kind == .Union) {
		note_near_field(k, type, name, span)
		return
	}
	if hint := container_spelling(kind, name); hint != "" {
		add_notef(k.c, NO_SPAN, "%s", hint)
		return
	}
	pkg_path := ""
	#partial switch kind {
	case .Union:
		if info := underlying_info(k.c, type); info.failure_designated {
			note_held_value(k.c, type)
		}
	case .Untyped_String, .String, .String_View:
		pkg_path = "core:strings"
	case .Array, .Slice, .Dynamic_Array:
		pkg_path = "core:slice"
	case .Int, .Float, .Untyped_Int, .Untyped_Float:
		pkg_path = "core:math"
	}
	if bundled, found := bundled_package_at(k.c, pkg_path); found && declares_procedure(bundled, name) {
		add_notef(k.c, NO_SPAN, "`%s` has it as a procedure: `%s.%s(...)`", pkg_path, last_path_name(pkg_path), name)
	}
}

// design.md "Iteration adapters": why `source.indexed()` has no `reversed()`, and the
// other order where the source has one. Its indices are those of the traversal, so it is
// offered with what it does (comments.md "Reversing and numbering a traversal").
@(private = "file")
note_indexed_reversal :: proc(k: ^Checker, source: Type_Id) {
	add_notef(k.c, NO_SPAN, "an indexed view only goes forward, as reversing it would need the last index first")
	if iteration_adapter_member(k, source, intern_identifier(k.c, ITERATION_ADAPTER_NAMES[.Reversed])) != INVALID_SYMBOL {
		add_notef(k.c, NO_SPAN, "`reversed().indexed()` goes backward, and numbers the last element 0")
	}
}

// Names the procedure of `core:math` that `%` on `lhs` and `rhs` asks for, by the name
// this file imports the package under. An unfixed constant takes the other operand's
// type, and two of them settle nothing.
note_float_remainder :: proc(k: ^Checker, lhs, rhs: Type_Id) {
	type := type_is_untyped(k.c, lhs) ? rhs : lhs
	name := type == TYPE_F64 ? "mod" : type == TYPE_F32 ? "mod_f32" : ""
	if name == "" {
		return
	}
	alias := import_alias(k, "core:math")
	if alias == "" {
		alias = "math"
	}
	add_notef(k.c, NO_SPAN, "`core:math` has the remainder of an `%s` division: `%s.%s(a, b)`", type_name(k.c, type), alias, name)
}

note_held_value :: proc(c: ^Compiler, type: Type_Id) {
	add_notef(
		c, NO_SPAN, "`or_else` or `or_return` takes out what the `%s` holds, and a `switch` tells its cases apart",
		type_name(c, type),
	)
}

// What Loke writes for the member `name` that another language gives a container
// of this kind, or "".
@(private = "file")
container_spelling :: proc(kind: Type_Kind, name: string) -> string {
	#partial switch kind {
	case .Array, .Slice, .Dynamic_Array, .Map, .String, .String_View, .Untyped_String:
	case:
		return ""
	}
	switch name {
	case "length", "size", "count":
		return "the element count, or a text's length in bytes, is `len()`"
	case "empty", "is_empty":
		return "a container is empty when `len() == 0`"
	case "enumerate":
		return INDEXED_SPELLING
	}
	#partial switch kind {
	case .String, .String_View, .Untyped_String:
		switch name {
		case "as_bytes", "to_bytes", "data":
			return "a text's bytes are borrowed, read-only, by `bytes()`"
		}
	case .Dynamic_Array:
		switch name {
		case "push", "push_back", "add":
			return "an element is added by `append(value)`"
		case "erase", "delete", "remove_at":
			return "an element is removed by `remove(index)`"
		}
	case .Map:
		switch name {
		case "put", "insert", "set", "add":
			return "an entry is written by `table[key] = value`"
		case "get", "lookup":
			return "a value is looked up by `find(key)`, or read by `table[key]` where the key is present"
		case "has", "has_key", "contains", "contains_key":
			return "a key is tested by `key in table`"
		case "delete", "erase":
			return "an entry is removed by `remove(key)`"
		}
	}
	return ""
}

// As `note_near_member`, where only a field, enum member, or variant can stand.
note_near_field :: proc(k: ^Checker, type: Type_Id, name: string, span: Span) {
	near := near_name(name)
	consider_fields(k, &near, type)
	if near.best != "" {
		note_near_name(k.c, near, span)
		return
	}
	info := underlying_info(k.c, type)
	if info == nil {
		return
	}
	names := info.variant_names
	if len(names) == 0 {
		names = make([]Identifier_Id, len(info.fields), context.temp_allocator)
		for id, index in info.fields {
			if sym := symbol_of(k.c, id); sym.kind != .Enum_Member && !member_is_visible(k, sym) {
				return
			} else {
				names[index] = sym.name
			}
		}
	}
	note_names(k, "it has", names)
}

// Every name there is to choose from, where they are few and none is near.
@(private = "file")
note_names :: proc(k: ^Checker, lead: string, ids: []Identifier_Id) {
	if len(ids) == 0 || len(ids) > RELATED_NAMES {
		return
	}
	names := make([]string, len(ids), context.temp_allocator)
	for id, index in ids {
		names[index] = identifier_text(k.c, id)
		if names[index] == "" || strings.index_byte(names[index], '$') >= 0 {
			return
		}
	}
	add_notef(k.c, NO_SPAN, "%s `%s`", lead, strings.join(names, "`, `", context.temp_allocator))
}

// `impl Stack(T)`, whose subject is a pattern that binds `T`.
note_unmarked_subject :: proc(k: ^Checker, call: ^Expr_Call) {
	edits := make([dynamic]Text_Edit, context.temp_allocator)
	for arg in call.args {
		if name, is_name := arg.value.(^Expr_Ident); is_name && lookup_symbol(k.scope, name.name_id) == INVALID_SYMBOL {
			append(&edits, Text_Edit{start_of(name.span), "$"})
		}
	}
	if len(edits) > 0 {
		add_notef(k.c, NO_SPAN, "a block for every instance of a generic type binds its parameters: `impl Name($T)`")
		add_fix(k.c, "Bind it with `$`", ..edits[:])
	}
}

// `++x;`, which is a sign written twice.
note_prefix_step :: proc(c: ^Compiler, e: Expr) {
	outer, signed := e.(^Expr_Unary)
	if !signed || outer.op != .Plus && outer.op != .Minus {
		return
	}
	inner, twice := outer.operand.(^Expr_Unary)
	if !twice || inner.op != outer.op {
		return
	}
	step := outer.op == .Plus ? " += 1" : " -= 1"
	place := expr_span(inner.operand)
	add_notef(c, NO_SPAN, outer.op == .Plus ? "one is added by `x += 1`" : "one is subtracted by `x -= 1`")
	add_fix(c, fmt.tprintf("Write `%s`", step[1:]), Text_Edit{Span{place.file, outer.span.lo, place.lo}, ""}, Text_Edit{end_of(place), step})
}

// What Loke writes for `name`, in lower case, which another language's library declares in
// the package it calls as the bundled one at `path`, or "".
@(private = "file")
package_spelling :: proc(path, name: string) -> string {
	switch path {
	case "core:fmt":
		switch name {
		case "printf", "printfln", "fprintf", "eprintf", "sprintf", "sprint", "sprintln", "format":
			return NO_FORMAT_STRING
		case "scan", "scanf", "scanln", "input", "readln", "read_line":
			return "`core:term` reads a line from the console: `term.read_line`"
		}
	case "core:os", "core:io":
		switch name {
		case "stdin", "stdout", "stderr":
			return "`core:term` has the console's streams: `term.stdin()`, `term.stdout()`, and `term.stderr()`"
		case "open", "create", "readfile", "read_file", "read_entire_file", "writefile", "write_file", "write_entire_file", "remove", "rename", "exists":
			return "files are in `core:fs`, as in `fs.read_text` and `fs.write_text`"
		case "getenv", "get_env", "lookup_env", "lookupenv":
			return "`core:os` reads an environment variable by `os.get_environment`"
		}
	case "core:strconv":
		switch name {
		case "atoi", "stoi", "parseint":
			return "a number is read from text by `strconv.parse_int(text)`"
		case "atof", "parsefloat", "parse_float":
			return "a number is read from text by `strconv.parse_f64(text)`"
		case "itoa", "formatint", "ftoa":
			return "`core:fmt` writes a value as text: `fmt.to_string(allocator, value)`"
		}
	}
	return ""
}

// `f;`, which names a procedure and does not run it.
note_uncalled_procedure :: proc(c: ^Compiler, e: Expr) {
	type := expr_base(e).type
	if type_kind(c, type) != .Proc || !written_as_place(e) {
		return
	}
	takes_none := len(type_of(c, type).parameters) == 0
	add_notef(c, NO_SPAN, "a procedure runs where it is called: `%s(%s)`", source_text(c, e), takes_none ? "" : "...")
	if takes_none {
		fix_followed(c, e, "()")
	}
}

// The nearest name `pkg` exports.
note_near_export :: proc(k: ^Checker, pkg: ^Package, name: string, span: Span) {
	if hint := package_spelling(pkg.key, strings.to_lower(name, context.temp_allocator)); hint != "" {
		add_notef(k.c, NO_SPAN, "%s", hint)
		return
	}
	near := near_name(name)
	related := make([dynamic]string, context.temp_allocator)
	for id, symbol in pkg.scope.names {
		if sym := symbol_of(k.c, symbol); sym != nil && sym.public && !symbol_is_test(sym) {
			exported := identifier_text(k.c, id)
			consider_name(&near, exported)
			if share_a_word(name, exported) {
				append(&related, exported)
			}
		}
	}
	if near.best != "" {
		note_near_name(k.c, near, span)
		return
	}
	if len(related) > 0 && len(related) <= RELATED_NAMES {
		slice.sort(related[:])
		add_notef(k.c, NO_SPAN, "`%s` declares `%s`", pkg.key, strings.join(related[:], "`, `", context.temp_allocator))
	}
	listed := false
	for bundled in bundled_packages(k.c) {
		listed ||= bundled.path == pkg.key
		// A procedure named by one plain word, `create`, is no sign of its package.
		if len(related) == 0 && declares(bundled, name) && (strings.contains_rune(name, '_') || !declares_procedure(bundled, name)) {
			add_notef(k.c, NO_SPAN, "`%s` declares a `%s`", bundled.path, name)
		}
	}
	if listed {
		dir, _ := strings.replace(pkg.key, ":", "/", 1, context.temp_allocator)
		add_notef(k.c, NO_SPAN, "`%s/%s`, beside the compiler, lists what it declares", dir, INTERFACE_FILE)
	}
}

// A report names at most this many declarations that share a word with the unknown one.
@(private = "file")
RELATED_NAMES :: 6

// Whether two names have one of their `_`-separated words in common.
@(private = "file")
share_a_word :: proc(a, b: string) -> bool {
	rest := a
	for word in strings.split_iterator(&rest, "_") {
		others := b
		for other in strings.split_iterator(&others, "_") {
			if strings.equal_fold(word, other) { return true }
		}
	}
	return false
}

// The nearest attribute that `pos` takes.
note_near_attribute :: proc(c: ^Compiler, name: Name, pos: Attr_Pos) {
	near := near_name(name.text)
	for candidate in ATTRIBUTE_NAMES {
		if spec, _ := attribute_spec(candidate); pos in spec.positions {
			consider_name(&near, candidate)
		}
	}
	note_near_name(c, near, name.span)
}

// The nearest parameter of the procedure a call named.
note_near_parameter :: proc(k: ^Checker, parameters: []Symbol_Id, name: string, span: Span) {
	near := near_name(name)
	names := make([dynamic]Identifier_Id, context.temp_allocator)
	for id in parameters {
		if sym := symbol_of(k.c, id); sym != nil {
			consider_name(&near, identifier_text(k.c, sym.name))
			append(&names, sym.name)
		}
	}
	if near.best != "" {
		note_near_name(k.c, near, span)
	} else {
		note_names(k, "it takes", names[:])
	}
}

@(private = "file")
consider_fields :: proc(k: ^Checker, near: ^Near_Name, type: Type_Id) {
	info := underlying_info(k.c, type)
	if info == nil {
		return
	}
	if info.kind == .Pointer {
		info = underlying_info(k.c, info.element)
	}
	if info != nil {
		consider_members(k, near, info.fields)
		for variant in info.variant_names {
			consider_name(near, identifier_text(k.c, variant))
		}
	}
}

@(private = "file")
consider_members :: proc(k: ^Checker, near: ^Near_Name, members: []Symbol_Id) {
	for id in members {
		// An enum's members have no visibility of their own.
		if sym := symbol_of(k.c, id); sym != nil && (sym.kind == .Enum_Member || member_is_visible(k, sym)) && sym.hook == .None {
			consider_name(near, identifier_text(k.c, sym.name))
		}
	}
}

// Where a value of type `given` cannot stand as `target`: how a union takes it, or
// how what a failable result holds is taken out. `e` is the value, where one is written.
note_wrapped_value :: proc(k: ^Checker, given, target: Type_Id, e: Expr = nil) {
	if type_is_union(k.c, target) {
		// `Shape.circle`, which without a payload is the procedure that takes one.
		if constructor, selected := e.(^Expr_Selector); selected && constructor.variant_union == target && type_kind(k.c, given) == .Proc {
			add_notef(k.c, NO_SPAN, "`%s` carries a payload: write `%s(value)`", source_text(k.c, e), source_text(k.c, e))
			return
		}
		info := underlying_info(k.c, target)
		found := -1
		for payload, index in info.variants {
			if payload == TYPE_VOID || !value_may_be(k.c, given, payload) {
				continue
			}
			if found >= 0 {
				return
			}
			found = index
		}
		if found >= 0 {
			name := union_variant_name(k.c, target, found)
			add_notef(k.c, NO_SPAN, "`%s` holds it as `.%s(value)`", type_name(k.c, target), name)
			if e != nil {
				fix_wrapped(k.c, e, fmt.tprintf(".%s(", name), ")")
			}
		}
		return
	}
	info := underlying_info(k.c, given)
	if !type_is_union(k.c, given) || !info.failure_designated {
		return
	}
	for payload, index in info.variants {
		if index != info.failure_variant && payload != TYPE_VOID && value_may_be(k.c, payload, target) {
			note_held_value(k.c, given)
			return
		}
	}
}

// Whether a value of type `given`, an unfixed constant's among them, may be a
// `target` as written.
@(private = "file")
value_may_be :: proc(c: ^Compiler, given, target: Type_Id) -> bool {
	#partial switch type_kind(c, given) {
	case .Untyped_Int, .Untyped_Rune:
		return type_is_numeric(c, target) || type_is_rune(c, target)
	case .Untyped_Float:
		return underlying_kind(c, target) == .Float
	case .Untyped_String:
		return underlying_kind(c, target) == .String || underlying_kind(c, target) == .String_View
	case .Untyped_Bool:
		return underlying_kind(c, target) == .Bool
	}
	return assignable(c, given, target)
}

// Whether an unfixed constant and a value of `target` are of one kind, so that only the
// constant's value may keep it from being a `target`. An enum's own error names what
// makes one of a number, and `nil`'s the zero of its target.
constant_kind_suits :: proc(c: ^Compiler, constant, target: Type_Id) -> bool {
	kind := type_kind(c, constant)
	if kind == .Untyped_Nil || type_is_enum(c, target) || value_may_be(c, constant, target) {
		return true
	}
	return kind == .Untyped_Float && (type_is_numeric(c, target) || type_is_rune(c, target))
}

// What two operands of different kinds need: arithmetic what a union holds, any other
// use the other side in the union's variant, and text its conversion or a call that joins.
note_operand_kinds :: proc(k: ^Checker, lhs, rhs: Expr, op: Token_Kind) {
	compares := comparison_operator(op)
	for pair in ([2][2]Expr{{lhs, rhs}, {rhs, lhs}}) {
		side, other := expr_base(pair[0]).type, expr_base(pair[1]).type
		note_uncalled(k, pair[0], default_type(k.c, other))
		switch {
		case type_is_union(k.c, side) && (compares || op == .Question):
			note_wrapped_value(k, other, side)
		case type_is_union(k.c, side):
			note_wrapped_value(k, side, default_type(k.c, other))
		case !type_is_utf8_text(k.c, default_type(k.c, side)):
		case compares:
			note_text_conversion(k, side, other)
		case op == .Plus && (type_is_numeric(k.c, other) || type_is_boolean(k.c, other)):
			add_notef(k.c, NO_SPAN, "`core:fmt` joins text and other values: `fmt.concat(allocator, text, value)`")
		}
	}
}

// Two operands of different number types, which meet only where one is converted: to the
// type that holds every value of the other, or else to either. A `distinct` type is
// converted from, not to, since it has none of the operators of what it wraps.
note_mixed_numbers :: proc(k: ^Checker, lhs, rhs: Expr, op: Token_Kind) {
	left, right := expr_base(lhs).type, expr_base(rhs).type
	if type_is_untyped(k.c, left) || type_is_untyped(k.c, right) || !type_is_numeric(k.c, left) || !type_is_numeric(k.c, right) {
		return
	}
	converts :: proc(c: ^Compiler, from, to: Type_Id, op: Token_Kind) -> bool {
		// A float converted to an integer loses what a mixed operation needs.
		return type_kind(c, to) != .Distinct && convertible(c, from, to) && (type_is_float(c, to) || !type_is_float(c, from)) &&
		       (op == .Question || comparison_operator(op) || builtin_operator_applies(c, op, to))
	}
	to_right, to_left := converts(k.c, left, right, op), converts(k.c, right, left, op)
	if to_right && to_left {
		if number_type_holds(k.c, right, left) {
			to_left = false
		} else if number_type_holds(k.c, left, right) {
			to_right = false
		}
	}
	first := fmt.tprintf("`%s(%s)`", type_name(k.c, right), source_excerpt(k.c, lhs))
	second := fmt.tprintf("`%s(%s)`", type_name(k.c, left), source_excerpt(k.c, rhs))
	switch {
	case to_right && to_left:
		add_notef(k.c, NO_SPAN, "a conversion is written: %s or %s", first, second)
	case to_right || to_left:
		add_notef(k.c, NO_SPAN, "a conversion is written: %s", to_right ? first : second)
	}
	if to_right {
		fix_converted(k, lhs, right)
	}
	if to_left {
		fix_converted(k, rhs, left)
	}
}

// Whether `type` is the one to convert a `given` to: a float of as many bits as any
// float, or an integer type with every value of the integer or rune type `given`.
@(private = "file")
number_type_holds :: proc(c: ^Compiler, type, given: Type_Id) -> bool {
	#partial switch underlying_kind(c, type) {
	case .Float:
		return !type_is_float(c, given) || type_bits(c, type) >= type_bits(c, given)
	case .Int:
		needed := type_bits(c, given)
		if type_signed(c, type) && !type_signed(c, given) {
			needed += 1
		}
		return type_bits(c, type) >= needed && (type_signed(c, type) || !type_signed(c, given))
	}
	return false
}

// A procedure where the value a call of it gives belongs.
note_uncalled :: proc(k: ^Checker, e: Expr, target: Type_Id) {
	if constructor, selected := e.(^Expr_Selector); selected && constructor.variant_union != INVALID_TYPE {
		return // `note_wrapped_value` says that the variant carries a payload
	}
	info := underlying_info(k.c, expr_base(e).type)
	if info == nil || info.kind != .Proc || info.result == INVALID_TYPE || !written_as_place(e) ||
	   !value_may_be(k.c, info.result, target) {
		return
	}
	takes := len(info.parameters) > 0
	add_notef(k.c, NO_SPAN, "this is the procedure itself; its result is `%s(%s)`", source_excerpt(k.c, e), takes ? "..." : "")
	if !takes {
		fix_followed(k.c, e, "()")
	}
}

// A number where only a `bool` can stand.
note_number_tested :: proc(k: ^Checker, type: Type_Id) {
	if type_is_integer(k.c, type) || type_is_float(k.c, type) {
		add_notef(k.c, NO_SPAN, "a number is compared, as in `value != 0`")
	}
}

// `value.name(...)`, where `name` is a procedure here that takes such a value first.
note_free_procedure :: proc(k: ^Checker, v: ^Expr_Selector, given: Type_Id) {
	sym := symbol_of(k.c, lookup_symbol(k.scope, name_identifier(k.c, v.name)))
	if sym == nil || sym.kind != .Proc || len(sym.params) == 0 {
		return
	}
	info := underlying_info(k.c, sym.proc_type)
	if info == nil || info.kind != .Proc {
		return
	}
	marker := ""
	if param_mode_at(info, 0) == .Inout {
		marker = "inout "
	}
	if marker == "" ? value_may_be(k.c, given, sym.params[0]) : given == sym.params[0] {
		more := len(sym.params) > 1 ? ", ..." : ""
		add_notef(
			k.c, sym.span, "`%s` is a procedure, not a method: it is called as `%s(%s%s%s)`",
			v.name.text, v.name.text, marker, source_excerpt(k.c, v.operand), more,
		)
	}
}

// How a type declared in this package gets an operator it lacks (design.md "Operator
// declarations"). A generic one's block binds its parameters, which this does not write.
note_own_operator :: proc(k: ^Checker, op: Token_Kind, type: Type_Id) {
	info := type_of(k.c, type)
	if info == nil || info.instance_of != INVALID_SYMBOL {
		return
	}
	declared := symbol_of(k.c, info.symbol)
	if declared == nil || declared.pkg != k.pkg || type_spelling_here(k, type) == "" {
		return
	}
	#partial switch op {
	case .Eq_Eq, .Lt, .Plus, .Minus, .Star, .Slash, .Percent:
	case:
		return
	}
	name, symbol := type_name(k.c, type), operator_text(op)
	#partial switch info.kind {
	case .Distinct:
		if builtin_operator_applies(k.c, op, info.element) {
			add_notef(k.c, NO_SPAN, "`delegate(%s);` in an `impl %s` block gives it the `%s` of `%s`", symbol, name, symbol, type_name(k.c, info.element))
		}
	case .Struct, .Union:
		result := comparison_operator(op) ? "bool" : name
		add_notef(
			k.c, NO_SPAN, "an `impl %s` block can declare it: `name :: operator(%s) proc(left, right: %s) -> %s %s`",
			name, symbol, name, result, "{ ... }",
		)
	}
}

// Which field keeps a record from being compared field by field.
note_incomparable_field :: proc(k: ^Checker, type: Type_Id) {
	info := underlying_info(k.c, type)
	if info == nil || info.kind != .Struct {
		return
	}
	for field in info.fields {
		if sym := symbol_of(k.c, field); !type_is_comparable(k.c, sym.type) {
			add_notef(k.c, NO_SPAN, "it is compared field by field, and `%s: %s` is not comparable", identifier_text(k.c, sym.name), type_name(k.c, sym.type))
			return
		}
	}
}

// The candidate nearest to `written`, or "": the fewest single letters added, left
// out, replaced, or swapped with a neighbour, then the first in byte order, so
// the order candidates come in decides nothing.
nearest_name :: proc(written: string, candidates: []string) -> string {
	near := near_name(written)
	for candidate in candidates {
		consider_name(&near, candidate)
	}
	return near.best
}

@(private = "file")
Near_Name :: struct {
	written, best: string,
	distance:      int,
}

@(private = "file")
NEAR_NAME_LIMIT :: 32

@(private = "file")
near_name :: proc(written: string) -> Near_Name {
	// A third of the letters may differ, so a short name has no near ones.
	return Near_Name{written = written, distance = min(len(written) / 3, 3)}
}

@(private = "file")
consider_name :: proc(near: ^Near_Name, candidate: string) {
	// A name the compiler made up holds a `$`.
	if candidate == near.written || len(candidate) > NEAR_NAME_LIMIT || strings.index_byte(candidate, '$') >= 0 {
		return
	}
	distance := strings.equal_fold(candidate, near.written) ? 0 : edit_distance(near.written, candidate, near.distance)
	if distance < near.distance || distance == near.distance && (near.best == "" || candidate < near.best) {
		near.best, near.distance = candidate, distance
	}
}

@(private = "file")
note_near_name :: proc(c: ^Compiler, near: Near_Name, span: Span) {
	if near.best != "" {
		add_notef(c, NO_SPAN, "did you mean `%s`?", near.best)
		fix_with(c, span, near.best)
	}
}

// The optimal string alignment distance of `a` and `b`, or `limit + 1` when it is
// more than `limit`.
@(private = "file")
edit_distance :: proc(a, b: string, limit: int) -> int {
	if abs(len(a) - len(b)) > limit || len(a) > NEAR_NAME_LIMIT || len(b) > NEAR_NAME_LIMIT {
		return limit + 1
	}
	// Two rows back is what a swap of neighbours reads.
	rows: [3][NEAR_NAME_LIMIT + 1]int
	for column in 0 ..= len(b) {
		rows[0][column] = column
	}
	for row in 1 ..= len(a) {
		current, above, before := &rows[row % 3], &rows[(row + 2) % 3], &rows[(row + 1) % 3]
		current[0] = row
		for column in 1 ..= len(b) {
			replaced := above[column - 1] + int(a[row - 1] != b[column - 1])
			current[column] = min(replaced, above[column] + 1, current[column - 1] + 1)
			if row > 1 && column > 1 && a[row - 1] == b[column - 2] && a[row - 2] == b[column - 1] {
				current[column] = min(current[column], before[column - 2] + 1)
			}
		}
	}
	return min(rows[len(a) % 3][len(b)], limit + 1)
}

// `path` from one of the directories above the importing file's, where a package is.
@(private = "file")
package_nearby :: proc(c: ^Compiler, path: string, at: Span) -> string {
	source := span_source(c, at)
	if source == nil {
		return ""
	}
	dir, tail := path_dir(source.path, context.temp_allocator), path
	for strings.has_prefix(tail, "../") { tail = tail[3:] }
	tail = strings.trim_prefix(tail, "./")
	for above in ([]string{"./", "../", "../../"}) {
		candidate := strings.concatenate({above, tail}, context.temp_allocator)
		if found := join_path({dir, candidate}, context.temp_allocator); is_source_directory(c, found) && len(package_sources(c, found)) > 0 {
			return candidate
		}
	}
	return ""
}

// The bundled package an import of the missing `path` may have meant: one with its
// last name, or with a name spelled nearly alike.
note_missing_import :: proc(c: ^Compiler, path: string, at: Span) {
	if strings.contains(path, ":") && !strings.has_prefix(path, "core:") {
		return
	}
	name := last_path_name(path)
	meant := strings.contains(path, ":") ? "" : package_nearby(c, path, at)
	if meant == "" && strings.has_prefix(path, ".") {
		note_imported_file(c, path, at)
		return
	}
	if meant == "" {
		meant = bundled_package_named(c, name)
	}
	if meant == "" {
		near := near_name(name)
		for bundled in bundled_packages(c) {
			best := near.best
			consider_name(&near, last_path_name(bundled.path))
			if near.best != best {
				meant = bundled.path
			}
		}
	}
	if meant == "" {
		note_imported_file(c, path, at)
	} else {
		add_notef(c, NO_SPAN, "did you mean `import \"%s\";`?", meant)
		if quote := strings.index_byte(span_text(c, at), '"'); quote >= 0 {
			lo := at.lo + u32(quote)
			fix_with(c, Span{at.file, lo, lo + u32(len(path)) + 2}, fmt.tprintf("\"%s\"", meant))
		}
	}
}

// An import that names a source file, with its extension or without.
@(private = "file")
note_imported_file :: proc(c: ^Compiler, path: string, at: Span) {
	source := span_source(c, at)
	if source == nil {
		return
	}
	file := strings.concatenate({strings.trim_suffix(path, ".loke"), ".loke"}, context.temp_allocator)
	if !os.is_file(join_path({path_dir(source.path, context.temp_allocator), file}, context.temp_allocator)) {
		return
	}
	add_notef(c, NO_SPAN, "`%s` is a file, and an import names the directory of a package", file)
	if !strings.contains_rune(strings.trim_prefix(file, "./"), '/') {
		add_notef(c, NO_SPAN, "the files of one directory are one package, which `lokec <directory>` builds together, and need no import of each other")
	}
}

@(private = "file")
last_path_name :: proc(path: string) -> string {
	return path[strings.last_index_any(path, ":/") + 1:]
}

@(private = "file")
declares :: proc(bundled: Bundled_Package, name: string, form := "") -> bool {
	return strings.contains(bundled.api, strings.concatenate({"\n", name, " :: ", form}, context.temp_allocator))
}

@(private = "file")
declares_procedure :: proc(bundled: Bundled_Package, name: string) -> bool {
	return declares(bundled, name, "proc")
}

@(private = "file")
bundled_package_at :: proc(c: ^Compiler, path: string) -> (Bundled_Package, bool) {
	for bundled in bundled_packages(c) {
		if bundled.path == path {
			return bundled, true
		}
	}
	return {}, false
}

// The import path of the bundled package named `name`, or "".
@(private = "file")
bundled_package_named :: proc(c: ^Compiler, name: string) -> string {
	for bundled in bundled_packages(c) {
		if last_path_name(bundled.path) == name {
			return bundled.path
		}
	}
	return ""
}

// A package in `core:`, by its import path, and the text of its interface file.
Bundled_Package :: struct {
	path, api: string,
}

// Those directly in the collection, and then those one level below. Read once, and
// only for a program that has something to report.
@(private = "file")
bundled_packages :: proc(c: ^Compiler) -> []Bundled_Package {
	if c.bundled_packages != nil {
		return c.bundled_packages
	}
	packages := make([dynamic]Bundled_Package, c.semantic_allocator)
	add_directories :: proc(c: ^Compiler, packages: ^[dynamic]Bundled_Package, dir, prefix: string) {
		entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
		slice.sort_by(entries, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
		for entry in entries {
			if entry.type == .Directory {
				api, _ := os.read_entire_file(join_path({dir, entry.name, INTERFACE_FILE}, context.temp_allocator), c.semantic_allocator)
				append(packages, Bundled_Package{strings.concatenate({prefix, entry.name}, c.semantic_allocator), string(api)})
			}
		}
	}
	if root, found := c.collections["core"]; found {
		add_directories(c, &packages, root, "core:")
		direct := len(packages)
		for index in 0 ..< direct {
			path := packages[index].path
			dir := join_path({root, last_path_name(path)}, context.temp_allocator)
			add_directories(c, &packages, dir, strings.concatenate({path, "/"}, context.temp_allocator))
		}
	}
	c.bundled_packages = packages[:]
	return c.bundled_packages
}
