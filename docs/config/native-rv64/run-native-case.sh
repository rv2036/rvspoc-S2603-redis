#!/bin/sh
set -eu

case_dir=${1:?usage: run-native-case.sh /home/user/riscv-experiments/s2603-active}
case_dir=$(cd "$case_dir" && pwd)
case "$case_dir" in
  /home/user/riscv-experiments/s2603-active) ;;
  *) echo "native case must be /home/user/riscv-experiments/s2603-active: $case_dir" >&2; exit 2 ;;
esac
source_dir="$case_dir/source/rvspoc-S2603-redis"
logs="$case_dir/logs"
runtime="$case_dir/runtime"
tmp="$case_dir/tmp"
mkdir -p "$tmp"
export TMPDIR="$tmp"
# The shared X60 is busy, but a serial recovery build turns an interrupted
# cache into a 10+ minute outage. Two jobs keeps the case-local build bounded
# while materially shortening recovery; callers can override it explicitly.
jobs=${S2603_BUILD_JOBS:-2}
case "$jobs" in
  ''|*[!0-9]*) echo "invalid S2603_BUILD_JOBS: $jobs" >&2; exit 2 ;;
  *) [ "$jobs" -ge 1 ] && [ "$jobs" -le 8 ] || { echo "invalid S2603_BUILD_JOBS: $jobs" >&2; exit 2; } ;;
esac
requests=${S2603_BENCH_REQUESTS:-100000}
clients=${S2603_BENCH_CLIENTS:-50}
pipeline=${S2603_BENCH_PIPELINE:-16}
rounds=${S2603_BENCH_ROUNDS:-4}
memtier_test_seconds=${S2603_MEMTIER_TEST_SECONDS:-15}
memtier_scenarios=${S2603_MEMTIER_SCENARIOS:-base,high,pipeline,large}
tcl_clients=${S2603_TEST_CLIENTS:-1}
unit_tests=${S2603_TEST_UNITS:-protocol,bitops,hyperloglog}
bench_profile=${S2603_BENCH_PROFILE:-basic}
memtier_bin=${S2603_MEMTIER_BIN:-}
memtier_source=${S2603_MEMTIER_SOURCE:-}
memtier_prefix="$case_dir/tools/memtier-prefix"
memtier_build="$case_dir/tools/memtier-build"
memtier_cache_bin="$case_dir/tools/memtier_benchmark"
memtier_cache_marker="$case_dir/tools/.s2603-memtier-source-sha256"
prepare_memtier_only=${S2603_PREPARE_MEMTIER_ONLY:-0}
case_limit_mb=${S2603_CASE_LIMIT_MB:-512}
memtier_bootstrap_reserve_mb=${S2603_MEMTIER_BOOTSTRAP_RESERVE_MB:-128}
run_persistence=${S2603_RUN_PERSISTENCE:-0}
skip_persistence=${S2603_SKIP_PERSISTENCE:-0}
run_hll_profile=${S2603_RUN_HLL_PROFILE:-0}
hll_operations=${S2603_HLL_OPERATIONS:-count}
hll_key_counts=${S2603_HLL_KEY_COUNTS:-8}
hll_variant_order=${S2603_HLL_VARIANT_ORDER:-scalar,rvv}
run_perf_profile=${S2603_RUN_PERF_PROFILE:-0}
perf_profile_seconds=${S2603_PERF_PROFILE_SECONDS:-15}
perf_profile_variant=${S2603_PERF_PROFILE_VARIANT:-scalar}
perf_profile_scenario=${S2603_PERF_PROFILE_SCENARIO:-base}
persistence_requests=${S2603_PERSISTENCE_REQUESTS:-20000}
persistence_value_bytes=${S2603_PERSISTENCE_VALUE_BYTES:-4096}
persistence_modes=${S2603_PERSISTENCE_MODES:-repeat}
persistence_pairs=${S2603_PERSISTENCE_PAIRS:-1}
persistence_checksum=${S2603_PERSISTENCE_CHECKSUM:-yes}
tcl_archive=${S2603_TCL_SOURCE:-$case_dir/tools/tcl-core8.6.16-src.tar.gz}
tcl_prefix="$case_dir/tools/tcl-8.6.16"
tclsh="$tcl_prefix/bin/tclsh8.6"
incremental_builds=${S2603_INCREMENTAL_BUILDS:-0}
skip_target_tests=${S2603_SKIP_TARGET_TESTS:-0}
rvv_coverage=${S2603_RVV_COVERAGE:-0}
target_smoke_only=0
overall_status=0
clock_ticks_per_second=$(getconf CLK_TCK 2>/dev/null || printf '100')

case "$persistence_checksum" in
  yes|no) ;;
  *) echo "invalid S2603_PERSISTENCE_CHECKSUM: $persistence_checksum" >&2; exit 2 ;;
esac
case "$skip_target_tests" in
  0|1) ;;
  *) echo "invalid S2603_SKIP_TARGET_TESTS: $skip_target_tests" >&2; exit 2 ;;
esac
for unit_name in $(printf '%s' "$unit_tests" | tr ',' ' '); do
  case "$unit_name" in
    protocol|bitops|hyperloglog) ;;
    *) echo "invalid S2603_TEST_UNITS: $unit_tests" >&2; exit 2 ;;
  esac
done
case "$rvv_coverage" in
  0|1) ;;
  *) echo "invalid S2603_RVV_COVERAGE: $rvv_coverage" >&2; exit 2 ;;
esac
case "$run_perf_profile" in
  0|1) ;;
  *) echo "invalid S2603_RUN_PERF_PROFILE: $run_perf_profile" >&2; exit 2 ;;
esac
case "$hll_variant_order" in
  scalar,rvv|rvv,scalar) ;;
  *) echo "invalid S2603_HLL_VARIANT_ORDER: $hll_variant_order" >&2; exit 2 ;;
esac
case "$perf_profile_variant" in
  scalar|rvv|both) ;;
  *) echo "invalid S2603_PERF_PROFILE_VARIANT: $perf_profile_variant" >&2; exit 2 ;;
esac
case "$perf_profile_scenario" in
  base|high|pipeline|large) ;;
  *) echo "invalid S2603_PERF_PROFILE_SCENARIO: $perf_profile_scenario" >&2; exit 2 ;;
esac
case "$perf_profile_seconds" in
  ''|*[!0-9]*) echo "invalid S2603_PERF_PROFILE_SECONDS: $perf_profile_seconds" >&2; exit 2 ;;
  *) [ "$perf_profile_seconds" -ge 5 ] && [ "$perf_profile_seconds" -le 60 ] || { echo "invalid S2603_PERF_PROFILE_SECONDS: $perf_profile_seconds" >&2; exit 2; } ;;
esac

[ -d "$source_dir" ] || { echo "missing source directory: $source_dir" >&2; exit 2; }
mkdir -p "$logs" "$runtime"
printf 'S2603_RVV_COVERAGE=%s\n' "$rvv_coverage" >"$logs/rvv-coverage-mode.env"

# The reusable active case is also used for short-lived candidate builds.
# Keep only the tools needed by this runner; old probe binaries otherwise
# inflate the case tarball and can trip the 512 MiB active-case limit.
prune_case_tools() {
  removed=0
  for path in "$case_dir/tools"/*; do
    [ -e "$path" ] || continue
    name=${path##*/}
    case "$name" in
      memtier_benchmark|memtier-riscv64-bootstrap.tar.gz|tcl-core8.6.16-src.tar.gz|tcl-8.6.16) ;;
      *) rm -rf -- "$path"; removed=$((removed + 1)) ;;
    esac
  done
  printf 'removed=%s\n' "$removed" >"$logs/tools-prune.env"
}
prune_case_tools
# Windows staging can strip executable mode bits from source archives.
sed -i 's/\r$//' "$source_dir/src/mkreleasehdr.sh" "$source_dir/runtest" "$source_dir/runtest-cluster" "$source_dir/runtest-sentinel"
find "$source_dir/tests" -type f -name '*.tcl' -exec sed -i 's/\r$//' {} +
chmod +x "$source_dir/src/mkreleasehdr.sh" "$source_dir/runtest" "$source_dir/runtest-cluster" "$source_dir/runtest-sentinel"

capture() {
  capture_name=$1
  shift
  set +e
  "$@" >"$logs/$capture_name.out" 2>"$logs/$capture_name.err"
  status=$?
  set -e
  printf '%s\n' "$status" >"$logs/$capture_name.exit"
  return "$status"
}

case_size_mb() {
  du -sm "$case_dir" | awk '{print $1}'
}

record_case_size() {
  phase=$1
  size=$(case_size_mb)
  printf 'phase=%s\nsize_mb=%s\nlimit_mb=%s\n' "$phase" "$size" "$case_limit_mb" >"$logs/case-size-$phase.env"
  [ "$size" -le "$case_limit_mb" ] || {
    echo "case size ${size}MB exceeds ${case_limit_mb}MB at $phase" >&2
    return 1
  }
}

process_cpu_ticks() {
  awk '{print $14 + $15}' "/proc/$1/stat" 2>/dev/null || printf '0\n'
}

write_persistence_timing() {
  path=$1
  wall_ns=$2
  cpu_before=$3
  cpu_after=$4
  cpu_ticks=$((cpu_after - cpu_before))
  cpu_ns=$((cpu_ticks * 1000000000 / clock_ticks_per_second))

  printf 'wall_ns=%s\nserver_cpu_ticks=%s\nclock_ticks_per_second=%s\nserver_cpu_ns=%s\n' \
    "$wall_ns" "$cpu_ticks" "$clock_ticks_per_second" "$cpu_ns" >"$path"
}

record_persistence_artifacts() {
  : >"$logs/persistence-rdb.sha256"
  for persistent in "$runtime"/persistence-*; do
    [ -d "$persistent" ] || continue
    if [ -f "$persistent/dump.rdb" ]; then
      rdb_path="$persistent/dump.rdb"
      rdb_hash=$(sha256sum "$rdb_path" | awk '{print $1}')
      rdb_size=$(wc -c <"$rdb_path" | tr -d ' ')
      printf 'sha256=%s size_bytes=%s path=%s\n' "$rdb_hash" "$rdb_size" "$rdb_path" >>"$logs/persistence-rdb.sha256"
    fi
  done
}

cleanup_persistence_artifacts() {
  record_persistence_artifacts
  for persistent in "$runtime"/persistence-*; do
    [ -d "$persistent" ] || continue
    rm -rf "$persistent"
  done
}

run_check() {
  if ! capture "$@"; then
    overall_status=1
  fi
}

capture_coverage_info() {
  check_name=$1
  output_path=$2
  tree=$3
  port=$4

  [ "$rvv_coverage" = 1 ] || return 0
  run_check "$check_name" sh -c "'$tree/src/redis-cli' --raw -h 127.0.0.1 -p '$port' info s2603 >'$output_path'"
}

run_perf_profile() {
  name=$1
  port=$2
  round=$3
  server_pid=$4
  profile_key_count=4096
  profile_data_size=64
  profile_prefix="s2603-perf-$name-$round-"
  profile_json="$logs/perf-memtier-$name-$round.json"
  profile_data="$logs/perf-record-$name-$round.data"
  profile_status="$logs/perf-record-$name-$round.status"
  profile_out="$logs/perf-record-$name-$round.out"
  profile_err="$logs/perf-record-$name-$round.err"

  [ "$run_perf_profile" = 1 ] || return 0
  [ "$round" = 1 ] || return 0
  [ "$name" = "$perf_profile_scenario" ] || return 0
  case "$perf_profile_variant" in
    both|"$name") ;;
    *) return 0 ;;
  esac
  if ! command -v perf >/dev/null 2>&1; then
    printf 'S2603_PERF_RECORD=unavailable\n' >"$profile_status"
    return 0
  fi

  if ! capture "perf-warm-$name-$round" warm_memtier_keys \
    perf "$profile_key_count" "$profile_data_size" "$profile_prefix"; then
    overall_status=1
    return 1
  fi

  rm -f "$profile_data"
  timeout $((perf_profile_seconds + 15)) perf record -e cpu-clock -g -p "$server_pid" -o "$profile_data" -- sleep "$perf_profile_seconds" \
    >"$profile_out" 2>"$profile_err" &
  perf_pid=$!
  sleep 1
  if ! capture "perf-memtier-$name-$round" timeout $((perf_profile_seconds + 120)) "$memtier_bin" \
    --server=127.0.0.1 --port="$port" --protocol=redis --threads=1 --clients=50 \
    --ratio=1:1 --pipeline=1 --data-size="$profile_data_size" \
    --key-minimum=1 --key-maximum="$profile_key_count" --key-pattern=R:R \
    --key-prefix="$profile_prefix" --test-time="$perf_profile_seconds" --json-out-file="$profile_json"; then
    workload_status=1
  else
    workload_status=0
  fi
  if ! wait "$perf_pid"; then
    perf_status=1
  else
    perf_status=0
  fi
  printf 'S2603_PERF_RECORD=%s\nS2603_PERF_WORKLOAD=%s\nS2603_PERF_PID=%s\nS2603_PERF_SECONDS=%s\nS2603_PERF_SCENARIO=%s\n' \
    "$perf_status" "$workload_status" "$server_pid" "$perf_profile_seconds" "$perf_profile_scenario" >"$profile_status"
  if [ "$workload_status" = 0 ]; then
    if ! capture "perf-hits-$name-$round" verify_memtier_get_hits "$profile_json"; then
      workload_status=1
    fi
  fi
  if [ -s "$profile_data" ]; then
    capture "perf-report-$name-$round" perf report --stdio -i "$profile_data" || true
  fi
  if [ "$workload_status" != 0 ]; then
    overall_status=1
    return 1
  fi
  return 0
}

wait_for_pong() {
  tree=$1
  port=$2
  log_name=$3

  : >"$logs/$log_name.out"
  for attempt in $(seq 1 50); do
    if response=$("$tree/src/redis-cli" --raw -h 127.0.0.1 -p "$port" ping 2>>"$logs/$log_name.err") && [ "$response" = PONG ]; then
      printf 'attempt=%s response=%s\n' "$attempt" "$response" >>"$logs/$log_name.out"
      return 0
    fi
    printf 'attempt=%s response=%s\n' "$attempt" "${response:-command-failed}" >>"$logs/$log_name.out"
    sleep 1
  done
  return 1
}

write_debug_digest() {
  tree=$1
  port=$2
  output_path=$3

  digest=$("$tree/src/redis-cli" --raw -h 127.0.0.1 -p "$port" debug digest) || return 1
  case "$digest" in
    ''|*[!0123456789abcdefABCDEF]*) return 1 ;;
  esac
  [ "${#digest}" -eq 40 ] || return 1
  printf '%s\n' "$digest" >"$output_path"
}

memtier_scenario_enabled() {
  case ",$memtier_scenarios," in
    *,"$1",*) return 0 ;;
    *) return 1 ;;
  esac
}

warm_memtier_keys() {
  scenario=$1
  key_count=$2
  data_size=$3
  key_prefix=$4

  printf 'scenario=%s\nkey_count=%s\ndata_size=%s\nkey_prefix=%s\n' \
    "$scenario" "$key_count" "$data_size" "$key_prefix"
  timeout 300 "$memtier_bin" --server=127.0.0.1 --port="$memtier_port" --protocol=redis \
    --threads=1 --clients=1 --ratio=1:0 --pipeline=16 --data-size="$data_size" \
    --key-minimum=1 --key-maximum="$key_count" --key-pattern=S:S \
    --key-prefix="$key_prefix" --requests="$key_count"
}

verify_memtier_get_hits() {
  json_path=$1

  python3 - "$json_path" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    gets = json.load(handle)["ALL STATS"]["Gets"]

ops_per_second = float(gets["Ops/sec"])
misses_per_second = float(gets["Misses/sec"])
if ops_per_second <= 0:
    raise SystemExit("GET ops/sec is zero")

miss_ratio = misses_per_second / ops_per_second
print(f"get_ops_per_second={ops_per_second:.2f}")
print(f"get_misses_per_second={misses_per_second:.2f}")
print(f"get_miss_ratio={miss_ratio:.6f}")
if miss_ratio > 0.01:
    raise SystemExit(f"GET miss ratio exceeds 1%: {miss_ratio:.6f}")
PY
}

# Server CPU time (user+system jiffies) for the redis-server process. The
# shared board runs at load average 25 on 8 cores, so wall-clock QPS largely
# measures how often the scheduler picked us. CPU time per operation is
# unaffected by that contention and is the metric we can actually compare
# between the scalar and RVV variants.
read_server_cpu() {
  pid=$1
  [ -r "/proc/$pid/stat" ] || { printf '0 0\n'; return; }
  # The comm field is parenthesized and may contain spaces, so index relative
  # to the last ')' rather than by absolute field number. After that field the
  # remainder starts at "state", making utime a[12] and stime a[13].
  awk '{ rest = $0; sub(/^.*\) /, "", rest); split(rest, a, " "); print a[12], a[13] }' \
    "/proc/$pid/stat" 2>/dev/null || printf '0 0\n'
}

record_server_cpu_delta() {
  label=$1
  before_u=$2
  before_s=$3
  after_u=$4
  after_s=$5
  json_path=$6

  CLK=$(getconf CLK_TCK 2>/dev/null || echo 100)
  python3 - "$label" "$before_u" "$before_s" "$after_u" "$after_s" "$json_path" "$CLK" <<'PY'
import json
import os
import sys

label, bu, bs, au, asys, json_path, clk = sys.argv[1:8]
clk = float(clk)
user = (int(au) - int(bu)) / clk
system = (int(asys) - int(bs)) / clk
total = user + system

ops = 0.0
if os.path.exists(json_path):
    try:
        with open(json_path, encoding="utf-8") as handle:
            stats = json.load(handle)["ALL STATS"]
        totals = stats["Totals"]
        # memtier reports an exact completed-request count; prefer it over
        # rate x duration, which rounds badly on short screening runs.
        ops = float(totals.get("Count") or 0.0)
        if ops <= 0:
            secs = float(stats["Runtime"]["Total duration"]) / 1000.0
            ops = float(totals["Ops/sec"]) * secs
    except Exception:
        ops = 0.0

print(f"label={label}")
print(f"server_cpu_user_s={user:.3f}")
print(f"server_cpu_sys_s={system:.3f}")
print(f"server_cpu_total_s={total:.3f}")
print(f"server_cpu_sys_fraction={(system / total if total else 0):.4f}")
print(f"total_ops={ops:.0f}")
print(f"server_cpu_us_per_op={(total * 1e6 / ops if ops else 0):.3f}")
PY
}

run_memtier_scenario() {
  scenario=$1
  name=$2
  round=$3
  port=$4
  threads=$5
  clients=$6
  pipeline_depth=$7
  data_size=$8
  key_count=$9
  request_count=${10}
  key_prefix="s2603-$scenario-$name-$round-"
  output_json="$logs/memtier-$scenario-$name-$round.json"

  printf 'scenario=%s\nthreads=%s\nclients=%s\npipeline=%s\ndata_size=%s\nkey_count=%s\nrequests_per_client=%s\ntest_seconds=%s\n' \
    "$scenario" "$threads" "$clients" "$pipeline_depth" "$data_size" "$key_count" \
    "$request_count" "$memtier_test_seconds" >"$logs/memtier-config-$scenario-$name-$round.env"

  memtier_port=$port
  if ! capture "memtier-warm-$scenario-$name-$round" warm_memtier_keys \
    "$scenario" "$key_count" "$data_size" "$key_prefix"; then
    overall_status=1
    return
  fi
  # Sample around the measured run only, never around the warm-up.
  cpu_before=$(read_server_cpu "$server_pid")
  if [ "$request_count" -gt 0 ]; then
    if ! capture "memtier-$scenario-$name-$round" timeout 600 "$memtier_bin" \
      --server=127.0.0.1 --port="$port" --protocol=redis --threads="$threads" --clients="$clients" \
      --ratio=1:1 --pipeline="$pipeline_depth" --data-size="$data_size" \
      --key-minimum=1 --key-maximum="$key_count" --key-pattern=R:R \
      --key-prefix="$key_prefix" --requests="$request_count" --json-out-file="$output_json"; then
      overall_status=1
      return
    fi
  elif ! capture "memtier-$scenario-$name-$round" timeout 600 "$memtier_bin" \
    --server=127.0.0.1 --port="$port" --protocol=redis --threads="$threads" --clients="$clients" \
    --ratio=1:1 --pipeline="$pipeline_depth" --data-size="$data_size" \
    --key-minimum=1 --key-maximum="$key_count" --key-pattern=R:R \
    --key-prefix="$key_prefix" --test-time="$memtier_test_seconds" --json-out-file="$output_json"; then
    overall_status=1
    return
  fi
  cpu_after=$(read_server_cpu "$server_pid")
  capture "memtier-cpu-$scenario-$name-$round" record_server_cpu_delta \
    "$scenario-$name-$round" "${cpu_before% *}" "${cpu_before#* }" \
    "${cpu_after% *}" "${cpu_after#* }" "$output_json" || true
  if ! capture "memtier-hit-$scenario-$name-$round" verify_memtier_get_hits "$output_json"; then
    overall_status=1
  fi
}

tree_for() {
  case $1 in
    scalar) printf '%s\n' "$case_dir/r-s" ;;
    rvv) printf '%s\n' "$case_dir/r-v" ;;
    *) echo "unknown build variant: $1" >&2; exit 9 ;;
  esac
}

capture environment uname -a || true
capture compiler gcc --version || true
capture tools sh -c 'for x in gcc make python3 timeout taskset perf; do printf "%s=" "$x"; command -v "$x" || true; done' || true

list_has_word() {
  list=$1
  word=$2

  case " $list " in
    *" $word "*) return 0 ;;
    *) return 1 ;;
  esac
}

append_unique_word() {
  list_var=$1
  word=$2
  eval "list_value=\${$list_var-}"

  if list_has_word "$list_value" "$word"; then
    return 0
  fi

  if [ -n "$list_value" ]; then
    list_value="$list_value $word"
  else
    list_value="$word"
  fi
  eval "$list_var=\$list_value"
}

load_target_object_sets() {
  [ "${s2603_target_sets_loaded:-0}" = 1 ] && return 0

  s2603_server_objs=$(sed -n 's/^REDIS_SERVER_OBJ=//p' "$source_dir/src/Makefile")
  s2603_vec_sets_objs=$(sed -n 's/^REDIS_VEC_SETS_OBJ=//p' "$source_dir/src/Makefile")
  s2603_cli_objs=$(sed -n 's/^REDIS_CLI_OBJ=//p' "$source_dir/src/Makefile")
  s2603_benchmark_objs=$(sed -n 's/^REDIS_BENCHMARK_OBJ=//p' "$source_dir/src/Makefile")
  s2603_target_sets_loaded=1
}

build_scope_from_targets() {
  targets=$1
  has_server=0
  has_cli=0
  has_benchmark=0

  [ -n "$targets" ] || {
    printf 'none\n'
    return 0
  }

  if list_has_word "$targets" redis-server; then
    has_server=1
  fi
  if list_has_word "$targets" redis-cli; then
    has_cli=1
  fi
  if list_has_word "$targets" redis-benchmark; then
    has_benchmark=1
  fi

  case "$has_server:$has_cli:$has_benchmark" in
    1:0:0) printf 'server\n' ;;
    0:1:0) printf 'cli\n' ;;
    0:0:1) printf 'benchmark\n' ;;
    0:1:1) printf 'client-tools\n' ;;
    1:1:1) printf 'binaries\n' ;;
    *) printf 'mixed\n' ;;
  esac
}

build_plan_reset() {
  sync_scope=none
  sync_targets=
  sync_invalidated_objects=
  sync_requires_clean=0
}

build_plan_refresh_scope() {
  # "full" is sticky. A Makefile/deps/*.mk change marks the plan full because
  # every object's codegen may differ; a later per-object mark must not
  # downgrade that to "binaries". LC_ALL=C sort feeds src/Makefile before
  # src/networking.c, so this ordering really does occur, and the downgrade
  # silently turned a required clean rebuild into a one-object relink.
  if [ "${sync_scope:-none}" = full ]; then
    return
  fi
  sync_scope=$(build_scope_from_targets "${sync_targets:-}")
}

build_plan_add_target() {
  append_unique_word sync_targets "$1"
  build_plan_refresh_scope
}

build_plan_mark_full() {
  sync_requires_clean=1
  build_plan_add_target redis-server
  build_plan_add_target redis-cli
  build_plan_add_target redis-benchmark
  sync_scope=full
}

build_plan_mark_object() {
  obj_name=$1
  matched=0

  append_unique_word sync_invalidated_objects "$obj_name"
  load_target_object_sets
  if list_has_word "$s2603_server_objs" "$obj_name"; then
    build_plan_add_target redis-server
    matched=1
  fi
  if list_has_word "$s2603_vec_sets_objs" "$obj_name"; then
    build_plan_add_target redis-server
    matched=1
  fi
  if list_has_word "$s2603_cli_objs" "$obj_name"; then
    build_plan_add_target redis-cli
    matched=1
  fi
  if list_has_word "$s2603_benchmark_objs" "$obj_name"; then
    build_plan_add_target redis-benchmark
    matched=1
  fi
  [ "$matched" = 1 ]
}

build_plan_mark_from_deps() {
  tree=$1
  path=$2
  dep_tokens=$path
  matched=0

  case $path in
    src/*) dep_tokens="${path#src/} $path" ;;
    modules/*) dep_tokens="$path ../$path" ;;
  esac

  for dep in "$tree"/src/*.d; do
    [ -f "$dep" ] || continue
    for dep_token in $dep_tokens; do
      if grep -F -q -- "$dep_token" "$dep"; then
        obj_name=$(basename "$dep" .d).o
        if build_plan_mark_object "$obj_name"; then
          matched=1
        fi
        break
      fi
    done
  done
  [ "$matched" = 1 ]
}

write_build_scope_file() {
  out_path=$1
  scope=$2
  targets=$3
  invalidated_objects=${4:-}
  requires_clean=${5:-0}

  {
    printf 'S2603_BUILD_SCOPE=%s\n' "$scope"
    printf 'S2603_BUILD_TARGETS=%s\n' "${targets:-none}"
    printf 'S2603_BUILD_INVALIDATED_OBJECTS=%s\n' "${invalidated_objects:-none}"
    printf 'S2603_BUILD_CLEAN=%s\n' "$requires_clean"
  } >"$out_path"
}

mark_build_scope() {
  tree=$1
  path=$2

  case $path in
    Makefile|src/Makefile|src/.make-*|deps/*|modules/Makefile|modules/vector-sets/Makefile|*.mk)
      build_plan_mark_full
      ;;
    src/*.c)
      obj_name=$(basename "$path" .c).o
      build_plan_mark_object "$obj_name" || build_plan_mark_full
      ;;
    modules/vector-sets/*.c)
      obj_name=$(basename "$path" .c).o
      build_plan_mark_object "$obj_name" || build_plan_mark_full
      ;;
    modules/vector-sets/*)
      build_plan_mark_from_deps "$tree" "$path" || build_plan_mark_full
      ;;
    src/*)
      build_plan_mark_from_deps "$tree" "$path" || build_plan_mark_full
      ;;
  esac
}

sync_tree() {
  sync_name=$1
  tree=$2
  current_manifest="$source_dir/.s2603-sync-files"
  prior_manifest="$tree/.s2603-sync-files"
  stale_manifest="$runtime/sync-$sync_name-stale.list"
  build_plan_reset

  [ -f "$current_manifest" ] || { echo "missing source inventory: $current_manifest" >&2; exit 10; }
  LC_ALL=C sort -u "$current_manifest" -o "$current_manifest"
  if [ -f "$prior_manifest" ]; then
    LC_ALL=C sort -u "$prior_manifest" -o "$prior_manifest"
    LC_ALL=C comm -23 "$prior_manifest" "$current_manifest" >"$stale_manifest"
    while IFS= read -r path; do
      path=$(printf '%s' "$path" | tr -d '\r')
      [ -n "$path" ] || continue
      case "$path" in
        /*|../*|*/../*|.) echo "invalid stale source path: $path" >&2; exit 11 ;;
      esac
      rm -f "$tree/$path"
      mark_build_scope "$tree" "$path"
    done <"$stale_manifest"
  fi

  while IFS= read -r path; do
    path=$(printf '%s' "$path" | tr -d '\r')
    [ -n "$path" ] || continue
    case "$path" in
      /*|../*|*/../*|.) echo "invalid source path: $path" >&2; exit 12 ;;
    esac
    if [ -e "$source_dir/$path" ] && { [ ! -e "$tree/$path" ] || ! cmp -s "$source_dir/$path" "$tree/$path"; }; then
      mkdir -p "$(dirname "$tree/$path")"
      cp -p "$source_dir/$path" "$tree/$path"
      mark_build_scope "$tree" "$path"
    fi
  done <"$current_manifest"
  cp -p "$current_manifest" "$prior_manifest"
  for obj_name in ${sync_invalidated_objects:-}; do
    rm -f "$tree/src/$obj_name"
  done
  tree_sync_scope=$sync_scope
  tree_sync_targets=${sync_targets:-}
  tree_sync_invalidated_objects=${sync_invalidated_objects:-}
  tree_sync_requires_clean=${sync_requires_clean:-0}
}

tree_binaries_ready() {
  tree=$1
  for binary in redis-server redis-cli redis-benchmark; do
    [ -x "$tree/src/$binary" ] || return 1
  done
}

# A cache key that says REDIS_RVV_COVERAGE=1 is not sufficient by itself:
# an interrupted run can write the marker before linking rvv_coverage.o.
# Never reuse such a tree for INFO s2603; force the coverage rebuild instead.
# The string check binds the final server link, not just an intermediate object.
tree_coverage_ready() {
  tree=$1
  [ -x "$tree/src/redis-server" ] || return 1
  if [ "$rvv_coverage" = 1 ]; then
    [ -f "$tree/src/rvv_coverage.o" ] || return 1
    strings "$tree/src/redis-server" 2>/dev/null | grep -F 's2603_paths:' >/dev/null
    return $?
  fi

  # Coverage is part of the build identity, not only a logging choice.  A
  # previous coverage=1 tree may still have matching scalar CFLAGS and all
  # binaries, so checking .make-settings alone can incorrectly reuse it for a
  # performance run.  Reject both the linked INFO section and the coverage
  # object/macro markers; the caller will perform a clean rebuild.
  if strings "$tree/src/redis-server" 2>/dev/null | grep -F 's2603_paths:' >/dev/null; then
    return 1
  fi
  [ ! -f "$tree/src/rvv_coverage.o" ] || return 1
  if [ -f "$tree/src/.make-settings" ]; then
    ! grep -F 'REDIS_RVV_COVERAGE=1' "$tree/src/.make-settings" >/dev/null || return 1
    ! grep -F 'REDIS_RVV_COVERAGE_NEEDS_RECORD=1' "$tree/src/.make-settings" >/dev/null || return 1
  fi
  return 0
}

tree_missing_binaries() {
  tree=$1
  missing=
  for binary in redis-server redis-cli redis-benchmark; do
    [ -x "$tree/src/$binary" ] || append_unique_word missing "$binary"
  done
  printf '%s\n' "$missing"
}

tree_make_settings_match() {
  tree=$1
  build_flags=$2

  [ -f "$tree/src/.make-settings" ] || return 1
  grep -F -x "OPT=-O3" "$tree/src/.make-settings" >/dev/null &&
    grep -F -x "MALLOC=libc" "$tree/src/.make-settings" >/dev/null &&
    grep -F -x "BUILD_TLS=no" "$tree/src/.make-settings" >/dev/null &&
    grep -F -x "CFLAGS=$build_flags" "$tree/src/.make-settings" >/dev/null
}

build_tree() {
  name=$1
  march=$2
  tree=$(tree_for "$name")
  obj_march=${3:-}
  build_flags="-march=$march -mabi=lp64d"
  build_config="REDIS_RVV_COVERAGE=$rvv_coverage"
  build_cache_key="$build_flags $build_config S2603_RVV_OBJ_MARCH=$obj_march S2603_RVV_LAYOUT=resp-tu-v1"
  scope=full
  build_targets='redis-server redis-cli redis-benchmark'
  invalidated_objects=
  requires_clean=1
  resume_incomplete=0
  cache_reusable=0
  in_progress_marker="$tree/.s2603-build-in-progress"

  if [ "$incremental_builds" = 1 ] && [ -d "$tree" ]; then
    if [ -f "$tree/.s2603-build-flags" ] && \
       [ "$(cat "$tree/.s2603-build-flags")" = "$build_cache_key" ] && \
       tree_make_settings_match "$tree" "$build_flags" && \
       tree_coverage_ready "$tree"; then
      cache_reusable=1
    elif [ -f "$in_progress_marker" ] && \
         [ "$(cat "$in_progress_marker")" = "$build_cache_key" ] && \
         tree_make_settings_match "$tree" "$build_flags"; then
      cache_reusable=1
      resume_incomplete=1
    # Older runners wrote the source inventory and Make settings before the
    # build completed, but wrote build-flags only afterwards. Recover only a
    # coverage-off tree whose exact compiler settings are already present.
    # This resumes a timeout-interrupted make without a destructive distclean.
    elif [ "$rvv_coverage" = 0 ] && \
         [ -f "$tree/.s2603-sync-files" ] && \
         tree_make_settings_match "$tree" "$build_flags" && \
         tree_coverage_ready "$tree"; then
      cache_reusable=1
      resume_incomplete=1
    # The first coverage-enabled runner version lacked the in-progress marker.
    # Its run-local coverage record makes this legacy recovery unambiguous;
    # source sync still upgrades real input changes to a clean build.
    elif [ "$rvv_coverage" = 1 ] && \
         [ -f "$logs/rvv-coverage-mode.env" ] && \
         grep -F -x 'S2603_RVV_COVERAGE=1' "$logs/rvv-coverage-mode.env" >/dev/null && \
         [ -f "$tree/.s2603-sync-files" ] && \
         tree_make_settings_match "$tree" "$build_flags" && \
         tree_coverage_ready "$tree"; then
      cache_reusable=1
      resume_incomplete=1
    fi
  fi

  if [ "$cache_reusable" = 1 ]; then
    sync_tree "$name" "$tree"
    scope=$tree_sync_scope
    build_targets=$tree_sync_targets
    invalidated_objects=$tree_sync_invalidated_objects
    requires_clean=$tree_sync_requires_clean

    if [ "$resume_incomplete" = 1 ] && [ "$scope" != full ]; then
      # A watchdog may leave only one link target missing. Do not replay the
      # complete binaries target set: make the missing target(s) only, while
      # preserving any object invalidation discovered by sync_tree.
      if { [ -z "$invalidated_objects" ] || [ "$invalidated_objects" = none ]; }; then
        missing_targets=$(tree_missing_binaries "$tree")
        if [ -n "$missing_targets" ]; then
          scope=$(build_scope_from_targets "$missing_targets")
          build_targets=$missing_targets
          invalidated_objects=none
          requires_clean=0
          printf 'S2603_BUILD_RESUME=interrupted-cache-missing-targets\n' >"$logs/build-resume-$name.out"
        else
          scope=none
          build_targets=
          invalidated_objects=none
          requires_clean=0
          printf 'S2603_BUILD_RESUME=verified-existing-binaries\n' >"$logs/build-resume-$name.out"
        fi
      else
        scope=binaries
        build_targets='redis-server redis-cli redis-benchmark'
        requires_clean=0
        printf 'S2603_BUILD_RESUME=interrupted-cache-invalidated-targets\n' >"$logs/build-resume-$name.out"
      fi
    fi

    # A prior make can be interrupted after its manifest is synchronized but
    # before all three binaries are linked. Never mistake that tree for a
    # cache hit; resume only the requested binaries and preserve completed
    # objects/dependencies.
    if [ "$scope" = none ] && [ ! -f "$tree/.s2603-build-complete" ]; then
      if tree_binaries_ready "$tree"; then
        : >"$tree/.s2603-build-complete"
        printf 'S2603_BUILD_RESUME=verified-existing-binaries\n' >"$logs/build-resume-$name.out"
      else
        missing_targets=$(tree_missing_binaries "$tree")
        scope=$(build_scope_from_targets "$missing_targets")
        build_targets=$missing_targets
        [ -n "$invalidated_objects" ] || invalidated_objects=none
        requires_clean=0
        printf 'S2603_BUILD_RESUME=missing-targets\n' >"$logs/build-resume-$name.out"
      fi
    fi

    # A server-only invalidation must not strand redis-cli or redis-benchmark
    # after an interrupted/hand-built cache. Add only the missing link targets
    # to the current plan; existing objects and the requested invalidation are
    # still reused. This keeps the fast path incremental without allowing the
    # final readiness check to fail on an incomplete binary set.
    if [ "$scope" != full ]; then
      missing_targets=$(tree_missing_binaries "$tree")
      if [ -n "$missing_targets" ]; then
        for missing_target in $missing_targets; do
          append_unique_word build_targets "$missing_target"
        done
        scope=$(build_scope_from_targets "$build_targets")
        [ -n "$invalidated_objects" ] || invalidated_objects=none
        requires_clean=0
        printf 'S2603_BUILD_RESUME=missing-targets\n' >"$logs/build-resume-$name.out"
      fi
    fi

    # A legacy coverage tree can have all three executables and no source
    # changes, yet still be invalid for coverage=0.  Promote that case to a
    # clean rebuild before the completed-marker fast path can hide it.
    if [ "$rvv_coverage" = 0 ] && [ "$scope" = none ] && \
       ! tree_coverage_ready "$tree"; then
      scope=full
      build_targets='redis-server redis-cli redis-benchmark'
      invalidated_objects=none
      requires_clean=1
      rm -f "$tree/.s2603-build-complete"
      printf 'S2603_BUILD_RESUME=coverage-mode-mismatch-clean\n' >"$logs/build-resume-$name.out"
    fi

    # A changed source/build input invalidates the complete marker before its
    # make invocation. It is restored only after every required binary exists.
    [ "$scope" = none ] || rm -f "$tree/.s2603-build-complete"
    write_build_scope_file "$logs/build-scope-$name.out" "$scope" "$build_targets" "$invalidated_objects" "$requires_clean"
    if [ "$requires_clean" = 1 ] && [ "$scope" != full ] && [ "$scope" != none ]; then
      echo "build plan requires clean rebuild; upgrading scope '$scope' to full" >&2
      scope=full
      build_targets='redis-server redis-cli redis-benchmark'
      write_build_scope_file "$logs/build-scope-$name.out" "$scope" "$build_targets" "$invalidated_objects" "$requires_clean"
    fi
    [ "$scope" = none ] || printf '%s\n' "$build_cache_key" >"$in_progress_marker"
    case $scope in
      full)
        capture "clean-$name" make -C "$tree/src" distclean
        capture "build-$name" env REDIS_RVV_COVERAGE="$rvv_coverage" S2603_RVV_OBJ_MARCH="$obj_march" make -C "$tree/src" -j"$jobs" $build_targets MALLOC=libc BUILD_TLS=no OPT=-O3 CFLAGS="$build_flags"
        ;;
      server|cli|benchmark|client-tools|binaries|mixed)
        capture "build-$name" env REDIS_RVV_COVERAGE="$rvv_coverage" S2603_RVV_OBJ_MARCH="$obj_march" make -C "$tree/src" -j"$jobs" $build_targets MALLOC=libc BUILD_TLS=no OPT=-O3 CFLAGS="$build_flags"
        ;;
      none)
        capture "build-$name" sh -c 'printf "S2603_BUILD_SKIPPED=unchanged-binaries\n"'
        ;;
      *) echo "unknown build scope: $scope" >&2; exit 13 ;;
    esac
  else
    [ ! -e "$tree" ] || rm -rf "$tree"
    cp -a "$source_dir" "$tree"
    write_build_scope_file "$logs/build-scope-$name.out" full "$build_targets" none 1
    printf '%s\n' "$build_cache_key" >"$in_progress_marker"
    capture "build-$name" env REDIS_RVV_COVERAGE="$rvv_coverage" S2603_RVV_OBJ_MARCH="$obj_march" make -C "$tree/src" -j"$jobs" $build_targets MALLOC=libc BUILD_TLS=no OPT=-O3 CFLAGS="$build_flags"
  fi

  tree_binaries_ready "$tree" || { echo "incomplete required binaries for $name" >&2; exit 14; }
  tree_coverage_ready "$tree" || {
    echo "coverage build missing linked s2603 INFO artifacts for $name" >&2
    exit 15
  }
  printf '%s\n' "$build_cache_key" >"$tree/.s2603-build-flags"
  rm -f "$in_progress_marker"
  : >"$tree/.s2603-build-complete"
  capture "file-$name" file "$tree/src/redis-server" "$tree/src/redis-cli" "$tree/src/redis-benchmark" || true
  capture "readelf-$name" readelf -h "$tree/src/redis-server" || true
  capture "objdump-$name" sh -c "objdump -d '$tree/src/redis-server' | grep -E 'vsetvli|vle8.v|vfirst.m|vredsum.vs|vse8.v' || true" || true
  eval "$name"_build_scope=\$scope
}
run_unit() {
  name=$1
  tree=$(tree_for "$name")
  for unit_name in $(printf '%s' "$unit_tests" | tr ',' ' '); do
    run_check "unit-$unit_name-$name" env "PATH=$tcl_prefix/bin:$PATH" timeout 900 sh -c "cd '$tree' && ./runtest --clients '$tcl_clients' --single unit/$unit_name --verbose --dump-logs"
  done
}

prepare_tcl() {
  tcl_build="$case_dir/tools/build-tcl-8.6.16"
  [ -f "$tcl_archive" ] || { echo "missing frozen Tcl source: $tcl_archive" >&2; exit 5; }
  if [ -x "$tclsh" ]; then
    capture tcl-version sh -c "printf 'puts [info patchlevel]\\n' | '$tclsh'"
    return
  fi
  [ ! -e "$tcl_prefix" ] || { echo "unexpected incomplete Tcl prefix: $tcl_prefix" >&2; exit 6; }
  mkdir -p "$tcl_build"
  tar -xzf "$tcl_archive" -C "$tcl_build"
  tcl_unix="$tcl_build/tcl8.6.16/unix"
  [ -x "$tcl_unix/configure" ] || { echo "unexpected Tcl source layout" >&2; exit 7; }
  capture tcl-configure sh -c "cd '$tcl_unix' && ./configure --prefix='$tcl_prefix'"
  capture tcl-build make -C "$tcl_unix" -j"$jobs"
  capture tcl-install make -C "$tcl_unix" install
  [ -x "$tclsh" ] || { echo "missing case-local tclsh: $tclsh" >&2; exit 8; }
  capture tcl-version sh -c "printf 'puts [info patchlevel]\\n' | '$tclsh'"
}

write_target_smoke() {
  cat >"$runtime/target-smoke.py" <<'PY'
import socket
import sys

port = int(sys.argv[1])

def read_reply(sock):
    first = sock.recv(1)
    if first in (b'+', b'-', b':'):
        return first + read_line(sock)
    if first == b'*':
        count = int(read_line(sock)[:-2])
        return first + str(count).encode() + b'\r\n' + b''.join(read_reply(sock) for _ in range(count))
    if first != b'$':
        raise AssertionError(f'unexpected RESP prefix: {first!r}')
    line = read_line(sock)
    length = int(line[:-2])
    if length < 0:
        return first + line
    return first + line + read_exact(sock, length + 2)

def read_exact(sock, length):
    data = b''
    while len(data) < length:
        part = sock.recv(length - len(data))
        if not part:
            raise AssertionError('unexpected EOF')
        data += part
    return data

def read_line(sock):
    line = b''
    while not line.endswith(b'\r\n'):
        line += read_exact(sock, 1)
    return line

def command(*parts):
    return (b'*%d\r\n' % len(parts) +
            b''.join(b'$%d\r\n%s\r\n' % (len(part), part) for part in parts))

def request(parts, expected, fragments=()):
    payload = command(*parts)
    sock = socket.create_connection(('127.0.0.1', port), timeout=10)
    try:
        offset = 0
        for size in fragments:
            sock.sendall(payload[offset:offset + size])
            offset += size
        sock.sendall(payload[offset:])
        reply = read_reply(sock)
        if reply != expected:
            raise AssertionError(f'{parts[0]!r}: {reply[:80]!r} != {expected[:80]!r}')
    finally:
        sock.close()

def request_error(parts):
    payload = command(*parts)
    sock = socket.create_connection(('127.0.0.1', port), timeout=10)
    try:
        sock.sendall(payload)
        reply = read_reply(sock)
        if not reply.startswith(b'-ERR unknown command'):
            raise AssertionError(f'{parts[0]!r}: expected unknown-command error, got {reply!r}')
    finally:
        sock.close()

payload = b'x' * 4096
request((b'PING',), b'+PONG\r\n')
request_error((b'NO_SUCH_S2603_COMMAND',))
request((b'SET', b's2603-int', b'0'), b'+OK\r\n')
request((b'INCR', b's2603-int'), b':1\r\n')
request((b'MGET', b's2603-int', b's2603-missing'), b'*2\r\n$1\r\n1\r\n$-1\r\n')
request((b'ECHO', payload), b'$4096\r\n' + payload + b'\r\n', (7, 1, 4, 4095))
request((b'SETBIT', b's2603-bits', b'32767', b'1'), b':0\r\n')
request((b'BITCOUNT', b's2603-bits'), b':1\r\n')
request((b'BITPOS', b's2603-bits', b'1'), b':32767\r\n')
request((b'BITOP', b'AND', b's2603-target-and', b's2603-bits', b's2603-bits'), b':4096\r\n')
request((b'BITOP', b'OR', b's2603-target-or', b's2603-bits', b's2603-bits'), b':4096\r\n')
request((b'BITOP', b'XOR', b's2603-target-xor', b's2603-bits', b's2603-bits'), b':4096\r\n')
request((b'BITOP', b'NOT', b's2603-target-not', b's2603-bits'), b':4096\r\n')
request((b'GET', b's2603-target-and'), b'$4096\r\n' + (b'\0' * 4095) + b'\x01\r\n')
print('S2603_NATIVE_TARGET_SMOKE_PASS')
PY
}

prepare_memtier() {
  if [ -n "$memtier_bin" ]; then
    [ -x "$memtier_bin" ] || { echo "missing case-local memtier binary: $memtier_bin" >&2; return 1; }
    capture memtier-file file "$memtier_bin" || return 1
    capture memtier-version "$memtier_bin" --version || return 1
    return 0
  fi

  [ -n "$memtier_source" ] && [ -f "$memtier_source" ] || {
    echo 'full profile requires a case-local memtier binary or bootstrap source archive' >&2
    return 1
  }
  memtier_source_hash=$(sha256sum "$memtier_source" | cut -d ' ' -f1)
  if [ -x "$memtier_cache_bin" ] && \
     [ -f "$memtier_cache_marker" ] && \
     [ "$(cat "$memtier_cache_marker")" = "$memtier_source_hash" ]; then
    memtier_bin="$memtier_cache_bin"
    record_case_size memtier-cache || return 1
    capture memtier-cache file "$memtier_bin" || return 1
    capture memtier-version "$memtier_bin" --version || return 1
    return 0
  fi

  current_size=$(case_size_mb)
  required_size=$((current_size + memtier_bootstrap_reserve_mb))
  if [ "$required_size" -gt "$case_limit_mb" ]; then
    printf 'current_mb=%s\nreserve_mb=%s\nlimit_mb=%s\n' "$current_size" "$memtier_bootstrap_reserve_mb" "$case_limit_mb" >"$logs/memtier-space-preflight.env"
    echo "case lacks ${memtier_bootstrap_reserve_mb}MB temporary space for memtier bootstrap" >&2
    return 1
  fi

  rm -rf "$memtier_build" "$memtier_prefix"
  mkdir -p "$memtier_build" "$memtier_prefix"
  if ! capture memtier-unpack tar -xzf "$memtier_source" -C "$memtier_build"; then return 1; fi
  [ -x "$memtier_build/libevent/configure" ] || { echo 'bootstrap archive lacks libevent configure' >&2; return 1; }
  [ -x "$memtier_build/memtier_benchmark/configure" ] || { echo 'bootstrap archive lacks memtier configure' >&2; return 1; }
  if ! capture memtier-libevent-configure sh -c "cd '$memtier_build/libevent' && ./configure --prefix='$memtier_prefix' --disable-shared --enable-static --disable-openssl --disable-samples --disable-libevent-regress"; then return 1; fi
  if ! capture memtier-libevent-build make -C "$memtier_build/libevent" -j"$jobs"; then return 1; fi
  if ! capture memtier-libevent-install make -C "$memtier_build/libevent" install; then return 1; fi
  if ! capture memtier-configure sh -c "cd '$memtier_build/memtier_benchmark' && PKG_CONFIG_PATH='$memtier_prefix/lib/pkgconfig' ./configure --disable-tls --disable-prometheus"; then return 1; fi
  if ! capture memtier-build make -C "$memtier_build/memtier_benchmark" -j"$jobs"; then return 1; fi
  [ -x "$memtier_build/memtier_benchmark/memtier_benchmark" ] || { echo 'memtier build did not produce its binary' >&2; return 1; }
  if ! capture memtier-cache-copy cp -p "$memtier_build/memtier_benchmark/memtier_benchmark" "$memtier_cache_bin"; then return 1; fi
  rm -rf "$memtier_build" "$memtier_prefix"
  printf '%s\n' "$memtier_source_hash" >"$memtier_cache_marker"
  memtier_bin="$memtier_cache_bin"
  record_case_size memtier-cache || return 1
  capture memtier-file file "$memtier_bin" || return 1
  capture memtier-version "$memtier_bin" --version || return 1
}

run_benchmark() {
  name=$1
  port=$2
  round=$3
  tree=$(tree_for "$name")
  config="$runtime/redis-$name-$round.conf"
  pidfile="$runtime/redis-$name-$round.pid"
  cat >"$config" <<EOF
bind 127.0.0.1
port $port
save ""
appendonly no
daemonize no
pidfile $pidfile
dir $runtime
logfile ""
EOF
  "$tree/src/redis-server" "$config" >"$logs/server-$name-$round.out" 2>"$logs/server-$name-$round.err" &
  server_pid=$!
  cleanup_server() { kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; }
  trap cleanup_server EXIT INT TERM
  ready=0
  for attempt in $(seq 1 50); do
    if "$tree/src/redis-cli" -h 127.0.0.1 -p "$port" ping >"$logs/ping-$name-$round.out" 2>>"$logs/ping-$name-$round.err"; then
      ready=1
      break
    fi
    sleep 1
  done
  [ "$ready" = 1 ] || { echo "server did not become ready: $name/$round" >&2; exit 4; }
  run_check "smoke-$name-$round" sh -c "'$tree/src/redis-cli' -h 127.0.0.1 -p '$port' set s2603-native-smoke '$name-$round' && '$tree/src/redis-cli' -h 127.0.0.1 -p '$port' get s2603-native-smoke"
  if [ "$round" = 1 ]; then
    run_check "target-smoke-$name" python3 "$runtime/target-smoke.py" "$port"
    capture_coverage_info "target-info-$name" "$logs/target-info-$name.txt" "$tree" "$port"
  fi
  if [ "$target_smoke_only" = 1 ]; then
    cleanup_server
    trap - EXIT INT TERM
    return 0
  fi
  run_check "benchmark-$name-$round" timeout 300 "$tree/src/redis-benchmark" -h 127.0.0.1 -p "$port" -t get,set -n "$requests" -c "$clients" -P "$pipeline" --csv
  if [ "$bench_profile" = full ]; then
    if memtier_scenario_enabled base; then
      run_memtier_scenario base "$name" "$round" "$port" 1 50 1 64 4096 0
      capture_coverage_info "memtier-info-base-$name-$round" "$logs/memtier-info-base-$name-$round.txt" "$tree" "$port"
    fi
    if memtier_scenario_enabled high; then
      run_memtier_scenario high "$name" "$round" "$port" 4 200 16 4096 4096 100
      capture_coverage_info "memtier-info-high-$name-$round" "$logs/memtier-info-high-$name-$round.txt" "$tree" "$port"
    fi
    if memtier_scenario_enabled pipeline; then
      run_memtier_scenario pipeline "$name" "$round" "$port" 1 1 128 4096 4096 50000
      capture_coverage_info "memtier-info-pipeline-$name-$round" "$logs/memtier-info-pipeline-$name-$round.txt" "$tree" "$port"
    fi
    if memtier_scenario_enabled large; then
      # 10 requests/client x 50 clients = 500 ops, which nstrop-r5 showed
      # completes in 0.3-0.5s. At CLK_TCK=100 that is ~2 jiffies of server user
      # CPU, so the CPU-us/op metric was pure quantization noise (observed CV
      # 128%) and the QPS had a 26% CV. 200 requests/client = 10,000 ops lands
      # near 15s at the ~650 ops/s this scenario actually sustains, matching the
      # other scenarios' sampling window. 64KB x 10,000 is ~650MB over loopback,
      # which is fine, and the request count stays fixed so there is no
      # queue-drain tail like the one that killed nphit2.
      run_memtier_scenario large "$name" "$round" "$port" 1 50 16 65536 512 200
      capture_coverage_info "memtier-info-large-$name-$round" "$logs/memtier-info-large-$name-$round.txt" "$tree" "$port"
    fi
  fi
  run_perf_profile "$name" "$port" "$round" "$server_pid" || overall_status=1
  if command -v perf >/dev/null 2>&1; then
    capture "perf-$name-$round" timeout 300 perf stat -o "$logs/perf-$name-$round.txt" -- "$tree/src/redis-benchmark" -h 127.0.0.1 -p "$port" -t get,set -n 10000 -c "$clients" -P "$pipeline" --csv || true
  fi
  cleanup_server
  trap - EXIT INT TERM
}

run_persistence() {
  name=$1
  port=$2
  persistence_pair=$3
  tree=$(tree_for "$name")
  persistence_tag="$name-$persistence_mode"
  if [ "$persistence_pairs" -gt 1 ]; then
    persistence_tag="$persistence_tag-p$persistence_pair"
  fi
  persistent="$runtime/persistence-$persistence_tag"
  config="$persistent/redis.conf"
  pidfile="$persistent/redis.pid"
  mkdir -p "$persistent"
  cat >"$config" <<EOF
bind 127.0.0.1
port $port
save ""
appendonly no
rdbchecksum $persistence_checksum
daemonize no
pidfile $pidfile
dir $persistent
dbfilename dump.rdb
logfile ""
enable-debug-command local
EOF
  cp "$config" "$logs/persistence-config-$persistence_tag.conf"
  "$tree/src/redis-server" "$config" >"$logs/persistence-server-$persistence_tag-save.out" 2>"$logs/persistence-server-$persistence_tag-save.err" &
  server_pid=$!
  cleanup_persistence() { kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; }
  trap cleanup_persistence EXIT INT TERM
  if ! capture "persistence-ready-$persistence_tag" wait_for_pong "$tree" "$port" "persistence-ping-$persistence_tag"; then
    overall_status=1
    cleanup_persistence
    trap - EXIT INT TERM
    return
  fi
  run_check "persistence-load-$persistence_tag" timeout 900 python3 "$source_dir/docs/config/native-rv64/persistence-load.py" "$port" "$persistence_requests" "$persistence_value_bytes" "$persistence_mode"
  save_cpu_before=$(process_cpu_ticks "$server_pid")
  save_started=$(date +%s%N)
  run_check "persistence-save-$persistence_tag" "$tree/src/redis-cli" -h 127.0.0.1 -p "$port" save
  save_finished=$(date +%s%N)
  save_cpu_after=$(process_cpu_ticks "$server_pid")
  write_persistence_timing "$logs/persistence-save-$persistence_tag.timing" "$((save_finished - save_started))" "$save_cpu_before" "$save_cpu_after"
  capture_coverage_info "persistence-info-$persistence_tag-save" "$logs/persistence-info-$persistence_tag-save.txt" "$tree" "$port"
  run_check "persistence-digest-before-$persistence_tag" write_debug_digest "$tree" "$port" "$logs/persistence-digest-before-$persistence_tag.txt"
  cleanup_persistence
  trap - EXIT INT TERM
  load_started=$(date +%s%N)
  "$tree/src/redis-server" "$config" >"$logs/persistence-server-$persistence_tag-load.out" 2>"$logs/persistence-server-$persistence_tag-load.err" &
  server_pid=$!
  trap cleanup_persistence EXIT INT TERM
  load_cpu_before=$(process_cpu_ticks "$server_pid")
  if ! capture "persistence-reload-ready-$persistence_tag" wait_for_pong "$tree" "$port" "persistence-reload-ping-$persistence_tag"; then
    overall_status=1
    cleanup_persistence
    trap - EXIT INT TERM
    return
  fi
  load_finished=$(date +%s%N)
  load_cpu_after=$(process_cpu_ticks "$server_pid")
  write_persistence_timing "$logs/persistence-load-$persistence_tag.timing" "$((load_finished - load_started))" "$load_cpu_before" "$load_cpu_after"
  capture_coverage_info "persistence-info-$persistence_tag-load" "$logs/persistence-info-$persistence_tag-load.txt" "$tree" "$port"
  run_check "persistence-digest-after-$persistence_tag" write_debug_digest "$tree" "$port" "$logs/persistence-digest-after-$persistence_tag.txt"
  run_check "persistence-digest-compare-$persistence_tag" cmp "$logs/persistence-digest-before-$persistence_tag.txt" "$logs/persistence-digest-after-$persistence_tag.txt"
  cleanup_persistence
  trap - EXIT INT TERM
}

run_hll_profile() {
  name=$1
  port=$2
  tree=$(tree_for "$name")
  config="$runtime/hll-$name.conf"
  cat >"$config" <<EOF
bind 127.0.0.1
port $port
save ""
appendonly no
daemonize no
dir $runtime
logfile ""
EOF
  "$tree/src/redis-server" "$config" >"$logs/hll-server-$name.out" 2>"$logs/hll-server-$name.err" &
  server_pid=$!
  cleanup_hll() { kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; }
  trap cleanup_hll EXIT INT TERM
  for attempt in $(seq 1 50); do
    "$tree/src/redis-cli" -h 127.0.0.1 -p "$port" ping >"$logs/hll-ping-$name.out" 2>>"$logs/hll-ping-$name.err" && break
    sleep 1
  done
  for hll_key_count in $(printf '%s' "$hll_key_counts" | tr ',' ' '); do
    for hll_operation in $(printf '%s' "$hll_operations" | tr ',' ' '); do
      run_check "hll-profile-$name-$hll_operation-k$hll_key_count" timeout 900 python3 "$source_dir/docs/config/native-rv64/hll-profile.py" "$port" "$hll_key_count" 4096 5000 "$hll_operation"
    done
  done
  capture_coverage_info "hll-info-$name" "$logs/hll-info-$name.txt" "$tree" "$port"
  cleanup_hll
  trap - EXIT INT TERM
}

build_tree scalar rv64gc
# Hybrid march: global rv64gc, only the four helper objects rv64gcv.
build_tree rvv rv64gc rv64gcv
prepare_tcl
if ! record_case_size redis-build; then
  sha256sum "$case_dir/source.tar.gz" >"$logs/source.sha256"
  printf 'S2603_NATIVE_PRELIMINARY_FAILED\n' >"$logs/status.txt"
  exit 1
fi
if [ "$skip_target_tests" = 1 ]; then
  if [ "$incremental_builds" != 1 ] || [ "${scalar_build_scope:-}" != none ] || [ "${rvv_build_scope:-}" != none ]; then
    echo 'S2603_SKIP_TARGET_TESTS requires reused unchanged scalar and RVV binaries' >&2
    sha256sum "$case_dir/source.tar.gz" >"$logs/source.sha256"
    printf 'S2603_NATIVE_PRELIMINARY_FAILED\n' >"$logs/status.txt"
    exit 1
  fi
  printf 'S2603_TARGET_TESTS_SKIPPED=unchanged-binaries\n' >"$logs/target-tests-skip.out"
else
  run_unit scalar
  run_unit rvv
fi
if [ "$overall_status" -ne 0 ]; then
  sha256sum "$case_dir/source.tar.gz" >"$logs/source.sha256"
  printf 'S2603_NATIVE_PRELIMINARY_FAILED\n' >"$logs/status.txt"
  exit 1
fi
write_target_smoke

if [ "$bench_profile" = full ] && ! prepare_memtier; then
  sha256sum "$case_dir/source.tar.gz" >"$logs/source.sha256"
  printf 'S2603_NATIVE_PRELIMINARY_FAILED\n' >"$logs/status.txt"
  exit 1
fi
if [ "$prepare_memtier_only" = 1 ]; then
  if ! record_case_size toolchain; then
    sha256sum "$case_dir/source.tar.gz" >"$logs/source.sha256"
    printf 'S2603_NATIVE_PRELIMINARY_FAILED\n' >"$logs/status.txt"
    exit 1
  fi
  sha256sum "$case_dir/source.tar.gz" >"$logs/source.sha256"
  printf 'S2603_NATIVE_TOOLCHAIN_PASS\n' >"$logs/status.txt"
  exit 0
fi

# Counterbalance the variant order across rounds.
#
# Until 2026-07-26 this loop always ran scalar first and RVV second, so RVV
# always occupied the later slot of every pair. On a board whose external load
# drifts during a round that is a systematic bias, not noise: nstrop-r2 showed
# both variants' user CPU/op rising monotonically with round number
# (scalar 15.08 -> 19.31 -> 19.77, RVV 20.19 -> 24.54 -> 25.38 us/op), which a
# fixed order cannot separate from a real regression. Alternating the order
# makes the position effect cancel in the median instead of accumulating in one
# variant, which is what the plan's "scalar -> RVV -> RVV -> scalar" intent
# requires. The order actually used is archived per round so the pairing is
# auditable rather than assumed.
#
# The default S2603_BENCH_ROUNDS=4 gives an exactly balanced 2:2 order.
# Keep any performance run even; an odd count leaves one variant in the later slot
# more often and is only suitable for non-comparative diagnostics.
if [ "$rounds" = 0 ]; then
  # Correctness-only native runs still execute the RESP five-type smoke for
  # both variants, but never invoke redis-benchmark, memtier, perf or profile.
  target_smoke_only=1
  run_benchmark scalar 26303 1
  run_benchmark rvv 26304 1
  target_smoke_only=0
else
  round=1
  while [ "$round" -le "$rounds" ]; do
    if [ $((round % 2)) -eq 1 ]; then
      printf 'round=%s\norder=scalar,rvv\n' "$round" >"$logs/bench-order-$round.env"
      run_benchmark scalar 26303 "$round"
      run_benchmark rvv 26304 "$round"
    else
      printf 'round=%s\norder=rvv,scalar\n' "$round" >"$logs/bench-order-$round.env"
      run_benchmark rvv 26304 "$round"
      run_benchmark scalar 26303 "$round"
    fi
    round=$((round + 1))
  done
fi

if { [ "$bench_profile" = full ] && [ "$skip_persistence" != 1 ]; } || [ "$run_persistence" = 1 ]; then
  persistence_pair=1
  while [ "$persistence_pair" -le "$persistence_pairs" ]; do
    for persistence_mode in $(printf '%s' "$persistence_modes" | tr ',' ' '); do
      if [ $((persistence_pair % 2)) -eq 1 ]; then
        run_persistence scalar 26305 "$persistence_pair"
        run_persistence rvv 26306 "$persistence_pair"
      else
        run_persistence rvv 26306 "$persistence_pair"
        run_persistence scalar 26305 "$persistence_pair"
      fi
    done
    persistence_pair=$((persistence_pair + 1))
  done
fi

if [ "$run_hll_profile" = 1 ]; then
  printf 'order=%s\n' "$hll_variant_order" >"$logs/hll-variant-order.env"
  for hll_variant in $(printf '%s' "$hll_variant_order" | tr ',' ' '); do
    case "$hll_variant" in
      scalar) run_hll_profile scalar 26307 ;;
      rvv) run_hll_profile rvv 26308 ;;
    esac
  done
fi

if [ "$overall_status" -eq 0 ]; then
  cleanup_persistence_artifacts
else
  record_persistence_artifacts
fi
record_case_size complete || { printf 'S2603_NATIVE_PRELIMINARY_FAILED\n' >"$logs/status.txt"; exit 1; }
sha256sum "$case_dir/source.tar.gz" >"$logs/source.sha256"
if [ "$overall_status" -eq 0 ]; then
  printf 'S2603_NATIVE_PRELIMINARY_PASS\n' >"$logs/status.txt"
else
  printf 'S2603_NATIVE_PRELIMINARY_FAILED\n' >"$logs/status.txt"
  exit 1
fi
