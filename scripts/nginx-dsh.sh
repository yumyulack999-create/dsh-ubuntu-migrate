#!/usr/bin/env bash
# 可选：用已有 nginx 把 DSH 挂到公网 80（按 IP/域名命中，不影响其它站点）
# 用法：sudo -E bash scripts/nginx-dsh.sh
# 环境变量：
#   DSH_PUBLIC_HOST  必填，对外主机名或 IP（server_name + trusted-host）
#   DSH_PORT         本地端口，默认 3080
#   DSH_PUBLIC_URL   对外根地址，默认 http://$DSH_PUBLIC_HOST/
set -euo pipefail

DSH_PUBLIC_HOST="${DSH_PUBLIC_HOST:-}"
DSH_PORT="${DSH_PORT:-3080}"
DSH_PUBLIC_URL="${DSH_PUBLIC_URL:-http://$DSH_PUBLIC_HOST/}"
[ -n "$DSH_PUBLIC_HOST" ] || { echo "需要 DSH_PUBLIC_HOST（对外 IP 或域名）" >&2; exit 2; }

HERE="$(cd "$(dirname "$0")" && pwd -P)"
PAGE_SRC="$HERE/../web/restarting.html"

echo "== 1. 重启提示页 =="
install -d -m 755 /var/www/dsh
install -m 644 "$PAGE_SRC" /var/www/dsh/restarting.html
echo "   /var/www/dsh/restarting.html"

echo "== 2. websocket upgrade map =="
cat > /etc/nginx/conf.d/00-websocket-map.conf <<'MAP'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
MAP

echo "== 3. server 块（server_name=$DSH_PUBLIC_HOST）=="
cat > /etc/nginx/sites-available/dsh <<SITE
server {
    listen 80;
    listen [::]:80;
    server_name $DSH_PUBLIC_HOST;

    client_max_body_size 5g;
    proxy_request_buffering off;
    proxy_buffering off;
    proxy_cache off;
    proxy_connect_timeout 3s;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;

    # 重启/应用补丁的空档：给可读提示页，前端自动刷新，不抛 502
    error_page 502 503 504 = @restarting;
    location @restarting {
        root /var/www/dsh;
        try_files /restarting.html =503;
        add_header Retry-After 3 always;
        add_header Cache-Control "no-store" always;
        default_type text/html;
    }

    location / {
        proxy_pass http://127.0.0.1:$DSH_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_intercept_errors on;
    }
}
SITE
ln -sfn /etc/nginx/sites-available/dsh /etc/nginx/sites-enabled/dsh

echo "== 4. 校验并生效 =="
nginx -t
systemctl reload nginx
echo "   已 reload"

echo "== 5. 持久化公网参数（dshctl / watchdog 会读取）=="
ENVF="${DSH_HOME:-$HOME/dsh-home}/.dsh-web-env"
mkdir -p "$(dirname "$ENVF")"
cat > "$ENVF" <<ENV
export DSH_PORT=$DSH_PORT
export DSH_PUBLIC_URL='$DSH_PUBLIC_URL'
export DSH_TRUSTED_HOST='$DSH_PUBLIC_HOST'
ENV
chmod 644 "$ENVF"
echo "   $ENVF"

echo
echo "下一步：
  ~/dshctl.sh restart     # 让 DSH 接受该 authority 并打印公网地址
  ~/dshctl.sh token       # 首次访问地址（之后浏览器 cookie 直连根地址）"
