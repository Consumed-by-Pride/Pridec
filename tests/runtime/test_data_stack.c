/* P1 substrate tests: correctness (checksums vs a malloc reference),
 * watermark restore, guard-gap overflow, huge-page activation, and the
 * fault-count mechanism that makes B2 win. C11, no framework. */
#define _GNU_SOURCE
#include "../runtime/pride_rt.h"

#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int failures;

#define CHECK(cond, name)                                                     \
    do {                                                                      \
        if (cond) printf("ok   %s\n", name);                                  \
        else { printf("FAIL %s\n", name); failures++; }                       \
    } while (0)

/* ---- 1. bump allocation matches a malloc reference (checksums) ---- */
static void test_checksum(void) {
    pr_stack s;
    if (pr_stack_init(&s, 4 << 20, PR_POLICY_B2)) {
        CHECK(0, "checksum: init");
        return;
    }
    size_t n = 100000;
    unsigned char *ref = malloc(n);
    unsigned long sum_ref = 0, sum_rt = 0;
    for (size_t i = 0; i < n; i++) ref[i] = (unsigned char)(i * 131 + 7);
    for (size_t i = 0; i < n; i++) {
        unsigned char *p = pr_alloc(&s, 1);
        *p = ref[i];
        sum_ref += ref[i];
        sum_rt += *p;
    }
    CHECK(sum_ref == sum_rt, "checksum: runtime stream equals reference");
    char *wm = pr_save(&s);
    void *q = pr_alloc(&s, 1024);
    CHECK(q != NULL && (char *)q == wm, "checksum: alloc sits at watermark");
    pr_restore(&s, wm);
    CHECK(pr_save(&s) == wm, "checksum: restore returns to watermark");
    void *q2 = pr_alloc(&s, 1024);
    CHECK(q2 == q, "checksum: re-alloc after restore reuses the slot");
    free(ref);
    pr_stack_destroy(&s);
}

/* ---- 2. checked alloc refuses when full ---- */
static void test_full(void) {
    pr_stack s;
    if (pr_stack_init(&s, 4096, PR_POLICY_B2)) {
        CHECK(0, "full: init");
        return;
    }
    CHECK(pr_alloc(&s, 4096) != NULL, "full: exact fit allowed");
    CHECK(pr_alloc(&s, 16) == NULL, "full: next alloc refused");
    pr_stack_destroy(&s);
}

/* ---- 3. writing into the guard gap faults ---- */
static void test_overflow(void) {
    pid_t pid = fork();
    if (pid == 0) {
        pr_stack s;
        if (pr_stack_init(&s, 1 << 20, PR_POLICY_B2)) _exit(2);
        volatile char *p = (volatile char *)s.end; /* first guard byte */
        *p = 1;                                     /* must SIGSEGV */
        _exit(3);                                   /* survived: fail */
    }
    int st = 0;
    waitpid(pid, &st, 0);
    CHECK(WIFSIGNALED(st) && WTERMSIG(st) == SIGSEGV,
          "overflow: guard gap raises SIGSEGV");
}

/* ---- helpers for policy probes ---- */
static int thp_madvise_enabled(void) {
    FILE *f = fopen("/sys/kernel/mm/transparent_hugepage/enabled", "r");
    if (!f) return 0;
    char buf[128] = {0};
    size_t r = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    (void)r;
    return strstr(buf, "[madvise]") != NULL || strstr(buf, "[always]") != NULL;
}

/* AnonHugePages (kB) of the VMA containing addr, or -1 if unreadable. */
static long anon_huge_kb(void *addr) {
    FILE *f = fopen("/proc/self/smaps", "r");
    if (!f) return -1;
    char line[256];
    unsigned long target = (unsigned long)addr;
    int in_region = 0;
    long kb = -1;
    while (fgets(line, sizeof line, f)) {
        unsigned long a, b;
        if (sscanf(line, "%lx-%lx", &a, &b) == 2) {
            in_region = target >= a && target < b;
            continue;
        }
        if (in_region && sscanf(line, "AnonHugePages: %ld kB", &kb) == 1)
            break;
    }
    fclose(f);
    return kb;
}

static long touch_faults(char *p, size_t bytes) {
    struct rusage ru0, ru1;
    getrusage(RUSAGE_SELF, &ru0);
    for (size_t i = 0; i < bytes; i += 4096) p[i] = 1;
    p[bytes - 1] = 1;
    getrusage(RUSAGE_SELF, &ru1);
    return ru1.ru_minflt - ru0.ru_minflt;
}

static double touch_ms(char *p, size_t bytes) {
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    for (size_t i = 0; i < bytes; i += 4096) p[i] = 2;
    clock_gettime(CLOCK_MONOTONIC, &t1);
    return (t1.tv_sec - t0.tv_sec) * 1e3 + (t1.tv_nsec - t0.tv_nsec) / 1e6;
}

/* ---- 4. B2 engages huge pages; stock does not ---- */
static void test_hugepages(void) {
    if (!pr_has_thp_advice() || !thp_madvise_enabled()) {
        printf("skip hugepages: THP is not madvise/always on this kernel\n");
        return;
    }
    const size_t sz = 8 << 20;
    pr_stack b2, st;
    if (pr_stack_init(&b2, sz, PR_POLICY_B2) ||
        pr_stack_init(&st, sz, PR_POLICY_STOCK)) {
        CHECK(0, "hugepages: init");
        return;
    }
    memset(b2.base, 1, sz);
    memset(st.base, 1, sz);
    /* madvise splits the VMA at 2 MB: the nursery VMA (base) is expected to
       have no huge pages — probe the huge tier VMA above it. */
    long b2kb = anon_huge_kb(b2.base + (2u << 20) + 4096);
    long stkb = anon_huge_kb(st.base + (2u << 20) + 4096);
    printf("     hugepages: B2 AnonHugePages=%ld kB, stock=%ld kB\n", b2kb,
           stkb);
    CHECK(b2kb >= 2048, "hugepages: B2 region backed by >=2 MB huge pages");
    CHECK(stkb == 0, "hugepages: stock region has no huge pages");
    pr_stack_destroy(&b2);
    pr_stack_destroy(&st);
}

/* ---- 5. mechanism: B2 pays far fewer faults on first touch ---- */
static void test_faults(void) {
    const size_t sz = 16 << 20;
    pr_stack b2, st;
    if (pr_stack_init(&b2, sz, PR_POLICY_B2) ||
        pr_stack_init(&st, sz, PR_POLICY_STOCK)) {
        CHECK(0, "faults: init");
        return;
    }
    long f_st = touch_faults(st.base, sz);
    long f_b2 = touch_faults(b2.base, sz);
    double t_st = touch_ms(st.base, sz);
    double t_b2 = touch_ms(b2.base, sz);
    printf("     faults: stock=%ld b2=%ld   touch ms: stock=%.1f b2=%.1f\n",
           f_st, f_b2, t_st, t_b2);
    CHECK(f_b2 < f_st / 2, "faults: B2 first-touch faults < half of stock");
    pr_stack_destroy(&b2);
    pr_stack_destroy(&st);
}

/* ---- 6. usable is a whole number of pages; zero and bad policy refused ---- */
static void test_init_contract(void) {
    pr_stack s;
    size_t page = (size_t)sysconf(_SC_PAGESIZE);
    if (page == 0) page = 4096;
    static const size_t wants[] = {1, 16, 1000, 4095, 4096, 4097, 4112, 1 << 20};
    int ok = 1;
    for (size_t i = 0; i < sizeof wants / sizeof *wants; i++) {
        if (pr_stack_init(&s, wants[i], PR_POLICY_B2)) { ok = 0; continue; }
        if ((size_t)(s.end - s.base) % page != 0) ok = 0;
        if ((size_t)(s.end - s.base) < wants[i]) ok = 0;
        if (pr_used(&s) != 0 || pr_usable(&s) != (size_t)(s.end - s.base)) ok = 0;
        if (((uintptr_t)s.base & (((size_t)2 << 20) - 1)) != 0) ok = 0;
        pr_stack_destroy(&s);
    }
    CHECK(ok, "init: usable page-rounded, 2MB-aligned, counters agree");
    CHECK(pr_stack_init(&s, 0, PR_POLICY_B2) != 0, "init: usable 0 refused");
    CHECK(pr_stack_init(&s, 4096, (pr_policy)99) != 0, "init: unknown policy refused");
    CHECK(pr_stack_init(NULL, 4096, PR_POLICY_B2) != 0, "init: NULL stack refused");
    CHECK(pr_stack_init(&s, 4096, PR_POLICY_STOCK) == 0 &&
              (size_t)(s.end - s.base) == 4096,
          "init: stock usable page-rounded");
    pr_stack_destroy(&s);
#if defined(MADV_HUGEPAGE) && defined(MADV_NOHUGEPAGE)
    CHECK(pr_has_thp_advice() == 1, "init: THP advice compiled in on this target");
#else
    CHECK(pr_has_thp_advice() == 0, "init: THP advice honestly reported absent");
#endif
}

/* ---- 7. size arithmetic cannot wrap ---- */
static void test_size_overflow(void) {
    pr_stack s;
    CHECK(pr_stack_init(&s, SIZE_MAX, PR_POLICY_B2) != 0, "overflow: usable SIZE_MAX refused");
    CHECK(pr_stack_init(&s, SIZE_MAX - 6, PR_POLICY_B2) != 0, "overflow: usable SIZE_MAX-6 refused");
    CHECK(pr_stack_init(&s, (size_t)-64, PR_POLICY_B2) != 0, "overflow: usable (size_t)-64 refused");
    if (pr_stack_init(&s, 4096, PR_POLICY_B2)) {
        CHECK(0, "overflow: setup");
        return;
    }
    char *t0 = s.top;
    CHECK(pr_alloc(&s, SIZE_MAX) == NULL, "overflow: pr_alloc(SIZE_MAX) refused");
    CHECK(pr_alloc(&s, SIZE_MAX - 15) == NULL, "overflow: pr_alloc(SIZE_MAX-15) refused");
    CHECK(pr_alloc(&s, (size_t)-64) == NULL, "overflow: pr_alloc(-64) refused");
    CHECK(s.top == t0, "overflow: refused alloc does not move top");
    pr_push(&s, 1 << 20); /* skips the 64 KiB guard; alloc must refuse, not wrap */
    CHECK(pr_alloc(&s, 8) == NULL, "overflow: pr_alloc refuses once top is past end");
    pr_stack_destroy(&s);
}

/* ---- 8. alignment holds across mixed push/alloc; failure paths zero *s ---- */
static void test_align_and_reset(void) {
    pr_stack s;
    if (pr_stack_init(&s, 1 << 16, PR_POLICY_B2)) {
        CHECK(0, "align: init");
        return;
    }
    pr_push(&s, 3); /* a non-multiple fast-path bump */
    void *a = pr_alloc(&s, 8);
    CHECK(a != NULL && ((uintptr_t)a & 15) == 0, "align: pr_alloc realigns after pr_push(3)");
    CHECK(pr_used(&s) <= pr_usable(&s), "align: used within usable");
    pr_stack_destroy(&s);

    memset(&s, 0xAB, sizeof s);
    CHECK(pr_stack_init(&s, 1000, PR_POLICY_B2) == 0, "reset: init after poison");
    pr_stack_destroy(&s);
    CHECK(s.base == NULL && s.top == NULL && s.end == NULL, "reset: destroy zeroes the struct");
    pr_stack_destroy(&s); /* second destroy is a no-op */
    pr_stack_destroy(NULL); /* NULL is a no-op */
    CHECK(pr_alloc(&s, 8) == NULL, "reset: alloc on a zeroed stack is refused");

    memset(&s, 0xAB, sizeof s);
    CHECK(pr_stack_init(&s, 0, PR_POLICY_B2) != 0 && s.base == NULL,
          "reset: refused init leaves *s zeroed");
}

/* ---- 9. the guard is exactly PR_GUARD bytes of PROT_NONE ---- */
static void test_guard_shape(void) {
    pr_stack s;
    if (pr_stack_init(&s, 1 << 20, PR_POLICY_B2)) {
        CHECK(0, "guard: init");
        return;
    }
    FILE *f = fopen("/proc/self/maps", "r");
    int rw = 0, np = 0, uncovered = 1, region_found = 0;
    if (!f) {
        printf("skip guard shape: /proc/self/maps is not readable here\n");
        pr_stack_destroy(&s);
        return;
    }
    {
        char line[512];
        unsigned long guard_a = (unsigned long)s.end;
        unsigned long guard_b = guard_a + PR_GUARD_BYTES;
        unsigned long cover = guard_a;
        while (fgets(line, sizeof line, f)) {
            unsigned long a, b;
            char perms[8] = {0};
            if (sscanf(line, "%lx-%lx %7s", &a, &b, perms) != 3) continue;
            if (b <= guard_a || a >= guard_b) continue;
            region_found = 1;
            unsigned long lo = a > guard_a ? a : guard_a;
            unsigned long hi = b < guard_b ? b : guard_b;
            if (strstr(perms, "rw")) rw = 1;
            if (perms[0] == '-' && perms[1] == '-' && perms[2] == '-') np = 1;
            if (lo == cover) cover = hi;
        }
        fclose(f);
        uncovered = (cover != guard_b);
    }
    printf("     guard: bytes=%zu mapped_rw=%d prot_none=%d fully_covered=%d\n",
           (size_t)PR_GUARD_BYTES, rw, np, !uncovered);
    CHECK(region_found && !rw && np && !uncovered,
          "guard: [end, end+PR_GUARD_BYTES) is one PROT_NONE range");
    pr_stack_destroy(&s);
}


/* ---- 10. guard-gap diagnostics: a fault in the gap is reported, status stays 139 ---- */
static void test_fault_diag(void) {
    /* the pure classifier works without enabling the handler */
    pr_stack s;
    if (pr_stack_init(&s, 1 << 20, PR_POLICY_B2)) { CHECK(0, "diag: init"); return; }
    pr_fault_report r;
    CHECK(pr_fault_locate(s.end, &r) == 1 && r.hit && r.past_end == 0 &&
              r.guard_left == PR_GUARD_BYTES,
          "diag: locate(end) reports the first guard byte");
    CHECK(pr_fault_locate(s.end + 4096, &r) == 1 && r.past_end == 4096,
          "diag: locate(end+4096) reports +4096");
    CHECK(pr_fault_locate(s.base, &r) == 0 && r.slot == -1,
          "diag: locate(base) is not in a guard gap");
    CHECK(pr_fault_locate(s.end + PR_GUARD_BYTES, &r) == 0,
          "diag: the byte after the guard is not a hit");
    char line[192];
    pr_fault_report rep = {1, 3, 100, PR_GUARD_BYTES - 100, 2048, 1 << 20};
    int n = pr_fault_report_text(&rep, line, sizeof line);
    CHECK(n > 0 && strstr(line, "#3") && strstr(line, "+100") && strstr(line, "used 2048"),
          "diag: report text names slot, offset and watermark");
    CHECK(pr_fault_report_text(&rep, line, 16) == 0,
          "diag: a too-small buffer is refused, not overflowed");

    /* the handler: catch the report on fd 2, status must remain SIGSEGV */
    int pfd[2];
    if (pipe(pfd) != 0) { CHECK(0, "diag: pipe"); pr_stack_destroy(&s); return; }
    pid_t pid = fork();
    if (pid == 0) {
        close(pfd[0]);
        dup2(pfd[1], 2);
        close(pfd[1]);
        if (pr_fault_diag_enable("ds-test") != 0) _exit(9);
        pr_stack c;
        if (pr_stack_init(&c, 1 << 20, PR_POLICY_B2)) _exit(8);
        pr_push(&c, 4096);
        volatile char *q = (volatile char *)c.end + 1; /* second guard byte */
        *q = 1;
        _exit(3);
    }
    close(pfd[1]);
    char buf[512];
    size_t got = 0;
    ssize_t k;
    while (got + 1 < sizeof buf && (k = read(pfd[0], buf + got, sizeof buf - 1 - got)) > 0)
        got += (size_t)k;
    buf[got] = '\0';
    close(pfd[0]);
    int st = 0;
    waitpid(pid, &st, 0);
    printf("     diag: status=%d signal=%d report=\"%s\"\n",
           WIFEXITED(st) ? WEXITSTATUS(st) : -1,
           WIFSIGNALED(st) ? WTERMSIG(st) : 0, got ? buf : "(empty)");
    CHECK(WIFSIGNALED(st) && WTERMSIG(st) == SIGSEGV,
          "diag: the process still dies by SIGSEGV (139)");
    CHECK(strstr(buf, "guard-gap fault: stack 'ds-test#") != NULL &&
              strstr(buf, "at +1 bytes past end") != NULL &&
              strstr(buf, "used 4096 of 1048576 bytes") != NULL,
          "diag: the report names the stack, offset and occupancy");
    CHECK(pr_fault_diag_enabled() == 0,
          "diag: the parent's handler is untouched by the child's enable");
    pr_stack_destroy(&s);

    /* disabling restores the silent default */
    CHECK(pr_fault_diag_enable(0) == 0 && pr_fault_diag_enabled() == 1,
          "diag: enable installs the handler (name may be NULL)");
    pr_fault_diag_disable();
    CHECK(pr_fault_diag_enabled() == 0,
          "diag: disable clears the flag and restores SIG_DFL");
}

/* ---- 11. a released slot no longer matches, so destroy really unregisters ---- */
static void test_fault_registry_lifecycle(void) {
    pr_stack a, b;
    if (pr_stack_init(&a, 1 << 16, PR_POLICY_B2)) { CHECK(0, "recycle: init a"); return; }
    pr_fault_report r;
    CHECK(pr_fault_locate(a.end, &r) == 1, "recycle: a is registered after init");
    int slot_a = r.slot;
    pr_stack_destroy(&a);
    CHECK(pr_fault_locate((const void *)((uintptr_t)a.end), &r) == 0 ||
              r.slot != slot_a,
          "recycle: a's slot is released by destroy");
    /* a new stack reuses the freed slot */
    if (pr_stack_init(&b, 1 << 16, PR_POLICY_B2)) { CHECK(0, "recycle: init b"); return; }
    CHECK(pr_fault_locate(b.end, &r) == 1, "recycle: b is registered after init");
    pr_stack_destroy(&b);
    /* the registry holds 64 slots; the 65th stack works but is not reported */
    static pr_stack many[PR_FAULT_SLOTS + 1];
    int made = 0;
    for (int i = 0; i <= PR_FAULT_SLOTS; i++) {
        if (pr_stack_init(&many[i], 4096, PR_POLICY_B2) != 0) break;
        made++;
    }
    CHECK(made == PR_FAULT_SLOTS + 1, "recycle: registry full does not stop init");
    if (made == PR_FAULT_SLOTS + 1) {
        int hits = 0;
        for (int i = 0; i <= PR_FAULT_SLOTS; i++)
            hits += pr_fault_locate(many[i].end, &r);
        CHECK(hits == PR_FAULT_SLOTS, "recycle: a full registry reports 64 of 65 stacks");
    }
    for (int i = 0; i < made; i++) pr_stack_destroy(&many[i]);
    CHECK(pr_fault_locate(many[0].end, &r) == 0 || r.hit == 0,
          "recycle: destroying all of them empties the registry");
}


/* ---- 12. alignment parameter: coarser units, refusals, per-stack default ---- */
static void test_align_param(void) {
    static const size_t good[] = {0, 16, 32, 64, 256, 4096};
    int ok = 1;
    for (size_t i = 0; i < sizeof good / sizeof *good; i++) {
        pr_stack s;
        if (pr_stack_init_align(&s, 1 << 16, PR_POLICY_B2, good[i])) { ok = 0; continue; }
        size_t want = good[i] ? good[i] : PR_ALIGN_BYTES;
        if (pr_align(&s) != want) ok = 0;
        pr_push(&s, 3);
        void *a = pr_alloc(&s, 8);
        if (a == NULL || ((uintptr_t)a % want) != 0) ok = 0;
        void *b = pr_alloc(&s, 8);
        if (b == NULL || ((uintptr_t)b % want) != 0) ok = 0;
        pr_stack_destroy(&s);
    }
    CHECK(ok, "align: 16/32/64/256/4096 all honoured by pr_alloc");

    pr_stack s;
    CHECK(pr_stack_init_align(&s, 4096, PR_POLICY_B2, 8) != 0,
          "align: 8 (below PR_ALIGN_BYTES) refused");
    CHECK(pr_stack_init_align(&s, 4096, PR_POLICY_B2, 48) != 0,
          "align: non-power-of-two 48 refused");
    CHECK(pr_stack_init_align(&s, 4096, PR_POLICY_B2, 8192) != 0,
          "align: 8192 (above a page) refused");
    memset(&s, 0xAB, sizeof s);
    CHECK(pr_align(&s) == PR_ALIGN_BYTES,
          "align: pr_align on a poisoned stack reads the default, not the poison");
    CHECK(pr_stack_init(&s, 1 << 12, PR_POLICY_STOCK) == 0 && pr_align(&s) == PR_ALIGN_BYTES,
          "align: the default entry point is PR_ALIGN_BYTES");
    pr_stack_destroy(&s);
}

/* ---- 13. the one growable value: in place, top-only, bounded, reclaimed ---- */
static void test_growable(void) {
    pr_stack s;
    if (pr_stack_init(&s, 1 << 16, PR_POLICY_B2)) { CHECK(0, "grow: init"); return; }
    /* data below the growable value must not move */
    char *before = pr_alloc(&s, 64);
    if (before) memset(before, 0x5A, 64);
    char *wm = pr_save(&s);
    char *g = pr_grow_open(&s, 256);
    CHECK(g != NULL && g == wm, "grow: open returns the watermark and sits on top");
    if (g) {
        for (size_t i = 0; i < 256; i++) g[i] = (char)i;
        char *g2 = pr_grow_to(&s, g, 1024);
        CHECK(g2 == g, "grow: growth is in place (same address, no copy)");
        CHECK(g[0] == 0 && g[255] == (char)255, "grow: contents survived growth");
        char *g3 = pr_grow_to(&s, g, 4096);
        CHECK(g3 == g && g[255] == (char)255, "grow: second growth is in place too");
        char *top_before = s.top;
        CHECK(pr_grow_to(&s, g, 1 << 20) == NULL && s.top == top_before,
              "grow: a request past end is refused and moves nothing");
        CHECK(pr_grow_to(&s, g, (size_t)-64) == NULL,
              "grow: a wrapping length is refused");
        CHECK(pr_grow_to(&s, g + 8, 2048) == NULL,
              "grow: a foreign pointer is refused");
        CHECK(pr_grow_open(&s, 64) == NULL,
              "grow: a second open while one is live is refused");
        char *pushed = pr_push(&s, 16);
        (void)pushed;
        CHECK(pr_grow_to(&s, g, 8192) == NULL,
              "grow: growth after a foreign push is refused (top-only rule)");
        pr_restore(&s, wm);
    }
    pr_restore(&s, wm);
    g = pr_grow_open(&s, 128);
    CHECK(g != NULL, "grow: reopen after restore");
    if (g) {
        char *g2 = pr_grow_to(&s, g, 3000);
        CHECK(g2 == g, "grow: grow to a non-multiple rounds up to the alignment");
        CHECK((pr_used(&s) % pr_align(&s)) == 0, "grow: top stays aligned after growth");
        pr_grow_close(&s, g);
        CHECK(pr_save(&s) == wm, "grow: close reclaims the whole value back to the watermark");
        pr_grow_close(&s, g); /* second close is a no-op */
        CHECK(pr_save(&s) == wm, "grow: closing twice is a no-op");
    }
    CHECK(before[0] == 0x5A && before[63] == 0x5A,
          "grow: data below the growable value is untouched");
    pr_stack_destroy(&s);
}


/* ---- 14. the multi-stack table: add/lookup/drop/reuse/overflow ---- */
static void test_stack_table(void) {
    pr_stacks ts;
    CHECK(pr_stacks_init(&ts) == 0 && ts.live == 0, "table: init is zeroed");
    CHECK(pr_stacks_init(NULL) != 0, "table: NULL refused");
    int a = pr_stacks_add(&ts, 1 << 16, PR_POLICY_B2);
    int b = pr_stacks_add(&ts, 1 << 16, PR_POLICY_STOCK);
    CHECK(a >= 0 && b >= 0 && a != b && ts.live == 2, "table: two stacks get distinct slots");
    CHECK(pr_stacks_at(&ts, a) != NULL && pr_stacks_at(&ts, b) != NULL,
          "table: live slots resolve");
    CHECK(pr_stacks_at(&ts, 31) == NULL && pr_stacks_at(&ts, -1) == NULL &&
              pr_stacks_at(NULL, 0) == NULL,
          "table: empty and out-of-range slots are NULL");
    pr_stack *sa = pr_stacks_at(&ts, a);
    void *p = pr_alloc(sa, 64);
    CHECK(p != NULL && pr_used(sa) == 64 && pr_usable(sa) == (size_t)1 << 16,
          "table: each slot is a working pr_stack");
    pr_stacks_drop(&ts, a);
    CHECK(pr_stacks_at(&ts, a) == NULL && ts.live == 1, "table: drop frees the slot");
    int a2 = pr_stacks_add(&ts, 1 << 16, PR_POLICY_B2);
    CHECK(a2 == a, "table: the freed slot is reused first");
    pr_stacks_drop(&ts, a2);
    pr_stacks_drop(&ts, a2); /* double drop is a no-op */
    CHECK(ts.live == 1, "table: dropping a dead slot does not change live count");

    /* fill the remaining slots; the next add must refuse, not grow silently */
    int made = 1;
    int idx;
    while ((idx = pr_stacks_add(&ts, 4096, PR_POLICY_STOCK)) >= 0) made++;
    CHECK(made == PR_MAX_STACKS, "table: exactly PR_MAX_STACKS stacks fit");
    CHECK(pr_stacks_add(&ts, 4096, PR_POLICY_STOCK) == -1,
          "table: a full table refuses (fixed N)");
    CHECK(ts.live == PR_MAX_STACKS, "table: live count matches the fills");
    pr_stacks_destroy(&ts);
    CHECK(ts.live == 0, "table: destroy releases every stack");
    CHECK(pr_stacks_at(&ts, b) == NULL, "table: slots are empty after destroy");
}

/* ---- 15. cache-color pad: top starts pad bytes up; bad colors refused ---- */
static void test_color_pad(void) {
    int ok = 1;
    for (unsigned c = 0; c < PR_COLOR_MAX; c++) {
        pr_stack s;
        if (pr_stack_init_color(&s, 1 << 16, PR_POLICY_B2, 0, c)) { ok = 0; continue; }
        if (s.pad != (size_t)c * PR_COLOR_STRIDE) ok = 0;
        if ((char *)s.base + s.pad != s.top) ok = 0;
        if (pr_used(&s) != s.pad) ok = 0;
        /* the first allocation lands past the pad and stays aligned */
        void *p = pr_alloc(&s, 8);
        if (p == NULL || ((uintptr_t)p % PR_ALIGN_BYTES) != 0) ok = 0;
        pr_stack_destroy(&s);
    }
    CHECK(ok, "color: every color 0..15 puts top at base + color*64");
    pr_stack s;
    CHECK(pr_stack_init_color(&s, 1 << 16, PR_POLICY_B2, 0, PR_COLOR_MAX) != 0,
          "color: PR_COLOR_MAX is refused");
    CHECK(pr_stack_init_color(&s, 64, PR_POLICY_B2, 0, 2) != 0,
          "color: a pad that consumes the whole region is refused");
    CHECK(pr_stack_init_color(&s, 1 << 16, PR_POLICY_B2, 0, 0) == 0 && s.pad == 0,
          "color: color 0 is the plain stack");
    pr_stack_destroy(&s);
}

/* ---- 16. page reclaim: pages above top go back; the live page stays ---- */
static void test_reclaim(void) {
    size_t page = pr_page_bytes();
    CHECK(page >= 4096 && (page & (page - 1)) == 0, "reclaim: pr_page_bytes is a power of two");
    const size_t sz = 1 << 20;
    pr_stack s;
    if (pr_stack_init(&s, sz, PR_POLICY_STOCK)) { CHECK(0, "reclaim: init"); return; }
    /* touch a good part of the stack so the pages are really backed */
    char *p = pr_alloc(&s, sz / 2);
    if (p == NULL) { CHECK(0, "reclaim: alloc"); pr_stack_destroy(&s); return; }
    memset(p, 1, sz / 2);
    size_t want = pr_usable(&s) - ((size_t)(s.top - s.base) + page - 1) / page * page;
    size_t got = pr_reclaim(&s);
    printf("     reclaim: page=%zu usable=%zu top_off=%zu reclaimed=%zu (expected ~%zu)\n",
           page, pr_usable(&s), (size_t)(s.top - s.base), got, want);
    CHECK(got > 0 && (got % page) == 0, "reclaim: returns a whole number of pages");
    CHECK(got <= pr_usable(&s) - (size_t)(s.top - s.base),
          "reclaim: never reclaims at or below the watermark");
    CHECK(s.reclaimed == got, "reclaim: the total is accumulated");
    /* the watermark page is intact: write at the last live byte */
    s.top[-1] = 7;
    CHECK(s.top[-1] == 7, "reclaim: the page holding top is untouched");
    /* nothing whole-page left after a full stack */
    pr_alloc(&s, pr_usable(&s) - pr_used(&s));
    CHECK(pr_reclaim(&s) == 0, "reclaim: a full stack has nothing to reclaim");
    pr_stack_destroy(&s);
}

/* ---- 17. TRS recycling: lazy page return at scope exit, B2 parity ---- */
static void test_trs_recycle(void) {
    size_t page = pr_page_bytes();
    CHECK(pr_recycle_available(PR_RECYCLE_NOW) == 1,
          "trs: PR_RECYCLE_NOW available (MADV_DONTNEED)");
    printf("     trs: lazy=%d now=%d min=%zu\n",
           pr_recycle_available(PR_RECYCLE_LAZY),
           pr_recycle_available(PR_RECYCLE_NOW), (size_t)PR_RECYCLE_MIN);

    /* a 2 MiB B2 stack: grow a 512 KiB scope, restore-recycle it */
    pr_stack s;
    if (pr_stack_init(&s, 2 << 20, PR_POLICY_B2)) { CHECK(0, "trs: init"); return; }
    CHECK(pr_recycle_pending(&s) == 0, "trs: nothing pending on a fresh stack");
    char *wm0 = pr_save(&s);
    char *big = pr_alloc(&s, 512 << 10);
    if (big == NULL) { CHECK(0, "trs: alloc big"); pr_stack_destroy(&s); return; }
    memset(big, 0x5a, 512 << 10);
    char *top_before = pr_save(&s);
    CHECK(pr_recycle_pending(&s) == 0, "trs: pending is 0 while nothing was restored");

    size_t got = pr_restore_recycle(&s, wm0);
    printf("     trs: recycled=%zu (page=%zu) freed=%zu\n", got, page, s.freed);
    CHECK(pr_save(&s) == wm0, "trs: restore_recycle restores the watermark");
    CHECK(got >= PR_RECYCLE_MIN && (got % page) == 0,
          "trs: recycled span is whole pages and crossed the threshold");
    CHECK(got <= (size_t)(top_before - wm0), "trs: never recycles live bytes");
    CHECK(s.freed == got, "trs: bytes recycled accumulate in s.freed");
    CHECK(pr_recycle_pending(&s) == 0, "trs: the high-water mark resets after recycling");

    /* refusals: forward wm and below-base wm leave the stack untouched */
    CHECK(pr_restore_recycle(&s, big) == 0 && pr_save(&s) == wm0,
          "trs: a forward watermark is refused");
    CHECK(pr_restore_recycle(&s, s.base - 1) == 0 && pr_save(&s) == wm0,
          "trs: a watermark below base is refused");

    /* a small scope stays pending; the next one pays it off */
    char *q = pr_alloc(&s, 8192);
    if (q) memset(q, 1, 8192);
    size_t small = pr_restore_recycle(&s, wm0);
    printf("     trs: small scope recycled=%zu pending=%zu\n", small,
           pr_recycle_pending(&s));
    CHECK(small == 0, "trs: a small restore does not cross the threshold");
    CHECK(pr_recycle_pending(&s) >= 8192, "trs: the small span is left pending");
    char *big2 = pr_alloc(&s, 256 << 10);
    if (big2) memset(big2, 2, 256 << 10);
    size_t got2 = pr_restore_recycle(&s, wm0);
    CHECK(got2 >= PR_RECYCLE_MIN, "trs: the next large restore recycles the accumulated span");
    CHECK(s.freed == got + got2, "trs: s.freed tracks every recycled byte");

    /* MADV_FREE keeps the address range mapped: re-touching after a lazy
       recycle costs no page faults (the B2 speed-parity claim). */
    if (pr_recycle_available(PR_RECYCLE_LAZY)) {
        char *r1 = pr_alloc(&s, 512 << 10);
        if (r1) {
            memset(r1, 3, 512 << 10);
            (void)pr_restore_recycle(&s, wm0);
            long f = touch_faults(r1, 512 << 10);
            printf("     trs: faults on re-touch after lazy recycle = %ld\n", f);
            CHECK(f == 0, "trs: lazy recycle leaves the pages mapped (0 re-touch faults)");
            (void)pr_restore_recycle(&s, wm0);
        }
    }

    /* NOW returns the pages immediately: a plain pop keeps the high-water
       mark, so pr_recycle(NOW) advises the vacated span and the re-touched
       pages are zero again (MADV_DONTNEED on a stock anonymous mapping). */
    pr_stack t;
    if (pr_stack_init(&t, 1 << 20, PR_POLICY_STOCK) == 0) {
        char *wm = pr_save(&t);
        char *p = pr_alloc(&t, 512 << 10);
        if (p) {
            memset(p, 0x7e, 512 << 10);
            pr_restore(&t, wm);                    /* pop, no recycling yet */
            CHECK(pr_recycle_pending(&t) >= 512 << 10,
                  "trs: a plain pop leaves the span pending at the high-water mark");
            size_t now = pr_recycle(&t, PR_RECYCLE_NOW);
            CHECK(now >= PR_RECYCLE_MIN && t.freed == now,
                  "trs: PR_RECYCLE_NOW returns whole pages immediately");
            CHECK(pr_recycle_pending(&t) == 0,
                  "trs: the high-water mark clears after NOW");
            CHECK(p[0] == 0 && p[(512 << 10) - 1] == 0,
                  "trs: NOW zeroed the returned pages on re-touch");
        }
        pr_stack_destroy(&t);
    }

    /* re-touch after lazy recycle writes/reads work and live bytes survive */
    char *live = pr_alloc(&s, 64);
    if (live) { *live = 9; }
    char *scratch = pr_alloc(&s, 128 << 10);
    if (scratch) memset(scratch, 4, 128 << 10);
    (void)pr_restore_recycle(&s, pr_save(&s) - (128 << 10));
    CHECK(live && *live == 9, "trs: live bytes below the recycled span are untouched");
    pr_stack_destroy(&s);
}

int main(void) {
    test_checksum();
    test_full();
    test_overflow();
    test_hugepages();
    test_faults();
    test_init_contract();
    test_size_overflow();
    test_align_and_reset();
    test_guard_shape();
    test_fault_diag();
    test_fault_registry_lifecycle();
    test_align_param();
    test_growable();
    test_stack_table();
    test_color_pad();
    test_reclaim();
    test_trs_recycle();
    if (failures) {
        printf("runtime: %d failure(s)\n", failures);
        return 1;
    }
    printf("runtime: all P1 checks passed\n");
    return 0;
}
