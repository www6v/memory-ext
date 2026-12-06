#!/usr/bin/env bash
# Shared settings for the local OpenViking deployment.
set -euo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OV_REPO="${OV_REPO:-/home/wangwei/wei/workspacePy/memory/OpenViking}"
PYTHON="$OV_REPO/.venv/bin/python"
SERVER="$OV_REPO/.venv/bin/openviking-server"
CONF="$DEPLOY_DIR/config/ov.conf"
CONF_TEMPLATE="$DEPLOY_DIR/config/ov.conf.example"
DATA_DIR="$DEPLOY_DIR/data"
LOG_DIR="$DEPLOY_DIR/logs"
RUN_DIR="$DEPLOY_DIR/run"
PIDFILE="$RUN_DIR/openviking.pid"
LOG="$LOG_DIR/server.log"
TOOLS="$DEPLOY_DIR/tools"
GGUF_MODEL="$HOME/.cache/openviking/models/bge-small-zh-v1.5-f16.gguf"
GGUF_URL="https://hf-mirror.com/CompendiumLabs/bge-small-zh-v1.5-gguf/resolve/main/bge-small-zh-v1.5-f16.gguf"

# Server host/port are read from ov.conf so there is a single source of truth.
read_host_port() {
  "$PYTHON" - "$CONF" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
srv = cfg.get("server") or {}
print(srv.get("host") or "127.0.0.1", srv.get("port") or 1933)
PY
}

ensure_config() {
  mkdir -p "$RUN_DIR" "$LOG_DIR" "$DATA_DIR" "$DEPLOY_DIR/config"
  if [[ ! -f "$CONF" ]]; then
    sed "s|__WORKSPACE__|$DATA_DIR|" "$CONF_TEMPLATE" > "$CONF"
    chmod 600 "$CONF"
    echo "[init] created $CONF"
  fi
}

ensure_gguf_model() {
  if [[ -s "$GGUF_MODEL" ]]; then
    return 0
  fi
  echo "[init] downloading local embedding model -> $GGUF_MODEL"
  mkdir -p "$(dirname "$GGUF_MODEL")"
  curl -fL --retry 3 -o "$GGUF_MODEL.part" "$GGUF_URL"
  mv "$GGUF_MODEL.part" "$GGUF_MODEL"
  echo "[init] embedding model ready ($(du -h "$GGUF_MODEL" | cut -f1))"
}

is_running() {
  [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null
}

# Keep LiteLLM fully offline for model metadata/telemetry (raw.githubusercontent.com
# is unreachable here and each call would otherwise stall on a fetch timeout).
export LITELLM_LOCAL_MODEL_COST_MAP="${LITELLM_LOCAL_MODEL_COST_MAP:-True}"
export LITELLM_TELEMETRY="${LITELLM_TELEMETRY:-False}"
