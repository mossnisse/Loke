# Review of `core/io`

## Findings

### P1. `write_formatted` makes one `write` call on the stream per formatted fragment — fixed

[`write_formatted`](../../core/io/io.loke#L496) hands `fmt.format_to` a [`Latch`](../../core/io/io.loke#L509) whose [`write`](../../core/io/io.loke#L515) forwards each fragment to the stream with `write_all`. `fmt` emits a fragment per argument, per separating space and per piece of a record, and [`write_formatted_line`](../../core/io/io.loke#L502) adds one more call for the newline. A counting writer saw 12 writes for the 30 bytes of `write_formatted_line(inout w, "x", 1, 2.5, Point{3, 4.5})`. `fs.File` is unbuffered, so that is 12 `WriteFile` calls for one line, and a line written to an append handle shared with another process can be split between any two of them. `core:log` builds its record in memory first for exactly these two reasons ([`put_line`](../../core/log/log.loke#L167)); the [formatting bridge](../standard-library.md#formatting-bridge), which the specification names as the way to write fallible output, does not.

Measured at `-opt=speed`, 20,000 such lines to a new file: 724 ms as the code stands, 93 ms formatting each line into a `Buffer_Writer` and writing it once, and 100 ms with the change below.

Give the latch a small frame buffer and flush it once at the end. The newline of `write_formatted_line` goes through the same latch, so both procedures share one body and a short line is one write. Nothing allocates. This version compiled and produced the same bytes:

```loke
@(private)
Latch :: struct {
	writer:  dyn mut Writer,
	error:   Status(Error),
	pending: [512]u8,
	held:    int,
}

impl Latch {
	write :: proc(self: inout, bytes: []u8) {
		if (bytes.len() > self.pending.len() - self.held) {
			self.flush();
			if (bytes.len() > self.pending.len()) {
				if (case .ok = self.error) { self.error = write_all(inout self.writer, bytes); }
				return;
			}
		}
		foreach (byte, i in bytes.indexed()) { self.pending[self.held + i] = byte; }
		self.held += bytes.len();
	}

	flush :: proc(self: inout) {
		if (case .ok = self.error) {
			self.error = write_all(inout self.writer, self.pending[0:self.held]);
		}
		self.held = 0;
	}
}
```

The documented behavior holds: the first failure is kept, later output is dropped, and the error is returned after formatting. One detail changes and should be stated in the commit: bytes held when the stream fails were not yet offered to it, so a failing call can leave fewer bytes in the stream than it does today. For a `Slice_Writer` target that is an improvement, since a line that does not fit now leaves nothing rather than its first fragments.

### P3. `Error.format` writes its suffix with three calls where `fmt.concat_to` takes one — fixed

[`format`](../../core/io/io.loke#L203) calls `format_to` three times for `" (native "`, the number and `")"`, under a comment explaining that `format_to` would put spaces between them. `fmt.concat_to` exists for that case. `fmt.concat_to(writer, " (native ", self.native_code, ")");` printed the same text in a probe and removes two calls and the comment.

### P3. The native error tables are `if` chains, and the Windows one names none of its numbers — fixed

Both [`native_error_code`](../../core/io/io.loke#L130) bodies test `n` against each number in turn. A `switch` with several values per case states the table directly and does not depend on row order:

```loke
switch (n) {
case 2, 3, 203:          return .Not_Found;          // FILE_NOT_FOUND, PATH_NOT_FOUND, ENVVAR_NOT_FOUND
case 5, 19, 32:          return .Permission_Denied;  // ACCESS_DENIED, WRITE_PROTECT, SHARING_VIOLATION
...
default:                 return .Other;
}
```

The [Linux rows](../../core/io/io.loke#L154) carry their `errno` names. The Windows rows are bare numbers, and the Linux comment explains its rows by reference to Windows names such as `ERROR_DIRECTORY` that the Windows table never spells. Name them there as well.

### P3. Two loops and one `switch` use a longer form than the language has — fixed

[`read_exact`](../../core/io/io.loke#L261) and [`write_all`](../../core/io/io.loke#L283) write `for (; filled < destination.len(); )`. The condition-only `for (filled < destination.len())` is the form `core/term` uses for the same kind of loop, and [`put_line`](../../core/log/log.loke#L195) in `core/log` has the third copy of the long spelling. [`Latch.write`](../../core/io/io.loke#L518) tests for a latched error with a `switch` that has one empty arm; `if (case .err = self.error) { return; }` says it in one line (the P1 sketch already uses the pattern).

### P3. The "formatting bridge" banner sits above `Slice_Writer` — fixed

The [section banner](../../core/io/io.loke#L452) is followed by the bounded byte sink, and the bridge it announces starts 38 lines later at [`write_formatted`](../../core/io/io.loke#L490). Give `Slice_Writer` its own banner and move this one down.

### P3. `read_to_end` reads 4 KiB at a time whatever the size of the input — fixed

[`read_to_end`](../../core/io/io.loke#L308) reads into a 4 KiB frame buffer and appends, so `fs.read_bytes` of a 64 MiB file makes 16,384 read calls. Reading straight into the tail of the result with a 64 KiB window took 65 to 79 ms against 96 to 107 ms for the current code (three runs each, `-opt=speed`, warm cache). The same direct read with a 4 KiB window was no faster, so the gain is the larger window and not the saved copy. If this is taken up, grow the result with `resize` and read into `collected[mut filled:]`, tracking `filled` separately so each byte is zero-filled once, and cap the growth at `limit + 1` when a limit is set. Small inputs do not benefit; this is worth doing only together with a size hint from `fs.read_bytes`, which knows the file's length.

## Structure and cost

- The error type is well shaped and should stay as it is: three scalars, one mapping table per platform, and constructors that other packages call. `read_or_end` gives the four loops one stopping test and is worth its eight lines.
- `copy` and `copy_through` are two procedures so that a caller's buffer avoids zeroing a 4 KiB frame. A single body would be eight lines shorter and pay that zeroing on every call. The split is cheap and its comment explains it; no change recommended.
- `Slice_Writer.write` copies with a byte loop because `core` has no slice-to-slice copy. Measured at `-opt=speed` the loop is not a cost: 64 KiB writes and 8-byte writes were both faster through `Slice_Writer` than through `Buffer_Writer`'s `try_append(..source)`, by about three and five times. The slower one is the built-in append, outside this package.
- `read_line` makes one `read` per byte and then copies the collected bytes into the returned `string`, since no conversion takes ownership of a `[dynamic]u8`. Both are known: the first is marked in the source and recorded in [future-plans.md](../future-plans.md#standard-library-maturity). While the per-byte read stands, the second allocation is not what the call costs.
- `from_last_error` exists four times in `core` (`fs`, `os`, two in `process`, plus the `term` variant) and `errno_error` three times, each a one-line wrapper around `from_native_code` with its own foreign binding of `GetLastError` or `__errno_location`. Loke has no visibility between "package" and "public", so sharing them means a public `io.from_last_error(operation)`. That is an API decision, not a cleanup, and is noted here for whoever weighs it.
- The public queries `is`, `code_of`, `operation_of`, `native_code_of`, `write_string` and `Line_Options` have no doc comment, where the rest of the package documents every declaration. Their names carry them, so this is left as an observation.
- The package's own tests were not run because it has none; the claims above come from probes compiled against the installed `lokec.exe`.
