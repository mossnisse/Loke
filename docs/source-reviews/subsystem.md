# Review of `src/subsystem.odin`

## L0754 prints decoded control characters in the diagnostic

Save this as `case.loke` and run `lokec case.loke -doc`.

```loke
@(subsystem = "win\ndows")
package main;
main :: proc() {}
```

The compiler correctly rejects the value. The [diagnostic](../../src/subsystem.odin#L70) interpolates the decoded string with `%s`, so its [printed header](../../src/source.odin#L412) breaks across two lines between `win` and `dows`. Substituting `"win\x00dows"` puts a NUL in the message. An escaped quote prints as an unescaped quote inside the surrounding pair.

Use `%q` for the value and remove the two manual quotation marks around the placeholder. An Odin probe confirmed that this escapes all three values and leaves the [ordinary unknown-value message](../../tests/err/subsystem_unknown.expected#L3) unchanged. Add an escaped newline case beside the [unknown value fixture](../../tests/err/subsystem_unknown.loke#L3). Keep comparing decoded values since `"wind\x6fws"` is a valid spelling of `"windows"`.

## Structure and cost

- The [two-entry table](../../src/subsystem.odin#L40) is only read by [one loop](../../src/subsystem.odin#L29). A direct string switch returning the enum and success flag would remove the table, its attributes and the loop. Keep the distinction between an unknown value and an explicit `"console"`. A map would add unnecessary storage for two fixed names.
- [Validation](../../src/subsystem.odin#L48) and [link selection](../../src/subsystem.odin#L13) both search the root files. Validation needs every file for duplicate diagnostics. Selection needs only the first match and runs only for a [Windows executable](../../src/emit_llvm_toolchain.odin#L181). Keep that short scan and avoid caching the result on the compiler across [incremental checks](../compiler-architecture.md#incremental-checking). [Decoding](../../src/lexer.odin#L894) borrows ordinary text. Only escaped strings allocate a second buffer at link time. No measurable performance problem was established.
- The [generic attribute pass](../../src/attributes.odin#L191) handles repeats in one clause and [checks the value shape](../../src/attributes.odin#L212). Keep the first span for the [cross-file note](../../src/subsystem.odin#L59). The [root-only check](../../src/providers.odin#L81) also knows the subsystem spelling. Move that check beside its [caller](../../src/attributes.odin#L249) so package placement rules live together and the provider module can focus on provider selection. Keep the accepted values and cross-file rule here.

## Verification

Reviewed all 73 lines at `9bfb75f6` against the [attribute rule](../design.md#subsystemstring) and [windowed program guide](../compiler-guide.md#windowed-programs). A fresh Windows compiler produced L0608 for a non-string, L0754 for an unknown value, L0609 for two choices in one clause, L0753 with a note on the first file for [two root files](../../tests/pkg_err/subsystem_twice/a.loke#L3), and L0613 for an [imported choice](../../tests/pkg_err/subsystem_in_import/lib/lib.loke#L1).

An Odin probe changed a second root file via overlays in one [incremental session](../../src/session.odin#L90). The choice followed edits from Windows to console to absent, recognized the escaped valid spelling, and recovered after invalid edits. Fresh PE header checks using the [windowed fixture](../../tests/windowed_test.odin#L43) gave 2 for the GUI executable and 3 for the test build. Explicit console and default executables both gave 3. No selection or linking error was found. Native Linux execution and GUI startup were outside these checks.
