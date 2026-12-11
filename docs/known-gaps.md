# Known gaps

Divergences between the specification documents and the shipped implementation,
with a minimal reproduction for each. A gap leaves this file when the
implementation matches the specified behavior — not when the spec is reworded
to match a bug, unless the rewording is the intended fix.

## Gaps

### A carrier a call copies out through a pointer is not a reborrow of the stored one

[Weakening and reborrows](design.md#weakening-and-reborrows) makes any carrier
derived from an existing mutable carrier a reborrow of it, a copy among them.
A copy written in the caller is one: `h := c.n;` suspends `c.n`, and through
it the carrier `c.n` was copied from. A procedure that makes the same copy
through a pointer parameter and returns it leaves both free (found
2026-12-11):

```loke
package main;

Node :: struct { value: int }
Holder :: struct { n: ^mut Node }

held :: proc(h: ^Holder) -> ^mut Node { return h^.n; }

two_views :: proc(r: ^mut Node) {
	c := Holder{r};
	h := held(&c);
	r^.value = 1; // accepted; L0641 after `h := c.n;`
	h^.value = 2;
}

main :: proc() {}
```

`c.n^.value = 1;` in place of the write through `r` is accepted too, and so is
the same through `^mut Holder` and two loads down. Storage borrowed afresh is
still protected: with `c := Holder{&mut node}`, a use of `node` beside `h` is
`L0511`, since the result holds the loan. What is missing is the link from the
stored carrier to the result. The load a result contract stands for
(`prov_load_deep`, from `Result_Dependencies.param_loads`) reads into a
temporary of no carrier type, so `prov_reborrow_loaded` links nothing to it.

Linking it as a written load is linked was tried, and rejects programs that
must stay accepted: `copy_handed_on` and `cursor` in
[call_given_carrier_and_copy.loke](../tests/run/call_given_carrier_and_copy.loke),
where what `next_of(node)` returns goes into a holder that is handed to a call
reaching the node's `next` again. The result may be the argument itself or a
copy out of it, both in one slot, so a load through that holder is not below
the copy (`loads_below` in `borrow_report.odin`). The written form of the same
step, a `switch` over `node^.next` whose `next` goes into the holder, is
`L0641` today. A fix needs a loaded result to count as below what it was
loaded through.
