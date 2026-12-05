# Xbits OS Base（Phase 2：操作系统底座 + 基础设施层 + 自研安装器）

安全产品系统底座：基于 Ubuntu 26.04 LTS（resolute）x64 的最小化基础镜像，只提供操作系统与
基础设施能力（eBPF/XDP、veth、网络命名空间、抓包/镜像、后端对接）。业务软件不在本仓库范围。

当前阶段交付（对应 FP-01 / FP-02 / FP-13 与 Phase 2 的 FP-08 / FP-18 / FP-19）：

1. 机器可读的裁剪清单（软件包、默认服务、监听端口、内核模块）与内核能力保留基线（`build/config/`）。
2. GitHub Actions 自动构建可校验的基础 ISO，记录体积并执行完整性校验。
3. 仓库骨架、构建入口脚本与本说明。

## 目录结构

```
build/
├── README.md                        本文件
├── config/
│   ├── iso-profile.conf             构建 profile（发行版、源、卷标、压缩；体积仅记录）
│   ├── base-packages.txt            保留清单（显式安装，--no-install-recommends）
│   ├── package-remove.txt           禁止存在清单（安装后 purge，结束前断言不存在）
│   ├── service-disable.txt          需要 mask 的 systemd 单元
│   ├── listen-ports.txt             默认监听端口与入站放行清单（除 SSH 外无放行）
│   ├── kernel-modules.txt           内核模块保留/裁除清单（模块级决策，构建期执行）
│   ├── kernel-capabilities.tsv      内核能力保留基线（符号级，禁止裁剪）
│   ├── kernel-capabilities.md       能力域映射、验证方法与责任人
│   ├── installer-packages.txt       live/安装器层专用 deb 包（仅进 live 层）
│   ├── installer.sh                 自研最小安装器（行式问答 / 配置盘，GPT+ESP+LVM+ext4+GRUB）
│   ├── xbits-installer.service      live 启动单元：在 ttyS0 运行安装器
│   └── target-forbidden.txt         目标层禁用组件清单（构建期与产物期共用，AUD-5）
├── preinstall/                      下游预装 deb 放置目录（*.deb 不入库，构建时打进 ISO）
├── selftest/                        eBPF/XDP 自测：xdp_min.c 与目标侧 ebpf-selftest.sh
└── scripts/
    ├── build-iso.sh                 构建入口：debootstrap -> 裁剪 -> 分层 squashfs -> UEFI ISO -> 校验
    ├── build-installer-layer.sh     构建 live/安装器增量层（overlayfs，目标系统不被修改）
    ├── build-ebpf-selftest.sh       用 clang -target bpf 编译最小 XDP 对象
    ├── resolve-preinstall-deps.sh   预装 deb 依赖闭包解析/官方归档下载/离线模拟安装
    ├── negative-preinstall-test.sh  缺依赖 deb 负向测试（必须安装失败）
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

PM 裁定（`design/feature-spec-os-base.md` 0.3）：FP-01 的裁剪约束只适用于**安装后目标系统**。
路线 C 起安装器自研，live/安装器层同样**不含** snapd/snap/cloud-init；目标层必须独立满足 FP-01。

| 层 | ISO 内文件 | 内容 | 约束 |
|---|---|---|---|
| 目标系统层 | `casper/filesystem.squashfs` | 裁剪后的最小系统，也是安装源 | FP-01 全约束：无 snapd、无桌面、端口仅 22 |
| 安装器增量层 | `casper/filesystem.installer.squashfs` | 自研安装器脚本、systemd 单元、分区/LVM/GRUB/unsquashfs 工具 | 仅 live 层；不得进入目标系统 |

- 构建方式：`build-installer-layer.sh` 以目标 rootfs 作 overlayfs **只读 lowerdir**，安装器包与脚本只写入
  upperdir，再单独打包为 `filesystem.installer.squashfs`；目标 rootfs 构建前后不变。
- 引导方式：casper `layerfs-path=<ISO_LAYERFS_PATH>`（profile 定义），按点号回溯父层
  `filesystem.squashfs`，两层叠加为 live 环境。
- 安装器启动：live 层内置 `xbits-installer.service`（`StandardInput/TTYPath=ttyS0`，构建期 mask
  `serial-getty@ttyS0.service`），开机即运行 `/usr/lib/xbits/installer.sh`；tty1 保留 getty，
  可手动执行同一脚本（交互问答）。
- 安装器交互（`installer.sh`，9 步，全部显式校验、失败即停）：
  1. 配置盘（卷标 `XBITSINSTALL`，内含 `install.conf`）存在则无人值守读取，否则行式问答；
  2. 列出磁盘并选择目标盘（交互模式需输入 `yes` 二次确认，整盘重建）；
  3. 主机名（默认 `xbits-os`；配置盘可省略）；
  4. 静态网络：IP/CIDR、网关、DNS（netplan 以网卡 MAC 匹配，避免设备枚举顺序变化导致网卡名漂移）；
  5. GPT 分区：p1 ESP 512MiB(FAT32, esp 标志) + p2 LVM(8e00)；
  6. `pvcreate/vgcreate/lvcreate`，`mkfs.vfat -F32` ESP、`mkfs.ext4` 根；
  7. `unsquashfs -f -d /target /cdrom/casper/filesystem.squashfs`（离线，无外网依赖）；
  8. 写 fstab(UUID)、netplan 静态配置（MAC 匹配）、hostname/hosts；设置内置 **root** 口令
     （来自安装器层哈希，`chpasswd -e`），启用 root 控制台 + SSH 密码登录与 `ssh.service`；
     镜像不含任何 SSH host key，安装时在 chroot 内 `ssh-keygen -A` 为每个实例生成唯一 host key；
  9. chroot 内重建 initramfs（`dm-mod` + `MODULES=most`）并 `grub-install --target=x86_64-efi
     --no-nvram`，复制 `\EFI\BOOT\BOOTX64.EFI` 兜底，`grub-mkconfig`，屏蔽仅 live 使用的
     casper 单元，卸载后重启。
- 离线：安装过程只使用 ISO/安装介质内的 squashfs 与 live 层工具，不访问公网 apt 源。
- 账号与口令：安装时**不询问用户名/密码**，系统只有内置 **root**；root 口令来自 GitHub CI
  Secret `ROOT_PASSWORD`，构建期用 `openssl passwd -6 -stdin` 生成 SHA-512 crypt 哈希，
  **仅哈希**写入安装器层 `/etc/xbits/root-password-hash`（0400 root），ISO 内无明文。
  所有设备共用同一 root 口令（已知风险，部署后应立即修改）。
- 预装 deb 通道：下游把**真实 deb 提交到** `build/preinstall/`；构建期复制到 ISO 的
  `/xbits/preinstall/` 并生成 `SHA256SUMS`。构建期会解析每个 deb 的
  `Depends/Pre-Depends/Recommends`，以目标 rootfs 已安装包判断满足项；缺失依赖从官方
  26.04 归档下载（apt 签名校验），放入 `/xbits/preinstall-deps/` 并记录名称/版本/SHA256/来源，
  随后用本地离线池做一次模拟安装，断言零未满足依赖，否则构建失败。安装器在目标 chroot 内对
  下游 deb + 依赖 deb 一次性 `dpkg -i` 离线安装，**依赖缺失即显式失败**（不做依赖强制、不跳过）；
  安装后复验 `target-forbidden`（仅包/路径，不对下游程序套用端口策略）。
  deb 体积仅记录，不设硬上限；CI 会用带真实依赖的合成测试 deb 验证整条通道。
- eBPF/XDP 自测：目标层预装 `bpftool`，构建期用 clang 编译 `build/selftest/xdp_min.c` 并安装到
  `/usr/lib/xbits/selftest/xdp_min.o`；CI 安装后执行 `bpftool feature probe kernel`、
  `bpftool prog load`，并在临时 **veth 上 native XDP 挂载/卸载（FP-21 验收项）**。
  lo 的 generic XDP 仅作信息项（loopback 无 native XDP 钩子），不作为通过条件。
  该自测只验证内核能力，不含下游抓包程序；下游抓包程序的运行态验证不在本项目范围。
- 校验（构建期 + 产物期共用同一份 `target-forbidden.txt`，AUD-5）：
  - 构建期：`build-iso.sh` 对目标 rootfs 执行 `verify-target-clean.sh --root`；并断言目标层含
    netplan 与 sshd（安装后系统可用前提）。
  - 产物期：`verify-iso.sh` 对 ISO 内目标 squashfs 执行 `verify-target-clean.sh --squashfs`；
    断言安装器层含 `/usr/lib/xbits/installer.sh`、`xbits-installer.service` 及其启用链接。
- `filesystem.size` 取打包后 `stat -c %s`（AUD-6）。
- ISO 体积仅记录（字节/MiB 写入报告与 CI summary），不设通过/失败门槛。

需求与验收文档位于仓库根目录 `design/`（仅本地保留，不入库）；测试用例位于 `test/`（测试 Agent 独占）。

## 构建方式（只允许 CI）

项目铁律：**禁止在本地执行任何编译、构建、测试或启动服务命令**。ISO 只能由 GitHub Actions 构建。

触发方式（`.github/workflows/os-base-iso.yml`）：

- push 到 `main`；
- 针对 `main` 的 pull request（提交即触发）；
- 手动 `workflow_dispatch`。

工作流任务：

1. `config-check`：软件包/服务/监听端口/内核模块清单格式与一致性、内核能力清单完整性、脚本与
   工作流的禁用模式扫描（含负向自检）、ShellCheck（含 `build/config/installer.sh`）。
2. `build-iso`：生成合成测试 deb（含 Depends `hello` / Recommends `xxd`，仅 CI）->
   上游可用性检查 -> debootstrap/密钥环 -> 依赖闭包解析（官方归档下载 + 离线模拟安装）->
   构建（预装 deb/依赖池打包、clang 编译 XDP 自测对象）-> 校验 -> 负向测试
   （缺依赖 deb 必须安装失败）-> 上传 artifact。ISO 体积仅记录。
3. `qemu-smoke`（FP-18）：QEMU UEFI 引导 ISO，串口必须出现自研安装器启动证据。
4. `qemu-install-login`（FP-19）：配置盘（`XBITSINSTALL`，仅磁盘/静态 IP）无人值守安装 ->
   从磁盘引导 -> 以 **root** 做串口控制台登录（双向串口 + python3 交互，断言 uid=0）与 SSH
   首次登录（`accept-new` 记录指纹，断言 uid=0）双重验证；校验 LVM ext4 根、ESP 512MiB、
   仅监听 TCP 22 且无 UDP、无 snapd、静态 IP/路由/DNS、host key 唯一性与权限、grub root、
   dm-mod 可用性；验证合成预装 deb 与自动补齐依赖（`hello`/`xxd`）已安装、安装日志含
   `target-forbidden 复验通过`；eBPF 自测验收项为 veth native XDP 挂载/卸载
   （`bpftool feature probe`、`bpftool prog load`；lo generic 仅信息项）。

构建产物（artifact `os-base-iso-<sha>`）：

| 文件 | 说明 |
|---|---|
| `xbits-os-base-26.04-amd64.iso` | UEFI live ISO（El Torito + FAT ESP 结构与内容校验；真实启动见 FP-18/FP-19 的 QEMU 任务） |
| `xbits-os-base-26.04-amd64.iso.sha256` | ISO 校验值 |
| `package-manifest.txt` | 镜像内全部包与版本（FP-01 证据） |
| `package-manifest-manual.txt` | 显式安装（手动标记）包清单 |
| `package-remove-report.txt` | 禁止清单逐项状态（purged/absent） |
| `kernel-modules-report.txt` | 内核模块 keep/remove 执行结果（存在/裁除/失败） |
| `kernel-capabilities-report.txt` | 内核能力基线逐项比对（FP-13 证据） |
| `service-policy-report.txt` | systemd 单元 mask 状态 |
| `iso-verification.txt` | ISO 体积/引导结构/squashfs/分层约束校验 |
| `installer-layer-report.txt` | live/安装器层构成（安装器模式、工具包、层体积） |
| `preinstall-deps-report.txt` | 下游 deb、自动补齐依赖（名称/版本/SHA256/来源）、模拟安装结果 |
| `negative-preinstall-report.txt` | 缺依赖 deb 负向测试（dpkg 退出码与输出） |
| `apt-download.log`、`apt-simulation.log` | 依赖下载与离线模拟安装日志 |
| `build-iso.log` | 构建主日志（完整 build-iso.sh 输出） |
| `iso-size.txt`、`build-report.txt` | ISO 体积（仅记录，无硬上限）与构建记录 |

## 当前镜像形态与边界

- UEFI only（取消老 BIOS/CSM）；无 Secure Boot、无磁盘加密（用户决策）。
- casper live 根文件系统（squashfs + zstd），内核为官方 `linux-image-generic`（D-01=a3）。
- **安装器（路线 C）**：live 层内置自研安装器与 ttyS0 启动单元，安装过程离线（只读
  `/cdrom/casper/filesystem.squashfs`）；CI 通过配置盘（卷标 `XBITSINSTALL`）无人值守安装，
  再从安装后的磁盘引导验证 SSH 首次登录（FP-08/FP-18/FP-19）。
- 网络配置：安装时由操作员输入静态 IP/CIDR、网关、DNS，安装器写入 netplan；
  SSH 随安装启用，后续安全加固属 FP-12/TASK-13。`base-packages.txt` 末尾记录了待引入项。
- 开机时间（FP-04）与空载内存（FP-05）需要在 R1/V1 上实测，Phase 2 由 CI 之外的基准机验收。

## 硬指标与门禁

- ISO 体积：**仅记录**（字节/MiB 写入 `iso-size.txt`、校验报告与 CI summary），不设硬上限，
  不因体积阻断构建。裁剪仍是目标，但不以体积阈值作为门禁。
- 内核能力：`kernel-capabilities.tsv` 为禁止裁剪项。构建期在 rootfs 阶段校验符号与模块文件存在性；
  最终 squashfs 阶段只复验符号（该阶段 `m` 项的模块检查显示 `skipped`，因为产物由同一 rootfs 打包）。
- 内核模块：`kernel-modules.txt` 在 rootfs 阶段执行，keep 项缺失或 remove 项残留即构建失败。
- 监听端口：`listen-ports.txt` 由 `check-config.sh` 断言除 SSH(22/tcp) 外无放行项。
- 任何为让构建变绿而放宽期望值、跳过检查、改用降级默认值的改动都不接受，必须定位根因。

## 已知待补项

| 事项 | 影响 | 说明 |
|---|---|---|
| 安装器与安装验证 | FP-08/FP-18/FP-19 | 路线 C 自研安装器（GPT+ESP+LVM+ext4，离线）；CI 用配置盘无人值守安装并验证首次登录。TCG 下耗时长属环境限制，失败会附串口证据 |
| 真实引导验证（QEMU/物理机） | FP-02/FP-08 | 构建期做介质结构完整性校验；FP-18 已加入 QEMU UEFI 引导冒烟，物理机验证不在 CI 范围 |
| 补丁来源（官方归档/ESM） | FP-09 | 当前构建期使用官方归档 + 安全源，长期源待产品确认 |
| 硬件型号与 XDP 原生网卡 | FP-11/FP-14 | 决定固件子包裁剪与验证机型 |
| 下游能力清单书面确认 | FP-13 | 清单内容已按规格第 5 节落地，待下游确认 |
| `test-ownership.yml` 工作流 | 流程 | AGENTS.md 要求校验 `test/**` 提交尾注，当前仓库尚无该工作流 |
