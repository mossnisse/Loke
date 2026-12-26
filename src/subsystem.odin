// What the root package says about how its executable is linked: design.md
// "@(subsystem=<string>)" and "@(stack_size=N)".
package lokec

Subsystem :: enum {
	Console,
	Windows,
}

// The range of `@(stack_size=N)`. Windows reserves address space in units of the
// smallest.
MIN_STACK_SIZE :: 64 * 1024
MAX_STACK_SIZE :: 1024 * 1024 * 1024

// The root package's choices are read where the link needs them rather than
// kept on the compiler, so an incremental check has nothing to reset.
// Validation has already rejected a second or invalid value.

root_subsystem :: proc(c: ^Compiler) -> Subsystem {
	if found, written := root_attribute(c, "subsystem"); written {
		if text, valid := attribute_string_text(c, found.attribute); valid {
			subsystem, _ := parse_subsystem(text)
			return subsystem
		}
	}
	return .Console
}

// The bytes of stack the root package asks for, if it does.
root_stack_size :: proc(c: ^Compiler) -> (size: i64, written: bool) {
	found := root_attribute(c, "stack_size") or_return
	// `validate_stack_size` folded it.
	return bi_to_i64(c, expr_base(found.attribute.value).const_value.integer)
}

@(private = "file")
Root_Attribute :: struct {
	attribute: Attribute,
	file:      ^File,
}

// The first `@(name=...)` on a file of the root package.
@(private = "file")
root_attribute :: proc(c: ^Compiler, name: string) -> (found: Root_Attribute, written: bool) {
	if pkg := package_of(c, c.root_package); pkg != nil {
		for file in pkg.files {
			if attribute, has := find_attribute(file.attributes, name); has {
				return {attribute, file}, true
			}
		}
	}
	return
}

@(private = "file")
parse_subsystem :: proc(text: string) -> (subsystem: Subsystem, known: bool) {
	switch text {
	case "console": return .Console, true
	case "windows": return .Windows, true
	}
	return .Console, false
}

// design.md "@(subsystem=<string>)", "@(stack_size=N)": each once across the
// root package's files, and with a value the link can use. An imported package
// is `validate_root_only_attributes`' to reject.
validate_link_attributes :: proc(k: ^Checker, pkg: ^Package) {
	if pkg.id != k.c.root_package {
		return
	}
	for name in ([]string{"subsystem", "stack_size"}) {
		first := root_attribute(k.c, name) or_continue
		for file in pkg.files {
			if again, has := find_attribute(file.attributes, name); has && file != first.file {
				errorf(k.c, again.span, "L0753", "`@(%s)` is written on more than one file of the root package", name)
				add_notef(k.c, first.attribute.span, "the first is here")
			}
		}
		switch name {
		case "subsystem":
			// `validate_attribute_list` reported a value that is no string.
			text, valid := attribute_string_text(k.c, first.attribute)
			if _, known := parse_subsystem(text); valid && !known {
				errorf(k.c, first.attribute.span, "L0754", "`@(subsystem)` is `\"console\"` or `\"windows\"`, not `%q`", text)
			}
		case "stack_size":
			// Names in the value are looked up from the file that writes it.
			k.file, k.file_node = first.file.file, first.file
			validate_stack_size(k, first.attribute)
		}
	}
}

@(private = "file")
validate_stack_size :: proc(k: ^Checker, attribute: Attribute) {
	written, valid := attribute_integer(k, attribute, "a stack size", "L0759")
	if !valid {
		return
	}
	if size, fits := bi_to_i64(k.c, written); !fits || size < MIN_STACK_SIZE || size > MAX_STACK_SIZE {
		errorf(
			k.c, attribute.span, "L0759", "`@(stack_size=%s)` must be from %d (64 KiB) to %d (1 GiB) bytes",
			bi_text(k.c, written), MIN_STACK_SIZE, MAX_STACK_SIZE,
		)
	}
}
