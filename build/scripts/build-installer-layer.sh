#!/usr/bin/env bash
# 构建 live/安装器层（FP-08 / TASK-09 路线 C：自研最小安装器）。
#
# 分层口径（PM 裁定，spec 0.3）：
#   - lowerdir = 目标系统 rootfs（只读，构建前后内容不变）
#   - upperdir = live/安装器层（安装器脚本、分区/LVM/GRUB 工具只存在于此层）
#   - 因此目标系统 squashfs（由 lowerdir 打出）不含 snapd 等禁用组件。
#
# 用法：build-installer-layer.sh --root DIR --work DIR --out-dir DIR \
#         --packages FILE --layer-name NAME [--config-dir DIR]
# 产物：<out-dir>/<layer-name>、<out-dir>/installer-layer-report.txt
# 仅允许在 CI 中由 root 执行；本地禁止运行。
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

ROOT_DIR=""
WORK_DIR=""
OUT_DIR=""
PACKAGES_FILE=""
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
用法: build-installer-layer.sh --root DIR --work DIR --out-dir DIR --packages FILE --layer-name NAME [--config-dir DIR]
  --root        目标系统 rootfs（作为 overlay lowerdir，只读）
  --work        安装器层构建中间目录（upper/work/merged）
  --out-dir     产物目录（installer squashfs 与报告）
  --packages    安装器专用 deb 包清单
  --layer-name  安装器层文件名（来自 iso-profile.conf 的 ISO_LAYERFS_PATH）
  --config-dir  安装器脚本与单元所在目录（默认 ../config）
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

[[ -n $ROOT_DIR && -n $WORK_DIR && -n $OUT_DIR && -n $PACKAGES_FILE && -n $LAYER_NAME ]] || {
  usage
  die "--root / --work / --out-dir / --packages / --layer-name 均为必填"
}
[[ -d $ROOT_DIR ]] || die "目标 rootfs 不存在: $ROOT_DIR"
[[ -f $PACKAGES_FILE ]] || die "安装器包清单不存在: $PACKAGES_FILE"
# 层名必须形如 filesystem.<suffix>.squashfs：casper 按点号回溯父层 filesystem.squashfs。
if [[ ! $LAYER_NAME =~ ^filesystem\.[a-z0-9]+\.squashfs$ ]]; then
  die "非法层名 '$LAYER_NAME'（应形如 filesystem.installer.squashfs）"
fi
if [[ -z $CONFIG_DIR ]]; then
  CONFIG_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../config" && pwd)
fi
for f in installer.sh xbits-installer.service; do
  [[ -f "$CONFIG_DIR/$f" ]] || die "缺少安装器文件: $CONFIG_DIR/$f"
done
if (( EUID != 0 )); then
  die "需要 root 权限执行（mount/chroot），请在 CI 中通过 sudo 运行"
fi

for cmd in mount umount chroot mksquashfs stat awk sed sort find openssl; do
  command -v "$cmd" >/dev/null 2>&1 || die "缺少命令: $cmd"
done

UPPER="$WORK_DIR/upper"
OVERLAY_WORK="$WORK_DIR/work"
MERGED="$WORK_DIR/merged"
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

# chroot 内禁止服务自启动（包 postinst 会尝试启动服务）。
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

# 断言安装器所需命令真的存在（缺一个都会让安装中途失败）；失败即构建失败。
for cmd in unsquashfs parted pvcreate vgcreate lvcreate mkfs.vfat mkfs.ext4 \
  grub-install grub-mkconfig efibootmgr blkid wipefs lsblk modprobe; do
  if ! chroot "$MERGED" /bin/sh -c "command -v $cmd >/dev/null 2>&1"; then
    die "安装器层缺少必需命令: $cmd"
  fi
done

# 内置 root 口令：只把 SHA-512 crypt 哈希放进安装器层（0400 root），
# 明文来自 CI Secret，绝不写入 ISO/日志/目标层。
ROOT_PASSWORD_VALUE="${ROOT_PASSWORD:-}"
[[ -n $ROOT_PASSWORD_VALUE ]] || die "ROOT_PASSWORD 未设置（CI Secret 缺失），拒绝构建"
case $ROOT_PASSWORD_VALUE in
  *$'\n'*|*$'\r'*)
    die "ROOT_PASSWORD 含换行/回车，拒绝使用"
    ;;
esac
ROOT_PASSWORD_HASH=$(printf '%s' "$ROOT_PASSWORD_VALUE" | openssl passwd -6 -stdin) \
  || die "生成 root 密码哈希失败"
[[ $ROOT_PASSWORD_HASH == \$6\$* ]] \
  || die "root 密码哈希格式非法（应为 SHA-512 crypt \$6\$...）"
install -d -m 0755 "$MERGED/etc/xbits"
( umask 077; printf '%s\n' "$ROOT_PASSWORD_HASH" > "$MERGED/etc/xbits/root-password-hash" )
chmod 0400 "$MERGED/etc/xbits/root-password-hash"
chown 0:0 "$MERGED/etc/xbits/root-password-hash"
log "已写入 root 口令哈希到安装器层（/etc/xbits/root-password-hash，0400 root）"

# 把自研安装器脚本与 systemd 单元装进 live 层（只存在于 upperdir）。
log "安装自研安装器脚本与 systemd 单元"
install -d "$MERGED/usr/lib/xbits"
install -m 0755 "$CONFIG_DIR/installer.sh" "$MERGED/usr/lib/xbits/installer.sh"
# 安装期 target-forbidden 复验所需脚本与清单：只进入 live/安装器层，
# 不进入目标系统运行态（目标层由 build-iso 断言不含它们）。
install -m 0400 "$CONFIG_DIR/target-forbidden.txt" \
  "$MERGED/usr/lib/xbits/target-forbidden.txt"
install -m 0755 "$SCRIPT_DIR/verify-target-clean.sh" \
  "$MERGED/usr/lib/xbits/verify-target-clean.sh"
install -m 0755 "$SCRIPT_DIR/verify-preinstall-files.sh" \
  "$MERGED/usr/lib/xbits/verify-preinstall-files.sh"
install -d "$MERGED/etc/systemd/system"
install -m 0644 "$CONFIG_DIR/xbits-installer.service" \
  "$MERGED/etc/systemd/system/xbits-installer.service"
install -d "$MERGED/etc/systemd/system/multi-user.target.wants"
ln -sfn /etc/systemd/system/xbits-installer.service \
  "$MERGED/etc/systemd/system/multi-user.target.wants/xbits-installer.service"

# 安装器独占 ttyS0；屏蔽串口 getty 避免抢控制台。
# tty1 上的 getty 保留（安装器也可在 tty1 手动运行，见 README）。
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
  printf 'installer_mode: self-developed (route C)\n'
  printf 'installer_packages: %s\n' "${INSTALLER_PKGS[*]}"
  printf 'installer_layer_bytes: %s\n' "$LAYER_BYTES"
  printf 'installer_layer_mib: %s\n' "$(( LAYER_BYTES / 1048576 ))"
  printf 'installer_entry: /usr/lib/xbits/installer.sh (ttyS0 via xbits-installer.service)\n'
  printf 'root_password: sha512-crypt hash only (/etc/xbits/root-password-hash, 0400 root)\n'
} > "$REPORT"

log "完成：$LAYER_SQUASHFS（$(( LAYER_BYTES / 1048576 )) MiB）"