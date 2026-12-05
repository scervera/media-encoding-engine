#!/usr/bin/env bash
# Times transcription on this Mac, alone and while it encodes video in hardware.
#
#   scripts/benchmark-transcribe.sh RECORDING VIDEO TOOLS_DIR [MODEL...]
#
# RECORDING has about 45 minutes of speech. VIDEO is any 1080p file, encoded over and
# over in the background. TOOLS_DIR is the output of worker/launchd/build-whisper.sh;
# ffmpeg must be on PATH. Without MODEL, the released one is used.
set -euo pipefail
[ $# -ge 3 ] || { echo "usage: $0 RECORDING VIDEO TOOLS_DIR [MODEL...]" >&2; exit 2; }
recording=$(realpath "$1") video=$(realpath "$2") tools=$(realpath "$3")
shift 3
[ $# -gt 0 ] || set -- "$tools/ggml-large-v3-turbo-q5_0.bin"
bench=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$bench"' EXIT
(cd "$(dirname "$0")/../worker" && go build -o "$bench/bench" ./cmd/transcribe-bench)
run() {
  "$bench/bench" -whisper "$tools/whisper-cli" -vad "$tools/whisper-vad-speech-segments" \
    -vad-model "$tools/ggml-silero-v5.1.2.bin" -model "$1" "$recording"
}
for model in "$@"; do echo "alone: $(run "$model")"; done
# The worker's two encode slots.
for _ in 1 2; do
  ffmpeg -nostdin -loglevel error -hwaccel videotoolbox -stream_loop -1 -i "$video" -an \
    -c:v h264_videotoolbox -b:v 5000k -f null - &
done
for model in "$@"; do echo "while encoding: $(run "$model")"; done
