/* AIR 4 runtime ABI provider tests: syscall_1..7, fence, and the
 * atomic_<op>_<elem> family (runtime/pride_abi.c).
 * Contract: docs/specs/RUNTIME_ABI.md §2.
 * C11, no framework; built by `make test-runtime`. x86-64 Linux only —
 * the provider refuses any other target at compile time. */
#define _DEFAULT_SOURCE /* MAP_ANONYMOUS under -std=c11 */
#include "pride_abi.h"

#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static int failures;

#define CHECK(cond, name)                                                     \
    do {                                                                      \
        if (cond) printf("ok   %s\n", name);                                  \
        else { printf("FAIL %s\n", name); failures++; }                       \
    } while (0)

/* Linux x86-64 syscall numbers used below (arch/x86/entry/syscalls/
 * syscall_64.tbl — the same table stdlib/os/linux/syscalls.pie cites). */
#define NR_READ 0
#define NR_WRITE 1
#define NR_OPEN 2
#define NR_CLOSE 3
#define NR_LSEEK 8
#define NR_MMAP 9
#define NR_MUNMAP 11
#define NR_GETPID 39
#define NR_EXIT_GROUP 231

#define ORD_RELAXED 0
#define ORD_ACQUIRE 1
#define ORD_RELEASE 2
#define ORD_ACQ_REL 3
#define ORD_SEQ_CST 4

static void test_syscalls(void)
{
    /* getpid: syscall_1 is nr with no arguments. */
    CHECK(syscall_1(NR_GETPID) == (int64_t)getpid(),
          "syscall_1: getpid matches libc");

    /* raw error convention: an invalid nr returns -ENOSYS, never -1. */
    CHECK(syscall_1(999999) == -38, "syscall_1: bad nr returns raw -ENOSYS");

    /* open/write/lseek/read/close across the arities. */
    char path[] = "/tmp/pride_abi_XXXXXX";
    int fd = (int)syscall_4(NR_OPEN, (int64_t)(uintptr_t)path,
                            O_RDWR | O_CREAT | O_TRUNC, 0600);
    CHECK(fd >= 0, "syscall_4: open creates the file");
    if (fd >= 0) {
        const char msg[] = "air4";
        int64_t nw = syscall_4(NR_WRITE, fd, (int64_t)(uintptr_t)msg, 4);
        CHECK(nw == 4, "syscall_4: wrote four bytes");
        CHECK(syscall_4(NR_LSEEK, fd, 0, SEEK_SET) == 0,
              "syscall_4: lseek back to start");
        char buf[8];
        memset(buf, 0, sizeof buf);
        int64_t nr = syscall_4(NR_READ, fd, (int64_t)(uintptr_t)buf, 4);
        CHECK(nr == 4 && memcmp(buf, msg, 4) == 0,
              "syscall_4: read back the bytes");
        CHECK(syscall_2(NR_CLOSE, fd) == 0, "syscall_2: close");
        unlink(path);
    }

    /* mmap (six arguments → syscall_7) and munmap (two → syscall_3). */
    int64_t addr = syscall_7(NR_MMAP, 0, 4096, PROT_READ | PROT_WRITE,
                             MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(addr > 0 && addr < 0x800000000000LL, "syscall_7: mmap returns an address");
    if (addr > 0) {
        char *p = (char *)(uintptr_t)addr;
        p[0] = 'x';
        p[4095] = 'y';
        CHECK(p[0] == 'x' && p[4095] == 'y', "syscall_7: mmap page is writable");
        CHECK(syscall_3(NR_MUNMAP, addr, 4096) == 0, "syscall_3: munmap");
    }

    /* syscall_5 and syscall_6 must at least link and execute: nanosleep
     * (2 args → syscall_3) is too slow, so use sched_yield-style getpid
     * padding — pass extra junk operands, the kernel ignores them only
     * when the nr takes fewer registers; instead call getgid-family with
     * padded arity via syscall_5 on pselect-free getuid (nr 102, no args)
     * to prove the wider frames reach the instruction. */
    CHECK(syscall_5(102, 0, 0, 0, 0) == (int64_t)getuid(),
          "syscall_5: getuid with padded operands");
    CHECK(syscall_6(102, 0, 0, 0, 0, 0) == (int64_t)getuid(),
          "syscall_6: getuid with padded operands");
}

static void test_fence(void)
{
    for (int64_t o = 0; o <= 4; o++) CHECK(fence(o) == 0, "fence: returns i8 0");
    CHECK(fence(99) == 0, "fence: unknown order clamps to seq_cst, still 0");
}

/* Reference semantics for the CAS-loop ops, computed the C way. */
static void test_atomic_i64(void)
{
    int64_t v;

    v = 10;
    CHECK(atomic_add_i64(&v, 5, ORD_SEQ_CST) == 10 && v == 15,
          "atomic_add_i64: returns previous, stores sum");
    CHECK(atomic_sub_i64(&v, 5, ORD_ACQ_REL) == 15 && v == 10,
          "atomic_sub_i64: acq_rel");
    v = 0x3C;
    CHECK(atomic_and_i64(&v, 0x0F, ORD_RELAXED) == 0x3C && v == 0x0C,
          "atomic_and_i64: relaxed");
    CHECK(atomic_or_i64(&v, 0x30, ORD_ACQUIRE) == 0x0C && v == 0x3C,
          "atomic_or_i64: acquire");
    CHECK(atomic_xor_i64(&v, 0xFF, ORD_RELEASE) == 0x3C && v == (0x3C ^ 0xFF),
          "atomic_xor_i64: release");
    CHECK(atomic_load_i64(&v, ORD_ACQUIRE) == (0x3C ^ 0xFF),
          "atomic_load_i64: acquire load sees prior writes");
    CHECK(atomic_store_i64(&v, 7, ORD_RELEASE) == 0 && v == 7,
          "atomic_store_i64: release store returns unit-as-i8 0");
    CHECK(atomic_load_i64(&v, ORD_SEQ_CST) == 7, "atomic_load_i64: seq_cst");
    CHECK(atomic_xchg_i64(&v, 9, ORD_SEQ_CST) == 7 && v == 9,
          "atomic_xchg_i64: swap returns previous");

    v = 12;
    CHECK(atomic_nand_i64(&v, 10, ORD_SEQ_CST) == 12 &&
              v == (int64_t)~(12 & 10),
          "atomic_nand_i64: matches ~(old & arg)");

    v = 10;
    CHECK(atomic_max_i64(&v, 20, ORD_SEQ_CST) == 10 && v == 20,
          "atomic_max_i64: grows to the argument");
    CHECK(atomic_min_i64(&v, 4, ORD_SEQ_CST) == 20 && v == 4,
          "atomic_min_i64: shrinks to the argument");

    /* umax/umin reinterpret the bits as unsigned: -1 is the maximum. */
    v = -1;
    CHECK(atomic_umax_i64(&v, 5, ORD_SEQ_CST) == -1 && v == -1,
          "atomic_umax_i64: negative stays the unsigned max");
    CHECK(atomic_umin_i64(&v, 5, ORD_SEQ_CST) == -1 && v == 5,
          "atomic_umin_i64: negative falls to the argument");

    v = 7;
    CHECK(atomic_cmpxchg_i64(&v, 7, 9, ORD_SEQ_CST) == 7 && v == 9,
          "atomic_cmpxchg_i64: match stores and returns previous");
    CHECK(atomic_cmpxchg_i64(&v, 3, 11, ORD_SEQ_CST) == 9 && v == 9,
          "atomic_cmpxchg_i64: mismatch leaves the value");
}

static void test_atomic_widths(void)
{
    int32_t a32 = -5;
    CHECK(atomic_add_i32(&a32, 3, ORD_SEQ_CST) == -5 && a32 == -2,
          "atomic_add_i32: signed width");
    CHECK(atomic_load_i32(&a32, ORD_RELAXED) == -2, "atomic_load_i32");
    CHECK(atomic_store_i32(&a32, 42, ORD_RELEASE) == 0 && a32 == 42,
          "atomic_store_i32");

    uint8_t u = 3;
    CHECK(atomic_umax_u8(&u, 200, ORD_SEQ_CST) == 3 && u == 200,
          "atomic_umax_u8: unsigned width");
    CHECK(atomic_umin_u8(&u, 9, ORD_SEQ_CST) == 200 && u == 9,
          "atomic_umin_u8");

    uint8_t b = 0;
    CHECK(atomic_store_bool(&b, 1, ORD_SEQ_CST) == 0 && b == 1,
          "atomic_store_bool: one-byte bool");
    CHECK(atomic_load_i1(&b, ORD_SEQ_CST) == 1, "atomic_load_i1");

    int16_t s = 300;
    CHECK(atomic_xchg_i16(&s, -1, ORD_SEQ_CST) == 300 && s == -1,
          "atomic_xchg_i16");
    uint64_t u64 = 1;
    CHECK(atomic_add_u64(&u64, 1, ORD_SEQ_CST) == 1 && u64 == 2,
          "atomic_add_u64");
}

/* Link-and-run smoke for every symbol the emitter can name: one call of
 * each op on each element type (14 × 10 = 140 functions). */
#define SMOKE(T, SUF)                                                          \
    do {                                                                       \
        T s = (T)1, arg = (T)2;                                                \
        atomic_load_##SUF(&s, ORD_SEQ_CST);                                    \
        atomic_store_##SUF(&s, arg, ORD_SEQ_CST);                              \
        atomic_add_##SUF(&s, arg, ORD_SEQ_CST);                                \
        atomic_sub_##SUF(&s, arg, ORD_SEQ_CST);                                \
        atomic_and_##SUF(&s, arg, ORD_SEQ_CST);                                \
        atomic_or_##SUF(&s, arg, ORD_SEQ_CST);                                 \
        atomic_xor_##SUF(&s, arg, ORD_SEQ_CST);                                \
        atomic_xchg_##SUF(&s, arg, ORD_SEQ_CST);                               \
        atomic_nand_##SUF(&s, arg, ORD_SEQ_CST);                               \
        atomic_max_##SUF(&s, arg, ORD_SEQ_CST);                                \
        atomic_min_##SUF(&s, arg, ORD_SEQ_CST);                                \
        atomic_umax_##SUF(&s, arg, ORD_SEQ_CST);                               \
        atomic_umin_##SUF(&s, arg, ORD_SEQ_CST);                               \
        atomic_cmpxchg_##SUF(&s, s, arg, ORD_SEQ_CST);                         \
    } while (0)

static void test_atomic_smoke(void)
{
    SMOKE(uint8_t, i1);
    SMOKE(uint8_t, bool);
    SMOKE(int8_t, i8);
    SMOKE(int16_t, i16);
    SMOKE(int32_t, i32);
    SMOKE(int64_t, i64);
    SMOKE(uint8_t, u8);
    SMOKE(uint16_t, u16);
    SMOKE(uint32_t, u32);
    SMOKE(uint64_t, u64);
    CHECK(1, "atomics: all 140 provider symbols link and run");
}

int main(void)
{
    test_syscalls();
    test_fence();
    test_atomic_i64();
    test_atomic_widths();
    test_atomic_smoke();
    if (failures) {
        printf("abi: %d failure(s)\n", failures);
        return 1;
    }
    printf("abi: all runtime ABI checks passed\n");
    return 0;
}
