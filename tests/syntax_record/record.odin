// Everything that lexing and parsing give of each source that a file lists, one to a
// line, its comments too, and the doc comments of one without an error, as plain text: what record.loke
// writes of the compiler in Loke. So the two are compared in what `lokec` prints nowhere,
// the corrections and the text of every doc comment, and over thousands of sources in two
// processes (compare_test.odin).
package main

import lokec "../../src"

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

main :: proc() {
	listed, err := os.read_entire_file(os.args[1], context.allocator)
	ensure(err == nil, "cannot read the list")
	out := strings.builder_make()
	paths := string(listed)
	for path in strings.split_lines_iterator(&paths) {
		c: lokec.Compiler
		defer lokec.destroy_compilation(&c)
		fmt.sbprintfln(&out, "== %s", path)
		if file, loaded := lokec.load_source(&c, path); loaded {
			tokens := lokec.lex(&c, file)
			defer delete(tokens)
			for token in tokens { fmt.sbprintfln(&out, "%d %d %v", token.lo, token.hi, token.kind) }
			for comment in c.sources[file].comments { fmt.sbprintfln(&out, "comment%s", place(comment)) }
			ast := lokec.parse(&c, file, tokens)
			defer lokec.destroy_ast(&ast)
			dump := lokec.ast_dump(&ast)
			defer delete(dump)
			strings.write_string(&out, dump)
			if c.error_count == 0 {
				starts := lokec.documentable_items(&ast)
				defer delete(starts)
				slice.sort(starts)
				for lo in starts {
					text := lokec.doc_comment(&c, lokec.Span{file = file, lo = lo, hi = lo})
					defer delete(text)
					fmt.sbprintfln(&out, "doc %d %q", lo, text)
				}
				lokec.check_doc_comments(&c, &ast)
			}
		}
		for d in c.diagnostics {
			fmt.sbprintfln(&out, "%v %s%s %q %q", d.severity, d.code, place(d.span), d.message, d.label)
			for note in d.notes { fmt.sbprintfln(&out, "  note%s %q", place(note.span), note.message) }
			for fix in d.fixes {
				fmt.sbprintfln(&out, "  correction %q", fix.title)
				for edit in fix.edits { fmt.sbprintfln(&out, "   %s %q", place(edit.span), edit.text) }
			}
		}
		free_all(context.temp_allocator)
	}
	os.write(os.stdout, out.buf[:])
}

place :: proc(span: lokec.Span) -> string {
	return "" if span.file == lokec.NO_FILE else fmt.tprintf(" %d..%d", span.lo, span.hi)
}
