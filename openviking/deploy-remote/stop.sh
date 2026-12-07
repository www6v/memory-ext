#!/usr/bin/env bash
# 停止容器(保留数据目录)。再次启动用 ./start.sh。
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

require_docker
if ! container_exists; then
  log "容器 $CONTAINER_NAME 不存在,无需停止"
  exit 0
fi
log "停止容器(state=$(container_status))"
docker stop -t 30 "$CONTAINER_NAME" >/dev/null
log "已停止;数据保留在 $DATA_DIR"