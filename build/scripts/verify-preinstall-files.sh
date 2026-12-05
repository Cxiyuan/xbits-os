#!/usr/bin/env bash
# 校验预装文件池完整性：SHA256SUMS / SYMLINKS.txt / MODES.txt 与实际文件集合一致，
# 路径与符号链接不得越界，不得包含特殊文件。
#
# 用法：verify-preinstall-files.sh --root DIR [--forbidden-list FILE]
# 该脚本同时被安装器（安装前校验）与 CI（产物/负向测试）使用。
set -Eeuo pipefail

ROOT_DIR=""
FORBIDDEN_LIST=""

die() {
  printf '[preinstall-files-verify] ERROR: %s\n' "$*" >&2
  exit 1
}

log() {
  printf '[preinstall-files-verify] %s\n' "$*" >&2
}

while (( $# > 0 )); do
  case $1 in
    --root)
      ROOT_DIR=${2:-}
      shift 2
      ;;
    --forbidden-list)
      FORBIDDEN_LIST=${2:-}
      shift 2
      ;;
    -h|--help)
      printf '用法: %s --root DIR [--forbidden-list FILE]\n' "$0" >&2
      exit 0
      ;;
    *)
      die "未知参数: $1"
      ;;
  esac
done

[[ -n $ROOT_DIR ]] || die "--root 必填"
[[ -d $ROOT_DIR ]] || die "预装文件池不存在: $ROOT_DIR"
ROOT_ABS=$(realpath -m -- "$ROOT_DIR")
for f in SHA256SUMS SYMLINKS.txt MODES.txt; do
  [[ -f "$ROOT_ABS/$f" ]] || die "预装文件池缺少 $f"
done
[[ -z $FORBIDDEN_LIST || -f $FORBIDDEN_LIST ]] || die "禁用清单不存在: $FORBIDDEN_LIST"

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

check_forbidden() {
  local path=$1 line kind value extra
  [[ -n $FORBIDDEN_LIST ]] || return 0
  while IFS= read -r line; do
    line=${line%%#*}
    line=${line%"${line##*[![:space:]]}"}
    [[ -z $line || $line == [[:space:]]* ]] && continue
    read -r kind value extra <<< "$line"
    [[ -z ${extra:-} ]] || die "禁用清单字段过多: $line"
    if [[ $kind == "path" ]] && [[ $path == "$value" || $path == "$value"/* ]]; then
      die "预装文件路径命中 target-forbidden: $path"
    fi
  done < "$FORBIDDEN_LIST"
}

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# 实际集合（排除三份清单自身）。
find "$ROOT_ABS" -mindepth 1 -type f \
  ! -path "$ROOT_ABS/SHA256SUMS" ! -path "$ROOT_ABS/SYMLINKS.txt" ! -path "$ROOT_ABS/MODES.txt" \
  -printf '%P\n' | sort > "$TMP_DIR/actual_files"
find "$ROOT_ABS" -mindepth 1 -type l -printf '%P\n' | sort > "$TMP_DIR/actual_links"
special=$(find "$ROOT_ABS" -mindepth 1 ! -type f ! -type d ! -type l -print -quit)
[[ -z $special ]] || die "预装文件池包含特殊文件: $special"

# 解析 SHA256SUMS。
: > "$TMP_DIR/manifest_files"
: > "$TMP_DIR/manifest_modes"
: > "$TMP_DIR/manifest_links"
while IFS= read -r line || [[ -n $line ]]; do
  [[ -n $line ]] || continue
  read -r sum rel extra <<< "$line"
  [[ -n ${sum:-} && -n ${rel:-} && -z ${extra:-} ]] || die "SHA256SUMS 行格式非法: $line"
  [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "SHA256SUMS 非法哈希: $line"
  safe_rel "$rel" || die "SHA256SUMS 非法路径: $rel"
  [[ -f "$ROOT_ABS/$rel" && ! -L "$ROOT_ABS/$rel" ]] || die "清单文件不存在或不是普通文件: $rel"
  actual=$(sha256sum -- "$ROOT_ABS/$rel" | awk '{ print $1 }')
  [[ $actual == "$sum" ]] || die "预装文件哈希不匹配: $rel"
  printf '%s\n' "$rel" >> "$TMP_DIR/manifest_files"
  check_forbidden "/$rel"
done < "$ROOT_ABS/SHA256SUMS"
sort -o "$TMP_DIR/manifest_files" "$TMP_DIR/manifest_files"
if [[ -n $(uniq -d "$TMP_DIR/manifest_files") ]]; then
  die "SHA256SUMS 存在重复路径"
fi
if ! diff -q "$TMP_DIR/manifest_files" "$TMP_DIR/actual_files" >/dev/null; then
  die "预装文件集合与 SHA256SUMS 不一致（缺失或多余文件）"
fi

# 解析 MODES.txt。
while IFS= read -r line || [[ -n $line ]]; do
  [[ -n $line ]] || continue
  read -r mode rel extra <<< "$line"
  [[ -n ${mode:-} && -n ${rel:-} && -z ${extra:-} ]] || die "MODES.txt 行格式非法: $line"
  case $mode in
    0755|0644) ;;
    *) die "MODES.txt 非法权限 $mode（只允许 0644/0755）: $rel" ;;
  esac
  safe_rel "$rel" || die "MODES.txt 非法路径: $rel"
  printf '%s\n' "$rel" >> "$TMP_DIR/manifest_modes"
done < "$ROOT_ABS/MODES.txt"
sort -o "$TMP_DIR/manifest_modes" "$TMP_DIR/manifest_modes"
if [[ -n $(uniq -d "$TMP_DIR/manifest_modes") ]]; then
  die "MODES.txt 存在重复路径"
fi
if ! diff -q "$TMP_DIR/manifest_modes" "$TMP_DIR/actual_files" >/dev/null; then
  die "MODES.txt 路径集合与普通文件集合不一致"
fi

# 解析 SYMLINKS.txt：相对目标、不得越出池根。
while IFS=$'\t' read -r rel target; do
  [[ -n ${rel:-} ]] || continue
  [[ -n ${target:-} ]] || die "SYMLINKS.txt 空链接目标: $rel"
  safe_rel "$rel" || die "SYMLINKS.txt 非法路径: $rel"
  [[ $target != /* ]] || die "拒绝绝对符号链接: $rel -> $target"
  [[ $target != *$'\n'* && $target != *$'\t'* ]] || die "符号链接目标含换行/制表符: $rel"
  link_dir=$(dirname -- "$ROOT_ABS/$rel")
  resolved=$(realpath -m -- "$link_dir/$target") || die "无法解析符号链接: $rel"
  if [[ $resolved != "$ROOT_ABS" && $resolved != "$ROOT_ABS"/* ]]; then
    die "符号链接越界: $rel -> $target"
  fi
  resolved_rel=${resolved#"$ROOT_ABS"/}
  # 最终解析目标必须是预装文件集合内的普通文件；不允许借道池内非预装路径
  # （例如 opt/xbits/foo -> ../../etc/passwd 解析到池内 etc/passwd 但不在集合）。
  if ! grep -qxF "$resolved_rel" "$TMP_DIR/manifest_files"; then
    die "符号链接目标不在预装文件集合内: $rel -> $target（解析到 $resolved_rel）"
  fi
  [[ -L "$ROOT_ABS/$rel" ]] || die "清单链接不存在: $rel"
  actual_target=$(readlink -- "$ROOT_ABS/$rel")
  [[ $actual_target == "$target" ]] || die "符号链接目标不匹配: $rel -> $actual_target（清单 $target）"
  printf '%s\n' "$rel" >> "$TMP_DIR/manifest_links"
  check_forbidden "/$rel"
done < "$ROOT_ABS/SYMLINKS.txt"
sort -o "$TMP_DIR/manifest_links" "$TMP_DIR/manifest_links"
if [[ -n $(uniq -d "$TMP_DIR/manifest_links") ]]; then
  die "SYMLINKS.txt 存在重复路径"
fi
if ! diff -q "$TMP_DIR/manifest_links" "$TMP_DIR/actual_links" >/dev/null; then
  die "符号链接集合与 SYMLINKS.txt 不一致（缺失或多余链接）"
fi

# 目录路径同样不得命中禁用路径（安装时会创建这些目录）。
while IFS= read -r rel; do
  [[ -n $rel ]] || continue
  check_forbidden "/$rel"
done < <(find "$ROOT_ABS" -mindepth 1 -type d -printf '%P\n')

log "预装文件池校验通过：$(wc -l < "$TMP_DIR/actual_files") 个文件，$(wc -l < "$TMP_DIR/actual_links") 个符号链接"
