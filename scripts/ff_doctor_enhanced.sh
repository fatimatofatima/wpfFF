unset COMPOSE_IGNORE_ORPHANS
#!/usr/bin/env bash
set -Eeuo pipefail
FF=/opt/ffactory
S=$FF/scripts
LOGS=$FF/logs
MEM=$S/system_memory.sh
. "$S/ff_health_lib.sh"

mkdir -p "$LOGS"
LOG="$LOGS/doctor_enhanced_$(date +%Y%m%d_%H%M%S).log"

say(){ echo "[+] $*" | tee -a "$LOG"; }
warn(){ echo "[!] $*" | tee -a "$LOG"; }
err(){ echo "[x] $*"  | tee -a "$LOG"; }

record_restart(){ [[ -x "$MEM" ]] && "$MEM" service_restart "$1" >/dev/null 2>&1 || true; }
record_status(){  [[ -x "$MEM" ]] && "$MEM" service_update "$1" "$2" >/dev/null 2>&1 || true; }

main(){
  say "بدء الفحص المحسّن"
  map_services_to_files

  # قائمة من النظام الجاري لتفادي نقص اكتشاف من ملفات YML
  mapfile -t running_svcs < <(docker ps --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME:-ffactory}" \
    --format '{{.Label "com.docker.compose.service"}}' | sort -u)

  # دمج
  for svc in "${running_svcs[@]}"; do :; done
  for svc in "${!SVC2FILE[@]}"; do running_svcs+=( "$svc" ); done
  # فريد
  mapfile -t all_svcs < <(printf "%s\n" "${running_svcs[@]}" | awk 'NF' | sort -u)

  for svc in "${all_svcs[@]}"; do
    if probe_service "$svc"; then
      say "✅ $svc صحي"
      record_status "$svc" "ok"
    else
      warn "🔴 $svc غير صحي — إصلاح"
      if restart_service "$svc"; then
        record_restart "$svc"
        wait_for_service "$svc" 60 || true
        if probe_service "$svc"; then
          say "🟡 $svc تعافى"
          record_status "$svc" "fixed"
        else
          err "$svc مازال غير صحي"
          record_status "$svc" "still-bad"
        fi
      else
        err "فشل إعادة تشغيل $svc"
        record_status "$svc" "restart-failed"
      fi
    fi
  done
  say "انتهى"
}
main "$@"
