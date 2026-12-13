#!/usr/bin/env bash
# DSH 便携版 → Ubuntu(Web/CLI) 一次性迁移脚本
# 用法：
#   bash install.sh              # 正常安装（缺 Node 时自动装到 ~/.local/node）
#   bash install.sh --install-node   # 可显式要求安装官方 Node 24 到 $DSH_PREFIX/node
#   bash install.sh --skip-plugins   # 只装 DSH + 铺配置，不装 purge/qwen（排障用）
#   bash install.sh --skip-daemon    # 不起守护（只装不启动）
#   bash install.sh --dry-run        # 只打印计划，不动文件
#
# 环境变量（都可覆盖）：
#   DSH_HOME     默认 ~/dsh-home
#   DSH_PREFIX   默认 ~/.local          （npm 全局前缀，dsh 落在 $DSH_PREFIX/bin/dsh）
#   DSH_VERSION  默认 0.2.2-rc.3        （与便携版一致）
#   PURGE_VERSION 默认 1.7.33            （GitHub Release；支持 DSH Web rc.3）
#   DSH_PURGE_CONTEXT_MANAGEMENT 默认 true（开启重复调用提醒/工具结果修剪补丁）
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
# Windows 打的 tar 不保留 unix 权限位，正式安装时补齐（幂等）
DSH_HOME="${DSH_HOME:-$HOME/dsh-home}"
DSH_PREFIX="${DSH_PREFIX:-$HOME/.local}"
DSH_VERSION="${DSH_VERSION:-0.2.2-rc.3}"
PURGE_VERSION="${PURGE_VERSION:-1.7.33}"
DSH_PURGE_CONTEXT_MANAGEMENT="${DSH_PURGE_CONTEXT_MANAGEMENT:-true}"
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

if [ "$DRY_RUN" = 0 ]; then
  chmod +x "$HERE/install.sh" "$HERE"/bin/*.sh "$HERE"/scripts/*.sh 2>/dev/null || true
fi

case "$DSH_PURGE_CONTEXT_MANAGEMENT" in
  true|false) ;;
  *) die "DSH_PURGE_CONTEXT_MANAGEMENT 只能是 true 或 false" ;;
esac

# A rerun must find a Node installation made by a previous invocation.
export PATH="$DSH_PREFIX/node/bin:$DSH_PREFIX/bin:$PATH"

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
say "检查 Node（DSH $DSH_VERSION 要求 >= 24.9.0）"
node_version_ok() {
  command -v node >/dev/null 2>&1 || return 1
  local v major minor
  v="$(node -p 'process.versions.node')"
  major="${v%%.*}"; minor="$(echo "$v" | cut -d. -f2)"
  [ "$major" -gt 24 ] || { [ "$major" -eq 24 ] && [ "$minor" -ge 9 ]; }
}
if node_version_ok; then
  say "Node $(node -v) 可用"
elif [ "$INSTALL_NODE" = 1 ] || [ "$DRY_RUN" = 0 ]; then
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

if [ "$SKIP_PLUGINS" = 1 ]; then
  warn "按参数跳过 Purge 插件安装与补丁应用"
else
  say "安装 Purge Community $PURGE_VERSION（固定 GitHub Release；不使用不存在的 npm 版本）"
  PURGE_TGZ="https://github.com/kingcharleslzy-ai/dsh-purge/releases/download/v$PURGE_VERSION/dsh-purge-community-$PURGE_VERSION.tgz"
  LOCAL_PURGE_TGZ="$PLUGINS/dsh-purge-community-$PURGE_VERSION.tgz"
  if [ -f "$LOCAL_PURGE_TGZ" ]; then
    run "$DSH_BIN" plugin --profile "$DSH_PROFILE" add "$LOCAL_PURGE_TGZ"
  else
    run "$DSH_BIN" plugin --profile "$DSH_PROFILE" add "$PURGE_TGZ"
  fi

  # These supplementary packages are bundled in the full release archive but
  # are intentionally optional when installing from a source checkout.
  for archive in "$PLUGINS"/dsh-qwen-studio-*.tgz "$PLUGINS"/yaml-*.tgz; do
    [ -f "$archive" ] || continue
    run "$DSH_BIN" plugin --profile "$DSH_PROFILE" add --config.auto-install-peers=false --config.node-linker=hoisted "$archive"
  done
fi

# ── 5. 铺配置 ──────────────────────────────────────────────────────────────
say "铺设配置（未随源码提供的个人 payload 使用安全默认值，并保留已有用户配置）"
run mkdir -p "$DSH_HOME" "$PROFILE_DIR" "$DSH_HOME/.agent-presets" "$DSH_HOME/redteam/skills" "$DSH_HOME/qwen-studio/state"
if [ -f "$PAYLOAD/prompt-inject.md" ]; then
  run cp -f "$PAYLOAD/prompt-inject.md" "$DSH_HOME/prompt-inject.md"
elif [ ! -f "$DSH_HOME/prompt-inject.md" ]; then
  if [ "$DRY_RUN" = 1 ]; then echo "    $DSH_HOME/prompt-inject.md（默认空提示词）"; else printf '%s\n' '# DSH prompt injection (optional; add your own instructions here).' > "$DSH_HOME/prompt-inject.md"; fi
fi
if [ -d "$PAYLOAD/agent-presets" ]; then run cp -R "$PAYLOAD/agent-presets/." "$DSH_HOME/.agent-presets/"; fi
if [ -d "$PAYLOAD/redteam" ]; then
  run cp -R "$PAYLOAD/redteam/." "$DSH_HOME/redteam/"
  [ ! -f "$DSH_HOME/redteam/setup.sh" ] || run chmod +x "$DSH_HOME/redteam/setup.sh"
  run chmod -R u+rwX,go+rX "$DSH_HOME/redteam"
fi
if [ -f "$PAYLOAD/qwen-studio/state/runtime-config.json" ]; then
  run cp -f "$PAYLOAD/qwen-studio/state/runtime-config.json" "$DSH_HOME/qwen-studio/state/runtime-config.json"
elif [ ! -f "$DSH_HOME/qwen-studio/state/runtime-config.json" ]; then
  if [ "$DRY_RUN" = 1 ]; then echo "    $DSH_HOME/qwen-studio/state/runtime-config.json（空配置）"; else printf '{}\n' > "$DSH_HOME/qwen-studio/state/runtime-config.json"; fi
fi
say "写入补丁层：$PROFILE_DIR/cordis.patch.yml"
if [ -f "$PROFILE_DIR/cordis.patch.yml" ] && [ "$DRY_RUN" = 0 ]; then
  cp -f "$PROFILE_DIR/cordis.patch.yml" "$PROFILE_DIR/cordis.patch.yml.bak.$(date +%Y%m%d%H%M%S)"
fi
if [ -f "$PAYLOAD/cordis.patch.yml" ]; then
  run cp -f "$PAYLOAD/cordis.patch.yml" "$PROFILE_DIR/cordis.patch.yml"
elif [ ! -f "$PROFILE_DIR/cordis.patch.yml" ]; then
  die "缺少必要文件 $PAYLOAD/cordis.patch.yml"
fi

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
  if [ -z "$ACCESS_PROFILE" ] || [ "$ACCESS_PROFILE" = local ]; then
    say "默认访问仅绑定 127.0.0.1:$DSH_PORT（无需 root）；远程浏览器使用 SSH 隧道"
  else
  say "配置访问模式：$ACCESS_PROFILE"
  chmod +x "$HERE/scripts/access.sh" 2>/dev/null || true
  access_args=(apply --profile "${ACCESS_PROFILE:-local}" --basic-user "$BASIC_USER_ARG")
  if [ -n "$EDGE_WHITELIST_ARG" ]; then
    access_args+=(--whitelist "$EDGE_WHITELIST_ARG" --public-host "$EDGE_WHITELIST_ARG")
  fi
  DSH_HOME="$DSH_HOME" bash "$HERE/scripts/access.sh" "${access_args[@]}" || die "访问模式 $ACCESS_PROFILE 配置失败；修复后重跑或使用 --skip-access"
  fi
fi

# ── 7. 重打 purge 补丁 ──────────────────────────────────────────────────────
if [ "$SKIP_PLUGINS" = 0 ]; then
  PURGE_DIR="$PROFILE_DIR/node_modules/dsh-purge-community"
  if [ "$DRY_RUN" = 1 ]; then
    echo "    检查 Purge 插件入口：$PURGE_DIR/bin/community.js"
  else
    [ -f "$PURGE_DIR/bin/community.js" ] || die "Purge 插件安装后入口缺失：$PURGE_DIR/bin/community.js"
  fi
  say "设置 Purge 上下文管理补丁 #18/#19：$DSH_PURGE_CONTEXT_MANAGEMENT"
  if [ "$DSH_PURGE_CONTEXT_MANAGEMENT" = true ]; then
    warn "启用后工具输出更完整，但上下文和 token 使用量会增长"
  fi
  if [ "$DRY_RUN" = 1 ]; then
    echo "    $DSH_HOME/dsh-purge/tuning.json contextManagement=$DSH_PURGE_CONTEXT_MANAGEMENT"
  else
    python3 - "$DSH_HOME/dsh-purge/tuning.json" "$DSH_PURGE_CONTEXT_MANAGEMENT" <<'PY'
import json, os, pathlib, sys, tempfile
path = pathlib.Path(sys.argv[1])
path.parent.mkdir(parents=True, exist_ok=True)
data = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}
if not isinstance(data, dict):
    raise SystemExit(f"Purge tuning must be a JSON object: {path}")
data["contextManagement"] = sys.argv[2] == "true"
fd, tmp = tempfile.mkstemp(prefix=".tuning-", dir=path.parent)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        json.dump(data, stream, ensure_ascii=False, indent=2)
        stream.write("\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
finally:
    if os.path.exists(tmp): os.unlink(tmp)
PY
  fi
  say "应用 Purge 补丁（宿主先做备份；Web 不适用项自动跳过）"
  if [ "$DRY_RUN" = 0 ]; then
    installed_purge_version="$(node -p 'require(process.argv[1]).version' "$PURGE_DIR/package.json")" || die "无法读取已安装 Purge 版本"
    [ "$installed_purge_version" = "$PURGE_VERSION" ] || die "Purge 版本不符：要求 $PURGE_VERSION，实际 $installed_purge_version"
    purge_status="$(env DSH_HOME="$DSH_HOME" DSH_PROFILE="$DSH_PROFILE" \
      PURGE_DSH_CLI="$DSH_CLI" PURGE_PROFILE_DIR="$PROFILE_DIR" \
      node "$PURGE_DIR/bin/community.js" status)" || die "无法读取 Purge 宿主兼容状态"
    printf '%s\n' "$purge_status"
    if ! printf '%s\n' "$purge_status" | python3 -c 'import json,sys; d=json.load(sys.stdin); c=d.get("compatibility", {}); sys.exit(0 if c.get("qualified") is True and c.get("patch_writes_allowed") is True else 1)'; then
      die "Purge 未确认当前 DSH 宿主兼容；未应用补丁。请核对 DSH_VERSION 与 PURGE_VERSION"
    fi
  fi
  run env DSH_HOME="$DSH_HOME" DSH_PROFILE="$DSH_PROFILE" \
      PURGE_DSH_CLI="$DSH_CLI" PURGE_PROFILE_DIR="$PROFILE_DIR" \
      node "$PURGE_DIR/bin/community.js" apply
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
  2) 状态：         ~/dshctl.sh status
  3) 验收：         ~/dshctl.sh verify
  4) 红队工具链：   可选，需提供个人 redteam/setup.sh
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
  if [ "$SKIP_DAEMON" = 0 ]; then
    say "启动服务并执行验收"
    "$HOME/dshctl.sh" start
    DSH_VERIFY_SKIP_PURGE="$SKIP_PLUGINS" "$HOME/dshctl.sh" verify
    "$HOME/dshctl.sh" token
    server_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    if [ -n "$server_ip" ]; then
      echo "从其他电脑访问：保持 ssh -L $DSH_PORT:127.0.0.1:$DSH_PORT ${USER:-$(id -un)}@$server_ip 连接，再打开上面的 token URL"
    else
      echo "从其他电脑访问：保持 ssh -L $DSH_PORT:127.0.0.1:$DSH_PORT ${USER:-$(id -un)}@<Ubuntu-IP> 连接，再打开上面的 token URL"
    fi
  else
    echo "服务未自动启动（--skip-daemon）；运行 ~/dshctl.sh start 启动。"
  fi
else
  say "dry-run 结束，未改动任何文件"
fi
