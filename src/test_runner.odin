// The `-test` driver: runs a built test executable once per test, and tests each
// package of a tree (`src/tree.odin`).
package lokec

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"

import "subprocess"

// compiler-guide.md "Running tests": each test runs in a process of its own,
// so a panic ends only its test, and the runner reports every test by name.
run_tests :: proc(c: ^Compiler, exe: string) -> (code, passed, failed: int) {
	if !runs_on_host(c.target) {
		fmt.eprintfln("error: cannot run `%s`: a %s program does not run on this host", exe, c.target.name)
		return 2, 0, 0
	}
	path := absolute_path(exe, context.temp_allocator) or_else exe
	for test in c.tests {
		// One test's captured output at a time, however chatty the suite.
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		symbol := symbol_of(c, test)
		name := identifier_text(c, symbol.name)
		state, stdout, stderr, err := subprocess.run(
			os.Process_Desc{command = {path, name}}, context.temp_allocator,
		)
		if err != nil {
			fmt.eprintfln("error: cannot run `%s`: %v", exe, err)
			return 2, passed, failed
		}
		if state.exit_code == 0 {
			fmt.printfln("ok   %s", name)
			passed += 1
			continue
		}
		failed += 1
		src := &c.sources[symbol.span.file]
		line, col := line_col(src, symbol.span.lo)
		fmt.printfln("FAIL %s (%s:%d:%d)", name, display_path(src.path), line, col)
		print_indented(string(stdout))
		print_indented(string(stderr))
	}
	if len(c.tests) == 0 {
		fmt.println("no tests")
	} else {
		fmt.printfln("%d passed, %d failed", passed, failed)
	}
	return failed > 0 ? 1 : 0, passed, failed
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
// built and, when `run`, tested; and the report ends with the tree's totals.
// `emission.output` is empty, or the directory standing in for the one holding
// `root`.
test_tree :: proc(root: string, config: Compilation_Config, emission: Emission_Options, run: bool) -> int {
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
			outcome, package_passed, package_failed := run_tests(c, exe)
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
