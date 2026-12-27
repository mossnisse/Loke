// Where a borrow can be inside a value: the vocabulary the provenance solver in
// `borrow.odin` shares with `check.odin`, `ownership_forms.odin` and the emitter,
// which needs no solver state. The region lattice is in `region.odin`, and result
// summaries in `result_summary.odin`.
package lokec

import "core:mem"
import "core:slice"

// design.md "Storage roots and borrow carriers". `rawptr` and `[^]T` carry no
// checked provenance. An Allocator borrows its provider's control block.
// A region provider is a carrier because an arena over a
// caller's buffer holds that buffer; a compiler-known view (a map view or
// iterator) holds only a raw pointer, so its marker is what makes it followed.
type_is_carrier :: proc(c: ^Compiler, type: Type_Id) -> bool {
	if type == INVALID_TYPE {
		return false
	}
	under := type_underlying(c, type)
	if under == TYPE_ALLOCATOR {
		return true
	}
	info := type_of(c, under)
	return info != nil && (info.provider || info.is_view || info.kind in Type_Kinds{.Pointer, .Slice, .String_View, .CString_View, .Dyn})
}

// `^mut T`, `[]mut T`, `dyn mut I` and a mutable view are mutable borrows.
carrier_is_mutable :: proc(c: ^Compiler, type: Type_Id) -> bool {
	info := underlying_info(c, type)
	if info == nil {
		return false
	}
	if info.provider {
		return true // it writes into the buffer it was given
	}
	// A view says so itself: a map's `iter_mut`, or an adapter over a mutable view
	// (design.md "Iteration adapters").
	if info.is_view {
		return info.mutable
	}
	#partial switch info.kind {
	case .Pointer, .Slice, .Dyn:
		return info.mutable
	}
	return false
}

// ----------------------------------------------------- carrier shapes --

// Where inside a value a borrow can be, as `Proj_Step` paths, kept finite by the
// budgets below (design.md "Minimum provenance precision").
CARRIER_DEPTH :: 4
CARRIER_WIDTH :: 64
// `Result_Dependencies.param_loads` keeps a bit per load depth in a `u8`.
#assert(CARRIER_DEPTH <= 8)
// A fixed array up to this length gets a path per element.
CARRIER_ARRAY_ELEMENTS :: 8

// A map entry's key and value are sibling fields of the entry step.
PROJ_MAP_KEY :: 0
PROJ_MAP_VALUE :: 1

// Constant keys per body that get an entry of their own; others use a wildcard
// step overlapping every entry.
MAP_KEY_SLOTS :: 4
// The widest entry (key plus value paths) worth replicating per key.
MAP_KEY_PATH_LIMIT :: 2

// Whether this map type's shape separates constant keys. The place code asks the
// same question, so both agree on how many entries exist.
map_shape_is_keyed :: proc(c: ^Compiler, type: Type_Id) -> bool {
	if cached, found := c.map_keyed[type]; found {
		return cached
	}
	// A map reaching itself keeps one wildcard entry, as does each map on the
	// way back to it, so the answers do not depend on which was asked first.
	if at, open := slice.linear_search(c.map_keying[:], type); open {
		if floor, cycle := c.map_keying_cycle.?; !cycle || at < floor {
			c.map_keying_cycle = at
		}
		return false
	}
	append(&c.map_keying, type)
	at := len(c.map_keying) - 1
	out := false
	if info := underlying_info(c, type); info != nil && info.kind == .Map {
		// Measured with one path per dynamic array, whose elements are replicated
		// after this is decided, as a map's entries are.
		paths := make([dynamic]Carrier_Path, 0, MAP_KEY_PATH_LIMIT + 1, context.temp_allocator)
		carrier_shape_walk(c, info.key, nil, 0, &paths, elements = false)
		carrier_shape_walk(c, info.element, nil, 0, &paths, elements = false)
		out = len(paths) > 0 && len(paths) <= MAP_KEY_PATH_LIMIT
	}
	pop(&c.map_keying)
	if floor, cycle := c.map_keying_cycle.?; cycle && at >= floor {
		out = false
		if at == floor {
			c.map_keying_cycle = nil
		}
	}
	c.map_keyed[type] = out
	return out
}

Carrier_Path :: struct {
	precision: Precision_Loss,
	steps:     []Proj_Step,
	type:      Type_Id, // the leaf carrier, or INVALID_TYPE when truncated
	mutable:   bool,    // for a truncated path, whether any carrier below is
	truncated: bool,    // cut at a limit; stands for every carrier below it
	cut:       Type_Id, // for a truncated path, the type of the value cut
}

Carrier_Reach :: struct {
	any:     bool,
	mutable: bool,
}

// Whether a carrier is reachable inside a type. Only the queried type is cached:
// an intermediate cut short by a visiting ancestor may be wrong on its own.
type_carries_borrow :: proc(c: ^Compiler, type: Type_Id) -> Carrier_Reach {
	if type == INVALID_TYPE {
		return {}
	}
	if cached, found := c.carrier_reach[type]; found {
		return cached
	}
	visiting := make(map[Type_Id]bool, context.temp_allocator)
	reach := carrier_reach_walk(c, type, &visiting)
	c.carrier_reach[type] = reach
	return reach
}

// Whether a callee receiving `type` can write a borrow through it: through a
// mutable carrier, at any depth, to storage that can hold one, as `p^.view =
// values` or `ctx.destination.view = values` does. Searched over the types
// reached, each once, so no depth hides one.
prov_type_reaches_destination :: proc(c: ^Compiler, type: Type_Id) -> bool {
	if cached, found := c.reaches_destination[type]; found {
		return cached
	}
	visited := make(map[Type_Id]bool, context.temp_allocator)
	reaches := type_reaches_destination(c, type, &visited)
	c.reaches_destination[type] = reaches
	return reaches
}

// design.md "Allocator regions and region provenance": whether a callee
// receiving `type` can write an owner through it: through a mutable carrier at
// any depth, whatever it points at, as `outs[0]^ = make(...)` does through
// `outs: ..^mut [dynamic]int`, or through a view, whose hidden subject may be or hold
// one.
prov_type_reaches_mutable :: proc(c: ^Compiler, type: Type_Id) -> bool {
	if cached, found := c.reaches_mutable[type]; found {
		return cached
	}
	visited := make(map[Type_Id]bool, context.temp_allocator)
	reaches := type_reaches_destination(c, type, &visited, owners = true)
	c.reaches_mutable[type] = reaches
	return reaches
}

// design.md "Allocator regions and region provenance": whether a value of `type` holds or
// leads to an allocator handle or a provider at any depth, or to a view, whose hidden
// subject may hold one.
prov_type_leads_to_allocator :: proc(c: ^Compiler, type: Type_Id) -> bool {
	if cached, found := c.leads_to_allocator[type]; found {
		return cached
	}
	leads := false
	reached := make([dynamic]Type_Id, 0, 8, context.temp_allocator)
	append(&reached, type)
	search: for index := 0; index < len(reached); index += 1 {
		leaves := make([dynamic]Type_Id, 0, 4, context.temp_allocator)
		walking := make(map[Type_Id]bool, context.temp_allocator)
		carrier_leaves(c, reached[index], &leaves, &walking)
		for leaf in leaves {
			info := underlying_info(c, leaf)
			if type_is_allocator(c, leaf) || info.provider || info.is_view || info.kind == .Dyn {
				leads = true
				break search
			}
			if info.kind == .Pointer || info.kind == .Slice {
				append_unique(&reached, info.element)
			}
		}
	}
	c.leads_to_allocator[type] = leads
	return leads
}

// design.md "Values that contain borrows": whether a callee receiving `type` can write
// through it at all, a borrow or an owner.
prov_type_is_written_through :: proc(c: ^Compiler, type: Type_Id) -> bool {
	return prov_type_reaches_mutable(c, type) || prov_type_reaches_destination(c, type)
}

// With `owners`, any mutable carrier is a destination, not only one whose
// pointee can hold a borrow, and so is any view.
@(private = "file")
type_reaches_destination :: proc(c: ^Compiler, type: Type_Id, visited: ^map[Type_Id]bool, owners := false) -> bool {
	if visited[type] {
		return false
	}
	visited[type] = true
	for path in carrier_shape(c, type) {
		if path.truncated {
			if truncated_reaches_destination(c, path, visited, owners) {
				return true
			}
			continue
		}
		if carrier_reaches_destination(c, path.type, path.mutable, visited, owners) {
			return true
		}
	}
	return false
}

// Whether a carrier of `type` is a destination itself, or leads to one through
// what it points at.
@(private = "file")
carrier_reaches_destination :: proc(c: ^Compiler, type: Type_Id, mutable: bool, visited: ^map[Type_Id]bool, owners: bool) -> bool {
	info := underlying_info(c, type)
	if info == nil {
		return false
	}
	if mutable && (owners || type_carries_borrow(c, info.element).any) || (owners ? info.kind == .Dyn : dyn_keeps_arguments(c, info)) {
		return true
	}
	return pointee_reaches_destination(c, info.element, visited, owners)
}

// A truncated path names no carrier, so the value it cut is searched instead:
// a mutable carrier in it is a destination, and a read-only one is one or leads
// to one as one on a whole path does, as `ptr: ^Leaf` does with
// `Leaf{out: ^mut ^int}` below the depth budget, and a view whose slot keeps an
// argument does below it.
@(private)
truncated_reaches_destination :: proc(c: ^Compiler, path: Carrier_Path, visited: ^map[Type_Id]bool, owners := false) -> bool {
	if path.mutable {
		return true
	}
	leaves := make([dynamic]Type_Id, 0, 4, context.temp_allocator)
	walking := make(map[Type_Id]bool, context.temp_allocator)
	carrier_leaves(c, path.cut, &leaves, &walking)
	for leaf in leaves {
		if carrier_reaches_destination(c, leaf, false, visited, owners) {
			return true
		}
	}
	return false
}

// design.md "Retaining a borrow": whether the storage a path's carriers name is
// itself a destination, as a mutable carrier's is, or a read-only one's that
// holds an atomic or a lock a borrow can be stored in. A truncated path holds
// every carrier in its cut.
@(private)
path_names_destination :: proc(c: ^Compiler, path: Carrier_Path) -> bool {
	if path.mutable || !path.truncated {
		return path.mutable || carrier_names_synchronized(c, path.type)
	}
	leaves := make([dynamic]Type_Id, 0, 4, context.temp_allocator)
	walking := make(map[Type_Id]bool, context.temp_allocator)
	carrier_leaves(c, path.cut, &leaves, &walking)
	for leaf in leaves {
		if carrier_names_synchronized(c, leaf) {
			return true
		}
	}
	return false
}

// Whether a carrier of `type` points at a synchronized field that can hold a
// borrow, which an atomic operation or a lock's guard writes through a
// read-only carrier. The subject a view hides may hold one, so a view whose
// slot keeps an argument counts.
@(private)
carrier_names_synchronized :: proc(c: ^Compiler, type: Type_Id) -> bool {
	info := underlying_info(c, type)
	return info != nil && (dyn_keeps_arguments(c, info) || synchronized_field_within(c, info.element, borrowing = true) != nil)
}

// design.md "Retaining a borrow": whether `info` is a `dyn` view with a slot
// that may keep an argument in storage the caller owns, `@(escape=stored)` or
// above. The subject is that storage, whatever its hidden type holds and
// whichever capability the view has, since a `self: ^` method stores through
// an atomic.
@(private = "file")
dyn_keeps_arguments :: proc(c: ^Compiler, info: ^Type_Info) -> bool {
	if info.kind != .Dyn {
		return false
	}
	for member in info.members {
		// A read-only view leaves a hole for a slot it cannot call.
		sym := symbol_of(c, member)
		slot := sym == nil ? nil : type_of(c, sym.proc_type)
		if slot == nil {
			continue
		}
		for level in slot.param_escapes {
			if level >= .Stored {
				return true
			}
		}
	}
	return false
}

// Whether what a carrier points at leads to a destination through it, read-only
// or not: a synchronized field that can hold a borrow, as design.md "Retaining a
// borrow" lets an atomic operation or a lock's guard store one through a
// read-only carrier, or a destination reached further down.
@(private = "file")
pointee_reaches_destination :: proc(c: ^Compiler, pointee: Type_Id, visited: ^map[Type_Id]bool, owners: bool) -> bool {
	if synchronized_field_within(c, pointee, borrowing = !owners, owning = owners) != nil {
		return true
	}
	return type_reaches_destination(c, pointee, visited, owners)
}

// The carrier types in a value of `type`, without following any of them; the
// same walk `type_carries_borrow` takes.
@(private = "file")
carrier_leaves :: proc(c: ^Compiler, type: Type_Id, out: ^[dynamic]Type_Id, walking: ^map[Type_Id]bool) {
	if type == INVALID_TYPE || walking[type] {
		return
	}
	if type_is_carrier(c, type) {
		append(out, type)
		return
	}
	info := underlying_info(c, type)
	if info == nil || !type_carries_borrow(c, type).any {
		return
	}
	walking[type] = true
	if payload := shared_payload_type(c, type); payload != INVALID_TYPE {
		carrier_leaves(c, payload, out, walking)
		return
	}
	for part in type_owned_parts(c, info) {
		carrier_leaves(c, part, out, walking)
	}
}

// `carrier_leaves` of one type.
@(private)
type_carrier_leaves :: proc(c: ^Compiler, type: Type_Id, allocator: mem.Allocator) -> []Type_Id {
	leaves := make([dynamic]Type_Id, 0, 4, allocator)
	walking := make(map[Type_Id]bool, context.temp_allocator)
	carrier_leaves(c, type, &leaves, &walking)
	return leaves[:]
}

@(private = "file")
carrier_reach_walk :: proc(c: ^Compiler, type: Type_Id, visiting: ^map[Type_Id]bool) -> Carrier_Reach {
	if type == INVALID_TYPE {
		return {}
	}
	if cached, found := c.carrier_reach[type]; found {
		return cached
	}
	if visiting[type] {
		return {} // the walk already went, or is going, through everything below this
	}
	if type_is_carrier(c, type) {
		return Carrier_Reach{any = true, mutable = carrier_is_mutable(c, type)}
	}
	info := underlying_info(c, type)
	if info == nil {
		return {}
	}
	visiting[type] = true
	out: Carrier_Reach
	if payload := shared_payload_type(c, type); payload != INVALID_TYPE {
		return carrier_reach_walk(c, payload, visiting)
	}
	for part in type_owned_parts(c, info) {
		carrier_reach_join(&out, carrier_reach_walk(c, part, visiting))
	}
	return out
}

@(private = "file")
carrier_reach_join :: proc(into: ^Carrier_Reach, from: Carrier_Reach) {
	into.any ||= from.any
	into.mutable ||= from.mutable
}

// How many loads through a value of this type can still read a borrow: 1 for
// `[]string_view`, 2 for `[]^string_view`. A shape it cannot follow, or one
// deeper than `CARRIER_DEPTH`, answers `CARRIER_DEPTH`.
load_depth :: proc(c: ^Compiler, type: Type_Id, depth := 0) -> int {
	if depth >= CARRIER_DEPTH {
		return CARRIER_DEPTH
	}
	most := 0
	for path in carrier_shape(c, type) {
		if path.truncated {
			return CARRIER_DEPTH
		}
		info := underlying_info(c, path.type)
		if info != nil && (info.kind == .Pointer || info.kind == .Slice) && type_carries_borrow(c, info.element).any {
			most = max(most, 1 + load_depth(c, info.element, depth + 1))
		}
	}
	return min(most, CARRIER_DEPTH)
}

// The carrier paths of what one load through a pointer or slice reads, as
// `[a]` and `[b]` for `[]Pair`; nil for any other carrier.
carrier_pointee_shape :: proc(c: ^Compiler, type: Type_Id) -> []Carrier_Path {
	info := underlying_info(c, type)
	if info == nil || (info.kind != .Pointer && info.kind != .Slice) {
		return nil
	}
	return carrier_shape(c, info.element)
}

// The carrier paths a load through a parameter of `type` may start along: those of what
// a pointer or slice reads first, and a record's own, which holds the first carriers
// itself, so its loads start at `held` 1 below them.
param_load_shape :: proc(c: ^Compiler, type: Type_Id) -> (shape: []Carrier_Path, held: int) {
	if type_is_carrier(c, type) {
		return carrier_pointee_shape(c, type), 0
	}
	return carrier_shape(c, type), 1
}

// Every place inside a value of this type that can hold a borrow.
carrier_shape :: proc(c: ^Compiler, type: Type_Id) -> []Carrier_Path {
	if type == INVALID_TYPE {
		return nil
	}
	if cached, found := c.carrier_shapes[type]; found {
		return cached
	}
	out := make([dynamic]Carrier_Path, 0, 4, c.semantic_allocator)
	carrier_shape_walk(c, type, nil, 0, &out, elements = true)
	if len(out) > CARRIER_WIDTH {
		// Retry with one path per dynamic array before collapsing to one path.
		clear(&out)
		carrier_shape_walk(c, type, nil, 0, &out, elements = false)
	}
	shape := out[:]
	if len(shape) > CARRIER_WIDTH {
		whole := make([]Carrier_Path, 1, c.semantic_allocator)
		whole[0] = carrier_truncated(nil, type, type_carries_borrow(c, type), {.Width})
		shape = whole
	}
	c.carrier_shapes[type] = shape
	return shape
}

@(private = "file")
carrier_shape_walk :: proc(
	c: ^Compiler,
	type: Type_Id,
	prefix: []Proj_Step,
	depth: int,
	out: ^[dynamic]Carrier_Path,
	elements: bool,
) {
	// One path past the width already collapses the shape to its whole value,
	// so no more are collected (or allocated).
	if type == INVALID_TYPE || len(out) > CARRIER_WIDTH {
		return
	}
	if type_is_carrier(c, type) {
		append(out, Carrier_Path {
			precision = path_precision(prefix),
			steps   = prefix,
			type    = type,
			mutable = carrier_is_mutable(c, type),
		})
		return
	}
	reach := type_carries_borrow(c, type)
	if !reach.any {
		return // a scalar subtree, and the one place a cycle of scalars stops
	}
	if depth >= CARRIER_DEPTH {
		append(out, carrier_truncated(prefix, type, reach, {.Depth}))
		return
	}
	info := underlying_info(c, type)
	if info == nil {
		return
	}
	// A shared handle's payload is reached as a box's is.
	if payload := shared_payload_type(c, type); payload != INVALID_TYPE {
		carrier_shape_walk(c, payload, carrier_extend(c, prefix, proj_wild()), depth + 1, out, elements)
		return
	}
	#partial switch info.kind {
	case .Struct:
		for field in info.fields {
			sym := symbol_of(c, field)
			if sym == nil {
				continue
			}
			step := proj_field(int(sym.index))
			carrier_shape_walk(c, sym.type, carrier_extend(c, prefix, step), depth + 1, out, elements)
		}
	case .Union:
		for variant, index in info.variants {
			carrier_shape_walk(c, variant, carrier_extend(c, prefix, proj_field(index)), depth + 1, out, elements)
		}
	case .Array:
		if info.count > 0 && info.count <= CARRIER_ARRAY_ELEMENTS {
			for index in 0 ..< i64(info.count) {
				carrier_shape_walk(c, info.element, carrier_extend(c, prefix, proj_element(index)), depth + 1, out, elements)
			}
			return
		}
		step := proj_wild()
		if info.count > CARRIER_ARRAY_ELEMENTS { step.precision = {.Array_Elements} }
		carrier_shape_walk(c, info.element, carrier_extend(c, prefix, step), depth + 1, out, elements)
	case .Dynamic_Array:
		if elements {
			for index in 0 ..< i64(CARRIER_ARRAY_ELEMENTS) {
				carrier_shape_walk(c, info.element, carrier_extend(c, prefix, proj_dynamic_element(index)), depth + 1, out, elements)
			}
			// Every element past those; an index that names one says it is merged
			// (`prov_index_path_in`).
			rest := proj_range(CARRIER_ARRAY_ELEMENTS, max(i64))
			rest.shifts = true
			carrier_shape_walk(c, info.element, carrier_extend(c, prefix, rest), depth + 1, out, elements)
			return
		}
		merged := proj_wild()
		merged.precision = {.Array_Elements}
		carrier_shape_walk(c, info.element, carrier_extend(c, prefix, merged), depth + 1, out, elements)
	case .Box:
		// A box's payload is reached by the same one wildcard step a place `b^` takes.
		carrier_shape_walk(c, info.element, carrier_extend(c, prefix, proj_wild()), depth + 1, out, elements)
	case .Map:
		// No separate wildcard entry: an unknown key uses a wildcard step, which
		// overlaps every keyed entry.
		entries := 1
		if map_shape_is_keyed(c, type) {
			entries = MAP_KEY_SLOTS
		}
		for entry in 0 ..< entries {
			step := entries == 1 ? proj_wild() : proj_element(i64(entry))
			if entries == 1 { step.precision = {.Map_Width} }
			base := carrier_extend(c, prefix, step)
			carrier_shape_walk(c, info.key, carrier_extend(c, base, proj_field(PROJ_MAP_KEY)), depth + 2, out, elements)
			carrier_shape_walk(c, info.element, carrier_extend(c, base, proj_field(PROJ_MAP_VALUE)), depth + 2, out, elements)
		}
	}
}

// Where a value of one type can be inside another: the steps a place takes to each,
// none for the value itself. `merged` when some path stands for every place below it,
// as a tree's does for its subtrees, or the empty one does for too many to keep.
Type_Places :: struct {
	paths:  [][]Proj_Step,
	merged: bool,
}

// The places in a value of `type` that hold a value of type `inner`, following no
// carrier. An element of a container is any of them.
@(private)
type_places_within :: proc(c: ^Compiler, type, inner: Type_Id) -> Type_Places {
	key := [2]Type_Id{type_underlying(c, type), type_underlying(c, inner)}
	if cached, found := c.type_places[key]; found {
		return cached
	}
	paths := make([dynamic][]Proj_Step, 0, 2, c.semantic_allocator)
	holds := make(map[[2]Type_Id]bool, context.temp_allocator)
	merged := type_places_walk(c, type, key[1], nil, &paths, &holds)
	if len(paths) > CARRIER_WIDTH {
		clear(&paths)
		append(&paths, nil)
		merged = true
	}
	places := Type_Places{paths[:], merged}
	c.type_places[key] = places
	return places
}

// Adds to `paths` the places at and below `prefix`, and says whether some path stands
// for all below it: that of a value which may hold another of its own type. `holds` is
// what `type_holds` answered in this walk.
@(private = "file")
type_places_walk :: proc(
	c: ^Compiler, type, inner: Type_Id, prefix: []Proj_Step, paths: ^[dynamic][]Proj_Step, holds: ^map[[2]Type_Id]bool,
) -> (merged: bool) {
	if type == INVALID_TYPE || len(paths) > CARRIER_WIDTH {
		return false
	}
	under := type_underlying(c, type)
	below := type_holds(c, under, inner, holds)
	merged = below && type_holds(c, under, under, holds)
	if under == inner || merged {
		append(paths, prefix)
	}
	if merged || !below {
		return
	}
	info := type_of(c, under)
	if payload := shared_payload_type(c, type); payload != INVALID_TYPE {
		return type_places_walk(c, payload, inner, carrier_extend(c, prefix, proj_wild()), paths, holds)
	}
	#partial switch info.kind {
	case .Struct:
		for field in info.fields {
			if sym := symbol_of(c, field); sym != nil {
				merged |= type_places_walk(c, sym.type, inner, carrier_extend(c, prefix, proj_field(int(sym.index))), paths, holds)
			}
		}
	case .Union:
		for variant, index in info.variants {
			merged |= type_places_walk(c, variant, inner, carrier_extend(c, prefix, proj_field(index)), paths, holds)
		}
	case .Array, .Dynamic_Array, .Box:
		step := proj_wild()
		step.shifts = info.kind == .Dynamic_Array
		for part in type_parts(c, info) {
			merged |= type_places_walk(c, part, inner, carrier_extend(c, prefix, step), paths, holds)
		}
	case .Map:
		entry := carrier_extend(c, prefix, proj_wild())
		merged |= type_places_walk(c, info.key, inner, carrier_extend(c, entry, proj_field(PROJ_MAP_KEY)), paths, holds)
		merged |= type_places_walk(c, info.element, inner, carrier_extend(c, entry, proj_field(PROJ_MAP_VALUE)), paths, holds)
	}
	return
}

// Whether a value of the underlying type `type` may have one of `inner` inside it,
// following no carrier.
@(private = "file")
type_holds :: proc(c: ^Compiler, type, inner: Type_Id, holds: ^map[[2]Type_Id]bool) -> bool {
	key := [2]Type_Id{type, inner}
	if known, found := holds[key]; found {
		return known
	}
	reached := make([dynamic]Type_Id, 0, 8, context.temp_allocator)
	append(&reached, type)
	found := false
	search: for index := 0; index < len(reached); index += 1 {
		if type_is_carrier(c, reached[index]) {
			continue
		}
		parts: []Type_Id
		if payload := shared_payload_type(c, reached[index]); payload != INVALID_TYPE {
			parts = slice.clone([]Type_Id{payload}, context.temp_allocator)
		} else if info := type_of(c, reached[index]); info != nil {
			parts = type_owned_parts(c, info)
		}
		for part in parts {
			under := type_underlying(c, part)
			if under == inner {
				found = true
				break search
			}
			append_unique(&reached, under)
		}
	}
	holds[key] = found
	return found
}

// Whether a value of `type` is or may have a `string` inside it.
@(private)
type_holds_string :: proc(c: ^Compiler, type: Type_Id) -> bool {
	under := type_underlying(c, type)
	holds := make(map[[2]Type_Id]bool, context.temp_allocator)
	return under == TYPE_STRING || type_holds(c, under, TYPE_STRING, &holds)
}

// Whether a value of `type` may lead to one of `inner`, through any number of carriers, or
// to storage its type does not tell, as through a `rawptr`. Everything may lead to an
// `inner` that is not known, and to bytes, as which trusted code may view any storage.
@(private)
type_may_lead_to :: proc(c: ^Compiler, type, inner: Type_Id) -> bool {
	wanted := type_underlying(c, inner)
	if inner == INVALID_TYPE || wanted == TYPE_U8 {
		return true
	}
	reached := make([dynamic]Type_Id, 0, 8, context.temp_allocator)
	append(&reached, type_underlying(c, type))
	for index := 0; index < len(reached); index += 1 {
		if reached[index] == wanted {
			return true
		}
		info := type_of(c, reached[index])
		if info == nil {
			return true
		}
		parts := type_owned_parts(c, info)
		if payload := shared_payload_type(c, reached[index]); payload != INVALID_TYPE {
			parts = slice.clone([]Type_Id{payload}, context.temp_allocator)
		}
		#partial switch info.kind {
		case .Raw_Pointer, .C_Pointer, .Proc, .Dyn, .Allocator:
			return true
		case .Pointer, .Slice:
			parts = slice.clone([]Type_Id{info.element}, context.temp_allocator)
		}
		for part in parts { append_unique(&reached, type_underlying(c, part)) }
	}
	return false
}

// Whether some load through the carriers in a value of `type` may read a mutable carrier,
// however many loads down. What a `dyn` view points at is of a type the program converts
// to one, or of any type for a view printing makes, whose witnesses are not all known yet
// (`transfer_facts_walk`).
@(private)
type_leads_to_mutable :: proc(c: ^Compiler, type: Type_Id) -> bool {
	if cached, found := c.leads_to_mutable[type]; found {
		return cached
	}
	leads := false
	reached := make([dynamic]Type_Id, 0, 8, context.temp_allocator)
	append(&reached, type)
	for index := 0; index < len(reached) && !leads; index += 1 {
		leads = index > 0 && type_carries_borrow(c, reached[index]).mutable
		leaves := make([dynamic]Type_Id, 0, 4, context.temp_allocator)
		walking := make(map[Type_Id]bool, context.temp_allocator)
		carrier_leaves(c, reached[index], &leaves, &walking)
		for leaf in leaves {
			info := underlying_info(c, leaf)
			if info.kind == .Dyn {
				leads ||= interface_is_printing(c, info.dyn_interface)
				for witness in view_witness_types(c, info) { append_unique(&reached, witness) }
			}
			// A container's view leads to what the container does.
			if info.is_view && info.key != INVALID_TYPE { append_unique(&reached, info.key) }
		}
		for below in types_pointed_at(c, {reached[index]}, context.temp_allocator) { append_unique(&reached, below) }
	}
	c.leads_to_mutable[type] = leads
	return leads
}

// Whether a value of `type` holds a mutable carrier, or leads to one.
@(private)
type_holds_or_leads_to_mutable :: proc(c: ^Compiler, type: Type_Id) -> bool {
	return type_carries_borrow(c, type).mutable || type_leads_to_mutable(c, type)
}

// The types one load through `types` reads: what every pointer and slice in a value
// of one of them points at. Any other carrier says nothing of what it views.
@(private)
types_pointed_at :: proc(c: ^Compiler, types: []Type_Id, allocator: mem.Allocator) -> []Type_Id {
	leaves := make([dynamic]Type_Id, 0, 4, context.temp_allocator)
	for type in types {
		walking := make(map[Type_Id]bool, context.temp_allocator)
		carrier_leaves(c, type, &leaves, &walking)
	}
	out := make([dynamic]Type_Id, 0, len(leaves), allocator)
	for leaf in leaves {
		if info := underlying_info(c, leaf); info.kind == .Pointer || info.kind == .Slice {
			append_unique(&out, info.element)
		}
	}
	return out[:]
}

@(private = "file")
carrier_truncated :: proc(steps: []Proj_Step, cut: Type_Id, reach: Carrier_Reach, loss: Precision_Loss) -> Carrier_Path {
	return Carrier_Path{steps = steps, type = INVALID_TYPE, mutable = reach.mutable, truncated = true, cut = cut, precision = loss | path_precision(steps)}
}

@(private)
carrier_extend :: proc(c: ^Compiler, prefix: []Proj_Step, step: Proj_Step) -> []Proj_Step {
	return path_extend(prefix, step, c.semantic_allocator)
}

carrier_noun :: proc(c: ^Compiler, type: Type_Id) -> string {
	if type_is_region_provider(c, type) {
		return "region"
	}
	#partial switch underlying_kind(c, type) {
	case .Pointer:      return "pointer"
	case .Slice:        return "slice"
	case .String_View:  return "string view"
	case .CString_View: return "C string view"
	case .Dyn:          return "dyn view"
	}
	return "borrow"
}

