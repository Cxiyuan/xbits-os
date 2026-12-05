# Docker 镜像预装目录

把需要随镜像交付的 **Docker 镜像 tar 包**与 `docker-compose.yaml` 提交到本目录。

## 规则

- 镜像用 `docker save -o <name>.tar <repo>:<tag>` 导出，放在本目录（顶层 `*.tar`）。
- 必须提供 `docker-compose.yaml`（首启服务只校验可读性，不执行 `docker compose up`）。
- 构建期复制到 ISO 的 `/docker_images/`；安装器复制到目标
  `/var/lib/xbits/docker-bundle/`，不在安装阶段执行任何 docker 命令。
- 系统首次启动由 `xbits-docker-import.service` 逐个 `docker load -i`；**全部成功**后才删除
  tar 包，保留 compose；任一失败保留 tar 并让服务失败（下次启动重试），成功后写
  `/var/lib/xbits/docker-import.done` 防重复。
- 体积仅记录，不设硬上限。

## 说明

- 仓库内可提交 tar/compose（不要用 `.gitignore` 忽略镜像包）。
- docker/compose 来自 Docker 官方 apt 仓库（构建期验签安装），见 `build/config/docker-packages.txt`。
