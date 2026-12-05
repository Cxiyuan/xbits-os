#!/usr/bin/env bash
# 负向测试：预装文件池校验器必须拒绝哈希篡改/缺文件/多文件/越界符号链接。
# 使用与安装器同一个 verify-preinstall-files.sh，因此验证的是实际安装前校验逻辑。
#
# 用法：negative-preinstall-files-test.sh --out-dir DIR --forbidden-list FILE
# 产物：<out-dir>/negative-preinstall-files-report.txt
set -Eeuo pipefail

OUT_DIR=""
FORBIDDEN_LIST=""

log() {
  printf '[negative-preinstall-files] %s\n' "$*" >&2
}

die() {
  printf '[negative-preinstall-files] ERROR: %s\n' "$*" >&2
  exit 1
}

while (( $# > 0 )); do
  case $1 in
    --out-dir)
      OUT_DIR=${2:-}
      shift 2
      ;;
    --forbidden-list)
      FORBIDDEN_LIST=${2:-}
      shift 2
      ;;
    -h|--help)
      printf '用法: %s --out-dir DIR --forbidden-list FILE\n' "$0" >&2
      exit 0
      ;;
    *)
      die "未知参数: $1"
      ;;
  esac
done

[[ -n $OUT_DIR && -n $FORBIDDEN_LIST ]] || die "--out-dir/--forbidden-list 必填"
[[ -f $FORBIDDEN_LIST ]] || die "禁用清单不存在: $FORBIDDEN_LIST"
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PREPARE="$SCRIPT_DIR/prepare-preinstall-files.sh"
VERIFY="$SCRIPT_DIR/verify-preinstall-files.sh"
[[ -f $PREPARE && -f $VERIFY ]] || die "缺少 prepare/verify 脚本"
mkdir -p "$OUT_DIR"
REPORT="$OUT_DIR/negative-preinstall-files-report.txt"
: > "$REPORT"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# 构造合法素材：可执行 + .so + 两条相对符号链接。
SRC="$WORK/src"
mkdir -p "$SRC/opt/xbits/neg/bin" "$SRC/opt/xbits/neg/lib"
printf '#!/bin/sh\nexit 0\n' > "$SRC/opt/xbits/neg/bin/tool"
chmod 0755 "$SRC/opt/xbits/neg/bin/tool"
printf 'fake-so-content\n' > "$SRC/opt/xbits/neg/lib/libtool.so.1.0.0"
chmod 0644 "$SRC/opt/xbits/neg/lib/libtool.so.1.0.0"
ln -s libtool.so.1.0.0 "$SRC/opt/xbits/neg/lib/libtool.so.1"
ln -s libtool.so.1 "$SRC/opt/xbits/neg/lib/libtool.so"

POOL="$WORK/pool"
bash "$PREPARE" --source "$SRC" --iso-dir "$POOL" \
  --report "$WORK/prepare-report.txt" --forbidden-list "$FORBIDDEN_LIST" \
  >> "$REPORT" 2>&1 || die "生成合法预装池失败"

run_case() {
  # run_case <名称> <期望结果 pass|fail> <池目录>
  local name=$1 expect=$2 pool=$3 rc=0 out=""
  out=$(bash "$VERIFY" --root "$pool" --forbidden-list "$FORBIDDEN_LIST" 2>&1) || rc=$?
  {
    printf 'case: %s\n' "$name"
    printf 'expected: %s\n' "$expect"
    printf 'exit_code: %s\n' "$rc"
    printf 'output: %s\n' "$(printf '%s' "$out" | tr '\n' ' ')"
  } >> "$REPORT"
  if [[ $expect == "pass" ]]; then
    (( rc == 0 )) || die "负向测试用例 '$name' 应通过但失败（rc=$rc）"
  else
    (( rc != 0 )) || die "负向测试用例 '$name' 应失败但通过了"
  fi
}

run_case "valid_pool" pass "$POOL"

# 1) 篡改文件内容 -> 哈希不匹配。
cp -a "$POOL" "$WORK/case_tamper"
printf 'tampered\n' >> "$WORK/case_tamper/opt/xbits/neg/lib/libtool.so.1.0.0"
run_case "tampered_hash" fail "$WORK/case_tamper"

# 2) 多出未列入清单的文件。
cp -a "$POOL" "$WORK/case_extra"
printf 'x\n' > "$WORK/case_extra/opt/xbits/neg/bin/extra"
run_case "extra_file" fail "$WORK/case_extra"

# 3) 清单文件缺失。
cp -a "$POOL" "$WORK/case_missing"
rm -f "$WORK/case_missing/opt/xbits/neg/bin/tool"
run_case "missing_file" fail "$WORK/case_missing"

# 4) 符号链接越界，并同步篡改 SYMLINKS.txt 以匹配实际目标。
cp -a "$POOL" "$WORK/case_escape"
ln -sfn ../../../../../etc/passwd "$WORK/case_escape/opt/xbits/neg/lib/libtool.so"
sed -i 's#^opt/xbits/neg/lib/libtool\.so\t.*#opt/xbits/neg/lib/libtool.so\t../../../../../etc/passwd#' \
  "$WORK/case_escape/SYMLINKS.txt"
run_case "symlink_escape" fail "$WORK/case_escape"

# 5) 链接解析到池内但非预装文件集合的路径（例如指向池内目录），必须拒绝。
cp -a "$POOL" "$WORK/case_nonfile"
ln -sfn ../../.. "$WORK/case_nonfile/opt/xbits/neg/lib/libtool.so"
sed -i 's#^opt/xbits/neg/lib/libtool\.so\t.*#opt/xbits/neg/lib/libtool.so\t../../..#' \
  "$WORK/case_nonfile/SYMLINKS.txt"
run_case "symlink_to_nonfile" fail "$WORK/case_nonfile"

printf 'negative_preinstall_files_test: PASS (5 种异常均被拒绝)\n'
log "负向测试通过：哈希篡改/多文件/缺文件/链接越界/链接指向非预装路径均被拒绝"
