# Review of `core/slice`

The proposals below were applied to a scratch copy of `core/` and run against
`lokec core/slice -test` and `tests/run/lib_slice*.loke`,
`lib_heap_algorithms.loke`, and `lib_priority_queue.loke` through
`-collection core=<copy>`; all passed.

## Findings

### P2. `sort_test.loke` checks the introsort against itself — fixed

[`sorts_like_sort`](../../core/slice/sort_test.loke#L12) sorts a copy with
`sort` and compares. The header calls that "the runtime's `sort`", but the
runtime has had no sort since `sort` became
[`sort_by(values, Ascending(T){})`](../../core/slice/slice.loke#L119):
`runtime/container.c` contains no sorting code. So the `depth = -1` case calls
the same procedure with the same arguments on both sides and cannot fail, and
the `depth = 0` and `1` cases show only that the heapsort fallback agrees with
the partitioning path, not that either is right.

Give the test an oracle that shares no code with `sort_range`: sort the copy
with `insertion_sort_range(expected[mut :count], 0, count, Ascending(int){})`,
which is quadratic but at most 300 elements, or check `is_sorted` and the
per-key counts as
[`forced_selection_holds`](../../core/slice/select_test.loke#L41) does.

Two more comments still describe the removed runtime sort and should name what
the constant and the partition are for instead:
[select.loke:105](../../core/slice/select.loke#L105) ("as `LOKE_RT_SORT_SMALL`
in runtime/container.c finishes `sort`") and
[select.loke:247](../../core/slice/select.loke#L247) ("as `sort_partition` in
runtime/container.c does").

### P2. `min` and `max` put a warning in the caller's build when the element type has a copy hook — fixed

[`min`](../../core/slice/slice.loke#L231) and
[`max`](../../core/slice/slice.loke#L236) return `values[...]` into an
`Option(T)`. For a `T` with a hand-written `hook(copy)`, as `Ranked` in
`tests/run/lib_slice.loke`, every program that calls them gets

```text
warning[L0507]: this variant construction clones part of `values`, which may allocate
   --> C:/code/loke/core/slice/slice.loke:231:9
  = note: write `.clone()` on it if the copy is intended
```

twice, pointing at lines the caller cannot change. The one copy is the
documented result, so write it as the note says:
`return values[least_index(values, Ascending(T){})].clone();` and the same in
`max`. The warnings go away, `lib_slice.loke` prints the same copy counts, and
plain element types are unaffected. `random.choose` has the same line; see
[core-random.md](core-random.md). The integration suite compares only standard
output, which is why this was not noticed.

### P3. `Ordering` does two unrelated jobs, and one of them can go — fixed

[`Ordering`](../../core/slice/slice.loke#L95) reverses a comparator when its
`reversed` field is true. It is also built with `false` in
[`partition_three_way`](../../core/slice/select.loke#L171), where it reverses
nothing: it is there because a capture literal cannot call a generic `less`
directly. (That is true: capturing `&less` and calling it fails with `L0320`
for a comparator from another package.) So every comparison through an
`Ordering` tests a flag that each construction site knows statically.

`partition_three_way` needs no capture literal. One pass with the pivot block's
start as the pivot does the same job in the bounded procedure itself, where
`less` is callable:

```loke
first := low;
last := high;
at := low + 1;
for (at < last) {
	if (less(values[at], values[first])) {
		values.swap(first, at);
		first += 1;
		at += 1;
	} else if (less(values[first], values[at])) {
		last -= 1;
		values.swap(at, last);
	} else {
		at += 1;
	}
}
return {first = first, last = last};
```

`values[first:at]` is always the non-empty block of elements equivalent to the
pivot, so the range still shrinks every round whatever the comparator answers.
This is six lines longer than the two `partition` calls, and it makes up to one
swap per element where they make at most one per two; it runs only in the
median-of-medians fallback. In exchange the two closures, the `split_at_mut`,
and the `low + 1 + ties` arithmetic go, and `Ordering` is left with only its
`true` uses, [`heap_sort`](../../core/slice/slice.loke#L86) and
[`select_nth_by`](../../core/slice/select.loke#L90). It then becomes

```loke
@(private)
Reversed :: struct($T, $C: type) { less: ^C }

impl Reversed($T, $C) {
	call :: proc(self, left, right: T) -> bool where Callable(C, proc(left, right: T) -> bool) {
		return self.less^(right, left);
	}
}
```

with no field to test. The comment at
[priority_queue.loke:29](../../core/container/priority_queue.loke#L29) names
`Ordering` and needs the new name.

### P3. Eight public procedures have no doc comment — fixed

[`is_reverse_sorted`](../../core/slice/slice.loke#L145),
[`fill`](../../core/slice/slice.loke#L190),
[`index_of`](../../core/slice/slice.loke#L196),
[`last_index_of`](../../core/slice/slice.loke#L203),
[`contains`](../../core/slice/slice.loke#L210),
[`equal`](../../core/slice/slice.loke#L214),
[`max`](../../core/slice/slice.loke#L234), and
[`try_clone`](../../core/slice/slice.loke#L268) appear in `api.loki` as bare
signatures, while their neighbors each carry a paragraph. `AGENTS.md` sends a
user of the package to `api.loki`, not to the spec's table. One line each is
enough, taken from
[Slice queries and copies](../standard-library.md#slice-queries-and-copies):
that `fill` assigns a copy to every element, that `equal` compares lengths
first, that `max` keeps the earliest of equal elements as `min` does.

## Structure and cost

- **The swap-only design costs nothing measurable.** `slice.sort` on 1,000,000
  `int`s at `-opt=speed`, best of three: 65 ms for random values, 33 ms for 16
  distinct keys, 15 ms ascending, 38 ms descending. Insertion by adjacent swaps
  and a pivot compared where it lies need no hole-moving variant for copyable
  types.
- The Hoare scans in `partition_at_low` carry range bounds a strict weak
  ordering would not need. They are what keeps a broken comparator inside the
  slice, as the spec promises, and should stay.
- `low_in`, `high_in`, `depth_in`, and `bad_in` copied to locals are the
  documented idiom ([Local copies of parameters](../design.md#local-copies-of-parameters)),
  not noise.
- `heap.loke` and `core/container/priority_queue.loke` do not overlap: the
  queue calls `make_heap`, `push_heap`, `pop_heap`, and `sift_heap_top` and
  adds only storage. One loop is written twice across the two packages:
  `Priority_Queue.into_sorted` drains with `pop_heap` and reverses, and the
  private `heap_sort` drains under the reversed order. A public
  `sort_heap(values, less)` in `heap.loke` would serve both; that is for the
  container review to weigh.
- `pop_heap` and `sift_down` each pick the preferred child with the same two
  lines. A shared helper would save two lines and add a call; not recommended.
- `is_sorted` and `is_reverse_sorted` are one loop under `Ascending` and
  `Descending`. `sort_by` and `is_heap` take a comparator, but there is no
  `is_sorted_by`; adding it would make both existing procedures one line and
  let a `sort_by` caller check its own order. An API addition, noted rather
  than proposed.
- `Ascending` and `Descending` are declared in `heap.loke` although `sort`,
  `min`, `max`, and `select_nth` use them as much as the heaps do.
  `slice.loke`, beside `sort`, would be the less surprising home.
- `select_in`'s `bad_in` parameter is zero from every caller in the package and
  exists for `select_test.loke`. Forcing the fallback any other way would need
  adversarial inputs, so the parameter earns its place.
