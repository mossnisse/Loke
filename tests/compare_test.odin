// The comparison of two compilers, tests/compare (self-hosting.md "While there
// are two compilers"). Until the compiler in Loke exists, both are `lokec`: what
// differs between two of its runs would hide what differs between the two.
package tests

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
COMPARE_DIR :: TMP + "/compare"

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

// Two runs of one compiler agree: on a sample of the corpus, or with
// LOKE_TEST_FULL on all of it, the mutation fuzzer's programs included. The
// settings multiply the emission, so even then they take a sample.
@(test)
two_runs_of_the_compiler_agree :: proc(t: ^testing.T) {
	driver, built := build_compare_program(t, "tests/compare", "compare")
	if !built { return }
	runs := [][]string{{"-phases=syntax,check,emit,settings,api", "-sample=60"}}
	if os.get_env("LOKE_TEST_FULL", context.temp_allocator) != "" {
		mutants := fmt.tprintf("%s/mutants", COMPARE_DIR)
		remove_tree(mutants)
		os.make_directory(mutants)
		cases, _ := filepath.glob("tests/run/*.loke")
		for path in cases {
			made, read := mutants_of(path)
			testing.expectf(t, read, "%s: cannot read", path)
			for mutant in made {
				_ = os.write_entire_file(fmt.tprintf("%s/%s-%d.loke", mutants, filepath.stem(path), mutant.seed), transmute([]byte)mutant.source)
			}
		}
		runs = {
			{"-phases=syntax,check,emit,api", fmt.tprintf("-mutants=%s", mutants)},
			{"-phases=settings", "-sample=12"},
		}
	}
	for options in runs {
		exit_code, output := compare(t, driver, compiler_path(), "same", options)
		testing.expectf(t, exit_code == 0 && strings.contains(output, " 0 differences"), "%v:\n%s", options, output)
	}
}

// A change to any one thing a run answers with or writes is reported, and
// nothing else is.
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
		{"-phases=syntax,check,emit,settings", "-only=tests/run/m3_eval.loke"}, env[:],
	)
	testing.expectf(t, exit_code == 1, "exited %d", exit_code)
	kinds := []string{"tokens stdout", "tree stderr", "parse status", "format .loke", "check stdout", "emit .ll", "emit -g files", "emit combined files"}
	for kind in kinds {
		testing.expectf(t, strings.contains(output, fmt.tprintf("%s differs for 1 cases", kind)), "no difference in %q", kind)
	}
	testing.expectf(t, strings.contains(output, fmt.tprintf(", %d differences", len(kinds))), "not exactly the changes made:\n%s", output)
}
