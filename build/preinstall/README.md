# 预装 deb 放置目录

下游团队把需要随镜像交付的 **deb 预装包**放到本目录（`build/preinstall/`），
构建时由 `scripts/build-iso.sh` 复制到 ISO 的 `/xbits/preinstall/` 并生成
`SHA256SUMS`；安装器在目标系统 chroot 内一次性 `dpkg -i` 离线安装。

## 约束

- 只接受 `.deb`；构建期用 `dpkg-deb --info` 校验格式，非法即构建失败。
- **依赖必须自包含**：安装环境不联网、不使用 `--force-depends`、不跳过安装。
  缺失依赖时安装器会显式失败并列出 `dpkg` 依赖错误，镜像不会产出“半安装”系统。
- 预装包体积**计入 ISO 1.5 GiB 预算**（`ISO_MAX_BYTES`）。
- 本目录**不提交** deb 文件（`.gitignore` 已忽略 `*.deb`）。CI 会在构建阶段
  生成一个合成测试 deb 放入本目录，验证通道真实可用（仅存在于 CI 工作区）。
- 文件名建议 `<package>_<version>_<arch>.deb`，便于排查。
