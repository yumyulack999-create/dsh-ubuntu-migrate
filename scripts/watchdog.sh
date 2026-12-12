#!/usr/bin/env bash
# DSH 看门狗：端口没监听就拉起；flock 防并发，cron 每分钟跑一次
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

export DSH_HOME
export DSH_PORT DSH_BIND
export PATH="$DSH_PREFIX/node/bin:$DSH_PREFIX/bin:$PATH"
export DSH_WS_TOOL="${DSH_WS_TOOL:-$HOME/dsh-ubuntu-migrate/scripts/workspace.sh}"
export DSH_WS_IMPORT_RUNNER="${DSH_WS_IMPORT_RUNNER:-$HOME/dsh-ubuntu-migrate/scripts/workspace-ui-import.sh}"
export DSHCTL="${DSHCTL:-$HOME/dshctl.sh}"

# UI 导入期间由 workspace-ui-import.sh 暂停看门狗，避免覆盖注册表。
[ -e "$DSH_HOME/.workspace-import-in-progress" ] && exit 0

exec 9>/tmp/dsh-watchdog.lock
flock -n 9 || exit 0

ss -ltn 2>/dev/null | grep -q "$DSH_BIND:$DSH_PORT" && exit 0

# 与 UI 导入器的停服操作竞态复核，避免刚停服就被本轮 watchdog 拉起。
[ -e "$DSH_HOME/.workspace-import-in-progress" ] && exit 0

mkdir -p "$DSH_HOME/logs"

# bind 地址还没起来（例如 wg0 未 up）时不要反复拉起失败进程
if ! ip -o addr show 2>/dev/null | grep -q " $DSH_BIND/"; then
  echo "[watchdog $(date '+%F %T')] 地址 $DSH_BIND 不存在，跳过本轮" >> "$DSH_HOME/logs/watchdog.log"
  exit 0
fi
if [ ! -f "$LAUNCHER" ]; then
  echo "[watchdog] 找不到启动器 $LAUNCHER" >> "$DSH_HOME/logs/watchdog.log"
  exit 1
fi
chmod +x "$LAUNCHER" 2>/dev/null || true

args=(--no-open --host "$DSH_BIND" --port "$DSH_PORT")
[ -n "$DSH_PUBLIC_URL" ] && args+=(--public-url "$DSH_PUBLIC_URL")
[ -n "$DSH_TRUSTED_HOST" ] && args+=(--trusted-host "$DSH_TRUSTED_HOST")

cd "$HOME"
# 可执行位丢失时用 bash 兜底，避免 setsid "Permission denied"
if [ -x "$LAUNCHER" ]; then
  nohup setsid "$LAUNCHER" "${args[@]}" >> "$DSH_HOME/logs/service.log" 2>&1 &
else
  nohup setsid bash "$LAUNCHER" "${args[@]}" >> "$DSH_HOME/logs/service.log" 2>&1 &
fi
echo "[watchdog $(date '+%F %T')] 拉起 dsh web (port $DSH_PORT)" >> "$DSH_HOME/logs/watchdog.log"
