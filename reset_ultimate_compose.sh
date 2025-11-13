#!/usr/bin/env bash
set -u

STACK=/opt/ffactory/stack
APPS=/opt/ffactory/apps
PROJECT=ffactory
COMPOSE=$STACK/docker-compose.ultimate.yml
ENVF=$STACK/.env

ts(){ date -u +%Y%m%d_%H%M%S; }
log(){ printf '\n[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
ok(){  printf 'OK: %s\n' "$*"; }
warn(){ printf 'WARN: %s\n' "$*" >&2; }

mkdir -p "$STACK" "$APPS"

# 1) نسخ احتياطي للملف القديم
if [ -s "$COMPOSE" ]; then
  cp -a "$COMPOSE" "${COMPOSE}.bak.$(ts)"
  ok "backup: ${COMPOSE}.bak.$(ts)"
fi

# 2) ضمان .env
touch "$ENVF"
grep -q '^PGUSER='      "$ENVF" || echo 'PGUSER=forensic_user'        >>"$ENVF"
grep -q '^PGPASSWORD='  "$ENVF" || echo 'PGPASSWORD=STRONG_PASS'      >>"$ENVF"
grep -q '^PGDB='        "$ENVF" || echo 'PGDB=forensic_db'            >>"$ENVF"
grep -q '^PGPORT='      "$ENVF" || echo 'PGPORT=5433'                 >>"$ENVF"
grep -q '^NEO4J_AUTH='  "$ENVF" || echo 'NEO4J_AUTH=none'             >>"$ENVF"
grep -q '^MINIO_ROOT_USER='     "$ENVF" || echo 'MINIO_ROOT_USER=minio'       >>"$ENVF"
grep -q '^MINIO_ROOT_PASSWORD=' "$ENVF" || echo 'MINIO_ROOT_PASSWORD=minio123'>>"$ENVF"
grep -q '^MINIO_PORT='          "$ENVF" || echo 'MINIO_PORT=9001'             >>"$ENVF"

# 3) كتابة ملف compose نظيف
cat >"$COMPOSE" <<'YML'
version: "3.8"
services:
  db:
    image: postgres:16
    environment:
      POSTGRES_USER: ${PGUSER}
      POSTGRES_PASSWORD: ${PGPASSWORD}
      POSTGRES_DB: ${PGDB}
    ports: ["127.0.0.1:${PGPORT}:5432"]
    healthcheck:
      test: ["CMD-SHELL","pg_isready -U ${PGUSER} -d ${PGDB} -h localhost"]
      interval: 10s
      timeout: 5s
      retries: 10
    volumes:
      - pgdata:/var/lib/postgresql/data
      - ./init.sql:/docker-entrypoint-initdb.d/10-init.sql:ro

  redis:
    image: redis:7-alpine
    ports: ["127.0.0.1:6379:6379"]

  minio:
    image: minio/minio:latest
    command: server /data --console-address ":9001"
    environment:
      MINIO_ROOT_USER: ${MINIO_ROOT_USER}
      MINIO_ROOT_PASSWORD: ${MINIO_ROOT_PASSWORD}
    ports: ["127.0.0.1:9000:9000","127.0.0.1:${MINIO_PORT}:9001"]
    volumes:
      - minio:/data

  metabase:
    image: metabase/metabase:latest
    ports: ["127.0.0.1:3000:3000"]
    environment:
      MB_DB_TYPE: postgres
      MB_DB_DBNAME: ${PGDB}
      MB_DB_PORT: 5432
      MB_DB_USER: ${PGUSER}
      MB_DB_PASS: ${PGPASSWORD}
      MB_DB_HOST: db
    depends_on:
      db: {condition: service_healthy}

  neo4j:
    image: neo4j:5
    environment:
      NEO4J_AUTH: ${NEO4J_AUTH}
      NEO4J_server_default__listen__address: 0.0.0.0
      NEO4J_server_bolt_advertised__address: neo4j:7687
      NEO4J_server_http_advertised__address: neo4j:7474
    ports: ["127.0.0.1:7474:7474","127.0.0.1:7687:7687"]
    volumes:
      - neo4j:/data
    healthcheck:
      test: ["CMD","wget","-qO-","http://localhost:7474"]
      interval: 10s
      timeout: 5s
      retries: 20

  correlation-engine:
    build: ../apps/correlation-engine
    environment:
      NEO4J_URI: bolt://neo4j:7687
      NEO4J_AUTH: ${NEO4J_AUTH}
      DB_URL: postgresql://${PGUSER}:${PGPASSWORD}@db:5432/${PGDB}
    depends_on:
      db: {condition: service_healthy}
      neo4j: {condition: service_healthy}
    healthcheck:
      test: ["CMD","curl","-fsS","http://localhost:8005/health"]
      interval: 30s
      timeout: 5s
      retries: 5
    ports: ["127.0.0.1:8005:8005"]

volumes:
  pgdata:
  neo4j:
  minio:
YML

# 4) init.sql بسيط وآمن
cat >"$STACK/init.sql" <<'SQL'
CREATE TABLE IF NOT EXISTS timeline_events(
  id bigserial PRIMARY KEY,
  case_id text,
  job_id text,
  timestamp timestamptz DEFAULT now(),
  description text,
  source text
);
CREATE TABLE IF NOT EXISTS scan_results(
  id bigserial PRIMARY KEY,
  case_id text,
  sha256 text,
  score int
);
CREATE TABLE IF NOT EXISTS decryption_failures(
  id bigserial PRIMARY KEY,
  case_id text,
  failure_type text,
  failure_timestamp timestamptz DEFAULT now()
);
SQL

# 5) تأكيد أن Dockerfile يشغّل FastAPI على 8005
DF="$APPS/correlation-engine/Dockerfile"
mkdir -p "$APPS/correlation-engine"
if [ -f "$DF" ]; then
  if ! grep -q 'uvicorn.*--port","8005' "$DF"; then
    sed -i '/^CMD/d' "$DF"
    echo 'CMD ["uvicorn","correlation_service:app","--host","0.0.0.0","--port","8005"]' >>"$DF"
  fi
else
  warn "Dockerfile غير موجود لـ correlation-engine. تأكد من وجوده."
fi

# 6) تحقق بنيوي قبل التشغيل
if docker compose -p "$PROJECT" -f "$COMPOSE" config >/dev/null 2>&1; then
  ok "compose config valid"
else
  warn "compose config غير صالح"
fi

# 7) تشغيل تدريجي
docker compose -p "$PROJECT" -f "$COMPOSE" up -d --build db redis minio neo4j metabase || true
# انتظار صحة db و neo4j
timeout 180 bash -c 'until docker inspect -f "{{.State.Health.Status}}" ffactory-db-1 2>/dev/null | grep -q healthy; do sleep 3; done' || true
timeout 240 bash -c 'until docker inspect -f "{{.State.Health.Status}}" ffactory-neo4j 2>/dev/null | grep -q healthy; do sleep 3; done' || true

docker compose -p "$PROJECT" -f "$COMPOSE" up -d --build correlation-engine || true

# 8) ملخص
docker compose -p "$PROJECT" -f "$COMPOSE" ps
echo "curl -fsS http://127.0.0.1:8005/health || true"
