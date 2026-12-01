/* Panic stack traces for `-g` executables.
 *
 * The generated entry of a `-g` build enables them. Only frames with a `.loke`
 * line are printed, which leaves out the runtime, the C library, and the
 * startup code. A procedure LLVM inlined is printed as its own frame,
 * innermost first.
 *
 * On Windows, DbgHelp reads names and lines from the PDB the linker wrote
 * beside the executable, and is loaded only when a trace is printed, so no
 * program gains a link dependency on it. Like the rest of the Windows runtime,
 * that half includes no platform header: the few kernel32 entry points and
 * DbgHelp records it uses are declared here, as the Windows x64 ABI lays them
 * out.
 *
 * On Linux, glibc's `backtrace` walks the frames by their unwind tables, and
 * the DWARF in the executable itself names them (comments.md "A panic trace
 * reads DWARF itself on Linux").
 */
#if !defined(_WIN32)
/* For glibc's `dl_iterate_phdr`, before any header reads the feature macros. */
#define _GNU_SOURCE
#endif
#include "loke_rt.h"

#include <stdio.h>
#include <string.h>

static volatile int32_t enabled;
/* The symbolizers are single-threaded; the first thread to panic prints the
 * trace. */
static volatile int32_t taken;
static int printed;

static int is_loke_source(const char *path) {
	size_t length = strlen(path);
#if defined(_WIN32)
	return length > 5 && _stricmp(path + length - 5, ".loke") == 0;
#else
	return length > 5 && strcmp(path + length - 5, ".loke") == 0;
#endif
}

/* One frame of the trace, if its line is in a `.loke` file. */
static void print_frame_line(const char *name, const char *path, unsigned long line) {
	if (path == 0 || !is_loke_source(path)) {
		return;
	}
	/* The file's own name keeps the report the same wherever the program was
	 * built; the procedure's package already tells two same-named files apart. */
	const char *file = path;
	for (const char *at = path; *at != 0; at++) {
		if (*at == '\\' || *at == '/') {
			file = at + 1;
		}
	}
	if (!printed) {
		loke_rt_err_puts("loke: stack trace, newest call first:\n");
		printed = 1;
	}
	char text[600];
	int length = snprintf(text, sizeof text, "    %s at %s:%lu\n", name != 0 ? name : "?", file, line);
	if (length <= 0) {
		return;
	}
	/* A cut line still ends, so the next frame is a line of its own. */
	if (length >= (int)sizeof text) {
		length = (int)sizeof text - 1;
		text[length - 1] = '\n';
	}
	loke_rt_err_write(text, (size_t)length);
}

#if defined(_WIN32)

__declspec(dllimport) void *LoadLibraryA(const char *name);
__declspec(dllimport) void *GetProcAddress(void *module, const char *name);
__declspec(dllimport) void *GetCurrentProcess(void);
__declspec(dllimport) unsigned short RtlCaptureStackBackTrace(
	unsigned long skip, unsigned long count, void **frames, unsigned long *hash);

/* dbghelp.h's SYMBOL_INFO, with room for the name after it. */
typedef struct {
	unsigned long size_of_struct;
	unsigned long type_index;
	uint64_t reserved[2];
	unsigned long index;
	unsigned long size;
	uint64_t mod_base;
	unsigned long flags;
	uint64_t value;
	uint64_t address;
	unsigned long register_;
	unsigned long scope;
	unsigned long tag;
	unsigned long name_len;
	unsigned long max_name_len;
	char name[1];
} symbol_info;

LOKE_RT_STATIC_ASSERT(sizeof(symbol_info) == 88, symbol_info_size);

/* dbghelp.h's IMAGEHLP_LINE64. */
typedef struct {
	unsigned long size_of_struct;
	void *key;
	unsigned long line_number;
	char *file_name;
	uint64_t address;
} line_info;

LOKE_RT_STATIC_ASSERT(sizeof(line_info) == 40, line_info_size);

#define SYMOPT_DEFERRED_LOADS 0x00000004
#define SYMOPT_LOAD_LINES 0x00000010

typedef int (*initialize_fn)(void *process, const char *search_path, int invade);
typedef unsigned long (*set_options_fn)(unsigned long options);
typedef int (*from_addr_fn)(void *process, uint64_t address, uint64_t *displacement, symbol_info *symbol);
typedef int (*line_fn)(void *process, uint64_t address, unsigned long *displacement, line_info *line);
/* The inline-frame queries, which DbgHelp has had since Windows 8. */
typedef unsigned long (*inline_count_fn)(void *process, uint64_t address);
typedef int (*inline_query_fn)(
	void *process, uint64_t start, unsigned long start_context, uint64_t start_return, uint64_t current,
	unsigned long *context, unsigned long *frame_index);
typedef int (*inline_symbol_fn)(
	void *process, uint64_t address, unsigned long context, uint64_t *displacement, symbol_info *symbol);
typedef int (*inline_line_fn)(
	void *process, uint64_t address, unsigned long context, uint64_t module_base, unsigned long *displacement,
	line_info *line);

typedef struct {
	void *process;
	from_addr_fn from_addr;
	line_fn line_from_addr;
	inline_count_fn inline_count;
	inline_query_fn inline_query;
	inline_symbol_fn inline_symbol;
	inline_line_fn inline_line;
} dbghelp_api;

void loke_rt_v1_enable_panic_trace(void) {
	enabled = 1;
}

/* One frame: an inlined one when `inlined`, looked up by its inline context,
 * and otherwise the physical frame at `address`. */
static void print_frame(dbghelp_api *api, uint64_t address, int inlined, unsigned long context) {
	line_info line;
	memset(&line, 0, sizeof line);
	line.size_of_struct = sizeof line;
	unsigned long displacement = 0;
	int found = inlined
		? api->inline_line(api->process, address, context, 0, &displacement, &line)
		: api->line_from_addr(api->process, address, &displacement, &line);
	if (!found || !is_loke_source(line.file_name)) {
		return;
	}
	uint64_t storage[(sizeof(symbol_info) + 256) / sizeof(uint64_t)];
	symbol_info *symbol = (symbol_info *)storage;
	memset(storage, 0, sizeof storage);
	symbol->size_of_struct = sizeof(symbol_info);
	symbol->max_name_len = 256;
	int named = inlined
		? api->inline_symbol(api->process, address, context, 0, symbol)
		: api->from_addr(api->process, address, 0, symbol);
	print_frame_line(named ? symbol->name : 0, line.file_name, line.line_number);
}

void loke_rt_v1_panic_trace(void) {
	if (!enabled || __sync_lock_test_and_set(&taken, 1) != 0) {
		return;
	}
	void *frames[64];
	unsigned short count = RtlCaptureStackBackTrace(0, 64, frames, 0);

	void *dbghelp = LoadLibraryA("dbghelp.dll");
	if (dbghelp == 0) {
		return;
	}
	initialize_fn initialize = (initialize_fn)GetProcAddress(dbghelp, "SymInitialize");
	set_options_fn set_options = (set_options_fn)GetProcAddress(dbghelp, "SymSetOptions");
	dbghelp_api api = {
		.process = GetCurrentProcess(),
		.from_addr = (from_addr_fn)GetProcAddress(dbghelp, "SymFromAddr"),
		.line_from_addr = (line_fn)GetProcAddress(dbghelp, "SymGetLineFromAddr64"),
		.inline_count = (inline_count_fn)GetProcAddress(dbghelp, "SymAddrIncludeInlineTrace"),
		.inline_query = (inline_query_fn)GetProcAddress(dbghelp, "SymQueryInlineTrace"),
		.inline_symbol = (inline_symbol_fn)GetProcAddress(dbghelp, "SymFromInlineContext"),
		.inline_line = (inline_line_fn)GetProcAddress(dbghelp, "SymGetLineFromInlineContext"),
	};
	if (initialize == 0 || set_options == 0 || api.from_addr == 0 || api.line_from_addr == 0) {
		return;
	}
	int inlining = api.inline_count != 0 && api.inline_query != 0 && api.inline_symbol != 0 && api.inline_line != 0;
	set_options(SYMOPT_DEFERRED_LOADS | SYMOPT_LOAD_LINES);
	if (!initialize(api.process, 0, 1)) {
		return;
	}

	for (unsigned short i = 0; i < count; i++) {
		/* A return address is the instruction after the call; one byte back is
		 * the call's own line. */
		uint64_t address = (uint64_t)(uintptr_t)frames[i] - 1;
		unsigned long inlined = inlining ? api.inline_count(api.process, address) : 0;
		unsigned long context = 0, frame_index = 0;
		if (inlined > 0 && api.inline_query(api.process, address, 0, address, address, &context, &frame_index)) {
			for (unsigned long k = 0; k < inlined; k++) {
				print_frame(&api, address, 1, context + k);
			}
		}
		print_frame(&api, address, 0, 0);
	}
	loke_rt_err_flush();
}

#else

/* The DWARF 4 and 5 that LLVM writes for x86-64: 32-bit offsets, 8-byte
 * addresses, uncompressed sections. Anything else, and every malformed or
 * truncated record, makes a lookup find nothing rather than fail. */

#include <execinfo.h>
#include <fcntl.h>
#include <link.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

typedef struct {
	const uint8_t *data;
	uint64_t size;
} section;

typedef struct {
	section info, abbrev, line, str, line_str, addr, str_offsets, rnglists, ranges;
} dwarf;

/* A bounded reader. Reading past the end sets `bad` and yields zeros. */
typedef struct {
	const uint8_t *at, *end;
	int bad;
} cursor;

static uint64_t le(const uint8_t *at, unsigned size) {
	uint64_t value = 0;
	for (unsigned i = 0; i < size; i++) {
		value |= (uint64_t)at[i] << (8 * i);
	}
	return value;
}

static int section_has(section s, uint64_t offset, uint64_t size) {
	return offset <= s.size && size <= s.size - offset;
}

static cursor cursor_at(section s, uint64_t offset) {
	cursor c = {s.data + s.size, s.data + s.size, 1};
	if (offset <= s.size) {
		c.at = s.data + offset;
		c.bad = 0;
	}
	return c;
}

static void skip(cursor *c, uint64_t size) {
	if (c->bad || size > (uint64_t)(c->end - c->at)) {
		c->bad = 1;
		c->at = c->end;
		return;
	}
	c->at += size;
}

static uint64_t take(cursor *c, unsigned size) {
	const uint8_t *at = c->at;
	skip(c, size);
	return c->bad ? 0 : le(at, size);
}

static uint64_t uleb(cursor *c) {
	uint64_t value = 0;
	for (unsigned shift = 0;; shift += 7) {
		uint64_t byte = take(c, 1);
		if (shift < 64) {
			value |= (byte & 0x7f) << shift;
		}
		if (c->bad || (byte & 0x80) == 0) {
			return value;
		}
	}
}

static int64_t sleb(cursor *c) {
	uint64_t value = 0;
	for (unsigned shift = 0;; shift += 7) {
		uint64_t byte = take(c, 1);
		if (shift < 64) {
			value |= (byte & 0x7f) << shift;
		}
		if (c->bad || (byte & 0x80) == 0) {
			if (shift + 7 < 64 && (byte & 0x40) != 0) {
				value |= ~(uint64_t)0 << (shift + 7);
			}
			return (int64_t)value;
		}
	}
}

static const char *string_at(section s, uint64_t offset) {
	if (offset >= s.size || memchr(s.data + offset, 0, s.size - offset) == 0) {
		return 0;
	}
	return (const char *)s.data + offset;
}

/* The bytes an ELF section header describes. SHT_NOBITS has none, and
 * SHF_COMPRESSED ones would need inflating. */
static int section_of(const uint8_t *image, uint64_t size, const uint8_t *header, section *s) {
	uint64_t offset = le(header + 0x18, 8), length = le(header + 0x20, 8);
	if (le(header + 4, 4) == 8 || (le(header + 8, 8) & 0x800) != 0 || offset > size || length > size - offset) {
		return 0;
	}
	s->data = image + offset;
	s->size = length;
	return 1;
}

/* The sections named `.debug_*` in a 64-bit little-endian ELF image. */
static int find_sections(const uint8_t *image, uint64_t size, dwarf *d) {
	memset(d, 0, sizeof *d);
	if (size < 64 || memcmp(image, "\177ELF", 4) != 0 || image[4] != 2 || image[5] != 1) {
		return 0;
	}
	uint64_t table = le(image + 0x28, 8), entry_size = le(image + 0x3a, 2);
	uint64_t count = le(image + 0x3c, 2), names_index = le(image + 0x3e, 2);
	section names;
	if (entry_size < 64 || table > size || count > (size - table) / entry_size || names_index >= count ||
	    !section_of(image, size, image + table + names_index * entry_size, &names)) {
		return 0;
	}
	struct {
		const char *name;
		section *into;
	} wanted[] = {
		{".debug_info", &d->info},
		{".debug_abbrev", &d->abbrev},
		{".debug_line", &d->line},
		{".debug_str", &d->str},
		{".debug_line_str", &d->line_str},
		{".debug_addr", &d->addr},
		{".debug_str_offsets", &d->str_offsets},
		{".debug_rnglists", &d->rnglists},
		{".debug_ranges", &d->ranges},
	};
	for (uint64_t i = 0; i < count; i++) {
		const uint8_t *header = image + table + i * entry_size;
		const char *name = string_at(names, le(header, 4));
		for (size_t k = 0; name != 0 && k < sizeof wanted / sizeof wanted[0]; k++) {
			if (strcmp(name, wanted[k].name) == 0) {
				section_of(image, size, header, wanted[k].into);
			}
		}
	}
	return d->info.size > 0 && d->abbrev.size > 0 && d->line.size > 0;
}

/* DW_AT_*, DW_TAG_* and DW_FORM_* values the lookup uses. */
enum {
	AT_STMT_LIST = 0x10,
	AT_LOW_PC = 0x11,
	AT_HIGH_PC = 0x12,
	AT_NAME = 0x03,
	AT_ABSTRACT_ORIGIN = 0x31,
	AT_SPECIFICATION = 0x47,
	AT_RANGES = 0x55,
	AT_CALL_FILE = 0x58,
	AT_CALL_LINE = 0x59,
	AT_STR_OFFSETS_BASE = 0x72,
	AT_ADDR_BASE = 0x73,
	AT_RNGLISTS_BASE = 0x74,

	TAG_INLINED_SUBROUTINE = 0x1d,
	TAG_SUBPROGRAM = 0x2e,

	FORM_ADDR = 0x01,
	FORM_STRING = 0x08,
	FORM_STRP = 0x0e,
	FORM_REF_ADDR = 0x10,
	FORM_REF1 = 0x11,
	FORM_REF8 = 0x14,
	FORM_REF_UDATA = 0x15,
	FORM_INDIRECT = 0x16,
	FORM_STRX = 0x1a,
	FORM_ADDRX = 0x1b,
	FORM_LINE_STRP = 0x1f,
	FORM_IMPLICIT_CONST = 0x21,
	FORM_RNGLISTX = 0x23,
	FORM_STRX1 = 0x25,
	FORM_STRX4 = 0x28,
	FORM_ADDRX1 = 0x29,
	FORM_ADDRX4 = 0x2c,
	FORM_GNU_ADDR_INDEX = 0x1f01,
	FORM_GNU_STR_INDEX = 0x1f02,
};

/* An attribute as read: its form, and its value, a string form's address, or
 * zero for a block. A form of zero means the attribute is absent. */
typedef struct {
	uint64_t form, value;
} attribute;

typedef struct {
	const dwarf *d;
	/* In .debug_info: the header, the first entry's children, and the end. */
	uint64_t offset, children, end;
	int version;
	const uint8_t *abbrevs;
	uint64_t abbrevs_size;
	uint64_t str_offsets_base, addr_base, rnglists_base, low_pc;
	attribute stmt_list;
	/* Each abbreviation by its code, when the unit is the one being walked. */
	const uint8_t **index;
	uint64_t index_count;
} unit;

typedef struct {
	uint64_t offset, tag;
	int children;
	attribute name, low_pc, high_pc, ranges, origin, call_file, call_line;
	attribute stmt_list, str_offsets_base, addr_base, rnglists_base;
} die;

static uint64_t read_value(cursor *c, uint64_t form, int64_t implicit) {
	switch (form) {
	case FORM_ADDR: case 0x07: case 0x14: case 0x20: case 0x24: /* data8 ref8 ref_sig8 ref_sup8 */
		return take(c, 8);
	case 0x0b: case 0x0c: case 0x11: case 0x25: case 0x29: /* data1 flag ref1 strx1 addrx1 */
		return take(c, 1);
	case 0x05: case 0x12: case 0x26: case 0x2a: /* data2 ref2 strx2 addrx2 */
		return take(c, 2);
	case 0x27: case 0x2b: /* strx3 addrx3 */
		return take(c, 3);
	case 0x06: case 0x13: case 0x1c: case 0x28: case 0x2c: /* data4 ref4 ref_sup4 strx4 addrx4 */
	case FORM_STRP: case FORM_REF_ADDR: case 0x17: case 0x1d: case FORM_LINE_STRP: case 0x1f20: case 0x1f21:
		return take(c, 4); /* the offsets of 32-bit DWARF */
	case 0x0d: /* sdata */
		return (uint64_t)sleb(c);
	case 0x0f: case FORM_REF_UDATA: case FORM_STRX: case FORM_ADDRX: case 0x22: case FORM_RNGLISTX:
	case FORM_GNU_ADDR_INDEX: case FORM_GNU_STR_INDEX:
		return uleb(c);
	case 0x1e: /* data16 */
		skip(c, 16);
		return 0;
	case 0x0a: /* block1 */
		skip(c, take(c, 1));
		return 0;
	case 0x03: /* block2 */
		skip(c, take(c, 2));
		return 0;
	case 0x04: /* block4 */
		skip(c, take(c, 4));
		return 0;
	case 0x09: case 0x18: /* block exprloc */
		skip(c, uleb(c));
		return 0;
	case FORM_STRING: {
		const uint8_t *start = c->at;
		const uint8_t *nul = c->bad ? 0 : memchr(start, 0, (size_t)(c->end - start));
		skip(c, nul == 0 ? (uint64_t)(c->end - start) + 1 : (uint64_t)(nul - start) + 1);
		return (uint64_t)(uintptr_t)start;
	}
	case 0x19: /* flag_present */
		return 1;
	case FORM_IMPLICIT_CONST:
		return (uint64_t)implicit;
	case FORM_INDIRECT: {
		uint64_t inner = uleb(c);
		if (inner == FORM_INDIRECT) {
			c->bad = 1;
			return 0;
		}
		return read_value(c, inner, implicit);
	}
	default:
		c->bad = 1;
		return 0;
	}
}

static const char *unit_string(const unit *u, attribute a) {
	switch (a.form) {
	case FORM_STRING:
		return (const char *)(uintptr_t)a.value;
	case FORM_STRP:
		return string_at(u->d->str, a.value);
	case FORM_LINE_STRP:
		return string_at(u->d->line_str, a.value);
	case FORM_STRX: case FORM_STRX1: case 0x26: case 0x27: case FORM_STRX4: case FORM_GNU_STR_INDEX: {
		uint64_t at = u->str_offsets_base + a.value * 4;
		if (a.value > UINT32_MAX || !section_has(u->d->str_offsets, at, 4)) {
			return 0;
		}
		return string_at(u->d->str, le(u->d->str_offsets.data + at, 4));
	}
	default:
		return 0;
	}
}

static int indexed_address(const unit *u, uint64_t index, uint64_t *address) {
	uint64_t at = u->addr_base + index * 8;
	if (index > UINT32_MAX || !section_has(u->d->addr, at, 8)) {
		return 0;
	}
	*address = le(u->d->addr.data + at, 8);
	return 1;
}

/* An address-class attribute; a constant one, which DW_AT_high_pc may be, is
 * not an address. */
static int unit_address(const unit *u, attribute a, uint64_t *address) {
	switch (a.form) {
	case FORM_ADDR:
		*address = a.value;
		return 1;
	case FORM_ADDRX: case FORM_ADDRX1: case 0x2a: case 0x2b: case FORM_ADDRX4: case FORM_GNU_ADDR_INDEX:
		return indexed_address(u, a.value, address);
	default:
		return 0;
	}
}

/* The next abbreviation of a table: its code, and where its tag is. */
static const uint8_t *next_abbrev(cursor *c, uint64_t *code) {
	*code = uleb(c);
	if (c->bad || *code == 0) {
		return 0;
	}
	const uint8_t *tag = c->at;
	uleb(c);
	take(c, 1);
	for (;;) {
		uint64_t name = uleb(c), form = uleb(c);
		if (form == FORM_IMPLICIT_CONST) {
			sleb(c);
		}
		if (c->bad || (name == 0 && form == 0)) {
			return c->bad ? 0 : tag;
		}
	}
}

/* The abbreviation's tag, where `code` has one. */
static const uint8_t *find_abbrev(const unit *u, uint64_t code) {
	if (code < u->index_count) {
		return u->index[code];
	}
	cursor c = {u->abbrevs, u->abbrevs + u->abbrevs_size, 0};
	uint64_t at_code = 0;
	for (const uint8_t *tag; (tag = next_abbrev(&c, &at_code)) != 0;) {
		if (at_code == code) {
			return tag;
		}
	}
	return 0;
}

/* The entry at `c`, which a code of zero ends the siblings of with a tag of
 * zero. */
static int read_die(const unit *u, cursor *c, die *e) {
	memset(e, 0, sizeof *e);
	e->offset = (uint64_t)(c->at - u->d->info.data);
	uint64_t code = uleb(c);
	if (c->bad || code == 0) {
		return !c->bad;
	}
	const uint8_t *abbrev = find_abbrev(u, code);
	if (abbrev == 0) {
		return 0;
	}
	cursor a = {abbrev, u->abbrevs + u->abbrevs_size, 0};
	e->tag = uleb(&a);
	e->children = take(&a, 1) != 0;
	for (;;) {
		uint64_t name = uleb(&a), form = uleb(&a);
		int64_t implicit = form == FORM_IMPLICIT_CONST ? sleb(&a) : 0;
		if (a.bad) {
			return 0;
		}
		if (name == 0 && form == 0) {
			return !c->bad;
		}
		attribute value = {form, read_value(c, form, implicit)};
		if (c->bad) {
			return 0;
		}
		switch (name) {
		case AT_NAME: e->name = value; break;
		case AT_LOW_PC: e->low_pc = value; break;
		case AT_HIGH_PC: e->high_pc = value; break;
		case AT_RANGES: e->ranges = value; break;
		case AT_CALL_FILE: e->call_file = value; break;
		case AT_CALL_LINE: e->call_line = value; break;
		case AT_STMT_LIST: e->stmt_list = value; break;
		case AT_STR_OFFSETS_BASE: e->str_offsets_base = value; break;
		case AT_ADDR_BASE: e->addr_base = value; break;
		case AT_RNGLISTS_BASE: e->rnglists_base = value; break;
		case AT_ABSTRACT_ORIGIN: case AT_SPECIFICATION:
			/* A reference within the unit counts from its header. */
			if (form >= FORM_REF1 && form <= FORM_REF_UDATA) {
				value.value += u->offset;
			}
			if (form == FORM_REF_ADDR || (form >= FORM_REF1 && form <= FORM_REF_UDATA)) {
				e->origin = value;
			}
			break;
		}
	}
}

/* The unit at `offset` in .debug_info and its first entry, with `next` the
 * offset of the unit after it. A type or skeleton unit is read but not
 * opened. */
static int open_unit(const dwarf *d, uint64_t offset, unit *u, die *top, uint64_t *next) {
	memset(u, 0, sizeof *u);
	u->d = d;
	u->offset = offset;
	cursor c = cursor_at(d->info, offset);
	uint64_t length = take(&c, 4);
	if (c.bad || length >= 0xfffffff0 || length > (uint64_t)(c.end - c.at)) {
		return 0;
	}
	u->end = offset + 4 + length;
	*next = u->end;
	c.end = c.at + length;
	u->version = (int)take(&c, 2);
	uint64_t abbrev_offset = 0, address_size = 0, kind = 1;
	if (u->version == 5) {
		kind = take(&c, 1);
		address_size = take(&c, 1);
		abbrev_offset = take(&c, 4);
	} else if (u->version == 4) {
		abbrev_offset = take(&c, 4);
		address_size = take(&c, 1);
	}
	/* DW_UT_compile and DW_UT_partial. */
	if (c.bad || (kind != 1 && kind != 3) || address_size != 8 || abbrev_offset >= d->abbrev.size) {
		u->version = 0;
		return 1;
	}
	u->abbrevs = d->abbrev.data + abbrev_offset;
	u->abbrevs_size = d->abbrev.size - abbrev_offset;
	if (!read_die(u, &c, top)) {
		u->version = 0;
		return 1;
	}
	u->children = (uint64_t)(c.at - d->info.data);
	u->str_offsets_base = top->str_offsets_base.value;
	u->addr_base = top->addr_base.value;
	u->rnglists_base = top->rnglists_base.value;
	u->stmt_list = top->stmt_list;
	if (!unit_address(u, top->low_pc, &u->low_pc)) {
		u->low_pc = 0;
	}
	return 1;
}

static int ranges_contain(const unit *u, attribute ranges, uint64_t pc) {
	const dwarf *d = u->d;
	uint64_t base = u->low_pc;
	if (u->version < 5) {
		cursor c = cursor_at(d->ranges, ranges.value);
		for (;;) {
			uint64_t start = take(&c, 8), end = take(&c, 8);
			if (c.bad || (start == 0 && end == 0)) {
				return 0;
			}
			if (start == ~(uint64_t)0) {
				base = end;
			} else if (base + start <= pc && pc < base + end) {
				return 1;
			}
		}
	}
	uint64_t offset = ranges.value;
	if (ranges.form == FORM_RNGLISTX) {
		uint64_t at = u->rnglists_base + ranges.value * 4;
		if (ranges.value > UINT32_MAX || !section_has(d->rnglists, at, 4)) {
			return 0;
		}
		offset = u->rnglists_base + le(d->rnglists.data + at, 4);
	}
	cursor c = cursor_at(d->rnglists, offset);
	for (;;) {
		uint64_t start = 0, end = 0;
		switch (take(&c, 1)) {
		case 0: /* DW_RLE_end_of_list */
			return 0;
		case 1: /* DW_RLE_base_addressx */
			if (!indexed_address(u, uleb(&c), &base)) {
				return 0;
			}
			continue;
		case 2: /* DW_RLE_startx_endx */
			if (!indexed_address(u, uleb(&c), &start) || !indexed_address(u, uleb(&c), &end)) {
				return 0;
			}
			break;
		case 3: /* DW_RLE_startx_length */
			if (!indexed_address(u, uleb(&c), &start)) {
				return 0;
			}
			end = start + uleb(&c);
			break;
		case 4: /* DW_RLE_offset_pair */
			start = base + uleb(&c);
			end = base + uleb(&c);
			break;
		case 5: /* DW_RLE_base_address */
			base = take(&c, 8);
			continue;
		case 6: /* DW_RLE_start_end */
			start = take(&c, 8);
			end = take(&c, 8);
			break;
		case 7: /* DW_RLE_start_length */
			start = take(&c, 8);
			end = start + uleb(&c);
			break;
		default:
			return 0;
		}
		if (c.bad) {
			return 0;
		}
		if (start <= pc && pc < end) {
			return 1;
		}
	}
}

static int die_contains(const unit *u, const die *e, uint64_t pc) {
	uint64_t low = 0, high = 0;
	if (e->high_pc.form != 0 && unit_address(u, e->low_pc, &low)) {
		/* A constant DW_AT_high_pc is the length. */
		if (!unit_address(u, e->high_pc, &high)) {
			high = low + e->high_pc.value;
		}
		return low <= pc && pc < high;
	}
	return e->ranges.form != 0 && ranges_contain(u, e->ranges, pc);
}

/* An entry's name, or that of the declaration or abstract instance it
 * completes, which may be in another unit. */
static const char *die_name(const unit *u, const die *e, int depth) {
	const char *name = unit_string(u, e->name);
	if (name != 0 || e->origin.form == 0 || depth > 8) {
		return name;
	}
	uint64_t target = e->origin.value;
	unit owner = *u;
	die top;
	if (target < u->offset || target >= u->end) {
		uint64_t next = 0;
		for (uint64_t at = 0; open_unit(u->d, at, &owner, &top, &next) && !(target >= at && target < next); at = next) {
		}
		if (!(target >= owner.offset && target < owner.end) || owner.version == 0) {
			return 0;
		}
	}
	cursor c = cursor_at(u->d->info, target);
	c.end = u->d->info.data + owner.end;
	die origin;
	return read_die(&owner, &c, &origin) && origin.tag != 0 ? die_name(&owner, &origin, depth + 1) : 0;
}

typedef struct {
	int version;
	uint8_t min_length, line_range, opcode_base;
	int8_t line_base;
	const uint8_t *lengths, *tables, *program, *end;
} line_header;

static int read_line_header(const unit *u, line_header *h) {
	memset(h, 0, sizeof *h);
	if (u->stmt_list.form == 0) {
		return 0;
	}
	cursor c = cursor_at(u->d->line, u->stmt_list.value);
	uint64_t length = take(&c, 4);
	if (c.bad || length >= 0xfffffff0 || length > (uint64_t)(c.end - c.at)) {
		return 0;
	}
	c.end = c.at + length;
	h->end = c.end;
	h->version = (int)take(&c, 2);
	if (h->version == 5) {
		/* address_size and segment_selector_size. */
		skip(&c, 2);
	} else if (h->version < 2 || h->version > 4) {
		return 0;
	}
	uint64_t header_length = take(&c, 4);
	if (c.bad || header_length > (uint64_t)(c.end - c.at)) {
		return 0;
	}
	h->program = c.at + header_length;
	h->min_length = (uint8_t)take(&c, 1);
	if (h->version >= 4) {
		/* maximum_operations_per_instruction, which is 1 on x86-64. */
		take(&c, 1);
	}
	take(&c, 1); /* default_is_stmt */
	h->line_base = (int8_t)take(&c, 1);
	h->line_range = (uint8_t)take(&c, 1);
	h->opcode_base = (uint8_t)take(&c, 1);
	h->lengths = c.at;
	skip(&c, h->opcode_base > 0 ? h->opcode_base - 1u : 0);
	h->tables = c.at;
	return !c.bad && h->line_range != 0 && h->opcode_base != 0;
}

/* A version 5 entry format: up to 16 (content type, form) pairs. */
static int read_entry_format(cursor *c, uint64_t format[16][2]) {
	uint64_t count = take(c, 1);
	if (count > 16) {
		c->bad = 1;
		return 0;
	}
	for (uint64_t i = 0; i < count; i++) {
		format[i][0] = uleb(c);
		format[i][1] = uleb(c);
	}
	return (int)count;
}

/* The path of file `index` in the line table: counted from 1 before DWARF 5,
 * from 0 in it. */
static const char *line_file(const unit *u, const line_header *h, uint64_t index) {
	cursor c = {h->tables, h->program, 0};
	if (h->version < 5) {
		/* The directories, then the files, each list ended by an empty name. */
		const char *path;
		do {
			path = (const char *)(uintptr_t)read_value(&c, FORM_STRING, 0);
		} while (!c.bad && *path != 0);
		for (uint64_t i = 1;; i++) {
			path = (const char *)(uintptr_t)read_value(&c, FORM_STRING, 0);
			if (c.bad || *path == 0) {
				return 0;
			}
			/* The directory, modification time and length. */
			uleb(&c);
			uleb(&c);
			uleb(&c);
			if (i == index) {
				return c.bad ? 0 : path;
			}
		}
	}
	uint64_t format[16][2];
	/* The directories, which the file's own name does not need. */
	int fields = read_entry_format(&c, format);
	for (uint64_t i = 0, count = uleb(&c); i < count && !c.bad; i++) {
		for (int k = 0; k < fields; k++) {
			read_value(&c, format[k][1], 0);
		}
	}
	fields = read_entry_format(&c, format);
	for (uint64_t i = 0, count = uleb(&c); i < count && !c.bad; i++) {
		const char *path = 0;
		for (int k = 0; k < fields; k++) {
			attribute value = {format[k][1], read_value(&c, format[k][1], 0)};
			/* DW_LNCT_path */
			if (format[k][0] == 1) {
				path = unit_string(u, value);
			}
		}
		if (!c.bad && i == index) {
			return path;
		}
	}
	return 0;
}

/* The file and line of the row that covers `pc`. */
static int line_lookup(const line_header *h, uint64_t pc, uint64_t *file_out, uint64_t *line_out) {
	cursor c = {h->program, h->end, 0};
	/* Unsigned, so a corrupt table wraps rather than overflows. */
	uint64_t address = 0, file = 1, line = 1;
	int have_row = 0;
	uint64_t row_address = 0, row_file = 0, row_line = 0;
	while (!c.bad && c.at < c.end) {
		uint8_t op = (uint8_t)take(&c, 1);
		int emit = 0, end_sequence = 0;
		if (op >= h->opcode_base) {
			unsigned adjusted = op - h->opcode_base;
			address += (uint64_t)(adjusted / h->line_range) * h->min_length;
			line += (uint64_t)(int64_t)(h->line_base + (int)(adjusted % h->line_range));
			emit = 1;
		} else if (op == 0) {
			uint64_t length = uleb(&c);
			cursor extended = c;
			skip(&c, length);
			if (c.bad || length == 0) {
				return 0;
			}
			extended.end = c.at;
			uint64_t sub = take(&extended, 1);
			if (sub == 1) { /* DW_LNE_end_sequence */
				emit = end_sequence = 1;
			} else if (sub == 2) { /* DW_LNE_set_address */
				address = take(&extended, 8);
			}
		} else if (op == 1) { /* DW_LNS_copy */
			emit = 1;
		} else if (op == 2) { /* DW_LNS_advance_pc */
			address += uleb(&c) * h->min_length;
		} else if (op == 3) { /* DW_LNS_advance_line */
			line += (uint64_t)sleb(&c);
		} else if (op == 4) { /* DW_LNS_set_file */
			file = uleb(&c);
		} else if (op == 8) { /* DW_LNS_const_add_pc */
			address += (uint64_t)((255 - h->opcode_base) / h->line_range) * h->min_length;
		} else if (op == 9) { /* DW_LNS_fixed_advance_pc */
			address += take(&c, 2);
		} else {
			/* The rest change nothing a lookup reports; skip their operands. */
			for (uint8_t k = 0; k < h->lengths[op - 1]; k++) {
				uleb(&c);
			}
		}
		if (!emit || c.bad) {
			continue;
		}
		if (have_row && row_address <= pc && pc < address) {
			*file_out = row_file;
			*line_out = row_line;
			return 1;
		}
		have_row = !end_sequence;
		row_address = address;
		row_file = file;
		row_line = line;
		if (end_sequence) {
			address = 0;
			file = 1;
			line = 1;
		}
	}
	return 0;
}

/* The entries of a frame, outermost first: the procedure, then each call
 * inlined into it that covers the address. */
#define MAX_SCOPES 32

static void print_scopes(const unit *u, const die *scopes, int count, uint64_t pc) {
	line_header h;
	uint64_t file = 0, line = 0;
	if (!read_line_header(u, &h) || !line_lookup(&h, pc, &file, &line)) {
		return;
	}
	for (int i = count - 1; i >= 0; i--) {
		/* A caller is at the line its inlined callee was called from. */
		if (i < count - 1) {
			if (scopes[i + 1].call_line.form == 0) {
				return;
			}
			file = scopes[i + 1].call_file.value;
			line = scopes[i + 1].call_line.value;
		}
		print_frame_line(die_name(u, &scopes[i], 0), line_file(u, &h, file), (unsigned long)line);
	}
}

/* Indexed by code while a unit is walked; only one thread prints a trace. */
static const uint8_t *abbrev_index[2048];

static void index_abbrevs(unit *u) {
	memset(abbrev_index, 0, sizeof abbrev_index);
	u->index = abbrev_index;
	u->index_count = sizeof abbrev_index / sizeof abbrev_index[0];
	cursor c = {u->abbrevs, u->abbrevs + u->abbrevs_size, 0};
	uint64_t code = 0;
	for (const uint8_t *tag; (tag = next_abbrev(&c, &code)) != 0;) {
		if (code < u->index_count) {
			abbrev_index[code] = tag;
		}
	}
}

/* `pc` is an address in the file, before relocation. */
static void print_address(const dwarf *d, uint64_t pc) {
	uint64_t next = 0;
	unit u;
	die top;
	for (uint64_t offset = 0; offset < d->info.size && open_unit(d, offset, &u, &top, &next); offset = next) {
		if (u.version == 0 || ((top.high_pc.form != 0 || top.ranges.form != 0) && !die_contains(&u, &top, pc))) {
			continue;
		}
		index_abbrevs(&u);
		die scopes[MAX_SCOPES];
		int count = 0, depth = top.children ? 1 : 0;
		int depths[MAX_SCOPES];
		cursor c = cursor_at(d->info, u.children);
		c.end = d->info.data + u.end;
		die e;
		while (depth > 0 && read_die(&u, &c, &e)) {
			if (e.tag == 0) {
				depth--;
				continue;
			}
			if ((e.tag == TAG_SUBPROGRAM || e.tag == TAG_INLINED_SUBROUTINE) && die_contains(&u, &e, pc)) {
				while (count > 0 && depths[count - 1] >= depth) {
					count--;
				}
				if (count < MAX_SCOPES) {
					depths[count] = depth;
					scopes[count++] = e;
				}
			}
			if (e.children) {
				depth++;
			}
		}
		if (count > 0) {
			print_scopes(&u, scopes, count, pc);
			return;
		}
	}
}

static int main_program_bias(struct dl_phdr_info *info, size_t size, void *bias) {
	(void)size;
	/* The first object is the executable. */
	*(uintptr_t *)bias = info->dlpi_addr;
	return 1;
}

void loke_rt_v1_enable_panic_trace(void) {
	enabled = 1;
	/* glibc loads the unwinder at the first `backtrace`, which allocates; a
	 * program out of memory could not, so it is loaded now. */
	void *frame;
	backtrace(&frame, 1);
}

void loke_rt_v1_panic_trace(void) {
	if (!enabled || __sync_lock_test_and_set(&taken, 1) != 0) {
		return;
	}
	void *frames[64];
	int count = backtrace(frames, 64);
	uintptr_t bias = 0;
	dl_iterate_phdr(main_program_bias, &bias);

	int file = open("/proc/self/exe", O_RDONLY | O_CLOEXEC);
	if (file < 0) {
		return;
	}
	struct stat status;
	void *image = MAP_FAILED;
	if (fstat(file, &status) == 0 && status.st_size > 0) {
		image = mmap(0, (size_t)status.st_size, PROT_READ, MAP_PRIVATE, file, 0);
	}
	close(file);
	if (image == MAP_FAILED) {
		return;
	}
	dwarf d;
	if (find_sections(image, (uint64_t)status.st_size, &d)) {
		for (int i = 0; i < count; i++) {
			/* A return address is the instruction after the call; one byte back
			 * is the call's own line. */
			print_address(&d, (uint64_t)(uintptr_t)frames[i] - 1 - bias);
		}
	}
	munmap(image, (size_t)status.st_size);
	loke_rt_err_flush();
}

#endif
