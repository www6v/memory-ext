#!/usr/bin/env bash
# Stop the OpenViking server started by start.sh.
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

if ! is_running; then
  echo "[stop] not running"
  rm -f "$PIDFILE"
  # Clean up stragglers that match this deployment's config.
  pkill -f "openviking-server --config $CONF" 2>/dev/null || true
  exit 0
fi

PID=$(cat "$PIDFILE")
echo "[stop] stopping pid $PID"
kill "$PID"
for _ in $(seq 1 30); do
  kill -0 "$PID" 2>/dev/null || break
  sleep 1
done
if kill -0 "$PID" 2>/dev/null; then
  echo "[stop] pid $PID did not exit, sending SIGKILL"
  kill -9 "$PID" 2>/dev/null || true
fi
pkill -f "openviking-server --config $CONF" 2>/dev/null || true
rm -f "$PIDFILE"
echo "[stop] stopped"
