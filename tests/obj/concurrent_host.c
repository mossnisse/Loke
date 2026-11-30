/* The threaded host for `tests/obj/concurrentlib`.
 *
 * Each worker thunk attaches and detaches explicitly around its one call
 * (design.md "Values that outlive every scope"); the export it calls would
 * attach the thread too, and attaching again does nothing.
 *
 * There is no join here, and that is deliberate: waiting would need a platform
 * header this runtime does not use, and the wait it would replace is itself one
 * of the things under test. `conc_check` spins on an atomic counter the workers
 * increment, so the synchronisation being tested is the synchronisation being
 * used.
 *
 * The threads start as `host_thread.h` starts them, and are deliberately not
 * closed: the process exits immediately after the check. */
#include "host_thread.h"

void loke_rt_v1_thread_attach(void);
void loke_rt_v1_thread_detach(void);

void conc_worker(int index, int iterations);
int conc_check(int threads, int iterations);

enum { THREADS = 8, ITERATIONS = 20000 };

static int worker_index[THREADS];

static host_thread_result HOST_THREAD_CALL worker(void *argument) {
	int index = *(int *)argument;
	loke_rt_v1_thread_attach();
	conc_worker(index, ITERATIONS);
	loke_rt_v1_thread_detach();
	return 0;
}

int main(void) {
	int i;
	int status;
	loke_rt_v1_thread_attach();
	for (i = 0; i < THREADS; i += 1) {
		worker_index[i] = i;
		if (!host_thread_start(worker, &worker_index[i])) {
			loke_rt_v1_thread_detach();
			/* A thread that never started would make the check spin, so this is a
			 * failure of the harness rather than of what it tests. */
			return 90;
		}
	}
	status = conc_check(THREADS, ITERATIONS);
	loke_rt_v1_thread_detach();
	return status;
}
