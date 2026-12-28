// `-migrate`: rewrites the spellings an earlier release accepted into the ones
// this release does, and touches nothing else, so a file keeps its layout.
//
// A record's attributes move to its declaration: `Name :: move_only struct
// @(packed) { }` becomes `@(move_only, packed) Name :: struct { }`. A mutable
// slice's `mut` moves into its brackets: `&mut a[lo:hi]` becomes `a[mut lo:hi]`.
// Both spellings of each parse to one tree, so a rewrite is checked rather than
// assumed: the result has none left, and its `-dump-ast` text is the input's
// (comments.md "Formatting").
package lokec

import "core:strings"

// The exit status is `rewrite_files`', where a file also fails by not being
// rewritable.
migrate_files :: proc(c: ^Compiler, input: string, check: bool) -> int {
	return rewrite_files(c, input, check, migrate_source)
}

// The source of `file` with its earlier spellings rewritten, or false, with the
// diagnostics saying why, when it does not parse or cannot be rewritten.
@(private = "file")
migrate_source :: proc(c: ^Compiler, file: u32) -> (string, bool) {
	errors := c.error_count
	tokens := lex(c, file)
	defer delete(tokens)
	ast := parse(c, file, tokens, accept_earlier_spellings = true)
	defer destroy_ast(&ast)
	if c.error_count > errors {
		return "", false
	}
	text := c.sources[file].text
	if len(ast.earlier_spellings) + len(ast.earlier_slices) == 0 {
		return strings.clone(text), true
	}

	edits := make([dynamic]Text_Edit, context.temp_allocator)
	for spelling in ast.earlier_spellings {
		migrate_spelling(c, file, spelling, &edits)
	}
	for written in ast.earlier_slices {
		append(&edits, ..mutable_slice_edits(text, written))
	}
	if c.error_count > errors {
		return "", false
	}
	// Two edits overlap only where an earlier spelling is written inside a record's
	// attributes, which moving them would carry along unrewritten.
	migrated, overlapping, applied := apply_edits(text, edits[:])
	if !applied {
		errorf(c, overlapping, "L0752", "`-migrate` cannot move a record's attributes while an earlier spelling is written inside them; move the outer ones by hand")
		return "", false
	}

	before := ast_dump(&ast)
	defer delete(before)
	again, added := add_loaded_source(c, c.sources[file].path, transmute([]u8)strings.clone(migrated))
	same := false
	if added {
		again_tokens := lex(c, again)
		defer delete(again_tokens)
		again_ast := parse(c, again, again_tokens)
		defer destroy_ast(&again_ast)
		after := ast_dump(&again_ast)
		defer delete(after)
		same = c.error_count == errors && len(again_ast.earlier_spellings) + len(again_ast.earlier_slices) == 0 && before == after
	}
	if !same {
		delete(migrated)
		errorf(c, Span{file = file}, "L0751", "internal migration error: the rewrite would change what this file means")
		return "", false
	}
	return migrated, true
}

// `&mut a[lo:hi]` into `a[mut lo:hi]`, in temporary memory.
@(private)
mutable_slice_edits :: proc(text: string, written: Earlier_Slice) -> []Text_Edit {
	edits := make([dynamic]Text_Edit, context.temp_allocator)
	// `&mut` goes as one word unless a comment sits inside it.
	if strings.trim_space(text[written.amp.hi:written.keyword.lo]) == "" {
		append(&edits, removal(text, Span{written.amp.file, written.amp.lo, written.keyword.hi}))
	} else {
		append(&edits, removal(text, written.amp), removal(text, written.keyword))
	}
	append(&edits, inserted_mut(text, Span{written.amp.file, written.open, written.open}))
	return edits[:]
}

// `mut` where a slice's `[` ends. `a[ lo:hi]`, or a bound on the next line, already has
// the separator it needs after it.
@(private)
inserted_mut :: proc(text: string, at: Span) -> Text_Edit {
	return Text_Edit{at, strings.index_byte(" \t\r\n", text[at.lo]) >= 0 ? "mut" : "mut "}
}

@(private = "file")
migrate_spelling :: proc(c: ^Compiler, file: u32, spelling: Earlier_Spelling, edits: ^[dynamic]Text_Edit) {
	text := c.sources[file].text
	has_keyword := spelling.keyword.hi > spelling.keyword.lo
	has_groups := spelling.groups.hi > spelling.groups.lo
	d := spelling.declaration
	if d == nil {
		errorf(
			c, has_keyword ? spelling.keyword : spelling.groups, "L0752",
			"`-migrate` moves a record's attributes to its declaration, and this record has none",
		)
		add_notef(c, NO_SPAN, "declare the type, `Name :: struct {{ ... }}`, and write the attributes there")
		return
	}

	// The tree holds what is written on the declaration, then what moves.
	moved := make([dynamic]string, context.temp_allocator)
	for attribute in d.attributes {
		if attribute.span.lo > d.names[0].span.lo {
			append(&moved, text[attribute.span.lo:attribute.span.hi])
		}
	}

	// A block comment travels inside an attribute; any other comment has nowhere
	// to go, and a line comment would swallow what follows it. `lex` notes them
	// in source order.
	comments := c.sources[file].comments[:] if has_groups else nil
	for comment in comments {
		if comment.lo >= spelling.groups.hi {
			break
		}
		if comment.lo < spelling.groups.lo {
			continue
		}
		inside := false
		for attribute in d.attributes {
			inside ||= attribute.span.lo <= comment.lo && comment.hi <= attribute.span.hi
		}
		if !inside || strings.has_prefix(text[comment.lo:comment.hi], "//") {
			errorf(c, comment, "L0752", "`-migrate` cannot carry this comment with the attributes around it; move them to the declaration by hand")
			return
		}
	}
	list := strings.join(moved[:], ", ", context.temp_allocator)

	append(edits, attribute_edit(d, list))
	if has_keyword {
		append(edits, removal(text, spelling.keyword))
	}
	if has_groups {
		append(edits, removal(text, spelling.groups))
	}
}

// Takes `span` out with the spaces after it, or, where it ended its line, with
// those before it instead, and with the line if nothing else was on it. A clean
// parse puts a token after `span` and `package` before it, so no scan here runs
// off the text, and the lexer makes every `\r` begin a `\r\n`.
@(private = "file")
removal :: proc(text: string, span: Span) -> Text_Edit {
	is_space :: proc(b: u8) -> bool { return b == ' ' || b == '\t' }
	is_word :: proc(b: u8) -> bool { return b == '_' || b >= 0x80 || (b >= '0' && b <= '9') || (b | 0x20 >= 'a' && b | 0x20 <= 'z') }
	lo, after := span.lo, span.hi
	for is_space(text[after]) {
		after += 1
	}
	if text[after] != '\n' && text[after] != '\r' {
		// `union@(zero=a)where` must not become one word.
		return Text_Edit{Span{span.file, lo, after}, is_word(text[lo - 1]) && is_word(text[after]) ? " " : ""}
	}
	for is_space(text[lo - 1]) {
		lo -= 1
	}
	if text[lo - 1] == '\n' {
		after += text[after] == '\r' ? 2 : 1
	}
	return Text_Edit{Span{span.file, lo, after}, ""}
}
