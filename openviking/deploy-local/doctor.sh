#!/usr/bin/env bash
# Run OpenViking's built-in environment/config doctor.
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

ensure_config
export OPENVIKING_CONFIG_FILE="$CONF"
export ANTHROPIC_BASE_URL="${ANTHROPIC_BASE_URL:-http://127.0.0.1:15721}"
cd "$OV_REPO"
exec "$SERVER" doctor --config "$CONF"
