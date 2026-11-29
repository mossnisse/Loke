#include <math.h>
#include <stdio.h>
#include <stdlib.h>

#define N 3000

static double eval_a(long long i, long long j) { return 1.0 / (double)((i + j) * (i + j + 1) / 2 + i + 1); }

static void mul_av(const double *v, double *out, long long n) {
    for (long long i = 0; i < n; i++) {
        double s = 0;
        for (long long j = 0; j < n; j++) s += eval_a(i, j) * v[j];
        out[i] = s;
    }
}

static void mul_atv(const double *v, double *out, long long n) {
    for (long long i = 0; i < n; i++) {
        double s = 0;
        for (long long j = 0; j < n; j++) s += eval_a(j, i) * v[j];
        out[i] = s;
    }
}

static void mul_atav(const double *v, double *out, double *tmp, long long n) {
    mul_av(v, tmp, n);
    mul_atv(tmp, out, n);
}

int main(void) {
    double *u = malloc(N * sizeof(double)), *v = calloc(N, sizeof(double)), *tmp = calloc(N, sizeof(double));
    for (int i = 0; i < N; i++) u[i] = 1.0;
    for (int k = 0; k < 10; k++) {
        mul_atav(u, v, tmp, N);
        mul_atav(v, u, tmp, N);
    }
    double vbv = 0, vv = 0;
    for (int i = 0; i < N; i++) {
        vbv += u[i] * v[i];
        vv += v[i] * v[i];
    }
    printf("%.9f\n", sqrt(vbv / vv));
    free(u);
    free(v);
    free(tmp);
    return 0;
}
