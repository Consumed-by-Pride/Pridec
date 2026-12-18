/* Pride effect-fiber runtime — the four symbols pfront/pear_ir/air_low.c3
 * declares for handlers whose arms resume in non-tail position:
 *
 *   __pride_fiber_spawn(fn : ptr, env : ptr) -> ptr
 *   __pride_fiber_resume(fib : ptr, value : ptr) -> ptr
 *   __pride_fiber_yield(value : ptr) -> ptr
 *   __pride_fiber_release(fib : ptr) -> unit
 *
 * Contract (read off air_low.c3 `handle_fib`, `lower_drive`, `lower_thunk`,
 * `lower_yielder`; documented in docs/specs/RUNTIME_ABI.md):
 *
 *   - spawn(fn, env) creates a suspended fiber whose entry function is
 *     `fn(env) -> ptr`. Nothing runs at spawn.
 *   - The FIRST resume(fib, v) starts the entry function with `v` as its
 *     argument (the emitter passes the environment both ways, so `env` and
 *     `v` are the same pointer there; `env` is the fallback when `v` is
 *     NULL). resume then returns whatever the fiber yields, or the entry's
 *     return value once it finishes.
 *   - yield(v) suspends the running fiber and gives `v` to the resume that
 *     is driving it; when the fiber is resumed again, yield returns that
 *     resume's argument.
 *   - After the entry function returns, resume returns its result; further
 *     resumes return the same result (the runtime keeps NO resume count —
 *     the one-shot trap is emitted in AIR by `resume_do`, not here).
 *   - release(fib) returns the fiber's stack and control block to the
 *     free lists. The emitter calls it when a handle completes or an arm
 *     aborts without resuming; ef05 runs 1000 handles in a loop, so reuse
 *     matters.
 *
 * Each fiber stack is PR_FIBER_STACK_BYTES (128 KiB, the size ef05's header
 * arithmetic and docs/design/HOSE_AND_EFFECTS.md name) of RW memory followed
 * by one PROT_NONE guard page at the low end, so a stack overflow faults on
 * the guard rather than in a neighbour's stack.
 */
#ifndef PRIDE_FIBER_H
#define PRIDE_FIBER_H

#include <stddef.h>

#define PR_FIBER_STACK_BYTES ((size_t)128 << 10)

typedef struct pr_fiber pr_fiber;

/* Suspended fiber running `entry(env) -> void *`. NULL on allocation failure. */
pr_fiber *pr_fiber_spawn(void *(*entry)(void *), void *env);

/* Run `f` until it yields or finishes. Returns the yielded value, or the
 * entry's return value once `f` is done. NULL for a NULL fiber. */
void *pr_fiber_resume(pr_fiber *f, void *value);

/* Yield from the calling fiber. Returns the next resume's argument, or
 * `value` unchanged when called outside a fiber (a no-op, not a crash). */
void *pr_fiber_yield(void *value);

/* Free `f`'s stack and control block. NULL is a no-op. After release the
 * pointer is invalid; releasing twice is caller error. */
void pr_fiber_release(pr_fiber *f);

/* The fiber the calling thread is running, or NULL outside any fiber. */
pr_fiber *pr_fiber_current(void);

/* Accounting for tests: stacks handed out / stacks currently held by live
 * fiber objects. A spawn-release loop reuses stacks, so live_stacks stays
 * bounded by the concurrency and total_allocs stops growing once the free
 * list is warm. */
size_t pr_fiber_live_stacks(void);
size_t pr_fiber_total_stack_allocs(void);

#endif /* PRIDE_FIBER_H */
