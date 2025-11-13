#!/usr/bin/env bash
set -Euo pipefail
# =========================================================
# FFactory ONE-SHOT Runner
# - يبني/ينسّق الخدمات كلها في Compose واحد
# - يولّد stubs للخدمات الناقصة (FastAPI)
# - يعرّض الواجهة فقط عبر Nginx + BasicAuth
# - بدون دوّامة تشغيل، وبدون خروج من الشل أثناء فحوصات
# =========================================================

# ---- ثوابت ومسارات ----
PROJECT="ffactory"
FF="/opt/ffactory"
APPS="$FF/apps"
STACK="$FF/stack"
LOGS="$FF/logs"
DATA="$FF/data"
SCRIPTS="$FF/scripts"
COMPOSE_MAIN="$STACK/docker-compose.ultimate.yml"
SITE="/etc/nginx/sites-available/ffactory.conf"
HTPASS="/etc/nginx/.ffactory_htpasswd"
UI_PORT="3001"                 # الواجهة محليًا (Nginx يعرّضها على :80)
BASIC_USER="admin"
BASIC_PASS="Aa100200@@"
TZ_AREA="Asia/Kuwait"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log(){ echo -e "${GREEN}[$(date +%H:%M:%S)]${NC} $*"; }
warn(){ echo -e "${YELLOW}[!] $*${NC}"; }
err(){ echo -e "${RED}[x] $*${NC}"; }

need_root(){ [[ $EUID -eq 0 ]] || { err "شغّل كـ root"; exit 1; }; }
has(){ command -v "$1" >/dev/null 2>&1; }
pub_ip(){ hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+' | head -n1 || echo "SERVER_IP"; }

need_root
has docker || { err "Docker غير مُثبّت"; exit 1; }
docker compose version >/dev/null 2>&1 || { err "Docker Compose plugin غير متاح"; exit 1; }

install -d -m 755 "$APPS" "$STACK" "$LOGS" "$DATA" "$SCRIPTS" "$FF/backups"

# ---- قائمة الخدمات (45 خدمة بدون البنية التحتية) ----
ALL_SERVICES=(
  # Core
  "investigation-api:8080" "behavioral-analytics:8080" "feedback-api:8080"
  "neural-core:8080" "correlation-engine:8080" "orchestrator:8060" "ingest-service:8001"
  # Security
  "quantum-security:8080" "integrity-monitor:8100" "anomaly-detector:8101"
  "deception-detector:8102" "anti-anti-forensics:8104" "zero-trust-enforcer:8106"
  # AI & ML
  "asr-engine:8080" "social-intelligence:8080" "ai-reporting:8081"
  "predictive-analytics:8125" "behavioral-patterns:8126" "linguistic-analysis:8127" "deepfake-detector:8128"
  # Forensics
  "advanced-steganalysis:8114" "memory-forensics:8115" "temporal-forensics:8116"
  "media-forensics-pro:8001" "medical-forensics:8010" "mobile-forensics:8130"
  "iot-forensics:8131" "cloud-forensics:8132" "blockchain-analyzer:8133"
  # Case Management
  "case-manager:8140" "evidence-tracker:8141" "chain-of-custody-manager:8105"
  "report-generator:8142" "audit-logger:8143"
  # Monitoring & Analytics
  "error-aggregator:8075" "social-analyzer:8103" "threat-intelligence:8121"
  "criminal-profiler:8120" "geospatial-tracker:8122" "network-mapper:8123"
  # Support & Integration
  "frontend-dashboard:3000" "backup-manager:8000" "telegram-bots:8000"
  "api-gateway:8170" "data-export-service:8172"
)

# ---- مولد stubs لخدمة ناقصة (FastAPI) ----
stub_py(){
  local NAME="$1" PORT="$2"
  install -d -m 755 "$APPS/$NAME"
  cat > "$APPS/$NAME/Dockerfile" <<DOCKER
FROM python:3.11-slim
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends curl libmagic1 && rm -rf /var/lib/apt/lists/*
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["uvicorn","main:app","--host","0.0.0.0","--port","$PORT"]
DOCKER
  cat > "$APPS/$NAME/requirements.txt" <<REQ
fastapi
uvicorn[standard]
requests
REQ
  cat > "$APPS/$NAME/main.py" <<PY
from fastapi import FastAPI
app = FastAPI(title="$NAME", version="1.0")
@app.get("/health")
def health(): return {"status":"ok","service":"$NAME"}
@app.get("/")
def root(): return {"service":"$NAME","message":"welcome"}
PY
}

# ---- .env آمن للبنية التحتية ----
env_file="$STACK/.env"
if [[ ! -f "$env_file" ]]; then
  log "توليد $env_file ..."
  rhex(){ openssl rand -hex "$1"; }
  cat > "$env_file" <<EOF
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
FRONTEND_PORT=${UI_PORT}       # ده بورت الهوست للواجهة
INVESTIGATION_API_PORT=8080
ANALYTICS_PORT=8090
FEEDBACK_API_PORT=8070
NEO4J_HTTP_PORT=7474
NEO4J_BOLT_PORT=7687
OLLAMA_PORT=11435
MINIO_PORT=9002
EOF
fi

# ---- Nginx الواجهة داخل الحاوية (يسمع على 3000) ----
install -d -m 755 "$APPS/frontend-dashboard"
cat > "$APPS/frontend-dashboard/nginx.conf" <<'NGX'
events { worker_connections 1024; }
http {
  include /etc/nginx/mime.types; default_type application/octet-stream;
  server {
    listen 3000; server_name localhost;
    root /usr/share/nginx/html; index index.html;
    location / { try_files $uri $uri/ /index.html; }

    # مسارات خلفية داخل شبكة الدوكر بالاسم
    location /api/        { proxy_pass http://investigation-api:8080/; }
    location /analytics/  { proxy_pass http://behavioral-analytics:8080/; }
    location /feedback/   { proxy_pass http://feedback-api:8070/; }
    location /gateway/    { proxy_pass http://api-gateway:8170/; }
  }
}
NGX

# ---- docker-compose الأساسي (Infra + Frontend) ----
log "كتابة $COMPOSE_MAIN ..."
cat > "$COMPOSE_MAIN" <<'YML'
version: "3.8"
networks: { ffactory_net: { driver: bridge } }

volumes:
  postgres_data: {}
  redis_data: {}
  neo4j_data: {}
  minio_data: {}
  ollama_data: {}
  vault_data: {}

services:
  db:
    image: postgres:16
    container_name: ffactory_db
    restart: unless-stopped
    environment:
      POSTGRES_USER: ${PGUSER}
      POSTGRES_PASSWORD: ${PGPASSWORD}
      POSTGRES_DB: ${PGDB}
      TZ: ${TZ}
    ports: ["127.0.0.1:${PGPORT}:5432"]
    volumes: [ postgres_data:/var/lib/postgresql/data ]
    networks: [ ffactory_net ]
    healthcheck:
      test: ["CMD-SHELL","pg_isready -U ${PGUSER} -d ${PGDB}"]
      interval: 10s; timeout: 5s; retries: 5

  redis:
    image: redis:7-alpine
    container_name: ffactory_redis
    restart: unless-stopped
    command: ["redis-server","--requirepass","${REDIS_PASSWORD}"]
    ports: ["127.0.0.1:${REDIS_PORT}:6379"]
    networks: [ ffactory_net ]
    healthcheck:
      test: ["CMD","redis-cli","-a","${REDIS_PASSWORD}","ping"]
      interval: 10s; timeout: 5s; retries: 5

  neo4j:
    image: neo4j:5-community
    container_name: ffactory_neo4j
    restart: unless-stopped
    environment:
      NEO4J_AUTH: ${NEO4J_USER}/${NEO4J_PASSWORD}
      TZ: ${TZ}
    ports:
      - "127.0.0.1:${NEO4J_HTTP_PORT}:7474"
      - "127.0.0.1:${NEO4J_BOLT_PORT}:7687"
    volumes: [ neo4j_data:/data ]
    networks: [ ffactory_net ]
    healthcheck:
      test: ["CMD-SHELL","wget -q --spider http://localhost:7474 || exit 1"]
      interval: 15s; timeout: 10s; retries: 5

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

  # الواجهة فقط ظاهرة على الهوست 127.0.0.1:${FRONTEND_PORT} (Nginx خارجي يعرّضها)
  frontend-dashboard:
    image: nginx:alpine
    container_name: ffactory_frontend_dashboard
    restart: unless-stopped
    volumes: [ ../apps/frontend-dashboard/nginx.conf:/etc/nginx/nginx.conf:ro ]
    ports: ["127.0.0.1:${FRONTEND_PORT}:3000"]
    networks: [ ffactory_net ]
    depends_on: [ db, redis, neo4j ]
YML

# ---- دالة لإلحاق أي خدمة داخلية بدون فتح بورت على الهوست ----
append_service_internal() {
  local name="$1" port="$2"
  cat >> "$COMPOSE_MAIN" <<YML
  ${name}:
    build: { context: ../apps/${name} }
    container_name: ffactory_${name//-/_}
    restart: unless-stopped
    expose: ["${port}"]
    networks: [ ffactory_net ]
    depends_on: [ db, redis ]
YML
}

# ---- توليد stubs وإلحاق الخدمات ----
for sp in "${ALL_SERVICES[@]}"; do
  NAME="${sp%:*}"; PORT="${sp#*:}"
  [[ "$NAME" == "frontend-dashboard" ]] && continue  # اتضافت فوق
  [[ ! -d "$APPS/$NAME" ]] && stub_py "$NAME" "$PORT"
  append_service_internal "$NAME" "$PORT"
done

# ---- تشغيل Compose (مرة واحدة) ----
log "تنظيف بقايا قديمة (مرة واحدة)…"
docker compose --env-file "$env_file" -p "$PROJECT" -f "$COMPOSE_MAIN" down --remove-orphans >/dev/null 2>&1 || true

log "تشغيل الخدمات…"
DOCKER_BUILDKIT=1 docker compose --env-file "$env_file" -p "$PROJECT" -f "$COMPOSE_MAIN" up -d --build --remove-orphans

# ---- إعداد Nginx الخارجي + BasicAuth ----
if ! has nginx; then
  log "تثبيت Nginx + apache2-utils…"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >/dev/null
  apt-get install -y nginx apache2-utils >/dev/null
fi
umask 077
htpasswd -bc "$HTPASS" "$BASIC_USER" "$BASIC_PASS" >/dev/null

cat > "$SITE" <<NG
server {
  listen 80;
  server_name _;

  # صحة بدون أوث
  location = /__healthz { default_type text/plain; return 200 "ok"; auth_basic off; }

  # حماية الباقي
  auth_basic "FFactory";
  auth_basic_user_file $HTPASS;

  # واجهة المستخدم
  location / {
    proxy_pass http://127.0.0.1:${UI_PORT};
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
  }

  # (اختياري) تمرير مباشر لـ gateway من برّه لو محتاج
  location /gateway/ { proxy_pass http://api-gateway:8170/; }
}
NG

ln -sf "$SITE" /etc/nginx/sites-enabled/ffactory.conf
nginx -t && systemctl enable --now nginx >/dev/null && systemctl reload nginx

# ---- انتظار الواجهة بدون الخروج من الشل ----
log "انتظار واجهة UI على 127.0.0.1:${UI_PORT} …"
tries=40
ok=0
while (( tries-- > 0 )); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${UI_PORT}/" || true)"
  if [[ "$code" =~ ^(200|301|302)$ ]]; then ok=1; break; fi
  sleep 2
done
[[ $ok -eq 1 ]] || warn "الواجهة ما ردّتش 200/301/302 محليًا — كملنا على أية حال."

# ---- تقارير سريعة ----
IP="$(pub_ip)"
echo
docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' | sed -n '1,200p'
echo
log "الوصول:"
echo "  عبر Nginx:  http://${IP}/    (user: ${BASIC_USER}  pass: ${BASIC_PASS})"
echo "  صحيّة بدون أوث:  http://${IP}/__healthz    (متوقع ok)"
echo "  محلي على السيرفر: http://127.0.0.1:${UI_PORT}/"
echo
log "انتهى ✅"
