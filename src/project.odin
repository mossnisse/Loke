// `loke.project`: the dependencies a program imports, each registered as a
// collection so `require json ../json` lets source write `import "json:parse";`
// (compiler-guide.md "Projects").
package lokec

import "core:os"
import "core:slice"
import "core:strings"

PROJECT_FILE :: "loke.project"

// Registers what the nearest `loke.project` at or above `input` requires, then
// what each dependency's own `loke.project` requires, as collections.
register_project :: proc(c: ^Compiler, input: string) -> bool {
	dir, found := nearest_project_dir(c, input)
	if !found {
		return true
	}
	// The line that required each name, for the conflict diagnostic.
	required_by := make(map[string]Span, context.temp_allocator)
	visited := make(map[string]bool, context.temp_allocator)
	// Read in the order queued, which decides the line a conflict calls the first
	// and the order a recheck compares manifests in (`same_discovery`).
	pending := make([dynamic]string, context.temp_allocator)
	append(&pending, dir)
	for next := 0; next < len(pending); next += 1 {
		project := pending[next]
		key := dir_key(project)
		if visited[key] {
			continue
		}
		visited[key] = true
		// A source keeps its path, so only a manifest that exists is copied to
		// the semantic arena.
		path, exists := project_file_in(project)
		if !exists {
			continue
		}
		if file, loaded := load_source(c, strings.clone(path, c.semantic_allocator)); loaded {
			register_requirements(c, project, file, &required_by, &pending)
		}
	}
	return c.error_count == 0
}

// The path of the manifest of `dir`, and whether it has one: a file, so a directory
// of the name is no manifest, and hides none above it. No unsaved file is one
// (`set_session_overlay`).
@(private = "file")
project_file_in :: proc(dir: string) -> (path: string, exists: bool) {
	path = join_path({dir, PROJECT_FILE}, context.temp_allocator)
	return path, os.is_file(path)
}

// Registers what one `loke.project` in `project` requires, and queues each
// dependency's directory for its own.
@(private = "file")
register_requirements :: proc(c: ^Compiler, project: string, file: u32, required_by: ^map[string]Span, pending: ^[dynamic]string) {
	text := c.sources[file].text
	for offset := 0; offset < len(text); {
		end := strings.index_byte(text[offset:], '\n')
		end = end < 0 ? len(text) : offset + end
		line := strings.trim_space(text[offset:end])
		span := Span{file = file, lo = u32(offset), hi = u32(end)}
		offset = end + 1
		if line == "" || line[0] == '#' {
			continue
		}
		name, written, well_formed := parse_require_line(line)
		if !well_formed {
			errorf(c, span, "L0398", "a `%s` line is `require <name> <path>`, and a name has no `:`", PROJECT_FILE)
			continue
		}
		target := canonical_dir(join_path({project, written}, context.temp_allocator))
		switch {
		case is_bundled_collection(name):
			errorf(c, span, "L0399", "`%s` is the library bundled with the compiler; a project cannot require it", name)
		case name in required_by:
			if dir_key(c.collections[name]) != dir_key(target) {
				errorf(c, span, "L0399", "`%s` is already required as another directory; one name names one directory, and `-collection %s=<path>` chooses it for the whole program", name, name)
				add_notef(c, required_by[name], "`%s` is first required here", name)
			}
		case name in c.collections:
			// A `-collection`, which no manifest replaces.
			append(pending, canonical_dir(c.collections[name]))
		case strings.index_byte(written, 0) >= 0 || !is_source_directory(c, target):
			errorf(c, span, "L0399", "dependency `%s` names `%s`, which is not a directory", name, written)
		case:
			c.collections[name] = strings.clone(target, c.semantic_allocator)
			required_by[name] = span
			append(pending, target)
		}
	}
}

// The directory of the nearest `loke.project` at or above `input`.
@(private = "file")
nearest_project_dir :: proc(c: ^Compiler, input: string) -> (dir: string, found: bool) {
	dir = canonical_dir(is_source_directory(c, input) ? input : path_dir(input, context.temp_allocator))
	for {
		if _, exists := project_file_in(dir); exists {
			return dir, true
		}
		parent := canonical_dir(path_dir(dir, context.temp_allocator))
		if parent == dir {
			return "", false
		}
		dir = parent
	}
}

// The path is the rest of the line, so it may contain spaces.
@(private = "file")
parse_require_line :: proc(line: string) -> (name, written: string, ok: bool) {
	fields := strings.fields(line, context.temp_allocator)
	if len(fields) < 3 || fields[0] != "require" || strings.index_byte(fields[1], ':') >= 0 {
		return
	}
	name = fields[1]
	rest := strings.trim_space(line[len("require"):])
	return name, strings.trim_space(rest[len(name):]), true
}

// The collections the compiler ships with.
@(rodata)
BUNDLED_COLLECTIONS := [?]string{"base", "core"}

is_bundled_collection :: proc(name: string) -> bool {
	return slice.contains(BUNDLED_COLLECTIONS[:], name)
}

// Whether a package key names a package in a bundled collection.
is_bundled_key :: proc(key: string) -> bool {
	colon := strings.index_byte(key, ':')
	return colon > 0 && is_bundled_collection(key[:colon])
}

// Explicit entries replace bundled `base:` and `core:` roots.
@(private)
register_collections :: proc(c: ^Compiler, entries: []string) {
	explicit := make(map[string]bool, len(entries), context.temp_allocator)
	for entry in entries {
		split := strings.index_byte(entry, '=')
		if split <= 0 {
			errorf(c, NO_SPAN, "L0333", "`-collection %s` needs the form name=path", entry)
			continue
		}
		name := entry[:split]
		root := entry[split + 1:]
		if strings.index_byte(name, ':') >= 0 {
			errorf(c, NO_SPAN, "L0333", "collection name `%s` cannot contain `:`", name)
			continue
		}
		if root == "" {
			errorf(c, NO_SPAN, "L0333", "collection `%s` needs a path", name)
			continue
		}
		if explicit[name] {
			errorf(c, NO_SPAN, "L0333", "collection `%s` is registered more than once", name)
			continue
		}
		explicit[name] = true
		c.collections[name] = strings.clone(root, c.semantic_allocator)
	}

	dir := install_dir()
	for name in BUNDLED_COLLECTIONS {
		if dir != "" && !explicit[name] {
			c.collections[name] = join_path({dir, name}, c.semantic_allocator)
		}
	}
}
