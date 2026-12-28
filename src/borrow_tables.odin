// What the provenance solver keeps at each block's boundaries. A walk works on one flat
// table per fact, and a block keeps what that table held on entering it and on leaving
// it. Most of a body's slots are the same at the two ends of a block and at the two ends
// of an edge, so a table's pages are shared by the blocks that agree on them, and a row of
// reaching loans, wider than everything else in the body, is kept once however many slots
// and blocks hold it. A flat table knows which pages it was loaded from and which it has
// changed since, so a body's tables, and the time it takes to load, join, and keep them,
// grow with what changes between blocks, not with blocks times slots times loans. The
// bit-row primitives every solver pass uses are here too.
package lokec

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:slice"

// One fact for each slot or loan as a walk has it now.
@(private)
Flat_Table :: struct($T: typeid) {
	// Read freely, written only by `table_set`.
	now:       []T,
	// The kept pages that `now` holds, but for those listed in `changed`.
	kept:      [][]T,
	changed:   [dynamic]int,
	is_changed: []bool,
	// What a block nothing was kept for holds.
	empty:     [][]T,
	page:      int,
	allocator: mem.Allocator,
}

// A page is at first the size of a cache line of bytes, and then grows as the root of the
// table, so that neither the pages nor the list of them is most of what a changed slot copies.
@(private)
table_make :: proc(count: int, allocator: mem.Allocator, empty: $T) -> (table: Flat_Table(T)) {
	table.page = 64
	for table.page * table.page < count { table.page *= 2 }
	table.allocator = allocator
	table.now = make([]T, count, allocator)
	slice.fill(table.now, empty)
	shared := slice.clone(table.now[:min(count, table.page)], allocator)
	table.empty = make([][]T, (count + table.page - 1) / table.page, allocator)
	for &page, index in table.empty {
		page = shared[:len(table_page(&table, index))]
	}
	table.kept = table.empty
	table.changed = make([dynamic]int, allocator)
	table.is_changed = make([]bool, len(table.empty), allocator)
	return
}

@(private = "file")
table_page :: #force_inline proc(table: ^Flat_Table($T), index: int) -> []T {
	low := index * table.page
	return table.now[low:min(low + table.page, len(table.now))]
}

// The bytes of the element at `index` are the page's, in order: comparing them is what
// `slice.equal` would do, and a page compared with itself costs nothing.
@(private = "file")
same_page :: #force_inline proc(a, b: []$T) -> bool {
	if raw_data(a) == raw_data(b) {
		return true
	}
	return runtime.memory_compare(raw_data(a), raw_data(b), len(a) * size_of(T)) == 0
}

@(private)
table_set :: #force_inline proc(table: ^Flat_Table($T), index: int, value: T) {
	if table.now[index] == value {
		return
	}
	table.now[index] = value
	if at := index / table.page; !table.is_changed[at] {
		table.is_changed[at] = true
		append(&table.changed, at)
	}
}

// Whether page `index` of `table` is known to hold what the kept page `other` does.
@(private)
table_holds_page :: #force_inline proc(table: ^Flat_Table($T), index: int, other: []T) -> bool {
	return !table.is_changed[index] && raw_data(table.kept[index]) == raw_data(other)
}

// Makes `table` hold what a block kept, or with nil, what a block nothing was kept for holds.
@(private)
table_load :: proc(table: ^Flat_Table($T), kept: [][]T) {
	from := table.empty if kept == nil else kept
	for page, index in from {
		if !table_holds_page(table, index, page) { copy(table_page(table, index), page) }
	}
	for index in table.changed { table.is_changed[index] = false }
	clear(&table.changed)
	table.kept = from
}

// What `table` holds, for a block to keep, and whether that is what the block kept `before`.
@(private)
table_keep :: proc(table: ^Flat_Table($T), before: [][]T) -> (kept: [][]T, same: bool) {
	copied := false
	for index in table.changed {
		table.is_changed[index] = false
		page := table_page(table, index)
		if same_page(page, table.kept[index]) {
			continue
		}
		if !copied {
			copied = true
			table.kept = slice.clone(table.kept, table.allocator)
		}
		again := before != nil && same_page(page, before[index])
		table.kept[index] = before[index] if again else slice.clone(page, table.allocator)
	}
	clear(&table.changed)
	if before == nil {
		return table.kept, len(table.now) == 0
	}
	if raw_data(before) != raw_data(table.kept) {
		for page, index in table.kept {
			if !same_page(page, before[index]) { return table.kept, false }
		}
		table.kept = before
	}
	return before, true
}

@(private)
kept_at :: #force_inline proc(kept: [][]$T, index: int) -> T {
	return kept[index / len(kept[0])][index % len(kept[0])]
}

// Joins what a block kept into `table` element by element: a union of bits, as of
// precision lost.
@(private)
table_or :: proc(table: ^Flat_Table($T), kept: [][]T) {
	for page, at in kept {
		if table_holds_page(table, at, page) { continue }
		for value, offset in page {
			index := at * table.page + offset
			table_set(table, index, table.now[index] | value)
		}
	}
}

// Joins what a block kept into `table` element by element: what holds on every path.
@(private)
table_and :: proc(table: ^Flat_Table(bool), kept: [][]bool) {
	for page, at in kept {
		if table_holds_page(table, at, page) { continue }
		for value, offset in page {
			if !value { table_set(table, at * table.page + offset, false) }
		}
	}
}

// Distinct rows of bits, each kept once, whatever number of slots and blocks holds it.
// Handle 0 is the row of no bits.
@(private)
Interned_Rows :: struct {
	rows: [dynamic][]u8,
	// By `row_hash`, or for a row whose place another has, the next free number.
	ids:  map[u64]u32,
}

@(private)
interned_rows_make :: proc(row_bytes: int, allocator: mem.Allocator) -> Interned_Rows {
	interned := Interned_Rows{
		rows = make([dynamic][]u8, 0, 16, allocator),
		ids  = make(map[u64]u32, allocator),
	}
	intern_row(&interned, make([]u8, row_bytes, allocator))
	return interned
}

@(private)
intern_row :: proc(interned: ^Interned_Rows, row: []u8) -> u32 {
	hash := row_hash(row)
	for {
		id := interned.ids[hash] or_break
		if same_page(interned.rows[id], row) { return id }
		hash += 1
	}
	id := u32(len(interned.rows))
	append(&interned.rows, slice.clone(row, interned.rows.allocator))
	interned.ids[hash] = id
	return id
}

// A row may be as wide as the body has loans, so it is hashed a word at a time.
@(private = "file")
row_hash :: proc(row: []u8) -> (hash: u64) {
	mix :: proc(hash, word: u64) -> u64 {
		mixed := (hash ~ word) * 0x9e3779b97f4a7c15
		return mixed ~ (mixed >> 32)
	}
	words := len(row) / 8
	for at in 0 ..< words {
		hash = mix(hash, row_word(row, at))
	}
	for byte in row[8 * words:] {
		hash = mix(hash, u64(byte))
	}
	return
}

@(private = "file")
row_word :: #force_inline proc(row: []u8, at: int) -> u64 {
	return intrinsics.unaligned_load(cast(^u64)raw_data(row[8 * at:][:8]))
}

// Joins the rows a block kept into the handles `held`, slot by slot: their union, or with
// `every`, their intersection, a must-fact's join. `edit` is scratch of a row's width.
@(private)
interned_join :: proc(rows: ^Interned_Rows, held: ^Flat_Table(u32), kept: [][]u32, edit: []u8, every: bool) {
	for page, at in kept {
		if table_holds_page(held, at, page) {
			continue
		}
		for row, offset in page {
			index := at * held.page + offset
			mine := held.now[index]
			if row == mine {
				continue
			}
			// The empty row is the union's identity and the intersection's zero.
			if row == 0 || mine == 0 {
				table_set(held, index, 0 if every else row | mine)
				continue
			}
			copy(edit, rows.rows[mine])
			other := rows.rows[row]
			if every {
				for &byte, place in edit {
					byte &= other[place]
				}
			} else {
				bytes_or(edit, other)
			}
			// A join that changed nothing keeps its handle without hashing the row again.
			if !same_page(edit, rows.rows[mine]) {
				table_set(held, index, intern_row(rows, edit))
			}
		}
	}
}

// The handle of a row written since it was last interned.
@(private = "file")
ROW_WRITTEN :: max(u32)

// What `slot` holds, to be read only.
@(private)
reach_row :: #force_inline proc(state: ^Prov_Solve, slot: int) -> []u8 {
	return state.reach[slot]
}

// `slot`'s row, to be changed: a copy of its own of the one it shares.
@(private)
reach_row_written :: proc(state: ^Prov_Solve, slot: int) -> []u8 {
	if state.reach_handles.now[slot] != ROW_WRITTEN {
		row, spare := pop_safe(&state.reach_spare)
		if !spare { row = make([]u8, state.row_bytes, state.graph.alloc) }
		copy(row, state.reach[slot])
		state.reach[slot] = row
		table_set(&state.reach_handles, slot, ROW_WRITTEN)
		append(&state.reach_written, slot)
	}
	return state.reach[slot]
}

// Gives every row written since the last call its handle again, so `reach_handles` says
// what `reach` holds.
@(private)
reach_settle :: proc(state: ^Prov_Solve) {
	for slot in state.reach_written {
		append(&state.reach_spare, state.reach[slot])
		handle := intern_row(&state.reach_rows, state.reach[slot])
		table_set(&state.reach_handles, slot, handle)
		state.reach[slot] = state.reach_rows.rows[handle]
	}
	clear(&state.reach_written)
}

// Makes `reach` hold what a block kept, touching only the rows that differ. A row written
// since it was last interned differs from every handle, so a walk's changes are undone too.
@(private)
reach_load :: proc(state: ^Prov_Solve, kept: [][]u32) {
	for slot in state.reach_written {
		append(&state.reach_spare, state.reach[slot])
	}
	clear(&state.reach_written)
	handles := &state.reach_handles
	for page, at in (handles.empty if kept == nil else kept) {
		if table_holds_page(handles, at, page) {
			continue
		}
		for handle, offset in page {
			slot := at * handles.page + offset
			if handles.now[slot] != handle { state.reach[slot] = state.reach_rows.rows[handle] }
		}
	}
	table_load(handles, kept)
}

// Joins what a block kept into `reach`, writing only the rows that differ.
@(private)
reach_join :: proc(state: ^Prov_Solve, kept: [][]u32) {
	handles := &state.reach_handles
	for page, at in kept {
		if table_holds_page(handles, at, page) {
			continue
		}
		for handle, offset in page {
			slot := at * handles.page + offset
			if handle != 0 && handles.now[slot] != handle {
				bytes_or(reach_row_written(state, slot), state.reach_rows.rows[handle])
			}
		}
	}
}

// Bit `index` of a row of bits, one per loan, link, or anchor.
@(private)
bit_get :: proc(row: []u8, index: int) -> bool {
	return row[index >> 3] & (1 << u8(index & 7)) != 0
}

@(private)
bit_mark :: proc(row: []u8, index: int) {
	row[index >> 3] |= 1 << u8(index & 7)
}

@(private)
bit_clear :: proc(row: []u8, index: int) {
	row[index >> 3] &~= 1 << u8(index & 7)
}

// The set bits of a row below `count`, lowest first, passing zero words and bytes whole:
// `for index in next_set_bit(&bits)` walks them. A bit set or cleared ahead of
// the walk is seen.
@(private)
Set_Bits :: struct {
	row:   []u8,
	count: int,
	at:    int,
}

@(private)
set_bits :: proc(row: []u8, count: int) -> Set_Bits {
	return {row = row, count = count}
}

@(private)
next_set_bit :: proc(bits: ^Set_Bits) -> (index: int, ok: bool) {
	for bits.at < bits.count {
		rest := bits.row[bits.at >> 3] >> u8(bits.at & 7)
		if rest == 0 {
			bits.at = (bits.at | 7) + 1
			for bits.at & 63 == 0 && bits.at + 64 <= bits.count && row_word(bits.row, bits.at / 64) == 0 {
				bits.at += 64
			}
			continue
		}
		index = bits.at + int(intrinsics.count_trailing_zeros(rest))
		if index >= bits.count {
			break
		}
		bits.at = index + 1
		return index, true
	}
	bits.at = bits.count
	return 0, false
}

@(private)
bytes_or :: proc(into: []u8, from: []u8) {
	for value, index in from {
		into[index] |= value
	}
}

// The rows on entry to each block of a forward bit-vector analysis whose join
// is union, `width` bytes a block: `step` carries a row through each event, and
// `seed`, when given, joins the entry block's. A block the entry does not reach
// keeps an empty row and is not `visited`.
@(private)
solve_forward_union :: proc(
	graph: ^Flow_Graph, width: int, data: $T, step: proc(data: T, row: []u8, event: Prov_Event), seed: []u8 = nil,
) -> (entry: [][]u8, visited: []bool) {
	entry = block_rows(graph, width)
	exit := block_rows(graph, width)
	visited = make([]bool, len(graph.blocks), graph.alloc)
	row := make([]u8, width, graph.alloc)
	queue := block_queue_from_entry(graph)
	for id in block_queue_pop(&queue) {
		block := graph.blocks[id]
		mem.zero_slice(row)
		// A block not visited yet has an empty exit, so adds nothing.
		for predecessor in block.preds {
			bytes_or(row, exit[int(predecessor)])
		}
		if id == 0 && seed != nil {
			bytes_or(row, seed)
		}
		copy(entry[id], row)
		for &event in block.prov {
			step(data, row, event)
		}
		if visited[id] && slice.equal(row, exit[id]) {
			continue
		}
		visited[id] = true
		copy(exit[id], row)
		block_queue_wake_all(&queue, block.succs[:])
	}
	return
}

// A zeroed row of `width` bytes per block, as a bit-vector analysis's entry or exit.
@(private)
block_rows :: proc(graph: ^Flow_Graph, width: int) -> [][]u8 {
	rows := make([][]u8, len(graph.blocks), graph.alloc)
	for &row in rows {
		row = make([]u8, width, graph.alloc)
	}
	return rows
}
