#!/usr/bin/env bash
# QEMU 安装与首次登录验证（FP-19，路线 C 自研安装器）。
#
# 流程：
#   1) 生成配置盘：卷标 XBITSINSTALL，内含 install.conf（磁盘/主机名/账号/静态网络）。
#      CI 无人值守，安装器按卷标找到该盘并直接读取配置，跳过行式问答。
#      配置盘只存在于临时 VM，口令不写入仓库，也不进 ISO。
#   2) 启动 ISO 安装到 virtio 磁盘；等串口出现「安装完成」或 [installer] ERROR。
#   3) 从安装后的磁盘引导（UEFI），通过 QEMU user-net hostfwd 登录 SSH，
#      校验：无失败服务、仅监听 22、无 snapd、根为 LVM ext4、ESP 与 GRUB 产物齐全、
#      静态 IP 生效、initramfs 含 dm-mod。
#
# 环境事实：托管 runner 无 KVM，用 -accel tcg；TCG 下安装很慢，超时按环境限制记录，
#           不伪造通过，失败报告附带串口尾部证据。
#
# 用法：qemu-install-login.sh --iso FILE --out-dir DIR [--timeout SEC]
# 产物：install-config.img、install-serial.log、login-serial.log、
#       login-evidence.txt、qemu-install-login.txt
# 失败即非零退出。本地禁止运行。
set -Eeuo pipefail

ISO_PATH=""
OUT_DIR=""
TIMEOUT=5400

# 配置盘卷标：installer.sh 的 CONF_LABEL 必须与之相同（check-config.sh 校验一致性）。
CONF_LABEL="XBITSINSTALL"
# 固定网卡 MAC：安装阶段与安装后引导阶段必须一致，安装器按 MAC 写 netplan；
# 不固定时 QEMU 每次进程启动随机生成 MAC，安装后系统将匹配不到网卡。
NIC_MAC="52:54:00:12:34:56"

log() {
  printf '[qemu-install] %s\n' "$*" >&2
}

die() {
  printf '[qemu-install] ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat >&2 <<'EOF'
用法: qemu-install-login.sh --iso FILE --out-dir DIR [--timeout SEC]
EOF
}

while (( $# > 0 )); do
  case $1 in
    --iso)
      ISO_PATH=${2:-}
      shift 2
      ;;
    --out-dir)
      OUT_DIR=${2:-}
      shift 2
      ;;
    --timeout)
      TIMEOUT=${2:-}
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

[[ -n $ISO_PATH && -n $OUT_DIR ]] || { usage; die "--iso 与 --out-dir 必填"; }
[[ -f $ISO_PATH ]] || die "ISO 不存在: $ISO_PATH"
[[ $TIMEOUT =~ ^[0-9]+$ ]] || die "非法超时: $TIMEOUT"
mkdir -p "$OUT_DIR"

for cmd in qemu-system-x86_64 qemu-img sshpass openssl mkfs.ext4; do
  command -v "$cmd" >/dev/null 2>&1 || die "缺少命令: $cmd"
done

OVMF_CODE=""
OVMF_VARS=""
for pair in \
  "/usr/share/OVMF/OVMF_CODE_4M.fd:/usr/share/OVMF/OVMF_VARS_4M.fd" \
  "/usr/share/OVMF/OVMF_CODE.fd:/usr/share/OVMF/OVMF_VARS.fd"; do
  code=${pair%%:*}
  vars=${pair#*:}
  if [[ -f $code && -f $vars ]]; then
    OVMF_CODE=$code
    OVMF_VARS=$vars
    break
  fi
done
[[ -n $OVMF_CODE ]] || die "未找到 OVMF CODE/VARS 固件；无法做 UEFI 安装验证"

ACCEL="tcg"
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
  ACCEL="kvm"
fi

DISK="$OUT_DIR/install-disk.img"
CFG_IMG="$OUT_DIR/install-config.img"
INSTALL_LOG="$OUT_DIR/install-serial.log"
LOGIN_LOG="$OUT_DIR/login-serial.log"
REPORT="$OUT_DIR/qemu-install-login.txt"
EVIDENCE="$OUT_DIR/login-evidence.txt"
rm -f "$DISK" "$CFG_IMG" "$INSTALL_LOG" "$LOGIN_LOG" "$REPORT" "$EVIDENCE"

qemu-img create -f qcow2 "$DISK" 20G >/dev/null

# --- 生成配置盘（卷标 XBITSINSTALL） ---
# 用 ext4 而不是 vfat：FAT 卷标上限 11 字符，无法容纳 XBITSINSTALL；
# ext4 卷标上限 16 字符，blkid -L 同样可查。mkfs.ext4 -d 直接填充目录，
# 无需 root 挂载即可生成镜像。
PW_PLAIN=$(openssl rand -hex 10)   # 20 位十六进制，避免配置解析与 shell 元字符问题
[[ -n $PW_PLAIN ]] || die "口令生成失败"

CFG_DIR="$OUT_DIR/install-config"
rm -rf "$CFG_DIR"
mkdir -p "$CFG_DIR"
cat > "$CFG_DIR/install.conf" <<EOF
# Xbits 安装器无人值守配置（仅存在于临时 VM，不进仓库与 ISO）
disk=/dev/vda
hostname=xbits-ci
username=xbits
password=$PW_PLAIN
ip=10.0.2.15/24
gateway=10.0.2.2
dns=10.0.2.3
EOF
mkfs.ext4 -q -L "$CONF_LABEL" -d "$CFG_DIR" "$CFG_IMG" 16384 \
  || die "生成配置盘失败"
log "配置盘已生成：卷标 $CONF_LABEL（$CFG_IMG）"

# --- 安装阶段 ---
VARS_INSTALL="$OUT_DIR/OVMF_VARS.install.fd"
cp "$OVMF_VARS" "$VARS_INSTALL"
log "安装阶段：accel=$ACCEL 超时=${TIMEOUT}s"

QEMU_PID=""
stop_qemu() {
  if [[ -n $QEMU_PID ]] && kill -0 "$QEMU_PID" 2>/dev/null; then
    kill "$QEMU_PID" 2>/dev/null || :
    wait "$QEMU_PID" 2>/dev/null || :
  fi
  QEMU_PID=""
}
trap 'stop_qemu' EXIT

qemu-system-x86_64 \
  -machine q35,accel="$ACCEL" \
  -m 4096 -smp 2 -display none \
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
  -drive "if=pflash,format=raw,file=$VARS_INSTALL" \
  -drive "file=$DISK,if=virtio,format=qcow2" \
  -drive "file=$CFG_IMG,if=virtio,format=raw,readonly=on" \
  -netdev "user,id=n0" \
  -device "virtio-net-pci,netdev=n0,mac=$NIC_MAC" \
  -cdrom "$ISO_PATH" \
  -boot order=d \
  -serial "file:$INSTALL_LOG" \
  -no-reboot &
QEMU_PID=$!

INSTALL_STATE="exited"
INSTALL_ELAPSED=0
while kill -0 "$QEMU_PID" 2>/dev/null; do
  # 只把安装器最后一行（清理/卸载完成之后）当作成功标记；
  # 失败则尽早停止，不必等满超时。
  if grep -qF '[installer] ERROR:' "$INSTALL_LOG" 2>/dev/null; then
    INSTALL_STATE="failed"
    break
  fi
  if (( INSTALL_ELAPSED >= TIMEOUT )); then
    INSTALL_STATE="timeout"
    break
  fi
  sleep 10
  INSTALL_ELAPSED=$((INSTALL_ELAPSED + 10))
done

# 安装器最后会 systemctl reboot，配合 -no-reboot 让 QEMU 自行退出；
# 仅在失败/超时/仍在运行时强制结束，避免 `wait` 永久阻塞。
INSTALL_RC=0
if kill -0 "$QEMU_PID" 2>/dev/null; then
  kill "$QEMU_PID" 2>/dev/null || :
fi
wait "$QEMU_PID" 2>/dev/null || INSTALL_RC=$?
QEMU_PID=""
trap - EXIT

INSTALL_MARKER="no"
if grep -qF '[installer] 安装完成，重启进入首次登录' "$INSTALL_LOG" 2>/dev/null; then
  INSTALL_MARKER="yes"
fi
if [[ $INSTALL_STATE == "exited" && $INSTALL_MARKER == "yes" ]]; then
  INSTALL_STATE="completed"
fi
INSTALL_ERROR=""
INSTALL_ERROR=$(grep -F '[installer] ERROR:' "$INSTALL_LOG" 2>/dev/null | tail -n 1) || INSTALL_ERROR=""
PANIC="no"
if grep -qiE 'Kernel panic|Call Trace:' "$INSTALL_LOG" 2>/dev/null; then
  PANIC="yes"
fi

{
  printf 'qemu_accel: %s\n' "$ACCEL"
  printf 'install_timeout_seconds: %s\n' "$TIMEOUT"
  printf 'install_elapsed_seconds: %s\n' "$INSTALL_ELAPSED"
  printf 'install_state: %s\n' "$INSTALL_STATE"
  printf 'install_qemu_exit_code: %s\n' "$INSTALL_RC"
  printf 'install_marker_seen: %s\n' "$INSTALL_MARKER"
  printf 'install_error: %s\n' "${INSTALL_ERROR:-none}"
  printf 'install_log_bytes: %s\n' "$(stat -c %s "$INSTALL_LOG" 2>/dev/null || echo 0)"
  printf 'kernel_panic: %s\n' "$PANIC"
} > "$REPORT"

# 失败时必须把串口尾部作为证据输出（CI 可诊断，不掩盖）。
dump_install_tail() {
  log "串口日志尾部（$INSTALL_LOG）："
  tail -n 60 "$INSTALL_LOG" >&2 2>/dev/null || :
}

if [[ $PANIC == "yes" ]]; then
  dump_install_tail
  die "安装阶段出现内核 panic（真实系统问题，非环境限制）"
fi
if [[ $INSTALL_STATE == "failed" ]]; then
  dump_install_tail
  die "安装器显式失败: ${INSTALL_ERROR:-见串口日志}；详见 $INSTALL_LOG"
fi
if [[ $INSTALL_MARKER != "yes" ]]; then
  dump_install_tail
  die "安装未在 ${TIMEOUT}s 内完成（state=$INSTALL_STATE, accel=$ACCEL）；详见 $REPORT 与 $INSTALL_LOG"
fi

# --- 首次登录阶段：从安装盘引导 ---
log "首次登录阶段：从安装盘引导"
# 复用安装阶段的 OVMF 变量；安装器用 --no-nvram 不写启动项，固件依赖
# ESP 上的 \EFI\BOOT\BOOTX64.EFI 兜底路径（安装器已复制）。
VARS_LOGIN="$VARS_INSTALL"
SSH_PORT=2222

qemu-system-x86_64 \
  -machine q35,accel="$ACCEL" \
  -m 4096 -smp 2 -display none \
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
  -drive "if=pflash,format=raw,file=$VARS_LOGIN" \
  -drive "file=$DISK,if=none,id=xbitsdisk,format=qcow2" \
  -device "virtio-blk-pci,drive=xbitsdisk,bootindex=1" \
  -boot order=c \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" \
  -device "virtio-net-pci,netdev=n0,mac=$NIC_MAC" \
  -serial "file:$LOGIN_LOG" \
  -no-reboot &
QEMU_PID=$!
trap 'stop_qemu' EXIT

# 等 SSH 可用（TCG 下首次启动慢，最多约 20 分钟）。
SSH_OK="no"
for _ in $(seq 1 120); do
  if ! kill -0 "$QEMU_PID" 2>/dev/null; then
    break
  fi
  if sshpass -p "$PW_PLAIN" ssh -p "$SSH_PORT" \
      -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o ConnectTimeout=10 -o PreferredAuthentications=password \
      "xbits@127.0.0.1" 'echo LOGIN_OK' 2>/dev/null | grep -q LOGIN_OK; then
    SSH_OK="yes"
    break
  fi
  sleep 10
done

if [[ $SSH_OK != "yes" ]]; then
  log "登录阶段串口尾部（$LOGIN_LOG）："
  tail -n 60 "$LOGIN_LOG" >&2 2>/dev/null || :
  die "首次登录失败：SSH 在等待窗口内不可用（accel=$ACCEL）；详见 $LOGIN_LOG"
fi

sshpass -p "$PW_PLAIN" ssh -p "$SSH_PORT" \
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o PreferredAuthentications=password \
  "xbits@127.0.0.1" '
    echo "=== failed units ==="
    systemctl --failed --no-pager --plain
    echo "=== listen sockets ==="
    ss -H -ltn
    echo "=== ip addr ==="
    ip -4 -brief addr
    echo "=== snapd ==="
    if command -v snap >/dev/null 2>&1; then echo SNAPD_PRESENT; else echo SNAPD_ABSENT; fi
    echo "=== root fs ==="
    findmnt -n -o SOURCE,FSTYPE /
    echo "=== boot efi fs ==="
    findmnt -n -o SOURCE,FSTYPE /boot/efi
    echo "=== efi boot files ==="
    ls -l /boot/efi/EFI/BOOT/BOOTX64.EFI
    ls -l /boot/efi/EFI/Xbits/grubx64.efi
    echo "=== lvm ==="
    vgs --noheadings -o vg_name 2>/dev/null
    lvs --noheadings -o lv_name 2>/dev/null
    echo "=== initramfs config ==="
    grep -qx dm-mod /etc/initramfs-tools/modules && echo INITRAMFS_DM_MOD
    grep -E "^MODULES=" /etc/initramfs-tools/initramfs.conf
    echo "=== boot files ==="
    ls -l /boot/vmlinuz-* /boot/initrd.img-* /boot/grub/grub.cfg
    echo "=== netplan ==="
    test -f /etc/netplan/00-xbits-static.yaml && echo NETPLAN_PRESENT
    echo "=== networkd ==="
    systemctl is-enabled systemd-networkd
    systemctl is-active systemd-networkd
    echo "=== resolv ==="
    cat /etc/resolv.conf
    echo "=== hostname ==="
    cat /etc/hostname
    echo "=== groups ==="
    id -nG
    echo "=== disk ==="
    lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINTS
  ' > "$EVIDENCE" 2>&1 || die "证据采集失败（SSH 命令返回非零）；详见 $EVIDENCE"

stop_qemu
trap - EXIT

# --- 断言 ---
FAILED_LIST=$(awk '/=== failed units ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" \
  | grep -E '\.(service|socket|mount|timer)') || FAILED_LIST=""
PORTS=$(awk '/=== listen sockets ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" \
  | awk '{print $4}' | sed 's#.*:##' | sort -un | tr '\n' ' ')
SNAPD_STATE=$(grep -oE 'SNAPD_(PRESENT|ABSENT)' "$EVIDENCE" | head -1) || SNAPD_STATE=""
ROOT_LINE=$(awk '/=== root fs ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" | head -1) || ROOT_LINE=""
ESP_LINE=$(awk '/=== boot efi fs ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" | head -1) || ESP_LINE=""
IP_LINE=$(awk '/=== ip addr ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") || IP_LINE=""
LVM_VG=$(awk '/=== lvm ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" | head -1) || LVM_VG=""
DM_MOD="no"
if grep -q 'INITRAMFS_DM_MOD' "$EVIDENCE"; then
  DM_MOD="yes"
fi
NETPLAN="no"
if grep -q 'NETPLAN_PRESENT' "$EVIDENCE"; then
  NETPLAN="yes"
fi
NETWORKD="unknown"
NETWORKD_LINE=$(awk '/=== networkd ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" | tr '\n' ' ') \
  || NETWORKD_LINE=""
if [[ -n ${NETWORKD_LINE:-} ]]; then
  NETWORKD=$NETWORKD_LINE
fi
RESOLV_LINE=$(awk '/=== resolv ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" | tr '\n' ' ') \
  || RESOLV_LINE=""
EFI_LINES=$(awk '/=== efi boot files ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") || EFI_LINES=""
BOOT_LINES=$(awk '/=== boot files ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") || BOOT_LINES=""

{
  printf 'ssh_login: %s\n' "$SSH_OK"
  printf 'failed_units: %s\n' "${FAILED_LIST:-none}"
  printf 'listen_ports: %s\n' "${PORTS:-none}"
  printf 'snapd_on_target: %s\n' "${SNAPD_STATE:-unknown}"
  printf 'root_fs: %s\n' "${ROOT_LINE:-unknown}"
  printf 'esp_fs: %s\n' "${ESP_LINE:-unknown}"
  printf 'ip_addr: %s\n' "$(printf '%s' "$IP_LINE" | tr '\n' ';')"
  printf 'lvm_vg: %s\n' "${LVM_VG:-unknown}"
  printf 'initramfs_dm_mod: %s\n' "$DM_MOD"
  printf 'netplan: %s\n' "$NETPLAN"
  printf 'networkd: %s\n' "$NETWORKD"
  printf 'resolv_conf: %s\n' "${RESOLV_LINE:-unknown}"
  printf 'login_log_bytes: %s\n' "$(stat -c %s "$LOGIN_LOG" 2>/dev/null || echo 0)"
  printf 'note: QEMU/TCG 数据仅作参考，不作 FP-04/FP-05 验收\n'
} >> "$REPORT"

if [[ $SNAPD_STATE == "SNAPD_PRESENT" ]]; then
  die "安装后目标系统存在 snapd，违反 FP-01（分层豁免外溢）"
fi
if [[ -n $FAILED_LIST ]]; then
  die "目标系统存在失败服务: $(printf '%s' "$FAILED_LIST" | tr '\n' ' ')"
fi
if ! printf '%s\n' "$PORTS" | grep -qE '^22$'; then
  die "目标系统未监听 22（SSH 未就绪）；实际: ${PORTS:-none}"
fi
NON_22=$(printf '%s\n' "$PORTS" | grep -vE '^22$' | grep -v '^$') || NON_22=""
if [[ -n $NON_22 ]]; then
  die "目标系统监听了非 22 端口: $(printf '%s' "$NON_22" | tr '\n' ' ')"
fi
if ! printf '%s' "$ROOT_LINE" | grep -q 'ext4'; then
  die "根文件系统不是 ext4: ${ROOT_LINE:-unknown}"
fi
if ! printf '%s' "$ROOT_LINE" | grep -q 'vg_xbits'; then
  die "根文件系统不是 LVM 卷组 vg_xbits 上的逻辑卷: ${ROOT_LINE:-unknown}"
fi
if ! printf '%s' "$ESP_LINE" | grep -q 'vfat'; then
  die "ESP 未以 vfat 挂载在 /boot/efi: ${ESP_LINE:-unknown}"
fi
if ! printf '%s' "$IP_LINE" | grep -q '10\.0\.2\.15/24'; then
  die "静态 IP 10.0.2.15/24 未生效: ${IP_LINE:-none}"
fi
if ! printf '%s' "$LVM_VG" | grep -q 'vg_xbits'; then
  die "卷组 vg_xbits 不存在: ${LVM_VG:-unknown}"
fi
if [[ $DM_MOD != "yes" ]]; then
  die "initramfs 配置缺少 dm-mod，LVM 根无法启动"
fi
if [[ $NETPLAN != "yes" ]]; then
  die "目标系统缺少安装器写入的静态 netplan 配置"
fi
if ! printf '%s' "$NETWORKD" | grep -q 'enabled'; then
  die "systemd-networkd 未启用，netplan 静态配置不会生效: ${NETWORKD:-unknown}"
fi
if ! printf '%s' "$NETWORKD" | grep -q 'active'; then
  die "systemd-networkd 未运行，静态 IP 未生效: ${NETWORKD:-unknown}"
fi
if ! printf '%s' "$RESOLV_LINE" | grep -q '10\.0\.2\.3'; then
  die "resolv.conf 未写入安装时输入的 DNS: ${RESOLV_LINE:-none}"
fi
if ! printf '%s' "$EFI_LINES" | grep -q 'BOOTX64.EFI'; then
  die "ESP 缺少 /EFI/BOOT/BOOTX64.EFI（UEFI 兜底引导路径）"
fi
if ! printf '%s' "$EFI_LINES" | grep -q 'grubx64.efi'; then
  die "ESP 缺少 /EFI/Xbits/grubx64.efi（grub-install 未生效）"
fi
if ! printf '%s' "$BOOT_LINES" | grep -q 'initrd.img-'; then
  die "目标系统 /boot 缺少 initramfs（LVM 根无法启动）"
fi
if ! printf '%s' "$BOOT_LINES" | grep -q 'grub.cfg'; then
  die "目标系统 /boot/grub/grub.cfg 缺失"
fi

log "安装与首次登录验证通过（ports=$PORTS, root=$ROOT_LINE）"
printf 'qemu_install_login: PASS (ports=%s, root=%s, ip=10.0.2.15/24, snapd=%s)\n' \
  "$PORTS" "$ROOT_LINE" "${SNAPD_STATE:-unknown}"
