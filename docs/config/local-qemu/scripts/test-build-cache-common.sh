#!/bin/sh
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$script_dir/build-cache-common.sh"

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

tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/s2603-build-cache.XXXXXX")
trap 'rm -rf "$tmp_root"' EXIT INT TERM
source_root="$tmp_root/source"
tree="$tmp_root/tree"
manifest="$tmp_root/source-manifest.list"

mkdir -p "$source_root/src" "$source_root/docs" "$source_root/modules/vector-sets" \
  "$tree/src" "$tree/modules/vector-sets"
cat >"$source_root/src/Makefile" <<'EOF'
REDIS_SERVER_OBJ=foo.o
REDIS_VEC_SETS_OBJ=hnsw.o
REDIS_CLI_OBJ=
REDIS_BENCHMARK_OBJ=
EOF
printf 'first\n' >"$source_root/src/foo.c"
printf 'first\n' >"$source_root/modules/vector-sets/hnsw.c"
printf 'first\n' >"$source_root/modules/vector-sets/hnsw.h"
printf 'first\n' >"$source_root/src/shared.h"
printf 'first\n' >"$source_root/docs/retest.txt"
cp -a "$source_root/." "$tree/"
printf 'foo.o: foo.c shared.h\n' >"$tree/src/foo.d"
printf 'hnsw.o: ../modules/vector-sets/hnsw.c ../modules/vector-sets/hnsw.h\n' >"$tree/src/hnsw.d"
printf 'object\n' >"$tree/src/foo.o"
printf '%s\n' docs/retest.txt modules/vector-sets/hnsw.c \
  modules/vector-sets/hnsw.h src/Makefile \
  src/foo.c src/shared.h >"$manifest"
cp "$manifest" "$tree/.s2603-sync-files"
printf 'rv64gc coverage=0\n' >"$tree/.s2603-build-flags"
printf 'legacy-image-hash\n' >"$tree/.s2603-build-cache-tag"
cache_state_matches "$tree" 'rv64gc coverage=0' 'build-environment-hash' 'legacy-image-hash'
write_cache_state "$tree" 'rv64gc coverage=0' 'build-environment-hash'
cache_state_matches "$tree" 'rv64gc coverage=0' 'build-environment-hash'

printf 'second\n' >"$source_root/src/foo.c"
sync_tree scalar "$tree" "$manifest"
[ "$tree_sync_scope" = server ]
[ "$tree_sync_invalidated_objects" = foo.o ]
[ ! -e "$tree/src/foo.o" ]
[ "$tree_sync_requires_clean" = 0 ]

printf 'object\n' >"$tree/src/foo.o"
printf 'second\n' >"$source_root/src/shared.h"
sync_tree scalar "$tree" "$manifest"
[ "$tree_sync_scope" = server ]
[ "$tree_sync_invalidated_objects" = foo.o ]
[ ! -e "$tree/src/foo.o" ]
[ "$tree_sync_requires_clean" = 0 ]

printf 'object\n' >"$tree/src/foo.o"
printf 'second\n' >"$source_root/modules/vector-sets/hnsw.c"
sync_tree scalar "$tree" "$manifest"
[ "$tree_sync_scope" = server ]
[ "$tree_sync_invalidated_objects" = hnsw.o ]
[ ! -e "$tree/src/hnsw.o" ]
[ "$tree_sync_requires_clean" = 0 ]

printf 'object\n' >"$tree/src/hnsw.o"
printf 'second\n' >"$source_root/modules/vector-sets/hnsw.h"
sync_tree scalar "$tree" "$manifest"
[ "$tree_sync_scope" = server ]
[ "$tree_sync_invalidated_objects" = hnsw.o ]
[ ! -e "$tree/src/hnsw.o" ]
[ "$tree_sync_requires_clean" = 0 ]

printf 'object\n' >"$tree/src/foo.o"
printf 'second\n' >"$source_root/docs/retest.txt"
sync_tree scalar "$tree" "$manifest"
[ "$tree_sync_scope" = none ]
[ -e "$tree/src/foo.o" ]
[ "$tree_sync_requires_clean" = 0 ]

printf '# changed build graph\n' >>"$source_root/src/Makefile"
sync_tree scalar "$tree" "$manifest"
[ "$tree_sync_scope" = full ]
[ "$tree_sync_requires_clean" = 1 ]

printf 'S2603_BUILD_CACHE_COMMON_PASS\n'
