// Source manager and diagnostics engine.
//
// Every later phase reports through here; every AST node carries a Span back
// to it. Diagnostics accumulate — nothing in the compiler aborts on the first
// error.
package lokec

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// A byte range in one loaded file. Line and column are derived at render time,
// so nothing upstream has to carry them.
Span :: struct {
	file: u32,
	lo:   u32,
	hi:   u32,
}

// Span for a diagnostic that belongs to no particular source location, such as
// a missing file on the command line.
NO_FILE :: max(u32)
NO_SPAN :: Span{file = NO_FILE}

// A map key for a place in the source; spans that start together share it.
span_key :: proc(span: Span) -> u64 {
	return u64(span.file) << 32 | u64(span.lo)
}

Source :: struct {
	path:        string,
	text:        string,
	// Non-empty only for process-allocated text. Incremental source text lives in
	// the checkpointed arena; tests may register string literals directly.
	owned_text:  []u8,
	line_starts: []u32, // byte offset of the first character of each line
	// Every comment, in source order, as the lexer last found them: a `//`
	// comment without its line ending, a block comment through its `*/`. The
	// token stream leaves them out; the formatter, the documentation
	// generator, and hover read them here, by span.
	comments:    [dynamic]Span,
}

Severity :: enum {
	Error,
	Warning,
}

Note :: struct {
	span:    Span, // NO_FILE for a note with no location
	message: string,
	// One of the copies or instantiations the diagnostic was reported in. These come
	// last in its notes, innermost first, and mean nothing apart (`render_group_notes`).
	is_context: bool,
}

Diagnostic :: struct {
	severity:  Severity,
	code:      string, // stable, e.g. "L0104"
	span:      Span,
	message:   string,
	label:     string, // short text printed after the caret; may be empty
	notes:     [dynamic]Note,
	fixes:     [dynamic]Fix, // what an editor may offer (fixes.odin)
	// It is about a declaration that was only checked then as something else used it,
	// and says nothing of that (`own_errors_since`).
	elsewhere: bool,
}

// Loads a file and registers it, reporting the failure itself.
load_source :: proc(c: ^Compiler, path: string) -> (index: u32, ok: bool) {
	if overlays := compiler_overlays(c); len(overlays) > 0 {
		if overlay, found := overlays[path_key(path)]; found {
			return add_loaded_source(c, path, transmute([]u8)strings.clone(overlay.text))
		}
	}
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		errorf(c, NO_SPAN, "L0001", "cannot read file `%s`%s", path, err == .Not_Exist ? ": it does not exist" : "")
		if extended := strings.concatenate({path, ".loke"}, context.temp_allocator); os.is_file(extended) {
			add_notef(c, NO_SPAN, "did you mean `%s`?", extended)
		}
		return 0, false
	}
	return add_loaded_source(c, path, data)
}

// Registers the bytes read for `path`, taking ownership of them, after grammar.md
// "Source encoding"; reports a violation itself.
add_loaded_source :: proc(c: ^Compiler, path: string, data: []u8) -> (index: u32, ok: bool) {
	init_semantic_stores(c)
	data := data
	text := string(data)
	// Tokens, spans and line starts hold a byte offset in a `u32`.
	if len(text) > int(max(u32)) {
		errorf(c, NO_SPAN, "L0004", "`%s` is longer than the 4 GiB a source file may be", path)
		delete(data)
		return 0, false
	}
	if strings.has_prefix(text, "\xef\xbb\xbf") {
		errorf(c, NO_SPAN, "L0002", "`%s` starts with a UTF-8 byte order mark", path)
		delete(data)
		return 0, false
	}

	if c.package_cache != nil {
		// A checkpoint owns source bytes along with syntax and semantic state.
		text = strings.clone(text, c.semantic_allocator)
		delete(data)
		data = nil
	}
	index = add_source(c, path, text, data)
	if valid, bad_offset := valid_utf8(text); !valid {
		errorf(
			c,
			Span{file = index, lo = bad_offset, hi = bad_offset + 1},
			"L0003",
			"source is not valid UTF-8",
		)
		return index, false
	}
	return index, true
}

// A diagnostic names a file relative to the working directory when it lies
// under it, and with `/` however the loader reached it, so a directory's files
// read like a file given on the command line.
display_path :: proc(path: string) -> string {
	shown := forward_slashes(path)
	if filepath.is_abs(path) {
		cwd := os.get_working_directory(context.temp_allocator) or_else ""
		if relative, below := path_below(cwd, path); below {
			shown = relative
		}
	}
	return shown
}

// Registers source text; `owned` is freed with the compilation.
add_source :: proc(c: ^Compiler, path, text: string, owned: []u8 = nil) -> u32 {
	append(&c.sources, make_source(c, path, text, owned))
	return u32(len(c.sources) - 1)
}

make_source :: proc(c: ^Compiler, path, text: string, owned: []u8 = nil) -> Source {
	context.allocator = c.semantic_allocator if c.package_cache != nil else context.allocator
	return Source{path = path, text = text, owned_text = owned, line_starts = line_starts_of(text), comments = make([dynamic]Span)}
}

// The byte offset of the first character of each line of `text`. Counting
// first makes one exact allocation, so no growth garbage reaches a checkpointed
// arena.
line_starts_of :: proc(text: string, allocator := context.allocator) -> []u32 {
	starts := make([]u32, strings.count(text, "\n") + 1, allocator)
	line := 1
	for i in 0 ..< len(text) {
		if text[i] == '\n' {
			starts[line] = u32(i + 1)
			line += 1
		}
	}
	return starts
}

valid_utf8 :: proc(text: string) -> (valid: bool, bad_offset: u32) {
	for i := 0; i < len(text); {
		// Source is nearly all ASCII, which needs no decoding.
		if text[i] < utf8.RUNE_SELF {
			i += 1
			continue
		}
		r, width := utf8.decode_rune_in_string(text[i:])
		if r == utf8.RUNE_ERROR && width == 1 {
			return false, u32(i)
		}
		i += width
	}
	return true, 0
}

// The 0-based line of a byte offset, given a file's non-empty `line_starts`.
line_of_offset :: proc(line_starts: []u32, offset: u32) -> int {
	i, found := slice.binary_search(line_starts, offset)
	return i if found else i - 1
}

// 1-based line and column of a byte offset. The column counts bytes; only
// `render`'s caret line needs characters.
line_col :: proc(src: ^Source, offset: u32) -> (line: int, col: int) {
	i := line_of_offset(src.line_starts, offset)
	return i + 1, int(offset-src.line_starts[i]) + 1
}

// The loaded file a span lies in, or nil for a span in none.
span_source :: proc(c: ^Compiler, span: Span) -> ^Source {
	return &c.sources[span.file] if int(span.file) < len(c.sources) else nil
}

// The source text a span covers, or empty for a span with none.
span_text :: proc(c: ^Compiler, span: Span) -> string {
	src := span_source(c, span)
	if src == nil {
		return ""
	}
	hi := min(int(span.hi), len(src.text))
	return int(span.lo) < hi ? src.text[span.lo:hi] : ""
}

// The source text of an expression, or empty for one with no source.
source_text :: proc(c: ^Compiler, e: Expr) -> string {
	return span_text(c, expr_span(e))
}

// The source of `e` for a message that shows a correction made with it: `...` where it
// spans lines, or is so long that it would hide what the message says.
source_excerpt :: proc(c: ^Compiler, e: Expr) -> string {
	text := source_text(c, e)
	return "..." if len(text) > 60 || strings.contains_rune(text, '\n') else text
}

@(private = "file")
line_text :: proc(src: ^Source, line: int) -> string {
	start := src.line_starts[line - 1]
	end := u32(len(src.text))
	if line < len(src.line_starts) {
		end = src.line_starts[line]
	}
	return strings.trim_right(src.text[start:end], "\r\n")
}

// Where the underline of `span` ends on its first line, which ends at `line_end`:
// at the span's own end, or before a `//` comment that starts inside it and the
// blanks before that, which are not part of what a span running on to later
// lines marks. The comments are the lexer's, so a `//` in a literal or in a
// block comment is none; a file rejected before lexing has none recorded.
@(private)
underline_end :: proc(src: ^Source, span: Span, line_end: u32) -> u32 {
	end := min(span.hi, line_end)
	for comment in src.comments[first_comment_after(src, span.lo):] {
		if comment.lo >= end {
			break
		}
		if comment.lo > span.lo && strings.has_prefix(src.text[comment.lo:], "//") {
			return span.lo + u32(len(strings.trim_right_space(src.text[span.lo:comment.lo])))
		}
	}
	return end
}

// Diagnostics are raised in every phase, including emission, whose context
// allocator is an arena. Pinning one allocator — the list's own — keeps a
// diagnostic from being freed with an allocator that did not hand it out.
diagnostic_allocator :: proc(c: ^Compiler) -> mem.Allocator {
	if c.diagnostics.allocator.procedure == nil {
		c.diagnostics.allocator = context.allocator
	}
	return c.diagnostics.allocator
}

@(private = "file")
append_diagnostic :: proc(
	c: ^Compiler,
	severity: Severity,
	span: Span,
	code: string,
	format: string,
	args: ..any,
) {
	context.allocator = diagnostic_allocator(c)
	append(
		&c.diagnostics,
		Diagnostic {
			severity = severity,
			code = code,
			span = span,
			message = fmt.aprintf(format, ..args),
		},
	)
}

errorf :: proc(c: ^Compiler, span: Span, code: string, format: string, args: ..any) {
	append_diagnostic(c, .Error, span, code, format, ..args)
	c.error_count += 1
}

// A diagnostic that does not fail the compilation.
warnf :: proc(c: ^Compiler, span: Span, code: string, format: string, args: ..any) {
	append_diagnostic(c, .Warning, span, code, format, ..args)
}

// Same as `errorf` but with a short label printed under the caret.
error_labelf :: proc(
	c: ^Compiler,
	span: Span,
	code: string,
	label: string,
	format: string,
	args: ..any,
) {
	errorf(c, span, code, format, ..args)
	// A label is either source-backed or a temporary, so clone it for one owner.
	c.diagnostics[len(c.diagnostics) - 1].label = strings.clone(label, diagnostic_allocator(c))
}

// Attaches a secondary location to the most recently emitted diagnostic.
add_notef :: proc(c: ^Compiler, span: Span, format: string, args: ..any) {
	if len(c.diagnostics) == 0 {
		return
	}
	context.allocator = diagnostic_allocator(c)
	diagnostic := &c.diagnostics[len(c.diagnostics) - 1]
	append(&diagnostic.notes, Note{span = span, message = fmt.aprintf(format, ..args)})
}

// Whether the last diagnostic is about something in `span`.
last_error_is_in :: proc(c: ^Compiler, span: Span) -> bool {
	if len(c.diagnostics) == 0 {
		return false
	}
	return span_within(c.diagnostics[len(c.diagnostics) - 1].span, span)
}

span_within :: proc(inner, outer: Span) -> bool {
	return inner.file == outer.file && inner.lo >= outer.lo && inner.hi <= outer.hi
}

// Names the copy of a body that every diagnostic since `mark`, a length of the list, was
// reported in.
add_context_notef :: proc(c: ^Compiler, mark: int, span: Span, format: string, args: ..any) {
	context.allocator = diagnostic_allocator(c)
	since := diagnostics_since(c, mark)
	for &diagnostic in since {
		append(&diagnostic.notes, Note{span = span, message = fmt.aprintf(format, ..args), is_context = true})
	}
}

// Resizing the list alone would lose the owned strings and note arrays past the
// new length, so a dropped diagnostic is freed through here.
destroy_diagnostic :: proc(c: ^Compiler, d: ^Diagnostic) {
	context.allocator = diagnostic_allocator(c)
	delete(d.message)
	delete(d.label)
	for &note in d.notes {
		delete(note.message)
	}
	delete(d.notes)
	for fix in d.fixes {
		delete(fix.title)
		for edit in fix.edits {
			delete(edit.text)
		}
		delete(fix.edits)
	}
	delete(d.fixes)
	d^ = {}
}

// Undoes one report: its `error_count` and what it owns.
discard_diagnostic :: proc(c: ^Compiler, d: ^Diagnostic) {
	if d.severity == .Error {
		c.error_count -= 1
	}
	destroy_diagnostic(c, d)
}

// Rolls the list back to `length`, undoing the `error_count` the dropped errors
// raised: a speculative check that reports and then rolls back must leave the
// compilation exactly as it found it.
truncate_diagnostics :: proc(c: ^Compiler, length: int) {
	dropped := diagnostics_since(c, length)
	for &d in dropped {
		discard_diagnostic(c, &d)
	}
	shrink_diagnostics(c, len(c.diagnostics) - len(dropped))
}

// The diagnostics reported since `mark`, a length of the list.
diagnostics_since :: proc(c: ^Compiler, mark: int) -> []Diagnostic {
	return c.diagnostics[clamp(mark, 0, len(c.diagnostics)):]
}

// Cuts the list to `length` for a caller that has copied what is past it and
// keeps it: the cut diagnostics leave `error_count` and stay owned.
detach_diagnostics :: proc(c: ^Compiler, length: int) {
	detached := diagnostics_since(c, length)
	for d in detached {
		if d.severity == .Error {
			c.error_count -= 1
		}
	}
	shrink_diagnostics(c, len(c.diagnostics) - len(detached))
}

// Cuts the list to `length`, whose dropped entries the caller has disposed of. An
// instantiation stack is remembered by the length that attached it, so a rollback
// past that point must let the next diagnostic claim its own frames.
shrink_diagnostics :: proc(c: ^Compiler, length: int) {
	resize(&c.diagnostics, length)
	c.last_noted_diagnostic = min(c.last_noted_diagnostic, length)
}

// Reading order: by position, then by everything else but the notes, so two
// reports of one mistake compare equal and a repeat follows what it repeats.
@(private)
diagnostic_order :: proc(a, b: Diagnostic) -> slice.Ordering {
	switch {
	case a.span.file != b.span.file: return slice.cmp(a.span.file, b.span.file)
	case a.span.lo != b.span.lo:     return slice.cmp(a.span.lo, b.span.lo)
	case a.span.hi != b.span.hi:     return slice.cmp(a.span.hi, b.span.hi)
	case a.severity != b.severity:   return slice.cmp(a.severity, b.severity)
	case a.code != b.code:           return slice.cmp(a.code, b.code)
	case a.message != b.message:     return slice.cmp(a.message, b.message)
	}
	return slice.cmp(a.label, b.label)
}

// Puts diagnostics in reading order. The two provenance analyses run after the whole
// program is checked, so theirs arrive last.
@(private)
sort_diagnostics :: proc(diagnostics: []Diagnostic) {
	slice.stable_sort_by_cmp(diagnostics, diagnostic_order)
}

// The reports of one mistake that sorted diagnostics begin with, and the rest: two
// blocks left open by the same missing brace both run out of input at the same span,
// and a body checked several times repeats its errors.
@(private)
split_repeats :: proc(diagnostics: []Diagnostic) -> (group, rest: []Diagnostic) {
	count := 1
	for count < len(diagnostics) && diagnostic_order(diagnostics[0], diagnostics[count]) == .Equal { count += 1 }
	return diagnostics[:count], diagnostics[count:]
}

// Renders every accumulated diagnostic to stderr.
report :: proc(c: ^Compiler) {
	release_held_diagnostics(c)
	sort_diagnostics(c.diagnostics[:])
	rest, group := c.diagnostics[:], []Diagnostic{}
	for len(rest) > 0 {
		group, rest = split_repeats(rest)
		render(c, &group[0])
		for note in merged_notes(group, context.temp_allocator) { render_note(c, note) }
		fmt.eprintln()
	}
}

// The notes of `group`, reports of one mistake, as those of one report. Each set of notes is shown once, and
// what one shares with the next is left to that one: its cause is not repeated, and
// contexts are closed by the outer ones they have in common, so that a mistake in the
// inner of two loops reads as the inner elements of each outer one. No combination is
// lost (comments.md "Which static expansions failed").
@(private)
merged_notes :: proc(group: []Diagnostic, allocator := context.allocator) -> []Note {
	merged := make([dynamic]Note, allocator)
	shown := make([dynamic][]Note, 0, len(group), context.temp_allocator)
	next: for d in group {
		for notes in shown {
			if slice.equal(notes, d.notes[:]) { continue next }
		}
		append(&shown, d.notes[:])
	}
	contexts_from :: proc(notes: []Note) -> int {
		return slice.linear_search_proc(notes, proc(note: Note) -> bool { return note.is_context }) or_else len(notes)
	}
	last_cause: []Note
	for notes, index in shown {
		from, end := contexts_from(notes), len(notes)
		if cause := notes[:from]; index == 0 || !slice.equal(cause, last_cause) {
			append(&merged, ..cause)
			last_cause = cause
		}
		if index + 1 < len(shown) {
			following := shown[index + 1]
			following = following[contexts_from(following):]
			for end > from && len(following) > 0 && notes[end - 1] == following[len(following) - 1] {
				end -= 1
				following = following[:len(following) - 1]
			}
		}
		append(&merged, ..notes[from:end])
	}
	return merged[:]
}

// A snippet shows at most this many bytes of its line. Generated code may be one
// long line with an error in each part, and would otherwise print it whole each time.
@(private)
SNIPPET_BYTES :: 240

// The part of `text` a snippet marking byte `at` shows, whole characters only: all
// of a line that fits, or else what is around `at`.
@(private)
snippet_window :: proc(text: string, at: int) -> (lo, hi: int) {
	if len(text) <= SNIPPET_BYTES {
		return 0, len(text)
	}
	lo = clamp(at - SNIPPET_BYTES / 2, 0, len(text) - SNIPPET_BYTES)
	hi = lo + SNIPPET_BYTES
	for lo > 0 && !utf8.rune_start(text[lo]) { lo -= 1 }
	for hi < len(text) && !utf8.rune_start(text[hi]) { hi += 1 }
	return
}

// Everything of `d` but its notes.
@(private = "file")
render :: proc(c: ^Compiler, d: ^Diagnostic) {
	severity := d.severity == .Error ? "error" : "warning"
	fmt.eprintf("%s[%s]: %s\n", severity, d.code, d.message)

	if src := span_source(c, d.span); src != nil {
		line, col := line_col(src, d.span.lo)
		text := line_text(src, line)
		gutter := len(fmt.tprintf("%d", line))

		// The snippet drops the line ending, so a span pointing into it lands past
		// the text; a multi-line span only marks where it starts. Both stay inside.
		col = min(col, len(text) + 1)
		line_start := src.line_starts[line - 1]
		marked_end := int(underline_end(src, d.span, line_start + u32(len(text)))) - int(line_start)
		shown_lo, shown_hi := snippet_window(text, col - 1)
		carets := max(utf8.rune_count_in_string(text[col - 1:clamp(marked_end, col - 1, shown_hi)]), 1)
		before, after := shown_lo > 0 ? "..." : "", shown_hi < len(text) ? "..." : ""

		// The caret line keeps the prefix's tabs, so the marker stays under the
		// right column whatever the reader's tab width is, and has one blank for
		// each other character, however many bytes it takes.
		indent := strings.builder_make(context.temp_allocator)
		strings.write_string(&indent, before == "" ? "" : "   ")
		for r in text[shown_lo:col - 1] {
			strings.write_byte(&indent, r == '\t' ? '\t' : ' ')
		}

		fmt.eprintf("%*s--> %s:%d:%d\n", gutter, "", display_path(src.path), line, col)
		fmt.eprintf("%*s |\n", gutter, "")
		// Diagnostics are text, so a line that is not valid UTF-8, which L0003
		// reports, shows each run of bad bytes as one U+FFFD rather than echoing it.
		shown := strings.to_valid_utf8(text[shown_lo:shown_hi], "�", context.temp_allocator)
		fmt.eprintf("%d | %s%s%s\n", line, before, shown, after)
		fmt.eprintf("%*s | %s%s", gutter, "", strings.to_string(indent), strings.repeat("^", carets, context.temp_allocator))
		if d.label != "" {
			fmt.eprintf(" %s", d.label)
		}
		fmt.eprintln()
	}
}

@(private = "file")
render_note :: proc(c: ^Compiler, note: Note) {
	if src := span_source(c, note.span); src != nil {
		line, col := line_col(src, note.span.lo)
		fmt.eprintf("  = note: %s:%d:%d: %s\n", display_path(src.path), line, col, note.message)
	} else {
		fmt.eprintf("  = note: %s\n", note.message)
	}
}
