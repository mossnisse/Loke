# Performance baselines

The JSON records are comparison inputs for [perf.ps1](../../perf.ps1). Source
hashes in each record prevent comparisons across changed workload inputs. Use
the same machine, tools, and measurement settings for later comparisons; the
figures are observations, not performance thresholds.

## Math functions

[math-compare-2026-10-30.csv](math-compare-2026-10-30.csv) and
[math-compare-2026-10-29.csv](math-compare-2026-10-29.csv) record the standalone
[UCRT/repro comparison](../math_compare/README.md#measurements), the earlier one
including its separate optimization experiments. They are not inputs to
`perf.ps1`. The report gives the commands, input ranges, timing method, and
limitations.

## Provenance normalization

[provenance-normalization-before.json](provenance-normalization-before.json)
was captured on 2026-10-25 for the first stage of the migration to
[normalized provenance input](../../docs/compiler-architecture.md#normalized-provenance-input).
The compiler and LSP were built from commit
`81d478b0823daf46499e597fdac8a018c0c3ca3c`; the additional
[provenance workload](../provenance.loke) is part of stage 1 and its source hash
is included in the record. No compiler implementation changes preceded capture.

Measurement conditions:

- Windows 10, build 19045, x64; 6 logical processors.
- Processor identifier: `Intel64 Family 6 Model 158 Stepping 12, GenuineIntel`.
- Odin `dev-2026-10-nightly:84bc3fc`.
- Default `perf.ps1` settings: three runs, fastest successful compiler/runtime
  run; LSP timings use the script's existing aggregation. No test suite or other
  compiler workload ran concurrently with capture.
- `lokec.exe` SHA-256:
  `a225183a1fb19f59a45dae070a73c81d3e601f5ee817fb9f69b48dd7ee0b8432`.
- `loke-lsp.exe` SHA-256:
  `761dac439aa0855b82a6d7c0d1702578d7a02c5ad7d82996a67f3f2a31eaeeae`.

Capture command, from the repository root:

```powershell
.\perf.ps1 -Out bench/baselines/provenance-normalization-before.json
```

Selected results from all 24 records:

| Workload | Front end (ms) | Full build (ms) | Compiler peak (MB) |
| --- | ---: | ---: | ---: |
| `bench/provenance.loke` | 36 | 296 | 12.3 |
| `bench/workspace` | 404 | 1131 | 63.5 |
| `examples/corpus_runner.loke` | 648 | 4844 | 98.4 |

The workspace LSP measured 577 ms to open, 388 ms for a root edit, 487 ms for a
library edit, 384 ms for completion, and 107.2 MB peak working set. Front-end
figures include LLVM text emission (`-emit-ll`); full builds use `-opt=speed`.
Compiler peak is the larger process peak from those two selected runs.

After rebuilding a later compiler and LSP, compare without overwriting the
baseline:

```powershell
.\perf.ps1 -Baseline bench/baselines/provenance-normalization-before.json -Out tests/tmp/provenance-normalization-after.json
```

These records do not isolate provenance analysis time, normalization time,
graph replay counts, or analysis arena peak memory. Add those measurements when
the normalized replay boundary is introduced; retain the process-level record
for total cost comparisons.

### Storage and place normalization (stage 2)

[provenance-normalization-stage2.json](provenance-normalization-stage2.json)
records the stage 2 working tree following `ba8443f`, measured on 2026-10-25
with the same machine, tools, repeat count, and unchanged workload source hashes
as the initial baseline. No test suite or other compiler workload ran during
capture. Compiler and LSP SHA-256 values were:

- `lokec.exe`:
  `12dfe0741ea01e3dcac2acbb4ce256f1f201a898d38de5250be69eac06e1c285`.
- `loke-lsp.exe`:
  `bef30fa2265c9c845a02c0a7ec0b11d8f7b46591d07ccd18f4c708a3a7e4da7e`.

Capture command:

```powershell
.\perf.ps1 -Baseline bench/baselines/provenance-normalization-before.json -Out bench/baselines/provenance-normalization-stage2.json
```

| Workload | Initial front end (ms) | Stage 2 front end (ms) | Initial / stage 2 compiler peak (MB) |
| --- | ---: | ---: | ---: |
| `bench/provenance.loke` | 36 | 38 | 12.3 / 12.3 |
| `bench/workspace` | 404 | 453 | 63.5 / 63.6 |
| `examples/corpus_runner.loke` | 648 | 728 | 98.4 / 98.2 |

The measured front-end increases are about 6%, 12%, and 12%, respectively.
Workspace LSP timings increased by 3–5%, with peak working set changing from
107.2 to 106.6 MB. Executable sizes and checked benchmark outputs were unchanged.
These observations include ordinary timing noise and do not isolate the cost
of provenance analysis. Stage 2 still reconstructs graphs and copies normalized
descriptions between region passes; stage 4's replay boundary should be measured
against both records. The initial representation trades some measured time for
shared storage semantics without increasing retained whole-program body state.

### Transfer normalization (stage 3)

[provenance-normalization-stage3.json](provenance-normalization-stage3.json)
records the stage 3 working tree following `fcac12d`, measured on 2026-10-25
with the same machine, tools, repeat count, and unchanged workload source hashes
as the previous records. No test suite or other compiler workload ran during
capture. Compiler and LSP SHA-256 values were:

- `lokec.exe`:
  `6f503fefc992f598410361f195cd23071fdcb6fc10f1f6071072cdc53f4333d3`.
- `loke-lsp.exe`:
  `294c0226fd56371a3449dc32ab5df018bd8f08889c22fb971d6044bc37f2c971`.

Capture command:

```powershell
.\perf.ps1 -Baseline bench/baselines/provenance-normalization-stage2.json -Out bench/baselines/provenance-normalization-stage3.json
```

| Workload | Initial / stage 2 / stage 3 front end (ms) | Stage 2 / stage 3 compiler peak (MB) |
| --- | ---: | ---: |
| `bench/provenance.loke` | 36 / 38 / 41 | 12.3 / 12.3 |
| `bench/workspace` | 404 / 453 / 439 | 63.6 / 63.6 |
| `examples/corpus_runner.loke` | 648 / 728 / 760 | 98.2 / 98.3 |

Relative to stage 2, the selected front-end changes are +8%, −3%, and +4%.
Relative to the initial compiler, they are +14%, +9%, and +17%. Workspace LSP
timings increased by 3–5%: open 620 ms, root edit 419 ms, library edit 520 ms,
and completion 424 ms. Its peak working set changed from 106.6 to 106.4 MB.
All 24 records completed, executable sizes stayed unchanged, and benchmark
outputs matched. These measurements include timing noise and cover the complete
front end rather than provenance alone. Stage 3 still copies normalized input
between graph passes; stage 4 must measure the complete replay boundary against
all three records before making performance claims.

### Fact replay (stage 4)

[provenance-normalization-stage4.json](provenance-normalization-stage4.json)
records the stage 4 working tree following `d957b5c`, measured on 2026-10-25
with the same machine, tools, repeat count, and unchanged workload source hashes
as the preceding records. No test suite or other compiler workload ran during
capture. Compiler and LSP SHA-256 values were:

- `lokec.exe`:
  `c147692ef85191c7fa692f6fa7e532c799b32b6df7cf48a317d848b22ea0f563`.
- `loke-lsp.exe`:
  `1b04c7a3429d2b461f9b6b6b8f7fa49e5424ef8681ae2c5e85f08a59dd63df33`.

```powershell
.\perf.ps1 -Baseline bench/baselines/provenance-normalization-stage3.json -Out bench/baselines/provenance-normalization-stage4.json
```

| Workload | Initial / stage 3 / stage 4 front end (ms) | Stage 3 / stage 4 compiler peak (MB) |
| --- | ---: | ---: |
| `bench/provenance.loke` | 36 / 41 / 41 | 12.3 / 12.6 |
| `bench/workspace` | 404 / 439 / 461 | 63.6 / 65.4 |
| `examples/corpus_runner.loke` | 648 / 760 / 813 | 98.3 / 101.5 |

The selected front-end changes versus stage 3 are 0%, +5%, and +7%; compiler
peak working set increases by 2–3%. Workspace LSP measurements were open 620 ms,
root edit 463 ms, library edit 550 ms, completion 449 ms, and peak working set
108.5 MB. Open time was unchanged; the other operations increased by 6–11%.
All 24 records completed, executable sizes stayed unchanged, and benchmark
outputs matched. These observations include timing noise. The remaining final
event bridge is still included in the cost; this record establishes the next
migration stage's comparison point, rather than demonstrating a general speedup.

The [first stage 4 capture](provenance-normalization-stage4-initial.json) is kept
as evidence of a performance problem found during this work. It recorded selected
front-end times of 50, 667, and 1048 ms, respectively, and workspace LSP root-edit
time of 642 ms. That build used compiler SHA-256
`e5d561194d101879a481ff5711c59d3f4067b8e1370f7effecf693a451d880bd`
and LSP SHA-256
`667cab4e4e4f333d668488773be3344eb7bd9db3ec180d575812fede91e8c55d`.
Recording was trimmed to provenance-relevant values and writes. Replay now starts
from construction facts, zero-weight graphs reuse their initial events, and
the event bridge shares normalized metadata until it needs a private extension.
Those changes remove a redundant fact round per body and most of the initial
overhead without changing the regression corpus.

The [profiling probe](../provenance_profile/main.odin) records whole-check costs
across all summary visits, using fresh sessions and keeping all phase figures
from the fastest of three complete checks. Capture command:

```powershell
odin run bench/provenance_profile -- bench/provenance.loke bench/workspace examples/corpus_runner.loke > bench/baselines/provenance-normalization-stage4-profile.json
```

| Workload | Body builds | Fact replays | Normalize / replay / materialize (ms) | Peak sampled build arena bytes |
| --- | ---: | ---: | ---: | ---: |
| `bench/provenance.loke` | 109 | 97 | 6.1 / 3.2 / 4.1 | 263593 |
| `bench/workspace` | 1554 | 726 | 122.8 / 26.9 / 59.6 | 421614 |
| `examples/corpus_runner.loke` | 1965 | 1111 | 196.8 / 44.5 / 110.3 | 1450578 |

The [final probe record](provenance-normalization-stage4-profile.json) also keeps
total checking time, excluding LLVM emission. It is therefore a different
measurement from `perf.ps1`'s front-end column. Arena figures include construction,
carry, replay, and final graph storage sampled at phase boundaries; they exclude
the subsequent borrow solver and are neither committed virtual memory nor process
working set. The construction graph remains allocated for the body's build to
share its metadata. The
[initial probe](provenance-normalization-stage4-initial-profile.json) recorded
206 / 2280 / 3076 fact replays and checking times of 36.5 / 560.0 / 901.2 ms for
the same workloads; the final probe records 27.9 / 364.2 / 647.8 ms. These counters
locate the costs still paid by normalization and final event materialization.

### Completed migration (stage 5)

[provenance-normalization-stage5.json](provenance-normalization-stage5.json)
records commit `7b83f4e20c367e0062c0185da9952bedace1f8aa`, after its last stage, which moved call substitution onto recorded call
arguments, and that stage's review cleanup, measured on 2026-10-26 with the same machine, tools,
repeat count, and unchanged workload source hashes as the preceding records.
No test suite or other compiler workload ran during capture. Compiler and LSP
SHA-256 values were:

- `lokec.exe`:
  `5b6ae671cbb9b2a5ba89b0706b306ac8b096475adadb7eaa7b24fe0ff34a7e65`.
- `loke-lsp.exe`:
  `f8783ee504d23107a5355dddebb1d1c26910c819fd500e8c3cc892d2fbc0c575`.

```powershell
.\perf.ps1 -Baseline bench/baselines/provenance-normalization-before.json -Out bench/baselines/provenance-normalization-stage5.json
```

Three consecutive captures agreed within 1 ms on `bench/provenance.loke` and
`bench/workspace`, but measured 712, 739, and 799 ms front end on
`examples/corpus_runner.loke`; the record keeps the median capture.

| Workload | Initial / stage 4 / stage 5 front end (ms) | Initial / stage 4 / stage 5 compiler peak (MB) |
| --- | ---: | ---: |
| `bench/provenance.loke` | 36 / 41 / 39 | 12.3 / 12.6 / 12.4 |
| `bench/workspace` | 404 / 461 / 433 | 63.5 / 65.4 / 60.2 |
| `examples/corpus_runner.loke` | 648 / 813 / 739 | 98.4 / 101.5 / 89.1 |

Against the initial record, the migration costs 7–14% front-end time on the
selected workloads (10–23% on `corpus_runner` across the three captures) and
lowers compiler peak working set by 5–10% on the two larger ones. Against
stage 4, front-end time falls 5–9% and peak working set 2–12%. Workspace LSP
measurements were open 595 ms, root edit 427 ms, library edit 531 ms,
completion 420 ms, and peak working set 102.6 MB: 3–10% slower than the
initial record per operation, with a 4% lower peak. All 24 records completed,
executable sizes stayed unchanged, and benchmark outputs matched.

The [stage 5 probe record](provenance-normalization-stage5-profile.json) was
captured with the same probe command, writing to
`bench/baselines/provenance-normalization-stage5-profile.json`:

| Workload | Check (ms) | Normalize / replay / materialize (ms) | Peak sampled build arena bytes |
| --- | ---: | ---: | ---: |
| `bench/provenance.loke` | 26.9 | 6.6 / 3.7 / 2.0 | 244626 |
| `bench/workspace` | 373.1 | 156.0 / 31.6 / 20.7 | 432611 |
| `examples/corpus_runner.loke` | 607.6 | 210.5 / 51.5 / 38.4 | 1463724 |

Body build and fact replay counts are unchanged from stage 4. Recording events
and value forms during construction moves cost from materialization, now
52–65% cheaper, into normalization, now 7–27% dearer; replay costs 16–17% more.
Checking time is 3% lower on `bench/provenance.loke` and 6% lower on
`corpus_runner`, and 2% higher on `bench/workspace`; the sampled arena peak
changed by −7% to +3%.

### Skipped summary visits and lock-free scratch arenas

[provenance-visit-skip.json](provenance-visit-skip.json) records the working
tree after commit `402c1508eee0addf1c2191304c1eb678e9a6707a`, measured on
2026-10-31, against
[provenance-visit-skip-before.json](provenance-visit-skip-before.json), that
commit itself, captured just before on the same machine (Odin
`dev-2026-10-nightly:84bc3fc`) with unchanged workload source hashes. Both
compilers and language servers were built with `-o:speed`; no test suite or
other compiler workload ran during capture. SHA-256 values:

- before: `lokec.exe`
  `03ae892fb20173f94f344789466149951a48b4b380cb680467438567433c35d6`,
  `loke-lsp.exe`
  `75d8a543175431267cfe050b5236d623adb388d87e3d21820ca07b9f20252e4f`.
- after: `lokec.exe`
  `6dbf31491e880590e07a6206e1c6dd4ff4ae535b7ee26d5264d5b67341ae339a`,
  `loke-lsp.exe`
  `94423406aeafc67bf119ece9a441fabd4ee45a56a8ec0bed7ff611ffc9880874`.

```powershell
.\perf.ps1 -Lokec <before>/lokec.exe -Lsp <before>/loke-lsp.exe -Out bench/baselines/provenance-visit-skip-before.json
.\perf.ps1 -Lokec <after>/lokec.exe -Lsp <after>/loke-lsp.exe -Baseline bench/baselines/provenance-visit-skip-before.json -Out bench/baselines/provenance-visit-skip.json
```

| Workload | Before / after front end (ms) | Before / after compiler peak (MB) |
| --- | ---: | ---: |
| `bench/provenance.loke` | 21 / 21 | 12.1 / 12.0 |
| `bench/workspace` | 184 / 162 | 72.7 / 68.2 |
| `examples/corpus_runner.loke` | 249 / 228 | 103.0 / 97.1 |

Front-end time fell 3-16% on the examples and benchmarks whose baseline took
over 30 ms, and peak working set 2-7%. Workspace LSP measurements were open 406 / 358 ms,
root edit 266 / 239 ms, library edit 329 / 310 ms, completion 263 / 245 ms, and
peak working set 118.7 / 114.3 MB. All records completed, executable sizes
stayed unchanged, and benchmark outputs matched.

[provenance-visit-skip-profile.json](provenance-visit-skip-profile.json) is the
probe's record of the same working tree; the parent's, captured the same way
just before, is in the table:

| Workload | Before / after check (ms) | Before / after body builds | Before / after normalize (ms) |
| --- | ---: | ---: | ---: |
| `bench/provenance.loke` | 9.6 / 8.9 | 113 / 90 | 2.2 / 1.6 |
| `bench/workspace` | 131.5 / 111.5 | 1887 / 1471 | 57.9 / 43.5 |
| `examples/corpus_runner.loke` | 187.2 / 160.4 | 2358 / 1857 | 84.5 / 66.2 |

A summary visit is now skipped when no summary its body reads has grown since
its last visit, which removes about a fifth of the body builds: on
`bench/workspace`, 481 bodies are built once collecting global writes, 458 in
discovery, 51 in the worklist (from about 470), and 481 for diagnostics. The
analysis and replay arenas no longer take a lock per allocation, which a
sampling profile put at about a tenth of each build. Replay and
materialization fell with the builds; the sampled arena peak is unchanged.

## Reachable emission

[reachable-emission.json](reachable-emission.json) records the working tree
after commit `4bfd43a5c62330874a00ba943a9178971b2269dd`, in which the emitter
drops the functions and globals nothing reaches before clang sees the module
(`prune_unreachable`), against
[reachable-emission-before.json](reachable-emission-before.json), that commit
itself, captured just before on the same machine (Odin
`dev-2026-10-nightly:84bc3fc`, clang 22.1.8) on 2026-11-20 with unchanged
workload source hashes. Both compilers were built with `-o:speed`; the language
server, which emits nothing, was not measured. No test suite or other compiler
workload ran during capture. SHA-256 values of `lokec.exe`:

- before: `17d9d87299b7a564cdae5bc0ce1770794d44fd03904fc8cb4ee892d1024ef307`.
- after: `0a895203c08e7040bdde5f4ceecbb4d44549a222a06e290272a578d1a26b8630`.

```powershell
.\perf.ps1 -Lokec <before>/lokec.exe -Lsp <none> -Out bench/baselines/reachable-emission-before.json
.\perf.ps1 -Lokec <after>/lokec.exe -Lsp <none> -Baseline bench/baselines/reachable-emission-before.json -Out bench/baselines/reachable-emission.json
```

| Workload | Before / after front end (ms) | Before / after build at `-opt=speed` (ms) |
| --- | ---: | ---: |
| `examples/lexer.loke` | 151 / 146 | 3320 / 3122 |
| `examples/corpus_runner.loke` | 198 / 195 | 4777 / 4246 |
| `bench/geometry.loke` | 319 / 319 | 2086 / 1706 |
| `bench/linalg.loke` | 243 / 245 | 1482 / 1154 |
| `bench/workspace` | 146 / 144 | 920 / 639 |

An optimized build is 1-31% faster over the 33 records, most where a program
imports much and calls little; LLVM already dropped unreached internal
functions early, so what is saved is parsing them. The front end is unchanged:
the pass costs less than the smaller file saves in writing. Compiler peak
working set rose by at most 2%, for the pruned copy of the module. Executable
sizes at `-opt=speed` and benchmark outputs are unchanged.

`perf.ps1` does not build at `-opt=none`, the default level, where the change
matters most. The table below is the fastest of five runs of each compiler,
timed around the whole process, on the same machine and day:

| Workload | Module (KB) | Build at `-opt=none` (ms) | Build with `-g` (ms) | Executable (KB) |
| --- | ---: | ---: | ---: | ---: |
| `examples/hello.loke` | 72 / 15 | 183 / 162 | 252 / 238 | 276 / 261 |
| `examples/lexer.loke` | 1901 / 551 | 1176 / 710 | 1437 / 842 | 1682 / 807 |
| `examples/corpus_runner.loke` | 2666 / 1232 | 1536 / 1037 | 1836 / 1222 | 2159 / 1266 |
| `bench/collections.loke` | 391 / 66 | 261 / 192 | 350 / 264 | 360 / 272 |
| `bench/geometry.loke` | 5421 / 1486 | 1690 / 770 | 2140 / 942 | 2354 / 753 |
| `bench/linalg.loke` | 4458 / 967 | 1353 / 522 | 1728 / 648 | 1918 / 451 |
| `bench/provenance.loke` | 102 / 36 | 189 / 172 | 265 / 244 | 285 / 268 |
| `bench/workspace` | 1891 / 256 | 1166 / 330 | 1409 / 419 | 1630 / 305 |

Each cell is before / after. A default build is 9-72% faster and its
executable 5-81% smaller: an unoptimized object keeps every function it was
given, in one section the linker cannot split.

## Union storage in words

[union-words.json](union-words.json) records the working tree after commit
`59277e0360c0c9432eda9100b99daac8fbd01ccb`, in which a union's payload is
spelled to LLVM in units of the union's alignment and nothing is spelled after
its tag, against [union-words-before.json](union-words-before.json), that
commit itself, captured just before on 2026-11-20 on the same machine and with
the same tools and conditions as [Reachable emission](#reachable-emission).
SHA-256 values of `lokec.exe`:

- before: `2866c6595d88a982d2c2f2e4a226a26f6d926bb123b69dc7ffcfebe7af537e8c`.
- after: `6933bf303849f617b17f627a70bc82e21d260f4885ea8526e199e5d44cdd671c`.

```powershell
.\perf.ps1 -Lokec <before>/lokec.exe -Lsp <none> -Out bench/baselines/union-words-before.json
.\perf.ps1 -Lokec <after>/lokec.exe -Lsp <none> -Baseline bench/baselines/union-words-before.json -Out bench/baselines/union-words.json
```

| Workload | Before / after build at `-opt=speed` (ms) | Before / after executable (KB) | Before / after run (ms) |
| --- | ---: | ---: | ---: |
| `examples/lexer.loke` | 3310 / 1315 | 292 / 216 | |
| `examples/corpus_runner.loke` | 4538 / 2406 | 360 / 266 | |
| `examples/binary_records.loke` | 1331 / 952 | 292 / 264 | |
| `bench/dense.loke` | 1971 / 1770 | 330 / 316 | 4703 / 4392 |
| `bench/geometry.loke` | 1820 / 1640 | 337 / 324 | 383 / 382 |
| `bench/linalg.loke` | 1224 / 1214 | 282 / 282 | 12 / 11 |
| `bench/workspace` | 667 / 653 | 192 / 192 | 6 / 5 |

An optimized build changes by -60% to +2% over the 33 records, with a median
of -2%: the gain is in programs that pass `Result` and `Option` values of
several words around, and code that copies few unions is within noise. No
executable grew by more than 1 KB and those of the union-heavy programs shrank
by up to 26%. Front-end time is unchanged, compiler peak working set is within
-3% to 0%, and benchmark outputs matched.

Default builds, measured as in [Reachable emission](#reachable-emission), each
cell before / after:

| Workload | Build at `-opt=none` (ms) | Build with `-g` (ms) | Executable (KB) |
| --- | ---: | ---: | ---: |
| `examples/hello.loke` | 167 / 165 | 243 / 241 | 261 / 261 |
| `examples/lexer.loke` | 747 / 438 | 888 / 550 | 807 / 460 |
| `examples/corpus_runner.loke` | 1099 / 627 | 1303 / 778 | 1266 / 630 |
| `bench/collections.loke` | 195 / 193 | 269 / 267 | 272 / 270 |
| `bench/geometry.loke` | 809 / 720 | 994 / 891 | 753 / 618 |
| `bench/linalg.loke` | 543 / 534 | 673 / 667 | 451 / 448 |
| `bench/provenance.loke` | 173 / 174 | 249 / 247 | 268 / 265 |
| `bench/workspace` | 339 / 334 | 425 / 419 | 305 / 297 |

The "before" figures here are the "after" compiler of
[Reachable emission](#reachable-emission) measured again, about 5% slower than
in that section's table: the two captures are not comparable to that precision.

## Aggregate copies

[aggregate-copies.json](aggregate-copies.json) records the working tree after
commit `bc910f3e0071ffe5b7f011d7ce6e578e220d5f30`, in which a struct, array, or
union that only moves between two places is copied with `llvm.memcpy` and a
zero one is written with `llvm.memset`, against
[aggregate-copies-before.json](aggregate-copies-before.json), that commit
itself, captured just before on 2026-11-20 on the same machine and with the
same tools and conditions as [Reachable emission](#reachable-emission).
SHA-256 values of `lokec.exe`:

- before: `b9a575d7e395d687d040cff1dd2b3935f6acff6b84897813463fc4e9eeda9bf6`.
- after: `8f144f5820b1aaf5dddf7c83e86cd5344c8dcc45e4d4b3f33b9d557cf512af30`.

```powershell
.\perf.ps1 -Lokec <before>/lokec.exe -Lsp <none> -Out bench/baselines/aggregate-copies-before.json
.\perf.ps1 -Lokec <after>/lokec.exe -Lsp <none> -Baseline bench/baselines/aggregate-copies-before.json -Out bench/baselines/aggregate-copies.json
```

| Workload | Before / after build at `-opt=speed` (ms) | Before / after executable (KB) | Before / after run (ms) |
| --- | ---: | ---: | ---: |
| `examples/streaming.loke` | 1367 / 486 | 182 / 182 | |
| `examples/greeting.loke` | 1022 / 556 | 186 / 187 | |
| `examples/corpus_runner.loke` | 2477 / 1478 | 266 / 269 | |
| `examples/lexer.loke` | 1369 / 916 | 216 / 215 | |
| `examples/arena_pipeline.loke` | 446 / 318 | 227 / 227 | |
| `examples/game_of_life.loke` | 1137 / 1186 | 266 / 276 | |
| `bench/dense.loke` | 1767 / 1784 | 316 / 316 | 4785 / 4444 |
| `bench/geometry.loke` | 1641 / 1662 | 324 / 328 | 369 / 373 |
| `bench/linalg.loke` | 1207 / 1215 | 282 / 282 | 11 / 11 |
| `bench/workspace` | 651 / 656 | 192 / 192 | 6 / 5 |

An optimized build changes by -64% to +4% over the 33 records, with a median
of -3%: the gain is in programs that pass `Result` and `Option` values through
many procedures, and numeric code is within noise. Executables change by -1 to
+10 KB, the 10 being `examples/game_of_life.loke`. Front-end time is within
-6% to +6% with a median of 0, compiler peak working set within -1% to +5%,
and benchmark outputs matched. Run times at `-opt=speed` are within 2% except
`bench/dense.loke`, whose 7% is no more than it moved between two captures of
one compiler.

Default builds, measured as in [Reachable emission](#reachable-emission), each
cell before / after:

| Workload | Build at `-opt=none` (ms) | Build with `-g` (ms) | Executable (KB) |
| --- | ---: | ---: | ---: |
| `examples/hello.loke` | 164 / 165 | 239 / 240 | 261 / 261 |
| `examples/lexer.loke` | 439 / 398 | 544 / 505 | 460 / 382 |
| `examples/corpus_runner.loke` | 622 / 562 | 769 / 696 | 630 / 502 |
| `bench/collections.loke` | 196 / 193 | 268 / 269 | 270 / 270 |
| `bench/geometry.loke` | 730 / 714 | 905 / 887 | 618 / 564 |
| `bench/linalg.loke` | 541 / 538 | 677 / 672 | 448 / 435 |
| `bench/provenance.loke` | 174 / 169 | 247 / 248 | 265 / 264 |
| `bench/workspace` | 339 / 341 | 425 / 426 | 297 / 295 |

A program built at `-opt=none` can run slower. The benchmarks that run for a
second or more, built at `-opt=none` by each compiler and run in turn for seven
rounds, three for `bench/dense.loke`, fastest of each in ms:

| Benchmark | Before | After |
| --- | ---: | ---: |
| `bench/geometry.loke` | 1093 | 1202 |
| `bench/containers.loke` | 3244 | 3395 |
| `bench/binary.loke` | 5047 | 5220 |
| `bench/dense.loke` | 35610 | 35337 |

Two variants were measured to find where the time goes. Writing each copy and
zero of at most 128 bytes in pieces clang writes in line at `-O0`, 32-byte
copies and word stores, left the first three where they are (1214, 3365, and
5266 ms) and took `bench/dense.loke` to 33095 ms. Building the emitted
`bench/geometry.loke` module with clang's fast instruction selector off
(`-mllvm -fast-isel=false`) changed neither side: 1046 ms with it off and 1043
with it on before, 1154 and 1147 after. So the time is not in calls to `memset` and `memcpy`,
nor in the code the fast selector writes. What is left is the copy itself,
which now moves words where it moved each member at its own width; that a word
read over two narrower members just written is what costs was not measured.

## Emission on demand

[emit-on-demand.json](emit-on-demand.json) records the working tree after
commit `159149063ff3ef727e770edada4e6281b34472cc`, in which a procedure, a
compiler-contributed member, or a witness table is written into the module
only once something names it (`Demand`), against
[emit-on-demand-before.json](emit-on-demand-before.json), that commit itself,
captured on 2026-11-20 on the same machine and with the same tools and
conditions as [Reachable emission](#reachable-emission). SHA-256 values of
`lokec.exe`:

- before: `cd74d09e8bd4b55b95e2a9326ebf6b6574f6651b29e3496951fc8f72ca0416f2`.
- after: `4b030ae902a5367084df4b7d29f6cb04418b56a24251d271fae988b08c80eb44`.

```powershell
.\perf.ps1 -Lokec <before>/lokec.exe -Lsp <none> -Out bench/baselines/emit-on-demand-before.json
.\perf.ps1 -Lokec <after>/lokec.exe -Lsp <none> -Baseline bench/baselines/emit-on-demand-before.json -Out bench/baselines/emit-on-demand.json
```

| Workload | Before / after front end (ms) | Before / after compiler peak (MB) |
| --- | ---: | ---: |
| `examples/hello.loke` | 17 / 16 | 11.1 / 10.6 |
| `examples/dice.loke` | 140 / 108 | 53.8 / 35.4 |
| `examples/lexer.loke` | 154 / 134 | 50.7 / 39.1 |
| `examples/corpus_runner.loke` | 198 / 188 | 66.6 / 54.0 |
| `examples/binary_records.loke` | 257 / 235 | 62.9 / 50.3 |
| `bench/dense.loke` | 354 / 317 | 129.8 / 103.8 |
| `bench/geometry.loke` | 326 / 284 | 140.7 / 111.4 |
| `bench/linalg.loke` | 251 / 204 | 107.2 / 78.9 |
| `bench/workspace` | 148 / 129 | 50.4 / 36.7 |

Front-end time changes by -23% to 0% over the 33 records, with a median of
-9%, and compiler peak working set by -34% to -3%, with a median of -14%. No
executable changed size and benchmark outputs matched.

The two records are not a measure of a whole build: the "before" one was
captured over an hour before the "after" one, with the compiler built and its
tests run in between, and their builds at `-opt=speed` differ by -4% to +8%
and their run times by -14% to +10%, for executables of one size. With the two
compilers taken in turn for seven rounds, a build at `-opt=speed`, fastest of
each in ms:

| Workload | Before | After |
| --- | ---: | ---: |
| `examples/lexer.loke` | 922 | 900 |
| `examples/corpus_runner.loke` | 1474 | 1460 |
| `examples/game_of_life.loke` | 1181 | 1189 |
| `bench/dense.loke` | 1772 | 1723 |
| `bench/linalg.loke` | 1221 | 1168 |

Default builds, measured as in [Reachable emission](#reachable-emission), each
cell before / after:

| Workload | Front end (ms) | Build at `-opt=none` (ms) | Build with `-g` (ms) |
| --- | ---: | ---: | ---: |
| `examples/hello.loke` | 17 / 17 | 167 / 162 | 241 / 240 |
| `examples/lexer.loke` | 154 / 133 | 393 / 376 | 503 / 477 |
| `examples/corpus_runner.loke` | 207 / 184 | 561 / 532 | 707 / 659 |
| `bench/collections.loke` | 35 / 32 | 192 / 191 | 264 / 263 |
| `bench/geometry.loke` | 344 / 302 | 701 / 637 | 848 / 834 |
| `bench/linalg.loke` | 249 / 205 | 520 / 472 | 693 / 596 |
| `bench/provenance.loke` | 19 / 19 | 170 / 168 | 249 / 246 |
| `bench/workspace` | 157 / 130 | 342 / 315 | 429 / 402 |

Executables are the same size to the KB. The functions of a module are the
ones it had, with its thunks and its copies for a higher CPU level in another
order, so run time was not expected to change and was not measured beyond the
two records.

## Diagnostics from the summary solve

[summary-diagnosis.json](summary-diagnosis.json) records the working tree
after commit `b797438997ec0d1309196297bf5c7b5d1bc78484`, in which a body's
last summary round reports its diagnostics
([Disposable control-flow graphs](../../docs/compiler-architecture.md#disposable-control-flow-graphs)),
against [summary-diagnosis-before.json](summary-diagnosis-before.json), that
commit itself, captured just before on 2026-11-20 on the same machine and with
the same tools and conditions as [Reachable emission](#reachable-emission).
The language server was built with `-o:speed` and measured too. SHA-256
values:

- `lokec.exe` before: `52eac82584e21309925f938c38a574a40b47d9b71a116f6f18dfeaca521056c9`.
- `lokec.exe` after: `143328c351013b4dd4d35b99aa56e7861c636f63d6d3e61c9a0dae6cb56d0e33`.
- `loke-lsp.exe` before: `7f993e36664000c33ff54f8dbba374e16c1e981f9c147d6cf366f49709b8eafb`.
- `loke-lsp.exe` after: `d32777f485aeb44b8576a7f67ef79f7aca8e03bda37a45cd2c8cb6fd6458bad0`.

```powershell
.\perf.ps1 -Lokec <before>/lokec.exe -Lsp <before>/loke-lsp.exe -Out bench/baselines/summary-diagnosis-before.json
.\perf.ps1 -Lokec <after>/lokec.exe -Lsp <after>/loke-lsp.exe -Baseline bench/baselines/summary-diagnosis-before.json -Out bench/baselines/summary-diagnosis.json
```

Front-end time changes by -11% to +4% over the 33 records, with a median of
-4%; the records round to the millisecond and take the fastest of three, which
is coarse for a change of this size. The language server on `bench/workspace`,
before / after in ms: 393 / 336 to open, 248 / 232 for a root edit, 308 / 306
for a library edit, 252 / 247 for completion, with a peak working set of
97.7 MB both times. Compiler peak working set changes by at most 1%, and no
executable changed size.

The front end (`-emit-ll`) with the two compilers taken in turn for fifteen
rounds, fastest of each in ms; each pair wrote the same module, byte for byte:

| Workload | Before | After | Change |
| --- | ---: | ---: | ---: |
| `examples/hello.loke` | 15.2 | 15.0 | -1% |
| `examples/lexer.loke` | 129.9 | 122.1 | -6% |
| `examples/corpus_runner.loke` | 181.0 | 169.5 | -6% |
| `examples/binary_records.loke` | 234.4 | 226.0 | -4% |
| `examples/dice.loke` | 107.1 | 99.9 | -7% |
| `examples/greeting.loke` | 116.9 | 106.8 | -9% |
| `examples/lockstep.loke` | 94.0 | 89.0 | -5% |
| `bench/binary.loke` | 151.5 | 148.9 | -2% |
| `bench/geometry.loke` | 273.9 | 249.8 | -9% |
| `bench/linalg.loke` | 200.8 | 185.4 | -8% |
| `bench/workspace` | 126.6 | 117.1 | -8% |
| `bench/dense.loke` | 311.8 | 312.1 | 0% |

`bench/dense.loke` has a `parallel` statement, so its bodies are built for
their diagnostics as before. The modules being the same, a build does after the
front end what it did; the records' builds at `-opt=speed` differ by -7% to
+8% and their run times by -14% to +20%, which is the drift between two
captures that [Emission on demand](#emission-on-demand) also saw.

The [profiling probe](../provenance_profile/main.odin), before / after:

| Workload | Check (ms) | Body builds | Normalization (ms) |
| --- | ---: | ---: | ---: |
| `examples/lexer.loke` | 107.8 / 99.2 | 1584 / 1194 | 38.8 / 32.0 |
| `examples/corpus_runner.loke` | 147.6 / 135.1 | 1936 / 1467 | 54.8 / 44.4 |
| `bench/geometry.loke` | 220.3 / 194.0 | 3935 / 2813 | 81.6 / 60.7 |
| `bench/workspace` | 106.2 / 99.6 | 1551 / 1168 | 37.8 / 30.8 |
| `bench/dense.loke` | 259.8 / 260.6 | 4164 / 4164 | 109.0 / 107.8 |

## Passes over the bodies on several threads

Measured on 2026-12-27 on the same machine, for the analyses that take the
bodies on several threads
([Passes over the bodies](../../docs/compiler-architecture.md#passes-over-the-bodies)),
against commit `268524ef`. The program is a game of 130,000 lines that is not in
this repository, with the tests of two of its packages. `lokec -emit-ll` with
the two compilers taken in turn, fastest of each in seconds:

| Workload | Before | After | Processor time |
| --- | ---: | ---: | ---: |
| The game, 15,206 bodies | 9.75 | 6.89 | 9.6 / 10.4 |
| Tests of its simulation | 4.65 | 3.55 | 4.6 / 5.1 |
| Tests of its saved games | 3.72 | 2.77 | 3.7 / 4.0 |
| `examples/corpus_runner.loke` | 0.232 | 0.204 | |
| `bench/workspace` | 0.142 | 0.119 | |
| `bench/geometry.loke` | 0.283 | 0.241 | |
| `bench/dense.loke` | 0.320 | 0.252 | |

The last four take 0% to 9% more processor cycles. Peak working set grows by at
most 1% for the game and 3% for the others. Before, the global effects took about 10% of
the game's time, the thread facts 10%, and the diagnosing builds 12%; settling the
result summaries, which stays on one thread, takes 18%.

The language server, built with `-o:speed`, from an edit to the report on it, at
`268524ef` and with this and the three commits after it: 9.7 / 6.6 seconds in the game's
root package, 3.5 / 2.4 in the saved games' package, and 0.29 / 0.28 in
`bench/workspace`. Names are answered as soon as before, in 3.4, 1.2, and 0.23
seconds, since the analyses come after them.

One other change was measured and not kept. On Windows `core:os` opens each entry
of a directory it lists, for a file ID the compiler does not read. A listing by
`FindFirstFileW` alone looked like a quarter of a cold run in a profile, but the time
was the virus scanner's at each file's first opening, which reading the file then
pays: the game's front end and the language server on `bench/workspace` each got
1% to 3% faster.

## Recursions settled before their callers

Measured on 2027-01-01 on the same machine, with others using it, for settling the
result summaries a [group of bodies that call each
other](../../docs/compiler-architecture.md#disposable-control-flow-graphs) at a time and for
finding the members of a long `impl` table by name, against commit `db3e29ef`. The fastest of
6 to 10 runs of `lokec -check` taken in turn, before / after, in milliseconds, and in
microseconds for each line that is not blank beyond what a file with only the package's
imports takes:

| Package | Lines | Time | For a line |
| --- | ---: | ---: | ---: |
| `compiler/check` | 5,008 | 853 / 735 | 56 / 39 |
| `compiler/evaluate` | 778 | 540 / 499 | 120 / 100 |
| `compiler/llvm` | 3,007 | 581 / 538 | 54 / 36 |
| `check` once | 5,008 | 816 / 717 | 52 / 42 |
| `check` 3 times | 13,824 | 1,300 / 1,027 | 54 / 38 |
| `check` 10 times | 44,680 | 3,158 / 2,083 | 58 / 35 |
| `check` 3 times, wide | 13,862 | 1,426 / 1,021 | 63 / 37 |
| `check` 10 times, wide | 44,851 | 4,589 / 2,608 | 90 / 47 |

The last five are the package `check` with the methods of its one record 1, 3, and 10 times
over, where one call in ten goes to another copy, so that all are in one recursion. In the
wide ones each copy has 19 fields of its own too. So the cost of a line no longer grows with
the methods, and still does with the fields, as each call says what it leaves in them.

`compiler/lokec`, all of that compiler, takes 1,095 ms rather than 1,270. `bench/workspace`,
`bench/json.loke`, `bench/geometry.loke`, `bench/dense.loke`, and
`examples/corpus_runner.loke` differ by -1% to +3%, and their processor cycles by -2% to +2%.

For `check`, settling took 561 visits of its 318 bodies, seven at most of one, and takes
430, three at most. Other orders for a group were tried, in milliseconds for `check`, its tenfold
copy, and the wide one:

| Order | Visits of `check` | | | |
| --- | ---: | ---: | ---: | ---: |
| One queue of callers for the program, as before | 561 | 250 | 2,490 | 4,058 |
| A queue for each group | 455 | 195 | 1,509 | 2,838 |
| Its bodies in turn, callees first | 430 | 186 | 1,435 | 2,169 |
| The first that has something to read | 431 | 178 | 1,381 | 2,371 |
| Its bodies in turn, callers first | 458 | 231 | 1,585 | 2,923 |
| The last that has something to read | 495 | 291 | 2,197 | 3,716 |
