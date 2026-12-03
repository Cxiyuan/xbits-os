#!/usr/bin/env bash
# 应用内核模块策略清单（kernel-modules.txt）：
#   keep   —— 断言模块存在于 rootfs 的 /lib/modules/<ver>（内建或 .ko），缺失即失败；
#   remove —— 从 rootfs 删除对应 .ko 并复验不再存在，内建模块不可裁除。
# 删除后会执行 depmod 重建模块索引；initramfs 必须在本文之后生成。
# 用法：apply-kernel-module-policy.sh --root <rootfs 目录> --list <kernel-modules.txt>
# 报告输出到 stdout（供构建脚本落盘），摘要与错误输出到 stderr。本地禁止运行。
set -Eeuo pipefail

ROOT_DIR=""
LIST_FILE=""

die() {
  printf '[kernel-modules] ERROR: %s\n' "$*" >&2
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

for cmd in find rm chroot; do
  command -v "$cmd" >/dev/null 2>&1 || die "缺少命令: $cmd"
done

CONFIG_FILE=$(find "$ROOT_DIR/boot" -maxdepth 1 -type f -name 'config-*' | sort -V | tail -n 1)
[[ -n $CONFIG_FILE ]] || die "rootfs 内缺少内核配置 /boot/config-*"
KERNEL_VERSION=${CONFIG_FILE##*/config-}
MODULES_DIR="$ROOT_DIR/lib/modules/$KERNEL_VERSION"
[[ -d $MODULES_DIR ]] || die "rootfs 内缺少模块目录: $MODULES_DIR"
BUILTIN_LIST="$MODULES_DIR/modules.builtin"
[[ -f $BUILTIN_LIST ]] || die "缺少模块内建清单: $BUILTIN_LIST"

DEPMOD_BIN=""
DEPMOD_CANDIDATES=(/usr/sbin/depmod /sbin/depmod)
for candidate in "${DEPMOD_CANDIDATES[@]}"; do
  if [[ -x "$ROOT_DIR$candidate" ]]; then
    DEPMOD_BIN=$candidate
    break
  fi
done
[[ -n $DEPMOD_BIN ]] || die "rootfs 内缺少 depmod（kmod 未安装）"

# 模块名中的下划线与文件名中的连字符等价（如 snd_hda_intel -> snd-hda-intel.ko）。
module_dash() {
  printf '%s\n' "${1//_/-}"
}

module_file_exists() {
  local module=$1 dash
  dash=$(module_dash "$module")
  [[ -n $(find "$MODULES_DIR" -type f \
    \( -name "$module.ko*" -o -name "$dash.ko*" \) -print -quit) ]]
}

list_module_files() {
  local module=$1 dash
  dash=$(module_dash "$module")
  find "$MODULES_DIR" -type f \( -name "$module.ko*" -o -name "$dash.ko*" \) -print
}

is_builtin_module() {
  local module=$1 dash
  dash=$(module_dash "$module")
  grep -qE "/($module|$dash)\\.ko$" "$BUILTIN_LIST"
}

printf '内核模块策略源: rootfs:%s\n' "$KERNEL_VERSION"
printf '清单: %s\n\n' "$LIST_FILE"
printf '%-20s %-8s %s\n' "module" "action" "state"

keep_ok=0
keep_missing=0
removed=0
remove_absent=0
violations=0
removal_attempted=0

while IFS= read -r line; do
  read -r action module _ <<< "$line"
  if [[ -z $action || -z $module ]]; then
    printf '%-20s %-8s %s\n' "${module:-?}" "${action:-?}" "MALFORMED"
    violations=$((violations + 1))
    continue
  fi
  if [[ ! $module =~ ^[a-z0-9_]+$ ]]; then
    printf '%-20s %-8s %s\n' "$module" "$action" "BAD-NAME"
    violations=$((violations + 1))
    continue
  fi

  case $action in
    keep)
      # 有 .ko 即模块；否则看内建清单。两者都无才算缺失。
      if module_file_exists "$module"; then
        printf '%-20s %-8s %s\n' "$module" "keep" "present"
        keep_ok=$((keep_ok + 1))
      elif is_builtin_module "$module"; then
        printf '%-20s %-8s %s\n' "$module" "keep" "builtin"
        keep_ok=$((keep_ok + 1))
      else
        printf '%-20s %-8s %s\n' "$module" "keep" "MISSING"
        keep_missing=$((keep_missing + 1))
        violations=$((violations + 1))
      fi
      ;;
    remove)
      mapfile -t files < <(list_module_files "$module")
      if (( ${#files[@]} == 0 )); then
        # 没有 .ko 但被编译进内核时无法裁除；清单错误，必须显式失败。
        if is_builtin_module "$module"; then
          printf '%-20s %-8s %s\n' "$module" "remove" "BUILTIN-REMOVE"
          violations=$((violations + 1))
        else
          printf '%-20s %-8s %s\n' "$module" "remove" "absent"
          remove_absent=$((remove_absent + 1))
        fi
        continue
      fi
      for file in "${files[@]}"; do
        rm -f "$file"
      done
      removal_attempted=$((removal_attempted + 1))
      if module_file_exists "$module"; then
        printf '%-20s %-8s %s\n' "$module" "remove" "FAILED"
        violations=$((violations + 1))
        continue
      fi
      printf '%-20s %-8s %s\n' "$module" "remove" "removed(${#files[@]})"
      removed=$((removed + 1))
      ;;
    *)
      printf '%-20s %-8s %s\n' "$module" "$action" "BAD-ACTION"
      violations=$((violations + 1))
      ;;
  esac
done < <(awk '{ sub(/#.*/, ""); gsub(/\r/, ""); gsub(/^[ \t]+|[ \t]+$/, ""); if (length($0) > 0) print }' "$LIST_FILE")

if (( keep_ok == 0 )); then
  die "清单未包含任何 keep 项，无法证明能力模块保留"
fi

if (( removal_attempted > 0 )); then
  chroot "$ROOT_DIR" "$DEPMOD_BIN" -a "$KERNEL_VERSION" \
    || die "裁除模块后 depmod 失败（$KERNEL_VERSION）"
fi

printf '\n保留模块存在: %d，缺失: %d；已裁除: %d，本就不存在: %d；失败: %d\n' \
  "$keep_ok" "$keep_missing" "$removed" "$remove_absent" "$violations" >&2

if (( violations > 0 )); then
  die "内核模块策略未满足：$violations 项失败"
fi

printf '内核模块策略校验通过\n'
