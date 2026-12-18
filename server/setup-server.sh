#!/usr/bin/env bash
# Разовая подготовка сервера (Ubuntu 22.04/24.04). Запуск от root, одной командой:
#   curl -fsSL https://raw.githubusercontent.com/Maggich/cicd-kit/v1/server/setup-server.sh | sudo bash -s -- "ssh-ed25519 AAAA..."
# Ставит Docker + compose, nginx, certbot, ufw; создаёт пользователя deploy с доступом к docker
# и командой add-site через sudo. Проекты живут в /opt/<имя-репозитория>.
set -euo pipefail
PUBKEY="${1:?usage: setup-server.sh \"ssh-ed25519 AAAA... deploy\"}"

export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y ca-certificates curl gnupg nginx certbot python3-certbot-nginx ufw

if ! command -v docker >/dev/null; then
  curl -fsSL https://get.docker.com | sh
fi
systemctl enable --now docker nginx

id deploy >/dev/null 2>&1 || useradd -m -s /bin/bash deploy
usermod -aG docker deploy
install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
touch /home/deploy/.ssh/authorized_keys
grep -qF "$PUBKEY" /home/deploy/.ssh/authorized_keys || echo "$PUBKEY" >> /home/deploy/.ssh/authorized_keys
chown deploy:deploy /home/deploy/.ssh/authorized_keys
chmod 600 /home/deploy/.ssh/authorized_keys

install -d -o deploy -g deploy /opt

KIT_RAW="${KIT_RAW:-https://raw.githubusercontent.com/Maggich/cicd-kit/v1}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo /nonexistent)"
if [ -f "$SCRIPT_DIR/add-site.sh" ]; then
  install -m 755 "$SCRIPT_DIR/add-site.sh" /usr/local/bin/add-site
else
  curl -fsSL "$KIT_RAW/server/add-site.sh" -o /usr/local/bin/add-site
  chmod 755 /usr/local/bin/add-site
fi
echo "deploy ALL=(root) NOPASSWD: /usr/local/bin/add-site" > /etc/sudoers.d/deploy-add-site
chmod 440 /etc/sudoers.d/deploy-add-site

ufw allow OpenSSH
ufw allow 'Nginx Full'
ufw --force enable

echo "Готово. Проверьте вход: ssh deploy@<IP сервера>"
