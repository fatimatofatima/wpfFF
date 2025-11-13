log(){ echo "[+]" "$@"; }
warn(){ echo "[!]" "$@" >&2; }
die(){ echo "[x]" "$@" >&2; exit 1; }
unset COMPOSE_IGNORE_ORPHANS
#!/usr/bin/env bash
# FFactory Crash Diagnostic Tool: Full Cleanup, Up, and Log Dump for Failing Services
set -Eeuo pipefail

# --- Configuration ---
FF=/opt/ffactory
S=$FF/scripts
STACK=$FF/stack
MEMJSON=$FF/system_memory.json
PROJECT=${COMPOSE_PROJECT_NAME:-ffactory}

# --- Styling and Logging ---
G=$'\033[0;32m'; Y=$'\033[1;33m'; R=$'\033[0;31m'; N=$'\033[0m'
log(){ echo -e "${G}[+]${N} $*"; }
warn(){ echo -e "${Y}[!]${N} $*" >&2; }
err(){ echo -e "${R}[x]${N} $*" >&2; exit 1; }

# --- Helpers ---
get_compose_files() {
  find "$STACK" -maxdepth 1 -type f -name 'docker-compose*.yml' 2>/dev/null | sort -u
}
args_from_files() {
  awk '{print "-f",$0}' RS='\n' ORS=' '
}
dcf(){ COMPOSE_IGNORE_ORPHANS=1 docker compose -p "$PROJECT" "${@}"; }

get_failing_services() {
  # يُرجع أول 5 خدمات (حسب الأبجدية) التي حالتها 'still-bad' ولها محاولة إعادة تشغيل واحدة على الأقل
  python3 - "$MEMJSON" <<'PY'
import json,sys
p=sys.argv[1]
try:
  with open(p,'r') as f: data=json.load(f)
  failing = []
  for svc, details in sorted(data.get("services", {}).items()):
    if details.get("last_status") == "still-bad" and details.get("restart_count", 0) >= 1:
      failing.append(svc)
  for svc in failing[:5]: # نركز على أول 5 لتجنب الإطالة
    print(svc)
except Exception:
  pass
PY
}

# --- Main Execution ---
main() {
  log "بدء تشخيص الأعطال الفورية (Dumping Logs)"
  mapfile -t FILES < <(get_compose_files)
  ((${#FILES[@]})) || die "لا توجد ملفات compose"
  ARGS="$(printf "%s\n" "${FILES[@]}" | args_from_files)"

  # 1. تنظيف وإعادة بناء (لضمان آخر Entrypoint)
  log "1. إيقاف شامل وإزالة الأيتام والبناء مجدداً..."
  dcf $ARGS down --remove-orphans -v || true
  dcf $ARGS build --no-cache || die "فشل البناء. تحقق من Entrypoint Patch."

  # 2. تشغيل الخدمات (التي ستفشل فوراً)
  log "2. تشغيل الخدمات الآن - سنتوقع فشلها فوراً..."
  dcf $ARGS up -d --remove-orphans || die "فشل تشغيل up."

  log "3. انتظار 5 ثواني وتفريغ سجلات الأعطال..."
  sleep 5
  
  # 4. تفريغ السجلات
  mapfile -t FAILING_SVCS < <(get_failing_services)
  if ((${#FAILING_SVCS[@]})); then
    log "تم اكتشاف الخدمات التالية كفاشلة: ${FAILING_SVCS[*]}"
    for svc in "${FAILING_SVCS[@]}"; do
      CNAME=$(docker ps -a --filter "label=com.docker.compose.service=$svc" --format '{{.Names}}' | head -n1 || true)
      if [[ -n "$CNAME" ]]; then
        echo -e "\n${R}>>> سجل الخطأ لخدمة: $svc ($CNAME) ${N}"
        docker logs --tail 20 "$CNAME"
        echo "--------------------------------------------------------"
      else
        warn "خدمة $svc لم تُكتشف كحاوية (قد تكون فشلت وخرجت بالكامل)."
      fi
    done
  else
    warn "لا توجد خدمات محددة كـ 'still-bad' في memory.json. ربما يجب تشغيل ff_ultimate_fixer.sh أولاً."
  fi
  
  log "4. حالة الحاويات بعد محاولة التشغيل:"
  docker ps -a --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}\t{{.State}}" | grep "$PROJECT" || true
  
  log "${G}انتهى التشخيص. سجلات الأعطال أعلاه هي خطوتنا التالية.${N}"
}

main
