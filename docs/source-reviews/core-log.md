# Review of `core/log`

## Findings

### P2. The standard logger makes three writes to the error stream per record — fixed

[`Standard.write`](../../core/log/log.loke#L95) sends the prefix, the message and the newline as three separate `write` calls on `fmt.stderr()`. The runtime forwards each to `fwrite` on C's `stderr`, which nothing in the runtime gives a buffer, so a record is three system calls. `standard_lines` keeps other `core:log` records out of the line, but another process on the same stream, or `fmt.eprintln` on another thread, can land between the pieces. [`put_line`](../../core/log/log.loke#L167) explains why the writer sink builds its line first; the default logger, which every program without a selected provider uses, does not get the same treatment.

Measured at `-opt=speed` with the error stream redirected to a file, 50,000 records of 43 bytes: 418 to 494 ms with three writes, 177 to 184 ms with the line assembled on the frame and written once.

Assemble the line in a frame buffer when it fits and keep the three writes for a longer record. No allocation is added, which matters for a logger that may run while memory is short:

```loke
write :: proc(self: inout, level: Level, message: string_view) {
	held := standard_lines.lock();
	w := fmt.stderr();
	prefix := level_prefix(level);
	frame: [512]u8 = {};
	line := io.Slice_Writer.init(frame[mut :]);
	if (prefix.len() + message.len() < line.space()) {
		_ = io.write_string(inout line, prefix);
		_ = io.write_string(inout line, message);
		_ = io.write_string(inout line, "\n");
		w.write(line.bytes());
		return;
	}
	w.write(prefix.bytes());
	w.write(message.bytes());
	w.write("\n".bytes());
}
```

The alternative is to make the lock hold the buffer, `standard_lines: thread.Mutex(io.Buffer_Writer)`, as `Writer_Sink` keeps its `line`. That handles any length in one write but allocates, and needs the three-write path anyway for when the allocation fails.

### P3. The comment on `record` counts one allocation where `fmt.to_string` makes two — fixed

The [note above `record`](../../core/log/log.loke#L278) says "one allocation per emitted record". `fmt.to_string` allocates a 64-byte collector, grows it for a longer text, and then copies the result into separately allocated string storage. `record` only needs a view of the text, so the second allocation could be avoided with a private collector here. Measured over a million records the difference was within noise (1.02 to 1.10 s against 1.06 to 1.32 s), because formatting dominates. Correct the comment and leave the code.

### P3. `put_line` spells its loop `for (; written < bytes.len(); )` — fixed

The [write loop](../../core/log/log.loke#L195) uses the three-part header with two parts empty. `for (written < bytes.len())` is the condition-only form; `core/io` has the same spelling in `read_exact` and `write_all`, and the three should change together.

## Structure and cost

- The package is small and its shape is right: a compiler-contributed `Level`, four procedures whose bodies a `when` discards, `at` and `enabled` for a level held in a variable, and one generic sink. The four record procedures are near copies, and the language offers no way to fold them that keeps the per-level `when`.
- `put_line` repeats `io.write_all`'s loop because it must know how many bytes went out, and the comment says so. Wrapping the writer in a counting adapter to reuse `write_all` would be longer than the loop.
- `Writer_Sink` keeps its state beside a `thread.Mutex(Unit)` instead of inside a `Mutex` of a state record. The comment gives the reason: `into_writer` destructures the sink and so needs no zero `W`. Moving the state inside the mutex would make `dropped` and `write` read more naturally but would need a way to take a `Mutex` apart that `core:thread` does not offer. No change recommended.
- `put_line` takes the sink's `writer`, `line` and `torn` as three `inout` parameters instead of being a method. The guard from `self.lines.lock()` is live for the whole record, and a method taking `inout self` alongside it would conflict; one line saying that would save the next reader the question.
- `level_prefix` avoids a pass through `fmt` for a five-way constant and is shared by both sinks. Keep it.
- The package has no tests of its own. The measurements come from probes that copy the standard sink's three writes and the proposed single write into a program and time both against `fmt.stderr()`.
