#!/bin/bash
# Started by launchd as _mediaengine. Settings come from worker.env.
set -euo pipefail
root=/usr/local/media-engine
set -a
. "$root/worker.env"
set +a
export FFMPEG_PATH="$root/current/ffmpeg" FFPROBE_PATH="$root/current/ffprobe"
export WHISPER_CPP_PATH="$root/current/whisper-cli" WHISPER_VAD_PATH="$root/current/whisper-vad-speech-segments"
export WHISPER_MODEL="$root/current/ggml-large-v3-turbo-q5_0.bin" WHISPER_VAD_MODEL="$root/current/ggml-silero-v5.1.2.bin"
# SCRATCH_DIR in worker.env may point at another volume. It must already exist:
# when that volume is not mounted, its path under /Volumes is missing, and
# creating it would put the scratch files on the startup disk instead. launchd
# tries again every 30 seconds until the volume appears.
export SCRATCH_DIR="${SCRATCH_DIR:-$root/scratch}" LOG_FILE="$root/log/worker.log"
if [ ! -d "$SCRATCH_DIR" ] || [ ! -w "$SCRATCH_DIR" ]; then
  echo "$(date -u +%FT%TZ) scratch folder missing or not writable: $SCRATCH_DIR (is its volume mounted?)" >&2
  exit 1
fi
export TMPDIR="$SCRATCH_DIR/tmp"
mkdir -p "$TMPDIR"
# Keeps the Mac awake for as long as this process (the agent, after exec) lives.
/usr/bin/caffeinate -is -w $$ &
exec "$root/current/worker-agent"
