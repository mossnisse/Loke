// The numbers in the names of a module's types, constants, and thunks, and the
// definitions of the types it uses.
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

// Stands for the number in the name of a new global of its own, such as a text, until
// the module is finished: what was written and then pruned takes none.
@(private)
value_tag :: proc(e: ^Emitter) -> string {
	e.value_tags += 1
	return fmt.aprintf("%s%d", VALUE_TAG, e.value_tags)
}

@(private = "file")
VALUE_TAG :: "$N"

// The numbers given for the tags of one kind, and the lowest that may be free.
@(private = "file")
Numbers :: struct {
	given: map[int]int,
	next:  int,
}

@(private = "file")
Numbering :: struct {
	e:       ^Emitter,
	types:   Numbers,
	values:  Numbers,
	// The types named as LLVM types, in the order they were met, each of which
	// is defined.
	defined: [dynamic]Type_Id,
	listed:  map[Type_Id]bool,
	// The numbers a link name of the program holds, which no tag is given.
	taken:   map[int]bool,
}

// The module of `preamble` and `code`, with the definitions of the LLVM types it
// names between them and every `type_tag` and `value_tag` replaced by a number: from
// 0 for each of the two kinds, in the order `code` and then the types' definitions
// name them. So the module says nothing of the compiler's own ids.
@(private)
number_names :: proc(e: ^Emitter, preamble, code: string) -> string {
	n := Numbering{e = e}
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
reserve_link_numbers :: proc(n: ^Numbering) {
	for sym in n.e.c.symbols {
		if sym == nil {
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
write_numbered :: proc(n: ^Numbering, out: ^strings.Builder, text: string) {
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
			is_type := strings.has_prefix(text[at:], TYPE_TAG)
			if !is_type && !strings.has_prefix(text[at:], VALUE_TAG) {
				continue
			}
			lo := at + len(TYPE_TAG)
			hi := lo
			for hi < len(text) && text[hi] >= '0' && text[hi] <= '9' {
				hi += 1
			}
			id, _ := strconv.parse_int(text[lo:hi], 10)
			if type := Type_Id(id); is_type && sigil == '%' && !n.listed[type] {
				n.listed[type] = true
				append(&n.defined, type)
			}
			strings.write_string(out, text[kept:at])
			strings.write_int(out, number_of(n, is_type ? &n.types : &n.values, id))
			kept, at = hi, hi - 1
		}
	}
	strings.write_string(out, text[kept:])
}

@(private = "file")
number_of :: proc(n: ^Numbering, numbers: ^Numbers, id: int) -> int {
	number, given := numbers.given[id]
	if !given {
		for n.taken[numbers.next] {
			numbers.next += 1
		}
		number = numbers.next
		numbers.given[id] = number
		numbers.next += 1
	}
	return number
}
