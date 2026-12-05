#!/usr/bin/env bash
# 解析预装 deb 的依赖闭包（Depends/Pre-Depends/Recommends），从官方 26.04 归档
# 下载缺失依赖，并用目标 rootfs 状态 + 本地池做离线模拟安装确认。
#
# 用法：resolve-preinstall-deps.sh --root DIR --preinstall-dir DIR --out-dir DIR \
#         --forbidden-list FILE
# 产物：<out-dir>/preinstall-deps/*.deb、SHA256SUMS、MANIFEST.txt、
#       preinstall-deps-report.txt、apt-download.log、apt-simulation.log
# 失败即非零退出（网络/签名/依赖/禁用组件冲突均显式失败）。仅 CI root 运行。
set -Eeuo pipefail

ROOT_DIR=""
PREINSTALL_DIR=""
OUT_DIR=""
FORBIDDEN_LIST=""

log() {
  printf '[preinstall-deps] %s\n' "$*" >&2
}

die() {
  printf '[preinstall-deps] ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat >&2 <<'EOF'
用法: resolve-preinstall-deps.sh --root DIR --preinstall-dir DIR --out-dir DIR --forbidden-list FILE
EOF
}

while (( $# > 0 )); do
  case $1 in
    --root)
      ROOT_DIR=${2:-}
      shift 2
      ;;
    --preinstall-dir)
      PREINSTALL_DIR=${2:-}
      shift 2
      ;;
    --out-dir)
      OUT_DIR=${2:-}
      shift 2
      ;;
    --forbidden-list)
      FORBIDDEN_LIST=${2:-}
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

[[ -n $ROOT_DIR && -n $PREINSTALL_DIR && -n $OUT_DIR && -n $FORBIDDEN_LIST ]] || {
  usage
  die "--root/--preinstall-dir/--out-dir/--forbidden-list 均为必填"
}
[[ -d $ROOT_DIR ]] || die "目标 rootfs 不存在: $ROOT_DIR"
[[ -d $PREINSTALL_DIR ]] || die "预装目录不存在: $PREINSTALL_DIR"
[[ -f $FORBIDDEN_LIST ]] || die "禁用清单不存在: $FORBIDDEN_LIST"
if (( EUID != 0 )); then
  die "需要 root（chroot/apt）"
fi
for cmd in chroot apt-get dpkg-deb dpkg-query dpkg-scanpackages sha256sum gzip; do
  command -v "$cmd" >/dev/null 2>&1 || die "缺少命令: $cmd（dpkg-scanpackages 需 dpkg-dev）"
done

DEPS_DIR="$OUT_DIR/preinstall-deps"
REPORT="$OUT_DIR/preinstall-deps-report.txt"
DOWNLOAD_LOG="$OUT_DIR/apt-download.log"
SIM_LOG="$OUT_DIR/apt-simulation.log"
rm -rf "$DEPS_DIR"
mkdir -p "$DEPS_DIR"
: > "$REPORT"
: > "$DOWNLOAD_LOG"
: > "$SIM_LOG"

mapfile -t DOWNSTREAM < <(find "$PREINSTALL_DIR" -maxdepth 1 -type f -name '*.deb' -print | sort)
if (( ${#DOWNSTREAM[@]} == 0 )); then
  {
    printf 'downstream_count: 0\n'
    printf 'dependency_count: 0\n'
    printf 'simulation: skipped (no downstream deb)\n'
  } > "$REPORT"
  log "无预装 deb（空输入），跳过依赖解析"
  exit 0
fi

log "下游预装 deb：${#DOWNSTREAM[@]} 个，开始依赖闭包解析"

# 目标 rootfs 内的临时路径（全部在打包前删除，不进入目标镜像）。
CHROOT_DEBS=/var/tmp/xbits-resolve-debs
CHROOT_DL_CACHE=/var/tmp/xbits-resolve-cache/archives
CHROOT_POOL=/var/tmp/xbits-offline-pool
CHROOT_LISTS=/var/tmp/xbits-offline-apt-lists
CHROOT_CACHE=/var/tmp/xbits-offline-apt-cache
rm -rf "$ROOT_DIR$CHROOT_DEBS" "$ROOT_DIR$CHROOT_DL_CACHE" "$ROOT_DIR$CHROOT_POOL" \
  "$ROOT_DIR$CHROOT_LISTS" "$ROOT_DIR$CHROOT_CACHE"
mkdir -p "$ROOT_DIR$CHROOT_DEBS" \
  "$ROOT_DIR$CHROOT_DL_CACHE/partial" \
  "$ROOT_DIR$CHROOT_POOL" \
  "$ROOT_DIR$CHROOT_LISTS/partial" \
  "$ROOT_DIR$CHROOT_CACHE/archives/partial"

CHROOT_PATHS=()
for deb in "${DOWNSTREAM[@]}"; do
  dpkg-deb --info "$deb" >/dev/null 2>&1 || die "预装 deb 格式非法: $deb"
  cp -- "$deb" "$ROOT_DIR$CHROOT_DEBS/"
  CHROOT_PATHS+=("$CHROOT_DEBS/${deb##*/}")
done

chroot "$ROOT_DIR" apt-get update >> "$DOWNLOAD_LOG" 2>&1 \
  || die "目标 rootfs apt-get update 失败（无法访问 26.04 官方归档）"

# 先取下载 URI（用于记录来源），再实际下载到隔离缓存。
chroot "$ROOT_DIR" apt-get -y -d --install-recommends --print-uris \
  -o "Dir::Cache::archives=$CHROOT_DL_CACHE" \
  install "${CHROOT_PATHS[@]}" >> "$DOWNLOAD_LOG" 2>&1 \
  || die "依赖闭包解析（--print-uris）失败，详见 $DOWNLOAD_LOG"

chroot "$ROOT_DIR" apt-get -y -d --install-recommends \
  -o "Dir::Cache::archives=$CHROOT_DL_CACHE" \
  install "${CHROOT_PATHS[@]}" >> "$DOWNLOAD_LOG" 2>&1 \
  || die "依赖下载失败（归档不可达或签名校验失败），详见 $DOWNLOAD_LOG"

mapfile -t DEP_DEBS < <(find "$ROOT_DIR$CHROOT_DL_CACHE" -maxdepth 1 -type f -name '*.deb' | sort)
log "下载缺失依赖：${#DEP_DEBS[@]} 个"

declare -A URL_OF=()
# --print-uris 行格式：'URL' 文件名 大小 校验；按“文件名”列建映射（epoch 包的
# 文件名带 %3a，而 URL 里的文件名不含 epoch，不能用 URL basename）。
URIS_FILE="$OUT_DIR/preinstall-deps-uris.txt"
sed -n "s/^'\([^']*\)' \([^ ]*\) .*/\1 \2/p" "$DOWNLOAD_LOG" > "$URIS_FILE"
while IFS= read -r url fname; do
  [[ -n $fname ]] || continue
  URL_OF[$fname]=$url
done < "$URIS_FILE"

for deb in "${DEP_DEBS[@]}"; do
  cp -- "$deb" "$DEPS_DIR/"
done

# 依赖清单（名称/版本/SHA256/来源 URL）。
: > "$DEPS_DIR/MANIFEST.txt"
for deb in "${DEP_DEBS[@]}"; do
  name=$(dpkg-deb -f "$deb" Package)
  version=$(dpkg-deb -f "$deb" Version)
  sum=$(sha256sum "$deb" | awk '{ print $1 }')
  source=${URL_OF[$(basename "$deb")]:-}
  [[ -n $source ]] || die "无法确定依赖来源 URL: ${deb##*/}（--print-uris 未给出）"
  printf '%s %s %s %s\n' "$name" "$version" "$sum" "$source" >> "$DEPS_DIR/MANIFEST.txt"
done
sort -k1,1 -k2,2 -o "$DEPS_DIR/MANIFEST.txt" "$DEPS_DIR/MANIFEST.txt"

if (( ${#DEP_DEBS[@]} > 0 )); then
  ( cd "$DEPS_DIR" && sha256sum -- *.deb > SHA256SUMS )
  sort -k2 -o "$DEPS_DIR/SHA256SUMS" "$DEPS_DIR/SHA256SUMS"
fi

# 构建本地离线池（下游 deb + 补齐依赖），并用目标状态做离线模拟安装。
for deb in "${DOWNSTREAM[@]}" "${DEP_DEBS[@]}"; do
  cp -- "$deb" "$ROOT_DIR$CHROOT_POOL/"
done
dpkg-scanpackages -m "$ROOT_DIR$CHROOT_POOL" /dev/null > "$ROOT_DIR$CHROOT_POOL/Packages" \
  || die "生成本地 Packages 索引失败"
printf 'deb [trusted=yes] file:%s ./\n' "$CHROOT_POOL" \
  > "$ROOT_DIR$CHROOT_POOL/sources.list"

SIM_OPTS=(
  -o "Dir::Etc::sourcelist=$CHROOT_POOL/sources.list"
  -o "Dir::Etc::sourceparts=-"
  -o "Dir::State::Lists=$CHROOT_LISTS"
  -o "Dir::Cache=$CHROOT_CACHE"
  -o "APT::Get::List-Cleanup=0"
  -o "Acquire::Languages=none"
)
chroot "$ROOT_DIR" apt-get "${SIM_OPTS[@]}" update >> "$SIM_LOG" 2>&1 \
  || die "本地离线池 apt-get update 失败"

CANDIDATE_NAMES=()
for deb in "${DOWNSTREAM[@]}"; do
  CANDIDATE_NAMES+=("$(dpkg-deb -f "$deb" Package)")
done

if ! chroot "$ROOT_DIR" apt-get "${SIM_OPTS[@]}" -s install -y --install-recommends \
  "${CANDIDATE_NAMES[@]}" >> "$SIM_LOG" 2>&1; then
  cat "$SIM_LOG" >&2
  die "离线模拟安装失败（依赖无法由预装池 + 目标状态满足），详见 $SIM_LOG"
fi
if grep -qE '^E: |Unable to correct problems|unmet dependencies|not going to be installed' "$SIM_LOG"; then
  cat "$SIM_LOG" >&2
  die "离线模拟安装存在未满足依赖，详见 $SIM_LOG"
fi
log "离线模拟安装通过（零未满足依赖）"

# 预装池（下游 + 依赖）与 target-forbidden 的包/路径冲突检查（构建期）。
for deb in "${DOWNSTREAM[@]}" "${DEP_DEBS[@]}"; do
  pkg=$(dpkg-deb -f "$deb" Package)
  while IFS= read -r line; do
    line=${line%%#*}
    line=${line%"${line##*[![:space:]]}"}
    [[ -z $line || $line == [[:space:]]* ]] && continue
    read -r kind value extra <<< "$line"
    [[ -z ${extra:-} ]] || die "禁用清单字段过多: $line"
    case $kind in
      pkg)
        [[ $pkg == "$value" ]] && die "预装池包含禁用包 $pkg（来自 ${deb##*/}）"
        ;;
      path)
        while IFS= read -r entry; do
          entry=${entry#.}
          if [[ $entry == "$value" || $entry == "$value"/* ]]; then
            die "预装池包含禁用路径 $entry（来自 ${deb##*/}）"
          fi
        done < <(dpkg-deb -c "$deb" | awk '{ print $NF }')
        ;;
      *)
        die "禁用清单未知类型: $kind"
        ;;
    esac
  done < "$FORBIDDEN_LIST"
done
log "预装池 target-forbidden 冲突检查通过"

# 生成审计报告与总字节数。
TOTAL_BYTES=0
for deb in "${DOWNSTREAM[@]}" "${DEP_DEBS[@]}"; do
  TOTAL_BYTES=$(( TOTAL_BYTES + $(stat -c %s "$deb") ))
done
{
  printf 'downstream_count: %s\n' "${#DOWNSTREAM[@]}"
  for deb in "${DOWNSTREAM[@]}"; do
    printf 'downstream: %s %s %s %s\n' \
      "$(dpkg-deb -f "$deb" Package)" "$(dpkg-deb -f "$deb" Version)" \
      "$(sha256sum "$deb" | awk '{ print $1 }')" "${deb##*/}"
  done
  printf 'dependency_count: %s\n' "${#DEP_DEBS[@]}"
  while read -r name version sum source; do
    [[ -n ${name:-} ]] || continue
    printf 'dependency: %s %s %s %s\n' "$name" "$version" "$sum" "$source"
  done < "$DEPS_DIR/MANIFEST.txt"
  printf 'simulation: PASS\n'
  printf 'total_preinstall_bytes: %s\n' "$TOTAL_BYTES"
} > "$REPORT"

# 清理目标 rootfs 内所有临时文件（依赖池/缓存不得进入目标镜像）。
rm -rf "$ROOT_DIR$CHROOT_DEBS" "$ROOT_DIR$CHROOT_DL_CACHE" "$ROOT_DIR$CHROOT_POOL" \
  "$ROOT_DIR$CHROOT_LISTS" "$ROOT_DIR$CHROOT_CACHE"
log "完成：下游 ${#DOWNSTREAM[@]} 个，补齐依赖 ${#DEP_DEBS[@]} 个（$TOTAL_BYTES 字节）"
