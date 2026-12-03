# xbits-os

安全产品系统底座（操作系统基础底座 + 基础设施层）。业务软件不在本仓库实现。

- 目标平台：Ubuntu 26.04 LTS（resolute）x86_64，UEFI
- 交付物：裁剪清单、内核能力保留基线、CI 自动构建的最小化基础 ISO
- 详细说明：见 [build/README.md](build/README.md)

## 快速入口

| 内容 | 路径 |
|---|---|
| 构建入口脚本 | `build/scripts/build-iso.sh` |
| 裁剪与能力清单 | `build/config/` |
| CI 工作流 | `.github/workflows/os-base-iso.yml` |
| 需求与验收文档（仅本地） | `design/` |

## 开发约束

本地禁止执行编译、构建、测试或启动服务命令；所有验证通过 GitHub Actions 完成，只通过 PR 合并进入 `main`。
