package main

import "fmt"

const (
	MAX_DEPTH = 18
	MIN_DEPTH = 4
)

type Node struct{ left, right *Node }

func build(depth int) *Node {
	if depth == 0 {
		return &Node{}
	}
	return &Node{build(depth - 1), build(depth - 1)}
}

func check(n *Node) int {
	total := 1
	if n.left != nil {
		total += check(n.left)
	}
	if n.right != nil {
		total += check(n.right)
	}
	return total
}

func main() {
	stretch := MAX_DEPTH + 1
	fmt.Printf("stretch tree of depth %d check: %d\n", stretch, check(build(stretch)))
	longLived := build(MAX_DEPTH)
	for depth := MIN_DEPTH; depth <= MAX_DEPTH; depth += 2 {
		iterations := 1 << (MAX_DEPTH - depth + MIN_DEPTH)
		total := 0
		for i := 0; i < iterations; i++ {
			total += check(build(depth))
		}
		fmt.Printf("%d trees of depth %d check: %d\n", iterations, depth, total)
	}
	fmt.Printf("long lived tree of depth %d check: %d\n", MAX_DEPTH, check(longLived))
}
