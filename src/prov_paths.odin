// Projection paths: the steps from a root's storage down to a place in it, and how
// two paths compare. They need no solver state, so the walk, the carrier shapes and
// the solver in `borrow.odin` share them.
package lokec

import "core:mem"

Proj_Kind :: enum u8 {
	Field,
	Range, // half-open constant element range; an index `i` is [i, i+1) (`proj_element`)
	Wild,  // anything not statically distinct; overlaps every sibling
}

Proj_Step :: struct {
	precision: Precision_Loss,
	kind:      Proj_Kind,
	// design.md "@(synchronized)": the step selects a synchronized field from
	// outside its package, so reaching the place is exclusive access.
	synchronized: bool,
	// An element of a dynamic array, which an operation may move to another
	// index. Carrier slots see that happen (`rearrange_carriers`); region facts,
	// being flow-insensitive, do not (`prov_region_path`).
	shifts:    bool,
	lo:        i64,
	hi:        i64,
}

path_is_synchronized :: proc(path: []Proj_Step) -> bool {
	for step in path {
		if step.synchronized {
			return true
		}
	}
	return false
}

proj_field :: proc(index: int) -> Proj_Step {
	return Proj_Step{kind = .Field, lo = i64(index)}
}

proj_range :: proc(lo, hi: i64) -> Proj_Step {
	return Proj_Step{kind = .Range, lo = lo, hi = hi}
}

proj_wild :: proc() -> Proj_Step {
	return Proj_Step{kind = .Wild}
}

// Element `index` by itself. The last index an `i64` holds has no end to write, so
// it is not told apart from its siblings: a range it wrapped around in would
// overlap nothing, itself included.
proj_element :: proc(index: i64) -> Proj_Step {
	if index == max(i64) {
		return proj_wild()
	}
	return proj_range(index, index + 1)
}

// Element `index` of a dynamic array, one by itself up to the budget.
proj_dynamic_element :: proc(index: i64) -> Proj_Step {
	step := proj_element(index)
	step.shifts = true
	return step
}

// A new path, one step below `path`.
path_extend :: proc(path: []Proj_Step, step: Proj_Step, allocator: mem.Allocator) -> []Proj_Step {
	out := make([]Proj_Step, len(path) + 1, allocator)
	copy(out, path)
	out[len(path)] = step
	return out
}

// `path` below `prefix`, which is one of the two when the other is empty.
path_concat :: proc(prefix, path: []Proj_Step, allocator: mem.Allocator) -> []Proj_Step {
	if len(prefix) == 0 {
		return path
	}
	if len(path) == 0 {
		return prefix
	}
	out := make([]Proj_Step, len(prefix) + len(path), allocator)
	copy(out, prefix)
	copy(out[len(prefix):], path)
	return out
}

// Whether two steps name one place, whatever else each records of how it was
// reached.
same_step :: proc(a, b: Proj_Step) -> bool {
	return a.kind == b.kind && a.lo == b.lo && a.hi == b.hi
}

// Two paths into one root overlap unless some step proves them disjoint, so a
// prefix overlaps everything below it.
paths_overlap :: proc(a, b: []Proj_Step) -> bool {
	shared := min(len(a), len(b))
	for index in 0 ..< shared {
		if !steps_overlap(a[index], b[index]) {
			return false
		}
	}
	return true
}

@(private)
steps_overlap :: proc(a, b: Proj_Step) -> bool {
	if a.kind != b.kind {
		return true // nothing was proven distinct
	}
	#partial switch a.kind {
	case .Field:
		return a.lo == b.lo
	case .Range:
		return a.lo < b.hi && b.lo < a.hi
	}
	return true
}

// Whether a step may name more than one place: a wildcard, or a range of several
// elements. A range's start is below its end, so the start has a successor.
@(private = "file")
step_is_indistinct :: proc(step: Proj_Step) -> bool {
	return step.kind == .Wild || step.kind == .Range && step.hi != step.lo + 1
}

@(private)
path_is_indistinct :: proc(path: []Proj_Step) -> bool {
	for step in path {
		if step_is_indistinct(step) {
			return true
		}
	}
	return false
}

// Whether `path` names one place: fields and single constant elements, none
// merged. A single element a budget merged in is distinct and not exact.
@(private)
path_is_exact :: proc(path: []Proj_Step) -> bool {
	for step in path {
		if step_is_indistinct(step) || step.precision != {} {
			return false
		}
	}
	return true
}

// The steps two paths start with alike, as `same_step` compares them: a wildcard
// is the same step as another, whatever each stands for.
@(private)
path_common_prefix :: proc(a, b: []Proj_Step) -> []Proj_Step {
	length := 0
	for length < min(len(a), len(b)) && same_step(a[length], b[length]) {
		length += 1
	}
	return a[:length]
}

// Whether `path` starts with the steps of `prefix`, the same steps and not only
// overlapping ones.
@(private)
path_has_prefix :: proc(path, prefix: []Proj_Step) -> bool {
	return len(path) >= len(prefix) && len(path_common_prefix(path, prefix)) == len(prefix)
}

// `path_has_prefix` of `path` and then `below`, without joining them.
@(private)
joined_has_prefix :: proc(path, below, prefix: []Proj_Step) -> bool {
	if len(prefix) <= len(path) {
		return path_has_prefix(path, prefix)
	}
	return len(path) + len(below) >= len(prefix) && path_has_prefix(prefix, path) && path_has_prefix(below, prefix[len(path):])
}

// Whether one of two paths starts with the steps of the other.
@(private)
paths_nest :: proc(a, b: []Proj_Step) -> bool {
	return len(path_common_prefix(a, b)) == min(len(a), len(b))
}

// Whether the place `path` names may be the one `tail` names inside a value
// stored at some place: whether its last steps may overlap `tail`.
@(private)
prov_path_may_end_in :: proc(path, tail: []Proj_Step) -> bool {
	return len(path) >= len(tail) && paths_overlap(path[len(path) - len(tail):], tail)
}

@(private)
prov_same_path :: proc(a, b: []Proj_Step) -> bool {
	return len(a) == len(b) && path_has_prefix(a, b)
}
