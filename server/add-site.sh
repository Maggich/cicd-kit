#!/usr/bin/env bash
# Подключает домен проекта к общему nginx на сервере и выпускает TLS (Let's Encrypt).
#   sudo add-site <домен> <порт-фронта> [<порт-бэкенда>] [<email>]
# Без бэкенда весь трафик идёт на первый порт.
# С бэкендом: /api/ и /health -> бэкенд, остальное -> фронт.
set -euo pipefail
DOMAIN="${1:?usage: add-site <domain> <front_port> [backend_port] [email]}"
FRONT="${2:?front port}"
BACK="${3:-}"
EMAIL="${4:-}"

[[ "$DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "bad domain"; exit 1; }
[[ "$FRONT" =~ ^[0-9]+$ ]] || { echo "bad port"; exit 1; }
[[ -z "$BACK" || "$BACK" =~ ^[0-9]+$ ]] || { echo "bad port"; exit 1; }

CONF="/etc/nginx/sites-available/$DOMAIN.conf"
{
  echo "server {"
  echo "  listen 80;"
  echo "  server_name $DOMAIN;"
  echo "  client_max_body_size 25m;"
  if [ -n "$BACK" ]; then
    for loc in /api/ /health; do
      echo "  location $loc {"
      echo "    proxy_pass http://127.0.0.1:$BACK;"
      echo "    proxy_set_header Host \$host;"
      echo "    proxy_set_header X-Real-IP \$remote_addr;"
      echo "    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;"
      echo "    proxy_set_header X-Forwarded-Proto \$scheme;"
      echo "  }"
    done
  fi
  echo "  location / {"
  echo "    proxy_pass http://127.0.0.1:$FRONT;"
  echo "    proxy_http_version 1.1;"
  echo "    proxy_set_header Upgrade \$http_upgrade;"
  echo "    proxy_set_header Connection \"upgrade\";"
  echo "    proxy_set_header Host \$host;"
  echo "    proxy_set_header X-Real-IP \$remote_addr;"
  echo "    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;"
  echo "    proxy_set_header X-Forwarded-Proto \$scheme;"
  echo "  }"
  echo "}"
} > "$CONF"

ln -sf "$CONF" "/etc/nginx/sites-enabled/$DOMAIN.conf"
nginx -t
systemctl reload nginx

if [ -n "$EMAIL" ]; then
  certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" --redirect
else
  certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email --redirect
fi
echo "https://$DOMAIN готов"
