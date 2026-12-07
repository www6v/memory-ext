#!/usr/bin/env bash
# 跟踪容器日志:  ./logs.sh [行数]   (默认 100 行)
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

require_docker
container_exists || die "容器 $CONTAINER_NAME 不存在"
exec docker logs --tail "${1:-100}" -f "$CONTAINER_NAME"