// Changes on disk, for a client that cannot report them. Whenever such a client
// sends something, the server first compares the directories its programs load
// with what it saw of them last, and takes a difference as the client's
// `workspace/didChangeWatchedFiles`.
package lsp

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import lokec "../src"

Watched_Directory :: struct { path: string, stamp: u64 }

// Compares every watched directory with what was seen of it last. An open
// document whose client saved it follows its file: it reads what the disk now
// holds, and is set aside while the file is gone, since the client keeps it open
// and may find the file there again.
notice_disk_changes :: proc(s: ^Server) {
	changed := false
	for _, &directory in s.watched {
		if stamp, _ := directory_stamp(directory.path); stamp != directory.stamp {
			directory.stamp = stamp
			changed = true
		}
	}
	if !changed { return }
	gone := make([dynamic]^Document, context.temp_allocator)
	for _, doc in s.documents {
		if !doc.saved { continue }
		if os.exists(doc.path) { _ = take_disk_text(s, doc) } else { append(&gone, doc) }
	}
	returned := make([dynamic]^Document, context.temp_allocator)
	for _, doc in s.missing { if os.exists(doc.path) { append(&returned, doc) } }
	for doc in gone {
		delete_key(&s.documents, doc.key)
		doc.root = nil
		s.missing[doc.key] = doc
	}
	for doc in returned {
		delete_key(&s.missing, doc.key)
		_ = take_disk_text(s, doc)
		s.documents[doc.key] = doc
	}
	files_changed(s)
}

// The document set aside for the file, no longer set aside, or nil.
take_missing :: proc(s: ^Server, item: json.Value) -> ^Document {
	uri, has_uri := member_string(item, "uri")
	path, is_file := uri_to_path(uri, context.temp_allocator)
	if !has_uri || !is_file { return nil }
	_, doc := delete_key(&s.missing, lokec.path_key(path, context.temp_allocator))
	return doc
}

// Gives the document its file's text, if that differs.
take_disk_text :: proc(s: ^Server, doc: ^Document) -> bool {
	disk, err := os.read_entire_file(doc.path, context.temp_allocator)
	if err != nil || same_lines(string(disk), doc.text) { return false }
	set_text(s, doc, strings.clone(string(disk)))
	return true
}

// Whether two texts differ at most in how their lines end: a client may keep
// `\n` for a file it writes with `\r\n`.
same_lines :: proc(a, b: string) -> bool {
	if a == b { return true }
	first, _ := strings.replace_all(a, "\r\n", "\n", context.temp_allocator)
	second, _ := strings.replace_all(b, "\r\n", "\n", context.temp_allocator)
	return first == second
}

// Watches what the root's check read, except the bundled library, and where it
// looked for a package and found none. True when a file of a directory new to
// the server was written after `started`, so that the check may have read it
// before.
watch_root :: proc(s: ^Server, root: ^Root, started: time.Time) -> (outdated: bool) {
	outdated = watch_directory(s, source_directory(root.path), started)
	for dir in root.session.compiler.missing_packages { outdated |= watch_directory(s, dir, started) }
	snapshot, captured := lokec.session_snapshot(&root.session)
	if !captured { return }
	for file := u32(0); ; file += 1 {
		source := lokec.query_source(&root.session, snapshot, file) or_break
		if !source.bundled { outdated |= watch_directory(s, source_directory(source.path), started) }
	}
	return
}

// The directory whose entries decide what `path`, a package or one of its
// files, holds.
@(private = "file")
source_directory :: proc(path: string) -> string {
	is_file := strings.equal_fold(filepath.ext(path), ".loke") || filepath.base(path) == lokec.PROJECT_FILE
	return lokec.path_dir(path, context.temp_allocator) if is_file else path
}

@(private = "file")
watch_directory :: proc(s: ^Server, dir: string, started: time.Time) -> (outdated: bool) {
	key := lokec.path_key(dir, context.temp_allocator)
	if key in s.watched { return false }
	stamp, newest := directory_stamp(dir)
	s.watched[strings.clone(key)] = Watched_Directory{strings.clone(dir), stamp}
	return time.diff(started, newest) > 0
}

// What a directory's sources and manifest look like without reading them, and
// when the last of them was written. Zero for a directory with neither, or none.
@(private = "file")
directory_stamp :: proc(dir: string) -> (stamp: u64, newest: time.Time) {
	entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for entry in entries {
		if !lokec.is_source_file(entry) && entry.name != lokec.PROJECT_FILE { continue }
		// A sum, since a listing has no promised order.
		stamp += hash.fnv64a(transmute([]byte)fmt.tprintf("%s|%d|%d", entry.name, entry.size, time.to_unix_nanoseconds(entry.modification_time)))
		if time.diff(newest, entry.modification_time) > 0 { newest = entry.modification_time }
	}
	return
}

destroy_watched :: proc(s: ^Server) {
	for key, directory in s.watched {
		delete(key)
		delete(directory.path)
	}
	delete(s.watched)
}
