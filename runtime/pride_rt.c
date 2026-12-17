/* Pride P1 substrate implementation — see pride_rt.h for contract and
 * attribution (page policy derived from Goose, Apache-2.0). */
#define _GNU_SOURCE
#include "pride_rt.h"

#include <sys/mman.h>
#include <stdint.h>
#include <unistd.h>

#ifndef MADV_NOHUGEPAGE
#define MADV_NOHUGEPAGE 0
#endif
#ifndef MADV_HUGEPAGE
#define MADV_HUGEPAGE 0
#endif

#define PR_HUGE ((size_t)2 << 20)   /* huge page / alignment unit */
#define PR_ALIGN 16                 /* allocation alignment */
#define PR_GUARD ((size_t)64 << 10) /* PROT_NONE gap after usable */

static size_t pr_round_up(size_t n, size_t a) { return (n + a - 1) & ~(a - 1); }

int pr_stack_init(pr_stack *s, size_t usable, pr_policy policy) {
    usable = pr_round_up(usable, PR_ALIGN);
    size_t size = usable + PR_GUARD;
    char *p;

    if (policy == PR_POLICY_STOCK) {
        p = mmap(NULL, size, PROT_READ | PROT_WRITE,
                 MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
        if (p == MAP_FAILED) return -1;
        /* stock Goose: first 2 MB stay off huge pages */
        madvise(p, usable < PR_HUGE ? usable : PR_HUGE, MADV_NOHUGEPAGE);
    } else {
        /* B2n2: reserve size+2MB, slide the start up to a 2 MB boundary,
           unmap the overhang on both sides so the huge tier is a whole
           number of huge pages. */
        size_t over = size + PR_HUGE;
        void *raw = mmap(NULL, over, PROT_READ | PROT_WRITE,
                         MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
        if (raw == MAP_FAILED) return -1;
        uintptr_t start = ((uintptr_t)raw + PR_HUGE - 1) & ~(uintptr_t)(PR_HUGE - 1);
        if (start > (uintptr_t)raw) munmap(raw, start - (uintptr_t)raw);
        uintptr_t tail = (uintptr_t)raw + over - (start + size);
        if (tail) munmap((void *)(start + size), tail);
        p = (char *)start;
        madvise(p, usable < PR_HUGE ? usable : PR_HUGE, MADV_NOHUGEPAGE);
        if (usable > PR_HUGE)
            madvise(p + PR_HUGE, usable - PR_HUGE, MADV_HUGEPAGE);
    }

    if (mprotect(p + usable, PR_GUARD, PROT_NONE)) {
        munmap(p, size);
        return -1;
    }
    s->base = p;
    s->top = p;
    s->end = p + usable;
    return 0;
}

void pr_stack_destroy(pr_stack *s) {
    if (s->base) munmap(s->base, (size_t)(s->end - s->base) + PR_GUARD);
    s->base = s->top = s->end = 0;
}

void *pr_alloc(pr_stack *s, size_t n) {
    char *p = s->top;
    char *q = p + pr_round_up(n, PR_ALIGN);
    if (q > s->end) return 0;
    s->top = q;
    return p;
}
