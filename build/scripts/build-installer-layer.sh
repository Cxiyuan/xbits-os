#!/usr/bin/env bash
# 构建 live/安装器层（FP-08 / TASK-09）：以 overlayfs 只读挂载目标系统 rootfs，
# 在 upperdir 中安装安装器专用软件包并暂存 Subiquity snap，只把增量打成独立 squashfs。
#
# 分层口径（PM 裁定，spec 0.3）：
#   - lowerdir = 目标系统 rootfs（只读，构建前后内容不变）
#   - upperdir = live/安装器层（snapd、subiquity snap 等只存在于此层）
#   - 因此目标系统 squashfs（由 lowerdir 打出）不含 snapd，FP-01 约束不被放宽。
#
# 用法：build-installer-layer.sh --root DIR --work DIR --out-dir DIR \
#         --packages FILE --snaps FILE --layer-name NAME
# 产物：<out-dir>/<layer-name>、<out-dir>/installer-layer-report.txt
# 仅允许在 CI 中由 root 执行；本地禁止运行。
set -Eeuo pipefail

ROOT_DIR=""
WORK_DIR=""
OUT_DIR=""
PACKAGES_FILE=""
SNAPS_FILE=""
LAYER_NAME=""
CONFIG_DIR=""

log() {
  printf '[installer-layer] %s\n' "$*" >&2
}

die() {
  printf '[installer-layer] ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat >&2 <<'EOF'
用法: build-installer-layer.sh --root DIR --work DIR --out-dir DIR --packages FILE --snaps FILE --layer-name NAME
  --root        目标系统 rootfs（作为 overlay lowerdir，只读）
  --work        安装器层构建中间目录（upper/work/merged）
  --out-dir     产物目录（installer squashfs 与报告）
  --packages    安装器专用 deb 包清单
  --snaps       需要暂存的 snap 清单（name/id/revision/size/sha3-384/url）
  --layer-name  安装器层文件名（来自 iso-profile.conf 的 ISO_LAYERFS_PATH）
EOF
}

while (( $# > 0 )); do
  case $1 in
    --root)
      ROOT_DIR=${2:-}
      shift 2
      ;;
    --work)
      WORK_DIR=${2:-}
      shift 2
      ;;
    --out-dir)
      OUT_DIR=${2:-}
      shift 2
      ;;
    --packages)
      PACKAGES_FILE=${2:-}
      shift 2
      ;;
    --snaps)
      SNAPS_FILE=${2:-}
      shift 2
      ;;
    --layer-name)
      LAYER_NAME=${2:-}
      shift 2
      ;;
    --config-dir)
      CONFIG_DIR=${2:-}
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

[[ -n $ROOT_DIR && -n $WORK_DIR && -n $OUT_DIR && -n $PACKAGES_FILE && -n $SNAPS_FILE && -n $LAYER_NAME ]] || {
  usage
  die "--root / --work / --out-dir / --packages / --snaps / --layer-name 均为必填"
}
[[ -d $ROOT_DIR ]] || die "目标 rootfs 不存在: $ROOT_DIR"
[[ -f $PACKAGES_FILE ]] || die "安装器包清单不存在: $PACKAGES_FILE"
[[ -f $SNAPS_FILE ]] || die "snap 清单不存在: $SNAPS_FILE"
# 层名必须形如 filesystem.<suffix>.squashfs：casper 按点号回溯父层 filesystem.squashfs。
if [[ ! $LAYER_NAME =~ ^filesystem\.[a-z0-9]+\.squashfs$ ]]; then
  die "非法层名 '$LAYER_NAME'（应形如 filesystem.installer.squashfs）"
fi
# 安装器启动单元与脚本必须随层交付，缺失则安装器无法运行。
if [[ -z $CONFIG_DIR ]]; then
  CONFIG_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../config" && pwd)
fi
for f in installer-bootstrap.sh xbits-installer-bootstrap.service xbits-subiquity.service \
  snap.subiquity.subiquity-service.override.conf; do
  [[ -f "$CONFIG_DIR/$f" ]] || die "缺少安装器启动文件: $CONFIG_DIR/$f"
done
if (( EUID != 0 )); then
  die "需要 root 权限执行（mount/chroot），请在 CI 中通过 sudo 运行"
fi

for cmd in mount umount chroot mksquashfs openssl curl stat awk sed sort find; do
  command -v "$cmd" >/dev/null 2>&1 || die "缺少命令: $cmd"
done

UPPER="$WORK_DIR/upper"
OVERLAY_WORK="$WORK_DIR/work"
MERGED="$WORK_DIR/merged"
SNAP_STAGE="/var/lib/xbits-installer/snaps"
LAYER_SQUASHFS="$OUT_DIR/$LAYER_NAME"
REPORT="$OUT_DIR/installer-layer-report.txt"

rm -rf "$UPPER" "$OVERLAY_WORK" "$MERGED" "$LAYER_SQUASHFS" "$REPORT"
mkdir -p "$UPPER" "$OVERLAY_WORK" "$MERGED" "$OUT_DIR"

MOUNTS=()
cleanup() {
  local idx
  for (( idx=${#MOUNTS[@]}-1; idx>=0; idx-- )); do
    umount "${MOUNTS[idx]}" || log "警告：卸载失败 ${MOUNTS[idx]}"
  done
  MOUNTS=()
}
trap cleanup EXIT

add_mount() {
  MOUNTS+=("$1")
}

log "overlayfs: lowerdir=$ROOT_DIR（只读），upperdir=$UPPER"
mount -t overlay overlay \
  -o "lowerdir=$ROOT_DIR,upperdir=$UPPER,workdir=$OVERLAY_WORK" "$MERGED"
add_mount "$MERGED"

# 仅影响 merged 视图，不写入 upperdir。
mount --bind /dev "$MERGED/dev"
add_mount "$MERGED/dev"
mount --bind /dev/pts "$MERGED/dev/pts"
add_mount "$MERGED/dev/pts"
mount -t proc proc "$MERGED/proc"
add_mount "$MERGED/proc"
# 用独立 sysfs 而不是 bind 宿主 /sys：/sys/kernel/security 是独立 securityfs 挂载，
# 独立 sysfs 下为空，可避免包 postinst 把 AppArmor 策略加载进构建机内核。
mount -t sysfs sysfs "$MERGED/sys"
add_mount "$MERGED/sys"
# bind mount 而不是拷贝，避免把构建机 DNS 写进安装器层。
mount --bind /etc/resolv.conf "$MERGED/etc/resolv.conf"
add_mount "$MERGED/etc/resolv.conf"

# chroot 内禁止服务自启动（snapd 等包的 postinst 会尝试启动服务）。
cat > "$MERGED/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
# 安装器层构建期间阻止 deb 维护脚本启动服务；安装结束前删除。
exit 101
EOF
chmod 0755 "$MERGED/usr/sbin/policy-rc.d"

mapfile -t INSTALLER_PKGS < <(
  awk '{ sub(/#.*/, ""); gsub(/\r/, ""); gsub(/^[ \t]+|[ \t]+$/, ""); if (length($0) > 0) print $1 }' "$PACKAGES_FILE"
)
(( ${#INSTALLER_PKGS[@]} > 0 )) || die "安装器包清单为空"

# apt 状态目录改到 /tmp（upperdir 内），安装后整体删除，避免在 /var/lib/apt 留下
# 只存在于 upper 的列表文件，也避免触碰 lowerdir 的 /var/lib/apt 结构。
INSTALL_SCRIPT="$WORK_DIR/chroot-install-installer-packages.sh"
{
  printf '%s\n' '#!/bin/bash' 'set -Eeuo pipefail' 'export DEBIAN_FRONTEND=noninteractive'
  printf 'APT_OPTS=(-o Dir::State::Lists=/tmp/apt-lists -o Dir::Cache=/tmp/apt-cache -o APT::Get::List-Cleanup=0)\n'
  # apt 在 Dir::State::Lists 下建锁文件，目录必须先存在。
  printf 'mkdir -p /tmp/apt-lists/partial /tmp/apt-cache/archives/partial\n'
  printf 'apt-get "${APT_OPTS[@]}" update\n'
  printf 'apt-get "${APT_OPTS[@]}" install -y --no-install-recommends'
  printf ' %q' "${INSTALLER_PKGS[@]}"
  printf '\napt-get check\n'
  printf 'rm -rf /tmp/apt-lists /tmp/apt-cache\n'
} > "$INSTALL_SCRIPT"
install -m 0755 "$INSTALL_SCRIPT" "$MERGED/tmp/chroot-install-installer-packages.sh"
log "安装安装器专用包: ${INSTALLER_PKGS[*]}"
chroot "$MERGED" /bin/bash /tmp/chroot-install-installer-packages.sh
rm -f "$MERGED/tmp/chroot-install-installer-packages.sh"
rm -f "$MERGED/usr/sbin/policy-rc.d"

if ! SNAPD_VERSION=$(chroot "$MERGED" dpkg-query -W -f='${Version}' snapd); then
  die "snapd 未安装到安装器层"
fi
[[ -n $SNAPD_VERSION ]] || die "snapd 版本为空"
log "snapd 已安装: $SNAPD_VERSION"

# 暂存 Subiquity 相关 snap：只做离线携带，本轮不启动安装器、不做安装验证。
install -d "$MERGED$SNAP_STAGE"
SNAP_TABLE="$WORK_DIR/installer-snaps-table.txt"
{
  printf '%-14s %-10s %-12s %s\n' "snap" "revision" "bytes" "sha3-384"
} > "$SNAP_TABLE"
SNAP_COUNT=0
while IFS=$'\t' read -r name id revision size sha3 url || [[ -n ${name:-} ]]; do
  [[ -n ${name:-} ]] || continue
  [[ $name == \#* ]] && continue
  [[ -n ${id:-} && -n ${revision:-} && -n ${size:-} && -n ${sha3:-} && -n ${url:-} ]] \
    || die "snap 清单字段不完整: $name"
  target="$MERGED$SNAP_STAGE/${name}_${revision}.snap"
  tmp="$WORK_DIR/${name}_${revision}.snap.part"
  log "下载 snap: $name revision=$revision"
  curl -fsSL --retry 3 --max-time 300 -o "$tmp" "$url" \
    || die "snap 下载失败: $name ($url)"
  actual_size=$(stat -c %s "$tmp")
  if [[ $actual_size != "$size" ]]; then
    rm -f "$tmp"
    die "snap 大小不符: $name 期望 $size 实际 $actual_size"
  fi
  actual_sha3=$(openssl dgst -sha3-384 -r "$tmp" | awk '{ print $1 }')
  if [[ $actual_sha3 != "$sha3" ]]; then
    rm -f "$tmp"
    die "snap 摘要不符: $name 期望 $sha3 实际 $actual_sha3"
  fi
  mv "$tmp" "$target"
  printf '%-14s %-10s %-12s %s\n' "$name" "$revision" "$size" "$actual_sha3" >> "$SNAP_TABLE"
  SNAP_COUNT=$((SNAP_COUNT + 1))
done < <(grep -vE '^[[:space:]]*(#|$)' "$SNAPS_FILE")

(( SNAP_COUNT > 0 )) || die "未暂存任何 snap"

# AUD-1：把安装器启动脚本与 systemd 单元装进 live 层并启用。
# 这些只存在于 upperdir（live 层），不会进入目标系统。
log "安装安装器启动脚本与 systemd 单元"
install -d "$MERGED/usr/lib/xbits"
install -m 0755 "$CONFIG_DIR/installer-bootstrap.sh" "$MERGED/usr/lib/xbits/installer-bootstrap.sh"
install -d "$MERGED/etc/systemd/system"
install -m 0644 "$CONFIG_DIR/xbits-installer-bootstrap.service" \
  "$MERGED/etc/systemd/system/xbits-installer-bootstrap.service"
install -m 0644 "$CONFIG_DIR/xbits-subiquity.service" \
  "$MERGED/etc/systemd/system/xbits-subiquity.service"
# snapd 为 daemon app subiquity-service 生成的单元默认跑 tty1；用 drop-in 改为 ttyS0。
# snapd 单元在安装 snap 时生成，drop-in 预先放好即可生效。
install -d "$MERGED/etc/systemd/system/snap.subiquity.subiquity-service.service.d"
install -m 0644 "$CONFIG_DIR/snap.subiquity.subiquity-service.override.conf" \
  "$MERGED/etc/systemd/system/snap.subiquity.subiquity-service.service.d/override.conf"
# 在 live 层启用单元（multi-user.target.wants 是普通符号链接，可进 squashfs）。
install -d "$MERGED/etc/systemd/system/multi-user.target.wants"
ln -sfn /etc/systemd/system/xbits-installer-bootstrap.service \
  "$MERGED/etc/systemd/system/multi-user.target.wants/xbits-installer-bootstrap.service"
ln -sfn /etc/systemd/system/xbits-subiquity.service \
  "$MERGED/etc/systemd/system/multi-user.target.wants/xbits-subiquity.service"

# 让 getty@tty1 与 serial-getty@ttyS0 都不与安装器抢 tty。
# 安装器经 subiquity-service 自带的 agetty 独占 ttyS0（CI 与串口控制台都走 ttyS0）。
ln -sfn /dev/null "$MERGED/etc/systemd/system/getty@tty1.service"
ln -sfn /dev/null "$MERGED/etc/systemd/system/serial-getty@ttyS0.service"

cleanup
trap - EXIT

# overlay 的真实删除会在 upperdir 留下 whiteout（字符设备 0:0），squashfs 层无法表达。
# 出现即说明存在真实删除，必须失败而不是静默打包半成品。
WHITEOUTS=$(find "$UPPER" -type c -print -quit)
if [[ -n $WHITEOUTS ]]; then
  die "安装器层出现 overlay whiteout（字符设备 $WHITEOUTS），增量层无法安全表达删除"
fi

log "生成安装器层 squashfs"
# 与目标层一致排除运行时目录（AUD-9）：upperdir 里可能残留 chroot 期间的临时内容。
mksquashfs "$UPPER" "$LAYER_SQUASHFS" \
  -noappend \
  -comp zstd \
  -Xcompression-level 15 \
  -wildcards \
  -e 'tmp/*' 'proc/*' 'sys/*' 'dev/*' 'run/*' \
  -no-progress

LAYER_BYTES=$(stat -c %s "$LAYER_SQUASHFS")
{
  printf 'layer: live/installer\n'
  printf 'snapd_version: %s\n' "$SNAPD_VERSION"
  printf 'staging_path: %s\n' "$SNAP_STAGE"
  printf 'installer_packages: %s\n' "${INSTALLER_PKGS[*]}"
  printf 'installer_layer_bytes: %s\n' "$LAYER_BYTES"
  printf 'installer_layer_mib: %s\n' "$(( LAYER_BYTES / 1048576 ))"
  printf '\n%s\n' '--- staged snaps ---'
  cat "$SNAP_TABLE"
} > "$REPORT"

log "完成：$LAYER_SQUASHFS（$(( LAYER_BYTES / 1048576 )) MiB）"