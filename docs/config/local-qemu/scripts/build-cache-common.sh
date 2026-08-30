#!/bin/sh

source_manifest() {
  source_root=$1
  manifest_out=$2
  manifest_tmp="$manifest_out.tmp"

  find "$source_root" \
    \( -path "$source_root/.git" -o -path "$source_root/.git/*" \
       -o -path "$source_root/results" -o -path "$source_root/results/*" \
       -o -path "$source_root/.qemu-cache" -o -path "$source_root/.qemu-cache/*" \
       -o -path "$source_root/deps/jemalloc/conf4424" \
       -o -path "$source_root/deps/jemalloc/conf4424.file" \
       -o -path "$source_root/deps/jemalloc/confdefs.h" \
       -o -path "$source_root/deps/jemalloc/conftest.out" \) -prune -o \
    -type f -print |
    sed "s#^$source_root/##" |
    LC_ALL=C sort -u >"$manifest_tmp"
  mv "$manifest_tmp" "$manifest_out"
}

sanitize_tree() {
  tree=$1

  sed -i 's/\r$//' "$tree/runtest" "$tree/runtest-cluster" "$tree/runtest-sentinel" "$tree/src/mkreleasehdr.sh"
  find "$tree/tests" -type f -name '*.tcl' -exec sed -i 's/\r$//' {} +
}

rebuild_tree_from_manifest() {
  tree=$1
  current_manifest=$2

  rm -rf "$tree"
  mkdir -p "$tree"

  while IFS= read -r path; do
    path=$(printf '%s' "$path" | tr -d '\r')
    [ -n "$path" ] || continue
    case "$path" in
      /*|../*|*/../*|.) echo "invalid source path: $path" >&2; exit 20 ;;
    esac
    mkdir -p "$(dirname "$tree/$path")"
    cp -p "$source_root/$path" "$tree/$path"
  done <"$current_manifest"
}

cache_state_matches() {
  tree=$1
  cache_build_key=$2
  cache_tag=$3
  legacy_cache_tags=${4:-}

  [ -d "$tree" ] || return 1
  [ -f "$tree/.s2603-build-flags" ] || return 1
  [ "$(cat "$tree/.s2603-build-flags")" = "$cache_build_key" ] || return 1
  if [ -n "$cache_tag" ]; then
    [ -f "$tree/.s2603-build-cache-tag" ] || return 1
    stored_cache_tag=$(cat "$tree/.s2603-build-cache-tag")
    if [ "$stored_cache_tag" != "$cache_tag" ]; then
      case ",$legacy_cache_tags," in
        *,"$stored_cache_tag",*) ;;
        *) return 1 ;;
      esac
    fi
  fi
  return 0
}

write_cache_state() {
  tree=$1
  cache_build_key=$2
  cache_tag=$3

  printf '%s\n' "$cache_build_key" >"$tree/.s2603-build-flags"
  printf '%s\n' "$cache_tag" >"$tree/.s2603-build-cache-tag"
}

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

  makefile_path="${S2603_BUILD_MAKEFILE:-$source_root/src/Makefile}"
  s2603_server_objs=$(sed -n 's/^REDIS_SERVER_OBJ=//p' "$makefile_path")
  s2603_vec_sets_objs=$(sed -n 's/^REDIS_VEC_SETS_OBJ=//p' "$makefile_path")
  s2603_cli_objs=$(sed -n 's/^REDIS_CLI_OBJ=//p' "$makefile_path")
  s2603_benchmark_objs=$(sed -n 's/^REDIS_BENCHMARK_OBJ=//p' "$makefile_path")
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

  if list_has_word "$targets" redis-server ||
     list_has_word "$targets" redis-sentinel ||
     list_has_word "$targets" redis-check-rdb ||
     list_has_word "$targets" redis-check-aof; then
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
  sync_need_modules=0
  sync_need_test_modules=0
  sync_invalidated_objects=
  sync_requires_clean=0
}

build_plan_refresh_scope() {
  if [ "${sync_need_modules:-0}" = 1 ] || [ "${sync_need_test_modules:-0}" = 1 ]; then
    sync_scope=full
    return 0
  fi
  sync_scope=$(build_scope_from_targets "${sync_targets:-}")
}

build_plan_add_target() {
  append_unique_word sync_targets "$1"
  build_plan_refresh_scope
}

build_plan_add_server_group() {
  build_plan_add_target redis-server
  build_plan_add_target redis-sentinel
  build_plan_add_target redis-check-rdb
  build_plan_add_target redis-check-aof
}

build_plan_add_cli_group() {
  build_plan_add_target redis-cli
}

build_plan_add_benchmark_group() {
  build_plan_add_target redis-benchmark
}

build_plan_mark_full() {
  sync_requires_clean=1
  sync_need_modules=${S2603_BUILD_PLAN_MODULES_ON_FULL:-0}
  sync_need_test_modules=${S2603_BUILD_PLAN_TEST_MODULES_ON_FULL:-0}
  build_plan_add_server_group
  build_plan_add_cli_group
  build_plan_add_benchmark_group
  sync_scope=full
}

build_plan_mark_object() {
  obj_name=$1
  matched=0

  append_unique_word sync_invalidated_objects "$obj_name"
  load_target_object_sets
  if list_has_word "$s2603_server_objs" "$obj_name"; then
    build_plan_add_server_group
    matched=1
  fi
  if list_has_word "$s2603_vec_sets_objs" "$obj_name"; then
    build_plan_add_server_group
    matched=1
  fi
  if list_has_word "$s2603_cli_objs" "$obj_name"; then
    build_plan_add_cli_group
    matched=1
  fi
  if list_has_word "$s2603_benchmark_objs" "$obj_name"; then
    build_plan_add_benchmark_group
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
  need_modules=${4:-0}
  need_test_modules=${5:-0}
  invalidated_objects=${6:-}
  requires_clean=${7:-0}

  {
    printf 'S2603_BUILD_SCOPE=%s\n' "$scope"
    printf 'S2603_BUILD_TARGETS=%s\n' "${targets:-none}"
    printf 'S2603_BUILD_MODULES=%s\n' "$need_modules"
    printf 'S2603_BUILD_TEST_MODULES=%s\n' "$need_test_modules"
    printf 'S2603_BUILD_INVALIDATED_OBJECTS=%s\n' "${invalidated_objects:-none}"
    printf 'S2603_BUILD_CLEAN=%s\n' "$requires_clean"
  } >"$out_path"
}

sync_tree() {
  sync_name=$1
  tree=$2
  current_manifest=$3
  prior_manifest="$tree/.s2603-sync-files"
  stale_manifest="$tree/.s2603-stale-files"
  build_plan_reset

  [ -f "$current_manifest" ] || { echo "missing source inventory: $current_manifest" >&2; exit 21; }
  mkdir -p "$tree"
  if [ -f "$prior_manifest" ]; then
    LC_ALL=C sort -u "$prior_manifest" -o "$prior_manifest"
    LC_ALL=C comm -23 "$prior_manifest" "$current_manifest" >"$stale_manifest"
    while IFS= read -r path; do
      path=$(printf '%s' "$path" | tr -d '\r')
      [ -n "$path" ] || continue
      case "$path" in
        /*|../*|*/../*|.) echo "invalid stale source path: $path" >&2; exit 22 ;;
      esac
      rm -f "$tree/$path"
      mark_build_scope "$tree" "$path"
    done <"$stale_manifest"
  fi

  while IFS= read -r path; do
    path=$(printf '%s' "$path" | tr -d '\r')
    [ -n "$path" ] || continue
    case "$path" in
      /*|../*|*/../*|.) echo "invalid source path: $path" >&2; exit 23 ;;
    esac
    changed=1
    if [ -e "$tree/$path" ]; then
      case $path in
        deps/*)
          [ "$(stat -c '%s:%y' "$source_root/$path" 2>/dev/null)" = \
            "$(stat -c '%s:%y' "$tree/$path" 2>/dev/null)" ] && changed=0
          ;;
        *) cmp -s "$source_root/$path" "$tree/$path" && changed=0 ;;
      esac
    fi
    if [ -e "$source_root/$path" ] && [ "$changed" = 1 ]; then
      mkdir -p "$(dirname "$tree/$path")"
      cp -p "$source_root/$path" "$tree/$path"
      mark_build_scope "$tree" "$path"
    fi
  done <"$current_manifest"

  cp -p "$current_manifest" "$prior_manifest"
  for obj_name in ${sync_invalidated_objects:-}; do
    rm -f "$tree/src/$obj_name"
  done
  tree_sync_scope=$sync_scope
  tree_sync_targets=${sync_targets:-}
  tree_sync_need_modules=${sync_need_modules:-0}
  tree_sync_need_test_modules=${sync_need_test_modules:-0}
  tree_sync_invalidated_objects=${sync_invalidated_objects:-}
  tree_sync_requires_clean=${sync_requires_clean:-0}
}

actual_binary_path() {
  tree=$1
  name=$2

  if [ -f "$tree/src/$name.riscv" ]; then
    printf '%s\n' "$tree/src/$name.riscv"
  else
    printf '%s\n' "$tree/src/$name"
  fi
}

wrap_qemu_binary() {
  tree=$1
  name=$2
  wrapper="$tree/src/$name"
  elf="$tree/src/$name.riscv"

  [ -f "$wrapper" ] || return 0
  if head -n 1 "$wrapper" 2>/dev/null | grep -q '^#!/bin/sh$'; then
    return 0
  fi

  rm -f "$elf"
  mv "$wrapper" "$elf"
  cat >"$wrapper" <<EOF
#!/bin/sh
exec qemu-rvv "\$(dirname "\$0")/$name.riscv" "\$@"
EOF
  chmod +x "$wrapper"
}

wrap_qemu_binaries() {
  tree=$1
  shift

  for name in "$@"; do
    wrap_qemu_binary "$tree" "$name"
  done
}

restore_source_files() {
  tree=$1
  shift

  for path in "$@"; do
    [ -f "$source_root/$path" ] || continue
    mkdir -p "$(dirname "$tree/$path")"
    cp -p "$source_root/$path" "$tree/$path"
    case $path in
      *.sh) sed -i 's/\r$//' "$tree/$path" ;;
    esac
  done
}
