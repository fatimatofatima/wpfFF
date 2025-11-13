#!/usr/bin/env bash
set -Eeuo pipefail
. /opt/ffactory/scripts/ff_lib.sh

ID=/opt/ffactory/scripts/system_identity.sh
MEM=/opt/ffactory/scripts/system_memory.sh
COMPOSE="$(detect_compose)"
load_env

echo "Self-Aware Monitor"
echo "=================="

bash "$MEM" health_check || true

echo -e "\nIDENTITY:"
bash "$ID" | sed 's/^/ /'

echo -e "\nANALYSIS:"
if command -v docker >/dev/null 2>&1; then
  total=$(docker ps --filter "name=ffactory" --format '{{.ID}}' | wc -l | tr -d ' ')
  healthy=$(docker ps --filter "name=ffactory" --filter "health=healthy" --format '{{.ID}}' | wc -l | tr -d ' ')
  pct=0; [[ "$total" != "0" ]] && pct=$((healthy*100/total))
  echo " health: $pct% ($healthy/$total)"
else
  echo " docker unavailable"
fi

echo -e "\nRESOURCES (top 5):"
(command -v docker >/dev/null 2>&1 && docker stats --no-stream --format " {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}" | head -5) || echo " docker stats unavailable"

echo -e "\nRECOMMENDATIONS:"
if [[ "${pct:-100}" -lt 80 ]]; then echo " run ff_doctor.sh --once"; fi
du_p=$(df -h /opt/ffactory | awk 'NR==2{gsub("%","",$5);print $5}')
if (( du_p > 80 )); then echo " disk usage high: ${du_p}%"; fi

echo -e "\nDONE"
