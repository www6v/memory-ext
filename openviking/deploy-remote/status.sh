#!/usr/bin/env bash
# 查看容器状态、监听端口与 /health。
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

require_docker

echo "container : $(container_exists && container_status || echo missing)"
echo "image     : $IMAGE_NAME"
echo "port      : $HOST_PORT"
echo "data dir  : $DATA_DIR"
echo "public url: ${PUBLIC_BASE_URL:-<unset>}"

if container_exists; then
  docker ps -a --filter "name=^${CONTAINER_NAME}$" \
    --format 'detail    : {{.Status}}  {{.Ports}}'
fi

if curl -fsS -m 5 "$BASE_URL/health" >/dev/null 2>&1; then
  echo "health    : OK  ($BASE_URL/health)"
  curl -fsS -m 5 "$BASE_URL/health"; echo
else
  echo "health    : unavailable ($BASE_URL/health)"
fi

echo -n "listen    : "
ss -lnt 2>/dev/null | awk -v p=":${HOST_PORT}" '$4 ~ p {print $4; found=1} END{if(!found) print "not listening"}' | head -1