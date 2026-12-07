#!/usr/bin/env bash
# 运行容器内的 openviking-server doctor(会真实调用 VLM/Embedding,较慢)。
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

require_docker
container_exists || die "容器 $CONTAINER_NAME 不存在,请先 ./deploy.sh"
docker exec "$CONTAINER_NAME" openviking-server doctor