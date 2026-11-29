package main

import "core:fmt"
import "core:math"

N :: 3000

eval_a :: proc(i, j: int) -> f64 {
	return 1.0 / f64((i + j) * (i + j + 1) / 2 + i + 1)
}

mul_av :: proc(v: []f64, out: []f64) {
	for i in 0 ..< len(v) {
		s := 0.0
		for j in 0 ..< len(v) { s += eval_a(i, j) * v[j] }
		out[i] = s
	}
}

mul_atv :: proc(v: []f64, out: []f64) {
	for i in 0 ..< len(v) {
		s := 0.0
		for j in 0 ..< len(v) { s += eval_a(j, i) * v[j] }
		out[i] = s
	}
}

mul_atav :: proc(v, out, tmp: []f64) {
	mul_av(v, tmp)
	mul_atv(tmp, out)
}

main :: proc() {
	u := make([]f64, N)
	v := make([]f64, N)
	tmp := make([]f64, N)
	defer { delete(u); delete(v); delete(tmp) }
	for i in 0 ..< N { u[i] = 1 }
	for _ in 0 ..< 10 {
		mul_atav(u, v, tmp)
		mul_atav(v, u, tmp)
	}
	vbv, vv := 0.0, 0.0
	for i in 0 ..< N {
		vbv += u[i] * v[i]
		vv += v[i] * v[i]
	}
	fmt.printf("%.9f\n", math.sqrt(vbv / vv))
}
