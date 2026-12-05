#!/usr/bin/env bash
# 收集 build/preinstall-files/ 并按根镜像映射复制到 ISO，生成 SHA256/链接/权限清单。
#
# 用法：prepare-preinstall-files.sh --source DIR --iso-dir DIR --report FILE \
#         --forbidden-list FILE
# 产物：<iso-dir>/{SHA256SUMS,SYMLINKS.txt,MODES.txt} 与镜像文件；
#       报告含 files/bytes/symlinks（仅记录体积）。
# 路径安全：拒绝绝对路径、.. 越界、特殊文件；允许相对符号链接，拒绝绝对/越界链接。
set -Eeuo pipefail

SOURCE=""
ISO_DIR=""
REPORT=""
FORBIDDEN_LIST=""

log() {
  printf '[preinstall-files] %s\n' "$*" >&2
}

die() {
  printf '[preinstall-files] ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat >&2 <<'EOF'
用法: prepare-preinstall-files.sh --source DIR --iso-dir DIR --report FILE --forbidden-list FILE
EOF
}

while (( $# > 0 )); do
  case $1 in
    --source)
      SOURCE=${2:-}
      shift 2
      ;;
    --iso-dir)
      ISO_DIR=${2:-}
      shift 2
      ;;
    --report)
      REPORT=${2:-}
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

[[ -n $SOURCE && -n $ISO_DIR && -n $REPORT && -n $FORBIDDEN_LIST ]] || {
  usage
  die "--source/--iso-dir/--report/--forbidden-list 均为必填"
}
[[ -d $SOURCE ]] || die "预装文件目录不存在: $SOURCE"
[[ -f $FORBIDDEN_LIST ]] || die "禁用清单不存在: $FORBIDDEN_LIST"

safe_rel() {
  local rel=$1 part
  local -a parts=()
  [[ -n $rel ]] || return 1
  [[ $rel != /* ]] || return 1
  [[ $rel != *$'\n'* && $rel != *$'\t'* ]] || return 1
  IFS=/ read -r -a parts <<< "$rel"
  for part in "${parts[@]}"; do
    [[ -n $part && $part != "." && $part != ".." ]] || return 1
  done
}

is_forbidden_path() {
  local path=$1 line kind value extra
  while IFS= read -r line; do
    line=${line%%#*}
    line=${line%"${line##*[![:space:]]}"}
    [[ -z $line || $line == [[:space:]]* ]] && continue
    read -r kind value extra <<< "$line"
    [[ -z ${extra:-} ]] || die "禁用清单字段过多: $line"
    if [[ $kind == "path" ]] && [[ $path == "$value" || $path == "$value"/* ]]; then
      return 0
    fi
  done < "$FORBIDDEN_LIST"
  return 1
}

rm -rf "$ISO_DIR"
mkdir -p "$ISO_DIR"
SUM_TMP=$(mktemp)
LINK_TMP=$(mktemp)
MODE_TMP=$(mktemp)
trap 'rm -f "$SUM_TMP" "$LINK_TMP" "$MODE_TMP"' EXIT

files=0
symlinks=0
bytes=0
declare -A FILE_SET=()
declare -A SYMLINK_TARGETS=()
SYMLINK_RELS=()

# 第一遍：普通文件（建立 FILE_SET），目录跳过，符号链接暂存（需等文件集合完整）。
while IFS= read -r -d '' abs; do
  rel=${abs#"$SOURCE"/}
  top=${rel%%/*}
  case $top in
    README.md|.gitkeep|.gitignore|SHA256SUMS|SYMLINKS.txt|MODES.txt) continue ;;
  esac
  safe_rel "$rel" || die "非法预装文件路径（绝对路径/.. 越界/空组件）: $rel"
  dest_path="/$rel"
  if is_forbidden_path "$dest_path"; then
    die "预装文件路径命中 target-forbidden: $dest_path"
  fi

  if [[ -d $abs && ! -L $abs ]]; then
    continue
  elif [[ -L $abs ]]; then
    target=$(readlink -- "$abs") || die "无法读取符号链接: $rel"
    [[ -n $target ]] || die "空符号链接目标: $rel"
    [[ $target != /* ]] || die "拒绝绝对符号链接: $rel -> $target"
    [[ $target != *$'\n'* && $target != *$'\t'* ]] || die "符号链接目标含换行/制表符: $rel"
    SYMLINK_RELS+=("$rel")
    SYMLINK_TARGETS[$rel]=$target
  elif [[ -f $abs ]]; then
    mode=$(stat -c '%a' "$abs") || die "无法读取权限: $rel"
    if (( 8#$mode & 8#111 )); then
      out_mode=0755
    else
      out_mode=0644
    fi
    mkdir -p -- "$ISO_DIR/$(dirname -- "$rel")"
    cp -a -- "$abs" "$ISO_DIR/$rel" || die "复制文件失败: $rel"
    sum=$(sha256sum -- "$abs" | awk '{ print $1 }')
    printf '%s  %s\n' "$sum" "$rel" >> "$SUM_TMP"
    printf '%s %s\n' "$out_mode" "$rel" >> "$MODE_TMP"
    FILE_SET[$rel]=1
    bytes=$(( bytes + $(stat -c '%s' "$abs") ))
    files=$((files + 1))
  else
    die "拒绝特殊文件（设备/fifo/socket）: $rel"
  fi
done < <(find "$SOURCE" -mindepth 1 -print0 | sort -z)

# 第二遍：符号链接。解析后的最终目标必须在预装文件集合内（不允许借道预装树内
# 非预装路径指向系统文件，例如 ../../etc/passwd）。
for rel in "${SYMLINK_RELS[@]}"; do
  target=${SYMLINK_TARGETS[$rel]}
  link_dir=$(dirname -- "$SOURCE/$rel")
  resolved=$(realpath -m -- "$link_dir/$target") || die "无法解析符号链接: $rel"
  if [[ $resolved != "$SOURCE" && $resolved != "$SOURCE"/* ]]; then
    die "符号链接越界（指向预装树之外）: $rel -> $target"
  fi
  resolved_rel=${resolved#"$SOURCE"/}
  if [[ -z ${FILE_SET[$resolved_rel]:-} ]]; then
    die "符号链接目标不在预装文件集合内（可能指向系统路径）: $rel -> $target（解析到 $resolved_rel）"
  fi
  mkdir -p -- "$ISO_DIR/$(dirname -- "$rel")"
  cp -a -- "$SOURCE/$rel" "$ISO_DIR/$rel" || die "复制符号链接失败: $rel"
  printf '%s\t%s\n' "$rel" "$target" >> "$LINK_TMP"
  symlinks=$((symlinks + 1))
done

if (( files > 0 )); then
  sort -k2 -o "$SUM_TMP" "$SUM_TMP"
  sort -o "$MODE_TMP" "$MODE_TMP"
  cp "$SUM_TMP" "$ISO_DIR/SHA256SUMS"
else
  : > "$ISO_DIR/SHA256SUMS"
fi
sort -o "$LINK_TMP" "$LINK_TMP"
cp "$LINK_TMP" "$ISO_DIR/SYMLINKS.txt"
cp "$MODE_TMP" "$ISO_DIR/MODES.txt"

{
  printf 'files: %s\n' "$files"
  printf 'symlinks: %s\n' "$symlinks"
  printf 'bytes: %s\n' "$bytes"
} > "$REPORT"

if (( files == 0 && symlinks == 0 )); then
  # 空输入：不保留空 ISO 目录，避免产生无意义路径。
  rm -rf "$ISO_DIR"
  log "未提供预装文件（空输入）"
else
  log "预装文件: $files 个，符号链接 $symlinks 个，共 $bytes 字节（体积仅记录）"
fi
