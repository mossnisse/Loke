package main

import "core:fmt"

N :: 11

main :: proc() {
	perm, perm1, count: [N]int
	for i in 0 ..< N { perm1[i] = i }
	max_flips, checksum, perm_count := 0, 0, 0
	r := N
	for {
		for ; r != 1; r -= 1 { count[r - 1] = r }
		perm = perm1
		flips := 0
		k := perm[0]
		for k != 0 {
			i, j := 0, k
			for i < j {
				perm[i], perm[j] = perm[j], perm[i]
				i += 1
				j -= 1
			}
			flips += 1
			k = perm[0]
		}
		if flips > max_flips { max_flips = flips }
		if perm_count % 2 == 0 { checksum += flips } else { checksum -= flips }
		for {
			if r == N {
				fmt.printf("%d\nPfannkuchen( %d ) = %d\n", checksum, N, max_flips)
				return
			}
			p0 := perm1[0]
			for i in 0 ..< r { perm1[i] = perm1[i + 1] }
			perm1[r] = p0
			count[r] -= 1
			if count[r] > 0 { break }
			r += 1
		}
		perm_count += 1
	}
}
