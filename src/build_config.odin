// design.md "Build constants": the predeclared `LOKE_*` constants and their
// synthesized enum types.
package lokec

import "core:fmt"
import "core:reflect"
import "core:strings"

Opt_Mode :: enum {
	None,
	Minimal,
	Size,
	Speed,
	Aggressive,
}

Build_Mode :: enum {
	Exe,
	Obj,
	// design.md "Test procedures": an executable whose entry runs the root
	// package's tests.
	Test,
}

// compiler-guide.md "CPU levels": the instruction set a build may use. Each
// level adds to the one before it.
Cpu_Level :: enum u8 {
	X86_64,
	X86_64_V2,
	X86_64_V3,
}

// The `-cpu` spelling, which is also clang's `-march` name.
cpu_level_name :: proc(cpu: Cpu_Level) -> string {
	return CPU_LEVEL_NAMES[cpu]
}

@(private = "file", rodata)
CPU_LEVEL_NAMES := [Cpu_Level]string {
	.X86_64    = "x86-64",
	.X86_64_V2 = "x86-64-v2",
	.X86_64_V3 = "x86-64-v3",
}

parse_cpu_level :: proc(text: string) -> (Cpu_Level, bool) {
	for name, cpu in CPU_LEVEL_NAMES {
		if text == name {
			return cpu, true
		}
	}
	return .X86_64, false
}

// compiler-guide.md "CPU levels": whether the level has a fused multiply-add
// instruction.
cpu_has_fma :: proc(cpu: Cpu_Level) -> bool {
	return cpu == .X86_64_V3
}

// design.md "Build constants": the members of `LOKE_OS`, `LOKE_ARCH` and
// `LOKE_ENDIAN`, in their order.
Target_Os :: enum u8 {
	Windows,
	Linux,
	Darwin,
}

Target_Arch :: enum u8 {
	Amd64,
	Arm64,
}

Target_Endian :: enum u8 {
	Little,
	Big,
}

// How a C call passes its arguments and result (`abi_classify`).
C_Abi :: enum u8 {
	Win64,
	Sysv,
}

// What the link takes and what NASM writes (`NASM_FORMATS`).
Object_Format :: enum u8 {
	Coff,
	Elf,
}

// What a `-g` module asks its debugger to read: CodeView, which the linker
// puts in a PDB beside the executable, with the natvis rules it carries, or
// DWARF, which stays in the executable.
Debug_Format :: enum u8 {
	Codeview,
	Dwarf,
}

// The target a compilation is for, at the CPU level the driver selected.
// Checker, emitter and driver read the same record, so `int` cannot mean 64
// bits in one and 32 in another, and nothing else decides what the target is.
// The host is a separate matter: see `HOST_EXE_EXT` and `runs_on_host`.
Target_Info :: struct {
	// How a diagnostic names the target, e.g. "Windows x64".
	name:          string,
	triple:        string,
	// LLVM's own data layout for the triple, which the emitted module names
	// (`emit_target`). `max_align` and the sizes below are read from it by hand.
	data_layout:   string,
	os:            Target_Os,
	arch:          Target_Arch,
	endian:        Target_Endian,
	c_abi:         C_Abi,
	object_format: Object_Format,
	debug_format:  Debug_Format,
	// The symbol the C runtime calls, which an executable and a test build
	// define (`emit_entry`), and which no export may then take.
	entry_symbol:  string,
	// The extensions of an executable and of a relocatable object.
	exe_ext:       string,
	object_ext:    string,
	pointer_bits:  u16,
	int_bits:      u16,
	// The widest alignment a scalar takes. On x86-64 a 128-bit integer is
	// 16-aligned and nothing is wider, which is what LLVM's own data layout for
	// this triple says.
	max_align:     u16,
	// compiler-guide.md "CPU levels": the level the code generator may use. A
	// level changes no result: arithmetic is never contracted at any of them
	// (design.md "Floating-point operators").
	cpu:           Cpu_Level,
}

// compiler-guide.md "Targets": what `-target` names. A build is for the
// host's own target unless it names another, and only that one is supported.
Target_Id :: enum u8 {
	Windows_Amd64,
	Linux_Amd64,
}

// `-target`'s spellings, also the release bundles' platform names.
@(rodata)
TARGET_NAMES := [Target_Id]string {
	.Windows_Amd64 = "windows-amd64",
	.Linux_Amd64   = "linux-amd64",
}

HOST_TARGET :: Target_Id.Windows_Amd64 when ODIN_OS == .Windows else Target_Id.Linux_Amd64

// The target a build for `id` is compiled for, at the CPU level selected.
// compiler-guide.md "C runtime": `wmain` takes the arguments as UTF-16, `main`
// as the bytes the process was given.
target_info :: proc(id: Target_Id, cpu: Cpu_Level) -> Target_Info {
	target := Target_Info {
		pointer_bits = 64,
		int_bits     = 64,
		max_align    = 16,
		arch         = .Amd64,
		endian       = .Little,
		cpu          = cpu,
	}
	switch id {
	case .Windows_Amd64:
		target.name          = "Windows x64"
		target.triple        = "x86_64-pc-windows-msvc"
		target.data_layout   = "e-m:w-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
		target.os            = .Windows
		target.c_abi         = .Win64
		target.object_format = .Coff
		target.debug_format  = .Codeview
		target.entry_symbol  = "wmain"
		target.exe_ext       = ".exe"
		target.object_ext    = ".obj"
	case .Linux_Amd64:
		target.name          = "Linux x86-64"
		target.triple        = "x86_64-pc-linux-gnu"
		target.data_layout   = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
		target.os            = .Linux
		target.c_abi         = .Sysv
		target.object_format = .Elf
		target.debug_format  = .Dwarf
		target.entry_symbol  = "main"
		target.object_ext    = ".o"
	}
	return target
}

// What a build in `mode` writes, from its stem: `-o`'s default and a tree's
// test executables (`default_output_path`, `tree_output_path`).
artifact_extension :: proc(target: Target_Info, mode: Build_Mode) -> string {
	switch mode {
	case .Exe:  return target.exe_ext
	case .Obj:  return target.object_ext
	case .Test: return strings.concatenate({".test", target.exe_ext}, context.temp_allocator)
	}
	return target.exe_ext
}

// Whether a program built for `target` runs where the compiler does, so a
// test build or the layout probe can be run.
runs_on_host :: proc(target: Target_Info) -> bool {
	return target.os == HOST_OS && target.arch == HOST_ARCH
}

// compiler-guide.md "Targets": why the compiler running here cannot build for
// `id`, or "" when it can. Only the host's own target is supported, and
// asked before any tool runs or any file is written.
unsupported_target :: proc(id: Target_Id) -> string {
	if runs_on_host(target_info(id, .X86_64)) {
		return ""
	}
	host := fmt.tprintf("%v-%v", HOST_OS, HOST_ARCH)
	return fmt.tprintf(
		"cannot build for `%s` on this %s host: a build is only for the host's own target, `%s`",
		TARGET_NAMES[id], strings.to_lower(host, context.temp_allocator), TARGET_NAMES[HOST_TARGET],
	)
}

@(private = "file")
HOST_OS :: Target_Os.Windows when ODIN_OS == .Windows else Target_Os.Linux when ODIN_OS == .Linux else Target_Os.Darwin

@(private = "file")
HOST_ARCH :: Target_Arch.Amd64 when ODIN_ARCH == .amd64 else Target_Arch.Arm64

LOKE_VERSION_STRING :: "0.11.0"

// The revision this binary was built from, which `build-stamp.ps1` passes as
// `-define:LOKEC_REVISION=...`: `git describe` output, so `v0.9.0` at the tag
// and `v0.9.0-14-g01989c09-dirty` past it. A build at its release's own tag
// reads as the release alone; any other names its stamp, or says it has none, so
// a development build never passes for a release (compiler-guide.md "Inspecting
// a compilation"). `LOKE_VERSION` stays the release a program sees.
LOKEC_REVISION :: #config(LOKEC_REVISION, "")
VERSION_WITH_REVISION ::
	LOKE_VERSION_STRING when LOKEC_REVISION == "v" + LOKE_VERSION_STRING else
	LOKE_VERSION_STRING + " (unstamped)" when LOKEC_REVISION == "" else
	LOKE_VERSION_STRING + " (" + LOKEC_REVISION + ")"

// standard-library.md "Compiled log level". The member names are `core:log`'s own, and
// `Off` is last so `LOKE_LOG_LEVEL <= .Error` is false when logging is compiled
// out entirely.
Log_Level :: enum u8 {
	Debug,
	Info,
	Warning,
	Error,
	Off,
}

// A constant holding the member `synth_enum` numbered `index`.
@(private = "file")
enum_const :: proc(c: ^Compiler, type: Type_Id, index: int) -> Symbol {
	member := symbol_of(c, type_of(c, type).fields[index])
	return Symbol{kind = .Const, type = type, const_value = member.const_value}
}

// The target decides architecture, OS and endianness; the vendor is fixed. The
// enums take their member names from the driver's own, so the two lists
// cannot drift apart.
predeclare_build_config :: proc(c: ^Compiler) {
	define_universe(c, "LOKE_ARCH", enum_const(c, synth_enum(c, "Arch", reflect.enum_field_names(Target_Arch)), int(c.target.arch)))
	define_universe(c, "LOKE_OS", enum_const(c, synth_enum(c, "Os", reflect.enum_field_names(Target_Os)), int(c.target.os)))
	define_universe(c, "LOKE_ENDIAN", enum_const(c, synth_enum(c, "Endian", reflect.enum_field_names(Target_Endian)), int(c.target.endian)))
	define_universe(c, "LOKE_BUILD_MODE", enum_const(c, synth_enum(c, "Build_Mode", reflect.enum_field_names(Build_Mode)), int(c.build_mode)))
	define_universe(c, "LOKE_OPTIMIZATION_MODE", enum_const(c, synth_enum(c, "Optimization_Mode", reflect.enum_field_names(Opt_Mode)), int(c.opt_mode)))
	c.log_level_type = synth_enum(c, "log.Level", reflect.enum_field_names(Log_Level))
	define_universe(c, "LOKE_LOG_LEVEL", enum_const(c, c.log_level_type, int(c.log_level)))
	define_universe(c, "LOKE_VENDOR", enum_const(c, synth_enum(c, "Vendor", {"Loke"}), 0))
	define_universe(c, "LOKE_DEBUG", Symbol {
		kind        = .Const,
		type        = TYPE_UNTYPED_BOOL,
		const_value = bool_const(c.debug),
	})
	define_universe(c, "LOKE_VERSION", Symbol {
		kind        = .Const,
		type        = TYPE_UNTYPED_STRING,
		const_value = Const_Value{kind = .String, text = LOKE_VERSION_STRING},
	})
}

@(private)
seed_defines :: proc(c: ^Compiler, defines: []string) {
	c.defines = make(map[string]Const_Value, len(defines), c.semantic_allocator)
	for entry in defines {
		split := strings.index_byte(entry, '=')
		if split <= 0 {
			errorf(c, NO_SPAN, "L0388", "`-define:%s` needs the form NAME=VALUE", entry)
			continue
		}
		name := entry[:split]
		text := entry[split + 1:]
		if !identifier_spelling(name) {
			errorf(c, NO_SPAN, "L0388", "`%s` is not a valid configuration name", name)
			continue
		}
		// `build_config(if, 0)` cannot be written, so the value could never be
		// read; a contextual keyword such as `where` is still a name there.
		if reserved_word_kind(name) != .Ident {
			errorf(c, NO_SPAN, "L0388", "`%s` is a keyword, so it cannot name a configuration value", name)
			continue
		}
		if _, duplicate := c.defines[name]; duplicate {
			errorf(c, NO_SPAN, "L0388", "`%s` is defined more than once", name)
			continue
		}
		switch text {
		case "true", "false":
			c.defines[name] = bool_const(text == "true")
		case:
			if value, ok := bi_parse_int_literal(c, text); ok {
				c.defines[name] = integer_const(value)
			} else {
				c.defines[name] = Const_Value{kind = .String, text = text}
			}
		}
	}
}
