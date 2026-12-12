#!/usr/bin/env bash
# DSH 运维入口：dshctl status|start|stop|restart|logs|token|verify|watchdog|ws|access
# 环境变量：DSH_HOME / DSH_PREFIX / DSH_PORT / DSH_PUBLIC_URL / DSH_TRUSTED_HOST
set -uo pipefail

DSH_HOME="${DSH_HOME:-$HOME/dsh-home}"
# 公网参数持久化（install.sh 或 nginx-dsh.sh 会写）
[ -f "$DSH_HOME/.dsh-web-env" ] && . "$DSH_HOME/.dsh-web-env"
DSH_PREFIX="${DSH_PREFIX:-$HOME/.local}"
DSH_PORT="${DSH_PORT:-3080}"
DSH_BIND="${DSH_BIND:-127.0.0.1}"
DSH_PUBLIC_URL="${DSH_PUBLIC_URL:-}"
DSH_TRUSTED_HOST="${DSH_TRUSTED_HOST:-}"
LAUNCHER="${DSH_LAUNCHER:-$HOME/dsh-ubuntu-migrate/bin/dsh.sh}"
WATCHDOG="${DSH_WATCHDOG:-$HOME/dsh-watchdog.sh}"
WS_TOOL="${DSH_WS_TOOL:-$HOME/dsh-ubuntu-migrate/scripts/workspace.sh}"
export DSH_WS_TOOL="$WS_TOOL"
export DSH_WS_IMPORT_RUNNER="${DSH_WS_IMPORT_RUNNER:-$(dirname "$WS_TOOL")/workspace-ui-import.sh}"
export DSHCTL="${DSHCTL:-$HOME/dshctl.sh}"

export DSH_HOME
export DSH_PORT DSH_BIND
export PATH="$DSH_PREFIX/node/bin:$DSH_PREFIX/bin:$PATH"

running() { ss -ltn 2>/dev/null | grep -q "$DSH_BIND:$DSH_PORT"; }

start() {
  if running; then echo "已在运行（端口 $DSH_PORT）"; return 0; fi
  args=(--no-open --host "$DSH_BIND" --port "$DSH_PORT")
  [ -n "$DSH_PUBLIC_URL" ] && args+=(--public-url "$DSH_PUBLIC_URL")
  [ -n "$DSH_TRUSTED_HOST" ] && args+=(--trusted-host "$DSH_TRUSTED_HOST")
  mkdir -p "$DSH_HOME/logs"
  chmod +x "$LAUNCHER" 2>/dev/null || true
  cd "$HOME"
  if [ -x "$LAUNCHER" ]; then
    nohup setsid "$LAUNCHER" "${args[@]}" >> "$DSH_HOME/logs/service.log" 2>&1 &
  else
    nohup setsid bash "$LAUNCHER" "${args[@]}" >> "$DSH_HOME/logs/service.log" 2>&1 &
  fi
  for _ in $(seq 1 20); do sleep 1; running && { echo "已启动"; return 0; }; done
  echo "启动超时，看日志：dshctl logs 80" >&2; return 1
}

stop() {
  pkill -f "dsh/lib/bin.js.*--port $DSH_PORT" 2>/dev/null || true
  pkill -f "dsh web .*--port $DSH_PORT" 2>/dev/null || true
  sleep 1
  running && echo "仍在运行（可能被看门狗拉起；先停 cron）" || echo "已停止"
}

case "${1:-status}" in
  status)
    running && echo "运行中（$DSH_BIND:$DSH_PORT）" || echo "未运行"
    pgrep -af 'dsh/lib/bin.js' | grep -v grep | head -3 || true
    ;;
  start) start ;;
  stop) stop ;;
  restart) stop; sleep 1; start ;;
  logs) tail -n "${2:-40}" "$DSH_HOME/logs/service.log" ;;
  token)
    grep -oE "http://[0-9a-zA-Z.-]+(:[0-9]+)?/\?token=[A-Za-z0-9_-]*" "$DSH_HOME/logs/service.log" | tail -1
    [ -n "$DSH_PUBLIC_URL" ] && echo "（首次访问用上面地址；之后直接开 ${DSH_PUBLIC_URL}）"
    ;;
  verify) bash "${DSH_VERIFY:-$HOME/dsh-ubuntu-migrate/scripts/verify.sh}" 2>&1 | tail -20 ;;
  watchdog) tail -n 20 "$DSH_HOME/logs/watchdog.log" 2>/dev/null || echo "无记录" ;;
  access)
    shift || true
    ACC="${DSH_ACCESS:-$HOME/dsh-ubuntu-migrate/scripts/access.sh}"
    [ -f "$ACC" ] || ACC="$(cd "$(dirname "$0")" && pwd -P)/access.sh"
    [ -f "$ACC" ] || { echo "找不到 access.sh（设置 DSH_ACCESS 或回到仓库目录）" >&2; exit 1; }
    exec bash "$ACC" "$@"
    ;;
  ws|workspace)
    shift || true
    [ -f "$WS_TOOL" ] || WS_TOOL="$(cd "$(dirname "$0")" && pwd -P)/workspace.sh"
    [ -f "$WS_TOOL" ] || { echo "找不到 $WS_TOOL（设置 DSH_WS_TOOL 或回到仓库目录执行）" >&2; exit 1; }
    exec bash "$WS_TOOL" "$@"
    ;;
  *) cat <<'EOF'
用法：dshctl {status|start|stop|restart|logs [n]|token|verify|watchdog|ws <子命令>}

  access show|apply|doctor|rollback   访问模式（跳板/网关/WG，见 docs/ACCESS.md）
  ws list [-v]                     列出工作区
  ws export [--all|--workspace SEL] [-o DIR] [--with-files] [--with-cache]
  ws inspect ARCHIVE [--verify]
  ws import ARCHIVE [--target PATH] [--map OLD=NEW] [--restore-files] [--force]
EOF
     ;;
esac
