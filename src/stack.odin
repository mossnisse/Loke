package lokec

// Every phase walks the tree recursively and the evaluator recurses on the host
// stack, so this reservation bounds how deeply a program may nest (`MAX_NEST`)
// and how deeply compile-time evaluation may recurse (`eval_step`). Reserved,
// not committed: pages nobody touches cost nothing. Threads created without a
// size, the test runner's included, get the same. Each host reserves it in a
// file of its own, as far as it can, so both measure what is left
// (`stack_remaining`) rather than assume all of it.
COMPILER_STACK :: 64 * 1024 * 1024
