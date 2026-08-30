#ifndef REDIS_RVV_COVERAGE_H
#define REDIS_RVV_COVERAGE_H

#include <stddef.h>

/* REDIS_RVV_COVERAGE_LZF_COPY_DISJOINT was retired on 2026-07-26: the RVV
 * disjoint-copy path it counted measurably cost RDB LOAD server CPU (+6.25%,
 * reproducible across all three pairs) with no upside, so the path was deleted
 * rather than kept for coverage. See the note at the top of src/lzf_d.c. */
typedef enum redisRvvCoveragePath {
    REDIS_RVV_COVERAGE_RESP_SCAN = 0,
    REDIS_RVV_COVERAGE_LZF_MATCH,
    REDIS_RVV_COVERAGE_HLL_DENSE_MERGE,
    REDIS_RVV_COVERAGE_HLL_DENSE_COMPRESS,
    REDIS_RVV_COVERAGE_BITCOUNT,
    REDIS_RVV_COVERAGE_BITPOS,
    REDIS_RVV_COVERAGE_BITOP_BASIC,
    REDIS_RVV_COVERAGE_BITOP_EXTENDED,
    REDIS_RVV_COVERAGE_HLL_DENSE_DECODE,
    REDIS_RVV_COVERAGE_HNSW_FP32,
    REDIS_RVV_COVERAGE_HNSW_Q8,
    REDIS_RVV_COVERAGE_HNSW_BIN,
    REDIS_RVV_COVERAGE_HNSW_NORMALIZE,
    REDIS_RVV_COVERAGE_PATH_COUNT
} redisRvvCoveragePath;

#if defined(REDIS_RVV_COVERAGE) && (defined(__REDIS_H) || defined(REDIS_RVV_COVERAGE_NEEDS_RECORD))
void redisRvvCoverageRecord(redisRvvCoveragePath path, size_t len, int used_rvv);
#else
static inline void redisRvvCoverageRecord(redisRvvCoveragePath path, size_t len, int used_rvv) {
    (void)path;
    (void)len;
    (void)used_rvv;
}
#endif

#if defined(REDIS_RVV_COVERAGE) && defined(__REDIS_H)
#include "sds.h"
sds redisRvvCoverageAppendInfoSection(sds info);
#endif

#endif
