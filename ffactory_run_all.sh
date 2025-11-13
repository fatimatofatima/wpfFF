#!/usr/bin/env bash
set -Eeuo pipefail

# =============================
# FFactory Smart Runner (All-in)
# - يشغّل المشروع بكل الخدمات
# - يضبط Nginx + Basic Auth
# - يتفادى تعارض المنافذ تلقائياً
# - يدعم تركيبة compose القديمة والجديدة
# =============================

# --------- CLI args ----------
DOMAIN=""           # example.com (اختياري)
BASIC_USER="admin"
BASIC_PASS=""
NO_NGINX=0          # --no-nginx لو تبيه بدون Nginx
PROJECT="ffactory"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain) DOMAIN="$2"; shift 2 ;;
    --user)   BASIC_USER="$2"; shift 2 ;;
    --pass)   BASIC_PASS="$2"; shift 2 ;;
    --no-nginx) NO_NGINX=1; shift ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

if [[ -z "$BASIC_PASS" && $NO_NGINX -eq 0 ]]; then
  echo "استعمال: $0 --user USER --pass 'PASSWORD' [--domain example.com] [--no-nginx]"
  exit 1
fi

# --------- utils ----------
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log(){ echo -e "${GREEN}[$(date +%H:%M:%S)]${NC} $*"; }
warn(){ echo -e "${YELLOW}[!] $*${NC}"; }
err(){ echo -e "${RED}[x] $*${NC}"; exit 1; }

trap 'err "فشل عند السطر $LINENO"' ERR

need_root(){ [[ $EUID -eq 0 ]] || err "شغّل كـ root"; }
has(){ command -v "$1" >/dev/null 2>&1; }
port_in_use(){ ss -ltn 2>/dev/null | awk '{print $4}' | grep -q ":$1\$"; }
free_port(){
  local start="${1:-3000}" end="${2:-3099}" p
  for p in $(seq "$start" "$end"); do
    if ! port_in_use "$p"; then echo "$p"; return 0; fi
  done
  return 1
}
pub_ip(){
  # أول IPv4 من hostname -I
  hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+' | head -n1
}

need_root

# --------- Pre-checks ----------
has docker || err "Docker غير مُثبّت"
docker compose version >/dev/null 2>&1 || err "Docker Compose plugin غير متاح (docker compose)"

# --------- Paths ----------
ROOT="/opt/ffactory"
STACK="$ROOT/stack"
LOGS="$ROOT/logs"
install -d -m 755 "$STACK" "$LOGS"

# --------- Detect compose flavor ----------
FILES=()
if [[ -f "$STACK/docker-compose.ultimate.yml" ]]; then
  FILES+=("$STACK/docker-compose.ultimate.yml")
  [[ -f "$STACK/docker-compose.override.yml" ]] && FILES+=("$STACK/docker-compose.override.yml")
  FLAVOR="ultimate"
elif [[ -f "$STACK/stack.yml" && -f "$STACK/apis.yml" && -f "$STACK/analytics.yml" && -f "$STACK/ui.yml" ]]; then
  FILES+=("$STACK/stack.yml" "$STACK/apis.yml" "$STACK/analytics.yml" "$STACK/ui.yml")
  FLAVOR="legacy"
else
  err "لم أجد ملفات compose. شغّل مُثبّت المشروع أولًا."
fi

log "وضع الملفات: $FLAVOR"

# --------- Read .env (إن وجد) ----------
ENV_FILE="$STACK/.env"
if [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC2046
  set -a; source "$ENV_FILE"; set +a
fi

# --------- احجز بورت داخلي للواجهة (Host bind) ----------
# سنربط واجهة الـ UI على 127.0.0.1:<LOCAL_UI_PORT> ثم Nginx يعرّضها للعالم على :80
DEFAULT_UI_PORT="${FRONTEND_PORT:-3000}"
if port_in_use "$DEFAULT_UI_PORT"; then
  warn "المنفذ $DEFAULT_UI_PORT مشغول. أبحث عن منفذ بديل…"
  LOCAL_UI_PORT="$(free_port 3000 3099)" || err "لا يوجد منفذ حر بين 3000-3099"
else
  LOCAL_UI_PORT="$DEFAULT_UI_PORT"
fi
log "ربط الواجهة على 127.0.0.1:${LOCAL_UI_PORT}"

# --------- اكتب أوفررايد صغير للواجهة (bind على 127.0.0.1) ----------
UI_OVERRIDE="$STACK/ui_local.auto.yml"
cat > "$UI_OVERRIDE" <<YML
services:
  frontend-dashboard:
    ports:
      - "127.0.0.1:${LOCAL_UI_PORT}:3000"
YML

# ضِفّه لقائمة الملفات
FILES+=("$UI_OVERRIDE")

# --------- Down قديم + Up جديد ----------
log "إيقاف أي بقايا قديمة…"
docker compose -p "$PROJECT" $(printf ' -f %q' "${FILES[@]}") down --remove-orphans || true

log "تشغيل الخدمات…"
docker compose -p "$PROJECT" $(printf ' -f %q' "${FILES[@]}") up -d --build --remove-orphans

# --------- انتظر استقرار أساسي ----------
sleep 5
docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'

# --------- Nginx (اختياري) ----------
if [[ $NO_NGINX -eq 0 ]]; then
  log "تجهيز Nginx + Basic Auth…"
  apt-get update -y >/dev/null
  DEBIAN_FRONTEND=noninteractive apt-get install -y nginx apache2-utils curl >/dev/null

  # htpasswd
  umask 077
  htpasswd -bc /etc/nginx/.ffactory_htpasswd "$BASIC_USER" "$BASIC_PASS" >/dev/null

  SERVER_NAME="${DOMAIN:-_}"

  # اكتب موقع Nginx (يفتح /__healthz بدون Auth، ويحمي الباقي)
  cat > /etc/nginx/sites-available/ffactory.conf <<NG
server {
  listen 80;
  server_name $SERVER_NAME;

  # صحة بدون auth
  location = /__healthz {
    default_type text/plain;
    return 200 "ok";
    auth_basic off;
  }

  # حماية باقي المسارات
  auth_basic "FFactory";
  auth_basic_user_file /etc/nginx/.ffactory_htpasswd;

  location / {
    proxy_pass http://127.0.0.1:${LOCAL_UI_PORT};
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

  ln -sf /etc/nginx/sites-available/ffactory.conf /etc/nginx/sites-enabled/ffactory.conf
  nginx -t
  systemctl enable --now nginx >/dev/null
  systemctl reload nginx

  # (اختياري) UFW
  if has ufw; then
    ufw allow 80/tcp >/dev/null || true
    # منفذ الواجهة محلي فقط (127.0.0.1)؛ غالبًا لا يحتاج قفل
  fi
fi

# --------- Health checks سريعة ----------
IP="$(pub_ip)"
[[ -z "$IP" ]] && IP="SERVER_IP"

log "فحوصات:"
set +e
curl -fsS "http://127.0.0.1:${LOCAL_UI_PORT}/" >/dev/null && log "UI (local) ✅" || warn "UI (local) ⚠️"
if [[ $NO_NGINX -eq 0 ]]; then
  code_noauth=$(curl -s -o /dev/null -w "%{http_code}" "http://${IP}/")
  code_health=$(curl -s -o /dev/null -w "%{http_code}" "http://${IP}/__healthz")
  code_auth=$(curl -s -o /dev/null -w "%{http_code}" -u "${BASIC_USER}:${BASIC_PASS}" "http://${IP}/")
  echo "  GET /            (بدون Auth) : ${code_noauth}"
  echo "  GET /__healthz   (بدون Auth) : ${code_health}"
  echo "  GET /            (مع Auth)   : ${code_auth}"
fi
set -e

echo
log "تم التشغيل 🎯"
echo "الوصول:"
if [[ $NO_NGINX -eq 0 ]]; then
  echo "  عبر Nginx (موصى به):  http://${IP}/   (user: ${BASIC_USER})"
else
  echo "  مباشر (محلي على السيرفر):  http://127.0.0.1:${LOCAL_UI_PORT}/"
fi

# ملخص سريع لبعض نقاط الصحة الداخلية (إن توفرت بيئياً)
echo
echo "بعض نقاط الصحة المعتادة (قد لا تكون كلها موجودة عندك):"
echo "  http://127.0.0.1:${INVESTIGATION_API_PORT:-8080}/health"
echo "  http://127.0.0.1:${ANALYTICS_PORT:-8090}/health"
echo "  http://127.0.0.1:${FEEDBACK_API_PORT:-8070}/health"
echo "  http://127.0.0.1:8060/health (orchestrator)"
echo "  http://127.0.0.1:7474/ (neo4j UI محلي)"
echo "  http://127.0.0.1:9001/ (MinIO console محلي)"

bash /root/ffactory_run_all.sh --user admin --pass 'كلمة_سر_قوية'
# (اختياري) مع دومين:
# bash /root/ffactory_run_all.sh --user admin --pass 'كلمة_سر' --domain example.com
