#!/usr/bin/env bash
# 端到端冒烟:容器内写入一份临时文档 → 等待处理完成 → 语义检索应能命中。
# 会真实消耗少量 MiniMax token(约 2k)。
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

require_docker
container_exists || die "容器 $CONTAINER_NAME 不存在"

STAMP="$(date +%s)"
NAME="smoke-${STAMP}"
docker exec "$CONTAINER_NAME" sh -c \
  "printf '# 冒烟测试 %s\n\n这是一份 OpenViking 部署冒烟测试文档，用于验证写入与检索链路。\n' > /tmp/${NAME}.md"

OUT="$(docker exec "$CONTAINER_NAME" ov add-resource "/tmp/${NAME}.md")"
echo "$OUT"
TASK="$(printf '%s\n' "$OUT" | awk '/^task_id/{print $2}')"
[[ -n "${TASK:-}" ]] || die "未拿到 task_id"

STATUS=""
for _ in $(seq 1 30); do
  STATUS="$(docker exec "$CONTAINER_NAME" ov task status "$TASK" | awk '/^status/{print $2}')"
  [[ "$STATUS" == "completed" ]] && break
  [[ "$STATUS" == "failed" ]] && die "任务失败,见 ./logs.sh"
  sleep 2
done
[[ "$STATUS" == "completed" ]] || die "任务超时(当前状态: ${STATUS:-unknown})"
log "写入任务完成"

RESULT="$(docker exec "$CONTAINER_NAME" ov find "冒烟测试文档")"
echo "$RESULT"
printf '%s' "$RESULT" | grep -q "$NAME" \
  && log "冒烟测试通过:检索命中 $NAME" \
  || die "检索未命中 $NAME,请检查 embedding 配置"