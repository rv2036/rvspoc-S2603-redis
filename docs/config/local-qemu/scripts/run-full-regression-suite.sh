#!/bin/sh
set -eu

source_root=${1:-/source}
results_dir=${2:?usage: run-full-regression-suite.sh /source /results/RUN_ID}
work_base=${S2603_WORK_BASE:-/cache/full-regressions}
build_jobs=${S2603_BUILD_JOBS:-2}
drivers_csv=${S2603_FULL_DRIVERS:-runtest,runtest-cluster,runtest-sentinel}
rvv_vlen=${S2603_FULL_RVV_VLEN:-128}
scalar_vlen=${S2603_FULL_SCALAR_VLEN:-128}
extra_args=${S2603_TEST_ARGS:-}
incremental_builds=${S2603_INCREMENTAL_BUILDS:-1}
force_rebuild=${S2603_FORCE_REBUILD:-0}
cache_tag=${S2603_BUILD_CACHE_TAG:-}
legacy_cache_tags=${S2603_BUILD_CACHE_LEGACY_TAGS:-}
rvv_coverage=${S2603_RVV_COVERAGE:-0}
readelf_cmd=${S2603_READELF:-riscv64-linux-gnu-readelf}
objdump_cmd=${S2603_OBJDUMP:-riscv64-linux-gnu-objdump}
source_manifest_path="$results_dir/source-manifest.list"
wrapper_bins='redis-server redis-sentinel redis-cli redis-benchmark redis-check-rdb redis-check-aof'

mkdir -p "$results_dir" "$work_base"
. "$source_root/docs/config/local-qemu/scripts/build-cache-common.sh"
source_manifest "$source_root" "$source_manifest_path"
case "$rvv_coverage" in
  0|1) ;;
  *) echo "invalid S2603_RVV_COVERAGE: $rvv_coverage" >&2; exit 2 ;;
esac
S2603_BUILD_PLAN_MODULES_ON_FULL=1
S2603_BUILD_PLAN_TEST_MODULES_ON_FULL=1

capture() {
  capture_name=$1
  shift
  set +e
  "$@" >"$results_dir/$capture_name.out" 2>"$results_dir/$capture_name.err"
  status=$?
  set -e
  printf '%s\n' "$status" >"$results_dir/$capture_name.exit"
  return "$status"
}

mark_build_scope() {
  tree=$1
  path=$2

  case $path in
    Makefile|src/Makefile|src/.make-*|deps/*|*.mk|src/modules/*|tests/modules/*|src/redismodule.h)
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
    src/*)
      build_plan_mark_from_deps "$tree" "$path" || build_plan_mark_full
      ;;
  esac
}

prepare_tree() {
  variant=$1
  march=$2
  work_root=$3
  global_march=$march
  obj_march=
  if [ "$march" = rv64gcv ]; then
    global_march=rv64gc
    obj_march=1
  fi
  build_flags="-march=$global_march -mabi=lp64d"
  build_config="REDIS_RVV_COVERAGE=$rvv_coverage"
  build_cache_key="$build_flags $build_config S2603_RVV_OBJ_MARCH=$obj_march S2603_RVV_LAYOUT=resp-tu-v1"
  scope=full
  build_targets='redis-server redis-sentinel redis-cli redis-benchmark redis-check-rdb redis-check-aof'
  build_modules=1
  build_test_modules=1

  if [ "$force_rebuild" = 1 ] || [ "$incremental_builds" != 1 ] || ! cache_state_matches "$work_root" "$build_cache_key" "$cache_tag" "$legacy_cache_tags"; then
    rebuild_tree_from_manifest "$work_root" "$source_manifest_path"
  else
    sync_tree "$variant" "$work_root" "$source_manifest_path"
    scope=$tree_sync_scope
    build_targets=${tree_sync_targets:-}
    build_modules=${tree_sync_need_modules:-0}
    build_test_modules=${tree_sync_need_test_modules:-0}
  fi

  sanitize_tree "$work_root"
  write_build_scope_file "$results_dir/build-scope-$variant.out" "$scope" "$build_targets" "$build_modules" "$build_test_modules"
  case $scope in
    full|server|cli|benchmark|client-tools|binaries|mixed)
      capture "build-$variant" env REDIS_RVV_COVERAGE="$rvv_coverage" S2603_RVV_OBJ_MARCH="$obj_march" make -C "$work_root/src" -j"$build_jobs" \
        $build_targets \
        MALLOC=libc BUILD_TLS=no \
        CC=riscv64-linux-gnu-gcc AR=riscv64-linux-gnu-ar RANLIB=riscv64-linux-gnu-ranlib \
        OPT=-O3 CFLAGS="$build_flags"
      if [ "$build_modules" = 1 ]; then
        capture "build-modules-$variant" env REDIS_RVV_COVERAGE="$rvv_coverage" S2603_RVV_OBJ_MARCH="$obj_march" make -C "$work_root/src/modules" -j"$build_jobs" \
          CC=riscv64-linux-gnu-gcc LD=riscv64-linux-gnu-gcc \
          CFLAGS="$build_flags"
      else
        capture "build-modules-$variant" sh -c 'printf "S2603_BUILD_SKIPPED=unchanged-modules\n"'
      fi
      if [ "$build_test_modules" = 1 ]; then
        capture "build-test-modules-$variant" env REDIS_RVV_COVERAGE="$rvv_coverage" S2603_RVV_OBJ_MARCH="$obj_march" make -C "$work_root/tests/modules" -j"$build_jobs" \
          CC=riscv64-linux-gnu-gcc LD=riscv64-linux-gnu-gcc \
          CFLAGS="$build_flags"
      else
        capture "build-test-modules-$variant" sh -c 'printf "S2603_BUILD_SKIPPED=unchanged-test-modules\n"'
      fi
      wrap_qemu_binaries "$work_root" $wrapper_bins
      restore_source_files "$work_root" src/commands.def src/fmtargs.h src/mkreleasehdr.sh
      write_cache_state "$work_root" "$build_cache_key" "$cache_tag"
      ;;
    none)
      capture "build-$variant" sh -c 'printf "S2603_BUILD_SKIPPED=unchanged-binaries\n"'
      capture "build-modules-$variant" sh -c 'printf "S2603_BUILD_SKIPPED=unchanged-modules\n"'
      capture "build-test-modules-$variant" sh -c 'printf "S2603_BUILD_SKIPPED=unchanged-test-modules\n"'
      ;;
    *)
      echo "unknown build scope: $scope" >&2
      exit 25
      ;;
  esac

  capture "file-$variant" file \
    "$(actual_binary_path "$work_root" redis-server)" \
    "$(actual_binary_path "$work_root" redis-cli)" \
    "$(actual_binary_path "$work_root" redis-benchmark)" \
    "$(actual_binary_path "$work_root" redis-check-rdb)" \
    "$(actual_binary_path "$work_root" redis-check-aof)" || true
  capture "readelf-$variant" "$readelf_cmd" -h "$(actual_binary_path "$work_root" redis-server)" || true
  capture "objdump-$variant" sh -c "'$objdump_cmd' -d '$(actual_binary_path "$work_root" redis-server)' | grep -E 'vsetvli|vle8\\.v|vfirst\\.m|vredsum\\.vs|vse8\\.v' || true" || true
}

archive_driver_tmp() {
  work_root=$1
  archive_root=$2

  mkdir -p "$archive_root"
  for test_tmp in tests/tmp tests/cluster/tmp tests/sentinel/tmp; do
    if [ -d "$work_root/$test_tmp" ]; then
      parent_dir=$(dirname "$test_tmp")
      mkdir -p "$archive_root/$parent_dir"
      cp -a "$work_root/$test_tmp" "$archive_root/$test_tmp"
    fi
  done
}

run_driver() {
  variant=$1
  cpu=$2
  work_root=$3
  driver=$4

  rm -rf "$work_root/tests/tmp" "$work_root/tests/cluster/tmp" "$work_root/tests/sentinel/tmp"
  mkdir -p "$work_root/tmp" "$work_root/tests/tmp" "$work_root/tests/cluster/tmp" "$work_root/tests/sentinel/tmp"
  driver_artifacts="$results_dir/artifacts-$variant-$driver"
  mkdir -p "$driver_artifacts"

  set +e
  if [ "$driver" = runtest ]; then
    (
      cd "$work_root"
      # shellcheck disable=SC2086
      env QEMU_CPU="$cpu" "./$driver" --verbose --dump-logs $extra_args
    ) >"$results_dir/$driver-$variant.out" 2>"$results_dir/$driver-$variant.err"
  else
    (
      cd "$work_root"
      env QEMU_CPU="$cpu" "./$driver" --dont-clean
    ) >"$results_dir/$driver-$variant.out" 2>"$results_dir/$driver-$variant.err"
  fi
  status=$?
  set -e
  printf '%s\n' "$status" >"$results_dir/$driver-$variant.exit"

  archive_driver_tmp "$work_root" "$driver_artifacts"
  return "$status"
}

scalar_root="$work_base/scalar"
prepare_tree scalar rv64gc "$scalar_root"

rvv_root="$work_base/rvv"
prepare_tree rvv rv64gcv "$rvv_root"

scalar_cpu="rv64,v=true,vlen=$scalar_vlen,vext_spec=v1.0"
rvv_cpu="rv64,v=true,vlen=$rvv_vlen,vext_spec=v1.0"
overall_status=0

for driver in $(printf '%s' "$drivers_csv" | tr ',' ' '); do
  if ! run_driver scalar "$scalar_cpu" "$scalar_root" "$driver"; then
    overall_status=1
  fi
  if ! run_driver rvv "$rvv_cpu" "$rvv_root" "$driver"; then
    overall_status=1
  fi
done

exit "$overall_status"
