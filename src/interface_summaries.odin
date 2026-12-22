// What an interface file says a package's procedures borrow and write
// (`inferred_facts`), on every target. A `when` selects code for one build, so
// the analyses settle again without what it selected (compiler-guide.md
// "Inferred lines").
package lokec

// The code a `when` selected for this build: each file's file-scope `when`s, and
// the procedures one of whose own `when` statements asks for the target.
Selected_Code :: struct {
	whens:  map[u32][dynamic]Span,
	bodies: map[Symbol_Id]bool,
}

new_program_summaries :: proc(c: ^Compiler) -> Program_Summaries {
	return {
		result_summaries             = make(map[Symbol_Id]^Result_Provenance, c.semantic_allocator),
		written_summaries            = make(map[Symbol_Id]Written_Summary, c.semantic_allocator),
		carrier_moves                = make(map[Symbol_Id][]Carrier_Move, c.semantic_allocator),
		thread_local_writes          = make(map[Symbol_Id][]Thread_Local_Write, c.semantic_allocator),
		callback_thread_local_writes = make(map[Symbol_Id][]Callback_Write, c.semantic_allocator),
		callback_result_reads        = make(map[Symbol_Id][]Callback_Read, c.semantic_allocator),
		called_values                = make(map[Call_Site][]Effect_Arg, c.semantic_allocator),
		argument_values              = make(map[Call_Site][]Effect_Arg, c.semantic_allocator),
		result_summary_dependencies  = make(map[Symbol_Id][]Symbol_Id, c.semantic_allocator),
	}
}

// The summaries of the analyzed program without its selected code, settled once:
// that code has none, and what calls it takes nothing from it.
interface_summaries :: proc(c: ^Compiler) -> ^Program_Summaries {
	if !c.program_analyzed {
		return &c.summaries
	}
	if c.every_target != nil {
		return c.every_target
	}
	this_target, bodies, reported := c.summaries, c.checked_bodies, len(c.diagnostics)
	c.summaries = new_program_summaries(c)
	// A compiler-contributed member's was written directly.
	for declaration, summary in this_target.result_summaries {
		if !c.checked_body_symbols[declaration] {
			c.result_summaries[declaration] = summary
		}
	}
	c.unselected = selected_code(c)
	c.checked_bodies = make([dynamic]Checked_Body, 0, len(bodies), c.semantic_allocator)
	for body in bodies {
		if !is_selected_code(c, body.literal.symbol) {
			append(&c.checked_bodies, body)
		}
	}
	k := Checker{c = c}
	_ = compute_global_writes(&k)
	settle_result_summaries(&k, diagnose = false)

	settled := new(Program_Summaries, c.semantic_allocator)
	settled^ = c.summaries
	c.every_target, c.summaries, c.checked_bodies = settled, this_target, bodies
	truncate_diagnostics(c, reported) // reported when the program was analyzed
	return settled
}

// Whether the summaries leave `declaration` out as selected code: a file-scope
// `when` holds it, or it is a body that asks for the target.
is_selected_code :: proc(c: ^Compiler, declaration: Symbol_Id) -> bool {
	return c.unselected != nil && (c.unselected.bodies[declaration] || in_file_when(c.unselected, symbol_of(c, declaration)))
}

@(private = "file")
in_file_when :: proc(selected: ^Selected_Code, sym: ^Symbol) -> bool {
	if sym == nil {
		return false
	}
	// Bound to a local first: iterating the map index directly miscompiles.
	spans := selected.whens[sym.span.file]
	for span in spans {
		if span.lo <= sym.span.lo && sym.span.lo < span.hi {
			return true
		}
	}
	return false
}

@(private = "file")
selected_code :: proc(c: ^Compiler) -> ^Selected_Code {
	selected := new(Selected_Code, c.semantic_allocator)
	selected.whens = make(map[u32][dynamic]Span, c.semantic_allocator)
	selected.bodies = make(map[Symbol_Id]bool, c.semantic_allocator)
	for pkg in c.packages[1:] {
		for file in pkg.files {
			spans := make([dynamic]Span, c.semantic_allocator)
			for item in file.items {
				if v, is_when := item.(^Item_When); is_when {
					append(&spans, v.span)
				}
			}
			selected.whens[file.file] = spans
		}
	}
	walk := Target_Walk{c, selected}
	for body in c.checked_bodies {
		for condition in body.whens {
			if names_target(&walk, condition) {
				selected.bodies[body.literal.symbol] = true
				break
			}
		}
	}
	return selected
}

@(private = "file")
Target_Walk :: struct {
	c:        ^Compiler,
	selected: ^Selected_Code,
}

// Whether a checked condition asks which target the build is for: it names a
// build constant that says so, what a file-scope `when` declares, or a constant
// computed from either.
@(private = "file")
names_target :: proc(w: ^Target_Walk, e: Expr) -> bool {
	base := expr_base(e)
	if base == nil {
		return false
	}
	named := base.resolution.symbol
	if ident, is_ident := e.(^Expr_Ident); is_ident {
		named = ident.symbol
	}
	if sym := symbol_of(w.c, named); sym != nil {
		if sym.span == NO_SPAN {
			switch identifier_text(w.c, sym.name) {
			case "LOKE_OS", "LOKE_ARCH", "LOKE_ENDIAN":
				return true
			}
		}
		if in_file_when(w.selected, sym) {
			return true
		}
		if sym.kind == .Const && sym.decl != nil {
			for value in sym.decl.values {
				if names_target(w, value) {
					return true
				}
			}
		}
	}
	return expr_children(e, w, proc(data: rawptr, child: Expr) -> bool {
		return names_target((^Target_Walk)(data), child)
	})
}
