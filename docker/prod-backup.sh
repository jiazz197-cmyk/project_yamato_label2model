#!/bin/sh
# ===========================================================================
# 生产栈备份：PostgreSQL 逻辑备份 + 三个数据卷冷备（MinIO / models / appdata）
#
# 输出：./backups/<UTC 时间戳>/，含 db.dump、卷 tar、manifest.json、SHA256SUMS。
# 备份窗口内全栈停止（先在线 dump，再 stop 后冷 tar 卷），结束后恢复原运行状态。
# Redis 不备份（队列 broker 可重建；窗口内排队的导入/导出/训练任务会丢失，
# 训练任务由 ml-api 启动对账置 Failed，需要重跑）。
#
# 用法（宿主机仓库根目录）：
#   make prod-backup            # 或：docker/prod-backup.sh
#   BACKUP_KEEP=5 make prod-backup
# ===========================================================================
set -eu

COMPOSE_FILE="docker-compose.prod.yml"
ENV_FILE=".env.prod"
PROJECT_NAME="yamato-label-studio-prod"
POSTGRES_IMAGE="postgres:16.15-alpine"
BACKUP_KEEP="${BACKUP_KEEP:-10}"

if [ ! -f "$ENV_FILE" ]; then
    echo "错误：找不到 $ENV_FILE（生产环境变量文件）。请先 cp .env.prod.example $ENV_FILE 并填写。" >&2
    exit 1
fi

COMPOSE="docker compose -f $COMPOSE_FILE --env-file $ENV_FILE"

# .env.prod 中的连接参数（与 compose 一致的默认值）
POSTGRES_USER="$(grep -E '^POSTGRES_USER=' "$ENV_FILE" | tail -1 | cut -d= -f2-)"
POSTGRES_USER="${POSTGRES_USER:-labelstudio}"
POSTGRES_DB="$(grep -E '^POSTGRES_DB=' "$ENV_FILE" | tail -1 | cut -d= -f2-)"
POSTGRES_DB="${POSTGRES_DB:-labelstudio}"

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
OUT_DIR="backups/$STAMP"
mkdir -p "$OUT_DIR"

echo "[backup] 目标目录: $OUT_DIR"

# 1) 在线 pg_dump（app/worker 仍在运行，dump 由 postgres 自身保证一致性）
echo "[backup] 1/5 pg_dump（在线）..."
# shellcheck disable=SC2086
$COMPOSE exec -T postgres pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB" > "$OUT_DIR/db.dump"
dump_size=$(wc -c < "$OUT_DIR/db.dump" | tr -d ' ')
echo "[backup] db.dump 大小: $dump_size bytes"

# 2) 停全栈（含 ml profile；dump 已完成，此后卷冷备一致）
echo "[backup] 2/5 停止全栈（含 ml profile）..."
$COMPOSE --profile ml stop

# 3) 冷备三个卷：miniodata / models / appdata（postgres 卷已有逻辑备份，不重复 tar）
echo "[backup] 3/5 冷备卷..."
for vol in miniodata models appdata; do
    full_vol="${PROJECT_NAME}_${vol}"
    echo "[backup]   卷 $full_vol"
    docker run --rm \
        -v "${full_vol}:/backup-src:ro" \
        -v "$(pwd)/${OUT_DIR}:/backup-out" \
        "$POSTGRES_IMAGE" \
        tar -C /backup-src -cf "/backup-out/${vol}.tar" .
done

# 4) manifest + sha256 + 保留策略
echo "[backup] 4/5 写 manifest..."
(
    cd "$OUT_DIR"
    sha256sum db.dump miniodata.tar models.tar appdata.tar > SHA256SUMS
)
IMAGE_TAG="$(grep -E '^IMAGE_TAG=' "$ENV_FILE" | tail -1 | cut -d= -f2-)"
cat > "$OUT_DIR/manifest.json" <<EOF
{
  "created_utc": "$STAMP",
  "image_tag": "$IMAGE_TAG",
  "postgres": {"user": "$POSTGRES_USER", "db": "$POSTGRES_DB"},
  "files": {
    "db.dump": $(wc -c < "$OUT_DIR/db.dump" | tr -d ' '),
    "miniodata.tar": $(wc -c < "$OUT_DIR/miniodata.tar" | tr -d ' '),
    "models.tar": $(wc -c < "$OUT_DIR/models.tar" | tr -d ' '),
    "appdata.tar": $(wc -c < "$OUT_DIR/appdata.tar" | tr -d ' ')
  }
}
EOF
echo "[backup] 清单："
cat "$OUT_DIR/manifest.json"

echo "[backup] 保留策略：最多 $BACKUP_KEEP 份"
ls -1d backups/2* 2>/dev/null | sort | head -n "-$BACKUP_KEEP" > /tmp/prod-backup-prune.$$ || true
while read -r old_dir; do
    echo "[backup] 删除超出保留数量的旧备份: $old_dir"
    rm -rf "$old_dir"
done < /tmp/prod-backup-prune.$$
rm -f /tmp/prod-backup-prune.$$

# 5) 恢复运行状态
echo "[backup] 5/5 重新启动全栈..."
$COMPOSE --profile ml start

echo "[backup] 完成：$OUT_DIR"
echo "[backup] 注意：备份窗口内排队的 RQ 任务（导入/导出/训练）已丢失；训练任务会被置为 Failed 需重跑。"
