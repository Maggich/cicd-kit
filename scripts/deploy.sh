#!/usr/bin/env bash
# deploy.sh <sha> — выкатывает образы с тегом <sha> на этом сервере.
#   1 pg_dump -> backups/db_<date>.sql.gz
#   2 compose pull (образы :<sha>)
#   3 миграции (MIGRATE_CMD из .env, только expand-миграции!)
#   4 compose up -d
#   5 curl -f $HEALTH_URL, 10 попыток
#   6 ok -> запоминаем релиз, чистим старые образы; fail -> up -d с PREV_SHA + alert
# Ручной откат: ./deploy.sh $(cat .prev_sha)
set -euo pipefail

SHA="${1:?usage: deploy.sh <sha>}"
cd "$(dirname "$(readlink -f "$0")")"

[ -f .env ] || { echo "ERROR: нет файла .env в $(pwd) (скопируйте .env.example и заполните)"; exit 1; }
set -a; . ./.env; set +a

# Префикс образов: из окружения (его передаёт GitHub Actions) или сохранённый ранее
if [ -n "${IMAGE_PREFIX:-}" ]; then echo "$IMAGE_PREFIX" > .image_prefix; fi
IMAGE_PREFIX="$(cat .image_prefix 2>/dev/null || true)"
[ -n "$IMAGE_PREFIX" ] || { echo "ERROR: IMAGE_PREFIX не задан"; exit 1; }
export IMAGE_PREFIX
export PROJECT_NAME="${PROJECT_NAME:-$(basename "$(pwd)")}"

COMPOSE=(docker compose -p "$PROJECT_NAME" -f docker-compose.prod.yml --env-file .env)
HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:${BACKEND_PORT:-${APP_PORT:-8000}}/health}"
PREV_SHA="$(cat .current_sha 2>/dev/null || true)"
export TAG="${PREV_SHA:-$SHA}"

log()   { echo "[$(date +%T)] $*"; }
alert() {
  local msg="[$PROJECT_NAME] $*"
  log "ALERT: $msg"
  if [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ]; then
    curl -fsS -m 10 "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
      --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" --data-urlencode "text=${msg}" >/dev/null || true
  fi
  if [ -n "${ALERT_WEBHOOK:-}" ]; then
    curl -fsS -m 10 -H 'Content-Type: application/json' \
      -d "{\"text\":\"${msg//\"/\\\"}\"}" "$ALERT_WEBHOOK" >/dev/null || true
  fi
}
trap 'alert "deploy $SHA упал на строке $LINENO (старая версия продолжает работать)"' ERR

has_service() { "${COMPOSE[@]}" config --services | grep -qx "$1"; }

log "deploy $SHA (prev: ${PREV_SHA:-нет})"

# 1. Бэкап БД
if has_service postgres && "${COMPOSE[@]}" ps --status running --services 2>/dev/null | grep -qx postgres; then
  mkdir -p backups
  f="backups/db_$(date +%F_%H%M%S).sql.gz"
  log "1/6 pg_dump -> $f"
  "${COMPOSE[@]}" exec -T postgres pg_dump -U "${POSTGRES_USER:-postgres}" "${POSTGRES_DB:-postgres}" | gzip > "$f"
  ls -1t backups/db_*.sql.gz 2>/dev/null | tail -n +"$(( ${BACKUP_KEEP:-14} + 1 ))" | xargs -r rm -f
else
  log "1/6 pg_dump: postgres не запущен — пропуск"
fi

# 2. Pull
export TAG="$SHA"
log "2/6 compose pull :$TAG"
"${COMPOSE[@]}" pull

# 3. Миграции
if [ -n "${MIGRATE_CMD:-}" ]; then
  log "3/6 migrate: $MIGRATE_CMD"
  if has_service postgres; then "${COMPOSE[@]}" up -d --wait postgres; fi
  "${COMPOSE[@]}" run --rm "${MIGRATE_SERVICE:-backend}" sh -c "$MIGRATE_CMD"
else
  log "3/6 migrate: MIGRATE_CMD не задан — пропуск"
fi

# 4. Новые контейнеры
log "4/6 compose up -d"
"${COMPOSE[@]}" up -d --remove-orphans
trap - ERR

# 5. Health-check
log "5/6 health: $HEALTH_URL"
ok=0
for i in $(seq 1 10); do
  if curl -fsS -m 5 "$HEALTH_URL" >/dev/null; then ok=1; break; fi
  log "  попытка $i/10 не прошла"; sleep "${HEALTH_INTERVAL:-3}"
done

# 6. Итог
if [ "$ok" = 1 ]; then
  [ -n "$PREV_SHA" ] && [ "$PREV_SHA" != "$SHA" ] && echo "$PREV_SHA" > .prev_sha
  echo "$SHA" > .current_sha
  log "6/6 OK — релиз $SHA. Чистка старых образов"
  docker image prune -af --filter "until=72h" >/dev/null || true
  exit 0
fi

if [ -n "$PREV_SHA" ] && [ "$PREV_SHA" != "$SHA" ]; then
  log "6/6 FAIL — откат на $PREV_SHA"
  export TAG="$PREV_SHA"
  "${COMPOSE[@]}" up -d --remove-orphans
  alert "deploy $SHA не прошёл health-check, откатились на $PREV_SHA"
else
  alert "deploy $SHA не прошёл health-check, откатываться некуда (первый релиз)"
fi
exit 1
