package lokec

import "core:strings"
import "core:testing"

// The checked dump and the module of `path`, with every id the compiler gives a type, a
// symbol, or a name after the predeclared ones raised by `shift`.
@(private = "file")
shifted_output :: proc(t: ^testing.T, path: string, shift: int, debug_info: bool) -> string {
	config := session_test_config()
	config.debug_info = debug_info
	s: Compilation_Session
	defer destroy_session(&s)
	if !testing.expect(t, init_session(&s, config)) { return "" }
	for _ in 0 ..< shift {
		new_type(&s.compiler, {})
		new_symbol(&s.compiler, {})
		intern_identifier(&s.compiler, strings.concatenate({"$shift", s.compiler.identifier_names[len(s.compiler.identifier_names) - 1]}, context.temp_allocator))
	}
	checked := check_session(&s, path)
	dump := checked ? strings.clone(checked_dump(&s.compiler)) : ""
	defer delete(dump)
	module, emitted := emit_session_ir(&s)
	if !testing.expectf(t, checked && emitted, "%s does not compile", path) { report(&s.compiler) }
	return strings.concatenate({dump, module, s.compiler.natvis})
}

// A compiler that meets types in another order has to be able to write the same
// module and the same dump (self-hosting.md "0. Groundwork"), so none of this one's ids may show.
@(test)
no_output_shows_the_compilers_ids :: proc(t: ^testing.T) {
	for path in ([]string{"examples/tour.loke", "examples/interpreter.loke", "examples/entities.loke", "tests/run/dyn_base_views.loke"}) {
		for debug_info in ([]bool{false, true}) {
			plain := shifted_output(t, path, 0, debug_info)
			defer delete(plain)
			shifted := shifted_output(t, path, 1000, debug_info)
			defer delete(shifted)
			at := 0
			for at < min(len(plain), len(shifted)) && plain[at] == shifted[at] { at += 1 }
			testing.expectf(t, plain == shifted, "%s, debug info %v: the ids show at\n%s\nand\n%s", path, debug_info,
			                plain[max(at - 80, 0):min(at + 80, len(plain))], shifted[max(at - 80, 0):min(at + 80, len(shifted))])
		}
	}
}
