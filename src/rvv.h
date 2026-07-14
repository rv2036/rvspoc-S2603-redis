/* rvv.h - RISC-V Vector (RVV 1.0) accelerated primitives for Redis (S2603).
 *
 * The kernels are defined in rvv.c -- the only TU compiled with a V-enabling
 * -march (-fno-lto), isolated so every other object stays at the baseline ISA
 * and just calls these functions. Vector regs are caller-saved, so a base-ISA
 * caller needs nothing special. On non-RISC-V builds rvv.c provides scalar
 * fallbacks, so behaviour is identical for the (x86/ARM) regression suite.
 *
 * Hot call sites use the MC_* macros: a compile-time gate sends tiny constant
 * sizes straight to libc; everything else goes to the RVV kernel, which has its
 * own perf-measured runtime size gate. The mem* kernels + gates are shared with
 * the sibling task S2604 (memcached, D:\memcached), measured on the same X60.
 *
 * VLEN-agnostic: kernels strip-mine with vsetvl, so one binary adapts to VLEN
 * 128/256/512 with no code change.
 */
#ifndef __REDIS_RVV_H
#define __REDIS_RVV_H

#include <stddef.h>
#include <string.h>   /* libc fallbacks for the MC_* macros */

/* Kernels implemented in rvv.c (RVV on RISC-V, scalar elsewhere). */
void  *rvv_memcpy(void *dst, const void *src, size_t n);
void  *rvv_memset(void *dst, int c, size_t n);
void  *rvv_memmove(void *dst, const void *src, size_t n);   /* overlap-safe */
int    rvv_memcmp(const void *a, const void *b, size_t n);
void  *rvv_memchr(const void *s, int c, size_t n);
/* First index where a[] and b[] differ over [0,n), or n if equal. Redis-specific
 * (LZF match extension in lzf_c.c) -- returns the position, unlike memcmp. */
size_t rvv_mismatch(const unsigned char *a, const unsigned char *b, size_t n);

#if defined(__riscv)
/* Two-level gate (matches S2604). A tiny *constant*-size op is routed to libc at
 * compile time (RVV_SMALL). For variable sizes, an inline dispatcher gates at
 * MC_RVV_MEM_THRESHOLD *at the call site*, so small ops (the common case: short
 * keys, small scans) inline straight to libc with NO extern call — avoiding the
 * per-call overhead that would otherwise show up as a small serving regression.
 * Only ops >= the threshold reach the RVV kernel (which has its own crossover). */
#define MC_RVV_MEM_THRESHOLD 64
#define RVV_SMALL(n) (__builtin_constant_p(n) && (size_t)(n) < MC_RVV_MEM_THRESHOLD)

static inline void *mc_memcpy(void *d, const void *s, size_t n) {
    return n < MC_RVV_MEM_THRESHOLD ? memcpy(d, s, n) : rvv_memcpy(d, s, n); }
static inline void *mc_memset(void *d, int c, size_t n) {
    return n < MC_RVV_MEM_THRESHOLD ? memset(d, c, n) : rvv_memset(d, c, n); }
static inline void *mc_memmove(void *d, const void *s, size_t n) {
    return n < MC_RVV_MEM_THRESHOLD ? memmove(d, s, n) : rvv_memmove(d, s, n); }
static inline int mc_memcmp(const void *a, const void *b, size_t n) {
    return n < MC_RVV_MEM_THRESHOLD ? memcmp(a, b, n) : rvv_memcmp(a, b, n); }
static inline void *mc_memchr(const void *s, int c, size_t n) {
    return n < MC_RVV_MEM_THRESHOLD ? memchr(s, c, n) : rvv_memchr(s, c, n); }

#define MC_MEMCPY(d,s,n)  (RVV_SMALL(n) ? memcpy((d),(s),(n))  : mc_memcpy((d),(s),(n)))
#define MC_MEMSET(d,c,n)  (RVV_SMALL(n) ? memset((d),(c),(n))  : mc_memset((d),(c),(n)))
#define MC_MEMMOVE(d,s,n) (RVV_SMALL(n) ? memmove((d),(s),(n)) : mc_memmove((d),(s),(n)))
#define MC_MEMCMP(a,b,n)  (RVV_SMALL(n) ? memcmp((a),(b),(n))  : mc_memcmp((a),(b),(n)))
#define MC_MEMCHR(s,c,n)  (RVV_SMALL(n) ? memchr((s),(c),(n))  : mc_memchr((s),(c),(n)))
#else
#define MC_MEMCPY(d,s,n)  memcpy((d),(s),(n))
#define MC_MEMSET(d,c,n)  memset((d),(c),(n))
#define MC_MEMMOVE(d,s,n) memmove((d),(s),(n))
#define MC_MEMCMP(a,b,n)  memcmp((a),(b),(n))
#define MC_MEMCHR(s,c,n)  memchr((s),(c),(n))
#endif

#endif /* __REDIS_RVV_H */
