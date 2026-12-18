# Review of `core/cstrings`

The package is 69 lines: one type, one constructor, two methods. Nothing in it is worth restructuring. One small documentation finding follows.

## Findings

### P3. `from_string` and `C_String` have no doc comment, so their contract is missing from `api.loki`

[`from_string`](../../core/cstrings/cstrings.loke#L35) and [`C_String`](../../core/cstrings/cstrings.loke#L29) reach the generated [`api.loki`](../../core/cstrings/api.loki) as a bare signature and an opaque struct. What a caller needs is in ordinary comments or only in the [specification](../standard-library.md#corecstrings): the buffer comes from `allocator` and the result keeps it; an interior U+0000 is `Contains_Zero` and nothing is allocated for it; the zero value is usable and views as the empty string (the `or_else ""` in [`view`](../../core/cstrings/cstrings.loke#L60) exists for it, and `len` answers 0). Two `///` lines carry this. `Out_Of_Memory` is the only undocumented member of `Error`, which is fine: its name says it.

## Structure and cost

- Storing the terminator inside the `[dynamic]u8` is the right representation: `view` is a checked `cstring_view.from_bytes` with no arithmetic, copying and dropping come from the dynamic array's own lifecycle, and the allocator is recorded by the buffer, so the struct needs no second field.
- `from_string` does one `memchr` through `strings.index_byte`, one exact allocation, and two appends that cannot grow. Checking for the zero before allocating means the failure path allocates nothing. There is nothing to shorten.
- The comment above `view` ("design.md spells the accessor as a method, so the whole surface is one") is hard to parse; "so the whole surface is methods" is probably what it means, and the specification, not `design.md`, is where `view` and `len` are declared methods.
- Cross-package: every caller maps `cstrings.Error` to an `io.Error` with its own nine-line `switch`: `c_path` in `core/fs/fs.loke`, and two procedures both named `c_text` in `core/os/process.loke` and `core/process/process.loke` that differ only in where the `io.Operation` comes from. `core:encoding/utf16` has the same pattern with five wrappers. One helper taking the operation and the code for an interior zero would replace them. This package cannot host it without importing `core:io`, so where it lives is a question for the reviews of those packages.
