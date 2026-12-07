#!/usr/bin/env bash
# Shared settings/helpers for the remote (docker) OpenViking deployment.
# 所有其它脚本都 source 本文件;真正的参数放在 config/deploy.env。
set -euo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${OV_ENV_FILE:-$DEPLOY_DIR/config/deploy.env}"
TEMPLATE="$DEPLOY_DIR/config/ov.conf.example"

if [[ ! -f "$ENV_FILE" ]]; then
  echo "[ov] missing $ENV_FILE (copy config/deploy.env.example and fill it in)" >&2
  exit 1
fi

# shellcheck disable=SC1090
set -a; source "$ENV_FILE"; set +a

: "${IMAGE_NAME:=ghcr.io/volcengine/openviking:latest}"
: "${IMAGE_MIRROR:=openviking-cn-beijing.cr.volces.com/volcengine/openviking:latest}"
: "${CONTAINER_NAME:=openviking-server}"
: "${HOST_PORT:=1933}"
: "${DATA_DIR:=$DEPLOY_DIR/data}"
: "${LEGACY_HOME:=/root/.openviking}"
: "${ADMIN_ACCOUNT_ID:=default}"
: "${ADMIN_USER_ID:=admin}"
: "${PUBLIC_BASE_URL:=}"

BASE_URL="http://127.0.0.1:${HOST_PORT}"

log()  { printf '\033[36m[ov]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[ov]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m[ov] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

require_docker() {
  command -v docker >/dev/null 2>&1 || die "docker 未安装"
  command -v curl   >/dev/null 2>&1 || die "curl 未安装"
  command -v python3 >/dev/null 2>&1 || die "python3 未安装"
  timeout 20 docker info >/dev/null 2>&1 || die "docker 守护进程不可用(docker info 失败)"
}

container_exists() { docker inspect "$CONTAINER_NAME" >/dev/null 2>&1; }

container_status() {
  docker inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo missing
}

# 用 config/ov.conf.example + config/deploy.env 渲染 data/ov.conf
render_conf() {
  [[ -f "$TEMPLATE" ]] || die "缺少配置模板 $TEMPLATE"
  mkdir -p "$DATA_DIR"
  python3 - "$TEMPLATE" "$DATA_DIR/ov.conf" "$HOST_PORT" <<'PY'
import json
import os
import pathlib
import sys

tpl_path, out_path, port = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
text = tpl_path.read_text(encoding="utf-8")

required = [
    "ROOT_API_KEY", "MINIMAX_API_KEY",
    "VLM_PROVIDER", "VLM_MODEL", "VLM_API_BASE",
    "EMBED_PROVIDER", "EMBED_MODEL", "EMBED_API_BASE",
    "EMBED_DIMENSION",
]
missing = [k for k in required if not os.environ.get(k, "").strip()]
if missing:
    sys.exit("[ov] config/deploy.env 缺少变量: " + ", ".join(missing))

for key in required:
    text = text.replace("@%s@" % key, os.environ[key].strip())
text = text.replace("@HOST_PORT@", port)

conf = json.loads(text)          # 语法校验,坏了立刻失败
out_path.write_text(json.dumps(conf, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
os.chmod(out_path, 0o600)
print("[ov] 已生成配置 %s (vlm=%s/%s, embedding=%s/%s)" % (
    out_path, os.environ["VLM_PROVIDER"], os.environ["VLM_MODEL"],
    os.environ["EMBED_PROVIDER"], os.environ["EMBED_MODEL"]))
PY
}

run_container() {
  log "启动容器 $CONTAINER_NAME (端口 $HOST_PORT,数据 $DATA_DIR)"
  docker run -d --name "$CONTAINER_NAME" \
    --restart unless-stopped \
    -p "${HOST_PORT}:${HOST_PORT}" \
    -v "${DATA_DIR}:/app/.openviking" \
    -e "OPENVIKING_SERVER_PORT=${HOST_PORT}" \
    -e "OPENVIKING_PUBLIC_BASE_URL=${PUBLIC_BASE_URL}" \
    "$IMAGE_NAME" >/dev/null
}

wait_health() {
  local i
  for i in $(seq 1 90); do
    if curl -fsS -m 3 "$BASE_URL/health" >/dev/null 2>&1; then
      log "健康检查通过: $(curl -s -m 3 "$BASE_URL/health")"
      return 0
    fi
    sleep 2
  done
  docker logs --tail 40 "$CONTAINER_NAME" >&2 || true
  die "服务 180 秒内未就绪,请查看 ./logs.sh"
}