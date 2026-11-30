/* Starting a thread from a test host with no platform header beyond the C
 * library's: the CRT's `_beginthreadex` on Windows, rather than `CreateThread`,
 * and pthreads elsewhere. An entry is written
 *
 *     static host_thread_result HOST_THREAD_CALL worker(void *argument)
 *
 * and returns 0. A host never joins its threads: it waits on an atomic flag
 * they set, which is itself under test, and the process exits after the check.
 * `host_thread_start` answers 0 when the thread could not start. */
#ifndef HOST_THREAD_H
#define HOST_THREAD_H

#if defined(_WIN32)
#include <process.h>

typedef unsigned host_thread_result;
#define HOST_THREAD_CALL __stdcall

static int host_thread_start(host_thread_result (HOST_THREAD_CALL *entry)(void *), void *argument) {
	return _beginthreadex(0, 0, entry, argument, 0, 0) != 0;
}
#else
#include <pthread.h>

typedef void *host_thread_result;
#define HOST_THREAD_CALL

static int host_thread_start(host_thread_result (*entry)(void *), void *argument) {
	pthread_t thread;
	return pthread_create(&thread, 0, entry, argument) == 0;
}
#endif

#endif
