package lokec

import "core:strings"
import "core:testing"

@(private = "file")
REACHED :: `
Pair :: struct { left: int, right: int }
swap :: proc(pair: Pair) -> Pair { return Pair{pair.right, pair.left}; }
main :: proc() {
    pair := swap(Pair{1, 2});
    assert(pair.left == 2, "swapped");
}
`

// The module of `REACHED` is the same text with `beside` ahead of it, which nothing
// reaches, down to the number and the place of every constant.
@(private = "file")
expect_no_trace_of :: proc(t: ^testing.T, beside: string, loc := #caller_location) {
	context.allocator = context.temp_allocator
	alone, alone_ok := emitted_module(t, "package main;" + REACHED)
	both, both_ok := emitted_module(t, strings.concatenate({"package main;", beside, REACHED}))
	if !alone_ok || !both_ok {
		return
	}
	testing.expect(t, strings.contains(alone, "define internal %struct.Pair"), "`swap` is not written", loc = loc)
	testing.expectf(t, alone == both, "what nothing reaches changed the module\n%s\nto\n%s", alone, both, loc = loc)
}

@(test)
an_uncalled_procedure_leaves_no_trace :: proc(t: ^testing.T) {
	expect_no_trace_of(t, `
unused :: proc(pair: Pair) -> Pair {
    again := swap(swap(pair));
    assert(again.left == pair.left, "swapped twice");
    return also_unused(again);
}
also_unused :: proc(pair: Pair) -> Pair { return swap(pair); }`)
}

// Comparing two texts calls `memcmp`, which this export has another type for, so
// lowering `unused` would be an error (L0600).
@(test)
an_uncalled_procedure_is_not_written :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	module, ok := emitted_module(t, `package main;
@(export) memcmp :: proc "c" () -> i32 { return 1; }
unused :: proc(a, b: string_view) -> bool { return a == b; }
main :: proc() {}
`)
	testing.expect(t, ok && strings.contains(module, "define i32 @memcmp()"))
}

// Variables and format thunks are written whether or not anything names them. These
// take the message of `main`'s assertion and an overflow's after a text of their own.
@(test)
what_is_written_and_pruned_leaves_no_trace :: proc(t: ^testing.T) {
	expect_no_trace_of(t, `
texts: [3]string = [3]string{"unused", "swapped", "signed integer overflow"};
numbers: []int = []int{1, 2, 3};
LIMITS :: [2]int{10, 20};
limits: []int = LIMITS[:];
unused :: proc(pair: Pair) { assert(pair.left == 1, "unused pair", pair, texts[0]); }`)
}

// Bodies are in declaration order whatever order they were named in, each
// written once, and a body only a written body names is written too.
@(test)
called_procedures_are_written_in_declaration_order :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	module, ok := emitted_module(t, `package main;
first :: proc() -> int { return third() + 1; }
second :: proc() -> int { return 2; }
third :: proc() -> int { return 3; }
main :: proc() {
    assert(second() + first() + second() == 8);
}
`)
	if !ok {
		return
	}
	at := 0
	for name in ([]string{"first", "second", "third", "main"}) {
		define := strings.concatenate({"@loke.p.", name, "() uwtable"})
		testing.expectf(t, strings.count(module, define) == 1, "`%s` is written %d times", name, strings.count(module, define))
		found := strings.index(module, define)
		testing.expectf(t, found > at, "`%s` is out of order", name)
		at = found
	}
}
