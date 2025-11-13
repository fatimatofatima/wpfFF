#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT=ffactory
BASE=/opt/ffactory
STACK=$BASE/stack
APPS=$BASE/apps
CORE=$STACK/docker-compose.core.yml
ENVF=$STACK/.env

req(){ command -v "$1" >/dev/null || { apt-get update -y && apt-get install -y --no-install-recommends "$1"; }; }

echo "== prep =="
mkdir -p "$STACK" "$APPS/correlation-engine" "$STACK/config" "$BASE/data/warehouse" "$BASE/data/object" "$BASE/data/cache"

# .env الأساسية
touch "$ENVF"
grep -q '^PGUSER='     "$ENVF" || echo 'PGUSER=forensic_user'        >>"$ENVF"
grep -q '^PGPASSWORD=' "$ENVF" || echo 'PGPASSWORD=STRONG_PASS'      >>"$ENVF"
grep -q '^PGDB='       "$ENVF" || echo 'PGDB=forensic_db'            >>"$ENVF"
grep -q '^PGPORT='     "$ENVF" || echo 'PGPORT=5433'                 >>"$ENVF"
grep -q '^NEO4J_AUTH=' "$ENVF" || echo 'NEO4J_AUTH=none'             >>"$ENVF"
grep -q '^TZ='         "$ENVF" || echo 'TZ=Asia/Kuwait'              >>"$ENVF"

# 1) ملفات خدمة Neo4j و correlation-engine (Compose منفصلة لسلامة الدمج)
cat >"$STACK/docker-compose.neo4j.yml" <<'YML'
services:
  neo4j:
    image: neo4j:5
    container_name: ffactory-neo4j
    restart: unless-stopped
    environment:
      NEO4J_AUTH: none
    ports:
      - "127.0.0.1:7687:7687"
      - "127.0.0.1:7474:7474"
YML

cat >"$STACK/docker-compose.correlation.yml" <<'YML'
services:
  correlation-engine:
    build: ../apps/correlation-engine
    container_name: ffactory-correlation-engine
    restart: unless-stopped
    environment:
      DB_URL: postgresql://${PGUSER}:${PGPASSWORD}@db:5432/${PGDB}
      NEO4J_URI: bolt://neo4j:7687
      NEO4J_AUTH: ${NEO4J_AUTH}
    depends_on:
      - db
      - neo4j
YML

# 2) كود محرك الترابط المصحح
cat >"$APPS/correlation-engine/engine.py" <<'PY'
import os
import json
import psycopg2
import psycopg2.extras as pgx
from neo4j import GraphDatabase
from typing import Dict, List, Any, Optional

DB_URL      = os.getenv("DB_URL", "postgresql://user:password@db:5432/db_name")
NEO4J_URI   = os.getenv("NEO4J_URI", "bolt://neo4j:7687")
NEO4J_AUTH_ENV = os.getenv("NEO4J_AUTH", "none")

def _parse_neo4j_auth(auth_env: str) -> Optional[tuple]:
    auth_env = (auth_env or "").strip()
    if not auth_env or auth_env.lower() == "none":
        return None
    if ":" in auth_env:
        user, pwd = auth_env.split(":", 1)
        return (user, pwd)
    user = os.getenv("NEO4J_USER"); pwd = os.getenv("NEO4J_PASSWORD")
    return (user, pwd) if user and pwd else None

class CorrelationEngine:
    def __init__(self):
        self.pg_conn = psycopg2.connect(DB_URL, connect_timeout=5, application_name="correlation_engine")
        auth = _parse_neo4j_auth(NEO4J_AUTH_ENV)
        self.neo4j_driver = GraphDatabase.driver(NEO4J_URI) if auth is None else GraphDatabase.driver(NEO4J_URI, auth=auth)

    def close(self):
        try:
            if self.pg_conn: self.pg_conn.close()
        finally:
            if self.neo4j_driver: self.neo4j_driver.close()

    def run_correlation(self, case_id: str) -> Dict[str, Any]:
        entities = self._extract_entities_from_postgres(case_id)
        self._ensure_neo4j_constraints()
        self._build_initial_graph(entities)
        suspicious_paths = self._find_suspicious_paths()
        intent_summary = self._analyze_intent_and_failures(case_id)
        return {
            "graph_nodes": len(entities.get("timeline", [])) + len(entities.get("risk", [])) + len(entities.get("failures", [])),
            "suspicious_paths_found": len(suspicious_paths),
            "suspicious_paths": suspicious_paths,
            "intent_summary": intent_summary
        }

    def _extract_entities_from_postgres(self, case_id: str) -> Dict[str, list]:
        with self.pg_conn.cursor(cursor_factory=pgx.DictCursor) as cur:
            cur.execute(
                "SELECT timestamp, description FROM timeline_events WHERE case_id = %s ORDER BY timestamp ASC LIMIT 100",
                (case_id,)
            )
            timeline_events = cur.fetchall()
            cur.execute(
                "SELECT sha256, score FROM scan_results WHERE case_id = %s AND score > 50",
                (case_id,)
            )
            high_risk_scans = cur.fetchall()
            cur.execute(
                "SELECT failure_type, failure_timestamp FROM decryption_failures WHERE case_id = %s",
                (case_id,)
            )
            failures = cur.fetchall()
        return {"timeline": timeline_events, "risk": high_risk_scans, "failures": failures}

    def _ensure_neo4j_constraints(self) -> None:
        stmts = [
            "CREATE CONSTRAINT file_hash IF NOT EXISTS FOR (f:File) REQUIRE f.hash IS UNIQUE",
            "CREATE INDEX event_ts IF NOT EXISTS FOR (e:Event) ON (e.ts)",
            "CREATE INDEX fail_type IF NOT EXISTS FOR (f:Failure) ON (f.type)"
        ]
        with self.neo4j_driver.session() as s:
            for q in stmts: s.run(q)

    def _build_initial_graph(self, entities: Dict[str, list]) -> None:
        with self.neo4j_driver.session() as session:
            for f in entities.get("failures", []):
                ts = f["failure_timestamp"].isoformat() if f["failure_timestamp"] else None
                session.run("""
                    MERGE (fail:Failure {type: $type, timestamp: $ts})
                    MERGE (act:Activity {description: 'Attempted Decryption'})
                    MERGE (act)-[:CAUSED]->(fail)
                """, type=f["failure_type"], ts=ts)
            for r in entities.get("risk", []):
                session.run("""
                    MERGE (file:File {hash: $hash})
                    SET file.risk_score = $score, file.last_seen = timestamp()
                """, hash=r["sha256"], score=int(r["score"]))
            for t in entities.get("timeline", []):
                session.run("""
                    MERGE (evt:Event {ts: $ts})
                    SET evt.description = $desc
                """, ts=t["timestamp"].isoformat() if t["timestamp"] else None, desc=t["description"])
            # ربط أولي بسيط لتفعيل مسارات الاشتباه
            session.run("""
                MATCH (f:File),(fail:Failure)
                WITH f, fail LIMIT 10
                MERGE (f)-[:COMMUNICATED_WITH]->(fail)
            """)

    def _find_suspicious_paths(self) -> List[Dict[str, Any]]:
        query = """
        MATCH p=(f:File)-[:COMMUNICATED_WITH*1..2]-(fail:Failure)
        WHERE coalesce(f.risk_score,0) > 60
        RETURN f.hash AS file_hash, fail.type AS failure_type, length(p) AS path_len
        LIMIT 5
        """
        with self.neo4j_driver.session() as session:
            return [rec.data() for rec in session.run(query)]

    def _analyze_intent_and_failures(self, case_id: str) -> str:
        with self.pg_conn.cursor(cursor_factory=pgx.DictCursor) as cur:
            cur.execute("""
                SELECT COUNT(*) AS c FROM decryption_failures
                WHERE case_id = %s AND failure_type = 'CUSTOM_PROTECTION'
            """, (case_id,))
            row = cur.fetchone()
            custom_fail_count = int(row["c"]) if row else 0
        if custom_fail_count > 3:
            return f"High likelihood of intentional concealment: {custom_fail_count} CUSTOM_PROTECTION failures."
        return "Intentional concealment likelihood is moderate based on failures."

if __name__ == "__main__":
    eng = None
    try:
        eng = CorrelationEngine()
        print(json.dumps({"ready": True, "NEO4J_URI": NEO4J_URI}, ensure_ascii=False))
    finally:
        if eng: eng.close()
PY

cat >"$APPS/correlation-engine/requirements.txt" <<'REQ'
psycopg2-binary==2.9.9
neo4j>=5,<6
REQ

cat >"$APPS/correlation-engine/Dockerfile" <<'DOCKERFILE'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["python","engine.py"]
DOCKERFILE

# 3) تشغيل core إن لم يكن قيد التشغيل
if [ -f "$CORE" ]; then
  echo "== core up =="
  docker compose -p "$PROJECT" -f "$CORE" up -d
fi

# 4) تشغيل Neo4j + correlation-engine
echo "== neo4j + correlation =="
docker compose -p "$PROJECT" -f "$CORE" -f "$STACK/docker-compose.neo4j.yml" -f "$STACK/docker-compose.correlation.yml" up -d --build neo4j correlation-engine

# 5) تجهيز مخطط Postgres وتطعيم بيانات تجريبية
echo "== pg schema =="
set +u
source "$ENVF"
set -u
DB_ID=$(docker compose -p "$PROJECT" -f "$CORE" ps -q db || true)
if [ -n "${DB_ID:-}" ]; then
  docker exec -e PGPASSWORD="$PGPASSWORD" -i "$DB_ID" psql -U "$PGUSER" -d "$PGDB" -v ON_ERROR_STOP=1 <<'SQL'
CREATE TABLE IF NOT EXISTS timeline_events(
  case_id text NOT NULL,
  timestamp timestamptz NOT NULL,
  description text
);
CREATE TABLE IF NOT EXISTS scan_results(
  case_id text NOT NULL,
  sha256 text NOT NULL,
  score int NOT NULL
);
CREATE TABLE IF NOT EXISTS decryption_failures(
  case_id text NOT NULL,
  failure_type text NOT NULL,
  failure_timestamp timestamptz NOT NULL
);
-- عينات بسيطة
INSERT INTO timeline_events(case_id,timestamp,description)
VALUES ('DEMO', now() - interval '2 days','device boot'), ('DEMO', now() - interval '1 day','file transfer')
ON CONFLICT DO NOTHING;
INSERT INTO scan_results(case_id,sha256,score)
VALUES ('DEMO','demo_hash_1',75),('DEMO','demo_hash_2',30)
ON CONFLICT DO NOTHING;
INSERT INTO decryption_failures(case_id,failure_type,failure_timestamp)
VALUES ('DEMO','CUSTOM_PROTECTION', now() - interval '12 hours'),
       ('DEMO','CUSTOM_PROTECTION', now() - interval '11 hours'),
       ('DEMO','CRC_ERROR', now() - interval '10 hours')
ON CONFLICT DO NOTHING;
SQL
fi

# 6) فهرسة أساسية في Postgres
if [ -n "${DB_ID:-}" ]; then
  docker exec -e PGPASSWORD="$PGPASSWORD" -i "$DB_ID" psql -U "$PGUSER" -d "$PGDB" <<'SQL'
CREATE INDEX IF NOT EXISTS idx_te_case_ts ON timeline_events(case_id, timestamp);
CREATE INDEX IF NOT EXISTS idx_sr_case_score ON scan_results(case_id, score);
CREATE INDEX IF NOT EXISTS idx_df_case_type_ts ON decryption_failures(case_id, failure_type, failure_timestamp);
SQL
fi

# 7) اختبار تشغيل محرك الترابط فعليًا
echo "== correlation test =="
docker compose -p "$PROJECT" -f "$CORE" -f "$STACK/docker-compose.neo4j.yml" -f "$STACK/docker-compose.correlation.yml" exec -T correlation-engine python - <<'PY'
from engine import CorrelationEngine
import json
eng=CorrelationEngine()
out=eng.run_correlation('DEMO')
print(json.dumps(out, ensure_ascii=False, indent=2))
eng.close()
PY

# 8) فحوص صحة وموارد سريعة
echo "== health snapshot =="
echo "-- containers --"
docker ps --format '{{.Names}}\t{{.Status}}'
echo "-- restarts --"
for c in $(docker ps --format '{{.Names}}'); do printf "%s\t" "$c"; docker inspect "$c" -f '{{.RestartCount}}'; done
echo "-- stats --"
docker stats --no-stream --format '{{json .}}' | jq -s 'map({name:.Name,cpu:.CPUPerc,mem:.MemUsage,net:.NetIO})'
echo "-- pg ping --"
docker exec -e PGPASSWORD="$PGPASSWORD" -i "$DB_ID" psql -U "$PGUSER" -d "$PGDB" -Atqc "select now(),count(*) from pg_stat_activity"
echo "-- neo4j ping --"
docker compose -p "$PROJECT" -f "$CORE" -f "$STACK/docker-compose.neo4j.yml" exec -T neo4j cypher-shell -u neo4j -p '' "RETURN 1 as ok" || true

echo "done."
