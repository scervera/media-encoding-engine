#!/usr/bin/env bash
# The life of a video on a running Compose stack (set up as for scripts/pipeline-test.sh):
#
#   1. its worker is killed in the middle of an encode; another finishes the video
#   2. it is processed again; the old files stay
#   3. it is deleted; nothing is left in the bucket
#
# A receiver inside the API container collects the webhooks.
set -euo pipefail
cd "$(dirname "$0")/.."
API=${API_URL:-http://localhost:${API_PORT:-3000}}
WORKER_IMAGE=${WORKER_IMAGE:-media-engine-worker:local}
rails() { docker compose exec -T api bin/rails "$@"; }
fail() { echo "FAIL: $*" >&2; docker compose logs --tail 60 worker jobs >&2 || true; exit 1; }
json() { python3 -c "import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {'d': d}))" "$1"; }
start_worker() {
  local token
  token=$(rails engine:worker:create NAME="lifecycle-$(date +%s)" KIND=linux | tail -1)
  LINUX_WORKER_TOKEN=$token ALLOW_INSECURE_SOURCE_URLS=true docker compose --profile dev up -d --no-build --force-recreate worker >/dev/null 2>&1
}
show() { curl -fsS "${auth[@]}" "$API/v1/videos/$video"; }
wait_until() { # description, python expression on the video
  for _ in $(seq 1 150); do [ "$(show | json "$2")" = True ] && return; sleep 1; done
  fail "timed out waiting until $1: $(show)"
}
objects() { # below the video's prefix
  rails runner "
    video = Video.find_by!(public_id: '$video')
    storage = MediaEngine::Storage.default
    storage.client.list_objects_v2(bucket: storage.bucket, prefix: video.output_prefix).each do |page|
      page.contents.each { |object| puts object.key.delete_prefix(video.output_prefix) }
    end"
}

key=$(rails engine:api_key:create TENANT="${BOOTSTRAP_TENANT_NAME:-iglesium}" LABEL="lifecycle-$(date +%s)" SCOPES=native | tail -1)
auth=(-H "Authorization: Bearer $key" -H "Content-Type: application/json")
docker compose exec -T api rm -f /tmp/events
docker compose exec -d api ruby -rsocket -rjson -e '
  server = TCPServer.new("0.0.0.0", 9999)
  File.write("/tmp/receiver.pid", Process.pid)
  loop do
    client = server.accept
    head = +""
    head << client.gets until head.end_with?("\r\n\r\n")
    body = client.read(head[/content-length: (\d+)/i, 1].to_i)
    File.write("/tmp/events", JSON.parse(body)["type"] + "\n", mode: "a")
    client.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
    client.close
  end'
hook=$(curl -fsS "${auth[@]}" "$API/v1/webhook_endpoints" -d '{"url": "http://api:9999/hook"}' | json "d['id']")
trap 'curl -fsS "${auth[@]}" -X DELETE "$API/v1/webhook_endpoints/$hook" >/dev/null || true; docker compose exec -T api sh -c "kill \$(cat /tmp/receiver.pid)" || true' EXIT

# 1. Long enough to be caught encoding.
source_url=$(docker run --rm --entrypoint ffmpeg "$WORKER_IMAGE" -v error -f lavfi -i testsrc2=size=1920x1080:rate=30:duration=90 \
    -f lavfi -i sine=duration=90 -c:v libx264 -preset ultrafast -crf 35 -pix_fmt yuv420p -c:a aac -movflags frag_keyframe+empty_moov -f mp4 - |
  docker compose exec -T api sh -c 'cat > /tmp/long.mp4 && bin/rails runner "
    storage = MediaEngine::Storage.new(bucket: %q(iglesium-app-sources-dev))
    storage.client.put_object(bucket: storage.bucket, key: %q(uploads/long.mp4), body: File.binread(%q(/tmp/long.mp4)))
    puts storage.presigned_get(%q(uploads/long.mp4), expires_in: 3600)"' | tail -1)
start_worker
video=$(curl -fsS "${auth[@]}" "$API/v1/videos" -d "{\"source_url\": \"$source_url\", \"external_ref\": \"lifecycle-$(date +%s)\"}" | json "d['id']")
for _ in $(seq 1 60); do objects | grep -q 'seg_00002.m4s' && break; sleep 0.5; done
docker compose kill -s KILL worker >/dev/null 2>&1
encoding=$(show | json "' '.join(s['rung'] for s in d['run']['stages'] if s['stage'] == 'encode' and s['status'] == 'running')")
[ -n "$encoding" ] || fail "the worker was not encoding when it was killed"
# The lease would run out after two minutes, and the retry wait half a minute more.
rails runner "
  items = Video.find_by!(public_id: '$video').current_run.work_items
  items.where(status: 'leased').update_all(lease_expires_at: 1.second.ago)
  Pipeline::Coordinator.expire_leases!
  items.update_all(available_at: nil)"
start_worker
wait_until "the video is ready" "d['run']['status'] == 'succeeded' and d['status'] == 'ready'"
retried=$(show | json "' '.join(s['rung'] for s in d['run']['stages'] if s['stage'] == 'encode' and s['attempts'] == 2)")
[ -n "$retried" ] || fail "no rung was encoded again: $(show)"
[ "$(show | json "len(d['renditions'])")" = 3 ] || fail "renditions: $(show)"
extra=$(rails runner "
  run = Video.find_by!(public_id: '$video').current_run
  storage = MediaEngine::Storage.default
  run.renditions.each do |rendition|
    prefix = run.output_prefix + File.dirname(rendition.playlist_path) + '/seg_'
    stored = storage.client.list_objects_v2(bucket: storage.bucket, prefix: prefix).contents.map { |object| File.basename(object.key) }
    listed = storage.get(run.output_prefix + rendition.playlist_path).scan(/seg_\\d+\\.m4s/)
    puts rendition.name unless listed.any? && stored.sort == listed.sort
  end")
[ -z "$extra" ] || fail "stored segments differ from the playlist: $extra"
echo "ok: a worker killed while encoding; another encoded $retried again and finished the video, with no duplicates"

# 2.
first=$(show | json "d['run']['id']")
curl -fsS "${auth[@]}" -X POST "$API/v1/videos/$video/reprocess" -d '{"features": {"ladder": {"max_height": 360}}}' >/dev/null
second=$(show | json "d['run']['id']")
[ "$first" != "$second" ] || fail "reprocessing did not start a new run"
wait_until "the second run is done" "d['run']['status'] == 'succeeded' and d['status'] == 'ready'"
files=$(objects)
grep -q "^$first/hls/master.m3u8" <<<"$files" && grep -q "^$second/hls/master.m3u8" <<<"$files" || fail "a run is missing: $files"
curl -fsS "${auth[@]}" "$API/v1/videos/$video/playback" | grep -q "$second" || fail "viewers are not sent to the new run"
echo "ok: processed again under a new prefix; the old URL still works"

# 3.
curl -fsS "${auth[@]}" -X DELETE "$API/v1/videos/$video" >/dev/null
wait_until "the video is deleted" "d['status'] == 'deleted'"
[ -z "$(objects)" ] || fail "files are left: $(objects)"
echo "ok: deleted, with nothing left in the bucket"

for _ in $(seq 1 20); do events=$(docker compose exec -T api cat /tmp/events | sort | tr '\n' ' '); grep -q deleted <<<"$events" && break; sleep 1; done
[ "$events" = "video.deleted video.playable video.playable video.ready video.ready " ] || fail "webhooks: $events"
echo "ok: webhooks delivered ($events)"
echo "Lifecycle test passed"
