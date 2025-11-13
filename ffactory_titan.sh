#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2086,SC2155
set -Eeuo pipefail

# ========================================================
# 🚀 FFactory TITAN+ — تثبيت/تشغيل/تصليح شامل + سدّ النواقص
# - يبني ultimate compose موحّد
# - يولّد .env آمن + DATA path
# - يعمل stubs لكل الخدمات الناقصة تلقائياً
# - up مرّة واحدة (بدون تكرار) + إصلاحات 502
# - يضبط Nginx أمامي مع BasicAuth (admin / Aa100200@@)
# - لا يقفل الشِل لو اتشغّل بالـ source (ينبّه بس)
# ========================================================

# — منع قفل الشِل لو اتعمل source بالخطأ —
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
  echo "[!] شغّل السكربت كأمر مستقل، مش بـ source:"
  echo "    bash ${BASH_SOURCE[0]}"; return 1
fi

# --- المسارات والثوابت ---
FF="/opt/ffactory"
APPS="$FF/apps"
STACK="$FF/stack"
SCRIPTS="$FF/scripts"
LOGS="$FF/logs"
DATA="$FF/data"
PROJECT="ffactory"
COMPOSE_MAIN="$STACK/docker-compose.ultimate.yml"
SITE="/etc/nginx/sites-available/ffactory.conf"
HTPASS="/etc/nginx/.ffactory_htpasswd"
FRONTEND_PORT_DEFAULT=3000
BASIC_USER_DEFAULT="admin"
BASIC_PASS_DEFAULT="Aa100200@@"

TS="$(date +%Y%m%d_%H%M%S)"
LOG_FILE="$LOGS/ffactory_titan_${TS}.log"

# --- ألوان ومسجلات ---
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
log(){  echo -e "${GREEN}[$(date +%H:%M:%S)]${NC} $*" | tee -a "$LOG_FILE"; }
warn(){ echo -e "${YELLOW}[!]${NC} $*"           | tee -a "$LOG_FILE"; }
err(){  echo -e "${RED}[x]${NC} $*"              | tee -a "$LOG_FILE"; exit 1; }

# --- أدوات صغيرة ---
has(){ command -v "$1" >/dev/null 2>&1; }
randhex(){
  local n="${1:-12}"
  if has openssl; then openssl rand -hex "$n"
  else hexdump -vn "$n" -e ' /1 "%02x"' /dev/urandom
  fi
}
pub_ip(){ hostname -I 2>/dev/null | tr " " "\n" | grep -E '^[0-9]+\.[0-9]+' | head -n1 || echo "SERVER_IP"; }
http_code(){ curl -s -o /dev/null -w '%{http_code}' --max-time 2 --connect-timeout 1 "$1" || echo 000; }

# --- فحص وتحضير ---
log "1) فحص النظام وتجهيز الهيكل…"
[[ $EUID -eq 0 ]] || err "لازم تتشغّل كـ root"
has docker || err "Docker غير مثبّت"
docker compose version >/dev/null 2>&1 || err "Docker Compose plugin غير متاح"
install -d -m 755 "$APPS" "$STACK" "$SCRIPTS" "$LOGS" "$DATA" "$FF/backups"

# --- خيارات بسيطة (اختيارية) ---
DOMAIN="${DOMAIN:-}"                    # export DOMAIN=example.com لو حابب
FRONTEND_PORT="${FRONTEND_PORT:-$FRONTEND_PORT_DEFAULT}"
BASIC_USER="${BASIC_USER:-$BASIC_USER_DEFAULT}"
BASIC_PASS="${BASIC_PASS:-$BASIC_PASS_DEFAULT}"

# --- down قديم (مرّة واحدة) ---
docker compose -p "$PROJECT" down --remove-orphans 2>/dev/null || true

# --- 2) توليد .env آمن + DATA ---
log "2) توليد .env…"
PG_PASS="PG_$(randhex 12)"
NEO4J_PASS="N_$(randhex 12)"
REDIS_PASS="R_$(randhex 12)"
MINIO_PASS="MC_$(randhex 12)"
API_SECRET="API_$(randhex 32)"
JWT_SECRET="JWT_$(randhex 32)"

cat > "$STACK/.env" <<EOF
COMPOSE_PROJECT_NAME=${PROJECT}
TZ=Asia/Kuwait

# Host paths
DATA=${DATA}

# Core creds
NEO4J_USER=neo4j
NEO4J_PASSWORD=${NEO4J_PASS}
PGUSER=forensic_user
PGPASSWORD=${PG_PASS}
PGDB=ffactory_core
REDIS_PASSWORD=${REDIS_PASS}
MINIO_ROOT_USER=admin
MINIO_ROOT_PASSWORD=${MINIO_PASS}
API_SHARED_SECRET=${API_SECRET}
JWT_SECRET_KEY=${JWT_SECRET}

# Ports
PGPORT=5433
REDIS_PORT=6379
FRONTEND_PORT=${FRONTEND_PORT}
INVESTIGATION_API_PORT=8080
ANALYTICS_PORT=8090
FEEDBACK_API_PORT=8070
NEO4J_HTTP_PORT=7474
NEO4J_BOLT_PORT=7687
OLLAMA_PORT=11435
MINIO_PORT=9002

# Profiles
ENABLE_OPS=1
ENABLE_WATCHTOWER=0
EOF

# --- 3) init.sql بسيط (لو غايب) ---
install -d -m 755 "$SCRIPTS"
if [[ ! -f "$SCRIPTS/init.sql" ]]; then
  cat > "$SCRIPTS/init.sql" <<'SQL'
-- FFactory bootstrap
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
-- جداول أساسية ممكن تزود لاحقاً
SQL
fi

# --- 4) إنشاء Stubs للخدمات (موجودة + ناقصة) ---
log "3) إنشاء stubs للخدمات الأساسية + الناقصة…"
mk(){ install -d -m 755 "$APPS/$1"; }
stub_py(){
  local NAME="$1" PORT="$2"
  mk "$NAME"
  cat > "$APPS/$NAME/Dockerfile" <<DOCKER
FROM python:3.11-slim
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends curl libmagic1 && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir fastapi uvicorn requests python-magic numpy
COPY . .
CMD ["uvicorn","main:app","--host","0.0.0.0","--port","$PORT"]
DOCKER
  cat > "$APPS/$NAME/main.py" <<PY
from fastapi import FastAPI
app = FastAPI(title="$NAME", version="1.0")
@app.get("/health")
def health(): return {"status":"ok","service":"$NAME"}
@app.get("/")
def root(): return {"message":"Welcome to $NAME"}
PY
}

# الأساسية
CORE_SERVICES=(
  "investigation-api:8080" "behavioral-analytics:8080" "feedback-api:8080"
  "neural-core:8080" "correlation-engine:8080" "asr-engine:8080"
  "social-intelligence:8080" "quantum-security:8080" "ai-reporting:8080"
  "orchestrator:8060" "ingest-service:8001"
  "error-aggregator:8075" "integrity-monitor:8100" "anomaly-detector:8101"
  "deception-detector:8102" "social-analyzer:8103" "chain-of-custody-manager:8105"
  "advanced-steganalysis:8114" "memory-forensics:8115" "temporal-forensics:8116"
  "media-forensics-pro:8001" "medical-forensics:8010"
  "frontend-dashboard:3000" "backup-manager:8000" "telegram-bots:8000"
)

# الناقصة اللي ذكرتها
MISSING_SERVICES=(
  "criminal-profiler:8120" "threat-intelligence:8121" "geospatial-tracker:8122" "network-mapper:8123"
  "predictive-analytics:8125" "behavioral-patterns:8126" "linguistic-analysis:8127" "deepfake-detector:8128"
  "mobile-forensics:8130" "iot-forensics:8131" "cloud-forensics:8132" "blockchain-analyzer:8133"
  "case-manager:8140" "evidence-tracker:8141" "report-generator:8142" "audit-logger:8143"
  # إضافات الأرشفة/التكاملات:
  "digital-archiver:8150" "chain-custody-verifier:8151" "compliance-checker:8152"
  "collaborative-analysis:8160" "real-time-dashboard:8161" "alert-manager:8162"
  "api-gateway:8170" "external-integration:8171" "data-export-service:8172"
)

ALL_SERVICES=("${CORE_SERVICES[@]}" "${MISSING_SERVICES[@]}")

for sp in "${ALL_SERVICES[@]}"; do
  NAME="${sp%:*}"; PORT="${sp#*:}"
  [[ ! -d "$APPS/$NAME" ]] && stub_py "$NAME" "$PORT"
done

# --- 5) Nginx داخل الواجهة (config ثابت) ---
install -d -m 755 "$APPS/frontend-dashboard"
cat > "$APPS/frontend-dashboard/nginx.conf" <<'NGINX'
events { worker_connections 1024; }
http {
  include /etc/nginx/mime.types; default_type application/octet-stream;
  server {
    listen 3000; server_name localhost;
    root /usr/share/nginx/html; index index.html;
    location / { try_files $uri $uri/ /index.html; }
    location /api/       { proxy_pass http://investigation-api:8080/; }
    location /analytics/ { proxy_pass http://behavioral-analytics:8080/; }
    location /feedback/  { proxy_pass http://feedback-api:8080/; }
  }
}
NGINX

# --- 6) Build docker-compose.ultimate.yml (الأساس) ---
log "4) كتابة docker-compose.ultimate.yml…"
cat > "$COMPOSE_MAIN" <<'YML'
version: "3.8"

networks: { ffactory_net: {driver: bridge} }

volumes:
  postgres_data: {}
  redis_data: {}
  neo4j_data: {}
  minio_data: {}
  ollama_data: {}
  backup_data: {}
  vault_data: {}
  prometheus_config: {}
  grafana_data: {}

services:
  # === CORE INFRA ===
  db:
    image: postgres:16
    container_name: ffactory_db
    restart: unless-stopped
    environment:
      POSTGRES_USER: ${PGUSER}
      POSTGRES_PASSWORD: ${PGPASSWORD}
      POSTGRES_DB: ${PGDB}
    ports: ["127.0.0.1:${PGPORT}:5432"]
    volumes:
      - postgres_data:/var/lib/postgresql/data
      - ../scripts/init.sql:/docker-entrypoint-initdb.d/init.sql
    networks: [ ffactory_net ]
    healthcheck:
      test: ["CMD-SHELL","pg_isready -U ${PGUSER} -d ${PGDB}"]
      interval: 10s
      timeout: 5s
      retries: 5

  redis:
    image: redis:7-alpine
    container_name: ffactory_redis
    restart: unless-stopped
    command: redis-server --requirepass ${REDIS_PASSWORD}
    ports: ["127.0.0.1:${REDIS_PORT}:6379"]
    networks: [ ffactory_net ]
    healthcheck:
      test: ["CMD","redis-cli","-a","${REDIS_PASSWORD}","ping"]
      interval: 10s
      timeout: 5s
      retries: 5

  neo4j:
    image: neo4j:5-community
    container_name: ffactory_neo4j
    restart: unless-stopped
    environment:
      NEO4J_AUTH: ${NEO4J_USER}/${NEO4J_PASSWORD}
    ports: ["127.0.0.1:${NEO4J_HTTP_PORT}:7474","127.0.0.1:${NEO4J_BOLT_PORT}:7687"]
    volumes: [ neo4j_data:/data ]
    networks: [ ffactory_net ]
    healthcheck:
      test: ["CMD-SHELL","wget -q --spider http://localhost:7474 || exit 1"]
      interval: 15s
      timeout: 10s
      retries: 3

  minio:
    image: minio/minio:latest
    container_name: ffactory_minio
    restart: unless-stopped
    command: server /data --console-address ":9001"
    environment:
      MINIO_ROOT_USER: ${MINIO_ROOT_USER}
      MINIO_ROOT_PASSWORD: ${MINIO_ROOT_PASSWORD}
    ports: ["127.0.0.1:9000:9000","127.0.0.1:${MINIO_PORT}:9001"]
    volumes: [ minio_data:/data ]
    networks: [ ffactory_net ]

  ollama:
    image: ollama/ollama:latest
    container_name: ffactory_ollama
    restart: unless-stopped
    ports: ["127.0.0.1:${OLLAMA_PORT}:11434"]
    volumes: [ ollama_data:/root/.ollama ]
    networks: [ ffactory_net ]

  vault:
    image: hashicorp/vault:1.15
    container_name: ffactory_vault
    restart: unless-stopped
    ports: ["127.0.0.1:8200:8200"]
    volumes: [ vault_data:/vault/file ]
    networks: [ ffactory_net ]

  # === CORE APIS ===
  investigation-api:
    build: { context: ../apps/investigation-api }
    container_name: ffactory_investigation_api
    restart: unless-stopped
    ports: ["127.0.0.1:${INVESTIGATION_API_PORT}:8080"]
    networks: [ ffactory_net ]
    depends_on: [ neo4j ]

  behavioral-analytics:
    build: { context: ../apps/behavioral-analytics }
    container_name: ffactory_behavioral_analytics
    restart: unless-stopped
    ports: ["127.0.0.1:${ANALYTICS_PORT}:8080"]
    networks: [ ffactory_net ]
    depends_on: [ redis ]

  feedback-api:
    build: { context: ../apps/feedback-api }
    container_name: ffactory_feedback_api
    restart: unless-stopped
    ports: ["127.0.0.1:${FEEDBACK_API_PORT}:8080"]
    networks: [ ffactory_net ]
    depends_on: [ db ]

  # === FORENSICS (نماذج) ===
  advanced-steganalysis:
    build: { context: ../apps/advanced-steganalysis }
    container_name: ffactory_advanced_steganalysis
    restart: unless-stopped
    ports: ["127.0.0.1:8114:8114"]
    volumes: [ ${DATA}:/case_data:ro ]
    networks: [ ffactory_net ]

  temporal-forensics:
    build: { context: ../apps/temporal-forensics }
    container_name: ffactory_temporal_forensics
    restart: unless-stopped
    ports: ["127.0.0.1:8116:8116"]
    volumes: [ ${DATA}:/case_data:ro ]
    networks: [ ffactory_net ]

  memory-forensics:
    build: { context: ../apps/memory-forensics }
    container_name: ffactory_memory_forensics
    restart: unless-stopped
    ports: ["127.0.0.1:8115:8115"]
    volumes: [ ${DATA}:/case_data:ro ]
    networks: [ ffactory_net ]

  # === UI ===
  frontend-dashboard:
    build: { context: ../apps/frontend-dashboard }
    container_name: ffactory_frontend_dashboard
    restart: unless-stopped
    ports: ["127.0.0.1:${FRONTEND_PORT}:3000"]
    volumes: [ ../apps/frontend-dashboard/nginx.conf:/etc/nginx/nginx.conf:ro ]
    networks: [ ffactory_net ]
    depends_on: [ investigation-api, behavioral-analytics, feedback-api ]

  backup-manager:
    build: { context: ../apps/backup-manager }
    container_name: ffactory_backup_manager
    restart: on-failure
    volumes: [ backup_data:/backups ]
    networks: [ ffactory_net ]
    depends_on: [ db ]

  # === OPS (profile: ops) ===
  prometheus:
    image: prom/prometheus:latest
    container_name: ffactory_prometheus
    profiles: ["ops"]
    ports: ["127.0.0.1:9090:9090"]
    volumes:
      - ./prometheus.yml:/etc/prometheus/prometheus.yml:ro
      - prometheus_config:/prometheus
    command: --config.file=/etc/prometheus/prometheus.yml --web.listen-address=:9090 --storage.tsdb.path=/prometheus
    networks: [ ffactory_net ]

  grafana:
    image: grafana/grafana:latest
    container_name: ffactory_grafana
    profiles: ["ops"]
    ports: ["127.0.0.1:3002:3000"]
    volumes: [ grafana_data:/var/lib/grafana ]
    networks: [ ffactory_net ]
    depends_on: [ prometheus ]
YML

# --- 7) إلحاق كتل الخدمات الناقصة تلقائياً ---
append_service(){
  local name="$1" port="$2"
  cat >> "$COMPOSE_MAIN" <<YML
  ${name}:
    build: { context: ../apps/${name} }
    container_name: ffactory_${name//-/_}
    restart: unless-stopped
    ports: ["127.0.0.1:${port}:${port}"]
    networks: [ ffactory_net ]
YML
}

for sp in "${MISSING_SERVICES[@]}"; do
  append_service "${sp%:*}" "${sp#*:}"
done

# --- 8) Prometheus config بسيط ---
cat > "$STACK/prometheus.yml" <<'PROM'
global: { scrape_interval: 15s }
scrape_configs:
  - job_name: cadvisor
    static_configs: [ { targets: ["cadvisor:8080"] } ]
PROM

# --- 9) تشغيل (مرّة واحدة) ---
log "5) تشغيل الخدمات (مرّة واحدة)…"
cd "$STACK"
export DOCKER_BUILDKIT=1
docker compose -p "$PROJECT" -f "$COMPOSE_MAIN" up -d --build --remove-orphans

# --- 10) إعداد Nginx الأمامي + BasicAuth ---
log "6) إعداد Nginx أمامي + BasicAuth…"
if ! has nginx; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >/dev/null
  apt-get install -y nginx apache2-utils >/dev/null
fi
umask 077
htpasswd -bc "$HTPASS" "$BASIC_USER" "$BASIC_PASS" >/dev/null
SERVER_NAME="${DOMAIN:-_}"

cat > "$SITE" <<NG
server {
  listen 80;
  server_name $SERVER_NAME;

  # صحة بلا أوث
  location = /__healthz { default_type text/plain; return 200 "ok"; auth_basic off; }

  # حماية باقي المسارات
  auth_basic "FFactory";
  auth_basic_user_file $HTPASS;

  location / {
    proxy_pass http://127.0.0.1:${FRONTEND_PORT};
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

# --- 11) فحوصات نهائية سريعة ---
log "7) فحوصات…"
IP="$(pub_ip)"
code_root="$(http_code "http://${IP}/")"
code_health="$(http_code "http://${IP}/__healthz")"
code_local="$(http_code "http://127.0.0.1:${FRONTEND_PORT}/")"
log "  Nginx / (بدون أوث) : ${code_root} (متوقع 401)"
log "  Nginx /__healthz    : ${code_health} (متوقع 200)"
log "  Local UI            : ${code_local} (متوقع 200/301/302)"
code_auth="$(curl -s -o /dev/null -w '%{http_code}' -u "${BASIC_USER}:${BASIC_PASS}" "http://${IP}/")"
log "  Nginx / (مع أوث)    : ${code_auth} (متوقع 200/301/302)"

echo
echo "========================= DONE ========================="
echo "واجهة الويب عبر Nginx:  http://${IP}/    (user: ${BASIC_USER})"
echo "محلياً على السيرفر:     http://127.0.0.1:${FRONTEND_PORT}/"
echo "Neo4j (محلي):           http://127.0.0.1:${NEO4J_HTTP_PORT}/"
echo "MinIO Console (محلي):   http://127.0.0.1:${MINIO_PORT}/"
echo "========================================================"
