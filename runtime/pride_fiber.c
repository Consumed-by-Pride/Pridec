/* Pride effect-fiber runtime implementation — contract in pride_fiber.h.
 * Context switching uses POSIX ucontext; one per-thread (__thread) chain of
 * fibers, stacks pooled per thread. */
#define _GNU_SOURCE
#include "pride_fiber.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <ucontext.h>
#include <unistd.h>

#define PR_FIBER_GUARD 4096 /* one PROT_NONE page below each fiber stack */

typedef struct pr_stack_node {
    char *map;               /* mapping base (stack - guard) */
    size_t map_len;
    char *stack;             /* first usable byte of the fiber stack */
    struct pr_stack_node *next;
} pr_stack_node;

struct pr_fiber {
    ucontext_t ctx;          /* the fiber's suspended context */
    ucontext_t *caller;      /* where the fiber yields back to (resume's frame) */
    void *(*entry)(void *);  /* entry(env) -> ptr, set by spawn */
    void *env;               /* env, and the first resume's argument */
    void *arg;               /* the argument the next resume passes in */
    void *ret;               /* the value the fiber yielded / returned */
    int started;             /* 0: never resumed; 1: started; 2: finished */
    int released;            /* 1: already returned to the pool (debug aid) */
    int running;             /* 1: between a resume and the matching yield/finish */
    pr_stack_node *st;       /* the pooled stack this fiber owns */
    struct pr_fiber *prev;   /* the fiber that resumed this one */
};

static __thread pr_fiber *t_current;        /* fiber the thread is running */
static __thread pr_stack_node *t_free_stacks;
static __thread size_t t_live_stacks;
static __thread size_t t_total_stack_allocs;

size_t pr_fiber_live_stacks(void) { return t_live_stacks; }
size_t pr_fiber_total_stack_allocs(void) { return t_total_stack_allocs; }
pr_fiber *pr_fiber_current(void) { return t_current; }

static size_t fiber_page(void) {
    long p = sysconf(_SC_PAGESIZE);
    return p > 0 ? (size_t)p : (size_t)4096;
}

/* One RW stack of PR_FIBER_STACK_BYTES with a PROT_NONE guard page below it. */
static pr_stack_node *stack_take(void) {
    if (t_free_stacks != NULL) {
        pr_stack_node *n = t_free_stacks;
        t_free_stacks = n->next;
        n->next = NULL;
        return n;
    }
    size_t page = fiber_page();
    size_t body = PR_FIBER_STACK_BYTES;
    if (body < page) body = page;
    size_t map_len = body + page;
    char *m = mmap(NULL, map_len, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (m == MAP_FAILED) return NULL;
    if (mprotect(m, page, PROT_NONE)) {
        (void)munmap(m, map_len);
        return NULL;
    }
    pr_stack_node *n = (pr_stack_node *)malloc(sizeof *n);
    if (n == NULL) {
        (void)munmap(m, map_len);
        return NULL;
    }
    n->map = m;
    n->map_len = map_len;
    n->stack = m + page;
    n->next = NULL;
    t_total_stack_allocs++;
    return n;
}

static void stack_give(pr_stack_node *n) {
    if (n == NULL) return;
    n->next = t_free_stacks;
    t_free_stacks = n;
}

/* The trampoline every fiber starts in. Runs the entry function to
 * completion, stores its result, and switches back to whoever resumed it. */
static void fiber_trampoline(void) {
    pr_fiber *f = t_current;
    void *r = f->entry(f->arg);   /* first resume's argument (or env fallback) */
    f->ret = r;
    f->started = 2;   /* finished: later resumes return f->ret again */
    /* switch_context(f->caller, f->ctx) — the fiber must never be resumed
       after this point (resume checks started == 2 first). */
    ucontext_t *back = f->caller;
    swapcontext(&f->ctx, back);
    /* unreachable: a finished fiber's context is never restored */
    abort();
}

pr_fiber *pr_fiber_spawn(void *(*entry)(void *), void *env) {
    if (entry == NULL) return NULL;
    pr_fiber *volatile f = (pr_fiber *)calloc(1, sizeof *f);
    if (f == NULL) return NULL;
    pr_stack_node *st = stack_take();
    if (st == NULL) {
        free(f);
        return NULL;
    }
    f->entry = entry;
    f->env = env;
    f->arg = env;
    f->st = st;
    f->ctx.uc_stack.ss_sp = st->stack;
    f->ctx.uc_stack.ss_size = PR_FIBER_STACK_BYTES;
    f->ctx.uc_stack.ss_flags = 0;
    f->ctx.uc_link = NULL;
    getcontext(&f->ctx);
    makecontext(&f->ctx, fiber_trampoline, 0);
    t_live_stacks++;
    return f;
}

void *pr_fiber_resume(pr_fiber *f, void *value) {
    if (f == NULL) return NULL;
    if (f->started == 2) return f->ret;   /* finished: idempotent result */
    /* A running fiber cannot be resumed: its context is live on this thread and
       the caller chain would be overwritten. Refuse rather than corrupt it. */
    if (f->running) return NULL;

    pr_fiber *prev = t_current;
    if (f->started == 0) {
        /* the first resume's argument is the entry function's parameter;
           spawn recorded `env` as the fallback when the caller passes NULL */
        f->arg = value != NULL ? value : f->env;
        f->started = 1;
    } else {
        f->arg = value;
    }
    f->ret = NULL;

    ucontext_t here;
    f->caller = &here;
    f->prev = prev;
    t_current = f;
    f->running = 1;
    swapcontext(&here, &f->ctx);
    f->running = 0;
    t_current = prev;

    /* the fiber yielded or finished; both leave the value in f->ret */
    return f->ret;
}

void *pr_fiber_yield(void *value) {
    pr_fiber *f = t_current;
    if (f == NULL) return value;   /* outside a fiber: a no-op */
    f->ret = value;
    ucontext_t *back = f->caller;
    if (back == NULL) return value;
    swapcontext(&f->ctx, back);
    /* resumed: the next resume's argument is in f->arg */
    return f->arg;
}

void pr_fiber_release(pr_fiber *f) {
    if (f == NULL) return;
    /* Releasing a fiber that is running would hand its stack to the pool while
       frames on that stack are still executing. There is no safe recovery, so
       stop here with a message rather than corrupt the next fiber. */
    if (f->running) {
        static const char msg[] = "pride fiber: release of a running fiber\n";
        (void)!write(2, msg, sizeof msg - 1);
        abort();
    }
    f->released = 1;
    if (f->st != NULL) {
        stack_give(f->st);
        f->st = NULL;
        if (t_live_stacks > 0) t_live_stacks--;
    }
    free(f);
}

/* ── the exported ABI: exactly the four symbols air_low.c3 declares ─────── */

typedef void *(*pr_fiber_entry)(void *);

void *__pride_fiber_spawn(void *fn, void *env) {
    return (void *)pr_fiber_spawn((pr_fiber_entry)fn, env);
}

void *__pride_fiber_resume(void *fib, void *value) {
    return pr_fiber_resume((pr_fiber *)fib, value);
}

void *__pride_fiber_yield(void *value) {
    return pr_fiber_yield(value);
}

void __pride_fiber_release(void *fib) {
    pr_fiber_release((pr_fiber *)fib);
}
