# Review of `src/subprocess/subprocess_windows.odin`

## Windows distinguishes environment names that the launcher merges

Run a helper executable with `subprocess.run` and `env = {"K=one", "\u212a=two"}`. The first key is an ASCII K and the second is the Kelvin sign. Have the child query both with `GetEnvironmentVariableW`. Only the Kelvin sign returns a value. Reversing the entries keeps only the ASCII K. Setting both in the child with `SetEnvironmentVariableW` lets it retrieve both values independently.

The [duplicate check](../../src/subprocess/subprocess_windows.odin#L243) uses Odin's Unicode simple folding, which equates these keys. The [harness](../../tests/corpus_test.odin#L2390) sometimes supplies the inherited environment plus overrides, so this can drop an unrelated inherited variable. Compare UTF-16 keys with the Windows [case-insensitive ordinal comparison](https://learn.microsoft.com/en-us/windows/win32/api/stringapiset/nf-stringapiset-comparestringordinal), which distinguished this pair in the probe. Preserve the [last entry for an ASCII case variant](../../src/subprocess_test_windows.odin#L46) and the [special handling of keys beginning with `=`](../../src/subprocess/subprocess_windows.odin#L235).

## Embedded NULs silently change the launch

Use the absolute path of a helper that prints its arguments, working directory and environment. These three inputs each launched successfully from the repository root.

| Input in `os.Process_Desc` | Child observation |
| --- | --- |
| `command = {helper, "args", "test\x00rest", "after"}` | Only `args` and `test` followed the executable. |
| `working_dir = "tests/tmp\x00suffix"` | The child ran in `tests/tmp`. |
| `env = {"X=here\x00Y=split"}` | The child saw separate variables `X=here` and `Y=split`. |

The compiler can produce this input itself. Save the following program as `case.loke` and run `lokec case.loke -runtime=runtime -o case.exe` from the repository root on Windows.

```loke
package main;
foreign import mylib "system:kernel32\x00_probe_ignored";
main :: proc() {}
```

In the Windows build probe, the compiler reported L0403 about a missing `stdio.h`. Using `kernel32` alone linked successfully, and removing only the escape gave the expected missing library error. The [link command](../../src/emit_llvm_toolchain.odin#L185) appends foreign libraries before the runtime include path and SDK flags, so truncation discards those later arguments. The exact diagnostic depends on the toolchain.

[Conversion](../../src/subprocess/subprocess_windows.odin#L81) preserves the embedded zero, which [CreateProcessW](https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-createprocessw) reads as a terminator. Reject NUL at the [foreign import check](../../src/foreign.odin#L131) to identify the offending source. Also check each original string in the [shared runner](../../src/subprocess/subprocess.odin#L18) before [building the command line](../../src/subprocess/subprocess_windows.odin#L193) or [adding environment separators](../../src/subprocess/subprocess_windows.odin#L250). Reject a nil command conversion explicitly alongside the existing directory and environment checks. A command containing invalid UTF-8 already failed in the probe with `INVALID_PARAMETER`. Extend the [conversion tests](../../src/subprocess_test_windows.odin#L36) with a child that must never start on malformed input.

## A failed job assignment weakens the deadline guarantee

The [test harness contract](../compiler-architecture.md#testing-and-verification) and [shared runner](../../src/subprocess/subprocess.odin#L12) promise to end descendants at timeout. If creating or assigning the job fails, [startup](../../src/subprocess/subprocess_windows.odin#L147) resumes the child anyway. The [fallback](../../src/subprocess/subprocess_windows.odin#L59) can then end only that process. The [tree test](../../src/subprocess_test.odin#L52) exercises a working job.

Pass the need for tree cleanup from `run` into `start`. For a timed launch, retain the original Windows error, end and reap the suspended child, and return the error if the job is unavailable. Reuse the [resume failure cleanup](../../src/subprocess/subprocess_windows.odin#L152). A launch without a deadline can keep the existing fallback. Test by forcing assignment failure and verifying that the child never writes a startup marker. This finding follows from the error paths. No job assignment failure was induced.

## Structure and cost

- Keep suspended creation, job assignment before resume and the [three-handle inheritance list](../../src/subprocess/subprocess_windows.odin#L101). They address different races. The list excludes another concurrent launch's pipe and requires no search through open handles. The [inheritance test](../../src/subprocess_test.odin#L75) covers this boundary.
- The [nested environment scan](../../src/subprocess/subprocess_windows.odin#L243) repeats key extraction and makes up to N(N−1)/2 comparisons. [Linux](../../src/subprocess/subprocess_linux.odin#L172) also scans later entries. Extract each key once. For large explicit environments, consider sorting indices by the platform's key comparison and original position, keeping the final index of each group. Measure before adding that storage. The [ordinary compiler launch](../../src/emit_llvm_toolchain.odin#L108) inherits the environment directly and skips this work. Keep platform-specific key rules and encoding separate.
- Keep the argument serializer. The [test driver](../../src/test_runner.odin#L26) needs separate arguments and the serializer preserves empty ones. Narrow its comment to the argument parsers it targets. A command for `cmd.exe /c` has its own script syntax. The tiny job release and timer procedures implement the shared runner's lifetime rules and need no further layer.

## Verification

Reviewed all 255 lines at `9bfb75f6`. A temporary Odin helper launched itself on Windows x64 with a two-second deadline per run. It queried the environment through the wide Windows API and checked the raw command line with `CommandLineToArgvW`. Empty arguments, spaces, embedded quotes and a quoted trailing backslash round-tripped. The ASCII case override selected the last value. The Unicode and NUL cases above reproduced. No throughput benchmark or Linux run was performed.
