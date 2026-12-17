/* Pride P1 substrate: data stacks with the B2n2 page policy.
 *
 * Design authority: docs/design/MEMORY_MODEL_V0.md (pillar P1, process step 3).
 * Page policy derived from Goose `gs_os_reserve` (github.com/aardappel/goose,
 * Apache-2.0): 2 MB-aligned regions, first 2 MB on 4 KB pages (the nursery
 * stock Goose already keeps off huge pages), MADV_HUGEPAGE above it, guard
 * gap stays PROT_NONE.
 *
 * Language-level contract (unchanged from Goose):
 *   - allocation is `s->top += n` — one add, no call on the fast path;
 *   - scope exit restores the watermark — one store;
 *   - overflow is caught by the guard gap (SIGSEGV), not by a check.
 *
 * P1 scope: fixed-size regions, no recycling (TRS is v2), no color pad
 * (multi-stack aliasing knob — deferred).
 */
#ifndef PRIDE_RUNTIME_H
#define PRIDE_RUNTIME_H

#include <stddef.h>

typedef enum pr_policy {
    PR_POLICY_B2 = 0,   /* aligned region + 2 MB nursery + huge tier (adopt) */
    PR_POLICY_STOCK = 1 /* upstream stock: plain mmap + 2 MB NOHUGEPAGE */
} pr_policy;

typedef struct pr_stack {
    char *base;  /* 2 MB-aligned region start (B2) or mmap start (stock) */
    char *top;   /* bump pointer; the only field the fast path touches */
    char *end;   /* first byte after usable; guard gap follows */
} pr_stack;

/* Reserve one region of `usable` bytes plus a guard gap. Returns 0 on
 * success, -1 if the reservation failed. usable is rounded up to 16. */
int pr_stack_init(pr_stack *s, size_t usable, pr_policy policy);
void pr_stack_destroy(pr_stack *s);

/* Checked allocation (tests, untrusted sizes): 16-byte aligned, NULL when
 * the stack is full. */
void *pr_alloc(pr_stack *s, size_t n);

/* Fast path: bump with no full check. Overflow lands in the guard gap and
 * faults; only valid when the caller knows n fits (compiler discipline). */
static inline void *pr_push(pr_stack *s, size_t n) {
    char *p = s->top;
    s->top = p + n;
    return p;
}

/* Watermark save/restore (scope exit). */
static inline char *pr_save(const pr_stack *s) { return s->top; }
static inline void pr_restore(pr_stack *s, char *wm) { s->top = wm; }

#endif /* PRIDE_RUNTIME_H */
