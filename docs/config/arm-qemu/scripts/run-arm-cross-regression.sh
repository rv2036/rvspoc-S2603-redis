#!/bin/sh
# S2603 ARM same-breadth regression (aarch64 via cross-compile + QEMU
# user-mode, no Docker binfmt required).
#
# Usage:
#   run-arm-cross-regression.sh <source_package.tar.gz> <results_dir>
#
# Builds the frozen source package with aarch64-linux-gnu-gcc (scalar), wraps
# the binaries in qemu-aarch64 launchers, and runs the same unit breadth as
# the RISC-V required matrix (protocol/bitops/hyperloglog) plus the
# string/incr/expire/keyspace/dump units of the historical ARM baseline.
set -eu

src_pkg=${1:?usage: run-arm-cross-regression.sh <source_package.tar.gz> <results_dir>}
results_dir=${2:?usage: run-arm-cross-regression.sh <source_package.tar.gz> <results_dir>}
tree=/work/arm-tree
jobs=${S2603_BUILD_JOBS:-4}
units=${S2603_ARM_UNITS:-"unit/protocol unit/bitops unit/hyperloglog unit/type/string unit/type/incr unit/expire unit/keyspace unit/dump"}

rm -rf "$tree"
mkdir -p "$tree" "$results_dir"
status=0

capture() {
  name=$1
  shift
  set +e
  "$@" >"$results_dir/$name.out" 2>"$results_dir/$name.err"
  rc=$?
  set -e
  printf '%s\n' "$rc" >"$results_dir/$name.exit"
  [ "$rc" -eq 0 ] || status=1
  return "$rc"
}

{
  echo "arch=$(uname -m)"
  echo "target=aarch64"
  echo "gcc=$($(command -v aarch64-linux-gnu-gcc) -dumpfullversion 2>/dev/null || aarch64-linux-gnu-gcc -dumpversion)"
  echo "qemu=$(qemu-aarch64 --version | head -1)"
  echo "tclsh=$(echo 'puts $tcl_patchLevel' | tclsh)"
  echo "nproc=$(nproc)"
  echo "date=$(date -Is)"
  echo "source_pkg_sha256=$(sha256sum "$src_pkg" | cut -d' ' -f1)"
} >"$results_dir/platform.env"
echo "skipped_test=MEMORY USAGE - STRINGS (QEMU allocator floor)" >>"$results_dir/platform.env"

mkdir -p "$tree/src"
tar -xzf "$src_pkg" -C "$tree"
found=$(find "$tree" -maxdepth 2 -name runtest -type f | head -1)
[ -n "$found" ] || { echo "source tree not found" >&2; exit 2; }
tree_root=$(dirname "$found")

sed -i 's/\r$//' "$tree_root/runtest" "$tree_root/runtest-cluster" "$tree_root/runtest-sentinel" "$tree_root/src/mkreleasehdr.sh" 2>/dev/null || true
find "$tree_root/tests" -type f -name '*.tcl' -exec sed -i 's/\r$//' {} +
chmod +x "$tree_root/runtest" "$tree_root/runtest-cluster" "$tree_root/runtest-sentinel" "$tree_root/src/mkreleasehdr.sh" 2>/dev/null || true

capture build make -C "$tree_root/src" -j"$jobs" \
  MALLOC=libc BUILD_TLS=no OPT=-O3 \
  CC=aarch64-linux-gnu-gcc AR=aarch64-linux-gnu-ar RANLIB=aarch64-linux-gnu-ranlib \
  redis-server redis-cli redis-benchmark redis-check-rdb redis-check-aof

wrap() {
  name=$1
  [ -f "$tree_root/src/$name" ] || return 0
  if head -n 1 "$tree_root/src/$name" 2>/dev/null | grep -q '^#!/bin/sh$'; then
    return 0
  fi
  mv "$tree_root/src/$name" "$tree_root/src/$name.arm"
  cat >"$tree_root/src/$name" <<EOF
#!/bin/sh
exec qemu-aarch64 -L /usr/aarch64-linux-gnu "\$(dirname "\$0")/$name.arm" "\$@"
EOF
  chmod +x "$tree_root/src/$name" "$tree_root/src/$name.arm"
}

for name in redis-server redis-sentinel redis-cli redis-benchmark redis-check-rdb redis-check-aof; do
  wrap "$name"
done

capture file-redis-server file "$tree_root/src/redis-server.arm"
capture no-rvv-symbols sh -c "! grep -rn '__riscv_vector' '$tree_root/src'/*.o 2>/dev/null"

capture version sh -c "'$tree_root/src/redis-server' --version"

# QEMU user-mode trips the ARM64-COW-BUG probe, and its allocator reports a
# smaller minimum for the upstream memory-size assertion. Keep both exceptions
# explicit in the archived command/output; no persistence timing is drawn here.
extra_config='--config ignore-warnings ARM64-COW-BUG --skiptest "MEMORY USAGE - STRINGS"'

for u in $units; do
  tag=$(echo "$u" | tr '/' '-')
  capture "$tag" sh -c "cd '$tree_root' && ./runtest --clients 2 --single $u $extra_config --dump-logs"
done

printf '%s\n' "$status" >"$results_dir/overall.exit"
echo "OVERALL=$status"
exit "$status"
