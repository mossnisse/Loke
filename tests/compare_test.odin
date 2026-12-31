// The comparison of two compilers, tests/compare (self-hosting.md "While there
// are two compilers"): of `lokec` with the compiler in Loke over what that has, and of
// two runs of `lokec`, as what differs between those would hide what differs between
// the two.
package tests

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
COMPARE_DIR :: TMP + "/compare"

// How many files the compiler in Loke may leave without an answer in each run of the phase
// `syntax`, over the whole corpus and over the mutation fuzzer's programs. All have a lexical
// or a syntax error that it lacks. Lower them as it grows, to zero at milestone 2; till then a
// new case with such an error raises one.
@(private = "file")
NOT_PORTED_AT_MOST := [?]struct { run: string, corpus, mutants: int } {
	{"tokens", 9, 4},
	{"tree", 91, 168},
	{"parse", 91, 168},
}

// Of the runs of phase `check` over the same, the programs that it does not answer as not
// ported, as nearly all reach what the thin slice lacks. Raise it as the compiler grows.
@(private = "file")
CHECKED_AT_LEAST :: 38

// Builds the program at `source`, a directory, and answers where it is.
@(private = "file")
build_compare_program :: proc(t: ^testing.T, source, name: string) -> (path: string, ok: bool) {
	os.make_directory(TMP)
	os.make_directory(COMPARE_DIR)
	path = fmt.tprintf("%s/%s.exe", COMPARE_DIR, name)
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{compiler_path(), source, "-opt=speed", "-copy-cost=off", "-o", path}},
		context.temp_allocator,
	)
	ok = testing.expectf(t, err == nil && state.exit_code == 0, "%s does not build: %v\n%s", source, err, string(stderr))
	return path, ok
}

@(private = "file")
compare :: proc(t: ^testing.T, driver, other, scratch: string, options: []string, env: []string = nil) -> (exit_code: int, output: string) {
	directory := fmt.tprintf("%s/%s", COMPARE_DIR, scratch)
	os.make_directory(directory)
	command := make([dynamic]string, context.temp_allocator)
	append(&command, launch_path(driver), compiler_path(), other, directory)
	append(&command, ..options)
	state, stdout, stderr, err := exec(os.Process_Desc{command = command[:], env = env}, context.temp_allocator, 60 * time.Minute)
	testing.expectf(t, err == nil, "cannot run %s: %v\n%s", driver, err, string(stderr))
	return state.exit_code, fmt.tprintf("%s%s", string(stdout), string(stderr))
}

// The option that adds the mutation fuzzer's programs, which are written once.
@(private = "file")
mutants_option :: proc() -> string {
	@(static) once: sync.Once
	directory := COMPARE_DIR + "/mutants"
	sync.once_do(&once, proc() {
		os.make_directory(TMP)
		os.make_directory(COMPARE_DIR)
		remove_tree(COMPARE_DIR + "/mutants")
		os.make_directory(COMPARE_DIR + "/mutants")
		cases, _ := filepath.glob("tests/run/*.loke", context.temp_allocator)
		for path in cases {
			made, read := mutants_of(path)
			ensure(read, path)
			for mutant in made {
				target := fmt.tprintf("%s/%s-%d.loke", COMPARE_DIR + "/mutants", filepath.stem(path), mutant.seed)
				ensure(os.write_entire_file(target, transmute([]byte)mutant.source) == nil, target)
			}
		}
	})
	return fmt.tprintf("-mutants=%s", directory)
}

// Two runs of one compiler agree: on a sample of the corpus, or with
// LOKE_TEST_FULL on all of it, the mutation fuzzer's programs included. The
// settings multiply the emission, so even then they take a sample.
@(test)
two_runs_of_the_compiler_agree :: proc(t: ^testing.T) {
	driver, built := build_compare_program(t, "tests/compare", "compare")
	if !built { return }
	runs := [][]string{{"-phases=syntax,format,check,emit,settings,api", "-sample=60"}}
	if os.get_env("LOKE_TEST_FULL", context.temp_allocator) != "" {
		runs = {
			{"-phases=syntax,format,check,emit,api", mutants_option()},
			{"-phases=settings", "-sample=12"},
		}
	}
	for options in runs {
		exit_code, output := compare(t, driver, compiler_path(), "same", options)
		testing.expectf(t, exit_code == 0 && strings.contains(output, " 0 differences"), "%v:\n%s", options, output)
	}
}

// What the compiler in Loke answers is what `lokec` does, and it says so where it lacks a
// part: on a sample of the corpus, or with LOKE_TEST_FULL on all of it and on the mutation
// fuzzer's programs. It may lack only what `lokec` refuses, or the driver reports it.
@(test)
the_compiler_in_loke_agrees :: proc(t: ^testing.T) {
	driver, built := build_compare_program(t, "tests/compare", "compare-loke")
	other, other_built := build_compare_program(t, "compiler/lokec", "lokec-in-loke")
	if !built || !other_built { return }
	// It cannot build yet, and must not pass for having built.
	built_nothing, _, said, ran := exec(os.Process_Desc{command = []string{launch_path(other), "examples/hello.loke"}}, context.temp_allocator)
	testing.expectf(t, ran == nil && built_nothing.exit_code == 3 && strings.has_prefix(string(said), "not ported: "), "a build exits %d: %s", built_nothing.exit_code, string(said))

	agrees :: proc(t: ^testing.T, driver, other: string, options: []string) -> (output: string) {
		exit_code: int
		exit_code, output = compare(t, driver, launch_path(other), "loke", options)
		testing.expectf(t, exit_code == 0 && strings.contains(output, " 0 differences"), "%v:\n%s", options, output)
		return
	}
	// `-fmt` is not ported, and is compared from the day that it is.
	PHASES :: "-phases=syntax,format,check"
	if os.get_env("LOKE_TEST_FULL", context.temp_allocator) == "" {
		agrees(t, driver, other, {PHASES, "-sample=60", "-also=thin_slice"})
		return
	}
	corpus := agrees(t, driver, other, {PHASES})
	// Counted apart, as a mutant is seldom valid.
	mutants := agrees(t, driver, other, {PHASES, "-only=mutants/", mutants_option()})
	for limit in NOT_PORTED_AT_MOST {
		in_corpus, _ := unanswered(corpus, limit.run)
		in_mutants, _ := unanswered(mutants, limit.run)
		testing.expectf(
			t, in_corpus <= limit.corpus && in_mutants <= limit.mutants, "%s: %d files and %d mutants are not ported, of at most %d and %d",
			limit.run, in_corpus, in_mutants, limit.corpus, limit.mutants,
		)
	}
	not_ported, programs := unanswered(corpus, "check")
	testing.expectf(t, programs - not_ported >= CHECKED_AT_LEAST, "%d programs are checked, of at least %d", programs - not_ported, CHECKED_AT_LEAST)
}

// The driver's line `tokens: 3 of 120 not ported`, which it leaves out where that is none.
@(private = "file")
unanswered :: proc(output, run: string) -> (not_ported, runs: int) {
	rest := output
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, run) || !strings.has_prefix(line[len(run):], ": ") { continue }
		words := strings.fields(line, context.temp_allocator)
		not_ported, _ = strconv.parse_int(words[1])
		runs, _ = strconv.parse_int(words[3])
	}
	return
}

// A change to any one thing a run answers with or writes is reported, and
// nothing else is. Nor is a run that is not ported, unless `PORTED` has it.
@(test)
comparison_catches_each_change :: proc(t: ^testing.T) {
	driver, built := build_compare_program(t, "tests/compare", "compare-altered")
	altered, altered_built := build_compare_program(t, "tests/compare/altered", "altered")
	if !built || !altered_built { return }
	env := make([dynamic]string, context.temp_allocator)
	inherited, _ := os.environ(context.temp_allocator)
	append(&env, ..inherited)
	append(&env, fmt.tprintf("LOKE_ALTERED_COMPILER=%s", absolute(compiler_path())))
	exit_code, output := compare(
		t, driver, launch_path(altered), "altered-runs",
		{"-phases=syntax,format,check,emit,settings", "-only=tests/run/m3_eval.loke"}, env[:],
	)
	testing.expectf(t, exit_code == 1, "exited %d", exit_code)
	kinds := []string{"tokens stdout", "tree stderr", "parse status", "format .loke", "check stdout", "emit .ll", "emit -g files", "emit combined files"}
	for kind in kinds {
		testing.expectf(t, strings.contains(output, fmt.tprintf("%s differs for 1 cases", kind)), "no difference in %q", kind)
	}
	testing.expectf(t, strings.contains(output, fmt.tprintf(", %d differences", len(kinds))), "not exactly the changes made:\n%s", output)

	lacking := []struct { what: string, options: []string, exit_code: int, summary: string } {
		{"run", {"-phases=api", "-only=tests/api"}, 0, " 1 not ported, 0 differences"},
		{"run", {"-phases=syntax", "-only=tests/run/m3_eval.loke"}, 1, " 3 not ported, 3 differences"},
		// A panic may exit with the status of a run that is not ported.
		{"crash", {"-phases=check", "-only=tests/run/m3_eval.loke"}, 1, " 0 not ported, 3 differences"},
		{"package", {"-phases=check", "-only=tests/run/m3_eval.loke"}, 0, "1 packages of checked dumps not ported"},
	}
	append(&env, "")
	for run in lacking {
		env[len(env) - 1] = fmt.tprintf("LOKE_ALTERED_LACKS=%s", run.what)
		exit_code, output = compare(t, driver, launch_path(altered), "altered-runs", run.options, env[:])
		testing.expectf(t, exit_code == run.exit_code && strings.contains(output, run.summary), "%v:\n%s", run.options, output)
	}
}
