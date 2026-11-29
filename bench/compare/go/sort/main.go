package main

import (
	"fmt"
	"slices"
)

const N = 10_000_000

func main() {
	data := make([]uint64, N)
	x := uint64(88172645463325252)
	for i := range data {
		x ^= x << 13
		x ^= x >> 7
		x ^= x << 17
		data[i] = x
	}
	slices.Sort(data)
	acc := uint64(0)
	for _, d := range data {
		acc = acc*31 + d
	}
	fmt.Println(slices.IsSorted(data), acc)
}
