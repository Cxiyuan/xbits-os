#!/usr/bin/env bash
# 校验最终 ISO：体积门禁、El Torito 引导记录与 boot/efi.img 内引导程序、
# squashfs/initramfs 完整性、内核能力基线符号一致性。
# 用法：verify-iso.sh --iso <文件> --kernel-version <ver> --tsv <内核能力清单>
# 失败即非零退出。本地禁止运行。
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)
CONFIG_DIR="$PROJECT_DIR/config"
PROFILE_FILE="$CONFIG_DIR/iso-profile.conf"

ISO_PATH=""
KERNEL_VERSION=""
TSV_FILE=""

log() {
  printf '[verify-iso] %s\n' "$*"
}

die() {
  printf '[verify-iso] ERROR: %s\n' "$*" >&2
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

usage() {
  printf '用法: %s --iso FILE --kernel-version VER --tsv FILE\n' "$0" >&2
}

while (( $# > 0 )); do
  case $1 in
    --iso)
      ISO_PATH=${2:-}
      shift 2
      ;;
    --kernel-version)
      KERNEL_VERSION=${2:-}
      shift 2
      ;;
    --tsv)
      TSV_FILE=${2:-}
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

[[ -n $ISO_PATH && -n $KERNEL_VERSION && -n $TSV_FILE ]] || {
  usage
  die "--iso / --kernel-version / --tsv 均为必填"
}
[[ -f $ISO_PATH ]] || die "ISO 不存在: $ISO_PATH"
[[ -f $TSV_FILE ]] || die "内核能力清单不存在: $TSV_FILE"

UBUNTU_RELEASE=$(profile_get "$PROFILE_FILE" UBUNTU_RELEASE)
ISO_MAX_BYTES=$(profile_get "$PROFILE_FILE" ISO_MAX_BYTES)
SQUASHFS_COMP=$(profile_get "$PROFILE_FILE" SQUASHFS_COMP)
ISO_LAYERFS_PATH=$(profile_get "$PROFILE_FILE" ISO_LAYERFS_PATH)

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

SIZE_BYTES=$(stat -c %s "$ISO_PATH")
SIZE_MIB=$(( SIZE_BYTES / 1048576 ))
printf 'ISO 文件: %s\n' "$ISO_PATH"
printf 'ISO 大小: %s 字节 (%s MiB)，上限 %s 字节\n' "$SIZE_BYTES" "$SIZE_MIB" "$ISO_MAX_BYTES"
if (( SIZE_BYTES > ISO_MAX_BYTES )); then
  die "ISO 体积超限：$SIZE_BYTES 字节 > $ISO_MAX_BYTES 字节（FP-03 硬指标）"
fi

SHA256=$(sha256sum "$ISO_PATH" | awk '{ print $1 }')
printf 'SHA256: %s\n' "$SHA256"

log "检查 UEFI 引导记录"
if ! TORITO=$(xorriso -indev "$ISO_PATH" -report_el_torito plain 2>&1); then
  die "xorriso 无法读取 ISO"
fi
if [[ $TORITO != *"El Torito catalog"* ]]; then
  die "ISO 缺少 El Torito 引导记录，UEFI 不可引导"
fi
if [[ $TORITO != *"efi.img"* ]]; then
  die "El Torito 未包含 boot/efi.img，UEFI 引导镜像缺失"
fi
if [[ $TORITO != *"UEFI"* ]]; then
  die "El Torito 引导项未标记为 UEFI 平台"
fi
printf '引导记录: El Torito + boot/efi.img（UEFI）\n'
printf '%s\n' "$TORITO"

# 真正校验 El Torito 指向的引导镜像内容，而不是 ISO 根目录下的副本。
log "校验 boot/efi.img 内的 EFI 引导程序"
xorriso -osirrox on -indev "$ISO_PATH" -extract /boot/efi.img "$TMP_DIR/efi.img" \
  || die "无法从 ISO 提取 /boot/efi.img"
[[ -s "$TMP_DIR/efi.img" ]] || die "boot/efi.img 为空"
EFI_IMG_TYPE=$(file -b "$TMP_DIR/efi.img")
if [[ $EFI_IMG_TYPE != *FAT* ]]; then
  die "boot/efi.img 不是 FAT 文件系统: $EFI_IMG_TYPE"
fi
if ! mdir -i "$TMP_DIR/efi.img" ::/EFI/BOOT > "$TMP_DIR/efi-dir.txt" 2>&1; then
  die "boot/efi.img 内无法列出 EFI/BOOT 目录: $(cat "$TMP_DIR/efi-dir.txt")"
fi
if ! grep -qi 'BOOTX64' "$TMP_DIR/efi-dir.txt"; then
  die "boot/efi.img 的 EFI/BOOT 下缺少 BOOTX64.EFI"
fi
mcopy -i "$TMP_DIR/efi.img" ::/EFI/BOOT/BOOTX64.EFI "$TMP_DIR/BOOTX64.EFI" \
  || die "无法从 boot/efi.img 提取 BOOTX64.EFI"
EFI_BYTES=$(stat -c %s "$TMP_DIR/BOOTX64.EFI")
if (( EFI_BYTES < 102400 )); then
  die "boot/efi.img 内 BOOTX64.EFI 异常偏小: $EFI_BYTES 字节"
fi
BOOTX64_TYPE=$(file -b "$TMP_DIR/BOOTX64.EFI")
if [[ $BOOTX64_TYPE != *PE32+* ]]; then
  die "boot/efi.img 内 BOOTX64.EFI 不是 PE32+ EFI 可执行文件: $BOOTX64_TYPE"
fi
printf '引导镜像 boot/efi.img: FAT 文件系统，含 EFI/BOOT/BOOTX64.EFI（%s 字节）\n' "$EFI_BYTES"

log "提取 ISO 内关键产物"
xorriso -osirrox on -indev "$ISO_PATH" -extract /casper/vmlinuz "$TMP_DIR/vmlinuz"
xorriso -osirrox on -indev "$ISO_PATH" -extract /casper/initrd "$TMP_DIR/initrd"
xorriso -osirrox on -indev "$ISO_PATH" -extract /casper/filesystem.squashfs "$TMP_DIR/filesystem.squashfs"
xorriso -osirrox on -indev "$ISO_PATH" -extract "/casper/$ISO_LAYERFS_PATH" \
  "$TMP_DIR/installer-layer.squashfs" \
  || die "ISO 缺少 /casper/$ISO_LAYERFS_PATH（live/安装器层）"
xorriso -osirrox on -indev "$ISO_PATH" -extract /autoinstall.yaml "$TMP_DIR/autoinstall.yaml"
xorriso -osirrox on -indev "$ISO_PATH" -extract /casper/install-sources.yaml "$TMP_DIR/install-sources.yaml"
xorriso -osirrox on -indev "$ISO_PATH" -extract /.disk/info "$TMP_DIR/disk-info"

for artifact in vmlinuz initrd filesystem.squashfs installer-layer.squashfs \
  autoinstall.yaml install-sources.yaml disk-info; do
  [[ -s "$TMP_DIR/$artifact" ]] || die "ISO 缺少或内容为空: $artifact"
done

KERNEL_BYTES=$(stat -c %s "$TMP_DIR/vmlinuz")
if (( KERNEL_BYTES < 1048576 )); then
  die "内核镜像异常偏小: $KERNEL_BYTES 字节"
fi
printf '内核镜像: %s 字节\n' "$KERNEL_BYTES"

if ! grep -q "$UBUNTU_RELEASE" "$TMP_DIR/disk-info"; then
  die "ISO 标识文件 /.disk/info 未包含版本 $UBUNTU_RELEASE: $(cat "$TMP_DIR/disk-info")"
fi

log "校验 squashfs"
SQUASHFS_INFO=$(unsquashfs -s "$TMP_DIR/filesystem.squashfs") || die "squashfs 超级块不可读"
if [[ $SQUASHFS_INFO != *"Compression $SQUASHFS_COMP"* ]]; then
  die "squashfs 压缩算法不是 $SQUASHFS_COMP"
fi
unsquashfs -ll "$TMP_DIR/filesystem.squashfs" > "$TMP_DIR/squashfs.list" \
  || die "squashfs 元数据校验失败"

if ! grep -q "boot/config-$KERNEL_VERSION" "$TMP_DIR/squashfs.list"; then
  die "squashfs 缺少内核配置 boot/config-$KERNEL_VERSION"
fi

unsquashfs -cat "$TMP_DIR/filesystem.squashfs" etc/os-release > "$TMP_DIR/os-release" \
  || die "squashfs 中无法读取 etc/os-release"
if ! grep -q "VERSION_ID=\"$UBUNTU_RELEASE\"" "$TMP_DIR/os-release"; then
  die "镜像 os-release 版本与 $UBUNTU_RELEASE 不一致"
fi
printf 'squashfs: 元数据完整，版本 %s\n' "$UBUNTU_RELEASE"

log "校验 initramfs 的 live 启动组件"
lsinitramfs "$TMP_DIR/initrd" > "$TMP_DIR/initramfs.list" || die "initramfs 不可读"
if ! grep -q 'scripts/casper' "$TMP_DIR/initramfs.list"; then
  die "initramfs 未包含 casper 脚本，live 启动会失败"
fi
printf 'initramfs: casper 脚本存在\n'

log "校验分层：目标系统层不得含禁用组件，live/安装器层必须含安装器组件"
# FP-01 只约束安装后目标系统（spec 0.3）。目标层与构建期共用同一份
# target-forbidden.txt（AUD-5），避免两处各写一套路径/包名而漂移漏检。
bash "$SCRIPT_DIR/verify-target-clean.sh" \
  --squashfs "$TMP_DIR/filesystem.squashfs" --list "$CONFIG_DIR/target-forbidden.txt"
printf '目标系统层: 无 snapd/禁用组件（共用 target-forbidden.txt）\n'

unsquashfs -ll "$TMP_DIR/installer-layer.squashfs" > "$TMP_DIR/installer.list" \
  || die "安装器层 squashfs 元数据不可读"
unsquashfs -cat "$TMP_DIR/installer-layer.squashfs" var/lib/dpkg/status \
  > "$TMP_DIR/installer-dpkg-status" || die "安装器层缺少 var/lib/dpkg/status"
if ! grep -qx 'Package: snapd' "$TMP_DIR/installer-dpkg-status"; then
  die "安装器层缺少 snapd，Subiquity 无法运行"
fi
SNAP_COUNT=$(awk '/\/var\/lib\/xbits-installer\/snaps\/[a-z0-9-]+_[0-9]+\.snap$/ { n++ } END { print n + 0 }' \
  "$TMP_DIR/installer.list")
if (( SNAP_COUNT < 3 )); then
  die "安装器层暂存 snap 数量不足（$SNAP_COUNT），至少需要 core24/snapd/subiquity"
fi
if ! grep -qE '/usr/lib/snapd/snapd$' "$TMP_DIR/installer.list"; then
  die "安装器层缺少 snapd 守护进程 /usr/lib/snapd/snapd"
fi
# AUD-1：安装器启动链必须随层交付，否则 live 环境不会真正启动 Subiquity。
for unit in \
  '/usr/lib/xbits/installer-bootstrap.sh' \
  '/etc/systemd/system/xbits-installer-bootstrap.service' \
  '/etc/systemd/system/xbits-subiquity.service' \
  '/etc/systemd/system/multi-user.target.wants/xbits-installer-bootstrap.service' \
  '/etc/systemd/system/multi-user.target.wants/xbits-subiquity.service'; do
  if ! grep -qF "$unit" "$TMP_DIR/installer.list"; then
    die "安装器层缺少启动链文件: $unit"
  fi
done
printf '安装器层: snapd 存在，暂存 snap %s 个，启动单元齐全\n' "$SNAP_COUNT"

if ! grep -q 'filesystem.squashfs' "$TMP_DIR/install-sources.yaml"; then
  die "install-sources.yaml 未指向 filesystem.squashfs（目标系统层）"
fi
if grep -q "$ISO_LAYERFS_PATH" "$TMP_DIR/install-sources.yaml"; then
  die "install-sources.yaml 指向了安装器层，会把 snapd 装进目标系统"
fi
printf '安装源: install-sources.yaml 指向目标系统层（不含安装器层）\n'

log "对 ISO 内内核配置复验能力基线"
# 本阶段只复验符号：模块文件存在性已在 rootfs 阶段（verify-kernel-capabilities.sh --root）
# 校验，最终产物阶段 m 项的模块检查显示为 skipped。
unsquashfs -cat "$TMP_DIR/filesystem.squashfs" "boot/config-$KERNEL_VERSION" > "$TMP_DIR/kernel-config" \
  || die "squashfs 中无法读取内核配置"
bash "$SCRIPT_DIR/verify-kernel-capabilities.sh" --config "$TMP_DIR/kernel-config" --tsv "$TSV_FILE"

printf '\nISO 校验通过：大小 %s MiB（上限 %s MiB），SHA256 %s\n' \
  "$SIZE_MIB" "$(( ISO_MAX_BYTES / 1048576 ))" "$SHA256"
