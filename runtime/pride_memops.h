/* Pride low-level memory operations — the twelve symbols
 * stdlib/sys/mem_ops.pie declares with #extern("__pride_...").
 *
 * These are the ABI helpers a backend (or C-ABI consumer) links for the
 * untyped memory primitives Pride exposes through stdlib/sys/mem_ops.pie:
 * unaligned i16/i32/i64 loads and stores, f32/f64 bit reinterpretation, a
 * canonical quiet NaN, and the flat-array stride query.
 *
 * They lived in the deleted runtime/compiler_rt.c; this module restores
 * them as the single definition so the stdlib bindings resolve.
 *
 * Semantics:
 *   - every unaligned access is memcpy-based, so it is valid at any address
 *     alignment and maps to a plain load/store on targets that allow it;
 *   - the bit conversions preserve the exact bit pattern (IEEE-754);
 *   - __pride_f64_nan() returns a canonical quiet NaN (0x7ff8000000000000);
 *   - __pride_stride_of(elem_size) returns elem_size: the byte stride of a
 *     flat array element is the element's own size (sizeof(T) is supplied by
 *     the compiler, not this helper).
 */
#ifndef PRIDE_MEMOPS_H
#define PRIDE_MEMOPS_H

#include <stdint.h>

int64_t __pride_stride_of(int64_t elem_size);

int64_t __pride_read_unaligned_i64(const void *ptr);
int32_t __pride_read_unaligned_i32(const void *ptr);
int16_t __pride_read_unaligned_i16(const void *ptr);

void __pride_write_unaligned_i64(void *ptr, int64_t val);
void __pride_write_unaligned_i32(void *ptr, int32_t val);
void __pride_write_unaligned_i16(void *ptr, int16_t val);

int64_t __pride_f64_to_bits(double v);
double  __pride_f64_from_bits(int64_t bits);
int32_t __pride_f32_to_bits(float v);
float   __pride_f32_from_bits(int32_t bits);

double __pride_f64_nan(void);

#endif /* PRIDE_MEMOPS_H */
