// The lists of facts provenance keeps for each storage are merged into one entry at a
// time, and a recursive type's list may hold hundreds. This finds the entry to merge
// into by its hash, without comparing the paths of each.
package lokec

// The hash of each entry of the lists long enough to need it. Entries are only ever
// added at a list's end, and are hashed here when next searched, so a list may be
// filled without it.
Fact_Index :: map[Storage_Id][dynamic]u64

// A shorter list is read through sooner than its entries are hashed.
@(private = "file")
FACT_LIST_SHORT :: 16

// The first of `entries`, the list of `storage`, that `entry` merges into by `merges`,
// or `len(entries)`. Entries that merge have the same `hash`. The search starts at
// `start` and goes on from the list's beginning, for a caller that knows where one is
// likely and that at most one merges.
find_fact :: proc(
	index: ^Fact_Index, storage: Storage_Id, entries: []$T, entry: T,
	hash: proc(entry: T) -> u64, merges: proc(known, entry: T) -> bool, start := 0,
) -> int {
	if len(entries) <= FACT_LIST_SHORT {
		for known, at in entries {
			if merges(known, entry) { return at }
		}
		return len(entries)
	}
	_, hashes, added, _ := map_entry(index, storage)
	if added {
		hashes^ = make([dynamic]u64, 0, 2 * len(entries), index.allocator)
	}
	for unhashed in entries[len(hashes):] {
		append(hashes, hash(unhashed))
	}
	wanted := hash(entry)
	first := min(start, len(entries))
	for part in ([2][2]int{{first, len(entries)}, {0, first}}) {
		for known, offset in hashes[part[0]:part[1]] {
			at := part[0] + offset
			if known == wanted && merges(entries[at], entry) { return at }
		}
	}
	return len(entries)
}

// `hash` with what `same_step` compares of each step of `path`.
hash_path :: proc(hash: u64, path: []Proj_Step) -> u64 {
	out := hash_word(hash, u64(len(path)))
	for step in path {
		out = hash_word(hash_word(hash_word(out, u64(step.kind)), u64(step.lo)), u64(step.hi))
	}
	return out
}

// `hash` with one more word, by FNV-1a's step and a shift that brings the high bits down.
hash_word :: proc(hash, word: u64) -> u64 {
	mixed := (hash ~ word) * 0x100000001b3
	return mixed ~ (mixed >> 32)
}
