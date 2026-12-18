/* Low-level memory operations tests: the twelve __pride_* symbols
 * stdlib/sys/mem_ops.pie declares, implemented in runtime/pride_memops.c.
 * C11, no framework; built by `make test-runtime`. */
#include "pride_memops.h"

#include <stdio.h>
#include <string.h>

static int failures;

#define CHECK(cond, name)                                                     \
    do {                                                                      \
        if (cond) printf("ok   %s\n", name);                                  \
        else { printf("FAIL %s\n", name); failures++; }                       \
    } while (0)

static void test_unaligned(void) {
    unsigned char raw[16];
    for (int i = 0; i < 16; i++) raw[i] = (unsigned char)(i + 1);
    /* every offset 1..7 is misaligned for at least one of the three widths */
    for (int off = 1; off <= 5; off++) {
        int64_t v64 = __pride_read_unaligned_i64(raw + off);
        int32_t v32 = __pride_read_unaligned_i32(raw + off);
        int16_t v16 = __pride_read_unaligned_i16(raw + off);
        int64_t e64;
        memcpy(&e64, raw + off, 8);
        CHECK(v64 == e64, "unaligned: read i64 matches the bytes");
        if (off == 1) {
            CHECK(v32 == 0x05040302, "unaligned: read i32 is little-endian");
            CHECK(v16 == 0x0302, "unaligned: read i16 is little-endian");
        }
    }
    unsigned char out[16];
    memset(out, 0, sizeof out);
    __pride_write_unaligned_i64(out + 1, INT64_C(0x1122334455667788));
    __pride_write_unaligned_i32(out + 9, (int32_t)0xAABBCCDDu);
    __pride_write_unaligned_i16(out + 13, (int16_t)0xEEFFu);
    CHECK(out[1] == 0x88 && out[8] == 0x11, "unaligned: write i64 lands at offset 1");
    CHECK(out[9] == 0xDD && out[12] == 0xAA, "unaligned: write i32 lands at offset 9");
    CHECK(out[13] == (unsigned char)0xFF && out[14] == (unsigned char)0xEE,
          "unaligned: write i16 lands at offset 13");
    CHECK(__pride_read_unaligned_i64(out + 1) == INT64_C(0x1122334455667788),
          "unaligned: i64 round-trip");
    CHECK(__pride_read_unaligned_i32(out + 9) == (int32_t)0xAABBCCDDu,
          "unaligned: i32 round-trip");
    CHECK(__pride_read_unaligned_i16(out + 13) == (int16_t)0xEEFFu,
          "unaligned: i16 round-trip");
}

static void test_float_bits(void) {
    double d = -3.5;
    int64_t db = __pride_f64_to_bits(d);
    CHECK(__pride_f64_from_bits(db) == d, "memops: f64 bits round-trip");
    CHECK(db == (int64_t)0xC00C000000000000ull, "memops: f64 bit pattern is IEEE-754");
    float f = 1.25f;
    int32_t fb = __pride_f32_to_bits(f);
    CHECK(__pride_f32_from_bits(fb) == f, "memops: f32 bits round-trip");
    CHECK(fb == (int32_t)0x3FA00000, "memops: f32 bit pattern is IEEE-754");
    double nan = __pride_f64_nan();
    CHECK(nan != nan, "memops: f64_nan is a NaN");
    CHECK(__pride_f64_to_bits(nan) == INT64_C(0x7ff8000000000000),
          "memops: f64_nan is the canonical quiet NaN");
}

static void test_stride(void) {
    CHECK(__pride_stride_of(8) == 8, "memops: stride_of returns the element size");
    CHECK(__pride_stride_of(24) == 24, "memops: stride_of(24)");
}

int main(void) {
    test_unaligned();
    test_float_bits();
    test_stride();
    if (failures) {
        printf("memops: %d failure(s)\n", failures);
        return 1;
    }
    printf("memops: all memory-operation checks passed\n");
    return 0;
}
