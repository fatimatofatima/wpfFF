#!/usr/bin/env bash
set -euo pipefail

# ===== إعدادات عامة (عدّل إن شئت) =====
ROOT="/opt/ffactory"          # مجلد منفصل للمشروع
PROJECT="ffactory"            # اسم مشروع docker-compose
TZONE="Asia/Kuwait"
# لن نغيّر إعدادات SSH أو UFW أو نوقف خدمات قائمة.
# =======================================

log(){ echo "[$(date +'%F %T')] $*"; }
exists(){ command -v "$1" >/dev/null 2>&1; }
port_free(){ ss -ltn '( sport = :'$1' )' | tail -n +2 | wc -l | grep -q '^0$'; }
pick_port(){ for p in "$@"; do port_free "$p" && { echo "$p"; return; }; done; echo "$1"; }

# منافذ آمنة تلقائيًا
PGPORT=$(pick_port 5432 5433 5442)
REDISPORT=$(pick_port 6379 6380 6390)
MINIO_S3=$(pick_port 9000 9002 9010)
MINIO_CON=$(pick_port 9001 9003 9011)
METABASE_PORT=$(pick_port 3000 3001 3010)
API_PORT=$(pick_port 8080 8081 8090)

init_dirs(){
  mkdir -p "$ROOT"/{stack,apps,data,policy,scripts,audit,reports,backup}
  chown -R root:root "$ROOT"
}

install_base(){
  log "حزم أساسية دون ترقية شاملة"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y ca-certificates curl gnupg unzip zip jq sqlite3 \
                     fail2ban unattended-upgrades postgresql-client
  timedatectl set-timezone "$TZONE" || true
  systemctl enable --now unattended-upgrades || true
  systemctl enable --now fail2ban || true
}

install_docker(){
  if ! exists docker; then
    log "تثبيت Docker + Compose"
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    . /etc/os-release
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -y
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi
}

write_env(){
  local envf="$ROOT/stack/.env"
  if [ -f "$envf" ]; then log ".env موجود، لن أعدّل"; return; fi
  log "إنشاء .env أولي غير حسّاس"
  cat > "$envf" <<ENV
# ==== بيئة ffactory (يمكنك التعديل لاحقًا) ====
TZ=${TZONE}
PGUSER=warehouse
PGPASSWORD=ChangeMe_Strong_1
PGDB=analytics
PGPORT=${PGPORT}

# MinIO (افتراضي؛ غيّرها لاحقًا)
MINIO_USER=minioadmin
MINIO_PASS=changeME_long
MINIO_S3=${MINIO_S3}
MINIO_CON=${MINIO_CON}

# خدمات تطبيقية
API_PORT=${API_PORT}
METABASE_PORT=${METABASE_PORT}

# مفاتيح البوتات لاحقًا
BOT_ADMIN_TOKEN=
BOT_ADMIN_CHAT_ID=
# إرسال تقرير التدقيق إلى تيليجرام (اختياري)
TELEGRAM_BOT_TOKEN=
TELEGRAM_CHAT_ID=
ENV
}

write_core_compose(){
  local f="$ROOT/stack/docker-compose.core.yml"
  log "كتابة stack/core (لن يغيّر خدماتك)"
  cat > "$f" <<'YML'
services:
  db:
    image: postgres:16
    restart: unless-stopped
    environment:
      POSTGRES_USER: ${PGUSER}
      POSTGRES_PASSWORD: ${PGPASSWORD}
      POSTGRES_DB: ${PGDB}
      TZ: ${TZ}
    volumes: [ "db_data:/var/lib/postgresql/data" ]
    ports: [ "127.0.0.1:${PGPORT}:5432" ]

  redis:
    image: redis:7-alpine
    restart: unless-stopped
    ports: [ "127.0.0.1:${REDISPORT:-6379}:6379" ]

  minio:
    image: minio/minio:latest
    restart: unless-stopped
    command: server /data --console-address ":${MINIO_CON}"
    environment:
      MINIO_ROOT_USER: ${MINIO_USER}
      MINIO_ROOT_PASSWORD: ${MINIO_PASS}
    volumes: [ "minio_data:/data" ]
    ports:
      - "127.0.0.1:${MINIO_S3}:9000"
      - "127.0.0.1:${MINIO_CON}:9001"

  metabase:
    image: metabase/metabase:latest
    restart: unless-stopped
    environment: { JAVA_TIMEZONE: ${TZ} }
    ports: [ "127.0.0.1:${METABASE_PORT}:3000" ]
    depends_on: [ db ]
volumes: { db_data: {}, minio_data: {} }
YML
}

write_apps_compose(){
  local f="$ROOT/stack/docker-compose.apps.yml"
  log "كتابة stack/apps (هياكل فقط؛ يمكنك البناء لاحقًا)"
  cat > "$f" <<'YML'
services:
  api:
    build: ../apps/api
    env_file: ../stack/.env
    ports: [ "127.0.0.1:${API_PORT}:8080" ]
    depends_on: [ db, minio, redis ]
  collector:
    build: ../apps/collector
    env_file: ../stack/.env
    depends_on: [ db, minio, redis ]
  triage:
    build: ../apps/triage
    env_file: ../stack/.env
    security_opt: [ "no-new-privileges:true" ]
  scanner:
    build: ../apps/scanner
    env_file: ../stack/.env
    security_opt: [ "no-new-privileges:true" ]
  parser:
    build: ../apps/parser
    env_file: ../stack/.env
  timeline:
    build: ../apps/timeline
    env_file: ../stack/.env
  etl:
    build: ../apps/etl
    env_file: ../stack/.env
  bot-admin:
    build: ../apps/bot-admin
    env_file: ../stack/.env
    depends_on: [ redis ]
YML
}

audit_script(){
  local s="$ROOT/scripts/audit.sh"
  log "إنشاء سكربت تدقيق غير مدمّر"
  cat > "$s" <<'AUD'
#!/usr/bin/env bash
set -euo pipefail
OUT="/opt/ffactory/audit/$(date +%F_%H%M%S).md"
{
echo "# Audit $(hostname) $(date +%F\ %T)"
echo "## System"; uname -a; lsb_release -a 2>/dev/null || true; echo
echo "## Uptime"; uptime; echo
echo "## Disk usage (top 15)"; du -xhd1 / | sort -h | tail -n 15; echo
echo "## Failed units"; systemctl --failed --no-pager || true; echo
echo "## Timers"; systemctl list-timers --all --no-pager | sed -n '1,40p'; echo
echo "## Open ports"; ss -ltnp; echo
echo "## Docker ps"; docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
} > "$OUT"
# إرسال اختياري إلى تيليجرام
ENVF="/opt/ffactory/stack/.env"
BOT=$(grep -E '^TELEGRAM_BOT_TOKEN=' "$ENVF" | cut -d= -f2- || true)
CHAT=$(grep -E '^TELEGRAM_CHAT_ID=' "$ENVF" | cut -d= -f2- || true)
if [ -n "${BOT:-}" ] && [ -n "${CHAT:-}" ]; then
  curl -s -X POST "https://api.telegram.org/bot${BOT}/sendDocument" \
    -F chat_id="${CHAT}" -F document=@"$OUT" \
    -F caption="Audit $(hostname)"; echo
fi
echo "$OUT"
AUD
  chmod +x "$s"

  # وحدة systemd آمنة
  cat > /etc/systemd/system/ffactory-audit.service <<'UNIT'
[Unit]
Description=ffactory daily audit
After=network-online.target docker.service
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/opt/ffactory/scripts/audit.sh
UNIT

  cat > /etc/systemd/system/ffactory-audit.timer <<'UNIT'
[Unit]
Description=run ffactory audit daily
[Timer]
OnCalendar=daily
Persistent=true
[Install]
WantedBy=timers.target
UNIT

  systemctl daemon-reload
  systemctl enable --now ffactory-audit.timer
}

deploy_core(){
  log "تشغيل طبقة core في شبكة ومجلد مستقلين"
  ( cd "$ROOT/stack"; docker compose -p "$PROJECT" --env-file ./.env -f docker-compose.core.yml pull )
  ( cd "$ROOT/stack"; docker compose -p "$PROJECT" --env-file ./.env -f docker-compose.core.yml up -d )
}

status(){
  log "حالة الخدمات (core فقط الآن)"
  ( cd "$ROOT/stack"; docker compose -p "$PROJECT" -f docker-compose.core.yml ps )
  echo "Metabase على 127.0.0.1:${METABASE_PORT} | MinIO S3 على 127.0.0.1:${MINIO_S3} (Console ${MINIO_CON}) | Postgres ${PGPORT}"
}

usage(){
  cat <<USAGE
Usage: $0 [init|core|audit|status|all]
  init   : إنشاء مجلدات وتثبيت حزم وDocker وكتابة ملفات
  core   : تشغيل طبقة core فقط (db, redis, minio, metabase)
  audit  : تثبيت خدمة تدقيق يومية
  status : عرض الحالة
  all    : init + core + audit + status
USAGE
}

CMD="${1:-all}"
case "$CMD" in
  init)   init_dirs; install_base; install_docker; write_env; write_core_compose; write_apps_compose; audit_script ;;
  core)   deploy_core ;;
  audit)  audit_script ;;
  status) status ;;
  all)    init_dirs; install_base; install_docker; write_env; write_core_compose; write_apps_compose; audit_script; deploy_core; status ;;
  *)      usage ;;
esac
