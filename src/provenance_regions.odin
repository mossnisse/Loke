// Allocator regions: which regions a value, a local, or a path of either is in, and
// how a call's result and a copy take theirs (design.md "Allocator regions and region
// provenance"). The walk records them as flow-insensitive facts.
package lokec

import "core:mem"
import "core:slice"

@(private)
prov_result_region :: proc(graph: ^Flow_Graph, id: Value_Id) -> Region_Set {
	if form, ok := prov_value(graph, id).form.(Prov_Form_Call); ok {
		if result, found := graph.call_results[form.call]; found {
			return result.region
		}
	}
	return prov_region_of(graph, id)
}

// What a region query reads at a path: `All` everything there, `Owners` owner
// fields only, `Own` the value's own backing entry.
Region_Query :: enum { All, Owners, Own }

// The regions of one projected field of value `id` at `path`. A record keeps
// its fields apart, recursively (`region_field_shape`), and its own dependency
// has an entry of its own at the record's path, so a scalar managed record
// keeps a moved parameter's escape contract through locals and results.
// Union steps name variant indices, so success and error payloads have
// independent facts, and widening remaps paths by variant label, through
// explicit conversions too. Temporary field projections, constructors,
// success unwrapping, and switch bindings are followed to their source.
@(private)
prov_result_region_at :: proc(graph: ^Flow_Graph, id: Value_Id, path: []Proj_Step, query := Region_Query.All, as_type := INVALID_TYPE) -> Region_Set {
	if id == 0 { return Region_Set{} }
	value := prov_value(graph, id)
	type := as_type == INVALID_TYPE ? value.type : as_type
	if query == .Owners {
		part := prov_type_at(graph.k.c, type, path)
		if !type_is_managed(graph.k.c, part) {
			return Region_Set{}
		}
		if fields := region_field_shape(graph.k.c, part, graph.alloc); len(fields) > 0 {
			out := Region_Set{}
			for field in fields {
				if field.own {
					region_merge(&out, prov_result_region_at(graph, id, prov_concat_path(graph, path, field.path), .Own, type))
				} else if !field.handle {
					// The shape already flattened owners. At its depth limit a
					// leaf is conservative; expanding it again would never stop
					// for recursive container types.
					region_merge(&out, prov_result_region_at(graph, id, prov_concat_path(graph, path, field.path), .All, type))
				}
			}
			return out
		}
	}
	if transfer := prov_value_transfer(graph, id); transfer != nil {
		return prov_transfer_region(graph, transfer, path, query)
	}
	if len(path) == 0 && query == .All { return prov_result_region(graph, id) }
	#partial switch form in value.form {
	case Prov_Form_Error:
		return prov_error_region_at(graph, form, path, query)
	case Prov_Form_Call:
		if region, known := prov_constructed_region_at(graph, id, path, query); known { return region }
		if result, found := graph.call_results[form.call]; found && len(result.region_content) > 0 {
			out := Region_Set{}
			if prov_merge_matching_content(&out, result.region_content, path, query) { return out }
		}
	case Prov_Form_Selector:
		if form.field && form.operand != 0 &&
		   underlying_kind(graph.k.c, prov_value(graph, form.operand).type) == .Struct {
			return prov_result_region_at(graph, form.operand, prov_concat_path(graph, prov_extend(graph, nil, form.step), path), query)
		}
	}
	if root, base, ok := prov_value_place_of(graph, id); ok {
		return prov_region_content_at(graph, root, prov_concat_path(graph, base, path), query, id)
	}
	if region, known := prov_read_storage_regions(graph, id, path, query); known {
		return region
	} else if carrier := prov_place_carrier(graph, id); carrier != 0 && len(path) > 0 {
		return prov_unknown_target_read(graph, carrier, region, prov_type_at(graph.k.c, type, path))
	}
	return prov_result_region(graph, id)
}

// Whether `root` is one of this body's parameters, whose contents the caller
// supplied.
@(private = "file")
prov_root_is_parameter :: proc(graph: ^Flow_Graph, root: Root_Id) -> bool {
	sym := symbol_of(graph.k.c, graph.roots[int(root)].symbol)
	return sym != nil && sym.kind == .Parameter
}

@(private)
prov_widened_path :: proc(graph: ^Flow_Graph, from, to: Type_Id, path: []Proj_Step) -> ([]Proj_Step, bool) {
	if len(path) == 0 { return path, true }
	if path[0].kind != .Field { return path, true }
	for _, index in type_of(graph.k.c, from).variants {
		if widened_variant(graph.k.c, from, to, index) == int(path[0].lo) {
			return prov_concat_path(graph, prov_extend(graph, nil, proj_field(index)), path[1:]), true
		}
	}
	return nil, false // this alternative cannot be produced by the source
}

// The copied field facts of value `id` as `type`, which stores and escape
// checks share: each field's regions read below `source`, the projected
// source prefix, when one is given.
@(private)
prov_result_region_fields :: proc(
	graph: ^Flow_Graph, id: Value_Id, type: Type_Id, source: []Proj_Step = nil,
	copies := false, allocator := Region_Set{default = true},
) -> []Prov_Region_Content {
	out := region_field_shape(graph.k.c, prov_type_at(graph.k.c, type, source), graph.alloc)
	for &content in out {
		content.region = prov_stored_region_at(graph, id, prov_concat_path(graph, source, content.path), content.own ? .Own : .All, copies, allocator, type, source)
	}
	return out
}

// design.md "or_return operator": propagating a place copies its error;
// propagating a temporary transfers it. Both preserve the selected payload.
@(private)
prov_error_region_at :: proc(graph: ^Flow_Graph, error: Prov_Form_Error, path: []Proj_Step, query: Region_Query, target := INVALID_TYPE) -> Region_Set {
	shape, ok := fallible_of(graph.k.c, prov_value(graph, error.operand).type)
	if !ok { return Region_Set{} }
	from := shape.failure_type
	path := path
	if union_widens_to(graph.k.c, from, target) {
		mapped, possible := prov_widened_path(graph, from, target, path)
		if !possible { return Region_Set{} }
		path = mapped
	}
	path = prov_concat_path(graph, prov_extend(graph, nil, proj_field(shape.failure)), path)
	operand := error.operand
	if error.borrows && type_is_managed(graph.k.c, from) {
		return prov_copied_region_at(graph, Prov_Region_Copy{value = operand, allocator = Region_Set{default = true}}, shape.union_type, path, query)
	}
	return prov_result_region_at(graph, operand, path, query)
}

// An implicit failure return records the error's region and per-field facts
// in the enclosing result's failure variant; a mapper reads the same facts
// through `Expr_Propagated_Error`.
@(private)
prov_error_region_fields :: proc(graph: ^Flow_Graph, error: Prov_Form_Error, result_type: Type_Id) -> []Prov_Region_Content {
	target, ok := fallible_of(graph.k.c, result_type)
	if !ok { return nil }
	out := region_field_shape(graph.k.c, result_type, graph.alloc)
	for &content in out {
		if len(content.path) == 0 || content.path[0].kind != .Field || int(content.path[0].lo) != target.failure { continue }
		content.region = prov_error_region_at(graph, error, content.path[1:], content.own ? .Own : .All, target.failure_type)
	}
	return out
}

// A reset strands owned allocations and borrowed data, but leaves allocator
// handles usable (design.md "Allocator regions and region provenance").
@(private)
prov_reset_fields_region :: proc(graph: ^Flow_Graph, type: Type_Id, fields: []Prov_Region_Content) -> Region_Set {
	out := Region_Set{}
	for field in fields {
		if region_field_is_allocator(graph.k.c, type, field) { continue }
		region_merge(&out, field.region)
	}
	return out
}

// Whether `field` of a `type` value's region shape is an allocator handle, whose
// region is what it names rather than what backs it.
@(private)
region_field_is_allocator :: proc(c: ^Compiler, type: Type_Id, field: Prov_Region_Content) -> bool {
	return field.handle && type_is_allocator(c, prov_type_at(c, type, field.path))
}

@(private)
prov_reset_value_region :: proc(graph: ^Flow_Graph, id: Value_Id, copies := false) -> Region_Set {
	if id == 0 { return Region_Set{} }
	type := prov_value(graph, id).type
	return prov_reset_fields_region(graph, type, prov_result_region_fields(graph, id, type, copies = copies))
}

// As `prov_reset_value_region` for a live owner named by its symbol: a plain
// read of the local, which has no expression of its own.
@(private)
prov_reset_symbol_region :: proc(graph: ^Flow_Graph, id: Symbol_Id, type: Type_Id) -> Region_Set {
	fields := region_field_shape(graph.k.c, type, graph.alloc)
	for &field in fields {
		field.region = prov_symbol_region_at(graph, id, type, field.path, field.own ? .Own : .All)
	}
	return prov_reset_fields_region(graph, type, fields)
}

@(private = "file")
prov_symbol_region_at :: proc(graph: ^Flow_Graph, id: Symbol_Id, type: Type_Id, path: []Proj_Step, query: Region_Query) -> Region_Set {
	if len(path) == 0 && query == .All { return prov_symbol_region(graph, id, type) }
	if root := prov_root_for_symbol(graph, id); root != NO_ROOT {
		return prov_region_content_at(graph, root, path, query)
	}
	return prov_symbol_region(graph, id, type)
}

// What reading the local `id` as a `type` value depends on.
@(private = "file")
prov_symbol_region :: proc(graph: ^Flow_Graph, id: Symbol_Id, type: Type_Id, read: Value_Id = 0) -> Region_Set {
	if type != INVALID_TYPE && !prov_type_has_region(graph.k.c, type) {
		return Region_Set{}
	}
	// A provider as a value is backed by its parent; the region it provides is
	// reached through its handle.
	if type_is_region_provider(graph.k.c, type) {
		return graph.provider_parents[id]
	}
	return prov_region_for_symbol(graph, id, read = read)
}

// Returning a region provider transfers its parent dependency, not its local
// token; the caller makes a fresh token for the returned owner.
@(private)
prov_escape_region :: proc(graph: ^Flow_Graph, id: Value_Id) -> Region_Set {
	value := prov_value(graph, id)
	if id != 0 && type_is_region_provider(graph.k.c, value.type) {
		#partial switch form in value.form {
		case Prov_Form_Symbol:
			return graph.provider_parents[form.symbol]
		case Prov_Form_Move:
			return prov_escape_region(graph, form.operand)
		}
	}
	return prov_result_region(graph, id)
}

// Region facts only grow, within a pass and from one pass to the next. A write, as
// opposed to a round seeded from the last one's facts, that puts a parameter's own
// region back into it is noted (`prov_note_restored`).
@(private)
prov_merge_region_of :: proc(graph: ^Flow_Graph, id: Symbol_Id, set: Region_Set, written := true) {
	if written {
		prov_note_restored(graph, id, set)
	}
	if aliases := graph.region_aliases[id]; len(aliases) > 0 {
		sym := symbol_of(graph.k.c, id)
		for alias in aliases {
			prov_define_region_content(graph, alias.root, alias.path, set, handle = !type_is_managed(graph.k.c, sym.type))
		}
		if prov_aliases_settle(aliases) { return }
	}
	existing, found := graph.region_of[id]
	if !found {
		existing = Region_Set{}
	}
	region_merge(&existing, set)
	graph.region_of[id] = existing
}

// An assigned value's regions join a local's, or the parents a provider depends
// on, since a provider's own region stays its token.
@(private)
prov_merge_value_region :: proc(graph: ^Flow_Graph, symbol: Symbol_Id, value: Value_Id, source: []Proj_Step, storage, provider: bool) {
	prov_effect_scope(
		graph, prov_effect_active(graph),
		Prov_Effect_Merge_Value{symbol, value, prov_effect_copy(graph, source), storage, provider},
	)
	region := storage ? prov_storage_region(graph, value) : prov_result_region_at(graph, value, source)
	if provider {
		prov_merge_parent(graph, symbol, region)
	} else {
		prov_merge_region_of(graph, symbol, region)
	}
}

// Borrowed bindings are rebound independently for each case/defer expansion.
@(private)
prov_forget_region_binding :: proc(graph: ^Flow_Graph, symbol: Symbol_Id) {
	prov_effect_scope(graph, prov_effect_active(graph), Prov_Effect_Forget_Binding{symbol})
	delete_key(&graph.region_aliases, symbol)
}

// Records that a store left `region` in `storage` only through a target the
// budgets in `precision` merged in, so a reset it blocks says it may
// (design.md "Minimum provenance precision").
@(private)
prov_note_merged_region :: proc(graph: ^Flow_Graph, storage: Storage_Id, region: Region_Set, precision: Precision_Loss) {
	if storage == 0 || precision == {} || region_is_empty(region) {
		return
	}
	merged := graph.merged_regions[storage]
	region_merge(&merged.region, region)
	merged.precision |= precision
	graph.merged_regions[storage] = merged
}

// Every region dependency of a symbol, including its field facts. A carrier's
// own entry is what it views, which only a read through it reaches.
@(private)
prov_region_for_symbol :: proc(graph: ^Flow_Graph, id: Symbol_Id, viewed := false, read: Value_Id = 0) -> Region_Set {
	out := Region_Set{}
	sym := symbol_of(graph.k.c, id)
	if aliases := graph.region_aliases[id]; len(aliases) > 0 {
		for alias in aliases {
			// What the parameter received is gone where every path to the read the
			// binding names wrote the place (`Prov_Region_Alias.from`).
			region_merge(&out, prov_region_content_at(graph, alias.root, alias.path, .All, alias.from))
		}
		if prov_aliases_settle(aliases) { return out }
	}
	carrier := sym != nil && prov_type_is_view_carrier(graph.k.c, sym.type)
	if direct, found := graph.region_of[id]; found && (viewed || !carrier) {
		received := prov_received_region(graph, id, direct, read, nil)
		region_merge(&out, received)
		// A record parameter read whole, as `wrap(r: Reader) { read_text(r) }` passes it on,
		// leads below what it names, as a carrier read out of it does
		// (`prov_region_content_at`), unless this body overwrote what it received.
		if sym != nil && sym.kind == .Parameter && !type_is_carrier(graph.k.c, sym.type) && type_carries_borrow(graph.k.c, sym.type).any {
			prov_add_loaded_parameter(&out, received, .Viewed)
		}
	}
	for &content in graph.region_content[prov_storage_id(graph, Written_Storage{symbol = id})][:] {
		region_merge(&out, content.region)
	}
	if viewed {
		for alias in prov_written_aliases_of(graph, prov_storage_id(graph, Written_Storage{symbol = id}), nil) {
			region_merge(&out, prov_region_content_at(graph, prov_root_for_storage(graph, alias.target), alias.at, .All))
		}
	}
	return out
}

// What a body leaves in a writable parameter by path below what the argument
// names, kept apart by field; the argument's prior value and the body's own
// regions say nothing new.
@(private)
prov_written_parameter_content :: proc(graph: ^Flow_Graph, id: Symbol_Id, index: int) -> []Prov_Region_Content {
	out := make([dynamic]Prov_Region_Content, graph.alloc)
	add :: proc(out: ^[dynamic]Prov_Region_Content, index: int, content: Prov_Region_Content, written := false) {
		content := content
		content.region.locals, content.region.crowded = 0, false
		if !written { region_remove_param(&content.region, index) }
		if content.from != nil || !region_is_empty(content.region) { append(out, content) }
	}
	whole, owned := Region_Set{}, Region_Set{}
	for alias in graph.region_aliases[id] {
		region_merge(&whole, prov_region_content_at(graph, alias.root, alias.path, .All))
		region_merge(&owned, prov_region_content_at(graph, alias.root, alias.path, .Owners))
	}
	if !prov_aliases_settle(graph.region_aliases[id]) {
		sym := symbol_of(graph.k.c, id)
		carrier := sym != nil && prov_type_is_view_carrier(graph.k.c, sym.type)
		if direct, found := graph.region_of[id]; found && !carrier {
			region_merge(&whole, direct)
			region_merge(&owned, direct)
		}
		for &content in graph.region_content[prov_storage_id(graph, Written_Storage{symbol = id})][:] {
			add(&out, index, content, written = true)
		}
	}
	add(&out, index, Prov_Region_Content{region = owned})
	add(&out, index, Prov_Region_Content{region = whole, handle = true})
	return out[:]
}

// The region dependencies at one path; a whole-value fact reaches every path.
@(private)
prov_region_content_at :: proc(graph: ^Flow_Graph, root: Root_Id, path: []Proj_Step, query := Region_Query.All, read: Value_Id = 0) -> Region_Set {
	out := Region_Set{}
	if root == NO_ROOT {
		return out
	}
	id := graph.roots[int(root)].symbol
	storage := prov_storage_for_root(graph, root)
	if aliases := graph.region_aliases[id]; len(aliases) > 0 {
		for alias in aliases {
			region_merge(&out, prov_region_content_at(graph, alias.root, prov_concat_path(graph, alias.path, path), query))
		}
		if prov_aliases_settle(aliases) { return out }
	}
	reads := graph.self_reads
	if reads != nil && reads.symbol != id { reads = nil }
	if direct, found := graph.region_of[id]; found && reads == nil {
		direct = prov_received_region(graph, id, direct, read, path)
		region_merge(&out, direct)
		// A carrier read out of a parameter leads below what the parameter names, to
		// what a read through it decides (`region_read_through`).
		if prov_root_is_parameter(graph, root) && type_carries_borrow(graph.k.c, prov_parameter_type_at(graph.k.c, symbol_of(graph.k.c, id), path)).any {
			prov_add_loaded_parameter(&out, direct, .Viewed)
		}
	} else if found {
		// The parameter's own region here is what the argument held at `path`.
		rest := direct
		region_remove_param(&rest, reads.index)
		region_merge(&out, rest)
		// A read that finds none of what the parameter received copies none of it.
		if _, replaced := prov_seed_replaced(graph, id, read, path); !replaced {
			append(&reads.sources, Prov_Region_Source{slice.clone(path, graph.alloc), query})
		}
	}
	for &content in graph.region_content[storage][:] {
		// Own backing facts stay at their value's path. In particular, a
		// container's allocation does not back its elements, and an element's
		// allocation does not back the container (design.md "Allocator regions
		// and region provenance").
		if query == .Own && len(content.path) > len(path) { continue }
		if content.own && len(content.path) < len(path) { continue }
		if (query == .All || !content.handle) && (len(path) == 0 || len(content.path) == 0 || paths_overlap(content.path, path)) {
			region_merge(&out, content.region)
			if from, copied := content.from.?; copied && reads != nil {
				append(&reads.sources, prov_copied_source(graph, from, content.path, path, query))
			}
		}
	}
	// An `Allocator` held in a global, which any body may have set, is one the
	// analysis cannot name, as one read from the global itself is.
	if kind := graph.roots[int(root)].kind; query == .All && region_is_empty(out) && (kind == .Static || kind == .Thread_Local) &&
	   prov_owns_allocator(graph.k.c, prov_type_at(graph.k.c, prov_storage(graph, storage).type, path)) {
		out.unknown = true
	}
	return out
}

// What a read at `path` takes from a copy at `at` of the argument's content at
// `from`: the same place below `from`, or all of `from` when the read covers
// the copy. The wider query keeps both reads' regions. A store through a carrier held
// in what it reads, as `p^.out^ = p^.items`, reads its own copy, so the path stops at
// the written-alias depth, where a cut source reads all below it, and the facts settle.
@(private = "file")
prov_copied_source :: proc(graph: ^Flow_Graph, from: Prov_Region_Source, at, path: []Proj_Step, query: Region_Query) -> Prov_Region_Source {
	out := Prov_Region_Source{path = from.path, query = from.query}
	if len(path) > len(at) {
		out.path = prov_concat_path(graph, from.path, path[len(at):])
	}
	if query == .All || from.query == .All {
		out.query = .All
	} else if query == .Owners || from.query == .Owners {
		out.query = .Owners
	}
	if len(out.path) > WRITTEN_ALIAS_DEPTH {
		out.path, out.query = out.path[:WRITTEN_ALIAS_DEPTH], .All
	}
	return out
}

// A record copied or moved as a whole keeps the same field facts as separate
// writes. In particular, its allocator handles do not back its owners. A copy
// allocates from `allocated_by`'s destination allocator, the default when none.
@(private)
prov_define_value_regions :: proc(
	graph: ^Flow_Graph, root: Root_Id, path: []Proj_Step, value: Value_Id, source: []Proj_Step = nil,
	copies := false, allocated_by := INVALID_SYMBOL,
) {
	prov_effect_scope(
		graph, prov_effect_active(graph) && value != 0 && prov_type_has_region(graph.k.c, prov_value(graph, value).type),
		Prov_Effect_Define{prov_storage_for_root(graph, root), prov_effect_copy(graph, path), value, prov_effect_copy(graph, source), copies, allocated_by},
	)
	allocator := prov_destination_allocator(graph, allocated_by)
	type := prov_value(graph, value).type
	reads := prov_self_reads_begin(graph, root)
	defer prov_self_reads_end(graph, reads)
	fields := region_field_shape(graph.k.c, prov_type_at(graph.k.c, type, source), graph.alloc)
	if len(fields) == 0 {
		region := prov_stored_region_at(graph, value, source, .All, copies, allocator, copy_from = source)
		copied := prov_take_self_sources(graph, reads, region, path, handle = true)
		owned := prov_stored_region_at(graph, value, source, .Owners, copies, allocator, copy_from = source)
		copied_owners := prov_take_self_sources(graph, reads, owned, path)
		prov_define_stored_content(graph, root, path, region, owned)
		prov_define_copied_content(graph, root, copied)
		prov_define_copied_content(graph, root, copied_owners)
		return
	}
	for field in fields {
		at := prov_concat_path(graph, path, field.path)
		region := prov_stored_region_at(graph, value, prov_concat_path(graph, source, field.path), field.own ? .Own : .All, copies, allocator, type, source)
		copied := prov_take_self_sources(graph, reads, region, at, field.handle, field.own)
		owned := field.handle ? Region_Set{} : region
		prov_define_stored_content(graph, root, at, region, owned, own = field.own)
		prov_define_copied_content(graph, root, copied)
	}
}

// Starts listing the reads of the writable parameter `root` names, so a store
// into it can say which of the argument's own fields it copied. Nil for any
// other root.
@(private)
prov_self_reads_begin :: proc(graph: ^Flow_Graph, root: Root_Id) -> ^Prov_Self_Reads {
	if root == NO_ROOT || graph.self_reads != nil { return nil }
	// A pointer parameter's storage is the pointee's, which is not a `.Param` root.
	id := graph.roots[int(root)].symbol
	sym := symbol_of(graph.k.c, id)
	if sym == nil || sym.kind != .Parameter || !param_writes_caller(graph.k.c, sym) { return nil }
	index, is_own := prov_param_index(graph, id)
	if !is_own { return nil }
	graph.self_reads = new_clone(Prov_Self_Reads{symbol = id, index = index, sources = make([dynamic]Prov_Region_Source, graph.alloc)}, graph.alloc)
	return graph.self_reads
}

@(private)
prov_self_reads_end :: proc(graph: ^Flow_Graph, reads: ^Prov_Self_Reads) {
	if reads != nil { graph.self_reads = nil }
}

// The copies at `path` that `region`, read since the last call, made from the
// parameter's own fields. None when its own region reached `region` some other
// way: that dependency then stands for the whole argument.
@(private)
prov_take_self_sources :: proc(graph: ^Flow_Graph, reads: ^Prov_Self_Reads, region: Region_Set, path: []Proj_Step, handle := false, own := false) -> []Prov_Region_Content {
	if reads == nil { return nil }
	defer clear(&reads.sources)
	if len(reads.sources) == 0 || region_has_param(region, reads.index) { return nil }
	out := make([]Prov_Region_Content, len(reads.sources), graph.alloc)
	for source, index in reads.sources {
		out[index] = Prov_Region_Content{path = path, region = Region_Set{}, handle = handle, own = own, from = source}
	}
	return out
}

// A stored copy allocates in its destination's allocator before widening
// remaps the payload tag (design.md "Widening by label").
@(private)
prov_stored_region_at :: proc(graph: ^Flow_Graph, value: Value_Id, path: []Proj_Step, query: Region_Query, copies: bool, allocator: Region_Set, as_type := INVALID_TYPE, copy_from: []Proj_Step = nil) -> Region_Set {
	if !copies { return prov_result_region_at(graph, value, path, query, as_type) }
	component := prov_input_stored_copy(graph, value, path, copy_from)
	if component.source == 0 { return Region_Set{} }
	return prov_copy_component_region(graph, component, nil, query, allocator)
}

@(private)
prov_destination_allocator :: proc(graph: ^Flow_Graph, id: Symbol_Id) -> Region_Set {
	if allocator := symbol_via_allocator(graph.k.c, id); allocator != nil { return prov_region_of(graph, prov_input_value(graph, allocator)) }
	return Region_Set{default = true}
}

// A borrowed binding's region facts live at its subject's payload path.
// An optional final NO_ROOT denotes unresolved carrier storage alongside the
// known targets; its reads and writes also keep local snapshots.
Prov_Region_Alias :: struct {
	root: Root_Id,
	path: []Proj_Step,
	// The value read at the place, when it names one directly: what was written on
	// every path to that read is still written where the binding is read, which it
	// dominates (`prov_received_replaced`).
	from: Value_Id,
}

// Whether `aliases` name every place the binding's facts live, with no local
// snapshot needed beside them.
@(private = "file")
prov_aliases_settle :: proc(aliases: []Prov_Region_Alias) -> bool {
	return len(aliases) > 0 && aliases[len(aliases) - 1].root != NO_ROOT
}

// Region facts are flow-insensitive, so one at an element of a dynamic array
// would stay at that index whatever later moved the element: it stands for any.
@(private)
prov_region_path :: proc(graph: ^Flow_Graph, path: []Proj_Step) -> []Proj_Step {
	for step, index in path {
		if step.shifts {
			out := slice.clone(path, graph.alloc)
			for &other in out[index:] {
				if other.shifts {
					other = proj_wild()
				}
			}
			return out
		}
	}
	return path
}

// Records a managed value stored at a path. Flow-insensitive, so writes merge.
@(private)
prov_define_region_content :: proc(
	graph: ^Flow_Graph,
	root: Root_Id,
	written: []Proj_Step,
	region: Region_Set,
	handle := false,
	own := false,
) {
	if root == NO_ROOT || region_is_empty(region) {
		return
	}
	path := prov_region_path(graph, written)
	id := graph.roots[int(root)].symbol
	storage := prov_storage_for_root(graph, root)
	if storage == 0 {
		return
	}
	if aliases := graph.region_aliases[id]; len(aliases) > 0 {
		for alias in aliases {
			prov_define_region_content(graph, alias.root, prov_concat_path(graph, alias.path, path), region, handle, own)
		}
		if prov_aliases_settle(aliases) { return }
	}
	// A handle's entry stays apart from an owner's at the same path, so what
	// backs an owner is still told from it (design.md "Allocator regions and
	// region provenance").
	prov_add_region_content(graph, storage, Prov_Region_Content{path = path, handle = handle, own = own}, region)
}

// Merges `region` into the entry of `storage` that covers `entry`, or adds a copy
// of `entry` holding `region`.
@(private)
prov_add_region_content :: proc(graph: ^Flow_Graph, storage: Storage_Id, entry: Prov_Region_Content, region: Region_Set) {
	_, content, inserted, _ := map_entry(&graph.region_content, storage)
	if inserted {
		content^ = make([dynamic]Prov_Region_Content, 0, 2, graph.alloc)
	}
	at := find_region_content(&graph.region_index, storage, content[:], entry, graph.next_content)
	graph.next_content = at + 1
	if at < len(content) {
		region_merge(&content[at].region, region)
	} else {
		append(content, prov_clone_region_content(entry, region, graph.alloc))
	}
}

// The first of `contents`, the list of `storage`, that covers `entry`, or their count.
// The rows of a call land in the order that an earlier call's did, so it looks at `next`
// first. Only copies, which may be covered by several, are searched for from the start.
@(private)
find_region_content :: proc(index: ^Fact_Index, storage: Storage_Id, contents: []Prov_Region_Content, entry: Prov_Region_Content, next: int) -> int {
	return find_fact(index, storage, contents, entry, hash_region_content, prov_region_content_covers, next if entry.from == nil else 0)
}

// Of what `prov_region_content_covers` needs alike; what a copy is from it does not.
@(private = "file")
hash_region_content :: proc(entry: Prov_Region_Content) -> u64 {
	return hash_path(u64(entry.handle) | u64(entry.own) << 1, entry.path)
}

// Whether `entry` merges into `known` and adds only its region: both record the
// same kind of fact at the same path, and `known` copies from the argument at
// least all that `entry` does. A copy of everything at a path reads everything
// below it (`prov_copied_source`), so it covers a copy from deeper there. Without
// that, a parameter written with a copy of its own part, as when `self` takes a
// value made from `self.storage`, reads one step deeper on every round, and with
// two kinds of step the written-alias depth alone leaves 2^depth sources.
prov_region_content_covers :: proc(known, entry: Prov_Region_Content) -> bool {
	if known.handle != entry.handle || known.own != entry.own || !prov_same_path(known.path, entry.path) { return false }
	from_known, copied_known := known.from.?
	from, copied := entry.from.?
	if !copied_known || !copied { return copied_known == copied }
	if from_known.query == .All { return path_has_prefix(from.path, from_known.path) }
	return from_known.query == from.query && prov_same_path(from_known.path, from.path)
}

// `entry` with its paths in `allocator` and `region` in place of its own.
prov_clone_region_content :: proc(entry: Prov_Region_Content, region: Region_Set, allocator: mem.Allocator) -> Prov_Region_Content {
	out := entry
	out.path = slice.clone(entry.path, allocator)
	out.region = region
	if from, copied := entry.from.?; copied {
		out.from = Prov_Region_Source{slice.clone(from.path, allocator), from.query}
	}
	return out
}

// Deep copies of `content`'s entries, in `allocator`.
@(private)
prov_clone_region_contents :: proc(content: []Prov_Region_Content, allocator: mem.Allocator) -> [dynamic]Prov_Region_Content {
	out := make([dynamic]Prov_Region_Content, len(content), allocator)
	for &entry, index in content {
		out[index] = prov_clone_region_content(entry, entry.region, allocator)
	}
	return out
}

// Records a stored value's regions at a path: `owned`, the part backing an
// owner, as an owner's entry, and the rest as an allocator handle's.
@(private)
prov_define_stored_content :: proc(graph: ^Flow_Graph, root: Root_Id, path: []Proj_Step, region, owned: Region_Set, own := false) {
	prov_define_region_content(graph, root, path, owned, own = own)
	handles := owned
	if region_merge(&handles, region) {
		prov_define_region_content(graph, root, path, region, handle = true, own = own)
	}
}

// A `leaf` type, or an `Option`/`Result`-style union around one: the wrapper
// carries what its payload carries (design.md "Allocators").
@(private)
prov_type_or_wrapped :: proc(
	c: ^Compiler,
	type: Type_Id,
	leaf: proc(c: ^Compiler, type: Type_Id) -> bool,
	depth := 0,
) -> bool {
	if type == INVALID_TYPE || depth > REGION_SHAPE_DEPTH {
		return false
	}
	if leaf(c, type) {
		return true
	}
	info := underlying_info(c, type)
	if info == nil || info.kind != .Union {
		return false
	}
	for payload in info.variants {
		if payload != TYPE_VOID && prov_type_or_wrapped(c, payload, leaf, depth + 1) {
			return true
		}
	}
	return false
}


// Whether a value of `type` holds an allocator handle anywhere in it, a record's
// fields and a union's payloads included, not behind a carrier.
@(private)
prov_holds_allocator :: proc(c: ^Compiler, type: Type_Id) -> bool {
	return prov_record_holds(c, &c.holds_allocator, type, type_is_allocator)
}

// Whether a value of `type` holds an allocator handle anywhere it owns: as
// `prov_holds_allocator`, and in its containers' and boxes' elements too.
@(private = "file")
prov_owns_allocator :: proc(c: ^Compiler, type: Type_Id) -> bool {
	return prov_record_holds(c, &c.owns_allocator, type, type_is_allocator, owned = true)
}

// Whether a value of `type` owns storage holding an atomic or a lock a borrow can be
// stored in, or with `owners` an owner can. A by-value parameter shares that storage
// with the caller's argument, where what the value holds inline is a copy.
@(private)
value_lends_synchronized :: proc(c: ^Compiler, type: Type_Id, owners := false) -> bool {
	if owners {
		return prov_record_holds(c, &c.lends_owning_synchronized, type, proc(c: ^Compiler, type: Type_Id) -> bool {
			return type_owns_elements(c, type) && synchronized_field_within(c, type, .Owner) != nil
		})
	}
	return prov_record_holds(c, &c.lends_synchronized, type, proc(c: ^Compiler, type: Type_Id) -> bool {
		return type_owns_elements(c, type) && synchronized_field_within(c, type, .Borrow) != nil
	})
}

// Whether the place at `path` in a value of `type` is one a borrow can be stored in
// though the value was passed by value: an atomic's or a lock's, in storage the value
// owns (`value_lends_synchronized`).
@(private)
value_shares_synchronized_at :: proc(c: ^Compiler, type: Type_Id, path: []Proj_Step) -> bool {
	owned := false
	for step, length in path {
		holder := prov_type_at(c, type, path[:length])
		owned ||= type_owns_elements(c, holder)
		if info := underlying_info(c, holder); owned && step.kind == .Field && info != nil && info.kind == .Struct {
			if field := symbol_of(c, info.fields[int(step.lo)]); field != nil && field.synchronized {
				return true
			}
		}
	}
	held := prov_type_at(c, type, path)
	return owned ? synchronized_field_within(c, held, .Borrow) != nil : value_lends_synchronized(c, held)
}

// Whether `type` is a box, a container, or a shared handle, whose value owns the storage
// its elements or its payload are in.
@(private)
type_owns_elements :: proc(c: ^Compiler, type: Type_Id) -> bool {
	#partial switch underlying_kind(c, type) {
	case .Box, .Dynamic_Array, .Map:
		return true
	}
	return type_is_shared_handle(c, type)
}

// Whether a value of `type` can depend on an allocator region: somewhere in it
// is an owner, a view, an `Allocator`, or a provider (design.md "Allocator
// regions and region provenance"). An `int` read out of a region-backed
// container has no region.
@(private)
prov_type_has_region :: proc(c: ^Compiler, type: Type_Id) -> bool {
	return prov_record_holds(c, &c.has_region, type, proc(c: ^Compiler, type: Type_Id) -> bool {
		return type_is_managed(c, type) || type_is_carrier(c, type) || type_is_allocator(c, type)
	})
}

// Whether a `leaf` type is anywhere in a value of `type`, through record
// fields, union payloads and array elements, and when `owned` through the
// elements of containers and boxes; a shape deeper than
// `REGION_SHAPE_DEPTH` may hold one. Only the queried type is cached in `cache`:
// an intermediate one is answered at its depth.
@(private = "file")
prov_record_holds :: proc(
	c: ^Compiler,
	cache: ^map[Type_Id]bool,
	type: Type_Id,
	leaf: proc(c: ^Compiler, type: Type_Id) -> bool,
	owned := false,
) -> bool {
	if cached, found := cache[type]; found {
		return cached
	}
	holds := record_holds_walk(c, type, leaf, owned, 0)
	cache[type] = holds
	return holds
}

@(private = "file")
record_holds_walk :: proc(c: ^Compiler, type: Type_Id, leaf: proc(c: ^Compiler, type: Type_Id) -> bool, owned: bool, depth: int) -> bool {
	if depth > REGION_SHAPE_DEPTH {
		return true
	}
	if leaf(c, type) {
		return true
	}
	info := underlying_info(c, type)
	if info == nil {
		return false
	}
	#partial switch info.kind {
	case .Struct:
		for field in info.fields {
			if sym := symbol_of(c, field); sym != nil && record_holds_walk(c, sym.type, leaf, owned, depth + 1) {
				return true
			}
		}
	case .Union:
		for variant in info.variants {
			if variant != TYPE_VOID && record_holds_walk(c, variant, leaf, owned, depth + 1) {
				return true
			}
		}
	case .Array:
		return record_holds_walk(c, info.element, leaf, owned, depth + 1)
	case .Dynamic_Array, .Box:
		return owned && record_holds_walk(c, info.element, leaf, owned, depth + 1)
	case .Map:
		return owned && (record_holds_walk(c, info.key, leaf, owned, depth + 1) || record_holds_walk(c, info.element, leaf, owned, depth + 1))
	}
	return false
}

@(private)
prov_region_of :: proc(graph: ^Flow_Graph, id: Value_Id) -> Region_Set {
	if id == 0 { return Region_Set{} }
	c := graph.k.c
	value := prov_value(graph, id)
	e := value.origin
	if value.type != INVALID_TYPE && !prov_type_has_region(c, value.type) {
		return Region_Set{}
	}
	// design.md "Allocators": the zero `Allocator` is the default provider.
	if base := expr_base(e); base.const_value.kind == .Nil && type_is_allocator(c, value.type) {
		return Region_Set{default = true}
	}
	if transfer := prov_value_transfer(graph, id); transfer != nil {
		return prov_transfer_region(graph, transfer, nil, .All)
	}
	#partial switch form in value.form {
	case Prov_Form_Symbol:
		set := prov_symbol_region(graph, form.symbol, value.type, id)
		// An `Allocator` read from a global, or a value holding one, is one the
		// analysis cannot name, as one read from a field no write named is below.
		if sym := symbol_of(c, form.symbol); region_is_empty(set) && prov_owns_allocator(c, value.type) && sym != nil && symbol_outlives_bodies(sym) {
			set.unknown = true
		}
		return set
	case Prov_Form_Error:
		return prov_error_region_at(graph, form, nil, .All)
	case Prov_Form_Selector, Prov_Form_Index:
		if call := prov_operator_value(form); call != 0 {
			return prov_result_region(graph, call)
		}
		if root, path, ok := prov_value_place_of(graph, id); ok {
			set := prov_region_content_at(graph, root, path, read = id)
			// An allocator no write named is one the analysis cannot name.
			if region_is_empty(set) && type_is_allocator(c, value.type) {
				set.unknown = true
			}
			return set
		}
		// A field of a temporary is in what produced it, each alternative of a
		// conditional or `or_else` included, and not in what its siblings are
		// (design.md "Allocator regions and region provenance"). One read through a
		// carrier is in what the carrier views.
		if selector, is_selector := form.(Prov_Form_Selector); is_selector && selector.field && selector.operand != 0 &&
		   underlying_kind(c, prov_value(graph, selector.operand).type) == .Struct && prov_place_carrier(graph, id) == 0 {
			return prov_result_region_at(graph, selector.operand, {selector.step}, .All)
		}
		return prov_read_region(graph, id)
	case Prov_Form_Binary, Prov_Form_Unary, Prov_Form_Slice:
		if call := prov_operator_value(form); call != 0 {
			return prov_result_region(graph, call)
		}
	case Prov_Form_Postfix:
		if form.op == .Caret && form.boxed {
			if root, path, ok := prov_value_place_of(graph, id); ok {
				return prov_region_content_at(graph, root, path)
			}
			return prov_read_region(graph, id)
		}
		if form.op == .Caret {
			out := Region_Set{}
			prov_merge_read_through(c, &out, prov_viewed_region(graph, form.operand), value.type)
			return out
		}
	case Prov_Form_Call:
		v := form.call
		// `arena.allocator()` names the provider's own region.
		if set, ok := prov_handle_region(graph, v, prov_receiver_value(form.arguments)); ok {
			return set
		}
		if result, found := graph.call_results[v]; found {
			return result.region
		}
		return prov_call_region(graph, id, value.type)
	}
	return Region_Set{unknown = prov_holds_allocator(c, value.type)}
}

// design.md "Allocator regions and region provenance": a copy of a managed
// value shares its source's allocation, since a copy that allocates is written
// as a clone, so it keeps the source's region. What a carrier views is backed
// by the regions of the owners it was taken from: a view or pointer local takes
// them from each value it is given, and a carrier parameter from its argument.
@(private)
prov_storage_region :: proc(graph: ^Flow_Graph, id: Value_Id) -> Region_Set {
	if id != 0 && prov_type_is_view_carrier(graph.k.c, prov_value(graph, id).type) {
		return prov_viewed_region(graph, id)
	}
	return prov_region_of(graph, id)
}

@(private)
prov_viewed_region :: proc(graph: ^Flow_Graph, id: Value_Id, whole := true) -> Region_Set {
	#partial switch form in prov_value(graph, id).form {
	case Prov_Form_Symbol:
		return prov_region_for_symbol(graph, form.symbol, viewed = true, read = id)
	case Prov_Form_Unary:
		if form.op == .Amp {
			return prov_storage_region(graph, form.operand)
		}
	case Prov_Form_Slice:
		if form.operator == 0 && form.operand != 0 {
			return prov_storage_region(graph, form.operand)
		}
	case Prov_Form_Move:
		return prov_viewed_region(graph, form.operand)
	case Prov_Form_Call:
		// design.md "Borrowed callable views", "Borrowed dynamic interface values":
		// a view made by a conversion views what it was converted from: what a
		// pointer views, or the callable itself, with the handles and owners it
		// captured, which a call through the view gives its callee.
		if underlying_kind(graph.k.c, prov_value(graph, id).type) == .Dyn && len(form.arguments) == 1 && form.arguments[0] != 0 {
			#partial switch _ in form.call.operation {
			case Call_Conversion, Call_Dyn_Conversion:
				return prov_storage_region(graph, form.arguments[0])
			}
		}
		return prov_call_viewed_region(graph, form)
	case Prov_Form_Selector, Prov_Form_Index:
		if _, _, ok := prov_value_place_of(graph, id); !ok {
			return prov_read_region(graph, id)
		}
		// A carrier held in named storage views what it was set to point at. Unless
		// `whole`, a part of that is read, which names an allocator of its own.
		viewed := INVALID_TYPE
		if info := underlying_info(graph.k.c, prov_value(graph, id).type); info != nil {
			viewed = info.element
		}
		out, known := prov_carrier_storage_regions(graph, id, nil, .All)
		// One a parameter holds, which no write here pointed anywhere, views what its
		// argument's carriers lead to (`prov_region_content_at`).
		if root, path, _ := prov_value_place_of(graph, id); !known && root != NO_ROOT {
			region_merge(&out, prov_region_content_at(graph, root, path, .All, id))
		}
		return whole ? prov_unnamed_allocator(graph, out, known, viewed) : out
	}
	return Region_Set{}
}

// design.md "Allocator regions and region provenance": what a carrier a call returned
// views, in this body's terms. The callee's summary says what the result takes of each
// argument, as `prov_call_result_aliases` finds where it points: a carrier the argument
// holds views what that carrier views, and one read through the argument's carriers what
// they lead to. Each is a view a read through the result decides (`region_read_through`).
// A call with no summary may return what any argument leads to.
@(private = "file")
prov_call_viewed_region :: proc(graph: ^Flow_Graph, form: Prov_Form_Call) -> Region_Set {
	c := graph.k.c
	bound := prov_bound_values(form)
	// design.md "Shared ownership": `get()` lends what the handle holds.
	if prov_receiver_is_shared_handle(graph, form.call) {
		return len(bound) > 0 ? prov_source_region_at(graph, bound[0], {proj_wild()}) : {}
	}
	callee := call_contract_declaration(c, form.call)
	prov_note_summary_dependency(graph, callee)
	view: Region_Set
	if summary, known := prov_result_summary(c, callee); known && !summary.unknown {
		for taken, index in summary.params {
			if taken { region_add_param(&view, index, .Viewed) }
		}
		for loads, index in summary.param_loads {
			if loads != 0 { region_add_loaded_param(&view, index, .Viewed) }
		}
	} else if info := underlying_info(c, call_proc_type(c, form.call)); info != nil {
		for _, index in info.parameters {
			region_add_loaded_param(&view, index, .Viewed)
		}
	}
	return prov_substitute_region(graph, form, view)
}

// A value read out through a carrier (`view[0]`, `p.field`, `p^`) is in what
// the carrier views; a part of a value is in that value's regions.
// Known targets retain field precision, including anonymous backing arrays.
@(private = "file")
prov_read_storage_regions :: proc(graph: ^Flow_Graph, id: Value_Id, path: []Proj_Step, query: Region_Query) -> (Region_Set, bool) {
	carrier := prov_place_carrier(graph, id)
	if carrier == 0 { return {}, false }
	below := prov_concat_path(graph, prov_path_below_carrier(graph, id), path)
	type := prov_type_at(graph.k.c, prov_value(graph, id).type, path)
	out, known := prov_carrier_storage_regions(graph, carrier, below, query)
	region_read_through(&out, prov_region_read(graph.k.c, type))
	return out, known
}

// What `carrier`'s known targets hold at `below`, and whether every target it may have
// is known.
@(private = "file")
prov_carrier_storage_regions :: proc(graph: ^Flow_Graph, carrier: Value_Id, below: []Proj_Step, query: Region_Query) -> (Region_Set, bool) {
	out := Region_Set{}
	aliases := prov_place_aliases(graph, carrier, unresolved = false)
	known := len(aliases) > 0
	for alias in aliases {
		if alias.target == 0 { known = false; continue }
		root := prov_root_for_storage(graph, alias.target)
		region_merge(&out, prov_region_content_at(graph, root, prov_concat_path(graph, alias.at, below), query))
		// Read below what the parameter names, so no path of it says what this holds:
		// it stands for what the whole argument reaches (`prov_reached_regions`), as
		// the read through `carrier` decides (`region_read_through`).
		if direct, found := graph.region_of[graph.roots[int(root)].symbol]; found && alias.loaded {
			prov_add_loaded_parameter(&out, direct, .Viewed)
		}
	}
	return out, known
}

// What a read of a `type` value through carriers read, for a parameter's region
// read there (`Region_Read`): a carrier, whose region is what it views; a value
// holding an allocator handle; or owners alone.
@(private = "file")
prov_region_read :: proc(c: ^Compiler, type: Type_Id) -> Region_Read {
	switch {
	case type == INVALID_TYPE, prov_holds_allocator(c, type): return .Handles
	case type_carries_borrow(c, type).any:                    return .Viewed
	}
	return .Owners
}

// What a parameter of `type`'s own region is read as before any read through it: what
// a view carrier in it views, when it holds no allocator handle and is no provider;
// otherwise a value that may hold a handle.
@(private)
prov_parameter_read :: proc(c: ^Compiler, type: Type_Id) -> Region_Read {
	if type_is_region_provider(c, type) || prov_region_read(c, type) != .Viewed {
		return .Handles
	}
	return .Viewed
}

// The type at `path` in what parameter `sym` names: a pointer's paths start at
// its pointee, as its storage is the pointee's.
@(private)
prov_parameter_type_at :: proc(c: ^Compiler, sym: ^Symbol, path: []Proj_Step) -> Type_Id {
	type := sym.type
	if sym.mode != .Inout && underlying_kind(c, type) == .Pointer {
		type = underlying_info(c, type).element
	}
	return prov_type_at(c, type, path)
}

// The region of a parameter, `direct`, read at a load below what it names
// (`Region_Set.loaded`), as `read`.
@(private = "file")
prov_add_loaded_parameter :: proc(set: ^Region_Set, direct: Region_Set, read: Region_Read) {
	region_merge(set, direct)
	params := direct.params
	for index in next_region_param(&params) {
		region_add_loaded_param(set, index, read)
	}
}

// design.md "Allocator regions and region provenance": what the storage `argument`'s
// carriers point at holds and, when `loaded`, what their carriers lead to at every load
// below, for a parameter's region read at a load below what it names, or read through
// the carrier parameter itself. A parameter of this body reached here with carriers in
// it is one more load below for this body's callers (`prov_region_content_at`). A `read`
// of owners leaves the allocator handles there out: a handle beside them backs none of
// them (`Region_Read`); one of handles alone finds only those. `known` says whether every target the argument may have was found,
// so the walk left none of what it views out.
@(private)
prov_reached_regions :: proc(graph: ^Flow_Graph, argument: Value_Id, read: Region_Read, loaded: bool) -> (out: Region_Set, known: bool) {
	Walk :: struct {
		graph:   ^Flow_Graph,
		seen:    Written_Alias_Visits,
		out:     Region_Set,
		read:    Region_Read,
		loaded:  bool,
	}
	walk :: proc(w: ^Walk, target: Storage_Id, at: []Proj_Step) {
		if target == 0 {
			return
		}
		graph := w.graph
		c := graph.k.c
		bounded, first := prov_first_alias_visit(graph, &w.seen, target, at, false)
		if !first {
			return
		}
		root := prov_root_for_storage(graph, target)
		type := prov_type_at(c, prov_storage(graph, target).type, bounded)
		alone := w.read == .Handles_Alone
		if w.read == .Handles || w.read == .Viewed {
			region_merge(&w.out, prov_region_content_at(graph, root, bounded, .All))
		} else {
			for field in region_field_shape(c, type, graph.alloc) {
				if region_field_is_allocator(c, type, field) != alone { continue }
				region_merge(&w.out, prov_region_content_at(graph, root, prov_concat_path(graph, bounded, field.path), field.own ? .Own : .All))
			}
			// The handles this body's parameter leads to are its caller's to find.
			if index, own := prov_param_index(graph, graph.roots[int(root)].symbol); alone && own && prov_type_leads_to_allocator(c, type) {
				region_remove_param(&w.out, index)
				region_add_loaded_param(&w.out, index, .Handles_Alone)
			}
		}
		if !w.loaded { return }
		for carrier in carrier_shape(c, type) {
			for alias in prov_written_aliases_of(graph, target, prov_concat_path(graph, bounded, carrier.steps)) {
				walk(w, alias.target, alias.at)
			}
		}
	}
	w := Walk{graph = graph, seen = make(Written_Alias_Visits, graph.alloc), read = read, loaded = loaded}
	aliases := prov_value_aliases(graph, argument)
	// A target standing for what a parameter's carriers lead to says nothing of where.
	known = len(aliases) > 0
	for alias in aliases {
		known &&= alias.target != 0 && !alias.loaded
		walk(&w, alias.target, alias.at)
	}
	return w.out, known
}

// design.md "Allocator regions and region provenance": the regions of the allocator
// handles and providers that `argument` holds or leads to at any load, one of which a
// call the checker cannot follow may build an owner with. Where what the argument
// points at is not known, all that it views. A provider that is not `lent` moves
// into the callee, whose own region it then provides.
@(private)
prov_argument_handles :: proc(graph: ^Flow_Graph, argument: Value_Id, lent := true) -> Region_Set {
	out: Region_Set
	if argument == 0 || !prov_type_leads_to_allocator(graph.k.c, prov_value(graph, argument).type) { return out }
	c := graph.k.c
	type := prov_value(graph, argument).type
	if type_is_carrier(c, type) || type_carries_borrow(c, type).any {
		out, _ = prov_reached_regions(graph, argument, .Handles_Alone, loaded = true)
		for alias in prov_value_aliases(graph, argument) {
			if alias.target == 0 {
				region_merge(&out, prov_storage_region(graph, argument))
				break
			}
		}
	}
	for field in region_field_shape(c, type, graph.alloc) {
		if region_field_is_allocator(c, type, field) {
			region_merge(&out, prov_result_region_at(graph, argument, field.path, .All))
		}
	}
	if lent && type_carries_provider(c, type) {
		region_merge(&out, prov_provided_region(graph, argument))
	}
	region_merge(&out, prov_provider_viewed_by(graph, argument))
	return out
}

// design.md "@(concurrent_regions)": every region the promise for `argument`
// covers: those of what it names, handles included, those the providers it holds
// provide, and those of what its carriers lead to at every load.
@(private)
prov_promised_regions :: proc(graph: ^Flow_Graph, argument: Value_Id) -> Region_Set {
	out := prov_used_region(graph, argument)
	if type_carries_provider(graph.k.c, prov_value(graph, argument).type) {
		region_merge(&out, prov_provided_region(graph, argument))
	}
	region_merge(&out, prov_provider_viewed_by(graph, argument))
	reached, _ := prov_reached_regions(graph, argument, .Handles, loaded = true)
	region_merge(&out, reached)
	return out
}

// design.md "@(allocator_reset)": an allocator read through a carrier of unknown
// targets, which found nothing, is one the analysis cannot name.
@(private = "file")
prov_unnamed_allocator :: proc(graph: ^Flow_Graph, set: Region_Set, known: bool, type: Type_Id) -> Region_Set {
	out := set
	if !known && region_is_empty(out) && type != INVALID_TYPE && prov_holds_allocator(graph.k.c, type) {
		out.unknown = true
	}
	return out
}

// design.md "@(allocator_reset)": a read of `type` through `carrier`, whose targets are not
// all known, is in what the carrier views, and names an allocator the analysis cannot name
// only if what it reads holds one: a handle beside it in the pointee backs none of it.
@(private = "file")
prov_unknown_target_read :: proc(graph: ^Flow_Graph, carrier: Value_Id, found: Region_Set, type: Type_Id) -> Region_Set {
	out := found
	prov_merge_read_through(graph.k.c, &out, prov_viewed_region(graph, carrier, whole = false), type)
	return prov_unnamed_allocator(graph, out, false, type)
}

// Merges into `out` a read of a `type` value through a carrier that views `viewed`.
// A value holding carriers of its own, as `p^` with `p: ^Reader`, leads below what a
// parameter in `viewed` names, as a carrier read out of one does
// (`prov_region_content_at`); what it is decides what earlier reads of carriers
// viewed (`region_read_through`).
@(private = "file")
prov_merge_read_through :: proc(c: ^Compiler, out: ^Region_Set, viewed: Region_Set, type: Type_Id) {
	region_merge(out, viewed)
	read := prov_region_read(c, type)
	if type_carries_borrow(c, type).any {
		prov_add_loaded_parameter(out, viewed, read)
	}
	region_read_through(out, read)
}

@(private = "file")
prov_read_region :: proc(graph: ^Flow_Graph, id: Value_Id) -> Region_Set {
	out, known := prov_read_storage_regions(graph, id, nil, .All)
	if known { return out }
	if carrier := prov_place_carrier(graph, id); carrier != 0 {
		return prov_unknown_target_read(graph, carrier, out, prov_value(graph, id).type)
	}
	operand: Value_Id
	#partial switch form in prov_value(graph, id).form {
	case Prov_Form_Index:
		operand = form.operand
	case Prov_Form_Selector:
		if form.field {
			operand = form.operand
		}
	}
	if operand == 0 {
		return out
	}
	region_merge(&out, prov_storage_region(graph, operand))
	return prov_unnamed_allocator(graph, out, false, prov_value(graph, id).type)
}

// A loop element is in the storage of what the loop iterates. A `&mut` leaf,
// `traversed`, names it there at `element` below what the loop iterates, so
// what is stored through the leaf is in that storage too (design.md "Allocator
// regions and region provenance"), as for a borrowed case binding.
//
// `next` is a protocol loop's, whose owned element is its result instead
// (`prov_owned_step_region`).
@(private)
prov_bind_element_region :: proc(
	graph: ^Flow_Graph, id: Symbol_Id, iterable: Value_Id, element: []Proj_Step = nil, traversed := false, next := INVALID_SYMBOL,
) {
	prov_effect_scope(
		graph, prov_effect_active(graph) && prov_effect_symbol_relevant(graph, id),
		Prov_Effect_Element{id, iterable, prov_effect_copy(graph, element), traversed, next},
	)
	c := graph.k.c
	sym := symbol_of(c, id)
	if sym == nil || !prov_type_has_region(c, sym.type) {
		return
	}
	if traversed {
		prov_bind_traversal_aliases(graph, id, iterable, element)
		if prov_aliases_settle(graph.region_aliases[id]) { return }
	}
	set, step := prov_owned_step_region(graph, sym, next)
	source := prov_value(graph, iterable).type
	stored := element != nil && prov_type_stores_elements(c, source)
	if stored {
		prov_note_binding_alias(graph, id, iterable, element)
	} else {
		prov_note_yielded_alias(graph, id, iterable)
	}
	views := type_is_carrier(c, source)
	// design.md "Region tracking": a container's own allocation is separate from its
	// elements' regions, so what is taken from the element is in those alone.
	if stored && step == .Storage && !traversed && !views && !type_is_carrier(c, sym.type) {
		prov_define_value_regions(graph, prov_root_for_symbol(graph, id), nil, iterable, element)
		return
	}
	if step != .Result {
		region_merge(&set, prov_storage_region(graph, iterable))
	}
	switch step {
	case .Result:
	case .Iterator:
		// The iterator was made from what the loop iterates, so what it leads to is
		// what that names, there above, or its carriers lead to, handles included.
		reached, _ := prov_reached_regions(graph, iterable, .Handles, loaded = true)
		region_merge(&set, reached)
	case .Storage:
		// An iterator that hands out views, as `chunks_mut`'s does, is a record and
		// no view itself: what it yields views what its own carriers do.
		if prov_type_is_view_carrier(c, sym.type) && !views {
			region_merge(&set, prov_viewed_region(graph, iterable))
		}
	}
	if !region_is_empty(set) {
		prov_merge_region_of(graph, id, set)
	}
}

// Whether a loop over a value of `type` reads elements stored in it or in what it
// views, one step below it; an iterator, as `chunks_mut`'s, makes its own.
@(private)
prov_type_stores_elements :: proc(c: ^Compiler, type: Type_Id) -> bool {
	#partial switch underlying_kind(c, type) {
	case .Array, .Dynamic_Array, .Map, .Slice: return true
	}
	return false
}

// Where a loop element's regions come from: the storage the loop iterates; the
// result of a protocol loop's `next` alone; or that and what its iterator leads to.
@(private = "file")
Prov_Step_Source :: enum { Storage, Result, Iterator }

// design.md "Yield modes": an owned element is what `next` handed back, so it is
// in what `next`'s result is (design.md "Procedure result contracts"), as the
// result of a `next` called by hand is, and not in what the loop iterates: an
// item a channel's receiver hands out was never in the region the receiver is.
// `set` is what that result names besides `next`'s parameters. A result that
// names them is also in what the iterator leads to. An element of a loop with no
// `next` (`INVALID_SYMBOL`), lent, or holding a borrow, whose views are in the
// storage they view, or handed back by a `next` with no body to summarize, is in
// the storage the loop iterates.
@(private = "file")
prov_owned_step_region :: proc(graph: ^Flow_Graph, sym: ^Symbol, next: Symbol_Id) -> (set: Region_Set, step: Prov_Step_Source) {
	c := graph.k.c
	if next == INVALID_SYMBOL || sym.borrowed_binding != .None || type_carries_borrow(c, sym.type).any || !prov_has_direct_body(c, next) {
		return {}, .Storage
	}
	prov_note_summary_dependency(graph, next)
	// A summary still to be made names nothing yet, as at a direct call.
	summary, _ := result_summary(c, next)
	set = Region_Set{default = summary.region.default, unknown = summary.region.unknown}
	return set, region_is_parameter_backed(summary.region) ? .Iterator : .Result
}

// The storage a `&mut` loop leaf names: where the source is, or what its
// carriers may reach, with an unresolved alternative when that is not all
// known (`Prov_Region_Alias`).
@(private = "file")
prov_bind_traversal_aliases :: proc(graph: ^Flow_Graph, id: Symbol_Id, iterable: Value_Id, element: []Proj_Step) {
	carrier := type_is_carrier(graph.k.c, prov_value(graph, iterable).type)
	aliases := make([dynamic]Prov_Region_Alias, graph.alloc)
	uncertain := false
	add :: proc(graph: ^Flow_Graph, id: Symbol_Id, aliases: ^[dynamic]Prov_Region_Alias, uncertain: ^bool, root: Root_Id, path: []Proj_Step, from: Value_Id = 0) {
		if root == NO_ROOT || prov_region_alias_reaches(graph, root, id) {
			uncertain^ = true
		} else {
			append(aliases, Prov_Region_Alias{root = root, path = path, from = from})
		}
	}
	if root, path, named := prov_value_place_of(graph, iterable); named && !carrier {
		add(graph, id, &aliases, &uncertain, root, prov_concat_path(graph, path, element), iterable)
	} else {
		below := carrier ? nil : prov_path_below_carrier(graph, iterable)
		for target in prov_written_targets(graph, iterable, as_place = !carrier) {
			at := prov_concat_path(graph, prov_concat_path(graph, target.at, below), element)
			add(graph, id, &aliases, &uncertain, prov_root_for_storage(graph, target.target), at)
		}
	}
	if uncertain || len(aliases) == 0 {
		append(&aliases, Prov_Region_Alias{root = NO_ROOT})
	}
	graph.region_aliases[id] = aliases[:]
}

// The value a `return` hands back, or the error an `or_return` propagates into
// `result`; its region is read where a deferred reset needs it.
Prov_Returning :: struct {
	value:      Value_Id,
	copies:     bool, // the return hands back a copy of `value`, a borrowed place
	propagated: Maybe(Prov_Form_Error),
	result:     Type_Id,
	span:       Span,
}

// Exact constructor facts: backing storage is separate from payload fields,
// and a fallible result keeps each variant under its own field step.
@(private = "file")
prov_constructed_region_at :: proc(graph: ^Flow_Graph, id: Value_Id, path: []Proj_Step, query: Region_Query) -> (Region_Set, bool) {
	c := graph.k.c
	out := Region_Set{}
	value := prov_value(graph, id)
	form := value.form.(Prov_Form_Call)
	v, bound := form.call, prov_bound_values(form)
	payload, fallible := shared_constructor_payload(c, v)
	shared_copy := prov_call_keeps_shared_handle(graph, v, value.type)
	if payload == nil && !shared_copy { return out, false }
	path := path
	if shape, ok := fallible_of(graph.k.c, value.type); ok && (fallible || shared_copy) {
		if len(path) == 0 || path[0].kind != .Field || path[0].lo != i64(shape.success) { return out, true }
		path = path[1:]
	}
	// The payload is the first bound argument.
	if shared_copy { return prov_source_region_at(graph, bound[0], path, query), true }
	if len(path) == 0 { return prov_allocation_region(graph, bound), true }
	if expression_is_borrowed_place(payload) {
		return prov_clone_region_at(graph, bound, prov_value(graph, bound[0]).type, path[1:], query), true
	}
	return prov_result_region_at(graph, bound[0], path[1:], query), true
}

// Whether a logical copy can keep an input's allocation instead of allocating
// fresh storage. Mutable containers only qualify through their contents.
@(private = "file")
prov_type_shares_region :: proc(c: ^Compiler, type: Type_Id) -> bool {
	for content in region_field_shape(c, type, context.temp_allocator) {
		part := prov_type_at(c, type, content.path)
		if type_underlying(c, part) == TYPE_STRING || type_is_shared_handle(c, part) || type_is_carrier(c, part) { return true }
		// An aggregate leaf is a precision cut, not proof of independent storage.
		if !content.own {
			#partial switch underlying_kind(c, part) {
			case .Struct, .Union, .Array, .Dynamic_Array, .Map, .Box: return true
			}
		}
	}
	return false
}

// Whether a call on a shared handle gives back a handle to its control block: a
// strong copy, a weak handle, or a successful upgrade.
@(private = "file")
prov_call_keeps_shared_handle :: proc(graph: ^Flow_Graph, v: ^Expr_Call, type: Type_Id) -> bool {
	return prov_receiver_is_shared_handle(graph, v) && len(v.bound) > 0 && prov_type_or_wrapped(graph.k.c, type, type_is_shared_handle)
}

// The region of a call result: a direct summary substituted by position, or
// conservative input dependencies when no body is available.
@(private)
prov_call_region :: proc(graph: ^Flow_Graph, id: Value_Id, result_type: Type_Id) -> Region_Set {
	c := graph.k.c
	out := Region_Set{}
	form := prov_value(graph, id).form.(Prov_Form_Call)
	v, bound := form.call, prov_bound_values(form)
	// What a returned view is backed by is what it views (`prov_call_viewed_region`). A
	// diverging call's value is never produced, so it is in no region.
	if !prov_type_has_region(c, result_type) || prov_type_is_view_carrier(c, result_type) || call_diverges(c, v) {
		return out
	}
	if transfer := prov_value_transfer(graph, id); transfer != nil {
		return prov_transfer_region(graph, transfer, nil, .All)
	}
	// design.md "Shared ownership": the control block is an allocation of
	// the selected allocator, even though its library record holds a raw pointer.
	if payload, _ := shared_constructor_payload(c, v); payload != nil {
		region_merge(&out, prov_allocation_region(graph, bound))
		if expression_is_borrowed_place(payload) {
			region_merge(&out, prov_clone_region_at(graph, bound, prov_value(graph, bound[0]).type, nil))
		} else {
			region_merge(&out, prov_region_of(graph, bound[0]))
		}
		return out
	}
	// Strong copies, weak handles, and successful upgrades keep the same
	// control block and therefore its region.
	if prov_call_keeps_shared_handle(graph, v, result_type) {
		return prov_storage_region(graph, bound[0])
	}
	// design.md "Allocator regions and region provenance": a copy of text is in
	// the region of the allocator it was copied into and in none of the text it
	// read; a string's `clone` shares its source's allocation.
	if text_call_copies(v) {
		return Region_Set{default = true}
	}
	if sym := symbol_of(c, v.resolution.symbol); sym != nil {
		#partial switch sym.builtin {
		case .Default_Allocator:
			return Region_Set{default = true}
		case .Strings_Allocate:
			// The primitive under `strings.copy`, the builder's `copy_string`, and
			// `fmt.to_string`: new storage from its allocator operand.
			return prov_allocation_region(graph, bound)
		}
	}
	// Also here, because a stored call result is consulted before `prov_region_of`.
	if set, ok := prov_handle_region(graph, v, prov_receiver_value(form.arguments)); ok {
		return set
	}
	// A fixed arena has no region parent; its buffer is an ordinary loan.
	if call_provider_op(c, v) == .Open_Fixed {
		return out
	}
	callee := call_contract_declaration(c, v)
	direct := prov_has_direct_body(c, callee)
	prov_note_summary_dependency(graph, callee)
	if summary, found := result_summary(c, callee); found {
		region_merge(&out, prov_substitute_region(graph, form, summary.region))
	}
	if direct {
		return out
	}
	info := underlying_info(c, call_proc_type(c, v))
	for argument, index in bound {
		if argument == 0 {
			continue
		}
		moved := param_mode_at(info, index) == .Move
		if moved || prov_holds_allocator(c, prov_value(graph, argument).type) {
			// design.md "Allocator regions and region provenance": without a body
			// to follow, an owner built with an allocator argument takes its
			// region. A direct call's summary already names the allocators its
			// result is built with, so one the body never uses backs nothing.
			region_merge(&out, prov_region_of(graph, argument))
		} else if prov_type_shares_region(c, result_type) {
			// Without a body to follow, logical copies may retain borrowed inputs,
			// even when a destination allocator is also supplied.
			region_merge(&out, prov_storage_region(graph, argument))
		}
	}
	// A procedure value is one of the procedures the program uses as a value, so
	// its result is in what any of them returns theirs in (design.md "Allocator
	// regions and region provenance"). Any other call is in an unknown region
	// unless an argument names one.
	targets, known := procedure_value_targets(c, v)
	for target in targets {
		prov_note_summary_dependency(graph, target)
		if summary, found := result_summary(c, target); found {
			region_merge(&out, prov_substitute_region(graph, form, summary.region))
		}
	}
	// One that may be any procedure may build its result with a handle its arguments
	// lead to, a `dyn` call's subject included.
	if !known && (type_is_managed(c, result_type) || prov_holds_allocator(c, result_type)) {
		for argument, index in bound {
			region_merge(&out, prov_argument_handles(graph, argument, param_mode_at(info, index) != .Move))
		}
	}
	// A record of views alone is in what they view, which is no allocation of the call's.
	out.unknown ||= !known && region_is_empty(out) && (type_is_managed(c, result_type) || prov_holds_allocator(c, result_type))
	return out
}

// design.md "Allocator regions and region provenance": allocating copies use
// the destination allocator, while strings, shared handles, and borrowed parts
// keep their source regions. Generated clones apply that rule recursively.
Prov_Region_Copy :: struct {
	value: Value_Id,
	allocator: Region_Set,
	as_type: Type_Id,
	prefix: []Proj_Step,
}

@(private = "file")
prov_copy_source_region_at :: proc(graph: ^Flow_Graph, source: Prov_Region_Copy, path: []Proj_Step, query := Region_Query.All) -> Region_Set {
	return prov_source_region_at(graph, source.value, prov_concat_path(graph, source.prefix, path), query, source.as_type)
}

// An explicit clone's regions: `bound[0]` copied into the allocator its other
// operands name.
@(private = "file")
prov_clone_region_at :: proc(graph: ^Flow_Graph, bound: []Value_Id, type: Type_Id, path: []Proj_Step, query := Region_Query.All) -> Region_Set {
	return prov_copied_region_at(graph, Prov_Region_Copy{value = bound[0], allocator = prov_allocation_region(graph, bound)}, type, path, query)
}

// The regions at `path` of a copy of `source` as `type`: new storage in the
// copy's allocator, logical copies keep the source's.
@(private)
prov_copied_region_at :: proc(graph: ^Flow_Graph, source: Prov_Region_Copy, type: Type_Id, path: []Proj_Step, query: Region_Query) -> Region_Set {
	type := type
	for step, index in path {
		if type_is_shared_handle(graph.k.c, type) {
			return prov_copy_source_region_at(graph, source, path, query)
		}
		if hook := lifecycle_of(graph.k.c, type).custom_try_clone; hook != INVALID_SYMBOL {
			return prov_copy_hook_region(graph, source, hook, path[:index], path[index:], query)
		}
		type = prov_type_at(graph.k.c, type, {step})
	}
	return prov_copied_type_region(graph, source, type, path, query)
}

@(private = "file")
prov_allocation_region :: proc(graph: ^Flow_Graph, bound: []Value_Id) -> Region_Set {
	if len(bound) > 1 && bound[1] != 0 { return prov_region_of(graph, bound[1]) }
	return Region_Set{default = true}
}

@(private = "file")
prov_source_region_at :: proc(graph: ^Flow_Graph, id: Value_Id, path: []Proj_Step, query := Region_Query.All, as_type := INVALID_TYPE) -> Region_Set {
	value := prov_value(graph, id)
	if address, ok := value.form.(Prov_Form_Unary); ok && address.op == .Amp {
		return prov_result_region_at(graph, address.operand, path, query)
	}
	if type_is_carrier(graph.k.c, value.type) {
		return prov_storage_region(graph, id)
	}
	return prov_result_region_at(graph, id, path, query, as_type)
}

// Merges into `out` what `contents` hold at `path`, each entry's own query and
// depth applied; false when none is there.
@(private = "file")
prov_merge_matching_content :: proc(out: ^Region_Set, contents: []Prov_Region_Content, path: []Proj_Step, query: Region_Query) -> (matched: bool) {
	for &content in contents {
		if query == .Own && (!content.own || !prov_same_path(content.path, path)) { continue }
		if content.own && len(content.path) < len(path) { continue }
		if paths_overlap(content.path, path) {
			matched = true
			region_merge(out, content.region)
		}
	}
	return
}

@(private = "file")
prov_copy_hook_region :: proc(graph: ^Flow_Graph, source: Prov_Region_Copy, hook: Symbol_Id, prefix, path: []Proj_Step, query: Region_Query) -> Region_Set {
	c := graph.k.c
	prov_note_summary_dependency(graph, hook)
	summary, known := prov_result_summary(c, hook)
	out := Region_Set{}
	if !known {
		region_merge(&out, prov_copy_source_region_at(graph, source, prefix))
		region_merge(&out, source.allocator)
		return out
	}
	set := summary.region
	if len(path) > 0 || query != .All {
		projected_path := path
		if shape, ok := fallible_of(graph.k.c, summary.content_type); ok {
			projected_path = prov_concat_path(graph, prov_extend(graph, nil, proj_field(shape.success)), path)
		}
		projected: Region_Set
		if prov_merge_matching_content(&projected, summary.region_content, projected_path, query) { set = projected }
	}
	if region_has_param(set, 0) { region_merge(&out, prov_copy_source_region_at(graph, source, prefix)) }
	if region_has_param(set, 1) { region_merge(&out, source.allocator) }
	out.default ||= set.default
	out.unknown ||= set.unknown
	return out
}

@(private = "file")
prov_copied_type_region :: proc(graph: ^Flow_Graph, source: Prov_Region_Copy, type: Type_Id, path: []Proj_Step, query: Region_Query, depth := 0) -> Region_Set {
	c := graph.k.c
	out := Region_Set{}
	if !prov_type_has_region(c, type) { return out }
	if depth > REGION_SHAPE_DEPTH {
		region_merge(&out, prov_copy_source_region_at(graph, source, path))
		region_merge(&out, source.allocator)
		return out
	}
	if type_underlying(c, type) == TYPE_STRING || type_is_allocator(c, type) || type_is_shared_handle(c, type) || type_is_carrier(c, type) {
		return prov_copy_source_region_at(graph, source, path, query)
	}
	if hook := lifecycle_of(c, type).custom_try_clone; hook != INVALID_SYMBOL {
		return prov_copy_hook_region(graph, source, hook, path, nil, query)
	}
	info := underlying_info(c, type)
	if info == nil { return out }
	if query == .Own {
		if info.kind == .Dynamic_Array || info.kind == .Map || info.kind == .Box {
			return source.allocator
		}
		return out // a generated inline copy is fresh
	}
	#partial switch info.kind {
	case .Struct:
		for field, index in info.fields {
			if sym := symbol_of(c, field); sym != nil {
				region_merge(&out, prov_copied_type_region(graph, source, sym.type, prov_extend(graph, path, proj_field(index)), query, depth + 1))
			}
		}
	case .Union:
		for variant, index in info.variants {
			if variant != TYPE_VOID { region_merge(&out, prov_copied_type_region(graph, source, variant, prov_extend(graph, path, proj_field(index)), query, depth + 1)) }
		}
	case .Array, .Dynamic_Array, .Box, .Map:
		if info.kind != .Array { region_merge(&out, source.allocator) }
		elements := prov_extend(graph, path, proj_wild())
		if info.kind == .Map {
			region_merge(&out, prov_copied_type_region(graph, source, info.key, prov_extend(graph, elements, proj_field(PROJ_MAP_KEY)), query, depth + 1))
			elements = prov_extend(graph, elements, proj_field(PROJ_MAP_VALUE))
		}
		region_merge(&out, prov_copied_type_region(graph, source, info.element, elements, query, depth + 1))
	}
	return out
}

// What a parameter's argument gives a region that read it so (`prov_substitute_region`).
Prov_Argument_Read :: struct {
	parameter: int,
	named:     Region_Read,
	below:     Maybe(Region_Read),
}

// What a call's arguments gave the regions already substituted. A callee's rows
// read the same few arguments the same way, thousands of times where it takes a
// whole program's state, and each answer walks all the argument leads to. Shared
// only by substitutions that no store of the call comes between.
Prov_Argument_Regions :: map[Prov_Argument_Read]Region_Set

// `summary`, a region in the callee's terms, in this body's. Substitutions of one
// call may share `taken`.
@(private)
prov_substitute_region :: proc(graph: ^Flow_Graph, form: Prov_Form_Call, summary: Region_Set, taken: ^Prov_Argument_Regions = nil) -> Region_Set {
	out := Region_Set{}
	bound := prov_bound_values(form)
	// A parameter's region takes what the argument names and, when the callee read
	// it at a load below, what the argument's carriers lead to. What the callee read
	// at each level decides what this body's carriers there view
	// (`region_read_through`): `read_text(r)` reading `r.holder^.text`, or
	// `read_text(holder)` reading `holder^.text`, reads owners alone through the
	// carrier this body was handed, and the handles beside them back none of it.
	merge_argument :: proc(graph: ^Flow_Graph, out: ^Region_Set, argument: Value_Id, lent: bool, named: Region_Read, below: Maybe(Region_Read)) {
		if argument == 0 { return }
		if named == .Handles_Alone {
			region_merge(out, prov_argument_handles(graph, argument))
			return
		}
		part: Region_Set
		known := false
		if named == .Owners && prov_type_is_view_carrier(graph.k.c, prov_value(graph, argument).type) {
			part, known = prov_reached_regions(graph, argument, .Owners, loaded = false)
		}
		if !known {
			part = prov_storage_region(graph, argument)
		}
		// A provider lent to the callee stands for the region it provides as well
		// as the one backing it, as `arena.allocator()` there names it. One moved into
		// the callee provides that body's region, which a summary leaves out.
		if lent && type_carries_provider(graph.k.c, prov_value(graph, argument).type) {
			region_merge(&part, prov_provided_region(graph, argument))
		}
		region_merge(&part, prov_provider_viewed_by(graph, argument))
		region_read_through(&part, named)
		region_merge(out, part)
		if read, loaded := below.?; loaded {
			reached, _ := prov_reached_regions(graph, argument, read, loaded = true)
			region_read_through(&reached, read)
			region_merge(out, reached)
		}
	}
	// A pack built from separate arguments has no bound value: the parameter's
	// region is its elements'.
	merge_parameter :: proc(
		graph: ^Flow_Graph, out: ^Region_Set, form: Prov_Form_Call, bound: []Value_Id,
		index: int, named: Region_Read, below: Maybe(Region_Read), taken: ^Prov_Argument_Regions,
	) {
		read := Prov_Argument_Read{index, named, below}
		if taken != nil {
			if known, found := taken[read]; found {
				region_merge(out, known)
				return
			}
		}
		region: Region_Set
		if call_packs(form.call, index) {
			for element in form.pack {
				merge_argument(graph, &region, element, true, named, below)
			}
		} else if index < len(bound) {
			lent := proc_parameter_mode(graph.k.c, call_proc_type(graph.k.c, form.call), index) != .Move
			merge_argument(graph, &region, bound[index], lent, named, below)
		}
		if taken != nil { taken[read] = region }
		region_merge(out, region)
	}
	params := summary.params
	for index in next_region_param(&params) {
		below: Maybe(Region_Read)
		if region_has_loaded_param(summary, index) { below = param_read(summary.below, index) }
		merge_parameter(graph, &out, form, bound, index, param_read(summary.named, index), below, taken)
	}
	// design.md "Minimum provenance precision": a summary says neither which
	// parameter past the limit it names nor how it read it, so it names what every
	// argument past the limit names or leads to, and a report says the limit did.
	if summary.crowded_params && len(bound) > REGION_PARAM_LIMIT {
		for index in REGION_PARAM_LIMIT ..< len(bound) {
			merge_parameter(graph, &out, form, bound, index, .Handles, Region_Read.Handles, taken)
		}
		out.crowded_params = true
	}
	out.default ||= summary.default
	out.unknown ||= summary.unknown
	// Summary-local regions are reported in their own body, not substituted.
	return out
}

// Each summarized result field's region at the call site, or nil to use the
// whole-result region.
@(private)
prov_call_region_content :: proc(graph: ^Flow_Graph, id: Value_Id) -> []Prov_Region_Content {
	form := prov_value(graph, id).form.(Prov_Form_Call)
	v := form.call
	if transfer := prov_value_transfer(graph, id); transfer != nil {
		out := region_field_shape(graph.k.c, prov_value(graph, id).type, graph.alloc)
		for &content in out {
			content.region = prov_transfer_region(graph, transfer, content.path, content.own ? .Own : .All)
		}
		return out
	}
	callee := call_contract_declaration(graph.k.c, v)
	summary, found := result_summary(graph.k.c, callee)
	if !found || len(summary.region_content) == 0 {
		return nil
	}
	out := make([]Prov_Region_Content, len(summary.region_content), graph.alloc)
	taken := make(Prov_Argument_Regions, graph.alloc)
	for &content, index in summary.region_content {
		out[index] = Prov_Region_Content {
			path = slice.clone(content.path, graph.alloc),
			region = prov_substitute_region(graph, form, content.region, &taken),
			handle = content.handle,
			own = content.own,
		}
	}
	return out
}
