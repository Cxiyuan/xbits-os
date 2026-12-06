# 内核能力保留基线（FP-13 / TASK-15）

- 对应规格：`design/feature-spec-os-base.md` v0.3 第 5 节
- 机器可读清单：`build/config/kernel-capabilities.tsv`
- 责任人：dev-agent（清单维护与构建期校验）；运行期能力验证由测试 Agent 执行
- 状态：Phase 1 已落地构建期校验；运行期验证见 TASK-16 ~ TASK-18

## 1. 规则

1. 本文件与 TSV 中列出的内核功能属于"禁止裁剪"项。任何裁剪、内核替换（D-01 自编内核）或升级
   若导致符号缺失/降级，构建必须失败。
2. TSV 的期望值语义：`y` 内建、`m` 模块、`y-or-m` 两者皆可。`m` 项同时校验模块文件存在于
   `/lib/modules/<ver>/`。
3. 取值依据为 Ubuntu 24.04 (noble) 官方 `linux-image-generic`（6.8 GA 系列）对应源码包的
   `debian.master/config/annotations`，与官方 generic 内核一致。本清单不固化具体内核版本号
   （上游点发布会推进版本）：实际安装版本以 CI artifact 中的 `build-report.txt`（`kernel_version`）
   与 `package-manifest.txt`（`linux-image-<ver>`）为准，保证可追溯。改用自编内核时必须重新生成
   并评审本清单。
4. 指标达标不能抵消能力缺失（规格第 8 节）：体积/开机/内存与本节能力同时判定。

## 2. 能力域映射

规格第 5 节的六类能力与 TSV 的 domain 对应关系：

| 规格能力域 | TSV domain | 核心内核功能 |
|---|---|---|
| eBPF 基础 | `bpf-xdp` | BPF syscall/JIT/map/BTF/CO-RE、tracepoint、kprobe、uprobe、perf event、LSM BPF |
| XDP | `xdp` | AF_XDP、tc qdisc/action 框架、cls_bpf、sch_ingress |
| veth/虚拟网卡 | `veth` | veth pair、bridge、dummy |
| 网络命名空间 | `netns` | namespaces、net ns、user ns |
| 抓包/镜像 | `capture` | AF_PACKET、IPv4、act_mirred、act_bpf |
| 后端对接 | `backend` | veth、bridge、策略路由、IPv4 三层 |
| 权限与安全 | `security` | LSM、AppArmor、模块加载、cgroup v2、未授权 BPF 默认关闭 |
| 引导前提（附加基线） | `boot` | initramfs(zstd)、squashfs、loop、overlayfs、iso9660、VFAT、GPT、virtio、串口控制台 |

## 3. 构建期验证（本期已实现）

`build/scripts/verify-kernel-capabilities.sh` 在构建流程中执行两次，两次校验对象不同：

1. 对 debootstrap + 安装后的 rootfs：解析 `/boot/config-<ver>`，逐项比对符号期望值，并检查 `m`
   项对应的模块文件（`/lib/modules/<ver>/**/<module>.ko*`）。缺失任一项即中断构建。
   这是唯一做模块文件存在性校验的阶段。
2. 对最终 ISO 的 `filesystem.squashfs`：从 squashfs 中取出同一份内核配置，仅复验符号，确保产物与
   构建输入一致。该阶段不做模块文件校验（报告里 `m` 项显示 `skipped`），因为 squashfs 由同一
   rootfs 直接打包，模块裁除已在 rootfs 阶段完成并校验。

验证报告随 CI 产物上传（`kernel-capabilities-report.txt`），逐行给出
`domain / symbol / expected / actual / module / status`。

模块级保留/裁除决策单独记录在 `build/config/kernel-modules.txt`，由
`build/scripts/apply-kernel-module-policy.sh` 在 rootfs 阶段执行（keep 项断言存在、remove 项删除并
复验），其 keep 集合必须覆盖本 TSV 中全部 `m` 项模块（由 `check-config.sh` 静态校验）。

## 4. 运行期验证（后续任务）

| 能力域 | 验证方式 | 关联任务 |
|---|---|---|
| eBPF 基础 | 预编译 eBPF 程序加载并挂载，读取 map 计数；验证 BTF/CO-RE 无需运行时编译器 | TASK-16 |
| XDP | 物理网卡原生模式 + veth 通用模式挂载；AF_XDP 绑定并收包 | TASK-16 |
| veth | 创建 veth pair 并跨命名空间放置，双向二/三层连通，MTU 与校验和一致 | TASK-17 |
| 网络命名空间 | 隔离性验证：未授权命名空间不可见、不可达 | TASK-17 |
| 抓包/镜像 | AF_PACKET/TPACKET_V3 抓包、混杂模式、tc mirred 镜像、eBPF redirect | TASK-18 |
| 后端对接 | 后端命名空间经 veth 收包，控制通道双向可用 | TASK-19 |
| 权限与安全 | CAP_BPF/CAP_NET_ADMIN 可授予；AppArmor 开启后上述能力仍可用 | TASK-13 / TASK-16 |

## 5. 变更流程

- 新增/删除符号或调整期望值：修改 `kernel-capabilities.tsv` 并同步本节；PR 需说明依据（内核配置来源）。
- 上游内核升级（24.04 点发布）后若符号变化，CI 会失败；按上述依据复核后更新清单，不得直接放宽期望值。
- 禁止将某项从 `y` 放宽为 `y-or-m` 或删除条目来让构建变绿；必须给出该能力被替代方案的证据。
