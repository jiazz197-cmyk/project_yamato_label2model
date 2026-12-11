# ===========================================================================
# label2model 开发命令
#
# 容器化开发（推荐，只依赖 Docker/Compose）：
#   make dev-up          启动默认开发栈（6 个服务，含 LS worker）
#   make dev-up-build    首次或改依赖后构建并启动
#   make dev-rebuild     只重建依赖镜像（改 pyproject/poetry.lock/Dockerfile 后）
#   make ml-up           启用训练/推理侧车（ml-api + ml-worker）
#   make dev-logs / web-logs / worker-logs / ml-logs / workers-logs
#
# 单机私有化生产（详见 doc/DEPLOY.md）：
#   make prod-build      构建带版本 tag 的 app/ml 镜像
#   make prod-release    组装离线交付 bundle（dist/release-<tag>/）
#   make prod-up         启动生产栈（.env.prod 必填）
#   make prod-admin      非交互创建管理员
#   make prod-backup / prod-restore
#
# VS Code：安装 Dev Containers 扩展后打开本目录，执行
#   Dev Containers: Reopen in Container
#
# 本地开发（备选，需要 Python 3.12 + Poetry + Node/Yarn）
# ===========================================================================

.DEFAULT_GOAL := dev-up

.PHONY: dev-up dev-up-build dev-down dev-down-clean dev-ps dev-logs dev-rebuild \
        web-logs worker-logs workers-logs dev-shell ml-up ml-down ml-logs ml-rebuild env-setup \
        poetry-lock \
        prod-build prod-release prod-up prod-up-ml prod-down prod-down-clean prod-ps prod-logs \
        prod-admin prod-backup prod-restore prod-config \
        docker-build docker-up docker-up-build docker-down docker-down-clean \
        docker-ps docker-logs docker-config docker-build-ml docker-up-ml \
        docker-ps-ml docker-logs-ml docker-migrate-dev docker-makemigrations-dev \
        docker-collectstatic-dev docker-createsuperuser docker-admin-org docker-shell \
        docker-test docker-test-gateway run-dev migrate-dev makemigrations-dev shell-dev \
        frontend-install frontend-setup frontend-dev frontend-watch frontend-build \
        frontend-storybook-serve test update-urls fmt fmt-all fmt-check fmt-check-all \
        configure-hooks generate-swagger

# ---------------------------------------------------------------------------
# 容器化开发（推荐）
# ---------------------------------------------------------------------------
dev-up:
	docker compose up -d

dev-up-build:
	docker compose up -d --build

dev-down:
	docker compose --profile ml down

dev-down-clean:
	docker compose --profile ml down -v

dev-ps:
	docker compose ps

dev-logs:
	docker compose logs -f --tail=100

web-logs:
	docker compose logs -f --tail=100 web

# Label Studio 异步任务 worker（导入/导出/迁移回填）
worker-logs:
	docker compose logs -f --tail=100 worker

# 同时看 LS worker 与训练 worker
workers-logs:
	docker compose logs -f --tail=100 worker ml-worker

# 只有依赖清单 / Dockerfile 变化时才需要执行
dev-rebuild:
	docker compose build app web

dev-shell:
	docker compose exec app bash

# ---------------------------------------------------------------------------
# 训练/推理侧车（ml profile）
# ---------------------------------------------------------------------------
ml-up:
	docker compose --profile ml up -d --build

ml-down:
	docker compose --profile ml stop ml-api ml-worker

ml-logs:
	docker compose --profile ml logs -f --tail=100 ml-api ml-worker

ml-rebuild:
	docker compose --profile ml build

# 用独立 poetry-tools 镜像生成/更新 poetry.lock（runtime 不再安装 Poetry）
poetry-lock:
	docker build --network=host --target poetry-tools -t yamato/label-studio-poetry:dev .
	docker run --rm -u "$$(id -u):$$(id -g)" -e HOME=/tmp \
		-v "$$PWD":/label-studio -w /label-studio \
		yamato/label-studio-poetry:dev lock

# ---------------------------------------------------------------------------
# 单机私有化生产（infra-3；详见 doc/DEPLOY.md）
# 所有 prod target 固定 --env-file .env.prod：不带该参数时会静默读到 dev 的 .env
# ---------------------------------------------------------------------------
IMAGE_TAG ?= $(shell git describe --tags --always 2>/dev/null || git rev-parse --short HEAD)
PROD_COMPOSE := docker compose -f docker-compose.prod.yml --env-file .env.prod

prod-build:
	docker build --network=host --target app -t yamato/label-studio-app:$(IMAGE_TAG) .
	docker build --network=host --target ml -t yamato/label-studio-ml:$(IMAGE_TAG) .

# 离线交付 bundle：五个镜像（app/ml 共享基础层；postgres/redis/minio 第三方镜像必须随包）
prod-release:
	@test -f .env.prod || { echo "错误：缺少 .env.prod（镜像清单核对需要它）"; exit 1; }
	@mkdir -p dist/release-$(IMAGE_TAG)
	docker save \
		yamato/label-studio-app:$(IMAGE_TAG) \
		yamato/label-studio-ml:$(IMAGE_TAG) \
		postgres:16.15-alpine \
		redis:7.4.12-alpine \
		pgsty/minio:RELEASE.2026-08-04T00-00-00Z \
		-o dist/release-$(IMAGE_TAG)/images-$(IMAGE_TAG).tar
	cp docker-compose.prod.yml dist/release-$(IMAGE_TAG)/
	cp .env.prod.example dist/release-$(IMAGE_TAG)/
	cp doc/DEPLOY.md dist/release-$(IMAGE_TAG)/ 2>/dev/null || echo "警告：DEPLOY.md 不存在，跳过"
	cp docker/prod-backup.sh docker/prod-restore.sh dist/release-$(IMAGE_TAG)/
	@cd dist/release-$(IMAGE_TAG) && sha256sum images-$(IMAGE_TAG).tar docker-compose.prod.yml \
		.env.prod.example DEPLOY.md prod-backup.sh prod-restore.sh > SHA256SUMS 2>/dev/null || \
		cd dist/release-$(IMAGE_TAG) && sha256sum * > SHA256SUMS
	@echo "bundle 就绪：dist/release-$(IMAGE_TAG)/"
	@echo "镜像清单核对（应与上列五个一致）："
	@$(PROD_COMPOSE) config --images

prod-up:
	$(PROD_COMPOSE) up -d

# 训练/推理侧车（需 GPU + NVIDIA Container Toolkit）
prod-up-ml:
	$(PROD_COMPOSE) --profile ml up -d

prod-down:
	$(PROD_COMPOSE) --profile ml down

# 危险：连数据卷一起删除
prod-down-clean:
	$(PROD_COMPOSE) --profile ml down -v

prod-ps:
	$(PROD_COMPOSE) --profile ml ps

prod-logs:
	$(PROD_COMPOSE) logs -f --tail=100

prod-config:
	$(PROD_COMPOSE) config

# 非交互创建管理员：需先 export DJANGO_SUPERUSER_EMAIL / DJANGO_SUPERUSER_PASSWORD
prod-admin:
	@test -n "$$DJANGO_SUPERUSER_EMAIL" || { echo "用法：DJANGO_SUPERUSER_EMAIL=... DJANGO_SUPERUSER_PASSWORD=... make prod-admin"; exit 1; }
	$(PROD_COMPOSE) exec -T app python label_studio/manage.py createsuperuser --noinput
	$(PROD_COMPOSE) exec -T app python docker/ensure_admin_org.py $$DJANGO_SUPERUSER_EMAIL

prod-backup:
	docker/prod-backup.sh

prod-restore:
	docker/prod-restore.sh $(BACKUP)

# ---------------------------------------------------------------------------
# 兼容旧命令名
# ---------------------------------------------------------------------------
docker-build: dev-rebuild
docker-up: dev-up
docker-up-build: dev-up-build
docker-down: dev-down
docker-down-clean: dev-down-clean
docker-ps: dev-ps
docker-logs: dev-logs
docker-config:
	docker compose config -q
docker-build-ml: ml-rebuild
docker-up-ml: ml-up
docker-ps-ml:
	docker compose --profile ml ps
docker-logs-ml:
	docker compose --profile ml logs -f --tail=100

docker-migrate-dev:
	docker compose exec app python label_studio/manage.py migrate

docker-makemigrations-dev:
	docker compose exec app python label_studio/manage.py makemigrations

docker-collectstatic-dev:
	docker compose exec app python label_studio/manage.py collectstatic --noinput --no-default-ignore

docker-createsuperuser:
	docker compose exec app python label_studio/manage.py createsuperuser
	@echo "提示：命令行创建的超管还没有组织，请执行 make docker-admin-org EMAIL=<邮箱>"

docker-admin-org:
	docker compose exec app python docker/ensure_admin_org.py $(EMAIL)

docker-shell:
	docker compose exec app python label_studio/manage.py shell_plus

# 训练域（FastAPI ml-api）测试：SQLAlchemy + TestClient，跑在 ml 镜像里
docker-test:
	docker compose --profile ml run --rm ml-api bash -lc "cd /label-studio && pytest -c services/pytest.ini -v services/tests"

# Django 侧仅剩 /api/training/ 网关，测试转发/鉴权/状态码映射
docker-test-gateway:
	docker compose exec app bash -lc "cd label_studio && DJANGO_DB=sqlite pytest --import-mode=importlib -c pytest.ini -v -m 'not integration_tests' tests/test_training_proxy.py"

env-setup:
	@if [ ! -f .env ]; then cp .env.example .env && echo "已生成 .env（可选，compose 有内置开发默认值）"; fi

# ---------------------------------------------------------------------------
# 本地 Poetry 开发（备选）
# ---------------------------------------------------------------------------
run-dev:
	DJANGO_DB=sqlite LOG_DIR=tmp DEBUG=true LOG_LEVEL=DEBUG DJANGO_SETTINGS_MODULE=core.settings.label_studio poetry run python label_studio/manage.py runserver

migrate-dev:
	DJANGO_DB=sqlite LOG_DIR=tmp DEBUG=true LOG_LEVEL=DEBUG DJANGO_SETTINGS_MODULE=core.settings.label_studio poetry run python label_studio/manage.py migrate

makemigrations-dev:
	DJANGO_DB=sqlite LOG_DIR=tmp DEBUG=true LOG_LEVEL=DEBUG DJANGO_SETTINGS_MODULE=core.settings.label_studio poetry run python label_studio/manage.py makemigrations

shell-dev:
	DJANGO_DB=sqlite LOG_DIR=tmp DEBUG=true LOG_LEVEL=DEBUG DJANGO_SETTINGS_MODULE=core.settings.label_studio poetry run python label_studio/manage.py shell_plus

# ---------------------------------------------------------------------------
# 前端本地命令（容器内开发不需要；web 服务已提供 HMR）
# ---------------------------------------------------------------------------
frontend-install:
	cd web && yarn install --frozen-lockfile

frontend-setup: frontend-install

frontend-dev:
	cd web && yarn run dev

frontend-watch:
	cd web && yarn run watch

frontend-build: frontend-setup
	cd web && yarn run build

frontend-storybook-serve: frontend-setup
	cd web && yarn run ui:serve

# ---------------------------------------------------------------------------
# 测试与维护
# ---------------------------------------------------------------------------
test:
	cd label_studio && DJANGO_DB=sqlite pytest -v -m "not integration_tests"

update-urls:
	DJANGO_DB=sqlite LOG_DIR=tmp DEBUG=true LOG_LEVEL=DEBUG DJANGO_SETTINGS_MODULE=core.settings.label_studio poetry run python label_studio/manage.py show_urls --format pretty-json > ./label_studio/core/all_urls.json

fmt:
	pre-commit run --config .pre-commit-dev.yaml --hook-stage manual

fmt-all:
	pre-commit run --config .pre-commit-dev.yaml --hook-stage manual --all-files

fmt-check:
	pre-commit run --hook-stage pre-push

fmt-check-all:
	pre-commit run --hook-stage pre-push --all-files

configure-hooks:
	pre-commit install --hook-type pre-push

generate-swagger:
	DJANGO_DB=sqlite LOG_DIR=tmp DEBUG=true LOG_LEVEL=DEBUG DJANGO_SETTINGS_MODULE=core.settings.label_studio poetry run python label_studio/manage.py generate_swagger swagger.json
