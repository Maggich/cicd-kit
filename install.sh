#!/usr/bin/env bash
# cicd-kit installer (Linux / macOS / Git Bash). Запускать в папке проекта:
#   curl -fsSL https://raw.githubusercontent.com/Maggich/cicd-kit/v1/install.sh | bash -s -- --host 1.2.3.4
# Опции: --project DIR  --host HOST  --domain DOMAIN  --user deploy  --port 22
#        --key ~/.ssh/cicd_deploy  --ref v1  --no-postgres  --skip-github  --skip-server
set -euo pipefail

PROJECT="."; HOST="${CICD_HOST:-}"; DOMAIN=""; SSH_USER="deploy"; SSH_PORT=22
KEY="$HOME/.ssh/cicd_deploy"; REF="v1"; KIT_REPO="Maggich/cicd-kit"
NO_PG=0; SKIP_GH=0; SKIP_SRV=0
while [ $# -gt 0 ]; do
  case "$1" in
    --project) PROJECT="$2"; shift 2 ;;
    --host) HOST="$2"; shift 2 ;;
    --domain) DOMAIN="$2"; shift 2 ;;
    --user) SSH_USER="$2"; shift 2 ;;
    --port) SSH_PORT="$2"; shift 2 ;;
    --key) KEY="$2"; shift 2 ;;
    --ref) REF="$2"; shift 2 ;;
    --kit-repo) KIT_REPO="$2"; shift 2 ;;
    --no-postgres) NO_PG=1; shift ;;
    --skip-github) SKIP_GH=1; shift ;;
    --skip-server) SKIP_SRV=1; shift ;;
    *) echo "Неизвестный параметр: $1"; exit 1 ;;
  esac
done
KIT_RAW="https://raw.githubusercontent.com/$KIT_REPO/$REF"
say()  { printf '\033[36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33m  ! %s\033[0m\n' "$*"; }

cd "$PROJECT"; P="$(pwd)"
[ -d .git ] || { echo "$P — не git-репозиторий"; exit 1; }
if [ -z "$HOST" ] && ! { [ $SKIP_SRV = 1 ] && [ $SKIP_GH = 1 ]; }; then
  read -rp "IP или домен сервера: " HOST < /dev/tty
fi

origin="$(git remote get-url origin 2>/dev/null || true)"
if [[ ! "$origin" =~ github\.com[:/]([^/]+)/([^/]+)$ ]]; then echo "origin не указывает на GitHub: $origin"; exit 1; fi
OWNER="${BASH_REMATCH[1]}"; REPO="${BASH_REMATCH[2]%.git}"; SLUG="$OWNER/$REPO"
SLUG_LC="$(echo "$SLUG" | tr '[:upper:]' '[:lower:]')"
say "Проект $SLUG -> сервер $HOST, образы ghcr.io/$SLUG_LC-*"

# --- 1. workflow-файлы ---
say "Добавляю .github/workflows/ci.yml и deploy.yml"
mkdir -p .github/workflows
for f in ci.yml deploy.yml; do
  if [ -f ".github/workflows/$f" ]; then cp ".github/workflows/$f" ".github/workflows/$f.bak"; warn "$f уже был — сохранён как $f.bak"; fi
done
cat > .github/workflows/ci.yml <<EOF
# CI по схеме cicd-kit: lint, typecheck, unit-tests (coverage), integration-tests (postgres)
# Логика: https://github.com/$KIT_REPO
name: ci
on:
  pull_request:
  push:
    branches: [main]
concurrency:
  group: ci-\${{ github.ref }}
  cancel-in-progress: true
jobs:
  ci:
    uses: $KIT_REPO/.github/workflows/ci.yml@$REF
    with:
      coverage-min: "60"
      kit-ref: $REF
EOF
cat > .github/workflows/deploy.yml <<EOF
# CD по схеме cicd-kit: build -> trivy -> GHCR -> ssh deploy.sh на сервер
# Секреты: SSH_KEY, SSH_HOST, GHCR_TOKEN. Логика: https://github.com/$KIT_REPO
name: deploy
on:
  push:
    branches: [main]
  workflow_dispatch:
permissions:
  contents: read
  packages: write
jobs:
  deploy:
    uses: $KIT_REPO/.github/workflows/deploy.yml@$REF
    with:
      kit-ref: $REF
    secrets: inherit
EOF

# --- 2. сервисы и Dockerfile ---
is_py()   { [ -f "$1/pyproject.toml" ] || [ -f "$1/requirements.txt" ]; }
is_node() { [ -f "$1/package.json" ]; }
tpl()     { curl -fsSL "$KIT_RAW/templates/$1" -o "$2"; }
any_df() { [ -f Dockerfile ] && return 0; for f in */Dockerfile; do [ -f "$f" ] && return 0; done; return 1; }
if ! any_df; then
  for d in backend frontend api web client server; do
    [ -d "$d" ] || continue
    if is_py "$d"; then tpl Dockerfile.python "$d/Dockerfile"; warn "$d/Dockerfile создан из шаблона — проверьте CMD"
    elif is_node "$d"; then tpl Dockerfile.node-static "$d/Dockerfile"; warn "$d/Dockerfile создан из шаблона"; fi
  done
  if ! any_df; then
    if is_py .; then tpl Dockerfile.python Dockerfile; warn "Dockerfile создан из шаблона — проверьте CMD"
    elif is_node .; then tpl Dockerfile.node-static Dockerfile; warn "Dockerfile создан из шаблона"
    else warn "Не нашёл Python/Node — добавьте Dockerfile сами, иначе deploy упадёт"; fi
  fi
fi

NAMES=(); STATIC=(); DIRS=()
for f in */Dockerfile; do
  [ -f "$f" ] || continue
  d="$(dirname "$f")"; case "$d" in node_modules|deploy|venv) continue ;; esac
  NAMES+=("$d"); DIRS+=("$d")
  if grep -q 'FROM nginx' "$f"; then STATIC+=(1); else STATIC+=(0); fi
done
if [ -f Dockerfile ]; then
  NAMES+=("app"); DIRS+=(".")
  if grep -q 'FROM nginx' Dockerfile; then STATIC+=(1); else STATIC+=(0); fi
fi

sum=0; for ((k=0; k<${#SLUG}; k++)); do sum=$(( sum + $(printf '%d' "'${SLUG:k:1}") )); done
base=$(( 8100 + (sum % 180) * 10 ))
PORTS=(); CPORTS=(); VARS=(); BACK=-1; FRONT=-1
for i in "${!NAMES[@]}"; do
  PORTS+=($(( base + i )))
  if [ "${STATIC[$i]}" = 1 ]; then CPORTS+=(80); [ $FRONT -lt 0 ] && FRONT=$i
  else CPORTS+=(8000); [ $BACK -lt 0 ] && BACK=$i; fi
  VARS+=("$(echo "${NAMES[$i]}" | tr '[:lower:]' '[:upper:]' | tr -c 'A-Z0-9\n' '_')_PORT")
done
[ $FRONT -lt 0 ] && [ ${#NAMES[@]} -gt 0 ] && FRONT=0

deps="$(find . -maxdepth 3 \( -name 'requirements*.txt' -o -name pyproject.toml -o -name package.json \) -not -path '*/node_modules/*' -exec cat {} + 2>/dev/null || true)"
USE_PG=0
if [ $NO_PG = 0 ] && echo "$deps" | grep -Eqi 'psycopg|asyncpg|sqlalchemy|django|prisma|"pg"|sequelize|typeorm|alembic'; then USE_PG=1; fi
MIGRATE=""
if [ -n "$(find . -maxdepth 3 -name alembic.ini -not -path '*/node_modules/*' | head -1)" ]; then MIGRATE="alembic upgrade head"
elif [ -n "$(find . -maxdepth 3 -name manage.py -not -path '*/node_modules/*' | head -1)" ]; then MIGRATE="python manage.py migrate --noinput"; fi

if [ ! -f docker-compose.prod.yml ]; then
  say "Создаю docker-compose.prod.yml"
  {
    echo "# Прод на сервере. Образы собирает GitHub Actions, тег = SHA коммита."
    echo "# Порты слушают только 127.0.0.1 — наружу их отдаёт общий nginx (add-site)."
    echo "services:"
    if [ $USE_PG = 1 ]; then cat <<'EOF'
  postgres:
    image: postgres:16-alpine
    restart: unless-stopped
    environment:
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: ${POSTGRES_DB}
    volumes:
      - pgdata:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER}"]
      interval: 5s
      timeout: 5s
      retries: 10
    networks: [app]

EOF
    fi
    for i in "${!NAMES[@]}"; do
      echo "  ${NAMES[$i]}:"
      echo "    image: \${IMAGE_PREFIX}-${NAMES[$i]}:\${TAG}"
      echo "    restart: unless-stopped"
      if [ "${STATIC[$i]}" = 0 ]; then
        echo "    env_file: .env"
        [ $USE_PG = 1 ] && printf '    depends_on:\n      postgres:\n        condition: service_healthy\n'
      fi
      echo "    ports:"
      echo "      - \"127.0.0.1:\${${VARS[$i]}:-${PORTS[$i]}}:${CPORTS[$i]}\""
      echo "    networks: [app]"
      echo
    done
    printf 'networks:\n  app:\n'
    [ $USE_PG = 1 ] && printf '\nvolumes:\n  pgdata:\n'
  } > docker-compose.prod.yml
else
  warn "docker-compose.prod.yml уже есть — не трогаю (образы должны быть \${IMAGE_PREFIX}-<сервис>:\${TAG})"
fi

# --- 3. .env ---
if [ $BACK -ge 0 ]; then HP=${PORTS[$BACK]}; elif [ $FRONT -ge 0 ]; then HP=${PORTS[$FRONT]}; else HP=8000; fi
env_tpl() {
  echo "PROJECT_NAME=$(echo "$REPO" | tr '[:upper:]' '[:lower:]')"
  for i in "${!NAMES[@]}"; do echo "${VARS[$i]}=${PORTS[$i]}"; done
  echo "HEALTH_URL=http://127.0.0.1:$HP/health"
  echo "MIGRATE_CMD=$MIGRATE"
  [ $BACK -ge 0 ] && echo "MIGRATE_SERVICE=${NAMES[$BACK]}"
  if [ $USE_PG = 1 ]; then
    echo "POSTGRES_USER=app"; echo "POSTGRES_DB=app"; echo "POSTGRES_PASSWORD=$1"
    echo "DATABASE_URL=postgresql://app:$1@postgres:5432/app"
  fi
  echo "# Оповещения о падении деплоя (необязательно)"
  echo "TELEGRAM_BOT_TOKEN="; echo "TELEGRAM_CHAT_ID="; echo "ALERT_WEBHOOK="
}
if [ ! -f .env.example ]; then env_tpl change-me > .env.example; else warn ".env.example уже есть — сверьте его с .env.production"; fi
if [ ! -f .env.production ]; then
  pw="$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 32 || true)"
  env_tpl "$pw" > .env.production
  say ".env.production создан (секреты прода, в git не попадёт)"
fi
touch .gitignore
[ -n "$(tail -c1 .gitignore)" ] && echo >> .gitignore
for line in .env .env.production '*.bak'; do grep -qxF "$line" .gitignore || echo "$line" >> .gitignore; done

# --- 4. SSH-ключ ---
if [ ! -f "$KEY" ]; then
  say "Создаю ключ $KEY"
  mkdir -p "$(dirname "$KEY")"
  ssh-keygen -t ed25519 -N "" -C cicd-deploy -f "$KEY" >/dev/null
fi
PUB="$(cat "$KEY.pub")"

# --- 5. GitHub ---
if [ $SKIP_GH = 0 ]; then
  if ! command -v gh >/dev/null; then warn "gh не установлен (https://cli.github.com) — секреты задайте вручную, см. README"
  elif ! gh auth status >/dev/null 2>&1; then warn "gh не авторизован: выполните 'gh auth login' и запустите снова"
  else
    say "Секреты GitHub для $SLUG"
    gh secret set SSH_KEY -R "$SLUG" < "$KEY"
    gh secret set SSH_HOST -R "$SLUG" -b "$HOST"
    [ "$SSH_USER" != deploy ] && gh secret set SSH_USER -R "$SLUG" -b "$SSH_USER"
    [ "$SSH_PORT" != 22 ] && gh secret set SSH_PORT -R "$SLUG" -b "$SSH_PORT"
    tok="${GHCR_TOKEN:-}"
    if [ -z "$tok" ]; then
      echo "  GHCR_TOKEN: classic-токен GitHub с правом read:packages — https://github.com/settings/tokens/new?scopes=read:packages"
      read -rsp "  Вставьте токен (Enter — пропустить): " tok < /dev/tty; echo
    fi
    if [ -n "$tok" ]; then printf '%s' "$tok" | gh secret set GHCR_TOKEN -R "$SLUG"
    else warn "GHCR_TOKEN не задан — позже: gh secret set GHCR_TOKEN -R $SLUG"; fi

    say "Environment production, squash merge, защита main"
    gh api -X PUT "repos/$SLUG/environments/production" --silent 2>/dev/null || true
    gh repo edit "$SLUG" --enable-squash-merge --delete-branch-on-merge >/dev/null 2>&1 || true
    echo '{"required_status_checks":{"strict":true,"contexts":["ci / lint","ci / typecheck","ci / unit-tests","ci / integration-tests"]},"enforce_admins":false,"required_pull_request_reviews":{"required_approving_review_count":0},"restrictions":null}' \
      | gh api -X PUT "repos/$SLUG/branches/main/protection" --input - --silent 2>/dev/null \
      || warn "Защиту main включить не удалось (у приватных репо на бесплатном плане её нет) — CI всё равно работает"
  fi
fi

# --- 6. сервер ---
if [ $SKIP_SRV = 0 ]; then
  SSH=(ssh -i "$KEY" -p "$SSH_PORT" -o StrictHostKeyChecking=accept-new -o BatchMode=yes "$SSH_USER@$HOST")
  set +e; "${SSH[@]}" "mkdir -p /opt/$REPO/backups && test -f /opt/$REPO/.env" 2>/dev/null; rc=$?; set -e
  if [ $rc = 1 ]; then
    say "Кладу .env на сервер -> /opt/$REPO/.env"
    scp -i "$KEY" -P "$SSH_PORT" -o BatchMode=yes .env.production "$SSH_USER@$HOST:/opt/$REPO/.env"
    "${SSH[@]}" "chmod 600 /opt/$REPO/.env"
  elif [ $rc = 0 ]; then say ".env на сервере уже есть — не перезаписываю"
  else
    warn "Нет SSH-доступа $SSH_USER@$HOST. Подготовьте сервер (один раз, от root):"
    echo "  curl -fsSL $KIT_RAW/server/setup-server.sh | sudo bash -s -- \"$PUB\""
    warn "и запустите установщик снова."
  fi
fi

echo
say "Готово. Дальше:"
echo "  git checkout -b ci-cd && git add -A && git commit -m 'CI/CD' && git push -u origin ci-cd"
echo "  -> PR в main -> 4 зелёные проверки -> Squash and merge -> автодеплой"
if [ -n "$DOMAIN" ] && [ $FRONT -ge 0 ]; then
  bp=""; [ $BACK -ge 0 ] && [ $BACK != $FRONT ] && bp=" ${PORTS[$BACK]}"
  echo "  Домен (один раз): ssh -i $KEY $SSH_USER@$HOST sudo add-site $DOMAIN ${PORTS[$FRONT]}$bp"
fi
echo "  Сервисы на сервере:"
for i in "${!NAMES[@]}"; do printf '    %-10s 127.0.0.1:%s\n' "${NAMES[$i]}" "${PORTS[$i]}"; done
echo "  Приложение должно отвечать 200 на /health."
