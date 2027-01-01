// The whole executable test harness. Corpora shelling out to
// the built compiler, plus the parser's own:
//
//   tests/run/*.loke + .expected   compile, run, compare stdout; an optional
//                                  sibling .expected-err compares stderr too,
//                                  and .expected-compile the compiler's output
//   tests/ll/*.loke  + .expected   compile with -emit-ll, assert the generated
//                                  IR still contains each listed shape; a `*`
//                                  matches any run inside one IR line, and a
//                                  shape after `not ` must appear nowhere
//   tests/err/*.loke + .expected   compile, assert exact diagnostic count plus
//                                  code/message substrings and @line:column spans;
//                                  a `!`-prefixed line must *not* appear, and a
//                                  `warning[...]` line is counted like a code
//   tests/trap/*.loke              compile, run, expect a non-zero exit, and
//     with .expected-err           compare the panic report and stdout; an
//                                  .expected pins what is printed first, and
//                                  without one stdout must be empty
//   tests/layout/*.loke            compile with -check-layout: the checker's
//                                  size/alignment/offsets must agree with LLVM's
//   tests/pkg/<case>/ with        a directory compiled as one root package, with
//     tests/pkg/<case>.expected   its own imported subdirectories
//   tests/pkg_err/<case>/ with    the same, for package and import diagnostics
//     tests/pkg_err/<case>.expected
//   tests/syntax_err/*.loke        the same, for parser diagnostics, and assert
//     with .expected               the file's trailing sentinel survived recovery
//   tests/doc/*.loke + .expected   document with -doc, compare stdout exactly
//   tests/test/*.loke or <case>/   build with -test and compare the runner's
//     with <case>.expected         report; a `FAIL` line in it expects exit 1
//   tests/asan/*.loke + .expected  broken programs AddressSanitizer must report,
//                                  each with the kind of error it must name; it
//                                  also runs the run/trap corpora
//                                  (tests/sanitizer_test.odin)
//   tests/frames/large_values.loke  optimized, and its frames' sizes checked
//                                  (tests/frame_size_test.odin)
//
// Two cases are one-off rather than a corpus, because each needs something the
// glob-and-compare shape cannot express:
//
//   tests/obj/{lib.loke,host.c}    an object build linked into a C host that
//                                  owns process entry and supplies the runtime
//   tests/os/args.{loke,expected}  a program run with a real, non-ASCII argument
//                                  vector, which every other case lacks
//   tests/os/environment.{loke,    a program run with an environment block the
//     expected}                    program could not create for itself: a
//                                  variable whose value is the empty string
//   tests/os/file_links.{loke,     a program run only where this account may
//     expected}                    create a file link (tests/os_test.odin)
//   tests/obj/process_output_      a program linked with a C allocator that
//     fault.{loke,c}               fails, run under a time limit
//   tests/obj/microsoft_linker.    a stand-in for a clang whose linker reports
//     loke                         a failed link on standard output
//   tests/obj/dispatch_kernels.    an object build disassembled function by
//     loke                         function (tests/cpu_test.odin)
//
// Any case may sit beside a `.flags` file of extra compiler options, one per
// line, which is how `-define` and `-collection` are exercised.
//
// The compiler builds for the host's own target, `TARGET`. An expectation
// that differs on one target sits beside the shared one, named for it:
// `<case>.linux-amd64.expected` replaces `<case>.expected` there, and so on
// for `.expected-err` and `.expected-compile`. A case that exercises one
// platform lists the targets it runs on, one per line, in `<case>.targets`.
//
// The valid-syntax corpus in tests/syntax/ is checked in-process instead, by
// src/syntax_corpus_test.odin — it asserts on spans and token streams, which are
// not visible from stdout.
//
// Run with:  odin build src -out:lokec.exe  &&  odin test tests
//
// Some tests need a tool this repository does not ship — nasm, clang, or an
// MSVC toolset for a C host — and note what they skipped when it is missing.
// `LOKE_TEST_REQUIRE_TOOLS=1` (or `.\test-all.ps1 -RequireTools`) turns those
// notes into failures, so a machine meant to have the toolchain cannot lose that
// coverage quietly.
package tests

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

import "../src/subprocess"

// The suffix of a program this host runs: the harness's own tools, and LLVM's
// beside Clang. What the compiler names a program it builds is the target's.
HOST_EXE :: ".exe" when ODIN_OS == .Windows else ""
// What an object for the host's target is named with, as `artifact_extension`.
HOST_OBJ :: ".obj" when ODIN_OS == .Windows else ".o"
LOKEC_DEFAULT :: "lokec" + HOST_EXE
// The PowerShell this host always has.
POWERSHELL :: "powershell" when ODIN_OS == .Windows else "pwsh"
// What the compiler builds for here: the host's own target, as `-target`
// names it.
TARGET :: "windows-amd64" when ODIN_OS == .Windows else "linux-amd64"
TMP :: "tests/tmp"

// `os.process_exec` passes the command line to `CreateProcess` with no explicit
// application name, so Windows resolves `command[0]` on its own: a bare name, or
// a relative path spelled with forward slashes, is looked up on `PATH` and not
// found even when it sits in the working directory. Everything the harness
// builds and then launches goes through here. A genuine `PATH` tool — `clang`,
// `nasm`, `nm` — does not, because for those the lookup is the point.
launch_path :: absolute

// `path` against the working directory, without opening it: `filepath.abs`
// fails on Linux for a path not yet created.
@(private)
absolute :: proc(path: string, allocator := context.temp_allocator) -> string {
	if filepath.is_abs(path) {
		return strings.clone(path, allocator)
	}
	cwd := os.get_working_directory(context.temp_allocator) or_else ""
	return join_path({cwd, path}, allocator)
}

// Deletes `path` and everything below it, entry by entry, as `lokec`'s
// `remove_tree` does. `os.remove_all` deletes through the Windows shell, which
// raises and then handles an access violation of its own; the test runner's
// vectored exception handler sees that first and stops the test.
@(private)
remove_tree :: proc(path: string) -> os.Error {
	if entries, err := os.read_all_directory_by_path(path, context.temp_allocator); err == nil {
		for entry in entries {
			if entry.type == .Directory {
				remove_tree(entry.fullpath)
			} else {
				os.remove(entry.fullpath)
			}
		}
	}
	return os.remove(path)
}

// Every launch in the harness goes through here, so none of them holds a core
// while it waits, and none waits past its deadline: a child that stalls, or
// leaves a descendant holding its output open, is ended with everything it
// started, and the case fails with `.Timeout` instead of hanging the gate.
exec :: proc(
	desc: os.Process_Desc,
	allocator: runtime.Allocator,
	deadline := DEADLINE,
) -> (
	os.Process_State,
	[]byte,
	[]byte,
	os.Error,
) {
	return subprocess.run(desc, allocator, deadline)
}

// The longest one launch may take: far beyond the slowest compile or run on a
// loaded CI machine, and still a prompt failure beside CI's job limit. A test
// whose launch runs longer, as the exhaustive comparison's do, gives its own.
@(private)
DEADLINE :: 5 * time.Minute

@(private)
compiler_path :: proc() -> string {
	if configured := os.get_env("LOKEC", context.temp_allocator); configured != "" {
		return launch_path(configured)
	}
	return launch_path(LOKEC_DEFAULT)
}

// Extra compiler flags applied to every run/trap compile, from the environment.
// The differential-optimization corpus sets `LOKE_TEST_FLAGS=-opt=speed` (and
// the other four modes) and requires identical observable results at each
//.
@(private)
env_flags :: proc() -> []string {
	text := os.get_env("LOKE_TEST_FLAGS", context.temp_allocator)
	if text == "" {
		return nil
	}
	flags := make([dynamic]string, context.temp_allocator)
	for field in strings.fields(text) {
		append(&flags, field)
	}
	return flags[:]
}

// A tool this machine does not have costs coverage, and a green run says nothing
// about which. `LOKE_TEST_REQUIRE_TOOLS=1` turns every such skip into a failure,
// which is what a machine that is supposed to have the toolchain should run:
// otherwise the assembly link, the C-host link and the IR validation are all
// free to disappear without a red run anywhere.
@(private)
skipped_capability :: proc(t: ^testing.T, reason: string) {
	if os.get_env("LOKE_TEST_REQUIRE_TOOLS", context.temp_allocator) != "" {
		testing.expectf(t, false, "%s, and LOKE_TEST_REQUIRE_TOOLS is set", reason)
		return
	}
	log.infof("%s; skipping what needs it", reason)
}

// Whether the compiler builds for Windows here, which a test of something only
// that target has needs: CodeView and natvis, cdb, the MSVC C runtime, the
// Windows SDK. Elsewhere the test stops here, saying so. No tool is missing,
// so LOKE_TEST_REQUIRE_TOOLS leaves this alone.
@(private)
targets_windows :: proc(t: ^testing.T, what: string) -> bool {
	when ODIN_OS == .Windows {
		return true
	} else {
		log.infof("%s is the Windows target's alone; skipping", what)
		return false
	}
}

// The corpus shells out, so a forgotten build must fail visibly instead of
// validating an unrelated stale executable. An explicitly supplied `LOKEC`
// path is trusted because CI may place its build outside this source tree.
@(test)
compiler_binary_is_current :: proc(t: ^testing.T) {
	if os.get_env("LOKEC", context.temp_allocator) != "" {
		return
	}
	compiler := compiler_path()
	compiler_info, compiler_err := os.stat(compiler, context.temp_allocator)
	if !testing.expectf(t, compiler_err == nil, "cannot stat %s; build it or set LOKEC=<path>", compiler) {
		return
	}
	compiler_time := time.time_to_unix_nano(compiler_info.modification_time)
	for source in compiler_sources() {
		info, err := os.stat(source, context.temp_allocator)
		if err == nil && time.time_to_unix_nano(info.modification_time) > compiler_time {
			testing.expectf(t, false, "%s is older than %s; rebuild it or set LOKEC=<path>", compiler, source)
			return
		}
	}
}

// Every Odin file under `src`, its subpackages included: `lokec` compiles in
// `src/subprocess`, so an edit there makes the binary stale too.
@(private)
compiler_sources :: proc() -> []string {
	sources := make([dynamic]string, context.temp_allocator)
	collect_odin_files("src", &sources)
	return sources[:]
}

@(private)
collect_odin_files :: proc(dir: string, into: ^[dynamic]string) {
	entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for entry in entries {
		path := fmt.tprintf("%s/%s", dir, entry.name)
		if entry.type == .Directory {
			collect_odin_files(path, into)
		} else if filepath.ext(entry.name) == ".odin" {
			append(into, path)
		}
	}
}

// `perf.ps1` refuses a repeat count below one, which PowerShell's inclusive
// `1..$Repeat` would turn into extra runs, and a failed measurement still
// removes its `loke-perf-<pid>` work directory.
@(test)
perf_script_validates_and_cleans_up :: proc(t: ^testing.T) {
	refused, _, refused_stderr, refused_err := exec(
		os.Process_Desc{command = []string{POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "perf.ps1", "-Repeat", "0"}},
		context.allocator,
	)
	if !testing.expectf(t, refused_err == nil, "cannot run %s: %v", POWERSHELL, refused_err) {
		return
	}
	testing.expectf(
		t, refused.exit_code != 0 && strings.contains(string(refused_stderr), "Repeat"),
		"perf.ps1 accepted -Repeat 0:\n%s", string(refused_stderr),
	)

	// A compiler that always fails stops the first measurement.
	os.make_directory(TMP)
	source := fmt.tprintf("%s/perf-failing-compiler.loke", TMP)
	_ = os.write_entire_file(source, transmute([]u8)string("package main;\nimport \"core:os\";\nmain :: proc() { os.exit(1); }\n"))
	failing := fmt.tprintf("%s/perf-failing-compiler.exe", TMP)
	built, _, build_stderr, build_err := exec(
		os.Process_Desc{command = []string{compiler_path(), source, "-o", failing}}, context.allocator,
	)
	if !testing.expectf(t, build_err == nil && built.exit_code == 0, "cannot build the failing compiler:\n%s", string(build_stderr)) {
		return
	}
	failed, _, _, failed_err := exec(
		os.Process_Desc{command = []string{POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "perf.ps1", "-Lokec", failing}},
		context.allocator,
	)
	testing.expectf(t, failed_err == nil && failed.exit_code != 0, "perf.ps1 succeeded with a failing compiler")
	temp, _ := os.temp_directory(context.temp_allocator)
	work := join_path({temp, fmt.tprintf("loke-perf-%d", failed.pid)}, context.temp_allocator)
	testing.expectf(t, !os.exists(work), "the failed run left %s behind", work)
	remove_tree(work)
}

// perf.ps1 driven by tests/perf/fake_compiler.loke, which builds in no time
// and whose benchmarks print their .expected: a baseline that is also -Out is
// compared before it is replaced, a record of other sources is not compared,
// a record built with other -BuildFlags is not compared, the flags reach the
// compiler, every run's output is checked rather than only the fastest's, a
// program that hangs fails the measurement after -TimeoutSeconds, and an
// executable still locked when the measurement fails neither hides that
// failure nor stays behind.
@(test)
perf_script_compares_and_checks_every_run :: proc(t: ^testing.T) {
	// linux-support.md "8. Tooling, release, documentation": its peak working
	// set comes from psapi.
	if !targets_windows(t, "perf.ps1") {
		return
	}
	os.make_directory(TMP)
	fake := fmt.tprintf("%s/perf-fake-compiler.exe", TMP)
	if !compile_example(t, "tests/perf/fake_compiler.loke", fake, nil) {
		return
	}
	inherited, environ_err := os.environ(context.allocator)
	if !testing.expect(t, environ_err == nil, "cannot read this process's environment") {
		return
	}
	perf :: proc(fake: string, env: []string, extra: ..string) -> (os.Process_State, string, string, os.Error) {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "perf.ps1", "-Lokec", fake, "-Lsp", "no-such-server.exe")
		append(&command, ..extra)
		state, stdout, stderr, err := exec(os.Process_Desc{command = command[:], env = env}, context.temp_allocator)
		return state, normalise(string(stdout)), normalise(string(stderr)), err
	}
	temp, _ := os.temp_directory(context.temp_allocator)

	baseline := fmt.tprintf("%s/perf-same-path.json", TMP)
	old := `[{"program":"examples/hello.loke","check_ms":100000,"build_ms":100000,"peak_mb":1000,"exe_kb":100000,"run_ms":null},` +
		`{"program":"bench/nbody.loke","input":"0000000000000000","check_ms":1,"build_ms":1,"peak_mb":1,"exe_kb":1,"run_ms":1}]`
	if !testing.expect(t, os.write_entire_file(baseline, transmute([]u8)string(old)) == nil, "cannot write the baseline") {
		return
	}
	// A record that names no flags was built with none, so these options differ.
	state, stdout, stderr, err := perf(fake, inherited, "-Repeat", "1", "-Baseline", baseline, "-BuildFlags", "-panic=abort")
	if testing.expectf(t, err == nil && state.exit_code == 0, "perf.ps1 with -BuildFlags on an older baseline failed:\n%s%s", stdout, stderr) {
		testing.expectf(t, strings.contains(stdout, "(options changed)") && !strings.contains(stdout, "%)"), "a record with no flags was compared with one built with some:\n%s", stdout)
	}

	state, stdout, stderr, err = perf(fake, inherited, "-Repeat", "1", "-Out", baseline, "-Baseline", baseline)
	if testing.expectf(t, err == nil && state.exit_code == 0, "perf.ps1 with the fake compiler failed:\n%s%s", stdout, stderr) {
		testing.expectf(t, strings.contains(stdout, "| examples/hello.loke | ") && strings.contains(stdout, "(-100%)"), "the baseline was not compared before -Out replaced it:\n%s", stdout)
		testing.expectf(t, strings.contains(stdout, "(sources changed)") && !strings.contains(stdout, "(+"), "a record of other sources was compared:\n%s", stdout)
		written, _ := os.read_entire_file(baseline, context.temp_allocator)
		testing.expectf(t, !strings.contains(string(written), "100000") && strings.contains(string(written), `"input"`), "-Out did not write the new record:\n%s", string(written))
	}

	state, stdout, stderr, err = perf(fake, inherited, "-Repeat", "1", "-Baseline", baseline, "-BuildFlags", "-panic=abort")
	if testing.expectf(t, err == nil && state.exit_code == 0, "perf.ps1 with -BuildFlags failed:\n%s%s", stdout, stderr) {
		testing.expectf(t, strings.contains(stdout, "build -opt=speed -panic=abort (ms)") && strings.contains(stdout, "(options changed)") && !strings.contains(stdout, "%)"), "a record built with other options was compared:\n%s", stdout)
	}
	state, stdout, stderr, err = perf(fake, inherited, "-Repeat", "1", "-BuildFlags", "-fake-refuse")
	testing.expectf(t, err == nil && state.exit_code != 0 && strings.contains(stderr, "exited with 1"), "-BuildFlags did not reach the compiler:\n%s%s", stdout, stderr)

	state, stdout, stderr, err = perf(fake, append_env(inherited, "LOKE_PERF_FAKE=wrong-later"), "-Repeat", "3")
	testing.expectf(
		t, err == nil && state.exit_code != 0 && strings.contains(stderr, "(run 2) printed"),
		"perf.ps1 accepted a benchmark whose slower runs printed the wrong output:\n%s%s", stdout, stderr,
	)

	state, stdout, stderr, err = perf(fake, append_env(inherited, "LOKE_PERF_FAKE=hang"), "-Repeat", "1", "-TimeoutSeconds", "1")
	testing.expectf(
		t, err == nil && state.exit_code != 0 && strings.contains(stderr, "still running after 1 s"),
		"perf.ps1 did not time out a hanging benchmark:\n%s%s", stdout, stderr,
	)
	work := join_path({temp, fmt.tprintf("loke-perf-%d", state.pid)}, context.temp_allocator)
	testing.expectf(t, !os.exists(work), "the timed-out run left %s behind", work)
	remove_tree(work)

	state, stdout, stderr, err = perf(fake, append_env(inherited, "LOKE_PERF_FAKE=locked"), "-Repeat", "1")
	testing.expectf(
		t, err == nil && state.exit_code != 0 && strings.contains(stderr, "(run 1) printed"),
		"a locked executable hid the wrong output:\n%s%s", stdout, stderr,
	)
	work = join_path({temp, fmt.tprintf("loke-perf-%d", state.pid)}, context.temp_allocator)
	testing.expectf(t, !os.exists(work), "the run with a locked executable left %s behind", work)
	remove_tree(work)
}

// The median of an even count of samples is the mean of the middle two. The
// function is taken from perf.ps1's syntax tree, so nothing else runs.
@(test)
perf_script_median :: proc(t: ^testing.T) {
	script := `$ast = [Management.Automation.Language.Parser]::ParseFile((Resolve-Path 'perf.ps1').Path, [ref]$null, [ref]$null); ` +
		`$median = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-Median' }, $true); ` +
		`. ([scriptblock]::Create($median.Extent.Text)); ` +
		`Get-Median @(100, 200, 100, 200, 100, 200, 100, 200, 100, 200); Get-Median @(3, 1, 2); Get-Median @(7)`
	state, stdout, stderr, err := exec(
		os.Process_Desc{command = []string{POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script}},
		context.temp_allocator,
	)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "cannot run Get-Median: %v\n%s", err, string(stderr)) {
		return
	}
	testing.expectf(t, normalise(string(stdout)) == "150\n2\n7","Get-Median returned %q, expected 150, 2 and 7", string(stdout))
}

@(test)
front_end_modes :: proc(t: ^testing.T) {
	parse_state, parse_stdout, parse_stderr, parse_err := exec(
		os.Process_Desc{command = []string{compiler_path(), "examples/hello.loke", "-parse-only"}},
		context.allocator,
	)
	testing.expectf(t, parse_err == nil, "cannot run %s in parse-only mode", compiler_path())
	testing.expectf(t, parse_state.exit_code == 0, "parse-only failed:\n%s", string(parse_stderr))
	testing.expectf(t, len(parse_stdout) == 0, "parse-only unexpectedly wrote output: %s", string(parse_stdout))

	dump_state, dump_stdout, dump_stderr, dump_err := exec(
		os.Process_Desc{command = []string{compiler_path(), "examples/hello.loke", "-dump-ast"}},
		context.allocator,
	)
	testing.expectf(t, dump_err == nil, "cannot run %s in AST-dump mode", compiler_path())
	testing.expectf(t, dump_state.exit_code == 0, "AST dump failed:\n%s", string(dump_stderr))
	testing.expectf(
		t,
		strings.has_prefix(string(dump_stdout), `(file package="main"`),
		"unexpected AST dump:\n%s",
		string(dump_stdout),
	)
}

// compiler-guide.md "Common options": `-check` answers for a program and for a library,
// and builds neither.
@(test)
check_reports_without_building :: proc(t: ^testing.T) {
	Case :: struct { input: string, exit: int, says: string }
	for c in ([]Case{
		{"examples/hello.loke", 0, ""}, {"tests/pkg/diamond/geom", 0, ""},
		{"tests/err/no_main.loke", 1, "L0302"}, {"tests/err/root_package_name.loke", 0, ""}, {"tests/err/unknown_name.loke", 1, "error["},
	}) {
		testing.expectf(t, os.exists(c.input), "no %s", c.input)
		state, stdout, stderr, err := exec(os.Process_Desc{command = []string{compiler_path(), c.input, "-check"}}, context.allocator)
		testing.expectf(t, err == nil && state.exit_code == c.exit && len(stdout) == 0, "%s exited with %d: %s", c.input, state.exit_code, stderr)
		testing.expectf(t, c.says == "" ? len(stderr) == 0 : strings.contains(string(stderr), c.says), "%s: %s", c.input, stderr)
	}
	testing.expect(t, !os.exists("examples/hello.exe") && !os.exists("examples/hello"), "-check built the program")
}

// What a command line written for another tool, or a slip in one, is told.
@(test)
command_line_mistakes_are_explained :: proc(t: ^testing.T) {
	HELLO :: "examples/hello.loke"
	Case :: struct { arguments: [2]string, says: string }
	for c in ([]Case{
		{{HELLO, "-chek"}, "unknown option `-chek`; did you mean `-check`?"},
		{{HELLO, "--check"}, "did you mean `-check`?"},
		{{HELLO, "-opt"}, "did you mean `-opt=none|minimal|size|speed|aggressive`?"},
		{{HELLO, "-define"}, "did you mean `-define:NAME=VALUE`?"},
		{{HELLO, "-DNAME=1"}, "a build value is set by `-define:NAME=VALUE`"},
		{{HELLO, "-O2"}, "`-opt=speed` optimizes"},
		{{HELLO, "-run"}, "the executable it writes runs it"},
		{{"build", HELLO}, "`lokec` has no commands, so write `lokec examples/hello.loke`"},
		{{"test", HELLO}, "`lokec` has no commands, so write `lokec examples/hello.loke -test`"},
		{{HELLO, "examples/tour.loke"}, "more than one input, `examples/hello.loke` and `examples/tour.loke`; a package of several files is given as their directory"},
	}) {
		expect_diagnostic(t, {compiler_path(), c.arguments[0], c.arguments[1]}, 2, "error: ", c.says)
	}
	expect_diagnostic(t, {compiler_path(), "examples/hello"}, 1, "L0001", "did you mean `examples/hello.loke`?")
}

@(test)
driver_rejects_invalid_modes :: proc(t: ^testing.T) {
	toolchain, toolchain_stdout, toolchain_stderr, toolchain_err := exec(
		os.Process_Desc{command = []string{compiler_path(), "-print-toolchain", "-unknown"}},
		context.allocator,
	)
	testing.expect(t, toolchain_err == nil, "cannot run malformed toolchain command")
	testing.expect(t, toolchain.exit_code == 2, "malformed toolchain command did not exit 2")
	testing.expect_value(t, normalise(string(toolchain_stderr)), "error: unknown option `-unknown`\n`lokec -help` lists the options")
	testing.expect(t, !strings.contains(string(toolchain_stdout), "clang="), "toolchain probe still ran")

	directory, _, directory_stderr, directory_err := exec(
		os.Process_Desc{command = []string{compiler_path(), "examples", "-parse-only"}},
		context.allocator,
	)
	testing.expect(t, directory_err == nil, "cannot run directory parse command")
	testing.expect(t, directory.exit_code == 2, "directory parse command did not exit 2")
	testing.expect(
		t,
		strings.contains(string(directory_stderr), "needs a file input"),
		"missing directory diagnostic",
	)

	conflict, _, conflict_stderr, conflict_err := exec(
		os.Process_Desc{command = []string{compiler_path(), "examples/hello.loke", "-test", "-build-mode=obj"}},
		context.allocator,
	)
	testing.expect(t, conflict_err == nil, "cannot run the conflicting test build")
	testing.expect(t, conflict.exit_code == 2, "-test with another build mode did not exit 2")
	testing.expect(
		t,
		strings.contains(string(conflict_stderr), "takes no other -build-mode"),
		"missing build-mode conflict diagnostic",
	)

	// compiler-guide.md "Running tests at once".
	for pair in ([][2]string{
		{"-test-jobs=0", "needs a count"}, {"-test-jobs=", "needs a count"}, {"-test-jobs=-1", "needs a count"},
		{"-test-jobs=18446744073709551617", "needs a count"}, {"-test-jobs=_", "needs a count"},
		{"-copy-cost=18446744073709551616", "needs a byte count"}, {"-copy-cost=5x", "needs a byte count"},
		{"-test-jobs=2", "needs -test"},
	}) {
		state, _, stderr, err := exec(
			os.Process_Desc{command = []string{compiler_path(), "examples/hello.loke", pair[0]}}, context.allocator,
		)
		testing.expectf(t, err == nil && state.exit_code == 2, "%s exited with %d (%v)", pair[0], state.exit_code, err)
		testing.expectf(t, strings.contains(string(stderr), pair[1]), "%s was not rejected", pair[0])
	}

	// compiler-guide.md "CPU levels": a level spelled any other way, or one
	// not offered yet, is a usage error rather than a guess.
	for cpu in ([]string{"-cpu=x86-64-v4", "-cpu=native", "-cpu=", "-cpu=X86-64-V3"}) {
		state, _, stderr, err := exec(
			os.Process_Desc{command = []string{compiler_path(), "examples/hello.loke", "-parse-only", cpu}},
			context.allocator,
		)
		testing.expectf(t, err == nil, "cannot validate %s", cpu)
		testing.expectf(t, state.exit_code == 2, "%s did not exit 2", cpu)
		testing.expectf(t, strings.contains(string(stderr), "-cpu needs"), "%s was not rejected", cpu)
	}

	// A run does one thing, `-emit-ll` included, and only the one that writes an
	// output needs its name.
	for pair in ([][2]string{{"-fmt-check", "-doc"}, {"-parse-only", "-emit-ll"}, {"-emit-ll", "-check-layout"}}) {
		both_state, _, both_stderr, both_err := exec(
			os.Process_Desc{command = []string{compiler_path(), "examples/hello.loke", pair[0], pair[1]}},
			context.allocator,
		)
		testing.expectf(t, both_err == nil && both_state.exit_code == 2, "%s with %s did not exit 2", pair[0], pair[1])
		testing.expectf(t, strings.contains(string(both_stderr), "cannot be combined"), "%s with %s was not rejected", pair[0], pair[1])
	}
	_, _, root_stderr, root_err := exec(
		os.Process_Desc{command = []string{compiler_path(), `C:\`, "-fmt-check"}},
		context.allocator,
	)
	testing.expectf(t, root_err == nil && !strings.contains(string(root_stderr), "needs -o"), "-fmt-check asked a root for -o:\n%s", string(root_stderr))

	for collection in ([]string{"-collection:foo=", "-collection:foo:bar=tests"}) {
		state, _, stderr, err := exec(
			os.Process_Desc {
				command = []string{compiler_path(), "examples/hello.loke", "-parse-only", collection},
			},
			context.allocator,
		)
		testing.expectf(t, err == nil, "cannot validate %s", collection)
		testing.expectf(t, state.exit_code == 1, "%s succeeded", collection)
		testing.expectf(t, strings.contains(string(stderr), "error[L0333]"), "%s was not rejected", collection)
	}
}

// The seed runtime is found beside the compiler, not beside the caller
// (m6a-plan decision "Runtime language and discovery"): compiling from an
// unrelated working directory must still link, and an explicit `-runtime`
// directory must replace the bundled one rather than adding to it.
@(test)
seed_runtime_is_found_from_anywhere :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	cwd := os.get_working_directory(context.temp_allocator) or_else ""
	compiler := compiler_path()
	source := join_path({cwd, "examples", "hello.loke"}, context.temp_allocator)
	exe := join_path({cwd, TMP, "runtime-elsewhere.exe"}, context.temp_allocator)
	elsewhere := join_path({cwd, TMP}, context.temp_allocator)

	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler, source, "-o", exe}, working_dir = elsewhere},
		context.allocator,
	)
	testing.expectf(t, err == nil, "cannot run %s from %s", compiler, elsewhere)
	testing.expectf(t, state.exit_code == 0, "compiling from %s failed:\n%s", elsewhere, string(stderr))

	// An empty directory is a directory that exists and holds no `.c` inputs, so
	// the override really replaced the bundled tree.
	bare := join_path({cwd, TMP, "empty-runtime"}, context.temp_allocator)
	os.make_directory(bare)
	replaced, _, replaced_stderr, replaced_err := exec(
		os.Process_Desc {
			command = []string{compiler, source, "-o", exe, fmt.tprintf("-runtime=%s", bare)},
		},
		context.allocator,
	)
	testing.expectf(t, replaced_err == nil, "cannot run %s", compiler)
	testing.expectf(t, replaced.exit_code == 2, "expected an explicit -runtime to replace the bundled tree")
	testing.expectf(
		t,
		strings.contains(string(replaced_stderr), "L0551") &&
		strings.contains(string(replaced_stderr), bare),
		"expected L0551 naming %s, got:\n%s",
		bare,
		string(replaced_stderr),
	)
}

// A runtime directory that exists but cannot be listed says so, rather than
// being reported as empty or as missing; one that is missing says that. The
// first is skipped where the access rule cannot be set.
@(test)
unlistable_runtime_directory_is_reported :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	refused_with :: proc(t: ^testing.T, runtime_dir, reason: string) {
		source := absolute("examples/hello.loke")
		exe := absolute(fmt.tprintf("%s/runtime-denied.exe", TMP))
		state, _, stderr, err := exec(
			os.Process_Desc{command = []string{compiler_path(), source, "-o", exe, fmt.tprintf("-runtime=%s", runtime_dir)}},
			context.allocator,
		)
		testing.expectf(
			t,
			err == nil && state.exit_code == 2 && strings.contains(string(stderr), "L0551") && strings.contains(string(stderr), reason),
			"expected L0551 saying the directory %s, got:\n%s",
			reason,
			string(stderr),
		)
	}
	missing := absolute(fmt.tprintf("%s/missing-runtime", TMP))
	remove_tree(missing)
	refused_with(t, missing, "does not exist")

	denied := absolute(fmt.tprintf("%s/denied-runtime", TMP))
	os.make_directory(denied)
	when ODIN_OS == .Windows {
		user := os.get_env("USERNAME", context.temp_allocator)
		deny := []string{"icacls", denied, "/deny", fmt.tprintf("%s:(RD)", user)}
		allow := []string{"icacls", denied, "/remove:d", user}
	} else {
		deny := []string{"chmod", "000", denied}
		allow := []string{"chmod", "755", denied}
	}
	refused, _, _, refused_err := exec(os.Process_Desc{command = deny}, context.allocator)
	if refused_err != nil || refused.exit_code != 0 {
		return
	}
	defer exec(os.Process_Desc{command = allow}, context.allocator)
	// An administrator, or root, lists it anyway.
	if _, listed := os.read_all_directory_by_path(denied, context.temp_allocator); listed == nil {
		return
	}
	refused_with(t, denied, "cannot be listed")
}

// A seed runtime that exists but does not define everything the module calls
// is a runtime failure, not a foreign one. `loke_rt.h` makes the ABI version
// part of every exported name so a stale directory fails to link instead of
// agreeing on a changed record — and that link failure has to name the runtime
// it came from, since the program here imports nothing foreign at all.
@(test)
a_partial_seed_runtime_is_not_a_foreign_failure :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	partial := fmt.tprintf("%s/partial-runtime", TMP)
	os.make_directory(partial)
	// The header plus one source: enough to compile, far too little to link.
	for name in ([]string{"loke_rt.h", "alloc.c"}) {
		content, content_err := os.read_entire_file(join_path({"runtime", name}, context.temp_allocator), context.allocator)
		if !testing.expectf(t, content_err == nil, "cannot read runtime/%s", name) {
			return
		}
		defer delete(content)
		_ = os.write_entire_file(join_path({partial, name}, context.temp_allocator), content)
	}

	state, _, stderr, err := exec(
		os.Process_Desc {
			command = []string {
				compiler_path(), "examples/hello.loke",
				"-o", fmt.tprintf("%s/partial-runtime.exe", TMP),
				fmt.tprintf("-runtime=%s", partial),
			},
		},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "cannot run %s", compiler_path()) {
		return
	}
	testing.expectf(t, state.exit_code == 2, "a partial seed runtime linked")
	testing.expectf(
		t,
		!strings.contains(string(stderr), "L0633"),
		"a partial seed runtime was blamed on a foreign import:\n%s",
		string(stderr),
	)
	testing.expectf(
		t,
		strings.contains(string(stderr), "L0403") && strings.contains(string(stderr), partial),
		"expected L0403 naming %s, got:\n%s",
		partial,
		string(stderr),
	)
}

// A program calling a foreign function no library defines, written as
// `<name>.loke`: it compiles, and its link fails.
@(private = "file")
missing_foreign_program :: proc(t: ^testing.T, name: string) -> (source: string, ok: bool) {
	os.make_directory(TMP)
	source = fmt.tprintf("%s/%s.loke", TMP, name)
	text := `package main;

when (LOKE_OS == .Windows) {
	foreign import system "system:kernel32.lib";
} else {
	foreign import system "system:c";
}

foreign system {
	@(link_name="LokeNoSuchKernelFunction")
	missing :: proc "c" () -> i32 ---;
}

main :: proc() {
	missing();
}
`
	return source, testing.expectf(t, os.write_entire_file(source, transmute([]u8)text) == nil, "cannot write %s", source)
}

// A failed link reports the linker's errors and nothing ahead of them. Linking
// the bundled runtime's cached objects compiles no C, so a header flag would
// draw clang's unused-argument warning first.
@(test)
a_failed_link_reports_no_unused_arguments :: proc(t: ^testing.T) {
	source, written := missing_foreign_program(t, "missing-foreign")
	if !written {
		return
	}
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), source, "-o", fmt.tprintf("%s/missing-foreign.exe", TMP)}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "cannot run %s", compiler_path()) {
		return
	}
	testing.expectf(t, state.exit_code == 2, "a call to a missing foreign function linked")
	testing.expectf(
		t,
		strings.contains(string(stderr), "L0633") && strings.contains(string(stderr), "LokeNoSuchKernelFunction"),
		"expected L0633 naming the missing function, got:\n%s",
		string(stderr),
	)
	testing.expectf(
		t,
		!strings.contains(string(stderr), "unused-command-line-argument"),
		"the link report carries clang's unused-argument warning:\n%s",
		string(stderr),
	)
}

// Microsoft's linker reports on standard output, where lld-link and clang use
// standard error, and clang's version decides which of them links an
// unoptimized build. A stand-in for a clang whose linker reported there pins
// that half on a machine whose own clang runs the other. `-runtime` keeps the
// stand-in from being asked to build the runtime's cache first.
@(test)
a_failed_link_reports_what_either_linker_said :: proc(t: ^testing.T) {
	if _, _, has_clang := host_toolchain(); !has_clang {
		skipped_capability(t, "no usable clang, so the stand-in for one is not linked")
		return
	}
	source, written := missing_foreign_program(t, "missing-foreign-stdout")
	stand_in := fmt.tprintf("%s/microsoft-linker.exe", TMP)
	if !written || !compile_example(t, "tests/obj/microsoft_linker.loke", stand_in, nil) {
		return
	}
	inherited, environ_err := os.environ(context.allocator)
	if !testing.expect(t, environ_err == nil, "cannot read this process's environment") {
		return
	}
	expect_diagnostic_with_env(
		t,
		{compiler_path(), source, "-runtime=runtime", "-o", fmt.tprintf("%s/missing-foreign-stdout.exe", TMP)},
		append_env(inherited, fmt.tprintf("LOKE_CLANG=%s", launch_path(stand_in))),
		"L0633",
		"LNK2019: unresolved external symbol LokeNoSuchKernelFunction",
	)
}

// The three inputs and outputs a build cannot reach: a source file that is not
// there, a generated module that cannot be written, and a foreign import whose
// file is missing. Each is named by path, because a wrong one and a missing
// installation look the same from inside the toolchain. These need a driver
// invocation of their own -- an `err` fixture is a file that exists, compiled
// to a path that works.
@(test)
unreachable_inputs_and_outputs_are_named :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	absent := fmt.tprintf("%s/no-such-source.loke", TMP)
	os.remove(absent)
	expect_diagnostic(t, {compiler_path(), absent}, 1, "L0001", absent)

	// A directory that does not exist, so deriving `<output>.ll` from `-o` and
	// writing it fails where the module is written rather than where it is built.
	unwritable := fmt.tprintf("%s/no-such-directory/module.exe", TMP)
	expect_diagnostic(
		t,
		{compiler_path(), "examples/hello.loke", "-emit-ll", "-o", unwritable},
		2,
		"L0401",
		"module.ll",
	)
	expect_diagnostic(
		t,
		{compiler_path(), "examples/hello.loke", "-emit-ll", "-o", unwritable},
		2,
		"L0401",
		"there is no directory `",
	)

	// Written here rather than kept as a corpus case: no corpus compiles a
	// program for its link, and a stray `.loke` under `tests/` is swept up by a
	// glob that means something else.
	source := fmt.tprintf("%s/missing-foreign-import.loke", TMP)
	_ = os.write_entire_file(source, transmute([]u8)string(
`package main;

foreign import missing "./no-such-library.lib";

foreign missing {
	absent :: proc "c" () -> i32 ---;
}

main :: proc() { _ = absent(); }
`))
	expect_diagnostic(
		t,
		{compiler_path(), source, "-o", fmt.tprintf("%s/missing-foreign-import.exe", TMP)},
		2,
		"L0631",
		"no-such-library.lib",
	)
}

// design.md "Foreign system": a file named twice, in any spelling, is linked once, so one that is
// missing is missing once.
@(test)
a_foreign_file_is_one_input_in_any_spelling :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	source := fmt.tprintf("%s/foreign-spellings.loke", TMP)
	defer os.remove(source)
	whole, _ := strings.replace_all(absolute(TMP + "/none.obj"), "\\", "/", context.temp_allocator)
	program := fmt.tprintf("package main;\nforeign import a \"none.obj\";\nforeign import b \"%s\";\nforeign import c \"../tmp/none.obj\";\nmain :: proc() {{ }}\n", whole)
	_ = os.write_entire_file(source, transmute([]u8)program)
	state, _, stderr, err := exec(os.Process_Desc{command = []string{compiler_path(), source, "-o", TMP + "/foreign-spellings.exe"}}, context.temp_allocator)
	testing.expectf(t, err == nil && state.exit_code == 2 && strings.count(string(stderr), "error[L0631]") == 1, "exits %d:\n%s", state.exit_code, string(stderr))
}

// A path on the command line may use any character, which Windows' narrow arguments
// cannot say. Both the one read and the one reported keep it.
@(test)
a_path_may_hold_any_character :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	source := fmt.tprintf("%s/caf\u00e9-\u65e5.loke", TMP)
	_ = os.write_entire_file(source, transmute([]u8)string("package main;\n\nmain :: proc() {}\n"))
	defer os.remove(source)
	state, _, stderr, err := exec(os.Process_Desc{command = []string{compiler_path(), source, "-doc"}}, context.allocator)
	testing.expectf(t, err == nil && state.exit_code == 0, "%s was not read:\n%s", source, string(stderr))
	absent := fmt.tprintf("%s/no-such-\u00e9\u65e5.loke", TMP)
	expect_diagnostic(t, {compiler_path(), absent}, 1, "L0001", absent)
}

// The two tools the driver shells out to, each named by the path it tried. Both
// are reported from the environment override, which is the only way a machine
// that has the tool can be asked what a machine without it sees -- and the
// assembler's absence is otherwise only ever *skipped* here.
@(test)
a_missing_tool_is_named_by_the_path_it_tried :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	inherited, environ_err := os.environ(context.allocator)
	if !testing.expect(t, environ_err == nil, "cannot read this process's environment") {
		return
	}

	absent_clang := fmt.tprintf("%s/no-such-clang.exe", TMP)
	expect_diagnostic_with_env(
		t,
		{compiler_path(), "examples/hello.loke", "-o", fmt.tprintf("%s/no-clang.exe", TMP)},
		append_env(inherited, fmt.tprintf("LOKE_CLANG=%s", absent_clang)),
		"L0402",
		absent_clang,
	)

	absent_nasm := fmt.tprintf("%s/no-such-nasm.exe", TMP)
	expect_diagnostic_with_env(
		t,
		{compiler_path(), "tests/obj/asm_exe.loke", "-o", fmt.tprintf("%s/no-nasm.exe", TMP)},
		append_env(inherited, fmt.tprintf("LOKE_NASM=%s", absent_nasm)),
		"L0632",
		"helper.asm",
	)
}

// `inherited` with `entry` added. `os.environ` ends with an empty entry on
// Linux, which AddressSanitizer takes for the end of the environment.
@(private)
append_env :: proc(inherited: []string, entry: string) -> []string {
	out := make([dynamic]string, 0, len(inherited) + 1, context.temp_allocator)
	for existing in inherited {
		if existing != "" {
			append(&out, existing)
		}
	}
	append(&out, entry)
	return out[:]
}

// One compiler run that must fail with `code` in its diagnostics and `names` in
// the text -- the path, so a wrong one is distinguishable from a missing one.
@(private)
expect_diagnostic :: proc(t: ^testing.T, command: []string, exit: int, code, names: string) {
	expect_diagnostic_env(t, command, nil, exit, code, names)
}

@(private)
expect_diagnostic_with_env :: proc(t: ^testing.T, command: []string, env: []string, code, names: string) {
	expect_diagnostic_env(t, command, env, 2, code, names)
}

@(private)
expect_diagnostic_env :: proc(t: ^testing.T, command: []string, env: []string, exit: int, code, names: string) {
	state, _, stderr, err := exec(
		os.Process_Desc{command = command, env = env},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "cannot run %s", command[0]) {
		return
	}
	testing.expectf(t, state.exit_code == exit, "%s: expected exit %d, got %d\n%s", code, exit, state.exit_code, string(stderr))
	testing.expectf(
		t,
		strings.contains(string(stderr), code) && strings.contains(string(stderr), names),
		"expected %s naming %s, got:\n%s",
		code,
		names,
		string(stderr),
	)
}

// Temporary extensions can name the requested executable on Windows.
@(test)
a_temporary_path_alias_preserves_the_output :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	for extension, index in ([]string{"ll", "LL", "natvis", "NATVIS"}) {
		out := fmt.tprintf("%s/path-alias-output-%d.%s", TMP, index, extension)
		os.remove(out)
		state, _, stderr, err := exec(
			os.Process_Desc{command = []string{compiler_path(), "examples/hello.loke", "-g", "-o", out}},
			context.allocator,
		)
		if !testing.expectf(t, err == nil && state.exit_code == 0, "building to %s failed:\n%s", out, string(stderr)) {
			continue
		}
		if !testing.expectf(t, os.is_file(out), "the build reported success and left no %s", out) {
			continue
		}
		run_state, stdout, run_stderr, run_err := exec(
			os.Process_Desc{command = []string{launch_path(out)}}, context.allocator,
		)
		testing.expectf(t, run_err == nil && run_state.exit_code == 0, "cannot run %s:\n%s", out, string(run_stderr))
		testing.expectf(t, normalise(string(stdout)) == "The answer is 42", "%s printed %q", out, string(stdout))
	}

	// The linker reads the natvis rules while it writes the executable, so
	// rules that would share its path are kept beside it instead.
	if !targets_windows(t, "natvis") {
		return
	}
	out := fmt.tprintf("%s/path-alias-kept.natvis", TMP)
	rules := fmt.tprintf("%s.natvis", out)
	os.remove(out)
	os.remove(rules)
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "examples/hello.loke", "-g", "-keep-temps", "-o", out}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "building to %s failed:\n%s", out, string(stderr)) {
		return
	}
	kept, kept_err := os.read_entire_file(rules, context.temp_allocator)
	testing.expectf(
		t,
		kept_err == nil && strings.contains(string(kept), "<AutoVisualizer"),
		"-keep-temps left no natvis rules at %s",
		rules,
	)
}

// `-Wl,` would split the natvis path at a comma and the linker would get pieces.
@(test)
a_comma_in_the_output_reaches_the_linker_whole :: proc(t: ^testing.T) {
	if _, _, has_clang := host_toolchain(); !has_clang {
		skipped_capability(t, "no usable clang, so nothing is linked")
		return
	}
	os.make_directory(TMP)
	out := fmt.tprintf("%s/comma,name.exe", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "examples/hello.loke", "-g", "-o", out}},
		context.allocator,
	)
	testing.expectf(t, err == nil && state.exit_code == 0, "building to %s failed:\n%s", out, string(stderr))
}

// `-emit-ll` writes the module and nothing the link it skips would read.
@(test)
emit_ll_writes_no_natvis :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	out := fmt.tprintf("%s/emit-only.exe", TMP)
	rules := fmt.tprintf("%s/emit-only.natvis", TMP)
	os.remove(rules)
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/ll/debug_info.loke", "-g", "-emit-ll", "-o", out}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "-g -emit-ll failed:\n%s", string(stderr)) {
		return
	}
	testing.expectf(t, os.is_file(fmt.tprintf("%s/emit-only.ll", TMP)), "-emit-ll left no module beside %s", out)
	testing.expectf(t, !os.exists(rules), "-g -emit-ll left %s", rules)
}

// `-g` writes natvis rules for a map's entries and a `dyn` view's value, and
// the linker stores them in the PDB, where Visual Studio and WinDbg find them.
// No debugger runs here, so this pins the rules and their delivery only.
@(test)
a_debug_build_carries_its_natvis :: proc(t: ^testing.T) {
	if !targets_windows(t, "natvis") {
		return
	}
	if _, _, has_clang := host_toolchain(); !has_clang {
		skipped_capability(t, "no usable clang, so nothing is linked")
		return
	}
	os.make_directory(TMP)
	out := fmt.tprintf("%s/natvis.exe", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/ll/debug_info.loke", "-g", "-keep-temps", "-o", out}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "the -g build failed:\n%s", string(stderr)) {
		return
	}
	natvis, natvis_err := os.read_entire_file(fmt.tprintf("%s/natvis.natvis", TMP), context.allocator)
	if !testing.expect(t, natvis_err == nil, "-g -keep-temps left no .natvis") {
		return
	}
	for rule in ([]string{`<Type Name="string$">`, `<Type Name="map$`, `$key*)((char*)table + table->keys_offset + slot * 24)`, `Condition="witness == &amp;witness$`}) {
		testing.expectf(t, strings.contains(string(natvis), rule), "the .natvis has no `%s`:\n%s", rule, string(natvis))
	}
	pdb, pdb_err := os.read_entire_file(fmt.tprintf("%s/natvis.pdb", TMP), context.allocator)
	testing.expect(t, pdb_err == nil && strings.contains(string(pdb), "<CustomListItems"), "the PDB does not carry the natvis rules")
}

// The same rules read by a real debugger: cdb, from WinDbg or the Windows SDK,
// stops in `stop` and prints the caller's locals. `LOKE_CDB` names it; else it
// is `cdb` or WinDbg's `cdbX64` alias on PATH, or the SDK's own copy.
@(test)
a_debugger_shows_values :: proc(t: ^testing.T) {
	if !targets_windows(t, "cdb") {
		return
	}
	cdb := os.get_env("LOKE_CDB", context.temp_allocator)
	candidates := cdb != "" ? []string{cdb} : []string{"cdb", "cdbX64", `C:\Program Files (x86)\Windows Kits\10\Debuggers\x64\cdb.exe`}
	cdb = ""
	// Windows app aliases can raise handled exceptions during launch. Odin's
	// test thread catches those as failures, so probe on the harness workers.
	probes := make([]Exec, len(candidates), context.temp_allocator)
	for candidate, i in candidates {
		// Cloned: a slice literal's storage is this iteration's, and the next
		// one's candidate would overwrite it before any probe ran.
		probes[i].command = slice.clone([]string{candidate, "-version"}, context.temp_allocator)
	}
	exec_all(probes)
	for candidate, i in candidates {
		if probes[i].err == nil && probes[i].state.exit_code == 0 {
			cdb = candidate
			break
		}
	}
	if cdb == "" {
		skipped_capability(t, "no cdb, so no debugger reads the natvis rules")
		return
	}
	os.make_directory(TMP)
	dir := absolute(TMP)
	exe := join_path({dir, "debugger_values.exe"}, context.temp_allocator)
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/debugger/values.loke", "-g", "-o", exe}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "the -g build failed:\n%s", string(stderr)) {
		return
	}
	commands := "ld debugger_values; bp debugger_values!stop; g; .frame 1; dv /t; dx ages; dx ids; dx shape; g; .frame 1; dx point; dx label; g; g; .frame 1; dx held.inner; g; .frame 1; dx placed; q"
	run, stdout, stderr2, err2 := exec(
		os.Process_Desc{command = []string{cdb, "-lines", "-y", dir, "-c", commands, exe}},
		context.allocator,
	)
	// cdb reports on standard output, a failure to start the program included.
	if !testing.expectf(
		t, err2 == nil && run.exit_code == 0,
		"%s failed (%v, exit %d):\n%s%s", cdb, err2, run.exit_code, string(stdout), string(stderr2),
	) {
		return
	}
	for shown in ([]string{
		`string$ name = "loke"`,
		`string_view$ view = "loke"`,
		`ages = { len=1 }`,
		`["[\"Bob\"]"]`,
		`"seven" [Type: map$`,
		`int64 count = 0n2`,
		`string$ text = "seven"`,
		`width            : 3`,
		`height           : 4`,
		`label            : "loke"`,
		`alpha            : 11`,
		`height           : 41`,
	}) {
		testing.expectf(t, strings.contains(string(stdout), shown), "cdb does not show `%s`:\n%s", shown, string(stdout))
	}
}

// The same values on Linux, through the lldb formatters in editors/lldb/loke.py:
// lldb stops in `stop` and prints the caller's locals. `LOKE_LLDB` names it;
// else it is `lldb` on PATH.
@(test)
lldb_shows_values :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		log.info("the lldb formatters are checked on Linux; skipping")
		return
	} else {
		lldb := os.get_env("LOKE_LLDB", context.temp_allocator)
		if lldb == "" {
			lldb = "lldb"
		}
		if probe, _, _, probe_err := exec(os.Process_Desc{command = []string{lldb, "--version"}}, context.allocator);
		   probe_err != nil || probe.exit_code != 0 {
			skipped_capability(t, "no lldb, so no debugger reads the lldb formatters")
			return
		}
		os.make_directory(TMP)
		exe := absolute(fmt.tprintf("%s/debugger_values", TMP))
		state, _, stderr, err := exec(
			os.Process_Desc{command = []string{compiler_path(), "tests/debugger/values.loke", "-g", "-o", exe}},
			context.allocator,
		)
		if !testing.expectf(t, err == nil && state.exit_code == 0, "the -g build failed:\n%s", string(stderr)) {
			return
		}
		command := make([dynamic]string, context.temp_allocator)
		append(&command, lldb, "--batch")
		for step in ([]string{
			// Quoted, so a checkout path with a space stays one argument.
			fmt.tprintf(`command script import "%s"`, absolute("editors/lldb/loke.py")),
			"breakpoint set --name stop",
			"run",
			"frame select 1",
			"frame variable",
			"continue",
			"frame select 1",
			"frame variable",
			"continue",
			"continue",
			"frame select 1",
			"frame variable held.inner",
			"continue",
		}) {
			append(&command, "-o", step)
		}
		append(&command, exe)
		run, stdout, stderr2, err2 := exec(os.Process_Desc{command = command[:]}, context.allocator)
		if !testing.expectf(
			t, err2 == nil && run.exit_code == 0,
			"%s failed (%v, exit %d):\n%s%s", lldb, err2, run.exit_code, string(stdout), string(stderr2),
		) {
			return
		}
		for shown in ([]string{
			`(string$) name = "loke"`,
			`(string_view$) view = "loke"`,
			`ages = len=1 {`,
			`["Bob"] = 2`,
			`[7] = "seven"`,
			`count = 2`,
			`shape = Box {`,
			`tail = len=2 {`,
			`[1] = 7`,
			`list = len=2 cap=2 {`,
			`[1] = 9`,
			`figure = square {`,
			`round = round(2.5)`,
			`link = next(0x`,
			`none = none`,
			`lists = {`,
			`[0] = len=2 cap=2 {`,
			`[7] = len=1 {`,
			`[8] = 9`,
			`bag = many(len=2 cap=2) {`,
			`[1] = 12`,
			`[(width = 3, height = 4)] = 12`,
			`point = (width = 3, height = 4)`,
			`label = "loke"`,
			`held.inner = (alpha = 11, beta = 12)`,
		}) {
			testing.expectf(t, strings.contains(string(stdout), shown), "lldb does not show `%s`:\n%s", shown, string(stdout))
		}
	}
}

// Every diagnostic code the compiler can write is pinned by a case somewhere,
// so a new one arrives with the fixture that demonstrates it rather than
// silently unpinned. The exceptions are listed here rather than discovered: an
// invariant guard that no source can reach, and the fallback `require_const`
// writes only when an evaluation failed without reporting -- each with the
// reasoning recorded at its site.
UNPINNED :: []string {
	// `parse_declaration`, entered only through `starts_declaration`, which has
	// already scanned the names and the `:`.
	"L0207",
	// A constant always parses with a value, and `---` reaches the checker only
	// as `x: T = ---`.
	"L0307",
	"L0381",
	// `require_const`'s context-named fallback: every failing path in the
	// evaluator reports first.
	"L0311",
	"L0325",
	"L0506",
	"L0340",
	// `check_literal`'s guard: the lexer has already refused every malformed
	// spelling, and a float literal too large to hold is `L0390`.
	"L0351",
	// Invariant guards: an emission contract violation, and `unsupported_construct`
	// — every arm that used to reach it was given an honest diagnostic in M7.
	"L0405",
	"L0350",
	// `-migrate` reporting its own rewrite wrong, which no input should reach.
	"L0751",
	// `core:fmt` without its own `Writer`.
	"L0601",
	// A `base:runtime` without `Type_Info`; the runtime is always loaded.
	"L0575",
}

@(test)
every_diagnostic_code_is_pinned :: proc(t: ^testing.T) {
	emitted := make(map[string]bool, 0, context.temp_allocator)
	sources, _ := filepath.glob("src/*.odin", context.temp_allocator)
	for path in sources {
		if strings.has_suffix(path, "_test.odin") {
			continue
		}
		text, text_err := os.read_entire_file(path, context.temp_allocator)
		if text_err != nil {
			continue
		}
		for code in quoted_codes(string(text)) {
			emitted[code] = true
		}
	}
	testing.expectf(t, len(emitted) > 100, "found only %d diagnostic codes in src/", len(emitted))

	// A code is pinned by any case that names it, and by the harness tests above
	// for the diagnostics no corpus shape can reach.
	pinned := make(map[string]bool, 0, context.temp_allocator)
	patterns := []string {
		"tests/err/*.expected",
		"tests/pkg_err/*.expected",
		"tests/syntax_err/*.expected",
		"tests/corpus_test.odin",
		"src/*_test.odin",
	}
	for pattern in patterns {
		files, _ := filepath.glob(pattern, context.temp_allocator)
		for path in files {
			text, text_err := os.read_entire_file(path, context.temp_allocator)
			if text_err != nil {
				continue
			}
			for code in bare_codes(string(text)) {
				pinned[code] = true
			}
		}
	}

	for code in UNPINNED {
		testing.expectf(
			t,
			code in emitted,
			"%s is listed as unpinned and no longer written anywhere in src/; drop the line",
			code,
		)
		pinned[code] = true
	}
	for code in emitted {
		testing.expectf(
			t,
			code in pinned,
			"%s has no case pinning it: add one, or list it in UNPINNED with the reason at its site",
			code,
		)
	}
}

// `"L0NNN"` — a code as the compiler's sources write one, quoted, so a mention
// in a comment or a message is not mistaken for a diagnostic that exists.
@(private)
quoted_codes :: proc(text: string) -> []string {
	return scan_codes(text, quoted = true)
}

// `L0NNN` anywhere — a fixture writes the bare code on its own line, and a
// harness test writes it inside a message.
@(private)
bare_codes :: proc(text: string) -> []string {
	return scan_codes(text, quoted = false)
}

@(private = "file")
scan_codes :: proc(text: string, quoted: bool) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	needle := quoted ? `"L0` : "L0"
	rest := text
	for {
		at := strings.index(rest, needle)
		if at < 0 {
			break
		}
		rest = rest[at + len(needle):]
		if len(rest) < 3 {
			break
		}
		digits := rest[:3]
		if !is_digits(digits) {
			continue
		}
		if quoted && (len(rest) < 4 || rest[3] != '"') {
			continue
		}
		append(&out, fmt.tprintf("L0%s", digits))
	}
	return out[:]
}

@(private = "file")
is_digits :: proc(s: string) -> bool {
	for c in s {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

@(test)
programs_run :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	run_programs(t, corpus_cases(t, "tests/run", TMP))
}

// Each `.loke` file in `dir`, built as `<out_dir>/<prefix><case>.exe`.
@(private)
corpus_cases :: proc(t: ^testing.T, dir, out_dir: string, prefix := "") -> []Program_Case {
	paths, _ := filepath.glob(fmt.tprintf("%s/*.loke", dir))
	testing.expectf(t, len(paths) > 0, "no cases found under %s; is the working directory the repo root?", dir)
	cases := make([]Program_Case, len(paths), context.temp_allocator)
	for path, i in paths {
		cases[i] = {path, expected_path(path), fmt.tprintf("%s/%s%s.exe", out_dir, prefix, filepath.stem(path))}
	}
	return cases
}

// A non-zero exit alone cannot prove what a panic did on the way down, so a
// trap case reads its sibling `.flags` like every other corpus — which is how
// `-panic=abort` is exercised — and may pin the stdout produced before the
// failure with a `.expected` file (m6a-plan decision "Corpora"). The panic
// report itself is pinned by a required `.expected-err`: an exit code alone
// lets a case named for one failure pass on any other.
@(test)
programs_trap :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	run_programs(t, corpus_cases(t, "tests/trap", TMP, "trap-"), trap = true)
}

// design.md "Test procedures": `-test` builds the root package's tests and runs
// each in a process of its own, so the report names every outcome.
@(test)
test_builds_report_each_test :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	entries, _ := filepath.glob("tests/test/*")
	cases := make([dynamic]string, context.temp_allocator)
	for entry in entries {
		if os.is_dir(entry) || strings.has_suffix(entry, ".loke") {
			append(&cases, entry)
		}
	}
	testing.expect(t, len(cases) > 0, "no test-build cases found")
	jobs := make([]Exec, len(cases), context.temp_allocator)
	for path, i in cases {
		command := make([dynamic]string, context.temp_allocator)
		exe := fmt.tprintf("%s/test-%s.test.exe", TMP, filepath.stem(path))
		append(&command, compiler_path(), path, "-test", "-o", exe)
		append(&command, ..env_flags())
		append(&command, ..extra_flags(path))
		jobs[i].command = command[:]
	}
	exec_all(jobs)
	for path, i in cases {
		job := jobs[i]
		if !testing.expectf(t, job.err == nil, "%s: cannot run %s", path, compiler_path()) {
			continue
		}
		expected, expected_err := os.read_entire_file(expected_path(path), context.temp_allocator)
		if !testing.expectf(t, expected_err == nil, "%s: missing .expected file", path) {
			continue
		}
		report := normalise(string(expected))
		failing := strings.has_prefix(report, "FAIL ") || strings.contains(report, "\nFAIL ")
		testing.expectf(
			t, job.state.exit_code == (failing ? 1 : 0),
			"%s: exited with %d\n%s", path, job.state.exit_code, string(job.stderr),
		)
		testing.expectf(
			t, normalise(string(job.stdout)) == report,
			"%s: expected\n%s\ngot\n%s", path, report, normalise(string(job.stdout)),
		)
	}
}

// A test executable runs one test by name, as the runner calls it, and exits
// with status 2 on a name no test has or on a second argument. It selects the
// test before the providers start, so a factory never sees the name.
@(test)
a_test_executable_runs_one_test_by_name :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	Run :: struct {
		args:   []string,
		exit:   int,
		stdout: string,
		stderr: string,
	}
	Fixture :: struct {
		root: string,
		runs: []Run,
	}
	fixtures := []Fixture {
		{
			"tests/test/outcomes.loke",
			{
				{{"prints_and_passes"}, 0, "not shown", ""},
				{{"returns_its_failure"}, 1, "", "error: Not_A_Digit"},
				{{"absent"}, 2, "", "loke: no test is named `absent`"},
				{{"parses_a_digit", "absent"}, 2, "", "loke: a test executable takes at most one test name"},
				// With no name, every test in order, stopping at the first failure.
				{{}, 1, "", "error: Not_A_Digit"},
			},
		},
		// The allocator factory asserts that `os.args` holds only the path.
		{"tests/test/provider_args", {{{"one"}, 0, "", ""}, {{"absent"}, 2, "", "loke: no test is named `absent`"}}},
	}
	for fixture, index in fixtures {
		exe := fmt.tprintf("%s/test-by-name-%d.test.exe", TMP, index)
		build, _, build_stderr, build_err := exec(
			os.Process_Desc{command = []string{compiler_path(), fixture.root, "-build-mode=test", "-o", exe}},
			context.allocator,
		)
		if !testing.expectf(t, build_err == nil && build.exit_code == 0, "%s: test build failed\n%s", fixture.root, string(build_stderr)) {
			continue
		}
		for run in fixture.runs {
			command := make([dynamic]string, context.temp_allocator)
			append(&command, launch_path(exe))
			append(&command, ..run.args)
			state, stdout, stderr, err := exec(os.Process_Desc{command = command[:]}, context.allocator)
			if !testing.expectf(t, err == nil, "%s %v: cannot run", fixture.root, run.args) {
				continue
			}
			testing.expectf(t, state.exit_code == run.exit, "%s %v: exited with %d", fixture.root, run.args, state.exit_code)
			testing.expectf(t, normalise(string(stdout)) == run.stdout, "%s %v: stdout %q", fixture.root, run.args, string(stdout))
			testing.expectf(t, normalise(string(stderr)) == run.stderr, "%s %v: stderr %q", fixture.root, run.args, string(stderr))
		}
	}
}

// compiler-guide.md "Running tests at once": the report is the same whether the
// tests run beside each other or not.
@(test)
a_test_run_reports_alike_at_any_setting :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	jobs: [3]Exec
	for flag, i in ([3]string{"-test-jobs=1", "-test-jobs=2", "-test-jobs=64"}) {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, compiler_path(), "tests/test/outcomes.loke", "-test", flag)
		append(&command, "-o", fmt.tprintf("%s/test-alike-%d.test.exe", TMP, i))
		jobs[i].command = command[:]
	}
	exec_all(jobs[:])
	expected, _ := os.read_entire_file("tests/test/outcomes.expected", context.temp_allocator)
	for job in jobs {
		testing.expectf(t, job.err == nil && job.state.exit_code == 1, "%v exited with %d (%v)", job.command, job.state.exit_code, job.err)
		testing.expectf(
			t, normalise(string(job.stdout)) == normalise(string(expected)),
			"%v: got\n%s%s", job.command, string(job.stdout), string(job.stderr),
		)
	}
}

// compiler-guide.md "Running tests at once": ending `lokec`, here at once and
// with no chance to clean up, ends the tests it is running. Each writes to a file
// of its own without end, so a file that no longer grows is a test that is gone.
@(test)
ending_a_test_run_ends_its_tests :: proc(t: ^testing.T) {
	SOURCE :: `package beats;

import "core:fs";
import "core:time";

beat :: proc(file: string_view) {
	for (beats := 0; beats < 6000; beats += 1) {
		_ = fs.append_text(file, "x") or_else panic("cannot write");
		time.sleep(10 * time.MILLISECOND);
	}
}

@(test)
one :: proc() { beat("DIR/one"); }

@(test)
other :: proc() { beat("DIR/other"); }
`
	dir := fmt.tprintf("%s/beats", TMP)
	remove_tree(dir)
	os.make_directory(TMP)
	os.make_directory(dir)
	source := fmt.tprintf("%s/beats.loke", dir)
	program, _ := strings.replace_all(SOURCE, "DIR", dir, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(source, program) == nil, "cannot write the program") {
		return
	}
	process, start_err := os.process_start(
		os.Process_Desc{command = {compiler_path(), source, "-test", "-test-jobs=2", "-o", fmt.tprintf("%s/beats.test.exe", dir)}},
	)
	if !testing.expectf(t, start_err == nil, "cannot run %s: %v", compiler_path(), start_err) {
		return
	}
	files := [2]string{fmt.tprintf("%s/one", dir), fmt.tprintf("%s/other", dir)}
	started := time.tick_now()
	for !(os.exists(files[0]) && os.exists(files[1])) {
		_, wait_err := os.process_wait(process, 20 * time.Millisecond)
		if !testing.expect(t, wait_err == os.General_Error.Timeout, "`lokec` ended before both tests had begun") {
			return
		}
		if !testing.expect(t, time.tick_since(started) < DEADLINE, "the tests did not run at once") {
			break
		}
	}
	_ = os.process_kill(process)
	_, _ = os.process_wait(process)

	size_of_beats :: proc(files: [2]string) -> (total: i64) {
		for file in files {
			info, _ := os.stat(file, context.temp_allocator)
			total += info.size
		}
		return
	}
	// The system may take a moment to end them, but nowhere near their minute.
	ended := false
	for tries := 0; tries < 10 && !ended; tries += 1 {
		before := size_of_beats(files)
		time.sleep(500 * time.Millisecond)
		ended = size_of_beats(files) == before
	}
	testing.expect(t, ended, "the tests outlived the `lokec` that ran them")
}

// A bundled package's own tests reach its private declarations, which a
// program under tests/run cannot: core:time gives its rule evaluation known
// rules that way. `core/...`, `base/...`, `compiler/...`, and the driver that compares
// two compilers are tested as trees: every package in them must compile as a root,
// and every test in them must pass.
@(test)
library_packages_pass_their_tests :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	trees := []string{"core/...", "base/...", "compiler/...", "tests/compare/..."}
	jobs := make([]Exec, len(trees), context.temp_allocator)
	for tree, i in trees {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, compiler_path(), tree, "-test", "-o", fmt.tprintf("%s/library", TMP))
		append(&command, ..env_flags())
		jobs[i].command = command[:]
	}
	exec_all(jobs)
	for tree, i in trees {
		job := jobs[i]
		if !testing.expectf(t, job.err == nil, "%s: cannot run %s", tree, compiler_path()) {
			continue
		}
		testing.expectf(
			t, job.state.exit_code == 0,
			"%s: a package did not compile or a test failed\n%s%s", tree, string(job.stdout), string(job.stderr),
		)
	}
	testing.expectf(
		t, !strings.contains(string(jobs[0].stdout), ", 0 with tests"),
		"no package in core declares a test\n%s", string(jobs[0].stdout),
	)
}

// compiler-guide.md "Testing a tree": a `/...` input tests each package of the
// tree as a root of its own, lists those with tests and those not built, and
// totals them. `-o` stands in for the directory holding the tree.
@(test)
a_tree_tests_each_package :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	out := fmt.tprintf("%s/tree", TMP)
	remove_tree(out)
	command := make([dynamic]string, context.temp_allocator)
	append(&command, compiler_path(), "tests/test_tree/...", "-test", "-o", out)
	append(&command, ..env_flags())
	state, stdout, stderr, err := exec(os.Process_Desc{command = command[:]}, context.allocator)
	if !testing.expect(t, err == nil, "cannot run the tree") {
		return
	}
	expected, _ := os.read_entire_file("tests/test_tree.expected", context.temp_allocator)
	testing.expectf(t, state.exit_code == 1, "exited with %d\n%s", state.exit_code, string(stderr))
	testing.expectf(
		t, normalise(string(stdout)) == normalise(string(expected)),
		"expected\n%s\ngot\n%s", normalise(string(expected)), normalise(string(stdout)),
	)
	testing.expectf(t, strings.contains(string(stderr), "c_broken/broken.loke"), "no diagnostic for c_broken\n%s", string(stderr))
	testing.expectf(t, !strings.contains(string(stderr), "skipped.loke"), "the `.hidden` directory was checked\n%s", string(stderr))
	testing.expectf(t, !strings.contains(string(stderr), "set_aside.loke"), "the `_set_aside` directory was checked\n%s", string(stderr))
	Output :: struct {
		path:  string,
		built: bool,
	}
	for output in ([]Output {
		{"test_tree.test" + HOST_EXE, true},
		{"test_tree/a_failing.test" + HOST_EXE, true},
		{"test_tree/d_nested/inner.test" + HOST_EXE, true},
		{"test_tree/b_untested.test" + HOST_EXE, false},
		{"test_tree/c_broken.test" + HOST_EXE, false},
	}) {
		path := fmt.tprintf("%s/%s", out, output.path)
		testing.expectf(t, os.exists(path) == output.built, "%s: built is %v", output.path, !output.built)
	}

	// An action that stops at one package refuses a tree, spelled with either
	// separator.
	rejected, _, rejected_stderr, rejected_err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests\\test_tree\\...", "-doc"}},
		context.allocator,
	)
	testing.expect(t, rejected_err == nil, "cannot run the rejected tree")
	testing.expectf(t, rejected.exit_code == 2, "-doc on a tree exited with %d", rejected.exit_code)
	testing.expect(
		t, strings.contains(string(rejected_stderr), "needs -test, -build-mode=test, -fmt, -migrate, or -api"),
		"missing tree diagnostic",
	)
}

// The generated IR is not compared whole — that would break on every temporary
// renumbering. Each case lists the instruction shapes that must survive: the
// integer guards, the short-circuit phi, the bounds and nil checks, the defer
// flags, recursive aggregate equality, and the indirect call.
//
// Every module is also handed to LLVM itself. `-emit-ll` stops before clang and
// most cases here have no `tests/run` twin, so nothing else ever parses what
// they generate: substring matching alone passes on IR that cannot be assembled.
@(test)
generated_ir_keeps_its_shape :: proc(t: ^testing.T) {
	// Its own directory: `tests/run` shares case names, and a run case deletes its
	// `.ll` once linked, which raced this test's reading the same path.
	dir := fmt.tprintf("%s/ll", TMP)
	os.make_directory(TMP)
	os.make_directory(dir)
	cases, _ := filepath.glob("tests/ll/*.loke")
	testing.expect(t, len(cases) > 0, "no IR cases found")

	// Cloned out of the temporary allocator: this outlives the loop below.
	found_clang, has_clang := host_clang()
	clang := strings.clone(found_clang)
	if !has_clang {
		skipped_capability(t, "no clang runs, so the generated IR is never assembled")
	}

	for path in cases {
		if !runs_on_target(path) {
			continue
		}
		expected, expected_err := read_expected(expected_path(path))
		if !testing.expectf(t, expected_err == nil, "%s: missing .expected file", path) {
			continue
		}

		exe := fmt.tprintf("%s/%s.exe", dir, filepath.stem(path))
		command := make([dynamic]string, context.temp_allocator)
		append(&command, compiler_path(), path, "-o", exe, "-emit-ll")
		append(&command, ..extra_flags(path))
		state, _, stderr, err := exec(os.Process_Desc{command = command[:]}, context.allocator)
		if !testing.expectf(t, err == nil, "%s: cannot run %s", path, compiler_path()) {
			continue
		}
		if !testing.expectf(t, state.exit_code == 0, "%s: compile failed\n%s", path, string(stderr)) {
			continue
		}

		ll_path := fmt.tprintf("%s/%s.ll", dir, filepath.stem(path))
		ir, ir_err := os.read_entire_file(ll_path, context.allocator)
		if !testing.expectf(t, ir_err == nil, "%s: no IR at %s", path, ll_path) {
			continue
		}
		if has_clang {
			assembled, _, reject, assemble_err := exec(
				os.Process_Desc {
					command = []string {
						clang, "-x", "ir", "-c", ll_path,
						"-o", fmt.tprintf("%s/%s.ll.o", dir, filepath.stem(path)),
					},
				},
				context.allocator,
			)
			testing.expectf(t, assemble_err == nil, "%s: cannot run %s", path, clang)
			testing.expectf(
				t,
				assembled.exit_code == 0,
				"%s: LLVM rejects the generated IR:\n%s",
				path,
				string(reject),
			)
		}
		for raw_line in strings.split_lines(normalise(string(expected))) {
			line := strings.trim_space(raw_line)
			if line == "" {
				continue
			}
			if strings.has_prefix(line, "not ") {
				absent := line[len("not "):]
				testing.expectf(t, !ir_contains(string(ir), absent), "%s: IR contains %q", path, absent)
				continue
			}
			testing.expectf(t, ir_contains(string(ir), line), "%s: IR does not contain %q", path, line)
		}
	}
}

// A `*` matches any run of characters inside one IR line. A type name carries
// a number (`%struct.Point.49`), and which one a type gets is decided by the
// order the module first uses types in, so a fixture quoting one asserted that order
// rather than the shape it meant to pin. The wildcard stops at a line ending: a
// fragment quoted from one instruction must still be found in one instruction,
// not assembled from two.
@(private)
ir_contains :: proc(ir: string, pattern: string) -> bool {
	if !strings.contains(pattern, "*") {
		return strings.contains(ir, pattern)
	}
	segments := strings.split(pattern, "*", context.temp_allocator)
	for line in strings.split_lines(ir, context.temp_allocator) {
		if ir_line_matches(line, segments) {
			return true
		}
	}
	return false
}

@(private = "file")
ir_line_matches :: proc(line: string, segments: []string) -> bool {
	rest := line
	for segment in segments {
		// Empty where the pattern begins or ends with `*`, or writes two in a row.
		if segment == "" {
			continue
		}
		at := strings.index(rest, segment)
		if at < 0 {
			return false
		}
		rest = rest[at + len(segment):]
	}
	return true
}

// The matcher's interesting property is what it refuses: a `*` that crossed a
// line ending would let two unrelated instructions satisfy one quoted shape.
@(test)
ir_wildcard_stays_inside_one_line :: proc(t: ^testing.T) {
	ir := "%t1 = getelementptr %struct.Point.49, ptr %p\n%t2 = add i64 %a, %b\n"
	testing.expect(t, ir_contains(ir, "%t1 = getelementptr %struct.Point.*, ptr %p"))
	testing.expect(t, ir_contains(ir, "getelementptr %struct.Point.49, ptr %p"))
	testing.expect(t, ir_contains(ir, "*add i64*"))
	// Both halves are present, one per line, so only the line bound rejects this.
	testing.expect(t, !ir_contains(ir, "%t1 = *%b"))
	testing.expect(t, !ir_contains(ir, "%struct.Point.*, ptr %q"))
}

// Unwind environments assign slots on first use. Keep thunk emission in that
// same order: iterating the symbol-to-slot map here used to produce several
// byte-distinct modules for one unchanged input.
@(test)
generated_ir_is_reproducible :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	exe := fmt.tprintf("%s/deterministic.exe", TMP)
	ll_path := fmt.tprintf("%s/deterministic.ll", TMP)
	baseline: string
	for run := 0; run < 12; run += 1 {
		state, _, stderr, err := exec(
			os.Process_Desc{command = []string{
				compiler_path(), "tests/run/m3_eval.loke", "-o", exe, "-emit-ll",
			}},
			context.allocator,
		)
		if !testing.expectf(t, err == nil, "run %d: cannot run %s", run + 1, compiler_path()) {
			return
		}
		if !testing.expectf(t, state.exit_code == 0, "run %d: compile failed\n%s", run + 1, string(stderr)) {
			return
		}
		ir, ir_err := os.read_entire_file(ll_path, context.allocator)
		if !testing.expectf(t, ir_err == nil, "run %d: no IR at %s", run + 1, ll_path) {
			return
		}
		if run == 0 {
			baseline = string(ir)
			continue
		}
		if !testing.expectf(t, string(ir) == baseline, "run %d: generated IR changed", run + 1) {
			return
		}
	}
}

// compiler-guide.md "Reproducible builds": one program built twice, in directories
// of its own and more than a second apart, gives the same bytes. A linker that
// writes the time, or anything that reads a path, shows here.
@(test)
a_build_is_reproducible :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	root :: TMP + "/reproducible"
	remove_tree(root)
	defer remove_tree(root)
	levels := []string{"none", "speed"}
	built := [2]string{"first", "second"}
	for directory, run in built {
		if run > 0 {
			time.sleep(1100 * time.Millisecond)
		}
		jobs := make([]Exec, len(levels), context.temp_allocator)
		for level, i in levels {
			out := fmt.tprintf("%s/%s/%s", root, directory, level)
			if !testing.expectf(t, os.make_directory_all(out) == nil, "cannot make %s", out) { return }
			command := make([dynamic]string, context.temp_allocator)
			append(&command, compiler_path(), "examples/hello.loke", "-keep-temps", fmt.tprintf("-opt=%s", level))
			append(&command, "-o", fmt.tprintf("%s/hello.exe", out))
			jobs[i].command = command[:]
		}
		exec_all(jobs)
		for job in jobs {
			if !testing.expectf(t, job.err == nil && job.state.exit_code == 0, "%v: %v\n%s", job.command, job.err, string(job.stderr)) {
				return
			}
		}
	}
	for level in levels {
		for file in ([]string{"hello.ll", "hello.exe"}) {
			first, first_err := os.read_entire_file(fmt.tprintf("%s/%s/%s/%s", root, built[0], level, file), context.temp_allocator)
			second, second_err := os.read_entire_file(fmt.tprintf("%s/%s/%s/%s", root, built[1], level, file), context.temp_allocator)
			if testing.expectf(t, first_err == nil && second_err == nil, "-opt=%s: cannot read %s", level, file) {
				testing.expectf(t, string(first) == string(second), "-opt=%s: %s differs between two builds", level, file)
			}
		}
	}
}

// `-check-layout` builds a second module that asks LLVM for the size,
// alignment, and field offsets of every type in the file, runs it, and compares
// the answers with the checker's cached layout. What the folded built-ins
// themselves produce is a tests/run case.
@(test)
layout_agrees_with_llvm :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	cases, _ := filepath.glob("tests/layout/*.loke")
	testing.expect(t, len(cases) > 0, "no layout cases found")

	for path in cases {
		exe := fmt.tprintf("%s/layout-%s.exe", TMP, filepath.stem(path))
		state, stdout, stderr, err := exec(
			os.Process_Desc{command = []string{compiler_path(), path, "-o", exe, "-check-layout"}},
			context.allocator,
		)
		if !testing.expectf(t, err == nil, "%s: cannot run %s", path, compiler_path()) {
			continue
		}
		testing.expectf(
			t,
			state.exit_code == 0,
			"%s: the checker and LLVM disagree\n%s%s",
			path,
			string(stdout),
			string(stderr),
		)
	}
}

// The probe is not the program: `-o` keeps what it held, and with a bare name,
// which `CreateProcess` would not look for in the working directory, the probe
// still runs. `-g` leaves no PDB behind for it.
@(test)
the_layout_probe_leaves_the_output_alone :: proc(t: ^testing.T) {
	if _, _, has_clang := host_toolchain(); !has_clang {
		skipped_capability(t, "no usable clang, so nothing is linked")
		return
	}
	dir := fmt.tprintf("%s/layout-output", TMP)
	remove_tree(dir)
	os.make_directory_all(dir)
	out := fmt.tprintf("%s/program.exe", dir)
	if !testing.expect(t, os.write_entire_file(out, transmute([]byte)string("the real output")) == nil, "cannot write the output") {
		return
	}
	state, _, stderr, err := exec(
		os.Process_Desc {
			command     = []string{compiler_path(), launch_path("tests/layout/types.loke"), "-o", "program.exe", "-g", "-check-layout"},
			working_dir = dir,
		},
		context.allocator,
	)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "-check-layout failed:\n%s", string(stderr)) {
		return
	}
	kept, read_err := os.read_entire_file(out, context.temp_allocator)
	testing.expectf(t, read_err == nil && string(kept) == "the real output", "-check-layout changed %s", out)
	entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	testing.expectf(t, len(entries) == 1, "-check-layout left %d files in %s", len(entries), dir)
}

// Every value kind the checker lays out reaches LLVM, the ones that are not
// declared records as well.
@(test)
the_layout_probe_covers_carrier_kinds :: proc(t: ^testing.T) {
	if _, _, has_clang := host_toolchain(); !has_clang {
		skipped_capability(t, "no usable clang, so nothing is linked")
		return
	}
	os.make_directory(TMP)
	exe := fmt.tprintf("%s/layout-carriers.exe", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/layout/text_and_handles.loke", "-o", exe, "-check-layout", "-keep-temps"}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "-check-layout failed:\n%s", string(stderr)) {
		return
	}
	probe, read_err := os.read_entire_file(fmt.tprintf("%s/layout-carriers.layout.ll", TMP), context.temp_allocator)
	if !testing.expect(t, read_err == nil, "-keep-temps left no probe module") {
		return
	}
	testing.expectf(t, strings.contains(string(probe), "getelementptr (<4 x float>, ptr null, i64 1)"), "no probe asks for a vector's size:\n%s", string(probe))
	testing.expectf(t, strings.contains(string(probe), "getelementptr (%loke.string, ptr null, i64 1)"), "no probe asks for a string's size:\n%s", string(probe))
}

// compiler-guide.md "Targets": without `-o`, a file's executable is its stem
// with the target's extension, and a directory's is a sibling named after it,
// which on Linux, whose executables have none, takes `.out` rather than the
// directory's own path. `lokec .` names the same sibling as the directory's
// name does.
@(test)
a_build_without_an_output_path_runs_from_its_default :: proc(t: ^testing.T) {
	DIRECTORY_EXE :: ".exe" when ODIN_OS == .Windows else ".out"
	root := absolute(fmt.tprintf("%s/default-output", TMP))
	remove_tree(root)
	package_dir := fmt.tprintf("%s/diamond", root)
	goldens := make([dynamic]string, context.temp_allocator)
	copy_package_sources("tests/pkg/diamond", package_dir, &goldens)
	hello, _ := os.read_entire_file("examples/hello.loke", context.temp_allocator)
	_ = os.write_entire_file(fmt.tprintf("%s/hello.loke", root), hello)
	diamond, _ := os.read_entire_file("tests/pkg/diamond.expected", context.temp_allocator)

	Build :: struct {
		input, working_dir, exe, expected: string,
	}
	package_exe := strings.concatenate({package_dir, DIRECTORY_EXE}, context.temp_allocator)
	for build in ([]Build {
		{package_dir, "", package_exe, string(diamond)},
		{".", package_dir, package_exe, string(diamond)},
		{"hello.loke", root, fmt.tprintf("%s/hello%s", root, HOST_EXE), "The answer is 42"},
	}) {
		os.remove(build.exe)
		state, _, stderr, err := exec(
			os.Process_Desc{command = []string{compiler_path(), build.input}, working_dir = build.working_dir},
			context.allocator,
		)
		label := fmt.tprintf("`lokec %s` in %q", build.input, build.working_dir)
		if !testing.expectf(t, err == nil && state.exit_code == 0, "%s failed:\n%s", label, string(stderr)) {
			continue
		}
		run_state, stdout, _, run_err := exec(os.Process_Desc{command = []string{build.exe}}, context.allocator)
		if !testing.expectf(t, run_err == nil, "%s left nothing to run at %s", label, build.exe) {
			continue
		}
		testing.expectf(
			t, run_state.exit_code == 0 && normalise(string(stdout)) == normalise(build.expected),
			"%s: %s exited with %d and printed %q", label, build.exe, run_state.exit_code, string(stdout),
		)
	}
}

// standard-library.md "Standard byte streams and line input": a write to
// standard output whose reader has gone is `Broken_Pipe`, an error the program
// sees, as on Windows, rather than the end of the process, which on Linux
// takes ignoring SIGPIPE at startup.
@(test)
a_closed_pipe_is_an_error_the_program_sees :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	source := fmt.tprintf("%s/closed-pipe.loke", TMP)
	text := `package main; import "core:io"; import "core:term";

main :: proc() {
	out := term.stdout();
	switch (out.write("lost\n".bytes())) {
	case .ok: panic("a write to a pipe with no reader succeeded");
	case .err(error): if (!io.is(error, .Broken_Pipe)) { panic("the write failed, but not as Broken_Pipe"); }
	}
}
`
	if !testing.expectf(t, os.write_entire_file(source, transmute([]u8)text) == nil, "cannot write %s", source) {
		return
	}
	exe := fmt.tprintf("%s/closed-pipe%s", TMP, HOST_EXE)
	state, _, stderr, err := exec(os.Process_Desc{command = []string{compiler_path(), source, "-o", exe}}, context.allocator)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "cannot build %s:\n%s", source, string(stderr)) {
		return
	}
	reader, writer, pipe_err := os.pipe()
	if !testing.expectf(t, pipe_err == nil, "cannot make a pipe: %v", pipe_err) {
		return
	}
	os.close(reader)
	process, start_err := os.process_start(os.Process_Desc{command = []string{launch_path(exe)}, stdout = writer})
	os.close(writer)
	if !testing.expectf(t, start_err == nil, "cannot run %s: %v", exe, start_err) {
		return
	}
	run_state, wait_err := os.process_wait(process, DEADLINE)
	testing.expectf(
		t, wait_err == nil && run_state.exited && run_state.exit_code == 0,
		"writing to a pipe with no reader ended %s: exited %v with %d", exe, run_state.exited, run_state.exit_code,
	)
}

// Multi-file and import behaviour cannot be expressed by the one-file corpora:
// each case is a directory passed to the compiler as one root, and may hold
// imported subdirectories of its own.
@(test)
packages_run :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	paths := case_directories(t, "tests/pkg")
	cases := make([]Program_Case, len(paths), context.temp_allocator)
	for path, i in paths {
		cases[i] = {path, fmt.tprintf("%s.expected", path), fmt.tprintf("%s/pkg-%s.exe", TMP, filepath.base(path))}
	}
	run_programs(t, cases)
}

// A package's mangled prefix comes from its directory, not from whichever import
// spelling the discovery walk bound first: `tests/pkg/spelling` reaches one
// directory both relatively, from the file that sorts first, and through the
// collection it lives in. `packages_run` already proves the program builds and
// runs; this asserts the name it built.
@(test)
package_keys_come_from_the_directory :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	exe := fmt.tprintf("%s/spelling-ir.exe", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc {
			command = []string {
				compiler_path(), "tests/pkg/spelling", "-o", exe, "-emit-ll",
				"-collection", "myc=tests/pkg/spelling",
			},
		},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "cannot run %s", compiler_path()) {
		return
	}
	if !testing.expectf(t, state.exit_code == 0, "compile failed:\n%s", string(stderr)) {
		return
	}
	ir, ir_err := os.read_entire_file(fmt.tprintf("%s/spelling-ir.ll", TMP), context.allocator)
	if !testing.expect(t, ir_err == nil, "no IR was emitted") {
		return
	}
	testing.expect(
		t,
		strings.contains(string(ir), "@loke.p.myc$3alib.value"),
		"the collection the package lives in did not name it",
	)
	testing.expect(
		t,
		!strings.contains(string(ir), "@loke.p.lib.value"),
		"the relative import spelling decided the package key",
	)
}

// comments.md "Formatting". The library is kept formatted, and every program
// the corpora hold formats without a refusal or a changed token, to a layout
// that formats to itself: a copy of each directory is formatted, then checked.
@(test)
formatting_settles_and_keeps_tokens :: proc(t: ^testing.T) {
	jobs := make([dynamic]Exec, context.temp_allocator)
	for root in ([]string{"core", "base"}) {
		walk_directories(root, &jobs)
	}
	for corpus in ([]string{"tests/run", "tests/syntax", "tests/ll", "tests/trap", "tests/layout", "examples"}) {
		copy := fmt.tprintf("%s/fmt/%s", TMP, filepath.base(corpus))
		remove_tree(copy)
		os.make_directory_all(copy)
		sources, _ := filepath.glob(fmt.tprintf("%s/*.loke", corpus), context.temp_allocator)
		for source in sources {
			text, _ := os.read_entire_file(source, context.temp_allocator)
			_ = os.write_entire_file(fmt.tprintf("%s/%s", copy, filepath.base(source)), text)
		}
		formatted, _, stderr, err := exec(
			os.Process_Desc{command = []string{compiler_path(), copy, "-fmt"}},
			context.allocator,
		)
		testing.expectf(t, err == nil && formatted.exit_code == 0, "%s: -fmt failed\n%s", corpus, string(stderr))
		append(&jobs, format_check(copy))
	}
	exec_all(jobs[:])
	for job in jobs {
		testing.expectf(
			t,
			job.err == nil && job.state.exit_code == 0,
			"`%s` is not formatted, or its second formatting changed it:\n%s%s",
			job.command[1], string(job.stdout), string(job.stderr),
		)
	}
}

// `-migrate` moves a record's attributes to its declaration and changes nothing
// else.
@(test)
migrating_moves_a_records_attributes_to_its_declaration :: proc(t: ^testing.T) {
	expect_migrations(t, "migrate", {
		{"S :: struct @(packed) { a: u8 }", "@(packed) S :: struct { a: u8 }"},
		{"@(public) S :: struct @(packed, align=8) { a: u8 }", "@(public, packed, align=8) S :: struct { a: u8 }"},
		{"@(public,) S :: struct @(packed,) { a: u8 }", "@(public, packed,) S :: struct { a: u8 }"},
		{"U :: union@(zero=none)where true { none, some: int }", "@(zero=none) U :: union where true { none, some: int }"},
		{"S :: move_only struct { a: u8 }", "@(move_only) S :: struct { a: u8 }"},
		{"S :: move_only struct @(thread_affine) @(wakes_on_drop) { a: u8 }", "@(move_only, thread_affine, wakes_on_drop) S :: struct { a: u8 }"},
		{"@(public) @(require_results) S :: move_only struct @(thread_affine) { a: u8 }", "@(public) @(require_results, move_only, thread_affine) S :: struct { a: u8 }"},
		{"S :: struct($N: int) @(align=N) { a: u8 }", "@(align=N) S :: struct($N: int) { a: u8 }"},
		{"U :: union($T: type) @(zero=none) where size_of(T) > 0 { none, some: T }", "@(zero=none) U :: union($T: type) where size_of(T) > 0 { none, some: T }"},
		{"S :: (move_only struct @(packed) { a: u8 });", "@(move_only, packed) S :: (struct { a: u8 });"},
		{"S :: struct\n\t@(packed)\n{\n\ta: u8,\n}", "@(packed) S :: struct\n{\n\ta: u8,\n}"},
		{"S :: struct @(packed)\n{\n\ta: u8,\n}", "@(packed) S :: struct\n{\n\ta: u8,\n}"},
		{"S :: struct @(packed)\r\n{\r\n\ta: u8,\r\n}", "@(packed) S :: struct\r\n{\r\n\ta: u8,\r\n}"},
		{"S :: struct @(align=/* why */ 8) { a: u8 }", "@(align=/* why */ 8) S :: struct { a: u8 }"},
		{"S :: struct /* kept */ @(packed) { a: u8 }", "@(packed) S :: struct /* kept */ { a: u8 }"},
		{"S  ::  struct  @(packed)  { a: u8 }", "@(packed) S  ::  struct  { a: u8 }"},
		{"S : type : struct @(packed) { a: u8 }", "@(packed) S : type : struct { a: u8 }"},
		{"impl T { S :: struct @(packed) { a: u8 } }", "impl T { @(packed) S :: struct { a: u8 } }"},
		{"f :: proc() { S :: move_only struct { a: u8 } }", "f :: proc() { @(move_only) S :: struct { a: u8 } }"},
		{"f :: proc() { g(proc() { S :: struct @(packed) { a: u8 } }); }", "f :: proc() { g(proc() { @(packed) S :: struct { a: u8 } }); }"},
		// Written well already, or nothing of the kind.
		{"@(packed) S :: struct { a: u8 }", "@(packed) S :: struct { a: u8 }"},
		{"move_only := 3;\nS  ::  struct { move_only: int }", "move_only := 3;\nS  ::  struct { move_only: int }"},
	})
}

// `-migrate` moves a mutable slice's `mut` into its brackets, and leaves the
// address operator where it is one.
@(test)
migrating_moves_mut_into_a_slices_brackets :: proc(t: ^testing.T) {
	expect_migrations(t, "migrate_slices", {
		{"f :: proc() { x := &mut a[:]; }", "f :: proc() { x := a[mut :]; }"},
		{"f :: proc() { x := &mut a[lo:hi]; }", "f :: proc() { x := a[mut lo:hi]; }"},
		{"f :: proc() { x := &mut a[ lo : hi ]; }", "f :: proc() { x := a[mut lo : hi ]; }"},
		{"f :: proc() { x := & mut  p^.items[i][1:]; }", "f :: proc() { x := p^.items[i][mut 1:]; }"},
		{"f :: proc() { x := (&mut a[:]).indexed(); }", "f :: proc() { x := (a[mut :]).indexed(); }"},
		{"f :: proc() { fill(&mut g(&mut a[:n])[1:], &mut b); }", "f :: proc() { fill(g(a[mut :n])[mut 1:], &mut b); }"},
		{"f :: proc() { return&mut a[:]; }", "f :: proc() { return a[mut :]; }"},
		{"f :: proc() { x := &mut /* why */ a[:]; }", "f :: proc() { x := /* why */ a[mut :]; }"},
		{"f :: proc() { x := &mut\n\t\ta[:]; }", "f :: proc() { x :=\n\t\ta[mut :]; }"},
		// A line break already separates `mut` from the bound: no trailing space.
		{"f :: proc() { x := &mut a[\n\t\t:\n\t]; }", "f :: proc() { x := a[mut\n\t\t:\n\t]; }"},
		{"f :: proc() { x := &mut a[\r\n\t\t:\r\n\t]; }", "f :: proc() { x := a[mut\r\n\t\t:\r\n\t]; }"},
		{"S :: struct @(packed) { a: [2]u8 }\nf :: proc(s: ^mut S) { x := &mut s^.a[:]; }", "@(packed) S :: struct { a: [2]u8 }\nf :: proc(s: ^mut S) { x := s^.a[mut :]; }"},
		// Written well already, or the address operator.
		{"f :: proc() { x := a[mut :]; y := &mut a[0]; z := &mut (a[:]); w := &a[:]; }", "f :: proc() { x := a[mut :]; y := &mut a[0]; z := &mut (a[:]); w := &a[:]; }"},
	})
}

@(private = "file")
Migration :: struct { before, after: string }

// Each `before`, as a file's only item, becomes `after`, which a second run
// leaves alone.
@(private = "file")
expect_migrations :: proc(t: ^testing.T, name: string, cases: []Migration) {
	dir := fmt.tprintf("%s/%s", TMP, name)
	remove_tree(dir)
	os.make_directory_all(dir)
	path := fmt.tprintf("%s/case.loke", dir)
	for test_case in cases {
		_ = os.write_entire_file(path, transmute([]u8)fmt.tprintf("package main;\n%s\n", test_case.before))
		changes := test_case.before != test_case.after
		checked, stdout, _, check_err := exec(os.Process_Desc{command = []string{compiler_path(), path, "-migrate-check"}}, context.allocator)
		testing.expectf(t, check_err == nil && checked.exit_code == (changes ? 1 : 0), "-migrate-check on `%s` exited %d", test_case.before, checked.exit_code)
		testing.expectf(t, strings.contains(string(stdout), "case.loke") == changes, "-migrate-check on `%s` listed: %s", test_case.before, string(stdout))
		for _ in 0 ..< 2 {
			state, _, stderr, err := exec(os.Process_Desc{command = []string{compiler_path(), path, "-migrate"}}, context.allocator)
			testing.expectf(t, err == nil && state.exit_code == 0, "-migrate failed on `%s`:\n%s", test_case.before, string(stderr))
			text, _ := os.read_entire_file(path, context.temp_allocator)
			testing.expectf(t, string(text) == fmt.tprintf("package main;\n%s\n", test_case.after), "`%s` became:\n%s", test_case.before, string(text))
		}
	}
}

// What `-migrate` cannot move, it names, and the file is left as it was.
@(test)
migrating_refuses_what_it_cannot_move :: proc(t: ^testing.T) {
	cases := []string {
		"x: Option(move_only struct { a: int }) = .none;",
		"f :: proc(y: union @(zero=a) { a, b: int }) {}",
		"S :: struct @(packed) /* between */ @(align=8) { a: u8 }",
		"S :: struct @(packed // why\n) { a: u8 }",
		"S :: struct @(packed, /* between */ align=8) { a: u8 }",
		"S :: struct @(x = proc() { T :: struct @(packed) { a: u8 } }) { b: u8 }",
	}
	dir := fmt.tprintf("%s/migrate_refused", TMP)
	remove_tree(dir)
	os.make_directory_all(dir)
	path := fmt.tprintf("%s/case.loke", dir)
	for source in cases {
		written := fmt.tprintf("package main;\n%s\n", source)
		_ = os.write_entire_file(path, transmute([]u8)written)
		state, _, stderr, err := exec(os.Process_Desc{command = []string{compiler_path(), path, "-migrate"}}, context.allocator)
		testing.expectf(t, err == nil && state.exit_code == 1 && strings.contains(string(stderr), "L0752"), "`%s` was not refused:\n%s", source, string(stderr))
		text, _ := os.read_entire_file(path, context.temp_allocator)
		testing.expectf(t, string(text) == written, "the refused `%s` became:\n%s", source, string(text))
	}
}

// `-fmt` and `-fmt-check` list a directory's files rather than matching a
// pattern built from its name, so brackets in the name are only characters.
@(test)
formatting_a_directory_reads_its_name_literally :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/fmt-literal/fmt[one]", TMP)
	remove_tree(fmt.tprintf("%s/fmt-literal", TMP))
	os.make_directory_all(dir)
	path := fmt.tprintf("%s/messy.loke", dir)
	_ = os.write_entire_file(path, transmute([]u8)string("package main;\nmain :: proc() {\nx := 1;\n_ = x;\n}\n"))

	checked, stdout, _, err := exec(os.Process_Desc{command = []string{compiler_path(), dir, "-fmt-check"}}, context.allocator)
	testing.expectf(
		t, err == nil && checked.exit_code == 1 && strings.contains(string(stdout), "messy.loke"),
		"-fmt-check passed a directory holding an unformatted file:\n%s", string(stdout),
	)
	formatted, _, stderr, format_err := exec(os.Process_Desc{command = []string{compiler_path(), dir, "-fmt"}}, context.allocator)
	testing.expectf(t, format_err == nil && formatted.exit_code == 0, "-fmt failed:\n%s", string(stderr))
	text, _ := os.read_entire_file(path, context.temp_allocator)
	testing.expectf(t, strings.contains(string(text), "\tx := 1;"), "-fmt left the file unformatted:\n%s", string(text))
}

// compiler-guide.md "Trees": `-fmt-check` and `-fmt` take the files of each
// package of a tree, and of no directory the tree skips.
@(test)
a_tree_formats_each_package :: proc(t: ^testing.T) {
	root := fmt.tprintf("%s/fmt-tree", TMP)
	remove_tree(root)
	messy := "package inner;\nhelper :: proc() {\nx := 1;\n_ = x;\n}\n"
	paths := []string {
		fmt.tprintf("%s/top.loke", root),
		fmt.tprintf("%s/below/inner/inner.loke", root),
		fmt.tprintf("%s/_set_aside/aside.loke", root),
	}
	for path in paths {
		os.make_directory_all(filepath.dir(path))
		_ = os.write_entire_file(path, transmute([]u8)messy)
	}
	tree := fmt.tprintf("%s/...", root)

	checked, stdout, _, err := exec(os.Process_Desc{command = []string{compiler_path(), tree, "-fmt-check"}}, context.allocator)
	testing.expectf(
		t,
		err == nil && checked.exit_code == 1 && strings.contains(string(stdout), "top.loke") &&
		strings.contains(string(stdout), "inner.loke") && !strings.contains(string(stdout), "aside.loke"),
		"-fmt-check on a tree exited with %d and listed:\n%s", checked.exit_code, string(stdout),
	)
	formatted, _, stderr, format_err := exec(os.Process_Desc{command = []string{compiler_path(), tree, "-fmt"}}, context.allocator)
	testing.expectf(t, format_err == nil && formatted.exit_code == 0, "-fmt on a tree failed:\n%s", string(stderr))
	for path, index in paths {
		text, _ := os.read_entire_file(path, context.temp_allocator)
		skipped := index == 2
		testing.expectf(
			t, strings.contains(string(text), "\tx := 1;") != skipped,
			"%s: -fmt on a tree left it as\n%s", path, string(text),
		)
	}
	again, again_out, _, again_err := exec(os.Process_Desc{command = []string{compiler_path(), tree, "-fmt-check"}}, context.allocator)
	testing.expectf(
		t, again_err == nil && again.exit_code == 0 && len(again_out) == 0,
		"-fmt-check on the formatted tree exited with %d and listed:\n%s", again.exit_code, string(again_out),
	)
}

// A `[]string{...}` literal lives on the stack, and these outlive the caller.
@(private)
format_check :: proc(dir: string) -> Exec {
	command := make([]string, 3, context.temp_allocator)
	command[0], command[1], command[2] = compiler_path(), dir, "-fmt-check"
	return Exec{command = command}
}

@(private)
walk_directories :: proc(dir: string, jobs: ^[dynamic]Exec) {
	append(jobs, format_check(dir))
	entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for entry in entries {
		if entry.type == .Directory {
			walk_directories(fmt.tprintf("%s/%s", dir, entry.name), jobs)
		}
	}
}

// `-doc` prints the package's public API, each declaration with the comments
// directly above it, and must match `<case>.expected` exactly.
@(test)
documentation_lists_the_public_api :: proc(t: ^testing.T) {
	cases, _ := filepath.glob("tests/doc/*.loke")
	testing.expect(t, len(cases) > 0, "no documentation cases found")
	for path in cases {
		state, stdout, stderr, err := exec(
			os.Process_Desc{command = []string{compiler_path(), path, "-doc"}},
			context.allocator,
		)
		if !testing.expectf(t, err == nil && state.exit_code == 0, "%s: -doc failed\n%s", path, string(stderr)) {
			continue
		}
		expected, expected_err := os.read_entire_file(expected_path(path), context.temp_allocator)
		if !testing.expectf(t, expected_err == nil, "%s: missing .expected file", path) {
			continue
		}
		testing.expectf(
			t,
			normalise(string(stdout)) == normalise(string(expected)),
			"%s: expected\n%s\ngot\n%s",
			path, normalise(string(expected)), normalise(string(stdout)),
		)
	}
}

// compiler-guide.md "Interface files". Each case directory holds the checked-in
// `api.loki` of its root package and of each project package, so `-api-check`
// is the comparison. A copy without them gets them back from `-api`, and once
// one is edited, `-api-check` names it and fails.
@(test)
interface_files_match_their_packages :: proc(t: ^testing.T) {
	cases, _ := filepath.glob("tests/api/*")
	testing.expect(t, len(cases) > 0, "no interface-file cases found")
	for dir in cases {
		// The file does not depend on the build: `-debug` takes the other
		// branch of each `when (LOKE_DEBUG)`.
		for flag in ([]string{"", "-debug"}) {
			command := make([dynamic]string, context.temp_allocator)
			append(&command, compiler_path(), dir, "-api-check")
			if flag != "" {
				append(&command, flag)
			}
			checked, stdout, stderr, err := exec(os.Process_Desc{command = command[:]}, context.allocator)
			// A case may name a private type from a public declaration on
			// purpose, since the interface file still shows it: that warning
			// (design.md "Private names in public declarations") is the only
			// output allowed.
			reported := strings.count(string(stderr), "error[") + strings.count(string(stderr), "warning[")
			testing.expectf(
				t, err == nil && checked.exit_code == 0 && len(stdout) == 0 &&
				reported == strings.count(string(stderr), "warning[L0740]"),
				"%s: -api-check %s failed (exit %d)\n%s%s", dir, flag, checked.exit_code, string(stdout), string(stderr),
			)
		}

		copy := fmt.tprintf("%s/api/%s", TMP, filepath.base(dir))
		remove_tree(copy)
		goldens := make([dynamic]string, context.temp_allocator)
		copy_package_sources(dir, copy, &goldens)
		written, _, write_stderr, write_err := exec(
			os.Process_Desc{command = []string{compiler_path(), copy, "-api"}},
			context.allocator,
		)
		if !testing.expectf(t, write_err == nil && written.exit_code == 0, "%s: -api failed\n%s", dir, string(write_stderr)) {
			continue
		}
		for golden in goldens {
			expected, _ := os.read_entire_file(golden, context.temp_allocator)
			relative := strings.trim_prefix(golden, dir)
			got, read_err := os.read_entire_file(fmt.tprintf("%s%s", copy, relative), context.temp_allocator)
			testing.expectf(
				t, read_err == nil && normalise(string(got)) == normalise(string(expected)),
				"%s: -api wrote\n%s\ninstead of\n%s", golden, string(got), string(expected),
			)
		}

		root_file := fmt.tprintf("%s/api.loki", copy)
		edited, _ := os.read_entire_file(root_file, context.temp_allocator)
		_ = os.write_entire_file(root_file, transmute([]u8)strings.concatenate({string(edited), "\nedited :: 1;\n"}, context.temp_allocator))
		stale, stale_out, _, stale_err := exec(
			os.Process_Desc{command = []string{compiler_path(), copy, "-api-check"}},
			context.allocator,
		)
		testing.expectf(
			t, stale_err == nil && stale.exit_code == 1 && strings.contains(string(stale_out), "api.loki"),
			"%s: -api-check passed an edited interface file (exit %d)\n%s", dir, stale.exit_code, string(stale_out),
		)
	}

	// Written beside a package's files, so a file input has no package
	// directory to write into.
	file_input, _, file_stderr, file_err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/doc/shapes.loke", "-api"}},
		context.allocator,
	)
	testing.expectf(
		t, file_err == nil && file_input.exit_code == 2 && strings.contains(string(file_stderr), "needs a directory"),
		"-api accepted a file input (exit %d)\n%s", file_input.exit_code, string(file_stderr),
	)
}

// compiler-guide.md "Trees": `-api` and `-api-check` take each package of a
// tree as a root of its own, and each answers for its own interface file, so
// one that another package of the tree imports is written and listed once.
@(test)
a_tree_writes_each_interface_file :: proc(t: ^testing.T) {
	copy := fmt.tprintf("%s/api-tree", TMP)
	remove_tree(copy)
	goldens := make([dynamic]string, context.temp_allocator)
	copy_package_sources("tests/api", copy, &goldens)
	testing.expect(t, len(goldens) > 3, "no interface-file cases found")
	tree := fmt.tprintf("%s/...", copy)

	// Nothing is written yet, so every package's file is stale.
	missing, missing_out, _, missing_err := exec(os.Process_Desc{command = []string{compiler_path(), tree, "-api-check"}}, context.allocator)
	testing.expectf(
		t, missing_err == nil && missing.exit_code == 1 && strings.count(string(missing_out), "api.loki") == len(goldens),
		"-api-check on a tree without interface files exited with %d and listed:\n%s", missing.exit_code, string(missing_out),
	)
	written, _, stderr, write_err := exec(os.Process_Desc{command = []string{compiler_path(), tree, "-api"}}, context.allocator)
	if !testing.expectf(t, write_err == nil && written.exit_code == 0, "-api on a tree failed:\n%s", string(stderr)) {
		return
	}
	for golden in goldens {
		expected, _ := os.read_entire_file(golden, context.temp_allocator)
		got, read_err := os.read_entire_file(fmt.tprintf("%s%s", copy, strings.trim_prefix(golden, "tests/api")), context.temp_allocator)
		testing.expectf(
			t, read_err == nil && normalise(string(got)) == normalise(string(expected)),
			"%s: -api on a tree wrote\n%s", golden, string(got),
		)
	}
	current, current_out, _, current_err := exec(os.Process_Desc{command = []string{compiler_path(), tree, "-api-check"}}, context.allocator)
	testing.expectf(
		t, current_err == nil && current.exit_code == 0 && len(current_out) == 0,
		"-api-check on the written tree exited with %d and listed:\n%s", current.exit_code, string(current_out),
	)

	// `geometry` imports `units`: the edited file is still listed once.
	imported := fmt.tprintf("%s/geometry/units/api.loki", copy)
	text, _ := os.read_entire_file(imported, context.temp_allocator)
	_ = os.write_entire_file(imported, transmute([]u8)strings.concatenate({string(text), "\nedited :: 1;\n"}, context.temp_allocator))
	stale, stale_out, _, stale_err := exec(os.Process_Desc{command = []string{compiler_path(), tree, "-api-check"}}, context.allocator)
	testing.expectf(
		t, stale_err == nil && stale.exit_code == 1 && strings.count(string(stale_out), "api.loki") == 1 &&
		strings.contains(string(stale_out), "units"),
		"-api-check on a tree with one edited file exited with %d and listed:\n%s", stale.exit_code, string(stale_out),
	)
}

// Copies the `.loke` files of `from` and its subdirectories into `to`, and
// lists the `api.loki` files it leaves behind.
@(private)
copy_package_sources :: proc(from, to: string, goldens: ^[dynamic]string) {
	os.make_directory_all(to)
	entries, _ := os.read_all_directory_by_path(from, context.temp_allocator)
	for entry in entries {
		source := fmt.tprintf("%s/%s", from, entry.name)
		if entry.type == .Directory {
			copy_package_sources(source, fmt.tprintf("%s/%s", to, entry.name), goldens)
		} else if strings.has_suffix(entry.name, ".loke") {
			text, _ := os.read_entire_file(source, context.temp_allocator)
			_ = os.write_entire_file(fmt.tprintf("%s/%s", to, entry.name), text)
		} else if entry.name == "api.loki" {
			append(goldens, source)
		}
	}
}

// compiler-guide.md "Interface files": every bundled package's `api.loki` is
// what `-api` would write, and `-fmt` leaves it as it is.
@(test)
bundled_interface_files_are_current :: proc(t: ^testing.T) {
	jobs := make([dynamic]Exec, context.temp_allocator)
	for root in ([]string{"core", "base"}) {
		collect_interface_checks(root, &jobs)
	}
	testing.expect(t, len(jobs) > 0, "no bundled packages found")
	exec_all(jobs[:])
	for job in jobs {
		testing.expectf(
			t,
			job.err == nil && job.state.exit_code == 0 && len(job.stdout) == 0,
			"`lokec %s` failed; regenerate with `-api` and review the diff:\n%s%s",
			strings.join(job.command[1:], " ", context.temp_allocator), string(job.stdout), string(job.stderr),
		)
		// Every program that imports a bundled package would show its warnings,
		// such as a public declaration naming a private one (design.md "Private
		// names in public declarations").
		testing.expectf(
			t,
			!strings.contains(string(job.stderr), "warning["),
			"`lokec %s` warns about a bundled package:\n%s",
			strings.join(job.command[1:], " ", context.temp_allocator), string(job.stderr),
		)
	}
}

// For each directory holding a package, `-api-check` on it and `-fmt-check` on
// its interface file.
@(private)
collect_interface_checks :: proc(dir: string, jobs: ^[dynamic]Exec) {
	entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	package_dir := false
	for entry in entries {
		if entry.type == .Directory {
			collect_interface_checks(fmt.tprintf("%s/%s", dir, entry.name), jobs)
		} else if strings.has_suffix(entry.name, ".loke") {
			package_dir = true
		}
	}
	if package_dir {
		// `-debug` takes the other branch of each `when (LOKE_DEBUG)`, which
		// must not change the file.
		checks := [][]string{
			{compiler_path(), dir, "-api-check"},
			{compiler_path(), dir, "-api-check", "-debug"},
			{compiler_path(), fmt.tprintf("%s/api.loki", dir), "-fmt-check"},
		}
		for check in checks {
			append(jobs, Exec{command = slice.clone(check, context.temp_allocator)})
		}
	}
}

// design.md "Program entry and exit": the corpus runs every
// other case with no arguments, so this is the one that passes a real vector —
// including non-ASCII arguments and a surrogate pair, which is what exercises
// the UTF-16-to-UTF-8 conversion the generated `wmain` performs before the
// initial thread attaches.
@(test)
process_arguments_reach_os_args :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	exe := fmt.tprintf("%s/os-args.exe", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/os/args.loke", "-o", exe}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "cannot run %s", compiler_path()) {
		return
	}
	if !testing.expectf(t, state.exit_code == 0, "compile failed:\n%s", string(stderr)) {
		return
	}

	expected, expected_err := os.read_entire_file("tests/os/args.expected", context.allocator)
	if !testing.expect(t, expected_err == nil, "missing tests/os/args.expected") {
		return
	}
	run_state, stdout, _, run_err := exec(
		os.Process_Desc{command = []string{launch_path(exe), "alpha", "héllo", "日本", "🙂"}},
		context.allocator,
	)
	testing.expectf(t, run_err == nil, "cannot run %s", exe)
	testing.expectf(t, run_state.exit_code == 0, "exited with %d", run_state.exit_code)
	testing.expectf(
		t,
		normalise(string(stdout)) == normalise(string(expected)),
		"expected %q, got %q",
		normalise(string(expected)),
		normalise(string(stdout)),
	)
}

// `core:os` says `Option` separates a variable that is not set from one whose
// value is the empty string. Windows deletes a variable set to "", so no program
// can build that environment for itself — this is the one case that needs the
// parent to hand over an environment block, which the glob corpus cannot express.
@(test)
empty_environment_values_are_values :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	exe := fmt.tprintf("%s/os-environment.exe", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/os/environment.loke", "-o", exe}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "cannot run %s", compiler_path()) {
		return
	}
	if !testing.expectf(t, state.exit_code == 0, "compile failed:\n%s", string(stderr)) {
		return
	}

	expected, expected_err := os.read_entire_file("tests/os/environment.expected", context.allocator)
	if !testing.expect(t, expected_err == nil, "missing tests/os/environment.expected") {
		return
	}

	// `env` replaces the block wholesale, so the inherited one is carried over:
	// dropping it would change what the child can do for reasons unrelated to
	// the three variables under test.
	inherited, environ_err := os.environ(context.allocator)
	if !testing.expectf(t, environ_err == nil, "cannot read this process' environment") {
		return
	}
	block := make([dynamic]string, context.temp_allocator)
	append(&block, ..inherited)
	append(&block, "LOKE_EMPTY_PROBE=", "LOKE_VALUE_PROBE=fivec")

	run_state, stdout, _, run_err := exec(
		os.Process_Desc{command = []string{launch_path(exe)}, env = block[:]},
		context.allocator,
	)
	testing.expectf(t, run_err == nil, "cannot run %s", exe)
	testing.expectf(t, run_state.exit_code == 0, "exited with %d", run_state.exit_code)
	testing.expectf(
		t,
		normalise(string(stdout)) == normalise(string(expected)),
		"expected %q, got %q",
		normalise(string(expected)),
		normalise(string(stdout)),
	)
}

// design.md "Foreign system": an `exe` build assembles a `.asm` import with
// `nasm` and links the object it produced — the half an `obj` build refuses.
// That object is the build's own temporary, written beside the executable
// rather than into a temp directory, so it has to reach the link and it has to
// not outlive it. Skips rather than fails when `nasm` is not installed.
@(test)
assembled_inputs_reach_the_link_and_not_the_output_directory :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	nasm := os.get_env("LOKE_NASM", context.temp_allocator)
	if nasm == "" {
		nasm = "nasm"
	}
	if _, _, _, probe := exec(
		os.Process_Desc{command = []string{nasm, "-v"}},
		context.allocator,
	); probe != nil {
		skipped_capability(t, "no nasm, so an assembly import never reaches a link")
		return
	}

	// Its own directory: an assembled object is named after its source, and the
	// corpus runs several tests into TMP at once.
	dir := fmt.tprintf("%s/asm-exe", TMP)
	os.make_directory(dir)
	for stale in assembled_objects(dir) {
		os.remove(stale)
	}
	exe := fmt.tprintf("%s/asm-exe.exe", dir)

	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/obj/asm_exe.loke", "-o", exe}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "cannot run %s", compiler_path()) {
		return
	}
	if !testing.expectf(t, state.exit_code == 0, "an assembly import failed to link:\n%s", string(stderr)) {
		return
	}
	run_state, _, _, run_err := exec(os.Process_Desc{command = []string{launch_path(exe)}}, context.allocator)
	testing.expectf(t, run_err == nil, "cannot run %s", exe)
	testing.expectf(
		t,
		run_state.exit_code == 0,
		"the assembled input gave the wrong answer (exit %d)",
		run_state.exit_code,
	)
	testing.expectf(t, len(assembled_objects(dir)) == 0, "the link left its assembled object in %s", dir)

	// `-keep-temps` governs it too: the object is a build temporary like the
	// generated module, not something the build set out to produce.
	kept_state, _, kept_stderr, kept_err := exec(
		os.Process_Desc {
			command = []string{compiler_path(), "tests/obj/asm_exe.loke", "-o", exe, "-keep-temps"},
		},
		context.allocator,
	)
	testing.expectf(t, kept_err == nil, "cannot run %s", compiler_path())
	testing.expectf(
		t,
		kept_state.exit_code == 0,
		"an assembly import failed to link:\n%s",
		string(kept_stderr),
	)
	testing.expectf(
		t,
		len(assembled_objects(dir)) == 1,
		"-keep-temps did not keep the assembled object in %s",
		dir,
	)
}

// The objects `assemble_nasm` writes for `tests/obj/helper.asm`, whatever
// digest it gave them.
@(private)
assembled_objects :: proc(dir: string) -> []string {
	matches, _ := filepath.glob(fmt.tprintf("%s/helper.*%s", dir, HOST_OBJ), context.temp_allocator)
	return matches
}

// design.md "Build modes": `-build-mode=obj` produces one
// relocatable module from a non-`main` root. This links it into a C program that
// owns process entry and supplies the seed runtime, and asserts the object
// defines no entry symbol of its own.
@(test)
object_build_links_into_a_c_host :: proc(t: ^testing.T) {
	os.make_directory(TMP)

	// design.md "Build modes": one relocatable object cannot carry an assembled
	// input, so an `obj` build that imports one says what its consumer must do
	//. Every recognized assembly extension owes that diagnostic, each naming the
	// command its own syntax needs — a `.s` that slipped through would leave the
	// host an undefined symbol and no hint. This needs no toolchain, so it runs
	// before the skip below.
	assembly_cases := [][2]string {
		{"tests/obj/asm_import.loke", "nasm -f win64" when ODIN_OS == .Windows else "nasm -f elf64"},
		{"tests/obj/asm_import_gnu.loke", "clang -c"},
	}
	for assembly_case in assembly_cases {
		source, assembler := assembly_case[0], assembly_case[1]
		asm_state, _, asm_stderr, asm_err := exec(
			os.Process_Desc {
				command = []string {
					compiler_path(), source, "-build-mode=obj",
					"-o", fmt.tprintf("%s/%s.obj", TMP, filepath.stem(source)),
				},
			},
			context.allocator,
		)
		if !testing.expectf(t, asm_err == nil, "cannot run %s", compiler_path()) {
			continue
		}
		testing.expectf(t, asm_state.exit_code != 0, "an `obj` build accepted %s", source)
		testing.expectf(
			t,
			strings.contains(string(asm_stderr), "L0603") &&
			strings.contains(string(asm_stderr), assembler),
			"an `obj` build of %s did not report L0603 naming `%s`:\n%s",
			source,
			assembler,
			string(asm_stderr),
		)
	}

	clang, include_flags, found := host_toolchain()
	if !found {
		skipped_capability(t, "no clang or MSVC toolset, so no object build reaches a C host")
		return
	}

	obj := fmt.tprintf("%s/widget.obj", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc {
			command = []string{compiler_path(), "tests/obj/lib.loke", "-build-mode=obj", "-o", obj},
		},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "cannot run %s", compiler_path()) {
		return
	}
	if !testing.expectf(t, state.exit_code == 0, "the object build failed:\n%s", string(stderr)) {
		return
	}

	// The object owns no entry: a compiler-generated `main`/`wmain` would collide
	// with the host's own, and the runtime references it keeps are the point.
	nm := join_path({path_dir(clang), "llvm-nm" + HOST_EXE}, context.temp_allocator)
	if os.is_file(nm) {
		nm_state, symbols, _, nm_err := exec(
			os.Process_Desc{command = []string{nm, obj}},
			context.allocator,
		)
		if testing.expectf(t, nm_err == nil && nm_state.exit_code == 0, "cannot list %s", obj) {
			text := string(symbols)
			testing.expectf(t, !strings.contains(text, " T main"), "the object defines `main`:\n%s", text)
			testing.expectf(t, !strings.contains(text, " T wmain"), "the object defines `wmain`:\n%s", text)
			testing.expectf(t, strings.contains(text, " T widget_add"), "the object does not define `widget_add`:\n%s", text)
			// design.md "Build modes": an object that selects nothing exports no
			// initializer, so an existing host needs no change.
			testing.expectf(
				t,
				!strings.contains(text, " T loke_rt_v1_program_init"),
				"an unselected object build exported an initializer:\n%s",
				text,
			)
			testing.expectf(
				t,
				strings.contains(text, "U loke_rt_v1_"),
				"the object resolved references its host should supply:\n%s",
				text,
			)
		}
	}

	// The host link: the object, the C entry, and the seed runtime sources.
	exe := fmt.tprintf("%s/widget-host.exe", TMP)
	link_state, _, link_stderr, link_err := exec(
		os.Process_Desc{command = c_host_link_command(clang, "tests/obj/host.c", obj, exe, include_flags)},
		context.allocator,
	)
	if !testing.expectf(t, link_err == nil, "cannot run %s", clang) {
		return
	}
	if !testing.expectf(t, link_state.exit_code == 0, "the host link failed:\n%s", string(link_stderr)) {
		return
	}

	run_state, _, _, run_err := exec(os.Process_Desc{command = []string{launch_path(exe)}}, context.allocator)
	testing.expectf(t, run_err == nil, "cannot run %s", exe)
	testing.expectf(t, run_state.exit_code == 0, "the C host got the wrong answer (exit %d)", run_state.exit_code)

	selected_object_build_links_into_a_c_host(t, clang, include_flags)
	atomics_hold_under_contention(t, clang, include_flags)
}

// A C host linked with an object build: the host's entry, the object, and the
// seed runtime sources, with the libraries the compiler's own link adds,
// which `-print-toolchain` reports as `link=` lines: on Windows compiler-rt,
// for the `f16` helpers the MSVC CRT lacks.
c_host_link_command :: proc(clang, host, obj, exe: string, include_flags: []string) -> []string {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, clang, host, obj, "-o", exe, "-Wno-override-module")
	runtime_sources, _ := filepath.glob("runtime/*.c", context.temp_allocator)
	append(&command, ..runtime_sources)
	append(&command, "-I", "runtime")
	append(&command, ..include_flags)
	_, _, _, links := toolchain_report()
	append(&command, ..links)
	return command[:]
}

// design.md "Concurrency and the memory model": the atomic
// claims under real contention. The threads come from a C host that attaches
// and detaches each one explicitly, which the exports would also attach.
//
// Every assertion inside is an invariant — a count, a publication, a single run
// — never an interleaving, because an interleaving is the scheduler's answer
// rather than the program's.
@(private)
atomics_hold_under_contention :: proc(t: ^testing.T, clang: string, include_flags: []string) {
	obj := fmt.tprintf("%s/conc.obj", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc {
			command = []string {
				compiler_path(), "tests/obj/concurrentlib", "-build-mode=obj", "-o", obj,
			},
		},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "cannot run %s", compiler_path()) {
		return
	}
	if !testing.expectf(t, state.exit_code == 0, "the concurrency object build failed:\n%s", string(stderr)) {
		return
	}

	exe := fmt.tprintf("%s/conc-host.exe", TMP)
	link_state, _, link_stderr, link_err := exec(
		os.Process_Desc{command = c_host_link_command(clang, "tests/obj/concurrent_host.c", obj, exe, include_flags)},
		context.allocator,
	)
	if !testing.expectf(t, link_err == nil, "cannot run %s", clang) {
		return
	}
	if !testing.expectf(t, link_state.exit_code == 0, "the concurrency host link failed:\n%s", string(link_stderr)) {
		return
	}
	run_state, _, _, run_err := exec(os.Process_Desc{command = []string{launch_path(exe)}}, context.allocator)
	testing.expectf(t, run_err == nil, "cannot run %s", exe)
	testing.expectf(
		t, run_state.exit_code == 0,
		"an atomic invariant did not hold under contention: failure %d (see `conc_check`)",
		run_state.exit_code,
	)
}

// design.md "Floating-point operators": an export and a callback run in Loke's
// environment whatever the C host's, on its main thread and on one it starts,
// and the host gets its own back. `environment_host.c` exits with the number
// of the first check that failed.
@(test)
foreign_entries_run_in_lokes_environment :: proc(t: ^testing.T) {
	clang, include_flags, found := host_toolchain()
	if !found {
		skipped_capability(t, "no clang or MSVC toolset, so no C host calls into Loke")
		return
	}
	os.make_directory(TMP)
	obj := fmt.tprintf("%s/environment.obj", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc {
			command = []string{compiler_path(), "tests/obj/environment.loke", "-build-mode=obj", "-debug", "-o", obj},
		},
		context.allocator,
	)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "the environment object build failed:\n%s", string(stderr)) {
		return
	}
	exe := fmt.tprintf("%s/environment-host.exe", TMP)
	link_state, _, link_stderr, link_err := exec(
		os.Process_Desc{command = c_host_link_command(clang, "tests/obj/environment_host.c", obj, exe, include_flags)},
		context.allocator,
	)
	if !testing.expectf(t, link_err == nil && link_state.exit_code == 0, "the environment host link failed:\n%s", string(link_stderr)) {
		return
	}
	run_state, _, run_stderr, run_err := exec(os.Process_Desc{command = []string{launch_path(exe)}}, context.allocator)
	testing.expectf(t, run_err == nil, "cannot run %s", exe)
	testing.expectf(
		t, run_state.exit_code == 0,
		"a call into Loke ran in or left the wrong environment: check %d (see `environment_host.c`)\n%s",
		run_state.exit_code, string(run_stderr),
	)
}

// compiler-guide.md "Targets": an object build is the host target's format,
// and a build for the other target is refused before anything is written.
@(test)
a_build_is_for_the_host_target :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	obj := fmt.tprintf("%s/target-header.obj", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/obj/lib.loke", "-build-mode=obj", "-o", obj}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "the object build failed:\n%s", string(stderr)) {
		return
	}
	header, _ := os.read_entire_file(obj, context.temp_allocator)
	when ODIN_OS == .Windows {
		// An x64 COFF object starts with its machine type, 0x8664.
		testing.expectf(t, len(header) > 2 && header[0] == 0x64 && header[1] == 0x86, "not an x64 COFF object: % x", header[:min(len(header), 4)])
	} else {
		// ELF, 64-bit, little-endian, relocatable, x86-64.
		testing.expectf(
			t,
			len(header) > 20 && string(header[:4]) == "\x7fELF" && header[4] == 2 && header[5] == 1 && header[16] == 1 && header[18] == 0x3e,
			"not an x86-64 ELF relocatable object: % x", header[:min(len(header), 20)],
		)
	}

	other :: "linux-amd64" when ODIN_OS == .Windows else "windows-amd64"
	kept := fmt.tprintf("%s/target-other.obj", TMP)
	if !testing.expect(t, os.write_entire_file(kept, transmute([]byte)string("kept")) == nil, "cannot write the sentinel output") {
		return
	}
	os.remove(fmt.tprintf("%s/target-other.ll", TMP))
	for mode in ([]string{"-build-mode=obj", "-emit-ll", "-print-toolchain"}) {
		refused, _, refused_stderr, refused_err := exec(
			os.Process_Desc{command = []string{compiler_path(), "tests/obj/lib.loke", mode, "-target=" + other, "-o", kept}},
			context.allocator,
		)
		if !testing.expectf(t, refused_err == nil, "cannot run %s", compiler_path()) {
			return
		}
		testing.expectf(
			t,
			refused.exit_code == 2 && strings.contains(string(refused_stderr), fmt.tprintf("cannot build for `%s`", other)) &&
			strings.contains(string(refused_stderr), fmt.tprintf("`%s`", TARGET)),
			"%s for %s was not refused naming both targets:\n%s", mode, other, string(refused_stderr),
		)
	}
	contents, _ := os.read_entire_file(kept, context.temp_allocator)
	testing.expectf(t, string(contents) == "kept", "a refused build wrote its output: %q", string(contents))
	ll, _ := os.read_entire_file(fmt.tprintf("%s/target-other.ll", TMP), context.temp_allocator)
	testing.expectf(t, ll == nil, "a refused build wrote IR")
}

// design.md "Foreign-ABI-safe types": Loke and Clang-compiled C agree on how
// each kind of record crosses the target's C ABI, as an argument and as a
// result, in both directions, through a procedure pointer, to a C variadic,
// and where the argument registers run out. `abi_host.c` exits with the
// number of the first check that failed.
@(test)
records_cross_the_c_abi_as_clang_passes_them :: proc(t: ^testing.T) {
	clang, include_flags, found := host_toolchain()
	if !found {
		skipped_capability(t, "no clang or MSVC toolset, so no C host calls into Loke")
		return
	}
	os.make_directory(TMP)
	for opt in ([]string{"-opt=none", "-opt=speed"}) {
		obj := fmt.tprintf("%s/abi%s.obj", TMP, opt)
		state, _, stderr, err := exec(
			os.Process_Desc{command = []string{compiler_path(), "tests/obj/abi_lib.loke", "-build-mode=obj", opt, "-o", obj}},
			context.allocator,
		)
		if !testing.expectf(t, err == nil && state.exit_code == 0, "the ABI object build (%s) failed:\n%s", opt, string(stderr)) {
			continue
		}
		exe := fmt.tprintf("%s/abi-host%s.exe", TMP, opt)
		link_state, _, link_stderr, link_err := exec(
			os.Process_Desc{command = c_host_link_command(clang, "tests/obj/abi_host.c", obj, exe, include_flags)},
			context.allocator,
		)
		if !testing.expectf(t, link_err == nil && link_state.exit_code == 0, "the ABI host link (%s) failed:\n%s", opt, string(link_stderr)) {
			continue
		}
		run_state, _, run_stderr, run_err := exec(os.Process_Desc{command = []string{launch_path(exe)}}, context.allocator)
		testing.expectf(t, run_err == nil, "cannot run %s", exe)
		testing.expectf(
			t, run_state.exit_code == 0,
			"a record crossed the C ABI wrong (%s): check %d (see `abi_host.c`)\n%s",
			opt, run_state.exit_code, string(run_stderr),
		)
	}
}

// design.md "Values that outlive every scope": a C thread that never attaches
// is attached by the first export it calls, so detaching it drops its
// thread-local value; a call back into Loke from that drop neither attaches it
// again nor drops twice. `attach_host.c` exits with the number of the first
// check that failed.
@(test)
foreign_threads_attach_as_they_enter :: proc(t: ^testing.T) {
	clang, include_flags, found := host_toolchain()
	if !found {
		skipped_capability(t, "no clang or MSVC toolset, so no C thread calls into Loke")
		return
	}
	os.make_directory(TMP)
	obj := fmt.tprintf("%s/attach.obj", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/obj/attach.loke", "-build-mode=obj", "-o", obj}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "the attach object build failed:\n%s", string(stderr)) {
		return
	}
	exe := fmt.tprintf("%s/attach-host.exe", TMP)
	link_state, _, link_stderr, link_err := exec(
		os.Process_Desc{command = c_host_link_command(clang, "tests/obj/attach_host.c", obj, exe, include_flags)},
		context.allocator,
	)
	if !testing.expectf(t, link_err == nil && link_state.exit_code == 0, "the attach host link failed:\n%s", string(link_stderr)) {
		return
	}
	run_state, _, run_stderr, run_err := exec(os.Process_Desc{command = []string{launch_path(exe)}}, context.allocator)
	testing.expectf(t, run_err == nil, "cannot run %s", exe)
	testing.expectf(
		t, run_state.exit_code == 0,
		"a foreign thread did not attach or detach as it should: check %d (see `attach_host.c`)\n%s",
		run_state.exit_code, string(run_stderr),
	)
}

// standard-library "`core:process`": `output` that fails to collect stdout
// returns the error, rather than joining a stderr reader that the child,
// blocked writing stdout, never lets finish. One that fails to collect stderr
// ends a child still holding stdout open, rather than reading stdout to an end
// that never comes. Either way the child it ended is waited for. The program
// exits 0 when it gets `Out_Of_Memory` from its failing allocator both times,
// promptly, with no child left to reap; a hang is killed and fails.
@(test)
output_returns_a_failed_collection :: proc(t: ^testing.T) {
	clang, include_flags, found := host_toolchain()
	if !found {
		skipped_capability(t, "no clang or MSVC toolset, so the failing allocator is never built")
		return
	}
	os.make_directory(TMP)
	// The path `process_output_fault.loke` imports.
	obj := fmt.tprintf("%s/process-output-fault.obj", TMP)
	command := make([dynamic]string, context.temp_allocator)
	append(&command, clang, "-c", "tests/obj/process_output_fault.c", "-I", "runtime", "-o", obj)
	append(&command, ..include_flags)
	cc_state, _, cc_stderr, cc_err := exec(os.Process_Desc{command = command[:]}, context.allocator)
	if !testing.expectf(t, cc_err == nil && cc_state.exit_code == 0, "cannot compile the allocator:\n%s", string(cc_stderr)) {
		return
	}
	exe := fmt.tprintf("%s/process-output-fault.exe", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/obj/process_output_fault.loke", "-o", exe}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "cannot build the program:\n%s", string(stderr)) {
		return
	}
	run_state, _, _, wait_err := exec(
		os.Process_Desc{command = []string{launch_path(exe)}}, context.allocator, 60 * time.Second,
	)
	testing.expectf(t, wait_err != os.General_Error.Timeout, "`output` hung after its stdout collection failed")
	testing.expectf(t, wait_err == nil || wait_err == os.General_Error.Timeout, "cannot run %s: %v", exe, wait_err)
	testing.expectf(t, wait_err != nil || run_state.exit_code == 0, "`output` returned the wrong outcome (exit %d)", run_state.exit_code)
}

// compiler-guide.md "C runtime": an object compiled for the dynamic C runtime
// draws L0755 at its import, and the build still succeeds; one compiled for
// the static runtime the executable links draws nothing. clang and link.exe
// both link the mismatch silently, so without the warning a program would
// carry two runtimes and need the Visual C++ redistributable.
@(test)
a_foreign_object_for_the_dynamic_crt_is_warned_about :: proc(t: ^testing.T) {
	if !targets_windows(t, "the MSVC C runtime") {
		return
	}
	clang, include_flags, found := host_toolchain()
	if !found {
		skipped_capability(t, "no clang or MSVC toolset, so no foreign object is compiled")
		return
	}
	os.make_directory(TMP)
	// The path `crt_mismatch.loke` imports.
	obj := fmt.tprintf("%s/crt-mismatch.obj", TMP)
	for dynamic_crt in ([]bool{true, false}) {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, clang, "-c", "tests/obj/crt_mismatch.c", "-o", obj)
		if dynamic_crt {
			append(&command, "-fms-runtime-lib=dll")
		}
		append(&command, ..include_flags)
		cc_state, _, cc_stderr, cc_err := exec(os.Process_Desc{command = command[:]}, context.allocator)
		if !testing.expectf(t, cc_err == nil && cc_state.exit_code == 0, "cannot compile the object:\n%s", string(cc_stderr)) {
			return
		}
		exe := fmt.tprintf("%s/crt-mismatch.exe", TMP)
		state, _, stderr, err := exec(
			os.Process_Desc{command = []string{compiler_path(), "tests/obj/crt_mismatch.loke", "-o", exe}},
			context.allocator,
		)
		if !testing.expectf(t, err == nil, "cannot run %s", compiler_path()) {
			return
		}
		report := string(stderr)
		testing.expectf(t, state.exit_code == 0, "the build failed (dynamic_crt=%v):\n%s", dynamic_crt, report)
		if dynamic_crt {
			testing.expectf(
				t,
				strings.contains(report, "L0755") && strings.contains(report, "crt-mismatch.obj") &&
				strings.contains(report, "`/MD`"),
				"expected L0755 naming the object and `/MD`, got:\n%s",
				report,
			)
		} else {
			testing.expectf(t, !strings.contains(report, "L0755"), "a static-runtime object drew L0755:\n%s", report)
		}
	}
}

// design.md "Build modes" and "Build-selected providers": an
// object build that selects a provider exports `loke_rt_v1_program_init`, and
// its host calls that once after attaching. Nothing calls it automatically, so
// the whole contract is what the host does with it — including the second call,
// which must do nothing.
@(private)
selected_object_build_links_into_a_c_host :: proc(t: ^testing.T, clang: string, include_flags: []string) {
	obj := fmt.tprintf("%s/hostlib.obj", TMP)
	state, _, stderr, err := exec(
		os.Process_Desc {
			command = []string {
				compiler_path(), "tests/obj/providerlib", "-build-mode=obj",
				"-o", obj,
			},
		},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "cannot run %s", compiler_path()) {
		return
	}
	if !testing.expectf(t, state.exit_code == 0, "the selected object build failed:\n%s", string(stderr)) {
		return
	}

	nm := join_path({path_dir(clang), "llvm-nm" + HOST_EXE}, context.temp_allocator)
	if os.is_file(nm) {
		nm_state, symbols, _, nm_err := exec(
			os.Process_Desc{command = []string{nm, obj}},
			context.allocator,
		)
		if testing.expectf(t, nm_err == nil && nm_state.exit_code == 0, "cannot list %s", obj) {
			text := string(symbols)
			testing.expectf(
				t,
				strings.contains(text, " T loke_rt_v1_program_init"),
				"a selected object build exported no initializer:\n%s",
				text,
			)
			testing.expectf(t, !strings.contains(text, " T wmain"), "the object defines `wmain`:\n%s", text)
		}
	}

	exe := fmt.tprintf("%s/provider-host.exe", TMP)
	link_state, _, link_stderr, link_err := exec(
		os.Process_Desc{command = c_host_link_command(clang, "tests/obj/provider_host.c", obj, exe, include_flags)},
		context.allocator,
	)
	if !testing.expectf(t, link_err == nil, "cannot run %s", clang) {
		return
	}
	if !testing.expectf(t, link_state.exit_code == 0, "the selected host link failed:\n%s", string(link_stderr)) {
		return
	}
	run_state, _, _, run_err := exec(os.Process_Desc{command = []string{launch_path(exe)}}, context.allocator)
	testing.expectf(t, run_err == nil, "cannot run %s", exe)
	testing.expectf(
		t, run_state.exit_code == 0,
		"the selected C host reported failure %d (see `hostlib_report`)", run_state.exit_code,
	)
}

// Every toolchain test in this file skips on `-print-toolchain` saying
// `ready=no`, so that answer has to be the same one a build gives: a
// `ready=yes` that cannot link fails all of them at once, and a `ready=no`
// that could link stops running them without saying so. Tying the two
// together is what keeps readiness from being computed a way that only looks
// right — counting the flags it happened to print, say.
@(test)
the_reported_toolchain_agrees_with_a_real_build :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	state, stdout, _, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "-print-toolchain"}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "cannot run %s", compiler_path()) {
		return
	}
	if !testing.expectf(t, state.exit_code == 0, "-print-toolchain failed") {
		return
	}
	report := string(stdout)
	// The two lines the harness reads by name, plus the one it counts on being
	// absent or present rather than parsed.
	testing.expectf(t, strings.contains(report, "clang="), "no clang line:\n%s", report)
	testing.expectf(
		t,
		strings.contains(report, "ready=yes") || strings.contains(report, "ready=no"),
		"no ready line:\n%s",
		report,
	)
	ready := strings.contains(report, "ready=yes")

	build, _, build_stderr, build_err := exec(
		os.Process_Desc {
			command = []string {
				compiler_path(), "examples/hello.loke",
				"-o", fmt.tprintf("%s/toolchain-report.exe", TMP),
			},
		},
		context.allocator,
	)
	if !testing.expectf(t, build_err == nil, "cannot run %s", compiler_path()) {
		return
	}
	testing.expectf(
		t,
		ready == (build.exit_code == 0),
		"-print-toolchain reported ready=%v and a build exited %d:\n%s\n%s",
		ready,
		build.exit_code,
		report,
		string(build_stderr),
	)
}

// compiler-guide.md "Building an object for a C host": the reported flags alone
// compile and link a C host that includes `windows.h` and uses an `_mm_*`
// intrinsic. Passed as `-isystem`, MSVC's `immintrin.h` came ahead of clang's
// and the intrinsic was left undefined at link; without the SDK's `um` and
// `shared` directories `windows.h` was not found. With INCLUDE and LIB
// removed, a developer prompt reports flags too, and they alone are tried.
@(test)
the_reported_flags_compile_a_windows_c_host :: proc(t: ^testing.T) {
	if !targets_windows(t, "the Windows SDK") {
		return
	}
	inherited, _ := os.environ(context.temp_allocator)
	plain := make([dynamic]string, context.temp_allocator)
	for entry in inherited {
		upper := strings.to_upper(entry, context.temp_allocator)
		if !strings.has_prefix(upper, "INCLUDE=") && !strings.has_prefix(upper, "LIB=") {
			append(&plain, entry)
		}
	}
	clang, flags, found := host_toolchain(plain[:])
	if !found {
		skipped_capability(t, "no clang or MSVC toolset, so no C host is compiled")
		return
	}
	os.make_directory(TMP)
	exe := fmt.tprintf("%s/sdk-host.exe", TMP)
	command := make([dynamic]string, context.temp_allocator)
	append(&command, clang, "tests/obj/sdk_host.c", "-o", exe)
	append(&command, ..flags)
	state, _, stderr, err := exec(os.Process_Desc{command = command[:], env = plain[:]}, context.allocator)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "the reported flags do not build a Windows C host:\n%s", string(stderr)) {
		return
	}
	run_state, _, _, run_err := exec(os.Process_Desc{command = []string{launch_path(exe)}}, context.allocator)
	testing.expectf(t, run_err == nil, "cannot run %s", exe)
	testing.expectf(t, run_state.exit_code == 0, "the SDK host reported failure %d (see `sdk_host.c`)", run_state.exit_code)
}

// clang plus the flags naming the MSVC toolset and Windows SDK its Windows
// target needs outside a developer prompt, asked of the compiler, under `env`
// when one is given, instead of worked out again here:
// `-print-toolchain` reports the discovery `link` performs in
// `src/emit_llvm_toolchain.odin`, so one set of rules decides what a build and
// this test both link against. The copy that used to live here drifted looser
// than them — globbing one install root where the compiler globs two, and
// gating the `-L` on `INCLUDE` — which skipped this test, and in one
// half-configured environment failed it, where a real build worked.
//
// `ready` is the compiler's own answer to whether a link could run at all on
// this machine. The test skips rather than fails when it says no.
@(private)
host_toolchain :: proc(env: []string = nil) -> (clang: string, flags: []string, ok: bool) {
	clang, flags, ok, _ = toolchain_report(env)
	if !ok {
		return "", nil, false
	}
	return
}

// clang as `-print-toolchain` names it, once it is seen to run. Assembling IR
// needs nothing more: `ready` also asks for the Windows SDK and MSVC, which
// only a link uses, and clang on any host reads IR for a Windows target.
@(private)
host_clang :: proc() -> (clang: string, ok: bool) {
	clang, _, _, _ = toolchain_report()
	if clang == "" {
		return "", false
	}
	state, _, _, err := exec(os.Process_Desc{command = []string{clang, "--version"}}, context.allocator)
	return clang, err == nil && state.exit_code == 0
}

// The `-print-toolchain` report: its clang, its `flag=` lines in the order
// printed (the harness never has to know which of them pair up), `ready`, and
// its `link=` lines, which only a link takes.
@(private)
toolchain_report :: proc(env: []string = nil) -> (clang: string, flags: []string, ready: bool, links: []string) {
	state, stdout, _, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "-print-toolchain"}, env = env},
		context.allocator,
	)
	if err != nil || state.exit_code != 0 {
		return
	}
	out := make([dynamic]string, context.temp_allocator)
	link := make([dynamic]string, context.temp_allocator)
	for line in strings.split_lines(string(stdout), context.temp_allocator) {
		key, _, value := strings.partition(strings.trim_space(line), "=")
		switch key {
		case "clang":
			clang = strings.clone(value, context.temp_allocator)
		case "flag":
			append(&out, strings.clone(value, context.temp_allocator))
		case "link":
			append(&link, strings.clone(value, context.temp_allocator))
		case "ready":
			ready = value == "yes"
		}
	}
	return clang, out[:], ready, link[:]
}

// A manifest found by walking up must have the identity a dependency's path to
// it gives it, or a dependency that requires it back reads it a second time.
@(test)
project_found_above_is_read_once :: proc(t: ^testing.T) {
	jobs := []Exec{{command = {compiler_path(), "tests/project_walk/app", "-emit-ll"}}}
	exec_all(jobs)
	output := fmt.tprintf("%s%s", jobs[0].stdout, jobs[0].stderr)
	testing.expectf(t, strings.count(output, "L0398") == 1, "the manifest's L0398 should print once:\n%s", output)
}

@(test)
package_diagnostics_reported :: proc(t: ^testing.T) {
	check_diagnostics(t, case_directories(t, "tests/pkg_err"), "-emit-ll", "")
}

@(test)
diagnostics_reported :: proc(t: ^testing.T) {
	cases, _ := filepath.glob("tests/err/*.loke")
	check_diagnostics(t, cases, "-emit-ll", "")
}

@(test)
generic_errors_keep_unique_instantiation_contexts :: proc(t: ^testing.T) {
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/err/generic_field_diagnostics.loke", "-emit-ll"}},
		context.allocator,
	)
	if !testing.expectf(t, err == nil && state.exit_code == 1, "generic field errors were not reported") { return }
	instances := []string{
		"Sized([2]int{1, 9})", "Sized([2]int{3, 7})",
		"Sized([2]int{2, 8})", "Sized([2]int{4, 6})", "Outer(1)", "Outer(2)",
	}
	for instance in instances {
		note := fmt.tprintf("while instantiating `%s`", instance)
		testing.expectf(t, strings.count(string(stderr), note) == 2,
			"each field error should name %s once:\n%s", instance, string(stderr))
	}
}

// comments.md "Which static expansions failed": the inner elements of an error come before
// the outer element they were expanded for, so its notes say which pairs failed.
@(test)
static_expansion_notes_keep_their_pairs :: proc(t: ^testing.T) {
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), "tests/err/static_foreach_element_notes.loke", "-doc"}},
		context.allocator,
	)
	if !testing.expect(t, err == nil && state.exit_code == 1, "the static expansion errors were not reported") { return }
	// The loop and the element of each note.
	expect_notes :: proc(t: ^testing.T, stderr, at: string, pairs: []string) {
		_, _, found := strings.partition(stderr, at)
		found, _, _ = strings.partition(found, "\n\n")
		notes := make([dynamic]string, context.temp_allocator)
		for line in strings.split_lines_iterator(&found) {
			if note := strings.index(line, "static_foreach_element_notes.loke:"); note >= 0 {
				append(&notes, line[note + len("static_foreach_element_notes.loke:"):])
			}
		}
		if !testing.expectf(t, len(notes) == len(pairs), "%s: expected %d notes, got %v", at, len(pairs), notes[:]) { return }
		for pair, index in pairs {
			loop, _, element := strings.partition(pair, " ")
			testing.expectf(t, strings.has_prefix(notes[index], loop) && strings.contains(notes[index], fmt.tprintf("expansion %s,", element)),
				"%s: note %d is `%s`, not `%s`", at, index, notes[index], pair)
		}
	}
	expect_notes(t, string(stderr), ":35:33\n", {"34 0", "33 0", "34 1", "33 1"})
	expect_notes(t, string(stderr), ":36:17\n", {"34 0", "34 1", "33 0", "34 0", "34 1", "33 1"})
}

// Syntax errors are reported by the parser, so these run in `-dump-ast` mode:
// the dump is printed before the diagnostics are, which is what lets the test
// assert the file's trailing sentinel survived recovery.
@(test)
syntax_errors_recover :: proc(t: ^testing.T) {
	cases, _ := filepath.glob("tests/syntax_err/*.loke")
	check_diagnostics(t, cases, "-dump-ast", `(const names=["sentinel"]`)
}

@(private)
check_diagnostics :: proc(t: ^testing.T, all_cases: []string, mode: string, sentinel: string) {
	testing.expect(t, len(all_cases) > 0, "no diagnostic cases found")
	kept := make([dynamic]string, 0, len(all_cases), context.temp_allocator)
	for path in all_cases {
		if runs_on_target(path) {
			append(&kept, path)
		}
	}
	cases := kept[:]
	jobs := make([]Exec, len(cases), context.temp_allocator)
	for path, i in cases {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, compiler_path(), path, mode)
		append(&command, ..extra_flags(path))
		jobs[i].command = command[:]
	}
	exec_all(jobs)
	for path, i in cases {
		check_one_diagnostic_case(t, path, expected_path(path), sentinel, jobs[i])
	}
}

// Every immediate subdirectory of `root`, in the deterministic order the glob
// returns. Sibling `.expected` and `.flags` files are not cases.
@(private)
case_directories :: proc(t: ^testing.T, root: string) -> []string {
	entries, _ := filepath.glob(fmt.tprintf("%s/*", root))
	cases := make([dynamic]string, context.temp_allocator)
	for entry in entries {
		if os.is_dir(entry) {
			append(&cases, entry)
		}
	}
	testing.expectf(t, len(cases) > 0, "no cases found under %s", root)
	return cases[:]
}

// One process the harness waits on; `exec_all` fills in the rest.
@(private)
Exec :: struct {
	command:  []string,
	// Nil inherits this process's environment.
	env:      []string,
	// Zero is `DEADLINE`.
	deadline: time.Duration,
	state:   os.Process_State,
	stdout:  []byte,
	stderr:  []byte,
	err:     os.Error,
}

// Runs every command, a core's worth at a time, and returns once all have
// exited; a job with no command is left alone. The corpora spend their time waiting on processes — a compile, and
// the first launch of each new executable — so running them one by one is what
// made the suite slow. Only the processes go to the pool: `testing.expect` logs
// through the test's own thread, so the caller judges the results afterwards.
// Nor is the test's allocator safe to share, so the pool and every result use
// the heap.
@(private)
exec_all :: proc(jobs: []Exec) {
	context.allocator = runtime.heap_allocator()
	pool: thread.Pool
	thread.pool_init(&pool, context.allocator, os.get_processor_core_count())
	defer thread.pool_destroy(&pool)
	for &job in jobs {
		if job.command == nil {
			continue
		}
		thread.pool_add_task(&pool, context.allocator, proc(task: thread.Task) {
			job := (^Exec)(task.data)
			job.state, job.stdout, job.stderr, job.err = exec(
				os.Process_Desc{command = job.command, env = job.env},
				runtime.heap_allocator(),
				job.deadline if job.deadline != 0 else DEADLINE,
			)
		}, &job)
	}
	thread.pool_start(&pool)
	thread.pool_finish(&pool)
}

// The programs that write under `TEMP` create what they use under a name only that
// run holds. Each runs twice at once in a private `TEMP` whose first name is already
// taken: both must give their usual output, the file already there must survive,
// and nothing else may be left behind.
@(test)
scratch_paths_leave_existing_data_alone :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	Scratch_Case :: struct {
		source, expected, taken: string,
		is_directory:            bool,
	}
	all_cases := []Scratch_Case {
		{"tests/run/lib_fs.loke","tests/run/lib_fs.expected", "loke_fs_case-0", true},
		{"tests/run/lib_fs_create_normalization.loke", "tests/run/lib_fs_create_normalization.expected", "loke_fs_create_normalization-0", true},
		{"tests/run/lib_fs_link_normalization.loke", "tests/run/lib_fs_link_normalization.expected", "loke_fs_link_normalization-0", true},
		{"tests/run/lib_fs_posix.loke", "tests/run/lib_fs_posix.expected", "loke_fs_posix-0", true},
		{"tests/run/lib_fs_lock.loke", "tests/run/lib_fs_lock.expected", "loke_fs_lock-0", true},
		{"tests/run/lib_fs_positional.loke", "tests/run/lib_fs_positional.expected", "loke_fs_positional-0", true},
		{"tests/run/lib_fs_set_size.loke", "tests/run/lib_fs_set_size.expected", "loke_fs_set_size-0", true},
		{"tests/run/lib_fs_unlock_failure.loke", "tests/run/lib_fs_unlock_failure.expected", "loke_fs_unlock_failure-0", true},
		{"tests/run/lib_json.loke", "tests/run/lib_json.expected", "loke_json_case-0.json", false},
		{"tests/run/lib_binary_writer.loke", "tests/run/lib_binary_writer.expected", "loke_lib_binary_writer-0.tmp", false},
		{"examples/binary_records.loke", "tests/examples/binary_records.expected", "loke_binary_records-0.tmp", false},
	}
	selected := make([dynamic]Scratch_Case, context.temp_allocator)
	for c in all_cases {
		if runs_on_target(c.source) {
			append(&selected, c)
		}
	}
	cases := selected[:]
	inherited, environ_err := os.environ(context.allocator)
	if !testing.expect(t, environ_err == nil, "cannot read this process's environment") {
		return
	}
	base := absolute(fmt.tprintf("%s/scratch-paths", TMP))
	remove_tree(base)
	os.make_directory(base)

	compiles := make([]Exec, len(cases), context.temp_allocator)
	runs := make([]Exec, 2 * len(cases), context.temp_allocator)
	sentinels := make([]string, len(cases), context.temp_allocator)
	temps := make([]string, len(cases), context.temp_allocator)
	for c, i in cases {
		exe := fmt.tprintf("%s/scratch-%d.exe", TMP, i)
		command := make([dynamic]string, context.temp_allocator)
		append(&command, compiler_path(), c.source, "-o", exe)
		append(&command, ..env_flags())
		append(&command, ..extra_flags(c.source))
		compiles[i].command = command[:]

		temps[i] = fmt.tprintf("%s/%d", base, i)
		os.make_directory(temps[i])
		sentinels[i] = fmt.tprintf("%s/%s", temps[i], c.taken)
		if c.is_directory {
			os.make_directory(sentinels[i])
			sentinels[i] = fmt.tprintf("%s/precious.txt", sentinels[i])
		}
		_ = os.write_entire_file(sentinels[i], "precious")

		env := make([dynamic]string, context.temp_allocator)
		for entry in inherited {
			if !strings.has_prefix(strings.to_upper(entry, context.temp_allocator), "TEMP=") {
				append(&env, entry)
			}
		}
		append(&env, fmt.tprintf("TEMP=%s", temps[i]))
		launch := make([]string, 1, context.temp_allocator)
		launch[0] = launch_path(exe)
		runs[2 * i] = Exec{command = launch, env = env[:]}
		runs[2 * i + 1] = Exec{command = launch, env = env[:]}
	}
	exec_all(compiles)
	for c, i in cases {
		if !testing.expectf(t, compiles[i].err == nil && compiles[i].state.exit_code == 0, "%s: compile failed\n%s", c.source, string(compiles[i].stderr)) {
			runs[2 * i].command = nil
			runs[2 * i + 1].command = nil
		}
	}
	exec_all(runs)

	for c, i in cases {
		if runs[2 * i].command == nil {
			continue
		}
		expected, expected_err := os.read_entire_file(c.expected, context.temp_allocator)
		testing.expectf(t, expected_err == nil, "%s: missing %s", c.source, c.expected)
		for run in runs[2 * i:][:2] {
			testing.expectf(t, run.err == nil && run.state.exit_code == 0, "%s: exited with %d\n%s", c.source, run.state.exit_code, string(run.stderr))
			testing.expectf(t, normalise(string(run.stdout)) == normalise(string(expected)), "%s: expected %q, got %q\n%s", c.source, normalise(string(expected)), normalise(string(run.stdout)), string(run.stderr))
		}
		kept, kept_err := os.read_entire_file(sentinels[i], context.temp_allocator)
		testing.expectf(t, kept_err == nil && string(kept) == "precious", "%s: did not leave %s alone", c.source, c.taken)
		left, _ := filepath.glob(fmt.tprintf("%s/*", temps[i]), context.temp_allocator)
		testing.expectf(t, len(left) == 1, "%s: left behind %v", c.source, left)
	}
}

// One compiled-and-run case, a single file or a package directory. A program is
// expected to exit 0 and must pin its stdout; a trap is expected to fail and
// must pin its panic report, which an exit code alone cannot prove. A panic
// report names no location, so a trap's stdout, empty unless a sibling
// `.expected` says otherwise, shows how far the program ran.
@(private)
Program_Case :: struct {
	path, expected_file, exe: string,
}

// Compile every case, run what compiled, and compare what it printed. stderr is
// compared when the case has a sibling `.expected-err`: a program needs one only
// for a `core:log` record on the standard sink, the logger every unselected
// build gets, which comparing stdout alone never sees. A sibling
// `.expected-compile` pins the compiler's own output the same way, so an empty
// one asserts a build without warnings, which the exit code alone cannot.
@(private)
run_programs :: proc(t: ^testing.T, all_cases: []Program_Case, trap := false) {
	cases := cases_on_target(all_cases)
	compiles := make([]Exec, len(cases), context.temp_allocator)
	for c, i in cases {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, compiler_path(), c.path, "-o", c.exe)
		append(&command, ..env_flags())
		append(&command, ..extra_flags(c.path))
		compiles[i].command = command[:]
	}
	exec_all(compiles)
	for c, i in cases {
		job := compiles[i]
		diagnostics, diagnostics_err := read_expected(fmt.tprintf("%s-compile", c.expected_file), context.temp_allocator)
		if diagnostics_err == nil && job.err == nil && job.state.exit_code == 0 {
			testing.expectf(
				t,
				normalise(string(job.stderr)) == normalise(string(diagnostics)),
				"%s: expected compiler output %q, got %q",
				c.path,
				normalise(string(diagnostics)),
				normalise(string(job.stderr)),
			)
		}
	}
	run_built_programs(t, cases, compiles, trap)
}

@(private)
cases_on_target :: proc(cases: []Program_Case) -> []Program_Case {
	kept := make([dynamic]Program_Case, 0, len(cases), context.temp_allocator)
	for c in cases {
		if runs_on_target(c.path) {
			append(&kept, c)
		}
	}
	return kept[:]
}

// Run every case whose build, `builds[i]`, succeeded, and compare what it
// printed. `envs`, unless nil, holds each case's environment.
@(private)
run_built_programs :: proc(t: ^testing.T, cases: []Program_Case, builds: []Exec, trap: bool, envs: [][]string = nil) {
	runs := make([]Exec, len(cases), context.temp_allocator)
	for c, i in cases {
		build := builds[i]
		if !testing.expectf(t, build.err == nil, "%s: cannot run %s", c.path, build.command[0]) {
			continue
		}
		// Microsoft's linker reports on standard output.
		if !testing.expectf(t, build.state.exit_code == 0, "%s: compile failed\n%s%s", c.path, string(build.stdout), string(build.stderr)) {
			continue
		}
		runs[i].command = make([]string, 1, context.temp_allocator)
		runs[i].command[0] = launch_path(c.exe)
		if envs != nil {
			runs[i].env = envs[i]
		}
	}
	exec_all(runs)

	for c, i in cases {
		run := runs[i]
		if run.command == nil {
			continue
		}
		testing.expectf(t, run.err == nil, "%s: cannot run the produced exe: %v", c.path, run.err)
		if trap {
			testing.expectf(t, run.state.exit_code != 0, "%s: expected a runtime failure", c.path)
		} else {
			testing.expectf(t, run.state.exit_code == 0, "%s: exited with %d\n%s", c.path, run.state.exit_code, string(run.stderr))
		}

		expected, expected_err := read_expected(c.expected_file, context.temp_allocator)
		testing.expectf(t, expected_err == nil || trap, "%s: missing .expected file", c.path)
		if expected_err == nil || trap {
			testing.expectf(
				t,
				normalise(string(run.stdout)) == normalise(string(expected)),
				"%s: expected %q, got %q\n%s",
				c.path,
				normalise(string(expected)),
				normalise(string(run.stdout)),
				string(run.stderr),
			)
		}

		errors, errors_err := read_expected(fmt.tprintf("%s-err", c.expected_file), context.temp_allocator)
		testing.expectf(t, errors_err == nil || !trap, "%s: missing .expected-err naming the panic", c.path)
		if errors_err == nil {
			testing.expectf(
				t,
				normalise(string(run.stderr)) == normalise(string(errors)),
				"%s: expected stderr %q, got %q",
				c.path,
				normalise(string(errors)),
				normalise(string(run.stderr)),
			)
		}
	}
}

// One compiled case: assert the exact diagnostic count plus every listed code,
// message substring, and `@line:column` span.
@(private)
check_one_diagnostic_case :: proc(t: ^testing.T, path, expected_file, sentinel: string, job: Exec) {
	expected, expected_err := read_expected(expected_file, context.temp_allocator)
	if !testing.expectf(t, expected_err == nil, "%s: missing .expected file", path) {
		return
	}
	state, stdout, stderr, err := job.state, job.stdout, job.stderr, job.err
	if !testing.expectf(t, err == nil, "%s: cannot run %s", path, compiler_path()) {
		return
	}
	testing.expectf(t, state.exit_code == 1, "%s: expected exit 1, got %d", path, state.exit_code)
	if sentinel != "" {
		testing.expectf(
			t,
			strings.contains(string(stdout), sentinel),
			"%s: recovery did not reach the trailing sentinel",
			path,
		)
	}

	output := string(stderr)
	expected_errors := 0
	expected_warnings := 0
	for raw_line in strings.split_lines(normalise(string(expected))) {
		line := strings.trim_space(raw_line)
		if line == "" {
			continue
		}
		// A leading `!` asserts the opposite: the diagnostics must *not* say this.
		// The count assertion below cannot see a surplus note, so a rule about what
		// a diagnostic leaves out needs its own line.
		if strings.has_prefix(line, "!") {
			absent := line[1:]
			testing.expectf(
				t,
				!strings.contains(output, absent),
				"%s: diagnostics should not mention %q\n--- got ---\n%s",
				path,
				absent,
				output,
			)
			continue
		}
		if strings.has_prefix(line, "@") {
			if line == "@no-span" {
				testing.expectf(t, !strings.contains(output, " --> "), "%s: expected a location-free diagnostic\n%s", path, output)
			} else {
				location := line[1:]
				testing.expectf(
					t,
					strings.contains(output, strings.concatenate({":", location})),
					"%s: diagnostics do not contain span %s\n%s",
					path,
					location,
					output,
				)
			}
			continue
		}
		if strings.has_prefix(line, "L0") {
			expected_errors += 1
		}
		if strings.has_prefix(line, "warning[") {
			expected_warnings += 1
		}
		testing.expectf(
			t,
			strings.contains(output, line),
			"%s: diagnostics do not mention %q\n--- got ---\n%s",
			path,
			line,
			output,
		)
	}
	testing.expectf(
		t,
		strings.count(output, "error[L") == expected_errors,
		"%s: expected %d diagnostics, got %d\n%s",
		path,
		expected_errors,
		strings.count(output, "error[L"),
		output,
	)

	// Warnings are counted the same way, so a stray one is not invisible here —
	// but only the ones this case's own sources produced. An error anywhere is
	// this corpus's business; a warning raised inside the bundled `core`/`base`
	// is not, and no fixture could enumerate those: `-copy-cost=1` reports every
	// copy in every package the case compiles, the standard library included.
	warnings := own_diagnostics(output, path, "warning[")
	testing.expectf(
		t,
		warnings == expected_warnings,
		"%s: expected %d warnings from its own sources, got %d\n%s",
		path,
		expected_warnings,
		warnings,
		output,
	)
}

// Diagnostics of `kind` whose location line points inside `path` — a file for a
// single-file case, a directory for a package one. The location is written as
// the compiler resolved it, so an absolute Windows path has to match a relative
// case path: both are compared with `/` separators, and a directory case matches
// every member file under it.
@(private)
own_diagnostics :: proc(output, path, kind: string) -> (count: int) {
	slashed :: proc(s: string) -> string {
		return strings.replace_all(s, "\\", "/", context.temp_allocator) or_else s
	}
	case_path := slashed(path)
	pending := false
	for raw_line in strings.split_lines(output, context.temp_allocator) {
		line := strings.trim_space(raw_line)
		if strings.has_prefix(line, kind) {
			pending = true
			continue
		}
		if pending && strings.has_prefix(line, "--> ") {
			if strings.contains(slashed(line), case_path) {
				count += 1
			}
			pending = false
		}
	}
	return
}

// A case may sit beside a `.flags` file holding extra compiler options, one per
// line — which is how a `-define` override or a `-collection` root is tested
// without a second harness.
@(private)
extra_flags :: proc(path: string) -> []string {
	text, text_err := os.read_entire_file(fmt.tprintf("%s.flags", strings.trim_suffix(path, ".loke")), context.allocator)
	if text_err != nil {
		return nil
	}
	flags := make([dynamic]string, context.temp_allocator)
	for raw_line in strings.split_lines(normalise(string(text))) {
		if line := strings.trim_space(raw_line); line != "" {
			append(&flags, line)
		}
	}
	return flags[:]
}

@(private)
expected_path :: proc(path: string) -> string {
	return fmt.tprintf("%s.expected", strings.trim_suffix(path, ".loke"))
}

// An expectation file as `TARGET` reads it: its own sibling,
// `<case>.<target>.expected...`, where one exists, else the shared one.
@(private)
read_expected :: proc(path: string, allocator := context.allocator) -> ([]byte, os.Error) {
	if at := strings.last_index(path, ".expected"); at >= 0 {
		own := fmt.tprintf("%s.%s%s", path[:at], TARGET, path[at:])
		if os.exists(own) {
			return os.read_entire_file(own, allocator)
		}
	}
	return os.read_entire_file(path, allocator)
}

// Whether a case runs on `TARGET`: it does unless a `<case>.targets` file
// lists the targets it runs on and leaves this one out.
@(private)
runs_on_target :: proc(path: string) -> bool {
	text, err := os.read_entire_file(fmt.tprintf("%s.targets", strings.trim_suffix(path, ".loke")), context.temp_allocator)
	if err != nil {
		return true
	}
	for line in strings.split_lines(normalise(string(text)), context.temp_allocator) {
		if strings.trim_space(line) == TARGET {
			return true
		}
	}
	return false
}

// As the compiler's own `join_path` and `path_dir` in src/packages.odin.
@(private)
join_path :: proc(elems: []string, allocator := context.allocator) -> string {
	return filepath.join(elems, allocator) or_else ""
}

@(private)
path_dir :: proc(path: string, allocator := context.allocator) -> string {
	return filepath.clean(filepath.dir(path), allocator) or_else "."
}

@(private)
normalise :: proc(s: string) -> string {
	return strings.trim_space(strings.replace_all(s, "\r\n", "\n") or_else s)
}

// ------------------------------------------------------------- examples --

// The programs under `examples/` are what `examples/README.md` teaches from, so
// they are the one corpus a reader compiles by hand. They are built from their
// real sources rather than from copies, which is the only way the check and the
// documentation cannot drift apart.
@(private)
Example_Check :: enum {
	// Run with no arguments and compare stdout with `tests/examples/<name>.expected`.
	Output,
	// Compiled here; its behaviour is asserted by its own test below, because it
	// needs arguments, standard input, or a directory of its own.
	Driven,
	// Compiled here; the rest needs a real console and is checked by hand
	// (`examples/README.md`, "Checking keys by hand").
	Interactive,
}

// Every example must say how it is checked. A new one with no entry fails this
// test rather than quietly going unchecked.
@(test)
examples_compile_and_run :: proc(t: ^testing.T) {
	os.make_directory(TMP)

	Entry :: struct {
		name:  string,
		check: Example_Check,
	}
	checks := []Entry {
		{"aliasing",       .Output},
		{"arena_pipeline", .Output},
		{"binary_records", .Output},
		{"channels",       .Output},
		{"compile_time",   .Output},
		{"config_parser",  .Output},
		{"corpus_runner",  .Driven},
		{"dice",           .Driven},
		{"entities",       .Output},
		{"game_of_life",   .Output},
		{"greeting",       .Driven},
		{"hello",          .Output},
		{"interpreter",    .Output},
		{"keys",           .Interactive},
		{"lexer",          .Driven},
		{"lockstep",       .Output},
		{"mixer",          .Output},
		{"orders",         .Output},
		{"parallel",       .Output},
		{"parser",         .Driven},
		{"png_image",      .Driven},
		{"shapes",         .Output},
		{"streaming",      .Driven},
		{"timestamps",     .Driven},
		{"tokens",         .Output},
		{"tour",           .Output},
		{"word_frequency", .Output},
		{"zip_archive",    .Output},
	}

	files, _ := filepath.glob("examples/*.loke")
	programs, _ := filepath.glob("examples/*/main.loke")
	sources := make([dynamic]string, context.temp_allocator)
	append(&sources, ..files)
	for program in programs {
		append(&sources, filepath.dir(program))
	}
	testing.expectf(
		t,
		len(sources) == len(checks),
		"examples/ holds %d programs but %d are classified",
		len(sources),
		len(checks),
	)
	for source in sources {
		name := filepath.stem(source)
		classified := false
		for entry in checks {
			if entry.name == name {
				classified = true
				break
			}
		}
		testing.expectf(t, classified, "%s has no test classification", source)
	}

	for entry in checks {
		source := fmt.tprintf("examples/%s.loke", entry.name)
		if !os.exists(source) {
			source = fmt.tprintf("examples/%s", entry.name) // a program of several files
		}
		// Driven tests build the same sources concurrently, so keep this
		// test's executables and intermediate files under a distinct name.
		exe := fmt.tprintf("%s/example-aggregate-%s.exe", TMP, entry.name)
		if !compile_example(t, source, exe, nil) {
			continue
		}
		if entry.check != .Output {
			continue
		}
		expect_example_output(
			t, source, exe, nil, "",
			fmt.tprintf("tests/examples/%s.expected", entry.name),
		)
	}

	// The one example that takes a build value. The tables it computes during
	// compilation change size with it, so the default run alone would not show
	// that `-define` reached compile-time code at all.
	sieve := fmt.tprintf("%s/example-compile_time-sieve200.exe", TMP)
	if compile_example(t, "examples/compile_time.loke", sieve, []string{"-define:SIEVE_LIMIT=200"}) {
		expect_example_output(
			t, "examples/compile_time.loke (SIEVE_LIMIT=200)", sieve, nil, "",
			"tests/examples/compile_time.sieve200.expected",
		)
	}
}

// `dice` replays a seed exactly, so a seeded run is compared in full; an
// unseeded one is different every time and only has to report the seed it
// chose, which is what lets it be replayed.
@(test)
example_dice_replays_its_seed :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	exe := fmt.tprintf("%s/example-dice.exe", TMP)
	if !compile_example(t, "examples/dice.loke", exe, nil) {
		return
	}
	expect_example_output(t, "examples/dice.loke 2026", exe, []string{"2026"}, "", "tests/examples/dice.expected")

	state, stdout, stderr, err := exec(
		os.Process_Desc{command = []string{launch_path(exe)}},
		context.allocator,
	)
	if !testing.expect(t, err == nil, "dice: cannot run the unseeded example") {
		return
	}
	defer delete(stdout)
	defer delete(stderr)
	testing.expectf(t, state.exit_code == 0, "dice: unseeded run exited with %d", state.exit_code)
	testing.expectf(
		t, strings.has_prefix(string(stdout), "seed: "),
		"dice: an unseeded run must print its seed first, got %q", string(stdout),
	)
}

// `png_image` writes the file it is told to, so it is told one out of the way.
@(test)
example_png_image_reads_what_it_writes :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	exe := fmt.tprintf("%s/example-png_image.exe", TMP)
	if !compile_example(t, "examples/png_image.loke", exe, nil) {
		return
	}
	expect_example_output(
		t, "examples/png_image.loke", exe, []string{fmt.tprintf("%s/example-png_image.png", TMP)}, "",
		"tests/examples/png_image.expected",
	)
}

// `timestamps` reads the timestamps and durations it is given, which is
// compared in full; without arguments it reads the clock, which is different
// on every run, so that run only has to read its own stamp back.
@(test)
example_timestamps_reads_its_stamps :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	exe := fmt.tprintf("%s/example-timestamps.exe", TMP)
	if !compile_example(t, "examples/timestamps.loke", exe, nil) {
		return
	}
	expect_example_output(
		t, "examples/timestamps.loke", exe,
		[]string{"2026-10-15T14:34:56.789+02:00", "1h30m", "2026-12-24T18:00:00Z", "2016-12-31 23:59:60.5-01:00", "-153ms"},
		"", "tests/examples/timestamps.expected",
	)

	state, stdout, stderr, err := exec(
		os.Process_Desc{command = []string{launch_path(exe)}},
		context.allocator,
	)
	if !testing.expect(t, err == nil, "timestamps: cannot run the example without arguments") {
		return
	}
	defer delete(stdout)
	defer delete(stderr)
	testing.expectf(t, state.exit_code == 0, "timestamps: a run without arguments exited with %d", state.exit_code)
	testing.expectf(
		t, strings.has_prefix(string(stdout), "now: ") &&
			strings.contains(string(stdout), "read back: true") &&
			strings.contains(string(stdout), "slept at least 10ms: true"),
		"timestamps: a run without arguments must read its stamp back, got %q", string(stdout),
	)
}

// design.md "A first program" prints `examples/tour.loke` in full. A copy in
// another file is the thing examples/README.md says this suite exists to
// prevent, so the copy is checked rather than trusted.
@(test)
design_first_program_matches_tour_example :: proc(t: ^testing.T) {
	expect_documented_example(t, "docs/design.md", "examples/tour.loke")
}

// readme.md "A first program" is the same hello program the example suite runs.
@(test)
readme_first_program_matches_hello_example :: proc(t: ^testing.T) {
	expect_documented_example(t, "readme.md", "examples/hello.loke")
}

@(private)
expect_documented_example :: proc(t: ^testing.T, page, example: string) {
	spec, spec_err := os.read_entire_file(page, context.allocator)
	if !testing.expectf(t, spec_err == nil, "cannot read %s", page) {
		return
	}
	defer delete(spec)
	source, source_err := os.read_entire_file(example, context.allocator)
	if !testing.expectf(t, source_err == nil, "cannot read %s", example) {
		return
	}
	defer delete(source)

	text := normalise_newlines(string(spec))
	start := strings.index(text, "## A first program")
	if !testing.expectf(t, start >= 0, "%s has no \"A first program\" section", page) {
		return
	}
	rest := text[start:]
	open_fence := strings.index(rest, "```loke\n")
	if !testing.expectf(t, open_fence >= 0, "%s: \"A first program\" has no loke block", page) {
		return
	}
	rest = rest[open_fence + len("```loke\n"):]
	close_fence := strings.index(rest, "\n```")
	if !testing.expectf(t, close_fence >= 0, "%s: the loke block is not closed", page) {
		return
	}

	printed := normalise(rest[:close_fence])
	expected := normalise(string(source))
	testing.expectf(
		t,
		printed == expected,
		"%s \"A first program\" has drifted from %s; "+
		"update the fenced block to match the example."+
		"\n%s:\n%s\n%s:\n%s",
		page,
		example,
		page,
		printed,
		example,
		expected,
	)
}

// `greeting` reads a line from standard input and appends to a file in the
// working directory, so it needs both — and the point of the example is that the
// second run finds what the first one wrote, which only shows up across two runs
// in a directory nothing else touches.
@(test)
example_greeting_appends_to_its_file :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	dir := fmt.tprintf("%s/example-greeting", TMP)
	remove_tree(dir)
	os.make_directory(dir)

	// Built into the directory it runs in, so the redirect below needs no path.
	if !compile_example(t, "examples/greeting.loke", fmt.tprintf("%s/greeting.exe", dir), nil) {
		return
	}

	// The file does not exist on the first run, which the example treats as an
	// empty history rather than a failure.
	if !run_greeting(t, dir, "Ada\n") {
		return
	}
	expect_file_contents(t, fmt.tprintf("%s/greetings.txt", dir), "Hello, Ada!\n", "after the first run")

	if !run_greeting(t, dir, "Bo\n") {
		return
	}
	expect_file_contents(
		t, fmt.tprintf("%s/greetings.txt", dir),
		"Hello, Ada!\nHello, Bo!\n", "after the second run",
	)
}

@(private)
run_greeting :: proc(t: ^testing.T, dir, input: string) -> bool {
	if !testing.expect(
		t,
		os.write_entire_file(fmt.tprintf("%s/stdin.txt", dir), transmute([]u8)input) == nil,
		"cannot write the greeting input file",
	) {
		return false
	}
	stdin, stdin_err := os.open(fmt.tprintf("%s/stdin.txt", dir))
	if !testing.expectf(t, stdin_err == nil, "cannot open the greeting input file: %v", stdin_err) {
		return false
	}
	defer os.close(stdin)
	// A child's path is not read against its working directory.
	exe := absolute(fmt.tprintf("%s/greeting.exe", dir))
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{exe}, working_dir = dir, stdin = stdin},
		context.allocator,
	)
	if !testing.expect(t, err == nil, "cannot run the greeting example") {
		return false
	}
	if !testing.expectf(
		t, state.exit_code == 0,
		"greeting exited with %d\n%s", state.exit_code, string(stderr),
	) {
		return false
	}
	// A failure `main` returns also exits 1, checked above; the report says which.
	return testing.expectf(
		t, normalise(string(stderr)) == "",
		"greeting reported %q", normalise(string(stderr)),
	)
}

// `streaming` is about what happens at the edges: no argument, a file it can
// read, a file that is not there, and one past its own read limit. Each is a
// different path out of `run`, and three of them report through stderr.
@(test)
example_streaming_reads_its_input :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	dir := fmt.tprintf("%s/example-streaming", TMP)
	remove_tree(dir)
	os.make_directory(dir)

	exe := absolute(fmt.tprintf("%s/example-streaming.exe", TMP))
	if !compile_example(t, "examples/streaming.loke", exe, nil) {
		return
	}

	// Three lines, seventeen bytes: both numbers are checked, because the bounded
	// whole-file read and the fixed-buffer pass are separate walks over the same
	// file.
	if !testing.expect(
		t,
		os.write_entire_file(
			fmt.tprintf("%s/three.txt", dir),
			transmute([]u8)string("alpha\nbeta\ngamma\n"),
		) == nil,
		"cannot write the streaming input file",
	) {
		return
	}
	// One byte past `LIMIT`, which is what makes the bounded read fail rather
	// than merely being large.
	over_limit := make([]u8, 1024 * 1024 + 1, context.allocator)
	defer delete(over_limit)
	for index in 0 ..< len(over_limit) {
		over_limit[index] = 'x'
	}
	if !testing.expect(
		t,
		os.write_entire_file(fmt.tprintf("%s/big.txt", dir), over_limit) == nil,
		"cannot write the over-limit input file",
	) {
		return
	}

	expect_streaming(t, dir, exe, nil, 0, "", "usage: streaming <path>", "no argument")
	expect_streaming(t, dir, exe, []string{"three.txt"}, 0, "bytes: 17\nlines: 3", "", "a readable file")
	expect_streaming(t, dir, exe, []string{"nope.txt"}, 1, "", "Not_Found", "a missing file")
	expect_streaming(t, dir, exe, []string{"big.txt"}, 1, "", "Limit_Exceeded", "a file past the read limit")
}

// `corpus_runner` is a test harness in Loke, so it runs a corpus of its own:
// in tests/examples/corpus_runner/, a passing case, one built with its `.flags`,
// a package directory, and one whose output is wrong; under `-trap` one that
// must panic; and under each of `-diagnostics`, `-syntax`, and `-ir` one case
// that passes and one the runner must fail. A clang that rejects every module
// fails the `-ir` case whose shapes match: the runner itself stands in for one,
// since its usage error exits 2.
@(test)
example_corpus_runner_checks_a_corpus :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	scratch := absolute(fmt.tprintf("%s/example-corpus_runner", TMP))
	exe := absolute(fmt.tprintf("%s/example-corpus_runner-driven.exe", TMP))
	compiler := compiler_path()
	os.make_directory(scratch)
	if !compile_example(t, "examples/corpus_runner.loke", exe, nil) {
		return
	}
	Run :: struct {
		corpus, flag, stdout: string,
		exit_code:            int,
	}
	runs := []Run {
		{"run", "", "ok   flagged.loke\nok   joined\nok   pass.loke\nFAIL wrong.loke - stdout differs\n3 passed, 1 failed\n", 1},
		{"trap", "-trap", "ok   panics.loke\n1 passed, 0 failed\n", 0},
		{"diagnostics", "-diagnostics", "ok   reported.loke\nFAIL uncounted.loke - has 2 errors, not 1\n1 passed, 1 failed\n", 1},
		{"syntax", "-syntax", "ok   recovered.loke\nFAIL unfinished.loke - recovery did not reach the trailing sentinel\n1 passed, 1 failed\n", 1},
		{"ir", "-ir", "ok   shaped.loke\nFAIL unshaped.loke - IR does not contain call i64 @loke.p.add(* 3)\n1 passed, 1 failed\n", 1},
	}
	for run in runs {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, launch_path(exe), compiler, fmt.tprintf("tests/examples/corpus_runner/%s", run.corpus), scratch)
		if run.flag != "" {
			append(&command, run.flag)
		}
		state, stdout, stderr, err := exec(os.Process_Desc{command = command[:]}, context.allocator)
		if !testing.expectf(t, err == nil, "corpus_runner on %s: cannot run", run.corpus) {
			continue
		}
		testing.expectf(
			t, state.exit_code == run.exit_code,
			"corpus_runner on %s: exited with %d, expected %d\n%s", run.corpus, state.exit_code, run.exit_code, string(stderr),
		)
		testing.expectf(
			t, normalise(string(stdout)) == normalise(run.stdout),
			"corpus_runner on %s: expected %q, got %q", run.corpus, run.stdout, normalise(string(stdout)),
		)
	}

	if _, _, has_clang := host_toolchain(); !has_clang {
		skipped_capability(t, "no usable toolchain, so the runner never assembles IR")
		return
	}
	inherited, environ_err := os.environ(context.allocator)
	if !testing.expect(t, environ_err == nil, "cannot read this process's environment") {
		return
	}
	state, stdout, _, err := exec(
		os.Process_Desc {
			command = []string{launch_path(exe), compiler, "tests/examples/corpus_runner/ir", scratch, "-ir"},
			env = append_env(inherited, fmt.tprintf("LOKE_CLANG=%s", exe)),
		},
		context.allocator,
	)
	testing.expectf(
		t, err == nil && state.exit_code == 1 && strings.contains(string(stdout), "FAIL shaped.loke - LLVM rejects the IR: usage:"),
		"corpus_runner did not report the rejected IR:\n%s", string(stdout),
	)
}

// `lexer` is src/lexer.odin ported to Loke, so it must agree with
// `lokec -dump-tokens` on every token's kind and span, the exit status, and the
// diagnostic codes, over the lexical-error cases and every example. Given a
// directory it lexes everything beneath it, and the standard library has no
// lexical errors.
@(test)
example_lexer_agrees_with_lokec :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	exe := fmt.tprintf("%s/example-lexer-driven.exe", TMP)
	if !compile_example(t, "examples/lexer.loke", exe, nil) {
		return
	}
	files := make([dynamic]string, context.temp_allocator)
	patterns := []string{"tests/err/lex_*.loke", "tests/syntax_err/unterminated-literals.loke", "tests/syntax_err/lexical-spellings.loke", "examples/*.loke"}
	for pattern in patterns {
		found, _ := filepath.glob(pattern, context.temp_allocator)
		append(&files, ..found)
	}
	append(&files, "tests/err/byte_order_mark.loke", "tests/err/invalid_utf8.loke")
	// Every reserved keyword, which no example has to happen to use.
	keywords := reserved_keywords(t)
	if !testing.expect(t, len(keywords) > 0, "grammar.md \"Keywords\" lists no reserved keywords") {
		return
	}
	keyword_file := fmt.tprintf("%s/example-lexer-keywords.loke", TMP)
	keyword_text := strings.join(keywords, " ", context.temp_allocator)
	if !testing.expectf(t, os.write_entire_file(keyword_file, transmute([]u8)keyword_text) == nil, "cannot write %s", keyword_file) {
		return
	}
	append(&files, keyword_file)
	keyword_index := len(files) - 1
	// And every wrapping operator, which an example uses only when it needs one.
	wrapping_file := fmt.tprintf("%s/example-lexer-wrapping.loke", TMP)
	wrapping_text := "a +% b -% c *% d; a +%= b; a -%= b; a *%= b;"
	if !testing.expectf(t, os.write_entire_file(wrapping_file, transmute([]u8)wrapping_text) == nil, "cannot write %s", wrapping_file) {
		return
	}
	append(&files, wrapping_file)
	// Encoding failures happen before lexing; assert their offsets as well as
	// comparing codes, including a BOM whose remaining bytes are invalid.
	encoding_cases := []struct { name, input, stderr: string }{
		{"bom-invalid", "\xef\xbb\xbf\xff", "0 L0002\n"},
		{"late-invalid", "package main;\n\xff", "14 L0003\n"},
		{"unicode-prefix", "\xc3\xa9\xef\xbf\xbd\xf0\x9f\x98\x80\xff", "9 L0003\n"},
		{"continuation", "a\x80", "1 L0003\n"},
		{"overlong-two", "a\xc0\xaf", "1 L0003\n"},
		{"overlong-three", "a\xe0\x80\xaf", "1 L0003\n"},
		{"overlong-four", "a\xf0\x80\x80\xaf", "1 L0003\n"},
		{"surrogate", "a\xed\xa0\x80", "1 L0003\n"},
		{"out-of-range", "a\xf4\x90\x80\x80", "1 L0003\n"},
		{"truncated-two", "a\xc2", "1 L0003\n"},
		{"truncated-three", "a\xe2\x82", "1 L0003\n"},
		{"truncated-four", "a\xf0\x9f\x98", "1 L0003\n"},
		{"bad-continuation", "a\xc2b", "1 L0003\n"},
	}
	encoding_start := len(files)
	for c in encoding_cases {
		file := fmt.tprintf("%s/example-lexer-%s.loke", TMP, c.name)
		if !testing.expectf(t, os.write_entire_file(file, transmute([]u8)c.input) == nil, "cannot write %s", file) {
			return
		}
		append(&files, file)
	}
	jobs := make([]Exec, 2 * len(files) + 1, context.temp_allocator)
	// Allocated: a `[]string{...}` literal is stack storage this loop reuses.
	for file, i in files {
		jobs[2 * i].command = slice.clone([]string{compiler_path(), file, "-dump-tokens"}, context.temp_allocator)
		jobs[2 * i + 1].command = slice.clone([]string{launch_path(exe), file}, context.temp_allocator)
	}
	jobs[len(jobs) - 1].command = slice.clone([]string{launch_path(exe), "core"}, context.temp_allocator)
	exec_all(jobs)
	for file, i in files {
		want, got := jobs[2 * i], jobs[2 * i + 1]
		if !testing.expectf(t, want.err == nil && got.err == nil, "%s: cannot run", file) {
			continue
		}
		testing.expectf(t, string(want.stdout) == string(got.stdout), "%s: the tokens differ", file)
		testing.expectf(
			t, want.state.exit_code == got.state.exit_code,
			"%s: lokec exits %d, the lexer %d", file, want.state.exit_code, got.state.exit_code,
		)
		testing.expectf(
			t, diagnostic_codes(string(want.stderr)) == diagnostic_codes(string(got.stderr)),
			"%s: lokec reports %s, the lexer %s",
			file, diagnostic_codes(string(want.stderr)), diagnostic_codes(string(got.stderr)),
		)
	}
	for c, i in encoding_cases {
		got := jobs[2 * (encoding_start + i) + 1]
		testing.expectf(
			t, normalise(string(got.stderr)) == normalise(c.stderr),
			"%s: expected %q, got %q", c.name, c.stderr, string(got.stderr),
		)
	}
	library := jobs[len(jobs) - 1]
	testing.expectf(
		t, library.err == nil && library.state.exit_code == 0 && strings.has_suffix(normalise(string(library.stdout)), " 0 diagnostics"),
		"the lexer over core/: %s%s", string(library.stdout), string(library.stderr),
	)
	// Agreement alone would pass if both lexers missed the same keyword.
	keyword_tokens := string(jobs[2 * keyword_index].stdout)
	testing.expectf(t, !strings.contains(keyword_tokens, "Ident"), "lokec lexes a reserved keyword as an identifier:\n%s", keyword_tokens)

	// bench/workspace's lexer package is a copy of the example, which
	// `perf.ps1` runs only on its own source, so check its keyword table here.
	workspace_lexer, workspace_err := os.read_entire_file("bench/workspace/lexer/lexer.loke", context.temp_allocator)
	if !testing.expect(t, workspace_err == nil, "cannot read bench/workspace/lexer/lexer.loke") {
		return
	}
	for word in keywords {
		testing.expectf(
			t, strings.contains(string(workspace_lexer), fmt.tprintf("case \"%s\":", word)),
			"bench/workspace/lexer/lexer.loke does not lex the keyword %q", word,
		)
	}
}

// `parser` is src/parser.odin ported to Loke. It must accept the files `lokec`
// does and print the tree `lokec -dump-ast` prints, for the libraries, the
// examples, the programs of tests/run, and the syntax corpora. It stops at a file's
// first error, so of a refused file only the exit status is compared.
@(test)
example_parser_agrees_with_lokec :: proc(t: ^testing.T) {
	os.make_directory(TMP)
	exe := fmt.tprintf("%s/example-parser-driven.exe", TMP)
	if !compile_example(t, "examples/parser", exe, nil) {
		return
	}
	files := make([dynamic]string, context.temp_allocator)
	for dir in ([]string{"base", "core", "examples", "tests/run", "tests/syntax", "tests/syntax_err"}) {
		append_loke_files(dir, &files)
	}
	// Nested deeper than either parser goes, and less deep.
	for source in ([]struct { name, text: string }{
		{"parentheses", fmt.tprintf("x := %s1%s;", strings.repeat("(", 100, context.temp_allocator), strings.repeat(")", 100, context.temp_allocator))},
		{"unclosed", fmt.tprintf("x := %s", strings.repeat("(", 100_000, context.temp_allocator))},
		{"sum", fmt.tprintf("x := 1%s;", strings.repeat(" + 1", 100_000, context.temp_allocator))},
		{"blocks", fmt.tprintf("f :: proc() %s", strings.repeat("{", 100_000, context.temp_allocator))},
	}) {
		file := fmt.tprintf("%s/example-parser-%s.loke", TMP, source.name)
		text := fmt.tprintf("package main;\n%s\n", source.text)
		if !testing.expectf(t, os.write_entire_file(file, transmute([]u8)text) == nil, "cannot write %s", file) {
			return
		}
		append(&files, file)
	}
	jobs := make([]Exec, 2 * len(files), context.temp_allocator)
	for file, i in files {
		jobs[2 * i].command = slice.clone([]string{compiler_path(), file, "-dump-ast"}, context.temp_allocator)
		jobs[2 * i + 1].command = slice.clone([]string{launch_path(exe), file}, context.temp_allocator)
	}
	exec_all(jobs)
	for file, i in files {
		want, got := jobs[2 * i], jobs[2 * i + 1]
		if !testing.expectf(t, want.err == nil && got.err == nil, "%s: cannot run", file) {
			continue
		}
		if !testing.expectf(
			t, want.state.exit_code == got.state.exit_code,
			"%s: lokec exits %d, the parser %d: %s", file, want.state.exit_code, got.state.exit_code, string(got.stderr),
		) {
			continue
		}
		if want.state.exit_code == 0 {
			testing.expectf(t, normalise(string(want.stdout)) == normalise(string(got.stdout)), "%s: the trees differ", file)
		}
	}
}

// Every `.loke` file at or below `dir`.
@(private)
append_loke_files :: proc(dir: string, files: ^[dynamic]string) {
	entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for entry in entries {
		path := fmt.tprintf("%s/%s", dir, entry.name)
		if entry.type == .Directory {
			append_loke_files(path, files)
		} else if strings.has_suffix(entry.name, ".loke") {
			append(files, path)
		}
	}
}

// The words grammar.md "Keywords" reserves in every position.
@(private)
reserved_keywords :: proc(t: ^testing.T) -> []string {
	grammar, err := os.read_entire_file("docs/grammar.md", context.temp_allocator)
	if !testing.expect(t, err == nil, "cannot read grammar.md") {
		return nil
	}
	text := string(grammar)
	at := strings.index(text, "Reserved in every position:")
	if at < 0 {
		return nil
	}
	text = text[at:]
	// The fence's line may end in `\r\n` in a Windows checkout.
	opening := strings.index(text, "```")
	if opening < 0 {
		return nil
	}
	text = text[opening + 3:]
	closing := strings.index(text, "```")
	if closing < 0 {
		return nil
	}
	return strings.fields(text[:closing], context.temp_allocator)
}

// Each `L0nnn` code in `text`, in order, space-separated.
@(private)
diagnostic_codes :: proc(text: string) -> string {
	codes := strings.builder_make(context.temp_allocator)
	rest := text
	for {
		at := strings.index(rest, "L0")
		if at < 0 || at + 5 > len(rest) {
			break
		}
		strings.write_string(&codes, rest[at:at + 5])
		strings.write_byte(&codes, ' ')
		rest = rest[at + 5:]
	}
	return strings.to_string(codes)
}

// stdout is compared whole; stderr only has to carry the reason, so the exact
// wording of an `io.Error` stays the standard library's business.
@(private)
expect_streaming :: proc(
	t: ^testing.T,
	dir, exe: string,
	args: []string,
	exit_code: int,
	stdout_text, stderr_contains, what: string,
) {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, launch_path(exe))
	for arg in args {
		append(&command, arg)
	}
	state, stdout, stderr, err := exec(
		os.Process_Desc{command = command[:], working_dir = dir},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "streaming with %s: cannot run", what) {
		return
	}
	testing.expectf(
		t, state.exit_code == exit_code,
		"streaming with %s: exited with %d, expected %d", what, state.exit_code, exit_code,
	)
	testing.expectf(
		t, normalise(string(stdout)) == normalise(stdout_text),
		"streaming with %s: expected %q, got %q", what, stdout_text, normalise(string(stdout)),
	)
	if stderr_contains != "" {
		testing.expectf(
			t, strings.contains(normalise(string(stderr)), stderr_contains),
			"streaming with %s: %q does not report %q",
			what, normalise(string(stderr)), stderr_contains,
		)
	}
}

@(private)
compile_example :: proc(t: ^testing.T, source, exe: string, flags: []string) -> bool {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, compiler_path(), source, "-o", exe)
	for flag in env_flags() {
		append(&command, flag)
	}
	for flag in flags {
		append(&command, flag)
	}
	state, _, stderr, err := exec(
		os.Process_Desc{command = command[:]},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "%s: cannot run %s", source, compiler_path()) {
		return false
	}
	return testing.expectf(t, state.exit_code == 0, "%s: compile failed\n%s", source, string(stderr))
}

@(private)
expect_example_output :: proc(
	t: ^testing.T,
	label, exe: string,
	args: []string,
	working_dir, expected_file: string,
) {
	expected, expected_err := os.read_entire_file(expected_file, context.allocator)
	if !testing.expectf(t, expected_err == nil, "%s: missing %s", label, expected_file) {
		return
	}
	command := make([dynamic]string, context.temp_allocator)
	append(&command, launch_path(exe))
	for arg in args {
		append(&command, arg)
	}
	state, stdout, stderr, err := exec(
		os.Process_Desc{command = command[:], working_dir = working_dir},
		context.allocator,
	)
	if !testing.expectf(t, err == nil, "%s: cannot run %s", label, exe) {
		return
	}
	testing.expectf(
		t, state.exit_code == 0,
		"%s: exited with %d\n%s", label, state.exit_code, string(stderr),
	)
	testing.expectf(
		t,
		normalise(string(stdout)) == normalise(string(expected)),
		"%s: expected %q, got %q",
		label,
		normalise(string(expected)),
		normalise(string(stdout)),
	)
}

@(private)
expect_file_contents :: proc(t: ^testing.T, path, expected, what: string) {
	actual, actual_err := os.read_entire_file(path, context.allocator)
	if !testing.expectf(t, actual_err == nil, "%s: %s was not written", what, path) {
		return
	}
	testing.expectf(
		t,
		normalise(string(actual)) == normalise(expected),
		"%s: %s holds %q, expected %q",
		what, path, normalise(string(actual)), normalise(expected),
	)
}
