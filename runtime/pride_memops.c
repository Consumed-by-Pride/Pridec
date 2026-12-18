/* Pride low-level memory operations — implementation of the twelve
 * stdlib/sys/mem_ops.pie symbols. Contract in pride_memops.h. */
#include "pride_memops.h"

#include <string.h>

int64_t __pride_stride_of(int64_t elem_size) { return elem_size; }

int64_t __pride_read_unaligned_i64(const void *ptr) {
    int64_t v;
    memcpy(&v, ptr, sizeof v);
    return v;
}

int32_t __pride_read_unaligned_i32(const void *ptr) {
    int32_t v;
    memcpy(&v, ptr, sizeof v);
    return v;
}

int16_t __pride_read_unaligned_i16(const void *ptr) {
    int16_t v;
    memcpy(&v, ptr, sizeof v);
    return v;
}

void __pride_write_unaligned_i64(void *ptr, int64_t val) { memcpy(ptr, &val, sizeof val); }
void __pride_write_unaligned_i32(void *ptr, int32_t val) { memcpy(ptr, &val, sizeof val); }
void __pride_write_unaligned_i16(void *ptr, int16_t val) { memcpy(ptr, &val, sizeof val); }

int64_t __pride_f64_to_bits(double v) {
    int64_t r;
    memcpy(&r, &v, sizeof r);
    return r;
}

double __pride_f64_from_bits(int64_t bits) {
    double r;
    memcpy(&r, &bits, sizeof r);
    return r;
}

int32_t __pride_f32_to_bits(float v) {
    int32_t r;
    memcpy(&r, &v, sizeof r);
    return r;
}

float __pride_f32_from_bits(int32_t bits) {
    float r;
    memcpy(&r, &bits, sizeof r);
    return r;
}

double __pride_f64_nan(void) {
    /* Canonical quiet NaN by bit pattern: no 0.0/0.0 UB, no fenv dependence. */
    uint64_t bits = UINT64_C(0x7ff8000000000000);
    double r;
    memcpy(&r, &bits, sizeof r);
    return r;
}
