#!/bin/bash
# 目标系统内的 eBPF/XDP 最小自测（CI 以 root 通过 SSH 执行）。
# 验证：bpftool feature probe / bpftool prog load / XDP 挂载与卸载。
# 说明：loopback 驱动没有 native XDP 钩子，因此 lo 上使用 generic XDP（skb 模式）
#       完成挂载/卸载；native XDP 驱动路径另用临时 veth 对验证。
set -Eeuo pipefail

OBJ=/usr/lib/xbits/selftest/xdp_min.o
if [[ ! -f $OBJ ]]; then
  echo "ERROR: 缺少自测对象 $OBJ"
  exit 1
fi

echo "=== bpftool version ==="
bpftool version

echo "=== feature probe kernel ==="
bpftool feature probe kernel
echo "FEATURE_PROBE_OK"

echo "=== mount bpffs ==="
mkdir -p /sys/fs/bpf
if ! mountpoint -q /sys/fs/bpf; then
  mount -t bpf bpf /sys/fs/bpf
fi

echo "=== bpftool prog load ==="
rm -f /sys/fs/bpf/xbits_xdp_selftest
bpftool prog load "$OBJ" /sys/fs/bpf/xbits_xdp_selftest type xdp
echo "PROG_LOAD_OK"

echo "=== xdp attach lo (generic/skb; loopback 无 native 钩子) ==="
ip link set dev lo xdpgeneric obj "$OBJ" sec xdp
ip -details link show dev lo
echo "XDP_ATTACH_OK"

echo "=== xdp detach lo ==="
ip link set dev lo xdpgeneric off
echo "XDP_DETACH_OK"

echo "=== native xdp on veth (native 驱动路径) ==="
ip link add xbits-xdp0 type veth peer name xbits-xdp1
ip link set xbits-xdp0 up
ip link set dev xbits-xdp0 xdp obj "$OBJ" sec xdp
ip -details link show dev xbits-xdp0
echo "XDP_NATIVE_VETH_OK"
ip link set dev xbits-xdp0 xdp off
ip link del xbits-xdp0

echo "=== prog show pinned ==="
bpftool prog show pinned /sys/fs/bpf/xbits_xdp_selftest
rm -f /sys/fs/bpf/xbits_xdp_selftest
echo "EBPF_SELFTEST_OK"
