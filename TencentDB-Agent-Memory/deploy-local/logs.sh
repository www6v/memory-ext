#!/usr/bin/env bash
# logs.sh — 查看服务日志
#   ./logs.sh              # 各服务最近 40 行
#   ./logs.sh core         # core 最近 200 行
#   ./logs.sh core -f      # 跟随
#   ./logs.sh -f           # 同时跟随四个服务
set -uo pipefail
DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$DEPLOY_DIR/lib.sh"

follow=0
svc=""
for a in "$@"; do
  case "$a" in
    -f|--follow) follow=1 ;;
    core|knowledge|panel|proxy|install) svc="$a" ;;
    -h|--help)
      sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "未知参数: $a" ;;
  esac
done

case "$svc" in
  ""|install)
    if [[ "$svc" == "install" ]]; then
      files=("$LOG_DIR"/install-*.log "$LOG_DIR"/build-*.log)
    else
      files=("$LOG_DIR"/*.log)
    fi
    shopt -s nullglob
    files=(${files[@]})
    [[ ${#files[@]} -gt 0 ]] || die "没有日志文件（$LOG_DIR）"
    if [[ $follow -eq 1 ]]; then
      exec tail -n 0 -F "${files[@]}"
    fi
    for f in "${files[@]}"; do
      echo "===== $(basename "$f") ====="
      tail -n 40 "$f"
      echo
    done
    ;;
  *)
    f="$LOG_DIR/$svc.log"
    [[ -f "$f" ]] || die "日志不存在: $f"
    if [[ $follow -eq 1 ]]; then exec tail -n 200 -F "$f"; else tail -n 200 "$f"; fi
    ;;
esac
