// The compile-time evaluator's allocator at the edges of the allocator contract.
package lokec

import "core:mem"
import "core:testing"

@(test)
eval_allocator_handles_nil_requests :: proc(t: ^testing.T) {
	storage: Eval_Storage
	defer eval_storage_destroy(&storage)
	alloc := mem.Allocator{eval_allocator_proc, &storage}

	// Freeing nothing is a no-op.
	_, freed := alloc.procedure(alloc.data, .Free, 0, 16, nil, 0)
	testing.expect_value(t, freed, mem.Allocator_Error.None)
	testing.expect_value(t, storage.bytes, 0)

	// Resizing nothing allocates.
	grown, resized := alloc.procedure(alloc.data, .Resize, 24, 16, nil, 0)
	testing.expect_value(t, resized, mem.Allocator_Error.None)
	testing.expect_value(t, len(grown), 24)
	testing.expect(t, storage.bytes > 0, "a resized nil was not charged")
	alloc.procedure(alloc.data, .Free, 0, 16, raw_data(grown), len(grown))
	testing.expect_value(t, storage.bytes, 0)

	// Resizing to nothing releases.
	for mode in ([2]mem.Allocator_Mode{.Resize, .Resize_Non_Zeroed}) {
		block, _ := alloc.procedure(alloc.data, .Alloc, 16, 16, nil, 0)
		emptied, err := alloc.procedure(alloc.data, mode, 0, 16, raw_data(block), len(block))
		testing.expect_value(t, err, mem.Allocator_Error.None)
		testing.expect(t, emptied == nil, "a resize to nothing returned storage")
		testing.expect_value(t, storage.bytes, 0)
	}
}

// A shrink the budget cannot afford to copy keeps its block, and one it can
// moves to the smaller class.
@(test)
eval_allocator_shrinks_without_room_to_copy :: proc(t: ^testing.T) {
	storage: Eval_Storage
	defer eval_storage_destroy(&storage)
	alloc := mem.Allocator{eval_allocator_proc, &storage}

	block, _ := alloc.procedure(alloc.data, .Alloc, 512, 16, nil, 0)
	block[255] = 7
	held := storage.bytes
	// Leave 128 bytes of budget, less than the 256-byte class costs.
	storage.bytes = EVAL_MAX_MEMORY - 128
	kept, err := alloc.procedure(alloc.data, .Resize_Non_Zeroed, 256, 16, raw_data(block), len(block))
	testing.expect_value(t, err, mem.Allocator_Error.None)
	testing.expect(t, !storage.exhausted, "a shrink exhausted the budget")
	testing.expect_value(t, len(kept), 256)
	testing.expect(t, raw_data(kept) == raw_data(block), "a shrink without room moved its block")
	testing.expect_value(t, kept[255], 7)
	testing.expect_value(t, storage.bytes, EVAL_MAX_MEMORY - 128)

	// A larger alignment than the block has still needs a copy.
	_, refused := alloc.procedure(alloc.data, .Resize_Non_Zeroed, 128, 64, raw_data(kept), len(kept))
	testing.expect_value(t, refused, mem.Allocator_Error.Out_Of_Memory)
	storage.exhausted = false

	storage.bytes = held
	moved, moved_err := alloc.procedure(alloc.data, .Resize_Non_Zeroed, 256, 16, raw_data(kept), len(kept))
	testing.expect_value(t, moved_err, mem.Allocator_Error.None)
	testing.expect(t, storage.bytes < held, "an affordable shrink kept the larger block")
	testing.expect_value(t, moved[255], 7)
	alloc.procedure(alloc.data, .Free, 0, 16, raw_data(moved), len(moved))
	testing.expect_value(t, storage.bytes, 0)
}

// The largest pooled request, at each alignment, has a free list to return to.
@(test)
eval_allocator_pools_up_to_its_cutoff :: proc(t: ^testing.T) {
	storage: Eval_Storage
	defer eval_storage_destroy(&storage)
	alloc := mem.Allocator{eval_allocator_proc, &storage}

	for alignment in ([3]int{16, 32, 64}) {
		block, err := alloc.procedure(alloc.data, .Alloc, 32 * 1024, alignment, nil, 0)
		testing.expect_value(t, err, mem.Allocator_Error.None)
		alloc.procedure(alloc.data, .Free, 0, alignment, raw_data(block), len(block))
		again, _ := alloc.procedure(alloc.data, .Alloc, 32 * 1024, alignment, nil, 0)
		testing.expect(t, raw_data(again) == raw_data(block), "the largest pooled block was not reused")
		alloc.procedure(alloc.data, .Free, 0, alignment, raw_data(again), len(again))
	}
	testing.expect_value(t, storage.bytes, 0)
}
