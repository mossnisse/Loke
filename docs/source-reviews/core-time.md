# Review of `core/time`

Scope: `time.loke`, `calendar.loke`, `text.loke`, `zone.loke`, `tzif.loke`, and the two in-package test files, against [standard-library.md "`core:time`"](../standard-library.md#coretime).

Every rewrite below marked *tested* was applied to a copy of the package and built with the package's own tests (`lokec core\time -test`, 24 passing), [tests/run/lib_time.loke](../../tests/run/lib_time.loke) and [tests/run/lib_time_zone.loke](../../tests/run/lib_time_zone.loke) against their expected output, and a 154-line differential run of the parsers and duration printing over edge inputs. Together they took the package from 2,934 lines to 2,873. The Linux branch of `zone.loke` cannot be built on this host, so proposals inside it are checked only as isolated probes of the language feature they use.

## Findings

### P2. Twelve ordering operators restate the language's comparison fallback

`Time`, `Date`, `Time_Of_Day`, and `Date_Time` each declare `<`, `<=`, `>`, and `>=`: [time.loke](../../core/time/time.loke#L151-L154), [`Date`](../../core/time/calendar.loke#L110-L113), [`Time_Of_Day`](../../core/time/calendar.loke#L146-L149), [`Date_Time`](../../core/time/calendar.loke#L191-L196). [design.md "Operator declarations"](../design.md#operator-declarations) gives `>`, `<=`, and `>=` to any type that declares `<`, as `right < left`, `!(right < left)`, and `!(left < right)`. `Date_Time`'s three are those expressions written out. `Ordered` asks only for `==` and `<` ([interfaces.loke](../../base/interfaces/interfaces.loke#L22-L25)). No other `core` package declares `<=`, `>`, or `>=`.

Delete the twelve `less_equal`, `greater`, and `greater_equal` procedures. *Tested*: with only `less` left, all six comparisons on the four types give the same answers, `slice.sort` sorts a `[]Date`, and the regenerated `api.loki` differs by exactly those twelve entries (24 lines). The comment above `Time.less`, "so each ordering is declared", and the sentence in [standard-library.md "The calendar"](../standard-library.md#the-calendar) that the types "declare `<`, `<=`, `>`, and `>=`" then say "declare `<`". The named forms, `Date.less_equal(a, b)`, go away, so the change needs an upgrade note; the operators themselves do not change.

### P2. `Styled.format` selects its printer with a seven-arm `when` chain

[`Styled($T).format`](../../core/time/text.loke#L50-L70) tests `T` against six types in turn to call `put_duration`, `put_time`, and so on. The seven `put_*` procedures already differ only in the type of their second parameter, which is what an [overload group](../design.md#explicit-procedure-overloading) resolves. A group declared in `impl Text` replaces the chain (*tested*):

```loke
impl Styled($T) {
	format :: proc(self, writer: fmt.Writer, options: fmt.Options) {
		text := Text{};
		text.put_value(self.value, self.style);
		text.send(writer);
	}
}

impl Text {
	put_value :: proc{
		put_duration, put_time, put_offset_date_time, put_date_time, put_date, put_time_of_day, put_offset,
	}
```

The chain's fifteen lines become one call and a three-line group, and a type added to `styled`'s `where` clause without a printer fails at the group, not by falling into the chain's final `else` and calling `put_offset`.

### P2. A zone history is searched twice and then scanned from its start

[`history_offset`](../../core/time/zone.loke#L216-L228) binary-searches the sorted changes. [`resolve_in`](../../core/time/zone.loke#L339-L347) calls it for `low`, then walks every change of the file to find those between `low` and `high`, then calls it again for `high` only to learn whether `high` is past the last change. The search already knows where the walk should start, and the walk's end answers the second question. Make the search a helper that returns an index (*tested*):

```loke
// The index of the first change after `utc`, or the count when none is.
@(private)
first_after :: proc(changes: []Change, utc: i128) -> int {
	low := 0;
	high := changes.len();
	for (low < high) {
		middle := (low + high) / 2;
		if (changes[middle].at <= utc) { low = middle + 1; } else { high = middle; }
	}
	return low;
}

history_offset :: proc(history: ^History, utc: i128) -> Option(int) {
	next := first_after(history^.changes[:], utc);
	if (next == history^.changes.len()) { return .none; }
	return .some(history^.first if next == 0 else history^.changes[next - 1].offset);
}
```

and in `resolve_in`:

```loke
changes := rules.history.changes[:];
next := first_after(changes, low);
if (next < changes.len()) {
	with_candidate(inout candidates, rules.history.first if next == 0 else changes[next - 1].offset);
	for (; next < changes.len() && changes[next].at <= high; next += 1) {
		with_candidate(inout candidates, changes[next].offset);
	}
}
// From the last change on, the year rules.
if (next == changes.len()) {
```

Searching the whole slice removes `history_offset`'s separate test for an empty history or an instant past the last change, and with it the comment "The first change after `utc`, which the last one is", which is hard to read. `resolve` then does one search and visits the zero to two changes within a day of the time. The gain is in the code: a zone file has a few hundred changes at most and reading it costs far more than the scan (see [Structure and cost](#structure-and-cost)); this was not measured.

### P2. The decimal sign and its digits are read in three places

[`Scanner.nanoseconds`](../../core/time/text.loke#L418-L424) takes `.` or `,` and calls `fraction`; [`Scanner.number`](../../core/time/text.loke#L512-L514) takes `.` or `,` and calls `fraction`; [`fraction`](../../core/time/text.loke#L426-L432) reads the digits. Let `fraction` take the sign itself and answer no digits without one. `nanoseconds` and the `if` in `number` go, since `fraction_of` of no digits is zero (*tested*):

```loke
// The digits after `.` or `,`, at least one; none without the sign.
fraction :: proc(self: inout) -> Result([]u8, Parse_Error) {
	if (!self.take('.') && !self.take(',')) { return self.bytes[self.at:self.at]; }
	start := self.at;
	for (self.peek() in '0' ..= '9') { self.at += 1; }
	if (self.at == start) { return .err(.Invalid_Syntax); }
	return self.bytes[start:self.at];
}
```

`time_of_day` reads `nanosecond := fraction_of(self.fraction() or_return, u64(SECOND));` and `number` reads `number.fraction = self.fraction() or_return;`. About ten lines go.

### P3. `text.loke` casts every character literal and writes every loop as a three-part `for`

`text.loke` has 68 `u8('x')` casts on 50 lines, as in `self.put(u8('-'))` and `self.take(u8('T'))`. An unfixed rune constant converts to a built-in integer type where one is expected ([design.md "Implicit type conversions"](../design.md#implicit-type-conversions)), and [tzif.loke](../../core/time/tzif.loke#L241-L262) in the same package writes `self.take('<')` and `byte >= 'A'`. Every cast in `text.loke` can go, including `'0' + u8(rest % 10)` and `self.put('-' if offset.east < 0 else '+')` (*tested*). The three digit tests, `self.peek() >= u8('0') && self.peek() <= u8('9')` at [L429](../../core/time/text.loke#L429) and [L505](../../core/time/text.loke#L505) and its negation at [L411](../../core/time/text.loke#L411), read as `self.peek() in '0' ..= '9'` ([design.md "Ranges"](../design.md#ranges)).

Eight loops in `text.loke` are written `for (; condition; )` ([L99](../../core/time/text.loke#L99), [L337](../../core/time/text.loke#L337), [L528](../../core/time/text.loke#L528), and others), as are [tzif.loke L307](../../core/time/tzif.loke#L307) and [zone.loke L262](../../core/time/zone.loke#L262), while `zone.loke` and `tzif.loke` elsewhere write `for (condition)`. Use the one-part form throughout.

### P3. Two's complement is worked out by hand in four places

- [`parse_duration`](../../core/time/text.loke#L322-L328) has three branches and two hexadecimal limits to negate a `u64` magnitude. `to_time` already reaches for 128 bits; here that gives `value := -i128(magnitude) if negative else i128(magnitude); return Duration(math.to(i64, value) or_return .Out_Of_Range);` (*tested*, including both ends of the range and one past each).
- [`put_duration`](../../core/time/text.loke#L195) computes the magnitude as `u64(-(i64(value) + 1)) + 1`; `u64(i128(value) if value >= 0 else -i128(value))` says it directly (*tested*).
- [`read_signed`](../../core/time/tzif.loke#L145-L151) decodes four and eight bytes with shifts and a complement. `math.wrap` keeps the low bits: `return i64(math.wrap(i32, value)) if size == 4 else math.wrap(i64, value);` (*tested*).
- The test helper [`put_big_endian`](../../core/time/tzif_test.loke#L61) is `bits := math.wrap(u64, value);` (*tested*).

### P3. Helpers the package already has are written out again

- [`Offset_Date_Time.to_time`](../../core/time/calendar.loke#L246-L250) spells out `wall_nanoseconds(self.date_time) - i128(self.offset.east) * WIDE_MINUTE`, which [zone.loke](../../core/time/zone.loke#L237-L240) defines. `WIDE_DAY` and `WIDE_MINUTE` ([L234](../../core/time/zone.loke#L234-L235)) repeat the digits of `NANOSECONDS_PER_DAY` and `MINUTE`; define them as `i128(NANOSECONDS_PER_DAY)` and `i128(i64(MINUTE))`, and move the three declarations beside `NANOSECONDS_PER_DAY` in `calendar.loke`.
- [`year_of`](../../core/time/zone.loke#L243-L247) floors a division by hand; `math.floor_div` takes an `i128`: `return civil_from_days(i64(math.floor_div(nanoseconds, WIDE_DAY))).year;`.
- [`confirm_leap`](../../core/time/text.loke#L495) writes `((m - e) % 60 + 60) % 60`; the package uses `math.floor_mod` for this everywhere else.
- [`system_rule`](../../core/time/zone.loke#L491) writes `math.max(0, math.min(year, 9999))` for `math.clamp(year, 0, 9999)`.
- [`Posix_Text.date`](../../core/time/tzif.loke#L302-L311) turns a `Jn` day into a month and day with a loop that calls `days_in_month(2001, Month.from_int(...) or_else Month.December)` twice a step. The calendar does this: `civil := civil_from_days(days_from_civil(2001, 1, 1) + i64(day - 1));` then `transition.month = civil.month; transition.day = civil.day;`. The fallback to December, which cannot happen, goes with the loop.

All five *tested*.

### P3. `whole_minutes` checks its range twice

[`whole_minutes`](../../core/time/tzif.loke#L156-L164) rejects seconds beyond `MAX_OFFSET_SECONDS`, which is `MAX_OFFSET_MINUTES * 60 + 29`, then rounds, then rejects minutes beyond `MAX_OFFSET_MINUTES`. After the first check the largest magnitude rounds to exactly `MAX_OFFSET_MINUTES`, so the second never fires. Keep the check on the result and drop the first with its constant (*tested*); its inputs are a 32-bit field and a parsed clock of at most 24 hours, so negating them cannot overflow:

```loke
whole_minutes :: proc(seconds: i64) -> Option(int) {
	magnitude := (int(seconds if seconds >= 0 else -seconds) + 30) / 60;
	if (magnitude > MAX_OFFSET_MINUTES) { return .none; }
	return magnitude if seconds >= 0 else -magnitude;
}
```

### P3. The basic or extended format is decided in three places

[`Scanner.date`](../../core/time/text.loke#L438) decides after the year, [`parse_time_of_day`](../../core/time/text.loke#L298-L299) by looking at byte 2 before scanning, and [`parse_offset`](../../core/time/text.loke#L307) by looking at byte 3. All three ask whether the first place a separator can stand holds one, and `separator` is called at exactly that place. Let it decide on its first call (*tested*; the differential run covers short and mixed inputs):

```loke
separator :: proc(self: inout, byte: u8) -> Status(Parse_Error) {
	if (!self.decided) {
		self.decided = true;
		self.basic = self.peek() != byte;
	}
	if (!self.basic && !self.take(byte)) { return .err(.Invalid_Syntax); }
	return .ok;
}
```

`Scanner` gains a `decided` field, and the two entry points lose their index arithmetic, which depends on knowing that an hour is two bytes and a sign and hour three.

### P3. `zone_file` and `local_tzif` spend switches on two-way choices

[`zone_file`](../../core/time/tzif.loke#L213-L225) takes `directory: Option(string)` and treats `.none` and an empty string alike, with a `switch` to tell them apart from a name. A `string_view` that is empty when there is no directory removes the switch, and splitting the secure test by whether the name is absolute removes the second `starts_with(name, "/")` (*tested*, with the test's `.some(strings.copy("/opt/zones"))` and `.none` arguments becoming `"/opt/zones"` and `""`):

```loke
zone_file :: proc(name: string_view, directory: string_view, secure: bool) -> Option(string) {
	if (secure && strings.contains(name, "../")) { return .none; }
	if (strings.starts_with(name, "/")) {
		if (secure && name != "/etc/localtime" && !strings.starts_with(name, "/usr/share/zoneinfo/")) { return .none; }
		return strings.copy(name);
	}
	return strings.join([]string_view{"/usr/share/zoneinfo" if directory.len() == 0 else directory, name}, "/");
}
```

[`local_tzif`](../../core/time/zone.loke#L611-L618) nests two switches with empty `.none` arms to say "if there is a path and it reads, return the zone". [Conditional patterns](../design.md#conditional-patterns) say it in three lines, with `directory or_else ""` for the argument:

```loke
if (case .some(path) = zone_file(name, directory or_else "", secure)) {
	if (case .some(zone) = read_tzif(path)) { return zone; }
}
```

The same form replaces the four-line switch at the top of [`offset_in`](../../core/time/zone.loke#L273-L276) (*tested*) and the one around `rt_open` in [`read_tzif`](../../core/time/zone.loke#L631-L635). The `local_tzif` and `read_tzif` rewrites compile as a probe on Windows but were not built in place.

### P3. `zone.loke` imports four packages that only its Linux half uses

[`zone.loke`](../../core/time/zone.loke#L15-L20) imports `core:cstrings`, `core:os`, `core:strings`, and `core:unsafe` at the top; every use is inside the `else` of [`when (LOKE_OS == .Windows)`](../../core/time/zone.loke#L556). A `when` at file scope may hold imports ([design.md "when statement"](../design.md#when-statement)). Moving the four into the `else` branch builds and passes on Windows, which confirms the Windows half needs none of them. A Windows program that imports `core:time` then no longer brings in `core:os` and `core:cstrings`, nor `core:encoding/utf16` and `core:io` through them. A timing of a small build before and after was within noise.

### P3. `put_duration` and `Scanner.duration` spell out choices that differ only in constants

The three sub-second arms of [`put_duration`](../../core/time/text.loke#L198-L212) print a quotient, a fraction, and a unit name, differing in the unit, its digits, and the name. Choosing those first leaves one copy of the printing (*tested*; a fraction of zero places prints nothing, so nanoseconds need no arm of their own):

```loke
unit, places, name := u64(MILLISECOND), 6, "ms";
if (magnitude < u64(MICROSECOND)) {
	unit, places, name = 1, 0, "ns";
} else if (magnitude < u64(MILLISECOND)) {
	unit, places, name = u64(MICROSECOND), 3, "µs";
}
self.put_number(magnitude / unit, 1);
self.put_fraction(magnitude % unit, places, 0, true);
self.put_text(name);
```

In [`Scanner.duration`](../../core/time/text.loke#L531-L536), a placeholder `unit := Unit.Hour` followed by an `if`/`else` that assigns it is `unit := (self.iso_unit(timed) if iso else self.unit()) or_return;` (*tested*).

### P3. A `Date` gives its year, month, and day only one at a time

[`Date.year`, `month`, and `day`](../../core/time/calendar.loke#L57-L63) each run `civil_from_days`. The form the specification itself recommends for a custom layout, `fmt.zero_pad(date.day(), 2), ".", fmt.zero_pad(int(date.month()), 2), ".", date.year()` in [standard-library.md "`core:time`"](../standard-library.md#coretime), converts the same day count three times. Inside the package `put_date` and `add_months` call `civil_from_days` once and read all three. Add the inverse of `from_components`, in the shape `iso_week` already has:

```loke
/// The year, month, and day, from one conversion.
components :: proc(self) -> (year: int, month: Month, day: int) {
```

If `civil_from_days` returns the `Month` itself, `month()` and `components()` share the one `Month.from_int(...) or_else panic(...)`, which is now written at [calendar.loke L60](../../core/time/calendar.loke#L60), [L98](../../core/time/calendar.loke#L98), and [zone.loke L257](../../core/time/zone.loke#L257). The cost saved is two conversions of about ten constant divisions each; it was not measured.

### P3. `@(private)` is repeated on the methods of two private types

Every method of [`Posix_Text`](../../core/time/tzif.loke#L233-L321) and [`Rules.for_year`](../../core/time/zone.loke#L180) carries `@(private)`, though the types are private. The methods of `Text` and `Scanner`, private types in the same package, carry none. Removing the eight attributes leaves the generated `api.loki` unchanged (*tested*). `Date_Time.moved` needs its attribute, since `Date_Time` is public.

### P3. The package's documentation is four file headers in file-name order

`lokec -api` joins each file's `/** */` header, so [`api.loki`](../../core/time/api.loki#L3-L25) opens with the calendar's sentence, then "ISO 8601 text.", and reaches the package's overview third. `time.loke`'s header already names everything the others do. Keep the doc comment there, add to it the two facts the others carry (each parser reads back what its type prints; `Zone.resolve` and `Zone.at` handle gaps and overlaps), and make the headers of `calendar.loke`, `text.loke`, and `zone.loke` ordinary `//` comments, as `tzif.loke`'s is. `core/strings` has the same pattern, so this may be better settled once for all packages.

## Structure and cost

- **The system zone is read on every use, and that dominates.** `Zone.offset_at`, `to_local`, `resolve`, and `at` on the system zone ask Windows for the setting and one or two years' rules, or on Linux read two environment variables, build a path, open, read, and parse the TZif file into a fresh `[dynamic]Change`. [comments.md](../comments.md) records this as a deliberate choice at about 9 to 10 µs a use. Next to it the package's own work is small, so I do not recommend changing `resolve_in`'s heap-allocated candidate list, the year arithmetic `offset_in` repeats (`year_of`, two `year_start`s, and each transition's `days_from_civil` twice), or [`leap_correction`](../../core/time/tzif.loke#L124-L132), which rescans the sorted leap records for every transition but only for `right/` files with 27 records. A program that converts many instants to local time has no way to read the rules once; a loaded zone value, which [named time zones](../future-plans.md#named-time-zones) will need anyway, would be the place for that.
- **Linux reads the file through its own `open`, `read`, and `close` bindings.** `core:fs` imports `core:time`, so the package cannot use it, and `core:os` has no files. The bindings should stay.
- **The `Rules` shape is sound.** One evaluator serves Windows' per-year rules, a TZif history with a footer rule, and the tests' given rules. The two-entry cache in `for_year` matches what a use asks for, and the `given` variant of `Rule_Source` is a cheap seam for tests. `resolve` by trying offsets, the 128-bit wall arithmetic, and Hinnant's day-count routines are well chosen.
- **`Text` should stay.** A 48-byte buffer written in one `write` is simpler than routing through `fmt.zero_pad`. The field sequences in `put_date`, `put_time_of_day`, `Scanner.date`, and `Scanner.time_of_day` are five plain lines each; a helper taking a list of fields and a separator would not be shorter or clearer.
- **Five of the `parse_*` entry points share a four-line shape** (make a scanner, read, check the end, return). Folding them needs a method passed as a value and saves one line each; not recommended.
- **`Scanner` and `Posix_Text` are two cursors with the same `peek` and `take`.** Their grammars share no productions, so merging them would mix ISO 8601 state into TZ-string parsing. The small step worth taking is giving `Scanner` the `ended` that `Posix_Text` has, for the `self.at == self.bytes.len()` written at [L274](../../core/time/text.loke#L274), [L402](../../core/time/text.loke#L402), [L527](../../core/time/text.loke#L527), and [L528](../../core/time/text.loke#L528).
- **`trim` and `is_space` duplicate `core:strconv`'s private `trim_ascii_space`** ([strconv.loke](../../core/strconv/strconv.loke#L404-L421)), which tests the same six bytes as `value == ' ' || (value >= 0x09 && value <= 0x0D)`. Sharing it needs a public home both can import, and `strconv` imports only `core:unsafe`. `strings.trim_space` is not a substitute: it trims Unicode white space.
- **The tests are tight.** `offset_given`/`resolve_given`, `offset_with`/`resolve_with`, and `offset_of_system` are five two-line helpers that differ in how the `Rules` is built and in the instant's type; merging them would lengthen every assertion. The long `Option(Offset_Date_Time).some({...})` and `Resolution.unique(...)` spellings are required: `== .some(value)` with a payload does not infer its type (`L0385`). Two small things: [`malformed_files_are_none`](../../core/time/tzif_test.loke#L158-L165) builds `good` and `wrong` from the same expression twice, and the Windows tests build `Rules{source = .system(zone)}` inline twice ([L362](../../core/time/zone_test.loke#L362), [L395](../../core/time/zone_test.loke#L395)) beside a helper that does the same for offsets.
- **No bug was found.** One oddity seen in passing: when a rule's two transitions fall at the same instant, [`offset_in_year`](../../core/time/zone.loke#L313) answers daylight saving all year and [`year_end_offset`](../../core/time/zone.loke#L301) answers standard time. No rule Windows or a TZ string writes is known to do that, and it was not pursued.
