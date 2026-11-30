/* The default system-heap provider and the allocator dispatch helpers.
 *
 * design.md "Build-selected providers": the default provider is fixed at build
 * time. Source code cannot replace it; a future build option may install a
 * different implementation without changing the handle ABI, because everything
 * a caller sees is `loke_rt_allocator_v1`.
 */
#include "loke_rt.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if defined(_WIN32)
#include <malloc.h>
#endif

/* Alignment is honoured exactly, so a caller asking for 32 gets 32 rather than
 * whatever the CRT's default happens to be. `malloc` already answers 16 on
 * x64 Windows and on x86-64 glibc, so only a larger alignment takes the
 * aligned allocator, whose bookkeeping costs bytes and time on every block. A
 * block is freed and resized with the alignment it was allocated with
 * (`unsafe.free` in design.md "The `unsafe` package"), so the same test picks
 * the matching release. */
enum { MALLOC_ALIGN = 16 };

static int over_aligned(uint64_t align) {
	return align > MALLOC_ALIGN;
}

static void *aligned_block(uint64_t size, uint64_t align) {
#if defined(_WIN32)
	return _aligned_malloc((size_t)size, (size_t)align);
#else
	void *block = 0;
	return posix_memalign(&block, (size_t)align, (size_t)size) == 0 ? block : 0;
#endif
}

static void *sys_alloc(void *state, uint64_t size, uint64_t align) {
	(void)state;
	if (size == 0) {
		return 0;
	}
	return over_aligned(align) ? aligned_block(size, align) : malloc((size_t)size);
}

/* On failure the old block is untouched and still owned by the caller, which is
 * what `realloc` and `_aligned_realloc` already guarantee. POSIX has no
 * aligned resize, so there a new block takes the bytes both sizes hold. */
static void *sys_resize(void *state, void *ptr, uint64_t old_size, uint64_t new_size, uint64_t align) {
	(void)state;
	(void)old_size;
	if (new_size == 0) {
		return 0;
	}
	if (ptr == 0) {
		return sys_alloc(state, new_size, align);
	}
	if (!over_aligned(align)) {
		return realloc(ptr, (size_t)new_size);
	}
#if defined(_WIN32)
	return _aligned_realloc(ptr, (size_t)new_size, (size_t)align);
#else
	void *moved = aligned_block(new_size, align);
	if (moved != 0) {
		memcpy(moved, ptr, (size_t)(old_size < new_size ? old_size : new_size));
		free(ptr);
	}
	return moved;
#endif
}

static void sys_free(void *state, void *ptr, uint64_t size, uint64_t align) {
	(void)state;
	(void)size;
#if defined(_WIN32)
	if (over_aligned(align)) {
		_aligned_free(ptr);
		return;
	}
#else
	(void)align;
#endif
	free(ptr);
}

/* The system heap has no region: individual allocations are freed one at a
 * time, and there is nothing for `free_all` to end. */
static int32_t sys_reset(void *state) {
	(void)state;
	return 0;
}

static const loke_rt_allocator_ops_v1 loke_rt_system_ops = {
	sys_alloc,
	sys_resize,
	sys_free,
	sys_reset,
};

loke_rt_allocator_v1 loke_rt_v1_default_allocator = {
	LOKE_RT_ABI_VERSION,
	(uint32_t)sizeof(loke_rt_allocator_v1),
	0, /* state */
	0, /* region: the system heap is not resettable */
	&loke_rt_system_ops,
	LOKE_RT_ON_FAILURE_PANIC,
	0,
};

/* A record from a mismatched runtime would read as a different shape, and the
 * generated module cannot check that itself. */
static void check_record(const loke_rt_allocator_v1 *a) {
	if (a->abi_version != LOKE_RT_ABI_VERSION ||
	    a->record_size < (uint32_t)sizeof(loke_rt_allocator_v1) || a->ops == 0) {
		loke_rt_v1_abort("allocator record does not match this runtime's ABI");
	}
}

/* ---------------------------------------------------- the selected provider --
 *
 * design.md "Build-selected providers": the build selects at most one default
 * allocator, and both generated code and this runtime have to reach the same
 * handle. The record above stays the fallback and keeps its symbol, so an
 * object built before this entry point existed still links; what a default
 * allocation *uses* is whatever is published here.
 *
 * Publication keeps the handle the factory returned rather than copying the
 * record it points at, which is what preserves the provider's identity, state,
 * and region. */
static const loke_rt_allocator_v1 *loke_rt_selected = &loke_rt_v1_default_allocator;

const loke_rt_allocator_v1 *loke_rt_v1_selected_allocator(void) {
	return loke_rt_selected;
}

/* design.md "Allocators": a nil handle is the default provider, as it already
 * is for an allocator-unbound container. */
static const loke_rt_allocator_v1 *resolve(const loke_rt_allocator_v1 *a) {
	if (a == 0) {
		a = loke_rt_selected;
	}
	check_record(a);
	return a;
}

void loke_rt_v1_publish_allocator(const loke_rt_allocator_v1 *a) {
	if (a == 0) {
		loke_rt_v1_abort("the selected allocator factory returned no handle");
	}
	check_record(a);
	loke_rt_selected = a;
}

/* Initialization runs before any worker thread exists, so this is a plain
 * variable rather than an atomic: design.md places concurrent initialization
 * outside the host contract, and re-entry is a program fault either way. */
enum { LOKE_RT_INIT_IDLE = 0, LOKE_RT_INIT_RUNNING = 1, LOKE_RT_INIT_DONE = 2 };

static int32_t loke_rt_init_state = LOKE_RT_INIT_IDLE;

/* 1 when the caller should run the factories, 0 when initialization is already
 * complete. A factory that re-enters initialization does not return. */
int32_t loke_rt_v1_provider_init_begin(void) {
	if (loke_rt_init_state == LOKE_RT_INIT_DONE) {
		return 0;
	}
	if (loke_rt_init_state == LOKE_RT_INIT_RUNNING) {
		loke_rt_v1_abort("provider initialization re-entered itself");
	}
	loke_rt_init_state = LOKE_RT_INIT_RUNNING;
	return 1;
}

void loke_rt_v1_provider_init_end(void) {
	loke_rt_init_state = LOKE_RT_INIT_DONE;
}

/* design.md "Allocation failure": `.Panic` reports the requested size and the
 * allocator, which only the request knows. So each thread notes its last
 * request while the provider has refused it, and a request that succeeds
 * clears it. An arena refused by its parent is noted after the parent, so the
 * report names the request the program made.
 *
 * The note holds a refusal only while the failure is a status. Turning it into
 * an `Allocator_Error` takes the note into the error value, and turning an
 * error back into a status or a policy call restores it, so a failure the
 * program handled leaves nothing behind for a later report. */
static LOKE_RT_THREAD_LOCAL const loke_rt_allocator_v1 *refused_by;
static LOKE_RT_THREAD_LOCAL uint64_t refused_size;

static void *note_request(const loke_rt_allocator_v1 *a, uint64_t size, void *result) {
	refused_by = result == 0 ? a : 0;
	refused_size = size;
	return result;
}

/* A zero-size allocation succeeds without reaching the provider, whose NULL
 * means failure: `new` of an empty struct is not out of memory. The answer is
 * a non-null address at the requested alignment that nothing may dereference,
 * and freeing it is a no-op. */
void *loke_rt_v1_alloc(const loke_rt_allocator_v1 *a, uint64_t size, uint64_t align) {
	a = resolve(a);
	if (size == 0) {
		return (void *)(uintptr_t)(align == 0 ? 1 : align);
	}
	return note_request(a, size, a->ops->alloc(a->state, size, align));
}

void *loke_rt_v1_resize(
	const loke_rt_allocator_v1 *a, void *ptr, uint64_t old_size, uint64_t new_size, uint64_t align) {
	a = resolve(a);
	return note_request(a, new_size, a->ops->resize(a->state, ptr, old_size, new_size, align));
}

void loke_rt_v1_free(const loke_rt_allocator_v1 *a, void *ptr, uint64_t size, uint64_t align) {
	a = resolve(a);
	if (size == 0) {
		return;
	}
	a->ops->free(a->state, ptr, size, align);
}

/* The size an `Allocator_Error` carries, taken from the note: the refused
 * request, or `LOKE_RT_REFUSAL_UNSIZED` when the failure requested nothing. */
uint64_t loke_rt_v1_take_refusal(void) {
	uint64_t size = refused_by != 0 ? refused_size : LOKE_RT_REFUSAL_UNSIZED;
	refused_by = 0;
	return size;
}

/* An `Allocator_Error` becoming a status again: its size goes back into the
 * note, charged to `a`, the allocator the failing operation was given. A nil
 * error, or one that carries no size, notes nothing. */
void loke_rt_v1_restore_refusal(const loke_rt_allocator_v1 *a, uint64_t size) {
	int unsized = size == 0 || size == LOKE_RT_REFUSAL_UNSIZED;
	refused_by = unsized ? 0 : resolve(a);
	refused_size = size;
}

/* How a failure report names an allocator: its kind, and whether the build
 * selected it as the default. An address would mean nothing to the reader and
 * differ on every run. */
static const char *allocator_kind(const loke_rt_allocator_v1 *a) {
	const char *arena = loke_rt_arena_name(a);
	if (arena != 0) {
		return arena;
	}
	return a == &loke_rt_v1_default_allocator ? "the system heap" : "a program-defined allocator";
}

static const char *allocator_role(const loke_rt_allocator_v1 *a) {
	return a == loke_rt_selected && a != &loke_rt_v1_default_allocator ? ", the build-selected default" : "";
}

/* design.md "Allocation failure": an implicit allocation has nowhere to return
 * an error, so the *allocator's* failure policy decides. `.Panic` follows the
 * program strategy; `.Trap` terminates immediately under either strategy, which
 * is the whole meaning of "`.Panic` may unwind while `.Trap` does not". */
void loke_rt_v1_alloc_failed(const loke_rt_allocator_v1 *a) {
	char message[160];
	a = resolve(a);
	if (refused_by != 0) {
		snprintf(message, sizeof message, "allocation failed: %llu bytes requested from %s%s",
		         (unsigned long long)refused_size, allocator_kind(refused_by), allocator_role(refused_by));
	} else {
		snprintf(message, sizeof message, "allocation failed in %s%s, with no size requested", allocator_kind(a), allocator_role(a));
	}
	refused_by = 0;
	if (a->on_failure == LOKE_RT_ON_FAILURE_TRAP) {
		loke_rt_v1_abort(message);
	}
	loke_rt_v1_panic(message);
}

/* ponytail: the abort below is unreachable from checked Loke. The only provider
 * whose `reset` answers 0 is the system heap, and the region rules reject every
 * source form that would hand it to a `free_all` -- a parameterless body may not
 * hide a reset of pre-existing storage, and `main` takes no parameters, so no
 * promise chain can start. It stays because a future provider may answer 0, and
 * because a silent no-op here would be worse than a stop. */
void loke_rt_v1_reset(const loke_rt_allocator_v1 *a) {
	a = resolve(a);
	if (a->ops->reset(a->state) == 0) {
		loke_rt_v1_abort("this allocator does not support free_all");
	}
}
