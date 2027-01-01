package lokec

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

_ :: fmt

// What each kind of correction writes. Whether it takes its diagnostic away is
// `every_correction_corrects`'s to say.
@(test)
corrections_edit_the_source :: proc(t: ^testing.T) {
	Case :: struct { title, before, after: string }
	cases := []Case{
		{"Write `count`", "main :: proc() { count := 1; _ = coutn; }", "main :: proc() { count := 1; _ = count; }"},
		{"Write `width`", "S :: struct { width: int }\nmain :: proc() { s := S{widht = 1}; }", "S :: struct { width: int }\nmain :: proc() { s := S{width = 1}; }"},
		{"Write `self.n`", "S :: struct { n: int }\nimpl S { get :: proc(self: ^) -> int { return n; } }", "S :: struct { n: int }\nimpl S { get :: proc(self: ^) -> int { return self.n; } }"},
		{"Write `Color.Red`", "Color :: enum { Red, Green }\nmain :: proc() { c := Red; }", "Color :: enum { Red, Green }\nmain :: proc() { c := Color.Red; }"},
		{"Write `0 ..< n`", "main :: proc() { n := 3; foreach (i in n) { } }", "main :: proc() { n := 3; foreach (i in 0 ..< n) { } }"},
		{"Write `xs.len()`", "main :: proc() { xs := [1]int{1}; foreach (i in 0 ..< xs) { } }", "main :: proc() { xs := [1]int{1}; foreach (i in 0 ..< xs.len()) { } }"},
		{"Write `S.make`", "S :: struct { }\nimpl S { make :: proc() { } }\nmain :: proc() { s := S{}; s.make(); }", "S :: struct { }\nimpl S { make :: proc() { } }\nmain :: proc() { s := S{}; S.make(); }"},
		{"Write `.circle`", "U :: union { circle: int }\nmain :: proc() { u := U.circle(1); switch (u) { case U.circle(r): } }", "U :: union { circle: int }\nmain :: proc() { u := U.circle(1); switch (u) { case .circle(r): } }"},
		{"Write `f()`", "f :: proc() { }\nmain :: proc() { f; }", "f :: proc() { }\nmain :: proc() { f(); }"},
		{
			"Add the missing case",
			"main :: proc() {\n\tn := 1;\n\tswitch (n) {\n\tcase 1:\n\t}\n}",
			"main :: proc() {\n\tn := 1;\n\tswitch (n) {\n\tcase 1:\n\tcase:\n\t}\n}",
		},
		{"Declare `total`", "main :: proc() {\n\ttotal = 1;\n}", "main :: proc() {\n\ttotal := 1;\n}"},
		{"Write `i32(a + b)`", "main :: proc() { a, b := 1, 2; c: i32 = a + b; }", "main :: proc() { a, b := 1, 2; c: i32 = i32(a + b); }"},
		{"Write `int(1.5)`", "main :: proc() { c: int = 1.5; }", "main :: proc() { c: int = int(1.5); }"},
		{"Write `inout n`", "f :: proc(n: inout int) { n += 1; }\nmain :: proc() { n := 1; f(n); }", "f :: proc(n: inout int) { n += 1; }\nmain :: proc() { n := 1; f(inout n); }"},
		{"Write `n != 0`", "main :: proc() { n := 1; if (n) { } }", "main :: proc() { n := 1; if (n != 0) { } }"},
		{"Slice with `mut`", "f :: proc(s: []mut int) { }\nmain :: proc() { a := [2]int{1, 2}; f(a[:]); }", "f :: proc(s: []mut int) { }\nmain :: proc() { a := [2]int{1, 2}; f(a[mut :]); }"},
		{"Write `{}`", "main :: proc() { s: []int = nil; }", "main :: proc() { s: []int = {}; }"},
		{"Write `\"a\"`", "main :: proc() { s: string_view = 'a'; }", "main :: proc() { s: string_view = \"a\"; }"},
		{"Write `'a'`", "main :: proc() { r: rune = \"a\"; }", "main :: proc() { r: rune = 'a'; }"},
		{"Discard the result with `_ =`", "@(require_results) f :: proc() -> int { return 1; }\nmain :: proc() { f(); }", "@(require_results) f :: proc() -> int { return 1; }\nmain :: proc() { _ = f(); }"},
		{"Write `true`", "main :: proc() { b := True; }", "main :: proc() { b := true; }"},
		{
			"Add the missing cases",
			"E :: enum { A, B, C }\nmain :: proc() {\n\te := E.A;\n\tswitch (e) {\n\tcase .A:\n\t\te = .B;\n\t}\n}",
			"E :: enum { A, B, C }\nmain :: proc() {\n\te := E.A;\n\tswitch (e) {\n\tcase .A:\n\t\te = .B;\n\tcase .B:\n\tcase .C:\n\t}\n}",
		},
		{"Write `or_else`", "f :: proc(x: int) -> int { return x??0; }", "f :: proc(x: int) -> int { return x or_else 0; }"},
		{"Write `or_else`", "f :: proc(x: int) -> int { return x ?? 0; }", "f :: proc(x: int) -> int { return x or_else 0; }"},
		{"Write `0.5`", "f :: proc() -> f64 { return.5; }", "f :: proc() -> f64 { return 0.5; }"},
		{"Write the missing `;`", "main :: proc() {\n\ta := 1 // one\n\ta = 2;\n}", "main :: proc() {\n\ta := 1; // one\n\ta = 2;\n}"},
		{"Write `x := ...`", "main :: proc() { var x = 1; }", "main :: proc() { x := 1; }"},
		{"Remove `let`", "main :: proc() { let x: int = 1; }", "main :: proc() { x: int = 1; }"},
		{"Write `for`", "main :: proc() { while (true) { } }", "main :: proc() { for (true) { } }"},
		{"Write `for (;;)`", "main :: proc() { loop { } }", "main :: proc() { for (;;) { } }"},
		{"Write `foreach`", "main :: proc() { xs := [1]int{1}; for (x in xs) { } }", "main :: proc() { xs := [1]int{1}; foreach (x in xs) { } }"},
		{"Write `+= 1`", "main :: proc() { x := 1; x++; }", "main :: proc() { x := 1; x += 1; }"},
		{"Write `.`", "main :: proc() { p->x = 1; }", "main :: proc() { p.x = 1; }"},
		{"Compare with `==`", "main :: proc() { a := 1; if (a = 2) { } }", "main :: proc() { a := 1; if (a == 2) { } }"},
		{"Write `!( in )`", "main :: proc() { if (a not in b) { } }", "main :: proc() { if (!(a in b)) { } }"},
		{"Write `x := ...`", "main :: proc() { let mut x = 1; }", "main :: proc() { x := 1; }"},
		{"Remove `mut`", "main :: proc() { mut x := 1; }", "main :: proc() { x := 1; }"},
		{"Write `foreach (...)`", "main :: proc() { for i in 0..<3 { } }", "main :: proc() { foreach (i in 0..<3) { } }"},
		{"Write `foreach`", "main :: proc() { m: map[int]int = {}; for (k, v in m) { } }", "main :: proc() { m: map[int]int = {}; foreach (k, v in m) { } }"},
		{"Put the header in parentheses", "main :: proc() { a := 1; if a == 2 { } }", "main :: proc() { a := 1; if (a == 2) { } }"},
		{"Put the body in braces", "main :: proc() { a := 1; if (a == 2) a = 3; }", "main :: proc() { a := 1; if (a == 2) { a = 3; } }"},
		{"Write `=`", "S :: struct { a, b: int }\nmain :: proc() { s := S{a: 1, b : 2}; }", "S :: struct { a, b: int }\nmain :: proc() { s := S{a = 1, b = 2}; }"},
		{"Write `impl C`", "C :: struct { }\nimpl Shape for C { }", "C :: struct { }\nimpl C { }"},
		{"Write `($T: type)`", "P :: struct<A, B> { a: A, b: B }", "P :: struct($A, $B: type) { a: A, b: B }"},
		{"Write `($T: type)`", "P :: struct(A: type) { a: A }", "P :: struct($A: type) { a: A }"},
		{"Bind it with `$`", "P :: struct($A: type) { a: A }\nimpl P(A) { }", "P :: struct($A: type) { a: A }\nimpl P($A) { }"},
		{"Write `$` where the parameter is first named", "f :: proc<T>(xs: []T, x: T) { }", "f :: proc(xs: []$T, x: T) { }"},
		{"Write `@(public)`", "pub f :: proc() { }", "@(public) f :: proc() { }"},
		{"Write `+= 1`", "main :: proc() { x := 1; ++x; }", "main :: proc() { x := 1; x += 1; }"},
		{"Write its type", "f :: proc(s: []int) { }\nmain :: proc() { f({1, 2}); }", "f :: proc(s: []int) { }\nmain :: proc() { f([]int{1, 2}); }"},
		{"Remove `!`", "main :: proc() { assert!(true); }", "main :: proc() { assert(true); }"},
		{"Remove `break`", "main :: proc() { a := 1; switch (a) { case 1: a = 2; break; } }", "main :: proc() { a := 1; switch (a) { case 1: a = 2;  } }"},
		{"Borrow with `&mut`", "f :: proc(p: ^mut int) { }\nmain :: proc() { a := 1; f(&a); }", "f :: proc(p: ^mut int) { }\nmain :: proc() { a := 1; f(&mut a); }"},
		{"Write `mut` inside the brackets", "main :: proc() { b := &mut a[1:2]; }", "main :: proc() { b := a[mut 1:2]; }"},
	}
	for entry in cases {
		p: Checked
		source := strings.concatenate({"package main;\n", entry.before, "\n"}, context.temp_allocator)
		check_source(&p, source)
		defer destroy_checked(&p)
		offered := false
		for d in p.c.diagnostics {
			for fix in d.fixes {
				if fix.title != entry.title { continue }
				offered = true
				text, _, _ := apply_edits(source, fix.edits)
				defer delete(text)
				testing.expect_value(t, strings.trim_space(strings.trim_prefix(text, "package main;")), entry.after)
			}
		}
		testing.expectf(t, offered == (entry.after != ""), "%s: %q offers `%s`: %v", len(p.c.diagnostics) > 0 ? p.c.diagnostics[0].message : "no diagnostic", entry.before, entry.title, offered)
	}
}

// How many of a snapshot's diagnostics say the same as `d`, wherever they are.
@(private = "file")
repeats :: proc(diagnostics: []Diagnostic, d: Diagnostic) -> (count: int) {
	for other in diagnostics { count += int(other.code == d.code && other.message == d.message) }
	return
}

// The program `from` checked, with the fix's edits, as `into`'s overlays. False when two
// of them overlap.
@(private = "file")
make_edits :: proc(from, into: ^Compilation_Session, fix: Fix) -> bool {
	for source, file in from.compiler.sources {
		edits := make([dynamic]Text_Edit, context.temp_allocator)
		for edit in fix.edits { if int(edit.span.file) == file { append(&edits, edit) } }
		if len(edits) == 0 { continue }
		text, _ := apply_edits(source.text, edits[:]) or_return
		defer delete(text)
		set_session_overlay(into, source.path, text)
	}
	return true
}

@(private = "file")
input_config :: proc(base: string) -> Compilation_Config {
	config := DEFAULT_COMPILATION_CONFIG
	flags, _ := os.read_entire_file(strings.concatenate({base, ".flags"}, context.temp_allocator), context.temp_allocator)
	defines := make([dynamic]string, context.temp_allocator)
	collections := make([dynamic]string, context.temp_allocator)
	lines := strings.fields(string(flags), context.temp_allocator)
	for line, index in lines {
		switch {
		case strings.has_prefix(line, "-define:"): append(&defines, line[len("-define:"):])
		case line == "-collection" && index + 1 < len(lines): append(&collections, lines[index + 1])
		case line == "-copy-cost=off": config.copy_cost_enabled = false
		case line == "-copy-cost=1": config.copy_cost_threshold = 1
		case line == "-build-mode=test": config.build_mode = .Test
		case line == "-build-mode=obj": config.build_mode = .Obj
		}
	}
	config.defines, config.collections = defines[:], collections[:]
	return config
}

// Every correction offered in the error corpora takes its diagnostic away. With
// `-define:LOKE_SHOW_CORRECTIONS=true` it lists them, each with the errors it leads to.
@(test)
every_correction_corrects :: proc(t: ^testing.T) {
	offered := 0
	for pattern in ([]string{"tests/err/*", "tests/syntax_err/*", "tests/pkg_err/*"}) {
		paths := corpus(t, strings.concatenate({pattern, ".expected"}, context.temp_allocator))
		defer delete_corpus(paths)
		for expected in paths {
			base := strings.trim_suffix(expected, ".expected")
			input := base if os.is_dir(base) else strings.concatenate({base, ".loke"}, context.temp_allocator)
			offered += check_corrections(t, input, input_config(base))
			free_all(context.temp_allocator)
		}
	}
	testing.expectf(t, offered > 100, "the corpora offer %d corrections", offered)
}

@(private = "file")
check_corrections :: proc(t: ^testing.T, input: string, config: Compilation_Config) -> (offered: int) {
	s: Compilation_Session
	defer destroy_session(&s)
	if !init_session(&s, config) { return 0 }
	check_session(&s, input)
	for diagnostic in s.compiler.diagnostics {
		for fix in diagnostic.fixes {
			offered += 1
			edited: Compilation_Session
			defer destroy_session(&edited)
			init_session(&edited, config)
			if !testing.expectf(t, make_edits(&s, &edited, fix), "%s: the edits of `%s` overlap", input, fix.title) { continue }
			check_session(&edited, input)
			before, after := s.compiler.diagnostics[:], edited.compiler.diagnostics[:]
			line, _ := line_col(&s.compiler.sources[diagnostic.span.file], diagnostic.span.lo)
			testing.expectf(
				t, repeats(after, diagnostic) < repeats(before, diagnostic),
				"%s:%d: `%s` leaves %s: %s", input, line, fix.title, diagnostic.code, diagnostic.message,
			)
			when #config(LOKE_SHOW_CORRECTIONS, false) {
				fmt.eprintfln("FIX %s:%d %s %q", input, line, diagnostic.code, fix.title)
				for d in after {
					if d.span.file != NO_FILE && repeats(after, d) > repeats(before, d) {
						at, _ := line_col(&edited.compiler.sources[d.span.file], d.span.lo)
						fmt.eprintfln("    now %s:%d %s | %s", d.code, at, d.message, strings.split_lines(edited.compiler.sources[d.span.file].text, context.temp_allocator)[at - 1])
					}
				}
			}
		}
	}
	return
}
