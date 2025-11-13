#!/usr/bin/env bash
set -Eeuo pipefail

# ============ إعدادات أساسية ============
FF="/opt/ffactory"
STACK="$FF/stack"
COMPOSE="$STACK/docker-compose.complete.yml"
ENV="$STACK/.env"
PROJECT="ffactory"
LOGS="$FF/logs"
TS="$(date +%Y%m%d_%H%M%S)"
LOG="$LOGS/fix_run_${TS}.log"

mkdir -p "$LOGS"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log(){  echo -e "${GREEN}[$(date +%H:%M:%S)]${NC} $*" | tee -a "$LOG"; }
warn(){ echo -e "${YELLOW}[!]${NC} $*"              | tee -a "$LOG"; }
die(){  echo -e "${RED}[x]${NC} $*"                | tee -a "$LOG"; exit 1; }

# استخدم docker compose اللى متوفر
dcompose() {
  if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
    docker compose "$@"
  elif command -v docker-compose >/dev/null 2>&1; then
    docker-compose "$@"
  else
    die "Docker Compose غير مثبت."
  fi
}

[[ $EUID -eq 0 ]] || die "لازم تشغّل السكربت كـ root"
command -v docker >/dev/null || die "Docker غير مثبت"
[[ -f "$COMPOSE" ]] || die "ملف compose غير موجود: $COMPOSE"

# ============ 1) إصلاح ملف الـ YAML (BOM/CRLF/Tabs) ============
log "إصلاح تنسيق YAML: إزالة BOM/CRLF واستبدال Tabs بمسافات…"
# إزالة BOM لو موجود
# shellcheck disable=SC1003
printf 'إزالة BOM (لو موجود)…\n' >> "$LOG"
# استخدم awk لحذف BOM بأمان
awk 'NR==1{sub(/^\xef\xbb\xbf/,"")}{print}' "$COMPOSE" > "${COMPOSE}.nobom"
mv -f "${COMPOSE}.nobom" "$COMPOSE"

# إزالة CRLF
sed -i 's/\r$//' "$COMPOSE"
# استبدال التاب بمسافتين
sed -i 's/\t/  /g' "$COMPOSE"
# حذف مسافات زائدة في نهاية السطور
sed -i 's/[[:space:]]\+$//' "$COMPOSE"

# ============ 2) ضمان متغيرات .env الأساسية ============
log "التأكد من .env ووجود المتغيرات الأساسية (خصوصًا FF)…"
mkdir -p "$STACK"
touch "$ENV"

ensure_env(){
  local key="$1" val="$2"
  if grep -qE "^${key}=" "$ENV"; then
    return 0
  else
    echo "${key}=${val}" >> "$ENV"
  fi
}

ensure_env "FF" "$FF"
ensure_env "TZ" "Asia/Kuwait"
ensure_env "COMPOSE_PROJECT_NAME" "$PROJECT"

# إصلاح CRLF داخل .env برضه
sed -i 's/\r$//' "$ENV"

# ============ 3) فحص الـ compose بعد توسيع المتغيرات ============
log "فحص صيغة docker compose (config)…"
if ! dcompose --env-file "$ENV" -f "$COMPOSE" config >/dev/null 2>>"$LOG"; then
  warn "فيه مشكلة في الـ YAML… محاولة فحص سريعة للسطر 1-20:"
  nl -ba "$COMPOSE" | sed -n '1,20p' | tee -a "$LOG"
  die "فشل فحص config. راجع اللوج: $LOG"
fi
log "✅ الصيغة سليمة."

# ============ 4) إطفاء القديم وتشغيل الجديد ============
log "إطفاء أي بقايا قديمة…"
dcompose --env-file "$ENV" -p "$PROJECT" -f "$COMPOSE" down --remove-orphans || true

log "تشغيل الستاك مع Build…"
DOCKER_BUILDKIT=1 dcompose --env-file "$ENV" -p "$PROJECT" -f "$COMPOSE" up -d --build --remove-orphans

# ============ 5) انتظار واجهة الـ UI ثم فحص ============
# حاول معرفة البورت من .env وإلا خليه 3001
FRONTEND_PORT="$(grep -E '^FRONTEND_PORT=' "$ENV" | cut -d= -f2 || true)"
FRONTEND_PORT="${FRONTEND_PORT:-3001}"

log "انتظار واجهة الـ UI على 127.0.0.1:${FRONTEND_PORT} (حتى 60 ثانية)…"
ok=0
for i in {1..30}; do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${FRONTEND_PORT}/" || true)"
  if [[ "$code" =~ ^(200|301|302)$ ]]; then ok=1; break; fi
  sleep 2
done

log "ملخص الحاويات:"
dcompose -p "$PROJECT" -f "$COMPOSE" ps | tee -a "$LOG"

if [[ "$ok" == "1" ]]; then
  log "🎉 الواجهة شغّالة: http://127.0.0.1:${FRONTEND_PORT}/"
else
  warn "الواجهة لسه ما ردّتش بكود 200/301/302. اطّلع على لوج Nginx داخل الحاوية:"
  warn "docker logs ffactory_frontend_dashboard --tail=100"
fi

log "تم. اللوج الكامل: $LOG"
