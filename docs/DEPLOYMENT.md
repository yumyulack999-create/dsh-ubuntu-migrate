# Ubuntu 源码部署

本文覆盖从仓库源码部署的标准流程，不要求先下载迁移器 Release 压缩包。

## 前置条件

在 Ubuntu 执行：

```bash
sudo apt update
sudo apt install -y curl tar git python3 python3-venv build-essential
git clone https://github.com/cocochill/dsh-ubuntu-migrate.git
cd dsh-ubuntu-migrate
bash install.sh --dry-run
bash install.sh
```

安装脚本缺少 Node ≥24.9 时会将官方 Node 24 安装到 `~/.local/node`，重跑时会自动将其加入 PATH。DSH 默认安装到 `~/.local`，数据放在 `~/dsh-home`。

## 插件与补丁

Purge Community 使用固定的 GitHub Release tarball，而不是 npm 上不存在的版本号。安装时会检查当前 Web 宿主是否明确报告兼容；兼容检查失败时停止，不会写宿主文件。应用补丁前会由插件创建备份。

上下文管理补丁 #18/#19 默认启用，对应重复调用提醒与工具结果修剪。启用后模型会收到更完整的工具输出，代价是上下文和 token 使用量增长更快。可以在安装前设置 `DSH_PURGE_CONTEXT_MANAGEMENT=false` 关闭。

qwen-studio 与 yaml 是附加插件。Release 包若包含对应本地 `.tgz` 会安装；源码克隆缺少它们时继续完成 Purge 和 Web 服务部署，并在验收中标记为可选项。

## 个人 payload

`payload/prompt-inject.md`、`agent-presets/`、`redteam/` 和 qwen 状态文件都可选。源码安装缺少它们时会创建空提示词、预设和技能目录，以及 `{}` 格式的 qwen 状态配置。重跑时只在目标文件缺失时创建默认值，不覆盖已有个人文件。`payload/cordis.patch.yml` 是必须的 profile 默认配置。

`.env` 在首次创建时权限为 `600`。不要把 API key 或个人凭据放进 Git 追踪的 payload 文件。

## 安装后访问

安装脚本会创建看门狗、启动服务并执行 `~/dshctl.sh verify`。Purge 插件状态和 dump-config 是必需验收项；个人 payload、qwen/yaml 插件及尚未创建的工作区是可选项。

服务默认仅监听 `127.0.0.1:3080`。在 Ubuntu 本机打开 `~/dshctl.sh token` 输出的 URL；从 Windows 或其他电脑访问时，保持客户端 SSH 隧道运行：

```bash
ssh -L 3080:127.0.0.1:3080 <Ubuntu用户名>@<Ubuntu-IP>
```

隧道建立后，在客户端浏览器打开 `~/dshctl.sh token` 输出的带 token URL。关闭 SSH 连接后隧道即停止。

## 故障定位

```bash
~/dshctl.sh status
~/dshctl.sh logs 100
~/dshctl.sh verify
~/dshctl.sh token
```

详细访问模式见 [ACCESS.md](ACCESS.md)。
