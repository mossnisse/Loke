// Code actions: the corrections the compiler attached to the diagnostics of a
// document's own root (compiler-architecture.md "Corrections"), as quick fixes.
package lsp

import "core:encoding/json"
import "core:slice"
import "core:strings"

QUICK_FIX :: "quickfix"

// Whether a request's `only`, the kinds it asks for, leaves out quick fixes. A kind
// stands for those below it, and the empty kind for all.
excludes_quick_fixes :: proc(params: json.Value) -> bool {
	only, listed := member(member(params, "context"), "only").(json.Array)
	return listed && !lists(only, QUICK_FIX) && !lists(only, "")
}

// `CodeAction[]` for the diagnostics that touch `range` in the document.
code_actions :: proc(s: ^Server, root: ^Root, doc: ^Document, range: Range) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '[')
	first := true
	diagnostics := root.files[doc.key].diagnostics[:]
	for &d, index in diagnostics {
		if position_less(d.range.end, range.start) || position_less(range.end, d.range.start) { continue }
		// The copies of one generic body may each ask for another correction, and
		// then none corrects them all.
		repeated, disagreed := false, false
		for &other, slot in diagnostics {
			if slot == index || d.code != other.code || d.range != other.range { continue }
			repeated ||= slot < index && same_fixes(d.fixes, other.fixes)
			disagreed ||= !same_fixes(d.fixes, other.fixes)
		}
		if repeated || disagreed { continue }
		for fix in d.fixes {
			if !first { strings.write_byte(&b, ',') }
			first = false
			strings.write_string(&b, `{"title":`)
			write_json_string(&b, fix.title)
			strings.write_string(&b, `,"kind":"` + QUICK_FIX + `","diagnostics":[`)
			write_diagnostic(s, &b, &d)
			strings.write_string(&b, len(d.fixes) == 1 ? `],"isPreferred":true,"edit":` : `],"edit":`)
			strings.write_string(&b, workspace_edit(s, slice.clone(fix.edits, context.temp_allocator)))
			strings.write_byte(&b, '}')
		}
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

@(private = "file")
same_fixes :: proc(a, b: []Client_Fix) -> bool {
	if len(a) != len(b) { return false }
	for fix, index in a {
		if fix.title != b[index].title || !slice.equal(fix.edits, b[index].edits) { return false }
	}
	return true
}

@(private = "file")
position_less :: proc(a, b: Position) -> bool {
	return a.line < b.line || a.line == b.line && a.character < b.character
}
