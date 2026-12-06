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
SQUASHFS_COMP=$(profile_get "$PROFILE_FILE" SQUASHFS_COMP)
ISO_LAYERFS_PATH=$(profile_get "$PROFILE_FILE" ISO_LAYERFS_PATH)

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

SIZE_BYTES=$(stat -c %s "$ISO_PATH")
SIZE_MIB=$(( SIZE_BYTES / 1048576 ))
printf 'ISO 文件: %s\n' "$ISO_PATH"
# 体积仅记录，不设通过/失败门槛（用户决策：取消 1.5GiB 硬上限）。
printf 'ISO 大小: %s 字节 (%s MiB)，无硬上限（仅记录）\n' "$SIZE_BYTES" "$SIZE_MIB"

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
xorriso -osirrox on -indev "$ISO_PATH" -extract /.disk/info "$TMP_DIR/disk-info"

for artifact in vmlinuz initrd filesystem.squashfs installer-layer.squashfs disk-info; do
  [[ -s "$TMP_DIR/$artifact" ]] || die "ISO 缺少或内容为空: $artifact"
done

# 预装 deb 池（下游 preinstall + 自动补齐 preinstall-deps）：逐项 SHA256/格式校验，
# 并断言 ISO 内 deb 集合与 SHA256SUMS 完全一致（不允许未列入清单的额外 deb）。
for pool in preinstall preinstall-deps; do
  POOL_TMP="$TMP_DIR/$pool"
  POOL_FOUND="no"
  if xorriso -osirrox on -indev "$ISO_PATH" -find "/xbits/$pool" -type f 2>/dev/null \
    | grep -q "/xbits/$pool/"; then
    POOL_FOUND="yes"
  fi
  if [[ $POOL_FOUND != "yes" ]]; then
    printf '预装池 %s: 无（空输入）\n' "$pool"
    continue
  fi
  xorriso -osirrox on -indev "$ISO_PATH" -extract "/xbits/$pool" "$POOL_TMP" \
    >/dev/null 2>&1 || die "无法从 ISO 提取预装池: $pool"
  [[ -f "$POOL_TMP/SHA256SUMS" ]] || die "预装池缺少 SHA256SUMS: $pool"
  if [[ $pool == "preinstall-deps" && ! -f "$POOL_TMP/MANIFEST.txt" ]]; then
    die "依赖池缺少 MANIFEST.txt（名称/版本/SHA256/来源）"
  fi
  POOL_COUNT=0
  while read -r want_sum want_name; do
    [[ -n $want_sum && -n $want_name ]] || continue
    deb_file="$POOL_TMP/$want_name"
    [[ -f $deb_file ]] || die "预装清单中的 deb 缺失: $pool/$want_name"
    actual_sum=$(sha256sum "$deb_file" | awk '{ print $1 }')
    [[ $actual_sum == "$want_sum" ]] || die "预装 deb 校验和不匹配: $pool/$want_name"
    dpkg-deb --info "$deb_file" >/dev/null 2>&1 || die "预装 deb 格式非法: $pool/$want_name"
    POOL_COUNT=$((POOL_COUNT + 1))
  done < "$POOL_TMP/SHA256SUMS"
  # AUD-P3-03：集合必须完全一致（无未列入清单的 deb）。
  POOL_MANIFEST_NAMES=$(awk 'NF >= 2 { print $2 }' "$POOL_TMP/SHA256SUMS" | sort)
  POOL_ACTUAL_NAMES=$(find "$POOL_TMP" -maxdepth 1 -type f -name '*.deb' -printf '%f\n' | sort)
  if [[ $POOL_MANIFEST_NAMES != "$POOL_ACTUAL_NAMES" ]]; then
    die "预装池 $pool 的 deb 集合与 SHA256SUMS 不一致（存在未列入清单的 deb）"
  fi
  printf '预装池 %s: %s 个（SHA256、格式、集合一致性校验通过）\n' "$pool" "$POOL_COUNT"
done

# 自动补齐依赖的审计清单（名称/版本/SHA256/来源），必须与 deb 数量一致。
if [[ -f "$TMP_DIR/preinstall-deps/MANIFEST.txt" ]]; then
  MANIFEST_LINES=$(grep -c . "$TMP_DIR/preinstall-deps/MANIFEST.txt") || MANIFEST_LINES=0
  DEPS_DEB_COUNT=$(find "$TMP_DIR/preinstall-deps" -maxdepth 1 -type f -name '*.deb' | wc -l)
  if (( MANIFEST_LINES != DEPS_DEB_COUNT )); then
    die "preinstall-deps/MANIFEST.txt 条目($MANIFEST_LINES)与依赖 deb 数($DEPS_DEB_COUNT)不一致"
  fi
  if awk 'NF != 4 { bad = 1 } END { exit bad ? 1 : 0 }' "$TMP_DIR/preinstall-deps/MANIFEST.txt"; then
    printf '依赖清单: %s 条（名称/版本/SHA256/来源齐全）\n' "$MANIFEST_LINES"
  else
    die "preinstall-deps/MANIFEST.txt 存在非 4 字段行"
  fi
fi

# 预装文件目录：用与安装器相同的校验器检查 SHA256/链接/权限清单与集合一致性。
PREINSTALL_FILES_TMP="$TMP_DIR/preinstall-files"
if xorriso -osirrox on -indev "$ISO_PATH" -find /xbits/preinstall-files -type f 2>/dev/null \
  | grep -q '/xbits/preinstall-files/'; then
  xorriso -osirrox on -indev "$ISO_PATH" -extract /xbits/preinstall-files \
    "$PREINSTALL_FILES_TMP" >/dev/null 2>&1 || die "无法从 ISO 提取预装文件目录"
  bash "$SCRIPT_DIR/verify-preinstall-files.sh" \
    --root "$PREINSTALL_FILES_TMP" \
    --forbidden-list "$CONFIG_DIR/target-forbidden.txt" \
    || die "预装文件目录校验失败"
  printf '预装文件目录: 校验通过（SHA256/链接/权限清单与集合一致）\n'
else
  printf '预装文件目录: 无（空输入）\n'
fi

# Docker 镜像 bundle：ISO /docker_images 必须含 compose 与至少一个 tar；目标层不携带 bundle。
DOCKER_TMP="$TMP_DIR/docker_images"
if xorriso -osirrox on -indev "$ISO_PATH" -extract /docker_images "$DOCKER_TMP" \
  >/dev/null 2>&1; then
  [[ -f "$DOCKER_TMP/docker-compose.yaml" ]] || die "ISO docker_images 缺少 docker-compose.yaml"
  [[ -f "$DOCKER_TMP/SHA256SUMS" ]] || die "ISO docker_images 缺少 SHA256SUMS"
  if ! sha_out=$(cd "$DOCKER_TMP" && sha256sum -c SHA256SUMS 2>&1); then
    printf '%s\n' "$sha_out" >&2
    die "ISO docker_images 镜像包 SHA256 校验失败"
  fi
  TAR_COUNT=$(find "$DOCKER_TMP" -maxdepth 1 -type f -name '*.tar' | wc -l)
  (( TAR_COUNT > 0 )) || die "ISO docker_images 没有任何 *.tar 镜像包"
  UNEXPECTED=$(find "$DOCKER_TMP" -maxdepth 1 -type f \
    ! -name 'docker-compose.yaml' ! -name 'SHA256SUMS' ! -name '*.tar' -printf '%f\n') \
    || UNEXPECTED=""
  [[ -z $UNEXPECTED ]] || die "ISO docker_images 含非预期文件: $UNEXPECTED"
  DOCKER_MANIFEST_NAMES=$(awk '{ print $2 }' "$DOCKER_TMP/SHA256SUMS" | sort)
  DOCKER_ACTUAL_NAMES=$(find "$DOCKER_TMP" -maxdepth 1 -type f \
    ! -name 'SHA256SUMS' -printf '%f\n' | sort)
  [[ $DOCKER_MANIFEST_NAMES == "$DOCKER_ACTUAL_NAMES" ]] \
    || die "ISO docker_images 文件集合与 SHA256SUMS 不一致"
  printf 'Docker 镜像 bundle: %s 个 tar + compose（SHA256 与集合一致）\n' "$TAR_COUNT"
else
  printf 'Docker 镜像 bundle: 无（空输入）\n'
fi
if grep -qF 'squashfs-root/docker_images' "$TMP_DIR/squashfs.list"; then
  die "目标系统层包含 docker_images（应只在 ISO，安装器复制到 /var/lib/xbits）"
fi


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

# P1：镜像内不得存在 SSH host key（私钥/公钥），否则所有实例共享同一私钥。
if grep -qE '(^|/)etc/ssh/ssh_host_' "$TMP_DIR/squashfs.list"; then
  die "目标系统层包含 SSH host key（镜像私钥泄露风险）: $(grep -E '(^|/)etc/ssh/ssh_host_' "$TMP_DIR/squashfs.list" | head -3)"
fi
printf 'SSH host key: 目标系统层未包含任何 host key\n'

# root 口令哈希只允许在安装器层；目标层不得携带。
if grep -qE '(^|/)etc/xbits/root-password-hash' "$TMP_DIR/squashfs.list"; then
  die "目标系统层包含 root 口令哈希（应只存在于安装器层）"
fi

# Docker 首启导入服务与 docker CLI 必须随目标层交付并启用。
for artifact in \
  'usr/lib/xbits/docker-import.sh' \
  'etc/systemd/system/xbits-docker-import.service' \
  'etc/systemd/system/multi-user.target.wants/xbits-docker-import.service' \
  'etc/systemd/system/multi-user.target.wants/docker.service'; do
  if ! grep -qF "squashfs-root/$artifact" "$TMP_DIR/squashfs.list"; then
    die "目标系统层缺少 Docker 首启导入/服务文件: /$artifact"
  fi
done

# arks 自启动服务必须随目标层交付并启用（二进制由预装文件通道安装到 /opt/xbits/arks）。
for artifact in \
  'etc/systemd/system/xbits-arks.service' \
  'etc/systemd/system/multi-user.target.wants/xbits-arks.service'; do
  if ! grep -qF "squashfs-root/$artifact" "$TMP_DIR/squashfs.list"; then
    die "目标系统层缺少 arks 自启动服务文件: /$artifact"
  fi
done
if ! grep -qE '(^|/)usr/bin/docker$' "$TMP_DIR/squashfs.list"; then
  die "目标系统层缺少 docker CLI（/usr/bin/docker）"
fi


# eBPF/XDP 自测对象必须随目标系统交付，且为 eBPF ELF；bpftool 必须存在。
if ! grep -qE '(^|/)usr/lib/xbits/selftest/xdp_min\.o$' "$TMP_DIR/squashfs.list"; then
  die "目标系统层缺少 eBPF 自测对象 /usr/lib/xbits/selftest/xdp_min.o"
fi
SELFTEST_MAGIC=$(unsquashfs -cat "$TMP_DIR/filesystem.squashfs" usr/lib/xbits/selftest/xdp_min.o \
  | head -c 4 | od -An -tx1 | tr -d ' \n') || die "无法读取 eBPF 自测对象"
if [[ $SELFTEST_MAGIC != "7f454c46" ]]; then
  die "eBPF 自测对象不是 ELF 文件（magic=$SELFTEST_MAGIC）"
fi
if ! grep -qE '(^|/)usr/(sbin|bin)/bpftool$' "$TMP_DIR/squashfs.list"; then
  die "目标系统层缺少 bpftool（eBPF/XDP 自测依赖）"
fi
printf 'eBPF 自测: xdp_min.o 为 ELF，bpftool 已随目标层交付\n'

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
# 路线 C：安装器启动链必须随层交付，否则 live 环境不会真正启动自研安装器。
for artifact in \
  '/usr/lib/xbits/installer.sh' \
  '/usr/lib/xbits/verify-target-clean.sh' \
  '/usr/lib/xbits/verify-preinstall-files.sh' \
  '/usr/lib/xbits/target-forbidden.txt' \
  '/etc/systemd/system/xbits-installer.service' \
  '/etc/systemd/system/multi-user.target.wants/xbits-installer.service'; do
  if ! grep -qF "$artifact" "$TMP_DIR/installer.list"; then
    die "安装器层缺少启动链/校验文件: $artifact"
  fi
done
# 安装期校验用的清单/脚本只能存在于安装器层，不得进入目标系统运行态。
for artifact in \
  '/usr/lib/xbits/verify-target-clean.sh' \
  '/usr/lib/xbits/verify-preinstall-files.sh' \
  '/usr/lib/xbits/target-forbidden.txt'; do
  if grep -qF "squashfs-root$artifact" "$TMP_DIR/squashfs.list"; then
    die "目标系统层包含安装期校验文件（不应暴露给运行态）: $artifact"
  fi
done
# 安装器层不得出现 overlay whiteout（字符设备），否则层内容不可信。
if grep -qE '^c' "$TMP_DIR/installer.list"; then
  die "安装器层存在字符设备（可能是 overlay whiteout），增量层不可信"
fi
# AUD-7：安装器层同样不得包含 snap 生态/cloud-init 路径（防止 live 豁免外溢）。
if grep -qE '/(snap|var/lib/snapd|etc/snap|usr/lib/snapd)(/|$)|/usr/bin/snap(c|ctl)?$|/(etc/cloud|var/lib/cloud)(/|$)|/usr/bin/cloud-init$|/usr/lib/python3/dist-packages/cloudinit(/|$)' \
  "$TMP_DIR/installer.list"; then
  die "安装器层包含 snap 生态/cloud-init 组件（应为纯自研安装器层）"
fi
# 安装器层必须携带 root 口令哈希（0400 root），且内容只能是 SHA-512 crypt。
if ! grep -qE '^-r-------- .*/etc/xbits/root-password-hash$' "$TMP_DIR/installer.list"; then
  die "安装器层缺少 /etc/xbits/root-password-hash（0400 root）"
fi
ROOT_HASH_CONTENT=$(unsquashfs -cat "$TMP_DIR/installer-layer.squashfs" etc/xbits/root-password-hash) \
  || die "无法读取安装器层 root 口令哈希"
if [[ ! $ROOT_HASH_CONTENT =~ ^\$6\$[^[:space:]]+$ ]]; then
  die "安装器层 root 口令哈希不是预期的 SHA-512 crypt 格式（必须是哈希，不得为明文）"
fi
printf '安装器层: 自研安装器脚本与 systemd 单元齐全，无 snap/cloud-init 组件\n'
printf 'root 口令: 安装器层仅含 SHA-512 crypt 哈希（0400 root），目标层无哈希\n'

log "对 ISO 内内核配置复验能力基线"
# 本阶段只复验符号：模块文件存在性已在 rootfs 阶段（verify-kernel-capabilities.sh --root）
# 校验，最终产物阶段 m 项的模块检查显示为 skipped。
unsquashfs -cat "$TMP_DIR/filesystem.squashfs" "boot/config-$KERNEL_VERSION" > "$TMP_DIR/kernel-config" \
  || die "squashfs 中无法读取内核配置"
bash "$SCRIPT_DIR/verify-kernel-capabilities.sh" --config "$TMP_DIR/kernel-config" --tsv "$TSV_FILE"

printf '\nISO 校验通过：大小 %s MiB（仅记录，无硬上限），SHA256 %s\n' \
  "$SIZE_MIB" "$SHA256"
