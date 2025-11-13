#!/usr/bin/env bash
set -Eeuo pipefail

USER="${1:-admin}"
PASS="${2:-}"
if [[ -z "$PASS" ]]; then
  echo "usage: $0 <username> <password>"
  exit 1
fi

apt-get update -y
DEBIAN_FRONTEND=noninteractive apt-get install -y nginx apache2-utils curl

# ملف كلمات المرور
umask 077
htpasswd -bc /etc/nginx/.ffactory_htpasswd "$USER" "$PASS"

# موقع Nginx بنفس البلوك المطلوب
cat >/etc/nginx/sites-available/ffactory.conf <<'NG'
server {
  listen 80;
  server_name _;

  # صحة بدون auth حتى لا تتكسر الهيلث
  location = /__healthz {
    default_type text/plain;
    return 200 "ok";
    auth_basic off;
  }

  # حماية باقي المسارات
  auth_basic "FFactory";
  auth_basic_user_file /etc/nginx/.ffactory_htpasswd;

  location / {
    proxy_pass http://127.0.0.1:3000;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
  }
}
NG

ln -sf /etc/nginx/sites-available/ffactory.conf /etc/nginx/sites-enabled/ffactory.conf
rm -f /etc/nginx/sites-enabled/default || true
nginx -t
systemctl enable --now nginx
systemctl reload nginx

# جدار ناري
if command -v ufw >/dev/null 2>&1; then
  ufw allow 80/tcp || true
  ufw deny 3000/tcp || true
fi

# اختبارات
echo "# expect 401 without auth"
curl -s -o /dev/null -w "%{http_code}\n" http://127.0.0.1/
echo "# expect ok"
curl -fsS http://127.0.0.1/__healthz || true
echo "# expect 200 with auth"
curl -s -u "$USER:$PASS" -o /dev/null -w "%{http_code}\n" http://127.0.0.1/
