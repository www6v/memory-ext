#!/usr/bin/env bash
# Show process, health and port for the local deployment.
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

read -r HOST PORT < <(read_host_port)
if is_running; then
  echo "process : running (pid $(cat "$PIDFILE"))"
else
  echo "process : stopped"
fi
if curl -fsS "http://$HOST:$PORT/health" >/dev/null 2>&1; then
  echo "health  : OK (http://$HOST:$PORT/health)"
  curl -fsS "http://$HOST:$PORT/health"; echo
else
  echo "health  : unavailable (http://$HOST:$PORT/health)"
fi
echo "config  : $CONF"
echo "log     : $LOG"
