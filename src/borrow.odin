// Root and region provenance (design.md "Borrows and lifetimes" and "Allocator
// regions and region provenance"). Root provenance asks which storage a carrier
// borrows, whether it is still there, and whether competing accesses are
// compatible; region provenance asks which allocator region backs a value and
// whether anything survives a reset of it. Both run after every body is checked,
// over a disposable graph from `src/cfg.odin` built in a read-only mode.
//
// What is deliberately not checked is design.md's "What is not checked";
// `tests/run/m5b_trust_boundary.loke` keeps that list executable.
package lokec

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:slice"

Root_Id :: distinct int
Loan_Id :: distinct int

// The root of storage nothing names: a loan or alias alternative kept beside
// known roots so unresolved storage stays unresolved.
NO_ROOT :: Root_Id(-1)
NO_LOAN :: Loan_Id(-1)

// design.md "Storage roots and borrow carriers". `Param` is the caller's
// storage reached through a borrowed parameter.
Root_Kind :: enum u8 {
	Local,
	Slice_Literal,
	Temporary,
	Static,       // `static` and file-scope storage
	Thread_Local, // outlives every frame on its own thread, nothing on another
	Materialized,
	Provider, // stable control block; moving its owner does not end it
	Param,
	Unknown,
}

// Whether the storage survives the procedure's return. Thread and process
// storage both do; `root_satisfies_retention` tells them apart.
root_outlives_body :: proc(kind: Root_Kind) -> bool {
	#partial switch kind {
	case .Local, .Slice_Literal, .Temporary, .Provider:
		return false
	}
	return true
}

// Whether a root is a binding that names another owner's storage rather than
// a frame slot of its own, such as a switch payload bound over a place
// (design.md "Switch ownership"). A borrow of it also holds the source's loans
// (`prov_borrow`), and those decide where it may go. A binding whose loans end
// with its step, or whose source is unknown, stays a local.
root_names_source :: proc(graph: ^Flow_Graph, root: Prov_Root) -> bool {
	if root.kind != .Local || root.symbol == INVALID_SYMBOL {
		return false
	}
	return len(graph.view_loans[root.symbol]) > 0 && !graph.step_views[root.symbol]
}

// How a diagnostic names a root: quoted source text, or the root's own
// description when the reader wrote no name.
root_label :: proc(root: Prov_Root) -> string {
	if root.symbol == INVALID_SYMBOL {
		return root.name
	}
	return fmt.tprintf("`%s`", root.name)
}

// The subject of a sentence about a root.
root_phrase :: proc(root: Prov_Root) -> string {
	if root.symbol != INVALID_SYMBOL {
		return root_label(root)
	}
	#partial switch root.kind {
	case .Unknown, .Static, .Thread_Local:
		if root.name != "" {
			return root.name
		}
	}
	return fmt.tprintf("the %s it borrows", root_kind_text(root.kind))
}

// Whether a root is the element an `&mut` traversal lends for a step.
root_is_step :: proc(graph: ^Flow_Graph, root: Prov_Root) -> bool {
	return root.kind == .Local && root.symbol != INVALID_SYMBOL && graph.step_views[root.symbol]
}

root_noun :: proc(graph: ^Flow_Graph, root: Prov_Root) -> string {
	return root_is_step(graph, root) ? "loop element" : root_kind_text(root.kind)
}

root_kind_text :: proc(kind: Root_Kind) -> string {
	switch kind {
	case .Local:         return "local"
	case .Slice_Literal: return "slice literal"
	case .Temporary:     return "temporary"
	case .Static:        return "static-duration storage"
	case .Thread_Local:  return "thread-duration storage"
	case .Materialized:  return "materialized constant"
	case .Provider:      return "allocator control block"
	case .Param:         return "caller storage"
	case .Unknown:       return "unknown storage"
	}
	return "storage"
}

Prov_Root :: struct {
	kind:   Root_Kind,
	symbol: Symbol_Id,
	// Canonical storage identity, independent of this pass's root ID.
	storage: Storage_Id,
	span:   Span,
	name:   string,
	// `Param`: which borrowed parameter, for substitution at a direct call.
	param_index: int,
	// What another body may have stored in a global: that global, so the reach
	// effect can tell whose stored carriers a borrow came from.
	origin: Symbol_Id,
	// A `Param` that reaches caller storage, or what carriers stored in a global reach
	// (`prov_bind_lent`): per load depth, the `content` loan
	// standing for what that many loads through it read. The last stands for
	// every depth from its own on.
	content_loans: []Loan_Id,
	// A `Param` whose loads may start along several carrier paths: per path of
	// `param_load_shape`, and per load depth as `content_loans`, the
	// `content` loan standing for what that many loads read when they start
	// along that path, so a result read out of one field does not name its
	// siblings (design.md "Procedure result contracts").
	pointee_loans: [][]Loan_Id,
	// A `Static` stand-in, while a body is summarized, for what the callback in
	// parameter `param_index` may leave in its argument `argument`. Only the
	// `Callback_Write` and `Callback_Read` summaries read it; it constrains
	// nothing else.
	forwarded: bool,
	argument:  int,
	// `Provider`: the region the control block belongs to. Empty means
	// unrecorded, which every reset reaches.
	region: Region_Set,
	// `Temporary`: whether a local extended it to the block's end, its source
	// type, and the slot keeping its borrows live when its drop runs a hook.
	extended: bool,
	dropped:  Type_Id,
	content:  int,
	// `Slice_Literal`: the slots holding what its hidden array holds, by the
	// array's carrier shape, which stores and loads through a loan of it find as
	// they find a named local's content. A borrowed `Temporary` holds what its
	// value carries in the same way (`prov_temp_root_content`).
	slots:    []int,
	// The managed temporary lending this root, before a view or erasure.
	owner:    Expr,
	// A spawned call's temporary, or its copy of a plain argument that a default
	// borrows. The task's frame holds it, so the task may use it until the join
	// (design.md "Spawn statements"), though nothing the parent keeps may.
	task_owned: bool,
}

// The parameter whose caller storage `root` is, or the global whose stored carriers lead
// to it.
root_lender :: proc(graph: ^Flow_Graph, root: Prov_Root) -> ^Symbol {
	return symbol_of(graph.k.c, root.origin if root.origin != INVALID_SYMBOL else root.symbol)
}

// The slots holding what a root's own storage holds, a local's or a slice
// literal's, or a borrowed temporary's.
root_own_slots :: proc(graph: ^Flow_Graph, root: Prov_Root) -> []int {
	return root.slots if len(root.slots) > 0 else graph.own_slots[root.symbol]
}

// The slots of the storage a loan names that this body holds itself. What a
// parameter already held when the call began, and what its carrier points at,
// are in storage it cannot name (`read_caller_slots`).
loan_own_slots :: proc(graph: ^Flow_Graph, loan: Prov_Loan, root: Prov_Root) -> []int {
	if len(root.slots) == 0 && root.kind == .Param {
		sym := symbol_of(graph.k.c, root.symbol)
		if sym == nil || loan.content || type_is_carrier(graph.k.c, sym.type) {
			return nil
		}
	}
	return root_own_slots(graph, root)
}

// ---------------------------------------------------------------- loans --

// What a read-only loan holds its place for (design.md "Weakening and
// reborrows"), which a diagnostic says.
Prov_Reservation :: enum u8 {
	None,
	// Until the call it is an argument of starts, which then takes the mutable loan.
	Call,
	// While what is evaluated between finding the place it is of and using it
	// is: an index, a slice bound, or a compound assignment's right operand
	// (design.md "Evaluation order", `prov_hold_place`).
	Place,
	// Until the destination it is of is written, while an earlier write of the
	// same assignment runs a program's code (`prov_hold_unwritten`).
	Destination,
}

// One borrow. A `mutable` one excludes every competing access; an immutable one
// permits compatible reads.
Prov_Loan :: struct {
	root:    Root_Id,
	path:    []Proj_Step,
	mutable: bool,
	reserved: Prov_Reservation,
	span:    Span,
	what:    string,
	// A `Param` loan of what the parameter already held when the call began, as
	// opposed to one of its own storage (design.md "Retaining a borrow").
	content: bool,
	// A `content_loans` entry: how many loads below the parameter it stands for.
	depth: int,
	// A `pointee_loans` entry, or the loan of a carrier a record parameter holds: the
	// position in `param_load_shape` of the path its loads start along, plus one; zero
	// for every other loan.
	pointee: int,
	// A loan of one of the carriers in the storage a chain of loads leads to, each
	// load between reading one carrier (`prov_caller_slots`): its position in that
	// storage's `last_load_shape`, plus one; zero when they share a loan, or the
	// loan stands for every depth below it.
	last: int,
	// For a content loan of storage whose type is known, `typed` and the carriers it holds
	// (`prov_caller_slots`): no store of another lands there (`loan_may_hold`).
	typed: bool,
	holds: []Carrier_Path,
	// A `thread_local` borrow a spawned call leaves in an argument, which the
	// spawn reports from the summary. One left by any other call crosses no
	// further than a borrow taken directly.
	written_back: bool,
	// A caller may have taken this one of a global before the call (`prov_lend_pair`).
	assumed: bool,
}

// What a later event wants of a slot's value. A `Kept` value is only held on to by
// a use of a view of its storage (`Prov_Event.keeps_live`): what it borrows must
// last, but nothing reads it, so it suspends nothing it reborrows
// (`live_reborrow_of`).
//
// The two between are of the check of standing borrows alone: what the body leaves in a
// global when it ends, and what a callback it was given may use of one.
Slot_Use :: enum u8 {
	None,
	Left,
	Callback,
	Kept,
	Used,
}

// What a slot is part of. `Local` is a variable's or parameter's own storage,
// `Literal` a slice literal's hidden array, and `Caller` what a parameter's loan
// stands for in storage this body cannot name (`prov_caller_slots`). A `Temporary`
// is a value only its own expression reads.
Prov_Slot_Kind :: enum u8 {
	Temporary,
	Local,
	Literal,
	Caller,
}

// A carrier value the analysis follows: a variable, parameter or expression
// temporary. Reaching loans are per slot, so overwriting one carrier ends only
// the value that was overwritten.
Prov_Slot :: struct {
	precision: Precision_Loss,
	kind:      Prov_Slot_Kind,
	// Holds a read-only view of what its loans lend, which may be mutable, so a read
	// of the same storage conflicts with none of them (`prov_view_through_carrier`).
	read_only_hold: bool,
	// What a `parallel` block's tasks are lent, which the join uses (`prov_spawn`).
	task_hold: bool,
	symbol:    Symbol_Id,
	name:      string,
	span:      Span,
	// The place inside the value this slot holds, from `carrier_shape`; empty for
	// the whole value.
	path: []Proj_Step,
	// The leaf carrier's type at `path`, so a borrow published into it takes the
	// field's own capability. INVALID_TYPE for non-content and truncated paths.
	content_type: Type_Id,
	// The value type `path` belongs to; an unshaped dependency is not projected.
	content_shape: Type_Id,
	// `path` stands for every carrier below it, so a write joins rather than
	// replaces; `content_mutable` when one of them may be a mutable carrier, which
	// the slot then is to every rule that asks (design.md "Minimum provenance
	// precision": lost precision removes no capability check).
	content_truncated: bool,
	content_mutable:   bool,
	// The borrow this temporary stands for, weakened once its destination is known.
	borrow: Prov_Slot_Borrow,
	// A result held across its exit path's deferred statements.
	returned: bool,
	// Read out through a carrier, so what it copies is known only once the
	// `Load` is resolved.
	loaded: bool,
	// What a call may only read of what an argument leads to (`prov_load_deep`): a store of
	// it copies no carrier from there.
	only_reached: bool,
	// Stands for what caller storage a parameter reaches holds at `path`
	// (`prov_caller_slots`), and that is a mutable carrier; `caller_one` when
	// that storage is one place, so a store lands here (`publish_into_caller`).
	caller_mutable: bool,
	caller_one:     bool,
	// Stands for one element of a view parameter's caller storage, which only
	// a store naming that element lands in and replaces (`prov_view_element`).
	caller_element: bool,
	// A definition has pointed it into an element of a view parameter, and one has
	// pointed it anywhere else (`prov_note_element_pointer`).
	element_defs:   bool,
	other_defs:     bool,
	// Read by a reordering, or handed back by a container's removal, whose reborrow
	// of what it read is a move (`Prov_Reborrow.moved`).
	moved_out:      bool,
	// Holds an element a `&mut` traversal's binding names, loaded through a mutable
	// view; what it reborrows is `Prov_Reborrow.names_element`.
	names_element:  bool,
	// Loaded on the way to a switch subject, which a payload binding views
	// through it (`prov_subject_view`).
	viewed: bool,
	// The paths, below the storage this slot's loans name, that its value may
	// point at, as `[count]` for `&mut h^.count`, and both `[count]` and
	// `[total]` for a pointer chosen between borrows of the two
	// (`prov_note_offset`). Nil until a definition names storage, and then
	// taken to point at the whole of it.
	offsets: []Prov_Offset,
	// Places past the limits were merged into a shared prefix
	// (`prov_union_offsets`), so this covers places the value may never point at
	// (design.md "Minimum provenance precision").
	offsets_merged: bool,
	// Held beside the carrier a call handed back, whose type tells the two apart
	// (`prov_point_within`), so it says nothing of where the value points.
	beside: bool,
}

// One place a value may point at (`Prov_Slot.offsets`): `path` below the
// storage it was reached in, which the carrier slot `storage` named. A value
// holding places of several such storages is taken to point at each of its
// places in every storage it names; `storage` only says which a place counts
// against when the limits merge places (`prov_union_offsets`).
Prov_Offset :: struct {
	path:    []Proj_Step,
	storage: int,
	// A call's result was taken to point here since its type fits here
	// (`prov_point_within`), which is no proof that it does, so a store replaces
	// nothing.
	fitted:  bool,
}

// How one definition of a named view slot relates what it views to the range
// a fresh borrow lends (`prov_note_view`): that borrow itself, as
// `s := a[mut 0:2]`; elements `lo` up to `hi` of another such slot, as
// `t := s[mut 1:]`, with `hi` -1 for its end; or `unknown`. A borrow whose
// end is not constant, as `d[mut :]` of a dynamic array, lends a range its
// loan's last step cannot name, so it is `open`, starting at element `lo`
// of what it is taken from.
Prov_View_Def :: struct {
	// For the reslice about to be defined, one more than the slot it defines.
	slot:     int,
	loan:     Loan_Id,
	// One more than the slot resliced, or 0.
	from:     int,
	lo, hi:   i64,
	unknown:  bool,
	open:     bool,
	// For a reslice, the definitions of the slot resliced that may reach it,
	// as indices into its `view_defs`, the slot's count among them standing
	// for one not recorded (`solve_view_defs`).
	reaching: []int,
}

// design.md "Places and overlap": the constant element `index` of a named
// view that a place reached through it is in, as `s[1]` for `s[1].count`
// (`prov_view_at`). `slot` is one more than the view's slot, or 0 when the place
// is in no such element. For a view parameter, `loan` is one more than its own
// loan. For a local view, `loan` is 0 and `reaching` are the definitions of the
// slot that may reach the place (`solve_view_defs`).
Prov_View_At :: struct {
	slot:     int,
	loan:     int,
	index:    i64,
	reaching: []int,
}

// A slot holding no fresh borrow. Zero would name loan 0 and event 0.
empty_prov_slot :: proc(symbol: Symbol_Id) -> Prov_Slot {
	return Prov_Slot {
		kind               = symbol != INVALID_SYMBOL ? .Local : .Temporary,
		symbol             = symbol,
		content_type       = INVALID_TYPE,
		content_shape      = INVALID_TYPE,
	}
}

// Whether a slot holds a carrier stored in lasting storage, a local's or a slice
// literal's hidden array's (design.md "Slice literals"), rather than a value
// only its own expression reads.
prov_slot_is_stored :: proc(entry: Prov_Slot) -> bool {
	return entry.kind == .Local || entry.kind == .Literal
}

// One provenance event, by its block and its index there.
Prov_Event_At :: struct {
	block: Block_Id,
	event: int,
}

// A carrier derived from an existing mutable carrier reborrows it, read-only or
// mutably: the source is suspended until the reborrow's last use (design.md
// "Weakening and reborrows").
Prov_Reborrow :: struct {
	source:  int,
	derived: int,
	span:    Span,
	mutable: bool,
	reserved: Prov_Reservation,
	// Only extends the reborrow `source` belongs to: its copies do not suspend it.
	passes_on: bool,
	// Taken from a read-only carrier that may come to hold a reborrow of a mutable one,
	// which extends it only if that carrier does, which is settled once every link is
	// made (`prov_settle_pending_reborrows`). Until then the solve does not see it.
	pending: bool,
	// Links a carrier to where a store through carriers landed it, or carriers a call
	// may have copied to each other, in both directions (`prov_link_copied_carriers`):
	// the `Prov_Event.store_id` of that store or call, before which it holds nothing here.
	from_store: int,
	// `derived` took the carrier from `source` in a reordering (`prov_assign_permutes`),
	// which leaves `source` a carrier of its own, or a container's removal, which leaves
	// the next element there, so `source` is not suspended, while what `source` was
	// itself derived from goes on to where the carrier went.
	moved: bool,
	// A `&mut` traversal's read of the elements it walks. Its binding is the element,
	// not a copy of it, so a reordering through the binding moves the carrier stored in
	// the element, and what it moves holds nothing of this read (`run_links_held_event`).
	names_element: bool,
	// Taken from a stored carrier through the binding lent that element, whose slot is
	// one less than this (`Flow_Graph.lent_aliases`). A loop's step to its next element,
	// and a use of the binding there, are no use of the element lent before.
	lent_by: int,
}

// A loan of `place`, reached through carriers, at `path` below their pointee
// (compiler-architecture.md "Ownership, lifecycle, and provenance"). `slot` is a
// snapshot of the carriers, whose value carries a bit of its own (`place_bit`).
// `what` names what it lends. A borrow, slice, or traversal of a place `borrows`
// it (design.md "Weakening and reborrows"), where a switch's payload bindings do
// not (design.md "Switch ownership"). `element` is the constant element of a view
// the place is in, if any.
Prov_Place_Loan :: struct {
	slot:    int,
	// Where in what the carriers name it is: an index of `pointings`.
	pointing: int,
	mutable: bool,
	borrows: bool,
	reserved: Prov_Reservation,
	what:    string,
	span:    Span,
	place:   string,
	element: Prov_View_At,
	// The slots of the view parameter's element the place is in (`carriers_element`).
	in_element: Prov_Element_Slots,
}

// Where a borrow of a place reached through carriers points: `below` where they do, each
// of `paths`. The walk gives those it knows, and the solve adds those of the carriers'
// values it finds there (`settle_pointing`), as of one defined over a loop's back edge or
// stored through a pointer. A value made by the borrow carries a bit saying it points here
// (`Row_Bits.at`), and one a call hands back may point at any of several places below.
Prov_Pointing :: struct {
	below: [][]Proj_Step,
	paths: [][]Proj_Step,
	// Places past the limits were merged, so each path covers all that is below it.
	merged: bool,
	// Per path, the place loans the borrow came through whenever it was taken there, a bit
	// each, once the solve has met it.
	through: [dynamic][]u8,
	// The place loan pointing here, or -1.
	place_loan: int,
	// Every loan its carriers held whenever it was taken, a bit each.
	loans: []u8,
	// The row it was last settled for, and `Prov_Solve.pointings_changed` then.
	seen:    []u8,
	seen_at: int,
	// `Prov_Solve.pointings_changed` as `paths` or `through` last changed.
	changed_at: int,
}

// Storage divided into parts that never overlap: the chunks of one `chunks_mut`
// traversal (standard-library.md "Chunks of a mutable slice"), or the halves of one
// `split_at_mut` (standard-library.md "Splitting a mutable slice"). A division has
// two marks, each a bit of a row (`division_bit`). A value made in a part carries
// that part's mark, and so does every copy of it and every borrow of a place in it,
// so the marks a row holds say which parts its value may be in, whatever name it was
// reached through: a place in one part is apart from a place in another
// (`in_another_part`).
//
// A split's marks are its halves'. A traversal `steps`: its first mark is of the
// chunk its loop's binding holds now and its second of every earlier chunk, and a
// step turns each first mark into the second before it binds the next chunk
// (`Prov_Kind.Chunk_Step`).
Prov_Division :: struct {
	steps: bool,
}

// The marks of division `index`, as `Prov_Event.division_mark` numbers them.
@(private)
division_marks :: proc(index: int) -> (first, second: int) {
	return 2 * index, 2 * index + 1
}

// ---------------------------------------------------- retention targets --

// How long a destination that stores a borrow lives.
Retain_Kind :: enum u8 {
	None,
	Process,
	Thread,
	Caller,
}

// Whether a root's storage is still valid at a destination of this kind. An
// allocation may be released or reset first, a `Param` answers with its own
// `@(escape)` contract, and unknown provenance proves nothing.
root_satisfies_retention :: proc(kind: Root_Kind, into: Retain_Kind) -> bool {
	#partial switch kind {
	case .Static, .Materialized:
		return true
	case .Thread_Local:
		return into != .Process
	}
	return false
}

retain_kind_for_root :: proc(kind: Root_Kind) -> Retain_Kind {
	#partial switch kind {
	case .Static:       return .Process
	case .Thread_Local: return .Thread
	case .Param:        return .Caller
	}
	return .None
}

// As `retain_kind_for_root`, for a place at `path` in the root's storage. What a
// by-value parameter owns is shared with the caller's argument, so an atomic or a lock
// there is in the caller's storage (design.md "Retaining a borrow").
retain_kind_for_place :: proc(c: ^Compiler, root: Prov_Root, path: []Proj_Step) -> Retain_Kind {
	sym := symbol_of(c, root.symbol)
	if root.kind != .Local || sym == nil || sym.kind != .Parameter || sym.mode != .Value {
		return retain_kind_for_root(root.kind)
	}
	for length in 0 ..< len(path) {
		if type_owns_elements(c, prov_type_at(c, sym.type, path[:length])) {
			return .Caller
		}
	}
	return value_lends_synchronized(c, prov_type_at(c, sym.type, path)) ? .Caller : .None
}

retain_kind_text :: proc(kind: Retain_Kind) -> string {
	switch kind {
	case .Process: return "process-lifetime storage"
	case .Thread:  return "thread-lifetime storage"
	case .Caller:  return "storage the caller owns"
	case .None:    return "storage"
	}
	return "storage"
}

// The level a parameter must be written at to be stored in this kind of place.
retain_kind_level :: proc(kind: Retain_Kind) -> Escape_Level {
	#partial switch kind {
	case .Process, .Thread:
		return .Static
	}
	return .Stored
}

// ------------------------------------------------------- escape levels --

// `@(escape=<level>)`: what a call may leave behind that depends on one
// parameter. Each level allows everything the one before it does.
Escape_Level :: enum u8 {
	None,   // nothing outlives the call, not even a result
	Result, // a result may borrow it (the default)
	Stored, // it may be retained in one of the call's mutable destinations
	Static, // it may be retained in process-lifetime storage
}

escape_level_name :: proc(level: Escape_Level) -> string {
	switch level {
	case .None:   return "none"
	case .Result: return "result"
	case .Stored: return "stored"
	case .Static: return "static"
	}
	return "result"
}

// ------------------------------------------------------------- the solver --

// Per-body solver state. `reach` (forward) is which loans each slot may hold,
// `live` (backward) which slots have a later use; a loan is live wherever a slot
// holding it is.
@(private)
Prov_Solve :: struct {
	// `solve_links` ran: it adds to the graph, so it runs once.
	links_solved: bool,
	// The slots a `Publish` being run lands in (`link_landed_stores`).
	landed: ^[dynamic]int,
	// Why a diagnostic may be imprecise; never consulted by the rules.
	precision:            []Precision_Loss,
	merged_precision:     Precision_Loss,
	diagnostic_precision: Precision_Loss,
	graph:   ^Flow_Graph,
	k:       ^Checker,
	slots:   int,
	loans:   int,
	// Bytes per slot row, two bits per loan. Bytes measured faster than 64-bit
	// words and than unpacked rows on the corpus. Bit `i` says the slot may hold
	// loan `i`; bit `loans + i` says it may hold it on a path that already ended
	// it, so `free` may release it twice. Kept per slot, a pointer reassigned
	// after its release is not confused with the released one, and the stale
	// bits travel with every copy of the row.
	row_bytes: int,
	reach:   []u8,
	// Each row `reach` holds, by handle, and which rows have changed since
	// (`src/borrow_tables.odin`).
	reach_rows:    Interned_Rows,
	reach_handles: []u32,
	reach_written: [dynamic]int,
	// A loan ended on every path to here. Checks skip only these, so an
	// invalidation that reaches its own loop head still meets the loan it ends.
	ended:   []bool,
	// The loans of each root, by index in `graph.loans`, and scratch for a row
	// of their bits (`Rebind`, `mark_released`).
	loans_of_root: [][dynamic]int,
	root_mask:     []u8,
	// What a stored slot's value is a copy of (`find_copied_types`).
	copied_types: []Type_Id,
	// The slots the last `Rearrange` reached.
	rearranged: [dynamic]int,
	// Per slot, which links its value may have come through, as a handle of
	// `link_rows` (`solve_links_held`).
	links_held: []u32,
	// Per slot, which carriers its value was loaded below (`Loaded_Below`).
	below: Loaded_Below,
	// Where in what the parameters reach each slot's value was loaded from, once a
	// conflict asks, and the event the report is at.
	positions: Positions,
	reporting: Prov_Event_At,
	// Each distinct row, with one bit per reborrow.
	link_rows:      Interned_Rows,
	link_row_bytes: int,
	// Scratch: a value being defined, a row being changed, and the reborrows of one
	// slot (`end_links_of_value`).
	link_row_value: []u8,
	link_row_edit:  []u8,
	slot_links:     [dynamic]int,
	// A bit per reborrow that is `names_element`, and the reborrows each
	// `store_id` makes.
	links_naming_element: []u8,
	links_of_store: [][dynamic]int,
	// Whether an interned link row holds a reborrow of a slot with many
	// (`row_holds_reborrow_of`), as of `row_holds_indexed` reborrows.
	row_holds:         map[u64]bool,
	row_holds_indexed: int,
	// Whether a definition of a reborrow's derived slot names its source. One that none
	// does, as a capture's copy of what its source derives from, is made by each of them.
	link_is_named:  []bool,
	// Scratch: the loans one event ends or re-establishes (`event_loans`), and
	// one flag per loan, all false between events, to name each once.
	released: []bool,
	released_indices: [dynamic]int,
	// Scratch: the slots `live_place_bits` gathered, and the live slots holding a
	// link (`live_reborrow_of`).
	live_slots:   [dynamic]int,
	// Scratch: a mask of loans of one root (`event_root_loans`).
	met_loans:    []u8,
	link_holders: [dynamic]int,
	// Scratch: the loans a load has gone on through, those a `.Writable` one has yet to,
	// and those any other may, which are the ones in what it read that lead to a carrier.
	load_expanded: []bool,
	load_pending:  []u8,
	load_followed: []u8,
	// Scratch: the places the carriers of a load or a store hold borrows of that the walk
	// did not know, the slots there of one loan, and where a store lands at them; and
	// whether the last load read any.
	carried:       [dynamic]Carried_Place,
	carried_slots: [dynamic]int,
	landings:      [dynamic]Carried_Landing,
	carried_read:  bool,
	// Whether `settle_pointing` found a place since the last pass over the blocks.
	pointings_grew: bool,
	// How often it changed any, and scratch for the place loans a row came through.
	pointings_changed: int,
	came_through:      []u8,
	// What a row holds besides loans (`Row_Bits`), and scratch for a row of them.
	bits:          Row_Bits,
	origin:        []u8,
	live:    []Slot_Use,
	uses:    []Span,
	merged:  []u8,
	// The spawns whose tasks may be running on entry to each block (`task_window`).
	window_entry: [][]u8,
	// Where `report_provenance` has reported a borrow diagnostic, by file and start.
	reported: map[[2]u32]bool,
}

@(private)
reach_row :: proc(state: ^Prov_Solve, buffer: []u8, slot: int) -> []u8 {
	return buffer[slot * state.row_bytes:(slot + 1) * state.row_bytes]
}

// Where the bits of a row that name no loan begin. Rows are joined and copied whole, and
// no loan's check sees these. `count` is all a row holds.
@(private)
Row_Bits :: struct {
	// Per place loan: the value may have come through it.
	place:    int,
	// Per mark of a division (`Prov_Division`): the value may be in that part.
	division: int,
	// Per place loan: on some path the value came not through it, so without the bit it
	// came through it on every one (`came_through`).
	apart:    int,
	// Per `Prov_Pointing`: the value may point there in what its loans name.
	at:       int,
	// The value may point at the whole of what its loans name.
	whole:    int,
	// Per place loan: the value may be a borrow of its place, and so keeps the place lent
	// (`place_loan_use`), where a view read out of the place may have come through the
	// loan but is a copy of what is stored there.
	lent:     int,
	count:    int,
	// Rows of every `apart` bit; of those and `whole`, as a borrow taken directly has;
	// and of the `at` bits and `whole`.
	apart_mask, direct_mask, at_mask: []u8,
}

@(private = "file")
make_row_bits :: proc(graph: ^Flow_Graph, loans: int) -> (bits: Row_Bits) {
	places := len(graph.place_loans)
	bits.place = 2 * loans
	bits.division = bits.place + places
	bits.count = bits.division + 2 * len(graph.divisions)
	if places > 0 || len(graph.pointings) > 0 {
		bits.apart = bits.count
		bits.at = bits.apart + places
		bits.whole = bits.at + len(graph.pointings)
		bits.lent = bits.whole + 1
		bits.count = bits.lent + places
	}
	return
}

@(private = "file")
make_bit_masks :: proc(state: ^Prov_Solve) {
	alloc := state.graph.alloc
	bits := &state.bits
	bits.apart_mask = make([]u8, state.row_bytes, alloc)
	bits.direct_mask = make([]u8, state.row_bytes, alloc)
	bits.at_mask = make([]u8, state.row_bytes, alloc)
	if bits.whole == 0 {
		return
	}
	for bit in bits.apart ..< bits.at { bit_mark(bits.apart_mask, bit) }
	for bit in bits.at ..= bits.whole { bit_mark(bits.at_mask, bit) }
	copy(bits.direct_mask, bits.apart_mask)
	bit_mark(bits.direct_mask, bits.whole)
}

// The bit a place loan's snapshot sets in its row (`Prov_Place_Loan`).
@(private)
place_bit :: proc(state: ^Prov_Solve, place_loan: int) -> int {
	return state.bits.place + place_loan
}

// The bit of a value that keeps the place lent (`Row_Bits.lent`).
@(private)
lent_bit :: proc(state: ^Prov_Solve, place_loan: int) -> int {
	return state.bits.lent + place_loan
}

@(private)
division_bit :: proc(state: ^Prov_Solve, mark: int) -> int {
	return state.bits.division + mark
}

// Whether the value of `row` came through a place loan on every path here: it is that
// loan's, or was read out through a carrier that is.
@(private)
came_through :: proc(state: ^Prov_Solve, row: []u8, place_loan: int) -> bool {
	return bit_get(row, place_bit(state, place_loan)) && !bit_get(row, state.bits.apart + place_loan)
}

// Makes `state.merged` hold a loan taken directly: it came through no place loan, and
// points at the whole of what the loan names.
@(private = "file")
mark_direct_loan :: proc(state: ^Prov_Solve, loan: int) {
	bit_mark(state.merged, loan)
	bytes_or(state.merged, state.bits.direct_mask)
}

// The later use keeping a place loan lent: of its snapshot, or else of a live
// slot carrying its bit. False when nothing live carries it. `carrying` is what
// `live_place_bits` gathered for this event.
@(private)
place_loan_use :: proc(state: ^Prov_Solve, place_loan: int, live: []Slot_Use, uses: []Span, carrying: Live_Place_Bits) -> (Span, bool) {
	snapshot := state.graph.place_loans[place_loan].slot
	if live[snapshot] != .None {
		return uses[snapshot], true
	}
	bit := lent_bit(state, place_loan)
	if !bit_get(carrying.row, bit) {
		return {}, false
	}
	for slot in carrying.slots {
		if bit_get(reach_row(state, state.reach, slot), bit) {
			return uses[slot], true
		}
	}
	return {}, false
}

// The slots an event's place loans may be kept lent by, and every bit they hold.
// A read conflicts with no slot holding only a read-only view
// (`Prov_Slot.read_only_hold`).
@(private)
Live_Place_Bits :: struct {
	slots: []int,
	row:   []u8,
}

@(private)
live_place_bits :: proc(state: ^Prov_Solve, live: []Slot_Use, read: bool) -> Live_Place_Bits {
	clear(&state.live_slots)
	mem.zero_slice(state.merged)
	for use, slot in live {
		if use != .None && !(read && state.graph.prov_slots[slot].read_only_hold) {
			append(&state.live_slots, slot)
			bytes_or(state.merged, reach_row(state, state.reach, slot))
		}
	}
	return {state.live_slots[:], state.merged}
}

// Iterates every still-valid loan held by some slots, as (slot, loan index):
// each slot with a later use (`live_loans`), or each of a list (`slots_loans`).
@(private)
Live_Loans :: struct {
	state: ^Prov_Solve,
	slots: []int,
	every: bool, // every slot in `state`, rather than `slots`
	live:  []Slot_Use,
	at:    int,
	slot:  int,
	loans: Set_Bits, // those of `slot` not visited yet
}

@(private)
live_loans :: proc(state: ^Prov_Solve, live: []Slot_Use) -> Live_Loans {
	return Live_Loans{state = state, live = live, every = true, at = -1}
}

@(private)
slots_loans :: proc(state: ^Prov_Solve, slots: []int) -> Live_Loans {
	return Live_Loans{state = state, slots = slots, at = -1}
}

@(private)
next_live_loan :: proc(it: ^Live_Loans) -> (slot: int, index: int, ok: bool) {
	count := it.every ? it.state.slots : len(it.slots)
	for {
		for loan in next_set_bit(&it.loans) {
			if !it.state.ended[loan] {
				return it.slot, loan, true
			}
		}
		it.at += 1
		if it.at >= count {
			return 0, 0, false
		}
		it.slot = it.every ? it.at : it.slots[it.at]
		if it.live == nil || it.live[it.slot] != .None {
			it.loans = set_bits(reach_row(it.state, it.state.reach, it.slot), it.state.loans)
		}
	}
}

// A few loans, as the bytes of a row from `first` on that name them.
@(private)
Loan_Mask :: struct {
	bytes: []u8,
	first: int,
}

// The first loan of `loans` that `slot` holds.
@(private)
held_loan :: proc(state: ^Prov_Solve, slot: int, loans: Loan_Mask) -> (index: int, held: bool) {
	row := reach_row(state, state.reach, slot)[loans.first:]
	for mask, at in loans.bytes {
		if both := mask & row[at]; both != 0 {
			return (loans.first + at) * 8 + int(intrinsics.count_trailing_zeros(both)), true
		}
	}
	return
}

// Sets up `state` as a walk reaches `block`; false for a block no path reaches.
@(private)
solve_enter_block :: proc(state: ^Prov_Solve, block: ^Flow_Block) -> bool {
	enter_block_tables(state, block.reach_entry, block.precision_entry, block.ended_entry)
	return block.prov_visited
}

@(private = "file")
enter_block_tables :: proc(state: ^Prov_Solve, reach: [][]u32, precision: [][]Precision_Loss, ended: [][]bool) {
	reach_load(state, reach)
	block_table_put(precision, state.precision)
	block_table_put(ended, state.ended)
}

@(private)
solve_provenance :: proc(k: ^Checker, graph: ^Flow_Graph) {
	state := Prov_Solve{graph = graph, k = k}
	if prepare_state(&state) {
		solve_reaching(&state)
		report_solved(&state)
	}
}

// A body's root and region diagnostics, once its reach is solved. Its summaries
// may have been read off the same solve, which solves the links for some
// (`settle_carrier_moves`).
@(private)
report_solved :: proc(state: ^Prov_Solve) {
	if !state.links_solved {
		solve_links(state)
	}
	solve_loan_liveness(state)
	report_provenance(state)
}

// Sizes the per-block lattice storage; false when there is nothing to solve.
@(private)
prepare_state :: proc(state: ^Prov_Solve) -> bool {
	graph := state.graph
	state.slots = len(graph.prov_slots)
	state.loans = len(graph.loans)
	if state.loans == 0 && !graph.has_region_event && !graph.has_window_event && graph.mode != .Prov_Standing {
		return false
	}
	// A row holds each loan's bit, whether it was invalidated, and then `Row_Bits`.
	state.bits = make_row_bits(graph, state.loans)
	state.row_bytes = (state.bits.count + 7) / 8
	make_bit_masks(state)
	state.origin = make([]u8, state.row_bytes, graph.alloc)
	state.came_through = make([]u8, (len(graph.place_loans) + 7) / 8, graph.alloc)
	for block in graph.blocks {
		block.prov_visited = false
	}
	state.reach = make([]u8, max(state.slots * state.row_bytes, 1), graph.alloc)
	state.reach_rows = interned_rows_make(state.row_bytes, graph.alloc)
	state.reach_handles = make([]u32, state.slots, graph.alloc)
	state.reach_written = make([dynamic]int, 0, 16, graph.alloc)
	state.precision = make([]Precision_Loss, state.slots, graph.alloc)
	state.released = make([]bool, state.loans, graph.alloc)
	state.released_indices = make([dynamic]int, graph.alloc)
	state.live_slots = make([dynamic]int, graph.alloc)
	state.met_loans = make([]u8, state.row_bytes, graph.alloc)
	state.link_holders = make([dynamic]int, graph.alloc)
	state.load_expanded = make([]bool, state.loans, graph.alloc)
	state.load_pending = make([]u8, state.row_bytes, graph.alloc)
	state.load_followed = make([]u8, state.row_bytes, graph.alloc)
	state.carried = make([dynamic]Carried_Place, graph.alloc)
	state.carried_slots = make([dynamic]int, graph.alloc)
	state.landings = make([dynamic]Carried_Landing, graph.alloc)
	state.ended = make([]bool, state.loans, graph.alloc)
	state.rearranged = make([dynamic]int, graph.alloc)
	state.live = make([]Slot_Use, state.slots, graph.alloc)
	state.uses = make([]Span, state.slots, graph.alloc)
	state.merged = make([]u8, state.row_bytes, graph.alloc)
	state.loans_of_root = make([][dynamic]int, len(graph.roots), graph.alloc)
	for loan, index in graph.loans {
		if loan.root != NO_ROOT {
			if state.loans_of_root[int(loan.root)] == nil {
				state.loans_of_root[int(loan.root)] = make([dynamic]int, graph.alloc)
			}
			append(&state.loans_of_root[int(loan.root)], index)
		}
	}
	state.root_mask = make([]u8, state.row_bytes, graph.alloc)
	settle_pool_joins(state)
	solve_view_defs(graph)
	return true
}

// Links each store's copies to the slots it lands in, at the settled reach.
@(private = "file")
link_landed_stores :: proc(state: ^Prov_Solve) {
	graph := state.graph
	if !graph.has_linked_store {
		return
	}
	stores := 0
	for block in graph.blocks {
		if !solve_enter_block(state, block) {
			continue
		}
		for &event in block.prov {
			retained, is_retained := event.store.(Prov_Store_Retained)
			copies := event.kind == .Rearrange && event.rearranged.copied
			if !copies && (event.kind != .Publish || !event.links_copies && !is_retained) {
				run_prov_event(state, event, state.reach, state.ended)
				continue
			}
			landed := make([dynamic]int, 0, 4, graph.alloc)
			state.landed = &landed
			run_prov_event(state, event, state.reach, state.ended)
			state.landed = nil
			stores += 1
			event.store_id = stores
			taken := len(graph.reborrows)
			if copies {
				prov_link_copied_carriers(graph, event, state.rearranged[:])
			} else if is_retained {
				prov_link_retained(graph, event, retained, landed[:])
			} else {
				prov_link_landed(graph, event, landed[:])
			}
			for &reborrow in graph.reborrows[taken:] {
				reborrow.from_store = stores
			}
		}
	}
}

// Forward: which loans each carrier slot may hold, and which loans an earlier
// invalidation already ended.
@(private)
solve_reaching :: proc(state: ^Prov_Solve) {
	graph := state.graph
	queue := block_queue_from_entry(graph)
	visits := make([]int, len(graph.blocks), graph.alloc)
	state.k.c.provenance_stats.solved_blocks += len(graph.blocks)
	for {
		reach_blocks(state, &queue, visits)
		if !state.pointings_grew {
			return
		}
		// What a borrow points at has grown, which every block may read.
		state.pointings_grew = false
		for block, id in graph.blocks {
			if block.prov_visited { block_queue_wake(&queue, Block_Id(id)) }
		}
	}
}

// How often a block is walked before it only adds to what left it. What a load reads
// depends on what its carriers may point at, so more of that can mean less of what it
// read, and two such loads round one loop would undo each other's answer for ever.
@(private = "file")
REACH_VISITS_UNJOINED :: 16

@(private = "file")
reach_blocks :: proc(state: ^Prov_Solve, queue: ^Block_Queue, visits: []int) {
	graph := state.graph
	for id in block_queue_pop(queue) {
		block := graph.blocks[id]
		first := join_block_entry(state, block, id)
		reach_settle(state)
		block_table_take(&block.reach_entry, state.reach_handles, first == nil ? nil : first.reach_exit, graph.alloc)
		block_table_take(&block.precision_entry, state.precision, first == nil ? nil : first.precision_exit, graph.alloc)
		block_table_take(&block.ended_entry, state.ended, first == nil ? nil : first.ended_exit, graph.alloc)
		for event in block.prov {
			run_prov_event(state, event, state.reach, state.ended)
		}
		visits[id] += 1
		if visits[id] > REACH_VISITS_UNJOINED {
			reach_join(state, block.reach_exit)
			block_table_or(block.precision_exit, state.precision)
			block_table_and(block.ended_exit, state.ended)
		}
		reach_settle(state)
		if block.prov_visited &&
		   block_table_equal(block.precision_exit, state.precision) &&
		   block_table_equal(block.reach_exit, state.reach_handles) &&
		   block_table_equal(block.ended_exit, state.ended) {
			continue
		}
		block_table_take(&block.reach_exit, state.reach_handles, block.reach_entry, graph.alloc)
		block_table_take(&block.precision_exit, state.precision, block.precision_entry, graph.alloc)
		block_table_take(&block.ended_exit, state.ended, block.ended_entry, graph.alloc)
		block.prov_visited = true
		block_queue_wake_all(queue, block.succs[:])
	}
}

// Makes the flat tables what reaches `block`, and returns the first predecessor they were
// taken from. A predecessor not visited yet stays out of the meet.
@(private = "file")
join_block_entry :: proc(state: ^Prov_Solve, block: ^Flow_Block, id: Block_Id) -> ^Flow_Block {
	graph := state.graph
	if id == 0 {
		enter_block_tables(state, nil, nil, nil)
		// A borrowed parameter arrives already holding the caller's root.
		for entry in graph.entry_defs {
			row := reach_row_written(state, state.reach, entry.slot)
			bit_mark(row, int(entry.loan))
			bytes_or(row, state.bits.direct_mask)
			state.precision[entry.slot] |= graph.prov_slots[entry.slot].precision
		}
		return nil
	}
	first: ^Flow_Block
	for predecessor in block.preds {
		source := graph.blocks[predecessor]
		if !source.prov_visited {
			continue
		}
		state.k.c.provenance_stats.block_joins += 1
		if first == nil {
			first = source
			enter_block_tables(state, source.reach_exit, source.precision_exit, source.ended_exit)
			continue
		}
		reach_join(state, source.reach_exit)
		block_table_or(source.precision_exit, state.precision)
		block_table_and(source.ended_exit, state.ended)
	}
	if first == nil {
		enter_block_tables(state, nil, nil, nil)
	}
	return first
}

// The links, once reach is solved: links depend on reach, and what each slot
// holds of them on the links. Stores that landed link first, and content reads
// resolve, before pending reborrows settle and the held links are solved.
@(private)
solve_links :: proc(state: ^Prov_Solve) {
	state.links_solved = true
	link_landed_stores(state)
	resolve_content_reads(state)
	prov_settle_pending_reborrows(state.graph)
	solve_links_held(state)
}

// design.md "Weakening and reborrows": forward, once every reborrow has settled, which of
// them each slot's value may have come through. A copy takes what its source held and the
// link it was copied by, and a new value in a slot ends what was taken from the old, so
// which definition reaches is in the row: a reborrow of a value no slot holds any more
// suspends nothing, on the paths where that is so.
@(private = "file")
solve_links_held :: proc(state: ^Prov_Solve) {
	graph := state.graph
	links := len(graph.reborrows)
	if links == 0 {
		return
	}
	state.link_row_bytes = (links + 7) / 8
	state.links_held = make([]u32, state.slots, graph.alloc)
	state.link_row_value = make([]u8, state.link_row_bytes, graph.alloc)
	state.link_row_edit = make([]u8, state.link_row_bytes, graph.alloc)
	state.slot_links = make([dynamic]int, graph.alloc)
	state.link_rows = interned_rows_make(state.link_row_bytes, graph.alloc)
	index_links(state)
	loaded_below_make(state)
	visited := make([]bool, len(graph.blocks), graph.alloc)
	queue := block_queue_from_entry(graph)
	for id in block_queue_pop(&queue) {
		block := graph.blocks[id]
		mem.zero_slice(state.links_held)
		first, first_below: [][]u32
		joined := false
		for predecessor in block.preds {
			if visited[int(predecessor)] {
				from := graph.blocks[predecessor]
				interned_join(&state.link_rows, state.links_held, from.links_exit, state.link_row_edit, every = false)
				join_loaded_below(state, from.below_exit, !joined)
				if !joined { first, first_below = from.links_exit, from.below_exit }
				joined = true
			}
		}
		if !joined {
			mem.zero_slice(state.below.held)
		}
		block_table_take(&block.links_entry, state.links_held, first, graph.alloc)
		block_table_take(&block.below_entry, state.below.held, first_below, graph.alloc)
		for event in block.prov {
			run_links_held_event(state, event, state.links_held)
		}
		if visited[id] && block_table_equal(block.links_exit, state.links_held) && block_table_equal(block.below_exit, state.below.held) {
			continue
		}
		visited[id] = true
		block_table_take(&block.links_exit, state.links_held, block.links_entry, graph.alloc)
		block_table_take(&block.below_exit, state.below.held, block.below_entry, graph.alloc)
		block_queue_wake_all(&queue, block.succs[:])
	}
}

// The reborrows made by each store, and which reborrows a definition of the
// derived slot names.
@(private = "file")
index_links :: proc(state: ^Prov_Solve) {
	graph := state.graph
	context.allocator = graph.alloc
	state.link_is_named = make([]bool, len(graph.reborrows))
	state.links_naming_element = make([]u8, state.link_row_bytes, graph.alloc)
	stores := 0
	for link, index in graph.reborrows {
		if link.names_element {
			bit_mark(state.links_naming_element, index)
		}
		stores = max(stores, link.from_store)
	}
	state.links_of_store = make([][dynamic]int, stores + 1)
	for link, index in graph.reborrows {
		if link.from_store > 0 {
			append(&state.links_of_store[link.from_store], index)
		}
	}
	for block in graph.blocks {
		for event in block.prov {
			if event.kind != .Def && event.kind != .Load {
				continue
			}
			deriving := prov_reborrows_deriving(graph, event.slot)
			for link, index in prov_next_reborrow(graph, &deriving) {
				if slice.contains(event.sources, link.source) {
					state.link_is_named[index] = true
				}
			}
		}
	}
}

// A new value in `slot` ends what was taken from its old one, unless it came from there,
// as then the old value goes on being held, as `cur = copy_of_cur` does.
@(private)
end_links_of_value :: proc(state: ^Prov_Solve, held: []u32, slot: int, value: []u8) {
	graph := state.graph
	// Gathered once, as every row below may ask about all of them.
	links := &state.slot_links
	clear(links)
	taken := prov_reborrows_from(graph, slot)
	for _, index in prov_next_reborrow(graph, &taken) {
		if bit_get(value, index) {
			return
		}
		append(links, index)
	}
	if len(links) == 0 {
		return
	}
	// A row holding none of them stays as it is, so this asks each row only about these
	// links: a row may be as wide as the body has reborrows.
	edit := state.link_row_edit
	for &row in held {
		if row == 0 || !row_holds_reborrow_of(state, row, slot, links[:]) {
			continue
		}
		copy(edit, state.link_rows.rows[row])
		for index in links {
			bit_clear(edit, index)
		}
		row = intern_row(&state.link_rows, edit)
	}
}

// Past this many reborrows of one slot, whether a row holds one is kept.
@(private = "file")
ROW_HOLDS_KEPT_PAST :: 8

// Whether interned link row `row` holds any of `links`, the reborrows of `slot`. A row
// never changes once interned, so for a slot with many reborrows the answer is kept: a
// carrier given a new value after each of thousands of copies asked every row about
// every copy again, and took cubic time.
@(private = "file")
row_holds_reborrow_of :: proc(state: ^Prov_Solve, row: u32, slot: int, links: []int) -> bool {
	kept := state.link_rows.rows[row]
	if len(links) <= ROW_HOLDS_KEPT_PAST {
		for index in links {
			if bit_get(kept, index) {
				return true
			}
		}
		return false
	}
	if reborrows := len(state.graph.reborrows); state.row_holds == nil || state.row_holds_indexed != reborrows {
		state.row_holds = make(map[u64]bool, 64, state.graph.alloc)
		state.row_holds_indexed = reborrows
	}
	key := u64(row) << 32 | u64(slot)
	if holds, found := state.row_holds[key]; found {
		return holds
	}
	holds := false
	for index in links {
		if bit_get(kept, index) {
			holds = true
			break
		}
	}
	state.row_holds[key] = holds
	return holds
}

@(private)
run_links_held_event :: proc(state: ^Prov_Solve, event: Prov_Event, held: []u32) {
	graph := state.graph
	if state.link_row_bytes == 0 {
		return
	}
	run_loaded_below_event(state, event)
	#partial switch event.kind {
	case .Def, .Load:
		slot := event.slot
		value := state.link_row_value
		mem.zero_slice(value)
		// A definition joining the slot's own value does not end it.
		joins := event.kind == .Def && slice.contains(event.sources, slot)
		if joins {
			bytes_or(value, state.link_rows.rows[held[slot]])
		}
		// What was read below an old value that is no copy is reached no more.
		keeps_nothing := event.replaces_read && !holds_a_copy(state, held[slot])
		deriving := prov_reborrows_deriving(graph, slot)
		for link, index in prov_next_reborrow(graph, &deriving) {
			if keeps_nothing || link.from_store > 0 || state.link_is_named[index] && !slice.contains(event.sources, link.source) {
				continue
			}
			from := state.link_rows.rows[held[link.source]]
			if link.moved {
				for byte, at in from {
					value[at] |= byte &~ state.links_naming_element[at]
				}
			} else {
				bytes_or(value, from)
			}
			bit_mark(value, index)
		}
		if !joins {
			end_links_of_value(state, held, slot, value)
		}
		held[slot] = intern_row(&state.link_rows, value)
	case .Publish, .Rearrange:
		// A store or a call starts what it links, and a store ends what was taken from a
		// slot it replaces, which holds another carrier now.
		stored := state.link_row_value
		mem.zero_slice(stored)
		for source in event.sources {
			bytes_or(stored, state.link_rows.rows[held[source]])
		}
		links := event.store_id > 0 && event.store_id < len(state.links_of_store)
		if links && event.replaces_read {
			links = !lands_on_nothing_held(state, event.store_id, held)
		}
		for slot in event.replaces {
			held[slot] = 0
		}
		if links {
			// A call's links run both ways through a hub, so this goes until they settle.
			for changed := true; changed; {
				changed = false
				for index in state.links_of_store[event.store_id] {
					link := graph.reborrows[index]
					copy(state.link_row_edit, state.link_rows.rows[held[link.derived]])
					bit_mark(state.link_row_edit, index)
					bytes_or(state.link_row_edit, state.link_rows.rows[held[link.source]])
					row := intern_row(&state.link_rows, state.link_row_edit)
					if row != held[link.derived] {
						held[link.derived] = row
						changed = true
					}
				}
			}
		}
		for slot in event.replaces {
			// A record stored whole leaves each place the carriers of its own field, which
			// is what the store's links made that place hold.
			end_links_of_value(state, held, slot, links ? state.link_rows.rows[held[slot]] : stored)
		}
	}
}

// Whether every slot a store lands in holds no copy of another carrier, so a value read
// below the place it replaces is reached no more once it does (`Prov_Event.replaces_read`).
@(private = "file")
lands_on_nothing_held :: proc(state: ^Prov_Solve, store_id: int, held: []u32) -> bool {
	for index in state.links_of_store[store_id] {
		if holds_a_copy(state, held[state.graph.reborrows[index].derived]) {
			return false
		}
	}
	return true
}

// Whether a link row holds a reborrow other than a `&mut` traversal's read of the
// element its binding names, which is that element and no copy of it.
@(private = "file")
holds_a_copy :: proc(state: ^Prov_Solve, row: u32) -> bool {
	for byte, at in state.link_rows.rows[row] {
		if byte &~ state.links_naming_element[at] != 0 {
			return true
		}
	}
	return false
}

@(private)
run_prov_event :: proc(state: ^Prov_Solve, event: Prov_Event, reach: []u8, ended: []bool) {
	graph := state.graph
	// `ended` holds the loans ended on every path. A loop head re-establishes
	// its loans, so an end inside the body does not reach its entry through the
	// back edge, and a creation site that runs again starts a new, valid
	// instance.
	changed := event_loans(state, event, reach)
	revived := event.kind == .Live
	mark_released(state, changed, revived, reach)
	for index in changed {
		ended[index] = !revived
	}
	if event.kind == .Def && event.loan != NO_LOAN {
		ended[int(event.loan)] = false
	}
	#partial switch event.kind {
	case .Def:
		loss := graph.prov_slots[event.slot].precision | path_precision(event.path) | event.precision
		loss |= merge_sources(state, reach, event.sources)
		if event.loan != NO_LOAN {
			// A creation site that runs again starts a new, valid instance.
			loss |= path_precision(graph.loans[int(event.loan)].path)
			if event.views {
				bit_mark(state.merged, int(event.loan))
			} else {
				mark_direct_loan(state, int(event.loan))
			}
			bit_clear(state.merged, state.loans + int(event.loan))
		}
		if event.pointing > 0 {
			settle_pointing(state, event.pointing - 1, state.merged)
		}
		if at := event.place_loan - 1; at >= 0 {
			bit_mark(state.merged, place_bit(state, at))
			bit_mark(state.merged, lent_bit(state, at))
			bit_clear(state.merged, state.bits.apart + at)
		}
		// A switch's payload is only viewed there, so its carriers point where they did.
		if event.pointing > 0 && (event.place_loan == 0 || graph.place_loans[event.place_loan - 1].borrows) {
			for mask, at in state.bits.at_mask { state.merged[at] &~= mask }
			bit_mark(state.merged, state.bits.at + event.pointing - 1)
		}
		if event.division_mark > 0 {
			bit_mark(state.merged, division_bit(state, event.division_mark - 1))
		}
		copy(reach_row_written(state, reach, event.slot), state.merged)
		state.precision[event.slot] = loss
	case .Chunk_Step:
		// Every value in the chunk bound until now is in an earlier one.
		current := division_bit(state, event.division_mark - 1)
		earlier := current + 1
		for slot in 0 ..< state.slots {
			if bit_get(reach_row(state, reach, slot), current) {
				row := reach_row_written(state, reach, slot)
				bit_clear(row, current)
				bit_mark(row, earlier)
			}
		}
	case .Load:
		load_pointee_content(state, event, reach)
	case .Rearrange:
		rearrange_carriers(state, event, reach)
	case .Rebind:
		// Every slot drops the root's loans, with whether they ended.
		loans := root_loans(state, event.root)
		if len(loans) == 0 {
			break
		}
		mask := state.root_mask
		mem.zero_slice(mask)
		for index in loans {
			bit_mark(mask, index)
			bit_mark(mask, state.loans + index)
		}
		next_slot: for slot in 0 ..< state.slots {
			row := reach_row(state, reach, slot)
			for value, at in mask {
				if row[at] & value != 0 {
					row = reach_row_written(state, reach, slot)
					for bits, clear_at in mask { row[clear_at] &~= bits }
					continue next_slot
				}
			}
		}
	case .Publish:
		// Joins into every root the carrier may name.
		settled := publish_settled(state, event, reach)
		state.merged_precision = path_precision(settled.path) | merge_sources(state, reach, event.sources)
		one := publish_one_loan(state, settled, reach, ended)
		for slot in event.into {
			loans := set_bits(reach_row(state, reach, slot), state.loans)
			for index in next_set_bit(&loans) {
				if !ended[index] {
					publish_into_loan(state, reach, index, settled, index == one, state.precision[slot])
				}
			}
		}
		for landing in state.landings {
			if !ended[landing.loan] {
				settled.path = prov_concat_path(state.graph, landing.at.path, landing.at.below)
				publish_into_loan(state, reach, landing.loan, settled, false, state.precision[landing.carrier])
			}
		}
	}
}

// Makes `state.merged` what the slots of `sources` hold, leaving out the slot
// `except`, and returns the precision they lost.
@(private)
merge_sources :: proc(state: ^Prov_Solve, reach: []u8, sources: []int, except := -1) -> (loss: Precision_Loss) {
	mem.zero_slice(state.merged)
	for source in sources {
		if source != except {
			loss |= state.precision[source]
			bytes_or(state.merged, reach_row(state, reach, source))
		}
	}
	return
}

// design.md "Places and overlap": the one element of a view parameter that `carriers` all
// point into here, as `p` after `p := &mut s[0]`, so what goes through them is in that element
// as what goes through `s[0]` is. Each must hold a borrow of it and no borrow of anything
// else, which the place loan bits show wherever that borrow was made, past a loop's back edge
// too. A definition that makes no such borrow the walk has ruled out, if it had met one
// (`prov_may_point_at_element`), and one it had not uses all of `s`, and so conflicts with
// what is left in it. Given `loan_held`, only the carriers holding that loan count.
@(private)
carriers_element :: proc(state: ^Prov_Solve, carriers: []int, reach: []u8, loan_held := -1) -> Prov_Element_Slots {
	found: Prov_Element_Slots
	for slot in carriers {
		row := reach_row(state, reach, slot)
		if loan_held >= 0 && !bit_get(row, loan_held) {
			continue
		}
		held := false
		for loan, index in state.graph.place_loans {
			if !loan.borrows || !bit_get(row, place_bit(state, index)) {
				continue
			}
			if len(loan.in_element.slots) == 0 || len(found.slots) > 0 && raw_data(found.slots) != raw_data(loan.in_element.slots) {
				return {}
			}
			found = loan.in_element
			held = true
		}
		if !held {
			return {}
		}
	}
	return found
}

// A place below what a loan lends: `below` the place `path`.
@(private)
Carried_Place :: struct {
	path, below: []Proj_Step,
}

// A slot a store reaches only at a place of `Prov_Solve.carried`, through `loan`, which
// the carrier `carrier` holds.
@(private)
Carried_Landing :: struct {
	loan:    int,
	carrier: int,
	at:      Carried_Place,
}

// The steps of a load's or a store's `path` below what its carriers point at.
@(private = "file")
event_path_below :: proc(event: Prov_Event) -> []Proj_Step {
	return event.path[len(event.place_path):]
}

// The places a load or a store reaches in what its carriers name, as the walk took them
// to point. A store with no path lands anywhere there.
@(private = "file")
walked_places :: proc(event: Prov_Event, whole: ^[1][]Proj_Step) -> [][]Proj_Step {
	if event.load_places != nil {
		return event.load_places
	}
	whole[0] = event.path
	return whole[:]
}

// design.md "Places and overlap": gathers in `state.carried` the places, besides those
// `walked`, that the borrows the carriers of a load or a store may hold here are of. The
// walk knows where a carrier points from the definitions it has met, which say nothing of
// one read back out of storage, as `hp^.q` is after `h.q = &mut r^.b`, of one stored through
// a pointer, nor of a definition over a loop's back edge. What a value's row says of where
// it points does in each case (`Row_Bits.at`).
@(private = "file")
gather_carried_places :: proc(state: ^Prov_Solve, event: Prov_Event, walked: [][]Proj_Step, reach: []u8) {
	clear(&state.carried)
	for place in walked {
		if len(place) == 0 {
			return
		}
	}
	below := event_path_below(event)
	for slot in event.into {
		add_places_pointed_at(state, reach_row(state, reach, slot), walked, below)
	}
}

// Adds to `state.carried` the places `below` where the value of `row` may point.
@(private)
add_places_pointed_at :: proc(state: ^Prov_Solve, row: []u8, walked: [][]Proj_Step, below: []Proj_Step) {
	if state.bits.whole == 0 {
		return
	}
	if bit_get(row, state.bits.whole) {
		add_carried_place(state, walked, {nil, below})
	}
	pointed := pointed_at(state, row)
	for index in next_pointing(state, &pointed) {
		pointing := state.graph.pointings[index]
		for path in pointing.paths {
			add_carried_place(state, walked, {path, pointing.merged ? nil : below})
		}
	}
}

// The `Prov_Pointing`s the value of `row` may point at.
@(private)
pointed_at :: proc(state: ^Prov_Solve, row: []u8) -> Set_Bits {
	return {row = row, at = state.bits.at, count = state.bits.whole}
}

@(private)
next_pointing :: proc(state: ^Prov_Solve, pointed: ^Set_Bits) -> (index: int, ok: bool) {
	index, ok = next_set_bit(pointed)
	return index - state.bits.at, ok
}

// A borrow taken through carriers whose values `row` joins: adds the places it points at
// that the walk did not know, and notes what it came through to each. Through a borrow the
// carrier already came through, as `cur = &mut cur^.next` in a loop, only a place outside
// all it points at counts, since each round is a step further below the last.
@(private = "file")
settle_pointing :: proc(state: ^Prov_Solve, index: int, row: []u8) {
	graph := state.graph
	pointing := &graph.pointings[index]
	if pointing.loans == nil {
		pointing.loans = make([]u8, (state.loans + 7) / 8, graph.alloc)
		pointing.seen = make([]u8, len(row), graph.alloc)
	} else if slice.equal(pointing.seen, row) && !pointed_at_changed(state, pointing, row) {
		return
	}
	copy(pointing.seen, row)
	pointing.seen_at = state.pointings_changed
	carried := set_bits(row, state.loans)
	for loan in next_set_bit(&carried) { bit_mark(pointing.loans, loan) }
	// The place loans every value of the row came through.
	mem.zero_slice(state.came_through)
	places := Set_Bits{row = row, at = state.bits.place, count = state.bits.division}
	for bit in next_set_bit(&places) {
		loan := bit - state.bits.place
		if came_through(state, row, loan) { bit_mark(state.came_through, loan) }
	}
	repeats := pointing.merged || bit_get(row, state.bits.at + index)
	if bit_get(row, state.bits.whole) {
		settle_pointed_path(state, pointing, repeats, nil, false, -1, nil)
	}
	pointed := pointed_at(state, row)
	for at in next_pointing(state, &pointed) {
		from := graph.pointings[at]
		for path, position in from.paths {
			through := from.through[position] if position < len(from.through) else nil
			settle_pointed_path(state, pointing, repeats, path, from.merged, from.place_loan, through)
		}
	}
}

@(private = "file")
note_pointing_changed :: proc(state: ^Prov_Solve, pointing: ^Prov_Pointing) {
	state.pointings_changed += 1
	pointing.changed_at = state.pointings_changed
}

// Whether `pointing`, or one that `row` may point at, changed since `pointing` last settled.
@(private = "file")
pointed_at_changed :: proc(state: ^Prov_Solve, pointing: ^Prov_Pointing, row: []u8) -> bool {
	changed := pointing.changed_at > pointing.seen_at
	pointed := pointed_at(state, row)
	for at in next_pointing(state, &pointed) {
		changed ||= state.graph.pointings[at].changed_at > pointing.seen_at
	}
	return changed
}

// One place the carriers of `pointing` may point at, `path`, taken whole when `merged`:
// they came there through what every value of their row did, `through`, and the place loan
// `own`, if any.
@(private = "file")
settle_pointed_path :: proc(
	state: ^Prov_Solve, pointing: ^Prov_Pointing, repeats: bool, path: []Proj_Step, merged: bool, own: int, through: []u8,
) {
	graph := state.graph
	for below in pointing.below {
		at := Carried_Place{path, merged ? nil : below}
		known := narrow_through(state, pointing, at, repeats, own, through)
		if !known {
			prov_add_pointed_path(graph, pointing, prov_concat_path(graph, at.path, at.below))
			state.pointings_grew = true
			note_pointing_changed(state, pointing)
			narrow_through(state, pointing, at, repeats, own, through)
		}
	}
}

// Leaves the paths of `pointing` that `at` is in what a borrow there came through as well.
// Whether one of them stands for `at`: the same place, or any it is in when `repeats`.
@(private = "file")
narrow_through :: proc(state: ^Prov_Solve, pointing: ^Prov_Pointing, at: Carried_Place, repeats: bool, own: int, through: []u8) -> (known: bool) {
	graph := state.graph
	for len(pointing.through) < len(pointing.paths) {
		all := make([]u8, (len(graph.place_loans) + 7) / 8, graph.alloc)
		slice.fill(all, 0xff)
		append(&pointing.through, all)
	}
	for path, position in pointing.paths {
		if !joined_has_prefix(at.path, at.below, path) {
			continue
		}
		known ||= repeats || len(path) == len(at.path) + len(at.below)
		for &byte, index in pointing.through[position] {
			kept := state.came_through[index]
			if through != nil { kept |= through[index] }
			if own >= 0 && own >> 3 == index { kept |= 1 << u8(own & 7) }
			if byte &~ kept != 0 {
				byte &= kept
				note_pointing_changed(state, pointing)
			}
		}
	}
	return
}

@(private = "file")
add_carried_place :: proc(state: ^Prov_Solve, walked: [][]Proj_Step, at: Carried_Place) {
	if place_is_walked(walked, at) {
		return
	}
	for known in state.carried {
		if prov_same_path(known.path, at.path) && len(known.below) == len(at.below) { return }
	}
	append(&state.carried, at)
}

@(private = "file")
place_is_walked :: proc(walked: [][]Proj_Step, at: Carried_Place) -> bool {
	for place in walked {
		if len(place) == len(at.path) + len(at.below) && prov_same_path(place[:len(at.path)], at.path) &&
		   prov_same_path(place[len(at.path):], at.below) {
			return true
		}
	}
	return false
}

// The slots `walked` misses at the places of `state.carried` in what `loan_index` lends,
// left in `state.carried_slots`, and the last such place.
@(private = "file")
find_carried_slots :: proc(state: ^Prov_Solve, walked: [][]Proj_Step, loan_index: int) -> (found: Carried_Place) {
	graph := state.graph
	loan := graph.loans[loan_index]
	clear(&state.carried_slots)
	for at in state.carried {
		before := len(state.carried_slots)
		within :: proc(state: ^Prov_Solve, walked: [][]Proj_Step, slot: int, path: []Proj_Step, at: Carried_Place) {
			if !paths_overlap_joined(path, at.path, at.below) {
				return
			}
			for place in walked {
				if paths_overlap(path, place) { return }
			}
			append_unique(&state.carried_slots, slot)
		}
		for slot in loan_own_slots(graph, loan, graph.roots[int(loan.root)]) {
			path := graph.prov_slots[slot].path
			if paths_overlap(path, loan.path) {
				within(state, walked, slot, path[min(len(path), len(loan.path)):], at)
			}
		}
		for slot in graph.caller_slots[Loan_Id(loan_index)][:] {
			within(state, walked, slot, graph.prov_slots[slot].path, at)
		}
		if len(state.carried_slots) > before { found = at }
	}
	return
}

// A store as it lands here: in the one element its carriers may all name, and with the
// landings the walk missed in `state.landings` (`gather_carried_places`), which leave it
// more than one place.
@(private)
publish_settled :: proc(state: ^Prov_Solve, event: Prov_Event, reach: []u8) -> Prov_Event {
	settled := event
	if event.through_element && event.store == nil {
		if element := carriers_element(state, event.into, reach); len(element.slots) > 0 {
			settled.store = element
		}
	}
	clear(&state.landings)
	whole: [1][]Proj_Step
	walked := walked_places(event, &whole)
	if len(event.path) == 0 {
		return settled
	}
	gather_carried_places(state, event, walked, reach)
	for slot in event.into {
		loans := set_bits(reach_row(state, reach, slot), state.loans)
		for index in next_set_bit(&loans) {
			if at := find_carried_slots(state, walked, index); len(state.carried_slots) > 0 {
				append(&state.landings, Carried_Landing{index, slot, at})
			}
		}
	}
	settled.one_place &&= len(state.landings) == 0
	return settled
}

// The one loan a store's carriers name (`Prov_Event.one_place`, as settled by
// `publish_settled`), or -1 when it may land in more than one storage
// (design.md "Values that contain borrows"). A pointer holding no loan on some path
// is unchecked, whose use is the program's responsibility (design.md "What is not
// checked").
@(private = "file")
publish_one_loan :: proc(state: ^Prov_Solve, settled: Prov_Event, reach: []u8, ended: []bool) -> int {
	if !settled.one_place {
		return -1
	}
	one := -1
	for slot in settled.into {
		loans := set_bits(reach_row(state, reach, slot), state.loans)
		for index in next_set_bit(&loans) {
			if ended[index] || index == one {
				continue
			}
			if one >= 0 {
				return -1
			}
			one = index
		}
	}
	return one
}

// The loans an event ends, or those a loop head re-establishes, in
// `state.released_indices`. Most events name none: a read invalidates nothing.
@(private = "file")
event_loans :: proc(state: ^Prov_Solve, event: Prov_Event, reach: []u8) -> []int {
	graph := state.graph
	clear(&state.released_indices)
	#partial switch event.kind {
	case .Live:
		if !event.revives {
			break
		}
		// Several sources may hold one loan; `state.released` is all false between
		// events.
		for source in event.sources {
			loans := set_bits(reach_row(state, reach, source), state.loans)
			for index in next_set_bit(&loans) {
				if !state.released[index] {
					state.released[index] = true
					append(&state.released_indices, index)
				}
			}
		}
		for index in state.released_indices {
			state.released[index] = false
		}
	case .Access:
		if event.access != .Invalidate {
			break
		}
		for index in root_loans(state, event.root) {
			if access_reaches(graph, graph.loans[index], event) {
				append(&state.released_indices, index)
			}
		}
	case .Root_End:
		append(&state.released_indices, ..root_loans(state, event.root))
	case .Reset:
		// A loan has one root, so no loan is named twice.
		for root, at in graph.roots {
			if reset_ends_root(root, event) {
				append(&state.released_indices, ..root_loans(state, Root_Id(at)))
			}
		}
	}
	return state.released_indices[:]
}

// Marks the loans an event ends as released in every slot that may hold them,
// and clears the mark where a loop head re-establishes them. Rows change only
// at those loans; this beat looping loans outside slots on bench/dense.loke. An
// event may end a root's hundreds of loans, of which a slot holds few, so what
// it holds of them is found a byte of its row at a time.
@(private = "file")
mark_released :: proc(state: ^Prov_Solve, loans: []int, revived: bool, reach: []u8) {
	if len(loans) == 0 {
		return
	}
	first, last := loans[0], loans[0]
	mem.zero_slice(state.root_mask)
	for index in loans {
		bit_mark(state.root_mask, index)
		first, last = min(first, index), max(last, index)
	}
	first /= 8
	ended := state.root_mask[first:last / 8 + 1]
	for handle, slot in state.reach_handles {
		if handle == 0 {
			continue // an empty row, as most are where a block's own temporaries end
		}
		row := reach_row(state, reach, slot)
		if revived {
			for index in loans {
				stale := state.loans + index
				if bit_get(row, stale) { bit_clear(reach_row_written(state, reach, slot), stale) }
			}
			continue
		}
		for byte, at in row[first:][:len(ended)] {
			held := byte & ended[at]
			for held != 0 {
				stale := state.loans + (first + at) * 8 + int(intrinsics.count_trailing_zeros(held))
				held &= held - 1
				if !bit_get(row, stale) { bit_mark(reach_row_written(state, reach, slot), stale) }
			}
		}
	}
}

// The loans of `root`, by index in `graph.loans`.
@(private)
root_loans :: proc(state: ^Prov_Solve, root: Root_Id) -> []int {
	if root == NO_ROOT || int(root) >= len(state.loans_of_root) {
		return nil
	}
	return state.loans_of_root[int(root)][:]
}

// A load reads the slots at the pointee path through the addressing loans and
// copies their dependencies. Storage with no local content keeps the loan. A
// deep load goes on through what it read until nothing new turns up.
@(private)
load_pointee_content :: proc(state: ^Prov_Solve, event: Prov_Event, reach: []u8, reads: ^[dynamic]int = nil) {
	land_load(state, event, reach, read_pointee_content(state, event, reach, reads))
}

// What a load reads, left in `state.merged` without landing in its slot, and the
// precision that loses.
@(private)
read_pointee_content :: proc(state: ^Prov_Solve, event: Prov_Event, reach: []u8, reads: ^[dynamic]int = nil) -> Precision_Loss {
	graph := state.graph
	state.carried_read = false
	if event.load == .Writable {
		return read_writable_content(state, event, reach, reads)
	}
	mem.zero_slice(state.merged)
	mem.zero_slice(state.load_followed)
	loss := graph.prov_slots[event.slot].precision | path_precision(event.path)
	named := event.load_element
	if event.through_element {
		named = carriers_element(state, event.into, reach)
	}
	whole: [1][]Proj_Step
	places := walked_places(event, &whole)
	gather_carried_places(state, event, places, reach)
	for carrier in event.into {
		loans := set_bits(reach_row(state, reach, carrier), state.loans)
		for index in next_set_bit(&loans) {
			elements := named.slots if Loan_Id(index) == named.loan else nil
			// Out of a local view, the one element the load names, where it is
			// known among those the loan lends (`view_element_loan`).
			lent: []Proj_Step
			if narrowed, known := view_element_loan(graph, event.element, index); known {
				lent = narrowed.path
			}
			find_carried_slots(state, places, index)
			for slot in state.carried_slots {
				read_slot(state, slot, reach, &loss, reads)
			}
			elsewhere := len(state.carried_slots) > 0
			state.carried_read ||= elsewhere
			for place in places {
				if !load_through_loan(state, index, place, reach, &loss, reads, elements, lent, elsewhere) {
					loss |= state.precision[carrier]
				}
			}
		}
	}
	if event.load == .Deep || event.load == .At_Once {
		expanded := state.load_expanded
		mem.zero_slice(expanded)
		for grew := true; grew; {
			grew = false
			loans := set_bits(state.load_followed, state.loans)
			for index in next_set_bit(&loans) {
				if !expanded[index] {
					expanded[index] = true
					grew = true
					load_through_loan(state, index, nil, reach, &loss, reads)
				}
			}
		}
	}
	return loss
}

// Makes a load's slot hold what it read, `state.merged`, and carry the place bits of
// what it was read through. It came through a place loan where what was stored did, or
// each carrier did.
@(private)
land_load :: proc(state: ^Prov_Solve, event: Prov_Event, reach: []u8, loss: Precision_Loss) {
	if state.bits.whole > 0 {
		mem.zero_slice(state.origin)
		for carrier in event.into {
			bytes_or(state.origin, reach_row(state, reach, carrier))
		}
		for mask, at in state.bits.apart_mask {
			state.merged[at] &= ~mask | state.origin[at]
		}
	}
	carry_place_bits(state, event, reach)
	copy(reach_row_written(state, reach, event.slot), state.merged)
	state.precision[event.slot] = loss
}

// What is loaded through a carrier holding a place loan's bit is read out
// through that loan, so it carries the bit on (`place_loan_use`), and an
// access through it is the loan's own: `&mut left^` for a `&mut left`
// binding, or what a call given it reaches. A read-only view read out is a copy of the
// one stored there, and keeps no place lent (design.md "Weakening and reborrows").
@(private = "file")
carry_place_bits :: proc(state: ^Prov_Solve, event: Prov_Event, reach: []u8) {
	copies := prov_slot_is_loaded_read_only(state.graph, event.slot)
	for carrier in event.into {
		row := reach_row(state, reach, carrier)
		for index in 0 ..< len(state.graph.place_loans) {
			if bit := place_bit(state, index); bit_get(row, bit) {
				bit_mark(state.merged, bit)
				if !copies && bit_get(row, lent_bit(state, index)) {
					bit_mark(state.merged, lent_bit(state, index))
				}
			}
		}
	}
}

// A `writable` load: the loans of every mutable carrier reached from
// `event.into`, going on through those and through read-only carriers whose
// pointee reaches a destination (`prov_load_writable`). What `into` names is
// only read through, as `prov_mutable_reach` already kept the mutable ones.
@(private)
read_writable_content :: proc(state: ^Prov_Solve, event: Prov_Event, reach: []u8, reads: ^[dynamic]int) -> Precision_Loss {
	graph := state.graph
	mem.zero_slice(state.merged)
	loss := graph.prov_slots[event.slot].precision
	pending := state.load_pending
	mem.zero_slice(pending)
	for carrier in event.into {
		bytes_or(pending, reach_row(state, reach, carrier))
	}
	expanded := state.load_expanded
	mem.zero_slice(expanded)
	for grew := true; grew; {
		grew = false
		loans := set_bits(pending, state.loans)
		for index in next_set_bit(&loans) {
			if !expanded[index] {
				expanded[index] = true
				grew = true
				load_writable_through(state, index, reach, &loss, reads, pending)
			}
		}
	}
	return loss
}

// Whether a carrier of `source` may have been stored where one of `destination`
// is: it is the same carrier, perhaps weakened, or `destination` erases what it
// holds. An unshaped slot stands for every carrier below it.
@(private)
carrier_may_land_in :: proc(c: ^Compiler, destination, source: Type_Id) -> bool {
	if destination == source || destination == INVALID_TYPE || source == INVALID_TYPE {
		return true
	}
	into, from := underlying_info(c, destination), underlying_info(c, source)
	if into == nil || from == nil {
		return true
	}
	#partial switch into.kind {
	case .Pointer, .Slice, .String_View, .CString_View:
		return into.kind == from.kind && into.element == from.element
	}
	return true
}

// The carrier type a slot holds, or INVALID_TYPE for one standing for every
// carrier below its path, and for a temporary that holds what it was read from.
@(private)
slot_carrier_type :: proc(graph: ^Flow_Graph, index: int) -> Type_Id {
	slot := graph.prov_slots[index]
	if slot.content_truncated || slot.content_type != INVALID_TYPE {
		return slot.content_type
	}
	if bare, exists := graph.slot_by_symbol[slot.symbol]; exists && bare == index {
		return symbol_of(graph.k.c, slot.symbol).type
	}
	return INVALID_TYPE
}

// design.md "Values that contain borrows": a call moves carriers among the
// storage its argument's mutable carriers lead to, so each there of a type the
// call moves may now hold what any there of the type it came from held.
@(private)
rearrange_carriers :: proc(state: ^Prov_Solve, event: Prov_Event, reach: []u8) {
	clear(&state.rearranged)
	land_load(state, event, reach, read_writable_content(state, event, reach, &state.rearranged))
	reads := state.rearranged
	join :: proc(state: ^Prov_Solve, event: Prov_Event, reach: []u8, reads: []int, moved: Moved_Carrier, every: bool) {
		graph := state.graph
		mem.zero_slice(state.merged)
		loss: Precision_Loss
		for part, at in ([2][]int{reads, event.into}) {
			for index in part {
				if at == 1 && !names_own_carrier(graph, index) {
					continue
				}
				if every || carrier_may_land_in(graph.k.c, moved.from, slot_carrier_type(graph, index)) {
					bytes_or(state.merged, reach_row(state, reach, index))
					loss |= state.precision[index]
				}
			}
		}
		for part, at in ([2][]int{reads, event.into}) {
			for index in part {
				if at == 1 && !(names_own_carrier(graph, index) && slot_is_shared_by_value(graph, index)) {
					continue
				}
				if every || slot_carrier_type(graph, index) == moved.into || slot_carrier_type(graph, index) == INVALID_TYPE {
					bytes_or(reach_row_written(state, reach, index), state.merged)
					state.precision[index] |= loss
				}
			}
		}
	}
	if event.rearranged.any {
		join(state, event, reach, reads[:], {}, true)
		return
	}
	for moved in event.rearranged.types {
		join(state, event, reach, reads[:], moved, false)
	}
}

// Whether `slot`, of a call's argument, is a carrier in a record passed by value, which
// is storage of the call's own: the call may move what it holds, and write through it,
// but what it stores there its caller sees only where the two share it
// (`slot_is_shared_by_value`).
@(private)
names_own_carrier :: proc(graph: ^Flow_Graph, slot: int) -> bool {
	return len(graph.prov_slots[slot].path) > 0
}

// Whether `slot` is held in a parameter's own binding, which nothing in its body
// writes.
@(private)
slot_is_read_only_binding :: proc(graph: ^Flow_Graph, slot: int) -> bool {
	sym := symbol_of(graph.k.c, graph.prov_slots[slot].symbol)
	return sym != nil && sym.kind == .Parameter && sym.immutable && !slot_is_shared_by_value(graph, slot)
}

// design.md "Retaining a borrow": whether `slot` is an atomic's or a lock's in storage
// its value owns, which a copy of the value passed to a call shares.
@(private)
slot_is_shared_by_value :: proc(graph: ^Flow_Graph, slot: int) -> bool {
	entry := graph.prov_slots[slot]
	return value_shares_synchronized_at(graph.k.c, entry.content_shape, entry.path)
}

// The loans of storage a `Rearrange` may store in through a carrier its argument held
// (`Carrier_Move.through_held`), and the precision finding them loses. The slots it
// may move from are left in `state.rearranged`.
@(private)
held_destinations :: proc(state: ^Prov_Solve, event: Prov_Event) -> ([]int, Precision_Loss) {
	graph := state.graph
	clear(&state.rearranged)
	loss := read_writable_content(state, event, state.reach, &state.rearranged)
	for slot in event.into {
		if names_own_carrier(graph, slot) {
			append_unique(&state.rearranged, slot)
			bytes_or(state.merged, reach_row(state, state.reach, slot))
		}
	}
	out := make([dynamic]int, context.temp_allocator)
	loans := set_bits(state.merged, state.loans)
	for index in next_set_bit(&loans) {
		if !state.ended[index] && loan_may_be_stored_in(state.k.c, graph, index) {
			append(&out, index)
		}
	}
	return out[:], loss
}

// Whether the storage `loan` names may hold a carrier of `type`: one its declared
// type shows, or any where that does not say what the loan names.
@(private)
loan_may_hold :: proc(c: ^Compiler, loan: Prov_Loan, root: Prov_Root, type: Type_Id) -> bool {
	sym := symbol_of(c, root.symbol)
	if sym == nil || type == INVALID_TYPE {
		return true
	}
	if loan.content {
		for path in loan.holds {
			if path.truncated || carrier_may_land_in(c, path.type, type) {
				return true
			}
		}
		return !loan.typed
	}
	holder := sym.type
	if info := underlying_info(c, holder); root.kind == .Param && info != nil && type_is_carrier(c, holder) {
		holder = info.element
	}
	types, any := carried_types(c, holder, context.temp_allocator)
	return any || slice.contains(types, type)
}

// Whether a value holding carriers of `types`, or with `any` others too, may be stored in
// the storage a content `loan` names.
@(private)
content_loan_may_take :: proc(c: ^Compiler, graph: ^Flow_Graph, loan: Prov_Loan, types: []Type_Id, any: bool) -> bool {
	if !loan.content || any {
		return true
	}
	for type in types {
		if loan_may_hold(c, loan, graph.roots[int(loan.root)], type) { return true }
	}
	return false
}

// Whether a borrow may be stored in what a loan names through the loan: it is mutable, or
// an atomic or a lock there stores one through a read-only carrier (design.md "Retaining
// a borrow").
@(private)
loan_may_be_stored_in :: proc(c: ^Compiler, graph: ^Flow_Graph, index: int) -> bool {
	loan := graph.loans[index]
	if loan.mutable {
		return true
	}
	sym := symbol_of(c, graph.roots[int(loan.root)].symbol)
	return sym != nil && !loan.content && synchronized_field_within(c, prov_type_at(c, sym.type, loan.path), borrowing = true) != nil
}

// The carriers in the storage one loan names, as `load_through_loan` finds
// them: a mutable one's loans join `state.merged`, and those of any carrier a
// write may go on through become `pending`. Storage with no local content
// stands for what it holds, unless its type holds nothing a write could reach.
@(private = "file")
load_writable_through :: proc(
	state: ^Prov_Solve,
	loan_index: int,
	reach: []u8,
	loss: ^Precision_Loss,
	reads: ^[dynamic]int,
	pending: []u8,
) {
	graph := state.graph
	c := graph.k.c
	loan := graph.loans[loan_index]
	root := graph.roots[int(loan.root)]
	sym := symbol_of(c, root.symbol)
	found := false
	for index in loan_own_slots(graph, loan, root) {
		slot := graph.prov_slots[index]
		if !paths_overlap(slot.path, loan.path) {
			continue
		}
		found = true
		loss^ |= state.precision[index]
		note_read(reads, index)
		// A truncated or unshaped slot stands for every carrier below it.
		destination, follow := true, true
		type := slot_carrier_type(graph, index)
		if type != INVALID_TYPE && !slot.content_truncated {
			info := underlying_info(c, type)
			pointee := info != nil ? info.element : INVALID_TYPE
			destination = carrier_is_mutable(c, type) && type_carries_borrow(c, pointee).any || carrier_names_synchronized(c, type)
			// design.md "Variadic parameters": a pack also carries its operands'
			// loans, so a mutable operand's are destinations as well.
			if info != nil && info.kind == .Slice {
				element := underlying_info(c, pointee)
				destination ||= carrier_is_mutable(c, pointee) && element != nil && type_carries_borrow(c, element.element).any
			}
			follow = destination || prov_type_reaches_destination(c, pointee)
		}
		row := reach_row(state, reach, index)
		if destination {
			bytes_or(state.merged, row)
		}
		if follow {
			bytes_or(pending, row)
		}
	}
	if found || sym != nil && root.kind != .Param && !type_carries_borrow(c, sym.type).any {
		return
	}
	loss^ |= path_precision(loan.path)
	if !read_caller_slots(state, loan_index, nil, reach, loss, reads) {
		mark_direct_loan(state, deeper_content_loan(root, loan, loan_index))
		return
	}
	// A carrier stored there from elsewhere is followed as one in a local's
	// storage is; what the parameter reached already stands for every depth.
	for slot in state.graph.caller_slots[Loan_Id(loan_index)] {
		loans := set_bits(reach_row(state, reach, slot), state.loans)
		for held in next_set_bit(&loans) {
			if graph.loans[held].root != loan.root {
				bit_mark(pending, held)
			}
		}
	}
}

// The `content` loan standing for what one more load through a parameter's
// loan reads, the last standing for every depth from its own on. A pointee
// loan's keeps the path its first load went along.
@(private)
deeper_content_loan :: proc(root: Prov_Root, loan: Prov_Loan, loan_index: int) -> int {
	count := len(root.content_loans)
	if count == 0 {
		return loan_index
	}
	next := min(loan.depth, count - 1)
	if loan.pointee > 0 {
		return int(root.pointee_loans[loan.pointee - 1][next])
	}
	return int(root.content_loans[next])
}

// Joins into `state.merged` what the storage one loan names holds at `path`;
// false when that storage has no local content, and the loan stands for it. A
// parameter's caller storage is never local: its `content_loans` stand for it,
// and `elements`, when given, for the one element of it the load names. With
// `elsewhere`, the load read that storage at another place, so it has content.
@(private = "file")
load_through_loan :: proc(
	state: ^Prov_Solve,
	loan_index: int,
	path: []Proj_Step,
	reach: []u8,
	loss: ^Precision_Loss,
	reads: ^[dynamic]int,
	elements: []int = nil,
	lent: []Proj_Step = nil,
	elsewhere := false,
) -> bool {
	graph := state.graph
	loan := graph.loans[loan_index]
	root := graph.roots[int(loan.root)]
	found := false
	// Given `lent`, the part of what the loan lends the load names, as one
	// element of a local view (`view_element_loan`), only slots there.
	within := lent if lent != nil else loan.path
	for index in loan_own_slots(graph, loan, root) {
		slot := graph.prov_slots[index]
		if !paths_overlap(slot.path, within) {
			continue
		}
		suffix := slot.path[min(len(within), len(slot.path)):]
		if !paths_overlap(suffix, path) {
			continue
		}
		found = true
		read_slot(state, index, reach, loss, reads)
	}
	if found {
		return true
	}
	loss^ |= path_precision(loan.path)
	if !read_caller_slots(state, loan_index, path, reach, loss, reads, elements) && !elsewhere &&
	   !(!loan.content && load_pointee_paths(state, root, path)) {
		deeper := deeper_content_loan(root, loan, loan_index)
		mark_direct_loan(state, deeper)
		bit_mark(state.load_followed, deeper)
	}
	return false
}

// Joins what `slot` holds into `state.merged`.
@(private = "file")
read_slot :: proc(state: ^Prov_Solve, slot: int, reach: []u8, loss: ^Precision_Loss, reads: ^[dynamic]int) {
	loss^ |= state.precision[slot]
	row := reach_row(state, reach, slot)
	bytes_or(state.merged, row)
	// What points at storage that holds no carrier leads no further.
	pointee := prov_pointee_type(state.graph.k.c, slot_carrier_type(state.graph, slot))
	if pointee == INVALID_TYPE || type_carries_borrow(state.graph.k.c, pointee).any {
		bytes_or(state.load_followed, row)
	}
	note_read(reads, slot)
}

@(private = "file")
note_read :: proc(reads: ^[dynamic]int, slot: int) {
	if reads != nil {
		append_unique(reads, slot)
	}
}

// A load through a parameter's loan reads the slots standing for the caller
// storage it names, along `path`, as one through a local's loan reads its
// content: what was stored there, or what the storage held when the call
// began. Given `elements`, the slots of the one element of a view parameter
// the load names, it reads those instead (`prov_view_element`). False when
// no slot lies along `path`.
@(private = "file")
read_caller_slots :: proc(
	state: ^Prov_Solve,
	loan_index: int,
	path: []Proj_Step,
	reach: []u8,
	loss: ^Precision_Loss,
	reads: ^[dynamic]int,
	elements: []int = nil,
) -> bool {
	// A loan with no caller slots has no entry.
	listed, found := state.graph.caller_slots[Loan_Id(loan_index)]
	if !found {
		return false
	}
	slots := elements if len(elements) > 0 else listed[:]
	read := false
	for slot in slots {
		if !paths_overlap(state.graph.prov_slots[slot].path, path) {
			continue
		}
		read = true
		read_slot(state, slot, reach, loss, reads)
	}
	return read
}

// A load along `path` through a carrier parameter's own loan reads only the
// pointee paths it overlaps. False when it names none of them, as a load of
// the whole pointee or of storage beside its carriers does.
@(private = "file")
load_pointee_paths :: proc(state: ^Prov_Solve, root: Prov_Root, path: []Proj_Step) -> bool {
	if len(path) == 0 || len(root.pointee_loans) == 0 {
		return false
	}
	graph := state.graph
	// A record parameter holds what its paths name in slots of its own.
	shape := carrier_pointee_shape(graph.k.c, root_lender(graph, root).type)
	if len(shape) == 0 {
		return false
	}
	marked := false
	for loans, position in root.pointee_loans {
		if paths_overlap(shape[position].steps, path) {
			mark_direct_loan(state, int(loans[0]))
			marked = true
		}
	}
	return marked
}

// Records which slots each indirect read uses before the backward pass, so a
// mutation before `p^.view` conflicts with the borrow held in the pointee.
@(private = "file")
resolve_content_reads :: proc(state: ^Prov_Solve) {
	// By the slot a load reads into, the mutable carriers it read (`Prov_Event.reached`).
	mutable_reads := make(map[int][]int, 0, state.graph.alloc)
	content_loans := make([dynamic]int, 0, 2, state.graph.alloc)
	for loan, index in state.graph.loans {
		if len(loan_own_slots(state.graph, loan, state.graph.roots[int(loan.root)])) > 0 {
			append(&content_loans, index)
		}
	}
	if len(content_loans) == 0 && !state.graph.has_content_load && !state.graph.has_replacing_store { return }
	for block in state.graph.blocks {
		if !solve_enter_block(state, block) {
			continue
		}
		for &event in block.prov {
			if event.kind == .Load {
				reads := make([dynamic]int, 0, 4, state.graph.alloc)
				load_pointee_content(state, event, state.reach, &reads)
				if event.load == .At_Once {
					// A record or array passed by value is no carrier to read through.
					for slot in event.into {
						if prov_slot_is_stored(state.graph.prov_slots[slot]) {
							note_read(&reads, slot)
						}
					}
				}
				event.several_places = state.carried_read
				event.sources = reads[:]
				// Where it read no other, the slot itself names their places as well, and tells
				// a parameter's apart better.
				if mutable := mutable_carriers(state.graph, reads[:]); len(mutable) < len(reads) {
					mutable_reads[event.slot] = mutable
				}
				event.reads_parameter = reads_only_parameters(state, event.into)
				prov_reborrow_loaded(state.graph, event)
			} else {
				if event.kind == .Publish {
					event.replaces = publish_replaced_slots(state, event, state.reach, state.ended)
					event.several_places = len(state.landings) > 0
				}
				if mutable, narrowed := mutable_reads[event.reached - 1]; narrowed {
					event.into = mutable
				}
				if event.kind == .Live {
					event.keeps_live = with_held_content(state, event.hands_on ? event.sources : event.keeps_live, content_loans[:])
				}
				run_prov_event(state, event, state.reach, state.ended)
			}
		}
	}
}

// Those of `slots` that hold a mutable carrier.
@(private = "file")
mutable_carriers :: proc(graph: ^Flow_Graph, slots: []int) -> []int {
	out := make([dynamic]int, 0, len(slots), graph.alloc)
	for slot in slots {
		if graph.prov_slots[slot].caller_mutable || prov_slot_is_mutable_carrier(graph, slot) || prov_slot_is_loaded_mutable(graph, slot) {
			append(&out, slot)
		}
	}
	return out[:]
}

// Whether `carriers` hold loans, each of storage a parameter reaches (`Positions`).
@(private = "file")
reads_only_parameters :: proc(state: ^Prov_Solve, carriers: []int) -> bool {
	graph := state.graph
	some := false
	it := slots_loans(state, carriers)
	for _, index in next_live_loan(&it) {
		loan := graph.loans[index]
		root := graph.roots[int(loan.root)]
		if root.kind != .Param || len(loan_own_slots(graph, loan, root)) > 0 {
			return false
		}
		some = true
	}
	return some
}

// design.md "Values that contain borrows": what the storage a use's sources lend
// holds now, and so on through any carrier held there. Whatever a carrier is handed
// to may read what it reaches, so what that storage borrows stays live for the
// call.
@(private)
with_held_content :: proc(state: ^Prov_Solve, sources, content_loans: []int) -> []int {
	if len(content_loans) == 0 {
		return nil
	}
	graph := state.graph
	out := make([dynamic]int, 0, len(sources) + 2, graph.alloc)
	append(&out, ..sources)
	for at := 0; at < len(out); at += 1 {
		row := reach_row(state, state.reach, out[at])
		for index in content_loans {
			if !bit_get(row, index) {
				continue
			}
			loan := graph.loans[index]
			for slot in loan_own_slots(graph, loan, graph.roots[int(loan.root)]) {
				if paths_overlap(graph.prov_slots[slot].path, loan.path) && !slice.contains(out[:], slot) {
					append(&out, slot)
				}
			}
		}
	}
	return out[len(sources):]
}

// `view_element_loan`'s loan, narrowed or not; a store needs no `known`.
@(private)
publish_view_loan :: proc(graph: ^Flow_Graph, event: Prov_Event, one: int) -> Prov_Loan {
	loan, _ := view_element_loan(graph, event.element, one)
	return loan
}

// design.md "Places and overlap": whether the elements `a` and `b` name are
// different elements of what the slots `a_slot` and `b_slot` view, relative
// to every loan both hold (`view_element_in`). A loan an access goes through
// that either element is not known in may name the same element.
@(private)
view_elements_apart :: proc(state: ^Prov_Solve, a: Prov_View_At, a_slot: int, b: Prov_View_At, b_slot: int) -> bool {
	if a.slot == 0 || b.slot == 0 {
		return false
	}
	first := reach_row(state, state.reach, a_slot)
	second := reach_row(state, state.reach, b_slot)
	shared := false
	loans := set_bits(first, state.loans)
	for index in next_set_bit(&loans) {
		if state.ended[index] || !bit_get(second, index) {
			continue
		}
		left, left_known := view_element_in(state.graph, a, index)
		right, right_known := view_element_in(state.graph, b, index)
		if !left_known || !right_known || left == right {
			return false
		}
		shared = true
	}
	return shared
}

// The slots a store through carriers replaces (`publish_into_loan`).
@(private = "file")
publish_replaced_slots :: proc(state: ^Prov_Solve, event: Prov_Event, reach: []u8, ended: []bool) -> []int {
	settled := publish_settled(state, event, reach)
	one := publish_one_loan(state, settled, reach, ended)
	if one < 0 {
		return nil
	}
	graph := state.graph
	out := make([dynamic]int, 0, 1, graph.alloc)
	// One element of a view parameter is one place (`prov_view_element`).
	slots, caller := graph.caller_slots[Loan_Id(one)]
	candidates: []int
	if element, is_element := settled.store.(Prov_Element_Slots); is_element && Loan_Id(one) == element.loan {
		candidates = element.slots
	} else if caller && graph.prov_slots[slots[0]].caller_one {
		candidates = slots[:]
	}
	if candidates != nil {
		for index in candidates {
			if caller_replaces(graph.k.c, graph.prov_slots[index], event.path, event.carried) {
				append(&out, index)
			}
		}
		return out[:]
	}
	loan := publish_view_loan(graph, event, one)
	for index in root_own_slots(graph, graph.roots[int(loan.root)]) {
		if publish_replaces(graph, index, loan, event.path, event.carried) {
			append(&out, index)
		}
	}
	return out[:]
}

// Backward: which slots have a later use, and where. A loan lives until the
// last use of every copy.
@(private = "file")
solve_loan_liveness :: proc(state: ^Prov_Solve) {
	graph := state.graph
	queue := block_queue_last_first(graph)
	// What the many blocks nothing follows leave with, as each unwind's last.
	none := block_table_uniform(Slot_Use.None, state.slots, graph.alloc)
	nowhere := block_table_uniform(NO_SPAN, state.slots, graph.alloc)
	for id in block_queue_pop(&queue) {
		block := graph.blocks[id]
		live_like, use_like := none, nowhere
		mem.zero_slice(state.live)
		slice.fill(state.uses, NO_SPAN)
		for successor in block.succs {
			target := graph.blocks[successor]
			if target.live_entry == nil {
				continue
			}
			if raw_data(live_like) == raw_data(none) { live_like, use_like = target.live_entry, target.use_entry }
			for page, at in target.live_entry {
				for value, offset in page {
					index := at * BLOCK_TABLE_PAGE + offset
					if value > state.live[index] {
						state.live[index] = value
						state.uses[index] = block_table_at(target.use_entry, index)
					}
				}
			}
		}
		block_table_take(&block.live_exit, state.live, live_like, graph.alloc)
		block_table_take(&block.use_exit, state.uses, use_like, graph.alloc)
		for index := len(block.prov) - 1; index >= 0; index -= 1 {
			run_live_event(block.prov[index], state.live, state.uses)
		}
		if block_table_equal(block.live_entry, state.live) {
			continue
		}
		block_table_take(&block.live_entry, state.live, block.live_exit, graph.alloc)
		block_table_take(&block.use_entry, state.uses, block.use_exit, graph.alloc)
		block_queue_wake_all(&queue, block.preds[:])
	}
}

// Joins `state.merged` into the slots holding what one loan's storage contains at
// the event's `path` below it. A carrier whose loans were merged may name storage
// the write never reaches, so what lands there carries the carrier's precision as
// well. When `one`, the store's carriers name only this loan, so a slot holding
// exactly that place is replaced instead (`publish_replaces`).
@(private)
publish_into_loan :: proc(state: ^Prov_Solve, reach: []u8, loan_index: int, event: Prov_Event, one: bool, carrier_loss: Precision_Loss) {
	graph := state.graph
	loan := publish_view_loan(graph, event, loan_index) if one else graph.loans[loan_index]
	stored := event.carried if one else INVALID_TYPE
	linked := event.carried if event.linked else INVALID_TYPE
	by_type := event.carried if event.lands_by_type else INVALID_TYPE
	_, retained := event.store.(Prov_Store_Retained)
	// A store whose copies no reborrow links to where it lands is still seen
	// by every later load through the parameter, which then reborrows what
	// it copied from.
	slots, caller := graph.caller_slots[Loan_Id(loan_index)]
	if caller && graph.prov_slots[slots[0]].caller_one {
		if publish_into_caller(state, reach, slots[:], loan, event.path, stored, carrier_loss, linked, by_type) || retained {
			return
		}
	} else if retained {
		// What a call leaves in a view may be in any element, each of which
		// these slots stand for, and which `prov_link_retained` links, unless
		// all it was given of that view is a pointer to one.
		if caller {
			landing := slots[:]
			if event.through_element {
				if at := carriers_element(state, event.into, reach, loan_index); len(at.slots) > 0 && Loan_Id(loan_index) == at.loan {
					landing = at.slots
				}
			}
			publish_into_caller(state, reach, landing, loan, event.path, INVALID_TYPE, carrier_loss, INVALID_TYPE, by_type)
			return
		}
	} else if element, names_element := event.store.(Prov_Element_Slots); names_element && one && Loan_Id(loan_index) == element.loan {
		if publish_into_caller(state, reach, element.slots, loan, event.path, stored, carrier_loss, linked, by_type) {
			return
		}
	} else if caller && event.linked &&
	   publish_into_caller(state, reach, slots[:], loan, event.path, INVALID_TYPE, carrier_loss, linked, by_type) {
		// It names no one element or place of what the loan's slots stand for,
		// so it replaces none of them, and its copy is linked to each.
		return
	}
	for index in root_own_slots(graph, graph.roots[int(loan.root)]) {
		slot := graph.prov_slots[index]
		if carrier_may_land_in(graph.k.c, slot_carrier_type(graph, index), by_type) && paths_overlap_joined(slot.path, loan.path, event.path) {
			land_in_slot(state, reach, index, publish_replaces(graph, index, loan, event.path, stored), loan.path, carrier_loss)
		}
	}
}

// Replaces or joins `state.merged` into a slot a store lands in.
@(private = "file")
land_in_slot :: proc(state: ^Prov_Solve, reach: []u8, index: int, replaces: bool, loan_path: []Proj_Step, carrier_loss: Precision_Loss) {
	loss := state.merged_precision | carrier_loss | state.graph.prov_slots[index].precision
	if state.landed != nil { append(state.landed, index) }
	if replaces {
		copy(reach_row_written(state, reach, index), state.merged)
		state.precision[index] = loss
		return
	}
	bytes_or(reach_row_written(state, reach, index), state.merged)
	state.precision[index] |= loss | path_precision(loan_path)
}

// design.md "Values that contain borrows": a store through a parameter's
// loan lands in the slots standing for the caller storage it names, at
// `path`, which a later load through the loan reads (`read_caller_slots`).
// Only a slot of one place is replaced (`caller_replaces`). True when the
// store is `linked` and each slot it lands in is one its copies are linked
// to, so the parameter itself need not hold it.
@(private)
publish_into_caller :: proc(
	state: ^Prov_Solve, reach: []u8, slots: []int, loan: Prov_Loan, path: []Proj_Step, stored: Type_Id,
	carrier_loss: Precision_Loss, linked: Type_Id, by_type: Type_Id,
) -> bool {
	c := state.graph.k.c
	// A value holding carriers is linked only where it lands in a slot.
	carrier := linked != INVALID_TYPE && type_is_carrier(c, linked)
	landed, found := linked != INVALID_TYPE, carrier
	for index in slots {
		slot := state.graph.prov_slots[index]
		if !paths_overlap(slot.path, path) || !carrier_may_land_in(c, slot_carrier_type(state.graph, index), by_type) {
			continue
		}
		found = true
		landed = landed && (carrier || slot.content_type != INVALID_TYPE && prov_slot_holds_stored(c, slot, linked))
		land_in_slot(state, reach, index, caller_replaces(c, slot, path, stored), loan.path, carrier_loss)
	}
	return landed && found
}

// Whether a store of `stored` at `path` below a parameter loan's caller storage
// replaces `slot`, one of its caller slots: the storage is one place, or one
// element of a view, and `replaces_at` holds.
@(private)
caller_replaces :: proc(c: ^Compiler, slot: Prov_Slot, path: []Proj_Step, stored: Type_Id) -> bool {
	if stored == INVALID_TYPE || !slot.caller_one && !slot.caller_element || slot.content_type == INVALID_TYPE ||
	   !path_is_exact(slot.path) || !path_is_exact(path) || !paths_overlap(slot.path, path) {
		return false
	}
	return replaces_at(c, slot.path, len(path), stored, slot.content_type)
}

// Whether `slot`, of `loan`'s storage, holds exactly the one place a store of
// `stored` at `path` below that storage writes. A view's loan ends in the range it
// lends, so an element below it is one step longer than any slot of its type.
@(private = "file")
publish_replaces :: proc(graph: ^Flow_Graph, index: int, loan: Prov_Loan, path: []Proj_Step, stored: Type_Id) -> bool {
	slot := graph.prov_slots[index]
	type := slot_carrier_type(graph, index)
	if stored == INVALID_TYPE || type == INVALID_TYPE || !path_is_exact(slot.path) ||
	   !path_is_exact(loan.path) || !path_is_exact(path) || !paths_overlap_joined(slot.path, loan.path, path) {
		return false
	}
	return replaces_at(graph.k.c, slot.path, len(loan.path) + len(path), stored, type)
}

// Whether a store of `stored`, `at` steps down, replaces a slot of `type` at
// `slot_path`: it holds exactly that carrier, or a carrier inside a value holding
// carriers, stored whole, as storing it into a local does (design.md "Values that
// contain borrows").
@(private = "file")
replaces_at :: proc(c: ^Compiler, slot_path: []Proj_Step, at: int, stored, type: Type_Id) -> bool {
	if type == stored {
		return len(slot_path) == at
	}
	return len(slot_path) > at && !type_is_carrier(c, stored) && stored_carrier_at(c, stored, slot_path[at:], type)
}

// Whether a carrier of `type` lies exactly at `below` inside a `stored` value.
@(private = "file")
stored_carrier_at :: proc(c: ^Compiler, stored: Type_Id, below: []Proj_Step, type: Type_Id) -> bool {
	for inner in carrier_shape(c, stored) {
		if !inner.truncated && inner.type == type && len(inner.steps) == len(below) && path_is_exact(inner.steps) &&
		   paths_overlap(inner.steps, below) {
			return true
		}
	}
	return false
}

// `paths_overlap` of `a` and `prefix` followed by `rest`.
@(private)
paths_overlap_joined :: proc(a, prefix, rest: []Proj_Step) -> bool {
	return paths_overlap(a, prefix) && paths_overlap(a[min(len(a), len(prefix)):], rest)
}

// What a slot's liveness was before a replayed event changed it.
@(private)
Live_Change :: struct {
	slot: int,
	live: Slot_Use,
	use:  Span,
}

// A backward step of liveness. `changes`, when given, gathers what it overwrites.
@(private)
run_live_event :: proc(event: Prov_Event, live: []Slot_Use, uses: []Span, changes: ^[dynamic]Live_Change = nil) {
	set :: proc(live: []Slot_Use, uses: []Span, changes: ^[dynamic]Live_Change, slot: int, value: Slot_Use, use: Span) {
		if changes != nil {
			append(changes, Live_Change{slot, live[slot], uses[slot]})
		}
		live[slot], uses[slot] = value, use
	}
	#partial switch event.kind {
	case .Def:
		// A definition joining the slot's own value, as a store that may have
		// left what the slot held does, does not end that value (design.md
		// "Places and overlap").
		if !slice.contains(event.sources, event.slot) {
			set(live, uses, changes, event.slot, .None, uses[event.slot])
		}
	case .Publish:
		for slot in event.replaces {
			set(live, uses, changes, slot, .None, uses[slot])
		}
	case .Load:
		set(live, uses, changes, event.slot, .None, uses[event.slot])
		for source in event.sources {
			set(live, uses, changes, source, .Used, event.span)
		}
	case .Standing:
		for slot in event.standing.callback_uses {
			if live[slot] < .Callback { set(live, uses, changes, slot, .Callback, event.span) }
		}
		for slot in event.standing.uses { set(live, uses, changes, slot, .Used, event.span) }
		if event.standing.left != nil {
			for entry in event.standing.left { set(live, uses, changes, entry.slot, .Left, event.span) }
		}
	case .Live, .Escape:
		for source in event.sources {
			set(live, uses, changes, source, .Used, event.span)
		}
		for kept in ([2][]int{event.holds, event.keeps_live}) {
			for slot in kept {
				if live[slot] != .Used {
					set(live, uses, changes, slot, .Kept, event.span)
				}
			}
		}
	}
}
