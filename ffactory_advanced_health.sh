#!/usr/bin/env bash
set -Eeuo pipefail
STACK="/opt/ffactory/stack"
echo "=== Core ===";      docker compose -p ffactory -f "$STACK/docker-compose.core.yml" ps || true
echo "=== Security ===";  docker compose -p ffactory -f "$STACK/docker-compose.security.yml" ps || true
echo "=== DB ping ===";   docker compose -p ffactory -f "$STACK/docker-compose.core.yml" exec -T db psql -U forensic_user -d forensic_db -c "SELECT now();" || true
echo "=== Logs ==="
for n in ffactory-risk-analyzer ffactory-intrusion-detector; do
  echo "---- $n"; docker logs "$n" --tail=50 || true
done
