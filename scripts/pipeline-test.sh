#!/usr/bin/env bash
# End-to-end pipeline test on a running Compose stack (dev profile, Garage
# bootstrapped, ALLOW_INSECURE_SOURCE_URLS=true so sources can come from Garage):
#
#   1. upload a fixture to a stand-in for IGLESIUM's bucket and presign it
#   2. POST /v1/videos with the presigned URL
#   3. the Linux worker fetches, probes and encodes the ladder and thumbnails; the
#      control plane publishes the master playlist after each rung
#   4. check the status timeline, playlists, headers, segment alignment, and that
#      ffprobe reads the output
#   5. an audio-only source, and a source copied into its rung (remux_fast_path)
#   6. transcripts of speech and of silence, and the audio artifact
#   7. a corrupt source fails with invalid_media
set -euo pipefail
cd "$(dirname "$0")/.."

API=${API_URL:-http://localhost:${API_PORT:-3000}}
FIXTURE=${FIXTURE:-h264_1080p.mp4}
SOURCES_BUCKET=${SOURCES_BUCKET:-iglesium-app-sources-dev}
WORKER_IMAGE=${WORKER_IMAGE:-media-engine-worker:local}
TIMEOUT=${PIPELINE_TIMEOUT:-300}
rails() { docker compose exec -T api bin/rails "$@"; }
fail() { echo "FAIL: $*" >&2; docker compose logs --tail 80 worker jobs >&2 || true; exit 1; }
json() { python3 -c "import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {'d': d}))" "$1"; }

for _ in $(seq 1 90); do curl -fsS "$API/readyz" >/dev/null 2>&1 && break; sleep 2; done
curl -fsS "$API/readyz" >/dev/null || fail "API is not ready"

# 1. Source in the stand-in app bucket, with a 24-hour presigned GET.
presign() {
  local fixture=$1
  docker compose cp "fixtures/$fixture" "api:/tmp/$fixture" >/dev/null
  rails runner "
    storage = MediaEngine::Storage.new(bucket: '$SOURCES_BUCKET')
    key = 'uploads/pipeline-test/$(date +%s)-$fixture'
    storage.client.put_object(bucket: storage.bucket, key: key, body: File.binread('/tmp/$fixture'))
    puts storage.presigned_get(key, expires_in: 24 * 3600)
  " | tail -1
}
source_url=$(presign "$FIXTURE")
echo "ok: source uploaded and presigned"

key=$(rails engine:api_key:create TENANT="${BOOTSTRAP_TENANT_NAME:-iglesium}" LABEL="pipeline-$(date +%s)" SCOPES=native | tail -1)
auth=(-H "Authorization: Bearer $key")

worker_name="pipeline-linux-$(date +%s)"
token=$(rails engine:worker:create NAME="$worker_name" KIND=linux | tail -1)
LINUX_WORKER_TOKEN="$token" ALLOW_INSECURE_SOURCE_URLS=true docker compose --profile dev up -d --no-build --force-recreate worker >/dev/null 2>&1

# 2. Create the video.
ref="pipeline-$(date +%s)"
created=$(curl -fsS "${auth[@]}" -H "Content-Type: application/json" -H "Idempotency-Key: $ref" "$API/v1/videos" \
  -d "{\"source_url\": \"$source_url\", \"external_ref\": \"$ref\", \"metadata\": {\"title\": \"Pipeline test\"}}")
video_id=$(echo "$created" | json "d['id']")
[ "$(echo "$created" | json "d['status']")" = "processing" ] || fail "new video is not processing: $created"
echo "$created" | grep -q "X-Amz-Signature" && fail "the response leaked the presigned source URL"
echo "ok: created $video_id"

# Waits until a video's run is over and leaves its JSON in $video.
wait_for() {
  local started status
  started=$(date +%s)
  while [ $(( $(date +%s) - started )) -lt "$TIMEOUT" ]; do
    video=$(curl -fsS "${auth[@]}" "$API/v1/videos/$1")
    status=$(echo "$video" | json "d['run']['status']")
    case "$status" in succeeded|failed) break ;; esac
    sleep 2
  done
  [ "$status" = succeeded ] || fail "run is $status after $(( $(date +%s) - started ))s: $video"
}

# 3. Wait for it.
wait_for "$video_id"
[ "$(echo "$video" | json "d['status']")" = ready ] || fail "video is not ready: $video"
echo "ok: ready"

# 4. Check the record.
echo "$video" | json "d['playable_at'] < d['ready_at']" | grep -q True || fail "the video was not playable before it was ready: $video"
stages=$(echo "$video" | json "' '.join(sorted(s['stage'] + ':' + s['status'] for s in d['run']['stages']))")
for stage in fetch probe encode publish assets finalize; do
  echo "$stages" | grep -q "$stage:succeeded" || fail "stage $stage did not succeed: $stages"
done
rendition=$(echo "$video" | json "d['renditions'][0]")
echo "$video" | json "d['renditions'][0]['codecs'].startswith('avc1.64') and d['renditions'][0]['height'] == 360" | grep -q True \
  || fail "unexpected rendition: $rendition"
echo "ok: timeline $stages"

# Read the outputs and their headers from the bucket.
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
chmod 755 "$out"
remote="/tmp/pipeline-$video_id"
rails runner "
  run = Video.find_by!(public_id: '$video_id').current_run
  storage = MediaEngine::Storage.default
  storage.client.list_objects_v2(bucket: storage.bucket, prefix: run.output_prefix).contents.each do |object|
    path = object.key.delete_prefix(run.output_prefix)
    response = storage.client.get_object(bucket: storage.bucket, key: object.key)
    FileUtils.mkdir_p(File.dirname(File.join('$remote', path)))
    File.binwrite(File.join('$remote', path), response.body.read)
    puts [path, response.content_type, response.cache_control].join('|')
  end
" > "$out/objects"
grep -q "^hls/master.m3u8|" "$out/objects" || fail "no master playlist: $(cat "$out/objects")"

check_headers() {
  grep -qxF "$1|$2|$3" "$out/objects" || fail "$1 headers: $(grep "^$1|" "$out/objects")"
}
check_headers hls/master.m3u8 application/vnd.apple.mpegurl "public, max-age=300"
check_headers poster.jpg image/jpeg "public, max-age=31536000, immutable"
check_headers thumbs/sprite.jpg image/jpeg "public, max-age=31536000, immutable"
check_headers thumbs/sprite.vtt text/vtt "public, max-age=31536000, immutable"
check_headers hls/360p/index.m3u8 application/vnd.apple.mpegurl "public, max-age=300"
check_headers hls/360p/init.mp4 video/mp4 "public, max-age=31536000, immutable"
check_headers hls/360p/seg_00001.m4s video/mp4 "public, max-age=31536000, immutable"
echo "ok: object headers ($(wc -l < "$out/objects") objects)"

docker compose cp "api:$remote/." "$out/" >/dev/null
docker compose exec -T api rm -rf "$remote"
grep -q '#EXT-X-INDEPENDENT-SEGMENTS' "$out/hls/master.m3u8" || fail "master lacks INDEPENDENT-SEGMENTS"
grep -q 'CODECS="avc1.64[0-9a-f]*,mp4a.40.2"' "$out/hls/master.m3u8" || fail "master CODECS: $(cat "$out/hls/master.m3u8")"
grep -q 'RESOLUTION=640x360' "$out/hls/master.m3u8" || fail "master RESOLUTION: $(cat "$out/hls/master.m3u8")"
[ "$(grep -c '^#EXT-X-STREAM-INF' "$out/hls/master.m3u8")" = 3 ] || fail "expected 3 rungs: $(cat "$out/hls/master.m3u8")"
for rung in 480p 720p; do
  diff <(grep EXTINF "$out/hls/360p/index.m3u8") <(grep EXTINF "$out/hls/$rung/index.m3u8") || fail "$rung segments do not line up with 360p"
done
tail -1 "$out/hls/360p/index.m3u8" | grep -q '#EXT-X-ENDLIST' || fail "rung playlist lacks ENDLIST"
probe=$(docker run --rm --read-only --network none -v "$out:/o:ro" --entrypoint ffprobe "$WORKER_IMAGE" \
  -v error -allowed_extensions ALL -show_entries stream=codec_name,width,height,sample_rate,channels:format=duration \
  -of compact=p=0 /o/hls/master.m3u8)
echo "$probe" | grep -q "codec_name=h264|width=640|height=360" || fail "ffprobe video: $probe"
echo "$probe" | grep -q "codec_name=aac|sample_rate=48000|channels=2" || fail "ffprobe audio: $probe"
echo "ok: master playlist plays in ffprobe ($(echo "$probe" | grep -o 'duration=[0-9.]*' | head -1))"

# 5. Audio only, then a 720p source whose video is copied instead of encoded.
create() { # fixture [extra JSON fields]
  curl -fsS "${auth[@]}" -H "Content-Type: application/json" "$API/v1/videos" -d "{\"source_url\": \"$(presign "$1")\"${2:-}}" | json "d['id']"
}
wait_for "$(create audio_only.m4a)"
[ "$(echo "$video" | json "d['kind'] + ' ' + d['status'] + ' ' + d['renditions'][0]['codecs']")" = "audio ready mp4a.40.2" ] \
  || fail "audio-only source: $video"
echo "ok: audio-only source"

rails runner "t = Tenant.find_by!(name: '${BOOTSTRAP_TENANT_NAME:-iglesium}'); t.update!(config: t.config.merge('remux_fast_path' => true))"
wait_for "$(create h264_720p_2997.mp4)"
rails runner "t = Tenant.find_by!(name: '${BOOTSTRAP_TENANT_NAME:-iglesium}'); t.update!(config: t.config.except('remux_fast_path'))"
encoders=$(echo "$video" | json "' '.join(sorted(s['rung'] + ':' + s['metrics']['encoder'] for s in d['run']['stages'] if s['stage'] == 'encode'))")
[ "$encoders" = "360p:libx264 480p:libx264 720p:copy" ] || fail "remux: $encoders"
echo "ok: matching source copied into its rung ($encoders)"

# 6. Transcription, which needs no more than the source's sound.
transcript=', "features": {"audio_artifact": true, "thumbnails": false, "transcript": {"language": "auto", "word_timestamps": true}}'
read_outputs() { # video id, path below the run prefix
  rails runner "
    run = Video.find_by!(public_id: '$1').current_run
    storage = MediaEngine::Storage.default
    print storage.client.get_object(bucket: storage.bucket, key: run.output_prefix + '$2').body.read"
}
speech=$(create speech.m4a "$transcript")
wait_for "$speech"
[ "$(echo "$video" | json "d['run']['transcript_status']")" = succeeded ] || fail "transcript: $video"
read_outputs "$speech" transcript/transcript.json > "$out/transcript.json"
json "d['schema_version'] == 1 and d['language'] == 'en' and 'Columbia' in str(d['segments']) and len(d['segments'][0]['words']) > 1" \
  < "$out/transcript.json" | grep -q True || fail "transcript.json: $(cat "$out/transcript.json")"
read_outputs "$speech" transcript/transcript.vtt | head -1 | grep -qx WEBVTT || fail "transcript.vtt"
[ "$(read_outputs "$speech" audio/audio.m4a | wc -c)" -gt 10000 ] || fail "no audio.m4a"
echo "ok: speech transcribed ($(echo "$video" | json "[s['metrics']['speed_ratio'] for s in d['run']['stages'] if s['stage'] == 'transcribe'][0]")x real time)"

silence=$(create silence_60s.mp4 "$transcript")
wait_for "$silence"
[ "$(read_outputs "$silence" transcript/transcript.json | json "d['segments']")" = "[]" ] || fail "text invented for silence"
echo "ok: silence gives an empty transcript"

# 7. A corrupt source fails cleanly.
bad_url=$(presign corrupt.mp4)
bad=$(curl -fsS "${auth[@]}" -H "Content-Type: application/json" "$API/v1/videos" -d "{\"source_url\": \"$bad_url\"}" | json "d['id']")
for _ in $(seq 1 60); do
  bad_video=$(curl -fsS "${auth[@]}" "$API/v1/videos/$bad")
  [ "$(echo "$bad_video" | json "d['status']")" = "failed" ] && break
  sleep 2
done
[ "$(echo "$bad_video" | json "(d['error'] or {}).get('code')")" = "invalid_media" ] || fail "corrupt source: $bad_video"
echo "ok: corrupt source fails with invalid_media"

echo "Pipeline test passed"
