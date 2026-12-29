<h1 align="center">ScriptHub</h1>

<p align="center"><strong>在一台 Linux 服务器上，用同一个菜单安装、查看和备份 AI 服务。</strong></p>

<p align="center"><img src="https://img.shields.io/badge/Shell-Bash-27765D?style=flat-square" alt="Shell Bash"> <img src="https://img.shields.io/badge/Docker-Compose-246ADB?style=flat-square" alt="Docker Compose"> <img src="https://img.shields.io/badge/License-MIT-5650AF?style=flat-square" alt="License MIT"></p>

<p align="center"><a href="#快速开始">快速开始</a> &nbsp;·&nbsp; <a href="#命令速查">命令速查</a> &nbsp;·&nbsp; <a href="#支持的服务">支持的服务</a> &nbsp;·&nbsp; <a href="#备份设置">备份设置</a></p>

## 快速开始

需要 Bash、curl 和 root 权限。管理容器前请确认 Docker 与 Docker Compose 已可用。首次使用建议先下载[管理脚本](AI/ai-tools-manager.sh)，查看帮助，再启动交互菜单。

```bash
curl -fL https://raw.githubusercontent.com/HsMirage/ScriptHub/main/AI/ai-tools-manager.sh -o ai-tools-manager.sh
bash ai-tools-manager.sh --help
```

核对脚本后，在同一目录用 root 权限运行。已登录 root 时可省略 `sudo`。

```bash
sudo bash ai-tools-manager.sh
```

看到服务管理菜单后，先查看服务列表。如果已有部署，核对服务目录和状态，再决定是否安装或更新。

<details>
<summary>已熟悉脚本，直接进入菜单</summary>

以下命令从主分支下载并立即执行脚本，适用于已登录 root 的 Bash 终端。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/HsMirage/ScriptHub/main/AI/ai-tools-manager.sh)
```

</details>

## 命令速查

下列示例在保存脚本的目录中运行，默认使用 root 终端。把服务名换成下表里的标识即可。

| 想做什么 | 命令 |
| --- | --- |
| 查看所有服务 | `bash ai-tools-manager.sh list` |
| 检查 AxonHub 状态 | `bash ai-tools-manager.sh status axonhub` |
| 查看 NewAPI 最近 200 行日志 | `bash ai-tools-manager.sh logs newapi 200` |
| 找回 LiteLLM 初始登录信息 | `bash ai-tools-manager.sh info litellm` |
| 备份所有已安装服务 | `bash ai-tools-manager.sh backup all` |
| 安装 Sub2API | `bash ai-tools-manager.sh install sub2api` |
| 重启单个服务 | `bash ai-tools-manager.sh restart cliproxy` |

`info` 可能显示管理员密码，请勿公开分享终端截图。`start`、`stop`、`restart`、`update` 和 `backup` 都可指定 `all`，执行前请确认影响范围。

## 支持的服务

| 服务标识 | 默认目录 | 部署提示 |
| --- | --- | --- |
| `newapi` | `/opt/newapi` | 可选择更新后构建前端 |
| `axonhub` | `/opt/axonhub` | 请求和用量日志默认保留 30 天 |
| `cliproxy` | `/opt/cliproxy` | 备份涉及配置、授权文件和日志 |
| `sub2api` | `/opt/sub2api` | 独立 PostgreSQL 与 Redis，自动选取空闲端口 |
| `9router` | `/opt/9router` | 备份包含用量、日志和环境文件 |
| `metapi` | `/root/metapi` | 需要提供自建镜像地址 |
| `litellm` | `/opt/litellm` | 默认使用共享 PostgreSQL，安装时生成管理员密码 |
| `postgres` | `/opt/postgres` | 为多个服务提供共享数据库 |

> [!CAUTION]
> 卸载共享 PostgreSQL 时，如果选择删除数据目录，依赖它的 NewAPI、AxonHub、LiteLLM 等服务会一起丢失数据库。请先核对脚本列出的受影响服务，确认备份可恢复。

## 备份设置

备份默认写入 `/var/backups`，每个服务保留最近 5 份。目录权限为 `700`，归档为 `600`。更新、重启或卸载前，请确认归档包含所需数据库和配置。AxonHub 请求明细可能很大，完整备份前先检查可用空间。

- **保留份数**　用 `BACKUP_KEEP` 调整。设为 `0` 会停止自动清理旧备份。
- **定时任务**　`-y` / `--yes` 只确认普通提示。`--force` 允许非交互删除数据，日常任务不要默认加上。
- **日志清理**　AxonHub 安装、更新、启动或重启成功后会启用清理，每天北京时间 10:00 执行。保留天数须为正整数。

<details>
<summary>环境变量及默认值</summary>

| 变量 | 说明 |
| --- | --- |
| `PG_USER` / `PG_PASSWORD` | 共享 PostgreSQL 凭据，优先于 `/etc/server-manager-pg.conf` |
| `PG_CONTAINER_NAME` | 共享 PostgreSQL 容器名，默认 `shared-postgres` |
| `PG_NETWORK` | 共享 PostgreSQL 网络名，默认 `postgres_default` |
| `AXONHUB_RETENTION_DAYS` | AxonHub 日志保留天数，默认 30 |
| `BACKUP_BASE` | 备份目录，默认 `/var/backups` |
| `BACKUP_KEEP` | 每个服务保留的备份份数，默认 5，`0` 表示不清理 |
| `SUB2API_PORT` | Sub2API 端口，默认自动挑选 8080-8999 空闲端口 |
| `METAPI_IMAGE` | MetaPI 自建镜像地址 |
| `NEWAPI_BUILD_FRONTEND` | 设为 `1` 时更新 NewAPI 后自动构建前端；默认只在交互确认时构建 |
| `SERVER_MANAGER_CONF` | 自定义服务定义文件，默认 `/opt/server-manager.conf` |
| `NO_COLOR` | 设置任意值可禁用彩色输出 |

</details>

<details>
<summary>自定义服务列表与文件权限</summary>

默认从 `/opt/server-manager.conf` 读取自定义服务。每行用 `name|dir|display|backup_items` 定义一项，`#` 后为注释。自定义列表会覆盖内置列表，缺少 `backup_items` 的服务不能使用备份功能。

包含数据库密码的 `docker-compose.yml`、`config.yml` 和 `.env` 按 `600` 权限生成。

</details>

---

[查看管理脚本](AI/ai-tools-manager.sh) · [MIT 许可](LICENSE)
