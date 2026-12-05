#!/usr/bin/env bash
# End-to-end check of a running Compose stack (dev profile, Garage bootstrapped):
# health, the admin CLI, API key auth, the Linux worker's heartbeat, and an
# upload to the output bucket with the spec's headers.
set -euo pipefail
cd "$(dirname "$0")/.."

API=${API_URL:-http://localhost:${API_PORT:-3000}}
rails() { docker compose exec -T api bin/rails "$@"; }

echo "Waiting for the API..."
for _ in $(seq 1 90); do curl -fsS "$API/readyz" >/dev/null 2>&1 && break; sleep 2; done
curl -fsS "$API/healthz" >/dev/null
curl -fsS "$API/readyz" >/dev/null
echo "ok: health"

key=$(rails engine:api_key:create TENANT="${BOOTSTRAP_TENANT_NAME:-iglesium}" LABEL="smoke-$(date +%s)" SCOPES=native | tail -1)
curl -fsS -H "Authorization: Bearer $key" "$API/v1/tenant" | grep -q '"name"'
status=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer mek_bad_bad" "$API/v1/tenant")
[ "$status" = "401" ] || { echo "expected 401 for a bad key, got $status"; exit 1; }
curl -fsS "$API/v1/openapi.json" | grep '"openapi"' >/dev/null # not -q: it would cut curl off
echo "ok: API key auth, OpenAPI document"

worker_name="smoke-linux-$(date +%s)"
token=$(rails engine:worker:create NAME="$worker_name" KIND=linux | tail -1)
LINUX_WORKER_TOKEN="$token" docker compose --profile dev up -d --no-build worker >/dev/null 2>&1
for _ in $(seq 1 30); do
  seen=$(rails runner "puts Worker.find_by!(name: '$worker_name').last_seen_at.present?")
  [ "$seen" = "true" ] && break
  sleep 2
done
[ "$seen" = "true" ] || { echo "worker never checked in"; docker compose logs worker; exit 1; }
echo "ok: Linux worker heartbeat"

rails runner '
  storage = MediaEngine::Storage.default
  key = "#{MediaEngine::Storage.prefix}smoke/hls/master.m3u8"
  storage.put(key, "#EXTM3U\n")
  head = storage.head(key)
  raise "content type #{head.content_type}" unless head.content_type == "application/vnd.apple.mpegurl"
  raise "cache control #{head.cache_control}" unless head.cache_control == "public, max-age=30"
  storage.delete_prefix("#{MediaEngine::Storage.prefix}smoke/")
  raise "delete failed" if storage.exists?(key)
'
echo "ok: storage round trip with headers"
echo "Smoke test passed"
