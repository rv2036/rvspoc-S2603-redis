#!/usr/bin/env python3
import socket
import sys
import time

port, count, size, mode = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]

def command(*parts):
    return b"*%d\r\n" % len(parts) + b"".join(
        b"$%d\r\n%s\r\n" % (len(part), part) for part in parts)

def reply(sock):
    data = b""
    while not data.endswith(b"\r\n"):
        chunk = sock.recv(64)
        if not chunk:
            raise RuntimeError("unexpected EOF")
        data += chunk
    if data != b"+OK\r\n":
        raise RuntimeError("unexpected reply: %r" % data)

def value(index):
    if mode == "repeat":
        return b"R" * size
    if mode == "period":
        return bytes((index + offset) % 31 for offset in range(size))
    if mode == "random":
        state = index + 1
        data = bytearray(size)
        for offset in range(size):
            state = (1103515245 * state + 12345) & 0x7fffffff
            data[offset] = state >> 23
        return bytes(data)
    raise ValueError("mode must be repeat, period, or random")

started = time.monotonic()
with socket.create_connection(("127.0.0.1", port), timeout=30) as sock:
    for index in range(count):
        key = ("s2603:%s:%08d" % (mode, index)).encode()
        sock.sendall(command(b"SET", key, value(index)))
        reply(sock)
elapsed = time.monotonic() - started
print("PERSISTENCE_DATASET mode=%s keys=%d value_bytes=%d elapsed_s=%.6f" %
      (mode, count, size, elapsed))
