// Source-selected allocator and logger providers.
package lokec

import "core:strings"

Provider_Slot :: enum {
	Allocator,
	Logger,
}

Provider_Selection :: struct {
	path:        string,
	name:        string,
	selected:    bool,
	from_file:   ^File,
	span:        Span,
	pkg:         Package_Id,
	factory:     Symbol_Id,
	destination: Symbol_Id,
}

@(private = "file", rodata)
PROVIDER_SLOT_NAMES := [Provider_Slot]string {
	.Allocator = "allocator",
	.Logger    = "logger",
}

any_provider_selected :: proc(c: ^Compiler) -> bool {
	for slot in Provider_Slot {
		if c.providers[slot].selected {
			return true
		}
	}
	return false
}

// Reads provider attributes from the root package before import discovery.
collect_source_provider_defaults :: proc(c: ^Compiler, root: Package_Id) {
	for file in package_of(c, root).files {
		seen_in_file: [Provider_Slot]bool
		for attribute in file.attributes {
			slot, is_provider := source_provider_slot(attribute)
			if !is_provider {
				continue
			}
			if seen_in_file[slot] {
				continue // `validate_attribute_list` owns this diagnostic.
			}
			seen_in_file[slot] = true
			target, valid := attribute_string_text(c, attribute)
			if !valid {
				continue // Attribute shape validation owns malformed values.
			}
			if c.providers[slot].selected {
				errorf(
					c, attribute.span, "L0657",
					"the source default for the %s provider is selected more than once",
					PROVIDER_SLOT_NAMES[slot],
				)
				add_notef(c, c.providers[slot].span, "the first source default is here")
				continue
			}
			install_provider_selection(c, slot, target, attribute.span, file)
		}
	}
}

source_provider_slot :: proc(attribute: Attribute) -> (Provider_Slot, bool) {
	if len(attribute.path) != 1 {
		return .Allocator, false
	}
	switch attribute.path[0].text {
	case "default_allocator": return .Allocator, true
	case "default_logger":    return .Logger, true
	}
	return .Allocator, false
}

// design.md "Selecting a provider", "@(subsystem=<string>)": only the root
// package picks a provider or the subsystem, so an import cannot change either.
validate_root_only_attributes :: proc(k: ^Checker, pkg: ^Package, file: ^File) {
	if pkg.id == k.c.root_package {
		return
	}
	for attribute in file.attributes {
		_, is_provider := source_provider_slot(attribute)
		if is_provider || (len(attribute.path) == 1 && attribute.path[0].text == "subsystem") {
			errorf(
				k.c, attribute.span, "L0613",
				"`@(%s=...)` is only allowed on the root package clause",
				attribute.path[0].text,
			)
		}
	}
}

@(private = "file")
install_provider_selection :: proc(
	c: ^Compiler,
	slot: Provider_Slot,
	target: string,
	span: Span,
	from_file: ^File,
) {
	// Import paths may contain a colon, so the declaration follows the last one.
	split := strings.last_index_byte(target, ':')
	if split <= 0 || split == len(target) - 1 {
		errorf(
			c, span, "L0656",
			"the %s provider `%s` needs the form <package>:<name>",
			PROVIDER_SLOT_NAMES[slot], target,
		)
		return
	}
	c.providers[slot] = Provider_Selection {
		path      = target[:split],
		name      = target[split + 1:],
		selected  = true,
		from_file = from_file,
		span      = span,
	}
}

// design.md "Selecting a provider".
load_provider_packages :: proc(c: ^Compiler) {
	for slot in Provider_Slot {
		selection := &c.providers[slot]
		if !selection.selected {
			continue
		}
		// Match the resolution base of an import in the package-clause file.
		dir, why := resolve_import_path(c, selection.from_file, selection.path)
		switch why {
		case .Backslash:
			errorf(
				c, selection.span, "L0658",
				"the %s provider's package `%s` holds a `\\`, and a package path separates its elements with `/`",
				PROVIDER_SLOT_NAMES[slot], selection.path,
			)
			continue
		case .No_Collection:
			errorf(
				c, selection.span, "L0658",
				"the %s provider's package `%s` does not name a registered collection",
				PROVIDER_SLOT_NAMES[slot], selection.path,
			)
			continue
		case .Outside_Collection:
			errorf(
				c, selection.span, "L0658",
				"the %s provider's package `%s` leaves the `%s` collection",
				PROVIDER_SLOT_NAMES[slot], selection.path, collection_prefix(selection.path),
			)
			continue
		case .Ok:
		}
		selection.pkg, _ = load_package_dir(c, dir, selection.path, selection.span)
	}
}

// Runs after checking so conditional factory declarations have been selected.
resolve_provider_factories :: proc(k: ^Checker) {
	c := k.c
	for slot in Provider_Slot {
		selection := &c.providers[slot]
		if !selection.selected || selection.pkg == INVALID_PACKAGE {
			continue
		}
		wanted := provider_handle_type(k, slot, selection.span)
		if wanted == INVALID_TYPE {
			continue
		}
		symbol_id := package_symbol_named(c, package_of(c, selection.pkg), selection.name)
		sym := symbol_of(c, symbol_id)
		if sym == nil || !sym.public {
			errorf(
				c, selection.span, "L0658",
				"the %s provider `%s` names no public declaration in `%s`",
				PROVIDER_SLOT_NAMES[slot], selection.name, selection.path,
			)
			continue
		}
		sym = member_with_signature(k, symbol_id)
		if !provider_factory_shape(c, sym, wanted) {
			errorf(
				c, selection.span, "L0659",
				"the %s provider `%s:%s` is not a factory: it must be `proc() -> %s`",
				PROVIDER_SLOT_NAMES[slot], selection.path, selection.name, type_name(c, wanted),
			)
			continue
		}
		selection.factory = symbol_id
		// design.md "`@(deprecated=<string>)`": the startup call is a use.
		warn_deprecated_use(k, sym, selection.name, selection.span)
		if slot == .Logger {
			selection.destination = provider_logger_destination(k, wanted, selection.span)
		}
	}
}

@(private = "file")
provider_factory_shape :: proc(c: ^Compiler, sym: ^Symbol, wanted: Type_Id) -> bool {
	if sym.kind != .Proc || sym.generic || sym.has_receiver || sym.is_foreign ||
	   len(sym.params) != 0 || sym.result_inout || sym.result != wanted {
		return false
	}
	info := type_of(c, sym.proc_type)
	return info != nil && info.convention == ""
}

// Logger remains an ordinary library type rather than a compiler-owned type.
@(private = "file")
provider_handle_type :: proc(k: ^Checker, slot: Provider_Slot, span: Span) -> Type_Id {
	if slot == .Allocator {
		return TYPE_ALLOCATOR
	}
	if logger, found := package_type_named(k, standard_package(k.c, STD_LOG), "Logger"); found {
		return logger
	}
	errorf(
		k.c, span, "L0660",
		"selecting a logging provider needs `%s` in the build, which declares `Logger`",
		STD_LOG,
	)
	return INVALID_TYPE
}

@(private = "file")
provider_logger_destination :: proc(k: ^Checker, wanted: Type_Id, span: Span) -> Symbol_Id {
	symbol_id := package_symbol_named(k.c, standard_package(k.c, STD_LOG), "selected")
	sym := member_with_signature(k, symbol_id)
	// An `Option(Logger)`: a logger has no null state to mean "unselected".
	if sym != nil && sym.kind == .Var && !sym.immutable && option_payload(k.c, sym.type) == wanted {
		return symbol_id
	}
	errorf(
		k.c, span, "L0660",
		"selecting a logging provider needs `%s.selected` to be a writable global of type `Option(%s)`",
		STD_LOG, type_name(k.c, wanted),
	)
	return INVALID_SYMBOL
}
