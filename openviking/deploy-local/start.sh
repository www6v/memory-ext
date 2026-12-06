#!/usr/bin/env bash
# Start OpenViking in the background and wait until /health is ready.
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

ensure_config
ensure_gguf_model
read -r HOST PORT < <(read_host_port)

if is_running; then
  echo "[start] already running (pid $(cat "$PIDFILE")) at http://$HOST:$PORT"
  exit 0
fi

if [[ -z "${ANTHROPIC_AUTH_TOKEN:-}" ]]; then
  echo "[start] warning: ANTHROPIC_AUTH_TOKEN is not set." >&2
  echo "        The VLM entry in $CONF expands \${ANTHROPIC_AUTH_TOKEN};" >&2
  echo "        export it (or replace vlm.api_key in ov.conf) before starting." >&2
  exit 1
fi

if (exec 3<>"/dev/tcp/$HOST/$PORT") 2>/dev/null; then
  echo "[start] port $HOST:$PORT already in use; refusing to start" >&2
  exit 1
fi

export OPENVIKING_CONFIG_FILE="$CONF"
export ANTHROPIC_BASE_URL="${ANTHROPIC_BASE_URL:-http://127.0.0.1:15721}"

cd "$OV_REPO"
echo "[start] launching openviking-server (config=$CONF)"
nohup "$SERVER" --config "$CONF" >> "$LOG" 2>&1 &
PID=$!
echo "$PID" > "$PIDFILE"

for _ in $(seq 1 180); do
  if curl -fsS "http://$HOST:$PORT/health" >/dev/null 2>&1; then
    echo "[start] ready at http://$HOST:$PORT (pid $PID, log $LOG)"
    exit 0
  fi
  if ! kill -0 "$PID" 2>/dev/null; then
    echo "[start] server exited during startup; last log lines:" >&2
    tail -n 40 "$LOG" >&2
    rm -f "$PIDFILE"
    exit 1
  fi
  sleep 1
done

echo "[start] timed out waiting for /health; server is still running (pid $PID)." >&2
echo "        Check $LOG" >&2
exit 1
