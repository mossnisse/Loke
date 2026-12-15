package lokec

import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:testing"

import "subprocess"

foreign import kernel32_handles "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32_handles {
	GetProcessHandleCount :: proc(process: win.HANDLE, count: ^win.DWORD) -> win.BOOL ---
}

// The shell the subprocess tests give their scripts to, and the scripts.
SUBPROCESS_SHELL :: "cmd.exe"
SUBPROCESS_SHELL_FLAG :: "/c"
// Writes `begun`, then waits on a process of its own for a minute.
SUBPROCESS_WAITS_ON_A_CHILD :: "echo begun& ping -n 60 127.0.0.1 >nul"
// After a command that writes, keeps the child running for a minute.
SUBPROCESS_THEN_WAITS :: "& ping -n 60 127.0.0.1 >nul"
SUBPROCESS_LIVES_TWO_SECONDS :: "ping -n 3 127.0.0.1 >nul"
// Writes `output` without end.
SUBPROCESS_KEEPS_WRITING :: "for /l %i in (0,0,1) do @echo output"

open_handle_count :: proc() -> int {
	count: win.DWORD
	GetProcessHandleCount(win.GetCurrentProcess(), &count)
	return int(count)
}

// A nil environment or directory means the parent's, so one that cannot convert
// fails rather than letting the child run with the parent's.
@(test)
subprocess_run_rejects_text_it_cannot_convert :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	_, _, _, env_err := subprocess.run(os.Process_Desc{command = {"cmd.exe", "/c", "exit 0"}, env = {"LOKE_BAD=\xff"}}, context.temp_allocator)
	testing.expectf(t, env_err != nil, "an environment entry with an invalid byte was reported as %v", env_err)
	_, _, _, dir_err := subprocess.run(os.Process_Desc{command = {"cmd.exe", "/c", "exit 0"}, working_dir = "\xff"}, context.temp_allocator)
	testing.expectf(t, dir_err != nil, "a working directory with an invalid byte was reported as %v", dir_err)
}

// Windows reads environment keys without regard to case.
@(test)
subprocess_run_replaces_an_entry_of_another_case :: proc(t: ^testing.T) {
	sync.mutex_guard(&subprocess_launching)
	child := os.Process_Desc{command = {"cmd.exe", "/c", "echo %LOKE_CASE%"}, env = {"LOKE_case=first", "LOKE_CASE=second"}}
	_, stdout, _, err := subprocess.run(child, context.temp_allocator)
	testing.expectf(t, err == nil, "cannot run the child: %v", err)
	testing.expectf(t, strings.trim_space(string(stdout)) == "second", "the child saw %q", string(stdout))
}
