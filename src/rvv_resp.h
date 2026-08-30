/*
 * Copyright (c) 2009-Present, Redis Ltd.
 * All rights reserved.
 *
 * Copyright (c) 2024-present, Valkey contributors.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 */

#ifndef REDIS_RVV_RESP_H
#define REDIS_RVV_RESP_H

#include <stddef.h>

/* The implementation is built in a separate RVV translation unit so the
 * rest of networking.c keeps the normal scalar compiler/string-op settings. */
char *redisRespScanFindByteRvv(const char *buf, size_t len,
    unsigned char needle, int stop_at_nul);

#endif
