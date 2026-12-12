# 访问模式配置手册（access.sh）

DSH 默认只监听 `127.0.0.1:3080`。想从外网用，就调整**一份配置**：

```bash
$DSH_HOME/access.conf          # 唯一事实来源（600）
scripts/access.sh apply        # 幂等应用：nginx + iptables + 证书 + 环境
dshctl access doctor           # 12 项自检
```

## 1. 预设 profile

| profile | 效果 | 适用 |
|---|---|---|
| `local`（默认） | 只听 `127.0.0.1:3080`，不装网关 | 隧道/跳板场景的基础 |
| `public` | nginx `0.0.0.0:80` 反代，无 TLS/口令 | 旧方案（token+cookie） |
| `public-tls` | `0.0.0.0:443` + 自签证书 + basic auth | 有域名但不想用 ACME |
| `gateway` | `127.0.0.1:8443` + TLS + basic auth，公网无监听 | 前面有隧道（SSH/WG/Tailscale） |
| `gateway-jump` | `gateway` + 只接受白名单源 IP 的 443（DNAT 到回环） | 跳板 VPS 方案（推荐） |
| `wg` | 绑定 `wg0` 地址，无网关 | WireGuard 直连 |

## 2. 一键配置（跳板 + 本机网关）

```bash
# DSH 这台
bash scripts/access.sh apply --profile gateway-jump \
  --whitelist <跳板公网IP> --public-host <跳板公网IP> \
  --basic-user admin            # 口令：交互输入，或 --basic-pass / EDGE_BASIC_PASS

# 跳板这台（只做转发，不需要 nginx/证书）
bash scripts/access.sh jump-apply <DSH公网IP> <跳板公网IP> 443
```

`apply` 会：生成/复用自签证书 → 建 htpasswd → 渲染 nginx（含 WebSocket、`Authorization` 清空、`Referrer-Policy`）→ 关闭旧的公网 DSH 站点 → 设 `route_localnet` → 建 iptables 链 → 持久化 → 写 `.dsh-web-env`（authority 自动指向跳板地址）→ 跑 doctor。

## 3. 配置项

| 变量 | 默认 | 说明 |
|---|---|---|
| `DSH_ACCESS_PROFILE` | `local` | 记录用，实际以各项为准 |
| `DSH_BIND` / `DSH_PORT` | `127.0.0.1` / `3080` | DSH 进程监听 |
| `EDGE` | `off` | `nginx` 启用网关 |
| `EDGE_LISTEN` | `127.0.0.1:8443` | 回环监听 + 白名单 DNAT = 公网零监听 |
| `EDGE_TLS` | `off` | `selfsigned` / `off` |
| `EDGE_CERT_CN` | `dsh.local` | 证书 CN（SAN 含本机 IP/127.0.0.1） |
| `EDGE_AUTH` | `off` | `basic` → `/etc/nginx/.dsh_htpasswd` |
| `EDGE_BASIC_USER` | `admin` | 口令只在 htpasswd，不写配置 |
| `EDGE_WHITELIST` | `off` | 跳板 IP，逗号分隔；`off` 不限制 |
| `EDGE_PUBLIC_HOST` | 白名单首 IP | 客户端访问用的地址 → `DSH_TRUSTED_HOST` |
| `EDGE_PUBLIC_PORT` | 空（443/80） | 非标端口时带 `:port` |
| `EDGE_CLIENT_MAX_BODY` | `5g` | 网关请求体上限，支持工作区大归档上传 |
| `EDGE_KEEP_LOGS` | `off` | `off` 时 `access_log off` |

## 4. iptables 结构（固定 5 个坑的处理）

| 链 | 表 | 作用 |
|---|---|---|
| `DSH_EDGE_IN` | filter/INPUT | 插到最前，绕开 ufw `deny incoming`；`-i lo ACCEPT`、白名单 ACCEPT、其余 DROP |
| `DSH_EDGE_NAT` | nat/PREROUTING | `-s <白名单> --dport 443 -j DNAT --to-destination 127.0.0.1:8443` |
| `DSH_JUMP_FWD` | filter/FORWARD | 跳板侧转发，插到最前，绕开 ufw `deny routed` |
| `DSH_JUMP_SNAT` | nat/POSTROUTING | 跳板侧 `MASQUERADE`，让 DSH 只看到跳板 |
| — | sysctl.d/99-dsh-access.conf | `route_localnet=1`（all + 具体网卡） |

要点：
1. **不用 `REDIRECT`**：它指向网卡地址，与只听回环的 nginx 不匹配 → 立即 RST。用 `DNAT --to-destination 127.0.0.1:<port>`。
2. **`route_localnet` 必须写具体网卡**（如 `enp1s0`），只设 `all` 不够。
3. **独立链挂在最前**，不依赖 ufw 策略，避免 `deny incoming/routed` 把流量吃掉。
4. **Host 头**透传的是跳板地址，所以 `EDGE_PUBLIC_HOST` 必须填跳板地址。
5. **`Authorization`** 显式置空，避免 basic 口令透传给 DSH。

## 5. 常用命令

```bash
dshctl access show          # 当前配置 + 实际监听 + 规则
dshctl access doctor        # 自检（TLS/401/监听/规则/route_localnet）
dshctl access apply         # 用 access.conf 重新应用
dshctl access rollback      # 回到上一次 apply 前的快照
dshctl access template gateway-jump > ~/dsh-home/access.conf
```

## 6. 安装时直接用

```bash
bash install.sh --access gateway-jump --edge-whitelist <跳板IP> --basic-user admin
bash install.sh --access local            # 默认：只回环
```

## 7. 排障

| 现象 | 原因 | 处理 |
|---|---|---|
| 跳板能连但超时 | ufw `deny routed` | 用 `jump-apply`（自建链插最前） |
| 连接 0.1 秒被 RST | REDIRECT 指向网卡地址 | 用 `DNAT --to-destination 127.0.0.1` |
| 仍 RST | `route_localnet` 只设了 all | `doctor` 检查网卡项 |
| 401 之后 DSH 报 403 | Host ≠ `DSH_TRUSTED_HOST` | `EDGE_PUBLIC_HOST` 填跳板地址 |
| 证书告警 | 自签 | 客户端信任，或换域名 + ACME |
| apply 后旧入口仍开 | 旧公网站点未禁用 | `apply` 会自动禁用并备份，检查 `sites-enabled` |

## 8. 回滚

```bash
dshctl access rollback              # 撤销本次 apply（链/站点/环境变量）
# 或彻底还原
iptables -t nat -D PREROUTING -j DSH_EDGE_NAT; iptables -D INPUT -j DSH_EDGE_IN
rm -f /etc/nginx/sites-enabled/dsh-access
```
