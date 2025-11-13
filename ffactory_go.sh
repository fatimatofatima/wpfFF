#!/usr/bin/env bash
set -Eeuo pipefail

# ======================================
# FFactory GO (جمع/تشغيل/تصليح سريع)
# - تشغيل compose مرة واحدة بدون تكرار
# - اكتشاف بورت الواجهة الفعلي تلقائياً
# - إعداد Nginx + BasicAuth على نفس البورت
# - تصليح 502 لو حصل تضارب بورتات
# ======================================

# ---- إعدادات افتراضية (تقدر تغيّرها من CLI) ----
PROJECT="ffactory"
ROOT="/opt/ffactory"
STACK="$ROOT/stack"
LOGS="$ROOT/logs"
SITE="/etc/nginx/sites-available/ffactory.conf"
HTPASS="/etc/nginx/.ffactory_htpasswd"
DEFAULT_UI_OVERRIDE="$STACK/ui_local.auto.yml"

DOMAIN=""                     # --domain example.com (اختياري)
BASIC_USER="admin"            # --user
BASIC_PASS="Aa100200@@"       # --pass  (الافتراضي اللي طلبته)
FORCE_REBUILD=0               # --rebuild
NO_AUTH=0                     # --no-auth لتعطيل البايسك أوث
TIMEOUT_SECS=120              # أقصى وقت انتظار للواجهة

# ---- CLI ----
while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain)   DOMAIN="$2"; shift 2 ;;
    --user)     BASIC_USER="$2"; shift 2 ;;
    --pass)     BASIC_PASS="$2"; shift 2 ;;
    --no-auth)  NO_AUTH=1; shift ;;
    --rebuild)  FORCE_REBUILD=1; shift ;;
    *) echo "Arg غير معروف: $1"; exit 1 ;;
  esac
done

# ---- أدوات ----
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log(){ echo -e "${GREEN}[$(date +%H:%M:%S)]${NC} $*"; }
warn(){ echo -e "${YELLOW}[!] $*${NC}"; }
err(){ echo -e "${RED}[x] $*${NC}"; exit 1; }
trap 'err "فشل عند السطر $LINENO"' ERR

need_root(){ [[ $EUID -eq 0 ]] || err "شغّل كـ root"; }
has(){ command -v "$1" >/dev/null 2>&1; }
pub_ip(){ hostname -I 2>/dev/null | tr " " "\n" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || echo "SERVER_IP"; }
http_ok(){ curl -s -o /dev/null -w '%{http_code}' --max-time 2 --connect-timeout 1 "$1"; }

need_root
has docker || err "Docker غير مثبّت"
docker compose version >/dev/null 2>&1 || err "Docker Compose plugin غير متاح"
install -d -m 755 "$STACK" "$LOGS"

# ---- اكتشاف ملفات compose ----
FILES=()
if [[ -f "$STACK/docker-compose.ultimate.yml" ]]; then
  FILES+=("$STACK/docker-compose.ultimate.yml")
  [[ -f "$STACK/docker-compose.override.yml" ]] && FILES+=("$STACK/docker-compose.override.yml")
  FLAVOR="ultimate"
elif [[ -f "$STACK/stack.yml" && -f "$STACK/apis.yml" && -f "$STACK/analytics.yml" && -f "$STACK/ui.yml" ]]; then
  FILES+=("$STACK/stack.yml" "$STACK/apis.yml" "$STACK/analytics.yml" "$STACK/ui.yml")
  FLAVOR="legacy"
else
  err "لم أجد ملفات compose في $STACK — شغّل مُثبّت المشروع أولًا."
fi
log "وضع الملفات: $FLAVOR"

# ---- down مرة واحدة ثم up مرة واحدة (بدون حلقات) ----
log "إيقاف أي بقايا قديمة…"
docker compose -p "$PROJECT" $(printf ' -f %q' "${FILES[@]}") down --remove-orphans || true

log "تشغيل الخدمات…"
export DOCKER_BUILDKIT=1
if [[ $FORCE_REBUILD -eq 1 ]]; then
  docker compose -p "$PROJECT" $(printf ' -f %q' "${FILES[@]}") up -d --build --remove-orphans
else
  docker compose -p "$PROJECT" $(printf ' -f %q' "${FILES[@]}") up -d --remove-orphans
fi

# ---- تحديد اسم حاوية الواجهة ----
FE_SVC="$(docker compose -p "$PROJECT" -f "${FILES[0]}" ps --services 2>/dev/null | grep -E '^frontend-dashboard$' || true)"
[[ -z "$FE_SVC" ]] && FE_SVC="frontend-dashboard"
FE_CTN="$(docker ps --format '{{.Names}}' | grep -m1 -E "^${PROJECT}_${FE_SVC}(_[0-9]+)?$" || true)"
[[ -z "$FE_CTN" ]] && err "لم أجد حاوية الواجهة (${PROJECT}_${FE_SVC})."

# ---- إيجاد البورت الفعلي على المضيف للواجهة (ترجيح 127.0.0.1 إن وُجد) ----
pick_ui_port(){
  local prefer="80/tcp 3000/tcp"
  local map ports hostip hostport chosen=""
  map="$(docker inspect -f '{{json .NetworkSettings.Ports}}' "$FE_CTN" | tr -d '{}' | tr ',' '\n')"
  # جرّب 127.0.0.1 أولاً
  for p in $prefer; do
    hostport="$(docker inspect -f "{{(index .NetworkSettings.Ports \"$p\" 0).HostPort}}" "$FE_CTN" 2>/dev/null || true)"
    hostip="$(docker inspect -f "{{(index .NetworkSettings.Ports \"$p\" 0).HostIp}}"   "$FE_CTN" 2>/dev/null || true)"
    if [[ -n "${hostport:-}" ]]; then
      if [[ "$hostip" == "127.0.0.1" ]]; then echo "127.0.0.1:$hostport"; return 0; fi
      chosen="$hostip:$hostport"
    fi
  done
  # لو مفيش لوكل، خُد أي ماب موجود
  if [[ -n "$chosen" ]]; then echo "$chosen"; return 0; fi
  return 1
}

UPSTREAM="$(pick_ui_port || true)"

# ---- انتظر الواجهة (مرة واحدة فقط) أو أصلحها لو ما ردّتش ----
start_ts=$(date +%s)
fix_applied=0

try_url(){
  local url="$1"
  local code; code="$(http_ok "$url")" || code="000"
  [[ "$code" =~ ^(200|301|302)$ ]] && return 0 || return 1
}

ensure_ui_up(){
  local url
  if [[ -n "$UPSTREAM" ]]; then
    url="http://${UPSTREAM}/"
    log "اختبار الواجهة على ${url}"
    if try_url "$url"; then return 0; fi
  fi

  # خطة إصلاح: اربط بورت محلي ثابت 127.0.0.1:3001 إلى بورت داخلي 80 (ولو فشل نجرب 3000)
  local WANT="127.0.0.1:3001"
  log "تفعيل أوفررايد محلي على $WANT …"
  cat > "$DEFAULT_UI_OVERRIDE" <<YML
services:
  ${FE_SVC}:
    ports:
      - "${WANT}:80"
YML
  FILES+=("$DEFAULT_UI_OVERRIDE")
  docker compose -p "$PROJECT" $(printf ' -f %q' "${FILES[@]}") up -d --remove-orphans
  fix_applied=1
  UPSTREAM="${WANT}"

  # لو 80 جوّه مش سامع، جرّب 3000
  sleep 2
  if ! try_url "http://${UPSTREAM}/"; then
    warn "المنفذ الداخلي 80 لم يرد — التحويل إلى 3000 داخل الحاوية…"
    cat > "$DEFAULT_UI_OVERRIDE" <<YML
services:
  ${FE_SVC}:
    ports:
      - "${WANT}:3000"
YML
    docker compose -p "$PROJECT" $(printf ' -f %q' "${FILES[@]}") up -d --remove-orphans
  fi

  # انتظار حتى الجاهزية أو انتهاء المهلة
  while (( $(date +%s) - start_ts < TIMEOUT_SECS )); do
    if try_url "http://${UPSTREAM}/"; then return 0; fi
    sleep 2
  done
  return 1
}

log "انتظار جاهزية الواجهة…"
if ! ensure_ui_up; then
  err "الواجهة لم تصبح جاهزة خلال ${TIMEOUT_SECS} ثانية."
fi

# ---- إعداد/تحديث Nginx + BasicAuth على نفس البورت المختار ----
if ! has nginx; then
  log "تثبيت Nginx…"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >/dev/null
  apt-get install -y nginx apache2-utils >/dev/null
fi

SERVER_NAME="${DOMAIN:-_}"

if [[ $NO_AUTH -eq 0 ]]; then
  umask 077
  htpasswd -bc "$HTPASS" "$BASIC_USER" "$BASIC_PASS" >/dev/null
  AUTH='auth_basic "FFactory"; auth_basic_user_file '"$HTPASS"';'
else
  AUTH='auth_basic off;'
fi

cat > "$SITE" <<NG
server {
  listen 80;
  server_name $SERVER_NAME;

  # صحة بلا أوث
  location = /__healthz {
    default_type text/plain;
    return 200 "ok";
    auth_basic off;
  }

  $AUTH

  location / {
    proxy_pass http://${UPSTREAM};
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
  }
}
NG

ln -sf "$SITE" /etc/nginx/sites-enabled/ffactory.conf
nginx -t
systemctl enable --now nginx >/dev/null
systemctl reload nginx

# ---- فحوصات نهائية ----
IP="$(pub_ip)"
log "فحوصات Nginx:"
code_root="$(http_ok "http://${IP}/")"
code_health="$(http_ok "http://${IP}/__healthz")"
if [[ $NO_AUTH -eq 0 ]]; then
  log "  GET / (بدون أوث): ${code_root} (متوقع 401)"
  code_auth="$(curl -s -o /dev/null -w '%{http_code}' -u "${BASIC_USER}:${BASIC_PASS}" "http://${IP}/")"
  log "  GET / (مع أوث): ${code_auth} (متوقع 200/301/302)"
else
  log "  GET / : ${code_root} (متوقع 200/301/302)"
fi
log "  GET /__healthz : ${code_health} (متوقع 200)"

echo
log "تم التشغيل ✅ — الوصول:"
if [[ $NO_AUTH -eq 0 ]]; then
  echo "  http://${IP}/   (user: ${BASIC_USER})"
else
  echo "  http://${IP}/"
fi
echo "محلياً: http://${UPSTREAM}/"
[[ $fix_applied -eq 1 ]] && echo "ملاحظة: تم تطبيق أوفررايد بورت محلي لتفادي التعارض."

# نقاط صحة اختيارية
echo
echo "نقاط صحة داخلية:"
echo "  http://127.0.0.1:${INVESTIGATION_API_PORT:-8080}/health"
echo "  http://127.0.0.1:${ANALYTICS_PORT:-8090}/health"
echo "  http://127.0.0.1:${FEEDBACK_API_PORT:-8070}/health"
echo "  http://127.0.0.1:7474/   (Neo4j UI)"
echo "  http://127.0.0.1:9001/   (MinIO console)"
