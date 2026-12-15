package lokec

// The linker writes the reservation into the executable. The flag rides on
// this import, which is linked only because `stack_remaining` calls into it: the
// parser does, so any program that parses has the reservation.
// An attribute's string cannot be computed, hence the assert.
#assert(COMPILER_STACK == 67108864)
@(extra_linker_flags = "/STACK:67108864")
foreign import kernel32 "system:Kernel32.lib"
@(default_calling_convention = "system")
foreign kernel32 {
	GetCurrentThreadStackLimits :: proc(low, high: ^uintptr) ---
}

// Bytes of stack left below the caller's frame on this thread.
stack_remaining :: proc() -> uintptr {
	low, high: uintptr
	GetCurrentThreadStackLimits(&low, &high)
	return uintptr(&low) - low // a local's address is this frame's
}
