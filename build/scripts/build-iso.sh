#!/usr/bin/env bash
# 构建 Xbits OS Base 基础 ISO（Ubuntu 26.04 resolute / amd64 / UEFI only / casper live）。
#
# 流程：debootstrap -> 安装保留清单 -> 移除禁止清单 -> 应用内核模块策略
#       -> 屏蔽服务 -> 生成 initramfs -> 校验内核能力 -> squashfs -> GRUB EFI
#       -> xorriso -> 校验 ISO。
#
# 仅允许在 CI（GitHub Actions）中由 root 执行；本地禁止运行构建命令。
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)
CONFIG_DIR="$PROJECT_DIR/config"
PROFILE_FILE="$CONFIG_DIR/iso-profile.conf"

log() {
  printf '[build-iso] %s\n' "$*" >&2
}

die() {
  printf '[build-iso] ERROR: %s\n' "$*" >&2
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

list_tokens() {
  awk '{ sub(/#.*/, ""); gsub(/\r/, ""); gsub(/^[ \t]+|[ \t]+$/, ""); if (length($0) > 0) print $1 }' "$1"
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1"
}

usage() {
  cat >&2 <<'EOF'
用法: build-iso.sh --work-dir DIR --out-dir DIR
  --work-dir  构建中间目录（rootfs、squashfs、grub 产物），CI 中应位于 runner.temp
  --out-dir   产物目录（ISO、SHA256、清单、报告）
EOF
}

WORK_DIR=""
OUT_DIR=""
while (( $# > 0 )); do
  case $1 in
    --work-dir)
      WORK_DIR=${2:-}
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
if [[ -z $WORK_DIR || -z $OUT_DIR ]]; then
  usage
  die "--work-dir 与 --out-dir 必填"
fi

if (( EUID != 0 )); then
  die "需要 root 权限执行（mount/chroot），请在 CI 中通过 sudo 运行"
fi

for cmd in debootstrap mksquashfs xorriso mkfs.vfat mcopy grub-mkstandalone \
  sha256sum lsinitramfs mountpoint stat find awk sed sort du dd; do
  require_cmd "$cmd"
done

UBUNTU_RELEASE=$(profile_get "$PROFILE_FILE" UBUNTU_RELEASE)
UBUNTU_CODENAME=$(profile_get "$PROFILE_FILE" UBUNTU_CODENAME)
UBUNTU_ARCH=$(profile_get "$PROFILE_FILE" UBUNTU_ARCH)
UBUNTU_MIRROR=$(profile_get "$PROFILE_FILE" UBUNTU_MIRROR)
UBUNTU_SECURITY_MIRROR=$(profile_get "$PROFILE_FILE" UBUNTU_SECURITY_MIRROR)
UBUNTU_COMPONENTS=$(profile_get "$PROFILE_FILE" UBUNTU_COMPONENTS)
DEBOOTSTRAP_VARIANT=$(profile_get "$PROFILE_FILE" DEBOOTSTRAP_VARIANT)
ISO_LABEL=$(profile_get "$PROFILE_FILE" ISO_LABEL)
ISO_PRODUCT=$(profile_get "$PROFILE_FILE" ISO_PRODUCT)
ISO_HOSTNAME=$(profile_get "$PROFILE_FILE" ISO_HOSTNAME)
ISO_FILE_BASENAME=$(profile_get "$PROFILE_FILE" ISO_FILE_BASENAME)
ISO_KERNEL_CMDLINE=$(profile_get "$PROFILE_FILE" ISO_KERNEL_CMDLINE)
ISO_LAYERFS_PATH=$(profile_get "$PROFILE_FILE" ISO_LAYERFS_PATH)
SQUASHFS_COMP=$(profile_get "$PROFILE_FILE" SQUASHFS_COMP)
SQUASHFS_LEVEL=$(profile_get "$PROFILE_FILE" SQUASHFS_LEVEL)

# 内置 root 口令来自 CI Secret；为空即失败，禁止任何默认口令兜底。
ROOT_PASSWORD_VALUE="${ROOT_PASSWORD:-}"
[[ -n $ROOT_PASSWORD_VALUE ]] || die "ROOT_PASSWORD 未设置（CI Secret 缺失），拒绝构建"
case $ROOT_PASSWORD_VALUE in
  *$'\n'*|*$'\r'*)
    die "ROOT_PASSWORD 含换行/回车，拒绝使用"
    ;;
esac

[[ -f /usr/share/debootstrap/scripts/$UBUNTU_CODENAME ]] || die \
  "本机 debootstrap 缺少 $UBUNTU_CODENAME 脚本；需先安装目标发行版提供的 debootstrap（见 CI 工作流）"
[[ -f /usr/share/keyrings/ubuntu-archive-keyring.gpg ]] || die \
  "缺少 ubuntu-archive-keyring.gpg；需安装目标发行版的 ubuntu-keyring"

ROOTFS="$WORK_DIR/rootfs"
ISOROOT="$WORK_DIR/iso-root"
ISO_PATH="$OUT_DIR/$ISO_FILE_BASENAME.iso"
COMPONENTS_CSV=${UBUNTU_COMPONENTS// /,}

BUILD_START=$(date -u +%s)
rm -rf "$ROOTFS" "$ISOROOT"
mkdir -p "$WORK_DIR" "$OUT_DIR" "$ROOTFS" "$ISOROOT"
rm -f "$ISO_PATH"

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

mount_bind() {
  local src=$1 dst=$2
  mkdir -p "$dst"
  mount --bind "$src" "$dst"
  add_mount "$dst"
}

log "debootstrap: Ubuntu $UBUNTU_RELEASE ($UBUNTU_CODENAME/$UBUNTU_ARCH, $DEBOOTSTRAP_VARIANT)"
debootstrap \
  --arch="$UBUNTU_ARCH" \
  --variant="$DEBOOTSTRAP_VARIANT" \
  --components="$COMPONENTS_CSV" \
  --keyring=/usr/share/keyrings/ubuntu-archive-keyring.gpg \
  "$UBUNTU_CODENAME" "$ROOTFS" "$UBUNTU_MIRROR"

mount_bind /dev "$ROOTFS/dev"
mkdir -p "$ROOTFS/dev/pts"
mount --bind /dev/pts "$ROOTFS/dev/pts"
add_mount "$ROOTFS/dev/pts"
mount -t proc proc "$ROOTFS/proc"
add_mount "$ROOTFS/proc"
mount -t sysfs sysfs "$ROOTFS/sys"
add_mount "$ROOTFS/sys"

rm -f "$ROOTFS/etc/resolv.conf"
cp -L /etc/resolv.conf "$ROOTFS/etc/resolv.conf"

cat > "$ROOTFS/etc/apt/sources.list" <<EOF
deb $UBUNTU_MIRROR $UBUNTU_CODENAME $UBUNTU_COMPONENTS
deb $UBUNTU_MIRROR $UBUNTU_CODENAME-updates $UBUNTU_COMPONENTS
deb $UBUNTU_SECURITY_MIRROR $UBUNTU_CODENAME-security $UBUNTU_COMPONENTS
EOF
rm -f "$ROOTFS"/etc/apt/sources.list.d/*.list "$ROOTFS"/etc/apt/sources.list.d/*.sources

# chroot 内不允许服务自启动（没有运行中的 systemd）。
cat > "$ROOTFS/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
# chroot 构建期间阻止 deb 维护脚本启动服务；构建结束前删除本文件。
exit 101
EOF
chmod 0755 "$ROOTFS/usr/sbin/policy-rc.d"

mapfile -t BASE_PKGS < <(list_tokens "$CONFIG_DIR/base-packages.txt")
(( ${#BASE_PKGS[@]} > 0 )) || die "base-packages.txt 为空"

INSTALL_SCRIPT="$WORK_DIR/chroot-install-packages.sh"
{
  printf '%s\n' '#!/bin/bash' 'set -Eeuo pipefail' 'export DEBIAN_FRONTEND=noninteractive'
  printf 'apt-get update\n'
  printf 'apt-get install -y --no-install-recommends'
  printf ' %q' "${BASE_PKGS[@]}"
  printf '\napt-get check\n'
} > "$INSTALL_SCRIPT"
install -m 0755 "$INSTALL_SCRIPT" "$ROOTFS/tmp/chroot-install-packages.sh"
log "安装保留清单: ${#BASE_PKGS[@]} 个包"
chroot "$ROOTFS" /bin/bash /tmp/chroot-install-packages.sh
rm -f "$ROOTFS/tmp/chroot-install-packages.sh"

mapfile -t REMOVE_PKGS < <(list_tokens "$CONFIG_DIR/package-remove.txt")
[[ ${#REMOVE_PKGS[@]} -gt 0 ]] || die "package-remove.txt 为空"

mapfile -t INSTALLED_PKGS < <(chroot "$ROOTFS" dpkg-query -W -f='${Package}\n')
if (( ${#INSTALLED_PKGS[@]} < 100 )); then
  die "dpkg 包清单异常（${#INSTALLED_PKGS[@]} 项），chroot 环境可能未正确安装"
fi
declare -A INSTALLED_MAP=()
for pkg in "${INSTALLED_PKGS[@]}"; do
  INSTALLED_MAP[$pkg]=1
done

PURGE_PKGS=()
for pkg in "${REMOVE_PKGS[@]}"; do
  if [[ -n ${INSTALLED_MAP[$pkg]:-} ]]; then
    PURGE_PKGS+=("$pkg")
  fi
done

if (( ${#PURGE_PKGS[@]} > 0 )); then
  PURGE_SCRIPT="$WORK_DIR/chroot-purge-packages.sh"
  {
    printf '%s\n' '#!/bin/bash' 'set -Eeuo pipefail' 'export DEBIAN_FRONTEND=noninteractive'
    printf 'apt-get purge -y'
    printf ' %q' "${PURGE_PKGS[@]}"
    printf '\napt-get check\n'
  } > "$PURGE_SCRIPT"
  install -m 0755 "$PURGE_SCRIPT" "$ROOTFS/tmp/chroot-purge-packages.sh"
  log "移除禁止清单中已安装的包: ${#PURGE_PKGS[@]} 个"
  chroot "$ROOTFS" /bin/bash /tmp/chroot-purge-packages.sh
  rm -f "$ROOTFS/tmp/chroot-purge-packages.sh"
else
  log "禁止清单中的包均未安装，无需移除"
fi

mapfile -t FINAL_PKGS < <(chroot "$ROOTFS" dpkg-query -W -f='${Package}\n')
if (( ${#FINAL_PKGS[@]} < 100 )); then
  die "移除后 dpkg 包清单异常（${#FINAL_PKGS[@]} 项）"
fi
declare -A FINAL_MAP=()
for pkg in "${FINAL_PKGS[@]}"; do
  FINAL_MAP[$pkg]=1
done
VIOLATIONS=()
REMOVE_REPORT="$OUT_DIR/package-remove-report.txt"
: > "$REMOVE_REPORT"
printf '%-40s %s\n' "package" "state" >> "$REMOVE_REPORT"
for pkg in "${REMOVE_PKGS[@]}"; do
  if [[ -n ${FINAL_MAP[$pkg]:-} ]]; then
    printf '%-40s %s\n' "$pkg" "PRESENT" >> "$REMOVE_REPORT"
    VIOLATIONS+=("$pkg")
  elif [[ -n ${INSTALLED_MAP[$pkg]:-} ]]; then
    printf '%-40s %s\n' "$pkg" "purged" >> "$REMOVE_REPORT"
  else
    printf '%-40s %s\n' "$pkg" "absent" >> "$REMOVE_REPORT"
  fi
done
if (( ${#VIOLATIONS[@]} > 0 )); then
  die "禁止存在的软件包仍在镜像中: ${VIOLATIONS[*]}"
fi
log "禁止清单校验通过: ${#REMOVE_PKGS[@]} 项均不存在"

# Docker 官方 apt 仓库：导入并校验 GPG 指纹，安装钉死版本（docker-ce/cli/containerd/compose）。
log "安装 Docker（官方 apt 仓库，GPG 验签，版本钉死）"
DOCKER_KEY_URL="https://download.docker.com/linux/ubuntu/gpg"
DOCKER_KEY_FP="9DC858229FC7DD38854AE2D88D81803C0EBFCD88"
DOCKER_TMP=$(mktemp -d)
GNUPG_HOME="$DOCKER_TMP/gnupg"
mkdir -m 0700 "$GNUPG_HOME"
curl -fsSL --retry 3 "$DOCKER_KEY_URL" -o "$DOCKER_TMP/docker.asc" \
  || die "下载 Docker GPG key 失败: $DOCKER_KEY_URL"
GNUPGHOME="$GNUPG_HOME" gpg --batch --import "$DOCKER_TMP/docker.asc" \
  || die "导入 Docker GPG key 失败"
ACTUAL_FP=$(GNUPGHOME="$GNUPG_HOME" gpg --with-colons --fingerprint \
  | awk -F: '/^fpr:/{ print $10; exit }')
[[ $ACTUAL_FP == "$DOCKER_KEY_FP" ]] \
  || die "Docker GPG key 指纹不符（期望 $DOCKER_KEY_FP，实际 ${ACTUAL_FP:-空}）"
GNUPGHOME="$GNUPG_HOME" gpg --batch --dearmor \
  --output "$ROOTFS/usr/share/keyrings/docker-archive-keyring.gpg" "$DOCKER_TMP/docker.asc" \
  || die "Docker GPG key 转换为 keyring 失败"
chmod 0644 "$ROOTFS/usr/share/keyrings/docker-archive-keyring.gpg"
chown root:root "$ROOTFS/usr/share/keyrings/docker-archive-keyring.gpg"
cat > "$ROOTFS/etc/apt/sources.list.d/docker.list" <<EOF
deb [arch=amd64 signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/ubuntu $UBUNTU_CODENAME stable
EOF
chmod 0644 "$ROOTFS/etc/apt/sources.list.d/docker.list"

DOCKER_PKGS=()
while IFS= read -r line; do
  line=${line%%#*}
  line=${line%"${line##*[![:space:]]}"}
  [[ -z $line || $line == [[:space:]]* ]] && continue
  [[ $line == *=* ]] || die "docker-packages 行格式非法（应为 pkg=version）: $line"
  DOCKER_PKGS+=("$line")
done < "$CONFIG_DIR/docker-packages.txt"
(( ${#DOCKER_PKGS[@]} > 0 )) || die "docker-packages.txt 为空"
chroot "$ROOTFS" apt-get update || die "添加 Docker 仓库后 apt-get update 失败"
chroot "$ROOTFS" apt-get install -y --no-install-recommends "${DOCKER_PKGS[@]}" \
  || die "安装钉死版本 Docker 包失败（仓库可能已移除该版本）"
chroot "$ROOTFS" apt-get check || die "Docker 安装后 apt-get check 失败"
chroot "$ROOTFS" systemctl enable docker.service \
  || die "启用 docker.service 失败"
# 静态网络下 systemd-networkd-wait-online 会被 network-online.target 拉起并误报失败；
# 本底座用静态 IP，不依赖 wait-online，Docker 就绪由导入脚本轮询 docker info。
# 直接 mask，避免把“static 网络”误判为 offline（SSH/IP/DNS 断言仍验证网络真实可用）。
if [[ -f "$ROOTFS/usr/lib/systemd/system/systemd-networkd-wait-online.service" \
  || -f "$ROOTFS/lib/systemd/system/systemd-networkd-wait-online.service" ]]; then
  chroot "$ROOTFS" systemctl mask systemd-networkd-wait-online.service \
    || die "mask systemd-networkd-wait-online.service 失败"
fi
chroot "$ROOTFS" dpkg-query -W -f='${Package} ${Version}\n' \
  docker-ce docker-ce-cli containerd.io docker-compose-plugin \
  > "$OUT_DIR/docker-packages-report.txt"
# Docker 所需内核模块与桥接 sysctl（业务需要优先；与裁剪清单无冲突）。
printf 'overlay\nbr_netfilter\n' > "$ROOTFS/etc/modules-load.d/xbits-docker.conf"
mkdir -p "$ROOTFS/etc/sysctl.d"
cat > "$ROOTFS/etc/sysctl.d/99-xbits-docker.conf" <<'EOF'
# Docker bridge 网络所需 sysctl（Xbits 构建期生成）
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward = 1
EOF
rm -rf "$DOCKER_TMP"
log "Docker 安装完成（$(awk '{ print $1 "=" $2 }' "$OUT_DIR/docker-packages-report.txt" | tr '\n' ' ')）"


# 预装 deb 依赖闭包：在目标 rootfs 状态上解析 Depends/Pre-Depends/Recommends，
# 从官方 26.04 归档下载缺失依赖，并用本地池做离线模拟安装确认。
# 依赖池只进入 ISO（/xbits/preinstall-deps），不写入目标 rootfs。
log "解析预装 deb 依赖闭包（官方归档下载 + 离线模拟安装）"
bash "$SCRIPT_DIR/resolve-preinstall-deps.sh" \
  --root "$ROOTFS" \
  --preinstall-dir "$PROJECT_DIR/preinstall" \
  --out-dir "$OUT_DIR" \
  --forbidden-list "$CONFIG_DIR/target-forbidden.txt"

# P1：镜像不得携带任何 SSH host key（否则所有安装实例共享同一私钥）。
# openssh-server 的包安装脚本会在构建期生成 host key；必须在打包前删除，
# 由安装器在目标系统内为每个实例重新生成（ssh-keygen -A）。
log "移除构建期生成的 SSH host key"
rm -f "$ROOTFS"/etc/ssh/ssh_host_*
if compgen -G "$ROOTFS/etc/ssh/ssh_host_*" >/dev/null; then
  die "目标 rootfs 仍存在 SSH host key，镜像会泄露共享私钥"
fi

KERNEL_CONFIG=$(find "$ROOTFS/boot" -maxdepth 1 -type f -name 'config-*' | sort -V | tail -n 1)
[[ -n $KERNEL_CONFIG ]] || die "rootfs 内缺少内核配置 /boot/config-*"
KERNEL_VERSION=${KERNEL_CONFIG##*/config-}
KERNEL_IMAGE="$ROOTFS/boot/vmlinuz-$KERNEL_VERSION"
INITRD_IMAGE="$ROOTFS/boot/initrd.img-$KERNEL_VERSION"
[[ -f $KERNEL_IMAGE ]] || die "缺少内核镜像: $KERNEL_IMAGE"
log "内核版本: $KERNEL_VERSION"

# 模块裁除必须早于 initramfs 生成，避免被裁掉的模块进入 initramfs。
log "应用内核模块策略"
bash "$SCRIPT_DIR/apply-kernel-module-policy.sh" \
  --root "$ROOTFS" --list "$CONFIG_DIR/kernel-modules.txt" \
  > "$OUT_DIR/kernel-modules-report.txt"

printf '%s\n' "$ISO_HOSTNAME" > "$ROOTFS/etc/hostname"
cat > "$ROOTFS/etc/hosts" <<EOF
127.0.0.1	localhost
127.0.1.1	$ISO_HOSTNAME
::1		localhost ip6-localhost ip6-loopback
EOF

cat > "$ROOTFS/etc/casper.conf" <<EOF
export USERNAME="ubuntu"
export USERFULLNAME="Live session user"
export HOST="$ISO_HOSTNAME"
export BUILD_SYSTEM="Ubuntu"
EOF

mkdir -p "$ROOTFS/etc/initramfs-tools"
cat > "$ROOTFS/etc/initramfs-tools/initramfs.conf" <<'EOF'
# 由 build-iso.sh 生成：live 启动需要覆盖常见存储/网络设备。
MODULES=most
BUSYBOX=auto
COMPRESS=zstd
EOF
cat > "$ROOTFS/etc/initramfs-tools/modules" <<'EOF'
loop
squashfs
overlay
isofs
EOF

bash "$SCRIPT_DIR/apply-service-policy.sh" --root "$ROOTFS" --list "$CONFIG_DIR/service-disable.txt" \
  > "$OUT_DIR/service-policy-report.txt"

rm -f "$ROOTFS/usr/sbin/policy-rc.d"
: > "$ROOTFS/etc/machine-id"

log "生成 initramfs"
chroot "$ROOTFS" /usr/sbin/update-initramfs -u -k all

[[ -f $INITRD_IMAGE ]] || die "缺少 initramfs: $INITRD_IMAGE"

lsinitramfs "$INITRD_IMAGE" > "$WORK_DIR/initramfs.list"
if ! grep -q 'scripts/casper' "$WORK_DIR/initramfs.list"; then
  die "initramfs 未包含 casper 脚本，live 启动会失败"
fi
# squashfs/overlay 是否可用由内核能力基线（boot 域，CONFIG_SQUASHFS=y）保证。

bash "$SCRIPT_DIR/verify-kernel-capabilities.sh" \
  --root "$ROOTFS" --tsv "$CONFIG_DIR/kernel-capabilities.tsv" \
  | tee "$OUT_DIR/kernel-capabilities-report.txt"

chroot "$ROOTFS" dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' \
  | sort > "$OUT_DIR/package-manifest.txt"
chroot "$ROOTFS" apt-mark showmanual | sort > "$OUT_DIR/package-manifest-manual.txt"

log "清理构建期临时状态"
chroot "$ROOTFS" apt-get clean
rm -rf "$ROOTFS/var/lib/apt/lists" "$ROOTFS/var/cache/apt/archives"
mkdir -p "$ROOTFS/var/lib/apt/lists/partial" "$ROOTFS/var/cache/apt/archives/partial"

cleanup

# live/安装器层：以已收敛的目标系统 rootfs 作为 overlay lowerdir，只把
# 自研安装器脚本与分区/LVM/GRUB 工具打进独立 squashfs。
log "构建 live/安装器层（自研安装器，仅存在于 live 层）"
ROOT_PASSWORD="$ROOT_PASSWORD_VALUE" bash "$SCRIPT_DIR/build-installer-layer.sh" \
  --root "$ROOTFS" \
  --work "$WORK_DIR/installer-layer" \
  --out-dir "$OUT_DIR" \
  --packages "$CONFIG_DIR/installer-packages.txt" \
  --layer-name "$ISO_LAYERFS_PATH" \
  --config-dir "$CONFIG_DIR"

INSTALLER_SQUASHFS="$OUT_DIR/$ISO_LAYERFS_PATH"
[[ -s $INSTALLER_SQUASHFS ]] || die "安装器层 squashfs 未生成: $INSTALLER_SQUASHFS"

# 构建期断言（FP-01 分层口径）：安装器层构建完成后，目标 rootfs 仍不得含 snapd
# 及其它禁用组件。清单与产物期共用同一份 target-forbidden.txt（AUD-5）。
bash "$SCRIPT_DIR/verify-target-clean.sh" --root "$ROOTFS" --list "$CONFIG_DIR/target-forbidden.txt"
log "分层断言通过：目标系统 rootfs 无 snapd/禁用组件"

# root 口令哈希只允许存在于 live/安装器层，不能进入目标系统（否则每个实例共用同一哈希文件）。
[[ ! -e "$ROOTFS/etc/xbits/root-password-hash" ]] \
  || die "目标 rootfs 混入 root 口令哈希（应只存在于安装器层）"

# 安装期 target-forbidden 复验所需的清单/脚本只允许在安装器层，不得暴露给目标系统运行态。
for verify_file in \
  "$ROOTFS/usr/lib/xbits/verify-target-clean.sh" \
  "$ROOTFS/usr/lib/xbits/target-forbidden.txt"; do
  [[ ! -e $verify_file ]] || die "目标 rootfs 混入安装期校验文件: $verify_file"
done

# 目标系统安装后需要 netplan 配置静态网络：安装器会写 /etc/netplan，
# 因此目标层必须存在 netplan.io（base-packages 已含），且 netplan 的默认渲染器
# systemd-networkd 必须随 systemd 存在，否则静态 IP 不会生效。
[[ -x "$ROOTFS/usr/sbin/netplan" || -x "$ROOTFS/sbin/netplan" ]] \
  || die "目标层缺少 netplan（base-packages 配置错误）"
[[ -x "$ROOTFS/usr/lib/systemd/systemd-networkd" || -x "$ROOTFS/lib/systemd/systemd-networkd" ]] \
  || die "目标层缺少 systemd-networkd（netplan 静态配置无法应用）"
[[ -f "$ROOTFS/usr/sbin/sshd" ]] || die "目标层缺少 openssh-server（base-packages 配置错误）"
[[ -x "$ROOTFS/usr/sbin/bpftool" || -x "$ROOTFS/usr/bin/bpftool" ]] \
  || die "目标层缺少 bpftool（base-packages 配置错误，eBPF/XDP 自测依赖）"

# eBPF/XDP 最小自测对象：构建期 clang 编译，装进目标 /usr/lib/xbits/selftest/。
SELFTEST_SRC="$PROJECT_DIR/selftest/xdp_min.c"
[[ -f $SELFTEST_SRC ]] || die "缺少 XDP 自测源码: $SELFTEST_SRC"
SELFTEST_OBJ="$OUT_DIR/xdp_min.o"
bash "$SCRIPT_DIR/build-ebpf-selftest.sh" --source "$SELFTEST_SRC" --output "$SELFTEST_OBJ"
install -d -m 0755 "$ROOTFS/usr/lib/xbits/selftest"
install -m 0644 "$SELFTEST_OBJ" "$ROOTFS/usr/lib/xbits/selftest/xdp_min.o"
log "eBPF 自测对象已安装: /usr/lib/xbits/selftest/xdp_min.o"

# 清理构建机 DNS，保证目标系统镜像不写入构建环境网络配置。
printf '%s\n' '# 网络配置由安装器写入（netplan 静态地址）；基线镜像不写入构建机的 DNS。' \
  > "$ROOTFS/etc/resolv.conf"

mkdir -p "$ISOROOT/casper" "$ISOROOT/boot" "$ISOROOT/.disk"
cp -a "$KERNEL_IMAGE" "$ISOROOT/casper/vmlinuz"
cp -a "$INITRD_IMAGE" "$ISOROOT/casper/initrd"
cp -a "$INSTALLER_SQUASHFS" "$ISOROOT/casper/$ISO_LAYERFS_PATH"
printf '%s (%s) %s\n' "$ISO_PRODUCT" "$(date -u +%Y-%m-%d)" "$UBUNTU_ARCH" > "$ISOROOT/.disk/info"

# 预装 deb 通道：把 build/preinstall/*.deb 复制进 ISO 并生成 SHA256SUMS。
# 空输入是正常情形（不创建目录）；deb 体积仅记录，不设硬上限。
PREINSTALL_SRC_DIR="$PROJECT_DIR/preinstall"
PREINSTALL_ISO_DIR="$ISOROOT/xbits/preinstall"
PREINSTALL_COUNT=0
PREINSTALL_BYTES=0
if compgen -G "$PREINSTALL_SRC_DIR/*.deb" >/dev/null; then
  mapfile -t PREINSTALL_DEBS < <(find "$PREINSTALL_SRC_DIR" -maxdepth 1 -type f -name '*.deb' | sort)
  mkdir -p "$PREINSTALL_ISO_DIR"
  : > "$PREINSTALL_ISO_DIR/SHA256SUMS"
  for deb in "${PREINSTALL_DEBS[@]}"; do
    dpkg-deb --info "$deb" >/dev/null 2>&1 || die "预装 deb 格式非法: $deb"
    deb_name=${deb##*/}
    cp -- "$deb" "$PREINSTALL_ISO_DIR/$deb_name"
    ( cd "$PREINSTALL_ISO_DIR" && sha256sum "$deb_name" >> SHA256SUMS )
    PREINSTALL_BYTES=$(( PREINSTALL_BYTES + $(stat -c %s "$deb") ))
    PREINSTALL_COUNT=$(( PREINSTALL_COUNT + 1 ))
  done
  sort -k2 -o "$PREINSTALL_ISO_DIR/SHA256SUMS" "$PREINSTALL_ISO_DIR/SHA256SUMS"
  log "预装 deb: $PREINSTALL_COUNT 个，共 $PREINSTALL_BYTES 字节（体积仅记录）"
else
  log "预装 deb: 未提供（空输入，跳过）"
fi

# 自动补齐的依赖 deb（官方归档）单独放入 /xbits/preinstall-deps。
PREINSTALL_DEPS_COUNT=0
PREINSTALL_DEPS_BYTES=0
PREINSTALL_DEPS_SRC="$OUT_DIR/preinstall-deps"
if [[ -d $PREINSTALL_DEPS_SRC ]] && compgen -G "$PREINSTALL_DEPS_SRC/*.deb" >/dev/null; then
  DEPS_ISO_DIR="$ISOROOT/xbits/preinstall-deps"
  mkdir -p "$DEPS_ISO_DIR"
  cp -- "$PREINSTALL_DEPS_SRC"/*.deb "$DEPS_ISO_DIR/"
  cp -- "$PREINSTALL_DEPS_SRC/SHA256SUMS" "$DEPS_ISO_DIR/SHA256SUMS"
  cp -- "$PREINSTALL_DEPS_SRC/MANIFEST.txt" "$DEPS_ISO_DIR/MANIFEST.txt"
  for deb in "$PREINSTALL_DEPS_SRC"/*.deb; do
    PREINSTALL_DEPS_BYTES=$(( PREINSTALL_DEPS_BYTES + $(stat -c %s "$deb") ))
    PREINSTALL_DEPS_COUNT=$(( PREINSTALL_DEPS_COUNT + 1 ))
  done
  log "依赖 deb: $PREINSTALL_DEPS_COUNT 个，共 $PREINSTALL_DEPS_BYTES 字节（官方归档补齐，体积仅记录）"
else
  log "依赖 deb: 无缺失依赖需要补齐"
fi
PREINSTALL_TOTAL_BYTES=$(( PREINSTALL_BYTES + PREINSTALL_DEPS_BYTES ))

# 预装文件目录：按根镜像映射复制到 ISO，生成 SHA256/链接/权限清单（路径安全由脚本校验）。
log "收集预装文件目录（按根镜像映射）"
PREINSTALL_FILES_SRC="$PROJECT_DIR/preinstall-files"
PREINSTALL_FILES_ISO_DIR="$ISOROOT/xbits/preinstall-files"
PREINSTALL_FILES_REPORT="$OUT_DIR/preinstall-files-report.txt"
bash "$SCRIPT_DIR/prepare-preinstall-files.sh" \
  --source "$PREINSTALL_FILES_SRC" \
  --iso-dir "$PREINSTALL_FILES_ISO_DIR" \
  --report "$PREINSTALL_FILES_REPORT" \
  --forbidden-list "$CONFIG_DIR/target-forbidden.txt"
PREINSTALL_FILES_COUNT=$(awk -F': ' '/^files:/{ print $2 }' "$PREINSTALL_FILES_REPORT")
PREINSTALL_FILES_SYMLINKS=$(awk -F': ' '/^symlinks:/{ print $2 }' "$PREINSTALL_FILES_REPORT")
PREINSTALL_FILES_BYTES=$(awk -F': ' '/^bytes:/{ print $2 }' "$PREINSTALL_FILES_REPORT")
log "预装文件: $PREINSTALL_FILES_COUNT 个，符号链接 $PREINSTALL_FILES_SYMLINKS 个，共 $PREINSTALL_FILES_BYTES 字节（体积仅记录）"

# 首启 Docker 镜像导入服务：脚本+unit 写入目标层并启用（安装器只复制 bundle，不执行）。
install -d -m 0755 "$ROOTFS/usr/lib/xbits"
install -m 0755 "$CONFIG_DIR/docker-import.sh" "$ROOTFS/usr/lib/xbits/docker-import.sh"
install -m 0644 "$CONFIG_DIR/xbits-docker-import.service" \
  "$ROOTFS/etc/systemd/system/xbits-docker-import.service"
install -d -m 0755 "$ROOTFS/etc/systemd/system/multi-user.target.wants"
ln -sfn /etc/systemd/system/xbits-docker-import.service \
  "$ROOTFS/etc/systemd/system/multi-user.target.wants/xbits-docker-import.service"

# arks 自启动服务：预装文件通道已把 arks 复制到目标 /opt/xbits/arks（0755 root:root），
# 本服务实现开机自启动（业务需要，业务优先）。服务只进目标层，安装器不执行。
install -d -m 0755 "$ROOTFS/etc/systemd/system"
install -m 0644 "$CONFIG_DIR/xbits-arks.service" \
  "$ROOTFS/etc/systemd/system/xbits-arks.service"
install -d -m 0755 "$ROOTFS/etc/systemd/system/multi-user.target.wants"
ln -sfn /etc/systemd/system/xbits-arks.service \
  "$ROOTFS/etc/systemd/system/multi-user.target.wants/xbits-arks.service"

# Docker 镜像 bundle：ISO /docker_images/（compose + *.tar），仅复制不执行。
DOCKER_IMAGES_SRC="$PROJECT_DIR/docker_images"
DOCKER_IMAGES_ISO="$ISOROOT/docker_images"
DOCKER_IMAGE_COUNT=0
DOCKER_IMAGE_BYTES=0
DOCKER_COMPOSE="$DOCKER_IMAGES_SRC/docker-compose.yaml"
mapfile -t DOCKER_TARS < <(find "$DOCKER_IMAGES_SRC" -maxdepth 1 -type f -name '*.tar' | sort)
while IFS= read -r -d '' entry; do
  rel=${entry#"$DOCKER_IMAGES_SRC"/}
  case $rel in
    README.md|.gitkeep|.gitignore) continue ;;
    docker-compose.yaml|*.tar) ;;
    *) die "docker_images 含不支持的文件/子目录: $rel（只允许 docker-compose.yaml 与顶层 *.tar）" ;;
  esac
  [[ -f $entry && ! -L $entry ]] || die "docker_images 含符号链接/特殊文件: $rel"
done < <(find "$DOCKER_IMAGES_SRC" -mindepth 1 -maxdepth 1 -print0)
if (( ${#DOCKER_TARS[@]} > 0 )); then
  [[ -f $DOCKER_COMPOSE ]] || die "docker_images 有镜像 tar 但缺少 docker-compose.yaml"
  mkdir -p "$DOCKER_IMAGES_ISO"
  cp -a -- "$DOCKER_COMPOSE" "$DOCKER_IMAGES_ISO/docker-compose.yaml"
  for tar in "${DOCKER_TARS[@]}"; do
    cp -a -- "$tar" "$DOCKER_IMAGES_ISO/${tar##*/}"
    DOCKER_IMAGE_BYTES=$(( DOCKER_IMAGE_BYTES + $(stat -c %s "$tar") ))
    DOCKER_IMAGE_COUNT=$(( DOCKER_IMAGE_COUNT + 1 ))
  done
  ( cd "$DOCKER_IMAGES_ISO" && sha256sum docker-compose.yaml *.tar > SHA256SUMS )
  log "Docker 镜像 bundle: $DOCKER_IMAGE_COUNT 个 tar + compose，共 $DOCKER_IMAGE_BYTES 字节（体积仅记录）"
elif [[ -f $DOCKER_COMPOSE ]]; then
  die "docker_images 有 docker-compose.yaml 但没有任何 *.tar 镜像包"
else
  log "Docker 镜像 bundle: 无（空输入，跳过）"
fi


log "生成 squashfs（$SQUASHFS_COMP 级别 $SQUASHFS_LEVEL）"
mksquashfs "$ROOTFS" "$ISOROOT/casper/filesystem.squashfs" \
  -noappend \
  -comp "$SQUASHFS_COMP" \
  -Xcompression-level "$SQUASHFS_LEVEL" \
  -wildcards \
  -e 'proc/*' 'sys/*' 'dev/*' 'tmp/*' 'run/*' \
  -no-progress

# filesystem.size 必须描述实际打出的 squashfs（AUD-6：先打包再 stat）。
TARGET_SQUASHFS_BYTES=$(stat -c %s "$ISOROOT/casper/filesystem.squashfs")
printf '%s\n' "$TARGET_SQUASHFS_BYTES" > "$ISOROOT/casper/filesystem.size"

GRUB_CFG="$WORK_DIR/grub.cfg"
cat > "$GRUB_CFG" <<EOF
set default=0
set timeout=3

insmod part_gpt
insmod part_msdos
insmod iso9660
insmod fat
insmod search_fs_file
insmod search_label
insmod linux
insmod normal

# 优先按 ISO 内容定位根设备；dd 写入 U 盘（isohybrid）时再按卷标定位。
search --no-floppy --set=root --file /.disk/info
search --no-floppy --set=root --label $ISO_LABEL

menuentry "$ISO_PRODUCT" {
    linux /casper/vmlinuz $ISO_KERNEL_CMDLINE ---
    initrd /casper/initrd
}
EOF

log "生成 UEFI 引导镜像"
grub-mkstandalone \
  --format=x86_64-efi \
  --output="$WORK_DIR/BOOTX64.EFI" \
  --modules="part_gpt part_msdos iso9660 fat search search_fs_file search_fs_uuid search_label normal linux echo test all_video gfxterm" \
  --locales="" \
  --themes="" \
  "boot/grub/grub.cfg=$GRUB_CFG"
EFI_BYTES=$(stat -c %s "$WORK_DIR/BOOTX64.EFI")
if (( EFI_BYTES < 102400 )); then
  die "GRUB EFI 镜像异常偏小: $EFI_BYTES 字节"
fi

dd if=/dev/zero of="$WORK_DIR/efi.img" bs=1M count=16 status=none
mkfs.vfat -F 16 -n XBITS_EFI "$WORK_DIR/efi.img"
mmd -i "$WORK_DIR/efi.img" ::/EFI ::/EFI/BOOT
mcopy -i "$WORK_DIR/efi.img" "$WORK_DIR/BOOTX64.EFI" ::/EFI/BOOT/BOOTX64.EFI
# UEFI 由 El Torito 引导项指向该 FAT ESP 镜像；ISO9660 根目录不再额外放一份
# BOOTX64.EFI（校验对象是 efi.img 的内容，见 verify-iso.sh）。
cp "$WORK_DIR/efi.img" "$ISOROOT/boot/efi.img"

log "生成 ISO"
xorriso -as mkisofs \
  -iso-level 3 \
  -r -J -joliet-long \
  -V "$ISO_LABEL" \
  -e boot/efi.img -no-emul-boot \
  -isohybrid-gpt-basdat \
  -o "$ISO_PATH" "$ISOROOT"

bash "$SCRIPT_DIR/verify-iso.sh" \
  --iso "$ISO_PATH" \
  --kernel-version "$KERNEL_VERSION" \
  --tsv "$CONFIG_DIR/kernel-capabilities.tsv" \
  | tee "$OUT_DIR/iso-verification.txt"

ISO_BYTES=$(stat -c %s "$ISO_PATH")
ISO_MIB=$(( ISO_BYTES / 1048576 ))
ISO_SHA256=$(sha256sum "$ISO_PATH" | awk '{ print $1 }')
INSTALLER_BYTES=$(stat -c %s "$INSTALLER_SQUASHFS")
printf '%s  %s\n' "$ISO_SHA256" "$ISO_PATH" > "$ISO_PATH.sha256"

{
  printf 'ISO: %s\n' "$ISO_PATH"
  printf 'bytes: %s\n' "$ISO_BYTES"
  printf 'MiB: %s\n' "$ISO_MIB"
  printf 'sha256: %s\n' "$ISO_SHA256"
  printf 'ubuntu_release: %s\n' "$UBUNTU_RELEASE"
  printf 'ubuntu_codename: %s\n' "$UBUNTU_CODENAME"
  printf 'kernel_version: %s\n' "$KERNEL_VERSION"
  printf 'installed_packages: %s\n' "$(wc -l < "$OUT_DIR/package-manifest.txt")"
  printf 'target_squashfs_bytes: %s\n' "$(stat -c %s "$ISOROOT/casper/filesystem.squashfs")"
  printf 'installer_layer_bytes: %s\n' "$INSTALLER_BYTES"
  printf 'preinstall_debs: %s\n' "$PREINSTALL_COUNT"
  printf 'preinstall_bytes: %s\n' "$PREINSTALL_BYTES"
  printf 'preinstall_deps: %s\n' "$PREINSTALL_DEPS_COUNT"
  printf 'preinstall_deps_bytes: %s\n' "$PREINSTALL_DEPS_BYTES"
  printf 'preinstall_total_bytes: %s\n' "$PREINSTALL_TOTAL_BYTES"
  printf 'preinstall_files: %s\n' "$PREINSTALL_FILES_COUNT"
  printf 'preinstall_file_symlinks: %s\n' "$PREINSTALL_FILES_SYMLINKS"
  printf 'preinstall_files_bytes: %s\n' "$PREINSTALL_FILES_BYTES"
  printf 'docker_images: %s\n' "$DOCKER_IMAGE_COUNT"
  printf 'docker_image_bytes: %s\n' "$DOCKER_IMAGE_BYTES"
} > "$OUT_DIR/iso-size.txt"

BUILD_END=$(date -u +%s)
BUILD_SECONDS=$(( BUILD_END - BUILD_START ))
{
  printf 'build_start_utc: %s\n' "$(date -u -d "@$BUILD_START" +%Y-%m-%dT%H:%M:%SZ)"
  printf 'build_end_utc: %s\n' "$(date -u -d "@$BUILD_END" +%Y-%m-%dT%H:%M:%SZ)"
  printf 'duration_seconds: %s\n' "$BUILD_SECONDS"
  printf 'kernel_version: %s\n' "$KERNEL_VERSION"
  printf 'iso_bytes: %s\n' "$ISO_BYTES"
  printf 'iso_sha256: %s\n' "$ISO_SHA256"
  printf 'base_packages_requested: %s\n' "${#BASE_PKGS[@]}"
  printf 'installed_packages_total: %s\n' "$(wc -l < "$OUT_DIR/package-manifest.txt")"
} > "$OUT_DIR/build-report.txt"

log "完成：$ISO_PATH（$ISO_MIB MiB，$BUILD_SECONDS 秒）"
