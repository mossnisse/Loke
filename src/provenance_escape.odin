// What a store or a call lets escape: a borrow stored where it outlives the
// statement, an owner stored beyond the region backing it, and the regions a call
// writes or a moved owner leaves (design.md "Allocator regions and region
// provenance").
package lokec

import "core:fmt"
import "core:slice"

// A borrow stored where it outlives the statement, resolved as a place so fields,
// elements, and writes through an alias are all seen. A place reached through
// carriers retains where its store read them (`prov_retain_into`).
@(private)
prov_retain_escape :: proc(graph: ^Flow_Graph, target: Expr, sources: []int, span: Span) {
	if root, _, ok := prov_place_of(graph, target); ok {
		prov_retain_root(graph, root, sources, span)
	}
}

// `prov_retain_escape` for a place whose root its caller has found. Only a store
// through a read-only borrow needs its `path` (`retain_kind_for_place`).
@(private)
prov_retain_root :: proc(graph: ^Flow_Graph, root: Root_Id, sources: []int, span: Span, path: []Proj_Step = nil) {
	if len(sources) == 0 {
		return
	}
	// A view binding retains in the storage it names.
	if through := prov_root_view(graph, root); len(through) > 0 {
		prov_retain_into(graph, through, sources, span)
		return
	}
	descriptor := graph.roots[int(root)]
	into := retain_kind_for_place(graph.k.c, descriptor, path)
	if into == .None {
		return
	}
	prov_emit(graph, Prov_Event {
		kind    = .Retain,
		span    = span,
		sources = sources,
		root    = root,
		retain  = into,
		verb    = descriptor.name,
	})
}

// design.md "Retaining a borrow": a borrow stored into what the carriers
// `through` may name. A store through carriers passes the ones it read
// (`prov_read_through_carrier`): the carrier whose pointee holds the place, as
// `b` in `p^.b^.value`, or a call's result, not the outermost. `carried` is the type of
// what is stored, where it is known.
@(private)
prov_retain_into :: proc(graph: ^Flow_Graph, through, sources: []int, span: Span, carried := INVALID_TYPE) {
	if len(through) > 0 && len(sources) > 0 {
		prov_emit(graph, Prov_Event{kind = .Retain, span = span, sources = sources, root = NO_ROOT, into = through, carried = carried})
	}
}

// The last carrier crossed on the way to this place. Loading a carrier from
// that storage is a separate step from finding the storage itself.
@(private)
prov_place_carrier :: proc(graph: ^Flow_Graph, place: Value_Id) -> Value_Id {
	carrier, _ := prov_value(graph, place).place.base.(Value_Id)
	return carrier
}

// The slots holding a carrier value, without reading it.
@(private)
prov_carrier_slots :: proc(graph: ^Flow_Graph, e: Expr) -> []int {
	if ident, is_ident := e.(^Expr_Ident); is_ident {
		if slot, is_carrier := prov_slot_for_symbol(graph, ident.symbol); is_carrier {
			return prov_one(graph, slot)
		}
	}
	if root, path, ok := prov_place_of(graph, e); ok {
		return prov_content_at(graph, root, path)
	}
	// Behind a carrier (`p^.view`, `d[0].view`): the slots of that carrier.
	if carrier := prov_place_carrier(graph, prov_input_value(graph, e)); carrier != 0 {
		return prov_carrier_slots(graph, prov_value(graph, carrier).origin)
	}
	return nil
}

// An owner backed by a region the procedure received may not be returned,
// assigned to `static`, `thread_local`, or file-scope storage (design.md).
@(private)
prov_region_escape :: proc(graph: ^Flow_Graph, target: Expr, value: Value_Id, source: []Proj_Step, copies: bool) {
	prov_event(graph, Prov_Event_Region_Escape{prov_input_value(graph, target), value, slice.clone(source, graph.alloc), copies, place_root_symbol(target)})
}

// Escape checks use the same copied fields as a store, without including facts
// from later assignments to the destination (design.md "Allocator regions and region provenance").
@(private)
prov_copied_owner_region :: proc(graph: ^Flow_Graph, value: Value_Id, source: []Proj_Step, copies: bool, allocator: Region_Set) -> Region_Set {
	owned := Region_Set{}
	if value == 0 { return owned }
	for field in prov_result_region_fields(graph, value, prov_value(graph, value).type, source, copies, allocator) {
		if !field.handle { region_merge(&owned, field.region) }
	}
	return owned
}

@(private)
prov_region_escape_set :: proc(graph: ^Flow_Graph, target: Value_Id, region: Region_Set, owner: string) {
	if !type_is_managed(graph.k.c, prov_value(graph, target).type) {
		return
	}
	root, _, ok := prov_value_place_of(graph, target)
	if !ok {
		return
	}
	prov_region_escape_into(graph, expr_span(prov_value(graph, target).origin), graph.roots[int(root)].symbol, region, owner)
}

// The type of the value at `path` in a value of `type`, or of the innermost
// value the path is known to stay in.
@(private)
prov_type_at :: proc(c: ^Compiler, type: Type_Id, path: []Proj_Step) -> Type_Id {
	current, _ := prov_type_along(c, type, path)
	return current
}

// `prov_type_at`, and how many steps of `path` the value has. Only a step that a
// record, union, map, or array it reaches has not, as an element of a record,
// leaves some out; below a type the walk does not look into, as a pointer
// parameter's pointee, every step counts.
@(private)
prov_type_along :: proc(c: ^Compiler, type: Type_Id, path: []Proj_Step) -> (current: Type_Id, named: int) {
	current = type
	for step in path {
		if payload := shared_payload_type(c, current); payload != INVALID_TYPE && step.kind == .Wild {
			current = payload
			named += 1
			continue
		}
		info := underlying_info(c, current)
		if info == nil {
			return current, len(path)
		}
		#partial switch info.kind {
		case .Struct:
			if step.kind != .Field || step.lo < 0 || int(step.lo) >= len(info.fields) {
				return
			}
			field := symbol_of(c, info.fields[int(step.lo)])
			if field == nil {
				return current, len(path)
			}
			current = field.type
		case .Union:
			if step.kind != .Field || step.lo < 0 || int(step.lo) >= len(info.variants) { return }
			current = info.variants[int(step.lo)]
		case .Map:
			if step.kind == .Field {
				current = step.lo == PROJ_MAP_KEY ? info.key : info.element
			} else if step.kind != .Range && step.kind != .Wild { return }
		case .Array, .Dynamic_Array, .Slice, .Box:
			if step.kind != .Range && step.kind != .Wild {
				return
			}
			current = info.element
		case:
			return current, len(path)
		}
		named += 1
	}
	return
}

// Whether storing an owner of `region` into the variable `id`, at `span`, lets
// it outlive that region; reports it if so.
@(private)
prov_region_escape_into :: proc(graph: ^Flow_Graph, span: Span, id: Symbol_Id, region: Region_Set, owner: string) -> bool {
	for alias in graph.region_aliases[id] {
		if alias.root == NO_ROOT {
			if prov_region_escape_through(graph, span, region, owner) { return true }
		} else if prov_region_escape_into(graph, span, graph.roots[int(alias.root)].symbol, region, owner) {
			return true
		}
	}
	sym := symbol_of(graph.k.c, id)
	if sym == nil {
		return false
	}
	storage := ""
	param := sym.kind == .Parameter && sym.mode != .Move // that one's storage is a local's
	switch {
	case symbol_outlives_bodies(sym): storage = storage_phrase(sym.duration)
	case param:                       storage = "storage the caller owns"
	}
	if storage == "" {
		return false
	}
	// A received region may back what the caller owns; only a local one ends
	// first. An owner moved in is kept only as far as its parameter allows.
	moved, set := prov_moved_parameter(graph, region, param ? .Stored : .Static)
	if moved == "" && !region_has_local(set) && (param || !region_is_parameter_backed(set)) {
		return false
	}
	// design.md "Required diagnostics" names the escaping owner; the
	// destination follows its kind of storage.
	prov_emit(graph, Prov_Event {
		kind   = .Region_Escape,
		span   = span,
		verb   = owner,
		name   = fmt.aprintf("`%s` (%s)", identifier_text(graph.k.c, sym.name), storage, allocator = graph.alloc),
		region = set,
		moved  = moved,
	})
	return true
}

// What storing `value` in the named place `target`, at `path` in `root`, does to
// regions and loans alike, as assignment does it. A place reached through
// carriers is stored into as `prov_replace` does.
@(private)
prov_store_value :: proc(graph: ^Flow_Graph, target, value: Expr, root: Root_Id, path: []Proj_Step, sources: []int, span: Span) {
	prov_store_region(graph, prov_input_value(graph, target), prov_input_value(graph, value))
	prov_retain_root(graph, root, sources, span)
	if ident, is_ident := target.(^Expr_Ident); is_ident {
		if slot, is_carrier := prov_slot_for_symbol(graph, ident.symbol); is_carrier {
			prov_define_one_content(graph, slot, sources, span)
			return
		}
	}
	if written := prov_content_at(graph, root, path); len(written) > 0 {
		prov_define_content(graph, written, sources, span, path, prov_type(graph, target))
	}
}

// design.md "Allocator regions and region provenance": a stored owner keeps its
// region. A place records it as content, so resetting the region while the
// place is live is caught, and storage outliving the region rejects it. A
// carrier's target is not known here, so an owner of a local region may not be
// written through one. `element` stores into a container's elements.
@(private)
prov_store_region :: proc(graph: ^Flow_Graph, destination: Value_Id, value: Value_Id, element := false) {
	prov_effect_scope(graph, prov_effect_active(graph), Prov_Effect_Store{destination, value, element})
	if value == 0 {
		return
	}
	// An owner, an allocator handle, or a record holding either.
	c := graph.k.c
	type := prov_value(graph, value).type
	if !type_is_managed(c, type) && !type_is_allocator(c, type) &&
	   (type_is_carrier(c, type) || !prov_type_has_region(c, type)) {
		return
	}
	// design.md "Allocator regions and region provenance": an allocator handle
	// is not an owner, so only the owners made from it are checked against the
	// storage it lands in.
	root, at: = NO_ROOT, []Proj_Step{}
	reads: ^Prov_Self_Reads
	if !element { root, at, reads = prov_self_reads_into(graph, destination) }
	region := prov_result_region(graph, value)
	copied := prov_take_self_sources(graph, reads, region, at, handle = true)
	owned := prov_result_region_at(graph, value, nil, .Owners)
	copied_owners := prov_take_owner_sources(graph, reads, value, type, owned, at)
	prov_self_reads_end(graph, reads)
	prov_store_region_set(graph, destination, region, owned, prov_owner_name(graph, prov_value(graph, value).origin), element)
	prov_define_copied_content(graph, root, copied)
	prov_define_copied_content(graph, root, copied_owners)
}

// The copies at `at` that `owned`, read since the last call, made from the
// parameter's own fields. An `.Owners` query reads a record field by field, so each
// copy is recorded at its field, as `prov_define_value_regions` records one. Recorded
// at the whole value, a later read of that field would add its step to a source that
// already ends in it, and a cycle of copies would grow the path without end.
@(private = "file")
prov_take_owner_sources :: proc(graph: ^Flow_Graph, reads: ^Prov_Self_Reads, value: Value_Id, type: Type_Id, owned: Region_Set, at: []Proj_Step) -> []Prov_Region_Content {
	if reads == nil { return nil }
	fields := region_field_shape(graph.k.c, type, graph.alloc)
	if len(fields) == 0 { return prov_take_self_sources(graph, reads, owned, at) }
	clear(&reads.sources)
	out := make([dynamic]Prov_Region_Content, graph.alloc)
	for field in fields {
		if field.handle { continue }
		set := prov_result_region_at(graph, value, field.path, field.own ? .Own : .All, type)
		append(&out, ..prov_take_self_sources(graph, reads, set, prov_concat_path(graph, at, field.path), own = field.own))
	}
	return out[:]
}

// Starts listing reads for a store through `destination` when the only storage
// it can land in is this body's writable parameter, as `state^.field` does
// for a `state: ^mut T` parameter; `at` is where in that parameter.
@(private = "file")
prov_self_reads_into :: proc(graph: ^Flow_Graph, destination: Value_Id) -> (root: Root_Id, at: []Proj_Step, reads: ^Prov_Self_Reads) {
	if place_root, path, ok := prov_value_place_of(graph, destination); ok {
		root, at = place_root, path
	} else {
		targets := prov_written_targets(graph, destination)
		if len(targets) != 1 || targets[0].target == 0 { return NO_ROOT, nil, nil }
		root = prov_root_for_storage(graph, targets[0].target)
		at = prov_concat_path(graph, targets[0].at, prov_path_below_carrier(graph, destination))
	}
	reads = prov_self_reads_begin(graph, root)
	return
}

// `region` is every region the stored value is in, and `owned` the part that
// backs an owner, which the storage is checked against; the rest is an
// allocator handle's.
@(private)
prov_store_region_set :: proc(
	graph: ^Flow_Graph,
	destination: Value_Id,
	region: Region_Set,
	owned: Region_Set,
	owner: string,
	element := false,
	contents: []Prov_Region_Content = nil,
) {
	if region_is_empty(region) && len(contents) == 0 {
		return
	}
	if root, path, ok := prov_value_place_of(graph, destination); ok {
		if !region_is_empty(owned) {
			prov_region_escape_set(graph, destination, owned, owner)
		}
		prov_define_stored_contents(graph, root, element ? prov_extend(graph, path, proj_wild()) : path, region, owned, contents)
		return
	}
	prov_store_region_through(graph, destination, region, owned, owner, contents = contents)
}

// Records `region` and `owned` at `path`, or with `contents` each part at its
// own path below it; escape checks read the whole sets either way.
@(private = "file")
prov_define_stored_contents :: proc(graph: ^Flow_Graph, root: Root_Id, path: []Proj_Step, region, owned: Region_Set, contents: []Prov_Region_Content) {
	if contents == nil {
		prov_define_stored_content(graph, root, path, region, owned)
		return
	}
	for content in contents {
		at := prov_concat_path(graph, path, content.path)
		if from, copied := content.from.?; copied {
			prov_define_copied_region(graph, root, at, prov_concat_path(graph, path, from.path), from.query, content.handle, content.own)
			continue
		}
		prov_define_stored_content(graph, root, at, content.region, content.handle ? Region_Set{} : content.region, own = content.own)
	}
}

// A call's copy within one argument: `at` takes what `root` holds at `from`,
// recorded again as a copy when `root` is this body's own writable parameter.
@(private = "file")
prov_define_copied_region :: proc(graph: ^Flow_Graph, root: Root_Id, at, from: []Proj_Step, query: Region_Query, handle, own: bool) {
	reads := prov_self_reads_begin(graph, root)
	region := prov_region_content_at(graph, root, from, query)
	copied := prov_take_self_sources(graph, reads, region, at, handle, own)
	prov_self_reads_end(graph, reads)
	prov_define_stored_content(graph, root, at, region, handle ? Region_Set{} : region, own = own)
	prov_define_copied_content(graph, root, copied)
}

// Records copies within a writable parameter (`Prov_Region_Content.from`).
// Flow-insensitive, as other content is.
@(private)
prov_define_copied_content :: proc(graph: ^Flow_Graph, root: Root_Id, contents: []Prov_Region_Content) {
	storage := prov_storage_for_root(graph, root)
	if storage == 0 { return }
	for copied in contents {
		content := copied
		content.path = prov_region_path(graph, content.path)
		prov_add_region_content(graph, storage, content, Region_Set{})
	}
}

// design.md "Minimum provenance precision": of what a call leaves in a record passed
// by value, the rows that went through the carrier at `held` in it, each at its path
// below where that carrier points. One copied from elsewhere in the record reads other
// storage: what `record` holds at that path itself, and what the `targets` of the carrier
// it came through hold there.
@(private = "file")
prov_contents_held_at :: proc(graph: ^Flow_Graph, contents: []Prov_Region_Content, held: []Proj_Step, targets: []Written_Alias, record: Value_Id) -> []Prov_Region_Content {
	out := make([dynamic]Prov_Region_Content, 0, len(contents), graph.alloc)
	for content in contents {
		if !paths_overlap(held, content.path) {
			continue
		}
		entry := content
		entry.path = content.path[min(len(held), len(content.path)):]
		if from, copied := content.from.?; copied {
			if len(from.path) >= len(held) && prov_same_path(from.path[:len(held)], held) {
				entry.from = Prov_Region_Source{from.path[len(held):], from.query}
			} else {
				entry.from, entry.region = nil, prov_targets_region_at(graph, targets, from)
				region_merge(&entry.region, prov_result_region_at(graph, record, from.path, from.query))
			}
		}
		append(&out, entry)
	}
	return out[:]
}

// What the carriers `targets` were read from lead to at `from` in the record holding them.
@(private = "file")
prov_targets_region_at :: proc(graph: ^Flow_Graph, targets: []Written_Alias, from: Prov_Region_Source) -> Region_Set {
	out := Region_Set{}
	for target in targets {
		if !paths_overlap(target.path, from.path) {
			continue
		}
		if target.target == 0 {
			out.unknown = true
			continue
		}
		below := from.path[min(len(target.path), len(from.path)):]
		region_merge(&out, prov_region_content_at(graph, prov_root_for_storage(graph, target.target), prov_concat_path(graph, target.at, below), from.query))
	}
	return out
}

// An owner written through the carriers `destination` reaches, into storage
// this body cannot name.
@(private)
prov_store_region_through :: proc(graph: ^Flow_Graph, destination: Value_Id, region: Region_Set, owned: Region_Set, owner: string,
                                   contents: []Prov_Region_Content = nil, by_carrier := false) {
	if region_is_empty(region) && len(contents) == 0 {
		return
	}
	destination_type := prov_value(graph, destination).type
	span := expr_span(prov_value(graph, destination).origin)
	// A write through a carrier reaches the caller or the local place, and a static
	// place rejects only where an owner is stored.
	checked := !region_is_empty(owned) && (owner == CALL_LEFT_OWNER || type_is_managed(graph.k.c, destination_type))
	escaped := false
	seen := make(Written_Alias_Visits, graph.alloc)
	// `dst^.alloc` lands in the `alloc` field of what `dst` points at.
	below := prov_path_below_carrier(graph, destination)
	// A call's rows say which of the destination's carriers they went through.
	targets := prov_written_targets(graph, destination, held = by_carrier)
	placed := len(targets) > 0
	for alias in targets {
		placed &&= alias.target != 0
		at := prov_concat_path(graph, alias.at, below)
		landed := contents
		if by_carrier && len(alias.path) > 0 {
			landed = prov_contents_held_at(graph, contents, alias.path, targets, destination)
			if len(landed) == 0 {
				continue
			}
		}
		prov_define_stored_contents(graph, prov_root_for_storage(graph, alias.target), at, region, owned, landed)
		if alias.precision != {} {
			merged := region
			region_merge(&merged, owned)
			for content in landed { region_merge(&merged, content.region) }
			prov_note_merged_region(graph, alias.target, merged, alias.precision)
		}
		if owner == CALL_LEFT_OWNER && prov_type_reaches_mutable(graph.k.c, destination_type) {
			if landed != nil {
				for content in landed {
					prov_store_reachable_regions(graph, alias.target, prov_concat_path(graph, at, content.path), false, region, owned, &seen)
				}
			} else {
				prov_store_reachable_regions(graph, alias.target, at, false, region, owned, &seen)
			}
		}
		sym := symbol_of(graph.k.c, prov_storage(graph, alias.target).key.symbol)
		if !checked || escaped || sym == nil || sym.kind == .Parameter || !type_is_managed(graph.k.c, prov_type_at(graph.k.c, sym.type, at)) {
			continue
		}
		escaped = prov_region_escape_into(graph, span, prov_storage(graph, alias.target).key.symbol, owned, owner)
	}
	if escaped {
		return
	}
	// design.md "Allocator regions and region provenance": only owners are checked,
	// as in prov_store_region.
	if !prov_region_escape_through(graph, span, owned, owner) && !placed {
		prov_region_left_through(graph, destination, span, owned, owner)
	}
}

// An owner of a region this procedure received, stored where the facts cannot place it,
// as through what a call returned. The loans of the carriers leading there say whether a
// parameter leads to it, whose caller then holds the owner (`note_region_left`), or
// storage that outlives every region received does (`check_region_escape`).
@(private = "file")
prov_region_left_through :: proc(graph: ^Flow_Graph, destination: Value_Id, span: Span, owned: Region_Set, owner: string) {
	through := graph.input.written_through[destination]
	if len(through) == 0 || !region_is_parameter_backed(owned) {
		return
	}
	prov_emit(graph, Prov_Event{kind = .Region_Escape, span = span, verb = owner, region = owned, into = through})
}

// `prov_store_region` of a copy. design.md "Region tracking": it gets new storage from
// the allocator that made it and keeps only what a logical copy shares with its source.
// `source` is where in `value` the copied part is, and `at` where in `destination` it
// lands. An assignment's copy is `allocated_by` its place's root, as
// `prov_define_value_regions` says. Without one `destination` is a container copying in
// a borrowed element, a spread's elements, or a key, with its own allocator: that ends
// no sooner than the container does, so only what the copy shares may end too early.
@(private)
prov_store_copied_region :: proc(
	graph: ^Flow_Graph, destination, value: Value_Id, at: []Proj_Step, source: []Proj_Step = nil, allocated_by: Maybe(Symbol_Id) = nil,
) {
	prov_effect_scope(
		graph, prov_effect_active(graph),
		Prov_Effect_Copy_In{destination, value, prov_effect_copy(graph, at), prov_effect_copy(graph, source), allocated_by},
	)
	c := graph.k.c
	type := prov_type_at(c, prov_value(graph, value).type, source)
	if value == 0 || !prov_type_has_region(c, type) {
		return
	}
	root, base, reads := prov_self_reads_into(graph, destination)
	by, assigned := allocated_by.?
	whole := Region_Set{}
	copied := make([dynamic]Prov_Region_Content, graph.alloc)
	contents := region_field_shape(c, type, graph.alloc)
	for &content in contents {
		allocator := Region_Set{}
		if clone_may_allocate(c, prov_type_at(c, type, content.path)) {
			allocator = assigned ? prov_destination_allocator(graph, by) : prov_container_own_region(graph, destination)
		}
		from := prov_concat_path(graph, source, content.path)
		content.region = prov_stored_region_at(graph, value, from, content.own ? .Own : .All, true, allocator, prov_value(graph, value).type, source)
		content.path = prov_concat_path(graph, at, content.path)
		region_merge(&whole, content.region)
		append(&copied, ..prov_take_self_sources(graph, reads, content.region, prov_concat_path(graph, base, content.path), content.handle, content.own))
	}
	prov_self_reads_end(graph, reads)
	checked := prov_copied_owner_region(graph, value, source, true, assigned ? prov_destination_allocator(graph, by) : {})
	prov_store_region_set(graph, destination, whole, checked, prov_owner_name(graph, prov_value(graph, value).origin), contents = contents)
	prov_define_copied_content(graph, root, copied[:])
}

// The region of the allocator a container allocates with: the default one, where
// nothing gave it another.
@(private = "file")
prov_container_own_region :: proc(graph: ^Flow_Graph, container: Value_Id) -> Region_Set {
	own := prov_result_region_at(graph, container, nil, .Own)
	return region_is_empty(own) ? Region_Set{default = true} : own
}

// design.md "Allocator regions and region provenance": a swap or sort moves what a
// view's elements hold among them, so each element takes what any of them holds.
// Nothing new enters the storage, so no escape is checked, and a summary records a
// copy of any element to any element, which its caller resolves in turn.
@(private)
prov_store_permuted_region :: proc(graph: ^Flow_Graph, receiver: Value_Id) {
	prov_effect_scope(graph, prov_effect_active(graph), Prov_Effect_Permute{receiver})
	nothing := Region_Set{}
	element := slice.clone([]Proj_Step{proj_wild()}, graph.alloc)
	contents := make([]Prov_Region_Content, 2, graph.alloc)
	contents[0] = Prov_Region_Content{path = element, region = nothing, handle = true, from = Prov_Region_Source{element, .All}}
	contents[1] = Prov_Region_Content{path = element, region = nothing, from = Prov_Region_Source{element, .Owners}}
	prov_store_region_through(graph, receiver, nothing, nothing, "", contents = contents)
}

// An outer carrier, mutable or read-only, can reach writable carriers in its
// contents. Normalized addresses keep the descriptor and its contents separate,
// so a callee's aggregate write summary must follow those nested destinations.
@(private = "file")
prov_store_reachable_regions :: proc(graph: ^Flow_Graph, storage: Storage_Id, path: []Proj_Step,
                                      writable: bool, region, owned: Region_Set, seen: ^Written_Alias_Visits) {
	if storage == 0 { return }
	bounded, first := prov_first_alias_visit(graph, seen, storage, path, writable)
	if !first { return }
	if writable { prov_define_stored_content(graph, prov_root_for_storage(graph, storage), bounded, region, owned) }
	type := prov_type_at(graph.k.c, prov_storage(graph, storage).type, bounded)
	for carrier in carrier_shape(graph.k.c, type) {
		for alias in prov_written_aliases_of(graph, storage, prov_concat_path(graph, bounded, carrier.steps)) {
			prov_store_reachable_regions(graph, alias.target, alias.at, carrier.mutable, region, owned, seen)
		}
	}
}

// design.md "Allocator regions and region provenance": an unresolved carrier
// destination cannot keep an owner from a local region or an unmarked move.
@(private = "file")
prov_region_escape_through :: proc(graph: ^Flow_Graph, span: Span, region: Region_Set, owner: string) -> bool {
	moved, rest := prov_moved_parameter(graph, region, .Stored)
	if moved == "" && !region_has_local(rest) {
		return false
	}
	prov_emit(graph, Prov_Event {
		kind   = .Region_Escape,
		span   = span,
		verb   = owner,
		name   = "storage reached through a pointer or slice",
		region = rest,
		moved  = moved,
	})
	return true
}

// The path a write through `destination` takes inside the storage its
// closest carrier points at: `[alloc]` for `dst^.alloc`, nothing for `dst^`
// or a carrier argument itself. Earlier carriers lead to other storage.
@(private)
prov_path_below_carrier :: proc(graph: ^Flow_Graph, destination: Value_Id) -> []Proj_Step {
	place := prov_value(graph, destination).place
	if _, indirect := place.base.(Value_Id); indirect { return place.path }
	return nil
}

CALL_LEFT_OWNER :: "an owner this call leaves"

// Where a carrier argument takes what the callee leaves through it. `&mut
// place` names the place, and also what the place's own mutable carriers
// reach, as does `&place` for a lock a guard changes; any other carrier, any other
// `&place` among them, is written through, as `p^ = owner` is (design.md "Allocator
// regions and region provenance").
@(private)
prov_leave_region :: proc(graph: ^Flow_Graph, argument: Value_Id, region, owned: Region_Set, contents: []Prov_Region_Content = nil) {
	c := graph.k.c
	value := prov_value(graph, argument)
	if address, ok := value.form.(Prov_Form_Unary); ok && address.op == .Amp &&
	   (carrier_is_mutable(c, value.type) || synchronized_field_within(c, prov_value(graph, address.operand).type, owning = true) != nil) {
		prov_leave_in_place(graph, address.operand, region, owned, contents)
		return
	}
	prov_store_region_through(graph, argument, region, owned, CALL_LEFT_OWNER, contents = contents)
}

// What a callee leaves in a place it is handed: there, and where the place's own mutable
// carriers lead, each row only where the carrier it went through does.
@(private)
prov_leave_in_place :: proc(graph: ^Flow_Graph, place: Value_Id, region, owned: Region_Set, contents: []Prov_Region_Content) {
	prov_store_region_set(graph, place, region, owned, CALL_LEFT_OWNER, contents = contents)
	if prov_type_reaches_mutable(graph.k.c, prov_value(graph, place).type) {
		prov_store_region_through(graph, place, region, owned, CALL_LEFT_OWNER, contents = contents, by_carrier = contents != nil)
	}
}

@(private)
prov_owner_name :: proc(graph: ^Flow_Graph, value: Expr) -> string {
	owner := value
	if moved, is_move := value.(^Expr_Move); is_move {
		owner = moved.value
	}
	id := place_root_symbol(owner)
	if name, found := graph.owner_names[id]; found {
		return name
	}
	sym := symbol_of(graph.k.c, id)
	if sym == nil {
		return "this value"
	}
	name := fmt.aprintf("`%s`", identifier_text(graph.k.c, sym.name), allocator = graph.alloc)
	graph.owner_names[id] = name
	return name
}

// design.md "Allocator regions and region provenance": an owner received by
// `move` may be kept only as far as its `@(escape=...)` level allows. Returns
// the first `move` parameter backing the set that may not be kept at `level`,
// and the set without its `move` parameters, which are not received regions.
@(private = "file")
prov_moved_parameter :: proc(graph: ^Flow_Graph, set: Region_Set, level: Escape_Level) -> (name: string, rest: Region_Set) {
	rest = set
	for id, index in graph.param_symbols {
		sym := symbol_of(graph.k.c, id)
		if sym == nil || sym.mode != .Move || !region_has_param(set, index) {
			continue
		}
		region_remove_param(&rest, index)
		if name == "" && sym.escape < level {
			name = identifier_text(graph.k.c, sym.name)
		}
	}
	return
}
