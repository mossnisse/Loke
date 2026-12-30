package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// self-hosting.md "While there are two compilers": a change to a source that a
// ported phase uses fails until its digest is recorded, naming each such phase, and
// an unported phase's sources change freely. On a tree of its own, since no phase
// is ported yet.
@(test)
phase_manifest_names_the_ported_phases_a_change_reaches :: proc(t: ^testing.T) {
	root := fmt.tprintf("%s/phases", TMP)
	os.make_directory(TMP)
	remove_tree(root)
	defer remove_tree(root)
	if !testing.expect(t, os.make_directory_all(fmt.tprintf("%s/src", root)) == nil) { return }
	write :: proc(t: ^testing.T, root, name, text: string) {
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/src/%s", root, name), transmute([]u8)text) == nil)
	}
	expect :: proc(t: ^testing.T, root: string, step: string, fragments: ..string, update := false) {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "check-phases.ps1", "-Root", absolute(root))
		if update { append(&command, "-Update") }
		state, stdout, stderr, err := exec(os.Process_Desc{command = command[:]}, context.temp_allocator)
		if !testing.expectf(t, err == nil, "%s: cannot run check-phases.ps1", step) { return }
		testing.expectf(t, (state.exit_code == 0) == (len(fragments) == 0), "%s: exited %d\n%s%s", step, state.exit_code, string(stdout), string(stderr))
		for fragment in fragments {
			testing.expectf(t, strings.contains(string(stdout), fragment), "%s: no %q in\n%s", step, fragment, string(stdout))
		}
	}
	write(t, root, "shared.odin", "package lokec\nshared :: 1\n")
	write(t, root, "solver.odin", "package lokec\nsolver :: 1\n")
	write(t, root, "phases.txt", "ported syntax check\nsrc/shared.odin - syntax check borrow\nsrc/solver.odin - borrow\n")
	expect(t, root, "unrecorded", "src/shared.odin: changed since it was ported; the ported phases that use it: syntax, check")
	expect(t, root, "record", update = true)
	expect(t, root, "recorded")
	// A checkout with other line endings is the same source.
	write(t, root, "shared.odin", "package lokec\r\nshared :: 1\r\n")
	write(t, root, "solver.odin", "package lokec\nsolver :: 2\n")
	expect(t, root, "unported change")
	write(t, root, "shared.odin", "package lokec\nshared :: 2\n")
	expect(t, root, "edited", "src/shared.odin: changed since it was ported; the ported phases that use it: syntax, check")
	expect(t, root, "update", update = true)
	expect(t, root, "updated")
	write(t, root, "new.odin", "package lokec\n")
	expect(t, root, "unassigned", "src/new.odin: src/phases.txt assigns it to no phase")
}
