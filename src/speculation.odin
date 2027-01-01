// Speculative checking: probes whose diagnostics roll back, the sanctioned
// commits from inside a probe, settling a declaration for the whole program, and
// holding diagnostics aside meanwhile (compiler-architecture.md "Checking and
// overload resolution").
package lokec

import "core:mem"
import "core:slice"

// A hypothetical check (compiler-architecture.md "Checking and overload
// resolution"). `end_probe` fails if a probe changed the emission registries
// outside a `begin_commit`.
Probe :: struct {
	diagnostics, depth: int,
}

// The sizes of the registries emission reads.
Emission_Registries :: struct {
	typeids, typeid_order, witnesses, witness_order: int,
	materialized, materialized_order:                int,
	instances, checked_bodies, static_locals:        int,
	synth_procs, spawn_tasks:                        int,
	format_requested, type_info_requested:           bool,
}

emission_registries :: proc(c: ^Compiler) -> Emission_Registries {
	r := Emission_Registries {
		typeids             = len(c.typeid_requested),
		typeid_order        = len(c.typeid_order),
		witnesses           = len(c.witnesses),
		witness_order       = len(c.witness_order),
		materialized        = len(c.materialized),
		materialized_order  = len(c.materialized_order),
		checked_bodies      = len(c.checked_bodies),
		static_locals       = len(c.static_locals),
		synth_procs         = len(c.synth_procs),
		spawn_tasks         = len(c.spawn_tasks),
		format_requested    = c.format_requested,
		type_info_requested = c.type_info_requested,
	}
	for pkg in c.packages { r.instances += len(pkg.instances) }
	return r
}

begin_probe :: proc(c: ^Compiler) -> Probe {
	// A probe inside another shares the outer one's snapshot: nothing may have
	// changed since.
	if committing(c) {
		c.probed_registries = emission_registries(c)
	}
	c.speculation_depth += 1
	return Probe{diagnostics = len(c.diagnostics), depth = c.speculation_depth}
}

end_probe :: proc(c: ^Compiler, probe: Probe, keep := false) {
	assert(c.speculation_depth == probe.depth, "a probe ended out of order")
	assert(!probes_enrolled(c), "a probe enrolled emission state without asking committing(c)")
	if !keep {
		truncate_diagnostics(c, probe.diagnostics)
	}
	c.speculation_depth -= 1
}

// Whether the open probes changed the registries emission reads. A commit inside
// them may, so the snapshot is taken again where one ends, and what a probe wrote
// before or after it is still found.
@(private)
probes_enrolled :: proc(c: ^Compiler) -> bool {
	return emission_registries(c) != c.probed_registries
}

// Whether what the checker finds now belongs to the program, as it does outside
// every probe. Every such write asks this; nothing else reads `speculation_depth`.
committing :: proc(c: ^Compiler) -> bool {
	return c.speculation_depth == 0
}

// The sanctioned commits from inside a probe: `ensure_proc_typed_for_eval` checks
// a body compile-time evaluation will execute, which is a real use, and
// `begin_settling` settles a file-scope declaration for the program.
begin_commit :: proc(c: ^Compiler) -> (saved: int) {
	assert(committing(c) || !probes_enrolled(c), "a probe enrolled emission state before a commit")
	saved = c.speculation_depth
	c.speculation_depth = 0
	return
}

end_commit :: proc(c: ^Compiler, saved: int) {
	c.speculation_depth = saved
	if !committing(c) {
		c.probed_registries = emission_registries(c)
	}
}

// A declaration is settled once, and the check that settles it is never run again,
// so whichever check asks first, it is settled for the program: a probe that led to
// it rolls back what the probe found, not what the declaration did. Nor does it only
// look for instances where the check that led to it does
// (`Compiler.finding_instances`): what its value applies is made.
Settling :: struct {
	speculation, mark, finding: int,
	at_file_scope, in_probe:    bool,
}

begin_settling :: proc(c: ^Compiler, d: ^Decl) -> Settling {
	return begin_settling_file_scope(c) if d.top_level else {}
}

// For what is declared at file scope but is not a `top_level` declaration, such as a
// member of a block.
begin_settling_file_scope :: proc(c: ^Compiler) -> Settling {
	settling := Settling{at_file_scope = true, finding = pause_finding_instances(c)}
	if !committing(c) {
		settling.speculation, settling.mark, settling.in_probe = begin_commit(c), len(c.diagnostics), true
	}
	return settling
}

end_settling :: proc(c: ^Compiler, settling: Settling) {
	if settling.in_probe {
		hold_diagnostics(c, settling.mark)
		end_commit(c, settling.speculation)
	}
	if settling.at_file_scope {
		c.finding_instances = settling.finding
	}
}

// Whether an error was reported since `mark`, a length of `c.diagnostics`.
// Diagnostics a nested check held aside belong to that check, and stay out of the
// list until no check is measuring its own (`release_held_diagnostics`).
errors_since :: proc(c: ^Compiler, mark: int) -> bool {
	for d in diagnostics_since(c, mark) {
		if d.severity == .Error { return true }
	}
	return false
}

// Whether one of them is of what was checked itself, and not of a declaration that was
// only settled then. So what is made of it is the same where that was settled before.
own_errors_since :: proc(c: ^Compiler, mark: int) -> bool {
	for d in diagnostics_since(c, mark) {
		if d.severity == .Error && !d.elsewhere { return true }
	}
	return false
}

// Whether an error was reported anywhere so far, one held aside included: what a
// check asks before a report that would only repeat a cause said elsewhere.
any_error_reported :: proc(c: ^Compiler) -> bool {
	return c.error_count > 0 || slice.any_of_proc(c.held_diagnostics[:], proc(d: Diagnostic) -> bool {
		return d.severity == .Error
	})
}

// Moves every diagnostic past `length`, with its share of `error_count`, out of
// `truncate_diagnostics`' reach until `release_held_diagnostics`.
hold_diagnostics :: proc(c: ^Compiler, length: int) {
	context.allocator = diagnostic_allocator(c)
	append(&c.held_diagnostics, ..diagnostics_since(c, length))
	detach_diagnostics(c, length)
}

// Returns what was held to the list. Only where no declaration or body is being
// checked: each measures its own errors by the list's length (`errors_since`), and
// would take what is released past its mark for its own.
release_held_diagnostics :: proc(c: ^Compiler) {
	restore_diagnostics(c, c.held_diagnostics[:])
	clear(&c.held_diagnostics)
}

// Takes every diagnostic past `length` out of the list, as `hold_diagnostics`
// does, for the caller to keep: `restore_diagnostics` reports them, or
// `destroy_diagnostic` drops one. The slice is `allocator`'s.
take_diagnostics :: proc(c: ^Compiler, length: int, allocator: mem.Allocator) -> []Diagnostic {
	taken := slice.clone(diagnostics_since(c, length), allocator)
	detach_diagnostics(c, length)
	return taken
}

// Reports diagnostics that were taken out of the list.
restore_diagnostics :: proc(c: ^Compiler, taken: []Diagnostic) {
	context.allocator = diagnostic_allocator(c)
	for d in taken {
		append(&c.diagnostics, d)
		if d.severity == .Error {
			c.error_count += 1
		}
	}
}
