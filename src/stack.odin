package lokec

// Every phase walks the tree recursively and the evaluator recurses on the host
// stack, so this reservation bounds how deeply a program may nest (`MAX_NEST`)
// and how deeply compile-time evaluation may recurse (`eval_step`). Reserved,
// not committed: pages nobody touches cost nothing. Threads created without a
// size, the test runner's included, get the same. Each host reserves it, and
// measures what is left of it in `stack_remaining`, in a file of its own.
COMPILER_STACK :: 64 * 1024 * 1024
