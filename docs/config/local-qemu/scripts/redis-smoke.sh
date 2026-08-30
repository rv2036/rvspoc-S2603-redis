#!/bin/sh
set -eu

redis_root=${1:?usage: redis-smoke <redis-build-dir> <result-dir>}
result_dir=${2:?usage: redis-smoke <redis-build-dir> <result-dir>}
port=${REDIS_PORT:-16379}
server_bin="$redis_root/src/redis-server"
cli_bin="$redis_root/src/redis-cli"

[ -f "$server_bin.riscv" ] && server_bin="$server_bin.riscv"
[ -f "$cli_bin.riscv" ] && cli_bin="$cli_bin.riscv"
mkdir -p "$result_dir"

qemu-rvv "$server_bin" --bind 127.0.0.1 --port "$port" --save '' --appendonly no >"$result_dir/server.out" 2>"$result_dir/server.err" &
server_pid=$!
cleanup() {
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

i=0
while [ "$i" -lt 50 ]; do
    if qemu-rvv "$cli_bin" -p "$port" ping >"$result_dir/ping.out" 2>"$result_dir/ping.err"; then
        break
    fi
    i=$((i + 1))
    sleep 0.1
done

test "$i" -lt 50
qemu-rvv "$cli_bin" -p "$port" set s2603:smoke rvv >"$result_dir/set.out"
qemu-rvv "$cli_bin" -p "$port" get s2603:smoke >"$result_dir/get.out"
test "$(cat "$result_dir/get.out")" = rvv

if [ "${S2603_EXPECT_RVV_COVERAGE:-0}" = 1 ]; then
    qemu-rvv "$cli_bin" --raw -p "$port" info s2603 >"$result_dir/info-s2603.txt"
    grep -q '^# S2603' "$result_dir/info-s2603.txt"
    grep -q '^s2603_compiled_with_rvv:1' "$result_dir/info-s2603.txt"
fi
