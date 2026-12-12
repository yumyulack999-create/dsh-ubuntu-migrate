# 工作区导出 / 导入

`install.sh` 搬的是**程序 + 配置**；会话、附件、工作区登记这些**运行时数据**它不碰。
想把一台机器上的 DSH「工作区」整体搬到另一台（或做归档、做备份、换机器重装），用这两个脚本：

```
scripts/workspace.sh      前端（list | export | inspect | import）
scripts/workspace.py      实现（tar 打包、注册表合并、摘要校验）
scripts/session-log.mjs   会话日志 zstd 帧读写（读 cwd / 换路径改写头部）
```

DSH 里的「工作区」是三样东西的组合：

| 组成 | 位置 | 说明 |
|---|---|---|
| 工作区目录 | 任意路径，如 `/srv/myproj` | 你的项目文件，默认**不打包**（`--with-files` 才带） |
| 会话日志 | `$DSH_HOME/sessions/<projectKey>/session-<uuid>/` | `session.v4.jsonl.zstd`，projectKey 由目录路径编码而来 |
| 工作区登记 | `$DSH_HOME/storages/workspace.json` | 路径、标题、会话顺序、归档/置顶标记 |
| agent preset | `$DSH_HOME/.agent-presets/<name>/` | 会话 header 里记着 preset 名，恢复时要用它组 agent |
| 附件对象 | `$DSH_HOME/attachments/v1/objects/` | 历史里的图片/大文件，内容寻址（sha256 命名） |

「记忆」就是会话日志里的全部事件：`user/message`、`assistant/message`、`tool/call`、
`tool/result`、`workspace/changes`、`session/title`、`turn/start|end`、`step/*`、
`agent-preset/selected`、`permission/preset`、`sandbox/mode` 等等。这些按原字节搬运，
导入后 DSH 折叠出来的上下文与源机完全一致。

---

## 在界面里用

安装后打开 DSH「设置 → 工作区迁移」。既有部署需使用原有的 DSH_HOME、profile 和访问模式参数重新运行更新版 `install.sh`，更新插件与后台守护脚本后再用 `~/dshctl.sh restart` 重启。

- 导出会把全部工作区打成 `.tar.gz` 并直接下载。默认带会话日志、工作区登记、附件和会话使用的 agent preset。勾选后也会附带工作区目录文件。
- 导入支持上传最大 5 GiB 的 `.tar.gz`，界面先验证 manifest 中每个文件的 SHA-256，再展示导入计划。可添加多条 `旧路径 => 新路径` 映射，也可选择还原项目文件。
- 冲突默认阻止导入。勾选「强制处理冲突」后，重复但内容不同的会话目录会先备份再替换。
- 确认导入后，后台会暂停看门狗、停止 DSH、合并归档并自动重启服务。导入失败会重新启动服务，日志保存在 `$DSH_HOME/logs/workspace-ui-import.log`。

导出正在写入的会话时，最后一段事件可能尚未落盘。需要完整快照时，先结束正在进行的会话再导出。界面操作与命令行共用同一套归档、校验和冲突处理实现。

没有界面插件时，仍可把 `.tar.gz` 拖进对话，然后执行 `bash scripts/workspace.sh import-upload --dry-run` 预览，或按下方命令行流程导入。

## 常用命令

```bash
# 看本机有哪些工作区（含每个会话的归档/置顶标记）
~/dshctl.sh ws list -v
bash scripts/workspace.sh list -v

# 导出：当前目录对应的工作区 / 指定工作区 / 全部
bash scripts/workspace.sh export
bash scripts/workspace.sh export --workspace 46fb        # id 前缀、路径、glob、标题都能匹配
bash scripts/workspace.sh export ---workspace /srv/myproj -o ~/backup
bash scripts/workspace.sh export --all --with-files      # 连项目文件一起打包

# 看归档里有什么，顺便校验每个文件的 sha256
bash scripts/workspace.sh inspect ~/dsh-workspace-exports/dsh-workspace-all-*.tar.gz --verify

# 导入到另一台机器 / 另一个 DSH_HOME
~/dshctl.sh stop
bash scripts/workspace.sh import dsh-workspace-all-20261212-144304.tar.gz
~/dshctl.sh start

# 换路径重放（把 /srv/myproj 还原到 /srv/projects/myproj）
bash scripts/workspace.sh import dsh-workspace-test-*.tar.gz \
     --map /srv/myproj=/srv/projects/myproj --restore-files
```

`export` 默认输出到 `~/dsh-workspace-exports/`，文件名 `dsh-workspace-<标题>-<时间戳>.tar.gz`。

---

## 导出参数

| 参数 | 作用 |
|---|---|
| `--workspace SEL` | 选择工作区，可重复。支持 id、id 前缀（≥4 位）、绝对路径、glob、标题 |
| `--all` | 全部工作区打一个包 |
| `-o/--out DIR` | 输出目录 |
| `--with-files` | 连工作区目录树一起打包（默认排除 `.git` `node_modules` `.venv` `dist` 等） |
| `--files-root DIR` | 文件树的实际来源，路径已挪走时用 |
| `--exclude NAME` | 追加排除项，可重复 |
| `--with-cache` | 带上投影缓存 `session_projcache`（可重建，一般不用带） |
| `--no-attachments` | 不带附件对象 |
| `--no-presets` | 不带会话引用的 agent preset 目录 |
| `--dry-run` | 只打印要打什么 |

## 导入参数

| 参数 | 作用 |
|---|---|
| `--target PATH` | 单工作区归档改到新路径 |
| `--map OLD=NEW` | 路径映射，可重复 |
| `--as-title T` | 改标题（仅单工作区归档） |
| `--merge auto\|new\|skip` | 目标路径已有工作区时：`auto` 并入（默认）、`new` 视为冲突、`skip` 跳过 |
| `--restore-files` | 归档含文件树时落地（不覆盖已有文件，除非 `--force`） |
| `--with-cache` | 连投影缓存一起恢复 |
| `--no-flags` | 不导入归档/置顶标记 |
| `--keep-history-text` | 换路径时只改日志头部 cwd，历史文本原样保留 |
| `--force` | 冲突时备份后覆盖；摘要校验失败也继续 |
| `--dry-run` | 只出计划 |

---

## 导入时到底发生了什么

1. 解包到临时目录，**逐文件校验 sha256**（`manifest.json` 里记着）；
2. 读目标注册表，先算全量计划：新建哪几个工作区、每个会话落到哪个 projectKey 目录、有没有冲突；
3. 有冲突且没 `--force` → **在建任何东西之前中止**，不留半截状态；
4. 按**每个会话日志头部的真实 cwd** 计算落盘目录；目标路径与 cwd 不同时，复制后逐帧
   改写头部 cwd 并复核（`--keep-history-text` 时只改头部）；
5. 合并附件对象（按 sha256 文件名，已存在就跳过）；投影缓存里的 `identity.cwd` 同步修正；
6. 补齐缺失的 `agent preset`（已存在则保留本机版本，不覆盖），否则恢复会话组不出 agent；
7. 注册表写入前备份 `workspace.json.bak.<时间戳>`，tmp 文件 + `os.replace` 原子替换；
8. 想落地项目文件得显式加 `--restore-files`。

会话目录名 `--root-Test--` 由路径编码得到（`/`→`-`，非 ASCII→`~XXXX`，与 DSH 内部
`projectKey` 完全一致），所以 `--map` 改了路径之后，会话会落到新的 `--...--` 目录下，
不会和旧目录串味。

## 会用到的坑

- **服务在跑时导入会被覆盖**：注册表在内存里有一份，重启才会重新读。`workspace.sh import`
  检测到受管实例（默认 `~/dsh-home`）在监听就拒绝执行；确实要覆盖就 `--force`，导入后立刻
  `~/dshctl.sh restart`。看门狗每分钟会把服务拉起来，必要时先 `crontab -e` 注释掉那行。
- **换路径必须改写会话日志头部**：每条会话日志的第一帧是 header，里面记着 `identity.cwd`；
  DSH 打开时会校验「cwd 推出的目录」与文件实际所在目录一致，不一致直接报
  `corrupt session log` 并让整个工作区注册失败。所以 `--map` / `--target` 会逐帧解压、
  改 cwd、按相同帧结构重新压缩（`scripts/session-log.mjs`，用 DSH 同款 node zstd）。
  默认连历史对话文本里的旧路径一起换；想保留历史原文用 `--keep-history-text`（只改头部）。
- **不换路径就不动会话内容**：`export` / `import` 默认逐字节等比搬运（sha256 校验）。
- **投影缓存只是缓存**：不带 `--with-cache` 也没问题，打开会话时按需重建，只是首屏稍慢。
- **附件是全量搬的**：对象按 sha256 命名，没有「哪个附件属于哪个会话」的索引，
  所以拿不到按会话过滤的粒度；体积大就 `--no-attachments`。
- **跨版本**：`manifest.json` 里记着格式版本与 DSH 版本。`formatVersion` 不匹配会警告后继续；
  会话日志格式（`session.v4`）跨大版本能不能读，取决于 DSH 自己的兼容层。

## 归档结构

```
manifest.json                              清单：格式版本、来源、每个文件的 sha256
payload/storages/workspace.json            工作区登记子集（只含被导出的工作区）
payload/sessions/<projectKey>/session-*/   会话日志（不含 session.lock）
payload/attachments/v1/objects/**          附件对象（可选）
payload/agent-presets/<name>/**            会话引用的 agent preset（--no-presets 关闭）
payload/storages/session_projcache/        投影缓存（--with-cache）
payload/files/<workspaceId>/**             工作区文件树（--with-files）
```

## 记忆完整性是怎么验的

导出即快照，导入即回放。可复现的检查顺序：

```bash
# 1) 归档自校验：每个文件的 sha256 与 manifest 对齐
bash scripts/workspace.sh inspect 包.tar.gz --verify

# 2) 事件流比对：解压两侧日志，逐事件比 sha256、事件数、类型分布
#    （本仓库的验证脚本思路：session-log.mjs 的帧扫描 + zstd 解压）
node scripts/session-log.mjs cwd 目标home/sessions/*/session-*/session.v4.jsonl.zstd

# 3) DSH 侧回放（最强）：在导入的 home 上让 DSH 自己恢复会话并复述
cp .credentials.yaml 目标home/            # 密钥不进包，需自己带
cd <会话的 cwd>
DSH_HOME=目标home dsh --profile headless --patch provider.yml \
  --session-id session-xxxx "只凭上下文复述我们做过什么"
```

实测记录（本机 12 个会话 / 5006 事件 / 759 条消息）：导入后每个会话的事件流 sha256
与源机逐字节相同，附件对象 sha256 集合相同，`--map` 改写后头部 `cwd` 全部复核一致；
把导入副本的 header 去掉 `agentPreset`（只是为了让 headless 采纳，见下）后跑真实
模型调用，模型复述出了归档会话里的具体项目、主机、任务号和排障过程，且事件确实追加到
**导入的副本**（文件从 207KB 长到 225KB）。

> headless 的 `--session-id` 只采纳没有 `agentPreset` 的会话（`dsh-headless` 里
> `assertAdoptable` 的硬限制），所以第 3 步测会话回放时用
> `node scripts/session-log.mjs clear-preset <file>` 处理副本——**只用于测试**，
> 正常导入不要动 header。

## 孤儿会话

DSH 只在**首次初始化**（`workspace.json` 里 `initialized: false`）时按 cwd 自动接管
磁盘上的会话；之后手工放进 `sessions/` 或登记项被删的会话会变成「有文件、没工作区」的
孤儿，界面里看不到。`export --all` 会把它们按各自 header 的 cwd 分组成合成工作区
（manifest 标 `"synthetic": true`）一起带走；`list` 会提示孤儿数量。

## 不入包的东西

| 内容 | 原因 |
|---|---|
| `.credentials.yaml` | 模型 key / 登录凭证，属于本机密钥，不随工作区走 |
| `profiles/`、`prompt-inject.md`、`.env` | 宿主配置与注入，属于安装侧（`install.sh` / purge） |
| `session_projcache` | 纯派生缓存，DSH 打开会话时按需重建（`--with-cache` 可带） |

## 依赖

- `python3`（`install.sh` 本来就要求）+ `node`（DSH 自己要求 ≥ 24，`node:zlib` 自带 zstd）。
- 换路径（`--map` / `--target`）时才用得上 node；同路径搬运不碰会话内容，不需要改写。
- `--restore-files` 需要目标目录可写；目标目录不存在会直接创建。

## 验收

`~/dshctl.sh verify` 多了一节「工作区」，会报告工具是否就位、注册表里有几个工作区、
`sessions/` 下有几个会话目录。
