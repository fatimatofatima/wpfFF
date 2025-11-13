#!/usr/bin/env bash
# ================= FFactory TITAN (51) — FINAL v4 =================
set -Eeuo pipefail

# === مسارات وثوابت ===
FF="/opt/ffactory"; APPS="$FF/apps"; STACK="$FF/stack"; SCRIPTS="$FF/scripts"; LOGS="$FF/logs"; DATA="$FF/data"
PROJECT="ffactory"
COMPOSE_MAIN="$STACK/docker-compose.complete.yml"
SITE="/etc/nginx/sites-available/ffactory.conf"
HTPASS="/etc/nginx/.ffactory_htpasswd"
UI_PORT="3001"                     # UI محلي – Nginx خارجي على :80
BASIC_USER="admin"; BASIC_PASS="Aa100200@@"
TZ_AREA="Asia/Kuwait"

# === لوج/أمان جلسة ===
SOURCED=0; [[ "${BASH_SOURCE[0]}" != "$0" ]] && SOURCED=1
TS=$(date +%Y%m%d_%H%M%S); install -d -m 755 "$APPS" "$STACK" "$SCRIPTS" "$LOGS" "$DATA" "$FF/backups"
LOG_FILE="$LOGS/ffactory_titan_$TS.log"
G='\033[0;32m'; Y='\033[1;33m'; R='\033[0;31m'; N='\033[0m'
log(){  echo -e "${G}[$(date +%H:%M:%S)]${N} $*" | tee -a "$LOG_FILE"; }
warn(){ echo -e "${Y}[!]${N} $*" | tee -a "$LOG_FILE"; }
err(){  echo -e "${R}[x]${N} $*" | tee -a "$LOG_FILE"; if [[ $SOURCED -eq 1 ]]; then return 1; else exit 1; fi; }
trap 'err "فشل عند السطر $LINENO — راجع $LOG_FILE"' ERR
has(){ command -v "$1" >/dev/null 2>&1; }
pub_ip(){ hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+' | head -n1 || echo "SERVER_IP"; }
rhex(){ if has openssl; then openssl rand -hex "$1"; else head -c $(( $1*2 )) /dev/urandom | xxd -p -c 999; fi; }

# === فحص متطلبات ===
[[ $EUID -eq 0 ]] || err "لازم root"
has docker || err "Docker مش مثبت"
docker compose version >/dev/null 2>&1 || err "Docker Compose plugin مش متاح"

# === .env آمن ===
log "1) كتابة .env …"
cat > "$STACK/.env" <<EOF
COMPOSE_PROJECT_NAME=${PROJECT}
TZ=${TZ_AREA}

NEO4J_USER=neo4j
NEO4J_PASSWORD=N_$(rhex 12)
PGUSER=forensic_user
PGPASSWORD=PG_$(rhex 12)
PGDB=ffactory_core
REDIS_PASSWORD=R_$(rhex 12)
MINIO_ROOT_USER=admin
MINIO_ROOT_PASSWORD=MC_$(rhex 12)
API_SHARED_SECRET=API_$(rhex 32)
JWT_SECRET_KEY=JWT_$(rhex 32)

PGPORT=5433
REDIS_PORT=6379
FRONTEND_PORT=${UI_PORT}
INVESTIGATION_API_PORT=8080
ANALYTICS_PORT=8090
AI_REPORT_PORT=8081
FEEDBACK_API_PORT=8070
NEO4J_HTTP_PORT=7474
NEO4J_BOLT_PORT=7687
OLLAMA_PORT=11435
MINIO_PORT=9002

ORCHESTRATOR_PORT=8060
INGEST_SERVICE_PORT=8001
QUANTUM_SECURITY_PORT=8082
INTEGRITY_MONITOR_PORT=8100
ANOMALY_DETECTOR_PORT=8101
DECEPTION_DETECTOR_PORT=8102
ANTI_ANTI_FORENSICS_PORT=8104
ZERO_TRUST_ENFORCER_PORT=8106
CHAIN_CUSTODY_PORT=8105
ERROR_AGGREGATOR_PORT=8075
SOCIAL_ANALYZER_PORT=8103
PREDICTIVE_ANALYTICS_PORT=8125
BEHAVIORAL_PATTERNS_PORT=8126
LINGUISTIC_ANALYSIS_PORT=8127
DEEPFAKE_DETECTOR_PORT=8128
CRIMINAL_PROFILER_PORT=8120
THREAT_INTELLIGENCE_PORT=8121
GEOSPATIAL_TRACKER_PORT=8122
NETWORK_MAPPER_PORT=8123
MOBILE_FORENSICS_PORT=8130
IOT_FORENSICS_PORT=8131
CLOUD_FORENSICS_PORT=8132
BLOCKCHAIN_ANALYZER_PORT=8133
CASE_MANAGER_PORT=8140
EVIDENCE_TRACKER_PORT=8141
REPORT_GENERATOR_PORT=8142
AUDIT_LOGGER_PORT=8143
API_GATEWAY_PORT=8170
DATA_EXPORT_PORT=8172
TELEGRAM_BOTS_PORT=8000
BACKUP_MANAGER_PORT=8012
EOF

# === Stubs لأي خدمة ناقصة ===
stub_py(){
  local NAME="$1" PORT="$2"
  install -d -m 755 "$APPS/$NAME"
  cat > "$APPS/$NAME/requirements.txt" <<REQ
fastapi
uvicorn[standard]
requests
REQ
  cat > "$APPS/$NAME/Dockerfile" <<DOCKER
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["uvicorn","main:app","--host","0.0.0.0","--port","$PORT"]
DOCKER
  cat > "$APPS/$NAME/main.py" <<PY
from fastapi import FastAPI
app = FastAPI(title="$NAME", version="1.0")
@app.get("/health") 
def health(): return {"status":"ok","service":"$NAME"}
@app.get("/") 
def root(): return {"service":"$NAME","message":"welcome"}
PY
}

ALL_SERVICES=(
  "investigation-api:8080" "behavioral-analytics:8080" "feedback-api:8070"
  "neural-core:8080" "correlation-engine:8080" "orchestrator:8060" "ingest-service:8001"
  "quantum-security:8082" "integrity-monitor:8100" "anomaly-detector:8101"
  "deception-detector:8102" "anti-anti-forensics:8104" "zero-trust-enforcer:8106"
  "asr-engine:8080" "social-intelligence:8080" "ai-reporting:8081"
  "predictive-analytics:8125" "behavioral-patterns:8126" "linguistic-analysis:8127" "deepfake-detector:8128"
  "advanced-steganalysis:8114" "memory-forensics:8115" "temporal-forensics:8116"
  "media-forensics-pro:8001" "medical-forensics:8010" "mobile-forensics:8130"
  "iot-forensics:8131" "cloud-forensics:8132" "blockchain-analyzer:8133"
  "case-manager:8140" "evidence-tracker:8141" "chain-of-custody-manager:8105"
  "report-generator:8142" "audit-logger:8143"
  "error-aggregator:8075" "social-analyzer:8103" "threat-intelligence:8121"
  "criminal-profiler:8120" "geospatial-tracker:8122" "network-mapper:8123"
  "frontend-dashboard:3000" "backup-manager:8000" "telegram-bots:8000"
  "api-gateway:8170" "data-export-service:8172"
)
for sp in "${ALL_SERVICES[@]}"; do
  NAME="${sp%:*}"; PORT="${sp#*:}"
  [[ ! -d "$APPS/$NAME" ]] && stub_py "$NAME" "$PORT"
done

# === Nginx داخل الواجهة (داخل الحاوية) ===
install -d -m 755 "$APPS/frontend-dashboard"
cat > "$APPS/frontend-dashboard/nginx.conf" <<'NGINX'
events { worker_connections 1024; }
http {
  include /etc/nginx/mime.types; default_type application/octet-stream;
  upstream api_backend        { server investigation-api:8080; }
  upstream analytics_backend  { server behavioral-analytics:8080; }
  upstream feedback_backend   { server feedback-api:8070; }
  upstream case_backend       { server case-manager:8140; }
  upstream gateway_backend    { server api-gateway:8170; }
  server {
    listen 3000; server_name localhost;
    root /usr/share/nginx/html; index index.html;
    location / { try_files $uri $uri/ /index.html; }
    location /api/        { proxy_pass http://api_backend/; }
    location /analytics/  { proxy_pass http://analytics_backend/; }
    location /feedback/   { proxy_pass http://feedback_backend/; }
    location /cases/      { proxy_pass http://case_backend/; }
    location /gateway/    { proxy_pass http://gateway_backend/; }
  }
}
NGINX

# === Compose شامل: UI فقط مكشوف محليًا، بقية الخدمات expose داخلي ===
log "2) كتابة $COMPOSE_MAIN …"
cat > "$COMPOSE_MAIN" <<'YML'
version: "3.8"
networks: { ffactory_net: { driver: bridge } }
volumes:
  postgres_data: {}  redis_data: {}  neo4j_data: {}
  minio_data: {}     ollama_data: {} vault_data: {}
  backup_data: {}    grafana_data: {} prometheus_config: {}
  case_data: {}

services:
  db:
    image: postgres:16
    container_name: ffactory_db
    restart: unless-stopped
    environment: { POSTGRES_USER: ${PGUSER}, POSTGRES_PASSWORD: ${PGPASSWORD}, POSTGRES_DB: ${PGDB}, TZ: ${TZ} }
    ports: ["127.0.0.1:${PGPORT}:5432"]
    volumes: [ postgres_data:/var/lib/postgresql/data, ../scripts/init.sql:/docker-entrypoint-initdb.d/init.sql:ro ]
    networks: [ ffactory_net ]

  redis:
    image: redis:7-alpine
    container_name: ffactory_redis
    restart: unless-stopped
    command: ["redis-server","--requirepass","${REDIS_PASSWORD}"]
    ports: ["127.0.0.1:${REDIS_PORT}:6379"]
    networks: [ ffactory_net ]

  neo4j:
    image: neo4j:5-community
    container_name: ffactory_neo4j
    restart: unless-stopped
    environment: { NEO4J_AUTH: ${NEO4J_USER}/${NEO4J_PASSWORD}, TZ: ${TZ} }
    ports:
      - "127.0.0.1:${NEO4J_HTTP_PORT}:7474"
      - "127.0.0.1:${NEO4J_BOLT_PORT}:7687"
    volumes: [ neo4j_data:/data ]
    networks: [ ffactory_net ]

  minio:
    image: minio/minio:latest
    container_name: ffactory_minio
    restart: unless-stopped
    command: server /data --console-address ":9001"
    environment: { MINIO_ROOT_USER: ${MINIO_ROOT_USER}, MINIO_ROOT_PASSWORD: ${MINIO_ROOT_PASSWORD} }
    ports:
      - "127.0.0.1:9000:9000"
      - "127.0.0.1:${MINIO_PORT}:9001"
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
    networks: [ ffactory_net ]

  frontend-dashboard:
    image: nginx:alpine
    container_name: ffactory_frontend_dashboard
    restart: unless-stopped
    volumes: [ ../apps/frontend-dashboard/nginx.conf:/etc/nginx/nginx.conf:ro ]
    ports: ["127.0.0.1:${FRONTEND_PORT}:3000"]
    networks: [ ffactory_net ]
    depends_on: [ investigation-api, behavioral-analytics, feedback-api, case-manager, api-gateway ]

  # === APP SERVICES (داخلي بـ expose) ===
  investigation-api:   { build: { context: ../apps/investigation-api },   expose: ["8080"], networks: [ffactory_net], restart: unless-stopped, depends_on: [db, neo4j, redis] }
  behavioral-analytics:{ build: { context: ../apps/behavioral-analytics }, expose: ["8080"], networks: [ffactory_net], restart: unless-stopped, depends_on: [redis, neo4j] }
  feedback-api:        { build: { context: ../apps/feedback-api },        expose: ["8070"], networks: [ffactory_net], restart: unless-stopped, depends_on: [db] }
  neural-core:         { build: { context: ../apps/neural-core },         expose: ["8080"], networks: [ffactory_net], restart: unless-stopped, depends_on: [ollama, redis] }
  correlation-engine:  { build: { context: ../apps/correlation-engine },  expose: ["8080"], networks: [ffactory_net], restart: unless-stopped, depends_on: [db, neo4j] }
  orchestrator:        { build: { context: ../apps/orchestrator },        expose: ["8060"], networks: [ffactory_net], restart: unless-stopped, depends_on: [db, redis] }
  ingest-service:      { build: { context: ../apps/ingest-service },      expose: ["8001"], networks: [ffactory_net], restart: unless-stopped, volumes: [ case_data:/case_data ] }

  quantum-security:    { build: { context: ../apps/quantum-security },    expose: ["8082"], networks: [ffactory_net], restart: unless-stopped, depends_on: [vault] }
  integrity-monitor:   { build: { context: ../apps/integrity-monitor },   expose: ["8100"], networks: [ffactory_net], restart: unless-stopped }
  anomaly-detector:    { build: { context: ../apps/anomaly-detector },    expose: ["8101"], networks: [ffactory_net], restart: unless-stopped, depends_on: [redis] }
  deception-detector:  { build: { context: ../apps/deception-detector },  expose: ["8102"], networks: [ffactory_net], restart: unless-stopped }
  anti-anti-forensics: { build: { context: ../apps/anti-anti-forensics }, expose: ["8104"], networks: [ffactory_net], restart: unless-stopped }
  zero-trust-enforcer: { build: { context: ../apps/zero-trust-enforcer }, expose: ["8106"], networks: [ffactory_net], restart: unless-stopped }

  asr-engine:          { build: { context: ../apps/asr-engine },          expose: ["8080"], networks: [ffactory_net], restart: unless-stopped, depends_on: [ollama] }
  social-intelligence: { build: { context: ../apps/social-intelligence }, expose: ["8080"], networks: [ffactory_net], restart: unless-stopped, depends_on: [neo4j] }
  ai-reporting:        { build: { context: ../apps/ai-reporting },        expose: ["8081"], networks: [ffactory_net], restart: unless-stopped, depends_on: [ollama, db] }
  predictive-analytics:{ build: { context: ../apps/predictive-analytics },expose: ["8125"], networks: [ffactory_net], restart: unless-stopped, depends_on: [db, redis] }
  behavioral-patterns: { build: { context: ../apps/behavioral-patterns }, expose: ["8126"], networks: [ffactory_net], restart: unless-stopped, depends_on: [neo4j] }
  linguistic-analysis: { build: { context: ../apps/linguistic-analysis }, expose: ["8127"], networks: [ffactory_net], restart: unless-stopped, depends_on: [ollama] }
  deepfake-detector:   { build: { context: ../apps/deepfake-detector },   expose: ["8128"], networks: [ffactory_net], restart: unless-stopped, volumes: [ case_data:/case_data ] }

  advanced-steganalysis:{ build: { context: ../apps/advanced-steganalysis },expose: ["8114"], networks: [ffactory_net], restart: unless-stopped, volumes: [ case_data:/case_data ] }
  memory-forensics:    { build: { context: ../apps/memory-forensics },    expose: ["8115"], networks: [ffactory_net], restart: unless-stopped, volumes: [ case_data:/case_data ] }
  temporal-forensics:  { build: { context: ../apps/temporal-forensics },  expose: ["8116"], networks: [ffactory_net], restart: unless-stopped, volumes: [ case_data:/case_data ] }
  media-forensics-pro: { build: { context: ../apps/media-forensics-pro }, expose: ["8001"], networks: [ffactory_net], restart: unless-stopped, volumes: [ case_data:/case_data ] }
  medical-forensics:   { build: { context: ../apps/medical-forensics },   expose: ["8010"], networks: [ffactory_net], restart: unless-stopped }
  mobile-forensics:    { build: { context: ../apps/mobile-forensics },    expose: ["8130"], networks: [ffactory_net], restart: unless-stopped, volumes: [ case_data:/case_data ] }
  iot-forensics:       { build: { context: ../apps/iot-forensics },       expose: ["8131"], networks: [ffactory_net], restart: unless-stopped, volumes: [ case_data:/case_data ] }
  cloud-forensics:     { build: { context: ../apps/cloud-forensics },     expose: ["8132"], networks: [ffactory_net], restart: unless-stopped }
  blockchain-analyzer: { build: { context: ../apps/blockchain-analyzer }, expose: ["8133"], networks: [ffactory_net], restart: unless-stopped }

  case-manager:        { build: { context: ../apps/case-manager },        expose: ["8140"], networks: [ffactory_net], restart: unless-stopped, depends_on: [db, redis] }
  evidence-tracker:    { build: { context: ../apps/evidence-tracker },    expose: ["8141"], networks: [ffactory_net], restart: unless-stopped, depends_on: [db] }
  chain-of-custody-manager: { build: { context: ../apps/chain-of-custody-manager }, expose: ["8105"], networks: [ffactory_net], restart: unless-stopped, depends_on: [db] }
  report-generator:    { build: { context: ../apps/report-generator },    expose: ["8142"], networks: [ffactory_net], restart: unless-stopped, depends_on: [db] }
  audit-logger:        { build: { context: ../apps/audit-logger },        expose: ["8143"], networks: [ffactory_net], restart: unless-stopped, depends_on: [db] }

  error-aggregator:    { build: { context: ../apps/error-aggregator },    expose: ["8075"], networks: [ffactory_net], restart: unless-stopped, depends_on: [redis] }
  social-analyzer:     { build: { context: ../apps/social-analyzer },     expose: ["8103"], networks: [ffactory_net], restart: unless-stopped, depends_on: [neo4j] }
  threat-intelligence: { build: { context: ../apps/threat-intelligence }, expose: ["8121"], networks: [ffactory_net], restart: unless-stopped, depends_on: [db, redis] }
  criminal-profiler:   { build: { context: ../apps/criminal-profiler },   expose: ["8120"], networks: [ffactory_net], restart: unless-stopped, depends_on: [neo4j] }
  geospatial-tracker:  { build: { context: ../apps/geospatial-tracker },  expose: ["8122"], networks: [ffactory_net], restart: unless-stopped, depends_on: [db] }
  network-mapper:      { build: { context: ../apps/network-mapper },      expose: ["8123"], networks: [ffactory_net], restart: unless-stopped, depends_on: [neo4j] }

  backup-manager:      { build: { context: ../apps/backup-manager },      expose: ["8000"], networks: [ffactory_net], restart: on-failure, volumes: [ backup_data:/backups ], depends_on: [db] }
  telegram-bots:       { build: { context: ../apps/telegram-bots },       expose: ["8000"], networks: [ffactory_net], restart: unless-stopped }
  api-gateway:         { build: { context: ../apps/api-gateway },         expose: ["8170"], networks: [ffactory_net], restart: unless-stopped, depends_on: [ investigation-api, behavioral-analytics, case-manager ] }
  data-export-service: { build: { context: ../apps/data-export-service }, expose: ["8172"], networks: [ffactory_net], restart: unless-stopped, depends_on: [db] }
YML

# === init.sql بسيط (امتدادات فقط) ===
cat > "$SCRIPTS/init.sql" <<'SQL'
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";
SQL

# === تشغيل الحاويات ===
log "3) إطفاء قديم وتشغيل الجديد…"
docker compose --env-file "$STACK/.env" -p "$PROJECT" -f "$COMPOSE_MAIN" down --remove-orphans >/dev/null 2>&1 || true
DOCKER_BUILDKIT=1 docker compose --env-file "$STACK/.env" -p "$PROJECT" -f "$COMPOSE_MAIN" up -d --build --remove-orphans

# === Nginx خارجي + BasicAuth ===
log "4) إعداد Nginx الخارجي…"
if ! has nginx; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >/dev/null && apt-get install -y nginx apache2-utils >/dev/null
fi
umask 077; htpasswd -bc "$HTPASS" "$BASIC_USER" "$BASIC_PASS" >/dev/null
cat > "$SITE" <<NG
server {
  listen 80;
  server_name _;
  location = /__healthz { default_type text/plain; return 200 "ok\n"; auth_basic off; access_log off; }
  auth_basic "FFactory"; auth_basic_user_file $HTPASS;
  location / {
    proxy_pass http://127.0.0.1:${UI_PORT};
    proxy_set_header Host \$host; proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for; proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection "upgrade";
  }
}
NG
ln -sf "$SITE" /etc/nginx/sites-enabled/ffactory.conf
rm -f /etc/nginx/sites-enabled/default >/dev/null 2>&1 || true
nginx -t >/dev/null && systemctl enable --now nginx >/dev/null && systemctl reload nginx

# === انتظار UI قليلًا ===
log "5) انتظار UI على 127.0.0.1:${UI_PORT}…"
for i in {1..30}; do code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${UI_PORT}/" || true)"; [[ "$code" =~ ^(200|301|302)$ ]] && break; sleep 2; done

# === تقرير سريع ===
IP="$(pub_ip)"
echo; docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' | sed -n '1,200p'; echo
log "الوصول:"
echo "  عبر Nginx:  http://${IP}/   (user: ${BASIC_USER}  pass: ${BASIC_PASS})"
echo "  صحة بدون أوث:  http://${IP}/__healthz"
echo "  محلي: http://127.0.0.1:${UI_PORT}/"
echo; log "تم ✅"
