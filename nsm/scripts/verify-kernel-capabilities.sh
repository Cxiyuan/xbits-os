#!/usr/bin/env bash
# 校验内核能力保留基线：内核配置符号 + 模块文件存在性。
# 用法：
#   verify-kernel-capabilities.sh --root <rootfs 目录> --tsv <清单>
#   verify-kernel-capabilities.sh --config <内核 config 文件> --tsv <清单>
# 失败即非零退出，由构建脚本中断流程。本地禁止运行。
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)

ROOT_DIR=""
CONFIG_FILE=""
TSV_FILE=""
SOURCE_LABEL=""

die() {
  printf '[kernel-capabilities] ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  printf '用法: %s (--root DIR | --config FILE) --tsv FILE\n' "$0" >&2
}

while (( $# > 0 )); do
  case $1 in
    --root)
      ROOT_DIR=${2:-}
      shift 2
      ;;
    --config)
      CONFIG_FILE=${2:-}
      shift 2
      ;;
    --tsv)
      TSV_FILE=${2:-}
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

[[ -n $TSV_FILE ]] || die "--tsv 必填"
[[ -f $TSV_FILE ]] || die "清单不存在: $TSV_FILE"
if [[ -n $ROOT_DIR && -n $CONFIG_FILE ]]; then
  die "--root 与 --config 只能二选一"
fi
if [[ -z $ROOT_DIR && -z $CONFIG_FILE ]]; then
  usage
  die "必须指定 --root 或 --config"
fi

KERNEL_VERSION=""
MODULES_DIR=""

if [[ -n $ROOT_DIR ]]; then
  [[ -d $ROOT_DIR ]] || die "rootfs 不存在: $ROOT_DIR"
  CONFIG_FILE=$(find "$ROOT_DIR/boot" -maxdepth 1 -type f -name 'config-*' | sort -V | tail -n 1)
  [[ -n $CONFIG_FILE ]] || die "rootfs 内缺少内核配置 /boot/config-*"
  KERNEL_VERSION=${CONFIG_FILE##*/config-}
  MODULES_DIR="$ROOT_DIR/lib/modules/$KERNEL_VERSION"
  [[ -d $MODULES_DIR ]] || die "rootfs 内缺少模块目录: $MODULES_DIR"
  SOURCE_LABEL="rootfs:$KERNEL_VERSION"
else
  [[ -f $CONFIG_FILE ]] || die "内核配置不存在: $CONFIG_FILE"
  SOURCE_LABEL="config:${CONFIG_FILE##*/}"
fi

declare -A CONFIG_VALUES=()
while IFS= read -r line; do
  if [[ $line == CONFIG_*=* ]]; then
    key=${line%%=*}
    CONFIG_VALUES[$key]=${line#*=}
  elif [[ $line == "# CONFIG_"*" is not set" ]]; then
    key=${line#\# }
    key=${key%% *}
    CONFIG_VALUES[$key]="n"
  fi
done < "$CONFIG_FILE"

failures=0
checks=0
module_checks=0
skipped_module_checks=0

printf '内核能力校验源: %s\n' "$SOURCE_LABEL"
printf '清单: %s\n\n' "$TSV_FILE"
printf '%-8s %-34s %-7s %-6s %-12s %s\n' "domain" "symbol" "expect" "actual" "module" "status"

while IFS= read -r line; do
  if [[ -z $line || ${line:0:1} == "#" ]]; then
    continue
  fi
  IFS=$'\t' read -r domain symbol expect module _capability _owner <<< "$line"
  checks=$((checks + 1))

  actual=${CONFIG_VALUES[$symbol]:-}
  if [[ -z $actual ]]; then
    actual="absent"
  fi

  status="ok"
  case $expect in
    y)
      if [[ $actual != "y" ]]; then
        status="MISMATCH"
      fi
      ;;
    m)
      if [[ $actual != "m" ]]; then
        status="MISMATCH"
      fi
      ;;
    y-or-m)
      if [[ $actual != "y" && $actual != "m" ]]; then
        status="MISMATCH"
      fi
      ;;
    *)
      status="BAD-EXPECT"
      ;;
  esac

  module_status="-"
  if [[ $expect == "m" || ( $expect == "y-or-m" && $actual == "m" ) ]]; then
    if [[ -z $MODULES_DIR ]]; then
      skipped_module_checks=$((skipped_module_checks + 1))
      module_status="skipped"
    elif find "$MODULES_DIR" -type f -name "${module}.ko*" -print -quit | grep -q .; then
      module_status="present"
      module_checks=$((module_checks + 1))
    else
      module_status="absent"
      status="MISMATCH"
      module_checks=$((module_checks + 1))
    fi
  fi

  if [[ $status != "ok" ]]; then
    failures=$((failures + 1))
  fi
  printf '%-8s %-34s %-7s %-6s %-12s %s\n' "$domain" "$symbol" "$expect" "$actual" "$module_status" "$status"
done < "$TSV_FILE"

printf '\n检查项: %d，模块检查: %d，模块检查跳过: %d，失败: %d\n' \
  "$checks" "$module_checks" "$skipped_module_checks" "$failures"

if (( checks == 0 )); then
  die "清单为空"
fi
if (( failures > 0 )); then
  die "内核能力基线不满足：$failures 项失败（禁止裁剪项缺失或降级）"
fi

printf '内核能力基线校验通过\n'
