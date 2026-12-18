<#
  cicd-kit installer (Windows / PowerShell). Запускать в папке проекта:

    & ([scriptblock]::Create((irm https://raw.githubusercontent.com/Maggich/cicd-kit/v1/install.ps1))) -ServerHost 1.2.3.4

  Параметры: -Project <путь> (по умолчанию текущая папка), -ServerHost, -Domain, -SshUser, -SshPort,
             -KeyPath, -NoPostgres, -SkipGitHub, -SkipServer, -Ref (версия кита, по умолчанию v1)
#>
param(
  [string]$Project = ".",
  [string]$ServerHost = $env:CICD_HOST,
  [string]$SshUser = "deploy",
  [int]$SshPort = 22,
  [string]$KeyPath = "$HOME\.ssh\cicd_deploy",
  [string]$Domain = "",
  [string]$Ref = "v1",
  [string]$KitRepo = "Maggich/cicd-kit",
  [switch]$NoPostgres,
  [switch]$SkipGitHub,
  [switch]$SkipServer
)
$ErrorActionPreference = "Stop"
$KitRaw = "https://raw.githubusercontent.com/$KitRepo/$Ref"
function Say($m) { Write-Host "==> $m" -ForegroundColor Cyan }
function Warn($m) { Write-Host "  ! $m" -ForegroundColor Yellow }
function Write-Utf8($path, $text) {
  New-Item -ItemType Directory -Force (Split-Path $path) | Out-Null
  [IO.File]::WriteAllText($path, ($text -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
}

$Project = (Resolve-Path $Project).Path
if (-not (Test-Path "$Project\.git")) { throw "$Project — не git-репозиторий (запустите в папке проекта или укажите -Project)" }
if (-not $ServerHost -and -not ($SkipServer -and $SkipGitHub)) { $ServerHost = Read-Host "IP или домен сервера" }

$origin = git -C $Project remote get-url origin 2>$null
if ($origin -notmatch 'github\.com[:/]([^/]+)/(.+?)(\.git)?$') { throw "origin не указывает на GitHub: $origin" }
$Owner = $Matches[1]; $Repo = $Matches[2]; $Slug = "$Owner/$Repo"
Say "Проект $Slug -> сервер $ServerHost, образы ghcr.io/$($Slug.ToLower())-*"

# --- 1. workflow-файлы (тонкие: вся логика в $KitRepo@$Ref) ---
Say "Добавляю .github/workflows/ci.yml и deploy.yml"
foreach ($f in "ci.yml", "deploy.yml") {
  $dst = "$Project\.github\workflows\$f"
  if (Test-Path $dst) { Copy-Item $dst "$dst.bak" -Force; Warn "$f уже был — сохранён как $f.bak" }
}
Write-Utf8 "$Project\.github\workflows\ci.yml" @"
# CI по схеме cicd-kit: lint, typecheck, unit-tests (coverage), integration-tests (postgres)
# Логика: https://github.com/$KitRepo
name: ci
on:
  pull_request:
  push:
    branches: [main]
concurrency:
  group: ci-`${{ github.ref }}
  cancel-in-progress: true
jobs:
  ci:
    uses: $KitRepo/.github/workflows/ci.yml@$Ref
    with:
      coverage-min: "60"
      kit-ref: $Ref
"@
Write-Utf8 "$Project\.github\workflows\deploy.yml" @"
# CD по схеме cicd-kit: build -> trivy -> GHCR -> ssh deploy.sh на сервер
# Секреты: SSH_KEY, SSH_HOST, GHCR_TOKEN. Логика: https://github.com/$KitRepo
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
    uses: $KitRepo/.github/workflows/deploy.yml@$Ref
    with:
      kit-ref: $Ref
    secrets: inherit
"@

# --- 2. сервисы и Dockerfile ---
function Test-Py($d) { (Test-Path "$d\pyproject.toml") -or (Test-Path "$d\requirements.txt") }
function Test-Node($d) { Test-Path "$d\package.json" }
function Get-Template($name, $dst) { Invoke-WebRequest -UseBasicParsing "$KitRaw/templates/$name" -OutFile $dst }
$dirs = Get-ChildItem $Project -Directory | Where-Object { $_.Name -notmatch '^(\.|node_modules|deploy|venv)' }
$hasAnyDockerfile = (Test-Path "$Project\Dockerfile") -or ($dirs | Where-Object { Test-Path "$($_.FullName)\Dockerfile" })
if (-not $hasAnyDockerfile) {
  foreach ($d in $dirs | Where-Object { $_.Name -in @("backend", "frontend", "api", "web", "client", "server") }) {
    if (Test-Py $d.FullName) { Get-Template "Dockerfile.python" "$($d.FullName)\Dockerfile"; Warn "$($d.Name)/Dockerfile создан из шаблона — проверьте CMD" }
    elseif (Test-Node $d.FullName) { Get-Template "Dockerfile.node-static" "$($d.FullName)\Dockerfile"; Warn "$($d.Name)/Dockerfile создан из шаблона" }
  }
  if (-not ($dirs | Where-Object { Test-Path "$($_.FullName)\Dockerfile" })) {
    if (Test-Py $Project) { Get-Template "Dockerfile.python" "$Project\Dockerfile"; Warn "Dockerfile создан из шаблона — проверьте CMD" }
    elseif (Test-Node $Project) { Get-Template "Dockerfile.node-static" "$Project\Dockerfile"; Warn "Dockerfile создан из шаблона" }
    else { Warn "Не нашёл Python/Node — добавьте Dockerfile сами, иначе deploy упадёт" }
  }
}

$services = @()
foreach ($d in Get-ChildItem $Project -Directory | Where-Object { Test-Path "$($_.FullName)\Dockerfile" }) {
  $services += [pscustomobject]@{ Name = $d.Name; Static = ((Get-Content "$($d.FullName)\Dockerfile" -Raw) -match 'FROM nginx') }
}
if (Test-Path "$Project\Dockerfile") {
  $services += [pscustomobject]@{ Name = "app"; Static = ((Get-Content "$Project\Dockerfile" -Raw) -match 'FROM nginx') }
}

# Порты на сервере: от имени репозитория, чтобы проекты не пересекались
$sum = 0; foreach ($c in $Slug.ToCharArray()) { $sum += [int]$c }
$base = 8100 + ($sum % 180) * 10
$i = 0
foreach ($s in $services) {
  $s | Add-Member HostPort ($base + $i)
  $s | Add-Member CPort ($(if ($s.Static) { 80 } else { 8000 }))
  $s | Add-Member Var (($s.Name.ToUpper() -replace '[^A-Z0-9]', '_') + "_PORT")
  $i++
}
$backend = $services | Where-Object { -not $_.Static } | Select-Object -First 1
$front = $services | Where-Object { $_.Static } | Select-Object -First 1
if (-not $front) { $front = $services | Select-Object -First 1 }

$depText = (Get-ChildItem $Project -Recurse -Depth 2 -Include requirements*.txt, pyproject.toml, package.json -ErrorAction SilentlyContinue |
  Where-Object { $_.FullName -notmatch 'node_modules' } | Get-Content -Raw -ErrorAction SilentlyContinue) -join "`n"
$usePg = (-not $NoPostgres) -and ($depText -match 'psycopg|asyncpg|sqlalchemy|django|prisma|"pg"|sequelize|typeorm|alembic')

$migrate = ""
if (Get-ChildItem $Project -Recurse -Depth 2 -Filter alembic.ini -ErrorAction SilentlyContinue | Select-Object -First 1) { $migrate = "alembic upgrade head" }
elseif (Get-ChildItem $Project -Recurse -Depth 2 -Filter manage.py -ErrorAction SilentlyContinue | Select-Object -First 1) { $migrate = "python manage.py migrate --noinput" }

if (-not (Test-Path "$Project\docker-compose.prod.yml")) {
  Say "Создаю docker-compose.prod.yml"
  $y = "# Прод на сервере. Образы собирает GitHub Actions, тег = SHA коммита.`n"
  $y += "# Порты слушают только 127.0.0.1 — наружу их отдаёт общий nginx (add-site).`n"
  $y += "services:`n"
  if ($usePg) {
    $y += @"
  postgres:
    image: postgres:16-alpine
    restart: unless-stopped
    environment:
      POSTGRES_USER: `${POSTGRES_USER}
      POSTGRES_PASSWORD: `${POSTGRES_PASSWORD}
      POSTGRES_DB: `${POSTGRES_DB}
    volumes:
      - pgdata:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U `${POSTGRES_USER}"]
      interval: 5s
      timeout: 5s
      retries: 10
    networks: [app]

"@
  }
  foreach ($s in $services) {
    $y += "  $($s.Name):`n"
    $y += "    image: `${IMAGE_PREFIX}-$($s.Name):`${TAG}`n"
    $y += "    restart: unless-stopped`n"
    if (-not $s.Static) { $y += "    env_file: .env`n" }
    if ($usePg -and -not $s.Static) { $y += "    depends_on:`n      postgres:`n        condition: service_healthy`n" }
    $y += "    ports:`n      - `"127.0.0.1:`${$($s.Var):-$($s.HostPort)}:$($s.CPort)`"`n"
    $y += "    networks: [app]`n`n"
  }
  $y += "networks:`n  app:`n"
  if ($usePg) { $y += "`nvolumes:`n  pgdata:`n" }
  Write-Utf8 "$Project\docker-compose.prod.yml" $y
} else { Warn "docker-compose.prod.yml уже есть — не трогаю (образы должны быть `${IMAGE_PREFIX}-<сервис>:`${TAG})" }

# --- 3. .env ---
$healthPort = if ($backend) { $backend.HostPort } elseif ($front) { $front.HostPort } else { 8000 }
$envLines = @("PROJECT_NAME=$($Repo.ToLower())")
foreach ($s in $services) { $envLines += "$($s.Var)=$($s.HostPort)" }
$envLines += "HEALTH_URL=http://127.0.0.1:$healthPort/health", "MIGRATE_CMD=$migrate"
if ($backend) { $envLines += "MIGRATE_SERVICE=$($backend.Name)" }
if ($usePg) { $envLines += "POSTGRES_USER=app", "POSTGRES_DB=app", "POSTGRES_PASSWORD=__PASSWORD__", "DATABASE_URL=postgresql://app:__PASSWORD__@postgres:5432/app" }
$envLines += "# Оповещения о падении деплоя (необязательно)", "TELEGRAM_BOT_TOKEN=", "TELEGRAM_CHAT_ID=", "ALERT_WEBHOOK="
$envTemplate = ($envLines -join "`n") + "`n"
if (-not (Test-Path "$Project\.env.example")) { Write-Utf8 "$Project\.env.example" ($envTemplate -replace '__PASSWORD__', 'change-me') }
else { Warn ".env.example уже есть — сверьте его с .env.production" }
if (-not (Test-Path "$Project\.env.production")) {
  $pw = -join ((48..57) + (65..90) + (97..122) | Get-Random -Count 32 | ForEach-Object { [char]$_ })
  Write-Utf8 "$Project\.env.production" ($envTemplate -replace '__PASSWORD__', $pw)
  Say ".env.production создан (секреты прода, в git не попадёт)"
}
$gi = "$Project\.gitignore"
$giText = if (Test-Path $gi) { Get-Content $gi -Raw } else { "" }
if ($giText -and -not $giText.EndsWith("`n")) { Add-Content $gi "" }
foreach ($line in @(".env", ".env.production", "*.bak")) {
  if ($giText -notmatch "(?m)^$([regex]::Escape($line))\s*$") { Add-Content $gi $line }
}

# --- 4. SSH-ключ ---
if (-not (Test-Path $KeyPath)) {
  Say "Создаю ключ $KeyPath"
  New-Item -ItemType Directory -Force (Split-Path $KeyPath) | Out-Null
  if ($PSVersionTable.PSVersion.Major -ge 7) { ssh-keygen -t ed25519 -N "" -C "cicd-deploy" -f $KeyPath | Out-Null }
  else { ssh-keygen -t ed25519 -N '""' -C "cicd-deploy" -f $KeyPath | Out-Null }
  if (-not (Test-Path $KeyPath)) { throw "Не удалось создать ключ $KeyPath" }
}
$pub = (Get-Content "$KeyPath.pub" -Raw).Trim()

# --- 5. GitHub ---
if (-not $SkipGitHub) {
  if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { Warn "gh не установлен (https://cli.github.com) — секреты задайте вручную, см. README" }
  else {
    gh auth status 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Warn "gh не авторизован: выполните 'gh auth login' и запустите снова" }
    else {
      Say "Секреты GitHub для $Slug"
      Get-Content $KeyPath -Raw | gh secret set SSH_KEY -R $Slug
      gh secret set SSH_HOST -R $Slug -b $ServerHost
      if ($SshUser -ne "deploy") { gh secret set SSH_USER -R $Slug -b $SshUser }
      if ($SshPort -ne 22) { gh secret set SSH_PORT -R $Slug -b "$SshPort" }
      $tok = $env:GHCR_TOKEN
      if (-not $tok) {
        Write-Host "  GHCR_TOKEN: classic-токен GitHub с правом read:packages — https://github.com/settings/tokens/new?scopes=read:packages"
        $sec = Read-Host "  Вставьте токен (Enter — пропустить)" -AsSecureString
        $tok = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
      }
      if ($tok) { gh secret set GHCR_TOKEN -R $Slug -b $tok } else { Warn "GHCR_TOKEN не задан — позже: gh secret set GHCR_TOKEN -R $Slug" }

      Say "Environment production, squash merge, защита main"
      gh api -X PUT "repos/$Slug/environments/production" --silent 2>$null
      gh repo edit $Slug --enable-squash-merge --delete-branch-on-merge 2>$null | Out-Null
      $prot = '{"required_status_checks":{"strict":true,"contexts":["ci / lint","ci / typecheck","ci / unit-tests","ci / integration-tests"]},"enforce_admins":false,"required_pull_request_reviews":{"required_approving_review_count":0},"restrictions":null}'
      $prot | gh api -X PUT "repos/$Slug/branches/main/protection" --input - --silent 2>$null
      if ($LASTEXITCODE -ne 0) { Warn "Защиту main включить не удалось (у приватных репо на бесплатном плане её нет) — CI всё равно работает" }
    }
  }
}

# --- 6. сервер ---
if (-not $SkipServer) {
  $sshArgs = @("-i", $KeyPath, "-p", "$SshPort", "-o", "StrictHostKeyChecking=accept-new", "-o", "BatchMode=yes", "$SshUser@$ServerHost")
  ssh @sshArgs "mkdir -p /opt/$Repo/backups && test -f /opt/$Repo/.env" 2>$null
  if ($LASTEXITCODE -eq 1) {
    Say "Кладу .env на сервер -> /opt/$Repo/.env"
    scp -i $KeyPath -P $SshPort -o BatchMode=yes "$Project\.env.production" "${SshUser}@${ServerHost}:/opt/$Repo/.env"
    ssh @sshArgs "chmod 600 /opt/$Repo/.env"
  } elseif ($LASTEXITCODE -eq 0) { Say ".env на сервере уже есть — не перезаписываю" }
  else {
    Warn "Нет SSH-доступа $SshUser@$ServerHost. Подготовьте сервер (один раз, от root):"
    Write-Host "  curl -fsSL $KitRaw/server/setup-server.sh | sudo bash -s -- `"$pub`""
    Warn "и запустите установщик снова."
  }
}

Write-Host ""
Say "Готово. Дальше:"
Write-Host "  git checkout -b ci-cd; git add -A; git commit -m 'CI/CD'; git push -u origin ci-cd"
Write-Host "  -> PR в main -> 4 зелёные проверки -> Squash and merge -> автодеплой"
if ($Domain -and $front) {
  $bp = if ($backend -and $backend -ne $front) { " $($backend.HostPort)" } else { "" }
  Write-Host "  Домен (один раз): ssh -i $KeyPath $SshUser@$ServerHost sudo add-site $Domain $($front.HostPort)$bp"
}
Write-Host "  Сервисы на сервере:"
foreach ($s in $services) { Write-Host ("    {0,-10} 127.0.0.1:{1}" -f $s.Name, $s.HostPort) }
Write-Host "  Приложение должно отвечать 200 на /health."
