#!/usr/bin/env bash
# 静态校验：清单格式、清单之间的一致性、内核能力清单完整性、监听端口策略、
# 内核模块策略、脚本与工作流中的禁用模式、工作流存在性。
# 由 CI 在构建前执行；任一失败即阻断构建。本地禁止运行。
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)
REPO_DIR=$(cd -- "$PROJECT_DIR/.." && pwd)
CONFIG_DIR="$PROJECT_DIR/config"
PROFILE_FILE="$CONFIG_DIR/iso-profile.conf"

FAILURES=0

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  FAILURES=$((FAILURES + 1))
}

info() {
  printf 'ok: %s\n' "$*"
}

profile_get() {
  local file=$1 key=$2 value
  value=$(sed -n "s/^${key}=//p" "$file" | head -n 1)
  if [[ -z $value ]]; then
    fail "profile 缺少配置项: $key"
    return 1
  fi
  value=${value#\"}
  value=${value%\"}
  printf '%s\n' "$value"
}

# 解析清单：去注释、去首尾空白、取第一字段。
list_tokens() {
  awk '{ sub(/#.*/, ""); gsub(/\r/, ""); gsub(/^[ \t]+|[ \t]+$/, ""); if (length($0) > 0) print $1 }' "$1"
}

# 解析清单：去注释、去首尾空白，输出整行（多字段清单使用）。
list_lines() {
  awk '{ sub(/#.*/, ""); gsub(/\r/, ""); gsub(/^[ \t]+|[ \t]+$/, ""); if (length($0) > 0) print }' "$1"
}

validate_tokens() {
  local file=$1 label=$2 token dupes
  local -a tokens=()
  if [[ ! -f $file ]]; then
    fail "$label: 文件不存在 $file"
    return 0
  fi
  mapfile -t tokens < <(list_tokens "$file")
  if (( ${#tokens[@]} == 0 )); then
    fail "$label: 清单为空"
    return 0
  fi
  for token in "${tokens[@]}"; do
    if [[ ! $token =~ ^[a-z0-9][a-z0-9+.-]*$ ]]; then
      fail "$label: 非法条目 '$token'"
    fi
  done
  dupes=$(printf '%s\n' "${tokens[@]}" | sort | uniq -d)
  if [[ -n $dupes ]]; then
    fail "$label: 重复条目: $(printf '%s' "$dupes" | tr '\n' ' ')"
  fi
  info "$label: ${#tokens[@]} 个条目"
}

check_profile() {
  local release codename arch label
  release=$(profile_get "$PROFILE_FILE" UBUNTU_RELEASE) || return 0
  codename=$(profile_get "$PROFILE_FILE" UBUNTU_CODENAME) || return 0
  arch=$(profile_get "$PROFILE_FILE" UBUNTU_ARCH) || return 0
  label=$(profile_get "$PROFILE_FILE" ISO_LABEL) || return 0

  if [[ $release != "24.04" ]]; then
    fail "profile: 目标版本必须为 24.04，当前 '$release'"
  fi
  if [[ $codename != "noble" ]]; then
    fail "profile: 目标代号必须为 noble，当前 '$codename'"
  fi
  if [[ $arch != "amd64" ]]; then
    fail "profile: 目标架构必须为 amd64，当前 '$arch'"
  fi
  if [[ ! $label =~ ^[A-Z0-9_]{1,32}$ ]]; then
    fail "profile: ISO 卷标必须为 1-32 位大写字母/数字/下划线，当前 '$label'"
  fi
  # 体积不设硬上限（只记录）；profile 中不得再保留会被误用的 ISO_MAX_BYTES。
  if grep -qE '^ISO_MAX_BYTES=' "$PROFILE_FILE"; then
    fail "profile: 不应再定义 ISO_MAX_BYTES（体积不设硬上限，仅记录）"
  fi
  info "profile: $release/$codename/$arch（体积仅记录，无硬上限）"
}

check_package_lists() {
  local base_file="$CONFIG_DIR/base-packages.txt"
  local remove_file="$CONFIG_DIR/package-remove.txt"
  local base_pkgs=() remove_pkgs=() pkg item overlap present

  validate_tokens "$base_file" "base-packages"
  validate_tokens "$remove_file" "package-remove"

  mapfile -t base_pkgs < <(list_tokens "$base_file")
  mapfile -t remove_pkgs < <(list_tokens "$remove_file")

  overlap=$(comm -12 <(printf '%s\n' "${base_pkgs[@]}" | sort -u) <(printf '%s\n' "${remove_pkgs[@]}" | sort -u))
  if [[ -n $overlap ]]; then
    fail "base-packages 与 package-remove 存在交集: $(printf '%s' "$overlap" | tr '\n' ' ')"
  fi

  # 可引导 live 镜像的最小集合，缺一不可。
  for pkg in systemd systemd-sysv udev initramfs-tools linux-image-generic casper iproute2; do
    present=0
    for item in "${base_pkgs[@]}"; do
      if [[ $item == "$pkg" ]]; then
        present=1
        break
      fi
    done
    if (( present == 0 )); then
      fail "base-packages 缺少可引导镜像必需项: $pkg"
    fi
  done

  # 规格明确排除项与安全底线项，必须出现在禁止清单中。
  for pkg in snapd build-essential clang llvm gdb linux-headers-generic ubuntu-desktop; do
    present=0
    for item in "${remove_pkgs[@]}"; do
      if [[ $item == "$pkg" ]]; then
        present=1
        break
      fi
    done
    if (( present == 0 )); then
      fail "package-remove 缺少必禁项: $pkg"
    fi
  done
}

check_service_list() {
  local file="$CONFIG_DIR/service-disable.txt" unit count=0
  if [[ ! -f $file ]]; then
    fail "service-disable: 文件不存在 $file"
    return 0
  fi
  while IFS= read -r unit; do
    if [[ -z $unit ]]; then
      continue
    fi
    if [[ ! $unit =~ ^[A-Za-z0-9@._-]+$ ]]; then
      fail "service-disable: 非法单元名 '$unit'"
    fi
    count=$((count + 1))
  done < <(list_tokens "$file")
  if (( count == 0 )); then
    fail "service-disable: 清单为空"
  fi
  info "service-disable: $count 个单元"
}

check_kernel_capabilities() {
  local tsv="$CONFIG_DIR/kernel-capabilities.tsv"
  local doc="$CONFIG_DIR/kernel-capabilities.md"
  local line line_no=0 domain symbol expect module capability owner field_count key
  local -A seen=()
  local -A domain_present=()
  local rows=0

  if [[ ! -f $tsv ]]; then
    fail "kernel-capabilities.tsv 不存在: $tsv"
    return 0
  fi

  while IFS= read -r line; do
    line_no=$((line_no + 1))
    if [[ -z $line || ${line:0:1} == "#" ]]; then
      continue
    fi
    field_count=$(awk -F'\t' '{ print NF }' <<< "$line")
    if [[ $field_count -ne 6 ]]; then
      fail "kernel-capabilities.tsv:$line_no 列数为 $field_count，应为 6（制表符分隔）"
      continue
    fi
    IFS=$'\t' read -r domain symbol expect module capability owner <<< "$line"
    rows=$((rows + 1))

    case $domain in
      bpf-xdp|xdp|veth|netns|capture|backend|security|boot) ;;
      *) fail "kernel-capabilities.tsv:$line_no 未知能力域 '$domain'" ;;
    esac
    domain_present[$domain]=1

    if [[ ! $symbol =~ ^CONFIG_[A-Z0-9_]+$ ]]; then
      fail "kernel-capabilities.tsv:$line_no 非法符号 '$symbol'"
    fi
    case $expect in
      y|m|y-or-m) ;;
      *) fail "kernel-capabilities.tsv:$line_no 非法期望值 '$expect'（y|m|y-or-m）" ;;
    esac
    if [[ $expect == "m" ]]; then
      if [[ ! $module =~ ^[a-z0-9_]+$ ]]; then
        fail "kernel-capabilities.tsv:$line_no 期望值为 m 时必须给出模块名，当前 '$module'"
      fi
    elif [[ $module != "-" ]]; then
      fail "kernel-capabilities.tsv:$line_no 期望值非 m 时模块列必须为 '-'，当前 '$module'"
    fi
    if [[ -z $capability ]]; then
      fail "kernel-capabilities.tsv:$line_no 能力描述为空"
    fi
    if [[ -z $owner ]]; then
      fail "kernel-capabilities.tsv:$line_no 责任人为空"
    fi

    key="${domain}|${symbol}"
    if [[ -n ${seen[$key]:-} ]]; then
      fail "kernel-capabilities.tsv:$line_no 重复条目: $key"
    fi
    seen[$key]=1
  done < "$tsv"

  if (( rows < 30 )); then
    fail "kernel-capabilities.tsv 条目过少（$rows），覆盖不足"
  fi
  for domain in bpf-xdp xdp veth netns capture backend security boot; do
    if [[ -z ${domain_present[$domain]:-} ]]; then
      fail "kernel-capabilities.tsv 缺少能力域: $domain"
    fi
  done

  if [[ ! -f $doc ]]; then
    fail "kernel-capabilities.md 不存在: $doc"
  else
    for domain in bpf-xdp xdp veth netns capture backend security boot; do
      if ! grep -q "\`$domain\`" "$doc"; then
        fail "kernel-capabilities.md 未覆盖能力域: $domain"
      fi
    done
  fi
  info "kernel-capabilities: $rows 条能力项，8 个 domain（规格第 5 节六类能力 + boot 引导前提）"
}

check_listen_ports() {
  local file="$CONFIG_DIR/listen-ports.txt"
  local line line_no=0 proto port service policy extra key total=0 allow_count=0 deny_count=0
  local -A seen=()

  if [[ ! -f $file ]]; then
    fail "listen-ports: 文件不存在 $file"
    return 0
  fi
  while IFS= read -r line; do
    line_no=$((line_no + 1))
    read -r proto port service policy extra <<< "$line"
    if [[ -n $extra ]]; then
      fail "listen-ports:$line_no 字段过多（应为 4 个：proto port service policy）"
      continue
    fi
    total=$((total + 1))
    case $proto in
      tcp|udp) ;;
      *) fail "listen-ports:$line_no 非法协议 '$proto'（tcp|udp）" ;;
    esac
    if [[ ! $port =~ ^[0-9]+$ ]]; then
      fail "listen-ports:$line_no 非法端口 '$port'"
    elif (( 10#$port < 1 || 10#$port > 65535 )); then
      fail "listen-ports:$line_no 端口超出范围 '$port'"
    fi
    if [[ ! $service =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
      fail "listen-ports:$line_no 非法服务名 '$service'"
    fi
    case $policy in
      allow)
        allow_count=$((allow_count + 1))
        # FP-01 验收标准 3：除 SSH 外无放行项。
        if [[ $proto != "tcp" || $port != "22" || $service != "ssh" ]]; then
          fail "listen-ports:$line_no 仅允许 SSH(22/tcp) 放行，发现放行项 '$proto $port $service'"
        fi
        ;;
      deny)
        deny_count=$((deny_count + 1))
        ;;
      *)
        fail "listen-ports:$line_no 非法策略 '$policy'（allow|deny）"
        ;;
    esac
    key="$proto|$port|$service"
    if [[ -n ${seen[$key]:-} ]]; then
      fail "listen-ports:$line_no 重复条目: $key"
    fi
    seen[$key]=1
  done < <(list_lines "$file")

  if (( total == 0 )); then
    fail "listen-ports: 清单为空"
  fi
  if (( allow_count != 1 )); then
    fail "listen-ports: 必须且只能放行 SSH(22/tcp)，当前放行 $allow_count 项"
  fi
  info "listen-ports: $total 个端口条目，放行 $allow_count（SSH），拒绝 $deny_count"
}

check_kernel_modules() {
  local file="$CONFIG_DIR/kernel-modules.txt"
  local tsv="$CONFIG_DIR/kernel-capabilities.tsv"
  local line line_no=0 action module extra key keep_count=0 remove_count=0
  local -A seen=()
  local -A keep_set=()
  local -a fields=()

  if [[ ! -f $file ]]; then
    fail "kernel-modules: 文件不存在 $file"
    return 0
  fi
  while IFS= read -r line; do
    line_no=$((line_no + 1))
    read -r action module extra <<< "$line"
    if [[ -n $extra ]]; then
      fail "kernel-modules:$line_no 字段过多（应为 2 个：action module，理由写在 # 之后）"
      continue
    fi
    case $action in
      keep|remove) ;;
      *)
        fail "kernel-modules:$line_no 非法动作 '$action'（keep|remove）"
        continue
        ;;
    esac
    if [[ ! $module =~ ^[a-z0-9_]+$ ]]; then
      fail "kernel-modules:$line_no 非法模块名 '$module'"
      continue
    fi
    key="$action|$module"
    if [[ -n ${seen[$key]:-} ]]; then
      fail "kernel-modules:$line_no 重复条目: $key"
    fi
    seen[$key]=1
    if [[ $action == "keep" ]]; then
      keep_set[$module]=1
      keep_count=$((keep_count + 1))
    else
      remove_count=$((remove_count + 1))
    fi
  done < <(list_lines "$file")

  if (( keep_count < 10 )); then
    fail "kernel-modules: keep 项过少（$keep_count），无法覆盖基础设施与引导所需模块"
  fi
  if (( remove_count == 0 )); then
    fail "kernel-modules: 缺少 remove 决策项"
  fi

  # 禁止裁剪：能力基线中要求以模块形式存在的符号，其模块必须列入 keep。
  if [[ -f $tsv ]]; then
    while IFS= read -r line; do
      if [[ -z $line || ${line:0:1} == "#" ]]; then
        continue
      fi
      IFS=$'\t' read -r -a fields <<< "$line"
      module=${fields[3]:-}
      if [[ -n $module && $module != "-" && -z ${keep_set[$module]:-} ]]; then
        fail "kernel-modules: 能力基线模块 '$module' 未列入 keep（$tsv）"
      fi
    done < "$tsv"
  fi

  # keep 与 remove 不得冲突（同一模块只能一个决策）。
  for module in "${!keep_set[@]}"; do
    if [[ -n ${seen["remove|$module"]:-} ]]; then
      fail "kernel-modules: 模块 '$module' 同时被标记为 keep 与 remove"
    fi
  done

  info "kernel-modules: keep $keep_count 个，remove $remove_count 个"
}

check_file_endings() {
  local file last_byte bad=0
  # AUD-8：清单/配置末行缺换行会让 `while read` 在 EOF 丢弃最后一条（已实际踩过）。
  for file in "$CONFIG_DIR"/*.txt "$CONFIG_DIR"/*.tsv "$CONFIG_DIR"/*.conf \
    "$CONFIG_DIR"/*.yaml "$CONFIG_DIR"/*.sh "$CONFIG_DIR"/*.service; do
    [[ -f $file ]] || continue
    [[ -s $file ]] || { fail "文件为空: $file"; continue; }
    last_byte=$(tail -c 1 "$file" | od -An -c | tr -d ' \n')
    if [[ $last_byte != '\n' ]]; then
      fail "文件未以换行结尾（会漏读最后一行）: $file"
      bad=$((bad + 1))
    fi
  done
  (( bad == 0 )) && info "文件结尾: 全部配置以换行结尾"
}

check_installer_layer() {
  local pkg_list="$CONFIG_DIR/installer-packages.txt"
  local installer="$CONFIG_DIR/installer.sh"
  local unit="$CONFIG_DIR/xbits-installer.service"
  local forbidden="$CONFIG_DIR/target-forbidden.txt"
  local layerfs cmdline base_pkgs=() inst_pkgs=() pkg item overlap present
  local layer_script="" root_pw_env_count=0

  # --- profile：分层引导参数必须与层文件名一致 ---
  layerfs=$(profile_get "$PROFILE_FILE" ISO_LAYERFS_PATH) || return 0
  cmdline=$(profile_get "$PROFILE_FILE" ISO_KERNEL_CMDLINE) || return 0
  if [[ $layerfs != "filesystem.installer.squashfs" ]]; then
    fail "installer-layer: ISO_LAYERFS_PATH 必须为 filesystem.installer.squashfs（当前 '$layerfs'）"
  fi
  # casper 按点号回溯父层：<base>.<suffix>.squashfs 的父层是 <base>.squashfs。
  if [[ $layerfs != filesystem.*.squashfs ]]; then
    fail "installer-layer: 层名 '$layerfs' 不满足 casper 多层命名（filesystem.<suffix>.squashfs）"
  fi
  if [[ $cmdline != *"layerfs-path=$layerfs"* ]]; then
    fail "installer-layer: ISO_KERNEL_CMDLINE 未包含 layerfs-path=$layerfs"
  fi
  # 路线 C 已弃用 Subiquity/cloud-init，命令行不得再要求 autoinstall。
  if [[ $cmdline == *autoinstall* ]]; then
    fail "installer-layer: ISO_KERNEL_CMDLINE 仍包含 autoinstall（路线 C 已弃用）"
  fi

  # --- 安装器 deb 包清单 ---
  validate_tokens "$pkg_list" "installer-packages"
  mapfile -t inst_pkgs < <(list_tokens "$pkg_list")
  mapfile -t base_pkgs < <(list_tokens "$CONFIG_DIR/base-packages.txt")

  # live 环境必须能完成分区/解包/LVM/GRUB，缺任一项安装必然中断。
  for pkg in parted lvm2 dosfstools e2fsprogs squashfs-tools \
    grub-efi-amd64-bin grub2-common efibootmgr kmod; do
    present=0
    for item in "${inst_pkgs[@]}"; do
      if [[ $item == "$pkg" ]]; then
        present=1
        break
      fi
    done
    if (( present == 0 )); then
      fail "installer-packages 缺少安装器必需项: $pkg"
    fi
  done

  # 安装后系统必须能引导并接入（LVM 根、UEFI GRUB、静态网络、SSH、sudo）。
  for pkg in grub-efi-amd64-bin grub2-common grub-common efibootmgr \
    lvm2 netplan.io openssh-server sudo initramfs-tools; do
    present=0
    for item in "${base_pkgs[@]}"; do
      if [[ $item == "$pkg" ]]; then
        present=1
        break
      fi
    done
    if (( present == 0 )); then
      fail "base-packages 缺少安装后系统必需项: $pkg"
    fi
  done

  # 路线 C 不再依赖 snap：两层都不得出现 snap 生态包。
  for pkg in "${inst_pkgs[@]}" "${base_pkgs[@]}"; do
    case $pkg in
      snapd|snap-confine|snapd-desktop-integration)
        fail "snap 生态包 '$pkg' 出现在安装层/目标层清单（路线 C 已弃用 snap）"
        ;;
    esac
  done
  # 目标系统仍须禁止 snapd：两处口径同时成立才算分层正确。
  if ! grep -qx 'snapd' <(list_tokens "$CONFIG_DIR/package-remove.txt"); then
    fail "package-remove 缺少 snapd：目标系统必须禁止 snapd（FP-01）"
  fi
  overlap=$(comm -12 <(printf '%s\n' "${inst_pkgs[@]}" | sort -u) <(printf '%s\n' "${base_pkgs[@]}" | sort -u))
  if [[ -n $overlap ]]; then
    info "installer/base 交集: $(printf '%s' "$overlap" | tr '\n' ' ')（允许，snap 生态除外）"
  fi

  # --- 自研安装器启动链（路线 C）：脚本 + systemd 单元 ---
  for f in "$installer" "$unit"; do
    if [[ ! -f $f ]]; then
      fail "安装器启动链缺少文件: $f"
    fi
  done
  if [[ -f $installer ]]; then
    if [[ $(head -n 1 "$installer") != "#!/bin/bash" ]]; then
      fail "installer.sh 首行必须为 #!/bin/bash（systemd 直接执行，不依赖 env 布局）"
    fi
    if ! grep -q '^CONF_LABEL="XBITSINSTALL"$' "$installer"; then
      fail "installer.sh 的配置盘卷标必须为 XBITSINSTALL"
    fi
    if ! grep -q '^SOURCE_SQUASHFS=/cdrom/casper/filesystem.squashfs$' "$installer"; then
      fail "installer.sh 必须从 /cdrom/casper/filesystem.squashfs 离线解包目标系统"
    fi
    if ! grep -q '^set -Eeuo pipefail$' "$installer"; then
      fail "installer.sh 必须启用 set -Eeuo pipefail（失败必须显式中止）"
    fi
    if ! grep -q 'unsquashfs -f -d "\$TARGET" "\$SOURCE_SQUASHFS"' "$installer"; then
      fail "installer.sh 必须用 unsquashfs 解包目标系统（离线安装）"
    fi
    # 内置 root：安装时不再询问用户名/密码，不创建普通用户。
    if grep -qE 'CFG_USERNAME|CFG_PASSWORD|ask_secret|useradd' "$installer"; then
      fail "installer.sh 仍包含账密提问/普通用户逻辑（应改为内置 root）"
    fi
    if ! grep -q '^ROOT_HASH_FILE=/etc/xbits/root-password-hash$' "$installer"; then
      fail "installer.sh 必须从 /etc/xbits/root-password-hash 读取 root 口令哈希"
    fi
    if ! grep -q 'chpasswd -e' "$installer"; then
      fail "installer.sh 必须用 chpasswd -e 设置 root 口令（哈希）"
    fi
    for needle in 'PermitRootLogin yes' 'PasswordAuthentication yes'; do
      if ! grep -qF "$needle" "$installer"; then
        fail "installer.sh 的 sshd 配置缺少 '$needle'（root 允许密码登录）"
      fi
    done
  fi
  # 构建期注入 root 口令哈希（仅哈希进入安装器层）。
  layer_script="$SCRIPT_DIR/build-installer-layer.sh"
  if [[ ! -f $layer_script ]]; then
    fail "缺少安装器层构建脚本: $layer_script"
  else
    for needle in 'ROOT_PASSWORD' '/etc/xbits/root-password-hash' 'openssl passwd -6'; do
      if ! grep -qF "$needle" "$layer_script"; then
        fail "build-installer-layer.sh 缺少 root 口令哈希处理: '$needle'"
      fi
    done
  fi
  if ! grep -qF 'ROOT_PASSWORD: ${{ secrets.ROOT_PASSWORD }}' \
    "$REPO_DIR/.github/workflows/os-base-iso.yml"; then
    fail "工作流缺少 ROOT_PASSWORD Secret 注入（build-iso / qemu-install-login）"
  fi
  root_pw_env_count=$(grep -cF 'ROOT_PASSWORD: ${{ secrets.ROOT_PASSWORD }}' \
    "$REPO_DIR/.github/workflows/os-base-iso.yml")
  if (( root_pw_env_count < 2 )); then
    fail "工作流必须在 build-iso 与 qemu-install-login 两个 job 注入 ROOT_PASSWORD（当前 $root_pw_env_count 处）"
  fi
  if [[ -f "$SCRIPT_DIR/qemu-install-login.sh" ]]; then
    if ! grep -q 'root@127.0.0.1' "$SCRIPT_DIR/qemu-install-login.sh"; then
      fail "qemu-install-login.sh 必须以 root 身份做登录验证"
    fi
    if ! grep -qF 'uid=0' "$SCRIPT_DIR/qemu-install-login.sh"; then
      fail "qemu-install-login.sh 必须断言登录 uid=0(root)"
    fi
    if grep -qE '^(username|password)=' "$SCRIPT_DIR/qemu-install-login.sh"; then
      fail "qemu-install-login.sh 的配置盘仍写入账密字段（应只含 disk/静态 IP）"
    fi
  fi
  if [[ -f $unit ]]; then
    for needle in 'ExecStart=/usr/lib/xbits/installer.sh' \
      'StandardInput=tty' 'TTYPath=/dev/ttyS0' 'WantedBy=multi-user.target'; do
      if ! grep -qF "$needle" "$unit"; then
        fail "xbits-installer.service 缺少 '$needle'"
      fi
    done
  fi
  # 配置盘卷标必须在安装器与 CI 安装登录脚本间一致。
  if [[ -f "$SCRIPT_DIR/qemu-install-login.sh" ]] \
    && ! grep -q 'XBITSINSTALL' "$SCRIPT_DIR/qemu-install-login.sh"; then
    fail "qemu-install-login.sh 未使用 XBITSINSTALL 配置盘（与 installer.sh 不一致）"
  fi
  info "安装器: installer.sh + xbits-installer.service（ttyS0，卷标 XBITSINSTALL）"

  # --- 目标层禁用清单（AUD-5）：与产物期共用，必须覆盖 snap 生态 ---
  if [[ ! -f $forbidden ]]; then
    fail "target-forbidden: 文件不存在 $forbidden"
  else
    local kind value extra fcount=0
    local has_snapd_pkg=0
    local line
    while IFS= read -r line || [[ -n $line ]]; do
      # 与其他清单一致：行内 `#` 之后为人读注释，解析前剥离。
      line=${line%%#*}
      line=${line%"${line##*[![:space:]]}"}
      [[ -z $line || $line == [[:space:]]* ]] && continue
      read -r kind value extra <<< "$line"
      if [[ -n ${extra:-} ]]; then
        fail "target-forbidden: 字段过多 '$line'"
        continue
      fi
      case $kind in
        pkg)
          [[ -n ${value:-} ]] || { fail "target-forbidden: pkg 行缺值"; continue; }
          [[ $value == "snapd" ]] && has_snapd_pkg=1
          ;;
        path)
          if [[ -z ${value:-} || ${value:0:1} != "/" ]]; then
            fail "target-forbidden: path 行必须以 / 开头（当前 '$line'）"
          fi
          ;;
        *)
          fail "target-forbidden: 未知类型 '$kind'（应为 pkg|path）"
          ;;
      esac
      fcount=$((fcount + 1))
    done < "$forbidden"
    if (( fcount == 0 )); then
      fail "target-forbidden: 清单为空"
    fi
    if (( has_snapd_pkg == 0 )); then
      fail "target-forbidden: 缺少 pkg snapd（FP-01 目标层禁止 snapd）"
    fi
    for p in /snap /var/lib/snapd /usr/lib/snapd; do
      if ! grep -qE "^path[[:space:]]+${p}([[:space:]]|$)" "$forbidden"; then
        fail "target-forbidden: 缺少路径 $p"
      fi
    done
    info "target-forbidden: $fcount 项（含 snapd 包与 snap 路径）"
  fi
}

check_preinstall_and_selftest() {
  local pre="$PROJECT_DIR/preinstall"
  local src="$PROJECT_DIR/selftest/xdp_min.c"
  local selftest_script="$PROJECT_DIR/selftest/ebpf-selftest.sh"
  local installer="$CONFIG_DIR/installer.sh"
  local layer_script="$SCRIPT_DIR/build-installer-layer.sh"
  local build_iso="$SCRIPT_DIR/build-iso.sh"
  local verify_iso="$SCRIPT_DIR/verify-iso.sh"
  local qemu="$SCRIPT_DIR/qemu-install-login.sh"
  local resolve_script="$SCRIPT_DIR/resolve-preinstall-deps.sh"
  local negative_script="$SCRIPT_DIR/negative-preinstall-test.sh"
  local files_dir="$PROJECT_DIR/preinstall-files"
  local prepare_files_script="$SCRIPT_DIR/prepare-preinstall-files.sh"
  local verify_files_script="$SCRIPT_DIR/verify-preinstall-files.sh"
  local negative_files_script="$SCRIPT_DIR/negative-preinstall-files-test.sh"
  local workflow="$REPO_DIR/.github/workflows/os-base-iso.yml"
  local deb count=0
  local -a install_order=()

  [[ -d $pre ]] || fail "缺少预装包目录: build/preinstall"
  [[ -f "$pre/README.md" ]] || fail "缺少预装包说明: build/preinstall/README.md"
  if compgen -G "$pre/*.deb" >/dev/null; then
    for deb in "$pre"/*.deb; do
      [[ -f $deb ]] || continue
      if ! dpkg-deb --info "$deb" >/dev/null 2>&1; then
        fail "预装 deb 格式非法: $deb"
      fi
      count=$((count + 1))
    done
    info "preinstall: $count 个已提交 deb（dpkg-deb 格式校验通过）"
  else
    info "preinstall: 仓库内暂无 deb（CI 会生成合成测试 deb）"
  fi

  [[ -d $files_dir ]] || fail "缺少预装文件目录: build/preinstall-files"
  [[ -f "$files_dir/README.md" ]] || fail "缺少预装文件说明: build/preinstall-files/README.md"
  if [[ -e "$files_dir/.gitignore" ]]; then
    fail "preinstall-files 不得使用 .gitignore 忽略二进制/库文件"
  fi

  [[ -f $src ]] || fail "缺少 XDP 自测源码: build/selftest/xdp_min.c"
  if ! grep -q 'SEC("xdp")' "$src"; then
    fail "xdp_min.c 缺少 SEC(\"xdp\") 程序入口"
  fi
  [[ -f $selftest_script ]] || fail "缺少目标侧自测脚本: build/selftest/ebpf-selftest.sh"
  for needle in 'bpftool prog load' 'xdpgeneric' 'XDP_NATIVE_VETH_OK' \
    'XDP_NATIVE_VETH_DETACH_OK' 'EBPF_SELFTEST_OK'; do
    if ! grep -qF "$needle" "$selftest_script"; then
      fail "ebpf-selftest.sh 缺少 '$needle'"
    fi
  done
  if ! grep -qx 'linux-tools-generic' <(list_tokens "$CONFIG_DIR/base-packages.txt"); then
    fail "base-packages 缺少 linux-tools-generic（noble 的 bpftool 提供方）"
  fi

  for needle in 'dpkg -i' 'install_preinstall_debs' 'install_preinstall_files' \
    'verify_target_forbidden' 'preinstall-deps' 'preinstall-files' \
    'TARGET_VERIFY_LIST' 'PREINSTALL_FILES_VERIFY' 'run_ldconfig' 'ld.so.conf.d' 'SHA256SUMS'; do
    if ! grep -qF "$needle" "$installer"; then
      fail "installer.sh 缺少预装/复验逻辑: '$needle'"
    fi
  done
  if grep -qE -- '--force-depends|--force-yes|--allow-unauthenticated' "$installer"; then
    fail "installer.sh 使用了依赖/签名强制选项（禁止绕过）"
  fi
  # 安装顺序：预装文件 -> 预装 deb -> ldconfig -> target-forbidden 复验。
  mapfile -t install_order < <(
    grep -nE '^  (install_preinstall_files|install_preinstall_debs|run_ldconfig|install_docker_bundle|verify_target_forbidden)$' \
      "$installer" | sed 's/^[0-9]*:[[:space:]]*//'
  )
  if [[ ${install_order[*]} != "install_preinstall_files install_preinstall_debs run_ldconfig install_docker_bundle verify_target_forbidden" ]]; then
    fail "installer.sh 安装顺序错误: ${install_order[*]}"
  fi
  for needle in '/usr/lib/xbits/verify-target-clean.sh' '/usr/lib/xbits/target-forbidden.txt' \
    '/usr/lib/xbits/verify-preinstall-files.sh'; do
    if ! grep -qF "$needle" "$layer_script"; then
      fail "build-installer-layer.sh 未携带安装期校验文件: '$needle'"
    fi
  done

  for needle in 'resolve-preinstall-deps.sh' 'preinstall-deps' 'SHA256SUMS' \
    'prepare-preinstall-files.sh' 'preinstall-files' \
    'usr/lib/xbits/selftest/xdp_min.o'; do
    if ! grep -qF "$needle" "$build_iso"; then
      fail "build-iso.sh 缺少 '$needle'"
    fi
  done
  [[ -f "$SCRIPT_DIR/build-ebpf-selftest.sh" ]] || fail "缺少 build-ebpf-selftest.sh"

  [[ -f $resolve_script ]] || fail "缺少 resolve-preinstall-deps.sh"
  for needle in 'apt-get' '--print-uris' '--install-recommends' 'dpkg-scanpackages' \
    'MANIFEST.txt' 'FORBIDDEN_LIST'; do
    if ! grep -qF -- "$needle" "$resolve_script"; then
      fail "resolve-preinstall-deps.sh 缺少 '$needle'"
    fi
  done
  [[ -f $negative_script ]] || fail "缺少 negative-preinstall-test.sh"
  [[ -f $prepare_files_script ]] || fail "缺少 prepare-preinstall-files.sh"
  [[ -f $verify_files_script ]] || fail "缺少 verify-preinstall-files.sh"
  [[ -f $negative_files_script ]] || fail "缺少 negative-preinstall-files-test.sh"
  for needle in 'SHA256SUMS' 'SYMLINKS.txt' 'MODES.txt' 'realpath' 'safe_rel' \
    'manifest_files' '预装文件集合'; do
    if ! grep -qF "$needle" "$verify_files_script"; then
      fail "verify-preinstall-files.sh 缺少 '$needle'"
    fi
  done
  if ! grep -qF 'symlink_to_nonfile' "$negative_files_script"; then
    fail "negative-preinstall-files-test.sh 缺少链接目标非预装文件用例"
  fi

  for needle in 'preinstall-deps' '集合与 SHA256SUMS' 'MANIFEST.txt' \
    'verify-target-clean.sh' 'preinstall-files' 'verify-preinstall-files.sh'; do
    if ! grep -qF "$needle" "$verify_iso"; then
      fail "verify-iso.sh 缺少 '$needle'"
    fi
  done

  for needle in 'xbits-preinstall-selftest' 'preinstall deps' 'hello' 'xxd' \
    'target-forbidden 复验通过' 'XDP_NATIVE_VETH_DETACH_OK' 'ebpf-selftest.log' \
    '/opt/xbits/selftest' 'PREINSTALL_FILE_EXEC_OK' 'ldconfig -p' 'sha256sum'; do
    if ! grep -qF -- "$needle" "$qemu"; then
      fail "qemu-install-login.sh 缺少 '$needle'"
    fi
  done

  if ! grep -qF 'negative-preinstall-test.sh' "$workflow"; then
    fail "工作流缺少缺依赖负向测试步骤"
  fi
  if ! grep -qF 'negative-preinstall-files-test.sh' "$workflow"; then
    fail "工作流缺少预装文件校验负向测试步骤"
  fi
  if ! grep -qF 'Depends: hello' "$workflow" || ! grep -qF 'Recommends: xxd' "$workflow"; then
    fail "工作流合成 deb 未覆盖 Depends/Recommends 依赖解析"
  fi
  if ! grep -qF 'dpkg-dev' "$workflow"; then
    fail "工作流构建依赖缺少 dpkg-dev（dpkg-scanpackages）"
  fi
  if ! grep -qF 'cp /bin/true' "$workflow" || ! grep -qF 'gcc -shared' "$workflow"; then
    fail "工作流缺少合成预装文件资产（可执行 + 最小 .so）"
  fi
  info "preinstall/eBPF/firmware: 依赖解析、离线模拟、负向测试、复验、预装文件与 veth native 断言齐备"
}

check_docker_channel() {
  local images_dir="$PROJECT_DIR/docker_images"
  local pkg_file="$CONFIG_DIR/docker-packages.txt"
  local unit="$CONFIG_DIR/xbits-docker-import.service"
  local script="$CONFIG_DIR/docker-import.sh"
  local installer="$CONFIG_DIR/installer.sh"
  local build_iso="$SCRIPT_DIR/build-iso.sh"
  local verify_iso="$SCRIPT_DIR/verify-iso.sh"
  local qemu="$SCRIPT_DIR/qemu-install-login.sh"
  local workflow="$REPO_DIR/.github/workflows/os-base-iso.yml"
  local line count=0 has_compose=0 MARKER_LINE="" RM_LINE=""

  [[ -d $images_dir ]] || fail "缺少 Docker 镜像目录: build/docker_images"
  [[ -f "$images_dir/README.md" ]] || fail "缺少 Docker 镜像目录说明"
  if [[ -e "$images_dir/.gitignore" ]]; then
    fail "docker_images 不得用 .gitignore 忽略镜像 tar"
  fi
  for line in "$images_dir"/*.tar; do
    [[ -f $line ]] || continue
    count=$((count + 1))
  done
  [[ -f "$images_dir/docker-compose.yaml" ]] && has_compose=1
  if (( count == 0 && has_compose == 1 )); then
    fail "docker_images 有 compose 但没有 tar 镜像包"
  fi
  if (( count > 0 && has_compose == 0 )); then
    fail "docker_images 有 tar 但缺少 docker-compose.yaml"
  fi
  info "docker_images: ${count} 个仓库内 tar（CI 会额外生成合成镜像）"

  [[ -f $pkg_file ]] || fail "缺少 docker-packages.txt"
  for line in docker-ce docker-ce-cli containerd.io docker-compose-plugin; do
    if ! grep -qE "^${line}=" "$pkg_file"; then
      fail "docker-packages.txt 缺少钉死版本: $line"
    fi
  done
  if ! grep -qE '~ubuntu\.24\.04~noble' "$pkg_file"; then
    fail "docker-packages.txt 版本未钉到 noble（~ubuntu.24.04~noble）"
  fi

  [[ -f $unit ]] || fail "缺少 xbits-docker-import.service"
  for needle in 'After=docker.service' \
    'ConditionPathExists=/var/lib/xbits/docker-bundle/docker-compose.yaml' \
    'ConditionPathExists=!/var/lib/xbits/docker-import.done' \
    'ExecStart=/usr/lib/xbits/docker-import.sh' 'WantedBy=multi-user.target'; do
    if ! grep -qF -- "$needle" "$unit"; then
      fail "xbits-docker-import.service 缺少 '$needle'"
    fi
  done
  [[ -f $script ]] || fail "缺少 docker-import.sh"
  for needle in 'docker info' 'docker load -i' 'docker-compose.yaml' \
    '/var/lib/xbits/docker-import.done' 'SHA256SUMS' 'sha256sum -c' \
    'docker images --format' 'touch "$MARKER"' 'rm -f --'; do
    if ! grep -qF -- "$needle" "$script"; then
      fail "docker-import.sh 缺少 '$needle'"
    fi
  done
  # P2：marker 必须在删除 tar 之前写入（失败可重试）。
  MARKER_LINE=$(grep -n 'touch "\$MARKER"' "$script" | head -1 | cut -d: -f1)
  RM_LINE=$(grep -n 'rm -f -- "\$tar"' "$script" | head -1 | cut -d: -f1)
  if [[ -z $MARKER_LINE || -z $RM_LINE ]] || (( MARKER_LINE >= RM_LINE )); then
    fail "docker-import.sh 顺序错误：必须先写 marker 再删除 tar（marker=$MARKER_LINE rm=$RM_LINE）"
  fi
  if grep -qF 'docker compose up' "$script"; then
    fail "docker-import.sh 不得执行 docker compose up（只 load 镜像）"
  fi

  for needle in 'install_docker_bundle' '/var/lib/xbits/docker-bundle' '/cdrom/docker_images'; do
    if ! grep -qF -- "$needle" "$installer"; then
      fail "installer.sh 缺少 Docker bundle 复制逻辑: '$needle'"
    fi
  done
  if grep -qF 'docker load' "$installer"; then
    fail "安装器不得执行 docker load（首启服务负责）"
  fi

  for needle in 'download.docker.com/linux/ubuntu' \
    '9DC858229FC7DD38854AE2D88D81803C0EBFCD88' 'docker-packages.txt' \
    'docker_images' 'xbits-docker-import.service' 'docker-import.sh' \
    'sha256sum docker-compose.yaml'; do
    if ! grep -qF -- "$needle" "$build_iso"; then
      fail "build-iso.sh 缺少 Docker 构建/打包逻辑: '$needle'"
    fi
  done

  for needle in 'docker_images' 'docker-import' 'docker.service' \
    'SHA256SUMS' 'sha256sum -c' 'DOCKER_MANIFEST_NAMES'; do
    if ! grep -qF -- "$needle" "$verify_iso"; then
      fail "verify-iso.sh 缺少 Docker 产物断言: '$needle'"
    fi
  done
  for needle in 'DOCKER_LINES' 'tar_count=0' 'xbits-docker-selftest' 'docker-import.done'; do
    if ! grep -qF -- "$needle" "$qemu"; then
      fail "qemu-install-login.sh 缺少 Docker 首启断言: '$needle'"
    fi
  done
  if ! grep -qF 'docker build -t' "$workflow" || ! grep -qF 'docker save' "$workflow"; then
    fail "工作流缺少合成 Docker 镜像生成步骤"
  fi
  if ! grep -qF 'negative-docker-import-test.sh' "$workflow"; then
    fail "工作流缺少 Docker 导入失败保留 tar 的负向测试"
  fi
  [[ -f "$SCRIPT_DIR/negative-docker-import-test.sh" ]] \
    || fail "缺少 negative-docker-import-test.sh"
  if ! grep -qF 'gnupg' "$workflow"; then
    fail "工作流构建依赖缺少 gnupg（Docker key 验签）"
  fi

  if ! grep -qE '^keep[[:space:]]+br_netfilter' "$CONFIG_DIR/kernel-modules.txt"; then
    fail "kernel-modules 缺少 keep br_netfilter（Docker 网络）"
  fi
  if ! grep -q 'CONFIG_BRIDGE_NETFILTER' "$CONFIG_DIR/kernel-capabilities.tsv"; then
    fail "kernel-capabilities.tsv 缺少 CONFIG_BRIDGE_NETFILTER"
  fi
  info "Docker: 官方仓库/GPG 指纹/钉死版本/首启导入/清理与断言齐备"
}

check_arks_channel() {
  local unit="$CONFIG_DIR/xbits-arks.service"
  local build_iso="$SCRIPT_DIR/build-iso.sh"
  local preinstall="$PROJECT_DIR/preinstall-files/opt/xbits/arks"
  local target_path="/opt/xbits/arks"

  # arks 预装文件必须位于 opt/xbits/arks（按根镜像映射 → 目标 /opt/xbits/arks），
  # 并且与 unit 的 ExecStart 路径一致；否则配置生效后会找不到二进制。
  [[ -f $preinstall ]] || fail "缺少预装 arks 二进制: build/preinstall-files/opt/xbits/arks"
  if [[ -e "$PROJECT_DIR/preinstall-files/arks" ]]; then
    fail "arks 不得放在预装根（会安装到 /arks），必须放 opt/xbits/arks"
  fi
  # 索引/实际权限必须带可执行位（业务自启动需要）。
  if [[ "$(stat -c '%a' "$preinstall")" != "755"* ]]; then
    fail "arks 缺少可执行权限（需 755，业务自启动需要）: $preinstall"
  fi
  info "arks: 预装二进制位于 opt/xbits/arks 且可执行"

  [[ -f $unit ]] || fail "缺少 arks 自启动服务: build/config/xbits-arks.service"
  # ExecStart 必须整行指向 /opt/xbits/arks（不接受仅注释命中路径）。
  if ! grep -qE "^ExecStart=.*exec $target_path" "$unit"; then
    fail "xbits-arks.service 的 ExecStart 未整行指向 $target_path"
  fi
  for needle in 'ConditionPathExists=/etc/default/arks' \
    'EnvironmentFile=-/etc/default/arks' 'ARKS_ARGS' 'WantedBy=multi-user.target'; do
    if ! grep -qF "$needle" "$unit"; then
      fail "xbits-arks.service 缺少 '$needle'"
    fi
  done
  if grep -q '^ExecLet=' "$unit"; then
    fail "xbits-arks.service 含无效指令 ExecLet（应为 ExecStart）"
  fi

  # build-iso 必须写入 arks 服务到目标层并启用
  if ! grep -q 'xbits-arks.service' "$build_iso"; then
    fail "build-iso.sh 未写入 arks 自启动服务到目标层"
  fi
  if ! grep -q 'multi-user.target.wants/xbits-arks.service' "$build_iso"; then
    fail "build-iso.sh 未启用 arks 服务（multi-user.target.wants 链接缺失）"
  fi
  info "arks: 自启动服务、路径一致性与目标层写入断言齐备"
}

check_scripts() {
  local script hit pattern rc scan_tmp scan_file
  local -a scan_files=()
  scan_tmp=$(mktemp)

  for script in "$SCRIPT_DIR"/*.sh; do
    if [[ ! -f $script ]]; then
      continue
    fi
    if [[ $(head -n 1 "$script") != "#!/usr/bin/env bash" ]]; then
      fail "脚本缺少 bash shebang: $script"
    fi
  done

  # 扫描范围：scripts 目录 + config 目录下的安装器脚本 + CI 工作流
  # （工作流 run 块同样是绕过入口）。排除本检查器自身：它必须包含这些模式字符串
  # 才能扫描它们。
  for scan_file in "$SCRIPT_DIR"/*.sh "$CONFIG_DIR"/*.sh \
    "$REPO_DIR"/.github/workflows/*.yml "$REPO_DIR"/.github/workflows/*.yaml; do
    if [[ ! -f $scan_file || $scan_file == "$SCRIPT_DIR/check-config.sh" ]]; then
      continue
    fi
    scan_files+=("$scan_file")
  done
  if (( ${#scan_files[@]} == 0 )); then
    fail "禁用模式扫描目标为空"
    rm -f "$scan_tmp"
    return 0
  fi

  # 禁用模式：掩盖失败、跳过检查、放宽校验的做法。
  # 用 -e 传入模式，避免以 -- 开头的模式被 grep 当作选项而静默失效。
  for pattern in '\|\| true' 'set \+e' 'shellcheck disable' '--allow-unauthenticated' '--force-yes'; do
    rc=0
    grep -InE -e "$pattern" "${scan_files[@]}" > "$scan_tmp" || rc=$?
    if (( rc == 0 )); then
      while IFS= read -r hit; do
        fail "命中禁用模式 '$pattern'（$hit）"
      done < "$scan_tmp"
    elif (( rc != 1 )); then
      # grep 退出码 2 等代表扫描本身出错，此时无法证明清单干净，必须失败而不是放过。
      fail "禁用模式扫描出错（grep 退出码 $rc），无法确认 '$pattern' 不存在"
    fi
  done
  rm -f "$scan_tmp"

  if [[ ! -f "$REPO_DIR/.github/workflows/os-base-iso.yml" ]]; then
    fail "缺少构建工作流: .github/workflows/os-base-iso.yml"
  fi
  info "scripts: shebang、禁用模式（scripts + .github/workflows）、工作流存在性"
}

check_profile
check_package_lists
check_service_list
check_kernel_capabilities
check_kernel_modules
check_listen_ports
check_file_endings
check_installer_layer
check_preinstall_and_selftest
check_docker_channel
check_arks_channel
check_scripts

if (( FAILURES > 0 )); then
  printf '\n%d 项校验失败\n' "$FAILURES" >&2
  exit 1
fi
printf '\n全部配置校验通过\n'
