# ScriptHub

ScriptHub 用来收集和维护各类服务器脚本，目标是把常用部署、管理、备份、排障操作整理成可直接运行的脚本。

## AI 工具安装管理脚本

当前主要脚本是 `AI/ai-tools-manager.sh`，用于统一管理一组 AI 相关服务，例如 NewAPI、AxonHub、CLIProxyAPI、Sub2API、9Router、LiteLLM 和 PostgreSQL。

一键运行（进入交互式菜单）：

```bash
bash <(curl -s -L https://raw.githubusercontent.com/HsMirage/ScriptHub/main/AI/ai-tools-manager.sh)
```

如果服务器没有 `curl`，可以先安装 `curl` 后再执行。

### 命令行模式

脚本同时支持非交互调用，便于写进 cron 或运维流程：

```bash
bash ai-tools-manager.sh list                # 列出所有服务及状态
bash ai-tools-manager.sh status axonhub      # 查看单个服务状态
bash ai-tools-manager.sh info sub2api        # 查看访问地址、初始密码
bash ai-tools-manager.sh info litellm        # 查看访问地址、管理员账号和密码
bash ai-tools-manager.sh -y install axonhub  # 自动确认所有提示并安装
bash ai-tools-manager.sh restart all         # 重启全部已安装服务
bash ai-tools-manager.sh backup all          # 备份全部已安装服务
bash ai-tools-manager.sh logs newapi 200     # 查看最近 200 行日志
```

完整用法见 `bash ai-tools-manager.sh --help`。

- `-y` / `--yes`：自动确认普通提示，**不含**删除数据这类危险操作。
- `--force`：允许在非交互环境执行删除数据目录等危险操作。

### 常用环境变量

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

### 自定义服务列表

在 `/opt/server-manager.conf` 中按 `name|dir|display|backup_items` 每行一个服务即可覆盖内置列表，
`#` 之后为注释。缺少 `backup_items` 的条目仍可管理，但无法使用备份功能。

## 注意事项

- 建议使用 `root` 权限运行。
- 生产环境操作更新、重启、卸载前，请先确认已有数据库备份。
- AxonHub 请求明细可能非常大，不建议在磁盘空间不足时做完整数据库备份。
- AxonHub 安装、更新、启动或重启成功后，会自动启用请求日志和用量日志清理，默认保留 30 天、每天北京时间 10:00 执行；可通过 `AXONHUB_RETENTION_DAYS` 设置其他正整数天数。
- Sub2API 使用独立 PostgreSQL 和 Redis，安装时会自动选择空闲端口并生成管理员及数据库安全凭据。
- LiteLLM 默认接入共享 PostgreSQL，不会额外创建独立 PostgreSQL 容器；安装时会生成随机管理员密码，并在安装成功后显示，也可通过 `info litellm` 重新查看。
- MetaPI 没有公开镜像，安装时需要提供自建镜像地址（或预设 `METAPI_IMAGE`）。
- 备份默认只保留最近 5 份，可通过 `BACKUP_KEEP` 调整；备份目录和归档均为 `700/600`，仅 `root` 可读。
- 卸载共享 PostgreSQL 并选择删除数据目录时，会一并销毁 NewAPI、AxonHub、LiteLLM 等服务的数据库，脚本会先列出受影响的服务。
- 含数据库密码的 `docker-compose.yml`、`config.yml` 和 `.env` 均以 `600` 权限生成。
- 脚本会优先使用 Docker Compose 管理服务，需要服务器已安装 Docker 和 Docker Compose。

## 文件说明

- `AI/ai-tools-manager.sh`：AI 工具安装管理脚本，方便通过 GitHub Raw URL 直接运行。

## 许可

MIT License
