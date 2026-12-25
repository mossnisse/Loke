package lokec

import "core:os"
import "core:slice"
import "core:strings"

// The program's arguments, without its own name. The caller owns the strings and the
// slice, as on Windows.
command_line_arguments :: proc() -> []string {
	return slice.mapper(os.args[1:], proc(argument: string) -> string { return strings.clone(argument) })
}
