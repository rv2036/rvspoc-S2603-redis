/*
 * RISC-V Vector (RVV 1.0) acceleration helpers for Redis.
 *
 * See rvv.h for the public contract. Each primitive is split in two:
 *
 *   - a `*_rvv()` kernel written with the RVV 1.0 C intrinsics, compiled only
 *     when HAVE_RISCV_RVV is defined (i.e. the toolchain targets rv64*v);
 *   - a public wrapper that dispatches to the kernel when rvv_available() is
 *     true at runtime, and otherwise falls back to a portable scalar version.
 *
 * The kernels are written in a VLEN-agnostic way using `vsetvl`, so a single
 * binary runs correctly on 128/256/512-bit (and any other) vector hardware.
 *
 * Copyright (c) Redis contributors.
 * Licensed under your choice of the RSALv2, SSPLv1, or AGPLv3.
 */

#include "config.h"
#include "rvv.h"

#include <string.h>
#include <stdio.h>

#ifdef HAVE_RISCV_RVV
#include <riscv_vector.h>
#include <sys/auxv.h>

/* HWCAP bit for the 'V' (vector) ISA extension on Linux/RISC-V. */
#ifndef RVV_HWCAP_ISA_V
#define RVV_HWCAP_ISA_V (1UL << ('V' - 'A'))
#endif
#endif

/* ------------------------------------------------------------------------- *
 *  Runtime detection
 * ------------------------------------------------------------------------- */

int rvv_available(void) {
#ifdef HAVE_RISCV_RVV
    static int cached = -1;
    if (cached < 0) {
#if defined(AT_HWCAP)
        unsigned long hwcap = getauxval(AT_HWCAP);
        cached = (hwcap & RVV_HWCAP_ISA_V) ? 1 : 0;
#else
        cached = 0;
#endif
    }
    return cached;
#else
    return 0;
#endif
}

size_t rvv_vlenb(void) {
#ifdef HAVE_RISCV_RVV
    if (!rvv_available()) return 0;
    unsigned long vlenb;
    /* VLENB is a read-only CSR holding the vector register length in bytes. */
    __asm__ volatile("csrr %0, vlenb" : "=r"(vlenb));
    return (size_t)vlenb;
#else
    return 0;
#endif
}

const char *rvv_backend_string(void) {
    static char buf[48];
    static int built = 0;
    if (!built) {
        if (rvv_available())
            snprintf(buf, sizeof(buf), "RVV 1.0 (VLEN=%zu bit)", rvv_vlenb() * 8);
        else
            snprintf(buf, sizeof(buf), "scalar");
        built = 1;
    }
    return buf;
}

/* ------------------------------------------------------------------------- *
 *  RVV kernels (compiled only for RISC-V vector targets)
 * ------------------------------------------------------------------------- */

#ifdef HAVE_RISCV_RVV

static void *rvv_memchr_rvv(const void *s, int c, size_t n) {
    const uint8_t *p = (const uint8_t *)s;
    uint8_t needle = (uint8_t)c;
    size_t vl;
    for (size_t off = 0; off < n; off += vl) {
        vl = __riscv_vsetvl_e8m8(n - off);
        vuint8m8_t v = __riscv_vle8_v_u8m8(p + off, vl);
        vbool1_t match = __riscv_vmseq_vx_u8m8_b1(v, needle, vl);
        long idx = __riscv_vfirst_m_b1(match, vl);
        if (idx >= 0) return (void *)(p + off + idx);
    }
    return NULL;
}

static int rvv_memequal_rvv(const void *a, const void *b, size_t n) {
    const uint8_t *pa = (const uint8_t *)a;
    const uint8_t *pb = (const uint8_t *)b;
    size_t vl;
    for (size_t off = 0; off < n; off += vl) {
        vl = __riscv_vsetvl_e8m8(n - off);
        vuint8m8_t va = __riscv_vle8_v_u8m8(pa + off, vl);
        vuint8m8_t vb = __riscv_vle8_v_u8m8(pb + off, vl);
        vbool1_t diff = __riscv_vmsne_vv_u8m8_b1(va, vb, vl);
        if (__riscv_vfirst_m_b1(diff, vl) >= 0) return 0;
    }
    return 1;
}

static void *rvv_memcpy_rvv(void *dst, const void *src, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    size_t vl;
    for (size_t off = 0; off < n; off += vl) {
        vl = __riscv_vsetvl_e8m8(n - off);
        vuint8m8_t v = __riscv_vle8_v_u8m8(s + off, vl);
        __riscv_vse8_v_u8m8(d + off, v, vl);
    }
    return dst;
}

static size_t rvv_match_len_rvv(const void *a, const void *b, size_t n) {
    const uint8_t *pa = (const uint8_t *)a;
    const uint8_t *pb = (const uint8_t *)b;
    size_t vl;
    for (size_t off = 0; off < n; off += vl) {
        vl = __riscv_vsetvl_e8m8(n - off);
        vuint8m8_t va = __riscv_vle8_v_u8m8(pa + off, vl);
        vuint8m8_t vb = __riscv_vle8_v_u8m8(pb + off, vl);
        vbool1_t diff = __riscv_vmsne_vv_u8m8_b1(va, vb, vl);
        long idx = __riscv_vfirst_m_b1(diff, vl);
        if (idx >= 0) return off + (size_t)idx;
    }
    return n;
}

static uint64_t rvv_popcount_rvv(const void *s, size_t n) {
    const uint8_t *p = (const uint8_t *)s;
    uint64_t total = 0;
    size_t vl;
    for (size_t off = 0; off < n; off += vl) {
        vl = __riscv_vsetvl_e8m8(n - off);
        vuint8m8_t v = __riscv_vle8_v_u8m8(p + off, vl);
        /* Per-byte SWAR population count (result fits in 0..8 per lane). */
        vuint8m8_t t = __riscv_vsub_vv_u8m8(
            v, __riscv_vand_vx_u8m8(__riscv_vsrl_vx_u8m8(v, 1, vl), 0x55, vl), vl);
        t = __riscv_vadd_vv_u8m8(
            __riscv_vand_vx_u8m8(t, 0x33, vl),
            __riscv_vand_vx_u8m8(__riscv_vsrl_vx_u8m8(t, 2, vl), 0x33, vl), vl);
        t = __riscv_vand_vx_u8m8(
            __riscv_vadd_vv_u8m8(t, __riscv_vsrl_vx_u8m8(t, 4, vl), vl), 0x0f, vl);
        /* Widening unsigned sum reduction into a 16-bit accumulator. The largest
         * possible partial sum is 8 * VLMAX bytes; for the widest standard VLEN
         * (m8 over a 512-bit unit, 512 bytes) that is 4096, well within u16. */
        vuint16m1_t zero = __riscv_vmv_s_x_u16m1(0, 1);
        vuint16m1_t sum = __riscv_vwredsumu_vs_u8m8_u16m1(t, zero, vl);
        total += __riscv_vmv_x_s_u16m1_u16(sum);
    }
    return total;
}

/* BITOP kernels. AND/OR/XOR fold src into dst; NOT writes ~src into dst. */
#define RVV_BITOP_BINARY(name, op)                                             \
    static void rvv_bitop_##name##_rvv(unsigned char *dst,                     \
                                       const unsigned char *src, size_t n) {   \
        size_t vl;                                                             \
        for (size_t off = 0; off < n; off += vl) {                            \
            vl = __riscv_vsetvl_e8m8(n - off);                                 \
            vuint8m8_t vd = __riscv_vle8_v_u8m8(dst + off, vl);               \
            vuint8m8_t vs = __riscv_vle8_v_u8m8(src + off, vl);               \
            vuint8m8_t vr = __riscv_v##op##_vv_u8m8(vd, vs, vl);              \
            __riscv_vse8_v_u8m8(dst + off, vr, vl);                          \
        }                                                                     \
    }
RVV_BITOP_BINARY(and, and)
RVV_BITOP_BINARY(or,  or)
RVV_BITOP_BINARY(xor, xor)
#undef RVV_BITOP_BINARY

static void rvv_bitop_not_rvv(unsigned char *dst, const unsigned char *src,
                              size_t n) {
    size_t vl;
    for (size_t off = 0; off < n; off += vl) {
        vl = __riscv_vsetvl_e8m8(n - off);
        vuint8m8_t vs = __riscv_vle8_v_u8m8(src + off, vl);
        __riscv_vse8_v_u8m8(dst + off, __riscv_vnot_v_u8m8(vs, vl), vl);
    }
}

/* dst = dst & ~src  (BITOP DIFF1: ~first_key & disjunction, with dst=disjunction). */
static void rvv_bitop_andnot_rvv(unsigned char *dst, const unsigned char *src,
                                 size_t n) {
    size_t vl;
    for (size_t off = 0; off < n; off += vl) {
        vl = __riscv_vsetvl_e8m8(n - off);
        vuint8m8_t vd = __riscv_vle8_v_u8m8(dst + off, vl);
        vuint8m8_t vs = __riscv_vle8_v_u8m8(src + off, vl);
        __riscv_vse8_v_u8m8(dst + off,
            __riscv_vand_vv_u8m8(vd, __riscv_vnot_v_u8m8(vs, vl), vl), vl);
    }
}

/* dst = src & ~dst  (BITOP DIFF: first_key & ~disjunction, with dst=disjunction). */
static void rvv_bitop_notand_rvv(unsigned char *dst, const unsigned char *src,
                                 size_t n) {
    size_t vl;
    for (size_t off = 0; off < n; off += vl) {
        vl = __riscv_vsetvl_e8m8(n - off);
        vuint8m8_t vd = __riscv_vle8_v_u8m8(dst + off, vl);
        vuint8m8_t vs = __riscv_vle8_v_u8m8(src + off, vl);
        __riscv_vse8_v_u8m8(dst + off,
            __riscv_vand_vv_u8m8(vs, __riscv_vnot_v_u8m8(vd, vl), vl), vl);
    }
}

/* BITOP ONE: per byte, keep only bits set in exactly one source. */
static void rvv_bitop_one_rvv(unsigned char *dst, const unsigned char *const *srcs,
                              int numkeys, size_t n) {
    size_t vl;
    for (size_t off = 0; off < n; off += vl) {
        vl = __riscv_vsetvl_e8m8(n - off);
        vuint8m8_t lres = __riscv_vmv_v_x_u8m8(0, vl);
        vuint8m8_t common = __riscv_vmv_v_x_u8m8(0, vl);
        for (int i = 0; i < numkeys; i++) {
            vuint8m8_t k = __riscv_vle8_v_u8m8(srcs[i] + off, vl);
            common = __riscv_vor_vv_u8m8(common, __riscv_vand_vv_u8m8(lres, k, vl), vl);
            lres = __riscv_vxor_vv_u8m8(lres, k, vl);
            lres = __riscv_vand_vv_u8m8(lres, __riscv_vnot_v_u8m8(common, vl), vl);
        }
        __riscv_vse8_v_u8m8(dst + off, lres, vl);
    }
}

#endif /* HAVE_RISCV_RVV */

/* ------------------------------------------------------------------------- *
 *  Public wrappers with scalar fallback
 * ------------------------------------------------------------------------- */

/* Below this many bytes the vector setup (vsetvl + a single group load) costs
 * more than a scalar scan, which matters because the RESP parser scans very
 * short header lines (e.g. "*3\r\n", "$12345\r\n"). Keep those on libc memchr,
 * which is itself well optimized, and reserve the vector path for long scans. */
#define RVV_MEMCHR_MIN_LEN 32

void *rvv_memchr(const void *s, int c, size_t n) {
#ifdef HAVE_RISCV_RVV
    if (n >= RVV_MEMCHR_MIN_LEN && rvv_available()) return rvv_memchr_rvv(s, c, n);
#endif
    return memchr(s, c, n);
}

int rvv_memequal(const void *a, const void *b, size_t n) {
#ifdef HAVE_RISCV_RVV
    if (rvv_available()) return rvv_memequal_rvv(a, b, n);
#endif
    return memcmp(a, b, n) == 0;
}

void *rvv_memcpy(void *dst, const void *src, size_t n) {
#ifdef HAVE_RISCV_RVV
    if (rvv_available()) return rvv_memcpy_rvv(dst, src, n);
#endif
    return memcpy(dst, src, n);
}

size_t rvv_match_len(const void *a, const void *b, size_t n) {
#ifdef HAVE_RISCV_RVV
    if (rvv_available()) return rvv_match_len_rvv(a, b, n);
#endif
    {
        const unsigned char *pa = (const unsigned char *)a;
        const unsigned char *pb = (const unsigned char *)b;
        size_t i = 0;
        while (i < n && pa[i] == pb[i]) i++;
        return i;
    }
}

uint64_t rvv_popcount(const void *s, size_t n) {
#ifdef HAVE_RISCV_RVV
    if (rvv_available()) return rvv_popcount_rvv(s, n);
#endif
    {
        const unsigned char *p = (const unsigned char *)s;
        uint64_t total = 0;
        for (size_t i = 0; i < n; i++) total += (uint64_t)__builtin_popcount(p[i]);
        return total;
    }
}

#define RVV_BITOP_WRAPPER(name, cop)                                           \
    void rvv_bitop_##name(unsigned char *dst, const unsigned char *src,        \
                          size_t n) {                                          \
        size_t i = 0;                                                          \
        (void)i;                                                               \
        if (rvv_available()) {                                                 \
            RVV_BITOP_DISPATCH_##name(dst, src, n);                            \
            return;                                                            \
        }                                                                      \
        for (i = 0; i < n; i++) dst[i] = dst[i] cop src[i];                    \
    }

#ifdef HAVE_RISCV_RVV
#define RVV_BITOP_DISPATCH_and(d, s, n) rvv_bitop_and_rvv(d, s, n)
#define RVV_BITOP_DISPATCH_or(d, s, n)  rvv_bitop_or_rvv(d, s, n)
#define RVV_BITOP_DISPATCH_xor(d, s, n) rvv_bitop_xor_rvv(d, s, n)
#else
#define RVV_BITOP_DISPATCH_and(d, s, n) ((void)0)
#define RVV_BITOP_DISPATCH_or(d, s, n)  ((void)0)
#define RVV_BITOP_DISPATCH_xor(d, s, n) ((void)0)
#endif

RVV_BITOP_WRAPPER(and, &)
RVV_BITOP_WRAPPER(or,  |)
RVV_BITOP_WRAPPER(xor, ^)
#undef RVV_BITOP_WRAPPER

void rvv_bitop_not(unsigned char *dst, const unsigned char *src, size_t n) {
#ifdef HAVE_RISCV_RVV
    if (rvv_available()) {
        rvv_bitop_not_rvv(dst, src, n);
        return;
    }
#endif
    for (size_t i = 0; i < n; i++) dst[i] = ~src[i];
}

void rvv_bitop_andnot(unsigned char *dst, const unsigned char *src, size_t n) {
#ifdef HAVE_RISCV_RVV
    if (rvv_available()) {
        rvv_bitop_andnot_rvv(dst, src, n);
        return;
    }
#endif
    for (size_t i = 0; i < n; i++) dst[i] = dst[i] & ~src[i];
}

void rvv_bitop_notand(unsigned char *dst, const unsigned char *src, size_t n) {
#ifdef HAVE_RISCV_RVV
    if (rvv_available()) {
        rvv_bitop_notand_rvv(dst, src, n);
        return;
    }
#endif
    for (size_t i = 0; i < n; i++) dst[i] = src[i] & ~dst[i];
}

void rvv_bitop_one(unsigned char *dst, const unsigned char *const *srcs,
                   int numkeys, size_t n) {
#ifdef HAVE_RISCV_RVV
    if (rvv_available()) {
        rvv_bitop_one_rvv(dst, srcs, numkeys, n);
        return;
    }
#endif
    for (size_t i = 0; i < n; i++) {
        unsigned char lres = 0, common = 0;
        for (int k = 0; k < numkeys; k++) {
            unsigned char b = srcs[k][i];
            common |= lres & b;
            lres ^= b;
            lres &= ~common;
        }
        dst[i] = lres;
    }
}
