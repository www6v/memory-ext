#!/usr/bin/env bash
# lib.sh — deploy-local 公共函数（被 start/stop/status/logs 引用）
set -uo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${TDAI_ENV_FILE:-$DEPLOY_DIR/config.env}"

if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

# 源码目录：环境变量优先，否则定位到 memory-ext 旁边的 TencentDB-Agent-Memory
if [[ -z "${TDAI_SRC:-}" ]]; then
  TDAI_SRC="$(cd "$DEPLOY_DIR/../../../TencentDB-Agent-Memory" 2>/dev/null && pwd || true)"
fi
TDAI_SRC="${TDAI_SRC%/}"

CORE_DIR="$TDAI_SRC/MemoryCore"
KNOWLEDGE_DIR="$TDAI_SRC/MemoryKnowledge"
PANEL_DIR="$TDAI_SRC/MemoryPanel"
PROXY_DIR="$TDAI_SRC/MemoryProxy"

DATA_DIR="$DEPLOY_DIR/data"
CONF_DIR="$DEPLOY_DIR/conf"
LOG_DIR="$DEPLOY_DIR/logs"
RUN_DIR="$DEPLOY_DIR/run"
ADMIN_KEY_FILE="$DEPLOY_DIR/.admin-key"

# ── Node 运行时 ─────────────────────────────────────────────────────────────
# MemoryProxy 启动时硬性检查 process.version 必须 v22.x，其它三个服务要求 >=22，
# 因此统一用 Node 22 跑。可用 TDAI_NODE 显式指定。
if [[ -z "${TDAI_NODE:-}" ]]; then
  for cand in "$HOME"/node/node-v22*/bin/node; do
    [[ -x "$cand" ]] && { TDAI_NODE="$cand"; break; }
  done
fi
[[ -n "${TDAI_NODE:-}" ]] || TDAI_NODE="$(command -v node || true)"
NODE_BIN="$TDAI_NODE"

: "${MEMORY_CORE_PORT:=8420}"
: "${KNOWLEDGE_PORT:=8424}"
: "${PANEL_PORT:=8125}"
: "${PROXY_PORT:=8096}"
: "${MEMORY_CORE_ADMIN_USERNAME:=admin}"
: "${MEMORY_PROMPT_MODE:=code}"
: "${MEMORY_LLM_PROTOCOL:=openai}"
: "${MEMORY_CORE_GATEWAY_API_KEY:=}"
: "${KNOWLEDGE_SERVICE_KEY:=}"
: "${PROXY_ENABLE_AUTH:=0}"
: "${PROXY_ENABLE_TDAI:=0}"
: "${PROXY_ENABLE_SESSION_INIT:=0}"
: "${PROXY_FULL_STACK:=0}"

info() { printf '[info] %s\n' "$*"; }
ok()   { printf '[ ok ] %s\n' "$*"; }
warn() { printf '[warn] %s\n' "$*" >&2; }
err()  { printf '[err ] %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1"; }

read_pid() { local f="$1"; [[ -f "$f" ]] && tr -dc '0-9' <"$f" | head -c 12; }

pid_alive() { local p="${1:-}"; [[ -n "$p" ]] && kill -0 "$p" 2>/dev/null; }

port_pid() {
  ss -ltnp "sport = :$1" 2>/dev/null | sed -n 's/.*pid=\([0-9]\+\).*/\1/p' | head -n1
}

port_free() { [[ -z "$(port_pid "$1")" ]]; }

http_ok() { curl -fsS -m 3 "$1" >/dev/null 2>&1; }

wait_http() {
  local url="$1" timeout="${2:-60}" i
  for ((i = 0; i < timeout * 2; i++)); do
    http_ok "$url" && return 0
    sleep 0.5
  done
  return 1
}

wait_port_free() {
  local port="$1" timeout="${2:-15}" i
  for ((i = 0; i < timeout * 2; i++)); do
    port_free "$port" && return 0
    sleep 0.5
  done
  return 1
}

rotate_log() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  local size
  size="$(wc -c <"$f" | tr -d ' ')"
  if [[ "${size:-0}" -gt $((10 * 1024 * 1024)) ]]; then
    mv -f "$f" "$f.1"
  fi
}

# start_svc <name> <workdir> <command...>
start_svc() {
  local name="$1" dir="$2"
  shift 2
  local log="$LOG_DIR/$name.log"
  mkdir -p "$LOG_DIR" "$RUN_DIR"
  rotate_log "$log"
  (
    cd "$dir" || exit 1
    exec nohup "$@" >>"$log" 2>&1 </dev/null
  ) &
  echo "$!" >"$RUN_DIR/$name.pid"
}

# 进程命令行里带上绝对源码路径，stop 时用来自证“这是我们的进程”
owned_by_us() {
  local pid="$1"
  [[ -r "/proc/$pid/cmdline" ]] || return 1
  tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | grep -qF -- "$TDAI_SRC"
}

kill_tree() {
  local pid="$1" sig="${2:-TERM}" child
  if command -v pgrep >/dev/null 2>&1; then
    for child in $(pgrep -P "$pid" 2>/dev/null || true); do
      kill_tree "$child" "$sig"
    done
  fi
  kill "-$sig" "$pid" 2>/dev/null || true
}

# stop_svc <name> <port>
stop_svc() {
  local name="$1" port="$2" pid
  pid="$(read_pid "$RUN_DIR/$name.pid")"
  if ! pid_alive "$pid"; then
    local owner
    owner="$(port_pid "$port")"
    if [[ -n "$owner" ]] && owned_by_us "$owner"; then
      pid="$owner"
    else
      if [[ -n "$owner" ]]; then
        warn "$name: 端口 $port 被非本部署进程占用（pid $owner），跳过"
      else
        info "$name: 未运行"
      fi
      rm -f "$RUN_DIR/$name.pid"
      return 0
    fi
  fi
  kill_tree "$pid" TERM
  local i
  for ((i = 0; i < 20; i++)); do
    pid_alive "$pid" || break
    sleep 0.5
  done
  if pid_alive "$pid"; then
    warn "$name: 未响应 TERM，强制结束"
    kill_tree "$pid" KILL
  fi
  wait_port_free "$port" 10 >/dev/null || warn "$name: 端口 $port 仍被占用"
  rm -f "$RUN_DIR/$name.pid"
  ok "$name: 已停止"
}

gen_user_key() {
  local raw
  raw="$(openssl rand -base64 48 2>/dev/null | LC_ALL=C tr -dc 'A-Za-z0-9' | head -c 32)"
  [[ -n "$raw" ]] || raw="$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | head -c 32)"
  printf 'sk-mem-%s' "$raw"
}

ensure_knowledge_key() {
  if [[ -n "$KNOWLEDGE_SERVICE_KEY" ]]; then
    return 0
  fi
  local key="ks-svc-$(openssl rand -base64 36 2>/dev/null | LC_ALL=C tr -dc 'A-Za-z0-9' | head -c 32)"
  KNOWLEDGE_SERVICE_KEY="$key"
  if [[ -f "$ENV_FILE" ]]; then
    if grep -q '^KNOWLEDGE_SERVICE_KEY=' "$ENV_FILE"; then
      sed -i "s|^KNOWLEDGE_SERVICE_KEY=.*|KNOWLEDGE_SERVICE_KEY=$key|" "$ENV_FILE"
    else
      printf '\nKNOWLEDGE_SERVICE_KEY=%s\n' "$key" >>"$ENV_FILE"
    fi
    chmod 600 "$ENV_FILE" 2>/dev/null || true
  fi
  info "已生成 KNOWLEDGE_SERVICE_KEY 并写回 config.env"
}

mask_key() {
  local k="$1"
  if [[ ${#k} -le 12 ]]; then printf '***'; else printf '%s****%s' "${k:0:8}" "${k: -4}"; fi
}
