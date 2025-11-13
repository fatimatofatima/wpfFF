#!/usr/bin/env bash
echo "🔧 إصلاح تعارض المنافذ..."

# إيقاف الكل وتنظيف
docker compose -p ffactory -f /opt/ffactory/stack/docker-compose.ultimate.yml down
sleep 2

# تشغيل الأساسيات فقط (بدون minio/ollama)
cd /opt/ffactory/stack
docker compose -p ffactory -f docker-compose.ultimate.yml up -d \
    db redis neo4j metabase \
    neural-core correlation-engine

sleep 10

# فحص النتيجة
echo "📊 النتيجة:"
docker ps --filter "name=ffactory" --format "table {{.Names}}\t{{.Status}}"
