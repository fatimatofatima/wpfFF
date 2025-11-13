#!/usr/bin/env bash
set -Eeuo pipefail

# ===== إعدادات عامة =====
PROJECT=${PROJECT:-ffactory}
STACK=/opt/ffactory/stack
ENVF=$STACK/.env
TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# تحميل .env لو موجود
if [ -f "$ENVF" ]; then set -a; . "$ENVF"; set +a; fi
: "${PGPORT:=5433}" ; : "${PGUSER:=forensic_user}" ; : "${PGDB:=forensic_db}"

# متطلبات أساسية
command -v docker >/dev/null || { echo "✗ Docker غير مثبت/غير متاح"; exit 2; }
command -v curl >/dev/null || { echo "✗ curl غير مثبت/غير متاح"; exit 2; }

line(){ printf '%s\n' "-----------------------------------------------------------------"; }
title(){ printf '\n[%s] %s\n' "$TS" "$1"; line; }

# طباعة نتيجة فحص بشكل موحد
ok(){   printf '✓ %s\n' "$1"; }
warn(){ printf '⚠ %s\n' "$1"; }
fail(){ printf '✗ %s\n' "$1"; }

# ===== تجميع بيانات الحاويات =====
get_containers(){
  docker ps -a --filter "label=com.docker.compose.project=${PROJECT}" -q
}

get_field(){
  docker inspect -f "$2" "$1" 2>/dev/null || true
}

# ===== فحص نقاط النهاية/الخدمات =====
test_url(){
  local name="$1" url="$2" expect="$3" timeout="${4:-5}"
  if out=$(curl -fsS --max-time "$timeout" "$url" 2>&1); then
    if [ -n "$expect" ] && ! printf '%s' "$out" | grep -qi -- "$expect"; then
      fail "$name: استجاب لكن المحتوى غير متوقع"
      printf '   ↪ URL: %s\n   ↪ Snippet: %s\n' "$url" "$(printf '%s' "$out" | head -c 160 | tr '\n' ' ')"
      return 1
    fi
    ok "$name: reachable"
    return 0
  else
    fail "$name: لا يستجيب"
    printf '   ↪ URL: %s\n' "$url"
    return 1
  fi
}

test_pg(){
  # نحاول من داخل الحاوية لو pg_isready مش متاح على المضيف
  local cid
  cid=$(docker ps --filter "label=com.docker.compose.project=${PROJECT}" --format '{{.Names}}' | grep -m1 -E '^ffactory-db-1$|db(_\d+)?$' || true)
  if [ -n "$cid" ] && docker exec "$cid" sh -c "command -v pg_isready" >/dev/null 2>&1; then
    if docker exec "$cid" pg_isready -U "$PGUSER" -d "$PGDB" -h localhost >/dev/null 2>&1; then
      ok "PostgreSQL: pg_isready OK (من داخل الحاوية)"
      return 0
    fi
  fi
  # فحص منفذ المضيف
  if timeout 2 bash -c ":</dev/tcp/127.0.0.1/${PGPORT}" 2>/dev/null; then
    ok "PostgreSQL: المنفذ 127.0.0.1:${PGPORT} مفتوح"
    return 0
  else
    fail "PostgreSQL: المنفذ 127.0.0.1:${PGPORT} مغلق"
    return 1
  fi
}

test_redis(){
  local cid
  cid=$(docker ps --filter "label=com.docker.compose.project=${PROJECT}" --format '{{.Names}}' | grep -m1 -E '^ffactory-redis-1$|redis(_\d+)?$' || true)
  if [ -n "$cid" ]; then
    if docker exec "$cid" sh -lc 'redis-cli ping | grep -q PONG' >/dev/null 2>&1; then
      ok "Redis: PING=PONG"
      return 0
    fi
  fi
  fail "Redis: غير متاح"
  return 1
}

# ===== A) حالة الحاويات =====
title "حالة الحاويات (المشروع: ${PROJECT})"
cids=$(get_containers)
if [ -z "$cids" ]; then
  fail "لا توجد حاويات تابعة للمشروع ${PROJECT}"
else
  printf "%-32s %-12s %-10s %-8s\n" "Container" "State" "Health" "Restarts"
  line
  err_cont=0; unhealthy=0; restarting=0
  while read -r id; do
    [ -z "$id" ] && continue
    name=$(get_field "$id" '{{.Name}}' | sed 's#^/##')
    state=$(get_field "$id" '{{.State.Status}}')
    health=$(get_field "$id" '{{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}')
    restarts=$(get_field "$id" '{{.RestartCount}}')
    printf "%-32s %-12s %-10s %-8s\n" "$name" "$state" "$health" "$restarts"
    # تصنيف المشاكل
    case "$state" in
      running) : ;;
      *) err_cont=$((err_cont+1));;
    esac
    [ "$health" = "unhealthy" ] && unhealthy=$((unhealthy+1))
    [ "$state" = "restarting" ] && restarting=$((restarting+1))
  done <<< "$cids"
  line
  [ "$err_cont" -gt 0 ] && fail "حاويات غير Running: $err_cont" || ok "كل الحاويات Running"
  [ "$unhealthy" -gt 0 ] && fail "حاويات حالتها Unhealthy: $unhealthy" || ok "لا توجد حاويات Unhealthy"
  [ "$restarting" -gt 0 ] && fail "حاويات في حلقة Restart: $restarting" || ok "لا توجد حاويات تعيد التشغيل"
fi

# ===== B) نقاط النهاية الحرجة =====
title "فحوصات نقاط النهاية"
bad_endpoints=0
test_pg || bad_endpoints=$((bad_endpoints+1))
test_redis || bad_endpoints=$((bad_endpoints+1))
curl -fsS -o /dev/null --max-time 5 http://127.0.0.1:9000/minio/health/ready && ok "MinIO /ready: HTTP 200" || { fail "MinIO /ready: لا يستجيب"; bad_endpoints=$((bad_endpoints+1)); } || bad_endpoints=$((bad_endpoints+1))
test_url "Neo4j HTTP"              "http://127.0.0.1:7474" ""                 || bad_endpoints=$((bad_endpoints+1))
test_url "Metabase"                "http://127.0.0.1:3000" ""                  || bad_endpoints=$((bad_endpoints+1))
test_url "Ollama /api/tags"        "http://127.0.0.1:11434/api/tags" ""        || bad_endpoints=$((bad_endpoints+1))

if [ "$bad_endpoints" -gt 0 ]; then
  fail "نقاط نهاية غير متاحة: $bad_endpoints"
else
  ok "كل نقاط النهاية الأساسية متاحة"
fi

# ===== C) تحذيرات الموارد (اختياري) =====
title "تحذيرات الموارد (لقطة سريعة)"
if docker stats --no-stream >/dev/null 2>&1; then
  over_cpu=0; over_mem=0
  docker stats --no-stream --format '{{.Name}}|{{.CPUPerc}}|{{.MemPerc}}|{{.MemUsage}}' \
  | while IFS='|' read -r nm cpu mem memu; do
      cpu_n=$(printf '%s' "$cpu" | tr -d '%')
      mem_n=$(printf '%s' "$mem" | tr -d '%')
      if [ "$(printf '%.0f' "${cpu_n:-0}")" -gt 80 ]; then
        warn "CPU عالٍ: $nm => $cpu"
        over_cpu=$((over_cpu+1))
      fi
      if [ "$(printf '%.0f' "${mem_n:-0}")" -gt 80 ]; then
        warn "RAM عالية: $nm => $mem ( $memu )"
        over_mem=$((over_mem+1))
      fi
    done
else
  warn "docker stats غير متاح؛ تخطّي فحص الموارد"
fi

# ===== D) أخطاء السجلات (آخر 300 سطر) =====
title "أخطاء من السجلات (آخر 300 سطر / لكل حاوية)"
log_err_total=0
err_re='error|fail|failed|exception|traceback|fatal|panic|refused|unhealthy|oom|no such file|address already in use|permission denied'
for n in $(docker ps -a --filter "label=com.docker.compose.project=${PROJECT}" --format '{{.Names}}'); do
  matches=$(docker logs --tail=300 "$n" 2>&1 | grep -iE "$err_re" || true)
  if [ -n "$matches" ]; then
    fail "Logs: $n"
    printf '%s\n' "$matches" | sed -e 's/^/   /' | head -n 20
    [ "$(printf '%s' "$matches" | wc -l)" -gt 20 ] && echo "   … (مقتطع)"
    log_err_total=$((log_err_total+1))
  else
    ok "Logs: $n — لا أخطاء ظاهرة"
  fi
done

# ===== E) ملخص نهائي =====
title "الملخص"
problems=0
[ "${err_cont:-0}"    -gt 0 ] && problems=$((problems+err_cont))
[ "${unhealthy:-0}"   -gt 0 ] && problems=$((problems+unhealthy))
[ "${restarting:-0}"  -gt 0 ] && problems=$((problems+restarting))
[ "${bad_endpoints:-0}" -gt 0 ] && problems=$((problems+bad_endpoints))
[ "${log_err_total:-0}" -gt 0 ] && problems=$((problems+log_err_total))

if [ "$problems" -gt 0 ]; then
  fail "عدد بنود المشاكل: $problems"
  exit 1
else
  ok "لا توجد أخطاء حالية مُكتشفة."
  exit 0
fi
