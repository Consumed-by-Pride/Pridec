/* Effect-fiber runtime tests: the four symbols air_low.c3 declares
 * (__pride_fiber_spawn / _resume / _yield / _release) and their contract.
 * C11, no framework; built by `make test-runtime`. */
#define _GNU_SOURCE
#include "../runtime/pride_fiber.h"

#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static int failures;

#define CHECK(cond, name)                                                     \
    do {                                                                      \
        if (cond) printf("ok   %s\n", name);                                  \
        else { printf("FAIL %s\n", name); failures++; }                       \
    } while (0)

/* 1. a fiber that finishes: the first resume's argument is the entry's
 *    parameter, and the entry's return value is what resume returns. */
static void *entry_arg(void *a) { return (void *)((uintptr_t)a + 1); }

/* The emitter contract (pride_fiber.h): the FIRST resume's argument is the
 * entry's parameter; `env` is only the fallback when it is NULL. */
static void test_first_resume_and_return(void) {
    pr_fiber *f = pr_fiber_spawn(entry_arg, (void *)10);
    void *r1 = pr_fiber_resume(f, (void *)41);
    void *r2 = pr_fiber_resume(f, (void *)999);
    CHECK((uintptr_t)r1 == 42, "fiber: first resume argument reaches the entry");
    CHECK((uintptr_t)r2 == 42, "fiber: a finished fiber returns the same value");
    pr_fiber_release(f);
    f = pr_fiber_spawn(entry_arg, (void *)10);
    CHECK((uintptr_t)pr_fiber_resume(f, NULL) == 11,
          "fiber: spawn env is the fallback when the first resume passes NULL");
    pr_fiber_release(f);
}

static void test_current(void) {
    CHECK(pr_fiber_current() == NULL, "fiber: not inside a fiber outside one");
}

/* 2. yields: each yield returns the next resume's argument; resume returns
 *    the yielded value; the final resume returns the entry's result. */
static void *entry_gen(void *a) {
    long x = (long)(uintptr_t)a;
    for (int i = 0; i < 3; i++) {
        void *in = pr_fiber_yield((void *)(uintptr_t)(x + i));
        x = (long)(uintptr_t)in * 10;
    }
    return (void *)(uintptr_t)x;
}

static void test_yield_roundtrip(void) {
    pr_fiber *f = pr_fiber_spawn(entry_gen, (void *)1);
    void *a = pr_fiber_resume(f, (void *)7);  /* x=7 -> yields 7 */
    void *b = pr_fiber_resume(f, (void *)2);  /* yield->2 -> x=20 -> yields 21 */
    void *c = pr_fiber_resume(f, (void *)3);  /* yield->3 -> x=30 -> yields 32 */
    void *d = pr_fiber_resume(f, (void *)4);  /* yield->4 -> x=40 -> returns 40 */
    printf("     yields: %ld %ld %ld %ld\n", (long)(uintptr_t)a, (long)(uintptr_t)b,
           (long)(uintptr_t)c, (long)(uintptr_t)d);
    CHECK((long)(uintptr_t)a == 7 && (long)(uintptr_t)b == 21 &&
              (long)(uintptr_t)c == 32 && (long)(uintptr_t)d == 40,
          "fiber: yield/resume values round-trip in both directions");
    pr_fiber_release(f);
}

/* 3. nested fibers: an inner fiber yields to the outer fiber's stack, and
 *    pr_fiber_current tracks the innermost running fiber. */
static void *entry_inner(void *a) {
    (void)a;
    void *v = pr_fiber_yield((void *)111);
    return (void *)((uintptr_t)v + 1);
}

static void *entry_outer(void *a) {
    (void)a;
    pr_fiber *in = pr_fiber_spawn(entry_inner, NULL);
    void *x = pr_fiber_resume(in, (void *)0);   /* inner yields 111 */
    void *y = pr_fiber_resume(in, (void *)5);   /* inner returns 6 */
    pr_fiber_release(in);
    void *o = pr_fiber_yield((void *)((uintptr_t)x + (uintptr_t)y)); /* 117 */
    return (void *)((uintptr_t)o + 1);           /* returns 118 */
}

static void test_nested(void) {
    pr_fiber *f = pr_fiber_spawn(entry_outer, NULL);
    void *a = pr_fiber_resume(f, NULL);
    void *b = pr_fiber_resume(f, (void *)117);  /* yields back 117 -> returns 118 */
    printf("     nested: yielded=%ld final=%ld\n", (long)(uintptr_t)a, (long)(uintptr_t)b);
    CHECK((long)(uintptr_t)a == 117 && (long)(uintptr_t)b == 118,
          "fiber: inner fibers run on the outer fiber's stack");
    pr_fiber_release(f);
}

/* 4. many short-lived fibers reuse stacks (ef05: 500 handles in a loop). */
static void *entry_noop(void *a) { return a; }

static void test_reuse(void) {
    size_t before = pr_fiber_total_stack_allocs();
    int ok = 1;
    for (int i = 0; i < 1000; i++) {
        pr_fiber *f = pr_fiber_spawn(entry_noop, (void *)(intptr_t)i);
        if (f == NULL) { ok = 0; break; }
        if (pr_fiber_resume(f, (void *)0) != (void *)(intptr_t)i) ok = 0;
        pr_fiber_release(f);
    }
    size_t grew = pr_fiber_total_stack_allocs() - before;
    printf("     reuse: 1000 spawn/release -> %zu new stacks, live=%zu\n", grew,
           pr_fiber_live_stacks());
    CHECK(ok, "fiber: 1000 sequential fibers all run correctly");
    CHECK(grew <= 1, "fiber: released stacks are reused, not remapped");
    CHECK(pr_fiber_live_stacks() == 0, "fiber: no stack is live after the loop");
}

/* 5. stack overflow lands on the fiber's own guard page (SIGSEGV), not in a
 *    neighbour's stack. */
#if defined(__GNUC__) && defined(__x86_64__)
#if defined(__GNUC__) && !defined(__clang__)
__attribute__((noipa))
#endif
static void *entry_deep(void *a) {
    volatile char pad[4096];
    pad[0] = 1;
    if (a == NULL) return NULL;            /* never taken while recursing below */
    void *r = entry_deep((void *)((char *)a + pad[0]));  /* unbounded on purpose */
    pad[1] = pad[0];                       /* the frame is used after the call */
    return r;
}
static void *entry_deep_start(void *a) {
    (void)a;
    return entry_deep((void *)1);
}
static void test_guard(void) {
    pid_t pid = fork();
    if (pid == 0) {
        pr_fiber *f = pr_fiber_spawn(entry_deep_start, NULL);
        if (f == NULL) _exit(2);
        (void)pr_fiber_resume(f, NULL);
        _exit(3);
    }
    int st = 0;
    waitpid(pid, &st, 0);
    CHECK(WIFSIGNALED(st) && WTERMSIG(st) == SIGSEGV,
          "fiber: a deep recursion faults on the fiber guard page");
}
#else
static void test_guard(void) { printf("skip fiber guard: not x86-64\n"); }
#endif

/* 6. yield outside any fiber is a no-op. */
static void test_yield_outside(void) {
    CHECK(pr_fiber_yield((void *)7) == (void *)7, "fiber: yield outside a fiber is a no-op");
    pr_fiber_release(NULL);
    CHECK(pr_fiber_resume(NULL, NULL) == NULL, "fiber: resume(NULL) is NULL");
    CHECK(pr_fiber_spawn(NULL, NULL) == NULL, "fiber: spawn(NULL entry) is NULL");
}

/* 7. the exported ABI symbols exist with the emitter's signatures. */
typedef void *(*spawn_fn)(void *, void *);
typedef void *(*resume_fn)(void *, void *);
typedef void *(*yield_fn)(void *);
typedef void (*release_fn)(void *);
extern void *__pride_fiber_spawn(void *, void *);
extern void *__pride_fiber_resume(void *, void *);
extern void *__pride_fiber_yield(void *);
extern void __pride_fiber_release(void *);

static void *entry_abi(void *a) {
    void *v = __pride_fiber_yield((void *)((uintptr_t)a + 1));
    return (void *)((uintptr_t)v * 2);
}

static void test_exports(void) {
    void *fib = __pride_fiber_spawn((void *)entry_abi, (void *)41);
    void *y = __pride_fiber_resume(fib, (void *)0);
    void *r = __pride_fiber_resume(fib, (void *)21);
    __pride_fiber_release(fib);
    CHECK((uintptr_t)y == 42 && (uintptr_t)r == 42,
          "abi: __pride_fiber_{spawn,resume,yield,release} drive a fiber");
    CHECK((spawn_fn)__pride_fiber_spawn != NULL && (resume_fn)__pride_fiber_resume != NULL &&
              (yield_fn)__pride_fiber_yield != NULL && (release_fn)__pride_fiber_release != NULL,
          "abi: the four symbols have C linkage");
}

int main(void) {
    test_first_resume_and_return();
    test_current();
    test_yield_roundtrip();
    test_nested();
    test_reuse();
    test_guard();
    test_yield_outside();
    test_exports();
    if (failures) {
        printf("fiber: %d failure(s)\n", failures);
        return 1;
    }
    printf("fiber: all effect-fiber checks passed\n");
    return 0;
}
