#!/usr/bin/env bash
set -Eeuo pipefail

# ====== إعدادات ======
SRC_ROOT="/opt/ffactory"
BACKUP_DIR="/opt/ffactory/backups"
STAGE_BASE="/tmp"
PROJECT="ffactory"

# يعتمد الأرشفة على zstd إن وُجد، وإلا gzip
TAR_COMP_EXT="tar.zst"
TAR_COMP_ARGS=("--zstd")
command -v zstd >/dev/null 2>&1 || { TAR_COMP_EXT="tar.zst"
command -v 

# ====== دوال مساعدة ======
ts(){ date -u +%Y%m%d_%H%M%S; }
log(){ printf '%s %s\n' "[$(date -u +%H:%M:%S)]" "$*"; }
req(){ command -v "$1" >/dev/null || { apt-get update -y >/dev/null 2>&1 && apt-get install -y --no-install-recommends "$1" >/dev/null 2>&1; }; }

mask_env(){
  # إنشاء نسخة مُقنّعة من .env
  local envf="$1" out="$2"
  awk -F= 'BEGIN{OFS="="}
    /^[[:space:]]*#/ || NF<2 {print; next}
    {k=$1; v=$0; sub(/^[^=]*=/,"",v);
     if (k ~ /(PASS|SECRET|KEY|TOKEN|PWD|ACCESS|PRIVATE)/i) v="***REDACTED***";
     print k,v
    }' "$envf" > "$out"
}

# ====== الأوامر ======
cmd_backup(){
  req jq; req tar; req sha256sum || req coreutils; req rsync

  local TS ARCHIVE STAGE
  TS=$(ts)
  mkdir -p "$BACKUP_DIR"
  STAGE="$STAGE_BASE/${PROJECT}_snapshot_${TS}"
  ARCHIVE="$BACKUP_DIR/${PROJECT}_snapshot_${TS}.${TAR_COMP_EXT}"
  mkdir -p "$STAGE/META"

  log "تحضير الملفات في مرحلة مؤقتة: $STAGE"

  # 1) نسخ كود المشروع مع استثناءات للبيانات الثقيلة
  rsync -a \
    --exclude '/data/**' \
    --exclude '/backup/**' \
    --exclude '/audit/**' \
    --exclude '__pycache__' \
    --exclude '.venv' \
    --exclude '.mypy_cache' \
    --exclude '*.pyc' \
    "$SRC_ROOT/apps" "$SRC_ROOT/stack" "$SRC_ROOT/scripts" "$SRC_ROOT/config" "$STAGE/" 2>/dev/null || true

  # 2) إضافة سكربتات الأتمتة من /root
  mkdir -p "$STAGE/root-scripts"
  find /root -maxdepth 1 -type f -name 'ffactory*.sh' -print0 2>/dev/null | xargs -0 -I{} cp -a {} "$STAGE/root-scripts/" 2>/dev/null || true

  # 3) تضمين .env الأصلي + نسخة مُقنّعة في META
  if [ -f "$SRC_ROOT/stack/.env" ]; then
    cp -a "$SRC_ROOT/stack/.env" "$STAGE/stack/.env"
    mask_env "$SRC_ROOT/stack/.env" "$STAGE/META/env.redacted"
  fi

  # 4) بصمات ملفات compose وملخص حالة الخدمات
  { cd "$SRC_ROOT/stack" && sha256sum docker-compose*.yml 2>/dev/null || true; } > "$STAGE/META/compose.sha256" || true
  ( cd "$SRC_ROOT/stack" && docker compose -p "$PROJECT" ps || true ) > "$STAGE/META/compose_ps.txt" || true

  # 5) مانيفست SHA256 لكل الملفات في اللقطة
  (
    cd "$STAGE"
    find . -type f -print0 | xargs -0 sha256sum | sed 's# \./#  #'
  ) | tee "$STAGE/META/manifest.sha256" >/dev/null

  # 6) معلومات Git إن وُجدت
  if [ -d "$SRC_ROOT/.git" ]; then
    ( cd "$SRC_ROOT" && git rev-parse HEAD 2>/dev/null || true ) > "$STAGE/META/git_head.txt" || true
    ( cd "$SRC_ROOT" && git status --porcelain 2>/dev/null || true ) > "$STAGE/META/git_status.txt" || true
  fi

  # 7) إنشاء الأرشيف
  log "إنشاء الأرشيف: $ARCHIVE"
  ( cd "$STAGE" && tar -cpf - . "${TAR_COMP_ARGS[@]}" ) > "$ARCHIVE"

  # 8) اختبار سلامة الأرشيف
  log "اختبار سلامة الأرشيف"
  if [[ "$ARCHIVE" == *.tar.gz ]]; then
    gzip -t "$ARCHIVE"
  else
    zstd -t "$ARCHIVE" >/dev/null
  fi

  # 9) تنظيف المرحلة
  rm -rf "$STAGE"
  log "تم الحفظ: $ARCHIVE"
}

cmd_list(){
  ls -1 "$BACKUP_DIR"/*snapshot_* 2>/dev/null || { echo "لا توجد لقطات"; exit 0; }
}

cmd_verify(){
  local ARCHIVE=${1:-}
  [ -f "$ARCHIVE" ] || { echo "أدخل مسار الأرشيف"; exit 1; }
  if [[ "$ARCHIVE" == *.tar.gz ]]; then
    gzip -t "$ARCHIVE" && echo "[OK] gzip integrity"
  else
    zstd -t "$ARCHIVE" >/dev/null && echo "[OK] zstd integrity"
  fi
  # استخراج manifest فقط للفحص
  local TMPD; TMPD=$(mktemp -d)
  tar -xpf "$ARCHIVE" -C "$TMPD" META/manifest.sha256 || true
  if [ -s "$TMPD/META/manifest.sha256" ]; then
    echo "[OK] manifest موجود"
  else
    echo "[WARN] لا يوجد manifest"
  fi
  rm -rf "$TMPD"
}

cmd_diff(){
  local A=${1:-} B=${2:-}
  [ -f "$A" ] && [ -f "$B" ] || { echo "استعمل: $0 diff <archiveA> <archiveB>"; exit 1; }
  local TA TB; TA=$(mktemp -d); TB=$(mktemp -d)
  tar -xpf "$A" -C "$TA" META/manifest.sha256
  tar -xpf "$B" -C "$TB" META/manifest.sha256
  echo "== جديد (في B وليس في A) =="
  comm -13 <(sort "$TA/META/manifest.sha256") <(sort "$TB/META/manifest.sha256") | sed 's/^/ + /'
  echo "== محذوف (في A وليس في B) =="
  comm -23 <(sort "$TA/META/manifest.sha256") <(sort "$TB/META/manifest.sha256") | sed 's/^/ - /'
  echo "== مختلف نفس الاسم (تقريب سريع) =="
  # مقارنة أسماء فقط
  cut -d' ' -f3- "$TA/META/manifest.sha256" | sort > "$TA/filesA"
  cut -d' ' -f3- "$TB/META/manifest.sha256" | sort > "$TB/filesB"
  comm -12 "$TA/filesA" "$TB/filesB" | while read -r f; do
    local ha hb
    ha=$(grep "  $f$" "$TA/META/manifest.sha256" | cut -d' ' -f1)
    hb=$(grep "  $f$" "$TB/META/manifest.sha256" | cut -d' ' -f1)
    [ "$ha" != "$hb" ] && echo " * $f"
  done
  rm -rf "$TA" "$TB"
}

cmd_restore(){
  local ARCHIVE=${1:-} TARGET=${2:-}
  [ -f "$ARCHIVE" ] || { echo "استعمل: $0 restore <archive> [target_dir]"; exit 1; }
  local OUT="${TARGET:-/opt/ffactory_restore_$(ts)}"
  mkdir -p "$OUT"
  tar -xpf "$ARCHIVE" -C "$OUT"
  echo "تم فك اللقطة إلى: $OUT"
  echo "تنبيه: لا تستبدل الإنتاج دون مراجعة."
}

cmd_prune(){
  local KEEP=${1:-5}
  mkdir -p "$BACKUP_DIR"
  local COUNT; COUNT=$(ls -1t "$BACKUP_DIR"/*snapshot_* 2>/dev/null | wc -l || echo 0)
  [ "$COUNT" -le "$KEEP" ] && { echo "لا شيء للحذف. موجود: $COUNT <= احتفاظ: $KEEP"; exit 0; }
  ls -1t "$BACKUP_DIR"/*snapshot_* | tail -n +"$((KEEP+1))" | xargs -r rm -f
  echo "تم الإبقاء على آخر $KEEP لقطات"
}

usage(){
  cat <<USG
استعمال: $0 <backup|list|verify|diff|restore|prune> [args]
  backup           خذ لقطة الآن
  list             اعرض اللقطات
  verify  <arc>    تحقق من سلامة أرشيف
  diff    <A> <B>  قارن لقطتين
  restore <arc> [dir]  استرجاع إلى مجلد
  prune  [N]       احتفظ بآخر N لقطات (افتراضي 5)
USG
}

main(){
  mkdir -p "$BACKUP_DIR"
  case "${1:-}" in
    backup)  shift; cmd_backup "$@";;
    list)    shift; cmd_list "$@";;
    verify)  shift; cmd_verify "$@";;
    diff)    shift; cmd_diff "$@";;
    restore) shift; cmd_restore "$@";;
    prune)   shift; cmd_prune "$@";;
    *) usage; exit 1;;
  esac
}
main "$@"
