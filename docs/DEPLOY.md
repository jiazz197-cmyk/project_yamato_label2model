# 单机私有化生产部署（infra-3）

本文档描述把 label2model 部署到一台**离线/内网服务器**的完整流程：镜像离线导入、生产栈启动、管理员初始化、升级/回滚、备份/恢复与故障排查。开发环境请看 [CONTAINER.md](CONTAINER.md)。

## 架构概览

| 服务 | 镜像 | 说明 |
|---|---|---|
| app | `yamato/label-studio-app` | Django + gunicorn（8080，唯一对外端口） |
| worker | `yamato/label-studio-app` | LS RQ worker（critical/high/default/low） |
| postgres | `postgres:16.15-alpine` | 仅内网 |
| redis | `redis:7.4.12-alpine` | AOF；仅内网 |
| minio | `pgsty/minio` | 对象存储；仅内网 |
| ml-api（可选） | `yamato/label-studio-ml` | FastAPI 训练/推理编排（ml profile） |
| ml-worker（可选） | `yamato/label-studio-ml` | 训练 RQ worker（ml profile，需 GPU） |

无 nginx/TLS：gunicorn 直接监听 8080；静态文件由 Django serve 视图直出（构建期已烘入 `web/dist` 与 collectstatic 产物），不依赖 8010。数据全部走 named volume（卷名带 `yamato-label-studio-prod_` 前缀，与 dev 栈天然隔离）。

## 1. 前置条件

- Linux 服务器 + Docker Engine + Docker Compose v2 插件（`docker compose version` 可用）。
- **磁盘余量约 25 GB**：镜像 tar 约 11 GB，load 后再占一份，加上数据卷增长余量。
- GPU 机器需 NVIDIA driver + **NVIDIA Container Toolkit**（`docker run --rm --gpus all nvidia/cuda:12.4.0-base-ubuntu22.04 nvidia-smi` 有输出即可）。
- 构建机（可联网）：Docker + 本仓库源码，用于 `make prod-release` 生成离线 bundle。

## 2. 准备 `.env.prod`

```bash
cp .env.prod.example .env.prod
# 生成 SECRET_KEY
python3 -c "import secrets; print(secrets.token_urlsafe(50))"   # 填入 SECRET_KEY
```

逐项填写【必填】变量（不填时 `docker compose` 会拒绝启动并给出明确错误）：

| 变量 | 说明 |
|---|---|
| `IMAGE_TAG` | bundle 版本（release 目录名里的 tag） |
| `SECRET_KEY` | Django 会话签名密钥，随机长字符串 |
| `POSTGRES_PASSWORD` | 数据库密码 |
| `MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD` | 对象存储凭据 |
| `ML_API_INTERNAL_TOKEN` | Django 网关 → ml-api 内部 token |
| `HOST` | 浏览器实际访问地址，如 `http://192.168.1.10:8080` |
| `ALLOWED_HOSTS` | Host 校验白名单（IP/域名，逗号分隔，不含端口） |

> **常见事故：按 IP 访问返回 400 Bad Request** —— `ALLOWED_HOSTS` 没包含实际访问用的 IP/域名。`HOST` 决定页面内资源链接，`ALLOWED_HOSTS` 决定 Host 头校验，两者都要与实际访问地址一致。

`GUNICORN_WORKERS`（默认 2）、`LS_WORKER_CONCURRENCY`（默认 16）按机器配置调整。

## 3. 导入镜像（目标机离线）

release bundle 目录结构：

```
release-<tag>/
  images-<tag>.tar      # 五个镜像（app / ml / postgres / redis / minio）
  docker-compose.prod.yml
  .env.prod.example
  DEPLOY.md
  prod-backup.sh
  prod-restore.sh
  SHA256SUMS
```

```bash
sha256sum -c SHA256SUMS        # 可选：校验完整性
docker load -i images-<tag>.tar
```

bundle 内含 `docker-compose.prod.yml` 与备份脚本；`.env.prod` 不在包内，需要按上一节在目标机生成。

## 4. 启动

```bash
# 默认 5 服务（标注完整、训练不可用）
docker compose -f docker-compose.prod.yml --env-file .env.prod up -d

# GPU 机器：加 ml profile 共 7 服务
docker compose -f docker-compose.prod.yml --env-file .env.prod --profile ml up -d

# 观察就绪状态（全部 healthy 通常需 2-5 分钟，首启含数据库迁移）
docker compose -f docker-compose.prod.yml --env-file .env.prod --profile ml ps
```

> 也可以直接用 Makefile（内部固定 `--env-file .env.prod`，避免误读 dev 的 `.env`）：`make prod-up` / `make prod-up-ml` / `make prod-ps` / `make prod-logs`。

**CPU-only 训练镜像构建**（无 GPU 但要训练能力，构建机上执行）：

```bash
# 沿用 .env 的构建参数机制：TORCH_INDEX_URL 指官方 CPU 源
TORCH_INDEX_URL=https://download.pytorch.org/whl/cpu REQUIRE_CUDA=0 \
  docker build --target ml -t yamato/label-studio-ml:<tag> .
```

CPU 镜像下 `ml-worker` 需要去掉 `gpus: all`（可用 compose override 文件）并调低 `ML_WORKER_CONCURRENCY`。

## 5. 初始化管理员

```bash
export DJANGO_SUPERUSER_EMAIL=admin@example.com
export DJANGO_SUPERUSER_PASSWORD='<强密码>'
make prod-admin    # = createsuperuser --noinput + ensure_admin_org.py
```

或者不走 make（等价命令）：

```bash
docker compose -f docker-compose.prod.yml --env-file .env.prod exec -T app \
  env DJANGO_SUPERUSER_EMAIL=admin@example.com DJANGO_SUPERUSER_PASSWORD='<强密码>' \
  python label_studio/manage.py createsuperuser --noinput
docker compose -f docker-compose.prod.yml --env-file .env.prod exec -T app \
  python docker/ensure_admin_org.py admin@example.com
```

## 6. 验证清单

| 项 | 命令/操作 | 预期 |
|---|---|---|
| 健康检查 | `curl http://<HOST>/health/` | `{"status":"UP"}` |
| 登录页 | 浏览器打开 `HOST` | 登录页正常、CSS/JS 由 `/static/` 直出（无 8010 依赖） |
| 管理员登录 | 用 prod-admin 创建的账号 | 可登录、项目列表可建 |
| 404 行为 | 访问不存在的 URL | 普通 404 页（非 DEBUG 报错页） |
| 响应头 | `curl -sI http://<HOST>/user/login/` | 无 `Access-Control-Allow-Origin: *` |
| 训练队列（ml profile） | `curl -H "Authorization: Token <用户token>" http://<HOST>/api/training/queue` | JSON 正常返回 |

## 7. 升级与回滚

升级 = 停栈 → 导入新镜像 → 改 tag → 起栈：

```bash
docker compose -f docker-compose.prod.yml --env-file .env.prod --profile ml down   # 保留卷
docker load -i images-<新tag>.tar
# 编辑 .env.prod：IMAGE_TAG=<新tag>
docker compose -f docker-compose.prod.yml --env-file .env.prod --profile ml up -d
```

- **运行中的训练会失败**：ml-api 启动对账把无存活 worker 的 `Running` 置 `Failed`，需要手动重跑；LS RQ 队列里排队的导入/导出任务同样丢失。
- **不可逆数据库迁移前先备份**（`make prod-backup`），出问题用 `prod-restore` 回到升级前状态。

回滚 = 同样流程改回旧 tag（旧镜像还在机器上时不需要重新 load）。

## 8. 备份与恢复

```bash
make prod-backup                      # 输出 ./backups/<UTC时间戳>/
make prod-restore BACKUP=backups/20260101T000000Z   # 破坏性：覆盖现有数据
BACKUP_KEEP=5 make prod-backup       # 只保留最近 5 份
```

备份内容与策略：

| 件 | 方式 |
|---|---|
| PostgreSQL | 在线 `pg_dump -Fc`（dump 后才停栈） |
| MinIO / models / appdata 卷 | 全栈 stop 后冷 tar（保证对象存储一致性） |
| Redis | **不备份**：队列 broker 可重建；窗口内排队任务丢失 |

- 备份窗口内全栈停止，预计几十秒到几分钟（取决于卷大小）。
- 备份/恢复用 `postgres:16.15-alpine` one-off 容器操作卷，离线机器可用（镜像在 bundle 内）。
- 恢复后按脚本输出的验证清单核对：登录、项目列表、图片加载、训练队列。

## 9. 故障排查

| 症状 | 原因与处理 |
|---|---|
| compose 启动直接报 `required variable ... is missing` | `.env.prod` 缺必填项，按提示补齐 |
| 按 IP 访问 400 | `ALLOWED_HOSTS` 不含访问 IP；改 `.env.prod` 后 `docker compose ... up -d` 重建 app |
| 页面打开但样式/脚本 404 | 检查 `HOST` 是否与实际访问地址一致（资源链接由它生成）；确认 bundle 镜像非 dev 镜像 |
| app 反复重启 | `docker compose ... logs app` 看迁移错误；常见是 `.env.prod` 凭据与已有卷内数据不一致（换库需清卷或改回原凭据） |
| ml-worker 起不来 | 无 GPU 或未装 NVIDIA Container Toolkit；`docker info | grep -i runtime` 应含 nvidia |
| 训练任务一直 Running | `docker compose ... logs ml-api` 看对账日志；确认 ml-worker healthy |
| 备份报卷不存在 | 卷名带 `yamato-label-studio-prod_` 前缀；用 `docker volume ls` 核对，不要改成 dev 栈卷名 |
| 误读 dev `.env` | 所有命令必须带 `--env-file .env.prod`；推荐直接用 `make prod-*` |

## 10. 安全说明

- 生产默认 `DEBUG=0`、CORS 不放行、`ALLOWED_HOSTS` 仅显式配置、Sentry 关闭（空 DSN，不上传任何数据到外部）。
- `SECRET_KEY` 等敏感变量由 compose `:?` 语法强制必填；`.env.prod` 已在 `.gitignore` 中，不入库。
- 8080 是唯一对外端口；postgres/redis/minio 只在 `yamato-net` 内网可达。生产绑公网时建议再加防火墙/TLS 反代（范围外）。
