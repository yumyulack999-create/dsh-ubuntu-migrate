#!/usr/bin/env bash
# DSH 便携版 → Ubuntu(Web/CLI) 一次性迁移脚本
# 用法：
#   bash install.sh              # 正常安装（缺 node 会先停下并给命令）
#   bash install.sh --install-node   # 允许脚本自己下载官方 Node 24 到 $DSH_PREFIX/node
#   bash install.sh --skip-plugins   # 只装 DSH + 铺配置，不装 purge/qwen（排障用）
#   bash install.sh --skip-daemon    # 不起守护（只装不启动）
#   bash install.sh --dry-run        # 只打印计划，不动文件
#
# 环境变量（都可覆盖）：
#   DSH_HOME     默认 ~/dsh-home
#   DSH_PREFIX   默认 ~/.local          （npm 全局前缀，dsh 落在 $DSH_PREFIX/bin/dsh）
#   DSH_VERSION  默认 0.2.2-rc.3        （与便携版一致；purge 1.7.26 声明 compatible）
#   DSH_PROFILE  默认 web
#   DSH_PORT     默认 3080
#   DSH_PUBLIC_URL / DSH_TRUSTED_HOST   公网反代时填（如 http://1.2.3.4/ 与 1.2.3.4）
#
# 访问模式（可选，装完即可用 dshctl access 调整）：
#   --access local            只监听 127.0.0.1（默认，最安全）
#   --access public           公网 80 反代（旧方案，token+cookie）
#   --access gateway-jump     跳板 + 本机 TLS/口令网关（配 --edge-whitelist 跳板IP）
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd -P)"
# Windows 打的 tar 不保留 unix 权限位，先本地补齐（幂等）
chmod +x "$HERE/install.sh" "$HERE"/bin/*.sh "$HERE"/scripts/*.sh 2>/dev/null || true
DSH_HOME="${DSH_HOME:-$HOME/dsh-home}"
DSH_PREFIX="${DSH_PREFIX:-$HOME/.local}"
DSH_VERSION="${DSH_VERSION:-0.2.2-rc.3}"
DSH_PROFILE="${DSH_PROFILE:-web}"
DSH_PORT="${DSH_PORT:-3080}"
DSH_PUBLIC_URL="${DSH_PUBLIC_URL:-}"
DSH_TRUSTED_HOST="${DSH_TRUSTED_HOST:-}"
PLUGINS="$HERE/plugins"
PAYLOAD="$HERE/payload"
PROFILE_DIR="$DSH_HOME/profiles/$DSH_PROFILE"
INSTALL_NODE=0
ACCESS_PROFILE=""
EDGE_WHITELIST_ARG=""
BASIC_USER_ARG="admin"
SKIP_ACCESS=0
SKIP_PLUGINS=0
SKIP_DAEMON=0
DRY_RUN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --install-node) INSTALL_NODE=1 ;;
    --skip-plugins) SKIP_PLUGINS=1 ;;
    --skip-daemon)  SKIP_DAEMON=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --access) ACCESS_PROFILE="$2"; shift ;;
    --edge-whitelist) EDGE_WHITELIST_ARG="$2"; shift ;;
    --basic-user) BASIC_USER_ARG="$2"; shift ;;
    --skip-access) SKIP_ACCESS=1 ;;
    -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
  shift
done

say()  { printf '\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }
run()  { if [ "$DRY_RUN" = 1 ]; then printf '    $ %s\n' "$*"; else "$@"; fi; }

say "计划：DSH_HOME=$DSH_HOME  PREFIX=$DSH_PREFIX  VERSION=$DSH_VERSION  PROFILE=$DSH_PROFILE  PORT=$DSH_PORT"

# ── 0. 基础依赖 ────────────────────────────────────────────────────────────
say "检查基础依赖"
missing=()
for bin in curl tar git python3; do command -v "$bin" >/dev/null 2>&1 || missing+=("$bin"); done
if [ ${#missing[@]} -gt 0 ]; then
  warn "缺少：${missing[*]}"
  echo "    sudo apt update && sudo apt install -y curl tar git python3 python3-venv build-essential"
  die "先补齐依赖再跑本脚本"
fi

# ── 1. Node ────────────────────────────────────────────────────────────────
say "检查 Node（DSH 0.2.2-rc.3 要求 >= 24.9.0）"
node_version_ok() {
  command -v node >/dev/null 2>&1 || return 1
  local v major minor
  v="$(node -p 'process.versions.node')"
  major="${v%%.*}"; minor="$(echo "$v" | cut -d. -f2)"
  [ "$major" -gt 24 ] || { [ "$major" -eq 24 ] && [ "$minor" -ge 9 ]; }
}
if node_version_ok; then
  say "Node $(node -v) 可用"
elif [ "$INSTALL_NODE" = 1 ]; then
  say "下载官方 Node 24 到 $DSH_PREFIX/node（不需要 sudo）"
  latest="$(curl -fsSL https://nodejs.org/dist/index.json \
    | python3 -c 'import json,sys;d=json.load(sys.stdin);v=[x["version"] for x in d if x["version"].startswith("v24.") and x.get("lts") is not False];print(v[0])')"
  case "$(uname -m)" in x86_64) arch=x64 ;; aarch64|arm64) arch=arm64 ;; *) die "未知架构 $(uname -m)" ;; esac
  mkdir -p "$DSH_PREFIX/node"
  run curl -fsSL "https://nodejs.org/dist/$latest/node-$latest-linux-$arch.tar.gz" -o /tmp/dsh-node.tar.gz
  run tar -xzf /tmp/dsh-node.tar.gz -C "$DSH_PREFIX/node" --strip-components=1
  export PATH="$DSH_PREFIX/node/bin:$PATH"
  node -v >/dev/null || die "Node 解包后仍不可用"
else
  if [ "$DRY_RUN" = 1 ]; then
    warn "dry-run：Node 不满足，正式安装前需要先解决（--install-node 或 nvm/NodeSource）"
  else
    warn "Node 缺失或低于 24.9.0"
    cat <<'EOF'
    三种任选其一，然后重跑：
      A) 脚本代劳（无 sudo）：   bash install.sh --install-node
      B) nvm：                   curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash
                                 source ~/.nvm/nvm.sh && nvm install 24 && nvm alias default 24
      C) NodeSource（要 sudo）： curl -fsSL https://deb.nodesource.com/setup_24.x | sudo -E bash -
                                 sudo apt install -y nodejs
EOF
    die "Node 版本不满足"
  fi
fi

# ── 2. pnpm（dsh plugin 转发给它） ──────────────────────────────────────────
say "检查 pnpm（dsh plugin 依赖 PATH 上的 pnpm）"
export PATH="$DSH_PREFIX/node/bin:$DSH_PREFIX/bin:$PATH"
if ! command -v pnpm >/dev/null 2>&1; then
  run npm install -g --prefix "$DSH_PREFIX" pnpm@11
  export PATH="$DSH_PREFIX/node/bin:$DSH_PREFIX/bin:$PATH"
fi
pnpm -v >/dev/null 2>&1 || die "pnpm 仍不可用，检查 $DSH_PREFIX/bin 是否在 PATH"

# ── 3. 装 DSH ──────────────────────────────────────────────────────────────
say "安装 @deepseek-ai/dsh@$DSH_VERSION 到 $DSH_PREFIX"
if [ -x "$DSH_PREFIX/bin/dsh" ] && "$DSH_PREFIX/bin/dsh" --version 2>/dev/null | grep -q "$DSH_VERSION"; then
  say "已存在同版本，跳过"
else
  run npm install -g --prefix "$DSH_PREFIX" "@deepseek-ai/dsh@$DSH_VERSION"
fi
DSH_BIN="$DSH_PREFIX/bin/dsh"
[ "$DRY_RUN" = 1 ] || [ -x "$DSH_BIN" ] || die "dsh 未安装成功"
DSH_CLI="$DSH_PREFIX/lib/node_modules/@deepseek-ai/dsh/lib/bin.js"
[ "$DRY_RUN" = 1 ] || [ -f "$DSH_CLI" ] || die "找不到 dsh CLI 入口：$DSH_CLI"

# ── 4. 建 profile + 装插件 ──────────────────────────────────────────────────
export DSH_HOME
say "初始化 profile：$DSH_PROFILE（首次会从官方模板 dsh-base + dsh-web-app 生成）"

# 从 git clone 得到的目录通常没有 plugins/*.tgz（Release 资产里才有）
if [ ! -f "$PLUGINS/dsh-purge-community-1.7.26.tgz" ]; then
  warn "缺少 $PLUGINS/dsh-purge-community-1.7.26.tgz"
  echo "    从仓库 clone 的场景：请到 Release 下载完整包，或用"
  echo "    dsh plugin --profile $DSH_PROFILE add dsh-purge-community@1.7.26（需网络）"
  echo "    本次将跳过插件安装与补丁应用（配置仍会铺好）。"
  SKIP_PLUGINS=1
fi

if [ -f "$PLUGINS/yaml-2.9.1.tgz" ]; then
  run "$DSH_BIN" plugin --profile "$DSH_PROFILE" add --config.auto-install-peers=false --config.node-linker=hoisted "$PLUGINS/yaml-2.9.1.tgz"
fi
if [ "$SKIP_PLUGINS" = 1 ]; then
  warn "按参数跳过 purge / qwen-studio"
else
  say "安装 dsh-purge-community 1.7.26 + dsh-qwen-studio 3.1.3（本地 tgz，不依赖 GitHub）"
  run "$DSH_BIN" plugin --profile "$DSH_PROFILE" add --config.auto-install-peers=false --config.node-linker=hoisted \
      "$PLUGINS/dsh-purge-community-1.7.26.tgz" "$PLUGINS/dsh-qwen-studio-3.1.3.tgz"
fi

say "安装工作区导入 / 导出界面插件"
run "$DSH_BIN" plugin --profile "$DSH_PROFILE" add --config.auto-install-peers=false --config.node-linker=hoisted \
    "$HERE/plugins/dsh-workspace-manager"

say "安装服务器状态监控插件"
run "$DSH_BIN" plugin --profile "$DSH_PROFILE" add --config.auto-install-peers=false --config.node-linker=hoisted \
    "$HERE/plugins/dsh-server-monitor"

# ── 5. 铺配置 ──────────────────────────────────────────────────────────────
say "复制可选配置：prompt-inject.md / 助手预设 / 红队技能 / qwen 状态"
run mkdir -p "$DSH_HOME" "$PROFILE_DIR"
if [ -f "$PAYLOAD/prompt-inject.md" ]; then
  run cp -f "$PAYLOAD/prompt-inject.md" "$DSH_HOME/prompt-inject.md"
else
  warn "未提供 payload/prompt-inject.md，跳过个人提示词"
fi
if [ -d "$PAYLOAD/agent-presets" ]; then
  run mkdir -p "$DSH_HOME/.agent-presets"
  run cp -R "$PAYLOAD/agent-presets/." "$DSH_HOME/.agent-presets/"
else
  warn "未提供 payload/agent-presets，跳过个人助手预设"
fi
if [ -d "$PAYLOAD/redteam" ]; then
  run mkdir -p "$DSH_HOME/redteam"
  run cp -R "$PAYLOAD/redteam/." "$DSH_HOME/redteam/"
  [ ! -f "$PAYLOAD/redteam/setup.sh" ] || run chmod +x "$DSH_HOME/redteam/setup.sh"
  run chmod -R u+rwX,go+rX "$DSH_HOME/redteam"
else
  warn "未提供 payload/redteam，跳过红队技能"
fi
if [ -f "$PAYLOAD/qwen-studio/state/runtime-config.json" ]; then
  run mkdir -p "$DSH_HOME/qwen-studio/state"
  run cp -f "$PAYLOAD/qwen-studio/state/runtime-config.json" "$DSH_HOME/qwen-studio/state/runtime-config.json"
else
  warn "未提供 payload/qwen-studio/state/runtime-config.json，跳过 Qwen Studio 状态"
fi
say "写入补丁层：$PROFILE_DIR/cordis.patch.yml"
if [ -f "$PROFILE_DIR/cordis.patch.yml" ] && [ "$DRY_RUN" = 0 ]; then
  cp -f "$PROFILE_DIR/cordis.patch.yml" "$PROFILE_DIR/cordis.patch.yml.bak.$(date +%Y%m%d%H%M%S)"
fi
run cp -f "$PAYLOAD/cordis.patch.yml" "$PROFILE_DIR/cordis.patch.yml"

# ── 6. 路径修正 + .env ──────────────────────────────────────────────────────
say "修正残留 Windows 绝对路径"
run bash "$HERE/scripts/fix-paths.sh" "$DSH_HOME"

ENV_FILE="$DSH_HOME/.env"
if [ ! -f "$ENV_FILE" ] && [ "$DRY_RUN" = 0 ]; then
  cat > "$ENV_FILE" <<'EOF'
# DSH 环境变量（由启动器 source；chmod 600）
# 模型 key：填这里，或者进界面「设置 → 模型」里填
DEEPKEY_API_KEY=
# FOFA / VPS（红队技能用，可选）
FOFA_KEY=
EOF
  chmod 600 "$ENV_FILE"
  say "已生成 $ENV_FILE（先填 DEEPKEY_API_KEY，或在界面里填）"
fi

# 公网参数持久化：dshctl / watchdog 会读取
if [ -n "$DSH_PUBLIC_URL" ] || [ -n "$DSH_TRUSTED_HOST" ]; then
  WEBENV="$DSH_HOME/.dsh-web-env"
  {
    echo "export DSH_PORT=$DSH_PORT"
    echo "export DSH_PUBLIC_URL='$DSH_PUBLIC_URL'"
    echo "export DSH_TRUSTED_HOST='$DSH_TRUSTED_HOST'"
  } > "$WEBENV" 2>/dev/null && say "已写入 $WEBENV（公网参数）"
fi

# ── 6.5 访问模式（access.conf + 网关/白名单）────────────────────────────────
if [ "$DRY_RUN" = 0 ] && [ "$SKIP_ACCESS" = 0 ]; then
  say "配置访问模式：${ACCESS_PROFILE:-local}"
  chmod +x "$HERE/scripts/access.sh" 2>/dev/null || true
  access_args=(apply --profile "${ACCESS_PROFILE:-local}" --basic-user "$BASIC_USER_ARG")
  if [ -n "$EDGE_WHITELIST_ARG" ]; then
    access_args+=(--whitelist "$EDGE_WHITELIST_ARG" --public-host "$EDGE_WHITELIST_ARG")
  fi
  if ! DSH_HOME="$DSH_HOME" bash "$HERE/scripts/access.sh" "${access_args[@]}"; then
    warn "访问模式配置失败；稍后可 dshctl access apply 重试"
  fi
fi

# ── 7. 重打 purge 补丁 ──────────────────────────────────────────────────────
if [ "$SKIP_PLUGINS" = 0 ]; then
  PURGE_DIR="$PROFILE_DIR/node_modules/dsh-purge-community"
  if [ -f "$PURGE_DIR/bin/community.js" ]; then
    say "应用 purge 补丁（模板层：base/web-app/dsh 包，逐条报告 applied/skipped）"
    run env DSH_HOME="$DSH_HOME" DSH_PROFILE="$DSH_PROFILE" \
        PURGE_DSH_CLI="$DSH_CLI" PURGE_PROFILE_DIR="$PROFILE_DIR" \
        node "$PURGE_DIR/bin/community.js" apply
  else
    warn "未找到 $PURGE_DIR，跳过打补丁；确认第 4 步插件是否装成功"
  fi
fi

# ── 8. 守护：nohup + 看门狗（不用 systemd）──────────────────────────────────
# purge 的「应用后重启」是自己 spawn 新进程；systemd 会在主进程退出时清 cgroup，
# 连带杀掉 purge 拉起的 helper 与新进程，表现为永久 502。故用进程自持 + cron 兜底。
if [ "$DRY_RUN" = 0 ] && [ "$SKIP_DAEMON" = 0 ]; then
  say "安装守护脚本（nohup 常驻 + cron 每分钟巡检）"
  install -m 755 "$HERE/scripts/watchdog.sh" "$HOME/dsh-watchdog.sh"
  install -m 755 "$HERE/scripts/dshctl.sh"   "$HOME/dshctl.sh"
  mkdir -p "$DSH_HOME/logs"
  (
    crontab -l 2>/dev/null | grep -v 'dsh-watchdog.sh' || true
    echo "* * * * * DSH_HOME=$DSH_HOME DSH_PREFIX=$DSH_PREFIX DSH_PORT=$DSH_PORT DSH_PUBLIC_URL='$DSH_PUBLIC_URL' DSH_TRUSTED_HOST='$DSH_TRUSTED_HOST' $HOME/dsh-watchdog.sh >/dev/null 2>&1"
  ) | crontab -
  say "已写入 crontab：$(crontab -l | grep -c dsh-watchdog) 条"
fi

# ── 9. 验收 ────────────────────────────────────────────────────────────────
if [ "$DRY_RUN" = 0 ]; then
  say "配置合成自检（只看是否报错，不启动服务）"
  "$DSH_BIN" --profile "$DSH_PROFILE" --dump-config >/tmp/dsh-dump-config.txt 2>/tmp/dsh-dump-config.err || {
    warn "dump-config 失败，看 /tmp/dsh-dump-config.err"; tail -n 20 /tmp/dsh-dump-config.err; }
  say "安装完成"
  cat <<EOF

下一步：
  1) 填 key：       nano $DSH_HOME/.env      （或启动后在界面「设置 → 模型」里填）
  2) 启动：         ~/dshctl.sh start         （默认 http://127.0.0.1:$DSH_PORT）
  3) 验收：         ~/dshctl.sh verify
  4) 红队工具链：   bash $DSH_HOME/redteam/setup.sh
  5) 运维：         ~/dshctl.sh {status|restart|logs|token|verify|watchdog}
  6) 工作区搬场：   ~/dshctl.sh ws list        （导出/导入见 docs/WORKSPACE.md）

公网访问（可选，需已有 nginx）：
  sudo -E DSH_PUBLIC_HOST=你的IP或域名 DSH_PORT=$DSH_PORT bash $HERE/scripts/nginx-dsh.sh
  然后：DSH_PUBLIC_URL=http://你的IP/ DSH_TRUSTED_HOST=你的IP ~/dshctl.sh restart
  首次访问：~/dshctl.sh token 给出的带 token 地址；之后浏览器 cookie 直连即可。

DSH_HOME=$DSH_HOME
PREFIX=$DSH_PREFIX
PROFILE=$DSH_PROFILE
PORT=$DSH_PORT
EOF
else
  say "dry-run 结束，未改动任何文件"
fi
