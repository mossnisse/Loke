// Where a provider's region ends: what both control-flow walks call at a cleanup,
// `drop`, `move`, `exchange`, or assignment. Lifecycle records who is dead at each
// such point, under the same `Reset_Key`, and provenance reads it to check what
// the region backs.
package lokec

import "core:fmt"

// A local holding a provider ends its region when it is cleaned up, dropped,
// moved anywhere but a new local or a result, or assigned over; every owner the
// region backs must be dead by then (design.md "Allocators"). `node` is the
// written end, or for a cleanup, the jump running it or nil; `ends` names a
// written end for the diagnostic, and a cleanup, written nowhere, names its local.
@(private)
provider_region_end :: proc(graph: ^Flow_Graph, id: Symbol_Id, span: Span, node: rawptr, ends := "", path: []Proj_Step = nil) {
	if !provider_local(graph.k.c, id) {
		return
	}
	live, provenance := cleanup_reset_point(graph, node, id, span)
	// An unreachable exit ends nothing, and a consumed value has no region left.
	if !provenance || !live.reached || live.dead {
		return
	}
	prov_provider_use(graph, id, span)
	// A borrowed parameter's region is the caller's, and its owners are too.
	if root, rooted := graph.root_by_symbol[id]; !rooted || graph.roots[int(root)].kind != .Local {
		return
	}
	region := path == nil ? prov_provider_region(graph, id) : prov_provider_region_at(graph, id, path)
	named := ends != "" ? ends : provider_end_phrase(graph, "cleaning up", identifier_text(graph.k.c, symbol_of(graph.k.c, id).name))
	prov_reset(graph, region, span, true, nil, live, named, id, provider_end = true)
}

// A local or `move` parameter holding a provider by value, whose end can end a
// region. A view such as a `&mut` loop element owns nothing, so assigning through
// it replaces the provider in the storage it views (`place_direct_root`). Asked
// before an end is described, since most locals hold none.
@(private)
provider_local :: proc(c: ^Compiler, id: Symbol_Id) -> bool {
	sym := symbol_of(c, id)
	return sym != nil && sym.borrowed_binding == .None && provider_owner(c, sym)
}

// Whether this frame owns what a symbol holds, and it holds a provider: an
// ordinary parameter's providers are the caller's.
@(private = "file")
provider_owner :: proc(c: ^Compiler, sym: ^Symbol) -> bool {
	owned := sym.kind == .Var && sym.duration == .None || sym.kind == .Parameter && sym.mode == .Move
	return owned && type_carries_provider(c, sym.type)
}

// An end written on a place that is a whole `provider_local`, which it reports.
@(private = "file")
provider_ident_end :: proc(graph: ^Flow_Graph, place: Expr, node: rawptr, span: Span, verb: string) -> bool {
	ident, is_ident := place.(^Expr_Ident)
	if !is_ident || !provider_local(graph.k.c, ident.symbol) {
		return false
	}
	provider_region_end(graph, ident.symbol, span, node, provider_end_phrase(graph, verb, ident.name))
	return true
}

// A `move` out of a local ends what it holds, unless the move is into a new
// local or a result, which carries the region along.
@(private)
provider_move_end :: proc(graph: ^Flow_Graph, v: ^Expr_Move) {
	if graph.aliased_moves[v] {
		return
	}
	provider_ident_end(graph, v.value, v, v.span, "moving")
}

@(private)
provider_drop_end :: proc(graph: ^Flow_Graph, v: ^Expr_Call) {
	provider_ident_end(graph, v.bound[0], v, v.span, "dropping")
}

// `exchange` hands back the old value, which ends its region wherever it goes
// but a new local.
@(private)
provider_exchange_end :: proc(graph: ^Flow_Graph, v: ^Expr_Call) {
	if graph.aliased_moves[v] {
		return
	}
	provider_place_end(graph, v.bound[0], v, v.span, "exchanging")
}

// Assignment drops the destination's previous value (design.md "Assignment
// statements").
@(private)
provider_assign_end :: proc(graph: ^Flow_Graph, target: Expr) {
	if !provider_ident_end(graph, target, expr_base(target), expr_span(target), "assigning over") {
		provider_place_end(graph, target, expr_base(target), expr_span(target), "assigning", "into")
	}
}

// The local whose own storage a place is in, when that local holds providers by
// value; INVALID_SYMBOL for anything reached through a pointer or slice.
@(private)
provider_place_root :: proc(graph: ^Flow_Graph, place: Expr) -> Symbol_Id {
	root, _ := provider_place_owner(graph.k.c, place)
	return root
}

// `provider_place_root`, and whether the place is in its root variable's own
// storage at all, which a place in static storage is too.
@(private = "file")
provider_place_owner :: proc(c: ^Compiler, place: Expr) -> (root: Symbol_Id, direct: bool) {
	root, direct = place_direct_root(c, place)
	if sym := symbol_of(c, root); !direct || sym == nil || !provider_owner(c, sym) {
		root = INVALID_SYMBOL
	}
	return
}

// The variable a place is in the own storage of: a field or element path that
// never follows a pointer, a slice, or a binding viewing another owner's
// storage, and does follow a box to its payload. Not direct otherwise. Two walks
// look alike but differ in rule, so they stay apart: `place_root_symbol` in
// `ownership_forms.odin` names the variable a field or index path starts at,
// through pointers too and through no box, and `eval_frame_place` in
// `eval_stmt.odin` asks whether a place is an evaluator frame's own, through
// fields and fixed-array elements only.
@(private = "file")
place_direct_root :: proc(c: ^Compiler, place: Expr) -> (root: Symbol_Id, direct: bool) {
	#partial switch v in place {
	case ^Expr_Ident:
		sym := symbol_of(c, v.symbol)
		return v.symbol, sym == nil || sym.borrowed_binding == .None
	case ^Expr_Selector:
		if v.operand != nil && !type_is_pointer(c, expr_base(v.operand).type) {
			return place_direct_root(c, v.operand)
		}
	case ^Expr_Postfix:
		// A box's payload is part of the box (design.md "Owned values").
		if v.boxed {
			return place_direct_root(c, v.operand)
		}
	case ^Expr_Index:
		#partial switch underlying_kind(c, expr_base(v.operand).type) {
		case .Array, .Dynamic_Array, .Map:
			if len(v.bound) == 0 {
				return place_direct_root(c, v.operand)
			}
		}
	}
	return INVALID_SYMBOL, false
}

// Replacing or removing the providers at a place ends their regions: in a
// local's own storage, that local's; through a pointer or slice, any local's.
// Static storage is not followed.
@(private)
provider_place_end :: proc(graph: ^Flow_Graph, place: Expr, node: rawptr, span: Span, verb: string, preposition := "") {
	if !type_carries_provider(graph.k.c, prov_type(graph, place)) {
		return
	}
	root, direct := provider_place_owner(graph.k.c, place)
	if root != INVALID_SYMBOL {
		name := identifier_text(graph.k.c, symbol_of(graph.k.c, root).name)
		phrase := preposition == "" ? verb : fmt.aprintf("%s %s", verb, preposition, allocator = graph.alloc)
		// Only the providers at or under this place end.
		path: []Proj_Step
		if graph.mode != .Lifecycle {
			if _, place_path, ok := prov_place_of(graph, place); ok {
				path = place_path
			}
		}
		provider_region_end(graph, root, span, node, provider_end_phrase(graph, phrase, name), path)
		return
	}
	if !direct {
		provider_indirect_end(graph, node, span, verb)
	}
}

// A place behind a pointer or slice may be in any local holding providers that
// was ever lent mutably, so the regions of all of those in scope end here.
@(private = "file")
provider_indirect_end :: proc(graph: ^Flow_Graph, node: rawptr, span: Span, verb: string) {
	live, provenance := cleanup_reset_point(graph, node, INVALID_SYMBOL, span)
	if !provenance || !live.reached {
		return
	}
	// Which of these was lent is a carried fact, read when the reset materializes.
	owners := make([dynamic]Symbol_Id, graph.alloc)
	for id in live.owners {
		sym := symbol_of(graph.k.c, id)
		if sym == nil || !type_carries_provider(graph.k.c, sym.type) {
			continue
		}
		if root, rooted := graph.root_by_symbol[id]; rooted && graph.roots[int(root)].kind == .Local {
			append(&owners, id)
		}
	}
	if len(owners) == 0 {
		return
	}
	ends := fmt.aprintf("%s through a pointer or slice", verb, allocator = graph.alloc)
	prov_reset(graph, Prov_Reset_Indirect{owners[:]}, span, true, nil, live, ends, provider_end = true)
}

// What a call does to the providers of the container it operates on, none when it
// is no container operation, and whether it is a `try_` spelling.
@(private = "file")
provider_container_op :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> (effects: bit_set[Container_Op_Effect], fallible: bool) {
	sym := symbol_of(graph.k.c, v.resolution.chosen_overload)
	if sym == nil || sym.synth != .Container_Op || len(v.bound) == 0 {
		return
	}
	return CONTAINER_OP_EFFECTS[sym.container_op], container_member_is_fallible(graph.k.c, sym)
}

// A provider appended or inserted into a local container is stored there, so it
// carries its region along. A `try_` form that fails drops it instead (design.md
// "Container insertion"), so its move ends the region as any other does, and
// `provider_container_end` still stores it for the call that succeeds.
@(private)
provider_container_moves :: proc(graph: ^Flow_Graph, v: ^Expr_Call) {
	effects, fallible := provider_container_op(graph, v)
	if .Stores_Provider not_in effects || fallible || provider_place_root(graph, v.bound[0]) == INVALID_SYMBOL {
		return
	}
	for argument in v.bound[1:] {
		if argument != nil {
			mark_aliased_moves(graph, argument)
		}
	}
	for operand in v.variadic_pack {
		if !operand.spread {
			mark_aliased_moves(graph, operand.value)
		}
	}
}

@(private)
provider_container_end :: proc(graph: ^Flow_Graph, v: ^Expr_Call) {
	effects, _ := provider_container_op(graph, v)
	stores := .Stores_Provider in effects
	if .Drops_Provider in effects {
		// `try_insert` replaces an entry where the key is present.
		provider_place_end(graph, v.bound[0], v, v.span, stores ? "replacing an entry" : "removing", stores ? "of" : "from")
	}
	if !stores || graph.mode == .Lifecycle {
		return
	}
	if root := provider_place_root(graph, v.bound[0]); root != INVALID_SYMBOL {
		// An element sits at the container's one position: below the element step,
		// no field the element's providers sit at is one of the local's.
		_, container, _ := prov_place_of(graph, v.bound[0])
		element := prov_extend(graph, container, proj_wild())
		for argument in v.bound[1:] {
			if argument != nil {
				prov_merge_moved_providers(graph, root, prov_input_value(graph, argument), element)
			}
		}
		for operand in v.variadic_pack {
			if !operand.spread {
				prov_merge_moved_providers(graph, root, prov_input_value(graph, operand.value), element)
			}
		}
	}
}

@(private = "file")
provider_end_phrase :: proc(graph: ^Flow_Graph, verb, name: string) -> string {
	return graph.mode == .Lifecycle ? "" : fmt.aprintf("%s `%s`", verb, name, allocator = graph.alloc)
}

// The moves an initializer or a result takes whole, through composite literals
// and the payload of a box.
@(private)
mark_aliased_moves :: proc(graph: ^Flow_Graph, e: Expr) {
	#partial switch v in e {
	case ^Expr_Move:
		graph.aliased_moves[v] = true
	case ^Expr_Call:
		if sym := symbol_of(graph.k.c, v.resolution.symbol); sym != nil && sym.builtin == .Exchange {
			graph.aliased_moves[v] = true
		} else if payload := boxed_payload(graph.k.c, v); payload != nil {
			mark_aliased_moves(graph, payload)
		}
	case ^Expr_Composite:
		for element in v.elements {
			if element.value != nil {
				mark_aliased_moves(graph, element.value)
			}
		}
	}
}
