// Text operations and the constructors that validate text, in compile-time
// evaluation (design.md "String types and views"). A value's text is immutable, so
// what a run shares, borrows, or copies is the same here.
package lokec

import "core:strings"
import "core:unicode/utf8"

// design.md "String iteration": the views copy nothing.
@(private)
eval_text_op :: proc(ev: ^Evaluator, v: ^Expr_Call) -> (out: Eval_Value, success: bool) {
	if len(v.bound) == 0 || v.bound[0] == nil {
		return {}, eval_fail(ev, v.span, "L0341", "this expression has no compile-time meaning")
	}
	subject := eval_expr(ev, v.bound[0]) or_return
	switch v.operation.(Call_Text).op {
	case .None:
	case .Byte_Len:
		return eval_count_value(ev, len(subject.text)), true

	case .Rune_Count:
		eval_bulk_step(ev, v.span, len(subject.text), EVAL_TEXT_PER_STEP) or_return
		return eval_count_value(ev, utf8.rune_count_in_string(subject.text)), true

	case .Bytes:
		elements := eval_elements(ev, len(subject.text)) or_return
		for byte_value, index in transmute([]u8)subject.text {
			elements[index] = Eval_Value{
				kind    = .Integer,
				type    = TYPE_U8,
				integer = bi_from_i64(ev.alloc, i64(byte_value)),
			}
		}
		return Eval_Value{kind = .Aggregate, type = unconverted_type(v), elements = elements}, true

	case .Runes:
		return Eval_Value{kind = .String, type = unconverted_type(v), text = subject.text}, true

	case .Rune_Offsets:
		// The view holds the text it walks.
		elements := eval_elements(ev, 1) or_return
		elements[VIEW_SOURCE] = Eval_Value{kind = .String, type = TYPE_STRING_VIEW, text = subject.text}
		return Eval_Value{kind = .Aggregate, type = unconverted_type(v), elements = elements}, true

	case .Copy, .To_C_View:
		// Text is immutable, so its bytes serve a copy and a borrow alike.
		return Eval_Value{kind = .String, type = unconverted_type(v), text = subject.text}, true

	case .To_Runes:
		eval_bulk_step(ev, v.span, len(subject.text), EVAL_TEXT_PER_STEP) or_return
		elements := eval_elements(ev, utf8.rune_count_in_string(subject.text)) or_return
		index := 0
		for point in subject.text {
			elements[index] = Eval_Value{kind = .Rune, type = TYPE_RUNE, integer = bi_from_i64(ev.alloc, i64(point))}
			index += 1
		}
		return Eval_Value{kind = .Aggregate, type = unconverted_type(v), elements = elements}, true
	}
	return {}, eval_fail(ev, v.span, "L0341", "this expression has no compile-time meaning")
}

// design.md "string type conversions": each constructor validates the bytes or runes
// it is given.
@(private)
eval_text_conversion :: proc(ev: ^Evaluator, v: ^Expr_Call) -> (out: Eval_Value, success: bool) {
	op := v.operation.(Call_Text_Conversion).op
	source := eval_expr(ev, v.bound[0]) or_return
	text: string
	if op == .String_From_C_View {
		// C reads up to the first zero.
		end := strings.index_byte(source.text, 0)
		text = end < 0 ? source.text : source.text[:end]
	} else {
		eval_bulk_step(ev, v.span, len(source.elements), EVAL_TEXT_PER_STEP) or_return
		valid: bool
		text, valid = eval_text_of(ev, source.elements, runes = op == .String_From_Runes) or_return
		if !valid {
			return eval_option(ev, unconverted_type(v), {}, false)
		}
	}
	type := unconverted_type(v)
	if op != .View_Of_Valid && op != .Prefix_From_Bytes {
		type = union_variant_payload(ev.k.c, unconverted_type(v), union_index_of(ev.k.c, unconverted_type(v), "some"))
	}
	prefix := valid_text_prefix(text)
	#partial switch op {
	case .View_Of_Valid:
		return Eval_Value{kind = .String, type = type, text = text}, true
	case .Prefix_From_Bytes:
		return Eval_Value{kind = .String, type = type, text = text[:prefix]}, true
	case .C_View_From_Bytes:
		// The zero that must end the bytes is the view's terminator.
		last := len(text) - 1
		present := last >= 0 && text[last] == 0
		return eval_option(ev, unconverted_type(v), Eval_Value{kind = .String, type = type, text = text[:max(last, 0)]}, present)
	}
	return eval_option(ev, unconverted_type(v), Eval_Value{kind = .String, type = type, text = text}, prefix == len(text))
}

// The text `elements` spell, each a byte or a rune. A rune that is no Unicode scalar
// value spells none, so the text is not `valid`.
@(private = "file")
eval_text_of :: proc(ev: ^Evaluator, elements: []Eval_Value, runes: bool) -> (text: string, valid: bool, success: bool) {
	bytes := make([dynamic]u8, 0, len(elements), ev.alloc)
	for element in elements {
		value, _ := bi_to_i64(ev.alloc, element.integer)
		if !runes {
			append(&bytes, u8(value))
			continue
		}
		if value < 0 || value > utf8.MAX_RUNE || value >= utf8.SURROGATE_MIN && value <= utf8.SURROGATE_MAX {
			return "", false, true
		}
		encoded, width := utf8.encode_rune(rune(value))
		append(&bytes, ..encoded[:width])
	}
	return string(bytes[:]), true, eval_memory_ok(ev)
}

// How many of `text`'s leading bytes are valid UTF-8.
@(private = "file")
valid_text_prefix :: proc(text: string) -> int {
	at := 0
	for at < len(text) {
		point, width := utf8.decode_rune_in_string(text[at:])
		if point == utf8.RUNE_ERROR && width <= 1 {
			break
		}
		at += width
	}
	return at
}
