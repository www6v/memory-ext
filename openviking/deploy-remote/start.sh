#!/usr/bin/env bash
# 启动容器(不存在则按当前 data/ov.conf 创建)并等待 /health 就绪。
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

require_docker

if ! container_exists; then
  [[ -f "$DATA_DIR/ov.conf" ]] || die "缺少 $DATA_DIR/ov.conf,请先运行 ./deploy.sh"
  run_container
elif [[ "$(container_status)" != "running" ]]; then
  log "启动已存在的容器 $CONTAINER_NAME"
  docker start "$CONTAINER_NAME" >/dev/null
else
  log "容器已在运行"
fi

wait_health