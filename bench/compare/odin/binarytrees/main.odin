package main

import "core:fmt"

MAX_DEPTH :: 18
MIN_DEPTH :: 4

Node :: struct { left, right: ^Node }

build :: proc(depth: int) -> ^Node {
	n := new(Node)
	if depth > 0 {
		n.left = build(depth - 1)
		n.right = build(depth - 1)
	}
	return n
}

check :: proc(n: ^Node) -> int {
	total := 1
	if n.left != nil { total += check(n.left) }
	if n.right != nil { total += check(n.right) }
	return total
}

destroy :: proc(n: ^Node) {
	if n.left != nil { destroy(n.left) }
	if n.right != nil { destroy(n.right) }
	free(n)
}

main :: proc() {
	stretch := MAX_DEPTH + 1
	{
		t := build(stretch)
		fmt.printf("stretch tree of depth %d check: %d\n", stretch, check(t))
		destroy(t)
	}
	long_lived := build(MAX_DEPTH)
	for depth := MIN_DEPTH; depth <= MAX_DEPTH; depth += 2 {
		iterations := 1 << uint(MAX_DEPTH - depth + MIN_DEPTH)
		total := 0
		for _ in 0 ..< iterations {
			t := build(depth)
			total += check(t)
			destroy(t)
		}
		fmt.printf("%d trees of depth %d check: %d\n", iterations, depth, total)
	}
	fmt.printf("long lived tree of depth %d check: %d\n", MAX_DEPTH, check(long_lived))
	destroy(long_lived)
}
