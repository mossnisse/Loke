#include <stdio.h>
#include <stdlib.h>

#define MAX_DEPTH 18
#define MIN_DEPTH 4

typedef struct Node { struct Node *left, *right; } Node;

static Node *build(int depth) {
    Node *n = malloc(sizeof(Node));
    if (depth == 0) {
        n->left = n->right = NULL;
    } else {
        n->left = build(depth - 1);
        n->right = build(depth - 1);
    }
    return n;
}

static long long check(const Node *n) {
    long long total = 1;
    if (n->left) total += check(n->left);
    if (n->right) total += check(n->right);
    return total;
}

static void destroy(Node *n) {
    if (n->left) destroy(n->left);
    if (n->right) destroy(n->right);
    free(n);
}

int main(void) {
    int stretch = MAX_DEPTH + 1;
    Node *t = build(stretch);
    printf("stretch tree of depth %d check: %lld\n", stretch, check(t));
    destroy(t);
    Node *long_lived = build(MAX_DEPTH);
    for (int depth = MIN_DEPTH; depth <= MAX_DEPTH; depth += 2) {
        long long iterations = 1LL << (MAX_DEPTH - depth + MIN_DEPTH), total = 0;
        for (long long i = 0; i < iterations; i++) {
            Node *t = build(depth);
            total += check(t);
            destroy(t);
        }
        printf("%lld trees of depth %d check: %lld\n", iterations, depth, total);
    }
    printf("long lived tree of depth %d check: %lld\n", MAX_DEPTH, check(long_lived));
    destroy(long_lived);
    return 0;
}
