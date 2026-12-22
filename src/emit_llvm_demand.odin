// Emission on demand: a procedure, a compiler-contributed member, or a witness
// table is written once something written names it.
//
// Part of the textual LLVM backend; see compiler-architecture.md.
package lokec

import "core:strings"

// A procedure that has a body to write.
@(private)
Listed_Proc :: struct {
	symbol:  Symbol_Id,
	literal: ^Expr_Proc,
}

// Everything written only once it is named, each in a slot, and the slots in
// the order the module holds them: every package's procedures as declared,
// then each member of `synth_procs` followed by its consuming body
// (`consuming_op_name`), then each witness of `witness_order`.
//
// A program calls few of the procedures it imports, so most were written only
// for `prune_unreachable` to drop. What a linker can see is named from the
// start, and each one written names more through `symbol_name` and
// `witness_name`.
@(private)
Demand :: struct {
	procs:        [dynamic]Listed_Proc,
	synth_base:   int,
	witness_base: int,
	// A symbol's slot plus one, by `Symbol_Id`, and a witness's.
	slot_of_symbol:  []int,
	slot_of_witness: map[^Witness]int,
	// Per slot, whether it was named, and its text once written, which is ""
	// for one that has no body after all.
	named: []bool,
	text:  []string,
	// The named slots in the order they were named: written before `next`.
	queue: [dynamic]int,
	next:  int,
}

// Lists a procedure with a body to write (`name_package_symbols`).
@(private)
list_proc :: proc(e: ^Emitter, symbol_id: Symbol_Id, literal: ^Expr_Proc) {
	append(&e.demand.procs, Listed_Proc{symbol_id, literal})
}

// compiler-architecture.md "CPU dispatch": the body a copy for a higher level may
// copy in turn, which a foreign entry's guard has none of, or nil.
@(private)
copied_literal :: proc(e: ^Emitter, symbol_id: Symbol_Id) -> ^Expr_Proc {
	d := &e.demand
	if int(symbol_id) >= len(d.slot_of_symbol) {
		return nil
	}
	slot := d.slot_of_symbol[symbol_id] - 1
	if slot < 0 || slot >= d.synth_base || convention_is_foreign(proc_convention_of(e, symbol_of(e.c, symbol_id))) {
		return nil
	}
	return d.procs[slot].literal
}

// Gives everything listed its slot, and names what the linker can see: nothing
// in the module needs to name an export for its host to call it.
@(private)
begin_demand :: proc(e: ^Emitter) {
	d := &e.demand
	d.synth_base = len(d.procs)
	d.witness_base = d.synth_base + 2 * len(e.c.synth_procs)
	slots := d.witness_base + len(e.c.witness_order)
	d.named, d.text = make([]bool, slots), make([]string, slots)
	d.slot_of_symbol = make([]int, len(e.c.symbols))
	for listed, index in d.procs {
		d.slot_of_symbol[listed.symbol] = index + 1
	}
	for symbol_id, index in e.c.synth_procs {
		d.slot_of_symbol[symbol_id] = d.synth_base + 2 * index + 1
	}
	for witness, index in e.c.witness_order {
		d.slot_of_witness[witness] = d.witness_base + index + 1
	}
	for listed, index in d.procs {
		if llvm_linkage(e.names[listed.symbol]) == "" {
			demand_slot(e, index + 1)
		}
	}
}

// Has the slot numbered `slot - 1` written, unless `slot` is the 0 of something
// that has none.
@(private = "file")
demand_slot :: proc(e: ^Emitter, slot: int) {
	d := &e.demand
	if slot > 0 && !d.named[slot - 1] {
		d.named[slot - 1] = true
		append(&d.queue, slot - 1)
	}
}

// Has `symbol_id`'s body written, if it is one written on demand.
@(private)
demand_symbol :: proc(e: ^Emitter, symbol_id: Symbol_Id) {
	if int(symbol_id) < len(e.demand.slot_of_symbol) {
		demand_slot(e, e.demand.slot_of_symbol[symbol_id])
	}
}

// Has the consuming body of the container operation `symbol_id` written, which
// follows the operation's own.
@(private)
demand_consuming_body :: proc(e: ^Emitter, symbol_id: Symbol_Id) {
	if int(symbol_id) < len(e.demand.slot_of_symbol) && e.demand.slot_of_symbol[symbol_id] > 0 {
		demand_slot(e, e.demand.slot_of_symbol[symbol_id] + 1)
	}
}

@(private)
demand_witness :: proc(e: ^Emitter, witness: ^Witness) {
	demand_slot(e, e.demand.slot_of_witness[witness])
}

// Writes everything named, and what that names in turn, into the module in slot
// order, so that the bodies' order does not follow the order things were named
// in. The copies for a higher CPU level go last, in the order they were asked
// for.
@(private)
write_demanded :: proc(e: ^Emitter) {
	d := &e.demand
	module, copies := e.b, strings.builder_make()
	for d.next < len(d.queue) || len(e.unwritten_copies) > 0 {
		for d.next < len(d.queue) {
			slot := d.queue[d.next]
			d.next += 1
			use_builder(e, strings.builder_make())
			write_slot(e, slot)
			d.text[slot] = strings.to_string(e.b)
		}
		use_builder(e, copies)
		emit_cpu_copies(e)
		copies = e.b
	}
	use_builder(e, module)
	for text in d.text {
		strings.write_string(&e.b, text)
	}
	strings.write_string(&e.b, strings.to_string(copies))
}

@(private = "file")
write_slot :: proc(e: ^Emitter, slot: int) {
	d := &e.demand
	switch {
	case slot < d.synth_base:
		emit_proc(e, d.procs[slot].symbol, d.procs[slot].literal)
	case slot < d.witness_base:
		member := slot - d.synth_base
		emit_synth_proc(e, e.c.synth_procs[member / 2], consuming = member % 2 == 1)
	case:
		emit_witness(e, slot - d.witness_base)
	}
}
