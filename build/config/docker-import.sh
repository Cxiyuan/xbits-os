#!/bin/bash
# 首次启动导入 Docker 镜像（oneshot，由 xbits-docker-import.service 调用）。
# 顺序（审计 P2）：校验 SHA256 -> docker load -> 校验镜像可见 -> 写成功标记 -> 最后删 tar。
# 任一前置步骤失败都保留全部 tar，服务非零退出，下次启动可重试。
# 不启动 compose 中定义的服务（只 load 镜像）。
set -Eeuo pipefail

# 允许测试覆盖路径（生产默认值固定）。
BUNDLE="${XBITS_DOCKER_BUNDLE:-/var/lib/xbits/docker-bundle}"
MARKER="${XBITS_DOCKER_MARKER:-/var/lib/xbits/docker-import.done}"
COMPOSE="$BUNDLE/docker-compose.yaml"
SUMS="$BUNDLE/SHA256SUMS"

log() {
  printf '[xbits-docker-import] %s\n' "$*"
}

fail() {
  printf '[xbits-docker-import] ERROR: %s\n' "$*" >&2
  exit 1
}

log "开始（$(date -u '+%Y-%m-%dT%H:%M:%SZ')）"
[[ -r $COMPOSE && -s $COMPOSE ]] || fail "compose 不存在/不可读/为空: $COMPOSE"

# 等 dockerd 就绪（最多 120s）。
ready=no
for _ in $(seq 1 60); do
  if docker info >/dev/null 2>&1; then
    ready=yes
    break
  fi
  sleep 2
done
[[ $ready == "yes" ]] || fail "dockerd 未在 120s 内就绪"
log "dockerd 就绪"

mapfile -t TARS < <(find "$BUNDLE" -maxdepth 1 -type f -name '*.tar' -print | sort)
if (( ${#TARS[@]} == 0 )); then
  fail "bundle 中没有 *.tar 镜像包（compose 已提供但无镜像）"
fi

# 1) 镜像 tar 完整性：按构建期 SHA256SUMS 预检；不符则不 load、不删、失败。
[[ -f $SUMS ]] || fail "缺少镜像清单 SHA256SUMS: $SUMS"
if ! sha_out=$(cd "$BUNDLE" && sha256sum -c SHA256SUMS 2>&1); then
  printf '%s\n' "$sha_out" >&2
  fail "镜像包 SHA256 校验失败：保留全部 tar，不执行 docker load"
fi
printf '%s\n' "$sha_out" | sed 's/^/[xbits-docker-import] sha256: /'
# 清单必须覆盖所有 tar（防止未列入清单的包被加载）。
for tar in "${TARS[@]}"; do
  if ! awk -v n="${tar##*/}" '$2 == n { found = 1 } END { exit found ? 0 : 1 }' "$SUMS"; then
    fail "镜像包未列入 SHA256SUMS: ${tar##*/}"
  fi
done
log "镜像 tar 完整性校验通过（${#TARS[@]} 个）"

# 2) 逐个 load；任一失败保留全部 tar。
REFS_TMP=$(mktemp)
IDS_TMP=$(mktemp)
trap 'rm -f "$REFS_TMP" "$IDS_TMP"' EXIT
failed=0
for tar in "${TARS[@]}"; do
  log "加载镜像包: ${tar##*/}"
  if load_out=$(docker load -i "$tar" 2>&1); then
    printf '%s\n' "$load_out" | sed 's/^/[xbits-docker-import] /'
    printf '%s\n' "$load_out" | sed -n 's/^Loaded image: //p' >> "$REFS_TMP"
    printf '%s\n' "$load_out" | sed -n 's/^Loaded image ID: //p' >> "$IDS_TMP"
  else
    printf '%s\n' "$load_out" >&2
    log "加载失败: ${tar##*/}"
    failed=1
  fi
done
if (( failed != 0 )); then
  log "至少一个镜像加载失败：保留全部 tar，服务失败以便下次启动重试"
  exit 1
fi
mapfile -t LOADED_REFS < <(sort -u "$REFS_TMP")
mapfile -t LOADED_IDS < <(sort -u "$IDS_TMP")
if (( ${#LOADED_REFS[@]} == 0 && ${#LOADED_IDS[@]} == 0 )); then
  fail "docker load 未报告任何镜像引用/ID：保留全部 tar"
fi

# 3) 校验 docker images 能看到预期镜像；失败保留全部 tar。
IMAGES_OUT=$(docker images --format '{{.Repository}}:{{.Tag}}') \
  || fail "docker images 执行失败：保留全部 tar"
for ref in "${LOADED_REFS[@]}"; do
  if ! printf '%s\n' "$IMAGES_OUT" | grep -qxF "$ref"; then
    fail "docker images 缺少已加载镜像: $ref（保留全部 tar）"
  fi
done
for id in "${LOADED_IDS[@]}"; do
  docker image inspect "$id" >/dev/null 2>&1 \
    || fail "docker image inspect 失败: $id（保留全部 tar）"
done
log "镜像可见性校验通过（refs=${#LOADED_REFS[@]} ids=${#LOADED_IDS[@]}）"

# 4) 写成功标记；失败则保留全部 tar（下次启动仍会重试）。
touch "$MARKER" || fail "写入成功标记失败: $MARKER（保留全部 tar）"
log "成功标记已写入: $MARKER"

# 5) 最后才删除镜像 tar；成功后 compose 保留。
for tar in "${TARS[@]}"; do
  rm -f -- "$tar" || fail "删除镜像包失败: ${tar##*/}"
done
remaining=$(find "$BUNDLE" -maxdepth 1 -type f -name '*.tar' | wc -l)
(( remaining == 0 )) || fail "删除后仍存在 $remaining 个镜像包"

printf '%s\n' "$IMAGES_OUT" | sort | sed 's/^/[xbits-docker-import] image: /'
log "全部镜像已加载、校验通过并删除 tar；compose 保留"
