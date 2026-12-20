/* pride_abi.h — AIR 4 runtime ABI providers (rung 15a).
 *
 * Contract: docs/specs/RUNTIME_ABI.md §2. Emitted names must match
 * air4_emit exactly: syscall_1..7, fence, atomic_<op>_<elem>.
 */
#ifndef PRIDE_ABI_H
#define PRIDE_ABI_H

#include <stdint.h>

#if !defined(__linux__) || !defined(__x86_64__)
#error "pride_abi implements the AIR 4 ABI for x86-64 Linux only (docs/specs/RUNTIME_ABI.md §2)"
#endif

/* syscall(nr, a…) — operand 0 is the syscall number; raw -errno returns. */
int64_t syscall_1(int64_t nr);
int64_t syscall_2(int64_t nr, int64_t a1);
int64_t syscall_3(int64_t nr, int64_t a1, int64_t a2);
int64_t syscall_4(int64_t nr, int64_t a1, int64_t a2, int64_t a3);
int64_t syscall_5(int64_t nr, int64_t a1, int64_t a2, int64_t a3, int64_t a4);
int64_t syscall_6(int64_t nr, int64_t a1, int64_t a2, int64_t a3, int64_t a4,
                  int64_t a5);
int64_t syscall_7(int64_t nr, int64_t a1, int64_t a2, int64_t a3, int64_t a4,
                  int64_t a5, int64_t a6);

/* C11 memory-order numbering; returns the i8 0 of the .air signature. */
int8_t fence(int64_t order);

/* atomic_<op>_<elem>: op ∈ the fourteen air4 ops, elem ∈ the air pointee
 * names. Declaration macro keeps this header in lockstep with pride_abi.c. */
#define PRIDE_ABI_ATOMIC_PROTOS(T, SUF)                                         \
    T atomic_load_##SUF(T *p, int64_t ord);                                     \
    T atomic_store_##SUF(T *p, T v, int64_t ord);                               \
    T atomic_add_##SUF(T *p, T v, int64_t ord);                                 \
    T atomic_sub_##SUF(T *p, T v, int64_t ord);                                 \
    T atomic_and_##SUF(T *p, T v, int64_t ord);                                 \
    T atomic_or_##SUF(T *p, T v, int64_t ord);                                  \
    T atomic_xor_##SUF(T *p, T v, int64_t ord);                                 \
    T atomic_xchg_##SUF(T *p, T v, int64_t ord);                                \
    T atomic_nand_##SUF(T *p, T v, int64_t ord);                                \
    T atomic_max_##SUF(T *p, T v, int64_t ord);                                 \
    T atomic_min_##SUF(T *p, T v, int64_t ord);                                 \
    T atomic_umax_##SUF(T *p, T v, int64_t ord);                                \
    T atomic_umin_##SUF(T *p, T v, int64_t ord);                                \
    T atomic_cmpxchg_##SUF(T *p, T cmp, T neu, int64_t ord)

PRIDE_ABI_ATOMIC_PROTOS(uint8_t, i1);
PRIDE_ABI_ATOMIC_PROTOS(uint8_t, bool);
PRIDE_ABI_ATOMIC_PROTOS(int8_t, i8);
PRIDE_ABI_ATOMIC_PROTOS(int16_t, i16);
PRIDE_ABI_ATOMIC_PROTOS(int32_t, i32);
PRIDE_ABI_ATOMIC_PROTOS(int64_t, i64);
PRIDE_ABI_ATOMIC_PROTOS(uint8_t, u8);
PRIDE_ABI_ATOMIC_PROTOS(uint16_t, u16);
PRIDE_ABI_ATOMIC_PROTOS(uint32_t, u32);
PRIDE_ABI_ATOMIC_PROTOS(uint64_t, u64);

#undef PRIDE_ABI_ATOMIC_PROTOS


/* AIR 4 global cells (see pride_abi.c). */
void* pride_gcell_init(long id, void* src, long sz);

#endif /* PRIDE_ABI_H */
