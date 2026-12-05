#!/usr/bin/env bash
# QEMU UEFI 引导冒烟（FP-18）：在 CI 里用 QEMU 以 UEFI 引导构建出的 ISO，
# 验证能到达安装器/登录提示，并把串口日志落盘作为证据。
#
# 环境事实（必须显式记录，不得把慢当系统问题）：
#   - GitHub 托管 runner 是虚拟机，通常没有 /dev/kvm。
#   - 无 KVM 时用 -accel tcg 降级；TCG 下引导显著变慢属环境限制。
#   - QEMU 下的开机时间/内存只作参考，不用于 FP-04/FP-05 验收。
#
# 用法：qemu-boot-smoke.sh --iso FILE --out-dir DIR [--timeout SEC]
# 产物：<out-dir>/serial.log、<out-dir>/qemu-boot-smoke.txt
# 失败即非零退出。本地禁止运行。
set -Eeuo pipefail

ISO_PATH=""
OUT_DIR=""
TIMEOUT=1800

log() {
  printf '[qemu-smoke] %s\n' "$*" >&2
}

die() {
  printf '[qemu-smoke] ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat >&2 <<'EOF'
用法: qemu-boot-smoke.sh --iso FILE --out-dir DIR [--timeout SEC]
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

for cmd in qemu-system-x86_64 timeout; do
  command -v "$cmd" >/dev/null 2>&1 || die "缺少命令: $cmd"
done

# OVMF 固件：不同发行版路径不同，按存在性挑选，不硬编码单一路径。
OVMF_CODE=""
OVMF_VARS=""
for pair in \
  "/usr/share/OVMF/OVMF_CODE_4M.fd:/usr/share/OVMF/OVMF_VARS_4M.fd" \
  "/usr/share/OVMF/OVMF_CODE.fd:/usr/share/OVMF/OVMF_VARS.fd" \
  "/usr/share/ovmf/OVMF.fd:" \
  "/usr/share/qemu/OVMF.fd:"; do
  code=${pair%%:*}
  vars=${pair#*:}
  if [[ -f $code ]]; then
    OVMF_CODE=$code
    [[ -n $vars && -f $vars ]] && OVMF_VARS=$vars
    break
  fi
done
[[ -n $OVMF_CODE ]] || die "未找到 OVMF UEFI 固件（/usr/share/OVMF 等）；无法做 UEFI 引导冒烟"

# 加速器：有 /dev/kvm 且可写才用 kvm，否则显式降级 tcg 并记录。
ACCEL="tcg"
ACCEL_NOTE="TCG（无 KVM，环境限制；引导慢不代表系统问题）"
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
  ACCEL="kvm"
  ACCEL_NOTE="KVM（可用硬件加速）"
fi

SERIAL_LOG="$OUT_DIR/serial.log"
REPORT="$OUT_DIR/qemu-boot-smoke.txt"
rm -f "$SERIAL_LOG" "$REPORT"

# 固件变量盘用可写副本，避免污染系统 OVMF_VARS。
VARS_COPY=""
if [[ -n $OVMF_VARS ]]; then
  VARS_COPY="$OUT_DIR/OVMF_VARS.copy.fd"
  cp "$OVMF_VARS" "$VARS_COPY"
fi

QEMU_ARGS=(
  -machine "q35,accel=$ACCEL"
  -m 4096
  -smp 2
  -display none
  -serial "file:$SERIAL_LOG"
  -no-reboot
  -cdrom "$ISO_PATH"
  -boot order=d
)
if [[ -n $VARS_COPY ]]; then
  QEMU_ARGS+=(-drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE")
  QEMU_ARGS+=(-drive "if=pflash,format=raw,file=$VARS_COPY")
else
  # 单一 OVMF.fd 形态：作为可写 pflash 使用。
  cp "$OVMF_CODE" "$OUT_DIR/OVMF.fd.copy"
  QEMU_ARGS+=(-drive "if=pflash,format=raw,file=$OUT_DIR/OVMF.fd.copy")
fi

log "启动 QEMU：加速器=$ACCEL，超时=${TIMEOUT}s"
log "OVMF: $OVMF_CODE ${OVMF_VARS:+vars=$OVMF_VARS}"

# timeout 在到点/异常退出时返回非零，这里显式捕获退出码用于报告，不吞掉判定逻辑。
QEMU_RC=0
timeout --signal=TERM --kill-after=60 "$TIMEOUT" qemu-system-x86_64 "${QEMU_ARGS[@]}" || QEMU_RC=$?

# 判定：串口日志里必须出现 live/自研安装器启动证据。
# 冒烟阶段不挂配置盘，安装器会进入行式问答并阻塞在输入上（这正是预期证据）。
# 慢（TCG）不判失败；只有「等满超时仍无任何引导迹象」才算失败。
REACHED=""
if grep -qE '\[installer\]|Xbits OS Base 安装器' "$SERIAL_LOG" 2>/dev/null; then
  REACHED="installer"
elif grep -qE 'login:|Ubuntu 26\.04' "$SERIAL_LOG" 2>/dev/null; then
  REACHED="login"
fi

SERIAL_BYTES=$(stat -c %s "$SERIAL_LOG" 2>/dev/null || echo 0)
KERNEL_BOOTED="no"
if grep -qE 'Linux version|Booting Linux|casper' "$SERIAL_LOG" 2>/dev/null; then
  KERNEL_BOOTED="yes"
fi
PANIC="no"
if grep -qiE 'Kernel panic|Call Trace:' "$SERIAL_LOG" 2>/dev/null; then
  PANIC="yes"
fi

{
  printf 'qemu_accel: %s\n' "$ACCEL"
  printf 'qemu_accel_note: %s\n' "$ACCEL_NOTE"
  printf 'ovmf_code: %s\n' "$OVMF_CODE"
  printf 'ovmf_vars: %s\n' "${OVMF_VARS:--}"
  printf 'timeout_seconds: %s\n' "$TIMEOUT"
  printf 'qemu_exit_code: %s\n' "$QEMU_RC"
  printf 'serial_log_bytes: %s\n' "$SERIAL_BYTES"
  printf 'kernel_booted: %s\n' "$KERNEL_BOOTED"
  printf 'kernel_panic: %s\n' "$PANIC"
  printf 'reached: %s\n' "${REACHED:-none}"
  printf 'note: QEMU 下开机时间/内存只作参考，不用于 FP-04/FP-05 验收\n'
} > "$REPORT"

if [[ $PANIC == "yes" ]]; then
  die "串口日志出现内核 panic（真实系统问题，非环境限制）"
fi
if [[ -z $REACHED ]]; then
  # 区分「环境太慢」与「系统失败」：内核已引导但未到安装器 = 继续等也大概率无果，
  # 需人工判断；内核完全没起来 = 引导链失败。
  if [[ $KERNEL_BOOTED == "no" && $SERIAL_BYTES -eq 0 ]]; then
    die "串口无任何输出：QEMU/UEFI 引导链失败（固件或 ISO 引导结构问题）"
  fi
  die "未到达安装器/登录提示（kernel_booted=$KERNEL_BOOTED，serial=${SERIAL_BYTES}B，accel=$ACCEL）；详见 $REPORT"
fi

log "冒烟通过：reached=$REACHED（accel=$ACCEL）"
printf 'qemu_boot_smoke: PASS (reached=%s, accel=%s)\n' "$REACHED" "$ACCEL"