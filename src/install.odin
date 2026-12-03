// The runtime and the `base`/`core` roots ship beside the compiler, so they
// resolve from its own path rather than the working directory.
package lokec

import "core:os"

// The directory that holds the compiler and the components bundled beside it
// (`runtime`, `base`, `core`), or "" when the platform cannot say where the
// compiler is. In the temporary allocator.
install_dir :: proc() -> string {
	return os.get_executable_directory(context.temp_allocator) or_else ""
}

// A component bundled beside the compiler, or "" as for `install_dir`. In the
// temporary allocator.
install_component :: proc(name: string) -> string {
	dir := install_dir()
	return "" if dir == "" else join_path({dir, name}, context.temp_allocator)
}
