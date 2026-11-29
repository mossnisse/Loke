package main

import "core:fmt"

N :: 4_000_000

mix :: proc(i: u64) -> u64 {
	z := i * 0x9E3779B97F4A7C15
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}

main :: proc() {
	m := make(map[u64]u64)
	defer delete(m)
	for i in 0 ..< u64(N) { m[mix(i)] = i }
	hits := 0
	sum := u64(0)
	for i in 0 ..< u64(2 * N) {
		if v, ok := m[mix(i)]; ok {
			hits += 1
			sum += v
		}
	}
	fmt.println(len(m), hits, sum)
}
