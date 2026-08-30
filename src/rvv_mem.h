#ifndef REDIS_RVV_MEM_H
#define REDIS_RVV_MEM_H

#include <stddef.h>
#include <string.h>

void *s2603RvvMemcpy(void *dst, const void *src, size_t len);
void *s2603RvvMemset(void *dst, int c, size_t len);
void *s2603RvvMemmove(void *dst, const void *src, size_t len);
int s2603RvvMemcmp(const void *a, const void *b, size_t len);
void *s2603RvvMemchr(const void *s, int c, size_t len);

#if defined(__riscv) && (defined(S2603_RVV_DISPATCH) || defined(__riscv_vector))
#define S2603_RVV_MEM_MIN 128
static inline void *s2603MemCopy(void *d, const void *s, size_t n) {
    return n < S2603_RVV_MEM_MIN ? memcpy(d, s, n) : s2603RvvMemcpy(d, s, n);
}
static inline void *s2603MemSet(void *d, int c, size_t n) {
    return n < S2603_RVV_MEM_MIN ? memset(d, c, n) : s2603RvvMemset(d, c, n);
}
static inline void *s2603MemMove(void *d, const void *s, size_t n) {
    return n < S2603_RVV_MEM_MIN ? memmove(d, s, n) : s2603RvvMemmove(d, s, n);
}
static inline int s2603MemCompare(const void *a, const void *b, size_t n) {
    return n < S2603_RVV_MEM_MIN ? memcmp(a, b, n) : s2603RvvMemcmp(a, b, n);
}
static inline void *s2603MemFind(const void *s, int c, size_t n) {
    return n < S2603_RVV_MEM_MIN ? memchr(s, c, n) : s2603RvvMemchr(s, c, n);
}
#define S2603_MEMCPY(d,s,n) s2603MemCopy((d),(s),(n))
#define S2603_MEMSET(d,c,n) s2603MemSet((d),(c),(n))
#define S2603_MEMMOVE(d,s,n) s2603MemMove((d),(s),(n))
#define S2603_MEMCMP(a,b,n) s2603MemCompare((a),(b),(n))
#define S2603_MEMCHR(s,c,n) s2603MemFind((s),(c),(n))
#else
#define S2603_MEMCPY(d,s,n) memcpy((d),(s),(n))
#define S2603_MEMSET(d,c,n) memset((d),(c),(n))
#define S2603_MEMMOVE(d,s,n) memmove((d),(s),(n))
#define S2603_MEMCMP(a,b,n) memcmp((a),(b),(n))
#define S2603_MEMCHR(s,c,n) memchr((s),(c),(n))
#endif

#endif
