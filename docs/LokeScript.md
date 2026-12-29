# LokeScript

**Status: proposal.** The ship example below has run as ordinary native
Loke. The sandbox, WebAssembly target and reload support are proposed work.
Nothing here changes the language or commits the project to a schedule.

## Goal

Let a player install a mod from a stranger and let the mod author write
ordinary Loke against a package supplied by the game. The game decides
what the mod can see and what it can change. If a mod fails, the host should
be able to keep running the game and the other mods.

Start with a small unit of work. The host asks for a decision, supplies
the data needed to make it and checks the answer before acting. A mod
can choose which ship to chase without ever getting access to the game
world. An editor could ask for a set of edits to a document the same way.

**Share the API as source.** Compile the same Loke package into the host
and the mod. Each gets its own values and can use the package's methods,
generics and helpers locally. The cost is that the host has to describe
each decision and move data across the sandbox. A mod cannot borrow the
host's live `^mut World`.

Try [WebAssembly](#webassembly) first for untrusted mods. Keep direct
access to host storage for extensions the host trusts as much as its
own code. Defer a [language profile](#a-language-profile) until we know
where authors need help.

## A ship chooses a target

In [entities.loke](../examples/entities.loke), each arriving ship chases
the nearest ship already present. To let a mod choose a different tactic,
the game keeps a list of eligible ship handles. It sends just the distance
to each ship, in the same order.

The game supplies this package.

```loke
@(public)
package game;

Target :: struct { distance: int }
```

The author writes a sibling package for the original tactic.

```loke
package tactics;

import "../game";

@(public)
choose :: proc(targets: []game.Target) -> Option(int) {
	if (targets.len() == 0) { return .none; }
	best := 0;
	foreach (target, i in targets.indexed()) {
		if (target.distance < targets[best].distance) { best = i; }
	}
	return .some(best);
}
```

With distances `[6, 2, 2]`, the mod returns `.some(1)`. The host looks up
the second ship in its own list. That index means something only for this
call. The mod can keep a copy of the number, but the number gives it no
right to a particular ship in a later call.

The author uses a borrowed slice, a loop and an optional result. The slice
borrows storage in the mod. The author has no allocator to select, handle
to release or lifetime to coordinate with the host.

### What the native trial showed

A temporary version of the example called `tactics.choose` in place of
the search in `World.nearest`. With the game, tactic and host compiled
together as separate packages, all 26 lines over six ticks matched the
original. Additional checks covered an empty list, a tie, no choice, a
valid index, a negative index and an index equal to the list length.

Trying to export the same procedure with the C calling convention drew
`L0619` twice. Neither a slice nor `Option(int)` is
[foreign-ABI-safe](design.md#foreign-abi-safe-types). Even a native plugin
using [today's exports](design.md#export) would need an adapter for this
signature. The trial tested the source API. It tells us nothing yet about
isolation or the cost of copying a large list.

## The host API

For each event the host defines what it reveals, what answers it accepts
and what happens on failure. Keep those rules visible beside the Loke
types. For the ship example, try the following.

| Step | Host responsibility |
| --- | --- |
| Prepare | Select eligible ships in a defined order. Bound the list and keep the corresponding handles private. |
| Call | Give the mod a snapshot of the distances and a budget for one decision. |
| Check | Recognize no choice or an index within the list. Check that the selected ship still exists and is eligible. |
| Apply | Set the target once. A ship with no choice drifts. On a trap or invalid reply it also drifts, and the host reports the failure. |

### What crosses the boundary

Start with a handwritten adapter. Agree on a maximum list length. Send
the actual count followed by that many distances, all as little-endian
`u32` values that fit both sides' [`int`](design.md#basic-types). Return
one `u32`, reserving its largest value for no choice. A wrapper in the
mod builds the local `[]game.Target`, calls `choose` and checks any index
against the list length before converting it to `u32`.

The host checks the answer even if it supplied the wrapper. Anyone can
supply a module that skips it. The host also checks buffer ranges against
the module's memory before copying. No Loke pointer, slice header, union
layout or native `int` representation has to survive the trip.

The package's [`api.loki`](compiler-guide.md#interface-files) lets authors
read the API. Its signatures alone cannot tell a generator which ships
are visible, how long an index is valid or what a failed decision means.
Try generating the repetitive conversions once several events show what
they have in common.

### When a mod changes the world

Suppose a mod wants to spend fuel to launch two ships. If both launches
must succeed together, let the mod return both orders. The host checks
the combined cost and launch sites before committing either. A trap
halfway through preparing the orders leaves the world untouched.

If the mod must see where the first ship landed before choosing the
second site, the game can send a second event with the outcome. The
first launch then stands even if the second call fails. Compare the
extra call and the code the author has to write with a direct host
query. A sandbox cannot undo effects a host call has already committed.

## Running mods from strangers

### WebAssembly

Try an existing WebAssembly engine through Loke's
[foreign system](design.md#foreign-system). The author would build a
`.wasm` module and players would install it without a compiler. A Loke
WebAssembly target is still [future work](future-plans.md#more-platforms).
The host can exercise the proposed format with a small module written
outside Loke before that target exists.

Assume the host receives arbitrary WebAssembly. The engine provides
[memory isolation](https://docs.wasmtime.dev/security.html). The host
still has work to do.

- Give each mod private memory. Start with no system imports, shared
  memory or threads. A mod gets no files, network, clock or process
  access through the ship API.
- Cap module size and budget loading and compilation. Set execution,
  stack and memory limits before instantiation so they cover startup
  as well as event handlers.
- Bound work the host does for the mod, including copying, validating
  orders and reporting errors. Wasmtime's
  [execution limits](https://docs.wasmtime.dev/api/wasmtime/struct.Config.html#interaction-with-blocking-host-calls)
  cannot interrupt a blocking host call, and its
  [resource limiter](https://docs.wasmtime.dev/api/wasmtime/trait.ResourceLimiter.html)
  excludes the host's own allocations.
- Make the guest runtime turn a [panic](design.md#panics-and-unwinding)
  into a trap the host can handle. On failure, discard the instance and
  any pending orders. Check that the next mod still runs.

### State and reloading

Start with a fresh instance per call and measure the cost. For a mod
that needs history, try a bounded, versioned state record. The host
supplies the last accepted record and saves its replacement only when
it accepts the decision. A mod that remembers a ship needs a durable
identity the host can check again. An index from an earlier call can
refer to a different ship.

During development, a tool could watch the author's source, rebuild the
module and replace it between events. Keep the last working version if
the build or state migration fails. Measure the delay from saving a file
to seeing the changed tactic in play before deciding whether authors
need an interpreter in the host.

## What this leaves out

### A language profile

Start with ordinary Loke on the chosen target. Add diagnostics in
`lokec` and the language server when authors repeatedly reach for
unavailable operations. A profile can help an author catch mistakes.
A downloaded module can bypass every source check.

A package allowlist alone cannot offer `fmt.to_string` while excluding
`stdout` from the same [`core:fmt` package](../core/fmt/api.loki).
[Compile-time evaluation](design.md#compile-time-procedure-evaluation)
checks the path it executes. A static restriction on runtime behavior
would have to account for every permitted path.

### Other ways to run extensions

- **Trusted native code.** If the host trusts an extension as much as
  its own code, it can build both together and lend live objects under
  ordinary Loke rules. An in-process DLL shares the host's privileges
  and a [panic can end the program](design.md#panics-and-unwinding).
  Compiling a stranger's source on the player's machine leaves that risk.
- **A separate process.** An editor could send a document snapshot to a
  worker and check the returned edits. Untrusted workers also need OS
  restrictions on privileges and resources. Measure a batch of edits
  before ruling out the cost of interprocess communication.
- **A Loke interpreter.** [Self-hosting](future-plans.md#self-hosting)
  would make the front end reusable in Loke. The current evaluator
  rejects user copy and drop hooks and
  [keeps dropped values](comments.md#the-evaluators-memory-limit-counts-what-it-holds).
  A long-lived interpreter still needs a storage policy, runtime
  semantics and limits covering source processing as well as execution.
- **Embedded Lua.** Compare how much work it takes a new author to write
  and reload the same two mods in Lua. The case for LokeScript rests on
  shared packages, static checking and familiar tools being worth the
  extra work for both authors and hosts.

## Suggested order

1. **Test the API in ordinary Loke.** Keep the ship tactic as the small
   case. Add the two-launch mod and compare one batch with two events.
   Record what the author has to learn about ownership and failure.
2. **Test the host independently.** Use an existing engine and modules
   that return invalid answers, loop, exhaust memory or trap during
   startup and during a call. Verify the fallback, the world state and
   the next mod's ability to run.
3. **Measure a complete Loke mod when the target exists.** Compare the
   native trial with the sandbox at realistic ship counts. Include
   instance creation, copying, validation and the edit cycle. Use the
   results to decide whether to reuse instances, batch more work or
   expose a narrowly scoped host query.

The [remaining design questions](open-questions.md#lokescript-and-the-host-api)
include the intended audience, persistent state and lockstep simulation.
