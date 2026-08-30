/* Runtime gate and VLEN-scaled thresholding for locally compiled RVV paths. */
#ifndef REDIS_RVV_RUNTIME_H
#define REDIS_RVV_RUNTIME_H

#include <stddef.h>

#if defined(__linux__) && defined(__riscv)
#include <sys/auxv.h>
#include <asm/hwcap.h>

#if defined(COMPAT_HWCAP_ISA_V)
#define REDIS_RVV_HWCAP_ISA_V COMPAT_HWCAP_ISA_V
#elif defined(HWCAP_ISA_V)
#define REDIS_RVV_HWCAP_ISA_V HWCAP_ISA_V
#else
#define REDIS_RVV_HWCAP_ISA_V 0
#endif

/* Hardware probing is separate from the compile-time vector gate.  The
 * hybrid build keeps networking.o on rv64gc, but it still needs to decide
 * whether the separately compiled RVV RESP helper may be called. */
static inline int redisRvvHardwareAvailable(void) {
    static int available = -1;
    /* The cache value is the only shared state. A relaxed atomic fast path
     * keeps the serving parser from paying an acquire fence on every scan;
     * atomicity, rather than publication of any other object, is required. */
    int cached = __atomic_load_n(&available, __ATOMIC_RELAXED);
    int detected;
    int expected;

    if (cached != -1) return cached;
    detected = REDIS_RVV_HWCAP_ISA_V &&
        ((getauxval(AT_HWCAP) & REDIS_RVV_HWCAP_ISA_V) != 0);
    expected = -1;
    if (!__atomic_compare_exchange_n(&available, &expected, detected, 0,
            __ATOMIC_RELAXED, __ATOMIC_RELAXED))
        return expected;
    return detected;
}

#if defined(__riscv_vector)
static inline int redisRvvAvailable(void) {
    return redisRvvHardwareAvailable();
}

static inline size_t redisRvvVlenBytes(void) {
    static size_t vlen = (size_t)-1;
    size_t cached = __atomic_load_n(&vlen, __ATOMIC_RELAXED);
    size_t detected;
    size_t expected;

    if (cached != (size_t)-1) return cached;
    detected = 0;
    if (redisRvvAvailable())
        __asm__ volatile ("csrr %0, vlenb" : "=r"(detected));
    expected = (size_t)-1;
    if (!__atomic_compare_exchange_n(&vlen, &expected, detected, 0,
            __ATOMIC_RELAXED, __ATOMIC_RELAXED))
        return expected;
    return detected;
}

/* Do not vectorize a short operation merely because this binary has RVV. */
static inline int redisRvvUse(size_t len, size_t minimum) {
    size_t vlen = redisRvvVlenBytes();
    size_t vlen_minimum = vlen * 4;

    if (!vlen) return 0;
    if (vlen_minimum > minimum) minimum = vlen_minimum;
    return len >= minimum;
}
#else
static inline int redisRvvAvailable(void) {
    return 0;
}

static inline size_t redisRvvVlenBytes(void) {
    return 0;
}

static inline int redisRvvUse(size_t len, size_t minimum) {
    (void)len;
    (void)minimum;
    return 0;
}
#endif
#else
static inline int redisRvvHardwareAvailable(void) {
    return 0;
}

static inline int redisRvvAvailable(void) {
    return 0;
}

static inline size_t redisRvvVlenBytes(void) {
    return 0;
}

static inline int redisRvvUse(size_t len, size_t minimum) {
    (void)len;
    (void)minimum;
    return 0;
}
#endif

#undef REDIS_RVV_HWCAP_ISA_V

#endif
