#!/usr/bin/env bash
# Serves a processed video with a self-testing player page, for checks in real
# browsers (docs/runbooks/playback-check.md). Needs the running Compose stack.
#
#   scripts/playback-check.sh VIDEO_ID [PORT]
#
# Open the printed address in any browser, including a phone on the same network.
# Each browser's results are also printed here.
set -euo pipefail
[ $# -ge 1 ] || { echo "usage: $0 VIDEO_ID [PORT]" >&2; exit 2; }
video=$1 port=${2:-8088}
[[ $video =~ ^vid_[a-z0-9]+$ ]] || { echo "bad video id $video" >&2; exit 2; }
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT

docker compose exec -T api bin/rails runner "
  run = Video.find_by!(public_id: '$video').current_run
  storage = MediaEngine::Storage.default
  storage.client.list_objects_v2(bucket: storage.bucket, prefix: run.output_prefix).each do |page|
    page.contents.each do |object|
      file = File.join('/tmp/$video', object.key.delete_prefix(run.output_prefix))
      FileUtils.mkdir_p(File.dirname(file))
      storage.client.get_object(bucket: storage.bucket, key: object.key, response_target: file)
    end
  end"
docker compose cp "api:/tmp/$video/." "$dir/" >/dev/null 2>&1
docker compose exec -T api rm -rf "/tmp/$video"
# The master as it was when only the first rung (the last one listed) was ready.
{ grep -vE '^#EXT-X-STREAM-INF|^[^#]' "$dir/hls/master.m3u8"; tail -2 "$dir/hls/master.m3u8"; } > "$dir/hls/first.m3u8"
cp scripts/playback-check.html "$dir/index.html"

python3 -c '
import http.server, socket, sys, urllib.parse
class Handler(http.server.SimpleHTTPRequestHandler):
    extensions_map = {**http.server.SimpleHTTPRequestHandler.extensions_map,
                      ".m3u8": "application/vnd.apple.mpegurl", ".m4s": "video/mp4", ".vtt": "text/vtt"}
    def __init__(self, *args):
        super().__init__(*args, directory=sys.argv[1])
    def do_GET(self):
        if self.path.startswith("/result?"):
            print(urllib.parse.unquote(self.path[8:]), "from", self.client_address[0], flush=True)
            self.send_response(204); self.end_headers()
        else:
            super().do_GET()
    def log_message(self, *args): pass
print(f"Open http://localhost:{sys.argv[2]}/ or http://{socket.gethostname()}:{sys.argv[2]}/", flush=True)
http.server.ThreadingHTTPServer(("", int(sys.argv[2])), Handler).serve_forever()
' "$dir" "$port"
