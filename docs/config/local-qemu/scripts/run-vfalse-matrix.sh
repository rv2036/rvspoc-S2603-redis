#!/bin/sh
# S2603 "no-V hardware" contract matrix (QEMU_CPU=rv64,v=false).
#
# Runs the three RVV-sensitive units, the LZF differential and an RDB/XXH3
# digest smoke under v=false for both variants, then archives a full-binary
# vector-instruction audit (total / inside-helper / outside-helper).
#
# Usage:
#   run-vfalse-matrix.sh <source_root> <results_dir> [rvv_tree] [scalar_tree] [native_dir]
#
# - <rvv_tree>/<scalar_tree> default to the required-check cache trees
#   (/cache/required-checks/rvv and /cache/required-checks/scalar).
# - When <native_dir> is given (shared-board GCC14.2 re-check mode), its
#   redis-* ELF files are staged into a fresh work tree together with the
#   host libraries (libsystemd/libcap) and run through qemu-riscv64 with
#   LD_LIBRARY_PATH pointing at <native_dir>.
set -eu

source_root=${1:-/source}
results_dir=${2:?usage: run-vfalse-matrix.sh <source_root> <results_dir> [rvv_tree] [scalar_tree] [native_dir]}
rvv_tree=${3:-/cache/required-checks/rvv}
scalar_tree=${4:-/cache/required-checks/scalar}
native_dir=${5:-}
vfalse_cpu='rv64,v=false'

mkdir -p "$results_dir/vector-audit"
rm -f "$results_dir/vfalse-summary.txt"

# ---------- unit regression ----------
run_units() {
  label=$1
  tree=$2
  for unit_name in protocol bitops hyperloglog; do
    out="$results_dir/vfalse-$label-$unit_name.out"
    if ( cd "$tree" && env QEMU_CPU="$vfalse_cpu" ./runtest --single "unit/$unit_name" --verbose --dump-logs ) >"$out" 2>&1; then
      echo "PASS vfalse-$label-$unit_name" >>"$results_dir/vfalse-summary.txt"
    else
      echo "FAIL vfalse-$label-$unit_name" >>"$results_dir/vfalse-summary.txt"
      return 1
    fi
  done
}

# ---------- LZF differential under v=false ----------
lzf_diff() {
  label=$1
  out="$results_dir/vfalse-$label-lzf.out"
  if env QEMU_CPU="$vfalse_cpu" S2603_MARCH='rv64gc' S2603_WORK_ROOT="/work/lzf-$label" \
      /bin/sh "$source_root/docs/config/local-qemu/scripts/lzf-differential.sh" "$source_root" >"$out" 2>&1; then
    echo "PASS vfalse-$label-lzf" >>"$results_dir/vfalse-summary.txt"
  else
    echo "FAIL vfalse-$label-lzf" >>"$results_dir/vfalse-summary.txt"
    return 1
  fi
}

# ---------- RDB/XXH3 digest smoke under v=false ----------
digest_smoke() {
  label=$1
  tree=$2
  port=$3
  workdir="/work/digest-$label"
  out="$results_dir/vfalse-$label-digest.out"
  rm -rf "$workdir"
  mkdir -p "$workdir"
  {
    echo "=== $label digest/xxh smoke ==="
    ( cd "$tree" && env QEMU_CPU="$vfalse_cpu" \
        ./src/redis-server --port "$port" --save '' --appendonly no \
        --daemonize yes --dir "$workdir" --dbfilename dump.rdb \
        --enable-debug-command local --bind 127.0.0.1 )
    i=0
    while [ "$i" -lt 50 ]; do
      if ( cd "$tree" && env QEMU_CPU="$vfalse_cpu" ./src/redis-cli -p "$port" PING ) 2>/dev/null | grep -q PONG; then
        break
      fi
      i=$((i+1))
      sleep 0.2
    done
    ( cd "$tree" && env QEMU_CPU="$vfalse_cpu" ./src/redis-cli -p "$port" SET k1 "value-1" )
    ( cd "$tree" && env QEMU_CPU="$vfalse_cpu" ./src/redis-cli -p "$port" SET k2 "value-2" )
    ( cd "$tree" && env QEMU_CPU="$vfalse_cpu" ./src/redis-cli -p "$port" SET k3 "value-3" )
    echo -n 'DEBUG DIGEST: '
    ( cd "$tree" && env QEMU_CPU="$vfalse_cpu" ./src/redis-cli -p "$port" DEBUG DIGEST )
    echo -n 'SAVE: '
    ( cd "$tree" && env QEMU_CPU="$vfalse_cpu" ./src/redis-cli -p "$port" SAVE )
    echo -n 'dump.rdb sha256: '
    sha256sum "$workdir/dump.rdb"
    ( cd "$tree" && env QEMU_CPU="$vfalse_cpu" ./src/redis-cli -p "$port" SHUTDOWN NOSAVE ) || true
  } >"$out" 2>&1
  if grep -q '^dump.rdb sha256: ' "$out"; then
    echo "PASS vfalse-$label-digest" >>"$results_dir/vfalse-summary.txt"
  else
    echo "FAIL vfalse-$label-digest" >>"$results_dir/vfalse-summary.txt"
    return 1
  fi
}

# ---------- full-binary vector audit ----------
audit_binary() {
  label=$1
  elf=$2
  if [ ! -f "$elf" ]; then
    echo "FAIL audit-$label (missing $elf)" >>"$results_dir/vfalse-summary.txt"
    return 1
  fi
  sha256sum "$elf" >"$results_dir/vector-audit/redis-server-$label.sha256"
  riscv64-linux-gnu-objdump -d "$elf" >"$results_dir/vector-audit/redis-server-$label.disasm.txt"
  riscv64-linux-gnu-readelf -sW "$elf" | \
    grep -E ' (lzfMatchLengthRvv|redisRespScanFindByteRvv|redisBitposRvv|bitopCommandRvv[^ ]*|redisPopCountRvv[^ ]*|hll[^ ]*Rvv|hnswRvv[^ ]*|redisRvv[^ ]*|s2603Rvv[^ ]*)$' \
    >"$results_dir/vector-audit/helper-symbols-$label.txt" || true
  grep -E '^\s+[0-9a-f]+:\s+[0-9a-f]+\s+v[a-z0-9]' \
    "$results_dir/vector-audit/redis-server-$label.disasm.txt" \
    >"$results_dir/vector-audit/vector-instructions-$label.txt" || true
  python3 - "$label" "$results_dir" <<'PYEOF'
import re, sys

label, results = sys.argv[1], sys.argv[2]
helpers = []
with open("%s/vector-audit/helper-symbols-%s.txt" % (results, label)) as f:
    for line in f:
        parts = line.split()
        if len(parts) < 7:
            continue
        # readelf -sW format: Num: Value Size Type Bind Vis Ndx Name
        addr, size, name = int(parts[1], 16), int(parts[2], 16), parts[-1]
        helpers.append((addr, addr + size, name))
vec = []
with open("%s/vector-audit/vector-instructions-%s.txt" % (results, label)) as f:
    for line in f:
        m = re.match(r'\s+([0-9a-f]+):', line)
        if m:
            vec.append(int(m.group(1), 16))
outside = [a for a in vec if not any(s <= a < e for s, e, n in helpers)]
with open("%s/vector-audit/audit-%s.txt" % (results, label), "w") as f:
    f.write("total=%d inside=%d outside=%d\n" % (len(vec), len(vec) - len(outside), len(outside)))
    for a in outside:
        f.write("OUTSIDE %08x\n" % a)
print("%s: total=%d inside=%d outside=%d" % (label, len(vec), len(vec) - len(outside), len(outside)))
PYEOF
  if ! grep -q '^OUTSIDE ' "$results_dir/vector-audit/audit-$label.txt"; then
    echo "PASS audit-$label" >>"$results_dir/vfalse-summary.txt"
  else
    echo "FAIL audit-$label" >>"$results_dir/vfalse-summary.txt"
    return 1
  fi
}

# ---------- native staging (shared-board GCC14.2 re-check) ----------
stage_native() {
  label=$1
  src_dir=$2
  tree="/work/native-$label"
  rm -rf "$tree"
  mkdir -p "$tree/src" "$tree/tests" "$tree/utils"
  cp -r "$scalar_tree/tests/." "$tree/tests/"
  cp -r "$scalar_tree/utils/." "$tree/utils/"
  cp "$scalar_tree/runtest" "$scalar_tree/tests/assets" "$tree/" 2>/dev/null || true
  for name in redis-server redis-cli redis-benchmark redis-sentinel redis-check-rdb redis-check-aof; do
    if [ -f "$src_dir/$name" ]; then
      cp "$src_dir/$name" "$tree/src/$name.riscv"
      cat >"$tree/src/$name" <<EOF
#!/bin/sh
exec qemu-riscv64 -L /usr/riscv64-linux-gnu -E LD_LIBRARY_PATH=$src_dir -cpu "$vfalse_cpu" "\$(dirname "\$0")/$name.riscv" "\$@"
EOF
      chmod +x "$tree/src/$name" "$tree/src/$name.riscv"
    fi
  done
  cp -r "$scalar_tree/src/redisassert.h" "$scalar_tree/src/crcspeed.h" "$scalar_tree/src/redismodule.h" "$tree/src/" 2>/dev/null || true
  printf '%s\n' "$tree"
}

if [ -n "$native_dir" ]; then
  rvv_tree=$(stage_native hybrid "$native_dir")
  scalar_tree=$rvv_tree
fi

run_units rvv "$rvv_tree"
run_units scalar "$scalar_tree"
lzf_diff rvv
digest_smoke rvv "$rvv_tree" 7801
digest_smoke scalar "$scalar_tree" 7802

# digest equality check: same dataset must produce the same 40-hex DEBUG
# DIGEST. The dump.rdb SHA256 is archived per variant but NOT compared
# across variants (RDB embeds volatile aux fields such as ctime/used-mem).
rvv_digest=$(grep '^DEBUG DIGEST: ' "$results_dir/vfalse-rvv-digest.out" | awk '{print $3}')
scalar_digest=$(grep '^DEBUG DIGEST: ' "$results_dir/vfalse-scalar-digest.out" | awk '{print $3}')
if [ -n "$rvv_digest" ] && [ "$rvv_digest" = "$scalar_digest" ]; then
  echo "PASS digest-equality ($rvv_digest)" >>"$results_dir/vfalse-summary.txt"
else
  echo "FAIL digest-equality (rvv=$rvv_digest scalar=$scalar_digest)" >>"$results_dir/vfalse-summary.txt"
fi

if [ -n "$native_dir" ]; then
  audit_binary rvv "/work/native-hybrid/src/redis-server.riscv"
else
  audit_binary rvv "$(ls "$rvv_tree/src/redis-server.riscv" 2>/dev/null || printf '%s/src/redis-server' "$rvv_tree")"
  audit_binary scalar "$(ls "$scalar_tree/src/redis-server.riscv" 2>/dev/null || printf '%s/src/redis-server' "$scalar_tree")"
fi

echo "=== summary ==="
cat "$results_dir/vfalse-summary.txt"
