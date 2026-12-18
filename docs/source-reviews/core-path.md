# Review of `core/path`

## Findings

### P2. The separator test is private, so `core:fs` and `core:process` each wrote their own

[`is_separator`](../../core/path/path.loke#L39) knows that `\` and `/` both separate on Windows and only `/` on Linux. It is private, and the public [`separator()`](../../core/path/path.loke#L37) answers only the one the platform prefers. A caller that scans a path therefore cannot ask this package the question it needs answered, and comparing against `separator()` alone is wrong for `a/b` on Windows.

Two sibling packages show the cost. `core:fs` declares [`is_separator` twice](../../core/fs/fs.loke#L1226), once per platform, plus `WALK_SEPARATOR`, which is `u8(SEPARATOR)`. `core:process` declares [`SEPARATORS`, `SEPARATOR`](../../core/process/process.loke#L323), and [`is_separator`](../../core/process/process.loke#L295) with a `has_separator` loop over it. All three encode the same platform rule.

Export `is_separator :: proc(value: u8) -> bool` with a doc comment, add it to the list in [`core:path`](../standard-library.md#corepath), and have `core:fs` and `core:process` call it. The rule that platform separators do not leak into portable APIs is about packages such as `core:fs`; this package is where the rule is supposed to live. `fs` would keep `WALK_SEPARATOR` or write `u8(lexical.separator())`.

### P3. `clean` and `join` grow their builders from empty although the size is known

[`clean`](../../core/path/path.loke#L293) appends to a builder made with no capacity. The result is never longer than `path`, except `.` for an empty one, so `builder.reserve(path.len() + 1)` replaces every growth step (a reallocation and a copy each) with one allocation. [`join`](../../core/path/path.loke#L200) can do the same with the sum of the parts' lengths plus one separator per part; it then passes the view to `clean`, which builds a second time.

A `join` today costs the first builder's growth steps, the element stack, the second builder's growth steps, and the final string; with the two reservations it is four allocations for any path of up to eight elements, the stack's first capacity. This is an expectation from the code, not a measurement. It also makes the advice in `clean`'s doc comment, to budget "a few times the result" in an arena, closer to a fixed number.

### P3. The specification says `join` keeps the last part's trailing separators; it does so only for an extended-length path

[`core:path`](../standard-library.md#corepath) says of `join`: "separators that end the last part are kept as written." The procedure ends with [`clean(builder.view(), allocator)`](../../core/path/path.loke#L244), and `clean` drops trailing separators from every path except an extended-length one, which it returns unchanged. A probe on Windows printed `a\b` for `join({"a", "b/"})` and for `join({"a/", "/b//"})`, and `\\?\C:\a\b\\` for `join({"\\?\C:\a\", "\b\\"})`.

The doc comment ("The parts as one path, cleaned") is right and the tests in `tests/run/lib_path.loke` agree with the code, so the sentence in the specification is the one to narrow: the trailing run survives only where `clean` leaves the path alone. The same qualifier belongs on "exactly one separator at each boundary", which for an ordinary path `clean` would guarantee anyway; the careful `held` logic in `join` exists for the extended-length case and for a first part that is only separators, and the long comment there could say that in its first sentence.

### P3. The extended-length prefix is spelled three times in escapes

`"\\\\?\\"` appears in [`volume_length`](../../core/path/path.loke#L86), in [`clean`](../../core/path/path.loke#L266), and in [`fs.walk_path_native`](../../core/fs/fs.loke#L1246). Eight characters of escapes for four is easy to get wrong by one backslash. A raw string says it as written, and a name says what it is:

```loke
// What starts a path Windows passes to the file system without normalizing.
@(private) EXTENDED_PREFIX :: `\\?\`;
```

A probe confirmed the raw literal has length four and matches with `strings.starts_with`. `fs` needs the same test to decide whether to normalize, so a public `is_extended(path) -> bool` here, false on Linux, would remove its copy; whether that earns a public name is a judgment call, the constant is not.

### P3. Two comments do not say what they mean

- [Line 24](../../core/path/path.loke#L24) cites "design.md's rule for platform code: one file, `when` inside it, no per-target source selection". `design.md` has no one-file rule: [Conditional compilation](../design.md#conditional-compilation) says selection is done with `when`, and `core:os` spreads its platform code over two files. Cite the section by its heading, `design.md "Conditional compilation"`, so `check-citations.ps1` checks it, and drop "one file".
- The comment above [`is_absolute`](../../core/path/path.loke#L50), "A distinction that only shows up in tests written for it", does not say which distinction or what follows from it. The doc comment already explains drive-relative and directory-relative paths; delete the line or name the tests.

## Structure and cost

- The package is small and its decomposition is good: `volume_length`, `next_separator`, `before_separators`, and `last_element` are each used by several public procedures, and `base`, `directory`, `extension`, and `stem` are a few lines each over them. Nothing is dead. The three constants at the top keep the platform difference in one `when`.
- `clean` keeps its elements as views of the input and builds once, which is the right shape given that a `String_Builder` cannot be shortened or read back without validating. A single-buffer rewrite in the manner of Go's `filepath.Clean` would remove the element stack but needs byte-level access the builder does not offer; not worth a `[dynamic]u8` and a second validation.
- A simpler `join` was considered: concatenate with one separator and let `clean` collapse the rest. It fails for a first part that is only separators (`join({"\\", "server", "share"})` must stay a UNC path, and a naive join makes it `\server\share`) and for extended-length paths, where `clean` does nothing. The current loop handles both in about 25 lines; leave it.
- `volume_length` could lose its early `return 0` for a bare `\\?\UNC`, since `at = 8` past the end falls out through `server == at` anyway, but the explicit line is clearer than the accident. The `UNC` fold by `| 0x20` is the third hand-written ASCII fold in `core/` (with `core:fs` and `core:process`); a comparison in `core:strings` would serve all three.
- The package has no test file of its own (`lokec core\path -test` reports "no tests"); its behavior is covered by `tests/run/lib_path.loke` and `lib_path_posix.loke`. That is fine for a package whose private helpers are all reachable through the public ones.
- Checked by probe on Windows: the `join` and `volume` cases quoted above, and the raw string literal. Nothing was run on Linux, and the allocation counts are read from the code.
