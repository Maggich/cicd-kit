# cicd-kit

CI/CD для любого проекта за одну команду: **GitHub Actions → GHCR → свой VPS (Docker Compose + nginx + Let's Encrypt)**.

```
feature-ветка → PR в main ─► CI: lint · typecheck · unit-tests (coverage ≥ 60%) · integration-tests (postgres:16)
                              4/4 зелёные → squash & merge      красные → merge заблокирован
merge в main ─► CD: build-and-push (buildx → trivy CRITICAL → push :<sha> в GHCR)
              ─► deploy (environment: production, без отмены параллельных) → ssh deploy@server ./deploy.sh <sha>
сервер: pg_dump → compose pull → migrate → up -d → curl /health ×10 → ok: prune | fail: откат на прошлый релиз + alert
```

Вся логика живёт в этом репозитории. В проект кладутся два коротких файла, которые ссылаются сюда
(`uses: Maggich/cicd-kit/.github/workflows/ci.yml@v1`), так что улучшения кита приходят во все проекты сами.

Поддерживается из коробки: Python (ruff, mypy, pytest + pytest-cov) и Node/TypeScript (eslint, prettier, tsc, vitest),
в корне и в папках `backend/`, `frontend/` и т. п. Остальное — через свои хуки (см. ниже).

---

## 1. Подготовить сервер (один раз)

Нужен VPS на Ubuntu 22.04/24.04 и SSH-ключ для деплоя. Ключ создаст установщик из шага 2
(`~/.ssh/cicd_deploy`); если сервер ещё не готов, он сам напечатает эту команду с вашим ключом:

```bash
curl -fsSL https://raw.githubusercontent.com/Maggich/cicd-kit/v1/server/setup-server.sh | sudo bash -s -- "ssh-ed25519 AAAA... cicd-deploy"
```

Ставит Docker, nginx, certbot, ufw и создаёт пользователя `deploy`. Один сервер держит сколько угодно проектов.

## 2. Подключить проект

Нужно: проект — git-репозиторий с `origin` на GitHub, установлен [gh](https://cli.github.com) и выполнен `gh auth login`.
Запускать **в папке проекта**.

**Windows (PowerShell):**
```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/Maggich/cicd-kit/v1/install.ps1))) -ServerHost 1.2.3.4 -Domain app.example.com
```

**Linux / macOS:**
```bash
curl -fsSL https://raw.githubusercontent.com/Maggich/cicd-kit/v1/install.sh | bash -s -- --host 1.2.3.4 --domain app.example.com
```

Установщик спросит **GHCR_TOKEN** — classic-токен GitHub с правом `read:packages`, по нему сервер скачивает образы:
https://github.com/settings/tokens/new?scopes=read:packages (можно задать заранее в переменной `GHCR_TOKEN`).

Что он делает:
- `.github/workflows/ci.yml` и `deploy.yml` — тонкие обёртки над этим репозиторием;
- `Dockerfile` из шаблона, если его нет (Python-бэкенд / статический фронт на nginx);
- `docker-compose.prod.yml`, `.env.example` и `.env.production` (случайный пароль БД; в git не попадает);
- секреты `SSH_KEY`, `SSH_HOST`, `GHCR_TOKEN`, environment `production`, защиту `main` (4 проверки, только через PR), squash merge;
- кладёт `.env` на сервер в `/opt/<repo>/.env`.

## 3. Запустить

```bash
git checkout -b ci-cd && git add -A && git commit -m "CI/CD" && git push -u origin ci-cd
```
Откройте PR → дождитесь 4 зелёных проверок → **Squash and merge** → во вкладке Actions пойдёт `deploy`.

Домен (один раз на проект; A-запись DNS уже указывает на сервер). Команду с нужными портами печатает установщик:
```bash
ssh -i ~/.ssh/cicd_deploy deploy@1.2.3.4 sudo add-site app.example.com <порт-фронта> <порт-бэкенда>
```

---

## Требования к проекту

- Каждый деплоимый сервис — папка первого уровня с `Dockerfile` (`backend/`, `frontend/`…) или `Dockerfile` в корне (сервис `app`).
- Бэкенд отвечает `200` на `GET /health` (адрес — `HEALTH_URL` в `.env` на сервере).
- Миграции — `MIGRATE_CMD` в `.env` (установщик сам ставит `alembic upgrade head` или `python manage.py migrate`).
  Откат возвращает прошлый образ, но **не схему БД**, поэтому миграции только expand/contract:
  сначала добавляем колонки и таблицы, а удаляем старое через релиз.
- Интеграционные тесты: Python — `@pytest.mark.integration`; Node — скрипт `test:integration`.
  БД в CI: `DATABASE_URL=postgresql://test:test@localhost:5432/test`.

## Настройка

| Что | Где |
|---|---|
| Своя команда этапа CI | `.cicd/hooks/lint.sh` (`typecheck.sh`, `unit.sh`, `integration.sh`) в проекте |
| Порог покрытия | `coverage-min` в `.github/workflows/ci.yml` проекта |
| Версии Python/Node | `python-version`, `node-version` там же |
| Секреты приложения | `/opt/<repo>/.env` на сервере |
| Оповещения о падении деплоя | `TELEGRAM_BOT_TOKEN` + `TELEGRAM_CHAT_ID` или `ALERT_WEBHOOK` в `.env` на сервере |
| Другой SSH-пользователь/порт | секреты `SSH_USER`, `SSH_PORT` (или `-SshUser`/`--user`, `-SshPort`/`--port`) |
| Зафиксировать версию кита | `@v1` → `@v1.0.0` (или SHA коммита) в обоих workflow |

## Эксплуатация на сервере

```bash
cd /opt/<repo>
docker compose -p <repo> -f docker-compose.prod.yml ps   # состояние
cat .current_sha .prev_sha                                # текущий и прошлый релиз
./deploy.sh $(cat .prev_sha)                              # ручной откат
ls backups/                                               # дампы БД (последние 14)
```

## Секреты вручную (без gh)

GitHub → Settings → Secrets and variables → Actions:
`SSH_KEY` (приватный ключ целиком), `SSH_HOST` (IP сервера), `GHCR_TOKEN` (токен `read:packages`).
Settings → Environments → создать `production`.

---

**English, in short:** one-command CI/CD for any GitHub repo: reusable workflows (lint, typecheck, unit tests with coverage,
integration tests with Postgres → build, Trivy scan, push to GHCR → SSH deploy to your VPS with DB backup, migrations,
health check and automatic rollback). Prepare the server with `server/setup-server.sh`, then run `install.sh` / `install.ps1`
inside your project.

MIT License.
