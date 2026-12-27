// The `-test` driver: runs a built test executable once per test, and tests each
// package of a tree (`src/tree.odin`).
package lokec

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"

import "subprocess"

// compiler-guide.md "Running tests": each test runs in a process of its own,
// `jobs` of them at once, so a panic ends only its test, and the runner reports
// every test by name, in the order of `c.tests` whichever ends first.
run_tests :: proc(c: ^Compiler, exe: string, jobs: int) -> (code, passed, failed: int) {
	if !runs_on_host(c.target) {
		fmt.eprintfln("error: cannot run `%s`: a %s program does not run on this host", exe, c.target.name)
		return 2, 0, 0
	}
	run := Test_Run{c = c, allocator = context.allocator}
	run.path = absolute_path(exe, context.temp_allocator) or_else exe
	run.results = make([]Test_Result, len(c.tests), context.temp_allocator)

	// The tests that share something with others go first, so that nothing waits
	// for the workers to end between them.
	together := make([dynamic]int, context.temp_allocator)
	for test, index in c.tests {
		if jobs > 1 && !test_runs_alone(symbol_of(c, test)) {
			append(&together, index)
		} else if !run.launch_failed {
			run_test(&run, index)
			report_finished_tests(&run)
		}
	}
	run.together = together[:]
	workers := make([]^thread.Thread, min(jobs, len(together)), context.temp_allocator)
	for &worker in workers {
		// A context of its own: this one's temporary allocator serves one thread.
		worker = thread.create_and_start_with_poly_data(&run, run_test_worker)
	}
	sync.mutex_lock(&run.lock)
	report_finished_tests(&run)
	for run.reported < len(run.results) && !run.launch_failed {
		sync.cond_wait(&run.finished, &run.lock)
		report_finished_tests(&run)
	}
	sync.mutex_unlock(&run.lock)
	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}

	if run.launch_failed {
		report_finished_tests(&run)
		for &result in run.results {
			release_output(&run, &result)
		}
		for result in run.results {
			if result.err != nil {
				fmt.eprintfln("error: cannot run `%s`: %v", exe, result.err)
				break
			}
		}
		return 2, run.passed, run.failed
	}
	if len(c.tests) == 0 {
		fmt.println("no tests")
	} else {
		fmt.printfln("%d passed, %d failed", run.passed, run.failed)
	}
	return run.failed > 0 ? 1 : 0, run.passed, run.failed
}

// One package's tests while they run. The workers share `next` and each result
// until it is `done`, under `lock`; the rest is the reporting thread's.
@(private = "file")
Test_Run :: struct {
	c:             ^Compiler,
	path:          string, // the executable
	allocator:     runtime.Allocator, // what the results' output is in
	results:       []Test_Result,     // one for each of `c.tests`
	together:      []int,             // the tests the workers run
	lock:          sync.Mutex,
	finished:      sync.Cond, // a result is `done`
	next:          int,       // of `together`
	reported:      int,       // of `results`
	passed:        int,
	failed:        int,
	launch_failed: bool, // so no further test starts
}

@(private = "file")
Test_Result :: struct {
	done:           bool,
	exit_code:      int,
	stdout, stderr: []byte, // a failed test's
	err:            os.Error,
}

@(private = "file")
run_test_worker :: proc(run: ^Test_Run) {
	for {
		sync.mutex_lock(&run.lock)
		index := run.next
		run.next += 1
		stopped := run.launch_failed || index >= len(run.together)
		sync.mutex_unlock(&run.lock)
		if stopped {
			return
		}
		run_test(run, run.together[index])
		sync.cond_signal(&run.finished)
	}
}

@(private = "file")
run_test :: proc(run: ^Test_Run, index: int) {
	name := identifier_text(run.c, symbol_of(run.c, run.c.tests[index]).name)
	result := Test_Result{done = true}
	state: os.Process_State
	state, result.stdout, result.stderr, result.err = subprocess.run(
		os.Process_Desc{command = {run.path, name}}, run.allocator, ends_with_caller = true,
	)
	result.exit_code = state.exit_code
	if result.err == nil && result.exit_code == 0 {
		release_output(run, &result)
	}
	sync.mutex_guard(&run.lock)
	run.results[index] = result
	run.launch_failed ||= result.err != nil
}

// Reports each test that has ended and has no unfinished one before it.
@(private = "file")
report_finished_tests :: proc(run: ^Test_Run) {
	for ; run.reported < len(run.results); run.reported += 1 {
		result := &run.results[run.reported]
		if !result.done || result.err != nil {
			return
		}
		symbol := symbol_of(run.c, run.c.tests[run.reported])
		name := identifier_text(run.c, symbol.name)
		if result.exit_code == 0 {
			fmt.printfln("ok   %s", name)
			run.passed += 1
			continue
		}
		run.failed += 1
		src := &run.c.sources[symbol.span.file]
		line, col := line_col(src, symbol.span.lo)
		fmt.printfln("FAIL %s (%s:%d:%d)", name, display_path(src.path), line, col)
		print_indented(string(result.stdout))
		print_indented(string(result.stderr))
		release_output(run, result)
	}
}

@(private = "file")
release_output :: proc(run: ^Test_Run, result: ^Test_Result) {
	delete(result.stdout, run.allocator)
	delete(result.stderr, run.allocator)
	result.stdout, result.stderr = nil, nil
}

@(private = "file")
print_indented :: proc(text: string) {
	rest := strings.trim_right(text, "\r\n")
	for line in strings.split_lines_iterator(&rest) {
		fmt.printfln("     %s", line)
	}
}

// compiler-guide.md "Testing a tree": each package of the tree is the root of
// a compilation of its own. Every one is checked; one that declares a test is
// built and, when `run`, tested, `jobs` tests at once; and the report ends with the tree's totals.
// `emission.output` is empty, or the directory standing in for the one holding
// `root`.
test_tree :: proc(root: string, config: Compilation_Config, emission: Emission_Options, run: bool, jobs: int) -> int {
	// The packages and `parent` outlive each package's temporary guard below.
	packages, code := tree_packages(root)
	if len(packages) == 0 {
		return code
	}
	output := emission.output
	parent := ""
	if output != "" {
		absolute, err := absolute_path(root, context.temp_allocator)
		if err != nil {
			fmt.eprintfln("error: cannot resolve `%s`", root)
			return 2
		}
		parent = path_dir(absolute, context.temp_allocator)
	}

	tested, not_built, passed, failed := 0, 0, 0, 0
	for dir in packages {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		s: Compilation_Session
		defer destroy_session(&s)
		c := &s.compiler
		if !init_session(&s, config) {
			// The configuration is every package's, so none would build.
			report(c)
			return 1
		}
		checked := check_session(&s, dir)
		if checked && len(c.tests) == 0 {
			report(c)
			continue
		}
		fmt.printf("%s%s\n", tested + not_built > 0 ? "\n" : "", display_path(dir))
		exe := tree_output_path(dir, parent, output, artifact_extension(c.target, .Test))
		status := build_tree_tests(&s, dir, exe, emission) if checked else 1
		report(c)
		if status != 0 {
			fmt.println("not built")
			not_built += 1
			code = max(code, status)
			continue
		}
		tested += 1
		if run {
			outcome, package_passed, package_failed := run_tests(c, exe, jobs)
			passed += package_passed
			failed += package_failed
			code = max(code, outcome)
		}
	}

	if tested + not_built > 0 {
		fmt.println()
	}
	fmt.printf("%d package%s, %d with tests", len(packages), len(packages) == 1 ? "" : "s", tested)
	if not_built > 0 {
		fmt.printf(", %d not built", not_built)
	}
	if run {
		fmt.printf(": %d passed, %d failed", passed, failed)
	}
	fmt.println()
	return code
}

// Builds a checked package's test executable at `exe`, with the status
// `emit_session` gives.
@(private = "file")
build_tree_tests :: proc(s: ^Compilation_Session, dir, exe: string, emission: Emission_Options) -> int {
	if exe == "" {
		// Only a root, as `C:\`, has no name, and with a tree `-o` cannot give it one.
		fmt.eprintfln("error: `%s` is a root directory, which names no test executable", display_path(dir))
		return 2
	}
	if emission.output != "" {
		below := path_dir(exe, context.temp_allocator)
		// On Linux a directory that is already there is an error of its own.
		if err := os.make_directory_all(below); err != nil && !os.is_dir(below) {
			fmt.eprintfln("error: cannot create `%s`: %v", display_path(below), err)
			return 2
		}
	}
	opts := emission
	opts.output = exe
	return emit_session(s, opts)
}

// Where `-test` alone would write `dir`'s executable, or, with `output`, that
// path below `parent` moved below `output`. Empty when `dir` has no name.
// `extension` is a test executable's (`artifact_extension`).
@(private)
tree_output_path :: proc(dir, parent, output, extension: string) -> string {
	if output == "" {
		return default_output_path(dir, extension)
	}
	absolute, err := absolute_path(dir, context.temp_allocator)
	if err != nil {
		return ""
	}
	relative, below := path_below(parent, absolute)
	if !below || relative == "." {
		return ""
	}
	return strings.concatenate({join_path({output, relative}, context.temp_allocator), extension}, context.temp_allocator)
}
