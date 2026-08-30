#!/usr/bin/env python3
import socket
import sys
import time

port = int(sys.argv[1])
key_count = int(sys.argv[2])
members = int(sys.argv[3])
queries = int(sys.argv[4])
operation = sys.argv[5]

def command(*parts):
    return b"*%d\r\n" % len(parts) + b"".join(
        b"$%d\r\n%s\r\n" % (len(part), part) for part in parts)

def line(sock):
    data = b""
    while not data.endswith(b"\r\n"):
        chunk = sock.recv(128)
        if not chunk:
            raise RuntimeError("unexpected EOF")
        data += chunk
    return data

keys = [f"s2603-hll-{index}".encode() for index in range(key_count)]
with socket.create_connection(("127.0.0.1", port), timeout=30) as sock:
    for key_index, key in enumerate(keys):
        for base in range(0, members, 256):
            batch = [f"member:{key_index}:{member}".encode()
                     for member in range(base, min(base + 256, members))]
            sock.sendall(command(b"PFADD", key, *batch))
            if not line(sock).startswith(b":"):
                raise RuntimeError("PFADD failed")

    started = time.monotonic()
    latencies = []
    for _ in range(queries):
        request_started = time.perf_counter_ns()
        if operation == "count":
            sock.sendall(command(b"PFCOUNT", *keys))
            expected = b":"
        elif operation == "merge":
            sock.sendall(command(b"PFMERGE", b"s2603-hll-dest", *keys))
            expected = b"+OK"
        else:
            raise ValueError("operation must be count or merge")
        if not line(sock).startswith(expected):
            raise RuntimeError("HLL operation failed")
        latencies.append(time.perf_counter_ns() - request_started)
    elapsed = time.monotonic() - started

latencies.sort()
p99_us = latencies[(len(latencies) * 99 + 99) // 100 - 1] / 1000
print("HLL_PROFILE operation=%s keys=%d members=%d queries=%d qps=%.2f p99_us=%.3f elapsed_s=%.6f" %
      (operation, key_count, members, queries, queries / elapsed, p99_us, elapsed))
