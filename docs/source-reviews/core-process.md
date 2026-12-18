# Review of `core/process`

## Findings

### P2. Both `spawn_native`s repeat the handle setup and the `Child` assembly

The Windows and Linux `spawn_native` each open the three standard handles with the same 13 lines ([Windows](../../core/process/process.loke#L469), [Linux](../../core/process/process.loke#L904)) and each end with the same 10 lines that build the `Child` from the parent ends and clear `handles.parent` so the deferred `close_all` leaves them alone ([Windows](../../core/process/process.loke#L527), [Linux](../../core/process/process.loke#L947)). Only the process handle and id differ. The loop also spells out a `switch` whose `.err` arm forwards the error, which is `or_return`.

Move both pieces beside [`close_all`](../../core/process/process.loke#L309), where the `Handles` type they work on already lives:

```loke
@(private)
open_standard :: proc(command: Command, handles: inout Handles) -> Status(io.Error) {
	modes := [3]Stdio{command.stdin, command.stdout, command.stderr};
	foreach (mode, index in modes[:].indexed()) {
		opened := standard_handle(mode, index) or_return;
		handles.child[index] = opened[0];
		handles.parent[index] = opened[1];
	}
}

// The `Child` takes the parent ends, so `close_all` no longer sees them.
@(private)
adopt :: proc(handles: inout Handles, process: Handle, id: u32) -> Child {
	parent := exchange(inout handles.parent, {});
	return Child{Pipe{parent[0], true}, Pipe{parent[1], false}, Pipe{parent[2], false}, process, id, .none};
}
```

Each `spawn_native` then keeps `handles: Handles = {}; defer close_all(handles); open_standard(command, inout handles) or_return;` and ends in `return adopt(inout handles, information.process, information.id);` or `return adopt(inout handles, Handle(id), u32(id));`. The order of work and of errors is unchanged. A copy of the package with the Windows arm changed this way built and ran `output`, `run`, a missing program and an argument holding U+0000 with the same results. The file gets about 20 lines shorter, and which pipe is written and which is read is stated once.

### P3. A program path is copied three times on Linux before `exec`

[`find_program`](../../core/process/process.loke#L250) returns an owned `string`. [`anchored`](../../core/process/process.loke#L962) copies it again with `strings.try_copy` when it needs no anchoring, which is every spawn without a `directory` and every absolute program, and [`spawn_native`](../../core/process/process.loke#L874) copies the result a third time into the `C_String` it actually uses. In the anchoring case the joined text is finished into a `string` only to be copied likewise.

Let `anchored` return the `C_String`: `return c_text(program);` on the first path and `return c_text(joined.view());` on the second. One allocation and copy per spawn goes away, with the `try_finish` and one `or_return oom`. The `switch` on `os.working_directory()` in the same procedure only rewrites the error's operation, and drops the native number while doing so. A mapper states that in one line and keeps the number:

```loke
here := os.working_directory() or_return respawned;
// respawned :: proc(error: io.Error) -> io.Error {
//     return io.make_error(io.code_of(error), .Spawn, io.native_code_of(error));
// }
```

### P3. The report pipe's cleanup carries a sentinel it does not need

In the Linux [`spawn_native`](../../core/process/process.loke#L917) both ends of `report` get a `defer` guarded by `!= NO_HANDLE`, and after the fork the write end is closed by hand and set to `NO_HANDLE` so its `defer` skips it. `report[0]` is never reset, so its guard is always true. The write end can be closed right after the fork on both the failure path and the success path, since `failure` has already captured `errno`:

```loke
report := open_pipe() or_return;
defer close_handle(report[0]);
...
failure := rt_errno()^;
if (inherits) { rt_environment_unlock(); }
close_handle(report[1]);
if (id < 0) { return .err(io.from_native_code(u32(failure), .Spawn)); }
code := started(report[0]);
```

Four lines become two and no element of `report` changes meaning part way through.

### P3. The attribute list is allocated through a five-line `switch`

The Windows `spawn_native` [declares `attributes` empty and fills it from a `switch` on `try_make`](../../core/process/process.loke#L495). The rest of the file writes a replaced allocation failure as `or_return oom`, and `core:fs` writes this exact case as one statement ([`walk_path_native`](../../core/fs/fs.loke#L1257)):

```loke
attributes := try_make([dynamic]u64, size / 8 + 1, size / 8 + 1, mem.default_allocator())
	or_return io.from_allocator_error(.Spawn);
```

### P3. `start` and `abandon` never return but are not declared `-> !`

The comment on [`start`](../../core/process/process.loke#L989) says it ends in `exec` or `_exit`, and [`abandon`](../../core/process/process.loke#L1021) ends in [`rt_exit_now`](../../core/process/process.loke#L774), which is bound without a result while `core:os` binds `exit` as `-> !`. Declare all three `-> !`. The compiler then checks what the comment promises, and the reader of `if (id == 0) { start(...); }` in `spawn_native` sees that the lines after it are the parent's alone.

### P3. The joining separator is a constant `core:path` already answers

[`SEPARATOR`](../../core/process/process.loke#L324) exists on both platforms only for [one append in `find_program`](../../core/process/process.loke#L274). The package already imports `core:path` for `extension`, and `candidate.try_append(path.separator())` appends the same character, so the two constants can go. `anchored` writes `"/"` directly for the same job.

### P3. `spawn` and `run` have no doc comments

`api.loki` is how a bundled package is meant to be read, and it shows `spawn :: proc(command: Command) -> Result(Child, io.Error) ---;` with nothing above it. What sits over [`spawn`](../../core/process/process.loke#L136) is a `//` comment about allocation. Give `spawn` a `///` comment with what a caller cannot guess from the signature: it writes out `core:fmt`'s buffered standard output first, the child receives the three standard handles and nothing else, and the error's operation is `Spawn`. [`run`](../../core/process/process.loke#L165) needs one line. `output` is the model.

### P3. Stripping quotes from `PATH` entries is not in the spec

On Windows [`find_program`](../../core/process/process.loke#L269) trims `"` from both ends of each `PATH` entry before using it. [The program rule](../standard-library.md#coreprocess) says only that entries are separated by `;` and an empty one is skipped. An entry of two quotes is therefore skipped as empty, and a quoted entry containing `;` is split before the quotes are seen. Add the sentence to the spec, or drop `PATH_QUOTES` and the `trim` if the leniency is not wanted. On Linux the constant is empty and the call does nothing.

## Structure and cost

- The shared half is well arranged and should stay: `spawn`, `find_program`, `validate_environment`, `Child` and `Pipe` are written once over seven per-platform constants and ten private procedures (`spawn_native`, `standard_handle`, `wait_native`, `kill_native`, `release_process`, `is_program`, `read_native`, `write_native`, `close_handle` and `from_last_error`). One file with one `when` is the house rule ([Libraries](../linux-support.md#libraries)), so no split by file name is proposed.
- Overlap with `core:fs`, for the fs reviewer. `Pipe.close`, `is_open`, `read` and `write` are `fs.File`'s four methods nearly line for line, and under them [`read_native`](../../core/process/process.loke#L713), `write_native`, `MAX_CHUNK`, `close_handle`, `from_last_error`, [`wide`](../../core/process/process.loke#L589) and [`c_text`](../../core/process/process.loke#L1125) repeat fs's [`read_native`](../../core/fs/fs.loke#L939), `write_native`, `close_handle`, `wide_path` and `c_path`, on both platforms. `core:term` has a third copy of the read and write pair. [`same_name` and `ascii_lower`](../../core/process/process.loke#L231) are fs's [`same_ascii_folded`](../../core/fs/fs.loke#L656) and `ascii_lower`. That is about 120 lines here. Loke has package and public visibility only ([the note on `io.make_error`](../../core/io/io.loke#L108)), so sharing needs public API: an `fs.File` built from a native handle would let `Pipe` wrap one, and a last-platform-error constructor beside `io.from_native_code` would replace the `GetLastError` and `__errno_location` bindings in fs, os, process and term. Both are decisions for those packages.
- Overlap with `core:os`. The Linux arm binds the runtime's environment lock, `chdir` and `errno` a second time, and both arms repeat os's `wide`, `c_text` and error helpers with the operation fixed to `Spawn`. `validate_environment` restates the name rule of os's `check_environment_name` and leaves U+0000 to the encoder, with the same result. The two files also test the encoder's error from opposite ends (`== .Contains_Zero` here, `== .Out_Of_Memory` there).
- Two conventions make a zero `Handle` mean closed on Linux: fs stores the descriptor plus one, and this package lifts every descriptor it keeps above 2 with `lifted`. `lifted` is needed anyway so that `dup2` in the child never overwrites an end it still has to place, so the difference is not worth removing.
- `output` reading stderr on a second thread inside a `parallel` block is the shortest correct form. Overlapped I/O on Windows and `poll` on Linux would save the thread and cost two more native paths.
- Considered and not recommended: a fixed stack buffer for the one-entry attribute list (the size query is the documented contract, and one allocation is nothing beside `CreateProcessW`); `SearchPathW` for the `PATH` lookup (its matching rules are its own, not the documented ones); marking descriptors close-on-exec with `close_range` instead of closing them (needs Linux 5.11, where the present calls need 5.9); a set for duplicate environment names (the quadratic scan compares lengths first and the list is short).
- `environment_block` allocates one UTF-16 buffer per variable because `utf16.encode` only returns a new array and rejects the zeros a block is joined with. An appending encoder in `core:encoding/utf16` would make it one buffer. This is an expectation from the code, not a measurement, and the cost is small beside starting a process.
- The Linux arm could not be compiled on this Windows host, since `lokec` builds only for its own target. Its proposals were checked as language features in separate probes: a `-> !` procedure ending in a diverging foreign call, `defer` of a call whose result is discarded, an `or_return` mapper, and `try_append(path.separator())`.
