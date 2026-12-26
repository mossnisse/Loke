// Lifetime markers: where in a procedure each large local and temporary holds a
// value, so that LLVM gives those that never do at once one place in the frame.
//
// A slot begins where the local is declared or the temporary taken, on every pass
// through a loop, and ends with the local's scope, once its cleanups ran, or with
// the full expression or operand that took the temporary
// (`end_operand_temporaries`). Reading it outside is undefined, so two others that
// name it must not:
//
// - The panic replay reads a slot only through an action whose live byte is set.
//   Each is registered after its slot began and cleared before it ends
//   (`unwind_register`, `unwind_clear`).
// - A borrow may not outlive the local or the full expression (design.md "Borrows
//   and lifetimes"), nor may a `defer` name a later local.
//
// A path that skips an end, as an exit into cleanup another exit wrote
// (`Exit_Chain`) may, only keeps the slot from being shared longer. The inliner
// trusts the markers it finds, so every return ends them all. AddressSanitizer
// reports a use outside them (tests/sanitizer_test.odin).
//
// Part of the textual LLVM backend; see compiler-architecture.md.
package lokec

import "core:fmt"
import "core:strings"

// The size is spelled as Clang 18 wants it; later versions drop the operand.
@(private)
begin_lifetime :: proc(e: ^Emitter, slot: Large_Slot) {
	fmt.sbprintfln(&e.b, "  call void @llvm.lifetime.start.p0(i64 %d, ptr %s)", slot.size, slot.name)
}

@(private)
end_lifetimes :: proc(e: ^Emitter, slots: []Large_Slot) {
	if !e.terminated {
		write_lifetime_ends(&e.b, slots)
	}
}

@(private = "file")
write_lifetime_ends :: proc(b: ^strings.Builder, slots: []Large_Slot) {
	#reverse for slot in slots {
		fmt.sbprintfln(b, "  call void @llvm.lifetime.end.p0(i64 %d, ptr %s)", slot.size, slot.name)
	}
}

// What a `break` or `continue` leaves behind (`Loop_Targets`).
@(private)
end_loop_lifetimes :: proc(e: ^Emitter) {
	if frames := e.loop.outer.frames; frames < len(e.large_marks) {
		end_lifetimes(e, e.large_taken[e.large_marks[frames]:])
	}
	if depth := e.loop.cleanup_depth; depth < len(e.cleanups) {
		end_lifetimes(e, e.large_locals[e.cleanups[depth].large_locals:])
	}
}

// A finished function's `text` with every slot ended ahead of each `ret`, where
// ending one that has not begun, or has ended, does nothing.
@(private)
end_lifetimes_at_returns :: proc(e: ^Emitter, text: string) -> string {
	if len(e.large_slots) == 0 {
		return text
	}
	ends := strings.builder_make()
	strings.write_string(&ends, "\n")
	write_lifetime_ends(&ends, e.large_slots[:])
	strings.write_string(&ends, "  ret ")
	out, _ := strings.replace_all(text, "\n  ret ", strings.to_string(ends))
	return out
}
