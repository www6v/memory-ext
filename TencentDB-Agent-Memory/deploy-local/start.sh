#!/usr/bin/env bash
# start.sh — 源码方式本地启动 TencentDB-Agent-Memory 四件套
#   memory-core :8420  knowledge :8424  panel :8125  proxy :8096
set -uo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$DEPLOY_DIR/lib.sh"

DO_INSTALL=0
DO_BUILD=0
for arg in "$@"; do
  case "$arg" in
    --install) DO_INSTALL=1 ;;
    --build)   DO_BUILD=1 ;;
    -h|--help)
      cat <<USAGE
用法: ./start.sh [--install] [--build]

  --install   依赖缺失时执行 npm/pnpm install（首次必选）
  --build     强制重新构建 Panel 前端（web/dist）
USAGE
      exit 0 ;;
    *) die "未知参数: $arg（见 --help）" ;;
  esac
done

# ── 0. 环境文件 ────────────────────────────────────────────────────────────
if [[ ! -f "$ENV_FILE" ]]; then
  cp "$DEPLOY_DIR/config.env.example" "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  warn "未找到 config.env，已从 config.env.example 复制一份"
  warn "请先编辑 $ENV_FILE 填写 MEMORY_LLM_* / PROXY_UPSTREAM_*，再重新运行。"
  warn "（本次仍会启动服务，但 LLM 相关能力不可用）"
fi

# 重新加载一遍，确保拿到刚生成的 KNOWLEDGE_SERVICE_KEY 等
if [[ -f "$ENV_FILE" ]]; then
  set -a; # shellcheck disable=SC1090
  source "$ENV_FILE"; set +a
fi

[[ -d "$TDAI_SRC" ]] || die "源码目录不存在: $TDAI_SRC（设置 TDAI_SRC 或检查 config.env）"
[[ -n "$NODE_BIN" && -x "$NODE_BIN" ]] || die "找不到 Node 运行时（可用 TDAI_NODE 指定 Node 22 路径）"
export PATH="$(dirname "$NODE_BIN"):$PATH"
need_cmd npm
need_cmd pnpm
need_cmd curl
mkdir -p "$DATA_DIR" "$CONF_DIR" "$LOG_DIR" "$RUN_DIR" \
  "$DATA_DIR/memory-core" "$DATA_DIR/memory-core/logs" \
  "$DATA_DIR/knowledge" "$DATA_DIR/panel" "$DATA_DIR/proxy"

# ── 1. 依赖 ────────────────────────────────────────────────────────────────
install_all() {
  info "安装依赖（首次较慢，输出见 logs/install-*.log）"
  local rc=0
  if [[ ! -d "$CORE_DIR/node_modules" ]]; then
    ( cd "$CORE_DIR" && npm install --no-audit --no-fund ) >>"$LOG_DIR/install-core.log" 2>&1 || rc=1
  fi
  if [[ ! -d "$KNOWLEDGE_DIR/node_modules" ]]; then
    ( cd "$KNOWLEDGE_DIR" && pnpm install ) >>"$LOG_DIR/install-knowledge.log" 2>&1 || rc=1
  fi
  if [[ ! -d "$PANEL_DIR/node_modules" ]]; then
    ( cd "$PANEL_DIR" && pnpm install ) >>"$LOG_DIR/install-panel.log" 2>&1 || rc=1
  fi
  if [[ ! -d "$PANEL_DIR/web/node_modules" ]]; then
    ( cd "$PANEL_DIR/web" && npm install --no-audit --no-fund ) >>"$LOG_DIR/install-panel.log" 2>&1 || rc=1
  fi
  if [[ ! -d "$PROXY_DIR/node_modules" ]]; then
    ( cd "$PROXY_DIR" && pnpm install ) >>"$LOG_DIR/install-proxy.log" 2>&1 || rc=1
  fi
  [[ $rc -eq 0 ]] || die "依赖安装失败，请查看 logs/install-*.log"
  ok "依赖就绪"
}

missing_deps=0
for d in "$CORE_DIR" "$KNOWLEDGE_DIR" "$PANEL_DIR" "$PROXY_DIR"; do
  [[ -d "$d/node_modules" ]] || missing_deps=1
done
[[ -d "$PANEL_DIR/web/node_modules" ]] || missing_deps=1

if [[ $missing_deps -eq 1 || $DO_INSTALL -eq 1 ]]; then
  install_all
fi

# ── 2. Panel 前端构建 ──────────────────────────────────────────────────────
if [[ ! -f "$PANEL_DIR/web/dist/index.html" || $DO_BUILD -eq 1 ]]; then
  info "构建 Panel 前端 → $PANEL_DIR/web/dist"
  ( cd "$PANEL_DIR/web" && npm run build ) >>"$LOG_DIR/build-panel-web.log" 2>&1 \
    || die "Panel 前端构建失败，查看 logs/build-panel-web.log"
  ok "Panel 前端构建完成"
fi

# ── 3. 生成配置 ────────────────────────────────────────────────────────────
ensure_knowledge_key

gen_core_config() {
  cat >"$CONF_DIR/tdai-gateway.yaml" <<YAML
# 由 deploy-local/start.sh 生成，每次启动覆盖
deployMode: standalone
stateBackend: local

server:
  port: ${MEMORY_CORE_PORT}
  host: 127.0.0.1

data:
  baseDir: "${DATA_DIR}/memory-core"

llm:
  baseUrl: "${MEMORY_LLM_BASE_URL:-}"
  apiKey: "${MEMORY_LLM_API_KEY:-}"
  model: "${MEMORY_LLM_MODEL:-}"
  maxTokens: 32000
  timeoutMs: 300000

memory:
  promptMode: ${MEMORY_PROMPT_MODE}
  capture: { enabled: true }
  extraction:
    enabled: true
    enableDedup: true
    maxMemoriesPerSession: 20
  persona:
    triggerEveryN: 50
    maxScenes: 15
    triggerMode: current
  pipeline:
    everyNConversations: 5
    enableWarmup: true
    l1IdleTimeoutSeconds: 600
    l2DelayAfterL1Seconds: 90
    l2MinIntervalSeconds: 900
    l2MaxIntervalSeconds: 3600
  recall:
    enabled: true
    maxResults: 5
    scoreThreshold: 0.3
    strategy: hybrid
    timeoutMs: 5000
  storeBackend: sqlite
  embedding:
    provider: none

skill:
  enabled: true
  routing:
    mode: bm25
    searchTopK: 20
  extraction:
    enabled: true
    maxIterations: 16
    queue:
      backend: local
      keyPrefix: tdai
      resultTtlSeconds: 86400
      lockTtlMs: 600000
      maxRetries: 2
      retryBackoffsMs: [5000, 15000]
  resources:
    maxResourceSizeBytes: 5000000
YAML
}

gen_panel_instances() {
  cat >"$CONF_DIR/metadata-instances.json" <<JSON
{
  "instances": [
    {
      "id": "default",
      "name": "default",
      "gateway_endpoint": "http://127.0.0.1:${MEMORY_CORE_PORT}",
      "proxy_endpoint": "http://127.0.0.1:${PROXY_PORT}",
      "api_key": "${MEMORY_CORE_GATEWAY_API_KEY:-local}"
    }
  ]
}
JSON
}

gen_proxy_config() {
  local auth="$PROXY_ENABLE_AUTH" tdai="$PROXY_ENABLE_TDAI" sess="$PROXY_ENABLE_SESSION_INIT"
  if [[ "$PROXY_FULL_STACK" == "1" ]]; then auth=1; tdai=1; sess=1; fi
  [[ "$sess" == "1" && "$auth" != "1" ]] && auth=1
  local bauth="false" btdai="false" bsess="false"
  [[ "$auth" == "1" ]] && bauth="true"
  [[ "$tdai" == "1" ]] && btdai="true"
  [[ "$sess" == "1" ]] && bsess="true"
  cat >"$CONF_DIR/proxy.yaml" <<YAML
# 由 deploy-local/start.sh 生成，每次启动覆盖
server:
  host: 127.0.0.1
  port: ${PROXY_PORT}
  forwardTimeoutMs: 600000

upstream:
  url: "${PROXY_UPSTREAM_URL:-}"
  apiKey: "${PROXY_UPSTREAM_API_KEY:-}"

log:
  file: ""
  level: info
  backend: console

storage:
  enabled: true
  backend: sqlite
  ttlDays: 7
  sqlite:
    dbPath: "${DATA_DIR}/proxy/proxy.db"
  cos:
    rootPrefix: "proxy_cache/"
    endpointDomain: ""
    shark:
      baseUrl: "http://gateway.example.com:8000"
      timeoutMs: 10000
      retryCount: 2
      refreshBufferMs: 120000
  fs:
    fsRoot: "${DATA_DIR}/proxy/storage"

tdai:
  enabled: ${btdai}
  endpoint: "http://127.0.0.1:${MEMORY_CORE_PORT}"
  apiKey: "${MEMORY_CORE_GATEWAY_API_KEY:-local}"
  serviceId: default
  memory:
    enabled: true
    inject: true
    writeL0: true
    recallL1: true
    injectL2L3: true

skill:
  endpoint: "http://127.0.0.1:${MEMORY_CORE_PORT}"
  serviceToken: "${MEMORY_CORE_GATEWAY_API_KEY:-local}"

knowledge:
  enabled: ${btdai}
  endpoint: "http://127.0.0.1:${MEMORY_CORE_PORT}"
  serviceToken: "${MEMORY_CORE_GATEWAY_API_KEY:-local}"
  serviceId: default

auth:
  enabled: ${bauth}
  url: "http://127.0.0.1:${MEMORY_CORE_PORT}"
  timeoutMs: 5000

sessionInit:
  enabled: ${bsess}
  maxRetries: 3
  injectAgentContext: true
  injectTaskContext: true
  headerAutoSelect:
    enabled: true
    teamHeader: "x-team-id"
    agentHeader: "x-agent-id"
    taskHeader: "x-task-id"
    onMismatch: "form"

costGuard:
  enabled: false

injection:
  enabled: true
  injectors:
    - skill
    - knowledge
    - tdai-memory

redis:
  enabled: false
YAML
}

gen_core_config
gen_panel_instances
gen_proxy_config
# 生成的配置里含 LLM / 内部凭据，收紧到仅本人可读
chmod 600 "$CONF_DIR"/*.yaml "$CONF_DIR"/*.json 2>/dev/null || true

# ── 4. LLM 配置提醒 ────────────────────────────────────────────────────────
if [[ -z "${MEMORY_LLM_BASE_URL:-}" || -z "${MEMORY_LLM_API_KEY:-}" || -z "${MEMORY_LLM_MODEL:-}" ]]; then
  warn "MEMORY_LLM_{BASE_URL,API_KEY,MODEL} 未配置：L1/L2/L3 抽取与 wiki ingest 不会工作"
fi
if [[ -z "${PROXY_UPSTREAM_URL:-}" || -z "${PROXY_UPSTREAM_API_KEY:-}" ]]; then
  warn "PROXY_UPSTREAM_{URL,API_KEY} 未配置：proxy 可以启动，但转发上游会失败"
fi

# ── 5. 启动服务 ────────────────────────────────────────────────────────────
start_knowledge() {
  if pid_alive "$(read_pid "$RUN_DIR/knowledge.pid")" && http_ok "http://127.0.0.1:$KNOWLEDGE_PORT/health"; then
    ok "knowledge 已在运行（:$KNOWLEDGE_PORT）"; return 0
  fi
  port_free "$KNOWLEDGE_PORT" || die "端口 $KNOWLEDGE_PORT 被占用: $(port_pid "$KNOWLEDGE_PORT")"
  info "启动 knowledge (:$KNOWLEDGE_PORT)"
  start_svc knowledge "$KNOWLEDGE_DIR" \
    env PORT="$KNOWLEDGE_PORT" API_PREFIX=/v3 \
      KNOWLEDGE_DATA_DIR="$DATA_DIR/knowledge" \
      KNOWLEDGE_DB_PATH="$DATA_DIR/knowledge/knowledge.db" \
      KNOWLEDGE_SSH_KEY_DIR="$DATA_DIR/knowledge/ssh-keys" \
      KNOWLEDGE_PUBLIC_BASE_URL="http://127.0.0.1:$KNOWLEDGE_PORT/v3" \
      TMC_CALLBACK_URL="http://127.0.0.1:$PANEL_PORT" \
      KNOWLEDGE_SERVICE_KEY="$KNOWLEDGE_SERVICE_KEY" \
      LLM_MODE="${KNOWLEDGE_LLM_MODE:-custom}" \
      LLM_PROTOCOL="$MEMORY_LLM_PROTOCOL" \
      LLM_API_KEY="${MEMORY_LLM_API_KEY:-}" \
      LLM_BASE_URL="${MEMORY_LLM_BASE_URL:-}" \
      LLM_MODEL="${MEMORY_LLM_MODEL:-Memory-Model}" \
      LLM_MAX_TOKENS="${LLM_MAX_TOKENS:-32768}" \
      LLM_TIMEOUT_MS="${LLM_TIMEOUT_MS:-1200000}" \
      LOG_LEVEL="${LOG_LEVEL:-info}" \
    "$NODE_BIN" --import tsx/esm "$KNOWLEDGE_DIR/src/server.ts"
  wait_http "http://127.0.0.1:$KNOWLEDGE_PORT/health" 90 \
    || { warn "knowledge 启动失败，日志: $LOG_DIR/knowledge.log"; tail -n 30 "$LOG_DIR/knowledge.log" >&2; return 1; }
  ok "knowledge 就绪 → http://127.0.0.1:$KNOWLEDGE_PORT/v3/"
}

start_core() {
  if pid_alive "$(read_pid "$RUN_DIR/core.pid")" && http_ok "http://127.0.0.1:$MEMORY_CORE_PORT/health"; then
    ok "memory-core 已在运行（:$MEMORY_CORE_PORT）"; return 0
  fi
  port_free "$MEMORY_CORE_PORT" || die "端口 $MEMORY_CORE_PORT 被占用: $(port_pid "$MEMORY_CORE_PORT")"
  info "启动 memory-core (:$MEMORY_CORE_PORT)"
  start_svc core "$CORE_DIR" \
    env TDAI_GATEWAY_CONFIG="$CONF_DIR/tdai-gateway.yaml" \
      TDAI_GATEWAY_PORT="$MEMORY_CORE_PORT" \
      TDAI_GATEWAY_HOST=127.0.0.1 \
      TDAI_DATA_DIR="$DATA_DIR/memory-core" \
      TDAI_GATEWAY_API_KEY="$MEMORY_CORE_GATEWAY_API_KEY" \
      STORE_MODE=sqlite \
      MEMORY_PROMPT_MODE="$MEMORY_PROMPT_MODE" \
      LOG_PATH="$DATA_DIR/memory-core/logs" \
      LOG_LEVEL="${LOG_LEVEL:-info}" \
    "$NODE_BIN" --import tsx/esm "$CORE_DIR/src/gateway/server.ts"
  wait_http "http://127.0.0.1:$MEMORY_CORE_PORT/health" 120 \
    || { warn "memory-core 启动失败，日志: $LOG_DIR/core.log"; tail -n 30 "$LOG_DIR/core.log" >&2; return 1; }
  ok "memory-core 就绪 → http://127.0.0.1:$MEMORY_CORE_PORT/"
}

start_panel() {
  if pid_alive "$(read_pid "$RUN_DIR/panel.pid")" && http_ok "http://127.0.0.1:$PANEL_PORT/health"; then
    ok "panel 已在运行（:$PANEL_PORT）"; return 0
  fi
  port_free "$PANEL_PORT" || die "端口 $PANEL_PORT 被占用: $(port_pid "$PANEL_PORT")"
  info "启动 panel (:$PANEL_PORT)"
  start_svc panel "$PANEL_DIR" \
    env HOST=127.0.0.1 PORT="$PANEL_PORT" \
      UI_DIST_DIR="$PANEL_DIR/web/dist" \
      METADATA_INSTANCES_CONFIG="$CONF_DIR/metadata-instances.json" \
      METADATA_REMOTE_TIMEOUT_MS=15000 \
      KNOWLEDGE_SERVICE_URL="http://127.0.0.1:$KNOWLEDGE_PORT" \
      KNOWLEDGE_AUTH_TOKEN="$KNOWLEDGE_SERVICE_KEY" \
      KNOWLEDGE_TIMEOUT_MS=15000 \
      KNOWLEDGE_LLM_BINDING_SYNC=0 \
      KNOWLEDGE_LLM_PROXY_BASE_URL="http://127.0.0.1:$PROXY_PORT" \
      TDAI_AGENT_TEMPLATE_DIR="$DATA_DIR/panel/agent-templates" \
      PANEL_AUTH_IDENTITY_STORE_PATH="$DATA_DIR/panel/panel-auth-identities.json" \
      WIKI_TEXT_FILE_MAX_BYTES="${WIKI_TEXT_FILE_MAX_BYTES:-524288}" \
      WIKI_BINARY_FILE_MAX_BYTES="${WIKI_BINARY_FILE_MAX_BYTES:-10485760}" \
      LOG_LEVEL="${LOG_LEVEL:-info}" LOG_FORMAT="${LOG_FORMAT:-pretty}" \
    "$NODE_BIN" --import tsx/esm "$PANEL_DIR/src/index.ts"
  wait_http "http://127.0.0.1:$PANEL_PORT/health" 90 \
    || { warn "panel 启动失败，日志: $LOG_DIR/panel.log"; tail -n 30 "$LOG_DIR/panel.log" >&2; return 1; }
  ok "panel 就绪 → http://127.0.0.1:$PANEL_PORT/"
}

start_proxy() {
  if pid_alive "$(read_pid "$RUN_DIR/proxy.pid")" && http_ok "http://127.0.0.1:$PROXY_PORT/health"; then
    ok "proxy 已在运行（:$PROXY_PORT）"; return 0
  fi
  port_free "$PROXY_PORT" || die "端口 $PROXY_PORT 被占用: $(port_pid "$PROXY_PORT")"
  info "启动 proxy (:$PROXY_PORT)"
  start_svc proxy "$PROXY_DIR" \
    env PROXY_DB_PATH="$DATA_DIR/proxy/proxy.db" \
      LOG_LEVEL="${LOG_LEVEL:-info}" \
    "$NODE_BIN" --import tsx/esm "$PROXY_DIR/src/index.ts" --config "$CONF_DIR/proxy.yaml"
  wait_http "http://127.0.0.1:$PROXY_PORT/health" 90 \
    || { warn "proxy 启动失败，日志: $LOG_DIR/proxy.log"; tail -n 30 "$LOG_DIR/proxy.log" >&2; return 1; }
  ok "proxy 就绪 → http://127.0.0.1:$PROXY_PORT/"
}

# ── 6. admin 初始化 ────────────────────────────────────────────────────────
init_admin() {
  local auth=()
  [[ -n "$MEMORY_CORE_GATEWAY_API_KEY" ]] && auth=(-H "Authorization: Bearer $MEMORY_CORE_GATEWAY_API_KEY")
  local key code body
  if [[ -s "$ADMIN_KEY_FILE" ]]; then
    key="$(cat "$ADMIN_KEY_FILE")"
  else
    key="$(gen_user_key)"
  fi
  code="$(curl -sS -o "$RUN_DIR/init-admin.json" -w '%{http_code}' -m 10 \
    -X POST -H 'Content-Type: application/json' -H 'x-tdai-service-id: default' \
    "${auth[@]}" \
    "http://127.0.0.1:$MEMORY_CORE_PORT/v3/internal/meta/user/init-admin" \
    -d "{\"username\":\"$MEMORY_CORE_ADMIN_USERNAME\",\"user_key\":\"$key\"}" 2>/dev/null || echo 000)"
  case "$code" in
    200)
      umask 077; printf '%s' "$key" >"$ADMIN_KEY_FILE"; chmod 600 "$ADMIN_KEY_FILE"
      ok "admin 已创建，user_key 保存到 $ADMIN_KEY_FILE"
      ;;
    409)
      if [[ -s "$ADMIN_KEY_FILE" ]]; then
        ok "admin 已存在，复用 $ADMIN_KEY_FILE"
      else
        warn "admin 已存在但 $ADMIN_KEY_FILE 缺失，无法恢复 user_key（可删除 data/memory-core 后重来）"
      fi
      ;;
    *)
      warn "init-admin 返回 HTTP=$code：$(cat "$RUN_DIR/init-admin.json" 2>/dev/null | head -c 300)"
      ;;
  esac
  if [[ -s "$ADMIN_KEY_FILE" ]]; then
    code="$(curl -sS -o /dev/null -w '%{http_code}' -m 10 -X POST \
      -H 'Content-Type: application/json' -H 'x-tdai-service-id: default' "${auth[@]}" \
      "http://127.0.0.1:$MEMORY_CORE_PORT/v3/meta/auth/verify" \
      -d "{\"user_key\":\"$(cat "$ADMIN_KEY_FILE")\"}" 2>/dev/null || echo 000)"
    if [[ "$code" == "200" ]]; then
      ok "admin user_key 校验通过（$(mask_key "$(cat "$ADMIN_KEY_FILE")")）"
    else
      warn "admin user_key 校验失败（HTTP=$code）"
    fi
  fi
}

start_knowledge || exit 1
start_core || exit 1
start_panel || exit 1
init_admin
start_proxy || exit 1

echo
echo "═══════════════════════════════════════════════════════════════════"
echo " TencentDB-Agent-Memory 本地栈已启动"
echo "═══════════════════════════════════════════════════════════════════"
printf '  Panel UI     http://127.0.0.1:%s/\n' "$PANEL_PORT"
printf '  Knowledge    http://127.0.0.1:%s/v3/   (docs: /docs)\n' "$KNOWLEDGE_PORT"
printf '  Memory Core  http://127.0.0.1:%s/\n' "$MEMORY_CORE_PORT"
printf '  Proxy        http://127.0.0.1:%s/\n' "$PROXY_PORT"
if [[ -s "$ADMIN_KEY_FILE" ]]; then
  printf '  admin key    %s   (%s)\n' "$(mask_key "$(cat "$ADMIN_KEY_FILE")")" "$ADMIN_KEY_FILE"
fi
echo
echo "  登录 Panel 用 admin key；Claude Code 接入："
printf '    export ANTHROPIC_BASE_URL=http://127.0.0.1:%s\n' "$PROXY_PORT"
echo  '    export ANTHROPIC_API_KEY=<任意值，或 proxy auth 开启后的 user_key>'
echo
echo "  状态 ./status.sh   日志 ./logs.sh   停止 ./stop.sh"
echo "═══════════════════════════════════════════════════════════════════"
