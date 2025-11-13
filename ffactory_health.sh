set -Eeo pipefail

# === ثوابت ===
PROJECT="ffactory"
ENVF="/opt/ffactory/stack/.env"
AUD="/opt/ffactory/audit"
TS=$(date -u +%Y%m%d_%H%M%S)
TXT="$AUD/health_${TS}.txt"
JSN="$AUD/health_${TS}.json"

# === تهيئة ===
mkdir -p "$AUD"
echo "=== FFactory Health Check: $TS ===" | tee "$TXT"

# === تحميل البيئة ===
if [[ -f "$ENVF" ]]; then
    set -a
    source "$ENVF" 2>/dev/null || true
    set +a
fi

PGPORT="${PGPORT:-5433}"
PGUSER="${PGUSER:-forensic_user}"
PGPASSWORD="${PGPASSWORD:-password}"
PGDB="${PGDB:-forensic_db}"
fail=0

# === 1. فحص الحاويات ===
echo "=== 1. حالة الحاويات ===" | tee -a "$TXT"
if docker ps --filter "name=${PROJECT}_" --format table >> "$TXT" 2>> "$TXT"; then
    echo "✅ فحص الحاويات نجح" | tee -a "$TXT"
else
    echo "❌ فحص الحاويات فشل" | tee -a "$TXT"
    ((fail++))
fi

# === 2. فحص الموارد ===
echo "=== 2. استخدام الموارد ===" | tee -a "$TXT"
if docker stats --no-stream --format table >> "$TXT" 2>> "$TXT"; then
    echo "✅ فحص الموارد نجح" | tee -a "$TXT"
else
    echo "❌ فحص الموارد فشل" | tee -a "$TXT"
    ((fail++))
fi

# === 3. فحص الخدمات ===
echo "=== 3. فحص الخدمات ===" | tee -a "$TXT"

# فحص PostgreSQL
if PGPASSWORD="$PGPASSWORD" psql "host=127.0.0.1 port=$PGPORT user=$PGUSER dbname=$PGDB" -c "SELECT 1;" >> "$TXT" 2>> "$TXT"; then
    echo "✅ PostgreSQL متصل" | tee -a "$TXT"
else
    echo "❌ PostgreSQL غير متصل" | tee -a "$TXT"
    ((fail++))
fi

# فحص Redis
if curl -s http://127.0.0.1:6379 >/dev/null || timeout 5 redis-cli ping >> "$TXT" 2>> "$TXT"; then
    echo "✅ Redis يعمل" | tee -a "$TXT"
else
    echo "❌ Redis لا يستجيب" | tee -a "$TXT"
    ((fail++))
fi

# === 4. فحص المساحة ===
echo "=== 4. استخدام المساحة ===" | tee -a "$TXT"
df -h /opt/ffactory >> "$TXT" 2>> "$TXT"

# === النتيجة ===
echo "=== النتيجة: $fail أخطاء ===" | tee -a "$TXT"
echo "التقرير: $TXT"
exit $fail
