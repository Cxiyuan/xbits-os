#!/usr/bin/env bash
# 编译最小 XDP 自测对象（仅构建期使用；禁止本地执行）。
# 用法：build-ebpf-selftest.sh --source FILE --output FILE
# 产物：目标架构无关的 eBPF ELF（clang -target bpf），安装到目标
#       /usr/lib/xbits/selftest/xdp_min.o。
set -Eeuo pipefail

SOURCE=""
OUTPUT=""

log() {
  printf '[ebpf-selftest] %s\n' "$*" >&2
}

die() {
  printf '[ebpf-selftest] ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat >&2 <<'EOF'
用法: build-ebpf-selftest.sh --source FILE --output FILE
EOF
}

while (( $# > 0 )); do
  case $1 in
    --source)
      SOURCE=${2:-}
      shift 2
      ;;
    --output)
      OUTPUT=${2:-}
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

[[ -n $SOURCE && -n $OUTPUT ]] || { usage; die "--source 与 --output 必填"; }
[[ -f $SOURCE ]] || die "XDP 源码不存在: $SOURCE"
command -v clang >/dev/null 2>&1 || die "缺少 clang（构建机需要 clang/llvm 与 linux-libc-dev）"
command -v file >/dev/null 2>&1 || die "缺少 file 命令"

mkdir -p "$(dirname -- "$OUTPUT")"
rm -f "$OUTPUT"
# -target bpf：生成 eBPF ELF；-D__TARGET_ARCH_x86：内核 UAPI 头所需。
clang -O2 -g -Wall -Werror \
  -target bpf -D__TARGET_ARCH_x86 \
  -c "$SOURCE" -o "$OUTPUT" \
  || die "clang 编译 XDP 对象失败: $SOURCE"
[[ -s $OUTPUT ]] || die "XDP 对象为空: $OUTPUT"
FILESYSTEM_OF_OUTPUT=$(file -b "$OUTPUT")
case $FILESYSTEM_OF_OUTPUT in
  *eBPF*) ;;
  *) die "编译产物不是 eBPF 对象: $FILESYSTEM_OF_OUTPUT" ;;
esac
log "已生成 eBPF 对象: $OUTPUT（$FILESYSTEM_OF_OUTPUT）"
