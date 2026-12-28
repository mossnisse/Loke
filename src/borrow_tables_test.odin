package lokec

import "core:testing"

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
