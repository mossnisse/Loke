# Review of `src/subprocess/subprocess.odin`

## Capture can silently lose output on allocation failure

[The pipe reader](../../src/subprocess/subprocess.odin#L127) ignores the number of bytes appended and the allocator error. It returns success based on the pipe read. Once read, bytes that could not be stored are gone. The [layout probe](../../src/emit_llvm_layout_probe.odin#L73) can consequently receive incomplete data as a successful run. The [test driver](../../src/test_runner.odin#L26) can lose the output that explains a failure.

To reproduce, use a child that alternates four 4,096-byte writes to stdout with four to stderr, checks each write count, and exits normally. Call [`run`](../../src/subprocess/subprocess.odin#L18) with a three-second deadline and vary only its capture allocator. All three Windows runs returned exit code 0 and `err == nil`.

| Capture allocator | stdout bytes | stderr bytes |
| --- | ---: | ---: |
| `context.temp_allocator` | 16,384 | 16,384 |
| `mem.arena_allocator` over a 10 KiB buffer | 4,096 | 4,096 |
| `runtime.nil_allocator()` | 0 | 0 |

Capture the allocator error from `append` and propagate it through `os.Error`, which accepts `runtime.Allocator_Error`. Preserve an earlier read error. The [existing error path](../../src/subprocess/subprocess.odin#L70) can return the stored prefix and end and reap the child. Add a regression alongside the [failed wait test](../../src/subprocess_test.odin#L134) requiring an allocation error whenever output could not be stored in full.

## Timeout can discard output already in the pipe

The [deadline contract](../../src/subprocess/subprocess.odin#L12) promises to keep the child's output. The [loop](../../src/subprocess/subprocess.odin#L55) reads one chunk per stream and checks the deadline. On timeout it takes the output slices before ending the child and never reads the queued tail.

To exercise this reliably, let a child write 4,096 bytes and then one more byte to stdout, check both writes, write the current timestamp to stderr, and sleep for one second. Set the deadline to 400 ms. A temporary allocator wrapper slept for 600 ms on its first nonempty allocation, then delegated all requests to the ordinary temporary allocator. This models the reader being delayed between reading stdout and checking stderr. The child's timestamp showed that it finished both writes about 11 ms after launch. The parent returned `Timeout` with 4,096 stdout bytes. Without the delay it returned `Timeout` with all 4,097 bytes.

If complete capture is required, end the tree before a bounded final drain of already queued bytes and form the slices afterwards. Preserve the timeout result. A writer may survive [the Windows job fallback](../../src/subprocess/subprocess_windows.odin#L59) or leave [the Linux process group](../../src/subprocess/subprocess_linux.odin#L1), so waiting indefinitely for EOF would defeat the [harness deadline](../../tests/corpus_test.odin#L137). If only a prefix is required, document that explicitly. The [continuous writer test](../../src/subprocess_test.odin#L149) currently verifies a prefix.

## Structure and cost

- Keep one shared capture loop and separate host operations. Alternating one bounded read from each stream avoids starving stderr or the deadline check when stdout is always ready. The two dynamic arrays preserve stream order and give amortized linear copying. Memory grows with total output. The [harness](../compiler-architecture.md#testing-and-verification) allows five minutes per launch, so consider an explicit capture limit for noisy tests with a clear error if reached. A silent cap would break callers that parse output.
- Skip the [idle sleep](../../src/subprocess/subprocess.odin#L66) once both reads have just reported EOF. Both return `got == false`, so the current loop requests another millisecond even though the next operation can immediately be [the process wait](../../src/subprocess/subprocess.odin#L81). Keep the wait because a child may close both streams and continue running. With an active deadline, cap any remaining idle sleep at the time left.
- Simplify [pipe ownership](../../src/subprocess/subprocess.odin#L28) by putting both pipe creations and the launch in one inner scope. Defer each writer close there once and keep reader cleanup at function scope using initially nil reader variables. This removes the second close and the need to reset the writer variables. Preserve cleanup if the second pipe or launch fails. The [handle test](../../src/subprocess_test.odin#L29) currently covers successful launches.

## Verification

Reviewed all 129 lines at `9bfb75f6`, both host implementations, the Odin runtime's append behavior, and the linked consumers and tests. Temporary Windows harnesses built with Odin `dev-2026-10-nightly:84bc3fc` ran bounded child processes for both reproductions. A child closing both streams and then sleeping 600 ms timed out at 200 ms and exited successfully with a two-second deadline. Native Linux execution and throughput measurements were outside these probes.
