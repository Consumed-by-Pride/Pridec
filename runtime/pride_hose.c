/* Pride HOSE engine — implementation; contract in pride_hose.h.
 *
 * Ported from the pre-boundary runtime/compiler_rt.c (git 3c178de) and
 * trimmed to the 22 symbols effects.pie declares; the fiber quartet lives
 * in runtime/pride_fiber.c. C11 + POSIX, one __thread stack per mechanism.
 */
#define _GNU_SOURCE
#include "pride_hose.h"

#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <ucontext.h>
#include <unistd.h>

#if defined(__x86_64__) || defined(__amd64__)
#define PR_HOSE_X86_64 1
#else
#define PR_HOSE_X86_64 0
#endif

int pr_hose_effects_supported(void) { return PR_HOSE_X86_64; }

/* Report a fatal protocol error on fd 2 and die with SIGABRT (exit 134). */
#include <signal.h>
static void hose_fatal(const char *msg) {
    static const char pfx[] = "pride hose: ";
    (void)!write(2, pfx, sizeof pfx - 1);
    (void)!write(2, msg, strlen(msg));
    (void)!write(2, "\n", 1);
    abort();
}

/* ── §4a  Snapshot-based delimited effects ──────────────────────────────────
 *
 * The generated `handle` code is inline in one C/asm frame: dispatch, the
 * computation and the arms are basic blocks of one function. When the
 * computation performs, the arm must run at the handle's dispatch point, so
 * the live stack region is snapshotted to the heap and the handler site is
 * re-entered through a getcontext double return. See pride_hose.h. */

#define PR_SNAPSHOT_CAP ((size_t)64 << 20) /* sanity ceiling for one snapshot */

typedef struct hose_handler_frame {
    uint64_t frame_id;
    uint64_t ops[PR_HOSE_MAX_OPS]; /* handled dispatch tokens (op_id + 1) */
    uint64_t nops;
    uint64_t arm_args[PR_HOSE_MAX_OP_ARGS];
    ucontext_t dispatch_ctx; /* the handle site's context (double return) */
    ucontext_t perform_ctx;  /* the suspended computation */
    ucontext_t restore_ctx;  /* the restore trampoline's context */
    char *scratch;           /* trampoline stack (PR_HOSE_SCRATCH_BYTES) */
    char *stack_lo;          /* low end of the suspended stack region */
    char *frame_top;         /* caller SP at push time: high bound */
    void *saved;             /* heap copy of [stack_lo, frame_top) */
    size_t saved_size;
    char *frame_snap;        /* push-time frame repair snapshot */
    char *frame_snap_lo;
    size_t frame_snap_size;
    ucontext_t dispatch_tramp_ctx;
    void *resume_val;
    uint64_t perform_op_id;
    struct hose_handler_frame *prev_dispatched;
    int reentered;
    int resume_used;
} hose_handler_frame;

static __thread hose_handler_frame hose_stack[PR_HOSE_HANDLER_MAX];
static __thread int hose_top = -1;
static __thread hose_handler_frame *hose_dispatched;

/* The [start, end) of the VM mapping containing the live SP. Snapshots are
 * clamped to it: reading below the lazily grown stack start or above its end
 * would fault rather than grow, and the snapshot bounds are not SP-driven. */
static void hose_stack_vma_bounds(char *addr, char *sp_now, char **out_lo,
                                  char **out_hi) {
    uintptr_t sp = (uintptr_t)sp_now;
    uintptr_t start = (uintptr_t)addr, end = UINTPTR_MAX;
    FILE *fp = fopen("/proc/self/maps", "r");
    if (fp != NULL) {
        char line[512];
        uintptr_t best_above = UINTPTR_MAX;
        while (fgets(line, (int)sizeof line, fp) != NULL) {
            uintptr_t lo = 0, hi = 0;
            if (sscanf(line, "%lx-%lx", &lo, &hi) != 2) continue;
            if (sp >= lo && sp < hi) { start = lo; end = hi; break; }
            if (lo > sp && lo < best_above) best_above = lo;
        }
        fclose(fp);
        if (end == UINTPTR_MAX && best_above != UINTPTR_MAX) start = best_above;
    }
    if (start < (uintptr_t)addr) start = (uintptr_t)addr;
    *out_lo = (char *)start;
    *out_hi = (char *)end;
}

/* Leak-proof snapshot region: [sp - 4096 clamped to the VMA, frame_top). */
static void hose_region(hose_handler_frame *f, char **lo_out,
                        char **hi_out) {
    char *lo;
    __asm__ volatile("mov %%rsp, %0" : "=r"(lo));
    lo -= 4096;
    char *hi = f->frame_top;
    char *vlo, *vhi;
    hose_stack_vma_bounds(lo, lo, &vlo, &vhi);
    if (lo < vlo) lo = vlo;
    if (hi > vhi) hi = vhi;
    if (hi <= lo) hose_fatal("corrupt handler frame (bad stack bounds)");
    *lo_out = lo;
    *hi_out = hi;
}

static void hose_pop_top(void) {
    if (hose_top < 0) return;
    hose_handler_frame *f = &hose_stack[hose_top];
    free(f->scratch);
    f->scratch = NULL;
    free(f->saved);
    f->saved = NULL;
    f->saved_size = 0;
    free(f->frame_snap);
    f->frame_snap = NULL;
    f->frame_snap_size = 0;
    if (hose_dispatched == f) hose_dispatched = NULL;
    hose_top--;
}

#if PR_HOSE_X86_64
__attribute__((noinline, optimize("no-omit-frame-pointer")))
uintptr_t __pride_push_handler(uint64_t frame_id, uint64_t nops, ...) {
    if (hose_top + 1 >= PR_HOSE_HANDLER_MAX)
        hose_fatal("effect handler stack overflow (too many nested handlers)");
    if (nops > PR_HOSE_MAX_OPS)
        hose_fatal("effect handler has too many arms");
    hose_top++;
    hose_handler_frame *f = &hose_stack[hose_top];
    memset(f, 0, sizeof *f);
    f->frame_id = frame_id;
    f->nops = nops;
    va_list ap;
    va_start(ap, nops);
    for (uint64_t i = 0; i < nops; i++) f->ops[i] = va_arg(ap, uint64_t);
    va_end(ap);

    f->scratch = (char *)malloc(PR_HOSE_SCRATCH_BYTES);
    if (f->scratch == NULL) hose_fatal("failed to allocate handler scratch stack");

    /* The caller's SP at the push call: every frame the computation makes
       sits strictly below it, so the snapshot ends exactly here. */
    f->frame_top = (char *)__builtin_frame_address(0) + 16;

    /* Frame-repair snapshot of [sp - 4096, caller SP): when perform later
       re-enters the dispatch context, the stack region holding push_handler's
       frame has been reused by the computation's frames; the dispatch
       trampoline restores these bytes first so the second return lands on an
       intact frame. The high bound excludes the caller's own locals. */
    {
        char *lo, *hi = f->frame_top;
        __asm__ volatile("mov %%rsp, %0" : "=r"(lo));
        lo -= 4096;
        char *vlo, *vhi;
        hose_stack_vma_bounds(lo, lo, &vlo, &vhi);
        if (lo < vlo) lo = vlo;
        if (hi <= lo) hose_fatal("corrupt handler frame (bad repair bounds)");
        f->frame_snap_lo = lo;
        f->frame_snap_size = (size_t)(hi - lo);
        f->frame_snap = (char *)malloc(f->frame_snap_size);
        if (f->frame_snap == NULL) hose_fatal("failed to allocate frame repair snapshot");
        memcpy(f->frame_snap, lo, f->frame_snap_size);
    }

    getcontext(&f->dispatch_ctx);
    if (!f->reentered) {
        f->reentered = 1;
        return 0; /* first entry: run the computation */
    }
    /* Re-entered via __pride_perform: op_id + 1 selects the arm. */
    return (uintptr_t)(f->perform_op_id + 1);
}
#else
uintptr_t __pride_push_handler(uint64_t frame_id, uint64_t nops, ...) {
    (void)frame_id; (void)nops;
    hose_fatal("effects need the x86-64 snapshot engine");
    return 0;
}
#endif

void __pride_pop_handler(void) {
    if (hose_top < 0) return;
    if (hose_dispatched == NULL) {
        hose_pop_top();
        return;
    }
    /* An arm finished without resuming: unwind every frame down to and
       including the one that dispatched it. */
    while (hose_top >= 0) {
        hose_handler_frame *f = &hose_stack[hose_top];
        bool dispatched = (f == hose_dispatched);
        hose_pop_top();
        if (dispatched) break;
    }
}

void __pride_complete(void) { hose_pop_top(); }

static bool hose_in_arm_chain(hose_handler_frame *f) {
    for (hose_handler_frame *d = hose_dispatched; d != NULL;
         d = d->prev_dispatched) {
        if (d == f) return true;
    }
    return false;
}

#if PR_HOSE_X86_64
static void hose_dispatch_tramp(uint32_t hi, uint32_t lo) {
    uintptr_t raw = ((uintptr_t)hi << 32) | (uintptr_t)lo;
    hose_handler_frame *f = (hose_handler_frame *)raw;
    memcpy(f->frame_snap_lo, f->frame_snap, f->frame_snap_size);
    setcontext(&f->dispatch_ctx);
    hose_fatal("failed to re-enter handler dispatch");
}

static void hose_restore_tramp(uint32_t hi, uint32_t lo) {
    uintptr_t raw = ((uintptr_t)hi << 32) | (uintptr_t)lo;
    hose_handler_frame *f = (hose_handler_frame *)raw;
    memcpy(f->stack_lo, f->saved, f->saved_size);
    setcontext(&f->perform_ctx);
    hose_fatal("failed to restore suspended computation");
}

void *__pride_perform(uint64_t op_id, uint64_t nargs, ...) {
    hose_handler_frame *f = NULL;
    for (int i = hose_top; i >= 0; i--) {
        hose_handler_frame *cand = &hose_stack[i];
        if (hose_in_arm_chain(cand)) continue; /* deep-handler: its prompt is dissolved */
        for (uint64_t k = 0; k < cand->nops; k++) {
            if (cand->ops[k] == op_id + 1) { f = cand; break; }
        }
        if (f != NULL) break;
    }
    if (f == NULL) {
        char buf[128];
        snprintf(buf, sizeof buf, "unhandled effect operation (op_id=%llu)",
                 (unsigned long long)op_id);
        hose_fatal(buf);
    }
    if (nargs > PR_HOSE_MAX_OP_ARGS)
        hose_fatal("effect operation has too many arguments");
    va_list ap;
    va_start(ap, nargs);
    for (uint64_t i = 0; i < nargs; i++) f->arm_args[i] = va_arg(ap, uint64_t);
    va_end(ap);
    f->resume_val = NULL;
    f->resume_used = 0;

    char *lo, *hi;
    hose_region(f, &lo, &hi);
    size_t size = (size_t)(hi - lo);
    if (size > PR_SNAPSHOT_CAP)
        hose_fatal("suspended stack too large to snapshot (>64 MB)");
    free(f->saved);
    f->saved = malloc(size);
    if (f->saved == NULL) hose_fatal("failed to allocate continuation snapshot");
    f->saved_size = size;
    f->stack_lo = lo;
    memcpy(f->saved, lo, size);

    /* The dispatch pointer behaves like a stack: an arm may itself perform
       (to an outer handler); the save must live in the frame struct because
       this activation is inside the snapshotted region. */
    f->prev_dispatched = hose_dispatched;
    f->perform_op_id = op_id;
    hose_dispatched = f;

    getcontext(&f->dispatch_tramp_ctx);
    f->dispatch_tramp_ctx.uc_stack.ss_sp = f->scratch;
    f->dispatch_tramp_ctx.uc_stack.ss_size = PR_HOSE_SCRATCH_BYTES;
    f->dispatch_tramp_ctx.uc_link = NULL;
    {
        uintptr_t raw = (uintptr_t)f;
        makecontext(&f->dispatch_tramp_ctx, (void (*)(void))hose_dispatch_tramp, 2,
                    (uint32_t)(raw >> 32), (uint32_t)(raw & 0xFFFFFFFFu));
    }
    swapcontext(&f->perform_ctx, &f->dispatch_tramp_ctx);

    /* Resumed: the restore trampoline copied the snapshot back and switched
       here; hand the resume value back to the computation. */
    hose_dispatched = f->prev_dispatched;
    free(f->saved);
    f->saved = NULL;
    f->saved_size = 0;
    return f->resume_val;
}

void *__pride_resume(void *val) {
    hose_handler_frame *f = hose_dispatched;
    if (f == NULL || hose_top < 0) hose_fatal("resume called outside of a handler arm");
    if (f->saved == NULL) hose_fatal("resume called with no suspended computation");
    if (f->resume_used) hose_fatal("effect continuation resumed twice (continuations are one-shot)");
    f->resume_used = 1;
    f->resume_val = val;

    getcontext(&f->restore_ctx);
    f->restore_ctx.uc_stack.ss_sp = f->scratch;
    f->restore_ctx.uc_stack.ss_size = PR_HOSE_SCRATCH_BYTES;
    f->restore_ctx.uc_link = NULL;
    uintptr_t raw = (uintptr_t)f;
    makecontext(&f->restore_ctx, (void (*)(void))hose_restore_tramp, 2,
                (uint32_t)(raw >> 32), (uint32_t)(raw & 0xFFFFFFFFu));
    setcontext(&f->restore_ctx);
    hose_fatal("resume trampoline failed");
    return NULL;
}
#else
void *__pride_perform(uint64_t op_id, uint64_t nargs, ...) {
    (void)op_id; (void)nargs;
    hose_fatal("effects need the x86-64 snapshot engine");
    return NULL;
}
void *__pride_resume(void *val) {
    (void)val;
    hose_fatal("effects need the x86-64 snapshot engine");
    return NULL;
}
#endif

uint64_t __pride_get_arm_arg(uint64_t idx) {
    hose_handler_frame *f = hose_dispatched;
    if (f == NULL) hose_fatal("arm argument read outside of a handler arm");
    if (idx >= PR_HOSE_MAX_OP_ARGS) hose_fatal("arm argument index out of range");
    return f->arm_args[idx];
}

/* ── §4c  Prompt markers ──────────────────────────────────────────────────── */

typedef struct hose_prompt {
    uint64_t prompt_id;
    int active;
} hose_prompt;

static __thread hose_prompt hose_prompts[PR_HOSE_PROMPT_MAX];
static __thread int hose_prompt_top = -1;

/* Deactivate local-environment bindings scoped to a prompt being unwound. */
static void hose_locals_unwind(uint64_t prompt_id);

uint64_t __pride_prompt_install(uint64_t prompt_id) {
    if (hose_prompt_top + 1 >= PR_HOSE_PROMPT_MAX)
        hose_fatal("untyped prompt stack overflow");
    hose_prompt_top++;
    hose_prompts[hose_prompt_top].prompt_id = prompt_id;
    hose_prompts[hose_prompt_top].active = 1;
    return prompt_id;
}

void __pride_prompt_unwind(uint64_t prompt_id) {
    while (hose_prompt_top >= 0) {
        uint64_t id = hose_prompts[hose_prompt_top].prompt_id;
        hose_prompts[hose_prompt_top].active = 0;
        hose_prompt_top--;
        if (id == prompt_id) break;
    }
    hose_locals_unwind(prompt_id);
}

int __pride_is_in_scope(uint64_t prompt_id) {
    for (int i = hose_prompt_top; i >= 0; i--) {
        if (hose_prompts[i].active && hose_prompts[i].prompt_id == prompt_id)
            return 1;
    }
    return 0;
}

/* ── §4d  Two-part functorial continuations (k_in / k_out) ────────────────── */

typedef struct hose_continuation {
    void *k_in;
    size_t k_in_size;
    void *k_out;
    size_t k_out_size;
    uint64_t prompt_id;
} hose_continuation;

void *__pride_scoped_yield_in(uint64_t prompt_id, uint64_t op_id, void *val) {
    if (!__pride_is_in_scope(prompt_id))
        hose_fatal("scoped_yield_in: target prompt is not in scope");
    return __pride_perform(op_id, 1, (uint64_t)(uintptr_t)val);
}

void *__pride_scoped_yield_out(uint64_t prompt_id, uint64_t op_id, void *val) {
    if (!__pride_is_in_scope(prompt_id))
        hose_fatal("scoped_yield_out: target prompt is not in scope");
    return __pride_perform(op_id, 1, (uint64_t)(uintptr_t)val);
}

void *__pride_split_cont(void *k_frame) {
    hose_handler_frame *f = (hose_handler_frame *)k_frame;
    if (f == NULL) f = hose_dispatched;
    hose_continuation *c = (hose_continuation *)calloc(1, sizeof *c);
    if (c == NULL) hose_fatal("split_cont: OOM");
    if (f != NULL && f->saved != NULL && f->saved_size > 0) {
        size_t half = f->saved_size / 2;
        c->k_in_size = half;
        c->k_out_size = f->saved_size - half;
        c->k_in = malloc(c->k_in_size > 0 ? c->k_in_size : 1);
        c->k_out = malloc(c->k_out_size > 0 ? c->k_out_size : 1);
        if (c->k_in == NULL || c->k_out == NULL) hose_fatal("split_cont: OOM");
        if (c->k_in_size > 0) memcpy(c->k_in, f->saved, c->k_in_size);
        if (c->k_out_size > 0)
            memcpy(c->k_out, (char *)f->saved + half, c->k_out_size);
        c->prompt_id = f->frame_id;
    }
    return c;
}

void *__pride_fuse_cont(void *cont) {
    hose_continuation *c = (hose_continuation *)cont;
    if (c == NULL) return NULL;
    size_t total = c->k_in_size + c->k_out_size;
    void *fused = malloc(total > 0 ? total : 1);
    if (fused == NULL) hose_fatal("fuse_cont: OOM");
    if (c->k_in != NULL && c->k_in_size > 0) memcpy(fused, c->k_in, c->k_in_size);
    if (c->k_out != NULL && c->k_out_size > 0)
        memcpy((char *)fused + c->k_in_size, c->k_out, c->k_out_size);
    return fused;
}

/* ── §4e  Dynamic-winding ─────────────────────────────────────────────────── */

typedef struct hose_wind {
    void (*on_enter)(void *);
    void (*on_exit)(void *);
    void *env;
    uint64_t prompt_id;
    int active;
} hose_wind;

static __thread hose_wind hose_winds[PR_HOSE_WIND_MAX];
static __thread int hose_wind_top = -1;

void __pride_dynamic_wind_push(uint64_t prompt_id, void (*on_enter)(void *),
                               void (*on_exit)(void *), void *env) {
    if (hose_wind_top + 1 >= PR_HOSE_WIND_MAX)
        hose_fatal("dynamic wind stack overflow");
    hose_wind_top++;
    hose_winds[hose_wind_top].prompt_id = prompt_id;
    hose_winds[hose_wind_top].on_enter = on_enter;
    hose_winds[hose_wind_top].on_exit = on_exit;
    hose_winds[hose_wind_top].env = env;
    hose_winds[hose_wind_top].active = 1;
}

void __pride_dynamic_wind_pop(uint64_t prompt_id) {
    while (hose_wind_top >= 0) {
        hose_wind *w = &hose_winds[hose_wind_top];
        uint64_t id = w->prompt_id;
        w->active = 0;
        hose_wind_top--;
        if (id == prompt_id) break;
    }
}

void __pride_dynamic_wind_enter(uint64_t prompt_id) {
    for (int i = 0; i <= hose_wind_top; i++) {
        hose_wind *w = &hose_winds[i];
        if (w->active && w->prompt_id == prompt_id && w->on_enter != NULL)
            w->on_enter(w->env);
    }
}

void __pride_dynamic_wind_exit(uint64_t prompt_id) {
    for (int i = hose_wind_top; i >= 0; i--) {
        hose_wind *w = &hose_winds[i];
        if (w->active && w->prompt_id == prompt_id && w->on_exit != NULL)
            w->on_exit(w->env);
    }
}

/* ── §4f  Reader / local environment ──────────────────────────────────────── */

typedef struct hose_local {
    uint64_t key_id;
    void *value_ptr;
    uint64_t prompt_id;
    int active;
} hose_local;

static __thread hose_local hose_locals[PR_HOSE_LOCAL_MAX];
static __thread int hose_local_top = -1;

static void hose_locals_unwind(uint64_t prompt_id) {
    for (int i = hose_local_top; i >= 0; i--) {
        if (hose_locals[i].active && hose_locals[i].prompt_id == prompt_id)
            hose_locals[i].active = 0;
    }
}

uint64_t __pride_local_bind(uint64_t key_id, void *value_ptr, uint64_t prompt_id) {
    if (hose_local_top + 1 >= PR_HOSE_LOCAL_MAX)
        hose_fatal("local environment stack overflow");
    hose_local_top++;
    hose_locals[hose_local_top].key_id = key_id;
    hose_locals[hose_local_top].value_ptr = value_ptr;
    hose_locals[hose_local_top].prompt_id = prompt_id;
    hose_locals[hose_local_top].active = 1;
    return key_id;
}

void *__pride_local_get(uint64_t key_id) {
    for (int i = hose_local_top; i >= 0; i--) {
        if (hose_locals[i].active && hose_locals[i].key_id == key_id)
            return hose_locals[i].value_ptr;
    }
    return NULL;
}

/* ── §4g  Effect-row evidence ─────────────────────────────────────────────── */

typedef struct hose_evidence {
    uint64_t op_tag;
    void *handler_frame;
    int active;
} hose_evidence;

static __thread hose_evidence hose_ev[PR_HOSE_EVIDENCE_MAX];
static __thread int hose_ev_top = -1;

typedef struct hose_evidence_cont {
    uint64_t op_tag;
    void *handler_frame;
    void *arg;
    int used;
} hose_evidence_cont;

uint64_t __pride_evidence_push(uint64_t op_tag, void *handler_frame) {
    if (hose_ev_top + 1 >= PR_HOSE_EVIDENCE_MAX)
        hose_fatal("evidence vector overflow");
    hose_ev_top++;
    hose_ev[hose_ev_top].op_tag = op_tag;
    hose_ev[hose_ev_top].handler_frame = handler_frame;
    hose_ev[hose_ev_top].active = 1;
    return (uint64_t)hose_ev_top;
}

void __pride_evidence_pop(uint64_t idx) {
    while (hose_ev_top >= 0) {
        int i = hose_ev_top;
        hose_ev[i].active = 0;
        hose_ev_top--;
        if ((uint64_t)i == idx) break;
    }
}

void *__pride_perform_evidence(uint64_t op_tag, void *arg) {
    hose_evidence *hit = NULL;
    for (int i = hose_ev_top; i >= 0; i--) {
        if (hose_ev[i].active && hose_ev[i].op_tag == op_tag) {
            hit = &hose_ev[i];
            break;
        }
    }
    if (hit == NULL) hose_fatal("unhandled effect operation in evidence lookup");
    hose_evidence_cont *c = (hose_evidence_cont *)calloc(1, sizeof *c);
    if (c == NULL) hose_fatal("perform_evidence: OOM");
    c->op_tag = op_tag;
    c->handler_frame = hit->handler_frame;
    c->arg = arg;
    c->used = 0;
    return c;
}

void *__pride_resume_evidence(void *cont, void *val) {
    hose_evidence_cont *c = (hose_evidence_cont *)cont;
    if (c == NULL || c->used)
        hose_fatal("resume_evidence: continuation already used or null");
    c->used = 1;
    return val;
}
