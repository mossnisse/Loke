// Region providers: the token of each provider position a local's type fixes,
// the providers moved into a local, and a temporary provider's token; and the
// region a handle taken of a provider, named or reached through carriers, names
// (design.md "Allocator regions and region provenance").
package lokec

import "core:slice"

// One provider position in a local: a field path its type fixes, or the path
// of a container, union, or array whose providers share one token.
Provider_Path :: struct {
	key: []Proj_Step,
	bit: u64,
}

@(private)
prov_merge_parent :: proc(graph: ^Flow_Graph, id: Symbol_Id, set: Region_Set) {
	parent := graph.provider_parents[id]
	region_merge(&parent, set)
	graph.provider_parents[id] = parent
}

// Every token of one local. Past `REGION_LOCAL_LIMIT` the set is `crowded`, meaning "may
// be any of them".
@(private)
prov_provider_region :: proc(graph: ^Flow_Graph, id: Symbol_Id) -> Region_Set {
	out := Region_Set{}
	if !prov_provider_tokens(graph, id) {
		out.crowded = true
		return out
	}
	out.locals = graph.provider_bits[id]
	return out
}

// The tokens of the providers at or under `path` in a local, or containing it,
// whether its type fixes them there or they were moved in there.
@(private)
prov_provider_region_at :: proc(graph: ^Flow_Graph, id: Symbol_Id, path: []Proj_Step) -> Region_Set {
	out := Region_Set{}
	if !prov_provider_tokens(graph, id) {
		out.crowded = true
		return out
	}
	key := provider_key(path)
	for position in graph.provider_paths[id] {
		if provider_keys_overlap(position.key, key) { out.locals |= position.bit }
	}
	for moved in graph.provider_moved[id] {
		if provider_keys_overlap(moved.key, key) { out.locals |= moved.bit }
	}
	return out
}

// Where in a local a provider at `path` sits: its field prefix. A container,
// union, or array shares one position among its elements.
@(private = "file")
provider_key :: proc(path: []Proj_Step) -> []Proj_Step {
	for step, index in path {
		if step.kind != .Field {
			return path[:index]
		}
	}
	return path
}

// Whether one provider position holds the other, or is held in it.
@(private = "file")
provider_keys_overlap :: proc(a, b: []Proj_Step) -> bool {
	return paths_nest(a, b)
}

// The tokens of every provider moved into a local, wherever it sits.
@(private = "file")
prov_moved_tokens :: proc(graph: ^Flow_Graph, id: Symbol_Id) -> u64 {
	bits: u64
	for moved in graph.provider_moved[id] {
		bits |= moved.bit
	}
	return bits
}

// Gives a local one token per provider position on first use, so every token
// exists before any reset or handle reads it. False when the bits run out.
@(private = "file")
prov_provider_tokens :: proc(graph: ^Flow_Graph, id: Symbol_Id) -> bool {
	if _, found := graph.provider_bits[id]; found {
		return true
	}
	positions := make([dynamic]Provider_Path, 0, 1, graph.alloc)
	if sym := symbol_of(graph.k.c, id); sym != nil {
		prov_provider_positions(graph, sym.type, nil, 0, &positions)
	}
	if len(positions) == 0 {
		append(&positions, Provider_Path{})
	}
	if len(graph.provider_symbols) + len(positions) > REGION_LOCAL_LIMIT {
		return false
	}
	bits := prov_moved_tokens(graph, id)
	for &position in positions {
		position.bit = u64(1) << u64(len(graph.provider_symbols))
		append(&graph.provider_symbols, id)
		bits |= position.bit
	}
	graph.provider_paths[id] = positions[:]
	graph.provider_bits[id] = bits
	return true
}

@(private = "file")
prov_provider_positions :: proc(graph: ^Flow_Graph, type: Type_Id, prefix: []Proj_Step, depth: int, out: ^[dynamic]Provider_Path) {
	c := graph.k.c
	if !type_carries_provider(c, type) {
		return
	}
	info := underlying_info(c, type)
	if type_is_region_provider(c, type) || info == nil || info.kind != .Struct || type_is_shared_handle(c, type) || depth >= CARRIER_DEPTH {
		append(out, Provider_Path{key = prefix})
		return
	}
	for field in info.fields {
		if sym := symbol_of(c, field); sym != nil {
			prov_provider_positions(graph, sym.type, prov_extend(graph, prefix, proj_field(int(sym.index))), depth + 1, out)
		}
	}
}

// Ending a provider reads its control block, which a fixed arena keeps in the
// caller's buffer, so the buffer stays borrowed until then — and with it, until
// every owner the region backs is gone, since those must end first.
@(private)
prov_provider_use :: proc(graph: ^Flow_Graph, id: Symbol_Id, span: Span) {
	sources := make([dynamic]int, 0, 1, graph.alloc)
	if slot, is_carrier := prov_slot_for_symbol(graph, id); is_carrier {
		append(&sources, slot)
	}
	for slot in prov_content_slots(graph, id) {
		if type_is_region_provider(graph.k.c, graph.prov_slots[slot].content_type) {
			append(&sources, slot)
		}
	}
	if len(sources) > 0 {
		prov_emit(graph, Prov_Event{kind = .Live, sources = sources[:], span = span})
	}
}

// design.md "Allocators": the providers a value moved out of locals carries,
// through composite literals, `exchange`, `unsafe.take`, and `box`, each keyed by
// where in the value it sits, so that moving the value into a local puts each
// token at its own field there and a sibling field keeps none of it.
@(private)
prov_moved_providers :: proc(graph: ^Flow_Graph, id: Value_Id) -> []Provider_Path {
	source: Value_Id
	#partial switch form in prov_value(graph, id).form {
	case Prov_Form_Move:
		source = form.operand
	case Prov_Form_Call:
		v, bound := form.call, prov_bound_values(form)
		if builtin_moves_out_first(symbol_of(graph.k.c, v.resolution.symbol), len(bound)) {
			source = bound[0]
		} else if boxed_payload(graph.k.c, v) != nil {
			// A box is one position: its payload's fields are not the local's.
			return prov_rekey_providers(graph, prov_moved_providers(graph, bound[0]), prov_extend(graph, nil, proj_wild()))
		}
	case Prov_Form_Composite:
		out := make([dynamic]Provider_Path, graph.alloc)
		value := prov_value(graph, id)
		composite, _ := value.origin.(^Expr_Composite)
		for element, index in form.elements {
			if element == 0 { continue }
			// An element whose field is not known may be at any position.
			prefix := prov_extend(graph, nil, proj_wild())
			if composite != nil {
				prefix, _ = prov_element_prefix(graph, composite, value.type, index)
			}
			append(&out, ..prov_rekey_providers(graph, prov_moved_providers(graph, element), prefix))
		}
		return out[:]
	}
	// Only the providers at the place moved from go with it: a sibling field keeps
	// its own token.
	if source == 0 { return nil }
	root, path, ok := prov_value_place_of(graph, source)
	if !ok || graph.roots[int(root)].kind != .Local { return nil }
	symbol := graph.roots[int(root)].symbol
	// Moving a local's providers is a use of its tokens, which may not exist yet.
	// Past `REGION_LOCAL_LIMIT` they never will, and every region read of the local
	// is crowded, which overlaps any end of what it is moved into, so it carries none.
	if !prov_provider_tokens(graph, symbol) { return nil }
	key := provider_key(path)
	out := make([dynamic]Provider_Path, graph.alloc)
	take := proc(out: ^[dynamic]Provider_Path, held: Provider_Path, key: []Proj_Step) {
		if !provider_keys_overlap(held.key, key) { return }
		// What sat below the place moved keeps its place in the value; what held the
		// place, as a container of providers, is the whole value.
		below: []Proj_Step
		if len(held.key) > len(key) { below = held.key[len(key):] }
		append(out, Provider_Path{key = below, bit = held.bit})
	}
	for position in graph.provider_paths[symbol] { take(&out, position, key) }
	for moved in graph.provider_moved[symbol] { take(&out, moved, key) }
	return out[:]
}

// `moved`, read as held at `prefix`. A prefix past a field path, as a box's or an
// array element's, puts them all at the position holding it.
@(private = "file")
prov_rekey_providers :: proc(graph: ^Flow_Graph, moved: []Provider_Path, prefix: []Proj_Step) -> []Provider_Path {
	out := make([]Provider_Path, len(moved), graph.alloc)
	for held, index in moved {
		out[index] = Provider_Path{key = provider_key(prov_concat_path(graph, prefix, held.key)), bit = held.bit}
	}
	return out
}

// A provider moved into a local's existing storage, at `path` in it, joins that
// local's tokens there.
@(private)
prov_merge_moved_providers :: proc(graph: ^Flow_Graph, root: Symbol_Id, value: Value_Id, path: []Proj_Step = nil) {
	prov_effect_scope(graph, prov_effect_active(graph), Prov_Effect_Move_Provider{root, value, prov_effect_copy(graph, path)})
	moved := prov_moved_providers(graph, value)
	if len(moved) == 0 {
		return
	}
	existing := prov_provider_region(graph, root)
	if existing.crowded {
		return // already "may be any of them"
	}
	bits := prov_add_moved_providers(graph, root, prov_rekey_providers(graph, moved, path))
	graph.provider_bits[root] = existing.locals | bits
	if set, found := graph.region_of[root]; found && type_is_region_provider(graph.k.c, symbol_of(graph.k.c, root).type) {
		set.locals |= bits
		graph.region_of[root] = set
	}
}

// A local declared from a value carrying moved providers holds each at its own
// position, whether or not the local's own tokens exist yet.
@(private)
prov_declare_moved_providers :: proc(graph: ^Flow_Graph, id: Symbol_Id, value: Value_Id) {
	moved := prov_moved_providers(graph, value)
	if len(moved) == 0 {
		return
	}
	bits := prov_add_moved_providers(graph, id, moved)
	if existing, found := graph.provider_bits[id]; found {
		graph.provider_bits[id] = existing | bits
	}
}

// Records `moved` among a local's moved-in providers, and returns their tokens.
@(private)
prov_add_moved_providers :: proc(graph: ^Flow_Graph, root: Symbol_Id, moved: []Provider_Path) -> u64 {
	bits: u64
	held := make([dynamic]Provider_Path, 0, len(graph.provider_moved[root]) + len(moved), graph.alloc)
	append(&held, ..graph.provider_moved[root])
	outer: for added in moved {
		bits |= added.bit
		for &known in held {
			if prov_same_path(known.key, added.key) {
				known.bit |= added.bit
				continue outer
			}
		}
		append(&held, Provider_Path{key = slice.clone(added.key, graph.alloc), bit = added.bit})
	}
	graph.provider_moved[root] = held[:]
	return bits
}

// The name of the one local region a set names, or "".
prov_region_name :: proc(graph: ^Flow_Graph, set: Region_Set) -> string {
	if set.crowded {
		return ""
	}
	found := ""
	for id, index in graph.provider_symbols {
		if set.locals & (u64(1) << u64(index)) == 0 {
			continue
		}
		name := ""
		if sym := symbol_of(graph.k.c, id); sym != nil {
			name = identifier_text(graph.k.c, sym.name)
		}
		if found != "" && found != name {
			return ""
		}
		found = name
	}
	return found
}

// The first parameter of this body `set` arrived through, or nil.
prov_received_through :: proc(graph: ^Flow_Graph, set: Region_Set) -> ^Symbol {
	params := set.params
	index := next_region_param(&params) or_else len(graph.param_symbols)
	return index < len(graph.param_symbols) ? symbol_of(graph.k.c, graph.param_symbols[index]) : nil
}

// The region an `arena.allocator()` names; unknown unless the receiver is a
// named provider.
@(private)
prov_handle_region :: proc(graph: ^Flow_Graph, v: ^Expr_Call, receiver: Value_Id) -> (Region_Set, bool) {
	// `x.allocator()`: the provider backing `x`.
	if call_container_op(graph.k.c, v) == .Allocator && len(v.bound) > 0 {
		return prov_result_region(graph, receiver), true
	}
	if call_provider_op(graph.k.c, v) != .Handle || len(v.bound) == 0 {
		return Region_Set{}, false
	}
	if prov_value(graph, receiver).temporary {
		return prov_temp_provider_region(graph, v), true
	}
	return prov_provided_region(graph, receiver), true
}

// The regions the providers `id` holds provide, as `x.allocator()` names for a
// provider `x`: a local's tokens, what a parameter received, or what a carrier
// leads to; unknown unless they are named ones.
@(private)
prov_provided_region :: proc(graph: ^Flow_Graph, id: Value_Id) -> Region_Set {
	c := graph.k.c
	value := prov_value(graph, id)
	by_place := true
	if ident, is_ident := value.form.(Prov_Form_Symbol); is_ident {
		sym := symbol_of(c, ident.symbol)
		set, found := graph.region_of[ident.symbol]
		if found && (type_is_region_provider(c, value.type) || sym != nil && sym.kind == .Parameter) {
			return set
		}
		// A local record holding a provider is in its parent's region, which it
		// does not provide, so its place names the tokens. A binding reaches its
		// provider through a carrier.
		by_place = found || provider_local(c, ident.symbol)
	}
	if root, path, ok := prov_root_place(graph, value.place); ok && by_place {
		// A provider inside a local record or container: the token of its position.
		if descriptor := graph.roots[int(root)]; descriptor.kind == .Local && descriptor.symbol != INVALID_SYMBOL {
			return prov_provider_region_at(graph, descriptor.symbol, path)
		}
		// One inside a parameter, as `pool.arena`: what that received.
		symbol := graph.roots[int(root)].symbol
		if sym := symbol_of(c, symbol); sym != nil && sym.kind == .Parameter && symbol in graph.region_of {
			return graph.region_of[symbol]
		}
	}
	if set, known := prov_provider_through_carrier(graph, id); known {
		return set
	}
	return Region_Set{unknown = true}
}

// A provider reached through a carrier, when that names one: what a local pointer
// points at, a call's `inout` result, or what a call's result points at, which for
// a handle's `get()` is the handle, whose end ends the provider (design.md "Shared
// ownership"). What a received carrier reaches is its argument's, which the
// parameter's position names.
@(private = "file")
prov_provider_through_carrier :: proc(graph: ^Flow_Graph, id: Value_Id) -> (Region_Set, bool) {
	value := prov_value(graph, id)
	// design.md "`inout` results": a place a call names is in what it was lent.
	aliases, in_result := prov_inout_result_places(graph, id)
	carrier := id
	if base, indirect := value.place.base.(Value_Id); indirect { carrier = base }
	if !in_result {
		if !prov_type_is_view_carrier(graph.k.c, prov_value(graph, carrier).type) { return {}, false }
		aliases = prov_value_aliases(graph, carrier)
	}
	if len(aliases) == 0 { return {}, false }
	set := Region_Set{}
	// A place reached through the carrier is that part of what it views.
	viewed := value.type
	if carrier == id && !in_result { viewed = underlying_info(graph.k.c, value.type).element }
	below := value.place.path if carrier != id else nil
	for alias in aliases {
		at := alias
		at.at = prov_concat_path(graph, alias.at, below)
		if !prov_merge_provider_viewed(graph, at, viewed, &set, 0) { return {}, false }
	}
	return set, true
}

// Merges the regions of the providers a value of type `viewed` at `alias` reaches: those
// it owns, and those the carriers it holds point at, as the elements of a `[]^mut Arena`
// do, or an arena beside a pointer to another. False when one of them names no provider
// this body knows.
@(private = "file")
prov_merge_provider_viewed :: proc(graph: ^Flow_Graph, alias: Written_Alias, viewed: Type_Id, set: ^Region_Set, depth: int) -> bool {
	c := graph.k.c
	if alias.target == 0 || depth >= CARRIER_DEPTH { return false }
	// Named apart: asking may add the root.
	root := prov_root_for_storage(graph, alias.target)
	descriptor := graph.roots[int(root)]
	holder := symbol_of(c, descriptor.symbol)
	if holder != nil && holder.kind == .Parameter {
		received, seeded := graph.region_of[descriptor.symbol]
		if !seeded || !prov_type_is_view_carrier(c, holder.type) && !param_mode_is_pointer(holder.mode) { return false }
		region_merge(set, received)
		return true
	}
	named := false
	for carrier in carrier_shape(c, viewed) {
		if !prov_view_reaches_provider(c, carrier.type) { continue }
		held := prov_written_aliases_of(graph, alias.target, prov_concat_path(graph, alias.at, carrier.steps))
		if len(held) == 0 { return false }
		element := underlying_info(c, carrier.type).element
		for loaded in held {
			if !prov_merge_provider_viewed(graph, loaded, element, set, depth + 1) { return false }
		}
		named = true
	}
	if type_carries_provider(c, viewed) {
		if descriptor.kind != .Local || holder == nil || holder.kind != .Var { return false }
		region_merge(set, prov_provider_region_at(graph, descriptor.symbol, alias.at))
		named = true
	}
	return named
}

// The regions of the providers a carrier argument reaches, which a callee naming its
// parameter's region may have drawn from: unknown when the carrier names no one of them.
@(private)
prov_provider_viewed_by :: proc(graph: ^Flow_Graph, id: Value_Id) -> Region_Set {
	c := graph.k.c
	type := prov_value(graph, id).type
	if !prov_view_reaches_provider(c, type) {
		return {}
	}
	if set, known := prov_provider_through_carrier(graph, id); known {
		return set
	}
	return Region_Set{unknown = true}
}

// Whether a carrier views a provider, directly or through a carrier held in what it
// views, at any place there. A shape cut short may hold anything, so it may reach one.
@(private = "file")
prov_view_reaches_provider :: proc(c: ^Compiler, type: Type_Id) -> bool {
	if cached, found := c.view_reaches_provider[type]; found {
		return cached
	}
	visited := make(map[Type_Id]bool, 8, context.temp_allocator)
	reaches := prov_view_reach_walk(c, type, &visited)
	c.view_reaches_provider[type] = reaches
	return reaches
}

@(private = "file")
prov_view_reach_walk :: proc(c: ^Compiler, type: Type_Id, visited: ^map[Type_Id]bool) -> bool {
	if visited[type] || !prov_type_is_view_carrier(c, type) {
		return false
	}
	visited[type] = true
	viewed := underlying_info(c, type).element
	if type_carries_provider(c, viewed) {
		return true
	}
	for carrier in carrier_shape(c, viewed) {
		if .Width in carrier.precision || .Depth in carrier.precision || prov_view_reach_walk(c, carrier.type, visited) {
			return true
		}
	}
	return false
}

Temp_Provider :: struct {
	bit:  u64,
	span: Span,
}

// design.md "Allocator regions and region provenance": a temporary provider is
// a local region that ends with its statement, so its handle gets a token of
// its own, ended there. Unknown once the tokens run out.
@(private = "file")
prov_temp_provider_region :: proc(graph: ^Flow_Graph, v: ^Expr_Call) -> Region_Set {
	set := Region_Set{}
	bit, found := graph.temp_provider_bits[v]
	if !found {
		if len(graph.provider_symbols) >= REGION_LOCAL_LIMIT {
			set.unknown = true
			return set
		}
		bit = u64(1) << u64(len(graph.provider_symbols))
		append(&graph.provider_symbols, INVALID_SYMBOL)
		graph.temp_provider_bits[v] = bit
	}
	set.locals = bit
	return set
}

@(private)
prov_temp_provider_end :: proc(graph: ^Flow_Graph, provider: Temp_Provider, live: Reset_Liveness) {
	set := Region_Set{}
	set.locals = provider.bit
	prov_reset(graph, set, provider.span, true, nil, live, ends = "this temporary allocator, which ends with its statement,", provider_end = true)
}
