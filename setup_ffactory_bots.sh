#!/usr/bin/env bash
set -euo pipefail

# ===== إعدادات ثابتة (حسب ما قدمت) =====
ROOT="/opt/ffactory"
ENVF="$ROOT/stack/.env"
PROJECT="ffactory"
BOT_ADMIN_TOKEN="7979966842:AAEAJVTu-yO0L3Xwi1hFilAp7ahQRmaWt6Q"
BOT_NEXTWIN_TOKEN="8228013890:AAG10vBmgDlncVYA_quQUJBYb1OAVet1jZE"
TZONE="Asia/Kuwait"
# ======================================

log(){ echo "[$(date +'%F %T')] $*"; }
exists(){ command -v "$1" >/dev/null 2>&1; }

need_root(){ [ "$(id -u)" -eq 0 ] || { echo "run as root"; exit 1; }; }
need_root

# 0) تبعيات خفيفة دون مساس بالبيانات
if ! exists curl || ! exists jq; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y curl jq
fi
if ! exists docker; then
  echo "Docker غير مثبت. شغل bootstrap الأساسي أولاً."
  exit 1
fi

# 1) شجرة المشروع
mkdir -p "$ROOT/apps/bot-admin" "$ROOT/apps/bot-nextwin" "$ROOT/stack"
[ -f "$ENVF" ] || {
  cat > "$ENVF" <<ENV
TZ=${TZONE}
PGUSER=warehouse
PGPASSWORD=ChangeMe_Strong_1
PGDB=analytics
PGPORT=5432

MINIO_USER=minioadmin
MINIO_PASS=changeME_long
MINIO_S3=9000
MINIO_CON=9001

API_PORT=8080
METABASE_PORT=3000

BOT_ADMIN_TOKEN=
BOT_ADMIN_CHAT_ID=
BOT_NEXTWIN_TOKEN=
BOT_NEXTWIN_CHAT_ID=

# للتقارير اليومية عبر نفس بوت الأدمن إن رغبت
TELEGRAM_BOT_TOKEN=
TELEGRAM_CHAT_ID=
ENV
}

# 2) ضبط التوكنات في .env دون مساس بباقي القيم
set_kv(){
  local k="$1" v="$2"
  grep -q "^${k}=" "$ENVF" && sed -i "s|^${k}=.*|${k}=${v}|" "$ENVF" || echo "${k}=${v}" >> "$ENVF"
}
set_kv BOT_ADMIN_TOKEN "$BOT_ADMIN_TOKEN"
set_kv BOT_NEXTWIN_TOKEN "$BOT_NEXTWIN_TOKEN"
# اجعل تدقيق النظام يستخدم نفس بوت الأدمن افتراضياً
set_kv TELEGRAM_BOT_TOKEN "$BOT_ADMIN_TOKEN"

# 3) ملفات bot-admin
cat > "$ROOT/apps/bot-admin/Dockerfile" <<'DOCKER'
FROM python:3.11-slim
RUN pip install --no-cache-dir python-telegram-bot==20.6 psycopg2-binary==2.9.9
ENV PYTHONUNBUFFERED=1 TZ=${TZ:-Asia/Kuwait}
WORKDIR /app
COPY bot.py /app/bot.py
CMD ["python","-u","/app/bot.py"]
DOCKER

cat > "$ROOT/apps/bot-admin/bot.py" <<'PY'
import os, psycopg2, psycopg2.extras
from datetime import datetime
from telegram import Update
from telegram.ext import Application, CommandHandler, ContextTypes

TOKEN=os.getenv("BOT_ADMIN_TOKEN","")
CHAT =os.getenv("BOT_ADMIN_CHAT_ID","")
PGHOST=os.getenv("PGHOST","db"); PGPORT=int(os.getenv("PGPORT","5432"))
PGUSER=os.getenv("PGUSER","warehouse"); PGPASS=os.getenv("PGPASSWORD","")
PGDB  =os.getenv("PGDB","analytics")

def db_exec(sql):
    try:
        with psycopg2.connect(host=PGHOST, port=PGPORT, user=PGUSER, password=PGPASS, dbname=PGDB) as con:
            with con.cursor(cursor_factory=psycopg2.extras.DictCursor) as cur:
                cur.execute(sql); return cur.fetchall()
    except Exception as e:
        return [["err", str(e)]]

async def start_cmd(u:Update, c:ContextTypes.DEFAULT_TYPE):
    if CHAT and str(u.effective_chat.id) != CHAT: return
    await u.message.reply_text("bot-admin جاهز.")

async def status_cmd(u:Update, c:ContextTypes.DEFAULT_TYPE):
    if CHAT and str(u.effective_chat.id) != CHAT: return
    now = datetime.utcnow().strftime("%F %T UTC")
    ok = db_exec("select 1")
    await u.message.reply_text(f"✅ {now} | DB={'ok' if ok and str(ok[0][0])=='1' else 'down'}")

def main():
    if not TOKEN: raise SystemExit("BOT_ADMIN_TOKEN missing")
    app = Application.builder().token(TOKEN).build()
    app.add_handler(CommandHandler("start", start_cmd))
    app.add_handler(CommandHandler("status", status_cmd))
    app.run_polling(drop_pending_updates=True)

if __name__ == "__main__": main()
PY

# 4) ملفات bot-nextwin
cat > "$ROOT/apps/bot-nextwin/Dockerfile" <<'DOCKER'
FROM python:3.11-slim
RUN pip install --no-cache-dir python-telegram-bot==20.6 psycopg2-binary==2.9.9
ENV PYTHONUNBUFFERED=1 TZ=${TZ:-Asia/Kuwait}
WORKDIR /app
COPY bot.py /app/bot.py
CMD ["python","-u","/app/bot.py"]
DOCKER

cat > "$ROOT/apps/bot-nextwin/bot.py" <<'PY'
import os, psycopg2, psycopg2.extras
from datetime import datetime
from telegram import Update
from telegram.ext import Application, CommandHandler, ContextTypes

TOKEN=os.getenv("BOT_NEXTWIN_TOKEN","")
CHAT =os.getenv("BOT_NEXTWIN_CHAT_ID","")

PGHOST=os.getenv("PGHOST","db"); PGPORT=int(os.getenv("PGPORT","5432"))
PGUSER=os.getenv("PGUSER","warehouse"); PGPASS=os.getenv("PGPASSWORD","")
PGDB  =os.getenv("PGDB","analytics")

def db_ok():
    try:
        with psycopg2.connect(host=PGHOST, port=PGPORT, user=PGUSER, password=PGPASS, dbname=PGDB) as con:
            with con.cursor(cursor_factory=psycopg2.extras.DictCursor) as cur:
                cur.execute("select 1"); return True
    except Exception:
        return False

async def start_cmd(u:Update, c:ContextTypes.DEFAULT_TYPE):
    if CHAT and str(u.effective_chat.id) != CHAT: return
    await u.message.reply_text("Nextwin جاهز.")

async def status_cmd(u:Update, c:ContextTypes.DEFAULT_TYPE):
    if CHAT and str(u.effective_chat.id) != CHAT: return
    now = datetime.utcnow().strftime("%F %T UTC")
    await u.message.reply_text(f"✅ {now} | DB={'ok' if db_ok() else 'down'}")

def main():
    if not TOKEN: raise SystemExit("BOT_NEXTWIN_TOKEN missing")
    app = Application.builder().token(TOKEN).build()
    app.add_handler(CommandHandler("start", start_cmd))
    app.add_handler(CommandHandler("status", status_cmd))
    app.run_polling(drop_pending_updates=True)

if __name__ == "__main__": main()
PY

# 5) ملف compose خاص بالبوتات فقط (لا يلمس ملفاتك الأخرى)
BOTSC="$ROOT/stack/docker-compose.bots.yml"
cat > "$BOTSC" <<'YML'
services:
  bot-admin:
    build: ../apps/bot-admin
    env_file: ../stack/.env
    depends_on: [ ]
  bot-nextwin:
    build: ../apps/bot-nextwin
    env_file: ../stack/.env
    depends_on: [ ]
YML

# 6) بناء وتشغيل
log "بناء وتشغيل bot-admin و bot-nextwin"
( cd "$ROOT/stack"; docker compose -p "$PROJECT" --env-file ./.env -f docker-compose.bots.yml up -d --build )

# 7) تعليمات للمستخدم لإرسال /start ثم محاولة جلب Chat ID تلقائياً
echo
echo "افتح تيليجرام الآن:"
echo "- ارسل /start إلى @Myservtiydatatesr_bot"
echo "- ارسل /start إلى @Smartnext_bot"
echo

fetch_chat_id(){
  local token="$1"
  local cid=""
  for _ in $(seq 1 10); do
    sleep 3
    cid="$(curl -s "https://api.telegram.org/bot${token}/getUpdates" | jq -r '.result[-1].message.chat.id // empty')"
    [ -n "$cid" ] && { echo "$cid"; return 0; }
  done
  echo ""
}

log "محاولة قراءة Chat ID للبوتين"
A_CID="$(fetch_chat_id "$BOT_ADMIN_TOKEN")"
N_CID="$(fetch_chat_id "$BOT_NEXTWIN_TOKEN")"

[ -n "$A_CID" ] && { set_kv BOT_ADMIN_CHAT_ID "$A_CID"; set_kv TELEGRAM_CHAT_ID "$A_CID"; }
[ -n "$N_CID" ] && { set_kv BOT_NEXTWIN_CHAT_ID "$N_CID"; }

echo
echo "نتيجة Chat ID:"
echo "BOT_ADMIN_CHAT_ID=${A_CID:-غير متاح}"
echo "BOT_NEXTWIN_CHAT_ID=${N_CID:-غير متاح}"
echo

# 8) إعادة تشغيل البوتات إذا تم ضبط Chat ID
if [ -n "${A_CID:-}" ] || [ -n "${N_CID:-}" ]; then
  ( cd "$ROOT/stack"; docker compose -p "$PROJECT" --env-file ./.env -f docker-compose.bots.yml restart )
fi

log "تم. الملف .env مُحدّث، والبوتات شغّالة. استخدم /status من تيليجرام للتحقق."
