# Review of `src/main.odin`

## Findings

### P2. The default output guard misses the derived LLVM file — fixed

`run_action` checks the default executable or object path against the input, then the backend derives a different path for the LLVM module. The standalone file loader accepts source regardless of its suffix. For a source path ending in `.ll`, the default `.exe` path passes the guard and the derived `.ll` path names the source again. This applies to `-emit-ll` and builds that use the IR as a temporary. Validate the paths the action will actually write before emission. Use `same_spelling` for the final artifact comparison too, since an input ending in `.EXE` and a default ending in `.exe` name the same file on Windows. The path findings follow from source inspection. No overwrite probe was run. [Default selection](../../src/main.odin#L265), [output guard](../../src/main.odin#L457), [file loading](../../src/packages.odin#L157), [LLVM output](../../src/emit_llvm_toolchain.odin#L36), [host path comparison](../../src/paths.odin#L103), [documented output rule](../compiler-guide.md#inputs-and-output-paths).

### P3. `-emit-ll` is silently ignored alongside an inspection action — fixed

`-emit-ll` sets an emission flag outside the action conflict check. A syntax action then returns before emission. The guide requires a usage error when two inspection actions are specified. The following invocation returned status 0 and performed only parsing. Replacing `-emit-ll` with `-fmt-check` returned status 2. Make `-emit-ll` participate in inspection-action validation while preserving build settings and test-module selection for a standalone IR request. [Action validation](../../src/main.odin#L339), [IR flag](../../src/main.odin#L365), [early return](../../src/main.odin#L243), [inspection options](../compiler-guide.md#inspecting-a-compilation).

```powershell
.\lokec.exe examples\hello.loke -parse-only -emit-ll
```

## Simplification and structure

- **Share the test execution decision.** The tree and single-package paths both decide whether to run tests using `opts.run_tests && !opts.emission.emit_ll`. Compute that predicate once after parsing. Keep the written `-test` flag for choosing the test build mode, which applies even to IR-only requests. [Tree and single-package dispatch](../../src/main.odin#L207), [build mode selection](../../src/main.odin#L428).
- **Keep the enum-indexed action table and linear argument scan.** The table has a fixed, small set of spellings and already supplies the conflict diagnostics. It needs no runtime map or second registry. `enum_choice` works with the three current dense enums. Its ordinal cast is an assumption on those enums, so the helper should stay specific to dense options unless it starts looking up the actual enum value. [Action table](../../src/main.odin#L121), [enum parser](../../src/main.odin#L325), [option enums](../../src/build_config.odin#L9), [log levels](../../src/build_config.odin#L236).
- **Keep presentation and argument dispatch in the executable driver.** Tree actions and syntax-only runs have different entry points and need their current early dispatch. The ordinary build delegates checking and emission to the session, while the driver handles diagnostic reporting and process exit. The output guard belongs at the boundary that has the root input and actual emission paths, where it can be applied before writes. [Driver dispatch](../../src/main.odin#L208), [syntax-only path](../../src/main.odin#L279), [session entry points](../../src/session.odin#L81), [compiler architecture](../compiler-architecture.md#driver-and-phase-order).

Verification used focused, read-only CLI probes for the flag conflict and source inspection for the output paths and structure.
