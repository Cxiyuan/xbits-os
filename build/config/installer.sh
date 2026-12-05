#!/bin/bash
# Xbits OS Base 最小安装器（FP-08 / TASK-09，自研路线 C）。
#
# 设计：
#   - 行式问答，ttyS0 与 tty1 均可用（由 systemd 单元决定 StandardInput/Output）。
#   - 若有卷标为 XBITSINSTALL 的配置盘且内含 install.conf，则无人值守读取（CI 用）。
#   - 分区：GPT + ESP 512MiB(FAT32) + LVM(type 8e00) + ext4 根。
#   - 目标系统来自安装介质上的 casper/filesystem.squashfs（离线，无外网依赖）。
#   - 安装后系统必须能启动：目标含 lvm2，并在 chroot 内重建 initramfs（含 dm-mod）。
#   - Secure Boot 已取消：不需要 shim，直接安装 grub-efi。
#
# 铁律：任何一步失败都必须显式打印原因并停住，不得静默继续或降级。
set -Eeuo pipefail

# ---------------------------------------------------------------- 基础定义
CONF_LABEL="XBITSINSTALL"
CONF_MOUNT=/run/xbits-install-config
SOURCE_SQUASHFS=/cdrom/casper/filesystem.squashfs
TARGET=/target
ESP_SIZE_MIB=512
VG_NAME="vg_xbits"
LV_NAME="lv_root"
# 内置 root 口令哈希由构建期写入安装器层（0400 root），本文件只读取哈希，不存明文。
ROOT_HASH_FILE=/etc/xbits/root-password-hash
# 安装期禁用组件复验：脚本与清单随安装器层交付，只用于写盘后校验，不进入目标系统运行态。
TARGET_VERIFY_SCRIPT=/usr/lib/xbits/verify-target-clean.sh
TARGET_VERIFY_LIST=/usr/lib/xbits/target-forbidden.txt
PREINSTALL_FILES_VERIFY=/usr/lib/xbits/verify-preinstall-files.sh

LOG_FILE=/var/log/xbits-installer.log
mkdir -p /var/log
# 同时输出到串口/控制台与日志文件。
exec > >(tee -a "$LOG_FILE") 2>&1

log()  { printf '[installer] %s\n' "$*"; }
fail() { printf '[installer] ERROR: %s\n' "$*" >&2; printf '[installer] 安装中止（详见 %s）\n' "$LOG_FILE" >&2; exit 1; }

ask() {
  # ask <变量名> <提示> <默认值>
  local __var=$1 __prompt=$2 __default=${3:-}
  local __reply=""
  if [[ -n $__default ]]; then
    printf '%s [%s]: ' "$__prompt" "$__default"
  else
    printf '%s: ' "$__prompt"
  fi
  read -r __reply
  [[ -n $__reply ]] || __reply=$__default
  printf -v "$__var" '%s' "$__reply"
}

confirm() {
  # confirm <提示>；必须明确输入 yes 才通过（破坏性操作）。
  local __prompt=$1 __reply=""
  printf '%s\n输入 yes 继续，其他任意键中止: ' "$__prompt"
  read -r __reply
  [[ $__reply == "yes" ]] || fail "操作被操作员取消"
}

# ---------------------------------------------------------------- 配置来源
load_config_disk() {
  # 没有配置盘是正常情形（转交互问答）；有配置盘但内容非法则显式中止。
  local dev=""
  dev=$(blkid -L "$CONF_LABEL" 2>/dev/null) || dev=""
  if [[ -z $dev ]]; then
    CONF_DEV=""
    return 0
  fi
  log "发现配置盘：$dev（卷标 $CONF_LABEL）"
  CONF_DEV=$dev
  mkdir -p "$CONF_MOUNT"
  mount -o ro "$dev" "$CONF_MOUNT" || fail "配置盘挂载失败: $dev"
  if [[ ! -f "$CONF_MOUNT/install.conf" ]]; then
    umount "$CONF_MOUNT"
    fail "配置盘缺少 install.conf"
  fi
  # 解析 KEY=VALUE（只认白名单键，忽略整行注释与空行）。
  # 账密不在配置盘中：root 口令固定来自镜像内哈希，避免明文进入配置盘/日志。
  local line key value
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [[ -z $line || ${line:0:1} == "#" ]] && continue
    [[ $line == *=* ]] || fail "install.conf 非法行（应为 KEY=VALUE）: $line"
    key=${line%%=*}
    value=${line#*=}
    case $key in
      disk)     CFG_DISK=$value ;;
      hostname) CFG_HOSTNAME=$value ;;
      ip)       CFG_IP=$value ;;
      gateway)  CFG_GATEWAY=$value ;;
      dns)      CFG_DNS=$value ;;
      *) fail "install.conf 未知配置项: $key" ;;
    esac
  done < "$CONF_MOUNT/install.conf"
  log "已加载配置盘（无人值守模式）"
  return 0
}

# ---------------------------------------------------------------- 采集参数
collect_interactive() {
  log "=== Xbits OS Base 安装器（交互模式） ==="
  log "可用磁盘："
  lsblk -d -o NAME,SIZE,TYPE,MODEL | sed 's/^/    /'

  ask CFG_DISK "目标磁盘（如 /dev/sda，将整盘重建，数据全部丢失）"
  [[ -n ${CFG_DISK:-} ]] || fail "必须指定目标磁盘"
  [[ -b $CFG_DISK ]] || fail "不是块设备: $CFG_DISK"

  ask CFG_HOSTNAME "主机名" "xbits-os"

  ask CFG_IP "静态 IP（CIDR，如 192.168.1.10/24）"
  [[ -n ${CFG_IP:-} ]] || fail "必须输入静态 IP"
  ask CFG_GATEWAY "网关（如 192.168.1.1）"
  [[ -n ${CFG_GATEWAY:-} ]] || fail "必须输入网关"
  ask CFG_DNS "DNS（如 223.5.5.5）" "223.5.5.5"

  log "即将安装到 $CFG_DISK：主机名=$CFG_HOSTNAME IP=$CFG_IP 网关=$CFG_GATEWAY DNS=$CFG_DNS（root 口令来自镜像内哈希）"
  confirm "目标磁盘 $CFG_DISK 将被完全擦除（GPT 重新分区）"
}

# ---------------------------------------------------------------- 参数校验
is_ipv4() {
  local ip=$1 octet
  local -a octets=()
  [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r -a octets <<< "$ip"
  for octet in "${octets[@]}"; do
    (( 10#$octet <= 255 )) || return 1
  done
}

is_cidr() {
  local cidr=$1 ip prefix
  [[ $cidr == */* ]] || return 1
  ip=${cidr%/*}
  prefix=${cidr#*/}
  is_ipv4 "$ip" || return 1
  [[ $prefix =~ ^[0-9]{1,2}$ ]] || return 1
  (( 10#$prefix >= 1 && 10#$prefix <= 32 ))
}

validate_config() {
  local dns_entry
  local -a dns_entries=()
  [[ -n ${CFG_DISK:-} && -b ${CFG_DISK:-} ]] || fail "目标磁盘无效: ${CFG_DISK:-<空>}"
  # 防止配置盘的设备名与目标磁盘相同/被误指：一旦相同会直接擦掉安装源配置盘。
  if [[ -n ${CONF_DEV:-} ]]; then
    local target_real conf_real
    target_real=$(readlink -f "$CFG_DISK")
    conf_real=$(readlink -f "$CONF_DEV")
    [[ $target_real != "$conf_real" ]] \
      || fail "目标磁盘与配置盘是同一设备（$CFG_DISK），拒绝继续"
  fi
  # 配置盘不提供主机名时使用默认值（无人值守模式不再询问）。
  if [[ -z ${CFG_HOSTNAME:-} ]]; then
    CFG_HOSTNAME="xbits-os"
  fi
  [[ $CFG_HOSTNAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] \
    || fail "主机名非法（小写字母/数字/连字符，首尾非连字符）: $CFG_HOSTNAME"
  is_cidr "${CFG_IP:-}" || fail "IP 必须为合法 IPv4 CIDR（如 192.168.1.10/24）: ${CFG_IP:-<空>}"
  is_ipv4 "${CFG_GATEWAY:-}" || fail "网关必须是合法 IPv4: ${CFG_GATEWAY:-<空>}"
  [[ -n ${CFG_DNS:-} ]] || fail "缺少 dns"
  IFS=, read -r -a dns_entries <<< "$CFG_DNS"
  for dns_entry in "${dns_entries[@]}"; do
    dns_entry=${dns_entry//[[:space:]]/}
    is_ipv4 "$dns_entry" || fail "DNS 必须是合法 IPv4（可用逗号分隔多个）: $dns_entry"
  done
  [[ -f $SOURCE_SQUASHFS ]] || fail "安装介质缺少目标系统镜像: $SOURCE_SQUASHFS"
  # 内置 root 口令：只读取安装器层中的哈希；缺失/权限异常/格式非法即中止。
  [[ -f $ROOT_HASH_FILE ]] || fail "缺少 root 口令哈希文件: $ROOT_HASH_FILE（安装器层构建错误）"
  [[ $(stat -c '%a %U' "$ROOT_HASH_FILE") == "400 root" ]] \
    || fail "root 口令哈希文件权限/属主非法（应为 0400 root）: $ROOT_HASH_FILE"
  ROOT_HASH=$(cat "$ROOT_HASH_FILE") || fail "无法读取 root 口令哈希: $ROOT_HASH_FILE"
  [[ $ROOT_HASH == \$6\$* ]] \
    || fail "root 口令哈希格式非法（应为 SHA-512 crypt \$6\$...）"
}

# ---------------------------------------------------------------- 分区与文件系统
disk_part_path() {
  # disk_part_path <disk> <index>：兼容 /dev/sda1 与 /dev/nvme0n1p1
  local disk=$1 idx=$2
  if [[ $disk =~ [0-9]$ ]]; then
    printf '%sp%s\n' "$disk" "$idx"
  else
    printf '%s%s\n' "$disk" "$idx"
  fi
}

partition_disk() {
  log "分区：GPT + ESP ${ESP_SIZE_MIB}MiB + LVM"
  wipefs -a "$CFG_DISK" || fail "wipefs 失败: $CFG_DISK"
  parted -s "$CFG_DISK" mklabel gpt || fail "创建 GPT 失败"
  parted -s --align optimal "$CFG_DISK" mkpart ESP fat32 1MiB "$((ESP_SIZE_MIB + 1))MiB" \
    || fail "创建 ESP 分区失败"
  parted -s "$CFG_DISK" set 1 esp on || fail "设置 ESP 标志失败"
  parted -s --align optimal "$CFG_DISK" mkpart xbits-lvm ext4 "$((ESP_SIZE_MIB + 1))MiB" 100% \
    || fail "创建 LVM 分区失败"
  parted -s "$CFG_DISK" set 2 lvm on || fail "设置 LVM 标志失败"
  partprobe "$CFG_DISK" || fail "partprobe 失败"
  if ! udevadm settle; then
    log "警告：udevadm settle 返回非零（继续，后续按块设备存在性校验）"
  fi

  ESP_PART=$(disk_part_path "$CFG_DISK" 1)
  LVM_PART=$(disk_part_path "$CFG_DISK" 2)
  [[ -b $ESP_PART ]] || fail "ESP 分区不存在: $ESP_PART"
  [[ -b $LVM_PART ]] || fail "LVM 分区不存在: $LVM_PART"
}

mkfs_and_lvm() {
  log "格式化 ESP（FAT32）"
  mkfs.vfat -F 32 -n XBITS_ESP "$ESP_PART" || fail "mkfs.vfat 失败: $ESP_PART"

  log "创建 LVM：$VG_NAME/$LV_NAME"
  # device-mapper 是 LVM 前提；live 内核按需加载，缺失即无法继续。
  modprobe dm-mod || fail "无法加载 dm-mod（device-mapper 不可用）"
  modprobe dm-snapshot || log "警告：dm-snapshot 不可用（不影响本次安装）"
  pvcreate -ff -y "$LVM_PART" || fail "pvcreate 失败: $LVM_PART"
  vgcreate "$VG_NAME" "$LVM_PART" || fail "vgcreate 失败"
  # 根逻辑卷占满剩余空间。
  lvcreate -l 100%FREE -n "$LV_NAME" "$VG_NAME" || fail "lvcreate 失败"
  # 设备路径以 lvs 为准，避免手工拼接 device-mapper 名称出错（连字符转义规则复杂）。
  ROOT_LV=$(lvs --noheadings -o lv_path "$VG_NAME/$LV_NAME" | tr -d ' ')
  [[ -b ${ROOT_LV:-} ]] || fail "根逻辑卷不存在: ${ROOT_LV:-<空>}"

  log "格式化根（ext4）：$ROOT_LV"
  mkfs.ext4 -F -L xbits-root "$ROOT_LV" || fail "mkfs.ext4 失败: $ROOT_LV"
}

mount_target() {
  log "挂载目标根到 $TARGET"
  mkdir -p "$TARGET"
  mount "$ROOT_LV" "$TARGET" || fail "挂载根失败"
}

mount_esp() {
  log "挂载 ESP 到 $TARGET/boot/efi"
  mkdir -p "$TARGET/boot/efi"
  mount "$ESP_PART" "$TARGET/boot/efi" || fail "挂载 ESP 失败"
}

# ---------------------------------------------------------------- 解包目标系统
unpack_rootfs() {
  log "解包目标系统镜像到 $TARGET（离线）"
  # /cdrom 由 casper 挂载；若不存在则尝试常见挂载点。
  if [[ ! -f $SOURCE_SQUASHFS ]]; then
    fail "找不到 $SOURCE_SQUASHFS；请确认从安装介质启动"
  fi
  unsquashfs -f -d "$TARGET" "$SOURCE_SQUASHFS" || fail "unsquashfs 解包失败"
}

# ---------------------------------------------------------------- 写目标系统配置
uuid_of() {
  blkid -s UUID -o value "$1" || fail "无法获取 UUID: $1"
}

write_fstab() {
  local root_uuid esp_uuid
  root_uuid=$(uuid_of "$ROOT_LV")
  esp_uuid=$(uuid_of "$ESP_PART")
  log "写 /etc/fstab（root UUID=$root_uuid, ESP UUID=$esp_uuid）"
  cat > "$TARGET/etc/fstab" <<EOF
# /etc/fstab（由 Xbits 安装器生成）
UUID=$root_uuid  /            ext4  defaults,errors=remount-ro  0 1
UUID=$esp_uuid   /boot/efi    vfat  umask=0077                  0 1
EOF
}

detect_nic() {
  # 取第一个非 lo 的物理/虚拟网卡名。
  local nic=""
  nic=$(ip -o link show | awk -F': ' '$2 != "lo" {print $2; exit}')
  [[ -n $nic ]] || fail "未检测到可用网卡"
  printf '%s\n' "$nic"
}

nic_mac() {
  # netplan 用 MAC 匹配网卡：可预测网卡名依赖 PCI 拓扑，安装介质与安装后
  # 系统的设备顺序可能不同（名称漂移），MAC 才稳定。
  local nic=$1 mac=""
  mac=$(cat "/sys/class/net/$nic/address") || fail "无法读取网卡 MAC: $nic"
  [[ $mac =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || fail "网卡 MAC 格式非法: $mac"
  printf '%s\n' "$mac"
}

write_netplan() {
  local nic mac dns_entry dns_yaml="" resolv_lines=""
  local -a dns_entries=()
  nic=$(detect_nic)
  mac=$(nic_mac "$nic")
  IFS=, read -r -a dns_entries <<< "$CFG_DNS"
  for dns_entry in "${dns_entries[@]}"; do
    dns_entry=${dns_entry//[[:space:]]/}
    dns_yaml+="${dns_yaml:+, }$dns_entry"
    resolv_lines+="nameserver $dns_entry"$'\n'
  done
  log "写 netplan 静态配置（网卡 $nic MAC $mac -> $CFG_IP，网关 $CFG_GATEWAY，DNS $dns_yaml）"
  mkdir -p "$TARGET/etc/netplan"
  cat > "$TARGET/etc/netplan/00-xbits-static.yaml" <<EOF
# 由 Xbits 安装器生成：安装时输入的静态网络配置。
# 以 MAC 匹配（netplan match），避免安装介质与安装后系统的网卡名漂移导致配置失效。
network:
  version: 2
  ethernets:
    xbits-primary:
      match:
        macaddress: "$mac"
      addresses: [$CFG_IP]
      routes:
        - to: default
          via: $CFG_GATEWAY
      nameservers:
        addresses: [$dns_yaml]
EOF
  chmod 0600 "$TARGET/etc/netplan/00-xbits-static.yaml"
  # 回读已写入的文件内容并记录到串口日志：普通用户无权读取 0600 的 netplan 文件，
  # CI 通过安装器（root）的回读证据断言实际写入内容。
  local line
  log "netplan 写回校验："
  while IFS= read -r line; do
    log "netplan| $line"
  done < "$TARGET/etc/netplan/00-xbits-static.yaml"
  # 目标系统不应残留 live 环境的临时配置。
  rm -f "$TARGET/etc/netplan/01-netcfg.yaml" "$TARGET/etc/netplan/50-cloud-init.yaml"

  # netplan 默认渲染器是 systemd-networkd（未安装 NetworkManager）。必须确保
  # networkd 存在并在开机启用，否则静态 IP 不会生效、SSH 无法登录。
  [[ -x "$TARGET/usr/lib/systemd/systemd-networkd" || -x "$TARGET/lib/systemd/systemd-networkd" ]] \
    || fail "目标系统缺少 systemd-networkd（无法应用 netplan 静态配置）"
  chroot "$TARGET" systemctl enable systemd-networkd.service \
    || fail "启用 systemd-networkd.service 失败"

  # 目标系统未安装 systemd-resolved，networkd 不会代写 resolv.conf：
  # 直接把安装时输入的 DNS 写入 resolv.conf，保证域名解析可用。
  # prepare_chroot 不再覆盖该文件（不会把 live 环境的 DNS 带进目标系统）。
  {
    printf '# 由 Xbits 安装器生成：静态 DNS（netplan 同步声明 nameservers）。\n'
    printf '%s' "$resolv_lines"
  } > "$TARGET/etc/resolv.conf"
}

write_identity() {
  log "设置主机名与内置 root 账号"
  printf '%s\n' "$CFG_HOSTNAME" > "$TARGET/etc/hostname"
  cat > "$TARGET/etc/hosts" <<EOF
127.0.0.1 localhost
127.0.1.1 $CFG_HOSTNAME
::1       localhost ip6-localhost ip6-loopback
EOF

  # 只有内置 root 账号：口令来自安装器层哈希（chpasswd -e），不创建普通用户。
  chroot "$TARGET" id root >/dev/null 2>&1 || fail "目标系统缺少 root 账号"
  printf 'root:%s\n' "$ROOT_HASH" | chroot "$TARGET" chpasswd -e \
    || fail "设置 root 口令失败"
  # 断言 root 已设置口令（passwd -S 第二列为 P，非 L/NP）。
  chroot "$TARGET" passwd -S root | grep -qE '^root P ' \
    || fail "root 口令未生效（仍为锁定/空口令）"
  # 若目标系统启用 pam_securetty，则显式允许 root 在控制台 tty1/ttyS0 登录。
  if [[ -f "$TARGET/etc/securetty" ]]; then
    local tty
    for tty in tty1 ttyS0; do
      grep -qx "$tty" "$TARGET/etc/securetty" \
        || printf '%s\n' "$tty" >> "$TARGET/etc/securetty"
    done
  fi
  log "root 口令已设置（来自安装器层哈希，未记录明文）"
}

ensure_parent_dirs() {
  # 在目标系统内逐级创建父目录：仅新建目录设为 0755 root:root，不改动已有目录。
  local rel_parent=$1 part cur="$TARGET"
  local -a parts=()
  [[ -z $rel_parent || $rel_parent == "." ]] && return 0
  IFS=/ read -r -a parts <<< "$rel_parent"
  for part in "${parts[@]}"; do
    cur="$cur/$part"
    if [[ -L $cur || ( -e $cur && ! -d $cur ) ]]; then
      fail "目标路径不是目录，无法写入: $cur"
    fi
    if [[ ! -e $cur ]]; then
      mkdir -- "$cur" || fail "创建目标目录失败: $cur"
      chown root:root "$cur" || fail "设置目录属主失败: $cur"
      chmod 0755 "$cur" || fail "设置目录权限失败: $cur"
    fi
  done
}

install_preinstall_files() {
  # 预装文件目录：按根镜像映射复制普通文件与相对符号链接，校验 SHA256/链接/权限清单。
  local src=/cdrom/xbits/preinstall-files
  local -A MODE_OF=()
  local -A SO_DIRS=()
  local -a so_dirs=()
  local mode rel sum target dest conf d

  if [[ ! -e $src ]]; then
    log "未提供预装文件（空输入，跳过）"
    return 0
  fi
  [[ -d $src ]] || fail "预装文件路径不是目录: $src"
  [[ -f $PREINSTALL_FILES_VERIFY ]] || fail "缺少预装文件校验脚本: $PREINSTALL_FILES_VERIFY"
  bash "$PREINSTALL_FILES_VERIFY" --root "$src" \
    || fail "预装文件完整性校验失败（哈希/清单/链接不一致）"
  log "预装文件完整性校验通过"

  while read -r mode rel; do
    [[ -n ${mode:-} && -n ${rel:-} ]] || continue
    MODE_OF[$rel]=$mode
  done < "$src/MODES.txt"

  while read -r sum rel; do
    [[ -n ${sum:-} && -n ${rel:-} ]] || continue
    dest="$TARGET/$rel"
    ensure_parent_dirs "$(dirname -- "$rel")"
    if [[ -e $dest || -L $dest ]]; then
      fail "预装文件会覆盖目标系统已有路径: /$rel"
    fi
    cp -a -- "$src/$rel" "$dest" || fail "复制预装文件失败: $rel"
    chown root:root "$dest" || fail "设置预装文件属主失败: $rel"
    chmod "${MODE_OF[$rel]}" "$dest" || fail "设置预装文件权限失败: $rel"
    if [[ ${rel##*/} == *.so* ]]; then
      d=$(dirname -- "$rel")
      [[ $d != "." ]] || fail "预装 .so 不允许直接位于映射根: $rel"
      SO_DIRS[$d]=1
    fi
    log "预装文件: $rel sha256=$sum mode=${MODE_OF[$rel]}"
  done < "$src/SHA256SUMS"

  while IFS=$'\t' read -r rel target; do
    [[ -n ${rel:-} ]] || continue
    dest="$TARGET/$rel"
    ensure_parent_dirs "$(dirname -- "$rel")"
    if [[ -e $dest || -L $dest ]]; then
      fail "预装符号链接会覆盖目标系统已有路径: /$rel"
    fi
    ln -s -- "$target" "$dest" || fail "创建预装符号链接失败: $rel -> $target"
    chown -h root:root "$dest" || fail "设置符号链接属主失败: $rel"
    log "预装符号链接: $rel -> $target"
  done < "$src/SYMLINKS.txt"

  # 预装 .so 可能位于 /opt 等非默认搜索目录：写入 ld.so.conf.d 供 ldconfig 使用。
  if (( ${#SO_DIRS[@]} > 0 )); then
    mapfile -t so_dirs < <(printf '%s\n' "${!SO_DIRS[@]}" | sort)
    mkdir -p "$TARGET/etc/ld.so.conf.d" || fail "创建 /etc/ld.so.conf.d 失败"
    conf="$TARGET/etc/ld.so.conf.d/xbits-preinstall.conf"
    if [[ -e $conf || -L $conf ]]; then
      fail "预装库配置会覆盖目标系统已有文件: /etc/ld.so.conf.d/xbits-preinstall.conf"
    fi
    {
      printf '# 由 Xbits 安装器生成：预装 .so 目录（ldconfig 查找）\n'
      for d in "${so_dirs[@]}"; do
        printf '/%s\n' "$d"
      done
    } > "$conf"
    chown root:root "$conf" || fail "设置预装库配置属主失败"
    chmod 0644 "$conf" || fail "设置预装库配置权限失败"
    log "预装库目录已写入 /etc/ld.so.conf.d/xbits-preinstall.conf（${#so_dirs[@]} 个目录）"
  fi

  log "预装文件安装完成（$(wc -l < "$src/SHA256SUMS") 个文件，$(wc -l < "$src/SYMLINKS.txt") 个符号链接）"
}

run_ldconfig() {
  # 统一刷新动态链接缓存，使预装/依赖 deb 中的 .so 可被发现。
  log "执行 ldconfig（动态链接缓存刷新）"
  if [[ -x "$TARGET/sbin/ldconfig" ]]; then
    chroot "$TARGET" /sbin/ldconfig || fail "ldconfig 执行失败"
  elif [[ -x "$TARGET/usr/sbin/ldconfig" ]]; then
    chroot "$TARGET" /usr/sbin/ldconfig || fail "ldconfig 执行失败"
  else
    fail "目标系统缺少 ldconfig"
  fi
  log "ldconfig 完成"
}

install_preinstall_debs() {
  # 预装 deb 通道：ISO 内 /cdrom/xbits/preinstall（下游）与
  # /cdrom/xbits/preinstall-deps（构建期自动补齐的依赖）一次性离线安装。
  # 空输入（目录不存在/无 deb）是正常情形；读取失败、清单不一致、依赖失败都必须中止。
  local stage=/var/tmp/xbits-preinstall
  local -a dirs=(/cdrom/xbits/preinstall /cdrom/xbits/preinstall-deps)
  local -a debs=()
  local -a all_debs=()
  local dir listing="" rc=0 deb name version sum actual listed=0
  local manifest manifest_names="" actual_names=""

  # AUD-P3-02：区分“空输入”与“读取目录失败”。
  for dir in "${dirs[@]}"; do
    debs=()
    if [[ ! -e $dir ]]; then
      log "预装池不存在（空输入）: $dir"
      continue
    fi
    [[ -d $dir ]] || fail "预装路径不是目录: $dir"
    rc=0
    listing=$(find "$dir" -maxdepth 1 -type f -name '*.deb' -print 2>&1) || rc=$?
    if (( rc != 0 )); then
      printf '%s\n' "$listing" >&2
      fail "读取预装 deb 目录失败（find rc=$rc）: $dir"
    fi
    mapfile -t debs < <(printf '%s\n' "$listing" | sed '/^$/d' | sort)
    if (( ${#debs[@]} == 0 )); then
      log "预装池为空（空输入）: $dir"
      continue
    fi

    # AUD-P3-03：安装前复核 SHA256SUMS（逐项哈希 + 清单/实际集合一致）。
    manifest="$dir/SHA256SUMS"
    [[ -f $manifest ]] || fail "预装目录缺少 SHA256SUMS: $manifest"
    listed=0
    while read -r sum name; do
      [[ -n ${sum:-} && -n ${name:-} ]] || continue
      deb="$dir/$name"
      [[ -f $deb ]] || fail "SHA256SUMS 列出的 deb 缺失: $name"
      actual=$(sha256sum "$deb" | awk '{ print $1 }')
      [[ $actual == "$sum" ]] || fail "预装 deb 校验和不匹配: $name"
      listed=$((listed + 1))
    done < "$manifest"
    (( listed == ${#debs[@]} )) \
      || fail "预装 deb 数量(${#debs[@]})与 SHA256SUMS 条目($listed)不一致: $dir"
    manifest_names=$(awk 'NF >= 2 { print $2 }' "$manifest" | sort)
    actual_names=$(printf '%s\n' "${debs[@]##*/}" | sort)
    [[ $manifest_names == "$actual_names" ]] \
      || fail "预装 deb 集合与 SHA256SUMS 不一致（存在未列入清单的 deb）: $dir"
    log "预装池清单校验通过: $dir（$listed 个，哈希与集合一致）"
    all_debs+=("${debs[@]}")
  done

  if (( ${#all_debs[@]} == 0 )); then
    log "未提供预装 deb（空输入，跳过）"
    return 0
  fi
  log "安装预装 deb：${#all_debs[@]} 个（下游 + 自动补齐依赖，一次性 dpkg -i）"

  rm -rf "$TARGET$stage"
  mkdir -p "$TARGET$stage"
  cp -- "${all_debs[@]}" "$TARGET$stage/"
  # chroot 内阻止维护脚本启动服务（标准 chroot 做法；不改变依赖检查语义）。
  printf '#!/bin/sh\nexit 101\n' > "$TARGET/usr/sbin/policy-rc.d"
  chmod 0755 "$TARGET/usr/sbin/policy-rc.d"

  local out=""
  rc=0
  out=$(chroot "$TARGET" /bin/sh -c "dpkg -i $stage/*.deb" 2>&1) || rc=$?
  if (( rc != 0 )); then
    printf '%s\n' "$out" >&2
    log "dpkg -i 失败（rc=$rc），以下为未配置/依赖问题："
    chroot "$TARGET" dpkg --audit >&2 || :
    rm -f "$TARGET/usr/sbin/policy-rc.d"
    rm -rf "$TARGET$stage"
    fail "预装 deb 安装失败：依赖缺失或包冲突（不使用依赖强制选项，不跳过）"
  fi
  printf '%s\n' "$out"
  rm -f "$TARGET/usr/sbin/policy-rc.d"

  # 记录并断言每个 deb 都已正确安装（防止“装了但未配置”的假成功）。
  for deb in "${all_debs[@]}"; do
    name=$(dpkg-deb -f "$deb" Package) || fail "无法读取预装包名: $deb"
    version=$(dpkg-deb -f "$deb" Version) || fail "无法读取预装包版本: $deb"
    if ! chroot "$TARGET" dpkg-query -W -f='${Status}' "$name" 2>/dev/null \
      | grep -q 'install ok installed'; then
      fail "预装包未正确安装: $name $version"
    fi
    log "预装包已安装: $name $version"
  done
  rm -rf "$TARGET$stage"
  log "预装 deb 安装完成（${#all_debs[@]} 个，全部已配置）"
}

install_docker_bundle() {
  # Docker 镜像 bundle：ISO /docker_images -> 目标 /var/lib/xbits/docker-bundle。
  # 只复制，不执行 docker；首启由 xbits-docker-import.service 处理。
  local src=/cdrom/docker_images
  local dest=/var/lib/xbits/docker-bundle
  local -a tars=()

  if [[ ! -e $src ]]; then
    log "未提供 Docker 镜像 bundle（空输入，跳过）"
    return 0
  fi
  [[ -d $src ]] || fail "Docker 镜像路径不是目录: $src"
  [[ -f "$src/docker-compose.yaml" ]] || fail "Docker bundle 缺少 docker-compose.yaml"
  mapfile -t tars < <(find "$src" -maxdepth 1 -type f -name '*.tar' -print | sort)
  (( ${#tars[@]} > 0 )) || fail "Docker bundle 没有 *.tar 镜像包"

  if [[ -e "$TARGET$dest" || -L "$TARGET$dest" ]]; then
    fail "Docker bundle 目标已存在，拒绝覆盖: $dest"
  fi
  install -d -m 0755 "$TARGET$(dirname -- "$dest")" \
    || fail "创建 /var/lib/xbits 失败"
  cp -a -- "$src" "$TARGET$dest" || fail "复制 Docker 镜像 bundle 失败"
  chown -R root:root "$TARGET$dest" || fail "设置 Docker bundle 属主失败"
  [[ -r "$TARGET$dest/docker-compose.yaml" ]] \
    || fail "Docker compose 复制后不可读"
  log "Docker 镜像 bundle 已复制: $dest（${#tars[@]} 个 tar + compose，仅复制不执行）"
}

verify_target_forbidden() {
  # AUD-P3-05：预装 deb 安装后再做一次 target-forbidden 包/路径复验。
  # 只使用禁用清单检查，不套用监听端口策略（下游抓包程序可自行监听端口）。
  log "复验目标系统禁用组件（target-forbidden，不检查监听端口）"
  [[ -f $TARGET_VERIFY_SCRIPT ]] || fail "缺少安装期校验脚本: $TARGET_VERIFY_SCRIPT"
  [[ -f $TARGET_VERIFY_LIST ]] || fail "缺少安装期禁用清单: $TARGET_VERIFY_LIST"
  bash "$TARGET_VERIFY_SCRIPT" --root "$TARGET" --list "$TARGET_VERIFY_LIST" \
    || fail "目标系统含禁用组件（可能由预装 deb 引入），安装中止"
  log "target-forbidden 复验通过"
}

enable_ssh() {
  log "启用 SSH"
  # 目标层必须已安装 openssh-server；缺失说明 base-packages 配置有误。
  [[ -f "$TARGET/usr/sbin/sshd" ]] || fail "目标系统缺少 openssh-server（base-packages 配置错误）"
  # 内置 root 允许控制台与 SSH 密码登录；后续安全基线可再收紧。
  cat > "$TARGET/etc/ssh/sshd_config.d/00-xbits-installer.conf" <<'EOF'
# 由 Xbits 安装器生成：root 允许控制台 + SSH 密码登录。
PermitRootLogin yes
PasswordAuthentication yes
PermitEmptyPasswords no
EOF
  mkdir -p "$TARGET/etc/systemd/system/multi-user.target.wants"
  chroot "$TARGET" systemctl enable ssh.service \
    || fail "启用 ssh.service 失败"

  # P1：镜像内不含 host key；为每个安装实例生成唯一 host key 并固定权限。
  log "为安装实例生成独立 SSH host key"
  rm -f "$TARGET"/etc/ssh/ssh_host_*
  chroot "$TARGET" ssh-keygen -A || fail "ssh-keygen -A 失败"
  local key pub count=0
  for key in "$TARGET"/etc/ssh/ssh_host_*_key; do
    [[ -f $key ]] || continue
    pub="$key.pub"
    [[ -f $pub ]] || fail "host key 缺少公钥: $pub"
    chown root:root "$key" "$pub"
    chmod 0600 "$key"
    chmod 0644 "$pub"
    count=$((count + 1))
  done
  (( count > 0 )) || fail "未生成任何 SSH host key"
  log "已生成 $count 个 SSH host key（私钥 600 root，公钥 644 root）"
}

disable_live_only_units() {
  # casper 是 live 介质组件：其单元在安装后系统上没有 /cdrom 会失败。
  # 屏蔽而不是卸载包（目标 rootfs 同时是 live 层 lowerdir，不能删 live 依赖）。
  log "屏蔽仅用于 live 介质的 systemd 单元"
  local unit unitfile
  for unit in casper-md5check.service casper.service; do
    unitfile="$TARGET/usr/lib/systemd/system/$unit"
    [[ -f $unitfile ]] || unitfile="$TARGET/lib/systemd/system/$unit"
    if [[ -f $unitfile ]]; then
      chroot "$TARGET" systemctl mask "$unit" || fail "屏蔽 $unit 失败"
      log "已屏蔽 $unit（仅 live 使用）"
    fi
  done
}

prepare_chroot() {
  log "准备 chroot 环境"
  mount --bind /dev "$TARGET/dev" || fail "bind /dev 失败"
  mount --bind /dev/pts "$TARGET/dev/pts" || fail "bind /dev/pts 失败"
  mount -t proc proc "$TARGET/proc" || fail "挂载 proc 失败"
  mount -t sysfs sysfs "$TARGET/sys" || fail "挂载 sysfs 失败"
  # /etc/resolv.conf 由 write_netplan 按安装输入生成，绝不复制 live 环境 DNS。
}

cleanup_chroot() {
  # 逆序卸载 target 内的伪文件系统（挂载点仍存在才卸）。
  for m in "$TARGET/sys" "$TARGET/proc" "$TARGET/dev/pts" "$TARGET/dev"; do
    if mountpoint -q "$m"; then
      umount "$m" || log "警告：卸载失败 $m"
    fi
  done
}

setup_lvm_initramfs() {
  log "配置目标系统 initramfs 支持 LVM 根"
  # 目标层必须含 lvm2；缺失会导致装完无法激活根卷而启动失败。
  [[ -f "$TARGET/sbin/lvm" || -f "$TARGET/usr/sbin/lvm" ]] || fail "目标系统缺少 lvm2（base-packages 配置错误）"
  mkdir -p "$TARGET/etc/initramfs-tools"
  # dm-mod 是 device-mapper 核心；lvm2 自带的 local-top 脚本依赖它提前可用。
  if [[ -f "$TARGET/etc/initramfs-tools/modules" ]]; then
    grep -qx 'dm-mod' "$TARGET/etc/initramfs-tools/modules" \
      || printf 'dm-mod\n' >> "$TARGET/etc/initramfs-tools/modules"
  else
    printf 'dm-mod\n' > "$TARGET/etc/initramfs-tools/modules"
  fi
  # 确保 initramfs 使用 most 模式（包含 LVM 所需模块）。
  if [[ -f "$TARGET/etc/initramfs-tools/initramfs.conf" ]]; then
    if grep -qE '^MODULES=' "$TARGET/etc/initramfs-tools/initramfs.conf"; then
      sed -i 's/^MODULES=.*/MODULES=most/' "$TARGET/etc/initramfs-tools/initramfs.conf"
    else
      printf 'MODULES=most\n' >> "$TARGET/etc/initramfs-tools/initramfs.conf"
    fi
  else
    printf 'MODULES=most\n' > "$TARGET/etc/initramfs-tools/initramfs.conf"
  fi
  chroot "$TARGET" update-initramfs -u -k all || fail "update-initramfs 失败（LVM 根可能无法启动）"
  # 断言生成物存在，否则明确判定装完起不来。
  local kver
  kver=$(find "$TARGET/boot" -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' | sed 's/^vmlinuz-//' | sort -V | tail -1)
  [[ -n $kver ]] || fail "目标系统缺少内核镜像"
  [[ -s "$TARGET/boot/initrd.img-$kver" ]] || fail "目标系统缺少 initramfs: initrd.img-$kver"

  # AUD-4：LVM 根启动前提 = dm-mod 在 initramfs 中，或内核内建。
  # 安装器（root）在生成后直接核验并写入串口日志，供 CI 断言。
  local lsinit="" initrd_dm="no" builtin_dm="no"
  lsinit=$(command -v lsinitramfs) || fail "缺少 lsinitramfs（initramfs-tools 配置错误）"
  if "$lsinit" "$TARGET/boot/initrd.img-$kver" | grep -q 'dm-mod'; then
    initrd_dm="yes"
  fi
  if grep -qE '^CONFIG_BLK_DEV_DM=y$' "$TARGET/boot/config-$kver" 2>/dev/null; then
    builtin_dm="yes"
  fi
  [[ $initrd_dm == "yes" || $builtin_dm == "yes" ]] \
    || fail "LVM 根启动前提不满足（initramfs 无 dm-mod 且内核未内建）"
  log "dm-mod 可用性: initramfs=$initrd_dm config_builtin=$builtin_dm"
}

grub_default_set() {
  # grub_default_set <KEY> <VALUE>：改写 /etc/default/grub（存在则替换，否则追加）。
  # 直接写主配置而不是依赖 grub.d 扩展，确保 grub-mkconfig 一定读到。
  local key=$1 value=$2 file="$TARGET/etc/default/grub"
  if [[ ! -f $file ]]; then
    printf '# 由 Xbits 安装器创建\n' > "$file"
  fi
  if grep -qE "^${key}=" "$file"; then
    sed -i "s#^${key}=.*#${key}=\"${value}\"#" "$file"
  else
    printf '%s="%s"\n' "$key" "$value" >> "$file"
  fi
}

install_grub() {
  log "安装 GRUB（UEFI，Secure Boot 已取消，无需 shim）"
  # LVM 根使用稳定设备路径（/dev/mapper/vg_xbits-lv_root），便于验收与排障。
  grub_default_set GRUB_DISABLE_LINUX_UUID true
  # live 环境若通过串口引导，则安装后系统同样把内核日志输出到串口：
  # 既便于远程诊断，也让控制台登录与 CI 都能拿到串口证据。物理机未用串口引导时不加。
  if grep -q 'console=ttyS0' /proc/cmdline; then
    grub_default_set GRUB_CMDLINE_LINUX "console=tty0 console=ttyS0,115200n8"
    log "已配置安装后系统串口控制台（检测到 live 使用 console=ttyS0）"
  fi

  chroot "$TARGET" grub-install \
    --target=x86_64-efi \
    --efi-directory=/boot/efi \
    --boot-directory=/boot \
    --bootloader-id=Xbits \
    --no-nvram \
    --recheck \
    || fail "grub-install 失败"

  # 兜底：把 grub 复制到可移动介质默认路径，部分固件只认 EFI/BOOT/BOOTX64.EFI。
  local esp_efi="$TARGET/boot/efi/EFI"
  [[ -f "$esp_efi/Xbits/grubx64.efi" ]] || fail "grub-install 未生成 EFI/Xbits/grubx64.efi"
  mkdir -p "$esp_efi/BOOT"
  cp "$esp_efi/Xbits/grubx64.efi" "$esp_efi/BOOT/BOOTX64.EFI" \
    || fail "复制 BOOTX64.EFI 失败"
  [[ -f "$esp_efi/BOOT/BOOTX64.EFI" ]] || fail "ESP 缺少 /EFI/BOOT/BOOTX64.EFI"
  # 记录到串口日志：安装后系统无 root 权限时 CI 也能核验 ESP 引导产物。
  log "ESP 引导文件就位：EFI/BOOT/BOOTX64.EFI + EFI/Xbits/grubx64.efi"

  chroot "$TARGET" grub-mkconfig -o /boot/grub/grub.cfg || fail "grub-mkconfig 失败"
  [[ -s "$TARGET/boot/grub/grub.cfg" ]] || fail "grub.cfg 为空"
  # grub.cfg 不含机密；设为可读以便验收（Ubuntu 默认 0644）。
  chmod 0644 "$TARGET/boot/grub/grub.cfg"
  local linux_line
  linux_line=$(grep -m1 -E '^[[:space:]]*linux[[:space:]]' "$TARGET/boot/grub/grub.cfg") \
    || fail "grub.cfg 缺少 linux 启动行"
  [[ $linux_line =~ root=/dev/(mapper/)?vg_xbits[-/]lv_root ]] \
    || fail "grub.cfg 根设备不是 vg_xbits/lv_root: $linux_line"
  log "grub.cfg 根设备: $(printf '%s\n' "$linux_line" | tr ' ' '\n' | grep '^root=' | head -1)"
}

# ---------------------------------------------------------------- 主流程
main() {
  CFG_DISK=""; CFG_HOSTNAME=""; CFG_IP=""; CFG_GATEWAY=""; CFG_DNS=""; CONF_DEV=""
  ROOT_HASH=""

  log "Xbits OS Base 安装器启动（$(date -u '+%Y-%m-%dT%H:%M:%SZ')）"

  load_config_disk
  # 没有配置盘（CONF_DEV 为空）时转行式问答；有配置盘则已完成校验绑定。
  if [[ -z ${CONF_DEV:-} ]]; then
    collect_interactive
  fi
  validate_config

  # 清理残留挂载/卷组（重复运行或异常中断后的恢复）。不使用 `|| :` 吞错：
  # 只要能检测到残留就显式处理，处理失败即中止。
  cleanup_chroot
  if mountpoint -q "$TARGET/boot/efi"; then
    umount "$TARGET/boot/efi" || fail "无法卸载残留 ESP 挂载: $TARGET/boot/efi"
  fi
  if mountpoint -q "$TARGET"; then
    umount "$TARGET" || fail "无法卸载 $TARGET"
  fi
  if vgs "$VG_NAME" >/dev/null 2>&1; then
    vgchange -an "$VG_NAME" >/dev/null 2>&1 || fail "停用残留卷组失败: $VG_NAME"
  fi

  partition_disk
  mkfs_and_lvm
  mount_target
  unpack_rootfs
  # ESP 在解包后再挂载：目标 squashfs 可能含空的 /boot/efi 目录，
  # 若先挂载再解包，unsquashfs 会往 ESP 上写文件。
  mount_esp
  write_fstab

  # AUD-8：先准备 chroot（/dev、/proc、/sys、/dev/pts），再执行需要 chroot 的步骤
  # （systemctl enable / chpasswd / ssh-keygen），避免依赖“恰好可用”的环境。
  prepare_chroot
  # 从这里开始若失败必须卸载，故用 trap 保证清理。
  trap 'cleanup_chroot' EXIT
  write_netplan
  write_identity
  install_preinstall_files
  install_preinstall_debs
  run_ldconfig
  install_docker_bundle
  verify_target_forbidden
  enable_ssh
  disable_live_only_units
  setup_lvm_initramfs
  install_grub
  cleanup_chroot
  trap - EXIT

  log "安装完成：$CFG_DISK -> $VG_NAME/$LV_NAME，主机名 $CFG_HOSTNAME"
  sync
  # 卸载失败说明仍有写入未落盘，不能静默重启。
  umount "$TARGET/boot/efi" || fail "卸载 ESP 失败"
  umount "$TARGET" || fail "卸载根失败"
  vgchange -an "$VG_NAME" || fail "停用卷组失败: $VG_NAME"
  log "安装完成，重启进入首次登录"
  # 重启：CI 用 -no-reboot 让 QEMU 退出，作为「安装已完成」的可靠信号。
  if ! systemctl reboot; then
    fail "重启命令执行失败（安装已完成，但未重启）"
  fi
}

main "$@"
