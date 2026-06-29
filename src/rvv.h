/*
 * RISC-V Vector (RVV 1.0) acceleration helpers for Redis.
 *
 * This header exposes a small set of vectorized byte/bit primitives used on the
 * Redis hot paths (RESP protocol parsing, hash-table key comparison, BITCOUNT /
 * BITOP and LZF persistence compression). Every helper has a correct scalar
 * fallback and is safe to call on any architecture: when the build was not made
 * for RISC-V, or the CPU does not expose the vector unit at runtime, the scalar
 * implementation is used transparently.
 *
 * The vectorized kernels are length-agnostic: they rely on the RVV `vsetvl`
 * instruction to adapt to the hardware VLEN, so the *same* object code runs
 * correctly and efficiently on 128-, 256- and 512-bit vector implementations
 * (and any other VLEN), as required by the porting task.
 *
 * Copyright (c) Redis contributors.
 * Licensed under your choice of the RSALv2, SSPLv1, or AGPLv3, matching the
 * rest of the Redis source tree.
 */

#ifndef __RVV_H
#define __RVV_H

#include <stddef.h>
#include <stdint.h>

/* Returns non-zero if RVV-accelerated kernels should be used on this process.
 * The result is probed once (HWCAP 'V' bit on Linux) and cached. On non
 * RISC-V builds this is a compile-time 0 so the optimizer drops the RVV path. */
int rvv_available(void);

/* Vector register length in bytes reported by the hardware (VLENB), or 0 when
 * RVV is not available. Useful for diagnostics / INFO reporting. */
size_t rvv_vlenb(void);

/* Human readable one line description of the active backend, e.g.
 * "RVV 1.0 (VLEN=256 bit)" or "scalar". Never NULL. */
const char *rvv_backend_string(void);

/* memchr() work-alike: scan the first `n` bytes of `s` for byte `c`. */
void *rvv_memchr(const void *s, int c, size_t n);

/* Returns 1 if the first `n` bytes of `a` and `b` are equal, 0 otherwise.
 * This is an equality test only (no ordering), which is all the hash table
 * key comparison needs and lets the vector path bail out on the first
 * mismatching lane. */
int rvv_memequal(const void *a, const void *b, size_t n);

/* memcpy() work-alike for non-overlapping regions. Returns `dst`. */
void *rvv_memcpy(void *dst, const void *src, size_t n);

/* Length of the common byte prefix of `a` and `b`, i.e. the index of the first
 * position in [0, n) where they differ, or `n` if the first `n` bytes match.
 * Used by the LZF compressor to extend a candidate match. */
size_t rvv_match_len(const void *a, const void *b, size_t n);

/* Population count over `n` bytes starting at `s`. */
uint64_t rvv_popcount(const void *s, size_t n);

/* Bitwise BITOP kernels writing `n` bytes into `dst`.
 * For AND/OR/XOR, `dst[i] = dst[i] OP src[i]`; for NOT, `dst[i] = ~src[i]`. */
void rvv_bitop_and(unsigned char *dst, const unsigned char *src, size_t n);
void rvv_bitop_or (unsigned char *dst, const unsigned char *src, size_t n);
void rvv_bitop_xor(unsigned char *dst, const unsigned char *src, size_t n);
void rvv_bitop_not(unsigned char *dst, const unsigned char *src, size_t n);

/* Extra kernels for the DIFF/DIFF1/ANDOR/ONE BITOP operators (parity with the
 * AVX2/AVX512 paths). `andnot`: dst = dst & ~src; `notand`: dst = src & ~dst.
 * `one`: dst[i] = the bit that is set in exactly one of the `numkeys` sources
 * (XOR fold with bits seen in more than one source nullified). */
void rvv_bitop_andnot(unsigned char *dst, const unsigned char *src, size_t n);
void rvv_bitop_notand(unsigned char *dst, const unsigned char *src, size_t n);
void rvv_bitop_one(unsigned char *dst, const unsigned char *const *srcs,
                   int numkeys, size_t n);

#endif /* __RVV_H */
