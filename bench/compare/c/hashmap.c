#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

/* C has no standard hash map, so this is a typical hand-written one: open
   addressing with linear probing, power-of-two capacity, growth at 50% load. */

#define N 4000000

static uint64_t mix(uint64_t i) {
    uint64_t z = i * 0x9E3779B97F4A7C15ULL;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    return z ^ (z >> 31);
}

typedef struct { uint64_t key, value; uint8_t used; } Slot;
typedef struct { Slot *slots; size_t cap, len; } Map;

static uint64_t hash(uint64_t k) { return k * 0x9E3779B97F4A7C15ULL; }

static void put(Map *m, uint64_t key, uint64_t value);

static void grow(Map *m) {
    Slot *old = m->slots;
    size_t old_cap = m->cap;
    m->cap = old_cap ? old_cap * 2 : 16;
    m->slots = calloc(m->cap, sizeof(Slot));
    m->len = 0;
    for (size_t i = 0; i < old_cap; i++)
        if (old[i].used) put(m, old[i].key, old[i].value);
    free(old);
}

static void put(Map *m, uint64_t key, uint64_t value) {
    if ((m->len + 1) * 2 > m->cap) grow(m);
    size_t mask = m->cap - 1, i = hash(key) & mask;
    while (m->slots[i].used) {
        if (m->slots[i].key == key) { m->slots[i].value = value; return; }
        i = (i + 1) & mask;
    }
    m->slots[i].used = 1;
    m->slots[i].key = key;
    m->slots[i].value = value;
    m->len++;
}

static int get(const Map *m, uint64_t key, uint64_t *value) {
    size_t mask = m->cap - 1, i = hash(key) & mask;
    while (m->slots[i].used) {
        if (m->slots[i].key == key) { *value = m->slots[i].value; return 1; }
        i = (i + 1) & mask;
    }
    return 0;
}

int main(void) {
    Map m = {0};
    for (uint64_t i = 0; i < N; i++) put(&m, mix(i), i);
    long long hits = 0;
    uint64_t sum = 0;
    for (uint64_t i = 0; i < 2 * N; i++) {
        uint64_t v;
        if (get(&m, mix(i), &v)) { hits++; sum += v; }
    }
    printf("%zu %lld %llu\n", m.len, hits, (unsigned long long)sum);
    free(m.slots);
    return 0;
}
