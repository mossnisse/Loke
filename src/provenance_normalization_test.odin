package lokec

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"

// These inspect normalized provenance input by semantic property
// (compiler-architecture.md "Normalized provenance input"). Assert identities,
// paths, and decisions, not temporary IDs or complete graph dumps.
@(private = "file")
normalization_checked :: proc(t: ^testing.T, p: ^Checked, source: string) -> bool {
	check_source(p, source)
	if !testing.expectf(t, p.c.error_count == 0, "checking failed: %v", p.c.diagnostics[:]) { return false }
	k := Checker{c = &p.c}
	analyze_program_provenance(&k)
	return testing.expectf(t, p.c.error_count == 0, "provenance failed: %v", p.c.diagnostics[:])
}

@(private = "file")
normalization_body :: proc(t: ^testing.T, p: ^Checked, name: string) -> ^Expr_Proc {
	for body in p.c.checked_bodies {
		if identifier_text(&p.c, symbol_of(&p.c, body.literal.symbol).name) == name { return body.literal }
	}
	testing.expectf(t, false, "missing body %s", name)
	return nil
}

@(private = "file")
normalization_graph :: proc(t: ^testing.T, k: ^Checker, p: ^Checked, name: string) -> ^Flow_Graph {
	body := normalization_body(t, p, name)
	if body == nil { return nil }
	k.c = &p.c
	return build_flow_graph(k, body, .Prov_Diagnose)
}

// A body's graph and the operation program recorded for it.
@(private = "file")
normalization_replay :: proc(t: ^testing.T, k: ^Checker, p: ^Checked, name: string) -> (^Flow_Graph, ^Prov_Effect_Program) {
	body := normalization_body(t, p, name)
	if body == nil { return nil, nil }
	k.c = &p.c
	return build_provenance_replay(k, body, .Prov_Diagnose)
}

// The parameter facts a body starts from, before any of its operations.
@(private = "file")
normalization_parameter_seed :: proc(k: ^Checker, graph: ^Flow_Graph, program: ^Prov_Effect_Program) -> ^Flow_Graph {
	entry := new_flow_graph(k, graph.literal, graph.alloc, graph.mode, normalized_input = program.input)
	prov_bind_parameters(entry, graph.literal)
	return entry
}

@(private = "file")
normalization_symbol :: proc(t: ^testing.T, p: ^Checked, name: string) -> Symbol_Id {
	for sym, index in p.c.symbols {
		if sym != nil && identifier_text(&p.c, sym.name) == name { return Symbol_Id(index) }
	}
	testing.expectf(t, false, "missing symbol %s", name)
	return INVALID_SYMBOL
}

@(private = "file")
normalization_decl :: proc(t: ^testing.T, p: ^Checked, body: ^Expr_Proc, name: string) -> ^Decl {
	for stmt in body.body.stmts {
		if decl, ok := stmt.(^Decl); ok {
			for id in decl.symbols {
				if identifier_text(&p.c, symbol_of(&p.c, id).name) == name { return decl }
			}
		}
	}
	testing.expectf(t, false, "missing declaration %s", name)
	return nil
}

// design.md "Values that contain borrows", "Allocator regions and region provenance".
@(test)
normalization_storage_and_cleanup_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
storage :: proc(initial_region: Allocator, stored_region: Allocator) {
    hidden := []mut Option([dynamic]int){.some(make([dynamic]int, 1, initial_region))};
    alias := hidden;
    switch (alias[0]) {
    case .some(&mut payload): payload = make([dynamic]int, 2, stored_region);
    case .none:
    }
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "storage")
	if graph == nil { return }
	hidden := normalization_symbol(t, &p, "hidden")
	alias := normalization_symbol(t, &p, "alias")
	first := graph.written_aliases[prov_storage_id(graph, Written_Storage{symbol = hidden})]
	second := graph.written_aliases[prov_storage_id(graph, Written_Storage{symbol = alias})]
	if !testing.expect(t, len(first) == 1 && len(second) == 1, "both views must identify one backing object") { return }
	storage := first[0].target
	testing.expect(t, storage == second[0].target && prov_storage(graph, storage).key.temporary != nil, "copied views lost anonymous storage identity")
	testing.expect(t, underlying_kind(&p.c, prov_storage(graph, storage).type) == .Array, "a slice descriptor is not its hidden array")
	root, found := graph.root_by_storage[storage]
	if !testing.expect(t, found, "backing storage has no cleanup root") { return }
	bindings := graph.region_aliases[normalization_symbol(t, &p, "payload")]
	if testing.expect(t, len(bindings) == 1, "the borrowed payload must have one known destination") {
		testing.expect(t, bindings[0].root == root, "the payload binding created a second owner")
		path := bindings[0].path
		shape, _ := fallible_of(&p.c, underlying_info(&p.c, prov_storage(graph, storage).type).element)
		testing.expectf(t, len(path) == 2 && (path[0].kind == .Wild || (path[0].kind == .Range && path[0].lo == 0)) &&
		                   path[1].kind == .Field && path[1].lo == i64(shape.success),
		                "the payload lost its array-element and variant projections: %v", path)
	}
	initial, stored := false, false
	for content in graph.region_content[storage][:] {
		if content.handle { continue }
		initial ||= region_has_param(content.region, 0)
		stored ||= region_has_param(content.region, 1)
	}
	testing.expect(t, initial && stored, "initial or later stored owners lost their received region")
	ended := false
	for block in graph.blocks {
		for event in block.prov { ended ||= event.kind == .Root_End && event.root == root }
	}
	testing.expect(t, ended, "the backing object has no actual cleanup event")
	// A second build may number roots differently, but must use the same storage
	// key. Keeping both graphs here also exposes accidental references to a
	// reclaimed pass buffer under the unit suite's memory tracking.
	again := build_flow_graph(&k, graph.literal, .Prov_Diagnose)
	key := prov_storage(graph, storage).key
	corresponding := again.input.storage_ids[key]
	_, retained := again.root_by_storage[corresponding]
	testing.expect(t, retained, "storage correspondence changed across graph builds")
}

// design.md "Switch ownership": a case that binds nothing takes no view of the
// subject, and those that bind the whole payload share one: the solver's tables grow
// with loans and blocks together, and a loan per case would be one per block.
@(test)
normalization_switch_cases_share_a_view :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
E :: enum { A, B, C }
U :: union { a: int, b: int, c: int }
named :: proc(e: E) -> int {
    switch (e) {
    case .A: return 1;
    case .B: return 2;
    case .C: return 3;
    }
}
tag_only :: proc(u: U) -> int {
    switch (u) {
    case .a: return 1;
    case .b: return 2;
    case .c: return 3;
    }
}
bound :: proc(u: U) -> int {
    switch (u) {
    case .a(x): return x;
    case .b(y): return y;
    case .c(z): return z;
    }
}
main :: proc() {}`) { return }
	k: Checker
	Expected :: struct { name: string, loans: int }
	for expected in ([]Expected{{"named", 0}, {"tag_only", 0}, {"bound", 1}}) {
		graph := normalization_graph(t, &k, &p, expected.name)
		if graph != nil {
			testing.expectf(t, len(graph.loans) == expected.loans, "%s took %d loans of its subject, not %d", expected.name, len(graph.loans), expected.loans)
		}
	}
}

// design.md "Storage roots and borrow carriers", "Allocator regions and region provenance".
@(test)
normalization_address_and_unknown_target_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
untracked: []mut int;
targets :: proc(choose: bool) {
    destination := [1]int{1};
    pointer := destination[mut :];
    if (choose) { pointer = untracked; }
    descriptor := &mut pointer;
    descriptor^ = destination[mut :];
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "targets")
	if graph == nil { return }
	pointer := normalization_symbol(t, &p, "pointer")
	destination := normalization_symbol(t, &p, "destination")
	known, unknown := false, false
	for alias in graph.written_aliases[prov_storage_id(graph, Written_Storage{symbol = pointer})][:] {
		known ||= prov_storage(graph, alias.target).key.symbol == destination
		unknown ||= alias.target == 0
	}
	testing.expectf(t, known && unknown, "a known assignment erased an unresolved alternative: %v", graph.written_aliases[prov_storage_id(graph, Written_Storage{symbol = pointer})])
	addresses := graph.written_aliases[prov_storage_id(graph, Written_Storage{symbol = normalization_symbol(t, &p, "descriptor")})]
	if testing.expect(t, len(addresses) == 1, "taking an address must name only that storage") {
		testing.expect(t, prov_storage(graph, addresses[0].target).key.symbol == pointer, "the descriptor's address was replaced by its pointee")
	}
}

// design.md "Last-use transfer", "Allocator regions and region provenance".
@(test)
normalization_checked_transfer_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
transfers :: proc() {
    original := make([dynamic]int, 1);
    copied := original;
    assert(original.len() == 1);
    moved := move(original);
    last := copied;
}
main :: proc() {}`) { return }
	body := normalization_body(t, &p, "transfers")
	if body == nil { return }
	copied := normalization_decl(t, &p, body, "copied")
	moved := normalization_decl(t, &p, body, "moved")
	last := normalization_decl(t, &p, body, "last")
	if copied == nil || moved == nil || last == nil { return }
	testing.expect(t, len(copied.value_clones) == 1 && copied.value_clones[0], "a still-used owner must clone")
	for decl in ([]^Decl{moved, last}) {
		testing.expectf(t, len(decl.value_clones) == 0 || !decl.value_clones[0], "a settled move must not clone: %v", decl.value_clones)
		_, moves := decl.values[0].(^Expr_Move)
		testing.expect(t, moves, "normalization must consume the checked move decision")
	}
}

// design.md "Allocator regions and region provenance".
@(test)
normalization_summary_and_custom_copy_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
Held :: struct { values: [dynamic]int, view: []int }
impl Held {
    copy_held :: hook(copy) proc(self, allocator: Allocator) -> Result(Held, Allocator_Error) {
        return .ok(Held{self.values.clone(allocator), self.view});
    }
}
Nested :: struct { held: Held }
hooked :: proc(input: Nested) -> Nested { return input.clone(); }
fresh :: proc(source: ^[dynamic]int, allocator: Allocator) -> [dynamic]int { return source^.clone(allocator); }
transferred :: proc(source: move [dynamic]int) -> [dynamic]int { return move(source); }
Fields :: struct { handle: Allocator, items: [dynamic]int }
separate :: proc(handle: Allocator, allocator: Allocator) -> Fields { return Fields{handle, make([dynamic]int, 1, allocator)}; }
forward :: proc(input: []int, depth: int) -> []int { return recurse(input, depth); }
recurse :: proc(input: []int, depth: int) -> []int {
    if (depth == 0) { return input; }
    return forward(input, depth - 1);
}
main :: proc() {}`) { return }
	for name in ([]string{"hooked", "forward", "recurse"}) {
		body := normalization_body(t, &p, name)
		if body == nil { continue }
		summary, found := p.c.result_summaries[body.symbol]
		if !testing.expectf(t, found, "%s lost its result summary", name) { continue }
		testing.expectf(t, result_uses_param(summary.dependencies, 0) && !summary.local && !summary.unknown,
		                "%s lost its precise source dependency", name)
	}
	hooked := normalization_body(t, &p, "hooked")
	if hooked != nil {
		held := symbol_of(&p.c, normalization_symbol(t, &p, "Held")).type
		copy_hook := lifecycle_of(&p.c, held).custom_try_clone
		hook_summary, found := p.c.result_summaries[copy_hook]
		if testing.expect(t, copy_hook != INVALID_SYMBOL && found, "the checked copy hook must have a result summary") {
			testing.expect(t, result_uses_param(hook_summary.dependencies, 0), "the hook lost its borrowed input")
			testing.expect(t, region_has_param(hook_summary.region, 1), "the hook lost its destination allocator")
			testing.expect(t, slice.contains(p.c.result_summary_dependencies[hooked.symbol], copy_hook),
			               "a generated copy must register the nested checked hook's summary dependency")
		}
	}
	forward := normalization_body(t, &p, "forward")
	recurse := normalization_body(t, &p, "recurse")
	if forward != nil && recurse != nil {
		testing.expect(t, slice.contains(p.c.result_summary_dependencies[forward.symbol], recurse.symbol) &&
		                  slice.contains(p.c.result_summary_dependencies[recurse.symbol], forward.symbol),
		               "recursive calls must register both summary dependencies")
	}
	for name, index in ([]string{"fresh", "transferred"}) {
		copies := index == 0
		body := normalization_body(t, &p, name)
		if body == nil { continue }
		summary, found := p.c.result_summaries[body.symbol]
		if !testing.expect(t, found) { continue }
		region := summary.region
		testing.expect(t, region_has_param(region, 0) != copies, "a clone replaces backing while a move keeps it")
		if copies { testing.expect(t, region_has_param(region, 1), "new backing must use the destination allocator") }
	}
	separate := normalization_body(t, &p, "separate")
	if separate == nil { return }
	summary, found := p.c.result_summaries[separate.symbol]
	if !testing.expect(t, found) { return }
	handle, owner := false, false
	for content in summary.region_content {
		if len(content.path) != 1 || content.path[0].kind != .Field { continue }
		if content.path[0].lo == 0 && content.handle {
			handle ||= region_has_param(content.region, 0) && !region_has_param(content.region, 1)
		}
		if content.path[0].lo == 1 && content.own && !content.handle {
			owner ||= !region_has_param(content.region, 0) && region_has_param(content.region, 1)
		}
	}
	testing.expect(t, handle && owner, "an allocator handle contaminated the independent owner's region")
}

// standard-library.md "Splitting a mutable slice", "Weakening and reborrows".
@(test)
normalization_delayed_receiver_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
split :: proc(receiver: []mut int) -> int {
    halves := receiver.split_at_mut(receiver.len() / 2);
    return halves.left.len() + halves.right.len();
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "split")
	if graph == nil { return }
	decl := normalization_decl(t, &p, graph.literal, "halves")
	if decl == nil { return }
	call, is_call := decl.values[0].(^Expr_Call)
	if !testing.expect(t, is_call && len(call.bound) == 2) { return }
	source, tracked := graph.slot_by_symbol[normalization_symbol(t, &p, "receiver")]
	if !testing.expect(t, tracked, "the mutable receiver must have a carrier slot") { return }
	found := false
	for reborrow in graph.reborrows {
		if reborrow.source != source || reborrow.span != expr_span(call.bound[0]) { continue }
		testing.expect(t, reborrow.mutable, "the split must take a mutable reborrow")
		capture, capture_at, lend_at := -1, -1, -1
		position := 0
		for block in graph.blocks {
			for event in block.prov {
				if event.kind == .Def && event.slot == reborrow.derived && len(event.sources) == 1 {
					capture, lend_at = event.sources[0], position
				}
				position += 1
			}
		}
		if !testing.expect(t, capture >= 0 && capture != source, "the delayed reborrow must use a captured value") { continue }
		position = 0
		read_between := false
		for block in graph.blocks {
			for event in block.prov {
				if event.kind == .Def && event.slot == capture && slice.contains(event.sources, source) { capture_at = position }
				if event.kind == .Live && slice.contains(event.sources, source) && capture_at >= 0 && position > capture_at && position < lend_at { read_between = true }
				position += 1
			}
		}
		testing.expect(t, capture_at >= 0 && capture_at < lend_at && read_between, "the receiver must remain readable between capture and reborrow")
		found = true
	}
	testing.expect(t, found, "the split lost its relation to the original mutable binding")
}

// design.md "Owned values", "Inspecting a union", "Temporaries and procedure boundaries".
@(test)
normalization_payload_and_owner_view_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
payloads :: proc(allocator: Allocator) {
    owner_view: []int = make([dynamic]int, 1, allocator);
    optional: Option([dynamic]int) = .some(make([dynamic]int, 1, allocator));
    selected := optional.as(.some) or_else [dynamic]int{};
    boxed := box(make([dynamic]int, 1, allocator));
    unpacked := move(boxed).unbox();
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "payloads")
	if graph == nil { return }
	view := normalization_decl(t, &p, graph.literal, "owner_view")
	selected := normalization_decl(t, &p, graph.literal, "selected")
	unpacked := normalization_decl(t, &p, graph.literal, "unpacked")
	if view == nil || selected == nil || unpacked == nil { return }
	base := expr_base(view.values[0])
	borrow, borrows := prov_value_transfer(graph, prov_input_value(graph, view.values[0])).(Prov_Transfer_Borrow)
	if testing.expect(t, borrows, "an owner view must normalize as a borrow") {
		testing.expect(t, borrow.storage != 0 && graph.input.values[int(borrow.owner)].type == base.view_from,
		               "the view must retain its original owner")
	}
	testing.expect(t, underlying_kind(&p.c, base.view_from) == .Dynamic_Array && underlying_kind(&p.c, base.type) == .Slice,
	               "an implicit view must retain the original owner type")
	materialized := false
	for storage, root in graph.root_by_storage {
		if prov_storage(graph, storage).key.temporary != base { continue }
		owner := graph.roots[int(root)]
		materialized ||= owner.extended && owner.dropped == base.view_from && owner.owner != nil
	}
	testing.expect(t, materialized, "an anonymous owner's cleanup ended with its view's last use")
	choice, is_choice := selected.values[0].(^Expr_Or_Else)
	if testing.expect(t, is_choice, "checked extraction must retain the fallback edge") {
		call, is_call := choice.value.(^Expr_Call)
		if testing.expect(t, is_call) {
			extraction, checked := call.operation.(Call_Union_As)
			shape, ok := fallible_of(&p.c, expr_base(call.bound[0]).type)
			testing.expect(t, checked && ok && extraction.index == shape.success, "the selected variant must remain checked metadata")
			transfer, transfers := prov_value_transfer(graph, prov_input_value(graph, call)).(Prov_Transfer_Parts)
			if testing.expect(t, transfers && len(transfer.components) == 1) {
				part := transfer.components[0]
				result, _ := fallible_of(&p.c, call.type)
				testing.expect(t, part.copy_type == union_variant_payload(&p.c, expr_base(call.bound[0]).type, extraction.index),
				               "checked extraction must copy the payload's type")
				testing.expect(t, len(part.from) == 1 && part.from[0] == proj_field(extraction.index) &&
				                  len(part.to) == 1 && part.to[0] == proj_field(result.success), "extraction must remap the selected payload into success")
			}
		}
	}
	unbox, is_call := unpacked.values[0].(^Expr_Call)
	if testing.expect(t, is_call) {
		_, unboxes := unbox.operation.(Call_Box_Unbox)
		_, consumes := unbox.bound[0].(^Expr_Move)
		testing.expect(t, unboxes && consumes, "unboxing must consume the box rather than copy its payload")
		transfer, transfers := prov_value_transfer(graph, prov_input_value(graph, unbox)).(Prov_Transfer_Parts)
		if testing.expect(t, transfers && len(transfer.components) == 1) {
			part := transfer.components[0]
			testing.expect(t, part.copy_type == INVALID_TYPE && len(part.from) == 1 && part.from[0].kind == .Wild && len(part.to) == 0,
			               "unbox must move out of the box payload without retaining its backing allocation")
		}
	}
}

// design.md "Allocator regions and region provenance", "Panics and unwinding".
@(test)
normalization_defer_reset_correspondence_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
cleanups :: proc(@(allocator_reset) allocator: Allocator, early: bool) {
    marker: [dynamic]int = {};
    drop(marker);
    defer free_all(allocator);
    if (early) { return; }
}
main :: proc() {}`) { return }
	k: Checker
	body := normalization_body(t, &p, "cleanups")
	if body == nil { return }
	normal, abrupt := false, false
	for key, live in p.c.reset_dead {
		if key.body != body || key.expansion.deferred == nil || !live.reached { continue }
		normal ||= key.expansion.exit == nil
		abrupt ||= key.expansion.exit != nil
	}
	testing.expect(t, normal && abrupt, "each defer exit needs lifecycle reset correspondence")
	count := len(p.c.reset_dead)
	graph := normalization_graph(t, &k, &p, "cleanups")
	if graph == nil { return }
	testing.expect_value(t, len(p.c.reset_dead), count)
	resets := 0
	for block in graph.blocks {
		for event in block.prov { if event.kind == .Reset { resets += 1 } }
	}
	testing.expect(t, resets >= 2 && p.c.error_count == 0, "rebuilding provenance lost a deferred reset or changed lifecycle decisions")
}

// design.md "Temporaries and procedure boundaries", "Minimum provenance precision".
@(test)
normalization_diagnostic_origin_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	check_source(&p, `package main;
bad :: proc() -> []int { local := [1]int{1}; return local[:]; }
main :: proc() {}`)
	if !testing.expect(t, p.c.error_count == 0) { return }
	k := Checker{c = &p.c}
	analyze_program_provenance(&k)
	if !testing.expect(t, p.c.error_count == 1 && len(p.c.diagnostics) == 1) { return }
	diagnostic := p.c.diagnostics[0]
	testing.expect_value(t, diagnostic.code, "L0526")
	testing.expect_value(t, span_text(&p.c, diagnostic.span), "local[:]")
	testing.expect(t, strings.contains(diagnostic.message, "local"), "synthetic analysis names replaced the source owner")
}

// design.md "Storage roots and borrow carriers", "Places and overlap".
@(test)
normalization_place_boundaries_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
Pair :: struct { left: int, right: int }
places :: proc(input: ^mut Pair, outer: ^mut ^mut Pair) {
    named := Pair{1, 2};
    other_named := Pair{3, 4};
    direct := &named.left;
    indirect := &input.left;
    nested := &outer^^.right;
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "places")
	if graph == nil { return }
	for name, index in ([]string{"direct", "indirect", "nested"}) {
		decl := normalization_decl(t, &p, graph.literal, name)
		if decl == nil { continue }
		address, ok := decl.values[0].(^Expr_Unary)
		if !testing.expect(t, ok) { continue }
		place := prov_input_place(graph, address.operand)
		testing.expect(t, len(place.path) == 1 && place.path[0].kind == .Field, "a field projection must remain explicit")
		if index == 0 {
			storage, direct := place.base.(Storage_Id)
			if testing.expect(t, direct, "a lexical place must name storage") {
				testing.expect(t, prov_storage(graph, storage).key.symbol == normalization_symbol(t, &p, "named"), "the selected field lost its owner")
			}
		} else {
			carrier, indirect := place.base.(Value_Id)
			if !testing.expect(t, indirect, "a dereference must name a carrier value") { continue }
			value := graph.input.values[int(carrier)]
			if index == 1 {
				_, descriptor := value.place.base.(Storage_Id)
				testing.expect(t, descriptor, "the pointer's descriptor is distinct from its pointee")
			} else {
				_, another_load := value.place.base.(Value_Id)
				testing.expect(t, another_load && place.path[0].lo == 1, "successive dereferences must preserve the last carrier and selected sibling")
			}
		}
		count := len(graph.input.values)
		again := prov_input_place(graph, address.operand)
		testing.expect(t, again.base == place.base && len(graph.input.values) == count, "a repeated query reconstructed the place")
	}
	// An identifier's place comes from its symbol; its node's address is not a
	// storage identity.
	named := normalization_symbol(t, &p, "named")
	other := normalization_symbol(t, &p, "other_named")
	scratch := Expr_Ident{base = Expr_Base{type = symbol_of(&p.c, named).type}, symbol = named}
	first := prov_input_place(graph, &scratch)
	scratch.symbol = other
	second := prov_input_place(graph, &scratch)
	testing.expect(t, first.base != second.base, "a synthetic symbol query reused another owner's cached place")
}

// design.md "defer statement", "Temporaries and procedure boundaries".
@(test)
normalization_defer_storage_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
expanded :: proc(early: bool) {
    defer {
        deferred_view: []int = make([dynamic]int, 2);
        assert(deferred_view.len() == 2);
    }
    if (early) { return; }
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "expanded")
	if graph == nil { return }
	normal, abrupt := Storage_Id(0), Storage_Id(0)
	for entry, index in graph.input.storages {
		if entry.key.temporary == nil || underlying_kind(&p.c, entry.type) != .Dynamic_Array { continue }
		if entry.key.expansion.deferred == nil { continue }
		testing.expect(t, entry.key.temporary.extended, "an extended deferred owner needs scope cleanup")
		if entry.key.expansion.exit == nil { normal = Storage_Id(index) } else { abrupt = Storage_Id(index) }
	}
	testing.expect(t, normal != 0 && abrupt != 0 && normal != abrupt, "evaluations in different defer expansions need separate storage")
	named := normalization_symbol(t, &p, "deferred_view")
	count := 0
	for entry in graph.input.storages {
		if entry.key.symbol != named { continue }
		count += 1
		testing.expect(t, entry.key.expansion == (Defer_Expansion{}), "a named local keeps one identity across exits")
	}
	testing.expect_value(t, count, 1)
}

// Each exit walks the deferred statements pending there, and again for a panic in each, but a
// deferred statement is one place that lends, as a loop's body is, or a body's loans would grow
// as its exits times its deferred statements.
@(test)
normalization_deferred_statement_lends_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	loans: [2]int
	for &found, at in loans {
		b := strings.builder_make()
		strings.write_string(&b, "package main;\nnote :: proc(p: ^mut int) { p^ += 1; }\nexits :: proc(at: int) {\n\tv := 0;\n")
		for index in 0 ..< 6 * (at + 1) {
			fmt.sbprintfln(&b, "\tif (at == %d) {{ return; }}\n\tdefer note(&mut v);", index)
		}
		strings.write_string(&b, "}\nmain :: proc() {}\n")
		p: Checked
		defer destroy_checked(&p)
		if !normalization_checked(t, &p, strings.to_string(b)) { return }
		k: Checker
		graph := normalization_graph(t, &k, &p, "exits")
		if graph == nil { return }
		found = len(graph.loans)
	}
	testing.expectf(t, loans[1] <= 2 * loans[0], "6 deferred statements made %d loans, and 12 made %d", loans[0], loans[1])
}

// standard-library.md "Splitting a mutable slice": captures describe evaluated values;
// their source places identify bindings without turning captures into reloads.
@(test)
normalization_captured_reassignment_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
replace :: proc(receiver: inout []mut int, @(escape=stored) replacement: []mut int) -> int {
    receiver = replacement;
    return 1;
}
capture :: proc() -> int {
    first := [2]int{1, 2};
    second := [2]int{3, 4};
    rebound := first[mut :];
    halves := rebound.split_at_mut(replace(inout rebound, second[mut :]));
    return halves.left[0];
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "capture")
	if graph == nil { return }
	rebound := normalization_symbol(t, &p, "rebound")
	halves := normalization_decl(t, &p, graph.literal, "halves")
	if halves == nil { return }
	call := halves.values[0].(^Expr_Call)
	capture := prov_input_call(graph, call).capture
	from := prov_input_value(graph, call.bound[0])
	if !testing.expect(t, capture != 0 && capture != from && len(graph.captured_values[capture]) > 0,
	                   "the split must record the receiver capture, with independent fact slots, before later arguments run") { return }
	value, source := graph.input.values[int(capture)], graph.input.values[int(from)]
	storage, direct := source.place.base.(Storage_Id)
	testing.expect(t, direct && prov_storage(graph, storage).key.symbol == rebound, "the capture lost its original source binding")
	testing.expect(t, source.type == value.type && value.place.base == source.place.base, "capture metadata must retain its checked carrier type and source")
}

// design.md "Allocator regions and region provenance", "Widening by label".
@(test)
normalization_variant_region_transfer_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
Small :: (word: string | blank:);
Wide :: (blank: | number: int | word: string);
widen :: proc(input: string) -> Wide {
    narrow: Small = .word(input);
    wide: Wide = move(narrow);
    return move(wide);
}
boxed :: proc(allocator: Allocator) -> Option(Box(int)) {
    return .some(box(1, allocator));
}
extracted :: proc(allocator: Allocator) -> [dynamic]int {
    values: Option([dynamic]int) = .some(make([dynamic]int, 2, allocator));
    copy := values.as(.some) or_else make([dynamic]int);
    drop(values);
    return move(copy);
}
main :: proc() {}`) { return }
	for name in ([]string{"widen", "boxed"}) {
		body := normalization_body(t, &p, name)
		if body == nil { continue }
		summary := p.c.result_summaries[body.symbol]
		kept := false
		for content in summary.region_content {
			kept ||= region_has_param(content.region, 0)
		}
		testing.expectf(t, kept, "%s lost the source's payload region: %v", name, summary.region_content)
	}
	extracted := normalization_body(t, &p, "extracted")
	if extracted != nil {
		region := p.c.result_summaries[extracted.symbol].region
		testing.expectf(t, region.default && !region.unknown && !region_has_param(region, 0),
		                "checked extraction must replace the source backing allocation: %v", region)
	}
}

// A value's form records its operands as the values its queries read, so no
// query follows the origin node to them.
@(test)
normalization_value_form_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
Pair :: struct { first: [dynamic]int, second: [dynamic]int }
pick :: proc(pair: ^Pair, allocator: Allocator) -> [dynamic]int { return pair^.second.clone(allocator); }
main :: proc() {}`) { return }
	body := normalization_body(t, &p, "pick")
	if body == nil { return }
	k := Checker{c = &p.c}
	graph := build_flow_graph(&k, body, .Prov_Summary)
	ret, returns := body.body.stmts[0].(^Stmt_Return)
	if !testing.expect(t, returns && ret.value != nil) { return }
	call, is_call := ret.value.expr.(^Expr_Call)
	if !testing.expect(t, is_call && len(call.bound) == 2) { return }
	form, called := prov_value(graph, prov_input_value(graph, call)).form.(Prov_Form_Call)
	if !testing.expect(t, called && form.call == call && len(form.arguments) == 2, "a call's value does not record its arguments") { return }
	testing.expect_value(t, form.arguments[0], prov_input_value(graph, call.bound[0]))
	allocator, named := prov_value(graph, form.arguments[1]).form.(Prov_Form_Symbol)
	testing.expect(t, named && identifier_text(&p.c, symbol_of(&p.c, allocator.symbol).name) == "allocator", "an identifier argument does not name its symbol")
	field, selects := prov_value(graph, form.arguments[0]).form.(Prov_Form_Selector)
	if !testing.expect(t, selects && field.field && field.step == proj_field(1), "a field selection does not record its projection") { return }
	load, loads := prov_value(graph, field.operand).form.(Prov_Form_Postfix)
	if !testing.expect(t, loads && load.op == .Caret && !load.boxed, "a dereference does not record its operand") { return }
	pointer, is_symbol := prov_value(graph, load.operand).form.(Prov_Form_Symbol)
	testing.expect(t, is_symbol && identifier_text(&p.c, symbol_of(&p.c, pointer.symbol).name) == "pair", "a dereference's operand is not the pointer's value")
}

// design.md "Uninitialized capacity": storage is a borrow of the hidden field,
// including when the pointer it receives is itself borrowed from a caller.
@(test)
normalization_storage_builtin_is_a_borrow :: proc(t: ^testing.T) {
	root := session_fixture(t, "storage-borrow")
	if root == "" { return }
	defer remove_tree(root)
	path := join_path({root, "main.loke"}, context.temp_allocator)
	if !write_session_source(t, path, `package main;
import "core:unsafe";
read_only :: proc(storage: ^Uninit(int)) -> ^int { return unsafe.storage(storage); }
mutable :: proc(storage: ^mut Uninit(int)) -> ^mut int { return unsafe.storage(storage); }
main :: proc() {}`) { return }
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, session_test_config())) { return }
	if !testing.expect(t, check_session(&s, path)) { report(&s.compiler); return }
	k := Checker{c = &s.compiler}
	found := 0
	for body in s.compiler.checked_bodies {
		name := identifier_text(&s.compiler, symbol_of(&s.compiler, body.literal.symbol).name)
		if name != "read_only" && name != "mutable" { continue }
		found += 1
		graph := build_flow_graph(&k, body.literal, .Prov_Diagnose)
		ret := body.literal.body.stmts[0].(^Stmt_Return)
		call := ret.value.expr.(^Expr_Call)
		value := prov_input_value(graph, call)
		testing.expect_value(t, value, prov_input_value(graph, call.bound[0]))
		form, borrows := prov_value(graph, value).form.(Prov_Form_Unary)
		testing.expect(t, borrows && form.op == .Amp, "storage must retain its checked borrow form")
		_, called := graph.input.calls[Prov_Call_Key{&call.base, graph.expansion}]
		testing.expect(t, !called, "a storage borrow must not record ordinary call effects")
		summary, summarized := s.compiler.result_summaries[body.literal.symbol]
		testing.expect(t, summarized && result_uses_param(summary.dependencies, 0) && !summary.local && !summary.unknown,
		               "the storage borrow lost its parameter dependency")
	}
	testing.expect_value(t, found, 2)
}

// A user operator's form records the value of the call it stands for, and a
// call's form the values of a pack built from separate arguments.
@(test)
normalization_operator_pack_form_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
Vec :: struct { x: int }
add :: operator(+) proc(a, b: Vec) -> Vec { return Vec{a.x + b.x}; }
pack :: proc(rest: ..int) {}
sum :: proc(a, b: Vec, n: int) -> Vec { pack(1, n); return a + b; }
main :: proc() {}`) { return }
	body := normalization_body(t, &p, "sum")
	if body == nil { return }
	k := Checker{c = &p.c}
	graph := build_flow_graph(&k, body, .Prov_Summary)
	statement, is_expr := body.body.stmts[0].(^Stmt_Expr)
	if !testing.expect(t, is_expr && len(statement.exprs) == 1) { return }
	call, is_call := statement.exprs[0].(^Expr_Call)
	if !testing.expect(t, is_call && len(call.variadic_pack) == 2) { return }
	form := prov_value(graph, prov_input_value(graph, call)).form.(Prov_Form_Call)
	if !testing.expect(t, len(form.pack) == 2, "a call's value does not record its pack") { return }
	testing.expect_value(t, form.pack[0], prov_input_value(graph, call.variadic_pack[0].value))
	element, named := prov_value(graph, form.pack[1]).form.(Prov_Form_Symbol)
	testing.expect(t, named && identifier_text(&p.c, symbol_of(&p.c, element.symbol).name) == "n", "a pack element is not its argument's value")
	ret, returns := body.body.stmts[1].(^Stmt_Return)
	if !testing.expect(t, returns && ret.value != nil) { return }
	binary, adds := prov_value(graph, prov_input_value(graph, ret.value.expr)).form.(Prov_Form_Binary)
	if !testing.expect(t, adds && binary.operator != 0, "a user operator does not record its call's value") { return }
	operator, calls := prov_value(graph, binary.operator).form.(Prov_Form_Call)
	if !testing.expect(t, calls && len(operator.arguments) == 2, "a user operator's call does not record its operands") { return }
	left, is_symbol := prov_value(graph, operator.arguments[0]).form.(Prov_Form_Symbol)
	testing.expect(t, is_symbol && identifier_text(&p.c, symbol_of(&p.c, left.symbol).name) == "a", "a user operator's first operand is not its left side")
}

// design.md "Temporaries and procedure boundaries": hidden storage holds the
// owner whole, so a pointer's path to the owner is not a path within it.
@(test)
normalization_hidden_owner_path_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
Bag :: struct { spare: int, items: [dynamic]int }
Boxed :: struct { spare: int, item: Box(int) }
views :: proc(bag: ^mut Bag, boxed: ^mut Boxed) {
    through: []int = bag.items;
    pointee: ^int = boxed.item;
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "views")
	if graph == nil { return }
	through := normalization_decl(t, &p, graph.literal, "through")
	pointee := normalization_decl(t, &p, graph.literal, "pointee")
	if through == nil || pointee == nil { return }
	borrow, borrows := prov_value_transfer(graph, prov_input_value(graph, through.values[0])).(Prov_Transfer_Borrow)
	if testing.expect(t, borrows, "a view through a pointer must normalize as a borrow") {
		testing.expect(t, borrow.materialized && len(borrow.path) == 0, "the hidden storage's path repeated the owner's place below the pointer")
	}
	boxed, boxes := prov_value_transfer(graph, prov_input_value(graph, pointee.values[0])).(Prov_Transfer_Borrow)
	if testing.expect(t, boxes, "a box's view through a pointer must normalize as a borrow") {
		testing.expect(t, boxed.materialized && len(boxed.path) == 1 && boxed.path[0].kind == .Wild, "only the box's step lies below hidden storage")
	}
}

// design.md "Allocator regions and region provenance": an allocation with no
// allocator operand uses the default.
@(test)
normalization_allocation_allocator_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
allocations :: proc(allocator: Allocator) {
    implicit := box(1);
    explicit := box(2, allocator);
    made := make([dynamic]int, 1, allocator);
    plain := make([dynamic]int, 1);
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "allocations")
	if graph == nil { return }
	allocator := proc(t: ^testing.T, p: ^Checked, graph: ^Flow_Graph, name: string) -> Value_Id {
		decl := normalization_decl(t, p, graph.literal, name)
		if decl == nil { return -1 }
		transfer, parts := prov_value_transfer(graph, prov_input_value(graph, decl.values[0])).(Prov_Transfer_Parts)
		if !testing.expect(t, parts && len(transfer.backing) == 1, "an allocation must describe its backing") { return -1 }
		return transfer.backing[0].allocator
	}
	testing.expect(t, allocator(t, &p, graph, "implicit") == 0, "a one-argument allocation took its operand for its allocator")
	testing.expect(t, allocator(t, &p, graph, "explicit") > 0, "an allocation lost its allocator operand")
	testing.expect(t, allocator(t, &p, graph, "made") > 0, "make lost its allocator, the final slot")
	testing.expect(t, allocator(t, &p, graph, "plain") == 0, "make took a count for its allocator")
}

// design.md "Carrier tracking": however a place is copied, a copy whose written hook may
// have given it another mutable carrier keeps an unresolved target beside its source's.
@(test)
normalization_every_copy_keeps_uncertainty_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
Held :: struct { values: [dynamic]int, target: ^mut int }
impl Held {
    copy_held :: hook(copy) proc(self, allocator: Allocator) -> Result(Held, Allocator_Error) {
        return .ok(Held{self.values.try_clone(allocator) or_return, self.target});
    }
}
Plain :: struct { values: [dynamic]int, target: ^mut int }
Wrap :: struct { held: Held }
Small :: (held: Held | none:);
Wide :: (none: | held: Held | other: int);
keep :: proc(held: Held, small: Small) {}
copies :: proc(small: Small) {
    number := 1;
    source := Held{make([dynamic]int), &mut number};
    explicit := source.clone();
    variant: Small = .held(source);
    element := Wrap{held = source};
    converted := Wide(small);
    keep(source, small);
    plain := Plain{make([dynamic]int), &mut number};
    generated := plain.clone();
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "copies")
	if graph == nil { return }
	for name in ([]string{"explicit", "variant", "element", "converted"}) {
		decl := normalization_decl(t, &p, graph.literal, name)
		if decl == nil { continue }
		unknown := false
		for alias in prov_value_aliases(graph, prov_input_value(graph, decl.values[0])) { unknown ||= alias.target == 0 }
		testing.expectf(t, unknown, "the copy %s claimed to know every target it holds", name)
	}
	if decl := normalization_decl(t, &p, graph.literal, "generated"); decl != nil {
		for alias in prov_value_aliases(graph, prov_input_value(graph, decl.values[0])) {
			testing.expect(t, alias.target != 0, "a generated copy holds a target its source does not")
		}
	}
}

// design.md "Allocator regions and region provenance": a copy keeps its type,
// and each replay substitutes the current facts of that type's hook.
@(test)
normalization_copy_summary_replay_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
Held :: struct { values: [dynamic]int, view: []int }
impl Held {
    copy_held :: hook(copy) proc(self, allocator: Allocator) -> Result(Held, Allocator_Error) {
        return .ok(Held{self.values.clone(allocator), self.view});
    }
}


Nested :: struct { held: Held }
hooked :: proc(input: Nested) -> Nested { return input.clone(); }
main :: proc() {}`) { return }
	body := normalization_body(t, &p, "hooked")
	if body == nil { return }
	k := Checker{c = &p.c}
	graph := build_flow_graph(&k, body, .Prov_Summary)
	ret, returns := body.body.stmts[0].(^Stmt_Return)
	if !testing.expect(t, returns && ret.value != nil) { return }
	transfer := prov_value_transfer(graph, prov_input_value(graph, ret.value.expr))
	held := symbol_of(&p.c, normalization_symbol(t, &p, "Held")).type
	hook := lifecycle_of(&p.c, held).custom_try_clone
	if !testing.expect(t, hook != INVALID_SYMBOL && prov_has_direct_body(&p.c, hook)) { return }
	original := p.c.result_summaries[hook]
	defer p.c.result_summaries[hook] = original
	growing: Result_Provenance
	p.c.result_summaries[hook] = &growing
	before := prov_transfer_region(graph, transfer, nil, .All)
	growing.region = Region_Set{params = 0b11}
	after := prov_transfer_region(graph, transfer, nil, .All)
	testing.expect(t, !before.default && !region_has_param(before, 0), "an empty hook summary supplied settled dependencies")
	testing.expect(t, after.default && region_has_param(after, 0), "replay did not observe the grown source and allocator dependencies")
	testing.expect(t, slice.contains(graph.summary_callees[:], hook), "replay omitted the nested hook dependency")
	count := len(graph.input.values)
	again := prov_value_transfer(graph, prov_input_value(graph, ret.value.expr))
	testing.expect(t, len(graph.input.values) == count && again.(Prov_Transfer_Parts).components[0].source == transfer.(Prov_Transfer_Parts).components[0].source,
	               "summary growth changed the normalized transfer or its source identity")
}

// design.md "Allocator regions and region provenance": an earlier read sees
// allocator facts written later, through arbitrarily many local forwarding steps.
@(test)
normalization_effect_fixed_point_contract :: proc(t: ^testing.T) {
	source :: `package main;
chain :: proc(allocator: Allocator) {
    first: Allocator = {};
    second: Allocator = {};
    third: Allocator = {};
    contents: [dynamic]int = {};
    for (i := 0; i < 2; i += 1) {
        contents = make([dynamic]int, 1, first);
        first = second;
        second = third;
        third = allocator;
    }
    assert(contents.len() == 1);
}
main :: proc() {}`
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, source) { return }
	k: Checker
	graph, program := normalization_replay(t, &k, &p, "chain")
	if graph == nil { return }
	// The first iteration allocates from the default; later ones from what
	// `allocator` reached through the chain.
	current := prov_region_for_symbol(graph, normalization_symbol(t, &p, "contents"))
	testing.expect(t, region_has_param(current, 0), "the replay stopped before the forwarding chain reached the owner")
	testing.expect(t, current.default, "the replay lost the default allocator of the first iteration")
	testing.expect(t, !current.unknown, "a local forwarding chain made the region unknown")
	testing.expect(t, program.replays >= 4, "the loop did not saturate one operation program")
}

// Rebuilding a body's events after its facts settle allocates only in the
// analysis arena, which each body's check reclaims: a language server checks
// the same bodies again on every edit.
@(test)
normalization_materialization_allocator_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
forward :: proc(allocator: Allocator) {
    first: Allocator = {};
    second: Allocator = {};
    contents: [dynamic]int = {};
    for (i := 0; i < 2; i += 1) {
        contents = make([dynamic]int, 1, first);
        first = second;
        second = allocator;
    }
    assert(contents.len() == 1);
}
main :: proc() {}`) { return }
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	k: Checker
	graph: ^Flow_Graph
	program: ^Prov_Effect_Program
	{
		context.allocator = mem.tracking_allocator(&tracking)
		graph, program = normalization_replay(t, &k, &p, "forward")
	}
	if graph == nil { return }
	testing.expect(t, program.replays > 0, "the body did not replay its recorded operations")
	testing.expectf(t, len(tracking.allocation_map) == 0, "materialization left %d allocations outside the analysis arena", len(tracking.allocation_map))
}

// A round's carried facts are an independent copy of exactly what the next
// round is seeded with and weighed by; the body's topology is not part of them.
@(test)
normalization_fact_carry_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
Pair :: struct { a, b: string }
forward :: proc(allocator: Allocator, pair: inout Pair) {
    first: Allocator = {};
    second: Allocator = {};
    contents: [dynamic]int = {};
    for (i := 0; i < 2; i += 1) {
        contents = make([dynamic]int, 1, first);
        first = second;
        second = allocator;
    }
    assert(contents.len() == 1);
    pair.b = pair.a;
}
main :: proc() {}`) { return }
	k: Checker
	graph, program := normalization_replay(t, &k, &p, "forward")
	if graph == nil { return }
	if !testing.expect(t, program.replays > 0, "the body did not replay its recorded operations") { return }
	weight := prov_fact_weight(&graph.facts)
	carry := prov_carry_facts(graph, graph.alloc)
	testing.expect_value(t, prov_fact_weight(carry), weight)
	seeded := prov_fact_graph(&k, graph.literal, graph.mode, program, graph.alloc)
	testing.expect_value(t, prov_fact_weight(&seeded.facts), 0)
	prov_seed_regions(seeded, carry)
	testing.expect_value(t, prov_fact_weight(&seeded.facts), weight)
	testing.expect(t, len(seeded.roots) == len(graph.roots) && len(seeded.blocks) == len(graph.blocks),
	               "a fact graph does not take the body's topology")
	// Growing the round that was carried leaves the carry as it was.
	for id, set in graph.region_of {
		grown := set
		grown.unknown = true
		graph.region_of[id] = grown
		break
	}
	graph.lent_locals[INVALID_SYMBOL] = true
	testing.expect(t, prov_fact_weight(&graph.facts) > weight, "the carried round did not grow")
	testing.expect_value(t, prov_fact_weight(carry), weight)
	// So does changing its buffers in place: the paths of the copy
	// `pair.b = pair.a` records.
	shared_paths := false
	for storage, content in graph.region_content {
		for entry, index in content {
			from, copied := entry.from.?
			if !copied || len(entry.path) == 0 || len(from.path) == 0 { continue }
			entry.path[0].lo += 1
			from.path[0].lo += 1
			kept := carry.region_content[storage][index]
			kept_from := kept.from.?
			testing.expect(t, kept.path[0] != entry.path[0] && kept_from.path[0] != from.path[0],
			               "a carried content entry shares its paths")
			shared_paths = true
		}
	}
	testing.expect(t, shared_paths, "the copy within `pair` was not carried")
}

// design.md "Evaluation order", "Procedure type", standard-library.md
// "Splitting a mutable slice": checked call descriptions retain source ordering, an independent
// receiver capture, and the procedure value a call through one evaluates.
@(test)
normalization_call_input_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
sum :: proc(left: int, right: int) -> int { return left + right; }
calls :: proc(receiver: []mut int, f: proc(n: int) -> int) -> int {
    named := sum(right = 2, left = 1);
    halves := receiver.split_at_mut(receiver.len() / 2);
    through := f(3);
    return named + halves.left.len() + halves.right.len() + through;
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "calls")
	if graph == nil { return }
	named := normalization_decl(t, &p, graph.literal, "named")
	halves := normalization_decl(t, &p, graph.literal, "halves")
	through := normalization_decl(t, &p, graph.literal, "through")
	if named == nil || halves == nil || through == nil { return }
	named_call := named.values[0].(^Expr_Call)
	call := prov_input_call(graph, named_call)
	testing.expect(t, call_slot_at(named_call, 0) == 1 && call_slot_at(named_call, 1) == 0, "named arguments lost their written order")
	testing.expect(t, len(call.arguments) == 2 && call.arguments[0].type == TYPE_INT, "checked parameter metadata was reconstructed incorrectly")
	testing.expect(t, call.callee == 0, "a call to a named procedure recorded a callee value")
	indirect_call := through.values[0].(^Expr_Call)
	indirect := prov_input_call(graph, indirect_call)
	testing.expect(t, indirect.callee != 0 && indirect.callee == prov_input_value(graph, indirect_call.callee),
	               "a call through a procedure value lost its evaluated callee")
	split_call := halves.values[0].(^Expr_Call)
	split := prov_input_call(graph, split_call)
	testing.expect(t, split.capture != 0 && split.capture != prov_input_value(graph, split_call.bound[0]),
	               "the checked split call lost its evaluated receiver capture")
}

// design.md "Allocator regions and region provenance": program replay reads
// a nested hook's current summary without extending its checked input tables.
@(test)
normalization_effect_summary_growth_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
Held :: struct { values: [dynamic]int, view: []int }
impl Held {
    copy_held :: hook(copy) proc(self, allocator: Allocator) -> Result(Held, Allocator_Error) {
        return .ok(Held{self.values.clone(allocator), self.view});
    }
}
Nested :: struct { held: Held }
hooked :: proc(input: Nested) -> Nested {
    output := input.clone();
    return move(output);
}
main :: proc() {}`) { return }
	k: Checker
	graph, program := normalization_replay(t, &k, &p, "hooked")
	if graph == nil { return }
	held := symbol_of(&p.c, normalization_symbol(t, &p, "Held")).type
	hook := lifecycle_of(&p.c, held).custom_try_clone
	original := p.c.result_summaries[hook]
	defer p.c.result_summaries[hook] = original
	growing: Result_Provenance
	p.c.result_summaries[hook] = &growing
	entry := normalization_parameter_seed(&k, graph, program)
	values, storage, calls := len(program.input.values), len(program.input.storages), len(program.input.calls)
	before_graph := prov_fact_graph(&k, graph.literal, .Prov_Summary, program, graph.alloc)
	prov_seed_regions(before_graph, &entry.facts)
	prov_replay_fact_operations(before_graph, program)
	before := prov_region_for_symbol(before_graph, normalization_symbol(t, &p, "output"))
	growing.region = Region_Set{params = 0b11}
	after_graph := prov_fact_graph(&k, graph.literal, .Prov_Summary, program, graph.alloc)
	prov_seed_regions(after_graph, &entry.facts)
	prov_replay_fact_operations(after_graph, program)
	after := prov_region_for_symbol(after_graph, normalization_symbol(t, &p, "output"))
	testing.expect(t, !before.default && !region_has_param(before, 0), "an empty hook summary supplied dependencies")
	testing.expect(t, after.default && region_has_param(after, 0), "the replay did not read the grown hook summary")
	testing.expect_value(t, len(program.input.values), values)
	testing.expect_value(t, len(program.input.storages), storage)
	testing.expect_value(t, len(program.input.calls), calls)
	testing.expect(t, slice.contains(after_graph.summary_callees[:], hook), "replay lost the nested hook's dependency")
}

// design.md "Global write effects": an empty region fixed point still keeps
// the construction graph's accesses and global effects.
@(test)
normalization_effect_empty_fixed_point_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
global_value: int;
write :: proc() { global_value = 3; }
main :: proc() { write(); }`) { return }
	k: Checker
	graph, program := normalization_replay(t, &k, &p, "write")
	if graph == nil { return }
	if !testing.expect(t, program.replays == 0, "a zero-weight construction graph should already be final") { return }
	global_value := normalization_symbol(t, &p, "global_value")
	written := false
	for block in graph.blocks {
		for event in block.prov {
			if event.kind == .Access && event.root != NO_ROOT {
				written ||= graph.roots[int(event.root)].symbol == global_value && event.access != .Read
			}
		}
	}
	testing.expect(t, written, "skipping fact replay discarded the global write event")
}

// design.md "Minimum provenance precision": a view of a named owner's field
// borrows that place; its carriers keep their paths below the field.
@(test)
normalization_named_owner_view_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
Pair :: struct { items: [1]^mut int, other: int }
count :: proc(values: []^mut int) -> int { return values.len(); }
viewed :: proc() -> int {
    target := 1;
    pair := Pair{{&mut target}, 2};
    return count(pair.items);
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "viewed")
	if graph == nil { return }
	storage := prov_storage_id(graph, Written_Storage{symbol = normalization_symbol(t, &p, "pair")})
	aliases := graph.written_aliases[storage]
	testing.expect(t, len(aliases) > 0, "the record must retain its field's carrier target")
	for alias in aliases {
		testing.expectf(t, len(alias.path) > 0 && alias.path[0].kind == .Field,
		                "a viewed field's carrier was re-recorded outside that field: %v", alias.path)
	}
}

// design.md "Allocator regions and region provenance": a recorded store keeps
// the destination whose allocator a copy uses, rather than its storage's symbol.
@(test)
normalization_define_allocator_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
copied :: proc(allocator: Allocator, source: ^[dynamic]int) -> int {
    owners: [dynamic]int via allocator = {};
    owners = source^;
    table: map[string]int via allocator = {};
    table["key"] = owners.len();
    return table.len();
}
main :: proc() {}`) { return }
	k: Checker
	graph, program := normalization_replay(t, &k, &p, "copied")
	if graph == nil { return }
	owners, table := normalization_symbol(t, &p, "owners"), normalization_symbol(t, &p, "table")
	copied, keyed := false, false
	for site in program.operations {
		#partial switch store in site.operation {
		case Prov_Effect_Define:
			if prov_storage(graph, store.storage).key.symbol == owners && store.copies {
				copied = true
				testing.expect_value(t, store.allocated_by, owners)
			}
		case Prov_Effect_Copy_In:
			// A map copies its key with its own allocator.
			storage, named := prov_value(graph, store.destination).place.base.(Storage_Id)
			if named && prov_storage(graph, storage).key.symbol == table {
				keyed = true
				testing.expect(t, store.allocated_by == nil, "the map key insertion took another allocator than the map's")
			}
		}
	}
	testing.expect(t, copied && keyed, "the copy and the map key insertion must each record a store")
}

// compiler-architecture.md "Normalized provenance input": a replay that only marks an
// alias as read at a load below a parameter, a region as read there, or an unknown region
// as standing for a parameter past the region budget, grows the facts, so convergence
// does not stop before them (`prov_fact_weight`).
@(test)
loaded_facts_have_weight :: proc(t: ^testing.T) {
	aliases := make([dynamic]Written_Alias)
	defer delete(aliases)
	append(&aliases, Written_Alias{target = Storage_Id(1)})
	facts := Prov_Facts{written_aliases = make(map[Storage_Id][dynamic]Written_Alias), region_of = make(map[Symbol_Id]Region_Set)}
	defer delete(facts.written_aliases)
	defer delete(facts.region_of)
	facts.written_aliases[Storage_Id(1)] = aliases
	set: Region_Set
	region_add_param(&set, 0)
	facts.region_of[Symbol_Id(1)] = set
	before := prov_fact_weight(&facts)
	aliases[0].loaded = true
	after_alias := prov_fact_weight(&facts)
	testing.expectf(t, after_alias > before, "a loaded alias has the weight of one that is not: %d", before)
	region_add_loaded_param(&set, 0)
	facts.region_of[Symbol_Id(1)] = set
	after_loaded := prov_fact_weight(&facts)
	testing.expectf(t, after_loaded > after_alias, "a loaded region has the weight of one that is not: %d", after_alias)
	set.unknown = true
	facts.region_of[Symbol_Id(1)] = set
	after_unknown := prov_fact_weight(&facts)
	set.crowded_params = true
	facts.region_of[Symbol_Id(1)] = set
	testing.expectf(
		t, prov_fact_weight(&facts) > after_unknown,
		"an unknown region past the parameter budget has the weight of one that is not: %d", after_unknown,
	)
}

// design.md "Minimum provenance precision": a path asked below the carrier a local holds
// goes on in what that carrier points at only where the alias sits at that very carrier.
// One standing for a whole record, as a call result whose summary keeps no path does, or
// one cut at the alias depth names carriers further down, so the steps below are not the
// target's and the store stands for all of it (`prov_alias_at_carrier`).
@(test)
written_alias_extends_only_at_its_carrier :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
Pair :: struct { first: int, second: ^mut int }
Wrapper :: struct { inner: ^mut Pair }
held :: proc(pair: ^mut Pair) -> int {
    value := 2;
    target := Pair{1, &mut value};
    w := Wrapper{&mut target};
    return w.inner^.first + pair^.first;
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "held")
	if graph == nil { return }
	local := prov_storage_id(graph, Written_Storage{symbol = normalization_symbol(t, &p, "w")})
	target := prov_storage_id(graph, Written_Storage{symbol = normalization_symbol(t, &p, "target")})
	inner := []Proj_Step{proj_field(0)}
	asked := []Proj_Step{proj_field(0), proj_field(1)}
	cut := []Proj_Step{proj_field(0)}
	cut[0].precision += {.Depth}
	cases := []struct { path: []Proj_Step, extends: bool } {
		{inner, true},
		{nil, false},
		{cut, false},
	}
	for c in cases {
		aliases := make([dynamic]Written_Alias, graph.alloc)
		append(&aliases, Written_Alias{target = target, path = c.path})
		graph.written_aliases[local] = aliases
		found := prov_written_aliases_of(graph, local, asked)
		if !testing.expect_value(t, len(found), 1) { continue }
		if c.extends {
			testing.expectf(t, len(found[0].at) == 1 && found[0].at[0].kind == .Field && found[0].at[0].lo == 1,
			                "a store below the carrier at %v must land at `second` in its target: %v", c.path, found[0].at)
		} else {
			testing.expectf(t, len(found[0].at) == 0, "an alias at %v is not that carrier, so its target is all of it: %v", c.path, found[0].at)
		}
	}
}

// compiler-architecture.md "Normalized provenance input": an alias found again without
// the budget that merged it in, and a merged store, grow the facts (`prov_fact_weight`).
@(test)
merged_facts_have_weight :: proc(t: ^testing.T) {
	aliases := make([dynamic]Written_Alias)
	defer delete(aliases)
	append(&aliases, Written_Alias{target = Storage_Id(1), precision = {.Depth}})
	facts := Prov_Facts{written_aliases = make(map[Storage_Id][dynamic]Written_Alias), merged_regions = make(map[Storage_Id]Prov_Merged_Region)}
	defer delete(facts.written_aliases)
	defer delete(facts.merged_regions)
	facts.written_aliases[Storage_Id(1)] = aliases
	before := prov_fact_weight(&facts)
	aliases[0].precision = {}
	cleared := prov_fact_weight(&facts)
	testing.expectf(t, cleared > before, "an alias found without a budget has the weight of a merged one: %d", before)
	set: Region_Set
	region_add_param(&set, 0)
	facts.merged_regions[Storage_Id(1)] = Prov_Merged_Region{region = set, precision = {.Depth}}
	testing.expectf(t, prov_fact_weight(&facts) > cleared, "a merged store has no weight: %d", cleared)
}

// design.md "Allocator regions and region provenance": a target reached by a load
// through a parameter stands for what the parameter's carriers lead to. A call's
// result keeps that where its summary places the target in one field, as where it
// holds it whole, and two reports of one target keep it whichever is met first.
@(test)
normalization_loaded_alias_contract :: proc(t: ^testing.T) {
	p: Checked
	defer destroy_checked(&p)
	if !normalization_checked(t, &p, `package main;
Holder :: struct { text: string }
Outer :: struct { holder: ^Holder }
Pair :: struct { first: ^Holder, second: ^Holder }
same :: proc(given: ^Holder) -> ^Holder { return given; }
pair :: proc(left: ^Holder, right: ^Holder) -> Pair { return {left, right}; }
loads :: proc(source: ^Outer) {
    whole := same(source^.holder);
    both := pair(source^.holder, source^.holder);
}
main :: proc() {}`) { return }
	k: Checker
	graph := normalization_graph(t, &k, &p, "loads")
	if graph == nil { return }
	source := normalization_symbol(t, &p, "source")
	for name in ([]string{"whole", "both"}) {
		aliases := graph.written_aliases[prov_storage_id(graph, Written_Storage{symbol = normalization_symbol(t, &p, name)})][:]
		testing.expectf(t, len(aliases) > 0, "`%s` names no target", name)
		for alias in aliases {
			testing.expectf(t, prov_storage(graph, alias.target).key.symbol == source && alias.loaded,
			                "`%s` lost that its target was loaded through the parameter: %v", name, alias)
		}
	}
	loaded, direct := Written_Alias{target = 1, loaded = true}, Written_Alias{target = 1}
	for order in ([][2]Written_Alias{{loaded, direct}, {direct, loaded}}) {
		known := order[0]
		testing.expect(t, prov_merge_written_alias(&known, order[1]) && known.loaded, "one target's loaded report depends on which came first")
	}
}

// design.md "Places and overlap": an index is the range to the next one, which the
// last an `i64` holds has not. It overlaps itself as every place does.
@(test)
normalization_largest_index_contract :: proc(t: ^testing.T) {
	last := []Proj_Step{proj_element(max(i64))}
	testing.expect(t, paths_overlap(last, last) && !path_is_exact(last), "the largest index does not overlap itself")
	before := []Proj_Step{proj_element(max(i64) - 1)}
	testing.expect(t, paths_overlap(before, before) && path_is_exact(before) && paths_overlap(before, last))
}
