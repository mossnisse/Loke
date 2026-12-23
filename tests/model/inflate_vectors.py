"""Writes tests/run/lib_inflate_vectors.loke: DEFLATE and zlib streams for the
decompressors of core:compress, from two sources neither of which is Loke's.

    python tests/model/inflate_vectors.py

The first are composed here a bit field at a time from RFC 1951, valid ones and one
for each refusal, with the offset of the byte that holds the last bit read. Python's
zlib must agree about each, except where it is stricter than the RFC. The second
are zlib's own, at several levels and strategies. zlib may compress differently in
another version, so a rerun can change those bytes; any it writes are valid vectors.
"""

import os
import zlib


class Stream:
    """Bits, the least significant of each byte first."""

    def __init__(self, data=b""):
        self.bits = [byte >> i & 1 for byte in data for i in range(8)]

    def put(self, value, count):
        """A number, its lowest bit first."""
        self.bits += [value >> i & 1 for i in range(count)]
        return self

    def code(self, value, count):
        """A Huffman code, its highest bit first."""
        self.bits += [value >> i & 1 for i in reversed(range(count))]
        return self

    def align(self):
        self.bits += [0] * (-len(self.bits) % 8)
        return self

    def last(self):
        """The offset of the byte the last bit is in."""
        return (len(self.bits) - 1) // 8

    def bytes(self):
        bits = self.bits + [0] * (-len(self.bits) % 8)
        return bytes(sum(bits[i + j] << j for j in range(8)) for i in range(0, len(bits), 8))

    def stored(self, data, final=1):
        self.put(final, 1).put(0, 2).align().put(len(data), 16).put(len(data) ^ 0xFFFF, 16)
        for byte in data:
            self.put(byte, 8)
        return self

    def fixed(self, final=1):
        return self.put(final, 1).put(1, 2)

    def literal(self, symbol):
        """A literal or length symbol of the fixed code."""
        if symbol < 144:
            return self.code(0x30 + symbol, 8)
        if symbol < 256:
            return self.code(0x190 + symbol - 144, 9)
        if symbol < 280:
            return self.code(symbol - 256, 7)
        return self.code(0xC0 + symbol - 280, 8)

    def dynamic(self, literals, distances, final=1, spelling=None):
        """A dynamic block's header. The code length code has thirteen codes of four
        bits and six of five, which is complete, so a length can be spelled freely."""
        self.put(final, 1).put(2, 2)
        self.put(len(literals) - 257, 5).put(len(distances) - 1, 5).put(15, 4)
        lengths = [4] * 13 + [5] * 6
        for symbol in ORDER:
            self.put(lengths[symbol], 3)
        codes = canonical(lengths)
        for item in spelling if spelling is not None else literals + distances:
            symbol, value, count = item if isinstance(item, tuple) else (item, 0, 0)
            self.code(*codes[symbol]).put(value, count)
        return self


ORDER = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]


def canonical(lengths):
    codes, code = {}, 0
    for length in range(1, 16):
        for symbol, its in enumerate(lengths):
            if its == length:
                codes[symbol] = (code, length)
                code += 1
        code <<= 1
    return codes


def alphabet(count, **lengths):
    """`count` code lengths, zero but for those named `s<symbol>`."""
    result = [0] * count
    for name, length in lengths.items():
        result[int(name[1:])] = length
    return result


vectors = []  # (name, bytes, its text or None, the offset it is refused at)


def good(name, stream, text, zlib_agrees=True):
    data = stream.bytes()
    d = zlib.decompressobj(-15)
    try:
        assert d.decompress(data) + d.flush() == text and d.eof and not d.unused_data, name
        assert zlib_agrees, f"zlib accepts {name}"
    except zlib.error:
        assert not zlib_agrees, f"zlib refuses {name}"
    vectors.append((name, data, text, None))


def refused(name, stream):
    data = stream.bytes()
    offset = stream.last()
    try:
        # Behind enough zeros that no refusal is for want of input, zlib's later ones included.
        zlib.decompressobj(-15).decompress(data + b"\0" * 64)
        raise SystemExit(f"zlib accepts {name}")
    except zlib.error:
        pass
    vectors.append((name, data + b"\0" * 8, None, offset))


def compose():
    good("stored, empty", Stream().stored(b""), b"")
    good("stored", Stream().stored(b"stored"), b"stored")
    good("stored after a block ending mid-byte",
         Stream().fixed(0).literal(97).literal(256).stored(b"bc"), b"abc")
    good("fixed, empty", Stream(bytes([3, 0])), b"")
    good("fixed, every literal length", Stream().fixed().literal(0).literal(143).literal(144)
         .literal(255).literal(256), bytes([0, 143, 144, 255]))
    good("a match overlapping itself", Stream().fixed().literal(97).literal(98)
         .literal(261).code(1, 5).literal(256), b"ab" * 4 + b"a")
    good("the longest match", Stream().fixed().literal(97).literal(285).code(0, 5).literal(256), b"a" * 259)
    good("a match into an earlier block", Stream().stored(b"0123456789", 0).fixed()
         .literal(265).put(1, 1).code(6, 5).put(1, 2).literal(256), b"0123456789" + b"012345678901")

    good("dynamic, only the end of the block",
         Stream(bytes.fromhex("05c0810800000000207feb03")), b"")
    ab = alphabet(257, s97=2, s98=2, s256=1)
    good("dynamic, no distance code", Stream().dynamic(ab, [0]).code(2, 2).code(3, 2).code(0, 1), b"ab")
    run = alphabet(258, s97=1, s256=2, s257=2)
    good("dynamic, one distance code",
         Stream().dynamic(run, [1]).code(0, 1).code(3, 2).code(0, 1).code(2, 2), b"aaaa")
    good("a repeat across the two codes' lengths",
         Stream().dynamic(run, [2, 2, 2, 2], spelling=[(18, 86, 7), 1, (18, 127, 7), (18, 9, 7), 2, 2, (16, 1, 2)])
         .code(0, 1).code(3, 2).code(0, 2).code(2, 2), b"aaaa")

    # RFC 1951 lets a block declare all 32 distance codes, of which 30 and 31 may not be
    # used. zlib refuses more than 30.
    good("31 distance codes", Stream().dynamic(run, [1] + [0] * 30)
         .code(0, 1).code(3, 2).code(0, 1).code(2, 2), b"aaaa", zlib_agrees=False)
    good("32 distance codes, the last with a code", Stream().dynamic(run, [1] + [0] * 30 + [1])
         .code(0, 1).code(3, 2).code(0, 1).code(2, 2), b"aaaa", zlib_agrees=False)
    refused("dynamic distance symbol 31", Stream().dynamic(run, [1] + [0] * 30 + [1])
            .code(0, 1).code(3, 2).code(1, 1))

    refused("a block type of 3", Stream().put(7, 3))
    refused("a stored length unlike its complement", Stream().put(1, 8).put(1, 16).put(0xFFFF, 16))
    refused("fixed length symbol 286", Stream().fixed().literal(286))
    refused("fixed length symbol 287", Stream().fixed().literal(287))
    refused("fixed distance symbol 30", Stream().fixed().literal(257).code(30, 5))
    refused("fixed distance symbol 31", Stream().fixed().literal(257).code(31, 5))
    refused("a distance before the first byte", Stream().fixed().literal(97).literal(257).code(1, 5))
    refused("287 literal codes", Stream().put(1, 1).put(2, 2).put(30, 5).put(0, 5).put(0, 4))

    header = lambda: Stream().put(1, 1).put(2, 2).put(0, 5).put(0, 5).put(0, 4)
    refused("a code length code of too many codes", header().put(1, 3).put(1, 3).put(1, 3).put(0, 3))
    refused("a code length code left incomplete", header().put(1, 3).put(2, 3).put(0, 3).put(0, 3))
    refused("a code length code of one code", header().put(1, 3).put(0, 3).put(0, 3).put(0, 3))
    refused("an empty code length code", header().put(0, 12))
    refused("a repeat of no length", Stream().dynamic(ab, [0], spelling=[16]))
    refused("a repeat past the last length", Stream().dynamic(ab, [0], spelling=[(18, 127, 7), (18, 127, 7)]))
    refused("no end of block", Stream().dynamic(alphabet(257, s97=1, s98=1), [0]))
    refused("a literal code of too many codes", Stream().dynamic(alphabet(257, s97=1, s98=1, s256=1), [0]))
    refused("a literal code left incomplete", Stream().dynamic(alphabet(257, s97=2, s98=2, s256=2), [0]))
    refused("a lone literal code of two bits", Stream().dynamic(alphabet(257, s256=2), [0]))
    refused("a distance code of too many codes", Stream().dynamic(run, [1, 1, 1]))
    refused("a distance code left incomplete", Stream().dynamic(run, [2, 2]))
    refused("a lone distance code of two bits", Stream().dynamic(run, [2]))
    refused("the unassigned literal code", Stream().dynamic(alphabet(257, s256=1), [0]).code(1, 1))
    refused("the unassigned distance code", Stream().dynamic(run, [1]).code(0, 1).code(3, 2).code(1, 1))
    refused("a match with no distance code", Stream().dynamic(run, [0]).code(0, 1).code(3, 2).code(0, 1))


def words():
    """3000 bytes of words picked by a generator the test repeats."""
    names = "deflate window block match length distance literal code stream of the a".split()
    state, text = 1, ""
    while len(text) < 3000:
        state = (state * 1664525 + 1013904223) % 2**32
        text += names[(state >> 16) % len(names)] + " "
    return text[:3000].encode()


def skewed():
    """Symbols as frequent as the Fibonacci numbers, which gives codes of 15 bits."""
    counts = [1, 1]
    while len(counts) < 16:
        counts.append(counts[-1] + counts[-2])
    return b"".join(bytes([97 + i]) * count for i, count in enumerate(counts))


def loke_bytes(data):
    text = data.hex()
    if len(text) <= 80:
        return f'"{text}"'
    return "`" + "\n".join([""] + [text[i:i + 96] for i in range(0, len(text), 96)]) + "`"


def main():
    compose()
    lines = [HEAD]
    lines.append("COMPOSED :: []Vector{")
    for name, data, text, offset in vectors:
        if text is not None:
            shown = f"[]u8{{{', '.join(map(str, text))}}}" if len(text) <= 24 else None
            if shown is None:
                assert text == b"a" * 259
                want = f".run({{{text[0]}, {len(text)}}})"
            else:
                want = f".bytes({shown})" if text else ".bytes({})"
        else:
            want = f".refused({offset})"
        lines.append(f'\t{{"{name}", {loke_bytes(data)}, {want}}},')
    lines.append("};\n")
    for title, text in ("WORDS", words()), ("SKEWED", skewed()):
        lines.append(f"// Of {len(text)} bytes whose Adler-32 is 0x{zlib.adler32(text):08X}.")
        lines.append(f"{title} :: []string_view{{")
        for level, strategy, name in (
            (1, zlib.Z_DEFAULT_STRATEGY, "level 1"), (6, zlib.Z_DEFAULT_STRATEGY, "level 6"),
            (9, zlib.Z_DEFAULT_STRATEGY, "level 9"),
            (6, zlib.Z_HUFFMAN_ONLY, "Huffman only"), (6, zlib.Z_RLE, "runs only"), (6, zlib.Z_FIXED, "fixed"),
        ):
            if title == "SKEWED" and name != "Huffman only":
                continue
            c = zlib.compressobj(level, zlib.DEFLATED, 15, 8, strategy)
            lines.append(f"\t// {name}\n\t{loke_bytes(c.compress(text) + c.flush())},")
        lines.append("};\n")
    lines.append(TAIL)
    path = os.path.join(os.path.dirname(__file__), "..", "run", "lib_inflate_vectors.loke")
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines))


HEAD = '''package main;

import "core:checksum";
import "core:compress/deflate";
import "core:compress/zlib";
import "core:fmt";
import "core:slice";

// Written by tests/model/inflate_vectors.py, which says where each stream comes from.
// Do not edit.

Want :: union {
	bytes:   []u8,
	run:     (value: u8, count: int),
	refused: int, // as `Invalid_Data`, at this offset
}
Vector :: struct {
	name:   string_view,
	stream: string_view, // in hexadecimal
	want:   Want,
}
'''

TAIL = '''PREFIX :: "held before";

failures := 0;

fail :: proc(args: ..dyn fmt.Formattable) {
	failures += 1;
	fmt.println("FAILED", args);
}

from_hex :: proc(text: string_view) -> [dynamic]u8 {
	bytes: [dynamic]u8 = {};
	high := -1;
	foreach (c in text.bytes()) {
		if (c == '\\n') { continue; }
		digit := int(c) - ('0' if c <= '9' else 'a' - 10);
		if (high < 0) {
			high = digit;
		} else {
			bytes.append(u8(16*high + digit));
			high = -1;
		}
	}
	return bytes;
}

// `stream` inflated behind a prefix, which must stay whatever happens. An error
// leaves nothing else, and success leaves the bytes after it.
inflate :: proc(name: string_view, stream: []u8, limit: int) -> Result((used: int, bytes: [dynamic]u8), deflate.Error) {
	out: [dynamic]u8 = {};
	out.append(..PREFIX.bytes());
	outcome := deflate.decompress_into(stream, inout out, limit);
	if (!slice.equal(out[:PREFIX.len()], PREFIX.bytes())) { fail(name, "wrote over the prefix"); }
	added: [dynamic]u8 = {};
	added.append(..out[PREFIX.len():]);
	if (added.len() > limit) { fail(name, "went over the limit"); }
	switch (outcome) {
	case .ok(used): return .ok({used, move(added)});
	case .err(error):
		if (added.len() > 0) { fail(name, "left output behind an error"); }
		return .err(error);
	}
}

expect_error :: proc(name: string_view, stream: []u8, limit: int, code: deflate.Code, offset: int) {
	switch (inflate(name, stream, limit)) {
	case .ok: fail(name, "was accepted");
	case .err(error): if (error.code != code || error.offset != offset) { fail(name, "got", error, "want", code, offset); }
	}
}

// A valid stream: its bytes at exactly their number as the limit, what follows it
// left alone, a limit one lower, and every shorter piece of it.
accepted :: proc(name: string_view, stream: []u8, want: []u8) {
	longer: [dynamic]u8 = {};
	longer.append(..stream);
	longer.append(0xA5);
	foreach (source in ([][]u8){stream, longer[:]}) {
		switch (inflate(name, source, want.len())) {
		case .ok(got):
			if (got.used != stream.len()) { fail(name, "took", got.used, "of", stream.len()); }
			if (!slice.equal(got.bytes[:], want)) { fail(name, "gave the wrong bytes"); }
		case .err(error): fail(name, "got", error);
		}
	}
	switch (deflate.decompress(longer[:], want.len())) {
	case .ok: fail(name, "ignored what follows it");
	case .err(error): if (error.code != .Trailing_Data || error.offset != stream.len()) { fail(name, "trailing", error); }
	}
	if (want.len() > 0) {
		switch (inflate(name, stream, want.len() - 1)) {
		case .ok: fail(name, "ignored its limit");
		case .err(error): if (error.code != .Limit_Exceeded) { fail(name, "limited", error); }
		}
	}
	foreach (count in 0 ..< stream.len()) {
		expect_error(name, stream[:count], want.len(), .Unexpected_End, count);
	}
}

// Each bit of a stream flipped: any answer within the limit but a panic.
flipped :: proc(name: string_view, stream: []u8, limit: int) {
	bytes: [dynamic]u8 = {};
	bytes.append(..stream);
	foreach (bit in 0 ..< 8*bytes.len()) {
		mask := u8(1) << uint(bit % 8);
		bytes[bit / 8] ~= mask;
		_ = inflate(name, bytes[:], limit);
		bytes[bit / 8] ~= mask;
	}
}

// zlib's streams of one text, whose header and checksum are cut off for `accepted`.
// Only the first has its bits flipped, which is most of the test's time.
from_zlib :: proc(name: string_view, streams: []string_view, want: []u8) {
	fmt.println(name, checksum.Adler32.of(want));
	foreach (hex, i in streams.indexed()) {
		stream := from_hex(hex);
		switch (zlib.decompress(stream[:], want.len())) {
		case .ok(got): if (!slice.equal(got[:], want)) { fail(name, i, "gave the wrong bytes"); }
		case .err(error): fail(name, i, "got", error);
		}
		raw := stream[2 : stream.len() - 4];
		accepted(name, raw, want);
		if (i == 0) { flipped(name, raw, 4*want.len()); }
	}
}

words :: proc() -> [dynamic]u8 {
	names := []string_view{
		"deflate", "window", "block", "match", "length", "distance", "literal", "code", "stream", "of", "the", "a",
	};
	text: [dynamic]u8 = {};
	state := u32(1);
	for (text.len() < 3000) {
		state = state *% 1664525 +% 1013904223;
		text.append(..names[int((state >> 16) % u32(names.len()))].bytes());
		text.append(' ');
	}
	text.resize(3000);
	return text;
}

skewed :: proc() -> [dynamic]u8 {
	text: [dynamic]u8 = {};
	count, next := 1, 1;
	foreach (i in 0 ..< 16) {
		foreach (_ in 0 ..< count) { text.append(u8('a' + i)); }
		count, next = next, count + next;
	}
	return text;
}

main :: proc() {
	foreach (vector in COMPOSED) {
		stream := from_hex(vector.stream);
		switch (vector.want) {
		case .bytes(want): accepted(vector.name, stream[:], want);
		case .run(run):
			want: [dynamic]u8 = {};
			foreach (_ in 0 ..< run.count) { want.append(run.value); }
			accepted(vector.name, stream[:], want[:]);
		case .refused(offset): expect_error(vector.name, stream[:], 100, .Invalid_Data, offset);
		}
		flipped(vector.name, stream[:], 1000);
	}
	fmt.println("composed", COMPOSED.len());

	from_zlib("words", WORDS, words()[:]);
	from_zlib("skewed", SKEWED, skewed()[:]);
	fmt.println("failures", failures);
}
'''

if __name__ == "__main__":
    main()
