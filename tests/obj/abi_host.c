/* The host for `tests/obj/abi_lib.loke` (design.md "Foreign-ABI-safe
 * types"): Clang's own lowering of each record, against the compiler's. It
 * calls each Loke export and checks the fields that come back, then has Loke
 * call the C procedures below and check theirs. The exit code names the first
 * check that failed; 100 and up are Loke's (`abi_run_imports`). */
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>

void loke_rt_v1_thread_attach(void);
void loke_rt_v1_thread_detach(void);

struct Ints3 { int32_t a, b, c; };
struct Pair { double d; int64_t n; };
struct Floats3 { float x, y, z; };
struct Mixed { float f; int32_t i; };
struct Doubles { double a, b; };
struct Big { int64_t a, b, c; };
struct Bytes3 { uint8_t a, b, c; };
#pragma pack(push, 1)
struct Packed { uint8_t tag; uint32_t n; };
#pragma pack(pop)
struct Lone { _Alignas(8) float x; };
struct Spaced { struct Lone a, b; };

typedef struct Pair (*pair_step)(struct Pair p, struct Floats3 f);

struct Ints3 abi_ints3(struct Ints3 v);
struct Pair abi_pair(struct Pair v);
struct Floats3 abi_floats3(struct Floats3 v);
struct Mixed abi_mixed(struct Mixed v);
struct Doubles abi_doubles(struct Doubles v);
struct Big abi_big(struct Big v);
struct Bytes3 abi_bytes3(struct Bytes3 v);
struct Packed abi_packed(struct Packed v);
struct Spaced abi_spaced(struct Spaced v);
int32_t abi_narrow(int8_t a, uint16_t b, bool c);
double abi_pair_late(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, struct Pair p);
int64_t abi_split(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, struct Ints3 v, int64_t f);
double abi_sse_late(double a, double b, double c, double d, double e, double f, double g, struct Doubles v, double h);
struct Pair abi_call_step(pair_step step, struct Pair p, struct Floats3 f);
pair_step abi_step_pointer(void);
int32_t abi_run_imports(void);

/* ------------------------------------------------- called from Loke -- */

struct Ints3 c_ints3(struct Ints3 v) { return (struct Ints3){v.a * 11, v.b * 11, v.c * 11}; }
struct Pair c_pair(struct Pair v) { return (struct Pair){v.d * 2, v.n + 1}; }
struct Floats3 c_floats3(struct Floats3 v) { return (struct Floats3){v.x + 1, v.y + 1, v.z + 1}; }
struct Mixed c_mixed(struct Mixed v) { return (struct Mixed){v.f * 2, v.i + 1}; }
struct Doubles c_doubles(struct Doubles v) { return (struct Doubles){v.a + v.b, v.a - v.b}; }
struct Big c_big(struct Big v) { return (struct Big){v.a + v.b + v.c, v.b, v.a - v.b}; }
struct Bytes3 c_bytes3(struct Bytes3 v) { return (struct Bytes3){v.a * 2, v.b * 2, v.c * 2}; }
struct Packed c_packed(struct Packed v) { return (struct Packed){v.tag + 1, v.n + 1}; }
struct Spaced c_spaced(struct Spaced v) { return (struct Spaced){{v.a.x + v.b.x}, {v.b.x - v.a.x}}; }

/* `a` and `b` must arrive widened as their types say: -3 and 60000. */
int16_t c_narrow(int8_t a, uint16_t b, bool c) {
	int32_t sum = (int32_t)a + (int32_t)b;
	if (!c) {
		return (int16_t)(a - (int8_t)b);
	}
	return sum == 59997 ? -2 : 0;
}

double c_pair_first(struct Pair p, int64_t a) { return p.d + (double)p.n + (double)a; }

double c_pair_late(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, struct Pair p) {
	return (double)(a + b + c + d + e + f + p.n) + p.d;
}

int64_t c_split(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, struct Ints3 v, int64_t f) {
	return a + b * 10 + c * 100 + d * 1000 + e * 10000 + (int64_t)(v.a + v.b + v.c) * 100000 + f * 10000000;
}

double c_sse_late(double a, double b, double c, double d, double e, double f, double g, struct Doubles v, double h) {
	return a + b + c + d + e + f + g + v.a * 100 + v.b * 1000 + h * 10000;
}

/* An `int`, a `double`, a promoted `float`, a promoted `int8_t`, and a record. */
double c_sum(int32_t count, ...) {
	va_list args;
	va_start(args, count);
	double sum = (double)va_arg(args, int);
	sum += va_arg(args, double);
	sum += va_arg(args, double);
	sum += (double)va_arg(args, int);
	struct Pair p = va_arg(args, struct Pair);
	va_end(args);
	return count == 6 ? sum + p.d + (double)p.n : -1;
}

struct Pair c_pair_step(struct Pair p, struct Floats3 f) {
	return (struct Pair){p.d + f.x + f.y + f.z, p.n * 2};
}

/* --------------------------------------------------------- the checks -- */

static int check(void) {
	struct Ints3 i = abi_ints3((struct Ints3){10, 20, 30});
	if (i.a != 11 || i.b != 22 || i.c != 33) return 1;
	struct Pair p = abi_pair((struct Pair){1.5, 10});
	if (p.d != 3.0 || p.n != 9) return 2;
	struct Floats3 f = abi_floats3((struct Floats3){1, 2, 3});
	if (f.x != 3 || f.y != 1 || f.z != 2.5f) return 3;
	struct Mixed m = abi_mixed((struct Mixed){0.5f, 21});
	if (m.f != 1.5f || m.i != 42) return 4;
	struct Doubles d = abi_doubles((struct Doubles){1, 2});
	if (d.a != 2 || d.b != 1) return 5;
	struct Big b = abi_big((struct Big){1, 2, 3});
	if (b.a != 3 || b.b != 2 || b.c != 1) return 6;
	struct Bytes3 y = abi_bytes3((struct Bytes3){1, 2, 3});
	if (y.a != 3 || y.b != 1 || y.c != 2) return 7;
	struct Packed k = abi_packed((struct Packed){7, 0x10203040});
	if (k.tag != 8 || k.n != 0x10203041) return 8;
	if (abi_narrow(-3, 60000, true) != 59994) return 9;
	if (abi_narrow(-3, 6, false) != 0) return 10;
	if (abi_pair_late(1, 2, 3, 4, 5, 6, (struct Pair){0.25, 100}) != 121.25) return 11;
	if (abi_split(1, 2, 3, 4, 5, (struct Ints3){1, 2, 3}, 7) != 70654321) return 12;
	if (abi_sse_late(1, 2, 3, 4, 5, 6, 7, (struct Doubles){0.5, 0.25}, 0.125) != 1578) return 13;
	struct Pair s = abi_call_step(c_pair_step, (struct Pair){1, 2}, (struct Floats3){0.5f, 0.25f, 0.125f});
	if (s.d != 1.875 || s.n != 4) return 14;
	struct Pair t = abi_step_pointer()((struct Pair){1, 2}, (struct Floats3){0.5f, 0.25f, 0.125f});
	if (t.d != 1.875 || t.n != 6) return 15;
	struct Spaced w = abi_spaced((struct Spaced){{1}, {2}});
	if (w.a.x != 3 || w.b.x != 2) return 16;
	int32_t imports = abi_run_imports();
	return imports == 0 ? 0 : 100 + imports;
}

int main(void) {
	loke_rt_v1_thread_attach();
	int status = check();
	loke_rt_v1_thread_detach();
	return status;
}
