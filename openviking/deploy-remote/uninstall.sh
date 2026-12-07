#!/usr/bin/env bash
# 卸载:删除容器(默认保留数据与镜像)。
#   ./uninstall.sh                 # 只删容器
#   ./uninstall.sh --purge-image   # 同时删除本地镜像
#   ./uninstall.sh --purge-data    # 同时删除 data/ 目录(危险!)
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

PURGE_IMAGE=0
PURGE_DATA=0
for arg in "$@"; do
  case "$arg" in
    --purge-image) PURGE_IMAGE=1 ;;
    --purge-data)  PURGE_DATA=1 ;;
    -h|--help)     sed -n '2,6p' "$0"; exit 0 ;;
    *)             die "未知参数: $arg" ;;
  esac
done

require_docker

if container_exists; then
  docker stop -t 30 "$CONTAINER_NAME" >/dev/null 2>&1 || true
  timeout 45 docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || \
    die "容器删除失败,可尝试 'sudo systemctl restart docker' 后重试"
  log "已删除容器 $CONTAINER_NAME"
else
  log "容器不存在"
fi

if [[ "$PURGE_IMAGE" -eq 1 ]]; then
  docker rmi "$IMAGE_NAME" >/dev/null 2>&1 && log "已删除镜像 $IMAGE_NAME" || warn "镜像删除失败或不存在"
fi

if [[ "$PURGE_DATA" -eq 1 ]]; then
  [[ "$DATA_DIR" == *deploy-remote* ]] || die "拒绝删除非本部署目录: $DATA_DIR"
  rm -rf -- "$DATA_DIR"
  log "已删除数据目录 $DATA_DIR"
else
  log "数据目录保留在 $DATA_DIR"
fi