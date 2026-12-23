/* The byte sink behind `core:fmt`, and the scalar spellings.
 *
 * standard-library.md "Printed forms": printing is a library protocol. The
 * protocol, the writer, the options, and the `print` family are Loke source in
 * `core:fmt`; what lives here is what every formatter ends at — turning one
 * scalar into bytes, and handing bytes to a stream.
 *
 * Keeping the scalars here rather than in generated LLVM is a size decision: a
 * base-N integer spelling is the same code whichever of the eleven integer
 * types asked for it. A float's text is Loke's, `core:strconv/decimal`, which
 * a constant can run and no locale reaches.
 */
#include "loke_rt.h"

#include <stdio.h>
#include <string.h>

/* Standard output a process has none of is dropped, as the C library drops it;
 * standard error may still reach a debugger (`loke_rt_err_write`). */
void loke_rt_v1_write_std(void *state, const uint8_t *bytes, int64_t count) {
	if (count <= 0) {
		return;
	}
	if ((uintptr_t)state == LOKE_RT_STDERR) {
		loke_rt_err_write((const char *)bytes, (size_t)count);
	} else {
		fwrite(bytes, 1, (size_t)count, stdout);
	}
}

/* `core:term` writes the standard handles directly, past this buffer, so it
 * flushes what `core:fmt` holds first; otherwise redirected output comes out of
 * order. */
void loke_rt_v1_flush_stdout(void) {
	fflush(stdout);
}

void loke_rt_v1_fmt_bytes(const loke_rt_writer_v1 *w, const uint8_t *bytes, int64_t count) {
	if (w->witness == 0) {
		loke_rt_v1_panic("call through a nil dyn view");
	}
	if (count > 0) {
		loke_rt_v1_sink_write(w, bytes, count);
	}
}

static int64_t base_of(const loke_rt_options_v1 *o) {
	if (o == 0 || o->base < 2 || o->base > 36) {
		return 10;
	}
	return o->base;
}

/* `value`'s digits, written least-significant first backwards from `end`, so
 * they land in order without a copy; answers where they start. 128 bits in base
 * 2 is the widest case, at 128 digits. Once the rest fits 64 bits it is divided
 * as a `uint64_t`, far cheaper than a 128-bit divide per digit. */
static uint8_t *spell_digits(uint8_t *end, unsigned __int128 value, uint64_t base, int uppercase) {
	const char *digits = uppercase ? "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
	                               : "0123456789abcdefghijklmnopqrstuvwxyz";
	for (; value > UINT64_MAX; value /= base) {
		*--end = (uint8_t)digits[value % base];
	}
	uint64_t rest = (uint64_t)value;
	do {
		*--end = (uint8_t)digits[rest % base];
		rest /= base;
	} while (rest != 0);
	return end;
}

/* Every integer entry point: a magnitude, and whether a `-` goes before it. */
static void fmt_integer(
	const loke_rt_writer_v1 *w, unsigned __int128 magnitude, int negative, const loke_rt_options_v1 *o) {
	uint8_t buffer[129];
	uint8_t *end = buffer + sizeof(buffer);
	uint8_t *start = spell_digits(end, magnitude, (uint64_t)base_of(o), o != 0 && o->uppercase != 0);
	if (negative) {
		*--start = '-';
	}
	loke_rt_v1_fmt_bytes(w, start, end - start);
}

void loke_rt_v1_fmt_u64(const loke_rt_writer_v1 *w, uint64_t value, const loke_rt_options_v1 *o) {
	fmt_integer(w, value, 0, o);
}

/* A negative value's magnitude is its unsigned negation, which, unlike negating
 * the signed value, cannot overflow at the most negative one. */
void loke_rt_v1_fmt_i64(const loke_rt_writer_v1 *w, int64_t value, const loke_rt_options_v1 *o) {
	fmt_integer(w, value < 0 ? 0 - (uint64_t)value : (uint64_t)value, value < 0, o);
}

void loke_rt_v1_fmt_u128(
	const loke_rt_writer_v1 *w, uint64_t low, uint64_t high, const loke_rt_options_v1 *o) {
	fmt_integer(w, ((unsigned __int128)high << 64) | low, 0, o);
}

void loke_rt_v1_fmt_i128(
	const loke_rt_writer_v1 *w, uint64_t low, uint64_t high, const loke_rt_options_v1 *o) {
	unsigned __int128 bits = ((unsigned __int128)high << 64) | low;
	int negative = (high >> 63) != 0;
	fmt_integer(w, negative ? 0 - bits : bits, negative, o);
}

void loke_rt_v1_fmt_bool(const loke_rt_writer_v1 *w, int32_t value) {
	if (value != 0) {
		loke_rt_v1_fmt_bytes(w, (const uint8_t *)"true", 4);
	} else {
		loke_rt_v1_fmt_bytes(w, (const uint8_t *)"false", 5);
	}
}

/* design.md: a `rune` is a Unicode scalar value, so it prints as the character
 * it denotes rather than as its number. `loke_rt_encode_rune` rejects exactly
 * what cannot be printed — a negative value, one past U+10FFFF, or a surrogate —
 * so its 0 is where U+FFFD is printed instead. Answers the count in `out`. */
static int64_t encode_printed_rune(uint8_t out[4], int32_t value) {
	int64_t used = loke_rt_encode_rune(out, value);
	if (used == 0) {
		memcpy(out, "\xEF\xBF\xBD", 3);
		return 3;
	}
	return used;
}

void loke_rt_v1_fmt_rune(const loke_rt_writer_v1 *w, int32_t value) {
	uint8_t buffer[4];
	loke_rt_v1_fmt_bytes(w, buffer, encode_printed_rune(buffer, value));
}

/* `bytes` as a literal would spell them, between `quote`s: a string or rune
 * nested in an aggregate (standard-library.md "Printed forms"). Only the
 * backslash, the quote, and control bytes are escaped; any other byte, including
 * the rest of UTF-8, is written as it is. */
static void fmt_quoted(const loke_rt_writer_v1 *w, const uint8_t *bytes, int64_t count, uint8_t quote) {
	static const char hex[] = "0123456789ABCDEF";
	loke_rt_v1_fmt_bytes(w, &quote, 1);
	int64_t start = 0;
	for (int64_t i = 0; i < count; i++) {
		uint8_t b = bytes[i];
		uint8_t escape[4] = {'\\', 0, 0, 0};
		int64_t length = 2;
		if (b == '\\' || b == quote) {
			escape[1] = b;
		} else if (b == '\n') {
			escape[1] = 'n';
		} else if (b == '\r') {
			escape[1] = 'r';
		} else if (b == '\t') {
			escape[1] = 't';
		} else if (b < 0x20 || b == 0x7F) {
			escape[1] = 'x';
			escape[2] = (uint8_t)hex[b >> 4];
			escape[3] = (uint8_t)hex[b & 15];
			length = 4;
		} else {
			continue;
		}
		loke_rt_v1_fmt_bytes(w, bytes + start, i - start);
		loke_rt_v1_fmt_bytes(w, escape, length);
		start = i + 1;
	}
	loke_rt_v1_fmt_bytes(w, bytes + start, count - start);
	loke_rt_v1_fmt_bytes(w, &quote, 1);
}

void loke_rt_v1_fmt_quoted(const loke_rt_writer_v1 *w, const uint8_t *bytes, int64_t count) {
	fmt_quoted(w, bytes, count, '"');
}

void loke_rt_v1_fmt_quoted_rune(const loke_rt_writer_v1 *w, int32_t value) {
	uint8_t buffer[4];
	fmt_quoted(w, buffer, encode_printed_rune(buffer, value), '\'');
}

void loke_rt_v1_fmt_ptr(const loke_rt_writer_v1 *w, const void *value) {
	if (value == 0) {
		loke_rt_v1_fmt_bytes(w, (const uint8_t *)"<nil>", 5);
		return;
	}
	uint8_t buffer[18];
	uint8_t *start = spell_digits(buffer + sizeof(buffer), (uintptr_t)value, 16, 1) - 2;
	memcpy(start, "0x", 2);
	loke_rt_v1_fmt_bytes(w, start, buffer + sizeof(buffer) - start);
}
