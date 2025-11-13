#!/usr/bin/env bash
set -Eeuo pipefail

# مسارات
STACK=/opt/ffactory/stack
APPS=/opt/ffactory/apps
PROJECT=ffactory
CORE=$STACK/docker-compose.core.yml
APPS_COMPOSE=$STACK/docker-compose.apps.yml
ENVF=$STACK/.env

mkdir -p "$STACK" "$APPS/correlation-engine"

# .env: متغيرات مطلوبة
touch "$ENVF"
grep -q '^PGUSER='      "$ENVF" || echo 'PGUSER=forensic_user'       >> "$ENVF"
grep -q '^PGPASSWORD='  "$ENVF" || echo 'PGPASSWORD=STRONG_PASS'     >> "$ENVF"
grep -q '^PGDB='        "$ENVF" || echo 'PGDB=forensic_db'           >> "$ENVF"
grep -q '^NEO4J_AUTH='  "$ENVF" || echo 'NEO4J_AUTH=none'            >> "$ENVF"

# 1) كود المحرك
cat >"$APPS/correlation-engine/engine.py" <<'PY'
import os
import json
import psycopg2
import psycopg2.extras as pgx
from neo4j import GraphDatabase
from typing import Dict, List, Any, Optional

DB_URL      = os.getenv("DB_URL", "postgresql://user:password@db:5432/db_name")
NEO4J_URI   = os.getenv("NEO4J_URI", "bolt://neo4j:7687")
NEO4J_AUTH_ENV = os.getenv("NEO4J_AUTH", "none")  # "none" أو "user:pass"

def _parse_neo4j_auth(auth_env: str) -> Optional[tuple]:
    auth_env = (auth_env or "").strip()
    if not auth_env or auth_env.lower() == "none":
        return None
    if ":" in auth_env:
        user, pwd = auth_env.split(":", 1)
        return (user, pwd)
    user = os.getenv("NEO4J_USER")
    pwd  = os.getenv("NEO4J_PASSWORD")
    return (user, pwd) if user and pwd else None

class CorrelationEngine:
    def __init__(self):
        self.pg_conn = psycopg2.connect(DB_URL, connect_timeout=5, application_name="correlation_engine")
        auth = _parse_neo4j_auth(NEO4J_AUTH_ENV)
        self.neo4j_driver = GraphDatabase.driver(NEO4J_URI) if auth is None \
                            else GraphDatabase.driver(NEO4J_URI, auth=auth)

    def close(self):
        try:
            if self.pg_conn: self.pg_conn.close()
        finally:
            if self.neo4j_driver: self.neo4j_driver.close()

    def run_correlation(self, case_id: str) -> Dict[str, Any]:
        entities = self._extract_entities_from_postgres(case_id)
        self._build_initial_graph(entities)
        suspicious_paths = self._find_suspicious_paths()
        intent_summary = self._analyze_intent_and_failures(case_id)
        return {
            "graph_nodes": (
                len(entities.get("timeline", [])) +
                len(entities.get("risk", [])) +
                len(entities.get("failures", []))
            ),
            "suspicious_paths_found": len(suspicious_paths),
            "suspicious_paths": suspicious_paths,
            "intent_summary": intent_summary
        }

    def _extract_entities_from_postgres(self, case_id: str) -> Dict[str, list]:
        with self.pg_conn.cursor(cursor_factory=pgx.DictCursor) as cur:
            cur.execute(
                "SELECT timestamp, description FROM timeline_events "
                "WHERE case_id = %s ORDER BY timestamp ASC LIMIT 100",
                (case_id,)
            )
            timeline_events = cur.fetchall()
            cur.execute(
                "SELECT sha256, score FROM scan_results "
                "WHERE case_id = %s AND score > 50",
                (case_id,)
            )
            high_risk_scans = cur.fetchall()
            cur.execute(
                "SELECT failure_type, failure_timestamp FROM decryption_failures "
                "WHERE case_id = %s",
                (case_id,)
            )
            failures = cur.fetchall()
        return {"timeline": timeline_events, "risk": high_risk_scans, "failures": failures}

    def _build_initial_graph(self, entities: Dict[str, list]) -> None:
        with self.neo4j_driver.session() as session:
            for f in entities.get("failures", []):
                ts = f["failure_timestamp"].isoformat() if f["failure_timestamp"] else None
                session.run(
                    """
                    MERGE (fail:Failure {type: $type, timestamp: $ts})
                    MERGE (act:Activity {description: 'Attempted Decryption'})
                    MERGE (act)-[:CAUSED]->(fail)
                    """,
                    type=f["failure_type"], ts=ts
                )
            for r in entities.get("risk", []):
                session.run(
                    """
                    MERGE (file:File {hash: $hash})
                    SET file.risk_score = $score, file.last_seen = timestamp()
                    """,
                    hash=r["sha256"], score=int(r["score"])
                )
            for t in entities.get("timeline", []):
                session.run(
                    """
                    MERGE (evt:Event {ts: $ts})
                    SET evt.description = $desc
                    """,
                    ts=t["timestamp"].isoformat() if t["timestamp"] else None,
                    desc=t["description"]
                )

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
            cur.execute(
                """
                SELECT COUNT(*) AS c FROM decryption_failures
                WHERE case_id = %s AND failure_type = 'CUSTOM_PROTECTION'
                """,
                (case_id,)
            )
            row = cur.fetchone()
            custom_fail_count = int(row["c"]) if row else 0
        if custom_fail_count > 3:
            return f"High likelihood of intentional concealment: {custom_fail_count} CUSTOM_PROTECTION failures."
        return "Intentional concealment likelihood is moderate based on failures."

if __name__ == "__main__":
    try:
        eng = CorrelationEngine()
        print("[OK] connections ready:", {"DB_URL": DB_URL, "NEO4J_URI": NEO4J_URI, "NEO4J_AUTH": NEO4J_AUTH_ENV})
    finally:
        try: eng.close()
        except Exception: pass
PY

# 2) المتطلبات و Dockerfile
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

# 3) ملف Compose لخدمة المحرك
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
      db:
        condition: service_started
      neo4j:
        condition: service_started
YML

# 4) تأمين Neo4j إذا لم يكن معرفًا في core
NEOFILE=$STACK/docker-compose.neo4j.yml
NEO_NEEDED=1
if [ -f "$CORE" ] && grep -Eq '^[[:space:]]*neo4j:' "$CORE"; then
  NEO_NEEDED=0
fi
if [ -f "$APPS_COMPOSE" ] && grep -Eq '^[[:space:]]*neo4j:' "$APPS_COMPOSE"; then
  NEO_NEEDED=0
fi
if [ "$NEO_NEEDED" -eq 1 ]; then
  cat >"$NEOFILE" <<'YML'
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
else
  : > "$NEOFILE"  # ملف فارغ لا يؤثر
fi

# 5) تشغيل
cd "$STACK"
FILES=(-f docker-compose.core.yml -f docker-compose.correlation.yml)
[ -s "$NEOFILE" ] && FILES+=(-f docker-compose.neo4j.yml)

docker compose -p "$PROJECT" "${FILES[@]}" up -d --build

# 6) طباعة تحقق سريع
echo "== check =="
docker compose -p "$PROJECT" "${FILES[@]}" ps
echo "tip: شغّل الارتباط لقضية:"
echo "docker compose -p $PROJECT ${FILES[*]} exec -T correlation-engine python - <<'PY'"
echo "from engine import CorrelationEngine; import json; eng=CorrelationEngine();"
echo "print(json.dumps(eng.run_correlation('CASE_ID_EXAMPLE'),ensure_ascii=False,indent=2)); eng.close()"
echo "PY"
