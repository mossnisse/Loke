// Named constants that need an address share one read-only global per resolved
// symbol, and an untyped constant one per type it takes at a use. Generic
// specializations have distinct symbols and globals. The emitter names each
// global as it does every other (`emit_materialized_constants`).
package lokec

// `type` is set only for an untyped constant.
Materialized_Key :: struct {
	symbol: Symbol_Id,
	type:   Type_Id,
}

Materialized :: struct {
	key:    Materialized_Key,
	type:   Type_Id,
	value:  Const_Value,
}

// The symbol directly named by a constant expression.
constant_symbol_of :: proc(c: ^Compiler, e: Expr) -> Symbol_Id {
	base := expr_base(e)
	if base == nil || !base_is_const(base) {
		return INVALID_SYMBOL
	}
	id := INVALID_SYMBOL
	#partial switch v in e {
	case ^Expr_Ident:
		id = v.resolution.symbol
	case ^Expr_Selector:
		id = v.resolution.symbol
	}
	sym := symbol_of(c, id)
	return sym != nil && (sym.kind == .Const || sym.kind == .Enum_Member) ? id : INVALID_SYMBOL
}

// The named constant at the root of a selector or index chain. A selector may
// itself name a package's constant, so each step is tested before its operand.
constant_root_of :: proc(c: ^Compiler, e: Expr) -> (Expr, Symbol_Id) {
	step := e
	for {
		if symbol := constant_symbol_of(c, step); symbol != INVALID_SYMBOL {
			return step, symbol
		}
		#partial switch v in step {
		case ^Expr_Selector:
			step = v.operand
		case ^Expr_Index:
			step = v.operand
		case:
			return nil, INVALID_SYMBOL
		}
	}
}

@(private = "file")
materialized_key :: proc(c: ^Compiler, symbol: Symbol_Id, e: Expr) -> Materialized_Key {
	key := Materialized_Key{symbol = symbol}
	if type_is_untyped(c, symbol_of(c, symbol).type) {
		// The type stored, ahead of an implicit view of it on the same node.
		base := expr_base(e)
		key.type = base.view_from != INVALID_TYPE ? base.view_from : base.type
	}
	return key
}

// What the storage of `key` holds.
materialized_type :: proc(c: ^Compiler, key: Materialized_Key) -> Type_Id {
	return key.type != INVALID_TYPE ? key.type : symbol_of(c, key.symbol).type
}

// Registers the shared global for a place rooted in a named constant.
request_materialization :: proc(k: ^Checker, e: Expr) -> bool {
	root, symbol := constant_root_of(k.c, e)
	if symbol == INVALID_SYMBOL {
		return false
	}
	base := expr_base(root)
	// design.md "`type` and `typeid`": what holds a `type` has no storage to share, so
	// a part of it that has a runtime value, as a field descriptor's `name`, is a value.
	if base.type == TYPE_UNTYPED_NIL || compile_time_only_component(k.c, base.type) != INVALID_TYPE {
		return false
	}
	if !committing(k.c) {
		return true
	}
	key := materialized_key(k.c, symbol, root)
	if key in k.c.materialized {
		return true
	}
	// design.md "Materialization": the storage is read-only, and a synchronized
	// field changes through a `^`, so one there would fault on its first write.
	if field := synchronized_field_within(k.c, base.type); field != nil {
		errorf(
			k.c, expr_span(e), "L0705",
			"`%s` holds the synchronized field `%s`, which changes through a `^`, so this constant cannot be borrowed from read-only storage; declare it as a variable",
			type_name(k.c, base.type), identifier_text(k.c, field.name),
		)
		return true
	}
	entry := new(Materialized, k.c.semantic_allocator)
	entry.key = key
	entry.type = base.type
	entry.value = base.const_value
	k.c.materialized[key] = entry
	append(&k.c.materialized_order, entry)
	return true
}

materialization_of :: proc(c: ^Compiler, e: Expr) -> ^Materialized {
	symbol := constant_symbol_of(c, e)
	return symbol == INVALID_SYMBOL ? nil : materialized_entry(c, symbol, e)
}

// The global for `e`, a use of the constant `symbol`, if one is registered.
materialized_entry :: proc(c: ^Compiler, symbol: Symbol_Id, e: Expr) -> ^Materialized {
	return c.materialized[materialized_key(c, symbol, e)]
}

// The key of the storage `e` shares with every other use, when it names a
// constant directly.
materialized_key_of :: proc(c: ^Compiler, e: Expr) -> (key: Materialized_Key, named: bool) {
	symbol := constant_symbol_of(c, e)
	if symbol == INVALID_SYMBOL {
		return
	}
	return materialized_key(c, symbol, e), true
}

// A `@(synchronized)` field that a value of `type` holds inline, such as an
// `Atomic`'s `value`: what synchronizing operations write through a read-only
// `^`. With `borrowing`, only one that can hold a borrow: an atomic's, which an
// atomic operation stores, or a lock's, which its guard writes (design.md
// "Retaining a borrow"). With `owning`, only one that can hold an owner. Either
// also finds one in what the value owns, which is written as the value is.
synchronized_field_within :: proc(c: ^Compiler, type: Type_Id, borrowing := false, owning := false) -> ^Symbol {
	seen := make(Type_Walk, context.temp_allocator)
	return synchronized_field_walk(c, type, &seen, borrowing, owning)
}

@(private = "file")
synchronized_field_walk :: proc(c: ^Compiler, type: Type_Id, seen: ^Type_Walk, borrowing, owning: bool) -> ^Symbol {
	info := type_of(c, type)
	if type == INVALID_TYPE || info == nil || !type_walk_enter(seen, type, info) {
		return nil
	}
	#partial switch info.kind {
	case .Array:
		// design.md "Fixed arrays": an empty array holds no element.
		if info.count > 0 {
			return synchronized_field_walk(c, info.element, seen, borrowing, owning)
		}
	case .Box, .Dynamic_Array, .Map:
		// An empty constant's owner has no storage for one yet.
		if !borrowing && !owning {
			return nil
		}
		if found := synchronized_field_walk(c, info.key, seen, borrowing, owning); found != nil {
			return found
		}
		return synchronized_field_walk(c, info.element, seen, borrowing, owning)
	case .Distinct:
		return synchronized_field_walk(c, info.element, seen, borrowing, owning)
	case .Union:
		for variant in info.variants {
			if found := synchronized_field_walk(c, variant, seen, borrowing, owning); found != nil {
				return found
			}
		}
	case .Struct:
		// design.md "Shared ownership": a handle's payload is storage it owns, as a
		// box's is.
		if payload := shared_payload_type(c, type); payload != INVALID_TYPE {
			return borrowing || owning ? synchronized_field_walk(c, payload, seen, borrowing, owning) : nil
		}
		for field in info.fields {
			sym := symbol_of(c, field)
			if sym == nil {
				continue
			}
			if sym.synchronized && (!borrowing || type_carries_borrow(c, sym.type).any) && (!owning || type_is_managed(c, sym.type)) {
				return sym
			}
			if found := synchronized_field_walk(c, sym.type, seen, borrowing, owning); found != nil {
				return found
			}
		}
	}
	return nil
}
