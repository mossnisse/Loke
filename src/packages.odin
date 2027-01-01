// Package discovery and the program-level fixed point. Package state grows
// monotonically while imports and `when` selections settle.
package lokec

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// Loads, discovers, and checks one program in dependency order. True when every
// body was checked, and no poll abandoned that, which leaves the program to `finish_program_analysis`.
compile_program :: proc(c: ^Compiler, input: string) -> bool {
	init_semantic_stores(c)
	// Runtime types must exist before user signatures are resolved.
	load_runtime_bootstrap(c)
	root, loaded := load_root_package(c, input)
	if !loaded {
		return false
	}
	c.root_package = root
	// Selected providers are build dependencies even without source imports.
	collect_source_provider_defaults(c, root)
	load_provider_packages(c)

	k := Checker{c = c}
	// If file-scope selection cannot add an import or a `parallel` dependency,
	// discovery needs no semantic preparation. Checking each dependency, its
	// own selection included, before its dependents gives checkpoints a boundary
	// with no references back into a later package.
	_ = discover_imports(c)
	order := package_order(c) or_return
	c.static_graph = static_package_graph(c)
	if c.static_graph {
		check_static_packages(&k, order, 0)
		return !c.check_abandoned
	}
	for {
		for id in order {
			prepare_package(&k, id)
		}
		changed := false
		for id in order {
			if activate_when_items(&k, package_of(c, id)) {
				changed = true
			}
		}
		for index in 1 ..< len(c.packages) {
			rebuild_active_items(c, c.packages[index])
		}
		if discover_imports(c) {
			changed = true
		}
		order = package_order(c) or_return
		if !changed {
			break
		}
	}

	// The last unchanged round left every active view current. All at once, as a
	// condition may wait on what another package's stalled branch holds.
	report_stalled_whens(&k, c.packages[1:])
	// Bodies wait until selections and imports are stable.
	for id in order {
		check_package_bodies(&k, id)
		if c.check_abandoned {
			return false
		}
		check_pending_impl_instances(&k)
	}
	return true
}

// A file-scope `when` changes the package graph only if it selects an `import`
// or a `parallel` (hence `core:thread`); one selecting declarations settles with
// its own package.
@(private = "file")
static_package_graph :: proc(c: ^Compiler) -> bool {
	if any_provider_selected(c) {
		return false
	}
	for pkg in c.packages[1:] {
		if pkg.has_pending_whens && package_when_holds_dependency(pkg) {
			return false
		}
	}
	return true
}

package_when_holds_dependency :: proc(pkg: ^Package) -> bool {
	for file in pkg.files {
		if when_holds_dependency(file) {
			return true
		}
	}
	return false
}

// Whether a file-scope `when` not settled yet holds an `import` or an implied dependency.
@(private)
when_holds_dependency :: proc(file: ^File) -> bool {
	for v in file_pending_whens(file) {
		for offsets in file.implied {
			if _, holds := first_offset_within(offsets, v.span); holds {
				return true
			}
		}
		for imported in file.imports {
			if imported.span.lo >= v.span.lo && imported.span.lo < v.span.hi {
				return true
			}
		}
	}
	return false
}

@(private)
check_static_packages :: proc(k: ^Checker, order: []Package_Id, start: int) {
	for index in start ..< len(order) {
		if check_abandoned(k.c) {
			return
		}
		if k.c.package_cache != nil && k.c.error_count == 0 {
			cache_package_checkpoint(k.c, index)
		}
		id := order[index]
		prepare_package(k, id)
		// The package's own selection fixed point. Every package it imports is
		// already settled, and no branch adds an import.
		for activate_when_items(k, package_of(k.c, id)) {
			rebuild_active_items(k.c, package_of(k.c, id))
			prepare_package(k, id)
		}
		report_stalled_whens(k, {package_of(k.c, id)})
		check_package_bodies(k, id)
		if k.c.check_abandoned {
			return
		}
		check_pending_impl_instances(k)
		// A checkpoint holds the list, not what is out of it.
		release_held_diagnostics(k.c)
	}
}

// The whole-program analyses that follow checking every body. The emission
// boundary requires the completion fact this records.
finish_program_analysis :: proc(k: ^Checker) -> bool {
	// What an analysis asks of a body takes every report made while checking it.
	release_held_diagnostics(k.c)
	if !analyze_program_provenance(k) { return false }
	resolve_provider_factories(k)
	k.c.program_analyzed = true
	return true
}

// ------------------------------------------------------------------ loading --

// Uses ordinary collection loading so an explicit import reuses this package.
load_runtime_bootstrap :: proc(c: ^Compiler) -> (Package_Id, bool) {
	root, registered := c.collections["base"]
	if !registered {
		return INVALID_PACKAGE, false // reported at the first import that needs it
	}
	return load_package_dir(c, strings.concatenate({root, "/runtime"}, context.temp_allocator), STD_RUNTIME, NO_SPAN)
}

// Directory roots include their direct `.loke` files; file roots stand alone.
@(private = "file")
load_root_package :: proc(c: ^Compiler, input: string) -> (Package_Id, bool) {
	if is_source_directory(c, input) {
		c.root_dir = strings.clone(canonical_dir(input), c.semantic_allocator)
		return load_package_dir(c, input, "", NO_SPAN)
	}
	c.root_dir = strings.clone(canonical_dir(path_dir(input, context.temp_allocator)), c.semantic_allocator)
	file, ok := parse_file(c, input)
	if !ok {
		return INVALID_PACKAGE, false
	}
	id := new_package(c, file.package_name, "")
	add_package_file(c, id, file)
	activate_loaded_items(c, package_of(c, id))
	// A sibling importing `.` must reuse this package.
	c.package_by_dir[dir_key(c.root_dir, c.semantic_allocator)] = id
	return id, true
}

// `written` is only for diagnostics; directory identity supplies the key. An
// `optional` package may be absent, which is then no error: a directory that is
// missing or holds no source.
load_package_dir :: proc(c: ^Compiler, dir: string, written: string, at: Span, optional := false) -> (Package_Id, bool) {
	canonical := canonical_dir(dir)
	if existing, found := c.package_by_dir[dir_key(canonical)]; found {
		return existing, true
	}
	if !is_source_directory(c, canonical) {
		if !optional {
			note_missing_package(c, canonical)
			errorf(c, at, "L0327", "cannot find package `%s`", written == "" ? dir : written)
			note_missing_import(c, written, at)
		}
		return INVALID_PACKAGE, false
	}
	mark, errors := len(c.diagnostics), c.error_count
	paths := package_sources(c, canonical)
	if len(paths) == 0 && c.error_count == errors {
		if !optional {
			note_missing_package(c, canonical)
			errorf(c, at, "L0327", "package `%s` holds no `.loke` files", written == "" ? dir : written)
		}
		return INVALID_PACKAGE, false
	}

	files := make([dynamic]^File, 0, len(paths), context.temp_allocator)
	for path in paths {
		file, ok := parse_file(c, path)
		if !ok {
			continue
		}
		append(&files, file)
	}
	if len(files) == 0 {
		// Each file's own error is enough, however many imports lead here. It is no
		// entry of `package_by_dir`, so a corrected package can be loaded.
		if slice.contains(c.missing_packages[:], canonical) {
			truncate_diagnostics(c, mark)
		} else {
			note_missing_package(c, canonical)
		}
		return INVALID_PACKAGE, false
	}

	// A file with no `package` clause has been reported, and names nothing.
	established := files[0]
	for file in files {
		if file.package_name != "" {
			established = file
			break
		}
	}
	id := new_package(c, established.package_name, package_key(c, canonical))
	c.package_by_dir[dir_key(canonical, c.semantic_allocator)] = id
	pkg := package_of(c, id)
	for file in files {
		if file.package_name != "" && file.package_name != established.package_name {
			errorf(
				c,
				file.package_span,
				"L0328",
				"package `%s` does not match `%s`",
				file.package_name,
				established.package_name,
			)
			add_notef(c, established.package_span, "the package was established here")
		}
		append(&pkg.files, file)
	}
	// Let the current discovery pass see this package's imports.
	activate_loaded_items(c, pkg)
	return id, true
}

@(private = "file")
note_missing_package :: proc(c: ^Compiler, dir: string) {
	if c.missing_packages == nil { c.missing_packages = make([dynamic]string, c.semantic_allocator) }
	append(&c.missing_packages, strings.clone(dir, c.semantic_allocator))
}

// `input` as a list of files. Listed as a package's sources are, never as a
// pattern, so a directory name holding `[` or `*` is only a name.
input_sources :: proc(c: ^Compiler, input: string) -> []string {
	if os.is_dir(input) {
		return package_sources(c, input)
	}
	paths := make([]string, 1, context.temp_allocator)
	paths[0] = input
	return paths
}

// Whether a directory entry is a source file a package directory loads. One Windows
// would not open, to say what it is, counts: reading it reports why, where passing it
// over would build the package without it.
is_source_file :: proc(entry: os.File_Info) -> bool {
	return (entry.type == .Regular || entry.type == .Undetermined) && strings.equal_fold(filepath.ext(entry.name), ".loke")
}

// Direct `.loke` files, sorted for deterministic package order. Reports a directory
// that is there and cannot be listed.
@(private)
package_sources :: proc(c: ^Compiler, dir: string) -> []string {
	overlays := compiler_overlays(c)
	entries, err := list_directory(dir)
	if err != nil && os.exists(dir) {
		errorf(c, NO_SPAN, "L0001", "cannot read directory `%s`: %s", dir, os.error_string(err))
	}
	paths := make([dynamic]string, 0, len(entries), c.semantic_allocator)
	// An overlay of a listed file replaces its text; it adds no second path.
	// One at a directory's path names no file (`is_source_directory`).
	seen := make(map[string]bool, context.temp_allocator)
	for entry in entries {
		source := is_source_file(entry)
		if source {
			append(&paths, strings.clone(entry.fullpath, c.semantic_allocator))
		}
		if len(overlays) > 0 && (source || entry.type == .Directory) {
			seen[path_key(entry.fullpath)] = true
		}
	}
	if len(overlays) > 0 {
		key := path_key(dir)
		for path, overlay in overlays {
			if !seen[path] && overlay.dir == key {
				append(&paths, strings.clone(overlay.path, c.semantic_allocator))
			}
		}
	}
	// By name: listed paths end `\name` on Windows, unsaved ones `/name`, and
	// the separator must not put unsaved files first.
	slice.sort_by(paths[:], proc(a, b: string) -> bool { return filepath.base(a) < filepath.base(b) })
	return paths[:]
}

@(private = "file")
parse_file :: proc(c: ^Compiler, path: string) -> (^File, bool) {
	index, loaded := load_source(c, path)
	if !loaded {
		return nil, false
	}
	file := parse_loaded_source(c, index)
	append(&c.parsed_files, file)
	return file, true
}

@(private)
parse_loaded_source :: proc(c: ^Compiler, index: u32) -> ^File {
	tokens := lex(c, index)
	defer delete(tokens)
	// Incremental syntax joins the checkpointed arena; batch files own theirs.
	syntax: mem.Allocator
	if c.package_cache != nil { syntax = c.semantic_allocator }
	file := new(File, syntax if syntax.procedure != nil else context.allocator)
	file^ = parse(c, index, tokens, syntax)
	return file
}

// ---------------------------------------------------------------- discovery --

// Binds active imports and reports whether the graph grew.
@(private)
discover_imports :: proc(c: ^Compiler) -> bool {
	changed := false
	for index := 1; index < len(c.packages); index += 1 {
		id := Package_Id(index)
		for file in package_of(c, id).files[:] {
			for kind in Implied_Dependency {
				if kind in file.implied_bound {
					continue
				}
				if use, selected := selected_implied_use(c, file, kind); selected {
					file.implied_bound += {kind}
					changed = true
					bind_implied_edge(c, id, IMPLIED_PACKAGES[kind], use)
				}
			}
			for item in file.active_items {
				imported, is_import := item.(^Item_Import)
				if !is_import || imported.bound {
					continue
				}
				imported.bound = true
				changed = true
				bind_import_edge(c, id, file, imported)
			}
		}
	}
	return changed
}

@(private = "file")
bind_import_edge :: proc(c: ^Compiler, id: Package_Id, file: ^File, imported: ^Item_Import) {
	if imported.has_error {
		return // the parser found no path
	}
	path, decoded := decode_string_literal(imported.path, false, c.semantic_allocator)
	if !decoded || path == "" {
		errorf(c, imported.span, "L0329", decoded ? "an import path cannot be empty" : "this import path is not a string")
		return
	}
	dir, why := resolve_import_path(c, file, path)
	if why != .Ok {
		errorf(c, imported.span, "L0329", "%s", import_path_problem(path, why))
		note_unbound_import(c, file, imported, INVALID_PACKAGE)
		return
	}
	target, loaded := load_package_dir(c, dir, path, imported.span)
	if !loaded {
		note_unbound_import(c, file, imported, INVALID_PACKAGE)
		return
	}
	// design.md "Exported names": `package main` is an executable's root, which
	// nothing imports, so its declarations are public by default.
	if identifier_text(c, package_of(c, target).name) == "main" {
		errorf(c, imported.span, "L0719", "`%s` is a `package main`, which cannot be imported", path)
		add_notef(c, NO_SPAN, "move what both programs share into a package of its own")
		note_unbound_import(c, file, imported, INVALID_PACKAGE)
		return
	}
	written := imported.alias.text != ""
	alias := written ? imported.alias.text : default_import_name(path)
	if alias == "" {
		note_unbound_import(c, file, imported, target)
	}
	append(&package_of(c, id).imports, Package_Import {
		target     = target,
		span       = imported.span,
		alias      = alias,
		alias_span = written ? imported.alias.span : imported.span,
	})
}

// An import that binds no name in its file: one that failed, one whose path ends in
// no identifier, or one the file leaves out (`note_unknown_name`).
Unbound_Import :: struct {
	file:     u32,
	name:     string, // what a use would write: the alias, the default name, or the package's
	path:     string, // as written
	span:     Span,
	// An error has said so, and the uses need none of their own.
	reported: bool,
}

@(private = "file")
note_unbound_import :: proc(c: ^Compiler, file: ^File, imported: ^Item_Import, target: Package_Id) {
	failed := target == INVALID_PACKAGE
	name := failed ? import_binding_name(imported, c.semantic_allocator) : identifier_text(c, package_of(c, target).name)
	add_unbound_import(c, Unbound_Import{file.file, name, imported.path, imported.span, failed})
}

add_unbound_import :: proc(c: ^Compiler, entry: Unbound_Import) {
	if c.unbound_imports == nil { c.unbound_imports = make([dynamic]Unbound_Import, c.semantic_allocator) }
	append(&c.unbound_imports, entry)
}

// Whether `name`, unknown at `span`, is what an import of that file did not bind,
// and that has been reported.
names_unbound_import :: proc(c: ^Compiler, name: string, span: Span) -> bool {
	for entry in c.unbound_imports {
		if entry.reported && entry.file == span.file && entry.name == name {
			return true
		}
	}
	return false
}

// Tells the unknown `name` just reported at `span` from a package that file
// imports without naming it, when it is one.
note_unnamed_import :: proc(c: ^Compiler, name: string, span: Span) -> bool {
	for &entry in c.unbound_imports {
		if !entry.reported && entry.file == span.file && entry.name == name {
			entry.reported = committing(c)
			add_notef(c, entry.span, "%s gives this import no name; write one, as in `import %s %s;`", entry.path, name, entry.path)
			if quote := strings.index_byte(span_text(c, entry.span), '"'); quote >= 0 {
				lo := entry.span.lo + u32(quote)
				add_fix(c, fmt.tprintf("Name this import `%s`", name), Text_Edit{Span{entry.span.file, lo, lo}, fmt.tprintf("%s ", name)})
			}
			return true
		}
	}
	return false
}

// The first use of `kind`'s package a selected item holds: an unselected `when`
// branch is never checked, so it needs nothing. One in a body's own `when` is
// counted, since a statement's branch is chosen while checking.
@(private = "file")
selected_implied_use :: proc(c: ^Compiler, file: ^File, kind: Implied_Dependency) -> (use: Span, selected: bool) {
	for item in file.active_items {
		span := item_span(item)
		if lo, holds := first_offset_within(file.implied[kind], span); holds {
			// The keyword or name there, which the parser recorded by its start.
			text := c.sources[span.file].text
			hi := lo
			for int(hi) < len(text) && (text[hi] == '_' || text[hi] >= 'a' && text[hi] <= 'z') {
				hi += 1
			}
			return Span{file = span.file, lo = lo, hi = hi}, true
		}
	}
	return NO_SPAN, false
}

// `offsets` ascend (`File.implied`), so the first at or after the span's start
// decides.
@(private = "file")
first_offset_within :: proc(offsets: []u32, span: Span) -> (offset: u32, within: bool) {
	first, _ := slice.binary_search(offsets, span.lo)
	if first < len(offsets) && offsets[first] < span.hi {
		return offsets[first], true
	}
	return 0, false
}

// A dependency no source names: a `parallel` block's hidden scope is
// `core:thread`'s (compiler-architecture.md "Lowering parallel blocks"), a
// `sort` member is `core:slice`'s (standard-library.md "Sorting slices"), and a
// float a panic or a failed `main` reports is `core:strconv/decimal`'s to spell
// (compiler-architecture.md "Printing a float"). The
// edge binds no alias, and the package's own uses need none. Where no collection
// provides the package, in a directory or in unsaved files, the use that needs it
// says so, and a use in a branch no check reaches needs nothing: a `sort` member
// may be the program's own. The edge is bound from the syntax all the same, so
// `use` is where a cycle through it is reported
// (comments.md "An implied package is bound from syntax").
@(private = "file")
bind_implied_edge :: proc(c: ^Compiler, id: Package_Id, key: string, use: Span) {
	dir, why := resolve_import_path(c, nil, key)
	if why != .Ok {
		return
	}
	target, loaded := load_package_dir(c, dir, key, NO_SPAN, optional = true)
	if !loaded || target == id {
		return
	}
	append(&package_of(c, id).imports, Package_Import{target = target, span = use, implied = true})
}

// The name an import binds: its alias, or the last element of its decoded
// path, or "" for none. Available before the import is resolved, for stalled-condition checks
// and the imports of a branch no check selects.
import_binding_name :: proc(imported: ^Item_Import, allocator := context.allocator) -> string {
	if imported.alias.text != "" {
		return imported.alias.text
	}
	path, _ := decode_string_literal(imported.path, false, allocator)
	return default_import_name(path)
}

// The last element of `path`, or "" when no program can write it as a name: it is empty,
// as for `core:`, no identifier, as `my-lib`, or a keyword.
@(private = "file")
default_import_name :: proc(path: string) -> string {
	name := strings.trim_right(path, "/")
	if start := strings.last_index_any(name, "/:"); start >= 0 {
		name = name[start + 1:]
	}
	return identifier_spelling(name) && reserved_word_kind(name) == .Ident ? name : ""
}

// The caller reports resolution failures because imports and providers differ.
Import_Resolution :: enum {
	Ok,
	Not_Text,
	Backslash,
	No_Collection,
	Outside_Collection,
}

// What is wrong with `path`, for a `why` that is not `.Ok`.
import_path_problem :: proc(path: string, why: Import_Resolution) -> string {
	context.allocator = context.temp_allocator
	prefix := collection_prefix(path)
	#partial switch why {
	case .Not_Text:
		return "an import path is UTF-8 text without a zero byte"
	case .Backslash:
		return fmt.aprintf("an import path separates its elements with `/`, and `%s` holds a `\\`", path)
	case .No_Collection:
		return fmt.aprintf(
			"no collection is registered for `%s`; add `require %s <path>` to loke.project, or pass `-collection %s=<path>`",
			path, prefix, prefix,
		)
	}
	return fmt.aprintf("`%s` leaves the `%s` collection; a prefixed path names a package inside it", path, prefix)
}

resolve_import_path :: proc(c: ^Compiler, file: ^File, path: string) -> (dir: string, why: Import_Resolution) {
	// design.md "Import statement". To the host a zero byte is the end of the path.
	if !utf8.valid_string(path) || strings.index_byte(path, 0) >= 0 {
		return "", .Not_Text
	}
	// design.md "Import statement": `/` separates the elements on every host.
	if strings.contains_rune(path, '\\') {
		return "", .Backslash
	}
	if colon := strings.index_byte(path, ':'); colon > 0 {
		name := path[:colon]
		rest := path[colon + 1:]
		root, registered := c.collections[name]
		if !registered {
			return "", .No_Collection
		}
		// Collection imports may not escape through `..`.
		collection_root := canonical_dir(root)
		resolved := canonical_dir(strings.concatenate({root, "/", rest}, context.temp_allocator))
		if _, under := path_under(collection_root, resolved); !under {
			return "", .Outside_Collection
		}
		return resolved, .Ok
	}
	if file == nil {
		return "", .No_Collection
	}
	source_dir := path_dir(c.sources[file.file].path, context.temp_allocator)
	return canonical_dir(strings.concatenate({source_dir, "/", path}, context.temp_allocator)), .Ok
}

// Directory-derived identity makes alternate import spellings deterministic
// (design.md "Import statement"): the key spells the directory as it is stored,
// whatever case an import wrote. The root directory is keyed alike, so
// `lokec core/strings -doc` checks `core:strings` with what the compiler
// contributes to it. Of the collections holding the directory, `base` and `core`
// win, so a collection that names a bundled root or a directory inside one takes
// no package from the compiler, which finds its own by key (`stdlib.odin`). Then
// the longest root wins, and the rest go by name.
@(private = "file")
package_key :: proc(c: ^Compiler, canonical: string) -> string {
	// Only the winner's case is looked up and its key allocated, so a collection
	// that matched first reads no directories and leaves no dead bytes in the
	// semantic arena. The longer root leaves the shorter rest.
	best_name, best_root, best_rest, found := "", "", "", false
	for name, collection in c.collections {
		root := canonical_dir(collection)
		rest, under := path_under(root, canonical)
		if !under {
			continue
		}
		if found {
			bundled := is_bundled_collection(name)
			better: bool
			switch {
			case bundled != is_bundled_collection(best_name): better = bundled
			case len(rest) != len(best_rest):                 better = len(rest) < len(best_rest)
			case:                                             better = name < best_name
			}
			if !better {
				continue
			}
		}
		best_name, best_root, best_rest, found = name, root, rest, true
	}
	if !found {
		return root_relative_key(c, canonical)
	}
	return strings.concatenate({best_name, ":", stored_case(best_root, best_rest)}, c.semantic_allocator)
}

// Returns `sub` relative to canonical `root`, as the host compares them.
@(private)
path_under :: proc(root: string, sub: string) -> (rest: string, ok: bool) {
	root_key, sub_key := dir_key(root), dir_key(sub)
	if root == "" || !strings.has_prefix(sub_key, root_key) {
		return "", false
	}
	rest_key := sub_key[len(root_key):]
	if rest_key != "" && root_key[len(root_key) - 1] != '/' {
		if rest_key[0] != '/' {
			return "", false
		}
		rest_key = rest_key[1:]
	}
	// The host's comparison keeps the number of characters and not always their
	// length (U+0130, `I` with a dot above, folds to `i`), so `sub` is split by count.
	rest = sub
	for _ in 0 ..< utf8.rune_count_in_string(sub_key[:len(sub_key) - len(rest_key)]) {
		_, width := utf8.decode_rune_in_string(rest)
		rest = rest[width:]
	}
	return rest, true
}

collection_prefix :: proc(path: string) -> string {
	if colon := strings.index_byte(path, ':'); colon > 0 {
		return path[:colon]
	}
	return path
}

// Unregistered packages use root-relative identity; cross-volume packages add
// a digest because `filepath.rel` has no answer there.
@(private = "file")
root_relative_key :: proc(c: ^Compiler, dir: string) -> string {
	relative, err := filepath.rel(c.root_dir, dir, context.temp_allocator)
	if err != nil {
		return fmt.aprintf(
			"%s.%x", filepath.base(dir), path_digest(dir), allocator = c.semantic_allocator,
		)
	}
	if relative == "." {
		return ""
	}
	return strings.clone(stored_case(c.root_dir, forward_slashes(relative)), c.semantic_allocator)
}

// `rest`, a relative directory below `root`, spelled as the directories are
// stored. A component with no stored match, as an unsaved overlay's has, keeps
// its spelling.
@(private = "file")
stored_case :: proc(root, rest: string) -> string {
	// Where case tells two names apart, a directory is found by its spelling alone.
	if rest == "" || !PATHS_FOLD_CASE {
		return rest
	}
	parts := strings.split(rest, "/", context.temp_allocator)
	dir := root
	for &part in parts {
		part = stored_name(dir, part)
		dir = strings.concatenate({dir, "/", part}, context.temp_allocator)
	}
	return strings.join(parts, "/", context.temp_allocator)
}

// -------------------------------------------------------------- graph shape --

// Dependency-first order of the currently active import graph, deterministic because
// the edge list is built in source order and the walk is a post-order DFS. A cycle is
// reported, as the ordered path of import statements that closes it.
package_order :: proc(c: ^Compiler) -> (order: []Package_Id, acyclic: bool) #optional_ok {
	state := make([]u8, len(c.packages), context.temp_allocator) // 0 new, 1 on stack, 2 done
	path := make([dynamic]Package_Import, 0, 8, context.temp_allocator)
	visited := make([dynamic]Package_Id, 0, len(c.packages), context.temp_allocator)
	for index in 1 ..< len(c.packages) {
		visit_package(c, Package_Id(index), state, &path, &visited) or_return
	}
	return visited[:], true
}

@(private = "file")
visit_package :: proc(
	c: ^Compiler, id: Package_Id, state: []u8, path: ^[dynamic]Package_Import, order: ^[dynamic]Package_Id,
) -> bool {
	if state[id] == 2 {
		return true
	}
	if state[id] == 1 {
		// Drop the acyclic approach and report only the cycle tail.
		cycle := path[:]
		for edge, index in cycle[:len(cycle) - 1] {
			if edge.target == id {
				cycle = cycle[index + 1:]
				break
			}
		}
		errorf(c, path[len(path) - 1].span, "L0330", "import cycle")
		from := id
		for edge in cycle {
			format := edge.implied ? "`%s` may call `%s` here, as a `sort` member, a `parallel` block, and a float a panic prints do" : "`%s` imports `%s` here"
			add_notef(c, edge.span, format, identifier_text(c, package_of(c, from).name), identifier_text(c, package_of(c, edge.target).name))
			from = edge.target
		}
		return false
	}
	state[id] = 1
	for edge in package_of(c, id).imports {
		append(path, edge)
		visit_package(c, edge.target, state, path, order) or_return
		pop(path)
	}
	state[id] = 2
	append(order, id)
	return true
}
