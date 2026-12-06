#!/usr/bin/env bash
# QEMU 安装与首次登录验证（FP-19，路线 C 自研安装器）。
#
# 流程：
#   1) 生成配置盘：卷标 XBITSINSTALL，内含 install.conf（磁盘/主机名/账号/静态网络）。
#   2) 启动 ISO 安装到 virtio 磁盘；等安装器串口标记完成或显式报错。
#   3) 从安装后磁盘 UEFI 引导，先做串口控制台登录（双向串口 + python3 交互），
#      再做 SSH 首次登录（StrictHostKeyChecking=accept-new，记录指纹）。
#   4) 通过 SSH 采集并断言：LVM ext4 根、ESP 512MiB/GPT、仅 TCP 22 且无 UDP、
#      无 snapd/cloud-init、静态 IP/默认路由/DNS、host key 唯一性与权限、
#      grub root、initramfs 含 dm-mod 等。
#
# 环境事实：托管 runner 有 /dev/kvm 时用 KVM，否则降级 TCG；失败必须附串口尾部证据，
#           不伪造通过。
#
# 用法：qemu-install-login.sh --iso FILE --out-dir DIR [--timeout SEC]
# 产物：install-config.img、install-serial.log、login-serial.log、
#       login-evidence.txt、known_hosts、qemu-install-login.txt
# 失败即非零退出。本地禁止运行。
set -Eeuo pipefail

ISO_PATH=""
OUT_DIR=""
TIMEOUT=5400

# 配置盘卷标：installer.sh 的 CONF_LABEL 必须与之相同（check-config.sh 校验一致性）。
CONF_LABEL="XBITSINSTALL"
# 内置 root 口令来自 CI Secret（与构建期同一值）；为空即失败，禁止默认口令。
ROOT_PW="${ROOT_PASSWORD:-}"
# 固定网卡 MAC：安装阶段与安装后引导阶段必须一致，安装器按 MAC 写 netplan；
# 不固定时 QEMU 每次进程启动随机生成 MAC，安装后系统将匹配不到网卡。
NIC_MAC="52:54:00:12:34:56"
# 静态地址故意不用 QEMU 用户网络 DHCP 默认的 10.0.2.15，以证明配置来自 netplan。
STATIC_IP="10.0.2.16/24"
STATIC_GW="10.0.2.2"
STATIC_DNS="10.0.2.3"
CONSOLE_TIMEOUT=900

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
[[ -n $ROOT_PW ]] || die "ROOT_PASSWORD 未设置（CI Secret 缺失），拒绝运行"
case $ROOT_PW in
  *$'\n'*|*$'\r'*)
    die "ROOT_PASSWORD 含换行/回车，拒绝使用"
    ;;
esac
mkdir -p "$OUT_DIR"
OUT_DIR=$(cd -- "$OUT_DIR" && pwd)

for cmd in qemu-system-x86_64 qemu-img sshpass mkfs.ext4 python3 ssh-keygen; do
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
LOGIN_SOCK="$OUT_DIR/login.sock"
REPORT="$OUT_DIR/qemu-install-login.txt"
EVIDENCE="$OUT_DIR/login-evidence.txt"
KNOWN_HOSTS="$OUT_DIR/known_hosts"
EBPF_LOG="$OUT_DIR/ebpf-selftest.log"
rm -f "$DISK" "$CFG_IMG" "$INSTALL_LOG" "$LOGIN_LOG" "$LOGIN_SOCK" "$REPORT" "$EVIDENCE" "$KNOWN_HOSTS" "$EBPF_LOG"

qemu-img create -f qcow2 "$DISK" 20G >/dev/null

# --- 生成配置盘（卷标 XBITSINSTALL） ---
# 用 ext4 而不是 vfat：FAT 卷标上限 11 字符，无法容纳 XBITSINSTALL；
# ext4 卷标上限 16 字符，blkid -L 同样可查。mkfs.ext4 -d 直接填充目录，
# 无需 root 挂载即可生成镜像。
# 配置盘只含磁盘/静态网络；root 口令来自安装器层哈希，配置盘不含任何账密明文。
CFG_DIR="$OUT_DIR/install-config"
rm -rf "$CFG_DIR"
mkdir -p "$CFG_DIR"
cat > "$CFG_DIR/install.conf" <<EOF
# Xbits 安装器无人值守配置（仅存在于临时 VM，不进仓库与 ISO；不含账密）
disk=/dev/vda
ip=$STATIC_IP
gateway=$STATIC_GW
dns=$STATIC_DNS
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

# --- 首次登录阶段：从安装盘引导，先串口控制台登录，再 SSH ---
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
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-${STATIC_IP%/*}:22" \
  -device "virtio-net-pci,netdev=n0,mac=$NIC_MAC" \
  -serial "unix:$LOGIN_SOCK,server=on,wait=off" \
  -no-reboot &
QEMU_PID=$!
trap 'stop_qemu' EXIT

# --- P2：串口控制台真实登录 ---
log "控制台登录：等待串口并交互（超时 ${CONSOLE_TIMEOUT}s）"
CONSOLE_OK="no"
CONSOLE_RC=0
python3 - "$LOGIN_SOCK" "$LOGIN_LOG" "root" "$ROOT_PW" "$CONSOLE_TIMEOUT" <<'PY' || CONSOLE_RC=$?
import re
import select
import socket
import sys
import time

sock_path, log_path, user, password, timeout_s = (
    sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], float(sys.argv[5])
)
connect_deadline = time.time() + 120
login_deadline = time.time() + timeout_s

sock = None
while time.time() < connect_deadline:
    try:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(sock_path)
        break
    except OSError:
        sock = None
        time.sleep(1)

with open(log_path, "ab", buffering=0) as logf:
    if sock is None:
        logf.write(b"\n[console] cannot connect to serial socket\n")
        sys.exit(3)
    sock.setblocking(False)
    buf = b""
    state = "login"
    while time.time() < login_deadline:
        readable, _, _ = select.select([sock], [], [], 1.0)
        if not readable:
            continue
        try:
            data = sock.recv(65536)
        except (BlockingIOError, InterruptedError):
            continue
        except OSError:
            break
        if not data:
            break
        logf.write(data)
        buf += data
        if len(buf) > 65536:
            buf = buf[-65536:]
        low = buf.lower()
        if state == "login":
            if b"login incorrect" in low:
                logf.write(b"\n[console] login incorrect\n")
                break
            if b"login:" in low:
                sock.sendall((user + "\n").encode())
                state = "password"
                buf = b""
        elif state == "password":
            if b"login incorrect" in low:
                logf.write(b"\n[console] login incorrect\n")
                break
            if b"password:" in low:
                sock.sendall((password + "\n").encode())
                state = "shell"
                buf = b""
        elif state == "shell":
            if b"login:" in low:
                # 密码被拒会回到 login 提示；重试一次用户名。
                sock.sendall((user + "\n").encode())
                state = "password"
                buf = b""
            elif b"$ " in buf or b"# " in buf:
                sock.sendall(b"printf 'XBITS_%s\\n' CONSOLE_LOGIN_OK; id; uname -r\n")
                state = "marker"
                buf = b""
        elif state == "marker":
            if b"XBITS_CONSOLE_LOGIN_OK" in buf and b"uid=" in buf:
                sock.sendall(b"printf 'XBITS_%s\\n' CONSOLE_DONE\n")
                state = "done"
        elif state == "done":
            if b"XBITS_CONSOLE_DONE" in buf:
                break
    try:
        sock.close()
    except OSError:
        pass

with open(log_path, "rb") as f:
    text = f.read().decode("utf-8", "replace")
ok = ("XBITS_CONSOLE_LOGIN_OK" in text and re.search(r"uid=0\(root\)", text) is not None)
sys.exit(0 if ok else 4)
PY

if [[ $CONSOLE_RC -ne 0 ]]; then
  log "控制台串口尾部（$LOGIN_LOG）："
  tail -n 60 "$LOGIN_LOG" >&2 2>/dev/null || :
  die "串口控制台登录失败（rc=$CONSOLE_RC，accel=$ACCEL）；详见 $LOGIN_LOG"
fi
CONSOLE_OK="yes"
log "控制台登录成功（root + uid=0）"

# --- SSH 首次登录（accept-new，记录指纹） ---
SSH_OK="no"
for _ in $(seq 1 60); do
  if ! kill -0 "$QEMU_PID" 2>/dev/null; then
    break
  fi
  if sshpass -p "$ROOT_PW" ssh -p "$SSH_PORT" \
      -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN_HOSTS" \
      -o ConnectTimeout=10 -o PreferredAuthentications=password \
      "root@127.0.0.1" 'echo LOGIN_OK' 2>/dev/null | grep -q LOGIN_OK; then
    SSH_OK="yes"
    break
  fi
  sleep 10
done

if [[ $SSH_OK != "yes" ]]; then
  log "登录阶段串口尾部（$LOGIN_LOG）："
  tail -n 60 "$LOGIN_LOG" >&2 2>/dev/null || :
  die "首次 SSH 登录失败：SSH 在等待窗口内不可用（accel=$ACCEL）；详见 $LOGIN_LOG"
fi

SSH_FP=""
SSH_FP=$(ssh-keygen -lf "$KNOWN_HOSTS" 2>/dev/null | head -1 | awk '{print $2}') \
  || SSH_FP=""
[[ -n $SSH_FP ]] || die "未能从 known_hosts 读取 SSH host key 指纹"

# --- 预装 deb 通道 + eBPF/XDP 自测（root） ---
SELFTEST_LOCAL=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../selftest" && pwd)/ebpf-selftest.sh
[[ -f $SELFTEST_LOCAL ]] || die "缺少 eBPF 自测脚本: $SELFTEST_LOCAL"
log "复制 eBPF 自测脚本到目标系统并执行（root）"
sshpass -p "$ROOT_PW" scp -P "$SSH_PORT" \
  -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN_HOSTS" \
  "$SELFTEST_LOCAL" "root@127.0.0.1:/tmp/xbits-ebpf-selftest.sh" \
  || die "复制 eBPF 自测脚本失败"
SELFTEST_RC=0
sshpass -p "$ROOT_PW" ssh -p "$SSH_PORT" \
  -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN_HOSTS" \
  -o PreferredAuthentications=password \
  "root@127.0.0.1" \
  'bash /tmp/xbits-ebpf-selftest.sh; rc=$?; rm -f /tmp/xbits-ebpf-selftest.sh; exit $rc' \
  > "$EBPF_LOG" 2>&1 || SELFTEST_RC=$?
if (( SELFTEST_RC != 0 )); then
  log "eBPF 自测日志尾部（$EBPF_LOG）："
  tail -n 60 "$EBPF_LOG" >&2 2>/dev/null || :
  die "eBPF/XDP 自测失败（rc=$SELFTEST_RC）；详见 $EBPF_LOG"
fi
for marker in FEATURE_PROBE_OK PROG_LOAD_OK XDP_NATIVE_VETH_OK \
  XDP_NATIVE_VETH_DETACH_OK EBPF_SELFTEST_OK; do
  if ! grep -q "$marker" "$EBPF_LOG"; then
    die "eBPF 自测缺少标记: $marker（详见 $EBPF_LOG）"
  fi
done
log "eBPF/XDP 自测通过（veth native XDP 挂载/卸载为验收项；lo generic 仅信息项）"
# 等待首启 Docker 镜像导入完成（成功标记）；失败时输出服务日志作为证据。
log "等待首启 Docker 镜像导入（最多 300s）"
IMPORT_OK="no"
for _ in $(seq 1 60); do
  if sshpass -p "$ROOT_PW" ssh -p "$SSH_PORT" \
      -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN_HOSTS" \
      -o PreferredAuthentications=password \
      "root@127.0.0.1" 'test -f /var/lib/xbits/docker-import.done'; then
    IMPORT_OK="yes"
    break
  fi
  sleep 5
done
if [[ $IMPORT_OK != "yes" ]]; then
  log "Docker 导入未完成，采集服务日志："
  sshpass -p "$ROOT_PW" ssh -p "$SSH_PORT" \
    -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN_HOSTS" \
    -o PreferredAuthentications=password \
    "root@127.0.0.1" \
    'systemctl status xbits-docker-import --no-pager -l || echo IMPORT_STATUS_UNAVAILABLE; journalctl -u xbits-docker-import --no-pager -n 120 || echo IMPORT_JOURNAL_UNAVAILABLE; journalctl -u docker --no-pager -n 80 || echo DOCKER_JOURNAL_UNAVAILABLE' \
    >&2 2>/dev/null || :
  die "首启 Docker 镜像导入失败（标记 /var/lib/xbits/docker-import.done 未出现）"
fi
log "首启 Docker 镜像导入完成"



sshpass -p "$ROOT_PW" ssh -p "$SSH_PORT" \
  -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN_HOSTS" \
  -o PreferredAuthentications=password \
  "root@127.0.0.1" '
    echo "=== failed units ==="
    systemctl --failed --no-pager --plain
    echo "=== listen sockets ==="
    ss -H -ltn
    echo "=== listen udp ==="
    ss -H -lun
    echo "=== ip addr ==="
    ip -4 -brief addr
    echo "=== routes ==="
    ip -4 route
    echo "=== snapd ==="
    if command -v snap >/dev/null 2>&1; then echo SNAPD_PRESENT; else echo SNAPD_ABSENT; fi
    echo "=== root fs ==="
    findmnt -n -o SOURCE,FSTYPE /
    echo "=== boot efi fs ==="
    findmnt -n -o SOURCE,FSTYPE /boot/efi
    echo "=== host keys ==="
    for k in /etc/ssh/ssh_host_*_key; do
      if [ -e "$k" ]; then
        stat -c "%a %U %G %n" "$k" "$k.pub"
      else
        echo NO_HOST_KEY
      fi
    done
    ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null || ssh-keygen -lf /etc/ssh/ssh_host_rsa_key.pub 2>/dev/null || echo NO_FINGERPRINT
    echo "=== initramfs dm-mod ==="
    if command -v lsinitramfs >/dev/null 2>&1; then
      lsinitramfs "/boot/initrd.img-$(uname -r)" 2>&1 | grep -m1 "dm-mod" || echo NO_DM_MOD
    else
      echo NO_LSINITRAMFS
    fi
    echo "=== grub root ==="
    grep -m1 -E "^[[:space:]]*linux[[:space:]]" /boot/grub/grub.cfg || echo NO_GRUB_LINUX
    echo "=== kernel cmdline ==="
    cat /proc/cmdline
    echo "=== boot files ==="
    stat -c "%a %U %n %s" /boot/vmlinuz-* /boot/initrd.img-* /boot/grub/grub.cfg
    echo "=== netplan ==="
    test -f /etc/netplan/00-xbits-static.yaml && echo NETPLAN_PRESENT
    echo "=== networkd ==="
    systemctl is-enabled systemd-networkd
    systemctl is-active systemd-networkd
    echo "=== resolv ==="
    cat /etc/resolv.conf
    echo "=== dns resolve ==="
    getent hosts example.com || echo DNS_RESOLVE_FAIL
    echo "=== hostname ==="
    cat /etc/hostname
    echo "=== id ==="
    id
    echo "=== docker ==="
    docker info --format "{{.ServerVersion}}" || echo DOCKER_INFO_FAILED
    docker images --format "{{.Repository}}:{{.Tag}}" || echo DOCKER_IMAGES_FAILED
    docker compose version || echo DOCKER_COMPOSE_FAILED
    systemctl is-enabled docker.service || echo DOCKER_SERVICE_NOT_ENABLED
    systemctl is-enabled xbits-docker-import.service || echo IMPORT_SERVICE_NOT_ENABLED
    systemctl show -p Result --value xbits-docker-import.service || echo IMPORT_RESULT_MISSING
    if [ -f /var/lib/xbits/docker-bundle/docker-compose.yaml ]; then echo COMPOSE_PRESENT; else echo COMPOSE_MISSING; fi
    if [ -f /var/lib/xbits/docker-import.done ]; then echo IMPORT_MARKER_PRESENT; else echo IMPORT_MARKER_MISSING; fi
    echo "tar_count=$(ls -1 /var/lib/xbits/docker-bundle/*.tar 2>/dev/null | wc -l)"
    ls -l /var/lib/xbits/docker-bundle || echo BUNDLE_MISSING

    echo "=== arks ==="
    if [ -x /opt/xbits/arks ]; then echo ARKS_EXECUTABLE_PRESENT; else echo ARKS_EXECUTABLE_MISSING; fi
    stat -c "arks_mode=%a arks_owner=%U:%G" /opt/xbits/arks 2>/dev/null || echo ARKS_STAT_FAILED
    systemctl is-enabled xbits-arks.service || echo ARKS_SERVICE_NOT_ENABLED
    systemctl show -p ActiveState --value xbits-arks.service || echo ARKS_ACTIVESTATE_MISSING
    systemctl show -p Result --value xbits-arks.service || echo ARKS_RESULT_MISSING
    systemctl cat xbits-arks.service | grep -E "^ExecStart=" || echo ARKS_EXECSTART_MISSING

    echo "=== preinstall package ==="
    dpkg-query -W -f="\${Package} \${Version} \${Status}\n" xbits-preinstall-selftest 2>/dev/null || echo PREINSTALL_PKG_MISSING
    if [ -f /usr/share/xbits-preinstall-selftest/marker.txt ]; then
      cat /usr/share/xbits-preinstall-selftest/marker.txt
    else
      echo PREINSTALL_MARKER_MISSING
    fi
    echo "=== preinstall deps ==="
    dpkg-query -W -f="\${Package} \${Version} \${Status}\n" hello xxd 2>/dev/null || echo PREINSTALL_DEPS_MISSING
    echo "=== preinstall files ==="
    stat -c "%a %U %G %n" \
      /opt/xbits/selftest/bin/xbits-preinstall-true \
      /opt/xbits/selftest/lib/libxbits_selftest.so.1.0.0
    readlink /opt/xbits/selftest/lib/libxbits_selftest.so.1
    readlink /opt/xbits/selftest/lib/libxbits_selftest.so
    sha256sum \
      /opt/xbits/selftest/bin/xbits-preinstall-true \
      /opt/xbits/selftest/lib/libxbits_selftest.so.1.0.0
    if [ -x /opt/xbits/selftest/bin/xbits-preinstall-true ]; then
      echo PREINSTALL_FILE_EXEC_OK
    else
      echo PREINSTALL_FILE_EXEC_MISSING
    fi
    ldconfig -p | grep -F "libxbits_selftest.so.1" || echo LDCONFIG_SELFTEST_MISSING
    echo "=== disk ==="
    lsblk -b -o NAME,SIZE,TYPE,PTTYPE,PARTTYPENAME,FSTYPE,MOUNTPOINTS
  ' > "$EVIDENCE" 2>&1 || die "证据采集失败（SSH 命令返回非零）；详见 $EVIDENCE"

stop_qemu
trap - EXIT

# --- 断言 ---
FAILED_LIST=$(awk '/=== failed units ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" \
  | grep -E '\.(service|socket|mount|timer)') || FAILED_LIST=""
PORTS=$(awk '/=== listen sockets ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" \
  | awk '{print $4}' | sed 's#.*:##' | sort -un | tr '\n' ' ')
PORTS=${PORTS% }
UDP_PORTS=$(awk '/=== listen udp ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" \
  | awk '{print $4}' | sed 's#.*:##' | sort -un | tr '\n' ' ')
UDP_PORTS=${UDP_PORTS% }
SNAPD_STATE=$(grep -oE 'SNAPD_(PRESENT|ABSENT)' "$EVIDENCE" | head -1) || SNAPD_STATE=""
ROOT_LINE=$(awk '/=== root fs ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" | head -1) || ROOT_LINE=""
ESP_LINE=$(awk '/=== boot efi fs ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" | head -1) || ESP_LINE=""
IP_LINE=$(awk '/=== ip addr ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") || IP_LINE=""
ROUTE_LINE=$(awk '/=== routes ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") || ROUTE_LINE=""
HOSTKEY_LINES=$(awk '/=== host keys ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") || HOSTKEY_LINES=""
GRUB_LINE=$(awk '/=== grub root ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" | head -1) || GRUB_LINE=""
CMDLINE=$(awk '/=== kernel cmdline ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" | head -1) || CMDLINE=""
BOOT_LINES=$(awk '/=== boot files ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") || BOOT_LINES=""
RESOLV_LINE=$(awk '/=== resolv ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" | tr '\n' ' ') \
  || RESOLV_LINE=""
DNS_LINE=$(awk '/=== dns resolve ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") || DNS_LINE=""
ID_LINE=$(awk '/=== id ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" | head -1) || ID_LINE=""
DOCKER_LINES=$(awk '/=== docker ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") || DOCKER_LINES=""
ARKS_LINES=$(awk '/=== arks ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") || ARKS_LINES=""
PREINSTALL_LINES=$(awk '/=== preinstall package ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") \
  || PREINSTALL_LINES=""
PREINSTALL_DEPS_LINES=$(awk '/=== preinstall deps ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") \
  || PREINSTALL_DEPS_LINES=""
PREINSTALL_FILES_LINES=$(awk '/=== preinstall files ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") \
  || PREINSTALL_FILES_LINES=""
DISK_LINES=$(awk '/=== disk ===/{f=1;next} /===/{f=0} f' "$EVIDENCE") || DISK_LINES=""

NETPLAN="no"
if grep -q 'NETPLAN_PRESENT' "$EVIDENCE"; then
  NETPLAN="yes"
fi
# netplan 文件为 0600 root，普通用户不可读；内容由安装器 root 回读到串口日志。
NETPLAN_LOG="no"
if grep -qE 'netplan\| *addresses: \[10\.0\.2\.16/24\]' "$INSTALL_LOG" \
  && grep -qE 'netplan\| *via: 10\.0\.2\.2' "$INSTALL_LOG" \
  && grep -qE 'netplan\| *addresses: \[10\.0\.2\.3\]' "$INSTALL_LOG" \
  && grep -qE 'netplan\| *macaddress: "' "$INSTALL_LOG"; then
  NETPLAN_LOG="yes"
fi
# dm-mod：安装器在生成 initramfs 后核验（initramfs 内含或内核内建）并写串口日志。
DM_MOD="no"
if grep -qE 'dm-mod 可用性: initramfs=yes|dm-mod 可用性: .*config_builtin=yes' "$INSTALL_LOG"; then
  DM_MOD="yes"
fi
NETWORKD="unknown"
NETWORKD_LINE=$(awk '/=== networkd ===/{f=1;next} /===/{f=0} f' "$EVIDENCE" | tr '\n' ' ') \
  || NETWORKD_LINE=""
if [[ -n ${NETWORKD_LINE:-} ]]; then
  NETWORKD=$NETWORKD_LINE
fi

# grub.cfg 与 /proc/cmdline 的 root= 必须一致且指向 vg_xbits/lv_root。
GRUB_ROOT=$(grep -oE 'root=[^ ]+' <<< "$GRUB_LINE" | head -1) || GRUB_ROOT=""
CMDLINE_ROOT=$(grep -oE 'root=[^ ]+' <<< "$CMDLINE" | head -1) || CMDLINE_ROOT=""
DEFAULT_ROUTE=""
DEFAULT_ROUTE=$(grep -m1 '^default ' <<< "$ROUTE_LINE") || DEFAULT_ROUTE=""

{
  printf 'console_login: %s\n' "$CONSOLE_OK"
  printf 'ssh_login: %s\n' "$SSH_OK"
  printf 'login_user: root\n'
  printf 'ssh_login_id: %s\n' "${ID_LINE:-unknown}"
  printf 'preinstall_package: %s\n' "$(printf '%s' "$PREINSTALL_LINES" | head -1)"
  printf 'preinstall_deps: %s\n' "$(printf '%s' "$PREINSTALL_DEPS_LINES" | tr '\n' ';')"
  printf 'preinstall_files: mode/owner/symlinks/exec/ldconfig/sha256 all verified\n'
  printf 'docker_import: images loaded, tar removed, compose kept, marker present\n'
  printf 'docker_server: %s\n' "$(printf '%s\n' "$DOCKER_LINES" | head -1)"
  printf 'ebpf_selftest: pass\n'
  printf 'ebpf_selftest_markers: FEATURE_PROBE_OK,PROG_LOAD_OK,XDP_NATIVE_VETH_OK,XDP_NATIVE_VETH_DETACH_OK,EBPF_SELFTEST_OK\n'
  printf 'ssh_host_fingerprint: %s\n' "$SSH_FP"
  printf 'failed_units: %s\n' "${FAILED_LIST:-none}"
  printf 'listen_ports: %s\n' "${PORTS:-none}"
  printf 'listen_udp_ports: %s\n' "${UDP_PORTS:-none}"
  printf 'snapd_on_target: %s\n' "${SNAPD_STATE:-unknown}"
  printf 'root_fs: %s\n' "${ROOT_LINE:-unknown}"
  printf 'esp_fs: %s\n' "${ESP_LINE:-unknown}"
  printf 'grub_root: %s\n' "${GRUB_ROOT:-unknown}"
  printf 'cmdline_root: %s\n' "${CMDLINE_ROOT:-unknown}"
  printf 'ip_addr: %s\n' "$(printf '%s' "$IP_LINE" | tr '\n' ';')"
  printf 'default_route: %s\n' "${DEFAULT_ROUTE:-none}"
  printf 'initramfs_dm_mod: %s\n' "$DM_MOD"
  printf 'netplan: %s\n' "$NETPLAN"
  printf 'netplan_content_from_install_log: %s\n' "$NETPLAN_LOG"
  printf 'networkd: %s\n' "$NETWORKD"
  printf 'resolv_conf: %s\n' "${RESOLV_LINE:-unknown}"
  printf 'dns_resolve: %s\n' "$(printf '%s' "$DNS_LINE" | tr '\n' ';')"
  printf 'login_log_bytes: %s\n' "$(stat -c %s "$LOGIN_LOG" 2>/dev/null || echo 0)"
  printf 'note: QEMU/TCG 数据仅作参考，不作 FP-04/FP-05 验收\n'
} >> "$REPORT"

if [[ $SNAPD_STATE == "SNAPD_PRESENT" ]]; then
  die "安装后目标系统存在 snapd，违反 FP-01（分层豁免外溢）"
fi
if ! printf '%s' "$ID_LINE" | grep -qE '^uid=0\(root\)'; then
  die "SSH 登录用户不是 root（uid=0）: ${ID_LINE:-unknown}"
fi
if printf '%s' "$PREINSTALL_LINES" | grep -q 'PREINSTALL_.*MISSING'; then
  die "合成预装包未安装或标记文件缺失: $(printf '%s' "$PREINSTALL_LINES" | tr '\n' ' ')"
fi
if ! printf '%s' "$PREINSTALL_LINES" | grep -qE 'xbits-preinstall-selftest .* install ok installed'; then
  die "合成预装包状态不是 install ok installed: $(printf '%s' "$PREINSTALL_LINES" | tr '\n' ' ')"
fi
if ! printf '%s' "$PREINSTALL_LINES" | grep -qx 'xbits-preinstall-channel-ok'; then
  die "预装包标记文件内容不符: $(printf '%s' "$PREINSTALL_LINES" | tr '\n' ' ')"
fi
if printf '%s' "$PREINSTALL_DEPS_LINES" | grep -q 'PREINSTALL_DEPS_MISSING'; then
  die "自动补齐的依赖包未安装: $(printf '%s' "$PREINSTALL_DEPS_LINES" | tr '\n' ' ')"
fi
if ! printf '%s' "$PREINSTALL_DEPS_LINES" | grep -qE 'hello .* install ok installed'; then
  die "依赖包 hello 未正确安装: $(printf '%s' "$PREINSTALL_DEPS_LINES" | tr '\n' ' ')"
fi
if ! printf '%s' "$PREINSTALL_DEPS_LINES" | grep -qE 'xxd .* install ok installed'; then
  die "Recommends 依赖包 xxd 未正确安装: $(printf '%s' "$PREINSTALL_DEPS_LINES" | tr '\n' ' ')"
fi
if ! grep -qF 'target-forbidden 复验通过' "$INSTALL_LOG"; then
  die "安装器未完成预装 deb 后的 target-forbidden 复验"
fi
# 预装文件目录：权限属主、符号链接链、可执行位、ldconfig 与 SHA256 一致性。
if ! printf '%s\n' "$PREINSTALL_FILES_LINES" \
  | grep -qxF '755 root root /opt/xbits/selftest/bin/xbits-preinstall-true'; then
  die "预装可执行文件缺失或权限/属主不符: $(printf '%s' "$PREINSTALL_FILES_LINES" | tr '\n' ' ')"
fi
if ! printf '%s\n' "$PREINSTALL_FILES_LINES" \
  | grep -qxF '644 root root /opt/xbits/selftest/lib/libxbits_selftest.so.1.0.0'; then
  die "预装 .so 缺失或权限/属主不符: $(printf '%s' "$PREINSTALL_FILES_LINES" | tr '\n' ' ')"
fi
if ! printf '%s\n' "$PREINSTALL_FILES_LINES" | grep -qxF 'libxbits_selftest.so.1.0.0'; then
  die "符号链接 libxbits_selftest.so.1 目标不符"
fi
if ! printf '%s\n' "$PREINSTALL_FILES_LINES" | grep -qxF 'libxbits_selftest.so.1'; then
  die "符号链接 libxbits_selftest.so 目标不符"
fi
if ! printf '%s\n' "$PREINSTALL_FILES_LINES" | grep -qF 'PREINSTALL_FILE_EXEC_OK'; then
  die "预装二进制缺少可执行位: $(printf '%s' "$PREINSTALL_FILES_LINES" | tr '\n' ' ')"
fi
if printf '%s\n' "$PREINSTALL_FILES_LINES" | grep -q 'LDCONFIG_SELFTEST_MISSING'; then
  die "ldconfig -p 未找到 libxbits_selftest.so.1"
fi
if ! printf '%s\n' "$PREINSTALL_FILES_LINES" | grep -q 'libxbits_selftest\.so\.1'; then
  die "ldconfig -p 输出缺少 libxbits_selftest.so.1"
fi
for marker in '预装文件完整性校验通过' '预装文件安装完成' 'ldconfig 完成'; do
  if ! grep -qF "$marker" "$INSTALL_LOG"; then
    die "安装日志缺少预装文件/ldconfig 标记: $marker"
  fi
done
for rel in opt/xbits/selftest/bin/xbits-preinstall-true \
  opt/xbits/selftest/lib/libxbits_selftest.so.1.0.0; do
  expected_sha=$(grep -F "预装文件: $rel sha256=" "$INSTALL_LOG" | head -1 \
    | sed 's/.*sha256=\([0-9a-f]\{64\}\).*/\1/')
  actual_sha=$(printf '%s\n' "$PREINSTALL_FILES_LINES" | awk -v p="/$rel" '$2 == p { print $1 }' | head -1)
  if [[ -z $expected_sha || $actual_sha != "$expected_sha" ]]; then
    die "预装文件 SHA256 与安装日志不一致: $rel（日志=${expected_sha:-空}，实际=${actual_sha:-空}）"
  fi
done
if ! grep -qF 'Docker 镜像 bundle 已复制' "$INSTALL_LOG"; then
  die "安装器未复制 Docker 镜像 bundle 到目标系统"
fi
if printf '%s\n' "$DOCKER_LINES" | grep -q 'DOCKER_INFO_FAILED'; then
  die "dockerd 不可用（docker info 失败）"
fi
if ! printf '%s\n' "$DOCKER_LINES" | grep -qE '^[0-9]+\.[0-9]+'; then
  die "docker server 版本输出异常: $(printf '%s' "$DOCKER_LINES" | tr '\n' ' ')"
fi
if ! printf '%s\n' "$DOCKER_LINES" | grep -qx 'xbits-docker-selftest:1.0'; then
  die "首启导入未 load 合成测试镜像 xbits-docker-selftest:1.0"
fi
if printf '%s\n' "$DOCKER_LINES" | grep -q 'DOCKER_COMPOSE_FAILED'; then
  die "docker compose 插件不可用"
fi
if (( $(printf '%s\n' "$DOCKER_LINES" | grep -c '^enabled$') < 2 )); then
  die "docker.service 或 xbits-docker-import.service 未启用: $(printf '%s' "$DOCKER_LINES" | tr '\n' ' ')"
fi
if ! printf '%s\n' "$DOCKER_LINES" | grep -qx 'success'; then
  die "xbits-docker-import.service 结果不是 success"
fi
if ! printf '%s\n' "$DOCKER_LINES" | grep -qx 'COMPOSE_PRESENT'; then
  die "Docker compose 未保留在 /var/lib/xbits/docker-bundle"
fi
if ! printf '%s\n' "$DOCKER_LINES" | grep -qx 'IMPORT_MARKER_PRESENT'; then
  die "缺少 Docker 导入成功标记"
fi
if ! printf '%s\n' "$DOCKER_LINES" | grep -qx 'tar_count=0'; then
  die "导入成功后镜像 tar 未被删除: $(printf '%s' "$DOCKER_LINES" | tr '\n' ' ')"
fi

if [[ -n $FAILED_LIST ]]; then
  die "目标系统存在失败服务: $(printf '%s' "$FAILED_LIST" | tr '\n' ' ')"
fi

# arks 自启动：二进制必须在其真实安装路径 /opt/xbits/arks（可执行），服务必须已启用；
# 未提供 /etc/default/arks 时服务应为 inactive（跳过），不得为 failed。
if ! printf '%s\n' "$ARKS_LINES" | grep -qx 'ARKS_EXECUTABLE_PRESENT'; then
  die "arks 未安装到可执行路径 /opt/xbits/arks: $(printf '%s' "$ARKS_LINES" | tr '\n' ' ')"
fi
if ! printf '%s\n' "$ARKS_LINES" | grep -q 'arks_mode=755'; then
  die "arks 权限不是 755: $(printf '%s' "$ARKS_LINES" | tr '\n' ' ')"
fi
if ! printf '%s\n' "$ARKS_LINES" | grep -qx 'enabled'; then
  die "xbits-arks.service 未启用: $(printf '%s' "$ARKS_LINES" | tr '\n' ' ')"
fi
if printf '%s\n' "$ARKS_LINES" | grep -qE 'ARKS_ACTIVESTATE_MISSING|ARKS_RESULT_MISSING'; then
  die "无法读取 xbits-arks.service 状态: $(printf '%s' "$ARKS_LINES" | tr '\n' ' ')"
fi
# CI 未提供 /etc/default/arks：ActiveState 必须精确为 inactive（跳过），不能是 failed/activating。
if ! printf '%s\n' "$ARKS_LINES" | grep -qx 'inactive'; then
  die "xbits-arks.service 未配置时应为 inactive: $(printf '%s' "$ARKS_LINES" | tr '\n' ' ')"
fi
if printf '%s\n' "$ARKS_LINES" | grep -qx 'failed'; then
  die "xbits-arks.service 处于 failed（未提供配置时应为 inactive）"
fi
if printf '%s\n' "$ARKS_LINES" | grep -q 'ARKS_EXECSTART_MISSING'; then
  die "无法读取 xbits-arks.service 的 ExecStart"
fi
# ExecStart 必须整行指向 /opt/xbits/arks（不接受仅注释命中）。
if ! printf '%s\n' "$ARKS_LINES" | grep -qE '^ExecStart=.*exec /opt/xbits/arks'; then
  die "xbits-arks.service ExecStart 未整行指向 /opt/xbits/arks: $(printf '%s' "$ARKS_LINES" | tr '\n' ' ')"
fi
if ! printf '%s\n' $PORTS | grep -qx '22'; then
  die "目标系统未监听 TCP 22（SSH 未就绪）；实际: ${PORTS:-none}"
fi
NON_22=$(printf '%s\n' $PORTS | grep -vx '22' | grep -v '^$') || NON_22=""
if [[ -n $NON_22 ]]; then
  die "目标系统监听了非 22 的 TCP 端口: $(printf '%s' "$NON_22" | tr '\n' ' ')"
fi
if [[ -n $UDP_PORTS ]]; then
  die "目标系统存在 UDP 监听端口（应无）: $UDP_PORTS"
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
if ! printf '%s' "$IP_LINE" | grep -q "$STATIC_IP"; then
  die "静态 IP $STATIC_IP 未生效: ${IP_LINE:-none}"
fi
if ! printf '%s' "$ROUTE_LINE" | grep -qE "^default via ${STATIC_GW}([[:space:]]|$)"; then
  die "默认路由未指向 $STATIC_GW: $ROUTE_LINE"
fi
if [[ $NETPLAN_LOG != "yes" ]]; then
  die "安装器回读的 netplan 内容未包含 10.0.2.16/24、via 10.0.2.2、DNS 10.0.2.3 或 MAC 匹配"
fi
if [[ $DNS_LINE == *DNS_RESOLVE_FAIL* ]] || ! printf '%s' "$DNS_LINE" | grep -q 'example\.com'; then
  die "DNS 解析失败（resolv.conf/networkd 未生效）: ${DNS_LINE:-none}"
fi
if [[ $DM_MOD != "yes" ]]; then
  die "安装器未确认 dm-mod 可用（initramfs 内含或内核内建），LVM 根启动前提不满足"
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
if ! printf '%s' "$RESOLV_LINE" | grep -q "$STATIC_DNS"; then
  die "resolv.conf 未写入安装时输入的 DNS: ${RESOLV_LINE:-none}"
fi
# P1：安装后系统必须存在唯一 host key，权限正确，且镜像内不存在（verify-iso 断言）。
if [[ $HOSTKEY_LINES == *NO_HOST_KEY* ]]; then
  die "安装后系统缺少 SSH host key"
fi
if ! printf '%s\n' "$HOSTKEY_LINES" | grep -qE '^600 root root /etc/ssh/ssh_host_[a-z0-9]+_key$'; then
  die "SSH host 私钥不存在或权限不是 600 root: $(printf '%s' "$HOSTKEY_LINES" | tr '\n' ' ')"
fi
if ! printf '%s\n' "$HOSTKEY_LINES" | grep -qE '^644 root root /etc/ssh/ssh_host_[a-z0-9]+_key\.pub$'; then
  die "SSH host 公钥不存在或权限不是 644 root: $(printf '%s' "$HOSTKEY_LINES" | tr '\n' ' ')"
fi
if ! printf '%s\n' "$HOSTKEY_LINES" | grep -q 'SHA256:'; then
  die "未能获取 SSH host key 指纹"
fi
# AUD-4：grub.cfg 与内核命令行 root 指向 LVM 逻辑卷，且两者一致。
if ! printf '%s' "$GRUB_ROOT" | grep -qE 'root=/dev/(mapper/)?vg_xbits[-/]lv_root'; then
  die "grub.cfg root 不是 vg_xbits/lv_root: ${GRUB_ROOT:-unknown}"
fi
if [[ "$GRUB_ROOT" != "$CMDLINE_ROOT" ]]; then
  die "grub.cfg root ($GRUB_ROOT) 与内核命令行 root ($CMDLINE_ROOT) 不一致"
fi
# AUD-4：GPT + ESP 实际 512MiB。
if ! printf '%s' "$DISK_LINES" | grep -qE '(^|[^a-z0-9])vda[[:space:]]+[0-9]+[[:space:]]+disk[[:space:]]+gpt'; then
  die "磁盘不是 GPT 分区表: $(printf '%s' "$DISK_LINES" | tr '\n' ' ')"
fi
if ! printf '%s' "$DISK_LINES" | grep -qE 'vda1[[:space:]]+536870912[[:space:]]+part[[:space:]]+gpt[[:space:]]+EFI System'; then
  die "ESP 不是 512MiB 的 EFI System 分区: $(printf '%s' "$DISK_LINES" | tr '\n' ' ')"
fi
if ! printf '%s' "$DISK_LINES" | grep -qE 'vda2[[:space:]]+[0-9]+[[:space:]]+part[[:space:]]+gpt[[:space:]]+Linux LVM'; then
  die "第二分区不是 Linux LVM: $(printf '%s' "$DISK_LINES" | tr '\n' ' ')"
fi
if ! printf '%s' "$BOOT_LINES" | grep -q 'initrd.img-'; then
  die "目标系统 /boot 缺少 initramfs（LVM 根无法启动）"
fi
if ! printf '%s' "$BOOT_LINES" | grep -q 'grub.cfg'; then
  die "目标系统 /boot/grub/grub.cfg 缺失"
fi
if ! printf '%s' "$BOOT_LINES" | grep -q 'vmlinuz-'; then
  die "目标系统 /boot 缺少内核镜像"
fi
if ! grep -qF 'ESP 引导文件就位' "$INSTALL_LOG"; then
  # ESP 以 umask=0077 挂载，普通用户无法读取；改由安装器（root）在串口日志中确认。
  die "安装阶段未确认 ESP 引导产物（EFI/BOOT/BOOTX64.EFI + EFI/Xbits/grubx64.efi）"
fi

log "安装与双登录验证通过（console=ok, ssh=ok, ports=$PORTS, root=$ROOT_LINE）"
printf 'qemu_install_login: PASS (console=ok, ssh=ok, ports=%s, root=%s, ip=%s, snapd=%s)\n' \
  "$PORTS" "$ROOT_LINE" "$STATIC_IP" "${SNAPD_STATE:-unknown}"
