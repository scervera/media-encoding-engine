#!/usr/bin/env bash
# Builds a Mac worker release: the agent plus the pinned ffmpeg and ffprobe.
#
#   worker/launchd/package.sh VERSION OUTPUT_DIR [FFMPEG_DIR]
#
# FFMPEG_DIR is an earlier build-ffmpeg.sh output; without it ffmpeg is built now.
set -euo pipefail
[ $# -ge 2 ] || { echo "usage: $0 VERSION OUTPUT_DIR [FFMPEG_DIR]" >&2; exit 2; }
version=$1
[[ $version =~ ^[A-Za-z0-9._-]+$ ]] || { echo "bad version $version" >&2; exit 2; }
mkdir -p "$2"
out=$(cd "$2" && pwd)
ffmpeg=${3:+$(cd "$3" && pwd)}
cd "$(dirname "$0")/.."
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
if [ -n "$ffmpeg" ]; then
  cp "$ffmpeg/ffmpeg" "$ffmpeg/ffprobe" "$stage/"
else
  launchd/build-ffmpeg.sh "$stage"
fi
GOOS=darwin GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags "-s -w -X main.version=$version" \
  -o "$stage/worker-agent" ./cmd/worker-agent
echo "$version" > "$stage/VERSION"
tarball=$out/media-worker-$version-darwin-arm64.tar.gz
tar -czf "$tarball" -C "$stage" VERSION worker-agent ffmpeg ffprobe
shasum -a 256 "$tarball"
