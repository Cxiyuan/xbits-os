# Xbits OS Base（Phase 1：操作系统底座 + 基础设施层）

安全产品系统底座：基于 Ubuntu 26.04 LTS（resolute）x64 的最小化基础镜像，只提供操作系统与
基础设施能力（eBPF/XDP、veth、网络命名空间、抓包/镜像、后端对接）。业务软件不在本仓库范围。

当前阶段交付（对应 FP-01 / FP-02 / FP-13 的 Phase 1 部分）：

1. 机器可读的裁剪清单（软件包、默认服务、监听端口、内核模块）与内核能力保留基线（`build/config/`）。
2. GitHub Actions 自动构建可校验的基础 ISO，含体积门禁与完整性校验。
3. 仓库骨架、构建入口脚本与本说明。

## 目录结构

```
build/
├── README.md                        本文件
├── config/
│   ├── iso-profile.conf             构建 profile（发行版、源、卷标、体积上限、压缩）
│   ├── base-packages.txt            保留清单（显式安装，--no-install-recommends）
│   ├── package-remove.txt           禁止存在清单（安装后 purge，结束前断言不存在）
│   ├── service-disable.txt          需要 mask 的 systemd 单元
│   ├── listen-ports.txt             默认监听端口与入站放行清单（除 SSH 外无放行）
│   ├── kernel-modules.txt           内核模块保留/裁除清单（模块级决策，构建期执行）
│   ├── kernel-capabilities.tsv      内核能力保留基线（符号级，禁止裁剪）
│   ├── kernel-capabilities.md       能力域映射、验证方法与责任人
│   ├── installer-packages.txt       live/安装器层专用 deb 包（仅进 live 层）
│   ├── installer-snaps.txt          live/安装器层暂存的 snap（钉死修订号与摘要）
│   ├── installer-bootstrap.sh       live 启动时离线安装 snap 并准备安装器（AUD-1）
│   ├── xbits-installer-bootstrap.service  live 启动单元：离线安装 snap
│   ├── xbits-subiquity.service      live 启动单元：在 ttyS0 运行 Subiquity
│   ├── target-forbidden.txt         目标层禁用组件清单（构建期与产物期共用，AUD-5）
│   └── autoinstall.yaml             Subiquity autoinstall 配置（人工触发安装）
└── scripts/
    ├── build-iso.sh                 构建入口：debootstrap -> 裁剪 -> 分层 squashfs -> UEFI ISO -> 校验
    ├── build-installer-layer.sh     构建 live/安装器增量层（overlayfs，目标系统不被修改）
    ├── build-local-repo.sh          生成 ISO 内离线 apt 仓库并把目标源改为本地（AUD-2）
    ├── verify-target-clean.sh       目标层禁用组件校验（构建期与产物期共用，AUD-5）
    ├── qemu-boot-smoke.sh           QEMU UEFI 引导冒烟（FP-18，无 KVM 时 TCG 降级）
    ├── qemu-install-login.sh        QEMU 安装 + 首次登录验证（FP-19）
    ├── check-upstream-release.sh    上游 26.04 归档可用性前置检查
    ├── check-config.sh              清单/脚本/工作流静态校验（CI 第一道门禁）
    ├── apply-kernel-module-policy.sh 按清单裁除模块并断言保留项存在
    ├── verify-kernel-capabilities.sh 内核配置符号 + 模块文件校验
    ├── verify-iso.sh                ISO 体积、引导结构、squashfs、分层约束校验
    └── apply-service-policy.sh      systemd 单元 mask 与断言
```

## 分层设计（live/安装器环境 vs 安装后目标系统）

PM 裁定（`design/feature-spec-os-base.md` 0.3）：FP-01 的裁剪约束只适用于**安装后目标系统**；
live/安装环境允许为运行安装器携带 snapd、core24、subiquity，属明确豁免，但**目标系统必须无 snapd**。

| 层 | ISO 内文件 | 内容 | 约束 |
|---|---|---|---|
| 目标系统层 | `casper/filesystem.squashfs` | 裁剪后的最小系统，也是安装源 | FP-01 全约束：无 snapd、无桌面、端口仅 22 |
| 安装器增量层 | `casper/filesystem.installer.squashfs` | snapd、cloud-init、core24/snapd/subiquity snap、curtin 工具链 | 仅 live 层；不得进入目标系统 |

- 构建方式：`build-installer-layer.sh` 以目标 rootfs 作 overlayfs **只读 lowerdir**，安装器包只写入
  upperdir，再单独打包为 `filesystem.installer.squashfs`；目标 rootfs 构建前后不变。
- 引导方式：casper `layerfs-path=<ISO_LAYERFS_PATH>`（profile 定义），按点号回溯父层
  `filesystem.squashfs`，两层叠加为 live 环境。
- 安装器启动（AUD-1）：live 层内置 `xbits-installer-bootstrap.service`，启动时用
  `snap install --dangerous` 离线安装 core24/snapd/subiquity（不访问 store），随后
  `xbits-subiquity.service` 在 ttyS0 启动 Subiquity；串口日志可核验。
- 安装源与离线（AUD-2）：`casper/install-sources.yaml` 只指向目标层；ISO 内生成
  `dists/`+`pool/` 本地 apt 仓库，目标层 apt 源改写为仅 `file:///cdrom`（`cdrom.sources`），
  不留公网源。目标层预置 `grub-efi-amd64(-signed)`、`shim-signed`、`efibootmgr` 等引导包，
  使 curtin 不触发联网安装。
- 校验（构建期 + 产物期共用同一份 `target-forbidden.txt`，AUD-5）：
  - 构建期：`build-iso.sh` 对目标 rootfs 执行 `verify-target-clean.sh --root`；
    并断言目标层无公网 apt 源、存在 `cdrom.sources`。
  - 产物期：`verify-iso.sh` 对 ISO 内目标 squashfs 执行 `verify-target-clean.sh --squashfs`；
    断言安装器层含 snapd + 3 个 snap + 启动单元；`install-sources.yaml` 不指向安装器层。
- `filesystem.size` 与 `install-sources.yaml` 的 size 取打包后 `stat -c %s`（AUD-6）。
- 如实测 ISO > 1.5 GiB：停止上报，不放宽指标、不删能力。

需求与验收文档位于仓库根目录 `design/`（仅本地保留，不入库）；测试用例位于 `test/`（测试 Agent 独占）。

## 构建方式（只允许 CI）

项目铁律：**禁止在本地执行任何编译、构建、测试或启动服务命令**。ISO 只能由 GitHub Actions 构建。

触发方式（`.github/workflows/os-base-iso.yml`）：

- push 到 `main`；
- 针对 `main` 的 pull request（提交即触发）；
- 手动 `workflow_dispatch`。

工作流两步：

1. `config-check`：软件包/服务/监听端口/内核模块清单格式与一致性、内核能力清单完整性、脚本与
   工作流的禁用模式扫描（含负向自检）、ShellCheck。
2. `build-iso`：上游可用性检查 -> 安装目标发行版 debootstrap/密钥环 -> 构建 -> 校验 -> 上传 artifact。

构建产物（artifact `os-base-iso-<sha>`）：

| 文件 | 说明 |
|---|---|
| `xbits-os-base-26.04-amd64.iso` | UEFI live ISO（El Torito + FAT ESP 结构与内容校验；真实启动验证见已知待补项） |
| `xbits-os-base-26.04-amd64.iso.sha256` | ISO 校验值 |
| `package-manifest.txt` | 镜像内全部包与版本（FP-01 证据） |
| `package-manifest-manual.txt` | 显式安装（手动标记）包清单 |
| `package-remove-report.txt` | 禁止清单逐项状态（purged/absent） |
| `kernel-modules-report.txt` | 内核模块 keep/remove 执行结果（存在/裁除/失败） |
| `kernel-capabilities-report.txt` | 内核能力基线逐项比对（FP-13 证据） |
| `service-policy-report.txt` | systemd 单元 mask 状态 |
| `iso-verification.txt` | ISO 体积/引导结构/squashfs/分层约束校验 |
| `installer-layer-report.txt` | live/安装器层构成（snapd 版本、暂存 snap 清单、层体积） |
| `build-iso.log` | 构建主日志（完整 build-iso.sh 输出） |
| `iso-size.txt`、`build-report.txt` | 体积（含目标层/安装器层分项）与构建记录 |

## 当前镜像形态与边界

- UEFI only（取消老 BIOS/CSM）；无 Secure Boot、无磁盘加密（用户决策）。
- casper live 根文件系统（squashfs + zstd），内核为官方 `linux-image-generic`（D-01=a3）。
- **安装器处于最小验证阶段**：live 层已携带 snapd + core24/subiquity snap，ISO 内含 autoinstall 与
  install-sources 配置；本轮**不启动安装器、不做安装验证**（FP-08/FP-18/FP-19 后续阶段）。
- 网络配置（netplan/DHCP）、SSH、AppArmor、审计属 FP-12/TASK-13；`base-packages.txt` 末尾记录了待引入项。
- 开机时间（FP-04）与空载内存（FP-05）需要在 R1/V1 上实测，Phase 2 由 CI 之外的基准机验收。

## 硬指标与门禁

- ISO ≤ 1.5 GiB（1,610,612,736 字节）：`iso-profile.conf` 固定，`verify-iso.sh` 强制，构建失败即阻断。
- 内核能力：`kernel-capabilities.tsv` 为禁止裁剪项。构建期在 rootfs 阶段校验符号与模块文件存在性；
  最终 squashfs 阶段只复验符号（该阶段 `m` 项的模块检查显示 `skipped`，因为产物由同一 rootfs 打包）。
- 内核模块：`kernel-modules.txt` 在 rootfs 阶段执行，keep 项缺失或 remove 项残留即构建失败。
- 监听端口：`listen-ports.txt` 由 `check-config.sh` 断言除 SSH(22/tcp) 外无放行项。
- 任何为让构建变绿而放宽期望值、跳过检查、改用降级默认值的改动都不接受，必须定位根因。

## 已知待补项

| 事项 | 影响 | 说明 |
|---|---|---|
| 安装器启动与安装验证 | FP-08/FP-18/FP-19 | 已分层携带 snapd + core24/subiquity snap 与 autoinstall 配置；本轮不启动安装器、不做 QEMU 安装与首次登录（后续阶段） |
| 真实引导验证（QEMU/物理机） | FP-02/FP-08 | 本期 CI 只做构建期校验与介质结构完整性校验（El Torito 目录 + efi.img 内 EFI/BOOT/BOOTX64.EFI 的 FAT/PE32+ 校验），不做实际启动；启动验证在 Phase 2 加入 |
| 补丁来源（官方归档/ESM） | FP-09 | 当前构建期使用官方归档 + 安全源，长期源待产品确认 |
| 硬件型号与 XDP 原生网卡 | FP-11/FP-14 | 决定固件子包裁剪与验证机型 |
| 下游能力清单书面确认 | FP-13 | 清单内容已按规格第 5 节落地，待下游确认 |
| `test-ownership.yml` 工作流 | 流程 | AGENTS.md 要求校验 `test/**` 提交尾注，当前仓库尚无该工作流 |
