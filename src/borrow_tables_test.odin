package lokec

import "core:testing"

// A block that changes one slot of many keeps that slot's page and shares the rest, and one
// that changes nothing, or changes it back, shares all of them.
@(test)
a_kept_table_shares_what_did_not_change :: proc(t: ^testing.T) {
	table := table_make(1000, context.temp_allocator, u32(0))
	entry, _ := table_keep(&table, nil)
	table_set(&table, 700, 5)
	table_set(&table, 10, 6)
	table_set(&table, 10, 0)
	exit, same := table_keep(&table, nil)
	testing.expect(t, !same && kept_at(exit, 700) == 5 && kept_at(entry, 700) == 0)
	for page, index in exit {
		testing.expect_value(t, raw_data(page) == raw_data(entry[index]), index != 700 / table.page)
	}
	table_load(&table, entry)
	testing.expect_value(t, table.now[700], 0)
	table_set(&table, 700, 5)
	again, kept := table_keep(&table, exit)
	testing.expect(t, kept && raw_data(again) == raw_data(exit), "a second walk to the same table kept another")
}

@(test)
a_forward_block_queue_takes_a_meeting_after_its_paths :: proc(t: ^testing.T) {
	// 0 goes to 2 and 3, which meet in 1, and 1 loops back to 0.
	edges := [][2]Block_Id{{0, 2}, {0, 3}, {2, 1}, {3, 1}, {1, 0}}
	graph := Flow_Graph{alloc = context.temp_allocator, blocks = make([dynamic]^Flow_Block, context.temp_allocator)}
	for _ in 0 ..< 4 { new_flow_block(&graph) }
	for edge in edges {
		append(&graph.blocks[edge[0]].succs, edge[1])
		append(&graph.blocks[edge[1]].preds, edge[0])
	}
	queue := block_queue_from_entry(&graph)
	order := make([dynamic]Block_Id, context.temp_allocator)
	for id in block_queue_pop(&queue) {
		append(&order, id)
		if len(order) <= 4 { block_queue_wake_all(&queue, graph.blocks[id].succs[:]) }
	}
	// The first four are each block once, the meeting last of them, and then the loop's.
	testing.expect_value(t, order[0], 0)
	testing.expect_value(t, order[3], 1)
	testing.expect_value(t, order[4], 0)
	last := block_queue_last_first(&graph)
	first, _ := block_queue_pop(&last)
	testing.expect_value(t, first, 1)
}
