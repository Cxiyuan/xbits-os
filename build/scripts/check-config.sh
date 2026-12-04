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
  local release codename arch label max_bytes
  release=$(profile_get "$PROFILE_FILE" UBUNTU_RELEASE) || return 0
  codename=$(profile_get "$PROFILE_FILE" UBUNTU_CODENAME) || return 0
  arch=$(profile_get "$PROFILE_FILE" UBUNTU_ARCH) || return 0
  label=$(profile_get "$PROFILE_FILE" ISO_LABEL) || return 0
  max_bytes=$(profile_get "$PROFILE_FILE" ISO_MAX_BYTES) || return 0

  if [[ $release != "26.04" ]]; then
    fail "profile: 目标版本必须为 26.04，当前 '$release'"
  fi
  if [[ $codename != "resolute" ]]; then
    fail "profile: 目标代号必须为 resolute，当前 '$codename'"
  fi
  if [[ $arch != "amd64" ]]; then
    fail "profile: 目标架构必须为 amd64，当前 '$arch'"
  fi
  if [[ ! $label =~ ^[A-Z0-9_]{1,32}$ ]]; then
    fail "profile: ISO 卷标必须为 1-32 位大写字母/数字/下划线，当前 '$label'"
  fi
  if [[ $max_bytes != "1610612736" ]]; then
    fail "profile: ISO 体积上限必须为 1.5 GiB (1610612736 字节)，当前 '$max_bytes'"
  fi
  info "profile: $release/$codename/$arch，体积上限 $max_bytes 字节"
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
  for file in "$CONFIG_DIR"/*.txt "$CONFIG_DIR"/*.tsv "$CONFIG_DIR"/*.conf "$CONFIG_DIR"/*.yaml; do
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
  local snap_list="$CONFIG_DIR/installer-snaps.txt"
  local pkg_list="$CONFIG_DIR/installer-packages.txt"
  local autoinstall="$CONFIG_DIR/autoinstall.yaml"
  local layerfs cmdline base_pkgs=() inst_pkgs=() pkg overlap
  local line line_no=0 field_count name id revision size sha3 url extra
  local -A snap_names=()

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

  # --- 安装器 deb 包清单 ---
  validate_tokens "$pkg_list" "installer-packages"
  mapfile -t inst_pkgs < <(list_tokens "$pkg_list")
  mapfile -t base_pkgs < <(list_tokens "$CONFIG_DIR/base-packages.txt")
  # 层间允许少量合法重叠（如 efibootmgr/grub2-common 两层都要用），但真正的红线是：
  # snap 生态只能出现在 live 层，绝不能进目标层清单。
  overlap=$(comm -12 <(printf '%s\n' "${inst_pkgs[@]}" | sort -u) <(printf '%s\n' "${base_pkgs[@]}" | sort -u))
  if [[ -n $overlap ]]; then
    while IFS= read -r pkg; do
      [[ -z $pkg ]] && continue
      case $pkg in
        snapd|snap-confine|snapd-desktop-integration)
          fail "snap 生态包 '$pkg' 出现在 base-packages（目标层），违反 FP-01"
          ;;
      esac
    done <<< "$overlap"
    info "installer/base 交集: $(printf '%s' "$overlap" | tr '\n' ' ')（允许，snap 生态除外）"
  fi
  local has_snapd=0
  for pkg in "${inst_pkgs[@]}"; do
    if [[ $pkg == "snapd" ]]; then
      has_snapd=1
    fi
  done
  if (( has_snapd == 0 )); then
    fail "installer-packages 缺少 snapd（Subiquity 26.04 依赖 snapd 运行）"
  fi
  # 目标层不得出现 snap 生态包（无论是否在 package-remove 中）。
  for pkg in "${base_pkgs[@]}"; do
    case $pkg in
      snapd|snap-confine|snapd-desktop-integration)
        fail "base-packages 含 snap 生态包 '$pkg'，违反 FP-01（目标层禁止 snap）"
        ;;
    esac
  done
  # 目标系统仍须禁止 snapd：两处口径同时成立才算分层正确。
  if ! grep -qx 'snapd' <(list_tokens "$CONFIG_DIR/package-remove.txt"); then
    fail "package-remove 缺少 snapd：目标系统必须禁止 snapd（FP-01）"
  fi

  # --- snap 清单：6 个 TAB 字段、固定修订、摘要校验 ---
  if [[ ! -f $snap_list ]]; then
    fail "installer-snaps: 文件不存在 $snap_list"
    return 0
  fi
  while IFS= read -r line || [[ -n $line ]]; do
    line_no=$((line_no + 1))
    [[ -z $line || ${line:0:1} == "#" ]] && continue
    field_count=$(awk -F'\t' '{ print NF }' <<< "$line")
    if [[ $field_count -ne 6 ]]; then
      fail "installer-snaps:$line_no 列数为 $field_count，应为 6（TAB 分隔：name id revision size sha3-384 url）"
      continue
    fi
    IFS=$'\t' read -r name id revision size sha3 url extra <<< "$line"
    if [[ -n ${extra:-} ]]; then
      fail "installer-snaps:$line_no 存在多余字段"
      continue
    fi
    if [[ -z $name || -z $id || -z $revision || -z $size || -z $sha3 || -z $url ]]; then
      fail "installer-snaps:$line_no 字段为空（name/id/revision/size/sha3-384/url 均必填）"
      continue
    fi
    if [[ ! $name =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
      fail "installer-snaps:$line_no 非法 snap 名 '$name'"
    fi
    if [[ ! $id =~ ^[A-Za-z0-9]{32}$ ]]; then
      fail "installer-snaps:$line_no 非法 snap-id '$id'"
    fi
    if [[ ! $revision =~ ^[0-9]+$ ]]; then
      fail "installer-snaps:$line_no 非法修订号 '$revision'（必须钉死）"
    fi
    if [[ ! $size =~ ^[0-9]+$ ]]; then
      fail "installer-snaps:$line_no 非法大小 '$size'"
    elif (( 10#$size <= 0 )); then
      fail "installer-snaps:$line_no 大小必须大于 0（当前 '$size'）"
    fi
    if [[ ! $sha3 =~ ^[0-9a-f]{96}$ ]]; then
      fail "installer-snaps:$line_no 非法 sha3-384 摘要（应为 96 位小写十六进制）"
    fi
    if [[ $url != https://api.snapcraft.io/api/v1/snaps/download/*.snap ]]; then
      fail "installer-snaps:$line_no 非法下载地址 '$url'"
    fi
    if [[ -n ${snap_names[$name]:-} ]]; then
      fail "installer-snaps:$line_no 重复 snap 名 '$name'"
    fi
    snap_names[$name]=1
  done < "$snap_list"

  for name in core24 snapd subiquity; do
    if [[ -z ${snap_names[$name]:-} ]]; then
      fail "installer-snaps 缺少必需组件: $name"
    fi
  done
  info "installer-snaps: ${#snap_names[@]} 个组件（core24/snapd/subiquity 齐全）"

  # --- autoinstall：版本、交互式账号、禁止固化口令 ---
  if [[ ! -f $autoinstall ]]; then
    fail "autoinstall: 文件不存在 $autoinstall"
  else
    if ! grep -qE '^[[:space:]]*version:[[:space:]]*1[[:space:]]*$' "$autoinstall"; then
      fail "autoinstall: 缺少 version: 1"
    fi
    if ! grep -qE '^[[:space:]]*-[[:space:]]*identity[[:space:]]*$' "$autoinstall"; then
      fail "autoinstall: 必须用 interactive-sections 让操作员设置管理账号（禁止预置账号）"
    fi
    if grep -qE '^[[:space:]]*password:' "$autoinstall"; then
      fail "autoinstall: 检测到 password 字段，禁止在镜像中固化口令（FP-12）"
    fi
  fi
  info "autoinstall: version 1，identity 交互式，无固化口令"

  # --- 安装器启动链（AUD-1）：脚本 + systemd 单元必须存在且被层构建脚本引用 ---
  local bootstrap="$CONFIG_DIR/installer-bootstrap.sh"
  local unit_boot="$CONFIG_DIR/xbits-installer-bootstrap.service"
  local unit_sub="$CONFIG_DIR/xbits-subiquity.service"
  local dropin="$CONFIG_DIR/snap.subiquity.subiquity-service.override.conf"
  for f in "$bootstrap" "$unit_boot" "$unit_sub" "$dropin"; do
    if [[ ! -f $f ]]; then
      fail "安装器启动链缺少文件: $f"
    fi
  done
  if [[ -f $bootstrap ]] && [[ $(head -n 1 "$bootstrap") != "#!/bin/bash" ]]; then
    # 启动脚本在 live 环境由 systemd 直接执行，用 /bin/bash shebang（不依赖 /usr/bin/env 布局）。
    fail "installer-bootstrap.sh 首行必须为 #!/bin/bash（当前 '$(head -n 1 "$bootstrap")'）"
  fi
  if [[ -f $unit_boot ]] && ! grep -q 'ExecStart=/usr/lib/xbits/installer-bootstrap.sh' "$unit_boot"; then
    fail "xbits-installer-bootstrap.service 未指向 /usr/lib/xbits/installer-bootstrap.sh"
  fi
  if [[ -f $unit_sub ]] && ! grep -qE 'systemctl[^#]*start snap\.subiquity\.subiquity-service\.service' "$unit_sub"; then
    fail "xbits-subiquity.service 未启动 snapd 单元 snap.subiquity.subiquity-service.service"
  fi
  if [[ -f $dropin ]] && ! grep -qE '^ExecStart=/usr/bin/snap run subiquity\.subiquity-service ttyS0$' "$dropin"; then
    fail "drop-in 未把 subiquity-service 经 snap run 指向 ttyS0"
  fi
  info "安装器启动链: bootstrap 脚本 + daemon 单元 drop-in 齐全"

  # --- 目标层禁用清单（AUD-5）：与产物期共用，必须覆盖 snap 生态 ---
  local forbidden="$CONFIG_DIR/target-forbidden.txt"
  if [[ ! -f $forbidden ]]; then
    fail "target-forbidden: 文件不存在 $forbidden"
  else
    local kind value extra fcount=0
    local has_snapd_pkg=0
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

  # 扫描范围：scripts 目录下的全部 shell 脚本 + CI 工作流（工作流 run 块同样是绕过入口）。
  # 排除本检查器自身：它必须包含这些模式字符串才能扫描它们。
  for scan_file in "$SCRIPT_DIR"/*.sh "$REPO_DIR"/.github/workflows/*.yml "$REPO_DIR"/.github/workflows/*.yaml; do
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
check_scripts

if (( FAILURES > 0 )); then
  printf '\n%d 项校验失败\n' "$FAILURES" >&2
  exit 1
fi
printf '\n全部配置校验通过\n'
