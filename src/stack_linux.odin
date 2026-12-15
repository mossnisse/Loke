package lokec

import "core:c"
import "core:sys/linux"
import "core:sys/posix"
import "subprocess"

foreign import libc "system:c"
foreign libc {
	pthread_getattr_np :: proc "c" (thread: posix.pthread_t, attributes: ^posix.pthread_attr_t) -> c.int ---
}

// Linux has no reservation to link in: a stack is sized by the soft limit, to
// which the main thread's grows and which `core:thread` gives each thread it
// creates. So the limit is set before anything runs, to `COMPILER_STACK`
// whether it was less or more, as far as the hard limit allows. A child gets
// the limit this process found back (`subprocess.inherited_stack_limit`), but
// only once it changed: a denied change leaves nothing to restore, and a
// restore the child is denied too would fail it before it runs.
@(init, private = "file")
reserve_stack :: proc "contextless" () {
	found: linux.RLimit
	if linux.getrlimit(.STACK, &found) != .NONE {
		return
	}
	limit := found
	limit.cur = min(COMPILER_STACK, limit.max)
	if limit.cur != found.cur && linux.setrlimit(.STACK, &limit) == .NONE {
		subprocess.inherited_stack_limit = found
	}
}

// The lowest address of this thread's stack, settled once: for the main thread
// the C library reads the limit and the process's mappings to answer.
@(thread_local, private = "file")
stack_low: uintptr

// Bytes of stack left below the caller's frame on this thread.
stack_remaining :: proc() -> uintptr {
	probe: u8
	here := uintptr(&probe)
	if stack_low == 0 {
		stack_low = find_stack_low() or_else assume_stack_low(here)
	}
	return here > stack_low ? here - stack_low : 0
}

@(private = "file")
find_stack_low :: proc() -> (low: uintptr, ok: bool) {
	attributes: posix.pthread_attr_t
	if pthread_getattr_np(posix.pthread_self(), &attributes) != 0 {
		return
	}
	defer posix.pthread_attr_destroy(&attributes)
	base: [^]byte
	size: c.size_t
	if posix.pthread_attr_getstack(&attributes, &base, &size) != .NONE {
		return
	}
	return uintptr(base), base != nil
}

// Where the C library cannot answer, as for the main thread without `/proc`: the
// limit, counted from `here`. The parser asks first, near the top of the stack,
// and what lies above it fits the margins its callers keep.
@(private = "file")
assume_stack_low :: proc(here: uintptr) -> uintptr {
	size := uint(COMPILER_STACK)
	limit: linux.RLimit
	if linux.getrlimit(.STACK, &limit) == .NONE {
		size = min(size, limit.cur)
	}
	return here - uintptr(size)
}
