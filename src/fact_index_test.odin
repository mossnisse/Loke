package lokec

import "core:testing"

// A long list answers as reading it through does: the first entry that merges, though
// others share its hash, entries were added since, or another storage holds the same.
@(test)
a_long_fact_list_finds_the_first_entry_that_merges :: proc(t: ^testing.T) {
	index := make(Fact_Index, context.temp_allocator)
	hash :: proc(entry: int) -> u64 { return u64(entry % 7) }
	merges :: proc(known, entry: int) -> bool { return known % 100 == entry % 100 }
	entries := make([dynamic]int, context.temp_allocator)
	for entry in 0 ..< 300 {
		append(&entries, entry * 3 % 100 * 7)
		for storage in 1 ..= 2 {
			for asked in ([]int{entry * 7, entry * 7 + 700, entry * 14}) {
				first := len(entries)
				for known, at in entries {
					if merges(known, asked) { first = at; break }
				}
				testing.expect_value(t, find_fact(&index, Storage_Id(storage), entries[:], asked, hash, merges), first)
			}
		}
	}
	// Where one entry at most merges, it is found wherever the search starts.
	same :: proc(known, entry: int) -> bool { return known == entry }
	clear(&entries)
	for entry in 0 ..< 100 { append(&entries, entry) }
	for start in 0 ..= 101 {
		for asked in 0 ..= 100 {
			testing.expect_value(t, find_fact(&index, Storage_Id(3), entries[:], asked, hash, same, start), asked)
		}
	}
}
