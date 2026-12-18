#!/usr/bin/env bash
# Универсальные проверки CI. Использование: check.sh lint|typecheck|unit|integration
# Ищет Python (pyproject.toml / requirements.txt) и Node (package.json)
# в корне репозитория и в папках первого уровня.
set -euo pipefail

STAGE="${1:?usage: check.sh lint|typecheck|unit|integration}"
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$ROOT"
COVERAGE_MIN="${COVERAGE_MIN:-60}"

# Свой сценарий этапа имеет приоритет
if [ -f ".cicd/hooks/$STAGE.sh" ]; then
  echo "==> .cicd/hooks/$STAGE.sh"
  exec bash ".cicd/hooks/$STAGE.sh"
fi

is_py()   { [ -f "$1/pyproject.toml" ] || [ -f "$1/requirements.txt" ]; }
is_node() { [ -f "$1/package.json" ]; }
has_dep() { node -e "const p=require('./package.json');const d={...p.dependencies,...p.devDependencies};process.exit(d['$1']?0:1)" 2>/dev/null; }
has_eslint_cfg() { ls .eslintrc* eslint.config.* >/dev/null 2>&1 || node -e "process.exit(require('./package.json').eslintConfig?0:1)" 2>/dev/null; }
has_script() { node -e "const p=require('./package.json');process.exit((p.scripts||{})['$1']?0:1)" 2>/dev/null; }

py_install() {
  python -m pip install -q --upgrade pip
  if [ -f requirements.txt ]; then pip install -q -r requirements.txt; fi
  for f in requirements-dev.txt requirements_dev.txt dev-requirements.txt; do
    if [ -f "$f" ]; then pip install -q -r "$f"; fi
  done
  if [ -f pyproject.toml ] && [ ! -f requirements.txt ]; then
    pip install -q -e ".[dev]" 2>/dev/null || pip install -q -e . 2>/dev/null || true
  fi
  pip install -q ruff mypy pytest pytest-cov
}

node_install() {
  if [ -f package-lock.json ]; then
    npm ci --no-audit --no-fund || {
      echo "::warning::$(pwd): package-lock.json не совпадает с package.json — npm install (обновите lock-файл)"
      npm install --no-audit --no-fund
    }
  else npm install --no-audit --no-fund; fi
}

# pytest: код 5 = тесты не найдены -> предупреждение, не падение
run_pytest() {
  set +e; python -m pytest "$@"; rc=$?; set -e
  if [ $rc -eq 5 ]; then echo "::warning::pytest: тесты не найдены в $(pwd)"; return 0; fi
  return $rc
}

python_stage() {
  py_install
  case "$STAGE" in
    lint)        ruff check . ;;
    typecheck)   mypy . --ignore-missing-imports --exclude '(^|/)(\.venv|venv|node_modules|migrations|alembic)/' ;;
    unit)        run_pytest -m "not integration" --cov=. --cov-report=term-missing --cov-fail-under="$COVERAGE_MIN" ;;
    integration) run_pytest -m integration ;;
  esac
}

node_stage() {
  node_install
  case "$STAGE" in
    lint)
      if has_script lint; then npm run lint   # свой скрипт lint — только он
      else
        if has_dep eslint || has_eslint_cfg; then
          if [ -d src ]; then npx eslint src; else npx eslint .; fi
        else echo "  (eslint не настроен — пропуск)"; fi
        if has_dep prettier; then
          if [ -d src ]; then npx prettier --check src; else npx prettier --check .; fi
        fi
      fi ;;
    typecheck)
      if has_script typecheck; then npm run typecheck
      elif [ -f tsconfig.json ]; then npx tsc --noEmit
      else echo "  (нет tsconfig.json — пропуск)"; fi ;;
    unit)
      if has_dep vitest; then
        if has_dep @vitest/coverage-v8 || has_dep @vitest/coverage-istanbul; then
          npx vitest run --coverage \
            --coverage.thresholds.lines="$COVERAGE_MIN" --coverage.thresholds.statements="$COVERAGE_MIN"
        else
          echo "::warning::нет @vitest/coverage-v8 — покрытие не проверяется"
          npx vitest run
        fi
      elif has_script test; then npm test
      else echo "  (тестов нет — пропуск)"; fi ;;
    integration)
      if has_script test:integration; then npm run test:integration
      else echo "  (нет скрипта test:integration — пропуск)"; fi ;;
  esac
}

found=0
for d in . */; do
  d="${d%/}"
  case "$d" in node_modules|.git|.github|.cicd|deploy|venv|.venv) continue ;; esac
  if is_py "$d"; then
    found=1; echo "==> [$STAGE] python: $d"
    (cd "$d" && python_stage)
  fi
  if is_node "$d"; then
    found=1; echo "==> [$STAGE] node: $d"
    (cd "$d" && node_stage)
  fi
done

if [ $found -eq 0 ]; then
  echo "::warning::Python/Node-код не найден — этап $STAGE пропущен. Добавьте .cicd/hooks/$STAGE.sh"
fi
echo "==> $STAGE: OK"
