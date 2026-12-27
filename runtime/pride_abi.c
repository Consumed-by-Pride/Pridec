/* pride_abi.c — AIR 4 runtime ABI providers (rung 15a).
 *
 * Symbols emitted by pfront/pear_ir/air4_emit.c3 that no C library
 * provides: syscall_1..7, fence, and the atomic_<op>_<elem> family.
 * Contract: docs/specs/RUNTIME_ABI.md §2.
 *
 * x86-64 System V only — the same assumption the HOSE engine
 * (pride_hose.c) makes. The inline `syscall` instruction and the
 * lock-prefixed atomics below are meaningless anywhere else, so any
 * other target stops the build here rather than miscompiling.
 */
#if !defined(__linux__) || !defined(__x86_64__)
#error "pride_abi.c implements the AIR 4 ABI for x86-64 Linux only (docs/specs/RUNTIME_ABI.md §2)"
#endif

#include "pride_abi.h"
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---------------------------------------------------------------- syscall */

/* Six kernel arguments in the AMD64 syscall convention: rdi, rsi, rdx,
 * r10, r8, r9 — note r10, not rcx (rcx/r11 are clobbered by syscall).
 * Returns raw rax: on error the kernel's -errno, never a libc -1/errno. */
static int64_t abi_sys6(int64_t nr, int64_t a1, int64_t a2, int64_t a3,
                        int64_t a4, int64_t a5, int64_t a6)
{
    int64_t ret;
    register int64_t r10 __asm__("r10") = a4;
    register int64_t r8 __asm__("r8") = a5;
    register int64_t r9 __asm__("r9") = a6;
    __asm__ volatile("syscall"
                     : "=a"(ret)
                     : "a"(nr), "D"(a1), "S"(a2), "d"(a3),
                       "r"(r10), "r"(r8), "r"(r9)
                     : "rcx", "r11", "memory");
    return ret;
}

int64_t syscall_1(int64_t nr) { return abi_sys6(nr, 0, 0, 0, 0, 0, 0); }
int64_t syscall_2(int64_t nr, int64_t a1) { return abi_sys6(nr, a1, 0, 0, 0, 0, 0); }
int64_t syscall_3(int64_t nr, int64_t a1, int64_t a2) { return abi_sys6(nr, a1, a2, 0, 0, 0, 0); }
int64_t syscall_4(int64_t nr, int64_t a1, int64_t a2, int64_t a3)
{ return abi_sys6(nr, a1, a2, a3, 0, 0, 0); }
int64_t syscall_5(int64_t nr, int64_t a1, int64_t a2, int64_t a3, int64_t a4)
{ return abi_sys6(nr, a1, a2, a3, a4, 0, 0); }
int64_t syscall_6(int64_t nr, int64_t a1, int64_t a2, int64_t a3, int64_t a4,
                  int64_t a5)
{ return abi_sys6(nr, a1, a2, a3, a4, a5, 0); }
int64_t syscall_7(int64_t nr, int64_t a1, int64_t a2, int64_t a3, int64_t a4,
                  int64_t a5, int64_t a6)
{ return abi_sys6(nr, a1, a2, a3, a4, a5, a6); }

/* ------------------------------------------------------------------ fence */

/* Order encoding = C11 <stdatomic.h> numbering (RUNTIME_ABI §2.2).
 * air4 refuses relaxed fences at emit time; anything else is clamped to
 * seq_cst rather than dropped. Returns the i8 0 that the .air signature
 * (`-> i8`, unit-as-i8) promises. */
int8_t fence(int64_t order)
{
    switch (order) {
    case 0: __atomic_thread_fence(__ATOMIC_RELAXED); break;
    case 1: __atomic_thread_fence(__ATOMIC_ACQUIRE); break;
    case 2: __atomic_thread_fence(__ATOMIC_RELEASE); break;
    case 3: __atomic_thread_fence(__ATOMIC_ACQ_REL); break;
    default: __atomic_thread_fence(__ATOMIC_SEQ_CST); break;
    }
    return 0;
}

/* --------------------------------------------------------------- atomics */

/* Fourteen operations × ten element types (RUNTIME_ABI §2.3).
 * air4 emits the element into the symbol name (atomic_<op>_<elem>), so
 * each name is a distinct C function even when the C type repeats
 * (i1/bool share uint8_t with u8).
 *
 * load/store/arithmetic use the __atomic_* builtins with the runtime
 * order straight through; nand/max/min/umax/umin have no x86 instruction
 * and run a lock cmpxchg loop. cmpxchg returns the previous value like
 * every other op (the .air result is <elem>, not a bool).
 *
 * fail-order for the CAS loops: release/acq_rel are invalid as failure
 * orders, so they relax/acquire respectively. */

#define ABI_CAS_FAIL(ord) \
    ((ord) == 2 ? 0 : (ord) == 3 ? 1 : (int)(ord))

#define ABI_ATOMIC(T, UT, SUF)                                                  \
    T atomic_load_##SUF(T *p, int64_t ord)                                      \
    {                                                                           \
        return __atomic_load_n(p, (int)ord);                                    \
    }                                                                           \
    T atomic_store_##SUF(T *p, T v, int64_t ord)                                \
    {                                                                           \
        __atomic_store_n(p, v, (int)ord);                                       \
        return 0; /* unit-as-i8 */                                              \
    }                                                                           \
    T atomic_add_##SUF(T *p, T v, int64_t ord)                                  \
    {                                                                           \
        return __atomic_fetch_add(p, v, (int)ord);                              \
    }                                                                           \
    T atomic_sub_##SUF(T *p, T v, int64_t ord)                                  \
    {                                                                           \
        return __atomic_fetch_sub(p, v, (int)ord);                              \
    }                                                                           \
    T atomic_and_##SUF(T *p, T v, int64_t ord)                                  \
    {                                                                           \
        return __atomic_fetch_and(p, v, (int)ord);                              \
    }                                                                           \
    T atomic_or_##SUF(T *p, T v, int64_t ord)                                   \
    {                                                                           \
        return __atomic_fetch_or(p, v, (int)ord);                               \
    }                                                                           \
    T atomic_xor_##SUF(T *p, T v, int64_t ord)                                  \
    {                                                                           \
        return __atomic_fetch_xor(p, v, (int)ord);                              \
    }                                                                           \
    T atomic_xchg_##SUF(T *p, T v, int64_t ord)                                 \
    {                                                                           \
        return __atomic_exchange_n(p, v, (int)ord);                             \
    }                                                                           \
    T atomic_nand_##SUF(T *p, T v, int64_t ord)                                 \
    {                                                                           \
        T o = __atomic_load_n(p, (int)ord);                                     \
        T n = (T) ~(o & v);                                                     \
        for (;;) {                                                              \
            if (__atomic_compare_exchange_n(p, &o, n, 1, (int)ord,              \
                                            ABI_CAS_FAIL(ord)))                 \
                return o;                                                       \
            n = (T) ~(o & v);                                                   \
        }                                                                       \
    }                                                                           \
    T atomic_max_##SUF(T *p, T v, int64_t ord)                                  \
    {                                                                           \
        T o = __atomic_load_n(p, (int)ord);                                     \
        while (o < v) {                                                         \
            if (__atomic_compare_exchange_n(p, &o, v, 1, (int)ord,              \
                                            ABI_CAS_FAIL(ord)))                 \
                return o;                                                       \
        }                                                                       \
        return o;                                                               \
    }                                                                           \
    T atomic_min_##SUF(T *p, T v, int64_t ord)                                  \
    {                                                                           \
        T o = __atomic_load_n(p, (int)ord);                                     \
        while (o > v) {                                                         \
            if (__atomic_compare_exchange_n(p, &o, v, 1, (int)ord,              \
                                            ABI_CAS_FAIL(ord)))                 \
                return o;                                                       \
        }                                                                       \
        return o;                                                               \
    }                                                                           \
    T atomic_umax_##SUF(T *p, T v, int64_t ord)                                 \
    {                                                                           \
        T o = __atomic_load_n(p, (int)ord);                                     \
        while ((UT)o < (UT)v) {                                                 \
            if (__atomic_compare_exchange_n(p, &o, v, 1, (int)ord,              \
                                            ABI_CAS_FAIL(ord)))                 \
                return o;                                                       \
        }                                                                       \
        return o;                                                               \
    }                                                                           \
    T atomic_umin_##SUF(T *p, T v, int64_t ord)                                 \
    {                                                                           \
        T o = __atomic_load_n(p, (int)ord);                                     \
        while ((UT)o > (UT)v) {                                                 \
            if (__atomic_compare_exchange_n(p, &o, v, 1, (int)ord,              \
                                            ABI_CAS_FAIL(ord)))                 \
                return o;                                                       \
        }                                                                       \
        return o;                                                               \
    }                                                                           \
    T atomic_cmpxchg_##SUF(T *p, T cmp, T neu, int64_t ord)                     \
    {                                                                           \
        __atomic_compare_exchange_n(p, &cmp, neu, 0, (int)ord,                  \
                                    ABI_CAS_FAIL(ord));                         \
        return cmp;                                                             \
    }

/* Element types: AIR i1/bool live in one byte; u-types reinterpret the
 * same storage with unsigned comparisons (only umax/umin care). */
ABI_ATOMIC(uint8_t,  uint8_t,  i1)
ABI_ATOMIC(uint8_t,  uint8_t,  bool)
ABI_ATOMIC(int8_t,   uint8_t,  i8)
ABI_ATOMIC(int16_t,  uint16_t, i16)
ABI_ATOMIC(int32_t,  uint32_t, i32)
ABI_ATOMIC(int64_t,  uint64_t, i64)
ABI_ATOMIC(uint8_t,  uint8_t,  u8)
ABI_ATOMIC(uint16_t, uint16_t, u16)
ABI_ATOMIC(uint32_t, uint32_t, u32)
ABI_ATOMIC(uint64_t, uint64_t, u64)

/* AIR 4 globals: the kernel has no storage declaration, so each module
 * global's cell lives here. First call for an id copies `sz` bytes from `src`
 * into a fresh zeroed cell; later calls ignore `src` and return the same cell.
 *
 * Several threads may run module initialisers at once, so the table is guarded
 * by a mutex. A cell that cannot be provided is a fatal error, not a NULL: the
 * emitted code dereferences the result, so a NULL would only fail later and far
 * from the cause. */
#define PRIDE_GCELL_MAX 4096
static void *pride_gcells[PRIDE_GCELL_MAX];
static pthread_mutex_t pride_gcell_lock = PTHREAD_MUTEX_INITIALIZER;

static void pride_gcell_die(const char *msg)
{
    fprintf(stderr, "pride: %s\n", msg);
    abort();
}

void *pride_gcell_init(long id, void *src, long sz)
{
    void *cell;
    if (id < 0 || id >= PRIDE_GCELL_MAX) { pride_gcell_die("global cell id out of range"); }
    if (sz < 1) { sz = 1; }
    pthread_mutex_lock(&pride_gcell_lock);
    if (pride_gcells[id] == NULL)
    {
        cell = calloc(1, (size_t)sz);
        if (cell == NULL) { pride_gcell_die("out of memory for a global"); }
        if (src != NULL) { memcpy(cell, src, (size_t)sz); }
        pride_gcells[id] = cell;
    }
    cell = pride_gcells[id];
    pthread_mutex_unlock(&pride_gcell_lock);
    return cell;
}
