#!/usr/bin/env bash
set -Eeuo pipefail

FACTORY=/opt/ffactory
STACK=$FACTORY/stack
APPS=$FACTORY/apps
PROJECT=ffactory
ENVF=$STACK/.env

req(){ command -v "$1" >/dev/null || { apt-get update -y && apt-get install -y --no-install-recommends "$1"; }; }

# تبعيات خفيفة
req curl; req jq

echo "== 0) تحضير هيكل العمل =="
mkdir -p "$STACK" "$APPS" \
         "$FACTORY/data/warehouse" "$FACTORY/data/object" "$FACTORY/data/cache" \
         "$STACK/config"

# .env آمن إن لم يوجد
if [ ! -f "$ENVF" ]; then
  cat >"$ENVF" <<'ENV'
PGUSER=forensic_user
PGPASSWORD=STRONG_SECURE_PASSWORD_1234
PGDB=forensic_db
PGPORT=5433

MINIO_ROOT_USER=minio_admin
MINIO_ROOT_PASSWORD=MINIO_STRONG_PASSWORD_5678
MINIO_PORT=9000
MINIO_CON=9001

TZ=Asia/Kuwait
ENV
fi

# init.sql أساسي
cat >"$STACK/init.sql" <<'SQL'
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";
CREATE TABLE IF NOT EXISTS cases(
  case_id TEXT PRIMARY KEY,
  case_name TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'OPEN',
  owner  TEXT NOT NULL,
  created_ts TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
SQL

# مفاتيح لخدمة quantum-security
echo '{}' > "$STACK/config/quantum_keys.json"

echo "== 1) وحدة extractor للتجربة =="
WORKING_DIR="/opt/ultimate_forensics"
APP_DIR="$WORKING_DIR/extractor_unit"
IMAGE_NAME="forensic-ultimate-extractor"
rm -rf "$WORKING_DIR" && mkdir -p "$APP_DIR"

cat > "$APP_DIR/requirements.txt" <<'REQ'
Pillow==10.4.0
imagehash==4.3.1
requests==2.32.3
psycopg2-binary==2.9.9
numpy==1.26.4
REQ

cat > "$APP_DIR/Dockerfile" <<'DOCKERFILE'
FROM python:3.11-slim
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends sqlite3 && rm -rf /var/lib/apt/lists/*
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["python","ultimate_extractor.py"]
DOCKERFILE

cat > "$APP_DIR/ultimate_extractor.py" <<'PY'
import time, imagehash
from PIL import Image
DUMMY=b'\x00\x00\x00\x00\x89PNG\r\n\x1a\nX\x00\x00SQLite format 3\x00INSERT INTO x VALUES("DELETED","2025-10-30","secret")'
def carve(d):
    sig=b'\x89PNG\r\n\x1a\n'; i=d.find(sig); return ("PNG Image Fragment Found", i) if i!=-1 else ("No known file signatures found",-1)
def wal(d):
    pat=b'"DELETED","2025-10-30"'; i=d.find(pat); 
    return "found deleted @"+str(i) if i!=-1 else "no deleted rows"
def ph():
    a=Image.new('RGB',(100,100),'red'); b=Image.new('RGB',(100,100),'red'); b.putpixel((1,1),(0,0,0))
    h1=imagehash.phash(a); h2=imagehash.phash(b); diff=h1-h2
    return ("Forgery Detected", int(diff)) if diff>5 else ("Image Integrity OK", int(diff))
if __name__=="__main__":
    print("--- start ---", time.ctime()); print("carve:",carve(DUMMY)); print("wal:",wal(DUMMY)); print("pHash:",ph())
PY

docker build -t "$IMAGE_NAME" "$APP_DIR" >/dev/null
docker run --rm "$IMAGE_NAME" || true

echo "== 2) تطبيقات مصغرة =="
# neural-core
mkdir -p "$APPS/neural-core"
cat > "$APPS/neural-core/requirements.txt" <<'REQ'
fastapi==0.115.0
uvicorn[standard]==0.30.6
numpy==1.26.4
requests==2.32.3
REQ
cat > "$APPS/neural-core/Dockerfile" <<'DOCKERFILE'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["uvicorn","neural_brain:app","--host","0.0.0.0","--port","8000"]
DOCKERFILE
cat > "$APPS/neural-core/neural_brain.py" <<'PY'
from fastapi import FastAPI
from pydantic import BaseModel
import numpy as np, time
app=FastAPI(title="neural-core")
class In(BaseModel):
    text: str|None=None; images:list[str]|None=None; audio:str|None=None
@app.get("/health") 
def h(): return {"status":"ok","time":time.time()}
@app.post("/analyze")
def a(i:In):
    r={}
    if i.text: r["text"]={"risk_score":0.21}
    if i.images: r["images"]={"risk_score":0.18,"count":len(i.images)}
    if i.audio: r["audio"]={"risk_score":0.12}
    s=[v.get("risk_score",0) for v in r.values()]
    r["fusion"]={"combined_risk":float(np.mean(s)) if s else 0.0}
    return r
PY

# media-forensics-pro
mkdir -p "$APPS/media-forensics-pro"
cat > "$APPS/media-forensics-pro/requirements.txt" <<'REQ'
fastapi==0.115.0
uvicorn[standard]==0.30.6
opencv-python-headless==4.10.0.84
Pillow==10.4.0
imagehash==4.3.1
python-magic==0.4.27
requests==2.32.3
REQ
cat > "$APPS/media-forensics-pro/Dockerfile" <<'DOCKERFILE'
FROM python:3.11-slim
RUN apt-get update && apt-get install -y --no-install-recommends ffmpeg libmagic1 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["uvicorn","service:app","--host","0.0.0.0","--port","8001"]
DOCKERFILE
cat > "$APPS/media-forensics-pro/service.py" <<'PY'
from fastapi import FastAPI
from pydantic import BaseModel
import requests, os
app=FastAPI(title="media-forensics-pro")
NC=os.getenv("NEURAL_CORE_URL","http://neural-core:8000")
class In(BaseModel): images:list[str]|None=None; audio:str|None=None
@app.get("/health") 
def h(): return {"status":"ok"}
@app.post("/analyze_media")
def am(i:In):
    r=requests.post(f"{NC}/analyze",json={"images":i.images,"audio":i.audio},timeout=5)
    r.raise_for_status(); return {"media":"ok","core":r.json()}
PY

# social-intelligence
mkdir -p "$APPS/social-intelligence"
cat > "$APPS/social-intelligence/requirements.txt" <<'REQ'
fastapi==0.115.0
uvicorn[standard]==0.30.6
redis==5.0.8
requests==2.32.3
REQ
cat > "$APPS/social-intelligence/Dockerfile" <<'DOCKERFILE'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["uvicorn","social:app","--host","0.0.0.0","--port","8002"]
DOCKERFILE
cat > "$APPS/social-intelligence/social.py" <<'PY'
from fastapi import FastAPI
from pydantic import BaseModel
import os, requests
app=FastAPI(title="social-intelligence")
NC=os.getenv("NEURAL_CORE_URL","http://neural-core:8000")
class Post(BaseModel): text:str
@app.get("/health") 
def h(): return {"status":"ok"}
@app.post("/analyze_post")
def ap(p:Post):
    out=requests.post(f"{NC}/analyze",json={"text":p.text},timeout=5).json()
    return {"risk":out.get("text",{}).get("risk_score",0.0),"core":out}
PY

# quantum-security
mkdir -p "$APPS/quantum-security"
cat > "$APPS/quantum-security/requirements.txt" <<'REQ'
fastapi==0.115.0
uvicorn[standard]==0.30.6
REQ
cat > "$APPS/quantum-security/Dockerfile" <<'DOCKERFILE'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["uvicorn","qs:app","--host","0.0.0.0","--port","8003"]
DOCKERFILE
cat > "$APPS/quantum-security/qs.py" <<'PY'
from fastapi import FastAPI
import json, os
app=FastAPI(title="quantum-security")
@app.get("/health")
def h():
    try:
        p="/app/keys/quantum_keys.json"
        data=json.load(open(p)) if os.path.exists(p) else {}
        return {"status":"ok","keys":bool(data)}
    except Exception as e:
        return {"status":"err","error":str(e)}
PY

# ai-reporting
mkdir -p "$APPS/ai-reporting"
cat > "$APPS/ai-reporting/requirements.txt" <<'REQ'
fastapi==0.115.0
uvicorn[standard]==0.30.6
psycopg2-binary==2.9.9
requests==2.32.3
REQ
cat > "$APPS/ai-reporting/Dockerfile" <<'DOCKERFILE'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["uvicorn","reporting:app","--host","0.0.0.0","--port","8080"]
DOCKERFILE
cat > "$APPS/ai-reporting/reporting.py" <<'PY'
from fastapi import FastAPI, Query
import os, psycopg2, requests
app=FastAPI(title="ai-reporting")
DB=os.getenv("DB_URL"); NC=os.getenv("NEURAL_CORE_URL","http://neural-core:8000")
@app.get("/health")
def h():
    ok_db=ok_nc=False
    try: psycopg2.connect(DB).close(); ok_db=True
    except: pass
    try: requests.get(f"{NC}/health",timeout=2).raise_for_status(); ok_nc=True
    except: pass
    return {"db":ok_db,"neural_core":ok_nc}
@app.get("/report")
def r(case_id: str = Query(...)):
    return {"case_id":case_id,"summary":"stub","next_actions":["check timeline","review media"]}
PY

echo "== 3) docker-compose.ultimate.yml =="
cat > "$STACK/docker-compose.ultimate.yml" <<'YML'
services:
  db:
    image: postgres:16
    restart: unless-stopped
    environment:
      POSTGRES_USER: ${PGUSER}
      POSTGRES_PASSWORD: ${PGPASSWORD}
      POSTGRES_DB: ${PGDB}
      TZ: ${TZ}
    volumes:
      - /opt/ffactory/data/warehouse:/var/lib/postgresql/data
      - ./init.sql:/docker-entrypoint-initdb.d/init.sql
    ports:
      - "127.0.0.1:${PGPORT}:5432"
    healthcheck:
      test: ["CMD-SHELL","pg_isready -U ${PGUSER} -d ${PGDB} -h 127.0.0.1 -p 5432"]
      interval: 10s
      timeout: 5s
      retries: 12

  redis:
    image: redis:7-alpine
    restart: unless-stopped
    volumes:
      - /opt/ffactory/data/cache:/data

  minio:
    image: minio/minio:latest
    command: server /data --console-address ":${MINIO_CON}" --json
    environment:
      MINIO_ROOT_USER: ${MINIO_ROOT_USER}
      MINIO_ROOT_PASSWORD: ${MINIO_ROOT_PASSWORD}
    volumes:
      - /opt/ffactory/data/object:/data
    ports:
      - "127.0.0.1:${MINIO_PORT}:9000"
      - "127.0.0.1:${MINIO_CON}:9001"

  metabase:
    image: metabase/metabase:latest
    restart: unless-stopped
    environment:
      MB_DB_TYPE: postgres
      MB_DB_DBNAME: ${PGDB}
      MB_DB_USER: ${PGUSER}
      MB_DB_PASS: ${PGPASSWORD}
      MB_DB_HOST: db
    depends_on: [db]
    ports:
      - "127.0.0.1:3000:3000"

  ollama:
    image: ollama/ollama:latest
    restart: unless-stopped
    command: serve
    ports:
      - "127.0.0.1:11434:11434"

  neural-core:
    build: ../apps/neural-core
    environment:
      DB_URL: postgresql://${PGUSER}:${PGPASSWORD}@db:5432/${PGDB}
      REDIS_URL: redis://redis:6379
    depends_on: [db, redis]
    ports:
      - "127.0.0.1:8000:8000"
    volumes:
      - neural_models:/models
      - ../data/training:/training_data:ro

  media-forensics-pro:
    build: ../apps/media-forensics-pro
    environment:
      NEURAL_CORE_URL: http://neural-core:8000
    depends_on: [neural-core]

  social-intelligence:
    build: ../apps/social-intelligence
    environment:
      NEURAL_CORE_URL: http://neural-core:8000
      DB_URL: postgresql://${PGUSER}:${PGPASSWORD}@db:5432/${PGDB}
      REDIS_URL: redis://redis:6379
    depends_on: [neural-core, db, redis]

  quantum-security:
    build: ../apps/quantum-security
    configs:
      - source: quantum_keys
        target: /app/keys/quantum_keys.json

  ai-reporting:
    build: ../apps/ai-reporting
    environment:
      NEURAL_CORE_URL: http://neural-core:8000
      DB_URL: postgresql://${PGUSER}:${PGPASSWORD}@db:5432/${PGDB}
    depends_on: [neural-core, db]
    ports:
      - "127.0.0.1:8080:8080"

  neo4j:
    image: neo4j:latest
    environment:
      NEO4J_AUTH: none
    ports:
      - "127.0.0.1:7687:7687"
      - "127.0.0.1:7474:7474"

volumes:
  neural_models:

configs:
  quantum_keys:
    file: ./config/quantum_keys.json
YML

echo "== 4) تشغيل =="
cd "$STACK"
docker compose -p "$PROJECT" -f docker-compose.ultimate.yml up -d --build --remove-orphans

echo "== 5) فحوص =="
# فحص Postgres من داخل الحاوية لتفادي اعتماد psql على المضيف
. "$ENVF"
tries=0
until docker compose -p "$PROJECT" -f docker-compose.ultimate.yml exec -T db pg_isready -U "$PGUSER" -d "$PGDB" -h 127.0.0.1 -p 5432 >/dev/null 2>&1 || [ $tries -ge 30 ]; do
  sleep 2; tries=$((tries+1))
done
docker compose -p "$PROJECT" -f docker-compose.ultimate.yml exec -T db psql -U "$PGUSER" -d "$PGDB" -Atqc "select 1" >/dev/null && echo "[OK] postgres" || echo "[FAIL] postgres"

curl -sf http://127.0.0.1:3000 >/dev/null && echo "[OK] metabase" || echo "[WARN] metabase"
curl -sf http://127.0.0.1:11434/api/tags >/dev/null && echo "[OK] ollama" || echo "[WARN] ollama"
curl -sf http://127.0.0.1:8000/health >/dev/null && echo "[OK] neural-core" || echo "[WARN] neural-core"
curl -sf http://127.0.0.1:8080/health >/dev/null && echo "[OK] ai-reporting" || echo "[WARN] ai-reporting"

echo "done."
