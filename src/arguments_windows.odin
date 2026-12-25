package lokec

import win "core:sys/windows"

// The program's arguments as UTF-8, without its own name. Odin's `os.args` holds
// what the C runtime converted to the ANSI code page, which has no spelling for most
// file names. The caller owns the strings and the slice.
command_line_arguments :: proc() -> []string {
	count: i32
	wide := win.CommandLineToArgvW(win.GetCommandLineW(), &count)
	if wide == nil || count < 1 {
		return nil
	}
	defer win.LocalFree(wide)
	out := make([]string, count - 1)
	for &argument, index in out {
		argument, _ = win.wstring_to_utf8(wide[index + 1], -1, context.allocator)
	}
	return out
}
