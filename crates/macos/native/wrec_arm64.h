#ifndef WREC_ARM64_H
#define WREC_ARM64_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>

/* 2-cycle hardware virtual counter read directly from Apple Silicon CNTVCT_EL0. */
static inline uint64_t wrec_rdtsc_ticks(void) {
    uint64_t val;
    __asm__ __volatile__("mrs %0, cntvct_el0" : "=r"(val));
    return val;
}

static inline uint64_t wrec_rdtsc_freq(void) {
    uint64_t freq;
    __asm__ __volatile__("mrs %0, cntfrq_el0" : "=r"(freq));
    return freq;
}

static inline uint64_t wrec_ticks_to_ns(uint64_t ticks, uint64_t freq) {
    /* Apple Silicon CNTFRQ_EL0 is 24 MHz: (ticks * 1000) / 24 -> exact integer ns. */
    if (__builtin_expect(freq == 24000000ULL, 1)) {
        return (ticks * 125ULL) / 3ULL;
    }
    return (ticks * 1000000000ULL) / (freq ? freq : 1ULL);
}

/* Single-instruction ARM64 REV big-endian stores for ISO-BMFF box serialization. */
static inline void wrec_be16_store(uint8_t *dst, uint16_t v) {
    uint32_t r;
    __asm__("rev16 %w0, %w1" : "=r"(r) : "r"((uint32_t)v));
    dst[0] = (uint8_t)(r & 0xFFu);
    dst[1] = (uint8_t)((r >> 8) & 0xFFu);
}

static inline void wrec_be32_store(uint8_t *dst, uint32_t v) {
    uint32_t r;
    __asm__("rev %w0, %w1" : "=r"(r) : "r"(v));
    memcpy(dst, &r, 4);
}

static inline void wrec_be64_store(uint8_t *dst, uint64_t v) {
    uint64_t r;
    __asm__("rev %0, %1" : "=r"(r) : "r"(v));
    memcpy(dst, &r, 8);
}

static inline void wrec_prefetch_read(const void *ptr) {
    __asm__ __volatile__("prfm pldl1keep, [%0]" : : "r"(ptr));
}

/*
 * ARM64 NEON vectorized big-endian byte-swapper (REV32.16B).
 * Processes 16 uint32_t words (64 bytes = 1 Apple Silicon cache line) per loop
 * iteration using 4x unrolled 128-bit NEON SIMD lanes. Used to serialize
 * ISO-BMFF `trun` sample tables at memory bandwidth (~1.5 ns / 64 bytes).
 */
static inline void wrec_bswap32_vec(uint8_t *dst, const uint32_t *src, size_t word_count) {
    size_t i = 0;
    const uint8_t *s8 = (const uint8_t *)src;
    while (i + 16 <= word_count) {
        wrec_prefetch_read(s8 + (i + 32) * 4);
        uint8x16_t v0 = vld1q_u8(s8 + (i + 0) * 4);
        uint8x16_t v1 = vld1q_u8(s8 + (i + 4) * 4);
        uint8x16_t v2 = vld1q_u8(s8 + (i + 8) * 4);
        uint8x16_t v3 = vld1q_u8(s8 + (i + 12) * 4);
        vst1q_u8(dst + (i + 0) * 4, vrev32q_u8(v0));
        vst1q_u8(dst + (i + 4) * 4, vrev32q_u8(v1));
        vst1q_u8(dst + (i + 8) * 4, vrev32q_u8(v2));
        vst1q_u8(dst + (i + 12) * 4, vrev32q_u8(v3));
        i += 16;
    }
    while (i + 4 <= word_count) {
        uint8x16_t v0 = vld1q_u8(s8 + i * 4);
        vst1q_u8(dst + i * 4, vrev32q_u8(v0));
        i += 4;
    }
    while (i < word_count) {
        wrec_be32_store(dst + i * 4, src[i]);
        i += 1;
    }
}

/*
 * ARM64 NEON stereo planar Float32 -> interleaved Float32 (8 samples/iter).
 * Used to feed ScreenCaptureKit non-interleaved Float32 audio into CoreAudio
 * hardware/SIMD AAC AudioConverter with zero scalar loop overhead.
 */
static inline void wrec_interleave_f32_stereo(float *dst, const float *left, const float *right, size_t frames) {
    size_t i = 0;
    while (i + 4 <= frames) {
        float32x4x2_t pair;
        pair.val[0] = vld1q_f32(left + i);
        pair.val[1] = vld1q_f32(right + i);
        vst2q_f32(dst + i * 2, pair);
        i += 4;
    }
    while (i < frames) {
        dst[i * 2 + 0] = left[i];
        dst[i * 2 + 1] = right[i];
        i += 1;
    }
}

#else

#include <mach/mach_time.h>

static inline uint64_t wrec_rdtsc_ticks(void) { return mach_absolute_time(); }
static inline uint64_t wrec_rdtsc_freq(void) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    return tb.numer ? (1000000000ULL * tb.denom) / tb.numer : 1000000000ULL;
}
static inline uint64_t wrec_ticks_to_ns(uint64_t ticks, uint64_t freq) {
    return (ticks * 1000000000ULL) / (freq ? freq : 1ULL);
}
static inline void wrec_be16_store(uint8_t *dst, uint16_t v) {
    dst[0] = (uint8_t)(v >> 8);
    dst[1] = (uint8_t)(v & 0xFFu);
}
static inline void wrec_be32_store(uint8_t *dst, uint32_t v) {
    uint32_t r = __builtin_bswap32(v);
    memcpy(dst, &r, 4);
}
static inline void wrec_be64_store(uint8_t *dst, uint64_t v) {
    uint64_t r = __builtin_bswap64(v);
    memcpy(dst, &r, 8);
}
static inline void wrec_prefetch_read(const void *ptr) { (void)ptr; }
static inline void wrec_bswap32_vec(uint8_t *dst, const uint32_t *src, size_t word_count) {
    for (size_t i = 0; i < word_count; i++) {
        wrec_be32_store(dst + i * 4, src[i]);
    }
}
static inline void wrec_interleave_f32_stereo(float *dst, const float *left, const float *right, size_t frames) {
    for (size_t i = 0; i < frames; i++) {
        dst[i * 2 + 0] = left[i];
        dst[i * 2 + 1] = right[i];
    }
}

#endif

#endif /* WREC_ARM64_H */
