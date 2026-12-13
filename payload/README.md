# payload/ 里放什么

`install.sh` 会把这里存在的文件铺到 `$DSH_HOME`。本目录中的个人内容均可选：缺失时脚本建立空提示词、空目录或 `{}` 默认状态；重跑时不覆盖已存在的用户内容。仓库里只带示例与说明，
**不含**个人配置（提示词注入、预设、红队技能、凭据）。想直接拿到预配置好的完整包，
去 Release 下载 `dsh-ubuntu-migrate-*.tar.gz`。

## 可选的个人配置

```
payload/
  prompt-inject.md              # 系统提示词注入，原样复制到 $DSH_HOME/prompt-inject.md
  cordis.patch.yml              # profile 补丁层（仓库已带一份 web 语义的默认值）
  agent-presets/                # 助手预设，复制到 $DSH_HOME/.agent-presets/
    <name>/agent.cordis.yml
    <name>/preset.yml
  redteam/                      # 复制到 $DSH_HOME/redteam/
    config.json
    setup.sh
    skills/*.md
  qwen-studio/
    state/runtime-config.json   # lora 目录等；路径会在第 7 段被改写
```

## 从 Windows 便携版取这些文件

对应关系（便携版根目录 → 本包 `payload/`）：

| 便携版 | 本包 |
|---|---|
| `dsh-home/prompt-inject.md` | `payload/prompt-inject.md` |
| `dsh-home/profiles/desktop/cordis.patch.yml` | `payload/cordis.patch.yml`（需改写，见下） |
| `dsh-home/.agent-presets/` | `payload/agent-presets/` |
| `dsh-home/redteam/{config.json,setup.sh,skills}` | `payload/redteam/` |
| `dsh-home/qwen-studio/state/runtime-config.json` | `payload/qwen-studio/state/` |

**不要带**：`dsh-runtimes/`、`node_modules/`、`sessions/`、`storages/`、`attachments/`、
`*.dshpurge.bak`、`dsh-purge-community/backups/`。

## cordis.patch.yml 从 desktop 改到 web 的两处

1. 删掉 `ui-settings-account` 的桌面引导字段（`version` / `step` / `usage` / `purpose` /
   `process` / `completion`），那是 Electron 壳初始化用的；
2. `qwen-studio.pythonPath` 留空（Linux 上按需填 venv 里的 python）。

其余（provider、权限预设、`agent-preset-registry`、市场索引）可以原样保留。

## 敏感信息

- **凭据**：不要把 `.credentials.yaml` 放进 `payload/`。模型 key 用两种方式给：
  界面「设置 → 模型」里填，或写进 `$DSH_HOME/.env`（安装脚本会自动建，权限 600）。
- **API 网关**：`cordis.patch.yml` 里 `llm-pi-ai.providers.*.baseURL` 与 `apiKeyEnv` 是你自己的，
  开源/分享前请确认可以公开。
- **红队配置**：`redteam/config.json` 里可能含 FOFA key、VPS 主机信息，分享前清空。