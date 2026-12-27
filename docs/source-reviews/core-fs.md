# Review of `core/fs`

## Findings

### P2. Split the file in three, and let the backends be private by default — declined

[`fs.loke`](../../core/fs/fs.loke) is 2,021 lines: the portable front to line 695, the Windows backend from [line 698](../../core/fs/fs.loke#L698), the Linux backend from [line 1391](../../core/fs/fs.loke#L1391). Both backends sit at column zero inside one `when`/`else` whose braces are 690 lines apart, and about 25 names (`open_native`, `close_handle`, `kind_of`, `modified_time`, `is_separator`, `Handle`, ...) are defined twice in the same file, so a search for a definition gives two hits and the reader has to scroll to learn which arm each is in.

The file is `@(public) package fs;`, so every backend declaration carries `@(private)`: 160 of them below line 698. Visibility defaults per file, not per package: a two-file probe package with `@(public) package lib;` in one file and a plain `package lib;` in the other compiled, and a declaration in the plain file was refused from outside with `L0336`. So move each backend into its own file with a plain package clause:

- `fs.loke`: the portable front, as now.
- `fs_windows.loke`: `package fs;` and one `when (LOKE_OS == .Windows) { ... }` around everything.
- `fs_linux.loke`: the same for the other arm.

All 160 attributes go (many are a line of their own), a forgotten attribute can no longer export a binding, and each file reads on its own. The files that use `core:unsafe` import it themselves ([design.md "The `unsafe` package"](../design.md#the-unsafe-package)); `fs_test.loke` already shows a second file of the package using the first one's other imports. The only public declarations in the backends today are the two `Directory_Reader`s, which the next finding moves to the front. The [header comment](../../core/fs/fs.loke#L15) that says "in this one file" changes with it, and should list the seam instead: the names a backend supplies.

`core:os` already spreads a package over two files with a file-scope `when` in one. `core:process` (1,202 lines) and `core:term` (1,127) keep one file and face the same question.

### P2. `Directory_Reader` is declared twice, and the public interface carries a `when` — fixed

The struct, its `release`, `close`, and `next`, and their doc comments are written once per platform: [Windows](../../core/fs/fs.loke#L1286), [Linux](../../core/fs/fs.loke#L1931). The eight-line contract of `next` is duplicated word for word, and the generated [`api.loki`](../../core/fs/api.loki#L308) ends with a `when (LOKE_OS == .Windows) { ... } else { ... }` holding two identical public declarations. Every other public procedure avoids this by forwarding to a `_native` procedure from one documented definition.

Do the same here. The front declares the type and its three members once; each backend supplies a private state record and two procedures:

```loke
/// The open enumeration `read_directory` returns.
@(move_only) Directory_Reader :: struct {
	@(private) search: Search,                  // per platform
	@(private) name:   strings.String_Builder,
}

impl Directory_Reader {
	release :: hook(drop) proc(self: inout Directory_Reader) { _ = self.close(); }

	close :: proc(self: inout Directory_Reader) -> Status(io.Error) {
		return close_search(inout self.search);
	}

	next :: proc(self: inout Directory_Reader) -> Result(Option(Directory_Entry), io.Error) {
		switch (next_native(inout self.search, inout self.name) or_return) {
		case .some(kind): return .ok(.some(Directory_Entry{self.name.view(), kind}));
		case .none:       return .ok(.none);
		}
	}
}
```

`Search` is `{handle, pending, data}` on Windows and `{stream}` on Linux; `next_native` fills `name` and answers the kind. About 25 duplicated lines go, the doc comments cannot drift apart, and the interface file loses its `when`. The sketch was not compiled.

### P2. `read_bytes` reads a file 4 KiB at a time and copies every byte twice — fixed

[`read_bytes`](../../core/fs/fs.loke#L365) hands the file to [`io.read_to_end`](../../core/io/io.loke#L308), which is written for a stream of unknown length: it reads into a 4,096-byte stack buffer and appends that to an array grown from empty. For a file that is one system call per 4 KiB, a copy from the chunk into the array, and the copies of geometric growth on top. A file knows its size.

Measured on Windows with a warm cache, a 128 MiB file, three rounds, at `-opt=speed`: `fs.read_bytes` took 167 to 199 ms; a loop that asks `file.metadata()` for the size, makes the array at that length, and reads straight into it took 46 to 66 ms. The default optimization level gave the same ratio.

Change `read_bytes` to:

1. Ask the handle for its size, with `(file.metadata() or_else Metadata{}).size` so a handle that cannot say (a device, a pipe) reads as a stream from empty.
2. Answer `Limit_Exceeded` at once when a positive `limit` is below the size, before reading anything.
3. `try_make` the array at that length with the caller's allocator and loop `file.read(bytes[mut filled:])` until it is full or the file ends, then `resize` down to what arrived.
4. Read whatever is left (a file that grew, or a Linux `/proc` entry that reports size zero) with the existing chunk loop under the remaining limit.

Step 4 wants an `io` procedure that appends to a caller's array; today `read_to_end` only returns a new one. The alternative that helps every reader is to make `io.read_to_end` read into the array's own tail instead of through the stack chunk, and have `read_bytes` only reserve first; that belongs to the `core:io` review. `read_text` inherits the gain. The [whole-file contract](../standard-library.md#whole-file-convenience) is unchanged.

### P2. The Windows directory walk asks for 8.3 names nobody reads — fixed

[`read_directory_native`](../../core/fs/fs.loke#L1358) opens the search with [`FindFirstFileW`](../../core/fs/fs.loke#L795), which fills the short alternate name of every entry and fetches entries in small batches. `Find_Data.alternate` is never read. `FindFirstFileExW` with the information level `FindExInfoBasic` (1) skips the short name, and its flag `FIND_FIRST_EX_LARGE_FETCH` (2) uses a larger buffer per kernel call; both exist since Windows 7, and the record and `FindNextFileW` loop stay as they are.

Measured on a 19,120-entry system directory, warm, bare find loops with no decoding: `FindFirstFileW` 39 to 42 ms, `FindFirstFileExW` basic 19 ms, basic with large fetch 15 to 16 ms. `fs.read_directory` over the same directory took 44 to 49 ms, so the walk should roughly halve. The change is one binding, two constants, and the call in `read_directory_native`; the `ERROR_FILE_NOT_FOUND` case for an empty root is reported the same way by both calls and should be kept under test.

### P3. Eight forwarding procedures stand between `File` and the two transfers — fixed

`File.read`, `write`, `read_at`, and `write_at` call `read_handle`, `write_handle`, `read_handle_at`, and `write_handle_at`. On [Linux](../../core/fs/fs.loke#L1607) all four only forward to `read_native` or `write_native`, which already take an offset with `AT_POSITION` meaning "at the position". On [Windows](../../core/fs/fs.loke#L927) two pass `nil` and two build an `Overlapped`.

Make the seam one procedure per direction, `read_handle(handle, destination, offset: i64)` and `write_handle(handle, source, offset: i64)`, with `AT_POSITION :: i64(-1)` declared once in the front (a real offset is at most `MAX_FILE_SIZE`, so never negative). The front passes `AT_POSITION` or `i64(offset)`. The Windows body becomes:

```loke
place: Overlapped = {};
overlapped: rawptr = nil;
if (offset != AT_POSITION) { place = at_offset(offset); overlapped = &mut place; }
```

Eight procedures and about 30 lines go, and the seam names line up with `seek_handle`, `flush_handle`, and `lock_handle` instead of mixing `_handle` and `_native` for handle operations.

### P3. The Windows backend casts constants that convert on their own, and chains `if`s where the Linux backend switches — fixed

About thirty uses wrap an untyped constant in a conversion: `u32(SHARE_ALL)`, `u32(GENERIC_WRITE) | u32(DELETE)`, `access |= u32(GENERIC_READ)`, `u16(FILE_RENAME_FLAG_REPLACE_IF_EXISTS) | ...`. An untyped constant converts to the expected integer type by itself; a probe with the same shapes (argument, `|=`, conditional expression, `&` against a `u32`, `|` of constants up to `0x80000000`) compiled and printed the right values. The casts can all go; only [`flags :=`](../../core/fs/fs.loke#L1136) needs to become `flags: u32 =`. The Linux backend already writes `rt_statx(directory, name, AT_SYMLINK_NOFOLLOW, METADATA_FIELDS, ...)` with no casts; its one leftover is `i32(LOCK_UN)`.

Two spots state by enumeration what the Linux backend states directly:

- [`open_native`](../../core/fs/fs.loke#L886) picks the disposition with a four-arm `if`/`else if` chain; the [Linux one](../../core/fs/fs.loke#L1587) uses `switch (options.disposition)`, which also makes a new member a compile error instead of a silent `OPEN_EXISTING`. The access tests above it read better as `!= .Write` and `!= .Read`, the spelling `File.read` and `File.write` use.
- [`seek_handle`](../../core/fs/fs.loke#L986) maps the origin with two `if`s. `FILE_BEGIN`, `FILE_CURRENT`, and `FILE_END` are 0, 1, and 2 in `Seek_Origin`'s order, as `SEEK_SET` and its siblings are, so `u32(int(origin))` under the comment the [Linux version](../../core/fs/fs.loke#L1657) already has does it.

### P3. Twenty-odd blocks only turn a failed call into an error — fixed

The shape `if (rt_x(...) == 0) { return .err(from_last_error(.Op)); }` ends eleven Windows procedures (`close_handle`, `flush_handle`, `set_size_handle`, `unlock_native`, both metadata calls, `remove_native`, `rename_handle`, `create_directory_native`, `remove_directory_native`, the reader's `close`), and its `!= 0` twin with `errno_error` ends about ten Linux ones. One private helper per backend removes the block:

```loke
check :: proc(succeeded: bool, operation: io.Operation) -> Status(io.Error) {
	if (!succeeded) { return .err(from_last_error(operation)); }
}

remove_native :: proc(path: string_view) -> Status(io.Error) {
	wide := wide_path(path, .Remove) or_return;
	return check(rt_delete_file(unsafe.raw_data(wide)) != 0, .Remove);
}
```

The argument is evaluated before the helper reads the thread's last error, so nothing can come between. About 40 lines go. While there, give the Linux `errno_error` the name `from_last_error`, as `core:process` does on both platforms, so the two backends define the same helper names.

### P3. Metadata conversion is written twice on Windows, and time saturation twice across platforms — fixed

[`metadata_handle`](../../core/fs/fs.loke#L1055) and [`metadata_native`](../../core/fs/fs.loke#L1068) end in the same five-line `Metadata{kind_of(...), (u64(high) << 32) | u64(low), modified_time(...)}`. A private `metadata_of(attributes, size_high, size_low, written)` states it once.

The two `modified_time`s saturate in different ways: [Windows](../../core/fs/fs.loke#L1100) with three range tests in `i64`, [Linux](../../core/fs/fs.loke#L1765) by summing in `i128` and clamping. Put the clamp in the front as `saturated_time(nanoseconds: i128) -> time.Time` and both backends reduce to their own "not recorded" test plus one line; on Windows `saturated_time((i128(ticks) - FILETIME_UNIX_EPOCH) * 100)` with `ticks` read as a `u64`, which sends a top-bit-set value to the late end as the `ticks < 0` branch does now. It also fixes a gap in coverage: the only [saturation test](../../core/fs/fs_test.loke#L23) is inside `when (LOKE_OS != .Windows)` because it builds a `Statx`, so on Windows `lokec core\fs -test` runs one test and the Windows arithmetic has none. A test of `saturated_time` runs on both.

### P3. Error numbers as bare literals, two dead tests, and an unused constant — fixed

- [`next`](../../core/fs/fs.loke#L1335) compares against `18` and [`read_directory_native`](../../core/fs/fs.loke#L1377) against `2`, each explained by a comment, while [`ERROR_LOCK_VIOLATION`](../../core/fs/fs.loke#L735) has a name. Name `ERROR_NO_MORE_FILES` and `ERROR_FILE_NOT_FOUND` beside it. Both sites also build an `io.Error` only to ask it for its native code back; read `code := rt_last_error()` first and build the error on the failing path, as the Linux backend does with `code := errno()`.
- `Directory_Reader.close` and `next` test [`self.handle == INVALID_HANDLE`](../../core/fs/fs.loke#L1307). The handle is assigned only [after that value is ruled out](../../core/fs/fs.loke#L1380), so the test is never true; `NO_HANDLE` alone is enough.
- [`EEXIST`](../../core/fs/fs.loke#L1487) is declared and never used.

### P3. `scratch_join` copies one string through a builder, and `walk_path_native` sizes with an extra call — fixed

[`walk_path_native`](../../core/fs/fs.loke#L1247) on Windows and its [Linux twin](../../core/fs/fs.loke#L1902) return `scratch_join([]string_view{path}, operation)`: a builder allocation, then `try_finish`'s validation and second allocation, to copy one string. `strings.try_copy(path) or_return io.from_allocator_error(operation)` is the single allocation, and the spelling [`read_text`](../../core/fs/fs.loke#L393) already uses.

The Windows procedure calls `GetFullPathNameW` once for the size and again to fill a heap buffer. Its comment says this is "the same size, fill, and retry as `core:os`'s working directory", but [`os.working_directory`](../../core/os/process.loke#L89) starts with a 260-unit stack buffer and grows only when that is too small. Doing the same here saves a call and an allocation on every `create_directories` and makes the comment true. Both are small next to the directory calls that follow; the point is one way of doing it.

### P3. Two comments narrate earlier versions of the code — fixed

- The [file header](../../core/fs/fs.loke#L9) says `design.md` "once put `open`, `close`, and `Handle` in `core:os`". The section it names no longer says so, and the decision is recorded: [Files are in `core:fs`, not `core:os`](../standard-library.md#files-are-in-corefs-not-coreos) states it and `comments.md` explains it. Replace the paragraph with that citation, which `check-citations.ps1` can then check; the current wording (a backticked file name and a possessive) is not matched by it.
- The comment on [`rename_native`](../../core/fs/fs.loke#L1121) explains the flags by what `MoveFileExW` "was asked" and "did". Nothing in the file calls `MoveFileExW`. Say what the handle rename needs and why, and leave the comparison to `comments.md`.

### P3. `exists` answers differently for a path through a file — fixed

`exists` answers `false` only for `Not_Found`. On Windows a path such as `file.txt/child` fails with `ERROR_PATH_NOT_FOUND`, which is `Not_Found`: a probe printed `ok false`. On Linux the same lookup fails with `ENOTDIR`, which [`core:io` maps to `Invalid_Path`](../../core/io/io.loke#L165), so `exists` returns the error. The package already knows the two are the same answer: [`is_missing_parent`](../../core/fs/fs.loke#L1889) says `ENOTDIR` is what "Windows answers as a missing parent". Use that predicate in [`exists`](../../core/fs/fs.loke#L456) under a name that fits both callers, and add the case to `tests/run/lib_fs_posix.loke`. The Linux half is read from the code and the table, not run: this review was done on Windows. If the difference is intended, [Filesystem operations](../standard-library.md#filesystem-operations) should say so.

## Structure and cost

- The seam is well chosen and should stay. The front holds every argument check, every doc comment, and the portable algorithms (`create_directories`, `temporary_name`); the one-line forwarders (`metadata`, `remove`, `rename`, `create_directory`, `remove_directory`, `replace_atomic`) are what keep one documented definition per public procedure. `create_directories` tries the whole path first and steps up only while a parent is missing, so the common case of an existing directory costs one failed creation and one metadata call.
- `replace_atomic_native` has the same skeleton on both platforms (attempt loop, retry on `Already_Exists`, the two `defer`s, write, flush, rename, flush). Sharing it was considered and is not recommended: the front would need four hooks (prepare the target, create the temporary exclusively, remove it, switch and commit), and the Linux side would either re-encode the temporary name for each hook or expose a native path type across the seam. The parallel bodies are easier to check against each platform's durability rules.
- Sharing the guards of `read`, `write`, `read_at`, and `write_at` was considered too. The order of the checks is part of the contract (an empty buffer answers zero before the offset or the access is looked at), and a shared helper would have to take it apart again.
- Helpers `fs` repeats from sibling packages: `from_last_error` and `errno_error` (also in [`core/os/process.loke`](../../core/os/process.loke#L163), [`core/process`](../../core/process/process.loke#L746), `core/term`); the Windows `read_native`, `write_native`, and `MAX_CHUNK` (the same text in [`core/process`](../../core/process/process.loke#L713), where a pipe is read exactly as a file at its position is); the Linux `EINTR` read and write loops (`core/process`); `wide_path` and `c_path` (`wide` and `c_text` in `core:os` and `core:process`, differing only in answering `Invalid_Path` where those answer `Invalid_Data`, and in refusing the empty path). Imports cannot form cycles and `fs` sits above `io`, so the home for the last-error pair is `core:io`, beside `from_native_code`: an `io.from_last_error(operation)` would let four packages drop a binding and a helper each. That is for the `core:io` review to weigh.
- [`same_ascii_folded` and `ascii_lower`](../../core/fs/fs.loke#L655) are a third hand-written ASCII fold in `core/`: `core:process` has `same_name` and its own `ascii_lower`, and `core:path` folds `UNC` with `| 0x20`. `core:strings` has no case-insensitive comparison; one there would serve all three. `is_separator` and `WALK_SEPARATOR` repeat `core:path`'s private separator rules; see the `core/path` review.
- `hexadecimal` and the `[8]u8` buffers in `temporary_name` have no library counterpart that reports allocation failure, so they stay.
- Measured: the `read_bytes` and directory-walk findings, on Windows, warm cache, a few rounds each. Not measured: everything else, and nothing on Linux. The Linux backend was reviewed by reading only.
