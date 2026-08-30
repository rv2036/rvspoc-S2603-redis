#!/bin/sh
# S2603: function-level attribution for the memtier serving path.
# Earlier rounds reported "perf record: no samples"; that used the default
# hardware cycle event, which this kernel does not expose. cpu-clock is the
# hrtimer software event and works unprivileged, so it gives us a usable
# user-space profile even on a contended board.
set -u

case_dir=${S2603_REMOTE_CASE_DIR:-$HOME/riscv-experiments/s2603-active}
out=${1:-"$case_dir/logs/micro-profile"}
variant=${2:-scalar}
scenario=${3:-base}
secs=${4:-20}
export TMPDIR="$case_dir/tmp"
mkdir -p "$TMPDIR"

# This is a shared board. Keep every temporary profile file under the one
# approved case directory; local RESULT_IDs, not remote directory names,
# separate experiments. Reject lexical escapes before mkdir -p or rm -rf.
case "/$out/" in
  *"/../"*|*"/./"*) echo "profile output must not contain . or .." >&2; exit 2 ;;
esac
case "$out" in
  "$case_dir"/logs|"$case_dir"/logs/*) ;;
  *) echo "profile output must be below $case_dir/logs" >&2; exit 2 ;;
esac
[ -d "$case_dir" ] || { echo "missing active case: $case_dir" >&2; exit 2; }
case "$secs" in
  ''|*[!0-9]*) echo "seconds must be an integer in [5,60]" >&2; exit 2 ;;
esac
[ "$secs" -ge 5 ] && [ "$secs" -le 60 ] || { echo "seconds must be in [5,60]" >&2; exit 2; }

case "$variant" in
  scalar) tree=$case_dir/r-s ;;
  rvv)    tree=$case_dir/r-v ;;
  *) echo "bad variant" >&2; exit 2 ;;
esac

case "$scenario" in
  base)     threads=1; clients=50; pipe=1;   dsize=64;    keys=4096 ;;
  high)     threads=4; clients=50; pipe=16;  dsize=4096;  keys=4096 ;;
  pipeline) threads=1; clients=1;  pipe=128; dsize=4096;  keys=4096 ;;
  large)    threads=1; clients=10; pipe=16;  dsize=65536; keys=512 ;;
  *) echo "bad scenario" >&2; exit 2 ;;
esac

cli=$case_dir/r-v/src/redis-cli
memtier=$case_dir/tools/memtier_benchmark
[ -x "$memtier" ] || { echo "missing memtier at $memtier" >&2; exit 3; }

mkdir -p "$out"
port=26311
rundir=$out/run-$variant-$scenario
rm -rf "$rundir"; mkdir -p "$rundir"

"$tree/src/redis-server" --port "$port" --bind 127.0.0.1 --save '' --appendonly no \
  --daemonize no --dir "$rundir" --protected-mode no --io-threads 1 \
  >"$rundir/server.log" 2>&1 &
srv=$!
trap 'kill $srv 2>/dev/null' EXIT INT TERM

i=0
while [ $i -lt 60 ]; do
  if [ "$("$cli" -p "$port" --raw PING 2>/dev/null)" = "PONG" ]; then break; fi
  i=$((i+1)); sleep 1
done
[ "$("$cli" -p "$port" --raw PING 2>/dev/null)" = "PONG" ] || { echo "server not ready" >&2; exit 4; }

prefix="prof-$scenario-"
"$memtier" --server=127.0.0.1 --port="$port" --protocol=redis --threads=1 --clients=1 \
  --ratio=1:0 --pipeline=16 --data-size="$dsize" --key-minimum=1 --key-maximum="$keys" \
  --key-pattern=S:S --key-prefix="$prefix" --requests="$keys" >"$rundir/warm.out" 2>&1 || exit 5

# perf on the server only; memtier runs on separate cores so the two do not
# fight for the same hart while we sample.
perf record -e cpu-clock -F 499 -g --call-graph dwarf,4096 -o "$rundir/perf.data" -p "$srv" -- \
  taskset -c 4,5,6,7 "$memtier" --server=127.0.0.1 --port="$port" --protocol=redis \
  --threads="$threads" --clients="$clients" --ratio=1:1 --pipeline="$pipe" --data-size="$dsize" \
  --key-minimum=1 --key-maximum="$keys" --key-pattern=R:R --key-prefix="$prefix" \
  --test-time="$secs" --json-out-file="$rundir/memtier.json" >"$rundir/memtier.out" 2>&1
rc=$?
echo "perf_rc=$rc"

"$cli" -p "$port" INFO commandstats >"$rundir/commandstats.txt" 2>&1 || true
"$cli" -p "$port" SHUTDOWN NOSAVE >/dev/null 2>&1 || true
wait $srv 2>/dev/null
trap - EXIT INT TERM

perf report -i "$rundir/perf.data" --stdio --no-children -g none --percent-limit 0.3 \
  >"$rundir/perf-flat.txt" 2>"$rundir/perf-report.err" || true
perf report -i "$rundir/perf.data" --stdio --children -g none --percent-limit 1.0 \
  >"$rundir/perf-cum.txt" 2>>"$rundir/perf-report.err" || true

echo "=== flat (self) top ==="
head -45 "$rundir/perf-flat.txt"
echo "=== memtier summary ==="
grep -iE "^Totals|Ops/sec|Gets|Sets" "$rundir/memtier.out" | head -10
