// The comparison of two compilers, tests/compare (self-hosting.md "While there
// are two compilers"): of `lokec` with the compiler in Loke over what that has, and of
// two runs of `lokec`, as what differs between those would hide what differs between
// the two.
package tests

import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
COMPARE_DIR :: TMP + "/compare"

// How many programs of the corpus it answers at least in each run of the phases `check` and
// `emit`, as nearly all reach what the thin slice lacks. Raise them as it grows.
@(private = "file")
ANSWERED_AT_LEAST := [?]struct { run: string, programs: int } {
	{"check", 1000},
	{"emit", 200},
}

// How many of a thousand declarations, instances, and bodies of the corpus it may mark in place of
// what `lokec` prints, those of a bundled package counted once. Lower it as it grows. It is a share
// because the compiler's own sources are in the corpus, whose new declarations it seldom has all of.
@(private = "file")
ENTRIES_NOT_PORTED_PER_THOUSAND :: 60

// Builds the program at `source`, a directory, and answers where it is, to be launched.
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
	return launch_path(path), ok
}

@(private = "file")
compare :: proc(t: ^testing.T, driver, other, scratch: string, options: []string, env: []string = nil) -> (exit_code: int, output: string) {
	directory := fmt.tprintf("%s/%s", COMPARE_DIR, scratch)
	os.make_directory(directory)
	command := make([dynamic]string, context.temp_allocator)
	append(&command, driver, compiler_path(), other, directory)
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

// Neither compiler writes over what it is given to build.
@(private = "file")
refuses_to_replace_its_input :: proc(t: ^testing.T, other: string) {
	SOURCE :: COMPARE_DIR + "/given.ll"
	ensure(os.copy_file(SOURCE, "examples/hello.loke") == nil)
	refused: [2]string
	for compiler, at in ([2]string{compiler_path(), other}) {
		command := []string{compiler, SOURCE, "-collection", "base=base", "-collection", "core=core", "-o", COMPARE_DIR + "/../compare/given.exe"}
		state, _, said, err := exec(os.Process_Desc{command = command}, context.temp_allocator)
		testing.expectf(t, err == nil && state.exit_code == 2, "%s builds over its input: %d\n%s", compiler, state.exit_code, string(said))
		refused[at] = normalise(string(said))
	}
	testing.expectf(t, refused[0] == refused[1] && strings.contains(refused[0], "would replace its input"), "refused with:\n%s\nand:\n%s", refused[0], refused[1])
	kept, _ := os.read_entire_file(SOURCE, context.temp_allocator)
	given, _ := os.read_entire_file("examples/hello.loke", context.temp_allocator)
	testing.expect(t, len(given) > 0 && string(kept) == string(given), "the input was replaced")
}

// Which sources `-fmt` and `-fmt-check` find by a file, a directory, and a tree, and which
// inputs they refuse.
@(private = "file")
takes_inputs_to_format_as_lokec :: proc(t: ^testing.T, other: string) {
	ROOT :: COMPARE_DIR + "/inputs"
	remove_tree(ROOT)
	sources := [?]struct { name, text: string } {
		{"a.loke", "package a;\nx :: 1;\n"},
		{"b.LOKE", "package a;\ny  ::1;"},
		{"c.loke", "package a;\nx ::1\ny ::2;\n"}, // not formatted, as its `;` is missing
		{"d.txt", "package a;\nx ::1;"},
		{"empty/note.txt", ""},
		{"in/in/e.loke", "package e;\n\n\n\nx ::1;\r\n"},
		{"in/bom.loke", "\xef\xbb\xbfpackage a;"},
		{"_in/f.loke", "package f;\nx ::1;"},
		{".in/g.loke", "package g;\nx ::1;"},
	}
	command_lines := [][]string {
		{ROOT, "-fmt-check"}, {ROOT + "/", "-fmt-check"}, {ROOT + "/...", "-fmt-check"}, {ROOT + "/_in/...", "-fmt-check"},
		{ROOT + "/b.LOKE", "-fmt-check"}, {ROOT + "/a.loke", "-fmt-check"}, {ROOT + "/d.txt", "-fmt-check"}, {ROOT + "/empty", "-fmt"},
		{ROOT + "/empty/...", "-fmt"}, {ROOT + "/none/...", "-fmt"}, {ROOT + "/a", "-fmt"}, {ROOT + "/none", "-fmt"}, {"-fmt"},
		{ROOT + "/a.loke/...", "-fmt"}, {ROOT + "/...", "-emit-ll"}, {ROOT, "-fmt", "-fmt-check"},
		{ROOT + "/a.loke", ROOT + "/c.loke", "-fmt"}, {"fmt", ROOT}, {"run", ROOT}, {ROOT, "other"},
		// A report names the file from the working directory, however the command line does.
		{ROOT + "/in/../c.loke", "-fmt"}, {absolute(ROOT + "/c.loke"), "-fmt"}, {absolute(ROOT), "-fmt-check"},
		{strings.to_upper(absolute(ROOT + "/c.loke"), context.temp_allocator), "-fmt"},
		// With a wrong configuration nothing is laid out, nor read.
		{ROOT + "/b.LOKE", "-fmt", "-define:BAD"}, {ROOT + "/b.LOKE", "-fmt", "-collection:bad"},
		{ROOT + "/...", "-fmt", "-define:BAD"}, {ROOT + "/...", "-fmt-check", "-collection:bad"},
		{ROOT + "/empty/...", "-fmt", "-define:BAD"}, {ROOT + "/none", "-fmt", "-define:BAD"},
		{ROOT, "-parse-only", "-define:BAD"}, {ROOT + "/b.LOKE", "-dump-checked", "-collection:bad"},
		{ROOT + "/...", "-fmt"},
	}
	for arguments in command_lines {
		said: [2]string
		for compiler, at in ([2]string{compiler_path(), other}) {
			for source in sources {
				path := fmt.tprintf("%s/%s", ROOT, source.name)
				os.make_directory_all(filepath.dir(path))
				ensure(os.write_entire_file(path, transmute([]u8)source.text) == nil, path)
			}
			command := make([dynamic]string, context.temp_allocator)
			append(&command, compiler)
			append(&command, ..arguments)
			state, printed, errors, err := exec(os.Process_Desc{command = command[:]}, context.temp_allocator)
			testing.expectf(t, err == nil, "%v cannot be run", command)
			said[at] = fmt.tprintf("exits %d and prints:\n%s\n%s", state.exit_code, string(printed), string(errors))
			for source in sources {
				left, _ := os.read_entire_file(fmt.tprintf("%s/%s", ROOT, source.name), context.temp_allocator)
				said[at] = fmt.tprintf("%s%s holds %q\n", said[at], source.name, string(left))
			}
		}
		testing.expectf(t, said[0] == said[1], "%v %s\nand not as `lokec`, which %s", arguments, said[1], said[0])
	}
}

// The compiler at `other` loads the packages of a program, and chooses the branches of its file-scope
// `when`s, as `lokec` does, and where it cannot tell yet it makes nothing of it.
@(private = "file")
loads_as_lokec :: proc(t: ^testing.T, other: string) {
	ROOT :: COMPARE_DIR + "/loaded"
	// `reports` is the code of the first error, or "" for none. `lacking` is that `other` has no
	// answer yet.
	Case :: struct { source: string, options: []string, reports: string, lacking: bool }
	_, printed, _, _ := exec(os.Process_Desc{command = []string{compiler_path(), "-version"}}, context.temp_allocator)
	release := strings.fields(string(printed), context.temp_allocator)[1]
	GONE :: ` { import "gone"; }`
	TEXT :: `when (build_config(X, "") != "")` + GONE
	cases := []Case {
		// A `-define` is a boolean, an integer, or any other text.
		{TEXT, {"-define:X=\u00e9"}, "L0327", false}, {TEXT, {"-define:X=2nd"}, "L0327", false}, {TEXT, {"-define:X=-"}, "L0327", false},
		{TEXT, {"-define:X=0x"}, "L0327", false}, {TEXT, {"-define:X=_1"}, "L0327", false}, {TEXT, {"-define:X="}, "", false}, {TEXT, {}, "", false},
		{TEXT, {"-define:X=0x1f"}, "L0388", true}, {TEXT, {"-define:X=true"}, "L0388", true},
		{"when (build_config(X, 0) == 0x1F)" + GONE, {"-define:X=3_1"}, "L0327", false},
		{"when (build_config(X, 0) == 31)" + GONE, {"-define:X=0x1_f"}, "L0327", false},
		{"when (build_config(X, 0) < 0)" + GONE, {"-define:X=-5"}, "L0327", false},
		{"when (build_config(X, 0) > 18446744073709551616)" + GONE, {"-define:X=99999999999999999999"}, "L0327", false},
		{"when (build_config(inout X, false)) { }", {}, "L0370", true}, {"when (build_config(X, ..true)) { }", {}, "L0370", true},
		{fmt.tprintf(`when (LOKE_VERSION == "%s")%s`, release, GONE), {}, "L0327", false}, {`when (LOKE_VERSION == "")` + GONE, {}, "", false},
		// What hides a build constant: an import by its own name too, but nothing that is not there.
		{`when (LOKE_DEBUG) { import "LOKE_DEBUG"; }`, {}, "L0337", true},
		{`when (LOKE_DEBUG) { import "a/LOKE_DEBUG/"; }`, {}, "L0337", true},
		{"when (false) { LOKE_DEBUG :: 1; } when (!LOKE_DEBUG)" + GONE, {}, "L0327", false},
		{`when (false) { import "LOKE_DEBUG"; } when (!LOKE_DEBUG)` + GONE, {}, "L0327", false},
		// An import path is text that the host reads to its end.
		{`import "dep\x00ignored";`, {}, "L0329", false}, {`import "\x00";`, {}, "L0329", false}, {`import "dep/\xFF";`, {}, "L0329", false},
		{`import "dep";`, {}, "", false},
	}
	remove_tree(ROOT)
	files := [?]struct { name, text: string } {
		{"dep/d.loke", "package dep;\n"},
		{"provider.loke", "@(default_allocator=\"dep\\x00x:make\") package main; main :: proc() { }\n"},
		// The program's own package is in a collection.
		{"src/app/main.loke", "@(subsystem=\"console\") package main; main :: proc() { }\n"},
		// Two names of one directory on Windows, whose manifest is wrong.
		{"project/loke.project", "require lib foo\nrequire other FOO\n"}, {"project/foo/loke.project", "bad\n"}, {"project/FOO/loke.project", "bad\n"},
		{"project/main.loke", "package main; main :: proc() { }\n"},
		{"zero/loke.project", "require lib ../dep\x00more\n"}, {"zero/main.loke", "package main; main :: proc() { }\n"},
	}
	for file in files {
		path := fmt.tprintf("%s/%s", ROOT, file.name)
		os.make_directory_all(filepath.dir(path))
		ensure(os.write_entire_file(path, transmute([]u8)file.text) == nil, path)
	}
	INPUT :: ROOT + "/main.loke"
	for one in cases {
		ensure(os.write_entire_file(INPUT, transmute([]u8)fmt.tprintf("package main;\n%s\nmain :: proc() {{ }}\n", one.source)) == nil)
		agree_on(t, other, INPUT, one.source, one.options, one.reports, one.lacking)
	}
	agree_on(t, other, ROOT + "/provider.loke", "provider", {}, "L0658", false)
	agree_on(t, other, ROOT + "/src/app", "root", {"-collection:app=" + ROOT + "/src"}, "", false)
	agree_on(t, other, ROOT + "/project/main.loke", "project", {}, "L0398", false)
	agree_on(t, other, ROOT + "/zero/main.loke", "zero", {}, "L0399", false)

	agree_on :: proc(t: ^testing.T, other, input, name: string, options: []string, reports: string, lacking: bool) {
		said: [2]string
		for compiler, at in ([2]string{compiler_path(), other}) {
			command := make([dynamic]string, context.temp_allocator)
			append(&command, compiler, input, "-dump-checked", "-collection", "base=base", "-collection", "core=core")
			append(&command, ..options)
			_, dumped, errors, err := exec(os.Process_Desc{command = command[:]}, context.temp_allocator)
			testing.expectf(t, err == nil, "%v cannot be run", command)
			// A dump that lacks something ends with what, and says so of the program too.
			text := string(errors)
			if ends := strings.index(text, "not ported in part: "); ends >= 0 { text = text[:ends] }
			said[at] = text
			if at == 1 && lacking {
				testing.expectf(t, strings.contains(string(dumped), "a `when` that"), "%s %v is answered:\n%s", name, options, string(dumped))
			}
		}
		expected := said[0] == "" if reports == "" else strings.has_prefix(said[0], fmt.tprintf("error[%s]", reports))
		testing.expectf(t, expected, "%s %v: `lokec` says:\n%s", name, options, said[0])
		if !lacking { testing.expectf(t, said[0] == said[1], "%s %v:\n%s\nand not as `lokec`:\n%s", name, options, said[1], said[0]) }
	}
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
// fuzzer's programs. It answers every run that the driver's `PORTED` lists, and is counted
// in the others.
@(test)
the_compiler_in_loke_agrees :: proc(t: ^testing.T) {
	driver, built := build_compare_program(t, "tests/compare", "compare-loke")
	other, other_built := build_compare_program(t, "compiler/lokec", "lokec-in-loke")
	if !built || !other_built { return }
	builds_as_lokec(t, other)
	refuses_to_replace_its_input(t, other)
	takes_inputs_to_format_as_lokec(t, other)
	loads_as_lokec(t, other)

	agrees :: proc(t: ^testing.T, driver, other: string, options: []string) -> (output: string) {
		exit_code: int
		exit_code, output = compare(t, driver, other, "loke", options)
		testing.expectf(t, exit_code == 0 && strings.contains(output, " 0 differences"), "%v:\n%s", options, output)
		return
	}
	PHASES :: "-phases=syntax,format,check,emit"
	// The module is that of `lokec` with each option that changes it as well.
	agrees(t, driver, other, {"-phases=settings", "-only=thin_slice"})
	if os.get_env("LOKE_TEST_FULL", context.temp_allocator) == "" {
		agrees(t, driver, other, {PHASES, "-sample=60", "-also=thin_slice"})
		return
	}
	corpus := agrees(t, driver, other, {PHASES})
	// Counted apart, as a mutant is seldom valid.
	agrees(t, driver, other, {PHASES, "-only=mutants/", mutants_option()})
	for limit in ANSWERED_AT_LEAST {
		not_ported, programs := unanswered(corpus, limit.run)
		testing.expectf(t, programs - not_ported >= limit.programs, "%s: %d programs are answered, of at least %d", limit.run, programs - not_ported, limit.programs)
	}
	marked, written := unanswered(corpus, "checked dumps")
	testing.expectf(
		t, written > 0 && marked * 1000 <= written * ENTRIES_NOT_PORTED_PER_THOUSAND,
		"%d entries of checked dumps are not ported, of %d and at most %d in a thousand", marked, written, ENTRIES_NOT_PORTED_PER_THOUSAND,
	)
}

// The compiler in Loke records what `lokec` does of every source here, those in the tutorials
// too: where the comments are, the corrections of one with an error, which a compiler prints
// nowhere, so that `every_correction_corrects` speaks for both, and the doc comments of one without. With LOKE_TEST_FULL it is given the mutation
// fuzzer's programs as well.
@(test)
both_record_the_same_of_every_source :: proc(t: ^testing.T) {
	ours, built := build_compare_program(t, "tests/syntax_record", "record-loke")
	if !built { return }
	theirs := launch_path(COMPARE_DIR + "/record-odin.exe")
	state, _, stderr, err := exec(
		os.Process_Desc{command = []string{"odin", "build", "tests/syntax_record", "-out:" + COMPARE_DIR + "/record-odin.exe"}}, context.temp_allocator,
	)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "record.odin does not build: %v\n%s", err, string(stderr)) { return }

	listed := strings.builder_make(context.temp_allocator)
	for root in ([]string{"base", "bench", "compiler", "core", "examples", "tests"}) { list_sources(t, root, &listed) }
	TUTORIALS :: COMPARE_DIR + "/tutorials"
	write_tutorials(t, TUTORIALS)
	list_sources(t, TUTORIALS, &listed)
	if os.get_env("LOKE_TEST_FULL", context.temp_allocator) != "" {
		_ = mutants_option()
		list_sources(t, COMPARE_DIR + "/mutants", &listed)
	}
	LIST :: COMPARE_DIR + "/broken.txt"
	ensure(os.write_entire_file(LIST, listed.buf[:]) == nil)
	recorded: [2]string
	for program, at in ([2]string{theirs, ours}) {
		ran, stdout, said, run_err := exec(os.Process_Desc{command = []string{program, LIST}}, context.temp_allocator)
		testing.expectf(t, run_err == nil && ran.exit_code == 0, "%s exits %d\n%s", program, ran.exit_code, string(said))
		recorded[at] = string(stdout)
	}
	for kind in ([3]string{"\n  correction ", "\ndoc ", "\ncomment "}) {
		found := strings.count(recorded[0], kind)
		testing.expectf(t, found > 100, "the sources give %d of %q", found, kind)
	}
	source: string
	for recorded[0] != recorded[1] {
		expected, more := strings.split_lines_iterator(&recorded[0])
		got, _ := strings.split_lines_iterator(&recorded[1])
		if strings.has_prefix(expected, "== ") { source = expected[3:] }
		if expected != got || !more {
			testing.expectf(t, false, "%s is recorded with:\n%s\nand not:\n%s", source, got, expected)
			return
		}
	}
}

// Lists the sources in `directory` and below it, one to a line, but for those of an earlier run.
@(private = "file")
list_sources :: proc(t: ^testing.T, directory: string, listed: ^strings.Builder) {
	entries, err := os.read_all_directory_by_path(directory, context.temp_allocator)
	testing.expectf(t, err == nil, "%s cannot be listed: %v", directory, err)
	for entry in entries {
		path := fmt.tprintf("%s/%s", directory, entry.name)
		if entry.type == .Directory {
			if path != TMP { list_sources(t, path, listed) }
		} else if filepath.ext(path) == ".loke" {
			fmt.sbprintln(listed, path)
		}
	}
}

// The compiler at `built` makes the executable that `lokec` does, of each program of the thin
// slice and of hello world, compiles the runtime beside it once, and answers each command line as
// `lokec` does.
@(private = "file")
builds_as_lokec :: proc(t: ^testing.T, built: string) {
	INSTALLED :: COMPARE_DIR + "/installed"
	remove_tree(INSTALLED)
	ensure(os.make_directory(INSTALLED) == nil && os.make_directory(INSTALLED + "/runtime") == nil)
	other := launch_path(INSTALLED + "/lokec.exe")
	ensure(os.copy_file(other, built) == nil)
	// A report names the runtime, so the two share it.
	beside := launch_path(INSTALLED + "/odin-lokec.exe")
	ensure(os.copy_file(beside, compiler_path()) == nil)
	runtime, _ := filepath.glob("runtime/*.[ch]", context.temp_allocator)
	for source in runtime {
		ensure(os.copy_file(fmt.tprintf("%s/runtime/%s", INSTALLED, filepath.base(source)), source) == nil, source)
	}

	// One name for all, since a Linux executable has that of its module in it.
	EXE :: INSTALLED + "/program.exe"
	build :: proc(t: ^testing.T, compiler, source: string) -> (executable: []byte) {
		// One that says it built and did not would leave the other's.
		os.remove(EXE)
		command := []string{compiler, source, "-collection", "base=base", "-collection", "core=core", "-o", EXE}
		state, _, said, err := exec(os.Process_Desc{command = command}, context.temp_allocator)
		testing.expectf(t, err == nil && state.exit_code == 0, "%s does not build %s: %d\n%s", compiler, source, state.exit_code, string(said))
		executable, _ = os.read_entire_file(EXE, context.temp_allocator)
		return
	}
	programs, _ := filepath.glob("tests/run/thin_slice*.loke", context.temp_allocator)
	for source in programs {
		theirs := build(t, compiler_path(), source)
		ours := build(t, other, source)
		testing.expectf(t, len(ours) > 0 && string(ours) == string(theirs), "%s is another executable", source)
		state, printed, _, err := exec(os.Process_Desc{command = []string{launch_path(EXE)}}, context.temp_allocator)
		expected, _ := os.read_entire_file(fmt.tprintf("tests/run/%s.expected", filepath.stem(source)), context.temp_allocator)
		testing.expectf(
			t, err == nil && state.exit_code == 0 && normalise(string(printed)) == normalise(string(expected)), "%s exits %d and prints:\n%s",
			source, state.exit_code, string(printed),
		)
	}
	testing.expect(t, len(programs) > 0)
	build(t, other, "examples/hello.loke")
	greeted, printed, _, _ := exec(os.Process_Desc{command = []string{launch_path(EXE)}}, context.temp_allocator)
	testing.expectf(
		t, greeted.exit_code == 0 && strings.trim_space(string(printed)) == "The answer is 42", "hello world exits %d and prints:\n%s",
		greeted.exit_code, string(printed),
	)

	sets, _ := filepath.glob(INSTALLED + "/runtime/prebuilt/*", context.temp_allocator)
	if testing.expectf(t, len(sets) == 1, "the runtime was compiled more than once, or not kept: %v", sets) {
		testing.expectf(t, os.exists(fmt.tprintf("%s/build-inputs.txt", sets[0])), "%s is no set of objects", sets[0])
		for source in runtime {
			if filepath.ext(source) != ".c" { continue }
			object := fmt.tprintf("%s/%s.o", sets[0], filepath.stem(source))
			testing.expectf(t, os.exists(object), "%s was not kept", object)
		}
	}
	answers_as_lokec(t, {beside, other}, INSTALLED + "/work \u00e5")
}

// The two `compilers` print the same for each command line, exit alike, and leave the same files in
// `directory`, which is empty but for a few sources: with each option that has a part in the build, for
// names of every kind, and where the command line, a tool, or an input is wrong.
@(private = "file")
answers_as_lokec :: proc(t: ^testing.T, compilers: [2]string, directory: string) {
	Case :: struct { exits: int, arguments: []string, env: string }
	IMPORTS :: "package main;\nforeign import given \"%s\";\nmain :: proc() {{ }}\n"
	absent := fmt.tprintf("LOKE_CLANG=%s", absolute(TMP + "/no-such-clang.exe"))
	cases := make([dynamic]Case, context.temp_allocator)
	append(&cases, ..[]Case {
		{0, {"hello.loke"}, ""}, {0, {"a b/bl\u00e5.loke", "-keep-temps"}, ""}, {0, {"a b"}, ""}, {0, {"hello.loke", "-o", "a b/x y.exe"}, ""},
		{0, {"hello.loke", "-opt=speed"}, ""}, {0, {"hello.loke", "-opt=minimal", "-panic=abort"}, ""}, {0, {"hello.loke", "-cpu=x86-64-v2"}, ""},
		{0, {"hello.loke", "-build-mode=obj"}, ""}, {0, {"hello.loke", "-build-mode=obj", "-cpu=x86-64-v3", "-opt=size", "-keep-temps"}, ""},
		{0, {"hello.loke", "-emit-ll", "-o", "x.exe", "-cpu=x86-64-v3", "-panic=abort"}, ""}, {0, {"hello.loke", "-check"}, ""},
		{0, {"hello.loke", "-o", "x.ll"}, ""}, {0, {"hello.loke", "-runtime=../runtime"}, ""}, {0, {"system.loke"}, ""}, {0, {"windowed.loke"}, ""},
		{2, {"hello.loke", "-o", "none/a.exe"}, ""}, {2, {"hello.loke", "-o", "hello.loke"}, ""}, {2, {"hello.loke", "-runtime=none"}, ""},
		{2, {"missing.loke"}, ""}, {2, {"rooted.loke"}, ""}, {2, {"assembly.loke", "-build-mode=obj"}, ""}, {2, {"assembly.loke"}, "LOKE_NASM=no-such-nasm"},
		{2, {"hello.loke"}, absent}, {2, {"hello.loke", "-build-mode=obj"}, absent}, {0, {"-print-toolchain"}, absent},
		{0, {"-print-toolchain", "-cpu=x86-64-v3"}, ""}, {0, {"hello.loke", "-help"}, ""}, {2, {}, ""},
		{2, {"hello.loke", "-target=linux-amd64" when ODIN_OS == .Windows else "-target=windows-amd64"}, ""}, {2, {"hello.loke", "-api"}, ""},
		{2, {"hello.loke", "-parse-only", "-emit-ll"}, ""}, {2, {"hello.loke", "-runtime="}, ""}, {2, {"hello.loke", "-o"}, ""}, {2, {"hello.loke", "-collection"}, ""},
		{2, {"hello.loke", "-cpu=native"}, ""}, {2, {"hello.loke", "-copy-cost=18446744073709551616"}, ""}, {2, {"hello.loke", "-test-jobs=2"}, ""},
		{2, {"hello.loke", "-test", "-build-mode=exe"}, ""}, {2, {"hello.loke", "-chekc"}, ""}, {2, {"hello.loke", "-O2"}, ""}, {2, {"hello.loke", "-x"}, ""},
		{2, {"hello.loke", "system.loke"}, ""}, {2, {"run", "hello.loke"}, ""},
	})
	nasm := os.get_env("LOKE_NASM", context.temp_allocator)
	if _, _, _, err := exec(os.Process_Desc{command = []string{nasm if nasm != "" else "nasm", "-v"}}, context.temp_allocator); err == nil {
		append(&cases, Case{0, {"assembly.loke", "-keep-temps"}, ""}, Case{0, {"assembly.loke"}, ""})
	} else {
		skipped_capability(t, "no nasm, so no build of the compiler in Loke assembles")
	}
	hello, _ := os.read_entire_file("examples/hello.loke", context.temp_allocator)
	helper, _ := os.read_entire_file("tests/obj/helper.asm", context.temp_allocator)
	sources := [?]struct { name, text: string } {
		{"hello.loke", string(hello)}, {"a b/bl\u00e5.loke", string(hello)}, {"helper.asm", string(helper)},
		{"missing.loke", fmt.tprintf(IMPORTS, "a b/none.lib")}, {"assembly.loke", fmt.tprintf(IMPORTS, "helper.asm")},
		{"rooted.loke", fmt.tprintf(IMPORTS, "/none/a.lib")}, {"windowed.loke", "@(subsystem=\"windows\")\npackage main;\nmain :: proc() { }\n"},
		{"system.loke", fmt.tprintf(IMPORTS, "system:user32.lib" when ODIN_OS == .Windows else "system:c")},
	}
	inherited, _ := os.environ(context.temp_allocator)
	for one in cases {
		said: [2]string
		for compiler, at in compilers {
			remove_tree(directory)
			for source in sources {
				path := join_path({directory, source.name}, context.temp_allocator)
				os.make_directory_all(filepath.dir(path))
				ensure(os.write_entire_file(path, transmute([]u8)source.text) == nil, path)
			}
			command := make([dynamic]string, context.temp_allocator)
			append(&command, compiler)
			if len(one.arguments) > 0 {
				for name in ([]string{"base", "core"}) { append(&command, fmt.tprintf("-collection:%s=%s", name, absolute(name))) }
			}
			append(&command, ..one.arguments)
			state, printed, errors, err := exec(
				os.Process_Desc{command = command[:], working_dir = directory, env = append_env(inherited, one.env) if one.env != "" else nil}, context.temp_allocator,
			)
			testing.expectf(t, err == nil && state.exit_code == one.exits, "%v exits %d\n%s", command, state.exit_code, string(errors))
			out := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&out, "exits %d and prints:\n%s\n%s", state.exit_code, string(printed), string(errors))
			describe_files(directory, &out)
			said[at] = strings.to_string(out)
		}
		testing.expectf(t, said[0] == said[1], "%v %s\n%s\nand not as `lokec`, which %s", one.arguments, one.env, said[1], said[0])
	}
}

// Writes the name and the digest of each file in `directory` and below it, but for the time that an
// object of Windows holds.
@(private = "file")
describe_files :: proc(directory: string, out: ^strings.Builder) {
	entries, _ := os.read_all_directory_by_path(directory, context.temp_allocator)
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
	for entry in entries {
		path := join_path({directory, entry.name}, context.temp_allocator)
		if entry.type == .Directory {
			describe_files(path, out)
			continue
		}
		data, _ := os.read_entire_file(path, context.temp_allocator)
		if ODIN_OS == .Windows && filepath.ext(path) == ".obj" && len(data) > 8 { slice.zero(data[4:8]) }
		fmt.sbprintfln(out, "%s: %d bytes, %x", path, len(data), hash.fnv64a(data))
	}
}

// The driver's line `tokens: 3 of 120 not ported`, which it leaves out where that is none, or
// `checked dumps: 3 of 120 entries not ported`.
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
		t, driver, altered, "altered-runs",
		{"-phases=syntax,format,check,emit,settings", "-only=tests/run/m3_eval.loke"}, env[:],
	)
	testing.expectf(t, exit_code == 1, "exited %d", exit_code)
	kinds := []string{"tokens stdout", "tree stderr", "parse status", "format .loke", "format check stdout", "check stdout", "emit .ll", "emit -g files", "emit combined files"}
	for kind in kinds {
		testing.expectf(t, strings.contains(output, fmt.tprintf("%s differs for 1 cases", kind)), "no difference in %q", kind)
	}
	testing.expectf(t, strings.contains(output, fmt.tprintf(", %d differences", len(kinds))), "not exactly the changes made:\n%s", output)

	lacking := []struct { what: string, options: []string, exit_code: int, summary: string } {
		{"run", {"-phases=api", "-only=tests/api"}, 0, " 1 not ported, 0 differences"},
		{"run", {"-phases=syntax", "-only=tests/run/m3_eval.loke"}, 1, " 3 not ported, 3 differences"},
		// A panic may exit with the status of a run that is not ported.
		{"crash", {"-phases=check", "-only=tests/run/m3_eval.loke"}, 1, " 0 not ported, 3 differences"},
		{"declaration", {"-phases=check", "-only=tests/run/m3_eval.loke"}, 0, "checked dumps: 1 of "},
		{"silently", {"-phases=check", "-only=tests/run/m3_eval.loke"}, 1, " 0 not ported, 1 differences"},
	}
	append(&env, "")
	for run in lacking {
		env[len(env) - 1] = fmt.tprintf("LOKE_ALTERED_LACKS=%s", run.what)
		exit_code, output = compare(t, driver, altered, "altered-runs", run.options, env[:])
		testing.expectf(t, exit_code == run.exit_code && strings.contains(output, run.summary), "%v:\n%s", run.options, output)
	}
}
