#!/usr/bin/env bash
# 首次部署 / 按当前配置重建(幂等)。
#
#   ./deploy.sh                # 用本地已有镜像部署;数据目录为空时自动从 $LEGACY_HOME 迁移
#   ./deploy.sh --pull         # 先拉取最新镜像(国内源优先,失败回退 ghcr.io)
#   ./deploy.sh --keep-conf    # 不重新渲染 data/ov.conf,保留手工修改
#
# 执行内容: 检查环境 → 准备密钥 → (拉镜像) → 迁移/准备数据目录 → 渲染 ov.conf
#           → 重建容器 → 等 /health → 创建默认账号与管理员 → 写 ovcli.conf
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

DO_PULL=0
RENDER=1
for arg in "$@"; do
  case "$arg" in
    --pull)      DO_PULL=1 ;;
    --keep-conf) RENDER=0 ;;
    -h|--help)   sed -n '2,9p' "$0"; exit 0 ;;
    *)           die "未知参数: $arg(见 --help)" ;;
  esac
done

require_docker

# ---------------------------------------------------------------- 1. 管理密钥
if [[ -z "${ROOT_API_KEY:-}" ]]; then
  ROOT_API_KEY="$(openssl rand -hex 24)"
  export ROOT_API_KEY
  printf '\n# 自动生成的 root 管理密钥\nROOT_API_KEY=%s\n' "$ROOT_API_KEY" >> "$ENV_FILE"
  log "已生成 ROOT_API_KEY 并写回 $ENV_FILE"
fi

# ---------------------------------------------------------------- 2. 镜像
if [[ "$DO_PULL" -eq 1 ]] || ! docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
  log "拉取镜像(国内源): $IMAGE_MIRROR"
  if docker pull "$IMAGE_MIRROR"; then
    docker tag "$IMAGE_MIRROR" "$IMAGE_NAME"
  else
    warn "国内源不可用,回退到 $IMAGE_NAME(跨境可能很慢)"
    docker pull "$IMAGE_NAME"
  fi
else
  log "本地已有镜像 $IMAGE_NAME(加 --pull 可更新)"
fi

# ---------------------------------------------------------------- 3. 数据目录
if [[ ! -d "$DATA_DIR" ]] || [[ -z "$(ls -A "$DATA_DIR" 2>/dev/null || true)" ]]; then
  if [[ -d "$LEGACY_HOME" ]]; then
    log "首次部署:从 $LEGACY_HOME 迁移既有配置与数据 → $DATA_DIR"
    mkdir -p "$DATA_DIR"
    cp -a "$LEGACY_HOME/." "$DATA_DIR/"
  fi
fi
mkdir -p "$DATA_DIR"

# ---------------------------------------------------------------- 4. ov.conf
if [[ "$RENDER" -eq 1 ]]; then
  render_conf
else
  [[ -f "$DATA_DIR/ov.conf" ]] || die "--keep-conf 但 $DATA_DIR/ov.conf 不存在"
  log "保留现有配置 $DATA_DIR/ov.conf"
fi
chmod 600 "$DATA_DIR/ov.conf" 2>/dev/null || true

# ---------------------------------------------------------------- 5. 容器
if container_exists; then
  log "已存在容器 $CONTAINER_NAME(state=$(container_status)),先停止再重建"
  docker stop -t 30 "$CONTAINER_NAME" >/dev/null 2>&1 || true
  if ! timeout 45 docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1; then
    die "容器删除失败(常见于卡在 Dead 状态)。请执行 'sudo systemctl restart docker' 后重跑本脚本"
  fi
fi
run_container
wait_health

# ---------------------------------------------------------------- 6. 账号
log "初始化默认账号与管理员用户"
OPENVIKING_URL="$BASE_URL" python3 "$DEPLOY_DIR/bootstrap.py"

# ---------------------------------------------------------------- 7. 摘要
cat <<EOF

✅ OpenViking 部署完成
   容器       : $CONTAINER_NAME   (restart: unless-stopped)
   本地地址   : $BASE_URL
   外网地址   : ${PUBLIC_BASE_URL:-未配置(PUBLIC_BASE_URL 为空)}
   Web Studio : ${PUBLIC_BASE_URL:-$BASE_URL}/studio
   MCP 端点   : ${PUBLIC_BASE_URL:-$BASE_URL}/mcp
   配置文件   : $DATA_DIR/ov.conf
   数据目录   : $DATA_DIR (容器内 /app/.openviking)
   工作区     : $DATA_DIR/data
   日常运维   : ./status.sh | ./logs.sh | ./stop.sh | ./start.sh | ./doctor.sh

提醒:对外访问需要在云厂商安全组放行 TCP $HOST_PORT。
EOF