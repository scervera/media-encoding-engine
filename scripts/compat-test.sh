#!/usr/bin/env bash
# The Stream-compatible API, called by Cloudflare's own SDK. Needs what scripts/edge-test.sh
# needs.
set -euo pipefail
cd "$(dirname "$0")/.."
PORT=${EDGE_PORT:-8787} API=${API_URL:-http://localhost:${API_PORT:-3000}} TENANT=${BOOTSTRAP_TENANT_NAME:-iglesium}
rails() { docker compose exec -T api bin/rails "$@"; }
setting() { grep "^$1=" .env | cut -d= -f2-; }
tmp=$(mktemp -d) edge=
trap '[ -z "$edge" ] || kill $edge 2>/dev/null || true; rm -rf "$tmp"' EXIT

rails engine:tenant:compat_account TENANT="$TENANT" COMPAT_ACCOUNT_ID=compat-test >/dev/null
export COMPAT_URL=$API/compat COMPAT_ACCOUNT=compat-test EDGE_URL=http://localhost:$PORT
COMPAT_KEY=$(rails engine:api_key:create TENANT="$TENANT" LABEL="compat-$(date +%s)" SCOPES=compat | tail -1)
export COMPAT_KEY

docker compose cp fixtures/h264_720p_2997.mp4 api:/tmp/compat.mp4 >/dev/null 2>&1
source_url=$(rails runner '
  storage = MediaEngine::Storage.new(bucket: "iglesium-app-sources-dev")
  storage.client.put_object(bucket: storage.bucket, key: "uploads/compat.mp4", body: File.binread("/tmp/compat.mp4"))
  puts storage.presigned_get("uploads/compat.mp4", expires_in: 3600)' | tail -1)
uid=$(node edge/compat.js create "$source_url")
echo "ok: the SDK created video $uid and saw it become ready"

# A key that IGLESIUM already has: only its public half is imported.
openssl genrsa -out "$tmp/key.pem" 2048 2>/dev/null
kid=compat$(date +%s)
docker compose exec -T api bin/rails engine:signing_key:import TENANT="$TENANT" KID="$kid" < "$tmp/key.pem" >/dev/null

: > "$tmp/log"
PLAYBACK_TOKEN_SECRETS=$(setting PLAYBACK_TOKEN_SECRETS) EDGE_SECRET=$(setting EDGE_SECRET) WRANGLER_SEND_METRICS=false \
  API_URL=$API node edge/dev.js "$PORT" >"$tmp/log" 2>&1 &
edge=$!
for _ in $(seq 1 60); do grep -q 'edge Worker on' "$tmp/log" && break; sleep 1; done
node edge/compat.js play "$uid" "$kid" "$tmp/key.pem"
echo "ok: it plays with a token from the API and with one signed by an imported key"

node edge/compat.js delete "$uid"
echo "ok: the SDK deleted it"
echo "Compatibility test passed"
