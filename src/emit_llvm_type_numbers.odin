// The numbers in the names LLVM knows types by, and the definitions of those a
// module uses.
//
// Part of the textual LLVM backend; see compiler-architecture.md.
package lokec

import "core:fmt"
import "core:strconv"
import "core:strings"

// Stands for the number of `type` in a name until the module is finished: two
// types may be spelled alike, and a `Type_Id` follows the order the checker met
// types in. `llvm_safe` escapes a `$` as itself and two digits, so no other name
// has this in it.
@(private)
type_tag :: proc(type: Type_Id) -> string {
	return fmt.aprintf("%s%d", TYPE_TAG, u32(type))
}

@(private = "file")
TYPE_TAG :: "$T"

@(private = "file")
Type_Numbers :: struct {
	e:       ^Emitter,
	numbers: map[Type_Id]int,
	next:    int,
	// The types named as LLVM types, in the order they were met, each of which
	// is defined.
	defined: [dynamic]Type_Id,
	listed:  map[Type_Id]bool,
	// The numbers a link name of the program holds, which no type is given.
	taken:   map[int]bool,
}

// The module of `preamble` and `code`, with the definitions of the LLVM types it
// names between them and every `type_tag` replaced by a number: from 0, in the
// order `code` names the types and then the order their definitions do. So the
// module says nothing of the compiler's own ids.
@(private)
number_types :: proc(e: ^Emitter, preamble, code: string) -> string {
	n := Type_Numbers{e = e}
	reserve_link_numbers(&n)
	numbered := strings.builder_make(0, len(code))
	write_numbered(&n, &numbered, code)
	definitions: strings.Builder
	for index := 0; index < len(n.defined); index += 1 {
		write_numbered(&n, &definitions, struct_definition(e, n.defined[index]))
	}
	return strings.concatenate({preamble, strings.to_string(definitions), "\n", strings.to_string(numbered)})
}

// `reserve_link_names`, for the names a number completes.
@(private = "file")
reserve_link_numbers :: proc(n: ^Type_Numbers) {
	for sym in n.e.c.symbols {
		if sym == nil || !strings.has_prefix(strings.trim_prefix(sym.link_name, "."), "loke.") {
			continue
		}
		name := sym.link_name
		for part in strings.split_iterator(&name, ".") {
			if number, is_number := strconv.parse_int(part, 10); is_number {
				n.taken[number] = true
			}
		}
	}
}

@(private = "file")
write_numbered :: proc(n: ^Type_Numbers, out: ^strings.Builder, text: string) {
	kept := 0
	// What the name being read starts with: `%` for a type's or a local's.
	sigil: u8
	for at := 0; at < len(text); at += 1 {
		switch text[at] {
		case '"':
			at = closing_quote(text, at)
		case '%', '@':
			sigil = text[at]
		case '$':
			if !strings.has_prefix(text[at:], TYPE_TAG) {
				continue
			}
			lo := at + len(TYPE_TAG)
			hi := lo
			for hi < len(text) && text[hi] >= '0' && text[hi] <= '9' {
				hi += 1
			}
			id, _ := strconv.parse_uint(text[lo:hi], 10)
			strings.write_string(out, text[kept:at])
			strings.write_int(out, type_number(n, Type_Id(id), defines = sigil == '%'))
			kept, at = hi, hi - 1
		}
	}
	strings.write_string(out, text[kept:])
}

@(private = "file")
type_number :: proc(n: ^Type_Numbers, type: Type_Id, defines: bool) -> int {
	if defines && !n.listed[type] {
		n.listed[type] = true
		append(&n.defined, type)
	}
	if number, numbered := n.numbers[type]; numbered {
		return number
	}
	for n.taken[n.next] {
		n.next += 1
	}
	n.numbers[type] = n.next
	n.next += 1
	return n.next - 1
}
