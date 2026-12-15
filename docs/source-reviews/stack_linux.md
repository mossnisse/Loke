# Review of `src/stack_linux.odin`

## A failed stack lookup bypasses the evaluator's guard

The [first stack measurement](../../src/stack_linux.odin#L39) starts with a nil `low`. If `pthread_getattr_np` fails, the code subtracts zero from the probe address and reports the address itself as free bytes. It also ignores the result of `pthread_attr_getstack`. A main thread can encounter the first failure if the C library cannot open `/proc/self/maps`, as documented in [pthread_getattr_np(3)](https://man7.org/linux/man-pages/man3/pthread_getattr_np.3.html). The [evaluator](../../src/eval.odin#L221) compares the result with a 1 MiB margin. A large address clears that check. The cache remains zero, so a persistent failure also repeats the lookup at every evaluation step.

To reproduce the control flow, start with `stack_low = 0`, stub `pthread_getattr_np` to return a nonzero error, and call `stack_remaining()` twice. In a Windows Odin harness both calls returned 534657561591 bytes and the stub ran twice. Returning success from that stub and failing `pthread_attr_getstack` without writing either output gave the same result. With a successful lookup and a simulated stack base about 1 MiB below the frame, both calls reported about 1 MiB and the lookup ran once.

Check both results before caching the address. Destroy the attributes on every path after successful initialization. Keep a failed measurement explicit so the evaluator can diagnose an unavailable stack bound before recurring. Returning zero would also stop evaluation but would give the existing exhaustion message even for a shallow expression. Add a failure case beside the [deep evaluation test](../../src/front_end_test.odin#L1999), which exercises exhaustion with a working measurement.

## Compare the soft limit after applying the hard cap

When the initial soft and hard limits are both 8 MiB, [startup](../../src/stack_linux.odin#L21) compares 8 MiB with 64 MiB before calculating the attainable limit. It then sets the existing 8 MiB value and records a restoration if that call succeeds. The harness observed one redundant set and a populated `inherited_stack_limit`. Each [child](../../src/subprocess/subprocess_linux.odin#L114) then repeats the set before execution. If that call fails, the child cannot start even though it already has the intended limit.

After a successful read, compute `wanted := min(COMPILER_STACK, found.max)` and return when `wanted == found.cur`. Preserve the rule that only a successful change records the old limit. Extend the [inheritance test](../../tests/stack_limit_test_linux.odin#L12) with a check for no restoration request when the current limit already equals the cap. The existing child-visible value alone cannot detect redundant writes.

## Structure and cost

- Keep the thread-local lower bound. Each thread has its own stack and the normal evaluator path needs one cached address and a subtraction. Put attribute acquisition and cleanup in a small Linux-only helper returning the address and a success flag. A shared table keyed by thread would add synchronization and lifetime management.
- Keep limit changes here and restoration in the subprocess package. The [child contract](../compiler-guide.md#targets) applies across process creation, while the [Windows implementation](../../src/stack_windows.odin#L15) uses the system's direct bounds query. The two platforms share only the final subtraction. A common helper for it would add little.
- The [parser's fixed nesting budget](../../src/parser.odin#L19) assumes the full [64 MiB reservation](../../src/stack.odin#L9). A hard cap or denied increase can leave less. Check deeply nested calls with a small hard limit on Linux before treating the budget as sufficient in that environment. No parser failure was reproduced here.

## Verification

Reviewed all 52 lines at `6b3c1908`. `odin check src -target:linux_amd64` passed. A temporary Windows harness used the two procedures with the platform calls and subprocess state replaced by stubs. It tested the failure branches, the successful cache and the capped limit. WSL could not start because virtualization was unavailable. Native Linux stack exhaustion, child launch failure and the Linux integration suite remain unverified.
