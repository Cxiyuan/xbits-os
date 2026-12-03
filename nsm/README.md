# Xbits OS Base（Phase 1：操作系统底座 + 基础设施层）

安全产品系统底座：基于 Ubuntu 26.04 LTS（resolute）x64 的最小化基础镜像，只提供操作系统与
基础设施能力（eBPF/XDP、veth、网络命名空间、抓包/镜像、后端对接）。业务软件不在本仓库范围。

当前阶段交付（对应 FP-01 / FP-02 / FP-13 的 Phase 1 部分）：

1. 机器可读的裁剪清单与内核能力保留基线（`nsm/config/`）。
2. GitHub Actions 自动构建可校验的基础 ISO，含体积门禁与完整性校验。
3. 仓库骨架、构建入口脚本与本说明。

## 目录结构

```
nsm/
├── README.md                        本文件
├── config/
│   ├── iso-profile.conf             构建 profile（发行版、源、卷标、体积上限、压缩）
│   ├── base-packages.txt            保留清单（显式安装，--no-install-recommends）
│   ├── package-remove.txt           禁止存在清单（安装后 purge，结束前断言不存在）
│   ├── service-disable.txt          需要 mask 的 systemd 单元
│   ├── kernel-capabilities.tsv      内核能力保留基线（机器可读，禁止裁剪）
│   └── kernel-capabilities.md       能力域映射、验证方法与责任人
├── scripts/
│   ├── build-iso.sh                 构建入口：debootstrap -> 裁剪 -> squashfs -> UEFI ISO -> 校验
│   ├── check-upstream-release.sh    上游 26.04 归档可用性前置检查
│   ├── check-config.sh              清单/脚本静态校验（CI 第一道门禁）
│   ├── verify-kernel-capabilities.sh 内核配置符号 + 模块文件校验
│   ├── verify-iso.sh                ISO 体积、El Torito、squashfs、initramfs 校验
│   └── apply-service-policy.sh      systemd 单元 mask 与断言
└── （nsm/doc/ 为产品经理本地文档，不入库）
```

## 构建方式（只允许 CI）

项目铁律：**禁止在本地执行任何编译、构建、测试或启动服务命令**。ISO 只能由 GitHub Actions 构建。

触发方式（`.github/workflows/os-base-iso.yml`）：

- push 到 `main`；
- 针对 `main` 的 pull request（提交即触发）；
- 手动 `workflow_dispatch`。

工作流两步：

1. `config-check`：清单格式与一致性、内核能力清单完整性、脚本禁用模式、ShellCheck。
2. `build-iso`：上游可用性检查 -> 安装目标发行版 debootstrap/密钥环 -> 构建 -> 校验 -> 上传 artifact。

构建产物（artifact `os-base-iso-<sha>`）：

| 文件 | 说明 |
|---|---|
| `xbits-os-base-26.04-amd64.iso` | UEFI 可引导 live ISO |
| `xbits-os-base-26.04-amd64.iso.sha256` | ISO 校验值 |
| `package-manifest.txt` | 镜像内全部包与版本（FP-01 证据） |
| `package-manifest-manual.txt` | 显式安装（手动标记）包清单 |
| `package-remove-report.txt` | 禁止清单逐项状态（purged/absent） |
| `kernel-capabilities-report.txt` | 内核能力基线逐项比对（FP-13 证据） |
| `service-policy-report.txt` | systemd 单元 mask 状态 |
| `iso-verification.txt` | ISO 体积/引导/squashfs/initramfs 校验 |
| `iso-size.txt`、`build-report.txt` | 体积与构建记录 |

## 当前镜像形态与边界

- UEFI only（取消老 BIOS/CSM）；无 Secure Boot、无磁盘加密（用户决策）。
- casper live 根文件系统（squashfs + zstd），内核为官方 `linux-image-generic`（D-01=a3）。
- **不含安装器**：交互式安装流程属 FP-08/TASK-09，Phase 2 实现；本阶段 ISO 用于验证构建链与能力基线。
- 网络配置（netplan/DHCP）、SSH、AppArmor、审计属 FP-12/TASK-13；`base-packages.txt` 末尾记录了待引入项。
- 开机时间（FP-04）与空载内存（FP-05）需要在 R1/V1 上实测，Phase 2 由 CI 之外的基准机验收。

## 硬指标与门禁

- ISO ≤ 1.5 GiB（1,610,612,736 字节）：`iso-profile.conf` 固定，`verify-iso.sh` 强制，构建失败即阻断。
- 内核能力：`kernel-capabilities.tsv` 为禁止裁剪项，构建期对 rootfs 与最终 squashfs 各校验一次。
- 任何为让构建变绿而放宽期望值、跳过检查、改用降级默认值的改动都不接受，必须定位根因。

## 已知待补项

| 事项 | 影响 | 说明 |
|---|---|---|
| 交互式安装器与安装文档 | FP-08 | 安装流程未定（subiquity 或自研），Phase 2 决策后实现 |
| 真实引导验证（QEMU/物理机） | FP-02/FP-08 | 本期 CI 只做构建期与介质完整性校验，启动验证在 Phase 2 加入 |
| 补丁来源（官方归档/ESM） | FP-09 | 当前构建期使用官方归档 + 安全源，长期源待产品确认 |
| 硬件型号与 XDP 原生网卡 | FP-11/FP-14 | 决定固件子包裁剪与验证机型 |
| 下游能力清单书面确认 | FP-13 | 清单内容已按规格第 5 节落地，待下游确认 |
| `test-ownership.yml` 工作流 | 流程 | AGENTS.md 要求校验 `nsm/tests/**` 提交尾注，当前仓库尚无该工作流 |
