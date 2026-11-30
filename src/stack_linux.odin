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
// the limit this process found back (`subprocess.inherited_stack_limit`).
@(init, private = "file")
reserve_stack :: proc "contextless" () {
	limit: linux.RLimit
	if linux.getrlimit(.STACK, &limit) == .NONE && limit.cur != COMPILER_STACK {
		subprocess.inherited_stack_limit = limit
		limit.cur = min(COMPILER_STACK, limit.max)
		linux.setrlimit(.STACK, &limit)
	}
}

// The lowest address of this thread's stack, found once: for the main thread
// the C library reads the limit and the process's mappings to answer.
@(thread_local, private = "file")
stack_low: uintptr

// Bytes of stack left below the caller's frame on this thread.
stack_remaining :: proc() -> uintptr {
	probe: u8
	if stack_low == 0 {
		attributes: posix.pthread_attr_t
		low: [^]byte
		size: c.size_t
		if pthread_getattr_np(posix.pthread_self(), &attributes) == 0 {
			posix.pthread_attr_getstack(&attributes, &low, &size)
			posix.pthread_attr_destroy(&attributes)
		}
		stack_low = uintptr(low)
	}
	return uintptr(&probe) - stack_low
}
