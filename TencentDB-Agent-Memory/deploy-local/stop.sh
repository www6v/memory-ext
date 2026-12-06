#!/usr/bin/env bash
# stop.sh — 停止本地栈（默认全部；也可指定 core knowledge panel proxy）
set -uo pipefail
DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$DEPLOY_DIR/lib.sh"

declare -A PORTS=(
  [proxy]="$PROXY_PORT"
  [panel]="$PANEL_PORT"
  [core]="$MEMORY_CORE_PORT"
  [knowledge]="$KNOWLEDGE_PORT"
)

targets=("$@")
if [[ ${#targets[@]} -eq 0 ]]; then
  targets=(proxy panel core knowledge)   # 与启动顺序相反
fi

rc=0
for svc in "${targets[@]}"; do
  case "$svc" in
    core|knowledge|panel|proxy)
      stop_svc "$svc" "${PORTS[$svc]}" || rc=1
      ;;
    -h|--help)
      echo "用法: ./stop.sh [core|knowledge|panel|proxy ...]"; exit 0 ;;
    *)
      err "未知服务: $svc（可选 core/knowledge/panel/proxy）"; rc=1 ;;
  esac
done
exit $rc
