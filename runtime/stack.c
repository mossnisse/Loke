/* The report of a stack overflow (compiler-guide.md "Stack size").
 *
 * An overflow is no panic: nothing unwinds, and the process ends as the system
 * ends it. On Windows that says nothing at all, so an executable's entry
 * installs a handler that writes one line and lets the exception go on. On
 * Linux the shell reports the signal, and there is no handler (comments.md
 * "A stack overflow is reported, not handled").
 */
#include "loke_rt.h"

#if defined(_WIN32)

#include <io.h>
#include <stdio.h>
#include <string.h>

/* The leading members of EXCEPTION_RECORD and EXCEPTION_POINTERS. */
typedef struct {
	unsigned long code;
} exception_record;

typedef struct {
	const exception_record *record;
} exception_pointers;

__declspec(dllimport) void *AddVectoredExceptionHandler(
	unsigned long first, long (*handler)(const exception_pointers *));
__declspec(dllimport) int SetThreadStackGuarantee(unsigned long *size);
__declspec(dllimport) void GetCurrentThreadStackLimits(uintptr_t *low, uintptr_t *high);
__declspec(dllimport) int WriteFile(
	void *file, const void *bytes, unsigned long count, unsigned long *written, void *overlapped);
__declspec(dllimport) void OutputDebugStringA(const char *text);

#define STATUS_STACK_OVERFLOW 0xC00000FDul
#define EXCEPTION_CONTINUE_SEARCH 0

/* What an overflow leaves the handler, and the system's own reporting after
 * it, to run on. */
#define RESERVED_FOR_REPORT (16ul * 1024)

static volatile int32_t enabled;

/* Runs on what is left of the stack, perhaps inside the heap or a C stream
 * with its lock held and its records half written, so it calls neither: it
 * writes to standard error's handle, which a program may have redirected. */
static long report_stack_overflow(const exception_pointers *exception) {
	if (exception->record->code != STATUS_STACK_OVERFLOW) {
		return EXCEPTION_CONTINUE_SEARCH;
	}
	uintptr_t low, high;
	GetCurrentThreadStackLimits(&low, &high);
	char digits[20];
	size_t first = sizeof digits;
	uintptr_t kib = (high - low) / 1024;
	do {
		digits[--first] = (char)('0' + kib % 10);
		kib /= 10;
	} while (kib != 0);

	static const char before[] = "loke: stack overflow: the thread used its whole stack of ";
	static const char after[] = " KiB\n";
	char text[sizeof before + sizeof digits + sizeof after];
	size_t used = sizeof before - 1;
	memcpy(text, before, used);
	memcpy(text + used, digits + first, sizeof digits - first);
	used += sizeof digits - first;
	memcpy(text + used, after, sizeof after);
	used += sizeof after - 1;

	if (_fileno(stderr) >= 0) {
		unsigned long written;
		WriteFile((void *)_get_osfhandle(_fileno(stderr)), text, (unsigned long)used, &written, 0);
	} else {
		/* As `loke_rt_err_write` does (compiler-guide.md "Windowed programs"). */
		OutputDebugStringA(text);
	}
	return EXCEPTION_CONTINUE_SEARCH;
}

/* A vectored handler, and the last of those, which the system calls before it
 * walks the stack for a frame's. The walk takes stack, a foreign frame may lack
 * the tables it needs, and the process's last-chance filter, at its end, is a
 * single slot that a crash reporter also wants. */
void loke_rt_v1_enable_stack_report(void) {
	enabled = AddVectoredExceptionHandler(0, report_stack_overflow) != 0;
}

void loke_rt_reserve_stack_report(void) {
	if (enabled) {
		unsigned long size = RESERVED_FOR_REPORT;
		SetThreadStackGuarantee(&size);
	}
}

#else

void loke_rt_v1_enable_stack_report(void) {
}

void loke_rt_reserve_stack_report(void) {
}

#endif
