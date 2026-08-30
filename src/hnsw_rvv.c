/* K1 RVV distance helpers for the vector-set HNSW module.
 *
 * Copyright (c) 2009-Present, Redis Ltd.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 *
 * The scalar build keeps the same symbols as stubs; hnsw.c only dispatches
 * to them in the hybrid RVV build. */
#include <stdint.h>
#include <math.h>

#include "rvv_runtime.h"
#include "rvv_coverage.h"

#ifdef __riscv_vector
#include <riscv_vector.h>
#endif

#ifdef __riscv_vector
static inline int hnswRvvFloatUse(uint32_t dim) {
    size_t vlen = redisRvvVlenBytes();
    return vlen != 0 && dim >= vlen * 4;
}

static inline int hnswRvvQ8Use(uint32_t dim) {
    size_t vlen = redisRvvVlenBytes();
    return vlen != 0 && dim >= vlen * 2;
}


static inline int hnswRvvBinUse(uint32_t dim) {
    size_t vlen = redisRvvVlenBytes();
    return vlen != 0 && dim >= vlen * 16;
}


static inline int hnswRvvNormalizeUse(uint32_t dim) {
    size_t vlen = redisRvvVlenBytes();
    return vlen != 0 && dim >= vlen * 2;
}

static float hnswRvvFloatAccum(const float *x, const float *y, uint32_t dim) {
    float dot = 0.0f;

    while (dim) {
        uint32_t block = dim > 8192 ? 8192 : dim;
        size_t vlmax = __riscv_vsetvl_e32m8(block);
        size_t full = block - (block % vlmax);
        size_t done = 0;
        vfloat32m8_t acc = __riscv_vfmv_v_f_f32m8(0.0f, vlmax);

        while (done < full) {
            vfloat32m8_t vx = __riscv_vle32_v_f32m8(x, vlmax);
            vfloat32m8_t vy = __riscv_vle32_v_f32m8(y, vlmax);
            acc = __riscv_vfmacc_vv_f32m8(acc, vx, vy, vlmax);
            x += vlmax;
            y += vlmax;
            done += vlmax;
        }

        if (full) {
            /* HNSW ranking tolerates normal FP reduction rounding; the
             * unordered reduction removes the ordered dependency on X60. */
            vfloat32m1_t zero = __riscv_vfmv_v_f_f32m1(0.0f, 1);
            vfloat32m1_t sum = __riscv_vfredusum_vs_f32m8_f32m1(acc, zero, vlmax);
            float partial;
            __riscv_vse32_v_f32m1(&partial, sum, 1);
            dot += partial;
        }

        if (full < block) {
            size_t vl = __riscv_vsetvl_e32m8(block - full);
            vfloat32m8_t vx = __riscv_vle32_v_f32m8(x, vl);
            vfloat32m8_t vy = __riscv_vle32_v_f32m8(y, vl);
            vfloat32m8_t prod = __riscv_vfmul_vv_f32m8(vx, vy, vl);
            vfloat32m1_t zero = __riscv_vfmv_v_f_f32m1(0.0f, 1);
            vfloat32m1_t sum = __riscv_vfredusum_vs_f32m8_f32m1(prod, zero, vl);
            float partial;
            __riscv_vse32_v_f32m1(&partial, sum, 1);
            dot += partial;
        }
        dim -= block;
    }
    return 1.0f - dot;
}

static int32_t hnswRvvQ8Direct(const int8_t *x, const int8_t *y, uint32_t dim) {
    int32_t dot = 0;

    while (dim) {
        size_t vl = __riscv_vsetvl_e8m2(dim);
        vint8m2_t vx = __riscv_vle8_v_i8m2(x, vl);
        vint8m2_t vy = __riscv_vle8_v_i8m2(y, vl);
        vint16m4_t prod = __riscv_vwmul_vv_i16m4(vx, vy, vl);
        vint32m1_t zero = __riscv_vmv_v_x_i32m1(0, 1);
        vint32m1_t sum = __riscv_vwredsum_vs_i16m4_i32m1(prod, zero, vl);
        int32_t partial;
        __riscv_vse32_v_i32m1(&partial, sum, 1);
        dot += partial;
        x += vl;
        y += vl;
        dim -= (uint32_t)vl;
    }
    return dot;
}

/* Keep the long-vector accumulator in i32: one i8 widening multiply plus a
 * widening add replaces two sign extensions and a widening multiply-accumulate. */
static int32_t hnswRvvQ8Accum(const int8_t *x, const int8_t *y, uint32_t dim) {
    int32_t dot = 0;

    while (dim) {
        uint32_t block = dim > 8192 ? 8192 : dim;
        size_t vlmax = __riscv_vsetvl_e8m2(block);
        size_t full = block - (block % vlmax);
        size_t done = 0;
        vint32m8_t acc = __riscv_vmv_v_x_i32m8(0, vlmax);

        while (done < full) {
            vint8m2_t vx = __riscv_vle8_v_i8m2(x, vlmax);
            vint8m2_t vy = __riscv_vle8_v_i8m2(y, vlmax);
            vint16m4_t prod = __riscv_vwmul_vv_i16m4(vx, vy, vlmax);
            acc = __riscv_vwadd_wv_i32m8(acc, prod, vlmax);
            x += vlmax;
            y += vlmax;
            done += vlmax;
        }

        if (full) {
            vint32m1_t zero = __riscv_vmv_v_x_i32m1(0, 1);
            vint32m1_t sum = __riscv_vredsum_vs_i32m8_i32m1(acc, zero, vlmax);
            int32_t partial;
            __riscv_vse32_v_i32m1(&partial, sum, 1);
            dot += partial;
        }

        if (full < block) {
            size_t vl = __riscv_vsetvl_e8m2(block - full);
            vint8m2_t vx = __riscv_vle8_v_i8m2(x, vl);
            vint8m2_t vy = __riscv_vle8_v_i8m2(y, vl);
            vint16m4_t prod = __riscv_vwmul_vv_i16m4(vx, vy, vl);
            vint32m1_t zero = __riscv_vmv_v_x_i32m1(0, 1);
            vint32m1_t sum = __riscv_vwredsum_vs_i16m4_i32m1(prod, zero, vl);
            int32_t partial;
            __riscv_vse32_v_i32m1(&partial, sum, 1);
            dot += partial;
        }
        dim -= block;
    }
    return dot;
}

static float hnswRvvNormalizeImpl(float *x, uint32_t dim) {
    float sum = 0.0f;
    float *p = x;
    uint32_t left = dim;

    while (left) {
        uint32_t block = left > 8192 ? 8192 : left;
        size_t vlmax = __riscv_vsetvl_e32m8(block);
        uint32_t full = block - (block % (uint32_t)vlmax);
        uint32_t done = 0;
        vfloat32m8_t acc = __riscv_vfmv_v_f_f32m8(0.0f, vlmax);

        while (done < full) {
            vfloat32m8_t v = __riscv_vle32_v_f32m8(p, vlmax);
            acc = __riscv_vfmacc_vv_f32m8(acc, v, v, vlmax);
            p += vlmax;
            done += (uint32_t)vlmax;
        }

        if (full) {
            vfloat32m1_t zero = __riscv_vfmv_v_f_f32m1(0.0f, 1);
            vfloat32m1_t reduced =
                __riscv_vfredusum_vs_f32m8_f32m1(acc, zero, vlmax);
            float partial;
            __riscv_vse32_v_f32m1(&partial, reduced, 1);
            sum += partial;
        }

        if (full < block) {
            size_t vl = __riscv_vsetvl_e32m8(block - full);
            vfloat32m8_t v = __riscv_vle32_v_f32m8(p, vl);
            vfloat32m8_t square = __riscv_vfmul_vv_f32m8(v, v, vl);
            vfloat32m1_t zero = __riscv_vfmv_v_f_f32m1(0.0f, 1);
            vfloat32m1_t reduced =
                __riscv_vfredusum_vs_f32m8_f32m1(square, zero, vl);
            float partial;
            __riscv_vse32_v_f32m1(&partial, reduced, 1);
            sum += partial;
            p += vl;
        }
        left -= block;
    }

    if (sum == 0) return 0.0f;
    float l2 = sqrtf(sum);
    p = x;
    left = dim;
    const float scale = 1.0f / l2;
    while (left) {
        size_t vl = __riscv_vsetvl_e32m8(left);
        vfloat32m8_t v = __riscv_vle32_v_f32m8(p, vl);
        v = __riscv_vfmul_vf_f32m8(v, scale, vl);
        __riscv_vse32_v_f32m8(p, v, vl);
        p += vl;
        left -= (uint32_t)vl;
    }
    return l2;
}

static void hnswRvvNormalizeExactImpl(float *x, uint32_t dim, float l2) {
    uint32_t left = dim;
    float *p = x;
    while (left) {
        size_t vl = __riscv_vsetvl_e32m8(left);
        vfloat32m8_t v = __riscv_vle32_v_f32m8(p, vl);
        v = __riscv_vfdiv_vf_f32m8(v, l2, vl);
        __riscv_vse32_v_f32m8(p, v, vl);
        p += vl;
        left -= (uint32_t)vl;
    }
}

static inline vuint8m4_t hnswRvvPopcountBytes(vuint8m4_t values, size_t vl) {
    vuint8m4_t shifted = __riscv_vsrl_vx_u8m4(values, 1, vl);
    values = __riscv_vsub_vv_u8m4(values,
        __riscv_vand_vx_u8m4(shifted, 0x55, vl), vl);
    shifted = __riscv_vsrl_vx_u8m4(values, 2, vl);
    values = __riscv_vadd_vv_u8m4(
        __riscv_vand_vx_u8m4(values, 0x33, vl),
        __riscv_vand_vx_u8m4(shifted, 0x33, vl), vl);
    return __riscv_vand_vx_u8m4(
        __riscv_vadd_vv_u8m4(values,
            __riscv_vsrl_vx_u8m4(values, 4, vl), vl), 0x0f, vl);
}

static uint64_t hnswRvvBinPopcount(const uint64_t *x, const uint64_t *y,
        uint32_t dim) {
    size_t bytes = ((size_t)dim + 63) / 64 * 8;
    const unsigned char *xp = (const unsigned char *)x;
    const unsigned char *yp = (const unsigned char *)y;
    uint64_t opposite = 0;

    while (bytes) {
        /* The per-lane accumulator is u16 and the reduction result is also
         * u16.  Keep one block at <= 4096 bytes so the worst-case 8 bits per
         * byte totals 32768 and cannot wrap at UINT16_MAX. */
        size_t block = bytes > 4096 ? 4096 : bytes;
        size_t vlmax = __riscv_vsetvl_e8m4(block);
        size_t full = block - block % vlmax;
        size_t done = 0;
        vuint16m8_t acc = __riscv_vmv_v_x_u16m8(0, vlmax);

        while (done < full) {
            vuint8m4_t vx = __riscv_vle8_v_u8m4(xp, vlmax);
            vuint8m4_t vy = __riscv_vle8_v_u8m4(yp, vlmax);
            vuint8m4_t values = hnswRvvPopcountBytes(
                __riscv_vxor_vv_u8m4(vx, vy, vlmax), vlmax);
            acc = __riscv_vadd_vv_u16m8(acc,
                __riscv_vzext_vf2_u16m8(values, vlmax), vlmax);
            xp += vlmax;
            yp += vlmax;
            done += vlmax;
        }

        if (full) {
            vuint16m1_t zero = __riscv_vmv_v_x_u16m1(0, 1);
            vuint16m1_t sum = __riscv_vredsum_vs_u16m8_u16m1(acc, zero, vlmax);
            uint16_t partial;
            __riscv_vse16_v_u16m1(&partial, sum, 1);
            opposite += partial;
        }

        if (full < block) {
            size_t vl = __riscv_vsetvl_e8m4(block - full);
            vuint8m4_t vx = __riscv_vle8_v_u8m4(xp, vl);
            vuint8m4_t vy = __riscv_vle8_v_u8m4(yp, vl);
            vuint8m4_t values = hnswRvvPopcountBytes(
                __riscv_vxor_vv_u8m4(vx, vy, vl), vl);
            vuint16m1_t zero = __riscv_vmv_v_x_u16m1(0, 1);
            vuint16m1_t sum = __riscv_vredsum_vs_u16m8_u16m1(
                __riscv_vzext_vf2_u16m8(values, vl), zero, vl);
            uint16_t partial;
            __riscv_vse16_v_u16m1(&partial, sum, 1);
            opposite += partial;
            xp += vl;
            yp += vl;
        }
        bytes -= block;
    }
    return opposite;
}


int hnswRvvFloatEnabled(uint32_t dim) {
    return hnswRvvFloatUse(dim);
}

int hnswRvvQ8Enabled(uint32_t dim) {
    return hnswRvvQ8Use(dim);
}


int hnswRvvBinEnabled(uint32_t dim) {
    return hnswRvvBinUse(dim);
}


int hnswRvvNormalizeEnabled(uint32_t dim) {
    return hnswRvvNormalizeUse(dim);
}

int hnswRvvNormalizeExactEnabled(uint32_t dim) {
    return hnswRvvNormalizeUse(dim);
}

__attribute__((noinline)) float hnswRvvFloatDistance(const float *x,
        const float *y, uint32_t dim) {
    redisRvvCoverageRecord(REDIS_RVV_COVERAGE_HNSW_FP32, dim, 1);
    return hnswRvvFloatAccum(x, y, dim);
}

static float hnswRvvQ8DistanceImpl(const int8_t *x, const int8_t *y,
        uint32_t dim, float scale_a, float scale_b) {
    int32_t dot;
    float scale_product;
    float distance;

    if (scale_a == 0 || scale_b == 0) return 1.0f;
    /* On K1 the widened multiply-accumulate becomes faster than one
     * reduction from 4*VLEN bytes onward; below that, the direct reduction
     * avoids the accumulator setup cost. */
    if (dim >= redisRvvVlenBytes() * 4)
        dot = hnswRvvQ8Accum(x, y, dim);
    else
        dot = hnswRvvQ8Direct(x, y, dim);
    scale_product = scale_a * scale_b;
    distance = 1.0f - dot * scale_product;
    if (distance < 0) return 0;
    if (distance > 2) return 2;
    return distance;
}

__attribute__((noinline)) float hnswRvvQ8Distance(const int8_t *x,
        const int8_t *y, uint32_t dim, float range_a, float range_b) {
    redisRvvCoverageRecord(REDIS_RVV_COVERAGE_HNSW_Q8, dim, 1);
    return hnswRvvQ8DistanceImpl(x, y, dim, range_a / 127.0f,
                                 range_b / 127.0f);
}

__attribute__((noinline)) float hnswRvvQ8DistanceScaled(const int8_t *x,
        const int8_t *y, uint32_t dim, float scale_a, float scale_b) {
    redisRvvCoverageRecord(REDIS_RVV_COVERAGE_HNSW_Q8, dim, 1);
    return hnswRvvQ8DistanceImpl(x, y, dim, scale_a, scale_b);
}

__attribute__((noinline)) float hnswRvvBinDistance(const uint64_t *x,
        const uint64_t *y, uint32_t dim) {
    redisRvvCoverageRecord(REDIS_RVV_COVERAGE_HNSW_BIN, dim, 1);
    if (!dim) return 0.0f;
    return (float)hnswRvvBinPopcount(x, y, dim) * 2.0f / dim;
}



__attribute__((noinline)) float hnswRvvNormalize(float *x, uint32_t dim) {
    redisRvvCoverageRecord(REDIS_RVV_COVERAGE_HNSW_NORMALIZE, dim, 1);
    return hnswRvvNormalizeImpl(x, dim);
}

__attribute__((noinline)) void hnswRvvNormalizeExact(float *x, uint32_t dim,
        float l2) {
    redisRvvCoverageRecord(REDIS_RVV_COVERAGE_HNSW_NORMALIZE, dim, 1);
    hnswRvvNormalizeExactImpl(x, dim, l2);
}
#else
int hnswRvvFloatEnabled(uint32_t dim) {
    (void)dim;
    return 0;
}

int hnswRvvQ8Enabled(uint32_t dim) {
    (void)dim;
    return 0;
}


int hnswRvvBinEnabled(uint32_t dim) {
    (void)dim;
    return 0;
}


int hnswRvvNormalizeEnabled(uint32_t dim) {
    (void)dim;
    return 0;
}

int hnswRvvNormalizeExactEnabled(uint32_t dim) {
    (void)dim;
    return 0;
}

float hnswRvvFloatDistance(const float *x, const float *y, uint32_t dim) {
    (void)x;
    (void)y;
    (void)dim;
    return 0.0f;
}

float hnswRvvQ8Distance(const int8_t *x, const int8_t *y, uint32_t dim,
        float range_a, float range_b) {
    (void)x;
    (void)y;
    (void)dim;
    (void)range_a;
    (void)range_b;
    return 0.0f;
}

float hnswRvvQ8DistanceScaled(const int8_t *x, const int8_t *y, uint32_t dim,
        float scale_a, float scale_b) {
    (void)x;
    (void)y;
    (void)dim;
    (void)scale_a;
    (void)scale_b;
    return 0.0f;
}

float hnswRvvBinDistance(const uint64_t *x, const uint64_t *y, uint32_t dim) {
    (void)x;
    (void)y;
    (void)dim;
    return 0.0f;
}



float hnswRvvNormalize(float *x, uint32_t dim) {
    (void)x;
    (void)dim;
    return 0.0f;
}

void hnswRvvNormalizeExact(float *x, uint32_t dim, float l2) {
    (void)x;
    (void)dim;
    (void)l2;
}

#endif
