// Artifact writing, clang/NASM invocation, foreign link inputs, and host
// discovery.
//
// Part of the textual LLVM backend; see compiler-architecture.md.
package lokec

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "subprocess"

// How the host is told to install Clang.
@(private = "file")
CLANG_MISSING :: "cannot run `%s`: install LLVM (`winget install LLVM.LLVM`) or set LOKE_CLANG" when ODIN_OS == .Windows else "cannot run `%s`: install Clang 18 or later and lld, or set LOKE_CLANG"

Emission_Options :: struct {
	output:      string,
	emit_ll:     bool,
	keep_temps:  bool,
	runtime_dir: string,
}

// -------------------------------------------------------------- artifacts --

// What a build to `x.exe` may also write beside it, each named `x` with its
// extension: the module, and with `-g` on Windows the debugger's rules and the
// linker's program database.
Artifact_Sibling :: enum { Module, Natvis, Pdb }

ARTIFACT_SIBLINGS :: [Artifact_Sibling]string{.Module = ".ll", .Natvis = ".natvis", .Pdb = ".pdb"}

emit_package :: proc(c: ^Compiler, opts: Emission_Options) -> int {
	context.allocator = virtual.arena_allocator(&c.emission_arena)
	module, generated := emit_llvm_module(c)
	if !generated {
		// compiler-guide.md "Inspecting a compilation": a source diagnostic is 1.
		return c.backend_failed ? 2 : 1
	}
	ll_path := replace_ext(opts.output, ARTIFACT_SIBLINGS[.Module])
	if !write_artifact(c, ll_path, module) {
		return 2
	}
	if opts.emit_ll {
		fmt.printfln("wrote %s", ll_path)
		return 0
	}
	// A temporary may name the requested artifact, in another case where the
	// host ignores it.
	defer if !opts.keep_temps && !same_spelling(ll_path, opts.output) {
		os.remove(ll_path)
	}

	if c.build_mode == .Obj {
		return compile_object(c, ll_path, opts.output)
	}
	natvis_path := ""
	if c.natvis != "" {
		natvis_path = replace_ext(opts.output, ARTIFACT_SIBLINGS[.Natvis])
		// The linker reads the rules while it writes the executable, and MSVC
		// 14.51's cannot open one file as both (LNK1104): `-o x.natvis` moves
		// them aside.
		if same_spelling(natvis_path, opts.output) {
			natvis_path = strings.concatenate({opts.output, ".natvis"})
		}
		if !write_artifact(c, natvis_path, c.natvis) {
			return 2
		}
	}
	defer if !opts.keep_temps && natvis_path != "" {
		os.remove(natvis_path)
	}
	return link(c, ll_path, natvis_path, opts.output, opts)
}

@(private)
write_artifact :: proc(c: ^Compiler, path, text: string) -> bool {
	if os.write_entire_file(path, transmute([]u8)text) != nil {
		errorf(c, NO_SPAN, "L0401", "cannot write `%s`", path)
		if dir := path_dir(path, context.temp_allocator); !os.is_dir(dir) {
			add_notef(c, NO_SPAN, "there is no directory `%s`", dir)
		}
		return false
	}
	return true
}

// design.md "Build modes": one relocatable object, with runtime and foreign
// references left for the C host's final link. Assembly can't ride along.
@(private = "file")
compile_object :: proc(c: ^Compiler, ll_path: string, obj_path: string) -> int {
	for imp in foreign_imports(c) {
		if assembler := assembler_for(imp.path, c.target); assembler != "" {
			errorf(
				c, imp.span, "L0603",
				"an object build cannot assemble `%s`; the final consumer must assemble it with `%s` and link the result",
				imp.path, assembler,
			)
			return 2
		}
	}

	clang := find_clang()
	command := make([dynamic]string)
	append(&command, clang, "-c", ll_path, "-o", obj_path)
	append_codegen_flags(&command, c.target, c.opt_mode)
	append(&command, "-Wno-override-module")
	state, _, stderr, err := subprocess.run(os.Process_Desc{command = command[:]}, context.allocator)
	if err != nil {
		errorf(c, NO_SPAN, "L0402", CLANG_MISSING, clang)
		return 2
	}
	if state.exit_code != 0 {
		errorf(c, NO_SPAN, "L0403", "`%s -c` failed:\n%s", clang, string(stderr))
		return 2
	}
	return 0
}

// Compiles the module and links it with the runtime, from its prebuilt objects
// or, without them, its sources. Outside a developer prompt clang cannot find the
// MSVC toolset, so its headers and libraries are located here. A module that is not
// the `program`, the layout probe, calls nothing foreign, has no debug information,
// and is a console program.
@(private)
link :: proc(c: ^Compiler, ll_path, natvis_path, exe_path: string, opts: Emission_Options, program := true) -> int {
	clang := find_clang()

	// `-runtime=<dir>` replaces the bundled directory outright.
	custom_runtime := opts.runtime_dir != ""
	runtime_dir := custom_runtime ? opts.runtime_dir : install_component("runtime")
	sources, listing := runtime_sources(runtime_dir)
	if len(sources) == 0 {
		// Asked of the listing: on Linux, `os.is_dir` opens the directory, so
		// one this account may not read would seem not to exist.
		reason := "the directory holds no `.c` files"
		if listing == .Not_Exist {
			reason = "the directory does not exist; pass `-runtime=<dir>`"
		} else if listing != nil {
			reason = fmt.tprintf("the directory cannot be listed: %s", os.error_string(listing))
		}
		errorf(c, NO_SPAN, "L0551", "no seed runtime sources in `%s`: %s", runtime_dir == "" ? "<unknown>" : runtime_dir, reason)
		return 2
	}

	foreign_inputs, assembly_temporaries: []string
	foreign_ok := true
	if program {
		foreign_inputs, assembly_temporaries, foreign_ok = collect_foreign_link_inputs(c, exe_path)
	}
	// Also covers inputs assembled before a later one failed.
	defer if !opts.keep_temps {
		for object in assembly_temporaries {
			os.remove(object)
		}
	}
	if !foreign_ok {
		return 2
	}

	// A missing header or library is left for clang to name.
	toolchain, _ := target_toolchain_flags(c.target)
	// A custom runtime directory is never written to.
	runtime_inputs, bitcode, prebuilt := sources, false, false
	if !custom_runtime {
		runtime_inputs, bitcode, prebuilt = runtime_link_inputs(clang, runtime_dir, sources, toolchain, c.target, c.opt_mode)
	}

	command := make([dynamic]string)
	append(&command, clang, ll_path, "-o", exe_path)
	append_codegen_flags(&command, c.target, c.opt_mode)
	// The module carries its own debug information; `-g` has the linker write
	// the PDB.
	if program && c.debug_info {
		append(&command, "-g")
	}
	// Both Windows linkers then hash the image where they would write the time,
	// so that one source gives one executable.
	if c.target.os == .Windows {
		append(&command, "-Xlinker", "/Brepro")
	}
	if natvis_path != "" {
		// Not `-Wl,`, which would split the path at a comma.
		append(&command, "-Xlinker", fmt.aprintf("/NATVIS:%s", natvis_path))
	}
	if bitcode {
		append(&command, "-flto", "-fuse-ld=lld", "-Xlinker", LTO_PARTITIONS[c.target.object_format])
	}
	// compiler-guide.md "Windowed programs": the CRT's own entry still starts the
	// process and calls the generated entry, so only the subsystem changes. A
	// test build stays a console program, whose report a terminal shows.
	if program && c.target.os == .Windows && c.build_mode == .Exe && root_subsystem(c) == .Windows {
		append(&command, "-Xlinker", "/SUBSYSTEM:WINDOWS", "-Xlinker", fmt.aprintf("/ENTRY:%sCRTStartup", c.target.entry_symbol))
	}
	// design.md "@(stack_size=N)": the reservation in the executable's header, a
	// test build's too, since its tests run the same code. Linux gives a program
	// the stack its limits say.
	if program && c.target.os == .Windows {
		if size, written := root_stack_size(c); written {
			append(&command, "-Xlinker", fmt.aprintf("/STACK:%d", size))
		}
	}
	append(&command, ..runtime_inputs)
	append(&command, ..foreign_inputs)
	// On Windows, clang adds the MSVC version it finds to the triple it is
	// given, so the module's, which has none, differs.
	append(&command, "-Wno-override-module")
	append(&command, ..target_link_flags(c.target))
	// Only the runtime's sources read its headers. Linking prebuilt objects,
	// clang would warn that `-I` went unused, ahead of a failed link's errors.
	if !prebuilt {
		append(&command, "-I", runtime_dir)
	}
	append(&command, ..toolchain)

	state, stdout, stderr, err := subprocess.run(
		os.Process_Desc{command = command[:]},
		context.allocator,
	)
	if err != nil {
		errorf(c, NO_SPAN, "L0402", CLANG_MISSING, clang)
		return 2
	}
	if state.exit_code != 0 {
		// Microsoft's linker reports on standard output; lld-link and clang, which
		// speaks after either, on standard error. Which linker clang runs for an
		// unoptimized build depends on its version.
		report := strings.concatenate({string(stdout), string(stderr)})
		// With nothing foreign linked, an undefined name is the runtime's fault.
		// Microsoft's linker, lld, and GNU ld word it as these do.
		if len(foreign_inputs) > 0 &&
		   (strings.contains(report, "unresolved external symbol") || strings.contains(report, "undefined symbol") ||
		    strings.contains(report, "undefined reference")) {
			errorf(c, NO_SPAN, "L0633", "a foreign link name was not found in any imported library:\n%s", report)
			return 2
		}
		errorf(c, NO_SPAN, "L0403", "`%s` failed (seed runtime: `%s`):\n%s", clang, runtime_dir, report)
		return 2
	}
	return 0
}

// Every `*.c` file in `dir`, sorted so one directory always gives one command.
// Listed rather than globbed: a `[` in the path would be read as glob syntax.
@(private = "file")
runtime_sources :: proc(dir: string) -> (sources: []string, err: os.Error) {
	entries := os.read_all_directory_by_path(dir, context.temp_allocator) or_return
	found := make([dynamic]string, 0, len(entries))
	for entry in entries {
		if strings.has_suffix(entry.name, ".c") {
			append(&found, join_path({dir, entry.name}))
		}
	}
	slice.sort(found[:])
	return found[:], nil
}

// What every clang command that generates code passes, the module's and the
// runtime's alike.
@(private)
append_codegen_flags :: proc(command: ^[dynamic]string, target: Target_Info, opt_mode: Opt_Mode) {
	append(command, OPT_CLANG_FLAGS[opt_mode])
	if opt_mode == .Speed {
		append(command, ..SPEED_CLANG_FLAGS)
	}
	append_target_flags(command, target)
}

// comments.md "`-opt=speed` unswitches loops": a checked index leaves a branch
// that does not vary in a loop behind one that does, which only unswitching
// removes, and Clang does that at `-O3` alone.
@(private = "file", rodata)
SPEED_CLANG_FLAGS := []string{"-mllvm", "-enable-nontrivial-unswitch"}

// The optimized module is split into this many parts for machine code, compiled at
// once: a third of a large program's build. The number is fixed, since it decides the
// executable's layout, which one source gives on every machine.
@(private = "file", rodata)
LTO_PARTITIONS := [Object_Format]string {
	.Coff = "/opt:lldltopartitions=8",
	.Elf  = "--lto-partitions=8",
}

// `-Ofast` is deliberately absent: it changes floating-point semantics.
@(private = "file", rodata)
OPT_CLANG_FLAGS := [Opt_Mode]string {
	.None       = "-O0",
	.Minimal    = "-O1",
	.Size       = "-Os",
	.Speed      = "-O2",
	.Aggressive = "-O3",
}

// So the module, the runtime, and a C host compiling the runtime cannot disagree
// on the target or the instruction set. `-ffp-contract=off` is not a default:
// for C, clang's is `on`, which fuses `a*b + c` within an expression, and for
// IR input the option still sets the backend's fusion mode (design.md
// "Floating-point operators").
@(private = "file")
append_target_flags :: proc(command: ^[dynamic]string, target: Target_Info) {
	append(command, strings.concatenate({"--target=", target.triple}, context.temp_allocator))
	append(command, strings.concatenate({"-march=", cpu_level_name(target.cpu)}, context.temp_allocator))
	append(command, "-ffp-contract=off")
}

// --------------------------------------------------------- foreign inputs --

// design.md "Foreign system": the command an assembly import needs, or "" for a
// library. clang assembles `.s`/`.S` itself during the link.
@(private = "file")
assembler_for :: proc(path: string, target: Target_Info) -> string {
	switch strings.to_lower(filepath.ext(path)) {
	case ".asm":
		return fmt.tprintf("nasm -f %s", NASM_FORMATS[target.object_format])
	case ".s":
		return "clang -c"
	}
	return ""
}

@(private = "file")
foreign_imports :: proc(c: ^Compiler) -> []^Item_Foreign_Import {
	out := make([dynamic]^Item_Foreign_Import)
	order := package_order(c)
	for id in order {
		for file in package_of(c, id).files {
			for item in file.active_items {
				if imp, is_imp := item.(^Item_Foreign_Import); is_imp {
					append(&out, imp)
				}
			}
		}
	}
	return out[:]
}

// design.md "Foreign system": deduplicated link inputs. `system:name` becomes
// `-lname`, a relative path resolves against the importing file, and `.asm` is
// assembled first; those objects also come back as temporaries.
@(private = "file")
collect_foreign_link_inputs :: proc(
	c: ^Compiler,
	exe_path: string,
) -> (
	inputs: []string,
	temporaries: []string,
	ok: bool,
) {
	out := make([dynamic]string)
	objects := make([dynamic]string)
	seen := make(map[string]bool)
	ok = true
	// The checker rejected a path that names nothing (`L0756`).
	for imp in foreign_imports(c) {
		if name, is_system := system_library_name(imp.path); is_system {
			flag := fmt.aprintf("-l%s", name)
			if !seen[flag] {
				seen[flag] = true
				append(&out, flag)
			}
			continue
		}
		dir := path_dir(c.sources[imp.span.file].path)
		resolved := filepath.is_abs(imp.path) ? imp.path : join_path({dir, imp.path})
		// One file in any spelling the host takes for it is one link input.
		input_key := strings.concatenate({"file:", dir_key(filepath.clean(resolved) or_else resolved)})
		if seen[input_key] {
			continue
		}
		seen[input_key] = true
		if !os.is_file(resolved) {
			errorf(c, imp.span, "L0631", "cannot find the foreign import `%s`", resolved)
			ok = false
			continue
		}
		if strings.equal_fold(filepath.ext(resolved), ".asm") {
			if obj, assembled := assemble_nasm(c, resolved, exe_path, imp.span); assembled {
				append(&out, obj)
				append(&objects, obj)
			} else {
				ok = false
			}
			continue
		}
		// Only a COFF input names the C runtime it was compiled for.
		if c.target.object_format == .Coff {
			warn_foreign_crt(c, imp, resolved)
		}
		append(&out, resolved)
	}
	return out[:], objects[:], ok
}

// compiler-guide.md "C runtime": an executable links the static C runtime, and
// neither link.exe nor lld-link says when an input asks for another, so the
// program would quietly hold two. A `system:` library comes from the SDK or
// the toolset, which link the same one, and is not read.
@(private = "file")
warn_foreign_crt :: proc(c: ^Compiler, imp: ^Item_Foreign_Import, path: string) {
	// An input that cannot be read asks for nothing here; the linker names it.
	requested, archive := file_requested_crts(path)
	others := requested - {.Static}
	if others == {} {
		return
	}
	descriptions := make([dynamic]string, context.temp_allocator)
	for kind in others {
		append(&descriptions, CRT_DESCRIPTIONS[kind])
	}
	// The linker takes an archive's member only for a symbol it defines, so
	// those that ask for another runtime may go unused.
	warnf(
		c, imp.span, "L0755",
		"`%s` %s for %s, but the executable links %s, so the program would hold more than one C runtime%s",
		path, archive ? "holds objects compiled" : "was compiled",
		strings.join(descriptions[:], " and ", context.temp_allocator), CRT_DESCRIPTIONS[.Static],
		archive ? " if the linker takes those objects" : "",
	)
	add_notef(
		c, NO_SPAN,
		"link a build of the library compiled with `/MT`, or its DLL through the DLL's import library",
	)
}

@(private = "file")
assemble_nasm :: proc(c: ^Compiler, source, exe_path: string, span: Span) -> (obj: string, ok: bool) {
	nasm := os.get_env("LOKE_NASM", context.allocator)
	if nasm == "" {
		nasm = "nasm"
	}
	obj = assembly_object_path(source, exe_path, c.target)
	state, _, stderr, err := subprocess.run(
		os.Process_Desc{command = []string{nasm, "-f", NASM_FORMATS[c.target.object_format], source, "-o", obj}},
		context.allocator,
	)
	if err != nil {
		errorf(c, span, "L0632", "cannot assemble `%s`: install `nasm` on PATH or set LOKE_NASM", source)
		return "", false
	}
	if state.exit_code != 0 {
		errorf(c, span, "L0632", "`nasm` failed to assemble `%s`:\n%s", source, string(stderr))
		return "", false
	}
	return obj, true
}

// Hashing the path keeps two packages' `helper.asm` objects apart.
assembly_object_path :: proc(source, exe_path: string, target: Target_Info) -> string {
	name := fmt.aprintf("%s.%x%s", filepath.stem(source), path_digest(filepath.clean(source) or_else source), target.object_ext)
	return join_path({path_dir(exe_path), name})
}

// NASM's `-f` for an x86-64 object.
@(private = "file", rodata)
NASM_FORMATS := [Object_Format]string {
	.Coff = "win64",
	.Elf  = "elf64",
}

// -------------------------------------------------------------- discovery --

// `-print-toolchain`: one `flag=` line per word, in command order. The test
// harness reads this instead of repeating the discovery.
print_toolchain :: proc(target: Target_Info) -> int {
	context.allocator = context.temp_allocator
	clang := find_clang()
	// A bare `clang` is only known to exist once it runs.
	_, _, _, probe := subprocess.run(
		os.Process_Desc{command = []string{clang, "--version"}},
		context.allocator,
	)
	fmt.printfln("clang=%s", clang)
	if target.os == .Windows {
		fmt.printfln("msvc=%s", msvc_tools_dir())
	}
	fmt.printfln("lto=%s", links_runtime_bitcode(clang, .Speed, target) ? "yes" : "no")

	toolchain, complete := target_toolchain_flags(target)
	flags := make([dynamic]string)
	append_target_flags(&flags, target)
	append(&flags, ..toolchain)
	for flag in flags {
		fmt.printfln("flag=%s", flag)
	}
	for flag in target_link_flags(target) {
		fmt.printfln("link=%s", flag)
	}

	ready := probe == nil && complete
	fmt.printfln("ready=%s", ready ? "yes" : "no")
	return 0
}

// LOKE_CLANG, else where LLVM's Windows installer puts clang, else `clang` as
// PATH finds it. One found on PATH is named by where it is, so the lld beside it
// can be found (`links_runtime_bitcode`).
@(private)
find_clang :: proc() -> string {
	if configured := os.get_env("LOKE_CLANG", context.allocator); configured != "" {
		return on_path_or_bare(configured)
	}
	when ODIN_OS == .Windows {
		candidates := []string {
			`C:\Program Files\LLVM\bin\clang.exe`,
			`C:\Program Files (x86)\LLVM\bin\clang.exe`,
		}
		for candidate in candidates {
			if os.is_file(candidate) {
				return candidate
			}
		}
	}
	return on_path_or_bare("clang")
}

// Where PATH finds a program named without a directory, else the name as it is.
@(private = "file")
on_path_or_bare :: proc(name: string) -> string {
	found := filepath.base(name) == name ? find_on_path(name) : ""
	return found != "" ? found : name
}

// What a link for `target` adds to clang's defaults: the support library and
// system libraries the runtime calls into, which a C host's link of the
// runtime needs too (`-print-toolchain`'s `link=` lines). The MSVC CRT lacks
// the `f16` conversions, which compiler-rt has; on Linux, libgcc, which clang
// links by default, has them and the CPU detection, and the C library keeps
// its math and threads apart.
@(private)
target_link_flags :: proc(target: Target_Info) -> []string {
	return LINK_FLAGS[target.os]
}

@(private = "file", rodata)
LINK_FLAGS := [Target_Os][]string {
	.Windows = {"-rtlib=compiler-rt"},
	.Linux   = {"-lm", "-pthread"},
	.Darwin  = nil,
}

// What clang needs beyond its defaults to build for `target` here, and whether
// a link could find all of it. On Linux, clang finds the C library and its
// headers itself.
@(private)
target_toolchain_flags :: proc(target: Target_Info) -> (flags: []string, complete: bool) {
	switch target.os {
	case .Windows:
		return msvc_toolchain_flags()
	case .Linux:
		return nil, true
	case .Darwin:
	}
	return nil, false
}

// clang's options naming the MSVC toolset and Windows SDK found here, or none
// in a developer prompt, whose INCLUDE and LIB clang reads itself; complete
// when a link could find both. Named this way, clang takes headers and
// libraries from that one toolset and SDK, ignoring INCLUDE, LIB, and any
// Visual Studio it would find itself, and searches its own headers first:
// MSVC's `immintrin.h` ahead of clang's declares the `_mm_*` intrinsics as
// functions, which then fail to link. The SDK headers include `windows.h`, so
// `-print-toolchain`'s flags also compile a C host.
@(private = "file")
msvc_toolchain_flags :: proc() -> (flags: []string, complete: bool) {
	if os.get_env("INCLUDE", context.allocator) != "" && os.get_env("LIB", context.allocator) != "" {
		return nil, true
	}
	out := make([dynamic]string)
	tools := msvc_tools_dir()
	if tools != "" {
		append(&out, "-Xmicrosoft-visualc-tools-root", tools)
	}
	// `...\Windows Kits\10\Include\<version>`. A link needs `um`'s libraries,
	// kernel32 among them, which install with its headers.
	sdk := newest_containing(
		{`C:\Program Files (x86)\Windows Kits\10\Include\*`, `C:\Program Files\Windows Kits\10\Include\*`},
		"ucrt", "um",
	)
	if sdk != "" {
		append(&out, "-Xmicrosoft-windows-sdk-root", path_dir(path_dir(sdk)))
		append(&out, "-Xmicrosoft-windows-sdk-version", filepath.base(sdk))
	}
	return out[:], tools != "" && sdk != ""
}

// `...\VC\Tools\MSVC\<version>`. A toolset needs both headers and libraries:
// mixing one version's headers with another's libraries is worse than none.
@(private = "file")
msvc_tools_dir :: proc() -> string {
	return newest_containing(
		{`C:\Program Files\Microsoft Visual Studio\*\*\VC\Tools\MSVC\*`,
		 `C:\Program Files (x86)\Microsoft Visual Studio\*\*\VC\Tools\MSVC\*`},
		"include", `lib\x64`,
	)
}

// The match with the highest version, taken from its last path element, that
// holds every child directory.
// ponytail: a glob and a string compare instead of vswhere.exe; fine for real
// MSVC and SDK version numbers today.
newest_containing :: proc(patterns: []string, children: ..string) -> string {
	found := make([dynamic]string, context.temp_allocator)
	for pattern in patterns {
		if matches, err := filepath.glob(pattern, context.temp_allocator); err == nil {
			append(&found, ..matches)
		}
	}
	slice.sort_by(found[:], proc(a, b: string) -> bool {
		return filepath.base(a) > filepath.base(b)
	})
	candidates: for candidate in found {
		for child in children {
			if !os.is_dir(join_path({candidate, child}, context.temp_allocator)) {
				continue candidates
			}
		}
		return strings.clone(candidate)
	}
	return ""
}
