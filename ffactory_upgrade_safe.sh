#!/usr/bin/env bash
set -Eeuo pipefail

FACTORY=/opt/ffactory
STACK=$FACTORY/stack
APPS=$FACTORY/apps
ENVF=$STACK/.env
PROJECT=ffactory

# --- helpers ---
getenv(){ grep -E "^$1=" "$ENVF" 2>/dev/null | cut -d= -f2- || true; }
ts(){ date -u +%Y%m%d_%H%M%S; }

PGUSER=$(getenv PGUSER); PGPASSWORD=$(getenv PGPASSWORD); PGDB=$(getenv PGDB)
[ -z "$PGUSER" ] && PGUSER=forensic_user
[ -z "$PGDB" ] && PGDB=forensic_db

mkdir -p $FACTORY/backup $APPS/{triage,media-analyzer,language-processor}
BACKUP_DIR=$FACTORY/backup/upgrade_$(ts); mkdir -p "$BACKUP_DIR"

command -v jq >/dev/null || { apt-get update -y && apt-get install -y jq; }

echo "== 1) نسخ احتياطي آمن =="
# DB عبر خدمة compose (لا تعتمد على اسم الحاوية)
if docker compose -p "$PROJECT" -f "$STACK/docker-compose.core.yml" ps db >/dev/null 2>&1; then
  echo "  -> dump db $PGDB"
  PGPASSWORD="$PGPASSWORD" docker compose -p "$PROJECT" -f "$STACK/docker-compose.core.yml" exec -T db \
    pg_dump -U "$PGUSER" -d "$PGDB" -Fc | gzip > "$BACKUP_DIR/db_$(ts).dump.gz"
else
  echo "  !! تحذير: خدمة db غير متاحة، تخطّي نسخ DB"
fi

# MinIO من مجلد المضيف
if [ -d "$FACTORY/data/object" ]; then
  echo "  -> tar MinIO data"
  tar -C "$FACTORY/data" -czf "$BACKUP_DIR/minio_object_$(ts).tgz" object
fi

# Ollama إن وُجدت
OLL=$(docker ps --format '{{.Names}}' | grep -E '^ffactory-ollama(-[0-9]+)?$' | head -n1 || true)
if [ -n "$OLL" ]; then
  echo "  -> copy ollama models"
  mkdir -p "$BACKUP_DIR/ollama"
  docker cp "$OLL":/root/.ollama "$BACKUP_DIR/ollama" >/dev/null 2>&1 || true
fi

echo "== 2) فحص المساحة =="
df -h $FACTORY | tee "$BACKUP_DIR/df.txt"
du -sh $FACTORY/data/* 2>/dev/null | tee "$BACKUP_DIR/du_data.txt" || true

echo "== 3) إنشاء تطبيقات الخدمات الجديدة =="
# triage
cat > $APPS/triage/Dockerfile <<'DOCKER'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["python","-u","main.py"]
DOCKER
cat > $APPS/triage/requirements.txt <<'REQ'
psycopg2-binary==2.9.9
redis==4.5.4
python-magic==0.4.27
requests==2.31.0
REQ
cat > $APPS/triage/main.py <<'PY'
import os,time,psycopg2,redis
from datetime import datetime
print("🔍 Triage starting...")
time.sleep(8)
conn=psycopg2.connect(os.getenv('POSTGRES_URL'))
r=redis.from_url(os.getenv('REDIS_URL'))
print("✅ Triage connected")
while True:
  print("Triage tick", datetime.utcnow().isoformat()); time.sleep(30)
PY

# media-analyzer
cat > $APPS/media-analyzer/Dockerfile <<'DOCKER'
FROM python:3.11-slim
RUN apt-get update && apt-get install -y ffmpeg libmagic1 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["python","-u","main.py"]
DOCKER
cat > $APPS/media-analyzer/requirements.txt <<'REQ'
psycopg2-binary==2.9.9
redis==4.5.4
Pillow==9.5.0
python-magic==0.4.27
REQ
cat > $APPS/media-analyzer/main.py <<'PY'
import time
from datetime import datetime
print("🎭 Media Analyzer starting...")
time.sleep(12)
print("✅ Media Analyzer ready")
while True:
  print("Media tick", datetime.utcnow().isoformat()); time.sleep(30)
PY

# language-processor
cat > $APPS/language-processor/Dockerfile <<'DOCKER'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["python","-u","main.py"]
DOCKER
cat > $APPS/language-processor/requirements.txt <<'REQ'
psycopg2-binary==2.9.9
redis==4.5.4
requests==2.31.0
arabic-reshaper==3.0.0
python-bidi==0.4.2
REQ
cat > $APPS/language-processor/main.py <<'PY'
import os,time,requests
from datetime import datetime
OLL=os.getenv('OLLAMA_URL','http://ollama:11434')
print("🌍 Arabic NLP starting...")
time.sleep(15)
ok=False
for i in range(10):
  try:
    requests.get(f"{OLL}/api/tags",timeout=3).raise_for_status()
    ok=True; break
  except Exception:
    time.sleep(3)
print("✅ Ollama OK" if ok else "⚠️ Ollama not reachable")
while True:
  print("NLP tick", datetime.utcnow().isoformat()); time.sleep(30)
PY

echo "== 4) ملف compose للخدمات الجديدة (مع شبكة المشروع) =="
cat > $STACK/docker-compose.new-services.yml <<'YML'
version: "3.8"
services:
  triage:
    build: ../apps/triage
    container_name: ffactory-triage
    restart: unless-stopped
    networks: [ffactory_default]
    depends_on: [db, redis]
    environment:
      - POSTGRES_URL=postgresql://${PGUSER}:${PGPASSWORD}@db:5432/${PGDB}
      - REDIS_URL=redis://redis:6379
    volumes:
      - ../data/object:/data:ro

  media-analyzer:
    build: ../apps/media-analyzer
    container_name: ffactory-media-analyzer
    restart: unless-stopped
    networks: [ffactory_default]
    depends_on: [db, redis]
    environment:
      - POSTGRES_URL=postgresql://${PGUSER}:${PGPASSWORD}@db:5432/${PGDB}
      - REDIS_URL=redis://redis:6379
    volumes:
      - ../data/object:/data:ro

  language-processor:
    build: ../apps/language-processor
    container_name: ffactory-language-processor
    restart: unless-stopped
    networks: [ffactory_default]
    depends_on: [db, redis]
    environment:
      - POSTGRES_URL=postgresql://${PGUSER}:${PGPASSWORD}@db:5432/${PGDB}
      - REDIS_URL=redis://redis:6379
      - OLLAMA_URL=http://ollama:11434

networks:
  ffactory_default:
    external: true
    name: ffactory_default
YML

echo "== 5) تشغيل الخدمات الجديدة منفصلة أولاً =="
cd "$STACK"
docker compose -p "$PROJECT" -f docker-compose.new-services.yml up -d --build

echo "== 6) دمجها داخل docker-compose.apps.yml بشكل دائم =="
cp -a docker-compose.apps.yml docker-compose.apps.yml.bak.$(ts) || true
cat >> docker-compose.apps.yml <<'YML'

  triage:
    build: ../apps/triage
    container_name: ffactory-triage
    restart: unless-stopped
    depends_on: [db, redis]
    environment:
      - POSTGRES_URL=postgresql://${PGUSER}:${PGPASSWORD}@db:5432/${PGDB}
      - REDIS_URL=redis://redis:6379
    volumes:
      - ../data/object:/data:ro

  media-analyzer:
    build: ../apps/media-analyzer
    container_name: ffactory-media-analyzer
    restart: unless-stopped
    depends_on: [db, redis]
    environment:
      - POSTGRES_URL=postgresql://${PGUSER}:${PGPASSWORD}@db:5432/${PGDB}
      - REDIS_URL=redis://redis:6379
    volumes:
      - ../data/object:/data:ro

  language-processor:
    build: ../apps/language-processor
    container_name: ffactory-language-processor
    restart: unless-stopped
    depends_on: [db, redis]
    environment:
      - POSTGRES_URL=postgresql://${PGUSER}:${PGPASSWORD}@db:5432/${PGDB}
      - REDIS_URL=redis://redis:6379
      - OLLAMA_URL=http://ollama:11434
YML

echo "== 7) إيقاف الملف المؤقت وتشغيل الملف الرئيسي =="
docker compose -p "$PROJECT" -f docker-compose.new-services.yml down || true
docker compose -p "$PROJECT" -f docker-compose.apps.yml up -d --build

echo "== 8) تحقق سريع =="
docker compose -p "$PROJECT" -f docker-compose.core.yml ps
docker compose -p "$PROJECT" -f docker-compose.apps.yml ps
ss -ltnp | egrep '5432|5433|6379|9000|9001|3000|11434|7474|7687' || true

echo "تم."
