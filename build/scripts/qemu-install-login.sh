#!/usr/bin/env bash
# QEMU 安装与首次登录验证（FP-19）：用 ISO 在虚拟磁盘上完成一次 autoinstall，
# 再从该磁盘引导，验证管理账号可登录、网络可用、无失败服务、监听端口仅 22。
#
# 说明：ISO 内 autoinstall.yaml 使用 interactive-sections: [identity]（人工安装）。
#       CI 无法人工交互，因此额外挂一个 NoCloud seed 盘（cloud-init 标准机制）跑
#       非交互安装——Subiquity 的 autoinstall 优先级为：
#         cmdline > seed 盘 > ISO 内 /cdrom/autoinstall.yaml（见 server.py select_autoinstall）
#       因此 seed 盘会覆盖 ISO 内配置，走同一条 Subiquity+curtin 代码路径。
#       预置账号口令只存在于临时 VM，不写入仓库与 ISO。
#
# 环境事实：托管 runner 无 KVM，用 -accel tcg；TCG 下安装很慢，超时按环境限制记录，
#           不伪造通过。
#
# 用法：qemu-install-login.sh --iso FILE --out-dir DIR [--timeout SEC]
# 产物：install-serial.log、login-serial.log、login-evidence.txt、
#       qemu-install-login.txt
# 失败即非零退出。本地禁止运行。
set -Eeuo pipefail

ISO_PATH=""
OUT_DIR=""
TIMEOUT=3600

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

for cmd in qemu-system-x86_64 qemu-img timeout sshpass cloud-localds openssl; do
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
INSTALL_LOG="$OUT_DIR/install-serial.log"
LOGIN_LOG="$OUT_DIR/login-serial.log"
REPORT="$OUT_DIR/qemu-install-login.txt"
EVIDENCE="$OUT_DIR/login-evidence.txt"
rm -f "$DISK" "$INSTALL_LOG" "$LOGIN_LOG" "$REPORT" "$EVIDENCE"

qemu-img create -f qcow2 "$DISK" 20G >/dev/null

# --- 生成 NoCloud seed 盘（cloud-init 标准 datasource，Subiquity 据此取 autoinstall） ---
PW_PLAIN="XbitsCi$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20)"
PW_HASH=$(printf '%s' "$PW_PLAIN" | openssl passwd -6 -stdin)
[[ -n $PW_HASH ]] || die "口令哈希生成失败"

SEED_DIR="$OUT_DIR/seed"
rm -rf "$SEED_DIR"
mkdir -p "$SEED_DIR"
cat > "$SEED_DIR/meta-data" <<EOF
instance-id: xbits-ci-$(date +%s)
local-hostname: xbits-ci
EOF
cat > "$SEED_DIR/user-data" <<EOF
#cloud-config
autoinstall:
  version: 1
  locale: en_US.UTF-8
  keyboard:
    layout: us
  timezone: Etc/UTC
  # 显式声明空网络配置：autoinstall 缺省会自动探测并 netplan apply，
  # 在无外部网络的测试环境会卡在 wait-online。空 ethernets 让安装跳过网络应用。
  network:
    version: 2
    ethernets: {}
  # 离线：不配置任何上游 mirror，安装源由 ISO 内 cdrom.sources 提供。
  apt:
    preserve_sources_list: true
  storage:
    layout:
      name: direct
  identity:
    hostname: xbits-ci
    username: xbits
    password: "$PW_HASH"
  ssh:
    install-server: true
    allow-pw: true
  late-commands:
    - curtin in-target -- touch /var/lib/xbits-installed
EOF

SEED_IMG="$OUT_DIR/seed.img"
rm -f "$SEED_IMG"
# 用 cloud-localds 生成标准 NoCloud seed（卷标 CIDATA，含 user-data/meta-data）。
# 手搓 mkfs.vfat 曾导致 cloud-init 的 DataSourceNoCloud 读取失败，故改为上游标准做法。
cloud-localds "$SEED_IMG" "$SEED_DIR/user-data" "$SEED_DIR/meta-data"

# --- 安装阶段 ---
VARS_INSTALL="$OUT_DIR/OVMF_VARS.install.fd"
cp "$OVMF_VARS" "$VARS_INSTALL"
log "安装阶段：accel=$ACCEL 超时=${TIMEOUT}s"
# timeout 到点/异常返回非零，显式捕获用于报告；后续判定不依赖它是否为零。
INSTALL_RC=0
timeout --signal=TERM --kill-after=60 "$TIMEOUT" qemu-system-x86_64 \
  -machine q35,accel="$ACCEL" \
  -m 4096 -smp 2 -display none \
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
  -drive "if=pflash,format=raw,file=$VARS_INSTALL" \
  -drive "file=$DISK,if=virtio,format=qcow2" \
  -drive "file=$SEED_IMG,if=virtio,format=raw,readonly=on" \
  -cdrom "$ISO_PATH" \
  -boot order=d \
  -serial "file:$INSTALL_LOG" \
  -no-reboot || INSTALL_RC=$?

INSTALL_DONE="no"
# 成功安装后 Subiquity 请求重启，配合 -no-reboot 使 QEMU 以 0 退出。
# 超时(124)或异常退出即视为未完成；不再用日志子串判断（曾误命中 FINISHED）。
if [[ $INSTALL_RC -eq 0 ]]; then
  INSTALL_DONE="yes"
fi
MARKER_SEEN="no"
if grep -qiE 'Install complete|installation complete|reboot.*required|subiquity.*finished' "$INSTALL_LOG" 2>/dev/null; then
  MARKER_SEEN="yes"
fi
PANIC="no"
if grep -qiE 'Kernel panic|Call Trace:' "$INSTALL_LOG" 2>/dev/null; then
  PANIC="yes"
fi

{
  printf 'qemu_accel: %s\n' "$ACCEL"
  printf 'install_timeout_seconds: %s\n' "$TIMEOUT"
  printf 'install_qemu_exit_code: %s\n' "$INSTALL_RC"
  printf 'install_log_bytes: %s\n' "$(stat -c %s "$INSTALL_LOG" 2>/dev/null || echo 0)"
  printf 'install_completed: %s\n' "$INSTALL_DONE"
  printf 'install_marker_seen: %s\n' "$MARKER_SEEN"
  printf 'kernel_panic: %s\n' "$PANIC"
} > "$REPORT"

if [[ $PANIC == "yes" ]]; then
  die "安装阶段出现内核 panic（真实系统问题，非环境限制）"
fi
if [[ $INSTALL_DONE != "yes" ]]; then
  die "安装未在 ${TIMEOUT}s 内完成（accel=$ACCEL）。TCG 下可能属环境限制；详见 $REPORT 与 $INSTALL_LOG"
fi

# --- 首次登录阶段：从安装盘引导 ---
log "首次登录阶段：从安装盘引导"
# 复用安装阶段的 OVMF 变量：curtin/efibootmgr 写入的 NVRAM 启动项在安装阶段已落到
# VARS_INSTALL，若这里换回原始空变量，启动项丢失，固件只能回落到 PXE/EFI Shell。
VARS_LOGIN="$VARS_INSTALL"
SSH_PORT=2222

qemu-system-x86_64 \
  -machine q35,accel="$ACCEL" \
  -m 4096 -smp 2 -display none \
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
  -drive "if=pflash,format=raw,file=$VARS_LOGIN" \
  -drive "file=$DISK,if=virtio,format=qcow2,bootindex=1" \
  -boot order=c \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" \
  -device virtio-net-pci,netdev=n0 \
  -serial "file:$LOGIN_LOG" \
  -no-reboot &
QEMU_PID=$!
trap 'kill "$QEMU_PID" 2>/dev/null || :' EXIT

# 等 SSH 可用（TCG 下首次启动慢，最多约 15 分钟）。
SSH_OK="no"
for _ in $(seq 1 90); do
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
    ip -brief addr
    echo "=== snapd ==="
    if command -v snap >/dev/null 2>&1; then echo SNAPD_PRESENT; else echo SNAPD_ABSENT; fi
    echo "=== marker ==="
    ls -l /var/lib/xbits-installed 2>/dev/null || echo NO_MARKER
    echo "=== disk ==="
    lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINTS
  ' > "$EVIDENCE" 2>&1

stop_qemu() {
  kill "$QEMU_PID" 2>/dev/null || :
  wait "$QEMU_PID" 2>/dev/null || :
}
stop_qemu
trap - EXIT

# --- 断言 ---
FAILED_LIST=$(awk '/=== failed units ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" \
  | grep -E '\.(service|socket|mount|timer)') || FAILED_LIST=""
PORTS=$(awk '/=== listen sockets ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" \
  | awk '{print $4}' | sed 's#.*:##' | sort -un | tr '\n' ' ')
SNAPD_STATE=$(grep -oE 'SNAPD_(PRESENT|ABSENT)' "$EVIDENCE" | head -1) || SNAPD_STATE=""
MARKER=$(grep -c 'xbits-installed' "$EVIDENCE") || MARKER=0

{
  printf 'ssh_login: %s\n' "$SSH_OK"
  printf 'failed_units: %s\n' "${FAILED_LIST:-none}"
  printf 'listen_ports: %s\n' "${PORTS:-none}"
  printf 'snapd_on_target: %s\n' "${SNAPD_STATE:-unknown}"
  printf 'install_marker: %s\n' "$MARKER"
  printf 'login_log_bytes: %s\n' "$(stat -c %s "$LOGIN_LOG" 2>/dev/null || echo 0)"
  printf 'note: QEMU/TCG 数据仅作参考，不作 FP-04/FP-05 验收\n'
} >> "$REPORT"

if [[ $SNAPD_STATE == "SNAPD_PRESENT" ]]; then
  die "安装后目标系统存在 snapd，违反 FP-01（分层豁免外溢）"
fi
if [[ -n $FAILED_LIST ]]; then
  die "目标系统存在失败服务: $(printf '%s' "$FAILED_LIST" | tr '\n' ' ')"
fi
if ! printf '%s\n' $PORTS | grep -qE '^22$'; then
  die "目标系统未监听 22（SSH 未就绪）；实际: ${PORTS:-none}"
fi
NON_22=$(printf '%s\n' $PORTS | grep -vE '^22$' | grep -v '^$') || NON_22=""
if [[ -n $NON_22 ]]; then
  die "目标系统监听了非 22 端口: $(printf '%s' "$NON_22" | tr '\n' ' ')"
fi

log "安装与首次登录验证通过（ports=$PORTS）"
printf 'qemu_install_login: PASS (ports=%s, failed=none, snapd=%s)\n' "$PORTS" "${SNAPD_STATE:-unknown}"