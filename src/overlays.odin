// Session-owned unsaved .loke files, consumed by ordinary source/package loading.
package lokec

import "core:os"
import "core:path/filepath"
import "core:strings"

// One unsaved file, under its `path_key`, which compares paths as the host does
// and which the map owns.
Source_Overlay :: struct {
	path: string, // absolute, cleaned path
	text: string,
	dir:  string, // the key of the directory holding it, as `package_sources` compares
}

// Releases an overlay's own strings. Its key is the map's, released where the
// entry leaves the map.
@(private)
delete_overlay :: proc(overlay: Source_Overlay) {
	delete(overlay.path)
	delete(overlay.text)
	delete(overlay.dir)
}

// Whether `path` can name an overlay. The host reads a path only up to a NUL,
// so one holding a NUL would name the file its prefix spells.
@(private = "file")
overlay_path_valid :: proc(path: string) -> bool {
	return strings.index_byte(path, 0) < 0
}

// Empty text is an overlay, not an absent file. Paths have the cleaned
// identity packages have, `path_key`.
set_session_overlay :: proc(s: ^Compilation_Session, path, text: string) -> bool {
	if !s.initialized || !overlay_path_valid(path) || !strings.equal_fold(filepath.ext(path), ".loke") { return false }
	context.allocator = s.allocator
	canonical := canonical_dir(path)
	key := dir_key(canonical)
	// Copy first: either argument may be borrowed from the old snapshot/overlay.
	overlay := Source_Overlay {
		path = strings.clone(canonical),
		text = strings.clone(text),
		dir  = path_key(path_dir(canonical, context.temp_allocator), context.allocator),
	}
	if stored, found := &s.overlays[key]; found {
		delete_overlay(stored^)
		stored^ = overlay
	} else {
		s.overlays[strings.clone(key)] = overlay
	}
	invalidate_session_snapshot(s)
	return true
}

// Removing an overlay returns source loading to disk.
remove_session_overlay :: proc(s: ^Compilation_Session, path: string) -> bool {
	if !s.initialized || !overlay_path_valid(path) { return false }
	context.allocator = s.allocator
	key, overlay := delete_key(&s.overlays, path_key(path))
	if key == "" { return false }
	delete(key)
	delete_overlay(overlay)
	invalidate_session_snapshot(s)
	return true
}

// Empty outside a session.
compiler_overlays :: proc(c: ^Compiler) -> map[string]Source_Overlay {
	return c.source_overlays^ if c.source_overlays != nil else nil
}

// A new unsaved file can establish a package directory without creating it on
// disk, including its parent directories. Package discovery still loads only
// direct children. What a path names on disk comes first, then an unsaved file
// at it: either is a file whatever unsaved files lie under its path, and
// `package_sources` lists it as the same thing.
is_source_directory :: proc(c: ^Compiler, path: string) -> bool {
	if os.is_dir(path) { return true }
	overlays := compiler_overlays(c)
	if len(overlays) == 0 { return false }
	own := strings.trim_right(path_key(path), "/")
	if own in overlays || os.exists(path) { return false }
	prefix := strings.concatenate({own, "/"}, context.temp_allocator)
	for key in overlays {
		if strings.has_prefix(key, prefix) { return true }
	}
	return false
}
