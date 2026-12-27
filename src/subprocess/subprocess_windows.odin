// `start` and `end` on Windows: the child runs in a job object, which holds
// every process it starts.
package subprocess

import "base:runtime"
import "core:os"
import "core:strings"
import win "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system", private = "file")
foreign kernel32 {
	CreateJobObjectW :: proc(attributes: ^win.SECURITY_ATTRIBUTES, name: win.LPCWSTR) -> win.HANDLE ---
	AssignProcessToJobObject :: proc(job: win.HANDLE, process: win.HANDLE) -> win.BOOL ---
	SetInformationJobObject :: proc(job: win.HANDLE, class: win.DWORD, info: rawptr, length: win.DWORD) -> win.BOOL ---
	TerminateJobObject :: proc(job: win.HANDLE, exit_code: win.UINT) -> win.BOOL ---
	InitializeProcThreadAttributeList :: proc(list: rawptr, count: win.DWORD, flags: win.DWORD, size: ^win.SIZE_T) -> win.BOOL ---
	UpdateProcThreadAttribute :: proc(
		list: rawptr, flags: win.DWORD, attribute: win.DWORD_PTR, value: rawptr, size: win.SIZE_T,
		previous: rawptr, return_size: ^win.SIZE_T,
	) -> win.BOOL ---
	DeleteProcThreadAttributeList :: proc(list: rawptr) ---
}

@(private = "file")
PROC_THREAD_ATTRIBUTE_HANDLE_LIST :: win.DWORD_PTR(0x20002)

// `STARTUPINFOEXW`.
@(private = "file")
Startup_Info_Ex :: struct {
	info:       win.STARTUPINFOW,
	attributes: rawptr,
}

@(private = "file")
JOB_OBJECT_EXTENDED_LIMIT_INFORMATION :: win.DWORD(9)

@(private = "file")
JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE :: win.DWORD(0x2000)

// `JOBOBJECT_EXTENDED_LIMIT_INFORMATION`.
@(private = "file")
Job_Limits :: struct {
	process_time, job_time:           i64,
	flags:                            win.DWORD,
	least_working_set, most_working_set: win.SIZE_T,
	active_processes:                 win.DWORD,
	affinity:                         win.SIZE_T,
	priority_class, scheduling_class: win.DWORD,
	io_counters:                      [6]u64,
	process_memory, job_memory:       win.SIZE_T,
	peak_process_memory, peak_job_memory: win.SIZE_T,
}

// Whether what runs in `job` ends when its last handle closes, as when this
// process ends.
@(private = "file")
set_ends_on_close :: proc(job: win.HANDLE, on: bool) {
	limits := Job_Limits{flags = on ? JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE : 0}
	SetInformationJobObject(job, JOB_OBJECT_EXTENDED_LIMIT_INFORMATION, &limits, size_of(limits))
}

// The job a child runs in, or nil when it could not be given one.
@(private)
Tree :: win.HANDLE

@(private)
release :: proc(job: Tree) {
	if job != nil {
		// What outlives a child that finished is left alone.
		set_ends_on_close(job, false)
		win.CloseHandle(job)
	}
}

// A 1 ms sleep otherwise lasts a timer tick, about 15 ms, which every launch
// would wait out and every 4 KB of output would drain by.
@(private)
fine_timer :: proc(on: bool) {
	if on {
		win.timeBeginPeriod(1)
	} else {
		win.timeEndPeriod(1)
	}
}

// Ends the child and, when it runs in `job`, everything it started.
@(private)
end :: proc(process: os.Process, job: win.HANDLE) {
	if job == nil || !TerminateJobObject(job, 9) {
		_ = os.process_kill(process)
	}
}

// `os.process_start`, but the child starts in a job of its own, so `end` can
// reach every process it starts. It is created suspended and joins the job
// before it runs, or a grandchild started at once could escape. A job that
// cannot be made or joined, as where a parent job forbids it, leaves `job` nil
// and the child alone to end. Jobs nest, so a child gets one whether or not its
// caller `ends_tree`. Only the stdio of `desc` that `run` uses is
// read, its `stdin` and the `stdout` and `stderr` it passes.
@(private)
start :: proc(
	desc: os.Process_Desc,
	stdout, stderr: ^os.File,
	ends_tree: bool,
	ends_with_caller: bool,
) -> (
	process: os.Process,
	job: win.HANDLE,
	err: os.Error,
) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	command_line := win.utf8_to_wstring(command_line_of(desc.command), context.temp_allocator)
	// A nil environment or directory means the parent's, so a failed conversion
	// must not reach the launch.
	environment: rawptr
	if desc.env != nil {
		environment = raw_data(win.utf8_to_utf16(environment_block_of(desc.env), context.temp_allocator))
		if environment == nil {
			return {}, nil, os.General_Error.Invalid_Command
		}
	}
	working_dir: win.wstring
	if desc.working_dir != "" {
		working_dir = win.utf8_to_wstring(desc.working_dir, context.temp_allocator)
		if working_dir == nil {
			return {}, nil, os.General_Error.Invalid_Dir
		}
	}
	stdin_handle := inheritable_stdin(desc.stdin) or_return
	defer win.CloseHandle(stdin_handle)

	// The child inherits its stdio and nothing else. Every inheritable handle
	// would otherwise go to it, among them the pipes of children other threads
	// are starting, and a child holding another's pipe keeps that one's reads
	// from their end for as long as it lives, past that one's deadline.
	inherited := [3]win.HANDLE{stdin_handle, win.HANDLE(os.fd(stdout)), win.HANDLE(os.fd(stderr))}
	list_size: win.SIZE_T
	InitializeProcThreadAttributeList(nil, 1, 0, &list_size)
	// An opaque structure holding pointers.
	list, _ := runtime.make_aligned([]byte, int(list_size), align_of(rawptr), context.temp_allocator)
	if !InitializeProcThreadAttributeList(raw_data(list), 1, 0, &list_size) {
		return {}, nil, os.Platform_Error(win.GetLastError())
	}
	defer DeleteProcThreadAttributeList(raw_data(list))
	if !UpdateProcThreadAttribute(
		raw_data(list), 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &inherited, size_of(inherited), nil, nil,
	) {
		return {}, nil, os.Platform_Error(win.GetLastError())
	}
	startup := Startup_Info_Ex {
		info = {
			cb = size_of(Startup_Info_Ex),
			hStdInput = stdin_handle,
			hStdOutput = inherited[1],
			hStdError = inherited[2],
			dwFlags = win.STARTF_USESTDHANDLES,
		},
		attributes = raw_data(list),
	}

	info: win.PROCESS_INFORMATION
	if !win.CreateProcessW(
		nil,
		command_line,
		nil,
		nil,
		true,
		win.CREATE_UNICODE_ENVIRONMENT | win.NORMAL_PRIORITY_CLASS | win.CREATE_SUSPENDED | win.EXTENDED_STARTUPINFO_PRESENT,
		environment,
		working_dir,
		&startup.info,
		&info,
	) {
		return {}, nil, os.Platform_Error(win.GetLastError())
	}
	defer win.CloseHandle(info.hThread)
	process = {pid = int(info.dwProcessId), handle = uintptr(info.hProcess)}
	job = CreateJobObjectW(nil, nil)
	if job != nil && !AssignProcessToJobObject(job, info.hProcess) {
		win.CloseHandle(job)
		job = nil
	}
	if job != nil && ends_with_caller {
		set_ends_on_close(job, true)
	}
	if win.ResumeThread(info.hThread) == max(win.DWORD) {
		err = os.Platform_Error(win.GetLastError())
		end(process, job)
		_, _ = os.process_wait(process)
		release(job)
		return {}, nil, err
	}
	return
}

// An inheritable handle for the child's stdin, of our own to close once the child
// has its copy: `stdin`, or `NUL`.
@(private = "file")
inheritable_stdin :: proc(stdin: ^os.File) -> (handle: win.HANDLE, err: os.Error) {
	if stdin != nil {
		this := win.GetCurrentProcess()
		if !win.DuplicateHandle(this, win.HANDLE(os.fd(stdin)), this, &handle, 0, true, win.DUPLICATE_SAME_ACCESS) {
			return nil, os.Platform_Error(win.GetLastError())
		}
		return handle, nil
	}
	handle = win.CreateFileW(
		win.L("NUL"),
		win.GENERIC_READ,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE,
		&win.SECURITY_ATTRIBUTES{nLength = size_of(win.SECURITY_ATTRIBUTES), bInheritHandle = true},
		win.OPEN_EXISTING,
		win.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	if handle == win.INVALID_HANDLE_VALUE {
		return nil, os.Platform_Error(win.GetLastError())
	}
	return handle, nil
}

// The command line `CommandLineToArgvW` and the C runtime split back into
// `command`, in the temporary allocator. An argument is quoted, as
// `os.process_start` quotes it, when it holds a character the C runtime or
// cmd.exe would read apart, and also when it is empty, which it drops.
@(private = "file")
command_line_of :: proc(command: []string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for arg, index in command {
		if index != 0 {
			strings.write_byte(&b, ' ')
		}
		if arg != "" && !strings.contains_any(arg, "()[]{}^=;!'+,`~\" \t") {
			strings.write_string(&b, arg)
			continue
		}
		// Backslashes are literal except before a quote, so a run of them before
		// one, or before the closing quote, is doubled.
		strings.write_byte(&b, '"')
		backslashes := 0
		for c in transmute([]byte)arg {
			switch c {
			case '\\':
				backslashes += 1
				continue
			case '"':
				backslashes = backslashes * 2 + 1
			}
			for _ in 0 ..< backslashes {
				strings.write_byte(&b, '\\')
			}
			backslashes = 0
			strings.write_byte(&b, c)
		}
		for _ in 0 ..< backslashes * 2 {
			strings.write_byte(&b, '\\')
		}
		strings.write_byte(&b, '"')
	}
	return strings.to_string(b)
}

// `KEY=VALUE` entries as an environment block, each ended by a NUL and the
// whole by another, in the temporary allocator. A later entry for a key
// replaces an earlier one, as `os.process_start` treats them, and keys differ
// only by more than case, as Windows reads them. A key may begin with `=`, as
// the per-drive directories Windows keeps do.
@(private = "file")
environment_block_of :: proc(environment: []string) -> string {
	key_of :: proc(entry: string) -> string {
		if len(entry) == 0 {
			return entry
		}
		equals := strings.index_byte(entry[1:], '=')
		return entry if equals < 0 else entry[:equals + 1]
	}
	b := strings.builder_make(context.temp_allocator)
	entries: for entry, index in environment {
		key := key_of(entry)
		for later in environment[index + 1:] {
			if strings.equal_fold(key_of(later), key) {
				continue entries
			}
		}
		strings.write_string(&b, entry)
		strings.write_byte(&b, 0)
	}
	strings.write_byte(&b, 0)
	return strings.to_string(b)
}
