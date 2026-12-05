#!/usr/bin/env bash
# 负向/正向测试：docker-import.sh 的顺序与失败保留语义。
# 用假 docker 命令模拟 load/verify，断言：
#   load 失败 / 镜像校验失败 / SHA 篡改 / marker 写入失败 -> 全部 tar 保留、marker 缺失；
#   全部成功 -> marker 写入后才删除 tar。
# 用法：negative-docker-import-test.sh --out-dir DIR
set -Eeuo pipefail

OUT_DIR=""

log() {
  printf '[negative-docker-import] %s\n' "$*" >&2
}

die() {
  printf '[negative-docker-import] ERROR: %s\n' "$*" >&2
  exit 1
}

while (( $# > 0 )); do
  case $1 in
    --out-dir)
      OUT_DIR=${2:-}
      shift 2
      ;;
    -h|--help)
      printf '用法: %s --out-dir DIR\n' "$0" >&2
      exit 0
      ;;
    *)
      die "未知参数: $1"
      ;;
  esac
done
[[ -n $OUT_DIR ]] || die "--out-dir 必填"
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
IMPORT_SCRIPT="$SCRIPT_DIR/../config/docker-import.sh"
[[ -f $IMPORT_SCRIPT ]] || die "缺少 docker-import.sh"
if (( EUID == 0 )); then
  die "该测试需非 root 运行（marker 写入失败用例依赖权限）"
fi
mkdir -p "$OUT_DIR"
REPORT="$OUT_DIR/negative-docker-import-report.txt"
: > "$REPORT"

WORK=$(mktemp -d)
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

FAKE_BIN="$WORK/bin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/docker" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${FAKE_DOCKER_LOG:?}"
case "${1:-}" in
  info)
    exit 0
    ;;
  load)
    if [[ ${FAKE_DOCKER_MODE:-ok} == "load_fail" ]]; then
      exit 1
    fi
    echo "Loaded image: test:1.0"
    exit 0
    ;;
  images)
    if [[ ${FAKE_DOCKER_MODE:-ok} == "verify_fail" ]]; then
      exit 0
    fi
    echo "test:1.0"
    exit 0
    ;;
  image)
    if [[ ${FAKE_DOCKER_MODE:-ok} == "verify_fail" ]]; then
      exit 1
    fi
    exit 0
    ;;
  *)
    exit 1
    ;;
esac
EOF
chmod 0755 "$FAKE_BIN/docker"

make_bundle() {
  local bundle=$1
  mkdir -p "$bundle"
  cat > "$bundle/docker-compose.yaml" <<'EOF'
services:
  selftest:
    image: test:1.0
EOF
  printf 'tar-one\n' > "$bundle/one.tar"
  printf 'tar-two\n' > "$bundle/two.tar"
  ( cd "$bundle" && sha256sum docker-compose.yaml one.tar two.tar > SHA256SUMS )
}

tar_count() {
  find "$1" -maxdepth 1 -type f -name '*.tar' | wc -l
}

run_case() {
  # run_case <name> <mode> <bundle> <marker> [tamper]
  local name=$1 mode=$2 bundle=$3 marker=$4 tamper=${5:-no} rc=0 out=""
  if [[ $tamper == "yes" ]]; then
    printf 'tampered\n' >> "$bundle/one.tar"
  fi
  out=$(PATH="$FAKE_BIN:$PATH" \
    FAKE_DOCKER_MODE="$mode" \
    FAKE_DOCKER_LOG="$WORK/docker-calls.log" \
    XBITS_DOCKER_BUNDLE="$bundle" \
    XBITS_DOCKER_MARKER="$marker" \
    bash "$IMPORT_SCRIPT" 2>&1) || rc=$?
  {
    printf 'case: %s\n' "$name"
    printf 'exit_code: %s\n' "$rc"
    printf 'tar_remaining: %s\n' "$(tar_count "$bundle")"
    if [[ -f $marker ]]; then printf 'marker: present\n'; else printf 'marker: absent\n'; fi
    printf 'output: %s\n' "$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-400)"
  } >> "$REPORT"
  CASE_RC=$rc
  CASE_TARS=$(tar_count "$bundle")
  CASE_MARKER=absent
  if [[ -f $marker ]]; then
    CASE_MARKER=present
  fi
}

assert_failed_kept() {
  local name=$1
  (( CASE_RC != 0 )) || die "用例 $name 应失败但成功"
  (( CASE_TARS > 0 )) || die "用例 $name 失败后 tar 被删除（应保留）"
  [[ $CASE_MARKER == "absent" ]] || die "用例 $name 失败后仍写了 marker"
}

# 1) load 失败：保留 tar、无 marker。
B1="$WORK/load_fail"; make_bundle "$B1"; M1="$WORK/marker-load"
run_case load_fail load_fail "$B1" "$M1"
assert_failed_kept load_fail
log "load_fail: PASS（tar 保留，marker 缺失）"

# 2) 镜像可见性校验失败：保留 tar、无 marker。
B2="$WORK/verify_fail"; make_bundle "$B2"; M2="$WORK/marker-verify"
run_case verify_fail verify_fail "$B2" "$M2"
assert_failed_kept verify_fail
log "verify_fail: PASS（tar 保留，marker 缺失）"

# 3) SHA256 篡改：不 load、保留 tar、无 marker。
B3="$WORK/sha_fail"; make_bundle "$B3"; M3="$WORK/marker-sha"
: > "$WORK/docker-calls.log"
run_case sha_tamper ok "$B3" "$M3" yes
assert_failed_kept sha_tamper
if grep -q '^load ' "$WORK/docker-calls.log"; then
  die "SHA 篡改后仍调用了 docker load"
fi
log "sha_tamper: PASS（未 load，tar 保留，marker 缺失）"

# 4) marker 写入失败（目录只读）：保留 tar、marker 缺失。
B4="$WORK/marker_fail"; make_bundle "$B4"
M4_DIR="$WORK/marker-readonly"; mkdir -p "$M4_DIR"; chmod 0555 "$M4_DIR"
M4="$M4_DIR/done"
run_case marker_fail ok "$B4" "$M4"
assert_failed_kept marker_fail
chmod 0755 "$M4_DIR"
log "marker_fail: PASS（tar 保留，marker 缺失）"

# 5) 全部成功：marker 写入且 tar 删除、compose 保留。
B5="$WORK/success"; make_bundle "$B5"; M5="$WORK/marker-success"
run_case success ok "$B5" "$M5"
(( CASE_RC == 0 )) || die "success 用例应成功但失败（rc=$CASE_RC）"
(( CASE_TARS == 0 )) || die "success 用例 tar 未删除"
[[ $CASE_MARKER == "present" ]] || die "success 用例缺少 marker"
[[ -f "$B5/docker-compose.yaml" ]] || die "success 用例 compose 丢失"
log "success: PASS（marker 后删除 tar，compose 保留）"

printf 'negative_docker_import_test: PASS (load/verify/sha/marker 失败均保留 tar；成功顺序正确)\n'
