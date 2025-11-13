#!/usr/bin/env bash
set -Eeuo pipefail

UI_HOST_PORT="${UI_HOST_PORT:-3001}"            # بورت داخلي محلي للواجهة
UI_DIR="/opt/ffactory/apps/frontend-dashboard/html"
STACK_DIR="/opt/ffactory/stack"
SITE="/etc/nginx/sites-available/ffactory.conf"

echo "[*] صنع مجلد الواجهة الثابتة"
install -d -m 755 "$UI_DIR"

echo "[*] كتابة index.html بسيطة"
cat >"$UI_DIR/index.html" <<'HTML'
<!doctype html>
<html lang="ar" dir="rtl">
<head>
  <meta charset="utf-8">
  <title>FFactory – لوحة التحكم</title>
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <style>
    body{font-family:sans-serif;margin:40px;line-height:1.7}
    code{background:#eee;padding:.1em .3em;border-radius:3px}
    a{text-decoration:none}
  </style>
</head>
<body>
  <h1>لوحة FFactory</h1>
  <p>المنظومة شغّالة ✅</p>
  <ul>
    <li><a href="/api/health" target="_blank">/api/health</a></li>
    <li><a href="/analytics/health" target="_blank">/analytics/health</a></li>
    <li><a href="/feedback/health" target="_blank">/feedback/health</a></li>
  </ul>
</body>
</html>
HTML

echo "[*] كتابة أوفررايد للواجهة لربطها على 127.0.0.1:${UI_HOST_PORT}"
cat >"${STACK_DIR}/ui_localhost.yml" <<YML
services:
  frontend-dashboard:
    ports:
      - "127.0.0.1:${UI_HOST_PORT}:80"
    volumes:
      - ${UI_DIR}:/usr/share/nginx/html:ro
YML

echo "[*] تعديل proxy_pass في Nginx ليتجه إلى 127.0.0.1:${UI_HOST_PORT}"
if [[ -f "$SITE" ]]; then
  sed -i -E "s#(proxy_pass\s+http://127\.0\.0\.1:)[0-9]+;#\1${UI_HOST_PORT};#g" "$SITE" || true
fi

echo "[*] إعادة تشغيل الستاك مع الأوفررايد (مع إعادة إنشاء الواجهة)"
cd "$STACK_DIR"
docker compose -p ffactory \
  -f stack.yml -f apis.yml -f analytics.yml -f ui.yml -f ui_localhost.yml \
  --env-file .env up -d --force-recreate

echo "[*] اختبار بورت الواجهة الداخلي"
sleep 1
if curl -fsS "http://127.0.0.1:${UI_HOST_PORT}/" >/dev/null; then
  echo "OK: UI local http://127.0.0.1:${UI_HOST_PORT}/"
else
  echo "تحذير: لم أستطع الوصول لـ UI على 127.0.0.1:${UI_HOST_PORT}" >&2
fi

echo "[*] فحص Nginx ثم إعادة التحميل"
nginx -t && systemctl reload nginx

echo "[*] تلميحات اختبار من الخارج:"
echo " - بدون مصادقة: curl -I http://62.171.172.105/ | head -n1   # يجب 401"
echo " - صحة عامة:     curl -fsS http://62.171.172.105/__healthz   # يجب ok"
echo " - مع Auth:      curl -u USER:PASS -I http://62.171.172.105/ | head -n1  # يجب 200"
