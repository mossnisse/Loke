// The managed containers `[dynamic]T` and `map[K]V` (design.md "Dynamic arrays",
// "Maps"). Both are four-word headers whose all-zero value is empty and usable:
//
//   [dynamic]T   { rawptr data,  int len, int cap, Allocator allocator }
//   map[K]V      { rawptr table, int len, int cap, Allocator allocator }
//
// The storage behind them lives in `runtime/container.c`; the compiler supplies
// each element type's clone, drop, hash, and compare operations.
package lokec

import "core:fmt"

// Header field positions, shared by both containers.
CONTAINER_STORAGE :: 0
CONTAINER_LEN     :: 1
CONTAINER_CAP     :: 2
CONTAINER_ALLOC   :: 3

// The one place a `[dynamic]T` type is created.
dynamic_array_of :: proc(c: ^Compiler, element: Type_Id) -> Type_Id {
	if element == INVALID_TYPE {
		return INVALID_TYPE
	}
	type := intern_type(c, Type_Key{kind = .Dynamic_Array, element = element})
	ensure_container_fields(c, type, "data")
	return type
}

// The one place a `map[K]V` type is created.
map_of :: proc(c: ^Compiler, key: Type_Id, value: Type_Id) -> Type_Id {
	if key == INVALID_TYPE || value == INVALID_TYPE {
		return INVALID_TYPE
	}
	type := intern_type(c, Type_Key{kind = .Map, element = value, key = key})
	ensure_container_fields(c, type, "table")
	return type
}

@(private = "file")
ensure_container_fields :: proc(c: ^Compiler, type: Type_Id, storage: string) {
	info := type_of(c, type)
	if len(info.fields) > 0 {
		return
	}
	info.fields = owned_fields(c, {
		CONTAINER_STORAGE = {storage, TYPE_RAWPTR, false},
		CONTAINER_LEN = {"len", TYPE_INT, false},
		CONTAINER_CAP = {"cap", TYPE_INT, false},
		CONTAINER_ALLOC = {"allocator", TYPE_ALLOCATOR, false},
	})
}

type_is_dynamic_array :: proc(c: ^Compiler, id: Type_Id) -> bool {
	return underlying_kind(c, id) == .Dynamic_Array
}

type_is_map :: proc(c: ^Compiler, id: Type_Id) -> bool {
	return underlying_kind(c, id) == .Map
}

type_is_container :: proc(c: ^Compiler, id: Type_Id) -> bool {
	kind := underlying_kind(c, id)
	return kind == .Dynamic_Array || kind == .Map
}

// The element (`[dynamic]T`'s `T`, `map[K]V`'s `V`), or INVALID_TYPE.
container_element :: proc(c: ^Compiler, id: Type_Id) -> Type_Id {
	info := underlying_info(c, id)
	if info == nil || (info.kind != .Dynamic_Array && info.kind != .Map) {
		return INVALID_TYPE
	}
	return info.element
}

container_key :: proc(c: ^Compiler, id: Type_Id) -> Type_Id {
	info := underlying_info(c, id)
	if info == nil || info.kind != .Map {
		return INVALID_TYPE
	}
	return info.key
}

// The element of a container or a slice, or INVALID_TYPE: what a sort orders.
sequence_element :: proc(c: ^Compiler, id: Type_Id) -> Type_Id {
	info := underlying_info(c, id)
	return info != nil && (info.kind == .Dynamic_Array || info.kind == .Map || info.kind == .Slice) ? info.element : INVALID_TYPE
}

// ------------------------------------------------------ contributed members --

// Which operation a contributed member is. A panicking spelling and its `try_`
// form share one entry.
Container_Op :: enum u8 {
	None,
	Append,
	Insert,
	Pop,
	Remove,
	Remove_Unordered,
	Clear,
	Resize,
	Reserve,
	Shrink,
	// Also contributed to `[]mut T`: an `impl` in `core:slice` would be an
	// extension visible only there.
	Sort,
	Reverse_Sort,
	// standard-library.md "Swapping elements": one operation, since two `inout` borrows of
	// the same sequence could not be proven distinct.
	Swap,
	// standard-library.md "Splitting a mutable slice": two halves that are one reborrow
	// of the receiver, which no library procedure could prove disjoint.
	Split_At_Mut,
	// standard-library.md "Chunks of a mutable slice": a view whose chunks borrow the
	// receiver, not the view.
	Chunks_Mut,
	Map_Find,
	Map_Find_Or_Insert,
	Map_Lookup_Value,
	Map_Try_Insert,
	Map_Remove,
	Map_Clear,
	Map_Reserve,
	Map_Shrink,
	// design.md "Iteration adapters": borrowed views.
	Map_Entries,
	Map_Keys,
	Map_Values,
	// design.md "Dynamic arrays", "Maps": the provider the container allocates
	// from, which an unbound one would bind.
	Allocator,
}

// What a container operation does that its signature does not say, for provenance
// and lowering.
Container_Op_Effect :: enum {
	// Its arguments land in the receiver's content.
	Stores_Content,
	// A provider moved into it is stored there and carries its region along.
	Stores_Provider,
	// It may drop a provider the receiver holds.
	Drops_Provider,
	// It may drop what the receiver holds, as a whole.
	Drops_Contents,
	// A present key's element is dropped for the one given.
	Drops_Element,
	// A present key drops the element given, which is in its own region.
	Drops_Given,
	// It drops the key it removes.
	Drops_Key,
	// It may allocate, resize, or free storage, or drop elements that own storage.
	Allocates,
	Empties,
	// It reorders the elements in place, storing none.
	Permutes,
	// A carrier in one element may end up in another.
	Moves_Elements,
	// It returns what an element held, not a borrow of the container.
	Removes_Element,
	// design.md "Iteration adapters": a map view read-borrows the map.
	Returns_View,
	// standard-library.md "Splitting a mutable slice", "Chunks of a mutable slice": the
	// result views what the receiver views, so the receiver is lent as a mutable
	// carrier argument is.
	Lends_Receiver,
	// It hashes or compares keys: a lookup, an insertion, or a rehash.
	Hashes_Key,
	// It keeps a copy of the key it is given.
	Stores_Key,
	// design.md "Container insertion": it takes one element, in the slot
	// `container_inserted_slot` names.
	Inserts_Element,
	// It compares elements by their order.
	Compares_Elements,
}

// One row per operation, and not `#partial`, so a new operation has to say.
@(rodata)
CONTAINER_OP_EFFECTS := [Container_Op]bit_set[Container_Op_Effect] {
	.None               = {},
	.Append             = {.Stores_Content, .Stores_Provider, .Allocates},
	.Insert             = {.Stores_Content, .Stores_Provider, .Allocates, .Moves_Elements, .Inserts_Element},
	.Pop                = {.Drops_Provider, .Removes_Element},
	.Remove             = {.Drops_Provider, .Moves_Elements, .Removes_Element},
	.Remove_Unordered   = {.Drops_Provider, .Moves_Elements, .Removes_Element},
	.Clear              = {.Drops_Provider, .Drops_Contents, .Allocates, .Empties},
	.Resize             = {.Drops_Provider, .Drops_Contents, .Allocates},
	.Reserve            = {.Allocates},
	.Shrink             = {.Allocates},
	.Sort               = {.Permutes, .Moves_Elements, .Compares_Elements},
	.Reverse_Sort       = {.Permutes, .Moves_Elements, .Compares_Elements},
	.Swap               = {.Permutes, .Moves_Elements},
	.Split_At_Mut       = {.Lends_Receiver},
	.Chunks_Mut         = {.Lends_Receiver},
	.Map_Find           = {.Hashes_Key},
	// No `.Stores_Provider`: a present key drops the element (design.md "Map
	// container operations").
	.Map_Find_Or_Insert = {.Stores_Content, .Drops_Given, .Allocates, .Hashes_Key, .Stores_Key, .Inserts_Element},
	.Map_Lookup_Value   = {.Hashes_Key},
	.Map_Try_Insert     = {.Stores_Content, .Stores_Provider, .Drops_Provider, .Drops_Element, .Allocates, .Hashes_Key, .Stores_Key, .Inserts_Element},
	.Map_Remove         = {.Drops_Provider, .Drops_Key, .Allocates, .Removes_Element, .Hashes_Key},
	.Map_Clear          = {.Drops_Provider, .Drops_Contents, .Allocates, .Empties},
	.Map_Reserve        = {.Allocates, .Hashes_Key},
	.Map_Shrink         = {.Allocates, .Hashes_Key},
	.Map_Entries        = {.Returns_View},
	.Map_Keys           = {.Returns_View},
	.Map_Values         = {.Returns_View},
	.Allocator          = {},
}

// The contributed container operation a call reaches, or `.None`.
call_container_op :: proc(c: ^Compiler, v: ^Expr_Call) -> Container_Op {
	sym := symbol_of(c, v.resolution.chosen_overload)
	return sym != nil && sym.synth == .Container_Op ? sym.container_op : .None
}

// Whether a member is a `try_` spelling, read from its signature: it answers
// the allocation's status, or `try_find_or_insert` a `Result` holding the slot,
// where the panicking spelling answers nothing or the slot itself. design.md
// "Container insertion": a `try_` form takes a copyable element by copy, so a
// failure leaves the caller's argument untouched, and drops a move-only one it
// was handed.
container_member_is_fallible :: proc(c: ^Compiler, symbol: ^Symbol) -> bool {
	return symbol.result != INVALID_TYPE &&
		(symbol.result == c.alloc_result_type || symbol.container_op == .Map_Find_Or_Insert && type_is_union(c, symbol.result))
}

// design.md "Dynamic arrays": the operations are real members, so calls reuse
// overload ranking, `..T` packing, defaults, and the `inout` receiver rule.
ensure_container_members :: proc(k: ^Checker, type: Type_Id) {
	info := type_of(k.c, type)
	if info == nil || .Container in info.contributed {
		return
	}
	info.contributed += {.Container}
	#partial switch info.kind {
	case .Dynamic_Array:
		ensure_dynamic_members(k, type, info.element)
	case .Slice:
		if info.mutable {
			ensure_slice_members(k, type)
		}
	case .Map:
		ensure_map_members(k, type, info.key, info.element)
	}
}

@(private = "file")
ensure_dynamic_members :: proc(k: ^Checker, type: Type_Id, element: Type_Id) {
	// Insertion clones.
	contribute_lifecycle_members(k, element)

	none, status := INVALID_TYPE, k.c.alloc_result_type
	pack := slice_of(k.c, element, mutable = false)
	add_members(k.c, type, []Symbol_Id{
		container_member(k, type, "append", .Append, .Inout, {{"elems", pack}}, none, variadic = true),
		container_member(k, type, "try_append", .Append, .Inout, {{"elems", pack}}, status, variadic = true),
		container_member(k, type, "insert", .Insert, .Inout, {{"index", TYPE_INT}, {"elem", element}}, none),
		container_member(k, type, "try_insert", .Insert, .Inout, {{"index", TYPE_INT}, {"elem", element}}, status),
		container_member(k, type, "pop", .Pop, .Inout, nil, option_type(k, element), lends = true),
		container_member(k, type, "remove", .Remove, .Inout, {{"index", TYPE_INT}}, element, lends = true),
		container_member(k, type, "remove_unordered", .Remove_Unordered, .Inout, {{"index", TYPE_INT}}, element, lends = true),
		container_member(k, type, "clear", .Clear, .Inout, nil, none),
		container_member(k, type, "resize", .Resize, .Inout, {{"count", TYPE_INT}}, none),
		container_member(k, type, "try_resize", .Resize, .Inout, {{"count", TYPE_INT}}, status),
		container_member(k, type, "reserve", .Reserve, .Inout, {{"capacity", TYPE_INT}}, none),
		container_member(k, type, "try_reserve", .Reserve, .Inout, {{"capacity", TYPE_INT}}, status),
		// `shrink()` is `shrink(0)`: the target is `max(len, min_capacity)`.
		container_member(k, type, "shrink", .Shrink, .Inout, {{"min_capacity", TYPE_INT}}, none, defaults_zero = true),
		container_member(k, type, "try_shrink", .Shrink, .Inout, {{"min_capacity", TYPE_INT}}, status, defaults_zero = true),
		container_member(k, type, "sort", .Sort, .Inout, nil, none),
		container_member(k, type, "reverse_sort", .Reverse_Sort, .Inout, nil, none),
		container_member(k, type, "swap", .Swap, .Inout, {{"left", TYPE_INT}, {"right", TYPE_INT}}, none),
		allocator_member(k, type),
	})
}

// design.md "Dynamic arrays", "Maps": `x.allocator()` is a handle on the provider
// backing `x`, so it is in `x`'s region and borrows that provider's control block
// (design.md "Allocator regions and region provenance").
@(private = "file")
allocator_member :: proc(k: ^Checker, type: Type_Id) -> Symbol_Id {
	member := container_member(k, type, "allocator", .Allocator, .Borrow, nil, TYPE_ALLOCATOR)
	set_synth_result_summary(k.c, member, 0, in_region = true)
	return member
}

// standard-library.md "Sorting slices": only `[]mut T` has these members. The
// receiver is borrowed: the header is itself a borrow of the caller's elements.
@(private = "file")
ensure_slice_members :: proc(k: ^Checker, type: Type_Id) {
	none := INVALID_TYPE
	// Both halves borrow the receiver, so the caller's slice stays suspended
	// while either is live.
	halves := anon_record_type(k.c, []Anon_Member{
		{name = intern_identifier(k.c, "left"), type = type},
		{name = intern_identifier(k.c, "right"), type = type},
	})
	split := container_member(k, type, "split_at_mut", .Split_At_Mut, .Borrow, {{"mid", TYPE_INT}}, halves)
	set_synth_result_summary(k.c, split, 0, per_path = true)
	chunks := container_member(k, type, "chunks_mut", .Chunks_Mut, .Borrow, {{"size", TYPE_INT}}, chunks_mut_type(k, type))
	set_synth_result_summary(k.c, chunks, 0, per_path = true)
	add_members(k.c, type, []Symbol_Id{
		container_member(k, type, "sort", .Sort, .Borrow, nil, none),
		container_member(k, type, "reverse_sort", .Reverse_Sort, .Borrow, nil, none),
		container_member(k, type, "swap", .Swap, .Borrow, {{"left", TYPE_INT}, {"right", TYPE_INT}}, none),
		split,
		chunks,
	})
}

// Field positions of `Chunks_Mut(T)`.
CHUNKS_REST :: 0
CHUNKS_SIZE :: 1

// standard-library.md "Chunks of a mutable slice": what `chunks_mut` returns, its
// own iterator.
@(private = "file")
chunks_mut_type :: proc(k: ^Checker, slice: Type_Id) -> Type_Id {
	c := k.c
	type := new_owned_record(c, "Chunks_Mut", slice, {
		CHUNKS_REST = {"rest", slice, false},
		CHUNKS_SIZE = {"size", TYPE_INT, false},
	}, {element = slice, contributed = {.Iteration}})
	add_members(c, type, []Symbol_Id{
		new_associated_type(c, "Element", slice, type),
		new_associated_type(c, "Iterator", type, type),
		synth_self_member(k.c, "iter", .Iterator_Copy, type, .Borrow, type),
		synth_self_member(k.c, "next", .Chunks_Next, type, .Inout, option_type(k, slice)),
	})
	return type
}

// design.md "Map container operations".
@(private = "file")
ensure_map_members :: proc(k: ^Checker, type: Type_Id, key, value: Type_Id) {
	// Insertion clones both halves.
	contribute_lifecycle_members(k, key)
	contribute_lifecycle_members(k, value)

	none, status := INVALID_TYPE, k.c.alloc_result_type
	// design.md "Maps": a lookup takes the borrowed key form; insertion stores
	// the owned key.
	query := key
	if key == TYPE_STRING {
		query = TYPE_STRING_VIEW
	}
	slot := pointer_to(k.c, value, true)
	add_members(k.c, type, []Symbol_Id{
		// `inout`, because the returned pointer can mutate the stored value.
		container_member(k, type, "find_mut", .Map_Find, .Inout, {{"key", query}}, option_type(k, slot), lends = true),
		container_member(k, type, "find", .Map_Find, .Borrow, {{"key", query}}, option_type(k, pointer_to(k.c, value, false)), lends = true),
		// The owning read, so the receiver is immutable.
		container_member(k, type, "lookup_value", .Map_Lookup_Value, .Borrow, {{"key", query}}, option_type(k, value), lends = true),
		container_member(k, type, "find_or_insert", .Map_Find_Or_Insert, .Inout, {{"key", key}, {"elem", value}}, slot, lends = true),
		container_member(
			k, type, "try_find_or_insert", .Map_Find_Or_Insert, .Inout, {{"key", key}, {"elem", value}},
			result_type(k, slot, TYPE_ALLOCATOR_ERROR), lends = true,
		),
		container_member(k, type, "try_insert", .Map_Try_Insert, .Inout, {{"key", key}, {"elem", value}}, status),
		container_member(k, type, "remove", .Map_Remove, .Inout, {{"key", query}}, option_type(k, value), lends = true),
		container_member(k, type, "clear", .Map_Clear, .Inout, nil, none),
		container_member(k, type, "reserve", .Map_Reserve, .Inout, {{"capacity", TYPE_INT}}, none),
		container_member(k, type, "try_reserve", .Map_Reserve, .Inout, {{"capacity", TYPE_INT}}, status),
		container_member(k, type, "shrink", .Map_Shrink, .Inout, {{"min_capacity", TYPE_INT}}, none, defaults_zero = true),
		container_member(k, type, "try_shrink", .Map_Shrink, .Inout, {{"min_capacity", TYPE_INT}}, status, defaults_zero = true),
		map_view_member(k, type, "entries", .Map_Entries, .Entries),
		map_view_member(k, type, "keys", .Map_Keys, .Keys),
		map_view_member(k, type, "values", .Map_Values, .Values),
		allocator_member(k, type),
	})
}

// design.md "Iteration adapters": a view borrows through the receiver.
@(private = "file")
map_view_member :: proc(k: ^Checker, type: Type_Id, name: string, op: Container_Op, kind: View_Kind) -> Symbol_Id {
	result := container_view_type(k.c, type, kind)
	ensure_iteration_members(k, result)
	return container_member(k, type, name, op, .Borrow, nil, result, lends = true)
}

// A parameter past the receiver, by the name an argument may write.
@(private = "file")
Container_Parameter :: struct {
	name: string,
	type: Type_Id,
}

Named_Type :: struct {
	name: Identifier_Id,
	type: Type_Id,
}

// The symbol every container operation shares for a parameter of this name and type:
// it has no body to be bound in, and is read only for its name.
@(private = "file")
container_parameter :: proc(c: ^Compiler, parameter: Container_Parameter) -> Symbol_Id {
	key := Named_Type{intern_identifier(c, parameter.name), parameter.type}
	id, found := c.container_parameters[key]
	if !found {
		id = new_parameter(c, key.name, key.type, .Value)
		c.container_parameters[key] = id
	}
	return id
}

// One operation: its receiver, by `receiver`, then by-value parameters of the
// `trailing` types. design.md "Receiver forms": a read-only receiver is
// `.Borrow`, taken by address like a written `self: ^`. `defaults_zero` lets a
// call omit the first trailing parameter; `variadic` makes the last a pack. A
// `lends` result borrows through the receiver, or is owned in its regions.
//
// Only a use enrolls the member for emission (calls, procedure values, and
// witness slots each do), so an instantiation emits the operations it uses.
@(private = "file")
container_member :: proc(
	k: ^Checker,
	owner: Type_Id,
	name: string,
	op: Container_Op,
	receiver: Param_Mode,
	trailing: []Container_Parameter,
	result: Type_Id,
	defaults_zero := false,
	variadic := false,
	lends := false,
) -> Symbol_Id {
	params: [3]Type_Id
	modes: [3]Param_Mode
	count := 1 + len(trailing)
	params[0], modes[0] = owner, receiver
	for parameter, index in trailing {
		params[1 + index] = parameter.type
	}
	if variadic {
		modes[count - 1] = .Variadic
	}
	id := synth_receiver_proc(k.c, name, .Container_Op, owner, params[:count], modes[:count], result, enroll = false)
	sym := symbol_of(k.c, id)
	sym.container_op = op
	// design.md "Escape levels": a call through a procedure value or a slot reads what
	// an insertion keeps from the type.
	if .Stores_Content in CONTAINER_OP_EFFECTS[op] {
		levels: [3]Escape_Level
		stored := false
		for type, index in params[:count] {
			keeps := index > 0 && type != TYPE_INT && (!type_records_finished(k.c, type) || type_carries_borrow(k.c, type).any)
			levels[index] = keeps ? .Stored : .Result
			stored ||= keeps
		}
		if stored {
			convention := type_of(k.c, sym.proc_type).convention
			sym.proc_type = intern_proc_type(k.c, params[:count], modes[:count], result, false, convention, param_escapes = levels[:count])
		}
	}
	if defaults_zero {
		sym.param_defaults[1] = zero_literal_arg(k.c, TYPE_INT)
	}
	for parameter, index in trailing {
		sym.param_symbols[1 + index] = container_parameter(k.c, parameter)
	}
	if lends {
		set_synth_result_summary(k.c, id, 0)
	}
	return id
}

// -------------------------------------------------------------- ordering --

// How an element type answers `<`, so every package sorts it the same way: its
// own, whatever its visibility, or the built-in one. Resolving one asks nothing
// about sorting, so unlike a map key's policy it needs no guard against being
// asked again meanwhile. What a sort calls is `core:slice`'s instance. A
// delegated `<` has no body, so it is followed to what it forwards to. The
// answer is why the element has none, or "" when it has one.
@(private = "file")
element_order_blocker :: proc(c: ^Compiler, element: Type_Id) -> string {
	callable, _ := inherent_self_operator(c, element, "<")
	if less, _ := operator_delegate_end(c, callable); less != INVALID_SYMBOL || type_is_ordered(c, element) {
		return ""
	}
	if blocker := record_order_blocker(c, element); blocker != "" {
		return fmt.tprintf("does not satisfy `Ordered`: %s", blocker)
	}
	return "does not satisfy `Ordered`: it has no `<`"
}

// The gate on `sort` and `reverse_sort`: it settles whether the element has a
// `<`, and reports an element that has none once, at its first sort.
@(private = "file")
require_sort_order :: proc(k: ^Checker, receiver, element: Type_Id, span: Span) -> bool {
	if sortable, settled := k.c.sortable_elements[element]; settled {
		return sortable // a rejection was already reported, once, at this element
	}
	// A distinct element inherits its underlying type's `<` (design.md "Distinct
	// types").
	settle_pending_operators(k)
	settle_delegates(k, element)
	reason := element_order_blocker(k.c, element)
	if reason == "" {
		k.c.sortable_elements[element] = true
		return true
	}
	if committing(k.c) {
		k.c.sortable_elements[element] = false
	}
	errorf(
		k.c, span, "L0651",
		"`%s` cannot be sorted: its element `%s` %s",
		type_name(k.c, receiver), type_name(k.c, element), reason,
	)
	return false
}

// standard-library.md "Sorting slices": `values.sort()` and `values.reverse_sort()`
// are calls of `core:slice`'s `sort` and `reverse_sort` on the elements, one
// instance per element type, which a use of the member requests. Import
// discovery loaded the package for a file that names either member.
@(private = "file")
sort_template :: proc(c: ^Compiler, op: Container_Op) -> Symbol_Id {
	return package_symbol_named(c, standard_package(c, STD_SLICE), op == .Reverse_Sort ? "reverse_sort" : "sort")
}

// Both procedures bind their element type as `$T`.
@(private = "file")
sort_bindings :: proc(c: ^Compiler, element: Type_Id) -> [1]Generic_Binding {
	return {{name = intern_identifier(c, "T"), arg = {is_type = true, type = element}}}
}

@(private = "file")
request_sort_instance :: proc(k: ^Checker, element: Type_Id, op: Container_Op, span: Span) {
	template := generic_template_for(k, sort_template(k.c, op))
	if template == nil || template.kind != .Procedure {
		errorf(k.c, span, "L0329", "sorting calls `%s`, which no collection provides", STD_SLICE)
		return
	}
	bindings := sort_bindings(k.c, element)
	if instance, ok := instantiate_generic(k, template, bindings[:], nil, span, report = true); ok {
		promote_generic_instance(k, instance, span)
	}
}

// The checked instance a `sort` or `reverse_sort` member calls, or
// INVALID_SYMBOL when no use of it requested one.
sort_instance :: proc(c: ^Compiler, element: Type_Id, op: Container_Op) -> Symbol_Id {
	bindings := sort_bindings(c, element)
	instance, found := cached_instance(c, sort_template(c, op), bindings[:])
	return instance.symbol if found && instance.body_checked else INVALID_SYMBOL
}

// ------------------------------------------------- operation requirements --

// The bound slot of the element a container insertion takes, or -1 for any other
// operation.
container_inserted_slot :: proc(op: Container_Op) -> int {
	return .Inserts_Element in CONTAINER_OP_EFFECTS[op] ? 2 : -1
}

// The requirements of a container operation, whichever spelling called it:
// `values.resize(1)`, `([dynamic]T).resize(inout values, 1)`, or a group. They
// leave the call's type alone, so a destructuring keeps its arity.
check_container_call :: proc(k: ^Checker, v: ^Expr_Call, chosen: ^Symbol) {
	if chosen == nil || chosen.container_op == .None {
		return
	}
	check_container_element(k, v.span, chosen, v.bound[1] if chosen.container_op == .Resize && len(v.bound) > 1 else nil)
	element := container_element(k.c, chosen.params[0])
	// design.md "Container insertion": taken like an initialization, so a
	// borrowed place is copied and a move-only one needs `move(...)`.
	if slot := container_inserted_slot(chosen.container_op); slot >= 0 && slot < len(v.bound) {
		classify_copy_cost(k, v.bound[slot], element, .Insertion)
		if type_clone_disabled(k.c, element) {
			classify_copy(k, v.bound[slot], element, .Insertion)
		}
	}
	// A lone spread lends its slice instead of building a pack, and `append`
	// would keep the elements.
	if chosen.container_op == .Append && type_clone_disabled(k.c, element) && v.variadic_forwards && len(v.bound) > 1 {
		report_move_only_spread(k, v.bound[1], element)
	}
}

// A container operation taken as a procedure value or met as an interface's slot, whose
// calls go through its type alone. design.md "Container insertion": an insertion takes a
// move-only element over, which no by-value parameter does, and a pack's level does not
// reach its elements, so neither has a type to be called through.
check_container_value :: proc(k: ^Checker, span: Span, chosen: ^Symbol) {
	if chosen.container_op == .None {
		return
	}
	check_container_element(k, span, chosen)
	appends := chosen.container_op == .Append
	if !appends && container_inserted_slot(chosen.container_op) < 0 {
		return
	}
	element, name := container_element(k.c, chosen.params[0]), identifier_text(k.c, chosen.name)
	reason := ""
	switch {
	case type_clone_disabled(k.c, element):
		reason = "is move-only, and its element parameter would only borrow one"
	case appends && type_carries_borrow(k.c, element).any:
		reason = "holds a borrow, and the type of its pack cannot say that it is kept"
	case:
		return
	}
	errorf(k.c, span, "L0491", "`%s` cannot be a procedure value or meet a slot here: `%s` %s", name, type_name(k.c, element), reason)
	add_notef(k.c, NO_SPAN, "a procedure of your own that calls `%s` can be", name)
}

// What a container operation requires of its element type, whichever way it is called. A
// call gives `resize`'s bound `count`.
check_container_element :: proc(k: ^Checker, span: Span, chosen: ^Symbol, count: Expr = nil) {
	if chosen.container_op == .None {
		return
	}
	element := sequence_element(k.c, chosen.params[0])
	#partial switch chosen.container_op {
	case .Resize:
		// design.md "Zero values": growth fills new slots with the element's zero,
		// and a constant `0`, as for `make`, only truncates.
		if count == nil || !is_constant_zero(count) {
			require_type_has_zero(k, element, span, "growing a container")
		}
	case .Map_Lookup_Value:
		if type_clone_disabled(k.c, element) {
			errorf(
				k.c, span, "L0491",
				"`%s` is move-only, so `lookup_value` cannot copy it out; use `find`, which borrows",
				type_name(k.c, element),
			)
		}
	case .Sort, .Reverse_Sort:
		if require_sort_order(k, chosen.params[0], element, span) {
			request_sort_instance(k, element, chosen.container_op, span)
		}
	}
}

// ------------------------------------------------------- allocator policy --

bind_literal_allocator :: proc(c: ^Compiler, value: Expr, destination: Symbol_Id) {
	if literal, is_literal := value.(^Expr_Composite); is_literal && type_is_container(c, literal.type) {
		literal.via = symbol_via_allocator(c, destination)
	}
}

// The destination's written `via`, or nil for the lazy default binding.
symbol_via_allocator :: proc(c: ^Compiler, symbol_id: Symbol_Id) -> Expr {
	sym := symbol_of(c, symbol_id)
	return sym == nil ? nil : sym.via
}

// design.md "Dynamic arrays" and "Maps":
//
//   make([dynamic]T, len: int = 0, cap: int = len, allocator = default)
//   make(map[K]V, reservation: int = 0, allocator = default)
//
// `make` returns the owning container and panics if allocation fails; `try_make`
// returns `Result(container, Allocator_Error)`. `Allocator` is a distinct type,
// so the trailing allocator is recognised by its type rather than its position,
// and it alone has a name to write: `allocator=`.
check_make_builtin :: proc(k: ^Checker, v: ^Expr_Call, fallible: bool) {
	if len(v.args) == 0 {
		errorf(k.c, v.span, "L0579", "`make` names the container type to create")
		return
	}
	for arg, index in v.args {
		shape := arg
		if index > 0 && arg.name.text == "allocator" {
			shape.name = {}
		}
		if shape.name.text != "" || shape.mode != .Value {
			reject_builtin_argument_shape(k, shape)
			return
		}
	}
	container := operand_type(k, v.args[0].value, "make", false)
	if container == INVALID_TYPE || !gate_type(k, container, expr_span(v.args[0].value)) {
		return
	}
	if !type_is_container(k.c, container) {
		errorf(
			k.c,
			expr_span(v.args[0].value),
			"L0579",
			"`make` creates a `[dynamic]T` or a `map[K]V`, found `%s`",
			type_name(k.c, container),
		)
		return
	}
	// A move-only element has no clone, but `make` never copies one.
	contribute_lifecycle_members(k, container)

	is_map := type_is_map(k.c, container)
	max_counts := is_map ? 1 : 2
	// Fixed shape: the counts in written order, then the allocator or nil.
	bound := make([]Expr, max_counts + 1, k.c.semantic_allocator)
	counts := 0
	for index in 1 ..< len(v.args) {
		argument := v.args[index].value
		named := v.args[index].name.text != ""
		last := index == len(v.args) - 1
		// Only the last argument may be the allocator, so the others expect `int`.
		hint := named ? TYPE_ALLOCATOR : last ? INVALID_TYPE : TYPE_INT
		if check_single_expr(k, argument, hint) == INVALID_TYPE {
			return
		}
		is_allocator := type_is_allocator(k.c, expr_base(argument).type)
		if named || is_allocator {
			if !last {
				errorf(k.c, expr_span(argument), "L0579", "the allocator is `make`'s last argument")
				return
			}
			if !is_allocator {
				errorf(
					k.c, expr_span(argument), "L0490",
					"an allocator argument is an `Allocator`, found `%s`", type_name(k.c, expr_base(argument).type),
				)
				return
			}
			bound[max_counts] = argument
			continue
		}
		if counts == max_counts {
			shape := is_map ? "a map, an optional reservation, and an optional allocator" :
				"a dynamic array type, an optional length and capacity, and an optional allocator"
			errorf(k.c, expr_span(argument), "L0579", "`make` takes %s", shape)
			return
		}
		if !materialize(k, argument, TYPE_INT) {
			return
		}
		if expr_base(argument).type != TYPE_INT {
			errorf(
				k.c,
				expr_span(argument),
				"L0579",
				"a `make` %s is an `int`, found `%s`",
				is_map ? "reservation" : "length or capacity",
				type_name(k.c, expr_base(argument).type),
			)
			return
		}
		bound[counts] = argument
		counts += 1
	}
	v.bound = bound
	v.operation = Call_Allocation{type = container, fallible = fallible}
	// design.md "Zero values": only a length fills slots with zeroes, and a
	// constant `0` fills none.
	if !is_map && counts > 0 && !is_constant_zero(bound[0]) {
		if !require_type_has_zero(
			k, container_element(k.c, container), expr_span(bound[0]), "a `make` length",
		) {
			return
		}
	}

	v.type = fallible ? result_type(k, container, TYPE_ALLOCATOR_ERROR) : container
}

@(private = "file")
is_constant_zero :: proc(e: Expr) -> bool {
	base := expr_base(e)
	return base.const_value.kind == .Integer && bi_is_zero(base.const_value.integer)
}
