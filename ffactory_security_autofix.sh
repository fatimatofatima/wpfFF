#!/usr/bin/env bash
set -Eeuo pipefail

FACTORY="/opt/ffactory"
STACK="$FACTORY/stack"
APPS="$FACTORY/apps"

echo "🧰 إعداد الأدلة..."
mkdir -p "$APPS"/{risk-analyzer,intrusion-detector}
mkdir -p "$STACK"

# ---------- risk-analyzer ----------
cat > "$APPS/risk-analyzer/Dockerfile" <<'DOCKERFILE'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["python", "-u", "main.py"]
DOCKERFILE

cat > "$APPS/risk-analyzer/requirements.txt" <<'REQ'
psycopg2-binary==2.9.9
numpy==1.24.3
REQ

cat > "$APPS/risk-analyzer/main.py" <<'PY'
import os, asyncio, logging, psycopg2, numpy as np
from datetime import datetime
from typing import Dict, List, Any

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

class AdvancedRiskAnalyzer:
    def __init__(self):
        self.db_url = os.getenv("POSTGRES_URL")
        self.thresholds = {'high':0.8,'medium':0.5,'low':0.3}

    async def real_time_risk_monitoring(self)->Dict[str,Any]:
        out = {'timestamp': datetime.now().isoformat(), 'active_risks':{}, 'alerts':[]}
        try:
            conn = psycopg2.connect(self.db_url); cur = conn.cursor()
            cur.execute("SELECT id, analyzer_type, created_at FROM analysis_results WHERE created_at >= NOW()-INTERVAL '1 hour'")
            _ = cur.fetchall()
            # مثال بسيط: فشل تسجيل الدخول في آخر ساعة
            cur.execute("""SELECT user_id, login_time, ip_address FROM login_attempts
                           WHERE success=false AND login_time >= NOW()-INTERVAL '1 hour'""")
            rows = cur.fetchall()
            out['active_risks']['suspicious_logins'] = [{'user_id':r[0],'login_time':str(r[1]),'ip':r[2]} for r in rows]
            if rows:
                out['alerts'].append({'type':'suspicious_logins','severity':'MEDIUM',
                                      'description':f'تم رصد {len(rows)} محاولات فاشلة'})
            cur.close(); conn.close()
        except Exception as e:
            logger.error(f"rt risk error: {e}")
        return out

async def main():
    a = AdvancedRiskAnalyzer()
    logger.info("🎯 Risk Analyzer running")
    while True:
        rt = await a.real_time_risk_monitoring()
        if rt.get('alerts'):
            logger.warning(f"⚠️  Alerts: {len(rt['alerts'])}")
        await asyncio.sleep(30)

if __name__ == "__main__":
    asyncio.run(main())
PY

# ---------- intrusion-detector ----------
cat > "$APPS/intrusion-detector/Dockerfile" <<'DOCKERFILE'
FROM python:3.11-slim
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    tshark tcpdump iproute2 procps libpcap0.8 \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["python", "-u", "main.py"]
DOCKERFILE

cat > "$APPS/intrusion-detector/requirements.txt" <<'REQ'
psycopg2-binary==2.9.9
REQ

cat > "$APPS/intrusion-detector/main.py" <<'PY'
import os, asyncio, logging, psycopg2
from typing import List, Dict, Any
from datetime import datetime

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

class AdvancedIntrusionDetector:
    def __init__(self):
        self.db_url = os.getenv("POSTGRES_URL")

    async def detect_port_scans(self) -> List[Dict]:
        try:
            conn = psycopg2.connect(self.db_url); cur = conn.cursor()
            cur.execute("""
                SELECT source_ip, COUNT(DISTINCT destination_port) AS ports_cnt
                FROM network_events
                WHERE event_time >= NOW() - INTERVAL '1 minute'
                  AND event_type = 'connection_attempt'
                GROUP BY source_ip
                HAVING COUNT(DISTINCT destination_port) >= 10
            """)
            rows = cur.fetchall()
            cur.close(); conn.close()
            return [{'type':'port_scan','source_ip':r[0],'scanned_ports':r[1]} for r in rows]
        except Exception as e:
            logger.error(f"port-scan err: {e}")
            return []

    async def comprehensive_intrusion_detection(self)->Dict[str,Any]:
        scans = await self.detect_port_scans()
        level = 'CRITICAL' if len(scans)>=10 else 'HIGH' if len(scans)>=5 else 'LOW' if scans else 'MINIMAL'
        return {'timestamp': datetime.now().isoformat(),'detections': {'network_anomalies': scans},'threat_level': level}

async def main():
    d = AdvancedIntrusionDetector()
    logger.info("🛡️  Intrusion Detector running")
    while True:
        report = await d.comprehensive_intrusion_detection()
        if report['threat_level'] in ('HIGH','CRITICAL'):
            logger.warning(f"🚨 Threat Level: {report['threat_level']} | items={len(report['detections']['network_anomalies'])}")
        await asyncio.sleep(30)

if __name__ == "__main__":
    asyncio.run(main())
PY

# ---------- compose (security) ----------
cat > "$STACK/docker-compose.security.yml" <<'YML'
version: '3.8'
services:
  risk-analyzer:
    build: ../apps/risk-analyzer
    container_name: ffactory-risk-analyzer
    restart: unless-stopped
    environment:
      POSTGRES_URL: postgresql://${PGUSER}:${PGPASSWORD}@db:5432/${PGDB}
      REDIS_URL: redis://redis:6379
    depends_on:
      db:
        condition: service_healthy
      redis:
        condition: service_started
    networks: [ffactory]
    logging:
      driver: "json-file"
      options: { max-size: "10m", max-file: "3" }

  intrusion-detector:
    build: ../apps/intrusion-detector
    container_name: ffactory-intrusion-detector
    restart: unless-stopped
    environment:
      POSTGRES_URL: postgresql://${PGUSER}:${PGPASSWORD}@db:5432/${PGDB}
      REDIS_URL: redis://redis:6379
    # للوصول للشبكة الحقيقية (اختياري). إن سبّب تعارض، احذفه.
    network_mode: host
    cap_add: ["NET_ADMIN","NET_RAW"]
    security_opt:
      - no-new-privileges:true
    depends_on:
      db:
        condition: service_healthy
      redis:
        condition: service_started
    logging:
      driver: "json-file"
      options: { max-size: "10m", max-file: "3" }

networks:
  ffactory:
    external: true
    name: ffactory_default
YML

# ---------- SQL الجداول الناقصة ----------
cat > "$STACK/init_security.sql" <<'SQL'
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";

CREATE TABLE IF NOT EXISTS login_attempts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id TEXT NOT NULL,
  login_time TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  ip_address INET,
  success BOOLEAN NOT NULL DEFAULT false
);
CREATE INDEX IF NOT EXISTS idx_login_time ON login_attempts(login_time);
CREATE INDEX IF NOT EXISTS idx_login_user ON login_attempts(user_id);

CREATE TABLE IF NOT EXISTS network_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  event_time TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  event_type TEXT NOT NULL,
  source_ip INET,
  destination_ip INET,
  destination_port INT,
  protocol TEXT,
  bytes_sent BIGINT DEFAULT 0,
  bytes_received BIGINT DEFAULT 0,
  meta JSONB
);
CREATE INDEX IF NOT EXISTS idx_net_time ON network_events(event_time);
CREATE INDEX IF NOT EXISTS idx_net_type ON network_events(event_type);
CREATE INDEX IF NOT EXISTS idx_net_src ON network_events(source_ip);
CREATE INDEX IF NOT EXISTS idx_net_dst_port ON network_events(destination_port);
SQL

echo "🌐 التحقق من الشبكة..."
docker network create ffactory_default >/dev/null 2>&1 || true

# اسم حاوية قاعدة البيانات كما في ملفاتك الأساسية
DB_CONT="ffactory-db"

echo "🗃️  تطبيق سكربتات SQL..."
# init.sql الأساسي قد يكون مطبق، نتخطاه لو فشل
docker compose -p ffactory -f "$STACK/docker-compose.core.yml" exec -T db psql -U forensic_user -d forensic_db -c "SELECT 1;" >/dev/null
docker cp "$STACK/init_security.sql" "$DB_CONT":/docker-entrypoint-initdb.d/init_security.sql
docker compose -p ffactory -f "$STACK/docker-compose.core.yml" exec -T db \
  psql -U forensic_user -d forensic_db -v ON_ERROR_STOP=1 -f /docker-entrypoint-initdb.d/init_security.sql

echo "🧱 بناء وتشغيل وحدات الأمن..."
docker compose -p ffactory -f "$STACK/docker-compose.security.yml" up -d --build

echo "🧪 إدخال بيانات اختبار..."
docker compose -p ffactory -f "$STACK/docker-compose.core.yml" exec -T db psql -U forensic_user -d forensic_db <<'SQL'
INSERT INTO login_attempts(user_id, ip_address, success) VALUES
('u1','203.0.113.10',false),('u1','203.0.113.10',false),('u2','198.51.100.5',true);
INSERT INTO network_events(event_type,source_ip,destination_ip,destination_port,protocol)
SELECT 'connection_attempt','198.51.100.44','192.0.2.5',p,'tcp' FROM generate_series(20,40) AS p;
SQL

echo "📊 حالة الحاويات:"
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}" | grep -E "ffactory-(db|redis|risk-analyzer|intrusion-detector)"

echo "📜 آخر لوج:"
docker logs ffactory-risk-analyzer --tail=50 || true
docker logs ffactory-intrusion-detector --tail=50 || true

echo "✅ انتهى."
