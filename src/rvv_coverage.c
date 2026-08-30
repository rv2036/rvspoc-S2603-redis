#include "server.h"
#include "rvv_coverage.h"
#include "rvv_runtime.h"

#include <stdint.h>

#define REDIS_RVV_COVERAGE_BUCKETS 6

typedef struct redisRvvCoverageCounter {
    const char *name;
    uint64_t calls_total;
    uint64_t calls_rvv;
    uint64_t calls_scalar;
    uint64_t bytes_total;
    uint64_t bytes_rvv;
    uint64_t bytes_scalar;
    uint64_t max_len;
    uint64_t bucket_calls[REDIS_RVV_COVERAGE_BUCKETS];
    uint64_t bucket_rvv_calls[REDIS_RVV_COVERAGE_BUCKETS];
} redisRvvCoverageCounter;

static const char *redisRvvCoverageBucketLabels[REDIS_RVV_COVERAGE_BUCKETS] = {
    "0-31", "32-63", "64-127", "128-255", "256-1023", "1024+"
};

static redisRvvCoverageCounter redisRvvCoverageCounters[REDIS_RVV_COVERAGE_PATH_COUNT] = {
    {.name = "resp_scan"},
    {.name = "lzf_match"},
    {.name = "hll_dense_merge"},
    {.name = "hll_dense_compress"},
    {.name = "bitcount"},
    {.name = "bitpos"},
    {.name = "bitop_basic"},
    {.name = "bitop_extended"},
    {.name = "hll_dense_decode"},
    {.name = "hnsw_fp32"},
    {.name = "hnsw_q8"},
    {.name = "hnsw_bin"},
    {.name = "hnsw_normalize"},
};

static size_t redisRvvCoverageBucketForLen(size_t len) {
    if (len < 32) return 0;
    if (len < 64) return 1;
    if (len < 128) return 2;
    if (len < 256) return 3;
    if (len < 1024) return 4;
    return 5;
}

static double redisRvvCoveragePercent(uint64_t numerator, uint64_t denominator) {
    if (denominator == 0) return 0;
    return ((double)numerator * 100.0) / (double)denominator;
}

static sds redisRvvCoverageAppendBuckets(sds info, const char *name,
        const char *suffix, uint64_t buckets[REDIS_RVV_COVERAGE_BUCKETS]) {
    int i;

    info = sdscatprintf(info, "s2603_%s_%s:", name, suffix);
    for (i = 0; i < REDIS_RVV_COVERAGE_BUCKETS; i++) {
        info = sdscatprintf(info, "%s%s=%llu",
            (i == 0) ? "" : ",",
            redisRvvCoverageBucketLabels[i],
            (unsigned long long)buckets[i]);
    }
    return sdscat(info, "\r\n");
}

void redisRvvCoverageRecord(redisRvvCoveragePath path, size_t len, int used_rvv) {
    redisRvvCoverageCounter *counter;
    size_t bucket;

    if ((unsigned)path >= REDIS_RVV_COVERAGE_PATH_COUNT) return;

    counter = &redisRvvCoverageCounters[path];
    bucket = redisRvvCoverageBucketForLen(len);

    counter->calls_total++;
    counter->bytes_total += len;
    counter->bucket_calls[bucket]++;
    if (len > counter->max_len) counter->max_len = len;

    if (used_rvv) {
        counter->calls_rvv++;
        counter->bytes_rvv += len;
        counter->bucket_rvv_calls[bucket]++;
    } else {
        counter->calls_scalar++;
        counter->bytes_scalar += len;
    }
}

sds redisRvvCoverageAppendInfoSection(sds info) {
    uint64_t total_calls = 0;
    uint64_t total_rvv_calls = 0;
    uint64_t total_bytes = 0;
    uint64_t total_rvv_bytes = 0;
    size_t runtime_vlen = redisRvvVlenBytes();
    int runtime_rvv = redisRvvAvailable();
    int i;

    info = sdscat(info, "# S2603\r\n");
#ifdef __riscv_vector
    info = sdscat(info, "s2603_compiled_with_rvv:1\r\n");
#else
    info = sdscat(info, "s2603_compiled_with_rvv:0\r\n");
#endif
    info = sdscatprintf(info,
        "s2603_runtime_rvv_available:%d\r\n"
        "s2603_runtime_vlen_bytes:%zu\r\n"
        "s2603_paths:%d\r\n",
        runtime_rvv,
        runtime_vlen,
        REDIS_RVV_COVERAGE_PATH_COUNT);

    for (i = 0; i < REDIS_RVV_COVERAGE_PATH_COUNT; i++) {
        total_calls += redisRvvCoverageCounters[i].calls_total;
        total_rvv_calls += redisRvvCoverageCounters[i].calls_rvv;
        total_bytes += redisRvvCoverageCounters[i].bytes_total;
        total_rvv_bytes += redisRvvCoverageCounters[i].bytes_rvv;
    }

    info = sdscatprintf(info,
        "s2603_total_calls:%llu\r\n"
        "s2603_total_calls_rvv:%llu\r\n"
        "s2603_total_calls_scalar:%llu\r\n"
        "s2603_total_call_ratio:%.2f\r\n"
        "s2603_total_bytes:%llu\r\n"
        "s2603_total_bytes_rvv:%llu\r\n"
        "s2603_total_bytes_scalar:%llu\r\n"
        "s2603_total_byte_ratio:%.2f\r\n",
        (unsigned long long)total_calls,
        (unsigned long long)total_rvv_calls,
        (unsigned long long)(total_calls - total_rvv_calls),
        redisRvvCoveragePercent(total_rvv_calls, total_calls),
        (unsigned long long)total_bytes,
        (unsigned long long)total_rvv_bytes,
        (unsigned long long)(total_bytes - total_rvv_bytes),
        redisRvvCoveragePercent(total_rvv_bytes, total_bytes));

    for (i = 0; i < REDIS_RVV_COVERAGE_PATH_COUNT; i++) {
        redisRvvCoverageCounter *counter = &redisRvvCoverageCounters[i];

        info = sdscatprintf(info,
            "s2603_%s_calls_total:%llu\r\n"
            "s2603_%s_calls_rvv:%llu\r\n"
            "s2603_%s_calls_scalar:%llu\r\n"
            "s2603_%s_call_ratio:%.2f\r\n"
            "s2603_%s_bytes_total:%llu\r\n"
            "s2603_%s_bytes_rvv:%llu\r\n"
            "s2603_%s_bytes_scalar:%llu\r\n"
            "s2603_%s_byte_ratio:%.2f\r\n"
            "s2603_%s_max_len:%llu\r\n",
            counter->name, (unsigned long long)counter->calls_total,
            counter->name, (unsigned long long)counter->calls_rvv,
            counter->name, (unsigned long long)counter->calls_scalar,
            counter->name, redisRvvCoveragePercent(counter->calls_rvv, counter->calls_total),
            counter->name, (unsigned long long)counter->bytes_total,
            counter->name, (unsigned long long)counter->bytes_rvv,
            counter->name, (unsigned long long)counter->bytes_scalar,
            counter->name, redisRvvCoveragePercent(counter->bytes_rvv, counter->bytes_total),
            counter->name, (unsigned long long)counter->max_len);
        info = redisRvvCoverageAppendBuckets(info, counter->name, "len_buckets", counter->bucket_calls);
        info = redisRvvCoverageAppendBuckets(info, counter->name, "rvv_len_buckets", counter->bucket_rvv_calls);
    }

    return info;
}
