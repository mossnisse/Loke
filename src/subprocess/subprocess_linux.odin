// `start` and `end` on Linux: a child with a deadline leads a process group,
// which holds every process it starts that does not leave it for a group of its
// own.
package subprocess

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sys/linux"

// What `kill` takes to end a child: the process group it leads, negated, or the
// child alone.
@(private)
Tree :: linux.Pid

@(private)
release :: proc(_: Tree) {}

// A sleep here lasts what it asks for.
@(private)
fine_timer :: proc(_: bool) {}

// Ends the child and everything still in a group it leads. The child is not yet
// waited for, so its number cannot have passed to another.
@(private)
end :: proc(_: os.Process, tree: Tree) {
	linux.kill(tree, .SIGKILL)
}

@(private = "file")
PR_SET_PDEATHSIG :: 1

// The stack limit this process started with, which a child gets back before
// it runs: the compiler raises its own, and a program it starts, whose threads
// the C library sizes by the limit, would otherwise inherit that.
inherited_stack_limit: Maybe(linux.RLimit)

// `os.process_start`, but with `ends_tree` the child leads a process group of
// its own, so `end` can reach every process it starts. It joins the group before
// it runs, as only it can once it has. Any other child stays in this process's
// group: a harness that gave `lokec` a deadline then ends what `lokec` started
// along with it, and what that started in turn. A group is outside the terminal's
// foreground one, so an interrupt that ends this process would pass its child
// by: each child is ended with the thread that started it, which `run` keeps
// waiting on it.
// Only the stdio of `desc` that `run` uses is read, its `stdin` and the
// `stdout` and `stderr` it passes. A `command[0]` with a `/` is looked up
// from `working_dir`, and any other on `PATH`.
@(private)
start :: proc(
	desc: os.Process_Desc,
	stdout, stderr: ^os.File,
	ends_tree: bool,
	ends_with_caller: bool,
) -> (
	process: os.Process,
	tree: Tree,
	err: os.Error,
) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if len(desc.command) == 0 {
		return {}, 0, os.General_Error.Invalid_Command
	}
	executable := executable_of(desc.command[0]) or_return
	arguments := cstrings_of(desc.command)
	environment: []cstring
	if desc.env == nil {
		environment = cstrings_of(os.environ(context.temp_allocator) or_return)
	} else {
		environment = cstrings_of(last_entries(desc.env))
	}
	working_dir: cstring
	if desc.working_dir != "" {
		working_dir = strings.clone_to_cstring(desc.working_dir, context.temp_allocator)
	}

	errno: linux.Errno
	// The child's stdio, which `dup2` leaves open across the `execve` that
	// closes every descriptor `core:os` opened, the pipes of children other
	// threads are starting among them.
	stdio := [3]linux.Fd{-1, linux.Fd(os.fd(stdout)), linux.Fd(os.fd(stderr))}
	if desc.stdin != nil {
		stdio[0] = linux.Fd(os.fd(desc.stdin))
	} else {
		if stdio[0], errno = linux.open("/dev/null", {.CLOEXEC}); errno != .NONE {
			return {}, 0, os.Platform_Error(errno)
		}
	}
	defer if desc.stdin == nil {
		linux.close(stdio[0])
	}

	// The child writes here what stopped it, and a successful `execve` closes it.
	report: [2]linux.Fd
	if errno = linux.pipe2(&report, {.CLOEXEC}); errno != .NONE {
		return {}, 0, os.Platform_Error(errno)
	}
	defer linux.close(report[0])
	pid: linux.Pid
	if pid, errno = linux.fork(); errno != .NONE {
		linux.close(report[1])
		return {}, 0, os.Platform_Error(errno)
	}
	if pid == 0 {
		// The other threads are not here, and one may have held the allocator's
		// lock: only system calls until `execve`.
		if ends_tree {
			errno = linux.setpgid(0, 0)
		}
		if errno == .NONE {
			errno = linux.prctl(PR_SET_PDEATHSIG, uint(linux.Signal.SIGKILL), 0, 0, 0)
		}
		for fd, target in stdio {
			if errno == .NONE {
				_, errno = linux.dup2(fd, linux.Fd(target))
			}
		}
		// Any other descriptor this process was itself started with, which
		// nothing here marked. A kernel before 5.11 cannot, and passes it on.
		linux.close_range(3, max(linux.Fd), {.CLOEXEC})
		if errno == .NONE && working_dir != nil {
			errno = linux.chdir(working_dir)
		}
		if limit, raised := inherited_stack_limit.?; raised && errno == .NONE {
			errno = linux.setrlimit(.STACK, &limit)
		}
		if errno == .NONE {
			errno = linux.execve(executable, raw_data(arguments), raw_data(environment))
		}
		linux.write(report[1], []u8{u8(errno)})
		linux.exit(126)
	}
	linux.close(report[1])

	failure: [1]u8
	read: int
	for errno = .EINTR; errno == .EINTR; {
		read, errno = linux.read(report[0], failure[:])
	}
	if read == 1 {
		linux.waitpid(pid, nil, {}, nil)
		return {}, 0, os.Platform_Error(linux.Errno(failure[0]))
	}
	// Without a handle, where the kernel has none to give, the wait goes by `pid`.
	process, _ = os.process_open(int(pid))
	return process, -pid if ends_tree else pid, nil
}

// What `execve` is to run for `name`: itself when it holds a `/`, else the
// first executable file of that name in a directory of `PATH`. That is found
// from this process's directory, so it is named by an absolute path: the child
// runs it from `working_dir`.
@(private = "file")
executable_of :: proc(name: string) -> (path: cstring, err: os.Error) {
	if strings.contains_rune(name, '/') {
		return strings.clone_to_cstring(name, context.temp_allocator), nil
	}
	directories := os.split_path_list(os.get_env("PATH", context.temp_allocator), context.temp_allocator) or_return
	current := os.get_working_directory(context.temp_allocator) or_return
	for directory in directories {
		// An empty entry is the current directory.
		base := "" if strings.has_prefix(directory, "/") else current
		candidate := strings.concatenate({base, "/", directory, "/", name}, context.temp_allocator)
		path = strings.clone_to_cstring(candidate, context.temp_allocator)
		if linux.access(path, linux.X_OK) == .NONE && os.is_file(candidate) {
			return path, nil
		}
	}
	return nil, os.General_Error.Not_Exist
}

// `list` as `execve` takes it, ended by a nil, in the temporary allocator.
@(private = "file")
cstrings_of :: proc(list: []string) -> []cstring {
	result := make([]cstring, len(list) + 1, context.temp_allocator)
	for entry, index in list {
		result[index] = strings.clone_to_cstring(entry, context.temp_allocator)
	}
	return result
}

// `KEY=VALUE` entries without those a later one replaces, in the temporary
// allocator: left in, the first for a key would be the one `getenv` finds, and
// `run` gives the last on every platform. Keys differ by case.
@(private = "file")
last_entries :: proc(environment: []string) -> []string {
	key_of :: proc(entry: string) -> string {
		equals := strings.index_byte(entry, '=')
		return entry if equals < 0 else entry[:equals]
	}
	kept := make([dynamic]string, 0, len(environment), context.temp_allocator)
	entries: for entry, index in environment {
		key := key_of(entry)
		for later in environment[index + 1:] {
			if key_of(later) == key {
				continue entries
			}
		}
		append(&kept, entry)
	}
	return kept[:]
}
