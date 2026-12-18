# Review of `core/term`

## Findings

### P2. `Raw_Mode`'s public surface is declared twice, once in each platform arm

`Input`, `Output` and the three stream procedures are declared once and call per-arm private procedures (`standard_handle`, `read_native`, `write_native`). Raw mode does not follow that pattern. The [Windows arm](../../core/term/term.loke#L322) and the [Linux arm](../../core/term/term.loke#L672) each declare `Raw_Mode`, `begin_raw`, `release`, `close` and `read_key` with their own doc comments, which differ in a sentence or a word ("previous mode" against "previous settings"). The generated [`api.loki`](../../core/term/api.loki#L112) therefore carries a `when` with two copies of the interface. The shared logic is also written twice: the `live` test and the `Not_A_Terminal` answer at the top of each `read_key`, and the idempotent `close` that clears `live`, restores, and only then releases the claim.

Declare the type and its members once over a per-arm state record, as `fs.File` is declared once over a per-arm `Handle`:

```loke
@(move_only) Raw_Mode :: struct {
	@(private) live:  bool,
	@(private) state: Raw_State,
}

begin_raw :: proc(input: Input = stdin(), options: Raw_Options = {}) -> Result(Raw_Mode, io.Error) {
	return Raw_Mode{true, enter_raw(input, options) or_return};
}

impl Raw_Mode {
	release :: hook(drop) proc(self: inout Raw_Mode) { _ = self.close(); }

	close :: proc(self: inout Raw_Mode) -> Status(io.Error) {
		if (!self.live) { return .ok; }
		self.live = false;
		return leave_raw(self.state);
	}

	read_key :: proc(self: inout Raw_Mode) -> Result(Key_Event, io.Error) {
		if (!self.live) { return .err(io.make_error(.Not_A_Terminal, .Read_Key)); }
		return next_key(inout self.state);
	}
}
```

Each arm keeps `Raw_State`, `enter_raw`, `leave_raw` and `next_key`. A probe with this shape, a move-only record whose field type comes from a file-scope `when` and whose `drop` hook calls a per-arm procedure, compiled and ran. About 40 lines of duplicated declarations and comments go, the interface file loses its `when`, and one doc comment per member names both platforms' restore paths.

### P2. The key decoder is portable code that only the Linux build checks

Everything from [`Decoded`](../../core/term/term.loke#L933) to [`decode_utf8`](../../core/term/term.loke#L1095), plus [`sequence_rest`](../../core/term/term.loke#L911), is pure: bytes in, a `Key_Event` and a count out, with no system call. It sits inside the [`else` arm](../../core/term/term.loke#L543), so a Windows build parses it and discards it unchecked. Its only test is `tests/run/lib_term_posix.loke`, which drives it through a pseudo-terminal and cannot run on Windows. A change to the 200 lines with the most cases in the package is not type-checked or tested on the host the quick gate runs on.

Move the decoder out of the `when`, to the end of the file or to a `decode.loke` in the package. Then add a `term_test.loke` with `@(test)` procedures that feed byte strings to `decode_key` and compare events, as `core/fs/fs_test.loke` does for that package's private parts. The table in [Raw mode and key events](../standard-library.md#raw-mode-and-key-events) is the test list. A probe confirmed that an unused private procedure outside a `when` draws no diagnostic and that a `@(test)` in the package can call it. Whether the unused decoder then adds to a Windows executable was not checked.

### P3. `begin_raw` releases its claim by hand on every failure path

The Windows [`begin_raw`](../../core/term/term.loke#L373) writes `handler_handle.store(0);` before each of three error returns. The Linux [`begin_raw`](../../core/term/term.loke#L776) has two three-line blocks that build the error, call `release_claim()` and return, in that order so that `errno` is read first. `errdefer`, which `core/process` already uses, states the rule once and evaluates the returned error before it runs:

```loke
_, won := claimed.compare_exchange(false, true);
if (!won) { return .err(io.make_error(.Already_Exists, .Terminal_Mode)); }
errdefer release_claim();
```

Each failure then returns its error in one line, and a failure path added later cannot forget the release. A probe with an atomic claim, `errdefer claim.store(0)` and both outcomes behaved as expected.

### P3. The Linux `read_key` loop handles a full buffer separately from the wait it already has

When 32 bytes are held and still undecided, [the loop](../../core/term/term.loke#L874) polls, and if more input is waiting it clears the buffer, sets `skipping` and continues. The next pass runs `sequence_rest` over nothing, falls to the [common wait](../../core/term/term.loke#L884), polls again and reads. Both branches of the special case repeat what the common wait does. Fold it in:

```loke
if (self.skipping || self.held > 0) {
	if (!readable(self.descriptor, SEQUENCE_WAIT)) {
		complete = true;
		continue;
	}
	// Only an escape sequence is undecided for this long. More of it follows, so
	// it is longer than the decoder holds, and one `.Unknown`.
	if (self.held == self.pending.len()) {
		self.held = 0;
		self.skipping = true;
	}
}
```

This is six lines shorter, saves one `poll` and one pass of the loop in that case, and keeps the full-buffer test ahead of the `read`, which must not be handed an empty slice. The Linux arm could not be run on this host, so the equivalence rests on reading the loop.

### P3. `read_standard_line` exists twice to express one Windows-only branch

The [Windows version](../../core/term/term.loke#L236) asks whether the handle is a console, and the [Linux version](../../core/term/term.loke#L606) only forwards to `io.read_line`. Both copy their `source` parameter to get a mutable `Input`, and the one caller always passes `stdin()`. A `when` inside [`read_line`](../../core/term/term.loke#L89) says the same in one place and removes both procedures:

```loke
input := stdin();
when (LOKE_OS == .Windows) {
	if (is_console(input.handle)) { return read_console_line(input.handle, allocator, options); }
}
return io.read_line(inout input, allocator, options);
```

### P3. The function-key arithmetic is written three times

`Key.from_int(int(Key.F1) + n) or_else Key.Unknown` appears in [`key_for`](../../core/term/term.loke#L538), in the Linux console branch of [`decode_sequence`](../../core/term/term.loke#L1007) and in [`sequence_key`](../../core/term/term.loke#L1071). A private `function_key(index: int) -> Key` outside the `when` gives the three one name; the last two disappear into the test file's reach with the decoder move above.

### P3. Leftovers in the Windows arm

- [`STD_OUTPUT_HANDLE` and `STD_ERROR_HANDLE`](../../core/term/term.loke#L150) are never read. `standard_handle` computes all three from `STD_INPUT_HANDLE`, and its comment already lists the values.
- [`Input_Record.pad`](../../core/term/term.loke#L198) carries `@(private)` inside a record that is private as a whole; no other field does.
- The comment on [`is_console`](../../core/term/term.loke#L246) says it is "exactly the question `begin_raw` has to answer". `begin_raw` does not call it, because it needs the mode that `GetConsoleMode` returns.
- The Windows `begin_raw` builds its result positionally, [`Raw_Mode{input.handle, previous, true, 0, 0, Key_Event{}}`](../../core/term/term.loke#L415), where the Linux one names `descriptor` and `live` and lets the rest be zero. Name the three fields that are set.

### P3. Foreign procedures are named two ways in one file

The Windows arm binds [bare Win32 names](../../core/term/term.loke#L170) (`ReadFile`, `GetLastError`, `SetConsoleMode`). The Linux arm binds [`rt_`-prefixed names](../../core/term/term.loke#L548) through `link_name`, which is also what `core/fs`, `core/os` and `core/process` do on both platforms (`rt_read_file`, `rt_last_error`). Use the prefixed form in the Windows arm so a call site shows a foreign call the same way everywhere.

## Structure and cost

- One file with a file-scope `when` and an `else` is how `core/fs` and `core/process` arrange platform code, and Loke has no per-file platform selection. With the two P2 changes each arm holds only what calls its platform, roughly 350 lines apiece, and a split into files would add little. No split recommended.
- Table against branch in the decoder: the dense numeric lookups are already tables ([`TILDE_KEYS`](../../core/term/term.loke#L1084), [`LOW_KEYS`](../../core/term/term.loke#L528)), and both use the enum's zero, `.Character`, to mark a gap, which is documented at each. The letter finals in `sequence_key` are eight sparse cases over `A` to `Z`; a 26-entry table indexed by `final - 'A'` would be written with numeric indices and read worse than the `switch`. `control_key` is five cases. No change recommended to any of them.
- `decode_utf8` is hand-written because `core` has no procedure that decodes one scalar and reports the bytes it used. Validating with `string_view.from_utf8(bytes[0:length])` would replace the overlong and surrogate tests but still needs the lead-byte classification and the count of continuation bytes for the error rule, and would save about five lines. Not recommended.
- `sequence_rest` and the scan in `decode_sequence` classify bytes by the same three ranges. They answer different questions (skip to the end; parse parameters), and merging them would cost more than the two range tests.
- Reading one console record per `ReadConsoleInputW` call, and decoding the Linux input through a 32-byte buffer held in the scope, are the right choices for a value that must leave unread input in the terminal when it closes. `consume` shifts at most 32 bytes.
- `term.read_line` on redirected input costs one system call per byte, through `io.read_line`. This is the largest cost in the package and is recorded, with the reason, in [future-plans.md](../future-plans.md#standard-library-maturity).
- The Windows `read_native`, `write_native`, `MAX_CHUNK` and `from_last_error`, and the Linux `EINTR` loops and `errno_error`, are near copies of the ones in `core/fs` and `core/process`. `term` differs in two small ways: its `read_native` answers zero at the end and `Input.read` turns that into `End_Of_Input`, and its `from_last_error` maps error 6 to `Not_A_Terminal`. Sharing them needs a public home, since Loke has no visibility between package and public; the `core/io` review notes the same for the error helpers.
- `Output.write` flushes `core:fmt`'s standard output before every write, for `stderr()` as well as `stdout()`. The doc comment states it and the call is cheap when nothing is buffered, so it is left as is.
- Nothing in the Linux arm was compiled or run for this review: the host is Windows, where that arm is discarded after parsing. The package has no unit tests; `tests/run/lib_term*.loke` were read for coverage, not run.
