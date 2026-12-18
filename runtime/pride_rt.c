/* Pride P1 substrate implementation — see pride_rt.h for contract and
 * attribution (page policy derived from Goose, Apache-2.0). */
#define _GNU_SOURCE
#include "pride_rt.h"

#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#if defined(MADV_HUGEPAGE) && defined(MADV_NOHUGEPAGE)
#define PR_HAVE_THP_ADVICE 1
#else
#define PR_HAVE_THP_ADVICE 0
/* keep the call sites compiling; pr_advise ignores them when unsupported */
#define MADV_HUGEPAGE 0
#define MADV_NOHUGEPAGE 0
#endif

#define PR_HUGE ((size_t)2 << 20)     /* huge page / alignment unit */
#define PR_ALIGN PR_ALIGN_BYTES       /* allocation alignment */
#define PR_GUARD PR_GUARD_BYTES       /* PROT_NONE gap after usable */

int pr_has_thp_advice(void) { return PR_HAVE_THP_ADVICE; }

/* guard-gap registry hooks, defined in the diagnostics section below */
static int pr_slot_claim(const pr_stack *s);
static void pr_slot_release_slot(int slot, const pr_stack *s);

static size_t pr_page_size(void) {
    long p = sysconf(_SC_PAGESIZE);
    return p > 0 ? (size_t)p : (size_t)4096;
}

size_t pr_page_bytes(void) { return pr_page_size(); }

/* Round n up to a multiple of the power-of-two a. Returns 0 on wrap. */
static int pr_round_up(size_t n, size_t a, size_t *out) {
    if (n > SIZE_MAX - (a - 1)) return 0;
    *out = (n + a - 1) & ~(a - 1);
    return 1;
}

/* Best-effort page advice: skipped entirely when the platform has no THP
 * controls (the old MADV_* fallback to 0 was MADV_NORMAL, a silent no-op
 * that looked like success), and the return value is deliberately ignored. */
static void pr_advise(char *p, size_t len, int advice) {
#if PR_HAVE_THP_ADVICE
    if (advice != 0 && len != 0) (void)madvise(p, len, advice);
#else
    (void)p; (void)len; (void)advice;
#endif
}

/* What every allocation hands out / the stack's own unit. `align` is the
 * runtime's allocation granularity for pr_alloc; the fast path's pr_push is
 * unchecked, so a caller that uses it must bump a multiple of pr_align. */
static size_t pr_align_of(const pr_stack *s) {
    return s->align ? s->align : PR_ALIGN;
}

int pr_stack_init_color(pr_stack *s, size_t usable, pr_policy policy, size_t align,
                        unsigned color) {
    if (s == 0) return -1;
    s->base = s->top = s->end = 0;
    s->grow = 0;
    s->grow_wm = 0;
    s->grow_cap = 0;
    s->align = 0;
    s->slot = -1;
    s->pad = 0;
    s->reclaimed = 0;
    s->hiwater = 0;
    s->freed = 0;
    if (policy != PR_POLICY_B2 && policy != PR_POLICY_STOCK) return -1;
    if (usable == 0) return -1;
    if (color >= PR_COLOR_MAX) return -1;
    if (align == 0) align = PR_ALIGN;
    if (align < PR_ALIGN || align > 4096 || (align & (align - 1)) != 0) return -1;
    size_t pad = (size_t)color * PR_COLOR_STRIDE;
    if (pad >= usable) return -1;      /* the pad must leave room to allocate */

    /* usable is a whole number of pages (and at least one alignment unit):
       mprotect requires a page-aligned address for the guard. */
    size_t page = pr_page_size();
    size_t ralign = page > align ? page : align;
    if (!pr_round_up(usable, ralign, &usable)) return -1;

    size_t overhead = PR_GUARD + (policy == PR_POLICY_B2 ? PR_HUGE : 0);
    if (usable > SIZE_MAX - overhead) return -1;
    size_t size = usable + PR_GUARD;
    char *p;

    if (policy == PR_POLICY_STOCK) {
        p = mmap(NULL, size, PROT_READ | PROT_WRITE,
                 MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
        if (p == MAP_FAILED) return -1;
        /* stock Goose: first 2 MB stay off huge pages */
        pr_advise(p, usable < PR_HUGE ? usable : PR_HUGE, MADV_NOHUGEPAGE);
    } else {
        /* B2n2: reserve size+2MB, slide the start up to a 2 MB boundary,
           unmap the overhang on both sides so the huge tier is a whole
           number of huge pages. */
        size_t over = size + PR_HUGE;
        void *raw = mmap(NULL, over, PROT_READ | PROT_WRITE,
                         MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
        if (raw == MAP_FAILED) return -1;
        uintptr_t start = ((uintptr_t)raw + PR_HUGE - 1) & ~(uintptr_t)(PR_HUGE - 1);
        if (start > (uintptr_t)raw) (void)munmap(raw, start - (uintptr_t)raw);
        uintptr_t tail = (uintptr_t)raw + over - (start + size);
        if (tail) (void)munmap((void *)(start + size), tail);
        p = (char *)start;
        pr_advise(p, usable < PR_HUGE ? usable : PR_HUGE, MADV_NOHUGEPAGE);
        if (usable > PR_HUGE)
            pr_advise(p + PR_HUGE, usable - PR_HUGE, MADV_HUGEPAGE);
    }

    if (mprotect(p + usable, PR_GUARD, PROT_NONE)) {
        (void)munmap(p, size);
        return -1;
    }
    s->base = p;
    s->pad = pad;
    s->top = p + pad;
    s->end = p + usable;
    s->align = align;
    s->hiwater = s->top;           /* recycle high-water starts at the first byte */
    s->slot = pr_slot_claim(s);
    return 0;
}

int pr_stack_init_align(pr_stack *s, size_t usable, pr_policy policy, size_t align) {
    return pr_stack_init_color(s, usable, policy, align, 0);
}

int pr_stack_init(pr_stack *s, size_t usable, pr_policy policy) {
    return pr_stack_init_color(s, usable, policy, PR_ALIGN, 0);
}

void pr_stack_destroy(pr_stack *s) {
    if (s == 0) return;
    if (s->base && s->slot >= 0) pr_slot_release_slot(s->slot, s);
    if (s->base) (void)munmap(s->base, (size_t)(s->end - s->base) + PR_GUARD);
    s->base = s->top = s->end = 0;
    s->grow = 0;
    s->grow_wm = 0;
    s->grow_cap = 0;
    s->align = 0;
    s->slot = -1;
    s->pad = 0;
    s->reclaimed = 0;
    s->hiwater = 0;
    s->freed = 0;
}

void *pr_alloc(pr_stack *s, size_t n) {
    if (s == 0 || s->base == 0 || s->top == 0) return 0;
    if (s->top < s->base || s->top > s->end) return 0;  /* already past the end */
    size_t align = pr_align_of(s);
    size_t need;
    if (!pr_round_up(n, align, &need)) return 0;
    size_t avail = (size_t)(s->end - s->top);
    size_t mis = (size_t)((uintptr_t)s->top & (align - 1));
    size_t pad = mis ? (size_t)(align - mis) : 0;
    if (pad > avail || need > avail - pad) return 0;
    char *p = s->top + pad;
    s->top = p + need;
    if (s->top > s->hiwater) s->hiwater = s->top;  /* TRS: furthest top seen */
    return p;
}


/* ── Guard-gap diagnostics (Phase 3) ────────────────────────────────────────
 *
 * A fault inside a registered stack's guard gap is reported on fd 2, then
 * the SIGSEGV disposition is restored to SIG_DFL and the handler returns so
 * the faulting instruction re-executes and the process still dies with the
 * real SIGSEGV (exit status 139). The diagnostic is added; the outcome is
 * not changed, and the fast path gains no check.
 *
 * Async-signal-safe: the handler allocates nothing, takes no lock and calls
 * no stdio; pr_fault_report_text formats with a local integer writer and the
 * handler write(2)s the result. `used` is a best-effort snapshot of the
 * owner's watermark (a diagnostic read, not a synchronised one).
 *
 * The registry is PR_FAULT_SLOTS atomic slots: pr_stack_init claims one
 * (one CAS, off the fast path), pr_stack_destroy clears it. A full registry
 * degrades silently -- the stack still works and still traps. */
typedef struct pr_fault_slot {
    _Atomic(const pr_stack *) owner;  /* 0 when the slot is free */
    _Atomic(char *) end;
    _Atomic(size_t) usable;
} pr_fault_slot;

static pr_fault_slot pr_slots[PR_FAULT_SLOTS];
static char pr_fault_name[PR_FAULT_NAME_MAX] = "pride";
static _Atomic int pr_diag_on = 0;
static __thread void *pr_alt_mem = 0;

static int pr_slot_claim(const pr_stack *s) {
    for (int i = 0; i < PR_FAULT_SLOTS; i++) {
        const pr_stack *expect = 0;
        if (!atomic_compare_exchange_strong_explicit(
                &pr_slots[i].owner, &expect, s,
                memory_order_acq_rel, memory_order_relaxed))
            continue;
        atomic_store_explicit(&pr_slots[i].end, s->end, memory_order_release);
        atomic_store_explicit(&pr_slots[i].usable, (size_t)(s->end - s->base),
                              memory_order_release);
        return i;
    }
    return -1; /* registry full: no diagnostics for this stack */
}

static void pr_slot_release_slot(int slot, const pr_stack *s) {
    if (slot < 0 || slot >= PR_FAULT_SLOTS) return;
    if (atomic_load_explicit(&pr_slots[slot].owner, memory_order_acquire) == s)
        atomic_store_explicit(&pr_slots[slot].owner, 0, memory_order_release);
}

int pr_fault_locate(const void *addr, pr_fault_report *out) {
    if (out) memset(out, 0, sizeof *out);
    if (out) out->slot = -1;
    if (addr == 0) return 0;
    for (int i = 0; i < PR_FAULT_SLOTS; i++) {
        const pr_stack *owner =
            atomic_load_explicit(&pr_slots[i].owner, memory_order_acquire);
        if (owner == 0) continue;
        char *end = atomic_load_explicit(&pr_slots[i].end, memory_order_acquire);
        uintptr_t a = (uintptr_t)addr;
        if (a < (uintptr_t)end || a >= (uintptr_t)end + PR_GUARD_BYTES) continue;
        if (out) {
            out->hit = 1;
            out->slot = i;
            out->past_end = (ptrdiff_t)(a - (uintptr_t)end);
            out->guard_left = PR_GUARD_BYTES - (size_t)(a - (uintptr_t)end);
            out->usable = atomic_load_explicit(&pr_slots[i].usable, memory_order_relaxed);
            out->used = (size_t)(owner->top - owner->base);
        }
        return 1;
    }
    return 0;
}

/* Local, signal-safe integer formatting (no stdio). */
static size_t pr_put_str(char *b, size_t o, size_t cap, const char *s) {
    while (*s && o + 1 < cap) b[o++] = *s++;
    return o;
}
static size_t pr_put_u64(char *b, size_t o, size_t cap, unsigned long long v) {
    char t[24];
    size_t n = 0;
    do { t[n++] = (char)('0' + (int)(v % 10ull)); v /= 10ull; } while (v);
    while (n && o + 1 < cap) b[o++] = t[--n];
    return o;
}
static size_t pr_put_i64(char *b, size_t o, size_t cap, long long v) {
    if (v < 0) { if (o + 1 < cap) b[o++] = '-'; return pr_put_u64(b, o, cap, (unsigned long long)(-(v + 1)) + 1ull); }
    return pr_put_u64(b, o, cap, (unsigned long long)v);
}

int pr_fault_report_text(const pr_fault_report *r, char *buf, size_t cap) {
    if (r == 0 || buf == 0 || cap < 64) return 0;
    size_t o = 0;
    o = pr_put_str(buf, o, cap, "guard-gap fault: stack '");
    o = pr_put_str(buf, o, cap, pr_fault_name);
    o = pr_put_str(buf, o, cap, "#");
    o = pr_put_i64(buf, o, cap, (long long)r->slot);
    o = pr_put_str(buf, o, cap, "' at +");
    o = pr_put_i64(buf, o, cap, (long long)r->past_end);
    o = pr_put_str(buf, o, cap, " bytes past end (");
    o = pr_put_u64(buf, o, cap, (unsigned long long)r->guard_left);
    o = pr_put_str(buf, o, cap, " inside the ");
    o = pr_put_u64(buf, o, cap, (unsigned long long)PR_GUARD_BYTES);
    o = pr_put_str(buf, o, cap, "-byte guard), used ");
    o = pr_put_u64(buf, o, cap, (unsigned long long)r->used);
    o = pr_put_str(buf, o, cap, " of ");
    o = pr_put_u64(buf, o, cap, (unsigned long long)r->usable);
    o = pr_put_str(buf, o, cap, " bytes\n");
    if (o + 1 >= cap) return 0;
    buf[o] = '\0';
    return (int)o;
}

static void pr_fault_handler(int sig, siginfo_t *si, void *uc) {
    (void)sig; (void)uc;
    pr_fault_report r;
    if (pr_fault_locate(si ? si->si_addr : 0, &r) && pr_diag_on) {
        char line[192];
        int n = pr_fault_report_text(&r, line, sizeof line);
        if (n > 0) (void)!write(2, line, (size_t)n);
    }
    /* Restore the default disposition and return: the faulting instruction
       re-executes and the process dies with the genuine SIGSEGV. */
    signal(SIGSEGV, SIG_DFL);
}

int pr_fault_diag_thread_install(void) {
    if (pr_alt_mem == 0) {
        pr_alt_mem = malloc(PR_FAULT_ALTSTACK_BYTES);
        if (pr_alt_mem == 0) return -1;
    }
    stack_t ss;
    ss.ss_sp = pr_alt_mem;
    ss.ss_size = PR_FAULT_ALTSTACK_BYTES;
    ss.ss_flags = 0;
    return sigaltstack(&ss, 0) == 0 ? 0 : -1;
}

int pr_fault_diag_enable(const char *name) {
    if (name && *name) {
        size_t i = 0;
        for (; i + 1 < PR_FAULT_NAME_MAX && name[i]; i++) pr_fault_name[i] = name[i];
        pr_fault_name[i] = '\0';
    }
    if (pr_fault_diag_thread_install() != 0) return -1;
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = pr_fault_handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_NODEFER;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGSEGV, &sa, 0) != 0) return -1;
    atomic_store(&pr_diag_on, 1);
    return 0;
}

void pr_fault_diag_disable(void) {
    atomic_store(&pr_diag_on, 0);
    signal(SIGSEGV, SIG_DFL);
}

int pr_fault_diag_enabled(void) { return atomic_load(&pr_diag_on); }

/* ── The one growable value (MEMORY_MODEL_V0 pillar P1) ───────────────────── */

/* A pr_restore below a live growable value's watermark abandons it. */
static void pr_grow_reap(pr_stack *s) {
    if (s->grow != 0 && s->top <= s->grow_wm) {
        s->grow = 0;
        s->grow_wm = 0;
        s->grow_cap = 0;
    }
}

char *pr_grow_open(pr_stack *s, size_t cap) {
    if (s == 0 || s->base == 0 || s->top == 0) return 0;
    pr_grow_reap(s);
    if (s->grow != 0) return 0;                 /* one growable value per stack */
    if (s->top < s->base || s->top > s->end) return 0;
    size_t align = pr_align_of(s);
    size_t need;
    if (!pr_round_up(cap, align, &need)) return 0;
    size_t avail = (size_t)(s->end - s->top);
    size_t mis = (size_t)((uintptr_t)s->top & (align - 1));
    size_t pad = mis ? (size_t)(align - mis) : 0;
    if (pad > avail || need > avail - pad) return 0;
    char *g = s->top + pad;
    s->grow = g;
    s->grow_wm = s->top;
    s->grow_cap = need;
    s->top = g + need;
    if (s->top > s->hiwater) s->hiwater = s->top;
    return g;
}

char *pr_grow_to(pr_stack *s, char *g, size_t len) {
    if (s == 0 || g == 0) return 0;
    pr_grow_reap(s);
    if (s->grow != g) return 0;
    /* the value must still be top-most: nothing may be pushed after it */
    if (s->top != g + s->grow_cap) return 0;
    size_t align = pr_align_of(s);
    size_t cap;
    if (!pr_round_up(len, align, &cap)) return 0;
    if ((size_t)(s->end - g) < cap) return 0;
    /* in place: the address does not change, so every reference stays valid */
    s->grow_cap = cap;
    s->top = g + cap;
    if (s->top > s->hiwater) s->hiwater = s->top;
    return g;
}

void pr_grow_close(pr_stack *s, char *g) {
    if (s == 0 || g == 0) return;
    pr_grow_reap(s);
    if (s->grow != g) return;
    s->top = s->grow_wm;      /* reclaim the whole value and its slack */
    s->grow = 0;
    s->grow_wm = 0;
    s->grow_cap = 0;
}

/* ── Page reclaim above `top` (Phase 4) ───────────────────────────────────── */

size_t pr_reclaim(pr_stack *s) {
    if (s == 0 || s->base == 0 || s->top == 0) return 0;
    if (s->top < s->base || s->top > s->end) return 0;
    size_t page = pr_page_size();
    /* first whole page strictly above the watermark */
    uintptr_t t = (uintptr_t)s->top;
    uintptr_t first = (t + page - 1) & ~(uintptr_t)(page - 1);
    if (first < t) return 0;                     /* wrap */
    if (first >= (uintptr_t)s->end) return 0;    /* nothing whole-page left */
    size_t len = (size_t)((uintptr_t)s->end - first);
    len &= ~(page - 1);
    if (len == 0) return 0;
    /* Best-effort: MADV_DONTNEED returns the pages to the OS; the range
       stays mapped and re-faults on next touch. Without the advice define
       there is nothing honest to report. */
#if defined(MADV_DONTNEED)
    if (madvise((void *)first, len, MADV_DONTNEED) != 0) return 0;
#else
    return 0;
#endif
    s->reclaimed += len;
    return len;
}

/* ── TRS recycling (v2 pillar of MEMORY_MODEL_V0) ─────────────────────────── */

/* The advice a mode maps to; 0 when this build cannot honour it. */
static int pr_recycle_advice(pr_recycle_mode mode) {
    switch (mode) {
    case PR_RECYCLE_LAZY:
#if defined(MADV_FREE)
        return MADV_FREE;
#elif defined(MADV_DONTNEED)
        return MADV_DONTNEED;
#else
        return 0;
#endif
    case PR_RECYCLE_NOW:
#if defined(MADV_DONTNEED)
        return MADV_DONTNEED;
#else
        return 0;
#endif
    default:
        return 0;
    }
}

int pr_recycle_available(pr_recycle_mode mode) {
    return pr_recycle_advice(mode) != 0 ? 1 : 0;
}

size_t pr_recycle(pr_stack *s, pr_recycle_mode mode) {
    if (s == 0 || s->base == 0 || s->top == 0) return 0;
    if (s->top < s->base || s->top > s->end) return 0;
    if (s->hiwater < s->top) s->hiwater = s->top;
    int advice = pr_recycle_advice(mode);
    if (advice == 0) return 0;
    size_t page = pr_page_size();
    uintptr_t t = (uintptr_t)s->top;
    uintptr_t h = (uintptr_t)s->hiwater;
    uintptr_t first = (t + page - 1) & ~(uintptr_t)(page - 1); /* first whole page above top */
    uintptr_t last = h & ~(uintptr_t)(page - 1);               /* last whole page boundary below hiwater */
    if (first < t || last <= first) return 0;                  /* wrap, or < one whole page vacated */
    size_t span = (size_t)(last - first);
    if (span < PR_RECYCLE_MIN) return 0;   /* below the threshold: leave it pending */
    if (madvise((void *)first, span, advice) != 0) return 0;
    s->hiwater = s->top;                   /* everything above the watermark is advised */
    s->freed += span;
    return span;
}

size_t pr_restore_recycle(pr_stack *s, char *wm) {
    if (s == 0 || wm == 0) return 0;
    if (s->base == 0 || s->top == 0) return 0;
    if (wm < s->base + s->pad || wm > s->top) return 0;  /* only backwards, never below live data */
    s->top = wm;
    pr_grow_reap(s);
    return pr_recycle(s, PR_RECYCLE_LAZY);
}

/* ── The multi-stack table ────────────────────────────────────────────────── */

int pr_stacks_init(pr_stacks *ts) {
    if (ts == 0) return -1;
    memset(ts, 0, sizeof *ts);
    return 0;
}

int pr_stacks_add_color(pr_stacks *ts, size_t usable, pr_policy policy, size_t align,
                        unsigned color) {
    if (ts == 0) return -1;
    for (int i = 0; i < PR_MAX_STACKS; i++) {
        if (ts->stack[i].base != 0) continue;
        if (pr_stack_init_color(&ts->stack[i], usable, policy, align, color) != 0)
            return -1;
        ts->live++;
        return i;
    }
    return -1; /* table full: a caller-sized N, not a silent grow */
}

int pr_stacks_add(pr_stacks *ts, size_t usable, pr_policy policy) {
    return pr_stacks_add_color(ts, usable, policy, PR_ALIGN, 0);
}

pr_stack *pr_stacks_at(pr_stacks *ts, int i) {
    if (ts == 0 || i < 0 || i >= PR_MAX_STACKS) return 0;
    if (ts->stack[i].base == 0) return 0;
    return &ts->stack[i];
}

void pr_stacks_drop(pr_stacks *ts, int i) {
    if (ts == 0 || i < 0 || i >= PR_MAX_STACKS) return;
    if (ts->stack[i].base == 0) return;
    pr_stack_destroy(&ts->stack[i]);
    if (ts->live > 0) ts->live--;
}

void pr_stacks_destroy(pr_stacks *ts) {
    if (ts == 0) return;
    for (int i = 0; i < PR_MAX_STACKS; i++) {
        if (ts->stack[i].base != 0) pr_stack_destroy(&ts->stack[i]);
    }
    ts->live = 0;
}
