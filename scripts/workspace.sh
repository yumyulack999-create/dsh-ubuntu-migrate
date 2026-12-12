#!/usr/bin/env bash
# DSH 工作区导出 / 导入 —— workspace.py 的薄前端
#
#   bash scripts/workspace.sh list [-v]
#   bash scripts/workspace.sh export [--workspace SEL ...] [--all] [-o DIR]
#                                   [--with-files] [--files-root DIR]
#                                   [--with-cache] [--no-attachments] [--exclude NAME] [--dry-run]
#   bash scripts/workspace.sh inspect ARCHIVE [--verify] [-v]
#   bash scripts/workspace.sh import  ARCHIVE [--target PATH] [--map OLD=NEW] [--as-title T]
#                                   [--merge auto|new|skip] [--restore-files] [--allow-running --dry-run]
#                                   [--with-cache] [--no-flags] [--force] [--dry-run]
#
# 环境变量：DSH_HOME / DSH_PORT（导入前会检查服务是否在跑）
#
# 导出的归档里有什么：
#   manifest.json                       清单 + 每个文件的 sha256
#   payload/storages/workspace.json     工作区登记项（路径、标题、会话顺序、归档/置顶）
#   payload/sessions/<projectKey>/...   会话日志（*.jsonl.zstd，不含 session.lock）
#   payload/attachments/v1/objects/...  附件对象（内容寻址，导入时去重）
#   payload/storages/session_projcache/ 投影缓存（--with-cache，可重建）
#   payload/files/<workspaceId>/...     工作区目录树（--with-files）
#
# 想搬到另一台机器的最小流程：
#   源机： bash scripts/workspace.sh export --all
#   目标： ~/dshctl.sh stop
#          bash scripts/workspace.sh import dsh-workspace-all-*.tar.gz
#          ~/dshctl.sh start
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd -P)"
DSH_HOME="${DSH_HOME:-$HOME/dsh-home}"
DSH_PORT="${DSH_PORT:-3080}"
[ -f "$DSH_HOME/.dsh-web-env" ] && . "$DSH_HOME/.dsh-web-env"
export DSH_HOME

say()  { printf '\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }

[ $# -ge 1 ] || { sed -n '2,30p' "$0"; exit 2; }

case "${1}" in
  -h|--help|help) sed -n '2,30p' "$0"; exit 0 ;;
esac

command -v python3 >/dev/null 2>&1 || die "缺 python3（sudo apt install -y python3）"
[ -d "$DSH_HOME" ] || die "DSH_HOME 不存在：$DSH_HOME（先跑 install.sh）"
PY="$HERE/workspace.py"
[ -f "$PY" ] || die "找不到 $PY"

cmd="$1"; shift

case "$cmd" in
  list|inspect)
    exec python3 "$PY" --home "$DSH_HOME" "$cmd" "$@"
    ;;
  export)
    # 会话正在写入时导出，可能拿到半条日志；不阻断，只提醒
    managed="$HOME/dsh-home"
    if [ -d "$managed" ] && [ "$(cd "$DSH_HOME" && pwd -P)" = "$(cd "$managed" && pwd -P)" ] \
       && command -v ss >/dev/null 2>&1 && ss -ltn 2>/dev/null | grep -q "127.0.0.1:$DSH_PORT"; then
      warn "服务在跑：正在进行的会话可能只导出到一半；要绝对一致的快照先 ~/dshctl.sh stop"
    fi
    exec python3 "$PY" --home "$DSH_HOME" export "$@"
    ;;
  import|import-upload)
    allow_running=0
    dry_run=0
    forwarded=()
    for a in "$@"; do
      case "$a" in -h|--help) exec python3 "$PY" --home "$DSH_HOME" "$cmd" "$@" ;; esac
      case "$a" in
        --allow-running) allow_running=1 ;;
        --dry-run) dry_run=1; forwarded+=("$a") ;;
        *) forwarded+=("$a") ;;
      esac
    done
    [ "$allow_running" = 0 ] || [ "$dry_run" = 1 ] || die "--allow-running 仅可与 --dry-run 一起使用"

    # 注册表改完要重启才生效；服务在跑时它的内存副本会覆盖我们的改动
    # 只对「本机受管实例」（默认 $HOME/dsh-home）做这项检查，外部 DSH_HOME 不受影响
    managed="$HOME/dsh-home"
    same=0
    [ -d "$managed" ] && [ "$(cd "$DSH_HOME" && pwd -P)" = "$(cd "$managed" && pwd -P)" ] && same=1
    if [ "$same" = 1 ] && command -v ss >/dev/null 2>&1 \
       && ss -ltn 2>/dev/null | grep -q "127.0.0.1:$DSH_PORT"; then
      force=0
      for a in "$@"; do [ "$a" = "--force" ] && force=1; done
      if [ "$force" = 0 ] && [ "$allow_running" = 0 ]; then
        warn "受管实例正在监听 127.0.0.1:$DSH_PORT：导入会被运行中的内存注册表覆盖"
        echo "    先停： ~/dshctl.sh stop   （看门狗一分钟内会拉起，可先 crontab -e 注释掉）"
        echo "    或者加 --force，导入后立刻 ~/dshctl.sh restart"
        die "导入中止"
      fi
      if [ "$force" = 1 ]; then
        warn "--force：服务在跑也照做，导入后请立刻 ~/dshctl.sh restart"
      else
        warn "--allow-running --dry-run：只生成只读导入计划，不写入数据"
      fi
    fi
    exec python3 "$PY" --home "$DSH_HOME" "$cmd" "${forwarded[@]}"
    ;;
  *)
    die "未知子命令：$cmd（list|export|inspect|import）"
    ;;
esac
