#!/usr/bin/env bash
# DSH 访问模式统一入口：apply | show | doctor | rollback | template | jump-apply
#
# 配置唯一来源：$DSH_HOME/access.conf（shell 语法，权限 600）
# 预设 profile：local（默认）| public | public-tls | gateway | gateway-jump | wg
#
# 本脚本固化了实测踩到的 5 个坑：
#   1) ufw 默认 deny incoming/routed → 用独立链插到 INPUT/FORWARD 最前，绕开 ufw 策略
#   2) iptables REDIRECT 指向网卡地址 → 必须 DNAT --to-destination 127.0.0.1:<port>
#   3) route_localnet 只设 all 不够 → 同时写具体网卡（自动探测）
#   4) Host 头透传跳板地址 → 自动写 DSH_PUBLIC_URL / DSH_TRUSTED_HOST
#   5) Authorization 透传给后端 → nginx 显式清空
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd -P)"
DSH_HOME="${DSH_HOME:-$HOME/dsh-home}"
DSH_HOME="${DSH_HOME%/}"
CONF="$DSH_HOME/access.conf"
ENVF="$DSH_HOME/.dsh-web-env"
BACKUP_ROOT="$DSH_HOME/access-backups"
NGINX_SITE=dsh-access
CHAIN_NAT=DSH_EDGE_NAT
CHAIN_IN=DSH_EDGE_IN
CHAIN_FWD=DSH_JUMP_FWD
CHAIN_SNAT=DSH_JUMP_SNAT
SYSCTL_FILE=/etc/sysctl.d/99-dsh-access.conf

say()  { printf '\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }
note() { printf '    %s\n' "$*"; }

need_root() { [ "$(id -u)" = 0 ] || die "需要 root"; }

# ── 默认值 ────────────────────────────────────────────────────────────────────
DSH_ACCESS_PROFILE=""
DSH_BIND=127.0.0.1
DSH_PORT=3080
EDGE=off
EDGE_LISTEN=127.0.0.1:8443
EDGE_SERVER_NAME=""
EDGE_TLS=off
EDGE_CERT_CN=dsh.local
EDGE_AUTH=off
EDGE_BASIC_USER=admin
EDGE_WHITELIST=off
EDGE_PUBLIC_HOST=""
EDGE_PUBLIC_PORT=""
EDGE_CLIENT_MAX_BODY=5g
EDGE_KEEP_LOGS=off
EDGE_RESTART_PAGE=1

profile_defaults() {
  case "${1:-local}" in
    local)        EDGE=off ;;
    public)       EDGE=nginx; EDGE_LISTEN=0.0.0.0:80; EDGE_TLS=off; EDGE_AUTH=off; EDGE_WHITELIST=off ;;
    public-tls)   EDGE=nginx; EDGE_LISTEN=0.0.0.0:443; EDGE_TLS=selfsigned; EDGE_AUTH=basic; EDGE_WHITELIST=off ;;
    gateway)      EDGE=nginx; EDGE_LISTEN=127.0.0.1:8443; EDGE_TLS=selfsigned; EDGE_AUTH=basic; EDGE_WHITELIST=off ;;
    gateway-jump) EDGE=nginx; EDGE_LISTEN=127.0.0.1:8443; EDGE_TLS=selfsigned; EDGE_AUTH=basic ;;
    wg)           EDGE=off; DSH_BIND="__WG__" ;;
    *) die "未知 profile：$1（local|public|public-tls|gateway|gateway-jump|wg）" ;;
  esac
}

load_conf() {
  [ -f "$CONF" ] || return 0
  # shellcheck disable=SC1090
  . "$CONF"
  # Upgrade the previous built-in default while preserving explicit custom limits.
  [ "${EDGE_CLIENT_MAX_BODY:-}" = 256m ] && EDGE_CLIENT_MAX_BODY=5g
  DSH_ACCESS_PROFILE="${DSH_ACCESS_PROFILE:-}"
}

# 生效配置 = profile 预设 → 配置文件覆盖
resolve() {
  local prof="${1:-}" given=0
  [ -n "$prof" ] && given=1
  [ -n "$prof" ] || prof="${DSH_ACCESS_PROFILE:-local}"
  profile_defaults "$prof"
  load_conf
  if [ "$given" = 1 ] && [ -n "${DSH_ACCESS_PROFILE:-}" ] && [ "${DSH_ACCESS_PROFILE}" != "$prof" ]; then
    note "命令行 --profile=$prof 覆盖配置里的 $DSH_ACCESS_PROFILE"
    profile_defaults "$prof"
  fi
  DSH_ACCESS_PROFILE="${DSH_ACCESS_PROFILE:-$prof}"
  [ "$given" = 1 ] && DSH_ACCESS_PROFILE="$prof"
  if [ "$DSH_BIND" = "__WG__" ]; then
    DSH_BIND="$(ip -4 -o addr show wg0 2>/dev/null | awk '{print $4}' | cut -d/ -f1)"
    [ -n "$DSH_BIND" ] || die "wg profile 需要先 wg-quick up wg0"
  fi
  EDGE_HOST="${EDGE_LISTEN%:*}"; EDGE_PORT="${EDGE_LISTEN##*:}"
  if [ -z "$EDGE_PUBLIC_HOST" ]; then
    if [ "$EDGE_WHITELIST" != off ]; then EDGE_PUBLIC_HOST="$(echo "$EDGE_WHITELIST" | cut -d, -f1)"
    else EDGE_PUBLIC_HOST="${EDGE_SERVER_NAME:-$(hostname -I | awk '{print $1}')}"; fi
  fi
  if [ -z "$EDGE_PUBLIC_PORT" ]; then
    if [ "$EDGE_WHITELIST" != off ]; then
      EDGE_PUBLIC_PORT=""            # 经跳板进来，客户端只看到跳板的 443
    elif [ "$EDGE_PORT" = 443 ] || [ "$EDGE_PORT" = 80 ]; then
      EDGE_PUBLIC_PORT=""
    else
      EDGE_PUBLIC_PORT=":$EDGE_PORT"
    fi
  fi
  derive_public
}

derive_public() {
  if [ "$EDGE" = off ]; then
    PUBLIC_URL="$(grep -oE "DSH_PUBLIC_URL='[^']*'" "$ENVF" 2>/dev/null | head -1 | cut -d"'" -f2)"
    [ -n "$PUBLIC_URL" ] || PUBLIC_URL="（edge 关闭，沿用 .dsh-web-env）"
    return 0
  fi
  SCHEME=http; [ "$EDGE_TLS" != off ] && SCHEME=https
  PUBLIC_URL="$SCHEME://$EDGE_PUBLIC_HOST$EDGE_PUBLIC_PORT/"
}

default_iface() { ip -o -4 route show default 2>/dev/null | awk '{print $5; exit}'; }

# ── 备份 ──────────────────────────────────────────────────────────────────────
snapshot() {
  local ts; ts="$(date +%Y%m%d-%H%M%S)"; SNAP="$BACKUP_ROOT/$ts"
  mkdir -p "$SNAP/nginx" && chmod 700 "$BACKUP_ROOT" "$SNAP"
  cp -a "$ENVF" "$SNAP/dsh-web-env" 2>/dev/null || true
  cp -a "$CONF" "$SNAP/access.conf" 2>/dev/null || true
  cp -a /etc/nginx/sites-available/$NGINX_SITE "$SNAP/nginx/" 2>/dev/null || true
  for f in /etc/nginx/sites-enabled/*; do
    [ -f "$f" ] || continue
    cp -a "$f" "$SNAP/nginx/$(basename "$f").enabled" 2>/dev/null || true
  done
  iptables-save > "$SNAP/iptables.v4" 2>/dev/null || true
  ip6tables-save > "$SNAP/iptables.v6" 2>/dev/null || true
  echo "$SNAP"
}

# ── nginx ─────────────────────────────────────────────────────────────────────
render_nginx() {
  local site=/etc/nginx/sites-available/$NGINX_SITE
  local tls_block="" proto=http
  if [ "$EDGE_TLS" != off ]; then
    tls_block="    ssl_certificate     /etc/nginx/certs/dsh.crt;
    ssl_certificate_key /etc/nginx/certs/dsh.key;
    ssl_protocols TLSv1.2 TLSv1.3;"
    proto=https
  fi
  local auth_block=""
  [ "$EDGE_AUTH" = basic ] && auth_block="    auth_basic \"dsh\"; auth_basic_user_file /etc/nginx/.dsh_htpasswd;"
  local logoff=""; [ "$EDGE_KEEP_LOGS" = off ] && logoff="    access_log off;"
  local srv_name="${EDGE_SERVER_NAME:-$EDGE_PUBLIC_HOST}"
  local restart_block=""
  if [ "$EDGE_RESTART_PAGE" = 1 ] && [ -f /var/www/dsh/index.html ]; then
    restart_block="    error_page 502 503 504 = @restarting;
    location @restarting { root /var/www/dsh; try_files /index.html =503; }"
  fi
  local listen_directive="$EDGE_LISTEN"
  [ "$EDGE_TLS" != off ] && listen_directive="$EDGE_LISTEN ssl"
  cat > "$site" <<EOF
# 由 scripts/access.sh 生成（profile=$DSH_ACCESS_PROFILE），请勿手改
server {
    listen ${listen_directive};
    server_name ${srv_name};
${tls_block}
${auth_block}
${logoff}
    add_header Referrer-Policy "no-referrer" always;
    client_max_body_size ${EDGE_CLIENT_MAX_BODY};

    location / {
        proxy_pass http://127.0.0.1:${DSH_PORT};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Proto ${proto};
        proxy_set_header Authorization "";
        proxy_read_timeout 3600s;
    }
${restart_block}
}
EOF
  ln -sf "$site" /etc/nginx/sites-enabled/$NGINX_SITE
  nginx -t >/dev/null 2>&1 || { nginx -t; die "nginx 配置校验失败"; }
}

# 关掉旧的公网 DSH 站点（避免 apply 后仍然对公网开放）
disable_public_sites() {
  local f
  for f in /etc/nginx/sites-enabled/*; do
    [ -f "$f" ] || continue
    [ "$(basename "$f")" = "$NGINX_SITE" ] && continue
    if grep -qE "proxy_pass +http://127\.0\.0\.1:${DSH_PORT}" "$f" && grep -qE "listen +(80|\[::\]:80|443)" "$f"; then
      note "禁用旧公网站点：$(basename "$f")（已备份）"
      rm -f "$f"
    fi
  done
}

# ── 证书 / 口令 ───────────────────────────────────────────────────────────────
ensure_cert() {
  [ "$EDGE_TLS" = off ] && return 0
  mkdir -p /etc/nginx/certs
  if [ -f /etc/nginx/certs/dsh.crt ] && [ -f /etc/nginx/certs/dsh.key ]; then
    local cn; cn="$(openssl x509 -in /etc/nginx/certs/dsh.crt -noout -subject 2>/dev/null | sed 's/.*CN *= *//')"
    [ "$cn" = "$EDGE_CERT_CN" ] && return 0
  fi
  local ip; ip="$(hostname -I | awk '{print $1}')"
  openssl req -x509 -newkey rsa:2048 -nodes -days 825 \
    -keyout /etc/nginx/certs/dsh.key -out /etc/nginx/certs/dsh.crt \
    -subj "/CN=$EDGE_CERT_CN" \
    -addext "subjectAltName=DNS:$EDGE_CERT_CN,DNS:localhost,IP:127.0.0.1,IP:$ip" >/dev/null 2>&1 \
    || die "证书生成失败"
  chmod 600 /etc/nginx/certs/dsh.key
  note "已生成自签证书 CN=$EDGE_CERT_CN"
}

ensure_htpasswd() {
  [ "$EDGE_AUTH" = basic ] || return 0
  command -v htpasswd >/dev/null 2>&1 || die "缺少 htpasswd（apt install apache2-utils）"
  local f=/etc/nginx/.dsh_htpasswd
  if [ -f "$f" ] && grep -q "^${EDGE_BASIC_USER}:" "$f"; then return 0; fi
  local pass="${EDGE_BASIC_PASS:-}"
  if [ -z "$pass" ]; then
    if [ -t 0 ]; then read -r -s -p "  为 $EDGE_BASIC_USER 设置口令: " pass; echo
    else pass="$(openssl rand -base64 15 | tr -d '/+=' | cut -c1-18)"; fi
  fi
  htpasswd -bc "$f" "$EDGE_BASIC_USER" "$pass" >/dev/null 2>&1 || die "htpasswd 写入失败"
  chmod 640 "$f"; chown root:www-data "$f" 2>/dev/null || true
  GENERATED_PASS="$pass"
}

# ── sysctl（route_localnet）────────────────────────────────────────────────────
ensure_route_localnet() {
  [ "$EDGE_WHITELIST" = off ] && return 0
  case "$EDGE_HOST" in 127.*|localhost) ;; *) return 0 ;; esac
  local iface; iface="$(default_iface)"
  {
    echo "# generated by scripts/access.sh: 允许 DNAT 到 127.0.0.1"
    echo "net.ipv4.conf.all.route_localnet=1"
    [ -n "$iface" ] && echo "net.ipv4.conf.${iface}.route_localnet=1"
  } > "$SYSCTL_FILE"
  sysctl -q -p "$SYSCTL_FILE" || die "sysctl 应用失败"
  note "route_localnet=1（all${iface:+, $iface}）"
}

# ── iptables ──────────────────────────────────────────────────────────────────
chain_ensure() { # <table> <chain>
  iptables -t "$1" -N "$2" 2>/dev/null || true
  iptables -t "$1" -F "$2"
}
chain_hook() { # <table> <builtin> <chain>
  iptables -t "$1" -C "$2" -j "$3" 2>/dev/null || iptables -t "$1" -I "$2" 1 -j "$3"
}

apply_rules_edge() {
  need_root
  # NAT：只有白名单源命中，且必须 DNAT 到 127.0.0.1（REDIRECT 会指向网卡地址）
  chain_ensure nat "$CHAIN_NAT"
  if [ "$EDGE_WHITELIST" != off ] && [ "$EDGE" != off ]; then
    local ip
    for ip in ${EDGE_WHITELIST//,/ }; do
      iptables -t nat -A "$CHAIN_NAT" -s "$ip" -p tcp --dport 443 \
        -j DNAT --to-destination "127.0.0.1:${EDGE_PORT}"
    done
    chain_hook nat PREROUTING "$CHAIN_NAT"
  else
    iptables -t nat -D PREROUTING -j "$CHAIN_NAT" 2>/dev/null || true
  fi

  # INPUT：插到最前，绕开 ufw 的默认 deny incoming
  chain_ensure filter "$CHAIN_IN"
  iptables -A "$CHAIN_IN" -i lo -j ACCEPT        # 回环永远放行：doctor 自检、本地探活都靠它
  if [ "$EDGE" != off ]; then
    if [ "$EDGE_WHITELIST" != off ]; then
      local ip
      for ip in ${EDGE_WHITELIST//,/ }; do
        iptables -A "$CHAIN_IN" -s "$ip" -p tcp --dport "$EDGE_PORT" -j ACCEPT
      done
      iptables -A "$CHAIN_IN" -p tcp --dport "$EDGE_PORT" -j DROP
    fi
    [ "$DSH_BIND" = 127.0.0.1 ] && iptables -A "$CHAIN_IN" -p tcp --dport "$DSH_PORT" -j DROP
    case "$EDGE_LISTEN" in 0.0.0.0:*|*:80|*:443) ;; *) iptables -A "$CHAIN_IN" -p tcp --dport 80 -j DROP ;; esac
    chain_hook filter INPUT "$CHAIN_IN"
  else
    iptables -D INPUT -j "$CHAIN_IN" 2>/dev/null || true
  fi
}

apply_rules_jump() { # 在跳板机上执行
  need_root
  local dsh_ip="$1" jump_ip="${2:-$(hostname -I | awk '{print $1}')}" port="${3:-443}"
  [ -n "$dsh_ip" ] || die "需要 DSH 公网 IP"
  sysctl -q -w net.ipv4.ip_forward=1
  grep -q '^net.ipv4.ip_forward=1' /etc/sysctl.conf || echo 'net.ipv4.ip_forward=1' >> /etc/sysctl.conf

  chain_ensure nat "$CHAIN_NAT"
  iptables -t nat -A "$CHAIN_NAT" -d "$jump_ip" -p tcp --dport "$port" \
    -j DNAT --to-destination "$dsh_ip:$port"
  chain_hook nat PREROUTING "$CHAIN_NAT"

  chain_ensure nat "$CHAIN_SNAT"
  iptables -t nat -A "$CHAIN_SNAT" -d "$dsh_ip" -p tcp --dport "$port" -j MASQUERADE
  chain_hook nat POSTROUTING "$CHAIN_SNAT"

  # FORWARD 插到最前，绕开 ufw 的 deny routed
  chain_ensure filter "$CHAIN_FWD"
  iptables -A "$CHAIN_FWD" -p tcp -d "$dsh_ip" --dport "$port" -j ACCEPT
  iptables -A "$CHAIN_FWD" -p tcp -s "$dsh_ip" --sport "$port" -j ACCEPT
  chain_hook filter FORWARD "$CHAIN_FWD"
  note "跳板转发已生效：${jump_ip}:${port} → ${dsh_ip}:${port}"
}

persist_rules() {
  if command -v netfilter-persistent >/dev/null 2>&1; then
    netfilter-persistent save >/dev/null 2>&1 && note "iptables 已持久化"
  elif [ -d /etc/iptables ]; then
    iptables-save > /etc/iptables/rules.v4 && note "iptables 已写入 /etc/iptables/rules.v4"
  else
    warn "未装 iptables-persistent，规则重启后丢失（apt install iptables-persistent）"
  fi
}

# 把生效配置落盘，后续 show/doctor/apply 都能复现（口令不进配置）
write_conf() {
  mkdir -p "$DSH_HOME"
  cat > "$CONF" <<EOF
# $CONF —— 由 access.sh apply 写入（$(date -u +%Y-%m-%dT%H:%M:%SZ)）
DSH_ACCESS_PROFILE=$DSH_ACCESS_PROFILE
DSH_BIND=$DSH_BIND
DSH_PORT=$DSH_PORT
EDGE=$EDGE
EDGE_LISTEN=$EDGE_LISTEN
EDGE_TLS=$EDGE_TLS
EDGE_CERT_CN=$EDGE_CERT_CN
EDGE_AUTH=$EDGE_AUTH
EDGE_BASIC_USER=$EDGE_BASIC_USER
EDGE_WHITELIST=$EDGE_WHITELIST
EDGE_PUBLIC_HOST=$EDGE_PUBLIC_HOST
EDGE_PUBLIC_PORT=$EDGE_PUBLIC_PORT
EDGE_CLIENT_MAX_BODY=$EDGE_CLIENT_MAX_BODY
EDGE_KEEP_LOGS=$EDGE_KEEP_LOGS
EOF
  chmod 600 "$CONF"
  note "配置已写入 $CONF"
}

write_env() {
  [ "$EDGE" = off ] && return 0
  mkdir -p "$(dirname "$ENVF")"
  cat > "$ENVF" <<EOF
export DSH_PORT=$DSH_PORT
export DSH_BIND=$DSH_BIND
export DSH_PUBLIC_URL='$PUBLIC_URL'
export DSH_TRUSTED_HOST='$EDGE_PUBLIC_HOST'
EOF
  chmod 600 "$ENVF"
  note "authority → $PUBLIC_URL（TRUSTED_HOST=$EDGE_PUBLIC_HOST）"
}

# ── apply ─────────────────────────────────────────────────────────────────────
cmd_apply() {
  local prof="" restart=0 dry=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --profile) prof="$2"; shift 2 ;;
      --profile=*) prof="${1#*=}"; shift ;;
      --whitelist|-w) EDGE_CLI_WHITELIST="$2"; shift 2 ;;
      --public-host) EDGE_CLI_PUBLIC_HOST="$2"; shift 2 ;;
      --listen) EDGE_CLI_LISTEN="$2"; shift 2 ;;
      --bind) EDGE_CLI_BIND="$2"; shift 2 ;;
      --basic-user) EDGE_CLI_USER="$2"; shift 2 ;;
      --basic-pass) EDGE_CLI_PASS="$2"; shift 2 ;;
      --cert-cn) EDGE_CLI_CN="$2"; shift 2 ;;
      --restart) restart=1; shift ;;
      --dry-run) dry=1; shift ;;
      *) die "未知参数：$1" ;;
    esac
  done
  resolve "$prof"
  [ -n "${EDGE_CLI_WHITELIST:-}" ] && EDGE_WHITELIST="$EDGE_CLI_WHITELIST"
  [ -n "${EDGE_CLI_PUBLIC_HOST:-}" ] && EDGE_PUBLIC_HOST="$EDGE_CLI_PUBLIC_HOST"
  [ -n "${EDGE_CLI_LISTEN:-}" ] && { EDGE_LISTEN="$EDGE_CLI_LISTEN"; EDGE_HOST="${EDGE_LISTEN%:*}"; EDGE_PORT="${EDGE_LISTEN##*:}"; }
  [ -n "${EDGE_CLI_BIND:-}" ] && DSH_BIND="$EDGE_CLI_BIND"
  [ -n "${EDGE_CLI_USER:-}" ] && EDGE_BASIC_USER="$EDGE_CLI_USER"
  [ -n "${EDGE_CLI_PASS:-}" ] && EDGE_BASIC_PASS="$EDGE_CLI_PASS"
  [ -n "${EDGE_CLI_CN:-}" ] && EDGE_CERT_CN="$EDGE_CLI_CN"
  [ "$EDGE_WHITELIST" != off ] && EDGE_PUBLIC_PORT="${EDGE_PUBLIC_PORT_OVERRIDE:-}"
  [ -z "$EDGE_PUBLIC_PORT" ] || true
  derive_public
  say "apply profile=${DSH_ACCESS_PROFILE} edge=${EDGE} listen=${EDGE_LISTEN} whitelist=${EDGE_WHITELIST}"
  if [ "$dry" = 1 ]; then
    note "DSH_BIND=$DSH_BIND  DSH_PORT=$DSH_PORT  PUBLIC_URL=$PUBLIC_URL"
    note "TLS=$EDGE_TLS  AUTH=$EDGE_AUTH  CN=$EDGE_CERT_CN"
    return 0
  fi
  need_root
  SNAP="$(snapshot)"; note "快照：$SNAP"

  if [ "$EDGE" != off ]; then
    command -v nginx >/dev/null 2>&1 || die "缺少 nginx（apt install nginx）"
    ensure_cert
    ensure_htpasswd
    render_nginx
    disable_public_sites
    ensure_route_localnet
  fi
  apply_rules_edge
  persist_rules
  write_conf
  write_env
  [ "$EDGE" != off ] && systemctl reload nginx

  if [ -n "${GENERATED_PASS:-}" ]; then
    warn "已为该用户生成随机口令（只显示这一次）：${EDGE_BASIC_USER} / ${GENERATED_PASS}"
  fi
  say "完成。doctor 自检："
  cmd_doctor
  if [ "$restart" = 1 ] && [ -f "$HOME/dshctl.sh" ]; then
    note "重启 DSH…"; bash "$HOME/dshctl.sh" restart || warn "dshctl restart 失败"
  fi
}

# ── doctor ────────────────────────────────────────────────────────────────────
cmd_doctor() {
  local bad=0
  chk() { if eval "$2" >/dev/null 2>&1; then printf '  [ok] %s\n' "$1"; else printf '  [!!] %s\n' "$1"; bad=$((bad+1)); fi; }
  info() { printf '  [--] %s\n' "$1"; }

  resolve "${1:-}"
  echo "== 配置 =="
  info "profile=${DSH_ACCESS_PROFILE} bind=${DSH_BIND}:${DSH_PORT} edge=${EDGE} listen=${EDGE_LISTEN}"
  [ "$EDGE" = off ] && { info "edge 关闭，跳过网关检查"; return $bad; }

  echo "== nginx =="
  chk "nginx 存在" "command -v nginx"
  chk "配置语法通过" "nginx -t"
  chk "站点已启用" "test -L /etc/nginx/sites-enabled/$NGINX_SITE"
  chk "Authorization 已置空" "grep -q 'proxy_set_header Authorization \"\"' /etc/nginx/sites-available/$NGINX_SITE"

  echo "== 监听 =="
  chk "EDGE_LISTEN ${EDGE_LISTEN} 在监听" "ss -ltn | grep -q '${EDGE_HOST}:${EDGE_PORT}'"
  if [ "$EDGE_LISTEN" = "0.0.0.0:80" ] || [ "$EDGE_LISTEN" = "0.0.0.0:443" ]; then
    info "公网监听模式（public/profile 选择，非缺陷）"
  else
    chk "公网 443/80 无监听" "! ss -ltn | grep -qE '0\.0\.0\.0:(80|443)\b'"
    chk "公网 ${DSH_PORT} 无监听" "! ss -ltn | grep -qE '0\.0\.0\.0:${DSH_PORT}\b'"
  fi

  echo "== 规则 =="
  chk "INPUT 独立链已挂载" "iptables -C INPUT -j $CHAIN_IN"
  [ "$EDGE_WHITELIST" != off ] && {
    chk "白名单 DNAT 规则存在" "iptables -t nat -S $CHAIN_NAT | grep -q '127.0.0.1:${EDGE_PORT}'"
    chk "PREROUTING 已挂载" "iptables -t nat -C PREROUTING -j $CHAIN_NAT"
    chk "route_localnet(all)=1" "[ \"\$(sysctl -n net.ipv4.conf.all.route_localnet)\" = 1 ]"
    local i; i="$(default_iface)"
    [ -n "$i" ] && chk "route_localnet(${i})=1" "[ \"\$(sysctl -n net.ipv4.conf.${i}.route_localnet)\" = 1 ]"
  }

  echo "== TLS / 认证 =="
  if [ "$EDGE_TLS" != off ]; then
    chk "证书存在" "test -f /etc/nginx/certs/dsh.crt"
    chk "TLS 握手成功" "echo | timeout 5 openssl s_client -connect ${EDGE_HOST}:${EDGE_PORT} -servername ${EDGE_CERT_CN} 2>/dev/null | grep -q 'BEGIN CERTIFICATE'"
    if [ "$EDGE_AUTH" = basic ]; then
      chk "无口令返回 401" "[ \"\$(curl -k -s -o /dev/null -w '%{http_code}' --max-time 5 https://${EDGE_HOST}:${EDGE_PORT}/)\" = 401 ]"
    fi
  fi
  echo
  [ "$bad" -eq 0 ] && echo "doctor：全部通过" || echo "doctor：$bad 项失败"
  return "$bad"
}

# ── show / template / rollback / jump-apply ──────────────────────────────────
cmd_show() {
  resolve "${1:-}"
  echo "profile      : $DSH_ACCESS_PROFILE"
  echo "DSH_BIND     : $DSH_BIND:$DSH_PORT"
  echo "EDGE         : $EDGE  listen=$EDGE_LISTEN  tls=$EDGE_TLS  auth=$EDGE_AUTH"
  echo "whitelist    : $EDGE_WHITELIST"
  echo "authority    : $PUBLIC_URL  (TRUSTED_HOST=$EDGE_PUBLIC_HOST)"
  echo "--- 实际监听 ---"; ss -ltn | grep -E ":(${DSH_PORT}|${EDGE_PORT}|80|443)\b" || true
  echo "--- 记录在案的规则 ---"
  iptables -t nat -S "$CHAIN_NAT" 2>/dev/null | tail -n +2 || echo "（无）"
  iptables -S "$CHAIN_IN" 2>/dev/null | tail -n +2 || true
}

cmd_template() {
  local prof="${1:-gateway-jump}"
  cat <<EOF
# $DSH_HOME/access.conf  —— 由 access.sh template 生成
DSH_ACCESS_PROFILE=$prof
DSH_BIND=127.0.0.1
DSH_PORT=3080

EDGE=nginx
EDGE_LISTEN=127.0.0.1:8443
EDGE_TLS=selfsigned
EDGE_CERT_CN=dsh.local
EDGE_AUTH=basic
EDGE_BASIC_USER=admin
# 客户端访问用的地址（跳板公网 IP 或域名），决定 cookie 的 authority
EDGE_PUBLIC_HOST=
EDGE_WHITELIST=203.0.113.10          # 跳板公网 IP；off 表示不限制
EDGE_CLIENT_MAX_BODY=5g
EDGE_KEEP_LOGS=off
EOF
}

cmd_rollback() {
  need_root
  local snap="${1:-}"
  [ -n "$snap" ] || snap="$(ls -1d "$BACKUP_ROOT"/*/ 2>/dev/null | sort | tail -1)"
  [ -n "$snap" ] && [ -d "$snap" ] || die "没有可用快照"
  say "回滚到 $snap"
  iptables -t nat -D PREROUTING -j "$CHAIN_NAT" 2>/dev/null || true
  iptables -D INPUT -j "$CHAIN_IN" 2>/dev/null || true
  iptables -t nat -F "$CHAIN_NAT" 2>/dev/null || true
  iptables -F "$CHAIN_IN" 2>/dev/null || true
  rm -f "/etc/nginx/sites-enabled/$NGINX_SITE" "/etc/nginx/sites-available/$NGINX_SITE"
  [ -f "$snap/nginx/$(basename /etc/nginx/sites-enabled)" ] || true
  for f in "$snap"/nginx/*.enabled; do
    [ -f "$f" ] || continue
    local name; name="$(basename "$f" .enabled)"
    cp -a "$f" "/etc/nginx/sites-enabled/$name"
    note "恢复站点 $name"
  done
  [ -f "$snap/dsh-web-env" ] && cp -a "$snap/dsh-web-env" "$ENVF" && note "恢复 .dsh-web-env"
  nginx -t >/dev/null 2>&1 && systemctl reload nginx || warn "nginx reload 失败"
  persist_rules
  say "回滚完成"
}

usage() {
  cat <<'EOF'
access.sh —— DSH 访问模式配置

  apply    [--profile local|public|public-tls|gateway|gateway-jump|wg] [--restart] [--dry-run]
  show     [--profile ...]
  doctor   [profile]
  rollback [快照目录]
  template [profile]        # 打印 access.conf 模板
  jump-apply <DSH_IP> [跳板IP] [端口]   # 在跳板机上执行，配置 DNAT+SNAT+FORWARD

配置：$DSH_HOME/access.conf
EOF
}

case "${1:-show}" in
  apply) shift; cmd_apply "$@" ;;
  show) shift; cmd_show "${1:-}" ;;
  doctor) shift; cmd_doctor "${1:-}" ;;
  rollback) shift; cmd_rollback "${1:-}" ;;
  template) shift; cmd_template "${1:-}" ;;
  jump-apply) shift; need_root; apply_rules_jump "$@"; persist_rules ;;
  -h|--help|help) usage ;;
  *) usage; exit 2 ;;
esac
