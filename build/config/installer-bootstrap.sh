#!/bin/bash
# live 环境启动时准备 Subiquity 安装器（AUD-1）。
#
# 为什么在启动时做而不是构建时：snapd 需要运行中的内核/systemd 才能安装 snap，
# chroot 构建阶段无法执行 `snap install`。因此把「离线安装 snap + 启动安装器」
# 放到 live 启动的 systemd 单元里，并用串口日志留下可核验证据。
#
# 全程离线：只用 /var/lib/xbits-installer/snaps 内已校验的 .snap 文件，
# 使用 `snap install --dangerous`，不访问 store。
set -Eeuo pipefail

SNAP_DIR=/var/lib/xbits-installer/snaps
MARKER=/run/xbits-installer-ready

log() {
  printf '[xbits-installer] %s\n' "$*"
}

# 1) 等 snapd 完成自身初始化（classic 系统首次启动的 seed 是空的，很快）。
log "等待 snapd 就绪"
if ! timeout 180 snap wait system seed.loaded; then
  log "ERROR: snapd 在 180s 内未完成 seed.loaded"
  exit 1
fi

install_snap() {
  local name=$1
  shift
  local file
  file=$(find "$SNAP_DIR" -maxdepth 1 -type f -name "${name}_*.snap" -print -quit)
  if [[ -z $file ]]; then
    log "ERROR: 找不到 $name 的 snap 文件（$SNAP_DIR）"
    exit 1
  fi
  if snap list "$name" >/dev/null 2>&1; then
    log "$name 已安装，跳过"
    return 0
  fi
  log "离线安装 $name：$file"
  # 透传额外参数（subiquity 是 classic confinement 快照，离线安装必须 --classic）。
  snap install --dangerous "$@" "$file"
}

# 2) 依次安装 base / snapd / subiquity（base 必须先于依赖它的 snap）。
install_snap core24
install_snap snapd
install_snap subiquity --classic

# 3) 证据：把 snap list 打到串口日志，供 CI 断言「三组件可见」。
log "snap list 输出："
snap list

for name in core24 snapd subiquity; do
  if ! snap list "$name" >/dev/null 2>&1; then
    log "ERROR: snap list 中看不到 $name"
    exit 1
  fi
done
log "三组件已安装：core24 / snapd / subiquity"

# 4) 断言安装器启动入口存在，并把 /snap/bin 打到串口作为证据。
# subiquity-service 是 daemon app：入口在 snap 内部，不在 /snap/bin；
# 由 snapd 生成的 snap.subiquity.subiquity-service.service 启动（参数由 drop-in 改为 ttyS0）。
log "/snap/bin 内容："
ls -1 /snap/bin || true
if [[ ! -x /snap/subiquity/current/usr/bin/subiquity-service ]]; then
  log "ERROR: 缺少安装器入口 /snap/subiquity/current/usr/bin/subiquity-service"
  exit 1
fi
log "安装器入口存在：/snap/subiquity/current/usr/bin/subiquity-service"

touch "$MARKER"
log "安装器准备完成"