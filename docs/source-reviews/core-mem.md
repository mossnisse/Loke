# Review of `core/mem`

Covers `mem.loke` at `a5426098`. Every declaration is `@(intrinsic)`, so the file is an interface and its documentation; there is no body to simplify or speed up. Both findings are about the shape of that interface and need a decision before any edit.

## Findings

### P2. The fallible constructors are named apart from the ones they pair with

`Arena` and `Scratch` are made by [`Arena.init`](../../core/mem/mem.loke#L98) and [`Scratch.init`](../../core/mem/mem.loke#L124), and their fallible forms are the package-level [`try_arena`](../../core/mem/mem.loke#L139) and [`try_scratch`](../../core/mem/mem.loke#L146). Everywhere else a `try_` name is its partner's name with the prefix: `box` and `try_box`, `unsafe.new` and `unsafe.try_new`, `clone` and `try_clone`, and in `core:container` `Deque(T).init` and `Deque(T).try_init`, with the same pair on `Priority_Queue` and `Dynamic_Index_Set` ([comments.md](../comments.md#the-allocation-built-ins-follow-the-try_-convention) records the convention). Here a reader who knows `mem.Arena.init(parent)` has to learn that the other spelling is `mem.try_arena(parent)`, and the doc comment has to introduce each as "`Arena.init`, reporting a failure…".

`Arena.try_init` and `Scratch.try_init`, with the same parameters, would follow the rule and sit in the `impl` blocks beside what they vary. It is a breaking rename: the spec's [`core:mem`](../standard-library.md#coremem), `src/region.odin`, the tests and a CHANGELOG upgrade note move with it. Not verified: that an `@(intrinsic)` member of the type may return `Result(Arena, Allocator_Error)`; nothing in the declaration rules read for this review forbids it.

### P3. `Scratch` is `Arena` without one constructor

The [doc comment](../../core/mem/mem.loke#L108) says so in as many words: "always provider-backed: an `Arena` without `from_buffer`". The compiler and runtime agree: `src/region.odin` calls them "the same thing … two nominal types because design.md publishes two names", and `runtime/loke_rt.h` "the same control block under two names". The second name costs a type, an `init`, an `allocator`, a `try_` twin, and a sentence in every rule that has to say "`Arena` or `Scratch`", and it gives a caller nothing an `Arena` lacks: `mem.Arena.init()` is already a provider-backed region.

Judged on what it does, the type is a name for an intent ("this region is temporary"). That may be worth a name, but the documents do not say so, and [design.md](../design.md#allocators) offers the two as interchangeable. Either record in comments.md why the language publishes both, or drop `Scratch`. This is a language decision, so it belongs in [open-questions.md](../open-questions.md) until taken.

## Structure and cost

- The doc comments are accurate where they were checked: a 96-byte buffer hosts an arena and a 95-byte one panics with "this buffer is too small to host an arena"; the `via arena.allocator()` and `free_all` example compiles and runs; and `L0537` is the diagnostic for a reset under a live borrower.
- `from_buffer` having no fallible form is right and the comment on `try_arena` says why: there is nothing to allocate.
- The `policy` parameter is last and defaulted on all four constructors, as the spec requires.
- The header's maintainer comment explains why the two types are compiler-owned (the region lattice must recognize them). That reasoning stands whichever way the second finding goes.
