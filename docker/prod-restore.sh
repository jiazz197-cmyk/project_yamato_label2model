#!/bin/sh
# ===========================================================================
# 生产栈恢复：还原 prod-backup.sh 生成的备份目录
#
# 用法：
#   make prod-restore BACKUP=backups/20260101T000000Z
#   docker/prod-restore.sh backups/20260101T000000Z
#
# 流程：down（留卷）→ 清空并 untar 三个卷 → 单独起 postgres 恢复 dump → 起全栈。
# 恢复是破坏性操作：会覆盖现有 MinIO/models/appdata 数据与数据库内容。
# ===========================================================================
set -eu

COMPOSE_FILE="docker-compose.prod.yml"
ENV_FILE=".env.prod"
PROJECT_NAME="yamato-label-studio-prod"
POSTGRES_IMAGE="postgres:16.15-alpine"

BACKUP="${1:-${BACKUP:-}}"
if [ -z "$BACKUP" ]; then
    echo "用法: docker/prod-restore.sh <备份目录，如 backups/20260101T000000Z>" >&2
    exit 1
fi
if [ ! -f "$BACKUP/db.dump" ]; then
    echo "错误：$BACKUP 下没有 db.dump，不是有效的备份目录。" >&2
    exit 1
fi
if [ ! -f "$ENV_FILE" ]; then
    echo "错误：找不到 $ENV_FILE（生产环境变量文件）。" >&2
    exit 1
fi

COMPOSE="docker compose -f $COMPOSE_FILE --env-file $ENV_FILE"

POSTGRES_USER="$(grep -E '^POSTGRES_USER=' "$ENV_FILE" | tail -1 | cut -d= -f2-)"
POSTGRES_USER="${POSTGRES_USER:-labelstudio}"
POSTGRES_DB="$(grep -E '^POSTGRES_DB=' "$ENV_FILE" | tail -1 | cut -d= -f2-)"
POSTGRES_DB="${POSTGRES_DB:-labelstudio}"

echo "[restore] 备份目录: $BACKUP"

# 可选：校验 sha256
if command -v sha256sum >/dev/null 2>&1 && [ -f "$BACKUP/SHA256SUMS" ]; then
    echo "[restore] 校验 SHA256SUMS..."
    (cd "$BACKUP" && sha256sum -c SHA256SUMS)
fi

# 1) 停全栈（保留卷）
echo "[restore] 1/5 down（保留卷）..."
$COMPOSE --profile ml down

# 2) 恢复三个卷：清空后 untar
echo "[restore] 2/5 恢复卷..."
for vol in miniodata models appdata; do
    full_vol="${PROJECT_NAME}_${vol}"
    echo "[restore]   卷 $full_vol <- $BACKUP/$vol.tar"
    # 先清空卷再解包：两步分开跑，避免一个 shell 里 tar 覆盖自身读取路径
    docker run --rm \
        -v "${full_vol}:/volume" \
        "$POSTGRES_IMAGE" \
        sh -c "find /volume -mindepth 1 -delete"
    docker run --rm \
        -v "${full_vol}:/volume" \
        -v "$(pwd)/${BACKUP}:/backup-src:ro" \
        "$POSTGRES_IMAGE" \
        tar -C /volume -xf "/backup-src/${vol}.tar"
done

# 3) 单独起 postgres，等 healthy
echo "[restore] 3/5 启动 postgres..."
$COMPOSE up -d --wait postgres

# 4) 逻辑恢复
echo "[restore] 4/5 pg_restore（--clean --if-exists）..."
$COMPOSE exec -T postgres pg_restore \
    -U "$POSTGRES_USER" \
    --clean --if-exists \
    -d "$POSTGRES_DB" \
    < "$BACKUP/db.dump"

# 5) 起全栈
echo "[restore] 5/5 启动全栈..."
$COMPOSE --profile ml up -d --wait

echo "[restore] 完成。验证清单："
echo "  1. 浏览器打开 HOST 地址，用原管理员账号登录"
echo "  2. 项目列表完整（数据库已恢复）"
echo "  3. 打开任一项目，图片能加载（MinIO 对象已恢复）"
echo "  4. （ml profile）GET /api/training/queue 正常返回"
