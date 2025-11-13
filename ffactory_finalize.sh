#!/usr/bin/env bash
set -Eeuo pipefail

STACK=/opt/ffactory/stack
APPS=$STACK/docker-compose.apps.yml
CORE=$STACK/docker-compose.core.yml
AI=$STACK/docker-compose.ai.yml
ENVF=$STACK/.env
PROJECT=ffactory

req(){ command -v "$1" >/dev/null || { apt-get update -y && apt-get install -y "$1"; }; }
req jq; req curl; req awk; req sed

# 0) حماية: وجود الملفات
[ -f "$CORE" ] || { echo "[FAIL] missing $CORE"; exit 1; }
[ -f "$APPS" ] || { echo "[FAIL] missing $APPS"; exit 1; }

# 1) تنظيف اتصالات Postgres داخل الشبكة: db:5432
# حالات بلا backslash:
sed -i -E 's#postgres://\$\{PGUSER\}:\$\{PGPASSWORD\}@postgres:\$\{PGPORT\}/\$\{PGDB\}#postgres://\${PGUSER}:\${PGPASSWORD}@db:5432/\${PGDB}#g' "$APPS" || true
sed -i -E 's#@postgres:\$\{PGPORT\}/#@db:5432/#g' "$APPS" || true
# حالات بها backslash في compose:
sed -i -E 's#postgres://\\\$\{PGUSER\}:\\\$\{PGPASSWORD\}@postgres:\\\$\{PGPORT\}/\\\$\{PGDB\}#postgres://\${PGUSER}:\${PGPASSWORD}@db:5432/\${PGDB}#g' "$APPS" || true
sed -i -E 's#@postgres:\\\$\{PGPORT\}/#@db:5432/#g' "$APPS" || true

# 2) depends_on: postgres -> db (نقطية ومصفوفة)
sed -i -E 's#^- *postgres#- db#g' "$APPS" || true
sed -i -E 's#(depends_on:\s*\[[^]]*)postgres([^]]*\])#\1db\2#g' "$APPS" || true

# 3) تصحيح مسارات build إلى ../apps/
sed -i 's#build: ./apps/#build: ../apps/#g' "$APPS" || true

# 4) إضافة منافذ Neo4j إن لم تكن موجودة
if grep -q 'container_name: .*neo4j' "$APPS"; then
  if ! awk '/container_name: .*neo4j/{f=1} f&&/ports:/{p=1} END{exit p?0:1}' "$APPS"; then
    awk '
    /container_name: .*neo4j/ {print; neo=1; next}
    neo && /restart:/ {print; print "    ports:\n      - \"127.0.0.1:7474:7474\"\n      - \"127.0.0.1:7687:7687\""; neo=0; next}
    {print}' "$APPS" > "$APPS.tmp" && mv "$APPS.tmp" "$APPS"
  fi
fi

# 5) AI compose: ربط محلي وتصحيح المسارات والاتصالات الداخلية
if [ -f "$AI" ]; then
  # منافذ Ollama على 127.0.0.1 فقط
  sed -i -E 's#- *"11434:11434"#- "127.0.0.1:11434:11434"#' "$AI" || true
  # مسار الموديلات
  sed -i 's#\./ai-models:/models:ro#../ai-models:/models:ro#' "$AI" || true
  # PG داخل الشبكة
  sed -i -E 's#@postgres:\$\{PGPORT\}/#@db:5432/#g' "$AI" || true
  sed -i -E 's#@postgres:\\\$\{PGPORT\}/#@db:5432/#g' "$AI" || true
  # اسم الخدمة db في depends_on
  sed -i -E 's#- *postgres#- db#g' "$AI" || true
fi

# 6) language-processor: احترام OLLAMA_URL إن لم يكن
LP=/opt/ffactory/apps/language-processor/main.py
if [ -f "$LP" ]; then
python3 - "$LP" <<'PY' || true
import io,sys,re
p=sys.argv[1]
s=open(p,'r',encoding='utf-8',errors='ignore').read()
if 'OLLAMA_URL' not in s:
    # حاول استبدال قيمة افتراضية http://ollama:11434 إلى os.getenv
    s=re.sub(r'("?)http://ollama:11434("?)', r'os.getenv("OLLAMA_URL","http://ollama:11434")', s, count=1)
    if 'os.getenv' in s and 'import os' not in s:
        s='import os\n'+s
    open(p,'w',encoding='utf-8').write(s)
PY
fi

# 7) تشغيل مُرتّب ضمن نفس المشروع/الشبكة
cd "$STACK"
docker compose -p "$PROJECT" -f "$CORE" up -d
if [ -f "$AI" ]; then
  docker compose -p "$PROJECT" -f "$CORE" -f "$AI" --profile ai up -d --build
fi
docker compose -p "$PROJECT" -f "$APPS" up -d --build

# 8) فحص سريع
echo "== check =="
docker compose -p "$PROJECT" -f "$CORE" ps || true
[ -f "$AI" ] && docker compose -p "$PROJECT" -f "$AI" ps || true
docker compose -p "$PROJECT" -f "$APPS" ps || true

# 9) صحّة أساسية
PGPORT=$(grep -E '^PGPORT=' "$ENVF" | cut -d= -f2 || echo 5433)
PGUSER=$(grep -E '^PGUSER=' "$ENVF" | cut -d= -f2 || echo forensic_user)
PGDB=$(grep -E '^PGDB=' "$ENVF" | cut -d= -f2 || echo forensic_db)
PGPASSWORD=$(grep -E '^PGPASSWORD=' "$ENVF" | cut -d= -f2 || echo password)

if command -v psql >/dev/null; then
  PGPASSWORD="$PGPASSWORD" psql "host=127.0.0.1 port=$PGPORT user=$PGUSER dbname=$PGDB" -Atqc "select 1" \
    && echo "[OK] postgres ext-port $PGPORT" || echo "[FAIL] postgres ext-port $PGPORT"
fi

curl -sf http://127.0.0.1:3000 >/dev/null && echo "[OK] metabase" || echo "[WARN] metabase"
if ss -ltn | grep -q ':11434'; then
  curl -sf http://127.0.0.1:11434/api/tags >/dev/null && echo "[OK] ollama" || echo "[WARN] ollama api"
fi

echo "done."
