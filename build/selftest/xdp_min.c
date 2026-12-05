// Xbits OS Base 最小 XDP 自测程序（不涉及下游业务程序）。
// 构建期由 build/scripts/build-ebpf-selftest.sh 用 clang -target bpf 编译，
// 安装后由 CI 用 bpftool / ip 加载、挂载与卸载，验证内核 eBPF/XDP 可用。
#include <linux/bpf.h>
#include <linux/types.h>

#define SEC(name) __attribute__((section(name), used))

SEC("xdp")
int xbits_xdp_selftest(struct xdp_md *ctx)
{
    (void)ctx;
    return XDP_PASS;
}

char _license[] SEC("license") = "GPL";
