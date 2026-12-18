/* Pride P1 substrate: data stacks with the B2n2 page policy.
 *
 * Design authority: docs/design/MEMORY_MODEL_V0.md (pillar P1, process step 3).
 * Page policy derived from Goose `gs_os_reserve` (github.com/aardappel/goose,
 * Apache-2.0): 2 MB-aligned regions, first 2 MB on 4 KB pages (the nursery
 * stock Goose already keeps off huge pages), MADV_HUGEPAGE above it, guard
 * gap stays PROT_NONE.
 *
 * Language-level contract (unchanged from Goose):
 *   - allocation is `pr_push` — `s->top = p + n`, one add, no call on the
 *     fast path;
 *   - scope exit restores the watermark — one store (`pr_restore`);
 *   - overflow is caught by the guard gap (SIGSEGV), not by a check.
 *
 * Region shape (`pr_stack_init` success):
 *
 *   [ base ................ end )        usable, a whole number of pages
 *   [ end ... end + PR_GUARD_BYTES )     PROT_NONE guard
 *
 * The guard stops a bump/write that lands within PR_GUARD_BYTES past `end`.
 * A single bump larger than that skips the gap and relies on the address
 * space beyond the mapping being unmapped — PR_GUARD_BYTES is the bound the
 * guard actually enforces ("overflow caught by the guard gap" means overflow
 * by at most the gap).
 *
 * P1 + v2 scope: fixed-size regions with an alignment parameter, cache-color
 * pad, page reclaim, the multi-stack table, the one growable value, and TRS
 * recycling (lazy page return, below). Guard-gap diagnostics (§ below) are
 * optional and off until enabled.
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
    char *grow;      /* the one open growable value's address, 0 when none */
    char *grow_wm;   /* watermark saved at open; restored by close */
    size_t grow_cap; /* bytes reserved for the value (its capacity) */
    size_t align;    /* allocation unit (0 -> PR_ALIGN_BYTES) */
    int slot;        /* guard-gap registry slot, -1 when unregistered */
    size_t pad;      /* cache-color pad at the base; top starts here */
    size_t reclaimed;/* bytes returned to the OS by pr_reclaim */
    char *hiwater;   /* furthest top observed since the last recycle */
    size_t freed;    /* bytes recycled (pr_recycle / pr_restore_recycle) */
} pr_stack;

/* Allocation alignment promised by pr_alloc and the fast path's unit. */
#define PR_ALIGN_BYTES ((size_t)16)
/* PROT_NONE gap after `end`; the largest single overflow it catches. */
#define PR_GUARD_BYTES ((size_t)64 << 10)
/* Cache-color pad granularity and count (see pr_stack_init_color). */
#define PR_COLOR_STRIDE ((size_t)64)
#define PR_COLOR_MAX 16u
/* How many stacks one pr_stacks table holds (P1: "N compiler-assigned data
 * stacks" — a fixed, compiler-chosen N). */
#define PR_MAX_STACKS 32

/* Reserve one region of `usable` bytes plus a guard gap. Returns 0 on
 * success, -1 on failure. `usable` is rounded up to the page size (and at
 * least PR_ALIGN_BYTES); usable == 0 and an unknown policy are refused.
 * On failure *s is left zeroed, so a failed init is safe to destroy.
 *
 * The allocation unit is PR_ALIGN_BYTES (16) — the alignment every
 * `pr_push`/`pr_alloc` result carries, and the alignment of the region's
 * base. A backend that needs a coarser unit (a 32-byte SIMD slot, an
 * 8-byte-only scalar machine) uses pr_stack_init_align below; the default
 * entry point is exactly pr_stack_init_align(s, usable, policy, PR_ALIGN_BYTES)
 * and accepts alignment = 0 as "PR_ALIGN_BYTES", or a power of two in
 * [PR_ALIGN_BYTES, 4096]; anything else is refused (-1). */
int pr_stack_init(pr_stack *s, size_t usable, pr_policy policy);
int pr_stack_init_align(pr_stack *s, size_t usable, pr_policy policy, size_t align);

/* Cache-color pad (the Phase-4 "color pad"): the region is unchanged, but
 * `top` starts `color * PR_COLOR_STRIDE` bytes above `base` (64 bytes per
 * color, colors 0..PR_COLOR_MAX-1; 0 is the plain stack). Two stacks whose
 * bases are congruent modulo the cache geometry get different first-word
 * colors, which is what keeps N compiler stacks from thrashing one cache set
 * when the compiler interleaves accesses to the same offset in each. The pad
 * counts as used (`pr_used` includes it); invalid colors (>= PR_COLOR_MAX)
 * are refused. pr_stack_init_align is exactly color == 0. */
int pr_stack_init_color(pr_stack *s, size_t usable, pr_policy policy, size_t align,
                        unsigned color);

/* The OS page size this build rounds every region to (never 0). */
size_t pr_page_bytes(void);

/* Release the region. A zeroed stack (failed init, already destroyed, or
 * NULL) is a no-op; *s is zeroed on return. */
void pr_stack_destroy(pr_stack *s);

/* Checked allocation (tests, untrusted sizes): 16-byte aligned, NULL when
 * the request does not fit or `n` is too large to round without wrapping.
 * On success `top` moves past the aligned block; on refusal nothing moves.
 * The bump pointer is realigned first, so a preceding pr_push of a
 * non-multiple size cannot break the alignment promise. */
void *pr_alloc(pr_stack *s, size_t n);

/* Fast path: bump with no full check. Overflow lands in the guard gap and
 * faults; only valid when the caller knows n fits (compiler discipline). */
static inline void *pr_push(pr_stack *s, size_t n) {
    char *p = s->top;
    s->top = p + n;
    return p;
}

/* ── The one growable value (MEMORY_MODEL_V0 pillar P1) ─────────────────────
 *
 * P1 allows at most one growable value per stack and requires it to sit on
 * top, so growth never moves earlier data: a pointer into the growing byte
 * array stays valid across every growth. The guarantee here is the strong
 * one — growth happens in place, never a copy:
 *
 *   char *g = pr_grow_open(&s, 256);   // the value starts with 256 bytes
 *   g = pr_grow_to(&s, g, 1024);        // same pointer, now 1024 bytes
 *   pr_grow_close(&s, g);               // back to the watermark: dead
 *
 *   pr_grow_open  saves the watermark, reserves `cap` bytes at the top and
 *                 records the region; NULL if a value is already open, the
 *                 stack is zeroed, or `cap` does not fit;
 *   pr_grow_to    sets the live length of the currently-open value; `g` must
 *                 be the pointer pr_grow_open returned, nothing else may be
 *                 pushed while it is open (the region must still end at
 *                 `top`), and the new length must fit below `end`; NULL and
 *                 no change on refusal; on success the returned pointer is
 *                 `g` — the same address, so references into the value are
 *                 stable by construction;
 *   pr_grow_close restores the watermark saved by `pr_grow_open`, reclaiming
 *                 the whole value and any slack above the committed length.
 *
 * A watermark restore (`pr_restore`) that rolls `top` back to or below the
 * value's own watermark abandons it — the next pr_grow_open starts clean. That
 * is the scope-exit path: a growable value never outlives its scope.
 *
 * Only one such value per stack; a second open refuses rather than silently
 * clobbering the first. */
char *pr_grow_open(pr_stack *s, size_t cap);
char *pr_grow_to(pr_stack *s, char *g, size_t len);
void pr_grow_close(pr_stack *s, char *g);

/* Watermark save/restore (scope exit). */
static inline char *pr_save(const pr_stack *s) { return s->top; }
static inline void pr_restore(pr_stack *s, char *wm) { s->top = wm; }

/* Page reclaim above `top` (the Phase-4 "page reclaim"): madvise(MADV_DONTNEED)
 * the whole pages strictly above the watermark, so a stack that grew large
 * and then popped its scope gives the physical pages back while keeping its
 * address range. The partial page containing `top` is untouched (it holds live
 * bytes). Returns the number of bytes handed back (a multiple of the page
 * size, 0 when there was nothing whole-page to reclaim or the advice is
 * unavailable). `pr_reclaim` accumulates the total in `s->reclaimed`.
 *
 * Trade-off, measured: on a B2 stack a first reclaim splits the huge tier
 * (one 2 MB page becomes 4 KB pages), so the next touch pays faults again.
 * Reclaim is for memory pressure at scope boundaries, not for hot loops. */
size_t pr_reclaim(pr_stack *s);

/* ── TRS recycling (v2 pillar of MEMORY_MODEL_V0) ────────────────────────────
 *
 * B2 speed parity + memory return: a stack that grows large and then pops its
 * scopes gives the vacated pages back to the OS *without* paying a per-scope
 * advice call. The runtime records a high-water mark (`hiwater`, the furthest
 * `top` the checked path has seen) and recycles only when the whole-page span
 * between the current `top` and that high-water reaches PR_RECYCLE_MIN:
 *
 *   char *wm = pr_save(&s);
 *   ... push a large scratch value ...
 *   pr_restore_recycle(&s, wm);   // restore + recycle what that scope vacated
 *
 * Only pages strictly above `top` are ever advised, so live bytes are never
 * touched, and the span is a whole number of pages. The default mode is lazy
 * (MADV_FREE where the kernel defines it): the pages stay mapped and readable
 * and the kernel returns them under memory pressure — B2's touch cost is
 * unchanged. PR_RECYCLE_NOW (MADV_DONTNEED) returns them immediately and the
 * next touch faults them back in; pr_recycle_available(mode) says which
 * modes this build has. A small restore leaves the span pending (it
 * accumulates with the next one) and costs one compare; pr_recycle_pending()
 * reports the accumulated whole-page span. Bytes recycled accumulate in
 * `s->freed`; the call returns the byte count (0 when nothing crossed the
 * threshold and nothing is whole-page above `top`).
 *
 * Unlike pr_reclaim (`s->reclaimed`, an explicit whole-stack trim that also
 * splits the huge tier), recycling is the scope-exit path and works on a B2
 * stack's huge tier without advising the nursery prefix below PR_RECYCLE_MIN.
 */
#define PR_RECYCLE_MIN ((size_t)64 << 10)

typedef enum pr_recycle_mode {
    PR_RECYCLE_LAZY = 0, /* MADV_FREE when defined, else DONTNEED */
    PR_RECYCLE_NOW = 1   /* MADV_DONTNEED: pages returned immediately */
} pr_recycle_mode;

/* 1 when this build can honour `mode` (lazy needs MADV_FREE; NOW needs
 * MADV_DONTNEED); 0 otherwise. NULL/unknown mode -> 0. */
int pr_recycle_available(pr_recycle_mode mode);

/* Whole pages currently recyclable above `top` (the accumulated pending
 * span); pure read, 0 on a zeroed stack. */
static inline size_t pr_recycle_pending(const pr_stack *s) {
    if (s->base == 0 || s->top == 0 || s->hiwater == 0) return 0;
    if (s->hiwater <= s->top) return 0;
    return (size_t)(s->hiwater - s->top);
}

/* Advise the accumulated whole pages strictly between `top` and the
 * high-water mark when that span is at least PR_RECYCLE_MIN; returns the
 * bytes recycled and clears the high-water mark when it advises (or when the
 * span is below one page). Nothing is advised below the threshold: the span
 * stays pending for the next restore. */
size_t pr_recycle(pr_stack *s, pr_recycle_mode mode);

/* Scope-exit path: restore the watermark and recycle what the scope vacated
 * in one call. Returns the bytes recycled (0 when below the threshold). */
size_t pr_restore_recycle(pr_stack *s, char *wm);

/* ── The multi-stack table (P1: "N compiler-assigned data stacks") ───────────
 *
 * A fixed PR_MAX_STACKS-entry table that owns its stacks: `pr_stacks_add`
 * reserves one (returning its index), `pr_stacks_at` looks it up (NULL for an
 * empty slot), `pr_stacks_drop` destroys one and frees its slot for reuse, and
 * `pr_stacks_destroy` releases every live stack. The table is plain data — no
 * lock, no `__thread` — so a compiler puts one in its context and passes it
 * down. Each entry is an ordinary pr_stack: push/alloc/restore/grow/reclaim
 * all work per entry. */
typedef struct pr_stacks {
    pr_stack stack[PR_MAX_STACKS];
    int live;       /* live (claimed) entries */
} pr_stacks;

int pr_stacks_init(pr_stacks *ts);            /* 0; *ts zeroed, -1 on NULL */
int pr_stacks_add(pr_stacks *ts, size_t usable, pr_policy policy); /* index, or -1 */
int pr_stacks_add_color(pr_stacks *ts, size_t usable, pr_policy policy, size_t align,
                        unsigned color);      /* index, or -1 */
pr_stack *pr_stacks_at(pr_stacks *ts, int i); /* NULL when i is not a live slot */
void pr_stacks_drop(pr_stacks *ts, int i);    /* destroy one, free the slot */
void pr_stacks_destroy(pr_stacks *ts);        /* destroy every live stack */

/* The stack's allocation unit: the alignment passed to pr_stack_init_align
 * when it is a valid one (power of two in [PR_ALIGN_BYTES, 4096]), else
 * PR_ALIGN_BYTES — so a zeroed (or never-initialised) struct reads the
 * default instead of garbage. */
static inline size_t pr_align(const pr_stack *s) {
    size_t a = s->align;
    if (a < PR_ALIGN_BYTES || a > 4096 || (a & (a - 1)) != 0) return PR_ALIGN_BYTES;
    return a;
}

/* Bytes handed out / bytes reserved usable. Pure reads; 0 on a zeroed stack. */
static inline size_t pr_used(const pr_stack *s) {
    return (size_t)(s->top - s->base);
}
static inline size_t pr_usable(const pr_stack *s) {
    return (size_t)(s->end - s->base);
}

/* 1 when the compiled runtime can request transparent huge pages
 * (Linux MADV_HUGEPAGE / MADV_NOHUGEPAGE at compile time), 0 when the page
 * policy degrades to plain 4 KiB pages and the advice calls are skipped. */
int pr_has_thp_advice(void);

/* ── Guard-gap diagnostics (optional; off until enabled) ────────────────────
 *
 * MEMORY_MODEL_V0's bargain is "overflow is caught by the guard gap, not by a
 * check". This section keeps the fast path untouched and makes the catch
 * legible: a fault inside a registered guard gap is reported on fd 2 as
 *
 *   stack '<name>#<slot>': guard-gap fault at offset +<n> past end
 *     (<k> bytes inside the <G>-byte guard), used <used> of <usable>
 *
 * and then the default disposition is restored, so the process still dies by
 * SIGSEGV (exit status 128+SIGSEGV = 139) with si_addr intact for a core dump.
 *
 * The registry is a fixed array of PR_FAULT_SLOTS atomic slots; every
 * successful pr_stack_init claims one and pr_stack_destroy releases it (one
 * CAS each, off the fast path). A registry that is full degrades silently:
 * the stack still works, it just has no diagnostics. Stack structs must
 * outlive their registry slot; destroying a stack while another thread is
 * faulting inside it is a data race, so destroy only when it is quiescent.
 */

#define PR_FAULT_SLOTS 64
#define PR_FAULT_NAME_MAX 24
#define PR_FAULT_ALTSTACK_BYTES ((size_t)64 << 10)

typedef struct pr_fault_report {
    int hit;             /* 1 when the address lies in a registered guard gap */
    int slot;            /* registry slot of the hit stack, -1 when none */
    ptrdiff_t past_end;  /* bytes past `end` (0 at the first guard byte) */
    size_t guard_left;   /* bytes between the address and the guard's end */
    size_t used;         /* watermark at fault time (pr_used) */
    size_t usable;       /* region size (pr_usable) */
} pr_fault_report;

/* Install the SIGSEGV handler (SA_SIGINFO|SA_ONSTACK) and an alternate signal
 * stack for the calling thread. `name` labels reports (NULL or "" -> "pride",
 * truncated to PR_FAULT_NAME_MAX-1 bytes). Process-wide handler; the alternate
 * stack is per-thread, so other threads call pr_fault_diag_thread_install().
 * Returns 0 on success, -1 if the alternate stack or the handler was refused. */
int pr_fault_diag_enable(const char *name);
int pr_fault_diag_thread_install(void);
void pr_fault_diag_disable(void);
int pr_fault_diag_enabled(void);

/* Pure query, safe from a signal handler (no locks, no allocation): classify
 * `addr` against the live registry. Returns 1 and fills *out (when `out` is
 * not NULL) if `addr` is inside some stack's [end, end + PR_GUARD_BYTES),
 * 0 otherwise (and zeroes *out). */
int pr_fault_locate(const void *addr, pr_fault_report *out);

/* Render a report to one newline-terminated line. Uses only an internal
 * integer formatter (no stdio), so the signal handler can call it.
 * Returns the length written, or 0 when cap is too small. */
int pr_fault_report_text(const pr_fault_report *r, char *buf, size_t cap);

#endif /* PRIDE_RUNTIME_H */
