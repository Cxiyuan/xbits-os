# 预装文件目录（按根镜像映射）

把**已编译好的纯二进制程序与定制 .so 库**提交到本目录。构建时按“相对路径 = 目标绝对路径”
镜像到 ISO 的 `/xbits/preinstall-files/`，安装时复制到目标系统根：

| 本目录 | 目标系统 |
|---|---|
| `build/preinstall-files/opt/xbits/foo` | `/opt/xbits/foo` |
| `build/preinstall-files/usr/local/bin/bar` | `/usr/local/bin/bar` |

## 规则

- 允许普通文件与**相对符号链接**（用于 so 版本链，如 `libfoo.so.1 -> libfoo.so.1.2.3`）。
  链接解析后的最终目标必须落在**本目录提交的文件集合内**（可经链内其他链接），
  不允许借道池内非预装路径指向系统文件（如 `../../etc/passwd`），也不允许指向目录。
- 禁止：绝对路径、`..` 越界、绝对/越界符号链接、设备/fifo/socket 等特殊文件。
- 权限属主固定：`root:root`；源文件带可执行位 → `0755`，否则 `0644`。
- 构建期生成 `SHA256SUMS`（普通文件相对路径）、`SYMLINKS.txt`、`MODES.txt` 并随 ISO 交付；
  安装前逐项校验（缺文件/多文件/哈希不符/链接不符即失败，不跳过）。
- 安装顺序：复制预装文件 → 安装预装 deb（含自动补齐依赖）→ 统一 `ldconfig` →
  `target-forbidden` 复验。若预装文件会覆盖目标系统已有文件，安装显式失败。
  含 `*.so*` 的目录会写入 `/etc/ld.so.conf.d/xbits-preinstall.conf`，确保 `ldconfig` 能找到
  非默认搜索路径（如 `/opt/...`）下的库；该配置文件已存在时安装失败（不覆盖系统文件）。
- 安装时**不会执行**这些二进制，只复制文件并运行 `ldconfig`。
- 体积仅记录，不设硬上限。
- `README.md`、`.gitkeep`、`.gitignore` 不参与安装；本目录**不要**添加 `.gitignore` 忽略二进制。
