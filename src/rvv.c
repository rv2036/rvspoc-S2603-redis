/* rvv.c - RISC-V Vector (RVV 1.0) kernels for Redis -- RVSPOC S2603.
 *
 * This is the ONLY Redis translation unit compiled with a V-enabling -march
 * (via $(RVV_CFLAGS) with -fno-lto in src/Makefile); every other object stays
 * at the baseline ISA and just *calls* these functions. RISC-V vector regs are
 * caller-saved temporaries, so a base-ISA caller invoking an RVV function needs
 * nothing special. Dispatch + size gates live in rvv.h.
 *
 * The mem* kernels and their perf-measured size gates are shared with the
 * sibling task S2604 (memcached, D:\memcached\rvv.c): same SpacemiT X60,
 * same VLEN=256, same crossovers. rvv_mismatch is Redis-specific (LZF).
 *
 * On non-RISC-V builds (x86/ARM regression) the scalar fallbacks below are
 * compiled instead, so behaviour is identical everywhere.
 */
#include "rvv.h"

#if defined(__riscv) && defined(__riscv_vector)

#include <riscv_vector.h>   /* RVV 1.0 intrinsics (requires -march=...v) */

/* perf-measured crossovers (X60, VLEN=256): below these the fixed vsetvl/setup
 * cost dominates the tiny payload and libc wins. Shared with S2604. */
#define RVV_MEMCPY_MIN 256
#define RVV_MEMCHR_MIN 24

/* RVV byte memcpy (non-overlapping, libc semantics): strip-mine with vsetvl,
 * vle8 load + vse8 store, LMUL=8 (up to VLEN bytes/iter). */
void *rvv_memcpy(void *dst, const void *src, size_t n) {
    if (n < RVV_MEMCPY_MIN) return memcpy(dst, src, n);
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    while (n > 0) {
        size_t vl = __riscv_vsetvl_e8m8(n);
        __riscv_vse8_v_u8m8(d, __riscv_vle8_v_u8m8(s, vl), vl);
        s += vl; d += vl; n -= vl;
    }
    return dst;
}

/* RVV byte memset: broadcast the fill byte with vmv.v.x, unit-stride vse8.
 * Wins/ties at every measured size, so no gate. */
void *rvv_memset(void *dst, int c, size_t n) {
    uint8_t *p = (uint8_t *)dst;
    uint8_t v = (uint8_t)c;
    while (n > 0) {
        size_t vl = __riscv_vsetvl_e8m8(n);
        __riscv_vse8_v_u8m8(p, __riscv_vmv_v_x_u8m8(v, vl), vl);
        p += vl; n -= vl;
    }
    return dst;
}

/* RVV memmove (overlap-safe): forward strip-mine when disjoint or dst<=src,
 * else copy high-to-low so each vle reads its bytes before a lower vse. */
void *rvv_memmove(void *dst, const void *src, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    if (d <= s || d >= s + n) {
        for (size_t i = 0; i < n; ) {
            size_t vl = __riscv_vsetvl_e8m8(n - i);
            __riscv_vse8_v_u8m8(d + i, __riscv_vle8_v_u8m8(s + i, vl), vl);
            i += vl;
        }
    } else {
        for (size_t i = n; i > 0; ) {
            size_t vl = __riscv_vsetvl_e8m8(i);
            i -= vl;
            __riscv_vse8_v_u8m8(d + i, __riscv_vle8_v_u8m8(s + i, vl), vl);
        }
    }
    return dst;
}

/* RVV memcmp (libc semantics): strip-mine, first differing byte -> signed diff. */
int rvv_memcmp(const void *a, const void *b, size_t n) {
    const uint8_t *pa = (const uint8_t *)a, *pb = (const uint8_t *)b;
    while (n > 0) {
        size_t vl = __riscv_vsetvl_e8m8(n);
        vuint8m8_t va = __riscv_vle8_v_u8m8(pa, vl);
        vuint8m8_t vb = __riscv_vle8_v_u8m8(pb, vl);
        long idx = __riscv_vfirst_m_b1(__riscv_vmsne_vv_u8m8_b1(va, vb, vl), vl);
        if (idx >= 0) return (int)pa[idx] - (int)pb[idx];
        pa += vl; pb += vl; n -= vl;
    }
    return 0;
}

/* RVV memchr (libc semantics): first byte == c in s[0..n), else NULL. */
void *rvv_memchr(const void *s, int c, size_t n) {
    if (n < RVV_MEMCHR_MIN) return memchr(s, c, n);
    const uint8_t *p = (const uint8_t *)s;
    uint8_t ch = (uint8_t)c;
    while (n > 0) {
        size_t vl = __riscv_vsetvl_e8m8(n);
        long idx = __riscv_vfirst_m_b1(__riscv_vmseq_vx_u8m8_b1(__riscv_vle8_v_u8m8(p, vl), ch, vl), vl);
        if (idx >= 0) return (void *)(p + idx);
        p += vl; n -= vl;
    }
    return NULL;
}

/* Index of the first byte where a[] and b[] differ over [0,n), or n if equal.
 * Redis-specific: drives the LZF match-extension (lzf_c.c). Unlike memcmp this
 * returns the *position*, which is what a match-length scan needs. */
size_t rvv_mismatch(const unsigned char *a, const unsigned char *b, size_t n) {
    size_t off = 0;
    while (n > 0) {
        size_t vl = __riscv_vsetvl_e8m8(n);
        vuint8m8_t va = __riscv_vle8_v_u8m8(a, vl);
        vuint8m8_t vb = __riscv_vle8_v_u8m8(b, vl);
        long f = __riscv_vfirst_m_b1(__riscv_vmsne_vv_u8m8_b1(va, vb, vl), vl);
        if (f >= 0) return off + (size_t)f;
        a += vl; b += vl; n -= vl; off += vl;
    }
    return off;
}

#else  /* ---- non-RVV build: scalar fallbacks (portable, identical behaviour) ---- */

void *rvv_memcpy(void *dst, const void *src, size_t n) { return memcpy(dst, src, n); }
void *rvv_memset(void *dst, int c, size_t n) { return memset(dst, c, n); }
void *rvv_memmove(void *dst, const void *src, size_t n) { return memmove(dst, src, n); }
int   rvv_memcmp(const void *a, const void *b, size_t n) { return memcmp(a, b, n); }
void *rvv_memchr(const void *s, int c, size_t n) { return memchr(s, c, n); }
size_t rvv_mismatch(const unsigned char *a, const unsigned char *b, size_t n) {
    size_t i = 0;
    for (; i < n; i++) if (a[i] != b[i]) return i;
    return i;
}

#endif
