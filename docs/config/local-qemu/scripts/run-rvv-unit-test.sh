#!/bin/sh
set -eu

source_root=${1:-/source}
test_unit=${S2603_TEST_UNIT:-unit/protocol}
test_driver=${S2603_TEST_DRIVER:-runtest}
test_scope=${S2603_TEST_SCOPE:-targeted}
test_args=${S2603_TEST_ARGS:-}
work_root=${S2603_WORK_ROOT:-/cache/unit-tests/${S2603_MARCH:-rv64gcv}}
march=${S2603_MARCH:-rv64gcv}
global_march=$march
obj_march=
if [ "$march" = rv64gcv ]; then
    global_march=rv64gc
    obj_march=1
fi
incremental_builds=${S2603_INCREMENTAL_BUILDS:-1}
force_rebuild=${S2603_FORCE_REBUILD:-0}
cache_tag=${S2603_BUILD_CACHE_TAG:-}
legacy_cache_tags=${S2603_BUILD_CACHE_LEGACY_TAGS:-}
rvv_coverage=${S2603_RVV_COVERAGE:-0}
source_manifest_path=${S2603_SOURCE_MANIFEST:-/tmp/s2603-source-manifest-$$.list}
build_scope_file=${S2603_BUILD_SCOPE_FILE:-}
wrapper_bins='redis-server redis-sentinel redis-cli redis-benchmark redis-check-rdb redis-check-aof'

. "$source_root/docs/config/local-qemu/scripts/build-cache-common.sh"
source_manifest "$source_root" "$source_manifest_path"
case "$rvv_coverage" in
    0|1) ;;
    *) echo "invalid S2603_RVV_COVERAGE: $rvv_coverage" >&2; exit 2 ;;
esac
S2603_BUILD_PLAN_MODULES_ON_FULL=0
S2603_BUILD_PLAN_TEST_MODULES_ON_FULL=0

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

build_flags="-march=$global_march -mabi=lp64d"
build_config="REDIS_RVV_COVERAGE=$rvv_coverage"
build_cache_key="$build_flags $build_config S2603_RVV_OBJ_MARCH=$obj_march S2603_RVV_LAYOUT=resp-tu-hnsw-v2"
scope=full
build_targets='redis-server redis-sentinel redis-cli redis-benchmark redis-check-rdb redis-check-aof'
build_modules=0
build_test_modules=0

if [ "$test_scope" = full ]; then
    build_modules=1
    build_test_modules=1
    S2603_BUILD_PLAN_MODULES_ON_FULL=1
    S2603_BUILD_PLAN_TEST_MODULES_ON_FULL=1
fi

if [ "$force_rebuild" = 1 ] || [ "$incremental_builds" != 1 ] || ! cache_state_matches "$work_root" "$build_cache_key" "$cache_tag" "$legacy_cache_tags"; then
    rebuild_tree_from_manifest "$work_root" "$source_manifest_path"
else
    sync_tree unit "$work_root" "$source_manifest_path"
    scope=$tree_sync_scope
    build_targets=${tree_sync_targets:-}
    build_modules=${tree_sync_need_modules:-0}
    build_test_modules=${tree_sync_need_test_modules:-0}
    if [ "$test_scope" != full ]; then
        build_modules=0
        build_test_modules=0
    fi
fi

cd "$work_root"
sanitize_tree "$work_root"
if [ -n "$build_scope_file" ]; then
    write_build_scope_file "$build_scope_file" "$scope" "$build_targets" "$build_modules" "$build_test_modules"
fi
if [ "$scope" != none ]; then
    env REDIS_RVV_COVERAGE="$rvv_coverage" S2603_RVV_OBJ_MARCH="$obj_march" make -C src -j"${S2603_BUILD_JOBS:-2}" \
        $build_targets \
        MALLOC=libc BUILD_TLS=no \
        CC=riscv64-linux-gnu-gcc AR=riscv64-linux-gnu-ar RANLIB=riscv64-linux-gnu-ranlib \
        OPT=-O3 CFLAGS="$build_flags"
fi

if [ "$test_scope" = full ] && [ "$build_modules" = 1 -o ! -d tests/modules ]; then
    make -C src/modules -j"${S2603_BUILD_JOBS:-2}" \
        CC=riscv64-linux-gnu-gcc LD=riscv64-linux-gnu-gcc \
        S2603_RVV_OBJ_MARCH="$obj_march" \
        CFLAGS="$build_flags"
fi
if [ "$test_scope" = full ] && [ "$build_test_modules" = 1 -o ! -d tests/modules ]; then
    make -C tests/modules -j"${S2603_BUILD_JOBS:-2}" \
        CC=riscv64-linux-gnu-gcc LD=riscv64-linux-gnu-gcc \
        S2603_RVV_OBJ_MARCH="$obj_march" \
        CFLAGS="$build_flags"
fi

if [ "$scope" != none ]; then
    wrap_qemu_binaries "$work_root" $wrapper_bins
    restore_source_files "$work_root" src/commands.def src/fmtargs.h src/mkreleasehdr.sh
    write_cache_state "$work_root" "$build_cache_key" "$cache_tag"
fi

set +e
if [ "$test_driver" != runtest ]; then
    if [ "$test_scope" != full ]; then
        echo "S2603_TEST_DRIVER=$test_driver requires S2603_TEST_SCOPE=full" >&2
        exit 2
    fi
    # S2603_TEST_ARGS is limited to test-driver options such as --dont-clean.
    # Word splitting is intentional so the driver receives separate argv items.
    # shellcheck disable=SC2086
    "./$test_driver" $test_args
elif [ "$test_scope" = full ]; then
    # shellcheck disable=SC2086
    ./runtest --verbose --dump-logs $test_args
else
    # shellcheck disable=SC2086
    "./$test_driver" --single "$test_unit" --verbose --dump-logs $test_args
fi
status=$?
set -e

if [ -n "${S2603_ARTIFACT_DIR:-}" ]; then
    mkdir -p "$S2603_ARTIFACT_DIR"
    for test_tmp in tests/tmp tests/cluster/tmp tests/sentinel/tmp; do
        if [ -d "$test_tmp" ]; then
            cp -a "$test_tmp" "$S2603_ARTIFACT_DIR/"
        fi
    done
fi

exit "$status"
