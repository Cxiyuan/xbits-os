#!/usr/bin/env bash
# 按 service-disable.txt 屏蔽 systemd 单元，并对"存在的单元"断言已屏蔽。
# 用法：apply-service-policy.sh --root <rootfs 目录> --list <清单>
# 报告输出到 stdout（供构建脚本落盘），摘要输出到 stderr。本地禁止运行。
set -Eeuo pipefail

ROOT_DIR=""
LIST_FILE=""

die() {
  printf '[service-policy] ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  printf '用法: %s --root DIR --list FILE\n' "$0" >&2
}

while (( $# > 0 )); do
  case $1 in
    --root)
      ROOT_DIR=${2:-}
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

[[ -n $ROOT_DIR && -n $LIST_FILE ]] || {
  usage
  die "--root 与 --list 必填"
}
[[ -d $ROOT_DIR ]] || die "rootfs 不存在: $ROOT_DIR"
[[ -f $LIST_FILE ]] || die "清单不存在: $LIST_FILE"

mkdir -p "$ROOT_DIR/etc/systemd/system"

UNIT_DIRS=("usr/lib/systemd/system" "lib/systemd/system")
masked=0
absent=0
violations=0

printf '%-40s %-10s %s\n' "unit" "state" "source"
while IFS= read -r unit; do
  if [[ -z $unit ]]; then
    continue
  fi
  if [[ ! $unit =~ ^[A-Za-z0-9@._-]+$ ]]; then
    printf '%-40s %-10s %s\n' "$unit" "INVALID" "-"
    violations=$((violations + 1))
    continue
  fi

  source_dir=""
  for dir in "${UNIT_DIRS[@]}"; do
    if [[ -e "$ROOT_DIR/$dir/$unit" ]]; then
      source_dir=$dir
      break
    fi
  done

  if [[ -z $source_dir ]]; then
    printf '%-40s %-10s %s\n' "$unit" "absent" "-"
    absent=$((absent + 1))
    continue
  fi

  ln -sfn /dev/null "$ROOT_DIR/etc/systemd/system/$unit"
  link_target=$(readlink "$ROOT_DIR/etc/systemd/system/$unit")
  if [[ $link_target != "/dev/null" ]]; then
    printf '%-40s %-10s %s\n' "$unit" "FAILED" "$source_dir"
    violations=$((violations + 1))
    continue
  fi
  printf '%-40s %-10s %s\n' "$unit" "masked" "$source_dir"
  masked=$((masked + 1))
done < <(awk '{ sub(/#.*/, ""); gsub(/\r/, ""); gsub(/^[ \t]+|[ \t]+$/, ""); if (length($0) > 0) print $1 }' "$LIST_FILE")

printf '\n已屏蔽: %d，上游未提供: %d，失败: %d\n' "$masked" "$absent" "$violations" >&2
if (( violations > 0 )); then
  die "服务屏蔽策略未完全生效"
fi
