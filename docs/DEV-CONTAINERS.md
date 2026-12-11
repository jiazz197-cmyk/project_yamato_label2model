# 开发容器日常管理指南

> 面向日常开发操作：启动/停止、改代码后如何生效、日志与排障、数据管理。技术原理（构建阶段、缓存键、HMR 链路细节）看 [CONTAINER.md](CONTAINER.md)；生产部署看 [DEPLOY.md](DEPLOY.md)。
>
> 所有命令在**宿主机仓库根目录**执行；`docker compose` 可用 `make` 等价命令替代（见文末速查表）。

## 1. 日常启动与停止

| 场景 | 命令 |
|---|---|
| 启动默认开发栈（6 服务） | `make dev-up` |
| 首次启动 / 依赖变更后 | `make dev-up-build`（构建 + 启动） |
| 停止全部服务（**保留数据**） | `make dev-down` |
| 停止并删除命名卷（**不可恢复**） | `make dev-down-clean` |
| 只启动训练侧车（ml-api + ml-worker） | `make ml-up` |
| 只停止训练侧车（默认栈不受影响） | `make ml-down` |

默认 6 服务：`postgres`、`redis`、`minio`、`app`、`web`、`worker`；ml profile 再加 `ml-api`、`ml-worker` 共 8 个。

**启动后确认就绪**：`make dev-ps`，预期全部 `healthy`。注意两个慢启动：

- `web` 首次启动需编译前端，健康检查等待最长约 5 分钟；
- `app` 首次启动执行数据库迁移，约 1–2 分钟；
- `worker` / `ml-worker` 要等各自上游 healthy 才启动，属正常顺序。

## 2. 改代码后如何生效

**核心规则：源码全部通过 bind mount 进容器，改代码即时生效；只有"烘焙进镜像的东西"变了才需要重建。**

| 你改了什么 | 是否重建 | 怎么生效 |
|---|---|---|
| `label_studio/` Python 源码 | 否 | `app` 的 runserver 自动重载 |
| `web/apps`、`web/libs`、`web/tools`、`web/scripts` 前端源码 | 否 | webpack HMR 自动编译 |
| `services/` 下 ml-api 源码 | 否 | `ml-api` 的 `uvicorn --reload` 自动重载 |
| `services/ml_api/migrations/`（Alembic 迁移） | 否 | **重启 ml-api**（`make ml-down && make ml-up`），启动时自动引导 |
| `services/ml_api/jobs.py` 等 worker 代码 | 否 | **重启 ml-worker**（worker 不热重载） |
| `pyproject.toml` / `poetry.lock` | **是** | `make poetry-lock`（如改依赖）→ `make dev-rebuild`，ml 镜像要 `make ml-rebuild` |
| `web/package.json` / `yarn.lock` | **是** | 先更新 lock（见 CONTAINER.md），`make dev-rebuild` |
| `web/webpack.config.js`、`nx.json`、`tsconfig*` | **是** | `docker compose build web`（配置不挂载，在镜像里） |
| `Dockerfile`、`docker/*.sh` 启动脚本 | **是** | `make dev-rebuild` + `make ml-rebuild` |
| `services/requirements-ml.txt`、torch 版本/索引 | **是** | `make ml-rebuild` |
| `docker-compose.yml`、`.env` 运行时变量 | 否 | `docker compose up -d` 重建容器即可 |

## 3. 日志与进入容器

```bash
make dev-logs          # 全部服务
make web-logs          # 前端 webpack
make worker-logs       # LS worker
make ml-logs           # ml-api + ml-worker
make workers-logs      # 两个 worker 一起看
make dev-shell         # 进入 app 容器 bash（可跑 manage.py / pytest）
```

## 4. 数据管理（开发栈）

| 数据 | 位置 | `make dev-down` 后 | `dev-down-clean`（down -v）后 |
|---|---|---|---|
| PostgreSQL | 命名卷 `pgdata` | 保留 | **删除** |
| MinIO 对象 | 命名卷 `miniodata` | 保留 | **删除** |
| Redis | 命名卷 `redisdata` | 保留 | **删除** |
| app 运行数据 | 命名卷 `appdata` | 保留 | **删除** |
| 基模/训练产物 | 宿主机 `./models`（bind mount） | 保留 | **保留**（不受 down -v 影响） |

- 改过 `POSTGRES_*` / `MINIO_ROOT_*` 凭据后再启动会连不上旧卷（卷内凭据不自动更新）；开发环境直接 `dev-down-clean` 重建。
- 训练中断（停栈/重启 ml-worker）后，遗留 `Running` 任务由 ml-api 启动对账置 `Failed`，需重跑。

## 5. 常见排障

| 症状 | 处理 |
|---|---|
| 页面打开但样式/脚本 404 | 确认 `web` 服务 healthy；浏览器资源应来自 `http://localhost:8010/react-app/`；`docker compose logs web` 看编译错误 |
| HMR 不生效 | 改的是 `webpack.config.js`/`tsconfig` 等未挂载文件 → 重建 `web`；或 `FRONTEND_HOSTNAME` 与浏览器地址不匹配（远程访问时改 `.env`） |
| 远程访问 8080/8010 不通 | 端口只绑 `127.0.0.1`；用 VS Code Ports / SSH 转发；局域网直连需同时改 compose 绑定地址与 `.env` 的 `HOST`/`FRONTEND_HOSTNAME` |
| 按 IP/域名访问 400 | 开发栈 `ALLOWED_HOSTS` 已含 `localhost,127.0.0.1,app`；改了访问方式就在 `.env` 补 `ALLOWED_HOSTS` |
| 命令行创建的管理员登录提示无组织 | `make docker-admin-org EMAIL=<邮箱>` 补组织 |
| ml-api 访问不到 | 默认不启动；`make ml-up`；确认 NVIDIA Container Toolkit（`ml-worker` 需 `gpus: all`） |
| 磁盘占用高 | `docker image prune`、`docker builder prune`；镜像体积量级见 CONTAINER.md §2.4 |
| 端口被占用 | `.env` 改 `APP_PORT`/`WEB_PORT`/`MINIO_PORT` 等后 `docker compose up -d` |
| 完全重置开发环境 | `make dev-down-clean`（清卷）→ `rm -rf models/trained`（可选清产物）→ `make dev-up-build` |

## 6. 命令速查表

| make target | 等价 docker compose |
|---|---|
| `dev-up` / `dev-up-build` | `up -d` / `up -d --build` |
| `dev-down` / `dev-down-clean` | `--profile ml down` / `--profile ml down -v` |
| `dev-ps` / `dev-logs` | `ps` / `logs -f` |
| `dev-rebuild` | `build app web` |
| `dev-shell` | `exec app bash` |
| `ml-up` / `ml-down` | `--profile ml up -d --build` / `stop ml-api ml-worker` |
| `ml-logs` / `ml-rebuild` | `--profile ml logs -f ml-api ml-worker` / `--profile ml build` |
| `docker-test` | ml 镜像内跑 `services/tests`（84 项） |
| `docker-test-gateway` | app 内跑 Django 网关测试（11 项） |
| `docker-migrate-dev` / `docker-makemigrations-dev` | app 内 `migrate` / `makemigrations` |
| `docker-createsuperuser` + `docker-admin-org` | 建超管 + 补组织 |
| `docker-shell` | app 内 Django `shell_plus` |
| `poetry-lock` | poetry-tools 镜像生成 `poetry.lock` |
