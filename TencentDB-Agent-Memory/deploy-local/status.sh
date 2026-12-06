#!/usr/bin/env bash
# status.sh — 查看四个服务的进程 / 端口 / 健康状态
set -uo pipefail
DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$DEPLOY_DIR/lib.sh"

row() {  # row <name> <port> <health-path>
  local name="$1" port="$2" path="${3:-/health}"
  local pid status health
  pid="$(read_pid "$RUN_DIR/$name.pid")"
  if pid_alive "$pid"; then
    status="RUNNING (pid $pid)"
    if http_ok "http://127.0.0.1:$port$path"; then health="healthy"; else health="unhealthy"; fi
  else
    status="stopped"
    if port_pid "$port" >/dev/null 2>&1 && [[ -n "$(port_pid "$port")" ]]; then
      status="stopped (port $port held by pid $(port_pid "$port"))"
    fi
    health="-"
  fi
  printf '  %-10s :%-5s %-34s %s\n' "$name" "$port" "$status" "$health"
}

echo "TencentDB-Agent-Memory @ $TDAI_SRC"
echo "数据目录: $DATA_DIR"
echo
printf '  %-10s %-6s %-34s %s\n' "服务" "端口" "进程" "健康"
row core      "$MEMORY_CORE_PORT"
row knowledge "$KNOWLEDGE_PORT"
row panel     "$PANEL_PORT"
row proxy     "$PROXY_PORT"

echo
if [[ -s "$ADMIN_KEY_FILE" ]]; then
  printf '  admin key: %s（%s）\n' "$(mask_key "$(cat "$ADMIN_KEY_FILE")")" "$ADMIN_KEY_FILE"
else
  echo "  admin key: 未生成"
fi
if [[ -d "$DATA_DIR" ]]; then
  printf '  磁盘占用: %s\n' "$(du -sh "$DATA_DIR" 2>/dev/null | cut -f1)"
fi
echo
echo "  Panel UI   http://127.0.0.1:$PANEL_PORT/"
echo "  Knowledge  http://127.0.0.1:$KNOWLEDGE_PORT/v3/"
echo "  Core       http://127.0.0.1:$MEMORY_CORE_PORT/"
echo "  Proxy      http://127.0.0.1:$PROXY_PORT/"
