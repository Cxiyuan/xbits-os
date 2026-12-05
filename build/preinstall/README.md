# 预装 deb 放置目录

下游团队把需要随镜像交付的 **真实 deb 预装包提交到本目录**（`build/preinstall/`），
构建时由 `scripts/build-iso.sh` 复制到 ISO 的 `/xbits/preinstall/` 并生成
`SHA256SUMS`；安装器在目标系统 chroot 内一次性 `dpkg -i` 离线安装。

## 约束

- 只接受 `.deb`；构建期用 `dpkg-deb --info` 校验格式，非法即构建失败。
- **依赖必须自包含**：安装环境不联网、不使用依赖强制选项、不跳过安装。
  缺失依赖时安装器会显式失败并列出 `dpkg` 依赖错误，镜像不会产出“半安装”系统。
- 安装预装包后会对目标系统重新执行 `target-forbidden.txt` 检查（禁用包/路径）；
  若预装包引入禁用组件，安装失败。
- 预装包体积**仅记录，不设硬上限**（`iso-size.txt` 记录下游/依赖/总计字节数）。
- 构建期会解析依赖（Depends/Pre-Depends/Recommends），从官方 26.04 归档补齐缺失依赖并做
  离线模拟安装确认；补齐的依赖放入 ISO `/xbits/preinstall-deps/`，与下游 deb 一起离线安装。
- 本目录允许并鼓励提交 deb（随仓库版本化）；CI 还会额外生成一个合成测试 deb
  （`xbits-preinstall-selftest`）验证通道，仅存在于 CI 工作区、不入库。
- 文件名建议 `<package>_<version>_<arch>.deb`，便于排查。
