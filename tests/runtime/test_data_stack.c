/* P1 substrate tests: correctness (checksums vs a malloc reference),
 * watermark restore, guard-gap overflow, huge-page activation, and the
 * fault-count mechanism that makes B2 win. C11, no framework. */
#define _GNU_SOURCE
#include "../runtime/pride_rt.h"

#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
    if (!thp_madvise_enabled()) {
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

int main(void) {
    test_checksum();
    test_full();
    test_overflow();
    test_hugepages();
    test_faults();
    if (failures) {
        printf("runtime: %d failure(s)\n", failures);
        return 1;
    }
    printf("runtime: all P1 checks passed\n");
    return 0;
}
