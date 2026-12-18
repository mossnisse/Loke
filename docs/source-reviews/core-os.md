# Review of `core/os`

## Findings

### P2. The six process-state procedures are declared twice and their docs have drifted

[`process.loke`](../../core/os/process.loke#L20) puts the whole public surface inside the `when`: `get_environment`, `set_environment`, `unset_environment`, `working_directory`, `set_working_directory` and `executable_path` each have a Windows declaration and a Linux one with the same signature. The doc comments are written per arm and no longer agree. The Windows `get_environment` has [three paragraphs](../../core/os/process.loke#L22), including that a name or value that is not valid Unicode is `Invalid_Data` and that all three environment operations reject a bad name. The Linux one has [a single line](../../core/os/process.loke#L212), though the Linux arm implements both rules. `set_environment`'s comment is shortened the same way, and the other four procedures have none in either arm. The generated `api.loki` carries both sets under a `when`, 58 of its 124 lines.

Declare each public procedure once above the `when`, as `core:fs` does with [`open`](../../core/fs/fs.loke#L337) over `open_native`, and keep only private `*_native` procedures and bindings inside it. The environment procedures then share their one common step, and [`wide_environment_name`](../../core/os/process.loke#L168) and [`c_environment_name`](../../core/os/process.loke#L342) go:

```loke
/** ...the one doc comment... */
get_environment :: proc(
	name: string_view, allocator: Allocator = mem.default_allocator(),
) -> Result(Option(string), io.Error) {
	check_environment_name(name) or_return;
	return get_environment_native(name, allocator);
}
```

The source stays about the same length: six short wrappers come in, two helpers and the second set of comments go out. What it buys is one documented signature per procedure, an interface file without a `when`, and a place for the missing comments ([the spec](../standard-library.md#coreos-additions) has a sentence for each, such as `set_working_directory` answering `Invalid_Path` for an existing file).

### P3. `wide_buffer` and `byte_buffer` are switches around one expression

[`wide_buffer`](../../core/os/process.loke#L186) and [`byte_buffer`](../../core/os/process.loke#L362) switch on `try_make` to move the array out or replace the error. `or_return` with a replacement does that, as `copy_utf8` a few lines below already does and as `core:fs` writes the same allocation ([`walk_path_native`](../../core/fs/fs.loke#L1257)):

```loke
@(private)
wide_buffer :: proc(count: int, operation: io.Operation) -> Result([dynamic]u16, io.Error) {
	return try_make([dynamic]u16, count, count, mem.default_allocator())
		or_return io.from_allocator_error(operation);
}
```

Each body drops from six lines to two. A probe with this body compiled and returned the array.

### P3. `Args_Iterator.next` and `view_at` repeat the lookup and disagree about the impossible case

[`next`](../../core/os/os.loke#L71) and [`view_at`](../../core/os/os.loke#L87) both call `rt_args_get`, test for null and build the view with `unsafe.string_view`. The comment says the `.none` from that call is unreachable, yet the two treat it differently: iteration would end early, and `view_at` would answer `""`. One private lookup removes the repetition and the difference:

```loke
@(private)
argument :: proc(index: int) -> Option(string_view) {
	len := 0;
	bytes := rt_args_get(index, &mut len);
	if (bytes == nil) { return .none; }
	return unsafe.string_view(bytes, len);
}

view_at :: proc(index: int) -> string_view {
	return argument(index) or_else panic("index out of range");
}

next :: proc(self: inout Args_Iterator) -> Option(string_view) {
	found := argument(self.next_index);
	if (found != .none) { self.next_index += 1; }
	return found;
}
```

A probe with these three bodies iterated the arguments and panicked on an index out of range as before.

### P3. Two comments in `os.loke` are stale or doubled

The [file comment](../../core/os/os.loke#L7) says startup "converts the incoming UTF-16 argument vector", which is the Windows half only; on Linux the runtime replaces invalid bytes in a byte vector ([args.c](../../runtime/args.c)). Say "the native argument vector". Above [`at`](../../core/os/os.loke#L54), the doc comment and the `//` comment under it both state that an out-of-range index panics; the second needs only its two citations.

## Structure and cost

- `os.loke` is as small as it can be: `Args` is an empty record over two runtime getters, with no initializer and no storage. Each read validates the argument's UTF-8 again inside `unsafe.string_view`, because the language has no unchecked constructor for a view. That is linear in the argument's length and not worth an API to avoid.
- The stack buffer first, heap only on overflow, in `get_environment`, `working_directory` and `executable_path` is right: the common call allocates only its result. The five grow-and-retry loops look alike but should stay separate. Each platform call reports "too small" differently (the needed size, a zero that also means failure or an empty value, a silent fill, `ERANGE`), so one generic loop would need a capture literal per caller and would save about as many lines as it adds.
- `wide`, `from_wide` and `c_text` each end in the same two lines that turn a `utf16.Error` or `cstrings.Error` into `Out_Of_Memory` or `Invalid_Data`. `core:fs` has the same lines as `from_utf16_error`, `wide_path` and `c_path`, `core:process` as `wide` and `c_text`, and `core:term` once. `from_last_error` and `errno_error`, with their own `GetLastError` and `__errno_location` bindings, exist in fs, os, process and term. They cannot be shared without becoming public, since Loke has package and public visibility only ([the note on `io.make_error`](../../core/io/io.loke#L108)). A last-platform-error constructor beside `io.from_native_code` would remove the binding and the helper from all four packages. That is an `io` decision, noted here for whoever reviews it.
- `core:process` restates the environment name rule in its own `validate_environment` rather than calling [`check_environment_name`](../../core/os/process.loke#L391), for the same visibility reason. The duplicate is two lines.
- The file holding process state is named `process.loke` beside a package named `core:process` that does something else. `environment.loke` or `state.loke` would stop the two being confused.
- The Linux arm was read but not compiled: `lokec` builds only for its host. No timing was measured.
