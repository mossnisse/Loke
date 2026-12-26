// Local allocator regions: `mem.Arena`, and the lattice of regions a value may
// name (`Region_Set`), which the provenance walk and solver share.
//
// design.md "Allocators": there is no ambient temporary allocator. Temporary
// storage has a reset boundary and runtime identity, so code creates a
// `mem.Arena` owner and passes its allocator explicitly. The value is one
// pointer to an address-stable control block in `runtime/arena.c`.
//
// The region identity is the control block's address (design.md "Allocator regions
// and region provenance"), so moving or copying a handle keeps it and the region
// check follows one fact.
//
// The value is move-only: two owners of one control block would release it
// twice, and there is no meaningful clone of a bump region — so `clone` is
// disabled in `lifecycle_of` rather than generated and then trapped.
package lokec

import "core:math/bits"
import "core:mem"
import "core:slice"

// Index of the one field, the control-block pointer.
PROVIDER_CONTROL :: 0

Provider_Op :: enum u8 {
	None,
	// `mem.Arena.init(parent, policy)`.
	Open,
	// `mem.Arena.from_buffer(buffer, policy)`: storage and control block in the
	// buffer.
	Open_Fixed,
	// `mem.try_arena(parent, policy)`.
	Try_Open,
	// `arena.allocator()`: the handle. Its region is this provider's.
	Handle,
}

// design.md "Allocators": what `core:mem` holds that the compiler has to recognise.
// The package-level fallible constructor is synthesized here too, as package
// lookup has no type to trigger contribution from.
contribute_provider_types :: proc(k: ^Checker, pkg: ^Package) {
	c := k.c
	arena := new_owned_record(c, "mem.Arena", INVALID_TYPE, {PROVIDER_CONTROL = {"control", TYPE_RAWPTR, false}}, {provider = true})
	// design.md "Allocation failure": the policy a region's own failures follow. The
	// members' values are the runtime's `LOKE_RT_ON_FAILURE_*`.
	policy := synth_enum(c, "mem.Failure_Policy", {"Panic", "Trap"})
	contribute_type(c, pkg, "Arena", arena)
	contribute_type(c, pkg, "Failure_Policy", policy)
	fallible := result_type(k, arena, TYPE_ALLOCATOR_ERROR)
	contribute_symbol(c, pkg, provider_constructor(c, arena, "try_arena", .Try_Open, TYPE_ALLOCATOR, "parent", fallible, policy, default_allocator_arg(c)))

	// The buffer is written into, so it is `[]mut u8`.
	buffer := slice_of(c, TYPE_U8, mutable = true)
	// The receiver is by value: the handle is derived from the control block's
	// address, and reading a provider does not modify it.
	handle := provider_member(c, arena, "allocator", .Handle, []Type_Id{arena}, TYPE_ALLOCATOR)
	symbol_of(c, handle).has_receiver = true
	// On the provider's own info, never an underlying one: design.md "Distinct
	// types" says a `distinct` alias does not inherit the members.
	add_members(c, arena, {
		provider_constructor(c, arena, "from_buffer", .Open_Fixed, buffer, "buffer", arena, policy),
		provider_constructor(c, arena, "init", .Open, TYPE_ALLOCATOR, "parent", arena, policy, default_allocator_arg(c)),
		handle,
	})
}

// Whether this type is the local region provider, through a `distinct` wrapper
// too: the region lattice follows storage, not names.
type_is_region_provider :: proc(c: ^Compiler, id: Type_Id) -> bool {
	info := underlying_info(c, id)
	return info != nil && info.provider
}

// Whether a value of this type holds a provider by value, so ending the value
// ends that provider's region.
type_carries_provider :: proc(c: ^Compiler, type: Type_Id) -> bool {
	if cached, found := c.provider_carriers[type]; found {
		return cached
	}
	visited := make(Type_Walk, 8, context.temp_allocator)
	carries := provider_reach_walk(c, type, &visited)
	c.provider_carriers[type] = carries
	return carries
}

@(private = "file")
provider_reach_walk :: proc(c: ^Compiler, type: Type_Id, visited: ^Type_Walk) -> bool {
	if own := type_of(c, type); type == INVALID_TYPE || own == nil || !type_walk_enter(visited, type, own) {
		return false
	}
	if type_is_region_provider(c, type) {
		return true
	}
	info := underlying_info(c, type)
	if info == nil {
		return false
	}
	// design.md "Shared ownership": any strong handle may be the last, whose end
	// ends the payload. A `Weak` one keeps no payload.
	if payload := shared_payload_type(c, type); payload != INVALID_TYPE {
		return type_info_is_shared(c, info) && provider_reach_walk(c, payload, visited)
	}
	for part in type_owned_parts(c, info) {
		if provider_reach_walk(c, part, visited) {
			return true
		}
	}
	return false
}

@(private = "file")
provider_member :: proc(c: ^Compiler, owner: Type_Id, name: string, op: Provider_Op, params: []Type_Id, result: Type_Id) -> Symbol_Id {
	modes := make([]Param_Mode, len(params), c.semantic_allocator)
	id := synth_proc(c, name, .Provider_Op, owner, params, modes, result)
	symbol_of(c, id).provider_op = op
	return id
}

// A constructor taking its storage source, then a `policy` that defaults to
// `.Panic`. Both are named, so `policy = .Trap` may be written alone.
@(private = "file")
provider_constructor :: proc(
	c: ^Compiler,
	owner: Type_Id,
	name: string,
	op: Provider_Op,
	source: Type_Id,
	source_name: string,
	result, policy: Type_Id,
	source_default: Expr = nil,
) -> Symbol_Id {
	id := provider_member(c, owner, name, op, []Type_Id{source, policy}, result)
	sym := symbol_of(c, id)
	sym.param_defaults[0] = source_default
	// The `.Panic` an omitted `policy` argument means.
	sym.param_defaults[1] = zero_literal_arg(c, policy)
	for parameter, index in ([]string{source_name, "policy"}) {
		sym.param_symbols[index] = new_parameter(c, intern_identifier(c, parameter), sym.params[index], .Value)
	}
	return id
}

// Which provider operation this call resolved to, or `.None`.
call_provider_op :: proc(c: ^Compiler, v: ^Expr_Call) -> Provider_Op {
	sym := symbol_of(c, v.resolution.chosen_overload)
	return sym != nil ? sym.provider_op : .None
}

// ---------------------------------------------------------- regions --

// The regions an allocator value may name (design.md "Allocator regions and
// region provenance"). Values not proven distinct may share a region.
//
// ponytail: flow-insensitive, one entry per allocator binding, so a reassigned
// allocator variable merges both identities. Make it flow-sensitive if that
// rejects real programs.
Region_Set :: struct {
	params:  u64,  // one bit per parameter of the enclosing body
	// Of `params`, those read at a load below what the parameter names, as
	// `p^.next^.allocator`: a call takes what its argument's carriers lead to for
	// these, and only what the argument names for the rest
	// (`prov_substitute_region`).
	loaded:  u64,
	// What each parameter's region was read as (`Region_Read`): `named`, of what
	// the argument names, for every parameter in `params`; `below`, of what its
	// carriers lead to, for those in `loaded`.
	named:   Param_Reads,
	below:   Param_Reads,
	default: bool, // the default provider's region
	unknown: bool,
	locals:  u64,  // one bit per local `mem.Arena`
	crowded: bool, // more local providers than bits: may be any of them
	// `unknown` stands for a parameter past `REGION_PARAM_LIMIT`.
	crowded_params: bool,
}

// The widths of `Region_Set.locals` and `Region_Set.params`.
REGION_LOCAL_LIMIT :: 64
REGION_PARAM_LIMIT :: 64

// What a set's parameters were read as at one level (`Region_Read`), a bit per
// parameter: those read as a value that may be or lead to an allocator handle,
// those read as one that may be or hold an owner, and those whose read a read
// through a carrier decides.
Param_Reads :: struct {
	handles: u64,
	owners:  u64,
	viewed:  u64,
}

// What parameter `index`'s region was read as at one level. Merged reads keep
// the widest: `Handles` over `Viewed` over `Owners` and `Handles_Alone`, which
// together are `Handles`.
param_read :: proc(reads: Param_Reads, index: int) -> Region_Read {
	if index >= REGION_PARAM_LIMIT { return .Handles }
	bit := u64(1) << uint(index)
	switch {
	case reads.handles & bit != 0: return (reads.owners | reads.viewed) & bit != 0 ? .Handles : .Handles_Alone
	case reads.viewed & bit != 0:  return .Viewed
	}
	return .Owners
}

@(private = "file")
param_reads_add :: proc(reads: ^Param_Reads, bit: u64, read: Region_Read) {
	switch read {
	case .Owners:        reads.owners |= bit
	case .Viewed:        reads.viewed |= bit
	case .Handles:       reads.handles |= bit; reads.owners |= bit
	case .Handles_Alone: reads.handles |= bit
	}
}

@(private = "file")
param_reads_merge :: proc(into: ^Param_Reads, from: Param_Reads) {
	into.handles |= from.handles
	into.owners |= from.owners
	into.viewed |= from.viewed
}

@(private = "file")
param_reads_remove :: proc(reads: ^Param_Reads, bit: u64) {
	reads.handles &~= bit
	reads.owners &~= bit
	reads.viewed &~= bit
}

// The parameters whose region at a call takes the handles their argument names,
// or its carriers lead to: every read but one of owners alone.
param_reads_take_handles :: proc(reads: Param_Reads) -> u64 {
	return reads.handles | reads.viewed
}

// Whether a call substitutes no more where a parameter was read as in `a` than
// as in `b`. An undecided read counts as `Handles`.
@(private = "file")
param_reads_within :: proc(a, b: Param_Reads) -> bool {
	return param_reads_take_handles(a) & ~param_reads_take_handles(b) == 0 &&
		(a.owners | a.viewed) & ~(b.owners | b.viewed) == 0
}

// A parameter's region, read of what its argument names as `read`. A parameter
// enters a set only here or by a merge, so one no read decided takes the handles
// its argument names.
region_add_param :: proc(set: ^Region_Set, index: int, read := Region_Read.Handles) {
	if index < REGION_PARAM_LIMIT {
		bit := u64(1) << uint(index)
		set.params |= bit
		param_reads_add(&set.named, bit, read)
	} else {
		set.unknown, set.crowded_params = true, true
	}
}

// design.md "Allocator regions and region provenance": what a read of a
// parameter's region read, which says what that region stands for at a call. A
// handle beside an owner backs none of it, so a read of owners alone, as a
// `string` through `holder^.text` or `reader.holder^.text`, stands for what the
// owners the argument names, or its carriers lead to, are in, and not for what the
// handles there name. A read of a carrier, as `reader.holder`, or a carrier
// parameter's own region, is what the carrier views, and only a read through it
// says what that is (`region_read_through`); until then it counts as `Handles`. A
// call that may build its result with any handle its argument leads to, as one through
// a `dyn` slot does, read the `Handles_Alone`: the owners there back none of it.
Region_Read :: enum u8 { Owners, Viewed, Handles, Handles_Alone }

// A parameter's region read at a load below what it names (`Region_Set.loaded`),
// as `read` there and of what the argument names.
region_add_loaded_param :: proc(set: ^Region_Set, index: int, read := Region_Read.Handles) {
	region_add_param(set, index, read)
	if index < REGION_PARAM_LIMIT {
		bit := u64(1) << uint(index)
		set.loaded |= bit
		param_reads_add(&set.below, bit, read)
	}
}

region_remove_param :: proc(set: ^Region_Set, index: int) {
	if index < REGION_PARAM_LIMIT {
		bit := u64(1) << uint(index)
		set.params &~= bit
		set.loaded &~= bit
		param_reads_remove(&set.named, bit)
		param_reads_remove(&set.below, bit)
	}
}

region_has_param :: proc(set: Region_Set, index: int) -> bool {
	return index < REGION_PARAM_LIMIT && set.params & (u64(1) << uint(index)) != 0
}

region_has_loaded_param :: proc(set: Region_Set, index: int) -> bool {
	return index < REGION_PARAM_LIMIT && set.loaded & (u64(1) << uint(index)) != 0
}

// A read through a carrier of what `set`'s carriers view, as a value `read` says
// holds owners, handles, or both, decides what those carriers' reads
// were, at either level. A read that is itself of a carrier decides nothing. Reads
// already decided stay as they were: one of a handle, stored in an owner this body
// built with it, still stands for the handle when that owner is read.
region_read_through :: proc(set: ^Region_Set, read: Region_Read) {
	decide :: proc(reads: ^Param_Reads, read: Region_Read) {
		switch read {
		case .Viewed:        return
		case .Owners:        reads.owners |= reads.viewed
		case .Handles:       reads.owners |= reads.viewed; reads.handles |= reads.viewed
		case .Handles_Alone: reads.handles |= reads.viewed
		}
		reads.viewed = 0
	}
	decide(&set.named, read)
	decide(&set.below, read)
}

// Whether a call substitutes no more for `a`'s parameters than for `b`'s: each
// parameter of `a` is in `b`, and each `a` reads through its argument's
// carriers `b` reads through them too, and at either level `b` takes the handles
// and the owners where `a` takes them (`prov_substitute_region`). Comparing `params` alone would
// let a set that takes what an argument's carriers lead to pass for one that
// takes only what the argument names, or one that takes handles for one that
// takes owners alone.
region_params_within :: proc(a, b: Region_Set) -> bool {
	return a.params & ~b.params == 0 && a.loaded & ~b.loaded == 0 &&
		param_reads_within(a.named, b.named) && param_reads_within(a.below, b.below)
}

// Takes the lowest parameter out of `params`, to walk a set's parameters.
next_region_param :: proc(params: ^u64) -> (index: int, ok: bool) {
	if params^ == 0 {
		return 0, false
	}
	index = int(bits.count_trailing_zeros(params^))
	params^ &= params^ - 1
	return index, true
}

// Takes the shallowest depth out of `depths`, a parameter's `param_loads`
// bits, to walk the depths a result loads at: bit 0 is depth 1.
next_load_depth :: proc(depths: ^u8) -> (depth: int, ok: bool) {
	if depths^ == 0 {
		return 0, false
	}
	depth = int(bits.count_trailing_zeros(depths^)) + 1
	depths^ &= depths^ - 1
	return depth, true
}

// Whether the set may name a region created in this procedure.
region_has_local :: proc(set: Region_Set) -> bool {
	return set.locals != 0 || set.crowded
}

// A region this body created and nothing outside it can name, which it may
// reset freely.
region_is_local_only :: proc(set: Region_Set) -> bool {
	return region_has_local(set) && !set.default && !set.unknown && !region_is_parameter_backed(set)
}

// Whether two sets may name the same region.
regions_may_overlap :: proc(a, b: Region_Set) -> bool {
	if a.unknown || b.unknown || a.crowded || b.crowded {
		return true
	}
	// Any two parameters may be the same handle, and a parameter may be the
	// default. A local region did not exist at entry, so it is distinct from both.
	a_parameter := region_is_parameter_backed(a)
	b_parameter := region_is_parameter_backed(b)
	if (a_parameter && (b_parameter || b.default)) || (b_parameter && a.default) {
		return true
	}
	return (a.default && b.default) || a.locals & b.locals != 0
}

// Whether a reset of `reset` may end what `region` backs. Nothing resets the
// default provider's region: a reset is of a region the body created or of a
// parameter carrying the promise, and no call hands such a parameter the
// default provider (design.md "@(allocator_reset)"). So what that provider
// backs stays, where any other use of a parameter's region may be a use of the
// default's.
reset_may_end :: proc(region, reset: Region_Set) -> bool {
	backed := region
	backed.default = false
	return regions_may_overlap(backed, reset)
}

region_is_parameter_backed :: proc(set: Region_Set) -> bool {
	return set.params != 0
}

region_is_empty :: proc(set: Region_Set) -> bool {
	return !set.default && !set.unknown && !region_has_local(set) && !region_is_parameter_backed(set)
}

// Merges `from` into `into`, reporting whether `into` gained anything.
region_merge :: proc(into: ^Region_Set, from: Region_Set) -> bool {
	before := into^
	into.params |= from.params
	into.loaded |= from.loaded
	param_reads_merge(&into.named, from.named)
	param_reads_merge(&into.below, from.below)
	into.default ||= from.default
	into.unknown ||= from.unknown
	into.locals |= from.locals
	into.crowded ||= from.crowded
	into.crowded_params ||= from.crowded_params
	return into^ != before
}

// design.md "Allocators and tasks": a procedure's allocator use is the regions it
// may allocate from, resize or free in, reset, or destroy. A parameter's is
// whatever each caller passes, and the call substitutes it; a region the body
// creates is its own, and only its provider's parent, where the provider draws and
// returns blocks, is a caller's concern (`prov_caller_region`). So a use never
// names a local: one in `set` is unknown here.
merge_allocator_use :: proc(into: ^Region_Set, set: Region_Set) -> bool {
	before := into^
	into.params |= set.params
	into.named.handles |= param_reads_take_handles(set.named)
	into.default ||= set.default
	into.unknown ||= set.unknown || set.crowded || set.locals != 0
	return into^ != before
}

// `set`, in a callee's terms, in its caller's: each parameter region as the region
// of the argument the call binds there, or an unknown one when the call's regions
// are not known. A call that is not `direct`, through a value or a `dyn` slot, may
// bind any argument to any parameter of the target. The callee's own local regions
// are unknown to its caller.
substituted_region :: proc(set: Region_Set, regions: []Region_Set, direct := true) -> Region_Set {
	out := Region_Set{default = set.default, unknown = set.unknown || set.crowded || set.locals != 0}
	switch {
	case !region_is_parameter_backed(set) && !set.crowded_params:
	case regions == nil:
		out.unknown = true
	case !direct:
		for region in regions {
			region_merge(&out, region)
		}
	case:
		params := set.params
		for parameter in next_region_param(&params) {
			if parameter < len(regions) {
				region_merge(&out, regions[parameter])
			}
		}
		// A parameter past the limit is any of those past it.
		if set.crowded_params && len(regions) > REGION_PARAM_LIMIT {
			for region in regions[REGION_PARAM_LIMIT:] {
				region_merge(&out, region)
			}
		}
	}
	return out
}

// A callback's allocator use at a call that passes it: every argument it is given
// is in `given`, the regions its callee passes it, in that callee's terms.
callback_allocator_use :: proc(use, given: Region_Set, regions: []Region_Set) -> Region_Set {
	return substituted_region(use, []Region_Set{substituted_region(given, regions)}, direct = false)
}

// `nil` is a call's regions not being known, which a clone keeps.
clone_regions :: proc(regions: []Region_Set, allocator: mem.Allocator) -> []Region_Set {
	if regions == nil {
		return nil
	}
	return slice.clone(regions, allocator)
}
