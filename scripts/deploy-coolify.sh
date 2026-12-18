#!/usr/bin/env bash
# deploy-coolify.sh <sha> — выкатывает образы :<sha> через API Coolify.
# Окружение: COOLIFY_URL, COOLIFY_TOKEN, COOLIFY_APP (uuid приложения), HEALTH_URL (необязательно),
#            TAG_VAR (имя переменной с тегом в Coolify, по умолчанию TAG)
#   1 запоминаем текущий тег (PREV)       4 ждём окончания деплоя
#   2 ставим TAG=<sha>                     5 curl -f HEALTH_URL × 10
#   3 POST /api/v1/deploy                  6 fail -> TAG=PREV, повторный деплой, exit 1
# Бэкап БД и миграции делает сам Coolify (pre/post-deployment команды приложения).
set -euo pipefail

SHA="${1:?usage: deploy-coolify.sh <sha>}"
: "${COOLIFY_URL:?COOLIFY_URL не задан}" "${COOLIFY_TOKEN:?секрет COOLIFY_TOKEN не задан}" "${COOLIFY_APP:?COOLIFY_APP не задан}"
COOLIFY_URL="${COOLIFY_URL%/}"
TAG_VAR="${TAG_VAR:-TAG}"
API="$COOLIFY_URL/api/v1"

command -v jq >/dev/null || { (apt-get update -qq && apt-get install -y -qq jq) >/dev/null 2>&1 || sudo apt-get install -y -qq jq >/dev/null; }

log() { echo "[$(date +%T)] $*"; }
api() { # api METHOD PATH [JSON]
  local m="$1" p="$2" d="${3:-}"
  if [ -n "$d" ]; then
    curl -fsS -m 30 -X "$m" "$API$p" -H "Authorization: Bearer $COOLIFY_TOKEN" -H "Content-Type: application/json" -d "$d"
  else
    curl -fsS -m 30 -X "$m" "$API$p" -H "Authorization: Bearer $COOLIFY_TOKEN"
  fi
}
set_tag() {
  api PATCH "/applications/$COOLIFY_APP/envs" "$(jq -nc --arg k "$TAG_VAR" --arg v "$1" '{key:$k,value:$v}')" >/dev/null \
    || api POST "/applications/$COOLIFY_APP/envs" "$(jq -nc --arg k "$TAG_VAR" --arg v "$1" '{key:$k,value:$v}')" >/dev/null
}
deploy_and_wait() {
  local resp dep status i
  resp="$(api POST "/deploy" "$(jq -nc --arg u "$COOLIFY_APP" '{uuid:$u,force:false}')")"
  dep="$(echo "$resp" | jq -r '.deployments[0].deployment_uuid // .deployment_uuid // empty')"
  [ -n "$dep" ] || { log "Coolify не вернул deployment_uuid: $resp"; return 1; }
  log "  деплой $dep: $COOLIFY_URL (Deployments)"
  for i in $(seq 1 120); do
    status="$(api GET "/deployments/$dep" | jq -r '.status // empty' || true)"
    case "$status" in
      finished) log "  статус: finished"; return 0 ;;
      failed|cancelled*|error) log "  статус: $status"; api GET "/deployments/$dep" | jq -r '.logs // empty' | tail -c 4000 || true; return 1 ;;
    esac
    sleep 5
  done
  log "  деплой не завершился за 10 минут"; return 1
}
health() {
  [ -n "${HEALTH_URL:-}" ] || { log "5/6 HEALTH_URL не задан — проверка пропущена"; return 0; }
  log "5/6 health: $HEALTH_URL"
  for i in $(seq 1 10); do
    if curl -fsS -m 5 "$HEALTH_URL" >/dev/null; then return 0; fi
    log "  попытка $i/10 не прошла"; sleep "${HEALTH_INTERVAL:-6}"
  done
  return 1
}

PREV="$(api GET "/applications/$COOLIFY_APP/envs" | jq -r --arg k "$TAG_VAR" '[.[] | select(.key==$k and (.is_preview|not))][0].value // empty')"
log "1/6 текущий релиз: ${PREV:-нет}"
log "2/6 $TAG_VAR=$SHA"
set_tag "$SHA"
log "3-4/6 деплой в Coolify"
ok=0
if deploy_and_wait && health; then ok=1; fi

if [ "$ok" = 1 ]; then log "6/6 OK — релиз $SHA"; exit 0; fi

if [ -n "$PREV" ] && [ "$PREV" != "$SHA" ]; then
  log "6/6 FAIL — откат на $PREV"
  set_tag "$PREV"
  deploy_and_wait || log "  откат тоже не прошёл — смотрите Coolify"
else
  log "6/6 FAIL — откатываться некуда (первый релиз)"
fi
echo "::error::Деплой $SHA не прошёл, выполнен откат на ${PREV:-—}"
exit 1
