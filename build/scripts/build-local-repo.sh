#!/usr/bin/env bash
# 在 ISO 内生成离线 apt 仓库（AUD-2）：让 Subiquity/curtin 的 `apt-get update`
# 与可能的包安装全部走 ISO 本地介质，不需要外网。
#
# 依据（上游行为）：
#   - subiquity/server/apt.py configure_for_install：目标层若没有
#     /etc/apt/sources.list.d/cdrom.sources，会写入
#     `deb [check-date=no] file:///cdrom <codename> main restricted`，
#     随后在目标层执行 apt-get update。因此 /cdrom 必须是合法 apt 仓库。
#   - 官方 26.04 live-server ISO 正是这样布局（ISO 内含 /dists 与 /pool）。
#   - curtin curthooks 仅在 boot 包「未安装」时才 install_packages；目标层已预置
#     这些包，正常情况下不会触发下载。池用于兜底 + 让 apt-get update 成功。
#
# 用法：build-local-repo.sh --root DIR --out-dir DIR --packages "pkg1 pkg2 ..."
#   --root      目标系统 rootfs（取 codename、apt 源，并作为 chroot 下载依赖）
#   --out-dir   ISO 根目录（把 dists/ 与 pool/ 写到这里）
#   --packages  必须进池的包（空格分隔）
# 失败即非零退出。本地禁止运行。
set -Eeuo pipefail

ROOT_DIR=""
OUT_DIR=""
PACKAGES=""

log() {
  printf '[local-repo] %s\n' "$*" >&2
}

die() {
  printf '[local-repo] ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat >&2 <<'EOF'
用法: build-local-repo.sh --root DIR --out-dir DIR --packages "pkg1 pkg2 ..."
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
    --packages)
      PACKAGES=${2:-}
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

[[ -n $ROOT_DIR && -n $OUT_DIR && -n $PACKAGES ]] || {
  usage
  die "--root / --out-dir / --packages 均为必填"
}
[[ -d $ROOT_DIR ]] || die "目标 rootfs 不存在: $ROOT_DIR"
[[ -d $OUT_DIR ]] || die "ISO 根目录不存在: $OUT_DIR"
if (( EUID != 0 )); then
  die "需要 root 权限执行，请在 CI 中通过 sudo 运行"
fi

for cmd in dpkg-scanpackages chroot gzip awk stat; do
  command -v "$cmd" >/dev/null 2>&1 || die "缺少命令: $cmd"
done

CODENAME=$(awk -F= '/^VERSION_CODENAME=/{gsub(/"/, "", $2); print $2}' "$ROOT_DIR/etc/os-release")
[[ -n $CODENAME ]] || die "无法从目标 rootfs 读取 VERSION_CODENAME"

POOL_DIR="$OUT_DIR/pool/main"
DIST_DIR="$OUT_DIR/dists/$CODENAME/main/binary-amd64"
rm -rf "$OUT_DIR/pool" "$OUT_DIR/dists"
mkdir -p "$POOL_DIR" "$DIST_DIR"

read -r -a PKG_ARRAY <<< "$PACKAGES"
(( ${#PKG_ARRAY[@]} > 0 )) || die "--packages 为空"

# 在目标 rootfs 内下载「这些包 + 依赖」到它的 apt 缓存，再取出。
# --reinstall 保证即使已安装也会下载，从而池内确实有包体。
mkdir -p "$ROOT_DIR/var/cache/apt/archives/partial"
DOWNLOAD_SCRIPT="$ROOT_DIR/tmp/download-offline-pool.sh"
{
  printf '%s\n' '#!/bin/bash' 'set -Eeuo pipefail' 'export DEBIAN_FRONTEND=noninteractive'
  printf 'apt-get update\n'
  printf 'apt-get install -y --reinstall --download-only --no-install-recommends'
  printf ' %q' "${PKG_ARRAY[@]}"
  printf '\n'
} > "$DOWNLOAD_SCRIPT"
chmod 0755 "$DOWNLOAD_SCRIPT"
log "下载离线池包及依赖: ${PKG_ARRAY[*]}"
chroot "$ROOT_DIR" /bin/bash /tmp/download-offline-pool.sh
rm -f "$DOWNLOAD_SCRIPT"

shopt -s nullglob
debs=("$ROOT_DIR"/var/cache/apt/archives/*.deb)
shopt -u nullglob
(( ${#debs[@]} > 0 )) || die "目标 rootfs apt 缓存中没有任何 deb（下载失败）"
cp -a "${debs[@]}" "$POOL_DIR/"
REPO_DEBS=${#debs[@]}

# 生成 Packages / Packages.gz / Release（本地 file:// 源，Check-Valid-Until: no）。
log "生成 Packages 索引（$REPO_DEBS 个 deb）"
(
  cd "$OUT_DIR"
  dpkg-scanpackages -m pool/main /dev/null > "$DIST_DIR/Packages" 2>/dev/null
  gzip -9 -c "$DIST_DIR/Packages" > "$DIST_DIR/Packages.gz"
)
[[ -s "$DIST_DIR/Packages" ]] || die "Packages 索引为空（池构建失败）"
if ! grep -q '^Package: ' "$DIST_DIR/Packages"; then
  die "Packages 索引没有任何包条目"
fi

{
  printf 'Origin: Xbits OS Base\n'
  printf 'Label: Xbits OS Base\n'
  printf 'Suite: %s\n' "$CODENAME"
  printf 'Codename: %s\n' "$CODENAME"
  printf 'Architectures: amd64\n'
  printf 'Components: main\n'
  printf 'Description: Xbits OS Base offline install pool\n'
  printf 'Date: %s\n' "$(date -u '+%a, %d %b %Y %H:%M:%S UTC')"
} > "$DIST_DIR/Release"

# 目标层 apt 源改为仅本地介质（AUD-2：不得留公网源）。
log "配置目标层 apt 源为 ISO 本地介质"
rm -f "$ROOT_DIR/etc/apt/sources.list"
rm -f "$ROOT_DIR"/etc/apt/sources.list.d/*.list "$ROOT_DIR"/etc/apt/sources.list.d/*.sources
mkdir -p "$ROOT_DIR/etc/apt/sources.list.d"
cat > "$ROOT_DIR/etc/apt/sources.list.d/cdrom.sources" <<EOF
# 由 build-local-repo.sh 生成：离线安装源，仅指向安装介质。
Types: deb
URIs: file:///cdrom
Suites: $CODENAME
Components: main restricted
Trusted: yes
Check-Valid-Until: no
EOF

# 清掉下载残留，避免把 apt 缓存打进目标 squashfs。
rm -f "$ROOT_DIR"/var/cache/apt/archives/*.deb
mkdir -p "$ROOT_DIR/var/cache/apt/archives/partial"

printf 'local_repo_codename: %s\n' "$CODENAME"
printf 'local_repo_debs: %s\n' "$REPO_DEBS"
printf 'local_repo_packages_bytes: %s\n' "$(stat -c %s "$DIST_DIR/Packages")"
log "完成：$REPO_DEBS 个 deb，codename=$CODENAME"