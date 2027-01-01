// Corrections: what a diagnostic knows of the edit that answers it, as data beside
// its message, for an editor to offer (compiler-architecture.md "Corrections").
// `lokec` prints none of them. A correction is attached only where the edited
// program no longer gets the diagnostic, which `every_correction_corrects` checks
// over the error corpora.
package lokec

import "core:fmt"
import "core:slice"
import "core:strings"

// Replaces the source `span` covers; an insertion's span is empty.
Text_Edit :: struct {
	span: Span,
	text: string,
}

// A correction a diagnostic knows, for an editor to offer: a program with `edits`
// made, which do not overlap, no longer gets the diagnostic
// (compiler-architecture.md "Corrections").
Fix :: struct {
	title: string, // says what the edits do, such as "Import `core:fmt`"
	edits: []Text_Edit,
}

// Attaches a correction to the most recently emitted diagnostic.
add_fix :: proc(c: ^Compiler, title: string, edits: ..Text_Edit) {
	if len(c.diagnostics) == 0 {
		return
	}
	context.allocator = diagnostic_allocator(c)
	fix := Fix{strings.clone(title), slice.clone(edits)}
	for &edit in fix.edits {
		edit.text = strings.clone(edit.text)
	}
	append(&c.diagnostics[len(c.diagnostics) - 1].fixes, fix)
}

// `add_fix` for one edit whose text says it all.
fix_with :: proc(c: ^Compiler, span: Span, text: string) {
	add_fix(c, fmt.tprintf("Write `%s`", strings.trim_space(text)), Text_Edit{span, text})
}

// The empty spans before and after `span`, where a correction inserts.
start_of :: proc(span: Span) -> Span { return Span{span.file, span.lo, span.lo} }
end_of :: proc(span: Span) -> Span { return Span{span.file, span.hi, span.hi} }

// The file's text with `edits` made, or the edit that overlaps an earlier one. An
// insertion comes before a replacement that starts where it is.
apply_edits :: proc(text: string, edits: []Text_Edit) -> (edited: string, overlapping: Span, ok: bool) {
	slice.stable_sort_by(edits, proc(a, b: Text_Edit) -> bool { return a.span.lo < b.span.lo || a.span.lo == b.span.lo && a.span.hi < b.span.hi })
	out := strings.builder_make()
	at: u32 = 0
	for edit in edits {
		if edit.span.lo < at {
			strings.builder_destroy(&out)
			return "", edit.span, false
		}
		strings.write_string(&out, text[at:edit.span.lo])
		strings.write_string(&out, edit.text)
		at = edit.span.hi
	}
	strings.write_string(&out, text[at:])
	return strings.to_string(out), {}, true
}

// `add_fix` that writes `opening` and `closing` around an expression.
fix_wrapped :: proc(c: ^Compiler, e: Expr, opening, closing: string) {
	span := expr_span(e)
	add_fix(
		c, fmt.tprintf("Write `%s%s%s`", opening, source_excerpt(c, e), closing),
		Text_Edit{start_of(span), opening}, Text_Edit{end_of(span), closing},
	)
}

// Writes `closing` after an expression that is one operand as written, so that it binds
// to all of it.
fix_followed :: proc(c: ^Compiler, e: Expr, closing: string) {
	#partial switch v in e {
	case ^Expr_Ident, ^Expr_Selector, ^Expr_Index, ^Expr_Call, ^Expr_Literal:
		fix_wrapped(c, e, "", closing)
	}
}

// Whether `e` is written as a place: a name, or something reached from one.
written_as_place :: proc(e: Expr) -> bool {
	#partial switch v in e {
	case ^Expr_Ident, ^Expr_Selector, ^Expr_Index:
		return true
	case ^Expr_Postfix:
		return v.op == .Caret
	}
	return false
}

// How `type` is written where `k` checks: by a name in scope that is it. "" for a type
// that takes more than a name.
type_spelling_here :: proc(k: ^Checker, type: Type_Id) -> string {
	name := type_name(k.c, type)
	symbol := symbol_of(k.c, lookup_symbol(k.scope, intern_identifier(k.c, name)))
	return name if symbol != nil && symbol.kind == .Type && symbol.type == type else ""
}

// `T(value)` around `e`, where the conversion exists and `target` has a name here.
fix_converted :: proc(k: ^Checker, e: Expr, target: Type_Id) {
	if name := type_spelling_here(k, target); name != "" {
		fix_wrapped(k.c, e, strings.concatenate({name, "("}, context.temp_allocator), ")")
	}
}

// The edit that writes `attribute` on a declaration: into its last group, or in a group
// of its own.
attribute_edit :: proc(d: ^Decl, attribute: string) -> Text_Edit {
	name := d.names[0].span
	last: Maybe(Span)
	for written in d.attributes {
		// Beside `@(private)` it would be another error.
		if attribute == "public" && len(written.path) == 1 && written.path[0].text == "private" {
			return Text_Edit{written.path[0].span, attribute}
		}
		// `-migrate` has moved here what an earlier spelling wrote after the name.
		if written.span.lo < name.lo { last = written.span }
	}
	if written, grouped := last.?; grouped {
		return Text_Edit{end_of(written), fmt.tprintf(", %s", attribute)}
	}
	return Text_Edit{start_of(name), fmt.tprintf("@(%s) ", attribute)}
}

// Imports `path` after the file's last import, or after its `package` clause, and makes
// `edits` with it.
fix_import :: proc(c: ^Compiler, file: u32, path: string, edits: ..Text_Edit) {
	for parsed in c.parsed_files {
		if parsed.file != file { continue }
		text := c.sources[file].text
		at, first := parsed.package_span.hi, true
		for item in parsed.items {
			if imported, is_import := item.(^Item_Import); is_import { at, first = imported.span.hi, false }
		}
		if first { at += u32(strings.index_byte(text[at:], ';') + 1) }
		line := strings.contains(text, "\r\n") ? "\r\n" : "\n"
		imported := Text_Edit{Span{file, at, at}, fmt.tprintf("%s%simport \"%s\";", line, first ? line : "", path)}
		add_fix(c, fmt.tprintf("Import `%s`", path), ..slice.concatenate([][]Text_Edit{{imported}, edits}, context.temp_allocator))
		return
	}
}
