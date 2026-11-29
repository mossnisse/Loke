package main

import "fmt"

const N = 4_000_000

func mix(i uint64) uint64 {
	z := i * 0x9E3779B97F4A7C15
	z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ^ (z >> 27)) * 0x94D049BB133111EB
	return z ^ (z >> 31)
}

func main() {
	m := map[uint64]uint64{}
	for i := uint64(0); i < N; i++ {
		m[mix(i)] = i
	}
	hits := 0
	sum := uint64(0)
	for i := uint64(0); i < 2*N; i++ {
		if v, ok := m[mix(i)]; ok {
			hits++
			sum += v
		}
	}
	fmt.Println(len(m), hits, sum)
}
