#!/usr/bin/env bash
# 负向测试（AUD-P3-01）：在目标 rootfs 的 dpkg 状态上安装一个“依赖不存在”的合成 deb，
# 必须显式失败且失败原因确为依赖缺失。用于证明安装路径不使用依赖强制选项、不跳过。
#
# 用法：negative-preinstall-test.sh --root DIR --out-dir DIR
# 产物：<out-dir>/negative-preinstall-report.txt
# 失败即非零退出。仅 CI root 运行。
set -Eeuo pipefail

ROOT_DIR=""
OUT_DIR=""

log() {
  printf '[negative-preinstall] %s\n' "$*" >&2
}

die() {
  printf '[negative-preinstall] ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat >&2 <<'EOF'
用法: negative-preinstall-test.sh --root DIR --out-dir DIR
EOF
}

while (( $# > 0 )); do
  case $1 in
    --root)
      ROOT_DIR=${2:-}
      shift 2
      ;;
    --out-dir)
      OUT_DIR=${2:-}
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "未知参数: $1"
      ;;
  esac
done

[[ -n $ROOT_DIR && -n $OUT_DIR ]] || { usage; die "--root 与 --out-dir 必填"; }
[[ -d $ROOT_DIR/var/lib/dpkg ]] || die "目标 rootfs 缺少 dpkg 状态: $ROOT_DIR"
if (( EUID != 0 )); then
  die "需要 root（chroot）"
fi
for cmd in dpkg-deb chroot; do
  command -v "$cmd" >/dev/null 2>&1 || die "缺少命令: $cmd"
done
mkdir -p "$OUT_DIR"
REPORT="$OUT_DIR/negative-preinstall-report.txt"

WORK_DIR=$(mktemp -d)
MOUNTS=()
cleanup() {
  local idx
  for (( idx=${#MOUNTS[@]}-1; idx>=0; idx-- )); do
    umount "${MOUNTS[idx]}" || log "警告：卸载失败 ${MOUNTS[idx]}"
  done
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# 提供最小 /dev 与 /proc，避免 dpkg 在裸 chroot 中因环境缺失误报。
if [[ -d $ROOT_DIR/dev ]]; then
  mount --bind /dev "$ROOT_DIR/dev"
  MOUNTS+=("$ROOT_DIR/dev")
fi
if [[ -d $ROOT_DIR/proc ]]; then
  mount -t proc proc "$ROOT_DIR/proc"
  MOUNTS+=("$ROOT_DIR/proc")
fi

PKG_DIR="$WORK_DIR/pkg"
mkdir -p "$PKG_DIR/DEBIAN"
cat > "$PKG_DIR/DEBIAN/control" <<'EOF'
Package: xbits-negative-preinstall
Version: 0.0.1
Architecture: all
Maintainer: Xbits CI <ci@example.invalid>
Section: misc
Priority: optional
Depends: xbits-dependency-that-does-not-exist (>= 99)
Description: CI negative test package with an unsatisfiable dependency
EOF
BAD_DEB="$WORK_DIR/xbits-negative-preinstall_0.0.1_all.deb"
dpkg-deb --build --root-owner-group "$PKG_DIR" "$BAD_DEB" >/dev/null

STAGE=/var/tmp/xbits-negative-preinstall
rm -rf "$ROOT_DIR$STAGE"
mkdir -p "$ROOT_DIR$STAGE"
cp -- "$BAD_DEB" "$ROOT_DIR$STAGE/"

RC=0
OUTPUT=$(chroot "$ROOT_DIR" /bin/sh -c "dpkg -i $STAGE/*.deb" 2>&1) || RC=$?
{
  printf 'test_package: xbits-negative-preinstall\n'
  printf 'missing_dependency: xbits-dependency-that-does-not-exist\n'
  printf 'dpkg_exit_code: %s\n' "$RC"
  printf 'dpkg_output_begin\n'
  printf '%s\n' "$OUTPUT"
  printf 'dpkg_output_end\n'
} > "$REPORT"
rm -rf "$ROOT_DIR$STAGE"

if (( RC == 0 )); then
  die "依赖缺失的 deb 安装成功（负向测试失败）"
fi
case $OUTPUT in
  *"dependency problems"*|*"Depends:"*"not installed"*) ;;
  *) die "安装失败但原因不是依赖缺失，无法证明负向行为（详见 $REPORT）" ;;
esac
STATUS=$(chroot "$ROOT_DIR" dpkg-query -W -f='${Status}' xbits-negative-preinstall 2>/dev/null) \
  || STATUS=""
if [[ $STATUS == *"install ok installed"* ]]; then
  die "缺依赖的包被错误标记为 installed（负向测试失败）"
fi
printf 'negative_preinstall_test: PASS (dpkg rc=%s, status=%s)\n' "$RC" "${STATUS:-absent}"
log "负向测试通过：缺依赖的 deb 被显式拒绝（rc=$RC）"
