# Loke language design

This document is the normative specification of Loke. [grammar.md](grammar.md)
defines the formal syntax, [comments.md](comments.md) collects non-normative
design rationale, [open-questions.md](open-questions.md) records open questions
and unresolved findings, and [known-gaps.md](known-gaps.md) records where the
current compiler does not yet implement what is written here.

For a guided introduction, use the [tutorials](../tutorials/README.md). Within this
reference, [Type conversion](#type-conversion), [Value semantics and the
ownership rule](#value-semantics-and-the-ownership-rule), and [Borrows and
lifetimes](#borrows-and-lifetimes) define rules shared by the individual
features. Library APIs, including those of the packages these rules name, are
documented in [standard-library.md](standard-library.md).

Headings are cited by name from source comments and checked by
`check-citations.ps1`; renaming or removing one is an interface change.

## Contents

- [A first program](#a-first-program)
- [1. Source Structure](#1-source-structure)
  - [File format](#file-format)
  - [Code blocks](#code-blocks)
  - [Identifiers](#identifiers)
  - [Predeclared names](#predeclared-names)
  - [Literals](#literals)
  - [Comments](#comments)
- [2. Types & Values](#2-types--values)
  - [Primitive types](#primitive-types)
  - [String types and views](#string-types-and-views)
  - [Pointer types](#pointer-types)
  - [Sequence types](#sequence-types)
  - [SIMD vectors](#simd-vectors)
  - [Map types](#map-types)
  - [Structured and algebraic types](#structured-and-algebraic-types)
  - [Procedure and meta types](#procedure-and-meta-types)
- [3. Methods, Operators & Interfaces](#3-methods-operators--interfaces)
  - [Methods and abstractions](#methods-and-abstractions)
  - [Interfaces and polymorphism](#interfaces-and-polymorphism)
- [4. Declarations & Storage Duration](#4-declarations--storage-duration)
  - [Variable declarations](#variable-declarations)
  - [Constant declarations](#constant-declarations)
- [5. Expressions & Operators](#5-expressions--operators)
  - [Operators](#operators)
- [6. Statements & Control Flow](#6-statements--control-flow)
  - [Assignment statements](#assignment-statements)
  - [Control flow statements](#control-flow-statements)
- [7. Procedures & Functions](#7-procedures--functions)
  - [Procedures](#procedures)
  - [Generics](#generics)
- [8. Ownership & Lifetimes](#8-ownership--lifetimes)
  - [Borrows and lifetimes](#borrows-and-lifetimes)
- [9. Packages & Visibility](#9-packages--visibility)
  - [Packages](#packages)
- [10. Runtime & Interop](#10-runtime--interop)
  - [Built-in constants, values, and procedures](#built-in-constants-values-and-procedures)
  - [Error handling](#error-handling)
  - [Panics and unwinding](#panics-and-unwinding)
  - [Memory and program services](#memory-and-program-services)
  - [Concurrency and the memory model](#concurrency-and-the-memory-model)
  - [Foreign system](#foreign-system)
- [Appendices](#appendices)
  - [Conditional compilation](#conditional-compilation)
  - [Compile-time built-ins](#compile-time-built-ins)
  - [Attributes](#attributes)
  - [Analysis guarantees](#analysis-guarantees)
  - [Required diagnostics](#required-diagnostics)
  - [Glossary](#glossary)
  - [Library types assumed by this specification](#library-types-assumed-by-this-specification)

## A first program

This program creates a list of points and prints them, or reports an error if a
coordinate is negative. It introduces features explained in the sections below.

```loke
package main;

import "core:fmt";

// A record, with an inherent method and an operator.
Point :: struct { x, y: int }

impl Point {
	shifted :: proc(self, dx, dy: int) -> Point { return {self.x + dx, self.y + dy}; }

	add :: operator(+) proc(left, right: Point) -> Point {
		return {left.x + right.x, left.y + right.y};
	}
}

Grid_Error :: enum { Off_Grid }

// Failure is a type, not a trailing flag.
checked :: proc(x, y: int) -> Result(Point, Grid_Error) {
	if (x < 0 || y < 0) { return .err(.Off_Grid); }
	return .ok(Point{x, y});
}

// `or_return` propagates the failure of a fallible call out of this procedure.
corners :: proc(width, height: int) -> Result([dynamic]Point, Grid_Error) {
	points: [dynamic]Point = {};           // owns its storage; released at scope exit
	points.append(checked(0, 0) or_return);
	points.append(checked(width, height) or_return);
	return .ok(points);                    // ownership transfers to the caller
}

main :: proc() {
	target := Point{0, 0}.shifted(3, 4) + Point{1, 1};
	fmt.println("target", target.x, target.y);

	switch (corners(8, 8)) {
	case .ok(outcome):
		foreach (p, i in outcome.indexed()) { fmt.println(i, p.x, p.y); }
	case .err(outcome):
		fmt.eprintln("error:", outcome);
	}
}
```

```text
target 4 5
0 0 0
1 8 8
```

This is [examples/tour.loke](../examples/tour.loke); the test suite compiles it and
checks the block above still matches it. The other programs there each exercise
one part of the language in more depth.

# 1. Source Structure

*Grammar: [Lexical structure](grammar.md#lexical-structure), [Source
files](grammar.md#source-files).*

## File format

A Loke source file is UTF-8 without a byte order mark (BOM). A line ends with a
newline (LF) or a carriage return followed by a newline (CRLF); a carriage
return anywhere else is an error.

## Code blocks

A code block uses braces (`{}`) and creates a scope for its local variables.

### Statements

Most statements end with a semicolon (`;`). A statement omits the semicolon when
its outermost form ends in a declaration or statement block, so the closing `}`
terminates:

- `if`, `for`, `foreach`, `switch`, and `when`
- a block, deferred block, or `parallel` block
- procedure, record, interface, procedure-group, and brace-bodied operator
  definitions
- top-level `impl` and `foreign` blocks

An expression statement always needs a semicolon, including when it ends in a
composite literal like `Point{1, 2}`: those braces are part of a value, not a
block.

An expression statement must do more than compute a value. It is a call, an
[`or_return`](#or_return-operator), or an [`or_else`](#or_else-expression)
whose fallback leaves or is a call that [never
returns](#diverging-procedures). Any other expression written as a statement is
an error; `_ = value;` evaluates one and discards it.

A lone `;` is an empty statement, valid anywhere including file scope. A
semicolon after a brace-bodied form is thus a separate empty statement:

```loke
Marker :: struct {}
Tag :: struct {};   // the trailing `;` is a separate empty declaration
x :: Point{1, 2};   // a composite-literal expression still needs `;`
```

Newlines never terminate statements; the compiler does not insert semicolons.

### Control-flow headers

Each control-flow statement (`if`, `for`, `foreach`, `switch`, `when`) has a
parenthesized header and a braced body. An unbraced body is not allowed.

```loke
if (x >= 0) { }
for (i := 0; i < 10; i += 1) { }
foreach (value in values) { }
switch (value) { }
when (LOKE_DEBUG) { }
```

## Identifiers

Identifiers are case-sensitive, ASCII only, and match `[A-Za-z_][A-Za-z0-9_]*`.
The identifier `_` discards a value without creating a binding. Comments and
literals may contain any Unicode.

## Predeclared names

`true`, `false`, and `nil` are **reserved**: they cannot name a declaration,
parameter, capture, loop binding, or pattern binding reached by name lookup.

Names reached through selectors are exempt. Reserved names and
[keywords](grammar.md#keywords) may name fields, enum members, union variants,
record type labels, `impl` members, and interface slots. For example,
`S :: struct { true: int }`, `E :: enum { nil, other }`,
`Token :: struct { type: Kind, in: int }`, `.default`, and `a.union(b)` are
legal.

Every other predeclared name may be shadowed by a declaration like any other
name. They are:

- types: `bool`, `int`, `i8`, `i16`, `i32`, `i64`, `i128`, `uint`, `u8`, `u16`,
  `u32`, `u64`, `u128`, `uintptr`, `byte`, `f16`, `f32`, `f64`, `rune`,
  `string`, `string_view`, `cstring_view`, `rawptr`, `typeid`, `Allocator`,
  and `Allocator_Error`;
- generic and marker types: `Unit`, `Option`, `Result`, `Status`, `Range`,
  `Simd`, `Box`, `Shared`, `Weak`, and `Uninit`;
- operations: `assert`, `panic`, `static_assert`, `build_config`,
  `source_location`, `caller_location`, `size_of`, `align_of`, `offset_of`,
  `is_copyable`, `is_union`, `type_of`, `typeid_of`, `type_info_of`,
  `fields_of`, `enum_values_of`, `variants_of`, `make`, `try_make`, `free_all`,
  `drop`, `exchange`, `box`, `try_box`, `shared`, and `try_shared`;
- [build constants](#build-constants): `LOKE_ARCH`, `LOKE_OS`, `LOKE_ENDIAN`,
  `LOKE_BUILD_MODE`, `LOKE_DEBUG`, `LOKE_OPTIMIZATION_MODE`, `LOKE_LOG_LEVEL`,
  `LOKE_VENDOR`, and `LOKE_VERSION`;
- interfaces: `Equatable`, `Ordered`, `Hashable`, `Numeric`, `Integral`,
  `Cloneable`, `Callable`, `Iterator`, `Iterable`, `Reverse_Iterable`,
  `Mutable_Iterable`, `Sequence`, `Mutable_Sequence`, and `Growable_Sequence`.

The interfaces are the [standard interface
catalogue](standard-library.md#standard-interface-catalogue). Each name is the
declaration that package makes, not a second interface: after
`import "base:interfaces";`, `interfaces.Sequence` and `Sequence` are one
interface, and the qualified name still reaches it in a package whose own
`Sequence` shadows the predeclared one.

`type` and `move` are keywords, not predeclared names.

## Literals

### String and character literals

A string literal uses double quotes, a character literal single quotes, and `\`
starts an escape sequence. A raw string literal is enclosed in backticks and has
no escapes.

```loke
"This is a string"
'A'
'\n'                       // newline character
"C:\\Windows\\notepad.exe"
`C:\Windows\notepad.exe`   // raw string, no escapes
```

`s.len()` returns the byte length of a string; if `s` is a compile-time
constant, so is the result.

#### Escape characters

- `\a` - bell (BEL)
- `\b` - backspace (BS)
- `\e` - escape (ESC)
- `\f` - form feed (FF)
- `\n` - newline
- `\r` - carriage return
- `\t` - tab
- `\v` - vertical tab (VT)
- `\\` - backslash
- `\"` - double quote
- `\'` - single quote
- `\xNN` - hexadecimal byte, written as is (2 digits)
- `\uNNNN` - hexadecimal 16-bit Unicode character, UTF-8 encoded (4 digits)
- `\UNNNNNNNN` - hexadecimal 32-bit Unicode character, UTF-8 encoded (8 digits)

Escapes follow these rules:

- `\u` and `\U` must name a Unicode scalar value. A surrogate code point (U+D800
  through U+DFFF) or a value above U+10FFFF is a compile-time error.
- Only `\x` spells a byte; every other escape names a character. `"\u00ff"` is
  the two bytes of `ÿ`, while `"\xff"` is the one byte `0xFF`.
- There are no octal escapes: a backslash followed by a digit is a compile-time
  error.
- A `string` always holds valid UTF-8, so a string constant that becomes a
  `string` or `string_view` must be valid UTF-8 once its escapes are decoded.
  The check is made on the folded value, so `"\xc3" + "\xa9"` is the `é` it
  spells.
- A `cstring_view` promises no encoding and takes the bytes as written. Bytes
  that are not text belong in a `[]u8`.

### Number literals

A numeric literal may contain underscores for readability (`1_000_000_000`). A
decimal point or exponent makes it floating-point (`1.0e9`). The prefixes `0b`,
`0o`, and `0x` give binary, octal, and hexadecimal; a leading zero alone does
not mean octal.

A numeric literal starts as an unfixed integer or unfixed floating constant,
evaluated without first rounding to a runtime type. Context converts it
implicitly:

- an unfixed integer constant converts to an integer type when its value is in
  range, or to a floating-point type under the rule below;
- an unfixed floating constant converts only to a floating-point type, never
  implicitly to an integer.

Converting a finite unfixed constant to a floating-point type rounds once,
IEEE-754 round-to-nearest ties-to-even; it is rejected if the result would
overflow to infinity, though rounding to subnormal or zero is allowed. Infinity
and NaN may convert to a floating-point type but never to an integer; the IEEE
class and an infinity's sign are preserved, and a NaN payload is
implementation-defined.

```loke
x: int = 1.0;      // ERROR: unfixed floating constant does not convert to `int`
x: int = int(1.0); // OK: explicit floating-to-integer conversion
y: f64 = 1;        // OK: integer constant rounded to `f64`
z: f64 = 0.1;      // OK: rounded once to `f64`
```

Arithmetic on unfixed floating constants is exact: `+`, `-`, `*`, and `/` give
the mathematical result, an unfixed integer operand keeps its exact value, and
only the conversion to a type rounds. So `0.1 + 0.2 == 0.3` holds, and
`x := 0.1 + 0.2;` is the `f64` nearest `0.3`, where `f64(0.1) + 0.2` adds two
rounded values. A division by zero, an infinite or NaN operand, and the sign of
a zero result follow IEEE-754, as for [floating-point
operators](#floating-point-operators). An implementation may reject an unfixed
floating constant too large to hold exactly; one too small for every
floating-point type may be held as a zero of its sign.

### Range literals

A range is written with two endpoints: `low ..< high` excludes the high
endpoint, and `low ..= high` includes it. Both forms include the low endpoint
and produce an ordinary [`Range(T)`](#ranges) value:

```loke
half   := 0 ..< 3;      // Range(int): 0, 1, 2
closed := 0 ..= 3;      // Range(int): 0, 1, 2, 3
letters := 'a' ..= 'c'; // Range(rune): a, b, c
```

The endpoints unify to one integer or rune type under the ordinary
binary-operand rule, and two unfixed endpoints take the endpoint type of an
expected `Range(T)`. These forms use the binary [range
operators](#other-operators), so endpoints may also be runtime expressions, as
in `start ..< start + count`.

See [Ranges](#ranges) for the type's fields and supported interfaces. The same
spelling in [`switch` case lists](#switch-statement) and [designated array
initializers](#fixed-arrays) is matching syntax and does not construct a range
value.

## Comments

A line comment runs from `//` to the newline; a block comment is `/* ... */` and
may nest. Comments may not appear inside a string or character literal.

```loke
// a comment
x: int; // trailing comment

/*
	block comment
	/* nested comment */
*/
```

### Doc comments

A **doc comment** is either a line comment starting with `///`, but not
`////`, or a block comment starting with `/**`, but not `/***`, other than the
empty `/**/`. Doc comments have no effect on the program. Documentation tools,
including [`lokec -doc`](compiler-guide.md#common-options) and language-server
hover, show only these comments for the documented item.

A line doc comment's text excludes the `///` and one following space, if
present. A block doc comment's text is the text between `/**` and `*/`, taken
line by line:

- the first line loses its leading spaces and tabs;
- each later line loses the longest run of spaces and tabs that begins every
  later line that is not blank;
- each line loses its trailing whitespace;
- blank lines at the start and end are dropped.

A block doc comment nests like any block comment, so its text may contain one.

These items can be documented:

- a file's `package` clause, which documents the package;
- a declaration at file scope, including one in an `impl` block, a foreign
  block, or a file-scope `when`;
- a record's field or variant, an enum's member, and an interface's requirement,
  wherever the type is written outside a procedure body. A declaration in a
  body is not an item, so neither are the members of a type written there.

An item's comment block sits directly above the item or its first attribute.
Each comment occupies its own line, with no intervening or trailing blank line.
The block's doc comments document the item in order; ordinary comments may be
interspersed as notes for maintainers.

A doc comment outside an item's block produces a warning. Examples include a
comment inside a procedure body, on a line with code, or separated from the item
by a blank line.

```loke
/**
	Text measured in bytes.

	Every count is of UTF-8 code units, not characters.
*/
package measure;

/// The number of bytes in `text`.
// The built-in is already O(1); this only gives it a name in this package.
@(public)
byte_count :: proc(text: string_view) -> int {
	/// A warning: a local is not an item a doc comment documents.
	count := text.len();
	return count;
}
```

# 2. Types & Values

*Grammar: [Types](grammar.md#types), [Records](grammar.md#records).*

## Primitive types

### Basic types

Loke's basic types are:

```loke
// booleans
bool

// integers
int  i8 i16 i32 i64 i128
uint u8 u16 u32 u64 u128 uintptr
byte // alias for u8, not a distinct type

// floating point
f16 f32 f64

rune     // a Unicode code point; a distinct 32-bit integer type
string   // immutable, valid UTF-8 text

rawptr   // untyped pointer
type     // compile-time-only type of types
typeid   // runtime type identifier
```

`bool` is one byte. A foreign boolean binds as its integer type and is converted
to `bool` in a wrapper (see [Foreign system](#foreign-system)).

`int` and `uint` are the natural register size and never smaller than a pointer
(`size_of(uint) >= size_of(uintptr)`); `uintptr` is pointer-sized. Use `int` for
a general integer, and a fixed-size or unsigned type when you need a specific
range or representation. Loke `int` is not C `int` (see [Foreign-ABI-safe
types](#foreign-abi-safe-types)).

`string` is immutable UTF-8 with an O(1) byte length. Foreign calls use
`cstring_view`; code that must retain a zero-terminated buffer uses
`core:cstrings.C_String`.

#### Zero values

Most runtime types have a zero value, written `{}`. File-scope, `static`, and
`thread_local` declarations without initializers receive that value before the
program runs; a [foreign global](#foreign-system) gets its contents from its
foreign definition instead. A lexical local without an initializer starts dead and must be
fully assigned before use; see [Variable declarations](#variable-declarations).
`x: T = ---;` also starts dead, but disables those checks.

The zero value is:

- `0` for numeric and rune types
- `false` for `bool`
- the declared variant represented by `0`, for an enum that has one
- `""` for `string`
- an empty, immediately usable value for `[dynamic]T` and `map[K]V`: `len` and
  `cap` are 0, and appending or inserting needs no prior construction. Without a
  `via` declaration it is allocator-unbound until its first allocating operation
- the empty view, of length 0, for a slice and for `string_view`
- the invalid id for `typeid`, whose [`type_info_of`](#type-and-typeid) entry
  has kind `Invalid`
- the default provider for `Allocator`, and no failure for `Allocator_Error`
- an empty handle for `Weak(T)`, whose `upgrade` answers `.none`
- `nil`, the null address, for a C pointer and `rawptr`. These are the only
  types `nil` converts to
- the variant `@(zero=name)` designates, for a [union](#unions) that designates
  one

Aggregate zero values are built recursively from their fields. A type with
`hook(drop)` must have an inert zero value on which dropping does nothing; a
resource that uses zero for a live handle must instead carry a separate validity
field or forbid a zero owning value.

Compile-time-only `type` and reflection descriptors have no zero value.

##### Types with no zero value

These types have no zero value:

- a union without `@(zero=name)`;
- an enum with no variant represented by `0`;
- a struct with a [`@(required)`](#required-fields) field;
- a **non-null type**: either a **reference** (`^T`, `^mut T`, procedure values,
  `dyn I`, `dyn mut I`, or `cstring_view`), which always refers to
  something, or an **owning handle** ([`Box(T)`](#owned-values) or
  [`Shared(T)`](#shared-ownership)), which always owns a payload.

Use `Option(T)` to represent an absent non-null value, as in `Option(^T)`. A
struct, non-empty fixed array, or distinct type that reaches a no-zero type also
has no zero value. An empty fixed array has no elements and retains its zero.

Every operation that manufactures a zero is rejected for a no-zero type:

- a static-duration declaration with no initializer, which is zero-initialized
  before the program runs. A lexical local of a no-zero type needs no
  initializer, because it starts dead and manufactures nothing; `x: T = ---;`
  asks for the storage alone and is accepted at either duration
- a field an aggregate literal omits
- a `make` **length**, which fills that many slots; a capacity, a map
  reservation, and a length written as the constant `0` are raw storage and fill
  nothing, so `make(T, 0, capacity)` reserves storage for a no-zero element
- growing a container with `resize`

Maps support no-zero elements: [`m[key]`](#maps) requires an existing entry,
`m[key] = elem` stores the supplied value, and `find_or_insert` takes an
explicit element. Dynamic arrays support them except where a length or `resize`
requires zero-filling.

The diagnostic names the operation and suggests the two ways out: give the union
a zero with `@(zero=first_variant)`, or construct the value explicitly. A record
that may lack a reference holds an `Option` of it instead, which has the zero
`.none`.

Non-null types still follow the ordinary borrow or ownership rules. They reject
`nil`, and [unchecked conversions](#the-unsafe-package) from addresses panic on
null. Dereferences, indirect calls, and slot dispatch therefore need no null
test.

#### Type conversion

`T(v)` converts `v` to type `T` and always produces `T`:

```loke
i := 123;
f := f64(i);
u := u32(f);
```

A conversion that validates its input and can fail is instead a named
constructor returning `Option(T)`, such as
[`string.from_utf8(bytes)`](#string-type-conversions).

Assigning between different types requires an explicit conversion unless an
implicit conversion rule applies. Where one applies, `T(v)` is that conversion
written out: `string_view(s)` borrows `s` as the implicit conversion does, and
clones nothing.

An integer, rune, or enum value converts to an integer or rune type only if its
value fits. Out-of-range conversions [panic](#panics-and-unwinding); constants
and [compile-time evaluation](#compile-time-procedure-evaluation) produce a
compilation diagnostic instead.

[`core:math`](standard-library.md#coremath) offers two other policies:
`math.wrap(T, value)` keeps the low bits, and `math.to(T, value)` answers an
`Option(T)`.

```loke
count := 300;
byte := u8(count);              // panics: 300 does not fit `u8`
low := math.wrap(u8, count);    // 44
checked := math.to(u8, count);  // .none
masked := u8(count & 0xFF);     // 44: the masked value fits, so nothing is lost
```

A floating-point value converts to an integer or rune type by first checking
that it is at least the destination's minimum and less than one past its maximum, then
truncating toward zero. NaN, infinity, and out-of-range values panic; constant
conversions produce a compilation diagnostic instead. The range check precedes
truncation, so `u32(-0.5)` panics even though truncation would produce zero.
`Simd(U, N)(v)` applies these rules per lane; one invalid lane fails the whole
conversion.

##### Implicit type conversions

The following list defines the implicit conversions. There are no user-defined
ones: a `hook(convert)` applies only where it is written, and imported
extensions cannot add conversions.

- `^mut T` -> `^T`, `[]mut T` -> `[]T`, and `dyn mut I` -> `dyn I`
- `^T` / `^mut T` -> `rawptr`
- `[^]T` -> `rawptr`
- `dyn Derived` -> `dyn Base` when `Derived` composes `Base`; the result keeps
  the same data borrow and selects the base witness
- A value whose type satisfies `I` -> a `dyn I` view of it, when it is an
  element of a [`..dyn I` parameter](#variadic-parameters)
- A `T` -> a `^T` borrow of it, when it is an element of a [`..^T`
  parameter](#variadic-parameters), and a spread of `T`s -> a borrow of each
- A procedure, or a capture literal's value, -> a [`dyn proc`
  view](#borrowed-callable-views) of a signature it meets, when a `dyn proc`
  parameter or typed destination is expected
- A named procedure or a procedure literal -> a [distinct procedure
  type](#distinct-types) over a signature the procedure's own type converts to;
  a procedure value that already has a type converts only as written
- Unfixed integers -> built-in integer types when in range, and built-in
  floating-point types under the [rounding rule](#number-literals)
- Unfixed floats -> built-in floating-point types under the same rounding rule;
  never implicitly to integer types
- Unfixed booleans -> `bool`
- Unfixed rune constants -> rune types, and built-in integer types when in
  range; never implicitly to floating-point types
- `string` -> `string_view`; a non-owning borrow subject to [Borrows and
  lifetimes](#borrows-and-lifetimes)
- A labeled anonymous record -> the unlabeled record of its field types, in
  order; the value is unchanged and only the names are dropped; see [Anonymous
  records](#anonymous-records)
- An anonymous union -> an anonymous union that has each of its alternatives,
  with the same label and payload type, in any order; the active alternative and
  its payload are kept; see [Widening by label](#widening-by-label)
- `[dynamic]T` -> `[]T`, a read-only view of the live elements under the same
  borrow rules; see [Dynamic arrays](#dynamic-arrays)
- `[N]T` -> `[]T`, a read-only view of all `N` elements under the same borrow
  rules; see [Fixed arrays](#fixed-arrays)
- `Box(T)` -> `^T`, a read-only borrow of the payload under the same borrow
  rules; see [Owned values](#owned-values)
- Unfixed strings -> `string`, `string_view`, or `cstring_view` when the
  destination supplies the required lifetime
- An unfixed constant -> a [distinct type](#distinct-types), exactly as it
  converts to that type's underlying type, with the same range and rounding
  checks; a value that already has a type converts only as written
- A scalar of a vector's lane type -> that `Simd(T, N)`, the
  [splat](#construction-and-conversion) with every lane equal to it

### Unfixed constants

Some constant expressions have an unfixed type. Context implicitly converts an
unfixed value to a compatible concrete type.

```loke
I :: 42;      // unfixed integer; converts to an integer or floating type
F :: 1.27;    // unfixed float; converts only to a floating type
S :: "Hello"; // unfixed string; converts to string
B :: true;    // unfixed boolean; converts to bool
```

A [distinct type](#distinct-types) is a compatible type where its underlying
type is one: with `Meters :: distinct f64`, `limit: Meters = I;` needs no
written conversion.

A method receiver is not a destination, so an unfixed receiver takes its default
type, `int` for `I`. An unfixed string receiver is a `string_view` of its static
storage, as [string type](#string-type) describes.

## String types and views

### string type

`string` is an immutable, owning UTF-8 value. Assignment, return, and storage
use ordinary [managed-value semantics](#managed-values-and-storage): copies may
share immutable backing storage, and cleanup uses its original allocator.
That allocator must allow deallocation on any thread receiving the string.

```loke
first := "hello";
second := first;              // cheap copy; backing storage may be shared
message := first + " world";  // a new string
```

Literals use static storage. A literal or named string constant used as a method
receiver is a `string_view` of that storage; its borrows outlive every scope,
so a procedure may return `"hello".bytes()`.

A string always holds valid UTF-8. Literals are checked at compile time;
`string.from_utf8(bytes)` validates a byte slice and returns `.none` on invalid
input. Arbitrary bytes use `[]u8` or `[dynamic]u8`.

| Operation | Result |
| --- | --- |
| `text.byte_len()`, `text.len()` | Byte length, O(1). |
| `text.rune_count()` | Unicode scalar count, O(n). |
| `text.bytes()` | Read-only borrowed `[]u8`. |

Strings cannot be indexed by integer; use `text.bytes()[i]` or rune iteration.
For repeated concatenation, use
[`String_Builder`](standard-library.md#string_builder).

#### String iteration

String iteration yields Unicode scalar values (`rune`). Its `Element` is `rune`,
so a plain loop binds one name. Byte offsets and rune ordinals are distinct:

| Traversal | Element |
| --- | --- |
| `x`, `x.runes()` | A rune. `runes()` returns a `string_view` of the same bytes. |
| `x.rune_offsets()` | `(value: rune, offset: int)`, with each rune's starting byte offset. |
| `x.indexed()` | A rune and its zero-based ordinal. |
| `x.bytes().indexed()` | A byte and its zero-based byte index. |

The views borrow their source, can be stored and passed, and do not copy or
allocate. Byte offsets advance by 1-4 bytes and can be used for slicing:

```loke
x := "AÅ✓";
foreach (codepoint, offset in x.rune_offsets()) {
	fmt.println(offset, codepoint);
	// 0 A     (1 byte)
	// 1 Å     (2 bytes)
	// 3 ✓     (3 bytes)
}
assert(x.len() == 6);
```

Low-level string indices are byte offsets; Unicode procedures name their unit.

### String views

`string_view` is an immutable, validated UTF-8 borrow (a pointer and byte
length). It has the same byte, rune, and iteration operations as `string` but
owns nothing and does not terminate its storage. A `string_view` derived from a
slice borrows that slice's owner and cannot outlive it. Creating one from a
pointer with no compiler-known owner requires `unsafe.string_view`.

**A `string` converts implicitly to a `string_view`**, and to a view of any
subrange by slicing. The conversion is a zero-cost borrow needing no validation,
since a `string` is already valid UTF-8. String literals convert the same way,
with static lifetime.

```loke
byte_count :: proc(text: string_view) -> int { return text.len(); }

owned := "Hej, världen";
n := byte_count(owned);       // implicit borrow, no copy
m := byte_count(owned[5:]);   // a subrange view
k := byte_count(owned[7:]);   // panics: offset 7 splits the two bytes of `ä`
```

Each slice bound is a byte offset at the start of a UTF-8 sequence or at the end
of the text. A bound inside a sequence panics, as `owned[7:]` does above.
Offsets from `rune_offsets()` or searches for valid UTF-8 text or runes are
code-point boundaries. A raw byte search such as `strings.index_byte` can
instead find a continuation byte inside a code point.

For unchecked byte offsets, [`core:strings`](standard-library.md#boundaries) has
procedures that answer `.none` or move an offset to a boundary.

Use `string_view` to read text and `string` to store it. The conversion runs one
way only: a `string_view` becomes a `string` with `.copy()`, which allocates
because the result must own its bytes.

### C string views

`cstring_view` is a non-owning, zero-terminated byte view, which is what C
`char const *` maps to. It does not promise UTF-8, since foreign strings often
use other encodings. A view from foreign code has no owner known to the
compiler, so keeping it alive is the programmer's responsibility (see [foreign
boundary](#what-is-not-checked)). `string.from_utf8(view)` scans for the
terminator, validates UTF-8, and copies into owned storage.

A string literal may initialize a `cstring_view` (its bytes have static
lifetime). A runtime `string` uses `to_c_view()`, which borrows the string as
`bytes()` does: a `string`'s storage always ends in a terminator, so the view
can be kept, returned, or stored wherever a borrow of the string can. A `string`
may contain U+0000, and C reads such a view only up to the first zero;
[`C_String`](standard-library.md#corecstrings) rejects an interior zero when that must be caught:

```loke
static_name: cstring_view = "hello";
text := string.from_utf8(static_name) or_else ""; // validates and copies, or uses the fallback
c_api(runtime_name.to_c_view());   // borrows `runtime_name` for the call
```

`cstring_view.from_bytes(bytes)` accepts a byte slice and returns a borrowed
`Option(cstring_view)`: `.some` when the last byte is zero, so C's read stops
inside the slice, and `.none` otherwise, including for an empty slice. An
earlier zero ends the C string early, as it does for `to_c_view()`. The view
borrows `bytes` like any other view.

### string type conversions

Safe conversions return managed values or explicit borrows; they never hide a
mutable alias.

A validating constructor returns an [`Option`](#typed-fallibility): the payload
on valid input, `.none` on invalid. Handle it with a `switch` or with `or_else`:

```loke
switch (string.from_utf8(bytes)) {
case .some(text): fmt.println(text);
case .none:
	// `bytes` was not valid UTF-8.
}
text := string.from_utf8(bytes) or_else "";
```

`string.from_utf8(bytes)` accepts `[]u8` or `cstring_view` and returns an owned
`Option(string)`. A C string view is scanned for its terminator first, and a
string literal or constant is one by [implicit conversion](#implicit-type-conversions),
read up to its first zero byte.
`string_view.from_utf8(bytes)` accepts a byte slice and returns a borrowed
`Option(string_view)` without copying. Both forms validate UTF-8.
`unsafe.string_view(pointer, length)` validates the same way; a negative
`length` panics, as `pointer[0:length]` does.

`string_view.from_utf8_prefix(bytes)` accepts a byte slice and returns a
borrowed `string_view` of its longest prefix that is valid UTF-8, without
copying. It cannot fail: the view is all of `bytes` when they are valid, and
otherwise ends where the first invalid sequence starts, so its length is that
sequence's offset. A sequence the slice ends inside is invalid, so the bytes
after the prefix can wait for the rest of an input that arrives in pieces.

```loke
text := string_view.from_utf8_prefix(bytes);
if (text.len() != bytes.len()) {
	// `bytes[text.len()]` starts the first sequence that is not UTF-8.
}
```

A view from a `string` is `[]u8` and cannot become `[]mut u8`, by the ordinary
[capability rule](#capabilities-and-the-one-rule).

In the table below `src` is the source value, and the action is one of:
**copy**, create an independent managed value; **share**, share immutable
backing storage; **borrow**, create a non-owning view subject to [Borrows and
lifetimes](#borrows-and-lifetimes); or **stream**, get individual values without
allocation.

| From | To | Action | Code |
| --- | --- | --- | --- |
| `string` | `[]u8` | borrow | `src.bytes()` |
| `string` | `string_view` | borrow, implicit | `view: string_view = src` |
| `string` | `string_view` | borrow a subrange | `src[low:high]` |
| `string` | `string` | share | `other := src` |
| `string` | `string` | independent byte copy | `src.copy()` |
| `string` | `cstring_view` | borrow | `src.to_c_view()` |
| `string` | `[]rune` | stream | `foreach (r in src) { ... }` |
| `string` | `[dynamic]rune` | copy | `src.to_runes()` |
| `string` | `[^]u8` | unsafe borrow | `unsafe.raw_data(src.bytes())` |
| `cstring_view` | `Option(string)` | validate and copy | `string.from_utf8(src)` |
| `cstring_view` | `[^]u8` | unsafe borrow | `unsafe.raw_data(src)` |
| string literal | `string` | share static storage | `text: string = src` |
| string literal | `cstring_view` | borrow static storage | `c_text: cstring_view = src` |
| `[]u8` | `Option(string)` | validate and copy | `string.from_utf8(src)` |
| `[]u8` | `Option(string_view)` | validate and borrow | `string_view.from_utf8(src)` |
| `[]u8` | `string_view` | borrow the valid prefix | `string_view.from_utf8_prefix(src)` |
| `[]u8` | `Option(cstring_view)` | check the terminator and borrow | `cstring_view.from_bytes(src)` |
| `[]u8` | `[^]u8` | unsafe borrow | `unsafe.raw_data(src)` |
| `[]rune` | `Option(string)` | validate and copy | `string.from_runes(src)` |
| `[^]u8` | `cstring_view` | unsafe borrow | `unsafe.cstring_view(src)` |
| `[^]u8` and a length | `Option(string)` | validate and copy | `string.from_utf8(ptr[0:length])` |
| `[^]u8` and a length | `Option(string_view)` | unsafe validate and borrow | `unsafe.string_view(ptr, length)` |

## Pointer types

### Pointers

A pointer contains the memory address of a value. `^T` is a read-only pointer to
`T` and `^mut T` a mutable one. Neither is ever null, so neither has a zero
value (see [Types with no zero value](#types-with-no-zero-value)), and both are
one machine address: the capability is static and changes no layout, no ABI, and
no calling convention. A pointer that may be absent is an `Option(^T)`:

```loke
p: Option(^int) = .none;
```

Use `&value` to create a pointer that can read the value. Use `&mut value` to
create a pointer that can also change it; this borrow is exclusive. Both require
an initialized value whose address can be taken, and `&mut` additionally
requires permission to modify it:

```loke
i := 423;
reader := &i;      // ^int: can read i
writer := &mut i;  // ^mut int: can read and change i
```

`&` reaches every place that can be read: a local, a value parameter, an element
of a `[]T`, and a [materialized constant](#materialization). `&mut` additionally
requires that the place be assignable, so a value parameter, a `[]T` element,
and a constant all reject it. Neither reaches a [packed](#packed) field.

The postfix `^` operator dereferences a pointer. Dereferencing either capability
yields a place with an address; only `^mut T` yields one that may be written:

```loke
fmt.println(writer^); // read `i` through the pointer
writer^ = 1337;       // write `i` through the pointer
reader^ = 1337;       // ERROR: `^int` is a read-only borrow
```

The same rule carries through implicit pointer field selection, indexing, method
receivers, and nested projections: a place reached through a `^T` is readable
and not assignable, and a mutating method may not be called on it.

A `^mut T` implicitly weakens to a `^T`. A `^T` never strengthens, even when the
storage it names is a mutable local; see [Capabilities and the one
rule](#capabilities-and-the-one-rule).

Pointer arithmetic is not an operator. Address calculation goes through a [C
pointer](#c-pointers), which indexes and slices without checks.

### Owned values

`Box(T)` owns one value of type `T` in an allocation of its own. It is to `^T`
what `[dynamic]T` is to `[]T`: an owner whose read-only borrow is a pointer. A
box is one address, and its allocation records the allocator that made it, so
dropping or copying a box needs nothing else.

```loke
Tree :: struct {
	value:       int,
	left, right: Option(Box(Tree)),
}

leaf := box(Tree{value = 1});
root := Tree{value = 2, left = .some(move(leaf))};
```

`box(value, allocator := mem.default_allocator())` allocates and [takes `value`
as an initialization does](#value-semantics-and-the-ownership-rule). It follows
the allocator's [failure
policy](#allocation-failure); `try_box` takes the same arguments and returns
`Result(Box(T), Allocator_Error)`. The type is `Box(T)`: `box` only builds one,
so `box(int)` is not a type.

An expected `Box(T)`, or for `try_box` an expected `Result(Box(T),
Allocator_Error)`, gives `value` an expected `T`: `b: Box(u8) = box(1)` holds a
`u8`, and `b: Box(Tree) = box({value = 1})` a `Tree`. A value with a type of its
own keeps it. With no such expectation an untyped constant takes its default
type, and `nil`, which has none, is an error.

`b^` is the payload. It is a place, writable exactly when `b` is, as an element
of a dynamic array has its container's capability. Field selection, indexing,
and method calls reach through a box as through a [pointer](#pointers), after
the box's own members such as `clone`. A box converts implicitly to `^T`, a
read-only borrow of its payload, and `&mut b^` is the mutable borrow. Either
borrows `b`, so while one is live `b` cannot be moved, dropped, or assigned.

```loke
lookup :: proc(tree: ^Tree) -> int { return tree.value; }

node := box(Tree{value = 3});
node.value += 1;              // the payload, through `node`
fmt.println(lookup(node));    // 4: the box lends a `^Tree`
```

A box has no zero value, because it always owns a payload; an absent one is
`Option(Box(T))`. Copying a box copies its payload into a new allocation from
the destination's allocator, so `Box(T)` is copyable exactly when `T` is, and
[last-use transfer](#last-use-transfer) applies. Dropping a box drops its
payload and releases the allocation. A box carries the borrows its payload
carries, and takes [region provenance](#allocator-regions-and-region-provenance)
from its allocator and from a payload handed to it: a box made from an arena
cannot outlive the arena.

`move(b).unbox()` consumes a box and returns its payload, releasing the
allocation. It is how a move-only payload, or one without a zero value, leaves
its box, since `move` cannot name `b^` and [`exchange`](#exchange) needs a
replacement.

Dropping, copying, and printing a box reach its payload, and through it any box
the payload holds, so a long chain of boxes such as a linked list nests that
deeply. A type that builds a long chain declares a drop hook that unlinks it
iteratively, moving each node's successor out before the node is dropped. The
hook does nothing for a copy, so such a type is also `@(move_only)`, or copies
iteratively in its own `hook(copy)`.

A box is neither comparable nor hashable, and it is not
[foreign-ABI-safe](#foreign-abi-safe-types).

### C pointers

A C pointer describes a foreign (C-like) pointer that acts like an array. `[^]T`
is a C pointer to `T`. Its zero value is nil.

```loke
p: [^]int = nil;
```

C pointers support unchecked indexing, slicing, implicit conversion to `rawptr`,
and explicit conversion to or from `^T` and `^mut T`. They are indexed rather
than dereferenced with `^`. Conversions to checked pointer syntax remain
explicit because the address has no checked lifetime. Indexing, slicing, and
converting a C pointer to a checked pointer are [unchecked
operations](#the-unsafe-package), valid only in a file that imports
`core:unsafe`. So is converting a `^T` or `^mut T` to a C pointer to another
element type, `[^]U`, which reads the pointee as a type it was not declared
with; converting it to `[^]T` only loses provenance.

Indexing and slicing produce these types:

```loke
x: [^]T = ...;
```

```text
x[i]   -> T
x[:]   -> [^]T
x[i:]  -> [^]T
x[:n]  -> []mut T
x[i:n] -> []mut T
```

A C pointer is always mutable, so a bounded slice of one is a `[]mut T`; it
converts to `[]T` implicitly where a read-only slice is wanted.

Interacting with C pointers is easiest using `unsafe.raw_data`, which makes the
loss of bounds and borrow capability visible at the call site.

```loke
a: [^]int = nil;
fmt.println(a); // <nil>
b := [?]int { 10, 20, 30 };
a = unsafe.raw_data(b[:]);
fmt.println(a, a[1], b); // 0x7FFCBE9FE688 20 [10, 20, 30]
```

### unsafe.raw_data procedure

`unsafe.raw_data` is a `core:unsafe` procedure that returns the underlying data
of a built-in data type as a C pointer. A C pointer carries neither a length nor
a read-only capability, and its lifetime is no longer checked after conversion.

```loke
unsafe.raw_data([]$E)              -> [^]E;    // read-only slices; capability is discarded
unsafe.raw_data([]mut $E)          -> [^]E;    // mutable slices
unsafe.raw_data([dynamic]$E)       -> [^]E;    // dynamic arrays
unsafe.raw_data(^[$N]$E)           -> [^]E;    // fixed arrays
unsafe.raw_data(string)            -> [^]byte;
unsafe.raw_data(string_view)       -> [^]byte;
unsafe.raw_data(cstring_view)      -> [^]byte; // the terminator follows the text
```

For a nested fixed array, `unsafe.raw_data` exposes one array level at a time.
If `grid` has type `[Rows][Columns]T`, then `unsafe.raw_data(&grid)` has type
`[^][Columns]T`, while `unsafe.raw_data(&grid[0])` has type `[^]T` and points at
the first scalar element of the contiguous row-major storage.

## Sequence types

### Fixed arrays

`[N]T` contains a compile-time known number of contiguous `T` elements, with the
layout of a record containing one field per element. The length is a constant of
an integer type. Indices are integers or runes, starting at zero:

```loke
x := [5]int{1, 2, 3, 4, 5};
fmt.println(x[0]); // 1
```

A fixed array converts implicitly to a read-only `[]T` of all its elements. This
zero-cost borrow cannot outlive the array, and a generic `[]$T` parameter binds
`T` to the element type. A writable view requires `x[mut :]` from a mutable
place; ordinary `x[:]` remains read-only. See [Slices](#slices).

#### Multidimensional arrays

A multidimensional fixed array is an ordinary nested array. `[Rows][Columns]T`
means an outer array of `Rows` values, each of which is an inner `[Columns]T`
array:

```loke
grid := [2][3]int{
	{1, 2, 3},
	{4, 5, 6},
};

row := grid[1];       // [3]int{4, 5, 6}
x := grid[1][2];      // 6
```

Nested fixed arrays are one contiguous value; they are not arrays of pointers.
Their layout is row-major in declaration order, with the rightmost index varying
fastest. For `a: [D0][D1]...[Dn]T`, the scalar elements of `a[0]` precede those
of `a[1]`. In two dimensions, `a[row][column]` has the flat element offset
`row*Columns + column`.
[`slice.flatten`](standard-library.md#flat-views-of-nested-arrays) borrows
those elements as one slice.

**Built-in indexing takes exactly one index.** A nested container is indexed by
chaining: `a[i][j][k]`. Each step is evaluated left to right and performs its
own bounds check, and it is a compile-time error if an intermediate value is not
indexable.

`[][]T` is a slice of slices and `[dynamic][dynamic]T` is a dynamic array of
independently managed dynamic arrays; their inner containers may have different
lengths and, for dynamic arrays, separate allocations. They are potentially
jagged, and only nested *fixed* arrays have the single contiguous layout
described above.

A fixed-array length can be inferred from its literal with a question mark
(`?`):

```loke
x := [?]int{1, 2, 3, 4, 5};
```

Designated initializers set elements by index or index range:

```loke
favorite_animals := [?]string{
	// Assign by index
	0 = "Raven",
	1 = "Zebra",
	2 = "Spider",
	// Assign by range of indices
	3..=5 = "Frog",
	6..<8 = "Cat",
};
```

An index range evaluates its value once, and each of its slots holds that value,
so the element type must be copyable. A place operand is copied into every slot.
A temporary or a `move` operand goes to the range's first slot, and each later
slot holds a copy of it. The copies are made in index order, before the next
element is evaluated.

`x.len()` returns the array length.

```loke
x: [5]int = {};
static_assert(x.len() == 5);
```

Built-in array access is always bounds checked, at compile time for constant
indices and at runtime otherwise. Unchecked access crosses the `core:unsafe`
boundary and uses a C pointer:

```loke
p := unsafe.raw_data(&mut x);
p[n] = 123; // unchecked; the programmer proves that n is valid
```

### Slices

A slice is a non-owning pointer-and-length view. `[]T` has read-only elements;
`[]mut T` has writable elements. Both have the same ABI representation, with
mutability enforced as a static capability.

| Expression or conversion | Capability |
| --- | --- |
| `a[lo:hi]` over an array, dynamic array, or slice | Always `[]T`, regardless of storage or expected type. |
| `a[mut lo:hi]` | `[]mut T`; requires a mutable array/dynamic-array place or an existing mutable slice. |
| `[]mut T` to `[]T` | Implicit weakening. The reverse is never permitted, even if the original storage is mutable. |
| String or string-view slicing | A [`string_view`](#string-views). |
| [C-pointer slicing](#c-pointers) with both bounds | `[]mut T`; the unchecked-pointer exception. |

Annotations and adapters cannot upgrade a slice's capability. A mutating call
therefore spells its borrow explicitly: `fill(buffer[mut :])`. The `mut` is part
of the slice expression, whose result takes members as any value does:
`values[mut :].indexed()`.

`a[low:high]` includes `low` and excludes `high`. A bound is an integer or a rune,
as an [index](#fixed-arrays) is. Omitted bounds default to zero and length, so
`a[:]` views the whole sequence. `x.len()` returns a slice's
length.

```loke
fibonaccis := [6]int{0, 1, 1, 2, 3, 5};
s: []int = fibonaccis[1:4];
fmt.println(s); // [1, 1, 2]
```

A slice has no allocator or scope-exit cleanup. It borrows its owner's storage
under [Borrows and lifetimes](#borrows-and-lifetimes), preventing invalidation
while live:

```loke
numbers := [dynamic]int{1, 2, 3};
view: []int = numbers[:];
numbers.append(4);   // ERROR: `numbers` may reallocate while `view` is live
fmt.println(view[0]);
```

A fixed-array slice is bounded by that array's scope; a view of literal string
storage has static lifetime. `slice.clone(view)` returns an owned `[dynamic]T`
when an independent copy is needed. Element assignment and
[mutable iteration](#by-reference-iteration) require `[]mut T`.

[`core:slice`](standard-library.md#coreslice) has the slice algorithms, and the
members that reorder or divide a `[]mut T`: `sort`, `swap`, `split_at_mut`, and
`chunks_mut`.

#### Slice literals

A slice literal omits the array length: `[]int{1, 6, 3}` creates a hidden
`[3]int` and returns a read-only slice of it.

**A slice literal has the type it is written with.** `[]T{...}` produces `[]T`
and `[]mut T{...}` produces `[]mut T`; the capability is never inferred. A
`[]mut T` literal may still be weakened by an explicit `[]T` destination, like
any other mutable slice. A bare `{}` at a slice type is not a slice literal but
the [empty view](#empty-slices), a constant with no backing array, so it may be
returned.

```loke
readable := []int{1, 6, 3};        // []int
writable := []mut int{1, 6, 3};    // []mut int
writable[0] = 99;
readable[0] = 99;                  // ERROR: elements of `[]int` are read-only
```

The backing array of a slice literal is a hidden fixed-array owner that is
always [extended](#temporaries-and-procedure-boundaries): it lives until the end
of the block holding the statement, wherever the literal appears, so a view of
it that a call returns can be kept. That includes one in the header of an `if`,
`switch`, or `foreach`, and in an `else if`, unless the header has an initial
statement: like what that statement declares, its literals end with the whole
statement. What runs again or alone, holding no block, is a
scope of its own: a `for` condition or update, one value of a `switch` case, and
a `defer`'s single statement each end the literals in them. At file scope a
literal has static lifetime. A
`[]mut` literal in a `thread_local` initializer has an array for each thread,
as the variable has an instance for each thread.
Read-only slice literals with equal constant elements may be backed by one
array, since nothing can write through either, so whether the addresses of
their elements compare equal is unspecified. A literal that can be written
through has an array of its own.
Returning a slice literal from a procedure is rejected because its hidden owner
is local, just as returning a slice of a named local array is rejected.

#### Empty slices

The zero value of a slice is the empty view, written `{}`. It has a length of 0
and points at no memory. Slices are not comparable, so emptiness is tested with
`len`, which answers the same for the zero value and for an empty subslice such
as `a[0:0]`:

```loke
s: []int = {};
if (s.len() == 0) {
	fmt.println("s is empty!");
}
```

### Dynamic arrays

`[dynamic]T` is a mutable owning sequence whose length and capacity may change
at runtime. Its zero value is empty and immediately usable:

```loke
x: [dynamic]int = {};
x.append(10);
```

It converts implicitly to a read-only `[]T` of its live elements, including for
a generic `[]$T` parameter. The borrow cannot outlive the array and prevents
conflicting mutation while live. A writable view requires `x[mut :]`; see
[Slices](#slices). `len()` reports live elements and `cap()` reports capacity.

Assignment recursively clones owned elements; `move` transfers the allocation
and its allocator. Each array records the allocator used for cleanup:

- A declaration's `via allocator` binds it explicitly.
- Without `via`, a zero-valued array remains unbound until its first allocating
  operation, then binds `mem.default_allocator()`.
- Copies use the destination allocator; `value.clone(allocator)` chooses one
  explicitly. See [Assignment statements](#assignment-statements).

`x.allocator()` returns the allocator `x` records, or, while `x` is unbound,
`mem.default_allocator()`, the one its first allocation would bind. Its receiver
is immutable. Like the provider's own `allocator()`, the handle borrows that
provider's control block and not `x`, which may change while the handle is in
use. It is in `x`'s [region](#allocator-regions-and-region-provenance), so an
owner built from it is backed as `x` is. A container that replaces its storage
asks for it rather than keeping a copy.

`via` applies only to declarations and neither introduces names nor changes
cleanup. Procedures take allocators through ordinary parameters and defaults.
Backing storage can be frame-local:

```loke
buffer: [4096]u8 = {};
arena := mem.Arena.from_buffer(buffer[mut :]);
data: [dynamic]int via arena.allocator() = {};
data.append(1, 2, 3); // storage is in buffer; no heap allocation
```

[Allocators](#allocators) specifies allocator lifetime and reset requirements.

#### Appending to a dynamic array

Container operations use method syntax. These are built-in operations rather
than dynamically dispatched methods.

```loke
x: [dynamic]int = {};
x.append(123);
x.append(4, 1, 74, 3); // append multiple values at once

y: [dynamic]int = {};
y.append(..x[:]); // append a slice
```

Ordinary mutating operations use the allocator's configured failure policy,
which normally reports an out-of-memory panic. Fallible variants such as
`try_append` and `try_reserve` return `Status(Allocator_Error)` so the caller can
handle failure, by the [`try_` convention](standard-library.md#errors-are-values).
Ordinary absence is separate: `pop() -> Option(T)` returns `.none` for an empty
container, and a caller that requires an element can use `pop() or_else ...` to
choose its own fallback.

#### Assigning to a dynamic array

`insert` adds an element and shifts later elements upwards. Its index must be in
`0..=x.len()`.

**Indexed assignment does not change the array length.** `x[i] = v` panics when
`i >= x.len()`. To assign past the current end, grow the array first:

```loke
x: [dynamic]int = {};
x.reserve(16);
x.insert(0, 10);

x.resize(4);                        // [10, 0, 0, 0]
x[3] = 10;
fmt.println(x, x.len(), x.cap());   // [10, 0, 0, 10] 4 16
```

Use `resize` to grow and zero-fill an array, or `append` to add elements at the
end.

#### Container insertion

`append`, `insert`, `find_or_insert`, `m[key] = elem`, and container literals
[take their elements as an initialization
does](#value-semantics-and-the-ownership-rule), so a move-only element requires a
temporary or `move`:

```loke
@(move_only) Connection :: struct { id: int }

connections: [dynamic]Connection = {};
connections.append(connect("a.example"));   // a temporary moves in
c := connect("b.example");
connections.append(move(c));                // `c` is dead after the call
connections.append(c);                      // ERROR: a borrowed move-only value cannot be copied
```

Ownership passes at the call. When `find_or_insert` finds the key already
present it does not store its element and drops it, so every element is dropped
exactly once. A `..` spread lends its elements, so spreading a move-only slice
into `append` is rejected.

`append`, `insert`, `try_append`, and `try_insert` copy a place they are given before they
change anything, so it may be in the container itself. The place is borrowed from where it is
evaluated until the call starts, and what the copy itself borrows stays borrowed:

```loke
xs: [dynamic][dynamic]int = {{1}, {2, 3}};
xs.insert(0, xs[1]);                            // OK: a copy of `{2, 3}`
m.try_insert(2, m[1]) or_return;                // OK
xs.append(xs[0], replace(inout xs));            // ERROR: `xs[0]` is not copied yet
xs.append(..xs[:]);                             // ERROR: a spread is read as it is appended
m.find_or_insert(2, m[1]);                      // ERROR: copied only when the key is absent
m.find_or_insert(2, m[1].clone());              // OK
```

A spread, a map's key, and the element of `find_or_insert` and `try_find_or_insert` are
borrowed for the whole operation, as a parameter of managed type is in any other call. So is
what a call through a procedure value takes.

Of these operations, one called through a procedure value or a slot goes by its type
alone, which has no way to take over an element or to say what a pack's element leaves
behind. So an insertion into a container of move-only elements, or an `append` or
`try_append` of elements that hold borrows, is not a procedure value and meets no slot:
a procedure of the program's own that calls it can be.

The `try_` forms (`try_append`, `try_insert`, and `try_find_or_insert`) use the
same ownership rules and leave the container unchanged on failure:

- A borrowed place is copied only on success and is unchanged on failure.
- A temporary or `move(x)` is dropped on failure. `move(x)` leaves `x` dead
  whether insertion succeeds or fails.

```loke
connections.try_append(connect("c.example")) or_return;  // dropped if the append fails
```

A caller that must keep the element when space runs out reserves first, with
`try_reserve`, and then inserts with `move(...)`, which cannot fail for want of
space. `reserve` takes its capacity exactly, so a loop that does this for each
element reserves ahead, as
[dynamic array container operations](#dynamic-array-container-operations) shows.

#### Dynamic array container operations

Along with `len` and `cap`, a dynamic array supports these, whose parameters have
the names written here, for a [named argument](#named-arguments) such as
`x.insert(index = 0, elem = v)`:

- `x.append(..elems)` adds elements at the end, and `x.insert(index, elem)` adds one
  before the element at `index`, or at the end when `index` is `x.len()`. Both
  follow [Container insertion](#container-insertion).
- `x[low:high]` slices it, producing a borrowed view under the ordinary [slice
  rules](#slices).
- `x.sort()` sorts in place, as [`slice.sort`](standard-library.md#sorting-slices) does for a
  `[]mut T`.
- `x.swap(left, right)` makes two elements [trade contents](standard-library.md#swapping-elements).
- `x.clear()` sets `len` to 0 and leaves `cap` unchanged.
- `x.resize(count)` sets the length to `count`, zero-filling new elements and
  growing the capacity if needed.
- `x.reserve(capacity)` makes the capacity at least `capacity` without changing the
  length. An array that has to grow gets a capacity of exactly that.
- `x.shrink(min_capacity = 0)` reduces the capacity to the current length, or to
  `min_capacity` when that is more.
- `x.pop()` removes and returns the last element as `Option(T)`; an empty array
  has nothing to pop and returns `.none`.
- `x.remove_unordered(index)` removes and returns an element in O(1) by moving the
  last element into its location.
- `x.remove(index)` removes and returns an element while preserving order.
- `x.allocator()` returns the allocator the array allocates from (see [Dynamic
  arrays](#dynamic-arrays)).

How far `append`, `insert`, and `resize` grow the capacity is
implementation-defined, and is geometric, so that adding elements one at a time
costs amortized constant time each. `reserve` does not round its request up to
that step: code that reserves room for one more element on each pass reserves
ahead instead, as in `x.reserve(x.cap() * 2 + 8)` when `x.len() == x.cap()`.

#### Creating and releasing slices and dynamic arrays

Managed dynamic arrays need no explicit construction or deletion: the zero value
is usable, literals create managed values, and `reserve` sets aside capacity.
[`drop`](#owners-and-drop) releases an owner before scope exit, and a full
assignment then revives the variable.

`make` returns an ordinary owning value, cleaned up at scope exit like any
other, and follows the allocator's [failure policy](#allocation-failure).
`try_make` returns the failure instead; in a procedure returning a compatible
`Result`, `or_return` propagates it. Moving the owner still requires `move`:

```loke
Log :: struct { lines: [dynamic]string }

open_log :: proc(allocator: mem.Allocator) -> Result(Log, mem.Allocator_Error) {
	lines := try_make([dynamic]string, 0, 64, allocator) or_return;
	return .ok(Log{lines = move(lines)}); // `lines` is dead now and needs no `drop`
}
```

Where a container must deliberately outlive its scope uncleaned,
[`unsafe.forget`](#unsafeforget) suppresses the cleanup of that one value.

### Ranges

`Range(T)` is the compiler-provided generic type of a [range
literal](#range-literals). `T` must be an integer or rune type. `Range` is a
predeclared name, like [`Simd(T, N)`](#simd-vectors) and shadowable the same
way, so the type is writable wherever a type is.

A range is an ordinary first-class value, not a piece of loop syntax. It may be
bound to a variable, passed to a parameter, inferred into a `$` parameter,
returned, or stored in a field, and it keeps its half-open or closed kind
wherever it travels:

```loke
window :: proc(n: int) -> Range(int) { return 0 ..< n; }
low_of :: proc(r: Range($T)) -> T { return r.low; }

foreach (i in window(3)) { fmt.println(i); }   // 0 1 2
assert(low_of(3 ..= 7) == 3);
```

`Range(T)` has three public fields (`low: T`, `high: T`, and `closed: bool`), so
code that must inspect a range rather than walk it reads them directly. `x in r`
tests membership: it holds when `r.low <= x` and `x < r.high`, or `x <= r.high`
for a closed range, evaluating `x` and then `r` once each. A written range takes
its endpoint type from a typed `x`, so `ch in 'a' ..= 'z'` tests a `u8` against
a `Range(u8)`; a range of unfixed endpoints otherwise defaults to `int` or
`rune` as a range literal does, and the element converts to the range's endpoint
type.

```loke
is_lower :: proc(c: rune) -> bool { return c in 'a' ..= 'z'; }
static_assert(3 in 0 ..< 10);
```

A range satisfies [`Iterable`](standard-library.md#standard-interface-catalogue) with `Element`
equal to `T`, which is what lets a range reach generic code written against that
interface. It is not a [`Sequence`](standard-library.md#standard-interface-catalogue): a range
stores no elements, so it has neither `len` nor indexing.

## SIMD vectors

`Simd(T, N)` is a fixed-width vector of `N` lanes of `T` on which the ordinary
arithmetic operators act lane-wise. It is a predeclared name and a member of the
public `Type_Kind`. It exists so that a program that must be explicit about
vector width can be, without leaving the language for intrinsics; ordinary array
code that the optimizer happens to vectorize needs none of this.
[`core:simd`](standard-library.md#coresimd) has what the operators cannot spell.

`Simd` is a value type with no lifecycle: it owns nothing, it is trivially
copied, and its zero value is every lane's zero.

### Element types and lane counts

`T` must be a boolean, integer, or floating-point type: `bool`, `i8` through
`i64`, `u8` through `u64`, `int`, `uint`, `uintptr`, `f16`, `f32`, or `f64`.
`distinct` over a permitted element is also permitted.

`N` must be a constant power of two from 1 through 64, and `N * size_of(T)` must
not exceed 64 bytes. These limits are independent of the target's available
vector registers.

A `Simd(bool, N)` is the **lane mask** type. Its lanes are one bit of
information each; its representation is one byte per lane, so `size_of` and
`align_of` follow the rules below like any other vector.

### Layout

`size_of(Simd(T, N))` is `N * size_of(T)`, and `align_of(Simd(T, N))` is
`size_of(Simd(T, N))`: a vector is aligned to its own size, which is what
permits an aligned whole-vector load. A vector is therefore not the array with
the same element and count: `Simd(f32, 2)` has size 8 and alignment 8, while
`[2]f32` has size 8 and alignment 4.

`runtime.Type_Info` reports the element type and lane count for
`Type_Kind.Simd`.

### Construction and conversion

A `Simd` is written as a composite literal with one element per lane, in lane
order:

```loke
lanes: Simd(f32, 4) = {1.0, 2.0, 3.0, 4.0};
zeroes: Simd(f32, 4) = {};
```

A scalar converts to a vector implicitly wherever a vector is expected,
producing the **splat**: every lane equal to that scalar. The reverse is not a
conversion:

```loke
doubled := lanes * 2.0;                 // the scalar splats to all four lanes
half: Simd(f32, 4) = 0.5;               // {0.5, 0.5, 0.5, 0.5}
one_lane := Simd(f32, 4){0.5};          // {0.5, 0, 0, 0}: a literal fills lanes
```

A literal is not a splat. It lists lanes, and the ones it omits take the lane
type's zero, exactly as an array literal's do.

An explicit `Simd(U, N)(v)` converts each lane of `v` from `T` to `U` under the
same rule the scalar conversion `U(lane)` would use, and requires the same lane
count. There is no implicit conversion between two vector types, and no
reinterpretation of one vector type as another: a bit-preserving
reinterpretation crosses the `core:unsafe` boundary like any other.

### Lane-wise operators

Every operator below applies lane-wise and produces a vector of the same lane
count. Both operands must have the same `Simd` type after splatting; mixing two
different vector types is an error.

| Operators | Element types | Result |
|---|---|---|
| `+`, `-`, `*`, `/` | integer, float | `Simd(T, N)` |
| `%`, `+%`, `-%`, `*%` | integer | `Simd(T, N)` |
| unary `-` | signed integer, float | `Simd(T, N)` |
| `&`, `\|`, `~`, `&~`, unary `~` | integer, `bool` | `Simd(T, N)` |
| `<<`, `>>` | integer | `Simd(T, N)` |
| `==`, `!=`, `<`, `<=`, `>`, `>=` | integer, float, `bool` (equality only) | `Simd(bool, N)` |
| `&&`, `\|\|` | any | rejected |

A comparison **yields a lane mask, not a `bool`**. `a < b` on vectors has type
`Simd(bool, N)`, so it cannot be an `if` condition; reduce it first with
`simd.any` or `simd.all`. This is why `&&` and `||` are rejected on vectors:
they short-circuit, and there is nothing lane-wise for a short circuit to mean.
Use `&` and `|` on the masks instead.

Every lane obeys the scalar rule for its own operator, unchanged. Integer
division or remainder by a zero lane panics as it does for a scalar, and any
zero divisor lane panics for the whole operation. Integer lanes, signed and
unsigned, are checked as integer scalars are: when `+`, `-`, `*`, `/`, or unary
`-` overflows in any lane, the whole operation panics, and `MIN % -1` is 0. A
kernel that wants wrap asks for it with [`+%`, `-%`, and
`*%`](#integer-overflow), lane by lane. A shift count at or beyond the element's
width is defined exactly as it is for a scalar, the limit of the repeated
one-bit shift, and a shift's right operand is a vector too, so `v << 2` splats
the count. The count vector has the element type, which may be signed; a
negative count lane panics the whole shift, as a negative scalar count does, and
a constant negative lane is a compilation error. A constant zero divisor lane is
a compilation error too, as a constant zero scalar divisor is.

Floating-point lanes follow the scalar floating-point rules unchanged: no
contraction the source did not write, and no reassociation.

### Lane access

`v[i]` reads a lane and `v[i] = x` writes one. The index must be a constant in
range. Use an array when the index is known only at runtime.

`v.len()` is the lane count, a compile-time constant. A vector is not a
sequence: it has no iteration, no slicing, and no `[:]`.

### What SIMD does not do

`Simd(T, N)` is not foreign-ABI-safe and cannot appear in a foreign signature,
foreign global, or `@(export)` declaration. Pass a pointer to an array instead.

`Simd` specifies portable lane behavior and width, not a particular machine
instruction.

## Map types

### Maps

A map associates keys with values. Its zero value is empty and immediately
usable, and its backing storage is released automatically.

**Iteration order is unspecified.** It can differ between iterations of one
unmodified map, between maps with the same entries, and between program runs. To
get a stable order, collect and sort the keys. Map iteration is not valid on an
executed [compile-time path](#compile-time-procedure-evaluation), because
compile-time results must be reproducible.

Any type can be a map key when it satisfies `Hashable`, with a
**coherent** `==` and `value.hash(seed: uint) -> uint` (equal values produce
equal hashes). Built-in conformances are the list under the [standard interface
catalogue](standard-library.md#standard-interface-catalogue). For a user-defined key, both
operations must be inherent to the key type; caller-local extensions do not
qualify, so a `map[K]V` uses one equality and hashing policy across packages. A
different policy wraps the key in a local `distinct` type with its own inherent
operations, or uses a library map type with explicit hasher and equality
parameters.

A struct, union, or anonymous record gets a generated `hash` when it declares
neither `==` nor `hash`, keeps its generated
[structural equality](#comparison-operators), and every field or variant payload
is hashable. A component with custom equality must also supply its own `hash`.

A [distinct type](#distinct-types) that declares neither `==` nor `hash` keys a
map as its underlying type does: by that type's `==` and `hash` when it declares
them, and otherwise by the generated or built-in pair. It has that `hash` as a
member. A distinct type that declares either half must declare the other, as a
key and as a component, since its underlying type's half would not be coherent
with it.

Generated hashing combines fields in declaration order, or a union's variant
followed by its payload, just as a fixed array combines its elements. It calls
each component's hash and is coherent with generated equality. Packed structs,
records holding an [`Uninit(T)`](#uninitialized-capacity), and capture literal
records do not get a generated hash.

```loke
Point :: struct { x, y: int }
visits: map[Point]int = {};    // no `==` or `hash` written
visits[Point{1, 2}] = 1;
```

Keys must be copyable and are copied into the map on insertion. A move-only key
is rejected where the map type is named; move-only *values* are allowed
(see [Container insertion](#container-insertion)).

```loke
m: map[string]int = {};
m["Bob"] = 2;          // insert or update
fmt.println(m["Bob"]); // read; panics if "Bob" is missing
m.remove("Bob");       // returns the removed value as `Option(int)`
```

A map literal initializes a map:

```loke
m := map[string]int{
	"Bob" = 2,
	"Chloe" = 5,
};
```

A map literal allocates from the destination's allocator: the declaration's
`via` allocator, or `mem.default_allocator()` without one, as for [dynamic
arrays](#dynamic-arrays). Use `try_make` to handle allocation failure as a
`Result`; `make` returns the owning map and follows the [allocator failure
policy](#allocation-failure).

**Among index expressions, only `m[key] = elem` creates an entry.** It supplies
the complete element and mutably borrows `m` for the statement because insertion
may reallocate. Unlike [dynamic-array
assignment](#assigning-to-a-dynamic-array), it can insert at a previously absent
key.

**Every other index position requires an existing entry** and panics if the key
is missing. This includes reads, field or element chains (`m[key].wins = 7`),
compound assignments (`m[key] += 1`), `inout` arguments, and `&m[key]`. No index
form creates a zero value, so no-zero element types work normally.

An index names the element where the map stores it, a
[place](#places-and-overlap) like a dynamic array's element. A read copies it
as it copies any place's value, so `v := m[key]` clones a managed element and
rejects a move-only one, and a [`switch` over `m[key]`](#switch-ownership)
borrows it.

```loke
Score :: struct {
	wins: int,
	losses: int,
}

m := map[string]Score{
	"Bob" = { 0, 0 },
	"Chloe" = { 1, 1 },
};

m["Bob"] = { 3, 3 };
m["Chloe"].wins = 0;    // allowed: assigns the field of the stored value
m["Dana"].wins = 7;     // panics: "Dana" has no element whose `.wins` could be written
```

A lookup that tolerates a missing key is a method; each is listed under [Map
container operations](#map-container-operations):

```loke
present := "Bob" in m;                         // presence only
bob := m.lookup_value("Bob") or_else Score{};  // an owned copy, or a fallback
switch (m.find_mut("Bob")) {           // a pointer to the stored element
case .some(slot): slot^ = { 2, 2 };
case .none:
}

counts: map[string]int = {};
counts.find_or_insert(word, 0)^ += 1;          // inserts 0 first when `word` is absent
```

A pointer from `find`, `find_mut`, `find_or_insert`, or `&m[key]` borrows the
map for as long as it is live, so no insertion can reallocate the table under
it. `find` is the read-only probe: its receiver is immutable, so it serves a
path that has no `inout`, and an element that is
[move-only](#lifecycle-hooks-and-resource-types), which `lookup_value` could not
copy out.

A `map[string]V` is queried with a `string_view` as well as a `string`.
`view in m`, `m[view]` in every position but the inserting one, and the
non-storing lookups (`find`, `find_mut`, `lookup_value`, and `remove`) all take
the borrowed form, so a query builds no owned key and an owned one is not cloned
to be compared:

```loke
counts: map[string]int = {};
counts["hellope"] = 1;
word := text[0:7];              // a `string_view` into a longer buffer
if (word in counts) { use(counts[word]); }
```

This works because the two spellings hash and compare identically: both satisfy
[`Hashable`](standard-library.md#standard-interface-catalogue) through the same byte-wise mix.
`m[key] = elem`, `try_insert`, and `find_or_insert` store the key and therefore
still take the owned `string`.

#### Map container operations

The built-in map supports these container operations, whose parameters have the
names written here:

- `some_map.len()` returns the number of entries.
- `some_map.cap()` returns the current capacity. An insertion can reallocate
  when it exceeds this capacity.
- `some_map.clear()` removes all entries and retains the capacity.
- `some_map.reserve(capacity)` reserves capacity for at least the requested
  number of entries.
- `some_map.shrink(min_capacity = 0)` removes excess capacity, keeping room for at
  least `min_capacity` entries.
- `some_map.allocator()` returns the map's allocator, as for a [dynamic
  array](#dynamic-arrays).
- `some_map.try_insert(key, elem)` inserts or updates the entry, returning the
  [allocation error](#allocation-failure) rather than following the policy. It
  is the recoverable call form of `m[key] = elem`.
- `some_map.find(key)` returns `Option(^V)`: a read-only pointer to the existing
  value, or `.none`. It does not insert, and its receiver is immutable.
- `some_map.find_mut(key)` returns `Option(^mut V)`: the same lookup through a
  mutable borrow of the map. It does not insert. `&mut m[key]` returns the same
  mutable pointer without the `Option`, and panics if the key is absent.
  `&m[key]` returns a read-only `^V`.
- `some_map.find_or_insert(key, elem)` returns `^mut V`: a pointer to the
  existing value, or to `elem` after inserting it under `key`. `elem` is
  evaluated either way and taken as any [inserted element](#container-insertion)
  is; when the key is already present, it is dropped. Allocation failure follows
  the [policy](#allocation-failure); `try_find_or_insert` returns the error
  instead.
- `some_map.remove(key)` returns `Option(V)`: the removed value, or `.none` when
  the key was absent.
- `some_map.lookup_value(key)` returns `Option(V)`: an independently owned copy
  of the existing value, or `.none`. It does not insert, and its receiver is
  immutable. It evaluates its receiver before its key and performs exactly one
  lookup; a managed element is cloned once, inside the operation.

## Structured and algebraic types

### Type alias

A type alias gives another name to a type:

```loke
My_Int :: int;
static_assert(My_Int == int);
```

#### Parametric aliases

An alias whose type binds `$` names is parametric: an application supplies
them, and denotes the type the alias's body denotes with each name bound.

```loke
Io_Result :: Result($T, Io_Error);
Buf :: [$N]u8;

static_assert(Io_Result(int) == Result(int, Io_Error));
static_assert(Buf(16) == ([16]u8));
```

- **Parameters.** The parameters are the distinct `$` names of the body, in
  the order each first appears, so `Lookup :: map[$K]Option($V)` is applied as
  `Lookup(string, int)`. A name is a constant parameter where it is an array
  length, a `Simd` lane count, or a generic argument whose parameter is a
  constant, with that parameter's type, which the arguments before it may decide;
  elsewhere it is a `type` parameter. A
  name bound both ways, or written where no argument can bind it, such as inside
  an array-length expression or a call that computes a type, at any depth, is an
  error.
- **No identity.** An application is the type its body denotes, not a new one:
  `Io_Result(int)` is `Result(int, Io_Error)` wherever either is written, in
  type identity, conversions, overloads, `typeid`, and printing. A type's name,
  in a diagnostic, a `typeid`, or a reflected descriptor, is its expansion's.
- **Names.** The body's names resolve where the alias is declared, the
  arguments' where the application is written, so a private name in the body
  is the declaring package's even when an importer declares one of its own.
- **Uses.** An application takes exactly the alias's parameters, positionally,
  and a bare `Io_Result` names nothing. A parameter pattern written through an
  alias, `r: Io_Result($T)`, matches and ranks as its expansion
  ([Specialization](#specialization)). An `impl` subject may apply an alias,
  to types as in `impl Io_Result(string)` or to `$` names as in
  `impl Io_Result($T)`. Where the application's expansion applies a generic
  `struct` or `union`, the block is a [block on that
  application](#methods-and-implementation-blocks), as
  `impl Result($T, Io_Error)` written where the alias is declared would be: it
  is on those instances and on no other, inherent or an extension by the
  generic type's package, and as specialized as that subject, so
  `impl Io_Result(string)` specializes `impl Io_Result($T)`. Where the
  expansion is anything else, as `Buf(4)`'s is, the block is on that one type,
  and an application to `$` names, `impl Buf($N)`, is an error.
- **Declaration.** A parametric alias is declared at package scope. Its body
  names a type: not a `distinct` type at any depth, which would be new, nor a
  call that computes one. An alias may not refer to itself, directly or through other
  aliases.

### Distinct types

A distinct type is a new type with the same representation as its underlying
type.

```loke
My_Int :: distinct int;
static_assert(My_Int != int);
```

A distinct type may define its own methods, operators, named constructors,
conversion hooks, interfaces, and formatting. Compared with its underlying type:

- **Comparisons** are inherited: a distinct type is comparable, and ordered,
  exactly when its underlying type is, and its values compare as the underlying
  values do. A comparison overload declared for the distinct type takes
  precedence, as for any user type, and so does a comparison that [falls
  back](#operator-declarations) to one: a distinct type that declares `<`
  orders by it under all four operators. A declared comparison is never
  replaced by the inherited one: where a distinct type's inherent `<`, or the
  ordering operator written, is not visible, ordering its values is an error,
  as comparing a value is where its inherent `==` is not visible.
- **Hashing** follows equality: a distinct type that declares neither `==` nor
  `hash` has its underlying type's `hash`, so it [keys a map](#maps) as that type
  does.
- **Other operations** are not inherited: `Meters :: distinct f64` supports no
  arithmetic until it is given some. Bring them over one at a time with an
  ordinary forwarding declaration that unwraps to the underlying type, or in
  bulk with the [`delegate`](#delegating-operators) form.
- **Copy and drop hooks** are record lifecycle roles, so a resource-bearing
  distinct type wraps a record that owns the lifecycle.
- **Copying** is not inherited either: a copyable distinct type has its own
  generated `try_clone` and `clone`, typed in the distinct name and copying as
  its underlying type does, so it satisfies `Cloneable`.
- **Converting** between a distinct type and its underlying type keeps the
  representation, so it follows the ordinary copy rule: a managed operand read
  from a place is cloned, and `move(x)` or a temporary transfers instead. A
  move-only operand must be moved. The conversion is written, `My_Int(n)` and
  `int(m)`, with one exception: an [unfixed constant](#unfixed-constants) has
  no type yet, so it converts to a distinct type [as it would to the underlying
  type](#implicit-type-conversions), under that type's range and rounding
  checks.
- **Procedures** follow the same rule. A named procedure, `Type.member`
  included, or a procedure literal stands where an unfixed constant does: it
  converts to a distinct procedure type when its own type is the wrapped
  signature or converts to it, as a procedure that retains nothing does to a
  signature with an [`@(escape=stored)`](#escapelevel) parameter. A procedure
  held in a variable, parameter, or field already has a type, and so does a
  [conditional expression](#conditional-expression) between two procedures;
  each converts as written, in either direction, in one step with the same
  weakening. A value of a distinct procedure type is called as the procedure
  it wraps and converts to a [`dyn proc` view](#borrowed-callable-views) of
  that signature, so neither needs the conversion.
- **Variants** are kept: a distinct type over a union constructs its variants,
  answers `.as(.name)`, and a `switch` over it takes [variant
  cases](#inspecting-a-union) and must cover them. It is still not a union to
  [`is_union`](#built-in-procedures), so [per-variant switch
  cases](#per-variant-switch-cases) and [union argument
  expansion](#union-argument-expansion) reject it until it is converted.

```loke
n := 7;
a: My_Int = 3;       // an unfixed constant takes the distinct type
b := My_Int(n);      // a typed value converts as written
c: My_Int = n;       // ERROR: `n` is an `int`
ok := a < 10;        // the constant becomes a `My_Int`, and `<` is inherited
```

```loke
Handler :: distinct proc(n: int) -> int;
twice :: proc(n: int) -> int { return n * 2; }

h: Handler = twice;                   // a named procedure takes the distinct type
f := twice;                           // a `proc(n: int) -> int` value
g := Handler(f);                      // a typed value converts as written
bad: Handler = f;                     // ERROR: `f` already has a type
plain := (proc(n: int) -> int)(h);    // and so back; an alias shortens the type
same := h == twice;                   // `twice` becomes a `Handler`
view: dyn proc(n: int) -> int = h;    // viewed as the procedure it wraps
```

Each named aggregate type (`struct`, `enum`, or `union`) is distinct: two
declarations with the same fields are two types.

```loke
Marker :: struct {}
Other :: struct {}
static_assert(Marker != Other);
```

`distinct` over an [anonymous record](#anonymous-records), written in place or
through an alias, is rejected: a nominal record is declared with `struct`, which
also gives it what a nominal record owns. So is `distinct` over a `struct`,
`union`, or `enum` written in place, which is already nominal once declared.

#### Delegating operators

`delegate` generates forwarding overloads from a list of operator symbols,
parsed exactly as [`operator(...)`](#operator-declarations), inside an `impl`
block for a distinct type. It replaces the one-line unwrap-apply-wrap overload a
numeric newtype would otherwise write for every operator it wants:

```loke
Meters :: distinct f64;

impl Meters {
	delegate(+, -);
}

a := Meters(3);
b := Meters(4);
c := a + b;      // Meters(7): generated (a, b: Meters) -> Meters
a += b;          // += follows from + by the compound-assignment fallback
ok := a < b;     // inherited: a distinct type keeps its comparisons
```

For each listed symbol, `delegate` generates the underlying type's overloads of
that operator (fixed at declaration time, so a caller's extensions cannot change
them), substituting the distinct type for the underlying type in every operand
and result. Each generated overload unwraps its operands, applies the underlying
operator, and wraps a result *of the underlying type* back; a result of any
other type (a comparison `bool`, a dot-product `f32`) passes through unchanged.
Compound-assignment forms follow from their binary operators via the [fallback
rule](#operator-declarations), so delegating `+` also gives `+=`.

A mixed-operand operator such as `Meters * f64 -> Meters` is written by hand.
Listing a symbol the underlying type does not define is an error, and delegating
one already declared explicitly in the same block is a redeclaration.

`delegate` in an `impl` for a non-`distinct` type is an error. Non-operator
behavior, including a `hash`, `compare`, or `format` method, is re-exported by
an ordinary one-line receiver method that unwraps, calls, and where relevant
wraps; these are rarer and need no bulk form.

### Structs

A struct is a record that contains named fields.

A `struct` type is written only as the value of a constant declaration,
`Name :: struct { ... }`, so every struct has a name and is a new **nominal**
type, owned by the package that declares it. A record described in place, such
as a field's type or a procedure's result, is an [anonymous
record](#anonymous-records), whose identity is **structural**. A struct carries
what needs an owner: private fields, [lifecycle
hooks](#lifecycle-hooks-and-resource-types), `@(move_only)`, field and [layout
attributes](#struct-layout-attributes), and the [field order](#destructuring)
its package alone may rely on. Literals, selection, destructuring, equality,
layout, formatting, and reflection follow one set of record rules for both
kinds.

The dot operator selects a field:

```loke
Vector2 :: struct {
	x: f32,
	y: f32,
}
v := Vector2{1, 2};
v.x = 4;
fmt.println(v.x);
```

For a pointer to a struct, `p.field` is equivalent to `p^.field`.

A selector reaches the fields its operand's type declares and no others. The
fields of a field are selected through it, as in `entity.position.x`.

#### Anonymous records

A parenthesized field list is a record type with no declaration site: the
lightweight product type, written wherever a type is written. Its fields are
either all **labeled**, `(name: Type, ...)`, or all **unlabeled**,
`(Type, Type, ...)`:

```loke
entry: (key: string_view, value: int);
Entry :: (key: string_view, value: int);   // an alias, not a new nominal type
lookup :: proc(k: string_view) -> (value: int, found: bool) { ... }
divmod :: proc(a, b: int) -> (int, int) { return {a / b, a % b}; }
pairs: [dynamic](int, string_view) = {};
```

A labeled record has at least one field and an unlabeled one at least two. One
value needs no record: it is written as its type alone.

Its identity is **structural**: the ordered sequence of its fields' names and
types. Two records with the same fields in the same order are the same type
wherever they are written; the same fields in a different order are different
types. A field name is part of the type, so `(a: int, b: int)` and
`(x: int, y: int)` are unrelated. An unlabeled field's position is its name:
`(int, int)` is one type wherever it is written, and it is a different type from
every labeled record, `(a: int, b: int)` included. A labeled record [converts
implicitly](#implicit-type-conversions) to the unlabeled record of its field
types, dropping the names, so `pair: (int, int) = bounds();` and passing
`bounds()` to a `(int, int)` parameter both work. Nothing converts the other way
or between two sets of names, and the conversion is of values: a procedure type
that returns `(low: int, high: int)` is not one that returns `(int, int)`.

Every field is public. A labeled field is selected by name; an unlabeled field
has no name to select, so an unlabeled record is taken apart only by
[destructuring](#destructuring) and built only by positional literal elements.
Copy, move, drop, equality, formatting, and reflection follow the ordinary
structural rules. A record whose fields are all ordered is itself
[ordered](#comparison-operators), field by field in declaration order, so a
`[dynamic](priority: int, id: int)` sorts without a comparator. An unlabeled
record prints as `(1, true)`, and reflection reports each of its fields with the
empty name `""`. No package declares a record, so methods on one are
[extensions](#methods-and-implementation-blocks).

A record is constructed by a contextually typed composite literal or through a
type alias:

```loke
entry: Entry = {key = "port", value = 8080};
named := Entry{key = "port", value = 8080};
return .ok({key = k, value = v});
q, r := divmod(17, 5);
```

A parenthesized group is a record type when its first field is **labeled** or
when it holds a comma at its own depth. The only such comma an expression holds
separates the [`where` conditions](#where-clauses) of a definition such as
`struct($T: type) where A, B { ... }`, and it does not count: the definition's
`{` ends the list. `(T)` in expression position stays grouping and is not a
type, `(a, b)` is a record type of two types rather than a value, and
`Foo(x: int)` is not a generic application. A labeled group whose alternatives
are separated by `|` is an [anonymous union](#anonymous-unions) instead.

#### Destructuring

Two or more bindings on the left of `:=` or `=`, with one record on the right,
project that record's fields positionally. A single binding takes the whole
value. `foreach`'s binding list is the same rule. A `_` padding field has no
name, so it fills no binding. An [unlabeled](#anonymous-records) field is not
padding: its position is its name, and it fills its binding.

```loke
q, r := divmod(17, 5);
low, high = minmax(a, b);
foreach (key, value in table) { ... }
```

The record must have exactly as many fields as there are bindings, and every
one must be visible at the use site. Private fields are not filtered out, and
`_` does not bypass visibility. Destructuring is flat: a binding takes a whole field,
whatever that field's own shape is. Only a `foreach` header
[nests](#element-bindings), because an adapter such as `indexed()` wraps an
element that is itself a record; a declaration destructures a nested field in a
second step, `entry, index := pair; key, value := entry;`. A switch case takes a
record payload's fields by the same rule, one level deep (see [Inspecting a
union](#inspecting-a-union)). Every binding form takes a subset of one pattern
grammar; see [grammar.md](grammar.md#statements).

A nominal record (a struct, or a `distinct` type over one) destructures only in
the package that declares its fields, since that package may reorder them.
Elsewhere the value is bound whole and its fields selected by name. An
[anonymous record](#anonymous-records) destructures anywhere: its field order is
its type identity. So does a struct declared [`@(positional)`](#positional),
which promises its field order.

```loke
x, y := geom.origin();          // ERROR: `geom.Point`'s fields are declared in `geom`
low, high := geom.bounds();     // fine: `bounds` returns `(low: int, high: int)`
```

Ownership follows the operand's category, exactly as every other binding does:

- A **place** clones. `x, y := point` copy-initializes each binding and `point`
  stays live and drops normally. Each retained field must be copyable, and each
  is a copy of its own. This projects fields; it does not call the containing
  record's copy hook.
- A **temporary** or `move(...)` consumes. Retained fields transfer without
  cloning. The containing record must have neither a custom `hook(copy)` nor a
  custom `hook(drop)`: decomposing a value whose hooks own its lifecycle is
  rejected rather than given an exception; its *fields* may have hooks of their
  own.

`_` discards. It clones nothing from a place; in a consuming form the discarded
field drops exactly once, in reverse declaration order, after every retained
binding is published.

A destination of `=` takes the whole field, so it needs a type the field converts
to without viewing or repeating it: [widening a union](#widening-by-label)
applies, but `name_view, n = record` with a `string` field is an error, as is
any view of a field or a scalar field splatting into a vector. Assign such a
field by name.

Retained fields are prepared in declaration order before any binding is
published, and assignment follows the ordinary prepare-then-write rule. If
cloning fails, it cleans partial field temporaries and leaves the source
untouched.

```loke
// The temporary is consumed: nothing is cloned.
name, bytes := read_document(path) or_return;

// The place is cloned.
doc := read_document(path) or_return;
doc_name, doc_bytes := doc;
```

#### Struct literals

A struct literal starts with its type and a pair of braces. Elements may be
positional, named, or a mix with every positional element first. Any field the
literal omits takes its type's zero value, and a field whose type has no zero
cannot be omitted:

```loke
Vector3 :: struct {
	x, y, z: f32,
}
v: Vector3;
v = Vector3{};           // zero value
v = Vector3{1, 4, 9};
v = Vector3{1, y = 4};   // positional first, then named; `z` zero-fills
```

A `_` padding field takes no element: positional elements fill the named fields
in order, and the padding is zero.

A positional element is allowed only in the package that declares the struct's
fields; elsewhere, as with [destructuring](#destructuring), every element names
its field, so a reordering in the declaring package cannot silently move a value
into another field of the same type. `geom.Point{3, 4}` is an error outside
`geom`, and `geom.Point{x = 3, y = 4}` is the literal. A struct declared
[`@(positional)`](#positional) promises its field order, so its literal may be
positional in any package.

Elements evaluate **in source order**, whatever field each one names, and are
then placed into field-order storage.

#### Required fields

A field marked `@(required)` must be supplied by every literal of its struct,
positionally or by name. Its other fields still zero-fill:

```loke
Account :: struct {
	@(required) id: u64,
	name: string,
}

a := Account{id = 7};        // `name` is ""
b := Account{name = "x"};    // error: the literal must supply `id`
```

A struct with a required field has [no zero value](#types-with-no-zero-value),
so `Account{}`, a static-duration `Account` without an initializer, a `make`
length, and `resize` are rejected too, and so is anything that contains an
`Account` and would manufacture one. Use it where zero is representable but not
a valid value of the field: an identifier, a handle whose zero is a live
resource, a count that must be positive.

A field that groups values without needing a type of its own is an anonymous
record; a nested group that needs hooks, privacy, or attributes is a declared
struct of its own.

```loke
Window :: struct {
	title: string,
	position: (x, y: int),
	size: (width, height: int),
}

w := Window{title = "Editor"};
w.size.width = 800;
```

#### Struct layout attributes

`@(packed)` and `@(align=N)` control a struct's layout; see [Layout and ABI
attributes](#layout-and-abi-attributes).

### Unions

A union is a discriminated union, also known as a tagged union or sum type.
Every variant is **named**, and a variant may carry a payload or carry nothing.
A `union` type is written only as the value of a constant declaration, so every
union has a name and is a new **nominal** type; a union described in place is an
[anonymous union](#anonymous-unions), whose identity is structural.

```loke
Value :: union {
	flag:   bool,
	number: i32,
	real:   f32,
	text:   string,
	absent,            // payloadless: a bare name
}

v: Value = .text("Hello");
```

A variant with a payload is written `name: Type`; one without is the bare name,
and `name:` with nothing after the colon means the same. A bare type is not a
variant: the name is the variant's identity, so two variants may carry the same
payload type and remain distinct. A payloadless variant may therefore not be
named by a type in scope: `union { int, string }` is rejected rather than read
as two payloadless variants.

```loke
Temperature :: union { celsius: f64, fahrenheit: f64 }   // two variants, one payload type
```

#### Constructing a variant

`.name(payload)` builds a variant where the union type is known from context;
`U.name(payload)` names the union explicitly. A payloadless variant is written
without the call: `.name`, or `U.name`. So is a variant whose payload is `Unit`,
which has only one value: `.ok` builds `Result(Unit, E)`, and `.ok(Unit{})`
remains valid.

```loke
v = .number(7);
v = Value.number(7);
v = .absent;
return .ok; // in a procedure returning Status(E) or Result(Unit, E)
```

The payload is [taken as an initialization
takes it](#value-semantics-and-the-ownership-rule).

Outside a call, `U.name` of a payload variant is the variant's **constructor**:
a procedure value of type `proc(payload: move P) -> U`, where `P` is the payload
type. It takes its payload over, so a place is passed to it as `move(x)`, where
`U.name(x)` would clone the place. The contextual `.name` is not a constructor,
since a destination never chooses the union; a generic union names its instance,
as in `Option(int).some`. The one exception is an `or_return` [failure
operand](#the-failure-operand), where the procedure's result has already chosen
the union, so `.io` is the constructor of its failure payload's `io` variant.

```loke
number := Value.number;   // proc(payload: move i32) -> Value
v = number(7);
```

#### Inspecting a union

A union is inspected with a `switch`, whose cases are variant names. A case may
bind that variant's payload locally with `.name(binding)`, or as a writable
place with `.name(&mut binding)` (see [Switch ownership](#switch-ownership)).
Two or more bindings, `.name(left, right)`, bind the fields of a record payload
instead. This is a deliberately small pattern: each binding is one identifier
(or `_`), and patterns do not nest. Payloadless variants are written as bare
`.name`.

```loke
switch (v) {
case .text(text):
	static_assert(type_of(text) == string);
case .flag(flag):
	static_assert(type_of(flag) == bool);
case .number(number):
	static_assert(type_of(number) == i32);
case .real(real):
	static_assert(type_of(real) == f32);
case .absent:
}
```

The switch reads the union's tag. `type_of(v)` remains `Value` everywhere, while
each branch-local name has the payload type of the variant that introduced it.

Field bindings follow [destructuring](#destructuring): the payload must have
exactly as many fields as bindings, each visible. A nominal record
can be destructured only in the package declaring its fields. `&mut` makes only
its marked field writable. Under [Switch ownership](#switch-ownership), each
binding over a place names the field itself without cloning. A borrow stored
through a writable binding follows the subject's retention and lifetime rules,
including uses after the case ends:

```loke
Expr :: union {
	number: int,
	add:    (left: Box(Expr), right: Box(Expr)),
}

eval :: proc(e: ^Expr) -> int {
	switch (e^) {
	case .number(n):        return n;
	case .add(left, right): return eval(&left^) + eval(&right^);   // borrowed
	}
}
```

A multi-variant or default case binds no payload; it can read the subject
itself, which retains its union type. To access the whole value in such a case,
store a temporary subject in a local before switching. An [expanded
case](#per-variant-switch-cases), `$variant(payload)`, instead gives each
remaining variant its own body and payload binding:

```loke
switch (v) {
case .text(text):    static_assert(type_of(text) == string);
case .number, .real: static_assert(type_of(v) == Value);
case .flag, .absent:
}
```

Only cases introduce switch bindings. `switch (x in set)` switches on a boolean
membership test. If `name` in `switch (name in subject)` is undeclared, the
diagnostic explains that bindings belong in cases and shows the case form.

A switch covering every variant is **exhaustive**. If every case returns, it can
end a value-returning procedure; see [Exhaustive switch](#exhaustive-switch).
Omitting a variant without a default case is an error naming the missing
variants. Unions have no nil state and therefore no nil case.

Writing `_` as the binding name acquires no binding.

`value.as(.name)` reads one variant without a switch. It yields `Option(P)`,
where `P` is that variant's payload type, or `Unit` for a payloadless variant:
`.some` holding a copy of the payload when `name` is the active variant, and
`.none` otherwise. It borrows `value` as a comparison does, so a place keeps its
value and a temporary lives until the end of its complete expression. A
move-only payload cannot be copied out and is rejected; match it with a
`switch`. The argument is always an implicit selector naming a variant of
`value`'s union, and no `impl` or `extend` member of a union may be named `as`.

```loke
radius := shape.as(.circle) or_else 0;
if (shape.as(.empty) != .none) { return 0; }
n := shape.as(.count) or_return;    // in a procedure returning an Option
```

#### Switch ownership

A switch over a **place** borrows it: a payload binding is immutable and
non-owning, and the place keeps its value. The binding names the payload where
the subject stores it, so `&binding` points into the subject, in compile-time
evaluation too. Using a binding of a carrier payload uses the carrier stored
there, so a [mutable reborrow](#weakening-and-reborrows) of that carrier
suspends the binding until the reborrow's last use:

```loke
Node :: struct { value: int, next: Option(^mut Node) }

relink :: proc(cur: ^mut Node) {
	switch (cur^.next) {
	case .some(next):
		copy := cur^.next;   // a mutable reborrow of the stored pointer
		next^.value = 1;     // ERROR: `next` is suspended here
		switch (copy) { case .some(c): c^.value = 2; case .none: }
	case .none:
	}
}
```

A place reached through a pointer is borrowed the same way. While a payload
binding is in use, the payload may not be written through any pointer to that
place: storing into the place or its payload, borrowing it mutably, passing it
on `inout`, and handing a mutable pointer that reaches it to a call, which may
write it, are all rejected. So is a mutable copy of such a pointer, as `q := h`
or `Wrap{h}`, which may write all it points to, as `q := &mut l` beside a
binding of `l.first` would. Reading it, writing beside it, and a read-only copy
of the pointer are not:

```loke
Holder :: struct { first: Option(^mut Node), count: int }

clear :: proc(h: ^mut Holder) { h^.first = .none; }

peek :: proc(h: ^mut Holder) -> int {
	switch (h^.first) {
	case .some(node):
		h^.count += 1;       // beside the payload
		clear(h);            // ERROR: `clear` may write `h^.first`
		q := h;              // ERROR: `q` may write `h^.first`
		return node^.value;
	case .none:
	}
	return 0;
}
```

A switch over a **temporary**, or over `move(subject)`, consumes it. The active
payload transfers into the case's own binding, which is an ordinary managed
local from there on: it can be moved out, and it drops exactly once on every
exit of its case. A case with no binding owns the whole union instead.

Field bindings follow the same two rules field by field. Over a place each
binding views its field of the stored payload. Over a temporary each retained
field transfers into its binding without cloning and drops with it, and a `_`
field drops when the case ends; as for any consuming destructure, the payload
record must have neither a custom `hook(copy)` nor a custom `hook(drop)`.

`.name(&mut binding)` binds a writable payload place, like a mutable `foreach`
binding. It requires a writable subject and borrows it exclusively: the subject
cannot be read or written while the binding or a borrow through it is live.
Assignment replaces the payload in place; the binding cannot be moved or
dropped.

A `&mut` field binding borrows only that payload field. Thus
`.add(&mut left, &mut right)` borrows disjoint places, and unmarked siblings
stay read-only. Borrows through these bindings retain both field precision and
the subject's borrow.

Each execution binds the subject's current payload. A borrow from an earlier
pass does not conflict with the new binding itself, but still carries the
subject's borrow. Storing it back into the carrier used to reach the subject,
as in `cursor = &mut node.next` below, is a
[self-store](#weakening-and-reborrows) and suspends nothing:

```loke
Node :: struct { value: int, next: Option(Box(Node)) }

push_back :: proc(head: ^mut Option(Box(Node)), value: int) {
	cursor := head;
	for (;;) {
		switch (cursor^) {
		case .some(&mut node): cursor = &mut node.next;
		case .none:        cursor^ = .some(box(Node{value, .none})); return;
		}
	}
}
```

#### Per-variant switch cases

A case written `$variant(payload)` covers every variant no earlier case names,
one at a time. The switch behaves as if it listed `case .name(payload):` for
each of those variants, in declaration order, each with its own copy of the
case's body:

```loke
Circle :: struct { radius: f64 }
Square :: struct { side: f64 }
impl Circle { area :: proc(self) -> f64 { return 3.14159 * self.radius * self.radius; } }
impl Square { area :: proc(self) -> f64 { return self.side * self.side; } }

Shape :: union { circle: Circle, square: Square, empty }

area :: proc(shape: ^Shape) -> f64 {
	switch (shape^) {
	case .empty:      return 0;
	case $variant(s): return s.area();   // checked for `.circle`, then for `.square`
	}
}
```

- It is written only in a switch over a union, named or anonymous, and is that
  switch's last case: there is at most one, `default:` cannot follow it, and it
  names nothing else.
- The body is parsed once and checked once per variant it covers, as a [static
  `foreach`](#static-foreach-expansion) body is. A diagnostic in a copy names
  its variant. A variant added later is checked against the body too, so a
  payload that lacks what the body uses is a compile error rather than a case
  `default:` would absorb.
- `variant` is a constant [`meta.Variant`](#compile-time-reflection) describing
  that variant, so `when` can test `variant.name` or `variant.type`. Like every
  reflection value it exists only during compilation. Written `$_`, it binds
  nothing.
- `payload` binds as `.name(payload)` would, under [Switch
  ownership](#switch-ownership): it borrows from a place, owns from a temporary,
  and `&mut payload` is a writable place. For a payloadless variant it is the
  constant `Unit{}`, the value `.as(.name)` holds for one. `$variant` alone
  binds no payload. Field bindings are rejected, since the payloads differ in
  shape.
- Otherwise each copy is an ordinary case: `return`, `break`, `continue`,
  `defer`, `errdefer`, and `or_return` mean in it what they mean in any case.
  When no variant remains, the case expands to nothing and its body is not
  checked.

In a generic procedure the subject's type decides the copies, so one procedure
reports any union however its alternatives were [widened](#widening-by-label):

```loke
report :: proc(error: $E) where is_union(E) {
	switch (error) {
	case $variant(e): fmt.println("failed:", variant.name, e);
	}
}
```

The [`where`](#where-clauses) bound [`is_union(E)`](#built-in-procedures)
reports `report(3)` at the call. Without it, `report(int)` is instantiated and
its expanded case is rejected there. A [union argument
expansion](#union-argument-expansion) over a `$` parameter takes the same bound.

#### Union argument expansion

`f(..u)`, where `u` is a union, calls `f` with the active variant's payload as
the argument named by that variant's label. It means the switch

```loke
switch (u) {
case $variant(payload): f(<the label of variant> = payload);
}
```

so ordinary [overload resolution](#operator-lookup-and-overload-resolution)
picks, for each label, the member of a [procedure
group](#explicit-procedure-overloading) whose parameter has that name:

```loke
Event :: union { key: rune, click: (x: int, y: int), quit }

handle :: proc { on_key, on_click, on_quit }
on_key   :: proc(key: rune) -> bool { ... }
on_click :: proc(click: (x: int, y: int)) -> bool { ... }
on_quit  :: proc(quit: Unit) -> bool { return false; }

running := handle(..event);
```

- The expansion is the call's last argument. The arguments written before it,
  positional or [named](#named-arguments), are passed in every variant's call as
  written, so `update(inout model, ..event)` calls
  `update(inout model, <label> = payload)`. The callee is any callee a call may
  name, a method with its receiver included.
- Every variant is checked at compile time, and with it the arguments before
  the expansion, against the member that variant's call selects. A variant no
  member accepts, or two accept equally, is a diagnostic naming that variant. A
  label names a parameter only here: nothing else names an argument from a
  variant. It names one as a named argument does, so a member whose parameter
  of that name an earlier argument fills does not accept the variant.
- The operand follows [Switch ownership](#switch-ownership). A place lends its
  payload, so a `move` parameter rejects it. A temporary or `move(u)` gives the
  payload up, and the selected call takes it by `move` where its member does. A
  payloadless variant passes `Unit{}`, so its member takes `name: Unit`.
- The call's value is the selected call's. Every expansion has the same result
  type, or none has a result; a call that [never returns](#diverging-procedures)
  stands in for either, and when no selected call returns, neither does the
  expansion. A member with an [`inout` result](#inout-results) is rejected,
  since the expansion yields a value, and a member that [requires its
  result](#require_results) makes the expansion's required.
- The operand is evaluated first, then the selected call, with its receiver
  and the arguments before the expansion. Over a temporary the payload drops
  when that call returns.

`..` over a slice or array still spreads into a [variadic
parameter](#variadic-parameters); the operand's type decides, and a union is
never a sequence. `f(u)` without `..` passes the union whole.

#### Zero values and `@(zero=)`

A union has **no zero value** unless it designates one, because there is no
variant to start at and no nil state to fall back on.

`@(zero=name)` designates one. It is valid only for the *first* declared
variant, and that variant's payload must itself be all-zero, so the union's zero
stays the all-zero representation every other zero is.

```loke
@(zero=none) Maybe :: union { none, some: int }
m: Maybe;              // accepted: the zero is `.none`

Choice :: union { a: i32, b: bool }
c: Choice;             // rejected: a file-scope variable is zero-initialized
d: Choice = ---;       // accepted with `core:unsafe`: storage, with no value in it yet

setup :: proc() {
	local: Choice;     // accepted: a lexical local starts dead instead
	local = .a(1);     // and a full assignment initializes it
}
```

See [Types with no zero value](#types-with-no-zero-value) for how the property
propagates and which operations are rejected for a type that has no zero.

#### The failure protocol and `@(failure=)`

`@(failure=name)` designates one variant of a union of **exactly two** as the
failure one. That makes the union a [fallible expression](#typed-fallibility),
which [`or_else`](#or_else-expression) and [`or_return`](#or_return-operator)
accept on equal terms with `Option` and `Result`.

#### Representation

How a union is stored is the compiler's choice: where it records which variant
it holds, with what values, and in how many bytes. A program may rely on three
things.

- **Size and alignment.** `size_of` and `align_of` of a union are compile-time
  constants, and one compiler release gives a union type the same ones on a
  target wherever it is used. [`@(align=N)`](#alignn) sets the least alignment.
  Another release may give another size
  ([Version policy](releasing.md#version-policy)).
- **The zero.** The zero of a union that [designates one](#zero-values-and-zero)
  is all-zero bytes.
- **The null niche.** A union of exactly two variants, one without a payload or
  with a `Unit` payload and the other with a
  [non-null](#types-with-no-zero-value) payload, is the payload alone: that
  payload's first word is a non-null address, so the null first word is the
  other variant. `Option(^T)` is one address, as is `Option` of a procedure
  value, `cstring_view`, `Box(T)`, or `Shared(T)`; `Option(dyn I)` is its two
  words, and `Result(Unit, ^T)` is one address as `Status(^T)` is. The all-zero
  value is the variant without a reference, whichever was declared first.

Nothing else about the bytes is promised, so unchecked code that reads or builds
a union through its storage depends on one compiler release. A variant's
[declaration index](#compile-time-reflection) names it and is not a stored
value.

#### Anonymous unions

A parenthesized list of labeled alternatives separated by `|` is a union with no
declaration site, the counterpart of an [anonymous record](#anonymous-records):

```loke
Either :: (left: int | right: int);   // an alias, not a new nominal type
find :: proc(key: string_view) -> (found: int | missing:) { ... }

read_config :: proc(path: string_view) -> Result(Config, (io: io.Error | parse: Parse_Error)) {
	text := fs.read_text(path) or_return .io;
	return parse(text) or_return .parse;
}
```

Each alternative is `label: Type`, or `label:` for one that carries nothing. The
colon is required, so `(a | b)` stays a parenthesized expression, and each
alternative has one label, so `(a, b: int | c:)` is an error. There are at least
two alternatives, and their labels are distinct. A trailing `|` is accepted, as
a trailing comma is in a record, so a union written one alternative per line can
end every line alike:

```loke
Event :: (
	key: rune |
	resize: (width: int, height: int) |
	quit: |
);
```

Its identity is **structural**: the ordered sequence of its labels and payload
types, the order [reflection](#compile-time-reflection) reports. The same
alternatives in the same order are one type wherever they are written, in any
package; the same alternatives in another order are a different type, which a
value [widens](#widening-by-label) to.

Otherwise it is an ordinary union. It is built with the contextual
`.label(payload)` or through an alias, `Either.left(1)`, and `Either.left` is
its [constructor](#constructing-a-variant). [Inspecting](#inspecting-a-union)
it, [switch ownership](#switch-ownership), copy, move, drop, equality,
formatting, and the [representation](#representation) are a named union's, so
`(node: ^Node | end:)` is one address.

It carries no attributes. It therefore has [no zero
value](#types-with-no-zero-value), is not a [fallible
expression](#typed-fallibility), so `or_else` and `or_return` reject it, and
does not [require its results](#require_results). A union that needs one of
those is declared, and `distinct` does not make an anonymous one nominal. A
parameter's alternative may bind a `$` name, as described in
[Specialization](#specialization). As for an anonymous record, methods on one
are [extensions](#methods-and-implementation-blocks).

##### Widening by label

An anonymous union value converts implicitly to an anonymous union type that
has, for each of its alternatives, an alternative with the same label and the
same payload type, or the same payloadless label. The destination may have more
alternatives, in any order. The value keeps its active alternative and that
alternative's payload, under the destination's tag for the label:

```loke
Config_Error :: (io: io.Error | parse: Parse_Error);

start :: proc() -> Result(App, (io: io.Error | parse: Parse_Error | net: Net_Error)) {
	config := read_config("app.cfg") or_return;          // Config_Error widens
	socket := net.connect(config.host) or_return .net;
	return App{config, socket};
}
```

Widening applies wherever an implicit conversion does: a declaration, an
assignment, an argument, a return, an element, a comparison, and the failure
payload of a bare [`or_return`](#or_return-operator), which requires only that
the payload be assignable to the enclosing result's. It is a value conversion,
as dropping a record's labels is, so it does not reach through a container, an
`Option`, or a procedure type: `[dynamic]Config_Error` is not a `[dynamic]` of
the wider union. A place operand is copied at its own type, which must be
copyable, and the copy is widened, so the place keeps its value. The copy is
otherwise the destination's ordinary copy: it allocates through the
destination's [`via`](#assignment-statements) policy, and a local's [last
use](#last-use-transfer) transfers instead. A temporary or a `move` operand
transfers. An explicit [conversion](#type-conversion) `B(a)` widens the same
way. A payload that borrows keeps its borrow. A constant and [compile-time
procedure evaluation](#compile-time-procedure-evaluation) widen alike.

The representation is not shared: the tag is remapped and the payload moved into
the destination's storage, so no layout or tag number is promised between the
two types. Payload field provenance follows labels through that remapping,
including allocator-region dependencies. An overload taking the source type
exactly is preferred to one that needs the widening.

The conversion is decided by the written labels and payload types alone. A
payload type that only converts to the destination's does not widen, and neither
does an alternative the destination lacks; the diagnostic names that
alternative. A [named union](#unions) neither widens nor is widened. The reverse
direction is a [`switch`](#inspecting-a-union).

A caller keeps a callee's error set as one layer with a wrapping label,
`(config: Config_Error | net: Net_Error)` with `or_return .config`, and keeps
equal payload types apart with distinct labels,
`(read: io.Error | log_write: io.Error)`.

### Enumerations

An enumeration is a closed sum type whose variants carry no payload. `enum`
offers compact syntax and control over its integer representation. An `enum` type
is written only as the value of a constant declaration, so every enumeration has a
name and is a new **nominal** type. Every value names exactly one declared variant.
Variants have declaration order:

```loke
Direction :: enum { North, East, South, West }
```

The members count up from 0, so `int(Direction.East)` is 1.

Enum fields can be assigned an explicit value:

```loke
Http_Status :: enum {
	Ok = 200,
	Created,          // 201
	Not_Found = 404,  // holes are valid
	Teapot = 418,
}
```

If an enumeration requires a specific size, a backing integer type can be
specified. By default, `int` is used as the backing type for an enumeration.
Variant representations must be distinct and fit the backing type, including
automatically incremented values. An enum with no variants is uninhabited.

```loke
Suit :: enum u8 { Clubs, Diamonds, Hearts, Spades } // Suit is 8 bits
```

A member written `_` reserves a representation and declares no variant. It
takes a number as a variant would, written or counted, and no variant may
repeat it; it must fit the backing type. Nothing names it: `values()`,
`from_int`, a `switch`, and reflection see only the variants, and an enum whose
0 is reserved has no zero value. It retires a number a wire format once used:

```loke
Opcode :: enum u8 {
	Read,    // 0
	_,       // 1 was `Lock`, and stays unused
	Write,   // 2
}

assert(Opcode.from_int(1) == .none);
```

Enum members are named constants, not numbers with a name: they may have holes,
so `Http_Status.Ok + Http_Status.Created` need not be a member of `Http_Status`,
and arithmetic and bitwise operators are not defined on them. Enums are
[comparable and ordered](#comparison-operators). Convert to the backing integer
type when a numeric value is wanted, and use the library `Bit_Set(Enum)` for
flag sets.

#### Integer conversion

`Enum.from_int(value) -> Option(Enum)` validates membership. It takes one plain
argument of any integer type, including a `distinct` integer; an untyped integer
constant takes the backing type and must fit it. An argument whose value is a
declared representation produces `.some(variant)`, and every other value
produces `.none`, including one the backing type cannot hold. The argument is
evaluated once, and validation works identically at compile time and runtime. It
neither panics nor silently narrows its input.

```loke
Http_Status :: enum { Ok = 200, Not_Found = 404, Teapot = 418 }

code := 404;
status := Http_Status.from_int(code) or_else Http_Status.Ok;
assert(int(status) == 404);
assert(Http_Status.from_int(500) == .none);
```

Direct numeric-to-enum conversions such as `Http_Status(code)` and numeric
literals assigned to enums are errors, even when the number names a variant. Use
`.Not_Found`, `Http_Status.Not_Found`, or the validating constructor. Conversion
from an enum to its backing integer remains an ordinary explicit conversion.

Foreign APIs and wire formats retain unknown numbers as integers or `distinct`
integer wrappers until validation. A foreign binding that uses an enum directly
promises that incoming values name declared variants; the ABI does not perform
validation. Unsafe code likewise must preserve membership when constructing an
enum representation; a value that names no member is an [invalid
representation](#invalid-representations), and undefined behavior from the point
it arrives. See [exhaustive switch](#exhaustive-switch).

Compiler-provided enums such as `LOKE_ARCH` spell their members in
`Capitalized_Snake_Case`, and the core library follows suit.

#### Implicit selector expression

An implicit selector omits the enumeration type when context supplies that type.
It has this form:

```text
.member_name
```

```loke
Suit :: enum { Clubs, Diamonds, Hearts, Spades }
suit: Suit;
suit = Suit.Hearts;
suit = .Hearts;

switch (suit) {
case .Clubs, .Spades:    fmt.println("black");
case .Diamonds, .Hearts: fmt.println("red");
}
```

A call argument takes its type from the parameter it fills. A generic
procedure's parameter supplies it as an ordinary one does when the
parameter's written type names none of the procedure's `$` parameters:
`pick :: proc(order: Order, a, b: $T)` takes `pick(.First, x, y)`. A
parameter written `Option(T)` has no type until `T` is inferred, so an
implicit selector filling it is typed after the other arguments have inferred
`T` ([Arguments typed after inference](#arguments-typed-after-inference)).
The tested value of an [`in`](#operator-declarations) takes its type from the
container, and an operand of a [comparison](#comparison-operators) from the other
operand.

#### Iterating an enumeration

Every enum type has a compiler-provided `values()`, a constant fixed array of
its declared members in declaration order. This supports tasks such as printing
every member or populating a library-defined `Enum_Array(Enum, T)`.

`values()` is the only way to iterate an enumeration. A *type* is never accepted
in a `foreach` header: `foreach (x in Direction)`, `foreach (x in int)`, and
`foreach (x in Some_Struct)` are all errors, so iteration always runs over a
value through the ordinary [iteration protocol](#iteration-protocol), and every
[adapter](#iteration-adapters) applies to an enum as it does to any other array.

```loke
Direction :: enum { North, East, South, West }

foreach (direction, index in Direction.values().indexed()) {
	fmt.println(index, direction);
	// 0 North
	// 1 East
	// 2 South
	// 3 West
}
```

`values()` returns a compile-time constant array of type `[N]Direction`. It may
be used by static `foreach`, passed as a `$` argument, measured, or indexed.

## Procedure and meta types

### Procedure type

A procedure type is a code pointer. It always names a procedure, so it has no
zero value; a procedure value that may be absent is an `Option` of it.

```loke
proc(x: int) -> bool
proc(c: proc(x: int) -> bool) -> (count: i32, ratio: f32);
```

A variable can have a procedure type:

```loke
Callback :: proc() -> int;
a: Callback = proc() -> int { return 0; };
fmt.println(a()); // 0
a = proc() -> int { return 100; };
fmt.println(a()); // 100
```

#### Calling conventions

Loke has three calling conventions:

- `loke`: the default convention for a Loke procedure; see [Parameter semantics
  and ABI lowering](#parameter-semantics-and-abi-lowering). A signature has it
  by writing no convention; it has no string of its own, so `proc "loke"` and
  `proc ""` are errors.
- `c`, written `proc "c"`: the target C ABI's default calling convention.
- `stdcall`, written `proc "stdcall"`: the Microsoft stdcall convention on
  targets that support it. Windows x64 does, where it is the same convention as
  `c`; on a target that does not, such as Linux x86-64, it is an error.

The default calling convention is `loke`, unless a declaration is within a
foreign block, where it is `c`.

A procedure type with a different calling convention can be declared like the
following:

```loke
proc "c" (n: i32, data: rawptr)
```

Procedure types are compatible only when the following match:

- calling convention;
- parameter and result types;
- parameter modes and variadic shape;
- type-level parameter effects, including `@(allocator_reset)`,
  [`@(escape=<level>)`](#escapelevel), [`@(cross_thread)`](#cross_thread), and
  [`@(concurrent_regions)`](#concurrent_regions);
- any inferred [result contract](#procedure-result-contracts) required by the
  destination.

A reset-capable procedure cannot be stored in a procedure value whose type hides
that effect. The escape level likewise determines what an indirect call may keep
of each argument.

Visibility and deprecation are declaration-only attributes and do not
participate in type compatibility. Omitted-argument defaults are also
declaration metadata; every call through a procedure value supplies the full
parameter list.

An inferred procedure type retains its declaration's result-provenance contract.
`callback := choose` and `Callback :: type_of(choose)` preserve it. Converting
to a plain written signature erases the refinement and uses the conservative
rule under [Procedure result contracts](#procedure-result-contracts).

### `type` and `typeid`

`type` is a compile-time-only type whose values are Loke types. It is used for
generic type parameters, compile-time reflection, and procedures that compute a
type:

```loke
Index_Type :: proc($Count: uint) -> type {
	when (Count <= 256) {
		return u8;
	} else when (Count <= 65536) {
		return u16;
	} else {
		return u32;
	}
}

Index :: Index_Type(1000);
```

A `type` value exists only during compilation and has no zero value. It may be a
constant, `$` parameter, or the result of a compile-time-only procedure. It
cannot be stored in a runtime variable, record, container, foreign declaration,
or procedure value. A procedure whose signature contains `type` or a
compile-time reflection descriptor is compile-time-only and cannot be exported.
Every call to one is evaluated where it is written, so its arguments must be
compile-time known, and it can be called but not held as a procedure value. A
call that computes a type names that type wherever a type may be written:
`small: Index_Type(10)` is a `u8`.

Any other constant expression of type `type` names its type wherever an
expression may be written: as the callee of a conversion, the operand of a
member selection, a built-in's type operand, and a generic argument. A
[conditional](#conditional-expression) between types names the one it selects,
and a field descriptor's [`type`](#compile-time-reflection) names the field's:

```loke
count := (i32 if WIDE else i64)(7);              // converts to the selected type
first := (Small if COMPACT else Large).make();   // the selected type's `make`
Buffer :: Holder(u8 if COMPACT else u32);
width := size_of(fields_of(Pair)[0].type);
```

Where the grammar takes only a type, as a declaration's type and a literal's
type do, bind the expression to a name first: `Picked :: i32 if WIDE else i64;`.

Two `type` values support `==` and `!=` during compilation; equality means the
same Loke type identity after aliases are resolved. A [`switch`](#switch-statement)
over a `type` value compares the same way, and its cases may name types:
`case i32, Pair:`. `type` values have no ordering and cannot be elements or keys
of runtime or materialized containers.

`typeid` is an ordinary runtime scalar holding the unique identifier of one
concrete runtime type. It is not usable as a type and does not make a generic
procedure, keeping runtime reflection from becoming a second spelling of
specialization.

`typeid` is used by runtime reflection:

```loke
u := u8(123);
id := typeid_of(type_of(u));
info := type_info_of(id);   // a read-only `^runtime.Type_Info`
```

`typeid_of(T)` maps a compile-time `type` to a runtime `typeid` constant.
`type_info_of(id)` returns runtime metadata; it cannot recover a compile-time
`type`. It is total: the zero `typeid`, written `{}`, and an id no type has both
answer the entry whose kind is `Invalid` and whose other fields are zero.

A `typeid_of(T)` constant names its type, but has no number while the program
is compiled: types are numbered only once the whole program's types are known.
Comparing two such constants, or one with the zero `typeid`, is a constant
expression, true exactly when both name the same type, and the zero `typeid`
names none. Comparing one with a `typeid` built from a bit pattern by
[`unsafe.transmute`](#unsafetransmute), and bit casting one to another type,
have no compile-time meaning: where a constant is required, as in a constant
declaration or a `when` condition, they are compile-time errors, and elsewhere
they are evaluated when the program runs, where the id has its number.

For a union value, `type_of(value)` is the union's static type. Its active
variant is a tag, not a separate runtime type; inspect it with a
[`switch`](#inspecting-a-union).

The metadata layouts are public and belong to `base:runtime`, which a program
must import to name them:

```loke
Type_Kind :: enum u8 {
	Invalid, Void, Bool, Signed_Int, Unsigned_Int, Float, Rune,
	Raw_Pointer, Pointer, C_Pointer, Array, Slice, Dynamic_Array, Map,
	Struct, Enum, Union, Proc, String, String_View, CString_View,
	Typeid, Dyn, Distinct, Simd, Allocator, Allocator_Error, Box,
}

Type_Info :: struct {
	id:      typeid,
	kind:    Type_Kind,
	name:    string_view,
	size:    int,
	align:   int,
	element: typeid,
	key:     typeid,
	count:   int,
}
```

`type_info_of` returns a read-only `^runtime.Type_Info` into shared static
storage. An entry describes a type's shape, not its members: it lists no
fields, enum values, union variants, parameters, or result. Those are read
where the type is known, by [compile-time reflection](#compile-time-reflection).

`element` is the type a pointer, C pointer, or `Box` points at; the element
type of an array, slice, dynamic array, or `Simd`; a map's value type; and an
enum's backing type. `key` is a map's key type. `count` is an array's length
and a `Simd`'s lane count. A `Distinct` entry fills only `id`, `kind`, `name`,
`size`, and `align`, and its `element` is the type it is declared over, whose
own entry describes the shape. Every type an entry names has an entry of its
own. Unused fields are zero. These layouts are part of the runtime ABI, and the
compiler rejects a `base:runtime` whose declarations differ from them.

### Compile-time reflection

`base:meta` exports three immutable compile-time reflection descriptors:
`meta.Field`, `meta.Enum_Value`, and `meta.Variant`.

`fields_of(T)`, `enum_values_of(T)`, and `variants_of(T)` return compile-time
fixed arrays of the corresponding descriptor type, for a struct, an enum, and a
union, named or anonymous; `variants_of` also takes an enum, whose members are
its payloadless alternatives. Descriptors are opaque and cannot be forged. A
descriptor describes only the type it was reflected from: `get` and `pointer`
reject any other subject, even one with the same field, and descriptors from two
types never compare equal. A `meta.Field` has `name`, `type`, and `index`: the
name is a constant `string_view`, `type` is a compile-time `type` value, and
`index` is the field's physical declaration index. A `meta.Enum_Value` has
`name`, `value`, and `index`: `value` has the enum's backing integer type, so
every member's value is exact, and `index` is the member's declaration index. A
`meta.Variant` has `name`, `type`, and `index`: the name is the variant's label,
`type` is its payload type, or `Unit` for a payloadless variant, and `index` is
its declaration index, which is not how the union [stores](#representation) the
variant. An enum member's `meta.Variant` has `type` `Unit` and the member's
declaration index; its value is read with `enum_values_of`. An
[expanded switch case](#per-variant-switch-cases) binds one.

All three preserve source declaration order, after conditional `when` selection.
Reflection observes only declarations visible from its lookup package. Thus
`fields_of(T)` contains every selected field when the lookup package declares
`T`, but only public fields when reflecting from another package. Enum members
and union variants have no visibility of their own, so every one is listed. In a
generic body the reflection lookup package is the generic declaration's
definition package, so an instantiation has the same reflected shape in every
caller.

A `meta.Field` bound by static expansion provides compiler-defined operations
whose result follows that particular field's type:

```loke
visit_fields :: proc(value: ^$T, visitor: inout $Visitor) {
	foreach ($field in fields_of(T)) {
		visitor.visit(field.pointer(value));
	}
}
```

`field.get(value)` accepts a pointer of either capability and names the selected
field in place, exactly as `field.pointer(value)^` does, except that it is
always read-only. It has type `field.type` after expansion. Binding or returning
it copies the field, and a move-only field cannot be copied out.
`field.pointer(value)` preserves capability: `^mut T` yields `^mut field.type`,
while `^T` yields `^field.type`. Normal visibility,
[synchronized-field](#synchronized), packed-field, borrow, copy, and mutation
rules still apply where the operation is written, wherever the descriptor was
made; `pointer` is rejected for a packed field.

A `meta.Variant` bound by static expansion, or by an [expanded switch
case](#per-variant-switch-cases), provides one compiler-defined operation.
`variant.make(payload)` builds the variant it describes, in the union it was
reflected from. It is the [construction](#constructing-a-variant)
`.name(payload)` with that union as its type, so the payload is taken as an
initialization takes it. The argument has type `variant.type`: a payloadless
variant takes a `Unit`, evaluated as any argument is, and builds the variant
with no payload. One body therefore builds every variant, and generic code
maps one union onto another by label:

```loke
// Each alternative of `From` under its own label in `To`.
relabel :: proc(value: $From, $To: type) -> To where is_union(From) && is_union(To) {
	switch (value) {
	case $variant(payload):
		foreach ($target in variants_of(To)) {
			when (target.name == variant.name) {
				return target.make(payload);
			}
		}
	}
	panic("no alternative with that label");
}
```

A payload that cannot initialize the target's, as an `int` cannot a `string`,
is a compile error in that variant's copy, while one that can, as an anonymous
union [widens](#widening-by-label), is converted as in any construction. A
label `To` lacks selects no `when` branch and reaches the `panic`. An enum
member's descriptor has no `make`: the member is `E.from_int` of its
`enum_values_of` value.

Reflection values may be inspected, compared for identity, passed to `$`
parameters, and iterated by static `foreach`. They cannot be materialized into
runtime storage: a reflection value is always a constant, so `fields_of(T)[i]`
needs a constant `i`, and a descriptor cannot be viewed through a `dyn` or bind a
runtime parameter, including one whose `$T` would infer a descriptor or `type`.
Runtime code has only the `runtime.Type_Info` reached through `type_info_of`,
which describes [shape and not members](#type-and-typeid); code that needs a
member table when the program runs builds its own from these descriptors in a
static `foreach`.

# 3. Methods, Operators & Interfaces

*Grammar: [Interfaces](grammar.md#interfaces),
[Declarations](grammar.md#declarations).*

## Methods and abstractions

### General rules

User-defined types can be as convenient as built-in ones: a vector supports
arithmetic, a matrix indexing, a range iteration, a resource-owning type
automatic cleanup.

User-defined syntax does not change parsing. Operators keep their built-in
precedence, associativity, and evaluation order; an overload supplies behavior
for an existing operation and cannot invent new syntax.

### Methods and implementation blocks

An `impl` block associates procedures and constants with a type. A first
parameter named `self` is the receiver, its type written explicitly or inferred
from the `impl` type.

```loke
Vector2 :: struct {
	x, y: f32,
}

impl Vector2 {
	zero :: Vector2{0, 0};

	length_squared :: proc(self) -> f32 {
		return self.x*self.x + self.y*self.y;
	}

	scale :: proc(self: inout, factor: f32) {
		self.x *= factor;
		self.y *= factor;
	}
}

v := Vector2{3, 4};
length2 := v.length_squared();
v.scale(2);
origin := Vector2.zero;
```

Method-call syntax is uniform procedure-call syntax:

```loke
v.length_squared();
// equivalent to
Vector2.length_squared(v);
```

The four [receiver forms](#receiver-forms) are `self`, `self: ^`, `self: inout`,
and `self: move`. Members without `self` are accessed through the type name.

The same block form adds methods or operators to a type from another package:

```loke
impl vendor.Vector2 {
	to_string :: proc(self, allocator: mem.Allocator = mem.default_allocator()) -> string {
		return fmt.concat(allocator, "(", self.x, ", ", self.y, ")");
	}
}
```

An `impl` in the subject type's package defines **inherent** members. An `impl`
elsewhere defines an **extension** visible only in its own package. Built-in,
foreign, and anonymous types can only be extended.

An extension on an [anonymous record](#anonymous-records) or
[anonymous union](#anonymous-unions) applies to every spelling of that shape in
the declaring package, whether the `impl` names the shape or an alias. It cannot
add a [hook](#hooks) or change the shape's
[comparison behavior](#operator-lookup-and-overload-resolution).

A procedure returning an owning `string` selects its allocator through an
ordinary parameter; see [Allocators](#allocators).

An extension participates in lookup only inside the package that declares it,
and follows ordinary declaration visibility (package-private by default,
`@(public)`/`@(private)` to opt in or out).

Inside that package, `v.to_string()` and `vendor.Vector2.to_string(v)` both name
the extension. A public extension is also exported under its declaring package:
if the `impl` above is in package `geometry`, importers may call
`geometry.to_string(v)`. Importing `geometry` does not add the extension to
receiver or operator lookup. An importer that wants method syntax declares a
local forwarding extension. A generic extension exports only its public
procedures, each name a group of every instance's procedure; a constant has no
such name, since each instance gives it its own value.

Generic declarations use **definition-site lookup**: substituting concrete
arguments may reveal inherent operations of those types but does not add the
caller's extensions to the candidate set. So a generic instantiation means the
same in every caller, and a caller-local extension cannot make a requirement
appear satisfied.

Field lookup takes priority over method-call sugar. Otherwise methods use normal
overload resolution and can be collected into procedure groups.

A procedure body may declare types and procedures, and may write an `impl` whose
subject is a type declared in that same body. This is what keeps a one-off
callable record beside the call that takes it:

```loke
sort_pending :: proc(values: []mut int, limit: int) {
	By_Threshold :: struct { limit: int }
	impl By_Threshold {
		call :: proc(self, left, right: int) -> bool {
			return (left < self.limit) && !(right < self.limit);
		}
	}
	slice.sort_by(values, By_Threshold{limit});
}
```

A body-local type is nominal like any other: two bodies declaring the same name
declare two types, and each carries its own members. The record's fields are the
capture, written by hand. A [capture literal](#capture-literals) declares the
same record and `call` from a clause, and the hand-written form remains for a
receiver other than a plain `self`.

The subject must be declared in the same body. An `impl` on any other type would
be a caller-local extension, which definition-site lookup exists to rule out. A
body-local block names one concrete type, so a generic `impl` belongs at file
scope.

A body-local block's members are visible from its statement on; its hooks are the
exception, under [Lifecycle hooks and resource
types](#lifecycle-hooks-and-resource-types). A block is an error if it declares a
member with the name of one that a use before it made the compiler generate for its
type, as `format` for printing a value or `hash` for a map key. So is one that declares
an `==` after a statement that compared values of the type, or an `==` or `hash` after
one that made it a map key or hashed it, on their own or inside another type. Write the
block before that use.

```loke
main :: proc() {
	R :: struct { x: int }
	r := R{1};
	fmt.println(r);
	impl R {
		format :: proc(self, writer: fmt.Writer, options: fmt.Options) {} // error: `println` generated it
	}
}
```

#### Receiver forms

There are four receiver modes:

| Receiver | Meaning |
| --- | --- |
| `self` | Immutable value, as any [`value: T` parameter](#parameter-semantics-and-abi-lowering) |
| `self: ^` | Read-only pointer to the caller's value |
| `self: inout` | Exclusive mutable borrow of the caller's variable |
| `self: move` | Consumes the receiver |

Each form may also spell the type, as in `self: Type`, `self: ^Type`, or
`self: inout Type`; left out, it is the `impl` type, and when written it must be
the `impl` type for the parameter to be a receiver. In `proc(self, x, y: int)` the
type written is that of `x` and `y`, and so are any
[attributes](#procedure-parameter-attributes) before the group; a receiver that takes
its own is written with its form or its type, as in `@(escape=none) self: Type`.

A plain `self` is a value: nothing borrowed from it outlives the call. A method
that hands out a view of its receiver says so with `self: ^`. In the body `self`
is then a `^Type`, reading fields through it as any pointer does, and `self^` is
the value. Method syntax takes the address implicitly, so `value.view()` needs
no `&`; `Type.view(&value)` writes it out. Where the receiver is a constant or a
temporary, it is materialized as for `&`.

```loke
Buffer :: struct { data: [64]u8, used: int }

impl Buffer {
	view :: proc(self: ^) -> []u8 { return self.data[:self.used]; }
	copy_view :: proc(self) -> []u8 { return self.data[:self.used]; } // ERROR: `self` ends with the call
}

buffer := Buffer{used = 3};
bytes := buffer.view();   // borrows `buffer`; the same call as `Buffer.view(&buffer)`
```

The `self: ^` and `self: inout` receivers designate the caller's storage rather
than a copy. A borrow they return derives from the caller's root under
[Temporaries and procedure boundaries](#temporaries-and-procedure-boundaries). A
`self: ^` receiver cannot write through `self`. A temporary receiver lives
through the complete expression, and a borrow from it cannot escape that
expression.

As a procedure value, a `self: ^` method has type `proc(self: ^Type) -> Result`,
the type of a free procedure with that signature, so `method := Type.method`
stores an unbound method and a callback type spells its receiver as a pointer.
A call through the value passes the address, as `method(&value)`: only a call
that names the method takes it implicitly. `inout` and `move` receivers retain
those parameter modes.

An interface slot written `self: ^` is also met by a method taking a plain
`self`, which lends less; the protocol's `iter` is such a slot, so an iterator
whose `iter` returns a copy of itself takes a plain `self`.

Immutable and `inout` receivers use `value.method()`; the `inout` borrow is
implicit and ends with the call.

A consuming receiver takes its receiver the way a [`move`
parameter](#temporaries-and-procedure-boundaries) takes an argument. A place is
written `move(value).method()`, which leaves the source dead. A temporary
already owns its value and needs no marker, as in
`parse(text).map_error(to_app)`. An owned receiver, a temporary or
`move(value)`, prefers a consuming overload over a borrowing one, by
[tie-breaker 1](#operator-lookup-and-overload-resolution). A borrowing method
takes `move(value)` as it takes any temporary, and leaves the source dead; a
`self: inout` receiver takes neither.

A consuming method cannot be called on file-scope, `static`, or `thread_local`
storage, since it would leave that storage dead; use `exchange` to install a
replacement first. Nor can it consume a field or element, for the same reason
`move` cannot.

```loke
counter.bump();          // `self: inout`, marker implicit
total := move(counter).consume();  // `self: move`, transfer written
```

`self: inout` is the mutable receiver, by [the rule for mutable
parameters](#capabilities-and-the-one-rule). A `self: ^mut Type` parameter is
therefore not a receiver but an ordinary pointer parameter with no method-call
sugar, called as `Type.method(pointer)`.

#### Calling a value

A value with a `call` method can be called as `x(args)`. This uses ordinary
method lookup, overload resolution, and receiver modes, including lookup through
pointers and boxes. An unfixed constant takes its default type.

Unlike `x.call(args)`, where [field lookup](#methods-and-implementation-blocks)
takes priority, `x(args)` always selects a method. A procedure-valued field
named `call` does not make a record callable.

```loke
By_Tag :: struct { descending: bool }

impl By_Tag {
	call :: proc(self, left, right: Card) -> bool {
		if (self.descending) { return right.tag < left.tag; }
		return left.tag < right.tag;
	}
}

by_tag := By_Tag{descending = true};
before := by_tag(a, b);   // by_tag.call(a, b)
```

A procedure value is called with the same syntax: it is a callable with no state
of its own. Generic code accepts either through the catalogue's
[`Callable`](standard-library.md#standard-interface-catalogue), and a non-generic
API through a [`dyn proc` view](#borrowed-callable-views), and calls them all alike.

`Callable(C, Signature)` takes a procedure type as `Signature`. It holds by a
built-in rule, since a parameter list is not a requirement an interface body can
spell. A procedure type holds when it converts to `Signature`. Any other type
holds when it has a `call` method that takes a plain `self`, matches
`Signature`'s parameter types, modes, reset effects, and result exactly and its
Loke calling convention, and retains its arguments no further than `Signature`'s
[escape levels](#escapelevel) allow. A field named `call` does not count.

`C.Result` is what a callable returns: a procedure type's result, or the result
of the type's `call` method, unless the type declares its own `Result`. A type
whose `call` methods return different types, or nothing, has none. A bare bound
`Callable(C, ...)`, written directly or composed by another interface, lets the
body call a value of type `C`, reaching its `call` method even where the declaring
package could not otherwise see it. `dyn Callable(Signature)` is the
[borrowed callable view](#borrowed-callable-views) `dyn proc(...)`:

```loke
apply_twice :: proc(value: int, f: $C) -> int
	where Callable(C, proc(n: int) -> int) {
	return f(f(value));
}

map_error :: proc(self: move, f: $C) -> Result(T, C.Result)
	where Callable(C, proc(error: move E) -> C.Result) { ... }
```

#### Generic types

An `impl` block may name a generic type by writing its shape, binding parameters
with `$` as a [specialized](#specialization) procedure parameter does. The bound
names are in scope throughout the block:

```loke
Table :: struct($Key, $Value: type) {
	count:     int,
	allocator: mem.Allocator,
	slots:     []mut Table_Slot(Key, Value),
}

impl Table($Key, $Value) {
	len :: proc(self) -> int {
		return self.count;
	}

	find :: proc(self, key: Key) -> Option(Value) {
		...
	}

	insert :: proc(self: inout, key: Key, value: Value) {
		...
	}
}

table: Table(string, int) = {};
table.insert("a", 1);
switch (table.find("a")) {
case .some(value): assert(value == 1);
case .none:
}
```

Where the block's type is written out (a receiver that spells its type, and
every non-receiver mention) the bound names are used without `$`, which marks a
binding site, not a use.

A block may target one specialization, `impl Table(string, int) { ... }`; when
both are visible the more specialized wins by tie-breaker 5 of [overload
resolution](#operator-lookup-and-overload-resolution). So a package that cannot see
a private specialized member finds the public general one. That does not hold for an
operator, a hook, or a protocol member such as `hash` or `iter`, which a type has once,
whoever asks.

Where neither block is more specialized, as `impl Pair($A, int)` and
`impl Pair(int, $B)` on a `Pair(int, int)`, their methods and operators of one name
are overloads, and a use both serve equally is ambiguous. No use chooses a constant,
a `hook(copy)` or `hook(drop)`, an `==`, or a `hash`, nor between two members of
different roles, such as an operator and a plain method, so two of those are an error
for that instance.

Neither the order of a block's members nor which instance a program names first decides
which blocks apply or which bounds hold. A specialized member written for an instance
after a bound has already called the general one in its place is an error.

A subject written through a [parametric alias](#parametric-aliases) is its
expansion, and matching one names no type of its own. Constraints use a `where`
clause on the procedure, not the block. This is what lets a generic container
satisfy an [interface](#interfaces-as-reusable-constraints), whose requirements
use method syntax.

### Operator declarations

An operator implementation is an ordinary named procedure marked
`operator(symbol)`. The name allows direct calls, function values, and explicit
disambiguation.

```loke
impl Vector2 {
	add :: operator(+) proc(left, right: Vector2) -> Vector2 {
		return {left.x + right.x, left.y + right.y};
	}

	negate :: operator(-) proc(value: Vector2) -> Vector2 {
		return {-value.x, -value.y};
	}

	equal :: operator(==) proc(left, right: Vector2) -> bool {
		return left.x == right.x && left.y == right.y;
	}
}

a := Vector2{1, 2};
b := Vector2{3, 4};
c := a + b;
d := -c;

// The named form is always available.
e := Vector2.add(a, b);
```

Operands and the return type may have different types:

```loke
impl Matrix4 {
	transform_point :: operator(*) proc(matrix: Matrix4, point: Vector3) -> Vector3 {
		...
	}
}
```

Operator declarations may be grouped and overloaded:

```loke
add :: operator(+) proc{
	add_vector2,
	add_vector3,
	add_matrix,
}
```

The following may be overloaded:

| Category | Operators |
| --- | --- |
| Unary | `+`, `-`, `!`, `~` |
| Arithmetic | `+`, `-`, `*`, `/`, `%`, `+%`, `-%`, `*%` |
| Bitwise and shifts | `\|`, `~`, `&`, `&~`, `<<`, `>>` |
| Comparison | `==`, `!=`, `<`, `<=`, `>`, `>=` |
| Membership | `in` |
| Compound assignment | `+=`, `-=`, `*=`, `+%=`, `-%=`, `*%=`, `/=`, `%=`, `\|=`, `~=`, `&=`, `&~=`, `<<=`, `>>=` |
| Structural syntax | `[]`, `[]=`, `[:]` |

A parameter of an operator is an operand, a value at run time, so none is a `$`
parameter; its type may still name one, as `proc(left, right: Vector($T))` does.

An `operator(in)` takes the tested value first and the container second, the
order in which `x in c` writes them:

```loke
impl Bag {
	holds :: operator(in) proc(item: int, bag: Bag) -> bool {
		return bag.contains(item);
	}
}
```

A tested value that takes its type from context, as `.North` in
`.North in walls` or `{1, 2}` in `{1, 2} in board`, has none of its own. It
takes the operator's first parameter's type, as an argument
[typed after inference](#arguments-typed-after-inference) does: the container
alone selects the operator, and the value is then checked against it. An `in`
on a map or a range types it from the key or the endpoints.

A comparison operator and `operator(in)` produce `bool` itself, not a type
distinct from it. A generic member of an operator group is checked against
the group's operator where an operator use selects its instance; a call by its
own name uses it as an ordinary procedure.

A comparison with no overload of its own that applies falls back to `==` or
`<`:

| Written | Falls back to |
| --- | --- |
| `left != right` | `!(left == right)` |
| `left > right` | `right < left` |
| `left <= right` | `!(right < left)` |
| `left >= right` | `!(left < right)` |

So a type that declares `==` and `<` has all six comparisons, and they agree
with one another and with the `<` a [sort](#dynamic-array-container-operations)
uses. The operands are evaluated once, left before right as written, whichever
way the call takes them. The `==` or `<` is chosen by ordinary overload
resolution over the operands in the order the table gives, so `2 > version`
uses a `<` taking a `Version` and an `int`. `==` and `<` themselves never fall
back.

A `<` whose order is partial, where `!(right < left)` does not mean
`left <= right`, declares `<=` and `>=` beside it. A
[`delegate`](#delegating-operators) that reaches the built-in `<` is that
operation and stands in for nothing: the distinct type's other orderings are
the built-in ones it [inherits](#distinct-types), which a NaN fails.

A compound assignment falls back to the binary operator plus assignment; a
direct compound overload can avoid a temporary or allocation:

```loke
impl Big_Int {
	add_assign :: operator(+=) proc(left: inout Big_Int, right: Big_Int) {
		left.add_in_place(right);
	}
}
```

Assignment (`=`), declaration (`:=`), member access (`.`), address-of,
dereference, `move`, and `drop` are not overloadable; they are tied to storage
and lifetime rules, and user value behavior comes from the lifecycle hooks
below. `&&`, `||`, `or_else`, and the conditional expression control operand
evaluation and are not overloadable. A call is not an operator either: a value
is made callable by an ordinary `call` method, as [Calling a
value](#calling-a-value) describes.

### Operator lookup and overload resolution

Operator lookup considers built-in operations, inherent implementations, and
extension implementations in the current package. Operators may be defined for
any operand types, including built-in types and types from other packages;
imported extension packages stay reachable through their qualified names but do
not alter operator lookup. Lexical scope is considered before type ranking, so a
local operator set can shadow an outer one.

**Built-in operations cannot be shadowed.** When every operand is a built-in
type and the language defines that operator on those operands, the built-in
operation always wins: `a + b` on two `int`s is integer addition everywhere.
Where no built-in operation exists (`string + []u8`), there is nothing to shadow
and an ordinary overload is found normally. An index or an element tested by `in`
is such an operand: `a[Dir.north]` on a `[2]int`, or `1.5 in 0 ..< 3`, is
undefined by the language, so a visible overload that takes it is called.

An [anonymous record](#anonymous-records) or [anonymous
union](#anonymous-unions) is a built-in type for this rule, since no package
declares it: an extension `==` or `<` does not change how the shape compares, at
the top level or as a part. An operator the language does not define on it, such
as `+` on a record, or `<` on a record with an unordered field, is found as an
ordinary overload.

A `distinct` type is not a built-in type for this rule, even when its underlying
type is: `Meters :: distinct f64` is a user type with ordinary operator
overloads. (Its conversion to and from `f64` is still a built-in conversion, so
it takes precedence under [Resolving `T(...)`](#resolving-t).)

```loke
Meters :: distinct f64;

impl Meters {
	add :: operator(+) proc(left, right: Meters) -> Meters { ... }
}
```

Candidates are ranked with the same algorithm as named-procedure overloads.
Candidate formation first rejects an arity mismatch, an incompatible parameter
mode, or an unsatisfied constraint. An unfixed constant that the parameter's type
cannot represent rejects it too, and so does either operand of `300 if wide else 1`.
A name that nothing declares, written in a candidate's signature, is an error
there, generic or not, and rejects nothing. Each remaining candidate gets one conversion
rank per argument:

0. Exact type and parameter-mode match.
1. Borrow, dereference, or mutable-to-read-only adjustment that creates no
   value.
2. Contextual conversion of a compatible unfixed constant preserving its kind
   (integer to integer, floating to floating, boolean to `bool`, rune to rune,
   string to string).
3. Any other built-in implicit conversion, including unfixed integer constant to
   floating type.

An argument a [`..^T` pack](#variadic-parameters) lends ranks as a borrow when
it has type `T`, an unfixed constant as its conversion to `T`, and a spread as
the same spread into a `..T` pack would.

Only built-in conversions rank. A user `hook(convert)` never enters ranking at
all, because it applies only where it is written, so no candidate is reachable
through one. The default type of an unfixed constant does not participate in
ranking either: `foo(7)` picks an integer over a floating overload, but `i8` vs
`int` overloads (or `f32` vs `f64` for `7.0`) remain ambiguous.

The ranks form a vector; they are not summed and argument order does not break
ties. A is better than B when A is no worse for every argument and strictly
better for at least one. Crossed vectors like `(0, 3)` and `(3, 0)` are
intentionally ambiguous.

When conversion vectors are identical, tie-breakers apply in order:

1. **Ownership.** A temporary or `move(expr)` prefers a `move` parameter; the
   candidate consuming more owned arguments wins. Owned arguments can still use
   ordinary parameters if no consuming candidate is viable. Borrowed places
   cannot use `move` parameters. This preference applies only to tied conversion
   vectors and precedes structural tie-breakers. An argument that waits for
   inference is not counted.
2. A fixed-arity candidate beats a variadic one, and of two variadic
   candidates, the one whose `..^T` pack lends fewer arguments wins, so a pack
   that copies beats one that lends.
3. A candidate needing fewer omitted defaults wins.
4. A non-parametric candidate beats a parametric one.
5. Between parametric candidates, a structural specialization beats an
   unspecialized parameter (`Table(string, int)` beats `Table($K, $V)`); if
   neither is more specialized, the call is ambiguous. The parameters compared are
   the ones each argument fills, whatever their positions, so named arguments and
   elements of a pack count alike; an argument that waits for inference is left out.

**Constraints decide whether a candidate is viable, never which viable candidate
wins.** `interface` applications and `where` clauses are filters; only structure
orders what survives. Two candidates of identical shape differing only in
constraint strength are an ambiguity error, resolved by naming the intended
member or dispatching with `when`. Non-overlapping `where` filters are not
ambiguous, since only one candidate is viable.

An exact generic match beats a concrete overload that needs conversion unless
their ranking vectors tie. Default structural equality and comparison are used
only when no viable explicit overload exists.

**Selection uses only the arguments and call syntax.** The destination type
checks the selected result afterward. A mismatch names the selected member:
`typed: f64 = pick(7)` is an error if `pick(7)` selects an `int` member; the
destination cannot select a floating overload. Members differing only in result
type are therefore always ambiguous. An argument that [waits for
inference](#arguments-typed-after-inference) is checked the same way: it ranks
alike for every candidate, and the selected member's parameter checks it.

If multiple maximal candidates remain, the diagnostic must list all their
signatures and explain the ambiguity in source-level terms, such as different
arguments converting better or neither candidate being more specialized.
Rank vectors and tie-breaker numbers alone are insufficient.

### Indexing and slicing

`operator([])` defines indexed reads. An overload returning `inout T` produces
an assignable location; `operator([]=)` handles computed or proxy assignment
when no location can be returned.

```loke
Grid :: struct {
	width, height: int,
	cells: [dynamic]f32,
}

impl Grid {
	index :: operator([]) proc(self: Grid, x, y: int) -> f32 {
		return self.cells[y*self.width + x];
	}

	index_mut :: operator([]) proc(self: inout Grid, x, y: int) -> inout f32 {
		return inout self.cells[y*self.width + x];
	}
}

grid := Grid{width = 4, height = 3};
grid.cells.resize(12);   // twelve zeroed cells
grid[3, 2] = 1.0;        // calls `index_mut`
value := grid[3, 2];     // calls `index`
```

When both a value and an `inout` overload are visible, position selects between
them before ranking, whatever indices each takes:

1. In a **place position** (the target of an assignment or compound assignment,
   the operand of `&`, or an `inout` argument, the receiver of a `self: inout`
   method included) the `inout` overload is required;
   if none exists, `operator([]=)` is used; if neither, the expression is not
   assignable.
2. Everywhere else the value overload is preferred, even for a mutable receiver.
   That includes the `c[i]` of a destination `c[i].x` or `c[i]^` when it gives a
   pointer, or a slice for `c[i][j]`: the location is what that leads to, and
   `c[i]` is only read. A `c[i]` that holds the location itself, as a record or a
   [`Box`](#owned-values) does, is in place position with it.

The operand of [`a[mut lo:hi]`](#slices) is a place position when an `inout`
overload exists. With only a value overload it stays a value, which a result
carrying a `[]mut T` can still slice.

A [`Box`](#owned-values) is indexed through its payload, and a pointer through
what it points at when no overload takes the pointer itself, as for a
[method](#methods-and-implementation-blocks): with `p: ^mut Grid`, `p[3, 2] = 1.0`
is `p^[3, 2] = 1.0`.

The same rule applies to built-in indexing of maps and dynamic arrays. Place
position selects *which operation runs*; it never creates a missing element (see
[Maps](#maps) for the one map form that does). A container wanting a lookup that
does not panic supplies a method, as the map does with `m.find(key)` and
`m.find_mut(key)`.

`operator([]=)` is for containers with no location to hand out: computed,
compressed, proxied, or validating storage. It takes the receiver, the index
list, and the new value last, and returns nothing:

```loke
Sparse_Grid :: struct {
	entries: map[[2]int]f32,
}

impl Sparse_Grid {
	get :: operator([]) proc(self: Sparse_Grid, x, y: int) -> f32 {
		return self.entries.lookup_value([2]int{x, y}) or_else 0;
	}

	// No `inout` overload exists: a zero is not stored, so there is no slot
	// whose address could be returned.
	set :: operator([]=) proc(self: inout Sparse_Grid, x, y: int, value: f32) {
		if (value == 0) {
			self.entries.remove({x, y});
		} else {
			self.entries[{x, y}] = value;
		}
	}
}

grid: Sparse_Grid = {};
grid[3, 2] = 1.0;   // calls `set`
grid[3, 2] = 0;     // calls `set`, which removes the entry
v := grid[9, 9];    // calls `get`, yielding 0
p := &grid[3, 2];   // ERROR: no `inout` overload; `[]=` cannot supply an address
```

A compound assignment on such a type reads through `operator([])` and writes
back through `operator([]=)`, per the [fallback rule](#operator-declarations).

`operator([:])` defines slicing. It returns either an owning value or a borrow
derived from the receiver, treated as a borrow under [Borrows and
lifetimes](#borrows-and-lifetimes). A `[]mut T` result requires an `inout`
receiver; a `self: ^` receiver returns only `[]T`.

The written form selects between the two, as it does for built-in slicing:
`x[mut a:b]` requires the overload yielding `[]mut T`, and `x[a:b]` requires
one yielding anything else. The destination selects nothing, and a form the type
does not offer is an error rather than a fallback to the other:

```loke
part := small[mut 0:2];   // the `inout` overload; `small` must be a mutable place
read := small[0:2];        // the read-only overload
```

An omitted endpoint means what it does for built-in slicing: a missing low
endpoint is `0` and a missing high one is `x.len()`, so `x[:]` and `x[1:]` reach
the same `operator([:])` as `x[0:x.len()]`. The length is read from the operand
a second time, so a missing high endpoint requires an operand whose evaluation
runs nothing (a variable, a field path, or a dereference) and a type with a
`len` method.

An indexing or slicing overload is responsible for its own bounds checks.

### Iteration protocol

A type is iterable when `iter` gives an iterator whose `next` returns
`.some(item)` for each step and `.none` at the end ([Typed
fallibility](#typed-fallibility)). Ranges, strings, string views, fixed arrays,
slices, dynamic arrays, and maps all follow this protocol, with iterators whose
fields are private, since `next` relies on the position they hold. Use
[`Enum.values()`](#iterating-an-enumeration) to iterate an enum's members.

```loke
Countdown :: struct {
	start: int,
}

Countdown_Iterator :: struct {
	current: int,
}

impl Countdown {
	Element  :: int;
	Iterator :: Countdown_Iterator;

	iter :: proc(self) -> Countdown_Iterator {
		return {self.start};
	}
}

impl Countdown_Iterator {
	next :: proc(self: inout Countdown_Iterator) -> Option(int) {
		if (self.current <= 0) {
			return .none;
		}
		value := self.current;
		self.current -= 1;
		return .some(value);
	}
}

foreach (value in Countdown{3}) {
	fmt.println(value); // 3, 2, 1
}
```

An iterable type provides:

- an `Element` type;
- `iter(self: ^) -> Iterator`, whose result type is the associated `Iterator`;
  a method taking a plain `self` also meets it ([Receiver
  forms](#receiver-forms));
- `next(self: inout Iterator) -> Option(Item)` on its iterator, whose payload is
  the associated `Item` and whose [yield mode](#yield-modes) says how a binding
  receives it;
- for mutable traversal, `iter_mut`, whose result type is the associated
  `Mut_Iterator`, whose iterator's `next` says which parts are lent mutably.

`Iterator`, `Mut_Iterator`, and `Item` follow from those signatures, so a type
need not declare them; one it does declare must agree, or the declaration is an
error. `Element` is always written: it is the element a caller names in
`S.Element`.

Reading and [mutable traversal](#traversal-modes) use two interfaces in the
[standard catalogue](standard-library.md#standard-interface-catalogue):
[`Iterable`](standard-library.md#standard-interface-catalogue) with `iter`, and `Mutable_Iterable`
with `iter_mut`. Reversal is a receiver method in either mode: `iter_reverse`
for reading, which [`Reverse_Iterable`](standard-library.md#standard-interface-catalogue) names,
and `iter_mut_reverse` for mutable traversal, which no interface names. A type
offering both modes must agree on the logical element.

A visible [extension block](#methods-and-implementation-blocks) can make a
foreign type iterable within the package that declares the extension.

Generic code refers to the yielded type as `S.Element`, and to the handed-back
type as `S.Iterator.Item` where the two differ. A borrowing or mutable traversal
holds a loan on its source, so that source cannot be mutated (or, for a mutable
traversal, read) while the iterator is in use; the normal [borrow
rules](#borrows-and-lifetimes) apply.

A manual `next()` call returns `Item`, pointers and all. Code that must be
generic over the yield mode uses `foreach`, which is what applies the yield
mode; no projection operation is added for it.

#### Traversal modes

`foreach` traverses in one of two **modes**, and the binding pattern decides
which:

1. Any `&mut` leaf in the [binding pattern](#element-bindings) asks the iterable
   for **mutable** traversal. A mutable place gives its container's own; any
   other value gives one only if its type is a [mutable
   view](#by-reference-iteration): a `[]mut T`, an adapter over one, or a type
   whose `iter_mut` takes no `inout` receiver. Writing `&mut` together with
   `move(...)` or [`copied()`](#iteration-adapters) is an error.
2. Otherwise traversal **borrows**. A temporary root is owned by the loop for
   the complete statement and lends its elements until the loop ends;
   `move(place)` transfers the collection into that temporary but does not make
   its individual elements movable bindings.

Ordinary traversal copies nothing, whatever the element type, and a
[move-only](#lifecycle-hooks-and-resource-types) element is read like any other.
To own a copy of each borrowed element, write [`copied()`](#iteration-adapters);
removing or otherwise transferring elements is a container operation rather than
a traversal mode.

```loke
foreach (item in items) { inspect(item); }              // borrowed: no clone, move-only included
foreach (&mut item in items) { item.count += 1; }           // mutable: an exclusive loan per step
foreach (item in make_items()) { inspect(item); }       // temporary kept through the statement
foreach (item in items.copied()) { take(move(item)); }  // one clone per element, asked for
```

Adapters and container views (`indexed`, `reversed`, `copied`, `keys`, `values`,
`entries`) are ordinary values. A header's `&mut` requests mutable traversal
from that value, not its original collection. Thus
`foreach (&mut v, i in values.indexed())` rejects a dynamic array's read-only
view; use `values[mut :].indexed()` for a mutable view with indices.

The **root** expression receiving the adapters is evaluated once. A temporary
root lives for the whole statement; see
[Temporaries and procedure boundaries](#temporaries-and-procedure-boundaries).
User-defined methods with these names retain lookup precedence and ordinary
call semantics.

#### Yield modes

`next`'s `Item`, read against `Element`, is the traversal's **yield mode**:

| `Item` | yield mode | what a leaf binding receives |
| --- | --- | --- |
| `Element` itself | owned | the element, owned by this iteration |
| `^Element` | borrowed | a borrowed, immutable element |
| `^mut Element` | mutable | a mutable element place |
| a record with `Element`'s field names, lending at least one | record | each field by its own mode, read against the element's field in the same way |

The rows are tried in that order, so an element that is itself a pointer is
owned when `next` returns it unchanged. A record that lends no field is a
different type rather than a way of handing back the element, and a `next` whose
`Item` fits no row cannot serve `foreach`.

A single binding receives the element `T` itself for a borrowed or mutable leaf,
and `Item` otherwise: for a record mode, the record `next` handed back, pointer
fields and all. A record mode takes the element apart field by field, so it is
rejected over a record carrying a custom [`hook(copy)` or
`hook(drop)`](#lifecycle-hooks-and-resource-types), the restriction consuming
[destructuring](#destructuring) already carries.

**An iterator whose `next` returns `Option(Element)` is owned**, as `Countdown`
above is. `Item` names what `next` hands back on any iterator, which is what
lets a single `Iterable` cover both modes.

#### Element bindings

One `foreach` binding receives the whole element, or for a record mode the whole
lent record. Two or more destructure a record element by declaration order, and
a parenthesized group nests:

```loke
foreach (entry in table) {
	fmt.println(entry.key^, entry.value^);
}

foreach (key, value in table) {          // the entry's two fields
	fmt.println(key, value);
}

foreach (key, &mut value in table) { value += 1; }   // the key stays read-only
```

This is the general [destructuring](#destructuring) rule applied to the element,
so a destructured element must be a record with exactly the same number of
fields, each visible. A header extends it with nesting, which `:=` and `=` do
not have: a group descends into a field that is itself a record, to any depth.
Any binding may be `_`.

A leaf is a **binding**, and what it receives is decided by the traversal's
[yield mode](#yield-modes):

- an **owned** leaf binds the value, which the iteration owns until the end of
  that step and then disposes of exactly once, including on early exit or panic;
- a **borrowed** leaf binds the element itself, immutably: no copy is made, and
  a [move-only](#lifecycle-hooks-and-resource-types) element is read like any
  other;
- a **mutable** leaf is written `&mut name` and binds a place, which may be
  written through. It is spelled as the mutable address `&mut place` is, because
  it acts as one; a bare `&name` leaf is an error.

An `&mut` leaf must land on a mutably lent part, so a map's key, an `indexed()`
counter, or a part a record `Item` lends read-only cannot be taken by reference;
an unmarked leaf is immutable. A borrowed or mutable binding names storage the
source still owns, so it cannot be moved or dropped: `move(item)` and
`drop(item)` on one are the error [a switch over a place](#switch-ownership)
already gives. `saved := item` still clones, and so still rejects a move-only
element. `&item` on a borrowed binding yields a `^T` carrying the element's own
provenance, which is how a pointer to an element is taken.

A single binding over a record yield receives that record with its pointer
fields, read through `entry.value^`; destructuring binds the pointees directly.
No transparent borrowed-record type is introduced. The record is the step's own,
as an owned leaf is: its pointer fields carry the source's provenance, and
`&entry` does not outlive the step.

A loop never invents an index, key, or byte offset. To receive one, use an
adapter or view whose element carries it: `sequence.indexed()` for an index, and
`map.keys()`, `map.values()`, or plain destructuring of a map entry for a key or
value. `foreach (&mut value, index in sequence)` and
`foreach (&mut value in map)` are not valid headers; each is a diagnostic naming
the adapter or destructuring that supplies what it asks for.

#### Iteration adapters

Every iterable has one default `Element` and `Iterator`. An adapter selects a
different traversal and has its own pair. The compiler provides these adapters
for every iterable:

| Adapter | `Element` |
| --- | --- |
| `source.indexed()` | `(value: Element, index: int)`, zero-based |
| `source.reversed()` | the source `Element`, in reverse order |
| `source.copied()` | the source `Element`, cloned once per step |

`indexed()` and `reversed()` work in both [modes](#traversal-modes) and nest
where the underlying traversal supplies the required direction. Over a mutable
view it can walk mutably, each is a mutable view, holding a copy of its source;
`reversed()` walks one mutably only through its `iter_mut_reverse`, which, like
the view's `iter_mut`, takes `self` or `self: ^`. Over a
container, or a mutable view it cannot walk mutably or that cannot be copied, each
is a read-only view that borrows its source. Such a copy of a source
is an ordinary copy, unless a `foreach` is written directly over the adapter,
which makes none. `copied()` is a read-only
view over every source and borrows a mutable view, another adapter's included, as
it does a container, so it copies no source. `copied()` turns a borrowed leaf into an owned one, cloning
it with the element's own copy hook, allocator selection, and failure behavior;
a loop never copies an element on its own. An already-owned leaf passes through
uncloned. It rejects a non-copyable borrowed leaf and an `&mut` leaf.

`indexed()`'s own `Item` is `(value: <the source's Item>, index: int)`: it lends
whatever its source lends and owns only the counter it supplies, so numbering a
borrowed traversal stays borrowed and a move-only element can be numbered.
`indexed()` starts at zero and advances only after `next` succeeds.
`source.reversed().indexed()` numbers the reversed traversal from zero. Repeated
indexing wraps the previous element in another `{value, index}` record. An
indexed view is forward-only: reversing it would require knowing the end index.
A reversed view supports reversal again, restoring the original traversal.

`reversed()` requires [`Reverse_Iterable`](standard-library.md#standard-interface-catalogue) and a
receiver method named `iter_reverse`; under an `&mut` leaf it requires
`iter_mut_reverse` instead. A forward-only iterable is rejected; reversal never
buffers or allocates. `iter_reverse` returns the type's declared `Iterator`, and
`iter_mut_reverse` its `Mut_Iterator`. A reverse traversal that needs another
iterator representation must instead be a separate adapter with its own
`Element` and `Iterator`.

Adapters preserve borrows. Iterating an adapter over a borrowed collection keeps
the same collection borrowed for the whole loop.

`indexed()` and `reversed()` return ordinary iterable values. They allocate and
copy no elements, may be stored or passed while their source remains valid, and
start a fresh traversal on each `iter()` call. User-defined members with those
names take precedence. Static expansion uses the same adapters.

A stored adapter keeps the capability of what it was made from and never
upgrades it. `v := items.indexed()` and `v := items[:].indexed()` read-borrow
`items` while `v` is live; `v := items[mut :].indexed()` holds the exclusive
loan `items[mut :]` took, so it can be traversed by reference, stored, passed,
and returned like the `[]mut T` it wraps:

```loke
view := values[mut :].indexed();
fmt.println(values.len());          // ERROR: `view` holds the exclusive loan of `values`
foreach (&mut value, index in view) { value += index; }
```

Built-in containers also provide these views:

| View | Result | `Element` |
| --- | --- | --- |
| `map.entries()` | opaque borrowed map view | `(key: K, value: V)`, the map's own `Element`, lent as `(key: ^K, value: ^V)` |
| `map.keys()` | opaque borrowed map view | `K` |
| `map.values()` | opaque borrowed map view | `V` |
| `text.runes()` | `string_view` | `rune`, the string's own `Element` |
| `text.rune_offsets()` | opaque borrowed text view | `(value: rune, offset: int)` |
| `text.bytes()` | `[]u8` | `u8` |

Each view implements `Iterable`, can be stored or passed while its source
remains valid, and starts a fresh traversal on each `iter()` call.

```loke
scores := map[string]int{"a" = 1, "b" = 2};

total :: proc(numbers: $S) -> int where Iterable(S), S.Element == int {
	sum := 0;
	foreach (n in numbers) { sum += n; }
	return sum;
}

view := scores.values();          // borrows `scores`, allocates nothing
fmt.println(total(view));         // 3
fmt.println(total(view));         // 3 again: `iter()` restarts
```

Creating or copying a view allocates nothing and copies no element. Yielding an
element follows ordinary copy semantics. A view borrows its source, which cannot
be mutated, dropped, or moved while the view or one of its iterators is live.

The map views and rune traversal are forward-only; `bytes()` yields a slice,
which reverses like any other. Map order remains unspecified, and a rune offset
remains a byte offset. The text views apply to `string` and `string_view`.

A map's default `Element` is its `{key, value}` entry, so `m.entries()` and a
bare loop over `m` are the same traversal. A user type gets the same two-binding
syntax by returning any visible two-field record from `next`.

Because these are ordinary methods, a type that declares its own `keys`,
`values`, `entries`, `runes`, `rune_offsets`, or `bytes` member keeps it, and
that member means the same thing inside a `foreach` header as outside one.
[`Enum.values()`](#iterating-an-enumeration) remains an ordinary constant
expression.

#### Borrowing iteration

Traversing a place borrows it, and that is the default: no adapter, marker, or
view is needed to read a collection without copying it.

```loke
@(move_only) Ticket :: struct { id: int }

sum :: proc(items: []Ticket) -> int {
	total := 0;
	foreach (item in items) {
		total += item.id;
	}
	return total;
}
```

Fixed arrays, slices, dynamic arrays, and the standard `Small_Array(T, N)` yield
borrowed elements, [move-only](#lifecycle-hooks-and-resource-types) ones
included. A map's entry is borrowed as `(key: ^K, value: ^V)` and an
`Enum_Array`'s as `(key: E, value: ^T)`, whose key is owned because an enum
member is a value, not stored storage. Ranges, runes, and bytes stay owned: each
is generated per step rather than read out of a container.

Because the binding names the source's own storage, a borrowed yield **carries
the source's provenance**. It, and any `&item` taken from it, stays valid after
the iterator advances and after the iterator is dropped, for as long as the
source itself is valid:

```loke
first: Option(^Entry) = .none;
foreach (item in items) {
	if (first == .none) { first = .some(&item); }   // outlives the loop; `items` must too
}
```

The source cannot be mutated or invalidated while the traversal, or a pointer
taken from it, is live. A temporary source lasts for the whole `foreach`
statement. Packed fields cannot supply element pointers.

For a user-defined iterator whose `next` returns `^Element`, the pointer it
returns must derive from a view the iterator holds, not from the iterator's own
storage: the ordinary rule that a view carried by a receiver obeys its own
source. An iterator that lends its own cursor is rejected, because advancing it
would invalidate an element already handed back.

#### By-reference iteration

An `&mut` leaf anywhere in the pattern makes the traversal mutable:

```loke
foreach (&mut value in collection) { ... }
foreach (key, &mut value in table) { ... }
foreach (&mut value, index in slice.indexed()) { ... }
```

Mutable fixed arrays, dynamic arrays, `Small_Array`, maps, and user-defined
containers implementing `Mutable_Iterable` support it as mutable places. A map
lends its key read-only and its value mutably, so an entry is never yielded as a
mutable whole. **Mutable views** support it as any value: a `[]mut T`, an
`indexed()` or `reversed()` over one, and a user type whose `iter_mut` takes
`self` or `self: ^`, since what it lends is in what it views rather than in the
variable.

The user-defined protocol has associated `Element` and `Mut_Iterator` types,
`iter_mut :: proc(self: inout Self) -> Mut_Iterator` for a container or
`iter_mut :: proc(self) -> Mut_Iterator` for a view, and
`next :: proc(self: inout Mut_Iterator) -> Option(Item)`. The iterator's `next`
decides the yield mode as for reading. A loop over `source.reversed()` calls
`iter_mut_reverse` instead, and its receiver decides in the same way whether
`source` must be a mutable place. The source is mutably borrowed for the
whole traversal, which is exclusive: it cannot even be read through another path
while the loop runs, and a `[]mut T` or other mutable view is
[reborrowed](#weakening-and-reborrows) by it.

Each successful `next()` lends one element, and **every loan it hands out
(nested pointers and pointers derived from them included) ends before the
iterator advances or is dropped.** That holds on every exit, `break` and
`continue` among them, and for manual `next()` calls as much as for a header.
[`chunks_mut`](standard-library.md#chunks-of-a-mutable-slice) is the one traversal that hands out
mutable views which outlive their step, which no user-written iterator can.

An `&mut` binding names the element, so what it holds is what the element
holds, and [a copy of a carrier in it](#weakening-and-reborrows) reborrows the
carrier stored there. What is stored through the binding is stored in the
source: a borrow or an owner put there is
[carried by the source](#values-that-contain-borrows) after the step, and may be
in any element, so it joins what each of them holds rather than replacing it.

#### Temporary roots

A temporary root lives for the complete `foreach` statement and lends its
elements like any other source; see [Traversal modes](#traversal-modes). Use
`pop`, `remove`, or another container operation when elements themselves must
transfer without cloning.

### Named constructors

Struct literals construct records. Validated or computed construction uses named
procedures:

```loke
impl Vector2 {
	from_components :: proc(x, y: f32) -> Vector2 {
		return {x, y};
	}

	splat :: proc(value: f32) -> Vector2 {
		return {value, value};
	}
}

a := Vector2{1, 2};
b := Vector2.splat(5);
```

`init` is an ordinary name, called as `T.init(...)` when declared. A type call
`T(...)` with zero or several arguments is invalid; construction uses a
composite literal or a named constructor instead.

### Hooks

Loke recognizes three semantic hooks: `hook(convert)`, `hook(copy)`, and
`hook(drop)`. The `hook` role activates the behavior; the declaration name does
not. A hook has a fixed signature, belongs to the subject type's package, and is
used only by its corresponding language operation.

Other behavior, including `hash`, `format`, and iteration, uses ordinary
methods. Naming a procedure `init` or `drop` gives it no special meaning.
`clone` and `try_clone` are the [generated copy
operations](#lifecycle-hooks-and-resource-types), so an inherent member cannot
take either name; custom copy behavior is bound with `hook(copy)`.

#### Conversion hooks

A target type defines an explicit conversion with `hook(convert)`:

```loke
Meters :: distinct f64;
Kilometers :: distinct f64;

impl Kilometers {
	from_meters :: hook(convert) proc(value: Meters) -> Kilometers {
		return Kilometers(f64(value) / 1000.0);
	}
}

distance_m := Meters(1500);
distance_k := Kilometers(distance_m); // explicit user conversion
```

A conversion hook takes one value, has no receiver, and returns its target type.
It must be inherent to that type. Hooks may overload by source type, but each
source/target pair has at most one hook. Built-in conversions cannot be
replaced. Call a conversion as `Target(value)`, not by the hook declaration's
name.

A hook may be generic over its source, with the bounds a generic procedure
takes; each source it is instantiated for is one pair. Lifecycle hooks cannot
be generic, since their subject fixes their signature.

```loke
impl Vector3($T) {
	from_vector :: hook(convert) proc(v: Vector3($U)) -> Vector3(T) where U != T {
		return {T(v.x), T(v.y), T(v.z)};
	}
}

narrow := Vector3(f32)(Vector3(f64){1, 2, 3});
```

#### Resolving `T(...)`

`T(value)` is a one-argument conversion to `T`. A built-in conversion takes
precedence; otherwise the target's `hook(convert)` declarations use ordinary
overload resolution. Equal-ranked hooks are ambiguous. A validating operation
that returns `Option(T)`, such as `string.from_utf8(bytes)`, is a named
constructor.

#### Lifecycle hooks and resource types

Records and fixed arrays receive field-wise (element-wise) `try_clone`, `clone`,
`move`, and `drop` behavior. An `impl` block may customize copying or dropping
with `hook(copy)` or `hook(drop)`, whose signatures are fixed:

- `hook(drop)`: `proc(self: inout T)`
- `hook(copy)`: `proc(self, allocator: Allocator) -> Result(T, Allocator_Error)`

A drop hook returns: one declared [`-> !`](#diverging-procedures) is an error,
since the record's fields are dropped after it.

The language calls a hook where nothing checks a call, so its parameters carry
none of the attributes that are part of a procedure type and that a call checks:
`@(allocator_reset)`, `@(cross_thread)`, and `@(concurrent_regions)`.

```loke
// A resource whose zero handle is valid carries a separate validity flag.
@(move_only) File :: struct {
	handle: int,
	valid:  bool,
}

impl File {
	release :: hook(drop) proc(self: inout File) {
		if (self.valid) {
			close_handle(self.handle);
			self.valid = false;
		}
	}
}
```

`@(move_only)` removes both generated copy operations; a record containing a
move-only field is also move-only, as is a fixed array of a move-only element. A
`[0]T` holds no element, so whatever `T` is, it is copyable and its drop does
nothing. `move` and `drop` leave lexical sources inert and dead; static-duration
storage requires [`exchange`](#exchange) instead. See
[Owners and `drop`](#owners-and-drop) for operand restrictions. Fields are
dropped in reverse declaration order after the containing type's drop hook
returns.

A hook belongs to its record wherever its block is written. A body-local record's
block may come after values of the record, and its hook still serves them: the hook
joins the record where the record is declared. A hook that cannot be found there is
an error once a statement before its block has relied on how values of the record
are copied or dropped, as by making one. Asking only for the record's size, as
`size_of` does, relies on neither. Such a hook is in:

- a block that a [`when`](#when-statement) selects by a condition that cannot be
  decided where the record is declared, as one naming a constant declared after the
  record. Declaring what the condition reads before the record also fixes it.
- a block in the body of a [static `foreach`](#static-foreach-expansion) or of a
  [per-variant case](#per-variant-switch-cases), whose expansions are each checked as a
  copy of their own.

Writing those statements after the block fixes either.

```loke
main :: proc() {
	@(move_only) H :: struct { fd: int }
	a := H{1};
	N :: 1;
	when (N == 1) {
		impl H { close :: hook(drop) proc(self: inout H) {} } // error: too late for `a`
	}
}
```

A record with a `hook(drop)` says in writing how it is copied, because the
generated copy is usually wrong beside one: a hook that releases something the
fields only name would release it twice, and a hook that does work the generated
operations do not, such as unlinking a long chain, leaves the copy without it. It
is an error at the declaration unless the record does one of these:

- writes `@(move_only)`, so that it has no copy;
- declares a `hook(copy)`;
- asks for the generated copy with [`@(fieldwise_copy)`](#fieldwise_copy).

The decision is read from the declaration and its own `impl` blocks. A record
that a move-only field already makes move-only still writes `@(move_only)`, and a
generic record decides once, for all of its instances. A record declared in a
generic procedure's body is a declaration of each instance of the procedure, with
that instance's fields and `impl` blocks, so each answers for itself. A hook that
is itself rejected asks for no decision, and a `hook(copy)` counts as the decision
even when it is rejected. A generic record's `hook(copy)` counts only in the block
of each `hook(drop)`, or in a block whose subject's arguments are distinct `$`
names, such as `impl Cell($T)`, which applies to every instance: one written only
in `impl Cell(int)` beside a drop hook in `impl Cell($T)` leaves `Cell(string)`
undecided, and is an error.

A generic record may have several `hook(copy)`s with bounds. The one whose bound an
instance meets makes its copies, and an instance that meets none of them is move-only.

A `hook(copy)` on a record with no copy to customize is an error: a `@(move_only)`
one, or one a move-only field makes move-only. On a generic record that depends
on the arguments, so a bound on the hook, such as `where is_copyable(T)`, leaves it
out of the instances it cannot serve. Each of these rules, and the fixed signatures
above, hold for a generic record's hooks as for any other's, and its `impl` blocks
in another package may not add one.

A `drop` hook runs **exactly once per completed initialization** that is not
transferred or consumed. Hooks must accept the inert zero value: `{}` and
zero-initialized static storage are completed initializations. In `File`,
`valid` distinguishes an inert value from a valid zero handle.

Every copyable type has these copy operations; user code customizes them only
through `hook(copy)`:

| Operation | Signature | Failure behavior |
| --- | --- | --- |
| `try_clone` | `proc(self, allocator := mem.default_allocator()) -> Result(T, Allocator_Error)` | Returns `.err`; delegates to `hook(copy)` when present. |
| `clone` | `proc(self, allocator := mem.default_allocator()) -> T` | Calls `try_clone` once and invokes the allocator's failure policy on failure. |

A copy hook returns its source's logical value with independent ownership, as
the type defines both; the copy need not share the source's addresses or bits.
How many implicit copies run is unspecified: [last-use
transfer](#last-use-transfer) skips a copy together with the source's later
drop, so bookkeeping a copy hook does must be balanced by the drop hook, and a
hook's other effects, such as tracing, may show which copies ran but are not
events a program can rely on. A copy hook therefore writes no file-scope,
`static`, or `thread_local` storage, directly or through calls: its [write
effect](#global-write-effects) is empty, and the compiler rejects one that is
not. A count kept by copies is an
[`Atomic(T)`](standard-library.md#coresync), whose updates are not writes.
A duplicate that must differ from its source, such as one with a fresh identity,
is a named method on a `@(move_only)` type. An explicit `clone` or `try_clone`
always runs the hook.

Default copying recursively calls `try_clone` for owning fields. A custom copy
hook must use fallible operations on the supplied allocator. On failure, it
returns `.err`, releases temporary resources, and exposes no partial result. It
may panic for ordinary faults but must not invoke an allocator failure policy
for its own allocations; recoverable allocation inside the hook uses `try_`
operations.

Allocator selection follows these rules:

- `value.clone()` uses the program default; `value.clone(allocator)` uses the
  supplied allocator.
- Assignment and copy initialization use the destination's allocator, as
  specified under [Assignment statements](#assignment-statements).
- A non-allocating copy hook ignores the allocator and returns `.ok`.

A `string` copy shares its storage instead; its explicit independent byte copy
is `copy`.

Copy assignment of a copyable type has the following order; self-assignment is
safe:

1. Evaluate `source.try_clone(destination_allocator)` once.
2. On `.err`, invoke the policy specified under [Allocation
   failure](#allocation-failure), leaving the destination unchanged.
3. On `.ok`, drop the previous destination value and transfer the cloned value
   into the destination.

An explicit call to `try_clone` returns the error and never invokes the policy.

Each type may have one copy hook, one drop hook, and one coherent `==`/`hash`
pair. Hook signatures and package ownership are checked at compile time.

Allocator discipline, valid ownership, value-preserving copies, and equal values
producing equal hashes are programmer obligations not checked by the compiler.
Violations have the following consequences:

- A copy hook that panics follows ordinary [panic
  semantics](#panics-and-unwinding).
- A copy hook that changes the value, or whose effects a program depends on,
  makes the program's results depend on which implicit copies last-use transfer
  skips. It does not by itself cause undefined behavior.
- Invalid ownership, such as a clone sharing storage it does not own or a drop
  hook leaving a live alias, causes undefined behavior.
- Breaking the hash laws voids the map's logical guarantees: lookups may miss,
  iteration may repeat or skip. It does not by itself authorize memory
  corruption, and an implementation must not treat it as license for unchecked
  access.

### Standard customization procedures

Receiver-shaped common behavior is defined canonically as methods, and the
method is its **only** spelling. These are the operations the language and its
libraries expect a type to supply:

| Operation | Purpose |
| --- | --- |
| `value.len()` | number of logical elements or bytes |
| `value.cap()` | current capacity when meaningful |
| `value.hash(seed)` | hashing for maps and sets |
| `value.format(writer, options)` | formatting and printing |
| `left.compare(right)` | three-way ordering when useful |
| `value.iter()` | forward iteration using the associated iterator |
| `value.iter_reverse()` | reverse iteration when supplied |
| `value.clone(allocator := mem.default_allocator())` | explicit ownership-recursive copy |
| `value.try_clone(allocator := mem.default_allocator())` | fallible ownership-recursive copy |

These operations use method syntax: write `x.len()`, not `len(x)`.

**A clone is ownership-recursive, not deep.** It duplicates owned storage but
does not follow pointers, slices, or views. Components with sharing semantics,
such as immutable [`string`](#string-type) and [`Shared(T)`](#shared-ownership),
remain shared. Thus cloning `[dynamic]string` creates a new array whose strings
still share text, while cloning a record with a `^T` field copies the pointer.
Assignment follows the same rule through `try_clone`.

Built-in types provide the methods they support, and the compiler generates a
`format` for every other printable runtime type, as [Printed
forms](standard-library.md#printed-forms) describes.

`x.f()` resolves a receiver procedure in an inherent or visible extension
`impl`, or a built-in receiver operation. `f(x)` is an ordinary call and never
performs receiver lookup.

Built-in containers provide `len` and `cap` methods. A method call evaluates its
receiver exactly once, even when the result depends only on its type:
`make_array().len()` still calls `make_array()`. Only an operation that
explicitly says otherwise, such as [`size_of`](#built-in-procedures), leaves its
operand unevaluated.

`iter` and `iter_reverse` are the two entries the
[`Iterable`](#iteration-protocol) requirement states in receiver form, because
every adapter that continues from them (`indexed()`, `entries()`, `bytes()`) is
a method.

## Interfaces and polymorphism

### Interfaces as reusable constraints

An `interface` gives a name to a reusable compile-time predicate over types and
constant values. An application such as `Additive(T)` is a constant `bool`: it
is true exactly when its header bounds and substituted requirements hold. It can
therefore appear anywhere a compile-time Boolean is accepted, including a
[`where`](#where-clauses) clause or `static_assert`.

The first generic parameter is the interface's **subject** and must have type
`type`. Later parameters use the ordinary generic-argument rules: a parameter of
type `type` receives a type, and every other parameter receives a compile-time
constant converted to its declared type. The converted value is part of the
application's identity, so `I(T, 2 + 2)` and `I(T, 4)` are the same application,
and diagnostics display the converted value.

Application identity follows [Generic argument
identity](#generic-argument-identity), including representation identity for
floating arguments.

An interface may put a [`where`](#where-clauses) clause between its parameters
and body. These expressions are compile-time Boolean predicates, evaluated
before the body requirements for every application, so they suit a restriction
that should be tested first:

```loke
Inline_Storable :: interface($Self: type, $Limit: int)
	where Limit > 0, size_of(Self) <= Limit {
	slot hash: proc(self) -> uint;
}
```

`Inline_Storable(T, 8)` is false when either header predicate is false even if
`T` has the required slot. A use that requires the application to hold (a [bare
`where` bound](#where-clauses), a file-scope `static_assert`, or a `dyn`
conversion) reports the failed application and notes the particular header
predicate or body requirement that failed.

Satisfaction is structural. A type satisfies an interface when its operations
and members meet the requirements; no `implements` declaration is consulted. The
interface declaration is compile-time metadata rather than a runtime value type.
Runtime polymorphism is requested explicitly with
[`dyn Interface`](#borrowed-dynamic-interface-values).

```loke
Additive :: interface($T: type) {
	T(0) -> T;
	(a, b: T) a + b -> T;
}

sum :: proc(values: []$T) -> T
	where Additive(T) {
	result := T(0);
	foreach (value in values) {
		result += value;
	}
	return result;
}
```

#### Interface bodies

An interface body is a semicolon-terminated list of requirements ([`Requirement`
grammar](grammar.md#interfaces)). Every requirement denotes a compile-time
proposition, but its written expression need not itself be a Boolean or be
executable at compile time. A requirement may be preceded by a **binding list**
introducing names for hypothetical values or explicit `inout` places. There are
four forms:

- **expression form**: `expr -> Type;`
- **validity form**: `expr -> _;`
- **truth form**: `expr;`
- **named dispatch form**: `slot name: proc(...);`

A requirement beginning with `(` is always a binding list; a requirement whose
own expression must start with a parenthesis needs a second pair. Inside a
requirement a type name always means the type, and values come only from the
binding list, so `T(0)` is unambiguously construction and `(a, b: T) a + b` is
unambiguously addition.

**Expression form** `expr -> Type;` requires that `expr` compiles for the
interface's parameters and bindings and that its result converts to `Type`. The
conversion yields a value, so when `expr` denotes a place of a
[move-only](#lifecycle-hooks-and-resource-types) type it would be a copy, and
the requirement fails; a binding is never consumed, so nothing can be moved out
of it instead. `-> inout T` is how a requirement asks for the place itself.

An expression requirement is checked with the visibility of the package that
applies the interface, where the bound is written. A type no importer can name,
a private type or any type in a `package main`, also meets it with the operators
its own package declared on it, as it meets a slot with its private methods (see
the named slot form below). With a private `<` it meets `Ordered`, and with a
private `+`, `Numeric`. The body of a generic instance reaches those operators
too, since generic code meets such a type only through values its own package
passed in. Its other private members keep the grant's narrow reach, described
below. Neither reaches a public type's private operators, in any package.

A binding `name: inout T` is a hypothetical exclusive mutable place: it may be
read and may select an `inout` receiver, parameter, or indexing overload. A
result `-> inout T` requires the expression to denote an assignable place of
exactly `T`, with no result conversion. These forms exist only during
requirement checking and add no first-class reference type:

```loke
Mutable_Indexable :: interface($T: type, $Element: type) {
	(value: inout T, index: int) value[index] -> inout Element;
}
```

Only `inout` is admitted in a binding list. A consuming operation can be
required as a named slot with a `self: move` receiver, but there is no
hypothetical `move` binding, since checking a capability must not consume the
evidence used for the remaining requirements.

**Validity form** `expr -> _;` requires only that the expression compiles. Its
result, if it has one, is not inspected.

**Truth form** `expr;` requires a compile-time Boolean that evaluates to true,
so `false;` never holds and `size_of(T) <= 8;` means what it says. A truth
requirement has no binding list: bound names stand for hypothetical values,
which are never constant. A restriction that should be tested before the body
belongs in the interface header's `where` clause, and one local to a consumer
belongs in that declaration's `where` clause.

An associated constant is an ordinary expression requirement:
`T.ZERO -> Element;` asks for a member `ZERO` on `T` whose value converts to
`Element`. When the required result is `type`, the member must evaluate to a
compile-time type; it is then an **associated type** usable in later
requirements and in constrained generic code:

```loke
Source :: interface($T: type) {
	T.Element -> type;
	(value: T) value.read() -> T.Element;
}

Byte_Source :: struct {
	current_byte: u8,
}

impl Byte_Source {
	Element :: u8;

	read :: proc(self) -> u8 {
		return self.current_byte;
	}
}
```

An associated type is an associated constant whose value has type `type`. For a
generic `T`, `T.Element` is valid only when the active constraints require that
member unambiguously. Requirement order is irrelevant, and duplicate
requirements for the selector must agree.

The member is the one ordinary lookup finds where the interface is applied, or,
when that finds none, the one a slot would find: an inherent member that a slot
may use, or an extension in the package of the interface that writes the
requirement. The application's other requirements, and the applications it
composes, reach that member through the same selector. So when `Measured(T)`
requires `T.Unit -> type` and composes `Length(T.Unit)`, a type that the
package of `Measured` extends with a private `Unit` meets `Measured` in every
package, and `Length` is applied to that `Unit`. An associated constant that a
slot's signature names, such as `V.Element`, is found the same way, whether or not
a requirement asks for it.

**Named slot form** `slot name: proc(...);` declares a method requirement:

- Its first parameter must be `self` in one of the four [receiver
  modes](#receiver-forms). A pointer parameter merely named `self` is not a
  receiver.
- An interface eligible for runtime use permits `self`, `self: ^`, and
  `self: inout Subject` receivers, but not `self: move`.
- After substituting interface arguments, checking selects one matching inherent
  or same-package extension method. Results and calling convention must match
  exactly, and so must receiver and parameter modes, except that a `self: ^`
  slot is also met by a plain `self` method, which [lends
  less](#receiver-forms); default arguments do not participate.
- A slot's parameters state their attributes as a procedure type's do:
  [`@(allocator_reset)`](#allocator_reset), [`@(escape=<level>)`](#escapelevel),
  [`@(cross_thread)`](#cross_thread), and
  [`@(concurrent_regions)`](#concurrent_regions). A method meets the slot only
  when it asks no more of a call than the slot states: it marks
  `@(allocator_reset)` on the same parameters, retains no argument at a higher
  escape level than the slot's, written or not, and marks a parameter
  `@(cross_thread)` or `@(concurrent_regions)` only where the slot's mark
  checks as much. It may retain less and check less.
  Each attribute is checked against its parameter's type once the interface's
  arguments are bound, as in a generic signature, and one that type does not
  admit, such as `@(allocator_reset)` on a parameter that is not an
  `Allocator`, is a requirement that does not hold.
- An inherent method meets a slot when it is public, or when its type is not
  declared public or belongs to a `package main`. Such a type reaches another
  package only through its own package's declarations, and a public one that
  names it [warns](#private-names-in-public-declarations). A
  public type's private methods are not its API, so they meet no slot in any
  package, its own included, and whether a type meets an interface does not
  depend on where it is asked. A member the compiler supplies, such as a
  default `format`, is the type's own behavior and meets a slot as a public
  one does. A public type's private `format` is an error ([Printed
  forms](standard-library.md#printed-forms)).
- Slot names must be unique across the interface and everything it composes.
  The same application reached twice contributes its slots once, but two
  applications of one interface whose bound arguments differ contribute two
  slots of each name, and an application whose composition brings in two slots
  of one name does not hold. Witness members are never overload groups.

A slot is both a static callable requirement and a potential
[witness](#runtime-polymorphism) entry. A [bare bound](#where-clauses) `I(T)`
grants the declaration it constrains the members that satisfied `I`, even ones
the declaring package could not otherwise see. The grant covers the
declaration's signature, its `where` clause, and its body, or a record's
fields. A generic record's bare bounds also cover every member of an `impl`
block whose subject is an instance of the record, in the member's signature,
`where` clause, and body, since each instance met them. It consists of:

- each slot of `I`, and of every application `I` composes, on that
  application's subject: `value.slot()` on a `T` reaches the implementation
  that satisfied `I`, and when `I` composes `J(T.Element)`, `item.slot()` on a
  `T.Element` reaches the one that satisfied `J`;
- each associated constant that `I` and the applications it composes require,
  the member the requirement found, so `T.Element` means in the declaration
  what it meant where the bound was checked.

Only those members, on those types, are granted, and only where ordinary lookup
finds none. Everything else keeps the [visibility rules](#exported-names):
unrelated private members, a member offered only by a negated bound, one side
of `||`, or a `when` condition, and every use outside a constrained
declaration, including another declaration that checking it reaches. A
`static_assert` grants nothing, since it constrains no declaration.

Method and operator requirements are written as ordinary calls on bound values;
lifecycle requirements name the hook (the standard
[`Cloneable`](standard-library.md#standard-interface-catalogue) requires the fixed `try_clone`
slot). Interfaces compose by naming one another in a truth requirement. As with
a [bare `where` bound](#where-clauses), an interface application standing alone
composes, contributing its slots and capabilities; a negated one, or one side of
`||`, is only tested for truth.

Requirement checking is non-recursive at the point of use and does not prove
requirements about types that do not yet exist. An interface application like
`Ordered(T)` is a compile-time predicate; the declaration alone is not a runtime
type and cannot be a variable, field, parameter, or result type. `dyn Ordered`
is a separate erased type, valid only when the interface is dyn-compatible.

Evaluating an interface application as an ordinary Boolean may simply produce
false. When the program requires it to hold (as a [bare `where`
bound](#where-clauses), a direct `static_assert`, or a conversion to
`dyn Interface`) a failure must report the concrete application and the specific
interface-body line that did not hold. A diagnostic reading only "constraint not
satisfied" or "static assertion failed" is a defect.

Interface satisfaction is checked when an interface is required. A type author
can request an earlier check with a file-scope
[`static_assert`](#static_assertboolean):

```loke
Shape :: interface($T: type) {
	slot name: proc(self) -> string;
	slot area: proc(self) -> f64;
}

Circle :: struct { r: f64 }

impl Circle {
	name :: proc(self) -> string { return "circle"; }
}

static_assert(Shape(Circle));

impl Circle {
	area :: proc(self) -> f64 { return 3.14159 * self.r * self.r; }
}
```

The assertion is checked once the whole package is resolved, so it holds here
even though half of what satisfies it is written below it. It may equally
precede the type itself, sit in another file of the package, and it reports the
specific requirement that failed rather than a bare assertion failure.

It remains an ordinary compile-time assertion: it registers no conformance, is
not consulted by lookup, and is unobservable outside its package. It is a check
a type author chooses to run, not a claim the type carries.

### Runtime polymorphism

Runtime polymorphism reuses the same structural interfaces as generics. It is
requested explicitly with [`dyn Interface`](#borrowed-dynamic-interface-values),
the only construct that erases a concrete type behind an interface.

For runtime use, erasure substitutes the concrete implementation type for the
subject, while every other generic parameter stays an explicit type or
constant-value argument of the dynamic type. The catalogue's
`Iterator(Self, Item)` is one such interface, and so is this one:

```loke
Drawable :: interface($Self: type) {
	slot draw: proc(self, canvas: inout Canvas);
}
```

Each `(Interface, Concrete, arguments...)` tuple has exactly one **witness**:
immutable evidence that the concrete type satisfies the interface's named slots.
Its slot implementations must be inherent to the concrete type or declared in
the interface's own package; caller-local extensions do not participate. So two
packages cannot erase the same type behind the same interface and get different
behavior, and no import can change what a `dyn` value does. The types in a slot's
signature are read there too: where `V.Element` is an associated constant that two
packages each add to `V`, a view's slot means the one of the interface's package.

A witness is not a source-level value. It is used only for calls through `dyn`.

#### Dyn compatibility

An interface is **dyn-compatible** when it can be erased behind a finite set of
slots and invoked without knowing the subject's size. It must meet all of these:

- its first generic parameter is `$Self: type` (the name may differ);
- an interface-local `where` predicate may not mention the subject, and the
  declared types of later parameters may not depend on it;
- every runtime operation is a named `slot`; any other requirement (beyond
  interface composition) makes it static-only;
- every composed interface is dyn-compatible, uses the same subject, and does
  not derive another explicit argument from that subject;
- a slot is non-generic, non-variadic, uses the ordinary Loke calling
  convention, and has no omitted-argument defaults;
- the subject occurs exactly once in the slot signature, as the first `self`,
  `self: ^`, or `self: inout Self` receiver, and nowhere else.

A `dyn` type is also an error when a slot's signature, or an application the
interface composes, does not resolve for its arguments, as `V.Element` does not
for a `V` without one. A slot may name a `dyn` view of its own interface, but not
of an endless series of applications, as a slot of `Grow(N)` taking
`dyn Grow(N + 1)` does; an implementation limits how many follow one another.

These rules exclude constructors, `Self`-returning methods, consuming methods,
generic methods, and binary operations needing another value of the same hidden
type. They remain valid static requirements; the restriction applies only when
forming a `dyn` type.

The catalogue's [`Callable`](standard-library.md#standard-interface-catalogue) has no written slot:
its `call` comes from the signature by a built-in rule. A [`dyn proc`
view](#borrowed-callable-views) erases it alone, so an interface composing
`Callable` is not dyn-compatible.

A predicate such as `size_of(Self) <= 8` may hold for a concrete type but not
for its two-word erased view, so it makes the interface static-only. A predicate
such as `Count > 0` is erasure-invariant and remains dyn-compatible. It is
checked when `dyn I(arguments...)` is formed, then checked again as part of the
concrete interface application at conversion. A dyn view satisfies its interface
by the ordinary structural re-check through forwarding slots; its witness proves
only the slot implementations and is not evidence for a compile-time fact about
the hidden representation.

#### Borrowed dynamic interface values

`dyn Interface(arguments...)` is a fixed-size, non-owning view: a data pointer
plus a pointer to the interface's coherent implementation for the erased type.
The subject argument is omitted, being the erased type. Remaining arguments may
be types or constant values and are normalized before becoming part of the
dynamic type's identity. For example, `dyn Iterator(u8)` may hold a
borrow of any concrete value for which `Iterator(Concrete, u8)` is
satisfied, and `dyn Window(2 + 2)` is the same type as `dyn Window(4)` when
`Window` declares `$Count: int`.

The view's capability is written, not inferred from the interface: `dyn I` is an
immutable borrow and `dyn mut I` an exclusive mutable one, subject to the same
use-based exclusivity rule as every other borrow. The two are distinct types
with distinct names and type identities over one representation (the same data
pointer and the same witness), so `dyn mut I` weakens to `dyn I` with no cast
and no copy, and `dyn I` never strengthens.

For an interface mixing receiver modes, the capability decides which slots the
view exposes. `dyn I` exposes only the slots with a read-only receiver, `self`
or `self: ^`; `dyn mut I` exposes every slot. Both keep the full witness table,
so calling a mutating slot through a `dyn I` is a capability error naming
`dyn mut I`, never a missing member. A mutating slot may be called directly on
any `dyn mut I` value, however the value itself is held: the capability belongs
to the view type and the call mutates the erased referent, not the view header.

Conversion is an ordinary explicit conversion from a pointer to the concrete
subject. `&` builds a read-only view and `&mut` a mutable one; a mutable view
requires `^mut Concrete`, while building a `dyn I` from a `^mut Concrete` is
ordinary weakening. The one implicit conversion from a value is to an element
of a [`..dyn I` parameter](#variadic-parameters):

```loke
Canvas :: struct { strokes: int }
Circle :: struct { r: f64 }

impl Circle {
	draw :: proc(self, canvas: inout Canvas) { canvas.strokes += 1; }
}

circle := Circle{r = 2};
canvas := Canvas{};
drawable := (dyn Drawable)(&circle);
drawable.draw(inout canvas);   // indirect call through the witness

Bumpable :: interface($Self: type) {
	slot bump: proc(self: inout Self);
}
Counter :: struct { count: int }

impl Counter {
	bump :: proc(self: inout) { self.count += 1; }
}

counter := Counter{};
bumpable := (dyn mut Bumpable)(&mut counter);
bumpable.bump();               // a mutating slot, through a mutable view
viewer := (dyn Bumpable)(&counter);
viewer.bump();                 // ERROR: `bump` mutates its subject, so it needs `dyn mut Bumpable`
```

The conversion allocates nothing and copies no value. The `dyn` view borrows the
pointed-to source and follows the same lifetime rules as a slice. A view of a
temporary is valid only for that complete expression, unless a local's value
[extends the temporary](#temporaries-and-procedure-boundaries):
`shape := (dyn Drawable)(&Circle{r = 2});` keeps the circle until the block
ends, as `&Circle{r = 2}` alone does.

A slot call through a view is checked as a call of the slot's signature, with
its parameter modes, reset effects, escape levels, and thread checks, since
the method behind the view [asks no more](#interface-bodies) than the slot
states. The slot is given what the view views, so what it returns may borrow that, never
the view itself, and may outlive the view:

```loke
Rows :: interface($Self: type) {
	slot view: proc(self: ^) -> []int;
}

rows_of :: proc(source: dyn Rows) -> []int {
	return source.view();       // of what the caller's view views
}
```

A method that marks a parameter `@(cross_thread)` is reached only
through a slot that marks it too:

```loke
Starter :: interface($Self: type) {
	slot start: proc(self: ^, @(cross_thread, escape=static) job: move Job);
}

run :: proc(starter: dyn Starter, allocator: Allocator) {
	job := Job{values = make([dynamic]int, 0, 4, allocator)};
	starter.start(move(job));   // ERROR: `job` is in a region this procedure received
}
```

A `dyn Interface` always views a value, so it has no zero value, and a slot call
needs no test. Copying one copies only the view when the borrow rules permit the
alias. Dynamic interface values are not comparable, and nothing recovers the
concrete type a `dyn` views: a behavior the caller needs is a slot, and a closed
set of types is a union.

A dyn view satisfies its own interface through compiler-provided forwarding
slots: the bridge between static and runtime polymorphism. `dyn mut I` satisfies
`I` whatever its receiver modes; `dyn I` satisfies `I` only when every required
receiver is immutable, because those are the only slots it exposes. A `dyn`
value also converts without allocation to a composed base interface, keeping its
data pointer and capability and selecting the base interface's witness.

```loke
paint :: proc(value: ^$T, canvas: inout Canvas)
	where Drawable(T) {
	value^.draw(inout canvas);
}

paint(&circle, inout canvas);   // T is Circle; specialized direct call
paint(&drawable, inout canvas); // T is dyn Drawable; witness dispatch
```

Passing a concrete value to generic code never introduces dynamic dispatch; the
caller must construct a `dyn` value first, or the parameter must ask for one.

Closed heterogeneous ownership uses unions. Open ownership requires an explicit
owner and callbacks; a `dyn` view never extends the payload's lifetime.

#### Borrowed callable views

`dyn proc(parameters) -> Result` borrows any [callable](#calling-a-value) with
that signature. It abbreviates
`dyn Callable(proc(parameters) -> Result)`; both spellings name the
same type, and so does `dyn Callable(Op)` where `Op` is distinct over that
procedure type. Its two words hold a data pointer and the code pointer to call,
rather than a slot table.

A non-generic callback API can use this view without knowing the callable's
captures. Use a generic `$C` constrained by `Callable` for direct calls instead:

```loke
visit :: proc(nodes: []Node, f: dyn proc(node: ^Node)) {
	foreach (node in nodes) { f(&node); }
}

count := 0;
visit(nodes, proc(node: ^Node) capture(&mut count) { count += node.depth; });
visit(nodes, print_node);                          // a procedure converts too
visit(nodes, (dyn proc(node: ^Node))(&by_depth));  // a named callable record: written
```

**Conversion.** A procedure converts when it converts to the view's signature,
and a value of a [distinct procedure type](#distinct-types) converts as the
procedure it wraps; a [capture literal](#capture-literals) converts when its
`call` meets that signature under `Callable`. Both conversions are implicit for a `dyn proc`
parameter or typed destination. An explicit conversion such as
`(dyn proc(n: int) -> int)(add_one)` does the same thing.

Other types satisfying `Callable` require an explicit conversion from a pointer,
as for other `dyn` views. Procedures convert by value, never through a pointer.
In [overload resolution](#operator-lookup-and-overload-resolution), the implicit
conversion ranks as a built-in conversion: an exact procedure type or generic
overload wins over a `dyn proc` overload.

**What it borrows.** A procedure occupies the view's data word, so converting a
procedure or a local holding one borrows nothing. Converting a named capture
value borrows that local. A temporary capture value lives until the end of the
complete expression unless a local's value
[extends its lifetime](#temporaries-and-procedure-boundaries). Thus a literal
can be passed as an argument or stored directly in a `dyn proc` local, which
keeps it alive until the block ends:

```loke
f: dyn proc() = proc() capture(&mut n) { n += 1; };
f();                                    // the literal lives until the block ends
bump := proc() capture(&mut n) { n += 1; };
g: dyn proc() = bump;                   // borrows `bump`
g();
```

**Calling.** `f(args)` and `f.call(args)` call through the code pointer, using
the signature's parameter modes, reset effects, and escape levels. The [global
write effect](#global-write-effects) combines the effects of every procedure and
`call` method the view can hold, recursively including views it holds.

**The signature.** Procedure-type matching rules apply: the signature must match
exactly, except that a procedure or `call` method may retain arguments less than
its declared [escape levels](#escapelevel) allow. Further rules are:

- An [inferred result contract](#procedure-result-contracts), such as one
  carried by `type_of(choose)`, must also be met and applies to calls through
  the view. The view itself adds no permitted dependency: a capture literal
  whose result borrows a capture cannot convert to a contract that excludes that
  borrow.
- A `$` name can bind from a converting procedure or capture literal, as well as
  from a view. For example, `first :: proc(f: dyn proc(x: $T) -> T, value: T)`
  accepts `first(add_one, 1)`.
- The calling convention is Loke, as for every `call` method;
  `dyn proc "c" (...)` is an error.
- The view is read-only: `call` takes plain `self`, which may read captures and
  write through a `&mut` capture. `dyn mut proc` is an error. The signature
  states nothing of the receiver, so a `call` whose `self` carries an attribute
  a call would check, such as `@(concurrent_regions)`, does not meet it.
- A `dyn proc` view satisfies `Callable` for its own signature and can therefore
  be passed to a generic callback API.

Like every `dyn` view, a `dyn proc` view has no zero value and is not
comparable, and compile-time evaluation rejects one.

# 4. Declarations & Storage Duration

*Grammar: [Declarations](grammar.md#declarations).*

## Variable declarations

A variable declaration creates a variable in the current scope.

```loke
x: int; // declares an uninitialized `int`; `x` starts dead
y, z: int; // both variables start dead
```

A lexical local variable without an initializer starts **dead and
uninitialized**. Its declaration reserves storage but does not write a value to
that storage. A full assignment completes its initialization and makes it live.
An explicit initializer, including `{}` when the zero value is wanted, makes the
variable live at its declaration.

Reading, borrowing, addressing, moving, or dropping a local requires proof that
it is live on every path to the expression; otherwise the use is a compile-time
error. A dead local may be named only as the destination of a full assignment.
Field and element assignments cannot partially initialize a dead aggregate.

`move` and `drop` make a live local dead again. Liveness is independent of
stored bytes: even an inert zero representation is unreadable in a dead local.
[`x: T = ---;`](#built-in-values) declares a dead local with unchecked uses.

Liveness is not required in an **unevaluated operand**. `type_of(expression)`,
the expression forms of `size_of`, `align_of`, `is_copyable`, and `is_union`,
and the entity operand of `source_location` inspect only a declaration or static
type. Their operands must resolve and type-check, but they do not read storage,
create a borrow, or require the named local to be live.

Parameters start live. File-scope, `static`, and `thread_local` variables use
the constant-initialization rule under [Storage modifiers](#storage-modifiers)
and therefore still receive their zero value when they omit an initializer.

```loke
count: int;
// fmt.println(count); // ERROR: `count` is dead

if (has_count) {
	count = 1;
}
// fmt.println(count); // ERROR: `count` is not live on every path

count = 0;             // full assignment makes it definitely live
fmt.println(count);    // OK
```

Each declaration in a scope must have a unique name. A local declaration must
not shadow a local variable or parameter in an outer scope. Copying a parameter
into a mutable local requires a different name; see [Local copies of
parameters](#local-copies-of-parameters).

This restriction applies only to local scopes. A local declaration may shadow a
file-scope declaration, an imported package name, or a predeclared identifier
such as `byte` or `size_of`; the three [reserved names](#predeclared-names) are
the exception. The program cannot use the shadowed name in that local scope.

```loke
x := 10;
x := 20; // ERROR: `x` is already declared in this scope
x = 20;  // OK: assignment to the existing `x`
y, z := 20, 30;
test, z := 20, 30; // ERROR: `z` is already declared in this scope
```

### Managed values and storage

Owning values such as `string`, `[dynamic]T`, and `map[K]V` may own backing
storage. A live managed value releases its resources when it leaves scope. See
[`string`](#string-type).

```loke
numbers := [dynamic]int{1, 4, 9};
greeting := "hello";
message := greeting + ", world";   // a new owning `string`

numbers.append(16);
// `numbers` and `message` are released automatically at the end of the scope.
```

**Managed lexical storage** is cleaned up at normal scope exit, on `return`,
`break`, or `continue`, and during [panic unwinding](#panics-and-unwinding).
Managed values and explicit deferred statements are cleaned up in reverse
declaration or registration order. Only values that are live at that point are
dropped.

A `return` evaluates and transfers its result before scope-exit actions run; a
deferred statement cannot change it. Returning a non-owning parameter or
borrowed place may require a clone. See [Parameter
semantics](#parameter-semantics-and-abi-lowering).

#### Value semantics and the ownership rule

A variable holds a value. Copying an owner duplicates its owned storage
recursively but preserves any borrows it contains; see
[Lifecycle hooks and resource types](#lifecycle-hooks-and-resource-types).
Pointers, slices, and views express sharing explicitly. The owning types
[`string`](#string-type) and [`Shared(T)`](#shared-ownership) also share storage
on copy, using handle counts to keep immutable or explicitly shared data alive.

**A place is borrowed wherever borrowing is indistinguishable from copying, and
copied otherwise. A temporary or `move(x)` transfers when the operation takes
ownership; an ordinary parameter borrows it for the call.** [Borrows and
lifetimes](#borrows-and-lifetimes) ensures that sharing a managed owner for an
ordinary call cannot be distinguished from copying it. The table below
distinguishes the contexts; [last-use transfer](#last-use-transfer) can replace
an eligible clone made by a binding or an assignment, of its value or of an
operand its value is constructed from.

| context | a place | a temporary, or `move(x)` |
| --- | --- | --- |
| [binding and assignment](#assignment-statements) | cloned | transferred |
| ordinary parameter [`value: T`](#parameter-semantics-and-abi-lowering) | borrowed for the call; borrows of its own storage cannot escape | borrowed; the temporary is destroyed when the call returns, or after the full expression where the result may borrow from it |
| a [`self: ^`](#receiver-forms) receiver | aliases the caller's storage | borrowed for the full expression |
| `inout T` parameter | exclusive mutable borrow | not accepted: `inout` names a caller's variable |
| `move T` parameter | transferred, and written `move(x)` at the call | transferred, with no marker |
| [result](#parameter-semantics-and-abi-lowering) | a borrowed parameter or place is cloned | a managed local, temporary, or `move` parameter is transferred, itself or as an operand of a [returned construction](#returned-constructions) |
| [`switch` subject](#switch-ownership) | payload borrowed; the binding is immutable, or the writable payload itself when written `&` | payload consumed |
| [`or_else`](#or_else-expression) | success payload copied out, failure left alone | payload transferred, and a managed failure dropped before the fallback |
| [`or_return`](#or_return-operator) | the selected payload copied out, source stays live | transferred |
| [conditional operand](#conditional-expression) | copied into the result | transferred |
| aggregate literal element | cloned | transferred |
| [container insertion](#container-insertion) | cloned | transferred |

[Iteration](#borrowing-iteration) holds its root for the complete statement and
borrows stored elements; [`copied()`](#iteration-adapters) is the written clone.
`move(place)` can transfer the collection into that statement-owned root, but
does not transfer its elements individually.

An operation that **takes a value as an initialization does** clones a place,
which must be copyable, and is handed a temporary or `move(x)`.

Whether a place is copied or a temporary transferred changes what an expression
costs, never what it computes, provided the type's copy hook preserves its
source's value as [Lifecycle hooks and resource
types](#lifecycle-hooks-and-resource-types) requires.

#### Last-use transfer

**An eligible last-use copy of a local transfers ownership.** This applies when
a binding or assignment would clone a whole local variable or `move` parameter
whose copy may allocate (a `[dynamic]T`, `map[K]V`, or `Box(T)`, a record with a
[`hook(copy)`](#lifecycle-hooks-and-resource-types), or anything that holds one)
and no path reads the local again before reassignment or scope exit. Subject to
the exclusions below, the value transfers as with `move(x)`, leaving the source
dead.

```loke
first := [dynamic]int{1, 2, 3};
second := first;          // `first` is read below: a clone
second.append(4);
fmt.println(first, second);
third := second;          // nothing reads `second` again: a move
```

The copy may also be of an operand of a construction that the binding or
assignment takes as its value. The operands are those of a [returned
construction](#returned-constructions): the payload of a variant construction,
an element of a composite literal, or an arm of a conditional expression, when
the construction or conditional is the bound or assigned value or is itself such
an operand, with the same exceptions. An operand transfers when it is the name
of the whole local, has the operand's type without a conversion, and is the only
place the binding or assignment names the local:

```loke
scan := Scan{tokens, errors};          // neither is read again: both move
state = .done(scan);                   // `scan` moves into the payload
sized := Sized{names, names.len()};    // `names` is named twice: a clone
pick := first if flag else second;     // the arm taken moves; the other local stays live
```

A read is any use naming the local, including a borrow, `move`, `drop`, or a
deferred statement executed after the copy. Even at last use, a copy remains a
clone if:

- An enclosing `foreach` holds the local as its iterable, or an enclosing
  `switch` binds payloads from it.
- Anywhere in the body, the procedure stores a possibly borrow-carrying value
  whose expression reads the local. This includes binding or assigning it, as
  in `view := list[:]`, and passing it to a call with an `inout` argument or
  receiver, as in `views.append(list[:])`. A bound construction whose type can
  carry a borrow is such a value, so none of its operands transfers.
- The destination has a `via` allocator, which a clone uses but a move would
  bypass. An operand's destination is the one its construction is bound or
  assigned to.

The transfer follows explicit `move` checks. A still-live borrow, including one
stored by a callee through a pointer, produces an error at the copy. A moved
owner keeps its allocator, so a destination that outlives the
[region](#allocator-regions-and-region-provenance) backing the local is an error
too. Write `.clone()` to keep either a copy. A transfer runs no `hook(copy)`,
allocates nothing, and cannot fail as a copy could. The destination takes
responsibility for dropping the value. A move-only local has no copy to
replace, so it still needs a written `move`.

Other copying contexts still clone: an argument, including that of `box` or
`shared`, a [container insertion](#container-insertion), an `or_else` operand,
and an operand of a construction that is itself an argument or the right
operand of a compound assignment. The operands of a [returned
construction](#returned-constructions) transfer by that rule.

#### Returned constructions

**A `return` transfers the owned locals its value is built from.** `return
list;` transfers a managed local or `move` parameter
([Parameter semantics](#parameter-semantics-and-abi-lowering)), and so does a
returned construction that takes one as an operand:

```loke
Scan :: struct { tokens: [dynamic]Token, errors: [dynamic]string }

scan :: proc(text: string_view) -> Result(Scan, Scan_Error) {
	tokens := [dynamic]Token{};
	errors := [dynamic]string{};
	// ...
	if (errors.len() > 8) { return .err(Scan_Error{errors}); }   // `errors` transfers
	return .ok(Scan{tokens, errors});                            // both transfer
}
```

An operand is the payload of a variant construction, an element of a composite
literal, or an arm of a conditional expression, when the construction or
conditional is the returned value or is itself such an operand. A map literal's
key is not one, and neither is an array element written with an index or a
range, which may fill several slots.

An operand transfers, as if written `move(x)`, when all of these hold:

- it is the name of a managed local or `move` parameter of the procedure, not a
  field or element of one;
- it has the operand's type without a conversion: a `[dynamic]T` viewed as a
  `[]T`, or an anonymous union [widened](#widening-by-label), is not the local
  itself;
- the returned value names it once. In `return Pair{list, list.len()};` and
  `return Two{list, list};` every use of `list` is the copy it would be in any
  construction.

The transfer runs no `hook(copy)`, allocates nothing, and takes a move-only
value. It follows the checks of an explicit `move`, as a plain `return list;`
does, so two things a copy allowed are errors:

```loke
flush :: proc() -> Result([dynamic]int, Error) {
	list := [dynamic]int{};
	defer log(list.len());
	return .ok(list);          // ERROR: the deferred statement reads `list` afterwards
}

build :: proc() -> Result([dynamic]int, Error) {
	arena := mem.Arena.init();
	list: [dynamic]int via arena.allocator() = {};
	return .ok(list);          // ERROR: `list` is backed by `arena`, which ends here
}
```

A deferred statement, an `errdefer` on a failure included, runs after the result
is taken. Write `.clone()` on the operand to return a copy in either case. A
borrow of the local that the returned value still uses, as `view` in `return
Viewed{list, view};`, is an error at the operand, as it is for any move.

Nothing else in a `return` changes. An argument of a call, as in `return
wrap(list);` or `return .some(box(list));`, is passed as that call takes it, and
a construction bound to a name first takes its operands at the binding, where
[last-use transfer](#last-use-transfer) decides whether each is copied.

#### Values that outlive every scope

File-scope and [`static`](#storage-modifiers) managed values live for the
process lifetime and are not automatically dropped. The operating system
reclaims their memory at process exit; leak checkers report it as reachable.

A `thread_local` owner exists for the life of its thread. The runtime
initializes thread-local storage (TLS) in a deterministic order. It orders
declarations by canonical package path, normalized package-relative file path,
and source position. At normal thread return, the runtime drops each live
managed `thread_local` value in reverse initialization order. This cleanup
occurs before the thread synchronizes with a successful join.

The runtime drops every live managed TLS owner. A value that must escape that
teardown is taken out first: `unsafe.forget(exchange(inout value, {}))` leaves
the binding holding its zero, which the teardown then has nothing to clean up.
The runtime does not guarantee TLS cleanup after `os.exit`, an aborting panic,
or termination after panic unwinding. A library-created thread must enter and
leave through the Loke runtime. A thread the runtime did not start attaches
itself the first time it enters a procedure Loke defines with a [foreign
calling convention](#calling-conventions), such as an [export](#export) or a
callback handed to C; entering again on an attached thread changes nothing.
Its managed `thread_local` values are dropped when foreign code, outside every
Loke call on that thread, detaches it through the documented runtime API. One
never detached keeps them until the process ends. A detached thread attaches
again when it next enters.

Do not rely on implicit process cleanup for an operation with an external
effect: flushing a file, closing a socket, releasing a shared-memory lock. Use
an owning scope, `defer`, or an explicit `drop` in `main`:

```loke
cache: map[string]int;             // reclaimed by the OS at exit, no drop runs

main :: proc() {
	log_file := open_log();        // managed local: dropped at the end of `main`
	run(log_file);
}
```

#### Storage modifiers

Storage modifiers follow `:` and specify duration: where and how long a variable
exists. `static` and `thread_local` are [reserved words](grammar.md#keywords)
and mutually exclusive; omitting both gives lexical storage.

- `static` creates one instance for the life of the process. The value remains
  available between calls.
- `thread_local` creates one instance for each thread. A live managed value is
  dropped at normal thread return.

```loke
counter: static int;          // keeps its value across calls
current: thread_local ^Task;  // one per thread
```

A modifier may also be written where the type is inferred:

```loke
counter: static = 0;
session: thread_local = 0;
```

**Storage modifiers are not type constructors:** `static int` and `int` are the
same type; transferring a value between them needs no conversion.

Unlike [attributes](#attributes), storage modifiers sit next to the type and
determine a variable's duration, address stability, and cleanup.

File-scope, `static`, and `thread_local` declarations use **constant
initialization**. The initializer must be a compile-time constant. If there is
no initializer, the declaration uses the zero value.

Static-duration bindings remain live after initialization: `move` and explicit
`drop` are forbidden on them and their subplaces. Full assignment replaces the
value normally; [`exchange`](#exchange) extracts it while installing a live
replacement. These rules apply to each `thread_local` instance, except that the
runtime drops live managed TLS values at normal thread return.

File-scope and `static` storage is ready before `main` starts. Thread-local
storage is ready before its thread runs Loke code. Importing a package runs no
package code; see [Program entry and exit](#program-entry-and-exit) for runtime
initialization.

The following rules also apply to `static` and `thread_local`:

- A `static` has a stable address for the life of the process. A `thread_local`
  has a stable address for the life of its thread. A procedure can return a
  borrow of either one. Storing a `thread_local` borrow in process-duration
  storage is rejected, because thread storage does not outlive the process; see
  [Retaining a borrow](#retaining-a-borrow). A program must also not send a
  `thread_local` borrow to another thread or keep it after its thread ends.
  Transfers through [`@(cross_thread)`](#cross_thread) and [`parallel`
  tasks](#borrows-crossing-between-tasks) are checked; unchecked addresses,
  foreign code, and other paths past a thread's end remain the programmer's
  responsibility (see [What is not checked](#what-is-not-checked)).
- An allocator-binding owner starts in the constant, allocator-unbound zero
  state and binds the default allocator when first needed. `via` is forbidden
  because its runtime allocator expression is not constant. To select another
  allocator, construct an owner in an explicit startup or thread-start procedure
  and move it into the variable. `string` and `Shared(T)` retain the moved
  allocation's allocator.

#### Owners and `drop`

Ownership and allocation lifetime are distinct:

- an **automatic owner** is a lexical value cleaned up at scope exit;
- a **forgotten owner** is a value whose cleanup was explicitly suppressed.

Managed locals may own allocator-supplied backing storage. Use a
[`Box(T)`](#owned-values), a `[dynamic]T`, or an arena for bulk storage rather
than a very large fixed array local.

`drop(value)` cleans up a definitely live lexical owning variable, writes the
inert zero representation, and marks it **dead**. It is forbidden on
static-duration storage and its subplaces. Scope exit drops every live managed
lexical owner unless consumed by [`unsafe.forget`](#unsafeforget).

```loke
// Within a procedure returning a compatible Result:
buffer := try_make([dynamic]u8, allocator=my_allocator) or_return;
drop(buffer); // or leave it to scope exit
```

`drop` and `move` are compiler special forms operating on variables, not
directly on fields, elements, or map entries. To release a field's storage while
keeping its aggregate live, use [`exchange`](#exchange) to extract the old value
and install a replacement:

```loke
old := exchange(inout record.buffer, {});  // `record` stays live throughout
drop(old);                                 // now an ordinary local
```

Dropping the whole aggregate, which drops its fields in reverse declaration
order, remains the other option. `drop` is a predeclared identifier, not a
keyword, and a declaration can shadow it. Liveness rules for `move` and `drop`
are under [Variable declarations](#variable-declarations).

##### `unsafe.forget`

`unsafe.forget(value)` consumes a value without cleaning it up or releasing its
owned contents, deliberately leaking or relinquishing the resource:

```loke
held := open_device();
unsafe.forget(move(held));  // the device driver owns it now
```

- A place is written `unsafe.forget(move(place))` and follows all `move` rules.
  A temporary may be passed directly.
- A managed value may contain checked borrows; forgetting it leaks the owner and
  ends those loans. An unmanaged value is accepted only when it carries no
  checked borrow, so pointers, slices, views, `dyn` values, and borrow-only
  records are rejected.
- `forget` does not extend lifetimes. Borrows of the forgotten owner end at the
  call.
- The source becomes dead and the result is `Unit`.

For foreign handoff, prefer a library-defined consuming `into_raw` that returns
the handle and leaves the value inert, with an unsafe `from_raw` inverse. These
need no compiler support; types without them can use `unsafe.forget`.

## Constant declarations

A constant binds a name to a value. The value must be available at compile time
and cannot change.

```loke
x :: "what"; // constant `x` has the unfixed string value "what"
```

A constant declaration can specify a type:

```loke
y : int : 123;
z :: y + 7; // constant computations are possible
```

A definition already has a type, so one written for it must be that type: `type`
for a type definition or an interface, and for a procedure a procedure type,
distinct or not, that it [converts to](#implicit-type-conversions). A procedure group, an operator, and a generic procedure have no type
to write.

Constants may be declared in any order and may refer to constants declared later
in the same package. A cycle in that dependency graph has no value and is a
compile-time error; the diagnostic reports the cycle as a path of constant
declarations, in the same way an [import cycle](#import-cycles) is reported.

### Materialization

A constant is a value, not a variable, and an ordinary use of one is substituted
at the point of use with no storage involved. Some uses need storage anyway:

- indexing by a non-constant index
- a slice expression
- taking its address with `&`
- a borrowing traversal, which lends the elements themselves
- a `switch` over an element or field of it that [binds the
  payload](#switch-ownership), which the binding names where it is stored

**A constant used in any of those ways is materialized into read-only storage.**
All uses of that constant share one backing object. A constant whose type holds
a [`@(synchronized)`](#synchronized) field, such as an
[`Atomic(T)`](standard-library.md#coresync) or a `thread.Mutex(T)`, is
never materialized, because such a field changes through a `^`; borrowing one is
a compile-time error, while an ordinary use still copies it.

```loke
NUMBERS :: [?]int{7, 42, 628};

main :: proc() {
	index := read_index();
	n := NUMBERS[index];        // materialized: the index is not constant
	m := NUMBERS[0];            // not materialized: folds to 7
	all := NUMBERS[:];          // materialized: `[]int` over static storage
}
```

Materialized storage is read-only: assigning through it is rejected and a slice
of it is `[]T`, never `[]mut T`. `&C` and `&C.field` are permitted and yield a
`^T` addressing that shared object, so every `&C` in the program compares equal;
`&mut` of it is rejected. A generic instantiation holds its own constant symbol
and so gets its own object. Low-level code needing a mutable foreign pointer
still takes a slice first and uses `unsafe.raw_data`, making the capability loss
explicit.

Because the storage is static, a borrow of a materialized constant outlives
every scope, exactly like [a slice over a string literal](#slices). It may be
returned, stored in a global, or sent to another thread.

A constant cannot contain a managed owner, a pointer to non-static storage, a
`[]mut T` that has elements, or another value that needs lifecycle operations. It
may contain a [procedure value](#procedure-type), whose code pointer is known when
the program is built, so a table of procedures is a constant. It may also contain
a pointer to a named constant or to a field or element of one, which is where that
constant is materialized:

```loke
Command :: struct { name: ^string_view, code: int }
HELP: string_view : "help";
QUIT: string_view : "quit";
COMMANDS :: [2]Command{{&HELP, 1}, {&QUIT, 2}};
selected: ^Command = &COMMANDS[0];
```

### Compile-time phases

Compile-time knowledge is a property of a binding, not a second family of value
types. A compile-time `int`, `string`, enum, array, or record has the same Loke
type and operations as its runtime counterpart. Information flows from compile
time to runtime by constant substitution or materialization; a runtime value can
never flow back into a compile-time-required context.

There are three ways to introduce compile-time information:

- `name :: expression` binds the compile-time result of an expression. Inside a
  generic declaration it is evaluated separately for each specialization that
  reaches the declaration.
- `$name` introduces a **specialization binding**. On an explicit procedure or
  type parameter the caller supplies a compile-time value. In a parameter type
  or static `foreach` binding the compiler infers one. `$` appears only where
  the name is introduced; subsequent uses write `name` normally.
- A type name is itself a compile-time value of the compile-time-only
  [`type`](#type-and-typeid) type.

Outside a compiler-evaluated call, an ordinary variable, including an immutable
parameter, is a runtime binding even when a caller passes a constant; only a `$`
parameter is part of specialization. During compile-time evaluation ordinary
parameters are evaluator locals that may hold the supplied constants, but this
creates no reusable specialization, so a constant argument in runtime code never
silently generates another procedure body.

The following contexts require compile-time values:

- constant initializers and arguments supplied to `$` parameters;
- generic type and value arguments;
- fixed-array lengths, enum values, `where` clauses, and `when` conditions;
- static `foreach` iterables;
- compile-time reflection and the operands required by a compile-time built-in.

An ordinary runtime expression may consume a compile-time value. The reverse is
a compile-time error and the diagnostic must identify the runtime binding that
prevented evaluation.

### Compile-time procedure evaluation

A normal `proc` may be evaluated at compile time when its result is required in
a compile-time context. The same procedure may be called at runtime when its
signature and result are runtime-representable:

```loke
hash_name :: proc(text: string_view) -> u64 {
	hash: u64 = 14695981039346656037;
	foreach (b in text.bytes()) {   // bytes, not runes: string iteration yields code points
		hash = (hash ~ u64(b)) *% 1099511628211;  // wraps, as FNV-1a does
	}
	return hash;
}

CLICKED_ID :: hash_name("clicked"); // evaluated by the compiler
id := hash_name(user_text);         // ordinary runtime call
```

A compile-time call requires every value it reads from outside its own locals to
be compile-time known. Its executed path may use ordinary expressions,
procedures, local variables, mutation, control flow, recursion, and temporary
managed containers. It may not:

- read or modify runtime or mutable file-scope state;
- call foreign code, run a [`parallel` block](#parallel-blocks), or use
  volatile, atomic, thread, clock, random, environment, file-system, network, or
  process operations;
- observe a runtime address, convert a pointer to an integer, or retain a
  pointer to evaluator-owned storage;
- use a runtime allocator other than the default one, or transfer an
  evaluator-owned managed value into the generated program;
- make a value whose drop or copy would run a hand-written `hook(drop)` or
  `hook(copy)`: a record that declares one, or a record, fixed array, or union
  holding such a record. A container or `Option` that holds no such value, such
  as an empty `[dynamic]T` or `.none`, may still be used.

The evaluator's own storage stands for the default allocator's: `make`, `box`, and a
container's growth and copy take from it, their `try_` forms never fail for want of
memory, and `mem.default_allocator()` and a container's `allocator()` are the zero
`Allocator`. Temporary managed values may be used while evaluation runs, but the final
result must satisfy the [materialization](#materialization) rules. In particular, a
runtime-owning dynamic array or map must first be converted to a fixed array,
immutable string, or ordinary record.

A [capture literal](#capture-literals) on the executed path is evaluated as the
record and `call` method it creates. Its captures are taken where it is
evaluated: a copied or moved capture is a field, and a borrowed capture
addresses evaluator storage, so a `&mut` capture writes the evaluated local
itself. It may be called directly, through `call`, or through a generic
`Callable` parameter:

```loke
count_below :: proc(values: []int, limit: int) -> int {
	n := 0;
	tally := proc(v: int) capture(&mut n, limit) { if (v < limit) { n += 1; } };
	foreach (v in values) { tally(v); }
	return n;
}

SMALL :: count_below([]int{3, 8, 1}, 5);   // 2
```

The literal remains a runtime value. The final result may neither be one nor
hold one, even when every capture is a copy, and a [`dyn proc`
view](#borrowed-callable-views) of one has no compile-time value.

Only the executed path must satisfy these restrictions; every branch still
parses and type-checks unless discarded by `when`. A reached panic or failed
`assert` is a compilation error. Resource limits must also produce a diagnostic
rather than silently moving evaluation to runtime. A memory limit bounds the
storage evaluation holds at one time, not all it uses: storage released along
the way is reused rather than counted again. The result counts as it is written
out, where a slice that several parts share is repeated. An implementation may still count
a value the evaluation can no longer reach until evaluation ends.

Compile-time evaluation is deterministic and hermetic. It receives target and
project information only through language constants and
[`build_config`](#build_configidentifier-default). Operations with unspecified
runtime results, such as map iteration, are rejected on an executed compile-time
path. `cap` is also unavailable there; `len` remains valid.

# 5. Expressions & Operators

*Grammar: [Expressions](grammar.md#expressions), [Operators and
punctuation](grammar.md#operators-and-punctuation).*

## Operators

Operators combine operands into expressions. For a binary operation, operand
types must be identical, implicitly convertible, or accepted by a visible
user-defined overload.

### Arithmetic operators

Unary:

```text
+                           is 0 + x
-    negation               is 0 - x
~    bitwise complement     is m ~ x where m = "all bits set to 1" for unsigned x
                                     and m = -1 for signed x
```

Binary:

```text
+       sum, string concatenation  integers, floats, strings
-       subtraction                integers, floats
*       multiplication             integers, floats
/       division                   integers, floats
%       remainder (truncated)      integers

+%      wrapping sum               integers
-%      wrapping subtraction       integers
*%      wrapping multiplication    integers

|       bitwise or                 integers
~       bitwise xor                integers
&       bitwise and                integers
&~      bitwise and-not            integers
<<      left shift                 integer << integer
>>      right shift                integer >> integer
```

Except for shift operations, if one operand is an unfixed constant and the other
operand is not, the constant is implicitly converted to the type of the other
operand (if possible).

**`+` concatenates strings at compile time and runtime.** For two `string`
operands, `a + b` returns a new owning `string`. It contains the bytes of `a`
followed by the bytes of `b`. Both operands contain valid UTF-8, so the result
does not need validation.

Two constant operands produce a constant without runtime storage. Otherwise, the
operation allocates from `mem.default_allocator()` and follows its [failure
policy](#allocation-failure). A `string` and a `string_view` can occur in either
order. Two `string_view` operands also produce an owning `string`.

Each `+` allocates and copies the accumulated result, so repeated concatenation
is quadratic. Use `String_Builder` from `core:strings`, which also permits
selecting another allocator.

Enum values do not support arithmetic or bitwise operators; see
[Enumerations](#enumerations).

`+`, `-`, and `*` on integers panic when the result does not fit; `+%`, `-%`,
and `*%` keep its low bits instead. See [Integer overflow](#integer-overflow).
The wrapping operators apply to integer types and integer
[SIMD](#lane-wise-operators) lanes, not to runes or floats.

The right operand in a shift expression must have an integer type or be an
unfixed constant representable by a typed unsigned integer. A count of a signed
type may be any value except a negative one, which **panics**, as a negative
[SIMD](#lane-wise-operators) count lane does; a constant negative count is a
compilation error. If the left operand of a non-constant shift expression is an
unfixed constant, it is first implicitly converted to the type it would assume
if the shift expression were replaced solely by the left operand alone (with
type inference and hinting rules applied). A [conversion](#type-conversion) gives
no such type: in `T(1 << n)` the shift runs at the default type and its result
converts, so a value `T` cannot hold is checked, not shifted out.

```loke
n: u32 = 3;
a: u8 = 1 << n;   // `1` is a `u8`, as in `a: u8 = 1`
b := 1 << n;      // `1` is an `int`, as in `b := 1`
e := a & (1 << n); // `1` is a `u8`, as in `a & 1`
f: f64 = 1 << n;  // ERROR: `1` is an `f64`, which has no shift
g := f64(1 << n); // `1` is an `int`
k := 2;
c := 1 << k;      // `k` is an `int`
d := 1 << -1;     // ERROR: an unfixed constant count cannot be negative
k = -1;
h := 1 << k;      // panics: negative shift count
```

### Comparison operators

```text
==      equal
!=      not equal
<       less
<=      less or equal
>       greater
>=      greater or equal
```

In any comparison, the first operand must be assignable to the type of the
second, or vice versa.

An operand written `.name` or `.name(payload)`, an [implicit
selector](#implicit-selector-expression) or a [variant](#constructing-a-variant),
takes its type from the other operand, whichever side it is on. The other operand
must have a type of its own. The operands are evaluated in written order all the
same, and the comparison is the one of the qualified form:

```loke
found: Option(int) = .some(3);
a := found == .some(3);         // Option(int).some(3)
b := .none != found;
c := .some(3) == .none;         // error: neither side has a type
```

An unfixed integer constant compared with an unfixed floating constant is
compared with its exact value, not first rounded to a floating-point type:

```loke
A :: (1 << 53) + 1 == 9007199254740992.0; // false
B :: (1 << 2000) > 1.0e300;               // true
```

The equality operators `==` and `!=` apply to operands that are comparable. The
ordering operators `<`, `<=`, `>`, and `>=` apply to operands that are ordered.
These terms and the result of the comparisons are defined as follows:

- `bool` values are comparable.
- Integer values are comparable and ordered.
- Floating-point values are comparable and ordered, defined by the IEEE-754
  standard.
- Rune values are comparable and ordered.
- `string` and `string_view` values are comparable and ordered, lexically
  byte-wise.
- Pointer and C pointer values are comparable. Equality compares addresses.
  Ordering compares the addresses as unsigned `uintptr` values, producing a
  total order within one execution even for pointers to unrelated allocations.
  Address-space randomization means that this order need not be reproducible
  between executions. On a target where a pointer cannot be represented
  losslessly by `uintptr`, ordering pointers is not supported and use of `<`,
  `<=`, `>`, or `>=` on them is a compile-time error.
- Enum values are comparable and ordered.
- Values of a [distinct type](#distinct-types) are comparable, and ordered, when
  values of its underlying type are.
- Struct values are comparable if all their fields are comparable or a visible
  comparison overload is provided.
- Union values are comparable if all their variants are comparable or a visible
  comparison overload is provided.
- [Anonymous record](#anonymous-records) values are ordered when every field is
  ordered by these rules and no field's type declares a comparison operator of
  its own, whether alone, in a group, or as a
  [`delegate`](#delegating-operators) that reaches a user operator rather than
  the built-in one. The order is lexicographic: the first field whose values are
  unequal decides, by that field's `<`, which `>` and `>=` apply with the
  operands swapped; when every field is equal, `<=` and `>=` hold and `<` and
  `>` do not. A NaN field is unequal to itself, so it ends the comparison false,
  as the float comparison does. A struct is not ordered this way; it declares
  its own `<`.
- Array values are comparable if values of the element type are comparable.
- Structural comparison compares a struct field by field, an array element by
  element, and a union by its active payload. A part whose type declares its own
  `==` inherently, or whose underlying type does, is compared by that operator,
  and is comparable through it whatever its own fields are; any other part is
  compared structurally. An extension `==` is never used for a part, so a type
  has the same equality wherever it is nested. Comparing a value is an error
  where a part's inherent `==` is not visible. Parts are compared in order,
  struct fields in declaration order and array elements by index, and the
  first unequal part ends the comparison: no later part's `==` runs, at
  compile time or at run time.
- typeid is comparable.
- Slices, dynamic arrays, maps, boxes, and `dyn Interface` views are **not**
  comparable. None has a nil value: a `dyn Interface` always views a value, and
  a slice's, dynamic array's, or map's zero is `{}`, so emptiness is
  `value.len() == 0`. A fixed array is therefore comparable element-wise while a
  slice of that same array is not. Compare contents or behavior with an explicit
  library procedure.

### Logical operators

Logical operators apply to boolean values. The right operand is evaluated
conditionally

```text
&&      conditional AND    a && b  is "b if a else false"
||      conditional OR     a || b  is "true if a else b"
!       NOT                !a      is "not a"
```

### Compound binary operator and assign

Each eager arithmetic and bitwise binary operator has a compound-assignment form,
and `a op= b` is `a = a op b`: `+=`, `-=`, `*=`, `+%=`, `-%=`, `*%=`, `/=`, `%=`,
`|=`, `~=`, `&=`, `&~=`, `<<=`, and `>>=`. Short-circuiting logical operations have
none; write `x = x && y` explicitly.

`s += t` on text makes a new `string`, so `s` is a `string`, or a whole local
`string_view`, which [keeps the result alive](#temporaries-and-procedure-boundaries).

### Address operator

For an operand `x` of type `T`, `&x` returns a `^T` pointer to `x` and `&mut x`
a `^mut T`. The operand must be addressable. The following operands are
addressable:

- a variable or pointer dereference
- an index of a slice, dynamic array, addressable fixed array, or map; an absent
  map key panics rather than yielding a pointer
- a visible [`operator([])` that returns `inout T`](#indexing-and-slicing)
- a field of an addressable, non-packed struct
- a composite literal
- a value parameter, and a [materialized constant](#materialization) or a place
  within one

`&mut` additionally requires that the operand be assignable, so it is rejected
for a value parameter, an element reached through a `[]T` or a `^T`, and a
materialized constant, each of which `&` still reaches.

An individual field of an `@(packed)` struct is not addressable.

Both forms are always single-valued: every addressable operand yields exactly
one pointer.

For an operand `x` of pointer type `^T`, `x^` denotes the `T` pointed to.
Explicit `x^` and implicit dereferences such as `x.field` need no test, because
a `^T` is never null. Dereferencing an address that is dangling, misaligned, or
otherwise invalid is undefined behavior, and can arise only through an unchecked
lifetime hole, raw-pointer manipulation, or foreign code.

```loke
&count;                  // a variable
&values[index_of(key)];  // an element
&Point{1, 2};            // a materialized temporary
p^;                      // the value `p` points to

deref :: proc(p: ^int) -> int { return p^; }
deref(nil); // ERROR: `nil` is not a value of `^int`
```

### Conditional expression

```loke
parity := "even" if n % 2 == 0 else "odd";
BUFFER_SIZE :: 4096 if LOKE_OS == .Windows else 8192; // a constant
```

When the condition and selected value are constant, the result is constant. Use
a `when` statement when the unselected branch must not be checked.

When the condition is not constant and both operands are unfixed constants, the
result is unfixed but not constant. Context gives it a type as it gives one to a
constant, and each operand converts to that type; with no context it takes its
default type. An operator applied to such a result is unfixed the same way: its
operands take the type and the operator runs at that type, which it must apply
to. A [conversion](#type-conversion) `T(...)` gives it `T` when an unfixed
constant of its kind converts implicitly to `T`; otherwise it takes its default
type and converts as a runtime value. When neither is a built-in conversion, it
is an argument to `T`'s [conversion hooks](#resolving-t) and takes the chosen
parameter's type.

```loke
y: u8 = (1 if flag else 2) + 1;   // adds two `u8`
z: f64 = (1 if flag else 3) / 2;  // divides two `f64`
w: f64 = (1 if flag else 3) % 2;  // ERROR: `%` does not apply to `f64`
b := u8(1 if flag else 300);      // ERROR: 300 is not representable by `u8`
n := int(1.5 if flag else 2.5);   // an `f64`, truncated at run time
```

The result is a temporary that owns its value, whatever takes it. A place
operand is copied into it under [the ownership
rule](#value-semantics-and-the-ownership-rule), so a `string` retains its text
and a `[dynamic]T` is cloned; a temporary or `move(x)` operand transfers:

```loke
xs := [dynamic]int{1};
ys := [dynamic]int{2};
a := xs if flag else ys;               // clones the one selected
b := move(xs) if flag else ys.clone(); // one transferred, one written copy
```

A [returned](#returned-constructions) conditional transfers an arm that names
an owned local, so `return xs if flag else ys;` clones neither.

### Other operators

- `or_else`: unwrap a fallible value or evaluate a fallback, or leave with
  `break`, `continue`, or `return`
- `or_return`: unwrap a fallible value or return its failure
- `in`: map, range, or set membership
- `..=`: inclusive range
- `..<`: half-open range

`..=` and `..<` are ordinary binary operators producing a [`Range(T)`](#ranges)
value. [Range literals](#range-literals) covers them, including the `switch` and
array-initializer positions where the same spelling is matching syntax instead.

The `in` in a `foreach` header separates bindings from the iterable expression.
In an ordinary `for` condition, `in` retains its usual membership-operator
meaning, but a condition-only header written as a bare `name in expression` is
rejected; see [for statement](#for-statement):

```loke
foreach (x in y) {} // iteration
for ((x in y)) {}   // condition-only loop: repeats while `x` is in `y`
```

### Evaluation order

Except for the explicitly lazy operators `&&`, `||`, `or_else`, and the
conditional expressions, expression evaluation is deterministic:

- A call evaluates its receiver, if any, and then its supplied arguments from
  left to right. It binds those supplied values to parameters, then evaluates
  omitted default arguments once in parameter order. A default may read only the
  receiver and parameters declared to its left, so each such binding is already
  initialized. Each default otherwise uses the lexical scope of its procedure
  declaration. A [union argument expansion](#union-argument-expansion) evaluates
  its operand before the call it selects, receiver and other arguments
  included, as the switch it means evaluates its subject first. A mutable loan that the receiver or an
  argument takes for the call is [reserved](#weakening-and-reborrows) until all
  of these are evaluated, so the later ones may read its place.
- A binary expression evaluates its left operand and then its right operand. An
  operator overload receives those already evaluated values and does not change
  their order. So does a built-in operation: with `a` a fixed array,
  `a == fill(inout a)` compares what `a` held before `fill` wrote it. The text or
  storage such a value refers to is read once the last operand is evaluated: by
  `+` on text, where a chain `a + b + c` is one operation, a comparison, `in` on
  a map, and each test of a `switch` against its subject. An operand stays
  [borrowed](#capabilities-and-the-one-rule) until then, as an argument a
  `string_view` parameter takes is, so `s + replace(inout s)` is an error. Bind the later operand to a local first.
- An index expression evaluates its operand, then its index, and then finds the
  element: the bounds check, a map's lookup, and the read of a dynamic array's
  storage and length come after the index. An index that grows the dynamic
  array it indexes therefore indexes the array as grown, so
  `xs[add(inout xs)] = 1` writes the element `add` appended. The
  [reborrow](#weakening-and-reborrows) an element takes of a pointer or view it is
  reached through starts where the element is found too, so with `xs: []mut int`
  the index in `xs[bump(xs)]` may write through `xs`. A slice expression
  evaluates its operand and then its bounds in the same way, and reads a `string`
  it slices after them as it does a dynamic array. An operand that
  lies in storage a dynamic array, a map, or a box owns, as `rows[0].cells` does,
  was found in that storage before the index is evaluated, so it is
  [reserved](#weakening-and-reborrows) until the index or bounds are: they may
  read it, and `rows[0].cells[add(inout rows)]` is an error, since growing
  `rows` would free the storage `rows[0].cells` was found in. Bind such an index
  to a local first.
- Array, struct, union, map, and container literal elements are evaluated in
  source order. A named struct literal still uses source order rather than field
  declaration order. A map entry's key is evaluated before its value and enters the
  map after it, so a managed place written as the key stays
  [borrowed](#capabilities-and-the-one-rule) until then:
  `map[string]int{s = replace(inout s)}` is an error. Write `s.clone()` as the key.
- A simple or multiple assignment evaluates all right-hand expressions from left
  to right before evaluating destination place expressions from left to right.
  Writes then occur from left to right, but only after every value and
  destination has been prepared. If a required clone fails, no destination is
  written. This makes swaps well-defined and prevents a failed later clone from
  partially updating an earlier destination; side effects already performed
  while evaluating an earlier right-hand expression, including an explicit
  `move`, are not rolled back. A destination may not lie in storage that an
  earlier destination of the same statement owns apart from its own place: a
  dynamic array's or map's elements, a box's payload, or the place a user
  `operator([])` returns. That write drops the storage the later destination
  was prepared in, so `d, d[1] = other, 9;` is an error, while `a, a[i] = b, 9;`
  writes the element of the fixed array `a` holds after its first write. Two
  indices are taken as the same unless both are constants that differ and the
  index is built in; a user `operator([])` may return one place for different
  arguments. Inserting a key with `m[key] = elem` may move every entry of `m`,
  so `m[k], m[j].n = elem, 9;` is an error too. A place an `inout` result names
  stays borrowed from when its destination is prepared until it is written. A
  destination that lies in such storage is [reserved](#weakening-and-reborrows)
  from when it is prepared until it is written, against what runs a program's
  code meanwhile: the indices of the destinations after it, and an earlier
  write's `operator([]=)` or `drop` hook. So `xs[0], ys[add(inout xs)] = 4, 5;`
  is an error, since growing `xs` would free the storage `xs[0]` was prepared
  in. The other writes themselves are no such code, so
  `xs[i], xs[j] = xs[j], xs[i];` swaps two elements.
- A compound assignment evaluates its destination place once, then evaluates the
  right operand, then performs the operation and write. A destination that lies
  in storage a dynamic array, a map, or a box owns is reserved while the right
  operand is evaluated, as an indexed operand is while its index is, so
  `xs[0] += add(inout xs)` is an error. A place an
  [`inout` result](#inout-results) names is found by its call, made once, and
  stays borrowed from then until it is written: with `grid[0]` a user
  `operator([])` that returns `inout`, `grid[0] += grid.grow()` is an error.
  One that [falls back](#operator-declarations) to its binary operator assigns
  the operator's result, as `a = a + b` does: the old value is dropped, and
  the destination [retains](#retaining-a-borrow) what the result borrows.
- A return expression is evaluated completely before it is moved into result
  storage.

Temporaries created by a complete expression are destroyed at its end in reverse
order of completed initialization, except those a local's value
[extends](#temporaries-and-procedure-boundaries) to the end of its block.
Short-circuiting and conditional expressions evaluate only the selected
operands, as described by their individual rules. These rules apply equally to
built-in and user-defined operations.

### Operator precedence

Postfix operators bind tightest, then unary operators, then the binary levels
below.

There are seven precedence levels for binary operators and the conditional
expression.

```text
Precedence    Operator
     7           *   *%  /   %   &   &~  <<   >>
     6           +   -   +%  -%  |   ~
     5           ..=    ..<
     4           ==  !=  <   >    <=  >=   in
     3           &&
     2           ||
     1           or_else     if
```

`in` sits at the comparison level because it produces a `bool` and is used where
a comparison would be. A range binds tighter, so `c in 'a' ..= 'z'` tests
[membership in a range](#ranges), and looser than addition, so `0 ..< n + 1`
ends at `n + 1`.

Binary operators of the same precedence associate from left to right. For
instance `x / y * z` is the same as `(x / y) * z`. Levels 4 and 5 are
**non-associative**. `a ..< b ..< c` is a syntax error rather than a nested
range, because a range takes two endpoints and neither grouping means anything.
`a == b == c` and `a < b < c` are syntax errors because they read as a chain of
comparisons and left grouping would compare a `bool` result instead;
`(a == b) == c` compares the result, and `a < b && b < c` is the chain.

**Level 1 is the exception: it associates from right to left.** This is what
makes both of its forms chain the way they read:

```loke
a if c1 else b if c2 else d   // a if c1 else (b if c2 else d)
x or_else y or_else z         // x or_else (y or_else z)
```

The conditional groups as an else-if chain. `or_else` uses the same right
grouping. Its left operand must be a [fallible expression](#typed-fallibility),
and its result is an ordinary value. Left grouping would give the outer
`or_else` an ordinary left operand and make a fallback chain invalid.

The postfix forms (call `()`, index `[]`, slice `[:]`, selector `.`, dereference
`^`, and `or_return`) are not in the table
because they bind tighter than every unary and binary operator. They associate
left to right among themselves. `-x^` is `-(x^)`, `f() or_return + 1` is
`(f() or_return) + 1`, and `a.b().as(.name) or_else c` is `(a.b().as(.name)) or_else c`.
`or_return` is postfix rather than binary: its [failure
operand](#the-failure-operand) is optional and is itself a postfix expression,
so the whole form is one postfix expression. After `or_return`, a token that
begins a primary expression (an identifier, a literal, `.`, `(`, `[`, `{`,
`move`, or `proc`) begins the failure operand; `^` and the unary and binary
operators do not:

```loke
total := count() or_return .io * 2;   // (count() or_return .io) * 2
n     := value() or_return + 1;       // (value() or_return) + 1
size  := (text() or_return).len();    // a member of the success payload
```

A suffix after a bare `or_return` would be read as the failure operand, so a
member of the payload is reached through parentheses, as above. [Other
operators](#other-operators) lists `or_return` alongside the binary forms only
for discoverability.

### Integer operators

For integer values `x` and `y`, quotient `q = x/y` and remainder `r = x%y`
satisfy:

```loke
x = q*y + r   and |r| < |y|;
```

with x/y truncated towards zero (truncated division).

The remainder therefore has the dividend's sign: `-7/2` is `-3` and `-7%2` is
`-1`. There is no floored operator:
[`math.floor_div` and `math.floor_mod`](standard-library.md#coremath) provide the
floored forms.

The exception to these rules is when the dividend x is the most negative value
for the signed integer type of x and the divisor is -1. The quotient does not
fit, so it [overflows](#integer-overflow) and panics; the remainder is 0.

If the divisor is a constant, it must not be zero. If the divisor is zero at
runtime, a runtime panic occurs.

A shift count has no upper limit, and a negative one
[panics](#arithmetic-operators). Shifts are arithmetic for a signed left operand
and logical for an unsigned one, behaving as `n` repeated one-bit shifts. So
`x<<1` equals `x*2` whenever that product fits, and `x>>1` equals `x/2`
truncated toward negative infinity. A left shift of a signed value [never
panics](#integer-overflow): bits shifted out are discarded, the sign bit
included.

A shift count that is equal to or greater than the width of the left operand has
defined behavior. It is the limit of the repeated one-bit shift:

- `x << y` is `0` once `y >= 8*size_of(x)`, for both signed and unsigned `x`.
- `x >> y` is `0` once `y >= 8*size_of(x)` for unsigned `x` or non-negative
  signed `x`, and `-1` for negative signed `x`, because an arithmetic shift
  replicates the sign bit.

```loke
u: u32 = 1;
i: i32 = -1;
assert(u >> 32 == 0);
assert(i >> 32 == -1); // arithmetic shift saturates at the sign bit
assert(i << 32 == 0);
```

This differs from C, where such a shift count is undefined behavior.

#### Integer overflow

Every signed integer uses two's-complement representation. For every integer
type, and for `rune`, binary `+`, `-`, `*`, `/`, and unary `-` **panic** when
the mathematical result does not fit the type: `i32(2147483647) + one`,
`u32(3) - u32(5)`, and `MIN / -1` all stop the program, at every optimization
level. Unsigned `/` never overflows, and unsigned unary `-` succeeds only for
zero. Where the operation is evaluated at compile time, a constant expression or
[compile-time evaluation](#compile-time-procedure-evaluation), the same overflow
is a compilation diagnostic instead. An unfixed constant is exact and never
overflows; it is checked when it converts to a type.

The **wrapping operators** `+%`, `-%`, and `*%` keep the low `n` bits of the
mathematical result, where `n` is the type's bit width: arithmetic modulo `2^n`,
read back in two's complement for a signed type. They are for hashing,
checksums, random number generators, and other arithmetic that is modular by
design, and they never panic. They apply to integer types and integer [SIMD
lanes](#lane-wise-operators); a rune or a float has no wrapping form. Each has a
compound assignment, `+%=`, `-%=`, and `*%=`. Two unfixed constants stay exact,
as they do for `+`.

```loke
count: i32 = 2147483647;
wrapped := count +% 1;                   // -2147483648: wrap is asked for
none := math.checked_add(count, 1);      // .none
count += 1;                              // panics: signed integer overflow
used: u32 = 5;
left := u32(3) - used;                   // panics: unsigned integer overflow
hash = (hash ~ u64(byte)) *% FNV_PRIME;  // FNV-1a's step, modulo 2^64
LIMIT :: i8(127) + 1;                    // ERROR: the result 128 does not fit `i8`
```

These operations stay modular: `<<`, which keeps the low bits; `%`, which cannot
overflow (`MIN % -1` is 0); atomic `add` and `sub`, which keep the hardware
read-modify-write; and [`math.wrap`](#type-conversion). [SIMD
lanes](#lane-wise-operators) follow the scalar rule. On the path that continues
past a checked operation it did not overflow, so the optimizer may assume that
result is in range.

[`core:math`](standard-library.md#coremath) provides the same policies as
procedures, for generic code and procedure values.

### Floating-point operators

For floating-point types:

- +x is the same as x
- -x is the negation of x

Floating-point division by zero follows IEEE-754 and does not panic: a non-zero
dividend produces `+Inf` or `-Inf` according to the signs of the operands, and
`0.0/0.0` produces a NaN. Integer division by zero panics.

Arithmetic rounds to nearest, ties to even, keeps subnormal operands and
results rather than flushing them to zero, and handles every floating-point
exception without stopping. A program runs in that environment on its main
thread and on every thread it starts, and Loke has no operation that changes
it. A procedure Loke defines with a [foreign calling
convention](#calling-conventions), such as an [export](#export) or a callback
handed to C, may be called from foreign code in another environment: it then
establishes Loke's for its body and restores its caller's rounding mode,
treatment of subnormals, and exception handling when it returns. So do the
entries a build provides its host: the provider initializer, and the
thread-local cleanup a thread detach runs. Which
exception flags are raised afterwards is unspecified. Foreign code that Loke
calls and that changes any of these must restore them before it returns to
Loke; floating-point results computed in another environment are
unspecified.

Floating-point operations are not contracted or reassociated. Each operation the
source writes is evaluated and rounded on its own, so `a*b + c` is a
multiplication then an addition, never a fused multiply-add whose result could
differ. A fused multiply-add, which rounds once, is written `math.fma(a, b, c)`
([`core:math`](standard-library.md#coremath)).

Which NaN an operation with a NaN result gives, its sign and payload, is
unspecified, and two evaluations of one expression can give different ones,
at another optimization or [CPU level](compiler-guide.md#cpu-levels), at
compile time, or after the optimizer swaps the operands of `+` or `*`. Every
other result, signed zeros and infinities included, is determined by the rules
above.

Copying, moving, passing, and returning a float are not operations: they keep
its encoding, a NaN's sign and payload and a signalling NaN's signalling bit
included. A conversion such as `f64(x)` is an operation.

# 6. Statements & Control Flow

*Grammar: [Statements](grammar.md#statements), [Control
flow](grammar.md#control-flow), [Switch](grammar.md#switch).*

## Assignment statements

An assignment statement writes a new value to a storage location, and one
statement can assign several:

```loke
x: int = 123;        // declares `x` and assigns a value to it
x = 637;
a, b := 1, "hello";  // declares both, and infers their types
b, a = "bye", 5;
```

`:=` consists of the two tokens `:` and `=`, so `x: = 123;` and `x := 123;` are the
same declaration, taking the initializer's default type.

Assignment has value semantics and is one of the contexts the [ownership
rule](#value-semantics-and-the-ownership-rule) covers: assigning a place
[clones](#standard-customization-procedures) it, so the destination is
independent of the source, while `string` and `Shared(T)` share their storage
and a pointer, slice, or view still refers to what it did.

```loke
a := [dynamic]int{1, 2, 3};
b := a; // independent clone: modifying `b` does not modify `a`
b[0] = 99;
assert(a[0] == 1);
```

`move(value)` transfers ownership without a copy. The operation writes the inert
zero representation to the lexical source and marks it dead until a later full
assignment. It cannot target [static-duration storage](#storage-modifiers); use
[`exchange`](#exchange) when the source must remain live with a replacement.

```loke
c := move(a); // transfers the allocation; `a` is now dead
a = [dynamic]int{7, 8}; // a full assignment revives `a`
```

A clone made by copy initialization or assignment allocates from the destination
variable's **declaration allocation policy**: its `via` expression, or
`mem.default_allocator()` when no `via` was written. The policy belongs to the
declaration, not to the value it holds, so it is the same whether the
destination is live or dead, and after a move or drop. Assigning to a field or
element uses the policy of the variable it belongs to. Moving an owner into a
variable transfers the owner's bound allocator instead, and so does a [last-use
transfer](#last-use-transfer). An incoming owner whose initializer transfers its
allocation does not evaluate the destination's `via` expression; that policy
remains available to a later copy into the variable.

On failure, the compiler invokes that allocator's [failure
policy](#allocation-failure) and leaves a previously live destination unchanged.
A `string` or `Shared(T)` copy shares storage instead of allocating and keeps
that allocation's allocator, so those types select their allocator at
construction and cannot use `via`.

### Exchange

`exchange(inout destination, replacement)` replaces a definitely live value and
returns its previous value without cloning:

```loke
previous := exchange(inout current, {});
```

The destination must be a definitely live variable or addressable place. Its
type supplies the context for `replacement`. The destination place is evaluated
once, then the replacement is evaluated completely. If that fails or panics, the
destination remains unchanged. Otherwise the old value is returned and the
replacement is installed without an observable dead state.

The replacement may read the destination, and a borrow of the destination it
uses for the last time is done before the old value is taken out:

```loke
x := 1;
p := &x;
previous := exchange(inout x, p^ + 1);  // OK: `p` is not used again
```

A destination that lies in storage a dynamic array, a map, or a box owns is
reserved while the replacement is evaluated, as a compound assignment's is while
its right operand is ([Evaluation order](#evaluation-order)), so
`exchange(inout xs[0], add(inout xs))` is an error. A place an
[`inout` result](#inout-results) names stays borrowed from when the destination
is evaluated until the replacement is installed. The replacement is stored as an
assignment stores it, so a destination reached through a pointer
[retains](#retaining-a-borrow) what the replacement borrows.

A managed place used as `replacement` is rejected, since nothing is cloned: an
owning variable must use `move(source)` to transfer ownership, and any other
place spells its copy, `place.clone()`. The result follows ordinary ownership rules, including temporary
cleanup if ignored.

To make two elements of a mutable slice trade places, use
[`values.swap`](standard-library.md#swapping-elements), which also works for element types
`exchange` cannot handle.

`exchange` is permitted for lexical and static-duration destinations. It is the
only operation that can move the current value out of file-scope, `static`, or
`thread_local` storage, because it simultaneously leaves a completed live
replacement. Like any `inout` operation, it is rejected while an incompatible
borrow of the destination is live. It is not an atomic memory operation and
provides no inter-thread synchronization; concurrent code uses `Atomic(T)` or a
lock.

```loke
cache: Cache; // file-scope, always live

take_cache :: proc() -> Cache {
	return exchange(inout cache, {}); // `cache` remains a live zero value
}

clear_cache :: proc() {
	cache = {}; // drops the old value and installs a live zero value
}
```

## Control flow statements

### for statement

The language has two loop statements. `for` repeats according to control
expressions, while `foreach` consumes an iterable.

#### Basic `for` loop

A three-part header is `for (initial; condition; post)`: the initial statement
runs once, the condition before each iteration, and the post statement after
each iteration. A false condition ends the loop. The initial and post statements
are optional; both separators remain. An omitted condition is true, so
`for (;;) {}` loops indefinitely.

```loke
for (i := 0; i < 10; i += 1) {
	fmt.println(i);
}
```

`for (condition)` is the condition-only form. A whole condition of
`name in expression` requires another pair of parentheses; use `foreach` to
iterate instead:

```loke
for (key in counts) { }     // ERROR: iterate with `foreach (key in counts)`
for ((key in counts)) { }   // repeat while `key` is a member
```

This restriction applies only to the whole condition-only `for` header.
`for (key in counts && ready)`, membership in a three-part header, and
`switch (key in counts)` use ordinary expression syntax.

### foreach statement

`foreach` binds each value produced by an iterable.

An integer range is iterable, so the [basic `for` loop](#basic-for-loop) above
can also be written as

```loke
foreach (i in 0..<10) {
	fmt.println(i);
}
// or
foreach (i in 0..=9) {
	fmt.println(i);
}
```

The built-in iterable types include strings, arrays, slices, dynamic arrays,
maps, and integer ranges:

```loke
some_string := "Hello, 世界";
foreach (character in some_string) {
	fmt.println(character);       // a rune: string iteration yields code points
}

some_dynamic_array := [dynamic]int{1, 4, 9};
foreach (value in some_dynamic_array) {
	fmt.println(value);
}

some_map := map[string]int{"A" = 1, "C" = 9, "B" = 4};
foreach (key, value in some_map) {   // the map's element is `{key, value}`
	fmt.println(key, value);
}
```

Every binding list names the fields of one [`Element`](#element-bindings), so a
second binding exists only when the element is a two-field record. An index, a
key, or an offset comes from an [adapter or a container
view](#iteration-adapters): an ordinary borrowed value the loop iterates, never
extra header syntax:

```loke
foreach (character, ordinal in some_string.indexed()) {
	fmt.println(ordinal, character);
}
foreach (character, offset in some_string.rune_offsets()) {
	fmt.println(offset, character);
}
foreach (value, index in some_dynamic_array.indexed()) {
	fmt.println(index, value);
}
foreach (value in some_map.values()) {   // values alone, no entry record
	fmt.println(value);
}
```

What a binding receives (a borrow, a mutable place written `&mut value`, or an
owned element) is decided by the header alone, under the [traversal
modes](#traversal-modes):

```loke
foreach (&mut value in some_dynamic_array) { value += 1; }   // mutable: the root must be writable
foreach (key, &mut value in some_map) { value += 1; }        // map keys stay immutable
```

Evaluating a place or borrow carrier establishes an iterator loan, immutable for
a borrowing traversal and exclusive for a mutable one. It lasts while the
traversal, an element binding, or anything taken from one is still used, so
competing access to or invalidation of the iterable from inside the loop is
checked by the ordinary one rule, `break` included. Value-only iteration such as
an integer range needs no loan.

#### Static `foreach` expansion

A `foreach` whose bindings carry `$` is a compile-time expansion rather than a
runtime loop:

```loke
print_record :: proc(value: ^$T) {
	foreach ($field, $index in fields_of(T).indexed()) {
		fmt.println(index, field.name, field.get(value));
	}
}
```

The iterable must be finite and compile-time known, and must produce
compile-time values. Fixed arrays, compile-time arrays and slices,
`Enum.values()`, ranges, and reflection descriptor arrays qualify. `indexed()`
and `reversed()` remain usable. The body is specialized once per element and
runs in iterable order, allowing a different static type in each expansion.

Every binding uses `$`; mixing runtime and compile-time bindings in one header
is an error. Static bindings are immutable and cannot use `&`. The body is
parsed once but checked after substitution, and an empty iterable instantiates
no body. Diagnostics inside an expansion must show the element and its source
descriptor or index.

`break` and `continue` cannot target a static expansion. One outside every
[`when`](#when-statement) of the body is an error whatever the iterable holds.
One in a `when` branch is an error in each expansion that selects the branch,
and so in none over an empty iterable. Ordinary runtime loops inside its body
may use them normally. Static `foreach` is a statement inside a procedure; it
does not synthesize identifiers or declarations at file scope, and does not
expose tokens or an abstract syntax tree to compile-time code.

#### Reverse iteration

Reverse traversal is the ordinary [`reversed()` adapter](#iteration-adapters)
rather than control-flow syntax:

```loke
array := [?]int { 10, 20, 30, 40, 50 };

foreach (x in array.reversed()) {
	fmt.println(x); // 50 40 30 20 10
}
```

A map does not reverse, because its [iteration order](#maps) is unspecified. To
walk text backwards, use `text.to_runes()` and reverse that sequence.

### if statement

`if` has a parenthesized condition and braced branches. An optional initial
statement runs before the condition, separated by `;`. Its variables are scoped
to the entire `if`, including `else if` and `else` branches:

```loke
if (x := next_value(); x < 0) {
	fmt.println("x is negative");
} else if (x == 0) {
	fmt.println("x is zero");
} else {
	fmt.println("x is positive");
}
```

### switch statement

A switch statement selects a case by comparing its required subject expression
with case values. It may include an initialization statement before the subject,
separated by a semicolon. The default case is written `default:`; `case:` with
no value is the same case.

```loke
switch (os := LOKE_OS; os) {
case .Windows:
	fmt.println("Windows");
case .Linux, .Darwin:
	fmt.println("Unix-like");
}
```

Only the selected case runs, so no `break` is needed at the end of a case. Case
values need not be integers or constants.

Switch cases are evaluated from top to bottom, stopping when a case succeeds,
and a case's values from left to right, stopping at the first that matches. For
example:

```loke
switch (i) {
case 0:
case limit(), other():
default:
}
```

`limit()` is not called if `i == 0`, and `other()` is not called if `i == 0` or
`i == limit()`.

The header is an initialization statement and a subject, and binds nothing:
`switch (x in set)` switches on the boolean membership test. A switch over a
[union](#inspecting-a-union) matches variants instead of comparing values, and
each case binds what it matches. This
keeps unrelated payload names and types out of the other branches:

```loke
switch (token) {
case .number(value): use_number(value);
case .word(text):    use_word(text);
case .end:
}
```

A case may also list a range, written with the `..<` and `..=` spelling of a
[range literal](#range-literals) but matched as syntax rather than built as a
value:

```loke
switch (c) {
case 'A'..='Z', 'a'..='z', '0'..='9':
	fmt.println("c is alphanumeric");
default:
}
```

#### Exhaustive switch

Every switch selects a case. An enum or union switch must list every variant or
include `default:`; a switch over any other type must include `default:`,
whatever values its cases list. An empty default explicitly ignores the
remaining values. Since a case always runs, no trailing return is needed if
every case terminates:

```loke
Direction :: enum { North, East, South, West }

degrees :: proc(d: Direction) -> int {
	switch (d) {
	case .North: return 0;
	case .East:  return 90;
	case .South: return 180;
	case .West:  return 270;
	}
}
```

A normally completing case continues after the switch; `break`
[passes through](#break-statement) an enclosing switch. For union patterns, see
[Inspecting a union](#inspecting-a-union).

A switch over an enum that declares its own `==` inherently, or over a
[distinct type](#distinct-types) that compares by it, always needs `default:`.
That operator [compares the cases](#comparison-operators), so it may match none
of them, whichever members they name.

Unknown external integers must pass through
[`Enum.from_int`](#integer-conversion) before switching over the validated enum.
They are not extra variants requiring a default.

### Conditional patterns

`if` and `for` take one switch case as their header, `case Pattern = subject`.
The pattern is anything a [switch](#switch-statement) case may write, usually a
variant with its binding. The `if` form runs its block when the subject matches,
with the binding in scope there and nowhere else, and its `else` otherwise:

```loke
if (case .some(entry) = table.find(key)) {
	use(entry);
} else {
	report_missing(key);
}
```

The `for` form evaluates the subject once per step and runs its block while the
subject matches; the first value that does not match ends the loop. That is a
stream read to its end, with `or_return` handling a failure in the ordinary way:

```loke
for (case .some(entry) = reader.next() or_return) {
	use(entry);
}
continue_after_stream();
```

Each form means exactly the switch it abbreviates: `if (case P = e) A else B` is
`switch (e) { case P: A  default: B }`, and `for (case P = e) A` is
`for (;;) { switch (e) { case P: A  default: break; } }`. Ownership, binding,
and lifetime are therefore the switch's: over a temporary the payload is the
step's own and drops when the step ends, and over a place it is borrowed, so a
borrowed entry expires before the next evaluation. `break` and `continue` in the
block act on the loop. The header has no initialization statement and names one
case, patterns do not nest, and a failure is not converted.

### defer statement

A defer statement defers the execution of a statement until the end of the scope
it is in. It is registered when execution reaches the `defer` statement and
participates in the unified LIFO scope-exit ordering described under [Managed
values and storage](#managed-values-and-storage).

Deferred code may not transfer control out of the deferred statement. `return`
and `or_return` are invalid there. `break` or `continue` may target only a loop
wholly inside the deferred statement. A deferred statement may not contain
another `defer` or `errdefer`, or a [`spawn`](#spawn-statements).

This program prints 4, then 234:

```loke
package main;

import "core:fmt";

main :: proc() {
	x := 123;
	defer fmt.println(x);
	{
		defer x = 4;
		x = 2;
	}
	fmt.println(x);

	x = 234;
}
```

`defer` accepts a block or an `if` statement. In
`defer if (failed) { rollback(); }`, the condition is evaluated when cleanup
runs, not when registered; it is equivalent to
`defer { if (failed) { rollback(); } }`.

`errdefer` is a `defer` that runs only when the procedure leaves with its
failure variant, whether by `or_return` or by a `return` whose value has the
failure tag, so `return .err(e)` and `return saved_outcome` behave alike. It
requires a result that is a [fallible union](#typed-fallibility) and
takes `defer`'s restrictions. It is registered and ordered as a `defer` is; a
scope left any other way (its end, `break`, `continue`, or a `return` of the
success variant) discards it. It undoes incomplete work, which needs no flag:

```loke
add_user :: proc(db: inout Db, user: User) -> Status(Db_Error) {
	db.users.append(user);
	errdefer _ = db.users.pop();   // undo the append if a later step fails
	db.index.insert(user.name) or_return;
	db.log.write(user) or_return .io;
}
```

Under the `unwind` [panic strategy](#panics-and-unwinding) a pending `errdefer`
also runs during unwinding, since a panic leaves the work as incomplete as a
failure return does; under `abort` nothing runs. An `errdefer` stops being
pending once the scope-exit walk passes its place, whether it ran or was
discarded, so a panic raised by an older cleanup after a success return does not
run it. The error is not bound: the deferred statement reads locals like any
other.

Under `unwind`, a statement that may panic is a path to every pending `defer` and
`errdefer`, so what they read must be live there as well as at each exit:

```loke
x: int;
defer fmt.println(x);
x = next();             // ERROR: a panic in `next` runs the `defer` before `x` has a value
```

A deferred operation that returns a `Result` must handle that result within the
deferred action. It cannot propagate failure with `or_return`:

```loke
read_file :: proc() -> Status(io.Error) {
	file := fs.open_read("my_file.txt") or_return;
	defer {
		switch (file.close()) {
		case .ok:
		case .err(error): fmt.eprintln("close failed:", error);
		}
	}
	// Use `file` here.
}
```

`file` is a managed local, so its `drop` closes any still-live handle on scope
exit. The explicit close above observes a close failure; reporting that failure
does not replace the procedure's return value.

A result is anonymous, so there is no result local for a `defer` to reach, and
the deferred statement runs after the return expression has been evaluated, so
mutating what it named changes nothing the caller sees:

```loke
snapshot :: proc() -> int {
	n := 123;
	defer {
		n = 456; // Runs after the result is taken; the caller still sees 123.
	}
	return n;
}
```

The result stays live while the deferred statements run, so a deferred statement
may not write, invalidate, or free storage a borrowed result views, nor use a
mutable carrier the result reborrows ([Weakening and
reborrows](#weakening-and-reborrows)).

### when statement

`when` performs structural source selection: its condition decides which source
branch exists and is semantically checked.

- Each condition must be a constant expression because a `when` statement is
  evaluated at compile time.
- Statements within a branch do not create a new scope.
- The compiler checks only the branch belonging to the first true condition; the
  others are discarded after parsing.
- An initial statement is not allowed in a `when` statement.
- `when` statements are allowed at file scope.

The contents of a `when` branch match its location. Inside a procedure, a
selected branch contains ordinary statements. At file scope, it contains
top-level items, so it may conditionally provide imports, foreign declarations,
`impl` blocks, declarations, and [`static_assert`](#static_assertboolean)s, but
not executable expression statements. An assertion in a branch that is not
selected is not checked, exactly as a declaration there is not. In either
location the braces used by `when` do not introduce a scope; the selected
contents behave as if they had appeared directly at the surrounding location.

File-scope conditions and declarations may appear in any order, so a condition is
answered only once what it reads can no longer change. It reads the names it writes
and what they declare: a constant's value, a record's fields, a procedure's signature
and body, every member of a procedure group, in any package. Of a procedure-scope
`when` in a body it reads the selected branch alone, and every branch only while
that `when`'s own condition cannot be answered, as one reading a generic parameter
cannot. A name a declaration binds for itself, a parameter or a local, is that
binding wherever it is in scope and nowhere else: not after its block, and not in
a procedure the declaration calls. It waits for a branch that may declare one of those names,
which includes a branch that may shadow a predeclared name. A condition also reads
the `impl` blocks outside any `when`, which count from the start, and those of a
branch once it is selected: a member it calls on a type or a value, what that
member declares, and the hooks and bounds that decide `is_copyable`. It waits for
a branch, in its package or one it imports, holding an `impl` block that may
declare a member of that name, while it cannot find the member, or cannot look
because the receiver is a local of a procedure it reads. A field is not a member,
so selecting one waits for no block. A declared operator, a `hook(convert)`, and a
type's `iter` and `next` are read and waited for in the same way where an
expression, a `T(x)`, or a `foreach` may use one, which an operand that is a
number, text, or a `bool` rules out. While any such branch holds a lifecycle
hook, `is_copyable` and a bound such as `Cloneable` wait too, and so does a condition
that calls a procedure whose body uses a record or a distinct type, since the hook may
change what the body copies and drops. A condition still waiting when no more branches
can be selected is an error, and selects neither branch.

```loke
when (size_of(string) == 4) { A :: 1; } else { A :: 2; }
when (true) { string :: i32; } // `A` is 1: the first condition reads this `string`

when (size_of(int) == 4) { int :: i32; } // error: its own branch may shadow `int`

S :: struct { x: int }
impl S { size :: proc() -> int { return 1; } }
when (S.size() == 1) { B :: 1; } else { B :: 2; } // `B` is 1
when (S.count() == 1) { impl S { count :: proc() -> int { return 1; } } } // error: its own branch declares `count`
```

```loke
print_architecture :: proc() {
	when (LOKE_ARCH == .Amd64) {
		fmt.println("x86-64");
	} else when (LOKE_ARCH == .Arm64) {
		fmt.println("AArch64");
	} else {
		fmt.println("Unsupported architecture");
	}
}
```

See [Conditional compilation](#conditional-compilation) for built-in constants
that a `when` statement can use.

### Branch statements

#### break statement

`break` exits the innermost enclosing `for` or `foreach`. It takes no operand,
and using it outside a loop is an error. Switches, conditions, and ordinary
blocks are not breakable constructs; a break in a switch case passes through the
switch to the nearest loop.

```loke
for (cond) {
	switch (next_action()) {
	case .stop:
		if (cond) {
			break; // exits the enclosing for loop
		}
	default:
	}
}
```

#### continue statement

`continue` starts the next iteration of the innermost enclosing `for` or
`foreach`. It takes no operand, and using it outside a loop is an error.

# 7. Procedures & Functions

*Grammar: [Procedures](grammar.md#procedures).*

## Procedures

A procedure contains executable code. The `proc` keyword defines a procedure
literal:

```loke
fibonacci :: proc(n: int) -> int {
	if (n < 1) {
		return 0;
	}
	if (n == 1) {
		return 1;
	}
	return fibonacci(n-1) + fibonacci(n-2);
}

fmt.println(fibonacci(3)); // 2
```

**A procedure literal captures only what it names.** It may refer to constants,
types, and file-scope declarations. A local variable or parameter of an
enclosing procedure is reachable only through a [capture
clause](#capture-literals); without one, naming it is an error.

### Capture literals

A procedure literal may list what it captures in a clause between its signature
and its body:

```loke
limit := 5;
less := proc(a, b: int) -> bool capture(limit) {
	return (a < limit) && !(b < limit);
};
slice.sort_by(values, less);

count := 0;
bump := proc() capture(&mut count) { count += 1; };
bump();   // count == 1
```

Each entry is a mode, a name, and optionally `= value`. The short forms capture
the local of the same name:

| Entry | Captures | In the body, the name is |
| --- | --- | --- |
| `limit` | a copy of `limit` | the copy |
| `&limit` | a read-only borrow of `limit` | `limit` itself, read-only |
| `&mut count` | a writable borrow of `count` | `count` itself, writable |
| `move(buffer)` | `buffer`'s value, ending `buffer` | the owned value |
| `n = items.len()` | a copy of any value | the copy |
| `&cfg = self.config` | a read-only borrow of any place | that place |
| `&mut slot = a[i]` | a writable borrow of any place | that place |

- A copy is taken as a binding takes one: a managed value is cloned, unless this
  is the place's last use, which transfers it as [Last-use
  transfer](#last-use-transfer) describes.
- A borrow's value must be a place, as `&` requires. `move(name)` names a local
  and ends it, as `move` does.
- A captured path is named: `capture(self.limit)` is an error, written
  `limit = self.limit`.
- The values are evaluated once, left to right, where the literal is evaluated,
  so `a[i]` uses `i` as it was then.
- A name is captured once, and no capture shares a name with a parameter. In the
  body the name is the capture, so no local declared there may take it. `_`
  binds nothing, so it names no capture.
- In the body, a borrowed capture is read as the place, with no `^`, and `&name`
  is that place's address.
- The body may read every capture and write through a `&mut` one. It may not
  assign a copied capture or move one out; capturing the local with `&mut`
  writes the local instead.

**Its type.** A capture literal creates a record with one field per capture, in
clause order, and a `call` method with plain `self` and the literal's parameters
and result. Each literal has a distinct type, as does each generic
instantiation, following the [body-local
type](#methods-and-implementation-blocks) rules. The value is
[callable](#calling-a-value) and can be passed to generic APIs through
[`Callable`](standard-library.md#standard-interface-catalogue):

```loke
apply :: proc(value: int, f: $C) -> int where Callable(C, proc(n: int) -> int) {
	return f(value);
}

offset := 3;
add := proc(n: int) -> int capture(offset) { return n + offset; };
apply(4, add);           // 7
Add :: type_of(add);     // names it in the same body
```

No signature can name this type, so it cannot be returned or stored in a
file-scope type. A [`dyn proc` view](#borrowed-callable-views) can be stored and
passed where only the signature matters. Copyability follows the fields: moving
a move-only value into a capture makes the callable move-only.

Captures are inaccessible to external field selection and reflection. The type
has no `==` or printed form, so no printer can view it.

**Borrows.** A literal with a borrowed capture carries that borrow and is
checked as a record holding a `^T` or `^mut T` is ([Values that contain
borrows](#values-that-contain-borrows)): it cannot outlive the captured root,
and the root may not be written, moved, or dropped while the literal is live.

```loke
less := proc(a, b: int) -> bool capture(&limit) { return a < limit && b < limit; };
limit += 1;   // ERROR: `limit` is borrowed by `less`, which is used below
slice.sort_by(values, less);
```

A `&mut` capture is storage reached through a `^mut` the call received, so
storing an argument's borrow in it needs `@(escape=stored)` on that parameter,
as for any destination under [Retaining a borrow](#retaining-a-borrow):

```loke
collect :: proc(@(escape=stored) nodes: []^Node, f: $C)
	where Callable(C, proc(@(escape=stored) node: ^Node)) {
	foreach (node in nodes) { f(node); }
}

found: [dynamic]^Node = {};
collect(nodes, proc(@(escape=stored) node: ^Node) capture(&mut found) { found.append(node); });
```

A capture literal is a runtime value. It is declared with `:=`, never `::`; it
appears only in a procedure body; and it has no calling convention.
[Compile-time evaluation](#compile-time-procedure-evaluation) may make and call
one, but no constant holds one. A literal without a clause captures nothing and
is an ordinary procedure value.

### Parameters

A procedure can have zero or more parameters. Consecutive parameters can share
one type annotation, so `x: int, y: int` can be written as `x, y: int`:

```loke
multiply :: proc(x, y: int) -> int {
	return x * y;
}
fmt.println(multiply(137, 432));
```

#### Parameter semantics and ABI lowering

Procedures use the `loke` calling convention by default. Its machine-level
parameter and result classification is deterministic for each target ABI and
does not change the source-level modes below.

The source-level parameter mode is decided before ABI lowering:

| Parameter form | Source-level meaning |
| --- | --- |
| `value: T` | Immutable value; no ownership transfer. Its own storage is borrowed only for the call |
| `value: []T` | Immutable borrowed view with read-only elements |
| `value: []mut T` | Immutable borrowed view whose elements may be modified |
| `value: ^T` | Read-only pointer; the caller writes `&` |
| `self: ^` | Read-only pointer to the caller's value, addressed implicitly (see [Receiver forms](#receiver-forms)) |
| `value: inout T` | Exclusive mutable borrow of the caller's variable |
| `value: move T` | Ownership transfer from caller to callee |

A `value: T` parameter is a value for every `T`; its machine representation
never makes it `inout`. Borrows of its own bytes or owned backing storage, such
as a `string`'s characters or a dynamic array's elements, end with the call and
cannot be returned or retained. A borrow the value already contains, such as a
slice field, keeps the provenance of the storage it refers to; see [Values that
contain borrows](#values-that-contain-borrows).

The implementation need not copy the argument. A managed owner is shared with
the caller for the call, cloning nothing and transferring nothing, and the
caller's argument stays borrowed until the call returns, so the difference
cannot be observed.

To return a view of an ordinary argument's own storage, a procedure must accept
a view (`[]T`, `string_view`) or a pointer (`^T` or a `self: ^` receiver).
[Procedure result contracts](#procedure-result-contracts) describe which storage
the result may borrow.

Returning such a borrowed parameter by value performs a logical clone, since the
callee owns nothing to move out: a mutable owner clones into
`mem.default_allocator()` unless the procedure constructs the result with
another allocator, while `string` and `Shared(T)` retain their shared
allocation. Returning a borrowed value whose clone is disabled is a compile-time
error. Returning a managed local, temporary, or `move` parameter instead
transfers ownership without cloning, and so does returning a
[construction](#returned-constructions) that takes one as an operand. A
procedure needing allocator-controlled
result storage takes an allocator parameter and constructs against it.

An ordinary parameter borrows its argument:

```loke
sum :: proc(values: [dynamic]int) -> int {
	// `values` is a read-only borrow; no array copy is made.
	result := 0;
	foreach (value in values) {
		result += value;
	}
	return result;
}
```

`sum(values)` borrows the argument; [copying a value parameter to a
local](#local-copies-of-parameters) clones it. To share a value explicitly, use
a pointer or `Shared(T)`.

Use `inout` for a mutable borrow and `move` when a procedure must take
ownership:

```loke
sort_in_place :: proc(values: inout [dynamic]int) {
	values.sort();
}

process_owned :: proc(values: move [dynamic]int) {
	values.sort();
	consume(move(values));
}

sort_in_place(inout numbers);
process_owned(move(numbers));
```

**Argument modes must be written at the call site.** An `inout` parameter
requires `inout expr`; a place passed to a `move` parameter requires
`move(expr)`. Omitting the marker is an error naming the parameter and required
mode. An `inout` marker on any other argument is an error too, including an
argument to a variadic pack, which receives a copy.

**An `inout` argument has exactly the parameter's type.** The callee writes the
caller's variable itself, so no conversion may stand between them: a
`[dynamic]T` does not bind `inout []T`, a scalar does not bind
`inout Simd(T, N)`, and a `^mut T` variable does not bind `inout ^T`, through
which the callee could store a read-only pointer.

**A temporary needs no `move` marker.** It already owns its value, and
transferring it leaves no named source dead. This is also the rule for
[`unsafe.forget`](#unsafeforget) and [built-in insertion](#container-insertion):

```loke
connections.append(connect("a.example"));   // a temporary: no marker
c := connect("b.example");
connections.append(move(c));                // a place: written out, `c` is dead after the call
```

Ownership also affects overload selection. A `move` parameter accepts a
temporary or `move(expr)`, but not an unmarked place. An ordinary value
parameter can borrow those same owning arguments. When viable candidates have
identical conversion ranks, [tie-breaker
1](#operator-lookup-and-overload-resolution) prefers the consuming member:
`values.append(move(f))` and `values.append(make_token())` select it, while
`values.append(token)` selects the ordinary member. [Consuming
receivers](#methods-and-abstractions) follow the same rule:
`move(value).method()` and `make_value().method()` prefer a consuming member,
while `value.method()` cannot select one.

`move(x)` is an [expression](#assignment-statements) that transfers `x` and
marks it dead. It may be used in assignments, returns, arguments, and consuming
method calls such as `move(value).method()`. It cannot target static-duration
storage.

`inout x` is a parameter-mode marker, not a value expression. It appears on
arguments and `inout` results. Method syntax supplies it implicitly for a
`self: inout` receiver, so `numbers.sort()` needs no extra marker. Other mutable
arguments must write `inout` explicitly. See [Borrows and
lifetimes](#borrows-and-lifetimes).

Machine-level argument passing does not grant extra ownership, mutation, or
lifetime rights. A foreign procedure follows its declared foreign ABI.

#### Local copies of parameters

An immutable parameter can be copied into a mutable local with a different name,
subject to the type's ordinary copy rules. Modifying the local binding does not
modify the caller's binding. An `inout` parameter instead permits modifying the
caller's variable directly.

```loke
countdown :: proc(from: int) {
	remaining := from; // mutable local copy; `from` remains immutable
	for (remaining > 0) {
		fmt.println(remaining);
		remaining -= 1;
	}
}
```

#### Variadic parameters

A variadic procedure accepts a variable number of arguments. The variadic
parameter is the last one, in a procedure type as in a declaration;
`proc(nums: ..int, tail: int)` is an error.

```loke
sum :: proc(nums: ..int) -> int {
	result := 0;
	foreach (n in nums) {
		result += n;
	}
	return result;
}
fmt.println(sum());              // 0
fmt.println(sum(1, 2));          // 3
fmt.println(sum(1, 2, 3, 4, 5)); // 15

odds := []int{1, 3, 5};
fmt.println(sum(..odds));        // 9, passing a slice as varargs
```

The pack is a temporary of the complete call expression, as is anything an
argument creates for it, so neither outlives that expression. At any escape
level, neither the pack nor a borrow of an element in it may reach the result or
storage that outlives the call: keeping one is an error where it is kept, and a
result that may borrow one is an error at the parameter. What the elements hold
is bounded by the parameter's [escape level](#escape-levels), as for a
`value: T` parameter, so a pack takes `@(escape=<level>)` only when its element
type reaches a borrow.

```loke
first :: proc(lists: ..[]int) -> []int { return lists[0]; } // what an element holds: allowed
all :: proc(nums: ..int) -> []int { return nums; } // error: the pack lives only for the call
```

A pack lives on the stack, except a large `..^T` one (below). A lone spread
passes its own slice and copies nothing, so `sum(..odds)` has no limit. A spread
among other operands is copied into a pack sized when the call runs, and one
whose elements would take more than 256 KiB panics instead of being built, where
an element of no size counts as one byte if its type has a `hook(copy)` or a
`hook(drop)`.

A `..dyn I` parameter, whose element is a read-only
[`dyn` view](#borrowed-dynamic-interface-values) other than a `dyn proc`, also
takes values whose types satisfy `I`. Each such argument converts
implicitly to a view of itself, borrowed where it is or from a temporary holding
it. Nothing is copied, so a move-only place stays usable after the call. The one
exception is an [`inout` result](#inout-results), or a part of one, whose type
has no copy or drop to run, such as a number or a record of them: it is read
where it is written and a copy is viewed, so its borrow ends there. Any other
`inout` result stays borrowed until the call returns, as one given to a
`value: T` parameter does. An untyped constant converts at its default type. An argument
that is already a `dyn I`, or converts to one as a `dyn mut I` or a view of a
composing interface does, is passed as it is rather than viewed again. A spread
must already be a `[]dyn I`. The conversion applies only to the elements of such
a pack; a `dyn` local, an ordinary `dyn` parameter, and a `..dyn mut I` element
take an explicit `(dyn I)(&value)`.

```loke
Area :: interface($Self: type) {
	slot area: proc(self: ^) -> f64;
}
Square :: struct { side: f64 }
impl Square { area :: proc(self) -> f64 { return self.side * self.side; } }

total_area :: proc(shapes: ..dyn Area) -> f64 {
	sum := 0.0;
	foreach (shape in shapes) {
		sum += shape.area();
	}
	return sum;
}

small := Square{2};
fmt.println(total_area(small, Square{3})); // 13.0: `small` and the temporary are viewed
```

A `..^T` parameter, whose element is a read-only pointer, lends what is
written at the call instead of copying it. An argument of type `T` converts
implicitly to a borrow of itself, where it is or from a temporary holding it; an
unfixed constant takes type `T` first, and a named constant is borrowed in its
read-only storage. An argument that is already a `^T` is passed as it is. A
spread of a `[]T`, or of a `[N]T` or `[dynamic]T` it views, lends each of its
elements in a pack sized when the call runs; a `[]^T` spread is passed as it
is. A `..^T` pack whose pointers would take more than 256 KiB is allocated from
the default provider instead of the stack and released when the call returns,
so, as with a lone spread into a `..T` pack, a spread has no limit. The callee receives the pack as a `[]^T`, and the borrows follow the rules of
any pointer, and one of a temporary ends with the call's statement.

The pack lends its values only for the call, at any escape level: as for the
pack itself, neither a pointer in it nor a borrow of a value it lends may reach
the result or storage that outlives the call. The parameter's escape level
bounds what the lent values hold, so a call that may keep a copy of a value, and
what the copy borrows, declares the pack `@(escape=stored)`. A generic `..^$T` infers `T`
only from arguments already a `^T`.

```loke
Item :: struct { id: int, name: string }
total :: proc(items: ..^Item) -> int {
	sum := 0;
	foreach (item in items) {
		sum += item^.id;
	}
	return sum;
}

a := Item{1, "a"};
list := []Item{a, Item{2, "b"}};
fmt.println(total(a, Item{3, "c"}), total(..list)); // 4 3: nothing is copied

Shelf :: struct { names: [dynamic]string }
shelve :: proc(shelf: inout Shelf, @(escape=stored) items: ..^Item) {
	foreach (item in items) {
		shelf.names.append(item^.name); // what a value holds: allowed
	}
}
latest :: proc(items: ..^Item) -> ^Item { return items[0]; } // error: lends `items` only for the call
```

`..` before a union is a [union argument expansion](#union-argument-expansion)
instead, which passes the active variant's payload to the parameter its label
names.

#### One result

A procedure returns at most one value. `Results` is one `Result_Type`, never a
list, and the result is anonymous: there is no name to fill in and no result
local to assign. A procedure with a result must `return expression;` on every
path that leaves it; a bare `return;` there is an error, except where the
result's success carries nothing or `Unit`.

One result type may reach the end of its body: a [fallible
union](#typed-fallibility) whose success variant carries no payload, as a user
union's may, or carries `Unit`, such as `Status(E)` or `Result(Unit, E)`. Reaching
the end returns that success variant, as if the body ended in `return .ok;`, and a bare
`return;` returns it anywhere in the body ([Success
returns](#success-returns)). Every failure in such a procedure is written
explicitly, so the end has one meaning, as it does in a procedure with no
result. The rule covers a `main` returning one, `Option(Unit)`, whose end
returns `.some`, and a user union of either shape.

The payload must be `Unit` as the result is written, not through a generic
argument, so a body means the same in every instance. `-> Result(Unit, E)`
qualifies when `E` is generic, since the success does not depend on `E`; a body
generic over `Result(T, E)` does not, even in an instance where `T` is `Unit`,
and returns with `return .ok;` there as in any other. A result written through
an alias is read as what the alias names, so `Outcome :: Result(T, E)` declared
in that body does not qualify either.

To hand back several values, return one [anonymous record](#anonymous-records)
and [destructure](#destructuring) it at the call site. Its fields need no names
when the caller destructures it:

```loke
swap :: proc(x, y: int) -> (int, int) {
	return {y, x};
}
a, b := swap(1, 2);
fmt.println(a, b); // 2 1
```

The parenthesized result spelling is therefore one record type, at any arity.
Label the fields when their types alone do not say what each one means,
`-> (index: int, found: bool)`: the names document the result, and a caller that
keeps the whole value selects its fields by them. Labeling costs a caller
nothing, since the result also converts to the unlabeled record, `(int, bool)`.

#### `inout` results

A result may be declared `inout T`. The procedure then returns a **mutable
borrow of a place** rather than a value, and the corresponding `return`
expression is written `return inout place`. Any procedure may declare one;
[`operator([])`](#indexing-and-slicing) is the common case rather than the only
one, and it is what makes `grid[3, 2] = 1.0` and `&grid[3, 2]` work.

```loke
pick :: proc(xs: inout [4]int, index: int) -> inout int {
	return inout xs[index];
}

values := [4]int{1, 2, 3, 4};
pointer := &mut pick(inout values, 2);
pointer^ = 99;                          // writes `values[2]`
```

The returned expression must denote an assignable place of exactly the declared
type; there is no result conversion, and a value expression is rejected. A call
whose result is `inout T` is itself a place: it may be assigned to, have its
address taken, and be passed as an `inout` argument. It is not a first-class
reference type: the mode may be written on a result, never on a variable, field,
or container element.

An `inout` result is a [borrow carrier](#storage-roots-and-borrow-carriers), and
its lifetime follows exactly the rules a returned `^T` follows under
[Temporaries and procedure boundaries](#temporaries-and-procedure-boundaries):
it derives root provenance from the procedure's `inout` parameters, `inout`
receiver, and other borrowed arguments, or from an allocation or static root. A
place rooted in the procedure's own frame ends when it returns, so it cannot be
returned as `inout`; an ordinary `value: T` parameter is immutable, so a place
projected out of one cannot be returned as `inout` either.

```loke
escape :: proc() -> inout int {
	local := [4]int{1, 2, 3, 4};
	return inout local[0];   // ERROR: `local` ends when this procedure returns
}
```

Because the borrow is mutable, the caller's root is exclusively loaned for as
long as any copy of the result is live, under [the one
rule](#capabilities-and-the-one-rule).

#### Diverging procedures

A procedure declared `-> !` never returns to its caller. Its body may not reach
its end or a `return`; it ends by calling another diverging procedure, by
panicking, or in a loop with no exit. [`panic`](#built-in-procedures) and
[`os.exit`](#program-entry-and-exit) diverge.

A call to a diverging procedure stands wherever a value of any type is expected,
and nothing after it runs:

```loke
fail :: proc(message: string) -> ! {
	log.error(message);
	os.exit(1);
}

port := config.lookup_value("port") or_else fail("no port configured");
text := string.from_utf8(bytes) or_else panic("not UTF-8");
```

Where no type is expected, as in `x := fail("...")`, the call produces no value.
A call statement to a diverging procedure ends its block's reachable code, so a
value-returning procedure may end with one instead of a `return`.

Divergence belongs to the declaration, not to the procedure type: `proc() -> !`
is not a type, and a call through a procedure value does not diverge.

#### Named arguments

A call can name its arguments. Named arguments show the parameter for each value
and do not depend on parameter order:

```loke
create_window :: proc(title: string, x, y: int, width, height: int, monitor: Option(^Monitor)) -> Result(^mut Window, Window_Error) {...};

window := create_window(title="Editor", monitor=.none, width=854, height=480, x=0, y=0) or_return;
```

One call can contain positional and named arguments. Positional arguments must
occur before named arguments.

An `inout` argument may also be named, with the mode remaining visible after the
`=`: `update(target=inout value)`. A named `move` argument uses the ordinary
expression form, `store(value=move(source))`.

```loke
draw_label :: proc(text: string, x, y: int, bold: bool, size := 12) {}
draw_label("Save", 10, y=20, bold=true);   // `size` takes its default
```

#### Default values

A parameter can have a default value. The call uses the default when it omits
that argument:

```loke
create_window :: proc(title: string, x := 0, y := 0, width := 854, height := 480, monitor: Option(^Monitor) = .none) -> Result(^mut Window, Window_Error) {...};

window1 := create_window("Title1") or_return;
window2 := create_window(title="Title1", width=640, height=360) or_return;
```

A parameter written `name := default` takes its type from the default, as a
[`:=` declaration](#variable-declarations) does, so `x := 0` is an `int`
parameter; one written `name: T = default` converts the default to `T`. An input
parameter's default is an ordinary expression, not necessarily a
compile-time-known value. The expression is evaluated once for each call that
omits that argument; it is not evaluated when the caller supplies the argument.
Names in the expression are resolved in the lexical scope of the procedure
declaration.

A default runs for the call, not in the procedure's body, so `or_return` and
`or_else return` in one are errors. So is a default that depends on itself: a
`name := default` whose type needs the procedure's own signature, or a default
that calls something omitting the argument it is the default of.

A default may additionally reference `self` and ordinary parameters declared to
its left. It may not reference its own parameter or any parameter to its right,
even when a later parameter is supplied by name at a particular call. This makes
every referenced parameter initialized before the default is evaluated and keeps
the meaning independent of the caller's argument ordering. `$` parameters are
compile-time values and may be referenced when they are declared to the left
under the same rule. A default reads or borrows such a parameter; it may not
`move` or `drop` one, which the call still gives to the body.

Only ordinary value parameters and `$` parameters may have defaults. An `inout`
parameter needs a caller-owned place, a `move` parameter must show the ownership
transfer at the call site, and a variadic parameter is supplied by its argument
sequence; defaults on any of those three forms are therefore rejected.

A `$` parameter's default is a compile-time argument written in advance. A call
that omits it evaluates the default exactly as a written `$` argument is
evaluated, so the default must be a constant and may call a procedure that runs
at compile time. A default that refers to no other parameter means the same in
every instantiation, so it is checked at the declaration (it must resolve, be
constant, and fit the parameter's type) whether or not any call omits it. One
that refers to an earlier parameter, as `$N: int = size_of(T)` does, is checked
for each call that uses it.

```loke
fill :: proc($T: type, $N: int = 4) -> [N]T { return {}; }
bytes := fill(u8);        // N is 4
wider := fill(u8, 16);    // N is 16
```

Defaults belong to a named declaration, not its procedure type. A call to a
directly named procedure, method, or procedure group may omit arguments and uses
that declaration's defaults; a call through a procedure value (a callback, or
any expression typed only as a procedure type) must supply every non-variadic
parameter. This is why defaults do not participate in procedure-type
compatibility.

Allocator-taking procedures conventionally declare `allocator :=
mem.default_allocator()`, so a call that omits it uses the program provider.

The compiler-provided [`caller_location()`](#caller_location) expression is also
valid as a default and denotes the source location of the call. Defaults exist
only for parameters; a result is anonymous, so there is no result local to give
one.

#### Explicit procedure overloading

Procedure overloads are declared explicitly as named procedure groups:

```loke
bool_to_string :: proc(b: bool) -> string {...};
int_to_string  :: proc(i: int)  -> string {...};

to_string :: proc{bool_to_string, int_to_string}
```

Each member retains its ordinary name and may be called directly. A call through
the group uses the [overload-resolution
rules](#operator-lookup-and-overload-resolution). An unresolved tie is a
compile-time error. A [union argument expansion](#union-argument-expansion),
`group(..value)`, selects a member per variant by the parameter its label names.

## Generics

Generics let a procedure or data type bind compile-time type or value parameters
and use them throughout its definition.

The `$` prefix always introduces a specialization-time input or pattern name. It
is used by explicit generic parameters, inferred type-shape parameters, and
static `foreach` bindings. It is required at the binding site and is not written
when the bound name is subsequently used. A computed local result uses the
ordinary constant spelling `name :: expression`; `$` is not a second constant
declaration operator.

Generics are compile-time constructs and are **not part of an ABI**. A generic
procedure or type has no runtime representation before instantiation. It cannot
have `@(export)`, use a foreign [calling convention](#calling-conventions),
occur in a `foreign` block, or be stored in a procedure value.

A method of a generic `impl` whose signature applies the block's type to an
argument built around one of its own is generic too, since otherwise every
instance would need the next one. `find` below is such a method, so it is
instantiated by the calls that find it, is not a procedure value, and fills no
[slot](#interface-bodies):

```loke
impl Option($T) {
	find :: proc(self: ^) -> Option(^T) { ... }   // `Option(^T)` is larger than `Option(T)`
}
```

Each concrete instantiation follows the normal ABI rules. To expose generic
behavior to foreign code, wrap a concrete instantiation in a
[foreign-ABI-safe](#foreign-abi-safe-types) procedure.

### Generic argument identity

An instantiation is identified by its declaration and ordered generic
arguments; an application of a [parametric alias](#parametric-aliases) is not
an instantiation, and has its expansion's identity. A type argument uses type
identity. A value argument uses its
declared parameter type and the constant after conversion to that type. A
constant of a built-in type converts by its value, so an `int` may supply an
`i64` parameter that can hold it; a value of an enum or a `distinct` type
supplies only a parameter that a variable of that type could be assigned to.

A floating argument uses its exact IEEE-754 encoding at the converted width.
`0.0` and `-0.0` therefore identify different specializations; two NaNs with
the same encoding identify the same specialization, while different signs,
payloads, or quiet/signalling bits distinguish them. Aggregate arguments apply
this rule recursively to their elements and include the active union variant. A
[procedure](#procedure-type) argument, `call(add, 1)` for `call :: proc($F: Op, x: int)`,
is the declaration or procedure literal it names.

The same identity rule compares repeated pattern bindings and concrete
arguments in a generic `impl` subject, and identifies interface applications,
`dyn` types, and their witnesses. Ordinary floating-point `==` still uses
numeric equality.

### Explicit generic parameters

An explicit generic parameter is supplied by the caller. A parameter of type
`type` receives a type; other parameter types receive compile-time constant
values.

#### Procedures with explicit generic parameters

Prefix a parameter name with `$` to require a compile-time argument. The
following example uses two compile-time parameters to initialize an array of
known length:

```loke
make_f32_array :: proc($N: int, $val: f32) -> [N]f32 {
	res: [N]f32 = {};
	foreach (i in 0..<N) {
		res[i] = val*val;
	}
	return res;
}

array := make_f32_array(3, 2);
```

Types can also be explicitly passed through a `$` parameter of compile-time-only
type `type`:

```loke
byte_count :: proc($T: type, count: int) -> int {
	return size_of(T) * count;
}

bytes := byte_count(int, 4);
```

#### Generic data types

Structures and unions declare generic parameters using the same parameter-list
shape as procedures.

Arguments whose parameter type is `type` are types; arguments to any other
parameter are compile-time constant expressions. Bare names are resolved after
parsing, so both `Buffer(Element, Count)` and `Buffer(u8, 4096)` use the same
argument syntax. A value argument is not restricted to an identifier.

```loke
Table_Slot :: struct($Key, $Value: type) {
	occupied: bool,
	hash:    u32,
	key:     Key,
	value:   Value,
}
slot: Table_Slot(string, int);
```

A union declares them the same way:

```loke
Parse_Error :: enum { Empty, Too_Long, Bad_Digit }
@(failure=failed) Parsed :: union($T: type) { value: T, failed: Parse_Error }
r: Parsed(int) = .value(123);
r = .failed(Parse_Error.Empty);
```

Record and union generic parameters always require `$`, like compile-time
procedure parameters, keeping every binding site explicit. They are bound from
left to right, so the type of one may name only those before it, as in
`struct($T: type, $fill: T)`.

### Inferred generic parameters

An inferred generic parameter is bound from the type or shape of a runtime
argument. In this case `$` appears at the binding position inside the parameter
type.

An inferred binding is written `$name` without a colon annotation:
`x: $T: Shape` is invalid. Put a structural pattern in the parameter type,
such as `x: []$E`, or constrain `x: $T` with a [where clause](#where-clauses).
An explicit generic parameter such as `$T: type` has its type declared by the
parameter-list colon.

#### Procedures with inferred generic parameters

```loke
squares :: proc($N: $I, $T: type) -> [N]T {
	// `N` is the constant value passed
	// `I` is the type of `N`
	// `T` is the type passed
	res: [N]T = {};
	fmt.println("Generating an array of type", typeid_of(type_of(res)),
				"from the value", N, "of type", typeid_of(I));
	foreach (i in 0..<N) {
		res[i] = i*i;
	}
	return res;
}

T :: int;
array := squares(4, T);
foreach (v, i in array.indexed()) {
	assert(v == T(i*i));
}
```

An [unfixed constant](#unfixed-constants) filling a parameter written `$T`, or
an element of a `..$T` pack, binds `T` only when no typed argument does. Beside
one it binds nothing and converts to the type that argument binds, as it would
to a parameter declared with that type, whichever is written first. Constants
alone bind `T` to their default type, and a floating constant decides it over
an integer one, as in `1 + 2.5`. `nil` has no default type and never binds.

```loke
same :: proc(a, b: $T) -> T {...}

x: f64 = 2.5;
p := same(x, 0);   // T is f64, and `0` converts to it
q := same(0, x);   // the same
r := same(1, 2);   // T is int
s := same(1, 2.5); // T is f64
t := same(x, "a"); // error: `"a"` does not convert to f64
```

`$` parameters are bound in written order and read `T` as bound so far: in
`proc(x: $T, $n: T)`, a constant `x` binds `T` before `n` is read.

#### Arguments typed after inference

An argument that takes its type from its parameter, an [implicit
selector](#implicit-selector-expression) such as `.Red`, `.none`, or
`.some(y)`, a literal written without its type such as `{4, 5}`, or an
expression that passes its type on to such an operand, has no type of its own to
infer from. A [conditional expression](#conditional-expression) passes its type
on, `&{4, 5}` its pointee's, and an operator other than a comparison its result's,
as in `{4, 5} + offset`. When the runtime parameter it fills names the
procedure's `$` parameters, the argument waits: the other arguments, and
omitted `$` parameters' defaults, bind them first, and the argument is then
typed against the parameter type with them substituted. Named arguments,
variadic elements, and a method's arguments wait the same way.

```loke
Color :: enum { Red, Green, Blue }

value_or :: proc(value: $T, fallback: Option(T) = .none) -> T {...}
count :: proc(first: $T, rest: ..T) -> int {...}
second :: proc(first: $T, pair: [2]T) -> T {...}

a := value_or(3, .some(5));                    // T is int; `.some(5)` is an Option(int)
b := value_or(fallback = .none, value = "x");  // T is string
n := count(Color.Red, .Green, .Blue);          // T is Color
s := second(1, {2, 3});                        // `{2, 3}` is a [2]int
```

A waiting argument binds nothing. If its parameter type still names a `$`
parameter after every other argument is inferred, the waiting argument is the
only one that could bind it, and the call is rejected: with
`lone :: proc(a: int, b: Option($U))`, `lone(1, .none)` is an error and
`lone(1, Option(int).none)` names the type. `count(.Green, Color.Blue)` is an
error too, since only `first: $T` binds `T`. A `$` parameter's argument never
waits, because it is a compile-time input that selects the instance, so an
implicit selector given to `$fallback: T` is an error.

Waiting changes only the order in which arguments are typed. Arguments are
still evaluated in written order ([Evaluation order](#evaluation-order)).

In a call through a [procedure group](#explicit-procedure-overloading), an
argument waits when any member's parameter for it names that member's `$`
parameters. Only the members the call could fill are asked, here and for the type
an argument takes from its parameter: a member that takes fewer arguments, needs
more, or has no parameter of a written name gives none of them a type. It then takes no part in choosing the member: the group is resolved
from the other arguments, as a destination type checks a selected result
afterward ([Operator lookup and overload
resolution](#operator-lookup-and-overload-resolution)), and the argument is
typed against the chosen member's parameter. A member whose parameter type
would need the waiting argument to bind a `$` parameter is not viable. When
the chosen member's parameter does not take the argument, the call is an error
at the argument, even if another member's would have:

```loke
show_color  :: proc(x: int, color: Color) {...}
show_option :: proc(x: $T, value: Option(T)) {...}
show :: proc{show_color, show_option}

show(1, .Red);    // `show_color`: non-parametric wins the tie
show("a", .none); // `show_option`, the only member taking a string
show(1, .none);   // error: `show_color` is chosen, and `Color` has no `none`
```

### Specialization

A generic parameter can require a structural shape. Write the shape in the
parameter type and prefix the parts to bind with `$`:

```loke
// Only allow read-only slices, binding their element type.
// A []mut E argument may call this through capability weakening.
first_slice_value :: proc(values: []$E) -> Option(E) {
	if (values.len() == 0) {
		return .none;
	}
	return .some(values[0]);
}

// Only allow specializations of `Table`, binding its parameters.
find :: proc(table: ^Table($Key, $Value), key: Key) -> Option(Value) {
	...
}
```

A procedure type is a shape too. Its parameter and result types may bind names,
so a callback's result type comes from the procedure passed:

```loke
apply :: proc(x: $T, f: proc(value: T) -> $U) -> U {
	return f(x);
}

halve :: proc(value: int) -> f64 { return f64(value) / 2; }
half := apply(7, halve);   // U is f64
```

A pack is written in the shape by its element, so `proc(xs: ..$T) -> int` binds
`T` to `int` from a `proc(xs: ..int) -> int`. A shape in a call's own pack, as in
`..(some: $T | none:)`, binds each name from the first element that has it.

An [anonymous record](#anonymous-records) or [anonymous
union](#anonymous-unions) is a shape as well, matched by label:

```loke
value_or :: proc(found: (some: $T | none:), fallback: T) -> T {
	switch (found) {
	case .some(value): return value;
	case .none:        return fallback;
	}
}

flip :: proc(pair: ($A, $B)) -> (B, A) {
	first, second := pair;
	return {second, first};
}
```

- A record pattern matches an anonymous record with the same labels in the same
  order, and each field's pattern binds from that field's type. An unlabeled
  pattern matches a labeled record by position, since the record converts to it,
  so `flip(bounds())` binds both names from `(low: int, high: int)`.
- A union pattern matches an anonymous union whose every alternative is one of
  the pattern's, by label in any order, with a payload exactly where the
  pattern's has one. Each payload's pattern binds from that alternative's
  payload type, and the argument then [widens](#widening-by-label) to the
  parameter type the pattern produces. An alternative the argument lacks binds
  nothing, so a name that only it holds must be bound by another parameter.
- A named record or union matches neither, since its fields and variants belong
  to its declaration.
- A pattern written through a [parametric alias](#parametric-aliases),
  `Io_Result($T)`, is its expansion: it binds as `Result($T, Io_Error)` binds,
  and is as specific as that pattern for tie-breaker 5.

A pattern binds through an [implicit conversion](#implicit-type-conversions) of
the argument to the pattern's shape. `[]$E` binds `E` to `int` from a
`[]mut int`, a `[dynamic]int`, or a `[3]int`, and `^$T` binds `T` from a
`^mut T` or a `Box(T)`. The argument ranks as that conversion does in [overload
resolution](#operator-lookup-and-overload-resolution), so a member whose pattern
is the argument's own shape, `[dynamic]$E` for a dynamic array, is chosen over
it. No conversion adds a capability: `[]mut $E` binds only from a `[]mut`
slice.

The pattern binds types only. The argument must still convert to the parameter
type it produces, following the mode, calling-convention, type-level effect, and
result-contract rules for [procedure types](#procedure-type). Inferred [global
write effects](#global-write-effects) are not part of type compatibility.

A parameter written this way is more specific than an unconstrained `$T`, which
is what tie-breaker 5 of [overload
resolution](#operator-lookup-and-overload-resolution) selects on. Specialization
is therefore how a procedure group narrows one of its members to a shape.

When the whole aggregate type is also needed, write it explicitly:

```loke
swapped :: proc(pair: [2]$E) -> [2]E {
	return [2]E{pair[1], pair[0]};
}
```

### where clauses

A bound on generic parameters to a procedure, record, or interface can be
expressed using a `where` clause immediately before the opening `{`. Every bound
is a compile-time boolean expression evaluated when the procedure or record is
instantiated, or whenever the interface is applied.

The clause is part of the same declaration as the signature it constrains. No
semicolon separates them; the declaration is terminated by its body, exactly as
it would be without the clause. Multiple bounds are separated by commas and all
must hold.

A bound that is a plain interface application, not negated and not one side of
`||`, is a **bare bound**. Besides filtering, it grants the declaration the
slots and associated constants that satisfied it (see [Interface
bodies](#interface-bodies)). A negated or disjunctive bound is only tested for
truth. A generic record's bare bounds grant the same to the members of its
`impl` blocks, which need not restate them:

```loke
Buffered :: struct($T: type) where Source(T) {
	held: T.Element,   // the record's bound grants `T.Element` to its fields
}
impl Buffered($T) {
	take :: proc(self) -> T.Element { return self.held; }   // and to its members
}
```

Because the clause is followed immediately by the declaration's `{`, **a bound
may not have a composite literal at its top level**: in `where Additive(T) {`
the brace opens the body, never a literal `Additive(T){...}`. A bound that needs
a composite literal parenthesizes it, as in `where (Limits{0, N}).valid()`.

A bound may reference generic type and value parameters in scope from the
declaration or an enclosing generic `impl`, plus constants, types, interface
applications, compile-time built-ins, and ordinary procedures that can be
evaluated at compile time. An unknown name in a bound is an error wherever the
bound is evaluated, and never a bound that fails. It may not depend on a runtime parameter, local
variable, mutable global, or call that requires runtime execution. A declaration
with no generic parameters in scope therefore cannot have a `where` clause, and
neither can a procedure literal, which is a value and never generic itself; a
bound on the generic parameters around it belongs to the enclosing declaration.
Runtime preconditions are ordinary `if` and `assert` statements in the procedure
body.

**A failed bound on a generic `impl` method excludes the method from that
instantiation**, unless the bound names a generic parameter of the method's own, which
only a call decides. The type remains valid, but lookup cannot find the method,
its body is not checked, and no code is emitted for it. Calling it reports a
missing-member error with a note identifying the failed bound. A container can
therefore support element types that permit only some of its operations:

```loke
impl Small_Array($T, $N) {
	// A move-only element cannot be copied out, so `Small_Array(File, 8)` has no
	// `get`, and is still a usable array, reached through `get_mut` and `view`.
	get :: operator([]) proc(self, index: int) -> T where is_copyable(T) { ... }
}
```

Excluding `hook(copy)` makes the instance
[move-only](#lifecycle-hooks-and-resource-types); it does not enable bitwise
copying.

An excluded method is also removed from any [procedure
group](#explicit-procedure-overloading) naming it, without a name error. For
example, `Small_Array(T, N)` groups copying and consuming `append` members; for
move-only `T`, only the consuming member remains.

A failed bound on the record itself rejects the instantiation. An
interface-local bound contributes to the interface's Boolean result; a use
requiring that interface reports the failed predicate. Neither case uses method
exclusion.

Typical uses are a capability check, selecting between generic members of a
procedure group, and restricting a record's parameters, where a capability such
as `Integral(T)` sits beside a predicate over a value such as `N > 2`:

```loke
cross_2d :: proc(a, b: [2]$E) -> E where Numeric(E) {
	return a[0]*b[1] - a[1]*b[0];
}

pick_long  :: proc(x: [$N]int) -> bool where N > 2 { return true; }
pick_short :: proc(x: [$N]int) -> bool where 0 < N, N <= 2 { return false; }
is_long :: proc{pick_long, pick_short}
assert(is_long([3]int{1, 2, 3}));   // only `pick_long` is viable

Stencil :: struct($T: type, $N: int) where Integral(T), N > 2 {
	full: [N]T,
	interior: [N-2]T,   // `full` without its two edges
}
```

# 8. Ownership & Lifetimes

*Grammar: [Primary expressions](grammar.md#primary-expressions), [Operators and
punctuation](grammar.md#operators-and-punctuation).*

## Borrows and lifetimes

Loke checks the lifetime of locally visible borrows. The model is based on
**storage roots**, not on whether cleanup is automatic.

### Storage roots and borrow carriers

Every ordinary variable and value temporary owns its inline storage. It is a
storage root for borrows of that storage. A root may additionally own a backing
allocation or another resource, as a dynamic array or `File` does, but that is a
separate lifecycle property. A [box](#owned-values)'s payload belongs to the
box's root even though it lives in an allocation of its own, so borrowing `b^`
borrows `b`.

Cleanup policy does not change which value is the root. A borrow of an automatic
owner and a borrow of one that will be forgotten are checked borrows in exactly
the same way, and forgetting an owner invalidates its borrows just as dropping
it would.

A **borrow carrier** is a value that refers to another root without owning that
root. The built-in carriers are:

- `^T` and `^mut T`, immutable and mutable single-value pointers;
- `[]T` and `[]mut T`, immutable and mutable slices;
- `string_view` and `cstring_view`;
- `Allocator` handles, which borrow their provider's control block;
- `dyn Interface` and `dyn mut Interface` views, and compiler-known iterators;
- default and `inout` parameter access paths for the duration of a call;
- an [`inout` result](#inout-results), a mutable borrow returned to the caller.

Copying a borrow carrier copies the view and its root provenance, never the
pointee, and creates no cleanup obligation. Root provenance identifies the root
and the capability through which it is accessed. The following operations
preserve root provenance:

- `&place` creates a checked immutable `^T` borrow of the root containing
  `place`, and `&mut place` an exclusive `^mut T` one;
- slicing creates a checked `[]T` or `[]mut T` borrow of the sliced root;
- conversion to a built-in view and compiler-known iteration preserve the source
  root;
- a borrow returned from a Loke procedure derives root provenance from its
  borrowed arguments as described below;

#### How root and region provenance compose

Loke performs two distinct lifetime analyses over related values:

- **Root provenance** belongs to a non-owning pointer, slice, or other borrow
  carrier. It identifies the storage root whose continued existence and access
  rules make that borrow valid.
- **Region provenance** belongs to an owning value whose backing storage came
  from an allocator region. It identifies the region that must remain valid
  while that owner or allocation is live. See [Allocators](#allocators).

The dependencies compose transitively. If `view` borrows an owner `value` backed
by region `R`, it depends directly on `value` and indirectly on `R`:

```text
view --borrows--> value --backed by--> R
```

The root analysis prevents `view` from outliving, conflicting with, or surviving
invalidation of `value`. The region analysis prevents `value` from outliving or
surviving reset of `R`. Resetting `R` is rejected while either the owner or a
checked borrow transitively depending on it is live. Passing either analysis
does not waive the other.

Operations propagate the two dependencies differently:

- Borrowing an owner creates a root dependency on that owner; its region
  dependency is inherited transitively rather than copied onto the borrow as a
  second ownership claim.
- Moving an owner is forbidden while one of its checked borrows is live. The
  move transfers the owner's region dependency to the destination, but does not
  make the destination borrow the source variable.
- Cloning creates a new owner. An allocating clone receives the destination
  allocator's region provenance; a documented logical clone that retains shared
  storage retains that allocation's region provenance.
- Returning a borrow propagates root provenance from borrowed parameters.
  Returning a moved owner propagates region provenance from the moved value.
  Constructing an owning result with an allocator parameter propagates that
  allocator's region provenance. These cases are recorded separately in the
  procedure's result-provenance summary.
- Storing a borrow inside a record, union, or container preserves its root
  provenance along that value's carrier path. Converting it through
  `core:unsafe`, or storing it in a `rawptr` or `[^]T` field, loses checked root
  provenance as described under [What is not checked](#what-is-not-checked).
  Losing provenance does not extend the root or allocator region and therefore
  cannot make an otherwise invalid lifetime safe.

For example, the two rejected returns below fail for different reasons:

```loke
bad_view :: proc() -> []u8 {
	arena := mem.Arena.init();
	bytes: [dynamic]u8 via arena.allocator() = {};
	return bytes[:]; // ERROR: borrow outlives the local root `bytes`
}

bad_owner :: proc() -> [dynamic]u8 {
	arena := mem.Arena.init();
	bytes: [dynamic]u8 via arena.allocator() = {};
	return move(bytes); // ERROR: owner outlives allocator region `arena`
}
```

The pointee's cleanup policy does not decide whether a pointer is a borrow: a
`&` pointer is a borrow whatever becomes of its root. A checked pointer never
owns what it points at: storage that outlives its scope is owned by a
[`Box(T)`](#owned-values), a container, or a resource type with a `drop` hook,
and a pointer into it is a borrow of that owner.

`rawptr` and `[^]T` carry no checked provenance. A `^T` received from foreign
code, reconstructed by unsafe code, or loaded from storage whose provenance the
compiler does not track is also an unchecked address despite having the same
machine type as a checked `^T`. Dereferencing an unchecked address is the
programmer's responsibility.

#### Values that contain borrows

A struct, union, fixed array, or container *carries* every borrow it contains.
For example, `Holder :: struct { view: []int }` has the same borrow obligations
as its `[]int` field: `return Holder{local[:]}` is rejected just as
`return local[:]` is. Wrapping a borrow in `Option` or `Result` preserves it;
case bindings, `or_else`, and `or_return` pass it on when unwrapping.

A type's **carrier paths** are the projection paths from the value to each
built-in borrow carrier inside it. Records contribute fields, unions
alternatives, and fixed arrays and dynamic arrays elements. Boxes use a wildcard
element; maps distinguish key and value paths and may distinguish a limited
number of constant keys. Each path keeps its own capability, so a record
containing both `[]int` and `[]mut int` does not have one aggregate capability.
How precisely an implementation must track these paths and what they hold is set
under [Analysis guarantees](#analysis-guarantees).

A call handed a borrow of storage may read whatever that storage holds, so the
borrows held there stay in use for the call, however many carriers lie between
the argument and the storage. Only the call's signature is known here, so this
holds of a call that reads nothing it was handed. A use that hands the carrier to
no call, as copying it does, reads nothing held there.

A call may also store a borrow its arguments hold wherever they let it write: through
a mutable carrier at any depth, through one that a record passed by value or a capture
holds, through an [`Atomic(T)`](#retaining-a-borrow) or a lock behind a read-only one,
and through what the subject of a `dyn` view leads to, whichever capability the view
has. For a call the checker follows, or one through a view, only what the bodies it
may run do counts.

```loke
values := [dynamic]int{7};
holders := [1]Holder{Holder{values[:]}};
view := holders[:];
drop(values);          // ERROR: `values` is still borrowed
print_rows(view);      // through what `holders` holds, which `view` lends
```

A user record contains carriers but is not itself a new carrier. A record of
`rawptr` or `[^]T` fields carries no checked provenance; a checked carrier
rebuilt from untracked storage has unknown provenance.

### Capabilities and the one rule

Every borrow check in Loke is an instance of **the one rule**:

> A checked borrow may be used only while its root is live, and every access to
> the root while the borrow is live must be compatible with the borrow's
> capability.

The language has no `const` qualifier. **Capability is in the carrier's type,
spelled `mut`, and it is the same axis for every checked borrow:**

| | read-only | mutable |
| --- | --- | --- |
| a single value | `^T` | `^mut T` |
| a sequence | `[]T` | `[]mut T` |
| an erased view | `dyn I` | `dyn mut I` |
| forming one | `&place` | `&mut place` |

`string_view` and ordinary read-only parameter access are immutable borrows too.
Other read-only storage, a [materialized constant](#materialization), is
read-only by how it was declared.

An immutable borrow permits reads only. While one is live, the root may be read
through compatible paths (including through other immutable borrows of the same
place, of which any number may be live at once) but it may not be written,
moved, dropped, freed, or invalidated. The one exception is an
[`Atomic(T)`](standard-library.md#coresync) operation, which writes through
a read-only receiver: no atomic access conflicts with another. Such a field is
[`@(synchronized)`](#synchronized), so code outside its package may reach it
only with exclusive access, and an access through the owner counts as a write
against every loan of it, reads included.

A mutable borrow permits reads and writes through that borrow. While one is
live, the root cannot be accessed through a competing name or overlap another
live borrow.

A parameter spells the mutable capability `inout T`, because the body works on
the caller's variable itself and every call must say so: it is non-null, bound to
the call, marked at the call site, and may invalidate the whole owner it names.
`^mut T` is the mutable borrow as a value that can be held and passed on, and an
interior `^mut T` or `[]mut T` may not invalidate its owner.

`[^]T` stays outside this axis. It is unchecked and always mutable. Forming one
from checked storage normally uses `unsafe.raw_data`; conversions between it and
checked-pointer syntax must always be written explicitly.

#### Weakening and reborrows

A mutable carrier implicitly weakens to the read-only carrier of the same shape.
The reverse never happens: a read-only carrier does not strengthen, whatever the
storage behind it was declared as.

Weakening a **fresh** borrow creates it read-only. For example, `&mut x`
assigned directly to a `^T`, or `xs[mut 0:2]` to a `[]T`, takes the
destination's capability and suspends nothing.

Weakening an **existing** mutable carrier creates a read-only reborrow. Until
its last use, the source cannot be written through or reborrowed mutably,
including by copying it into another mutable carrier. Reads remain allowed:
passing it as read-only, reading elements, calling `len`, `cap`, or `hash`,
reslicing read-only, traversing by value, and printing. Thus
`slice.equal(xs, xs)` is accepted for `xs: []mut int`.

```loke
source: []mut int = numbers[mut 0:2];
reborrow: []int = source;    // a read-only reborrow of `source`
fmt.println(reborrow[0]);
source[0] = 50;              // ERROR: `source` is suspended here
fmt.println(reborrow[1]);    // ... because this keeps the reborrow live
```

Moving the last use of `reborrow` above the write makes the same program legal.
The diagnostic names both ends: where the reborrow was taken, and the later use
that keeps it live.

Any carrier derived from an existing mutable carrier is a reborrow: a copy,
reslice, `&mut xs[i]`, `&xs[i]`, storage in a record field, or `foreach`
traversal. A **mutable** reborrow suspends all use of the source, including
reads, until the last use of that reborrow and any derived from it. Two mutable
views derived from one carrier therefore cannot be used at once:

```loke
bump :: proc(xs: []mut int) {
	view := xs;
	view[0] = 7;
	xs[1] = 8;         // ERROR: `xs` is suspended here
	view[2] = 9;       // ... because this keeps the reborrow live

	foreach (&mut x in xs) {
		x += xs.len();  // ERROR: the traversal reborrows `xs`
	}
}
```

A borrow of a place reached through a carrier, as `&h^.count` or
`h^.items[:]`, a traversal of one, as `foreach (item in h^.items)`, or an
`inout` receiver, as in `h^.items.append(1)`, reborrows that carrier, and each
carrier loaded on the way, as `p^` for `&p^^.count`, for that place only. A
receiver's reborrow is reserved while the call's other arguments are evaluated,
as described below, and lasts through the call and through what the call returns
from it. While the borrow is in
use, the carrier may still be used for a place that does not
[overlap](#places-and-overlap) it, such as another field. Copying the carrier,
or passing it to a procedure, by itself or in a record passed by value, uses all
of what it points to:

```loke
Counter :: struct { count: int, total: int }

look :: proc(c: ^Counter) -> int { return c^.total; }

tally :: proc(c: ^mut Counter) {
	count := &mut c^.count;  // a mutable reborrow of `c` for `c^.count`
	c^.total += 1;           // OK: another field
	look(c);                 // ERROR: the call may read `c^.count`
	count^ += 1;
}
```

In a view, elements at different constant indices are different places
wherever it is known where the view starts: in a view parameter, whose binding
is read-only, and in a local view that is never borrowed itself and whose every
definition that may reach the access is a fresh borrow of a range, as
`a[mut 0:4]`, a [slice literal](#slice-literals), whose hidden array nothing
else reaches, or a constant reslice of such a view, as `s = s[mut 1:]`
before a loop. A range sliced through a pointer, as `p^[mut 0:4]`, is not a
fresh borrow: it reborrows the pointer, and where it starts is not known. A
reslice inside a loop keeps the start known only when no
reslice the loop repeats moves it: `s = s[mut :2]` in a loop does, and
`s = s[mut 1:]` does not. So `&mut xs[0]` leaves `xs[1]` usable. Through an
index that is not a constant, or through a copy of the view, the element may be
any of them:

```loke
tally_first :: proc(xs: []mut Counter, i: int) {
	first := &mut xs[0];  // a mutable reborrow of `xs` for `xs[0]`
	xs[1].count += 1;     // OK: another element
	xs[i].count += 1;     // ERROR: `xs[i]` may be `xs[0]`
	first^.count += 1;
}
```

Storing a carrier into itself, as `xs = xs[1:]` or `list^.head = list^.head`,
suspends nothing. Storing a carrier copied out through another carrier back into that one, as
`cur = cur^.next`, makes the copy that carrier's value: reading through it again,
as the next `cur^.next`, or through what is loaded below it on every path, is no
use of the place it was copied from. It is still a copy of that place, so after
`cur := head; cur = cur^.next;` another copy of `head^.next` is suspended while
`cur` is live. An allocator or other
region provider is not reborrowed by a copy: its copies share it by design.

A carrier copied out of storage reborrows the carrier stored there, wherever
that storage is: in a local, or reached through a pointer, a parameter included.
A procedure that returns such a copy out of storage an argument reaches makes
the same reborrow, with the capability its result has: after
`node := head_of(list)`, where `head_of` returns `list^.head`, that carrier is
suspended as it is after `node := list^.head`.
Reading or writing through the stored carrier, copying it again, or borrowing
the place that holds it is a use of it; another field beside it, and storing a
new carrier into its place, are not. Reading through the copy is no use of the
place it was copied from, however the copy is reached: a call given a record
that holds it uses what the copy points to, not the carrier it was copied from.
Passing a carrier to a procedure lets the callee use what is stored where it
points, so the call uses each mutable carrier reachable through it, as what a
read-only carrier points to keeps its own capability:

```loke
List :: struct { head: ^mut Node, count: int }

touch :: proc(list: ^mut List) { list^.head^.value += 1; }

relink :: proc(list: ^mut List) {
	node := list^.head;  // a mutable reborrow of `list^.head`
	list^.count += 1;    // OK: another field
	touch(list);         // ERROR: the call may use `list^.head`
	node^.value = 2;
}
```

A value given by its place, `inout` or as a receiver, hands over the carriers it holds in the same
way, as does a procedure value what it captured.

Some calls are made by the language and not written. Each is a call given the value it is made for:

- the `drop` hook that dropping a value runs, and the `hook(copy)` that copying one runs;
- a type's own `==` or `hash` where a value it is part of is compared or hashed, and where it is part of
  a map's key that an operation looks up or stores, given the key and those in the map;
- a type's own `<` where a sort compares elements;
- the `iter` and `next` of a `foreach`, and those an adapter in its header wraps, where `next` is
  given what the iterator holds at each step.

So a borrow through what the value holds is not in use across one that may write through it:

```loke
Key :: struct { items: ^mut [dynamic]int }     // its own `==` clears `items^`
Row :: struct { key: Key }

same :: proc(a, b: Row) {
	view := a.key.items^[:];
	equal := a == b;     // ERROR: calls `==` of `Key`, which may write `items^`
	fmt.println(view[0], equal);
}
```

A caller may give one read-only pointer or view twice, and what it leads to keeps
its capability, so two may lead to one mutable carrier. A body therefore takes a
mutable carrier read through one read-only carrier it was given to be possibly
the one read through another, where the types they point at allow it: another
parameter, another field of one, another found where either leads, or another it
captured. What it borrows through one is then in use where it reaches the carrier through the
other. A global the body names is one more such place, as a caller may give a pointer to it, or
one that leads where the global does, and two globals may lead to one carrier. This is checked in
the body, so a caller may give one twice to any procedure:

```loke
total_of :: proc(a: ^List, b: ^List) -> int {
	return a^.head^.value + b^.head^.value;  // OK: both are read
}

move_value :: proc(a: ^List, b: ^List) {
	value := &mut a^.head^.value;
	b^.head^.value = 0;    // ERROR: may be what `value` borrows
	value^ += 1;
}

both :: proc(list: ^List) -> int { return total_of(list, list); }

lists: [dynamic]List = {};

follow :: proc(list: ^List) {
	value := &list^.head^.value;
	lists[0].head^.value = 0;    // ERROR: may be what `value` borrows, as in `follow(&lists[0])`
	fmt.println(value^);
}
```

Parameters that are themselves mutable carriers never lead to one carrier, as a
call given one twice is rejected where it is written.

A call may also store what an argument holds elsewhere in the storage that
argument reaches, which its signature does not say. What the call may run
decides, as a call through a procedure value may run any body of its type. After
a call that may move carriers within an argument, each carrier there that could
hold a moved one may hold what any of them held. After a call that may leave a
mutable carrier in two places, each of them is also a reborrow of the others, and a
later call reaching two of them uses both at once, so it is rejected even if neither
is used afterwards. A
carrier read from below the place it is stored in replaces the one it was read
through, as `list^.head = list^.head^.next` does, and reordering, as `swap`,
`sort`, or `a[0], a[1] = a[1], a[0]`, leaves each carrier in one place; neither
is a copy. The carrier read from below is a copy after all where the one it
replaces was itself a copy of a carrier held elsewhere, as `p^ = p^^.next` with
`p := &mut cur` after `cur := head`, since what it was read from is still
reached from there. `insert`, `remove`, and `remove_unordered` on a dynamic array move
what its elements hold in the same way. A call that stores no carrier leaves
each one its own:

```loke
Link :: struct { to: ^mut int }

exchange :: proc(links: []mut Link) { links.swap(0, 1); }
duplicate :: proc(links: []mut Link) { links[0] = links[1]; }

after_a_move :: proc() {
	x := 1; y := 2;
	links := [2]Link{Link{&mut x}, Link{&mut y}};
	exchange(links[mut :]);
	exchange(links[mut :]);   // OK: nothing is in two places
	held := links[0].to;       // may point at `x` or `y`
	y = 5;                     // ERROR: `held` may point at `y`
	held^ = 4;
}

after_a_copy :: proc() {
	x := 1; y := 2;
	links := [2]Link{Link{&mut x}, Link{&mut y}};
	duplicate(links[mut :]);
	first := links[0].to;      // ERROR: `links[1].to` may be the same carrier
	second := links[1].to;
	first^ = 1;
	second^ = 2;
}
```

A mutable loan that an argument takes for its call is **reserved** while the
arguments after it and the omitted defaults are [evaluated](#evaluation-order),
and becomes mutable when the call starts. These arguments take such a loan:

- an `inout` receiver, and an `inout` argument that names a place;
- `&mut place` written as the argument, `place[mut lo:hi]` included;
- a mutable carrier read from a place, as `p`, `list^.head`, or the reslice
  `xs[mut 1:]`, passed where a mutable carrier is wanted, by itself, in a record
  passed by value, or as one operand of a [variadic pack](#variadic-parameters).

While a loan is reserved its place may be read, as under a read-only borrow of
it. It may not be written, moved, mutably borrowed, or invalidated, so the place
the argument computed stays valid. A mutable borrow of the place that is still
in use where the argument is evaluated conflicts there, as it does with any
read. When the call starts, the reserved loans are taken in the order their
arguments were evaluated, and each conflicts with what is still in use then. A
borrow that a later argument hands to the call is in use through the call, so
it conflicts:

```loke
Counter :: struct { n: int, name: string }

impl Counter {
	add :: proc(self: inout, n: int) { self.n += n; }
	rename :: proc(self: inout, name: string) { self.name = name.clone(); }
}

put :: proc(c: inout Counter, n: int) { c.n = n; }
poke :: proc(c: ^mut Counter, n: int) { c^.n = n; }
bump :: proc(c: ^mut Counter) -> int { c^.n += 1; return c^.n; }

reserved :: proc(xs: inout [dynamic]int) {
	c := Counter{1, "a"};
	c.add(c.n);              // OK: `c` is only read while it is reserved
	put(inout c, c.n + 1);   // OK
	poke(&mut c, c.n + 1);   // OK
	xs.append(xs.len());     // OK

	p := &mut c;
	poke(p, p^.n);           // OK: `p` is only read until the call starts
	p^.add(p^.n);            // OK

	c.add(bump(&mut c));     // ERROR: a write while `c` is reserved
	c.rename(c.name);        // ERROR: the argument shares `c.name` through the call
	xs.append(..xs[:]);      // ERROR: the slice is in use through the call
}
```

A `self: move` receiver and a `move` argument are not reserved: a transfer
happens where it is written. Neither is a carrier that an argument computes, as
the result of a call or an [`inout` result](#inout-results) passed on: it is in
use from where it is made.

#### Places and overlap

Borrow compatibility is decided for **places**, not only for variable names. A
place consists of its storage root and a normalized projection path through
fields, indices, ranges, and dereferences. Places with different roots do not
overlap. Within one root, a path overlaps itself and every prefix or descendant
of itself.

Distinct struct fields and distinct constant indices or ranges of a fixed or
dynamic array may be treated as disjoint. Union fields, non-constant indices or
ranges, opaque dereferences, and user-defined indexing or slicing conservatively
overlap every path that might name the same storage.

An operation on a complete root or container header overlaps every descendant.
Consequently, proving two element paths disjoint can permit simultaneous loans
of those elements, but cannot permit moving, dropping, replacing, freeing, or
otherwise invalidating their common root while either loan is live.

A value taken out of a container carries what that element held, not a borrow of
the container it came from: `pop`, `remove`, `remove_unordered`, and a map's
`remove` hand back the element's own dependencies. The removal still invalidates
borrows of the container's storage, which is a separate question from what the
removed value refers to.

Moving, dropping, freeing, fully assigning, or exchanging a root invalidates
borrows of its previous value. Container operations such as `append`, `resize`,
`reserve`, `shrink`, `clear`, `remove`, map insertion, and any user operation
whose `self` parameter is `inout` also invalidate element and view borrows.
Reallocation is a common reason, but changing which logical elements exist is
sufficient.

A borrow is live from its creation to its last use within the procedure body.
Copies of a read-only borrow extend the same loan to the last use of any copy; a
copy of a mutable one is a [reborrow](#weakening-and-reborrows). A borrow that
is never used again stops constraining its root immediately.

```loke
numbers := [dynamic]int{1, 2, 3};

view := numbers[:];
fmt.println(view[0]);   // last use of `view`
numbers.append(4);      // OK: the borrow has ended

second := numbers[:];
numbers.append(5);      // ERROR: invalidates `second`
fmt.println(second[0]);
```

Dropping a value that runs a hand-written `hook(drop)`, its own or one of
something it owns, is a use of every borrow the value carries, since the hook
may read them. That drop happens at scope exit, at an explicit `drop`, and when
the variable is assigned over, so a lock guard holding a borrow of its mutex
keeps the mutex borrowed until the guard's scope ends, even if the guard is
never named again. A value moved away no longer carries its borrows, and
dropping a container runs no hook of its own, so a `[dynamic][]int` constrains
its roots only until its last use.

```loke
@(move_only) Guard :: struct { p: ^[dynamic]int }
impl Guard { done :: hook(drop) proc(self: inout) { fmt.println(self.p^.len()); } }

xs := [dynamic]int{1, 2, 3};
g := Guard{&xs};
drop(xs);               // ERROR: `g`'s hook reads `xs` when `g` is dropped
```

A conflict diagnostic identifies the root, borrow, conflicting operation, and
the later use that keeps the borrow live.

### Temporaries and procedure boundaries

A value temporary lives until the end of its complete expression. A borrow
derived from it may be used during that expression, including by a called
procedure, but cannot escape it. A temporary in a `foreach` iterable, `switch`
subject, or `if`, `for`, or `switch` initial statement instead lives until that
complete statement ends. An exit, by `return`, `or_return`, `break`, or
`continue`, ends temporaries in the order the statements it leaves would: those
of the exiting expression first, before any local cleanup, and those of a header
after the locals and `defer`s of its body, which may use them. A `switch`
subject's end before what the same header's initial statement declared.
Dependencies carried by a returned value must still survive the cleanup. Only
branches that reach a
later expression contribute live temporaries there. A field or element of a
temporary is a place in it: reading one by value copies it, as from any place,
and the temporary is dropped whole when it ends, so `x := make_pair().a` clones
`a` and drops the pair, a literal's included.

**A temporary that a local borrows lives as long as the local's block.** When
the value of a local variable's declaration, or of an assignment to a whole
local variable, borrows a temporary along an *extending path*, the temporary is
*extended*: it lives until the scope holding the statement ends, which is its
block, or the whole statement for an `if`, `for`, or `switch` initial statement.
It is dropped there with that scope's locals in reverse order of creation, so
after a local it initializes and before anything declared earlier. The path
starts at the value the local receives and goes on through:

- `&` and `&mut`, which borrow their operand;
- slicing an array, string, or dynamic array, which borrows the operand, and
  reslicing a view, which goes on into the view;
- an implicit conversion to a view, or that conversion written as `T(v)`: a
  `string_view` or `[]T` of an owner, the `^T` of a box, or a `dyn proc` view
  of a capture value, each of which borrows the converted value;
- a `dyn` or `dyn proc` conversion of a pointer, which views what the pointer
  borrows, so the path goes on into the pointer;
- a field, an element, or a box's payload, which is part of the temporary
  holding it.

A call ends the path, a method call with a `self: ^` receiver included, and so
does a field of a literal. A `for` update and a deferred statement extend
nothing, since each runs again without leaving its scope. A loop body is a block
of its own, so a temporary extended there ends with each iteration.

A compound assignment to a whole local that falls back to its
[binary operator](#operator-declarations) is an assignment to that local, and
the operator's result is the value the local receives: `s += tag` with `s` a
`string_view` keeps the `string` the operator returns. A field, an element, or a
parameter keeps no temporary, so the same compound assignment to one is
rejected.

```loke
p := &Point{1, 2};                       // lives until the block ends
items := [dynamic]int{1, 2, 3}[:];       // the dynamic array lives with `items`
```

A borrow derived from a local root cannot be returned:

```loke
bad :: proc() -> []int {
	local := [dynamic]int{1, 2, 3};
	return local[:]; // ERROR: `local` ends when the procedure returns
}
```

A borrow returned from storage reachable through a borrowed parameter derives
root provenance from the borrowed arguments that its procedure result contract
names. A call through a plain procedure type conservatively uses every borrowed
argument:

```loke
first_half :: proc(values: []int) -> []int {
	return values[:values.len()/2];
}

numbers := [dynamic]int{1, 2, 3, 4};
view := first_half(numbers[:]); // borrows `numbers`

bad := first_half([dynamic]int{1, 2, 3, 4}[:]);
fmt.println(bad.len());
// ERROR: the result outlives the temporary argument, which ends with the
// statement that built it
```

Passing that same slice to something that consumes it within the statement is
allowed, because the borrow never escapes the expression:

```loke
fmt.println(([dynamic]int{1, 2, 3, 4}[:]).len()); // fine
```

A [slice literal](#slice-literals)'s backing array is always extended, whatever
takes the slice, so `first_half([]int{1, 2, 3, 4})` may outlive its statement. A
`[dynamic]T` temporary is extended only along a path, and a call is not one.

The default parameter binding itself is a read-only value the callee cannot
outlive, whatever its type: storage a managed owner holds stays the caller's,
and the callee only borrows it for the call. Taking `&parameter`, slicing it, or
viewing storage it owns borrows that value and cannot produce a returned borrow.
The immutable loan invalidates nothing, so several may be live at once.

An `inout` parameter, a `^T` parameter, and a [`self: ^`
receiver](#receiver-forms) all designate the caller's value, so a borrow
returned from one derives from the caller's root. That is what lets
`proc(self: ^) -> []T` hand back a view of the receiver's own inline storage.

Where a procedure has several borrowed arguments, the result contract below
records which of them a returned borrow derives from; a procedure value retains
this precision when its type carries that contract.

A procedure hands an allocation it made to its caller as an owner, such as a
[`Box(T)`](#owned-values), whose region provenance follows the result. A checked
pointer is a borrow, so it cannot carry an allocation out of the procedure that
made it.

#### Procedure result contracts

Each named Loke procedure and generic instantiation has a result-provenance
contract with two independent components when applicable:

- root provenance: borrowed parameters, static storage, `thread_local` storage,
  or unknown root provenance;
- region provenance: allocator parameters, the region dependency of a moved or
  shared owner, a non-resettable static region, or unknown region provenance.

Where a parameter reaches a borrow through its own [carrier
paths](#values-that-contain-borrows), the summary records which of those paths
the result may name, so a helper returning one field of a record argument
substitutes that field's root rather than everything the argument holds.

The summary distinguishes borrowing a parameter's storage from reading a value
stored there. `return values[:1]` borrows the caller's storage;
`return values[0]` copies an element. A copied `string_view` keeps only the
element's borrow, without suspending a mutable argument, and a copied mutable
carrier is a [reborrow](#weakening-and-reborrows) of the stored one. This distinction
applies at every nesting depth, and the result cannot outlive the storage its
elements borrow:

```loke
first :: proc(values: []string_view) -> string_view { return values[0]; }

arr := [2]string_view{"b", "a"};
xs: []mut string_view = arr[mut :];
low := first(xs);  // borrows the literals, not `xs`
xs[0] = "c";       // fine
fmt.println(low);
```

A value read through a parameter keeps which path of the pointee its first load
goes along and, where each load between the first and the last reads the one
carrier its storage holds, which path its last goes along below that first path:
`nest^.two^.q`, with `nest: ^Nest` and `two: ^Two`, names `q` of what `two`
points at, not the `p` beside it. A result that is `w^.two^.q` or `w^.other^.p`
names `q` below `two` and `p` below `other`, and neither `p` below `two` nor `q`
below `other`. A record passed by value or `inout` holds the first of these carriers
itself, so what is read below it keeps which of them that is instead.

At a call, actual argument roots and allocator regions replace the corresponding
parameters. The contract is transitive, independent of declaration order, and
specific to each concrete generic instantiation. It does not change the runtime
ABI.

An inferred callback type retains the declaration's result contract, including
carrier paths, roots, and allocator-region dependencies. Indirect calls through
that type preserve the same provenance as direct calls.

```loke
choose :: proc(input, scratch: []int) -> []int { return input; }
Chooser :: type_of(choose);

apply :: proc(callback: Chooser, input: []int) -> []int {
	scratch := [2]int{7, 8};
	return callback(input, scratch[:]); // result derives only from input
}

callback := choose; // also retains the inferred contract
```

`type_of(choose)` makes the inferred contract part of the public API. An
exported alias of it can type parameters, fields, containers, and results, and
copies and generic forwarding preserve it. Changing which storage a published
procedure may return can therefore break clients that rely on its previous
contract.

- Contracts refer to concrete declarations or generic instantiations; aliases of
  the same contract share type identity.
- A different declaration may be substituted when its result dependencies fit
  within the destination's contract, including each independently tracked result
  field. A value's own backing dependency is compared with the corresponding
  backing dependency, separately from its payload fields or elements.
- These bounds are checked after inference settles, even for forward and
  recursive declarations. The usual parameter-mode, escape-level, and
  allocator-reset checks also apply.

A plain written `proc(...) -> T` signature has no inferred result contract.
Converting to it explicitly weakens the callback's type; converting back cannot
recover the lost promise. An API that needs a stable, body-independent bound
writes [`@(escape=none)`](#escapelevel) on the parameters its result never
borrows. Such a written type is the recommended public callback contract;
`type_of` is for a bound it cannot express, such as one field of an argument or
an allocator region.

A conditional between distinct inferred callback types with the same plain
signature carries both contracts: a call through it may return whatever either
declaration may. The joined contract is its own type, printed with both names
(`[result contract: a | b]`); it does not depend on branch order, and a
procedure assigned to it later must fit the join like any other contract-bearing
destination. If either branch has a plain type, the conditional has the plain
type. An expected callback type still constrains both branches instead.

At a call through a plain procedure type, a returned pointer, slice, view, or
[`inout` result](#inout-results) conservatively derives from every borrowed
argument the type does not exclude with `@(escape=none)`, and from whatever
those arguments' storage holds, of which it may be a copy (unknown root
provenance if there is none). An
owning result retains the region provenance of every moved owner and allocator
argument, and so does every argument the call may write. A result through a
procedure value also has the region provenance of the result of every procedure
of its type that the program uses as a value, as under [Inferred
effects](#inferred-effects). Where none of these gives one, as through a `dyn`
slot with no such argument or a value no procedure of the program can be, its
region provenance is unknown. Foreign results likewise begin with unknown
provenance unless a wrapper establishes an owned resource.

Allocator-wide invalidation is the one effect propagated through arbitrary
ordinary procedure wrappers. A parameter marked
[`@(allocator_reset)`](#allocator_reset) states that a successful call may end
every allocation in that allocator region. At the call, the compiler rejects the
reset while a value or checked borrow from the region is live.

#### Escape levels

What a call may keep of one argument is written on the parameter as
`@(escape=<level>)`, with four totally ordered levels:

| Level | The call may leave behind |
|---|---|
| `none` | nothing that depends on this argument, not even a result |
| `result` | a result may borrow it; this is the default |
| `stored` | it may also be retained in storage the caller owns |
| `static` | it may also be retained in storage that lasts for the whole process |

On a `move` parameter the level bounds where the owner itself may be kept; see
[Allocator regions and region
provenance](#allocator-regions-and-region-provenance).

The level bounds the body. Retaining an argument beyond its declared level,
including returning a borrow of an `@(escape=none)` parameter, is rejected at
the parameter's declaration.

The level belongs to the procedure type, as
[`@(allocator_reset)`](#allocator_reset) does, which is what makes it useful
where there is no body to infer from. A `none` parameter keeps a scratch
argument out of the result of a call through a procedure value, a
procedure-typed parameter, or a generic instantiation.

Escape levels are part of procedure type identity. A procedure may convert to a
type with the same or a higher level, but not a lower one, with one exception: a
procedure with an inferred result contract converts to a type that marks an
unwritten parameter `none` when its result never borrows that parameter. That is
checked once inference settles, and a result that may borrow it is rejected at
the conversion. `stored` and `static` are never inferred. A call uses the
contract of the procedure value's current type.

`@(escape=...)` describes what a call keeps of a *borrow*. Writing it on a
parameter whose type reaches no borrow carrier is an error rather than a no-op.

#### Retaining a borrow

A borrow written into storage that outlives the statement writing it is
**retained**. Three destinations are checked:

- `static` and file-scope storage, which lasts for the whole process;
- `thread_local` storage, which lasts as long as its thread;
- storage the caller owns, reached through an `inout` parameter, or through a
  `^mut T` or `[]mut T` the call received.

A destination is a place: it may be a global field, container element, or
storage reached through a pointer. A destination reached through a carrier uses
every root that carrier may name.

An [atomic operation](#concurrency-and-the-memory-model) writes through a
read-only borrow, so an `Atomic(T)` whose `T` can hold a borrow is a
destination wherever it is reached: as a borrowed receiver or through a `^T` as
through a `^mut T`, in the element a `foreach` lends, and in what a box, dynamic
array, map, or shared handle there owns. An ordinary parameter shares what it owns
with the caller, so an atomic that a `Box(T)` parameter owns is in storage the
caller owns, and one that a parameter holds inline is not. `store`, `exchange`, and `compare_exchange` retain the value
they write as an assignment to the atomic would, and what `load`, `exchange`,
and `compare_exchange` return borrows what the atomic held:

```loke
latest: static sync.Atomic(Option(^Config)) = {};

publish :: proc() {
	local := Config{};
	latest.store(.some(&local));   // ERROR: `local` does not outlive `latest`
}
```

Locals, temporaries, and literal backing arrays end with the frame. Static and
materialized storage outlive every destination. `thread_local` storage satisfies
only thread-duration retention. An allocation lives until released; unknown
provenance proves no lifetime.

A parameter's declared escape level determines where it may be retained:
`@(escape=stored)` permits caller-owned storage, and `@(escape=static)` permits
static or thread storage. The body is checked against that level; the call site
checks the actual argument's lifetime.

At a call, `stored` or `static` means the callee may write the argument's
borrows into any compatible mutable destination it receives. Each destination
then applies the same lifetime rule as direct assignment. Static and
thread-local destinations require a source that outlives them. A `static`
argument may also be left in each global the call [may
write](#global-write-effects), so the caller's later use of such a global, before
it assigns the global again, uses the argument's borrows:

```loke
keep :: proc(destination: inout Holder, @(escape=stored) values: []int) {
	destination.view = values;
}

held: Holder = {};
{
	numbers := [3]int{1, 2, 3};
	keep(inout held, numbers[:]);
}
fmt.println(held.view[0]); // ERROR: `numbers` has ended
```

A call may also store a borrow its argument holds through another carrier the same
argument holds. That is a retention at the call, whatever level the parameter is
written with: each borrow the call may move must outlive each storage it may move
it into.

```loke
Pack :: struct { dest: ^mut Holder, src: []int }
forward :: proc(p: ^mut Pack) { p^.dest^.view = p^.src; }

held: Holder = {};              // at file scope

fill :: proc() {
	numbers := [3]int{1, 2, 3};
	pack := Pack{&mut held, numbers[:]};
	forward(&mut pack);         // ERROR: `numbers` does not outlive `held`
}
```

A [`dyn` view](#borrowed-dynamic-interface-values) the call receives is such a
destination when one of its slots, or the signature of a [callable
view](#borrowed-callable-views), marks a parameter `stored` or `static`: the
method behind the view may keep that argument in the view's subject. This holds
for a read-only view too, since the subject's type is hidden and a `self: ^`
method stores through an atomic. A view with no such slot is no destination.

Writing a value into its own root, as `self.rest = self.rest[n:]` does, is not a
retention. A root outlives itself.

A parameter's new borrow of its own storage is the exception.
`h.view = h.items[:]` leaves the caller's storage borrowing itself, which the
caller must know to stop the value outliving that storage, so it is a retention
of `h` and needs `@(escape=stored)`. At a call, a `stored` argument that is also
a mutable destination may land in itself, and in what its own carriers lead to,
however the argument names it, as `&mut p^`, `inout p`, and the receiver of
`p^.keep()` do:

```loke
Holder :: struct { items: [4]int, view: []int }
point :: proc(@(escape=stored) h: ^mut Holder) { h.view = h.items[:]; }

make_holder :: proc() -> Holder {
	a: Holder = {};
	point(&mut a);
	return a; // ERROR: `a.view` borrows `a`, which ends when this procedure returns
}
```

#### Inferred effects

Some checks ask what a call may do beyond what its signature says. A procedure's
**effects** are sets of facts the compiler infers over the whole program, with no
annotation; an effect is not part of a procedure's type.

| Effect | Its facts | What reads it |
| --- | --- | --- |
| [write](#global-write-effects) | file-scope, `static`, and `thread_local` storage it may write, invalidate, or borrow mutably | a borrow live across a call, the race warning, and [a task's window](#globals-while-tasks-run) |
| [read](#global-write-effects) | the same storage it may read, or borrow read-only, by name | a mutable borrow live across a call, and what [a task reserves](#globals-while-tasks-run) |
| [release](#borrows-between-globals) | the storage of a global it may release while another global holds a borrow of it, and the globals whose borrows it may use | a borrow one global holds of another's storage |
| [reach](#globals-while-tasks-run) | the globals whose stored carriers it goes through, and the parameters it goes through in a window of its own | a task's window, and a call given what a global stores |
| [allocator use](#allocators-and-tasks) | the regions it may operate on, per parameter and captured region | a task's reservation |
| [pooled join](#parallel-blocks) | the `thread_local` storage tasks spawned in pooled blocks below it may write | a borrow held across the join |

Each effect is computed the same way. A call takes the union of its callee's
effects, directly or through further calls, and implicit calls contribute where
they run:

- `hook(drop)` at scope exit, a `move` parameter's return, explicit `drop`,
  replacement assignment, container element removal, temporary cleanup at the
  end of a statement or extended block, and panic unwinding. A map's `remove`
  drops the key it stored, and its `find_or_insert` and `try_insert` the element
  they do not keep;
- `hook(convert)` at its conversion;
- a type's own `hash` and `==` where the language hashes or compares it: a
  structural `==`, a `switch` testing a value, and a map operation on a key;
- a type's own `<` where `sort` or `reverse_sort` orders it;
- every `format` method printing may reach, since erased types are known only
  at runtime.

A call through a value takes the union over every procedure the value may hold.
A procedure value or [`dyn proc` view](#borrowed-callable-views) a procedure
received as a parameter runs what its caller passes, so a call passing a named
procedure for a parameter its callee calls, directly or by passing it on, takes
that procedure's effects, as does one passing a view converted there from a named
procedure or a capture literal, which runs that procedure or the literal's `call`;
one passing a local takes the effects of each procedure or view the local may
hold. Any other call through a procedure value, a procedure literal called where
it is written among them, may run any procedure of a compatible type, and a `dyn`
call any witness the program builds for that slot, so each takes the union of
their effects. A `dyn` view converted where it is called runs what its concrete
value supplies: its type's method, the procedure a callable view holds, or a
capture literal's `call`.

#### Global write effects

A borrow of a global must remain valid across calls. Each procedure has an
inferred **write [effect](#inferred-effects)** listing the file-scope, `static`,
and `thread_local` storage it may write, invalidate, or borrow mutably, directly
or through calls.

Copy hooks cannot write globals and add no write effect; see
[Lifecycle hooks and resource types](#lifecycle-hooks-and-resource-types).
Foreign writes and writes through pointers or views stored in globals are
excluded; see [What is not checked](#what-is-not-checked).

A call counts as a write to every global in its effect, after its arguments
have been borrowed. A borrow still live across the call therefore conflicts
just as it would with a direct write:

```loke
cache: [dynamic]int;

reset :: proc() { cache.clear(); cache.shrink(); }
first :: proc(values: []int) -> int { reset(); return values[0]; }

total := first(cache);          // ERROR: `cache` cannot be modified by `first` here
view: []int = cache;
reset();                        // ERROR: a read-only slice of `cache` is still in use
fmt.println(view[0]);
```

A `foreach` over the [iteration protocol](#iteration-protocol) calls `iter` once and
`next` at each step, and drops the iterator when the loop ends, and each of these
counts as a call there. So does every other `hook(drop)` a statement runs without
naming it: of a temporary, where it ends, and of an element or payload a `try_`
operation may be left with when it runs out of memory.

What a call leaves of a global in an argument, or hands back, borrows that global as
the same borrow written in the caller would, whichever procedure a call through a value
may run:

```loke
rows_into :: proc(out: ^mut []int) { out^ = cache[:]; }

rows: []int = {};
rows_into(&mut rows);
reset();                        // ERROR: `rows` still views `cache`
fmt.println(rows[0]);
```

The effect covers a value parameter, whose managed storage is shared with the
caller for the call, as much as a view. Since no variable is [public](#public), a
caller borrows another package's storage only through a procedure's result, whose
[result contract](#procedure-result-contracts) shows the static provenance.

Each procedure also has an inferred **read effect** listing the same kinds of
storage it may read, or borrow read-only, by name, directly or through calls.
It also takes in each `hook(copy)` a copy in the procedure may run: a copy
hook may read a global, and how many implicit copies run is unspecified, so every
place a value is copied counts, including one [last-use
transfer](#last-use-transfer) may turn into a move. A copy's hook is handed the
value it copies, so what that value holds is borrowed across the hook, whether or
not the value or its copy is used again. Foreign reads and reads through pointers
or views stored in globals are excluded, as such writes are.

A call counts as a read of every global in its read effect, after its arguments
have been borrowed. Under [the one rule](#capabilities-and-the-one-rule) only a
mutable borrow conflicts with a read, so a mutable borrow of the global still
live across the call is an error, while a read-only borrow beside the call, and
a mutable borrow whose last use came before it, are not. Both effects name whole
globals, so a mutable borrow of one field conflicts with a callee that reads
another:

```loke
counter: int;

bump :: proc(p: ^mut int) { p^ = counter + 1; }
peek :: proc() -> int { return counter; }

bump(&mut counter);             // ERROR: `counter` cannot be read by `bump` here
shared := &counter;
n := peek();                    // a read beside a read-only borrow
fmt.println(shared^ + n);

Tagged :: struct { p: ^mut int }  // with a `hook(copy)` that reads `counter`

t := Tagged{&mut counter};
u := t;                         // ERROR: `counter` cannot be read by its hook here
```

A call is neither a write nor a read of a [`@(synchronized)`](#synchronized)
variable, whose package vouches for every access to it. A borrow of one stays
valid across a call that writes, reads, or borrows it again, as it does beside
another thread's; what one body does to the variable by name is still checked.

```loke
@(synchronized) console: Console;   // file scope; `Console` owns no storage and serializes its writes

handle :: proc() -> ^mut Console { return &mut console; }

first := handle();
second := handle();             // allowed: no write of `console` where `first` is live
first.put("a");
second.put("b");
```

The vouching covers each access, not how long storage lasts. A call that may
write the variable still ends a borrow of a
[managed](#managed-values-and-storage) part of it, or of anything inside one,
such as a dynamic array's elements or a string's bytes: the write may release
that storage, and no lock keeps a borrow on the same thread valid across it. A
borrow of the variable's other bytes, or of what a pointer or view stored in it
names, is not ended, and a call that only reads the variable ends none.

```loke
Recent :: struct { count: int, lines: [dynamic]string }

@(synchronized) recent: Recent;

forget :: proc() { recent.lines.clear(); recent.lines.shrink(); }

n := &mut recent.count;
forget();                       // allowed: `count` is the variable's own bytes
n^ += 1;
last := &recent.lines[0];
forget();                       // ERROR: `recent` cannot be modified by `forget` here
fmt.println(last^);
```

The write effect also warns about likely data races. Passing a named procedure that
may write file-scope or `static` storage to a
[`@(cross_thread)`](#cross_thread) parameter produces a warning. This applies to
the entry of `core:thread`'s `spawn` and to other marked parameters, since the
entry may call them.

Callback effects are attributed as follows:

- A procedure value received as a parameter is reported where it crosses the
  thread boundary. Calling it, copying it to a local, or forwarding it to a
  helper does not add its writes to the entry's warning. A wrapper's trampoline
  is therefore reported only for its own writes.
- Assigning a named procedure, or a `dyn proc` view converted from one or from
  a capture literal, to a parameter or local adds that procedure's possible
  effects.
- A value written another way, such as through `&mut` or `inout`, may call any
  procedure of its type. The same conservative rule applies to bindings not
  introduced by a declaration in the body, such as loop bindings, and to
  procedure values obtained by any other means.

The warning excludes `thread_local` storage, atomic operations, storage reached
through a `thread.Mutex` or `thread.Monitor` guard, and
[`@(synchronized)`](#synchronized) variables, whose package vouches for every
access. It cannot detect races outside the effect analysis, such as writes
through pointers or views. In a `parallel` block, a task's shared global
writes are errors, as is the parent's write of a global a running task
reserves, and access through stored pointers and views is also checked; see
[Globals while tasks run](#globals-while-tasks-run).

#### Borrows between globals

One procedure may leave a borrow of what a global owns in another global, for later
ones to use. No statement of those shows the borrow, so each procedure is
checked as though every global held, when it begins, whatever any procedure of the
program may leave there of another global's storage.

Such a **standing borrow** says only that its storage lasts. While what the global
held may still be used, that storage may not be released, by the procedure or by a
call it makes, and it may be read and written in every other way:

```loke
table: [dynamic]int;
shown: []int;

set_up :: proc() { table.append(1); shown = table[:]; }
wipe :: proc() { table.clear(); table.shrink(); }
total :: proc() -> int { return table[0] + shown[0]; }

draw :: proc() {
	table[0] += 1;              // allowed: no storage is released
	wipe();                     // ERROR: `shown` may still view what `table` owned
	fmt.println(total());
}

refresh :: proc() {
	wipe();                     // allowed: `shown` is assigned before it is used
	set_up();
	fmt.println(total());
}
```

- Released is the managed storage that an assignment, or an operation that adds or
  removes elements, may give back, with everything below it. Writing an element, sorting,
  and exchanging elements release nothing the elements do not own.
- A use is one by name, or one a called procedure makes. Assigning the whole global,
  on every path, ends what it held.
- A procedure that releases the storage and leaves the borrow in place is accepted, and
  what calls it may not use that global until it is assigned.
- Code outside the program may call a procedure with a foreign [calling
  convention](#calling-conventions), so when one returns, no global may hold a borrow
  of what it released.
- Nothing ran before the program's `main`, or before a [test](#test-procedures),
  unless another procedure calls it. There every global holds what it was declared
  with.
- Every procedure counts, whether or not the program calls it, and in whatever order. A
  borrow is of the place it was taken from, so one of `a.items` does not keep `b.items`.

What a procedure does with a borrow it takes itself is checked in full, as in every
other place.

### What is not checked

The analysis is local to one procedure body, together with the recorded summary
and declared levels of the procedures that body calls. Storing a borrow in a
record field, container, global, or callback state is part of what it checks;
see [Values that contain borrows](#values-that-contain-borrows) and [Retaining a
borrow](#retaining-a-borrow). These cases remain the programmer's
responsibility:

- dereferencing `rawptr`, `[^]T`, or a `^T` with unknown provenance;
- pointers or views manufactured or stripped of provenance through
  `core:unsafe`;
- a copy between two places that share some of their bytes but not all, which
  only a pointer converted into the middle of other storage can name: an
  assignment or initialization of a struct, array, or union from such a place
  is undefined behavior;
- aliases hidden by foreign code, and what a foreign procedure retains of a
  borrowed argument after it returns;
- transferring unchecked addresses between threads, and anything handed to
  another thread by a procedure whose parameter does not carry
  [`@(cross_thread)`](#cross_thread), such as a foreign one; and keeping a
  `thread_local` borrow past the end of its thread;
- concurrent access to the same storage, beyond the warning for a spawned
  entry's writes under [Global write effects](#global-write-effects), the
  exclusive access a [`@(synchronized)`](#synchronized) field requires, and the
  checks on a `parallel` block's tasks under [Structured
  concurrency](#structured-concurrency). A data race is undefined behavior, and
  there are no implicit `Send`/`Sync` interfaces:
  [`Atomic(T)`](standard-library.md#coresync) makes one location's accesses
  race-free and nothing else;
- an owner backed by a file-scope or `static` `mem.Arena`, moved into a thread
  `core:thread`'s `spawn` starts: region provenance does not name such a region,
  so the thread and its spawner may both allocate from it. A `parallel` block's
  task reserves such a region as one of unknown provenance;
- which thread releases the last [`Shared(T)`](#shared-ownership) handle, and
  therefore which thread runs `T`'s `drop` and uses the control block's
  allocator;
- everything [`unsafe.free`](#the-unsafe-package) releases.
- a global written or read through a pointer or view to it that was itself
  stored in a global, or by foreign code, while a borrow of it is live;
- what a called procedure writes through a pointer or view that it reads from a
  global, and was not given, while a borrow of what that leads to is live. A
  write through one in the body that holds the borrow [is
  checked](#weakening-and-reborrows).
- the validity of bits an unchecked route hands back as a value, and whether
  storage declared with `---` has been written before it is read; see [Invalid
  representations](#invalid-representations).

If a view has no locally provable lifetime, make an owned copy with `clone`, use
`Shared(T)`, or keep the lifetime correct as an explicit unsafe obligation.

### The `unsafe` package

Operations that discard or manufacture provenance, or that assert a liveness the
compiler cannot see, live in `core:unsafe`. It is an ordinary package; its
visible import is the review mechanism.

```loke
import "core:unsafe";

raw := unsafe.raw_data(bytes);       // checked provenance is discarded
view := unsafe.cstring_view(raw);    // programmer promises the lifetime
unsafe.free(block, allocator);       // programmer promises the allocation
```

Four unchecked operations are language syntax rather than members, and are valid
only in a file that imports `core:unsafe`. Three give an unchecked address a
usable shape, and one trusts storage the compiler cannot see filled:

- an explicit conversion to `^T` or `^mut T` from `rawptr`, from a C pointer, or
  from a pointer to a different pointee;
- an explicit conversion to a C pointer from `rawptr`, or from a C pointer or a
  pointer to a different element;
- indexing or slicing a C pointer;
- leaving a variable uninitialized with [`x: T = ---`](#built-in-values).

A conversion to `^T` or `^mut T` from `rawptr` or a C pointer, and
`unsafe.cstring_view`, panic when the address is null, so checked code never
holds a null reference.

Everything else stays ordinary code: a conversion to `rawptr`, or from `^T` to
`[^]T`, only loses provenance, and weakening `^mut T` to `^T` is checked.
Declaring a foreign procedure that takes or returns a C pointer needs no import
either; using the pointer it returns does. A file in a `base:` package, which is
the language's own runtime and cannot import `core:`, is exempt. Any other file
is rejected at each such operation, with a diagnostic naming it.

```loke
escape :: proc() -> ^mut int {
	local := 5;
	r: rawptr = &mut local;
	return (^mut int)(r);   // ERROR without `import "core:unsafe"` in this file
}
```

`unsafe.new(value, allocator := mem.default_allocator())` allocates storage for
one `T`, takes `value` into it as [`box`](#owned-values) does, and returns its
address as a `[^]T`. Nothing owns that allocation: the value is never dropped
and the storage is never released unless the program does it, and the address
carries no provenance. `unsafe.try_new` takes the same arguments and returns
`Result([^]T, Allocator_Error)`. An expected `[^]T` or `Result([^]T,
Allocator_Error)` gives `value` an expected `T`, as an expected `Box(T)` does for
`box`. A handle over an opaque control block, `Shared(T)` among them, allocates it
this way.

`unsafe.free(pointer)` and `unsafe.free(pointer, allocator)` release the
allocation a `[^]T` or `^mut T` names, sized by its element type. They do not
drop the value, and they check nothing: the caller promises that the pointer is
the base of an allocation of that type from that allocator, that nothing still
refers to it, and that it is released once.

#### `unsafe.transmute`

`unsafe.transmute(T, value)` reads the storage of `value` as a `T`. Its first
argument is a type, as `size_of(T)`'s is, and it needs no addressable operand:

```loke
f := f32(123);
u := unsafe.transmute(u32, f);
```

This is akin to C's `*(uint32_t *)&f`. Reinterpreting bits is not a safe,
universally valid conversion, so it is explicit and belongs to `core:unsafe`.

The compiler checks the shape of the conversion and nothing else. The source and
destination must be the **same size**, and both must have a **trivial
lifecycle**: no copy or drop hook, no managed owner, and recursively
bitwise-copyable. Neither side may be or contain a reference (`^T`, a slice, a
`string_view`, or a `dyn`), because a bit cast would hand back a
borrow the compiler never saw loaned. This prevents a bit cast from duplicating
an owning representation or manufacturing a value whose cleanup invariant was
never established.

Producing a valid destination representation is the caller's obligation. During
compile-time evaluation, a bit pattern that is not a value of the destination
type is a compile-time error. The same invalid pattern at runtime is not
diagnosed: the result is undefined behavior, and [Invalid
representations](#invalid-representations) lists which destination types have
one.

[Compile-time evaluation](#compile-time-procedure-evaluation) reads the source's
storage byte by byte, little-endian, so a constant of any shape the checks admit
(a scalar of any width, an array, a SIMD vector, or a struct of them) converts.
Padding between or after fields holds no value, and a result that would read it
is a compile-time error. A union, whose [layout](#representation) is the
compiler's, and an [`Uninit(T)`](#uninitialized-capacity), whose storage holds
no value, have no compile-time meaning on either side. Neither does a
source that is or contains a `typeid_of(T)` constant, which has no number until
the program's types are numbered ([`type` and `typeid`](#type-and-typeid)); a
`typeid` built from a bit pattern converts both ways.

Pointer destinations are limited to `rawptr` and C pointers, and the result is
unchecked: dereferencing it is valid only when the input bits already describe
suitably aligned, live storage of the destination pointee type.

#### Uninitialized capacity

A fixed-capacity container reserves storage for `N` elements and holds fewer,
and a slot of a queue or of a control block is empty until something is put in
it. That storage is **capacity**: bytes that hold no value. A field of type `T`
or `[N]T` cannot express it: every part of such a field is a value, so the
record needs a zero for `T` it may have no use for, and its generated copy and
drop visit all of it.

`Uninit(T)` is storage for a `T` that holds no value. It has `T`'s size and
alignment, and `T` is any type, a fixed array among them:

```loke
Small_Array :: struct($T: type, $N: int) {
	@(private) items: Uninit([N]T),
	@(private) count: int,
}
```

Whether the storage holds a value, and in which of its parts, is known only to
the code around it. So an `Uninit(T)` has none of what a value has:

- It has a zero value whatever `T` is, and `Uninit(T){}` is its only literal. A
  record holding one imposes no zero-value requirement on `T`: an empty
  `Small_Array(T, N)` is as free of `T` as an empty `[dynamic]T`.
- Dropping it does nothing. A value still in the storage is not released.
- It is copied bit for bit where `T` has a trivial lifecycle, and has no copy
  otherwise. What holds storage that has no copy has no generated copy either,
  as with a [move-only](#move_only) part. Unlike one with a move-only part, a
  record whose field is such storage, or a fixed array of it, may declare a
  [`hook(copy)`](#lifecycle-hooks-and-resource-types), and is copied by it.
- It has no `==` and no generated hash, it prints as its type's name with no
  contents, and it has no [compile-time](#compile-time-procedure-evaluation)
  value to compare or reinterpret.
- It carries what `T` borrows and the [allocator
  regions](#allocator-regions-and-region-provenance) `T` is in, as a field of
  type `T` does, so a borrow written into it stays tracked.

The record around the storage therefore says what it holds: its `hook(drop)`
releases the values in it, and its `hook(copy)` clones them.

Three `core:unsafe` operations reach the storage, and nothing else does:

```loke
unsafe.write(self.slot, move(value));       // the storage becomes a value
taken := unsafe.take(self.slot);            // the value leaves the storage
items := unsafe.storage(&mut self.items);   // the storage, lent as a `^mut [N]T`
```

`unsafe.storage(pointer)` takes a `^Uninit(T)` or a `^mut Uninit(T)` and gives a
`^T` or a `^mut T` to the same storage. It is the borrow of a field, checked as
`&place` and `&mut place` are, and it claims nothing about what the storage
holds: reading a part of it that holds no value is
[undefined](#invalid-representations), so a container indexes and slices only
the slots it has written.

`unsafe.write(place, value)` stores into a place holding no value, so nothing is
dropped first. The value is [taken as an initialization
takes it](#value-semantics-and-the-ownership-rule). The place is evaluated once,
then the value, and then the place is filled, as the destination and replacement
of an [`exchange`](#exchange) are: the value may read the place, a place in
storage a dynamic array, a map, or a box owns is reserved while the value is
evaluated, and a place reached through a pointer
[retains](#retaining-a-borrow) what the value borrows. Nothing is read out of
the place, so what it held before is not used again.

`unsafe.take(place)` reads the value out and runs no cleanup for what is left
behind. The result is owned by the caller like any other value, and it keeps what
the value borrowed and the [allocator regions](#allocator-regions-and-region-provenance)
it was in. Afterwards the
storage holds the bits of a value that no longer exists, and reading it again as
one is undefined.

For both, a place of type `Uninit(T)` stands for its storage: `write` takes a
`T` into it and `take` gives one. Any other place is itself, so both also reach
an element of the array `unsafe.storage` lends, and a field or element of an
ordinary record whose value the code has taken out.

Both refuse a bare variable of any other type. A variable's liveness is tracked,
so `move` takes its value out and an ordinary assignment puts one back; reaching
past that with an unchecked operation could only contradict what the compiler
already knows. A variable of type `Uninit(T)` is live as the storage it is, which
says nothing of what it holds.

Neither operation keeps a count. A container writes and then lengthens, because
a cloning write can fail, and shortens before it drops what it took, because a
drop hook can panic. That order is what keeps its count accurate at every point
a panic can unwind from, where its `hook(drop)` reads it.

Everything in `unsafe` is a promise by the programmer that the compiler cannot
verify. It does not make the underlying storage owned or extend its lifetime.

#### Invalid representations

A type's **representations** are the bit patterns its storage holds when it
holds a value. Some types also have bit patterns that are no value of the type.
Checked code never produces one: a conversion validates its input or panics, a
literal is checked, and a type's constructors establish its invariants. The
unchecked routes are [`unsafe.transmute`](#unsafetransmute); a
[foreign](#foreign-abi-safe-types) parameter, result, or variable; a write
through `rawptr`, a C pointer, or foreign code; and reading storage that holds
no value: a part of [`x: T = ---`](#built-in-values) that nothing has written,
[capacity](#uninitialized-capacity), or a place after `unsafe.take`.

Producing a value whose bits are not a representation of its type, or reading
storage that holds no value, is **undefined behavior**, exactly as a [data
race](#concurrency-and-the-memory-model) is, from the point the value is
produced. It is not an unspecified value: no bounded set of outcomes is
promised, two reads of the same storage need not agree, and a `switch` over such
an enum need not run any arm. The obligation lies on the unchecked operation
that let the bits in, the `transmute`, the foreign declaration, the `---`
declaration, or the raw write, and the compiler may assume that every value it
reads is a value of its type. That `---` storage has "unspecified contents"
means that nothing is promised about it until another party writes it, not that
a read yields some value. Where [compile-time
evaluation](#compile-time-procedure-evaluation) can see the pattern it is a
compile-time error; at runtime nothing is diagnosed.

These types have invalid representations:

- `bool`: every byte other than `0` and `1`;
- an enum: every backing-integer value that is not a declared member, which is
  why an unknown value [stays an integer](#integer-conversion) until
  `Enum.from_int` validates it;
- a [non-null type](#types-with-no-zero-value), `^T`, `^mut T`, a procedure
  value, `dyn I`, `dyn mut I`, `cstring_view`, `Box(T)`, and `Shared(T)`, with
  a null address word. An `Option` of one, which stores the
  payload alone (see [Representation](#representation)), adds no invalid
  representation of its own: its null word is `.none`;
- a union: storage that records none of its variants, or a payload that is not
  a value of the variant recorded. Which bytes record a variant is
  [the compiler's choice](#representation);
- `string` and `string_view`: bytes that are not valid UTF-8, or a pointer and
  length that do not describe that many readable bytes; `cstring_view`: an
  address with no zero terminator in readable storage; a slice, dynamic array,
  or map whose header does not describe its storage;
- a struct, fixed array, SIMD vector, or `distinct` type: an invalid
  representation in any part or lane.

These have none, so every bit pattern is a value: integers; floats, every NaN
payload included; `rune`, a distinct 32-bit integer type, so a value that is not
a Unicode scalar value is a `rune` all the same, and the text operations that
need a scalar value say what they do with one, as
[`string.from_runes`](#string-type-conversions) returns `.none`; `typeid`, whose
zero and every id no type of the program has are values that
[`type_info_of`](#type-and-typeid) answers with its `Invalid` entry; `rawptr` and C
pointers, whose null and dangling addresses are values that may not be
dereferenced (see [Address operator](#address-operator)); and plain structs,
fixed arrays, and vectors of these. Reading storage that holds no value is
undefined for these types too: that it would hold a value if it held anything
does not make an unwritten part readable.

# 9. Packages & Visibility

*Grammar: [Source files](grammar.md#source-files).*

## Packages

A Loke program contains one or more packages. A Loke source file uses the
`.loke` extension. A package is a directory of source files. Every file declares
its package, and all files in a directory must name the same one, for example
`package main;`. An executable starts at the `main` procedure of package `main`.

### Program entry and exit

An executable is built from a package named `main` containing exactly one
procedure named `main`. Its signature is `main :: proc()`,
`main :: proc() -> i32`, or `main :: proc() -> F` for a [fallible
union](#typed-fallibility) `F` whose success variant carries nothing or carries
`Unit`, such as `Status(E)` or `Result(Unit, E)`: no parameters, the `loke`
calling convention. Command-line arguments are read from
[`os.args`](standard-library.md#osargs). When `main`
returns normally, the exit status is its `i32` result, or 0 when it has none.

A fallible `main` exits with status 0 on success. On failure the startup code
writes `error: ` and the failure payload, as a formatted
[`panic`](#built-in-procedures) prints its arguments, and a newline to standard
error, after anything the program wrote to standard output; it then drops the
payload and exits with status 1. A failure variant with no payload prints the
whole value, such as `.failed`. The program need not import `core:fmt`. This is
what lets `main` use `or_return`:

```loke
main :: proc() -> Status(Config_Error) {
	config := load_config("app.conf") or_return;
	run(config);
}
```

`os.exit(status: i32)` terminates the process immediately with the specified
status; it is [`-> !`](#diverging-procedures).

Program startup has this order:

1. Runtime initialization: the command-line arguments, the initial thread, and
   the build-selected allocator and logging providers.
2. `main`.

An [object build](#build-modes) has no startup of its own; its host owns
startup, and `os.args` is empty.

Importing a package does not run package code. A package that needs runtime
initialization must expose a procedure, and the application must call it
explicitly, or make that state on first use with `core:sync`'s `Lazy(T)` or
`Once`. The application owns the returned state or explicitly shuts the package
down.

Normal return from `main` runs its scope-exit actions before the process ends.
Managed values at file scope are [not
dropped](#values-that-outlive-every-scope). `os.exit` terminates immediately. It
does not run `defer`, automatic `drop`, or thread-local cleanup. A
[panic](#panics-and-unwinding) follows its selected panic strategy.

A status returned from `main`, or a failure it reports, takes effect after those
scope-exit actions, so cleanup runs before a nonzero exit:

```loke
main :: proc() -> i32 {
	// `initialize` returns Result(State, Error); `run` returns an i32 status.
	switch (application.initialize()) {
	case .ok(state):
		defer application.shutdown(inout state);
		return application.run(inout state);
	case .err:
		return 1;
	}
}
```

### Test procedures

`@(test)` marks a **test procedure**:

```loke
package digits;

Parse_Error :: enum { Not_A_Digit }

parse_digit :: proc(c: u8) -> Result(int, Parse_Error) {
	if (c < '0' || c > '9') { return .err(.Not_A_Digit); }
	return .ok(int(c - '0'));
}

@(test)
parses_seven :: proc() -> Status(Parse_Error) {
	value := parse_digit('7') or_return;
	assert(value == 7);
}
```

A test procedure is declared at file scope, not in an `impl` block or a foreign
block. It takes no parameters and returns nothing or a [fallible
union](#typed-fallibility) whose success variant carries nothing or carries
`Unit`, as [`main`](#program-entry-and-exit) may. It is not generic, has the
`loke` calling convention, and is not `@(export)`. No code names it: a call or
any other use of its name, in its package or in an importer, is a compile-time
error, so only a test build calls it. That includes a procedure group member and
a query such as `source_location(name)`, and a test named `main` is not an
executable's entry.

A test procedure is checked in every build, like any other declaration, so what
it names must exist in every build. Only a [test build](#build-modes) emits its
body, with the [static-duration](#storage-modifiers) locals and local procedures
written in it and the generic instances on a type declared in it, and only for
tests of the root package: a package's test build does not run the tests of the
packages it imports.

A test build accepts any root package. Its executable entry runs tests in place
of `main`, which, if the package has one, is an ordinary procedure. The
executable takes at most one argument, the name of a test:

- With a name, it runs that test alone. The test fails when it panics, which
  includes a failed `assert`, or when it returns its failure, which the startup
  code prints and drops as it does for a failing `main`, and then exits with
  status 1. A test that returns otherwise passes, with exit status 0. The name
  is not part of `os.args`, which holds only the executable path, from before
  [provider initialization](#provider-initialization), so a factory sees the
  same.
- With no argument, it runs every test, in the order of the package's file names
  and then in source order, and stops at the first that fails.
- A name no test has, or a second argument, ends the process with status 2 after
  a message on standard error, before any provider is initialized.

A [panic](#panics-and-unwinding) cannot be caught, so a runner that reports
every test runs each in a process of its own; `lokec -test` does, as [Running
tests](compiler-guide.md#running-tests) describes. A runner may run several tests
at once and in any order, so a test may not count on what another leaves, in
a file say. One that shares something outside its process with another test, or
that needs the machine to itself, is marked `@(test=alone)`: no other test of the
package runs while it does.

```loke
@(test=alone)
the_settings_file_is_made_at_the_first_start :: proc() { ... }
```

### Import statement

An import path prefix selects a library collection. For example, `core:` selects
the core library collection. A path without a prefix is relative to the current
file. `/` separates a path's elements on every host, and a path that holds a
`\` is an error. So is one that is not valid UTF-8 or holds a zero byte.

By convention, the package name is the last element of the import path. Thus,
files in `core:fmt` normally declare `package fmt;`. The compiler does not
require this convention. It uses the last path element as the default import
name, unless that is no identifier or is a keyword, as in `import "my-ext";`:
the package is then imported without a name, and only an alias can name it.

An import can specify an alias instead of the default name:

```loke
import "core:fmt";
import format "core:fmt"; // reference a package by a different name
```

An import name is a lexical alias and nothing more. Two names for the same
package refer to the same declarations, and an alias never creates a second
instance of a package or of anything it owns.

Package versions are selected by the build system or package manager and are not
part of import syntax.

#### Import cycles

Import cycles between packages are rejected. The import graph must be a directed
acyclic graph, and the compiler reports the cycle as a path of import
statements.

The acyclic graph gives packages a deterministic dependency order for
compilation and linking. Declarations *within* a package may refer to each other
freely and in any order. Express a mutual dependency by merging the packages or
by moving shared declarations to a third package that both packages import.

### Exported names

All declarations in a package are private to that package by default. A
package's API is the set of declarations it marks public, so exporting is always
a deliberate act.

[`@(public)`](#public) exports an entity from its package. [Applying `@(public)`
to the package declaration](#public) makes every declaration in that file public
by default, which suits a package that exists to export, such as a foreign
binding or a thin wrapper. [`@(private)`](#private) names the default
explicitly; it is redundant on its own, and exists so that a declaration can opt
out of a file-wide `@(public)` package attribute.

**Loke has two visibility levels: package and public.** It has no file-private
visibility. The package is the encapsulation boundary. Put code in a separate
package when it needs a separate visibility boundary. An interface does not
cross it either: a public type's private method meets no
[slot](#interface-bodies), so another package cannot reach it through generic
code or a `dyn` view.

Struct fields use the same two levels. A field inherits the default selected by
the package declaration in its source file and may override that default with
`@(public)` or `@(private)`. Code in the declaring package may read, write, and
initialize package-visible fields; importing packages may do so only for public
fields. Positional aggregate construction does not bypass this rule: an
initializer that supplies an inaccessible field is rejected. The file-level
default chooses a field's visibility but does not create file-private access.

**A `package main` cannot be imported**: it is an executable's root,
and code two programs share belongs in a package of its own. With no importer,
nothing outside it reads its fields but reflection and printing, so **its fields
are public by default**, and `fmt.println(point)` shows them. Its other
declarations keep the package default, since a public
[extension](#methods-and-implementation-blocks) would export a name.

One predicate answers this question for reflection descriptors, field reads and
writes, `offset_of`, and both aggregate literal forms, so no path can reach a
field another path hides.

#### Private names in public declarations

A public declaration may name a private declaration of its package, but where an
importer would have to name it too, the compiler warns. An importer
can call a procedure that returns a private type but cannot declare a variable
of that type or pass it through its own procedures, and it cannot read or meet
a `where` clause written in private terms. The warning applies to:

- **A private type in a type**, anywhere in the type's syntax, as `Fill` in
  `Fill`, `[]Fill`, `^Fill`, or `Option(Fill)`. A type here is a struct, union,
  enum, interface, or distinct type, or an alias of one. The types read are a
  procedure's parameter and result types; a public field's type in a struct
  and a variant's in a union; a type alias's target; a distinct type's base; an
  enum's backing type; a generic parameter's type; the types an interface
  requirement binds and gives; and a constant's written type. A constant with
  no written type is read by the type of its value: `DEFAULT :: Fill{}` names
  `Fill`, and so does a value whose type holds `Fill` where writing that type
  would name it: as an element, a key, a generic argument, a [procedure
  type](#procedure-type)'s parameter or result, a `dyn` view's interface, or a
  member of an [anonymous record](#anonymous-records) or
  [union](#anonymous-unions). So too a parameter with no written type is read by
  the type its default gives it. In a
  [generic `impl`](#generic-types), a value that names none of the block's `$`
  names has the same type in every instance and is read at the
  declaration, whether or not an instance exists; one that names a `$` name
  has a type only in an instance, so it is read in each instance the build
  creates, and not at all when there is none. Either way it is warned about
  once. So too a generic `impl`'s private member may be a type only in an
  instance, as `Hidden :: type_of(T{})` is: what selects it, as
  `Box(T).Hidden`, is read in each instance the build creates of the
  declaration that writes it. That is an instance of a generic `impl` or record,
  an application of a parametric alias, an instance of a generic procedure that a
  call selects, or an application of a generic interface that a type satisfies.
- **Any private declaration in a `where` clause**, or in the expression of an
  interface requirement: a procedure, interface, constant, or type.

It does not apply to:

- A value, which an importer can write without naming it: a parameter's
  default, an array length, a generic type's value argument, or an attribute's
  value. A private constant may stand in any of them.
- A [procedure group](#explicit-procedure-overloading)'s members: a group
  exports one name over several signatures, and its members' names are not
  API. A private member declared in the package is read as a public procedure
  is, since the group exports its signature.
- A parameter or a `$` name, whatever type an instance binds to it:
  `identity :: proc(value: $T) -> T` names no type. When a generic `impl`'s
  constant is read in an instance, a part of its type that is the type the
  instance binds to one of the block's `$` names is read as that name.
- The members of an `impl` whose subject is a private type. An importer
  reaches them only through a value of that type, and the declaration that
  hands one out is the one warned about. A block written through a private
  alias of a public type is on the public type, so its members are read.
- A private field, which no importer reads.
- A `package main`, which nothing imports.

Only the declarations the build selects are read: a declaration in an untaken
[`when`](#when-statement) branch is not.

#### Organizing packages

Packages may be thematically organized by placing them in subdirectories of
another package. For example: `core:image/png` and `core:image/tga`, as
subdirectories of `core:image`. Nesting these packages is a helpful taxonomy. It
does not imply a dependency: core:foo/bar does not need to import core:foo and
reference anything from it.

# 10. Runtime & Interop

*Grammar: [Declarations](grammar.md#declarations).*

## Built-in constants, values, and procedures

### Built-in constants

```text
false // unfixed boolean constant equivalent to the expression 0!=0
true  // unfixed boolean constant equivalent to the expression 0==0
```

### Built-in values

```text
nil   // unfixed nil value used for certain values
```

`---` is declaration syntax with three roles: the [unspecified-contents
marker](#zero-values) in `x: T = ---`, the body marker for a [foreign
procedure](#foreign-system), and the definition marker of an [intrinsic
declaration](#intrinsic), as in `Arena :: ---;`. It is not an expression and
cannot be assigned, passed, or used as `x := ---`.

As an initializer, `---` is an **unsafe assertion**, valid only in a file that
imports [`core:unsafe`](#the-unsafe-package). The variable starts dead, but
reads, borrows, and address-taking are accepted even though its contents are
unspecified. Use it for storage another party will fill, such as a foreign
out-parameter reached through `&mut x`; reading a part nothing has written is
undefined behavior (see [Invalid representations](#invalid-representations)).

`---` suppresses initialization checks, not lifecycle rules. The variable
remains dead until a full assignment; `drop(x)` and `move(x)` are invalid before
then.

Only plain data may be left unspecified. `---` is rejected for a type that is
[managed](#managed-values-and-storage) or has a lifecycle hook, whose
unspecified bytes would be read as an owner, and for one that is or contains a
[borrow carrier](#storage-roots-and-borrow-carriers), whose bytes would be a
borrow nothing loaned. `rawptr` and C pointers carry no checked provenance and
are accepted. A dead local that needs no foreign party to fill it is declared
without an initializer, or with `{}` or `nil`.

### Built-in procedures

The predeclared operations used by this document are:

| Procedure | Result |
| --- | --- |
| `size_of(T)`, `align_of(T)` | Size and alignment in bytes; compile-time constants. Accept a type or an expression |
| `offset_of(T, field)` | Byte offset of a field; a compile-time constant |
| `is_copyable(T)` | Whether a copy of `T` exists at all; a compile-time `bool`, false for a [move-only](#lifecycle-hooks-and-resource-types) type |
| `is_union(T)` | Whether `T` is a union, named or anonymous; a compile-time `bool`. It asks only the kind, so a type with no runtime storage, such as a [reflection descriptor](#compile-time-reflection), is simply not one. True exactly for a subject that [per-variant switch cases](#per-variant-switch-cases) and [union argument expansion](#union-argument-expansion) accept |
| `type_of(expr)` | The compile-time [`type`](#type-and-typeid) of an expression |
| `typeid_of(T)` | The runtime [`typeid`](#type-and-typeid) constant for a compile-time type |
| `type_info_of(id)` | read-only `^runtime.Type_Info` for a `typeid`; the table is shared static storage |
| `fields_of(T)`, `enum_values_of(T)`, `variants_of(T)` | Typed [compile-time reflection](#compile-time-reflection) descriptor arrays |
| `assert(condition, message := "assertion failed", ..args)` | Phase-neutral check; failure panics at runtime or diagnoses a required compile-time evaluation. `message` is a compile-time string, and `args` are printable values printed after it |
| `panic(message := "explicit panic", ..args)` | Panics at runtime or diagnoses the currently evaluated compile-time call. `message` is a compile-time string, and `args` are printable values printed after it. It [diverges](#diverging-procedures), so it stands wherever a value is expected |
| `make`, `free_all`, `drop` | [Allocation and release](#allocators) |
| `box(value, allocator)`, `try_box(value, allocator)` | An [owned value](#owned-values) in an allocation of its own |
| `exchange(inout destination, replacement)` | Replace a live place and return its previous value; see [Exchange](#exchange) |
| `move(value)` | Keyword form, not a call; see [assignment](#assignment-statements) |

`size_of`, `align_of`, and `offset_of` all result in `int`. Element counts and
capacities are receiver members, not built-ins: see [Standard customization
procedures](#standard-customization-procedures).

A type that exists only during compilation, such as `type` itself or a reflection
descriptor, has no size, alignment, or copy, so `size_of`, `align_of`, and
`is_copyable` reject it.

A type's own definition cannot ask what the rest of that definition decides. Its size,
alignment, and field offsets, its members through `fields_of`, `enum_values_of`, or
`variants_of`, and whether it, or a type that owns one, `is_copyable` are errors there,
also in the bound of a generic type the definition names:

```loke
S :: struct { items: [COUNT]int, next: ^S }
COUNT :: fields_of(S).len();    // ERROR: inside the definition of `S`
```

The `message` of `assert` and `panic` must be a compile-time string constant,
such as a literal or a named string constant; a runtime `string` value is
rejected. Runtime values go after it. Each may be any value with a [printed
form](standard-library.md#printed-forms), not a capture literal or a compile-time-only
value, and an untyped constant takes its default type. The report borrows each
argument as a [`..dyn I` pack](#variadic-parameters) does, where it is or from a
temporary that lives until the report ends, and prints it after the message,
preceded by a space, as `fmt.eprintln` would. Nothing that owns storage is
copied, so a move-only value stays usable when an `assert` holds. Until the last
argument is printed, each is held as a [read-only
reborrow](#weakening-and-reborrows) of what it holds, with what a pointer in it
points to, since that is what [prints](standard-library.md#printed-forms). So
`assert(false, "state:", p, grow(p))` is an error where `grow` takes `p` as `^mut`,
and `assert(false, "state:", p, p)` is not, unless a written `format` is handed a
mutable carrier, which it may write through. The
report is written straight to the error stream, so the program need not import
`core:fmt`. The arguments of an `assert` are evaluated only when its condition
fails:

```loke
assert(i < n, "index out of range:", i, "of", n);
// loke: panic: index out of range: 7 of 4
```

A compile-time failure prints a scalar argument's value and any other argument
as `<value>`. `assert` and `panic` execute in the phase of the call that reaches
them. In an ordinary runtime call they have their runtime behavior. In a
procedure whose result is required at compile time, reaching a failed `assert`
or any `panic` produces a compilation diagnostic with the evaluator call stack.
`-no-assert` may remove runtime assertions, but it never removes an assertion
reached during required compile-time evaluation.

[`static_assert`](#static_assertboolean) independently requires its operand and
check at compile time, even when it appears inside code that otherwise executes
at runtime. `static_assert(false, message)` is therefore the compile-time
unconditional-failure form. Neither spelling silently changes phase.

`move`, `drop`, and `exchange` operate on a **place**. `move` is a keyword;
`drop` and `exchange` use call syntax. See [Managed values and
storage](#managed-values-and-storage) and [Exchange](#exchange).

## Error handling

### Typed fallibility

Absence and failure are **types**, not a trailing result. A procedure that may
have no answer returns `Option(T)`; one that may fail returns `Result(T, E)`, or
`Status(E)` when it produces nothing on success. All three are ordinary
[unions](#unions) declared in `base:runtime`, and all are recognized by their
*shape* rather than by their names:

```loke
Unit :: struct {}

@(zero=none, failure=none) Option :: union($T: type) { none, some: T }

@(require_results)
@(failure=err) Result :: union($T, $E: type) { ok: T, err: E }

Status :: Result(Unit, $E);
```

- `Option` uses `.none` as both its all-zero absent value and its failure
  variant.
- `Result` uses `.err` for failure, requires its result to be handled, and has
  no zero value.
- `Status(E)` is `Result(Unit, E)`, through a [parametric
  alias](#parametric-aliases), for an operation that produces nothing on
  success. A procedure returning it may reach the end or use `return;` to
  succeed, without writing `return .ok;`; see [One result](#one-result) and
  [Success returns](#success-returns). Generic code over `Result($T, $E)` takes
  one, and its type's name is `Result(Unit, E)`.

```loke
save :: proc(config: Config) -> Status(io.Error) {
	fs.create_directories(config.directory) or_return;
	fs.write_text(config.path, config.text) or_return;
}
```

`or_return` crosses between `Status(E)` and `Result(T, E)` in both directions,
since only the failure payloads must agree, and `Unit` is what it yields for a
`Status` success.

A **fallible expression** is one whose type is a union of exactly two variants
with `@(failure=name)` written on it. That is the only thing
[`or_else`](#or_else-expression) and [`or_return`](#or_return-operator) look
for, so a user-declared union is a first-class participant:

```loke
@(failure=bad) Parsed :: union { value: int, bad: Parse_Error }
```

There is no truthiness rule and no nil status: `nil` is not a failure, a
trailing `bool` is not a status, and a procedure returning
`(value: int, node: ^Node)` returns one ordinary record.

A producer's result count is its own, and a destination never changes it. Where
two behaviors are wanted they are two operations: `m[key]` panics for a missing
key and `m.lookup_value(key)` returns `Option(V)`.

#### Success returns

In a procedure whose result is a fallible union with a success payload,
`return value;` builds the success variant when `value` is not the whole result:
`return n;` means `return .ok(n);` in a `Result(int, E)` and `return .some(n);`
in an `Option(int)`.

```loke
digit :: proc(c: rune) -> Result(int, Parse_Error) {
	if (c < '0' || c > '9') { return .err(.Bad_Digit); }
	return int(c - '0');
}
```

The returned expression's form decides what it builds, before it has a type:

- A variant construction or implicit selector, such as `.ok(x)`, `.err(e)`, or
  `.none`, builds the result, as does a conditional expression with such an arm.
  The selector resolves against the result's variants, so `return .Bad_Digit;`
  in a `Result(int, Parse_Error)` is an error, which suggests
  `.err(.Bad_Digit)`.
- A composite literal or an unfixed constant builds the success payload, since
  no union is built from one.
- Any other expression builds the result when its type is assignable to the
  result, and the success payload otherwise. A whole result is never wrapped
  again: in an `Option(Option(int))`, an `Option(int)` value becomes
  `.some(value)` once, and an `Option(Option(int))` value is returned as it is.

Nothing selects the failure variant implicitly. A value the success payload does
not accept is an error even when the failure payload would accept it, and in a
`Result(int, int)`, `return n;` succeeds while `return .err(n);` fails. `nil` is
never wrapped: `return nil;` in an `Option(rawptr)` would read as absence, so it
is an error that asks for `.some(nil)` or `.none`. In an `Option(^Node)` it is
an error because `nil` is not a `^Node`.

A wrapped return takes its value as `return value;` does, and as the written
`return .ok(value);` does ([Returned constructions](#returned-constructions)).
An owned local or `move` parameter transfers into the success variant, and a
borrowed place is copied, so a borrowed move-only value cannot be returned ([Parameter semantics
and ABI lowering](#parameter-semantics-and-abi-lowering)). The
[return-escape](#procedure-result-contracts) rules and
[`errdefer`](#defer-statement) see the construction the return stands for, so a
wrapped return is a success return. The rule applies wherever `return` is
written, an [`or_else` fallback](#or_else-expression) included.

When the success carries nothing, as a user union's may, or `Unit` as the
result is written, as `Status(E)`'s and `Result(Unit, E)`'s do, `return;` returns
it, as reaching the end of the body does ([One result](#one-result)). `return .ok;`
stays valid in both.

Implicit success wrapping is disabled when the written result names a generic
argument and its failure variant carries a payload. Write `.ok(value)`
explicitly in that case: success and failure payload types may coincide in some
instantiations, as in `Result(int, int)`. A payloadless failure has no such
ambiguity, so `return item;` still builds `.some(item)` for generic `Option(T)`.

A result names a generic argument if its syntax references one anywhere,
including `$T` or an array length such as `[N + 1]int`. A constant or alias
declared in the generic body counts as what it is written as, so `Outcome ::
Result(T, E)` and `Twice :: N * 2` name `T` and `N`; a type that declaration
defines, such as `Local :: struct { x: T }`, does not, since it is one type in each
instance.

#### Operator ownership

Both operators read their operand once, and what they do with the payload
depends on whether that operand is a place: the general [ownership
rule](#value-semantics-and-the-ownership-rule) applied to a fallible operand:

| operand | success payload | failure payload |
| --- | --- | --- |
| a place | copied out, source stays live | copied by `or_return` and for its mapper; left alone by `or_else` and by an `or_return` replacement |
| a temporary, or `move(x)` | transferred | transferred by `or_return` and to its mapper; dropped by `or_else` and by an `or_return` replacement before the fallback or replacement runs |

A place operand therefore requires a copyable payload: a move-only one must be
written `move(x)`. `or_else` never copies the error, and neither does an
`or_return` [replacement](#the-failure-operand).

`Option.find` lends the payload instead. It returns an `Option(^T)` that borrows
the `Option`, as a map's [`find`](#maps) borrows the map, so a large or move-only
payload is read where it is stored. `find_mut` returns an `Option(^mut T)`, to
change the payload in place:

```loke
Player :: struct { name: string, items: [100]int }
Save :: struct { player: Option(Player) }

first_item :: proc(save: ^Save) -> int {
	player := save.player.find() or_else return 0;   // a `^Player`: nothing is copied
	return player.items[0];
}
```

### or_else expression

`left or_else fallback` extracts the success payload of a [fallible
expression](#typed-fallibility); a success that carries nothing, such as a
`Status`'s, yields `Unit`, as it does for `or_return`. The fallback must be
assignable to the payload's type and runs only on failure. Selecting a managed
fallback place clones it; a temporary or `move(x)` transfers.

```loke
m: map[string]int = {};
i := m.lookup_value("hellope") or_else 123;
assert(i == 123);
```

The same rule applies to validating conversions and other
`Option`/`Result` producers. Failure cleanup follows [Operator
ownership](#operator-ownership): a temporary's managed failure is dropped before
the fallback, while a place keeps its own. To inspect the error, use `switch`;
to propagate it, use `or_return`.

The fallback may instead leave: `break`, `continue`, or `return value`, written
where the fallback would be. On failure it runs as that statement would at the
same point, with the same cleanups, and the expression produces only the
success payload:

```loke
foreach (name in names) {
	entry := table.find(name) or_else continue;   // skip a name not in the table
	use(entry);
}
port := settings.lookup_value("port") or_else return .err(.Missing_Port);
```

With such a fallback, or one that [never returns](#diverging-procedures), the
expression may be a [statement](#statements) of its own:

```loke
queue.try_append(job) or_else panic("the queue is full");
```

A `return` value extends to the end of the expression, as any fallback does.
The rules of the statement apply: `break` and `continue` need an enclosing loop,
and none of the three may leave a deferred statement. A loop's header, a
`for` header or a `foreach` iterable, cannot `break` or `continue` this way,
since it is not inside the loop it would leave; test the value in
the body. An exit after a call's earlier arguments, or anything else an
operation already holds, drops those values on its way out, as `or_return`
does.

### or_return operator

`or_return` propagates the failure of a [fallible
expression](#typed-fallibility) out of the enclosing procedure. The operand is
evaluated exactly once.

On success it yields the success payload; a payloadless success yields `Unit`,
so `or_return` is an expression in every case and no second spelling is needed
for the no-value one.

On failure, control returns from the innermost enclosing procedure. That
procedure's result must itself be a fallible union, and the operand's failure
payload must be assignable to its failure payload, unless a [failure
operand](#the-failure-operand) builds the error to return. An assignable
conversion that creates a borrowed view is also subject to the ordinary
return-escape rules: its source must outlive the returned view.

The operand's temporaries are destroyed before the return completes, and the
ordinary `defer` and cleanup rules run. `or_return` cannot appear outside a
procedure or inside a deferred statement, nor in a procedure whose result is
[`inout`](#inout-results): that result is a place, and a failure is returned as
a value. A nested procedure propagates only from itself, never from its lexical
parent.

```loke
Error_Code :: enum { Failed }
step  :: proc() -> Status(Error_Code)      { return .ok; }
value :: proc() -> Result(int, Error_Code) { return .ok(123); }

work :: proc() -> Result(int, Error_Code) {
	n := value() or_return;
	step() or_return;       // a success that carries nothing is used as a statement
	return .ok(n * 2);
}
```

Failure is rewrapped in the enclosing result's failure variant. A place
operand copies the selected payload and stays live; a temporary transfers it.
See [Operator ownership](#operator-ownership).

#### The failure operand

`operand or_return failure` propagates as a bare `or_return` does, but the error
it returns is built from `failure`, which is evaluated only when the operand
fails. It is checked against `F`, the failure payload type of the enclosing
procedure's result, and `E` is the operand's failure payload, or nothing when
the operand's failure carries none, as `Option`'s `none` does:

```loke
Time_Error :: enum { Missing_Colon, Not_A_Number }
App_Error  :: union { time: Time_Error, io: io.Error, log_write: io.Error }

parse_time :: proc(text: string_view) -> Result(int, Time_Error) {
	parts   := strings.cut(text, ":")             or_return .Missing_Colon;  // an absence
	hours   := strconv.parse_int(parts.before)    or_return .Not_A_Number;   // replace the error
	minutes := strconv.parse_int(parts.after)     or_return .Not_A_Number;
	return .ok(hours * 60 + minutes);
}

load :: proc(path: string_view) -> Result(int, App_Error) {
	text    := fs.read_text(path)       or_return .io;          // wrap in a variant
	minutes := parse_time(text)         or_return .time;
	log     := fs.append("app.log")     or_return .log_write;   // a second io.Error variant
	return .ok(minutes);
}
```

- A value assignable to `F` **replaces** the error. A temporary operand's error
  is dropped before the failure operand runs; a place keeps its own.
- Any other failure operand is a **mapper**: the failure is `failure(error)`,
  a [call](#calling-a-value) with the error as its one argument, whose result
  is checked against `F`. The error is an owned value of type `E`, a
  temporary's own error or a copy of a place's, as [Operator
  ownership](#operator-ownership) says. A `move` parameter takes it; a
  parameter that only reads it leaves it to be dropped when the call returns.
  A failure that carries nothing has no error to map, so it takes only a
  replacement.
- `.name` resolves against `F`. A payloadless variant or an enum value is a
  replacement; a variant with a payload is that variant's
  [constructor](#constructing-a-variant), so `.io` means `F.io`, and its payload
  type must accept `E`.

A result whose failure carries nothing, such as `Option(T)`, takes no failure
operand, and a bare `or_return` cannot drop an error on its way into one: write
`n := strconv.parse_int(text) or_else return .none;`. The failure operand runs after the error is taken and before the
operand's temporaries are destroyed and the ordinary cleanups run; it may read
locals like any expression, and an `or_return` inside it propagates from the
same procedure. An error that is costly to build therefore costs nothing on
success:

```loke
category_total := add_amount(previous, amount)
	or_return {number, "category total is out of range"};   // built only for a bad line
```

Each site names its variant, so two variants with one payload type need no rule,
and adding a variant changes no existing propagation. [Operator
precedence](#operator-precedence) says how the failure operand is parsed.

### Changing error domains

A bare `or_return` requires assignable failure payloads. An `App_Error` variant
carrying `Parse_Error` does not by itself let `Result(T, Parse_Error)` propagate
into `Result(T, App_Error)`: several variants may carry that type. Name the
intended variant with a [failure operand](#the-failure-operand):

```loke
Parse_Error :: enum { Bad_Digit, Empty }
App_Error   :: union { parse: Parse_Error, io: io.Error }

read_setting :: proc(text: string_view) -> Result(int, App_Error) {
	value := parse(text) or_return .parse;
	return .ok(value);
}
```

A result that is stored or passed on rather than propagated is converted by
`Result.map_error`, which takes the mapper as an argument:

```loke
outcome := parse(text).map_error(App_Error.parse);   // a Result(int, App_Error)
```

`map_error` consumes its receiver and transfers the success payload, including
move-only values. A temporary needs no marker; a bound result uses
`move(outcome).map_error(...)`. A `Status` is a `Result`, so it has the same
`map_error`.

`map_error`'s mapper takes the error through a `move` parameter and returns the
target error type. A [variant constructor](#constructing-a-variant) transfers the
error directly; an ordinary mapper transfers a managed error with `move(error)`.
Any value satisfying the corresponding [`Callable`](standard-library.md#standard-interface-catalogue)
signature is accepted. A mapper after `or_return` is not held to that signature:
it is [called with the error](#the-failure-operand), so one that only reads the
error serves there.

An `Option` has no error to map: its failure, `none`, carries nothing. A
replacement supplies one where the absence propagates, so it becomes a failure
in the caller's domain:

```loke
Config_Error :: enum { Missing_Port, Bad_Port }

port :: proc(settings: map[string]int) -> Result(int, Config_Error) {
	value := settings.lookup_value("port") or_return .Missing_Port;
	if (value <= 0 || value > 65535) {
		return .err(.Bad_Port);
	}
	return .ok(value);
}
```

`Option.ok_or` does the same for an `Option` that is stored or passed on. It
consumes its receiver as `map_error` does, and relocates the payload. The error
is an ordinary `move` argument: it is evaluated before the call whether or not
it is used, where a failure operand runs only on failure. Its type is
[inferred](#specialization) from the argument, so an enum value is written with
its type, `Config_Error.Missing_Port` rather than `.Missing_Port`.

Every adaptation is written where the failure propagates or is inspected: a
failure operand, `map_error`, `ok_or`, or a `switch`. There is no second,
implicit conversion path between error types.

## Panics and unwinding

A **panic** is an unrecoverable runtime fault. In required compile-time
procedure evaluation, it produces a compilation diagnostic with the evaluator
call stack. Runtime panics arise from:

- a call of `panic`
- a failed `assert`
- an unchecked conversion of a null address to a reference
- integer division or remainder by zero
- an out-of-range built-in index or slice bound, and a read of an absent map key
- a string slice bound that falls inside a UTF-8 sequence
- a [floating-point value that is not in the integer type it converts
  to](#type-conversion)
- an allocation failure when the allocator policy is
  [`.Panic`](#allocation-failure)

Loke code cannot observe or resume a panic. With the `unwind` strategy, the
thread runs registered cleanup before the program stops. The `abort` strategy
does not guarantee cleanup.

### Panic strategy

The final build selects one **panic strategy** for the whole program:

- **`unwind`**: the hosted-target default. Unwinds the panicking thread's stack,
  running pending `defer`s and live managed owners' implicit drops in [reverse
  registration order](#managed-values-and-storage), as on return. After the
  outermost frame, the program terminates with a failure status.
- **`abort`**: the default on freestanding and embedded targets, and selectable
  on any target. A panic runs no cleanup and terminates the program immediately
  at the point of the fault.

An allocator whose failure policy is [`.Trap`](#allocation-failure) forces
`abort` behavior for the failure it reports, regardless of the program's panic
strategy; `.Panic` follows the program strategy.

The strategy affects cleanup, not program validity. Portable code may rely on
cleanup after a panic only with `unwind`; freestanding code needing crash-time
cleanup performs it explicitly.

### What the unwind runs, and what it does not

Under the `unwind` strategy:

- Scope-exit cleanup runs newest first for every initialized managed owner and
  registered `defer`. Partially constructed values release only the resources
  whose initialization completed.
- If `main` is on the panicking thread's stack, the unwind passes through it
  like any other frame, so a managed owner declared as a local in `main` is
  dropped. This is not a program-wide guarantee: a panic raised by another
  thread does not unwind the thread running `main`.
- File-scope, `static`, and `thread_local` values are **not** dropped during
  panic termination. Managed TLS is dropped only on normal thread return; see
  [Values that outlive every scope](#values-that-outlive-every-scope).

### Panic during unwinding

A panic raised by a `drop` hook or deferred statement during unwinding aborts
the program immediately, and the cleanup still pending does not run. Cleanup
must handle its own failures. Drop hooks are expected to be infallible,
absorbing or ignoring secondary resource-release errors.

### Threads

A panic terminates the whole program; only the panicking thread can unwind.
Other threads run no local drops or defers and have no guaranteed cleanup
opportunity. Coordinated shutdown requires ordinary error values, worker joins,
and cleanup without panicking. A panic in the parent of a [`parallel`
block](#task-failure-and-cleanup) waits for the block's tasks before the frames
they borrow are dropped. Resources that must survive abrupt termination need an
external protocol or operating-system guarantee.

## Memory and program services

### Build-selected providers

The final build selects exactly one **default allocator provider** and one
**logging provider**. The root package may select either slot on its package
clause. Imports cannot select or replace providers and cannot create differently
configured copies of a package.

If none are selected, the runtime supplies the system heap allocator and
standard logger. Providers are fixed for the executable or library, initialized
before `main`, and available until process exit.

#### Selecting a provider

A selection is a string-valued attribute on the root package clause. This puts
it before every import without giving import order semantic meaning:

```loke
@(
	default_allocator = "./providers:allocator_factory",
	default_logger = "./providers:logger_factory",
)
package main;
```

The package path is resolved like an import from that source file, so it may be
relative or collection-qualified. The final `:<name>` identifies a public,
non-generic, zero-argument factory returning the slot's handle type: `Allocator`
or `Logger`. Each attribute may occur at most once across the root package,
including when the package contains multiple files. Selection makes the
factory's package a build dependency even when the root package does not import
it.

These attributes are rejected on an imported package, so no library can change
an application's process-wide policy merely by being imported. An `obj` build
selects on its own root package clause the same way.

#### Provider initialization

Initialization runs once before `main` and before worker threads, in this order:

1. Call and publish the allocator factory's handle, which must not be the zero
   `Allocator`.
2. Call and retain the logger factory's handle.

The allocator factory runs before any allocator has been published, so its own
default allocations use the system heap; the logger factory runs after, so its
default allocations use the published allocator. Logging before the logger is
published goes to the standard fallback.

The selected handle keeps its identity and allocator region. A factory must
return storage that lives for the process; returning a local or shorter-lived
region is undefined behavior. Repeated initialization does nothing, re-entrant
initialization fails, and an invalid allocator handle terminates startup.

`mem.default_allocator()` returns the selected allocator. An unbound managed
owner binds it when first allocating and then retains it. `core:log` routes to
the selected logger. Code needing a different allocator or logger passes that
handle explicitly.

### Allocators

Managed owning values use deterministic lexical cleanup, not garbage collection.
Explicit allocators select their backing storage.

Dynamic arrays, maps, runtime strings, and other managed containers remember the
allocator responsible for their backing storage. Mutable containers and
user-defined managed types whose lifecycle clone honors a destination allocator
use `mem.default_allocator()` by default, binding it lazily when their
allocator-unbound zero state first needs storage, and may select another
allocator eagerly with `via`.

`string` and `Shared(T)` copies share their allocation rather than allocate, so
they cannot use `via`: string-producing procedures accept a conventional
`allocator` argument, and `shared` has the constructor argument described under
[Shared ownership](#shared-ownership).

The allocator affects where backing storage comes from, but does not change
value semantics or whether cleanup is automatic. Cleanup is suppressed per value
with [`unsafe.forget`](#unsafeforget), never by a declaration modifier.

Omitting the allocator argument selects the default provider: `box(1)` is
`box(1, mem.default_allocator())`. The default expression is evaluated only when
the caller omits the argument. The zero `Allocator`, written `{}`, also selects
the default provider, wherever it is passed.

A request for zero bytes, such as `unsafe.new` of an empty struct, never reaches
the allocator. It succeeds from every allocator, the empty region below
included, and answers a non-null address at the requested alignment that nothing
may dereference. Two such results may compare equal, and releasing one does
nothing.

Temporary storage uses an explicit `mem.Arena` owner. `free_all`, and any call
with the same reset effect, is rejected while a live owner or borrow still
refers to that allocator's storage.

An `Arena` is a move-only region owner, constructed as
[`core:mem`](standard-library.md#coremem) describes. A provider-backed child must
be dropped before its parent region is reset or ended.

For this rule, an owner is live when it may be used later or still requires
cleanup on an outgoing path. An explicitly dropped or forgotten owner is dead
and no longer blocks reset; moving an owner transfers the dependency to its
destination. A carrier or owner that would survive and be used or cleaned up
after the reset does block it.

#### Allocator regions and region provenance

An allocator has a region identity. Copying the allocator preserves that
identity; regions that cannot be proved distinct are treated as possibly
identical. A procedure that may reset a received allocator marks the parameter
with `@(allocator_reset)`. The attribute is part of the procedure type, so
wrappers and indirect calls preserve the effect.

An owning value has **region provenance**: the region supplying its backing
storage must outlive it. An owner backed by a local region cannot escape that
region through a return, static-duration storage, storage the caller owns,
aggregate, or container. Moving the owner preserves the dependency, and so does
storing it: a container or aggregate holding the owner is backed by its region
too. A write through a pointer or slice has no destination the checker can name,
so an owner backed by a local region may not be written through one. An owner backed by
a region the procedure received may be: where the pointer came from a call, as in
`d.get()^.xs = make([dynamic]int, 4, allocator)`, the owner is left in each argument the
result may borrow, and it is an error if that may be static storage.

An allocator handle carries a region identity without owning storage in that
region. In a record holding both handles and owners, only the regions backing
its owners constrain owner escape; a handle's region does not back a sibling
owner. This holds for a whole-record assignment, a record moved from a local, or
one a call returns or writes through an argument, just as for separate field
writes. The handle still borrows its provider's control block under
[Allocators](#allocators), and an owner later built from that handle takes its
region. Resetting the region leaves its handles usable, including inside managed
records and shared payloads; destroying the provider ends their control-block
borrows.

Region provenance is distinct from the root provenance carried by a borrow.
Their complete composition rule is specified under [How root and region
provenance compose](#how-root-and-region-provenance-compose). This section
defines the region half: it constrains owner escape and allocator reset, but
does not itself grant borrow capabilities or decide whether aliases may overlap.

Procedure checking is conservatively polymorphic over an owning argument's
region provenance. Result provenance follows these rules:

- An owner received through a `move` parameter may be used locally or returned.
  A returned owner keeps the moved value's region dependency. It may be retained
  in storage the caller owns only when the parameter is written
  `@(escape=stored)`, and in static storage only with `@(escape=static)`; the
  call then treats the moved argument as stored, with its region, into each
  argument the callee may write, or into static storage. A managed record keeps
  this dependency even when all its fields are unmanaged, including through
  locals, nested records, and procedure results.
- A provider received through a `move` parameter is a region of the body, as a
  local provider is: what it backs must end first, and may not be returned or
  stored for the caller. Moved on or returned whole, it keeps its own dependency on
  the regions it was built from.
- Returning an ordinary borrowed managed parameter follows the clone rule under
  [Parameter semantics](#parameter-semantics-and-abi-lowering). A mutable clone
  takes the result allocator's region provenance; a shared-storage logical clone
  keeps the source allocation's provenance.
- An owning result built with an allocator parameter derives its region
  provenance from that argument, and one built with a handle that a record or
  `Option` parameter holds, passed by value or `inout`, from the handles that
  argument holds. One built with a provider the callee was lent, through a
  pointer or `inout`, alone or in a record, derives it from the region that
  provider provides. A call whose body the checker follows is backed
  by exactly the allocators that body builds the result with, so an allocator
  argument the body never uses backs nothing. A call it cannot follow, through a
  procedure value or a `dyn` slot, is backed by every allocator argument and
  every handle an argument, or the `dyn` value itself, holds or leads to, and
  one through a procedure value by what backs the result of any procedure it
  may be (see [Procedure result contracts](#procedure-result-contracts)). When
  the result can retain shared storage or borrows, it also conservatively keeps
  the regions of borrowed inputs whose storage it could retain; supplying a
  destination allocator does not remove those dependencies. Reaching a
  provenance precision limit cannot prove that nested storage is independent, so
  possible retained dependencies remain conservative at that limit.
- Explicit `clone` and `try_clone` follow the same region rule as other copies:
  newly allocated storage takes the destination allocator's region, while a
  logical copy of a `string` or shared handle keeps its existing allocation's
  region. Generated copies apply this rule recursively to fields and container
  elements; a custom copy hook uses its result's region provenance.
  `text.copy()` and the [`core:strings`](standard-library.md#corestrings)
  procedures `copy` and `try_copy` copy the bytes into new storage: the result
  has the region provenance of the allocator it was copied into and none of its
  source's. The copying [text conversions](#string-type-conversions),
  `text.to_runes()` among them, copy into the default allocator in the same way.
- An owner a callee leaves in an argument it may write, through an `inout`
  parameter or a `^mut` or `[]mut` one, derives its region provenance the same
  way: after the call, that argument is backed by the regions of the allocator
  and moved-owner arguments the owner was built from.
- An owned element of a [protocol](#iteration-protocol) loop is the result of
  the step's `next` call ([Yield modes](#yield-modes)) and has that result's
  region provenance, as the result of a `next` called by hand has: an item a
  channel's receiver hands out is not in the receiver's regions, and an owner
  taken out of a queue the iterable points at, or built with an allocator it
  holds, is in that queue's or that allocator's. A lent or mutable element is
  in the regions of the storage it views; a value copied out of a container's
  element is in the element's own, as a copy of `values[i]` is, and not in that
  of the container's [backing allocation](#region-tracking).

A diagnostic identifies the escaping owner and its shorter-lived allocator
region.

The `bad_owner` example under [How root and region provenance
compose](#how-root-and-region-provenance-compose) is rejected by this rule: the
returned array would outlive the arena that scope exit destroys.

`free_all` names the allocator being reset. A procedure may reset a region it
created locally. Resetting a received or other pre-existing allocator requires
an `@(allocator_reset)` parameter.

```loke
release_scratch :: proc(@(allocator_reset) allocator: Allocator) {
	free_all(allocator);
}

arena := mem.Arena.init();
scratch: [dynamic]u8 via arena.allocator() = {};
view := scratch[:];
release_scratch(arena.allocator()); // ERROR while `scratch` or `view` is live
```

A call may hand such a parameter only a region its caller created, or one the
caller received under the same attribute: the default provider, an allocator
read from a global, and one of unknown origin are rejected. So nothing resets
the default provider's region, and a reset through the parameter leaves what
that provider backs alone. An owner built with another received allocator is
still ended by it, since the two parameters may name one region:

```loke
gather :: proc(@(allocator_reset) scratch: Allocator, other: Allocator) {
	kept: [dynamic]int = {};                  // the default provider's
	held := make([dynamic]int, 1, other);
	free_all(scratch);                        // ERROR while `held` is live; `kept` is no obstacle
}
```

The following low-level procedures are built in. Normal managed strings, arrays,
and maps do not need them. `make` follows the allocator's [failure
policy](#allocation-failure); `try_make` takes the same arguments and returns
`Result(T, Allocator_Error)` instead. A single value gets an allocation of its
own from [`box`](#owned-values).

- `make(Container, ..., allocator := mem.default_allocator()) -> Container`
  constructs a dynamic array or map with selected backing storage. A length
  creates zero values and therefore requires one; capacity or map reservation
  does not. A negative length or capacity, or a length above the capacity,
  panics. The result is an ordinary owning value.

```loke
zero_length := make([dynamic]int);
with_length := make([dynamic]int, 32);
with_length_and_capacity := make([dynamic]int, 16, 64);
made_map := make(map[string]int);
made_map_with_reservation := make(map[string]int, 64);
```

- `free_all(@(allocator_reset) allocator: Allocator)` frees every allocation in
  the allocator's region. No tracked dependent may survive the reset, and the
  annotation carries this invalidation through wrappers and indirect calls. An
  allocator that does not support region reset aborts the process without
  unwinding, but checked code cannot reach that abort: only [local
  regions](#allocators), which always reset, can be named by a reset.

```loke
free_all(my_allocator);
```

Additional allocator APIs are documented by
[`core:mem`](standard-library.md#coremem).

### Allocation failure

Managed values allocate implicitly. A dynamic array grows on `append`, a string
is built by concatenation, and copying a mutable owner may clone its storage.
None of these have a place to return an error, so an implicit allocation failure
never continues as if it had produced a value. Copying an immutable `string`
only retains its existing storage and does not allocate.

Each allocator carries one of two **failure policies**:

| Policy | Behavior on failure |
| --- | --- |
| `.Panic` | Raise a runtime panic reporting the requested size and the allocator. The default. |
| `.Trap` | Abort the process immediately without unwinding. For freestanding and embedded targets. |

The report names the allocator by kind, such as the system heap or an arena, and
says when the build selected it as the default. A failure that requested
nothing, such as a `try_clone` that answers `.err` without allocating, reports
only the allocator.

The policy travels with the allocator value. The system heap uses `.Panic`.
[`core:mem`](standard-library.md#coremem)'s regions choose a policy at
construction. To make the default allocator
trap, select a factory returning such a region's allocator; see [Build-selected
providers](#build-selected-providers).

`.Panic` follows the program's [panic strategy](#panics-and-unwinding);
`.Trap` always aborts without unwinding. Partially constructed temporaries are
cleaned up when unwinding permits. An assignment leaves its existing destination
unchanged until all required allocation and cloning succeeds.

An explicitly fallible form returns the failure to the caller. A procedure
returning a compatible `Result` may propagate it with `or_return`:

```loke
backup := source.try_clone() or_return;
numbers.try_append(value) or_return;
```

The `try_` forms of allocating operations, `try_box`, `try_make`, and
`unsafe.try_new` among them, return `Result(T, Allocator_Error)` and do not
invoke the allocator policy. An `Allocator_Error` holds the size of the request
that was refused, or all bits set when the failure requested nothing, and its
zero is no failure. Handing the error on, as `or_return` does, keeps the size
for the report of a policy that is reached later, as
[`mem.allocation_failed`](standard-library.md#coremem) reaches it for a package that
writes the other form of an operation over its `try_` form. `drop` and `unsafe.free`
return no status. Passing `unsafe.free` the wrong allocation or allocator is a
programmer error.

## Concurrency and the memory model

Threads, mutexes, monitors, channels, rings, and thread pools are library
facilities, and a [`parallel` block](#structured-concurrency) runs calls as
tasks the language joins; reads and writes performed by any of them obey one
language memory model. [`core:thread`](standard-library.md#corethread) provides
all six.

The **happens-before** relation combines ordinary
[evaluation order](#evaluation-order), atomic synchronization (below), and these
thread synchronization rules:

- A new thread's arguments are evaluated and transferred before its first
  operation.
- At normal thread return, TLS destruction precedes the thread's final
  operation, which happens before a successful join returns.
- A mutex unlock happens before the next successful lock of that mutex. A
  monitor's lock is a mutex in this sense, and a wait in its `lock_when`
  unlocks it on sleeping and locks it again on waking.
- A ring's send that commits an item happens before the receive that takes
  it, through a release store and an acquire load of the ring's index, and a
  ring endpoint's drop happens before its peer observes that side closed.
- A channel's send that commits an item happens before the receive that takes
  it, since both run under the channel's lock.
- A [`spawn`](#spawn-statements)'s callee, receiver, and arguments are evaluated
  before its task starts. Every task operation, including result assignment
  and argument cleanup, happens before the block's join completes, and for a
  task with a thread of its own, so does that thread's TLS destruction. A pool
  worker's TLS destruction happens before the pool's drop returns.

Two accesses conflict when they touch overlapping bytes and at least one is a
write. Conflicting non-atomic accesses from different threads that are not
ordered by happens-before form a data race, which is undefined behavior.
Ordinary variables, pointers, container headers, reference counts, and struct
fields are not implicitly atomic.

[`Atomic(T)`](standard-library.md#coresync) holds an atomic object under the rules
below. Its operations take a read-only receiver and do not conflict with each
other, and its plain `value` field is [`@(synchronized)`](#synchronized). A
borrow an operation stores is [retained](#retaining-a-borrow) in the atomic.

Loke adopts the C++20 atomic ordering model, excluding dependency-ordered
`consume`, as the normative model for atomics. The relevant rules are restated
here so ordinary code does not need another language specification:

- Every atomic object has one total **modification order** containing all atomic
  stores and read-modify-write operations to that object. This order is
  consistent with happens-before.
- An atomic load takes its value from one modification in that object's
  modification order, subject to the write-read, read-read, read-write, and
  write-write coherence requirements. A value cannot be manufactured without a
  contributing write; out-of-thin-air results are forbidden.
- A read-modify-write operation is one indivisible modification and reads the
  value written by the immediately preceding modification in that object's
  modification order.
- A release store or release read-modify-write synchronizes with an acquire load
  or acquire read-modify-write that reads from it or from its release sequence.
  A release sequence is the maximal contiguous suffix headed by that release and
  followed by atomic read-modify-write operations on the same object.
- A release fence sequenced before an atomic write synchronizes with an acquire
  fence sequenced after an atomic read when that read observes the write or its
  release sequence. This is the fence relation used by the final-reference path
  of `Shared(T)`.
- Relaxed operations participate in atomicity, reads-from, coherence, and
  modification order but add no synchronizes-with edge. Sequentially consistent
  operations additionally participate in one total order consistent with
  happens-before and each affected object's modification order.

Thread transfer follows these rules:

- Moving an ordinary owning value transfers that owner. No checked borrow may
  remain in the sending thread.
- Copying has the same semantics as within one thread. Ordinary owners create
  independent values; immutable `string` and `Shared(T)` may share thread-safe
  handle state according to their documented copy semantics.
- The programmer must ensure that a transferred owner's entire lifecycle,
  including custom drop hooks, foreign resources, and allocator operations, is
  valid on the receiving thread. The compiler verifies the parts of this
  obligation stated below, for a value passed through a `@(cross_thread)`
  parameter, and no more.
- Raw pointers, stored borrows, foreign handles, and unchecked views may be
  transferred, but the compiler does not prove their pointees remain alive or
  race-free.

A value that crosses to another thread through a
[`@(cross_thread)`](#cross_thread) parameter, as the arguments of
`core:thread`'s `spawn` do, is checked at each call:

- It carries no borrow of `thread_local` storage. Such a parameter is also
  `@(escape=static)`, which `thread_local` storage does not satisfy: each thread
  has its own, and it ends with its thread.
- It holds and reaches nothing [`@(thread_affine)`](#thread_affine), through
  fields, variants, elements, pointees, owned and shared payloads, and the type
  arguments of a generic record. An unchecked address, a `rawptr` or a C pointer
  such as `[^]T`, is not followed, as the rules above let one cross without
  proof.
- It reaches no `dyn fmt.Formattable` value, which hides the type
  that would show it may cross, unless the value is converted to the view at the
  call, where its concrete type is checked instead. Any other `dyn` view is
  checked through every type the program converts to its interface application,
  under either capability and wherever the conversion runs; a procedure a
  [callable view](#borrowed-callable-views) holds reaches nothing.
- An owner in it is not backed by an allocator region the calling procedure
  received, which may be one that does not accept use from another thread, nor
  by one the checker cannot name, such as an `Allocator` read from a global. The
  default provider accepts concurrent use; a value that arrived through the
  calling procedure's own `@(cross_thread)` or
  [`@(concurrent_regions)`](#concurrent_regions) parameter was checked where it
  was passed.

```loke
@(thread_affine) Window :: struct { handle: int }
show :: proc(window: move Window) {}

background := thread.spawn(show, Window{});   // ERROR: `Window` is `@(thread_affine)`
```

Threads and retained tasks receive only the arguments explicitly moved or copied
into them. A request environment, logger, clock, scratch owner, or other service
handle is transferred like any other value, and transferring a handle does not
make its underlying state thread-safe.

### Shared ownership

`Shared(T)` is a library type for shared ownership of one stable `T` payload. A
handle always shares a payload, so it has no zero value, and copies use
thread-safe handle accounting.

`shared(value)` takes `value` into shared storage [as an initialization
does](#value-semantics-and-the-ownership-rule). `clone` and assignment create
another handle,
`move` transfers one, and the final `drop` destroys the payload exactly once. A
handle is never consumed implicitly at its last use. A handle, strong or weak,
carries the borrows its payload holds, as a [box](#owned-values) does (see
[Values that contain borrows](#values-that-contain-borrows)), so a
`Shared(View)` cannot outlive what its `View` borrows.

Both strong and weak handles keep the allocator region backing their control
block. Copies, `downgrade`, and successful `upgrade` preserve that dependency,
so the allocator may not be reset while either kind of handle is live, and a
handle may not escape a local allocator's lifetime. A payload moved into shared
storage keeps its owner regions too; a cloned payload follows the copy rule
under [Allocator regions and region
provenance](#allocator-regions-and-region-provenance). A [provider](#allocators)
in the payload, or a handle made from one, is treated as ending with each strong
handle that holds it, since any of them may be the last, so an owner backed by
it may not outlive any such handle.

Construction uses `mem.default_allocator()` unless an `allocator` argument
selects another. Use `try_shared` to handle failure. The shared allocation
retains its allocator, so a `Shared(T)` declaration cannot use `via`.

Handle accounting is safe across threads, but destruction may be thread-affine.
The thread releasing the final strong handle runs `T`'s drop hook and uses the
retained allocator. The programmer must ensure that thread may do both.

Shared ownership does **not** make concurrent access to `T` safe. `handle.get()`
returns a non-owning `^T` that cannot outlive the handle. Conflicting access,
including through different handles, still requires synchronization. State that
changes behind a handle is held in `Atomic(T)` or `Once` fields, whose
operations work through that `^T`.

Strong-reference cycles are permitted and leak until explicitly broken. Use
weak back-edges or explicit teardown for cyclic graphs. `Weak(T)` keeps the
control block alive without retaining the payload. Its `upgrade` returns
`Option(Shared(T))`; the zero value `{}` is an empty handle that upgrades to
`.none`. Like `Shared(T)`, it cannot use `via`.

### Structured concurrency

A `parallel` block runs calls as **tasks**, each on a thread of its own or on a
pool's workers, and waits for every one of them before control leaves the block.
A task is a call that lasts until that **join**: what its arguments borrow stays
lent to it until then, so [the one rule](#capabilities-and-the-one-rule) keeps
the parent and other tasks off storage a task may write. The checks below cover
what a lasting call does not: storage every thread shares, `thread_local`
storage, thread-affine values, and allocator state.

```loke
sort :: proc(xs: []mut int, depth := 0) {
	if (xs.len() <= 4096) { slice.sort(xs); return; }
	left, rest := xs.split_at_mut(partition(xs));
	right := rest[mut 1:];               // the pivot is in place
	if (depth >= 6) {                     // at most 64 threads at once
		sort(left, depth + 1);
		sort(right, depth + 1);
		return;
	}
	parallel {
		spawn sort(left, depth + 1);
		sort(right, depth + 1);           // the parent takes the other half
	}
	// both halves are sorted here
}
```

Every ancestor waits at its join, so a recursive program bounds its depth, as
`sort` does: a size cutoff alone would keep one thread alive per partition.

#### Parallel blocks

`parallel { ... }` waits for every task it started on every exit: the block's
end, `return`, `break`, `continue`, `or_return`, or panic unwinding. Exit
proceeds in this order:

1. Clean up the block's deferred statements and locals, newest first.
2. Join all its tasks.
3. Continue exiting the enclosing scope.

This behaves like a hidden task-holding local declared before the first
statement and joined on drop. For example, `defer jobs.close()` runs before the
join waits for the tasks it wakes.

The hidden local is not a value. It cannot be named, moved, returned, stored, or
passed to [`unsafe.forget`](#unsafeforget), so every exit joins.

`parallel (pool) { ... }` runs the block's tasks on the persistent workers of a
[`thread.Pool`](standard-library.md#pools) instead of a thread each. The
executor is a `^thread.Pool`, such as `&pool`, evaluated once on entry, before
the block's first statement; the block borrows it read-only until the join, as a
hidden local declared first would. Every rule of this section applies to the
tasks as written. Executor selection is lexical: a block without a header inside
a pool task starts threads of its own.

The join of a pooled block waits as any join does, but a worker of that pool
that joins it may meanwhile run the block's queued tasks, and the tasks they
spawn in pooled blocks, at any depth, on the joining thread. Such a join
therefore counts as a call that writes, invalidates, or mutably borrows the
`thread_local` storage those tasks may: under [Global write
effects](#global-write-effects), a borrow of it the parent holds across the join
is an error. Which pool a nested block names is known only when it runs, so the
effect counts every task spawned in a pooled block below, whichever pool it
names:

```loke
buffer: thread_local [dynamic]int;
grow :: proc() { buffer.append(1); }
// In a procedure given `pool: ^thread.Pool`:
view: []int;
parallel (pool) {
	spawn grow();
	view = buffer[:];
}
fmt.println(view.len());   // ERROR: the join may run `grow` here, which may grow `buffer`
```

A task of a block without a header never runs on its parent's thread, so neither
its spawn nor its join writes the parent's `thread_local` storage, and a
procedure's write effect leaves out what such a task writes there. A pooled
task's spawn has no such effect either; only the join does.

A block cannot run during [compile-time procedure
evaluation](#compile-time-procedure-evaluation): reaching one there is a
compile-time evaluation error, as calling a foreign procedure is. Running the
tasks one after another on the evaluating thread would not be the same program
(see [What the task checks cover](#what-the-task-checks-cover)).

#### Spawn statements

`spawn call;` starts a task, and `spawn result = call;` starts one whose call's
result goes to `result`. The callee, receiver, and arguments are evaluated on
the parent, at the statement, in ordinary [evaluation order](#evaluation-order);
borrows are taken and moves happen there. The prepared call then runs on a new
thread, or on a worker of the block's pool.

- `spawn` appears only lexically inside a `parallel` block of the same
  procedure, and starts its task on that block's executor. It cannot appear in a
  procedure the block calls, in a [capture literal](#capture-literals)'s body,
  which is a procedure of its own, or in a `defer` or `errdefer` statement,
  where a task would start during cleanup, perhaps while unwinding. Each nested
  block joins its own tasks.
- The call names a procedure or method written in Loke, including a generic
  instance, or goes through a [procedure value](#procedure-type). A procedure
  value is evaluated on the parent before the arguments and copied into the
  task, so assigning its variable afterwards does not change what the task
  calls. It may be any procedure the variable may hold, or else any procedure of
  its type the program uses as a value, as under [Inferred
  effects](#inferred-effects), so the task checks take the effects of all of
  them, and a rejection names the procedures that cause it. A procedure the call
  passes for a parameter the callee calls contributes its own effects, and a
  rejection names it with that parameter.
- The call may also go through a [`dyn`
  view](#borrowed-dynamic-interface-values): a slot call, or a [callable
  view](#borrowed-callable-views)'s `call`. The view is the call's receiver, an
  argument like the others: it is evaluated in order with them, copied into the
  task, and what it views stays borrowed until the join. It is checked under
  [Sharing with tasks](#sharing-with-tasks), so a view converted at the spawn is
  checked through what it views, and one that arrives erased, such as a
  parameter or a stored local, through every type it may view. The task checks
  take the effects of what the converted value supplies for the slot: its type's
  method, the procedure the callable view holds, or a capture literal's `call`.
- A built-in procedure, a conversion, and a foreign procedure or a procedure
  value with a foreign [calling convention](#calling-conventions) are not
  spawned: wrap any of those in a procedure the task calls. Calls the task makes
  in turn may be indirect too. A [union argument
  expansion](#union-argument-expansion) is a call for each variant rather than
  one, so it is not spawned either.
- The whole statement is one call. `spawn call or_return;` is not supported, and
  a task cannot hand back an [`inout` result](#inout-results), which is a place
  of the worker's own call. `spawn` is a statement, not an expression.
- A bare spawn follows the ordinary rules for an unused result: a fallible
  result cannot be discarded, and a nonfallible one the call returns is dropped
  on the worker.
- An argument for a parameter marked [`@(cross_thread)`](#cross_thread) or
  [`@(concurrent_regions)`](#concurrent_regions) is checked at the statement,
  against the procedure that spawns, as at any call. A task's parameters
  promise nothing more than a called procedure's do.

An ordinary `value: T` argument is **copied into the task** if copying needs
neither `hook(copy)` nor allocation. This includes scalars, enums, borrow
carriers, and records and arrays of them. The parameter lives in task storage;
only its contained borrows last until the join. Thus
`foreach (i in 0..<n) { spawn work(i, data); }` is accepted even though `i` ends
each iteration.

A managed `value: T` argument, such as a record containing a container, is
borrowed until the join. Move or clone it to give the task its own value.

Temporaries made for a spawn's arguments belong to the task and are dropped on
the worker when the call returns. A result cannot borrow their storage. A field
or element in such a temporary's own storage, reached without following a pointer
or slice, is copied into the task as a binding would copy it, and that copy is the
task's; the temporary is dropped on the parent when the statement ends. An
argument or receiver of a move-only type cannot be copied, so it is an error.

A [variadic pack](#variadic-parameters) belongs to the task too. Its elements
are evaluated and copied into it on the parent, in written order, as at any
call, and are dropped on the worker. A spread `..xs` passes the slice it views,
which the task borrows read-only until the join, so its storage must outlive the
block: `spawn total(..make_list())` is an error, as
`spawn total(make_list()[:])` is. A lone spread forwards that slice; in a pack
with other operands, the spread's elements are copied into the pack on the
worker.

**Result destinations.** In `spawn result = call;`, the worker writes the call's
result into a local with these restrictions:

- It is declared before the block in the same procedure and is dead at the
  spawn, either uninitialized or moved from.
- It is a whole variable, not a field, index, destructuring, or `_`.
- The call returns exactly one result of exactly the local's declared type;
  no conversion runs on the worker.

From the spawn to the join the local is reserved to the task: the parent cannot
read, borrow, assign, move, or drop it, even after the worker has finished, and
no other spawn on a path through the block may assign it. After the join it is
definitely initialized on the paths that executed its spawn and dead on the
others, as an assignment there would leave it:

```loke
parallel_sum :: proc(xs: []f64) -> f64 {
	mid := xs.len() / 2;
	low: f64;                     // unreadable until the join
	high: f64;
	parallel {
		spawn low = sum(xs[:mid]);
		spawn high = sum(xs[mid:]);
	}
	return low + high;
}
```

A result that borrows storage older than the block keeps its loan after the
join, for as long as the result needs it; the join ends the task's loans, not
the result's.

#### Task borrows and the join

A spawn's call is checked as a call that lasts until the join:

- A read-only argument keeps its root read-only borrowed until the join, and
  one that reborrows a mutable carrier leaves that carrier to be read and not
  written, whether it is the carrier, a copy, a view, or loaded out of a field. A
  mutable carrier, `inout`, or `move` argument is the task's alone. A `[]mut T`
  passed by name reborrows the carrier until the join, so
  `spawn add(view); spawn add(view);` is an error, as two `&mut` arguments would
  be. A fresh binding of a disjoint chunk on the next loop iteration may be lent
  to another task, and so may the mutable carrier the next element holds, as in
  `foreach (p in pointers) { spawn add(p); }`, which leaves `pointers` lent until the
  join. An argument copied into the task lends nothing of its own
  storage; only the borrows it carries last until the join.
- The task may read what the storage it is lent or given holds, at any depth,
  so the borrows a lent record's fields or a lent container's elements carry
  last until the join as well: with `h := Holder{view = data[:]}`, the parent
  may not write `data` after `spawn read(&h)`.
- A task borrows only storage that outlives the block. The join is a use of
  every task loan, so a local declared inside the block, which is dropped before
  the join, cannot be lent to a task: `spawn fill(&mut scratch)` of one is an
  error. Declare the local before the block, or before a nested block that
  spawns. A view copied from outer data, such as `chunk := xs[a:b]` inside the
  block, borrows `xs` and may be lent.
- The block's own cleanup runs while the task loans are live, so a deferred
  statement or an implicit drop that conflicts with one is an error.

```loke
parallel {
	spawn add_into(&mut total, xs[:mid]);
	spawn add_into(&mut total, xs[mid:]);  // ERROR: `total` is lent to the first task until the join
}

parallel {
	spawn fill(&mut buffer);
	fmt.println(buffer[0]);                // ERROR: `buffer` is lent to a task until the join
}
```

#### Releasing before the join

The join waits for every task, and a task may be waiting for the parent to
release something: a guard on the lock it needs, or the last endpoint on a
side of its channel. A type marked [`@(wakes_on_drop)`](#wakes_on_drop) is one
whose drop may wake threads waiting on the storage it borrows;
`thread.Guard(T)`, `thread.Monitor_Guard(T)`, the channel endpoints
`thread.Sender(T)` and `thread.Receiver(T)`, and the ring endpoints
`thread.Ring_Sender(T)` and `thread.Ring_Receiver(T)` are marked. Nothing
blocks on a ring, but a task polling one until its side closes waits for the
peer's drop all the same.

At each exit from a block, after its own cleanup and before its join, a value
the parent keeps past the join must not be or reach a marked value whose
borrowed storage may overlap storage a task of that block borrows. The parent
keeps:

- a local declared outside the block that is still in use or still to be
  dropped, including a local of an enclosing block at a nested block's own
  join;
- a task's result local, and a local a task writes through an `inout`
  argument, though the parent cannot read either until the join;
- every parameter: the caller keeps what a borrowed parameter reaches, and
  ending this procedure's borrow of it does not drop it. A `move` parameter is kept
  as a local is, as it is dropped when the procedure returns.

A task also borrows, for this, each global in its procedure's [read or write
effect](#global-write-effects): one that locks a global mutex by name waits for a guard
the parent holds on it. Behind a parameter's borrow, only a global holding a
[`@(synchronized)`](#synchronized) field counts.

A marked value is found through fields, variants, container elements,
pointees, owned and shared payloads, and a generic record's type arguments.
What it borrows is its root provenance; what a sibling field of a value
holding it borrows is not. A generic record whose type argument is or reaches
a marked type may hold such a value where no field shows it, so everything the
record borrows counts. Whether two roots may overlap is decided as [Overlap at a
join](#overlap-at-a-join) says. A value moved into a task's
argument, or dropped before the join, is not kept, unless a result or
writeback can hand it back. Every exit is checked: a drop at the normal end of
the block does not cover an earlier `return` or `or_return`. Closing a channel
does not release an endpoint the parent keeps.

```loke
jobs := thread.Channel(Job).init(16);
send, receive := jobs.split();
parallel {
	spawn consume(move(receive));
	foreach (job in make_jobs()) { send.send(move(job)) or_return; }
}   // ERROR: `send` keeps `jobs` open past the join, and `consume` may wait on it
```

Splitting inside the block fixes it: the block's locals are cleaned up before
its join. Moving the sender to a producer task fixes it too.

```loke
render :: proc(group: []mut Voice) { ... }   // `Voice` holds no channel or pointer

play :: proc(commands: ^thread.Receiver(Command), voices: []mut Voice) {
	parallel {
		foreach (group in voices.chunks_mut(4)) { spawn render(group); }
	}   // accepted: no `Voice` is, holds, or lies within the channel
}
```

The check is conservative. It does not prove that a task waits on the storage
a kept value borrows, that an endpoint is the last on its side, or that two
roots the analysis cannot tell apart are the same. Raw pointers and foreign
code stay trust boundaries. It does not detect a general wait cycle, a parent
that blocks before its cleanup runs, or a monitor whose controller never ends
the wait.

#### Task failure and cleanup

A task returns failure as a value. The join waits for every task without
selecting an error or stopping siblings. The parent handles results afterward
in the order it chooses:

```loke
run_pair :: proc() -> Status(Work_Error) {
	errdefer rollback();
	first: Status(Work_Error);
	second: Status(Work_Error);
	parallel {
		spawn first = work(0);
		spawn second = work(1);
	}
	first or_return;               // `first` wins if both fail, whichever finished first
	second or_return;
	return .ok;
}
```

An unconsumed result is dropped by ordinary ownership rules. The enclosing
`errdefer` runs when the failure propagates after the join; one inside the block
was already discarded at the block's normal end, so rollback for task results
belongs to the scope that handles them.

A parent `return`, `break`, `continue`, or `or_return` inside the block keeps
its meaning: the exit value is evaluated, the block's cleanup runs, the tasks
join, and the exit continues. A task's result does not override a pending return
or panic, and a return value cannot read a place still lent to a task. An
`or_return` in the parent inside the block runs its pending `errdefer`s before
the join, subject to the same borrow checks as other cleanup.

On every exit, unwinding included, a result local whose spawn executed holds its
value before enclosing cleanup reaches it, and one whose spawn did not execute
stays dead. Neither is readable during the block's own cleanup.

A panic on a task's thread ends the program, as a panic on any thread does (see
[Threads](#threads)). A panic in the parent unwinds into the block, which joins
its tasks before older frames are dropped, since the tasks borrow them; a task
that never finishes keeps that unwind waiting.

#### Failure to start a task

Failing to allocate a task's bookkeeping or to create its thread panics; a
pooled task's bookkeeping is allocated before it is queued. A spawn has no
recoverable failure; that is distinct from the task's call returning a failure
value.

Either a task is owned by its block and will be joined, or it never runs and the
parent still owns its prepared arguments. Under `unwind`, a panic while
preparing the arguments drops the initialized temporaries, and a failure to
start drops the prepared arguments on the parent; values explicitly moved into
the call stay moved, and the spawn's result local stays dead. The tasks already
started stay registered: the block's cleanup runs and they join before enclosing
storage is released. Under `abort` the ordinary immediate termination applies.

A failed task is never run on the parent instead, which would change what its
`thread_local` storage and blocking calls see.

#### Sharing with tasks

What a task shares with the parent or another task is read-only all the way
down. A read-only argument to a task reaches no `mut` carrier along its [carrier
paths](#values-that-contain-borrows): no `^mut`, `[]mut`, `dyn mut`, or `&mut`
capture of a [capture literal](#capture-literals), whose `call` writes through
it. A mutable carrier passed directly, an `inout` argument, or a moved value is
the task's alone instead. A value converted to a `dyn` view at the spawn is
checked through its concrete type. One that arrives already erased is checked
through every type the program converts to its interface application, under
either capability and wherever the conversion runs, as under [Globals while
tasks run](#globals-while-tasks-run): what a read-only view may view is shared,
so it reaches no mutable carrier, and a `dyn mut` view passed directly is the
task's alone. A `dyn fmt.Formattable` that arrives erased hides
its captures and cannot be shared. This includes the view a spawned `dyn` call
goes through, whose call takes the effects of every type that fills its slot. A
view only borrows what it converts, so moving the view gives the task nothing of
its own. A map view, a map iterator, and an [iteration adapter](#iteration-adapters)
likewise reach what they are over: one that is read-only shares it however the
view is passed, and a mutable one passed directly is the task's alone.

```loke
bump := proc() capture(&mut n) { n += 1; };
parallel { spawn run(bump); }           // ERROR: a shared callable writes `n`; pass move(bump)
```

Checked code writes through a read-only borrow only by an atomic operation or
through a lock, and those reach [`@(synchronized)`](#synchronized) fields, whose
plain access needs exclusive access to their record. So a task sharing an
`Atomic(T)`, a `thread.Mutex(T)`, or a `thread.Monitor(T)` through `^` may
update it, and the parent may not read its `value` while it is lent:

```loke
hits: sync.Atomic(int) = {};
parallel {
	spawn count_into(&hits, xs);   // hits.add(1) through `^`
	fmt.println(hits.value);       // ERROR: `value` is synchronized, and `hits` is lent to a task
}
```

#### Globals while tasks run

The **window** of a block runs from an executed `spawn` to the join, including
every reachable point and cleanup. Statements before the first spawn on every
path are outside it, allowing setup before tasks start. Within the window:

- a task may not write file-scope or `static` storage, as the [write
  effect](#global-write-effects) counts writes: an error here, where a thread
  `core:thread`'s `spawn` starts only gets a warning;
- the parent may not write file-scope or `static` storage that a task which
  may be running **reserves**;
- neither may reach through a carrier stored in file-scope, `static`, or
  `thread_local` storage that reaches mutable, erased, or unknown state: a `^mut`, `[]mut`,
  `dyn mut`, or `&mut` capture, or a `dyn fmt.Formattable`. Reading through a
  global carrier is allowed when everything it reaches is read-only in the sense
  of [Sharing with tasks](#sharing-with-tasks). A read-only `dyn` view reaches
  what each type the program converts to its interface application reaches,
  under either capability and wherever the conversion runs; a procedure a
  [callable view](#borrowed-callable-views) holds reaches nothing. A
  `dyn fmt.Formattable` stays unknown, since printing may convert any printed
  type to it.

A task reserves, from its spawn to the join, each file-scope or `static`
variable in its procedure's [read or write effect](#global-write-effects), and
each one the drops its thread's exit runs may read or write. The parent's write
counts as the write effect counts it, so a call made in the window writes what
its callee may. A write on a path no spawn of a reserving task has run on is
free, and a spawn in a loop reserves from its first iteration on:

```loke
frames: int;                               // file scope
limit: int = 3;                            // file scope
under_limit :: proc(n: int) -> bool { return n < limit; }
// In the parent procedure:
parallel {
	limit = 5;                            // no task is running yet
	spawn within = under_limit(4);
	frames += 1;                          // no task reserves `frames`
	limit = 6;                            // ERROR: a running task may read `limit`
}
```

The read effect names a variable only where it is read by name. So every task
also reserves a variable whose borrow, anywhere in the program, is returned,
[retained](#retaining-a-borrow), sent, or stored through a carrier: a task may
find that borrow where it was left and read the variable without naming it. A
borrow that stays in the body taking it is a loan there instead, which a task
given it holds until the join ([Task borrows and the
join](#task-borrows-and-the-join)). Such a loan is itself a write of the variable while
it is mutable and in use at a spawn, whether the parent or a task holds it, so the
variable may not be one a task reserves for a borrow left elsewhere, or for its thread's
exit. The same holds of a loan that a call is given, in an argument or a capture, when
the call may run a `parallel` block: the block may write through it while its tasks run.

```loke
table: [2]int;                             // file scope
table_view: []int;                         // file scope
setup :: proc() { table_view = table[:]; }
// In the parent procedure:
parallel {
	spawn work();
	table[0] = 1;                         // ERROR: a task may read `table` through the view `setup` kept
}
```

What a procedure reaches is its **reach [effect](#inferred-effects)**: the
globals whose stored carriers it dereferences, indexes, slices, calls, or
dispatches through, after copies into locals and through the helpers it hands
them to, and what a call returns or leaves in an argument of them. The write effect alone
misses a write through a pointer or view stored in a global, which the reach
effect catches: two tasks writing through a global `[]mut T` are rejected though
its header never changes.

```loke
values: [1]int;                            // file scope
view: []mut int;                           // file scope
increment :: proc() { view[0] += 1; }
// In the parent procedure:
view = values[mut :];
parallel {
	spawn increment();                    // ERROR: access through a global mutable carrier
}
```

A call or a task given such a carrier, or storage that leads to one, reaches through it,
whatever its body does with it. That holds of the [calls the language makes
itself](#weakening-and-reborrows) too, and of the `format` that prints an argument of `assert` or
`panic` or a failure `main` returns. A procedure with a window of its own may reach through a
parameter there, and only its caller knows where the argument came from. So its reach
effect also says which of its parameters, along which paths, it reaches through in the
window of a block it runs, itself or in what it calls, and a call that gives it what a
global stores there is an error. A parameter it uses only outside its windows, or for
another field, is not among them:

```loke
first_up :: proc(p: []mut int) {
	p[0] += 1;                            // before the window
	parallel { spawn work(); }
}
both_up :: proc(p: []mut int) {
	parallel { spawn work(); p[0] += 1; }
}
first_up(view);                           // OK
both_up(view);                            // ERROR: `both_up` reaches through `view` in its window
```

An atomic operation, and the declaring package's access to a `@(synchronized)`
field, is not a write here. Any access to one from another package is, a read included,
as a task may be changing it: `mutex.value` is read before the first spawn, after the
join, or through a guard. A `@(synchronized)` variable is exempt as a whole,
since its package vouches for every access to it and through the carriers stored
in it; `core:log` publishes the selected logger through one, so a task may log.
A task's own `thread_local` storage may be written, but a carrier stored there
is held to the reach rule.

These rules also cover initialization and teardown:

- A [`Once`](standard-library.md#atomic-operations-and-once) action contributes its writes. A task
  calling `once.do(load)` is rejected if `load` writes a file-scope value;
  initialize before the first spawn, pass the value instead, or keep it in a
  `sync.Lazy(T)`. Its `get` writes only its own synchronized value, so tasks
  may make it on first use, while what `init` writes still counts, a
  carrier the value stores is held to the reach rule above, and the value
  itself is checked as crossing to another thread.
- Every task drops managed `thread_local` owners at thread exit, so it carries
  all their drop effects. A single TLS owner's drop hook that writes a global,
  in any package, rejects every block, and one that reads a global reserves it
  in every block. The diagnostic names the declaration and hook.

Calls through the build-selected [providers](#build-selected-providers) are a
trust boundary, not a global access. A provider is published before `main` and
never replaced. A logging provider must accept concurrent records, and the
default allocator provider concurrent use; the compiler does not verify either.

#### Borrows crossing between tasks

A borrow of `thread_local` storage does not cross between a task and its parent,
in either direction: not in an argument, receiver, capture, or result, a failure
payload, or a value written back through a mutable argument. Each thread has its
own such storage, and a task's ends with its thread. A task may use and drop a
borrow of its own `thread_local` storage within its call.

```loke
counter: thread_local int;                 // file scope, one instance per thread
borrow_tls :: proc() -> ^int { return &counter; }
// In the parent procedure:
result: ^int;
parallel {
	spawn result = borrow_tls();           // ERROR: a worker's `thread_local` borrow crosses to the parent
}
```

A result's provenance is the callee's [result
contract](#procedure-result-contracts). A result that borrows the worker's
locals or the task's temporaries is rejected; a borrowed result derives from
storage that outlives its destination, and its loans are kept after the join.
The same holds for a borrow written into caller-owned storage.

A [`@(thread_affine)`](#thread_affine) value is not moved, copied, or borrowed
into or out of a task, through any of the paths above, owned and shared payloads
included. A task may create, use, and drop its own. A `dyn` view the spawn did
not make is shown free of one through every type converted to it, as under
[Sharing with tasks](#sharing-with-tasks); a value reaching a
`dyn fmt.Formattable` the spawn did not make cannot be, and is rejected.

#### Allocators and tasks

Allocation, resizing, freeing, resetting, and destroying a provider each operate
on an [allocator region](#allocator-regions-and-region-provenance). A task
**reserves** every region it may operate on, other than the default provider's,
from its spawn to the join, and no other task and not the parent may operate on
a reserved region meanwhile. Region provenance survives handle copies and owner
moves, so a copied handle or a moved owner still names its region:

```loke
arena := mem.Arena.init();
allocator := arena.allocator();
parallel {
	spawn allocate_work(allocator);       // reserves `arena`'s region until the join
	allocate_work(allocator);             // ERROR: a copied handle still names `arena`
}
```

What a procedure may operate on is its **allocator-use
[effect](#inferred-effects)**, per parameter and captured region. A
callback operates on the regions its callee passes it. It counts the implicit
operations too: clones, argument temporaries' cleanup, owner drops, returned
owners, and the parent's cleanup before the join. A local region's provider is
reserved with it, since two arenas over one parent provider share that
provider's state. A use that cannot be narrowed reserves every region the call
can reach through its handles and owners, and a region of unknown provenance may
be any region. An `Allocator` read from a global names such a region, since the
global may hold any handle. Reading existing elements through a view operates
on no allocator; the lifetime rules still forbid resetting a region while it is
borrowed.

Replacing or dropping an owner through a view operates on the region backing
that owner, a region of the storage the view was taken from. A chunk of a
[`chunks_mut`](standard-library.md#chunks-of-a-mutable-slice) view, a half of a
[`split_at_mut`](standard-library.md#splitting-a-mutable-slice), and a view an
iterator hands out are in the regions of the storage they view. Tasks that each
fill one slot of a results array therefore reserve nothing when the default
provider backs every slot:

```loke
fill :: proc(n: int, slot: []mut Option([dynamic]int)) {
	values: [dynamic]int = {};
	values.append(n);
	slot[0] = .some(move(values));       // drops what the slot held
}

slots: [dynamic]Option([dynamic]int) = {};
foreach (_ in 0 ..< 4) { slots.append(.none); }
all := slots[mut :];
parallel {
	foreach (slot, i in all.chunks_mut(1).indexed()) { spawn fill(i, slot); }
}
```

When an arena backs an owner in the slots, every such task reserves that arena,
and slots received through a parameter may be in any region, so either batch is
rejected.

The default provider accepts concurrent allocation and freeing from any thread,
so its region is never reserved. An `Arena` accepts use from one thread at a
time, which the reservation ensures. A spawn in a loop conflicts with the task
the same spawn started on an earlier iteration when both may use one reserved
region.

An allocator a procedure received as a parameter may be any region its caller
passes, so inside the procedure it is a region that may not accept concurrent
use: the first task that may use it reserves it, and a second task or the parent
using it is rejected, even when every caller passes the default provider.

```loke
fan_out :: proc(allocator: Allocator) {
	parallel {
		spawn allocate_work(allocator);
		spawn allocate_work(allocator);  // ERROR: a received allocator may not accept concurrent use
	}
}
```

A parameter marked [`@(concurrent_regions)`](#concurrent_regions) is in regions
that accept concurrent use, which each call checks. Tasks reserve nothing of
such an allocator, and nothing of slots received through such a parameter.

#### What the task checks cover

With the checks above, conflicting unsynchronized accesses through checked roots
and known allocator regions are compile-time errors within a block's tasks. Raw
pointers, unknown provenance, foreign code, build-selected providers, and
threads started some other way stay trust boundaries (see [What is not
checked](#what-is-not-checked)).

The [join check](#releasing-before-the-join) rejects a kept guard or endpoint
that may hold up a join; it does not prove that the tasks finish.

A task of a block without an executor runs on a thread of its own, started for
it, so its `thread_local` storage starts fresh and is destroyed when the task's
thread exits, before the join returns; a pooled task runs on a worker of its
pool, whose `thread_local` storage lasts as long as the worker, or on the
joining thread (see [Parallel blocks](#parallel-blocks)). Running the tasks one
after another on one thread is not the same program: two fresh threads each
incrementing a zero-initialized `thread_local` counter return `(1, 1)`, where
two calls on one thread return `(1, 2)`. Blocking tasks may also deadlock when
run in sequence.

## Foreign system

The foreign system lets Loke code call foreign code, such as a C library. A
foreign import identifies a library or object file for the linker. Its path
takes one of three forms:

- `system:name` names a library the linker finds on its own search path, such
  as the Windows SDK's `kernel32.lib`. The `.lib` or `.a` suffix, in any case,
  may be left out: `"system:kernel32"` and `"system:kernel32.LIB"` name the same
  library.
- A relative path, with no prefix, names a file relative to the directory of
  the source file that contains the import, as a relative package import does
  (see [Import statement](#import-statement)). It does not depend on the
  working directory the compiler runs in. `"square.obj"` names a file beside
  the importing file, and `"../lib/square.obj"` one in a sibling directory.
- An absolute path names that file.

An empty path, or `system:` with no library name such as `"system:"` or
`"system:.lib"`, names nothing and is an error in every build mode, as is a path
that holds a NUL character.
A foreign import that should link nothing is left out: a foreign block's name
labels its declarations without selecting a library, since every foreign
import is linked into the whole program, so a block needs no foreign import
when another input of the link, such as the runtime, already defines what it
declares.

A build that links, an executable or a test build, requires each file named by
a path to exist; a file named twice, in any spelling, is linked once. An
assembly file (`.asm`, `.s`, or `.S`) is assembled before the link; [Toolchain
troubleshooting](compiler-guide.md#toolchain-troubleshooting) names the
assemblers. An [object build](#build-modes) links nothing, so its consumer links
the files its foreign imports name, and it rejects an assembly import.

### Foreign-ABI-safe types

A procedure using a foreign calling convention, a variable declared in a foreign
block, or an exported foreign symbol must have a representation the target ABI
can describe. The following types are foreign-ABI-safe:

- fixed-width integers, `int`, `uint`, `uintptr`, `bool`, `rune`, `f32`, and
  `f64`; their size and alignment follow their Loke definitions and their
  argument classification follows the target C ABI for a scalar of that
  representation. `bool` uses C `_Bool`, and `int` and `uint` use the ABI class
  matching their target-selected width. `f16`, 128-bit integers, and other
  target extensions are safe only when that target ABI defines their
  C-compatible classification;
- `rawptr`, `^T`, and `[^]T`, lowered as C pointers; the pointed-to type need
  not be foreign-ABI-safe because the foreign function receives only an address.
  A binding that types a parameter or result `^T` promises it is never NULL, as
  one that uses an enum promises membership; where the C side may pass or return
  NULL, the binding uses `Option(^T)`;
- procedure pointers whose declared calling convention and complete signature
  match the foreign declaration;
- enums with an explicit foreign-ABI-safe integer backing type, provided the
  binding guarantees that incoming values name declared variants. Use the
  backing integer and `Enum.from_int` when unknown values are possible; a value
  naming no member, like a NULL `^T` or `cstring_view`, is an [invalid
  representation](#invalid-representations);
- plain structs with a trivial lifecycle whose fields are recursively
  foreign-ABI-safe. Their field order, padding, alignment, and by-value argument
  classification follow the target C ABI for the equivalent C record. A fixed
  array is permitted as a record field and has the equivalent C array layout;
- `cstring_view`, lowered to `char const *`. It may be used as a parameter or
  result and never claims ownership. It promises a non-NULL string, as `^T`
  promises a non-NULL pointer;
- `Option` of `^T`, `^mut T`, a foreign procedure pointer, or `cstring_view`,
  lowered to the same C pointer, with `.none` as NULL (see
  [Representation](#representation)). `Option(cstring_view)` is C's optional
  `char const *`, and a record whose pointer field may be NULL holds an `Option`
  and so keeps a zero value.

**`int` is not C `int`.** Loke's `int` and `uint` use the natural register
width, so they are 64-bit on a 64-bit target while C `int` remains 32-bit there.
Bindings must use the type the C declaration resolves to: typically `i32` for C
`int`, `i64` for C `long long`, and Loke `int` for types such as `ptrdiff_t`.

On Windows x64 and Linux x86-64, integers wider than 64 bits and zero-sized
structs are not foreign-ABI-safe, including as enum backings or nested record
fields. A pointer to such a type remains permitted.

Managed containers, `string`, slices, dynamic arrays, maps, boxes, other tagged
unions, `dyn Interface`, [`Simd(T, N)`](#simd-vectors), and records
with custom lifecycle hooks are not foreign-ABI-safe. Interface declarations and
compile-time `type` values have no runtime ABI, and a [generic](#generics)
procedure or type is likewise not ABI surface: only a concrete instantiation,
wrapped in a procedure with a foreign calling convention, can cross the
boundary. A fixed array is not permitted as a top-level C parameter because C
adjusts such parameters to pointers; write `[^]T` or `^T` explicitly. A packed
record is safe only when the bound C declaration uses the same target-specific
packing convention; portable bindings should instead copy through an ordinary
ABI record.

Pass a C union as `rawptr` and expose typed wrapper accessors. Passing one by
value is target-specific and not portable Loke source.

A default foreign parameter is passed by value. `p: inout T` lowers to `T *`,
while `@(by_ptr) p: T` lowers to `T const *`. Foreign parameters cannot use the
`move` mode: a C call does not implicitly acquire Loke cleanup responsibility.
Exported Loke procedures follow the same restrictions and must declare the
foreign calling convention expected by their callers.

At a foreign boundary, pointer capability is documentation rather than
enforcement: `^T` promises reads and `^mut T` permits writes, while both pass an
address. Declare out-parameters as `^mut T` so call sites must write `&mut`.

These rules define representation, not lifetime. A pointer, `cstring_view`, or
`inout` argument is borrowed only for the call as far as the compiler can see.
Foreign code that retains it crosses the trust boundary described under [What is
not checked](#what-is-not-checked); the programmer must keep the storage alive
and synchronize access. Returning a pointer likewise transfers no ownership
unless the binding wraps it in an explicitly documented Loke resource type.

This declaration creates the foreign import name `kernel32`. A foreign block
names it to show which library its declarations come from:

```loke
foreign import kernel32 "system:kernel32.lib";
foreign kernel32 {
	ExitProcess :: proc "stdcall" (exit_code: u32) ---;
}
```

A foreign block can also declare a global variable that the foreign library
defines:

```loke
foreign lib {
	x: i32;
}
```

The foreign definition supplies the variable's storage and initial contents, so
its declaration has no initializer and no `static` or `thread_local` modifier,
and its type needs no [zero value](#zero-values).

Foreign procedure declarations have the `c` calling convention by default unless
specified otherwise. Because a foreign procedure has no Loke body, its
declaration ends with `---` to distinguish it from a procedure type.

Attributes can change properties of declarations in a foreign block:

```loke
@(default_calling_convention = "stdcall")
foreign kernel32 {
	@(link_name="GetLastError") get_last_error :: proc() -> i32 ---;
}
```

Foreign blocks accept `@(default_calling_convention)`, `@(link_name)` on
members, `@(public)`, and `@(require_results)`; see [Attributes](#attributes). A
binding usually wants `@(public)` on the block or on the package declaration,
which exports its procedures; a foreign global stays package-private, as every
[variable](#public) does.

# Appendices

## Conditional compilation

Conditional source selection uses the [`when` statement](#when-statement), whose
conditions usually read the constants below:

```loke
when (LOKE_OS == .Linux) {
	// Do Linux stuff
}
```

### Build constants

The compiler provides a small set of constants in every compilation:

| Name | Description |
| --- | --- |
| `LOKE_ARCH` | Target CPU architecture: `.Amd64`, `.Arm64`. |
| `LOKE_OS` | Target operating system: `.Windows`, `.Linux`, `.Darwin`. |
| `LOKE_ENDIAN` | Target endianness: `.Little`, `.Big`. |
| `LOKE_BUILD_MODE` | Requested output kind: `.Exe`, `.Obj`, `.Test`. |
| `LOKE_DEBUG` | Build-provided debug flag: `true` when the build asks for it, `false` otherwise. It is independent of the optimization mode and of whether debug information is emitted. |
| `LOKE_OPTIMIZATION_MODE` | Selected optimization mode: `.None`, `.Minimal`, `.Size`, `.Speed`, `.Aggressive`. |
| `LOKE_LOG_LEVEL` | The [compiled log level](standard-library.md#compiled-log-level); `core:log` suppresses everything below it. |
| `LOKE_VENDOR` | Compiler implementation identifier; the official compiler uses `.Loke`. |
| `LOKE_VERSION` | Compiler version string. |

Additional project values are supplied by the build system and read with
`build_config`.

### Build configuration

Build configuration defines compile-time values for the complete project.

The build system may provide integer, boolean, or string configuration values.
Source code reads them with `build_config`, always supplying a default:

```loke
ENABLE_LOGGING :: build_config(ENABLE_LOGGING, false); // defaults to false
VERBOSE :: build_config(APP_VERBOSE, true);            // the key may differ from the constant's name

when (ENABLE_LOGGING) {
	// only checked when `ENABLE_LOGGING` is true
} else {
	// only checked when `ENABLE_LOGGING` is false
}
```

Configuration values are immutable constants.

#### Build modes

`LOKE_BUILD_MODE` names the requested output kind.

`.Exe` requires a package named `main` and emits an executable whose entry
runs the [program's startup](#program-entry-and-exit).

`.Obj` accepts any root package, requires no `main`, and emits no executable
entry. Its consumer supplies the runtime, foreign libraries, and process
startup.

`.Test` accepts any root package and emits an executable whose entry runs the
root package's [test procedures](#test-procedures) in place of `main`.

A host thread that calls into an object build attaches as it enters and
detaches through the documented runtime API, as any other thread the runtime
did not start does ([Values that outlive every
scope](#values-that-outlive-every-scope)).

An `obj` build that [selects a provider](#build-selected-providers) exports an
initializer with the `c` calling convention. The host calls it once, before
using exports or starting workers. A build with no selected provider uses the
fallback providers and exports no initializer. [Building an object for a C
host](compiler-guide.md#building-an-object-for-a-c-host) names the runtime's
entries for these.

## Compile-time built-ins

These four compile-time operations are ordinary predeclared identifiers. They
use call syntax and may be shadowed like `size_of` and `type_of`.

### `static_assert(<boolean>)`

`static_assert` checks a compile-time condition and accepts an optional constant
message. A false condition is a compile-time error. Ordinary `assert` runs in
the phase of the call that reaches it.

```loke
static_assert(SOME_CONST_CONDITION);
static_assert(N > 0, "N must be positive");
```

It may be a statement or file-scope item. At file scope it is checked after the
package's declarations and `impl` signatures are resolved, so it may precede
what it names. An assertion in an unselected `when` branch is not checked.

### `build_config(<identifier>, default)`

Returns the configured value for an identifier, or `default` when none is
provided. The configured value must have the same type as the default; for an
enum default, that is an integer naming one of its variants.

### `source_location() or source_location(<entity>)`

Returns a `runtime.Source_Code_Location`. With no argument it identifies the
call site. With an entity argument it identifies that variable's or procedure's
declaration.

```loke
greet :: proc() {}

main :: proc() {
	n: int;
	fmt.println(source_location());
	fmt.println(source_location(greet));
	fmt.println(source_location(n));
}
```

### `caller_location()`

`caller_location()` denotes the source location of the code calling the
procedure, as a `runtime.Source_Code_Location`. Its place is the default value
of a procedure parameter, where it is evaluated at each call that omits that
argument, like any other [default](#default-values). Written anywhere else it
has nothing to name but its own site, and yields the same location
`source_location()` does.

`Source_Code_Location` is public, belongs to `base:runtime`, and is a constant.
Calling `caller_location()` or `source_location()` needs no import, as using an
`Option` needs none; writing the type's name, `runtime.Source_Code_Location`,
imports `base:runtime` like any other of its declarations. `type_info_of`
behaves the same way:

```loke
Source_Code_Location :: struct {
	file:      string_view,
	procedure: string_view,
	line:      int,
	column:    int,
}
```

Line and column are one-based, and both views point at static storage.

```loke
package example_caller_location;

import "core:fmt";

print_caller_location :: proc(loc := caller_location()) {
	fmt.println(loc);
	fmt.println(source_location().procedure, "called by", loc.procedure);
}

main :: proc() {
	print_caller_location();
	// C:/some/dir/example_caller_location.loke(11:2)
	// print_caller_location called by main
}
```

## Attributes

An attribute specifies a property of a declaration, parameter, field, statement,
or block. Use `@(name)` for an attribute without a value. Use
`@(name=value, ...)` for attributes with values. The grammar also admits
attributes on statements and blocks, but this specification defines none for
those positions, nor for a compile-time parameter, such as `$T: type`.

A struct's or union's attributes are written on its declaration, those about the
type beside those about the name: `@(public, packed) Header :: struct { ... }`.
An attribute that describes a struct or union, such as `@(packed)` or
`@(move_only)`, is an error on a declaration whose value is anything else, as in
`@(packed) Alias :: Header;`. The value of [`@(align=N)`](#alignn) may name a
generic parameter of the definition it describes, though that parameter is
written to its right.

### Attribute categories

| Attribute | Applies to | Effect |
| --- | --- | --- |
| `@(public)` | declarations other than imports and variables, struct fields, foreign blocks, and the package clause (where it makes the whole file public by default) | [exports from the package](#public) |
| `@(private)` | declarations other than imports and the package clause, struct fields, and foreign blocks | [package visibility, the default](#private) |
| `@(export)` | file-scope procedure and variable declarations, and procedures in a file-scope `impl` block | [emits a symbol for external linking](#export) |
| `@(link_name=<string>)` | procedure and variable declarations, including foreign ones | [sets the symbol name](#link_namestring) |
| `@(deprecated=<string>)` | procedure declarations | [reports the message at each use](#deprecatedstring) |
| `@(cold)` | procedure declarations with a body | [rarely called, and never inlined](#cold) |
| `@(cpu_dispatch=<string>)` | file-scope procedure declarations | [also emits a copy for a higher CPU level, which runs where the processor has it](#cpu_dispatchstring) |
| `@(require_results)` | procedure declarations, procedure groups, foreign blocks, and type declarations | [results must be used or discarded](#require_results) |
| `@(test)`, `@(test=alone)` | file-scope procedure declarations | [a test, which only a test build calls](#test) |
| `@(intrinsic)` | file-scope procedure and type declarations, and members of an `impl` block, in a bundled package | [describes a name the compiler supplies](#intrinsic) |
| `@(default_calling_convention=<string>)` | foreign blocks | [the block's default calling convention](#default_calling_conventionstring) |
| `@(default_allocator=<string>)`, `@(default_logger=<string>)` | the root package clause | [select the program's providers](#default_allocatorstring-and-default_loggerstring) |
| `@(subsystem=<string>)` | the root package clause | [links a console or windowed executable](#subsystemstring) |
| `@(stack_size=N)` | the root package clause | [the stack each thread of the executable gets](#stack_sizen) |
| `@(zero=<variant>)`, `@(failure=<variant>)` | union types | [designate the zero and failure variants](#zerovariant-and-failurevariant) |
| `@(synchronized)` | struct fields, and file-scope and `static` variables | [its package synchronizes every access](#synchronized) |
| `@(move_only)` | struct and union types | [removes the generated copy operations](#move_only) |
| `@(thread_affine)` | struct and union types | [values stay on the thread that made them](#thread_affine) |
| `@(wakes_on_drop)` | struct and union types | [a drop may wake threads waiting on what the value borrows](#wakes_on_drop) |
| `@(fieldwise_copy)` | struct types with a `hook(drop)` | [keeps the generated field-wise copy beside the hook](#fieldwise_copy) |
| `@(positional)` | struct types | [the field order is public, for literals and destructuring in other packages](#positional) |
| `@(cross_thread)` | `move` parameters that are also `@(escape=static)`, and parameters and `..` packs of procedure type | [the argument goes to another thread](#cross_thread) |
| `@(concurrent_regions)` | parameters other than `..` packs | [the argument's regions accept concurrent use](#concurrent_regions) |
| `@(packed)`, `@(align=N)` | struct types; `align` also union types | [record layout](#packed) |
| `@(allocator_reset)` | `Allocator` parameters | [a call may reset the region](#allocator_reset) |
| `@(escape=<level>)` | parameters whose type reaches a borrow | [bounds what a call may keep](#escapelevel) |
| `@(by_ptr)` | parameters of foreign declarations | [passes a read-only argument by pointer](#by_ptr) |
| `@(c_vararg)` | the final variadic parameter of a foreign declaration | [C variadic arguments](#c_vararg) |

Storage duration uses [storage modifiers](#storage-modifiers), not attributes,
and a [constant](#constant-declarations) specifies read-only data.

### Attribute reference

#### `@(cold)`

`@(cold)` marks a procedure that a program rarely calls, such as the exact
fallback behind a fast estimate or a failure report. It takes no value, and
marks a procedure declaration with a body: at file scope, in an `impl` block,
or in a body, generic or not, with any calling convention. A foreign
declaration has no body to mark.

A cold procedure is not inlined into its callers, and a call to it is taken to
be unlikely. The attribute changes no result, and has no effect on
[compile-time evaluation](#compile-time-procedure-evaluation), where a cold
procedure runs like any other.

```loke
reciprocal_sqrt :: proc(x: f64) -> f64 {
	estimate := 1.0 / math.sqrt(x);
	if (decided(x, estimate)) { return estimate; }
	return reciprocal_sqrt_exact(x);
}

@(cold)
reciprocal_sqrt_exact :: proc(x: f64) -> f64 {
	...
}
```

#### `@(cpu_dispatch=<string>)`

`@(cpu_dispatch="x86-64-v3")` lets a program built for a lower [CPU
level](compiler-guide.md#cpu-levels) run a procedure with the named level's
instructions on a processor that has them. The value names a level above
`x86-64`: `"x86-64-v2"` or `"x86-64-v3"`. The procedure is declared at file
scope with a body, is not generic, and has the Loke calling convention.

When the build's level is below the named one, a call to the procedure, direct
or through a procedure value, runs a copy compiled for the named level where the
processor has it, and one for the build's level elsewhere. The copies are one
procedure: one procedure value, and one of each of its `static` variables. At
the named level or above, the attribute has no effect. Which callees also run
at the named level is the implementation's choice; [CPU
dispatch](compiler-architecture.md#cpu-dispatch) describes this compiler's.

Both copies compute the same results, since a CPU level selects instructions
and never changes arithmetic ([Floating-point
operators](#floating-point-operators)). What a copy observes differently is
`math.fma_is_instruction()` ([`core:math`](standard-library.md#coremath)), true
in a copy for a level with FMA, and code that chooses an algorithm by it must
compute the same results on both branches:

```loke
// The rounding error of a*b, exactly, for operands under 2^995 whose
// product is 0 or at least 2^-916: Dekker's product is exact there too.
@(cpu_dispatch="x86-64-v3")
product_error :: proc(a: f64, b: f64) -> f64 {
	p := a*b;
	if (math.fma_is_instruction()) { return math.fma(a, b, 0.0 - p); }
	return dekker_error(a, b, p);
}
```

#### `@(default_calling_convention=<string>)`

This attribute specifies the default calling convention for all procedures in a
foreign block, `c` or `stdcall`:

```loke
@(default_calling_convention = "stdcall")
foreign kernel32 {
	@(link_name="LoadLibraryA") load_library_a  :: proc(c_str: cstring_view) -> Hmodule ---;
}
```

#### `@(deprecated=<string>)`

This attribute marks a procedure as deprecated. The compiler reports the
specified message for each use of the procedure.

```loke
@(deprecated="'open' is deprecated, use 'open_file' instead")
open :: proc() {
	...
}
```

#### `@(export)`

`@(export)` emits a variable or procedure symbol for external linking. It is
independent of [`@(public)`](#public), which controls access from other Loke
packages; a declaration may need both.

`@(export)` takes no argument. There is no enclosing export default. A foreign
block or package clause can have `@(public)`, but it cannot have `@(export)`. To
export conditionally, put the declaration in a `when` statement.

A procedure in a file-scope `impl` block is exported as a file-scope one is,
under its own name. A declaration in a foreign block has no definition to emit,
and a local declaration, which includes a member of a body-local `impl` block,
has no linkage, so neither can have `@(export)`.

Exported procedures must declare a [foreign calling
convention](#calling-conventions) and a
[foreign-ABI-safe](#foreign-abi-safe-types) signature. Exported variables must
also have foreign-ABI-safe types. [Generic](#generics) declarations cannot be
exported.

The exported name is the declaration's name or its
[`@(link_name)`](#link_namestring). Names are program-wide: duplicates produce a
compile-time error identifying both declarations. The names an implementation
gives its runtime and its executable's entry are reserved, and cannot be
exported; [C runtime](compiler-guide.md#c-runtime) lists this compiler's. A
declaration in a [foreign block](#foreign-system)
may bind an exported name; it then refers to the exported definition and must
declare the same kind and type, as two foreign declarations of one symbol must.

#### `@(intrinsic)`

`@(intrinsic)` declares, without defining it, a name in a bundled package that
the implementation supplies, such as `mem.Arena` or `unsafe.transmute`, so that
its signature and doc comment are written in the package's source. The
declaration adds nothing to what is supplied. A procedure ends with `---`, and a
type may be written `Name :: ---;`. The attribute is an error outside a package
the implementation supplies names to; [Intrinsic
declarations](compiler-architecture.md#intrinsic-declarations) has the rules.

#### `@(link_name=<string>)`

This attribute specifies the symbol name of a variable or procedure, which
cannot be empty or hold a NUL character. It can occur on an exported
declaration or on a declaration in a foreign block:

```loke
foreign libc {
	@(link_name = "abs")
	c_abs :: proc(value: i32) -> i32 ---;   // C `int`, not Loke `int`
}

@(export, link_name="lib_answer")
answer :: proc "c" () -> int {
	return 42;
}
```

#### `@(private)`

Names package visibility, which is already the default. It applies to top-level
declarations and struct fields, takes no argument, and does not create
file-private visibility. A declaration, struct field, or foreign block cannot
carry both `@(private)` and `@(public)`.

In a file with a [`@(public)`](#public) package declaration, it excludes a
declaration from the file-wide public default:

```loke
@(public)
package glfw;

@(private)
scratch_buffer: [64]u8;   // not part of the package API
```

#### `@(public)`

This attribute exports a top-level declaration or struct field from its package.
Without it, only code in the same package can use the declaration or field.

```loke
@(public)
LIMIT :: 64; // visible to importers of this package
@(public)
limit :: proc() -> int { return LIMIT; }
```

A variable is never public: `@(public)` on a file-scope variable, on one with a
`static` or `thread_local` modifier, or on a variable in a foreign block is a
compile-time error. Another package reaches the storage only through a procedure
that reads it, writes it, or returns a borrow of it, so a caller in another
package can hold a borrow that a [write effect](#global-write-effects) conflicts
with only when such a procedure visibly returns one.

```loke
counter: int;            // package-private

@(public)
count :: proc() -> int { return counter; }
```

Applying `@(public)` to the package declaration makes everything in that file
public by default, except its variables, which stay package-private:

```loke
@(public)
package geometry;
```

Within a public-default file, `@(private)` narrows an individual declaration
back down to package visibility.

#### `@(require_results)`

`@(require_results)` requires a call's results to be used or explicitly
discarded. A bare call statement that violates the requirement is a compile-time
error, and so is a local binding of the result whose name is never read
afterwards: binding a failure and never looking at it discards it as quietly as
dropping the call on the floor. Assignment to `_` explicitly discards a result.

Reading the name in any way satisfies the requirement, including `_ = binding`,
so the diagnostic asks only whether the binding was looked at, never whether
every variant was handled. Each result is asked separately: a required result a
call stores in a local, by its declaration or by an assignment, is a
compile-time error when no path reads it before the local is next written or
leaves scope. A read on one path is enough, as is a borrow of the local held
elsewhere; a value built in place, such as `.err(code)`, was produced by no call
and is not asked about.

```loke
outcome := save();
_ = outcome;
outcome = save();       // ERROR: overwritten or out of scope before a read
```

The requirement can originate in either a declaration or a result type:

- On a procedure declaration, it applies to that procedure's results regardless
  of their types. An [operator overload](#operator-declarations)'s is asked for
  where the operator is used: `a + b` is a call of it. On a procedure group or
  foreign block, it applies to the procedures in that group or block.
- On a type declaration (a union, struct, enum, or distinct type), it is a
  property of the type. It also applies when an aggregate contains that type,
  and is preserved through overloads, generic instances, imports, and calls
  through procedure values.

```loke
@(require_results)
save :: proc() -> bool {
	return true;
}

main :: proc() {
	save();                 // ERROR: the result is not handled
	uninspected := save();  // ERROR: the binding is never read
	_ = save();             // OK: the result is explicitly discarded
	saved := save();        // OK: read below
	_ = saved;
}
```

#### `@(test)`

Marks a file-scope procedure as a test, which a test build runs and no code may
name. `@(test=alone)` also keeps a runner from running another test of the
package beside it; the attribute takes no other value. See [Test
procedures](#test-procedures).

#### `@(zero=<variant>)` and `@(failure=<variant>)`

Written on a union's declaration. `@(zero=name)` gives the union a zero
value, and must name its first variant, whose payload is all-zero; see [Zero
values and `@(zero=)`](#zero-values-and-zero). `@(failure=name)` marks one
variant of a two-variant union as its failure, which is what
[`or_else`](#or_else-expression) and [`or_return`](#or_return-operator)
recognize; see [The failure protocol](#the-failure-protocol-and-failure).

```loke
@(zero=none, failure=none) Maybe :: union { none, some: int }
```

#### `@(required)`

On a struct field, requires every literal of the struct to supply it, and so
leaves the struct without a zero value. See [Required fields](#required-fields).

#### `@(synchronized)`

Marks a struct field, or a file-scope or `static` variable, whose declaring
package synchronizes every access to it: storage that an atomic operation or a
lock changes while other code holds only a read-only borrow. It takes no value.
A `thread_local` or other local variable, and a variable in a foreign block,
cannot carry it.

On a field, the attribute restricts access from outside the record's package:

- Reading, writing, or borrowing the field requires exclusive access to its
  record: an owner, temporary, or path through `^mut`, `[]mut`, or `inout`. A
  read-only `^T` or `[]T`, value parameter, or read-only binding cannot access
  it.
- While the owner is lent read-only, every access through the owner, including
  a read, conflicts with that loan as a write would.
- Borrowing the field excludes all other access to the owner until the borrow
  ends, as a mutable borrow does.

A plain read could otherwise race with an atomic operation through a read-only
loan on another thread.

```loke
peek :: proc(hits: ^sync.Atomic(int)) -> int {
	return hits.value;    // ERROR: through a read-only `^T`; call `hits.load()`
}

count :: proc() {
	hits: sync.Atomic(int) = {};
	view := &hits;
	total := hits.value;  // ERROR: `hits` is lent read-only to `view`
	_ = view.load();
}
```

The declaring package's own code is trusted to synchronize its accesses, as the
`Atomic` operations and `thread.Guard.get` do. Taking the field's address only
to convert it to `rawptr`, as `rawptr(&self.word.value)` does, accesses nothing
and is allowed; what is done through the raw pointer is [not
checked](#what-is-not-checked). A constant holding a synchronized field is never
[materialized](#materialization).

On a variable it says that the package vouches for every access to the variable
and through the carriers stored in it, so a call that writes or reads it
conflicts with no borrow of it but one of storage it owns, a spawned entry's
write to it is not reported as a likely race (see [Global write
effects](#global-write-effects) for both), and a `parallel` block's tasks may
use it (see [Globals while tasks run](#globals-while-tasks-run)). Since no
variable is [public](#public), only the declaring package reaches one directly.

`sync.Atomic(T).value`, `thread.Mutex(T).value`, and `thread.Monitor(T).value`
are synchronized, and so are the variables through which `core:log` publishes
the selected logging provider and hands out the standard logger.

#### `@(move_only)`

Marks a struct or union as having no copy operations, so a value moves and is
never copied: see [Lifecycle hooks and resource
types](#lifecycle-hooks-and-resource-types). It takes no value. A record or union
holding a move-only part is move-only without it, and a generic type's mark holds
for all of its instances.

```loke
@(move_only) Ticket :: struct { id: int }
@(move_only) Claim :: union { none, ticket: int }
```

#### `@(thread_affine)`

Written on a struct's or union's declaration. A value of the type must stay on the thread that created it, as a handle to
a window or another foreign resource tied to its thread must, or a value whose
`hook(drop)` must run there. It takes no value. The property propagates
structurally: a record, union, array, or container holding one, and a pointer,
slice, box, `Shared(T)`, map view, map iterator, or [iteration
adapter](#iteration-adapters) reaching one, is restricted too.

A thread-affine value cannot be moved, copied, or borrowed into another thread:
it may not reach an argument for a [`@(cross_thread)`](#cross_thread) parameter
(see [Concurrency and the memory model](#concurrency-and-the-memory-model)), nor
cross between a task and its parent (see [Borrows crossing between
tasks](#borrows-crossing-between-tasks)). A thread may create, use, and drop its
own thread-affine values. Ordinary types need no annotation. `thread.Guard(T)`
and `thread.Monitor_Guard(T)` are thread-affine, since a lock is released by the
thread that took it.

#### `@(wakes_on_drop)`

Written on a struct's or union's declaration. Dropping a value of the type may wake
threads waiting on the storage the value borrows, as releasing a lock or the
last endpoint on a side of a channel does. It takes no value. A value that is,
holds, or reaches one is checked at a `parallel` block's join (see [Releasing
before the join](#releasing-before-the-join)). Ordinary types need no
annotation.

#### `@(fieldwise_copy)`

Written on a struct's declaration. A record with a `hook(drop)` keeps its generated field-wise copy, as
one of the decisions under [Lifecycle hooks and resource
types](#lifecycle-hooks-and-resource-types) requires. It takes no value.

```loke
// Wipes its key before the buffer is freed. Each copy owns its own buffer and
// wipes it once.
@(fieldwise_copy) Key :: struct { id: int, bytes: [dynamic]u8 }

impl Key {
	wipe :: hook(drop) proc(self: inout Key) {
		foreach (&mut byte in self.bytes) { byte = 0; }
	}
}
```

It is right when every field owns its data and the hook adds a step each value
needs once. It is an error on a record that has no generated copy to keep: a
`@(move_only)` one, one with a `hook(copy)`, or a non-generic one with a move-only
field. It is also an error on a record with no `hook(drop)`, so that adding a hook
later still asks for a decision.

#### `@(positional)`

Written on a struct's declaration. The order of the struct's fields is part of
its public interface, as the order of a procedure's parameters is, so another
package may write its [literal](#struct-literals) positionally and
[destructure](#destructuring) it. It takes no value. Reordering, adding, or
removing a field of such a struct can break the packages that use it. A generic
struct's mark holds for all of its instances, and a `distinct` type over the
struct has the struct's fields, so it is positional too.

```loke
// In `geom`.
@(public, positional) Point :: struct {
	@(public) x, y: int,
}

// In another package.
p := geom.Point{3, 4};
x, y := p;
```

The attribute changes nothing else: a field the other package cannot see still
cannot be supplied or bound there, and in the declaring package every struct is
positional without it. It is for a record whose order is its meaning, such as
the `x`, `y`, `z` of a vector. A record whose fields are told apart only by
their names should stay without it.

#### `@(cross_thread)`

Marks a parameter whose argument goes to another thread, so that every call is
checked as a call of `core:thread`'s `spawn` is. It takes no value, and it is
part of the procedure type, as [`@(escape=<level>)`](#escapelevel) is: a
procedure converts to a type that marks more parameters `@(cross_thread)`, whose
calls check more, but not to one that marks fewer.

- On a `move` parameter, which must also be `@(escape=static)`, it applies the
  checks under [Concurrency and the memory
  model](#concurrency-and-the-memory-model) to the argument. Nothing shorter
  than the process bounds a thread the call starts, so a borrowed parameter
  cannot carry it.
- On a parameter of procedure type, it says that the procedure runs on another
  thread, and a named procedure passed there whose effect writes shared storage
  gets the race warning under [Global write effects](#global-write-effects). A
  procedure value carries no state, so nothing else is checked. On a `..` pack
  of procedure type, it applies to each procedure written in the pack.
- On any other parameter, or on a foreign procedure's parameter, it is an error:
  what foreign code hands to a thread is not checked.

```loke
run_on_thread :: proc(
	@(cross_thread) entry: proc(job: move Job),
	@(cross_thread, escape=static) job: move Job,
) {
	worker := thread.spawn(entry, move(job));
	worker.join();
}
```

`thread.spawn` marks its entry and its argument. The entry's type marks its own
parameter [`@(concurrent_regions)`](#concurrent_regions), which the checked
argument meets, so an entry that marks its parameter may hand on what it was
given, and one that does not converts to that type. A user-written thread
wrapper or executor that marks its parameters is checked as `thread.spawn` is;
one that omits the attribute, such as a foreign one, crosses threads unchecked.

#### `@(concurrent_regions)`

Marks a parameter whose argument is in allocator regions that accept concurrent
use, which a caller can know and a body cannot. The regions are those backing
the owners the argument holds, those its `Allocator` handles name, those its
providers provide, as an arena lent `inout` does, and those of the storage its
pointers and views lead to. It takes no value and marks a
parameter of any mode, a receiver included. It is part of the procedure type,
as [`@(cross_thread)`](#cross_thread) is: a procedure converts to a type that
marks more parameters, whose calls check more, but not to one that marks fewer.

Each call checks the argument. Each of its regions must be the default
provider's, the only one that accepts concurrent use, or one the calling
procedure received through a parameter of its own that carries this attribute
or `@(cross_thread)`. A region the caller created, one it received through any
other parameter, and one the checker cannot name, such as an `Allocator` read
from a global or held in one, are errors.

In the body, a region of the parameter accepts concurrent use:

- an owner backed by it may go to a `@(cross_thread)` parameter (see
  [Concurrency and the memory model](#concurrency-and-the-memory-model)); and
- a task that may operate on it reserves nothing, so other tasks and the parent
  may use it meanwhile (see [Allocators and tasks](#allocators-and-tasks)).

A `@(cross_thread)` parameter's regions were checked the same way, so both
hold for it too. In every other respect the region stays a received one:
[result provenance](#allocator-regions-and-region-provenance), owner escape,
and the reset rules are unchanged. The promise covers what the caller passed.
An owner the body builds with another allocator and stores in the argument
keeps that allocator's region, in the body and in the caller after the call.

A task's parameter, and that of a thread's entry, is a parameter like any
other. Unmarked, its regions are received ones: a task may be given an owner in
an arena, which it reserves (see [Allocators and
tasks](#allocators-and-tasks)), and such an owner must not reach another
thread. Marked, the argument is checked by the
[spawn statement](#spawn-statements), or was checked as `thread.spawn`'s own
`@(cross_thread)` argument, and the worker may send on what its state holds:

```loke
serve :: proc(jobs: move thread.Receiver(Job), replies: move thread.Sender([dynamic]Change), @(concurrent_regions) index: move Index) {
	foreach (job in jobs) {
		index.apply(job);
		_ = replies.send(exchange(inout index.changes, {}));   // `index`'s own storage, not a copy
	}
}
```

```loke
send_all :: proc(send: ^thread.Sender(Job), @(concurrent_regions) queue: inout [dynamic]Job) {
	for (case .some(job) = queue.pop()) {
		_ = send.send(move(job));        // `job` is in `queue`'s regions
	}
}

fan_out :: proc(@(concurrent_regions) allocator: Allocator) {
	parallel {
		spawn allocate_work(allocator);
		spawn allocate_work(allocator);  // nothing is reserved
	}
}

arena := mem.Arena.init();
fan_out(arena.allocator());              // ERROR: `arena` serves one thread at a time
```

The attribute is an error on a foreign procedure's parameter, whose body is not
checked, and on a `..` pack. It is also an error beside `@(allocator_reset)`,
since a region a call may reset serves one thread at a time, and beside
`@(cross_thread)`, which checks the argument's regions already.

#### `@(default_allocator=<string>)` and `@(default_logger=<string>)`

On the root package clause, select the program's default allocator and logging
providers by naming a factory as `"<import path>:<name>"`. Rejected on an
imported package. See [Selecting a provider](#selecting-a-provider).

#### `@(subsystem=<string>)`

On the root package clause, `"console"`, the default, or `"windows"`: whether a
Windows executable is a console program, which gets a console window when
started outside a terminal, or a windowed program, which does not. The program
is otherwise unchanged: the same startup calls the same `main`, with the same
arguments and exit status.

```loke
@(subsystem = "windows")
package main;
```

The attribute may occur at most once across the root package, and is rejected
on an imported package, as a [provider selection](#selecting-a-provider) is. It
changes only an [executable build](#build-modes); a test build is always a
console program. Other targets have no subsystem and ignore the attribute.
[Windowed programs](compiler-guide.md#windowed-programs) describes what such a
program's standard handles are.

#### `@(stack_size=N)`

On the root package clause, the bytes of stack to reserve for the main thread,
and for each other thread that is started without a size of its own, as those
of [`core:thread`](standard-library.md#corethread) are. `N` is a constant
integer from 65536 (64 KiB) to 1073741824 (1 GiB), which the system may round
up.

```loke
@(stack_size = 8 * MIB)
package main;

MIB :: 1024 * 1024;
```

The attribute may occur at most once across the root package, and is rejected
on an imported package, as a [provider selection](#selecting-a-provider) is. It
applies to an [executable build and a test build](#build-modes); the threads
that run an object build's code are its host's. Without it, a Windows
executable reserves 1 MiB. On Linux the limits a program is started with decide
its threads' stacks, and the attribute is ignored.

Running out of stack is not a [panic](#panics-and-unwinding): the program ends
abnormally, with no cleanup, under either [panic strategy](#panic-strategy).
[Stack size](compiler-guide.md#stack-size) describes what is reported.

### Extension attributes

Qualified attribute names, such as `@(tool.name)`, are reserved for explicitly
enabled toolchain extensions. An unknown namespace is an error. Portable source
must not depend on extension attributes for parsing, type identity, ownership,
lifetime, or control-flow semantics.

### Layout and ABI attributes

Layout and ABI annotations use the same `@(...)` syntax as declaration
attributes. This is the language's only annotation syntax. The [compile-time
built-ins](#compile-time-built-ins) are predeclared identifiers, not directives
or annotations.

#### Record layout attributes

##### `@(packed)`

This attribute applies to a struct. It removes the padding normally inserted
between fields to satisfy their alignment requirements. Fields remain in source
order.

Individual packed fields are not addressable, even at aligned offsets, but the
whole struct is. A binding that would name a packed field instead holds a copy;
it cannot be borrowed or marked `&mut`. This applies at any nesting depth to:

- switch bindings over packed payload fields or payloads reached through a
  packed struct;
- `foreach` leaves over elements of an array stored in a packed struct, or
  fields of packed elements.

```loke
@(packed) Packed :: struct { x: u8, y: i32, z: u16, w: u8 }
```

##### `@(align=N)`

This attribute can be applied to a struct or union. It specifies that the value
is aligned to `N` bytes. Fields remain in source order.

```loke
@(align=4) Aligned_Flag :: struct {
	set: bool,
}
@(align=4) Aligned_Value :: union {
	number: i32,
	byte_value: u8,
}
```

#### Procedure parameter attributes

##### `@(c_vararg)`

Used to interface with vararg functions in foreign procedures.

```loke
foreign libc {
	printf :: proc(format: cstring_view, @(c_vararg) args: ..) -> i32 ---;
}
```

The parameter is the declaration's last, the only name in its group, and takes no
other attribute. A procedure type has none. It writes `..` with no type: a C variadic argument has no Loke element type, and each uses
the C default argument promotions. A bare `..` is legal only with the attribute;
any other variadic parameter names its element type. A call to such a procedure
is positional: it names none of its arguments.

Such a procedure may be a member of a [procedure
group](#explicit-procedure-overloading). Each argument past its fixed parameters
then ranks as "any other built-in implicit conversion" when it can be passed at
all, and the candidate counts as variadic for the tie-breakers. An unfixed
constant is passed at its default type, so one that type cannot hold cannot be
passed, and a call that names an argument has no C-variadic candidate.

##### `@(by_ptr)`

Adapts a foreign const-reference parameter to a pointer-based ABI while keeping
it read-only in Loke. It is allowed only on foreign declarations, not in a
procedure type, nor as a performance annotation for ordinary parameters.

```loke
foreign graphics {
	draw_mesh :: proc(@(by_ptr) mesh: Mesh) ---;
}
```

This represents the C signature:

```c
void draw_mesh(const Mesh *mesh);
```

##### `@(allocator_reset)`

Marks an `Allocator` parameter whose region may be reset by a successful call.
The effect is part of the procedure type. At each call site the compiler
substitutes the supplied allocator's region identity and rejects the call while
an owning value or borrow from that region is live.

A Loke procedure is verified: every `free_all` operation on a region that
existed before procedure entry, and every call through another reset-capable
parameter, must be covered by one of the procedure's own `@(allocator_reset)`
parameters. A procedure may freely reset a region it created locally. Foreign
procedures carrying the attribute are programmer promises. A pre-existing
allocator that may be reset must be passed explicitly; hidden resets through
globals are not permitted.

##### `@(escape=<level>)`

Bounds retention of a borrowed argument, or of an owner taken by `move`: `none`,
`result` (the default), `stored`, or `static`, in increasing order. The
parameter's type must reach a borrow carrier, or the parameter must be `move`.
The bound is part of the procedure type and applies to bodies, indirect calls,
and generic calls. See [Escape levels](#escape-levels).

```loke
pick :: proc(input: []int, @(escape=none) scratch: []int) -> []int {
	return input; // returning `scratch` instead is an error
}
```

## Analysis guarantees

The chapters above state the rules a program is written against. This appendix
states what a conforming implementation must also prove, so that a program
accepted today is accepted tomorrow and by another implementation. It is as
normative as the rest of this document; [known-gaps.md](known-gaps.md) records
where the compiler falls short of it, and
[compiler-architecture.md](compiler-architecture.md) how this implementation
goes beyond it.

### Minimum provenance precision

This specification guarantees the following carrier-path precision. These are
minimum analysis budgets for conforming implementations, not limits on legal
type sizes. Each guarantee applies while the other budgets are also satisfied:

| Dimension | Minimum guarantee |
| --- | --- |
| Aggregate nesting | Preserve carrier leaves reached in at most **4 projection steps**. A record field, union alternative, or array element costs one step; a map entry plus its key/value projection costs two. The carrier itself costs no step. |
| Carrier paths | Preserve at least **64 paths per value type**, after applying the other shape rules. Fields without borrows cost no paths. |
| Fixed arrays | Distinguish every element of arrays of **1 through 8 elements**, when selected by a compile-time-known index. |
| Dynamic arrays | Distinguish the **first 8 elements**, when selected by a compile-time-known index, wherever doing so keeps the value's type within its carrier paths. Later elements share a path, as may all of them otherwise. An operation that moves elements between indices joins what they hold ([Values that contain borrows](#values-that-contain-borrows)). |
| Chosen places | Distinguish at least **8 places of each storage** a carrier may point into, and **64 places in all**, when its value is chosen among borrows by branches or reassignment, as `q := &mut s.a if flag else &mut t.b`. Places of one storage do not count against another's 8. A place inside another counts as that one. A carrier that may point into more than one storage may be taken to point at each of its places in every one. |
| Map entry width | Distinguish constant keys when the nonrecursive key and value shapes together contain at most **2 carrier paths**, measured before replicating entries. |
| Constant map keys | Distinguish at least the first **4 distinct supported constant keys encountered per procedure**, shared across its maps. Supported keys are strings, booleans, runes, and integers representable in signed 64 bits, in a map whose keys compare by the built-in `==` alone. A key whose comparison runs an inherent `==` is an unknown key, since that `==` may find two constants equal. Key identities are local to the body; result contracts merge map entries across calls while preserving enclosing paths and the key/value distinction. |

Beyond these minimums, an implementation may merge paths conservatively and
reject code that a more precise analysis accepts. Unknown indices and keys also
overlap every possible element or entry. Lost precision never removes a lifetime
or capability check.

A diagnostic caused by an analysis budget must name the limit. If merged paths
could explain the rejection, it must describe the dependency as possible
(the value *may* depend on that storage), not certain.

### Carrier tracking

These rules say how the [carrier paths](#values-that-contain-borrows) of a value
follow it through writes and calls.

Replacing a borrow through a carrier ends the previous borrow only in the
storage actually written. If several destinations remain possible, a write
cannot prove that any other destination's old content was replaced. Taking the
address of a known place identifies that place independently of the targets of
carriers stored inside it.

A call that can overwrite carrier-valued storage cannot leave an earlier target
assignment as proof of its contents. Unresolved targets after the call
contribute uncertainty, including through nested carriers, box payloads, map
keys and values, literal container elements, `inout` arguments, and variadic
arguments. The effective parameter capability also applies to a success payload
selected by `or_else` and to its fallback. Read-only access to a carrier's own
storage does not replace its target, though writable carriers inside a read-only
wrapper keep their own capabilities.

A stored success selected by `or_else` or `or_return` keeps the payload's
carrier paths without its former variant step, just as a directly used success
does. Unboxing preserves the payload's carrier targets, and checked variant
extraction with `as` preserves them below the checked result's success step.
An owner-to-view conversion names the owner's backing storage, separately
from the targets of carriers stored inside it. Copies and reslices of a view,
including a slice literal's hidden array, share that storage: a call that can
replace its carriers cannot leave another view's earlier target facts as proof
of their contents.

Borrowing a switch payload in anonymous storage retains that storage identity
for subsequent reads, writes, and callee effects. Owners written into a slice
literal's hidden array retain their allocator dependencies until their actual
cleanup; extracting or copying an owner out keeps any dependencies retained by
the extracted or copied value. Region queries still distinguish allocator
handles from owners in sibling fields.

### Region tracking

These rules say how precisely the [region
provenance](#allocator-regions-and-region-provenance) of an owner follows it
through unions, bindings, views, copies, and containers.

Wrapping a record in `Option` or `Result`, unwrapping it, binding its payload or
payload fields in a `switch`, or projecting it from a temporary result preserves
that separation and the record's own moved-parameter dependency. Each variant
keeps its payload's field provenance independently, including when an error owns
storage. Keeping the whole union keeps the dependencies of every possible
variant; unwrapping a success keeps only that success payload's dependencies. An
error propagated by `or_return`, directly or through a mapper, keeps the
propagated payload's region dependencies too.

A borrowed switch binding names the subject's payload storage: writes through
the binding, including writes by a called procedure, update the subject's region
dependencies. Known destinations keep their lifetime constraints and region
updates when an unresolved target is also possible; the unresolved destination
additionally retains the ordinary owner-escape restriction. Reading a carrier
without resolved target facts retains that uncertainty even when an earlier
assignment named known storage. Each possible source of an indirect load
contributes to that set; a source with unresolved targets cannot be dropped
because another source is known. A consuming binding owns its payload until it
is moved, dropped, or cleaned up. The same lifetime rule applies to a received
`move` parameter and to an evaluated owned argument while later arguments run.
Once a moved argument reaches the callee, that parameter's lifetime determines
whether a reset inside the callee is allowed; an owned temporary lent to a value
parameter remains live until the call returns. Producing a view or erasing the
temporary does not end its owner: it stays live until the complete expression
ends, or until the enclosing block ends when a local extends its lifetime. A
reset in a deferred statement must respect that cleanup order.

A mutable view of array storage retains that array's identity, so owners written
through the view contribute to the array's region dependencies until cleanup.
Storing a pointer or view in a local preserves the same destinations as passing
it directly. A read-only outer carrier can still reach writable carriers in its
contents: owner writes through those nested carriers update the destination
storage's region dependencies too.

A container's backing allocation is separate from its elements' regions,
including inside records, boxes, and unions. A generated clone replaces the
container allocation while preserving any element allocations retained by
logical copies. Escape checks for a copy into longer-lived storage use those
copied dependencies, including the destination allocator, rather than the source
allocation replaced by the copy. Destructured declarations and assignments apply
this rule to each copied field, without invoking the containing record's copy
hook. Implicit copies into union variants, declarations and assignments that
widen a union, checked variant copies with `as`, and error payloads copied by
`or_return` follow the same rule. Widening remaps the copied payload's region
paths by label after the copy has replaced its backing allocations. A conversion
between a [distinct type](#distinct-types) and its underlying type keeps each
field's dependencies, an allocator handle's region included. Unboxing
transfers the payload's dependencies without retaining the allocation released
by `unbox`. The same separation applies to a shared control block and its
payload: payload owners constrain its lifetime, but a payload's allocator handle
does not itself own an allocation in that region. A map copies its keys, so one
inserted through indexing, through a method, or by a map literal keeps the regions
its copy shares, including when the literal is returned directly.

### Overlap at a join

[Releasing before the join](#releasing-before-the-join) rejects a kept value whose
borrowed storage may overlap storage a task borrows. Two roots are compared this
way:

One root with overlapping paths may overlap, and so may what two carriers in one
parameter borrow, as two parameters' may; so may unknown storage and anything,
and a parameter's storage and another parameter's or a global's, which the caller
may have made the same, unless their types rule it out. Two such roots may overlap
only where an object one's type reaches is, holds, or lies within an object the
other's reaches: the root's own type, and what its pointers, views, and owned
payloads point to, at any depth. Holding counts fields, fixed-array elements, and
variants, through `distinct`. A raw or foreign pointer, a `dyn` value, or a type
parameter reaches storage of any type. A local of the procedure overlaps no other
root.

## Required diagnostics

Diagnostics must identify the details required by the relevant rule. The table
collects those requirements for conformance checking; omitting one is a defect.

| When | The diagnostic names |
| --- | --- |
| A no-zero type is asked for a zero | the operation, and the two ways out: `@(zero=first_variant)`, or explicit construction ([§](#types-with-no-zero-value)) |
| A record declares `hook(drop)` without saying how it is copied | the hook, and the decisions in this order: `@(move_only)`, `hook(copy)`, `@(fieldwise_copy)`; only `move_only` when a field already makes it move-only ([§](#lifecycle-hooks-and-resource-types)) |
| A variant or enum switch is not exhaustive | the variants it did not cover ([§](#inspecting-a-union)) |
| An overloaded call stays ambiguous | every maximal candidate with its signature, and why selection failed, in the programmer's terms rather than as a rank vector or a tie-breaker number ([§](#operator-lookup-and-overload-resolution)) |
| An overloaded call's result does not fit its destination | the member the arguments selected ([§](#operator-lookup-and-overload-resolution)) |
| A switch header is written `switch (name in subject)` with an undeclared `name` | that a switch binds in its cases, and the `.variant(name)` case that does ([§](#inspecting-a-union)) |
| A `foreach` header is written `(&mut value, index in sequence)` or `(&mut value in map)` | the adapter or destructuring that supplies the index or key ([§](#element-bindings)) |
| A required interface application does not hold | the concrete application and the interface-body line that failed; "constraint not satisfied" alone is a defect ([§](#interface-bodies)) |
| A mutating slot is called through a `dyn I` | `dyn mut I`, as a capability error rather than a missing member ([§](#borrowed-dynamic-interface-values)) |
| Constant declarations form a cycle | the cycle as a path of constant declarations ([§](#constant-declarations)) |
| Packages import each other in a cycle | the cycle as a path of import statements ([§](#import-cycles)) |
| A runtime value reaches a compile-time context | the runtime binding that prevented evaluation ([§](#compile-time-phases)) |
| Compile-time evaluation exceeds a resource limit | the limit; evaluation never silently moves to runtime ([§](#compile-time-procedure-evaluation)) |
| An error occurs inside a static `foreach` | the element and its source descriptor or index ([§](#static-foreach-expansion)) |
| An `inout` or `move` marker is missing at a call | the parameter and the mode it needs ([§](#parameter-semantics-and-abi-lowering)) |
| A `where`-excluded method is called | the ordinary missing-member error, with a note pointing at the bound that did not hold ([§](#where-clauses)) |
| An analysis budget forces a rejection | that budget limit, and the dependency as possible rather than certain ([§](#minimum-provenance-precision)) |
| A suspended carrier is used during a reborrow | both ends: where the reborrow was taken, and the later use keeping it live ([§](#weakening-and-reborrows)) |
| Two borrows conflict | the root, the borrow, the conflicting operation, and the later use keeping the borrow live ([§](#places-and-overlap)) |
| An owner escapes its allocator region | the escaping owner and its shorter-lived region ([§](#allocator-regions-and-region-provenance)) |
| An unchecked pointer operation is written in a file that does not import `core:unsafe` | the operation, and the missing import ([§](#the-unsafe-package)) |
| Integer arithmetic overflows at compile time | the mathematical result, and the type it does not fit ([§](#integer-overflow)) |
| Two `@(export)` declarations use one symbol name | both declarations ([§](#export)) |
| A value kept past a join may hold up a task | the kept value, the storage it and a task may share, and the joining block ([§](#releasing-before-the-join)) |

[`@(require_results)`](#require_results) also requires a diagnostic for a result
that is neither read nor explicitly discarded. Warnings beyond these, such as
the compiler's [copy-cost
diagnostics](compiler-guide.md#copy-cost-diagnostics), are not part of the
language.

## Glossary

Terms this specification gives a precise meaning, with the section that defines
each.

| Term | Meaning |
| --- | --- |
| **bare bound** | A `where` bound that is a plain interface application, not negated and not one side of `||`. Besides filtering, it grants the declaration the slots and associated constants that satisfied it. See [where clauses](#where-clauses). |
| **borrow carrier** | A value that refers to another root without owning it: `^T`, `[]T`, a view, a `dyn` value, a parameter access path. See [Storage roots and borrow carriers](#storage-roots-and-borrow-carriers). |
| **capability** | Whether a borrow is read-only or mutable. It is part of the carrier's type, spelled `mut`: `[]mut T`, `^mut T`, `dyn mut I`. See [Capabilities and the one rule](#capabilities-and-the-one-rule). |
| **carrier path** | A projection path from a value to a borrow carrier inside it. A record holding a `[]int` is checked wherever a bare `[]int` is. See [Values that contain borrows](#values-that-contain-borrows). |
| **dyn-compatible** | An interface that can be erased behind a finite set of slots and called without knowing the subject's size, so `dyn I` can be formed. See [Dyn compatibility](#dyn-compatibility). |
| **extension member** | A member declared by an `impl` outside the subject type's package; visible only in the package that declares it. See [Methods and implementation blocks](#methods-and-implementation-blocks). |
| **fallible expression** | An expression whose type is a union of exactly two variants carrying `@(failure=name)`. This shape, not a privileged name, is what `or_else` and `or_return` recognize. See [Typed fallibility](#typed-fallibility). |
| **inert** | A value on which dropping does nothing: the zero value of a type with a drop hook, or a lexical source after `move` or `drop`. See [Lifecycle hooks and resource types](#lifecycle-hooks-and-resource-types). |
| **inherent member** | A member declared by an `impl` in the subject type's own package. Contrast an extension member. See [Methods and implementation blocks](#methods-and-implementation-blocks). |
| **invalid representation** | A bit pattern that is no value of its type, such as a `bool` byte other than 0 or 1 or an enum value naming no member. Producing one is undefined behavior. See [Invalid representations](#invalid-representations). |
| **join** | Where a `parallel` block waits for every task it started, after its own cleanup, on every exit. See [Parallel blocks](#parallel-blocks). |
| **live / dead** | A local is *live* once fully assigned and *dead* before that, or after `move` or `drop`. Only a live local may be read, borrowed, addressed, moved, or dropped. See [Variable declarations](#variable-declarations). |
| **managed value** | An owning value whose resources are released automatically when it leaves scope. See [Managed values and storage](#managed-values-and-storage). |
| **materialize** | To give a constant or temporary read-only storage because a use needs an address, such as `&` or a non-constant index. See [Materialization](#materialization). |
| **mode** (iteration) | Which of borrowed or mutable traversal a `foreach` header selects. See [Traversal modes](#traversal-modes). |
| **move-only** | A type with no copy operations: one marked `@(move_only)`, or a record or union with a move-only part. Its values transfer with `move` or as temporaries and are never copied. See [Lifecycle hooks and resource types](#lifecycle-hooks-and-resource-types). |
| **one rule** | A checked borrow may be used only while its root is live, and every access to the root while the borrow is live must be compatible with the borrow's capability. See [Capabilities and the one rule](#capabilities-and-the-one-rule). |
| **place** | A storage root plus a normalized projection path through fields, indices, ranges, and dereferences. Borrow compatibility is decided for places, not names. See [Places and overlap](#places-and-overlap). |
| **place position** | A position that names a location rather than a value: an assignment target, the operand of `&`, or an `inout` argument. It selects which indexing operation runs. See [Indexing and slicing](#indexing-and-slicing). |
| **reborrow** | A carrier derived from an existing mutable carrier: a copy, a reslice, `&xs[i]`, or a `foreach` over it. The source is suspended until the reborrow's last use. See [Weakening and reborrows](#weakening-and-reborrows). |
| **region provenance** | The allocator region backing an owning value, which must outlive it. See [Allocator regions and region provenance](#allocator-regions-and-region-provenance). |
| **root provenance** | The root a borrow names and the capability it is reached through. Distinct from region provenance; see [How root and region provenance compose](#how-root-and-region-provenance-compose). |
| **slot** | A named method requirement in an interface, written `slot name: proc(...)`. A `dyn` view calls it through the witness. See [Interface bodies](#interface-bodies). |
| **specialization binding** | A `$name` introducing a compile-time input or pattern name. `$` appears only where the name is bound. See [Compile-time phases](#compile-time-phases). |
| **storage root** | A variable, value temporary, or allocation that owns storage, and the anchor for borrows of it. Cleanup policy does not decide what is a root. See [Storage roots and borrow carriers](#storage-roots-and-borrow-carriers). |
| **task** | A call a `spawn` statement starts on a thread of its own or on a worker of its block's pool, lasting until its block's join. See [Spawn statements](#spawn-statements). |
| **temporary** | A value not bound to a name. It lives until the end of its complete expression, or of the enclosing statement in a `foreach`, `switch`, or `if` header, or of its block when a local's value borrows it. A temporary transfers where a place would be copied. See [Temporaries and procedure boundaries](#temporaries-and-procedure-boundaries). |
| **unfixed constant** | A constant with no fixed type until context converts it, such as the literal `42`. See [Unfixed constants](#unfixed-constants). |
| **window** | The points of a `parallel` block reachable from an executed `spawn`, up to the join, where tasks may be running. See [Globals while tasks run](#globals-while-tasks-run). |
| **witness** | Immutable evidence that a concrete type satisfies an interface's named slots. One per `(Interface, Concrete, arguments...)` tuple; not a source-level value. See [Runtime polymorphism](#runtime-polymorphism). |
| **yield mode** | How an iterator hands back each element (owned, borrowed, mutable, or a record lending some fields), read from `next`'s `Item` against `Element`. It fixes what a loop binding receives. See [Yield modes](#yield-modes). |

## Library types assumed by this specification

The specification uses these library declarations. Their complete APIs belong to
their packages; only behavior required by the linked sections is part of the
language definition.

| Declaration | Package | Used by |
| --- | --- | --- |
| `os.Args`, `os.args`, `os.exit` | `core:os` | [program entry and exit](#program-entry-and-exit) |
| `fs.File`, `fs.open_read`, `File.close` | `core:fs` | [`defer`](#defer-statement), [lifecycle hooks](#lifecycle-hooks-and-resource-types) |
| `String_Builder` | `core:strings` | [string](#string-type) |
| `C_String` | `core:cstrings` | [C string views](#c-string-views) |
| `Small_Array(T, N)`, `Bit_Set(Enum)`, `Enum_Array(Enum, T)` | `core:container` | [fixed-capacity arrays](standard-library.md#fixed-capacity-arrays), [enum iteration](#iterating-an-enumeration) |
| Standard interfaces | `base:interfaces` | [interface catalogue](standard-library.md#standard-interface-catalogue) |
| `meta.Field`, `meta.Enum_Value`, `meta.Variant` | `base:meta` | [compile-time reflection](#compile-time-reflection) |
| `Option.find`, `Option.find_mut` | `base:runtime` | [operator ownership](#operator-ownership) |
| `Result.map_error`, `Option.ok_or` | `base:runtime` | [changing error domains](#changing-error-domains) |
| `Uninit(T)` | `base:runtime` | [uninitialized capacity](#uninitialized-capacity) |
| `Allocator_Error`, `Allocator`, `mem.Arena` | `base:runtime`, `core:mem` | [allocators](#allocators) |
| `Logger` | `core:log` | [build-selected providers](#build-selected-providers) |
| `Source_Code_Location` | `base:runtime` | [`caller_location`](#caller_location), [`source_location`](#source_location-or-source_locationentity) |
| `math.wrap`, `math.to`, `math.checked_add`, `math.wrapping_add`, `math.floor_div`, `math.floor_mod`, `math.fma`, and their siblings | `core:math` | [type conversion](#type-conversion), [integer operators](#integer-operators), [floating-point operators](#floating-point-operators) |
| `Shared(T)`, `Weak(T)` | `base:runtime` | [shared ownership](#shared-ownership) |
| `Atomic(T)`, `Once`, `Lazy(T)`, `fence`, `Memory_Order` | `core:sync` | [concurrency](#concurrency-and-the-memory-model), [atomic operations and `Once`](standard-library.md#atomic-operations-and-once) |
| `thread.spawn`, `thread.Mutex(T)`, `thread.Monitor(T)`, `thread.Guard(T)`, `thread.Monitor_Guard(T)`, `thread.Channel(T)`, `thread.Sender(T)`, `thread.Receiver(T)`, `thread.Ring_Sender(T)`, `thread.Ring_Receiver(T)`, `thread.Pool` | `core:thread` | [concurrency](#concurrency-and-the-memory-model), [structured concurrency](#structured-concurrency) |
| Slice algorithms | `core:slice` | [sequence types](#sequence-types) |
| SIMD operations | `core:simd` | [SIMD vectors](#simd-vectors) |
