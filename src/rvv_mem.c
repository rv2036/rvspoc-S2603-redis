#include "rvv_mem.h"
#include "rvv_runtime.h"

#include <stdint.h>

#if defined(__riscv) && defined(__riscv_vector)
#include <riscv_vector.h>

#define S2603_RVV_MEM_CROSSOVER 128

void *s2603RvvMemcpy(void *dst, const void *src, size_t len) {
    if (!redisRvvUse(len, S2603_RVV_MEM_CROSSOVER)) return memcpy(dst, src, len);
    uint8_t *d = dst;
    const uint8_t *s = src;
    while (len) {
        size_t vl = __riscv_vsetvl_e8m8(len);
        __riscv_vse8_v_u8m8(d, __riscv_vle8_v_u8m8(s, vl), vl);
        d += vl; s += vl; len -= vl;
    }
    return dst;
}

void *s2603RvvMemset(void *dst, int c, size_t len) {
    if (!redisRvvUse(len, S2603_RVV_MEM_CROSSOVER)) return memset(dst, c, len);
    uint8_t *d = dst;
    while (len) {
        size_t vl = __riscv_vsetvl_e8m8(len);
        __riscv_vse8_v_u8m8(d, __riscv_vmv_v_x_u8m8((uint8_t)c, vl), vl);
        d += vl; len -= vl;
    }
    return dst;
}

void *s2603RvvMemmove(void *dst, const void *src, size_t len) {
    if (!redisRvvUse(len, S2603_RVV_MEM_CROSSOVER)) return memmove(dst, src, len);
    uintptr_t d = (uintptr_t)dst, s = (uintptr_t)src;
    if (d <= s || d - s >= len) {
        while (len) {
            size_t vl = __riscv_vsetvl_e8m8(len);
            __riscv_vse8_v_u8m8((uint8_t *)d, __riscv_vle8_v_u8m8((const uint8_t *)s, vl), vl);
            d += vl; s += vl; len -= vl;
        }
    } else {
        while (len) {
            size_t vl = __riscv_vsetvl_e8m8(len);
            len -= vl;
            __riscv_vse8_v_u8m8((uint8_t *)(d + len), __riscv_vle8_v_u8m8((const uint8_t *)(s + len), vl), vl);
        }
    }
    return dst;
}

int s2603RvvMemcmp(const void *a, const void *b, size_t len) {
    if (!redisRvvUse(len, S2603_RVV_MEM_CROSSOVER)) return memcmp(a, b, len);
    const uint8_t *pa = a, *pb = b;
    while (len) {
        size_t vl = __riscv_vsetvl_e8m8(len);
        vuint8m8_t va = __riscv_vle8_v_u8m8(pa, vl);
        vuint8m8_t vb = __riscv_vle8_v_u8m8(pb, vl);
        long i = __riscv_vfirst_m_b1(__riscv_vmsne_vv_u8m8_b1(va, vb, vl), vl);
        if (i >= 0) return (int)pa[i] - (int)pb[i];
        pa += vl; pb += vl; len -= vl;
    }
    return 0;
}

void *s2603RvvMemchr(const void *s, int c, size_t len) {
    if (!redisRvvUse(len, S2603_RVV_MEM_CROSSOVER)) return memchr(s, c, len);
    const uint8_t *p = s;
    while (len) {
        size_t vl = __riscv_vsetvl_e8m8(len);
        long i = __riscv_vfirst_m_b1(__riscv_vmseq_vx_u8m8_b1(__riscv_vle8_v_u8m8(p, vl), (uint8_t)c, vl), vl);
        if (i >= 0) return (void *)(p + i);
        p += vl; len -= vl;
    }
    return NULL;
}

#else

void *s2603RvvMemcpy(void *d, const void *s, size_t n) { return memcpy(d, s, n); }
void *s2603RvvMemset(void *d, int c, size_t n) { return memset(d, c, n); }
void *s2603RvvMemmove(void *d, const void *s, size_t n) { return memmove(d, s, n); }
int s2603RvvMemcmp(const void *a, const void *b, size_t n) { return memcmp(a, b, n); }
void *s2603RvvMemchr(const void *s, int c, size_t n) { return memchr(s, c, n); }

#endif
