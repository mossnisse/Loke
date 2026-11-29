#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define N 10000000

static int cmp(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

int main(void) {
    uint64_t *data = malloc(N * sizeof(uint64_t));
    uint64_t x = 88172645463325252ULL;
    for (int i = 0; i < N; i++) {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        data[i] = x;
    }
    qsort(data, N, sizeof(uint64_t), cmp);
    uint64_t acc = 0;
    int sorted = 1;
    for (int i = 0; i < N; i++) {
        acc = acc * 31 + data[i];
        if (i > 0 && data[i - 1] > data[i]) sorted = 0;
    }
    printf("%s %llu\n", sorted ? "true" : "false", (unsigned long long)acc);
    free(data);
    return 0;
}
