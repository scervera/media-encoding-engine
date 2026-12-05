#!/usr/bin/env bash
# Builds a Mac worker release: the agent, the pinned ffmpeg and ffprobe, and
# whisper.cpp with its models.
#
#   worker/launchd/package.sh VERSION OUTPUT_DIR [TOOLS_DIR]
#
# TOOLS_DIR holds earlier build-ffmpeg.sh and build-whisper.sh output; without it
# both are built now.
set -euo pipefail
[ $# -ge 2 ] || { echo "usage: $0 VERSION OUTPUT_DIR [TOOLS_DIR]" >&2; exit 2; }
version=$1
[[ $version =~ ^[A-Za-z0-9._-]+$ ]] || { echo "bad version $version" >&2; exit 2; }
mkdir -p "$2"
out=$(cd "$2" && pwd)
tools=${3:+$(cd "$3" && pwd)}
cd "$(dirname "$0")/.."
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
programs=(ffmpeg ffprobe whisper-cli whisper-vad-speech-segments)
models=(ggml-large-v3-turbo-q5_0.bin ggml-silero-v5.1.2.bin)
if [ -z "$tools" ]; then
  tools=$stage/tools
  launchd/build-ffmpeg.sh "$tools"
  launchd/build-whisper.sh "$tools"
fi
(cd "$tools" && cp "${programs[@]}" "${models[@]}" "$stage/")
GOOS=darwin GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags "-s -w -X main.version=$version" \
  -o "$stage/worker-agent" ./cmd/worker-agent
echo "$version" > "$stage/VERSION"
tarball=$out/media-worker-$version-darwin-arm64.tar.gz
tar -czf "$tarball" -C "$stage" VERSION worker-agent "${programs[@]}" "${models[@]}"
shasum -a 256 "$tarball"
