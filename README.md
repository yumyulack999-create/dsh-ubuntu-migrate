# DSH Ubuntu Migrate

把 **DeepSeek Harness（DSH）Windows 便携版** 迁移到 **Ubuntu / Linux**，并且把
[dsh-purge](https://github.com/kingcharleslzy-ai/dsh-purge) 的宿主补丁在新装实例上**重打**。

> DSH 官方桌面版只发布 Windows / macOS 包（`package:mac-arm64` / `mac-x64` / `win-x64`），
> Linux 上没有 Electron 桌面包。所以本项目的路线是：**官方 CLI + 浏览器 Web UI**，
> `profile = web`。这也是 purge 1.7.26 声明支持的组合（`profiles: desktop, web`）。

一句话：给你一个 `bash install.sh` 就能在 Ubuntu 上复刻便携版体验（配置、注入、预设、
红队技能、purge 补丁、看门狗、可选公网反代）的迁移器；再给你一套
`scripts/workspace.sh`，把工作区连同**会话记忆**一起搬到别的机器。

当前版本 **v1.2.0** · [更新记录](CHANGELOG.md)

---

## 它解决什么问题

便携版里能直接用的东西，搬到 Linux 会撞三堵墙：

| 墙 | 现象 | 本项目的处理 |
|---|---|---|
| 二进制不可用 | `.exe` / `*.dll` / `node-pty` 的 `win32-x64` 预编译 / 内置 Windows Python | 不搬程序本体，在 Linux 重装同版本 `@deepseek-ai/dsh`，只搬配置 |
| 补丁不可搬 | 74 条 purge 补丁是打在 Windows 那份 `node_modules` 上的字节修改 | 在 Linux 新装实例上重新 `apply`，桌面专属项按预期 `skipped` |
| 守护方式冲突 | purge 点「应用」会 `SIGTERM` 自己再 spawn 新进程 | **不用 systemd**，改 nohup + cron 看门狗（见下） |

## 能力

- **同版本重建**：DSH `0.2.2-rc.3` + purge `1.7.26`（版本对得上，补丁锚点才命中）
- **零 GitHub 依赖**：三个插件打成本地 `.tgz`（purge / qwen-studio / yaml），离线也能装
- **配置迁移**：`prompt-inject.md`、`cordis.patch.yml`（桌面条目改写成 web 语义）、
  `.agent-presets`、红队技能库、qwen-studio 状态
- **路径修正**：把 `C:\Users\<you>\.dsh\...` 残留改写成新的 `$DSH_HOME`
- **进程自持守护**：`nohup setsid` + cron 看门狗，purge 自重启失败也能 1 分钟内自愈
- **可选公网反代**：复用机器上已有的 nginx，按 `server_name` 挂 80，不干扰其它站点
- **重启友好**：上游不可用时返回「正在重启」页（3 秒自动刷新），不再抛 502
- **访问模式可配**：`scripts/access.sh` 一条命令把面板切成
  `local / public / gateway / gateway-jump / wg`，自动处理 nginx、TLS、basic auth、iptables 白名单与持久化
- **工作区搬场**：`scripts/workspace.sh` 导出/导入工作区（会话日志 + 注册表 + 附件，
  可选项目文件），幂等合并、摘要校验、冲突保护、路径重映射
- **服务器状态面板**：主界面实时查看 CPU、内存、DSH 所在文件系统占用率和服务器基础信息
- **可回滚**：`scripts/uninstall.sh` 支持 revert 补丁、卸载、可选删数据

---

## 快速开始

```bash
# 0. 依赖
sudo apt update
sudo apt install -y curl tar git python3 python3-venv build-essential

# 1. 解包
tar -xzf dsh-ubuntu-migrate.tar.gz
cd dsh-ubuntu-migrate

# 2. 看计划（不改任何文件）
bash install.sh --dry-run

# 3. 正式装（缺 Node 时脚本自己下官方 Node 24 到 ~/.local/node）
bash install.sh --install-node
```

装完：

```bash
~/dshctl.sh start      # 起服务（127.0.0.1:3080）
~/dshctl.sh token      # 打印带 token 的首次访问地址
~/dshctl.sh verify     # 15 项验收
```

模型 key 两种填法（任选）：

1. 浏览器打开上面的 token 地址 → **设置 → 模型** → 填网关与 key（推荐）
2. `nano ~/dsh-home/.env` 写 `DEEPKEY_API_KEY=...`，然后 `~/dshctl.sh restart`

## 工作区导出 / 导入

会话、附件、工作区登记这些运行时数据 `install.sh` 不碰，但可以单独搬：

```bash
~/dshctl.sh ws list -v                          # 本机有哪些工作区
bash scripts/workspace.sh export --all          # 全量打包 → ~/dsh-workspace-exports/
bash scripts/workspace.sh inspect 包.tar.gz --verify
~/dshctl.sh stop
bash scripts/workspace.sh import 包.tar.gz      # 合并进本机 DSH_HOME（先备份注册表）
~/dshctl.sh start
```

导出的包里有工作区登记（`storages/workspace.json` 子集）、会话日志
（`sessions/<projectKey>/session-*`，即全部对话与工具调用记忆）、会话引用的 agent preset、
附件对象，`--with-files` 还能连项目文件一起带走。导入后每个会话的事件流与源机逐字节一致
（5000+ 事件实测），且 DSH 能在导入的 home 上直接恢复会话继续跑。
导入是**幂等**的：会话 id 已存在且内容一致就跳过，冲突会先拦下来不动手，`--force`
才备份后替换；`--map 旧路径=新路径` 可以把工作区还原到别的目录——这时会逐帧改写会话日志
头部里的 `cwd`（DSH 会校验它与所在目录一致，不改就会被判 `corrupt session log`）。

安装时会加入「设置 → 工作区迁移」界面。既有部署使用原有安装参数重新运行更新版 `install.sh`，再执行 `~/dshctl.sh restart` 即可启用。可以查看工作区清单、导出全部工作区并下载 `.tar.gz`，
也可以上传最大 5 GiB 的归档、预览校验和冲突计划、设置路径映射，再确认导入。导入时界面会自动停止 DSH、
应用归档并重启服务。默认包含完整会话事件流，因此对话与工具调用记忆会随工作区恢复；
项目文件树默认不打包，可勾选附带。

主界面侧栏的「服务器状态」面板每 3 秒刷新一次，展示 CPU、内存和 DSH 家目录所在文件系统使用率，以及主机名、系统版本、架构、运行时间和 Node.js 版本。

仍可使用 `scripts/workspace.sh` 命令行完成单工作区导出、离线校验和高级导入选项。

细节（projectKey 编码、投影缓存、服务在跑时的覆盖风险）见 [docs/WORKSPACE.md](docs/WORKSPACE.md)。

---

## 访问模式（可选，一条命令）

面板默认只听 `127.0.0.1:3080`。要从外网访问，按场景选一个 profile：

```bash
# 只本机（默认，最安全）
dshctl access apply --profile local

# 跳板 VPS + 本机 TLS/口令网关（推荐：面板公网零监听）
bash scripts/access.sh apply --profile gateway-jump \
     --whitelist <跳板IP> --public-host <跳板IP> --basic-user admin
bash scripts/access.sh jump-apply <DSH公网IP> <跳板IP> 443      # 在跳板上跑

# WireGuard 直连
dshctl access apply --profile wg

dshctl access doctor     # 12 项自检；dshctl access rollback 回滚
```

细节见 [docs/ACCESS.md](docs/ACCESS.md)。

---

## 公网访问（可选）

机器上已经有 nginx 占着 80 时：

```bash
sudo -E DSH_PUBLIC_HOST=<你的IP或域名> DSH_PORT=3080 bash scripts/nginx-dsh.sh
~/dshctl.sh restart
~/dshctl.sh token      # 首次访问地址；之后浏览器 cookie 直连根地址
```

脚本做的事：写 `map $http_upgrade $connection_upgrade`、建 `server_name=<host>` 的 vhost、
配 `error_page 502/503/504 → web/restarting.html`、把公网参数持久化到
`~/dsh-home/.dsh-web-env`。

首次带 token 访问一次会拿到 **30 天有效**的 cookie（`HttpOnly; SameSite=Strict`，
绑定该 authority），**服务重启后依然有效**，之后直接访问根地址即可。

---

## 为什么不用 systemd（重要）

purge 面板点「应用」的流程是：

```
写补丁 → 起 helper 等端口空闲 → SIGTERM 老进程 → helper 自己 spawn 新进程
```

用 systemd 托管时：

1. 老进程退出码是 `0/SUCCESS`；
2. systemd 认为服务「正常结束」，`Restart=on-failure` 不重启；
3. 同时 systemd **清理整个 cgroup**，把 purge 拉起的 helper 和新进程一起杀掉。

结果就是：进程永久 inactive → nginx 一直 **502 Bad Gateway**。

所以本项目用**进程自持**（和 Windows 便携版同模型）：

```bash
~/dshctl.sh start                       # nohup setsid 起后台
* * * * * ~/dsh-watchdog.sh             # cron 每分钟：端口没监听就拉起，flock 防并发
```

实测点「应用」后约 **10–12 秒**自动恢复，期间 nginx 显示「正在重启」页。

## 目录结构

```
install.sh              一键安装（9 段，支持 --dry-run / --install-node / --skip-plugins / --skip-daemon）
bin/dsh.sh              启动器（等价便携版「启动 DSH.bat」）
scripts/dshctl.sh       运维入口：status|start|stop|restart|logs|token|verify|watchdog
scripts/watchdog.sh     看门狗（cron 每分钟）
scripts/verify.sh       验收清单（含工作区一节）
scripts/workspace.sh    工作区导出/导入入口：list|export|inspect|import
plugins/dsh-server-monitor/  主界面服务器状态面板插件
scripts/workspace.py    实现（tar 打包、注册表合并、sha256 校验）
scripts/access.sh       访问模式：apply|show|doctor|rollback|jump-apply
scripts/session-log.mjs 会话日志 zstd 帧读写（读头部 cwd / 换路径改写）
scripts/fix-paths.sh    修 Windows 残留路径
scripts/nginx-dsh.sh    可选公网反代 + 重启提示页 + 参数持久化
scripts/uninstall.sh    回滚
web/restarting.html     重启期间中转页（自动刷新）
docs/WORKSPACE.md       工作区导出/导入说明
docs/ACCESS.md          访问模式配置手册（跳板/TLS/白名单）
payload/cordis.patch.yml   profile 补丁层（web 语义）
```

`payload/` 里需要你放自己的内容（见 `payload/README.md`）：`prompt-inject.md`、`agent-presets/`、
`redteam/`、`qwen-studio/`。完整的预配置包见 **Release** 里的 `.tar.gz`。

## 安装流程（install.sh 九段）

1. 基础依赖（curl / tar / git / python3）
2. Node ≥ 24.9（缺失时按 `--install-node` 下载官方包到 `~/.local/node`，不需要 sudo）
3. pnpm 11（`dsh plugin` 转发给它）
4. `@deepseek-ai/dsh@0.2.2-rc.3` → `~/.local`
5. 初始化 `web` profile（官方模板 `dsh-base` + `dsh-web-app`）并装三个本地 tgz
6. 铺配置（注入 / 预设 / 红队 / qwen），写 profile 补丁层
7. 路径修正 + 生成 `.env`（600）+ 持久化公网参数
8. purge 重打补丁（逐条报告 applied / skipped / na）
9. 守护（cron 看门狗）+ `--dump-config` 自检

## 验收标准

`~/dshctl.sh verify` 应全部 `[ok]`：

```
node v24.x · pnpm 11.x · dsh 0.2.2-rc.3 · CLI 入口
prompt-inject.md · profile 补丁层 · 助手预设 · 红队技能数量 · .env 权限
dsh-purge-community · dsh-qwen-studio · yaml
dump-config 通过 · purge 在合成树内 · qwen-studio 在合成树内
工作区工具就位 · 工作区注册表可解析 · 会话目录计数
```

## 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `DSH_HOME` | `~/dsh-home` | 数据目录（不碰 `~/.dsh`） |
| `DSH_PREFIX` | `~/.local` | npm 全局前缀；`dsh` 落在 `$DSH_PREFIX/bin/dsh` |
| `DSH_VERSION` | `0.2.2-rc.3` | 与便携版一致；purge 声明 compatible |
| `DSH_PROFILE` | `web` | Linux 上没有 Electron，不能用 `desktop` profile |
| `DSH_PORT` | `3080` | 本地监听端口 |
| `DSH_BIND` | `127.0.0.1` | 监听地址；`access.sh` 会写进 `.dsh-web-env` |
| `DSH_PUBLIC_URL` | 空 | 反代对外根地址，如 `http://1.2.3.4/` |
| `DSH_TRUSTED_HOST` | 空 | 对外 authority，如 `1.2.3.4` |

## 已知边界

- **安装不迁移**：`app/`（Windows Electron）、`dsh-runtimes/`（Windows Python/Node）、
  `node_modules/.pnpm`、`*.dshpurge.bak`；`sessions/` `storages/` `attachments/`
  属于运行时数据，要用 `scripts/workspace.sh` 按工作区搬（见 [docs/WORKSPACE.md](docs/WORKSPACE.md)）
- **桌面专属补丁按预期 skip**：pwsh 工具、`hide-console`、Windows ACL 沙箱、win asar handoff
- **红队工具链**需另跑 `~/.dsh-home/redteam/setup.sh`；部分环境会卡在「收集配置」阶段，
  可 kill 后手工补二进制，`--check` 会给出清单
- **apt 陷阱**：一次装不存在的包名（如 `wpscan`）会让整条 apt 命令全部回滚

更多见 [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) 与 [docs/WORKSPACE.md](docs/WORKSPACE.md)。

## 兼容性

| 组件 | 版本 | 状态 |
|---|---|---|
| DSH | 0.2.2-rc.3 | 实测通过（Ubuntu 22.04 / Node 24.23） |
| purge | 1.7.26 | `compatible`，65 条宿主补丁 applied |
| qwen-studio | 3.1.3 | 随包安装，remote 模式 |
| Ubuntu | 22.04 / 24.04 | 22.04 实测 |
| Node | ≥ 24.9.0 | DSH 硬要求 |

## 更新记录

当前版本 **v1.2.0**（完整变更见 [CHANGELOG.md](CHANGELOG.md)，或 `git describe --tags --always`）。

| 版本 | 日期 | 内容 |
|---|---|---|
| **1.2.0** | 2026-12-13 | `access.sh` 访问模式（跳板/网关/WG），固化两台 VPS 实测的 5 个坑 |
| **1.1.2** | 2026-12-12 | `verify.sh` 开头报告迁移器版本（`git describe`），README/CHANGELOG 同步 |
| **1.1.1** | 2026-12-12 | 隐私清理：`fix-paths.sh` 去掉硬编码用户名、按 `C:\Users\<任意用户>\.dsh` 模式识别；文档示例路径中性化 |
| **1.1.0** | 2026-12-12 | 工作区导出 / 导入（会话记忆、工作区登记、附件、agent preset），`dshctl ws`，verify 增加工作区段 |
| **1.0.0** | 2026-12-04 | 迁移器首版：九段安装、启动器、看门狗、公网反代、验收与回滚 |

升级到 1.1.0 之后才有工作区搬运能力；老安装不需要重装，直接 `git pull` 用
`scripts/workspace.sh` 即可（`dshctl ws` 会按仓库路径调用它）。

## 许可

MIT，见 [LICENSE](LICENSE)。第三方组件（DSH、purge、qwen-studio、yaml）遵循其各自许可。

## 致谢

- [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness)
- [dsh-purge](https://github.com/kingcharleslzy-ai/dsh-purge)
- [DSH-Spicy / qwen-studio](https://github.com/kingcharleslzy-ai/DSH-Spicy)
