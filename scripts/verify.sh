#!/usr/bin/env bash
# 验收清单：版本、profile、插件、purge 补丁状态、注入、端口
set -uo pipefail

DSH_HOME="${DSH_HOME:-$HOME/dsh-home}"
DSH_PREFIX="${DSH_PREFIX:-$HOME/.local}"
export PATH="$DSH_PREFIX/node/bin:$DSH_PREFIX/bin:$PATH"
DSH_PROFILE="${DSH_PROFILE:-web}"
DSH_BIN="$DSH_PREFIX/bin/dsh"
DSH_CLI="$DSH_PREFIX/lib/node_modules/@deepseek-ai/dsh/lib/bin.js"
PROFILE_DIR="$DSH_HOME/profiles/$DSH_PROFILE"
PURGE_DIR="$PROFILE_DIR/node_modules/dsh-purge-community"
HERE="$(cd "$(dirname "$0")" && pwd -P)"
ok=0; bad=0
pass() { printf '  [ok] %s\n' "$*"; ok=$((ok+1)); }
fail() { printf '  [!!] %s\n' "$*"; bad=$((bad+1)); }

echo "== 迁移器 =="
if v="$(git -C "$HERE" describe --tags --always 2>/dev/null)" && [ -n "$v" ]; then
  pass "版本 $v（工具目录 $HERE）"
else
  printf '  [--] 不是 git 检出，无法报告版本（安装包场景正常）\n'
fi

echo "== 运行时 =="
node -v >/dev/null 2>&1 && pass "node $(node -v)" || fail "node 不可用"
pnpm -v >/dev/null 2>&1 && pass "pnpm $(pnpm -v)" || fail "pnpm 不可用（dsh plugin 需要）"
[ -x "$DSH_BIN" ] && pass "dsh $("$DSH_BIN" --version 2>/dev/null || echo '?')" || fail "dsh 未安装：$DSH_BIN"
[ -f "$DSH_CLI" ] && pass "CLI 入口存在：$DSH_CLI" || fail "CLI 入口缺失"

echo "== 配置 =="
[ -f "$DSH_HOME/prompt-inject.md" ] && pass "prompt-inject.md（$(wc -c <"$DSH_HOME/prompt-inject.md") 字节）" || printf '  [--] 未提供个人 prompt-inject.md（可选）\n'
[ -f "$PROFILE_DIR/cordis.patch.yml" ] && pass "profile 补丁层存在" || fail "profile 补丁层缺失"
[ -d "$DSH_HOME/.agent-presets" ] && pass "助手预设：$(ls "$DSH_HOME/.agent-presets" | tr '\n' ' ')" || printf '  [--] 未提供个人助手预设（可选）\n'
[ -d "$DSH_HOME/redteam/skills" ] && pass "红队技能 $(ls "$DSH_HOME/redteam/skills" | wc -l) 个" || printf '  [--] 未提供红队技能（可选）\n'
[ -f "$DSH_HOME/.env" ] && pass ".env 存在（权限 $(stat -c %a "$DSH_HOME/.env")）" || fail ".env 缺失"
if grep -q '^DEEPKEY_API_KEY=.\+' "$DSH_HOME/.env" 2>/dev/null; then
  pass "DEEPKEY_API_KEY 已填"
else
  printf '  [--] DEEPKEY_API_KEY 还是空的（可在界面里填，不算故障）\n'
fi

echo "== 插件 =="
for p in dsh-purge-community dsh-qwen-studio yaml dsh-workspace-manager dsh-server-monitor; do
  [ -d "$PROFILE_DIR/node_modules/$p" ] && pass "$p 已安装" || fail "$p 未安装"
done

echo "== purge 补丁 =="
if [ -f "$PURGE_DIR/bin/community.js" ]; then
  DSH_HOME="$DSH_HOME" DSH_PROFILE="$DSH_PROFILE" PURGE_DSH_CLI="$DSH_CLI" PURGE_PROFILE_DIR="$PROFILE_DIR" \
    node "$PURGE_DIR/bin/community.js" status 2>&1 | tail -n 25 | sed 's/^/  /'
else
  fail "purge CLI 缺失，无法查询补丁状态"
fi

echo "== 配置合成 =="
if "$DSH_BIN" --profile "$DSH_PROFILE" --dump-config >/tmp/dsh-verify-dump.txt 2>/tmp/dsh-verify-dump.err; then
  pass "dump-config 通过（$(wc -l </tmp/dsh-verify-dump.txt) 行）"
  grep -q 'dsh-purge\|dsh-purge-community' /tmp/dsh-verify-dump.txt && pass "purge 已在合成树内" || printf '  [--] 合成树里没看到 purge 条目（按 web bundle 组合确认）\n'
  grep -q 'dsh-qwen-studio' /tmp/dsh-verify-dump.txt && pass "qwen-studio 已在合成树内" || printf '  [--] 合成树里没看到 qwen-studio\n'
else
  fail "dump-config 失败，详情：/tmp/dsh-verify-dump.err"
  tail -n 15 /tmp/dsh-verify-dump.err | sed 's/^/      /'
fi

echo "== 访问 =="
ACC="$HERE/access.sh"
if [ -f "$DSH_HOME/access.conf" ] && [ -f "$ACC" ]; then
  if DSH_HOME="$DSH_HOME" bash "$ACC" doctor >/tmp/dsh-access-doctor.txt 2>&1; then
    pass "access doctor 通过（$(grep -c '\[ok\]' /tmp/dsh-access-doctor.txt) 项）"
  else
    fail "access doctor 未通过，详情：/tmp/dsh-access-doctor.txt"
  fi
  BIND="$( . "$DSH_HOME/access.conf" 2>/dev/null; printf '%s:%s' "${DSH_BIND:-127.0.0.1}" "${DSH_PORT:-3080}" )"
  ss -ltn 2>/dev/null | grep -q "$BIND" && pass "面板监听 $BIND" || fail "面板未监听 $BIND"
else
  printf '  [--] 没有 access.conf（默认只监听 127.0.0.1，可用 dshctl access 配置）\n'
fi

echo "== 工作区 =="
if [ -f "$HERE/workspace.sh" ] && [ -f "$HERE/workspace.py" ] && [ -f "$HERE/session-log.mjs" ]; then
  pass "工作区导出/导入工具就位（workspace.sh / workspace.py / session-log.mjs）"
else
  fail "缺少 scripts/workspace.sh、workspace.py 或 session-log.mjs"
fi
REG="$DSH_HOME/storages/workspace.json"
if [ -f "$REG" ]; then
  ws_info="$(python3 -c '
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
wss = doc.get("tables", {}).get("workspaces", {})
print("%d 个工作区 / %d 条登记会话" % (len(wss), sum(len(r.get("sessionIds", [])) for r in wss.values())))
' "$REG" 2>/dev/null)"
  if [ -n "$ws_info" ]; then pass "工作区注册表：$ws_info"; else fail "工作区注册表解析失败"; fi
  sess_dirs="$(find "$DSH_HOME/sessions" -maxdepth 2 -type d -name 'session-*' 2>/dev/null | wc -l)"
  if [ "$sess_dirs" -gt 0 ]; then pass "会话目录 $sess_dirs 个"; else printf '  [--] sessions/ 里还没有会话\n'; fi
else
  printf '  [--] 还没有工作区注册表（启动并建过工作区才有）\n'
fi

echo "== 端口 =="
if command -v ss >/dev/null 2>&1; then
  ss -ltnp 2>/dev/null | grep -E ':(3080|3099)\b' | sed 's/^/  /' || printf '  [--] 3080/3099 未监听（服务没起）\n'
fi

echo
echo "结果：$ok 通过，$bad 失败"
[ "$bad" -eq 0 ] || exit 1
