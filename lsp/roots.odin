// What the server checks for each open document, and how checked diagnostics
// reach the client. A root is one `lokec` input with its own session; every
// session carries every open document as an overlay.
package lsp

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import lokec "../src"

Root :: struct {
	path, key: string, // a package directory, or one file
	session:   lokec.Compilation_Session,
	// Checked as `lokec -doc` checks it, with no entry point: the root package
	// is not named `main`.
	library:   bool,
	dirty:     bool,
	// Its bodies are checked, and `analyze_root` has the rest of the check to do.
	unanalyzed: bool,
	// Named by the client's `roots`, so it stays without an open document.
	project:   bool,
	// The configuration was rejected; `unplaced` holds why, for good.
	unconfigured: bool,
	// Results of the last check, allocated in `result_arena`.
	files:     map[string]File_Result, // by path key
	unplaced:  [dynamic]Lsp_Diagnostic, // shown on the root's open documents
	checked:   map[string]bool, // identities of the diagnostics it had before its analysis
	loaded:    map[string]bool, // path keys of every source the check read
	packages:  map[string]bool, // their directories' path keys
	result_arena: virtual.Arena,
}

File_Result :: struct { path: string, diagnostics: [dynamic]Lsp_Diagnostic }

Lsp_Diagnostic :: struct {
	range:    Range,
	severity: lokec.Severity,
	code, message: string,
	related:  []Related,
	fixes:    []Client_Fix,
	// Found by the whole-program analysis, not the check before it.
	analyzed: bool,
}

Related :: struct { path: string, range: Range, message: string }

// A correction the compiler gave a diagnostic, as edits to the client's files.
Client_Fix :: struct { title: string, edits: []File_Edit }

// Work left for `run_pending_work`.
has_pending_work :: proc(s: ^Server) -> bool {
	if s.phase != .Running { return false }
	return s.layout_dirty || s.publish_due || len(s.pending) > 0 || any_root_dirty(s) || next_unanalyzed_root(s) != nil
}

// One step: assign roots and answer the requests they can, then check one
// dirty root, a requested one first, or publish once none is dirty, or settle an
// interface a request waits for, or analyze one checked root. Results are
// published only when every root was checked since the last edit, which marks
// them all dirty, so a result superseded by a later edit is never shown. What the
// whole-program analyses report follows in a second publication, as they take far
// longer than the rest of a check. True while more steps remain.
run_pending_work :: proc(s: ^Server) -> bool {
	if s.phase != .Running { return false }
	if s.layout_dirty { refresh_roots(s) }
	answer_requests(s)
	root := requested_root(s)
	if root == nil { root = next_dirty_root(s) }
	if root != nil {
		check_root(s, root)
		return true
	}
	if s.publish_due { publish(s) }
	for _, waiting in s.roots {
		if awaits_interface(s, waiting) {
			settle_root_interface(s, waiting)
			return true
		}
	}
	root = next_unanalyzed_root(s)
	if root == nil { return false }
	analyze_root(s, root)
	return true
}

// Assigns each open document its root, creating roots it needs and destroying
// those no document needs any more. A document that the program of another
// open document's own root already loads joins that root, so an imported
// package keeps the collections its application's manifest supplies
// (compiler-guide.md "Projects"). Once no open document has that root as its
// own, the package goes back to its own root.
refresh_roots :: proc(s: ^Server) {
	for path in s.project_roots {
		key := lokec.dir_key(path)
		if s.roots[key] != nil { continue }
		root := create_root(s, path, key)
		root.project = true
		s.roots[root.key] = root
	}
	// What a project root loads decides where its documents belong.
	for _, root in s.roots { if root.project && root.dirty && root.loaded == nil { return } }
	s.layout_dirty = false
	Own :: struct { path, key: string }
	own := make(map[^Document]Own, context.temp_allocator)
	anchored := make(map[string]bool, context.temp_allocator)
	// Open documents declaring `main`, by directory key: each text is lexed
	// once per revision, not once for every other document.
	open_entries := make(map[string]int, context.temp_allocator)
	for _, doc in s.documents {
		if doc.entry_revision != doc.revision { doc.declares, doc.entry_revision = declares_entry(doc.text), doc.revision }
		if doc.declares { open_entries[lokec.path_key(lokec.path_dir(doc.path, context.temp_allocator), context.temp_allocator)] += 1 }
	}
	for _, doc in s.documents {
		path, key := root_of(s, doc, open_entries)
		own[doc] = Own{path, key}
		anchored[key] = true
	}
	for _, doc in s.documents {
		path, key := own[doc].path, own[doc].key
		if importer := importing_root(s, doc, key, anchored); importer != nil {
			doc.root = importer
			continue
		}
		root := s.roots[key]
		if root == nil {
			root = create_root(s, path, key)
			s.roots[root.key] = root
		}
		doc.root = root
	}
	unused := make([dynamic]^Root, context.temp_allocator)
	for _, root in s.roots {
		used := root.project
		for _, doc in s.documents { used ||= doc.root == root }
		// One being analyzed goes at the refresh after.
		if !used && root == s.analyzing { s.layout_dirty = true; continue }
		if !used { append(&unused, root) }
	}
	for root in unused {
		delete_key(&s.roots, root.key)
		destroy_root(root)
		s.publish_due = true
	}
}

// Of the other roots whose last check loaded the document and that are a project
// root or some open document's own, the outermost: one whose own package no other
// candidate loads. Imports are acyclic, so there is one unless two
// applications import the document, and then the first by path.
@(private = "file")
importing_root :: proc(s: ^Server, doc: ^Document, own_key: string, anchored: map[string]bool) -> ^Root {
	best: ^Root
	for _, candidate in s.roots {
		if candidate.key == own_key || !(candidate.project || anchored[candidate.key]) || !candidate.loaded[doc.key] { continue }
		outermost := true
		for _, other in s.roots {
			if other != candidate && other.key != own_key && (other.project || anchored[other.key]) && other.loaded[doc.key] &&
			   (other.packages[candidate.key] || other.loaded[candidate.key]) {
				outermost = false
			}
		}
		if outermost && (best == nil || candidate.key < best.key) { best = candidate }
	}
	return best
}

// A document is checked through its package directory, as `lokec <dir>`
// checks it. A directory where two or more files declare `main` holds separate
// programs, such as `examples/`, so each of its files is its own root.
@(private = "file")
root_of :: proc(s: ^Server, doc: ^Document, open_entries: map[string]int) -> (path, key: string) {
	dir := lokec.canonical_dir(lokec.path_dir(doc.path, context.temp_allocator))
	dir_key := lokec.dir_key(dir)
	entries := open_entries[dir_key]
	for file_key, declares in directory_entries(s, dir) {
		if declares && s.documents[file_key] == nil { entries += 1 }
	}
	if entries >= 2 { return doc.path, doc.key }
	return dir, dir_key
}

// Whether each `.loke` file in `dir` on disk declares `main`, by path key.
// Cached until a document opens, closes, or saves, or the client reports a
// changed file; open documents' own text overrides it.
@(private = "file")
directory_entries :: proc(s: ^Server, dir: string) -> map[string]bool {
	allocator := virtual.arena_allocator(&s.scan_arena)
	if s.scans == nil { s.scans = make(map[string]map[string]bool, allocator) }
	dir_key := lokec.dir_key(dir)
	if cached, found := s.scans[dir_key]; found { return cached }
	entries := make(map[string]bool, allocator)
	infos, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for info in infos {
		if !lokec.is_source_file(info) { continue }
		path := lokec.join_path({dir, info.name}, context.temp_allocator)
		data, err := os.read_entire_file(path, context.temp_allocator)
		entries[lokec.path_key(path, allocator)] = err == nil && declares_entry(string(data))
	}
	s.scans[strings.clone(dir_key, allocator)] = entries
	return entries
}

clear_directory_scans :: proc(s: ^Server) {
	virtual.arena_destroy(&s.scan_arena)
	s.scans = nil
}

// Whether the file declares `main` outside any bracket: the name followed by the
// `:` of a declaration, as the compiler's lexer reads it, so comments and
// literals do not count. Only for grouping files into roots; a `main` inside a
// file-scope `when` is not seen, and the compiler decides what the file means.
declares_entry :: proc(text: string) -> bool {
	tokens := lokec.lex_text(text)
	defer delete(tokens)
	depth := 0
	for token, index in tokens {
		#partial switch token.kind {
		case .Lparen, .Lbracket, .Lbrace:
			depth += 1
		case .Rparen, .Rbracket, .Rbrace:
			depth = max(depth - 1, 0)
		case .Ident:
			if depth == 0 && text[token.lo:token.hi] == "main" && index + 1 < len(tokens) && tokens[index + 1].kind == .Colon {
				return true
			}
		}
	}
	return false
}

@(private = "file")
create_root :: proc(s: ^Server, path, key: string) -> ^Root {
	root := new(Root)
	root.path, root.key = strings.clone(path), strings.clone(key)
	root.dirty = true
	root.library = names_library(s, path)
	if !lokec.init_session(&root.session, s.config) {
		// Every later overlay edit would hide the reason, so keep it now.
		root.unconfigured = true
		collect_results(s, root)
	}
	return root
}

// Whether the package at `path` is named otherwise than `main`, by its first
// file's text; `check_root` corrects a wrong answer.
@(private = "file")
names_library :: proc(s: ^Server, path: string) -> bool {
	file := path
	if !strings.equal_fold(filepath.ext(path), ".loke") {
		infos, _ := os.read_all_directory_by_path(path, context.temp_allocator)
		for info in infos {
			if lokec.is_source_file(info) { file = lokec.join_path({path, info.name}, context.temp_allocator); break }
		}
	}
	text: string
	if doc := s.documents[lokec.path_key(file, context.temp_allocator)]; doc != nil {
		text = doc.text
	} else {
		data, _ := os.read_entire_file(file, context.temp_allocator)
		text = string(data)
	}
	tokens := lokec.lex_text(text)
	defer delete(tokens)
	for token, index in tokens {
		if token.kind == .Package && index + 1 < len(tokens) {
			name := tokens[index + 1]
			return name.kind == .Ident && text[name.lo:name.hi] != "main"
		}
	}
	return false
}

destroy_root :: proc(root: ^Root) {
	lokec.destroy_session(&root.session)
	virtual.arena_destroy(&root.result_arena)
	delete(root.path)
	delete(root.key)
	free(root)
}

next_dirty_root :: proc(s: ^Server) -> ^Root {
	best: ^Root
	for _, root in s.roots {
		if root.dirty && (best == nil || root.key < best.key) { best = root }
	}
	return best
}

// Checks as `lokec <root>` or, for a package not named `main`, `lokec -doc
// <root>` would, reusing the packages that come before the first changed one
// (compiler-architecture.md "Incremental checking"). The first check of a
// root whose name `names_library` got wrong checks again in the right mode. The
// whole-program analyses are left to `analyze_root`. A root stays dirty while it is
// checked, so requests wait, and an edit that arrives abandons the check, which would
// only hold up the one after it.
@(private = "file")
check_root :: proc(s: ^Server, root: ^Root) {
	s.publish_due = true
	// What the program loads decides which documents join this root.
	s.layout_dirty = true
	if root.unconfigured { root.dirty = false; return }
	started := time.now()
	data := Analysis_Poll{s, root, context}
	s.analyzing = root
	defer s.analyzing = nil
	apply_overlays(s, &root.session)
	lokec.check_session_incremental(&root.session, root.path, documentation = root.library, defer_analysis = true, poll = poll_edits, poll_data = &data)
	if name, known := root_package_name(root); known && (name == "main") == root.library && !root.session.compiler.check_abandoned {
		root.library = !root.library
		lokec.check_session_incremental(&root.session, root.path, documentation = root.library, defer_analysis = true, poll = poll_edits, poll_data = &data)
	}
	if root.session.compiler.check_abandoned { root.unanalyzed = false; return }
	root.dirty = false
	root.unanalyzed = root.session.analysis_owed
	collect_results(s, root)
	if !s.watch_files { root.dirty = watch_root(s, root, started) }
}

// Finishes a checked root with the whole-program analyses. Messages are handled
// meanwhile, and requests answered from the snapshot `check_root` left; one that
// outdates the root, or needs another checked, abandons the analysis, and the
// next check of the root starts over.
@(private = "file")
analyze_root :: proc(s: ^Server, root: ^Root) {
	data := Analysis_Poll{s, root, context}
	s.analyzing = root
	defer s.analyzing = nil
	_, finished := lokec.analyze_session(&root.session, poll_messages, &data)
	root.unanalyzed = false
	if !finished {
		root.dirty = true
		return
	}
	s.publish_due = true
	collect_results(s, root, analyzed = true)
}

// Settles what the documentation command shows of an analyzed root, handling
// messages meanwhile as `analyze_root` does. The root stays checked when that
// abandons it, as when nothing waits for the interface any more.
@(private = "file")
settle_root_interface :: proc(s: ^Server, root: ^Root) {
	data := Analysis_Poll{s, root, context}
	s.analyzing = root
	defer s.analyzing = nil
	lokec.settle_interface(&root.session, proc(data: rawptr) -> bool {
		poll := (^Analysis_Poll)(data)
		return poll_messages(data) || !awaits_interface(poll.s, poll.root)
	}, &data)
}

// Handles the messages that arrived while a root is checked. True when one of them
// outdates the check.
@(private = "file")
poll_edits :: proc(data: rawptr) -> bool {
	data := (^Analysis_Poll)(data)
	context = data.ctx
	s := data.s
	edited := s.last_edit
	if s.poll == nil || !s.poll(s) { return false }
	return s.exited || s.phase != .Running || s.last_edit != edited
}

@(private = "file")
Analysis_Poll :: struct { s: ^Server, root: ^Root, ctx: runtime.Context }

// Handles the messages that arrived while a root is analyzed and answers what it
// can. True when the analysis is to be abandoned.
@(private = "file")
poll_messages :: proc(data: rawptr) -> bool {
	data := (^Analysis_Poll)(data)
	// The compiler's allocators are not for the server's data.
	context = data.ctx
	s := data.s
	if s.poll == nil || !s.poll(s) { return false }
	if s.exited || s.phase != .Running || data.root.dirty { return true }
	if s.layout_dirty { refresh_roots(s) }
	// No document uses the root any more, and requests wait until it is gone.
	if s.layout_dirty { return true }
	answer_requests(s)
	// One that needs another root checked does not wait for this one's analysis.
	return requested_root(s) != nil
}

// The open documents' texts, and no others, over the files on disk. They reach a
// session only here, as an overlay expires its snapshot.
@(private = "file")
apply_overlays :: proc(s: ^Server, session: ^lokec.Compilation_Session) {
	closed := make([dynamic]string, context.temp_allocator)
	for key, overlay in session.overlays { if key not_in s.documents { append(&closed, overlay.path) } }
	for path in closed { lokec.remove_session_overlay(session, strings.clone(path, context.temp_allocator)) }
	for key, doc in s.documents {
		if overlay, found := session.overlays[key]; !found || overlay.text != doc.text {
			lokec.set_session_overlay(session, doc.path, doc.text)
		}
	}
}

// What the root's last check read for a file, if it loaded it.
root_text :: proc(root: ^Root, path: string) -> (text: string, loaded: bool) {
	snapshot := lokec.session_snapshot(&root.session) or_return
	file := lokec.query_file(&root.session, snapshot, path) or_return
	source := lokec.query_source(&root.session, snapshot, file) or_return
	return source.text, true
}

next_unanalyzed_root :: proc(s: ^Server) -> ^Root {
	best: ^Root
	for _, root in s.roots {
		if root.unanalyzed && (best == nil || root.key < best.key) { best = root }
	}
	return best
}

@(private = "file")
root_package_name :: proc(root: ^Root) -> (string, bool) {
	c := &root.session.compiler
	if c.root_package == lokec.INVALID_PACKAGE { return "", false }
	pkg := lokec.package_of(c, c.root_package)
	if pkg == nil { return "", false }
	name := lokec.identifier_text(c, pkg.name)
	return name, name != ""
}

// Copies the checked diagnostics out of the snapshot, positioned for the
// client. A diagnostic `lokec` would print once is kept once. With `analyzed`,
// the analysis has added to what the last call collected.
@(private = "file")
collect_results :: proc(s: ^Server, root: ^Root, analyzed := false) {
	before := make(map[string]bool, context.temp_allocator)
	if analyzed { for identity in root.checked { before[strings.clone(identity, context.temp_allocator)] = true } }
	virtual.arena_destroy(&root.result_arena)
	allocator := virtual.arena_allocator(&root.result_arena)
	root.files = make(map[string]File_Result, allocator)
	root.unplaced = make([dynamic]Lsp_Diagnostic, allocator)
	root.checked = make(map[string]bool, allocator)
	root.loaded = make(map[string]bool, allocator)
	root.packages = make(map[string]bool, allocator)
	snapshot, ok := lokec.session_snapshot(&root.session)
	if !ok { return }
	for file := u32(0); ; file += 1 {
		source := lokec.query_source(&root.session, snapshot, file) or_break
		root.loaded[lokec.path_key(source.path, allocator)] = true
		root.packages[lokec.path_key(lokec.path_dir(source.path, context.temp_allocator), allocator)] = true
	}
	diagnostics, _ := lokec.query_diagnostics(&root.session, snapshot)
	seen := make(map[string]bool, context.temp_allocator)
	for d in diagnostics {
		span := d.location.span
		// Notes are part of a diagnostic: two checks can report one error with
		// different declarations behind it.
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, "%v|%d:%d:%d|%s|%s|%s", d.severity, span.file, span.lo, span.hi, d.code, d.message, d.label)
		for note in d.notes { fmt.sbprintf(&b, "|%d:%d:%d|%s", note.location.span.file, note.location.span.lo, note.location.span.hi, note.message) }
		identity := strings.to_string(b)
		if seen[identity] { continue }
		seen[identity] = true
		out := client_diagnostic(s, &root.session, snapshot, d, allocator)
		out.fixes = client_fixes(s, &root.session, snapshot, d.fixes, allocator)
		out.analyzed = analyzed && !before[identity]
		if !out.analyzed { root.checked[strings.clone(identity, allocator)] = true }
		path, range, placed := place(s, &root.session, snapshot, d.location, allocator)
		out.range = range
		if !placed {
			append(&root.unplaced, out)
			continue
		}
		key := lokec.dir_key(path, allocator)
		file, found := &root.files[key]
		if !found {
			root.files[key] = File_Result{path = path, diagnostics = make([dynamic]Lsp_Diagnostic, allocator)}
			file = &root.files[key]
		}
		append(&file.diagnostics, out)
	}
}

// The diagnostic as the client shows it, without its range. Text `lokec`
// prints beside the source line goes into the message; a client without
// related information gets the notes there too.
@(private = "file")
client_diagnostic :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, d: lokec.Query_Diagnostic, allocator := context.allocator) -> Lsp_Diagnostic {
	message := d.message if d.label == "" else fmt.tprintf("%s\n%s", d.message, d.label)
	related := make([dynamic]Related, allocator)
	for note in d.notes {
		path, range, placed := place(s, session, snapshot, note.location, allocator)
		switch {
		case placed && s.related_information:
			append(&related, Related{path, range, strings.clone(note.message, allocator)})
		case placed:
			message = fmt.tprintf("%s\nnote: %s:%d:%d: %s", message, path, range.start.line + 1, range.start.character + 1, note.message)
		case:
			message = fmt.tprintf("%s\nnote: %s", message, note.message)
		}
	}
	return Lsp_Diagnostic{
		severity = d.severity, code = strings.clone(d.code, allocator),
		message = strings.clone(message, allocator), related = related[:],
	}
}

// The corrections that edit nothing of the bundled library.
@(private = "file")
client_fixes :: proc(s: ^Server, session: ^lokec.Compilation_Session, snapshot: lokec.Compilation_Snapshot, fixes: []lokec.Fix, allocator := context.allocator) -> []Client_Fix {
	out := make([dynamic]Client_Fix, 0, len(fixes), allocator)
	next: for fix in fixes {
		edits := make([]File_Edit, len(fix.edits), allocator)
		for edit, index in fix.edits {
			source := lokec.query_source(session, snapshot, edit.span.file) or_continue next
			if source.bundled { continue next }
			path, range := place(s, session, snapshot, lokec.Query_Location{snapshot.id, edit.span}, allocator) or_continue next
			edits[index] = File_Edit{Found_Location{lokec.dir_key(path, allocator), path, edit.span.lo, range}, strings.clone(edit.text, allocator)}
		}
		append(&out, Client_Fix{strings.clone(fix.title, allocator), edits})
	}
	return out[:]
}

// Sends each file whose diagnostics differ from what the client last received,
// and an empty list for each file that no longer has any. A file's list is the
// union over all roots, since an imported package is checked by every root
// that imports it. A list that differs only by lacking what an analysis still to
// run found last is not sent, so that a borrow error does not blink at each edit.
@(private = "file")
publish :: proc(s: ^Server) {
	s.publish_due = false
	wanted := make(map[string]Wanted_File, context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	for _, root in s.roots {
		for key, &file in root.files {
			for &d in file.diagnostics { want_diagnostic(&wanted, &seen, key, file.path, &d) }
		}
		// A project root without a package, such as a misspelled one, has no document
		// of its own, and without it answers about every other lack its uses.
		_, named := root_package_name(root)
		failed := root.project && !named
		for &d in root.unplaced {
			for _, doc in s.documents {
				if failed || doc.root == root { want_diagnostic(&wanted, &seen, doc.key, doc.path, &d) }
			}
		}
	}

	keys := make([dynamic]string, context.temp_allocator)
	for key in wanted { append(&keys, key) }
	for key in s.published { if key not_in wanted { append(&keys, key) } }
	slice.sort(keys[:])
	for key in keys {
		entry, want := wanted[key]
		previous, had := s.published[key]
		doc := s.documents[key]
		if had && previous.analyzed && awaits_analysis(s, key) && (!want || previous.uri == uri_for(s, key, entry.path)) &&
		   previous.checked == checked_signature(entry.diagnostics[:]) { continue }
		if !want {
			send_diagnostics(s, previous.uri, doc if doc != nil && doc.uri == previous.uri else nil, nil)
			forget_published(s, key)
			continue
		}
		uri := uri_for(s, key, entry.path)
		// Roots are visited in map order, so ties are broken by content.
		slice.sort_by(entry.diagnostics[:], proc(a, b: Wanted_Diagnostic) -> bool {
			if a.d.range.start.line != b.d.range.start.line { return a.d.range.start.line < b.d.range.start.line }
			if a.d.range.start.character != b.d.range.start.character { return a.d.range.start.character < b.d.range.start.character }
			return a.identity < b.identity
		})
		diagnostics := make([]^Lsp_Diagnostic, len(entry.diagnostics), context.temp_allocator)
		for wanted_diagnostic, index in entry.diagnostics { diagnostics[index] = wanted_diagnostic.d }
		params := diagnostics_params(s, uri, doc, diagnostics)
		if had && previous.uri == uri && previous.params == params { continue }
		// The client opened the file under its own spelling of the URI after
		// diagnostics went out under ours.
		if had && previous.uri != uri { send_diagnostics(s, previous.uri, nil, nil) }
		send_notification(s, "textDocument/publishDiagnostics", params)
		forget_published(s, key)
		analyzed := false
		for d in diagnostics { analyzed ||= d.analyzed }
		s.published[strings.clone(key)] = Published{strings.clone(uri), strings.clone(params), strings.clone(checked_signature(entry.diagnostics[:])), analyzed}
	}
}

// Whether a root that loads the file has its analysis still to run.
@(private = "file")
awaits_analysis :: proc(s: ^Server, key: string) -> bool {
	for _, root in s.roots { if root.unanalyzed && root.loaded[key] { return true } }
	return false
}

// The diagnostics a check finds before its analysis, apart from where they are,
// which an edit above them changes.
@(private = "file")
checked_signature :: proc(diagnostics: []Wanted_Diagnostic) -> string {
	lines := make([dynamic]string, context.temp_allocator)
	for entry in diagnostics {
		if !entry.d.analyzed { append(&lines, fmt.tprintf("%v|%s|%s", entry.d.severity, entry.d.code, first_line(entry.d.message))) }
	}
	slice.sort(lines[:])
	return strings.join(lines[:], "\n", context.temp_allocator)
}

@(private = "file")
Wanted_File :: struct { path: string, diagnostics: [dynamic]Wanted_Diagnostic }

// A diagnostic with its identity, kept to order those at one position.
@(private = "file")
Wanted_Diagnostic :: struct { d: ^Lsp_Diagnostic, identity: string }

// Two roots that import one package both report its diagnostics; the client
// gets each once.
@(private = "file")
want_diagnostic :: proc(wanted: ^map[string]Wanted_File, seen: ^map[string]bool, key, path: string, d: ^Lsp_Diagnostic) {
	identity := diagnostic_identity(key, d)
	if seen[identity] { return }
	seen[identity] = true
	entry, found := &wanted[key]
	if !found {
		wanted[key] = Wanted_File{path, make([dynamic]Wanted_Diagnostic, context.temp_allocator)}
		entry = &wanted[key]
	}
	append(&entry.diagnostics, Wanted_Diagnostic{d, identity})
}

// What makes a published diagnostic distinct, its related locations included.
diagnostic_identity :: proc(key: string, d: ^Lsp_Diagnostic) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(
		&b, "%s|%d:%d-%d:%d|%v|%s|%s", key, d.range.start.line, d.range.start.character,
		d.range.end.line, d.range.end.character, d.severity, d.code, d.message,
	)
	for related in d.related {
		fmt.sbprintf(&b, "|%s|%d:%d-%d:%d|%s", lokec.dir_key(related.path), related.range.start.line, related.range.start.character, related.range.end.line, related.range.end.character, related.message)
	}
	return strings.to_string(b)
}

@(private = "file")
forget_published :: proc(s: ^Server, key: string) {
	if key in s.published {
		destroy_published(delete_key(&s.published, key))
	}
}

destroy_published :: proc(key: string, published: Published) {
	delete(key)
	delete(published.uri)
	delete(published.params)
	delete(published.checked)
}

@(private = "file")
send_diagnostics :: proc(s: ^Server, uri: string, doc: ^Document, diagnostics: []^Lsp_Diagnostic) {
	send_notification(s, "textDocument/publishDiagnostics", diagnostics_params(s, uri, doc, diagnostics))
}

// `PublishDiagnosticsParams`, with the version of the open document the
// diagnostics were computed from.
@(private = "file")
diagnostics_params :: proc(s: ^Server, uri: string, doc: ^Document, diagnostics: []^Lsp_Diagnostic) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"uri":`)
	write_json_string(&b, uri)
	if doc != nil { fmt.sbprintf(&b, `,"version":%d`, doc.version) }
	strings.write_string(&b, `,"diagnostics":[`)
	for d, index in diagnostics {
		if index > 0 { strings.write_byte(&b, ',') }
		write_diagnostic(s, &b, d)
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

// One `Diagnostic`.
write_diagnostic :: proc(s: ^Server, b: ^strings.Builder, d: ^Lsp_Diagnostic) {
	strings.write_string(b, `{"range":`)
	write_range(b, d.range)
	fmt.sbprintf(b, `,"severity":%d,"code":`, d.severity == .Error ? 1 : 2)
	write_json_string(b, d.code)
	strings.write_string(b, `,"source":"lokec","message":`)
	write_json_string(b, d.message)
	if len(d.related) > 0 {
		strings.write_string(b, `,"relatedInformation":[`)
		for note, slot in d.related {
			if slot > 0 { strings.write_byte(b, ',') }
			strings.write_string(b, `{"location":{"uri":`)
			write_json_string(b, uri_for(s, lokec.dir_key(note.path), note.path))
			strings.write_string(b, `,"range":`)
			write_range(b, note.range)
			strings.write_string(b, `},"message":`)
			write_json_string(b, note.message)
			strings.write_byte(b, '}')
		}
		strings.write_byte(b, ']')
	}
	strings.write_byte(b, '}')
}
