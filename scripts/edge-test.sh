#!/usr/bin/env bash
# Playback through the edge Worker, against a running Compose stack with a worker
# (run scripts/pipeline-test.sh first). Needs Node 24 and "npm ci" in edge/.
set -euo pipefail
cd "$(dirname "$0")/.."
PORT=${EDGE_PORT:-8787} EDGE=http://localhost:${EDGE_PORT:-8787} API=${API_URL:-http://localhost:${API_PORT:-3000}}
rails() { docker compose exec -T api bin/rails "$@"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
json() { python3 -c "import json,sys; print(json.load(sys.stdin)[sys.argv[1]])" "$1"; }
status() { curl -s -o "${2:-/dev/null}" -w '%{http_code}' "$1"; }
tmp=$(mktemp -d)
setting() { grep "^$1=" .env | cut -d= -f2-; }

key=$(rails engine:api_key:create TENANT="${BOOTSTRAP_TENANT_NAME:-iglesium}" LABEL="edge-$(date +%s)" SCOPES=native | tail -1)
auth=(-H "Authorization: Bearer $key" -H "Content-Type: application/json")
# The pipeline test's main video, made private.
video=$(rails runner "puts Video.where(status: 'ready', kind: 'video').where(\"external_ref LIKE 'pipeline-%'\").last.public_id" | tail -1)
curl -fsS "${auth[@]}" -X PATCH "$API/v1/videos/$video" -d '{"visibility": "signed"}' >/dev/null

: > "$tmp/log"
PLAYBACK_TOKEN_SECRETS=$(setting PLAYBACK_TOKEN_SECRETS) EDGE_SECRET=$(setting EDGE_SECRET) WRANGLER_SEND_METRICS=false \
  API_URL=$API node edge/dev.js "$PORT" >"$tmp/log" 2>&1 &
edge=$!
trap 'kill $edge 2>/dev/null || true; rm -rf "$tmp"' EXIT
for _ in $(seq 1 60); do grep -q 'edge Worker on' "$tmp/log" && break; sleep 1; done
grep -q 'edge Worker on' "$tmp/log" || fail "the edge Worker did not start: $(tail -20 "$tmp/log")"

local_url() { sed "s#https://media.iglesium.com#$EDGE#"; }
hls=$(curl -fsS "${auth[@]}" "$API/v1/videos/$video/playback" | json hls | local_url)
bare=$(sed -E 's#/t/[^/]+##' <<<"$hls")
[ "$(status "$bare")" = 403 ] || fail "a signed video is open without a token"
[ "$(status "$hls")" = 200 ] || fail "a valid token is refused: $hls"
rung=$(curl -fsS "$hls" | grep -v '^#' | tail -1)
segment=$(curl -fsS "${hls%/*}/$rung" | grep -v '^#' | head -1)
[ "$(status "${hls%/*}/${rung%/*}/$segment")" = 200 ] || fail "the playlist's segments do not load"
echo "ok: a signed video answers 403 without a token and plays with one"

thumbnail=$(curl -fsS "${auth[@]}" "$API/v1/videos/$video/playback" | json thumbnail | local_url)
started=$(python3 -c 'import time; print(time.time())')
[ "$(status "$thumbnail?time=$((RANDOM % 7))s&height=360" "$tmp/frame.jpg")" = 200 ] || fail "no frame: $(cat "$tmp/frame.jpg")"
python3 -c "import sys; sys.exit(open(sys.argv[1], 'rb').read(3) != b'\xff\xd8\xff')" "$tmp/frame.jpg" || fail "the frame is not a JPEG"
echo "ok: a frame made on demand in $(python3 -c "import time; print(round(time.time() - $started, 1))") s"

curl -fsS "${auth[@]}" -X PATCH "$API/v1/videos/$video" -d '{"visibility": "public"}' >/dev/null
echo "Edge test passed"
