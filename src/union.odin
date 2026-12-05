// Unions: named variants, their layout, and variant construction.
//
// A variant's identity is its declaration index, which is also its tag, never
// its payload type: two variants may carry the same payload, which is what makes
// `Result(int, int)` a legal type.
package lokec

import "core:fmt"
import "core:mem"
import "core:slice"

// design.md "Unions"
resolve_union_variants :: proc(k: ^Checker, type: Type_Id, value: ^Type_Record) {
	names, payloads, ok := resolve_variant_list(k, value.variants, "a variant", k.c.semantic_allocator)
	info := type_of(k.c, type)
	if info == nil {
		return
	}
	info.variants = payloads
	info.variant_names = names
	info.written_align = record_written_alignment(k, value)
	info.thread_affine = has_attribute(value.attributes, "thread_affine")
	info.wakes_on_drop = has_attribute(value.attributes, "wakes_on_drop")
	// The attributes name written variants, and a rejected one is not in the list.
	if ok {
		resolve_union_zero(k, type, info, value)
		resolve_union_failure(k, info, value)
	}
}

// design.md "Anonymous unions": `(name: Type | name:)` follows a named union's
// variant rules, then interns by its ordered alternatives.
resolve_anon_union :: proc(k: ^Checker, value: ^Type_Anon_Union) -> Type_Id {
	names, payloads, ok := resolve_variant_list(k, value.variants, "an alternative", context.temp_allocator)
	if !ok {
		return INVALID_TYPE
	}
	specs := make([]Anon_Member, len(names), context.temp_allocator)
	for name, index in names {
		specs[index] = Anon_Member{name = name, type = payloads[index]}
	}
	return anon_union_type(k.c, specs)
}

// The variants that resolve, in order. False once any is rejected; `noun` is what
// the duplicate diagnostic calls one.
@(private = "file")
resolve_variant_list :: proc(
	k: ^Checker, variants: []Variant, noun: string, allocator: mem.Allocator,
) -> (names: []Identifier_Id, payloads: []Type_Id, ok: bool) {
	kept_names := make([dynamic]Identifier_Id, 0, len(variants), allocator)
	kept_payloads := make([dynamic]Type_Id, 0, len(variants), allocator)
	ok = true
	for variant in variants {
		name := intern_identifier(k.c, variant.name.text)
		if slice.contains(kept_names[:], name) {
			errorf(k.c, variant.span, "L0422", "`%s` is already %s of this union", variant.name.text, noun)
			ok = false
			continue
		}
		payload, resolved := resolve_variant_payload(k, variant, name)
		if !resolved {
			ok = false
			continue
		}
		append(&kept_payloads, payload)
		append(&kept_names, name)
	}
	return kept_names[:], kept_payloads[:], ok
}

// One variant's payload: `TYPE_VOID` when it carries nothing, which is the test
// for "payloadless" everywhere downstream. False once the reason is reported.
@(private = "file")
resolve_variant_payload :: proc(k: ^Checker, variant: Variant, name: Identifier_Id) -> (Type_Id, bool) {
	if variant.type == nil {
		// design.md "Unions": Odin's `union { int, string }` lists payload types,
		// which here would quietly be payloadless variants.
		symbol := symbol_of(k.c, lookup_symbol(k.scope, name))
		if symbol != nil && symbol.kind == .Type {
			errorf(
				k.c, variant.span, "L0422",
				"`%s` is a type, so it cannot name a payloadless variant; a variant carrying it is written `name: %s`",
				variant.name.text, variant.name.text,
			)
			return INVALID_TYPE, false
		}
		return TYPE_VOID, true
	}
	payload := resolve_type_syntax(k, variant.type)
	if payload == INVALID_TYPE {
		// An anonymous union's `$` that no argument bound names itself.
		if type_syntax_has_poly(variant.type) {
			report_unresolved_type(k, variant.type)
			return INVALID_TYPE, false
		}
		errorf(k.c, expr_span(variant.type), "L0422", "this union variant payload is not a type")
		return INVALID_TYPE, false
	}
	if payload == TYPE_VOID || payload == TYPE_UNTYPED_NIL {
		errorf(k.c, expr_span(variant.type), "L0422", "`%s` cannot be a union variant payload", type_name(k.c, payload))
		return INVALID_TYPE, false
	}
	return payload, true
}

// The first variant only, so that tag 0 plus a zero payload stays all-zero.
@(private = "file")
resolve_union_zero :: proc(k: ^Checker, type: Type_Id, info: ^Type_Info, value: ^Type_Record) {
	attribute, index, ok := designated_variant(k, info, value, "zero")
	if !ok {
		return
	}
	if index != 0 {
		errorf(
			k.c, attribute.span, "L0423",
			"`@(zero=%s)` must name the first variant, so the zero value stays all-zero",
			identifier_text(k.c, info.variant_names[index]),
		)
		return
	}
	info.zero_designated = true
	if info.instance_of == INVALID_SYMBOL {
		return
	}
	// A probe can still reject an instance over this. But an instance a record names in
	// its own fields reads that record before it has them, so the answer waits for them.
	if committing(k.c) && !type_records_finished(k.c, info.variants[0]) {
		if cap(k.deferred_union_zeros) == 0 {
			k.deferred_union_zeros = make([dynamic]Deferred_Union_Zero, 0, 4, k.c.semantic_allocator)
		}
		append(&k.deferred_union_zeros, Deferred_Union_Zero{type, value.attributes})
		return
	}
	check_union_zero_payload(k, type, value.attributes)
}

Deferred_Union_Zero :: struct {
	type:       Type_Id,
	attributes: []Attribute,
}

// The instances whose payload has its fields by now. A body-local record gets them
// later than a package's, so the rest wait for the end of the package's bodies.
check_deferred_union_zeros :: proc(k: ^Checker) {
	waiting := 0
	for deferred in k.deferred_union_zeros {
		if type_records_finished(k.c, type_of(k.c, deferred.type).variants[0]) {
			check_union_zero_payload(k, deferred.type, deferred.attributes)
		} else {
			k.deferred_union_zeros[waiting] = deferred
			waiting += 1
		}
	}
	resize(&k.deferred_union_zeros, waiting)
}

// design.md "Zero values": the payload `@(zero=)` designates needs a zero. Asked
// once every record has its fields, or a cycle through `[]U` would read one that
// has none yet.
check_union_zero_payload :: proc(k: ^Checker, type: Type_Id, attributes: []Attribute) {
	info := type_of(k.c, type)
	attribute, written := find_attribute(attributes, "zero")
	if info == nil || !written || !info.zero_designated {
		return
	}
	if payload := info.variants[0]; !type_has_zero(k.c, payload) {
		errorf(
			k.c, attribute.span, "L0423",
			"`@(zero=%s)` needs an all-zero payload, and `%s` has no zero value",
			identifier_text(k.c, info.variant_names[0]), type_name(k.c, payload),
		)
	}
}

// design.md "The failure protocol and `@(failure=)`": `or_else`/`or_return`
// recognise the shape, never a privileged type name.
@(private = "file")
resolve_union_failure :: proc(k: ^Checker, info: ^Type_Info, value: ^Type_Record) {
	attribute, index, ok := designated_variant(k, info, value, "failure")
	if !ok {
		return
	}
	if len(info.variants) != 2 {
		errorf(
			k.c, attribute.span, "L0423",
			"`@(failure=...)` needs a union of exactly two variants, found %d",
			len(info.variants),
		)
		return
	}
	info.failure_designated = true
	info.failure_variant = index
}

// The variant `@(what=name)` designates. False when the attribute is not written,
// or once the reason it names none is reported. The name is read rather than
// checked: it resolves against the union's own variants, not a scope.
@(private = "file")
designated_variant :: proc(
	k: ^Checker, info: ^Type_Info, value: ^Type_Record, what: string,
) -> (attribute: Attribute, index: int, ok: bool) {
	written: bool
	attribute, written = find_attribute(value.attributes, what)
	if !written {
		return
	}
	ident, is_ident := attribute.value.(^Expr_Ident)
	if !is_ident {
		errorf(k.c, attribute.span, "L0423", "`@(%s=name)` needs a variant name", what)
		return
	}
	index, ok = slice.linear_search(info.variant_names, intern_identifier(k.c, ident.name))
	if !ok {
		errorf(k.c, attribute.span, "L0423", "`@(%s=%s)` names no variant of this union", what, ident.name)
	}
	return
}

// design.md "Representation" leaves a union's storage to the compiler, and
// compiler-architecture.md "Union layout" records what is chosen here: the
// payload region, then the tag, then padding. The emitter builds storage
// matching these facts rather than asking LLVM.
//
// A `niche` union stores no tag, which design.md "Representation" does
// promise: its payload's first word is a non-null reference, so the null word
// is the payloadless variant. `tag_bytes` is then the width of the tag the
// emitter computes.
Union_Layout :: struct {
	payload_size:  u64,
	align:         u64,
	tag_bytes:     u64,
	size:          u64,
	niche:         bool,
}

// Outside the layout pass's own measurement, the answer is the shape that pass
// checked against the maximum size and cached.
union_layout :: proc(c: ^Compiler, type: Type_Id, span := NO_SPAN) -> Union_Layout {
	under := type_underlying(c, type)
	info := type_of(c, under)
	if info == nil || info.kind != .Union {
		return Union_Layout{align = 1, tag_bytes = 1, size = 1}
	}
	out := Union_Layout{align = 1, tag_bytes = union_tag_bytes(len(info.variants))}
	out.niche = union_niche_variant(c, type) >= 0
	if info.layout_state == .Unchecked {
		type_size(c, under, span)
	}
	if info.layout_state == .Finite && info.size > 0 {
		// A niche union is its payload region; a tag fits in the alignment unit
		// after it.
		out.align, out.size = info.align, info.size
		out.payload_size = out.niche ? out.size : out.size - out.align
		return out
	}
	for variant in info.variants {
		size, align := type_layout(c, variant, span)
		out.payload_size = max(out.payload_size, size)
		out.align = max(out.align, align)
	}
	out.align = max(out.align, info.written_align, out.tag_bytes)
	out.payload_size = align_to(out.payload_size, out.align)
	out.size = out.niche ? out.payload_size : align_to(out.payload_size + out.tag_bytes, out.align)
	return out
}

// design.md "Representation": the variant of a two-variant union whose payload
// is a non-null reference, when the other has no payload or a `Unit` one;
// -1 otherwise. A `Unit` is zero-sized, so its variant is the null word as a
// payloadless one is.
union_niche_variant :: proc(c: ^Compiler, type: Type_Id) -> int {
	info := underlying_info(c, type)
	if info == nil || info.kind != .Union || len(info.variants) != 2 {
		return -1
	}
	for payload, index in info.variants {
		other := info.variants[1 - index]
		if (other == TYPE_VOID || other == c.unit_type) && type_is_non_null(c, payload) {
			return index
		}
	}
	return -1
}

// The payload an `Option` is stored as, when it is its payload alone, as
// `Option(^T)` is one address; INVALID_TYPE for any other type.
option_niche_payload :: proc(c: ^Compiler, type: Type_Id) -> Type_Id {
	info := underlying_info(c, type)
	some := union_niche_variant(c, type)
	if some < 0 || info.instance_of != c.option_symbol {
		return INVALID_TYPE
	}
	return info.variants[some]
}

// design.md "Types with no zero value": a non-null type, a reference or an
// owning handle, whose first word is a non-null address.
type_is_non_null :: proc(c: ^Compiler, type: Type_Id) -> bool {
	info := underlying_info(c, type)
	if info == nil {
		return false
	}
	#partial switch info.kind {
	case .Pointer, .Proc, .Dyn, .CString_View, .Box:
		return true
	case .Struct:
		return type_info_is_shared(c, info)
	}
	return false
}

// compiler-architecture.md "Union layout": the narrowest tag representing
// `0 ..< variant_count`, at least one byte.
@(private = "file")
union_tag_bytes :: proc(variants: int) -> u64 {
	switch {
	case variants <= 256:
		return 1
	case variants <= 65536:
		return 2
	}
	return 4
}

// -1 when the union has no such variant.
union_variant_index :: proc(c: ^Compiler, union_type: Type_Id, name: Identifier_Id) -> int {
	info := underlying_info(c, union_type)
	if info == nil {
		return -1
	}
	at, _ := slice.linear_search(info.variant_names, name)
	return at
}

// INVALID_TYPE for an index out of range.
union_variant_payload :: proc(c: ^Compiler, union_type: Type_Id, index: int) -> Type_Id {
	info := underlying_info(c, union_type)
	if info == nil || index < 0 || index >= len(info.variants) {
		return INVALID_TYPE
	}
	return info.variants[index]
}

// The type a variant's payload reads as: a payloadless variant reads as `Unit`.
payload_value_type :: proc(c: ^Compiler, payload: Type_Id) -> Type_Id {
	return payload == TYPE_VOID ? c.unit_type : payload
}

// design.md "Iteration protocol": `next` yields `Option(Element)`.
option_payload :: proc(c: ^Compiler, option_type: Type_Id) -> Type_Id {
	return union_variant_payload(c, option_type, union_index_of(c, option_type, "some"))
}

union_variant_name :: proc(c: ^Compiler, union_type: Type_Id, index: int) -> string {
	info := underlying_info(c, union_type)
	if info == nil || index < 0 || index >= len(info.variant_names) {
		return "?"
	}
	return identifier_text(c, info.variant_names[index])
}

type_is_union :: proc(c: ^Compiler, type: Type_Id) -> bool {
	return underlying_kind(c, type) == .Union
}

// The index of a variant named in compiler-owned code. The names come from
// `base:runtime`'s declarations, so no tag is hard-coded.
union_index_of :: proc(c: ^Compiler, union_type: Type_Id, name: string) -> int {
	return union_variant_index(c, union_type, intern_identifier(c, name))
}

variant_count :: proc(c: ^Compiler, union_type: Type_Id) -> int {
	info := underlying_info(c, union_type)
	return info == nil ? 0 : len(info.variants)
}

// --------------------------------------------------------- widening by label --

// design.md "Widening by label": an anonymous union converts to another that
// has each of its alternatives, the same label with the same payload type, in
// any order. Named unions neither widen nor are widened.
union_widens_to :: proc(c: ^Compiler, from, to: Type_Id) -> bool {
	if from == to {
		return false
	}
	source, dest := type_of(c, from), type_of(c, to)
	if source == nil || dest == nil || !source.anonymous_union || !dest.anonymous_union {
		return false
	}
	return alternatives_contained(c, from, to)
}

@(private = "file")
alternatives_contained :: proc(c: ^Compiler, from, to: Type_Id) -> bool {
	for _, index in type_of(c, from).variants {
		if widened_variant(c, from, to, index) < 0 {
			return false
		}
	}
	return true
}

// The alternative of `to` that alternative `index` of `from` becomes: the one
// with its label, when it carries the same payload type; -1 otherwise.
widened_variant :: proc(c: ^Compiler, from, to: Type_Id, index: int) -> int {
	source, dest := type_of(c, from), type_of(c, to)
	if source == nil || dest == nil || index < 0 || index >= len(source.variants) {
		return -1
	}
	at, found := slice.linear_search(dest.variant_names, source.variant_names[index])
	if !found || dest.variants[at] != source.variants[index] {
		return -1
	}
	return at
}

// A union constant of `from` as the `to` it widens into: the same payload under
// the remapped tag. False when the evaluator's allocator refuses the copy.
widen_const :: proc(c: ^Compiler, value: Const_Value, from, to: Type_Id, allocator: mem.Allocator = {}) -> (Const_Value, bool) {
	if value.kind != .Aggregate || value.aggregate == nil {
		return value, true
	}
	widened, refused := new_clone(value.aggregate^, value_allocator(c, allocator))
	if refused != nil {
		return value, false
	}
	widened.type = to
	widened.variant = widened_variant(c, from, to, value.aggregate.variant)
	return Const_Value{kind = .Aggregate, aggregate = widened}, true
}

// Says which alternative keeps `from` from widening to `to`, when both are
// anonymous unions: the diagnostic names it at each site.
note_union_widening :: proc(k: ^Checker, span: Span, from, to: Type_Id) {
	source, dest := type_of(k.c, from), type_of(k.c, to)
	if source == nil || dest == nil || source.kind != .Union || dest.kind != .Union || from == to {
		return
	}
	if !source.anonymous_union || !dest.anonymous_union {
		if alternatives_contained(k.c, from, to) {
			add_notef(k.c, span, "only an anonymous union widens, and only into another anonymous union")
		}
		return
	}
	for name, index in source.variant_names {
		at, found := slice.linear_search(dest.variant_names, name)
		if !found {
			add_notef(k.c, span, "`%s` has no alternative `%s`", type_name(k.c, to), identifier_text(k.c, name))
			return
		}
		if dest.variants[at] != source.variants[index] {
			add_notef(
				k.c, span, "`%s` here carries %s, but in `%s` it carries %s",
				identifier_text(k.c, name), payload_text(k.c, source.variants[index]), type_name(k.c, to), payload_text(k.c, dest.variants[at]),
			)
			return
		}
	}
}

@(private = "file")
payload_text :: proc(c: ^Compiler, payload: Type_Id) -> string {
	return payload == TYPE_VOID ? "nothing" : fmt.tprintf("`%s`", type_name(c, payload))
}

// ------------------------------------------------------ variant construction --

// `U.name` / `.name` naming a variant of `subject`: a payloadless variant is a
// complete constant, a payload one is finished by `check_union_construct`.
// False when `subject` has no such variant, so the selector keeps its ordinary
// meaning.
check_union_variant_selector :: proc(k: ^Checker, sel: ^Expr_Selector, subject: Type_Id, callee: bool) -> bool {
	if subject == INVALID_TYPE || !type_is_union(k.c, subject) {
		return false
	}
	index := union_variant_index(k.c, subject, intern_identifier(k.c, sel.name.text))
	if index < 0 {
		return false
	}
	sel.value_category = .Value
	sel.type = subject
	sel.variant_union = subject
	sel.variant_index = index
	// A `Unit` payload has one value, so outside a call the bare `.ok` is complete.
	payload := union_variant_payload(k.c, subject, index)
	unit_payload := payload == k.c.unit_type && !callee
	if payload != TYPE_VOID && !unit_payload {
		sel.resolution = Resolution{kind = .Union_Variant}
		return true
	}
	payload_value := Const_Value{}
	if unit_payload {
		payload_value, _ = zero_const(k.c, payload)
	}
	sel.resolution = Resolution{kind = .Builtin_Operator}
	sel.immutable = .Constant
	sel.const_value = union_const(k.c, subject, index, payload_value)
	return true
}

// design.md "Unions": `U.name(payload)` and the contextual `.name(payload)`,
// entered once the callee selector resolved to a payload variant, and a
// descriptor's `variant.make(payload)` (design.md "Compile-time reflection"),
// which gives a payloadless variant the `Unit` its descriptor says it holds.
check_union_construct :: proc(k: ^Checker, v: ^Expr_Call, subject: Type_Id, index: int) {
	payload := payload_value_type(k.c, union_variant_payload(k.c, subject, index))
	name := union_variant_name(k.c, subject, index)
	v.value_category = .Value
	// Set before any error: flow analysis walks a failed construction too.
	v.operation = Call_Union_Construct{index = index}
	v.resolution = Resolution{kind = .Builtin_Operator}

	if len(v.args) != 1 {
		errorf(
			k.c, v.span, "L0425",
			"`%s.%s` takes exactly one payload argument, found %d",
			type_name(k.c, subject), name, len(v.args),
		)
		return
	}
	arg := v.args[0]
	if arg.name.text != "" || arg.mode != .Value || arg.value == nil {
		errorf(
			k.c, arg.span, "L0425",
			"`%s.%s` takes its payload as one unnamed value",
			type_name(k.c, subject), name,
		)
		return
	}
	// Aggregate construction: a place argument is cloned and must be copyable, a
	// temporary or `move(x)` transfers.
	// design.md "Returned constructions": the payload of a returned variant is
	// returned with it.
	if v.returned {
		mark_returned(arg.value)
	}
	if !check_value_expr(k, arg.value, payload, "supply") {
		return
	}
	value := transfer_returned_operand(k, &v.base, arg.value, payload)
	v.args[0].value = value
	finish_union_construct(k, v, subject, index, value)
}

// Records a construction whose payload is already checked and materialised:
// `.name(payload)` once its argument is, and the construction a success return
// stands for (design.md "Success returns").
finish_union_construct :: proc(k: ^Checker, v: ^Expr_Call, subject: Type_Id, index: int, value: Expr) {
	written := union_variant_payload(k.c, subject, index)
	payload := payload_value_type(k.c, written)
	v.value_category = .Value
	v.resolution = Resolution{kind = .Builtin_Operator}
	v.type = subject
	v.bound = bound_exprs(k, value)
	v.operation = Call_Union_Construct{
		index = index,
		clone = classify_operand_copy(k, v, 0, value, payload, .Variant),
	}

	// design.md "Zero values": explicit constant variant construction is
	// permitted at static duration when its payload is constant.
	if inner := expr_base(value); inner != nil && base_is_const(inner) &&
	   variant_payload_is_constant(k.c, payload, inner.const_value) {
		// A payloadless variant's constant holds none.
		v.const_value = union_const(k.c, subject, index, written == TYPE_VOID ? Const_Value{} : inner.const_value)
	}
}

// Whether this constant has a complete target byte image to place in a union's
// payload storage. Text holds relocatable pointers, so it has none.
@(private = "file")
variant_payload_is_constant :: proc(c: ^Compiler, payload: Type_Id, value: Const_Value) -> bool {
	if type_size(c, payload) == 0 || value.kind == .Invalid || value.kind == .Nil {
		return true
	}
	info := underlying_info(c, payload)
	if info == nil {
		return false
	}
	#partial switch info.kind {
	case .Bool, .Int, .Enum, .Rune, .Float, .Typeid, .Allocator_Error:
		return true
	case .Array:
		if value.aggregate == nil {
			return false
		}
		for element in value.aggregate.elements {
			if !variant_payload_is_constant(c, info.element, element) {
				return false
			}
		}
		return true
	case .Struct:
		if value.aggregate == nil {
			return false
		}
		for element, index in value.aggregate.elements {
			symbol := symbol_of(c, info.fields[index])
			if symbol == nil || !variant_payload_is_constant(c, symbol.type, element) {
				return false
			}
		}
		return true
	case .Union:
		if value.aggregate == nil || value.aggregate.variant < 0 || value.aggregate.variant >= len(info.variants) {
			return false
		}
		element := len(value.aggregate.elements) > 0 ? value.aggregate.elements[0] : Const_Value{}
		return variant_payload_is_constant(c, info.variants[value.aggregate.variant], element)
	}
	return false
}

Variant_Key :: struct { union_type: Type_Id, index: int }

// design.md "Constructing a variant": `U.name` of a payload variant, outside a
// call, is a procedure that takes the payload over and returns the variant.
variant_constructor :: proc(c: ^Compiler, union_type: Type_Id, index: int) -> Symbol_Id {
	key := Variant_Key{union_type, index}
	if existing, found := c.variant_constructors[key]; found {
		return existing
	}
	id := synth_proc(
		c, union_variant_name(c, union_type, index), .Variant_Construct, union_type,
		[]Type_Id{union_variant_payload(c, union_type, index)}, []Param_Mode{.Move}, union_type,
	)
	c.variant_constructors[key] = id
	return id
}

// A payload variant written bare, reported once the call position is known.
reject_incomplete_variant :: proc(k: ^Checker, sel: ^Expr_Selector) {
	errorf(
		k.c, sel.span, "L0425",
		"`%s.%s` carries a payload: write `.%s(value)`",
		type_name(k.c, sel.variant_union), sel.name.text, sel.name.text,
	)
}

union_const :: proc(c: ^Compiler, union_type: Type_Id, index: int, payload: Const_Value) -> Const_Value {
	elements := make([]Const_Value, 1, c.semantic_allocator)
	elements[0] = payload
	value := aggregate_const(c, union_type, elements)
	value.aggregate.variant = index
	return value
}

// ---------------------------------------------------------------- inspection --

// A union receiver takes `u.as(.name)` (design.md "Inspecting a union"); any
// other type keeps its own `as` member.
check_as_call :: proc(k: ^Checker, v: ^Expr_Call, sel: ^Expr_Selector) -> bool {
	if sel.name.text != "as" {
		return false
	}
	subject := check_receiver(k, sel)
	if type_is_union(k.c, subject) {
		check_union_as(k, v, sel, subject)
		return true
	}
	return false
}

// design.md "Inspecting a union": `u.as(.name)` copies the payload out as
// `Option(P)`.
// ponytail: a temporary operand is copied from too, so a move-only payload is
// rejected even there; move it out instead if that case matters.
check_union_as :: proc(k: ^Checker, v: ^Expr_Call, sel: ^Expr_Selector, subject: Type_Id) {
	v.value_category = .Value
	v.resolution = Resolution{kind = .Builtin_Operator}
	variant: ^Expr_Selector
	if len(v.args) == 1 && v.args[0].name.text == "" && v.args[0].mode == .Value {
		variant, _ = v.args[0].value.(^Expr_Selector)
	}
	if variant == nil || variant.operand != nil {
		errorf(k.c, v.span, "L0425", "`as` on a union names one variant as `.name`")
		return
	}
	if !check_union_variant_selector(k, variant, subject, false) {
		errorf(k.c, variant.span, "L0425", "`%s` has no variant `%s`", type_name(k.c, subject), variant.name.text)
		return
	}
	index := variant.variant_index
	payload := union_variant_payload(k.c, subject, index)
	if payload == TYPE_VOID {
		payload = k.c.unit_type
	}
	if type_clone_disabled(k.c, payload) {
		errorf(
			k.c, v.span, "L0503",
			"`%s` is move-only, so `as` cannot copy it out of the union; use a `switch`",
			type_name(k.c, payload),
		)
		return
	}
	contribute_lifecycle_members(k, payload)
	v.operation = Call_Union_As{index = index}
	v.bound = bound_exprs(k, sel.operand)
	v.type = option_type(k, payload, v.span)
}
