package main

import "core:fmt"
import "core:slice"

N :: 10_000_000

main :: proc() {
	data := make([]u64, N)
	defer delete(data)
	x := u64(88172645463325252)
	for i in 0 ..< N {
		x ~= x << 13
		x ~= x >> 7
		x ~= x << 17
		data[i] = x
	}
	slice.sort(data)
	acc := u64(0)
	for d in data { acc = acc * 31 + d }
	fmt.println(slice.is_sorted(data), acc)
}
