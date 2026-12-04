#!/usr/bin/env bash
# 校验【安装后目标系统】不含禁用组件（FP-01 分层口径，AUD-5）。
#
# 构建期与产物期共用本脚本 + 同一份 target-forbidden.txt，避免两处各写一套
# 路径/包名导致漂移漏检。
#
# 用法：
#   verify-target-clean.sh --root <目标 rootfs 目录> --list <target-forbidden.txt>
#   verify-target-clean.sh --squashfs <目标层 squashfs> --list <target-forbidden.txt>
#
# 检查两类：
#   pkg  ：dpkg status 中不得出现该包（含 Status: ... config-files 的卸载残留）
#   path ：目标层不得存在该绝对路径（按前缀匹配）
# 失败即非零退出。本地禁止运行。
set -Eeuo pipefail

ROOT_DIR=""
SQUASHFS=""
LIST_FILE=""

die() {
  printf '[target-clean] ERROR: %s\n' "$*" >&2
  exit 1
}

log() {
  printf '[target-clean] %s\n' "$*"
}

usage() {
  printf '用法: %s (--root DIR | --squashfs FILE) --list FILE\n' "$0" >&2
}

while (( $# > 0 )); do
  case $1 in
    --root)
      ROOT_DIR=${2:-}
      shift 2
      ;;
    --squashfs)
      SQUASHFS=${2:-}
      shift 2
      ;;
    --list)
      LIST_FILE=${2:-}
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

[[ -n $LIST_FILE ]] || { usage; die "--list 必填"; }
[[ -f $LIST_FILE ]] || die "禁用清单不存在: $LIST_FILE"
if [[ -n $ROOT_DIR && -n $SQUASHFS ]]; then
  die "--root 与 --squashfs 只能二选一"
fi
if [[ -z $ROOT_DIR && -z $SQUASHFS ]]; then
  usage
  die "必须指定 --root 或 --squashfs"
fi
if [[ -n $ROOT_DIR ]]; then
  [[ -d $ROOT_DIR ]] || die "目标 rootfs 不存在: $ROOT_DIR"
else
  [[ -f $SQUASHFS ]] || die "squashfs 不存在: $SQUASHFS"
  command -v unsquashfs >/dev/null 2>&1 || die "缺少命令: unsquashfs"
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# 统一解析：剥离行内 `#` 注释与首尾空白，输出 "kind<TAB>value"。
# 清单允许行内注释（人读理由），解析必须与其它清单保持一致。
parse_list() {
  awk '{
    sub(/#.*/, "");
    gsub(/\r/, "");
    gsub(/^[ \t]+|[ \t]+$/, "");
    if (length($0) > 0) print
  }' "$LIST_FILE"
}

# 取出目标层的 dpkg status 与文件路径视图（两种模式统一为文本，后续检查同构）。
if [[ -n $ROOT_DIR ]]; then
  STATUS_FILE="$ROOT_DIR/var/lib/dpkg/status"
  [[ -f $STATUS_FILE ]] || die "目标 rootfs 缺少 var/lib/dpkg/status"
  PATHS_FILE="$TMP_DIR/paths.txt"
  # 只需覆盖清单里出现的路径前缀，直接按清单探测，避免全盘遍历（rootfs 可能很大）。
  : > "$PATHS_FILE"
  while IFS= read -r line; do
    read -r kind value _rest <<< "$line"
    if [[ $kind == "path" && -e "$ROOT_DIR$value" ]]; then
      printf '%s\n' "$value" >> "$PATHS_FILE"
    fi
  done < <(parse_list)
  SOURCE_LABEL="rootfs:$ROOT_DIR"
else
  unsquashfs -cat "$SQUASHFS" var/lib/dpkg/status > "$TMP_DIR/status" \
    || die "目标层缺少 var/lib/dpkg/status"
  STATUS_FILE="$TMP_DIR/status"
  PATHS_FILE="$TMP_DIR/paths.txt"
  # -ll 输出形如 "squashfs-root/usr/bin/x"；去掉根前缀后按绝对路径比对。
  unsquashfs -ll "$SQUASHFS" | awk '{ print $NF }' | sed 's#^squashfs-root##' > "$PATHS_FILE"
  SOURCE_LABEL="squashfs:$SQUASHFS"
fi

# 解析 dpkg status：记录每个包名及其 Status 行（用于识别 config-files 残留）。
awk '
  /^Package: / { pkg = substr($0, 10) }
  /^Status: /  { print pkg "\t" substr($0, 9) }
' "$STATUS_FILE" > "$TMP_DIR/status.tsv"

failures=0
checked=0

while IFS= read -r line; do
  read -r kind value extra <<< "$line"
  [[ -n ${value:-} ]] || die "禁用清单行字段不足: $line"
  [[ -z ${extra:-} ]] || die "禁用清单行字段过多: $line"
  checked=$((checked + 1))
  case $kind in
    pkg)
      # 任何状态（含 config-files）都算命中：目标系统不应留下 snapd 的卸载残留。
      if hit=$(awk -F'\t' -v p="$value" '$1 == p { print; exit }' "$TMP_DIR/status.tsv") \
        && [[ -n ${hit:-} ]]; then
        printf 'FAIL: 目标层存在禁用包 %s（dpkg: %s）\n' "$value" "$hit" >&2
        failures=$((failures + 1))
      fi
      ;;
    path)
      if hit=$(awk -v p="$value" '
          BEGIN { p1 = p "/" }
          $0 == p || index($0, p1) == 1 { print; exit }
        ' "$PATHS_FILE") && [[ -n ${hit:-} ]]; then
        printf 'FAIL: 目标层存在禁用路径 %s（命中 %s）\n' "$value" "$hit" >&2
        failures=$((failures + 1))
      fi
      ;;
    *)
      die "禁用清单未知类型 '$kind'（应为 pkg|path）"
      ;;
  esac
done < <(parse_list)

if (( checked == 0 )); then
  die "禁用清单为空"
fi
if (( failures > 0 )); then
  die "目标系统含 $failures 项禁用组件（$SOURCE_LABEL）"
fi

log "目标层干净：$checked 项禁用组件均未命中（$SOURCE_LABEL）"