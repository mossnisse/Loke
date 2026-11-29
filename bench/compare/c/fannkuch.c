#include <stdio.h>

#define N 11

int main(void) {
    long long perm[N], perm1[N], count[N];
    for (int i = 0; i < N; i++) perm1[i] = i;
    long long max_flips = 0, checksum = 0, perm_count = 0;
    int r = N;
    for (;;) {
        for (; r != 1; r--) count[r - 1] = r;
        for (int i = 0; i < N; i++) perm[i] = perm1[i];
        long long flips = 0;
        long long k = perm[0];
        while (k != 0) {
            long long i = 0, j = k;
            while (i < j) {
                long long t = perm[i];
                perm[i] = perm[j];
                perm[j] = t;
                i++;
                j--;
            }
            flips++;
            k = perm[0];
        }
        if (flips > max_flips) max_flips = flips;
        if (perm_count % 2 == 0) checksum += flips; else checksum -= flips;
        for (;;) {
            if (r == N) {
                printf("%lld\nPfannkuchen( %d ) = %lld\n", checksum, N, max_flips);
                return 0;
            }
            long long p0 = perm1[0];
            for (int i = 0; i < r; i++) perm1[i] = perm1[i + 1];
            perm1[r] = p0;
            count[r]--;
            if (count[r] > 0) break;
            r++;
        }
        perm_count++;
    }
}
