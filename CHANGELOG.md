# 更新记录

版本号描述的是**这个迁移器自身**，与 DSH / purge 的版本无关；当前默认验证组合是
DSH `0.2.2-rc.3` + Purge Community `1.7.33` + Node ≥ 24.9。

格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，日期为 UTC。

---

## [1.3.0] - 2026-12-13

### 修复

- 源码克隆安装改用固定的 Purge Community GitHub Release tarball；不再请求 npm 上不存在的 `dsh-purge-community@1.7.26`。
- 应用宿主补丁前读取 Purge 兼容性状态；未确认兼容时停止写入。
- 缺少个人 payload 时创建安全默认值并保留已有用户配置，不再因 `cp` 缺文件中断。
- Node 检查前将 `~/.local/node/bin` 加入 PATH，重跑安装能找到先前下载的 Node。
- 默认本机访问不再调用需要 root 的访问配置脚本；非 local 访问配置失败时明确终止。
- 安装成功后启动 Web 服务并运行验收；`dshctl verify` 正确返回验收失败状态。
- 默认启用上下文补丁 #18/#19，并可用 `DSH_PURGE_CONTEXT_MANAGEMENT=false` 关闭。
- qwen/yaml 缺少本地包时按可选插件处理；验收将可选 payload 与插件标为 `[--]`。
- 新增 `docs/DEPLOYMENT.md`，说明首次部署、SSH 隧道和故障排查。

### 验收

- Ubuntu 26.04.1：`bash -n` 全部安装脚本通过；源码缺个人 payload 的 `install.sh --dry-run` 通过；临时 `DSH_HOME` 安装创建了默认配置并在重跑时保留用户提示词；现有部署 `verify.sh` 17 项通过、0 项失败。

---
## [1.2.0] - 2026-12-13

### 新增

- `scripts/access.sh`：访问模式统一入口（`apply | show | doctor | rollback | template | jump-apply`），
  预设 `local / public / public-tls / gateway / gateway-jump / wg`，配置唯一来源 `$DSH_HOME/access.conf`。
- `install.sh`：新增 `--access <profile>`、`--edge-whitelist`、`--basic-user`、`--skip-access`，
  安装即完成访问配置（默认 `local`）。
- `dshctl access`、`verify.sh` 访问段（调用 doctor + 断言面板监听地址）。
- `docs/ACCESS.md` 配置手册。

### 修复（两台 VPS 实测暴露）

- **ufw 默认 `deny routed` / `deny incoming`** 吞掉转发与 DNAT 流量 → 改为独立链插到 INPUT/FORWARD 最前，
  不依赖 ufw 策略；`jump-apply` 同理。
- **`REDIRECT --to-ports` 指向网卡地址**，与只听 `127.0.0.1` 的 nginx 不匹配，连接被 RST（0.09 s）→
  改 `DNAT --to-destination 127.0.0.1:<port>`。
- **`route_localnet` 只设 `all` 不够** → 自动探测默认网卡并同时写入 `all` 与网卡项，落到 `/etc/sysctl.d/`。
- **Host 头透传跳板地址** → `apply` 自动把 `EDGE_PUBLIC_HOST` 写进 `DSH_PUBLIC_URL` / `DSH_TRUSTED_HOST`。
- **`Authorization` 透传给后端** → nginx 显式置空。
- **回环自检被 DROP 误伤** → `DSH_EDGE_IN` 首条 `-i lo -j ACCEPT`。
- `dshctl` / `watchdog` 的 `127.0.0.1` 硬编码 → 改用 `$DSH_BIND`；watchdog 在 bind 地址不存在时跳过本轮。

### 验收（两台 Vultr 1C/951MB，Ubuntu 22.04）

- `apply` → `doctor` 12 项全绿；重复 `apply` 规则不重复计数。
- 无口令 401 / 正确口令 200；直连 DSH 443/80/3080 全部不可达；白名单外源被拒。
- 两台 VPS 重启后：nginx、DNAT、`route_localnet`、ufw、iptables 全部自恢复，链路仍 401/200。
- `rollback` 后链路立即失效，重新 `apply` 恢复。
- 性能：经跳板 TTFB 0.95 s vs 直连 0.36 s；5 MB 下载 3.2–3.8 s vs 2.0–2.5 s（多一跳 RTT + TLS）。

---

## [1.1.2] - 2026-12-12

### 新增

- `verify.sh` 开头增加「迁移器」段：用 `git describe --tags --always` 报当前版本与工具目录，
  非 git 检出（安装包解压）时给出 `[--]` 提示而不是失败。

### 文档

- README 顶部与「更新记录」表同步到 v1.1.2。

---

## [1.1.1] - 2026-12-12

### 安全 / 隐私

- `scripts/fix-paths.sh`：去掉硬编码的 Windows 用户名（`C:\Users\<某个名字>\.dsh`），改为
  正则识别 `C:\Users\<任意用户>\.dsh`，同时覆盖 JSON 双反斜杠（`\\`）与正斜杠（`/`）三种写法；
  保留 `DSH_OLD_HOME` 手工指定旧前缀，并在结尾打印识别到的旧前缀。顺带修掉「换个人就不生效」。
- 上传前对 19 个跟踪文件 + 全部历史提交做隐私扫描：token/密钥前缀、私钥块、URL 内嵌凭据、
  IPv4、邮箱、主机名、会话 ID、个人路径，均为 0 命中；`.env`、`.credentials.yaml`、
  `sessions/`、`storages/`、`attachments/`、`*.tgz` 未被跟踪（`.gitignore` 覆盖）。
- `docs/WORKSPACE.md` 的示例路径由本机真实目录改为中性的 `/srv/myproj`。

### 校验

- `fix-paths.sh` 用 JSON / 反斜杠 / 正斜杠三份样本实测改写正确，未命中的文件不动。

---

## [1.1.0] - 2026-12-12

### 新增

- **工作区导出 / 导入**，补上 `install.sh` 不碰的运行时数据（会话记忆、工作区登记、附件）：
  - `scripts/workspace.sh`：入口，`list | export | inspect | import`
  - `scripts/workspace.py`：tar 打包、注册表合并、sha256 校验、冲突预检、注册表备份与原子替换
  - `scripts/session-log.mjs`：会话日志 zstd 帧读写（读 header 的 `cwd`/`agentPreset`、换路径改写）
- `dshctl ws <子命令>` 透传入库工具；受管实例在跑时导入会被拒绝（`--force` 可覆盖）。
- `verify.sh` 增加「工作区」验收段：工具是否就位、注册表工作区数 / 登记会话数、`sessions/` 目录数。
- `docs/WORKSPACE.md`：工作区三要素、归档结构、导入流程、参数表、坑与限制。
- README 增加「工作区导出 / 导入」章节。

### 设计要点

- **落盘目录**按每个会话日志头部真实的 `cwd` 计算 `projectKey`（复刻 DSH 的编码算法：
  `/`→`-`，非 ASCII→`~XXXX`，251 字符截断），不盲信工作区登记路径。
- **换路径必须改写 header**：日志第一帧 header 带 `identity.cwd`，DSH 打开时校验
  「cwd 推出的目录 == 文件实际目录」，不一致直接判 `corrupt session log` 并让整个
  `workspaceRegistry` 激活失败。`--map` / `--target` 因此逐帧解压→改 cwd→按原帧结构
  和 checksum 重压，改完复核；`--keep-history-text` 只改头部、历史文本原样保留。
- **孤儿会话**：DSH 只在首次初始化（`initialized: false`）时按 cwd 自动接管磁盘会话，
  之后手工放进 `sessions/` 或登记项被删的会话在界面里不可见。`export --all` 会把它们按
  header cwd 补成 `synthetic` 工作区一并带走，`list` 提示孤儿数量。
- **agent preset 随会话走**：会话 header 记着 `agentPreset`，目标机缺该目录会导致恢复组不出
  agent。归档带 `payload/agent-presets/<name>/`（排除 `*.dshpurge.bak`），导入只补缺失、
  不覆盖本机版本。
- **幂等与安全**：先校验后规划，冲突在任何写入之前中止；会话 id 一致则跳过；注册表写入前
  备份 `workspace.json.bak.<时间戳>`，tmp + `os.replace` 原子替换；`--dry-run` 全程可预览。

### 修复（本版本开发过程中暴露的问题）

- 会话日志 header 的 `cwd` 校验导致换路径导入后 DSH 启动报
  `corrupt session log` / `4 entries did not activate`。
- `export` 只按注册表导出会漏掉孤儿会话。
- 会话引用的自定义 agent preset 未随包携带。
- 导入冲突原先在复制循环里才发现，可能留半截状态 → 改为预检前置。
- `dir_digest` 把 `session.lock` 算进摘要，DSH 打开会话后会让「内容一致」判定失效。

### 验收（本机实测）

- 12 个工作区会话 / 5006 事件 / 759 条消息，导出→导入后**逐事件 sha256 完全一致**；
  附件对象 sha256 集合一致；重复导入幂等（不产生副本）。
- 导入的 registry 通过 DSH 官方 zod schema（`workspaceDomainState` / `workspaceRecord`）。
- 三种 home 各启动一次 `dsh web`：干净启动、无 corrupt / 未激活告警。
- `--map` 改写后所有会话头部 `cwd` 复核一致；`--restore-files` 文件树落地，默认排除
  `.git` / `node_modules` / `.venv` 等。
- 用 DSH 自己的 headless 恢复器在**导入的 home** 上跑真实模型调用，模型复述出归档会话里的
  具体项目、主机、任务号与排障过程，事件追加写进导入副本（207KB → 225KB），确认记忆可回放。

---

## [1.0.0] - 2026-12-04

### 新增

- `install.sh` 九段式迁移：依赖检查 → Node 24 → pnpm 11 → DSH `0.2.2-rc.3` → profile `web` +
  本地 tgz 插件（purge 1.7.26 / qwen-studio 3.1.3 / yaml）→ 铺配置（`prompt-inject.md`、
  `.agent-presets`、`redteam/`、qwen 状态）→ 路径修正 + `.env` → 重打 purge 补丁 →
  守护 + `--dump-config` 自检。
- `bin/dsh.sh` 启动器（等价便携版「启动 DSH.bat」）。
- `scripts/dshctl.sh`：`status|start|stop|restart|logs|token|verify|watchdog`。
- `scripts/watchdog.sh` + cron：进程自持（不用 systemd，规避 purge 自重启被 cgroup 清理）。
- `scripts/nginx-dsh.sh`：可选公网反代、`server_name` 挂 80、502 中转页、参数持久化。
- `scripts/verify.sh`：运行时 / 配置 / 插件 / purge 状态 / 合成树 / 端口验收。
- `scripts/uninstall.sh`：revert 补丁、卸载、可选删数据。
- `payload/cordis.patch.yml`：desktop → web 语义的补丁层。

### 已知边界

- 不迁移 `app/`（Windows Electron）、`dsh-runtimes/`、`node_modules/.pnpm`、
  `sessions/` `storages/` `attachments/`、`*.dshpurge.bak`。
  —— 其中会话与附件在 1.1.0 由「工作区导出/导入」补上。
- 桌面专属补丁按预期 skip：pwsh 工具、`hide-console`、Windows ACL 沙箱、win asar handoff。

---

## 版本对照

| 迁移器 | 日期 | 主要内容 | 提交 |
|---|---|---|---|
| 1.1.2 | 2026-12-12 | verify 报迁移器版本、README 同步 | 本提交 |
| 1.1.1 | 2026-12-12 | 隐私清理、`fix-paths.sh` 通用化 | `0415fe7` |
| 1.1.0 | 2026-12-12 | 工作区导出 / 导入 | `16dbc58` |
| 1.0.0 | 2026-12-04 | 迁移器首版 | `cfa23ba` |

查看本机版本：

```bash
cd dsh-ubuntu-migrate && git describe --tags --always
```
