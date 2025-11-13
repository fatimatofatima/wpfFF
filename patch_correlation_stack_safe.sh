#!/usr/bin/env bash
# سكربت آمن: لا يخرج من الشِل عند الخطأ
set -u

PROJECT=ffactory
BASE=/opt/ffactory
STACK=$BASE/stack
APPS=$BASE/apps
ENVF=$STACK/.env
CORE=$STACK/docker-compose.core.yml
OVER=$STACK/docker-compose.correlation.yml
DF=$APPS/correlation-engine/Dockerfile
APPDIR=$APPS/correlation-engine

ts(){ date -u +%Y%m%d_%H%M%S; }
log(){ printf '\n[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
ok(){  printf '✓ %s\n' "$*"; }
warn(){ printf '⚠ %s\n' "$*" >&2; }
fail(){ printf '✗ %s\n' "$*" >&2; }

mkdir -p "$STACK" "$APPDIR"

log "فحص وجود الملفات الأساسية"
[ -f "$CORE" ] || warn "ملف $CORE غير موجود (بس هنكمل على أي حال)"
[ -f "$ENVF" ] || warn "ملف $ENVF غير موجود، هنستخدم قيم افتراضية"

# تحميل متغيرات .env إن وُجد
if [ -f "$ENVF" ]; then set +u; . "$ENVF"; set -u; fi
PGUSER="${PGUSER:-forensic_user}"
PGPASSWORD="${PGPASSWORD:-password}"
PGDB="${PGDB:-forensic_db}"

log "ضبط Dockerfile ليشغّل FastAPI على المنفذ 8005"
if [ -f "$DF" ]; then
  cp -a "$DF" "${DF}.bak.$(ts)"
else
  warn "Dockerfile غير موجود، هننشئ واحد بسيط"
  cat >"$DF" <<'DOCKERFILE'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["uvicorn","correlation_service:app","--host","0.0.0.0","--port","8005"]
DOCKERFILE
fi

# لو الـ CMD الحالي مش uvicorn، هنضيف CMD الصحيح في آخر الملف (آخر CMD هو اللي بيشتغل)
if ! grep -q 'uvicorn.*correlation_service:app' "$DF" 2>/dev/null; then
  echo 'CMD ["uvicorn","correlation_service:app","--host","0.0.0.0","--port","8005"]' >> "$DF"
  ok "أضفنا CMD لتشغيل uvicorn"
else
  ok "CMD الصحيح موجود بالفعل"
fi

log "كتابة ملف overlay للصحة والاعتماديات"
cat >"$OVER" <<'YML'
version: "3.8"
services:
  db:
    healthcheck:
      test: ["CMD-SHELL","pg_isready -U ${PGUSER:-forensic_user} -d ${PGDB:-forensic_db} -h localhost"]
      interval: 10s
      timeout: 5s
      retries: 10

  neo4j:
    healthcheck:
      test: ["CMD","wget","-qO-","http://localhost:7474"]
      interval: 10s
      timeout: 5s
      retries: 20

  correlation-engine:
    depends_on:
      db:    {condition: service_healthy}
      neo4j: {condition: service_healthy}
    environment:
      - NEO4J_URI=bolt://neo4j:7687
      - NEO4J_AUTH=${NEO4J_AUTH:-none}
      - DB_URL=postgresql://${PGUSER:-forensic_user}:${PGPASSWORD:-password}@db:5432/${PGDB:-forensic_db}
    healthcheck:
      test: ["CMD","curl","-fsS","http://localhost:8005/health"]
      interval: 30s
      timeout: 5s
      retries: 5
    ports:
      - "127.0.0.1:8005:8005"
YML
ok "تمت كتابة $OVER"

log "تحقّق من دمج الـ compose (config)"
if docker compose -p "$PROJECT" -f "$CORE" -f "$OVER" config >/dev/null 2>&1; then
  ok "الدمج صالح"
else
  warn "التحقّق فشل، هنجرب التشغيل على أي حال (قد يكون CORE مفقود)"
fi

log "تشغيل db و neo4j أولًا (مع بناء ما يلزم)"
docker compose -p "$PROJECT" -f "$CORE" -f "$OVER" up -d --build db neo4j >/dev/null 2>&1 || warn "تشغيل db/neo4j أعاد أخطاء (قد يكونوا شغّالين بالفعل)"

log "انتظار HEALTH لقاعدة البيانات"
timeout 120 bash -c '
  while :; do
    s=$(docker inspect -f "{{.State.Health.Status}}" '"$PROJECT"'-db-1 2>/dev/null || echo "unknown")
    [ "$s" = "healthy" ] && exit 0
    sleep 3
  done
' >/dev/null 2>&1 && ok "db healthy" || warn "db لم يصل healthy ضمن المهلة"

log "انتظار HEALTH لـ Neo4j"
timeout 180 bash -c '
  while :; do
    s=$(docker inspect -f "{{.State.Health.Status}}" '"$PROJECT"'-neo4j 2>/dev/null || echo "unknown")
    [ "$s" = "healthy" ] && exit 0
    sleep 3
  done
' >/dev/null 2>&1 && ok "neo4j healthy" || warn "neo4j لم يصل healthy ضمن المهلة"

log "تشغيل وبناء correlation-engine"
docker compose -p "$PROJECT" -f "$CORE" -f "$OVER" up -d --build correlation-engine >/dev/null 2>&1 \
  && ok "correlation-engine up" || warn "تشغيل correlation-engine أعاد تحذيرات"

log "تحقّق من /health على المنفذ 8005 (من المضيف)"
if curl -fsS -m 5 http://127.0.0.1:8005/health >/dev/null 2>&1; then
  ok "health OK على 8005"
else
  fail "health فشل — هنعرض آخر 120 سطر لوج"
  docker logs --tail=120 "${PROJECT}-correlation-engine" 2>&1 | sed 's/^/   /'
fi

log "ملخص الحالة للحاويات التابعة للمشروع"
docker ps --filter "label=com.docker.compose.project=$PROJECT" \
  --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"

log "تم — لو في مشكلة لسه، ابعت آخر اللوجات أعلاه."
