// The run and trap corpora under AddressSanitizer, which finds the memory
// errors in generated code and in the C runtime that leave a program's output
// as it was (compiler-architecture.md "Testing and verification").
//
// The compiler knows nothing of it. The sanitizer instruments the functions
// marked `sanitize_address`, so the test takes a case's IR from `-emit-ll`,
// marks every function in it, and has clang build it with an instrumented
// runtime.
package tests

import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

@(private = "file")
ASAN_DIR :: TMP + "/asan"

when ODIN_OS == .Windows {
	// Clang's library for the sanitizer, as each layout of its resource
	// directory names it. A program loads it as it starts.
	@(private = "file")
	ASAN_LIBRARIES :: [2]string{"clang_rt.asan_dynamic-x86_64.dll", "clang_rt.asan_dynamic.dll"}
	// Every system library a case or a bundled package imports: `-emit-ll`
	// leaves a `foreign import` to whoever links.
	@(private = "file")
	FOREIGN_LIBRARIES :: [3]string{"-lkernel32", "-lbcrypt", "-llegacy_stdio_definitions"}
} else {
	@(private = "file")
	ASAN_LIBRARIES :: [2]string{"libclang_rt.asan-x86_64.a", "libclang_rt.asan.a"}
	// `-print-toolchain` names them all.
	@(private = "file")
	FOREIGN_LIBRARIES :: [0]string{}
}

// This case caps the memory its process may commit and uses it all, which
// leaves the sanitizer none for its own bookkeeping.
@(private = "file")
STARVES_THE_SANITIZER :: "thread_spawn_failure_unwind"

// `thread.stack_remaining` takes a local's address for its place on the stack.
// To find a use after return, the sanitizer moves the locals of the functions
// it instruments elsewhere, so this one stays as it is.
@(private = "file")
MEASURES_THE_STACK :: "@loke.p.core$3athread.stack_remaining("

@(test)
programs_are_clean_under_address_sanitizer :: proc(t: ^testing.T) {
	if os.get_env("LOKE_TEST_FULL", context.temp_allocator) == "" {
		log.info("LOKE_TEST_FULL is not set; skipping AddressSanitizer")
		return
	}
	toolchain, ok := sanitizer_toolchain(t)
	if !ok {
		return
	}

	// A clean corpus says something only if an error is reported.
	broken := corpus_cases(t, "tests/asan", ASAN_DIR, "broken-")
	for report, i in debug_reports(t, toolchain, broken) {
		expected, _ := read_expected(broken[i].expected_file, context.temp_allocator)
		kind := normalise(string(expected))
		testing.expectf(t, kind != "" && strings.contains(report, kind), "%s: expected a report of %q, got %q", broken[i].path, kind, report)
	}

	expect_clean(t, toolchain, corpus_cases(t, "tests/run", ASAN_DIR), trap = false)
	expect_clean(t, toolchain, corpus_cases(t, "tests/trap", ASAN_DIR, "trap-"), trap = true)
}

// Each case behaves as it does without the sanitizer, and neither it nor a
// process it starts leaves a report.
@(private = "file")
expect_clean :: proc(t: ^testing.T, toolchain: []string, all_cases: []Program_Case, trap: bool) {
	cases := slice.filter(cases_on_target(all_cases), proc(c: Program_Case) -> bool {
		return filepath.stem(c.path) != STARVES_THE_SANITIZER
	}, context.temp_allocator)
	run_built_programs(t, cases, build_sanitized(toolchain, cases), trap, sanitizer_environments(cases))

	reports := collect_reports()
	reported := make([dynamic]Program_Case, context.temp_allocator)
	for c in cases {
		if filepath.base(c.exe) in reports {
			append(&reported, c)
		}
	}
	for report, i in debug_reports(t, toolchain, reported[:]) {
		c := reported[i]
		testing.expectf(t, false, "%s: AddressSanitizer reported\n%s", c.path, report if report != "" else reports[filepath.base(c.exe)])
	}
}

// Builds each case again with `-g`, runs it, and returns what the sanitizer
// reports, empty when nothing. Only such a build names Loke's procedures and
// lines, but a panic then prints a stack trace that no expectation holds, and
// on Windows each PDB takes several megabytes.
@(private = "file")
debug_reports :: proc(t: ^testing.T, toolchain: []string, all_cases: []Program_Case) -> []string {
	cases := make([]Program_Case, len(all_cases), context.temp_allocator)
	for c, i in all_cases {
		cases[i] = {c.path, c.expected_file, fmt.tprintf("%s/debug-%s", ASAN_DIR, filepath.base(c.exe))}
	}
	builds := build_sanitized(toolchain, cases, debug = true)
	runs := make([]Exec, len(cases), context.temp_allocator)
	envs := sanitizer_environments(cases)
	for c, i in cases {
		build := builds[i]
		if testing.expectf(t, build.err == nil && build.state.exit_code == 0, "%s: build failed\n%s%s", c.path, string(build.stdout), string(build.stderr)) {
			runs[i].command = make([]string, 1, context.temp_allocator)
			runs[i].command[0] = launch_path(c.exe)
			runs[i].env = envs[i]
		}
	}
	exec_all(runs)
	collected := collect_reports()
	reports := make([]string, len(cases), context.temp_allocator)
	for c, i in cases {
		reports[i] = collected[filepath.base(c.exe)]
	}
	return reports
}

// Clang and what it takes to build a module with the sanitizer: the flags, the
// instrumented runtime's objects, and the libraries. Leaves in `ASAN_DIR` only
// what the programs built there need.
@(private = "file")
sanitizer_toolchain :: proc(t: ^testing.T) -> (command: []string, ok: bool) {
	clang, flags, ready, libraries := toolchain_report()
	if !ready {
		skipped_capability(t, "no clang or C toolset, so nothing is built with AddressSanitizer")
		return
	}
	library := ""
	for name in ASAN_LIBRARIES {
		// clang prints the bare name back when it has no such file.
		_, stdout, _, _ := exec(os.Process_Desc{command = []string{clang, fmt.tprintf("-print-file-name=%s", name)}}, context.temp_allocator)
		if found := strings.trim_space(string(stdout)); filepath.is_abs(found) && os.is_file(found) {
			library = found
			break
		}
	}
	if library == "" {
		skipped_capability(t, "clang has no AddressSanitizer runtime")
		return
	}

	os.make_directory(TMP)
	remove_tree(ASAN_DIR)
	os.make_directory(ASAN_DIR)
	when ODIN_OS == .Windows {
		copied := os.copy_file(fmt.tprintf("%s/%s", ASAN_DIR, filepath.base(library)), library)
		if !testing.expectf(t, copied == nil, "cannot copy %s: %v", library, copied) {
			return
		}
	}

	// `-O0` keeps every access as written: an optimizer may drop the read past
	// an array's end before the sanitizer sees it.
	build := make([dynamic]string, context.temp_allocator)
	append(&build, clang, "-O0", "-fsanitize=address", "-fsanitize-address-use-after-return=always")
	append(&build, ..flags)

	sources, _ := filepath.glob("runtime/*.c")
	testing.expect(t, len(sources) > 0, "no runtime sources found")
	compiles := make([]Exec, len(sources), context.temp_allocator)
	objects := make([]string, len(sources), context.temp_allocator)
	for source, i in sources {
		objects[i] = fmt.tprintf("%s/%s%s", ASAN_DIR, filepath.stem(source), HOST_OBJ)
		compile := make([dynamic]string, context.temp_allocator)
		append(&compile, ..build[:])
		append(&compile, "-g", "-c", source, "-o", objects[i])
		compiles[i].command = compile[:]
	}
	exec_all(compiles)
	ok = true
	for compile, i in compiles {
		ok &= testing.expectf(t, compile.err == nil && compile.state.exit_code == 0, "%s does not compile\n%s", sources[i], string(compile.stderr))
	}

	append(&build, "-Wno-override-module")
	append(&build, ..objects)
	append(&build, ..libraries)
	for word in FOREIGN_LIBRARIES {
		append(&build, word)
	}
	return build[:], ok
}

// Builds each case at its `exe`, and returns the last command run for it: the
// one that failed, or its link.
@(private = "file")
build_sanitized :: proc(toolchain: []string, cases: []Program_Case, debug := false) -> []Exec {
	builds := make([]Exec, len(cases), context.temp_allocator)
	for c, i in cases {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, compiler_path(), c.path, "-emit-ll", "-o", module_path(c))
		append(&command, ..extra_flags(c.path))
		if debug {
			append(&command, "-g")
		}
		builds[i].command = command[:]
	}
	exec_all(builds)

	links := make([]Exec, len(cases), context.temp_allocator)
	for c, i in cases {
		if builds[i].err != nil || builds[i].state.exit_code != 0 {
			continue
		}
		module, _ := os.read_entire_file(module_path(c), context.allocator)
		defer delete(module)
		marked := mark_functions(string(module))
		defer delete(marked)
		_ = os.write_entire_file(module_path(c), marked)

		command := make([dynamic]string, context.temp_allocator)
		append(&command, ..toolchain)
		append(&command, module_path(c), "-o", c.exe)
		if debug || slice.contains(extra_flags(c.path), "-g") {
			append(&command, "-g")
		} else if ODIN_OS == .Windows {
			// For the sanitizer, clang has the linker write a PDB unasked, of
			// seven megabytes. Without one the linker folds equal constants,
			// one file's `""` into what another's pads its own with.
			append(&command, "-Xlinker", "/DEBUG:NONE", "-Xlinker", "/OPT:NOICF")
		}
		links[i].command = command[:]
	}
	exec_all(links)
	for link, i in links {
		if link.command != nil {
			builds[i] = link
		}
	}
	return builds
}

@(private = "file")
module_path :: proc(c: Program_Case) -> string {
	return fmt.tprintf("%s.ll", c.exe)
}

// `ir` with every function it defines marked for the sanitizer, but for the one
// that `MEASURES_THE_STACK`.
//
// An access of no bytes is marked to be left alone. It may be one past the end
// of an object, as a load of an empty last field is, and the sanitizer takes it
// for an access of the bytes on either side, then aborts in its own report.
@(private = "file")
mark_functions :: proc(ir: string) -> string {
	b := strings.builder_make(0, len(ir) + len(ir) / 16)
	empty := make(map[string]bool)
	defer delete(empty)
	rest := ir
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "define ") && !strings.contains(line, MEASURES_THE_STACK) {
			end := parameters_end(line)
			fmt.sbprintln(&b, line[:end], " sanitize_address", line[end:], sep = "")
			continue
		}
		strings.write_string(&b, line)
		if name, _, body := strings.partition(line, " = type "); body == "{ }" {
			empty[name] = true
		} else if type := accessed_type(line); type in empty || strings.has_prefix(type, "[0 x ") {
			strings.write_string(&b, ", !nosanitize !{}")
		}
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

// Where the parameter list of the function `line` defines ends. It may hold
// parentheses of its own, and the name before it may be quoted.
@(private = "file")
parameters_end :: proc(line: string) -> int {
	depth, quoted := 0, false
	for at in strings.index_byte(line, '@') ..< len(line) {
		switch {
		case line[at] == '"':
			quoted = !quoted
		case quoted:
		case line[at] == '(':
			depth += 1
		case line[at] == ')':
			depth -= 1
			if depth == 0 {
				return at + 1
			}
		}
	}
	return len(line)
}

// What the load or store on `line` moves: the text from its type on for an
// array, which needs no more, and the name for a named type.
@(private = "file")
accessed_type :: proc(line: string) -> string {
	access := strings.trim_space(line)
	if _, _, value := strings.partition(access, " = "); strings.has_prefix(value, "load ") {
		access = value[len("load "):]
	} else if strings.has_prefix(access, "store ") {
		access = access[len("store "):]
	} else {
		return ""
	}
	if strings.has_prefix(access, "%") {
		access = access[:max(strings.index_any(access, ", "), 0)]
	}
	return access
}

// Each case's environment sends its reports to files beside its `exe`, one per
// process, so a panic report on stderr stays comparable and a child's report is
// not lost. A refused allocation is the case's to handle, as `malloc`'s is.
@(private = "file")
sanitizer_environments :: proc(cases: []Program_Case) -> [][]string {
	inherited, _ := os.environ(context.temp_allocator)
	envs := make([][]string, len(cases), context.temp_allocator)
	for c, i in cases {
		envs[i] = append_env(
			inherited,
			fmt.tprintf("ASAN_OPTIONS=log_path='%s.report':allocator_may_return_null=1:detect_leaks=0", absolute(c.exe)),
		)
	}
	return envs
}

// Every error reported so far, by the file name of the program built for it.
@(private = "file")
collect_reports :: proc() -> map[string]string {
	reports := make(map[string]string, context.temp_allocator)
	paths, _ := filepath.glob(ASAN_DIR + "/*.report.*", context.temp_allocator)
	for path in paths {
		text, _ := os.read_entire_file(path, context.temp_allocator)
		// A refused allocation leaves a warning.
		if strings.contains(string(text), "ERROR: AddressSanitizer") {
			name, _, _ := strings.partition(filepath.base(path), ".report.")
			reports[name] = strings.concatenate({reports[name], string(text)}, context.temp_allocator)
		}
	}
	return reports
}
