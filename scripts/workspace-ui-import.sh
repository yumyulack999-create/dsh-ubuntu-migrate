#!/usr/bin/env bash
# UI 导入的后台执行器。让脚本脱离 DSH web 进程后再停服，避免自杀请求中断导入。
set -euo pipefail

ARCHIVE="$1"
TOOL="$2"
CONTROL="$3"
DSH_HOME="$4"
STATUS_FILE="$5"
DSH_PORT="$6"
shift 6
export DSH_HOME DSH_PORT

LOG="$DSH_HOME/logs/workspace-ui-import.log"
MARKER="$DSH_HOME/.workspace-import-in-progress"
mkdir -p "$DSH_HOME/logs"
printf 'running\n' > "$STATUS_FILE"
touch "$MARKER"

restart_service() {
  printf 'failed\n' > "$STATUS_FILE"
  rm -f "$MARKER"
  "$CONTROL" start >> "$LOG" 2>&1 || true
}
trap restart_service EXIT

echo "[$(date -Is)] stopping DSH before import" >> "$LOG"
"$CONTROL" stop >> "$LOG" 2>&1

# 等待监听端口释放，避免并发写入 workspace.json。
stopped_checks=0
for _ in $(seq 1 30); do
  if ! ss -ltn 2>/dev/null | grep -Eq ":$DSH_PORT[[:space:]]"; then
    stopped_checks=$((stopped_checks + 1))
    [ "$stopped_checks" -ge 2 ] && break
  else
    stopped_checks=0
  fi
  sleep 1
done
if ss -ltn 2>/dev/null | grep -Eq ":$DSH_PORT[[:space:]]"; then
  printf 'failed\n' > "$STATUS_FILE"
  echo "[$(date -Is)] DSH did not stop on port $DSH_PORT" >> "$LOG"
  exit 1
fi

echo "[$(date -Is)] importing $ARCHIVE" >> "$LOG"
if ! bash "$TOOL" import "$ARCHIVE" "$@" >> "$LOG" 2>&1; then
  printf 'failed\n' > "$STATUS_FILE"
  echo "[$(date -Is)] import failed; service will be started again" >> "$LOG"
  exit 1
fi

printf 'imported\n' > "$STATUS_FILE"
rm -f "$MARKER"
trap - EXIT
if "$CONTROL" start >> "$LOG" 2>&1; then
  printf 'complete\n' > "$STATUS_FILE"
  echo "[$(date -Is)] import completed and DSH started" >> "$LOG"
else
  printf 'restart-failed\n' > "$STATUS_FILE"
  echo "[$(date -Is)] import completed but DSH failed to start" >> "$LOG"
  exit 1
fi
