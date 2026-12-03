#!/usr/bin/env bash
# 上游可用性前置检查：确认目标发行版、代号、架构与软件源在归档中真实存在。
# 不臆造版本代号；归档不匹配时构建直接失败。由 CI 在构建前执行，本地禁止运行。
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)
CONFIG_DIR="$PROJECT_DIR/config"
PROFILE_FILE="$CONFIG_DIR/iso-profile.conf"

log() {
  printf '[upstream] %s\n' "$*"
}

die() {
  printf '[upstream] ERROR: %s\n' "$*" >&2
  exit 1
}

profile_get() {
  local file=$1 key=$2 value
  value=$(sed -n "s/^${key}=//p" "$file" | head -n 1)
  [[ -n $value ]] || die "配置项缺失: $key ($file)"
  value=${value#\"}
  value=${value%\"}
  printf '%s\n' "$value"
}

UBUNTU_RELEASE=$(profile_get "$PROFILE_FILE" UBUNTU_RELEASE)
UBUNTU_CODENAME=$(profile_get "$PROFILE_FILE" UBUNTU_CODENAME)
UBUNTU_ARCH=$(profile_get "$PROFILE_FILE" UBUNTU_ARCH)
UBUNTU_MIRROR=$(profile_get "$PROFILE_FILE" UBUNTU_MIRROR)
UBUNTU_SECURITY_MIRROR=$(profile_get "$PROFILE_FILE" UBUNTU_SECURITY_MIRROR)

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

RELEASE_URL="$UBUNTU_MIRROR/dists/$UBUNTU_CODENAME/Release"
log "检查 $RELEASE_URL"
curl -fsS --retry 3 --connect-timeout 20 --max-time 120 -o "$TMP_DIR/Release" "$RELEASE_URL"

grep -q "^Version: $UBUNTU_RELEASE$" "$TMP_DIR/Release" \
  || die "Release 中 Version 不是 $UBUNTU_RELEASE"
grep -q "^Codename: $UBUNTU_CODENAME$" "$TMP_DIR/Release" \
  || die "Release 中 Codename 不是 $UBUNTU_CODENAME"

if ! awk -v arch="$UBUNTU_ARCH" '
  /^Architectures:/ {
    for (i = 2; i <= NF; i++) {
      if ($i == arch) { found = 1 }
    }
  }
  END { exit(found ? 0 : 1) }
' "$TMP_DIR/Release"; then
  die "Release 未声明架构 $UBUNTU_ARCH"
fi

log "检查基础源 Packages 索引"
curl -fsS --retry 3 --connect-timeout 20 --max-time 300 -o /dev/null \
  "$UBUNTU_MIRROR/dists/$UBUNTU_CODENAME/main/binary-$UBUNTU_ARCH/Packages.gz"

log "检查安全源 $UBUNTU_SECURITY_MIRROR/dists/$UBUNTU_CODENAME-security/Release"
curl -fsS --retry 3 --connect-timeout 20 --max-time 120 -o /dev/null \
  "$UBUNTU_SECURITY_MIRROR/dists/$UBUNTU_CODENAME-security/Release"

SUITE_DATE=$(sed -n 's/^Date: //p' "$TMP_DIR/Release" | head -n 1)
log "上游可用：Ubuntu $UBUNTU_RELEASE ($UBUNTU_CODENAME) $UBUNTU_ARCH，套件日期 $SUITE_DATE"
